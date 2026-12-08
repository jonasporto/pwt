#!/usr/bin/env bats
# Worktree aliases: more names for one worktree, beside <worktree>.<project>:
# its branch, its ticket key, its pull request (pr-<N>), or any name the
# Pwtfile's aliases() prints. The rules are the project's, in its Pwtfile
# (ALIASES=, TICKET_PATTERN=, pr_lookup(), aliases()); pwt knows no tracker
# and no forge. A name two worktrees claim routes to neither: it answers
# with the choices.

load test_helper

setup() {
    setup_test_env

    export TEST_WORKTREES="$TEST_TEMP_DIR/worktrees"
    # 49600-49999: own range. Worktree ports base+1.., public at +200,
    # the router at +300.
    export TEST_BASE_PORT=$((49600 + (RANDOM % 3) * 100))
    export TEST_ROUTER_PORT=$((TEST_BASE_PORT + 300))
    mkdir -p "$TEST_WORKTREES" "$PWT_DIR/projects/test-project"
    cat >|"$PWT_DIR/projects/test-project/config" <<EOF
path=$TEST_REPO
worktrees_dir=$TEST_WORKTREES
branch_prefix=
base_port=$TEST_BASE_PORT
EOF
    printf 'router.port=%s\nrouter.port_offset=200\nrouter.listen=127.0.0.1\nrouter.host_routing=true\n' \
        "$TEST_ROUTER_PORT" >|"$PWT_DIR/config"
    export PWT_ROUTER_REFRESH_MS=500
    cd "$TEST_REPO"
    : >|"$TEST_REPO/Pwtfile"
}

teardown() {
    "$PWT_BIN" router down >/dev/null 2>&1 || true
    "$PWT_BIN" jobs stop --all >/dev/null 2>&1 || true
    kill_test_jobs
    teardown_test_env
}

# host<TAB>worktree<TAB>alias of every alias route
alias_routes() {
    "$PWT_BIN" router routes --porcelain | awk -F'\t' -v OFS='\t' '$5 ~ /^=/ { print $1, $3, $5 }'
}

