#!/bin/sh
# Install the mahina CLI from a release on gothab.io (Linux and macOS).
#
#   curl -fsSL https://gothab.io/api/v1/repos/serialexp/lune/raw/master/install.sh | sh
#
# Picks the archive for this OS and CPU, checks it against the release's
# SHA256SUMS, and installs `mahina` into ~/.local/bin. Settings, all optional:
#
#   MAHINA_VERSION=v0.2.0       a release tag (default: the latest release)
#   MAHINA_INSTALL_DIR=<dir>    where `mahina` goes (default: ~/.local/bin)
#   MAHINA_BASE_URL=<url>       the releases API root (default: gothab.io's;
#                               tools/install-smoke.sh points it at a local
#                               server)
#
# Windows: download mahina-<version>-<arch>-windows.zip from the release page.
set -eu

releases_page=https://gothab.io/serialexp/lune/releases
base=${MAHINA_BASE_URL:-https://gothab.io/api/v1/repos/serialexp/lune/releases}
install_dir=${MAHINA_INSTALL_DIR:-$HOME/.local/bin}

say() { printf 'mahina-install: %s\n' "$*"; }
die() {
    printf 'mahina-install: error: %s\n' "$*" >&2
    exit 1
}

if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fsSL -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -q -O "$2" "$1"; }
else
    die "needs curl or wget"
fi

if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
else
    die "needs sha256sum or shasum to verify the download"
fi

case $(uname -s) in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    MINGW* | MSYS* | CYGWIN*) die "on Windows, download the .zip from $releases_page" ;;
    *) die "no mahina build for $(uname -s)" ;;
esac
case $(uname -m) in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) die "no mahina build for $(uname -m)" ;;
esac
# A shell under Rosetta reports x86_64 on an Apple silicon Mac; take the
# native build.
if [ "$os" = macos ] && [ "$arch" = x86_64 ] &&
    [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = 1 ]; then
    arch=aarch64
fi
platform=$arch-$os

work=$(mktemp -d "${TMPDIR:-/tmp}/mahina-install.XXXXXX")
trap 'rm -rf "$work"' EXIT INT TERM

# The highest vX.Y.Z in the release list ($1, JSON) that is neither a draft
# nor a pre-release. Not the newest by date: a fix for an older line can come
# out after a newer one. A quote inside the release notes is escaped in JSON,
# so after the split only a real field starts a line with `"tag_name":"`.
highest_release() {
    LC_ALL=C tr ',' '\n' <"$1" | LC_ALL=C awk -F'"' '
        /^"tag_name":/ {
            tag = ""
            if ($0 ~ /^"tag_name":"v[0-9]+\.[0-9]+\.[0-9]+"$/) tag = $4
        }
        /^"is_draft":true/ { tag = "" }
        /^"is_prerelease":false/ && tag != "" {
            split(substr(tag, 2), v, ".")
            newer = 0
            for (i = 1; i <= 3; i++)
                if (v[i] + 0 != best[i] + 0) { newer = v[i] + 0 > best[i] + 0; break }
            if (newer) { found = tag; for (i = 1; i <= 3; i++) best[i] = v[i] }
            tag = ""
        }
        END { print found }'
}

version=${MAHINA_VERSION:-}
if [ -z "$version" ]; then
    fetch "$base?limit=100" "$work/releases.json" || die "cannot read the release list at $base"
    version=$(highest_release "$work/releases.json")
    [ -n "$version" ] || die "found no release at $base; set MAHINA_VERSION"
fi

asset=mahina-$version-$platform.tar.gz
sums=mahina-$version-SHA256SUMS

say "installing mahina $version for $platform"
fetch "$base/download/$version/$asset" "$work/$asset" ||
    die "cannot download $asset (does release $version have it?)"
fetch "$base/download/$version/$sums" "$work/$sums" || die "cannot download $sums"
want=$(awk -v f="$asset" '$2 == f || $2 == "*" f { print $1 }' "$work/$sums")
[ -n "$want" ] || die "$sums has no entry for $asset"
got=$(sha256 "$work/$asset")
[ "$got" = "$want" ] || die "$asset: sha256 is $got, the release says $want"

tar -xzf "$work/$asset" -C "$work"
[ -f "$work/mahina-$platform/mahina" ] || die "$asset has no mahina-$platform/mahina"

mkdir -p "$install_dir"
# Verify the staged binary runs before publishing it. Updater-aware releases
# do the rename themselves, under the same lock as manual/nightly updates.
staged=$(mktemp "$install_dir/.mahina-install.XXXXXXXX")
trap 'rm -f "$staged"; rm -rf "$work"' EXIT INT TERM
cp "$work/mahina-$platform/mahina" "$staged"
chmod 755 "$staged"
installed_version=$("$staged" --version) || die "downloaded binary did not run"
if printf '%s\n' "$installed_version" | grep -qx 'self-update: available'; then
    "$staged" self-update _install "${staged##*/}" || die "could not complete installation (check for another update in progress)"
elif [ -f "$install_dir/mahina" ] && "$install_dir/mahina" --version | grep -qx 'self-update: available'; then
    # A pinned legacy release has no updater of its own. Let the outgoing
    # release hold the lock; the legacy file is intentionally not registered.
    "$install_dir/mahina" self-update _install-legacy "${staged##*/}" || die "could not install legacy release"
else
    mv -f "$staged" "$install_dir/mahina"
fi
say "installed $install_dir/mahina"
printf '%s\n' "$installed_version" | sed -n '1p;2p' | sed 's/^/  /'

case :${PATH}: in
    *:"$install_dir":*) ;;
    *)
        say "$install_dir is not on your PATH; add it, e.g.:"
        printf '  echo '\''export PATH="%s:$PATH"'\'' >> ~/.profile\n' "$install_dir"
        ;;
esac
