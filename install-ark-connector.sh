#!/bin/sh
set -eu
umask 077

die() { printf 'Ark Connector: %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
  -h|--help) printf 'Usage: sh install-latest.sh [--check | --yes] [--replace-existing]\n'; exit 0 ;;
esac
[ "$(uname -s)/$(uname -m)" = Linux/x86_64 ] || die 'Linux x86_64 is required.'
[ "$(id -u)" != 0 ] || die 'Start the installer as your ordinary user. It requests sudo when needed.'

temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/ark-connector-latest.XXXXXX")
trap 'rm -rf "$temp_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

download() {
  status=$(curl --disable --fail --silent --show-error --proto '=https' --tlsv1.2 \
    --connect-timeout 10 --max-time 60 --max-filesize "$3" \
    --output "$2" --write-out '%{http_code}' "$1")
  [ "$status" = 200 ] || die "Download returned HTTP $status."
}

# Tron selects the latest fully rolled-out release when both fields are present and empty.
check_url='https://tron.jiyunhudong.com/api/sdk/check_update2?pid=7704982304438884635&uid=&buildId=&platform=linux&arch=x64&region=cn&channel=stable&distribution=headless'
download "$check_url" "$temp_dir/release.json" 262144

installer_url=$(python3 -I - "$temp_dir/release.json" <<'PY'
import json
import re
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as response:
        result = json.load(response)
    if result["err_code"] != 0:
        sys.exit("Ark Connector: Tron could not resolve the Linux release.")
    data = result["data"]
    if data["needUpdate"] in (False, 0):
        sys.exit("Ark Connector: Tron has no fully rolled-out Linux release available.")
    if data["needUpdate"] not in (True, 1):
        raise ValueError
    release = data["manifest"]["linux"]
    extra = release["extra"]["arkConnector"]
    build, version = str(data["buildId"]), release["version"]
    digest = extra["artifacts"]["x64"]["sha256"]
    if (extra["distribution"] != "headless" or extra["packageType"] != "deb"
            or str(extra["buildId"]) != build or not re.fullmatch(r"[0-9]+", build)
            or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version)
            or not re.fullmatch(r"[a-f0-9]{64}", digest)):
        raise ValueError
    package_url, = (entry["download_urls"]["x64"] for entry in release["urls"]
                    if entry["region"] == "cn" and "x64" in entry["download_urls"])
    # The publisher uploads and reads back the installer next to this exact DEB.
    artifact = (f"7704982304438884635/{build}/{version}/linux-x64/{digest}/"
                f"ark-connector-headless_{version}_amd64.deb")
    cdn = r"https://lf3-cdn-tos\.bytegoofy\.com/obj/[a-z0-9][a-z0-9-]{1,62}/"
    if not re.fullmatch(cdn + re.escape(artifact), package_url):
        raise ValueError
except (ValueError, KeyError, TypeError):
    sys.exit("Ark Connector: Tron returned invalid or ambiguous Linux installation metadata.")

print(f"Ark Connector: Linux {version} (build {build})", file=sys.stderr)
print(package_url.rsplit("/", 1)[0] + "/install-ark-connector.sh")
PY
)
download "$installer_url" "$temp_dir/install-ark-connector.sh" 2097152
IFS= read -r first_line < "$temp_dir/install-ark-connector.sh"
[ "$first_line" = '#!/bin/sh' ] || die 'The downloaded file is not the release installer.'
sh "$temp_dir/install-ark-connector.sh" "$@"
