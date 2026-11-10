#!/usr/bin/env bash
# Apply patches/*.patch to the pinned checkout, run the router unit tests of the
# touched packages, then restore the checkout.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/.upstream/kthena"
export GOTOOLCHAIN=auto

[ -d "$dir/.git" ] || "$root/scripts/fetch_upstream.sh"
git -C "$dir" diff --quiet || { echo "upstream checkout has local changes" >&2; exit 1; }
git -C "$dir" checkout --quiet --detach "$(cat "$root/UPSTREAM_SHA")"
trap 'git -C "$dir" checkout --quiet -- . && git -C "$dir" clean -fq -- pkg test' EXIT
for p in "$root"/patches/*.patch; do
  git -C "$dir" apply "$p"
  echo "applied $(basename "$p")"
done

# Two upstream subscriber tests dial 127.0.0.2, which macOS does not route;
# they fail there with or without these patches.
skip=()
[ "$(uname)" = Darwin ] && skip=(-skip 'TestKVEventSubscriber_(AttributesEventsToDialedPod|ReopensStreamOfReplacedPod)')

cd "$dir"
go vet ./pkg/kthena-router/... ./test/e2e/router/
go test ./pkg/kthena-router/utils/ ./pkg/kthena-router/scheduler/plugins/ -count=1 -v "${skip[@]}" 2>&1 \
  | grep -E '^(--- (PASS|FAIL): Test(NewRedisClient|KVCacheAware_Redis)|ok|FAIL|panic)'
go test ./pkg/kthena-router/... ./cmd/kthena-router/... -count=1 "${skip[@]}"
