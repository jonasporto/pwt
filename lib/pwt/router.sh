#!/bin/bash
# ============================================================
# pwt router module
# A stable public port per worktree, owned by a resident proxy: it wakes a
# stopped server on the first request, stops servers nobody uses, and keeps
# the number of running servers under a machine-wide cap. Optionally it
# also routes by Host name on one shared port (router.host_routing).
# ============================================================
#
# The proxy itself is lib/pwt/router.js (node, no dependencies). This file
# owns everything the proxy asks bash for: hostnames, the policy knobs, and
# the decisions that touch jobs (which server to evict, whether a server is
# idle enough to stop). Keeping naming and job control here means `pwt
# server --bg`, `pwt servers` and the router can never disagree about them.

[[ -n "${_PWT_ROUTER_LOADED:-}" ]] && return 0
_PWT_ROUTER_LOADED=1

# key<TAB>default<TAB>description, in the order `pwt router config` lists them
_ROUTER_KEYS='port_offset	10000	Public port of a worktree = its pwt port + this offset
port	7600	Port of the router itself (status page; Host routing when enabled)
listen	127.0.0.1,::1	Comma-separated addresses to bind
host_routing	false	Also route <worktree>.<project>.<domain> on the router port
domain	localhost	Base domain appended to every hostname
template	{worktree}.{project}	Hostname of a worktree, before the domain
alias_template	{alias}.{worktree}.{project}	Hostname of a Pwtfile hosts() alias
main_template	{project}	Hostname of the main app (@)
main_alias_template	{alias}.{project}	Alias hostname of the main app
worktree_alias_template	{alias}.{project}	Hostname of a worktree alias (Pwtfile ALIASES=, aliases())
registry_ports	6400-6999	Ports `pwt router register --port auto` picks from
scheme	http	Scheme used in PWT_URL (https behind a TLS proxy)
public_port		Port shown in PWT_URL (default: router port for http, none for https)
hold_seconds	30	How long a non-HTML request waits for a waking server
boot_timeout	120	Seconds a boot may take before it is reported failed
idle_minutes	30	Stop a routed server after this long without traffic (0 = never); the ceiling with idle_boot_factor
idle_boot_factor	0	Adaptive idle: window = this x the last good boot time, within the floor and idle_minutes (0 = fixed idle_minutes)
idle_floor_minutes	2	Shortest adaptive idle window
max_servers	0	Machine-wide cap on running pwt servers (0 = no cap)
sleep_veto		Command asked before a server sleeps; non-zero exit keeps it awake
expose_logs	true	Show the job log tail on the router failure page
wake_on	any	What wakes a server and keeps it awake: any request, or navigate (a page the person opens; websockets and fetches alone never do)
remote	false	Remote mode (a VPS behind a TLS proxy): listen outside loopback needs trusted_proxies, no log tails, status only on loopback, DISCOVERY_CREATE=auto acts as confirm
trusted_proxies		Comma-separated IPs or IPv4 CIDRs whose X-Forwarded-* headers are kept in remote mode (others are replaced)'

_router_dir() {
	echo "$PWT_DIR/router"
}

_router_pid_file() {
	echo "$PWT_DIR/router/router.pid"
}

_router_log_file() {
	echo "$PWT_DIR/router/router.log"
}

_router_activity_file() {
	echo "$PWT_DIR/router/activity"
}

# Is every address in <listen> loopback (127.0.0.0/8, ::1, localhost)?
_router_listen_loopback() {
	local a
	for a in $(printf '%s' "$1" | tr ',' ' '); do
		case "$a" in
		127.* | ::1 | localhost) ;;
		*) return 1 ;;
		esac
	done
	return 0
}

# Remote mode may listen outside loopback only with trusted proxies
# declared: X-Forwarded-* from anyone else are replaced, never believed.
# Usage: _router_listen_allowed <listen> <trusted_proxies>
_router_listen_allowed() {
	_router_listen_loopback "$1" || [ -n "$2" ]
}

_router_key_default() {
	printf '%s\n' "$_ROUTER_KEYS" | awk -F'\t' -v k="$1" '$1 == k { print $2; found = 1 } END { exit !found }'
}

# Effective value of a router key (configured, else its default)
_router_get() {
	router_config "$1" "$(_router_key_default "$1")"
}

