# Native iPhone / SwiftUI

Use current deployment target and existing navigation/state architecture. Baseline iOS 17.0; newer APIs require availability gating and functional fallback, not raising target casually. Prefer SwiftUI system controls, SF Symbols and semantic type styles. Preserve platform-consistent navigation/back, tab selection, sheets, scroll and keyboard behavior. Avoid replicating web dashboard patterns on phone.

- Use NavigationStack/TabView/List/Form/Sheet where they meet the job. A custom tab bar must preserve selection semantics, hit targets, safe area, labels, keyboard behavior and state. Test rather than assuming it is superior.
- Target at least 44×44 pt touch regions, including small icon actions; do not make text visually huge just to grow hit area. Native buttons and labels rather than tap gestures alone.
- Respect safe areas, Dynamic Island, home indicator, keyboard and sheet detents. No clipped primary action. At large Dynamic Type, stack horizontally constrained cards vertically; allow wrap and scroll; avoid aggressive minimumScaleFactor for critical numbers.
- Use semantic system text sizes, monospaced digits for amounts when useful, readable line lengths. Use SF Symbols with meaningful labels for icon-only buttons; decorative icons accessibilityHidden.
- VoiceOver: logical reading order, meaningful labels/values/traits, selected state, no double announcements; hidden amounts must stay hidden in accessibility labels. Provide non-gesture alternatives. Test large text, Increase Contrast, Reduce Motion and both themes; no color-only meaning.
- Use standard back/dismiss, preserve draft and keyboard focus; choose modal only for bounded tasks. Haptics optional and tied to actual outcome, not every tap. No motion that obscures a monetary change.
- Camera: verify DataScanner support/availability, permission, denied/unavailable fallback. Simulator cannot establish real camera performance. Do not display fake camera success.

Sources: https://developer.apple.com/design/human-interface-guidelines/ ; https://developer.apple.com/design/human-interface-guidelines/accessibility ; https://developer.apple.com/design/human-interface-guidelines/buttons ; https://developer.apple.com/design/human-interface-guidelines/tab-bars ; https://developer.apple.com/design/human-interface-guidelines/sheets ; https://developer.apple.com/design/human-interface-guidelines/entering-data ; https://developer.apple.com/documentation/swiftui/accessible-appearance . Consult current docs for API details.
