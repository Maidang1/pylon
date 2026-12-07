#!/bin/sh
# Materialize the pinned official Zig module and the dependencies shipped in its archive.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../zig" && pwd)
commit=c93d6f5a57c6d206399d2506aa7e05153b88ffd5
sha=a9a0d37f091623695ba68e430ce1f2e1abd5e5693527fde9e983dc5c9997476f
cache="$root/.cache"
dest="$cache/opentui-$commit"
if [ -f "$dest/packages/native/zig-deps/.ready" ]; then exit 0; fi
mkdir -p "$cache"
tmp=$(mktemp -d "$cache/opentui.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
archive=${PYLON_OPENTUI_ARCHIVE:-$tmp/source.tar.gz}
if [ -z "${PYLON_OPENTUI_ARCHIVE:-}" ]; then
    curl -fLsS --retry 3 "https://codeload.github.com/anomalyco/opentui/tar.gz/$commit" -o "$archive"
fi
if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum < "$archive")
else
    actual=$(shasum -a 256 < "$archive")
fi
if [ "${actual%% *}" != "$sha" ]; then
    echo 'OpenTUI archive SHA-256 mismatch' >&2
    exit 1
fi
tar -xzf "$archive" -C "$tmp" "opentui-$commit/packages/native" "opentui-$commit/packages/core/src/lib/stdin-parser.conformance.json" "opentui-$commit/packages/core/src/renderables/markdown.conformance.json"
sh "$tmp/opentui-$commit/packages/native/scripts/prepare-zig-deps.sh"
# rename(2) publishes a complete tree even when two builds finish together.
python3 - "$tmp/opentui-$commit" "$dest" <<'PY'
import errno
import os
import sys

source, destination = sys.argv[1:]
try:
    os.rename(source, destination)
except OSError as error:
    ready = os.path.join(destination, "packages/native/zig-deps/.ready")
    if error.errno not in (errno.EEXIST, errno.ENOTEMPTY) or not os.path.isfile(ready):
        raise
PY
