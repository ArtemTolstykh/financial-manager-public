# P6-02 capacity test

This test runs the Release API image, PostgreSQL 16 from Ubuntu, and Caddy 2.10.2 in a single Linux container to apply one CPU and memory quota to all three. Each profile starts with a new database, applies the API's normal migrations, and creates a test account and a local HTTPS certificate. The client runs on the host and verifies the certificate. PostgreSQL uses a private Unix socket, and the published HTTPS port is bound to loopback. The profile includes the API's bank PDF parser processes. The API log threshold is Warning in both profiles.

The test requires Python 3.10 or later and a Linux Docker Engine using cgroup v2. Run the commands from the repository root.

```sh
docker build -t fm-p6-capacity-api:local src/Api
docker build -f tests/capacity/Dockerfile -t fm-p6-capacity:local .
python tests/capacity/measure.py --profiles 1 2 --warmup 10 --seconds 600 --output build/capacity.json
```

The seven HTTPS connections schedule 40 journal reads, 10 individual expense writes, and two PDF previews per second. The one PDF connection submits previews sequentially alongside the other connections. Each unique, generated PDF has 10 pages with 200 rows in total. Preview exercises PDF parsing, totals validation, and staging in PostgreSQL. The expense commands record separate ledger entries. The test checks the final expense count, account balance, and staged statement and row counts.

Latency runs from the scheduled start to the end of the response, including client queuing and TLS. Percentiles use the nearest rank. The combined cgroup is sampled every five seconds during the measurement. The cgroup lifetime peak also includes startup and warmup. CPU usage and PostgreSQL database size are recorded separately. The two profiles share the same image and host, with their own databases and certificates. Host caches can persist between runs.

## Results on December 13, 2026

The API was built from `612f34a`. The host was Windows with Docker Desktop 29.6.2 and an Intel Core i5-9400F. The shared container ran PostgreSQL 16.16 and Caddy 2.10.2. The measured `cpu.max` allowed one CPU on both profiles, and swap was disabled.

| Profile | Median RAM, MiB | Sampled max RAM, MiB | Lifetime peak RAM, MiB | Journal p95, ms | Expense p95, ms | PDF preview p95, ms |
|---|---:|---:|---:|---:|---:|---:|
| 1 vCPU / 1 GiB | 352.23 | 482.99 | 499.42 | 15.764 | 30.703 | 196.904 |
| 1 vCPU / 2 GiB | 354.13 | 485.70 | 502.55 | 9.888 | 19.203 | 296.041 |

Both profiles completed 24,000 journal reads, 6,000 expense writes, and 1,200 PDF previews in the 600-second measurement window without request errors or OOM events. Including warmup, each database held 6,100 expenses, a balance of −7,527,400 kopecks, and 244,000 staged rows across 1,220 statements. Database size grew from 9.09 MiB to 83.67 MiB on 1 GiB and 83.39 MiB on 2 GiB. CPU time during the window was 323.323 s and 335.136 s respectively.

The 2 GiB run had longer delays in its first minute. The expense and PDF p95 values for that minute were 2,184.580 ms and 3,424.582 ms. In its last minute they were 16.187 ms and 202.825 ms. The full-window table includes the initial delays. Both runs' sampled memory maxima increased through the measurement window, reaching about 483–486 MiB in the last minute. The 1 GiB profile handled this 10-minute workload. The planned MVP profile remains 2 GiB to allow headroom on the deployment host.

The 90-second startup check repeated the profiles in reverse order with the same warmup and workload. On 2 GiB, the first-minute expense and PDF p95 values were 30.353 ms and 343.059 ms. The two measurements show variability during startup. The cause of the initial spike remains undetermined.

Both data files include per-minute p95 and memory values. [10-minute measurement](results-2026-12-13.json) · [90-second startup check](startup-check-2026-12-13.json)
