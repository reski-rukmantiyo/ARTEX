#!/usr/bin/env bash
# Import skills that exist on disk into the database's visibility gate, so the
# agents can actually use them.
#
# Skills live on the filesystem (SkillDir); the DB only carries the binding that
# decides which agents may see which skill (agent_skill_visibility). A skill
# with no row is invisible to every agent — it is never offered, and invoking it
# by name reports "not found". This script creates the missing rows.
#
# Usage:
#   scripts/import-skills.sh [options]
#     --skills-dir DIR   directory holding one subdirectory per skill
#                        (default: $ARTEX_SKILLS_DIR, else ./skills)
#     --agents LIST      comma-separated agent keys to grant (default: the five
#                        built-in agents mainagent,planner,auto,worker,pentest)
#     --dsn DSN          PostgreSQL DSN (default: $ARTEX_PG_DSN)
#     --force            also flip rows that are currently disabled to enabled
#                        (default: insert-if-absent, so an operator's explicit
#                        toggle-off is never resurrected)
#     --dry-run          report what would change without writing
#     -h, --help         show this help
#
# Environment:
#   ARTEX_SKILLS_DIR     default for --skills-dir
#   ARTEX_PG_DSN         default for --dsn
#
# Idempotent: safe to re-run. Rows are inserted with ON CONFLICT DO NOTHING,
# so existing grants (including deliberate toggles-off) are left untouched
# unless --force is given.
set -euo pipefail

SKILLS_DIR="${ARTEX_SKILLS_DIR:-./skills}"
AGENTS="mainagent,planner,auto,worker,pentest"
DSN="${ARTEX_PG_DSN:-}"
FORCE=0
DRY_RUN=0

usage() {
  sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --skills-dir) SKILLS_DIR="${2:?--skills-dir needs a value}"; shift 2 ;;
    --agents)     AGENTS="${2:?--agents needs a value}"; shift 2 ;;
    --dsn)        DSN="${2:?--dsn needs a value}"; shift 2 ;;
    --force)      FORCE=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "import-skills.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -z "$DSN" ]; then
  echo "import-skills.sh: no database. Set ARTEX_PG_DSN or pass --dsn." >&2
  echo "  Example: ARTEX_PG_DSN=postgres://artex:pw@db:5432/artex scripts/import-skills.sh" >&2
  exit 2
fi

command -v psql >/dev/null 2>&1 || {
  echo "import-skills.sh: psql is required but was not found on PATH." >&2
  exit 2
}

# --- collect the skill names we are allowed to grant -------------------------
# A skill is a subdirectory holding a SKILL.md. The name must satisfy the same
# rule the create/upload API enforces, so we never write a row the panel could
# never match: 1-64 chars, lowercase alphanumerics and single hyphens.
if [ ! -d "$SKILLS_DIR" ]; then
  echo "import-skills.sh: skills directory not found: $SKILLS_DIR" >&2
  exit 2
fi

VALID='^[a-z0-9]+(-[a-z0-9]+)*$'
SKILL_NAMES=()
SKIPPED=0
while IFS= read -r dir; do
  name="$(basename "$dir")"
  if ! printf '%s' "$name" | grep -Eq "$VALID"; then
    echo "  skip  $name (name is not 1-64 lowercase alphanumerics joined by single hyphens)" >&2
    SKIPPED=$((SKIPPED + 1))
    continue
  fi
  if [ ${#name} -gt 64 ]; then
    echo "  skip  $name (longer than 64 characters)" >&2
    SKIPPED=$((SKIPPED + 1))
    continue
  fi
  if [ ! -f "$dir/SKILL.md" ]; then
    echo "  skip  $name (no SKILL.md)" >&2
    SKIPPED=$((SKIPPED + 1))
    continue
  fi
  SKILL_NAMES+=("$name")
done < <(find "$SKILLS_DIR" -mindepth 1 -maxdepth 1 -type d | sort)

if [ ${#SKILL_NAMES[@]} -eq 0 ]; then
  echo "import-skills.sh: no importable skills under $SKILLS_DIR" >&2
  exit 1
fi

# --- build the SQL ------------------------------------------------------------
# Agent keys and skill names are validated/escaped before they reach SQL: keys
# through a literal list, names by doubling single quotes.
sql_agents=""
for a in ${AGENTS//,/ }; do
  case "$a" in
    ''|*[!a-z0-9_-]*) echo "import-skills.sh: bad agent key: $a" >&2; exit 2 ;;
  esac
  [ -n "$sql_agents" ] && sql_agents+=","
  sql_agents+="'$a'"
done

sql_values=""
for n in "${SKILL_NAMES[@]}"; do
  esc="${n//\'/\'\'}"
  [ -n "$sql_values" ] && sql_values+=","
  sql_values+="('$esc')"
done

# Everything runs inside one transaction so a partial failure cannot leave half
# the grants applied. The temp table is dropped ON COMMIT, so every statement
# that reads it must sit before the COMMIT.
BODY="CREATE TEMP TABLE _import_skill(skill_name text PRIMARY KEY) ON COMMIT DROP;
INSERT INTO _import_skill(skill_name) VALUES ${sql_values};
INSERT INTO agent_skill_visibility(agent_id, skill_name, enabled)
SELECT a.id, s.skill_name, true
FROM agents a
CROSS JOIN _import_skill s
WHERE a.key IN (${sql_agents})
ON CONFLICT (agent_id, skill_name) DO NOTHING;"

if [ "$FORCE" = 1 ]; then
  # --force: re-enable anything currently off, for the same agents and skills.
  BODY="$BODY
UPDATE agent_skill_visibility SET enabled=true
WHERE enabled=false
  AND skill_name IN (SELECT skill_name FROM _import_skill)
  AND agent_id IN (SELECT id FROM agents WHERE key IN (${sql_agents}));"
fi

# ON CONFLICT DO NOTHING keeps this insert-if-absent: a skill an operator has
# deliberately turned off stays off, and re-running changes nothing.
SQL="BEGIN;
${BODY}
COMMIT;"

if [ "$DRY_RUN" = 1 ]; then
  echo "dry run: ${#SKILL_NAMES[@]} skill(s) would be granted to: ${AGENTS}"
  [ "$SKIPPED" -gt 0 ] && echo "dry run: $SKIPPED directory/directories skipped"
  exit 0
fi

echo "importing ${#SKILL_NAMES[@]} skill(s) for agents: ${AGENTS}"
if ! printf '%s' "$SQL" | psql "$DSN" -v ON_ERROR_STOP=1 -qAt 2>&1 | sed 's/^/  /'; then
  echo "import-skills.sh: import failed (transaction rolled back)" >&2
  exit 1
fi

# --- verify -------------------------------------------------------------------
echo "verifying..."
printf '%s' "SELECT a.key||'='||count(*) FROM agent_skill_visibility v JOIN agents a ON a.id=v.agent_id WHERE v.enabled AND a.key IN (${sql_agents}) GROUP BY a.key ORDER BY a.key;" \
  | psql "$DSN" -v ON_ERROR_STOP=1 -qAt 2>&1 | sed 's/^/  /'
[ "$SKIPPED" -gt 0 ] && echo "  ($SKIPPED skipped, see above)"
echo "done. Agents pick this up on their next run; no restart needed."