#!/bin/bash
# ============================================================
# pwt worktree module
# Worktree creation, removal, and maintenance operations
# ============================================================
#
# This module is sourced by bin/pwt for worktree management commands.
#
# Dependencies:
#   - Requires functions from bin/pwt: init_metadata, get_metadata, set_metadata,
#     remove_metadata, next_available_port, clear_list_cache, run_pwtfile,
#     has_pwtfile, detect_default_branch, prefetch_remote_refs
#   - Requires variables: MAIN_APP, WORKTREES_DIR, BRANCH_PREFIX, CURRENT_PROJECT,
#     PWT_DIR, RED, GREEN, BLUE, YELLOW, CYAN, DIM, NC
#

# Guard against multiple sourcing
[[ -n "${_PWT_WORKTREE_LOADED:-}" ]] && return 0
_PWT_WORKTREE_LOADED=1

_pwt_local_branch_for_remote() {
	local remote_ref="$1"
	remote_ref="${remote_ref#refs/remotes/}"
	echo "${remote_ref#*/}"
}

_pwt_track_worktree_name() {
	local branch="$1"

	if [[ "$branch" =~ ([A-Z][A-Z0-9]+-[0-9]+) ]]; then
		echo "${BASH_REMATCH[1]}"
		return 0
	fi

	extract_worktree_name "$branch"
}

_pwt_fetch_remote_ref() {
	local remote_ref="$1"
	local remote="${remote_ref%%/*}"
	local remote_branch="${remote_ref#*/}"

	if [ -n "$remote" ] && [ "$remote" != "$remote_branch" ]; then
		echo -e "${BLUE}Updating reference:${NC} $remote_ref"
		git fetch "$remote" "$remote_branch" --quiet 2>/dev/null || true
	fi
}

