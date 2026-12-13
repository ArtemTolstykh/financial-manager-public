import contextlib
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import http.client
import json
import os
import pathlib
import secrets
import ssl
import subprocess
import tempfile
import time
from urllib.parse import urlencode
import uuid
from bank_fixture import statement_pdf


ROOT = pathlib.Path(__file__).resolve().parents[2]
HOST = "127.0.0.1"


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def request(port, path, context, method="GET", body=None, token=None):
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    if body is not None:
        headers["Content-Type"] = "application/json"
        body = json.dumps(body)
    with contextlib.closing(http.client.HTTPSConnection(HOST, port, context=context, timeout=6)) as connection:
        connection.request(method, path, body=body, headers=headers)
        response = connection.getresponse()
        return response.status, response.read()


def wait_for_status(port, path, context, expected):
    deadline = time.monotonic() + 35
    last_result = None
    while time.monotonic() < deadline:
        try:
            status, body = request(port, path, context)
            if status == expected:
                return body
            last_result = f"HTTP {status}"
        except (OSError, http.client.HTTPException) as error:
            last_result = str(error)
        time.sleep(0.5)
    raise RuntimeError(f"{path}: expected HTTP {expected}, last result {last_result}")


def verify_identity(compose, port, context):
    mobile = "/api/v1/mobile"
    spaces = "/api/v1/spaces"
    password = secrets.token_urlsafe(24)

    def call(path, expected, method="GET", body=None, token=None):
        status, payload = request(port, path, context, method, body, token)
        require(status == expected, f"{path}: expected {expected}, got {status}")
        return json.loads(payload) if payload else None

    def issue(login):
        return compose("exec", "-T", "api", "dotnet", "FinancialManager.Api.dll",
                       "--issue-invitation", login, capture=True).stdout.strip()

    first_code = issue("member-a")
    second_code = issue("member-b")
    accept_path = f"{mobile}/invitations/accept"
    first_request = {"code": first_code, "password": password}
    with ThreadPoolExecutor(max_workers=2) as pool:
        pending = [pool.submit(request, port, accept_path, context, "POST", first_request)
                   for _ in range(2)]
        accepted = [item.result() for item in pending]
    require(sorted(status for status, _ in accepted) == [201, 401],
            "Concurrent acceptance must consume the invitation once")
    first = json.loads(next(body for status, body in accepted if status == 201))
    second = call(accept_path, 201, "POST", {"code": second_code, "password": password})
    call(accept_path, 401, "POST", {"code": second_code, "password": password})

    call(spaces, 401)
    first_spaces = call(spaces, 200, token=first["accessToken"])
    second_spaces = call(spaces, 200, token=second["accessToken"])
    require(len(first_spaces) == len(second_spaces) == 1, "Each account must own one personal space")
    first_space, second_space = first_spaces[0], second_spaces[0]
    require(first_space["id"] != second_space["id"] and
            first_space["kind"] == second_space["kind"] == "personal", "Expected distinct personal spaces")
    for session, own, other in [(first, first_space, second_space), (second, second_space, first_space)]:
        token = session["accessToken"]
        require(call(f"{spaces}/{own['id']}", 200, token=token) == own, "Wrong personal space")
        call(f"{spaces}/{other['id']}", 404, token=token)

    logged_in = call(f"{mobile}/sessions", 200, "POST", {"login": "MEMBER-A", "password": password})
    call(f"{mobile}/sessions", 401, "POST", {"login": "member-a", "password": password + "invalid"})
    require(call(spaces, 200, token=logged_in["accessToken"]) == [first_space], "Login must reuse the personal space")
    previous_refresh = {"refreshToken": first["refreshToken"]}
    rotated = call(f"{mobile}/sessions/refresh", 200, "POST", previous_refresh)
    call(f"{mobile}/sessions/refresh", 401, "POST", previous_refresh)
    call(spaces, 401, token=first["accessToken"])
    require(call(spaces, 200, token=rotated["accessToken"]) == [first_space], "Wrong scope after rotation")
    rotated_refresh = {"refreshToken": rotated["refreshToken"]}
    call(f"{mobile}/sessions/logout", 204, "POST", rotated_refresh)
    call(f"{mobile}/sessions/logout", 204, "POST", rotated_refresh)
    call(f"{mobile}/sessions/refresh", 401, "POST", rotated_refresh)
    call(spaces, 401, token=rotated["accessToken"])
    require(call(spaces, 200, token=second["accessToken"]) == [second_space], "Logout affected another account")
    print("PASS: two-account isolation, one-time invitations, login, refresh rotation and logout.")
    return (first_space["id"], logged_in["accessToken"]), (second_space["id"], second["accessToken"])


def verify_mobile_rate_limit(compose, port, context, session):
    # A fresh API process starts with an empty limiter on this isolated test instance.
    compose("restart", "api")
    wait_for_status(port, "/health/ready", context, 200)
    attempt = {"login": "unregistered-test-user", "password": "synthetic-invalid-password"}
    statuses = [request(port, "/api/v1/mobile/sessions", context, "POST", attempt)[0] for _ in range(31)]
    require(statuses == [401] * 30 + [429], "Mobile login did not enforce the configured rate limit")
    status, payload = request(port, "/api/v1/spaces", context, token=session[1])
    require(status == 200 and any(space["id"] == session[0] for space in json.loads(payload)),
            "Login throttling affected an existing mobile session")
    print("PASS: mobile login rejects excess attempts while an existing session can still read its own space.")


def verify_personal_overview(compose, port, context):
    today = datetime.now(timezone(timedelta(hours=3))).date()
    prior = (today.replace(day=1) - timedelta(days=1)).isoformat()
    day = today.isoformat()

    def call(path, expected, token=None, body=None):
        status, payload = request(port, f"/api/v1/{path}", context, "GET" if body is None else "POST", body, token)
        require(status == expected, f"Overview {path}: expected HTTP {expected}, got {status}: {payload!r}")
        return json.loads(payload) if payload else None

    def member(login):
        code = compose("exec", "-T", "api", "dotnet", "FinancialManager.Api.dll",
                       "--issue-invitation", login, capture=True).stdout.strip()
        token = call("mobile/invitations/accept", 201, body={"code": code, "password": secrets.token_urlsafe(24)})["accessToken"]
        return "spaces/" + call("spaces", 200, token)[0]["id"] + "/", token

    first, a = member("overview-first")
    second, b = member("overview-second")

    def add_account(prefix, token, name, opening):
        return call(prefix + "accounts", 201, token, dict(id=str(uuid.uuid4()), name=name, kind="bank",
                                                            openingKopecks=opening, openedOn=prior))["id"]

    def post(kind, booked_on=day, **payload):
        return call(first + "operations", 201, a, dict(id=str(uuid.uuid4()), kind=kind, bookedOn=booked_on, **payload))["id"]

    call(first + "overview", 401)
    call(first + "overview", 404, b)
    call(second + "overview", 404, a)
    require(call(second + "overview", 200, b) == dict(balanceKopecks=0, availableToAllocateKopecks=0, accountCount=0, monthIncomeKopecks=0,
                                                        monthExpenseKopecks=0, operations=[]), "Fresh overview was not empty")
    bank = add_account(first, a, "Overview bank", 50000)
    cash = add_account(first, a, "Overview cash", 0)
    add_account(second, b, "Other account", 7000)
    previous = post("income", prior, toAccountId=bank, amountKopecks=10100)
    post("income", toAccountId=bank, amountKopecks=3000)
    parent = call(first + "categories", 201, a, dict(id=str(uuid.uuid4()), name="Living"))
    category = call(first + "categories", 201, a, dict(id=str(uuid.uuid4()), name="Groceries", parentId=parent["id"]))
    cancelled = post("expense", fromAccountId=bank, amountKopecks=800, categoryId=category["id"])
    post("reversal", reversesId=cancelled, reason="Cancelled purchase")
    post("expense", fromAccountId=bank, amountKopecks=600, categoryId=category["id"])
    post("expense", fromAccountId=bank, amountKopecks=300)
    post("transfer", fromAccountId=bank, toAccountId=cash, amountKopecks=750)
    call(first + f"accounts/{bank}/reconciliation", 201, a,
         dict(id=str(uuid.uuid4()), bookedOn=day, expectedBalanceKopecks=61450, actualBalanceKopecks=61650, reason="Counted"))
    reserve = call(first + "budgets", 201, a, dict(id=str(uuid.uuid4()), name="Overview reserve"))
    call(first + "budgets/allocations", 201, a, dict(id=str(uuid.uuid4()), toBudgetId=reserve["id"], amountKopecks=6000))
    own = call(first + "overview", 200, a)
    require((own["balanceKopecks"], own["accountCount"], own["monthIncomeKopecks"], own["monthExpenseKopecks"]) ==
            (62400, 2, 3000, 900), "Account totals or net monthly activity are incorrect")
    require(own["availableToAllocateKopecks"] == 56400 == call(first + "budgets", 200, a)["availableToAllocateKopecks"],
            "Reserved budget funds must be excluded from available funds without changing the balance")
    require(len(own["operations"]) == 5 and all(op["id"] != previous and op["bookedOn"] == day for op in own["operations"]),
            "Overview history must contain the most recent five posted operations")
    other = call(second + "overview", 200, b)
    require(other["balanceKopecks"] == 7000 and other["monthIncomeKopecks"] == other["monthExpenseKopecks"] == 0
            and [op["kind"] for op in other["operations"]] == ["opening"], "Second overview contains another account's data")
    period = f"statistics?from={day}&to={day}"
    call(first + period, 401)
    call(first + period, 404, b)
    call(second + period, 404, a)
    call(first + f"statistics?from={day}&to={prior}", 400, a)
    call(first + f"statistics?to={day}", 400, a)
    report = call(first + period, 200, a)
    require(report == {"from": day, "to": day, "incomeKopecks": 3000, "expenseKopecks": 900,
                       "categories": [{"name": "Living › Groceries", "expenseKopecks": 600},
                                      {"name": None, "expenseKopecks": 300}]},
            "Same-day statistics must exclude openings, transfers and corrections, and net out the cancelled expense")
    require(call(first + f"statistics?from={prior}&to={day}", 200, a)["incomeKopecks"] == 13100,
            "A report including the previous month must include the earlier income")
    require(call(second + period, 200, b) == {"from": day, "to": day, "incomeKopecks": 0, "expenseKopecks": 0, "categories": []},
            "The second account's report must exclude the first account's figures")
    print("PASS: selected-period statistics, category paths, reversals, transfer exclusion and account isolation.")
    print("PASS: private overview, available funds after reservations, recent history and net monthly totals.")


