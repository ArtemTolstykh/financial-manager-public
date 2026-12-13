# P6-03 local backup and restore drill

Run the drill with Docker Compose, Python 3, and [age](https://github.com/FiloSottile/age) with `age-keygen` alongside it. Build the Release API image from the repository root. Supply `--age` if the executable is outside `PATH`.

```sh
docker build -t fm-p6-backup-api:local src/Api
python tests/compose/backup_restore.py --report build/backup-restore.json
```

The drill creates two uniquely named Compose projects on loopback with separate PostgreSQL and Caddy volumes. It seeds the source through HTTPS with synthetic accounts, ledger entries, a correction, family permissions and revocations, a QR receipt, and a bank statement. `pg_dump` makes a consistent custom-format archive of the database. The test generates a throwaway recovery identity separately and gives the backup command only the public recipient. The cleartext dump stays in memory during the drill. The encrypted file, temporary keys, containers, and volumes are cleaned up after the test. [PostgreSQL backup documentation](https://www.postgresql.org/docs/16/app-pgdump.html)

After the snapshot, the test records one more operation and stops the source. It rejects a wrong key and a deliberately damaged ciphertext. It authenticates and decrypts the saved archive, applies it with `pg_restore --single-transaction` to an empty database in a new container, then starts the restored API and HTTPS endpoint. The recovery timer ends after API and database verification. Compose recreates the PostgreSQL login role, while application users, session records and family memberships come from the restored database. The drill uses a new local Caddy certificate. [PostgreSQL restore documentation](https://www.postgresql.org/docs/16/app-pgrestore.html)

The archive contains only the application database, including any pending receipt queue fields needed to resume processing. In this run the receipt worker finished processing before the snapshot, and the test verified that the restored receipt records held no raw QR text.

## Result on 13 December 2026

The local drill passed on Windows and Docker Desktop with PostgreSQL 16.14, age 1.3.1 and the Release API at `64dba2e`. The encrypted file was 112,815 bytes. Backup and encryption took **1.17 s**. `pg_restore` took **1.61 s**, and recovery from starting the empty Compose project through verified HTTPS took **19.13 s**. The images were already available locally. [Recorded measurements](backup-restore-2026-12-13.json)

The restored database contained 12 accounts, 55 operations with 110 balanced postings, 6 receipt drafts, and 9 statement rows. The account balances and journals matched their snapshots. The QR receipt and the matching statement row still linked to the same payment. A repeated QR returned the same receipt ID. Both accounts retained access to their own data. A current family member retained access to the shared balance and journal, and a revoked member still received HTTP 404. The operation committed after the snapshot remained outside the restored state.

The 19.13 s measurement describes recovery on this local fixture. The daily recovery-point objective and recovery time on the deployment host need a later drill with the selected storage, retention policy and hardware.
