# Changes

## iOS — offline balance and operation reversal

Home opens the last saved overview for the current personal space. Expense and reversal commands immediately adjust the displayed balance, and the next confirmed snapshot replaces those local adjustments. The journal keeps the original operation and its linked reversal. Operations are ordered by booking date and then by creation time, newest first. The HTTPS Compose suite verified the order across pages and the ledger after reversal. Four tests passed on an iPhone 17 Pro simulator with iOS 26.4.1 on `macos-26`. PostgreSQL confirmed one expense and one reversal with the opening balance restored. [Simulator run](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49147861144)

## P6-03 — local encrypted backup and recovery

Restored a synthetic PostgreSQL backup encrypted with age into a fresh Compose database. HTTPS verification passed in 19.13 s and confirmed account balances, balanced postings, receipt and bank statement linkage, and family access. A wrong key and damaged ciphertext were rejected. [Restore drill](tests/compose/BACKUP-RESTORE.md)

## P6-02 — iPhone acceptance package

Built and verified the unsigned Financial Manager 0.1.0 build 1 IPA for arm64 iPhoneOS. The device acceptance steps cover the camera, offline storage, restart and synchronization. [Build](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49119788963) · [Test steps](tests/ios/DEVICE-ACCEPTANCE.md)

## P6-02 — sustained load with PDF import

Measured the current API, PostgreSQL, and Caddy for ten minutes per profile at 1 vCPU with 1 or 2 GiB. Both profiles processed 31,200 HTTPS requests without errors or OOM. Recorded memory and latency, the startup spike and its short repeat, and the commands to reproduce the measurements. [Capacity results](tests/capacity/README.md)

## P6-02 — full Simulator regression

Added a full-suite option to the `macos-15` workflow. All 14 XCUITests passed on iPhone 16 Pro Simulator with iOS 18.5. PostgreSQL verified the offline retries, linked receipt and statement, budget coverage, income distribution, mixed family purchase, and a single debit posted from the staged PDF. The local Docker Compose HTTPS smoke suite also passed. [Simulator run](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49107974406)

## P6-02 — offline expense reconciliation

Added a regression test that links a synthetic QR receipt and a parsed PDF statement row to the expense synced by SwiftUI after an offline restart and a lost acknowledgement. The HTTPS and PostgreSQL checks cover one 12.34 RUB expense, balanced postings, zero reconciliation difference, and isolation from a second account.

The receipt, PDF, and reconciliation checks passed locally against Docker Compose over HTTPS with an HTTP retry of the original expense. [macos-15 Simulator run](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49105982370)

The Docker Compose HTTPS smoke suite also passed competing family plan edits, an expense submitted during revocation, denied reads and writes after revocation, rollback of a PDF confirmation batch, concurrent PDF confirmation retries, and mobile login throttling. These checks used synthetic accounts and a generated PDF.

## P6-02 — offline startup on iPhone

On a physical iPhone, a new synthetic receipt survived a restart in Airplane Mode in build 1. After Wi-Fi returned, the server received one 56.78 RUB receipt and its item details. An earlier launch showed the loading screen while the client tried to reach the server. The app now opens the cached, previously verified personal space before validating the session online. [Simulator run](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49128349432)

## P6-01 — first expense

The expense form opens first account setup when the server confirms the account list is empty. The created account is selected and saved on the device for offline expense entry. Account creation requires a connection. Budget and category selection remain optional.

All three UI tests passed on iPhone 16 Pro Simulator with iOS 18.5 on `macos-15`. The first expense survived an offline restart. After a lost acknowledgment the retry returned HTTP 200, and PostgreSQL held one 12.34 RUB expense with no budget or category. [Simulator run](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49092231430)