def verify_ledger(compose, port, context, first, second):
    day = "2026-12-11"

    def call(member, resource, expected=200, body=None, token=None):
        space, access = member
        path = f"/api/v1/spaces/{space}/{resource}"
        status, payload = request(port, path, context, "GET" if body is None else "POST", body,
                                  access if token is None else token)
        require(status == expected, f"Ledger {resource}: expected HTTP {expected}, got {status}: {payload!r}")
        return json.loads(payload) if payload else None

    def new_account(name, amount, kind="bank"):
        return dict(id=str(uuid.uuid4()), name=name, kind=kind, openedOn=day, openingKopecks=amount)

    def operation(kind, **fields):
        return dict(id=str(uuid.uuid4()), kind=kind, bookedOn=day, **fields)

    def balances(member):
        result = call(member, "accounts")
        require(result["currency"] == "RUB", "Unexpected ledger currency")
        return {account["id"]: account["balanceKopecks"] for account in result["accounts"]}

    def sql(statement):
        return compose("exec", "-T", "db", "psql", "-XAt", "--set=ON_ERROR_STOP=1",
                       "--username=financial_manager", "--dbname=financial_manager",
                       "--command", statement, capture=True).stdout.strip()

    def legs(receipt):
        return {(leg["accountId"] or leg["counterpart"]): leg["amountKopecks"] for leg in receipt["postings"]}

    bank = new_account("Bank", 5_000_000)
    cash = new_account("Cash", 0, "cash")
    bank_id, cash_id = bank["id"], cash["id"]
    call(first, "accounts", 401, token="")
    call(first, "accounts", 404, token=second[1])
    start = call(first, "accounts", 201, bank)
    require(call(first, "accounts", 201, cash)["openingOperationId"] is None, "Zero opening should have no postings")
    require(balances(first) == {bank_id: 5_000_000, cash_id: 0}, "F-01: wrong opening balances")
    require(balances(second) == {}, "New space should have no accounts")
    require(sql(f"SELECT account_id IS NULL, counterpart, amount_kopecks FROM ledger.postings "
                f"WHERE space_id = '{first[0]}' AND operation_id = '{start['openingOperationId']}' ORDER BY leg")
            == "f||5000000\nt|equity|-5000000", "F-01: opening must credit equity")

    transfer = operation("transfer", fromAccountId=bank_id, toAccountId=cash_id, amountKopecks=1_000_000)
    path = f"/api/v1/spaces/{first[0]}/operations"
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: request(port, path, context, "POST", transfer, first[1]), range(2)))
    require(sorted(status for status, _ in results) == [200, 201], "Concurrent transfer replay did not commit once")
    transferred, replayed = [json.loads(payload) for _, payload in results]
    require(transferred == replayed and legs(transferred) == {bank_id: -1_000_000, cash_id: 1_000_000},
            "F-02: wrong transfer postings or unstable replay")
    require(balances(first) == {bank_id: 4_000_000, cash_id: 1_000_000}, "F-02: wrong transfer balances")
    call(first, "operations", 409, dict(transfer, amountKopecks=1))
    call(first, "operations", 400, dict(transfer, toAccountId=bank_id))
    call(first, "operations", 400, dict(transfer, amountKopecks=1.25))
    call(first, "operations", 400, dict(transfer, amountKopecks="1"))

    income = operation("income", toAccountId=bank_id, amountKopecks=102_000)
    expense = operation("expense", fromAccountId=bank_id, amountKopecks=25_000)
    with ThreadPoolExecutor(max_workers=2) as pool:
        revenue, spent = list(pool.map(lambda body: call(first, "operations", 201, body), [income, expense]))
    require(legs(revenue) == {bank_id: 102_000, "income": -102_000}, "Wrong income postings")
    require(legs(spent) == {"expense": 25_000, bank_id: -25_000}, "Wrong expense postings")
    require(balances(first) == {bank_id: 4_077_000, cash_id: 1_000_000}, "Concurrent postings lost a balance update")

    undo = operation("reversal", reversesId=transfer["id"], reason="Duplicate transfer")
    reversed_ = call(first, "operations", 201, undo)
    require(legs(reversed_) == {bank_id: 1_000_000, cash_id: -1_000_000} and
            reversed_["reversesId"] == transfer["id"] and reversed_["reason"] == undo["reason"],
            "Reversal must retain its reason and invert the original postings")
    require(call(first, "operations", 200, undo) == reversed_, "Reversal replay was unstable")
    call(first, "operations", 409, dict(undo, id=str(uuid.uuid4())))
    call(first, "operations", 409, dict(undo, id=str(uuid.uuid4()), reversesId=undo["id"]))
    undo_expense = operation("reversal", reversesId=expense["id"], reason="Wrong purchase")
    require(legs(call(first, "operations", 201, undo_expense)) == {bank_id: 25_000, "expense": -25_000},
            "Expense reversal must invert the technical posting too")
    expected_first = {bank_id: 5_102_000, cash_id: 0}
    require(balances(first) == expected_first, "Unexpected final balances")
    require(call(first, "accounts", 200, bank) == start, "Opening replay must return the original amount")
    call(first, "accounts", 409, dict(bank, openingKopecks=0))

    limit = (1 << 63) - 1
    funding = new_account("Funding", -25)
    target = new_account("At the limit", limit, "savings")
    call(second, "accounts", 201, funding)
    call(second, "accounts", 201, target)
    call(first, "operations", 404, operation("transfer", fromAccountId=bank_id, toAccountId=target["id"],
                                             amountKopecks=10))
    call(second, "operations", 404, operation("reversal", reversesId=transfer["id"], reason="Other space"))
    require(balances(first) == expected_first, "Foreign account rejection changed the sender balance")

    overflow = operation("transfer", fromAccountId=funding["id"], toAccountId=target["id"], amountKopecks=1)
    require(call(second, "operations", 409, overflow)["code"] == "ledger_balance_out_of_range",
            "Overflow must report a ledger conflict")
    require(balances(second) == {funding["id"]: -25, target["id"]: limit}, "Overflow must roll back both balances")
    require(sql(f"SELECT count(*) FROM ledger.operations WHERE id = '{overflow['id']}'") == "0",
            "Overflow left an operation in the journal")
    call(second, "operations", 201, operation("expense", fromAccountId=target["id"], amountKopecks=1))
    call(second, "operations", 201, overflow)
    require(balances(second) == {funding["id"]: -26, target["id"]: limit}, "Retry after rollback did not commit once")
    require(sql("""
        SELECT count(*) FROM (
            SELECT space_id, operation_id FROM ledger.postings GROUP BY space_id, operation_id
            HAVING count(*) <> 2 OR sum(amount_kopecks) <> 0
        ) AS invalid
        """) == "0", "TECH-01: found an unbalanced operation")
    require(sql("""
        SELECT count(*) FROM ledger.accounts AS a
        WHERE a.balance_kopecks <> COALESCE((
            SELECT sum(p.amount_kopecks) FROM ledger.postings AS p
            WHERE p.space_id = a.space_id AND p.account_id = a.id
        ), 0)
        """) == "0", "TECH-01: stored balances differ from the journal")
    print("PASS: ledger opening, income, expense, transfer, reversal, concurrent replay, isolation and rollback.")
    return lambda: require(balances(first).items() >= expected_first.items(),
                           "Ledger balances did not survive the DB restart")


