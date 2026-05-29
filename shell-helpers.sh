# ============================================================
# Claude Code worktree helpers (bash / zsh)
# ============================================================
# Convenience shell functions that pair with the WorktreeCreate hook in this
# repo. The hook provisions an isolated environment when a worktree is created;
# these wrap the everyday commands around it:
#
#   cw        Create + enter a Claude worktree (this is what fires the hook)
#   wt-list   List the Claude worktrees in the current repo
#   wt-clean  Tear a worktree down again — the inverse of the create hook
#             (removes the worktree, its branch, its database, and Herd link)
#
# They read the SAME configuration as worktree-create.sh, so a worktree the hook
# builds is torn down with matching branch/DB names:
#
#   CLAUDE_BASE            Base branch to fork from        (default: main)
#   WORKTREE_BRANCH_PREFIX Branch prefix, e.g. your name   (default: none -> branch == <name>)
#   WORKTREE_DB_PREFIX     Per-worktree DB name prefix     (default: wt_)
#
# Install: source this file from your ~/.zshrc or ~/.bashrc, e.g.
#   source ~/path/to/claude-laravel-worktree-hook/shell-helpers.sh
# ============================================================

# Spin up a Claude Code session in a fresh worktree. Running `claude -w` is what
# triggers the WorktreeCreate hook, so the agent lands in a ready-to-go env.
#
# Usage: cw <branch-slug> [base-branch]
# Examples:
#   cw keep-464-extend-cubby-simpleunitmapper
#   cw alice/keep-464-extend-cubby            # a matching prefix is tolerated
#   cw keep-465-child-work alice/keep-100     # fork from a custom base branch
cw() {
    local slug="$1"
    local base="${2:-${CLAUDE_BASE:-main}}"

    if [ -z "$slug" ]; then
        echo "Usage: cw <branch-slug> [base-branch]"
        return 1
    fi

    # Tolerate pasting a full "<prefix>/<slug>" branch name; the hook re-adds
    # the prefix, so strip it here to avoid doubling it up.
    if [ -n "${WORKTREE_BRANCH_PREFIX:-}" ]; then
        slug="${slug#${WORKTREE_BRANCH_PREFIX}/}"
    fi

    CLAUDE_BASE="$base" claude -w "$slug"
}

# List all Claude worktrees in the current repo.
wt-list() {
    git worktree list 2>/dev/null | grep '.claude/worktrees' || echo "No Claude worktrees"
}

# Read a single KEY's value from a .env file, stripping surrounding quotes.
# Mirrors how worktree-create.sh reads DB credentials.
_wt_env() {
    grep -E "^$2=" "$1" | head -n1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

# Remove a Claude worktree and all of its scaffolding (branch, DB, Herd link).
# This is the inverse of the create hook: same prefix conventions, so it deletes
# exactly what the hook made.
#
# Usage: wt-clean <worktree-name>
wt-clean() {
    local name="$1"
    if [ -z "$name" ]; then
        echo "Usage: wt-clean <worktree-name>"
        return 1
    fi

    local repo_root worktree_path db_prefix branch_prefix db_name branch
    repo_root=$(git rev-parse --show-toplevel) || return 1

    db_prefix="${WORKTREE_DB_PREFIX:-wt_}"
    branch_prefix="${WORKTREE_BRANCH_PREFIX:-}"
    db_name="${db_prefix}$(echo "$name" | tr '/-' '__')"
    worktree_path="$repo_root/.claude/worktrees/$name"

    if [ -n "$branch_prefix" ]; then
        branch="${branch_prefix}/${name}"
    else
        branch="$name"
    fi

    # Capture DB credentials from the worktree's .env BEFORE we delete it, so we
    # drop the database the same way the create hook connected to make it (not
    # everyone's MySQL is passwordless root).
    local env_file="$worktree_path/.env" db_host db_port db_user db_pass
    if [ -f "$env_file" ]; then
        db_host=$(_wt_env "$env_file" DB_HOST)
        db_port=$(_wt_env "$env_file" DB_PORT)
        db_user=$(_wt_env "$env_file" DB_USERNAME)
        db_pass=$(_wt_env "$env_file" DB_PASSWORD)
    fi
    db_host="${db_host:-127.0.0.1}"
    db_port="${db_port:-3306}"
    db_user="${db_user:-root}"

    # Unlink from Herd first (needs to happen while the directory still exists).
    if command -v herd >/dev/null 2>&1 && [ -d "$worktree_path" ]; then
        (cd "$worktree_path" && herd unlink >/dev/null 2>&1) || true
    fi

    # Remove the worktree and its branch.
    git -C "$repo_root" worktree remove --force "$worktree_path" 2>/dev/null
    git -C "$repo_root" branch -D "$branch" 2>/dev/null
    git -C "$repo_root" worktree prune

    # Drop the per-worktree database.
    if [ -n "$db_pass" ]; then
        mysql -h "$db_host" -P "$db_port" -u "$db_user" "-p${db_pass}" \
            -e "DROP DATABASE IF EXISTS \`${db_name}\`" 2>/dev/null
    else
        mysql -h "$db_host" -P "$db_port" -u "$db_user" \
            -e "DROP DATABASE IF EXISTS \`${db_name}\`" 2>/dev/null
    fi

    echo "Cleaned up ${name} (worktree, branch ${branch}, DB ${db_name}, Herd link)"
}
