#!/usr/bin/env bash
# Linux-focused real CLI / install.sh / release / PTY smoke test (doc 97).
# Requires Node 22+, util-linux script, and a ReleaseFast CLI built with
# -Drelease-self-update=true -Dtest-self-update=true. Never touches real HOME.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cli=$(realpath "$1")
work=$(mktemp -d "${TMPDIR:-/tmp}/mahina-updater.XXXXXX")
server_pid=
trap 'if [[ -n $server_pid ]]; then kill "$server_pid" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
fail() { echo "self-update-smoke: FAIL: $*" >&2; exit 1; }
export HOME=$work/home XDG_CONFIG_HOME=$work/config XDG_CACHE_HOME=$work/cache
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$work/stubs" "$work/bin"
unset CI GITHUB_ACTIONS GOTHAB_ACTIONS MAHINA_NO_UPDATE_NOTIFIER
export MAHINA_TEST_UPDATE_VERSION=0.1.0
version_line=$("$cli" --version | head -n1)
version=v${version_line#mahina }
platform=$(uname -m)-linux
release=$work/srv/download/$version
asset=mahina-$version-$platform.tar.gz
sums=$release/mahina-$version-SHA256SUMS
mkdir -p "$release" "$work/pkg/mahina-$platform"
cp "$cli" "$work/pkg/mahina-$platform/mahina"
printf '%s\n' fixture >"$work/pkg/mahina-$platform/LICENSE"
pack() {
    tar --format=gnu -czf "$release/$asset" -C "$work/pkg" "mahina-$platform"
    (cd "$release" && sha256sum "$asset" >"$sums")
}
pack
node "$root/tools/fake-release-server.ts" "$work/srv" "$version" --only >"$work/server.log" 2>&1 &
server_pid=$!
port=
for ((attempt = 0; attempt < 100; attempt++)); do
    port=$(sed -n 's/^port //p' "$work/server.log")
    [[ -n $port ]] && break
    kill -0 "$server_pid" 2>/dev/null || fail "cannot start fixture server: $(cat "$work/server.log")"
    sleep 0.1
done
[[ -n $port ]] || fail "fixture server did not start"
export MAHINA_TEST_UPDATE_BASE=http://127.0.0.1:$port
MAHINA_BASE_URL=$MAHINA_TEST_UPDATE_BASE MAHINA_INSTALL_DIR=$work/bin MAHINA_VERSION=$version sh "$root/install.sh" >"$work/install.log"
bin=$work/bin/mahina
[[ -f $work/bin/.mahina-update.json ]] || fail "installer did not register binary"
"$bin" self-update status | grep -q 'not yet decided' || fail "consent was not fresh"
if "$bin" self-update rollback >"$work/out" 2>&1; then fail 'rollback without backup'; fi
cp "$bin" "$work/bin/.mahina-install.87654321"
(
    flock -x 9
    if "$work/bin/.mahina-install.87654321" self-update _install .mahina-install.87654321 >"$work/out" 2>&1; then
        fail "installer bypassed the updater lock"
    fi
) 9>"$work/bin/.mahina-update.lock"
[[ -f $work/bin/.mahina-install.87654321 ]] || fail "installer moved a file while locked"
rm "$work/bin/.mahina-install.87654321"

tty() { timeout 20 script -qefc "$1" /dev/null; }
export MAHINA_SMOKE_BIN=$bin MAHINA_SMOKE_DIR=$work
export MAHINA_TEST_SYSTEMCTL=$work/stubs/systemctl MAHINA_TEST_BUSCTL=$work/stubs/busctl
cat >"$MAHINA_TEST_BUSCTL" <<'STUB'
#!/bin/sh
printf '{"data":["%s/systemd/user.control","%s/systemd/user"]}\n' "$XDG_CONFIG_HOME" "$XDG_CONFIG_HOME"
STUB
cat >"$MAHINA_TEST_SYSTEMCTL" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$MAHINA_SMOKE_DIR/systemctl.log"
if [ "$2" = show ]; then printf '%s/systemd/user/%s\n' "$XDG_CONFIG_HOME" "$5"; fi
STUB
chmod +x "$MAHINA_TEST_SYSTEMCTL" "$MAHINA_TEST_BUSCTL"
printf '%s\n' 'local s = io.read()' 'print("from script: " .. s)' 'os.exit(23)' >"$work/input.mah"
if printf 'script input\n' | tty '"$MAHINA_SMOKE_BIN" "$MAHINA_SMOKE_DIR/input.mah"' >"$work/pty"; then
    fail 'script exit should be 23'
else
    [[ $? == 23 ]] || fail "script exit changed: $(cat "$work/pty")"
fi
grep -q 'from script: script input' "$work/pty" || fail 'question consumed script stdin'
! grep -q 'Allow mahina' "$work/pty" || fail 'script printed the prompt'
"$bin" self-update status | grep -q 'not yet decided' || fail 'script recorded consent'
printf 'y\n' | "$bin" --version >"$work/version" 2>"$work/pipe-err"
[[ ! -s $work/pipe-err ]] || fail 'non-terminal version emitted a notice or prompt'

# REPL on a real terminal: non-consenting sessions and CI remain safe.
printf 'exit\n' | CI=1 tty '"$MAHINA_SMOKE_BIN"' >"$work/ci"
! grep -q 'Allow mahina\|is available' "$work/ci" || fail 'CI was not silent'
for answer in n y; do
    mkdir "$work/$answer"
    cp "$bin" "$work/$answer/.mahina-install.12345678"
    "$work/$answer/.mahina-install.12345678" self-update _install .mahina-install.12345678
    # The REPL changes tty modes with TCSAFLUSH, so type each line only
    # after its prompt is visible, like a human (not a single pasted batch).
    local_run=$work/repl-$answer
    (
        wait_for() {
            for ((i = 0; i < 150; i++)); do
                grep -Eq "$1" "$local_run" 2>/dev/null && return
                sleep 0.1
            done
            fail "did not see $1: $(cat "$local_run")"
        }
        wait_for 'Allow mahina'
        printf '%s\n' "$answer"
        wait_for '> '
        printf 'print(6*7)\r'
        wait_for '^42[[:space:]]*$'
        printf 'exit\r'
    ) | MAHINA_SMOKE_BIN=$work/$answer/mahina MAHINA_NO_UPDATE_NOTIFIER=1 tty '"$MAHINA_SMOKE_BIN"' >"$local_run"
    grep -Fq 'Allow mahina to install updates overnight? [y/N]' "$work/repl-$answer" || fail "no prompt for $answer"
    grep -Eq '^42[[:space:]]*$' "$work/repl-$answer" || fail "lost input after $answer: $(cat "$work/repl-$answer")"
    state=disabled
    [[ $answer != y ]] || state=enabled
    "$work/$answer/mahina" self-update status | grep -q "Overnight updates: $state" || fail "consent $answer was not saved"
    printf 'exit\n' | MAHINA_SMOKE_BIN=$work/$answer/mahina MAHINA_NO_UPDATE_NOTIFIER=1 tty '"$MAHINA_SMOKE_BIN"' >"$work/repl-again"
    ! grep -q 'Allow mahina' "$work/repl-again" || fail 'asked twice'
done
"$work/y/mahina" self-update disable
! compgen -G "$XDG_CONFIG_HOME/systemd/user/*.timer" >/dev/null || fail 'disable did not remove the timer'

# With a cached upgrade present, recording under a PTY remains silent and
# byte-identical to recording with the notice explicitly disabled.
printf '%s\n' 'print(42)' >"$work/record.mah"
printf '\n' | MAHINA_NO_UPDATE_NOTIFIER=1 tty '"$MAHINA_SMOKE_BIN" --emit-effects "$MAHINA_SMOKE_DIR/first.eff" "$MAHINA_SMOKE_DIR/record.mah"' >"$work/record-first"
printf '\n' | tty '"$MAHINA_SMOKE_BIN" --emit-effects "$MAHINA_SMOKE_DIR/second.eff" "$MAHINA_SMOKE_DIR/record.mah"' >"$work/record-second"
cmp "$work/first.eff" "$work/second.eff"
for output in "$work/record-first" "$work/record-second"; do
    grep -Eq '^42[[:space:]]*$' "$output" || fail 'recording output changed'
    ! grep -q 'Allow mahina\|is available' "$output" || fail 'recording was noisy'
done

# Wait for the detached notice's persisted answer, then verify stderr only,
# cached visibility, and silence after the version catches up.
notice=$XDG_CACHE_HOME/mahina/release-notice/notice.json
for ((attempt = 0; attempt < 100; attempt++)); do
    if [[ -f $notice ]] && grep -q '"latest":"' "$notice"; then break; fi
    sleep 0.1
done
[[ -f $notice ]] && grep -q '"latest":"' "$notice" || fail 'detached worker did not store result'
tty '"$MAHINA_SMOKE_BIN" --version' </dev/null >"$work/noticed"
[[ $(grep -c 'is available' "$work/noticed") == 1 ]] || fail 'cached notice missing or repeated'

# Install a distinct, functional executable (different bytes, same actual
# release --version) and exercise preservation, checksum refusal, and rollback.
printf '\nfixture candidate\n' >>"$work/pkg/mahina-$platform/mahina"
pack
cp "$bin" "$work/original"
cp "$sums" "$work/good-sums"
printf '%064d  %s\n' 0 "$asset" >"$sums"
if "$bin" self-update >"$work/out" 2>&1; then fail 'bad digest installed'; fi
grep -q ReleaseChecksumMismatch "$work/out" || fail "wrong checksum diagnostic: $(cat "$work/out")"
cmp "$bin" "$work/original"
cp "$work/good-sums" "$sums"
mv "$work/pkg/mahina-$platform/mahina" "$work/candidate"
printf '%s\n' '#!/bin/sh' 'echo "mahina 999.0.0"' >"$work/pkg/mahina-$platform/mahina"
pack
if "$bin" self-update >"$work/out" 2>&1; then fail 'wrong version installed'; fi
grep -q UnexpectedExecutableVersion "$work/out" || fail "wrong version diagnostic: $(cat "$work/out")"
cmp "$bin" "$work/original"
mv "$work/candidate" "$work/pkg/mahina-$platform/mahina"
pack
"$bin" self-update >"$work/out" || fail 'manual update'
grep -q 'Updated mahina' "$work/out" || fail 'manual update did not replace the binary'
cmp "$bin" "$work/pkg/mahina-$platform/mahina"
cmp "$work/bin/mahina.previous" "$work/original"
"$bin" self-update status | grep -q 'Last result: updated' || fail 'last update result is missing'
unset MAHINA_TEST_UPDATE_VERSION
tty '"$MAHINA_SMOKE_BIN" --version' </dev/null >"$work/current"
! grep -q 'is available' "$work/current" || fail 'notice not suppressed when current'
"$bin" self-update now | grep -q 'already up to date' || fail 'not a no-op when current'
"$bin" self-update enable
"$bin" self-update rollback >"$work/out"
"$bin" self-update status | grep -q "Overnight updates: disabled" || fail "rollback did not disable overnight updates"
cmp "$bin" "$work/original"
"$bin" self-update status | grep -q 'Last result: rolled_back' || fail 'last rollback result is missing'
echo 'self-update-smoke: PASS'
