# Visual verification and implementation review

Use synthetic accounts/receipts; avoid real backend credentials. Read current README and test scripts. Baseline commands from README (verify prerequisites before use):
- python tests/compose/smoke.py
- bash tests/ios/simulator.sh --mvp-ui
- bash tests/ios/simulator.sh (full suite)
Simulator requires macOS/Xcode, .NET 10, Python, XcodeGen, Caddy, PostgreSQL 16 as described by project. Existing workflow .github/workflows/simulator.yml runs on macos-15 using fixtures. Do not dispatch CI or push tags just to validate the skill; obtain permission where it consumes remote resources. Linux/Windows cannot natively run Xcode Simulator. Web browser/Playwright only for an actual web client, not a substitute for SwiftUI.

## Test matrix

| Axis | Cases |
|---|---|
| Device | Small supported iPhone, representative modern iPhone, large iPhone |
| Theme | Light, dark, system switch |
| Text/accessibility | Default, large accessibility text, VoiceOver, Reduce Motion, contrast |
| Data | Empty/new user, typical, long merchant names, big/negative/zero amounts, many rows |
| Network/state | Online, offline, slow API, local/pending/server/conflict, retry, denied camera |
| Scope | Personal, shared, no access, switch user and hide amounts |
| Flow | Home, add, QR, review, expense, income, transfer, family, import, preferences |

For each authorized implementation capture before/after same fixture, screen size, theme, locale, font scale, commit, timestamp; review at actual device size. Capture XCUIScreenshot/XCTAttachment where available, use accessibility audit where supported; preserve test IDs. Test screenshots cannot establish VoiceOver or camera behavior by themselves. Check real iPhone for camera permission, scanner responsiveness, keyboard/haptics and one-handed reach.

Use a short representative set per PR; full matrix before release. Verify no overlaps, clipping, disabled primary action, scroll traps, contrast, fake graph or hidden private amount. Record actual test commands, exit status, environment, artifact paths, failures, not-run checks and blockers. Never substitute source or generated image for rendered screenshot. If simulator unavailable, do source review, label unverified and provide exact reproduction checklist. Do not create mock app or claim pass without user authorization.

Sources: https://developer.apple.com/documentation/swiftui/previews-in-xcode ; https://developer.apple.com/documentation/XCUIAutomation/XCUIScreenshot ; https://developer.apple.com/documentation/accessibility/performing-accessibility-audits-for-your-app ; https://developer.apple.com/documentation/accessibility/testing-system-accessibility-features-in-your-app .
