#!/usr/bin/env bats
# Sleep and wake: a worktree's whole dev set (its pwt server job: web,
# watchers, workers) stops when nobody uses it and starts again on demand.
# Every state is visible to a machine: `servers --json` says awake, booting
# or asleep; a sleeping name answers 503 with X-Pwt-State and Retry-After;
# every "asleep" message names the command that wakes it.

load test_helper

setup() {
    setup_test_env
    command -v node >/dev/null 2>&1 || skip "node is required for sleep tests"

    export TEST_WORKTREES="$TEST_TEMP_DIR/worktrees"
    # 49100-49549: own range. Worktree ports base+1.., public ports at +200,
    # the router's own port at +300: everything below base+350.
    export TEST_BASE_PORT=$((49100 + (RANDOM % 3) * 50))
    export TEST_ROUTER_PORT=$((TEST_BASE_PORT + 300))
    mkdir -p "$TEST_WORKTREES" "$PWT_DIR/projects/test-project"
    cat >|"$PWT_DIR/projects/test-project/config" <<EOF
path=$TEST_REPO
worktrees_dir=$TEST_WORKTREES
branch_prefix=test/
base_port=$TEST_BASE_PORT
EOF
    printf 'router.port=%s\nrouter.port_offset=200\nrouter.listen=127.0.0.1\n' \
        "$TEST_ROUTER_PORT" >|"$PWT_DIR/config"
    export PWT_ROUTER_REFRESH_MS=500
    export PWT_ROUTER_IDLE_TICK_MS=300

    cd "$TEST_REPO"
    cat >|"$TEST_REPO/Pwtfile" <<'EOF'
server() {
    [ -f "$MAIN_APP/.slow" ] && sleep 3
    exec node -e '
require("http").createServer((req, res) => res.end(process.env.PWT_WORKTREE + "\n"))
  .listen(Number(process.env.PWT_PORT), "127.0.0.1");
'
}
EOF
}

teardown() {
    "$PWT_BIN" router down >/dev/null 2>&1 || true
    "$PWT_BIN" jobs stop --all >/dev/null 2>&1 || true
    kill_test_jobs
    sleep 0.5
    kill_test_jobs
    if command -v lsof >/dev/null 2>&1 && [ -n "${TEST_BASE_PORT:-}" ]; then
        local pids
        pids=$(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null |
            awk -v lo="$TEST_BASE_PORT" -v hi="$((TEST_BASE_PORT + 349))" \
                'NR > 1 { n = split($9, a, ":"); p = a[n] + 0; if (p >= lo && p <= hi) print $2 }' | sort -u)
        [ -n "$pids" ] && echo "$pids" | xargs kill -9 2>/dev/null || true
    fi
    teardown_test_env
}

state_get_port() {
    sed -n 's/^port=//p' "$PWT_DIR/state/test-project/$1.meta"
}

