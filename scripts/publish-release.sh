#!/usr/bin/env bash

set -euo pipefail

# Minimal PATH
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Publish the draft release create-release.sh left for a tag, once the assets
# named here are up. The themes workflow uploads to the same release from its
# own run, which is done long before signing is approved, so a missing asset
# leaves the draft alone.
# Needs GH_TOKEN and GH_REPO.
# Usage: ./scripts/publish-release.sh <tag> [required asset]...

usage="usage: $0 <tag> [required asset]..."
tag="${1:?${usage}}"
shift

# Not piped into grep: -q exits early and pipefail would see gh killed
assets=$(gh release view "${tag}" --json assets --jq '.assets[].name')

missing=false
for asset in "$@"; do
    if ! grep -qxF -- "${asset}" <<< "${assets}"; then
        echo "${asset} is missing from the ${tag} release" >&2
        missing=true
    fi
done

if [[ "${missing}" == true ]]; then
    echo "leaving ${tag} as a draft" >&2
    exit 1
fi

gh release edit "${tag}" --draft=false
