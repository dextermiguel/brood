## Templates

Personas for `Brood.spawn(template, brief, opts)` live under `templates_path/<id>/` (`metadata.json` + `TEMPLATE.md`). Templates can optionally pin default `provider`, `model`, and `effort` settings (applied only to children spawned from that template, never global defaults); explicit `provider:`, `model:`, or `effort:` opts on `Brood.spawn/3` still override them per call.

Use `Brood.templates/0`, `Brood.template/1`, and `Brood.save_template/2` to inspect, update, or create templates across the harness (for example, when the user specifies preferred models or instructions for `researcher`, `implementer`, or a custom persona like `adversarial-reviewer`, update the template rather than recording it only in one lane's `SOUL.md`; batch related template edits since the registry is part of the cached system prompt). Name children `{scope}-{persona}` (e.g. `name: "prompt-researcher"`); settled reports relay to the parent automatically.
