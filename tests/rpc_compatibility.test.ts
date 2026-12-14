import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

test("Prime RPC recovers after parse errors, preserves response ids, applies metadata, and flushes compaction events", async () => {
  await isolated(async ({ connect, home }) => {
    const c = connect(["--mode", "rpc", "--no-session"])
    c.send("{")
    expect(await c.next()).toMatchObject({ type: "response", command: "parse", success: false })
    c.send("[]")
    expect((await c.next()).error).toBe("Invalid command: expected an object with a string type")
    c.send({ type: "unknown", id: 7 })
    expect(await c.next()).toEqual({ type: "response", command: "unknown", id: 7, success: false, error: "Unknown command: unknown" })
    const state = (await c.request("get_state")).data
    expect(state).toMatchObject({ isStreaming: false, isCompacting: false, messageCount: 0, model: { id: "first" }, goal: { active: false }, sessionActions: { queuedCount: 0, steering: [], followUps: [] } })
    expect("sessionFile" in state).toBeFalse()
    expect((await c.request("get_session_stats")).data.sessionFile).toBeNull()
    expect((await c.request("get_last_assistant_text")).data.text).toBeNull()
    const rename = await c.request("set_session_name", { name: "  sample  " })
    expect(rename.seen).toContainEqual({ type: "session_info_changed", name: "sample" })
    expect((await c.request("set_session_name", { name: " " }, false)).frame.error).toBe("Session name cannot be empty")
    const changed = await c.request("set_thinking_level", { level: "high" })
    expect(changed.seen).toContainEqual({ type: "thinking_level_changed", level: "high" })
    expect("data" in changed.frame).toBeFalse()
    expect((await c.request("get_state")).data).toMatchObject({ thinkingLevel: "high", sessionName: "sample" })
    expect((await c.request("cycle_thinking_level")).data.level).toBe("xhigh")
    await c.request("set_thinking_level", { level: "invalid" }, false)
    const compact = await c.request("compact", {}, false)
    expect(compact.frame.error).toContain("too short")
    expect(compact.seen.map(x => x.type)).toEqual(["compaction_start", "compaction_end"])
    expect(compact.seen[1]?.result).toBeNull()
    expect((await c.request("list_schedules")).data).toEqual({ jobs: [] })
    expect((await c.request("get_heartbeat")).data).toEqual({ heartbeat: null })
    expect((await c.request("add_schedule", {}, false)).frame.error).toBe("Cron jobs require daemon mode")
    await c.request("prompt", {}, false)
    expect(await c.end()).toBe(0)
    expect(existsSync(join(home, "sessions"))).toBeFalse()
  })
}, 45_000)

test("Prime RPC applies persisted retry and compaction settings to the model loop in a temporary session", async () => {
  await isolated(async ({ connect, ws, calls }) => {
    const args = ["--mode", "rpc", "--cwd", ws, "--no-session", "--offline"]
    const c = connect(args)
    expect((await c.request("cycle_model")).data).toBeNull()
    await c.request("set_auto_compaction", { enabled: false })
    await c.request("set_auto_retry", { enabled: "false" }, false)
    await c.request("set_auto_retry", { enabled: false })
    expect((await c.request("get_state")).data.autoCompactionEnabled).toBeFalse()
    expect(await c.end()).toBe(0)
    const d = connect(args)
    expect((await d.request("get_state")).data.autoCompactionEnabled).toBeFalse()
    await d.request("prompt", { message: "503" })
    expect((await d.until("agent_end")).frame.messages.at(-1).stopReason).toBe("error")
    expect(calls).toHaveLength(1)
    calls.length = 0
    await d.request("set_auto_retry", { enabled: true })
    await d.request("prompt", { message: "503" })
    expect((await d.until("agent_end")).frame.messages.at(-1).stopReason).toBe("stop")
    expect(calls).toHaveLength(2)
    d.proc.kill("SIGTERM")
    expect(await d.proc.exited).toBe(0)
  })
}, 45_000)

test("Prime RPC sends admission before deltas, supports model selection, fork, switch, HTML export and failure", async () => {
  await isolated(async ({ connect, calls, ws }) => {
    const c = connect()
    const original = (await c.request("get_state")).data
    expect((await c.request("get_available_models")).data.models.map((m: Frame) => m.id)).toEqual(["first", "second"])
    const model = await c.request("set_model", { provider: original.model.provider, modelId: "second" })
    expect(model.data.id).toBe("second")
    await c.request("set_model", { provider: original.model.provider, modelId: "missing" }, false)
    const response = await c.request("prompt", { message: "first turn" })
    expect(response.seen).toEqual([])
    expect("data" in response.frame).toBeFalse()
    const run = await c.until("agent_end")
    expect(run.seen[0]?.type).toBe("agent_start")
    expect(run.seen.filter(x => x.assistantMessageEvent?.type === "text_delta").map(x => x.assistantMessageEvent.delta)).toEqual(["mock ", "reply"])
    expect(run.frame.messages.map((x: Frame) => x.content[0].text)).toEqual(["first turn", "mock reply"])
    expect(calls[0]?.model).toBe("second")
    expect((await c.request("get_session_stats")).data).toMatchObject({ sessionId: original.sessionId, userMessages: 1, assistantMessages: 1, totalMessages: 2, tokens: { input: 6, output: 3 } })
    expect((await c.request("get_last_assistant_text")).data.text).toBe("mock reply")
    await c.request("prompt", { message: "second <turn>" })
    await c.until("agent_end")
    const exportPath = (await c.request("export_html", { outputPath: "fixture.html" })).data.path
    expect(readFileSync(exportPath, "utf8")).toContain("second &lt;turn&gt;")
    expect(existsSync(join(ws, "fixture.html"))).toBeTrue()
    const entries = (await c.request("get_fork_messages")).data.messages
    expect(entries.map((e: Frame) => e.text)).toEqual(["first turn", "second <turn>"])
    expect((await c.request("fork", { entryId: entries[0].entryId })).data).toEqual({ text: "first turn", cancelled: false })
    expect((await c.request("get_state")).data.sessionId).not.toBe(original.sessionId)
    await c.request("switch_session", { sessionPath: original.sessionFile })
    const replay = (await c.request("get_messages")).data.messages
    expect(replay).toHaveLength(4)
    expect(replay[1]).toMatchObject({ model: "second", role: "assistant" })
    await c.request("switch_session", { sessionPath: join(ws, "missing.jsonl") }, false)
    expect((await c.request("get_state")).data.sessionId).toBe(original.sessionId)
    expect((await c.request("new_session")).data).toEqual({ cancelled: false })
    expect((await c.request("get_state")).data.messageCount).toBe(0)
    await c.request("prompt", { message: "fail" })
    const failure = (await c.until("agent_end")).frame
    expect(failure.messages.at(-1).stopReason).toBe("error")
    expect(failure.messages.at(-1).errorMessage).toContain("fixture rejected")
    expect(await c.end()).toBe(0)
  })
}, 45_000)

test("Prime RPC abort parks actions and follow-up work drains after the next prompt", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(["rpc", "--prime", "--no-session"])
    await c.request("set_steering_mode", { mode: "one-at-a-time" })
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    await c.request("steer", { message: "adjust" })
    await c.request("follow_up", { message: "next" })
    expect((await c.request("get_state")).data.sessionActions).toMatchObject({ queuedCount: 2, steering: ["adjust"], followUps: ["next"] })
    const abort = await c.request("abort")
    const stopped = abort.seen.find(x => x.type === "agent_end") ?? (await c.until("agent_end")).frame
    expect(stopped.aborted).toBeTrue()
    expect((await c.request("get_state")).data.sessionActions.queuedCount).toBe(2)
    await c.request("prompt", { message: "continue" })
    const messages = (await c.until("agent_end")).frame.messages
    expect(messages.filter((m: Frame) => m.role === "user").map((m: Frame) => m.content[0].text)).toEqual(["continue", "adjust", "next"])
    expect((await c.request("get_state")).data.sessionActions.queuedCount).toBe(0)
    await c.request("prompt", { message: "wait" })
    await c.until("message_start")
    expect(await c.end()).toBe(0)
  })
}, 45_000)

