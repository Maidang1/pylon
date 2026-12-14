# Pylon harness guide

Build from the repository root with `bun run build:zig`. Use `zig/zig-out/bin/pylon-agent` for a local build. Restart an older daemon before using new protocol capabilities.

## Check a task before accepting the answer

```sh
pylon-agent exec --gate "bun run typecheck" -o answer.txt "Fix the type errors"
pylon-agent exec --ephemeral "Summarize staged changes"
```

In the TUI, enter `/verify Fix the type errors --gate bun run typecheck`. RPC clients can send a shell command as `prompt.submit.gate` when the daemon advertises `turn_gate`. This is an ordinary root prompt outside plan mode. The user supplies the command. Pylon runs it in the workspace under the current permission mode. Only use a command you trust.

Each attempt has 120 seconds. A nonzero exit returns bounded diagnostics to the model for repair, with up to three checks. Timeout, cancellation and infrastructure errors stop the check. A failed turn cannot publish a new answer through `-o`. In JSONL, intermediate model messages can still be provisional. Inspect `turn.outcome.verification`, `verification_attempts` and the final turn status. Without a gate, model completion alone gives no independent evidence that tests passed.

Ephemeral execution starts a private daemon and keeps conversation history in memory. It reads user configuration, skips long-running schedules and bypasses the cross-session memory index. Changes to workspace files still persist.

## Inspect context and recover interrupted work

Use `/context` for the latest input usage and automatic threshold. Use `/compact preserve the CLI contract` for a manual summary. The automatic budget reserves model output space and estimates new inputs, including instructions, tool schema and images. Reported usage calibrates subsequent estimates. The legacy byte fields remain available for older clients.

Set overrides in the environment of the daemon before starting it. Window sizes are local model-family defaults. Use the actual deployment limits for custom endpoints.

| Variable | Purpose |
| --- | --- |
| `PYLON_CONTEXT_WINDOW` | Total window in tokens |
| `PYLON_MAX_OUTPUT_TOKENS` | Output reservation in the budget |
| `PYLON_AUTO_COMPACT_TOKENS` | Trigger capped at the usable window. The default is 90% of that window |
| `PYLON_NATIVE_COMPACT` | Set to 1 to try Responses compact on a compatible proxy or 0 to use only portable summaries |

Automatic compaction preserves the active request and up to two recent complete tool groups when space allows. Manual compaction resets the window. Both keep user excerpts in the portable summary and reload eligible skills. Older turns remain searchable with `harness.search_history(query)`. A recognized context overflow with preceding history triggers one compaction and retry for that step.

For Responses, Pylon keeps native phase, encrypted reasoning when returned, and tool history together. Switching models or endpoints uses the portable representation. Native compaction defaults on for GPT-5 and GPT-6 names at the default Responses endpoint. It costs an additional request alongside the portable summary. If compact is unavailable the summary remains usable. Treat persisted session files as private.

Transient provider failures and broken streams can retry the current request up to three attempts in total. The default waits are 250 and 500 ms. Provider retry hints are capped at ten seconds. Cancellation interrupts waiting. A tool or hosted search observed in the failed attempt can prevent a retry. The TUI discards partial text from abandoned attempts.

### Empty replies and output limits

Ordinary agent notifications may end silently. An explicit request expecting an answer still uses the empty-reply recovery path.

When the model stops normally without a visible answer or tool activity, Pylon retries the current step up to three times per turn. Whitespace and reasoning alone count as empty. Each attempt counts toward usage. Pylon drops the empty assistant message, keeps earlier tool results and sends a `system.notice` with `reset_stream`. A progress-only response gets one separate continuation. A provider request to continue, such as Anthropic’s `pause_turn`, follows the provider’s continuation flow.

If the empty step used at least half the context window or 200,000 tokens, Pylon tries automatic compaction once before retrying. It counts input and output together, including cached input once. A failed summary leaves the current history available for the retry. Cancellation stops recovery. The summary itself gets no empty-reply retries.

An explicit output limit (`length`, `max_output_tokens` or `max_tokens`) ends the turn immediately. Pylon reports truncation and discards the partial answer and any tool calls from that step. Request a shorter answer or continue in a new turn. Earlier tool effects remain in place.

Both exhausted retries and truncation make `exec` exit with code 1 without publishing an answer to stdout or `-o`. With `--jsonl`, streamed deltas are provisional. Check `turn.finished` before using them. ACP returns `max_tokens` for truncation, a prompt error for exhausted retries and `cancelled` for an interruption.

## Work with the running Python kernel

