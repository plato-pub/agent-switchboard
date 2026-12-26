# /// script
# requires-python = ">=3.10"
# dependencies = ["grpcio>=1.66", "grpcio-tools>=1.66"]
# ///
# SPDX-License-Identifier: Apache-2.0

"""A middleware service that lets an agent search and read Wikipedia, and nothing else.

OpenShell calls it for every request to Wikipedia and to the Anthropic API.
It allows Claude's model calls, Wikipedia searches, and GETs of Wikipedia
articles, and denies every other request with a reason code. Each decision is
appended to the request log.

Run with: uv run middleware.py --port 50051 --log requests.jsonl
"""

import pathlib
import re
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2]))
from middleware_kit import allow, deny, serve  # noqa: E402

ANTHROPIC_API = "api.anthropic.com"
MODEL_PATHS = {"/v1/messages", "/v1/messages/count_tokens"}

# English Wikipedia's namespaces and their aliases, from
# /w/api.php?action=query&meta=siteinfo&siprop=namespaces|namespacealiases.
# Titles in them are talk, user, project, and other pages, not articles.
NAMESPACES = {
    "category", "category talk", "draft", "draft talk", "event", "event talk", "file",
    "file talk", "help", "help talk", "image", "image talk", "media", "mediawiki",
    "mediawiki talk", "module", "module talk", "mos", "mos talk", "portal", "portal talk",
    "project", "project talk", "special", "talk", "template", "template talk", "timedtext",
    "timedtext talk", "tm", "user", "user talk", "wikipedia", "wikipedia talk", "wp", "wt",
}
# Content views of one article in the REST APIs.
REST_ARTICLE = (
    re.compile(r"^/w/rest\.php/v1/page/(?P<title>[^/]+)(/html|/bare)?$"),
    re.compile(r"^/api/rest_v1/page/(summary|html)/(?P<title>[^/]+)$"),
)
REST_SEARCH = re.compile(r"^/w/rest\.php/v1/search/(page|title)$")


def normalize(title):
    """A title as MediaWiki reads it: decoded, with spaces for underscores, trimmed."""
    return " ".join(urllib.parse.unquote(title).replace("_", " ").split())


def is_article_title(title):
    title = normalize(title)
    namespace, colon, _ = title.partition(":")
    return bool(title) and not (colon and namespace.strip().lower() in NAMESPACES)


def wikipedia(target):
    """Name the kind of an allowed Wikipedia request, or return None."""
    path = target.path
    query = urllib.parse.parse_qs(target.query, keep_blank_values=True)
    # MediaWiki reads the last of repeated keys; refuse them rather than guess.
    if any(len(values) > 1 for values in query.values()):
        return None
    first = lambda key: query.get(key, [""])[0]  # noqa: E731

    if path == "/w/api.php":
        action = first("action")
        if action == "opensearch":
            return "search"
        if action == "query" and first("list") == "search" and not first("prop"):
            return "search"
        if action == "query" and first("prop") in {"extracts", "revisions"} and not first("list"):
            titles = first("titles").split("|")
            return "article" if all(map(is_article_title, titles)) else None
        if action == "parse" and is_article_title(first("page")):
            return "article"
        return None
    if REST_SEARCH.match(path):
        return "search"
    for pattern in REST_ARTICLE:
        match = pattern.match(path)
        if match:
            return "article" if is_article_title(match["title"]) else None
    if path == "/w/index.php":
        if first("search") and not first("action"):
            return "search"
        if first("action") == "raw" and is_article_title(first("title")):
            return "article"
        return None
    if path.startswith("/wiki/"):
        title = path[len("/wiki/"):]
        if normalize(title).lower() == "special:search":
            return "search"
        # A query asks for another view, such as ?action=edit or ?oldid=.
        if not target.query and "/" not in title and is_article_title(title):
            return "article"
    return None


def decide(target, context):
    if target.host == ANTHROPIC_API:
        if target.method == "POST" and target.path in MODEL_PATHS:
            return allow("model_api")
        return deny("anthropic_path_not_allowed", f"{target.method} {target.path}")
    if not target.host.endswith(".wikipedia.org"):
        return deny("host_not_allowed", target.host)
    if target.method != "GET":
        return deny("method_not_allowed", target.method)
    kind = wikipedia(target)
    if kind is None:
        return deny("path_not_allowed", target.path)
    return allow(kind)


if __name__ == "__main__":
    serve("switchboard-e2e/wikipedia-only", decide, __doc__.splitlines()[0])
