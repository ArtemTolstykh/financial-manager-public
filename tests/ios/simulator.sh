#!/usr/bin/env bash
set -euo pipefail

test_selection=()
case "${1:-}" in
  "") ;;
  --home-and-statistics|--mvp-ui)
    test_selection=(
      -only-testing:FinancialManagerUITests/OverviewTests/testPersonalHomePreferencesSurviveRestartAndAccountSwitch
      -only-testing:FinancialManagerUITests/OverviewTests/testPersonalStatisticsUsesOwnLedger
    )
    if [ "$1" = --mvp-ui ]; then
      test_selection+=(-only-testing:FinancialManagerUITests/OverviewTests/testFirstExpenseCreatesAccountAndRetriesOfflineWithoutDuplicate)
      test_selection+=(-only-testing:FinancialManagerUITests/OverviewTests/testOfflineBalanceUpdatesAndExpenseCanBeReversed)
    fi
    ;;
  *) printf 'Unknown Simulator test selection\n' >&2; exit 2 ;;
esac

repo=$(cd "$(dirname "$0")/../.." && pwd)
report="$repo/build/ios-simulator"
mkdir -p "$report"
work=$(mktemp -d)
pg_bin="$(brew --prefix postgresql@16)/bin"
device=
api_pid=
caddy_pid=

cleanup() {
  if [ -n "$device" ]; then
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
  fi
  if [ -n "$caddy_pid" ]; then kill "$caddy_pid" 2>/dev/null || true; fi
  if [ -n "$api_pid" ]; then kill "$api_pid" 2>/dev/null || true; fi
  "$pg_bin/pg_ctl" -D "$work/db" -m fast stop >/dev/null 2>&1 || true
  if [ -d "$report/Overview.xcresult" ]; then
    xcrun xcresulttool export attachments --path "$report/Overview.xcresult" \
      --output-path "$report/attachments" || true
  fi
}
trap cleanup EXIT

cd "$repo"
dotnet publish src/Api -c Release -o "$work/api"
python3 -m venv "$work/bank-pdf"
"$work/bank-pdf/bin/python" -m pip install --no-deps pypdf==7.3.1
xcodebuild -version
(
  cd src/iOS
  xcodegen generate
)

password=$(openssl rand -hex 24)
(umask 077; printf '%s\n' "$password" > "$work/db-password")
"$pg_bin/initdb" -D "$work/db" -U financial_manager --no-locale --encoding=UTF8 \
  --auth=scram-sha-256 --pwfile="$work/db-password" > "$report/initdb.log"
"$pg_bin/pg_ctl" -D "$work/db" -l "$report/postgres.log" \
  -o "-h 127.0.0.1 -p 55432" -w start
PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres \
  --file deploy/postgres/01-demo.sql --file src/Api/identity.sql \
  --file src/Api/ledger.sql --file src/Api/ledger-reconciliation.sql --file src/Api/budgets.sql \
  --file src/Api/family.sql --file src/Api/receipts.sql --file src/Api/receipt-items.sql --file src/Api/mail-receipts.sql --file src/Api/bank-statements.sql

ASPNETCORE_ENVIRONMENT=Development ASPNETCORE_URLS=http://127.0.0.1:8080 \
  ReceiptProvider__UseFixture=true \
  MailReceipts__OwnerLogin=simulator-overview MailReceipts__UseFixture=true \
  BankStatements__Python="$work/bank-pdf/bin/python" \
  Database__Host=127.0.0.1 Database__Port=55432 Database__Name=postgres \
  Database__Username=financial_manager Database__Password="$password" \
  dotnet "$work/api/FinancialManager.Api.dll" > "$report/api.log" 2>&1 &
api_pid=$!
XDG_DATA_HOME="$work/caddy-data" XDG_CONFIG_HOME="$work/caddy-config" \
  HTTPS_LISTEN_PORT=9443 HTTPS_INTERFACE=127.0.0.1 API_UPSTREAM=127.0.0.1:8080 \
  caddy run --config deploy/caddy/Caddyfile --adapter caddyfile > "$report/caddy.log" 2>&1 &
