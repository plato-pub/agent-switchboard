// SPDX-License-Identifier: Apache-2.0

//! A middleware service answers a request itself, in place of the original
//! server.
//!
//! The relay gets the deferred upstream that `OpenShell` uses on routes with
//! middleware, so these tests also show when it connects to the original
//! server.

use super::{L7EvalContext, relay_rest};
use crate::l7::middleware::request_middleware_events;
use crate::opa::{NetworkInput, OpaEngine};
use miette::{Result, miette};
use openshell_core::middleware::{
    HttpRequestHookResultStream, HttpRequestView, InProcessMiddleware,
};
use openshell_core::proto::{
    HttpContinue, HttpHeader, HttpInspect, HttpPreflightResult, HttpRequestHookEvent,
    HttpRequestHookResult, HttpRequestResult, HttpSuppliedResponse, HttpWholeBodyMode,
    MiddlewareBinding, MiddlewareManifest, SupervisorMiddlewareOperation,
    SupervisorMiddlewarePhase, http_inspect, http_preflight_result, http_request_hook_event,
    http_request_hook_result,
};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

const POLICY: &str = include_str!("../../../data/sandbox-policy.rego");
const MIDDLEWARE: &str = r#"
network_middlewares:
  answer:
    middleware: test/answer
    order: 10
    on_error: fail_closed
    endpoints:
      include: ["api.example.test"]
"#;
/// A later stage makes the relay stream the request body instead of
/// collecting it. The answering stage ends the exchange before it runs.
const LATER_STAGE: &str = r#"
  later:
    middleware: test/answer
    order: 20
    on_error: fail_closed
    endpoints:
      include: ["api.example.test"]
"#;
const POLICIES: &str = r#"
network_policies:
  rest_api:
    name: rest_api
    endpoints:
      - host: api.example.test
        port: 8080
        protocol: rest
        enforcement: enforce
        rules:
          - allow:
              method: POST
              path: "/v1/**"
          - allow:
              method: HEAD
              path: "/v1/**"
    binaries:
      - { path: /usr/bin/curl }
"#;

#[derive(Clone, Copy)]
enum AnswerAt {
    Preflight,
    WholeBody,
    /// The service lets the request through.
    Never,
}

/// Answers every request with `response`. After reading the body, it
/// appends the body to the answer, so a test can tell that the service saw
/// the request.
struct AnsweringStage {
    at: AnswerAt,
    response: HttpSuppliedResponse,
    /// How long the service takes to answer.
    delay: Duration,
}

fn answer(body: &[u8]) -> HttpSuppliedResponse {
    HttpSuppliedResponse {
        status_code: 201,
        headers: vec![
            HttpHeader {
                name: "Content-Type".into(),
                value: "text/plain".into(),
            },
            HttpHeader {
                name: "X-Answered-By".into(),
                value: "switchboard".into(),
            },
            HttpHeader {
                name: "Set-Cookie".into(),
                value: "session=switchboard".into(),
            },
        ],
        body: body.to_vec(),
        diagnostics: None,
    }
}

#[tonic::async_trait]
impl InProcessMiddleware for AnsweringStage {
    async fn describe(&self) -> MiddlewareManifest {
        MiddlewareManifest {
            name: "test/answer".into(),
            service_version: "test".into(),
            bindings: vec![MiddlewareBinding {
                operation: SupervisorMiddlewareOperation::HttpRequest as i32,
                phase: SupervisorMiddlewarePhase::PreCredentials as i32,
                max_payload_bytes: 4096,
                request_timeout: None,
            }],
            expected_audience: String::new(),
            extension: Some(
                openshell_core::extension_protocol::http_hooks_middleware_metadata(
                    "openshell/test-answer",
                    "test",
                ),
            ),
        }
    }

    async fn validate_config(&self, _name: &str, _config: &prost_types::Struct) -> Result<()> {
        Ok(())
    }

    async fn evaluate_http_request(
        &self,
        _request: HttpRequestView<'_>,
    ) -> Result<HttpRequestResult> {
        Err(miette!("HTTP hook test stage"))
    }