test("Prime RPC switches only to a stored provider and drops the old invocation key", async () => {
  await isolated(async ({ connect, origin, home, auth }) => {
    const base = origin + "/alt"
    writeFileSync(join(home, "provider-auth.json"), JSON.stringify({
      credentials: { alternate: { type: "api_key", provider: "responses", model: "first", base_url: base, grant: { access: "alternate-key" } } },
    }), { mode: 0o600 })
    const c = connect(["--mode", "rpc", "--api-key", "invocation-key", "--no-session"])
    await c.request("set_model", { provider: "not-configured", modelId: "first" }, false)
    expect(auth).toEqual([])
    const selected = await c.request("set_model", { provider: "alternate", modelId: "second" })
    expect(selected.data).toMatchObject({ provider: "alternate", baseUrl: base, id: "second" })
    await c.request("prompt", { message: "switched" })
    const run = await c.until("agent_end")
    expect(run.frame.messages.at(-1).provider).toBe("alternate")
    expect(auth).toEqual(["Bearer alternate-key", "Bearer alternate-key"])
    expect(await c.end()).toBe(0)
  })
}, 45_000)

test("Prime RPC discovers and renders a real prompt template and skill from the selected project", async () => {
  await isolated(async ({ connect, ws, calls }) => {
    mkdirSync(join(ws, ".pylon/prompts"), { recursive: true })
    mkdirSync(join(ws, ".pylon/skills/report"), { recursive: true })
    writeFileSync(join(ws, ".pylon/prompts/greet.md"), "Hello $1")
    writeFileSync(join(ws, ".pylon/skills/report/SKILL.md"), "---\nname: report\ndescription: Local report\n---\nUse report data $ARGUMENTS")
    const c = connect(["--mode", "rpc", "--no-session"])
    const commands = (await c.request("get_commands")).data.commands
    expect(commands).toContainEqual(expect.objectContaining({ name: "greet", source: "prompt" }))
    expect(commands).toContainEqual(expect.objectContaining({ name: "skill:report", source: "skill" }))
    await c.request("prompt", { message: "/skill:missing" }, false)
    await c.request("prompt", { message: "/greet local" })
    await c.until("agent_end")
    expect(JSON.stringify(calls[0]!.input)).toContain("Hello local")
    await c.request("prompt", { message: "/skill:report weekly" })
    await c.until("agent_end")
    expect(JSON.stringify(calls[1]!.input)).toContain("Use report data weekly")
    expect(await c.end()).toBe(0)
  })
}, 45_000)

test("Prime JSON and text print use separate prompts, final text and a nonzero exit on failure", async () => {
  await isolated(async ({ print, calls }) => {
    const json = await print("json", ["first", "next"])
    expect(json.code, json.err).toBe(0)
    const rows: Frame[] = json.out.trim().split("\n").map(line => JSON.parse(line))
    expect(rows[0]).toMatchObject({ type: "session", version: 3, rlmDepth: 0 })
    expect(Date.parse(rows[0]!.timestamp)).toBeGreaterThan(0)
    expect(rows[1]?.type).toBe("agent_start")
    expect(rows.at(-1)?.type).toBe("agent_end")
    expect(rows.filter(x => x.type === "agent_end")).toHaveLength(2)
    expect(rows.some(x => x.type === "response")).toBeFalse()
    expect(calls.at(-1)!.input.filter((x: Frame) => x.role === "user").map((x: Frame) => x.content)).toEqual(["first", "next"])
    expect(await print("text", ["a", "b"])).toEqual({ code: 0, out: "mock reply\n", err: "" })
    const failed = await print("text", ["fail"])
    expect(failed.code).toBe(1)
    expect(failed.out).toBe("")
    expect(failed.err).toContain("fixture rejected")
  })
}, 45_000)

test("Prime RPC streams the real Python cell and returns its result in the tool turn and session history", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(["--mode", "rpc", "--no-session"])
    await c.request("prompt", { message: "use-tool" })
    const { seen, frame } = await c.until("agent_end")
    const start = seen.find(x => x.type === "tool_execution_start")
    expect(start).toMatchObject({ toolName: "python_repl", args: { code: "print(6 * 7)" } })
    const result = seen.find(x => x.type === "tool_execution_end")
    expect(result).toMatchObject({ toolCallId: start!.toolCallId, isError: false })
    expect(result!.result.content[0].text).toContain("42")
    const tool = seen.find(x => x.type === "turn_end")!
    expect(tool.message.content.at(-1)).toMatchObject({ type: "toolCall", id: start!.toolCallId })
    expect(tool.toolResults[0]).toEqual(frame.messages[2])
    expect(frame.messages.map((m: Frame) => m.role)).toEqual(["user", "assistant", "toolResult", "assistant"])
    expect(frame.messages.at(-1).usage.totalTokens).toBe(9)
    expect((await c.request("get_messages")).data.messages).toEqual(frame.messages)
    expect((await c.request("get_session_stats")).data).toMatchObject({ toolCalls: 1, toolResults: 1, totalMessages: 4, tokens: { total: 15 } })
    expect(calls).toHaveLength(2)
    expect(await c.end()).toBe(0)
  })
}, 45_000)

test("native RPC and first dotted --mode rpc requests keep the original daemon envelopes", async () => {
  await isolated(async ({ connect }) => {
    const a = connect(["rpc"])
    a.send({ type: "session.create", payload: { session_id: "rpc-native" } })
    expect((await a.until("session.snapshot")).frame.payload.session_id).toBe("rpc-native")
    expect(await a.end()).toBe(0)
    const b = connect()
    b.send({ type: "session.attach", session_id: "rpc-native" })
    expect((await b.until("session.snapshot")).frame.seq).toBe(0)
    b.send({ type: "rpc.flush", request_id: "caller" })
    expect((await b.until("rpc.flushed")).frame.payload.request_id).toBe("caller")
    expect(await b.end()).toBe(0)
    const bad = connect(["rpc"])
    bad.send("bad JSON")
    expect(await bad.proc.exited).toBe(1)
    expect(await bad.err).toContain("Invalid RPC input")
  })
}, 45_000)

test("Prime RPC discovers and switches Google Gemini and Chat Completions without mixing credentials", async () => {
  await isolated(async ({ connect, env, origin, endpoints, calls }) => {
    Object.assign(env, {
      GEMINI_API_KEY: "local-gemini", GEMINI_BASE_URL: origin + "/google",
      OPENAI_API_KEY: "local-chat", OPENAI_BASE_URL: origin + "/chat",
    })
    const c = connect(["--mode", "rpc", "--provider", "gemini"])
    const google = { provider: "google", api: "google-generative-ai", baseUrl: origin + "/google", id: "gemini-2.5-flash" }
    const chat = { provider: "chat_completions", api: "openai-completions", baseUrl: origin + "/chat", id: "gpt-4o-mini" }
    expect((await c.request("get_state")).data.model).toMatchObject(google)
    expect((await c.request("get_available_models")).data.models.map((m: Frame) => m.id)).toEqual([google.id, "gemini-2.5-pro"])
    expect((await c.request("cycle_model")).data.model).toMatchObject({ ...google, id: "gemini-2.5-pro" })
    expect((await c.request("set_model", { provider: chat.api, modelId: chat.id })).data).toMatchObject(chat)
    await c.request("prompt", { message: "chat request" })
    expect((await c.until("agent_end")).frame.messages.at(-1)).toMatchObject({
      api: chat.api, provider: chat.provider, model: chat.id, content: [{ type: "text", text: "Chat reply" }],
    })
    expect(calls.at(-1)?.model).toBe(chat.id)
    expect(endpoints.at(-1)).toEqual({ path: "/chat/chat/completions", auth: "Bearer local-chat", google: null })
    await c.request("set_model", { provider: google.api, modelId: "embed" }, false)
    expect((await c.request("get_state")).data.model).toMatchObject(chat)
    expect((await c.request("set_model", { provider: google.api, modelId: google.id })).data).toMatchObject(google)
    await c.request("prompt", { message: "gemini request" })
    expect((await c.until("agent_end")).frame.messages.at(-1)).toMatchObject({
      api: google.api, provider: google.provider, model: google.id, content: [{ type: "text", text: "Gemini reply" }],
    })
    expect(calls.at(-1)?.contents).toBeArray()
    expect(endpoints.at(-1)).toEqual({ path: "/google/models/gemini-2.5-flash:streamGenerateContent", auth: null, google: "local-gemini" })
    expect(endpoints.filter(x => x.path.startsWith("/google/")).every(x => !x.auth && x.google === "local-gemini")).toBeTrue()
    expect(endpoints.filter(x => x.path.startsWith("/chat/")).every(x => !x.google && x.auth === "Bearer local-chat")).toBeTrue()
    const other = connect(["rpc", "--prime", "--provider", "chat-completions"])
    expect((await other.request("get_state")).data.model).toMatchObject(chat)
  })
}, 45_000)