_router_is_running() {
	local pid
	pid=$(cat "$(_router_pid_file)" 2>/dev/null || true)
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# The project's Pwtfile, for any project (not only the current one)
_router_project_pwtfile() {
	local project="$1" cfg main
	cfg=$(get_project_config "$project" "pwtfile")
	main=$(get_project_config "$project" "path")
	if [ -n "$cfg" ]; then
		cfg="${cfg/#\~/$HOME}"
		[[ "$cfg" != /* ]] && cfg="$main/$cfg"
		[ -f "$cfg" ] && echo "$cfg"
		return 0
	fi
	[ -n "$main" ] && [ -f "$main/Pwtfile" ] && echo "$main/Pwtfile"
	return 0
}

# Extra hostnames a project's app answers on, from its Pwtfile `hosts()`:
# one name per line ("api", "hub"), or "*" to route every label in front of
# an instance's own host to it (apps that serve <tenant>.<host>).
# Prints them space-separated.
_router_aliases() {
	local project="$1" pwtfile
	pwtfile=$(_router_project_pwtfile "$project")
	[ -n "$pwtfile" ] || return 0
	grep -qE "^hosts\s*\(\)|^function\s+hosts\b" "$pwtfile" 2>/dev/null || return 0
	(
		export PWT_PROJECT="$project"
		# User-provided file, path known only at runtime
		# shellcheck source=/dev/null
		source "$pwtfile" >/dev/null 2>&1
		hosts </dev/null 2>/dev/null
	) | awk '/^[[:space:]]*(\*|[A-Za-z0-9][A-Za-z0-9-]*)[[:space:]]*$/ { gsub(/[[:space:]]/, ""); printf "%s%s", sep, $0; sep = " " }'
}

# Other names of a project's worktrees, from its Pwtfile:
#   ALIASES=branch,ticket,pr   which built-in kinds (none unless listed)
#   TICKET_PATTERN='<ERE>'     the project's ticket key, found in the branch
#   aliases()                  any other names for $PWT_WORKTREE, one per line
# pr is the cached result of `pwt router aliases --refresh` (worktree
# metadata, keyed by branch: a rebase keeps it). Nothing here asks a
# tracker or a forge: listing routes stays fast and offline.
# Prints worktree<TAB>names, names joined by \036 (a name may hold spaces).
_router_worktree_aliases() {
	local project="$1" only="${2:-}" pwtfile
	pwtfile=$(_router_project_pwtfile "$project")
	[ -n "$pwtfile" ] || return 0
	grep -qE "^ALIASES=|^aliases\s*\(\)|^function\s+aliases\b" "$pwtfile" 2>/dev/null || return 0
	(
		export PWT_PROJECT="$project" MAIN_APP
		MAIN_APP=$(get_project_config "$project" path)
		ALIASES="" TICKET_PATTERN=""
		# User-provided file, path known only at runtime
		# shellcheck source=/dev/null
		source "$pwtfile" >/dev/null 2>&1
		local kinds=",${ALIASES// /}," has_fn=false meta wt branch pr names n t
		declare -F aliases >/dev/null 2>&1 && has_fn=true
		for meta in "$PWT_DIR/state/$project"/*.meta; do
			[ -f "$meta" ] || continue
			wt=$(basename "$meta" .meta)
			[ -z "$only" ] || [ "$wt" = "$only" ] || continue
			branch=$(state_get "$meta" branch)
			names=""
			case "$kinds" in *,branch,*) [ -n "$branch" ] && names+="$branch"$'\036' ;; esac
			case "$kinds" in *,ticket,*)
				if [ -n "$TICKET_PATTERN" ] && [ -n "$branch" ]; then
					t=$(printf '%s' "$branch" | grep -oE "$TICKET_PATTERN" 2>/dev/null | head -1) || t=""
					[ -n "$t" ] && names+="$t"$'\036'
				fi
				;;
			esac
			case "$kinds" in *,pr,*)
				pr=$(state_get "$meta" pr)
				for n in $pr; do names+="pr-$n"$'\036'; done
				;;
			esac
			if [ "$has_fn" = true ]; then
				while IFS= read -r n; do
					[ -n "$n" ] && names+="$n"$'\036'
				done < <(PWT_WORKTREE="$wt" PWT_BRANCH="$branch" aliases </dev/null 2>/dev/null)
			fi
			[ -n "$names" ] && printf '%s\t%s\n' "$wt" "${names%$'\036'}"
		done
	)
}

# Every routable instance: project<TAB>worktree<TAB>port<TAB>aliases<TAB>idle_seconds<TAB>worktree aliases
_router_rows() {
	local pdir project main base aliases meta wt port path policy wt_aliases
	for pdir in "$PWT_PROJECTS_DIR"/*/; do
		[ -f "${pdir}config" ] || continue
		project=$(basename "$pdir")
		aliases=$(_router_aliases "$project")
		policy=$(_router_idle_policy "$project")
		wt_aliases=$(_router_worktree_aliases "$project")
		main=$(get_project_config "$project" "path")
		base=$(get_project_config "$project" "base_port")
		if [ -n "$main" ] && [ -d "$main" ]; then
			printf '%s\t@\t%s\t%s\t%s\n' "$project" "${base:-5000}" "$aliases" "$(_router_idle_window "$policy" "$project" @)"
		fi
		for meta in "$PWT_DIR/state/$project"/*.meta; do
			[ -f "$meta" ] || continue
			wt=$(basename "$meta" .meta)
			port=$(state_get "$meta" "port")
			path=$(state_get "$meta" "path")
			[[ "$port" =~ ^[0-9]+$ ]] && [ -d "$path" ] || continue
			printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$project" "$wt" "$port" "$aliases" "$(_router_idle_window "$policy" "$project" "$wt")" \
				"$(printf '%s\n' "$wt_aliases" | awk -F'\t' -v w="$wt" '$1 == w { print $2; exit }')"
		done
	done
	# Names other tools registered (pwt router register): no Pwtfile, so
	# the router-wide idle window
	local reg name rport idle
	idle=$(_router_idle_window "$(_router_get idle_minutes) 0 0" @registry -)
	for reg in "$(_router_registry_dir)"/*.reg; do
		[ -f "$reg" ] || continue
		name=$(state_get "$reg" name)
		rport=$(state_get "$reg" port)
		# A unix socket travels in the port column as unix:<path>
		[ -n "$(state_get "$reg" socket)" ] && rport="unix:$(state_get "$reg" socket)"
		[ -n "$name" ] && [[ "$rport" =~ ^([0-9]+|unix:/.+)$ ]] || continue
		printf '%s\t%s\t%s\t\t%s\t\n' "$ROUTER_REGISTRY" "$name" "$rport" "$idle"
	done
}

# Duration of the last good boot of <project>/<wt>, in ms (empty if none):
# the current boot record if it finished, else the kept previous one. A
# failed boot says nothing about how long a good one takes.
router_last_good_boot_ms() {
	local file prev line
	file="$PWT_DIR/state/$1/$2.boot.jsonl"
	prev="${file%.jsonl}.prev.jsonl"
	line=$(grep '"step":"boot"' "$file" 2>/dev/null | tail -1)
	case "$line" in
	*'"state":"done"'*) ;;
	*) line=$(grep '"step":"boot","state":"done"' "$prev" 2>/dev/null | tail -1) ;;
	esac
	printf '%s' "$line" | sed -n 's/.*"duration_ms":\([0-9][0-9]*\).*/\1/p'
}

# A project's idle policy, "<ceiling_min> <floor_min> <factor>": the
# router's settings, with the Pwtfile's IDLE_MAX_MINUTES and
# IDLE_FLOOR_MINUTES (plain NAME=number lines, like PORT_BASE) winning.
_router_idle_policy() {
	local ceiling floor factor pwtfile v
	ceiling=$(_router_get idle_minutes)
	floor=$(_router_get idle_floor_minutes)
	factor=$(_router_get idle_boot_factor)
	pwtfile=$(_router_project_pwtfile "$1")
	if [ -n "$pwtfile" ]; then
		v=$(sed -n 's/^IDLE_MAX_MINUTES=\([0-9.][0-9.]*\)[[:space:]]*$/\1/p' "$pwtfile" | head -1)
		[ -n "$v" ] && ceiling="$v"
		v=$(sed -n 's/^IDLE_FLOOR_MINUTES=\([0-9.][0-9.]*\)[[:space:]]*$/\1/p' "$pwtfile" | head -1)
		[ -n "$v" ] && floor="$v"
	fi
	echo "${ceiling:-30} ${floor:-2} ${factor:-0}"
}

# Idle window of one instance in seconds (0 = never idle-stopped):
#   factor 0           ceiling
#   no good boot yet   ceiling
#   otherwise          factor x boot seconds, held to [floor, ceiling]
# So a server that is back in two seconds may sleep after a few minutes,
# and one that takes a minute to boot is kept longer.
_router_idle_window() {
	local policy="$1" boot
	boot=$(router_last_good_boot_ms "$2" "$3")
	# LC_ALL=C: under a locale with a decimal comma, awk reads "0.5" as 0,
	# and a window of 0 means "never idle"
	LC_ALL=C awk -v p="$policy" -v boot="$boot" 'BEGIN {
		split(p, a, " "); c = a[1] * 60; f = a[2] * 60; k = a[3] + 0
		if (c <= 0) { print 0; exit }
		if (f > c) f = c
		if (k <= 0 || boot == "") { printf "%d\n", c; exit }
		w = k * boot / 1000
		if (w < f) w = f
		if (w > c) w = c
		printf "%d\n", w
	}'
}

# Idle window of <project>/<wt> in seconds (see _router_idle_window)
router_idle_seconds() {
	_router_idle_window "$(_router_idle_policy "$1")" "$1" "$2"
}

# Rows in, routes out:
#   host<TAB>project<TAB>worktree<TAB>port<TAB>alias<TAB>var<TAB>public_port<TAB>idle_seconds
# Names are slugged (lowercase, [a-z0-9-]) because worktree names are
# directory names and hostnames are not. A slug longer than a DNS label
# (63) keeps its first 56 characters plus a hash of the whole slug, so two
# long names that share a prefix still get two hosts, the same ones every
# time. "*" yields a "*.<host>" route. Names mode (url_provider=names)
# uses these same hosts, so the router and names never disagree.
_router_render() {
	awk -F'\t' -v OFS='\t' \
		-v domain="$(_router_get domain)" \
		-v wt_t="$(_router_get template)" -v wt_at="$(_router_get alias_template)" \
		-v main_t="$(_router_get main_template)" -v main_at="$(_router_get main_alias_template)" \
		-v wa_t="$(_router_get worktree_alias_template)" \
		-v offset="$(_router_get port_offset)" '
		function slug(s,    h, i) {
			s = tolower(s)
			gsub(/[^a-z0-9-]/, "-", s)
			gsub(/-+/, "-", s)
			sub(/^-/, "", s)
			sub(/-$/, "", s)
			if (length(s) <= 63) return s
			h = 0
			for (i = 1; i <= length(s); i++) h = (h * 31 + ord[substr(s, i, 1)]) % 16777216
			s = substr(s, 1, 56)
			sub(/-+$/, "", s)
			return s "-" sprintf("%06x", h)
		}
		function repl(t, k, v,    i, out) {
			out = ""
			while ((i = index(t, k)) > 0) {
				out = out substr(t, 1, i - 1) v
				t = substr(t, i + length(k))
			}
			return out t
		}
		function render(t, p, w, a) {
			t = repl(t, "{project}", p)
			t = repl(t, "{worktree}", w)
			t = repl(t, "{alias}", a)
			t = tolower(t)
			if (d != "") t = t "." d
			return t
		}
		BEGIN {
			d = tolower(domain)
			for (i = 1; i < 128; i++) ord[sprintf("%c", i)] = i
		}
		NF >= 3 && $1 == "@registry" {
			pub = $3 + offset
			if ($3 + 0 <= 0 || pub > 65535) pub = ""
			host = tolower($2)
			if (d != "") host = host "." d
			print host, $1, $2, $3, "", "", pub, $5
			next
		}
		NF >= 3 {
			pub = $3 + offset
			if ($3 + 0 <= 0 || pub > 65535) pub = ""
			p = slug($1); main = ($2 == "@")
			w = main ? "" : slug($2)
			t = main ? main_t : wt_t
			at = main ? main_at : wt_at
			host = render(t, p, w, "")
			idle = $5
			print host, $1, $2, $3, "", "", pub, idle
			n = split($4, al, " ")
			for (i = 1; i <= n; i++) {
				if (al[i] == "") continue
				if (al[i] == "*") { print "*." host, $1, $2, $3, "*", "", pub, idle; continue }
				a = slug(al[i])
				v = "PWT_HOST_" toupper(a)
				gsub(/-/, "_", v)
				print render(at, p, w, a), $1, $2, $3, al[i], v, pub, idle
			}
			# Worktree aliases: peers of the worktree host, marked "=<name>".
			# One that renders to the worktree own host adds nothing.
			if (!main && NF >= 6) {
				m = split($6, wa, "\036")
				for (i = 1; i <= m; i++) {
					a = slug(wa[i])
					if (a == "" || (a in seen)) continue
					seen[a] = 1
					ah = render(wa_t, p, w, a)
					if (ah != host) print ah, $1, $2, $3, "=" a, "", pub, idle
				}
				delete seen
			}
		}'
}

# The URL a browser uses for <host> (scheme, and the port unless implied)
_router_url() {
	local host="$1" scheme port
	scheme=$(_router_get scheme)
	port=$(router_config public_port)
	if [ -z "$port" ]; then
		[ "$scheme" = http ] && port=$(_router_get port)
	fi
	case "$scheme:$port" in
	*: | *:none | *:0 | http:80 | https:443) port="" ;;
	esac
	printf '%s://%s%s\n' "$scheme" "$host" "${port:+:$port}"
}

# How a project's worktrees are named in a browser. The one list of
# providers; `pwt config url_provider` validates against it.
#   ports  http://localhost:<port> (default). Cookies ignore the port, so
#          every worktree shares one session: signing in on one signs the
#          others in as that account.
#   names  http://<worktree>.<project>.localhost:<port>, straight to the
#          server on its own port (no proxy). One cookie jar per worktree.
# A new provider (a TLS proxy, say) is one more entry here and one more
# branch in router_export_env.
URL_PROVIDERS="ports names"

# Effective provider of a project: PWT_URL_PROVIDER (one command, e.g.
# `pwt server --names`), else the project's url_provider, else ports. An
# unknown value falls back to ports and says so on stderr: a hand-edited
# config must not silently look like it worked.
url_provider() {
	local project="$1" value source="PWT_URL_PROVIDER"
	value="${PWT_URL_PROVIDER:-}"
	if [ -z "$value" ]; then
		value=$(get_project_config "$project" url_provider 2>/dev/null || true)
		source="url_provider"
	fi
	[ -n "$value" ] || value=ports
	case " $URL_PROVIDERS " in
	*" $value "*) echo "$value" ;;
	*)
		echo "pwt: $source '$value' is not one of: $URL_PROVIDERS; using ports (fix: pwt config url_provider ports|names)" >&2
		echo ports
		;;
	esac
}

