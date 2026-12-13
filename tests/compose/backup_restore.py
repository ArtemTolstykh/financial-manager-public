"""Rehearse encrypted PostgreSQL backup and recovery in two isolated Compose projects."""

import argparse
from contextlib import ExitStack
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import secrets
import shutil
import ssl
import subprocess
import tempfile
import time
import uuid

from smoke import HOST, ROOT, request, require, verify_bank_statements, verify_family, verify_identity
from smoke import verify_ledger, verify_receipt_qr, verify_reconciliation, wait_for_status


DB_USER = "financial_manager"
SOURCE_DB = "financial_manager"
RESTORE_DB = "financial_manager_restored"
QR = "t=20261201T1300&s=12.34&fn=9999999999999999&i=42&fp=2&n=1"


class Stand:
    def __init__(self, work, suffix, label, database, image):
        self.work = work
        self.database = database
        overlay = work / f"{label}.json"
        overlay.write_text(json.dumps({"services": {"api": {"image": image,
                            "environment": {"Database__Name": database}}}}), encoding="utf-8")
        self.command = ["docker", "compose", "--project-name", f"fm-backup-{suffix}-{label}",
                        "--env-file", str(work / "empty.env"), "--file", str(ROOT / "compose.yaml"),
                        "--file", str(overlay)]
        self.env = dict(os.environ, POSTGRES_PASSWORD=secrets.token_urlsafe(24), HTTPS_BIND=HOST, HTTPS_HOST=HOST,
                        HTTPS_PORT="0", RECEIPT_PROVIDER_TOKEN="", RECEIPT_PROVIDER_FIXTURE="true",
                        MAIL_RECEIPTS_OWNER_LOGIN="", MAIL_RECEIPTS_IMAP_LOGIN="", MAIL_RECEIPTS_IMAP_PASSWORD="",
                        MAIL_RECEIPTS_FIXTURE="false")

    def compose(self, *args, capture=False, timeout=90, binary=False, data=None):
        return subprocess.run(self.command + list(args), cwd=ROOT, env=self.env, check=True, timeout=timeout,
                              capture_output=capture, text=not binary, input=data)

    def start_database(self):
        self.compose("up", "--no-build", "--pull", "never", "--wait", "--wait-timeout", "90", "db", timeout=120)
        self.compose("exec", "-T", "db", "createdb", "--username", DB_USER, self.database)

    def start_https(self):
        self.compose("up", "--no-build", "--pull", "never", "--wait", "--wait-timeout", "90", timeout=120)
        host, port = self.compose("port", "caddy", "443", capture=True).stdout.strip().rsplit(":", 1)
        require(host == HOST, "Expected the test HTTPS endpoint on loopback")
        self.port = int(port)
        deadline = time.monotonic() + 15
        while True:
            try:
                root = self.compose("exec", "-T", "caddy", "cat", "/data/caddy/pki/authorities/local/root.crt",
                                    capture=True).stdout
                self.context = ssl.create_default_context(cadata=root)
                break
            except subprocess.CalledProcessError:
                require(time.monotonic() < deadline, "Caddy did not issue the local CA")
                time.sleep(0.5)
        wait_for_status(self.port, "/health/ready", self.context, 200)

    def api(self, path, auth=None, body=None, expected=200):
        status, payload = request(self.port, "/api/v1" + path, self.context,
                                  "POST" if body is not None else "GET", body, auth[1] if auth else None)
        require(status == expected, f"HTTPS {path}: expected {expected}, got {status}")
        return json.loads(payload) if payload else None

    def pg(self, utility, *args, **options):
        return self.compose("exec", "-T", "db", utility, "--username", DB_USER, "--dbname", self.database, *args, **options)

    def close(self):
        self.compose("down", "--volumes", "--remove-orphans", timeout=60)


def make_keys(work, keygen):
    recovery = work / "recovery"
    recovery.mkdir(mode=0o700)
    identity = recovery / "identity.txt"
    wrong = recovery / "wrong-identity.txt"
    for path in (identity, wrong):
        subprocess.run([keygen, "-o", str(path)], capture_output=True, check=True, timeout=15)
    recipient = subprocess.check_output([keygen, "-y", str(identity)], text=True, timeout=15).strip()
    return identity, wrong, recipient


