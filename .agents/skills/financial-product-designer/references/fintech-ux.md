# Financial UX and safety

Financial trust outranks visual simplicity. Consult actual models/API and existing tests before assigning labels. Do not alter ledger, rounding, authorization or accounting rules under a design task.

| Concept | Required presentation |
|---|---|
| Confirmed balance | Actual posted account amount, labeled account/scope and freshness |
| Available funds | Explicit definition (e.g. after allocation); not interchangeable with cash balance |
| Pending local command | “Локально / ожидает синхронизации”; may show separate preliminary effect, never silently post twice |
| Budget/goal | Allocation of existing money, not new money |
| Transfer | From/to, same-capital movement where appropriate; not new income/consumption |
| Forecast | Clearly estimated, period and assumptions, never actual money |
| Receipt | Saved QR is not full receipt; full composition is not confirmed expense unless actually posted |
| Family purchase | Personal payment + permitted shared allocation; no leak of private items |
| Import | Parsed vs reviewed vs posted; possible duplicate not confirmed |

- Confirm amount, account, space and effect for irreversible/high-impact actions. Use one final confirmation where safe; disable repeat submission and retain recovery/status. Never show “банк перевёл” when app only records a transfer.
- Use real structured figures; don't fabricate balances, discount savings, analytics or success. Preserve correction/reversal/audit affordances.
- Offline: show saved local state and freshness; failed/partial sync must not appear as confirmed; keep unsynced draft until durable acknowledgment. If full receipt unavailable, offer photo/fallback before discarding paper.
- Mixed receipts: visible allocation per item and total consistency; only authorized shared view. No sensitive identifiers in notifications, screenshots, logs or hidden-amount accessibility values.
- No mandatory budget limit before starting; real expenses allowed despite deficit. Explain overspending without moralizing; recommendations require consent. AI optional and not a prerequisite for posting.
- Russian copy, locale-aware amount/date formatting; use sign, label and icon where needed instead of color alone. Design for long names, zero, negative and large sums.
- Original documents are temporary: communicate import state and removal implications; do not promise permanent source archive. Real data must not be used in public fixtures or evaluation screenshots.
