# SPDX-License-Identifier: Apache-2.0

"""Shared plumbing for the switchboard example middleware services.

An example defines one function, decide(target, context), that returns the
answer to a request: allow(), deny(...) or respond(...). serve() runs the gRPC
service that OpenShell calls, prints each decision, and appends it as one JSON
line to the request log.
"""

import argparse
import datetime
import importlib.resources
import json
import pathlib
import sys
import tempfile
import threading
from concurrent import futures

import grpc
from grpc_tools import protoc

PROTO_DIR = pathlib.Path(__file__).resolve().parents[2] / "proto"
CAPABILITIES = [
    "openshell.supervisor-middleware.contract",
    "openshell.supervisor-middleware.http-hooks",
]


def _load_protos():
    """Generate the gRPC modules from OpenShell's proto files."""
    out = tempfile.mkdtemp(prefix="switchboard-middleware-")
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


ext, pb, rpc = _load_protos()


def allow(reason=""):
    """Let the request continue to its server unchanged."""
    return "pass", reason, pb.HttpRequestHookResult(
        preflight_result=pb.HttpPreflightResult(continue_without_body=pb.HttpContinue())
    )


def deny(reason_code, reason=""):
    """Refuse the request: the sandbox gets OpenShell's 403 with reason_code."""
    return "deny", reason_code, pb.HttpRequestHookResult(
        deny=pb.HttpDenial(
            diagnostics=pb.MiddlewareDiagnostics(reason_code=reason_code, reason=reason)
        )
    )


def respond(status, headers, body, reason=""):
    """Answer the request here; it never reaches its server."""
    return "fake", reason, pb.HttpRequestHookResult(
        respond=pb.HttpSuppliedResponse(
            status_code=status,
            headers=[pb.HttpHeader(name=n, value=v) for n, v in headers.items()],
            body=body,
        )
    )


class _Service(rpc.SupervisorMiddlewareServicer, rpc.HttpHooksServicer):
    def __init__(self, name, decide, log_path):
        self.name = name
        self.decide = decide
        self.log_path = log_path
        self.lock = threading.Lock()

    def Describe(self, request, context):
        return pb.MiddlewareManifest(
            name=self.name,
            bindings=[
                pb.MiddlewareBinding(
                    operation=pb.SUPERVISOR_MIDDLEWARE_OPERATION_HTTP_REQUEST,
                    phase=pb.SUPERVISOR_MIDDLEWARE_PHASE_PRE_CREDENTIALS,
                )
            ],
            extension=ext.PeerMetadata(
                protocol_version=ext.ProtocolVersion(major=1, minor=0),
                implementation_name=self.name,
                implementation_version="0.1.0",
                supported_capabilities=CAPABILITIES,
                required_capabilities=CAPABILITIES,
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
            request_context = event.preflight.context
            decision, reason, result = self.decide(target, request_context)
            self._record(target, request_context, decision, reason)
            yield result
            return

    def _record(self, target, context, decision, reason):
        query = f"?{target.query}" if target.query else ""
        print(f"{decision} {target.method} {target.host}{target.path}{query}", flush=True)
        if not self.log_path:
            return
        entry = {
            "time": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds"),
            "request_id": context.request_id,
            "sandbox": context.sandbox,
            "binary": context.originating_process.binary,
            "ancestors": list(context.originating_process.ancestors),
            "method": target.method,
            "host": target.host,
            "path": target.path,
            "query": target.query,
            "decision": decision,
            "reason": reason,
        }
        # gRPC runs handlers on several threads; keep each line whole.
        with self.lock, open(self.log_path, "a", encoding="utf-8") as log:
            log.write(json.dumps(entry) + "\n")


def serve(name, decide, description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--port", type=int, default=50051)
    parser.add_argument("--log", help="append one JSON line per request to this file")
    args = parser.parse_args()
    server = grpc.server(futures.ThreadPoolExecutor(max_workers=16))
    service = _Service(name, decide, args.log)
    rpc.add_SupervisorMiddlewareServicer_to_server(service, server)
    rpc.add_HttpHooksServicer_to_server(service, server)
    server.add_insecure_port(f"0.0.0.0:{args.port}")
    server.start()
    print(f"serving {name} on port {args.port}", flush=True)
    server.wait_for_termination()
