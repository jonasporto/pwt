#!/usr/bin/env bats
# Defaults: an install that never touched a setting behaves as before.
# Every opt-in feature (names mode, adaptive idle, discovery, the router
# itself) must stay off until the person turns it on. A new router key
# extends the list below with its default; changing a default is a
# deliberate, visible edit to this file.

load test_helper

setup() {
    setup_test_env
    export TEST_WORKTREES="$TEST_TEMP_DIR/worktrees"
    mkdir -p "$TEST_WORKTREES" "$PWT_DIR/projects/test-project"
    cat >|"$PWT_DIR/projects/test-project/config" <<EOF
path=$TEST_REPO
worktrees_dir=$TEST_WORKTREES
branch_prefix=
base_port=49500
EOF
    cd "$TEST_REPO"
}

teardown() {
    teardown_test_env
}

@test "router settings: every default is today's behaviour" {
    run "$PWT_BIN" router config
    [ "$status" -eq 0 ]
    local expected
    expected=$(
        cat <<'EOF'
port_offset=10000
port=7600
listen=127.0.0.1,::1
host_routing=false
domain=localhost
template={worktree}.{project}
alias_template={alias}.{worktree}.{project}
main_template={project}
main_alias_template={alias}.{project}
worktree_alias_template={alias}.{project}
registry_ports=6400-6999
scheme=http
public_port=
hold_seconds=30
boot_timeout=120
idle_minutes=30
idle_boot_factor=0
idle_floor_minutes=2
max_servers=0
sleep_veto=
expose_logs=true
wake_on=any
remote=false
trusted_proxies=
EOF
    )
    [ "$output" = "$expected" ]
}

@test "the router is optional: not running until asked" {
    run "$PWT_BIN" router status --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"running":false'* ]]
    [[ "$output" == *'"host_routing":false'* ]]
}

@test "url_provider defaults to ports" {
    run "$PWT_BIN" config
    [ "$status" -eq 0 ]
    [[ "$output" == *"url_provider:  ports"* ]]
}

@test "discovery never creates a worktree unless the Pwtfile says so" {
    printf 'router.host_routing=true\n' >|"$PWT_DIR/config"
    printf 'TICKET_PATTERN=%s\n' "'[A-Z]+-[0-9]+'" >|"$TEST_REPO/Pwtfile"
    run "$PWT_BIN" router resolve abc-1.test-project.localhost --json
    [[ "$output" == *'"create":"off"'* ]]
}
