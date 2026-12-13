import SwiftUI

struct HomePreferencesView: View {
    @Binding var preferences: HomePreferences
    let done: () -> Void

    var body: some View {
        Form {
            Section("Главный показатель") {
                Picker("Показатель", selection: $preferences.metric) {
                    ForEach(HomeMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .accessibilityIdentifier("home-metric-picker")
                Toggle("Скрывать суммы", isOn: $preferences.hidesAmounts)
                    .accessibilityIdentifier("home-hide-amounts")
            }
            Section("Виджеты") {
                ForEach(Array(preferences.order.enumerated()), id: \.element) { index, widget in
                    HStack(spacing: 4) {
                        Text(widget.title)
                            .accessibilityHidden(true)
                        Spacer(minLength: 4)
                        Toggle(widget.title, isOn: Binding(get: { !preferences.hidden.contains(widget) },
                            set: { preferences.setVisible($0, for: widget) }))
                            .labelsHidden()
                            .fixedSize()
                            .accessibilityLabel(widget.title)
                            .accessibilityIdentifier("home-widget-\(widget.id)")
                        moveButton(widget, up: true, disabled: index == 0)
                        moveButton(widget, up: false, disabled: index == preferences.order.count - 1)
                    }
                }
            }
        }
        .navigationTitle("Личная главная")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Готово", action: done)
                    .accessibilityIdentifier("close-home-preferences")
            }
        }
    }

    private func moveButton(_ widget: HomeWidget, up: Bool, disabled: Bool) -> some View {
        Button {
            preferences.move(widget, by: up ? -1 : 1)
        } label: {
            Image(systemName: up ? "chevron.up" : "chevron.down")
                .frame(width: FinanceLayout.minimumTap, height: FinanceLayout.minimumTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .accessibilityLabel(up ? "Поднять: \(widget.title)" : "Опустить: \(widget.title)")
        .accessibilityIdentifier("home-\(up ? "up" : "down")-\(widget.id)")
    }
}
