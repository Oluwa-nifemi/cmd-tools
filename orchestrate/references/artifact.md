# Artifact orchestration

Use this workflow for documents, decks, designs, diagrams, presentations, and other human-facing deliverables.

## Intake and decomposition

Establish the audience, objective, required format, source material, visual or editorial constraints, and definition of done. Split only when sections can be produced without conflicting edits; otherwise use one doer.

Tell each doer to report the output path, sources used, requirement checklist, and unresolved editorial decisions.

## Presentations

The coordinator builds a deck, page, or interactive presentation itself with the `presentation` skill. Do not dispatch a renderer by default. Follow the skill's render workflow: read its renderer references, run `init`, edit in small pieces, then run `lint` and `verify`.

- Start only after the units the presentation summarises are complete and audited.
- Read the reports and sources the slides draw on. Use audited numbers where an audit exists.
- Delegate rendering only when the main context is overloaded or a section is independently scoped. Then pass the brief, sources, and acceptance criteria, and forbid nested delegation.
- Dispatch a fresh agent for any new analysis the deck needs. The coordinator builds the artifact; it does not run new investigation.

## Validation

Do not add an independent reviewer merely as ceremony. The coordinator inspects the completed artifact against the brief. Use the relevant rendering, preview, or format-specific verification when visual layout or file integrity matters.

Check:

- audience fit and objective;
- factual consistency with supplied sources;
- completeness against required sections;
- readability, structure, and visual hierarchy;
- output path and format integrity.

Route focused fixes to the original doer, then re-inspect the changed portion.
