# pwt - Power Worktrees bash completion
# Install: source this file or add to /etc/bash_completion.d/

_pwt_commands="init create add track adopt setup list ls tree skill cd use current info show remove rm server s sleep wake gateway servers router repoint run environment for-each editor e diff copy repair fix auto-remove cleanup restore patch fix-port doctor state meta m project config port ports plugin setup-shell shell-init steps step alias jobs logs self versions help version"

_pwt_meta_actions="list show set unset import"
_pwt_project_actions="list init show set path alias"
_pwt_gateway_actions="init up down start stop restart status use url logs help"
_pwt_plugin_actions="list install remove create path help"
_pwt_router_actions="up down start stop restart status routes aliases resolve discover register unregister open wake sleep touch url config logs help"
_pwt_router_keys="port_offset port listen host_routing domain template alias_template main_template main_alias_template scheme public_port hold_seconds boot_timeout idle_minutes max_servers expose_logs sleep_veto worktree_alias_template registry_ports wake_on idle_boot_factor idle_floor_minutes remote trusted_proxies"

_pwt_get_worktrees() {
	pwt list --names 2>/dev/null
}

_pwt_get_projects() {
	if [[ -d ~/.pwt/projects ]]; then
		ls ~/.pwt/projects/ 2>/dev/null
	fi
}

_pwt_get_branches() {
	git branch -a 2>/dev/null | sed 's/^[* ]*//' | sed 's|remotes/||'
}

