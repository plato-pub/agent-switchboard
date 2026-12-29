# /// script
# requires-python = ">=3.10"
# dependencies = ["grpcio>=1.66", "grpcio-tools>=1.66"]
# ///
# SPDX-License-Identifier: Apache-2.0

"""A middleware service that decides each request from the rules in an access file.

Each line of the file is a rule:

    allow|disallow METHOD PATTERN
    check METHOD PATTERN SCRIPT [ARG...]

METHOD is an HTTP method, or * for any. PATTERN is host, host/path or
host/path?query, and * in it matches any characters. Each part is matched on
its own, so a * in the host never reaches into the path. A pattern without a
path matches any path, and one without a query matches any query. A pattern
that starts with ~ is a Python regular expression instead, matched against the
whole host/path?query. Blank lines and lines starting with # are ignored. The
first rule that matches decides; a request no rule matches is denied.

Before matching, the host is put in lowercase and the path is tidied the way
most servers read it (see normal_path), so that /a//b, /a/./b and /a/b/ do not
slip past a rule for /a/b.

A check rule runs SCRIPT with the request body on stdin. Exit 0 lets the
request through; any other exit rejects it, with the first line the script
prints as the reason. A script that crashes or takes longer than CHECK_TIMEOUT
seconds rejects it too. SCRIPT is looked up beside the access file, then beside
this file, then on PATH; a .py script runs with this Python.

The service rereads the file every REFRESH seconds and keeps the last good
rules when a new version does not parse. With --policy it prints, instead, a sandbox
policy that lets requests to the hosts the rules name reach the middleware.

Run with: uv run gate.py --access access.txt --port 50051 --log requests.jsonl
"""

import argparse
import json
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import sys
import threading
import time
from dataclasses import dataclass

ACTIONS = ("allow", "disallow", "check")
# Under the gateway's middleware timeout (stack.sh), so a slow script is
# reported as one.
CHECK_TIMEOUT = 20
REFRESH = 2
METHOD = re.compile(r"^(\*|[A-Z]+)$")
# A host as OpenShell matches it: letters, digits, hyphens and * in dot-separated labels.
HOST = re.compile(r"^[a-z0-9*-]+(\.[a-z0-9*-]+)*$")
ESCAPE = re.compile(r"%([0-9A-Fa-f]{2})")
# Characters that mean the same written out or percent-encoded (RFC 3986).
UNRESERVED = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")


def normal_path(path):
    """A path with needless percent-encoding, empty and dot segments removed."""
    def decode(match):
        char = chr(int(match[1], 16))
        return char if char in UNRESERVED else match[0].upper()

    parts = []
    for part in ESCAPE.sub(decode, path).split("/"):
        if part == "..":
            del parts[-1:]
        elif part not in ("", "."):
            parts.append(part)
    return "/" + "/".join(parts) + ("/" if parts and path.endswith("/") else "")


def glob(text, flags=0):
    return re.compile(".*".join(re.escape(part) for part in text.split("*")), flags)


@dataclass
class Rule:
    line: int
    action: str
    method: str
    text: str
    script: list
    # A ~ pattern has only whole; any other has host, and path unless it
    # matches every path. with_query says whether path includes the query.
    whole: re.Pattern | None = None
    host: re.Pattern | None = None
    path: re.Pattern | None = None
    with_query: bool = False

    def matches(self, method, host, path, query):
        """Whether the rule covers a request; host in lowercase, path from normal_path."""
        if self.method not in ("*", method.upper()):
            return False
        if self.whole:
            return bool(self.whole.fullmatch(host + path + (f"?{query}" if query else "")))
        if not self.host.fullmatch(host):
            return False
        if not self.path:
            return True
        # /a/b/ is also tried as /a/b, so a rule for one covers the other.
        tail = f"?{query}" if self.with_query else ""
        return any(self.path.fullmatch(p + tail) for p in {path, path.rstrip("/") or "/"})


def compile_pattern(pattern):
    """The matching fields of a Rule for one pattern."""
    if pattern.startswith("~"):
        return {"whole": re.compile(pattern[1:])}
    host, slash, rest = pattern.partition("/")
    fields = {"host": glob(host, re.IGNORECASE)}
    if slash:
        path, mark, query = rest.partition("?")
        fields["path"] = glob(normal_path("/" + path) + mark + query)
        fields["with_query"] = bool(mark)
    return fields


def parse(text):
    """Parse an access file; raise ValueError naming the first bad line."""
    rules = []
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        action = line.split(maxsplit=1)[0].lower()
        fields = line.split(maxsplit=3 if action == "check" else 2)
        if (action not in ACTIONS or len(fields) != (4 if action == "check" else 3)
                or not METHOD.match(fields[1].upper()) or len(fields[2].split()) != 1):
            raise ValueError(f"line {number}: expected 'allow|disallow METHOD PATTERN' "
                             f"or 'check METHOD PATTERN SCRIPT': {raw}")
        method, pattern = fields[1], fields[2]
        try:
            matching = compile_pattern(pattern)
            script = shlex.split(fields[3]) if action == "check" else []
        except re.error as error:
            raise ValueError(f"line {number}: bad regular expression: {error}") from None
        except ValueError as error:
            raise ValueError(f"line {number}: bad script command: {error}") from None
        rules.append(Rule(number, action, method.upper(), pattern, script, **matching))
    return rules


