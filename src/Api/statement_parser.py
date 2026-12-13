"""Decode the supported T-Bank RUB statement layout from stdin without writing a file."""
from collections import Counter
from datetime import datetime
from decimal import Decimal
from io import BytesIO
import json
import logging
import re
import sys
from pypdf import PdfReader

LIMIT = 10 * 1024 * 1024
DATE = r"[0-9]{2}\.[0-9]{2}\.[0-9]{4}"
AMOUNT = r"[0-9]+(?: [0-9]{3})*[.,][0-9]{2}"
ROW = re.compile(
    rf"^\s*({DATE}) {{2,}}({DATE}) {{2,}}([+-]{AMOUNT}) ₽ {{2,}}"
    rf"([+-]{AMOUNT}) ₽ {{2,}}(.+?) {{2,}}(?:[0-9]{{4}}|[-—–])\s*$"
)
CANDIDATE = re.compile(rf"^\s*{DATE} {{2,}}")
TIME = re.compile(r"^\s*([0-9]{2}:[0-9]{2}) {2,}([0-9]{2}:[0-9]{2})(?:\s|$)")


def kopecks(text):
    return int(Decimal(text.replace(" ", "").replace(",", ".")) * 100)


def audit(pages, operations=None):
    parsed = []
    rejected = 0
    for page in pages:
        lines = page.replace("\u00a0", " ").replace("\u202f", " ").splitlines()
        for i, line in enumerate(lines):
            if not CANDIDATE.match(line):
                continue
            row = ROW.fullmatch(line)
            time = TIME.match(lines[i + 1]) if i + 1 < len(lines) else None
            if not row or not time:
                rejected += 1
                continue
            try:
                occurred, posted = (
                    datetime.strptime(f"{date} {clock}", "%d.%m.%Y %H:%M").isoformat(timespec="minutes")
                    for date, clock in zip(row.groups()[:2], time.groups(), strict=True)
                )
                original, card = map(kopecks, row.groups()[2:4])
                if original != card or card == 0:
                    raise ValueError()
            except ValueError:
                rejected += 1
                continue
            description = row[5].casefold()
            kind = "review"
            if description.startswith(("внутренний перевод на", "внутренний перевод с")):
                kind = "internal_transfer"
            elif card < 0 and description.startswith("оплата в "):
                kind = "purchase"
            parsed.append((card, kind))
            if operations is not None:
                operations.append((occurred, posted, card, kind))
    full_text = "\n".join(pages).replace("\u00a0", " ").replace("\u202f", " ")
    matches = {}
    for label, amount in (
        ("Пополнения", sum(value for value, _ in parsed if value > 0)),
        ("Расходы", -sum(value for value, _ in parsed if value < 0)),
    ):
        totals = re.findall(rf"(?m)^\s*{label}: +({AMOUNT}) ₽\s*$", full_text)
        matches[label] = len(totals) == 1 and kopecks(totals[0]) == amount
    return {
        "pages": len(pages),
        "rows": len(parsed),
        "unparsed_row_candidates": rejected,
        "categories": dict(Counter(kind for _, kind in parsed)),
        "credits_match": matches["Пополнения"],
        "debits_match": matches["Расходы"],
        "reconciled": bool(parsed) and rejected == 0 and all(matches.values()),
    }


def extract_pages(payload):
    reader = PdfReader(BytesIO(payload))
    if reader.is_encrypted or not 1 <= len(reader.pages) <= 30:
        raise ValueError()
    pages = [page.extract_text(extraction_mode="layout") for page in reader.pages]
    if not any("Справка о движении средств" in page for page in pages):
        raise ValueError()
    return pages



if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        if sys.platform.startswith("linux"):
            import resource
            resource.setrlimit(resource.RLIMIT_CPU, (8, 8))
            resource.setrlimit(resource.RLIMIT_AS, (256 * 1024 * 1024, 256 * 1024 * 1024))
        payload = sys.stdin.buffer.read(LIMIT + 1)
        if len(payload) > LIMIT or not payload.startswith(b"%PDF-"):
            raise ValueError()
        operations = []
        result = audit(extract_pages(payload), operations)
        if len(operations) > 2000 or any(not 0 < abs(row[2]) < 2**63 for row in operations):
            raise ValueError()
        print(json.dumps({"reconciled": result["reconciled"], "pages": result["pages"],
            "unparsed": result["unparsed_row_candidates"], "creditsMatch": result["credits_match"],
            "debitsMatch": result["debits_match"], "rows": [
                {"occurred": occurred, "posted": posted, "kopecks": amount, "kind": kind}
                for occurred, posted, amount, kind in operations]}))
    except Exception:
        sys.exit(2)
