"""Verify imports and isolation for the expense already posted by XCUITest."""

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "compose"))
from bank_fixture import statement_pdf


def verify(context, first_login, first_password, second_login, second_password, port=9443):
    origin = f"https://127.0.0.1:{port}/api/v1/"

    def call(path, expected=200, *, token=None, body=None, pdf=None):
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        payload = pdf
        if pdf is not None:
            headers["Content-Type"] = "application/pdf"
        elif body is not None:
            payload = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(origin + path, data=payload, headers=headers)
        try:
            with urllib.request.urlopen(request, context=context, timeout=30) as reply:
                status, result = reply.status, reply.read()
        except urllib.error.HTTPError as error:
            status, result = error.code, b""
        assert status == expected, f"{path.split('?')[0]} returned HTTP {status}, expected {expected}"
        return json.loads(result) if result else None

    def sign_in(login, password):
        token = call("mobile/sessions", body={"login": login, "password": password})["accessToken"]
        space = next(row["id"] for row in call("spaces", token=token) if row["kind"] == "personal")
        return space, token

    first, owner = sign_in(first_login, first_password)
    second, other = sign_in(second_login, second_password)
    assert first != second, "Expected two distinct personal spaces"
    root = f"spaces/{first}/"
    other_journal = f"spaces/{second}/operations"
    other_before = call(other_journal, token=other)
    accounts = call(root + "accounts", token=owner)["accounts"]
    assert len(accounts) == 1 and accounts[0]["balanceKopecks"] == -1234, "Unexpected account state after offline sync"
    account = accounts[0]["id"]
    original = call(root + "operations", token=owner)["operations"]
    assert len(original) == 1, "Offline retry must leave one operation"
    expense = original[0]
    operation = expense["id"]
    booked_on = date.fromisoformat(expense["bookedOn"])
    assert (expense["kind"], expense["amountKopecks"]) == ("expense", 1234)
    assert not expense.get("budgetId") and not expense.get("categoryId")

    receipts = root + "receipts"
    qr = f"t={booked_on:%Y%m%d}T1300&s=12.34&fn=9999999999999999&i=61&fp=2&n=1"
    receipt = call(receipts, 201, token=owner, body={"qr": qr})["id"]
    ready_by = time.monotonic() + 40
    while True:
        draft = next(row for row in call(receipts, token=owner)["drafts"] if row["id"] == receipt)
        if draft["state"] == "ready" and draft["items"]:
            break
        assert time.monotonic() < ready_by, "QR provider fixture did not return receipt items"
        time.sleep(0.5)
    match_path = f"{receipts}/{receipt}/matches?accountId={account}"
    matches = call(match_path, token=owner)
    assert matches["requiresChoice"] and [entry["id"] for entry in matches["candidates"]] == [operation]
    receipt_confirmation = f"{receipts}/{receipt}/confirm"
    assignment = {"accountId": account, "existingPaymentId": operation}
    call(receipt_confirmation, 404, token=other, body=assignment)
    assert call(receipt_confirmation, token=owner, body=assignment)["state"] == "posted"
    assert call(receipt_confirmation, token=owner, body=assignment)["id"] == receipt
    assert call(receipts, token=owner, body={"qr": qr})["id"] == receipt, "QR replay made a second receipt"
    assert call(root + "operations", token=owner)["operations"] == original, "Linking the QR changed the journal"
    print("PASS: QR matched and reused the operation posted by the offline queue.")

    statements = root + "bank-statements"
    upload = f"{statements}?accountId={account}"
    pdf = statement_pdf([("13:00", -1234, "Оплата в магазине")], booked_on=booked_on.strftime("%d.%m.%Y"))
    statement = call(upload, 201, token=owner, pdf=pdf)["id"]
    replay = call(upload, token=owner, pdf=pdf)
    assert replay["id"] == statement and replay["replay"], "PDF replay created a second statement"
    detail_path = f"{statements}/{statement}"
    preview = call(detail_path, token=owner)
    assert preview["debitsKopecks"] == 1234 and len(preview["rows"]) == 1
    row = preview["rows"][0]
    assert row["kopecks"] == -1234 and [entry["id"] for entry in row["matches"]] == [operation]
    confirmation = {"rows": [{"rowId": row["id"], "action": "link", "operationId": operation}]}
    call(detail_path + "/confirm", 404, token=other, body=confirmation)
    assert call(detail_path + "/confirm", token=owner, body=confirmation) == [
        {"rowId": row["id"], "operationId": operation}
    ]
    assert call(detail_path + "/confirm", token=owner, body=confirmation)[0]["operationId"] == operation
    assert call(detail_path, token=owner)["rows"][0]["operationId"] == operation
    print("PASS: PDF parsed and statement row linked to the same expense.")

    reconciliation = f"{root}accounts/{account}/reconciliation?actualBalanceKopecks=-1234"
    balance = call(reconciliation, token=owner)
    assert balance["balancesMatch"] and balance["bookBalanceKopecks"] == balance["journalBalanceKopecks"] == -1234
    assert balance["differenceKopecks"] == 0
    final = call(root + "operations", token=owner)["operations"]
    assert final == original and len(final[0]["postings"]) == 2, "Expected the original operation and its two postings"
    assert sum(leg["amountKopecks"] for leg in final[0]["postings"]) == 0
    for path in (root + "operations", receipts, match_path, detail_path, reconciliation):
        call(path, 404, token=other)
    other_after = call(other_journal, token=other)
    assert other_after == other_before and all(row["id"] != operation for row in other_after["operations"])
    print("PASS: one balanced debit, zero reconciliation difference, and no access from the second account.")


if __name__ == "__main__":
    verify(ssl.create_default_context(cafile=os.environ["FM_TEST_CA"]),
           "simulator-first-expense", os.environ["FM_FIRST_EXPENSE_PASSWORD"],
           "simulator-overview", os.environ["FM_OVERVIEW_PASSWORD"])
