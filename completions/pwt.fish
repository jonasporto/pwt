# pwt - Power Worktrees fish completion
# Install: copy to ~/.config/fish/completions/pwt.fish

# Disable file completions for pwt
complete -c pwt -f

# Helper functions
function __pwt_worktrees
    pwt list --names 2>/dev/null
end

function __pwt_projects
    if test -d ~/.pwt/projects
        ls ~/.pwt/projects/ 2>/dev/null
    end
end

function __pwt_branches
    git branch -a 2>/dev/null | sed 's/^[* ]*//' | sed 's|remotes/||'
end

function __pwt_needs_command
    set -l cmd (commandline -opc)
    test (count $cmd) -eq 1
end

function __pwt_using_command
    set -l cmd (commandline -opc)
    if test (count $cmd) -gt 1
        if test $argv[1] = $cmd[2]
            return 0
        end
    end
    return 1
end

# Main commands
complete -c pwt -n __pwt_needs_command -a init -d 'Initialize project'
complete -c pwt -n __pwt_needs_command -a create -d 'Create new worktree'
complete -c pwt -n __pwt_needs_command -a add -d 'Create new worktree (alias)'
complete -c pwt -n __pwt_needs_command -a track -d 'Create worktree tracking remote branch'
complete -c pwt -n __pwt_needs_command -a adopt -d 'Register existing worktree and run setup'
complete -c pwt -n __pwt_needs_command -a setup -d 'Register current worktree and run setup'
complete -c pwt -n __pwt_needs_command -a list -d 'List worktrees'
complete -c pwt -n __pwt_needs_command -a ls -d 'List worktrees'
complete -c pwt -n __pwt_needs_command -a tree -d 'Visual tree view'
complete -c pwt -n __pwt_needs_command -a cd -d 'Navigate to worktree'
complete -c pwt -n __pwt_needs_command -a use -d 'Set worktree as current'
complete -c pwt -n __pwt_needs_command -a current -d 'Show current worktree'
complete -c pwt -n __pwt_needs_command -a info -d 'Show worktree details'
complete -c pwt -n __pwt_needs_command -a show -d 'Show worktree details'
complete -c pwt -n __pwt_needs_command -a remove -d 'Remove worktree'
complete -c pwt -n __pwt_needs_command -a rm -d 'Remove worktree'
complete -c pwt -n __pwt_needs_command -a server -d 'Start development server'
complete -c pwt -n __pwt_needs_command -a s -d 'Start development server'
complete -c pwt -n __pwt_needs_command -a gateway -d 'Stable gateway to a worktree server'
complete -c pwt -n __pwt_needs_command -a servers -d 'Show project server status'
complete -c pwt -n __pwt_needs_command -a sleep -d 'Stop a worktree dev set'
complete -c pwt -n __pwt_needs_command -a wake -d 'Start a sleeping worktree'
complete -c pwt -n __pwt_needs_command -a router -d 'Stable public port per worktree, wake on request'
complete -c pwt -n __pwt_needs_command -a repoint -d 'Move a worktree to another commit, detached'
complete -c pwt -n __pwt_needs_command -a skill -d 'Print the agent-facing CLI guide'
complete -c pwt -n __pwt_needs_command -a logs -d 'Show background job logs'
complete -c pwt -n __pwt_needs_command -a self -d 'List/switch installed pwt versions'
complete -c pwt -n __pwt_needs_command -a run -d 'Run command in worktree'
complete -c pwt -n __pwt_needs_command -a environment -d 'Print the worktree environment (Pwtfile environment())'
complete -c pwt -n __pwt_needs_command -a for-each -d 'Run in all worktrees'
complete -c pwt -n __pwt_needs_command -a editor -d 'Open in editor'
complete -c pwt -n __pwt_needs_command -a e -d 'Open in editor'
complete -c pwt -n __pwt_needs_command -a diff -d 'Diff between worktrees'
complete -c pwt -n __pwt_needs_command -a copy -d 'Copy files between worktrees'
complete -c pwt -n __pwt_needs_command -a repair -d 'Repair broken worktree'
complete -c pwt -n __pwt_needs_command -a fix -d 'Repair broken worktree'
complete -c pwt -n __pwt_needs_command -a auto-remove -d 'Remove merged worktrees'
complete -c pwt -n __pwt_needs_command -a cleanup -d 'Remove merged worktrees'
complete -c pwt -n __pwt_needs_command -a restore -d 'Recover from trash'
complete -c pwt -n __pwt_needs_command -a patch -d 'Apply or export commit patches on a worktree'
complete -c pwt -n __pwt_needs_command -a fix-port -d 'Resolve port conflict'
complete -c pwt -n __pwt_needs_command -a doctor -d 'Check system health'
complete -c pwt -n __pwt_needs_command -a state -d 'Versioned JSON snapshot of pwt state'
complete -c pwt -n __pwt_needs_command -a meta -d 'Manage metadata'
complete -c pwt -n __pwt_needs_command -a m -d 'Manage metadata (alias)'
complete -c pwt -n __pwt_needs_command -a alias -d 'Set project alias'
complete -c pwt -n __pwt_needs_command -a steps -d 'List Pwtfile steps'
complete -c pwt -n __pwt_needs_command -a step -d 'Run a Pwtfile step'
complete -c pwt -n __pwt_needs_command -a project -d 'Manage projects'
complete -c pwt -n __pwt_needs_command -a config -d 'Configure project'
complete -c pwt -n __pwt_needs_command -a port -d 'Get port for worktree'
complete -c pwt -n __pwt_needs_command -a ports -d 'Machine-wide port registry'
complete -c pwt -n __pwt_needs_command -a plugin -d 'Manage plugins'
complete -c pwt -n __pwt_needs_command -a setup-shell -d 'Install shell integration'
complete -c pwt -n __pwt_needs_command -a shell-init -d 'Output shell init code'
complete -c pwt -n __pwt_needs_command -a jobs -d 'Manage background jobs'
complete -c pwt -n __pwt_needs_command -a help -d 'Show help'
complete -c pwt -n __pwt_needs_command -a version -d 'Show version'