caddy_pid=$!

ca="$work/caddy-data/caddy/pki/authorities/local/root.crt"
for attempt in {1..30}; do
  if [ -s "$ca" ] && curl --noproxy '*' --cacert "$ca" --silent --fail --max-time 3 \
    https://127.0.0.1:9443/health/ready >/dev/null; then break; fi
  sleep 1
done
curl --noproxy '*' --cacert "$ca" --silent --show-error --fail --max-time 5 \
  https://127.0.0.1:9443/api/v1/demo/overview | tee "$report/https-overview.json"

issue_invitation() {
  ASPNETCORE_ENVIRONMENT=Development Database__Host=127.0.0.1 Database__Port=55432 \
    Database__Name=postgres Database__Username=financial_manager Database__Password="$password" \
    dotnet "$work/api/FinancialManager.Api.dll" --issue-invitation "$1"
}

overview_code=$(issue_invitation simulator-overview)
overview_password=$(openssl rand -hex 16)
mobile_code=$(issue_invitation simulator-session)
mobile_password=$(openssl rand -hex 16)
budgets_code=$(issue_invitation simulator-budgets)
budgets_password=$(openssl rand -hex 16)
income_code=$(issue_invitation simulator-income)
income_password=$(openssl rand -hex 16)
receipt_code=$(issue_invitation simulator-receipt)
receipt_password=$(openssl rand -hex 16)
mixed_code=$(issue_invitation simulator-mixed)
mixed_password=$(openssl rand -hex 16)
bank_code=$(issue_invitation simulator-bank)
bank_password=$(openssl rand -hex 16)
personal_code=$(issue_invitation simulator-personal)
personal_password=$(openssl rand -hex 16)
preferences_code=$(issue_invitation simulator-preferences)
preferences_password=$(openssl rand -hex 16)
empty_code=$(issue_invitation simulator-first-account)
empty_password=$(openssl rand -hex 16)
first_expense_code=$(issue_invitation simulator-first-expense)
first_expense_password=$(openssl rand -hex 16)
offline_balance_code=$(issue_invitation simulator-offline-balance)
offline_balance_password=$(openssl rand -hex 16)

FM_OVERVIEW_CODE="$overview_code" FM_OVERVIEW_PASSWORD="$overview_password" FM_TEST_CA="$ca" \
  FM_INCOME_CODE="$income_code" FM_INCOME_PASSWORD="$income_password" \
  FM_RECEIPT_CODE="$receipt_code" FM_RECEIPT_PASSWORD="$receipt_password" \
  FM_MIXED_CODE="$mixed_code" FM_MIXED_PASSWORD="$mixed_password" \
  FM_BANK_CODE="$bank_code" FM_BANK_PASSWORD="$bank_password" \
  FM_PERSONAL_CODE="$personal_code" FM_PERSONAL_PASSWORD="$personal_password" \
  FM_PREFERENCES_CODE="$preferences_code" FM_PREFERENCES_PASSWORD="$preferences_password" \
  FM_EMPTY_CODE="$empty_code" FM_EMPTY_PASSWORD="$empty_password" \
  FM_FIRST_EXPENSE_CODE="$first_expense_code" FM_FIRST_EXPENSE_PASSWORD="$first_expense_password" \
  FM_OFFLINE_BALANCE_CODE="$offline_balance_code" FM_OFFLINE_BALANCE_PASSWORD="$offline_balance_password" \
  FM_BUDGETS_CODE="$budgets_code" FM_BUDGETS_PASSWORD="$budgets_password" python3 - <<'PY'
import json
import os
import ssl
import urllib.request
from datetime import datetime, timedelta, timezone

