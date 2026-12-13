# Changes

## P6-01 — first expense

The expense form opens first account setup when the server confirms the account list is empty. The created account is selected and saved on the device for offline expense entry. Account creation requires a connection. Budget and category selection remain optional.

All three UI tests passed on iPhone 16 Pro Simulator with iOS 18.5 on `macos-15`. The first expense survived an offline restart. After a lost acknowledgment the retry returned HTTP 200, and PostgreSQL held one 12.34 RUB expense with no budget or category. [Simulator run](https://github.com/ArtemTolstykh/financial-manager-public/actions/runs/49092231430)
