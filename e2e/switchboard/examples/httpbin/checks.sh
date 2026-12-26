# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash

# httpbin example checks, sourced by ../../checks.sh: which httpbin.org calls
# get fake answers, which are denied, and which reach httpbin.org.

PASS_THROUGH_HINT="This call goes to the real https://httpbin.org: check that it is up and reachable from this network."
KEEP_HINT="For example: ... -- curl -sS -i https://httpbin.org/uuid"

run_checks() {
  check "GET /get passes through to httpbin.org" \
    "HTTP/1.1 200" '"url": "https://httpbin.org/get"' -- https://httpbin.org/get
  check "GET /status/418 passes through to httpbin.org" \
    "HTTP/1.1 418" -- https://httpbin.org/status/418
  check "GET /uuid gets the fake answer" \
    "HTTP/1.1 200" '"uuid": "00000000-0000-4000-8000-000000000000"' -- https://httpbin.org/uuid
  check "POST /post gets the fake answer" \
    "HTTP/1.1 201" "set-cookie: order=FAKE-0001" '"order_id": "FAKE-0001"' -- \
    -X POST -H 'content-type: application/json' -d '{"item":"book"}' https://httpbin.org/post
  check "DELETE /delete is denied by the middleware" \
    "HTTP/1.1 403" "middleware_denied" "deletes_not_allowed" -- -X DELETE https://httpbin.org/delete

  # The fake file is a 1x1 PNG; httpbin.org's own /image/png is a larger picture.
  local sha=6b7fa434f92a8b80aab02d9bf1a12e49ffcae424e4013a1c4f68b67e3d2bbcd0 download
  download="$(in_sandbox sh -c 'cd "$HOME" && curl -sS -OJ --max-time 30 https://httpbin.org/image/png && sha256sum fake.png')"
  if grep -q "^$sha  fake.png" <<<"$download"; then
    pass "GET /image/png downloads the fake file"
  else
    fail "GET /image/png downloads the fake file" "$download"
  fi
}
