# KV-cache-aware routing and where Redis enters it

References are to [volcano-sh/kthena](https://github.com/volcano-sh/kthena) at [`0d98344`](https://github.com/volcano-sh/kthena/tree/0d98344f6469fbf45db28d5b6c552d9c29889a1e). Line numbers are for the unpatched files.

## 1. Data path

```mermaid
flowchart LR
  E["inference engine<br/>(vLLM, or llm-d-inference-sim in e2e)"] -- "ZMQ PUB<br/>BlockStored / BlockRemoved / AllCleared" --> SC["kthena-runtime sidecar<br/>kv_cache_manager.py"]
  SC -- "SET vllm:kv:block:{pod}@{engineHash}<br/>HSET matrix:kv:block:{model}@{hash} {pod.ns} {ts}" --> R[(Redis)]
  Q[request] --> RT["router: kvcache-aware Score<br/>tokenize → block hashes → pipelined HGETALL"]
  R --> RT --> P[selected pod]
```

- **What the engine reports.** It publishes an event when it stores or evicts a KV block. The index therefore records what each engine *reported* holding. That is not necessarily what the engine holds now.
- **What the sidecar does.** It hashes each block on its own: SHA-256 over the big-endian `uint32` token IDs, first 8 bytes, sign bit cleared. It then records the pod as an owner of that hash.
- **What the router does.** For each request, the `kvcache-aware` plugin tokenizes the prompt and computes the same hashes. It reads all their owners in one Redis pipeline (`queryRedisForBlocks`, `pkg/kthena-router/scheduler/plugins/kvcache_aware.go:430`).

## 2. Scoring

For a prompt of $T$ tokens, block size $b$ and cap $M$ (`maxBlocksToMatch`), the router hashes

$$
B = \min\!\left(\lceil T/b \rceil,\ M\right)
$$

blocks $h_0, \dots, h_{B-1}$. A candidate pod $p$ scores by its longest owned prefix:

$$
m_p = \max\{k : p \text{ owns } h_0, \dots, h_{k-1}\}, \qquad
s_p = \left\lfloor 100 \cdot \frac{m_p}{B} \right\rfloor \quad (m_p \ge 1).
$$

Pods without a score get 0. The scheduler adds the weighted scores of all score plugins and picks the maximum. In the e2e configuration those plugins are `kvcache-aware` and `least-request`, each with weight 1.

**When the Redis lookup fails, `Score` returns nil.** Every pod then gets 0 from this plugin, so the other plugins decide. The failure is counted in `kthena_router_kvcache_aware_errors_total{stage="redis"}`. This fallback is the intended behaviour, and the tests check that it happens.

## 3. Two ways Redis failure leaked into routing

### 3.1 Redis down when the router starts: scoring stays off

The plugin got its client from `utils.TryGetRedisClient` (`pkg/kthena-router/utils/redis.go:27`). That function pings Redis with a 2 s timeout and returns `nil` on failure. The plugin stored the `nil` and never asked again (`kvcache_aware.go:211-218`). From then on, every request logs `redis client is nil` and gets no score, until the router restarts.

In Kubernetes the router and Redis start independently, so this race happens whenever the router wins it: a fresh install, a node restart, or Redis being rescheduled while the router restarts. The e2e suite never saw it because its helper `ensureRedis` always makes Redis ready before the router starts.

**Fix (patch 0001).** go-redis dials lazily and redials on every command, so the client can simply be kept. `NewRedisClient` always returns the client along with the PING result, and the plugin uses it.

`TryGetRedisClient` is left unchanged for the in-flight counter in `cmd/kthena-router/app/server.go:110`. That caller deliberately falls back to a local counter for the life of the process.

### 3.2 Redis unresponsive: each request waits seconds

`queryRedisForBlocks` runs on every request under a 5 s context. But the client was created without `ContextTimeoutEnabled`. In go-redis v9 that means command deadlines come from the client's own timeouts (`ReadTimeout` 3 s, `DialTimeout` 5 s) and ignore the caller's context. A Redis that accepts the connection but never replies therefore holds each request for:

| Client configuration | `Score` latency, unresponsive Redis |
|---|---|
| upstream (context ignored) | 6.04 s |
| `ContextTimeoutEnabled` only (5 s context) | 5.00 s |
| patch 0002 (`ContextTimeoutEnabled`, 250 ms budget) | 0.25 s |

These numbers come from a listener that accepts connections and never answers. The same happens in a cluster when Redis is scaled to zero. Requests that reuse a pooled connection to the terminated pod wait for a reply that never comes. In kind, 4 of 20 requests took 3.6–4.6 s (see the README).

**Fix (patch 0002).** Enable `ContextTimeoutEnabled` and give the lookup a 250 ms budget (`kvCacheRedisQueryTimeout`). A healthy Redis answers this pipeline in about a millisecond. Past the budget, the request is routed without the cache hint, which is already what happens on any Redis error.

The budget is a judgement call; whether it should be configurable is listed as an open question in the README.

## 4. What the index can and cannot say

The index records ownership *reported* by engines, and it is advisory:

- **Lost reports.** Events emitted while the sidecar cannot reach Redis are not written. The engine emits `BlockStored` only when it stores a block, so blocks it still holds are not reported again.
- **Stale reports.** Ownership written before a pod restarted is dropped by comparing it against the pod's container start time (`freshOwners`). Ownership of blocks the engine has evicted stays until the eviction event arrives.
- **Shared blocks.** Prompts with a common prefix share the owners of the blocks it covers. In the e2e fixture, prompts are short enough that this can decide routing (see [test-design.md](test-design.md#2-pitfall-found-while-writing-the-test)). Because blocks are also hashed on their own, not chained to the blocks before them, an identical block later in two unrelated prompts is shared as well.

The tests here assert routing *decisions* against the index. Whether the selected engine really reuses its cache, and so saves prefill time, needs a real vLLM on a GPU.
