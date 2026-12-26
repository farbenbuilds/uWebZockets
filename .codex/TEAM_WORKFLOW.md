# Codex Agent Team

Codex custom agents in `.codex/agents/` mirror the 13 roles in
`.opencode/agents/`: four workflow roles (`architect`, `developer`, `reviewer`,
`integrator`) and nine domain specialists. `AGENT_DIRECTORY.md` is the roster
map with ownership and permissions. Claude Code keeps the same roster in
`.claude/agents/` and Google Antigravity in `.agents/agents/`; `.opencode/agents/`
and `.codex/agents/` are the source of truth for the role bodies. Root project
instructions remain in `AGENTS.md`; domain details stay with their specialist so
context remains focused.

## Procedure

1. `architect` reads the request, relevant instructions, and specialist
   ownership boundaries. It returns assumptions, a scoped plan, dependencies,
   acceptance criteria, and the failing test each slice needs. It does not edit
   files.
2. `developer` implements the assigned slice. Write tests before implementing
   anything: it adds or extends a failing test for the intended behavior,
   confirms the failure, implements to green, then runs the full project gates;
   behavior-preserving refactors keep existing tests green and add
   characterization coverage where feasible. For protocol or subsystem work,
   the root agent selects the matching domain specialist as the developer or
   asks it for focused guidance. Independent slices may run in parallel only
   when they do not edit the same files.
3. `reviewer` receives the final diff and verification evidence after
   implementation. It is read-only, rejects a behavior change with no
   failing-test evidence, and reports actionable findings with file/line
   references. Findings return to the developer; changed work gets another
   review.
4. `integrator` takes the architect plan, developer report, and reviewer
   findings; checks ownership boundaries, scope, required commands, and the
   final diff; then prepares the delivery summary. Integration does not
   override project gates or silently discard findings. Every opened or
   updated pull request is assigned to its owner and carries at least one
   existing repository label; an unassigned or unlabeled pull request is not
   ready for review.

The root agent owns orchestration and the final response. No phase is complete
until its output is returned. Apply relevant existing skills from
`.agents/skills/` and project instructions in `AGENTS.md` and
`CODING_CONVENTION.md`. Report commands and their actual outcomes; never claim
checks that were not run.

Multi-agent work runs through Orca: create or reuse an Orca worktree, launch the
roster role, and coordinate with `orca orchestration` (`worker-start`, `send`,
`task-update`, `worker_done`). Load the `orca-cli` and `orchestration` skills.
There is no terminal-multiplexer assumption.

Every agent loads `zig-tiger-style` and `zig-0-17` for Zig work; the repository
overrides in `AGENTS.md` and `CODING_CONVENTION.md` apply first, including
`snake_case` naming, no OOP, and functional purity.

Architecture work may use `codebase-design`,
`improve-codebase-architecture`, `domain-modeling`, and `grilling`; the
architect owns the vocabulary and the plan. Reviewers may add
`thermo-nuclear-code-quality-review` as a second lens on structural diffs.
Whole-codebase refactor requests may use `untangle-codebase`; its decision log
stays outside the repository and every behavior-preserving slice runs the
project gates. This repository has no JS/TS lint policy. Project overrides in
`AGENTS.md` win over vendored defaults, including the no-emoji rule and the
scratch-only architecture report.