test("Prime daemon RPC manages real default heartbeats across clients and leaves stdio isolated", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const state = (await c.request("get_state")).data
    const activeSessionId = state.sessionId
    expect(state.activeSessionId).toBe(activeSessionId)
    expect((await c.request("get_heartbeat")).data).toEqual({ heartbeat: null })
    await c.request("set_heartbeat", { schedule: "5s", prompt: "invalid" }, false)
    await c.request("set_heartbeat", { schedule: "300", prompt: "invalid" }, false)
    await c.request("set_heartbeat", { schedule: "in 5m", prompt: "invalid" }, false)
    await c.request("set_heartbeat", { prompt: "invalid", deliveryMode: "silent" }, false)
    const first = (await c.request("set_heartbeat", { schedule: "45m", prompt: "tick", deliveryMode: "follow_up" })).data.heartbeat
    expect(first).toMatchObject({
      activeSessionId, sessionId: activeSessionId, status: "active", prompt: "tick", deliveryMode: "follow_up",
      source: "heartbeat", schedule: { kind: "interval", intervalMs: 2_700_000 },
    })
    expect(Date.parse(first.nextRunAt)).toBeGreaterThan(Date.now())
    const reader = connect(["--mode", "rpc", "--daemon"])
    const envelope = { type: "command", protocol: { name: "prime-agent.daemon", version: 7 }, clientId: "example" }
    reader.send({ ...envelope, id: "outer", command: { type: "heartbeat_get", id: "inner", activeSessionId } })
    expect((await reader.until("response", "outer")).frame).toMatchObject({
      command: "heartbeat_get", success: true, data: { heartbeat: { id: first.id, activeSessionId } },
    })
    reader.send({ ...envelope, id: "old", protocol: { ...envelope.protocol, version: 6 }, command: { type: "heartbeat_update", activeSessionId, action: "clear" } })
    expect((await reader.until("response", "old")).frame).toMatchObject({ success: false, error: "Daemon commands require protocol 7 or newer" })
    expect((await reader.request("list_heartbeats")).data.heartbeats.map((h: Frame) => h.job.id)).toEqual([first.id])
    expect((await reader.request("heartbeat_get", { activeSessionId })).data.heartbeat.id).toBe(first.id)
    expect((await reader.request("list")).data.sessions.map((s: Frame) => s.activeSessionId)).toEqual([activeSessionId])
    expect((await c.request("update_heartbeat", { action: "pause" })).data.heartbeat.status).toBe("paused")
    expect((await reader.request("heartbeats_list")).data.heartbeats[0].job.status).toBe("paused")
    expect((await reader.request("manage_heartbeat", { activeSessionId, jobId: first.id, action: "resume" })).data.heartbeat.status).toBe("active")
    expect((await reader.request("heartbeat_manage", { jobId: first.id, action: "pause" })).data.heartbeat.status).toBe("paused")
    expect((await reader.request("heartbeat_update", { activeSessionId, action: "resume" })).data.heartbeat.status).toBe("active")
    expect((await reader.request("list")).data.sessions).toHaveLength(1)
    const replacement = (await c.request("heartbeat_set", { prompt: "second" })).data.heartbeat
    expect(replacement).toMatchObject({ deliveryMode: "follow_up", prompt: "second", schedule: { intervalMs: 300_000 } })
    expect(replacement.id).not.toBe(first.id)
    await reader.request("heartbeat_manage", { activeSessionId, jobId: first.id, action: "stop" }, false)
    const stdio = connect(["rpc", "--prime"])
    expect((await stdio.request("list_heartbeats")).data).toEqual({ heartbeats: [] })
    await stdio.request("set_heartbeat", { prompt: "never scheduled" }, false)
    expect(await c.end()).toBe(0)
    const again = connect(["rpc", "--prime", "--daemon", "--session", activeSessionId])
    expect((await again.request("get_heartbeat")).data.heartbeat.id).toBe(replacement.id)
    expect((await again.request("heartbeat_update", { action: "clear" })).data.heartbeat.status).toBe("cancelled")
    expect((await reader.request("get_heartbeat", { activeSessionId })).data.heartbeat).toBeNull()
    expect((await reader.request("list_heartbeats")).data.heartbeats).toEqual([])
  })
}, 45_000)


test("Prime daemon RPC commits schedules to the native catalog and respects ownership and cancellation", async () => {
  await isolated(async ({ connect, env }) => {
    for (const option of ["--no-session", "--native"]) {
      const invalid = connect(["rpc", "--prime", "--daemon", option])
      expect(await invalid.proc.exited).toBe(1)
      expect(await invalid.err).toContain("conflicts")
      expect(existsSync(env.PYLON_SOCK)).toBeFalse()
    }
    const c = connect(["rpc", "--prime", "--daemon"])
    const activeSessionId = (await c.request("get_state")).data.activeSessionId
    const other = connect(["rpc", "--prime", "--daemon"])
    const otherId = (await other.request("get_state")).data.activeSessionId
    const recurring = (await c.request("add_schedule", { schedule: "every 2 hours", prompt: "check progress" })).data.job
    expect(recurring).toMatchObject({
      activeSessionId, status: "active", source: "cron", prompt: "check progress", schedule: { kind: "interval", intervalMs: 7200000 },
    })
    await c.request("cron_add", { schedule: "a b c", prompt: "bad" }, false)
    await c.request("add_schedule", { schedule: "in 3s", prompt: "bad" }, false)
    await c.request("add_schedule", { activeSessionId: otherId, schedule: "in 1h", prompt: "wrong owner" }, false)
    await c.request("prompt", { activeSessionId: otherId, message: "wrong conversation" }, false)
    const once = (await c.request("cron_add", { activeSessionId, schedule: "in 3h", prompt: "one shot" })).data.job
    expect(once.schedule.kind).toBe("once")
    const daily = (await other.request("cron_add", { schedule: "@daily", prompt: "daily" })).data.job
    expect(daily.schedule).toEqual({ kind: "cron", expression: "0 0 * * *" })
    const native = connect(["rpc"])
    native.send({ type: "schedule.list", payload: {} })
    const rows = (await native.until("schedule.list_result")).frame.payload.jobs
    expect(rows).toHaveLength(3)
    expect(rows.find((j: Frame) => j.id === recurring.id)).toMatchObject({ session_id: activeSessionId, every_seconds: 7200, status: "scheduled" })
    expect((await other.request("list_schedules", { activeSessionId })).data.jobs).toHaveLength(2)
    await other.request("cancel_schedule", { activeSessionId: otherId, jobId: once.id }, false)
    await other.request("cancel_schedule", { activeSessionId: activeSessionId.slice(0, 12), jobId: once.id }, false)
    expect((await other.request("cron_cancel", { activeSessionId, jobId: once.id })).data.job).toMatchObject({ id: once.id, status: "cancelled" })
    expect((await c.request("cron_list")).data.jobs).toHaveLength(2)
    const all = (await c.request("list_schedules", { includeInactive: true })).data.jobs
    expect(all.find((j: Frame) => j.id === once.id)).toMatchObject({ status: "cancelled", schedule: { kind: "once" } })
    await c.request("cancel_schedule", { jobId: once.id }, false)
    for (const job of [daily, recurring]) {
      expect((await c.request("cancel_schedule", { jobId: job.id })).data.job.status).toBe("cancelled")
    }
    native.send({ type: "schedule.list", payload: {} })
    expect((await native.until("schedule.list_result")).frame.payload.jobs).toEqual([])
    const firstCommand = connect(["rpc", "--prime", "--daemon"])
    await firstCommand.request("cron_add", { activeSessionId: "absent", schedule: "in 3h", prompt: "bad" }, false)
    const later = (await firstCommand.request("cron_add", { activeSessionId, schedule: "at 2099-01-01T09:00:00Z", prompt: "09:45 keep this time" })).data.job
    expect(later).toMatchObject({ activeSessionId, prompt: "09:45 keep this time", schedule: { kind: "once" } })
    expect((await firstCommand.request("get_state")).data.activeSessionId).toBe(activeSessionId)
    await firstCommand.request("cron_cancel", { jobId: later.id })
  })
}, 45_000)