# `pwt server --names` names one run. The provider a server was started
# with is kept in the worktree's metadata (served_url_provider), so what
# describes a running server (info, servers --json, wake) gives the URL it
# actually serves on; a stopped one shows the project's provider again.
router_record_served() {
	local project="$1" wt="$2" file
	file="$PWT_DIR/state/$project/$wt.meta"
	[ -f "$file" ] || return 0
	state_set "$file" served_url_provider "$(url_provider "$project" 2>/dev/null)"
}

# router_export_env for a server that may be running: listening=true uses
# the provider its run recorded (unless PWT_URL_PROVIDER says otherwise)
router_export_env_served() {
	local project="$1" wt="$2" port="${3:-}" listening="${4:-false}" served=""
	if [ "$listening" = true ] && [ -z "${PWT_URL_PROVIDER:-}" ]; then
		served=$(state_get "$PWT_DIR/state/$project/$wt.meta" served_url_provider 2>/dev/null || true)
	fi
	if [ -n "$served" ]; then
		local PWT_URL_PROVIDER="$served"
		router_export_env "$project" "$wt" "$port"
	else
		router_export_env "$project" "$wt" "$port"
	fi
}

# Export what the router makes of one instance, for its Pwtfile:
#   PWT_PUBLIC_PORT   the stable port the router serves this worktree on
#   PWT_PUBLIC_URL    http://localhost:<PWT_PUBLIC_PORT>
# and, with router.host_routing on or url_provider=names:
#   PWT_HOST          the instance's own host (the base for "*" tenants)
#   PWT_URL           browser URL of PWT_HOST: through the router with host
#                     routing, else straight on the instance's own port
#   PWT_HOST_<ALIAS>  one per hosts() alias (api -> PWT_HOST_API)
#   PWT_HOSTS         every host above, space-separated (allowed hosts)
#   PWT_DOMAIN        the router's base domain
# Always defined (empty when not applicable) so `set -u` Pwtfiles are safe.
# The server itself still binds PWT_PORT: the router forwards to it.
router_export_env() {
	local project="$1" wt="$2" port="${3:-}" offset host p w _port alias var pub _idle routes via
	export PWT_PUBLIC_PORT="" PWT_PUBLIC_URL=""
	export PWT_HOST="" PWT_URL="" PWT_HOSTS="" PWT_DOMAIN=""
	[ -n "$project" ] && [ -n "$wt" ] || return 0
	if [[ "$port" =~ ^[0-9]+$ ]]; then
		offset=$(_router_get port_offset)
		[[ "$offset" =~ ^[0-9]+$ ]] || offset=10000
		if [ $((port + offset)) -le 65535 ]; then
			PWT_PUBLIC_PORT=$((port + offset))
			PWT_PUBLIC_URL="http://localhost:$PWT_PUBLIC_PORT"
		fi
	fi
	if [ "$(_router_get host_routing)" = true ]; then
		via=router
	elif [ "$(url_provider "$project")" = names ]; then
		via=names
	else
		return 0
	fi
	PWT_DOMAIN=$(_router_get domain)
	routes=$(printf '%s\t%s\t0\t%s\t\t%s\n' "$project" "$wt" "$(_router_aliases "$project")" \
		"$(_router_worktree_aliases "$project" "$wt" | cut -f2-)" | _router_render)
	while IFS=$'\037' read -r host p w _port alias var pub _idle; do
		[ -n "$host" ] || continue
		if [ -z "$alias" ]; then
			PWT_HOST="$host"
			if [ "$via" = router ]; then
				PWT_URL=$(_router_url "$host")
			elif [[ "$port" =~ ^[0-9]+$ ]]; then
				PWT_URL="http://$host:$port"
			fi
		elif [ -n "$var" ]; then
			export "$var=$host"
		fi
		[ "$alias" = "*" ] || PWT_HOSTS="${PWT_HOSTS:+$PWT_HOSTS }$host"
	done <<<"$(printf '%s' "$routes" | tr '\t' '\037')"
	return 0
}

# ------------------------------------------------------------
# Instances, idleness and the cap
# ------------------------------------------------------------

