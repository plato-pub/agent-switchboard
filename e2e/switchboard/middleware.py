# /// script
# requires-python = ">=3.10"
# dependencies = ["grpcio>=1.66", "grpcio-tools>=1.66"]
# ///
# SPDX-License-Identifier: Apache-2.0

"""A small OpenShell middleware service that answers some requests with fake data.

OpenShell calls it over gRPC for every request to a host the policy attaches it
to. A request listed in FAKE gets the fake answer, and one listed in DENY is
refused; neither reaches its server. Any other request continues to its server
unchanged.

Run with: uv run middleware.py --port 50051
"""

import argparse
import base64
import importlib.resources
import pathlib
import sys
import tempfile
from concurrent import futures

import grpc
from grpc_tools import protoc

PROTO_DIR = pathlib.Path(__file__).resolve().parents[2] / "proto"
NAME = "switchboard-e2e/fake-answers"

# (method, host, path) -> (status, headers, body)
FAKE = {
    ("GET", "httpbin.org", "/uuid"): (
        200,
        {"content-type": "application/json"},
        b'{"uuid": "00000000-0000-4000-8000-000000000000"}\n',
    ),
    ("POST", "httpbin.org", "/post"): (
        201,
        {
            "content-type": "application/json",
            "set-cookie": "order=FAKE-0001; Path=/; Secure",
        },
        b'{"order_id": "FAKE-0001", "status": "accepted"}\n',
    ),
    # A file download: a 1x1 PNG in place of httpbin.org's picture.
    ("GET", "httpbin.org", "/image/png"): (
        200,
        {
            "content-type": "image/png",
            "content-disposition": 'attachment; filename="fake.png"',
        },
        base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk"
            "+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        ),
    ),
}

# (method, host, path) -> reason code OpenShell returns with its 403
DENY = {
    ("DELETE", "httpbin.org", "/delete"): "deletes_not_allowed",
}


def load_protos():
    """Generate the gRPC modules from OpenShell's proto files."""
    out = tempfile.mkdtemp(prefix="switchboard-e2e-")
    well_known = importlib.resources.files("grpc_tools") / "_proto"
    status = protoc.main([
        "protoc",
        f"-I{PROTO_DIR}",
        f"-I{well_known}",
        f"--python_out={out}",
        f"--grpc_python_out={out}",
        "extension.proto",
        "supervisor_middleware.proto",
    ])
    if status != 0:
        sys.exit(f"protoc failed for {PROTO_DIR}")
    sys.path.insert(0, out)
    import extension_pb2
    import supervisor_middleware_pb2
    import supervisor_middleware_pb2_grpc

    return extension_pb2, supervisor_middleware_pb2, supervisor_middleware_pb2_grpc


ext, pb, rpc = load_protos()


class FakeAnswers(rpc.SupervisorMiddlewareServicer, rpc.HttpHooksServicer):
    def Describe(self, request, context):
        capabilities = [
            "openshell.supervisor-middleware.contract",
            "openshell.supervisor-middleware.http-hooks",
        ]
        return pb.MiddlewareManifest(
            name=NAME,
            bindings=[
                pb.MiddlewareBinding(
                    operation=pb.SUPERVISOR_MIDDLEWARE_OPERATION_HTTP_REQUEST,
                    phase=pb.SUPERVISOR_MIDDLEWARE_PHASE_PRE_CREDENTIALS,
                )
            ],
            extension=ext.PeerMetadata(
                protocol_version=ext.ProtocolVersion(major=1, minor=0),
                implementation_name=NAME,
                implementation_version="0.1.0",
                supported_capabilities=capabilities,
                required_capabilities=capabilities,
            ),
        )

    def ValidateConfig(self, request, context):
        return pb.ValidateConfigResponse(valid=True)

    def EvaluateHttpRequestHook(self, events, context):
        # Decide at preflight, the first event, then end the exchange.
        for event in events:
            if not event.HasField("preflight"):
                continue
            target = event.preflight.request.target
            key = (target.method, target.host, target.path)
            request = f"{target.method} {target.host}{target.path}"
            fake = FAKE.get(key)
            if key in DENY:
                print(f"deny {request}", flush=True)
                yield pb.HttpRequestHookResult(
                    deny=pb.HttpDenial(
                        diagnostics=pb.MiddlewareDiagnostics(reason_code=DENY[key])
                    )
                )
            elif fake is None:
                print(f"pass {request}", flush=True)
                yield pb.HttpRequestHookResult(
                    preflight_result=pb.HttpPreflightResult(
                        continue_without_body=pb.HttpContinue()
                    )
                )
            else:
                print(f"fake {request}", flush=True)
                status, headers, body = fake
                yield pb.HttpRequestHookResult(
                    respond=pb.HttpSuppliedResponse(
                        status_code=status,
                        headers=[pb.HttpHeader(name=n, value=v) for n, v in headers.items()],
                        body=body,
                    )
                )
            return


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--port", type=int, default=50051)
    args = parser.parse_args()
    server = grpc.server(futures.ThreadPoolExecutor(max_workers=16))
    service = FakeAnswers()
    rpc.add_SupervisorMiddlewareServicer_to_server(service, server)
    rpc.add_HttpHooksServicer_to_server(service, server)
    server.add_insecure_port(f"0.0.0.0:{args.port}")
    server.start()
    print(f"serving {NAME} on port {args.port}", flush=True)
    server.wait_for_termination()


if __name__ == "__main__":
    main()
