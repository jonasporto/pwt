#!/usr/bin/env bats
# pwt remove keeps work: before anything runs it refuses what the trash
# would not keep (commits or a clone's stash held nowhere else, a paused
# operation, a lock), and it backs up what is unsaved, read back, before any
# hook or teardown. Each case here once lost work, or ran a teardown first.

load test_helper

setup() {
    setup_test_env

    export TEST_WORKTREES="$TEST_TEMP_DIR/worktrees"
    mkdir -p "$TEST_WORKTREES"
    # Random base_port: remove looks at machine-global TCP ports
    export TEST_BASE_PORT=$((45000 + RANDOM % 900))
    mkdir -p "$PWT_DIR/projects/test-project"
    cat >"$PWT_DIR/projects/test-project/config" <<EOF
path=$TEST_REPO
worktrees_dir=$TEST_WORKTREES
branch_prefix=
base_port=$TEST_BASE_PORT
EOF

    cd "$TEST_REPO"
    echo ".env" >.gitignore
    echo "content" >file.txt
    git add .gitignore file.txt
    git commit -q -m "Add file"
    export BASE_BRANCH
    BASE_BRANCH=$(git branch --show-current)
    git config --global user.email "test@test.com"
    git config --global user.name "Test User"
}

teardown() {
    chmod -R u+w "$TEST_TEMP_DIR" 2>/dev/null || true
    teardown_test_env
}

wt() { echo "$TEST_WORKTREES/$1"; }

commit_in() {
    local dir="$1" file="$2"
    echo "$file" >"$dir/$file"
    git -C "$dir" add "$file"
    git -C "$dir" commit -q -m "Commit $file"
}

# A Pwtfile whose teardown writes down whether the backup existed yet.
teardown_marks_order() {
    cat >"$TEST_REPO/Pwtfile" <<PWTEOF
teardown() {
    if ls "$PWT_DIR/trash/"*.trash >/dev/null 2>&1; then
        echo AFTER >"$TEST_TEMP_DIR/teardown-ran"
    else
        echo BEFORE >"$TEST_TEMP_DIR/teardown-ran"
    fi
}
PWTEOF
}

# ============================================
# Commits and stash entries held nowhere else
# ============================================

@test "a clone with a commit made in it is kept, and the commit named" {
    "$PWT_BIN" create cl "$BASE_BRANCH" --clone --no-use >/dev/null 2>&1
    commit_in "$(wt cl)" only-here.txt

    run "$PWT_BIN" remove cl </dev/null
    [ "$status" -ne 0 ]
    [ -d "$(wt cl)" ]
    [[ "$output" == *"exist nowhere else"* ]]
    [[ "$output" == *"Commit only-here.txt"* ]]
    [[ "$output" == *"push origin"* ]]
}

@test "a clone with a stash entry of its own is kept" {
    "$PWT_BIN" create cls "$BASE_BRANCH" --clone --no-use >/dev/null 2>&1
    echo "stashed" >>"$(wt cls)/file.txt"
    git -C "$(wt cls)" stash -q

    run "$PWT_BIN" remove cls -y
    [ "$status" -ne 0 ]
    [ -d "$(wt cls)" ]
    [[ "$output" == *"stash entries of its own"* ]]
}

@test "a clone whose commits were pushed to the main repository is removed" {
    "$PWT_BIN" create clp "$BASE_BRANCH" --clone --no-use >/dev/null 2>&1
    git -C "$(wt clp)" switch -q -c feature
    commit_in "$(wt clp)" pushed.txt
    git -C "$(wt clp)" push -q origin feature

    run "$PWT_BIN" remove clp </dev/null
    [ "$status" -eq 0 ]
    [ ! -d "$(wt clp)" ]
    git -C "$TEST_REPO" rev-parse -q --verify feature >/dev/null
}

@test "a detached worktree with a commit on no branch is kept, and the commit named" {
    "$PWT_BIN" create det "$BASE_BRANCH" --detach --no-use >/dev/null 2>&1
    commit_in "$(wt det)" on-no-branch.txt
    local sha
    sha=$(git -C "$(wt det)" rev-parse --short HEAD)

    run "$PWT_BIN" remove det </dev/null
    [ "$status" -ne 0 ]
    [ -d "$(wt det)" ]
    [[ "$output" == *"$sha"* ]]
    [[ "$output" == *"branch <new-branch>"* ]]
}

@test "--discard removes them, and names what is lost" {
    "$PWT_BIN" create gone "$BASE_BRANCH" --detach --no-use >/dev/null 2>&1
    commit_in "$(wt gone)" given-up.txt

    run "$PWT_BIN" remove gone --discard </dev/null
    [ "$status" -eq 0 ]
    [ ! -d "$(wt gone)" ]
    [[ "$output" == *"Commit given-up.txt"* ]]
}

# ============================================
# Paused operations and locks: refused before anything runs
# ============================================

@test "an open merge with my half-solved text is refused, even with -y" {
    "$PWT_BIN" create cf "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "a" >"$(wt cf)/file.txt"
    git -C "$(wt cf)" commit -q -am "a"
    echo "b" >"$TEST_REPO/file.txt"
    git -C "$TEST_REPO" commit -q -am "b"
    git -C "$(wt cf)" merge "$BASE_BRANCH" >/dev/null 2>&1 || true
    echo "my half-solved text" >"$(wt cf)/file.txt"
    teardown_marks_order

    run "$PWT_BIN" remove cf -y
    [ "$status" -ne 0 ]
    [ -d "$(wt cf)" ]
    grep -q "half-solved" "$(wt cf)/file.txt"
    [[ "$output" == *"merge is in progress"* ]]
    [ ! -f "$TEST_TEMP_DIR/teardown-ran" ]
}

