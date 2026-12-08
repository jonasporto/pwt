#!/usr/bin/env bats
# Registered names: another tool (a code-review app, an agent runner) puts
# something it runs behind the router by name, without a git worktree:
#   pwt router register chg-42.myapp --port auto --start '<cmd>' --cwd <dir>
# The name is a host (chg-42.myapp.localhost); the first request starts the
# command with $PORT, idle stop and the server cap apply as to any worktree,
# and `pwt router open` prints or opens its URL.

load test_helper

setup() {
    setup_test_env
    command -v node >/dev/null 2>&1 || skip "node is required for router tests"

    # 50400-50799: own range. The router at +300; registered ports at +100..
    export TEST_BASE_PORT=$((50400 + (RANDOM % 3) * 100))
    export TEST_ROUTER_PORT=$((TEST_BASE_PORT + 300))
    printf 'router.port=%s\nrouter.port_offset=200\nrouter.listen=127.0.0.1\nrouter.host_routing=true\nrouter.registry_ports=%s-%s\n' \
        "$TEST_ROUTER_PORT" "$((TEST_BASE_PORT + 100))" "$((TEST_BASE_PORT + 150))" >|"$PWT_DIR/config"
    export PWT_ROUTER_REFRESH_MS=500
    export PWT_ROUTER_IDLE_TICK_MS=300
    export TEST_APP="$TEST_TEMP_DIR/change-42"
    mkdir -p "$TEST_APP"
    echo "change 42" >"$TEST_APP/marker"
    export START_CMD='exec node -e "require(\"http\").createServer((q, r) => r.end(require(\"fs\").readFileSync(\"marker\", \"utf8\"))).listen(Number(process.env.PORT), \"127.0.0.1\")"'
}

teardown() {
    "$PWT_BIN" router down >/dev/null 2>&1 || true
    "$PWT_BIN" jobs stop --all >/dev/null 2>&1 || true
    kill_test_jobs
    teardown_test_env
}

