# SPDX-License-Identifier: Apache-2.0

"""Exit 1 if the request body on stdin looks like it holds personal data.

An example script for a check rule in an access file:

    check POST api.openai.com/* pii_check.py

It looks for email addresses, US social security numbers, payment card numbers
that pass the Luhn check, and US phone numbers. It prints the kinds it found,
never the data. It is a sketch of the idea, not a complete PII detector.
"""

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


def main():
    text = sys.stdin.buffer.read().decode("utf-8", "replace")
    found = [kind for kind, pattern in PATTERNS.items() if pattern.search(text)]
    if any(luhn(re.sub(r"\D", "", match.group())) for match in CARD.finditer(text)):
        found.append("payment card number")
    if found:
        print("personal data: " + ", ".join(found))
        sys.exit(1)
    print("no personal data found")


if __name__ == "__main__":
    main()