def verify_reconciliation(port, context, first, second):
    base = f"/api/v1/spaces/{first[0]}"
    token = first[1]
    account_id = str(uuid.uuid4())
    reconciliation = f"{base}/accounts/{account_id}/reconciliation"
    operations = f"{base}/operations"

    def call(path, expected=200, body=None, access=token):
        status, payload = request(port, path, context, "GET" if body is None else "POST", body, access)
        require(status == expected, f"Reconciliation {path}: expected HTTP {expected}, got {status}: {payload!r}")
        return json.loads(payload) if payload else None

    def history(expected=200, **filters):
        return call(f"{operations}?{urlencode(dict(accountId=account_id, **filters))}", expected)

    call(operations, 401, access=None)
    call(operations, 404, access=second[1])
    require(call(f"/api/v1/spaces/{second[0]}/operations", access=second[1])["operations"],
            "The other owner should still see their own journal")
    call(f"/api/v1/spaces/{second[0]}/operations?accountId={account_id}", 404, access=second[1])

    opening = call(f"{base}/accounts", 201, dict(id=account_id, kind="bank", name="Reconciliation account",
                   openedOn="2026-12-09", openingKopecks=4_850_000))
    call(reconciliation, 404, access=second[1])
    preview = call(f"{reconciliation}?actualBalanceKopecks=4720000")
    require(preview["balancesMatch"] and preview["bookBalanceKopecks"] == 4_850_000 and
            preview["journalBalanceKopecks"] == 4_850_000 and preview["differenceKopecks"] == -130_000,
            "F-06: preview must show the book balance and the expected change")
    require([row["id"] for row in history()["operations"]] == [opening["openingOperationId"]],
            "Preview must not post anything")

    correction = dict(id="f0000000-0000-4000-8000-000000000001", bookedOn="2026-12-10", expectedBalanceKopecks=4_850_000,
                      actualBalanceKopecks=4_720_000, reason="Missing debit", comment="Statement comparison")
    call(reconciliation, 404, correction, access=second[1])
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: request(port, reconciliation, context, "POST", correction, token), range(2)))
    require(sorted(status for status, _ in results) == [200, 201], "Concurrent correction replay must post once")
    original, replay = [json.loads(payload) for _, payload in results]
    require(original == replay, "Reconciliation replay must return the original audit receipt")
    require(original["kind"] == "adjustment" and original["reason"] == correction["reason"] and original["actorId"] and
            original["createdAt"] and original["bookedOn"] == correction["bookedOn"] and original["adjustment"] == {
                "accountId": account_id, "previousBalanceKopecks": 4_850_000, "observedBalanceKopecks": 4_720_000,
                "comment": correction["comment"], "differenceKopecks": -130_000},
            "F-06: correction is missing audit fields")
    require([(leg["accountId"], leg["counterpart"], leg["amountKopecks"]) for leg in original["postings"]]
            == [(None, "adjustment", 130_000), (account_id, None, -130_000)], "Wrong correction postings")
    require(call(reconciliation)["bookBalanceKopecks"] == 4_720_000, "Wrong balance after correction")
    require(call(reconciliation, 409, dict(correction, comment="Changed"))["code"] == "ledger_id_conflict",
            "Changing a command with the same ID must be rejected")
    require(call(reconciliation, 409, dict(correction, id=str(uuid.uuid4())))["code"] == "ledger_stale_balance",
            "A distinct command based on the old balance must be rejected")
    no_change = dict(correction, id=str(uuid.uuid4()), expectedBalanceKopecks=4_720_000)
    require(call(reconciliation, 409, no_change)["code"] == "ledger_no_adjustment",
            "Equal observed balance must not create an adjustment")

    next_correction = dict(correction, id="10000000-0000-4000-8000-000000000002", expectedBalanceKopecks=4_720_000,
                           actualBalanceKopecks=4_750_000, comment=None)
    positive = call(reconciliation, 201, next_correction)
    undo = call(operations, 201, dict(id=str(uuid.uuid4()), kind="reversal", bookedOn="2026-12-11",
                                    reversesId=positive["id"], reason="Second correction reversed"))
    require(positive["adjustment"]["differenceKopecks"] == 30_000 and
            undo["reversesId"] == positive["id"] and undo["postings"][1]["amountKopecks"] == -30_000,
            "Positive correction must be balanced and reversible")
    require(call(reconciliation, 200, correction) == original, "Later changes must preserve the first correction")
    final = call(reconciliation)
    require(final["balancesMatch"] and final["bookBalanceKopecks"] == final["journalBalanceKopecks"] == 4_720_000,
            "Reversal must restore the balance and leave it consistent with the journal")

    filters = {"from": "2026-12-10", "to": "2026-12-10", "kind": "adjustment"}
    page = history(limit=1, **filters)
    require(len(page["operations"]) == 1 and page["nextCursor"], "First page must have a continuation")
    tail = history(limit=1, cursor=page["nextCursor"], **filters)
    require(len(tail["operations"]) == 1 and tail["nextCursor"] is None, "Second page must exhaust both adjustments")
    require(page["operations"] + tail["operations"] == [positive | {"isReversed": True}, original],
            "Same-day history must put the newest entry first and preserve both entries across pages")
    require([row["kind"] for row in history()["operations"]] == ["reversal", "adjustment", "adjustment", "opening"],
            "History must include originals, corrections and reversal ordered by date")
    require(history(kind="expense")["operations"] == [], "Corrections must not appear as expenses")
    history(400, cursor="invalid")
    history(400, **{"from": "2026-12-11", "to": "2026-12-10"})
    print("PASS: filtered journal, stable pagination, correction history, concurrent idempotency and stale balance.")

    def verify_after_restart():
        require(history(**filters)["operations"] == history_receipts, "Correction history did not survive DB restart")
        require(call(reconciliation, 200, correction) == original, "Correction replay did not survive DB restart")

    history_receipts = page["operations"] + tail["operations"]
    return verify_after_restart


def verify_ledger_upgrade(compose):
    def psql(database, *arguments):
        return compose("exec", "-T", "db", "psql", "-XAt", "--set=ON_ERROR_STOP=1",
                       "--username=financial_manager", f"--dbname={database}", *arguments, capture=True).stdout.strip()

    psql("financial_manager", "--command", "CREATE DATABASE ledger_upgrade")
    psql("ledger_upgrade", "--command", """
        CREATE SCHEMA identity;
        CREATE TABLE identity.users (id uuid PRIMARY KEY, login text UNIQUE NOT NULL, password_hash text NOT NULL);
        CREATE TABLE identity.spaces (id uuid PRIMARY KEY, owner_id uuid UNIQUE NOT NULL REFERENCES identity.users(id));
        """)
    psql("ledger_upgrade", "--file", "/docker-entrypoint-initdb.d/03-ledger.sql")
    psql("ledger_upgrade", "--command", """
        INSERT INTO identity.users VALUES ('10000000-0000-0000-0000-000000000001', 'upgrade', 'unused');
        INSERT INTO identity.spaces VALUES ('10000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000001');
        INSERT INTO ledger.accounts (space_id, id, name, kind, opened_on, balance_kopecks)
        VALUES ('10000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000003',
                'Existing account', 'bank', '2026-12-01', 12345);
        INSERT INTO ledger.operations (space_id, id, kind, amount_kopecks, debit_account_id, counterpart, booked_on, actor_id)
        VALUES ('10000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000004',
                'opening', 12345, '10000000-0000-0000-0000-000000000003', 'equity',
                '2026-12-01', '10000000-0000-0000-0000-000000000001');
        """)
    compose("exec", "-T", "-e", "Database__Name=ledger_upgrade", "api",
            "dotnet", "FinancialManager.Api.dll", "--apply-identity-schema")
    compose("exec", "-T", "-e", "Database__Name=ledger_upgrade", "api",
            "dotnet", "FinancialManager.Api.dll", "--apply-ledger-schema")
    require(psql("ledger_upgrade", "--command", """
        SELECT o.kind, a.balance_kopecks, o.previous_balance_kopecks IS NULL, sum(p.amount_kopecks)
        FROM ledger.operations AS o
        JOIN ledger.accounts AS a ON a.space_id = o.space_id AND a.id = o.debit_account_id
        JOIN ledger.postings AS p ON p.space_id = o.space_id AND p.operation_id = o.id
        GROUP BY o.kind, a.balance_kopecks, o.previous_balance_kopecks
        """) == "opening|12345|t|0", "Existing P2-02 ledger data did not survive the upgrade")
    print("PASS: schema upgrade preserves the populated P2-02 journal and account balance.")


def verify_budgets(port, context, first, second):
    def call(resource, expected=200, body=None, member=first, access=None):
        space, token = member
        path = f"/api/v1/spaces/{space}/{resource}"
        status, payload = request(port, path, context, "GET" if body is None else "POST", body, access or token)
        require(status == expected, f"{resource}: expected HTTP {expected}, got {status}: {payload!r}")
        return json.loads(payload) if payload else None

    def definition(name):
        return dict(id=str(uuid.uuid4()), name=name)

    def move(amount, source=None, target=None):
        return dict(id=str(uuid.uuid4()), fromBudgetId=source, toBudgetId=target, amountKopecks=amount)

    def by_id(snapshot):
        return {budget["id"]: budget["balanceKopecks"] for budget in snapshot["budgets"]}

    account = dict(definition("Budget test account"), kind="bank", openedOn="2026-12-10", openingKopecks=200_000)
    call("accounts", 201, account)
    baseline = call("budgets")
    capital = baseline["capitalKopecks"]
    require(baseline["unallocatedKopecks"] == capital and baseline["budgets"] == [], "Unallocated starts at capital")
    call("budgets", 404, access=second[1])

    food, reserve = definition("Food"), definition("Reserve")
    food_id, reserve_id = food["id"], reserve["id"]
    call("budgets", 201, food)
    call("budgets", 201, reserve)
    call("budgets", 200, food)
    call("budgets", 409, dict(food, name="Different"))
    foreign_budget = call("budgets", 201, definition("Foreign budget"), member=second)
    call("budgets/allocations", 404, move(1, target=foreign_budget["id"]))
    parent = call("categories", 201, definition("Groceries"))
    category = call("categories", 201, dict(definition("Vegetables"), parentId=parent["id"]))
    foreign_category = call("categories", 201, definition("Foreign category"), member=second)
    call("categories", 404, dict(definition("Foreign parent"), parentId=foreign_category["id"]))
    require({item["id"] for item in call("categories")} == {parent["id"], category["id"]},
            "Category tree leaked data across spaces")

    allocate = move(100_000, target=food_id)
    first_receipt = call("budgets/allocations", 201, allocate)
    call("budgets/allocations", 201, move(capital - 100_000, target=reserve_id))
    require(call("budgets/allocations", 200, allocate) == first_receipt, "Allocation replay changed the receipt")
    call("budgets/allocations", 409, dict(allocate, amountKopecks=1))
    call("budgets/allocations", 409, move(1, target=food_id))
    allocated = call("budgets")
    require(allocated["capitalKopecks"] == capital and allocated["unallocatedKopecks"] == 0,
            "F-04: virtual allocation changed capital")

    expense = dict(id=str(uuid.uuid4()), kind="expense", bookedOn="2026-12-11", fromAccountId=account["id"],
                   amountKopecks=150_000, budgetId=food_id, categoryId=category["id"])
    call("operations", 404, dict(expense, categoryId=foreign_category["id"]))
    call("operations", 404, dict(expense, budgetId=foreign_budget["id"]))
    entry = call("operations", 201, expense)
    require(call("operations", 200, expense) == entry and entry["categoryId"] == category["id"],
            "Expense metadata must be idempotent and included in the receipt")
    call("operations", 409, dict(expense, categoryId=parent["id"]))
    overspent = call("budgets")
    require(overspent["capitalKopecks"] == capital - 150_000 and
            overspent["availableToAllocateKopecks"] == 0 and overspent["fundingShortfallKopecks"] == 50_000 and
            by_id(overspent) == {food_id: -50_000, reserve_id: capital - 100_000},
            "F-05: overspending must persist without automatic reallocation")
    offer = call(f"budgets/{food_id}/coverage")
    require(offer["deficitKopecks"] == 50_000 and offer["sources"] == [
        {"fromBudgetId": reserve_id, "upToKopecks": 50_000}
    ], "F-05: proposed coverage must match the deficit")
    call("budgets/allocations", 201, move(50_000, source=reserve_id, target=food_id))
    covered = call("budgets")
    require(covered["capitalKopecks"] == overspent["capitalKopecks"] and covered["fundingShortfallKopecks"] == 0 and
            by_id(covered) == {food_id: 0, reserve_id: capital - 150_000}, "Coverage changed real funds")

    reversed_ = call("operations", 201, dict(id=str(uuid.uuid4()), kind="reversal", bookedOn="2026-12-12",
                     reversesId=expense["id"], reason="Test cancellation"))
    require(reversed_["budgetId"] == food_id and reversed_["categoryId"] == category["id"] and
            by_id(call("budgets"))[food_id] == 150_000, "Cancellation must restore the original budget")
    journal = call(f"operations?accountId={account['id']}")["operations"]
    require(journal[:2] == [reversed_, entry | {"isReversed": True}],
            "Journal must preserve classified expense and reversal separately")

    call("budgets/allocations", 201, move(2_000, source=food_id))
    path = f"/api/v1/spaces/{first[0]}/budgets/allocations"
    commands = [move(1_500, target=food_id), move(1_500, target=reserve_id)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda body: request(port, path, context, "POST", body, first[1]), commands))
    require(sorted(status for status, _ in results) == [201, 409] and call("budgets")["availableToAllocateKopecks"] == 500,
            "Concurrent allocations reserved the same unallocated funds twice")
    print("PASS: budgets, category isolation, nonblocking overspending, confirmed coverage, reversal and concurrent allocation.")