_pwt() {
	local cur prev words cword
	_init_completion || return

	# Get the command (first non-option argument)
	local cmd=""
	local i
	for ((i = 1; i < cword; i++)); do
		case "${words[i]}" in
		--project)
			((i++))
			;;
		-*)
			;;
		*)
			if [[ -z "$cmd" ]]; then
				cmd="${words[i]}"
			fi
			;;
		esac
	done

	# Complete commands or projects at first position
	if [[ -z "$cmd" ]]; then
		local projects=$(_pwt_get_projects)
		COMPREPLY=($(compgen -W "$_pwt_commands $projects" -- "$cur"))
		return
	fi

	# Command-specific completions
	case "$cmd" in
	create | add)
		# First arg: branch, second: base ref
		local nargs=0
		for ((i = 1; i < cword; i++)); do
			[[ "${words[i]}" != -* ]] && ((nargs++))
		done
		if [[ $nargs -le 2 ]]; then
			local flags="--from --from-current --branch --track --track-existing --clone --detach --no-use -e --editor -n --dry-run"
			COMPREPLY=($(compgen -W "$(_pwt_get_branches) $flags" -- "$cur"))
		fi
		;;
	track)
		local flags="--name --clone -e --editor -n --dry-run"
		COMPREPLY=($(compgen -W "$(_pwt_get_branches) $flags" -- "$cur"))
		;;
	adopt | setup)
		COMPREPLY=($(compgen -d -- "$cur"))
		;;
	cd | use | info | show | port | editor | e | repair | fix | fix-port | environment)
		COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		;;
	gateway)
		if [[ "$prev" == "gateway" ]]; then
			COMPREPLY=($(compgen -W "$_pwt_gateway_actions" -- "$cur"))
		elif [[ "$prev" == "use" ]]; then
			COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "--port --host --json -f --follow" -- "$cur"))
		fi
		;;
	remove | rm)
		local flags="--with-branch --force-branch --kill-port --kill-server --kill-all --discard -y --yes"
		COMPREPLY=($(compgen -W "$(_pwt_get_worktrees) $flags" -- "$cur"))
		;;
	run | for-each)
		if [[ "$prev" == "run" ]] || [[ "$prev" == "for-each" ]]; then
			COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		fi
		;;
	diff | copy)
		COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		;;
	auto-remove | cleanup)
		COMPREPLY=($(compgen -W "$(_pwt_get_branches)" -- "$cur"))
		;;
	meta | m)
		if [[ "$prev" == "meta" ]] || [[ "$prev" == "m" ]]; then
			COMPREPLY=($(compgen -W "$_pwt_meta_actions" -- "$cur"))
		elif [[ "$prev" == "show" ]] || [[ "$prev" == "set" ]]; then
			COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		fi
		;;
	project)
		if [[ "$prev" == "project" ]]; then
			COMPREPLY=($(compgen -W "$_pwt_project_actions" -- "$cur"))
		elif [[ "$prev" == "show" ]] || [[ "$prev" == "set" ]] || [[ "$prev" == "path" ]] || [[ "$prev" == "alias" ]]; then
			COMPREPLY=($(compgen -W "$(_pwt_get_projects)" -- "$cur"))
		fi
		;;
	plugin)
		if [[ "$prev" == "plugin" ]]; then
			COMPREPLY=($(compgen -W "$_pwt_plugin_actions" -- "$cur"))
		fi
		;;
	config)
		local keys="main_app worktrees_dir branch_prefix base_port gateway_port gateway_host url_provider"
		COMPREPLY=($(compgen -W "$keys" -- "$cur"))
		;;
	jobs)
		if [[ "$prev" == "jobs" ]]; then
			COMPREPLY=($(compgen -W "list logs wait stop clean help" -- "$cur"))
		fi
		;;
	patch)
		if [[ "$prev" == "patch" ]]; then
			COMPREPLY=($(compgen -W "apply export" -- "$cur"))
		elif [[ "$prev" == "apply" || "$prev" == "export" ]]; then
			COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		elif [[ "$cur" == -* ]]; then
			COMPREPLY=($(compgen -W "--json --repair --idle --detached --strip-session --allow-secrets --base -o" -- "$cur"))
		else
			COMPREPLY=($(compgen -f -- "$cur"))
		fi
		;;
	state)
		if [[ "$prev" == "state" ]]; then
			COMPREPLY=($(compgen -W "migrate --json" -- "$cur"))
		fi
		;;
	server | s)
		# 'wait' is a subcommand; other positions complete worktree names
		if [[ "$prev" == "server" || "$prev" == "s" ]]; then
			COMPREPLY=($(compgen -W "wait $(_pwt_get_worktrees)" -- "$cur"))
		elif [[ "$prev" == "--progress" ]]; then
			COMPREPLY=($(compgen -W "json" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "--bg --progress --count --no-input --names" -- "$cur"))
		fi
		;;
	sleep)
		if [[ "$prev" == "sleep" ]]; then
			COMPREPLY=($(compgen -W "--idle @ $(_pwt_get_worktrees)" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "--force" -- "$cur"))
		fi
		;;
	wake)
		if [[ "$prev" == "wake" ]]; then
			COMPREPLY=($(compgen -W "@ $(_pwt_get_worktrees)" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "--wait --timeout" -- "$cur"))
		fi
		;;
	servers)
		if [[ "$prev" == "servers" ]]; then
			COMPREPLY=($(compgen -W "stop --all --json -a" -- "$cur"))
		elif [[ "$prev" == "stop" ]]; then
			COMPREPLY=($(compgen -W "@ $(_pwt_get_worktrees)" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "--idle --all --json" -- "$cur"))
		fi
		;;
	router)
		if [[ "$prev" == "router" ]]; then
			COMPREPLY=($(compgen -W "$_pwt_router_actions" -- "$cur"))
		elif [[ "$prev" == "url" ]]; then
			COMPREPLY=($(compgen -W "@ $(_pwt_get_worktrees)" -- "$cur"))
		elif [[ "$prev" == "config" ]]; then
			COMPREPLY=($(compgen -W "$_pwt_router_keys" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "--port --listen --foreground --json --porcelain --unset -f --follow" -- "$cur"))
		fi
		;;
	repoint)
		if [[ "$prev" == "repoint" ]]; then
			COMPREPLY=($(compgen -W "$(_pwt_get_worktrees)" -- "$cur"))
		elif [[ "$prev" == "--progress" ]]; then
			COMPREPLY=($(compgen -W "json" -- "$cur"))
		else
			COMPREPLY=($(compgen -W "$(_pwt_get_branches) --stop --progress" -- "$cur"))
		fi
		;;
	list | ls | tree | doctor | pick | select | help | version)
		# These commands have optional flags, no required completions
		;;
	esac
}

complete -F _pwt pwt
