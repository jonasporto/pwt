# pwt - Power Worktrees

**A powerful Git worktree workflow for today's multi-project development.**

[![Tests](https://github.com/jonasporto/pwt/actions/workflows/test.yml/badge.svg)](https://github.com/jonasporto/pwt/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/version-0.4.1-green.svg)](CHANGELOG.md)

**[Website](https://jonasporto.github.io/pwt/)** ·
[Docs](https://jonasporto.github.io/pwt/docs/) ·
[Blog](https://jonasporto.github.io/pwt/blog/)

## Demos

Quick start: `pwt create` allocates a port, runs the setup hook, copies `.env`:

![Quick Start](examples/gifs/01-quickstart.gif)

`pwt use`: one stable path for your editor, branches swap underneath:

![Use Symlink](examples/gifs/02-use-symlink.gif)

`pwt ports`: every project on the machine, one registry:

![Ports](examples/gifs/03-ports.gif)

`pwt jobs`: background work with an exit you can wait on:

![Jobs Wait](examples/gifs/04-jobs-wait.gif)

[Watch the full overview (mp4)](examples/videos/00-overview.mp4), or see
them play as video on the [website](https://jonasporto.github.io/pwt/).
Tapes and how to re-record: `examples/README.md`.

---

✅ Work in parallel: multiple projects, or parallel changes within the same project

✅ One stable workflow: keep one editor open, swap branches underneath it

✅ No local conflicts: automatic per-worktree ports, predictable dev servers

✅ Project-aware automation: run setup, servers, and custom commands via Pwtfile

✅ Built on Git worktrees: clones when isolation is required

---

## When pwt beats raw `git worktree`

| You are hitting | pwt answer |
|-----------------|------------|
| "Port already in use" running dev servers on two branches | A stable port per worktree (`$PWT_PORT`), servers started with it |
| Several agents/people on the same repo, branches switching underneath | One isolated worktree each, jump with `pwt <worktree>` |
| Fresh checkout fails until `.env`/deps/symlinks are hand-copied | `setup()` hook runs on every create/adopt (Pwtfile) |
| Scripts sleep-polling for a server or job | `pwt server wait --log-contains`, `pwt jobs wait` (exit 5 on timeout) |
| Starting a server hangs the agent's shell | `pwt server --bg` daemonizes; `pwt jobs list --porcelain` tracks it |
| Parsing human-formatted CLI output | `--porcelain`/`--json` everywhere + a stable exit-code contract |
| Browser tests need one URL while the target branch changes | `pwt gateway` routes a stable URL to any worktree |
| Ten worktrees, each with a dev server eating memory | `pwt router` keeps a port open per worktree, starts the server on the first request, stops it when idle |
| Several projects on one machine keep claiming the same port | Ports are allocated machine-wide; `pwt ports` shows every allocation and flags conflicts |

A one-off second checkout with no server and no setup? Raw `git worktree
add` is fine; pwt earns its keep when the lifecycle around the worktree
(ports, setup, servers, jobs) is the problem.

---

## One setup, every agent

Claude Code, Codex, Cursor and the rest each create worktrees their own way,
and each has its own answer for the setup problem: `.worktreeinclude` here, a
`WorktreeCreate` hook there, nothing at all in most. Define it once in a
Pwtfile and every tool lands on the same ready checkout, with its own port,
its own database and its own generated config.

| Without pwt | With pwt |
|---|---|
| Setup defined per tool, in four formats that drift | One `Pwtfile`, versioned in the repository |
| Each tool's port logic (or none), colliding across projects | Machine-wide allocation; `pwt ports` shows who owns what |
| No inventory of what agents created | `pwt list`, `pwt ports`, `pwt jobs`, whoever created it |
| A tool that creates worktrees its own way is a dead end | `pwt adopt` registers it afterwards: port, metadata, setup |

Three ways to make an agent use it, strongest last:

```bash
# 1. Instruct: in CLAUDE.md / AGENTS.md of the project
#    "worktrees are created with `pwt create`, never `git worktree add`"

# 2. Enforce (Claude Code): .claude/settings.json
#    { "permissions": { "deny": ["Bash(git worktree add *)"] } }

# 3. Adopt whatever arrives by any other path
pwt adopt          # inside the worktree someone else created
pwt adopt --all    # every unregistered worktree in the directory
```

---

## Install

### Homebrew

```bash
brew install jonasporto/pwt/pwt
```

### npm

```bash
npm i -g @jonasporto/pwt
```

### npx (without installing)

```bash
npx @jonasporto/pwt --help
```

### bun

```bash
bun add -g @jonasporto/pwt
```

### bunx (without installing)

```bash
bunx @jonasporto/pwt --help
```

### curl

```bash
curl -fsSL https://raw.githubusercontent.com/jonasporto/pwt/main/install.sh | bash
```

**Dependencies:** `git` (required). `fzf`, `lsof` (optional but highly recommended; on Linux `ss` or `fuser` stand in for `lsof`). `node` for `pwt gateway` and `pwt router`. `perl` is optional: background jobs and daemons fall back to a subshell plus `setsid` when it is absent. `jq` is only needed once, to convert state written before schema v2.

See [INSTALL.md](INSTALL.md) for shell setup and troubleshooting.

---

## Quick Start

```bash
cd ~/projects/myapp
pwt init                        # Initialize project
pwt add feat/user-auth          # Create worktree from branch
pwt feat/user-auth              # Jump to a worktree
pwt server --bg                 # Start its dev server, detached
pwt server wait                 # Block until it actually answers
pwt list                        # List worktrees with git status
```

### Custom commands (Pwtfile)

Any function in the project's `Pwtfile` becomes a `pwt` command:

```bash
pwt editor                      # Open editor in current worktree
pwt build                       # Run build command
pwt server                      # Start dev server (auto port allocation)
pwt test --bg                   # Any Pwtfile command, daemonized
```

---

## Ports

Every worktree gets a port at creation, recorded in pwt's state. Allocation
is machine-wide: a new worktree never takes a port another project already
owns, whether or not that project's server happens to be running.

```bash
pwt ports            # every allocation, every project, conflicts flagged
pwt ports --json     # same, machine-readable
pwt port TICKET-123  # just the number, for scripts
pwt fix-port <wt>    # move a worktree off a port that is taken or claimed twice
```

A port held by a system daemon rather than a dev server shows as `system`,
not `listening`: on macOS, AirPlay Receiver binds 5000 and 7000, which is
where Flask, Rails and most base-port conventions start.

`$PWT_PORT` carries the number into `Pwtfile` hooks, so servers and generated
config never hard-code it.

### Names: one cookie jar per worktree

Browsers keep cookies per host, not per port (RFC 6265 §8.5), so
`localhost:5001` and `localhost:5002` share one session: signing in as
another user in one worktree signs every other worktree in as that user.
Names mode gives each worktree its own loopback host, on the same port,
with no proxy and nothing to install:

```bash
pwt config url_provider names     # the project's default (ports is the default)
pwt server feat-x --names         # or for one run only (info, servers and
                                  # wake show the names URL while it runs)
# Open http://feat-x.myapp.localhost:5012
```

- `*.localhost` resolves to loopback in browsers and on macOS and Linux
  (RFC 6761 §6.3); the server keeps binding `$PWT_PORT`.
- `$PWT_HOST` and `$PWT_URL` carry the name into `Pwtfile` hooks; `pwt info`
  and `pwt servers --json` show the `url`. The main app (`@`) is
  `myapp.localhost`. Names are slugged (lowercase, `[a-z0-9-]`); a label
  longer than 63 characters keeps 56 plus a stable hash.
- The app must accept the host. Two labels (`feat-x.myapp.localhost`) are
  more than many frameworks allow by default: Rails' development hosts
  take one label before `.localhost` (`config.hosts << ".myapp.localhost"`),
  Vite needs `server.allowedHosts`. Pass `$PWT_URL` to the app wherever it
  builds absolute links (mailers, OAuth redirect origins).
- Vite answers "Blocked request. This host is not allowed" for a name it
  was not told about. Allow the whole zone in `vite.config`
  (`server: { allowedHosts: [".localhost"] }`), or, without touching the
  config, export `__VITE_ADDITIONAL_SERVER_ALLOWED_HOSTS=.localhost` in the
  Pwtfile's `server()` before starting Vite: Vite 6 and later append that
  one value to `allowedHosts` (it has no effect when `allowedHosts` is
  `true`). A leading dot allows every subdomain.
- An open port is not a working page when the app refuses the host: a
  `READY_PATH=/up` line in the Pwtfile makes ready mean that page answering
  with the worktree's host. A 4xx fails the boot with the status and the
  host (`pwt wake --wait`, `pwt server wait`, the router's boot page), so a
  missing allowed host shows up at boot, not as a 403 in the browser.
- Only host-only cookies are isolated: a cookie set with
  `Domain=myapp.localhost` still reaches every worktree.
- The names follow the router's `template` and `domain`
  (`pwt router config`). With router host routing on, `$PWT_URL` goes
  through the router instead (see [Router](#router-wake-on-request-stop-when-idle)).

---

## Multi-Project

```bash
# See all configured projects
pwt project

# Jump to a worktree in another project
pwt backend security-patch

# Quick switch to another project's main
pwt backend

# Run commands in any project
pwt backend build
pwt backend server
```

A project named after a builtin command (`ports`, `jobs`, ...) resolves to
the command, with a stderr warning. Reach the project through its alias or
`pwt --project <name>`; set an alias with `pwt project alias <name> <short>`.

---

## Pwtfile

Project-specific hooks.
Think *Makefile*, but for worktree lifecycle.

`pwt` core stays project-agnostic: it manages worktrees, metadata, port
allocation, navigation, background job bookkeeping, and delegation. Project
details such as dependency installation, databases, asset watchers, queues,
tests, and cleanup commands belong in the Pwtfile.

```bash
# Pwtfile
PORT_BASE=5001

setup() {
    pwtfile_copy ".env.local"
    pwtfile_symlink ".cache"
    # ignore generated files repo-locally (.git/info/exclude: never
    # committed, one call covers every worktree of the repo)
    pwtfile_git_exclude "pnpm-lock.yaml" "pnpm-workspace.yaml"
    ./scripts/setup
}

server() {
    # remove --kill-server delegates here meaning "stop and return"
    if [ "${PWT_KILL_TARGET:-}" = "server" ]; then
        pwtfile_stop_jobs server    # this worktree's jobs only
        return 0
    fi
    case "${1:-start}" in
        start) exec env PORT="$PWT_PORT" ./scripts/dev ;;
        stop) ./scripts/dev-stop ;;
    esac
}

# Runs as part of `pwt doctor`: pwt checks the machine and the worktree
# layout, the project checks whatever "healthy" means for its own stack.
doctor() {
    [ -d node_modules ] || echo "⚠ dependencies not installed"
    [ -s .npmrc ] || echo "⚠ .npmrc is empty (registry auth missing)"
}
```

Command params are available as `$1`, `$2`, etc. and as raw `$PWT_ARGS`.
Remove cleanup can delegate to any Pwtfile command with `--kill-<command>`;
for example, `pwt remove FEATURE --kill-worker` calls `worker --kill`.

A project can also own its branch-naming convention with a `branch_name()`
hook: it receives the worktree name and description and prints the branch to
create (`--branch` always wins, and returning nothing falls back to pwt's
default). See `examples/Pwtfile.reference` for the full semantics.

A version manager that switches on a shell hook (`mise activate`, direnv,
nvm, chruby) never fires in the subshell pwt runs commands in, so a command
gets the tools of wherever pwt was called from. An `environment()` hook
prints shell assignments for the worktree it runs in, and pwt applies them
before `pwt run`, `for-each` and every Pwtfile command (setup on create,
`server`, background jobs):

```bash
# In ~/.pwt/Pwtfile (every project) or the project's Pwtfile
environment() {
    mise env -s bash          # or: direnv export bash
}
```

The global Pwtfile's assignments come first and the project's last, so the
project wins. A failing `environment()` warns and the command runs without
it. `pwt environment [worktree]` prints the same lines for anything that runs
outside pwt: `eval "$(pwt environment)"` in a script, or an agent's shell
that sources an env file.

Pwtfile commands can be called with progressively less context:

```bash
pwt <project> <worktree> <command> [args...]  # From anywhere
pwt <worktree> <command> [args...]            # From inside the project
pwt <command> [args...]                       # From inside the worktree
```

### Boot progress

Every `pwt server` boot writes one JSON line per step to
`~/.pwt/state/<project>/<worktree>.boot.jsonl`: pwt's own steps (`boot`,
`spawn`, `environment`, `listen`) plus whatever `server()` wraps in
`pwt_step`. The last successful boot is kept as `<worktree>.boot.prev.jsonl`,
which is what wait estimates are computed from.

```bash
server() {
    pwt_step deps bundle install
    pwt_step assets --skip "built on setup"
    exec bin/rails server -p "$PWT_PORT"
}
```

```bash
pwt server feat-x --bg --progress json
# {"ts":"...","ts_ms":...,"project":"app","worktree":"feat-x","boot_id":"...","step":"deps","state":"done","duration_ms":812,"detail":""}
# ...
# {"ts":"...","step":"boot","state":"done","duration_ms":4210,"detail":""}
```

With `--bg --progress json`, stdout carries only those lines (human output
goes to stderr) and pwt exits when the boot ends: 0 listening, 1 failed,
5 timed out. A `state` is `start`, `done`, `fail` or `skip`; `boot_id` is
the same on every line of one boot.

**Variables:** `$PWT_PORT`, `$PWT_WORKTREE`, `$PWT_WORKTREE_PATH`,
`$PWT_BRANCH`, `$PWT_TICKET`, `$PWT_PROJECT`, `$PWT_ARGS`, `$MAIN_APP`;
`$PWT_AGENT=1` when running under `--no-input`. Also always defined (empty
when they do not apply), so `set -u` Pwtfiles are safe:

| Variable | Value |
|----------|-------|
| `$PWT_PUBLIC_PORT` | The stable port `pwt router` serves this worktree on (`$PWT_PORT` + `port_offset`) |
| `$PWT_PUBLIC_URL` | `http://localhost:$PWT_PUBLIC_PORT` |
| `$PWT_BOOT_FILE` | The progress file of the server boot in progress |
| `$PWT_CHANGED_FILES` | In `repoint()`: changed paths, one per line |
| `$PWT_PREVIOUS_COMMIT` | In `repoint()`: the commit the worktree was on |
| `$PWT_HOST`, `$PWT_URL`, `$PWT_HOSTS`, `$PWT_DOMAIN`, `$PWT_HOST_<ALIAS>` | Host names; filled with `pwt router config host_routing true` (`$PWT_URL` through the router) or in [names mode](#names-one-cookie-jar-per-worktree) (`$PWT_URL` on the worktree's own port) |
| `$PWT_URL_PROVIDER` | `names` for one run (`pwt server --names`), else empty |

Run `pwt help pwtfile` for full syntax.

---

## Shell Integration

```bash
# Add to ~/.zshrc or ~/.bashrc
eval "$(pwt shell-init zsh)"
```

Enables `pwt cd`, `pwt cd @`, `pwt cd -`, and tab completion.

`pwt cd` takes a worktree name, a branch name, `@` (main), `@there` or
`-` (previous), then falls back to a name/description search.

`@there` is for the moment git refuses a checkout:

```bash
$ git checkout feature/login
fatal: 'feature/login' is already checked out at '/path/to/app-worktrees/login'
$ pwt @there      # and you are in app-worktrees/login
```

The wrapper reads the previous command line from the shell's history
and resolves the branch named there to its worktree (main included).
Nothing to copy or retype. Newer git words the refusal as "is already
used by worktree at"; same moment, same answer. Without the shell
integration, `@there` has no previous line to read and says so.

---

## Everyday Commands

| Command | Description |
|---------|-------------|
| `init` | Initialize project in current repo |
| `create <name> [base] [desc]` | Create worktree: port, metadata, setup hook (`add` is an alias) |
| `track <remote-branch>` | Create worktree tracking an existing remote branch |
| `adopt [path]` | Register an existing worktree and run setup |
| `list` | List worktrees with git status (`--dirty`, `--porcelain`) |
| `cd <worktree>` | Navigate to worktree (`@` main, `-` previous, `--select`) |
| `use <worktree>` | Point the stable `current` symlink at a worktree |
| `project` | List all configured projects |
| `<worktree>` | Navigate to worktree inside the current project (any unique fragment matches: `pwt 1234` finds `TICKET-1234-fix-login`) |
| `<project> <worktree>` | Jump to worktree in another project |
| `run <worktree> <cmd>` | Run a command inside that worktree |
| `environment [worktree]` | Print the worktree's `environment()` assignments (`eval "$(pwt environment)"`) |
| `for-each <cmd>` | Run a command in the main checkout and every worktree |
| `editor` | Open editor in current worktree |
| `server` | Start dev server (from Pwtfile) |
| `server wait [worktree]` | Block until the server is ready (`--log-contains`, `--timeout`) |
| `server <wt> --bg --progress json` | Start and stream the boot steps until the server listens |
| `jobs wait <id\|worktree>` | Block until a background job finishes (`--timeout`) |
| `gateway` | Stable project URL that routes to a worktree server |
| `servers` | Show active servers, gateway target, and background jobs (`--json`) |
| `servers stop <worktree>` | Stop a worktree's background server (`--idle`: refuse while busy) |
| `router` | Stable public port per worktree: wake on request, idle stop, server cap |
| `repoint <worktree> <ref>` | Move a worktree to another commit, detached, keeping its port and caches |
| `logs [worktree]` | Show background job logs (`-f` to follow) |
| `ports` | Machine-wide port registry: every allocation, every project, conflicts flagged |
| `meta set <wt> <key> <val>` | Free-form worktree metadata (what dashboards read) |
| `doctor` | Check machine, project layout, and the Pwtfile's own `doctor()` hook |
| `self` | List installed pwt versions / switch active (`self use <target>`) |
| `remove <worktree>` | Remove worktree (`--with-branch`, `--kill-port`, `--discard`); refuses what would be lost, backs up the rest first |
| `auto-remove [target]` | Bulk-remove merged worktrees (dry-run by default, `--execute`) |
| `restore [backup] [wt]` | Recover uncommitted work that `remove` backed up to trash |
| `patch apply [wt] <file\|->` | Land a mailbox (`git am -3`) or a diff on a worktree; refuses when unsafe, aborts on conflict (`--json`, `--repair`) |
| `patch export [wt] [-o file]` | Write the worktree's own commits as a mailbox (`--base <ref>`) |
| `state --json` | Versioned JSON snapshot of all pwt state (projects, worktrees, jobs) |

---

## Existing Remote Branches

Use `track` when you want to edit an existing remote branch directly without applying your configured `branch_prefix`:

```bash
pwt track origin/team/PROJ-1234
```

This creates a worktree named `PROJ-1234`, a local branch named `team/PROJ-1234`, configures tracking to `origin/team/PROJ-1234`, allocates metadata/port, and runs normal setup hooks.

Override the worktree name when the branch does not contain a clear ticket:

```bash
pwt track origin/team/fix-login-flow --name login-flow
```

Equivalent explicit `create` form:

```bash
pwt create PROJ-1234 --branch team/PROJ-1234 --from origin/team/PROJ-1234
```

A worktree pinned to an exact commit, with no branch at all, is
`--detach`:

```bash
pwt create review-1 3f2a9c1 --detach
```

`<name>` only names the worktree; a ref this clone lacks is fetched by
name. To move such a worktree to another commit later without redoing its
setup, see [Repoint](#repoint). `create` makes the new worktree current;
`--no-use` leaves the current one alone (service slots, scripts).

If a worktree was already created with raw Git, adopt it into pwt:

```bash
pwt adopt /path/to/worktree
# or, from inside it
pwt setup
```

Adopted worktrees can live outside the configured `worktrees_dir`. pwt records
their real path in metadata, allocates a port, runs normal setup hooks, and then
includes them in `pwt list`, `pwt list --names`, `pwt cd`, `pwt use`,
`pwt current`, and `pwt info`.

---

## Stable Gateway

Each worktree keeps its own allocated port, but you can also run one stable
project-scoped gateway URL and switch which worktree it targets:

```bash
pwt gateway up --port 5999 --host localhost
pwt gateway use PROJ-1234
open "$(pwt gateway url)"
```

`pwt gateway up` runs a small local proxy daemon for the current project.
`pwt gateway use <worktree>` points new connections at that worktree's
allocated server port. If the target port is not listening and the project
Pwtfile defines `server()`, pwt starts it with `pwt server <worktree> --bg`
before switching the gateway.

The public gateway URL defaults to `localhost` so browser cookies and sessions
are shared with direct local app URLs such as `http://localhost:5001`. Set
`gateway_host` or pass `--host` when a project should use another loopback
hostname or IP:

```bash
pwt config gateway_host 127.0.0.1
pwt gateway up --port 5999 --host app.localhost
```

Custom hosts must resolve to loopback and may need to be allowed by the app's
development host configuration. The proxy still binds to loopback only.

Gateways are scoped by project:

```bash
pwt gateway down          # current project
pwt backend gateway down  # explicit project/alias from anywhere
```

Use `pwt servers` to see the gateway, current target, running server jobs, and
active ports. Add `--all` to include stopped worktrees. `pwt servers --json`
adds, per worktree, its public router port and URL, the last request the
router saw, requests in flight, and a boot summary
(`{"state":"done","duration_ms":4210,"last_good_ms":4210}`).
`pwt servers stop <worktree>` stops its background server.

---

## Router: wake on request, stop when idle

The gateway gives a project one URL. The router gives every worktree of every
project its own stable port, and owns that port while the server sleeps:

```bash
pwt router up
pwt router routes          # PUBLIC  PROJECT  WORKTREE  PORT
open "$(pwt router url feat-x)"   # http://localhost:15012
```

The public port is the worktree's pwt port plus `port_offset` (default 10000:
5012 becomes 15012). The server keeps binding `$PWT_PORT`; the router
forwards to it, HTTP and WebSocket, with `X-Forwarded-For/Host/Proto/Port`.

- **Wake.** A request to a stopped server runs `pwt server <wt> --bg`. A
  browser gets a page that shows the boot steps live, each with the time it
  took last boot, and reloads the original URL when the server listens. Other
  clients are held up to `hold_seconds` (30), then get 503 with
  `Retry-After`. A boot that fails, or passes `boot_timeout` (120 s), shows
  the error and the job log tail (`expose_logs false` hides the log).
- **Idle stop.** A server no request reached through the router for
  `idle_minutes` (30) is stopped with `pwt servers stop --idle`, which refuses
  while a request or websocket is in flight or another pwt job runs for that
  worktree. Only servers that got router traffic are stopped: one an agent
  uses directly on `$PWT_PORT` is left alone.
- **Cap.** `max_servers` (0 = no cap) bounds the running pwt servers on the
  machine. A `pwt server --bg` over the cap, including a wake, first stops
  the least recently used idle server, and exits 4 when every one is busy.
  The main app (`@`) is never counted nor stopped.

- **Sleep and wake.** `pwt sleep <wt>` stops a worktree's whole dev set
  (the server job and everything its `server()` started: web, watchers,
  workers); `pwt sleep --idle` does what the router does on its own, now.
  `pwt wake <wt> --wait` starts it and returns when it listens, for scripts
  and agents. `pwt servers --json` gives each worktree's `url`, its
  `state` (`awake`, `booting`, `asleep`) and the `wake` command.
- **Visible to machines.** A request that finds no server answers 503 with
  `X-Pwt-State: booting` (or `failed`), `Retry-After`, and the command that
  waits for it in the body; the browser gets the boot page.
- **Adaptive idle.** `pwt router config idle_boot_factor 60` makes each
  worktree's idle window 60 × its last good boot time, held between
  `idle_floor_minutes` (2) and `idle_minutes` (30): a server back in 3 s
  may sleep after 3 minutes, one that takes 40 s to boot keeps 30. A
  project sets its own floor and ceiling in the Pwtfile with
  `IDLE_FLOOR_MINUTES=` and `IDLE_MAX_MINUTES=` lines. `0` (the default)
  keeps the fixed `idle_minutes`. `pwt servers --json` shows each
  `idle_seconds`.
- **Only a navigation.** `pwt router config wake_on navigate` makes only a
  page the person opens (Fetch Metadata `Sec-Fetch-Mode: navigate`, or a
  GET that accepts HTML) wake a server and keep it awake. A tab left open
  keeps reconnecting its websocket and polling; with `navigate` that alone
  no longer holds the dev set in memory, and it gets 503 with
  `X-Pwt-State: asleep` and the wake command instead of waking it. Agents
  use `pwt wake <wt> --wait`. `any` (the default) keeps every request
  counting.
- **Veto.** `pwt router config sleep_veto '<command>'` is asked before any
  sleep (idle stop, cap eviction, `pwt sleep`). It runs with
  `PWT_PROJECT`, `PWT_WORKTREE`, `PWT_WORKTREE_PATH` and `PWT_PORT`; a
  non-zero exit keeps the server awake, and its last line is the reason
  pwt prints. That is where a test run, an agent's lock or anything else
  that knows a server is in use plugs in. `--force` skips it.

```bash
pwt router config max_servers 2
pwt router config idle_minutes 15
pwt router config                # every setting with its value
pwt router status --json
pwt router up --foreground       # attached, for systemd or a container
```

### Worktree aliases

A worktree can answer to more names than `<worktree>.<project>`: its
branch, its ticket key, its pull request. The rules are the project's, in
its Pwtfile; pwt knows no tracker and no forge:

```bash
# Pwtfile
ALIASES=branch,ticket,pr                 # which kinds (none unless listed)
TICKET_PATTERN='[A-Z][A-Z0-9]+-[0-9]+'   # your ticket key, found in the branch
pr_lookup() {                            # optional forge adapter (default: gh)
    gh pr list --head "$PWT_BRANCH" --state open --json number --jq '.[].number'
}
aliases() { echo "demo"; }               # optional: any other names for $PWT_WORKTREE
```

```bash
pwt router aliases --refresh   # ask the forge for open PRs, keep them as pr-<N>
# feature-cart.myapp.localhost   myapp/cart-wt
# abc-123.myapp.localhost        myapp/cart-wt
# pr-1591.myapp.localhost        myapp/cart-wt
```

- Listing routes never calls a forge: PR numbers are kept in the
  worktree's metadata by `--refresh`, keyed by branch, so a rebase keeps
  them. A lookup that fails keeps the last numbers and says why.
- A worktree's own host always wins over another worktree's alias. A
  name two worktrees claim (one ticket, two branches) routes to neither:
  it answers `300` with `X-Pwt-State: ambiguous` and a link to each.
- Aliases are routed by the router with `host_routing` on; in names mode
  they are added to `$PWT_HOSTS`, so the app can allow them.
- Hostnames follow `worktree_alias_template` (`{alias}.{project}`).

### Discovery: a name before its worktree exists

With host routing on, a name no worktree answers to yet is resolved by the
project's rules to the branches that could serve it:

| Name | Resolved by |
|------|-------------|
| `pr-1591.myapp.localhost` | `pr_branch()` in the Pwtfile (`$PWT_PR`), else `gh pr view` |
| `abc-123.myapp.localhost` | `TICKET_PATTERN` matches: `ticket_branches()` (`$PWT_TICKET`), else the branches on `origin` that hold the key |
| `feature-cart.myapp.localhost` | the branch on `origin` whose slug is the name |

```bash
pwt router resolve abc-123.myapp.localhost   # branches, and their worktrees
pwt router discover abc-123.myapp.localhost --create fix/ABC-123-cart
```

- One branch with a worktree: the router redirects to that worktree's
  own host, which wakes it as usual.
- One branch without a worktree: what happens is the Pwtfile's
  `DISCOVERY_CREATE`. `off` (the default) shows the branch and the command
  that creates it. `confirm` shows a button (posted back from the same
  page, with the router's token). `auto` creates it, runs setup and the
  server, and shows progress until the app answers, but only on a
  navigation the person made (`Sec-Fetch-Site: none` or same-origin): a
  page on another site cannot make your machine check out and run a branch.
- Several branches (one ticket, two PRs): `300` with
  `X-Pwt-State: ambiguous` and the choices. Nothing found: `404` with
  `X-Pwt-State: undiscovered` and what was tried.
- New worktrees are never made current.

### Registered names: other tools behind the router

A tool that runs something per change (a review app, an agent runner)
can put it behind the router by name instead of owning ports and a proxy:

```bash
pwt router register chg-42.myapp --port auto --start 'bin/serve' --cwd /path/to/copy --json
# {"name":"chg-42.myapp","host":"chg-42.myapp.localhost","port":6400,
#  "url":"http://chg-42.myapp.localhost:7600","start":"bin/serve"}
pwt router open chg-42.myapp --print   # the URL ("see it running")
pwt router wake chg-42.myapp --wait    # start it now; --start gets $PORT
pwt router sleep chg-42.myapp
pwt router unregister chg-42.myapp     # when the change is gone
pwt router touch chg-42.myapp          # used without the router: idle clock starts
```

The first request starts `--start` (`sh -c`, in `--cwd`, with `PORT`), and
idle stop, the server cap and `sleep_veto` treat it like any worktree's
server. Without `--start` the tool runs it itself on the port it got.

`--socket /abs/path.sock` instead of `--port` serves the name on a unix
socket: `--start` gets `$SOCKET`, nothing else on the machine can take the
address, and a socket file a dead process left behind is removed before
the next start. Ports stay the default, since browsers, agents and test
runners talk to ports.

Idle stop only counts traffic through the router, so a name started with
`wake` or `open` and never visited would run forever. `--idle-from start`
starts its idle clock when it starts, and `pwt router touch <name|worktree>`
counts as a request for anything used straight on its port (an agent's
test run, a tool that knows it is in use). The default, `request`, keeps
today's rule: only router traffic.

TLS stays outside pwt: put a TLS proxy or tunnel in front of a public port.
Routing by host name on the router's own port (`<worktree>.<project>.localhost`,
with extra names from a Pwtfile `hosts()` function) is available behind
`pwt router config host_routing true`; run `pwt router help` for its settings.

### Remote mode: branch previews on a server

The router can serve worktrees on a server (a VPS with a wildcard name,
`*.preview.example.com`) behind a TLS proxy that authenticates people. pwt
does no TLS and no authentication itself; `remote` only makes the router
safe to put behind them. It is off by default, and nothing changes on a
laptop.

```bash
pwt router config domain preview.example.com
pwt router config host_routing true
pwt router config scheme https          # $PWT_URL says https (default port)
pwt router config trusted_proxies 127.0.0.1   # the proxy runs on this host
pwt router config remote true
pwt router up --foreground              # under systemd
```

With `remote true`:

- A `listen` address outside loopback is refused until `trusted_proxies`
  names the proxy; the router will not start with one either.
- `X-Forwarded-*` headers count only from `trusted_proxies` (IPs or IPv4
  CIDRs). From anyone else they are replaced, so a client cannot claim
  `X-Forwarded-Proto: https` or another address.
- Failure pages never show log tails or step details (as if `expose_logs`
  were false), and the status page answers only on the machine itself.
- A Pwtfile's `DISCOVERY_CREATE=auto` acts as `confirm`: every visitor is
  someone else, and nobody should check out and run a branch by visiting a
  link.
- `GET /__pwt/health` on the router port answers 200 for a load balancer
  (in any mode).

In front, one of:

- **Caddy with a wildcard certificate (DNS-01).** On-demand TLS issues one
  certificate per branch name and runs into rate limits; a wildcard
  certificate needs a DNS provider module (`caddy-dns/<provider>`).

  ```text
  *.preview.example.com {
      tls {
          dns <provider> {env.DNS_API_TOKEN}
      }
      # Your auth service's forward-auth endpoint (this one is Authelia's)
      forward_auth 127.0.0.1:9091 {
          uri /api/authz/forward-auth
          copy_headers Remote-User Remote-Email
      }
      reverse_proxy 127.0.0.1:7600
  }
  ```

- **A Cloudflare Tunnel** with a wildcard public hostname pointed at
  `http://127.0.0.1:7600` and Cloudflare Access in front; the tunnel
  connects from the server, so no port is open to the internet.

Whatever authenticates (Authelia, oauth2-proxy, Access) sits in front:
pwt never sees a password. Branch code runs with the server's secrets, so
run the router as a user that has only what previews need (or inside a
container), and keep `max_servers` set: every visitor can wake a server.

---

## Repoint

A worktree whose setup is expensive (dependencies, a database, warm caches)
can move to another commit without being rebuilt:

```bash
pwt repoint run-slot-1 origin/main
pwt repoint run-slot-1 4e1d2b7 --stop --progress json
```

`repoint` checks out the ref detached, rewriting only the files that differ,
and keeps the port, metadata, databases and caches. It refuses (exit 4) while
a pwt job runs for the worktree (`--stop` stops them first), while something
listens on its port, or with uncommitted changes to tracked files. Then the
Pwtfile's `repoint()` redoes only the steps whose inputs changed:

```bash
repoint() {
    pwt_changed Gemfile.lock package-lock.json && pwt_step deps ./scripts/install
    pwt_changed db/schema.rb 'db/migrate/*' && pwt_step db ./scripts/migrate
    return 0
}
```

`repoint()` sees `$PWT_CHANGED_FILES` (one path per line) and
`$PWT_PREVIOUS_COMMIT`. `pwt_changed` takes bash globs where `*` also crosses
`/`. Progress goes to `<worktree>.repoint.jsonl`, in the same line format as a
boot.

---

## Patches

Commits made somewhere else (a change tool, a teammate, another agent's
worktree) land on a worktree as commits, in one command, or not at all:

```bash
pwt patch apply TICKET-123 ~/Downloads/fix.patch   # a git format-patch mailbox
curl -s "$URL" | pwt patch apply TICKET-123 -       # from stdin
pwt agent-wt patch export | pwt my-wt patch apply - # between two worktrees, no push
pwt patch export TICKET-123 -o TICKET-123.patch     # share work without pushing
```

`apply` runs `git am -3`, so authorship stays with the patch and a file the
branch changed elsewhere still merges. Commits the branch already has (same
patch-id) are skipped, so a second round of the same change lands only its
new commits. Before anything changes it refuses (exit 4) when a touched file
has local edits, when the index has staged changes, during an am, rebase,
merge, cherry-pick, revert or bisect, on a detached HEAD (`--detached`
overrides), when a message carries a session trailer or link
(`--strip-session` drops them), and when the patch touches `.env`, `*.pem`,
`*.key` or similar (`--allow-secrets`). It never stashes. Edits to files the
patch leaves alone do not block. The HEAD before the apply, plus a patch of
any local edits, go to `~/.pwt/trash` first (`pwt restore` lists them), and
the output ends with the one-line undo. On a conflict the apply is aborted
(exit 1) and the worktree is left exactly as it was, with the conflicting
files named. Files that needed a 3-way merge are listed: git merges text,
not meaning, so read those.

A plain diff (no mail headers) is applied to the files with `git apply` and
no commit is made.

After an apply the Pwtfile's `repair()` sees `$PWT_CHANGED_FILES` and
`$PWT_PREVIOUS_COMMIT`, like `repoint()`, so it can redo only what the patch
touched (`pwt_changed Gemfile.lock && pwt_step deps ./scripts/install`). pwt
prints the suggestion and runs it only with `--repair`: a patch can change
the very scripts a repair runs, and pwt never migrates a database on its own.

`--json` gives one object for tools: `result` (`applied`, `refused`,
`aborted`), `reason`, `head_before`, `head_after`, `applied[]`, `skipped`,
`touched_files`, `three_way_files`, `conflict_files`, `backup`, `undo`.
`--idle` refuses while a pwt job runs for the worktree; without it a running
server is a warning.

`export` writes `git format-patch --binary` from the merge base with the
worktree's recorded base branch (or `--base <ref>`) to stdout or `-o`,
prints the commit count on stderr, and warns when the range has merge
commits, which format-patch leaves out.

---

## Worktree vs Clone

| Mode | When to use |
|------|-------------|
| **Worktree** (default) | Most cases: faster, shares git objects |
| **Clone** (`--clone`) | Submodules, or need same branch checked out twice |

---

## Plugins

Some features ship as plugins:

```bash
pwt statusline install  # Claude Code statusline
pwt extras benchmark    # Compare disk usage
```

Create your own: `pwt plugin create mycommand`

---

## Documentation

| Resource | Description |
|----------|-------------|
| `pwt help` | Quick command reference |
| `pwt help all` | Full docs (good for LLMs) |
| `man pwt` | Manual page |
| [INSTALL.md](INSTALL.md) | Installation guide |
| [FAQ.md](FAQ.md) | Frequently asked questions |
| [CHANGELOG.md](CHANGELOG.md) | Version history |

### For agents

Driving pwt from an AI agent or a script? Run **`pwt skill`** to print the
agent guide (or `pwt skill --install` to copy it into `~/.claude/skills` and
`~/.agents/skills`). It covers: machine-readable flags
(`list --porcelain`, `info --porcelain`, `gateway status --json`,
`servers --json`, `router status --json`, `pwt state --json`, `--no-input`),
the exit-code table, and the wait primitives (`pwt server wait`,
`pwt jobs wait`, `pwt server --bg --progress json`) that replace poll loops.

External tools can also read pwt state directly: `~/.pwt` holds flat
key=value files plus an append-only `events.log`, versioned via
`~/.pwt/state-version`; see
[docs/state-v2-contract.md](docs/state-v2-contract.md).

---

## Contributing

Contributions welcome! Please [open an issue](https://github.com/jonasporto/pwt/issues/new) first to discuss changes.

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and guidelines.

---

## License

[MIT](LICENSE) © Jonas Porto

Found a security issue? See [SECURITY.md](SECURITY.md); please report it
privately rather than opening an issue.
