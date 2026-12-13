import SwiftUI

enum FinanceSpace: String, CaseIterable {
    case personal = "Личные"
    case family = "Семейные"
}

private enum FinanceSection: String {
    case home, operations, budgets, analytics

    var title: String {
        switch self {
        case .home: "Главная"
        case .operations: "Операции"
        case .budgets: "Бюджеты"
        case .analytics: "Аналитика"
        }
    }

    var icon: String {
        switch self {
        case .home: "house"
        case .operations: "list.bullet.rectangle"
        case .budgets: "wallet.bifold"
        case .analytics: "chart.bar.xaxis"
        }
    }
}

enum AddAction: String, CaseIterable, Identifiable {
    case receipt, expense, income, transfer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .receipt: "Сканировать чек"
        case .expense: "Расход"
        case .income: "Доход"
        case .transfer: "Перевод"
        }
    }

    var icon: String {
        switch self {
        case .receipt: "qrcode.viewfinder"
        case .expense: "arrow.up.right"
        case .income: "arrow.down.left"
        case .transfer: "arrow.left.arrow.right"
        }
    }

    var detail: String {
        switch self {
        case .receipt: "Сканирование появится при подключении чеков."
        default: "Форма появится вместе с ручным учётом."
        }
    }
}

@MainActor
struct FinanceShell: View {
    @Binding var appearance: FinanceAppearance
    let address: String
    let session: MobileSession?
    let ledger: OfflineLedger?
    @AppStorage private var savedHomePreferences: Data
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var section = FinanceSection.home
    @State private var space = FinanceSpace.personal
    @State private var sheet: Sheet?
    let previewOverview: PersonalOverview?
    @State private var receipts = ReceiptQueue()
    @State private var refresh = 0

    private struct OverviewLoad: Hashable {
        let scope: LedgerScope?
        let refresh: Int
    }

    private var overviewLoad: OverviewLoad {
        OverviewLoad(scope: section == .home && space == .personal && scenePhase == .active ? session?.ledgerScope : nil,
                     refresh: refresh)
    }

    private var homePreferences: Binding<HomePreferences> {
        Binding(get: { (try? JSONDecoder().decode(HomePreferences.self, from: savedHomePreferences)) ?? HomePreferences() },
                set: { if let data = try? JSONEncoder().encode($0) { savedHomePreferences = data } })
    }

    init(appearance: Binding<FinanceAppearance>, address: String = "https://127.0.0.1:9443",
         session: MobileSession? = nil, previewOverview: PersonalOverview? = nil, ledger: OfflineLedger? = nil) {
        _appearance = appearance
        self.address = address
        self.session = session
        self.ledger = ledger
        let scope = session?.ledgerScope
        _savedHomePreferences = AppStorage(wrappedValue: Data(), scope.map { HomePreferences.storageKey(for: $0) } ?? "previewHome")
        self.previewOverview = previewOverview
    }

    private enum Sheet: Identifiable {
        case settings, add, inbox, bankStatements, firstAccount, action(AddAction), operation(JournalOperation)

        var id: String {
            switch self {
            case .settings: "settings"
            case .add: "add"
            case .inbox: "inbox"
            case .bankStatements: "bank-statements"
            case .firstAccount: "first-account"
            case .action(let action): action.rawValue
            case .operation(let item): item.id.uuidString
            }
        }
    }

