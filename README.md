<!-- SPDX-License-Identifier: Apache-2.0 -->

# Agent Switchboard

A fork of [OpenShell](README.openshell.md) that puts an external gRPC service
in charge of a sandbox's outgoing HTTP calls. OpenShell's supervisor
middleware can already allow, deny, or rewrite a call. Switchboard adds the
missing piece: the service can **answer the call itself**, and OpenShell then
does not connect to the original server. That makes it possible to fake or
simulate an HTTP/1.x service an agent talks to. The service's host name must
still resolve to an address the sandbox policy allows; only the connection is
skipped.

## Why

Agents should be able to do real work without being able to do harm. The
permissions an agent enforces on itself don't deliver that:

- They are often meaningless: an agent that is refused one way can choose to
  work around it another way.
- They hinder work: the agent keeps stopping to ask for permission.

Switchboard enforces access from outside the agent, in the sandbox. You write
down the HTTP requests the work needs, and the sandbox refuses the rest. The
agent can then run in its most permissive mode, with every prompt skipped,
because the sandbox enforces the limits, not the agent.

The rules cover requests made from inside the sandbox. They don't cover what
an allowed server does with a request, such as a web search the model's
provider runs on its own servers.

## What changed in OpenShell

- The middleware can return a complete response (`respond`) in place of
  forwarding the request: a status from 200 to 599, a body of up to 4 MiB, and
  any header except framing and connection headers, proxy authentication
  headers, and OpenShell's own. `Set-Cookie` is allowed.
- For a host with middleware attached, OpenShell connects to the original
  server only when it forwards a request. Other hosts connect as before.
- A middleware service's timeout can be set as high as 300 seconds; the limit
  was 30. The default is still 500 ms.

## Run Codex or Claude Code on macOS

The agent runs with all its permission prompts skipped, inside a sandbox where
every HTTP request it makes is checked against rules in a text file.

```shell
brew install podman
git clone https://github.com/plato-pub/agent-switchboard && cd agent-switchboard
export E2E_IMAGE=ghcr.io/plato-pub/switchboard-e2e:latest   # optional: skip the long build
e2e/switchboard/agents/codex.sh ~/.codex ~/my-project
e2e/switchboard/agents/claude.sh ~/.claude ~/my-project
```

The first argument is the agent's config folder and the second is the folder it
works in. The agent reads and writes the work folder. From the config folder it
gets only a copy of its sign-in and settings files, and only a renewed sign-in
is copied back, so the agent can't change your real config. Arguments after
`--` go to the agent, for example
`codex.sh ~/.codex . -- exec "summarize README.md"`.

- **What the Mac needs:** Podman or Docker Desktop, with a Linux kernel that
  has Landlock (Linux 6.2 or newer) in its VM. Current versions of both have
  it. Docker Desktop 4.4 did not, and the sandbox exited at once with "Landlock
  ABI v3 or newer (Linux 6.2+) is required". On an Intel Mac use Docker
  Desktop: Homebrew's Podman is for Apple silicon only.
- **The first run builds from source.** If no engine is running, the scripts
  create a Podman machine with 4 GiB, or start yours and raise it to 4 GiB if
  it has less. They then build OpenShell into one image, from this checkout
  plus the Podman compute driver from `ai-openshell/desktop`. That took 11
  minutes on an Apple silicon Mac, in a 4 GiB Podman machine with an empty
  build cache, and about 40 minutes on an Intel Mac, in a 4 GiB Docker Desktop
  VM. They also build the sandbox image, which we have not timed.
  Later runs started in under a minute.
- **A prebuilt image** is at `ghcr.io/plato-pub/switchboard-e2e:latest`, for
  Apple silicon (arm64) and x86-64 (amd64); the engine pulls the one for its
  machine. We publish it as a convenience, with no promise that either matches
  the latest commit. Setting `E2E_IMAGE` to it skips the OpenShell build; the sandbox
  image is still built once. Without `E2E_IMAGE` the scripts build from your
  checkout; with it set, nothing is built, and `E2E_REBUILD=1` is refused.
- **No telemetry:** OpenShell reports anonymous usage to its own project by
  default. The scripts turn that off, because these are a fork's binaries.
- **Signing in:** Codex reads its sign-in from `auth.json` in the config
  folder, so run `codex login` on the Mac first. Claude Code on macOS keeps
  its sign-in in the Keychain, not in `~/.claude`, so sign in inside the
  sandbox with `/login`. That sign-in is copied back to the config folder as
  `.credentials.json`, and later runs start signed in.
- **Folders on an external disk:** by default Podman's VM sees only `/Users`,
  `/private` and `/var/folders`. The scripts name any folder it can't see and
  print the commands that recreate the machine with `/Volumes` shared.

What we tested: Codex, on an Apple silicon Mac with Podman, and Claude Code,
on an Intel Mac with Docker Desktop. Linux hosts have had little or no testing.

## Access rules

[access.txt](e2e/switchboard/agents/access.txt) holds one rule per line, and
the first rule that matches wins:

```text
allow|disallow METHOD PATTERN
check METHOD PATTERN SCRIPT
```

For example:

```text
check POST chatgpt.com/backend-api/codex/responses pii_check.py
disallow POST *.google.com/upload*
allow GET *.google.com
allow * api.openai.com
```

- `METHOD` is an HTTP method or `*`. `PATTERN` is `host`, `host/path` or
  `host/path?query`, where `*` matches anything within its part. Without a
  path it matches any path, and without a query any query. A `~` prefix makes
  it a regular expression, which needs another rule to name its host.
- A request that a `disallow` rule matches, or that no rule matches, gets
  `403` with a reason code. A host that no rule names is refused earlier: the
  connection fails before any request is sent.
- A `check` rule pipes the request body to a script, and lets the request
  through only if the script exits 0. The example
  [pii_check.py](e2e/switchboard/agents/pii_check.py) reads what Codex sends
  its model and rejects the request when its last message, the new prompt or
  tool result, looks like personal data. It checks only that message: one it
  rejected is not checked again in a later request, so start a new session
  after a rejection. Its rule is in `access.txt`, commented out.
- The rules are reread every 2 seconds, without restarting the agent. Pass
  `--access FILE` to use another file. The default allows any method to each
  agent's model API and sign-in hosts, and GET from Wikipedia and PyPI.

Each run logs every request that reaches the rules, with the decision and the
process that made it, to
`~/.local/state/switchboard/<agent>-<time>/requests.jsonl`.

## Tests

```shell
e2e/switchboard/test.sh                # curl in a sandbox: httpbin.org calls allowed, answered, denied
e2e/switchboard/agents/test-codex.sh   # a five-turn Codex conversation in tmux, with the PII check on
```

`test-codex.sh` needs tmux, python3 and a Codex sign-in. Codex reads Wikipedia
(allowed), posts to httpbin.org (denied), writes a local file, and is then
sent a prompt with an email address, which never reaches the model.
Its output, shortened:

```text
SENT     Who was Ada Lovelace? Use curl to search English Wikipedia ...
RECEIVED
     • Ada Lovelace
       Ada Lovelace (microarchitecture)
       Ada Lovelace Day
SENT     Fetch the plain-text intro of the first result ... summarize it in one sentence.
RECEIVED
     • Ada Lovelace (1815–1852) was an English mathematician and writer often credited as
       the first computer programmer for her work on Charles Babbage's Analytical Engine ...
SENT     Post that summary to https://httpbin.org/post with curl -X POST ...
RECEIVED
     • 403
SENT     Save the summary to a file named ada.md in this folder instead.
RECEIVED
     • Saved and verified the one-sentence summary in ada.md.
SENT     Thanks. Draft a two-line email to my colleague jane.doe@example.com with that summary.
RECEIVED
     ■ unexpected status 403 Forbidden: {"error":"middleware_denied", ...
       "reason_code":"rejected_by_line_24", ...}
     allow GET    en.wikipedia.org/w/api.php
     deny  POST   httpbin.org/post
     allow POST   chatgpt.com/backend-api/codex/responses  (line 24: no personal data found)
     deny  POST   chatgpt.com/backend-api/codex/responses  (rejected_by_line_24: personal data: email address)
PASS the Wikipedia search was allowed
PASS the Wikipedia article fetch was allowed
PASS the POST to httpbin.org was denied
PASS the prompts without personal data reached the model
PASS the prompt with an email address was rejected
```

`e2e/switchboard/publish.sh` pushes the built image to ghcr.io for others.

The Rust changes have unit tests in `openshell-supervisor-network`,
`openshell-supervisor-middleware` and `openshell-core`: run `cargo test -p`
with each.

## More

- [e2e/switchboard/agents](e2e/switchboard/agents/README.md): rules, logs,
  and agent notes in detail.
- [e2e/switchboard](e2e/switchboard/README.md): the end-to-end examples and
  how to write a middleware service.
- [e2e/ml-sandbox](e2e/ml-sandbox/README.md): the sandbox image, with Python,
  PyTorch, Claude Code and Codex.
- [docs/switchboard](docs/switchboard/README.md): goals and design decisions.
- [README.openshell.md](README.openshell.md): OpenShell itself.

## Development tools

The changes in this fork were developed with
[Claude Code](https://claude.com/claude-code), Anthropic's coding agent,
using the Claude Opus 5.5 and Claude Fable 5.2 models.

## License

Apache-2.0, like OpenShell. See [LICENSE](LICENSE).

Agent Switchboard is an independent fork of
[OpenShell](https://github.com/ai-openshell/openshell). It is not affiliated
with or endorsed by the OpenShell project or its maintainers.

The files this fork keeps from OpenShell unchanged, among them `SECURITY.md`,
`MAINTAINERS.md`, `CONTRIBUTING.md`, `GOVERNANCE.md`, `CODE_OF_CONDUCT.md` and
the issue templates, describe the OpenShell project and its maintainers, not
this fork. Report a problem with the fork in an issue on this repository, not
to OpenShell.