def make_backup(source, age, recipient, path):
    dump = source.pg("pg_dump", "--format=custom", capture=True, binary=True).stdout
    require(dump.startswith(b"PGDMP"), "Expected a PostgreSQL custom-format archive")
    subprocess.run([age, "--encrypt", "--recipient", recipient, "--output", str(path)],
                   input=dump, check=True, timeout=30)
    require(path.read_bytes().startswith(b"age-encryption.org/v1\n"), "Expected an encrypted age archive")
    return len(dump)


def decrypt(age, identity, encrypted):
    return subprocess.run([age, "--decrypt", "--identity", str(identity)], input=encrypted,
                          capture_output=True, timeout=45)


def verify_encryption(age, wrong, correct, encrypted):
    rejected = decrypt(age, wrong, encrypted)
    require(rejected.returncode != 0 and not rejected.stdout, "The wrong recovery key decrypted the archive")
    damaged = bytearray(encrypted)
    damaged[-1] ^= 1
    require(decrypt(age, correct, damaged).returncode != 0, "A damaged encrypted archive passed authentication")
    print("PASS: wrong recovery key and damaged ciphertext were rejected.", flush=True)


def db_snapshot(stand):
    query = """
        SELECT json_build_object(
            'accounts', (SELECT count(*) FROM ledger.accounts),
            'operations', (SELECT count(*) FROM ledger.operations),
            'postings', (SELECT count(*) FROM ledger.postings),
            'unbalanced', (SELECT count(*) FROM (SELECT space_id, operation_id FROM ledger.postings
                GROUP BY space_id, operation_id HAVING count(*) <> 2 OR sum(amount_kopecks) <> 0) broken),
            'balance_mismatches', (SELECT count(*) FROM ledger.accounts a WHERE a.balance_kopecks <> COALESCE(
                (SELECT sum(p.amount_kopecks) FROM ledger.postings p WHERE p.space_id = a.space_id AND p.account_id = a.id), 0)),
            'receipt_drafts', (SELECT count(*) FROM receipts.drafts),
            'receipts_with_raw_qr', (SELECT count(*) FROM receipts.drafts WHERE qr IS NOT NULL),
            'statement_rows', (SELECT count(*) FROM bank_import.rows),
            'receipt_statement_links', (SELECT count(*) FROM receipts.payments p JOIN bank_import.rows b
                ON b.space_id = p.payment_space_id AND b.operation_id = p.operation_id WHERE b.decision->>'action' = 'link'),
            'revoked_memberships', (SELECT count(*) FROM identity.family_members WHERE revoked_at IS NOT NULL)
        );
    """
    return json.loads(stand.pg("psql", "-XAt", "-v", "ON_ERROR_STOP=1", "-c", query, capture=True).stdout)


def https_snapshot(stand, first, second):
    spaces = [stand.api("/spaces", user) for user in (first, second)]
    result = {"spaces": spaces}
    for user in (first, second):
        root = f"/spaces/{user[0]}"
        result[user[0]] = {path: stand.api(f"{root}/{path}", user) for path in
                           ("accounts", "operations?limit=100", "receipts", "bank-statements")}
    families = {s["name"]: s["id"] for s in spaces[0] if s["kind"] == "family"}
    shared = f"/spaces/{families['Mixed purchases']}"
    revoked = f"/spaces/{families['Shared bank']}"
    result["shared"] = {path: stand.api(f"{shared}/{path}", second) for path in ("accounts", "operations")}
    require(stand.api(f"{shared}/accounts", first) == result["shared"]["accounts"], "Active family member sees a different balance")
    result["revoked_family"] = stand.api(f"{revoked}/operations", first)
    stand.api(f"{revoked}/operations", second, expected=404)
    for path in ("accounts", "operations", "receipts", "bank-statements"):
        stand.api(f"/spaces/{first[0]}/{path}", second, expected=404)
    stand.api(f"/spaces/{second[0]}/accounts", first, expected=404)
    stand.api(f"/spaces/{first[0]}/accounts", expected=401)
    return result