_pwt_set_tracking_if_remote() {
	local worktree_dir="$1"
	local local_branch="$2"
	local remote_ref="$3"

	[ -n "$remote_ref" ] || return 0
	[[ "$remote_ref" == */* ]] || return 0

	local remote_local_branch=$(_pwt_local_branch_for_remote "$remote_ref")
	[ "$local_branch" = "$remote_local_branch" ] || return 0

	if git -C "$worktree_dir" rev-parse --verify --quiet "$remote_ref^{commit}" >/dev/null 2>&1; then
		git -C "$worktree_dir" branch --set-upstream-to="$remote_ref" "$local_branch" >/dev/null 2>&1 || true
		echo -e "  ${GREEN}✓ Tracking:${NC} $remote_ref"
	fi
}

_pwt_run_standard_setup() {
	local worktree_name="$1"
	local worktree_dir="$2"
	local final_branch="$3"
	local port="$4"
	local final_base="$5"
	local final_desc="$6"

	export PWT_WORKTREE="$worktree_name"
	export PWT_WORKTREE_PATH="$worktree_dir"
	export PWT_BRANCH="$final_branch"
	export PWT_PORT="$port"
	export PWT_TICKET="$worktree_name"
	export PWT_BASE="$final_base"
	export PWT_DESC="$final_desc"
	export PWT_PROJECT="$CURRENT_PROJECT"
	export MAIN_APP="$MAIN_APP"

	run_pwtfile "setup"
	run_hook "post-create"
	[ "${PWT_CREATE_NO_USE:-false}" = true ] || set_current_worktree "$worktree_name" 2>/dev/null || true
	clear_list_cache
}

cmd_create() {
	local branch=""
	local base_ref=""
	local description=""
	local dry_run=false
	local open_editor=false
	local from_current=false
	local use_clone=false
	local explicit_branch=""
	local track_existing_ref=""
	local detach=false
	local no_use=false

	# Parse arguments
	while [ $# -gt 0 ]; do
		case "$1" in
		--dry-run | -n)
			dry_run=true
			shift
			;;
		-e | --editor)
			open_editor=true
			shift
			;;
		--clone)
			use_clone=true
			shift
			;;
		--from)
			if [ -z "${2:-}" ]; then
				pwt_error "Error: --from requires a ref"
				exit 1
			fi
			base_ref="$2"
			shift 2
			;;
		--branch)
			if [ -z "${2:-}" ]; then
				pwt_error "Error: --branch requires a branch name"
				exit 1
			fi
			explicit_branch="$2"
			shift 2
			;;
		--track | --track-existing)
			if [ -z "${2:-}" ]; then
				pwt_error "Error: $1 requires a remote ref"
				exit 1
			fi
			track_existing_ref="$2"
			shift 2
			;;
		--from-current)
			from_current=true
			shift
			;;
		--detach)
			detach=true
			shift
			;;
		--no-use)
			no_use=true
			shift
			;;
		--)
			# Everything after -- is the description
			shift
			description="$*"
			break
			;;
		-h | --help)
			echo "Usage: pwt create|add <branch> [base] [\"description\"]"
			echo ""
			echo "Arguments:"
			echo "  branch          Branch name or ticket (e.g., TICKET-1234)"
			echo "  base            Base branch (default: master)"
			echo "  \"description\"   Quoted text with spaces is treated as description"
			echo ""
			echo "Options:"
			echo "  --from <ref>      Create from specific ref (tag, commit, branch)"
			echo "  --from-current    Create from current branch"
			echo "  --branch <name>   Use exact Git branch name (directory still uses <branch>)"
			echo "  --detach          Check out the base ref (a commit, tag, branch) detached:"
			echo "                    no branch is created; <branch> only names the worktree"
			echo "  --no-use          Leave the current worktree as it is (default: switch to the new one)"
			echo "  --track <remote/ref>"
			echo "  --track-existing <remote/ref>"
			echo "                    Create local branch tracking an existing remote branch"
			echo "  --clone           Use git clone instead of worktree"
			echo "  -e, --editor      Open in editor after creation"
			echo "  -n, --dry-run     Show what would be done"
			echo "  -h, --help        Show this help"
			echo ""
			echo "Examples:"
			echo "  pwt create TICKET-1234                        # no description"
			echo "  pwt create TICKET-1234 \"auth login bug\"       # with description"
			echo "  pwt create TICKET-1234 develop \"auth login\"   # custom base + description"
			echo "  pwt create --track origin/team/TICKET-1234"
			echo "  pwt track origin/team/TICKET-1234"
			echo "  pwt create TICKET-1234 --branch team/TICKET-1234 --from origin/team/TICKET-1234"
			return 0
			;;
		-*)
			echo -e "${RED}Unknown option: $1${NC}"
			exit 1
			;;
		*)
			# Positional arguments: branch, base_ref, description
			# Heuristic: if arg contains spaces, it's a description
			# (git branch names cannot have spaces)
			if [ -z "$branch" ]; then
				branch="$1"
			elif [ -z "$base_ref" ]; then
				if [[ "$1" == *" "* ]]; then
					# Has spaces → description, not a branch
					# Default to DEFAULT_BRANCH as base
					description="$1"
					base_ref="$DEFAULT_BRANCH"
				else
					base_ref="$1"
				fi
			else
				# Accumulate all remaining positional args as description
				if [ -z "$description" ]; then
					description="$1"
				else
					description="$description $1"
				fi
			fi
			shift
			;;
		esac
	done

	# Handle --from-current: use current branch as base
	if [ "$from_current" = true ]; then
		cd "$MAIN_APP"
		base_ref=$(git branch --show-current 2>/dev/null)
		if [ -z "$base_ref" ]; then
			pwt_error "Error: Could not detect current branch"
			exit 1
		fi
	fi

	if [ -n "$track_existing_ref" ]; then
		if [ -n "$explicit_branch" ]; then
			pwt_error "Error: --track-existing already derives the local branch; do not combine with --branch"
			exit 1
		fi
		explicit_branch=$(_pwt_local_branch_for_remote "$track_existing_ref")
		base_ref="$track_existing_ref"
		if [ -z "$branch" ]; then
			branch="$explicit_branch"
		fi
	elif [ -z "$branch" ] && [ -n "$explicit_branch" ]; then
		branch="$explicit_branch"
	fi

	if [ "$detach" = true ]; then
		if [ -n "$explicit_branch" ] || [ -n "$track_existing_ref" ] || [ "$use_clone" = true ]; then
			pwt_error "Error: --detach creates no branch; it cannot be combined with --branch, --track or --clone"
			exit $EXIT_USAGE
		fi
		if [ -z "$base_ref" ]; then
			pwt_error "Error: --detach needs the commit to check out: pwt create <name> <ref> --detach"
			exit $EXIT_USAGE
		fi
	fi

	if [ -z "$branch" ]; then
		pwt_error "Error: Branch/ticket not specified"
		echo "Usage: pwt create <branch> [base-ref] [description...] [options]"
		echo "       pwt create <branch> [options] -- description with spaces"
		echo ""
		echo "Options:"
		echo "  --dry-run, -n     Show what would be created without creating"
		echo "  -e, --editor      Open editor after creating"
		echo "  --from <ref>      Create from specific ref (tag, commit, branch)"
		echo "  --from-current    Create from current branch"
		echo "  --branch <name>   Use exact Git branch name"
		echo "  --detach          Detached at the base ref, no branch"
		echo "  --no-use          Do not make the new worktree current"
		echo "  --track <remote/ref>"
		echo "  --track-existing <remote/ref>"
		echo "                    Create local branch tracking an existing remote branch"
		echo "  --                Everything after is the description"
		echo ""
		echo "Examples:"
		echo "  pwt create feature/my-feature"
		echo "  pwt create PROJ-123 master"
		echo "  pwt create PROJ-123 master \"add auth flow\""
		echo "  pwt create PROJ-123 master add auth flow        # works too"
		echo "  pwt create PROJ-123 --from v1.2.3 -- hotfix for bug"
		echo "  pwt create hotfix --from-current"
		echo "  pwt create --track origin/team/PROJ-123"
		echo "  pwt track origin/team/PROJ-123"
		echo "  pwt create PROJ-123 --branch team/PROJ-123 --from origin/team/PROJ-123"
		echo "  pwt create PROJ-123 master -e"
		exit 1
	fi

	# Ensure worktrees_dir exists
	mkdir -p "$WORKTREES_DIR"

	pwt_debug "Creating worktree: branch=$branch, git_branch=${explicit_branch:-default}, base=${base_ref:-default}, from_current=${from_current:-false}"
	pwt_debug "Options: dry_run=${dry_run:-false}, open_editor=${open_editor:-false}"

	if [ -n "$base_ref" ] && [ -z "$explicit_branch" ] && [ -z "$track_existing_ref" ] && [[ "$base_ref" == */* ]]; then
		local suggested_local=$(_pwt_local_branch_for_remote "$base_ref")
		local suggested_name=$(_pwt_track_worktree_name "$suggested_local")
		echo -e "${YELLOW}Remote branch detected:${NC} $base_ref"
		echo -e "  To edit that branch directly: ${DIM}pwt track $base_ref${NC}"
		echo -e "  Equivalent explicit form:     ${DIM}pwt create $suggested_name --branch $suggested_local --from $base_ref${NC}"
		echo -e "  Current command will create a new prefixed branch from that ref."
		echo ""
	fi

	# Extract worktree name from branch (removes path prefix, sanitizes)
	local worktree_name=$(extract_worktree_name "$branch")
	local worktree_dir="$WORKTREES_DIR/$worktree_name"

	# Check if worktree already exists
	if [ -d "$worktree_dir" ]; then
		pwt_error "Error: Worktree already exists: $worktree_name"
		echo ""
		echo "Options:"
		echo "  1. Remove existing: pwt remove $worktree_name"
		echo "  2. Use a different branch name"
		exit $EXIT_CONFLICT
	fi

	# Read PORT_BASE from Pwtfile (if defined)
	read_port_base

	# Acquire lock to prevent port allocation race condition
	# Lock is held until metadata is saved
	if ! acquire_metadata_lock; then
		pwt_error "Error: Could not acquire lock for port allocation"
		exit 1
	fi
	# Ensure lock is released on exit
	trap 'release_metadata_lock' EXIT

	# Allocate port (stored in metadata only)
	local port=$(next_available_port)

	cd "$MAIN_APP"

	# Determine if need to create new branch or use existing
	local new_branch_name=""
	local git_worktree_args=()
	local detach_commit=""

	if [ "$detach" = true ]; then
		# Any commit-ish; one this clone has not seen yet is fetched by name
		# (a remote branch, tag or a full sha the remote still has)
		detach_commit=$(git rev-parse --verify --quiet "$base_ref^{commit}" 2>/dev/null || true)
		if [ -z "$detach_commit" ] && git remote get-url origin >/dev/null 2>&1; then
			if git fetch origin "${base_ref#origin/}" --quiet 2>/dev/null; then
				detach_commit=$(git rev-parse --verify --quiet "$base_ref^{commit}" 2>/dev/null ||
					git rev-parse --verify --quiet "FETCH_HEAD^{commit}" 2>/dev/null || true)
			fi
		fi
		if [ -z "$detach_commit" ]; then
			release_metadata_lock
			trap - EXIT
			pwt_error "Error: Ref not found: $base_ref"
			exit $EXIT_NOT_FOUND
		fi
		echo -e "${BLUE}Creating worktree:${NC} $worktree_name"
		echo -e "  Detached at: $(git rev-parse --short "$detach_commit") ($base_ref)"
		echo -e "  Port:   $port"
		echo -e "  Dir:    $worktree_dir"
		echo ""
		git_worktree_args=(--detach "$worktree_dir" "$detach_commit")
	elif [ -n "$base_ref" ]; then
		# Base ref provided: create new branch from it
		# Format: [prefix]ticket-name or [prefix]ticket-name-description-slug
		local hook_branch=""
		if [ -z "$explicit_branch" ]; then
			# A project may define branch_name() in its Pwtfile to own the
			# naming convention. Branch strategies differ per team, so the
			# core only provides the default; --branch still wins.
			hook_branch=$(_pwtfile_branch_name "$worktree_name" "$description") || hook_branch=""
			if [ -n "$hook_branch" ] && ! _validate_hook_branch "$hook_branch"; then
				release_metadata_lock
				exit $EXIT_USAGE
			fi
		fi

		if [ -n "$explicit_branch" ]; then
			new_branch_name="$explicit_branch"
		elif [ -n "$hook_branch" ]; then
			new_branch_name="$hook_branch"
		elif [ -n "$description" ]; then
			# Convert description to slug: lowercase, spaces -> hyphens, remove special chars
			local slug=$(echo "$description" | tr '[:upper:]' '[:lower:]' | tr ' ' '-' | sed 's/[^a-z0-9-]//g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//')
			new_branch_name="${BRANCH_PREFIX}${worktree_name}-${slug}"
		else
			new_branch_name="${BRANCH_PREFIX}${worktree_name}"
		fi

		# Fetch base ref if remote
		if [ -n "$track_existing_ref" ]; then
			_pwt_fetch_remote_ref "$track_existing_ref"
			if ! git rev-parse --verify --quiet "$track_existing_ref^{commit}" >/dev/null 2>&1; then
				release_metadata_lock
				trap - EXIT
				pwt_error "Error: Remote ref not found: $track_existing_ref"
				exit $EXIT_NOT_FOUND
			fi
		elif [[ "$base_ref" == origin/* ]] || [[ "$base_ref" == "master" ]] || [[ "$base_ref" == "main" ]]; then
			local remote_ref="origin/${base_ref#origin/}"
			if git remote get-url origin >/dev/null 2>&1; then
				echo -e "${BLUE}Updating reference:${NC} $remote_ref"
				git fetch origin "${base_ref#origin/}" --quiet 2>/dev/null || true
			fi
			if git rev-parse --verify --quiet "$remote_ref^{commit}" >/dev/null 2>&1; then
				base_ref="$remote_ref"
			elif [[ "$base_ref" == origin/* ]]; then
				release_metadata_lock
				trap - EXIT
				pwt_error "Error: Remote ref not found: $base_ref"
				exit $EXIT_NOT_FOUND
			elif git rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null 2>&1; then
				# No usable origin/<base>: repos without a remote fall back to the local branch
				echo -e "${YELLOW}No $remote_ref found, using local $base_ref${NC}"
			else
				release_metadata_lock
				trap - EXIT
				pwt_error "Error: Base ref not found: $base_ref (no local branch or $remote_ref)"
				exit $EXIT_NOT_FOUND
			fi
		fi

		local mode_label="worktree"
		[ "$use_clone" = true ] && mode_label="clone"

		echo -e "${BLUE}Creating $mode_label:${NC} $worktree_name"
		echo -e "  New branch: $new_branch_name"
		echo -e "  Base:   $base_ref"
		echo -e "  Port:   $port"
		echo -e "  Dir:    $worktree_dir"
		echo ""

		if git show-ref --verify --quiet "refs/heads/$new_branch_name"; then
			# Branch already exists locally: reuse it instead of failing on -b.
			# (e.g. 'pwt create latest-master --branch master --from origin/master'
			# with a local 'master' — common when tracking the default branch)
			if [ -z "$track_existing_ref" ]; then
				echo -e "${YELLOW}Branch '$new_branch_name' already exists — using it as-is${NC}"
				local _behind
				_behind=$(git rev-list --count "$new_branch_name..$base_ref" 2>/dev/null || echo "0")
				if [ "${_behind:-0}" -gt 0 ]; then
					echo -e "${YELLOW}  Note: it is $_behind commit(s) behind $base_ref${NC}"
					echo -e "${DIM}  Update it after: pwt run $worktree_name git merge --ff-only $base_ref${NC}"
				fi
			fi
			git_worktree_args=("$worktree_dir" "$new_branch_name")
		else
			git_worktree_args=(-b "$new_branch_name" "$worktree_dir" "$base_ref")
		fi
	else
		# No base ref: use existing branch
		local mode_label="worktree"
		[ "$use_clone" = true ] && mode_label="clone"

		echo -e "${BLUE}Creating $mode_label:${NC} $worktree_name"
		echo -e "  Branch: $branch"
		echo -e "  Port:   $port"
		echo -e "  Dir:    $worktree_dir"
		echo ""

		# --guess-remote: auto-detect remote tracking branch (e.g., origin/branch)
		git_worktree_args=("--guess-remote" "$worktree_dir" "$branch")
	fi

	# Dry-run mode: show what would be created without creating
	if [ "$dry_run" = true ]; then
		local mode_str="worktree"
		[ "$use_clone" = true ] && mode_str="clone"
		echo -e "${YELLOW}[DRY-RUN] Would create $mode_str with above settings${NC}"
		echo -e "${DIM}pwt setup hooks, metadata, port allocation, and local files run only when pwt creates/adopts the worktree.${NC}"
		echo -e "${DIM}Raw 'git worktree add' skips project setup such as local config, generated files, and runtime directories.${NC}"
		echo ""
		echo "Run without --dry-run to create."
		exit 0
	fi

	# Check for submodules (warn but don't block) - only for worktree mode
	if [ "$use_clone" = false ]; then
		if ! detect_submodules "$MAIN_APP"; then
			release_metadata_lock
			exit 1
		fi
	fi

	# Create workspace (worktree or clone)
	local workspace_mode="worktree"
	if [ "$use_clone" = true ]; then
		workspace_mode="clone"
		echo "Cloning repository..."
		git clone --quiet "$MAIN_APP" "$worktree_dir"

		# Checkout the correct branch
		cd "$worktree_dir"
		local final_branch="${new_branch_name:-$branch}"

		if [ -n "$new_branch_name" ]; then
			# Create new branch from base
			local checkout_base="${base_ref:-HEAD}"
			# If base is remote ref, fetch it first
			if [[ "$checkout_base" == origin/* ]]; then
				git fetch origin "${checkout_base#origin/}" --quiet 2>/dev/null || true
			fi
			git checkout -b "$new_branch_name" "$checkout_base" --quiet 2>/dev/null ||
				git checkout -b "$new_branch_name" "origin/${checkout_base#origin/}" --quiet 2>/dev/null ||
				git checkout -b "$new_branch_name" --quiet
		else
			# Checkout existing branch
			git checkout "$branch" --quiet 2>/dev/null ||
				git checkout -b "$branch" "origin/$branch" --quiet 2>/dev/null || true
		fi
		cd - >/dev/null
		echo -e "  ${GREEN}✓ Clone created${NC}"
	else
		# Create worktree (original logic)
		git worktree add "${git_worktree_args[@]}"
	fi

	[ "$detach" = true ] || _pwt_set_tracking_if_remote "$worktree_dir" "${new_branch_name:-$branch}" "$base_ref"

	# Save metadata (a detached worktree has no branch to record)
	local final_branch="${new_branch_name:-$branch}"
	[ "$detach" = true ] && final_branch=""
	local final_base="${base_ref:-master}"
	local final_base_commit=$(git -C "$worktree_dir" merge-base HEAD "origin/${final_base#origin/}" 2>/dev/null || git -C "$worktree_dir" rev-parse HEAD 2>/dev/null)
	local final_base_short=$(git -C "$worktree_dir" rev-parse --short "$final_base_commit" 2>/dev/null || echo "?")
	local final_desc="${description:-}"

	save_metadata "$worktree_name" "$worktree_dir" "$final_branch" "$final_base" "$final_base_short" "$port" "$final_desc" "$workspace_mode"
	events_append "${CURRENT_PROJECT:-unknown}" "$worktree_name" "create" "branch=$final_branch port=$port"
	echo -e "  ${GREEN}✓ Metadata saved${NC}"

	# Release port allocation lock now that metadata is saved
	release_metadata_lock
	trap - EXIT # Clear the exit trap

	PWT_CREATE_NO_USE="$no_use" _pwt_run_standard_setup "$worktree_name" "$worktree_dir" "$final_branch" "$port" "$final_base" "$final_desc"

	local mode_label="Worktree"
	[ "$workspace_mode" = "clone" ] && mode_label="Clone" || true

	echo -e "\n${GREEN}✓ $mode_label created successfully!${NC}"
	clear_list_cache # Invalidate cache so next list shows new worktree
	echo ""
	echo -e "${BLUE}Next steps:${NC}"
	echo ""
	echo -e "  Navigate:    ${DIM}pwt cd ${worktree_name}${NC}  or  ${DIM}cd $worktree_dir${NC}"
	echo -e "  Open editor: ${DIM}pwt editor ${worktree_name}${NC}"
	echo -e "  Run server:  ${DIM}pwt server ${worktree_name}${NC}  (port ${port})"
	echo ""
	echo -e "  ${DIM}Tip: Set as current with 'pwt use ${worktree_name}' for quick access${NC}"

	# Open editor if requested
	if [ "$open_editor" = true ]; then
		echo ""
		cmd_editor "$worktree_name"
	fi

	# Cache-only, once a day, stderr, humans at a terminal only: creating a
	# worktree is the moment you are most likely to act on an upgrade, and
	# it must not pay a network round-trip to say so
	_pwt_maybe_notify_update

	return 0
}

cmd_track() {
	local remote_ref=""
	local worktree_name=""
	local passthrough=()

	while [ $# -gt 0 ]; do
		case "$1" in
		--name)
			if [ -z "${2:-}" ]; then
				pwt_error "Error: --name requires a worktree name"
				exit 1
			fi
			worktree_name="$2"
			shift 2
			;;
		-e | --editor | -n | --dry-run | --clone)
			passthrough+=("$1")
			shift
			;;
		-h | --help)
			echo "Usage: pwt track <remote-branch> [--name <worktree>] [options]"
			echo ""
			echo "Create a pwt-managed worktree that tracks an existing remote branch."
			echo "The local branch matches the remote branch name without applying branch_prefix."
			echo ""
			echo "Arguments:"
			echo "  remote-branch   Remote branch, e.g. origin/team/TICKET-1234"
			echo ""
			echo "Options:"
			echo "  --name <name>   Override worktree directory/metadata name"
			echo "  -e, --editor    Open editor after creation"
			echo "  -n, --dry-run   Show what would be done"
			echo "  --clone         Use git clone instead of worktree"
			echo "  -h, --help      Show this help"
			echo ""
			echo "Examples:"
			echo "  pwt track origin/team/PROJ-1234"
			echo "  pwt track origin/team/fix-login-flow --name login-flow"
			return 0
			;;
		-*)
			echo -e "${RED}Unknown option: $1${NC}"
			exit 1
			;;
		*)
			if [ -z "$remote_ref" ]; then
				remote_ref="$1"
			else
				pwt_error "Error: Unexpected argument: $1"
				echo "Usage: pwt track <remote-branch> [--name <worktree>]"
				exit $EXIT_USAGE
			fi
			shift
			;;
		esac
	done

	if [ -z "$remote_ref" ]; then
		pwt_error "Error: Remote branch not specified"
		echo "Usage: pwt track <remote-branch> [--name <worktree>]"
		exit $EXIT_USAGE
	fi

	if [[ "$remote_ref" != */* ]]; then
		pwt_error "Error: Expected remote branch like origin/feature"
		exit $EXIT_USAGE
	fi

	local local_branch=$(_pwt_local_branch_for_remote "$remote_ref")
	if [ -z "$worktree_name" ]; then
		worktree_name=$(_pwt_track_worktree_name "$local_branch")
	fi

	if [ ${#passthrough[@]} -gt 0 ]; then
		cmd_create "$worktree_name" --branch "$local_branch" --from "$remote_ref" "${passthrough[@]}"
	else
		cmd_create "$worktree_name" --branch "$local_branch" --from "$remote_ref"
	fi
}

cmd_adopt() {
	local worktree_dir="${1:-}"

	if [[ "$worktree_dir" == "-h" || "$worktree_dir" == "--help" ]]; then
		echo "Usage: pwt adopt [path]"
		echo "       pwt adopt --all [dir]"
		echo "       pwt setup [path]"
		echo ""
		echo "Register an existing git worktree with pwt and run standard setup."
		echo ""
		echo "Arguments:"
		echo "  path        Existing worktree path (default: current directory)"
		echo "  --all [dir] Adopt every unregistered worktree in dir (default: worktrees_dir)"
		echo ""
		echo "This allocates/records metadata, exports PWT_* context, runs Pwtfile setup,"
		echo "runs the post-create hook, and sets the worktree as current."
		return 0
	fi

	# Batch mode: adopt every unregistered git worktree in a directory
	if [ "$worktree_dir" = "--all" ]; then
		local scan_dir="${2:-$WORKTREES_DIR}"
		scan_dir="${scan_dir/#\~/$HOME}"
		if [ ! -d "$scan_dir" ]; then
			pwt_error "Error: Directory not found: $scan_dir"
			exit $EXIT_NOT_FOUND
		fi

		local adopted=0 skipped=0 failed=0
		local dir name existing
		for dir in "$scan_dir"/*/; do
			[ -d "$dir" ] || continue
			dir="${dir%/}"
			name=$(basename "$dir")
			if ! git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
				continue
			fi
			existing=$(get_metadata "$name" "path" 2>/dev/null || true)
			if [ -n "$existing" ]; then
				skipped=$((skipped + 1))
				continue
			fi
			echo -e "${BLUE}Adopting:${NC} $name"
			# Subshell: each adopt exits on error; keep scanning the rest
			if (cmd_adopt "$dir") >/dev/null 2>&1; then
				adopted=$((adopted + 1))
				echo -e "  ${GREEN}✓ $name adopted${NC}"
			else
				failed=$((failed + 1))
				echo -e "  ${RED}✗ $name failed (run 'pwt adopt $dir' for details)${NC}"
			fi
		done

		echo ""
		echo -e "${GREEN}Adopted: $adopted${NC}  Skipped (already registered): $skipped  Failed: $failed"
		[ "$failed" -eq 0 ] || exit 1
		return 0
	fi

	if [ -z "$worktree_dir" ]; then
		worktree_dir=$(pwd -P)
	fi

	worktree_dir="${worktree_dir/#\~/$HOME}"
	if [[ "$worktree_dir" != /* ]]; then
		worktree_dir="$(pwd -P)/$worktree_dir"
	fi

	if [ ! -d "$worktree_dir" ]; then
		pwt_error "Error: Path not found: $worktree_dir"
		exit $EXIT_NOT_FOUND
	fi

	worktree_dir=$(cd "$worktree_dir" && pwd -P)
	local main_resolved=$(cd "$MAIN_APP" && pwd -P)
	if [ "$worktree_dir" = "$main_resolved" ]; then
		pwt_error "Error: Refusing to adopt the main app as a worktree"
		exit $EXIT_USAGE
	fi

	if ! git -C "$worktree_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		pwt_error "Error: Not a git worktree: $worktree_dir"
		exit $EXIT_USAGE
	fi

	local worktree_name=$(basename "$worktree_dir")
	local existing_path=$(get_metadata "$worktree_name" "path")
	if [ -n "$existing_path" ] && [ -d "$existing_path" ]; then
		local existing_resolved=$(cd "$existing_path" && pwd -P)
		if [ "$existing_resolved" != "$worktree_dir" ]; then
			pwt_error "Error: Metadata for '$worktree_name' already points to: $existing_resolved"
			exit $EXIT_CONFLICT
		fi
	fi

	read_port_base
	if ! acquire_metadata_lock; then
		pwt_error "Error: Could not acquire lock for port allocation"
		exit 1
	fi
	trap 'release_metadata_lock' EXIT

	local branch=$(git -C "$worktree_dir" branch --show-current 2>/dev/null || echo "")
	[ -n "$branch" ] || branch="detached"

	local port=$(get_metadata "$worktree_name" "port")
	if ! [[ "$port" =~ ^[0-9]+$ ]]; then
		port=$(next_available_port)
	fi

	local final_base=$(get_metadata "$worktree_name" "base")
	[ -n "$final_base" ] || final_base="${DEFAULT_BRANCH:-master}"
	local final_base_commit=$(git -C "$worktree_dir" merge-base HEAD "origin/${final_base#origin/}" 2>/dev/null || git -C "$worktree_dir" rev-parse HEAD 2>/dev/null)
	local final_base_short=$(git -C "$worktree_dir" rev-parse --short "$final_base_commit" 2>/dev/null || echo "?")
	local final_desc=$(get_metadata "$worktree_name" "description")

	echo -e "${BLUE}Adopting worktree:${NC} $worktree_name"
	echo -e "  Branch: $branch"
	echo -e "  Port:   $port"
	echo -e "  Dir:    $worktree_dir"
	echo ""

	save_metadata "$worktree_name" "$worktree_dir" "$branch" "$final_base" "$final_base_short" "$port" "$final_desc" "worktree"
	events_append "${CURRENT_PROJECT:-unknown}" "$worktree_name" "adopt" "branch=$branch port=$port"
	echo -e "  ${GREEN}✓ Metadata saved${NC}"

	release_metadata_lock
	trap - EXIT

	_pwt_run_standard_setup "$worktree_name" "$worktree_dir" "$branch" "$port" "$final_base" "$final_desc"

	echo -e "\n${GREEN}✓ Worktree setup complete!${NC}"
	echo ""
	echo -e "${BLUE}Next steps:${NC}"
	echo -e "  Navigate:    ${DIM}pwt cd ${worktree_name}${NC}  or  ${DIM}cd $worktree_dir${NC}"
	echo -e "  Run server:  ${DIM}pwt server ${worktree_name}${NC}  (port ${port})"
}

cmd_setup() {
	cmd_adopt "$@"
}

# ============================================
# Worktree maintenance commands
# ============================================

cmd_repair() {
	local name="$1"

	if [[ "$name" == "-h" || "$name" == "--help" ]]; then
		echo "Usage: pwt repair|fix [worktree]"
		echo ""
		echo "Run repair hooks on worktrees."
		echo ""
		echo "Arguments:"
		echo "  worktree   Specific worktree to repair (optional)"
		echo "             If omitted, repairs all worktrees"
		echo ""
		echo "Runs the 'repair' function from Pwtfile and any repair hooks."
		echo "Useful after config changes or dependency updates."
		echo ""
		echo "Examples:"
		echo "  pwt repair               # repair all worktrees"
		echo "  pwt repair TICKET-123    # repair specific worktree"
		return 0
	fi

	# Normalize: strip trailing slash (from shell completion)
	name="${name%/}"

	if [ -n "$name" ]; then
		# Repair specific worktree
		local worktree_dir="$WORKTREES_DIR/$name"
		if [ ! -d "$worktree_dir" ]; then
			pwt_error "Error: Worktree not found: $name"
			exit $EXIT_NOT_FOUND
		fi
		echo -e "${BLUE}Repairing: $name${NC}"
		export PWT_WORKTREE="$name"
		export PWT_WORKTREE_PATH="$worktree_dir"
		cd "$worktree_dir"
		run_pwtfile "repair"
		run_hook "repair"
	else
		# Repair all worktrees
		echo -e "${BLUE}Repairing all worktrees...${NC}\n"

		if [ -d "$WORKTREES_DIR" ] && [ "$(ls -A "$WORKTREES_DIR" 2>/dev/null)" ]; then
			for dir in "$WORKTREES_DIR"/*/; do
				[ -d "$dir" ] || continue
				local wt_name=$(basename "$dir")
				echo -e "  ${YELLOW}$wt_name${NC}"
				export PWT_WORKTREE="$wt_name"
				export PWT_WORKTREE_PATH="$dir"
				cd "$dir"
				run_pwtfile "repair"
				run_hook "repair"
			done
		fi

		echo ""
		echo -e "${GREEN}Done!${NC}"
	fi
}

# Command: auto-remove (cleanup merged worktrees)
# Usage: pwt auto-remove [target] [--execute] [--dry-run]
# SAFETY: Dry-run by default. Must pass --execute to actually remove.
cmd_auto_remove() {
	local target_branch=""
	local dry_run=true # SAFE DEFAULT: dry-run unless --execute
	local force_execute=false
	local explicit_dry_run=false

	# Parse arguments
	while [ $# -gt 0 ]; do
		case "$1" in
		--execute | --yes | -y)
			force_execute=true
			dry_run=false
			shift
			;;
		--dry-run | -n)
			dry_run=true
			explicit_dry_run=true
			shift
			;;
		-h | --help)
			echo "Usage: pwt auto-remove|cleanup [target] [options]"
			echo ""
			echo "Safely remove worktrees that have been merged into target branch."
			echo ""
			echo "Arguments:"
			echo "  target          Target branch to check merges against (default: current)"
			echo ""
			echo "Options:"
			echo "  --execute, -y   Actually remove (default is dry-run)"
			echo "  --dry-run, -n   Preview what would be removed (default)"
			echo "  -h, --help      Show this help"
			echo ""
			echo "Safety:"
			echo "  - Dry-run by default (shows what would be removed)"
			echo "  - Dirty worktrees backed up to ~/.pwt/trash/"
			echo "  - Requires --execute for non-interactive use"
			return 0
			;;
		-*)
			echo -e "${RED}Unknown option: $1${NC}"
			exit 1
			;;
		*)
			target_branch="$1"
			shift
			;;
		esac
	done

	# SAFETY: without a terminal this command must be invoked deliberately -
	# either --execute (remove) or --dry-run (preview). A bare `auto-remove`
	# from a script still errors, so nobody reaches a bulk removal by
	# accident; an explicit preview changes nothing and is exactly what a
	# script or agent should be able to do before deciding.
	if [ "$force_execute" = false ] && [ "$explicit_dry_run" = false ] && [ ! -t 0 ]; then
		echo -e "${RED}⛔ SAFETY: auto-remove requires --execute flag when run non-interactively${NC}"
		echo "This prevents accidental data loss from automated scripts."
		echo ""
		echo "Usage: pwt auto-remove [target] --execute"
		exit 1
	fi

	# If no branch specified, use current branch from main app
	if [ -z "$target_branch" ]; then
		cd "$MAIN_APP"
		target_branch=$(git branch --show-current 2>/dev/null)
		if [ -z "$target_branch" ]; then
			pwt_error "Error: Could not detect current branch"
			echo "Usage: pwt auto-remove [target]"
			exit 1
		fi
		echo -e "${BLUE}Target branch (detected):${NC} $target_branch"
	fi

	echo -e "${BLUE}Checking worktrees merged into:${NC} $target_branch\n"

	# Fetch to ensure updated branches
	cd "$MAIN_APP"
	git fetch origin "$target_branch" --quiet 2>/dev/null || {
		pwt_error "Error: Branch '$target_branch' not found on remote"
		exit 1
	}

	# Use origin/$target_branch for comparison (freshly fetched)
	local remote_target="origin/$target_branch"

	# List worktrees to remove
	local to_remove=()
	local pending=()

	if [ ! -d "$WORKTREES_DIR" ] || [ -z "$(ls -A "$WORKTREES_DIR" 2>/dev/null)" ]; then
		echo -e "${YELLOW}No worktrees found${NC}"
		exit 0
	fi

	for dir in "$WORKTREES_DIR"/*/; do
		[ -d "$dir" ] || continue

		local name=$(basename "$dir")

		# Get worktree HEAD commit
		local wt_commit=$(git -C "$dir" rev-parse HEAD 2>/dev/null)

		# Skip worktrees without valid commit (corrupted)
		if [ -z "$wt_commit" ]; then
			echo -e "  ${YELLOW}⚠️  CORRUPTED:${NC} $name (no commit)"
			to_remove+=("$name")
			continue
		fi

		local wt_branch=$(git -C "$dir" branch --show-current 2>/dev/null)
		local branch_display="${wt_branch:-detached}"

		# Check if worktree has uncommitted changes
		# SAFETY: Assume dirty if check fails (fail-safe)
		local is_dirty=true
		local git_status
		if git_status=$(git -C "$dir" status --porcelain 2>&1); then
			if [ -z "$git_status" ]; then
				is_dirty=false
			fi
		else
			echo -e "  ${RED}⚠️  CHECK FAILED:${NC} $name - cannot verify clean state, assuming dirty"
		fi

		# Check if worktree commit is contained in remote target branch (post-fetch)
		# Uses merge-base --is-ancestor which works even if remote branch was deleted
		if git merge-base --is-ancestor "$wt_commit" "$remote_target" 2>/dev/null; then
			if [ "$is_dirty" = true ]; then
				# Merged but has uncommitted changes - protect it
				echo -e "  ${YELLOW}⚠️  DIRTY:${NC} $name ($branch_display) - merged but has uncommitted changes"
				pending+=("$name")
			else
				echo -e "  ${GREEN}✅ MERGED:${NC} $name ($branch_display)"
				to_remove+=("$name")
			fi
		else
			echo -e "  ${YELLOW}⏳ PENDING:${NC} $name ($branch_display)"
			pending+=("$name")
		fi
	done

	echo ""

	# If nothing to remove, exit
	if [ ${#to_remove[@]} -eq 0 ]; then
		echo -e "${GREEN}No worktrees to remove${NC}"
		echo -e "Kept: ${#pending[@]}"
		exit 0
	fi

	# Dry-run mode: just show what would be removed
	if [ "$dry_run" = true ]; then
		echo -e "${YELLOW}[DRY-RUN] Would remove ${#to_remove[@]} worktree(s):${NC}"
		for name in "${to_remove[@]}"; do
			echo "  - $name"
		done
		echo ""
		echo -e "Would keep: ${#pending[@]}"
		exit 0
	fi

	# Remove merged worktrees
	echo -e "${BLUE}Removing ${#to_remove[@]} worktree(s)...${NC}\n"

	local removed=0
	for name in "${to_remove[@]}"; do
		echo -e "${YELLOW}Removing: $name${NC}"
		if cmd_remove "$name" 2>&1; then
			removed=$((removed + 1))
		else
			# SAFETY: Only manually remove if directory is truly empty or has no git data
			local wt_dir="$WORKTREES_DIR/$name"
			if [ -d "$wt_dir" ]; then
				# Check if it has any files (besides .git)
				local file_count=$(find "$wt_dir" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
				local dir_count=$(find "$wt_dir" -maxdepth 1 -type d ! -name ".git" ! -name "." 2>/dev/null | wc -l | tr -d ' ')

				if [ "$file_count" -gt 0 ] || [ "$dir_count" -gt 0 ]; then
					echo -e "  ${RED}⛔ SAFETY: Cannot manually remove - directory has files${NC}"
					echo -e "  Use 'pwt remove $name -y' to force removal"
					continue
				fi

				# Empty or git-only directory - safe to remove
				rm -rf "$wt_dir" 2>/dev/null && {
					echo -e "  ${GREEN}✓ Removed empty/corrupted worktree${NC}"
					removed=$((removed + 1))
				}
			fi
		fi
		echo ""
	done

	echo -e "${GREEN}Done!${NC}"
	echo -e "  Removed: $removed"
	echo -e "  Kept:    ${#pending[@]}"
}

# Command: remove
# ============================================================
# pwt remove: what would be lost, looked at before anything runs
# ============================================================
#
# A folder is removed only when everything in it is held somewhere else,
# or kept in the trash and read back. Two kinds of folder hold different
# things: a linked worktree shares the main repository's refs, stash and
# objects (its branch outlives the folder), while a clone (`--clone`) is a
# repository of its own whose branches, commits and stash go with it.
#
# THE RULE: a question git cannot answer refuses. An error read as an empty
# answer ("no commits", "no changes") is how work was lost: every git call
# below is checked, and a failure stops the removal with git's own words.

# Runs git in <dir>; prints its output, or prints git's error and returns 1.
# Usage: _remove_ask <dir> <git args...>
_remove_ask() {
	local dir="$1" out
	shift
	if ! out=$(git -C "$dir" "$@" 2>&1); then
		printf '%s\n' "${out:-git $* failed}" | head -3 >&2
		return 1
	fi
	[ -n "$out" ] && printf '%s\n' "$out"
	return 0
}

# HEAD's commit, nothing for a branch with no commit yet (an unborn HEAD
# holds nothing), or an error when git cannot say which.
_remove_head_commit() {
	local dir="$1" commit
	if commit=$(git -C "$dir" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null); then
		printf '%s' "$commit"
		return 0
	fi
	git -C "$dir" symbolic-ref -q HEAD >/dev/null 2>&1 && return 0
	echo "HEAD names neither a commit nor a branch" >&2
	return 1
}

# Commits of a linked worktree that no ref of the repository holds (its
# detached HEAD's own): "sha subject" lines. Returns 1 when git cannot say.
_remove_linked_commits_held_nowhere() {
	local dir="$1" head
	head=$(_remove_head_commit "$dir") || return 1
	[ -n "$head" ] || return 0
	_remove_ask "$dir" log --format='%h %s' "$head" --not --glob='refs/*'
}

# Tips of a clone (branches, tags, a detached HEAD) that no ref of the MAIN
# repository holds: the clone's origin/* refs are copies, not proof (the
# branch they name may have been deleted there since). "ref sha subject"
# lines. Returns 1 when git cannot say.
_remove_clone_tips_held_nowhere() {
	local dir="$1" tips head
	if [ ! -d "$MAIN_APP" ] || ! git -C "$MAIN_APP" rev-parse --git-dir >/dev/null 2>&1; then
		echo "the main repository ($MAIN_APP) cannot be read" >&2
		return 1
	fi
	tips=$(_remove_ask "$dir" for-each-ref --format='%(objectname) %(refname:short)' refs/heads refs/tags) || return 1
	head=$(_remove_head_commit "$dir") || return 1
	if [ -n "$head" ] && ! git -C "$dir" symbolic-ref -q HEAD >/dev/null 2>&1; then
		tips="$tips"$'\n'"$head HEAD"
	fi
	local sha ref commit holders
	while read -r sha ref; do
		[ -n "$sha" ] || continue
		# A tag of a tree or a blob holds no commit.
		commit=$(git -C "$dir" rev-parse -q --verify "$sha^{commit}" 2>/dev/null) || continue
		if git -C "$MAIN_APP" cat-file -e "$commit^{commit}" 2>/dev/null; then
			holders=$(_remove_ask "$MAIN_APP" for-each-ref --count=1 --format='%(refname)' --contains "$commit") || return 1
			[ -n "$holders" ] && continue
		fi
		printf '%s %s\n' "$ref" "$(git -C "$dir" log -1 --format='%h %s' "$commit")"
	done <<<"$tips"
}

# The clone's own stash entries: a count, or an error.
_remove_clone_stash_count() {
	local dir="$1"
	git -C "$dir" rev-parse -q --verify refs/stash >/dev/null 2>&1 || {
		echo 0
		return 0
	}
	_remove_ask "$dir" rev-list --walk-reflogs --count refs/stash
}

# The git operation paused in <dir> (rebase, merge, cherry-pick, revert,
# bisect), with the command that settles it: "name<TAB>command".
_remove_paused_operation() {
	local dir="$1" path
	path=$(git -C "$dir" rev-parse --git-path rebase-merge 2>/dev/null)
	[[ "$path" == /* ]] || path="$dir/$path"
	if [ -d "$path" ] || [ -d "${path%rebase-merge}rebase-apply" ]; then
		printf 'rebase\tgit -C "%s" rebase --continue (or --abort)' "$dir"
		return 0
	fi
	local base="${path%rebase-merge}" op
	for op in MERGE_HEAD:merge CHERRY_PICK_HEAD:cherry-pick REVERT_HEAD:revert BISECT_LOG:bisect; do
		if [ -f "$base${op%%:*}" ]; then
			local verb="${op#*:}"
			case "$verb" in
			bisect) printf 'bisect\tgit -C "%s" bisect reset' "$dir" ;;
			*) printf '%s\tgit -C "%s" %s --continue (or --abort)' "$verb" "$dir" "$verb" ;;
			esac
			return 0
		fi
	done
	return 1
}

# Whether git has <dir> locked (`git worktree lock`): prints the reason.
_remove_lock_reason() {
	local dir="$1" real line found=false
	real=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
	while IFS= read -r line; do
		case "$line" in
		"worktree "*)
			found=false
			local listed="${line#worktree }"
			[ "$(cd "$listed" 2>/dev/null && pwd -P)" = "$real" ] && found=true
			;;
		locked*)
			if [ "$found" = true ]; then
				local reason="${line#locked}"
				printf '%s' "${reason# }"
				return 0
			fi
			;;
		esac
	done < <(git -C "$MAIN_APP" worktree list --porcelain 2>/dev/null)
	return 1
}

# Tracked files git is told not to look at: an edit under assume-unchanged
# (or skip-worktree outside a sparse checkout) is invisible to status, to
# the snapshot and to the patch. Prints "flag file" lines.
_remove_hidden_tracked() {
	local dir="$1" listing sparse=false
	listing=$(_remove_ask "$dir" ls-files -v) || return 1
	[ "$(git -C "$dir" config --bool core.sparseCheckout 2>/dev/null)" = true ] && sparse=true
	printf '%s\n' "$listing" | awk -v sparse="$sparse" '
		/^[a-z] / { print "assume-unchanged " substr($0, 3); next }
		/^S / && sparse != "true" { print "skip-worktree " substr($0, 3) }'
}

# Looks at <dir> and refuses, saying why and the command that settles it,
# when removing it would lose what the trash does not keep. <when> is what
# has happened so far ("nothing was run or removed" before anything runs,
# "nothing was removed" for the second look after teardown and hooks).
# --discard gives up commits and stash entries held nowhere else, and says
# so; it never skips the other refusals.
_remove_look() {
	local name="$1" dir="$2" kind="$3" discard="$4" when="${5:-nothing was run or removed}"
	local refused=false reason answer

	if [ "$kind" != clone ] && reason=$(_remove_lock_reason "$dir"); then
		pwt_error "⛔ $name is locked by git${reason:+ ($reason)}: $when."
		echo "  When nothing uses it any more: git worktree unlock \"$dir\"" >&2
		refused=true
	fi

	local paused
	if paused=$(_remove_paused_operation "$dir"); then
		pwt_error "⛔ A ${paused%%$'\t'*} is in progress in $name: $when."
		echo "  Finish it first: ${paused#*$'\t'}" >&2
		refused=true
	elif ! answer=$(_remove_ask "$dir" ls-files -u 2>&1); then
		pwt_error "⛔ git cannot read the index of $name: $when."
		printf '%s\n' "$answer" | sed 's/^/    /' >&2
		refused=true
	elif [ -n "$answer" ]; then
		pwt_error "⛔ $name has unresolved conflicts: $when."
		echo "  Resolve them (git -C \"$dir\" status), then remove." >&2
		refused=true
	fi

	local hidden
	if ! hidden=$(_remove_hidden_tracked "$dir" 2>&1); then
		pwt_error "⛔ git cannot list the tracked files of $name: $when."
		printf '%s\n' "$hidden" | sed 's/^/    /' >&2
		refused=true
	elif [ -n "$hidden" ]; then
		pwt_error "⛔ $name has tracked files git is told not to look at, so an edit in them could not be kept: $when."
		printf '%s\n' "$hidden" | head -10 | sed 's/^/    /' >&2
		echo "  Let git see them: git -C \"$dir\" update-index --no-assume-unchanged --no-skip-worktree <file>" >&2
		refused=true
	fi

	local commits stashes=0
	if [ "$kind" = clone ]; then
		if ! commits=$(_remove_clone_tips_held_nowhere "$dir" 2>&1) ||
			! stashes=$(_remove_clone_stash_count "$dir" 2>&1); then
			pwt_error "⛔ git cannot say which commits of $name exist elsewhere: $when."
			printf '%s\n' "$commits$stashes" | grep -v '^[0-9]*$' | head -3 | sed 's/^/    /' >&2
			refused=true
			commits="" stashes=0
		fi
	elif ! commits=$(_remove_linked_commits_held_nowhere "$dir" 2>&1); then
		pwt_error "⛔ git cannot say which commits of $name exist elsewhere: $when."
		printf '%s\n' "$commits" | head -3 | sed 's/^/    /' >&2
		refused=true
		commits=""
	fi
	case "$stashes" in *[!0-9]* | "") stashes=0 ;; esac
	if [ -n "$commits" ] || [ "$stashes" -gt 0 ]; then
		if [ "$discard" = true ]; then
			echo -e "${YELLOW}--discard: these are lost with the folder:${NC}"
			[ -n "$commits" ] && printf '%s\n' "$commits" | sed 's/^/  /'
			[ "$stashes" -gt 0 ] && echo "  $stashes stash entries of the clone"
		else
			local count
			count=$(printf '%s\n' "$commits" | grep -c . || true)
			if [ "$count" -gt 0 ]; then
				if [ "$kind" = clone ]; then
					pwt_error "⛔ $name holds work that exists nowhere else (no ref of the main repository holds it): $when."
				else
					pwt_error "⛔ $name holds $count commit(s) that exist nowhere else: $when."
				fi
				printf '%s\n' "$commits" | head -10 | sed 's/^/    /' >&2
				if [ "$kind" = clone ]; then
					echo "  Keep them in the main repository: git -C \"$dir\" push origin <branch> (for each one)" >&2
				else
					echo "  Keep them on a branch: git -C \"$dir\" branch <new-branch>" >&2
				fi
			fi
			if [ "$stashes" -gt 0 ]; then
				pwt_error "⛔ $name is a clone with $stashes stash entries of its own: they go with the folder."
				echo "  Apply or drop them first: git -C \"$dir\" stash list" >&2
			fi
			echo "  Or give them up: pwt remove $name --discard" >&2
			refused=true
		fi
	fi

	[ "$refused" = false ]
}

# Ignored files are not kept (they are not git's): name them, so nobody
# learns of a lost .env afterwards.
_remove_name_ignored() {
	local dir="$1" ignored count
	ignored=$(git -C "$dir" ls-files --others --ignored --exclude-standard --directory 2>/dev/null)
	[ -n "$ignored" ] || return 0
	count=$(printf '%s\n' "$ignored" | grep -c .)
	echo -e "${YELLOW}Ignored by git, not kept ($count):${NC} $(printf '%s\n' "$ignored" | head -8 | tr '\n' ' ')$([ "$count" -gt 8 ] && echo "…")"
}

# What the folder holds, by content: the tree of a fresh snapshot of the
# tracked files, and a hash per new file (links by target). Two of these
# are equal only when nothing was written in between: a list of changed
# file names misses a file changed again, and a status that hides new files
# (status.showUntrackedFiles=no) misses a new one. Returns 1 when git
# cannot answer.
_remove_fingerprint() {
	local dir="$1" snapshot tree file
	snapshot=$(_remove_ask "$dir" stash create) || return 1
	if [ -n "$snapshot" ]; then
		tree=$(_remove_ask "$dir" rev-parse "$snapshot^{tree}") || return 1
	elif git -C "$dir" rev-parse -q --verify 'HEAD^{tree}' >/dev/null 2>&1; then
		tree=$(_remove_ask "$dir" rev-parse 'HEAD^{tree}') || return 1
	else
		tree=$(_remove_ask "$dir" write-tree) || return 1
	fi
	printf 'tree %s\n' "$tree"
	local listing
	listing=$(mktemp "${TMPDIR:-/tmp}/pwt-print.XXXXXX")
	if ! git -C "$dir" ls-files -z --others --exclude-standard >"$listing" 2>/dev/null; then
		rm -f "$listing"
		echo "git cannot list the new files" >&2
		return 1
	fi
	while IFS= read -r -d '' file; do
		if [ -L "$dir/$file" ]; then
			printf 'link %s %s\n' "$(readlink "$dir/$file")" "$file"
		elif [ -f "$dir/$file" ]; then
			printf 'new %s %s\n' "$(git -C "$dir" hash-object --no-filters -- "$file" 2>/dev/null || echo unreadable)" "$file"
		fi
	done <"$listing"
	rm -f "$listing"
}

# The patch is written the same way whatever the person's git config says
# (diff.noprefix, color.ui=always, an external diff or a textconv driver
# would each make one `git apply` cannot read).
_remove_plain_diff() {
	local dir="$1"
	shift
	git -C "$dir" -c diff.noprefix=false -c diff.mnemonicPrefix=false -c color.ui=never -c color.diff=never \
		diff --binary --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/ "$@"
}

# Keeps what is unsaved in the trash BEFORE anything else runs, and reads it
# back: tracked changes as a snapshot commit held by a ref of the MAIN
# repository (refs/pwt/trash/<name>/<time>; a clone's own ref would go with
# the clone), never the stash, which is one list shared by every worktree of
# a repository; a patch proved by applying it to a scratch index and finding
# the snapshot's tree; new files copied under any name, links as links.
# Returns non-zero, having removed nothing, on any failure.
_remove_backup() {
	local name="$1" dir="$2" kind="$3"
	local backup_dir="$PWT_DIR/trash"
	local timestamp
	timestamp=$(date +%Y%m%d_%H%M%S)
	local backup_name="${name}_${timestamp}"

	if ! mkdir -p "$backup_dir" 2>/dev/null || [ ! -w "$backup_dir" ]; then
		pwt_error "⛔ Backup failed: cannot write $backup_dir. Nothing was removed."
		return 1
	fi

	local meta_branch meta_base meta_port meta_desc
	meta_branch=$(get_metadata "$name" "branch" 2>/dev/null)
	[ -n "$meta_branch" ] || meta_branch=$(git -C "$dir" branch --show-current 2>/dev/null)
	meta_base=$(get_metadata "$name" "base" 2>/dev/null)
	meta_port=$(get_metadata "$name" "port" 2>/dev/null)
	meta_desc=$(get_metadata "$name" "description" 2>/dev/null)
	if ! {
		printf 'worktree=%s\n' "$(_state_escape "$name")"
		printf 'branch=%s\n' "$(_state_escape "$meta_branch")"
		printf 'base=%s\n' "$(_state_escape "$meta_base")"
		printf 'port=%s\n' "$meta_port"
		printf 'description=%s\n' "$(_state_escape "$meta_desc")"
		printf 'project=%s\n' "$(_state_escape "$CURRENT_PROJECT")"
		printf 'timestamp=%s\n' "$timestamp"
		printf 'date=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
	} >"$backup_dir/${backup_name}.trash" 2>/dev/null; then
		pwt_error "⛔ Backup failed: cannot write $backup_dir/${backup_name}.trash. Nothing was removed."
		return 1
	fi
	echo -e "  ${CYAN}✓ Metadata saved to ~/.pwt/trash/${backup_name}.trash${NC}"

	# Tracked changes: a snapshot commit (`git stash create` writes the
	# commit and leaves the stash list alone).
	local snapshot answer
	if ! snapshot=$(git -C "$dir" stash create "pwt-backup-$timestamp" 2>&1); then
		pwt_error "⛔ Backup failed: git could not snapshot the tracked changes of $name. Nothing was removed."
		printf '%s\n' "$snapshot" | head -3 | sed 's/^/    /' >&2
		return 1
	fi
	if [ -n "$snapshot" ]; then
		local ref="refs/pwt/trash/$name/$timestamp"
		local patch="$backup_dir/${backup_name}.patch"
		# Held in the main repository, whichever kind the folder is.
		if [ "$kind" = clone ]; then
			answer=$(git -C "$dir" push -q --no-verify "$MAIN_APP" "$snapshot:$ref" 2>&1)
		else
			answer=$(git -C "$dir" update-ref "$ref" "$snapshot" 2>&1)
		fi || {
			pwt_error "⛔ Backup failed: the snapshot of $name could not be kept in the main repository. Nothing was removed."
			printf '%s\n' "$answer" | head -3 | sed 's/^/    /' >&2
			return 1
		}
		if ! _remove_plain_diff "$dir" HEAD "$snapshot" >"$patch" 2>/dev/null || [ ! -s "$patch" ]; then
			pwt_error "⛔ Backup failed: the tracked changes of $name could not be written to $patch. Nothing was removed."
			return 1
		fi
		# Read back: the patch on HEAD must give the snapshot's tree.
		local scratch tree
		scratch=$(mktemp "${TMPDIR:-/tmp}/pwt-index.XXXXXX")
		if ! GIT_INDEX_FILE="$scratch" git -C "$dir" read-tree HEAD 2>/dev/null ||
			! GIT_INDEX_FILE="$scratch" git -C "$dir" apply --cached "$patch" 2>/dev/null ||
			! tree=$(GIT_INDEX_FILE="$scratch" git -C "$dir" write-tree 2>/dev/null) ||
			[ "$tree" != "$(git -C "$dir" rev-parse "$snapshot^{tree}" 2>/dev/null)" ]; then
			rm -f "$scratch"
			pwt_error "⛔ Backup failed: the patch of $name does not give back its changes when applied. Nothing was removed."
			return 1
		fi
		rm -f "$scratch"
		echo -e "  ${CYAN}✓ Tracked changes backed up and read back: ~/.pwt/trash/${backup_name}.patch (and $ref)${NC}"
	fi

	# New files, by NUL-separated name (a space, an accent or a newline in a
	# name is still a name), links copied as links, each one read back.
	local untracked_backup="$backup_dir/${backup_name}_untracked" file copied=0 listing
	listing=$(mktemp "${TMPDIR:-/tmp}/pwt-new.XXXXXX")
	if ! git -C "$dir" ls-files -z --others --exclude-standard >"$listing" 2>/dev/null; then
		rm -f "$listing"
		pwt_error "⛔ Backup failed: git cannot list the new files of $name. Nothing was removed."
		return 1
	fi
	while IFS= read -r -d '' file; do
		[ -e "$dir/$file" ] || [ -L "$dir/$file" ] || continue
		if ! mkdir -p "$untracked_backup/$(dirname "$file")" 2>/dev/null ||
			! cp -P -p "$dir/$file" "$untracked_backup/$file" 2>/dev/null; then
			rm -f "$listing"
			pwt_error "⛔ Backup failed: could not copy '$file' to the trash. Nothing was removed."
			return 1
		fi
		if [ -L "$dir/$file" ]; then
			[ "$(readlink "$dir/$file")" = "$(readlink "$untracked_backup/$file")" ] || {
				rm -f "$listing"
				pwt_error "⛔ Backup failed: the copy of the link '$file' differs. Nothing was removed."
				return 1
			}
		elif ! cmp -s "$dir/$file" "$untracked_backup/$file"; then
			rm -f "$listing"
			pwt_error "⛔ Backup failed: the copy of '$file' differs from the file. Nothing was removed."
			return 1
		fi
		copied=$((copied + 1))
	done <"$listing"
	rm -f "$listing"
	if [ "$copied" -gt 0 ]; then
		echo -e "  ${CYAN}✓ $copied new file(s) backed up and read back: ~/.pwt/trash/${backup_name}_untracked/${NC}"
	fi
	return 0
}

cmd_remove() {
	local name=""
	local with_branch=false
	local force_branch=false
	local kill_port=false
	local kill_delegations=""
	local auto_yes=false
	local discard=false

	# Parse arguments
	while [ $# -gt 0 ]; do
		case "$1" in
		--with-branch)
			with_branch=true
			shift
			;;
		--force-branch)
			with_branch=true
			force_branch=true
			shift
			;;
		--kill-port)
			kill_port=true
			shift
			;;
		--kill-all)
			kill_port=true
			kill_delegations="${kill_delegations}${kill_delegations:+ }server"
			shift
			;;
		--kill-*)
			local kill_target="${1#--kill-}"
			kill_target="${kill_target//-/_}"
			if [ -z "$kill_target" ]; then
				pwt_error "Error: Missing command name for --kill-<command>"
				exit 1
			fi
			kill_delegations="${kill_delegations}${kill_delegations:+ }$kill_target"
			shift
			;;
		-y | --yes)
			auto_yes=true
			shift
			;;
		--discard)
			discard=true
			shift
			;;
		-h | --help)
			echo "Usage: pwt remove|rm [worktree] [options]"
			echo ""
			echo "Arguments:"
			echo "  worktree        Worktree name (default: current)"
			echo "  @               Not allowed (cannot remove main app)"
			echo ""
			echo "Options:"
			echo "  --with-branch     Also delete the branch (if merged)"
			echo "  --force-branch    Force delete the branch (even if not merged)"
			echo "  --kill-port       Kill processes using the port"
			echo "  --kill-<command>  Run Pwtfile <command> --kill before removal"
			echo "  --kill-all        Run Pwtfile server --kill and kill port processes"
			echo "  -y, --yes         Skip confirmation prompts (the backup still runs)"
			echo "  --discard         Remove even when commits or a clone's stash entries"
			echo "                    exist nowhere else: they are lost, and named"
			echo "  -h, --help        Show this help"
			echo ""
			echo "Safety: before anything runs, remove refuses a worktree locked by git,"
			echo "one in the middle of a rebase, merge, cherry-pick, revert or bisect, with"
			echo "conflicts or files hidden by assume-unchanged/skip-worktree, any question"
			echo "git cannot answer, and commits or a clone's stash entries that no ref of"
			echo "the main repository holds; it looks again before the folder goes. Unsaved changes and"
			echo "new files are backed up to ~/.pwt/trash/ and read back before any hook or"
			echo "teardown runs (pwt restore brings them back). Ignored files are named,"
			echo "not kept."
			return 0
			;;
		-*)
			echo -e "${RED}Unknown option: $1${NC}"
			exit 1
			;;
		*)
			name="$1"
			shift
			;;
		esac
	done

	# If no name, try to use current worktree
	if [ -z "$name" ]; then
		if [ -n "${PWT_WORKTREE:-}" ]; then
			name="$PWT_WORKTREE"
		elif [[ "$PWD" == *"-worktrees/"* ]]; then
			name=$(basename "$PWD")
		else
			pwt_error "Error: Not in a worktree. Specify target."
			echo "Usage: pwt remove [worktree] [--with-branch] [--force-branch]"
			exit 1
		fi
		echo -e "${BLUE}Removing current worktree: $name${NC}"
	fi

	# Normalize name: strip trailing slash (from shell completion)
	name="${name%/}"

	# Protect main app from removal
	if [ "$name" = "@" ]; then
		pwt_error "Error: Cannot remove the main application."
		echo "Use 'git' commands directly if you need to modify the main repository."
		exit 1
	fi

	local worktree_dir="$WORKTREES_DIR/$name"

	# Try partial match if exact name not found
	if [ ! -d "$worktree_dir" ]; then
		local matches=()
		for dir in "$WORKTREES_DIR"/*/; do
			[ -d "$dir" ] || continue
			local dname=$(basename "$dir")
			if [[ "$dname" == *"$name"* ]]; then
				matches+=("$dname")
			fi
		done
		if [ ${#matches[@]} -eq 1 ]; then
			name="${matches[0]}"
			worktree_dir="$WORKTREES_DIR/$name"
			echo -e "${DIM}Matched: $name${NC}"
		elif [ ${#matches[@]} -gt 1 ]; then
			pwt_error "Error: Ambiguous match for '$name':"
			for m in "${matches[@]}"; do
				echo "  $m" >&2
			done
			exit 1
		else
			pwt_error "Error: Worktree not found: $name"
			exit 1
		fi
	fi

	# Get port from metadata, fallback to extracting from name
	local port=$(get_metadata "$name" "port")
	if [ -z "$port" ]; then
		# Legacy: extract from directory name if ends with -XXXX
		if [[ "$name" =~ -([0-9]{4})$ ]]; then
			port="${BASH_REMATCH[1]}"
		fi
	fi

	# Set context early so opt-in cleanup hooks can inspect the target worktree.
	local branch=$(get_metadata "$name" "branch")
	local base=$(get_metadata "$name" "base")
	local desc=$(get_metadata "$name" "description")
	export PWT_WORKTREE="$name"
	export PWT_WORKTREE_PATH="$worktree_dir"
	export PWT_BRANCH="$branch"
	export PWT_PORT="$port"
	export PWT_TICKET="$name" # User can customize via Pwtfile
	export PWT_BASE="$base"
	export PWT_DESC="$desc"
	export PWT_PROJECT="$CURRENT_PROJECT"
	export MAIN_APP="$MAIN_APP"

	# THE LOOK, before anything runs (a kill delegation, teardown, a hook):
	# what removing this folder would lose that the trash does not keep.
	local workspace_mode=$(get_metadata "$name" "mode")
	workspace_mode="${workspace_mode:-worktree}" # Default to worktree for backwards compatibility
	[ -d "$worktree_dir/.git" ] && workspace_mode=clone
	if [ -d "$worktree_dir" ]; then
		_remove_look "$name" "$worktree_dir" "$workspace_mode" "$discard" || exit 1
		_remove_name_ignored "$worktree_dir"
	fi

	# SAFETY: Check for uncommitted changes BEFORE any destructive step.
	# This confirmation used to come after the --kill delegations, so an
	# aborted remove had already killed the worktree's servers/workers.
	local has_changes=false
	local changes_detail=""

	local porcelain_status=""
	if [ -d "$worktree_dir" ]; then
		# A status git cannot give is not "clean" (a broken index once read
		# as nothing to keep): refuse, with git's words.
		if ! porcelain_status=$(git -C "$worktree_dir" status --porcelain --untracked-files=all 2>&1); then
			pwt_error "⛔ git cannot read the state of $name: nothing was run or removed."
			printf '%s\n' "$porcelain_status" | head -3 | sed 's/^/    /' >&2
			exit 1
		fi
		local untracked_count=$(git -C "$worktree_dir" ls-files --others --exclude-standard 2>/dev/null | wc -l | tr -d ' ')
		local staged_count=$(git -C "$worktree_dir" diff --cached --name-only 2>/dev/null | wc -l | tr -d ' ')
		local modified_count=$(git -C "$worktree_dir" diff --name-only 2>/dev/null | wc -l | tr -d ' ')

		if [ -n "$porcelain_status" ] || [ "$untracked_count" -gt 0 ] || [ "$staged_count" -gt 0 ] || [ "$modified_count" -gt 0 ]; then
			has_changes=true
			changes_detail="staged=$staged_count, modified=$modified_count, untracked=$untracked_count"
		fi
	fi

	if [ "$has_changes" = true ]; then
		echo -e "${RED}⚠️  WARNING: Worktree has uncommitted changes!${NC}"
		echo -e "    ${changes_detail}"
		echo ""
		git -C "$worktree_dir" status --short 2>/dev/null | head -10
		echo ""

		if [ "$auto_yes" = true ]; then
			echo -e "${YELLOW}Proceeding due to -y flag: the changes are backed up to ~/.pwt/trash first (pwt restore)${NC}"
		elif [ -t 0 ]; then
			# Interactive terminal - ask for confirmation
			if ! confirm_action "Remove this worktree? Its changes are backed up to ~/.pwt/trash first (pwt restore)."; then
				echo -e "${GREEN}Aborted. Worktree preserved.${NC}"
				exit 1
			fi
		else
			# Non-interactive - refuse to proceed
			echo -e "${RED}⛔ SAFETY: Cannot remove dirty worktree non-interactively${NC}"
			echo "Use 'pwt remove $name -y' to force removal"
			exit 1
		fi
	fi

	# SAFETY: the backup is made and read back BEFORE anything else runs: a
	# teardown or pre-remove hook may drop databases, and a kill delegation
	# stops servers, and neither can be undone if the backup then fails.
	if [ "$has_changes" = true ] && [ -d "$worktree_dir" ]; then
		_remove_backup "$name" "$worktree_dir" "$workspace_mode" || exit 1
	fi
	# What the backup saw, by content, for the second look below.
	local print_before=""
	if [ -d "$worktree_dir" ] && ! print_before=$(_remove_fingerprint "$worktree_dir" 2>&1); then
		pwt_error "⛔ git cannot read the content of $name: nothing was run or removed."
		printf '%s\n' "$print_before" | head -3 | sed 's/^/    /' >&2
		exit 1
	fi

	local kill_target
	for kill_target in $kill_delegations; do
		if ! [[ "$kill_target" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
			pwt_error "Error: Invalid Pwtfile kill delegation: $kill_target"
			exit 1
		fi
		if ! has_pwtfile_command "$kill_target"; then
			pwt_error "Error: Pwtfile command '$kill_target' not found for --kill-$kill_target"
			exit 1
		fi

		local old_pwt_args="${PWT_ARGS:-}"
		local old_pwt_argc="${PWT_ARGC:-0}"
		local old_pwt_kill_target="${PWT_KILL_TARGET:-}"

		export PWT_ARGS="--kill"
		export PWT_ARGC=1
		export PWT_KILL_TARGET="$kill_target"
		PWT_ARGV=("--kill")
		run_pwtfile "$kill_target"

		export PWT_ARGS="$old_pwt_args"
		export PWT_ARGC="$old_pwt_argc"
		export PWT_KILL_TARGET="$old_pwt_kill_target"
		PWT_ARGV=()
	done

	# Detect processes on port (generic - no framework-specific checks)
	local port_pids=""
	local port_info=""
	if [ -n "$port" ] && [[ "$port" =~ ^[0-9]+$ ]] && can_name_port_owners; then
		local pids_on_port=$(get_pids_on_port "$port")
		for pid in $pids_on_port; do
			# A system daemon must never block a removal, and must never
			# be offered up to --kill-port: macOS AirPlay Receiver holds
			# 5000 and 7000, and kill -9 on it is not what removing a
			# worktree meant
			port_pid_is_system "$pid" && continue
			local proc_name=$(ps -p "$pid" -o comm= 2>/dev/null || echo "unknown")
			local proc_cmd=$(ps -p "$pid" -o args= 2>/dev/null || echo "unknown")
			port_pids="${port_pids}${port_pids:+ }$pid"
			port_info="${port_info}  PID $pid ($proc_name): $proc_cmd\n"
		done
	fi

	# Handle blocking processes
	if [ -n "$port_pids" ]; then
		if [ "$kill_port" = true ] || [ -n "$kill_delegations" ]; then
			echo -e "${YELLOW}Processes on port $port:${NC}"
			echo -e "$port_info"
			if [ "$auto_yes" = true ] || confirm_action "Kill these processes?"; then
				echo "$port_pids" | xargs kill -9 2>/dev/null || true
				sleep 1
				echo -e "  ${GREEN}✓ Port $port freed${NC}"
			else
				echo -e "${RED}Aborted.${NC}"
				exit 1
			fi
		else
			pwt_error "Error: Processes detected on port $port:"
			echo -e "$port_info"
			echo ""
			echo "Options:"
			echo "  pwt remove $name --kill-port    # Kill port processes"
			echo "  pwt remove $name --kill-port -y # Kill without confirmation"
			exit 1
		fi
	fi

	echo -e "${YELLOW}Removing worktree: $name${NC}"

	# Run Pwtfile teardown (if exists), then hook
	# (Pwtfile handles project-specific cleanup like databases)
	run_pwtfile "teardown"
	run_hook "pre-remove"

	# Removing the current worktree: fall back to the previous one (or main)
	# so the stable 'current' path keeps working for prompts/editors.
	local current_wt=$(get_current_from_symlink 2>/dev/null)
	if [ "$name" = "$current_wt" ]; then
		local fallback_wt=$(get_previous 2>/dev/null)
		if [ -z "$fallback_wt" ] || [ "$fallback_wt" = "$name" ] || ! get_worktree_path "$fallback_wt" >/dev/null 2>&1; then
			fallback_wt="@"
		fi
		if set_current_worktree "$fallback_wt" 2>/dev/null; then
			echo -e "  ${CYAN}current → $fallback_wt (was $name)${NC}"
		else
			clear_current_symlink
			echo -e "  ${CYAN}Cleared current symlink${NC}"
		fi
	fi

	# THE SECOND LOOK, right before the folder goes: teardown, the
	# pre-remove hook or a kill delegation may have made a commit or a file
	# since the backup, and nothing would keep it.
	if [ -d "$worktree_dir" ]; then
		_remove_look "$name" "$worktree_dir" "$workspace_mode" "$discard" "nothing was removed" || exit 1
		local print_after
		if ! print_after=$(_remove_fingerprint "$worktree_dir" 2>&1); then
			pwt_error "⛔ git cannot read the content of $name after teardown: nothing was removed."
			printf '%s\n' "$print_after" | head -3 | sed 's/^/    /' >&2
			exit 1
		fi
		if [ "$print_after" != "$print_before" ]; then
			pwt_error "⛔ $name changed after its backup (teardown, the pre-remove hook or a kill delegation): nothing was removed."
			diff <(printf '%s\n' "$print_before") <(printf '%s\n' "$print_after") | grep '^[<>] new\|^[<>] link' |
				sed 's/^> [a-z]* [^ ]* /    now: /; s/^< [a-z]* [^ ]* /    was: /' | head -10 >&2
			git -C "$worktree_dir" status --short --untracked-files=all 2>/dev/null | head -10 | sed 's/^/    /' >&2
			echo "  Look at it, then remove again." >&2
			exit 1
		fi
	fi

	if [ "$workspace_mode" = "clone" ]; then
		rm -rf "$worktree_dir"
		echo -e "${GREEN}✓ Clone removed${NC}"
	else
		cd "$MAIN_APP"
		git worktree remove "$worktree_dir" --force
		echo -e "${GREEN}✓ Worktree removed${NC}"
	fi

	# Remove metadata
	remove_metadata "$name"
	clear_list_cache # Invalidate cache so next list won't show removed worktree

	# Delete branch if requested
	if [ "$with_branch" = true ] && [ -n "$branch" ]; then
		# Validate branch exists (locally or remotely)
		local branch_exists=false
		if git rev-parse --verify "$branch" >/dev/null 2>&1; then
			branch_exists=true
		elif git rev-parse --verify "origin/$branch" >/dev/null 2>&1; then
			branch_exists=true
		fi

		if [ "$branch_exists" = false ]; then
			echo -e "${YELLOW}Branch '$branch' not found (local or remote)${NC}"
			return 0
		fi

		# Check if branch is merged (unless forcing)
		if [ "$force_branch" = false ]; then
			local target_branch="${DEFAULT_BRANCH:-master}"
			if ! git branch --merged "$target_branch" 2>/dev/null | grep -q "^[[:space:]]*${branch}$"; then
				echo -e "${YELLOW}Branch '$branch' is not merged into $target_branch. Use --force-branch to delete anyway.${NC}"
				return 0
			fi
		fi

		# Delete local branch
		if git rev-parse --verify "$branch" >/dev/null 2>&1; then
			if git branch -D "$branch" 2>/dev/null; then
				echo -e "${GREEN}✓ Local branch deleted: $branch${NC}"
			fi
		fi

		# Delete remote branch
		if git rev-parse --verify "origin/$branch" >/dev/null 2>&1; then
			if git push origin --delete "$branch" 2>/dev/null; then
				echo -e "${GREEN}✓ Remote branch deleted: origin/$branch${NC}"
			fi
		fi
	fi
}

# pwt repoint <worktree> <ref> [--stop] [--progress json]
# Move an existing worktree to another commit, detached, keeping everything
# that made it expensive to build: its port, metadata, databases, caches,
# installed dependencies. Only the files that differ are rewritten, and the
# Pwtfile's repoint() redoes only the steps whose inputs changed:
#
#   repoint() {
#       pwt_changed Gemfile.lock && pwt_step deps bundle install
#       pwt_changed db/schema.rb 'db/migrate/*' && pwt_step db bin/rails db:prepare
#       return 0
#   }
#
# repoint() sees PWT_CHANGED_FILES (one path per line), PWT_PREVIOUS_COMMIT
# and the usual PWT_* variables. Progress goes to state/<project>/<wt>.repoint.jsonl,
# the same line format as a server boot.
cmd_repoint() {
	local target="" ref="" stop=false progress_json=false
	while [ $# -gt 0 ]; do
		case "$1" in
		--stop)
			stop=true
			shift
			;;
		--progress | --progress=*)
			local fmt
			if [ "$1" = "--progress" ]; then
				fmt="${2:-}"
				shift 2 || shift
			else
				fmt="${1#--progress=}"
				shift
			fi
			if [ "$fmt" != json ]; then
				pwt_error "Error: --progress takes 'json' (got '$fmt')"
				return $EXIT_USAGE
			fi
			progress_json=true
			;;
		-h | --help)
			echo "Usage: pwt repoint <worktree> <ref> [--stop] [--progress json]"
			echo ""
			echo "Check out <ref> (commit, tag, branch) detached in an existing worktree,"
			echo "keeping its port, metadata, databases and caches. Then runs the"
			echo "Pwtfile's repoint() with PWT_CHANGED_FILES, so it redoes only the steps"
			echo "whose inputs changed (pwt_changed <glob...> && pwt_step <name> <cmd>)."
			echo ""
			echo "Options:"
			echo "  --stop            Stop the worktree's pwt server and jobs first"
			echo "                    (otherwise a running one is a conflict, exit 4)"
			echo "  --progress json   Stream the steps as JSON lines on stdout"
			echo ""
			echo "Refuses (exit 4) with uncommitted changes to tracked files."
			return 0
			;;
		-*)
			pwt_error "Unknown option: $1"
			return $EXIT_USAGE
			;;
		*)
			if [ -z "$target" ]; then
				target="$1"
			elif [ -z "$ref" ]; then
				ref="$1"
			else
				pwt_error "Error: unexpected argument: $1"
				return $EXIT_USAGE
			fi
			shift
			;;
		esac
	done
	if [ -z "$target" ] || [ -z "$ref" ]; then
		pwt_error "Usage: pwt repoint <worktree> <ref> [--stop] [--progress json]"
		return $EXIT_USAGE
	fi
	if [ "$target" = "@" ]; then
		pwt_error "Error: repoint moves a worktree; the main app (@) is not one"
		return $EXIT_USAGE
	fi
	local path name
	path=$(resolve_worktree_path "$target" 2>/dev/null || true)
	if [ -z "$path" ] || [ ! -d "$path" ]; then
		pwt_error "Error: Worktree not found: $target"
		return $EXIT_NOT_FOUND
	fi
	name=$(basename "$path")

	[ "$progress_json" = true ] && exec 3>&1 1>&2

	# Nothing may be using the files about to change
	load_module jobs
	local f running=""
	for f in "${PWT_JOBS_DIR:-$PWT_DIR/jobs}"/*.job; do
		[ -f "$f" ] || continue
		[ "$(state_get "$f" "project")" = "$CURRENT_PROJECT" ] || continue
		[ "$(state_get "$f" "worktree")" = "$name" ] || continue
		[ "$(state_get "$f" "status")" = running ] || continue
		local jid
		jid=$(state_get "$f" "id")
		_is_job_alive "$jid" && running="${running:+$running }$jid"
	done
	if [ -n "$running" ]; then
		if [ "$stop" != true ]; then
			pwt_error "Error: $name has running pwt jobs: $running"
			echo "  Stop them first, or pass --stop: pwt repoint $name $ref --stop" >&2
			return $EXIT_CONFLICT
		fi
		local jid
		for jid in $running; do
			_stop_job "$jid" >/dev/null || true
		done
		echo "Stopped: $running"
	fi
	local port
	port=$(get_metadata "$name" "port")
	if [[ "$port" =~ ^[0-9]+$ ]] && _boot_port_open "$port"; then
		pwt_error "Error: something still listens on port $port for $name (a foreground server?)"
		echo "  Stop it where it runs, then repoint." >&2
		return $EXIT_CONFLICT
	fi
	# A typechange alone (" T": a tracked file a Pwtfile setup replaced with
	# a symlink) is not a local edit; if that file differs between the two
	# commits, git checkout refuses on its own below.
	local dirty
	dirty=$(git -C "$path" status --porcelain --untracked-files=no 2>/dev/null | grep -v '^ T ' || true)
	if [ -n "$dirty" ]; then
		pwt_error "Error: $name has uncommitted changes to tracked files"
		echo "  Commit, stash or discard them first: pwt run $name git status" >&2
		return $EXIT_CONFLICT
	fi

	# Resolve the target; fetch it by name when this clone lacks it
	local new_commit
	new_commit=$(git -C "$path" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true)
	if [ -z "$new_commit" ] && git -C "$path" remote get-url origin >/dev/null 2>&1; then
		if git -C "$path" fetch origin "${ref#origin/}" --quiet 2>/dev/null; then
			new_commit=$(git -C "$path" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null ||
				git -C "$path" rev-parse --verify --quiet "FETCH_HEAD^{commit}" 2>/dev/null || true)
		fi
	fi
	if [ -z "$new_commit" ]; then
		pwt_error "Error: Ref not found: $ref"
		return $EXIT_NOT_FOUND
	fi

	local old_commit
	old_commit=$(git -C "$path" rev-parse HEAD 2>/dev/null || true)

	# Progress record (same format as a boot; repoint is the outer step)
	local file
	file="$PWT_DIR/state/$CURRENT_PROJECT/$name.repoint.jsonl"
	mkdir -p "$(dirname "$file")"
	: >|"$file"
	export PWT_BOOT_FILE="$file"
	export PWT_PROJECT="$CURRENT_PROJECT" PWT_WORKTREE="$name" PWT_WORKTREE_PATH="$path" PWT_PORT="$port"
	local follow_pid=""
	if [ "$progress_json" = true ]; then
		_boot_follow "$file" 86400 repoint >&3 &
		follow_pid=$!
	fi
	local t_all t0
	t_all=$(_pwt_now_ms)
	_boot_emit repoint start "" "${old_commit:0:12}..${new_commit:0:12}"

	t0=$(_pwt_now_ms)
	_boot_emit checkout start "" ""
	local checkout_err
	if ! checkout_err=$(git -C "$path" checkout --detach --quiet "$new_commit" 2>&1); then
		printf '%s\n' "$checkout_err" >&2
		_boot_emit checkout fail $(($(_pwt_now_ms) - t0)) "$(printf '%s' "$checkout_err" | head -3)"
		_boot_emit repoint fail $(($(_pwt_now_ms) - t_all)) "git checkout failed"
		[ -n "$follow_pid" ] && wait "$follow_pid" 2>/dev/null
		return $EXIT_ERROR
	fi
	local changed count=0
	changed=$(git -C "$path" diff --name-only "$old_commit" "$new_commit" 2>/dev/null || true)
	[ -n "$changed" ] && count=$(printf '%s\n' "$changed" | grep -c .)
	_boot_emit checkout done $(($(_pwt_now_ms) - t0)) "$count files changed"

	# Metadata: still this worktree, now detached at the new commit
	local meta="$PWT_DIR/state/$CURRENT_PROJECT/$name.meta"
	state_set "$meta" "branch" ""
	state_set "$meta" "base" "$ref"
	state_set "$meta" "base_commit" "$(git -C "$path" rev-parse --short "$new_commit")"
	state_set "$meta" "repointed_at" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	events_append "$CURRENT_PROJECT" "$name" "repoint" "from=${old_commit:0:12} to=${new_commit:0:12} files=$count"

	local rc=0
	if has_pwtfile_command "repoint"; then
		export PWT_CHANGED_FILES="$changed"
		export PWT_PREVIOUS_COMMIT="$old_commit"
		export PWT_BRANCH=""
		run_pwtfile "repoint" || rc=$?
	else
		_boot_emit hooks skip "" "no repoint() in Pwtfile"
	fi
	if [ "$rc" -eq 0 ]; then
		_boot_emit repoint done $(($(_pwt_now_ms) - t_all)) ""
	else
		_boot_emit repoint fail $(($(_pwt_now_ms) - t_all)) "repoint() exited $rc"
	fi
	[ -n "$follow_pid" ] && wait "$follow_pid" 2>/dev/null

	echo -e "${GREEN}✓${NC} $name at $(git -C "$path" rev-parse --short HEAD) ($ref), $count files changed"
	[ -n "$running" ] && echo "  Start it again: pwt server $name --bg (or let the router wake it)"
	[ "$rc" -eq 0 ] || return $EXIT_ERROR
	return 0
}
