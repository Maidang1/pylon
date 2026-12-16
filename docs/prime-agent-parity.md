# Prime Agent and local Pylon workflows

On 2026-12-14 we compared [Prime Agent at 35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/tree/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618) with Pylon `264d773`. The table describes changes on top of that Pylon revision. We traced the Python calls into the daemon and exercised the native terminal with a local provider fixture. The site links the reviewed items to this Prime revision. Its older entries retain their original source links.

| Prime source | What Pylon already had | What changes for local work |
| --- | --- | --- |
| [Effort levels][effort] and [prompt construction][prompt] | Recursion depth, model reasoning effort and per-child contracts | [`--subagent-effort`](subagent-effort.md) guides when to delegate. Each generation steps down one level. This keeps a parallel review from automatically multiplying at every depth. |
| [Batch submission][spawn], [collection][collect] and [host wait][host] | `spawn`, `wait`, whole-batch `gather` and snapshots | [`spawn_many` and `wait_any`](agent-delegation.md#processing-results-as-children-finish) let a parent check early failures while slower workers continue. Child usage comes from the provider. A parent waiting on descendants yields its slot. |
| [Board SDK][sdk] and [board state][board] | Direct messages and declared write scopes | A root and its descendants can publish a shared finding, claim an item and record independent opinions. The TUI and CLI read the same snapshot without starting a model request. |
| [Inbox filters][inbox] and [inbox store][store] | A root could drain its entire in-memory queue | [Count or selectively drain](agent-delegation.md) unread child messages across restarts, keeping other reports for later. |
| [Graph validation][graph] and [item expansion][factory] | A fixed local agent DAG with joins, typed ports and budgets | [`foreach`](local-factory.md) can start a review for each file returned by an earlier step. The report distinguishes omitted items from reviewed items. |
| [Heartbeat options][cron] and [daemon dispatch][jobs] | An interval schedule waited until the session was idle | [`--steer` or `--follow-up`](heartbeat.md) lets a build reminder reach a long model turn or wait for the next one. Existing schedules keep their behavior. |
| [Board mentions][board] | The scheduler could resume a child by direct message | [Mention a worker](agent-delegation.md#notifying-a-worker-from-the-board) with `@name`. The receipt tells you whether the worker was restarted, queued or unreachable. |
| [Depth settings][depth] | A root could limit its descendants | `/rlm-max-depth 3 --global` also saves a default in `config.json`. An explicit session limit still takes priority. |
| [Empty reply recovery][retry] and [output limits][limits] | Transport retries and context overflow recovery | [Retry an empty step](harness-workflows.md#empty-replies-and-output-limits) up to three times, keeping earlier tool results. A truncated step cannot execute partial tool calls or publish a successful answer. |
| [First prompt][new] and [command registry][commands] | Open a fresh session and rename separately | `/new --name "Parser audit" -- Check empty inputs` sends the prompt only after that root is attached and renamed. A leading `!` in the prompt stays literal. |
| [Context and speed][commands] | Session totals and a single speed reading | `/speed on` shows last and time-weighted average output rates. `/context` shows per-child input and output usage and sums the tree when all counts are available. |
| [Heartbeat catalog][catalog] | Per-session schedules | `/heartbeats` finds and manages jobs owned by other sessions without switching the active workspace. |
| [Machine library][library] and [Factory view][view] | A CLI validator and foreground execution by path | [Find a machine](local-factory.md) by name, inspect the plan and launch a fresh driver from `/factory`. Reopening that session restores the final report. |

## Terminal coverage

The [Prime registry][commands] has 41 built-in slash commands. All 41 have a name or alias in the [Pylon dispatcher](../zig/clients/tui/state/state_commands.zig). The [command index](../site/src/pages/parity-commands.ts) also maps the 42 CLI paths and 43 top-level flags from the [same revision](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-cli/src/command_registry.rs). These counts cover entry points. The [comparison page](../site/src/pages/Parity.tsx) records the behavior and remaining differences for each feature. All 16 upstream skill names have local guides, alongside Pylon's `review-evidence`.

| Task | What to try |
| --- | --- |
| Change branches or reopen a Prime transcript | [Switch or edit a turn in place](branch-switching.md) with `/tree`. [Label, fold or search history](tree-browser.md) without a model call. [Resume a file](session-import.md) with `/resume 'saved chat.jsonl'`. |
| Inspect what the model gets | [Launch options](launch-options.md) include model-specific instructions, resource switches and `prompt --json`. Check `/context` for [cache use and cost estimates](usage-costs.md). |
| Select a model | [Picker and cycling](model-picker.md), [Responses, Messages and managed logins](provider-login.md), [Chat Completions](chat-completions.md), [Gemini](gemini.md), [Bedrock](bedrock.md), [Azure and Vertex](azure-vertex.md), [Mistral](mistral.md), [Codex Responses](codex-responses.md), [model routing](model-routing.md), [failover](provider-failover.md) and [quota recovery](quota-recovery.md) |
| Configure the terminal | [Edit or reorder a pending message](queued-messages.md), [stash a draft or use an external editor](prompt-editor.md). [Keybindings and themes](terminal-bindings.md) reload with `/reload`. [Paste an image or sample a recording](media-attachments.md) into the same draft. |
| Delegate, observe or continue | [Browse and reply to sessions](session-browser.md), [worker messages](agent-messaging.md), [session controls](session-controls.md), [persistent shells](shell-sdk.md), [side questions](side-questions.md), [harness refinements](refine.md) and [autonomous gates](autonomous.md) share the daemon's session and policy. |
| Run a machine | [Find, import or compile](factory-library.md) a machine. [Run a graph](local-factory.md), [manage background work](factory-runs.md) or inspect the [runtime API](factory-runtime.md). |
| Connect tools and clients | [Packages and plugins](packages.md), [MCP registration](mcp-registration.md), [tool discovery](mcp-discovery.md), [Prime RPC](rpc-compatibility.md), [RPC model catalog](rpc-model-catalog.md), [provider login](provider-login.md), [A2A](a2a.md) and [search and artifacts](artifacts-search.md) use local settings. |
| Diagnose and update | [Inspect services](host-management.md), `/logs`, [`/traces preview`][traces], [consent and delivery](telemetry.md), [`/update` and `/nightly`](updates.md). |

### Registry comparison

| Prime registry | Mapped in Pylon | Supported as described | Partial |
| --- | ---: | ---: | ---: |
| Slash commands | 41 | 33 | 8 |
| CLI paths | 42 | 37 | 5 |
| Top-level options | 43 | 40 | 3 |
| Total | 126 | 110 | 16 |

Each row in the [command index](../site/src/pages/parity-commands.ts) describes one operation and links to its implementation. For example, `/import` defaults to the active path and can select a different one, but it cannot reproduce a live foreign Python process. These counts exclude daemon protocol variants and internal worker operations. A matching command name alone does not establish equivalent behavior.

Three terminal commands now implement their pinned registry descriptions. [Effort selection](model-picker.md) has a searchable picker, [side questions](side-questions.md) keep replies and follow-ups out of the main conversation, and [heartbeat controls](heartbeat.md) can inspect, replace, pause, resume and clear the current job. The tests exercise [model choices](../tests/model_settings.test.ts), [the side editor](../tests/side_terminal.test.ts) and [scheduler ownership](../tests/heartbeat_controls.test.ts). Model entitlement, external plugin sources and hosted account features still depend on the configured provider.

### Worker requests

The [worker dispatch table](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/worker/commands.rs#L37-L167) contains **104** distinct request names. The [local dispatcher](../zig/clients/rpc/prime.zig) and [daemon modules](../zig/clients/rpc/daemon.zig) route **104** of them through `rpc --prime --daemon`. The [searchable worker index](../site/src/pages/parity-worker.ts) links each name to the exact Prime dispatch line and its local RPC module. The index currently rates **38** requests as supported for the described operation and **66** as partial. A partial rating flags a difference in identity, persistence, available fields, delivery or provider behavior. The ratings are a source and behavior review. Passing a test or finding a dispatch arm alone does not establish protocol equivalence. The [RPC guide](rpc-compatibility.md) and the following tests describe the local semantics and remaining limits.

| Prime worker requests | What the local implementation does | Verification |
| --- | --- | --- |
| `create`, `attach`, `detach` | [Open a root](lifecycle-worker.md) with a launch profile, temporary store or separate journal directory. Protocol 7 clients can negotiate a windowed, chunked or slim snapshot and check a reconnect cursor. Connection tokens and owners are local to the controller. | [Attachment](../tests/attach_worker.test.ts), [launch](../tests/create_config_worker.test.ts), [paging](../tests/transcript_worker.test.ts) |
| `kill`, `shutdown`, `update_snapshot` | [Manage a selected worker](lifecycle-worker.md#stopping-work) while leaving other roots online. Pending local input is checkpointed under the session artifacts and recovered parked. | [Lifecycle](../tests/lifecycle_worker.test.ts) |
| `worker_deliver_message` | [Deliver an inbox notice](delivery-worker.md) with a durable receipt and a wake on the selected root. | [Delivery and crash recovery](../tests/delivery_worker.test.ts) |
| `set_mcp_static_token`, `remove_mcp_connection`, `replace_acp_mcp_servers` | [Verify a token on a trusted user HTTP endpoint](connections-worker.md), revoke credentials, or replace a session-scoped ACP registry. | [MCP connections](../tests/connections_worker.test.ts) |
| `append_custom_message`, `restore_next_turn`, `mark_anthropic_warning_shown` | [Journal custom context](custom-worker.md), stage a one-shot prefix or remember the warning marker. Daemon-owned notice types are reserved. | [Custom messages](../tests/custom_worker.test.ts) |
| `delete_saved_session` | [Remove a saved root](deletion-worker.md) by exact path and check its descendants. Loaded roots remain protected. | [Deletion](../tests/deletion_worker.test.ts) |
| `get_semantic_edges` | [Read recorded request relationships](edges-worker.md) for continuation, compaction, spawn, return and cancellation. | [Semantic edges](../tests/edges_worker.test.ts) |
| `set_transport`, `abort_retry` | [Choose Codex SSE or WebSocket transport](transport-worker.md) and interrupt the active retry without cancelling an unrelated request. | [Transport](../tests/transport_worker.test.ts), [retry](../tests/retry_worker.test.ts) |

### Host and controller workflows

| Goal | Local implementation and verification |
| --- | --- |
| Load a Python skill with its own imports | [Use the live kernel's host connection](session-controls.md#calling-pylon-from-an-imported-skill) for `from rlm import host_request, host_request_sync, emit`. The [host bridge test](../tests/rlm_host_bridge.test.ts) runs the module and collects a real child result. |
| Reply to a nested worker | Select a child in the [session browser](session-browser.md) and press Space. Pylon checks its ancestry and restores the original owner before delivering the message. [Terminal tests](../tests/e2e_daemon.test.ts) also exercise busy drafts, image edits and interruption. |
| Choose an import path | [Preview a branch](session-import.md) with `/import --list-branches FILE` or import the tree with `/import --all-branches FILE`. [Path tests](../tests/session_import.test.ts) and [tree tests](../tests/prime_branches.test.ts) cover labels, navigation, reopening and source integrity. |
| Drive a branch change from a controller | [Inspect the tree and request a summary](tree_rpc.md), or cancel before changing branches. [Tests](../tests/tree_rpc.test.ts) check a blocked request, response IDs and the next model call. |
| Coordinate controllers | [Pause or release input](rpc-compatibility.md#holding-and-cancelling-input) and cancel a queued or running admission. [Tests](../tests/rpc_admission.test.ts) exercise competing clients, abort, resume and durable goal retirement. |
| Wait for work from a script | [Wait for a turn](rpc-compatibility.md#waiting-for-a-turn) or interrupt and send queued work. [Tests](../tests/rpc_session_controls.test.ts) check streaming, timeouts, child activity, gate results, errors and closed stdin. |
| Monitor a long Bash job | Use `/shells` or press `b` in `/tasks`. [The same kernel lookup](kernel-bash-rpc.md) works while a cell is running. [Terminal checks](../tests/kernel_shells_tui.test.ts) cover output selection and confirmation. [Daemon checks](../tests/kernel_bash_rpc.test.ts) exercise real processes. |
| Restore pending inputs | [Recover text, images, custom turns and scheduled rows](restore-actions-rpc.md) in a controller. [Tests](../tests/restore_actions_rpc.test.ts) check that a rejected snapshot leaves both queues intact. |
| Inspect a machine from a controller | [Factory activity](factory-activity-rpc.md) runs registered specs, exposes driver reports and templates, and can watch, stop or resume owned work. [Tests](../tests/factory_activity_rpc.test.ts) verify opt-in and separate the runs of two different owners. |
| Inspect live settings, prompts and usage | [Context](stats_rpc.md), [resources](resources_rpc.md) and [child controls](rpc-compatibility.md#child-lifecycle-and-settings) are available in `rpc --prime --daemon`. Pylon queries the selected local daemon. |
| Open a model picker without waiting for remote providers | [Background discovery](rpc-model-catalog.md) coalesces requests and notifies the controller only when visible results change. [Tests](../tests/rpc_model_catalog.test.ts) delay the HTTP server and verify provider credential isolation. |

## Coordinate a review

In a Pylon Python cell, a worker can claim a file, publish its finding and release the claim. Another worker competing for the same live claim sees `acquired=False` and the current holder. Only the holder can renew or release it.

```python
key = "review:parser.py"
lease = await rlm.board.claim(key, ttl_s=300, note="checking empty input")
if lease["acquired"]:
    try:
        # Replace this sample finding with the result of the review.
        await rlm.board.post("findings", "No empty-input test", key=key,
                             metadata={"file": "parser.py"})
    finally:
        await rlm.board.release(key)
```

A post without a key appends a new note. Reusing the same topic and key replaces the note, assigns a new sequence number and keeps earlier metadata unless you supply a replacement object. The board keeps the most recent 2,000 posts. Each text field and metadata object can use up to 16 KiB. Posts are reference material. Claims coordinate volunteers and expire after the requested time, even if the holder disconnects. Use [`owned_paths` and `verify`](agent-delegation.md) to restrict SDK writes and check a worker's result.

```python
page = await rlm.board.read("findings", since_seq=0, limit=50)
for post in page["posts"]:
    print(post["seq"], post["author"], post["message"])
await rlm.board.vote("add-test", "yes", rationale="Cover the empty case")
print(await rlm.board.tally("add-test", quorum=2))
```

Read returns matching posts in ascending sequence order, strictly after `since_seq`. The default limit is 100 and the maximum is 500. Continue from the last returned post on a full page. `latest_seq` covers the entire board and can be ahead of that page. Each session has one vote per proposal and may revise it. Check `quorum_met` when a quorum is requested. A tie or an empty poll has no leader. Votes never authorize a tool action.

Use `/board findings` in the TUI or run the following command against a saved session.

```sh
pylon-agent session board latest findings --json
```

Omit the topic to see every topic. Both clients show up to 20 recent matching posts, plus all live claims and proposal summaries. Reading the board leaves the inbox untouched. Use `await rlm.inbox.count()` for unread counts and `await rlm.inbox.read(sender="reviewer")` to consume just that child's reports.

## Persistence and boundaries

A saved root owns `session-artifacts/<root-id>/swarm-board.json` and `inbox.json` under `PYLON_HOME`. The daemon serializes updates and replaces each file atomically. Resuming the root sees them after a daemon restart. Rewinding a conversation does not rewind these shared files. An independent root starts empty. `exec --ephemeral` uses private temporary storage.

Mentions can wake saved direct children or siblings. Reopening a post does not replay it. Use `rlm.agents(include_external=True)` and `rlm.send("session:ID", ...)` to reach another root in the workspace. A saved root [checkpoints queued prompts](queued-messages.md) and asks for explicit resumption after restart. Check the [message contract](agent-messaging.md) for delivery and receipt semantics.

## Remaining differences

- Pylon runs a local Zig daemon and persistent Python kernels. Resource roots, journals, snapshots and run checkpoints use Pylon formats. Prime JSONL import follows the selected path by default. The optional v2/v3 tree import converts mappable branches and labels to local IDs. Export follows the current path. A new kernel starts without foreign Python state or file checkpoints.
- All five adapters support images. Gemini accepts native MP4 and WebM clips with audio. Other adapters receive sampled stills through ffmpeg. The Bedrock, Vertex and Azure transports were exercised against local fixtures. Credential discovery and cloud account behavior still differ. OAuth and billing depend on the configured provider. Missing prices are displayed as unknown.
- Hosted features use explicit user configuration. A local catalog, a test receiver or a compatible token endpoint does not establish production interoperability with Prime accounts, hosting or a specific subscription.
- Pylon keeps its own key map, approval UI and local worker scheduler. Its native RPC handles interactive questions and approvals. The Prime bridge rejects interactive approvals and cancels questions. Attachment tokens and input holds are scoped to one controller. Like Prime, `pylond` is a supervisor with worker processes and restarts a crashed worker with backoff, but each worker serves a root session together with its subagents, and a restarted supervisor does not adopt running workers. See [worker processes](worker-process-design.md).
- [Action recovery](restore-actions-rpc.md) preserves priority, visibility, direct delivery, keys and primary custom messages. Extra delivery records, pre-accepted turns and foreign scheduler ownership cannot be recovered. [One-shot context](custom-worker.md) has its own input path. [Image replay](rpc-image-replay.md) reads private attachments for opted-in clients. Old count-only logs, removed attachments and copies without their artifacts cannot recover the original bytes.
- [Factory runs](local-factory.md) support multiple joins, file outputs and a missing-output repair on the same child. Both converters reject multi-join targets and guarded transitions that `machine.toml` cannot express. These restrictions match the [Prime converter](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-factory/src/convert.rs). The [controller overview](factory-activity-rpc.md) is scoped to the workspace. Some named worker definitions still depend on live harness resolution.
- [MCP credentials](connections-worker.md) require trusted local registrations. OAuth verification used a local callback. The [plugin panel](hooks-and-plugins.md) manages local, Git, npm and marketplace sources. Bulk upgrades and forced replacement still use the CLI. The [panel test](../tests/plugin_panel_remote.test.ts) uses local repositories and a loopback npm endpoint.
- Depth is a per-chat setting. A new child inherits its parent's current limit. Pylon rejects values above the effective unsigned 32-bit range. The default is 2. A depth change does not raise parallelism.
- Model discovery uses per-connection snapshots. Codex OAuth supports SSE and WebSocket streaming. The transport tests use a loopback server. Mistral requests use the session affinity header on Mistral routes only.

## Verification

Set `PRIME_AGENT_SOURCE` to a checkout of the pinned revision to enable the [upstream Factory scenarios](../python/tests/test_factory_library.py) and site source checks. The Factory tests run the original `builder`, `review-sweep` and `pr-manager` definitions with fixed child replies. They check fan-out ordering, guarded re-entry, a resident monitor and whether directory conversion preserves the graph.

After `bun run build:zig`, the following suites exercise the native clients, daemon and kernels with local model fixtures.

```sh
bun run test:zig
bun run test:cli
bun run test:tui
bun run test:py
bun run typecheck
PYLON_BROWSER_SMOKE=1 bun test
(cd site && npm run build && npm test)
```

To verify the names and anchors against the upstream source, set `PRIME_AGENT_SOURCE` to the absolute path of a local checkout of `35ca7fa` when running `npm test` in `site`. The [index test](../site/tests/parity.mjs) compares the dispatch order and every request line, including shared match arms. It reads the supplied checkout offline.

[traces]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-tui/src/session_ui/share.rs#L89-L171
[depth]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-tui/src/session_ui/settings.rs#L778-L855
[retry]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/session_engine/provider_retry.rs#L155-L193
[limits]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/CHANGELOG.md#L46-L59
[new]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-tui/src/session_ui/commands.rs#L125-L166
[commands]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-types/src/slash_commands.rs#L42-L83
[catalog]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/scheduling_catalog.rs#L444-L663
[library]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-factory/src/library.rs
[view]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-tui/src/factory_view.rs
[effort]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-types/src/ai/subagent_effort.rs#L10-L46
[prompt]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/prompts/system_prompt.rs#L320
[spawn]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/prime-agent-runtime/src/rlm/__init__.py#L377-L459
[collect]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/prime-agent-runtime/src/rlm/__init__.py#L686-L727
[host]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/rlm_children/host.rs#L757-L883
[sdk]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/prime-agent-runtime/src/rlm/board.py#L36-L163
[board]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/session_engine/swarm_board.rs#L731-L1088
[inbox]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/prime-agent-runtime/src/rlm/__init__.py#L801-L875
[store]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/session_engine/inbox.rs#L500-L545
[graph]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-factory/src/graph.rs#L142-L165
[factory]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/prime-agent-runtime/src/rlm/factory.py#L4520-L4722
[cron]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/cron/mod.rs#L282-L350
[jobs]: https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/scheduled_jobs.rs#L113-L252