# Running pwt-managed server instances, one line each:
#   project<TAB>worktree<TAB>last_activity_epoch<TAB>busy(0|1)
# An instance is a worktree's `server` jobs (workers started by the same
# server() are part of it). The main app (@) is never an instance: it is
# not stopped by idleness nor counted by the cap. Busy = a request or a
# websocket in flight through the router, or any other pwt job running for
# that worktree (a test run, a setup) that stopping the server would break.
_router_instances() {
	load_module jobs
	local f id st cmd p w started servers="" others=""
	for f in "${PWT_JOBS_DIR:-$PWT_DIR/jobs}"/*.job; do
		[ -f "$f" ] || continue
		st=$(state_get "$f" "status")
		[ "$st" = running ] || continue
		id=$(state_get "$f" "id")
		_is_job_alive "$id" || continue
		cmd=$(state_get "$f" "command")
		p=$(state_get "$f" "project")
		w=$(state_get "$f" "worktree")
		if [ "$cmd" = server ]; then
			[ "$w" = "@" ] && continue
			started=$(state_get "$f" "started_epoch")
			servers+="${p}"$'\t'"${w}"$'\t'"${started:-0}"$'\n'
		else
			others+="${p}"$'\t'"${w}"$'\n'
		fi
	done
	[ -n "$servers" ] || return 0
	local activity
	activity=$(_router_activity_file)
	[ -f "$activity" ] || activity=/dev/null
	awk -F'\t' -v OFS='\t' '
		FILENAME == ARGV[1] { act[$1 FS $2] = $3; open[$1 FS $2] = $4; next }
		FILENAME == ARGV[2] { busy[$1 FS $2] = 1; next }
		NF >= 2 {
			k = $1 FS $2
			if (!(k in last)) order[++n] = k
			if (!(k in last) || $3 + 0 > last[k]) last[k] = $3 + 0
		}
		END {
			for (i = 1; i <= n; i++) {
				k = order[i]; l = last[k]
				if ((k in act) && act[k] + 0 > l) l = act[k] + 0
				b = ((k in busy) || open[k] + 0 > 0) ? 1 : 0
				print k, l, b
			}
		}' "$activity" <(printf '%s' "$others") <(printf '%s' "$servers")
}

# Is anything besides the server itself keeping <project>/<wt> busy?
_router_instance_busy() {
	local line
	line=$(_router_instances | awk -F'\t' -v p="$1" -v w="$2" '$1 == p && $2 == w')
	[ -n "$line" ] && [ "${line##*$'\t'}" = 1 ]
}

# Does the sleep_veto command keep <project>/<wt> awake? The command runs
# with PWT_PROJECT, PWT_WORKTREE, PWT_WORKTREE_PATH and PWT_PORT set, and
# says no with a non-zero exit; the last line it prints is the reason. It
# is the seam for whatever else on the machine knows a server is in use
# (a test run, an agent's claim). Returns 0 (vetoed) and prints the reason.
router_sleep_vetoed() {
	local project="$1" wt="$2" cmd out rc=0 path port
	cmd=$(_router_get sleep_veto)
	[ -n "$cmd" ] || return 1
	if [ "$wt" = "@" ]; then
		path=$(get_project_config "$project" path)
		port=$(get_project_config "$project" base_port)
	else
		path=$(state_get "$PWT_DIR/state/$project/$wt.meta" path)
		port=$(state_get "$PWT_DIR/state/$project/$wt.meta" port)
	fi
	out=$(PWT_PROJECT="$project" PWT_WORKTREE="$wt" PWT_WORKTREE_PATH="$path" PWT_PORT="$port" \
		sh -c "$cmd" </dev/null 2>&1) || rc=$?
	[ "$rc" -ne 0 ] || return 1
	out=$(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')
	echo "${out:-sleep_veto said no (exit $rc)}"
	return 0
}

# Stop every server job of one instance. Exit 3 when pwt runs none (a
# foreground server in someone's terminal is not ours to stop).
router_stop_instance() {
	local project="$1" wt="$2" f id stopped=0
	load_module jobs
	for f in "${PWT_JOBS_DIR:-$PWT_DIR/jobs}"/*.job; do
		[ -f "$f" ] || continue
		[ "$(state_get "$f" "command")" = server ] || continue
		[ "$(state_get "$f" "project")" = "$project" ] || continue
		[ "$(state_get "$f" "worktree")" = "$wt" ] || continue
		[ "$(state_get "$f" "status")" = running ] || continue
		id=$(state_get "$f" "id")
		_is_job_alive "$id" || continue
		_stop_job "$id"
		stopped=$((stopped + 1))
	done
	[ "$stopped" -gt 0 ] || return "$EXIT_NOT_FOUND"
	return 0
}

# Make room for <project>/<wt> under router.max_servers by stopping the
# least recently used idle instance; refuse (exit 4) when all are busy.
router_enforce_cap() {
	local project="$1" wt="$2" cap others count victim last_victim=""
	cap=$(_router_get max_servers)
	[[ "$cap" =~ ^[0-9]+$ ]] && [ "$cap" -gt 0 ] || return 0
	while :; do
		others=$(_router_instances | awk -F'\t' -v p="$project" -v w="$wt" '!($1 == p && $2 == w)')
		count=$(printf '%s' "$others" | grep -c . || true)
		[ "$count" -lt "$cap" ] && return 0
		# Least recently used first; one the sleep_veto keeps awake is skipped
		victim=""
		local cand cp cw
		while IFS= read -r cand; do
			[ -n "$cand" ] || continue
			cp=$(printf '%s' "$cand" | cut -f1)
			cw=$(printf '%s' "$cand" | cut -f2)
			router_sleep_vetoed "$cp" "$cw" >/dev/null && continue
			victim="$cand"
			break
		done <<<"$(printf '%s\n' "$others" | awk -F'\t' '$4 == "0"' | sort -t$'\t' -k3,3n)"
		if [ -z "$victim" ] || [ "$victim" = "$last_victim" ]; then
			pwt_error "Error: server cap reached ($count of $cap running, none idle)"
			echo "  Running: $(printf '%s\n' "$others" | awk -F'\t' '{ printf "%s%s/%s", s, $1, $2; s = ", " }')" >&2
			echo "  Stop one with: pwt <project> servers stop <worktree>" >&2
			echo "  Or raise the cap: pwt router config max_servers <n>" >&2
			return "$EXIT_CONFLICT"
		fi
		last_victim="$victim"
		local vp vw
		vp=$(printf '%s' "$victim" | cut -f1)
		vw=$(printf '%s' "$victim" | cut -f2)
		echo "Server cap ($cap) reached: stopping the least recently used idle server, $vp/$vw" >&2
		router_stop_instance "$vp" "$vw" >/dev/null || true
		events_append "$vp" "$vw" "server_evicted" "cap=$cap for=$project/$wt"
	done
}

# Last router activity for one instance: "<epoch> <in-flight>" or empty.
# A `pwt router touch` counts as a request: the later of the two wins.
router_activity() {
	local f touched="" line=""
	f=$(_router_activity_file)
	[ -f "$f" ] && line=$(awk -F'\t' -v p="$1" -v w="$2" '$1 == p && $2 == w { print $3, $4; exit }' "$f")
	touched=$(cat "$(_router_touch_file "$1" "$2")" 2>/dev/null || true)
	if [[ "$touched" =~ ^[0-9]+$ ]] && { [ -z "$line" ] || [ "$touched" -gt "${line%% *}" ]; }; then
		line="$touched ${line#* }"
		[[ "$line" == *" "[0-9]* ]] || line="$touched 0"
	fi
	[ -z "$line" ] || echo "$line"
}

# Something used a server without going through the router (an agent on
# its port, a tool that started it): `pwt router touch` says so. The epoch
# goes to router/touch/<project>/<worktree>, which the router reads on its
# idle tick and `router_activity` merges, so the idle clock starts (or
# restarts) as if a request had come. Works with the router down.
_router_touch_file() {
	echo "$PWT_DIR/router/touch/$1/$2"
}

router_touch() {
	local f
	f=$(_router_touch_file "$1" "$2")
	mkdir -p "$(dirname "$f")"
	date +%s >|"$f.tmp.$$" && mv "$f.tmp.$$" "$f"
}

# pwt router touch <name|worktree>
_router_touch_cmd() {
	local target="${1:-}" name
	case "$target" in
	"" | -h | --help)
		echo "Usage: pwt router touch <name|worktree>"
		echo "Count now as a request: the idle clock starts (or restarts) for a server"
		echo "used without the router (its port, a tool that started it)."
		[ -n "$target" ] && return 0
		return "$EXIT_USAGE"
		;;
	esac
	if [ -f "$(_router_registry_file "$target")" ]; then
		router_touch "$ROUTER_REGISTRY" "$target"
		echo "touched: $target"
		return 0
	fi
	if [ -n "${CURRENT_PROJECT:-}" ] && name=$(basename "$(resolve_worktree_path "$target" 2>/dev/null)" 2>/dev/null) &&
		[ -n "$name" ] && [ -f "$PWT_DIR/state/$CURRENT_PROJECT/$name.meta" ]; then
		router_touch "$CURRENT_PROJECT" "$name"
		echo "touched: $CURRENT_PROJECT/$name"
		return 0
	fi
	pwt_error "Error: no registered name or worktree called $target"
	return "$EXIT_NOT_FOUND"
}

# ------------------------------------------------------------
# Daemon
# ------------------------------------------------------------

_router_node_env() {
	PWT_ROUTER_PORT="$(_router_get port)" \
	PWT_ROUTER_LISTEN="$(_router_get listen)" \
	PWT_BIN="$(_pwt_realpath "$0")" \
	PWT_DIR="$PWT_DIR" \
	PWT_NO_UPDATE_CHECK=1 \
		"$@"
}

_router_start() {
	local port pid_file log_file pid
	port=$(_router_get port)
	_router_is_running && return 0
	if ! command -v node >/dev/null 2>&1; then
		pwt_error "Error: node is required for pwt router"
		return "$EXIT_DEPENDENCY"
	fi
	if _boot_port_open "$port"; then
		pwt_error "Error: Router port $port is already in use by another process"
		echo "  Pick another: pwt router up --port <port>" >&2
		return "$EXIT_CONFLICT"
	fi
	mkdir -p "$(_router_dir)"
	pid_file=$(_router_pid_file)
	log_file=$(_router_log_file)
	pid=$(_router_node_env _pwt_daemonize "$log_file" append node "$PWT_LIB/router.js")
	if ! [[ "$pid" =~ ^[0-9]+$ ]]; then
		pwt_error "Error: Router failed to spawn"
		return "$EXIT_ERROR"
	fi
	echo "$pid" >|"$pid_file"
	rm -f "$(_router_dir)/ready"
	local waited=0
	# Ready = the router wrote its pid to `ready` after opening every
	# public port (a listening control port alone is not enough)
	while [ "$(cat "$(_router_dir)/ready" 2>/dev/null)" != "$pid" ]; do
		if ! kill -0 "$pid" 2>/dev/null; then
			rm -f "$pid_file"
			pwt_error "Error: Router failed to start"
			tail -20 "$log_file" >&2 2>/dev/null || true
			return "$EXIT_ERROR"
		fi
		if [ "$waited" -ge 600 ]; then
			kill -TERM "$pid" 2>/dev/null || true
			rm -f "$pid_file"
			pwt_error "Error: Router did not become ready on port $port within 30s"
			tail -20 "$log_file" >&2 2>/dev/null || true
			return "$EXIT_ERROR"
		fi
		sleep 0.05
		waited=$((waited + 1))
	done
}

_router_stop() {
	local pid_file pid tries=20
	pid_file=$(_router_pid_file)
	if ! _router_is_running; then
		rm -f "$pid_file"
		echo "Router is not running"
		return 0
	fi
	pid=$(cat "$pid_file")
	kill -TERM "$pid" 2>/dev/null || true
	while [ "$tries" -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
		sleep 0.05
		tries=$((tries - 1))
	done
	kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
	rm -f "$pid_file"
	echo "Router stopped"
}

# ------------------------------------------------------------
# Commands
# ------------------------------------------------------------

_router_set_option() {
	local key="$1" value="$2"
	if ! _router_key_default "$key" >/dev/null; then
		pwt_error "Error: Unknown router setting: $key"
		echo "  Settings: $(printf '%s\n' "$_ROUTER_KEYS" | cut -f1 | tr '\n' ' ')" >&2
		return "$EXIT_USAGE"
	fi
	case "$key" in
	port | port_offset | hold_seconds | boot_timeout | max_servers)
		if ! [[ "$value" =~ ^[0-9]+$ ]]; then
			pwt_error "Error: $key takes a whole number (got '$value')"
			return "$EXIT_USAGE"
		fi
		;;
	idle_minutes | idle_floor_minutes | idle_boot_factor)
		if ! [[ "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
			pwt_error "Error: $key takes a number (got '$value')"
			return "$EXIT_USAGE"
		fi
		;;
	domain)
		if [ -n "$value" ] && ! [[ "$value" =~ ^[A-Za-z0-9.-]+$ ]]; then
			pwt_error "Error: domain must be a hostname without scheme or port"
			return "$EXIT_USAGE"
		fi
		;;
	template | alias_template | main_template | main_alias_template | worktree_alias_template)
		if ! [[ "$value" =~ ^[A-Za-z0-9.{}-]+$ ]]; then
			pwt_error "Error: $key may contain letters, digits, '.', '-' and {project} {worktree} {alias}"
			return "$EXIT_USAGE"
		fi
		;;
	remote)
		if [ "$value" != true ] && [ "$value" != false ]; then
			pwt_error "Error: remote is true or false"
			return "$EXIT_USAGE"
		fi
		if [ "$value" = true ] && ! _router_listen_allowed "$(_router_get listen)" "$(_router_get trusted_proxies)"; then
			pwt_error "Error: remote mode with listen $(_router_get listen) needs trusted_proxies (the TLS proxy in front)"
			echo "  Set it first: pwt router config trusted_proxies 127.0.0.1" >&2
			echo "  Or listen on loopback only: pwt router config listen 127.0.0.1,::1" >&2
			return "$EXIT_USAGE"
		fi
		;;
	trusted_proxies)
		if [ -n "$value" ] && ! [[ "$value" =~ ^[0-9A-Fa-f:.,/]+$ ]]; then
			pwt_error "Error: trusted_proxies takes IPs or IPv4 CIDRs, comma-separated (got '$value')"
			return "$EXIT_USAGE"
		fi
		;;
	host_routing | expose_logs)
		if [ "$value" != true ] && [ "$value" != false ]; then
			pwt_error "Error: $key is true or false"
			return "$EXIT_USAGE"
		fi
		;;
	wake_on)
		if [ "$value" != any ] && [ "$value" != navigate ]; then
			pwt_error "Error: wake_on is any or navigate"
			return "$EXIT_USAGE"
		fi
		;;
	scheme)
		if [ "$value" != http ] && [ "$value" != https ]; then
			pwt_error "Error: scheme is http or https"
			return "$EXIT_USAGE"
		fi
		;;
	esac
	# Remote mode: an address outside loopback is reachable by anyone who
	# can reach the machine, so it needs the proxy in front declared
	if [ "$key" = listen ] && [ "$(_router_get remote)" = true ] &&
		! _router_listen_allowed "$value" "$(_router_get trusted_proxies)"; then
		pwt_error "Error: remote mode refuses listen $value without trusted_proxies"
		echo "  Declare the TLS proxy in front: pwt router config trusted_proxies <ip>" >&2
		return "$EXIT_USAGE"
	fi
	state_set "$PWT_DIR/config" "router.$key" "$value"
}

_router_routes() {
	local format="${1:-text}" routes hosts
	routes=$(_router_rows | _router_render)
	hosts=$(_router_get host_routing)
	case "$format" in
	porcelain)
		[ -n "$routes" ] && printf '%s\n' "$routes"
		;;
	json)
		local host p w port alias var pub _idle rows=""
		while IFS=$'\037' read -r host p w port alias var pub _idle; do
			[ -n "$host" ] || continue
			[ -z "$alias" ] || [ "$hosts" = true ] || continue
			rows="${rows:+$rows,}$(printf '{"project":%s,"worktree":%s,"port":%s,"public_port":%s,"public_url":%s,"host":%s,"alias":%s}' \
				"$(json_str "$p")" "$(json_str "$w")" "$(json_num_or_null "$port")" \
				"$(json_num_or_null "$pub")" "$(json_str_or_null "${pub:+http://localhost:$pub}")" \
				"$(json_str_or_null "$([ "$hosts" = true ] && echo "$host")")" "$(json_str_or_null "$alias")")"
		done <<<"$(printf '%s' "$routes" | tr '\t' '\037')"
		printf '[%s]\n' "$rows"
		;;
	*)
		if [ -z "$routes" ]; then
			echo "(no routes: no project has a worktree with a port yet)"
			return 0
		fi
		if [ "$hosts" = true ]; then
			printf '%-8s %-20s %-28s %-6s %s\n' "PUBLIC" "PROJECT" "WORKTREE" "PORT" "HOST"
		else
			printf '%-8s %-20s %-28s %s\n' "PUBLIC" "PROJECT" "WORKTREE" "PORT"
		fi
		printf '%s\n' "$routes" | tr '\t' '\037' | while IFS=$'\037' read -r host p w port alias var pub _idle; do
			if [ "$hosts" = true ]; then
				printf '%-8s %-20s %-28s %-6s %s\n' "${pub:--}" "$p" "$w" "$port" "$host"
			elif [ -z "$alias" ]; then
				printf '%-8s %-20s %-28s %s\n' "${pub:--}" "$p" "$w" "$port"
			fi
		done
		;;
	esac
}

_router_status() {
	local json=false running=false pid="" port routes_count
	[ "${1:-}" = "--json" ] && json=true
	port=$(_router_get port)
	if _router_is_running; then
		running=true
		pid=$(cat "$(_router_pid_file)")
	fi
	routes_count=$(_router_rows | grep -c . || true)
	if [ "$json" = true ]; then
		printf '{"running":%s,"pid":%s,"port":%s,"listen":%s,"port_offset":%s,"host_routing":%s,"domain":%s,"template":%s,"idle_minutes":%s,"max_servers":%s,"boot_timeout":%s,"hold_seconds":%s,"instances":%s,"log":%s}\n' \
			"$running" "$(json_num_or_null "$pid")" "$(json_num_or_null "$port")" \
			"$(json_str "$(_router_get listen)")" "$(json_num_or_null "$(_router_get port_offset)")" \
			"$([ "$(_router_get host_routing)" = true ] && echo true || echo false)" \
			"$(json_str "$(_router_get domain)")" "$(json_str "$(_router_get template)")" \
			"$(json_str "$(_router_get idle_minutes)")" "$(json_num_or_null "$(_router_get max_servers)")" \
			"$(json_num_or_null "$(_router_get boot_timeout)")" "$(json_num_or_null "$(_router_get hold_seconds)")" \
			"$routes_count" "$(json_str "$(_router_log_file)")"
		return 0
	fi
	echo "Router: $([ "$running" = true ] && echo "running (pid $pid)" || echo "stopped")"
	echo "  Listen:       $(_router_get listen), status page on port $port"
	echo "  Public ports: pwt port + $(_router_get port_offset) (pwt router routes)"
	if [ "$(_router_get host_routing)" = true ]; then
		echo "  Hostnames:    $(_router_get template).$(_router_get domain) on port $port"
	fi
	echo "  Idle stop:    $(_router_get idle_minutes) min (0 = never)"
	echo "  Server cap:   $(_router_get max_servers) (0 = no cap)"
	echo "  Instances:    $routes_count"
}

_router_help() {
	cat <<'HELP'
Usage: pwt router <command> [args]

A stable public port for every worktree of every project on this machine.
The router owns the port while the server sleeps: the first request starts
the server (pwt server --bg) and is held until it listens, a browser sees
the boot steps live, and servers nobody used for idle_minutes are stopped.
Public port = the worktree's pwt port + port_offset (5012 -> 15012); the
server keeps binding PWT_PORT and the router forwards to it.

Commands:
  up [--port N] [--listen ADDRS]   Start the router (daemon)
  up --foreground                  Run in the foreground (systemd, containers)
  down                             Stop the router
  restart                          Restart the router
  status [--json]                  Show router state and policy
  routes [--json|--porcelain]      List every public port and where it goes
  url [worktree|@]                 Print a worktree's URL through the router
  config [key [value]]             Show or change settings (--unset to reset)
  logs [-f]                        Show the router log
  aliases [--refresh] [--json]     Worktree aliases (branch, ticket, pr-N)
  resolve <host> [--json]          What a name no route answers to would find
  discover <host> --create <br>    Make the worktree a name resolves to
  register <name> --port N|auto    Put another tool behind the router by name
           (or --socket PATH: a unix socket)
           [--start CMD] [--cwd DIR] [--idle-from request|start]
  open|wake|sleep|unregister <name>  Drive a registered name
  touch <name|worktree>            Count now as a request (starts the idle clock)

Policy (pwt router config <key> <value>):
  idle_minutes 30     stop a server after 30 min without router traffic
  max_servers 2       cap running servers; the least recently used idle
                      one is stopped to make room (the main app @ is exempt)
  boot_timeout 120    report a boot failed after 120 s
  hold_seconds 30     how long an API/XHR request waits for a waking server
  wake_on any         any request wakes and keeps a server awake; navigate:
                      only a page the person opens (a websocket or a fetch
                      alone never wakes it nor keeps it awake)

Remote mode (off by default): pwt router config remote true, for a server
behind a TLS proxy that authenticates people. A listen address outside
loopback then needs trusted_proxies (the proxy's IPs or IPv4 CIDRs), whose
X-Forwarded-* are the only ones kept; no log tails reach visitors, the
status page answers only on the machine, DISCOVERY_CREATE=auto acts as
confirm. GET /__pwt/health answers 200 on the router port for a load balancer.

Host routing (off by default): pwt router config host_routing true routes
<worktree>.<project>.localhost on the router port; a Pwtfile hosts()
declares extra names ("api", or "*" for every label in front).
HELP
}

# Ask each project's forge which pull requests are open for each worktree's
# branch, and keep the numbers in the worktree's metadata (pr=), where
# ALIASES=pr reads them. The adapter is the Pwtfile's pr_lookup() (prints
# the numbers for $PWT_BRANCH, one per line), else `gh` when installed. A
# lookup that fails keeps the numbers it had and says why: a forge being
# down must not take a working name away.
_router_refresh_prs() {
	local pdir project pwtfile
	for pdir in "$PWT_PROJECTS_DIR"/*/; do
		[ -f "${pdir}config" ] || continue
		project=$(basename "$pdir")
		pwtfile=$(_router_project_pwtfile "$project")
		[ -n "$pwtfile" ] || continue
		grep -qE '^ALIASES=.*\bpr\b' "$pwtfile" 2>/dev/null || continue
		(
			export PWT_PROJECT="$project" MAIN_APP
			MAIN_APP=$(get_project_config "$project" path)
			# User-provided file, path known only at runtime
			# shellcheck source=/dev/null
			source "$pwtfile" >/dev/null 2>&1
			local meta wt branch path out rc nums
			for meta in "$PWT_DIR/state/$project"/*.meta; do
				[ -f "$meta" ] || continue
				wt=$(basename "$meta" .meta)
				branch=$(state_get "$meta" branch)
				path=$(state_get "$meta" path)
				[ -n "$branch" ] && [ -d "$path" ] || continue
				rc=0
				if declare -F pr_lookup >/dev/null 2>&1; then
					out=$(cd "$path" && PWT_WORKTREE="$wt" PWT_BRANCH="$branch" PWT_WORKTREE_PATH="$path" pr_lookup </dev/null 2>&1) || rc=$?
				elif command -v gh >/dev/null 2>&1; then
					out=$(cd "$path" && gh pr list --head "$branch" --state open --json number --jq '.[].number' </dev/null 2>&1) || rc=$?
				else
					echo "$project/$wt: no pr_lookup() in the Pwtfile and no gh; pr aliases off" >&2
					continue
				fi
				nums=$(printf '%s\n' "$out" | grep -E '^[0-9]+$' | tr '\n' ' ' | sed 's/ $//') || nums=""
				if [ "$rc" -ne 0 ]; then
					echo "$project/$wt: pr lookup failed ($(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')); keeping ${nums:-$(state_get "$meta" pr)}" >&2
					continue
				fi
				state_set "$meta" pr "$nums"
				state_set "$meta" pr_checked_at "$(date +%s)"
			done
		)
	done
}

# ------------------------------------------------------------
# Discovery: a name no worktree answers to yet
# ------------------------------------------------------------
#
# <label>.<project>.<domain> is resolved through the project's own rules
# (its Pwtfile) to the branches that could serve it:
#   pr-<N>          pr_branch() prints the branch of PR $PWT_PR (else gh)
#   a ticket key    TICKET_PATTERN matches the label: ticket_branches()
#                   prints the branches of $PWT_TICKET (else: the branches
#                   on origin whose name holds the key)
#   anything else   the branch on origin whose slug is the label
# Each branch is paired with the worktree that has it checked out, if any.
# Whether a missing worktree may be created is DISCOVERY_CREATE in the
# Pwtfile: off (default), confirm (a button on the router's page) or auto.

# The project whose slug is <slug>, if any
_router_project_by_slug() {
	local pdir project s
	for pdir in "$PWT_PROJECTS_DIR"/*/; do
		[ -f "${pdir}config" ] || continue
		project=$(basename "$pdir")
		s=$(printf '%s' "$project" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/-+/-/g; s/^-//; s/-$//')
		[ "$s" = "$1" ] && {
			echo "$project"
			return 0
		}
	done
	return 1
}

# Resolve a host. Prints, tab-separated:
#   meta  project label kind create
#   cand  branch worktree
# Exit 3 when the host is not a discoverable name of a known project.
_router_resolve() {
	local host="$1" domain rest label pslug project pwtfile main
	host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]' | sed -E 's/:[0-9]+$//; s/\.$//')
	domain=$(_router_get domain | tr '[:upper:]' '[:lower:]')
	case "$host" in *."$domain") ;; *) return 3 ;; esac
	rest="${host%."$domain"}"
	# <label>.<project>: exactly two labels
	case "$rest" in *.*.* | "" | .* | *.) return 3 ;; *.*) ;; *) return 3 ;; esac
	label="${rest%%.*}"
	pslug="${rest#*.}"
	project=$(_router_project_by_slug "$pslug") || return 3
	main=$(get_project_config "$project" path)
	[ -n "$main" ] && [ -d "$main" ] || return 3
	pwtfile=$(_router_project_pwtfile "$project")
	(
		export PWT_PROJECT="$project" MAIN_APP="$main"
		TICKET_PATTERN="" DISCOVERY_CREATE=""
		if [ -n "$pwtfile" ]; then
			# User-provided file, path known only at runtime
			# shellcheck source=/dev/null
			source "$pwtfile" >/dev/null 2>&1
		fi
		local kind="" branches="" b n create meta wt
		if [[ "$label" =~ ^pr-([0-9]+)$ ]]; then
			kind=pr
			n="${BASH_REMATCH[1]}"
			if declare -F pr_branch >/dev/null 2>&1; then
				branches=$(cd "$main" && PWT_PR="$n" pr_branch </dev/null 2>/dev/null) || branches=""
			elif command -v gh >/dev/null 2>&1; then
				branches=$(cd "$main" && gh pr view "$n" --json headRefName --jq .headRefName </dev/null 2>/dev/null) || branches=""
			fi
		elif [ -n "$TICKET_PATTERN" ] && printf '%s' "$label" | grep -qixE "$TICKET_PATTERN" 2>/dev/null; then
			kind=ticket
			if declare -F ticket_branches >/dev/null 2>&1; then
				branches=$(cd "$main" && PWT_TICKET="$label" ticket_branches </dev/null 2>/dev/null) || branches=""
			else
				# The key, not followed by another digit: abc-7 is not abc-77
				branches=$(git -C "$main" for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin 2>/dev/null |
					grep -iE "(^|[^a-z0-9])${label}([^0-9]|\$)") || branches=""
			fi
		else
			kind=branch
			branches=$(git -C "$main" for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin 2>/dev/null |
				awk -v l="$label" '{ s = tolower($0); gsub(/[^a-z0-9-]/, "-", s); gsub(/-+/, "-", s); sub(/^-/, "", s); sub(/-$/, "", s); if (s == l) print }') || branches=""
		fi
		case "${DISCOVERY_CREATE:-off}" in off | confirm | auto) create="${DISCOVERY_CREATE:-off}" ;; *) create=off ;; esac
		# Remote: every visitor is someone else. auto would let any of them
		# check out and run a branch; the confirm button is the most it gets
		[ "$create" = auto ] && [ "$(_router_get remote)" = true ] && create=confirm
		printf 'meta\t%s\t%s\t%s\t%s\n' "$project" "$label" "$kind" "$create"
		printf '%s\n' "$branches" | awk 'NF && $0 != "HEAD" && !seen[$0]++' | while IFS= read -r b; do
			wt=""
			for meta in "$PWT_DIR/state/$project"/*.meta; do
				[ -f "$meta" ] || continue
				[ "$(state_get "$meta" branch)" = "$b" ] && [ -d "$(state_get "$meta" path)" ] && {
					wt=$(basename "$meta" .meta)
					break
				}
			done
			printf 'cand\t%s\t%s\n' "$b" "$wt"
		done
	)
}

# pwt router resolve <host> [--json]
_router_resolve_cmd() {
	local host="" json=false
	while [ $# -gt 0 ]; do
		case "$1" in
		--json) json=true ;;
		-h | --help)
			echo "Usage: pwt router resolve <host> [--json]"
			echo ""
			echo "Which branches (and worktrees) a name like <ticket>.<project>.localhost,"
			echo "pr-<N>.<project>.localhost or <branch>.<project>.localhost points to,"
			echo "by the project's Pwtfile rules (TICKET_PATTERN, ticket_branches(), pr_branch())."
			echo "Exit 3: not a name of a known project, or no branch found."
			return 0
			;;
		-*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		*) host="$1" ;;
		esac
		shift
	done
	[ -n "$host" ] || {
		pwt_error "Usage: pwt router resolve <host> [--json]"
		return "$EXIT_USAGE"
	}
	local out rc=0
	out=$(_router_resolve "$host") || rc=$?
	if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
		[ "$json" = true ] && printf '{"host":%s,"project":null,"candidates":[]}\n' "$(json_str "$host")"
		[ "$json" = true ] || pwt_error "$host is not <name>.<project>.$(_router_get domain) for a known project"
		return "$EXIT_NOT_FOUND"
	fi
	local project label kind create
	IFS=$'\t' read -r _ project label kind create <<<"$(printf '%s\n' "$out" | grep '^meta')"
	local cands
	cands=$(printf '%s\n' "$out" | grep '^cand' || true)
	if [ "$json" = true ]; then
		local rows="" b w
		while IFS=$'\t' read -r _ b w; do
			[ -n "$b" ] || continue
			rows="${rows:+$rows,}$(printf '{"branch":%s,"worktree":%s}' "$(json_str "$b")" "$(json_str_or_null "$w")")"
		done <<<"$cands"
		printf '{"host":%s,"project":%s,"label":%s,"kind":%s,"create":%s,"candidates":[%s]}\n' \
			"$(json_str "$host")" "$(json_str "$project")" "$(json_str "$label")" "$(json_str "$kind")" \
			"$(json_str "$create")" "$rows"
	else
		printf '%s\n' "$cands" | awk -F'\t' 'NF { printf "%-40s %s\n", $2, ($3 == "" ? "(no worktree)" : $3) }'
	fi
	if [ -z "$cands" ]; then
		if [ "$json" != true ]; then
			pwt_error "no branch for '$label' in $project (read as a $kind)"
			echo "  Tried: pr-<N> via pr_branch() or gh; a ticket key via TICKET_PATTERN and" >&2
			echo "  ticket_branches() or the branches on origin; else a branch name on origin." >&2
			echo "  Set TICKET_PATTERN (and ticket_branches()) in the Pwtfile, or: git fetch origin" >&2
		fi
		return "$EXIT_NOT_FOUND"
	fi
	return 0
}

# pwt router discover <host> --create <branch>: make the worktree for one of
# the branches the host resolves to. Never makes it current (the person may
# be working in another one). Refuses a branch the resolution did not offer.
_router_discover_cmd() {
	local host="" branch=""
	while [ $# -gt 0 ]; do
		case "$1" in
		--create)
			branch="${2:-}"
			shift 2 || shift
			continue
			;;
		-h | --help)
			echo "Usage: pwt router discover <host> --create <branch>"
			echo ""
			echo "Create the worktree for <branch>, one of the branches <host> resolves to"
			echo "(see pwt router resolve). It is not made current."
			return 0
			;;
		-*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		*) host="$1" ;;
		esac
		shift
	done
	[ -n "$host" ] && [ -n "$branch" ] || {
		pwt_error "Usage: pwt router discover <host> --create <branch>"
		return "$EXIT_USAGE"
	}
	local out project wt
	out=$(_router_resolve "$host") || {
		pwt_error "$host is not a discoverable name"
		return "$EXIT_NOT_FOUND"
	}
	project=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "meta" { print $2 }')
	if ! printf '%s\n' "$out" | awk -F'\t' -v b="$branch" '$1 == "cand" && $2 == b { f = 1 } END { exit !f }'; then
		pwt_error "$branch is not one of the branches $host resolves to"
		printf '%s\n' "$out" | awk -F'\t' '$1 == "cand" { print "  " $2 }' >&2
		return "$EXIT_USAGE"
	fi
	wt=$(printf '%s\n' "$out" | awk -F'\t' -v b="$branch" '$1 == "cand" && $2 == b { print $3 }')
	if [ -n "$wt" ]; then
		echo "$wt"
		return 0
	fi
	wt=$(extract_worktree_name "$branch")
	"$(_pwt_realpath "$0")" --project "$project" create "$wt" --branch "$branch" --from "origin/$branch" --no-use >&2 || return $?
	events_append "$project" "$wt" "discovered" "host=$host branch=$branch"
	echo "$wt"
}

# ------------------------------------------------------------
# Registered names: other tools behind the router
# ------------------------------------------------------------
#
# A tool that runs something per change (a review app, an agent runner)
# registers it by name instead of owning a port and a proxy of its own:
#   pwt router register chg-42.myapp --port auto --start '<cmd>' --cwd <dir>
# The name is the host before the router's domain. Its process runs as a pwt
# server job of the pseudo-project @registry, so wake on request, idle stop,
# the cap, the busy check and sleep_veto treat it as any worktree's server.
ROUTER_REGISTRY="@registry"

_router_registry_dir() {
	echo "$PWT_DIR/router/registry"
}

_router_registry_file() {
	echo "$(_router_registry_dir)/$1.reg"
}

# A registered name: dot-separated host labels, lowercase [a-z0-9-]
_router_valid_name() {
	[[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]]
}

# A free port for --port auto: in registry_ports, not registered, not
# allocated to a worktree, not listening
_router_registry_free_port() {
	local range lo hi p reg taken
	range=$(_router_get registry_ports)
	lo="${range%-*}"
	hi="${range#*-}"
	[[ "$lo" =~ ^[0-9]+$ ]] && [[ "$hi" =~ ^[0-9]+$ ]] || return 1
	taken=" "
	for reg in "$(_router_registry_dir)"/*.reg; do
		[ -f "$reg" ] && taken+="$(state_get "$reg" port) "
	done
	taken+="$(cat "$PWT_DIR"/state/*/*.meta 2>/dev/null | sed -n 's/^port=//p' | tr '\n' ' ')"
	for ((p = lo; p <= hi; p++)); do
		case "$taken" in *" $p "*) continue ;; esac
		(exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && continue
		echo "$p"
		return 0
	done
	return 1
}