def verify_income(compose, port, context, other):
    def uid():
        return str(uuid.uuid4())

    code = compose("exec", "-T", "api", "dotnet", "FinancialManager.Api.dll",
                   "--issue-invitation", "member-income", capture=True).stdout.strip()
    status, payload = request(port, "/api/v1/mobile/invitations/accept", context, "POST",
                              dict(code=code, password=secrets.token_urlsafe(24)))
    require(status == 201, "Income fixture failed")
    token = json.loads(payload)["accessToken"]
    space = json.loads(request(port, "/api/v1/spaces", context, token=token)[1])[0]["id"]
    base = f"/api/v1/spaces/{space}/"

    def call(path, body=None, expected=200, access=token):
        status, payload = request(port, base + path, context, "GET" if body is None else "POST", body, access)
        require(status == expected, f"Income {path}: expected {expected}, got {status}: {payload!r}")
        return json.loads(payload) if payload else None

    def rules(*weights):
        return [dict(budgetId=budget, basisPoints=weight) for budget, weight in zip(ids, weights)]

    def preview(amount, choice, expected=200):
        return call("income/preview", dict(amountKopecks=amount, selection=choice), expected)

    def income(amount, plan):
        return dict(id=uid(), kind="income", amountKopecks=amount, bookedOn="2026-12-12",
                    toAccountId=account, incomePlan=plan)

    account = uid()
    call("accounts", dict(id=account, kind="bank", name="Income", openedOn="2026-12-01", openingKopecks=0), 201)
    ids = [call("budgets", dict(id=uid(), name=name), 201)["id"] for name in ["A", "B", "C", "D"]]
    template = dict(id=uid(), itemId=uid(), kind="template", version=1, name="Salary", rules=rules(3000, 3000, 2000, 2000))
    source = dict(id=uid(), itemId=uid(), kind="source", version=1, name="Work", defaultTemplateId=template["itemId"])
    choice = dict(sourceId=source["itemId"], templateId=template["itemId"], version=1,
                  rules=template["rules"], coverFirst=False)
    call("income/versions", template, 201)
    call("income/versions", source, 201)
    call("income/versions", source)
    call("income/catalog", expected=404, access=other[1])
    call("income/versions", dict(template, id=uid(), version=2, rules=rules(9000, 2000)), 400)
    preview(100, dict(choice, rules=rules(-1, 2000)), 400)
    preview(100, dict(choice, rules=[rules(1)[0]] * 2), 400)
    preview(100, dict(choice, rules=[dict(budgetId=uid(), basisPoints=500)]), 404)
    for amount, weights, expected in [(1, [5000, 5000], [1, 0]), (1, [5000], [1]),
                                      (10_000, [3333, 3333, 3334], [3333, 3333, 3334]),
                                      (2**63 - 1, [5000, 5000], [2**62, 2**62 - 1]),
                                      (1_000_000, [3000, 2000], [300_000, 200_000])]:
        plan = preview(amount, dict(choice, rules=rules(*weights)))
        require([line["amountKopecks"] for line in plan["shares"]] == expected and
                sum(expected) + plan["unallocatedKopecks"] == amount, "Income rounding mismatch")
    plan = preview(10_000_000, choice)
    require(call("operations")["operations"] == [] and call("budgets")["capitalKopecks"] == 0,
            "Preview wrote financial data")
    command = income(10_000_000, plan)
    call("operations", dict(command, incomePlan=dict(plan, unallocatedKopecks=1)), 409)
    with ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(lambda _: request(port, base + "operations", context, "POST", command, token), range(2)))
    require(sorted(status for status, _ in replies) == [200, 201] and json.loads(replies[0][1]) == json.loads(replies[1][1]),
            "Concurrent confirmations must produce a single receipt")
    snapshot = call("budgets")
    require(snapshot["capitalKopecks"] == 10_000_000 and
            [b["balanceKopecks"] for b in snapshot["budgets"]] == [3000000, 3000000, 2000000, 2000000],
            "F-03: wrong budget effects")
    updated = dict(template, id=uid(), version=2, rules=rules(10000))
    call("income/versions", updated, 201)
    call("income/versions", dict(updated, id=uid()), 409)
    require(call("operations", command)["incomePlan"] == plan, "Replay changed after a template edit")
    call("operations", dict(command, id=uid()), 409)
    require(call("operations")["operations"][0]["incomePlan"] == plan, "Historical distribution changed")
    undo_path = "income/" + command["id"] + "/reversal-preview"
    undo = dict(id=uid(), kind="reversal", bookedOn="2026-12-12", reason="Correction",
                reversesId=command["id"], reversalPreview=call(undo_path))
    call("operations", dict(id=uid(), kind="expense", bookedOn="2026-12-12", amountKopecks=500_000,
                            fromAccountId=account, budgetId=ids[0]), 201)
    call("operations", undo, 409)
    undo["reversalPreview"] = call(undo_path)
    require(undo["reversalPreview"][0]["afterKopecks"] == -500_000, "Missing overdraft warning")
    call("operations", undo, 201)
    call("operations", undo)
    require(call("budgets")["capitalKopecks"] == -500_000, "Reversal did not restore account balance")
    choice.update(version=2, rules=rules(0, 10000))
    preview(10_000_000, choice, 409)
    covered = preview(10_000_000, dict(choice, coverFirst=True))
    require(covered["heldKopecks"] == 500_000 and covered["shares"][1]["amountKopecks"] == 9_500_000 and
            covered["coverage"] == [dict(budgetId=ids[0], amountKopecks=500_000)], "Incorrect deficit coverage")
    manual = preview(10_000_000, dict(choice, rules=rules(0, 9500)))
    require(manual["unallocatedKopecks"] == 500_000, "Manual distribution did not preserve the remainder")
    call("operations", income(10_000_000, covered), 201)
    require([b["balanceKopecks"] for b in call("budgets")["budgets"]] == [0, 9500000, 0, 0],
            "Coverage did not post exactly once")
    require(next(v for v in call("income/catalog") if v["kind"] == "template")["rules"] == updated["rules"],
            "One-time override rewrote template")
    # A payment outside the budgets leaves a funding gap without a negative budget.
    call("operations", dict(id=uid(), kind="expense", bookedOn="2026-12-12", amountKopecks=500_000,
                            fromAccountId=account), 201)
    restored = preview(10_000_000, dict(choice, coverFirst=True))
    require(restored["coverage"] == [] and restored["heldKopecks"] == 500_000 and
            restored["unallocatedKopecks"] == 500_000 and restored["shares"][1]["amountKopecks"] == 9_500_000,
            "Unbudgeted spending must restore funding without an extra allocation")
    plain = preview(123, dict(sourceId=source["itemId"], rules=[], coverFirst=False))
    call("operations", income(123, plain), 201)
    call("operations", income(10_000_000, restored), 409)
    require(call("budgets")["capitalKopecks"] == 9_000_123, "Stale offline confirmation changed capital")
    print("PASS: income preview, versions, rounding, deficit choices, replay, stale reversal and budget audit.")


