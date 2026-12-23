<!-- SPDX-License-Identifier: Apache-2.0 -->

# Switchboard responder

An example middleware service that answers every request it receives, in place
of the original server. It returns the `respond` result of the HTTP request
hook at preflight.

The policy sets the answer in the middleware's `config`:

```yaml
config:
  status: 200                 # default 200
  body: "simulated answer\n"  # default empty
  headers:                    # optional
    content-type: text/plain
    set-cookie: session=simulated
  delay_seconds: 0            # optional wait before answering
```

The answer also carries `x-switchboard-request: <method> <host><path>`, so you
can see which request the service answered. A `delay_seconds` longer than the
service's `timeout` in the gateway config makes the request fail closed.

## Run it

`smoke.sh` builds the gateway, CLI, supervisor image and this service, starts
them, and creates a sandbox with [policy.yaml](policy.yaml):

```shell
examples/switchboard-responder/smoke.sh          # keep running; prints curl commands to try
examples/switchboard-responder/smoke.sh --test   # run the checks, then stop
```

It runs `curl -i https://<host>/anything` in the sandbox for these hosts:

| Host | Expected |
|---|---|
| `httpbin.org` | The responder's answer |
| `nowhere.invalid` | A DNS error: OpenShell answers the sandbox's DNS queries and refuses a name that does not resolve |
| `host.openshell.internal:18082` | The responder's answer. A local server the script starts on that port counts connections and must receive none |
| `httpbingo.org` | The real server's answer: the host is outside the responder's selector |

Set `RESPONDER_SMOKE_DRIVER=podman` to use Podman instead of Docker. To try an
answer slower than 30 seconds, set `RESPONDER_SMOKE_TIMEOUT=60s` and point
`RESPONDER_SMOKE_POLICY` at a copy of the policy with `delay_seconds: 45`. Run
`smoke.sh --help` for the other settings.