def run_drill(work, age, keygen, image):
    suffix = uuid.uuid4().hex[:8]
    (work / "empty.env").write_text("", encoding="utf-8")
    with ExitStack() as cleanup:
        source = Stand(work, suffix, "source", SOURCE_DB, image)
        cleanup.callback(source.close)
        source.start_https()
        first, second = verify_identity(source.compose, source.port, source.context)
        verify_ledger(source.compose, source.port, source.context, first, second)
        verify_reconciliation(source.port, source.context, first, second)
        verify_family(source.compose, source.port, source.context, first, second)
        receipt, account = verify_receipt_qr(source.compose, source.port, source.context, first, second)
        verify_bank_statements(source.port, source.context, first, second, account)
        before_db = db_snapshot(source)
        before_api = https_snapshot(source, first, second)
        require(before_db["receipt_statement_links"] > 0 and before_db["revoked_memberships"] > 0 and
                before_db["receipts_with_raw_qr"] == 0, "The backup fixture is incomplete or still processing raw QR")

        identity, wrong_key, recipient = make_keys(work, keygen)
        archive = work / "ledger.dump.age"
        snapshot_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
        backup_started = time.perf_counter()
        archive_bytes = make_backup(source, age, recipient, archive)
        backup_seconds = time.perf_counter() - backup_started

        personal = f"/spaces/{first[0]}"
        marker = {"id": str(uuid.uuid4()), "kind": "income", "bookedOn": "2026-12-11",
                  "toAccountId": account, "amountKopecks": 17}
        source.api(f"{personal}/operations", first, marker, expected=201)
        require(db_snapshot(source)["operations"] == before_db["operations"] + 1, "After-backup marker was not committed")
        encrypted = archive.read_bytes()
        verify_encryption(age, wrong_key, identity, encrypted)
        source.compose("stop", timeout=60)

        restore_started = time.perf_counter()
        restored = Stand(work, suffix, "target", RESTORE_DB, image)
        cleanup.callback(restored.close)
        restored.start_database()
        decrypted = decrypt(age, identity, encrypted)
        decrypted.check_returncode()
        require(decrypted.stdout.startswith(b"PGDMP"), "Wrong PostgreSQL archive after decryption")
        restore_db_started = time.perf_counter()
        restored.pg("pg_restore", "--single-transaction", "--exit-on-error", "--no-owner", "--no-acl",
                    binary=True, data=decrypted.stdout)
        pg_restore_seconds = time.perf_counter() - restore_db_started
        restored.start_https()
        require(db_snapshot(restored) == before_db and before_db["unbalanced"] == before_db["balance_mismatches"] == 0,
                "Restored ledger, links or membership counts differ from the backup")
        require(https_snapshot(restored, first, second) == before_api,
                "Restored HTTPS state differs from the original account, family, receipt or statement data")
        require(restored.api(f"{personal}/receipts", first, {"qr": QR})["id"] == receipt,
                "Restored receipt deduplication changed the original identifier")
        require(restored.api(f"{personal}/operations?limit=100", first) == before_api[first[0]]["operations?limit=100"],
                "A duplicate receipt or the after-backup marker affected the restored journal")
        verified_recovery_seconds = time.perf_counter() - restore_started
        print("PASS: encrypted backup restored to a separate PostgreSQL; HTTPS balances, receipt and family access match.", flush=True)
        return {"snapshot_started_at_utc": snapshot_at, "backup_seconds": round(backup_seconds, 2),
                "pg_restore_seconds": round(pg_restore_seconds, 2),
                "verified_recovery_seconds": round(verified_recovery_seconds, 2),
                "pg_dump_bytes": archive_bytes, "encrypted_bytes": len(encrypted), "restored": before_db,
                "wrong_key_rejected": True, "tampered_archive_rejected": True, "after_backup_write_excluded": True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--age", default="age", help="Path to age with age-keygen in the same directory")
    parser.add_argument("--api-image", default="fm-p6-backup-api:local", help="Prebuilt Release image from src/Api")
    parser.add_argument("--report", type=Path, help="Write aggregate verification results as JSON")
    args = parser.parse_args()
    age = shutil.which(args.age)
    if not age:
        parser.error("age is required for the local encrypted restore drill")
    age = str(Path(age).resolve())
    keygen = str(Path(age).with_name("age-keygen" + Path(age).suffix))
    if not Path(keygen).is_file():
        parser.error("age-keygen must be installed alongside age")
    with tempfile.TemporaryDirectory(prefix="fm-backup-") as temp:
        report = run_drill(Path(temp), age, keygen, args.api_image)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
