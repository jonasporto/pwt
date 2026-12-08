---
layout: default
title: "Pwtfile"
description: "Project hooks: setup, server, custom commands, helpers and PWT_* variables."
permalink: /docs/pwtfile/
nav_order: 5
---

<p class="post-meta">Generated from <code>pwt</code> itself by
<code>scripts/gen-docs</code>. Do not edit by hand.</p>

# Pwtfile

```
PWTFILE
-------
Pwtfile is a bash file in your project root defining lifecycle hooks and
custom commands:

Core boundary:
  pwt manages worktrees, metadata, ports, navigation, jobs, and delegation.
  Project-specific dependencies, databases, workers, tests, and cleanup
  belong in Pwtfile commands.

Lifecycle Hooks:
  setup()       Runs after worktree created
  server()      Runs when "pwt server" called (use exec for stdin)
  teardown()    Runs when worktree removed
  doctor()      Runs as part of "pwt doctor" - project health checks
                (deps installed, registry auth, services reachable...)
  branch_name() Names the branch for "pwt create" ($1 worktree, $2 desc).
                Owns the project's naming convention; --branch still wins.
  environment() Prints shell assignments for the worktree (e.g.
                "mise env -s bash", "direnv export bash"); applied before
                "pwt run" and every Pwtfile command, printed by
                "pwt environment". Global Pwtfile first, project last.

  repoint()     Runs after "pwt repoint" moved the worktree; sees
                $PWT_CHANGED_FILES and $PWT_PREVIOUS_COMMIT, so it redoes only
                the steps whose inputs changed (see pwt_changed below).
  hosts()       Extra hostnames for the router's host routing, one per line
                ("api", or "*" for every label in front). Only read with
                "pwt router config host_routing true".
  aliases()     Other names for $PWT_WORKTREE, one per line (router hosts)
  pr_lookup()   Open PR numbers for $PWT_BRANCH (pwt router aliases --refresh;
                default: gh)
  pr_branch()   The branch of PR $PWT_PR (discovery; default: gh)
  ticket_branches()  The branches of ticket $PWT_TICKET (discovery; default:
                the branches on origin that hold the key)

Custom Commands:
  xxx()         Any function becomes "pwt xxx"
  params        Passed as "$1", "$2", ... and raw "$PWT_ARGS"

Command Forms:
  pwt <project> <worktree> <cmd> [args...]  Run Pwtfile command from anywhere
  pwt <worktree> <cmd> [args...]            Run Pwtfile command inside project
  pwt <cmd> [args...]                       Run Pwtfile command inside worktree

Kill Delegation Contract:
  "pwt remove X --kill-<cmd>" calls <cmd>() with PWT_KILL_TARGET=<cmd>
  and PWT_ARGS="--kill". That call means STOP YOUR THING AND RETURN -
  never fall through to the start path (a worker started mid-removal is
  the classic violation). The two-line guard, first thing in the function:

      sidekiq() {
          if [ "${PWT_KILL_TARGET:-}" = "sidekiq" ]; then
              pwtfile_stop_jobs sidekiq    # registry-scoped: THIS worktree
              return 0                     # never reach the start path
          fi
          ...
      }

  pwtfile_stop_jobs stops only THIS worktree's jobs of that command: a
  shared worker running in another worktree (or the main app's catch-all)
  is never touched, which is exactly why it beats pkill-by-name. A shared
  queue outlives the worktree - pending jobs stay in the broker for the
  surviving consumers.

Steps (for guided workflows):
  step_xxx()    Define with step_, list with "pwt steps", run with "pwt step xxx"

Configuration:
  PORT_BASE=4001         First port for worktrees (main app typically uses 4000)
  READY_PATH=/up         Ready is this page answering (2xx/3xx) with the
                         worktree's host, not the port opening; a 4xx fails
                         the boot and says why (default: the port)
  IDLE_FLOOR_MINUTES=2   With router idle_boot_factor: shortest idle window
  IDLE_MAX_MINUTES=30    Longest idle window (overrides router idle_minutes)
  ALIASES=branch,ticket,pr  Router hosts per worktree (none unless listed)
  TICKET_PATTERN='[A-Z]+-[0-9]+'  The project's ticket key (aliases, discovery)
  DISCOVERY_CREATE=off   off | confirm (a button) | auto: may the router create
                         a worktree for a name that has none (default off)

Environment Variables (available in Pwtfile):
  $PWT_PORT              Allocated port for this worktree (e.g., 5001)
  $PWT_WORKTREE          Worktree name
  $PWT_WORKTREE_PATH     Full path to worktree
  $PWT_BRANCH            Git branch name
  $PWT_TICKET            Extracted ticket number (from branch name)
  $PWT_PROJECT           Project name
  $PWT_ARGS              Arguments passed to custom commands
  $PWT_KILL_TARGET       Delegated command from remove --kill-<command>
  $PWT_PUBLIC_PORT       Stable port the router serves this worktree on
  $PWT_PUBLIC_URL        http://localhost:$PWT_PUBLIC_PORT
  $PWT_BOOT_FILE         Boot progress file of the running server boot
  $PWT_CHANGED_FILES     In repoint(): changed paths, one per line
  $PWT_PREVIOUS_COMMIT   In repoint(): the commit the worktree was on
  $PWT_HOST $PWT_URL $PWT_HOSTS $PWT_DOMAIN $PWT_HOST_<ALIAS>
                         Host names (empty unless router host_routing is on
                         or url_provider is names: pwt config url_provider names)
  $PWT_URL_PROVIDER      "names" for one run (pwt server --names), else empty
  $MAIN_APP              Path to main app (useful for copying files)

Helper Functions:
  pwtfile_symlink "path"      Symlink from main (e.g., .cache)
  pwtfile_copy "path"         Copy from main (e.g., .env)
  pwtfile_replace_literal     Safe string replacement
  pwtfile_git_exclude "pat".. Ignore files repo-locally (.git/info/exclude,
                              never committed, covers all worktrees)
  run <cmd>                   Run command (silent on error)
  pwt_step <name> <cmd...>    Time one step of a server boot (start/done/fail
                              lines in the boot progress); runs <cmd> as is
                              outside a boot. pwt_step <name> --skip [reason]
  pwt_changed <glob...>       In repoint(): did a matching file change?
                              pwt_changed Gemfile.lock && pwt_step deps bundle install

Tips:
  - Use "exec" in server() to keep stdin open for interactive commands
  - Copy local env files from $MAIN_APP: cp "$MAIN_APP/.env.local" . 2>/dev/null || true
  - For strict Pwtfiles (set -u), all PWT_* vars are pre-defined

Example:
  PORT_BASE=4001

  setup() {
      pwtfile_copy ".env.local"
      ./scripts/setup
  }
  server() { exec env PORT="$PWT_PORT" ./scripts/dev; }
  browse() { open "${PWT_URL:-http://localhost:$PWT_PORT}"; }


GLOBAL PWTFILE
--------------
Location: ~/.pwt/Pwtfile

Commands here work on ALL projects. Project Pwtfile overrides global.
Useful for shared utilities across projects.

```