test("Prime daemon RPC controls agent mail separately from editable input and other inbox classes", async () => {
  await isolated(async ({ connect, home, calls, release }) => {
    const control = connect(["rpc", "--prime", "--daemon"])
    const fromActiveSessionId = (await control.request("get_state")).data.activeSessionId
    const receiver = connect(["rpc", "--prime", "--daemon"])
    const activeSessionId = (await receiver.request("get_state")).data.activeSessionId
    const send = {targetActiveSessionId: activeSessionId, fromActiveSessionId, message: "peer report", deliveryMode: "follow_up"}
    const status = {paused: false, maxMessageChars: 16384, maxPendingPerSession: 20, rateLimitCapacity: 3, rateLimitRefillMs: 1000}
    expect((await receiver.request("agent_messages_status", {activeSessionId})).data).toEqual(status)
    await receiver.request("prompt", { message: "wait" })
    await receiver.until("message_update")
    await receiver.request("follow_up", {message: "human draft"})
    await control.request("send_message", send)
    const path = join(home, "session-artifacts", activeSessionId, "inbox.json")
    const read = (): Frame[] => JSON.parse(readFileSync(path, "utf8"))
    const accepted = read()
    expect(accepted[0]?.message).toBe("peer report")
    expect((await control.request("agent_messages_pause", {activeSessionId})).data).toEqual({...status, paused:true})
    expect((await control.request("send_message", send, false)).frame.error).toContain("AgentMessagesPaused")
    expect(read()).toEqual(accepted)
    expect((await control.request("agent_messages_status", {activeSessionId: fromActiveSessionId})).data).toEqual(status)
    const heartbeat: Frame = {...accepted[0], inbox_class:"heartbeat", message:"not agent mail", id:"a".repeat(32)}
    delete heartbeat.wake
    writeFileSync(path, JSON.stringify([heartbeat, ...accepted]))
    expect((await control.request("agent_messages_clear", {activeSessionId})).data).toEqual({steering:[],followUp:["peer report"]})
    expect(read()).toEqual([heartbeat])
    expect((await receiver.request("get_queue")).data).toEqual({steering:[],followUp:["human draft"]})
    expect((await receiver.request("get_state")).data.sessionActions.queuedCount).toBe(1)
    expect((await control.request("agent_messages_resume")).data).toEqual(status)
    expect((await control.request("agent_messages_status", {activeSessionId})).data).toEqual(status)
    await control.request("agent_messages_pause", {activeSessionId:"no-such-target"}, false)
    await control.request("agent_messages_pause")
    expect((await control.request("agent_messages_status", {activeSessionId: fromActiveSessionId})).data.paused).toBe(true)
    await control.request("agent_messages_resume", {activeSessionId})
    await control.request("send_message", {...send, message:"accepted again", deliveryMode:"steer"})
    expect((await receiver.request("agent_messages_clear")).data).toEqual({steering:["accepted again"],followUp:[]})
    release()
    await receiver.until("agent_end")
    expect(JSON.stringify(calls)).not.toContain("rlm.inbox.read()")
    expect(JSON.stringify(calls)).toContain("human draft")
  })
}, 45_000)

test("Prime daemon RPC sends real inbox mail, observes only new turns and unsubscribes", async () => {
  await isolated(async ({ connect, home, calls }) => {
    const sender = connect(["rpc", "--prime", "--daemon"])
    const fromActiveSessionId = (await sender.request("get_state")).data.activeSessionId
    const receiver = connect(["rpc", "--prime", "--daemon"])
    const activeSessionId = (await receiver.request("get_state")).data.activeSessionId
    await receiver.request("prompt", { message: "before observation" })
    await receiver.until("agent_end")
    await sender.request("observe", { activeSessionId: "absent" }, false)
    await sender.request("observe", { activeSessionId })
    await sender.request("observe", { activeSessionId })
    expect((await sender.request("get_rlm_children")).data.children).toEqual([])
    const mail = { targetActiveSessionId: activeSessionId, fromActiveSessionId, message: "read this inbox item", deliveryMode: "follow_up" }
    await sender.request("send_message", { ...mail, targetActiveSessionId: fromActiveSessionId }, false)
    await sender.request("send_message", { ...mail, targetActiveSessionId: "absent" }, false)
    await sender.request("send_message", { ...mail, deliveryMode: "bad" }, false)
    const sent = await sender.request("send_message", mail)
    expect(sent.data).toMatchObject({
      source: "agent_message", message: mail.message, from: { activeSessionId: fromActiveSessionId }, target: { activeSessionId },
      deliveryMode: "follow_up", deliveryStatus: "delivered",
    })
    expect(Date.parse(sent.data.deliveredAt)).toBeGreaterThan(0)
    const events = sent.seen.filter(row => row.type === "session_event")
    while (!events.some(row => row.event.type === "turn_end")) events.push((await sender.until("session_event")).frame)
    expect(events.every(row => row.activeSessionId === activeSessionId)).toBeTrue()
    expect(events.filter(row => row.event.type === "turn_start")).toHaveLength(1)
    expect(events.filter(row => row.event.message?.role === "assistant").map(row => row.event.message.content[0].text)).toEqual(["mock reply"])
    expect(JSON.stringify(events)).not.toContain("before observation")
    expect(JSON.stringify(calls.at(-1)?.input)).toContain("rlm.inbox.read()")
    const inbox = JSON.parse(readFileSync(join(home, "session-artifacts", activeSessionId, "inbox.json"), "utf8"))
    expect(inbox).toMatchObject([{ id: sent.data.id, message: mail.message, sender_session_id: fromActiveSessionId }])
    await sender.request("unobserve", { activeSessionId })
    await receiver.request("prompt", { message: "after observation" })
    await receiver.until("agent_end")
    await Bun.sleep(400)
    const state = await sender.request("get_state")
    expect(state.data.activeSessionId).toBe(fromActiveSessionId)
    expect(state.seen.filter(row => row.type === "session_event")).toEqual([])
  })
}, 45_000)


test("Prime daemon RPC routes child session IDs through the owner's live RLM handle", async () => {
  await isolated(async ({ connect, calls }) => {
    const native = connect(["rpc"])
    const owner = "rpc-child-owner"
    native.send({ type: "session.create", payload: { session_id: owner } })
    await native.until("session.snapshot")
    native.send({ type: "prompt.submit", payload: { text: '!await rlm.spawn("initial audit", name="auditor", background=False, owned_paths=[])' } })
    const cell = await native.until("ptc.exec_end")
    expect(cell.frame.payload.ok, cell.frame.payload.error).toBeTrue()
    await native.until("turn.finished")
    const c = connect(["rpc", "--prime", "--daemon", "--session", owner])
    const tree = (await c.request("get_rlm_children")).data
    expect(tree.eventSequence).toBeGreaterThan(0)
    const child = tree.children[0]
    expect(child).toMatchObject({ name: "auditor", status: "done" })
    const activeSessionId = child.activeSessionId
    await c.request("observe", { activeSessionId })
    const sent = await c.request("send_message", {
      fromActiveSessionId: owner, targetActiveSessionId: activeSessionId, message: "repeat audit", deliveryMode: "follow_up",
    })
    expect(sent.data).toMatchObject({ target: { activeSessionId }, deliveryMode: "follow_up", deliveryStatus: "queued" })
    expect(Date.parse(sent.data.queuedAt)).toBeGreaterThan(0)
    expect(sent.data.deliveredAt).toBeUndefined()
    const activity = sent.seen.find(e => e.type === "session_event") ?? (await c.until("session_event")).frame
    expect(activity).toMatchObject({ activeSessionId, event: { type: "rlm.child_event", payload: { session_id: activeSessionId } } })
    expect(activity.event.payload.line).toContain("mock reply")
    expect(JSON.stringify(calls.at(-1)?.input)).toContain("repeat audit")
    await c.request("unobserve", { activeSessionId })
  })
}, 45_000)