    async fn open_http_request_hook(
        &self,
        mut events: mpsc::Receiver<HttpRequestHookEvent>,
    ) -> std::result::Result<HttpRequestHookResultStream, tonic::Status> {
        let (answer_at, response, delay) = (self.at, self.response.clone(), self.delay);
        let (sender, receiver) = mpsc::channel(4);
        tokio::spawn(async move {
            while let Some(event) = events.recv().await {
                let result = match (event.event, answer_at) {
                    (Some(http_request_hook_event::Event::Preflight(_)), AnswerAt::Preflight) => {
                        tokio::time::sleep(delay).await;
                        http_request_hook_result::Result::Respond(response.clone())
                    }
                    (Some(http_request_hook_event::Event::Preflight(_)), AnswerAt::Never) => {
                        http_request_hook_result::Result::PreflightResult(HttpPreflightResult {
                            decision: Some(http_preflight_result::Decision::ContinueWithoutBody(
                                HttpContinue {},
                            )),
                            ..Default::default()
                        })
                    }
                    (Some(http_request_hook_event::Event::Preflight(_)), AnswerAt::WholeBody) => {
                        http_request_hook_result::Result::PreflightResult(HttpPreflightResult {
                            decision: Some(http_preflight_result::Decision::Inspect(HttpInspect {
                                mode: Some(http_inspect::Mode::WholeBody(HttpWholeBodyMode {
                                    max_body_bytes: 4096,
                                })),
                            })),
                            ..Default::default()
                        })
                    }
                    (Some(http_request_hook_event::Event::WholeBody(body)), _) => {
                        tokio::time::sleep(delay).await;
                        let mut response = response.clone();
                        response.body.extend_from_slice(&body.data);
                        http_request_hook_result::Result::Respond(response)
                    }
                    (Some(http_request_hook_event::Event::Begin(_)), _) => continue,
                    _ => break,
                };
                let result = HttpRequestHookResult {
                    result: Some(result),
                };
                if sender.send(Ok(result)).await.is_err() {
                    break;
                }
            }
        });
        Ok(Box::pin(tokio_stream::wrappers::ReceiverStream::new(
            receiver,
        )))
    }
}

const POST: &[u8] = b"POST /v1/items HTTP/1.1\r\nHost: api.example.test\r\nConnection: close\r\nContent-Length: 5\r\n\r\nhello";

/// Send one POST through the relay. Returns what the sandbox received and,
/// if the relay connected to the original server, what that server received.
async fn exchange(
    middleware: &str,
    at: AnswerAt,
    response: HttpSuppliedResponse,
) -> (String, Option<Vec<u8>>) {
    exchange_request(POST, middleware, at, response, Duration::ZERO, true).await
}

async fn exchange_request(
    request: &[u8],
    middleware: &str,
    at: AnswerAt,
    response: HttpSuppliedResponse,
    delay: Duration,
    reachable: bool,
) -> (String, Option<Vec<u8>>) {
    let data = format!("{middleware}{POLICIES}");
    let engine = OpaEngine::from_strings(POLICY, &data).expect("test policy");
    engine.set_middleware_runner_for_tests(openshell_supervisor_middleware::ChainRunner::new(
        Arc::new(AnsweringStage {
            at,
            response,
            delay,
        }),
    ));
    let input = NetworkInput {
        host: "api.example.test".into(),
        port: 8080,
        binary_path: PathBuf::from("/usr/bin/curl"),
        binary_sha256: "unused".into(),
        ancestors: vec![],
        cmdline_paths: vec![],
    };
    let (endpoint, generation) = engine
        .query_endpoint_config_with_generation(&input)
        .expect("endpoint config");
    let config =
        crate::l7::parse_l7_config(&endpoint.expect("configured endpoint")).expect("REST config");
    let tunnel_engine = engine
        .clone_engine_for_tunnel(generation)
        .expect("tunnel engine");
    let ctx = L7EvalContext {
        host: "api.example.test".into(),
        port: 8080,
        request_default_port: Some(8080),
        policy_name: "rest_api".into(),
        binary_path: "/usr/bin/curl".into(),
        ..Default::default()
    };
    let (mut app, mut relay_client) = tokio::io::duplex(8192);
    let (server_side, mut original_server) = tokio::io::duplex(8192);
    let connected = Arc::new(AtomicBool::new(false));
    let mut relay_upstream = crate::proxy::upstream::Upstream::deferred({
        let connected = Arc::clone(&connected);
        async move {
            if !reachable {
                return Err(std::io::ErrorKind::ConnectionRefused.into());
            }
            connected.store(true, Ordering::SeqCst);
            Ok(server_side)
        }
    });
    let relay = tokio::spawn(async move {
        relay_rest(
            &config,
            &tunnel_engine,
            &mut relay_client,
            &mut relay_upstream,
            &ctx,
        )
        .await
    });
    tokio::time::timeout(Duration::from_secs(10) + delay, async {
        app.write_all(request).await.expect("send request");
        let mut response = Vec::new();
        app.read_to_end(&mut response).await.expect("read response");
        relay.await.expect("join relay").expect("relay result");
        let mut forwarded = Vec::new();
        original_server
            .read_to_end(&mut forwarded)
            .await
            .expect("read forwarded bytes");
        (
            String::from_utf8(response).expect("UTF-8 response"),
            connected.load(Ordering::SeqCst).then_some(forwarded),
        )
    })
    .await
    .expect("exchange stalled")
}

