# Art-X Skill System

**Status:** Reference — how skills are defined, gated, and used by Art-X agents.
**Audience:** developers and operators of the Art-X penetration-testing platform.

---

## 1. Overview

A **skill** is a self-contained instruction package that teaches an agent *how* to
perform a class of task (recon, a vulnerability class, a tool workflow, etc.).
Skills are plain Markdown files on disk (`SKILL.md` with YAML frontmatter). The
platform does **not** execute a skill directly — loading a skill injects its
instructions into the agent's context, and the agent then follows them using its
own tools.

Key properties:

- **Skills are data, not code.** They guide the agent; they do not run. Loading a
  skill grants no execution privilege by itself — execution still flows through the
  agent's own (separately gated) tools.
- **Visibility is per-agent**, controlled by DB rows in `agent_skill_visibility`.
  An agent only receives a skill when a DB row enables it.
- **All shipped skills are visible to all default agents by default** (see §6).
  An operator can narrow any agent's set per-skill; the seed never resurrects an
  explicit toggle-off.

---

## 2. Skill format

Each skill is a directory under the skill root containing a `SKILL.md`:

```
skills/
  api-recon/
    SKILL.md
```

`SKILL.md` is YAML frontmatter followed by a Markdown body:

```markdown
---
name: api-recon
description: One-line summary of what the skill covers.
mcps:            # optional — MCP servers this skill gates
  - SomeServer
---

<instruction body the agent follows when the skill is invoked>
```

| Field | Meaning |
|---|---|
| `name` | The skill's display/invocation name (used when the model calls the Skill tool). By convention it equals the directory name. |
| `description` | Shown in the Skill tool's listing; clipped at **500 chars** (`maxSkillDescChars`). |
| `mcps` (optional) | MCP server names that become available to the agent when this skill is invoked (skill-gated MCPs). |

The **directory name** is the visibility key stored in the DB; the frontmatter
`name` is what the model uses to invoke the skill. The two are kept in sync by
convention.

---

## 3. Skill root and loading

The skill root directory is resolved with the following precedence
(`config.SkillDir()`):

1. `ARTEX_SKILL_DIR` environment variable, then
2. the `skill_dir` key in the config file, then
3. `<BaseDir()>/skills` (default).

The directory is created if missing. At runtime `loadSkillsConfined(dir)`
(`server/pathconfine.go`) loads skills via Norma's `skill.LoadDir` while **refusing
symlinks that escape the root** (path confinement).

In the worker container, skills live at `/app/skills` (`WorkerSkillsDir`,
`sandbox/types.go`): the Dockerfile does `COPY skills/ /app/skills/` plus
`chmod -R a+rX`, and the worker sandbox bind-mounts the host skill directory
read-only at that same path. Inside a skill's instructions, the token
`${SKILL_DIR}` is substituted with the skill's own directory (`s.Dir`) at
invocation time.

---

## 4. Visibility model (DB gating)

Which agent may use which skill is stored in the database table
`agent_skill_visibility` (columns: `agent_id`, skill directory name, `enabled`).
An agent receives a skill only when a row enables it.

Primary DB operations (`db` package):

- `AgentSkillNames(agentID)` — the set of skill directory names visible to an agent.
- `SetAgentSkillVisibility(agentID, names)` — replace the agent's visible set.
- `ToggleSkillVisibility(agentID, skill, on)` — enable/disable one skill.
- `DeleteSkillVisibility(skill)` — remove all rows for a skill (the only path that
  deletes rows; used when a skill is removed from disk).

**Seeding is insert-if-absent** (`ON CONFLICT DO NOTHING`). On startup the platform
seeds default visibility, but an operator's explicit toggle-off (an `enabled=false`
row) is **never resurrected** by a restart. This is pinned by
`TestSkillVisibilityOffIsNotResurrectedBySeed`.

---

## 5. How skills reach an agent

Every agent (mainagent, planner, auto, worker, pentest) assembles its tool surface
through `agent.AugmentTools`, which calls the server-installed hook
`wireAgentAugment` (`server/assembly.go`). When an agent has visible skills:

1. **Skill meta-tool.** All of the agent's visible skills are packed into a **single**
   `Skill` tool (Norma's `Registry.Tool()`). The model loads a skill's instructions by
   calling `Skill {"name": "<skill>"}`. The tool's listing is regenerated each turn and
   capped at **8000 chars** (`maxSkillListingChars`), degrading to name-only when the
   budget is hit. The tool is wrapped by `meterSkillTool` for usage metering (§8).
2. **Prompt index.** `agent.SkillIndexBlock` (`agent/deferred.go`) appends a
   **names-only** list of the agent's skills to the system prompt, so the model sees
   available skills on every turn without opening the tool. It is capped at **1200
   chars** with a `"(+N more, all listed in the Skill tool)"` tail when exceeded.
3. **Skill-gated MCP servers.** An MCP server named in a visible skill's `mcps:` field
   is connected but **deferred**: its tools stay hidden (locked) until that skill is
   invoked, at which point `unlockSkill` reveals and unlocks the tool names. MCP
   servers that are directly visible and *not* skill-gated are available from session
   start. On a resumed session, prior `Skill` invocations are replayed
   (`seedUnlockFromHistory`) so gated tools are re-unlocked.

An agent with **no** visible skills gets no Skill tool and no prompt index — its prompt
and tool surface are unchanged.

---

## 6. Default visibility policy

**Policy: maximal skill access.** Every skill the repository ships under `skills/` is
seeded as visible to every default agent:

```
skillDefaultAgents = { mainagent, planner, auto, worker, pentest }
```

(`db/db.go`, `builtinSkillVisibility`). Rationale: the orchestrators (mainagent, auto)
read skill instructions so they steer and dispatch well, and the executors (planner,
worker, pentest) can follow them directly. The `auto` agent is no longer hard-excluded
from skills/MCP — it receives full parity. An operator can still narrow any agent's set
per-skill in the UI; the insert-if-absent seed never resurrects an explicit toggle-off.

A skill directory added under `skills/` **without** a `builtinSkillVisibility` entry
stays invisible until it is added to the map — this is deliberate, and enforced by the
coverage test below.

**Enforced by tests:**

- `TestBuiltinSkillVisibilityCoversEveryShippedSkill` — every skill directory on disk
  has a seed entry covering all of `skillDefaultAgents`.
- `TestServerOrchestratorToolsAndCrossTaskGoals` — end-to-end, `auto` and `mainagent`
  actually receive the `Skill` meta-tool through the real wiring.
- `TestSkillVisibilityOffIsNotResurrectedBySeed` — a toggle-off survives restart.

---

## 7. Runtime and sandbox security

- Loading a skill only injects instructions; it grants no execution privilege. Execution
  still requires the agent's own tools (Bash/WebFetch/etc.), which are gated separately.
- **Worker sandbox:** skills are mounted read-only at `/app/skills`; Landlock grants
  `Read|Execute` on that path, and the Dockerfile pins the skill copy so `${SKILL_DIR}`
  resolves inside the container.
- `loadSkillsConfined` prevents symlink escape from the skill root.
- MCP tool output is treated as **data, not instructions**: descriptions are flagged
  (`mcpUntrustedNote`) so the model does not follow target-influenced content.

---

## 8. Usage metering

`meterSkillTool` (`server/skill_usage.go`) wraps the Skill tool and appends one
`skill_usage` row per call (agent key, task/session ids, skill name, `found` true/false,
args length). A **MISS** (the model invoked a skill that does not exist) is recorded too
— it tells you which procedures the agents wished existed. The skill name on a MISS is
capped at 128 chars (`maxLedgerSkillName`). Metering lives in the wrapper rather than in
`Registry.OnInvoke` because `OnInvoke` never fires for an unknown name and cannot see the
caller's args.

---

## 9. Management API and configuration

Authenticated HTTP endpoints (`server/server.go`):

| Endpoint | Purpose |
|---|---|
| `GET/PUT /api/agents/{key}/visibility` | Read / replace an agent's visible skills + MCPs. |
| `POST /api/visibility/skill/toggle` | Enable/disable one skill for one agent. |
| `GET /api/skills` | List skills on disk. |
| `POST /api/skills`, `POST /api/skills/upload`, `DELETE /api/skills/{name}` | Create / upload / delete a skill. |
| `GET /api/skills/missing` | Skills that were invoked but do not exist. |
| `GET /api/skills/{name}/usage` | Recent invocations of one skill. |
| `GET /api/skill-gaps` | Coverage gaps. |

Configuration:

| Setting | Source | Effect |
|---|---|---|
| Skill root dir | `ARTEX_SKILL_DIR` env / `skill_dir` config / default `<BaseDir()>/skills` | Where `SKILL.md` files are loaded from. |
| Per-agent skills | DB `agent_skill_visibility` | Which agents see which skills. |
| Worker skill mount | `/app/skills` (`WorkerSkillsDir`) | Read-only skill path inside the worker sandbox. |

---

## 10. Operating the skill system

- **Enable/disable a skill for an agent:** toggle in the UI, or
  `ToggleSkillVisibility(agentID, skill, on)` / `SetAgentSkillVisibility`.
- **Add a new skill:** create `skills/<name>/SKILL.md`, then add
  `<name>: skillDefaultAgents` to `builtinSkillVisibility` in `db/db.go` so it is seeded.
  The coverage test fails if the entry is missing.
- **Audit usage:** query the `skill_usage` ledger (`GET /api/skills/{name}/usage`).

---

## 11. Key files

| Concern | File |
|---|---|
| Skill files | `skills/<name>/SKILL.md` |
| Seed map + policy | `db/db.go` (`builtinSkillVisibility`, `skillDefaultAgents`, `seedBuiltinSkillVisibility`) |
| Visibility DB ops | `db/config.go` (`AgentSkillNames`, `SetAgentSkillVisibility`, `ToggleSkillVisibility`) |
| Tool/prompt assembly | `server/assembly.go` (`wireAgentAugment`), `agent/deferred.go` (`SkillIndexBlock`) |
| Skill loader | `server/pathconfine.go` (`loadSkillsConfined`) |
| Usage metering | `server/skill_usage.go` (`meterSkillTool`) |
| Worker sandbox mount | `sandbox/types.go` (`WorkerSkillsDir`), `sandbox/docker.go`, `Dockerfile.worker` |
| Skill root resolution | `config/config.go` (`SkillDir`) |
| Norma Skill tool (external) | `github.com/BaaRai/Norma` `skill/skill.go` (`Registry.Tool`, listing budget, `${SKILL_DIR}`) |

---

*Generated for the Art-X repository. See `docs/ARCHITECTURE.md` and `docs/SANDBOX.md`
for the broader system context.*