test("Prime RPC queue edits commit once across admitted steering and local lane boundaries", async () => {
  await isolated(async ({ connect, release, calls }) => {
    const c = connect(["--mode", "rpc", "--no-session"])
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
    await c.request("prompt", { message: "wait" })
    const start = await c.until("message_update")
    expect(start.seen.find(row => row.type === "session_action_update")?.actions).toEqual({
      queuedCount: 0, steering: [], followUps: [], active: { kind: "turn", phase: "running" },
    })
    const edit = async (lane: string, index: number, expectedText: string, mutation: Frame, status = "applied") => {
      const result = await c.request("mutate_queued_message", { lane, index, expectedText, mutation })
      expect(result.data).toEqual({ status })
      return result.seen.filter(row => row.type === "session_action_update")
    }
    const first = await c.request("steer", { message: "first" })
    expect(first.seen.filter(x => x.type === "session_action_update").map(x => x.actions.steering)).toEqual([["first"]])
    await c.request("steer", { message: "second" })
    await c.request("prompt", { streamingBehavior: "steer", message: "third" })
    for (const message of ["a", "b", "c"]) await c.request("follow_up", { message })
    expect((await c.request("get_queue")).data).toEqual({ steering: ["first", "second", "third"], followUp: ["a", "b", "c"] })
    expect(await edit("steering", 0, "stale", { type: "delete" }, "rejected")).toEqual([])
    await edit("followUp", 0, "a", { type: "move", direction: -1 }, "rejected")
    await edit("followUp", 1, "b", { type: "move", direction: 0 }, "rejected")
    await edit("followUp", 1, "b", { type: "replace" }, "rejected")
    await edit("steering", 3, "third", { type: "delete" }, "rejected")
    for (const [fields, reason] of [
      [{ lane: "followUps" }, "requires lane"],
      [{ lane: "steering", index: -1 }, "requires an index"],
      [{ lane: "steering", index: 0 }, "requires a mutation"],
      [{ lane: "followUp", index: 0, mutation: { type: "insert" } }, "requires mutation.type"],
    ] as const) {
      expect((await c.request("mutate_queued_message", fields, false)).frame.error).toContain(reason)
    }
    const moved = await edit("steering", 1, "second", { type: "move", direction: -1 })
    expect(moved.map(x => x.actions.steering)).toEqual([["second", "first", "third"]])
    await edit("steering", 0, "second", { type: "replace", text: "moved out", lane: "followUp" })
    await edit("steering", 0, "first", { type: "delete" })
    await edit("followUp", 0, "a", { type: "move", direction: 2 })
    await edit("followUp", 1, "b", { type: "replace", text: "promoted", lane: "steering" })
    await edit("followUp", 1, "a", { type: "delete" })
    await edit("followUp", 0, "c", { type: "replace", text: "new" })
    expect((await c.request("get_queue")).data).toEqual({ steering: ["third", "promoted"], followUp: ["new", "moved out"] })
    const snap = (await c.request("get_state")).data.sessionActions
    expect(snap).toMatchObject({ queuedCount: 4, steering: ["third", "promoted"], followUps: ["new", "moved out"] })
    release()
    const run = await c.until("agent_end")
    const expected = ["wait", "third", "promoted", "new", "moved out"]
    expect(run.frame.messages.filter((x: Frame) => x.role === "user").map((x: Frame) => x.content[0].text)).toEqual(expected)
    expect(calls.at(-1)?.input.filter((x: Frame) => x.role === "user").map((x: Frame) => x.content)).toEqual(expected)
    expect(run.seen.filter(x => x.type === "session_action_update").at(-1)?.actions).toEqual({ queuedCount: 0, steering: [], followUps: [] })
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
  })
}, 45_000)

test("Prime RPC queue mirrors native steering edits and never resubmits withdrawn duplicates", async () => {
  await isolated(async ({ connect, release, calls }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const session_id = (await c.request("get_state")).data.activeSessionId
    const native = connect(["rpc"])
    native.send({ type: "session.attach", payload: { session_id } })
    await native.until("session.snapshot")
    await c.request("set_steering_mode", { mode: "all" })
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    for (const message of ["same", "same", "tail"]) await c.request("steer", { message })
    expect((await c.request("get_queue")).data.steering).toEqual(["same", "same", "tail"])
    native.send({ type: "prompt.queue_mutate", payload: { lane: "steering", index: 0, expectedText: "same", mutation: { type: "delete" } } })
    expect((await native.until("prompt.queue_result")).frame.payload.status).toBe("applied")
    expect((await c.until("session_action_update")).frame.actions.steering).toEqual(["same", "tail"])
    const edit = await c.request("mutate_queued_message", {
      lane: "steering", index: 1, expectedText: "tail", mutation: { type: "move", direction: -1 },
    })
    expect(edit.data.status).toBe("applied")
    expect(edit.seen.filter(x => x.type === "session_action_update").map(x => x.actions.steering)).toEqual([["tail", "same"]])
    const replace = await c.request("mutate_queued_message", {
      lane: "steering", index: 0, expectedText: "tail", mutation: { type: "replace", text: "rewritten" },
    })
    expect(replace.data.status).toBe("applied")
    native.send({ type: "prompt.queue_list", payload: {} })
    let snap = (await native.until("prompt.queue_state")).frame
    while (snap.seq !== 0) snap = (await native.until("prompt.queue_state")).frame
    expect(snap.payload.items).toEqual([
      { lane: "steering", index: 0, text: "rewritten" },
      { lane: "steering", index: 1, text: "same" },
    ])
    release()
    const result = await c.until("agent_end")
    expect(result.frame.messages.filter((x: Frame) => x.role === "user").map((x: Frame) => x.content[0].text)).toEqual(["wait", "rewritten", "same"])
    expect(calls.at(-1)?.input.filter((x: Frame) => x.role === "user").map((x: Frame) => x.content)).toEqual(["wait", "rewritten", "same"])
    expect(calls).toHaveLength(2)
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
  })
}, 45_000)