origin = "https://127.0.0.1:9443"
context = ssl.create_default_context(cafile=os.environ["FM_TEST_CA"])
body = json.dumps({"code": os.environ["FM_OVERVIEW_CODE"], "password": os.environ["FM_OVERVIEW_PASSWORD"]})
request = urllib.request.Request(origin + "/api/v1/mobile/invitations/accept",
                                 data=body.encode(), headers={"Content-Type": "application/json"})
with urllib.request.urlopen(request, context=context, timeout=8) as reply:
    if reply.status != 201:
        raise SystemExit("Failed to provision overview test account")
body = json.dumps({"login": "simulator-overview", "password": os.environ["FM_OVERVIEW_PASSWORD"]})
request = urllib.request.Request(origin + "/api/v1/mobile/sessions",
                                 data=body.encode(), headers={"Content-Type": "application/json"})
with urllib.request.urlopen(request, context=context, timeout=8) as reply:
    if reply.status != 200:
        raise SystemExit("Failed to authenticate the overview fixture")
    headers = {"Authorization": f"Bearer {json.load(reply)['accessToken']}"}
request = urllib.request.Request(origin + "/api/v1/spaces", headers=headers)
with urllib.request.urlopen(request, context=context, timeout=8) as reply:
    space = next(item for item in json.load(reply) if item["kind"] == "personal")
body = json.dumps({"id": "6824a94b-9a9e-4d4d-b71c-242593551d0b", "name": "Simulator ledger", "kind": "cash",
                   "openedOn": "2026-12-01", "openingKopecks": 0})
request = urllib.request.Request(origin + f"/api/v1/spaces/{space['id']}/accounts", data=body.encode(),
                                 headers={**headers, "Content-Type": "application/json"})
with urllib.request.urlopen(request, context=context, timeout=8) as reply:
    if reply.status != 201:
        raise SystemExit("Failed to provision the offline ledger account")

def api(path, body=None, token=None):
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    if body is not None:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(origin + "/api/v1/" + path,
                                     data=json.dumps(body).encode() if body is not None else None, headers=headers)
    with urllib.request.urlopen(request, context=context, timeout=8) as reply:
        return json.load(reply)

budget_session = api("mobile/invitations/accept", {
    "code": os.environ["FM_BUDGETS_CODE"], "password": os.environ["FM_BUDGETS_PASSWORD"]
})["accessToken"]
budget_space = api("spaces", token=budget_session)[0]["id"]
prefix = f"spaces/{budget_space}/"
api(prefix + "accounts", {"id": "6824a94b-9a9e-4d4d-b71c-242593551d0c", "name": "Simulator budget account",
                         "kind": "cash", "openedOn": "2026-12-01", "openingKopecks": 200000}, budget_session)
reserve = api(prefix + "budgets", {"id": "6824a94b-9a9e-4d4d-b71c-242593551d0d", "name": "Резерв"}, budget_session)
api(prefix + "budgets/allocations", {"id": "6824a94b-9a9e-4d4d-b71c-242593551d0e",
                                    "toBudgetId": reserve["id"], "amountKopecks": 100000}, budget_session)
api(prefix + "categories", {"id": "6824a94b-9a9e-4d4d-b71c-242593551d0f", "name": "Транспорт"}, budget_session)

import uuid

def activate(code, password):
    return api("mobile/invitations/accept", {"code": os.environ[code], "password": os.environ[password]})["accessToken"]

personal = activate("FM_PERSONAL_CODE", "FM_PERSONAL_PASSWORD")
preferences = activate("FM_PREFERENCES_CODE", "FM_PREFERENCES_PASSWORD")
activate("FM_EMPTY_CODE", "FM_EMPTY_PASSWORD")
activate("FM_FIRST_EXPENSE_CODE", "FM_FIRST_EXPENSE_PASSWORD")
day = datetime.now(timezone(timedelta(hours=3))).date().isoformat()
offline = activate("FM_OFFLINE_BALANCE_CODE", "FM_OFFLINE_BALANCE_PASSWORD")
offline_space = api("spaces", token=offline)[0]["id"]
api(f"spaces/{offline_space}/accounts", {"id": str(uuid.uuid4()), "name": "Offline balance account", "kind": "bank",
    "openedOn": day, "openingKopecks": 1900000}, offline)
