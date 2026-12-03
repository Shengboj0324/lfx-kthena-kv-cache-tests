# Kthena KV-cache routing when Redis is unavailable

This project contributes tests and two fixes to [Kthena](https://github.com/volcano-sh/kthena)'s KV-cache-aware router ([spec #1328](https://github.com/volcano-sh/kthena/issues/1328)). It answers one question: what happens to routing when the Redis block index is unreachable?

The existing e2e helper always makes Redis ready before the router starts, and nothing in `test/e2e/router` takes Redis away. Testing exactly that found two bugs:

1. **A router that starts before Redis never uses the cache.** The plugin keeps the `nil` client returned by a failed startup ping. KV-cache routing stays off until the router restarts.
2. **An unresponsive Redis adds seconds to requests.** The per-request lookup ignores its own 5 s context: go-redis is configured without `ContextTimeoutEnabled`. Against a Redis that does not reply, each request waits 6.04 s. When Redis is scaled to zero in kind, some requests wait 3.6–4.6 s.

Baseline: [`59ebf4d2`](https://github.com/volcano-sh/kthena/commit/59ebf4d2267321c4c6d72eeb3999bf2da0ce22f6), upstream main on 2026-12-03. No open PR covers Redis being unavailable to the router. The open PRs listed under [Overlap](#overlap) cover nearby areas.

## Results

### End to end (kind, three `llm-d-inference-sim` replicas with the Runtime sidecar)

`TestSchedulerPluginKVCacheAwareRedisUnavailable` was run against the router built from `59ebf4d2` (unpatched) and from `59ebf4d2` with patches 0001–0002 (patched). Every run's full test output is in [`results/e2e/`](results/e2e/), and CI runs the same test against the patched router.

| Check | Unpatched ([log](results/e2e/unpatched-20261203T223318Z.log)) | Patched, 3 runs ([1](results/e2e/patched-20261203T223721Z.log), [2](results/e2e/patched-20261203T223954Z.log), [3](results/e2e/patched-20261203T224224Z.log)) |
|---|---|---|
| cache hits prefer the warmed pod (before any outage) | 50/50 | 50/50, 50/50, 50/50 |
| Redis scaled to 0: requests answered on the first attempt | 20/20 | 20/20 each |
| … latency, median / max | 0.17 s / **4.64 s** | 0.56–0.58 s / 0.62–0.63 s |
| … counted as `stage="redis"` errors | yes | yes |
| Redis back (empty): router lookups work again | first probe, 0.1 s after Redis was ready | same, each run |
| … new prompt on another pod | 50/50 | 50/50 each |
| router started while Redis was down, then Redis back | **lookups still failing after 60 s** | first probe, 0.1 s; 50/50 each |
| existing `TestSchedulerPluginKVCacheAware` | pass | pass |

The runs use kind with the pinned node image `kindest/node:v1.34.0` and Volcano at a pinned commit ([`scripts/e2e_env.sh`](scripts/e2e_env.sh)). Earlier logs are kept in [`results/e2e/previous-test-version/`](results/e2e/previous-test-version/): runs of this test at the previous pin `0d98344` (2026-11-13), and runs of earlier versions of the test, which did not yet check first-attempt success. They agree with the table, including a patched run with the Redis fixture's CPU request lowered to 100m as in CI. At the previous pin the unpatched median outage latency was 0.41 s; the maximum, 4.58 s, matches.

**CI.** The e2e job runs on private-repository runners with 2 vCPUs. There, upstream's Redis fixture, which requests 1 CPU, cannot be scheduled next to kthena and the system pods: the first CI run timed out waiting for it, in upstream's own `TestSchedulerPluginKVCacheAware` as well. CI therefore sets `E2E_REDIS_CPU_REQUEST=100m`. Only the scheduling request changes.

**What the checks require.** During the outage, every request must return 200 on its first HTTP attempt: the shared request helper retries failures after 1 s, so a status check alone would accept a request whose first attempt failed. After Redis returns, the test first waits, for up to 60 s, until a probe request passes through the router without a new Redis error, and logs how long that took. That time is one observation per run, not a bound. Locally it was 0.1 s in every run; the CI run on `dc7ba21` needed two probes and 2.1 s after the outage. Each cache-hit check then waits until all 50 of its requests appear in the router's access log, and requires at least 45 to have selected the warmed pod. That is the 0.9 share of the existing KV-cache test, applied to all 50 requests rather than to however many were logged.

**Earlier runs.** Before these logged runs, on 2026-11-09, one full unpatched run and two partial ones gave the same picture: maximum outage latency 4.58–4.67 s and startup recovery 32/50. Recovery after an outage, though, failed once (10/50) and passed twice. Their logs were not kept, so only the runs above are evidence.

**The trade-off in patch 0002.** The patched router is slower in the *typical* outage request, because every lookup now waits up to the 250 ms budget. In exchange, the worst case drops from about 4.6 s to 0.6 s. Neither configuration is faster in every request: in the current logs the unpatched median is 0.17 s against 0.56–0.58 s patched.

### Unit (miniredis and a silent TCP listener)

| Test | Unpatched | Patched |
|---|---|---|
| `TestKVCacheAware_RedisUnreachableAtStartup` | **fail**: plugin dropped its Redis client | pass |
| `TestKVCacheAware_RedisOutageDuringTraffic` | pass | pass |
| `TestKVCacheAware_UnresponsiveRedisIsBounded` | **6.04 s** per request (the same pipelined lookup with upstream's client at `59ebf4d2`; the test itself needs patch 0001's fixture) | pass: 0.25 s |
| `TestKVCacheAware_UnresponsiveRedisIsBoundedUnderConcurrency` | — | pass: 64 simultaneous requests, slowest 0.26 s, all counted as errors |
| `TestNewRedisClientReconnectsAfterFailedStartupPing` | (new function) | pass |
| all of `pkg/kthena-router/...`, `cmd/kthena-router/...` | — | pass on Linux; on macOS two upstream subscriber tests fail with or without the patches, because they dial `127.0.0.2` |
| `golangci-lint` v1.64.8 (upstream config) | — | 0 issues |

## Patches

| Patch | Change |
|---|---|
| [0001 fix(router): keep the kvcache-aware Redis client when Redis is down at startup](patches/0001-fix-router-keep-the-kvcache-aware-Redis-client-when-.patch) | The plugin builds its client with upstream's `utils.NewRedisClient`, which does not connect, and keeps it when the startup PING fails; go-redis redials on every command. `TryGetRedisClient` keeps its behaviour for the in-flight counter, which falls back to a local counter by design. |
| [0002 fix(router): bound the kvcache-aware Redis lookup on the request path](patches/0002-fix-router-bound-the-kvcache-aware-Redis-lookup-on-t.patch) | `ContextTimeoutEnabled: true`, and a 250 ms lookup budget instead of 5 s. A healthy Redis answers in about 1 ms. Past the budget, the request is routed without the cache hint, as on any Redis error. |
| [0003 test(e2e): cover kvcache-aware routing while Redis is unavailable](patches/0003-test-e2e-cover-kvcache-aware-routing-while-Redis-is-.patch) | The e2e test above, in a new file `test/e2e/router/plugins_redis_test.go`. It edits no existing file, so it does not conflict with [volcano-sh/kthena#1923](https://github.com/volcano-sh/kthena/pull/1923), which edits `plugins_test.go`. |

Each patch has DCO sign-off and can be reviewed on its own. 0002 is a policy choice (the budget value) and can be dropped without affecting 0001.

## Findings beyond the fixes

- **A blind spot in the upstream readiness check.** `waitForKVCacheOwnership` checks only a prompt's *first* block. In this fixture, short prompts with a common prefix have a single shared complete block. That block is owned by every pod that served any of those prompts, so all pods tie and the check proves nothing. The first version of this test, built on that helper, was flaky: it scored 8, 28, 14 and 7 out of 50 in four of ten runs. The new test warms a fresh prompt per attempt and waits for its *last* block ([docs/test-design.md §2](docs/test-design.md#2-pitfall-found-while-writing-the-test)).
- **What the index records.** The index records blocks an engine *reported*, not blocks it holds now. A report lost while Redis is unreachable is not sent again for a block the engine still holds ([docs/data-path.md §4](docs/data-path.md#4-what-the-index-can-and-cannot-say)).
- **Router errors during the investigation.** The mock engine (8 KV blocks of 8 tokens) rejected 19-token prompts sent through the router with HTTP 400, and the router reported "request to all pods failed". The same prompts sent directly to a pod succeeded. The test keeps its prompts at 16 tokens.

## Running

Requires Go (the pinned commit needs Go 1.26; `GOTOOLCHAIN=auto` fetches it). The e2e needs Docker and kind. helm and cmctl are built into `.upstream/bin`, so nothing is installed system-wide.

Clone the pinned upstream commit into `.upstream/`:

```bash
./scripts/fetch_upstream.sh
```

Apply the patches and run the router unit tests:

```bash
./scripts/test.sh
```

Create the kind cluster with unpatched images (about 15 minutes on first run):

```bash
./scripts/e2e_cluster.sh
```

Run the KV-cache e2e tests against the unpatched router:

```bash
./scripts/e2e.sh
```

Run them against the router rebuilt with the patches:

```bash
./scripts/e2e.sh --patched
```

Each run's output, with local paths removed, is written to `results/e2e/<mode>-<UTC time>.log`.

`scripts/e2e_cluster.sh` does the same as upstream's `TEST_CATEGORY=router test/e2e/setup.sh`, but builds images directly. `make docker-build-*` first runs `make generate`, which needs `sponge`, available only through apt or yum.

## Open questions for maintainers

- **Lookup budget.** Is 250 ms acceptable, and should it be a plugin argument? A circuit breaker that skips Redis for a short time after consecutive failures would remove the remaining per-request cost during an outage.
- **The in-flight counter.** `server.go` still drops Redis for the whole process if it is unreachable at startup. Should it reconnect the same way?
- **Placement.** Should the e2e test land together with 0001 and 0002, or first as a skipped test linked to an issue?

## Overlap

- [volcano-sh/kthena#1923](https://github.com/volcano-sh/kthena/pull/1923), merged, covers prefix matching and eviction in a different file.
- [volcano-sh/kthena#2155](https://github.com/volcano-sh/kthena/pull/2155), merged, chains block hashes to their prefixes. The e2e test here uses its `kvCacheBlockHashes` helper to find a prompt's last block.
- [volcano-sh/kthena#2038](https://github.com/volcano-sh/kthena/pull/2038), open, handles partial Redis pipeline errors in scoring, a different failure from the two fixed here.
- Upstream's `NewRedisClient` (2026-11-16) builds a client without connecting; patch 0001 now uses it instead of adding its own.
- [volcano-sh/kthena#1620](https://github.com/volcano-sh/kthena/pull/1620) covers retries in the Runtime sidecar, the write side of the same outage.
- [volcano-sh/kthena#1551](https://github.com/volcano-sh/kthena/pull/1551) moves `ensureRedis` into `test/e2e/utils`; whichever lands second adjusts one call.

## Limitations

- **Routing decisions only.** The simulator in echo mode does no prefill, so these tests show which pod is chosen, not whether its cache saves work. That needs vLLM on a GPU.
- **Small samples.** One unpatched and three patched logged e2e runs of the current test, on one laptop's kind cluster; CI adds a patched run per push. Recovery after an outage is measured once per run, and lost ownership reports are not re-sent (see below). The 250 ms budget is tested with 64 concurrent requests in a unit test, not under production traffic.
- **One Redis topology.** Only one Redis Deployment without persistence was tested; Sentinel and Cluster were not.
- **Partly pinned setup.** The node image, Volcano, cert-manager, helm and cmctl are pinned, and the cluster name and kubeconfig path can be set with `E2E_CLUSTER` and `E2E_KUBECONFIG`. The kind binary is whatever is installed (v0.30.0 locally, v0.31.0 in CI).
- **Not proposed upstream.** Nothing has been posted to volcano-sh/kthena yet.

## Layout

```
patches/        three git format-patch files against 59ebf4d2 (two fixes, one e2e test)
scripts/        fetch_upstream.sh, test.sh (unit), e2e_cluster.sh, e2e_router_image.sh, e2e.sh
docs/           data-path.md (index, scoring, both failure modes), test-design.md (tests, thresholds, pitfall)
UPSTREAM_SHA    pinned volcano-sh/kthena commit
```
