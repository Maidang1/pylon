# Private artifacts and independent web search

The Python REPL preloads `artifact` and `websearch`. Neither service has a default endpoint. Importing the SDK, starting a kernel or opening a skill makes no service request. The host contacts only the service selected by an explicit call after Pylon checks its permission policy.

## Configure the host

Add the sections you need to your existing `$PYLON_HOME/config.json` and restrict that file to your account. This example uses placeholders and a local test server. The search URL is a complete provider endpoint. The artifact URL is the base of a Hugging Face Hub compatible service.

```json
{
  "websearch": {
    "provider": "serper",
    "endpoint": "http://127.0.0.1:8787/search",
    "api_key": "replace-with-search-key",
    "timeout": 45,
    "num_results": 5
  },
  "artifact": {
    "endpoint": "http://127.0.0.1:8787/hub",
    "token": "replace-with-private-host-token",
    "namespace": "team",
    "max_mb": 100
  }
}
```

Use HTTPS outside loopback. URLs containing credentials, queries or fragments are rejected. Project settings, arguments and model API keys cannot select a destination or supply authentication. The helper uses a dedicated credential, disables proxies and redirects and discards HTTP error bodies. Keep secrets out of Python cells. These settings are plaintext files under the local user's control. The same user's full-access code can read those files.

The Zig host uses the existing tool hooks and external execution gate. In ask and auto-edit modes, review the service, operation and arguments. Plan mode blocks the call. Auto mode uses the reviewer and full access allows it. `PYLON_OFFLINE=1` or `PI_OFFLINE=1` blocks both services in the daemon. A rejection stops the call before the helper starts. Results and program text can enter session history. Use public search terms and inspect the chosen files first.

## Search

```python
print(await websearch("Python 3.12 release notes", num_results=3, max_output=4096))
```

The independent SDK submits one query. `serper` sends a JSON POST with `q` and reads organic results, the knowledge graph and related questions. `eco` sends a GET with `query` and reads `results.web`. Both use an `X-API-Key` header. The result is formatted text with titles, URLs and snippets. `num_results` defaults to 5 and accepts 1–100, with a maximum of 10 for Eco. `timeout` accepts 1–120 seconds. `max_output` defaults to 8192 characters and accepts 1–131072. A valid empty result says so. Configuration, permission and HTTP failures raise an error.

The TUI `/search` command continues to request provider-side search on the model turn. Responses uses the `web_search` tool and Anthropic uses `web_search_20250305`. Those requests use the model provider's configuration. The independent SDK never falls back to a model call. Use `search.rg` or `search.glob` for local files.

## Manage private static Spaces

```python
print(await artifact.whoami())
print(await artifact.list(namespace="team", limit=10))
item = await artifact.publish("dist", title="Weekly dashboard")
print(item["url"], item["commit"])
```

- `whoami()` reports the account, organizations and default namespace. An explicit namespace wins, then `artifact.namespace`, then the authenticated username.
- `list()` returns a dictionary with `namespace` and `artifacts`. The limit defaults to 20 and accepts 1–100. The client filters the provider's first page to private static Spaces in that namespace before applying the limit.
- `publish(path, *, title=None, slug=None, namespace=None, private=True, update=False)` creates a private Space with a six-hex-digit suffix. It verifies private static visibility before sending file contents. The result includes `repo_id`, `url`, `slug`, `namespace`, `title`, `private`, `provider` and a commit ID. An accepted commit does not guarantee that the page has finished deploying.
- `await artifact.publish("dist", namespace="team", slug="weekly", update=True)` targets that exact sanitized slug. An update replaces files in the previous bundle and keeps the repository's Git attributes. It includes the previous commit as a precondition. A missing target is created. Public or non-static targets are refused. If a create succeeded but a commit failed, the Space may remain. Inspect the target before retrying.
- `await artifact.delete("team/weekly")` permanently deletes the named private static Space. Confirm that exact target with the user before deletion.

Use an explicit file or subdirectory inside the workspace. HTML becomes `index.html`. Images, Markdown, JSON and text get a local viewer. Directory bundles retain their relative paths. A directory without an index gets a listing. The helper generates static Space metadata in the upload and leaves the workspace unchanged. Symbolic links, parent traversal and publishing the entire workspace are refused. Common secret and configuration paths such as `.env*`, `.secrets*`, `.git`, `.pylon`, `.ssh`, `*.pem` and `*.key` are excluded. Filename filters cannot detect secrets embedded in other files.

The helper uses authenticated Hub [repository and Space operations](https://github.com/huggingface/huggingface_hub/blob/v0.36.0/src/huggingface_hub/hf_api.py) and [regular-file NDJSON commits](https://github.com/huggingface/huggingface_hub/blob/main/src/huggingface_hub/_commit_api.py). It sends bearer authentication to the configured base only. Input files have a combined limit of 100 MiB, adjustable downwards with `max_mb`. LFS uploads, public publishing and following third-party storage URLs are unsupported. The host may enforce a smaller inline limit.
