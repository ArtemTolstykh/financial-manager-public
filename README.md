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