for token in [personal, preferences]:
    personal_space = api("spaces", token=token)[0]["id"]
    bank_id, cash_id = str(uuid.uuid4()), str(uuid.uuid4())
    for account, name, opening in [(bank_id, "Personal bank", 50000), (cash_id, "Personal cash", 0)]:
        api(f"spaces/{personal_space}/accounts", {"id": account, "name": name, "kind": "bank",
            "openedOn": day, "openingKopecks": opening}, token)
    category = api(f"spaces/{personal_space}/categories", {"id": str(uuid.uuid4()), "name": "Transport"}, token)
    for operation in [
        {"id": "f6000001-65d4-4680-affa-7ce27a6078db", "kind": "income", "amountKopecks": 125000, "toAccountId": bank_id},
        {"id": "f6000002-65d4-4680-affa-7ce27a6078db", "kind": "expense", "amountKopecks": 24900, "fromAccountId": bank_id,
         "categoryId": category["id"]},
        {"id": "f6000003-65d4-4680-affa-7ce27a6078db", "kind": "transfer", "amountKopecks": 2500,
         "fromAccountId": bank_id, "toAccountId": cash_id},
    ]:
        api(f"spaces/{personal_space}/operations", {**operation, "bookedOn": day}, token)
    reserve = api(f"spaces/{personal_space}/budgets", {"id": str(uuid.uuid4()), "name": "Personal reserve"}, token)
    api(f"spaces/{personal_space}/budgets/allocations", {"id": str(uuid.uuid4()), "toBudgetId": reserve["id"],
        "amountKopecks": 20000}, token)

income_token = api("mobile/invitations/accept", {
    "code": os.environ["FM_INCOME_CODE"], "password": os.environ["FM_INCOME_PASSWORD"]
})["accessToken"]
prefix = "spaces/" + api("spaces", token=income_token)[0]["id"] + "/"
api(prefix + "accounts", {"id": "9824a94b-9a9e-4d4d-b71c-242593551d0b", "name": "Income account",
                         "kind": "bank", "openedOn": "2026-12-01", "openingKopecks": 0}, income_token)
rules = []
for name in ["Savings", "Daily"]:
    budget = api(prefix + "budgets", {"id": str(uuid.uuid4()), "name": name}, income_token)
    rules.append({"budgetId": budget["id"], "basisPoints": 5000})
template = api(prefix + "income/versions", {"id": str(uuid.uuid4()), "itemId": str(uuid.uuid4()), "version": 1,
               "kind": "template", "name": "Half", "rules": rules}, income_token)
api(prefix + "income/versions", {"id": str(uuid.uuid4()), "itemId": str(uuid.uuid4()), "version": 1,
    "kind": "source", "name": "Salary", "defaultTemplateId": template["itemId"]}, income_token)

overview_session = api("mobile/sessions", {"login": "simulator-overview",
                       "password": os.environ["FM_OVERVIEW_PASSWORD"]})["accessToken"]
family = str(uuid.uuid4())
api("families", {"id": family, "name": "Simulator family", "mode": "bank"}, overview_session)
api(f"spaces/{family}/operations", {"id": str(uuid.uuid4()), "kind": "income", "bookedOn": "2026-12-01",
    "amountKopecks": 115000, "toAccountId": family}, overview_session)
