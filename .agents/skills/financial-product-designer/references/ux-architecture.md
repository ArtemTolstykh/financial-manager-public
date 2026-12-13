# Navigation and flow design

Baseline: four destinations and one central Add action (not a selected destination), personal/family scope visible. Evaluate alternatives such as native TabView + independent add sheet versus current custom shell; compare reach, discoverability, back behavior, state preservation and accessibility. Do not remove features or change approved top-level structure in code without approval.

## Screen hierarchy

Home: chosen main metric, unambiguous context, quick QR, essential attention item, optional widgets. Avoid duplicate monthly totals. Operations: chronological journal, filters/search when available, clear paths to receipt inbox and statement import. Budgets: remaining/allocated and actual account distinction; actions in detail. Analytics: period, comparison, meaningful chart/summary, no made-up trend. Settings: preferences and integrations outside main path. Family: same mental model where possible; preserve rights and distinct shared obligations. Add: choose receipt/expense/income/transfer; optional advanced actions.

## Critical journeys and target interaction budgets

| Job | Proposed ideal path with prerequisites |
|---|---|
| Scan | Home → scanner (1 tap), auto recognition/save, no additional tap; show local/server state |
| Review receipt | Inbox/attention → details → confirm once if correct; split only when needed |
| Simple expense | Open expense → enter amount, visible safe defaults → save; category optional |
| Income | Add → income → amount/source/scenario → preview and confirm; distinguish allocation from transfer |
| Transfer | Add → transfer → suggested from/to → amount → confirm; clearly register, not execute bank movement |
| Switch scope | One explicit action; visible context on confirmation |
| First use | Sign in/invitation, create first account when required; no compulsory optional setup |
| Find operation | Operations → search/filter/detail; preserve filter and scroll on return |

Targets are design goals, not measured counts; disclose prerequisites and exceptions. Avoid removing verification for high-consequence steps.

## Flow specification

For each flow document entry points, default and alternate path, minimum data, action label, state transition, back/cancel behavior, accessibility order, privacy and recovery. Keep local draft when navigating back if appropriate; warn only if data loss is real. Use user language, e.g. “Сохранить расход”, “На проверку”, “Ожидает синхронизации”. If feature absent, label proposal, not existing UI.
