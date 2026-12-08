# App Store review agent

A `reviewer` Claude Code subagent that checks an iOS or macOS project against the App Store Review Guidelines, with app-type checklists (`references/guidelines/`) and rejection rules (`references/rules/`).

- Origin: copied from https://github.com/blitzdotdev/app-store-review-agent at commit `555fa4c5972072c531ceb90687e90bc9d8130522` (archived upstream on 2026-12-08), which is based on https://github.com/truongduy2611/app-store-preflight-skills.
- License: MIT, see `LICENSE`.
- Blitz ships these files inside the app and writes them into each project's `.claude/app-store-review-agent/`, with `.claude/agents/reviewer.md` linking to `agents/reviewer.md`. Blitz manages this folder and overwrites local edits to these files when the bundled copy changes.
