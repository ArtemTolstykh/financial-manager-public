# Financial Manager

SwiftUI application, .NET API and PostgreSQL for personal and household finances.

Run the local HTTPS smoke tests from Windows, macOS or Linux with Docker Compose and Python 3.

```sh
python tests/compose/smoke.py
```

For local development, copy `.env.example` to `.env` and set a local database password. Run `docker compose up --build --wait`. The Compose test configures its own temporary credentials and uses synthetic data.

On macOS with Xcode, run the focused iPhone Simulator tests with .NET 10, Python 3, XcodeGen, Caddy and PostgreSQL 16 installed.

```sh
bash tests/ios/simulator.sh --mvp-ui
```

The GitHub workflow runs the first offline expense, home preferences and personal statistics tests on `macos-15` against an isolated HTTPS API with fixture receipts, an ephemeral database and local accounts.

After XCUITest posts the offline expense, the same run links a synthetic QR receipt and a parsed PDF statement row to its operation through HTTPS. It verifies reconciliation against the journal, checks the two links in PostgreSQL and checks that a second account cannot read the operation or its sources.

For the full suite, run `bash tests/ios/simulator.sh` locally or select **Run the full iPhone Simulator suite** when starting **Verify MVP SwiftUI flows** in GitHub Actions. A pushed tag starting with `simulator-full-` also selects the full suite. It runs all XCUITests and the additional ledger checks in PostgreSQL.
