# Provider login

Use `pylon-agent auth list` to see the provider IDs known to this Pylon home. The five built-in protocols are `responses`, `anthropic`, [`chat_completions`](chat-completions.md), [`google`](gemini.md) and [`bedrock`](bedrock.md). For cloud gateways see [Azure OpenAI and Vertex AI](azure-vertex.md), [Mistral](mistral.md), [Codex Responses over HTTP](codex-responses.md) and [Bedrock signing and discovery](bedrock-auth.md). Use the [model picker](model-picker.md) to switch configured profiles in a session. A named profile can target any compatible endpoint. The client does not read other applications' credentials.

## Choose a login

| CLI | TUI | Effect |
| --- | --- | --- |
| `login`, `auth list`, `auth status [ID]` | `/login list`, `/login status` | Show source, status, selection and available flows |
| `login ID --api-key-stdin` | `/login` or `/config` | CLI saves a named key from a pipe. The bare slash command still opens the original masked API Config editor. |
| `login ID --device` | `/login ID device` | Display a verification URL and user code, then poll for authorization |
| `login ID --oauth` | `/login ID oauth` | Display an authorization URL and wait for a loopback PKCE callback |
| `auth refresh [ID]` | `/login refresh [ID]` | Refresh a stored OAuth credential |
| `auth use ID` | `/provider ID` | Select a saved provider for subsequent model requests |
| `auth use config` | `/provider config` | Return to API Config without deleting saved logins |
| `logout [ID]` | `/logout [ID]` | Delete the named or currently selected local credential |

`/login cancel` cancels an interactive login. `/logout list` shows saved logins only. When no managed login is selected, bare `/logout` retains the original API Config key clearing behavior. CLI logout requires a stored credential. It cannot unset an environment variable or revoke a provider's remote session.

CLI commands accept `--json`. Status and list return arrays. Each row identifies the provider, wire protocol, selection, source (`stored`, `config`, `environment`, `none`), credential type, status, refresh capability and optional `expires` in Unix milliseconds. The device and browser flags indicate configured endpoints or discovery through an issuer. Changes return `{"action":"login","id":"team"}` or the corresponding action. Progress goes to stderr. A failure exits nonzero. Status is a local inspection, not a live validity check.

## Register a public client

Create `$PYLON_HOME/providers.json` (default `~/.pylon/providers.json`). Replace the illustrative values with your provider's endpoints and a public client ID you control. Do not put secrets in this file.

```json
{
  "team": {
    "provider": "responses",
    "base_url": "https://models.example.org/v1",
    "model": "team-model",
    "client_id": "your-registered-public-client",
    "scope": "inference offline_access",
    "device_authorization_endpoint": "https://accounts.example.org/device",
    "authorization_endpoint": "https://accounts.example.org/authorize",
    "token_endpoint": "https://accounts.example.org/token"
  }
}
```

For API keys, only `provider` and `base_url` are required. For OAuth, configure a token endpoint and one or both login endpoints. Alternatively supply `issuer` for OAuth authorization server metadata discovery. Pylon checks the returned issuer. Explicit endpoints take precedence. Optional `resource` is sent at authorization. Without a flow flag Pylon prefers device login, then browser login.

Browser login uses a random state, PKCE S256 and a listener bound to `127.0.0.1`. Register `http://127.0.0.1:<port>/callback` with your provider. The OS chooses the port unless the profile sets `redirect_port`. Open the printed URL yourself. Device login respects the polling interval, `authorization_pending`, `slow_down`, denial and expiry. Endpoints must use HTTPS or loopback HTTP. The Python 3 standard-library helper is embedded in the native binary. It sends no client secret and follows no token endpoint redirects.

## Selecting a model

`/model` opens the model list. `/model ID` selects a model directly. A managed login or a launch override scopes model, reasoning and tier changes to the running client and its attached chat. Changing providers in that client drops the previous per-launch key. An ordinary startup uses the settings saved by `/config`. A command line such as `--provider team --model reviewer` also scopes model-prompt matching and `rlm.find_models` to `team/reviewer`. Child sessions check the provider ID when they resume.

## Use and storage

Successful login selects the profile. To override only one invocation, run `pylon-agent --provider team --model team-model exec "Summarize this project"`. The daemon checks credentials when preparing model calls and model discovery. Explicit launch model and key values win. An explicit key uses the native protocol's API-key header. OAuth uses Bearer authentication. API Config and environment settings remain separate. Switch back with `auth use config` to use edits from the original API Config panel.

`provider-auth.json` in the Pylon home is a plaintext owner-only file (0600), atomically replaced under a local lock. Each grant binds its model URL, protocol and model at login. OAuth grants also retain the registered client ID and token endpoint for refresh. Log in again after changing a profile's endpoints. Expired credentials refresh on demand and rotated refresh tokens replace older ones. Failed refresh prevents the model request. Opt-in [same-model failover](provider-failover.md) can switch profiles on eligible temporary failures. A rejected credential alone cannot trigger failover. A credential without an expiry requires explicit refresh or a new login after rejection.

## Compatibility limits

The reference is [Prime 35ca7fa's provider catalog](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-cli/src/provider_login.rs) and its Codex, Prime Inference and subscription login modules. This implementation supports user-registered public clients and compatible inference endpoints. [Codex Responses](codex-responses.md) requires an explicit OAuth transport for account-specific headers and rejects API-key overrides. Pylon does not bundle another product's client IDs, identify as Claude Code, exchange GitHub tokens for Copilot tokens, or import Prime CLI teams and browser keys. Do not assume a subscription grants access to a standard inference API. Tests in `tests/provider_login.test.ts` exercise loopback OAuth and inference servers, a dedicated daemon and the native terminal. No live provider or official subscription was tested.
