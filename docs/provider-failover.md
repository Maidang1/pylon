# Same-model provider failover

A backup receives the current request, including instructions, conversation, attachments and prior tool results. Only list services you trust with that data. Use [provider login](provider-login.md) to save each backup with its own endpoint, credential and explicit model ID. Select your primary again after login. Add the following section to `$PYLON_HOME/config.json` alongside existing settings.

```json
{
  "retry": {
    "failover": {
      "enabled": true,
      "profiles": ["west", "east"],
      "maxRetries": 3,
      "baseDelayMs": 1000,
      "maxDelayMs": 30000
    }
  }
}
```

The main model step checks these settings after a transient failure. Each listed profile must have a valid saved login with a model ID matching the actual request exactly, including model overrides. Missing, expired, duplicate and mismatched routes are skipped. Backup selection never refreshes a token, reads a workspace setting, forwards the primary key or changes the active login. A switch rebuilds the request in the backup protocol using portable history. Private reasoning blocks stay with the original endpoint. The next step starts on the primary.

- Failover defaults to **off**. With no eligible backup the normal three-attempt policy applies. Disabling automatic retries also disables switching and quota parking.
- Each eligible route gets its first attempt plus `maxRetries` local retries. Zero switches immediately. Delays double from `baseDelayMs` with up to 20% jitter and a `maxDelayMs` ceiling. Server delays take precedence over shorter local backoff. The entire request has at most eight additional attempts, including switches. Interrupt cancels both waiting and streaming.
- A real HTTP 429 with a server delay above 10 seconds skips local retries and tries the next eligible route. Only a final qualifying 429 can trigger quota parking. `Retry-After-Ms` takes precedence over `Retry-After` seconds or an HTTP date. The original delay reaches the session's `retry.provider.waitForUsage` policy. An ordinary failure does not inherit an earlier reset.
- Authentication, payment, invalid input, context overflow, filters and unsupported tools stop replay. A router's ordinary 404 can switch with an active chain. Once tool output starts streaming from the model, a failure cannot replay the step. Completed earlier tools stay in history. Failed attempts with reported usage are charged once each, and successful usage is attributed to the serving endpoint.
- A Google video request stays on Google. Hosted search excludes Chat and Anthropic backups because Chat lacks hosted search here and a paused Anthropic search requires an endpoint-specific continuation.

The retry limits and route ordering follow Prime Agent `35ca7fa` in `crates/pa-core/src/session_engine/{provider_failover,provider_retry}.rs`. Pylon requires explicit opt-in and a list of saved profiles. See `tests/provider_failover.test.ts` for loopback daemon coverage.