listening() {
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# "<status> <x-pwt-state> <body>" for GET / with this Host, through the router
get_host() {
    node -e '
const http = require("http");
http.get({ host: "127.0.0.1", port: Number(process.argv[1]), path: "/", headers: { host: process.argv[2], accept: "*/*" } }, (res) => {
  let b = ""; res.on("data", (c) => b += c);
  res.on("end", () => process.stdout.write(res.statusCode + " " + (res.headers["x-pwt-state"] || "-") + " " + b));
}).on("error", (e) => { console.error(e.message); process.exit(1); });
' "$TEST_ROUTER_PORT" "$1"
}

@test "register --port auto picks a free port and prints the URL" {
    run "$PWT_BIN" router register chg-42.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"name":"chg-42.myapp"'* ]]
    [[ "$output" == *'"host":"chg-42.myapp.localhost"'* ]]
    [[ "$output" == *'"port":'"$((TEST_BASE_PORT + 100))"* ]]
    [[ "$output" == *'"url":"http://chg-42.myapp.localhost:'"$TEST_ROUTER_PORT"'"'* ]]

    run "$PWT_BIN" router routes --porcelain
    [[ "$output" == *"chg-42.myapp.localhost"$'\t@registry\tchg-42.myapp\t'"$((TEST_BASE_PORT + 100))"* ]]
}

@test "the first request starts the command with PORT in its directory" {
    "$PWT_BIN" router register chg-42.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" >/dev/null
    run "$PWT_BIN" router up
    [ "$status" -eq 0 ]
    "$PWT_BIN" router config hold_seconds 15 >/dev/null

    run get_host chg-42.myapp.localhost
    [[ "$output" == "200 - change 42"* ]]
    listening "$((TEST_BASE_PORT + 100))"
}

@test "router wake --wait and router sleep drive a registered name" {
    "$PWT_BIN" router register chg-7.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" >/dev/null
    local port=$((TEST_BASE_PORT + 100))

    run "$PWT_BIN" router wake chg-7.myapp --wait
    [ "$status" -eq 0 ]
    listening "$port"

    run "$PWT_BIN" router sleep chg-7.myapp
    [ "$status" -eq 0 ]
    ! listening "$port"
}

@test "open --print gives the URL of a registered name, exit 3 for an unknown one" {
    "$PWT_BIN" router register chg-9.myapp --port 50999 >/dev/null
    run "$PWT_BIN" router open chg-9.myapp --print
    [ "$status" -eq 0 ]
    [ "$output" = "http://chg-9.myapp.localhost:$TEST_ROUTER_PORT" ]

    run "$PWT_BIN" router open nothing.here --print
    [ "$status" -eq 3 ]
}

@test "a name registered without --start says how to run it" {
    "$PWT_BIN" router register manual.myapp --port 50998 >/dev/null
    run "$PWT_BIN" router wake manual.myapp
    [ "$status" -ne 0 ]
    [[ "$output" == *"no --start"* ]]
    [[ "$output" == *"50998"* ]]
}

@test "unregister stops it and removes the route" {
    "$PWT_BIN" router register chg-5.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" >/dev/null
    "$PWT_BIN" router wake chg-5.myapp --wait >/dev/null
    local port=$((TEST_BASE_PORT + 100))
    listening "$port"

    run "$PWT_BIN" router unregister chg-5.myapp
    [ "$status" -eq 0 ]
    ! listening "$port"
    run "$PWT_BIN" router routes --porcelain
    [[ "$output" != *"chg-5.myapp"* ]]
}

@test "register refuses a name that is not host labels, and a port twice" {
    run "$PWT_BIN" router register "bad name" --port auto
    [ "$status" -eq 2 ]
    run "$PWT_BIN" router register ok.myapp --port 50997
    [ "$status" -eq 0 ]
    run "$PWT_BIN" router register other.myapp --port 50997
    [ "$status" -eq 4 ]
    [[ "$output" == *"ok.myapp"* ]]
}

@test "register --idle-from start: a name started but never requested sleeps after the idle window" {
    "$PWT_BIN" router register chg-11.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" --idle-from start >/dev/null
    local port=$((TEST_BASE_PORT + 100))
    "$PWT_BIN" router up >/dev/null

    "$PWT_BIN" router wake chg-11.myapp --wait >/dev/null
    listening "$port"
    # Shortened once it runs (a slow cold start outlasts 1.2 s); its idle
    # clock still began at the start
    "$PWT_BIN" router config idle_minutes 0.02 >/dev/null # ~1.2 s
    wait_for "! listening $port" 15
}

@test "without --idle-from, a name started directly is left running (never routed)" {
    "$PWT_BIN" router register chg-12.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" >/dev/null
    local port=$((TEST_BASE_PORT + 100))
    "$PWT_BIN" router config idle_minutes 0.02 >/dev/null
    "$PWT_BIN" router up >/dev/null

    "$PWT_BIN" router wake chg-12.myapp --wait >/dev/null
    sleep 3
    listening "$port"
}

@test "register --idle-from takes request or start" {
    run "$PWT_BIN" router register chg-13.myapp --port auto --idle-from later
    [ "$status" -eq 2 ]
    run "$PWT_BIN" router register chg-13.myapp --port auto --idle-from request --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"idle_from":"request"'* ]]
}

@test "router touch counts as a request: the idle clock starts, and an unknown name exits 3" {
    "$PWT_BIN" router register chg-14.myapp --port auto --start "$START_CMD" --cwd "$TEST_APP" >/dev/null
    local port=$((TEST_BASE_PORT + 100))
    "$PWT_BIN" router config idle_minutes 0.02 >/dev/null
    "$PWT_BIN" router up >/dev/null
    "$PWT_BIN" router wake chg-14.myapp --wait >/dev/null

    run "$PWT_BIN" router touch chg-14.myapp
    [ "$status" -eq 0 ]
    wait_for "! listening $port" 15

    run "$PWT_BIN" router touch nothing.here
    [ "$status" -eq 3 ]
}

@test "router touch on a worktree shows as its last request" {
    mkdir -p "$PWT_DIR/projects/test-project"
    printf 'path=%s\nworktrees_dir=%s\nbase_port=%s\n' "$TEST_REPO" "$TEST_TEMP_DIR/wts" "$((TEST_BASE_PORT + 160))" \
        >|"$PWT_DIR/projects/test-project/config"
    cd "$TEST_REPO"
    "$PWT_BIN" create TOUCH-WT HEAD >/dev/null

    run "$PWT_BIN" router touch TOUCH-WT
    [ "$status" -eq 0 ]
    run "$PWT_BIN" servers --all --json
    [[ "$output" == *'"name":"TOUCH-WT"'*'"last_request_epoch":'[0-9]* ]]
}

@test "register --socket: the router reaches a server on a unix socket by name" {
    local sock="$TEST_TEMP_DIR/run/chg-20.sock"
    mkdir -p "$TEST_TEMP_DIR/run"
    local cmd='exec node -e "require(\"http\").createServer((q, r) => r.end(\"via socket \" + q.headers.host)).listen(process.env.SOCKET)"'
    run "$PWT_BIN" router register chg-20.myapp --socket "$sock" --start "$cmd" --cwd "$TEST_APP" --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"port":null'*'"socket":"'"$sock"'"'* ]]
    run "$PWT_BIN" router routes --porcelain
    [[ "$output" == *$'chg-20.myapp.localhost\t@registry\tchg-20.myapp\tunix:'"$sock"* ]]

    "$PWT_BIN" router up >/dev/null
    "$PWT_BIN" router config hold_seconds 15 >/dev/null
    run get_host chg-20.myapp.localhost
    [[ "$output" == "200 - via socket chg-20.myapp.localhost"* ]]
    [ -S "$sock" ]

    run "$PWT_BIN" router sleep chg-20.myapp
    [ "$status" -eq 0 ]
    # A stale socket file left behind does not stop the next start
    run "$PWT_BIN" router wake chg-20.myapp --wait
    [ "$status" -eq 0 ]
    run get_host chg-20.myapp.localhost
    [[ "$output" == "200 - via socket"* ]]
}

@test "register takes --port or --socket, not both, and a relative socket is refused" {
    run "$PWT_BIN" router register chg-21.myapp --port auto --socket "$TEST_TEMP_DIR/x.sock"
    [ "$status" -eq 2 ]
    run "$PWT_BIN" router register chg-21.myapp --socket rel.sock
    [ "$status" -eq 2 ]
}