test("Prime RPC exports a portable linear v3 transcript and imports a managed copy without overwriting", async () => {
  await isolated(async ({ connect, ws }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const before = (await c.request("get_state")).data.sessionId
    await c.request("prompt", { message: "roundtrip" })
    await c.until("agent_end")
    await c.request("prompt", { message: "a second turn" })
    await c.until("agent_end")
    const outputPath = "saved exchange.jsonl"
    const path = (await c.request("export_jsonl", {outputPath})).data.path
    const raw = readFileSync(path, "utf8")
    const rows = raw.trim().split("\n").map(line => JSON.parse(line))
    expect(rows[0]).toMatchObject({type:"session",version:3,id:before})
    expect(rows[1]).toMatchObject({type:"message",parentId:null,message:{role:"user"}})
    expect(rows[2]).toMatchObject({type:"message",parentId:rows[1].id,message:{role:"assistant"}})
    expect(rows[2].message.content[0].text).toBe("mock reply")
    await c.request("export_jsonl", {outputPath}, false)
    await c.request("export_jsonl", {outputPath:"wrong.txt"}, false)
    await c.request("import_jsonl", {inputPath:"absent.jsonl"}, false)
    expect((await c.request("get_state")).data.sessionId).toBe(before)
    expect((await c.request("import_jsonl", {inputPath:outputPath, cwdOverride:ws})).data).toEqual({cancelled:false})
    const imported = (await c.request("get_state")).data
    expect(imported.sessionId).not.toBe(before)
    expect((await c.request("get_last_assistant_text")).data.text).toBe("mock reply")
    const content = (await c.request("get_messages")).data.messages.map((m: Frame) => m.content[0].text)
    expect(content).toEqual(["roundtrip", "mock reply", "a second turn", "mock reply"])
    await c.request("new_session")
    await c.request("import_jsonl", {inputPath:path})
    expect((await c.request("get_state")).data.sessionId).toBe(imported.sessionId)
    expect(readFileSync(path,"utf8")).toBe(raw)
    const fork = join(ws, "alternate.jsonl")
    writeFileSync(fork, raw.trimEnd() + "\n" + JSON.stringify({
      type: "message", id: "alt", parentId: rows[1].id, timestamp: rows[1].timestamp,
      message: {role:"assistant", content:[{type:"text", text:"alternate reply"}]},
    }) + "\n")
    const query = {inputPath:fork, listBranches:true}
    const branches = (await c.request("import_jsonl", query)).data.branches
    expect(branches.map((row: Frame) => row.id)).toEqual([rows.at(-1).id, "alt"])
    await c.request("import_jsonl", {...query, branchId:"alt"}, false)
    await c.request("import_jsonl", {inputPath:fork, branchId:"missing"}, false)
    expect((await c.request("get_state")).data.sessionId).toBe(imported.sessionId)
    await c.request("import_jsonl", {inputPath:fork, branchId:branches[0].id})
    expect((await c.request("get_last_assistant_text")).data.text).toBe("mock reply")
    await c.request("import_jsonl", {inputPath:fork, branchId:"alt", cwdOverride:ws})
    expect((await c.request("get_last_assistant_text")).data.text).toBe("alternate reply")
    const previous = (await c.request("get_state")).data.sessionId
    await c.request("import_jsonl", { ...query, allBranches: true }, false)
    await c.request("import_jsonl", { inputPath: fork, branchId: "alt", allBranches: true }, false)
    expect((await c.request("get_state")).data.sessionId).toBe(previous)
    await c.request("import_jsonl", { inputPath: fork, allBranches: true })
    const entries = (await c.request("get_session_tree")).data.flatNodes.map((n: Frame) => n.entry)
    const replies = entries.filter((e: Frame) => e.message?.role === "assistant")
    expect(replies.map((e: Frame) => e.message.content).sort()).toEqual(["alternate reply", "mock reply", "mock reply"])
    const firstReply = replies.find((e: Frame) => e.message.content === "mock reply")
    await c.request("navigate_tree", { targetId: firstReply.id })
    expect((await c.request("get_last_assistant_text")).data.text).toBe("mock reply")
    await c.request("navigate_tree", { targetId: replies.find((e: Frame) => e.message.content === "alternate reply").id })
    const alternate = (await c.request("get_messages")).data.messages.map((m: Frame) => m.content[0].text)
    expect(alternate).toEqual(["roundtrip", "alternate reply"])
    expect(readFileSync(path, "utf8")).toBe(raw)
  })
}, 45_000)

test("Prime daemon side questions stream private answers, replay explicit exchanges and cancel independently", async () => {
  await isolated(async ({ connect, calls, release }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const activeSessionId = (await c.request("get_state")).data.activeSessionId
    const ask = { sideQuestionId: "sq", clientId: "owner", question: "side only" }
    const event = async () => {
      const { frame } = await c.until("side_question_event")
      expect(frame.activeSessionId).toBe(activeSessionId)
      expect(frame.event.id).toBe("sq")
      return frame.event
    }
    await c.request("start_side_question", {}, false)
    await c.request("start_side_question", { ...ask, question: " " }, false)
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    await c.request("start_side_question", { ...ask, previousTurns: [{question:"earlier",answer:"private"}, null] })
    expect(await event()).toEqual({id:"sq",question:"side only",answer:"",status:"running"})
    expect(await event()).toMatchObject({status:"running",answer:"mock "})
    expect(await event()).toMatchObject({status:"running",answer:"mock reply"})
    expect(await event()).toMatchObject({status:"complete",answer:"mock reply"})
    expect(calls.at(-1)?.input.map((x: Frame) => x.content)).toEqual(["wait","earlier","private","side only"])
    expect(calls.at(-1)?.tools).toBeUndefined()
    await c.request("start_side_question", { ...ask, question: "wait" })
    await event()
    expect(await event()).toMatchObject({status:"running",answer:"mock "})
    expect(calls.at(-1)?.input.map((x: Frame) => x.content)).toEqual(["wait","wait"])
    await c.request("start_side_question", ask, false)
    expect((await c.request("abort_side_question", {...ask,clientId:"another"})).data.aborted).toBeFalse()
    expect((await c.request("abort_side_question", ask)).data.aborted).toBeTrue()
    expect(await event()).toMatchObject({status:"cancelled",answer:"mock "})
    expect((await c.request("abort_side_question", ask)).data.aborted).toBeFalse()
    await c.request("start_side_question", {...ask, question:"fail"})
    await event()
    expect(await event()).toMatchObject({status:"error",errorMessage:expect.stringContaining("fixture rejected")})
    expect((await c.request("get_state")).data.isStreaming).toBeTrue()
    release()
    const run = await c.until("agent_end")
    expect(run.frame.messages.at(-1).stopReason).toBe("stop")
    expect(JSON.stringify((await c.request("get_messages")).data)).not.toContain("side only")
  })
}, 45_000)

test("Prime RPC can clear both queue lanes without interrupting or abort and clear them together", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    await c.request("steer", { message: "first" })
    await c.request("steer", { message: "second" })
    await c.request("follow_up", { message: "later" })
    expect((await c.request("clear_queue")).data).toEqual({ steering: ["first", "second"], followUp: ["later"] })
    expect((await c.request("get_state")).data).toMatchObject({ isStreaming: true, sessionActions: { queuedCount: 0 } })
    expect((await c.request("clear_queue")).data).toEqual({ steering: [], followUp: [] })
    await c.request("steer", { message: "withdraw" })
    await c.request("follow_up", { message: "drop" })
    const stopped = await c.request("abort_and_clear_queue")
    expect(stopped.data).toEqual({ steering: ["withdraw"], followUp: ["drop"] })
    const end = stopped.seen.find(row => row.type === "agent_end") ?? (await c.until("agent_end")).frame
    expect(end.aborted).toBeTrue()
    expect((await c.request("get_state")).data).toMatchObject({ isStreaming: false, sessionActions: { queuedCount: 0, queuedInputSuspended: true } })
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
    expect(calls).toHaveLength(1)
  })
}, 45_000)

test("Prime RPC queue parks on abort, rejects stale edits and resumes after a committed edit", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(["--mode", "rpc", "--no-session"])
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    await c.request("steer", { message: "withdraw me" })
    await c.request("follow_up", { message: "run once" })
    const abort = await c.request("abort")
    const events = abort.seen.some(row => row.type === "agent_end") ? abort.seen : [...abort.seen, ...(await c.until("agent_end")).seen]
    expect(events.filter(row => row.type === "session_action_update").at(-1)?.actions).toEqual({
      queuedCount: 2, steering: ["withdraw me"], followUps: ["run once"], queuedInputSuspended: true,
    })
    expect((await c.request("get_queue")).data).toEqual({ steering: ["withdraw me"], followUp: ["run once"] })
    const remove = { lane: "steering", index: 0, expectedText: "withdraw me", mutation: { type: "delete" } }
    expect((await c.request("mutate_queued_message", { ...remove, expectedText: "older" })).data.status).toBe("rejected")
    expect((await c.request("get_state")).data.sessionActions.queuedInputSuspended).toBeTrue()
    expect((await c.request("mutate_queued_message", remove)).data.status).toBe("applied")
    const resumed = await c.until("agent_end")
    expect(resumed.seen.filter(row => row.type === "agent_start")).toHaveLength(1)
    expect(resumed.frame.messages.filter((m: Frame) => m.role === "user").map((m: Frame) => m.content[0].text)).toEqual(["run once"])
    expect(JSON.stringify(calls)).not.toContain("withdraw me")
    expect((await c.request("resume_queue", {}, false)).frame.error).toBe("No queued work to resume")
    expect((await c.request("get_state")).data.sessionActions).toEqual({ queuedCount: 0, steering: [], followUps: [] })
  })
}, 45_000)

