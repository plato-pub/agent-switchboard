<!-- SPDX-License-Identifier: Apache-2.0 -->

# Coding agents behind access rules

[claude.sh](claude.sh) and [codex.sh](codex.sh) run Claude Code or Codex in an
OpenShell sandbox with their permission prompts skipped. The agent can run any
command, but every HTTP request it makes goes to [gate.py](gate.py), which
allows or denies it by the rules in [access.txt](access.txt).

```shell
e2e/switchboard/agents/claude.sh ~/.claude "$PWD"
e2e/switchboard/agents/codex.sh ~/.codex "$PWD"
e2e/switchboard/agents/claude.sh --access my-rules.txt ~/.claude "$PWD" -- -p "summarize README.md"
e2e/switchboard/agents/codex.sh ~/.codex "$PWD" -- exec "summarize README.md"
```

The first argument is the agent's config folder and the second is the folder
it works in. Both are mounted into the sandbox, and the agent reads and writes
them directly. Arguments after `--` go to the agent. Like `test.sh`, the
scripts need only Docker or Podman with 4 GiB of memory, and raise a smaller
Podman machine to 4 GiB themselves. The first run builds
the switchboard image and the [ml-sandbox](../../ml-sandbox) image, which takes
30 minutes or more. Later runs start in seconds.

## Access rules

Each line of the access file is a rule:

```text
allow|disallow METHOD PATTERN
```

- `METHOD` is an HTTP method, or `*` for any.
- `PATTERN` is matched against the request's URL without the scheme:
  `host/path?query`. `*` matches any characters, so `*.google.com` matches
  every subdomain of google.com. A pattern without a `/` matches the host
  alone, with any path.
- A pattern that starts with `~` is a Python regular expression, matched
  against the whole `host/path?query`.
- The first rule that matches decides. A request that no rule matches is
  denied.
- Lines starting with `#` are comments.

For example:

```text
disallow POST *.google.com/upload*
allow GET *.google.com
allow * api.anthropic.com
allow GET ~github\.com/[^/]+/[^/]+/raw/.*
```

The sandbox gets `403` with `"error": "middleware_denied"` and a reason code:
`disallowed_by_line_N` for a `disallow` rule, or `no_matching_rule`.

`gate.py` rereads the file every 2 seconds. When the new version has a
mistake, it keeps the previous rules and says why in `middleware.log`. The
default file allows each agent's model API and sign-in, `GET` from Wikipedia,
and `GET` from PyPI.

## What reaches the rules

OpenShell sends a request to the middleware only if the sandbox policy names
its host. The scripts write that policy from the access file, and push a new
one within seconds when the file names other hosts. A host that no rule
names is refused before any request is sent. The agent's connection then
fails with "Permission denied", and the request does not reach the request
log.

The policy can't name every host a pattern matches:

- `*.example.com` is fine.
- A regular expression, or a pattern such as `*.com` with fewer than three
  labels, can't be named. `gate.py` warns, and only hosts that other rules
  name reach those rules.

## Logs

Each run writes to `${XDG_STATE_HOME:-~/.local/state}/switchboard/<agent>-<time>/`.

- `requests.jsonl` has one line per request, with `binary` and `ancestors`, the
  method, host, path and query, the decision, and the rule that made it.
- `middleware.log`, `gateway.log` and `setup.log` hold the rest.

The script prints the log's path when the agent exits.

## Test

`test-codex.sh [CONFIG_DIR]` drives Codex in tmux through two turns: it
searches Wikipedia with curl, fetches an article, and tries a POST. It then
checks `requests.jsonl` for the passed search and fetch and the denied POST,
and saves the screen to `transcript.txt` beside it. It needs tmux, uses your
sign-in (default `~/.codex`), and adds a session to Codex's history. Codex's
own web search runs on OpenAI's servers, out of the middleware's sight, so the
test does not use it.

## Notes

- **Signing in:** the agent signs in from its config folder.
  - Codex keeps its sign-in in `~/.codex/auth.json` on every platform.
  - Claude Code on macOS keeps its sign-in in the Keychain, not in
    `~/.claude`. Sign in once inside the sandbox with `/login`, which writes
    `.credentials.json` into the config folder. Alternatively, pass a separate
    config folder whose `settings.json` sets `env.ANTHROPIC_API_KEY`.
  - The sign-in is inside the sandbox, so the agent can read it.
- **Web search:**
  - Claude Code runs with `--disallowedTools WebSearch`, because that tool
    searches from Anthropic's servers, where the rules can't see it.
  - Codex's `--search` has the same problem, and it is off unless you pass it.
- **Codex's WebSocket:** Codex first tries a WebSocket to its model API. The
  REST rules refuse it, so Codex spends a few seconds retrying, then falls back
  to HTTPS.
- **File ownership:** on Linux, the sandbox user takes the work folder owner's
  uid, so the agent's files belong to you. Docker Desktop and Podman machines
  handle ownership themselves.
- **Edits:** the scripts in this checkout are mounted over the image's copies,
  so edits to them take effect without a rebuild. Set `E2E_REBUILD=1` after
  changing OpenShell itself.
