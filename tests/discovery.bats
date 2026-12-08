#!/usr/bin/env bats
# Discovery: a name no worktree answers to yet is resolved through the
# project's own rules (ticket key -> branches, pr-<N> -> branch, a branch
# name) to the branches that could serve it. One that has a worktree is
# served; one that has none is created only when the Pwtfile allows it
# (DISCOVERY_CREATE=off|confirm|auto, off by default), and `auto` only on a
# navigation the person made, never on a request another site's page makes.

load test_helper

setup() {
    setup_test_env

    export TEST_WORKTREES="$TEST_TEMP_DIR/worktrees"
    # 50000-50399: own range. Worktree ports base+1.., public at +200,
    # the router at +300.
    export TEST_BASE_PORT=$((50000 + (RANDOM % 3) * 100))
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

    # A remote with three branches, two of them for one ticket
    export TEST_REMOTE="$TEST_TEMP_DIR/remote.git"
    git clone -q --bare "$TEST_REPO" "$TEST_REMOTE"
    git -C "$TEST_REPO" remote add origin "$TEST_REMOTE"
    local b
    for b in fix/ABC-7-cart feature/XYZ-9-first feature/XYZ-9-second; do
        git -C "$TEST_REPO" branch -q "$b"
        git -C "$TEST_REPO" push -q origin "$b"
    done
    git -C "$TEST_REPO" fetch -q origin

    cd "$TEST_REPO"
    cat >|"$TEST_REPO/Pwtfile" <<'EOF'
TICKET_PATTERN='[A-Z][A-Z0-9]+-[0-9]+'
# The forge adapter for pr-<N>: the branch of PR $PWT_PR
pr_branch() { [ "$PWT_PR" = 42 ] && echo fix/ABC-7-cart; return 0; }
EOF
}

teardown() {
    "$PWT_BIN" router down >/dev/null 2>&1 || true
    "$PWT_BIN" jobs stop --all >/dev/null 2>&1 || true
    kill_test_jobs
    teardown_test_env
}

@test "resolve: a ticket key finds its branches on the remote" {
    run "$PWT_BIN" router resolve abc-7.test-project.localhost --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"project":"test-project"'* ]]
    [[ "$output" == *'"kind":"ticket"'* ]]
    [[ "$output" == *'"branch":"fix/ABC-7-cart","worktree":null'* ]]
}

@test "resolve: a ticket with two branches lists both" {
    run "$PWT_BIN" router resolve xyz-9.test-project.localhost --json
    [[ "$output" == *'"branch":"feature/XYZ-9-first"'* ]]
    [[ "$output" == *'"branch":"feature/XYZ-9-second"'* ]]
}

@test "resolve: pr-<N> asks pr_branch(); a branch that has a worktree names it" {
    "$PWT_BIN" track origin/fix/ABC-7-cart --name cart-wt >/dev/null

    run "$PWT_BIN" router resolve pr-42.test-project.localhost --json
    [[ "$output" == *'"kind":"pr"'* ]]
    [[ "$output" == *'"branch":"fix/ABC-7-cart","worktree":"cart-wt"'* ]]
}

@test "resolve: nothing found says what was tried" {
    run "$PWT_BIN" router resolve nope-1.test-project.localhost
    [ "$status" -eq 3 ]
    [[ "$output" == *"no branch"* ]]
    [[ "$output" == *"TICKET_PATTERN"* ]]
}

@test "resolve: a host of another domain or an unknown project is not ours" {
    run "$PWT_BIN" router resolve abc-7.other-project.localhost
    [ "$status" -eq 3 ]
}

@test "discover --create makes the worktree from the remote branch" {
    run "$PWT_BIN" router discover abc-7.test-project.localhost --create fix/ABC-7-cart
    [ "$status" -eq 0 ]
    [ -d "$TEST_WORKTREES/ABC-7-cart" ]
    [ "$(git -C "$TEST_WORKTREES/ABC-7-cart" branch --show-current)" = "fix/ABC-7-cart" ]
}

@test "discover --create refuses a branch the resolution did not offer" {
    run "$PWT_BIN" router discover abc-7.test-project.localhost --create feature/XYZ-9-first
    [ "$status" -eq 2 ]
    [ ! -d "$TEST_WORKTREES/XYZ-9-first" ]
}

# Router: "<status> <x-pwt-state> <body>" for a request with these headers
router_get() {
    node -e '
const http = require("http");
const [port, host, accept, site] = process.argv.slice(1);
const headers = { host, accept };
if (site) { headers["sec-fetch-site"] = site; headers["sec-fetch-mode"] = "navigate"; }
http.get({ host: "127.0.0.1", port: Number(port), path: "/", headers }, (res) => {
  let b = ""; res.on("data", (c) => b += c);
  res.on("end", () => process.stdout.write(res.statusCode + " " + (res.headers["x-pwt-state"] || "-") + " " + b));
}).on("error", (e) => { console.error(e.message); process.exit(1); });
' "$TEST_ROUTER_PORT" "$@"
}