These SDK objects are available inside `python_repl`.

```python
answer = await user.ask("Which layout should I check?", ["Mobile", "Desktop"])
print(answer)

proc = await sh.start("printf 'Name? '; read name; echo Hello, \"$name\"")
print(await proc.read(timeout=3))
await proc.write("Pylon\n")
print(await proc.wait(timeout=3))
while not proc.eof:
    print(await proc.read(), end="")
```

The TUI accepts options or free text. Escape cancels a question. No interactive client, cancellation or the last interactive client disconnecting returns `None`. A question grants no tool permissions. Keep an [interactive terminal](interactive-terminal.md) handle across cells or terminate it explicitly.

```python
browser.open("http://localhost:3000/")
browser.wait_for("main")
display.image(browser.screenshot())
browser.close()
```

The [browser SDK](browser.md) uses a private temporary Chrome profile. The kernel sandbox may prevent launch or network access. It never escalates automatically. `display.image` accepts local file paths or bytes for PNG, JPEG, GIF and WebP, up to 5 MiB per cell. Images become part of the corresponding tool result sent to the model and can persist in session history. The execution event records the image count. Avoid displaying private material.

## Recall knowledge across sessions

Both scopes start disabled. The project scope follows the canonical workspace path. The personal scope is shared across projects in the same Pylon home.

```sh
pylon-agent memory status
pylon-agent memory enable project
pylon-agent memory add project "Parser fixtures live under testdata"
pylon-agent memory search parser
pylon-agent memory enable project --auto
pylon-agent memory list
pylon-agent memory disable project
```

Enabled scopes use local keyword matching. Up to three matches enter an ordinary prompt as untrusted reference data. Search explicitly with `harness.search_memories("parser", limit=5)`. Inspect source, revision and timestamp. A changed revision or note older than 30 days marks the result stale. Missing revision information provides no assurance of freshness.

With `--auto`, a background job learns locally from completed turns. It recognizes selected project conventions, common checks and personal preferences without another model call. An explicit single-line request such as “请记住项目约定：页面使用 CSS Modules” can save a project note. The source distinguishes an observed successful gate from an unverified assistant report. Automatic checks use a fixed list of commands. The sensitive-text filter is heuristic. Keep secrets out of notes.

Use `memory enable project` again to stop automatic extraction while keeping recall active. Disable pauses recall and keeps entries for inspection. Delete a note with `pylon-agent memory forget project ID` using its ID from the list. Replace `project` with `personal` to manage that scope. Deletion leaves earlier conversations intact. This index is separate from `memory.md` and `/refine`.

## Coordinate workers and improve workflows

See [session controls](session-controls.md) for model lookup, independent roots, child progress and ending a tool batch. [Agent messaging](agent-messaging.md) covers external root addresses and the family inbox. For agent SDK commands, [persistent Bash jobs](shell-sdk.md), [tool discovery](mcp-discovery.md) and [independent web search and artifact hosts](artifacts-search.md) share the existing permission model.

Set [`--subagent-effort`](subagent-effort.md) when starting a new session to guide delegation. Use `rlm.spawn_many` for named background tasks and `rlm.collect(handles, timeout_ms=5000, wait_any=True)` to handle results as they arrive. For a repeated step over an array, [Factory foreach](local-factory.md) also gathers the outputs in input order.

Use [the session board](prime-agent-parity.md#coordinate-a-review) for shared findings and work claims. Inspect it with `/board`. For a private report to the root, a direct child can call `await rlm.send("parent", message)`. The root can check `await rlm.inbox.count()` without consuming reports. To check progress periodically, choose when [heartbeats](heartbeat.md) reach an active turn.

Use [delegation contracts](agent-delegation.md) to pass constraints, success criteria, write paths and an independent verification command to children. Siblings with conflicting declared paths wait for each other. Scope enforcement covers SDK writes. Raw shell and Python use the kernel sandbox. Check independent verification evidence before accepting results.

Run `pylon-agent trace improve --json` to inspect repeated actions, costly outputs, failed checks and regressions around compaction. Repeated verified workflows can yield a Skill draft. Review it before using `pylon-agent trace improve --install REVIEW_ID`. The installer checks the reviewed content and never overwrites a skill. The [trace guide](trace-improvements.md) explains evidence and limitations.

Use `bun run evals:smoke` for an offline integration check. For a live, potentially billable comparison, configure both agents as in the [evaluation guide](../evals/README.md), then run `bun run evals --agent both --task typescript-fix`. Compare fixture hashes and independent verifier results. Tool counts have different meanings across agents.
