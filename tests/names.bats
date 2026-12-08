#!/usr/bin/env bats
# Names mode: every worktree answers on its own loopback host name,
# http://<worktree>.<project>.localhost:<port>, straight on its own port.
# Browsers keep cookies per host, not per port, so plain ports share one
# session across worktrees; a name per worktree keeps them apart. No proxy:
# the server binds PWT_PORT as always. Off by default (url_provider=ports).

load test_helper

# 49000-49099: own range (nothing listens here; repoint.bats owns 48xxx)

setup() {
    setup_test_env

    export TEST_WORKTREES="$TEST_TEMP_DIR/worktrees"
    mkdir -p "$TEST_WORKTREES"
    mkdir -p "$PWT_DIR/projects/test-project"
    cat >|"$PWT_DIR/projects/test-project/config" <<EOF
path=$TEST_REPO
worktrees_dir=$TEST_WORKTREES
branch_prefix=test/
base_port=49000
EOF

    cd "$TEST_REPO"
    cat >|"$TEST_REPO/Pwtfile" <<'EOF'
showvars() {
    set -u
    echo "host=[$PWT_HOST] url=[$PWT_URL] hosts=[$PWT_HOSTS] provider=[$PWT_URL_PROVIDER]"
}
server() {
    set -u
    echo "SERVER host=[$PWT_HOST] url=[$PWT_URL] args=[$PWT_ARGS] port=[$PWT_PORT]"
}
EOF
}

teardown() {
    teardown_test_env
}

state_get_port() {
    sed -n 's/^port=//p' "$PWT_DIR/state/test-project/$1.meta"
}

@test "names are off by default: no host, and info shows the localhost URL" {
    "$PWT_BIN" create NAMES-OFF HEAD >/dev/null
    local port
    port=$(state_get_port NAMES-OFF)

    run "$PWT_BIN" test-project NAMES-OFF showvars
    [ "$status" -eq 0 ]
    [[ "$output" == *"host=[] url=[] hosts=[] provider=[]"* ]]

    run "$PWT_BIN" info NAMES-OFF --json
    [ "$status" -eq 0 ]
    [[ "$output" == *"\"url\": \"http://localhost:$port\""* ]]
}

@test "url_provider names gives each worktree <worktree>.<project>.localhost on its own port" {
    "$PWT_BIN" create NAMES-A HEAD >/dev/null
    local port
    port=$(state_get_port NAMES-A)
    run "$PWT_BIN" config url_provider names
    [ "$status" -eq 0 ]

    run "$PWT_BIN" test-project NAMES-A showvars
    [ "$status" -eq 0 ]
    [[ "$output" == *"host=[names-a.test-project.localhost] url=[http://names-a.test-project.localhost:$port] hosts=[names-a.test-project.localhost]"* ]]

    run "$PWT_BIN" info NAMES-A --json
    [[ "$output" == *"\"url\": \"http://names-a.test-project.localhost:$port\""* ]]

    run "$PWT_BIN" info NAMES-A
    [[ "$output" == *"http://names-a.test-project.localhost:$port"* ]]
}

@test "the main app is <project>.localhost on the base port" {
    "$PWT_BIN" config url_provider names >/dev/null
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
PORT_BASE=49000
EOF
    run "$PWT_BIN" server @
    [ "$status" -eq 0 ]
    [[ "$output" == *"SERVER host=[test-project.localhost] url=[http://test-project.localhost:49000]"* ]]
}

@test "worktree names become host labels: lowercase, [a-z0-9-]" {
    "$PWT_BIN" config url_provider names >/dev/null
    "$PWT_BIN" create Research_Notes HEAD >/dev/null

    run "$PWT_BIN" test-project Research_Notes showvars
    [ "$status" -eq 0 ]
    [[ "$output" == *"host=[research-notes.test-project.localhost]"* ]]
}