@test "no ALIASES line: no alias routes (off by default)" {
    "$PWT_BIN" create feat-login HEAD --branch feature/login >/dev/null

    run alias_routes
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "ALIASES=branch: the branch name is a host of its worktree" {
    echo "ALIASES=branch" >>"$TEST_REPO/Pwtfile"
    "$PWT_BIN" create login-wt HEAD --branch feature/Login_Form >/dev/null

    run alias_routes
    [[ "$output" == *"feature-login-form.test-project.localhost"$'\t'"login-wt"$'\t'"=feature-login-form"* ]]
}

@test "ALIASES=ticket: the key TICKET_PATTERN finds in the branch" {
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
ALIASES=ticket
TICKET_PATTERN='[A-Z][A-Z0-9]+-[0-9]+'
EOF
    # A branch without a ticket, listed first, must not hide the next one
    "$PWT_BIN" create aa-plain HEAD --branch chore/no-ticket-here >/dev/null
    "$PWT_BIN" create zz-ticket HEAD --branch fix/ABC-123-empty-cart >/dev/null

    run alias_routes
    [[ "$output" == *"abc-123.test-project.localhost"$'\t'"zz-ticket"* ]]
    [[ "$output" != *"aa-plain"* ]]
}

@test "ALIASES=pr: pr_lookup() finds the PR, refresh caches it, and it survives a rebase" {
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
ALIASES=pr
# The forge adapter: the PR numbers open for $PWT_BRANCH, one per line
pr_lookup() { [ "$PWT_BRANCH" = feature/cart ] && echo 1591; return 0; }
EOF
    "$PWT_BIN" create cart-wt HEAD --branch feature/cart >/dev/null

    # Nothing is asked of the forge while routes are listed
    run alias_routes
    [[ "$output" != *"pr-1591"* ]]

    run "$PWT_BIN" router aliases --refresh
    [ "$status" -eq 0 ]
    [[ "$output" == *"pr-1591.test-project.localhost"*"cart-wt"* ]]

    run alias_routes
    [[ "$output" == *"pr-1591.test-project.localhost"$'\t'"cart-wt"$'\t'"=pr-1591"* ]]

    # Rebase the branch onto a new commit: same branch, same PR, same name
    git -C "$TEST_REPO" commit -q --allow-empty -m "main moves"
    git -C "$TEST_WORKTREES/cart-wt" commit -q --allow-empty -m "work"
    git -C "$TEST_WORKTREES/cart-wt" rebase -q main 2>/dev/null || git -C "$TEST_WORKTREES/cart-wt" rebase -q master
    run "$PWT_BIN" router aliases --refresh
    run alias_routes
    [[ "$output" == *"pr-1591.test-project.localhost"$'\t'"cart-wt"* ]]
}

@test "a pr_lookup that fails keeps the last known PR and says why" {
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
ALIASES=pr
pr_lookup() { [ -f "$MAIN_APP/.forge-down" ] && { echo "forge unreachable" >&2; return 1; }; echo 77; }
EOF
    "$PWT_BIN" create down-wt HEAD --branch feature/down >/dev/null
    "$PWT_BIN" router aliases --refresh >/dev/null
    touch "$TEST_REPO/.forge-down"

    run "$PWT_BIN" router aliases --refresh
    [[ "$output" == *"down-wt"*"forge unreachable"* ]]
    run alias_routes
    [[ "$output" == *"pr-77.test-project.localhost"$'\t'"down-wt"* ]]
}

@test "aliases() prints any other names for a worktree" {
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
aliases() { [ "$PWT_WORKTREE" = demo-wt ] && echo "Demo Day"; return 0; }
EOF
    "$PWT_BIN" create demo-wt HEAD --branch feature/demo >/dev/null

    run alias_routes
    [[ "$output" == *"demo-day.test-project.localhost"$'\t'"demo-wt"* ]]
}

@test "names mode puts the aliases in PWT_HOSTS (the app must allow them)" {
    printf 'router.host_routing=false\n' >|"$PWT_DIR/config"
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
ALIASES=branch
showhosts() { echo "hosts=[$PWT_HOSTS]"; }
EOF
    "$PWT_BIN" config url_provider names >/dev/null
    "$PWT_BIN" create hosts-wt HEAD --branch feature/hosts >/dev/null

    run "$PWT_BIN" test-project hosts-wt showhosts
    [[ "$output" == *"hosts=[hosts-wt.test-project.localhost feature-hosts.test-project.localhost]"* ]]
}

@test "a name two worktrees claim answers with the choices" {
    command -v node >/dev/null 2>&1 || skip "node is required for router tests"
    cat >>"$TEST_REPO/Pwtfile" <<'EOF'
ALIASES=ticket
TICKET_PATTERN='[A-Z][A-Z0-9]+-[0-9]+'
EOF
    "$PWT_BIN" create one-wt HEAD --branch fix/XYZ-9-first >/dev/null
    "$PWT_BIN" create two-wt HEAD --branch fix/XYZ-9-second >/dev/null

    run alias_routes
    [[ "$output" == *"xyz-9.test-project.localhost"$'\t'"one-wt"* ]]
    [[ "$output" == *"xyz-9.test-project.localhost"$'\t'"two-wt"* ]]

    run "$PWT_BIN" router up
    [ "$status" -eq 0 ]
    run node -e '
const http = require("http");
http.get({host: "127.0.0.1", port: Number(process.argv[1]), path: "/x", headers: {host: "xyz-9.test-project.localhost", accept: process.argv[2]}}, (res) => {
  let b = ""; res.on("data", (c) => b += c);
  res.on("end", () => process.stdout.write(res.statusCode + " " + (res.headers["x-pwt-state"] || "-") + " " + b));
}).on("error", (e) => { console.error(e.message); process.exit(1); });
' "$TEST_ROUTER_PORT" "*/*"
    [[ "$output" == "300 ambiguous "* ]]
    [[ "$output" == *"one-wt.test-project.localhost"* ]]
    [[ "$output" == *"two-wt.test-project.localhost"* ]]
}
