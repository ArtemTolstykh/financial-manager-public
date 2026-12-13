import SwiftUI

struct FinanceSettings: View {
    @Binding var appearance: FinanceAppearance
    let address: String
    let session: MobileSession?
    let homePreferences: Binding<HomePreferences>?
    var hasPending = false
    @State private var confirmLogout = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let reload: () -> Void

    var body: some View {
        let colors = FinanceColors(scheme)
        NavigationStack {
            Form {
                if let homePreferences {
                    NavigationLink {
                        HomePreferencesView(preferences: homePreferences, done: { dismiss() })
                    } label: {
                        Label("Личная главная", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("open-home-preferences")
                    .listRowBackground(colors.surface)
                }
                Section("Тема") {
                    ForEach(FinanceAppearance.allCases, id: \.self) { option in
                        Button {
                            appearance = option
                        } label: {
                            HStack {
                                Text(option.title).foregroundStyle(colors.text)
                                Spacer()
                                if option == appearance {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(colors.accent)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(option == appearance ? .isSelected : [])
                        .accessibilityIdentifier("theme-\(option.rawValue)")
                    }
                    .listRowBackground(colors.surface)
                }

                Section("Тестовый сервер") {
                    Text(address).foregroundStyle(colors.secondary)
                    Button("Обновить сводку", action: reload)
                }
                .listRowBackground(colors.surface)

                if let session {
                    Section {
                        Button("Выйти", role: .destructive) {
                            if hasPending { confirmLogout = true }
                            else { Task { await session.signOut() } }
                        }
                        .accessibilityIdentifier("logout-session")
                        .disabled(session.busy)
                        .confirmationDialog("Есть операции, которые ещё не синхронизированы.", isPresented: $confirmLogout) {
                            Button("Выйти", role: .destructive) { Task { await session.signOut() } }
                            Button("Остаться", role: .cancel) {}
                        } message: {
                            Text("Они останутся на этом устройстве и будут доступны после входа в это пространство.")
                        }
                        if let message = session.message {
                            Text(message).foregroundStyle(colors.error)
                        }
                    }
                    .listRowBackground(colors.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(colors.background)
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                        .foregroundStyle(colors.accent)
                        .accessibilityIdentifier("close-settings")
                }
            }
        }
        .tint(colors.accent)
    }
}

struct AddSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let space: FinanceSpace
    var initialAction: AddAction?
    var ledger: OfflineLedger?
    var session: MobileSession?
    var receipts: ReceiptQueue?

    var body: some View {
        let colors = FinanceColors(scheme)
        NavigationStack {
            Group {
                if let initialAction {
                    actionScreen(initialAction, colors: colors)
                } else {
                    List {
                        Section(space.rawValue) {
                            ForEach(AddAction.allCases) { action in
                                NavigationLink {
                                    actionScreen(action, colors: colors)
                                        .navigationTitle(action.title)
                                } label: {
                                    Label(action.title, systemImage: action.icon)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(colors.text)
                                        .frame(minHeight: FinanceLayout.minimumTap)
                                }
                                .accessibilityIdentifier("add-\(action.id)")
                            }
                            .listRowBackground(colors.surface)
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(colors.background)
            .navigationTitle(initialAction?.title ?? "Добавить")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                        .foregroundStyle(colors.accent)
                        .accessibilityIdentifier("close-add")
                }
            }
        }
        .tint(colors.accent)
    }

    @ViewBuilder
    private func actionScreen(_ action: AddAction, colors: FinanceColors) -> some View {
        if action == .receipt, let session, let selected = session.ledgerScope, let receipts {
            ReceiptInbox(queue: receipts, session: session, scope: selected, ledger: ledger, scanOnOpen: true)
        } else if action != .receipt, space == .personal, let ledger, let selected = ledger.scope {
            if action == .income, let session {
                IncomeForm(ledger: ledger, session: session, scope: selected) { dismiss() }
            } else {
                LedgerOperationForm(action: action, ledger: ledger, scope: selected, session: session) { dismiss() }
            }
        } else {
            ScrollView {
                FinanceCard {
                    FinanceMessage(title: space.rawValue, icon: action.icon, detail: action.detail)
                }
                .padding(FinanceLayout.pageInset)
            }
            .background(colors.background)
        }
    }
}