@test "a paused rebase is refused, even with -y" {
    "$PWT_BIN" create rb "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "a" >"$(wt rb)/file.txt"
    git -C "$(wt rb)" commit -q -am "a"
    echo "b" >"$TEST_REPO/file.txt"
    git -C "$TEST_REPO" commit -q -am "b"
    git -C "$(wt rb)" rebase "$BASE_BRANCH" >/dev/null 2>&1 || true
    echo "resolved half" >"$(wt rb)/file.txt"
    git -C "$(wt rb)" add file.txt

    run "$PWT_BIN" remove rb -y
    [ "$status" -ne 0 ]
    [ -d "$(wt rb)" ]
    [[ "$output" == *"rebase is in progress"* ]]
    [[ "$output" == *"rebase --continue"* ]]
}

@test "a worktree locked by git is refused before teardown runs" {
    "$PWT_BIN" create lk "$BASE_BRANCH" --no-use >/dev/null 2>&1
    git -C "$TEST_REPO" worktree lock --reason "in use" "$(wt lk)"
    teardown_marks_order

    run "$PWT_BIN" remove lk -y
    [ "$status" -ne 0 ]
    [ -d "$(wt lk)" ]
    [[ "$output" == *"locked by git (in use)"* ]]
    [ ! -f "$TEST_TEMP_DIR/teardown-ran" ]
}

# ============================================
# The backup: before teardown, not the stash, every name, read back
# ============================================

@test "teardown runs after the backup, not before" {
    "$PWT_BIN" create td "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "changed" >>"$(wt td)/file.txt"
    teardown_marks_order

    run "$PWT_BIN" remove td -y
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TEMP_DIR/teardown-ran")" = AFTER ]
}

@test "the backup is not the stash every worktree shares" {
    "$PWT_BIN" create st "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "changed" >>"$(wt st)/file.txt"

    run "$PWT_BIN" remove st -y
    [ "$status" -eq 0 ]
    [ -z "$(git -C "$TEST_REPO" stash list)" ]
    [ -n "$(git -C "$TEST_REPO" for-each-ref refs/pwt/trash/st/)" ]
    grep -q "^+changed" "$PWT_DIR"/trash/st_*.patch
}

@test "new files with a space, an accent or a link are all backed up and read back" {
    "$PWT_BIN" create un "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "keep" >"$(wt un)/with space.txt"
    echo "keep" >"$(wt un)/açaí.txt"
    mkdir -p "$(wt un)/d"
    ln -s /nowhere "$(wt un)/d/link"

    run "$PWT_BIN" remove un -y
    [ "$status" -eq 0 ]
    local kept
    kept=$(echo "$PWT_DIR"/trash/un_*_untracked)
    [ -f "$kept/with space.txt" ]
    [ -f "$kept/açaí.txt" ]
    [ -L "$kept/d/link" ]
    [ "$(readlink "$kept/d/link")" = /nowhere ]
    [[ "$output" == *"3 new file(s) backed up and read back"* ]]
}

@test "a snapshot git cannot write refuses the removal, folder kept" {
    "$PWT_BIN" create ro "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "changed" >>"$(wt ro)/file.txt"
    chmod -R a-w "$TEST_REPO/.git/objects"

    run "$PWT_BIN" remove ro -y
    chmod -R u+w "$TEST_REPO/.git/objects"
    [ "$status" -ne 0 ]
    [ -d "$(wt ro)" ]
    grep -q changed "$(wt ro)/file.txt"
    [[ "$output" == *"Backup failed"* ]]
}

@test "a trash that cannot be written refuses the removal, folder kept" {
    "$PWT_BIN" create tw "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "changed" >>"$(wt tw)/file.txt"
    mkdir -p "$PWT_DIR/trash"
    chmod 500 "$PWT_DIR/trash"

    run "$PWT_BIN" remove tw -y
    chmod 700 "$PWT_DIR/trash"
    [ "$status" -ne 0 ]
    [ -d "$(wt tw)" ]
}

@test "with -y the changes are said to be backed up, not lost" {
    "$PWT_BIN" create msg "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "changed" >>"$(wt msg)/file.txt"

    run "$PWT_BIN" remove msg -y
    [ "$status" -eq 0 ]
    [[ "$output" != *"LOST"* ]]
    [[ "$output" == *"backed up"* ]]
}

# ============================================
# Ignored files: not git's to keep, so named
# ============================================

@test "an ignored .env is named before the folder goes" {
    "$PWT_BIN" create ig "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "SECRET" >"$(wt ig)/.env"

    run "$PWT_BIN" remove ig </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"not kept"* ]]
    [[ "$output" == *".env"* ]]
}

@test "a dirty worktree removed with -y comes back with pwt restore" {
    "$PWT_BIN" create rt "$BASE_BRANCH" --no-use >/dev/null 2>&1
    echo "changed" >>"$(wt rt)/file.txt"
    echo "new" >"$(wt rt)/new file.txt"

    run "$PWT_BIN" remove rt -y
    [ "$status" -eq 0 ]
    local backup
    backup=$(basename "$(echo "$PWT_DIR"/trash/rt_*.trash)" .trash)

    run "$PWT_BIN" restore "$backup"
    [ "$status" -eq 0 ]
    grep -q changed "$(wt rt)/file.txt"
    [ -f "$(wt rt)/new file.txt" ]
}