@test "router, DISCOVERY_CREATE off (default): the page lists the branches and how to turn it on" {
    command -v node >/dev/null 2>&1 || skip "node is required for router tests"
    run "$PWT_BIN" router up
    [ "$status" -eq 0 ]

    run router_get abc-7.test-project.localhost "text/html" none
    [[ "$output" == "404 undiscovered "* ]]
    [[ "$output" == *"fix/ABC-7-cart"* ]]
    [[ "$output" == *"DISCOVERY_CREATE"* ]]
    [ ! -d "$TEST_WORKTREES/ABC-7-cart" ]
}

@test "router, two branches for one ticket: 300 with both, nothing created" {
    command -v node >/dev/null 2>&1 || skip "node is required for router tests"
    echo "DISCOVERY_CREATE=auto" >>"$TEST_REPO/Pwtfile"
    run "$PWT_BIN" router up

    run router_get xyz-9.test-project.localhost "*/*"
    [[ "$output" == "300 ambiguous "* ]]
    [[ "$output" == *"feature/XYZ-9-first"* ]]
    [[ "$output" == *"feature/XYZ-9-second"* ]]
    [ ! -d "$TEST_WORKTREES/XYZ-9-first" ]
}

@test "router, auto: a navigation the person made creates it; another site's request does not" {
    command -v node >/dev/null 2>&1 || skip "node is required for router tests"
    echo "DISCOVERY_CREATE=auto" >>"$TEST_REPO/Pwtfile"
    run "$PWT_BIN" router up

    # An <img> or fetch from another site: refused, nothing created
    run router_get abc-7.test-project.localhost "text/html" cross-site
    [[ "$output" == "403 undiscovered "* ]]
    [ ! -d "$TEST_WORKTREES/ABC-7-cart" ]

    # Typed in the address bar (Sec-Fetch-Site: none): created
    run router_get abc-7.test-project.localhost "text/html" none
    [[ "$output" == "503 creating "* ]]
    wait_for "[ -d '$TEST_WORKTREES/ABC-7-cart' ]" 30
}

@test "router, confirm: the page's own button creates it; a forged post does not" {
    command -v node >/dev/null 2>&1 || skip "node is required for router tests"
    echo "DISCOVERY_CREATE=confirm" >>"$TEST_REPO/Pwtfile"
    run "$PWT_BIN" router up

    run router_get abc-7.test-project.localhost "text/html" none
    [[ "$output" == "404 undiscovered "* ]]
    [[ "$output" == *'<form method="post" action="/__pwt/discover">'* ]]
    [ ! -d "$TEST_WORKTREES/ABC-7-cart" ]

    # POST the form: "<origin> <with token?>" -> status
    post_form() {
        node -e '
const http = require("http");
const [port, origin, withToken] = process.argv.slice(1);
const host = "abc-7.test-project.localhost";
http.get({ host: "127.0.0.1", port: Number(port), path: "/", headers: { host, accept: "text/html" } }, (res) => {
  let page = ""; res.on("data", (c) => page += c);
  res.on("end", () => {
    const token = withToken === "yes" ? (page.match(/name="token" value="([0-9a-f]+)"/) || [])[1] : "forged";
    const body = new URLSearchParams({ token, branch: "fix/ABC-7-cart" }).toString();
    const req = http.request({ host: "127.0.0.1", port: Number(port), path: "/__pwt/discover", method: "POST",
      headers: { host, origin, "content-type": "application/x-www-form-urlencoded", "content-length": Buffer.byteLength(body) } },
      (r) => { r.resume(); r.on("end", () => process.stdout.write(String(r.statusCode))); });
    req.end(body);
  });
});
' "$TEST_ROUTER_PORT" "$@"
    }
    run post_form "http://evil.example.test" yes
    [ "$output" = "403" ]
    run post_form "http://abc-7.test-project.localhost:$TEST_ROUTER_PORT" no
    [ "$output" = "403" ]
    [ ! -d "$TEST_WORKTREES/ABC-7-cart" ]

    run post_form "http://abc-7.test-project.localhost:$TEST_ROUTER_PORT" yes
    [ "$output" = "303" ]
    wait_for "[ -d '$TEST_WORKTREES/ABC-7-cart' ]" 30
}

@test "remote mode: DISCOVERY_CREATE=auto acts as confirm" {
    echo "DISCOVERY_CREATE=auto" >>"$TEST_REPO/Pwtfile"
    run "$PWT_BIN" router resolve abc-7.test-project.localhost --json
    [[ "$output" == *'"create":"auto"'* ]]
    "$PWT_BIN" router config remote true >/dev/null
    run "$PWT_BIN" router resolve abc-7.test-project.localhost --json
    [[ "$output" == *'"create":"confirm"'* ]]
}
