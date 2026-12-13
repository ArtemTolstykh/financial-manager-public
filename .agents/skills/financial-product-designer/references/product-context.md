# Product context

Source baseline: public repository main, commit 32e23cfc11129a63ddda2ba9ba0c6a65e2b342b6, inspected for this skill on 2026-12-13. Re-read current branch before work. Earlier PWA decisions are historical; current iOS app is native SwiftUI. README describes SwiftUI + .NET API + PostgreSQL; project.yml targets iOS 17.0, iPhone, Swift 5 setting. Do not assume a separate web UI exists in this checkout.

## Product constraints (owner-approved direction)

Personal and household finances; RUB; quick expenses/receipts, minimal manual categorization, income scenarios, virtual budgets, transfers and shared purchases. Financial data and offline queue must remain consistent. Users can begin without mandatory budgets; advanced modules optional. AI proposes, never changes financial plans on its own. Original import documents are temporary; preserve structured information and deduplication. No real financial examples in public Git.

iPhone-first, understated banking minimalism, emerald accent, light/dark/system, customizable main metric and widgets. Existing five navigation elements: Главная, Операции, Добавить (action), Бюджеты, Аналитика. Quick QR on home is a product requirement; inspect actual availability before claiming it exists. New navigation may be proposed with rationale, not silently imposed. Custom accent later, not MVP. Native interactions, fast perceived response; design for modest backend resources. Avoid blocking on network, OCR or AI.

## Starting points in source (snapshot, not a full audit)

| Area | Source paths under src/iOS/Sources |
|---|---|
| Shell and navigation | FinanceShell.swift, FinanceSheets.swift, FinancialManagerApp.swift |
| Tokens and components | DesignSystem.swift, FinancePreviews.swift |
| Home / account state | FinanceOverview.swift, PersonalOverview.swift, FirstAccountForm.swift, HomePreferences.swift, HomePreferencesView.swift |
| Journal and offline | PersonalJournalView.swift, OfflineLedger.swift, LedgerQueueView.swift |
| Income | IncomeForms.swift, IncomeDistribution.swift, IncomeDetails.swift |
| Budgets | BudgetsView.swift |
| Family | FamilyView.swift, FamilyForms.swift, FamilyPlanningForms.swift, SharedPurchasesView.swift |
| Receipts | ReceiptScanner.swift, ReceiptInbox.swift, ReceiptPaymentPicker.swift, ReceiptMailStatus.swift |
| Import | BankStatementsView.swift |
| Auth | MobileSession.swift, SignInView.swift |
| Analytics | PersonalStatisticsView.swift |

DesignSystem contains FinanceAppearance, FinanceLayout (20 pt page/block, 12 item, 16 card, 20 radius, 44 tap), FinanceColors, FinanceCard and FinanceMessage. FinanceShell uses a custom tab bar and sheets. ReceiptScanner uses DataScannerViewController; check supported/available, camera permission and fallback. OfflineLedger has local/server/conflict delivery states. Existing previews are home light/dark. OverviewTests.swift covers navigation, preferences, statistics, offline expense, QR, income, bank statements, family and budgets. Existing CI uses macos-15 and synthetic data; commands in README. These observations are not proof tests pass.

Use current code as factual implementation source, owner instructions as product requirements; record conflicts instead of silently adopting outdated behavior. Do not reconstruct absent private docs into public repo.
