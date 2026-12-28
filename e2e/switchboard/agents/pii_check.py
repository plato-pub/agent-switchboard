# SPDX-License-Identifier: Apache-2.0

"""Exit 1 if the newest messages of a model request look like personal data.

An example script for a check rule in an access file:

    check POST chatgpt.com/backend-api/codex/responses pii_check.py

It reads a request to OpenAI's Responses API, which Codex uses, or Chat
Completions API from stdin. A model request carries the whole conversation, so
it checks only what the model has not answered yet: the last message, and any
straight before it that are also prompts or tool results. Earlier messages
passed this check when they were new. A body in another format is rejected.

It looks for email addresses, US social security numbers, payment card numbers
that pass the Luhn check, and US phone numbers. It prints the kinds it found,
never the data. It is a sketch of the idea, not a complete PII detector.
"""

import json
import re
import sys

PATTERNS = {
    "email address": re.compile(r"\b[\w.+-]+@[\w-]+(\.[\w-]+)*\.[a-z]{2,}\b", re.IGNORECASE),
    "social security number": re.compile(r"\b(?!000|666|9\d\d)\d{3}-(?!00)\d{2}-(?!0000)\d{4}\b"),
    "phone number": re.compile(r"(?<![\d-])(\+1[ .-]?)?\(?[2-9]\d{2}\)?[ .-]\d{3}[ .-]\d{4}\b"),
}
# Visa, Mastercard, Discover (16 digits, in groups of 4 or not) and American
# Express (15), not inside a longer run of digits.
CARD = re.compile(
    r"(?<![\d-])(?:(?:4\d{3}|5[1-5]\d{2}|2[2-7]\d{2}|6011|65\d{2})(?:[ -]?\d{4}){3}"
    r"|3[47]\d{2}[ -]?\d{6}[ -]?\d{5})(?![\d-])"
)


def luhn(digits):
    total = 0
    for position, digit in enumerate(reversed(digits)):
        value = int(digit) * (2 if position % 2 else 1)
        total += value - 9 if value > 9 else value
    return total % 10 == 0


def is_new(message):
    """True for a prompt or a tool result, false for anything the model wrote."""
    return (message.get("role") in ("user", "developer", "system", "tool")
            or str(message.get("type", "")).endswith("_output"))


def strings(value):
    """Every string in a message's content: plain, or in a list of parts."""
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for part in value:
            yield from strings(part)
    elif isinstance(value, dict):
        for key in ("text", "content", "output"):
            yield from strings(value.get(key))


def new_text(body):
    """The text of the messages at the end of the request that the model has
    not answered. Raises ValueError for a body in another format."""
    request = json.loads(body)
    # Responses API: input. Chat Completions API: messages.
    messages = request.get("input", request.get("messages")) if isinstance(request, dict) else None
    if isinstance(messages, str):
        return messages
    if not isinstance(messages, list) or not all(isinstance(m, dict) for m in messages):
        raise ValueError("no input or messages list")
    new = []
    for message in reversed(messages):
        if not is_new(message):
            break
        new.extend(strings(message))
    return "\n".join(new)


def main():
    try:
        text = new_text(sys.stdin.buffer.read())
    except ValueError:
        print("not an OpenAI Responses or Chat Completions request")
        sys.exit(1)
    found = [kind for kind, pattern in PATTERNS.items() if pattern.search(text)]
    if any(luhn(re.sub(r"\D", "", match.group())) for match in CARD.finditer(text)):
        found.append("payment card number")
    if found:
        print("personal data: " + ", ".join(found))
        sys.exit(1)
    print("no personal data found")


if __name__ == "__main__":
    main()
