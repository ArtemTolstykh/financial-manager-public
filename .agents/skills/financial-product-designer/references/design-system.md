# Design system

Start with actual DesignSystem.swift; do not create a parallel library. Baseline tokens observed: FinanceLayout.pageInset/blockSpacing=20, itemSpacing=12, cardInset=16, cardRadius=20, minimumTap=44. FinanceColors defines background, surface, text, secondary, border, accent, accentSurface, success, error, warning, hero/onHero/heroSecondary with light/dark values. Current components FinanceCard, FinanceMessage. Treat these values as existing, not immutable.

## Proposed evolution

- Semantic colors by role; independent accent and status. Theme light/dark/system; future user-selected accent prepared by token design, not implemented in MVP without approval. Use onAccent/onHero roles with tested contrast. Prefer adaptive system colors when appropriate.
- Consistent spacing scale (e.g. 4/8/12/16/20/24/32, proposal), typography roles (screen title, hero amount, section, body, secondary, caption), shape and elevation roles. Avoid unnecessary repeated borders. Use current system font.
- Component inventory: amount/metric, primary/secondary action, operation row, scope selector, status label/banner, empty/error state, field/amount entry, confirmation summary, budget progress, receipt line, list section, tab/sheet. Add a component only when reused or behavior/accessibility warrants it.
- For each component specify purpose, variants, semantic tokens, accessibility, state matrix (normal, pressed, disabled, busy, error as relevant), examples, and migration impact. Reuse SF Symbols; don't add third-party icon packages without need.
- Dark/light and increased text are first-class. Prefer native controls, stable IDs, reusable style modifiers. No new dependency for simple layout.

Design deliverable: token table + component specs + representative screens. Implementation only after permission; small PRs migrating a complete flow, no broad mechanical rewrite. Preserve existing behavior and test coverage; verify both old/new components during transition. A theme change must not alter amounts, state or saved preferences.