listening() {
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# "<status> <x-pwt-state> <retry-after> <body>" for a GET through node
http_get_state() {
    node -e '
const http = require("http");
const [port, accept] = process.argv.slice(1);
http.get({host: "127.0.0.1", port: Number(port), path: "/", headers: {accept}}, (res) => {
  let b = ""; res.on("data", (c) => b += c);
  res.on("end", () => process.stdout.write([res.statusCode, res.headers["x-pwt-state"] || "-",
    res.headers["retry-after"] || "-", b].join(" ")));
}).on("error", (e) => { console.error(e.message); process.exit(1); });
' "$1" "${2:-*/*}"
}

@test "wake --wait starts the server and exits when it listens, printing the URL" {
    "$PWT_BIN" create SLEEP-WAKE HEAD >/dev/null
    local port
    port=$(state_get_port SLEEP-WAKE)
    ! listening "$port"

    run "$PWT_BIN" wake SLEEP-WAKE --wait
    [ "$status" -eq 0 ]
    listening "$port"
    [[ "$output" == *"http://localhost:$port"* ]]

    # Awake already: nothing to do, same answer
    run "$PWT_BIN" wake SLEEP-WAKE --wait
    [ "$status" -eq 0 ]
    [[ "$output" == *"http://localhost:$port"* ]]
}

@test "sleep stops the worktree's server job, and servers --json says asleep with the wake command" {
    "$PWT_BIN" create SLEEP-ONE HEAD >/dev/null
    local port
    port=$(state_get_port SLEEP-ONE)
    "$PWT_BIN" wake SLEEP-ONE --wait >/dev/null

    run "$PWT_BIN" servers --json
    [[ "$output" == *'"url":"http://localhost:'"$port"'","state":"awake"'* ]]

    run "$PWT_BIN" sleep SLEEP-ONE
    [ "$status" -eq 0 ]
    ! listening "$port"

    run "$PWT_BIN" servers --all --json
    [[ "$output" == *'"url":"http://localhost:'"$port"'","state":"asleep"'* ]]
    [[ "$output" == *'"wake":"pwt --project test-project wake SLEEP-ONE --wait"'* ]]
}

@test "a server --names start is recorded: info and servers --json give its names URL while it runs" {
    "$PWT_BIN" create SLEEP-NAMED HEAD >/dev/null
    local port i
    port=$(state_get_port SLEEP-NAMED)
    "$PWT_BIN" server SLEEP-NAMED --names --bg >/dev/null 2>&1
    for i in $(seq 1 100); do listening "$port" && break; sleep 0.1; done
    listening "$port"

    run "$PWT_BIN" info SLEEP-NAMED --json
    [[ "$output" == *'"url": "http://sleep-named.test-project.localhost:'"$port"'"'* ]]
    run "$PWT_BIN" servers --json
    [[ "$output" == *'"url":"http://sleep-named.test-project.localhost:'"$port"'","state":"awake"'* ]]
    run "$PWT_BIN" wake SLEEP-NAMED
    [[ "$output" == *"awake: http://sleep-named.test-project.localhost:$port"* ]]

    # One run: once it stops, the project's provider (ports) holds again
    "$PWT_BIN" sleep SLEEP-NAMED >/dev/null
    run "$PWT_BIN" servers --all --json
    [[ "$output" == *'"url":"http://localhost:'"$port"'","state":"asleep"'* ]]

    # A later start without --names records ports
    "$PWT_BIN" wake SLEEP-NAMED --wait >/dev/null
    run "$PWT_BIN" info SLEEP-NAMED --json
    [[ "$output" == *'"url": "http://localhost:'"$port"'"'* ]]
}

@test "servers --json says booting while the server starts" {
    "$PWT_BIN" create SLEEP-BOOT HEAD >/dev/null
    local port
    port=$(state_get_port SLEEP-BOOT)
    touch "$TEST_REPO/.slow"
    "$PWT_BIN" server SLEEP-BOOT --bg >/dev/null 2>&1

    run "$PWT_BIN" servers --json
    [[ "$output" == *'"url":"http://localhost:'"$port"'","state":"booting"'* ]]
}

@test "a veto command keeps a worktree awake and says why" {
    "$PWT_BIN" create SLEEP-VETO HEAD >/dev/null
    local port
    port=$(state_get_port SLEEP-VETO)
    "$PWT_BIN" wake SLEEP-VETO --wait >/dev/null
    # The veto sees which worktree is about to sleep
    cat >"$TEST_TEMP_DIR/veto" <<'EOF'
#!/bin/sh
[ "$PWT_WORKTREE" = SLEEP-VETO ] || exit 0
echo "an agent is testing $PWT_PROJECT/$PWT_WORKTREE"
exit 1
EOF
    chmod +x "$TEST_TEMP_DIR/veto"
    "$PWT_BIN" router config sleep_veto "$TEST_TEMP_DIR/veto" >/dev/null

    run "$PWT_BIN" sleep SLEEP-VETO
    [ "$status" -eq 4 ]
    [[ "$output" == *"an agent is testing test-project/SLEEP-VETO"* ]]
    [[ "$output" == *"pwt --project test-project sleep SLEEP-VETO --force"* ]]
    listening "$port"

    # The router's idle stop runs the same check
    run "$PWT_BIN" servers stop SLEEP-VETO --idle
    [ "$status" -eq 4 ]
    listening "$port"

    run "$PWT_BIN" sleep SLEEP-VETO --force
    [ "$status" -eq 0 ]
    ! listening "$port"
}

@test "sleep --idle sleeps servers past their idle window and keeps recent ones" {
    "$PWT_BIN" create SLEEP-OLD HEAD >/dev/null
    "$PWT_BIN" create SLEEP-NEW HEAD >/dev/null
    local old new now
    old=$(state_get_port SLEEP-OLD)
    new=$(state_get_port SLEEP-NEW)
    "$PWT_BIN" wake SLEEP-OLD --wait >/dev/null
    "$PWT_BIN" wake SLEEP-NEW --wait >/dev/null
    "$PWT_BIN" router config idle_minutes 5 >/dev/null
    now=$(date +%s)
    mkdir -p "$PWT_DIR/router"
    printf 'test-project\tSLEEP-OLD\t%s\t0\ntest-project\tSLEEP-NEW\t%s\t0\n' \
        "$((now - 600))" "$((now - 30))" >|"$PWT_DIR/router/activity"

    run "$PWT_BIN" sleep --idle
    [ "$status" -eq 0 ]
    [[ "$output" == *"SLEEP-OLD"* ]]
    ! listening "$old"
    listening "$new"
}

@test "a sleeping name answers 503 with X-Pwt-State and Retry-After, then wakes" {
    "$PWT_BIN" create SLEEP-HTTP HEAD >/dev/null
    local port pub
    port=$(state_get_port SLEEP-HTTP)
    pub=$((port + 200))
    touch "$TEST_REPO/.slow"
    "$PWT_BIN" router config hold_seconds 1 >/dev/null
    run "$PWT_BIN" router up
    [ "$status" -eq 0 ]

    run http_get_state "$pub"
    [ "$status" -eq 0 ]
    [[ "$output" == "503 booting 5 "* ]]
    [[ "$output" == *"pwt --project test-project wake SLEEP-HTTP --wait"* ]]

    # The browser's boot page carries the state too
    run http_get_state "$pub" "text/html"
    [[ "$output" == "503 booting "* ]]

    wait_for "listening $port" 15
    run http_get_state "$pub"
    [[ "$output" == "200 - - SLEEP-HTTP"* ]]
}

# A finished boot of <ms> milliseconds, as pwt server records it
record_boot() {
    mkdir -p "$PWT_DIR/state/test-project"
    printf '{"step":"boot","state":"done","duration_ms":%s,"ts_ms":1}\n' "$2" \
        >|"$PWT_DIR/state/test-project/$1.boot.jsonl"
}

# The idle window (8th column of routes --porcelain) of a worktree
idle_seconds_of() {
    "$PWT_BIN" router routes --porcelain | awk -F'\t' -v w="$1" '$3 == w && $5 == "" { print $8 }'
}

@test "idle window is fixed idle_minutes unless idle_boot_factor is set" {
    "$PWT_BIN" create IDLE-FIXED HEAD >/dev/null
    record_boot IDLE-FIXED 5000
    "$PWT_BIN" router config idle_minutes 30 >/dev/null

    run idle_seconds_of IDLE-FIXED
    [ "$output" = "1800" ]
}

@test "adaptive idle: factor x last good boot, held between floor and idle_minutes" {
    "$PWT_BIN" create IDLE-MID HEAD >/dev/null
    "$PWT_BIN" create IDLE-FAST HEAD >/dev/null
    "$PWT_BIN" create IDLE-SLOW HEAD >/dev/null
    "$PWT_BIN" create IDLE-NEVER HEAD >/dev/null
    record_boot IDLE-MID 5000    # 5 s x 60 = 300 s
    record_boot IDLE-FAST 500    # 30 s, under the 2 min floor
    record_boot IDLE-SLOW 100000 # 6000 s, over the 30 min ceiling
    "$PWT_BIN" router config idle_minutes 30 >/dev/null
    "$PWT_BIN" router config idle_boot_factor 60 >/dev/null
    "$PWT_BIN" router config idle_floor_minutes 2 >/dev/null

    [ "$(idle_seconds_of IDLE-MID)" = "300" ]
    [ "$(idle_seconds_of IDLE-FAST)" = "120" ]
    [ "$(idle_seconds_of IDLE-SLOW)" = "1800" ]
    # Never booted: nothing measured, the ceiling
    [ "$(idle_seconds_of IDLE-NEVER)" = "1800" ]

    run "$PWT_BIN" servers --all --json
    [[ "$output" == *'"name":"IDLE-MID"'*'"idle_seconds":300'* ]]
}

@test "a Pwtfile sets the project's own floor and ceiling" {
    "$PWT_BIN" create IDLE-PROJ HEAD >/dev/null
    "$PWT_BIN" create IDLE-PROJ2 HEAD >/dev/null
    record_boot IDLE-PROJ 500
    record_boot IDLE-PROJ2 100000
    printf 'IDLE_FLOOR_MINUTES=10\nIDLE_MAX_MINUTES=20\n' >>"$TEST_REPO/Pwtfile"
    "$PWT_BIN" router config idle_boot_factor 60 >/dev/null

    [ "$(idle_seconds_of IDLE-PROJ)" = "600" ]
    [ "$(idle_seconds_of IDLE-PROJ2)" = "1200" ]
}

@test "sleep --idle uses the adaptive window" {
    "$PWT_BIN" create IDLE-ADAPT HEAD >/dev/null
    local port now
    port=$(state_get_port IDLE-ADAPT)
    "$PWT_BIN" wake IDLE-ADAPT --wait >/dev/null
    # The job's watcher records the real boot just after the port opens;
    # let it finish, or it lands after the 2 s boot recorded below
    wait_for "grep -q '\"step\":\"boot\",\"state\":\"done\"' '$PWT_DIR/state/test-project/IDLE-ADAPT.boot.jsonl'" 10
    record_boot IDLE-ADAPT 2000 # 2 s x 60 = 120 s
    "$PWT_BIN" router config idle_minutes 30 >/dev/null
    "$PWT_BIN" router config idle_boot_factor 60 >/dev/null
    "$PWT_BIN" router config idle_floor_minutes 1 >/dev/null
    now=$(date +%s)
    mkdir -p "$PWT_DIR/router"
    printf 'test-project\tIDLE-ADAPT\t%s\t0\n' "$((now - 200))" >|"$PWT_DIR/router/activity"

    run "$PWT_BIN" sleep --idle
    [ "$status" -eq 0 ]
    [[ "$output" == *"asleep: IDLE-ADAPT"* ]]
    ! listening "$port"
}

@test "a fractional idle_minutes holds under a locale with a decimal comma" {
    local loc
    loc=$(locale -a 2>/dev/null | grep -iE '^(de_DE|pt_BR|fr_FR)\.utf-?8$' | head -1)
    [ -n "$loc" ] || skip "no comma-decimal locale installed"
    "$PWT_BIN" create IDLE-LOCALE HEAD >/dev/null
    "$PWT_BIN" router config idle_minutes 0.5 >/dev/null

    LC_ALL="$loc" run idle_seconds_of IDLE-LOCALE
    [ "$output" = "30" ]
}

# A server like a framework that checks the Host header: /up answers 403
# unless the host is in $ALLOW_HOST, after $READY_DELAY ms answers 503
ready_pwtfile() {
    cat >|"$TEST_REPO/Pwtfile" <<EOF2
READY_PATH=/up
server() {
    exec node -e '
const t0 = Date.now();
require("http").createServer((req, res) => {
  const host = String(req.headers.host || "").replace(/:\\d+\$/, "");
  if (host !== process.env.ALLOW_HOST) { res.statusCode = 403; return res.end("Blocked host: " + host); }
  if (Date.now() - t0 < Number(process.env.READY_DELAY || 0)) { res.statusCode = 503; return res.end("booting"); }
  res.end("up");
}).listen(Number(process.env.PWT_PORT), "127.0.0.1");
'
}
EOF2
}

@test "READY_PATH: a 403 for the worktree's host fails the boot and says which host" {
    ready_pwtfile
    "$PWT_BIN" config url_provider names >/dev/null
    "$PWT_BIN" create READY-403 HEAD >/dev/null
    export ALLOW_HOST=localhost

    run "$PWT_BIN" wake READY-403 --wait
    [ "$status" -eq 1 ]
    [[ "$output" == *"/up with Host ready-403.test-project.localhost answered 403"* ]]
}

@test "READY_PATH: ready only once the path answers, with the worktree's host" {
    ready_pwtfile
    "$PWT_BIN" config url_provider names >/dev/null
    "$PWT_BIN" create READY-OK HEAD >/dev/null
    export ALLOW_HOST=ready-ok.test-project.localhost READY_DELAY=1500

    run "$PWT_BIN" wake READY-OK --wait
    [ "$status" -eq 0 ]
    [[ "$output" == *"awake: http://ready-ok.test-project.localhost:"* ]]
    # The job's watcher records it a moment after wait's own check passed
    wait_for "grep -q '\"step\":\"listen\",\"state\":\"done\"' '$PWT_DIR/state/test-project/READY-OK.boot.jsonl'" 10
    # Ready means the path answers now, not that the port opened
    run node -e '
require("http").get({host: "127.0.0.1", port: Number(process.argv[1]), path: "/up",
  headers: {host: "ready-ok.test-project.localhost"}}, (res) => process.stdout.write(String(res.statusCode)));
' "$(state_get_port READY-OK)"
    [ "$output" = "200" ]
}

@test "READY_PATH: server wait applies it too" {
    ready_pwtfile
    "$PWT_BIN" create READY-WAIT HEAD >/dev/null
    export ALLOW_HOST=nobody
    "$PWT_BIN" server READY-WAIT --bg >/dev/null 2>&1
    run "$PWT_BIN" server wait READY-WAIT --timeout 10
    [ "$status" -eq 1 ]
    [[ "$output" == *"403"* ]]
}

@test "READY_PATH: the router does not forward until the path answers" {
    ready_pwtfile
    "$PWT_BIN" create READY-RT HEAD >/dev/null
    local port
    port=$(state_get_port READY-RT)
    export ALLOW_HOST=nobody
    "$PWT_BIN" router config hold_seconds 8 >/dev/null
    "$PWT_BIN" router up >/dev/null

    run http_get_state "$((port + 200))"
    [[ "$output" == "503 failed "* ]]
    [[ "$output" == *"403"* ]]
}
