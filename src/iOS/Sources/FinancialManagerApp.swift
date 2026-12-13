import SwiftUI

@main
struct FinancialManagerApp: App {
    @AppStorage("financeAppearance") private var appearance = FinanceAppearance.system
    @AppStorage("developmentServer") private var address = "https://127.0.0.1:9443"
    @State private var session = MobileSession()
    @State private var ledger = OfflineLedger()

    var body: some Scene {
        WindowGroup {
            Group {
                if let server = session.server {
                    FinanceShell(appearance: $appearance, address: server.absoluteString, session: session, ledger: ledger)
                        .id(session.ledgerScope)
                } else {
                    SignInView(address: $address, session: session)
                }
            }
            .preferredColorScheme(appearance.colorScheme)
            .onChange(of: session.ledgerScope, initial: true) { _, selected in ledger.activate(selected) }
            .task { await session.restore(address: address) }
        }
    }
}