owner = api(f"families/{family}/members", token=overview_session)[0]["id"]
api(f"families/{family}/purchases", {
    "id": str(uuid.uuid4()), "accountId": family, "payerId": owner, "paidFromFamily": True,
    "bookedOn": "2026-12-01", "totalKopecks": 100000, "lines": [
        {"name": "Milk", "quantity": 1, "totalKopecks": 70000, "parts": [{"quantity": 1}]},
        {"name": "Energy drink", "quantity": 1, "totalKopecks": 30000, "parts": [{"quantity": 1, "memberId": owner}]}
    ]
}, overview_session)
receipt_session = api("mobile/invitations/accept", {
    "code": os.environ["FM_RECEIPT_CODE"], "password": os.environ["FM_RECEIPT_PASSWORD"]
})["accessToken"]
receipt_space = api("spaces", token=receipt_session)[0]["id"]
api(f"spaces/{receipt_space}/accounts", {"id": "ef8c20b1-65d4-4680-affa-7ce27a6078db", "name": "Receipt test",
    "kind": "cash", "openedOn": "2026-12-01", "openingKopecks": 0}, receipt_session)
receipt_family = "ef8c20b1-65d4-4680-affa-7ce27a6078dc"
mixed_session = api("mobile/invitations/accept", {
    "code": os.environ["FM_MIXED_CODE"], "password": os.environ["FM_MIXED_PASSWORD"]
})["accessToken"]
api("families", {"id": receipt_family, "name": "Receipt family fixture", "mode": "bank"}, mixed_session)
api(f"spaces/{receipt_family}/operations", {"id": "ab10c20b-65d4-4680-affa-7ce27a6078dd", "kind": "expense",
    "bookedOn": "2026-12-01", "amountKopecks": 100000, "fromAccountId": receipt_family}, mixed_session)

import sys
sys.path.insert(0, "tests/compose")
from bank_fixture import statement_pdf

bank_session = api("mobile/invitations/accept", {
    "code": os.environ["FM_BANK_CODE"], "password": os.environ["FM_BANK_PASSWORD"]
})["accessToken"]
bank_space = api("spaces", token=bank_session)[0]["id"]
bank_account = "d3c98740-a22d-4c54-8867-a9bdbb213e03"
api(f"spaces/{bank_space}/accounts", {"id": bank_account, "name": "Simulator bank statement",
    "kind": "bank", "openedOn": "2026-12-01", "openingKopecks": 0}, bank_session)
pdf = statement_pdf([("10:00", -7500, "Оплата в магазине")])
request = urllib.request.Request(origin + f"/api/v1/spaces/{bank_space}/bank-statements?accountId={bank_account}",
    data=pdf, headers={"Authorization": f"Bearer {bank_session}", "Content-Type": "application/pdf"})
with urllib.request.urlopen(request, context=context, timeout=25) as reply:
    if reply.status != 201:
        raise SystemExit("Bank statement fixture was not staged")
PY

device=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
groups = json.load(sys.stdin)["devices"]
for runtime, devices in groups.items():
    if ".iOS-" not in runtime:
        continue
    for device in devices:
        if device["name"].startswith("iPhone") and device["state"] == "Shutdown":
            print(device["udid"])
            sys.exit(0)
sys.exit("No available shut-down iPhone simulator")
')
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
openssl x509 -in "$ca" -outform DER -out "$work/root.cer"
xcrun simctl keychain "$device" add-root-cert "$work/root.cer"

TEST_RUNNER_FM_OVERVIEW_PASSWORD="$overview_password" TEST_RUNNER_FM_MOBILE_CODE="$mobile_code" \
  TEST_RUNNER_FM_INCOME_PASSWORD="$income_password" \
  TEST_RUNNER_FM_RECEIPT_PASSWORD="$receipt_password" \
  TEST_RUNNER_FM_MIXED_PASSWORD="$mixed_password" \
  TEST_RUNNER_FM_BANK_PASSWORD="$bank_password" \
  TEST_RUNNER_FM_PERSONAL_PASSWORD="$personal_password" TEST_RUNNER_FM_EMPTY_PASSWORD="$empty_password" \
  TEST_RUNNER_FM_PREFERENCES_PASSWORD="$preferences_password" \
  TEST_RUNNER_FM_FIRST_EXPENSE_PASSWORD="$first_expense_password" \
  TEST_RUNNER_FM_OFFLINE_BALANCE_PASSWORD="$offline_balance_password" \
  TEST_RUNNER_FM_MOBILE_PASSWORD="$mobile_password" TEST_RUNNER_FM_BUDGETS_PASSWORD="$budgets_password" \
  xcodebuild -project src/iOS/FinancialManager.xcodeproj -scheme FinancialManager \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
  -derivedDataPath "$work/derived" -resultBundlePath "$report/Overview.xcresult" \
  ${test_selection[@]+"${test_selection[@]}"} CODE_SIGN_IDENTITY=- test | tee "$report/xcodebuild.log"