def verify_family(compose, port, context, first, second):
    root = "/api/v1"
    today = datetime.now(timezone(timedelta(hours=3))).date()
    month = today.replace(day=1)
    last_month = month - timedelta(days=1)

    def call(path, member, expect=200, body=None):
        status, payload = request(port, root + path, context, "POST" if body is not None else "GET",
                                  body, member[1] if member else None)
        require(status == expect, f"{path}: expected {expect}, got {status}")
        return json.loads(payload) if payload else None

    def uid():
        return str(uuid.uuid4())

    code = compose("exec", "-T", "api", "dotnet", "FinancialManager.Api.dll", "--issue-invitation",
                   "family-reader", capture=True).stdout.strip()
    session = call("/mobile/invitations/accept", None, 201, {"code": code, "password": secrets.token_urlsafe(24)})
    observer_token = session["accessToken"]
    observer = (call("/spaces", (None, observer_token))[0]["id"], observer_token)

    def family(name, mode):
        space = uid()
        call("/families", first, 201, {"id": space, "name": name, "mode": mode})
        return space, "/families/" + space, "/spaces/" + space

    def invite(prefix, login, role, owner=first):
        return call(prefix + "/invitations", owner, 201, {"id": uid(), "login": login, "role": role})

    def accept(user, invite, status=200):
        return call("/families/accept", user, status, {"code": invite["code"]})

    def account(member):
        ident = uid()
        call(f"/spaces/{member[0]}/accounts", member, 201,
             {"id": ident, "name": "Private family-test account", "kind": "bank",
              "openingKopecks": 100000, "openedOn": str(last_month)})
        return ident

    private_first, private_second = account(first), account(second)
    space, prefix, ledger = family("Shared bank", "bank")
    pending = invite(prefix, "family-reader", "observer")
    accept(second, pending, 404)
    call(prefix + f"/invitations/{pending['id']}/revoke", first, body={})
    accept(observer, pending, 404)
    accept(second, invite(prefix, "member-b", "member"))
    observer_invite = invite(prefix, "family-reader", "observer")
    accept(observer, observer_invite)
    accept(observer, observer_invite, 409)
    roster = {m["login"]: m["id"] for m in call(prefix + "/members", first)}
    goal = {"month": str(month), "version": 1, "goalKopecks": 20000,
            "rules": [{"memberId": roster["member-a"], "fixedKopecks": 10000},
                      {"memberId": roster["member-b"], "basisPoints": 2500}]}
    call(prefix + "/plans", second, 404, goal)
    call(prefix + "/plans", first, body=goal)
    next_month = (month + timedelta(days=32)).replace(day=1)
    plan_edits = [goal | {"month": str(next_month), "goalKopecks": amount} for amount in (21000, 22000)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(request, port, root + prefix + "/plans", context, "POST", edit, first[1])
                for edit in plan_edits]
        edits = [job.result() for job in jobs]
    require(sorted(status for status, _ in edits) == [200, 409], "Competing family plan edits both changed the same version")
    winner = next(edit for edit, (status, _) in zip(plan_edits, edits) if status == 200)
    rejected = next(payload for status, payload in edits if status == 409)
    require(json.loads(rejected)["code"] == "family_plan_changed", "Expected a conflict for the stale family plan version")
    saved = call(prefix + f"/summary?date={next_month}", first)
    require(saved["version"] == 1 and saved["goalKopecks"] == winner["goalKopecks"],
            "The stale edit overwrote the winning family plan")
    call(f"/spaces/{second[0]}/operations", second, 201, {"id": uid(), "kind": "income", "bookedOn": str(today),
        "amountKopecks": 40000, "toAccountId": private_second})

    def movement(account_id, amount, day=today, kind="contribution"):
        return {"id": uid(), "kind": kind, "accountId": account_id, "bookedOn": str(day), "amountKopecks": amount}

    call(prefix + "/movements", second, 404, movement(private_first, 1000))
    call(prefix + "/movements", observer, 404, movement(private_first, 1000))
    first_deposit = movement(private_first, 6000)
    call(prefix + "/movements", first, 201, first_deposit)
    call(prefix + "/movements", first, body=first_deposit)
    call(prefix + "/movements", first, 201, movement(private_first, 4000))
    call(prefix + "/movements", second, 201, movement(private_second, 8000))
    expense = {"id": uid(), "kind": "expense", "bookedOn": str(today), "amountKopecks": 3000, "fromAccountId": space}
    call(ledger + "/operations", observer, 404, expense)
    call(ledger + "/operations", second, 201, expense)
    snapshots = []
    journals = []
    for member in [first, second, observer]:
        snapshots.append(call(ledger + "/accounts", member))
        journals.append(call(ledger + "/operations", member))
        foreign = second if member == first else first
        call(f"/spaces/{foreign[0]}/accounts", member, 404)
        call(f"/spaces/{foreign[0]}/operations", member, 404)
        call(ledger + "/operations?accountId=" + private_first, member, 404)
    require(snapshots[0] == snapshots[1] == snapshots[2] and snapshots[0]["accounts"][0]["balanceKopecks"] == 15000,
            "Expected one common account balance for two writers and an observer")
    require(journals[0] == journals[1] == journals[2] and len(journals[0]["operations"]) == 4,
            "Shared journal differs or replay created a duplicate")
    require(private_first not in json.dumps(journals) and private_second not in json.dumps(journals),
            "A shared movement leaked a private account identifier")
    report = call(prefix + "/summary?period=month", observer)
    require(report["progressPercent"] == 90 and report["statistics"]["expenseKopecks"] == 3000 and
            report["statistics"]["incomeKopecks"] == 0 and report["ownGoalKopecks"] is None,
            "Transfers or private income leaked into the public calculation")
    require(call(prefix + "/summary", second)["ownGoalKopecks"] == 10000, "Private percent calculation is incorrect")
    for period in ("week", "quarter", "year"):
        require(call(prefix + "/summary?period=" + period, first)["statistics"]["expenseKopecks"] == 3000,
                f"Shared expense missing for {period}")
    extra_a = expense | {"id": uid(), "amountKopecks": 400}
    extra_b = expense | {"id": uid(), "amountKopecks": 600}
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(call, ledger + "/operations", member, 201, extra)
                for member, extra in [(first, extra_a), (second, extra_b)]]
        for job in jobs:
            job.result()
    require(call(ledger + "/accounts", observer)["accounts"][0]["balanceKopecks"] == 14000,
            "Concurrent family writes lost an update")
    cross = {"id": uid(), "kind": "reversal", "reversesId": extra_a["id"],
             "reason": "Test correction", "bookedOn": str(today)}
    call(ledger + "/operations", second, 404, cross)
    call(ledger + "/operations", first, 201, cross)
    call(ledger + "/operations", first, 201, cross | {"id": uid(), "reversesId": extra_b["id"]})
    require(call(ledger + "/accounts", observer)["accounts"][0]["balanceKopecks"] == 15000,
            "Family correction failed to restore the balance")
    call(prefix + "/plans", first, 409, goal | {"version": 2})
    call(prefix + "/movements", second, 201, movement(private_second, 1000, last_month))
    closing = {"id": uid(), "month": str(last_month.replace(day=1)), "action": "distribute",
               "payouts": [{"memberId": roster["member-b"], "amountKopecks": 1000}]}
    call(prefix + "/closures", first, body=closing)
    path = prefix + "/closures/" + closing["id"]
    call(path + "/approve", first, body={})
    call(path + "/approve", second, 404, {"accountId": private_first})
    call(path + "/approve", second, body={"accountId": private_second})
    require(private_second not in json.dumps(call(prefix + "/closures", observer)), "Payout leaked a private account")
    call(path + "/confirm", first, body={"confirmed": True})
    call(path + "/confirm", first, body={"confirmed": True})
    require(call(ledger + "/accounts", observer)["accounts"][0]["balanceKopecks"] == 15000,
            "Bank payout did not restore the expected balance")
    call(prefix + "/members/revoke", first, body={"userId": roster["family-reader"]})
    call(ledger + "/accounts", observer, 404)
    call(ledger + "/operations", observer, 404)
    call(prefix + "/summary", observer, 404)
    queued = expense | {"id": uid(), "amountKopecks": 700}
    with ThreadPoolExecutor(max_workers=2) as pool:
        write = pool.submit(request, port, root + ledger + "/operations", context, "POST", queued, second[1])
        revoke = pool.submit(call, prefix + "/members/revoke", first, body={"userId": roster["member-b"]})
        write_status, _ = write.result()
        revoke.result()
    require(write_status in (201, 404), "The concurrent expense must either commit before revocation or be denied")
    post_revoke = call(ledger + "/operations", first)["operations"]
    booked = [entry for entry in post_revoke if entry["id"] == queued["id"]]
    committed = write_status == 201
    require(len(booked) == int(committed) and (not booked or booked[0]["amountKopecks"] == 700),
            "The result of the concurrent expense differs from the journal")
    expected_balance = 15000 - (700 if committed else 0)
    require(call(ledger + "/accounts", first)["accounts"][0]["balanceKopecks"] == expected_balance,
            "Concurrent revocation and expense produced an incorrect balance")
    call(ledger + "/operations", second, 404, expense)
    call(ledger + "/operations", second, 404, queued)
    call(ledger + "/operations", second, 404, queued | {"id": uid()})
    call(ledger + "/operations", second, 404)
    require(call(ledger + "/operations", first)["operations"] == post_revoke,
            "A revoked member changed the journal using an active session")
    require(len(call("/spaces", second)) == 1, "Revoked family is still visible")
    call(f"/spaces/{second[0]}/accounts", second)
    print("PASS: family balance and journal, personal isolation, observer and writer revocation, reports and partial contributions.")
    print("PASS: competing family plan edits, expense racing revocation and denied offline replay after revocation.")

    virtual, prefix, ledger = family("Custody", "virtual")
    accept(second, invite(prefix, "member-b", "member"))
    call(prefix + "/movements", first, 201, movement(private_first, 20000, last_month))
    call(prefix + "/movements", second, 201, movement(private_second, 10000, last_month))
    first_personal = f"/spaces/{first[0]}/accounts"
    before = next(a for a in call(first_personal, first)["accounts"] if a["id"] == private_first)
    require(before["balanceKopecks"] == 90000, "A virtual contribution changed the real personal balance")
    spent = movement(private_first, 2500, last_month, "spend")
    call(prefix + "/movements", first, 201, spent)
    end = next(a for a in call(first_personal, first)["accounts"] if a["id"] == private_first)
    require(end["balanceKopecks"] == 87500, "Virtual spending did not affect the custodian's real balance")
    require(call(ledger + "/accounts", second)["accounts"][0]["balanceKopecks"] == 27500, "Incorrect virtual balance")
    reverse = {"id": uid(), "reversesId": spent["id"], "reason": "Test correction", "bookedOn": str(last_month)}
    call(prefix + "/movements/reverse", second, 404, reverse)
    call(prefix + "/movements/reverse", first, 201, reverse)
    call(prefix + "/movements/reverse", first, body=reverse)
    require(call(ledger + "/accounts", second)["accounts"][0]["balanceKopecks"] == 30000, "Virtual reversal was not atomic")
    call(prefix + "/movements", first, 201, spent | {"id": uid()})
    proposal = {"id": uid(), "month": str(last_month.replace(day=1)), "action": "distribute",
                "payouts": [{"memberId": roster["member-a"], "amountKopecks": 5000}]}
    call(prefix + "/closures", first, body=proposal)
    ending = prefix + "/closures/" + proposal["id"]
    call(ending + "/approve", first, body={})
    call(ending + "/confirm", first, 409, {"confirmed": True})
    call(ending + "/approve", second, body={})
    call(ending + "/confirm", first, body={"confirmed": True})
    call(ending + "/confirm", first, body={"confirmed": True})
    call(prefix + "/movements", first, 409, movement(private_first, 1000, last_month))
    require(call(ledger + "/accounts", second)["accounts"][0]["balanceKopecks"] == 22500, "Release duplicated on replay")
    print("PASS: virtual custody, spending, unanimous month close, replay and protection of a closed period.")

    shared, prefix, ledger = family("Mixed purchases", "bank")
    accept(second, invite(prefix, "member-b", "member"))
    accept(observer, invite(prefix, "family-reader", "observer"))
    groceries = uid()
    call(ledger + "/budgets", first, 201, {"id": groceries, "name": "Groceries"})
    original = {"id": uid(), "accountId": shared, "payerId": roster["member-a"], "paidFromFamily": True,
                "bookedOn": str(today), "totalKopecks": 100000, "rememberRules": True,
                "fiscalKey": "1000000000:1234:5678",
                "lines": [
                    {"name": "Milk", "quantity": 1, "totalKopecks": 70000,
                     "category": "Groceries", "budgetId": groceries, "parts": [{"quantity": 1}]},
                    {"name": "Energy drink", "quantity": 2, "totalKopecks": 30000,
                     "parts": [{"quantity": 1, "memberId": roster["member-a"]},
                               {"quantity": 1, "memberId": roster["member-b"]}]}]}
    call(ledger + "/operations", first, 201, {"id": uid(), "kind": "income", "bookedOn": str(today),
        "amountKopecks": 200000, "toAccountId": shared})
    preview = call(prefix + "/purchases/preview", first, body=original)
    require(preview["familyKopecks"] == 70000, "Wrong family allocation")
    penny = original | {"totalKopecks": 100001, "lines": [original["lines"][0], original["lines"][1] | {"totalKopecks": 30001}]}
    split = call(prefix + "/purchases/preview", first, body=penny)["lines"][1]["parts"]
    require([part["amountKopecks"] for part in split] == [15001, 15000], "Inconsistent rounding of split quantities")
    call(prefix + "/purchases", observer, 404, original)
    call(prefix + "/purchases", first, 201, original)
    call(prefix + "/purchases", first, body=original)
    call(prefix + "/purchases", first, 409, original | {"id": uid()})
    cards = call(prefix + "/purchases", observer)
    require(len(cards) == 1 and len(cards[0]["purchase"]["lines"][1]["parts"]) == 2 and
            [d["remainingKopecks"] for d in cards[0]["obligations"]] == [15000, 15000],
            "Family-paid purchase or attributed obligations are not visible")
    require(call(prefix + "/purchases/rules", first)[0]["category"] == "Groceries" and
            call(prefix + "/purchases/rules", first)[0]["budgetId"] == groceries and
            call(prefix + "/purchases/rules", second) == [], "Saved product rule leaked across users")
    require(call(ledger + "/budgets", first)["budgets"][0]["balanceKopecks"] == -70000, "Family budget counted the personal share")
    require(call(ledger + "/accounts", second)["accounts"][0]["balanceKopecks"] == 100000, "Purchase did not debit full amount once")

    personal = original | {"id": uid(), "accountId": private_second, "payerId": roster["member-b"],
        "paidFromFamily": False, "fiscalKey": None, "totalKopecks": 14567, "lines": [
            {"name": "Bread", "quantity": 1, "totalKopecks": 10000, "category": "Mixed bread", "parts": [{"quantity": 1}]},
            {"name": "Private merchandise", "quantity": 1, "totalKopecks": 4567,
             "parts": [{"quantity": 1, "memberId": roster["member-b"]}]}]}
    call(prefix + "/purchases", second, 201, personal)
    personal_report = f"/spaces/{second[0]}/statistics?from={today}&to={today}"
    before_refund = call(personal_report, second)
    require(any(item["name"] == "Mixed bread" and item["expenseKopecks"] == 10000 for item in before_refund["categories"]),
            "Personally funded mixed purchase must retain the category of its paid line")
    visible = json.dumps(call(prefix + "/purchases", first))
    require("Private merchandise" not in visible and private_second not in visible and "14567" not in visible,
            "Personal payment details leaked to another member")
    settle = {"id": uid(), "purchaseId": original["id"], "memberId": roster["member-b"], "direction": "to_family",
              "accountId": private_first, "bookedOn": str(today), "amountKopecks": 10000}
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(request, port, root + prefix + "/purchases/settlements", context, "POST",
                            settle | {"id": uid()}, first[1]) for _ in range(2)]
        require(sorted(job.result()[0] for job in jobs) == [201, 409], "Concurrent payments overpaid the obligation")
    reimbursement = settle | {"id": uid(), "purchaseId": personal["id"], "direction": "from_family",
                              "accountId": private_second, "amountKopecks": 4000}
    call(prefix + "/purchases/settlements", first, 404, reimbursement)
    call(prefix + "/purchases/settlements", second, 201, reimbursement)
    call(prefix + "/purchases/settlements", second, body=reimbursement)
    report = call(prefix + "/summary", observer)["statistics"]
    require(report["expenseKopecks"] == 80000 and report["compensationNetKopecks"] == 6000,
            "Compensation counted as a second purchase or lost a transfer")
    require(call(ledger + "/accounts", observer)["accounts"][0]["balanceKopecks"] == 106000,
            "Unexpected family balance after partial compensation")
    refund = {"id": uid(), "purchaseId": original["id"], "row": 1, "memberId": roster["member-b"],
              "quantity": 1, "amountKopecks": 15000, "bookedOn": str(today)}
    call(prefix + "/purchases/refunds", second, 404, refund)
    call(prefix + "/purchases/refunds", first, 201, refund)
    call(prefix + "/purchases/refunds", first, body=refund)
    call(prefix + "/purchases/refunds", first, 409, refund | {"id": uid()})
    card = next(item for item in call(prefix + "/purchases", observer) if item["purchase"]["id"] == original["id"])
    require(any(d["direction"] == "from_family" and d["remainingKopecks"] == 10000 for d in card["obligations"]),
            "Refund did not create an obligation for the amount already paid")
    bread = refund | {"id": uid(), "purchaseId": personal["id"], "row": 0, "memberId": None, "amountKopecks": 10000}
    call(prefix + "/purchases/refunds", second, 201, bread)
    after_refund = call(personal_report, second)
    require(after_refund["expenseKopecks"] == before_refund["expenseKopecks"] - 10000 and
            after_refund["incomeKopecks"] == before_refund["incomeKopecks"] and
            all(item["name"] != "Mixed bread" for item in after_refund["categories"]),
            "Shared purchase refund must offset its original category, while compensation stays out of turnover")
    require(call(prefix + "/summary", observer)["statistics"]["expenseKopecks"] == 70000,
            "Refund of a personally funded family item did not reduce family expenses")
    require(call(ledger + "/accounts", observer)["accounts"][0]["balanceKopecks"] == 121000,
            "Refund credited the wrong account")
    call(prefix + "/members/revoke", first, body={"userId": roster["family-reader"]})
    call(prefix + "/purchases", observer, 404)
    call(f"/spaces/{observer[0]}/accounts", observer)
    print("PASS: mixed purchases, budget rules, projection privacy, partial settlements, concurrent payments and refunds.")


