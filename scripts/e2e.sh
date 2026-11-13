#!/usr/bin/env bash
# Run the KV-cache e2e tests on the kind cluster from e2e_cluster.sh.
#   scripts/e2e.sh            router image from the pinned commit, unpatched
#   scripts/e2e.sh --patched  router image rebuilt with patches/*.patch
# The test sources always include the patches (the new test lives there).
# The test output is kept, with local paths removed, in results/e2e/<mode>-<UTC time>.log.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/.upstream/kthena"
source "$root/scripts/e2e_env.sh"
export GOTOOLCHAIN=auto PATH="$root/.upstream/bin:$PATH"

git -C "$dir" diff --quiet || { echo "upstream checkout has local changes" >&2; exit 1; }
git -C "$dir" checkout --quiet --detach "$(cat "$root/UPSTREAM_SHA")"
trap 'git -C "$dir" checkout --quiet -- . && git -C "$dir" clean -fq -- pkg test' EXIT
if [ "${1:-}" != "--patched" ]; then "$root/scripts/e2e_router_image.sh"; fi
for p in "$root"/patches/*.patch; do git -C "$dir" apply "$p"; done
# Optional, for small CI runners: upstream's Redis fixture requests a full CPU, which
# with kthena and the system pods exceeds a 2-vCPU node and leaves Redis Pending.
# Only the scheduling request changes; the checkout is restored on exit.
if [ -n "${E2E_REDIS_CPU_REQUEST:-}" ]; then
  f="$dir/test/e2e/router/testdata/redis-standalone.yaml"
  python3 - "$f" "$E2E_REDIS_CPU_REQUEST" <<'PY'
import sys
path, value = sys.argv[1:]
text = open(path).read()
old = "requests:\n              cpu: 1000m"
assert old in text, "Redis fixture CPU request not found"
open(path, "w").write(text.replace(old, "requests:\n              cpu: " + value))
PY
  echo "Redis fixture CPU request set to $E2E_REDIS_CPU_REQUEST"
fi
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
