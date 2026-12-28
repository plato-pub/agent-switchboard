<!-- SPDX-License-Identifier: Apache-2.0 -->

# OpenShell Switchboard

A fork of [OpenShell](README.openshell.md) that puts an external gRPC service
in charge of a sandbox's outgoing HTTP calls. OpenShell's supervisor
middleware can already allow, deny, or rewrite a call. Switchboard adds the
missing piece: the service can **answer the call itself**, and OpenShell then
never connects to the original server. That makes it possible to fake or
simulate any web service an agent talks to.

## Why

Agents should be able to do real work without being able to do harm. The
permissions an agent enforces on itself don't deliver that:

- They are often meaningless: an agent that is refused one way can choose to
  work around it another way.
- They hinder work: the agent keeps stopping to ask for permission.

Switchboard enforces access from outside the agent, in the sandbox. You write
down the external access the work needs, and nothing else gets out. For
example:

- the agent's own model API, and nothing sent to it that looks like personal
  data;
- reading Wikipedia or documentation, but not posting to it;
- downloading packages from PyPI, but not uploading any.

The agent can then run in its most permissive mode, with every prompt skipped,
because the sandbox enforces the limits, not the agent.

## What changed in OpenShell


- The middleware can return a complete response (`respond`) before the request
  goes out, with any status and any header an app server would set, cookies
  included.
- OpenShell connects to the original server only when it forwards a request.
- The service can take up to 300 seconds to answer.

## Run Codex or Claude Code on macOS

The agent runs with all its permission prompts skipped, inside a sandbox where
every HTTP request it makes is checked against rules in a text file.

```shell
brew install podman
git clone <this repository> && cd openshell-switchboard
e2e/switchboard/agents/codex.sh ~/.codex ~/my-project
e2e/switchboard/agents/claude.sh ~/.claude ~/my-project
```

The first argument is the agent's config folder and the second is the folder it
works in; the agent reads and writes both. Arguments after `--` go to the agent,
for example `codex.sh ~/.codex . -- exec "summarize README.md"`.

- **The first run takes 30 minutes or more.** It creates or starts the Podman
  machine, raises it to 4 GiB of memory, and builds everything from source.
  Later runs start in seconds. If someone has published the image, set
  `E2E_IMAGE=ghcr.io/<owner>/switchboard-e2e:latest` to skip the build.
- **Signing in:** Codex uses `~/.codex/auth.json`, so run `codex login` on the
  Mac first. Claude Code keeps its macOS sign-in in the Keychain, so run
  `/login` once inside the sandbox.
- **Folders on an external disk:** Podman's VM sees only `/Users`, `/private`
  and `/var/folders`. The scripts name any folder it can't see and print the
  command that recreates the machine with `/Volumes` shared.

The scripts also support Docker Desktop, and Linux with Docker or Podman;
those paths are less tested.

## Access rules

[access.txt](e2e/switchboard/agents/access.txt) holds one rule per line, and
the first rule that matches wins:

```text
allow|disallow METHOD PATTERN
check METHOD PATTERN SCRIPT
check POST chatgpt.com/backend-api/codex/responses pii_check.py
disallow POST *.google.com/upload*
allow GET *.google.com
allow * api.openai.com
```

- `METHOD` is an HTTP method or `*`. `PATTERN` matches `host/path?query`,
  where `*` matches anything; without a `/` it matches the host alone. A `~`
  prefix makes it a regular expression.
- A request no rule matches, or a `disallow` rule matches, gets `403` with a
  reason code.
- A `check` rule pipes the request body to a script, and lets the request
  through only if the script exits 0. The example
  [pii_check.py](e2e/switchboard/agents/pii_check.py) reads what Codex sends
  its model and rejects a last message, a prompt or a tool result, that looks
  like personal data. Its rule is in `access.txt`, commented out.
- Edits take effect within seconds, without restarting the agent. Pass
  `--access FILE` to use another file. The default allows each agent's model
  API, GET from Wikipedia, and GET from PyPI.

Each run logs every request, with the decision and the process that made it,
to `~/.local/state/switchboard/<agent>-<time>/requests.jsonl`.

## Tests

```shell
e2e/switchboard/test.sh                # curl in a sandbox: httpbin.org calls allowed, answered, denied
e2e/switchboard/agents/test-codex.sh   # a five-turn Codex conversation in tmux, with the PII check on
```

`test-codex.sh` needs tmux and a Codex sign-in. Codex reads Wikipedia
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

The Rust changes have unit tests in `openshell-supervisor-network` and
`openshell-supervisor-middleware`: run `cargo test -p` with either.

## More

- [e2e/switchboard/agents](e2e/switchboard/agents/README.md): rules, logs,
  and agent notes in detail.
- [e2e/switchboard](e2e/switchboard/README.md): the end-to-end examples and
  how to write a middleware service.
- [e2e/ml-sandbox](e2e/ml-sandbox/README.md): the sandbox image, with Python,
  PyTorch, Claude Code and Codex.
- [docs/switchboard](docs/switchboard/README.md): goals and design decisions.
- [README.openshell.md](README.openshell.md): OpenShell itself.

Apache-2.0, like OpenShell. See [LICENSE](LICENSE).
