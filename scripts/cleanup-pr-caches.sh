#!/usr/bin/env bash

set -euo pipefail

# Minimal PATH
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Delete the caches of pull requests that are no longer open. Fork PRs get a
# read-only token, so their caches outlive the pull_request trigger and the
# daily run cleans them up here.
# Needs GH_TOKEN and GH_REPO.
# Usage: ./scripts/cleanup-pr-caches.sh

refs=$(gh cache list --limit 1000 --json ref \
    --jq '[.[].ref | capture("^refs/pull/(?<pr>[0-9]+)/merge$").pr] | unique[]')

if [[ -z "${refs}" ]]; then
    echo 'No pull request caches'
else
    # An array, so gh can't eat the loop's stdin
    mapfile -t prs <<< "${refs}"
    for pr in "${prs[@]}"; do
        state=$(gh pr view "${pr}" --json state --jq .state)
        if [[ "${state}" == OPEN ]]; then
            echo "PR ${pr} is ${state}: keeping caches"
            continue
        fi
        # closed or merged pull request
        ref="refs/pull/${pr}/merge"
        echo "PR ${pr} is ${state}: deleting caches for ${ref}"
        gh cache delete --all --ref "${ref}" --succeed-on-no-caches
        remaining=$(gh cache list --limit 1000 --ref "${ref}" --json id --jq 'length')
        echo "PR ${pr}: ${remaining} caches remain (should be zero) for ${ref}"
    done
fi

echo "Total caches remaining (including non-PR): $(gh cache list --limit 1000 --json id --jq 'length')"
