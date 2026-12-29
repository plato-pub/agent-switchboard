# SPDX-License-Identifier: Apache-2.0

"""Exit 1 if the last message of a model request looks like personal data.

An example script for a check rule in an access file:

    check POST chatgpt.com/backend-api/codex/responses pii_check.py

It reads a model request from stdin: a JSON object with an "input" (OpenAI's
Responses API, which Codex uses) or "messages" (Chat Completions) field. A body
without either is rejected. It was written for Codex and has not been tried on
other agents.

A model request carries the whole conversation, so the script checks only the
last message, which is the new prompt or tool result. That leaves gaps: a
message that was rejected is not looked at again when a later request carries
it as an earlier message, and neither are other messages added in the same
request, nor the "instructions" field.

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


def last_message(body):
    """The text of a request's last message. Raises ValueError for a body that
    is not JSON or has no input or messages."""
    request = json.loads(body)
    # Responses API: input, a string or a list. Chat Completions API: messages.
    messages = request.get("input", request.get("messages")) if isinstance(request, dict) else None
    if not isinstance(messages, (str, list)):
        raise ValueError("no input or messages")
    return "\n".join(strings(messages[-1:] if isinstance(messages, list) else messages))


def main():
    try:
        text = last_message(sys.stdin.buffer.read())
    except ValueError:
        print("not a model request with input or messages")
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
