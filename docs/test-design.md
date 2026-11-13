# Test design

## 1. What is tested where

| Test | Where | Redis | Checks |
|---|---|---|---|
| `TestNewRedisClientReconnectsAfterFailedStartupPing` | `pkg/kthena-router/utils` | nothing listening, then miniredis on the same address | the client survives a failed startup PING and works once Redis appears; `TryGetRedisClient` still returns nil |
| `TestKVCacheAware_RedisUnreachableAtStartup` | `…/scheduler/plugins` | same | `NewKVCacheAware` keeps a client; requests are unscored, fast and counted while Redis is absent, then score 100 |
| `TestKVCacheAware_RedisOutageDuringTraffic` | same | miniredis closed and restarted | score 100 → unscored, counted, under 1 s → score 100 |
| `TestKVCacheAware_UnresponsiveRedisIsBounded` | same | a listener that accepts connections and never replies | each request is unscored, counted and within $2 \times$ the 250 ms budget |
| `TestKVCacheAware_UnresponsiveRedisIsBoundedUnderConcurrency` | same | same | 64 simultaneous requests: each within $2 \times$ the budget, none scored, 64 errors counted. Waiting for a pooled connection counts against the same deadline. |
| `TestSchedulerPluginKVCacheAwareRedisUnavailable` | `test/e2e/router`, kind | real Redis Deployment scaled 1 → 0 → 1 | the routing behaviour below |

Each unit test uses an `httptest` tokenizer that returns one token, and a one-token block. The prompt therefore maps to exactly one Redis key, and a score is either 100 or absent.

### 1.1 The e2e test

The fixture is the one the existing KV-cache tests use: three `llm-d-inference-sim` replicas in echo mode, each with the `kthena-runtime` sidecar, and the scheduler set to `kvcache-aware` + `least-request` (weight 1 each).

```mermaid
sequenceDiagram
  participant T as test
  participant R as router
  participant S as Redis
  participant P as pods[0..2]
  Note over T,P: subtest A: outage during traffic
  T->>P: warm prompt A on pods[0], wait until indexed
  T->>R: 50 × prompt A → all 50 logged, ≥ 45 pods[0]
  T->>S: scale to 0, wait until no pods
  T->>R: 20 requests → all 200 on the first attempt, max latency < 2 s, redis errors +20
  T->>S: scale to 1, wait for PING (index is empty)
  T->>R: probe until a request causes no new Redis error (≤ 60 s)
  T->>P: warm prompt B on pods[1], wait until indexed
  T->>R: 50 × prompt B → ≥ 90 % pods[1]
  Note over T,P: subtest B: router starts while Redis is down
  T->>S: scale to 0
  T->>R: restart router, wait for plugin init log
  T->>S: scale to 1
  T->>R: probe until a request causes no new Redis error (≤ 60 s)
  T->>P: warm prompt C on pods[2], wait until indexed
  T->>R: 50 × prompt C → ≥ 90 % pods[2]
```

Recovery always checks a new prompt on a *different* pod. The index comes back empty, so a pass cannot come from ownership written before the outage.

The cleanup that restores Redis is registered before the outage begins, so Redis comes back however the test ends. On failure the test logs pod states, the Redis endpoints, the owners of each block in the index, and the router's `KVCacheAware`, Redis and error log lines.

### 1.2 Thresholds

| Quantity | Threshold | Why |
|---|---|---|
| hit share | all 50 requests in the access log (waited for, up to 30 s), and ≥ 45 of them on the warmed pod | the existing `TestSchedulerPluginKVCacheAware` requires the same 0.9 share; requiring every request to be logged means the share cannot be computed over a partial log |
| outage attempts | every request answered on its first HTTP attempt | the shared request helper retries a failed request after 1 s, so status 200 and a total under 2 s would also pass a request whose first attempt failed |
| outage latency | max < 2 s over 20 requests | the unpatched router reaches 3.6–4.6 s; a refused connection takes milliseconds |
| outage errors | counter increase ≥ 20 | one `stage="redis"` error per request |

**Why recovery is checked before routing.** A request whose Redis lookup fails is routed without the cache hint. Its pod then reports the prompt's blocks too, and the resulting tie spreads later requests. So one failed lookup right after Redis returns can pull a hit check below 45/50, even though the router has recovered. This happened once in CI on a 2-vCPU runner: 43/50, with two pods owning the prompt. The test therefore checks the two properties separately. First, the lookup path recovers: a probe request passes without a new `stage="redis"` error within 60 s, and the time is logged; the unpatched router fails here at startup. The logged time is an observation, not a bound: requests before the probe succeeds may still miss the index. Second, routing follows the index: 45/50. The hit window starts on the next whole second after the probe, because pod logs are filtered by whole seconds and could otherwise count the probe's log line.

**The hit-share threshold is not a probability bound.** Without cache scoring the pods tie, and ties are not broken uniformly: `TopNPodInfos` sorts a map without a stable order. In unpatched startup runs, the warmed pod got 7, 32 and 35 of 50 requests. The threshold separates every observed case: at most 35/50 without scoring, 50/50 with it. It does not rule out a tie-break that happens to favour the warmed pod. Because the three checks warm three different pods, one biased tie-break is unlikely to pass all three.

## 2. Pitfall found while writing the test

The first version reused the upstream helper `waitForKVCacheOwnership`, which waits until the *first* block of the prompt is indexed for the warmed pod. Its recovery check then failed intermittently. Over ten runs it scored 8, 28, 14 and 7 out of 50 in four runs and 50/50 in the other six.

The ownership dump in the diagnostics showed why. The index held **one** block for the model, owned by all three pods.

- The simulator's dummy tokenizer gives a short prompt fewer than 16 tokens. With 8-token blocks, such a prompt has a single complete block.
- All the test prompts began with the words "redis outage". That single block was therefore the same for every prompt, and any pod that served any of them owned it.
- All three pods then scored 100. `least-request` broke the tie, and the requests spread.

Two changes fix this:

- **A random first token and two complete blocks per prompt.** Every block of each test prompt is then its own. The simulator holds 8 blocks of 8 tokens and returns HTTP 400 through the router for longer prompts, so prompts are kept at 16 tokens.
- **Wait for the prompt's last block.** `warmUntilIndexed` waits until the *last* complete block is indexed for the warmed pod. Each attempt sends a new prompt, because re-sending a prompt whose blocks the engine already holds produces no new `BlockStored` event.

After the change, recovery was 50/50 in every run.

The same blind spot applies to `waitForKVCacheOwnership` in upstream tests. It is harmless there because those prompts do not share a first block, but it would pass for any prompt that does.

## 3. What these tests prove and what they do not

**What they prove:**
- With Redis unreachable, routing falls back to the other scorers, requests succeed, and failures are counted.
- Routing recovers without a router restart, both after an outage during traffic and after starting without Redis.
- An unresponsive Redis costs at most the lookup budget per request.

**What they do not prove:**
- That an engine really reuses its cache on the selected pod. The simulator's echo mode does no prefill; that needs vLLM on a GPU.
- Behaviour with Redis Sentinel or Cluster, or with a Redis that has persistence.
- Latency under real load. The unit test covers 64 concurrent requests against one silent listener; the e2e test sends requests one at a time. The 2 s e2e bound is a regression guard, not a performance target, and neither test shows that every production request finishes its Redis lookup within 250 ms.
- The sidecar's own retry behaviour, which is [volcano-sh/kthena#1620](https://github.com/volcano-sh/kthena/pull/1620)'s area.
