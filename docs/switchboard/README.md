<!-- SPDX-License-Identifier: Apache-2.0 -->

# Switchboard

## Goal

Extend OpenShell to intercept outgoing HTTP calls and use an external service to
decide not just whether to accept or fail the call, but also to:

1. Modify the outgoing payload.
2. Modify the incoming result.
3. Redirect to another server to supply the result.

## Existing middleware

This section describes OpenShell before our change.

OpenShell already has a feature called supervisor middleware. When a sandbox
makes an HTTP call that network policy allows, OpenShell can pass it to an
external service that we write. It can do so twice: before the request goes out,
and before the response comes back to the sandbox.

This covers accept/fail and the first two parts of our goal. The service can
block a call, rewrite the outgoing headers and body, and rewrite the incoming
headers and body, including streamed ones. There are some limits: it cannot
change the response status code or certain protected headers, it cannot read
compressed bodies, and it does not see provider credentials. It also works only
on HTTP/1.x traffic that OpenShell can read, so native gRPC is not covered.

The third part, redirecting, was missing. The service cannot change where a
request goes, and it cannot supply an answer itself in place of the original
server. The closest it can get is to replace the response body afterwards, but by
then the original server has already received the call. Redirecting is therefore
the main thing we needed to add.

## Decisions

- The external service supplies the answer itself. The existing middleware
  config selects which service handles which host.
- OpenShell must not need to reach the original server when the service supplies
  the answer.
- The service must be able to take longer than OpenShell's 30-second limit to
  answer.

## Change in behavior

Before our change, OpenShell connected to the original server before it read the
request and called the middleware service. For hosts that have middleware
attached, the new order is:

1. The sandbox starts TLS, and OpenShell answers with its own certificate, as
   before.
2. OpenShell reads the request and checks policy.
3. OpenShell calls the middleware service.
4. If the service supplies an answer, OpenShell returns it and never connects to
   the original server. If the service allows or modifies the request, OpenShell
   connects to the original server, adds credentials, and forwards the request.

If that later connection fails, OpenShell returns an HTTP error, such as `502`,
to the sandbox. Hosts without middleware keep the earlier behavior.

## Progress

- Done: the service can supply the answer. It can do this before or after reading
  the request body, and OpenShell then forwards nothing to the original server.
  The answer can set any header an app server would, such as cookies.
- Done: OpenShell connects to the original server only when it forwards a
  request, and the service can take up to 300 seconds to answer.
- Not done: a host name that does not resolve makes the sandbox's request fail
  before the service sees it.

## How to test

- Unit tests: `cargo test -p openshell-supervisor-network` and
  `cargo test -p openshell-supervisor-middleware`.
- End to end: `e2e/switchboard/test.sh` (curl against httpbin.org) and
  `e2e/switchboard/agents/test-codex.sh` (a Codex conversation). See the
  [top-level README](../../README.md).