def verify_receipt_qr(compose, port, context, first, second):
    root = f"/api/v1/spaces/{first[0]}/"
    token = first[1]
    account = str(uuid.uuid4())
    reviewed = "t=20261201T1300&s=12.34&fn=9999999999999999&i=42&fp=2&n=1"

    def call(path, expect=200, body=None, bearer=token):
        status, payload = request(port, path, context, "POST" if body is not None else "GET", body, bearer)
        require(status == expect, f"QR {path}: expected {expect}, got {status}")
        return json.loads(payload) if payload else None

    def submit(qr, expect=201):
        return call(root + "receipts", expect, {"qr": qr})

    call(root + "accounts", 201, {"id": account, "name": "QR fixture", "kind": "cash",
                                 "openedOn": "2026-12-01", "openingKopecks": 0})
    submit("https://example.invalid", 400)
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(request, port, root + "receipts", context, "POST", {"qr": reviewed}, token) for _ in range(2)]
        created = [job.result() for job in jobs]
    require(sorted(status for status, _ in created) == [200, 201], "Concurrent scan must create one draft")
    receipt = json.loads(created[0][1])
    require(all(json.loads(payload)["id"] == receipt["id"] for _, payload in created), "QR retries changed draft identity")
    submit(reviewed.replace("12.34", "12.35"), 409)
    bad = submit(reviewed.replace("i=42", "i=43"))
    mismatch = submit(reviewed.replace("i=42", "i=44"))
    returned = submit(reviewed.replace("i=42", "i=45").replace("n=1", "n=2"))
    potential_duplicate = submit(reviewed.replace("i=42", "i=46"))
    call(root + "receipts", 404, bearer=second[1])
    call(root + "receipts/" + receipt["id"] + "/confirm", 404, {"accountId": account}, second[1])
    deadline = time.monotonic() + 30
    while True:
        by_id = {row["id"]: row for row in call(root + "receipts")["drafts"]}
        if all(by_id[row["id"]]["state"] in ("ready", "review") for row in (receipt, bad, mismatch, returned, potential_duplicate)):
            break
        require(time.monotonic() < deadline, "Receipt provider queue did not recover")
        time.sleep(0.5)
    require(by_id[receipt["id"]]["items"] == [{"name": "Тестовый товар", "quantity": 1, "totalKopecks": 1234}]
            and by_id[bad["id"]]["issue"] == "invalid_receipt"
            and by_id[mismatch["id"]]["issue"] == "details_mismatch", "Invalid receipt normalization")
    call(root + "receipts/" + returned["id"] + "/confirm", 409, {"accountId": account})
    path = root + "receipts/" + receipt["id"] + "/confirm"
    call(path, 200, {"accountId": account})
    call(path, 200, {"accountId": account})
    call(root + "receipts/" + potential_duplicate["id"] + "/confirm", 409, {"accountId": account})
    operations = call(root + "operations?accountId=" + account)["operations"]
    require(len(operations) == 1 and operations[0]["amountKopecks"] == 1234,
            "Confirmation must post one expense")
    # Simulate a process killed after it reserved a job. The replacement worker sees an expired lease.
    interrupted = str(uuid.uuid4())
    qr = reviewed.replace("i=42", "i=48")
    compose("stop", "api")
    compose("exec", "-T", "db", "psql", "-XAt", "--set=ON_ERROR_STOP=1",
            "--username=financial_manager", "--dbname=financial_manager", "--command",
            f"""INSERT INTO receipts.drafts(id, space_id, actor_id, fiscal_key, amount_kopecks, booked_on,
                operation_type, qr, state, next_attempt, attempts)
                SELECT '{interrupted}', id, owner_id, '9999999999999999:48:2', 1234, '2026-12-01',
                    1, '{qr}', 'fetching', now()-interval '1 second', 1 FROM identity.spaces WHERE id = '{first[0]}'""",
            capture=True)
    compose("start", "api")
    wait_for_status(port, "/health/ready", context, 200)
    deadline = time.monotonic() + 20
    while True:
        recovered = next(row for row in call(root + "receipts")["drafts"] if row["id"] == interrupted)
        if recovered["state"] == "ready":
            break
        require(time.monotonic() < deadline, "Server restart left the receipt stuck in fetching")
        time.sleep(0.5)
    print("PASS: receipt QR deduplication, delayed provider results, privacy, mismatch, refund review and atomic confirmation.")
    return receipt["id"], account


