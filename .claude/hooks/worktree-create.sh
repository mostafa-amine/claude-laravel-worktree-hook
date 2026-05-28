#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Claude Code WorktreeCreate hook for Laravel (macOS)
# ============================================================
# Gives every Claude Code worktree a fully isolated dev environment so
# parallel agents never step on each other's database, cache, or assets.
#
# What this does, in order:
#   1. Fetches the latest base branch from origin
#   2. Creates the git worktree and a new branch
#   3. Copies gitignored config files (.env, etc.) into the worktree
#   4. Clones node_modules / vendor via APFS clonefile (instant, near-zero disk)
#   5. Points the worktree's .env at its own database + Redis prefix
#   6. Creates that database using the credentials from .env
#   7. Runs the setup command (migrate + seed) to build the schema
#   8. Builds frontend assets so the site renders immediately
#   9. Links the worktree to Laravel Herd, browsable at <name>.test
#
# Configuration (all optional, set as env vars):
#   CLAUDE_BASE            Base branch to fork from        (default: main)
#   WORKTREE_BRANCH_PREFIX Branch prefix, e.g. your name   (default: none -> branch == <name>)
#   WORKTREE_DB_PREFIX     Per-worktree DB name prefix     (default: wt_)
#   WORKTREE_SETUP_CMD     Migrate + seed command          (default: php artisan migrate --force --seed)
#   WORKTREE_BUILD_CMD     Asset build command             (default: npm run build)
#
# Requirements: bash, git, jq, mysql client, php. macOS for APFS clonefile
# (cp -c) and Herd; see the README for Linux notes.
# ============================================================

# --- Read JSON input from Claude Code on stdin ---
# Claude Code passes a JSON object whose `.name` is the requested worktree name.
INPUT=$(cat)
NAME=$(echo "$INPUT" | jq -r '.name')

if [ -z "$NAME" ] || [ "$NAME" = "null" ]; then
    echo "[worktree-hook] ERROR: no worktree name received on stdin" >&2
    exit 1
fi

# --- Resolve configuration ---
BASE_BRANCH="${CLAUDE_BASE:-main}"
BRANCH_PREFIX="${WORKTREE_BRANCH_PREFIX:-}"
DB_PREFIX="${WORKTREE_DB_PREFIX:-wt_}"
SETUP_CMD="${WORKTREE_SETUP_CMD:-php artisan migrate --force --seed}"
BUILD_CMD="${WORKTREE_BUILD_CMD:-npm run build}"

# Optional "<prefix>/<name>" branch convention (e.g. alice/my-feature).
if [ -n "$BRANCH_PREFIX" ]; then
    BRANCH="${BRANCH_PREFIX}/${NAME}"
else
    BRANCH="$NAME"
fi

WORKTREE_DIR="${CLAUDE_PROJECT_DIR}/.claude/worktrees/${NAME}"

# --- Per-worktree DB name: replace dashes/slashes with underscores ---
# (slash must be first in the tr set on macOS BSD tr)
WORKTREE_DB="${DB_PREFIX}$(echo "$NAME" | tr '/-' '__')"

echo "[worktree-hook] Creating worktree '${NAME}'" >&2
echo "[worktree-hook] Branch: ${BRANCH}" >&2
echo "[worktree-hook] Base:   origin/${BASE_BRANCH}" >&2
echo "[worktree-hook] DB:     ${WORKTREE_DB}" >&2

# --- Fetch latest from origin so we branch off fresh code ---
git -C "$CLAUDE_PROJECT_DIR" fetch origin "$BASE_BRANCH" --quiet >&2

# --- Verify the base branch exists on the remote ---
if ! git -C "$CLAUDE_PROJECT_DIR" rev-parse --verify --quiet "origin/${BASE_BRANCH}" >/dev/null; then
    echo "[worktree-hook] ERROR: origin/${BASE_BRANCH} not found. Check spelling or push the base branch." >&2
    exit 1
fi

# --- Create the worktree and new branch in one atomic step ---
git -C "$CLAUDE_PROJECT_DIR" worktree add \
    -b "$BRANCH" \
    "$WORKTREE_DIR" \
    "origin/${BASE_BRANCH}" >&2

# --- Copy gitignored files the agent needs ---
FILES_TO_COPY=(
    ".env"
    ".env.local"
    ".env.development"
)

for f in "${FILES_TO_COPY[@]}"; do
    SRC="${CLAUDE_PROJECT_DIR}/${f}"
    if [ -e "$SRC" ]; then
        DEST="${WORKTREE_DIR}/${f}"
        mkdir -p "$(dirname "$DEST")"
        cp -a "$SRC" "$DEST"
        echo "[worktree-hook] Copied ${f}" >&2
    fi
done

