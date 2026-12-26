# /// script
# requires-python = ">=3.10"
# dependencies = ["grpcio>=1.66", "grpcio-tools>=1.66"]
# ///
# SPDX-License-Identifier: Apache-2.0

"""A middleware service that decides each request from the rules in an access file.

Each line of the file is a rule:

    allow|disallow METHOD PATTERN

METHOD is an HTTP method, or * for any. PATTERN is matched against the
request's URL without the scheme, host/path?query. In a pattern, * matches any
characters, and a pattern without a / matches the host alone, any path. A
pattern that starts with ~ is a Python regular expression instead, matched
against the whole host/path?query. Blank lines and lines starting with # are
ignored. The first rule that matches decides; a request no rule matches is
denied.

The service rereads the file every few seconds and keeps the last good rules
when a new version does not parse. With --policy it prints, instead, a sandbox
policy that lets requests to the hosts the rules name reach the middleware.

Run with: uv run gate.py --access access.txt --port 50051 --log requests.jsonl
"""

import argparse
import json
import os
import pathlib
import re
import sys
import threading
import time
from dataclasses import dataclass

ACTIONS = {"allow": True, "disallow": False}
METHOD = re.compile(r"^(\*|[A-Z]+)$")
# A host as OpenShell matches it: letters, digits, hyphens and * in dot-separated labels.
HOST = re.compile(r"^[a-z0-9*-]+(\.[a-z0-9*-]+)*$")


@dataclass
class Rule:
    line: int
    allow: bool
    method: str
    text: str
    regex: re.Pattern
    host_only: bool

    def matches(self, method, host, rest):
        if self.method != "*" and self.method != method:
            return False
        return bool(self.regex.fullmatch(host if self.host_only else host + rest))


def compile_pattern(pattern):
    """Return (regex, host_only) for one rule pattern."""
    if pattern.startswith("~"):
        return re.compile(pattern[1:]), False
    host_only = "/" not in pattern
    body = ".*".join(re.escape(part) for part in pattern.split("*"))
    return re.compile(body, re.IGNORECASE if host_only else 0), host_only


def parse(text):
    """Parse an access file; raise ValueError naming the first bad line."""
    rules = []
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split(maxsplit=2)
        if len(fields) != 3 or fields[0].lower() not in ACTIONS or not METHOD.match(fields[1].upper()):
            raise ValueError(f"line {number}: expected 'allow|disallow METHOD PATTERN': {raw}")
        action, method, pattern = fields
        try:
            regex, host_only = compile_pattern(pattern)
        except re.error as error:
            raise ValueError(f"line {number}: bad regular expression: {error}") from None
        rules.append(Rule(number, ACTIONS[action.lower()], method.upper(), pattern, regex, host_only))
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
    """The current rules, reread from the access file every few seconds."""

    def __init__(self, path, interval):
        self.path = path
        self.rules = []
        self.stamp = None
        self.lock = threading.Lock()
        self.reload()
        threading.Thread(target=self._watch, args=(interval,), daemon=True).start()

    def _watch(self, interval):
        while True:
            time.sleep(interval)
            self.reload()

    def reload(self):
        try:
            stat = os.stat(self.path)
            stamp = (stat.st_mtime_ns, stat.st_size, stat.st_ino)
            if stamp == self.stamp:
                return
            rules = parse(pathlib.Path(self.path).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            print(f"gate: keeping the previous rules: {error}", flush=True)
            return
        with self.lock:
            self.rules, self.stamp = rules, stamp
        print(f"gate: loaded {len(rules)} rules from {self.path}", flush=True)

    def decide(self, method, host, rest):
        with self.lock:
            rules = self.rules
        for rule in rules:
            if rule.matches(method, host, rest):
                return rule
        return None


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--access", required=True, help="the access file")
    parser.add_argument("--policy", action="store_true",
                        help="print a sandbox policy for the hosts the rules name, as JSON, and exit")
    parser.add_argument("--binary", action="append", default=[],
                        help="with --policy, a program the policy lets connect; repeatable")
    parser.add_argument("--refresh", type=float, default=2.0, help="seconds between rereads")
    args, rest = parser.parse_known_args()

    if args.policy:
        try:
            rules = parse(pathlib.Path(args.access).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            sys.exit(f"gate: {error}")
        print(json.dumps(policy(rules, args.binary), indent=2))
        return

    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
    from middleware_kit import allow, deny, serve

    rules = Rules(args.access, args.refresh)

    def decide(target, context):
        rest = target.path + (f"?{target.query}" if target.query else "")
        rule = rules.decide(target.method, target.host.lower(), rest)
        if rule is None:
            return deny("no_matching_rule")
        if rule.allow:
            return allow(f"line {rule.line}: {rule.text}")
        return deny(f"disallowed_by_line_{rule.line}", rule.text)

    sys.argv = [sys.argv[0], *rest]
    serve("switchboard/access-rules", decide, __doc__.splitlines()[0])


if __name__ == "__main__":
    main()
