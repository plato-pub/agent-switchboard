<!-- SPDX-License-Identifier: Apache-2.0 -->

# Switchboard end-to-end examples

Each example runs a sandbox whose outgoing HTTP requests go to a small gRPC
middleware service before they leave OpenShell. The service decides each
request: allow it, answer it with its own data, or deny it. It also
writes every request it decides to a log, one JSON line each.

| Example | What the middleware does |
|---|---|
| [httpbin](examples/httpbin/README.md) (default) | Answers some `https://httpbin.org` calls with fake data, denies one, and lets the rest through. |

To run Claude Code or Codex yourself behind rules you write in a text file, see
[agents](agents/README.md).

## Files

- `examples/<name>/`: one example. [policy.yaml](examples/httpbin/policy.yaml) is
  the sandbox policy that attaches the middleware to some hosts,
  [middleware.py](examples/httpbin/middleware.py) is the middleware service, and
  [checks.sh](examples/httpbin/checks.sh) makes the calls and checks the answers.
- [middleware_kit.py](middleware_kit.py): what every middleware shares. It
  generates the gRPC code from [`proto/`](../../proto), serves it, and writes
  the request log. An example only writes `decide()`.
- [test.sh](test.sh): the command to run. It builds one image with
  [Containerfile](Containerfile), from this checkout plus the Podman compute
  driver from a pinned commit of `ai-openshell/desktop`, and runs it. Inside, Podman runs
  the sandboxes, and [runner.sh](runner.sh) starts the middleware, a gateway,
  and a sandbox through [checks.sh](checks.sh), which then runs the example's
  checks.
- [engine.sh](engine.sh), [setup.sh](setup.sh) and [stack.sh](stack.sh): the
  steps that `test.sh` and the agent scripts share. They find the container
  engine and build the image, start Podman inside the container, and start the
  middleware and gateway.
- [publish.sh](publish.sh): pushes the image to GitHub's container registry.

## Run

The only thing to install is Docker (Docker Desktop or Docker Engine) or
Podman, running with at least 4 GiB of memory. The build downloads from
GitHub, crates.io, Docker Hub and PyPI. On Windows, run it in WSL2.
With Podman on macOS or Windows, the scripts raise a smaller machine to 4 GiB
themselves, which restarts it. They don't do that while containers are running
on it, and print the command to run instead. Docker Desktop's memory is under
Settings > Resources.

```shell
e2e/switchboard/test.sh                       # the httpbin example
e2e/switchboard/test.sh --keep                # leave the stack running to try calls yourself
```

The first run builds the gateway, CLI, supervisor, sandbox, and compute driver
from source inside the image. The [top-level README](../../README.md) says how
long that took us, and how to use a prebuilt image instead. Later runs reuse
the image. The pass-through calls need `https://httpbin.org` to be reachable from your
network. The container runs privileged, because Podman inside it runs the
sandboxes. `test.sh` prints the folder on this machine that holds the
request log, `requests.jsonl`. When a check fails, the folder also keeps the
gateway, middleware, and setup logs.

The image is `localhost/switchboard-e2e:latest`, and the volume
`switchboard-e2e-storage` keeps the sandbox images between runs. To remove
them, run `docker` or `podman` with `image rm localhost/switchboard-e2e:latest`
and `volume rm switchboard-e2e-storage`.

To share the image, `e2e/switchboard/publish.sh` pushes it to
`ghcr.io/<you>/switchboard-e2e`, tagged `latest` and with the commit the image
was built from. It refuses an image built from uncommitted changes; `--build`
builds a fresh one first. It signs in with the `gh` CLI, or `GHCR_TOKEN`, and
needs the `write:packages` scope. The package starts private; make it public
in its settings on GitHub. Others then skip the build with
`E2E_IMAGE=ghcr.io/<you>/switchboard-e2e:latest`. The image runs only on the
architecture it was built on.

The scripts start the gateway with `OPENSHELL_TELEMETRY_ENABLED=false`.
OpenShell otherwise reports anonymous usage to its own project (see
[README.openshell.md](../../README.openshell.md)), and these binaries are a
fork's. The image holds the Apache license and the third-party notices under
`/opt/switchboard`; its Debian packages keep theirs under `/usr/share/doc`,
and their source is in Debian's archives.

The sandbox image is `buildpack-deps:bookworm-curl`, the official Debian image
with `curl`. Run `test.sh --help` for the settings.

To add an example, copy one under `examples/` and change its `decide()`,
policy, and checks.