def policy_hosts(rules):
    """Hosts for the sandbox policy, and the patterns it cannot express."""
    hosts, skipped = [], []
    for rule in rules:
        if rule.text.startswith("~"):
            skipped.append(rule.text)
            continue
        host = rule.text.split("/", 1)[0].lower()
        # A rule's * spans dots, so *.example.com covers every subdomain: **.
        if host.startswith("*.") and "*" not in host[2:]:
            host = "**." + host[2:]
        # OpenShell needs three labels around a wildcard and none in the last label.
        labels = host.split(".")
        wild = "*" in host
        if not HOST.match(host) or (wild and (len(labels) < 3 or "*" in labels[-1])):
            skipped.append(rule.text)
        elif host not in hosts:
            hosts.append(host)
    return hosts, skipped


def policy(rules, binaries):
    """A sandbox policy that sends every request to the hosts in rules to the middleware."""
    hosts, skipped = policy_hosts(rules)
    for pattern in skipped:
        print(f"gate: the policy cannot name the host of {pattern}; name its hosts in other rules",
              file=sys.stderr)
    endpoints = [
        {
            "host": host,
            "ports": [80, 443],
            "protocol": "rest",
            "enforcement": "enforce",
            "rules": [{"allow": {"method": "*", "path": "/**"}}],
        }
        for host in hosts
    ]
    document = {"version": 1}
    if hosts:
        document["network_middlewares"] = {
            "access-rules": {
                "middleware": "switchboard",
                "order": 10,
                "on_error": "fail_closed",
                "endpoints": {"include": hosts},
            }
        }
        document["network_policies"] = {
            "access_rules": {
                "name": "access rules",
                "endpoints": endpoints,
                "binaries": [{"path": path} for path in binaries],
            }
        }
    return document


class Rules:
    """The current rules, reread from the access file every REFRESH seconds."""

    def __init__(self, path):
        self.path = path
        self.rules = []
        self.stamp = None
        self.error = None
        self.reload()
        if self.stamp is None:
            sys.exit("gate: cannot start without rules")
        threading.Thread(target=self._watch, daemon=True).start()

    def _watch(self):
        while True:
            time.sleep(REFRESH)
            self.reload()

    def reload(self):
        try:
            stat = os.stat(self.path)
            stamp = (stat.st_mtime_ns, stat.st_size, stat.st_ino)
            if stamp == self.stamp:
                return
            rules = parse(pathlib.Path(self.path).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            # Said once for each problem, not on every reread.
            if str(error) != self.error:
                print(f"gate: keeping the previous rules: {error}", flush=True)
            self.error = str(error)
            return
        self.rules, self.stamp, self.error = rules, stamp, None
        print(f"gate: loaded {len(rules)} rules from {self.path}", flush=True)

    def match(self, method, host, path, query):
        """The first rule that matches the request, or None."""
        host, path = host.lower(), normal_path(path)
        return next((r for r in self.rules if r.matches(method, host, path, query)), None)


def run_check(rule, folder, body):
    """Run a check rule's script on one request body. Returns (passed, reason)."""
    name, args = rule.script[0], rule.script[1:]
    beside = [folder / name, pathlib.Path(__file__).resolve().parent / name]
    found = next((str(p) for p in beside if "/" not in name and p.is_file()), None)
    found = found or shutil.which(name)
    if not found:
        return False, f"script not found: {name}"
    command = [sys.executable, found, *args] if found.endswith(".py") else [found, *args]
    try:
        done = subprocess.run(command, input=body, capture_output=True,
                              timeout=CHECK_TIMEOUT, check=False)
    except subprocess.TimeoutExpired:
        return False, f"{name} took longer than {CHECK_TIMEOUT}s"
    except OSError as error:
        return False, f"{name}: {error}"
    # Only the first line, cut short: the script may quote the body.
    first = (done.stdout or done.stderr).decode("utf-8", "replace").strip().split("\n")[0][:200]
    return done.returncode == 0, first or f"{name} exited {done.returncode}"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--access", required=True, help="the access file")
    parser.add_argument("--policy", action="store_true",
                        help="print a sandbox policy for the hosts the rules name, as JSON, and exit")
    parser.add_argument("--binary", action="append", default=[],
                        help="with --policy, a program the policy lets connect; repeatable")
    args, rest = parser.parse_known_args()

    if args.policy:
        try:
            rules = parse(pathlib.Path(args.access).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            sys.exit(f"gate: {error}")
        print(json.dumps(policy(rules, args.binary), indent=2))
        return

    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
    from middleware_kit import allow, deny, inspect, serve

    rules = Rules(args.access)
    folder = pathlib.Path(args.access).resolve().parent

    def decide(target, context):
        rule = rules.match(target.method, target.host, target.path, target.query)
        if rule is None:
            return deny("no_matching_rule")
        if rule.action == "allow":
            return allow(f"line {rule.line}: {rule.text}")
        if rule.action == "disallow":
            return deny(f"disallowed_by_line_{rule.line}", rule.text)

        def check(body):
            passed, reason = run_check(rule, folder, body)
            if passed:
                return allow(f"line {rule.line}: {reason}")
            return deny(f"rejected_by_line_{rule.line}", reason)

        return inspect(check)

    sys.argv = [sys.argv[0], *rest]
    serve("switchboard/access-rules", decide, __doc__.splitlines()[0])


if __name__ == "__main__":
    main()
