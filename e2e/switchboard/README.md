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
- [test.sh](test.sh): the command to run. It builds one image from this
  checkout with [Containerfile](Containerfile) and runs it. Inside, Podman runs
  the sandboxes, and [runner.sh](runner.sh) starts the middleware, a gateway,
  and a sandbox through [checks.sh](checks.sh), which makes the six calls and
  checks the answers.
- [install-prereqs.sh](install-prereqs.sh) and [host.sh](host.sh): the
  `test.sh --host` mode, which builds and runs on this machine instead.

## Run

The only requirement is a running Docker or Podman with at least 4 GiB of
memory: Docker Desktop or Docker Engine, or Podman. On Windows, run it in WSL2.
With Podman on macOS or Windows, create the machine with enough memory:

```shell
podman machine init --memory 4096 && podman machine start
# or, for a machine that already exists:
podman machine stop && podman machine set --memory 4096 && podman machine start
```

```shell
e2e/switchboard/test.sh           # build, run the checks, clean up
e2e/switchboard/test.sh --keep    # leave the stack running to try calls yourself
```

The first run builds the gateway, CLI, supervisor, sandbox, and compute driver
from source inside the image, which takes 30 minutes or more on a 4 GiB
machine. Later runs reuse the build cache and take a minute or two. The
pass-through calls need `https://httpbin.org` to be reachable from your
network. The container runs privileged, because Podman inside it runs the
sandboxes. When a check fails, `test.sh` prints the folder on this machine
that holds the logs.

The image is `localhost/switchboard-e2e:latest`, and the volume
`switchboard-e2e-storage` keeps the sandbox images between runs. To remove
them, run `docker` or `podman` with `image rm localhost/switchboard-e2e:latest`
and `volume rm switchboard-e2e-storage`.

`test.sh --host` builds with Rust on this machine instead, which is faster when
you change OpenShell's code. Install what it needs once with
`e2e/switchboard/install-prereqs.sh` (macOS with Homebrew, or Debian/Ubuntu;
`--check` reports without installing).

The sandbox image is `buildpack-deps:bookworm-curl`, the official Debian image
with `curl`. Set `E2E_SANDBOX_IMAGE` to use another image whose `curl` is at
`/usr/bin/curl`. Alpine-based images, such as `curlimages/curl`, did not start
as sandboxes in our runs. Run `test.sh --help` for the other settings.

To fake or deny another call, add it to `FAKE` or `DENY` in `middleware.py`
and allow it in `policy.yaml`.