if [ "${1:-}" = --home-and-statistics ]; then
  exit 0
fi

offline_balance=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT a.balance_kopecks, count(o.id) FILTER (WHERE o.kind = 'expense'),
           count(o.id) FILTER (WHERE o.kind = 'reversal' AND reversed.kind = 'expense'),
           bool_and(o.amount_kopecks = 100000) FILTER (WHERE o.kind IN ('expense', 'reversal'))
    FROM ledger.accounts a JOIN identity.spaces s ON s.id = a.space_id
    JOIN identity.users u ON u.id = s.owner_id
    JOIN ledger.operations o ON o.space_id = a.space_id AND a.id IN (o.debit_account_id, o.credit_account_id)
    LEFT JOIN ledger.operations reversed ON reversed.space_id = o.space_id AND reversed.id = o.reverses_id
    WHERE u.login = 'simulator-offline-balance'
    GROUP BY a.balance_kopecks")
test "$offline_balance" = '1900000|1|1|t'
printf 'PASS: cached balance, offline expense and reversal synced once and restored the original balance.\n'

first_expense=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT a.space_id, a.balance_kopecks, count(o.id),
           count(o.id) FILTER (WHERE o.kind = 'expense' AND o.amount_kopecks = 1234
                               AND o.budget_id IS NULL AND o.category_id IS NULL)
    FROM ledger.accounts a JOIN identity.spaces s ON s.id = a.space_id
    JOIN identity.users u ON u.id = s.owner_id
    LEFT JOIN ledger.operations o ON o.space_id = a.space_id
        AND a.id IN (o.debit_account_id, o.credit_account_id)
    WHERE u.login = 'simulator-first-expense' AND a.name = 'First expense account'
    GROUP BY a.space_id, a.balance_kopecks")
test "${first_expense#*|}" = '-1234|1|1'
expense_space="${first_expense%%|*}"
grep -Eiq "Request finished .* POST .*/spaces/$expense_space/operations - 201 " "$report/api.log"
grep -Eiq "Request finished .* POST .*/spaces/$expense_space/operations - 200 " "$report/api.log"
printf 'PASS: first offline expense retried after lost acknowledgment and persisted once without a budget or category.\n'
FM_TEST_CA="$ca" FM_FIRST_EXPENSE_PASSWORD="$first_expense_password" FM_OVERVIEW_PASSWORD="$overview_password" \
  python3 tests/ios/verify_expense_chain.py

expense_links=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT count(*) FROM ledger.operations o
    JOIN receipts.payments p ON p.payment_space_id = o.space_id AND p.operation_id = o.id
    JOIN bank_import.rows r ON r.space_id = o.space_id AND r.operation_id = o.id
    WHERE o.space_id = '$expense_space'::uuid AND o.kind = 'expense' AND r.decision->>'action' = 'link'")
test "$expense_links" = '1'
printf 'PASS: PostgreSQL links the receipt and statement row to the same original operation.\n'

if [ "${1:-}" = --mvp-ui ]; then
  exit 0
fi

