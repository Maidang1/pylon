# Codex Responses over WebSocket and HTTP

Use a named [OAuth profile](provider-login.md) for an endpoint that authorizes your own public client and accepts the Codex Responses protocol. The profile must have `provider` set to `responses` and `transport` set to `codex`. A model name or a URL ending in `/codex` alone leaves ordinary Responses behavior unchanged.

## Configure and authorize

Register your client with the authorization server first. For browser login, register `http://127.0.0.1:8901/callback` if you use the example port. Replace the example URLs, client ID, scopes and model in `$PYLON_HOME/providers.json` with the values authorized by your provider. Keep tokens and client secrets out of the profile.

```json
{
  "work-codex": {
    "provider": "responses",
    "transport": "codex",
    "base_url": "https://gateway.example.org/backend-api",
    "model": "your-model",
    "client_id": "your-registered-public-client-id",
    "authorization_endpoint": "https://accounts.example.org/authorize",
    "token_endpoint": "https://accounts.example.org/token",
    "scope": "inference offline_access",
    "redirect_port": 8901
  }
}
```

```sh
pylon-agent login work-codex --oauth
pylon-agent --provider work-codex exec "Summarize this project"
pylon-agent auth refresh work-codex
pylon-agent logout work-codex
```

Open the printed URL and approve the requested access. Browser login uses PKCE. A provider supporting device authorization can supply `device_authorization_endpoint` for `login work-codex --device`. Pylon ships no Codex OAuth client ID and reads no other application's login. An existing subscription alone does not establish that your client has access.

Login and refresh require a Bearer access token with the JWT claim `https://api.openai.com/auth` containing a nonempty `chatgpt_account_id`. Pylon reads it for routing. The server authenticates the token. A missing or invalid claim fails before replacing the saved grant in `provider-auth.json`. Login stores the resolved endpoint and transport alongside the grant. Log in again to change the endpoint. API-key login and per-request key substitution are unsupported for this transport.

## Request behavior

- Pylon appends `/codex/responses` to the configured prefix and accepts an existing `/codex` or `/codex/responses` suffix. Omitting the base selects `https://chatgpt.com/backend-api`. Set it explicitly for your own gateway. HTTP is restricted to loopback.
- Inference defaults to WebSocket with `OpenAI-Beta: responses_websockets=2026-02-06`. HTTP POST with SSE uses `OpenAI-Beta: responses=experimental`. Both use Bearer authorization and `chatgpt-account-id`. The user agent and originator identify Pylon. A session supplies the same ID for `session_id`, `x-client-request-id` and `prompt_cache_key`. WebSocket calls without a session use a fresh request identifier and omit the cache key.
- The body requests streaming, disabled storage, encrypted reasoning, low text verbosity and automatic parallel tool selection. JSON schema output shares the same `text` object. GPT-6.2 models receive guidance in a leading developer message. Other models use `instructions`. For Astra and Sol on the ChatGPT backend, Pylon omits an unsupported reasoning effort of `none`.
- Both `response.done` and `response.completed` can complete a turn. An incomplete response or a stream cut short before a terminal event fails without running pending tool calls. Reported usage is retained on provider failures.
- For HTTP 429, Pylon uses the longer delay from the retry header and `error.resets_at` (Unix seconds). The existing retry policy can switch to an explicitly configured same-model backup or schedule a quota retry. Only a Codex route receives the account and session headers.

See [streaming preferences](transport-worker.md) for `set_transport`, connection reuse and fallback. Specify a model the endpoint accepts. The loopback tests in `tests/codex_responses.test.ts` and `tests/transport_worker.test.ts` exercise local authorization, HTTP and WebSocket servers, the native CLI and daemon. They require no live subscription.

The reference is Prime Agent `35ca7fa`, under `crates/pa-ai/src/providers/openai_codex_responses/` (`request.rs`, `mod.rs`, `errors.rs` and `session.rs`) and `crates/pa-ai/src/oauth/openai_codex.rs`.
