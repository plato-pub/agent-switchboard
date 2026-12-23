<!-- SPDX-License-Identifier: Apache-2.0 -->

# Switchboard end-to-end example

A sandbox runs `curl` against `https://httpbin.org`. Every request to that host
goes to a small gRPC middleware service, [middleware.py](middleware.py), before
it leaves OpenShell. The service answers some requests itself with fake data and
refuses one, and lets the rest reach httpbin.org.

| Call from the sandbox | Middleware | The sandbox gets |
|---|---|---|
| `GET /get` | passes it through | httpbin.org's echo of the request |
| `GET /status/418` | passes it through | httpbin.org's `418 I'm a teapot` |
| `GET /uuid` | answers it | `{"uuid": "00000000-0000-4000-8000-000000000000"}`; the real one is random |
| `POST /post` | answers it | `201` with `{"order_id": "FAKE-0001", ...}` and `Set-Cookie: order=FAKE-0001`. The request never reaches httpbin.org |
| `GET /image/png` | answers it | A file download: `curl -OJ` saves `fake.png`, a 1x1 PNG, instead of httpbin.org's picture. The test checks its SHA-256 |
| `DELETE /delete` | denies it | `403 Forbidden` with `"error": "middleware_denied"` and the reason code `deletes_not_allowed`. The policy allows the call, so the middleware made the denial. The request never reaches httpbin.org |

## Files

- [policy.yaml](policy.yaml): the sandbox policy. It allows the six calls and
  attaches the `fake-answers` middleware to `httpbin.org`.
- [middleware.py](middleware.py): the middleware service. The `FAKE` table lists
  the requests it answers and their answers; the `DENY` table lists the requests
  it refuses and the reason code for each. It generates its gRPC code from
  [`proto/`](../../proto) when it starts.
- [install-prereqs.sh](install-prereqs.sh): installs what `test.sh` needs.
- [test.sh](test.sh): builds the gateway and CLI, starts the middleware, a
  gateway, and a sandbox, runs the six calls, and checks the answers.

## Run

Install the prerequisites first, on macOS with Homebrew or on Debian/Ubuntu.
The script installs Rust, `uv`, `mise` and the tools pinned in `mise.toml`, and
`z3`, `jq` and `openssl`. With `--driver podman` it also installs and starts
Podman. It builds the Docker or Podman compute driver from
[ai-openshell/desktop](https://github.com/ai-openshell/desktop), and the Linux
`openshell-sandbox` binary. It does not install Docker. `--check` only reports
what is missing.

```shell
e2e/switchboard/install-prereqs.sh --check                   # report only
e2e/switchboard/install-prereqs.sh                           # for Docker
e2e/switchboard/install-prereqs.sh --driver podman           # for Podman
```

Then run the example:

```shell
e2e/switchboard/test.sh                       # Docker
E2E_DRIVER=podman e2e/switchboard/test.sh     # Podman
e2e/switchboard/test.sh --keep                # keep the stack running afterwards
```

The sandbox image is `buildpack-deps:bookworm-curl`, the official Debian image
with `curl`. Set `E2E_SANDBOX_IMAGE` to use another image whose `curl` is at
`/usr/bin/curl`. Alpine-based images, such as `curlimages/curl`, did not start
as sandboxes in our runs. Run `test.sh --help` for the other settings.

To fake or deny another call, add it to `FAKE` or `DENY` in `middleware.py`
and allow it in `policy.yaml`.
