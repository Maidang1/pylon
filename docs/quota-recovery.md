# Resuming after a provider quota reset

When the last provider returns HTTP 429 with a Retry-After value above the 10-second quick retry limit, the daemon can release the current turn and resume later. A response without a reset time follows the regular retry policy. A stream that started tool activity cannot trigger a new attempt through this path.

The current request ends unsuccessfully. A scheduled wake is a later turn. It receives the existing conversation with a short resume marker. Completed tools stay in history. The daemon checks the current turn, profile, base URL and model before waking. Changing the conversation or model cancels a stale wake. The pending state lives in `long-tasks.json` with the session's schedules and survives daemon restart. No credential is saved with the wake.

- `/schedule list` shows the one-shot job labeled `quota-resume`. Remove it with `/schedule remove ID`.
- `/goal pause` stops a waiting goal. Its existing turn, time, token and quality gate limits continue to apply during automatic recovery.
- An interrupt cancels a pending automatic wake. Separate recurring jobs keep their own schedules.
- A child, temporary session, Factory worker, notification, structured output, hosted search or gated autonomous turn cannot create this wake. Offline and per-launch API key overrides also disable it.

## Settings

Merge these defaults into `$PYLON_HOME/config.json`. Set `pauseUntilReset` to `false` to return a long quota error immediately without creating a wake.

```json
{
  "retry": {
    "provider": {
      "waitForUsage": {
        "pauseUntilReset": true,
        "maxPauseMs": 86400000,
        "maxParks": 8
      }
    }
  }
}
```

The daemon adds a 30-second grace period to the reported reset. Each wait is capped at the configured maximum and at seven days. `maxParks` bounds consecutive wakes for one interruption. A fresh user task starts a new episode.

The reference is [Prime Agent's quota park policy](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/session_engine/provider_park.rs). Pylon uses its existing scheduler and a local task record. [Loopback tests](../tests/quota_park.test.ts) exercise restart, cancellation, model changes, retry limits and user gates.