def verify_receipt_items(port, context, first, second):
    personal = f"/api/v1/spaces/{first[0]}/"
    receipts = personal + "receipts"
    today = "2026-12-01"

    def uid():
        return str(uuid.uuid4())

    def call(path, expect=200, body=None, member=first):
        status, payload = request(port, path, context, "POST" if body is not None else "GET", body, member[1])
        require(status == expect, f"Receipt items {path}: expected {expect}, got {status}")
        return json.loads(payload) if payload else None

    def scan(number, amount, operation=1, date="20261201"):
        return call(receipts, 201, {"qr": f"t={date}T1300&s={amount}&fn=9999999999999999&i={number}&fp=9&n={operation}"})

    def ready(*drafts):
        ids = {draft["id"] for draft in drafts}
        deadline = time.monotonic() + 30
        while True:
            found = {row["id"] for row in call(receipts)["drafts"] if row["state"] == "ready"}
            if ids <= found:
                return
            require(time.monotonic() < deadline, "Expected normalized receipt positions")
            time.sleep(.5)

    account, budget, debit = uid(), uid(), uid()
    call(personal + "accounts", 201, {"id": account, "name": "Receipt link", "kind": "cash",
                                      "openingKopecks": 0, "openedOn": today})
    call(personal + "budgets", 201, {"id": budget, "name": "Receipt items"})
    call(personal + "operations", 201, {"id": debit, "kind": "expense", "fromAccountId": account,
                                        "bookedOn": today, "amountKopecks": 800})
    purchase, refund = scan(51, "8.00"), scan(52, "3.00", 2, "20261202")
    mixed = scan(50, "1000.00")
    ready(purchase, refund, mixed)
    path = receipts + "/" + purchase["id"]
    matches = call(path + "/matches?accountId=" + account)
    require(matches["requiresChoice"] and [entry["id"] for entry in matches["candidates"]] == [debit],
            "The original debit must be offered as a match")
    cmd = {"accountId": account, "existingPaymentId": debit,
           "items": [{"row": 0, "category": "Groceries", "budgetId": budget}], "rememberRules": True}
    call(path + "/confirm", 404, cmd, second)
    call(path + "/confirm", 409, cmd | {"existingPaymentId": uid()})
    call(path + "/confirm", body=cmd)
    call(path + "/confirm", body=cmd)
    require(len(call(personal + "operations?accountId=" + account)["operations"]) == 1, "Linking duplicated an expense")
    rules = call(receipts + "/rules")
    require(any(rule["category"] == "Groceries" and rule["budgetId"] == budget for rule in rules), "Item rule was not saved")
    path = receipts + "/" + refund["id"] + "/refunds"
    require([option["id"] for option in call(path + "/originals")] == [purchase["id"]], "Refund did not find original")
    report_path = personal + f"statistics?from={today}&to=2026-12-02"
    before = call(report_path)
    require({item["name"]: item["expenseKopecks"] for item in before["categories"]}["Groceries"] == 800,
            "The linked receipt must classify the original expense once")
    call(path, body={"originalId": purchase["id"]})
    call(path, body={"originalId": purchase["id"]})
    after = call(report_path)
    require(after["expenseKopecks"] == before["expenseKopecks"] - 300 and after["incomeKopecks"] == before["incomeKopecks"] and
            {item["name"]: item["expenseKopecks"] for item in after["categories"]}["Groceries"] == 500,
            "A linked refund must lower the original expense category and leave income unchanged on replay")
    refund_day = call(personal + "statistics?from=2026-12-02&to=2026-12-02")
    require(any(item["name"] == "Groceries" and item["expenseKopecks"] == -300 for item in refund_day["categories"]),
            "The category of a purchase outside the selected period must be retained for its refund")
    balances = call(personal + "budgets")["budgets"]
    require(next(row for row in balances if row["id"] == budget)["balanceKopecks"] == -500, "Refund did not restore budget")
    history = call(receipts + "/products?" + urlencode({"name": "Тестовый чай"}))
    require({purchase["id"], refund["id"]} <= {record["id"] for record in history}, "Product history omitted purchase or refund")

    family, payment = uid(), uid()
    call("/api/v1/families", 201, {"id": family, "name": "Receipt import", "mode": "bank"})
    family_path = f"/api/v1/families/{family}/"
    family_ledger = f"/api/v1/spaces/{family}/"
    invitation = call(family_path + "invitations", 201, {"id": uid(), "login": "member-b", "role": "member"})
    call("/api/v1/families/accept", body={"code": invitation["code"]}, member=second)
    members = {member["login"]: member["id"] for member in call(family_path + "members")}
    call(family_ledger + "operations", 201, {"id": payment, "kind": "expense", "fromAccountId": family,
                                            "bookedOn": today, "amountKopecks": 100000})
    matching = call(receipts + "/" + mixed["id"] + "/matches?" + urlencode({"accountId": family, "familyId": family}))
    require(matching["requiresChoice"] and [entry["id"] for entry in matching["candidates"]] == [payment],
            "Family match did not find the original shared debit")
    command = {"id": mixed["id"], "receiptId": mixed["id"], "accountId": family, "payerId": members["member-a"],
               "paidFromFamily": True, "bookedOn": today, "totalKopecks": 100000, "existingPaymentId": payment,
               "lines": [{"name": "Молоко", "quantity": 1, "totalKopecks": 70000, "parts": [{"quantity": 1}]},
                         {"name": "Энергетик", "quantity": 2, "totalKopecks": 30000,
                          "parts": [{"quantity": 1, "memberId": members["member-a"]},
                                    {"quantity": 1, "memberId": members["member-b"]}]}]}
    call(family_path + "purchases", 404, command | {"payerId": members["member-b"]}, second)
    call(family_path + "purchases", 400, command | {"lines": [command["lines"][0] | {"name": "Edited"}, command["lines"][1]]})
    call(family_path + "purchases", 201, command)
    call(family_path + "purchases", body=command)
    family_items = call(family_path + "purchases", member=second)
    require(len(family_items) == 1 and family_items[0]["purchase"]["familyKopecks"] == 70000 and
            len(family_items[0]["obligations"]) == 2, "Mixed receipt did not create its family projection and compensation")
    require(len(call(family_ledger + "operations", member=second)["operations"]) == 1,
            "Family import inserted a second payment")
    summary = call(family_path + "summary?date=" + today, member=second)
    require(summary["statistics"]["expenseKopecks"] == 70000, "Shared report counted the personal share")
    call(family_ledger + f"statistics?from={today}&to={today}", 404, member=second)
    print("PASS: receipt item rules, payment matching, linked refund and imported mixed purchase without a duplicate debit.")


def verify_mail_receipts(compose, port, context, first, second, posted_qr):
    root = f"/api/v1/spaces/{first[0]}/"
    receipts = root + "receipts"
    status_path = receipts + "/mail"

    def call(path, expect=200, body=None, member=first):
        status, payload = request(port, path, context, "POST" if body is not None else "GET", body, member[1])
        require(status == expect, f"Mail {path}: expected {expect}, got {status}")
        return json.loads(payload) if payload else None

    def run_sync():
        before = call(status_path)["updatedAt"]
        call(status_path + "/sync", body={})
        stop = time.monotonic() + 30
        while True:
            status = call(status_path)
            require(status["error"] is None, f"Mail processing failed: {status['error']}")
            if status["updatedAt"] != before and not status["running"] and status["matched"] == 2:
                return status
            require(time.monotonic() < stop, "Mail sync did not finish")
            time.sleep(.2)

    call(status_path, 404, member=second)
    call(status_path + "/sync", 404, {}, second)
    before_ledger = call(root + "operations")["operations"]
    before = len(call(receipts)["drafts"])
    status = run_sync()
    require((status["imported"], status["matched"], status["review"]) == (2, 2, 1),
            "Expected two new receipts, two deduplicated messages, one unknown format")
    drafts = call(receipts)["drafts"]
    require(len(drafts) == before + 2, "Mail made an unexpected number of new drafts")
    posted = next(d for d in drafts if d["id"] == posted_qr)
    require(posted["state"] == "posted" and posted["fromMail"] and posted["items"][0]["name"] == "Тестовый товар",
            "Mail should link to the posted QR draft and preserve its original items")
    qr = {"qr": "t=20261202T1819&s=10.00&fn=9999999999999999&i=805&fp=2&n=1"}
    from_mail = next(d for d in drafts if d["amountKopecks"] == 1000 and d["fromMail"])
    require(call(receipts, body=qr)["id"] == from_mail["id"], "Scanning a mail-first receipt made a duplicate")
    ignored = run_sync()
    require((ignored["imported"], ignored["matched"], ignored["review"]) == (2, 2, 1),
            "Repeat sync changed journal counts")
    compose("exec", "-T", "db", "psql", "-XAt", "--set=ON_ERROR_STOP=1",
            "--username=financial_manager", "--dbname=financial_manager", "--command",
            f"UPDATE receipts.mailboxes SET uid_validity=16 WHERE space_id='{first[0]}'", capture=True)
    run_sync()
    require(len(call(receipts)["drafts"]) == len(drafts), "UIDVALIDITY reset created duplicate receipts")
    require(call(root + "operations")["operations"] == before_ledger, "Mail import changed the financial journal")
    print("PASS: mail replay, UIDVALIDITY reset, unknown formats, and fiscal deduplication in both mail/QR directions.")