test("Prime RPC edits retain, replace and remove images while preserving the text-only preview", async () => {
  await isolated(async ({connect, release, calls}) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const red = {type:"image", mimeType:"image/gif", data:"R0lGODlh"}
    const blue = {...red, data:"R0lGODdh"}
    await c.request("prompt", {message:"wait"})
    await c.until("message_update")
    await c.request("steer", {message:"before", images:[red]})
    await c.request("follow_up", {message:"change", images:[red]})
    await c.request("follow_up", {message:"remove", images:[blue]})
    const replace = (lane:string, index:number, expectedText:string, fields:Frame) =>
      c.request("mutate_queued_message", {lane,index,expectedText,mutation:{type:"replace",...fields}})
    expect((await replace("steering", 0, "before", {text:"retained"})).data.status).toBe("applied")
    expect((await replace("followUp", 0, "change", {text:"bad",images:[{...red,data:"not base64"}]})).data.status).toBe("rejected")
    expect((await replace("followUp", 0, "change", {text:"replaced",images:[blue]})).data.status).toBe("applied")
    expect((await replace("followUp", 1, "remove", {text:"no image",images:[]})).data.status).toBe("applied")
    expect((await c.request("get_queue")).data).toEqual({steering:["retained"],followUp:["replaced","no image"]})
    release()
    await c.until("agent_end")
    const last = calls.at(-1)!.input.filter((row:Frame) => row.role === "user").map((row:Frame)=>row.content)
    expect(last).toEqual(["wait",
      [{type:"input_text",text:"retained"}, {type:"input_image",image_url:"data:image/gif;base64," + red.data}],
      [{type:"input_text",text:"replaced"}, {type:"input_image",image_url:"data:image/gif;base64," + blue.data}],
      "no image"])
  })
}, 45_000)

test("Prime RPC queue keeps internal inbox notices outside editable indices", async () => {
  await isolated(async ({ connect, release }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const targetActiveSessionId = (await c.request("get_state")).data.activeSessionId
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    const queued = await c.request("send_message", { message: "mail sent during work", targetActiveSessionId, deliveryMode: "steer" })
    expect(queued.data.deliveryStatus).toBe("queued")
    await c.request("steer", { message: "editable" })
    expect((await c.request("get_queue")).data).toEqual({ steering: ["editable"], followUp: [] })
    expect((await c.request("get_state")).data.sessionActions.queuedCount).toBe(2)
    const change = { lane: "steering", index: 0, expectedText: "editable", mutation: { type: "delete" } }
    expect((await c.request("mutate_queued_message", change)).data.status).toBe("applied")
    expect((await c.request("mutate_queued_message", change)).data.status).toBe("rejected")
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
    expect((await c.request("get_state")).data.sessionActions.queuedCount).toBe(1)
    await c.request("steer", { message: "second" })
    expect((await c.request("clear_queue")).data).toEqual({ steering: ["second"], followUp: [] })
    expect((await c.request("get_state")).data.sessionActions.queuedCount).toBe(1)
    release()
    const run = await c.until("agent_end")
    expect(JSON.stringify(run.frame.messages)).not.toContain("editable")
    expect(JSON.stringify(run.frame.messages)).toContain("rlm.inbox.read()")
  })
}, 45_000)

test("Prime daemon RPC queue resumes a real suspended native checkpoint after daemon restart", async () => {
  await isolated(async ({ connect, env, ws, home, calls }) => {
    const daemon = Bun.spawn([env.PYLON_DAEMON_BIN, "--home", home, "--socket", env.PYLON_SOCK,
      "--workspace", ws, "--python-script", env.PYLON_PYTHON_SCRIPT], {
      cwd: ws, env, stdin: "ignore", stdout: "ignore", stderr: "pipe",
    })
    let id: string
    try {
      for (let i = 0; i < 300 && !existsSync(env.PYLON_SOCK + ".pid"); i++) {
        if (daemon.exitCode !== null) throw Error(await new Response(daemon.stderr).text())
        await Bun.sleep(20)
      }
      expect(Number(readFileSync(env.PYLON_SOCK + ".pid", "utf8"))).toBe(daemon.pid)
      const owner = connect(["rpc", "--prime", "--daemon"])
      id = (await owner.request("get_state")).data.activeSessionId
      await owner.request("prompt", { message: "wait" })
      await owner.until("message_update")
      await owner.request("steer", { message: "recovered" })
      const path = join(home, "session-artifacts", id, "queued-prompts.json")
      expect(JSON.parse(readFileSync(path, "utf8"))).toEqual([{ lane: "steering", index: 0, text: "recovered" }])
      daemon.kill("SIGKILL")
      await daemon.exited
      expect(await owner.proc.exited).toBe(1)
    } finally {
      if (daemon.exitCode === null && daemon.signalCode === null) daemon.kill("SIGKILL")
      await daemon.exited
    }
    const c = connect(["rpc", "--prime", "--daemon", "--session", id])
    expect((await c.request("get_queue")).data.steering).toEqual(["recovered"])
    expect((await c.request("get_state")).data.sessionActions.queuedInputSuspended).toBeTrue()
    await c.request("resume_queue")
    const run = await c.until("agent_end")
    expect(run.frame.messages.filter((m: Frame) => m.role === "user").map((m: Frame) => m.content[0].text)).toEqual(["recovered"])
    expect(calls.at(-1)?.input.filter((x: Frame) => x.role === "user" && x.content === "recovered")).toHaveLength(1)
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
  })
}, 45_000)


test("Prime RPC Bash defers to the current session policy and keeps excluded output out of model input", async () => {
  await isolated(async ({ connect, calls, ws }) => {
    const c = connect(["--mode", "rpc"])
    const session_id = (await c.request("get_state")).data.sessionId
    const owner = connect(["rpc"])
    owner.send({ type: "session.attach", payload: { session_id } })
    const snapshot = (await owner.until("session.snapshot")).frame.payload
    owner.send({ type: "mode.set", payload: { mode: "ask" } })
    await owner.until("mode.changed")
    const denied = await c.request("bash", { command: "printf blocked > should-not-exist" }, false)
    expect(denied.frame.error).toContain("interactive approval")
    expect(existsSync(join(ws, "should-not-exist"))).toBeFalse()
    expect((await c.request("get_messages")).data.messages).toEqual([])
    expect((await c.request("get_state")).data.isBashRunning).toBeFalse()
    await c.request("bash", { command: " " }, false)
    // Only the separate fixture owner sets the sandbox policy. The bridge
    // must never grant an approval or change the mode to run a command.
    owner.send({ type: "mode.set", payload: { mode: "auto_edit" } })
    await owner.until("mode.changed")
    if (snapshot.sandbox === "unavailable") {
      expect((await c.request("bash", { command: "pwd" }, false)).frame.error).toContain("interactive approval")
      return
    }
    const done = await c.request("bash", { command: "printf 'visible-result'; exit 7" })
    expect(done.data).toEqual({ output: "visible-result", exitCode: 7, cancelled: false, truncated: false })
    const hidden = await c.request("bash", { command: "printf 'hidden-result' >&2", excludeFromContext: true })
    expect(hidden.data).toMatchObject({ output: "hidden-result", exitCode: 0 })
    expect(calls).toHaveLength(0)
    const rows = (await c.request("get_messages")).data.messages
    expect(rows).toHaveLength(2)
    expect(rows[0]).toMatchObject({ role: "bashExecution", output: "visible-result", exitCode: 7 })
    expect(rows[1]).toMatchObject({ role: "bashExecution", excludeFromContext: true })
    await c.request("set_thinking_level", { level: "low" })
    await c.request("prompt", { message: "explain" })
    await c.until("agent_end")
    const content = calls[0]!.input.at(-1).content
    expect(content).toContain("visible-result")
    expect(content).not.toContain("hidden-result")
    expect(content).toEndWith("explain")
    await c.request("prompt", { message: "another" })
    await c.until("agent_end")
    expect(calls[1]!.input.at(-1).content).toBe("another")
  })
}, 40_000)

