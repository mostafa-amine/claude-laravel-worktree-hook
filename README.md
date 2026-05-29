# claude-laravel-worktree-hook

A [Claude Code](https://claude.com/claude-code) `WorktreeCreate` hook that gives
every git worktree its **own isolated Laravel environment** — separate database,
scoped Redis, cloned dependencies, built assets, and a live `*.test` URL.

Run several Claude Code agents in parallel on the same Laravel app without them
fighting over one shared database or cache.

## The problem

Claude Code can spin up a git worktree per task so multiple agents work in
parallel. But for a Laravel app, a bare worktree shares the **same** `.env`,
database, and Redis as everything else. Two agents running migrations or seeders
at once will corrupt each other's data, and neither gets a working local URL.

This hook fixes that: each worktree gets a fully provisioned, fully isolated
environment in one step.

## What it does

When Claude Code creates a worktree, the hook runs `worktree-create.sh`, which:

1. **Fetches** the latest base branch from `origin`.
2. **Creates** the git worktree and a new branch.
3. **Copies** gitignored config files (`.env`, `.env.local`, `.env.development`).
4. **Clones** `node_modules` and `vendor` via APFS copy-on-write (`cp -c`) —
   instant, with near-zero extra disk until files actually change.
5. **Rewrites** the worktree's `.env` to point at its own database and a unique
   `REDIS_PREFIX`, so caches and queues never collide.
6. **Creates** that database using the credentials already in `.env`.
7. **Migrates + seeds** to build the schema.
8. **Builds** frontend assets so the site renders immediately.
9. **Links** the worktree to [Laravel Herd](https://herd.laravel.com), browsable
   at `http://<name>.test`.

The script writes all progress to `stderr` and prints **only** the final
worktree path to `stdout` — that path is the contract Claude Code reads back.

## Requirements

- macOS (uses APFS `cp -c` cloning, BSD `sed -i ''`, and Herd). See
  [Linux notes](#linux-notes) to adapt.
- `bash`, `git`, `jq`
- A MySQL/MariaDB client (`mysql`) and a running server
- `php` with your Laravel app's tooling
- Optional: [Laravel Herd](https://herd.laravel.com) for the `*.test` URL

## Install

From the root of your Laravel project:

```bash
# 1. Copy the hooks into your project
mkdir -p .claude/hooks
curl -o .claude/hooks/worktree-create.sh \
  https://raw.githubusercontent.com/mostafa-amine/claude-laravel-worktree-hook/main/.claude/hooks/worktree-create.sh
curl -o .claude/hooks/verify.sh \
  https://raw.githubusercontent.com/mostafa-amine/claude-laravel-worktree-hook/main/.claude/hooks/verify.sh
chmod +x .claude/hooks/*.sh
```

Or just clone this repo and copy the `.claude/hooks/` directory into your project.

Then register the hook. Merge the contents of
[`.claude/settings.json.example`](.claude/settings.json.example) into your
project's `.claude/settings.json` (or `.claude/settings.local.json`):

```json
{
  "hooks": {
    "WorktreeCreate": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/worktree-create.sh",
            "timeout": 300
          }
        ]
      }
    ]
  }
}
```

## Usage

Ask Claude Code to create a worktree (for example, via its worktree workflow or
the `EnterWorktree` action). The hook runs automatically and, when it finishes,
the agent is working in a ready-to-go environment at `.claude/worktrees/<name>`
with its own database and a live URL at `http://<name>.test`.

## Configuration

Every setting is an optional environment variable with a sensible default:

| Variable | Default | Description |
| --- | --- | --- |
| `CLAUDE_BASE` | `main` | Base branch to fork the worktree from. |
| `WORKTREE_BRANCH_PREFIX` | _(none)_ | Optional branch prefix. Set to e.g. `alice` to get `alice/<name>` branches. |
| `WORKTREE_DB_PREFIX` | `wt_` | Prefix for the per-worktree database name. A worktree named `my-feature` gets DB `wt_my_feature`. |
| `WORKTREE_SETUP_CMD` | `php artisan migrate --force --seed` | Command run to build the schema. Override with your own (e.g. `php artisan migrate:fresh --seed`). |
| `WORKTREE_BUILD_CMD` | `npm run build` | Asset build command. Use `pnpm run build`, `yarn build`, etc. as needed. |

Set these in your shell profile or the hook's environment, e.g.:

```bash
export WORKTREE_DB_PREFIX="myapp_"
export WORKTREE_BUILD_CMD="pnpm run build"
```

## Bonus: the verify hook

`verify.sh` is an optional `Stop` hook that runs
[Pint](https://laravel.com/docs/pint) (auto-fixing style on changed files) and
[PHPStan](https://phpstan.org) (static analysis) every time Claude Code finishes
a turn. If either reports a problem it exits `2`, which — combined with
`asyncRewake` in the settings — wakes the model with the output so it can fix the
issues before stopping. It's wired up in the example settings alongside the
worktree hook; drop it if you don't want it.

## Bonus: shell helpers (`cw`, `wt-list`, `wt-clean`)

[`shell-helpers.sh`](shell-helpers.sh) is a small set of optional shell
functions that wrap the everyday commands around the hook. They read the **same**
configuration (`CLAUDE_BASE`, `WORKTREE_BRANCH_PREFIX`, `WORKTREE_DB_PREFIX`), so
a worktree the hook builds is torn down with matching branch and database names.

| Function | What it does |
| --- | --- |
| `cw <slug> [base]` | Creates and enters a Claude worktree. Running `claude -w` is what fires the `WorktreeCreate` hook, so the agent lands directly in a provisioned environment. Forks from `CLAUDE_BASE` (or `main`) unless you pass a base branch. |
| `wt-list` | Lists the Claude worktrees in the current repo. |
| `wt-clean <name>` | The inverse of the create hook: removes the worktree, deletes its branch, drops its database, and unlinks it from Herd. It reads DB credentials from the worktree's `.env` before deleting it, so it works even when MySQL isn't passwordless `root`. |

Source the file from your `~/.zshrc` or `~/.bashrc` (works in both shells):

```bash
# clone this repo somewhere, then:
source ~/path/to/claude-laravel-worktree-hook/shell-helpers.sh
```

Typical loop:

```bash
cw keep-464-extend-cubby        # create + enter the worktree (hook provisions it)
# ... let the agent work, open a PR ...
wt-clean keep-464-extend-cubby  # tear it all back down
```

## Linux notes

The script targets macOS but adapts easily:

- **Dependency cloning:** `cp -c` (APFS copy-on-write) won't exist. Either drop
  the `-c` flag for a plain copy, or use `cp --reflink=auto` on a CoW filesystem
  like Btrfs/XFS.
- **In-place sed:** replace `sed -i ''` with `sed -i` (GNU sed takes no backup
  suffix argument).
- **Herd:** the Herd step is guarded by `command -v herd`, so it's skipped
  automatically when Herd isn't installed. Use [Valet](https://laravel.com/docs/valet)
  or your own dev server instead.

## How the stdin/stdout contract works

Claude Code sends the hook a JSON object on `stdin` whose `.name` field is the
requested worktree name. The hook must print the absolute path of the created
worktree as the **only** line on `stdout`. This script keeps that contract clean
by sending every status message to `stderr`.

## License

[MIT](LICENSE)