# --- Populate node_modules / vendor via APFS clonefile (macOS) ---
# cp -c uses APFS copy-on-write: instant, zero extra disk until files diverge.
for d in "node_modules" "vendor"; do
    SRC="${CLAUDE_PROJECT_DIR}/${d}"
    DEST="${WORKTREE_DIR}/${d}"
    if [ -d "$SRC" ] && [ ! -e "$DEST" ]; then
        echo "[worktree-hook] Cloning ${d}/..." >&2
        if ! cp -cR "$SRC" "$DEST" 2>/dev/null; then
            echo "[worktree-hook]   (clonefile unavailable, falling back to full copy)" >&2
            cp -R "$SRC" "$DEST"
        fi
    fi
done

# --- Point the worktree's .env at its own DB + Redis prefix ---
ENV_FILE="${WORKTREE_DIR}/.env"
if [ -f "$ENV_FILE" ]; then
    # Update DB_DATABASE
    if grep -q '^DB_DATABASE=' "$ENV_FILE"; then
        sed -i '' "s/^DB_DATABASE=.*/DB_DATABASE=${WORKTREE_DB}/" "$ENV_FILE"
    else
        echo "DB_DATABASE=${WORKTREE_DB}" >> "$ENV_FILE"
    fi
    echo "[worktree-hook] Pointed DB_DATABASE at ${WORKTREE_DB}" >&2

    # Scope Redis so caches/queues don't collide across worktrees
    if grep -q '^REDIS_PREFIX=' "$ENV_FILE"; then
        sed -i '' "s/^REDIS_PREFIX=.*/REDIS_PREFIX=${WORKTREE_DB}:/" "$ENV_FILE"
    else
        echo "REDIS_PREFIX=${WORKTREE_DB}:" >> "$ENV_FILE"
    fi
    echo "[worktree-hook] Scoped REDIS_PREFIX to ${WORKTREE_DB}:" >&2
else
    echo "[worktree-hook] ERROR: no .env in worktree, cannot continue" >&2
    exit 1
fi

# --- Read DB credentials from the worktree's .env ---
# Laravel's .env has DB_HOST, DB_PORT, DB_USERNAME, DB_PASSWORD — use them so
# we connect the same way the app will.
get_env() {
    grep -E "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

DB_HOST="$(get_env DB_HOST)"
DB_PORT="$(get_env DB_PORT)"
DB_USER="$(get_env DB_USERNAME)"
DB_PASS="$(get_env DB_PASSWORD)"

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-3306}"
DB_USER="${DB_USER:-root}"

echo "[worktree-hook] Connecting to MySQL as ${DB_USER}@${DB_HOST}:${DB_PORT}" >&2

# --- Create the database (with real error reporting) ---
if [ -n "$DB_PASS" ]; then
    MYSQL_CMD=(mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "-p${DB_PASS}")
else
    MYSQL_CMD=(mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER")
fi

echo "[worktree-hook] Creating database ${WORKTREE_DB}..." >&2
if ! "${MYSQL_CMD[@]}" -e "CREATE DATABASE IF NOT EXISTS \`${WORKTREE_DB}\`" 2>&1 >&2; then
    echo "[worktree-hook] ERROR: failed to create database. Check credentials in .env and that MySQL is running." >&2
    echo "[worktree-hook] You can create it manually with:" >&2
    echo "[worktree-hook]   mysql -u ${DB_USER} -e \"CREATE DATABASE \\\`${WORKTREE_DB}\\\`\"" >&2
    exit 1
fi
echo "[worktree-hook] Database created" >&2

# --- Migrate + seed so the schema is ready ---
echo "[worktree-hook] Running setup: ${SETUP_CMD} (may take a minute)..." >&2
if ! (cd "$WORKTREE_DIR" && eval "$SETUP_CMD" >&2); then
    echo "[worktree-hook] ERROR: setup command failed. Run it manually in the worktree." >&2
    exit 1
fi
echo "[worktree-hook] Database migrated + seeded" >&2

# --- Build frontend assets so the site serves fresh output ---
if [ -f "${WORKTREE_DIR}/package.json" ]; then
    echo "[worktree-hook] Running ${BUILD_CMD}..." >&2
    if ! (cd "$WORKTREE_DIR" && eval "$BUILD_CMD" >&2); then
        echo "[worktree-hook] WARNING: build failed. Build manually before viewing in browser." >&2
    else
        echo "[worktree-hook] Assets built" >&2
    fi
fi

# --- Link the worktree to Herd so it's accessible at <name>.test ---
if command -v herd >/dev/null 2>&1; then
    if (cd "$WORKTREE_DIR" && herd link "$NAME" >&2); then
        echo "[worktree-hook] Herd site: http://${NAME}.test" >&2
    else
        echo "[worktree-hook] WARNING: herd link failed" >&2
    fi
else
    echo "[worktree-hook] Herd not found on PATH, skipping link" >&2
fi

echo "[worktree-hook] Ready at ${WORKTREE_DIR}" >&2

# --- CRITICAL: only the worktree path goes to stdout ---
# Claude Code reads stdout to learn where the worktree lives; everything else
# above is intentionally sent to stderr so it never pollutes that contract.
echo "$WORKTREE_DIR"