fn assert_answered(response: &str, forwarded: Option<&[u8]>, body: &str) {
    assert_eq!(
        forwarded, None,
        "the relay connected to the original server"
    );
    let (head, received) = response.split_once("\r\n\r\n").expect("response head");
    let head = head.to_ascii_lowercase();
    assert!(
        head.starts_with("http/1.1 201 "),
        "expected the service's answer, got: {response}"
    );
    assert!(head.contains("\r\ncontent-type: text/plain"), "{head}");
    assert!(head.contains("\r\nx-answered-by: switchboard"), "{head}");
    assert!(
        head.contains("\r\nset-cookie: session=switchboard"),
        "{head}"
    );
    assert!(head.contains("\r\nx-openshell-request-id: "), "{head}");
    assert_eq!(received, body);
}

#[tokio::test]
async fn service_answers_after_reading_the_request_body() {
    for middleware in [MIDDLEWARE.to_string(), format!("{MIDDLEWARE}{LATER_STAGE}")] {
        let (response, forwarded) =
            exchange(&middleware, AnswerAt::WholeBody, answer(b"answered: ")).await;
        assert_answered(&response, forwarded.as_deref(), "answered: hello");
    }
}

#[tokio::test]
async fn service_answers_at_preflight() {
    let (response, forwarded) = exchange(
        MIDDLEWARE,
        AnswerAt::Preflight,
        answer(b"answered at preflight"),
    )
    .await;
    assert_answered(&response, forwarded.as_deref(), "answered at preflight");
}

#[tokio::test]
async fn answer_to_head_states_the_full_length() {
    let mut response = answer(b"");
    response.headers.push(HttpHeader {
        name: "Content-Length".into(),
        value: "1234".into(),
    });
    let (response, forwarded) = exchange_request(
        b"HEAD /v1/items HTTP/1.1\r\nHost: api.example.test\r\nConnection: close\r\n\r\n",
        MIDDLEWARE,
        AnswerAt::Preflight,
        response,
        Duration::ZERO,
        true,
    )
    .await;
    assert_eq!(
        forwarded, None,
        "the relay connected to the original server"
    );
    let (head, body) = response.split_once("\r\n\r\n").expect("response head");
    let head = head.to_ascii_lowercase();
    assert!(head.starts_with("http/1.1 201 "), "{response}");
    assert_eq!(head.matches("\r\ncontent-length: ").count(), 1, "{head}");
    assert!(head.contains("\r\ncontent-length: 1234"), "{head}");
    assert_eq!(body, "");
}

