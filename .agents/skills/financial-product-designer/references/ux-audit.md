# UX audit procedure

Use AUDIT read-only. Report by screen and user journey. Freeze baseline commit; inventory routes, relevant sources, screenshots and tests. Do not change production code or run a command that mutates remote systems without explicit permission. Use assets/audit-template.md.

1. Inspect UI structure/state and copy; map expected vs actual. Capture source paths/line ranges or actual screenshots with synthetic data. Label observed runtime, source finding, inference, unknown. Check whether path is reachable, not just declared.
2. Walk essential journeys: first sign-in/account, home/space switch, simple expense, income/scenario, transfer, receipt scan/offline/review, bank import, family split, budget deficit, journal/statistics, preferences/logout. Check empty/loading/error/denied/partial/conflict.
3. Evaluate hierarchy, density, duplicate UI, consistent navigation, discoverability, steps, accessibility and performance. Include financial semantics/privacy review. Record strengths to preserve.
4. Prioritize:
   - P0: credible loss, unauthorized disclosure, wrong financial result or misleading successful posting; stop release.
   - P1: blocked core flow, serious accessibility failure, high-risk confusion or unrecoverable state.
   - P2: recurring friction, inconsistent information architecture, misleading secondary copy.
   - P3: visual refinement or minor inconvenience.
5. Each finding: stable ID, scope, evidence, user impact, severity, confidence, recommendation, acceptance check, dependencies. Do not mark hypothesis as bug. Combine duplicates; choose a concrete first improvement and sequence by risk and leverage.
6. Score with quality-criteria; unknown stays unknown. If only source review, do not claim full visual audit, real-device test or numeric measured speed. Request minimum additional evidence as a blocker, not prerequisite for useful static review.

A source-only observation of multiple stacked cards is a candidate for visual inspection, not proof the interface is visually overcrowded. A test function is not proof it passed. A change to a financial rule is outside audit scope: recommend for owner review separately.
