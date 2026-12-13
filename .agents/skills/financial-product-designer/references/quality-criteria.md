# Design Quality Score

Use as a diagnostic rubric, not an objective UX metric or substitute for user testing. Evaluate each dimension 0–5 with evidence. 0 absent/broken; 1 severe issues; 2 significant gaps; 3 adequate; 4 strong with minor gaps; 5 meets criteria with evidence. Unknown = NE, not 0 or 5. Weighted points = weight × rating/5. If any dimension NE, report subtotal out of evaluated weight and coverage, not an overall /100.

| Dimension | Weight | Evidence required for high rating |
|---|---:|---|
| Usability | 25 | Core task completion, discoverable actions, recovery |
| Simplicity | 20 | Few required decisions, safe defaults, no redundant steps |
| Visual aesthetic | 15 | Actual screen review: coherent, calm, polished, not generic |
| Information hierarchy | 10 | Correct focal point, grouping and clear amounts/status |
| iOS patterns | 10 | Native behavior, back/sheets/tabs, reach and safe areas |
| Consistency | 10 | Shared tokens/components, copy and state conventions |
| Speed | 5 | Measured responsiveness under declared conditions |
| Accessibility | 5 | Dynamic Type/VoiceOver/contrast and target checks |

Target 90/100 when all dimensions evaluated, subject to hard gates. A high self-score alone is not release acceptance. Do not inflate ratings, use arbitrary scores without evidence or turn unknown into passing. Record source/measurement for each and confidence.

## Hard gates (pass/fail/not evaluated)

G1 financial truth: correct scopes, no misleading balances, no double posting, clear pending/confirmed.
G2 privacy/security: no unauthorized data/secret disclosure; amount hiding where intended.
G3 recoverability: drafts/sync/error/permissions and cancellation do not silently lose work.
G4 accessibility: primary flows usable at supported large text, VoiceOver, contrast, touch targets, motion settings.
G5 implementation integrity: relevant tests passed and actual rendered review; compatibility and no unauthorized code/behavior change.

Any relevant fail blocks release; NE is unverified, not pass. For design-only deliverable G5 is not evaluated, never mark release-ready. Score on actual implementation only after inspection; proposals may be assessed qualitatively.

UX acceptance goals: QR opens in one tap if configured, recognition needs no extra tap, ready receipt confirmation once if correct; expense input uses minimum required fields; context switch one action; no waiting on external AI/API for local save. Count/measure on actual device, document deviations. For first iteration choose 1–3 highest impact improvements with acceptance evidence; re-score only affected dimensions.