_router_registered_url() {
	local domain host
	domain=$(_router_get domain)
	host="$1${domain:+.$domain}"
	_router_url "$host"
}

# pwt router register <name> --port N|auto [--start CMD] [--cwd DIR] [--json]
_router_register_cmd() {
	local name="" port="" socket="" start="" cwd="" json=false idle_from=request
	while [ $# -gt 0 ]; do
		case "$1" in
		--port)
			port="${2:-}"
			shift 2 || shift
			continue
			;;
		--socket)
			socket="${2:-}"
			shift 2 || shift
			continue
			;;
		--idle-from)
			idle_from="${2:-}"
			shift 2 || shift
			continue
			;;
		--start)
			start="${2:-}"
			shift 2 || shift
			continue
			;;
		--cwd)
			cwd="${2:-}"
			shift 2 || shift
			continue
			;;
		--json) json=true ;;
		-h | --help)
			echo "Usage: pwt router register <name> --port <N|auto>|--socket <path> [--start <cmd>] [--cwd <dir>]"
			echo "                           [--idle-from request|start] [--json]"
			echo ""
			echo "Put something another tool runs behind the router as <name>.<domain>"
			echo "(chg-42.myapp -> http://chg-42.myapp.localhost:<router port>)."
			echo "  --port auto   Pick a free port in registry_ports"
			echo "  --socket PATH Serve on a unix socket instead (absolute path; --start gets"
			echo "                \$SOCKET). Nothing else on the machine can take it."
			echo "  --start CMD   Started (sh -c, in --cwd, with PORT) on the first request;"
			echo "                idle stop, the cap and sleep_veto apply as to worktrees"
			echo "  --idle-from   request (default): the idle clock starts at the first request"
			echo "                through the router; start: also when it is started by"
			echo "                wake or open, so a name nobody visits still sleeps"
			echo "See also: pwt router open|wake|sleep|unregister <name>"
			return 0
			;;
		-*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		*) name="$1" ;;
		esac
		shift
	done
	if [ "$idle_from" != request ] && [ "$idle_from" != start ]; then
		pwt_error "Error: --idle-from is request or start (got '${idle_from}')"
		return "$EXIT_USAGE"
	fi
	if [ -z "$name" ] || ! _router_valid_name "$name"; then
		pwt_error "Error: name must be host labels, lowercase [a-z0-9-] joined by dots (got '${name}')"
		return "$EXIT_USAGE"
	fi
	if [ -n "$socket" ]; then
		if [ -n "$port" ]; then
			pwt_error "Error: register takes --port or --socket, not both"
			return "$EXIT_USAGE"
		fi
		if [[ "$socket" != /* ]] || [[ "$socket" =~ [[:space:]] ]]; then
			pwt_error "Error: --socket takes an absolute path without spaces (got '$socket')"
			return "$EXIT_USAGE"
		fi
	elif [ "$port" = auto ]; then
		port=$(_router_registry_free_port) || {
			pwt_error "Error: no free port in registry_ports ($(_router_get registry_ports))"
			return "$EXIT_CONFLICT"
		}
	elif ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
		pwt_error "Error: --port takes a port number or auto"
		return "$EXIT_USAGE"
	fi
	local reg other
	for reg in "$(_router_registry_dir)"/*.reg; do
		[ -f "$reg" ] || continue
		other=$(state_get "$reg" name)
		[ "$other" != "$name" ] && [ -n "$port" ] && [ "$(state_get "$reg" port)" = "$port" ] && {
			pwt_error "Error: port $port is already registered as $other"
			return "$EXIT_CONFLICT"
		}
		[ "$other" != "$name" ] && [ -n "$socket" ] && [ "$(state_get "$reg" socket)" = "$socket" ] && {
			pwt_error "Error: socket $socket is already registered as $other"
			return "$EXIT_CONFLICT"
		}
	done
	if [ -n "$cwd" ]; then
		[ -d "$cwd" ] || {
			pwt_error "Error: --cwd $cwd is not a directory"
			return "$EXIT_USAGE"
		}
		cwd=$(cd "$cwd" && pwd -P)
	fi
	mkdir -p "$(_router_registry_dir)"
	reg=$(_router_registry_file "$name")
	: >"$reg.tmp.$$"
	state_set "$reg.tmp.$$" name "$name"
	state_set "$reg.tmp.$$" port "$port"
	state_set "$reg.tmp.$$" socket "$socket"
	state_set "$reg.tmp.$$" start "$start"
	state_set "$reg.tmp.$$" cwd "$cwd"
	state_set "$reg.tmp.$$" idle_from "$idle_from"
	state_set "$reg.tmp.$$" registered_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	mv "$reg.tmp.$$" "$reg"
	local url domain
	domain=$(_router_get domain)
	url=$(_router_registered_url "$name")
	if [ "$json" = true ]; then
		printf '{"name":%s,"host":%s,"port":%s,"socket":%s,"url":%s,"start":%s,"idle_from":%s}\n' "$(json_str "$name")" \
			"$(json_str "$name${domain:+.$domain}")" "$(json_num_or_null "$port")" "$(json_str_or_null "$socket")" \
			"$(json_str "$url")" "$(json_str_or_null "$start")" "$(json_str "$idle_from")"
	else
		echo "registered: $name -> ${socket:-port $port}"
		echo "  url: $url"
		[ -n "$start" ] || echo "  no --start: run it yourself on ${socket:-port $port}" >&2
	fi
}

_router_require_registered() {
	local reg
	reg=$(_router_registry_file "$1")
	[ -f "$reg" ] || {
		pwt_error "Error: $1 is not registered (pwt router register $1 --port auto --start <cmd>)"
		return "$EXIT_NOT_FOUND"
	}
	echo "$reg"
}

# Does a registered name answer: its TCP port, or its unix socket (bash
# cannot connect to one; node can, and the router needs node anyway)
_router_registered_listening() {
	local port="$1" socket="${2:-}"
	if [ -n "$socket" ]; then
		[ -S "$socket" ] || return 1
		node -e 'require("net").connect({path: process.argv[1]}).on("connect", () => process.exit(0)).on("error", () => process.exit(1))' \
			"$socket" 2>/dev/null
		return
	fi
	[[ "$port" =~ ^[0-9]+$ ]] && (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null
}

# pwt router wake <name> [--wait]: start a registered name's command
_router_registered_wake() {
	local name="" wait=false reg port socket start cwd url
	while [ $# -gt 0 ]; do
		case "$1" in
		--wait) wait=true ;;
		-*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		*) name="$1" ;;
		esac
		shift
	done
	reg=$(_router_require_registered "$name") || return $?
	port=$(state_get "$reg" port)
	socket=$(state_get "$reg" socket)
	start=$(state_get "$reg" start)
	cwd=$(state_get "$reg" cwd)
	url=$(_router_registered_url "$name")
	if _router_registered_listening "$port" "$socket"; then
		echo "awake: $url"
		return 0
	fi
	if [ -z "$start" ]; then
		pwt_error "Error: $name was registered with no --start; run it yourself on ${socket:-port $port}"
		return "$EXIT_NOT_FOUND"
	fi
	load_module jobs
	_init_jobs_dir
	if ! check_duplicate_job "$name" server >/dev/null 2>&1; then
		local id log pid pgid
		id=$(_generate_job_id "$name" server)
		log="$PWT_JOBS_DIR/$id.log"
		# A socket file its last process left behind would refuse the bind
		[ -n "$socket" ] && [ -S "$socket" ] && rm -f "$socket"
		pid=$(cd "${cwd:-$HOME}" && PORT="$port" PWT_PORT="$port" SOCKET="$socket" PWT_SOCKET="$socket" \
			PWT_URL="$url" _pwt_daemonize "$log" truncate /bin/sh -c "$start") || pid=""
		[[ "$pid" =~ ^[0-9]+$ ]] || {
			pwt_error "Error: $name did not start (see $log)"
			return "$EXIT_ERROR"
		}
		pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
		[ "$pgid" = "$pid" ] || pgid=""
		_save_job "$id" "$pid" "$pgid" server "$name" "$ROUTER_REGISTRY" "$log"
		# --idle-from start: this start begins the idle clock
		[ "$(state_get "$reg" idle_from)" = start ] && router_touch "$ROUTER_REGISTRY" "$name"
	fi
	if [ "$wait" = true ]; then
		local i timeout
		timeout=$(_router_get boot_timeout)
		for ((i = 0; i < ${timeout:-120} * 10; i++)); do
			_router_registered_listening "$port" "$socket" && {
				echo "awake: $url"
				return 0
			}
			sleep 0.1
		done
		pwt_error "Error: $name not listening on ${socket:-port $port} after ${timeout}s"
		return "$EXIT_TIMEOUT"
	fi
	echo "booting: $url"
}

# pwt router sleep <name> [--idle]: stop a registered name's process
_router_registered_sleep() {
	local name="" idle=false reg veto rc=0
	while [ $# -gt 0 ]; do
		case "$1" in
		--idle) idle=true ;;
		-*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		*) name="$1" ;;
		esac
		shift
	done
	reg=$(_router_require_registered "$name") || return $?
	if [ "$idle" = true ]; then
		if _router_instance_busy "$ROUTER_REGISTRY" "$name"; then
			pwt_error "Busy: $name has a request in flight; not stopping"
			return "$EXIT_CONFLICT"
		fi
		if veto=$(router_sleep_vetoed "$ROUTER_REGISTRY" "$name"); then
			pwt_error "Kept awake: $name ($veto)"
			return "$EXIT_CONFLICT"
		fi
	fi
	router_stop_instance "$ROUTER_REGISTRY" "$name" >/dev/null || rc=$?
	[ "$rc" -eq 0 ] || [ "$rc" -eq "$EXIT_NOT_FOUND" ] || return "$rc"
	echo "asleep: $name"
}

# pwt router unregister <name>
_router_unregister_cmd() {
	local reg
	reg=$(_router_require_registered "${1:-}") || return $?
	router_stop_instance "$ROUTER_REGISTRY" "$1" >/dev/null 2>&1 || true
	rm -f "$reg" "$(_router_touch_file "$ROUTER_REGISTRY" "$1")"
	echo "unregistered: $1"
}

# pwt router open <name|worktree> [--print]: the URL, opened in a browser
# unless --print (or nothing here opens URLs)
_router_open_cmd() {
	local target="" print=false url="" name
	while [ $# -gt 0 ]; do
		case "$1" in
		--print) print=true ;;
		-*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		*) target="$1" ;;
		esac
		shift
	done
	[ -n "$target" ] || {
		pwt_error "Usage: pwt router open <name|worktree> [--print]"
		return "$EXIT_USAGE"
	}
	if [ -f "$(_router_registry_file "$target")" ]; then
		url=$(_router_registered_url "$target")
	elif [ -n "${CURRENT_PROJECT:-}" ] && name=$(basename "$(resolve_worktree_path "$target" 2>/dev/null)" 2>/dev/null) &&
		[ -n "$name" ] && [ -f "$PWT_DIR/state/$CURRENT_PROJECT/$name.meta" ]; then
		router_export_env "$CURRENT_PROJECT" "$name" "$(get_metadata "$name" port)"
		url="${PWT_URL:-$PWT_PUBLIC_URL}"
	fi
	[ -n "$url" ] || {
		pwt_error "Error: no registered name or worktree called $target"
		return "$EXIT_NOT_FOUND"
	}
	echo "$url"
	[ "$print" = true ] && return 0
	if command -v open >/dev/null 2>&1; then
		open "$url" >/dev/null 2>&1 || true
	elif command -v xdg-open >/dev/null 2>&1; then
		xdg-open "$url" >/dev/null 2>&1 || true
	fi
}

# pwt router aliases [--refresh] [--json]: every worktree alias and where
# it goes; --refresh asks the forges for pull requests first
_router_aliases_cmd() {
	local refresh=false json=false
	while [ $# -gt 0 ]; do
		case "$1" in
		--refresh) refresh=true ;;
		--json) json=true ;;
		-h | --help)
			echo "Usage: pwt router aliases [--refresh] [--json]"
			echo ""
			echo "List worktree aliases (Pwtfile ALIASES=branch,ticket,pr and aliases())."
			echo "  --refresh  Ask each project's forge for open pull requests first"
			echo "             (Pwtfile pr_lookup(), else gh) and keep them as pr-<N>"
			return 0
			;;
		*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		esac
		shift
	done
	[ "$refresh" = true ] && _router_refresh_prs 2>&1
	local routes
	routes=$(_router_rows | _router_render | awk -F'\t' -v OFS='\t' '$5 ~ /^=/ { print $1, $2, $3, substr($5, 2) }')
	if [ "$json" = true ]; then
		printf '%s\n' "$routes" | awk -F'\t' '
			function q(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return "\"" s "\"" }
			NF { printf "%s{\"host\":%s,\"project\":%s,\"worktree\":%s,\"alias\":%s}", sep, q($1), q($2), q($3), q($4); sep = "," }
			BEGIN { printf "[" } END { print "]" }'
		return 0
	fi
	if [ -z "$routes" ]; then
		echo "(no worktree aliases: add ALIASES=branch,ticket,pr to a Pwtfile)"
		return 0
	fi
	printf '%s\n' "$routes" | awk -F'\t' '{ printf "%-48s %s/%s\n", $1, $2, $3 }'
}

cmd_router() {
	local subcmd="${1:-status}"
	shift || true

	case "$subcmd" in
	-h | --help | help)
		_router_help
		;;
	up | start)
		local foreground=false
		while [ $# -gt 0 ]; do
			case "$1" in
			--port | -p)
				_router_set_option port "${2:-}" || return $?
				shift 2
				;;
			--listen)
				_router_set_option listen "${2:-}" || return $?
				shift 2
				;;
			--foreground)
				foreground=true
				shift
				;;
			*)
				pwt_error "Unknown option: $1"
				return "$EXIT_USAGE"
				;;
			esac
		done
		if [ "$foreground" = true ]; then
			command -v node >/dev/null 2>&1 || {
				pwt_error "Error: node is required for pwt router"
				return "$EXIT_DEPENDENCY"
			}
			_router_node_env exec node "$PWT_LIB/router.js"
		fi
		_router_start || return $?
		echo "Router running (status page: http://localhost:$(_router_get port))"
		echo "  Worktrees: pwt router routes"
		;;
	down | stop)
		_router_stop
		;;
	restart)
		_router_stop >/dev/null
		_router_start || return $?
		echo "Router running on port $(_router_get port)"
		;;
	status)
		_router_status "$@"
		;;
	aliases)
		_router_aliases_cmd "$@"
		;;
	resolve)
		_router_resolve_cmd "$@"
		;;
	register)
		_router_register_cmd "$@"
		;;
	unregister)
		_router_unregister_cmd "$@"
		;;
	open)
		_router_open_cmd "$@"
		;;
	touch)
		_router_touch_cmd "$@"
		;;
	wake)
		_router_registered_wake "$@"
		;;
	sleep)
		_router_registered_sleep "$@"
		;;
	discover)
		_router_discover_cmd "$@"
		;;
	routes)
		case "${1:-}" in
		--json) _router_routes json ;;
		--porcelain) _router_routes porcelain ;;
		"") _router_routes text ;;
		*)
			pwt_error "Unknown option: $1"
			return "$EXIT_USAGE"
			;;
		esac
		;;
	url)
		require_project
		local target="${1:-}" name
		if [ -z "$target" ]; then
			name=$(get_current_from_symlink 2>/dev/null || true)
			[[ "$PWD" == "$WORKTREES_DIR"/* ]] && name=$(basename "${PWD#"$WORKTREES_DIR"/}")
			name="${name%%/*}"
		elif [ "$target" = "@" ]; then
			name="@"
		else
			local path
			path=$(resolve_worktree_path "$target" 2>/dev/null || true)
			[ -n "$path" ] && [ -d "$path" ] && name=$(basename "$path")
		fi
		if [ -z "${name:-}" ]; then
			pwt_error "Error: Worktree not found: ${target:-(none current)}"
			return "$EXIT_NOT_FOUND"
		fi
		local wt_port
		if [ "$name" = "@" ]; then
			wt_port="${BASE_PORT:-5000}"
		else
			wt_port=$(get_metadata "$name" "port")
		fi
		router_export_env "$CURRENT_PROJECT" "$name" "$wt_port"
		if [ "$(_router_get host_routing)" = true ] && [ -n "$PWT_URL" ]; then
			echo "$PWT_URL"
			return 0
		fi
		if [ -z "$PWT_PUBLIC_URL" ]; then
			pwt_error "Error: No public port for $name (pwt port ${wt_port:-unknown})"
			return "$EXIT_NOT_FOUND"
		fi
		echo "$PWT_PUBLIC_URL"
		;;
	config)
		local key="${1:-}" value
		if [ -z "$key" ]; then
			printf '%s\n' "$_ROUTER_KEYS" | while IFS=$'\t' read -r key _ _; do
				printf '%s=%s\n' "$key" "$(_router_get "$key")"
			done
			return 0
		fi
		if ! _router_key_default "$key" >/dev/null; then
			_router_set_option "$key" "" # prints the error and the list
			return $?
		fi
		if [ $# -lt 2 ]; then
			_router_get "$key"
			return 0
		fi
		value="$2"
		if [ "$value" = "--unset" ]; then
			state_del "$PWT_DIR/config" "router.$key"
			echo "router.$key reset to default: $(_router_get "$key")"
			return 0
		fi
		_router_set_option "$key" "$value" || return $?
		echo "router.$key=$value"
		case "$key" in
		port | listen)
			_router_is_running && echo "  Restart to apply: pwt router restart"
			;;
		esac
		return 0
		;;
	logs | log)
		local log_file
		log_file=$(_router_log_file)
		[ -f "$log_file" ] || {
			echo "No router log found"
			return 0
		}
		if [ "${1:-}" = "-f" ] || [ "${1:-}" = "--follow" ]; then
			tail -f "$log_file"
		else
			tail -50 "$log_file"
		fi
		;;
	*)
		pwt_error "Unknown router command: $subcmd"
		echo "Run 'pwt router help' for usage" >&2
		return "$EXIT_USAGE"
		;;
	esac
}