@test "a label longer than 63 characters is cut with a stable suffix" {
    "$PWT_BIN" config url_provider names >/dev/null
    local long_a="feature-$(printf 'a%.0s' {1..70})-one"
    local long_b="feature-$(printf 'a%.0s' {1..70})-two"
    "$PWT_BIN" create "$long_a" HEAD >/dev/null
    "$PWT_BIN" create "$long_b" HEAD >/dev/null

    local host_a host_a2 host_b label
    host_a=$("$PWT_BIN" test-project "$long_a" showvars | sed -n 's/.*host=\[\([^]]*\)\].*/\1/p')
    host_a2=$("$PWT_BIN" test-project "$long_a" showvars | sed -n 's/.*host=\[\([^]]*\)\].*/\1/p')
    host_b=$("$PWT_BIN" test-project "$long_b" showvars | sed -n 's/.*host=\[\([^]]*\)\].*/\1/p')

    label="${host_a%%.*}"
    [ "${#label}" -le 63 ]
    [[ "$host_a" == *.test-project.localhost ]]
    [ "$host_a" = "$host_a2" ]
    [ "$host_a" != "$host_b" ]
}

@test "pwt server --names turns names on for one run and is not passed to server()" {
    "$PWT_BIN" create NAMES-FLAG HEAD >/dev/null
    local port
    port=$(state_get_port NAMES-FLAG)

    run "$PWT_BIN" server NAMES-FLAG --names --worker
    [ "$status" -eq 0 ]
    [[ "$output" == *"SERVER host=[names-flag.test-project.localhost] url=[http://names-flag.test-project.localhost:$port] args=[--worker]"* ]]
    # pwt says where to open it
    [[ "$output" == *"Open http://names-flag.test-project.localhost:$port"* ]]

    # One run only: the project stays on ports
    run "$PWT_BIN" test-project NAMES-FLAG showvars
    [[ "$output" == *"host=[] url=[]"* ]]
}

@test "hosts() aliases get their own names in names mode" {
    "$PWT_BIN" config url_provider names >/dev/null
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
hosts() { echo api; }
aliasvar() { echo "api=[$PWT_HOST_API]"; }
EOF
    "$PWT_BIN" create NAMES-ALIAS HEAD >/dev/null

    run "$PWT_BIN" test-project NAMES-ALIAS aliasvar
    [ "$status" -eq 0 ]
    [[ "$output" == *"api=[api.names-alias.test-project.localhost]"* ]]
}

@test "router host routing keeps its own URL (through the router port)" {
    "$PWT_BIN" config url_provider names >/dev/null
    printf 'router.port=49090\nrouter.host_routing=true\n' >|"$PWT_DIR/config"
    "$PWT_BIN" create NAMES-ROUTED HEAD >/dev/null

    run "$PWT_BIN" test-project NAMES-ROUTED showvars
    [ "$status" -eq 0 ]
    [[ "$output" == *"url=[http://names-routed.test-project.localhost:49090]"* ]]
}

@test "servers --json carries each worktree's url" {
    "$PWT_BIN" config url_provider names >/dev/null
    "$PWT_BIN" create NAMES-SRV HEAD >/dev/null
    local port
    port=$(state_get_port NAMES-SRV)

    run "$PWT_BIN" servers --all --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"url":"http://names-srv.test-project.localhost:'"$port"'"'* ]]
}

@test "url_provider accepts ports and names only" {
    run "$PWT_BIN" config url_provider portless
    [ "$status" -eq 2 ]
    [[ "$output" == *"ports"*"names"* ]]

    run "$PWT_BIN" config url_provider ports
    [ "$status" -eq 0 ]
    run "$PWT_BIN" config url_provider
    [ "$output" = "ports" ]
}

@test "an unknown provider in the config falls back to ports and says why" {
    echo "url_provider=bogus" >>"$PWT_DIR/projects/test-project/config"
    "$PWT_BIN" create NAMES-BAD HEAD >/dev/null

    run "$PWT_BIN" test-project NAMES-BAD showvars
    [ "$status" -eq 0 ]
    [[ "$output" == *"host=[] url=[]"* ]]
    [[ "$output" == *"url_provider 'bogus'"* ]]
}
