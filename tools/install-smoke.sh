#!/usr/bin/env bash
# Smoke-check install.sh against CLI archives (tools/mahina-cli.sh output)
# without publishing a release: lay them out the way the release job names
# them, serve that over loopback, and run the installer at it.
#
#   tools/install-smoke.sh <cli-dir>
#
# Checks, on this host's platform (Linux or macOS):
#   - the lookup of the highest release in gothab's release list (past
#     pre-releases, older lines released later, and release notes that quote
#     the list's own fields) and a pinned MAHINA_VERSION both install a
#     `mahina` whose --version names the commit the archives were built from,
#     and which runs a script;
#   - a list with no release fails with a message and installs nothing;
#   - installing again replaces the binary in place;
#   - a SHA256SUMS that doesn't match the archive makes the install fail and
#     leaves the installed binary alone.
# Needs curl, and node >= 22.18 or bun (the server).
set -euo pipefail

[[ $# -eq 1 ]] || {
    echo "usage: tools/install-smoke.sh <cli-dir>" >&2
    exit 2
}
root=$(cd "$(dirname "$0")/.." && pwd)
cli=$(cd "$1" && pwd)
version=v0.10.0
js=$(command -v node || command -v bun) || {
    echo "install-smoke: needs node >= 22.18 or bun" >&2
    exit 1
}

work=$(mktemp -d "${TMPDIR:-/tmp}/install-smoke.XXXXXX")
server_pid=
cleanup() {
    [[ -z $server_pid ]] || kill "$server_pid" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

fail() {
    echo "install-smoke: FAIL: $*" >&2
    exit 1
}

# The release job's layout: download/<tag>/mahina-<tag>-<platform>.<ext>
# plus mahina-<tag>-SHA256SUMS over them.
rel=$work/srv/download/$version
mkdir -p "$rel"
for f in "$cli"/mahina-*; do
    cp "$f" "$rel/mahina-$version-${f##*/mahina-}"
done
(cd "$rel" && sha256sum mahina-* >"mahina-$version-SHA256SUMS" 2>/dev/null ||
    shasum -a 256 mahina-* >"mahina-$version-SHA256SUMS")

# gothab's release list and downloads, faked (see the file's own comment).
"$js" "$root/tools/fake-release-server.ts" "$work/srv" "$version" >"$work/server.log" 2>&1 &
server_pid=$!
port=
# A cold start on the macOS runners can take well over 10s.
for _ in $(seq 1 600); do
    port=$(sed -n 's/^port //p' "$work/server.log")
    [[ -n $port ]] && break
    kill -0 "$server_pid" 2>/dev/null || fail "the server exited: $(cat "$work/server.log")"
    sleep 0.1
done
[[ -n $port ]] || fail "the server didn't start: $(cat "$work/server.log")"
base=http://127.0.0.1:$port
commit=$(cat "$cli/LUNE_COMMIT")
bin=$work/bin

check_installed() {
    local v
    v=$("$bin/mahina" --version) || fail "$1: the installed mahina doesn't run"
    [[ $v == *"commit: $commit"* ]] || fail "$1: installed the wrong build: $v"
    [[ $("$bin/mahina" -e 'print(6 * 7)') == 42 ]] || fail "$1: the installed mahina can't run a chunk"
}

# The highest release in the list.
MAHINA_BASE_URL=$base MAHINA_INSTALL_DIR=$bin sh "$root/install.sh" >"$work/out" 2>&1 ||
    fail "latest install: $(cat "$work/out")"
grep -q "installing mahina $version for" "$work/out" || fail "latest install picked: $(cat "$work/out")"
check_installed "latest install"

# Pinned, over the existing install.
MAHINA_BASE_URL=$base MAHINA_VERSION=$version MAHINA_INSTALL_DIR=$bin sh "$root/install.sh" >"$work/out" 2>&1 ||
    fail "pinned reinstall: $(cat "$work/out")"
check_installed "pinned reinstall"

# No release to install: a message, and the install stays as it was.
before=$(cksum <"$bin/mahina")
if MAHINA_BASE_URL=$base/none MAHINA_INSTALL_DIR=$bin sh "$root/install.sh" >"$work/out" 2>&1; then
    fail "an empty release list installed something: $(cat "$work/out")"
fi
grep -q "found no release" "$work/out" || fail "an empty release list failed for another reason: $(cat "$work/out")"
[[ $(cksum <"$bin/mahina") == "$before" ]] || fail "a failed lookup changed the installed binary"

# A tampered checksum: refused, and the install stays as it was.
before=$(cksum <"$bin/mahina")
cp "$rel/mahina-$version-SHA256SUMS" "$work/sums"
awk '{ $1 = "0000000000000000000000000000000000000000000000000000000000000000"; print }' \
    "$work/sums" >"$rel/mahina-$version-SHA256SUMS"
if MAHINA_BASE_URL=$base MAHINA_VERSION=$version MAHINA_INSTALL_DIR=$bin sh "$root/install.sh" >"$work/out" 2>&1; then
    fail "a bad checksum installed anyway: $(cat "$work/out")"
fi
grep -q "sha256 is" "$work/out" || fail "a bad checksum failed for another reason: $(cat "$work/out")"
[[ $(cksum <"$bin/mahina") == "$before" ]] || fail "a refused install changed the installed binary"

echo "install-smoke: PASS ($(uname -s) $(uname -m))"
