// SPDX-License-Identifier: Apache-2.0

//! Example middleware service that answers every request it receives, in
//! place of the original server.
//!
//! The answer comes from the policy's `config` for this middleware:
//!
//! ```yaml
//! config:
//!   status: 200                 # default 200
//!   body: "simulated answer\n"  # default empty
//!   headers:                    # optional
//!     content-type: text/plain
//!     set-cookie: session=simulated
//!   delay_seconds: 0            # optional wait before answering
//! ```
//!
//! The answer also carries `x-switchboard-request: <method> <host><path>`,
//! so a caller can see which request the service answered.

use std::net::SocketAddr;
use std::time::Duration;

use clap::Parser;
use openshell_core::extension_protocol::{
    ExtensionFamily, http_hooks_middleware_metadata, validate_gateway_metadata,
};
use openshell_core::middleware::{
    HttpRequestHookResultStream, HttpResponseHookResultStream, WebSocketResponseStream,
};
use openshell_core::proto::middleware::v1::http_hooks_server::{HttpHooks, HttpHooksServer};
use openshell_core::proto::middleware::v1::supervisor_middleware_server::{
    SupervisorMiddleware, SupervisorMiddlewareServer,
};
use openshell_core::proto::{
    HttpHeader, HttpRequestEvaluation, HttpRequestHookEvent, HttpRequestHookPreflight,
    HttpRequestHookResult, HttpRequestResult, HttpResponseHookEvent, HttpSuppliedResponse,
    MiddlewareBinding, MiddlewareDescribeRequest, MiddlewareManifest,
    SupervisorMiddlewareOperation, SupervisorMiddlewarePhase, ValidateConfigRequest,
    ValidateConfigResponse, WebSocketSessionEvent, http_request_hook_event,
    http_request_hook_result,
};
use prost_types::value::Kind;
use tokio::sync::mpsc;
use tokio_stream::StreamExt;
use tokio_stream::wrappers::ReceiverStream;
use tonic::transport::Server;
use tonic::{Request, Response, Status};

const MANIFEST_NAME: &str = "example/switchboard-responder";
/// Largest answer body `OpenShell` accepts.
const MAX_BODY_BYTES: u64 = 4 * 1024 * 1024;

#[derive(Debug, Parser)]
#[command(about = "Run the example switchboard responder middleware service")]
struct Cli {
    /// Address on which to serve plaintext gRPC.
    #[arg(long, default_value = "127.0.0.1:50051")]
    bind: SocketAddr,
}

/// The answer a policy configures.
#[derive(Debug, Clone, PartialEq)]
struct Answer {
    status: u32,
    headers: Vec<HttpHeader>,
    body: String,
    delay: Duration,
}

impl Answer {
    fn parse(config: Option<&prost_types::Struct>) -> Result<Self, String> {
        let mut answer = Self {
            status: 200,
            headers: Vec::new(),
            body: String::new(),
            delay: Duration::ZERO,
        };
        let Some(config) = config else {
            return Ok(answer);
        };
        for (key, value) in &config.fields {
            match (key.as_str(), value.kind.as_ref()) {
                ("status", Some(Kind::NumberValue(status)))
                    if (200.0..=599.0).contains(status) && status.fract() == 0.0 =>
                {
                    #[allow(
                        clippy::cast_possible_truncation,
                        clippy::cast_sign_loss,
                        reason = "a whole number from 200 to 599"
                    )]
                    {
                        answer.status = *status as u32;
                    }
                }
                ("body", Some(Kind::StringValue(body))) => answer.body.clone_from(body),
                ("headers", Some(Kind::StructValue(headers))) => {
                    for (name, value) in &headers.fields {
                        let Some(Kind::StringValue(value)) = value.kind.as_ref() else {
                            return Err(format!("header '{name}' must be a string"));
                        };
                        answer.headers.push(HttpHeader {
                            name: name.clone(),
                            value: value.clone(),
                        });
                    }
                }
                ("delay_seconds", Some(Kind::NumberValue(seconds))) if *seconds >= 0.0 => {
                    answer.delay = Duration::from_secs_f64(*seconds);
                }
                _ => return Err(format!("invalid or unknown config field '{key}'")),
            }
        }
        Ok(answer)
    }

    fn for_request(&self, preflight: &HttpRequestHookPreflight) -> HttpSuppliedResponse {
        let mut headers = self.headers.clone();
        if let Some(target) = preflight
            .request
            .as_ref()
            .and_then(|head| head.target.as_ref())
        {
            headers.push(HttpHeader {
                name: "x-switchboard-request".into(),
                value: format!("{} {}{}", target.method, target.host, target.path),
            });
        }
        HttpSuppliedResponse {
            status_code: self.status,
            headers,
            body: self.body.clone().into_bytes(),
            diagnostics: None,
        }
    }
}

#[derive(Debug, Default)]
struct Responder;

#[tonic::async_trait]
impl SupervisorMiddleware for Responder {
    type EvaluateWebSocketSessionStream = WebSocketResponseStream;

