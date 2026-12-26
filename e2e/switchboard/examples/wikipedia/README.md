<!-- SPDX-License-Identifier: Apache-2.0 -->

# wikipedia example: an agent that can only read Wikipedia

Claude Code runs in a sandbox with `--dangerously-skip-permissions`, so it
never asks before running a command or fetching a URL. The middleware,
[middleware.py](middleware.py), decides where it can go instead: it allows
Claude's model calls, Wikipedia searches, and GETs of Wikipedia articles, and
denies everything else. It writes every request to a log.

| Request | Middleware | The sandbox gets |
|---|---|---|
| `POST api.anthropic.com/v1/messages` | allows it (`model_api`) | the model's answer |
| Any other `api.anthropic.com` request | denies it | `403`, `anthropic_path_not_allowed` |
| Searches: `GET /w/api.php?action=opensearch`, `action=query&list=search`, `/w/rest.php/v1/search/page`, `/w/index.php?search=…`, `/wiki/Special:Search` | allows it (`search`) | Wikipedia's results |
| Articles: `GET /wiki/<title>`, `/api/rest_v1/page/summary/<title>`, `/w/rest.php/v1/page/<title>`, `/w/api.php?action=parse` or `action=query&prop=extracts`, `/w/index.php?action=raw` | allows it (`article`) | the article |
| Talk, user, and other non-article pages, such as `/wiki/User:…` | denies it | `403`, `path_not_allowed` |
| Any other Wikipedia path or view, such as `/w/index.php?action=edit` or `/wiki/<title>?action=history` | denies it | `403`, `path_not_allowed` |
| A query that repeats a key, such as `action=opensearch&action=query` | denies it | `403`, `path_not_allowed`. MediaWiki would act on the last one |
| Any Wikipedia request that is not a GET | denies it | `403`, `method_not_allowed` |
| Any other host, such as `example.com` | never sees it | OpenShell refuses the connection: `connect` fails with "Permission denied", and the sandbox log records `NET:OPEN DENIED` |

Each line of the request log, `requests.jsonl`, looks like this:

```json
{"time": "2026-12-26T01:10:39.407+00:00", "request_id": "8618c54b-…", "sandbox": "sb-1-9373", "binary": "/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe", "ancestors": [], "method": "POST", "host": "api.anthropic.com", "path": "/v1/messages", "query": "beta=true", "decision": "pass", "reason": "model_api"}
```

## Run

```shell
e2e/switchboard/test.sh --example wikipedia                  # curl checks only
ANTHROPIC_API_KEY=sk-ant-… E2E_SANDBOX_IMAGE=ml-sandbox \
  e2e/switchboard/test.sh --example wikipedia                # curl checks, then Claude Code
```

The curl checks run in the default image. `E2E_SANDBOX_IMAGE=ml-sandbox` builds
[e2e/ml-sandbox](../../../ml-sandbox), which has Claude Code, inside the test
container. The first build takes a few minutes. Claude Code then gets this task:
search Wikipedia for Alan Turing, quote his article, and try `example.com`. The
test prints Claude's answer and checks the request log. Without
`ANTHROPIC_API_KEY`, Claude still reaches the API through the middleware and
gets an invalid-key error.

`binary` is the program that opened the connection, and `ancestors` the
programs that started it, so a `curl` run by Claude lists Claude Code there.
`E2E_SANDBOX_IMAGE=ml-sandbox` works only in container mode, not with
`--host`.

Add `--keep` to leave the stack running and give Claude your own tasks. The
command to reach the sandbox is printed at the end.

## How it is put together

- [policy.yaml](policy.yaml) lets any request to `*.wikipedia.org` and
  `api.anthropic.com` reach the middleware, and attaches the middleware to
  both. Hosts it does not name are refused by OpenShell before any request is
  sent, so they never reach the middleware or its log.
- The policy names `curl` and Claude Code's real binary. A binary also covers
  the processes it starts, so the `curl` that Claude's Bash tool runs is
  admitted too, and the middleware alone decides its requests.
- [provider.yaml](provider.yaml) is a provider profile for Claude Code
  installed with npm. The sandbox only sees a placeholder for the API key.
  OpenShell writes the real key into the request after the middleware has seen
  it, so the key never reaches the middleware or its log.
- Claude Code runs with `--disallowedTools WebSearch`. Its WebSearch tool
  searches on Anthropic's servers, not from the sandbox, so the middleware
  could not see or stop it.
- Claude Code runs with `--settings '{"skipWebFetchPreflight": true}'`. Otherwise
  its WebFetch tool first asks `api.anthropic.com/api/web/domain_info`, which
  the middleware denies.
- `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` turns off Claude Code's
  telemetry and update checks. On startup it still asks for
  `/api/claude_code/settings` and `/api/claude_code/policy_limits`. The
  middleware denies both, and Claude Code carries on without them.

The middleware decides from the request line alone: method, host, path, and
query. It does not read request bodies, so it cannot tell what Claude sends to
the model.