# Project names as commands
complete -c pwt -n __pwt_needs_command -a '(__pwt_projects)' -d 'Project'

# Worktree completions for relevant commands
complete -c pwt -n '__pwt_using_command cd' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command use' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command server' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command s' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command gateway' -a 'init up down start stop restart status use url logs help' -d 'Action'
complete -c pwt -n '__pwt_using_command info' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command environment' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command show' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command port' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command editor' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command e' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command repair' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command fix' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command fix-port' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command run' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command diff' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command copy' -a '(__pwt_worktrees)' -d 'Worktree'

# Remove command with flags
complete -c pwt -n '__pwt_using_command remove' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command remove' -l with-branch -d 'Also delete branch'
complete -c pwt -n '__pwt_using_command remove' -l force-branch -d 'Force delete branch'
complete -c pwt -n '__pwt_using_command remove' -l discard -d 'Remove even when commits exist nowhere else'
complete -c pwt -n '__pwt_using_command remove' -l kill-port -d 'Kill port processes'
complete -c pwt -n '__pwt_using_command remove' -l kill-server -d 'Run Pwtfile server --kill, then clear the port'
complete -c pwt -n '__pwt_using_command remove' -l kill-all -d 'Kill all processes'
complete -c pwt -n '__pwt_using_command remove' -s y -l yes -d 'Skip confirmation'
complete -c pwt -n '__pwt_using_command rm' -a '(__pwt_worktrees)' -d 'Worktree'

# Create command with branches
complete -c pwt -n '__pwt_using_command create' -a '(__pwt_branches)' -d 'Branch'
complete -c pwt -n '__pwt_using_command create' -l dry-run -s n -d 'Show what would be created'
complete -c pwt -n '__pwt_using_command create' -s e -l editor -d 'Open editor after'
complete -c pwt -n '__pwt_using_command create' -l from -d 'Create from ref'
complete -c pwt -n '__pwt_using_command create' -l from-current -d 'Create from current branch'
complete -c pwt -n '__pwt_using_command create' -l branch -d 'Use exact Git branch name'
complete -c pwt -n '__pwt_using_command create' -l track -d 'Track existing remote branch'
complete -c pwt -n '__pwt_using_command create' -l track-existing -d 'Track existing remote branch'
complete -c pwt -n '__pwt_using_command create' -l detach -d 'Detached at the base ref, no branch'
complete -c pwt -n '__pwt_using_command create' -l no-use -d 'Do not make the new worktree current'
complete -c pwt -n '__pwt_using_command add' -a '(__pwt_branches)' -d 'Branch'

# Track/adopt commands
complete -c pwt -n '__pwt_using_command track' -a '(__pwt_branches)' -d 'Remote branch'
complete -c pwt -n '__pwt_using_command track' -l name -d 'Override worktree name'
complete -c pwt -n '__pwt_using_command track' -l dry-run -s n -d 'Show what would be created'
complete -c pwt -n '__pwt_using_command track' -s e -l editor -d 'Open editor after'
complete -c pwt -n '__pwt_using_command adopt' -a '(__fish_complete_directories)' -d 'Path'
complete -c pwt -n '__pwt_using_command setup' -a '(__fish_complete_directories)' -d 'Path'

# Meta subcommands
complete -c pwt -n '__pwt_using_command meta' -a 'list show set unset import' -d 'Action'
complete -c pwt -n '__pwt_using_command m' -a 'list show set import' -d 'Action'

