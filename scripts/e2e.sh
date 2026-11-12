#!/usr/bin/env bash
# Run the KV-cache e2e tests on the kind cluster from e2e_cluster.sh.
#   scripts/e2e.sh            router image from the pinned commit, unpatched
#   scripts/e2e.sh --patched  router image rebuilt with patches/*.patch
# The test sources always include the patches (the new test lives there).
# The test output is kept, with local paths removed, in results/e2e/<mode>-<UTC time>.log.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/.upstream/kthena"
export GOTOOLCHAIN=auto KUBECONFIG=/tmp/kubeconfig-e2e PATH="$root/.upstream/bin:$PATH"

git -C "$dir" diff --quiet || { echo "upstream checkout has local changes" >&2; exit 1; }
git -C "$dir" checkout --quiet --detach "$(cat "$root/UPSTREAM_SHA")"
trap 'git -C "$dir" checkout --quiet -- . && git -C "$dir" clean -fq -- pkg test' EXIT
if [ "${1:-}" != "--patched" ]; then "$root/scripts/e2e_router_image.sh"; fi
for p in "$root"/patches/*.patch; do git -C "$dir" apply "$p"; done
if [ "${1:-}" = "--patched" ]; then "$root/scripts/e2e_router_image.sh"; fi

mode=unpatched
[ "${1:-}" = "--patched" ] && mode=patched
mkdir -p "$root/results/e2e"
log="$root/results/e2e/$mode-$(date -u +%Y%m%dT%H%M%SZ).log"
cd "$dir"
set +e
go test ./test/e2e/router -count=1 -v -timeout 40m \
  -run 'TestSchedulerPluginKVCacheAware$|TestSchedulerPluginKVCacheAwareRedisUnavailable' 2>&1 \
  | sed -e "s#$root#.#g" -e "s#$HOME#~#g" | tee "$log"
status=${PIPESTATUS[0]}
set -e
echo "log: $log (go test exit $status)"
exit "$status"