def verify_bank_statements(port, context, first, second, qr_account):
    root = f"/api/v1/spaces/{first[0]}/"
    endpoint = root + "bank-statements"
    opened = "2026-12-01"

    def call(path, expect=200, body=None, member=first):
        status, payload = request(port, path, context, "POST" if body is not None else "GET", body, member[1])
        require(status == expect, f"Bank {path}: expected {expect}, got {status}")
        return json.loads(payload) if payload else None

    def upload(account, document, expect=201, member=first):
        path = endpoint + "?accountId=" + account
        headers = {"Authorization": f"Bearer {member[1]}", "Content-Type": "application/pdf"}
        with contextlib.closing(http.client.HTTPSConnection(HOST, port, context=context, timeout=30)) as connection:
            connection.request("POST", path, body=document, headers=headers)
            response = connection.getresponse()
            payload = response.read()
            require(response.status == expect, f"PDF upload expected {expect}, got {response.status}")
            return json.loads(payload) if payload else None

    other = str(uuid.uuid4())
    call(root + "accounts", 201, {"id": other, "name": "Second bank", "kind": "bank", "openedOn": opened, "openingKopecks": 0})
    prior = call(root + "operations?accountId=" + qr_account)["operations"][0]["id"]
    lines = [("10:00", -1234, "Оплата в магазине"), ("12:00", -1000, "Внутренний перевод на счёт"),
             ("13:00", -50, "Оплата в магазине"), ("13:00", -50, "Оплата в магазине")]
    document = statement_pdf(lines)
    upload(qr_account, document, 404, second)
    upload(qr_account, statement_pdf(lines, debits_override=5), 422)
    source = upload(qr_account, document)["id"]
    require(upload(qr_account, document, 200)["id"] == source, "Same PDF got a second statement")
    call(endpoint + "/" + source, 404, member=second)
    details = call(endpoint + "/" + source)
    require(details["debitsKopecks"] == 2334 and len(details["rows"]) == 4, "Preview totals or rows differ")
    bought, transfer, first_small, second_small = details["rows"]
    require([match["id"] for match in bought["matches"]] == [prior], "Missing match to existing receipt expense")
    journal_path = root + "operations?accountId=" + qr_account
    original = call(journal_path)
    accounts_before = call(root + "accounts")
    require(len(original["operations"]) == 1, "Preview changed journal")
    post = {"rowId": bought["id"], "action": "post"}
    confirm = endpoint + "/" + source + "/confirm"
    call(confirm, 409, {"rows": [post]})
    call(confirm, 409, {"rows": [{"rowId": transfer["id"], "action": "post"}]})
    batch = {"rows": [{"rowId": bought["id"], "action": "link", "operationId": prior},
                      {"rowId": first_small["id"], "action": "post"},
                      {"rowId": second_small["id"], "action": "post"}]}
    call(confirm, 404, batch, member=second)
    partial = {"rows": [batch["rows"][1], {"rowId": transfer["id"], "action": "post"}]}
    conflict = call(confirm, 409, partial)
    require(conflict["rowId"] == transfer["id"] and conflict["code"] == "transfer_requires_both_accounts",
            "Expected the second decision in the batch to fail")
    require(call(journal_path) == original and call(root + "accounts") == accounts_before and
            all(row["decision"] is None and row["operationId"] is None for row in call(endpoint + "/" + source)["rows"]),
            "A failed statement batch left a partial debit or resolved row")
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(call, confirm, body=batch) for _ in range(2)]
        applied, replayed = [job.result() for job in jobs]
    require(applied == replayed, "Concurrent statement confirmation returned different linked operations")
    opposite = upload(other, statement_pdf([("12:01", 1000, "Внутренний перевод с другого счёта")]))["id"]
    opposite_row = call(endpoint + "/" + opposite)["rows"][0]
    matches = call(endpoint + "/" + source)["rows"][1]["transferMatches"]
    require(len(matches) == 1 and matches[0]["id"] == opposite_row["id"], "Opposite transfer row not offered")
    pairing = {"rows": [{"rowId": transfer["id"], "action": "transfer", "counterRowId": opposite_row["id"]}]}
    call(confirm, body=pairing)
    call(confirm, body=pairing)
    visible = call(root + "operations?accountId=" + qr_account)["operations"]
    require(len(visible) == 4 and len([entry for entry in visible if entry["kind"] == "transfer"]) == 1,
            "Matching or transfer added duplicate operations")
    linked = call(endpoint + "/" + opposite)["rows"][0]
    require(linked["operationId"] == transfer["id"], "Both sides must share a ledger transaction")
    repeated = upload(qr_account, statement_pdf(lines, extra="new PDF with overlapping dates"))["id"]
    require(all(row["overlap"] for row in call(endpoint + "/" + repeated)["rows"]), "Overlap was silently classified")
    repeated_row = call(endpoint + "/" + repeated)["rows"][0]
    call(endpoint + "/" + repeated + "/confirm", 409, {"rows": [{"rowId": repeated_row["id"], "action": "post"}]})
    print("PASS: real PDF parsing, statement totals, access isolation, preserved identical rows, QR matching and one paired transfer.")
    print("PASS: failed PDF confirmation batch rolled back, and concurrent replay returned the same operations.")


def run_smoke(temporary):
    project = f"fm-p1-smoke-{uuid.uuid4().hex[:8]}"
    environment = dict(os.environ, POSTGRES_PASSWORD=secrets.token_urlsafe(24),
                       HTTPS_BIND=HOST, HTTPS_HOST=HOST, HTTPS_PORT="0",
                       RECEIPT_PROVIDER_TOKEN="", RECEIPT_PROVIDER_FIXTURE="true",
                       MAIL_RECEIPTS_OWNER_LOGIN="member-a", MAIL_RECEIPTS_FIXTURE="true")

    def compose(*args, capture=False, check=True, timeout=90):
        return subprocess.run(
            ["docker", "compose", "--project-name", project, "--file", str(ROOT / "compose.yaml"), *args],
            cwd=ROOT, env=environment, text=True, capture_output=capture, check=check, timeout=timeout)

    try:
        compose("config", "--quiet")
        compose("up", "--build", "--wait", "--wait-timeout", "90", timeout=600)
        mapping = compose("port", "caddy", "443", capture=True).stdout.strip()
        host, port = mapping.rsplit(":", 1)
        require(host == HOST, f"Unexpected HTTPS bind: {mapping}")
        port = int(port)
        for service in ("db", "api"):
            container = compose("ps", "--quiet", service, capture=True).stdout.strip()
            bindings = subprocess.check_output(
                ["docker", "inspect", "--format", "{{json .HostConfig.PortBindings}}", container],
                text=True, timeout=15)
            require(not json.loads(bindings), f"{service} must not publish host ports")

        root = temporary / "root.crt"
        deadline = time.monotonic() + 15
        while True:
            copy = compose("cp", "caddy:/data/caddy/pki/authorities/local/root.crt", str(root),
                           capture=True, check=False)
            if copy.returncode == 0:
                break
            require(time.monotonic() < deadline, f"Caddy did not issue the local CA: {copy.stderr}")
            time.sleep(0.5)
        trusted = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        trusted.load_verify_locations(cafile=str(root))
        wait_for_status(port, "/health/live", trusted, 200)
        wait_for_status(port, "/health/ready", trusted, 200)

        untrusted = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        try:
            request(port, "/health/live", untrusted)
        except ssl.SSLCertVerificationError:
            pass
        else:
            raise RuntimeError("HTTPS accepted the server without its local CA")

        status, body = request(port, "/api/v1/demo/overview", trusted)
        require(status == 200, f"Demo overview returned HTTP {status}")
        demo = json.loads(body)
        require(demo["currency"] == "RUB" and demo["balanceKopecks"] == 100100, "Unexpected demo balance")
        require([(row["id"], row["amountKopecks"]) for row in demo["operations"]]
                == [(2, -24900), (1, 125000)], "Expected the seeded PostgreSQL operations")
        status, body = request(port, "/openapi/v1.json", trusted)
        require(status == 200 and "/api/v1/demo/overview" in json.loads(body)["paths"],
                "The versioned demo endpoint is missing from OpenAPI")

        compose("exec", "-T", "api", "dotnet", "FinancialManager.Api.dll", "--apply-identity-schema")
        compose("exec", "-T", "api", "dotnet", "FinancialManager.Api.dll", "--apply-ledger-schema")
        verify_ledger_upgrade(compose)
        first, second = verify_identity(compose, port, trusted)
        verify_ledger_after_restart = verify_ledger(compose, port, trusted, first, second)
        verify_reconciliation_after_restart = verify_reconciliation(port, trusted, first, second)
        verify_budgets(port, trusted, first, second)
        verify_income(compose, port, trusted, first)
        verify_family(compose, port, trusted, first, second)
        scan, scan_account = verify_receipt_qr(compose, port, trusted, first, second)
        verify_receipt_items(port, trusted, first, second)
        verify_mail_receipts(compose, port, trusted, first, second, scan)
        verify_bank_statements(port, trusted, first, second, scan_account)
        verify_personal_overview(compose, port, trusted)
        compose("stop", "db")
        wait_for_status(port, "/health/ready", trusted, 503)
        wait_for_status(port, "/health/live", trusted, 200)
        compose("start", "db")
        wait_for_status(port, "/health/ready", trusted, 200)
        status, body = request(port, "/api/v1/demo/overview", trusted)
        require(status == 200 and json.loads(body) == demo, "Demo data did not survive the database restart")
        verify_ledger_after_restart()
        verify_reconciliation_after_restart()
        status, body = request(port, f"/api/v1/spaces/{first[0]}/receipts", trusted, token=first[1])
        receipt = next(d for d in json.loads(body)["drafts"] if d["id"] == scan)
        require(status == 200 and receipt["state"] == "posted" and receipt["accountId"] == scan_account,
                "Posted draft and linkage must survive PostgreSQL restart")
        cleared = compose("exec", "-T", "db", "psql", "-XAt", "--username=financial_manager", "--dbname=financial_manager",
                          "--command", f"SELECT qr IS NULL FROM receipts.drafts WHERE id = '{scan}'", capture=True).stdout.strip()
        require(cleared == "t", "Successful processing must erase raw QR from the server queue")
        print("PASS: verified HTTPS, database-backed readiness, OpenAPI, demo data, DB outage and recovery.")
        verify_mobile_rate_limit(compose, port, trusted, first)
    except Exception:
        compose("ps", "--all", check=False)
        compose("logs", "--tail", "30", check=False)
        raise
    finally:
        compose("down", "--volumes", "--remove-orphans", "--rmi", "local")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run_smoke(pathlib.Path(directory))