counts=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT count(o.id), count(o.id) FILTER (WHERE o.kind = 'income' AND o.amount_kopecks = 1234), a.balance_kopecks
    FROM ledger.accounts AS a
    LEFT JOIN ledger.operations AS o ON o.space_id = a.space_id AND a.id IN (o.debit_account_id, o.credit_account_id)
    WHERE a.id = '6824a94b-9a9e-4d4d-b71c-242593551d0b'
    GROUP BY a.balance_kopecks")
test "$counts" = '1|1|1234'
grep -Eq 'Request finished .* POST .*/operations - 201 ' "$report/api.log"
grep -Eq 'Request finished .* POST .*/operations - 200 ' "$report/api.log"
printf 'PASS: lost acknowledgment was retried and PostgreSQL contains one operation with balance 1234.\n' \
  | tee "$report/offline-ledger.txt"

PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT a.balance_kopecks, b.balance, reserve.balance, o.amount_kopecks, c.name
    FROM ledger.accounts AS a
    JOIN budgets.balances AS b ON b.space_id = a.space_id AND b.name = 'Travel'
    JOIN budgets.balances AS reserve ON reserve.space_id = a.space_id AND reserve.name = 'Резерв'
    JOIN ledger.operations AS o ON o.space_id = a.space_id AND o.credit_account_id = a.id AND o.budget_id = b.id
    JOIN budgets.categories AS c ON c.space_id = o.space_id AND c.id = o.category_id
    WHERE a.id = '6824a94b-9a9e-4d4d-b71c-242593551d0c'" > "$report/budget-ledger.txt"
test "$(cat "$report/budget-ledger.txt")" = '50000|0|50000|150000|Транспорт'
printf 'PASS: budget creation, allocation, classified expense and confirmed coverage persisted.\n' | tee -a "$report/budget-ledger.txt"

income_result=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT a.balance_kopecks, count(DISTINCT o.id), count(m.id),
           sum(m.amount_kopecks) FILTER (WHERE b.name = 'Savings'),
           sum(m.amount_kopecks) FILTER (WHERE b.name = 'Daily')
    FROM ledger.accounts a
    JOIN ledger.operations o ON o.space_id = a.space_id AND o.debit_account_id = a.id
    LEFT JOIN budgets.allocations m ON m.space_id = o.space_id AND m.operation_id = o.id
    LEFT JOIN budgets.budgets b ON b.space_id = m.space_id AND b.id = m.to_budget_id
    WHERE a.id = '9824a94b-9a9e-4d4d-b71c-242593551d0b'
    GROUP BY a.balance_kopecks")
test "$income_result" = '10001|1|2|5001|5000'
printf 'PASS: offline income distribution posted once with shares 5001 and 5000.\n'

receipt_result=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT count(DISTINCT o.id), max(p.family_kopecks), max(d.remaining_kopecks)
    FROM ledger.operations o LEFT JOIN budgets.shared_purchases p ON p.space_id = o.space_id AND p.id = o.id
    LEFT JOIN budgets.purchase_obligations d ON d.space_id = p.space_id AND d.purchase_id = p.id
    WHERE o.space_id = 'ef8c20b1-65d4-4680-affa-7ce27a6078dc'")
test "$receipt_result" = '1|70000|30000'
printf 'PASS: imported receipt reused the original family debit and separated 70000 family and 30000 personal kopecks.\n'

bank_result=$(PGPASSWORD="$password" "$pg_bin/psql" --no-psqlrc --set ON_ERROR_STOP=1 --tuples-only --no-align \
  --host 127.0.0.1 --port 55432 --username financial_manager --dbname postgres --command "
    SELECT a.balance_kopecks, count(o.id) FROM ledger.accounts a
    LEFT JOIN ledger.operations o ON o.space_id = a.space_id AND o.credit_account_id = a.id
    WHERE a.id = 'd3c98740-a22d-4c54-8867-a9bdbb213e03' GROUP BY a.balance_kopecks")
test "$bank_result" = '-7500|1'
printf 'PASS: Simulator confirmed one expense from staged bank PDF.\n'
