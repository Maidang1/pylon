# Azure OpenAI Responses and Google Vertex AI

Pylon uses the Responses adapter for Azure and the Google adapter for Vertex. A named [login profile](provider-login.md) chooses the endpoint and authentication. The name passed to `--provider` is the saved profile ID.

## Set up profiles

Add entries like these to `$PYLON_HOME/providers.json` (normally `~/.pylon/providers.json`). Replace the resource, project, region and model names with your own. Keep credentials out of this file.

```json
{
  "azure-west": {
    "provider": "responses",
    "transport": "azure",
    "azure_resource_name": "my-resource",
    "azure_api_version": "v1",
    "model": "my-deployment"
  },
  "vertex-us": {
    "provider": "google",
    "transport": "vertex",
    "project": "my-project",
    "location": "us-central1",
    "model": "gemini-2.5-flash"
  }
}
```

Run the commands for the service you want. Login selects the saved profile. An explicit `--provider` selects it for a single invocation.

```sh
pylon-agent login azure-west
pylon-agent --provider azure-west model list --json
pylon-agent --provider azure-west exec "Describe the working tree"

pylon-agent login vertex-us
pylon-agent --provider vertex-us model list --json
pylon-agent --provider vertex-us exec "Summarize the tests"
```

For an API key, set the cloud-specific variable described below before login or pipe the key into `pylon-agent login PROFILE --api-key-stdin`. API-key login saves the key and resolved endpoint in the owner-only `provider-auth.json`. Log in again after changing profile settings. You can return to your regular API configuration with `pylon-agent auth use config`.

## Azure

- Login reads `AZURE_OPENAI_API_KEY`. A key uses the `api-key` header for inference and model discovery. A configured OAuth login uses Bearer authentication.
- An explicit `base_url` or `AZURE_OPENAI_BASE_URL` takes precedence over `azure_resource_name` or `AZURE_OPENAI_RESOURCE_NAME`. For Azure OpenAI and Cognitive Services hosts, a bare host or `/openai` becomes `/openai/v1`. Custom gateways keep their path.
- Pylon sends `POST <base>/responses?api-version=v1` with `store: false`. The deployment name goes in the body's `model`. Set `model` to the deployment name directly or give the daemon `AZURE_OPENAI_DEPLOYMENT_NAME_MAP` such as `gpt-5.4=west-prod,gpt-5.4-mini=west-fast`. The mapping only changes the outgoing Azure model field.
- The version comes from `azure_api_version`, an explicit `?api-version=...` on the base, `AZURE_OPENAI_API_VERSION`, or `v1`, in that order. An existing Responses profile can also use an Azure host or an explicit version query on a gateway without setting `transport`. Other query parameters are rejected for saved profiles.
- Model discovery calls `GET <base>/models?api-version=...`. A model ID in the response might differ from the deployment name. Set the deployment explicitly when the endpoint does not expose a usable list.

## Vertex

- With no configured OAuth client, login first tries `GOOGLE_CLOUD_API_KEY` and sends it as `x-goog-api-key`. Otherwise the ambient credential path uses `GOOGLE_OAUTH_ACCESS_TOKEN` or `gcloud auth print-access-token`. Login checks that source and saves its type. Subsequent online requests resolve the Bearer token in the daemon's environment. The short-lived token is never saved. Restart an already running daemon after changing its environment.
- The default route is `https://aiplatform.googleapis.com/v1/projects/PROJECT/locations/LOCATION/publishers/google/models/MODEL:streamGenerateContent?alt=sse`. The project can come from `GOOGLE_CLOUD_PROJECT` or `GCLOUD_PROJECT`, and the location from `GOOGLE_CLOUD_LOCATION`.
- For a proxy, supply `base_url` with the route prefix before `/models`. Pylon adds `/v1` if the prefix has no API version. Supplying explicit project and location fields adds the project and publisher path to that prefix. Omit those fields when the proxy already routes the request.
- Discovery uses `/v1/publishers/google/models` for a project-scoped Google publisher route and `<base>/models` for a custom prefix. It reads `publisherModels` or `models` and extracts the model IDs. Failures are reported directly. Use an explicit model ID when listing is unavailable.

## Verification

`tests/cloud_transport.test.ts` uses a native CLI and daemon, a PTY for model discovery, a loopback HTTP server and a temporary gcloud stand-in. The transport follows Prime Agent `35ca7fa` in `crates/pa-ai/src/providers/azure_openai_responses.rs`, `google_vertex.rs` and `crates/pa-ai/src/env_api_keys.rs`. Profile storage and live model discovery use Pylon's own facilities.