    var body: some View {
        let colors = FinanceColors(scheme)
        ScrollView {
            VStack(alignment: .leading, spacing: FinanceLayout.blockSpacing) {
                header(colors)
                Picker("Пространство", selection: $space) {
                    ForEach(FinanceSpace.allCases, id: \.self) { space in
                        Text(space.rawValue).tag(space)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .accessibilityIdentifier("finance-space")
                sectionContent
            }
            .padding(.horizontal, FinanceLayout.pageInset)
            .padding(.top, 14)
            .padding(.bottom, FinanceLayout.blockSpacing)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .id(section)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            FinanceTabBar(selection: $section) { sheet = .add }
        }
        .foregroundStyle(colors.text)
        .background(colors.background.ignoresSafeArea())
        .tint(colors.accent)
        .sheet(item: $sheet, onDismiss: { refresh += 1 }) { route in
            switch route {
            case .settings:
                FinanceSettings(appearance: $appearance, address: address, session: session,
                                homePreferences: session?.ledgerScope == nil ? nil : homePreferences,
                                hasPending: ledger?.operations.contains { $0.delivery != DeliveryStatus.server.rawValue } ?? false) {
                    sheet = nil
                }
                .preferredColorScheme(appearance.colorScheme)
            case .add:
                AddSheet(space: space, ledger: ledger, session: session, receipts: receipts)
                    .preferredColorScheme(appearance.colorScheme)
            case .action(let action):
                AddSheet(space: space, initialAction: action, ledger: ledger, session: session, receipts: receipts)
                    .preferredColorScheme(appearance.colorScheme)
            case .inbox:
                if let session, let selected = session.ledgerScope {
                    NavigationStack {
                        ReceiptInbox(queue: receipts, session: session, scope: selected, ledger: ledger, scanOnOpen: false)
                            .toolbar { Button("Закрыть") { sheet = nil } }
                    }
                }
            case .bankStatements:
                if let session, let selected = session.ledgerScope {
                    BankStatementsView(session: session, scope: selected) { sheet = nil }
                }
            case .operation(let item):
                if let ledger, let session, let selected = session.ledgerScope {
                    NavigationStack {
                        PersonalOperationDetails(operation: item, ledger: ledger, session: session, scope: selected)
                    }
                }
            case .firstAccount:
                if let session, let selected = session.ledgerScope {
                    FirstAccountForm(session: session, scope: selected, saved: { account in
                        ledger?.recordCreatedAccount(account, for: selected)
                        sheet = nil
                    }, cancel: { sheet = nil })
                }
            }
        }
        .task(id: overviewLoad) {
            if overviewLoad.scope != nil { ledger?.refreshOverview() }
        }
        .refreshable {
            if section == .home { ledger?.refreshOverview() }
            else if section == .operations { refresh += 1 }
        }
        .task(id: scenePhase == .active ? session?.ledgerScope : nil) {
            if scenePhase == .active, let session, let selected = session.ledgerScope {
                await receipts.run(selected, session: session)
            } else if session?.ledgerScope == nil {
                receipts.activate(nil)
            }
        }
        .task(id: scenePhase == .active ? session?.ledgerScope : nil) {
            if scenePhase == .active, let session, let selected = session.ledgerScope, let ledger {
                if ledger.scope != selected { ledger.activate(selected) }
                await ledger.run(for: selected, session: session)
            }
        }
    }

    private func header(_ colors: FinanceColors) -> some View {
        HStack {
            Text(section.title)
                .font(.largeTitle.weight(.bold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("section-heading")
            Spacer()
            Button {
                sheet = .settings
            } label: {
                Image(systemName: "gearshape")
                    .font(.body.weight(.semibold))
                    .frame(width: FinanceLayout.minimumTap, height: FinanceLayout.minimumTap)
                    .foregroundStyle(colors.text)
                    .background(colors.surface, in: Circle())
                    .overlay { Circle().strokeBorder(colors.border).allowsHitTesting(false) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Настройки")
            .accessibilityIdentifier("open-settings")
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        if space == .family {
            if let session, let selected = session.ledgerScope {
                FamilyView(session: session, personal: selected)
                    .id(selected)
            } else {
                FinanceCard {
                    FinanceMessage(title: "Семейное пространство", icon: "person.2",
                                   detail: "Войдите, чтобы создать семейный счёт или принять приглашение.")
                }
                .accessibilityIdentifier("family-empty")
            }
        } else {
            switch section {
            case .home:
                let scopedLedger = ledger?.scope == session?.ledgerScope ? ledger : nil
                FinanceOverview(overview: scopedLedger?.overview ?? previewOverview, syncDelayed: scopedLedger?.syncDelayed ?? false,
                                hasLocalChanges: scopedLedger?.hasUnreflectedOperations ?? false, preferences: homePreferences,
                                openReceipts: session?.ledgerScope == nil ? nil : { sheet = .inbox }, scan: { sheet = .action(.receipt) },
                                expense: { sheet = .action(.expense) }, createAccount: { sheet = .firstAccount },
                                showOperations: { section = .operations },
                                openOperation: scopedLedger == nil ? nil : { sheet = .operation($0) }, retry: { refresh += 1 })
            case .operations:
                if let session, let selected = session.ledgerScope {
                    Button(HomeWidget.receipts.title, systemImage: "list.bullet.rectangle") { sheet = .inbox }
                        .accessibilityIdentifier("receipt-inbox")
                    Button("Выписки банка", systemImage: "doc.text") { sheet = .bankStatements }
                        .accessibilityIdentifier("bank-statements")
                    if let ledger, ledger.scope == selected {
                        LedgerQueueView(ledger: ledger, session: session, scope: selected) { sheet = .operation($0) }
                        PersonalJournalView(session: session, scope: selected, ledger: ledger) { sheet = .operation($0) }
                            .id(JournalLoad(scope: selected, refresh: refresh, deliveries: ledger.budgetChanges))
                    }
                }
            case .budgets:
                if let ledger, let session, let selected = session.ledgerScope, ledger.scope == selected {
                    BudgetsView(ledger: ledger, session: session, scope: selected)
                        .id(selected)
                }
            case .analytics:
                if let session, let selected = session.ledgerScope {
                    PersonalStatisticsView(session: session, scope: selected, revision: ledger?.budgetChanges ?? 0)
                        .id(selected)
                }
            }
        }
    }

    private struct JournalLoad: Hashable {
        let scope: LedgerScope
        let refresh: Int
        let deliveries: Int
    }
}

private struct FinanceTabBar: View {
    @Binding var selection: FinanceSection
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let add: () -> Void

    var body: some View {
        let colors = FinanceColors(scheme)
        HStack(alignment: .center, spacing: 2) {
            tab(.home)
            tab(.operations)
            Button(action: add) {
                VStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.title2.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(colors.onHero)
                        .background(colors.hero, in: Circle())
                    if !typeSize.isAccessibilitySize {
                        Text("Добавить").font(.caption2.weight(.semibold))
                            .foregroundStyle(colors.accent)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Добавить")
            .accessibilityIdentifier("tab-add")
            tab(.budgets)
            tab(.analytics)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(alignment: .top) {
            colors.surface.ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle().fill(colors.border).frame(height: 1).allowsHitTesting(false)
        }
    }

    private func tab(_ item: FinanceSection) -> some View {
        let colors = FinanceColors(scheme)
        let selected = item == selection
        return Button {
            selection = item
        } label: {
            VStack(spacing: 5) {
                Image(systemName: item.icon)
                    .font(.system(size: 19, weight: selected ? .semibold : .regular))
                    .frame(width: 44, height: 29)
                    .background(selected ? colors.accentSurface : .clear, in: Capsule())
                if !typeSize.isAccessibilitySize {
                    Text(item.title)
                        .font(.caption2.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(selected ? colors.accent : colors.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(item.title)
        .accessibilityIdentifier("tab-\(item.rawValue)")
    }
}
