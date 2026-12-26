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

# Namespaces that hold talk, user, and project pages rather than articles.
NON_ARTICLE = re.compile(
    r"^(talk|user|user talk|wikipedia|wikipedia talk|file|file talk|mediawiki|template|"
    r"template talk|help|help talk|category|category talk|portal|draft|module|special):",
    re.IGNORECASE,
)
# Content views of one article in the REST APIs.
REST_ARTICLE = (
    re.compile(r"^/w/rest\.php/v1/page/(?P<title>[^/]+)(/html|/bare)?$"),
    re.compile(r"^/api/rest_v1/page/(summary|html)/(?P<title>[^/]+)$"),
)
REST_SEARCH = re.compile(r"^/w/rest\.php/v1/search/(page|title)$")


def is_article_title(title):
    title = urllib.parse.unquote(title).replace("_", " ")
    return bool(title) and not NON_ARTICLE.match(title)


def wikipedia(target):
    """Name the kind of an allowed Wikipedia request, or return None."""
    path = target.path
    query = urllib.parse.parse_qs(target.query)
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
        if urllib.parse.unquote(title).lower() == "special:search":
            return "search"
        if "/" not in title and is_article_title(title):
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
