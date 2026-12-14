#!/usr/bin/env bash
set -euo pipefail

version=${1:-}
tarballs=${2:-}
if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ || -z "$tarballs" ]]; then
  echo "Usage: $0 <version> <tarball-directory | --run <GitHub Actions run ID>>" >&2
  exit 1
fi

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

if [[ "$tarballs" == --run ]]; then
  run_id=${3:-}
  if [[ ! "$run_id" =~ ^[0-9]+$ ]]; then
    echo "Pass a GitHub Actions run ID after --run." >&2
    exit 1
  fi
  tarballs="$scratch/tarballs"
  gh run download "$run_id" --repo Maidang1/pylon --name npm-tarballs --dir "$tarballs"
fi
tarballs=$(cd -- "$tarballs" && pwd -P)

dist_tag=latest
if [[ "$version" == *-nightly || "$version" == *-nightly.* ]]; then
  dist_tag=nightly
elif [[ "$version" == *-* ]]; then
  dist_tag=next
fi

suffixes=(-darwin-arm64 -darwin-x64 -linux-arm64 -linux-x64 '')
for suffix in "${suffixes[@]}"; do
  tarball="$tarballs/madinah-pylon-agent$suffix-$version.tgz"
  if [[ ! -f "$tarball" ]]; then
    echo "Missing tarball: $tarball" >&2
    exit 1
  fi
done

registry=https://registry.npmjs.org
lookup_error="$scratch/lookup-error"
for suffix in "${suffixes[@]}"; do
  package="@madinah/pylon-agent$suffix"
  tarball="$tarballs/madinah-pylon-agent$suffix-$version.tgz"
  if published_integrity=$(npm view "$package@$version" dist.integrity --registry "$registry" 2>"$lookup_error") && [[ -n "$published_integrity" ]]; then
    local_integrity="sha512-$(openssl dgst -sha512 -binary "$tarball" | openssl base64 -A)"
    if [[ "$published_integrity" != "$local_integrity" ]]; then
      echo "$package@$version already exists with different contents." >&2
      exit 1
    fi
    echo "$package@$version is already published."
  else
    if [[ -s "$lookup_error" ]] && ! grep -Eq 'code (E404|ETARGET)' "$lookup_error"; then
      cat "$lookup_error" >&2
      exit 1
    fi
    npm publish "$tarball" --registry "$registry" --access public --tag "$dist_tag"
  fi
done
