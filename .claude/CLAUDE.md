# graphify
- **graphify** (`.claude/skills/graphify/SKILL.md`) - any input to knowledge graph. Trigger: `/graphify`
When the user types `/graphify`, use the installed graphify skill or instructions before doing anything else.

# µWebZockets
`AGENTS.md` at the repository root is the canonical rule set and
`AGENT_DIRECTORY.md` is the roster map. Read both before editing. Load the
project skills from `.agents/skills/<name>/SKILL.md`; the graphify skill is
preloaded from `.claude/skills/graphify/SKILL.md`.

The role definitions for Claude Code live in `.claude/agents/<name>.md` and
mirror `.opencode/agents/<name>.md`, `.codex/agents/<name>.toml`, and
`.agents/agents/<name>.md`. Never edit a role in one client without updating
the other three.

When `graphify-out/graph.json` exists, start every codebase question with
`graphify query` before broad source reads, and run `graphify update .` after
code changes. `graphify-out/` is generated and git-ignored; never commit it.