/// The service's timeout (500 ms unless configured) bounds its answer, at
/// preflight and after reading the body.
#[tokio::test(start_paused = true)]
async fn time_allowed_to_answer() {
    for (at, delay, answered) in [
        (AnswerAt::Preflight, Duration::from_millis(400), true),
        (AnswerAt::Preflight, Duration::from_millis(600), false),
        (AnswerAt::WholeBody, Duration::from_millis(400), true),
        (AnswerAt::WholeBody, Duration::from_millis(600), false),
    ] {
        let (response, forwarded) =
            exchange_request(POST, MIDDLEWARE, at, answer(b""), delay, true).await;
        assert_eq!(
            forwarded, None,
            "the relay connected to the original server"
        );
        assert_eq!(
            response.starts_with("HTTP/1.1 201 "),
            answered,
            "{delay:?}: {response}"
        );
    }
}

/// A request the service lets through dials the original server. When that
/// fails, the sandbox gets a 502.
#[tokio::test]
async fn unreachable_server_answers_a_forwarded_request_with_bad_gateway() {
    let (response, forwarded) = exchange_request(
        POST,
        MIDDLEWARE,
        AnswerAt::Never,
        answer(b""),
        Duration::ZERO,
        false,
    )
    .await;
    assert_eq!(forwarded, None);
    assert!(
        response.starts_with("HTTP/1.1 502 Bad Gateway\r\n"),
        "{response}"
    );
}

#[test]
fn audit_records_which_stage_answered() {
    use openshell_supervisor_middleware::{
        HttpStageDiagnostics, HttpStageInvocation, HttpStageOutcome,
    };
    let ctx = L7EvalContext {
        host: "api.example.test".into(),
        port: 8080,
        policy_name: "rest_api".into(),
        ..Default::default()
    };
    let stage = |name: &str, outcome| HttpStageInvocation {
        failure_kind: None,
        config_name: name.into(),
        implementation: "test/answer".into(),
        outcome,
        input_bytes: 0,
        output_bytes: None,
        transformed: false,
        failed: false,
        reason_code: None,
        failure_reason: None,
    };
    let diagnostics = HttpStageDiagnostics {
        invocations: vec![
            stage("first", HttpStageOutcome::Continue),
            stage("answer", HttpStageOutcome::Respond),
        ],
        ..Default::default()
    };
    let events = request_middleware_events(
        &ctx,
        "POST",
        "/v1/items",
        true,
        "middleware_responded:answer",
        None,
        &diagnostics,
    );
    let [first, answer] = [&events[0], &events[1]].map(|event| event.to_json().unwrap());
    assert_eq!(answer["action"], "Allowed");
    assert_eq!(answer["status_detail"], "middleware_responded:answer");
    assert!(first.get("status_detail").is_none(), "{first}");
}

#[tokio::test]
async fn unsafe_answers_fail_closed() {
    let header = |name: &str, value: &str| {
        let mut response = answer(b"");
        response.headers.push(HttpHeader {
            name: name.into(),
            value: value.into(),
        });
        response
    };
    for (name, response, failure_code) in [
        (
            "header injection",
            header("X-Note", "a\r\nSet-Cookie: s=1"),
            "header_mutation_unsafe_value",
        ),
        (
            "framing header",
            header("Transfer-Encoding", "chunked"),
            "header_mutation_protected_header",
        ),
        (
            "wrong length",
            HttpSuppliedResponse {
                body: b"abc".to_vec(),
                ..header("Content-Length", "5")
            },
            "middleware_lifecycle_violation",
        ),
        (
            "protocol switch",
            HttpSuppliedResponse {
                status_code: 101,
                ..answer(b"")
            },
            "middleware_lifecycle_violation",
        ),
        (
            "oversized body",
            answer(&vec![
                b'x';
                openshell_supervisor_middleware::MAX_MIDDLEWARE_PAYLOAD_BYTES
                    + 1
            ]),
            "body_over_limit",
        ),
    ] {
        let (response, forwarded) = exchange(MIDDLEWARE, AnswerAt::Preflight, response).await;
        assert_eq!(forwarded, None, "{name}: the relay connected to the server");
        assert!(response.starts_with("HTTP/1.1 403 "), "{name}: {response}");
        assert!(
            response.contains(&format!("\"failure_code\":\"{failure_code}\"")),
            "{name}: {response}"
        );
    }
}
