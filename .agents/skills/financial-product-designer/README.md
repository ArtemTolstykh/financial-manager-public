# Financial Product Designer

Repo-scoped agent skill for Financial Manager. Version 1.0, initial authored release. Start Codex from a checkout containing this directory. Open /skills or explicitly invoke $financial-product-designer. In a separate chat without discovery, ask the assistant to read SKILL.md and relevant references from this repo. A skill supplies workflow instructions, not a simulator, Figma connection or a guarantee of output quality.

Modes: RESEARCH, AUDIT, DESIGN, IMPLEMENT (only explicit permission), REVIEW. Example: “$financial-product-designer AUDIT: проанализируй все экраны MVP, код не меняй.” For redesign: “$financial-product-designer DESIGN: перепроектируй основные пользовательские сценарии, выбери направление сам.”

The initial skill is based on current public SwiftUI code and Apple/OpenAI documentation. References are loaded selectively. No external tools are mandatory; report unavailable evidence. Assets are text templates, not competitor screenshots. Evaluation cases are in evals/; run them before claiming effectiveness. No application changes in this skill release.

Official skill format and discovery: https://developers.openai.com/codex/skills (redirects to current Build skills documentation).
