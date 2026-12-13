import SwiftUI

struct PersonalOperationDetails: View {
    let operation: JournalOperation
    let ledger: OfflineLedger
    let session: MobileSession
    let scope: LedgerScope
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    var body: some View {
        if operation.kind == "income", let plan = operation.incomePlan {
            IncomeDetails(command: LedgerCommand(id: operation.id, kind: operation.kind, bookedOn: operation.bookedOn,
                                                 amountKopecks: operation.amountKopecks, fromAccountId: nil,
                                                 toAccountId: operation.postings.first { $0.accountId != nil }?.accountId,
                                                 budgetId: nil, categoryId: nil, incomePlan: plan),
                          ledger: ledger, session: session, scope: scope)
        } else {
            Form {
                LabeledContent("Сумма", value: RubleAmount.label(Decimal(operation.accountAmount ?? operation.amountKopecks)))
                LabeledContent("Дата", value: operation.bookedOn)
                if let reason = operation.reason { LabeledContent("Причина", value: reason) }
                if ledger.isReversed(operation) {
                    Text("Операция отменена")
                } else if ledger.reversalPending(for: operation.id) {
                    Text("Отмена ожидает отправки")
                } else if operation.kind == "expense" || operation.kind == "income" {
                    Button("Отменить операцию", role: .destructive) { confirming = true }
                        .accessibilityIdentifier("operation-reverse")
                }
                if let message = ledger.message { Text(message).font(.footnote) }
            }
            .navigationTitle(operation.description)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
            .alert("Отменить операцию?", isPresented: $confirming) {
                Button("Подтвердить отмену", role: .destructive) {
                    if ledger.enqueueReversal(of: operation, reason: "Отмена из журнала", for: scope) { dismiss() }
                }
                Button("Оставить", role: .cancel) {}
            } message: {
                Text("Баланс изменится на \(RubleAmount.label(-operation.balanceChange)). Исходная операция останется в журнале.")
            }
        }
    }
}
