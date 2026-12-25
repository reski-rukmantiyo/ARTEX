#!/usr/bin/env bash
# Tests scripts/import-skills.sh against a throwaway PostgreSQL database.
#
# Usage:
#   scripts/test-import-skills.sh
#
# Environment:
#   ARTEX_PG_DSN       base DSN; a uniquely-named database is created from it
#                      and dropped afterwards (default: $ARTEX_PG_DSN)
#
# Skips (exit 0) when no database is configured or it cannot be reached, so it
# is safe to run on a machine without PostgreSQL.
set -euo pipefail

cd "$(dirname "$0")/.."

if [ -z "${ARTEX_PG_DSN:-}" ]; then
  echo "test-import-skills.sh: ARTEX_PG_DSN not set — skipping"
  exit 0
fi

export PATH="/opt/homebrew/opt/postgresql@18/bin:$PATH"
command -v psql >/dev/null 2>&1 || { echo "psql not found — skipping"; exit 0; }

DB="artex_import_test_$$"
BASE="$(psql "$ARTEX_PG_DSN" -v ON_ERROR_STOP=1 -qAt -c "SELECT current_database()" 2>/dev/null)" || {
  echo "test-import-skills.sh: cannot reach $ARTEX_PG_DSN — skipping"; exit 0; }
psql "$ARTEX_PG_DSN" -q -c "CREATE DATABASE $DB" >/dev/null 2>&1 || {
  echo "test-import-skills.sh: cannot create $DB — skipping"; exit 0; }
trap 'psql "$ARTEX_PG_DSN" -q -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1 || true' EXIT

DSN="$(psql "$ARTEX_PG_DSN" -v ON_ERROR_STOP=1 -qAt -c "SELECT current_database()" 2>/dev/null)"
TEST_DSN="${ARTEX_PG_DSN%/postgres*}/$DB"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Minimal schema matching what the script writes to.
psql "$TEST_DSN" -q -c "
CREATE TABLE agents(id bigserial PRIMARY KEY, key text UNIQUE NOT NULL);
-- Mirrors the real schema: PRIMARY KEY (agent_id, skill_name) — which is what
-- the script's ON CONFLICT target relies on — and a created_at with a default,
-- so the INSERT never has to supply it.
CREATE TABLE agent_skill_visibility(agent_id bigint NOT NULL REFERENCES agents(id), skill_name text NOT NULL, enabled boolean NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (agent_id, skill_name));
INSERT INTO agents(key) VALUES ('mainagent'),('planner'),('auto'),('worker'),('pentest'),('goals');
" || fail "schema setup"

# A skills dir with one good skill, one missing its manifest, one badly named.
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"; psql "$ARTEX_PG_DSN" -q -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1 || true' EXIT
mkdir -p "$TMP/good-skill" "$TMP/no-manifest" "$TMP/UPPER"
echo x > "$TMP/good-skill/SKILL.md"

cnt() { psql "$TEST_DSN" -qAt -c "SELECT count(*) FROM agent_skill_visibility $1"; }

# 1. inserts exactly the valid skill for the five default agents, and not goals
bash scripts/import-skills.sh --skills-dir "$TMP" --dsn "$TEST_DSN" >/dev/null || fail "first run"
[ "$(cnt "WHERE enabled")" = 5 ] || fail "expected 5 enabled rows, got $(cnt "WHERE enabled")"
[ "$(cnt "WHERE agent_id=(SELECT id FROM agents WHERE key='goals')")" = 0 ] || fail "goals must not be granted by default"

# 2. idempotent
bash scripts/import-skills.sh --skills-dir "$TMP" --dsn "$TEST_DSN" >/dev/null || fail "second run"
[ "$(cnt "")" = 5 ] || fail "re-run duplicated rows"

# 3. an explicit toggle-off survives a plain re-run
psql "$TEST_DSN" -q -c "UPDATE agent_skill_visibility SET enabled=false WHERE skill_name='good-skill' AND agent_id=(SELECT id FROM agents WHERE key='worker')"
bash scripts/import-skills.sh --skills-dir "$TMP" --dsn "$TEST_DSN" >/dev/null || fail "run after toggle-off"
[ "$(cnt "WHERE skill_name='good-skill' AND enabled")" = 4 ] || fail "toggle-off was resurrected"

# 4. --force re-enables it
bash scripts/import-skills.sh --skills-dir "$TMP" --dsn "$TEST_DSN" --force >/dev/null || fail "force run"
[ "$(cnt "WHERE skill_name='good-skill' AND enabled")" = 5 ] || fail "--force did not re-enable"

# 5. --dry-run writes nothing
psql "$TEST_DSN" -q -c "DELETE FROM agent_skill_visibility"
bash scripts/import-skills.sh --skills-dir "$TMP" --dsn "$TEST_DSN" --dry-run >/dev/null || fail "dry-run"
[ "$(cnt "")" = 0 ] || fail "--dry-run wrote rows"

# 6. bad inputs exit non-zero without touching the DB
bash scripts/import-skills.sh --skills-dir "$TMP/nope" --dsn "$TEST_DSN" >/dev/null 2>&1 && fail "missing dir should fail"
bash scripts/import-skills.sh --skills-dir "$TMP" >/dev/null 2>&1 && fail "missing DSN should fail"

echo "test-import-skills.sh: PASS"