# /// script
# requires-python = ">=3.10"
# dependencies = ["grpcio>=1.66", "grpcio-tools>=1.66"]
# ///
# SPDX-License-Identifier: Apache-2.0

"""A middleware service that answers some httpbin.org requests with fake data.

OpenShell calls it over gRPC for every request to a host the policy attaches it
to. A request listed in FAKE gets the fake answer, and one listed in DENY is
refused; neither reaches its server. Any other request continues to its server
unchanged.

Run with: uv run middleware.py --port 50051
"""

import base64
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2]))
from middleware_kit import allow, deny, respond, serve  # noqa: E402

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


def decide(target, context):
    key = (target.method, target.host, target.path)
    if key in DENY:
        return deny(DENY[key])
    if key in FAKE:
        return respond(*FAKE[key])
    return allow()


if __name__ == "__main__":
    serve("switchboard-e2e/fake-answers", decide, __doc__.splitlines()[0])
