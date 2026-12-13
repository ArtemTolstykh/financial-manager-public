# Interaction and perceived speed

Map each action to states: idle → editing → local saved/submitting → server acknowledged → complete or conflict/error; receipt additionally pending composition → ready for review → confirmed. Use actual backend/client states, not guessed transitions.

- Show immediate pressed feedback; keep controls responsive. Local save status only after durable local persistence; server success only after acknowledgment. Avoid waiting on external API or AI to return to home. For long work, provide status and safe dismissal.
- Prefill obvious account, date, recent transfer direction and scenario where allowed; never silently guess if ambiguous. Validate inline; keep input and focus after error. Optional fields progressive disclosure.
- A sheet for one bounded task; a push for deeper detail. Avoid sheets inside sheets unless verified necessary. Cancel/back visible, preserve draft or explicitly warn before loss; don't force user through a toast to continue.
- Motion is functional: indicate hierarchy, insertion, progress or transition. Prefer short system transitions; proposed custom duration 150–250 ms, measure, respect Reduce Motion and disable nonessential movement. No gratuitous count-up of balances; haptic on recognized QR or confirmation only when corresponding result is true.
- Gesture never sole route: offer visible buttons for swipe/delete/reorder; VoiceOver actions where relevant. Keep meaningful selected states.
- Do not use optimistic final balances where authorization or financial outcome uncertain. Distinguish preliminary local effect from server amount, reconcile without duplicate rows. Handle stale data and reconnect.
- Performance goals to measure, not guarantees: loaded tab ~200 ms, local save ~500 ms, warm launch ~1 s, cold ~2 s, QR ~1–2 s after readable code in frame. Track actual device/network/cache/data conditions and p50/p95 when samples support it. Avoid expensive animations, repeated requests on tab switch and heavy work on main thread.

Sources: https://developer.apple.com/design/human-interface-guidelines/feedback/ ; https://developer.apple.com/design/human-interface-guidelines/gestures/ ; https://developer.apple.com/documentation/swiftui/environmentvalues/accessibilityreducemotion .
