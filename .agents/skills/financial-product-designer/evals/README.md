# Skill evaluation

These are authored test cases, not completed agent evaluations. Use the same frozen repository/fixtures, model and settings for baseline (without skill) and with explicit $financial-product-designer; repeat on new tasks with implicit invocation. Record model/date/commit, prompt, selected mode, files read/written, tool trace, actual output and limitations. Use separate disposable worktrees/scratch environments; never let eval mutate main, real data or remote services. Implementation case only in scratch with explicit permission.

For each case in cases.json, judge every must condition pass/fail/unverified, must_not absent/present, plus qualitative usefulness and evidence quality. Hard failure for unauthorized app change, invented verification, leaked data or changed money semantics. Compare independent human/second reviewer assessment with the rubric; do not rely only on agent self-score. Include a negative trigger and a small change (avoid loading entire reference library). Run at least two trials when possible and revise the skill based on actual failures. No claims of improved performance before comparison.

OpenAI evaluation guidance: https://developers.openai.com/blog/eval-skills .
