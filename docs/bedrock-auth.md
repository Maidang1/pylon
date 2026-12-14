# Bedrock authentication and model discovery

Pylon signs Bedrock requests with the credentials available to the daemon. Set the environment before starting the daemon. After rotating temporary credentials, restart the daemon with the new values. Keep request headers and credentials out of logs and session exports.

| Daemon environment | Use |
| --- | --- |
| `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` | Both must be nonempty for SigV4. |
| `AWS_SESSION_TOKEN` | Supply the matching token for temporary credentials. An empty value omits the token header. |
| `AWS_REGION` | First choice for both the endpoint and the signing scope. |
| `AWS_DEFAULT_REGION` | Fallback when `AWS_REGION` is unset or empty. The final default is `us-east-1`. |
| `AWS_ENDPOINT_URL_BEDROCK_RUNTIME` | Optional trusted runtime base. A custom gateway must expose the catalog under the same base if you want model discovery. |
| `AWS_BEARER_TOKEN_BEDROCK` | Bedrock API key. A configured bearer takes precedence over the key pair. |

`endpoint(a, env)` returns the regional base URL, for example `https://bedrock-runtime.us-east-1.amazonaws.com`. It uses the standard `amazonaws.com` suffix. For another domain or a gateway, the caller supplies the final URI and sets the matching region in the daemon environment. The signer takes the region from the credentials even when the hostname contains a region.

`Credentials.fromEnv(env)` borrows the supplied map and returns `null` if the key pair is incomplete. There is no profile lookup, credentials file access, subprocess, instance metadata request or token refresh. The transport selects bearer authentication separately.

## Discover models

Choose Bedrock in the model picker to request the regional catalog. The daemon accepts a `config.models.list` payload such as `{"provider":"bedrock","request_id":"picker-1"}`. It returns `config.models.result` with the matching `request_id` and either the model IDs or an error.

Pylon calls [ListFoundationModels](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_ListFoundationModels.html) with a bodyless `GET /foundation-models`. AWS uses [separate service endpoints](https://docs.aws.amazon.com/general/latest/gr/bedrock.html) for management and inference. In `eu-west-2`, the default URLs are

| Operation | URL |
| --- | --- |
| Model lookup | `https://bedrock.eu-west-2.amazonaws.com/foundation-models` |
| Inference | `https://bedrock-runtime.eu-west-2.amazonaws.com/model/{id}/converse-stream` |

For explicit standard AWS runtime URLs, the mapping also preserves the `-fips` variant and the `amazonaws.com.cn` suffix. This is a hostname conversion only. Check service availability in the selected region.

For a local mock, configure the daemon's `AWS_ENDPOINT_URL_BEDROCK_RUNTIME` as, for example, `http://127.0.0.1:8088/bedrock` and use synthetic credentials. Pylon preserves that gateway prefix and requests `/bedrock/foundation-models`. Use HTTPS and credentials intended for the destination when connecting to remote gateways.

The directory reads [`modelSummaries[].modelId`](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_FoundationModelSummary.html) in response order. It skips duplicate or empty IDs and entries whose metadata rules out streaming, text input or text output. Missing optional capability fields leave the entry visible. A listed foundation model may still require an inference profile or additional access. Enter a profile ID or ARN manually when needed. The lookup does not enumerate inference profiles or infer reasoning levels.

### Credentials and failures

- A [Bedrock bearer key](https://docs.aws.amazon.com/bedrock/latest/userguide/api-keys-use.html) is sent by itself. Otherwise `signList` signs the final GET using the `bedrock` service, the [SHA-256 hash of an empty payload](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html), `host`, `x-amz-date` and the optional security token. Both paths request JSON.
- The daemon grants signing credentials only to its configured runtime base or, without an override, the generated regional runtime base. The full base must match before conversion to the AWS control plane. Trailing slashes are ignored. Changing even the path in a draft drops inherited credentials. An explicitly supplied draft key applies to that lookup. Without credentials the lookup stops before sending a request.
- The lookup passes headers to curl on standard input, disables redirect following and returns errors without the provider response body. For HTTP 403, check the region, credentials and [`bedrock:ListFoundationModels` permission](https://docs.aws.amazon.com/service-authorization/latest/reference/list_bedrock.html). A user with inference access can still enter a model ID manually.

## ConverseStream transport contract

1. Serialize the JSON payload once. Build the final `POST /model/{id}/converse-stream` URI with the model ID encoded as one path segment. A gateway prefix and an explicit port are preserved. The signer rejects a missing host, a query or a fragment.
2. Call `sign(a, io, creds, uri, payload)` for each attempt with the request arena and the exact bytes to send. Keep the arena and the borrowed daemon environment alive through the request.
3. Set `Authorization` to `Signed.authorization` and `Content-Type` to `application/json`. Let Zig generate `Host` from the same URI. Pass `Signed.headers` as the extra headers once. They contain `accept: application/vnd.amazon.eventstream`, `x-amz-date` in UTC and, when supplied, `x-amz-security-token`.

The signing scope is `YYYYMMDD/{region}/bedrock/aws4_request`. The signature covers the JSON body hash, `content-type`, `host`, `x-amz-date` and the optional session token. The event-stream accept header stays outside the signature. The canonical path encodes the wire path a second time. For a model ID ending in `v1:0`, send `v1%3A0` and sign `v1%253A0`. Changing the JSON bytes, host, path or signed headers after signing invalidates the signature.

## Offline verification

Run `zig test zig/engine/llm/bedrock_auth.zig` from the repository root. The fixed-time vectors use synthetic credentials and independent Python standard-library calculations. They cover a regional catalog GET, a regional model POST and a gateway POST with a temporary token, escaped ARN, port and UTF-8 body.

After building the native daemon, run `bun test ./tests/bedrock_models.test.ts`. Set `PYLON_DAEMON_BIN` to test a separate build. The loopback server checks the actual GET signature, bearer precedence, URL changes, redirects, denied access and malformed responses. No AWS account is needed.

The reference is Prime Agent [`bedrock/auth.rs`](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-ai/src/providers/bedrock/auth.rs) at `35ca7fa`, especially `canonical_request`, `sigv4_headers_at` and `get_configured_bedrock_region`. The [ConverseStream caller](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-ai/src/providers/bedrock/mod.rs) supplies the service name and encoded model path.

Prime's [compiled fallback catalog](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-ai/src/models_generated.rs) includes Bedrock model and inference profile IDs. Pylon's live directory uses the AWS REST operation described above.