test("Prime daemon RPC streams Bash, cancels the process group and settles the original request ID", async () => {
  await isolated(async ({ connect, calls, ws }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const session_id = (await c.request("get_state")).data.activeSessionId
    const owner = connect(["rpc"])
    owner.send({ type: "session.attach", payload: { session_id } })
    const snapshot = (await owner.until("session.snapshot")).frame.payload
    owner.send({ type: "mode.set", payload: { mode: "ask" } })
    await owner.until("mode.changed")
    const blocked = await c.request("execute_bash", { command: "echo forbidden" }, false)
    expect(blocked.seen).toHaveLength(0)
    expect(blocked.frame.error).toContain("interactive approval")
    owner.send({ type: "mode.set", payload: { mode: "auto_edit" } })
    await owner.until("mode.changed")
    if (snapshot.sandbox === "unavailable") {
      await c.request("execute_bash_and_wait", { command: "pwd" }, false)
      return
    }
    const run = await c.request("execute_bash", {
      command: "printf ready; (sleep 1; printf leaked > leaked) & wait", transient: true, runId: "job-1",
    })
    expect(run.seen).toContainEqual(expect.objectContaining({
      type: "session_event", activeSessionId: session_id,
      event: expect.objectContaining({ type: "bash_start", runId: "job-1", transient: true, excludeFromContext: false }),
    }))
    expect((await c.next()).event).toEqual({ type: "bash_output", chunk: "ready" })
    expect((await c.request("get_state")).data.isBashRunning).toBeTrue()
    expect((await c.request("bash", { command: "echo busy" }, false)).frame.error).toContain("already running")
    await c.request("abort_bash")
    expect((await c.next()).event).toMatchObject({ type: "bash_end", runId: "job-1", transient: true, cancelled: true, exitCode: null })
    expect((await c.request("get_messages")).data.messages).toHaveLength(0)
    c.send({ type: "execute_bash_and_wait", id: 17, command: "printf pending; sleep 15" })
    expect((await c.request("get_state")).data.isBashRunning).toBeTrue()
    await c.request("abort_bash")
    const result = await c.next()
    expect(result).toMatchObject({ type: "response", command: "execute_bash_and_wait", id: 17, success: true, data: { cancelled: true } })
    expect(result.data.exitCode).toBeUndefined()
    await c.request("abort_bash")
    const ok = await c.request("execute_bash_and_wait", { command: "printf finished" })
    expect(ok.data).toEqual({ output: "finished", exitCode: 0, cancelled: false, truncated: false })
    await Bun.sleep(1100)
    expect(existsSync(join(ws, "leaked"))).toBeFalse()
    expect(calls).toHaveLength(0)
  })
}, 40_000)

test("Prime RPC compact stays responsive while the model is blocked and abort_compaction discards the attempt", async () => {
  await isolated(async ({ connect, calls, release }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    await c.request("prompt", { message: "keep this turn" })
    await c.until("agent_end")
    await c.request("abort_compaction")
    c.send({ type: "compact", id: "long", customInstructions: "wait" })
    expect(await c.next()).toMatchObject({ type: "compaction_start", customInstructions: "wait", reason: "requested" })
    for (let i = 0; i < 100 && calls.length < 2; i++) await Bun.sleep(25)
    expect(calls[1]?.input.at(-1).content).toBe("wait")
    expect((await c.request("get_state")).data).toMatchObject({ isCompacting: true, isStreaming: false })
    await c.request("refine", {}, false)
    await c.request("new_session", {}, false)
    await c.request("abort_compaction")
    const done = await c.until("response", "long")
    expect(done.frame).toMatchObject({ command: "compact", success: false, error: expect.stringContaining("aborted") })
    expect(done.seen).toContainEqual(expect.objectContaining({
      type: "compaction_end", customInstructions: "wait", aborted: true, willRetry: false,
    }))
    expect((await c.request("get_state")).data.isCompacting).toBeFalse()
    release()
    const success = await c.request("compact", { customInstructions: "keep the original request" })
    expect(success.seen.map(frame => frame.type)).toEqual(["compaction_start", "compaction_end"])
    expect(success.seen[1]).toMatchObject({ aborted: false, result: success.data })
    expect(success.data.summary).toContain("mock reply")
    expect(success.data.firstKeptEntryId).toMatch(/^[1-9]\d*$/)
    expect(success.data.tokensBefore).toBe(6)
    const summary = (await c.request("get_messages")).data.messages
    expect(summary).toHaveLength(1)
    expect(summary[0]).toMatchObject({ role: "compactionSummary", summary: success.data.summary,
      tokensBefore: 6, customInstructions: "keep the original request" })
    expect((await c.request("get_last_assistant_text")).data.text).toBeNull()
    expect(JSON.stringify(calls.at(-1)!.input)).toContain("keep this turn")
    await c.request("abort_compaction")
    await c.request("prompt", { message: "after compact" })
    await c.until("agent_end")
    expect(JSON.stringify(calls.at(-1)!.input)).toContain("mock reply")
  })
}, 40_000)

test("Prime RPC slash compact reports real model failure once and leaves no pending request", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(["--mode", "rpc", "--no-session"])
    await c.request("prompt", { message: "first" })
    await c.until("agent_end")
    await c.request("prompt", { message: "/compact fail" })
    const failed = await c.until("error")
    expect(failed.seen.map(e => e.type)).toEqual(["compaction_start", "compaction_end"])
    expect(failed.frame.message).toContain("fixture rejected")
    expect((await c.request("get_state")).data.isCompacting).toBeFalse()
  })
}, 30_000)

test("Prime RPC refine returns native proposals for review and never applies a model edit implicitly", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect()
    const session_id = (await c.request("get_state")).data.sessionId
    const empty = await c.request("refine", {}, false)
    expect(empty.frame.error).toContain("No conversation")
    await c.request("refine", { instructions: 5 }, false)
    expect(calls).toHaveLength(0)
    await c.request("prompt", { message: "remember to ask for review" })
    await c.until("agent_end")
    const plan = (await c.request("refine", { instructions: "  Focus on code review  " })).data
    expect(calls.at(-1)?.input.at(-1).content).toContain("<user_refine_instructions>\nFocus on code review\n</user_refine_instructions>")
    expect(plan).toMatchObject({
      status: "pending_review", requiresReview: true, appliedEdits: [], summary: "Review policy",
      rationale: "Repeated request", expectedOutcome: "Consistent response", scope: "local",
    })
    expect(plan.proposals).toHaveLength(1)
    expect(plan.proposals[0]).toMatchObject({ id: plan.id, entry_id: "rpc-review", action: "create" })
    expect(plan.proposals[0].diff).toContain("RPC-REVIEW-PENDING")
    const owner = connect(["rpc"])
    owner.send({ type: "session.attach", payload: { session_id } })
    await owner.until("session.snapshot")
    owner.send({ type: "refine.history" })
    expect((await owner.until("refine.revisions")).frame.payload.revisions).toEqual([])
    owner.send({ type: "prompt.inspect" })
    expect((await owner.until("prompt.instructions")).frame.payload.text).not.toContain("RPC-REVIEW-PENDING")
    owner.send({ type: "refine.apply", payload: { id: plan.id } })
    await owner.until("skills.state")
    owner.send({ type: "refine.history" })
    const revisions = (await owner.until("refine.revisions")).frame.payload.revisions
    expect(revisions).toHaveLength(1)
    await c.request("refine", { rollbackId: revisions[0].id, instructions: "edit" }, false)
    const preview = (await c.request("refine", { rollbackId: revisions[0].id })).data
    expect(preview).toMatchObject({ status: "pending_review", rollbackOf: revisions[0].id, appliedEdits: [] })
    expect(preview.proposals[0].diff).toContain("RPC-REVIEW-PENDING")
    owner.send({ type: "prompt.inspect" })
    expect((await owner.until("prompt.instructions")).frame.payload.text).toContain("RPC-REVIEW-PENDING")
    expect((await c.request("refine", { global: true, instructions: "Remember the workflow" })).data).toMatchObject({
      requiresReview: false, status: "no_changes", scope: "global", proposals: [], appliedEdits: [],
    })
    expect(calls.at(-1)?.input.at(-1).content).toContain("Remember the workflow")
  })
}, 40_000)