# Project subcommands
complete -c pwt -n '__pwt_using_command project' -a 'list init show set path alias' -d 'Action'

# Plugin subcommands
complete -c pwt -n '__pwt_using_command plugin' -a 'list install remove create path help' -d 'Action'

# Config keys
complete -c pwt -n '__pwt_using_command config' -a 'main_app worktrees_dir branch_prefix base_port gateway_port gateway_host url_provider' -d 'Config key'

# Jobs subcommands
complete -c pwt -n '__pwt_using_command jobs' -a 'list logs wait stop clean help' -d 'Action'
complete -c pwt -n '__pwt_using_command server' -a wait -d 'Block until the server is ready'

# State subcommands
complete -c pwt -n '__pwt_using_command patch' -a apply -d 'Land a mailbox or diff on a worktree'
complete -c pwt -n '__pwt_using_command patch' -a export -d "Write the worktree's commits as a mailbox"
complete -c pwt -n '__pwt_using_command patch' -l json -d 'One JSON object for tools'
complete -c pwt -n '__pwt_using_command patch' -l repair -d "Run the Pwtfile's repair() afterwards"
complete -c pwt -n '__pwt_using_command patch' -l idle -d 'Refuse while a pwt job runs for the worktree'
complete -c pwt -n '__pwt_using_command patch' -l detached -d 'Apply on a detached HEAD'
complete -c pwt -n '__pwt_using_command patch' -l strip-session -d 'Drop session trailers from the messages'
complete -c pwt -n '__pwt_using_command patch' -l allow-secrets -d 'Let the patch touch secret paths'
complete -c pwt -n '__pwt_using_command patch' -l base -r -d 'Export range start'
complete -c pwt -n '__pwt_using_command patch' -s o -r -d 'Export to this file'
complete -c pwt -n '__pwt_using_command state' -a migrate -d 'Inspect/apply state schema migrations'
complete -c pwt -n '__pwt_using_command state' -l json -d 'Print snapshot as JSON'
complete -c pwt -n '__pwt_using_command servers' -l all -s a -d 'Show stopped worktrees'
complete -c pwt -n '__pwt_using_command servers' -l json -d 'Output JSON'
complete -c pwt -n '__pwt_using_command servers' -a stop -d 'Stop a worktree pwt server'
complete -c pwt -n '__pwt_using_command servers' -l idle -d 'With stop: refuse while busy'
complete -c pwt -n '__pwt_using_command sleep' -l idle -d 'Every idle server of the project'
complete -c pwt -n '__pwt_using_command sleep' -l force -d 'Sleep even when busy or vetoed'
complete -c pwt -n '__pwt_using_command sleep' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command wake' -l wait -d 'Return when it listens'
complete -c pwt -n '__pwt_using_command wake' -l timeout -d 'Seconds to wait'
complete -c pwt -n '__pwt_using_command wake' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command server' -l progress -a json -d 'With --bg: stream boot steps as JSON'

# Router
complete -c pwt -n '__pwt_using_command router' -a 'up down restart status routes aliases resolve discover register unregister open wake sleep touch url config logs help' -d 'Action'
complete -c pwt -n '__pwt_using_command router' -l port -d 'Router port'
complete -c pwt -n '__pwt_using_command router' -l listen -d 'Addresses to bind'
complete -c pwt -n '__pwt_using_command router' -l foreground -d 'Run in the foreground'
complete -c pwt -n '__pwt_using_command router' -l json -d 'Output JSON'
complete -c pwt -n '__pwt_using_command router' -l porcelain -d 'Machine-readable routes'

# Repoint
complete -c pwt -n '__pwt_using_command repoint' -a '(__pwt_worktrees)' -d 'Worktree'
complete -c pwt -n '__pwt_using_command repoint' -l stop -d 'Stop pwt jobs first'
complete -c pwt -n '__pwt_using_command repoint' -l progress -a json -d 'Stream steps as JSON'
complete -c pwt -n '__pwt_using_command gateway' -l port -s p -d 'Gateway port'
complete -c pwt -n '__pwt_using_command gateway' -l host -s H -d 'Gateway public host'
complete -c pwt -n '__pwt_using_command gateway' -l json -d 'Output JSON'

# Global flags
complete -c pwt -l project -d 'Specify project' -a '(__pwt_projects)'
complete -c pwt -l help -s h -d 'Show help'
complete -c pwt -l version -s v -s V -d 'Show version'
complete -c pwt -l bg -d 'Run in background'
complete -c pwt -l no-input -d 'Close stdin, set PWT_AGENT=1'
complete -c pwt -l quiet -d 'Suppress non-essential output'
complete -c pwt -l verbose -d 'Show detailed output'