    async fn describe(
        &self,
        request: Request<MiddlewareDescribeRequest>,
    ) -> Result<Response<MiddlewareManifest>, Status> {
        let manifest = MiddlewareManifest {
            name: MANIFEST_NAME.into(),
            service_version: env!("CARGO_PKG_VERSION").into(),
            bindings: vec![MiddlewareBinding {
                operation: SupervisorMiddlewareOperation::HttpRequest as i32,
                phase: SupervisorMiddlewarePhase::PreCredentials as i32,
                max_payload_bytes: MAX_BODY_BYTES,
                ..Default::default()
            }],
            expected_audience: String::new(),
            extension: Some(http_hooks_middleware_metadata(
                MANIFEST_NAME,
                openshell_core::VERSION,
            )),
        };
        validate_gateway_metadata(
            ExtensionFamily::SupervisorMiddleware,
            MANIFEST_NAME,
            manifest.extension.as_ref(),
            request.into_inner().gateway,
        )
        .map_err(|error| Status::failed_precondition(error.to_string()))?;
        Ok(Response::new(manifest))
    }

    async fn validate_config(
        &self,
        request: Request<ValidateConfigRequest>,
    ) -> Result<Response<ValidateConfigResponse>, Status> {
        let reason = Answer::parse(request.into_inner().config.as_ref())
            .err()
            .unwrap_or_default();
        Ok(Response::new(ValidateConfigResponse {
            valid: reason.is_empty(),
            reason,
        }))
    }

    async fn evaluate_http_request(
        &self,
        _request: Request<HttpRequestEvaluation>,
    ) -> Result<Response<HttpRequestResult>, Status> {
        Err(Status::unimplemented(
            "the responder implements HTTP hooks only",
        ))
    }

    async fn evaluate_web_socket_session(
        &self,
        _request: Request<tonic::Streaming<WebSocketSessionEvent>>,
    ) -> Result<Response<Self::EvaluateWebSocketSessionStream>, Status> {
        Err(Status::unimplemented(
            "the responder does not handle WebSocket",
        ))
    }
}

#[tonic::async_trait]
impl HttpHooks for Responder {
    type EvaluateHttpRequestHookStream = HttpRequestHookResultStream;
    type EvaluateHttpResponseHookStream = HttpResponseHookResultStream;

    async fn evaluate_http_request_hook(
        &self,
        request: Request<tonic::Streaming<HttpRequestHookEvent>>,
    ) -> Result<Response<Self::EvaluateHttpRequestHookStream>, Status> {
        let mut events = request.into_inner();
        let (sender, receiver) = mpsc::channel(1);
        tokio::spawn(async move {
            // Answer at preflight; OpenShell then ends the exchange.
            while let Some(Ok(event)) = events.next().await {
                let Some(http_request_hook_event::Event::Preflight(preflight)) = event.event else {
                    continue;
                };
                let reply = match Answer::parse(preflight.config.as_ref()) {
                    Ok(answer) => {
                        tokio::time::sleep(answer.delay).await;
                        Ok(HttpRequestHookResult {
                            result: Some(http_request_hook_result::Result::Respond(
                                answer.for_request(&preflight),
                            )),
                        })
                    }
                    Err(reason) => Err(Status::invalid_argument(reason)),
                };
                if sender.send(reply).await.is_err() {
                    return;
                }
            }
        });
        Ok(Response::new(Box::pin(ReceiverStream::new(receiver))))
    }

    async fn evaluate_http_response_hook(
        &self,
        _request: Request<tonic::Streaming<HttpResponseHookEvent>>,
    ) -> Result<Response<Self::EvaluateHttpResponseHookStream>, Status> {
        Err(Status::unimplemented("the responder handles requests only"))
    }
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let cli = Cli::parse();
    println!("serving {MANIFEST_NAME} on http://{}", cli.bind);
    Server::builder()
        .add_service(SupervisorMiddlewareServer::new(Responder))
        .add_service(HttpHooksServer::new(Responder))
        .serve(cli.bind)
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(yaml_like: &[(&str, Kind)]) -> prost_types::Struct {
        prost_types::Struct {
            fields: yaml_like
                .iter()
                .map(|(key, kind)| {
                    (
                        (*key).to_string(),
                        prost_types::Value {
                            kind: Some(kind.clone()),
                        },
                    )
                })
                .collect(),
        }
    }

    #[test]
    fn config_sets_the_answer() {
        let headers = config(&[("set-cookie", Kind::StringValue("session=simulated".into()))]);
        let answer = Answer::parse(Some(&config(&[
            ("status", Kind::NumberValue(201.0)),
            ("body", Kind::StringValue("simulated".into())),
            ("headers", Kind::StructValue(headers)),
            ("delay_seconds", Kind::NumberValue(1.5)),
        ])))
        .expect("valid config");
        assert_eq!(answer.status, 201);
        assert_eq!(answer.body, "simulated");
        assert_eq!(answer.headers[0].name, "set-cookie");
        assert_eq!(answer.delay, Duration::from_millis(1500));
        assert_eq!(Answer::parse(None).expect("defaults").status, 200);
    }

    #[test]
    fn config_rejects_bad_values() {
        for bad in [
            config(&[("status", Kind::NumberValue(101.0))]),
            config(&[("delay_seconds", Kind::NumberValue(-1.0))]),
            config(&[("unknown", Kind::BoolValue(true))]),
        ] {
            assert!(Answer::parse(Some(&bad)).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn example_policy_is_valid() {
        let policy = openshell_policy::parse_sandbox_policy(include_str!("../policy.yaml"))
            .expect("example policy must parse");
        openshell_policy::validate_sandbox_policy(&policy).expect("example policy must be valid");
    }
}
