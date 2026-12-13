"""Measure the current API, PostgreSQL and Caddy under one Linux cgroup quota."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import http.client
import json
import math
from pathlib import Path
import secrets
import ssl
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "compose"))
from bank_fixture import statement_pdf


HOST = "127.0.0.1"
SOCKET = "/tmp/benchmark-socket"
CGROUP = "/sys/fs/cgroup"
MIB = 1024**2
ROWS = 200
EXPENSE = 1234
API = "/api/v1"
LOAD = {"journal": (4, 10), "expense": (2, 5), "pdf_preview": (1, 2)}


def command(*args):
    return subprocess.check_output(args, text=True, timeout=30).strip()


def exchange(conn, method, path, status, headers=None, body=None):
    conn.request(method, path, body=body, headers=headers or {})
    response = conn.getresponse()
    payload = response.read()
    if response.status != status:
        raise RuntimeError(f"{method} {path.split('?')[0]} returned HTTP {response.status}, expected {status}")
    return payload


def setup(container, port, cert_path):
    deadline = time.monotonic() + 50
    while time.monotonic() < deadline:
        try:
            if not cert_path.exists():
                root = subprocess.run(["docker", "exec", container, "cat",
                                       "/tmp/caddy-data/caddy/pki/authorities/local/root.crt"],
                                      capture_output=True, check=True, timeout=10).stdout
                cert_path.write_bytes(root)
            context = ssl.create_default_context(cafile=str(cert_path))
            with closing(http.client.HTTPSConnection(HOST, port, context=context, timeout=2)) as conn:
                exchange(conn, "GET", "/health/ready", 200)
            break
        except (OSError, http.client.HTTPException, RuntimeError, subprocess.SubprocessError):
            if command("docker", "inspect", "--format", "{{.State.Running}}", container) != "true":
                raise RuntimeError("The benchmark container exited during startup") from None
            time.sleep(0.5)
    else:
        raise RuntimeError("The container did not become ready over HTTPS")

    code = command("docker", "exec", "-e", f"Database__Host={SOCKET}", "-e", "Database__Name=financial_manager",
                   "-e", "Database__Username=app", "-e", "ASPNETCORE_ENVIRONMENT=Development", container,
                   "runuser", "-u", "app", "--", "dotnet", "/app/FinancialManager.Api.dll",
                   "--issue-invitation", "benchmark-user")
    with closing(http.client.HTTPSConnection(HOST, port, context=context, timeout=10)) as conn:
        headers = {"Content-Type": "application/json"}
        session = json.loads(exchange(conn, "POST", f"{API}/mobile/invitations/accept", 201, headers,
                                     json.dumps({"code": code, "password": secrets.token_urlsafe(24)})))
        headers["Authorization"] = f"Bearer {session['accessToken']}"
        space = json.loads(exchange(conn, "GET", f"{API}/spaces", 200, headers))[0]["id"]
        root = f"{API}/spaces/{space}"
        accounts = [str(uuid.uuid4()), str(uuid.uuid4())]
        for account, name in zip(accounts, ("Benchmark ledger", "Benchmark imports")):
            data = {"id": account, "name": name, "kind": "bank", "openedOn": "2026-12-01", "openingKopecks": 0}
            exchange(conn, "POST", f"{root}/accounts", 201, headers, json.dumps(data))
    return context, root, headers, accounts


def worker(port, context, root, headers, accounts, kind, rate, seconds, start, document, serial_offset):
    account, imports = accounts
    with closing(http.client.HTTPSConnection(HOST, port, context=context, timeout=15)) as conn:
        samples = []
        for index in range(rate * seconds):
            scheduled = start + index / rate
            time.sleep(max(0, scheduled - time.perf_counter()))
            if kind == "journal":
                exchange(conn, "GET", f"{root}/operations?accountId={account}&limit=50", 200, headers)
            elif kind == "expense":
                data = {"id": str(uuid.uuid4()), "kind": "expense", "bookedOn": "2026-12-01",
                        "amountKopecks": EXPENSE, "fromAccountId": account}
                exchange(conn, "POST", f"{root}/operations", 201, headers, json.dumps(data))
            else:
                if index == 0:
                    headers = headers | {"Content-Type": "application/pdf"}
                serial = f"benchmark-{serial_offset + index:08d}".encode("ascii")
                exchange(conn, "POST", f"{root}/bank-statements?accountId={imports}", 201, headers,
                         document.replace(b"benchmark-00000000", serial, 1))
            samples.append((time.perf_counter() - scheduled) * 1000)
    return samples


def kv(container, path):
    return {key: int(value) for key, value in (line.split() for line in
            command("docker", "exec", container, "cat", f"{CGROUP}/{path}").splitlines())}


def measure_window(container, seconds, settings, document, serial_offset, sample):
    start = time.perf_counter() + 0.5
    memory = []
    with ThreadPoolExecutor(max_workers=sum(workers for workers, _ in LOAD.values())) as pool:
        jobs = {kind: [pool.submit(worker, *settings, kind, rate, seconds, start, document, serial_offset)
                       for _ in range(workers)] for kind, (workers, rate) in LOAD.items()}
        if sample:
            for second in range(0, seconds, 5):
                time.sleep(max(0, start + second - time.perf_counter()))
                for job in (item for group in jobs.values() for item in group if item.done()):
                    job.result()
                memory.append(int(command("docker", "exec", container, "cat", f"{CGROUP}/memory.current")))
                if second % 60 == 55:
                    print(f"{second + 5}/{seconds}s sampled. Last minute max {max(memory[-12:]) / MIB:.2f} MiB", flush=True)
        samples = {kind: [job.result() for job in group] for kind, group in jobs.items()}
    return samples, memory, round(time.perf_counter() - start, 3)


def percentiles(values):
    ordered = sorted(values)
    result = {f"p{p}_ms": round(ordered[math.ceil(len(ordered) * p / 100) - 1], 3) for p in (50, 95, 99)}
    return {"requests": len(ordered), **result, "max_ms": round(ordered[-1], 3)}


def db_stats(container, account):
    result = command("docker", "exec", container, "runuser", "-u", "postgres", "--", "psql", "-XAt",
                     "-h", SOCKET, "-d", "financial_manager", "-v", "ON_ERROR_STOP=1", "-c", f"""
        SELECT (SELECT count(*) FROM ledger.operations WHERE kind = 'expense'),
               (SELECT balance_kopecks FROM ledger.accounts WHERE id = '{account}'),
               (SELECT count(*) FROM bank_import.statements), (SELECT count(*) FROM bank_import.rows),
               pg_database_size(current_database());
    """)
    keys = ("expenses", "balance_kopecks", "statements", "statement_rows", "database_bytes")
    return dict(zip(keys, map(int, result.split("|")), strict=True))


def run_profile(profile, args, document):
    limit = profile * 1024**3
    container = command("docker", "run", "-d", "--pull", "never", "--name", f"fm-p6-capacity-{uuid.uuid4().hex[:8]}",
                        "--cpus", "1", "--memory", str(limit), "--memory-swap", str(limit),
                        "-p", "127.0.0.1::8443", args.image)
    try:
        port = int(command("docker", "port", container, "8443/tcp").rsplit(":", 1)[1])
        quota, period, mem_max, swap_max = map(int, command(
            "docker", "exec", container, "cat", f"{CGROUP}/cpu.max", f"{CGROUP}/memory.max", f"{CGROUP}/memory.swap.max").split())
        if quota != period or mem_max != limit or swap_max != 0:
            raise RuntimeError("The cgroup limits do not match the requested profile")
        with tempfile.TemporaryDirectory() as temp:
            settings = (port, *setup(container, port, Path(temp) / "root.crt"))
            account = settings[-1][0]
            before = db_stats(container, account)
            measure_window(container, args.warmup, settings, document, 0, False)
            cpu_before = kv(container, "cpu.stat")
            samples, memory, elapsed = measure_window(container, args.seconds, settings, document, 100000, True)
            cpu_after = kv(container, "cpu.stat")
            peak = int(command("docker", "exec", container, "cat", f"{CGROUP}/memory.peak"))
            events = kv(container, "memory.events")
            after = db_stats(container, account)
        seconds = args.warmup + args.seconds
        expenses = math.prod(LOAD["expense"]) * seconds
        statements = math.prod(LOAD["pdf_preview"]) * seconds
        expected = {"expenses": expenses, "balance_kopecks": -expenses * EXPENSE,
                    "statements": statements, "statement_rows": statements * ROWS}
        if any(after[key] != value for key, value in expected.items()):
            raise RuntimeError(f"Inconsistent database results: expected {expected}, got {after}")
        if events["oom"] or events["oom_kill"]:
            raise RuntimeError(f"Out-of-memory event: {events}")
        measured = {kind: percentiles([value for lane in lanes for value in lane]) for kind, lanes in samples.items()}
        windows = []
        for start in range(0, args.seconds, 60):
            end = min(start + 60, args.seconds)
            readings = memory[start // 5:(end + 4) // 5]
            p95 = {kind: percentiles([value for lane in lanes for value in lane[start * LOAD[kind][1]:end * LOAD[kind][1]]])["p95_ms"]
                   for kind, lanes in samples.items()}
            windows.append({"from_second": start, "to_second": end, "max_memory_mib": round(max(readings) / MIB, 2),
                            "p95_ms": p95})
        return {"memory_gib": profile, "cpu_quota_us": quota, "cpu_period_us": period, "memory_limit_bytes": mem_max,
                "swap_limit_bytes": swap_max, "elapsed_seconds": elapsed, "latency": measured,
                "memory_mib": {"median": round(statistics.median(memory) / MIB, 2),
                               "sampled_max": round(max(memory) / MIB, 2), "lifetime_peak": round(peak / MIB, 2)},
                "memory_events": events, "cpu_usage_seconds": round((cpu_after["usage_usec"] - cpu_before["usage_usec"]) / 1e6, 3),
                "cpu_throttled_periods": cpu_after["nr_throttled"] - cpu_before["nr_throttled"],
                "database_before": before, "database_after": after, "minute_windows": windows}
    except Exception:
        subprocess.run(["docker", "logs", "--tail", "25", container], check=False, timeout=15)
        raise
    finally:
        try:
            command("docker", "stop", "-t", "8", container)
        finally:
            command("docker", "rm", "-v", container)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", default="fm-p6-capacity:local")
    parser.add_argument("--profiles", type=int, nargs="+", choices=(1, 2), default=[1, 2])
    parser.add_argument("--warmup", type=int, default=10)
    parser.add_argument("--seconds", type=int, default=600)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if min(args.seconds, args.warmup) < 1 or args.seconds + args.warmup > 840:
        parser.error("The positive test windows must fit within the mobile access token lifetime (840 seconds usable)")
    rows = [(f"{index // 60 + 10:02d}:{index % 60:02d}", -100 - index, "Оплата в магазине") for index in range(ROWS)]
    document = statement_pdf(rows, extra="benchmark-00000000", rows_per_page=20)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    data = {"source_commit": command("git", "rev-parse", "HEAD"),
            "image": command("docker", "image", "inspect", "--format", "{{.Id}}", args.image),
            "engine": command("docker", "info", "--format", "{{.ServerVersion}} / {{.OperatingSystem}} / {{.Architecture}}"),
            "postgres_version": command("docker", "run", "--rm", "--entrypoint", "/usr/lib/postgresql/16/bin/postgres",
                                        args.image, "--version"),
            "warmup_seconds": args.warmup, "measurement_seconds": args.seconds,
            "requests_per_second": {kind: lanes * rate for kind, (lanes, rate) in LOAD.items()},
            "statement_rows": ROWS, "pdf_bytes": len(document), "runs": []}
    for profile in args.profiles:
        print(f"Starting 1 vCPU / {profile} GiB", flush=True)
        result = run_profile(profile, args, document)
        data["runs"].append(result)
        args.output.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
        print(json.dumps({key: result[key] for key in ("memory_gib", "memory_mib", "latency")}), flush=True)


if __name__ == "__main__":
    main()
