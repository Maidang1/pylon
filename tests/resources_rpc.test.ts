import { expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("Prime resources reflect the attached harness, visibility and actual model tool", async () => {
  await isolated(async ({ ws, connect, calls }) => {
    writeFileSync(join(ws, "AGENTS.md"), "Project guidance")
    mkdirSync(join(ws, ".pylon/prompts"), { recursive: true })
    writeFileSync(join(ws, ".pylon/prompts/greet.md"), "---\ndescription: Greet user\nargument-hint: name\n---\nTemplate body $1")
    for (const name of ["report", "invisible"]) {
      const dir = join(ws, ".pylon/skills", name)
      mkdirSync(dir, { recursive: true })
      writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: Local report\nuser-invocable: ${name === "report"}\n---\nPrivate body`)
    }
    const c = connect([...daemon, "--system-prompt", "定制说明", "--api-key", "resource-launch-secret"])
    const { sessionId } = (await c.request("get_state")).data
    await c.request("get_resource_snapshot", { activeSessionId: "other" }, false)
    const { data } = await c.request("get_resource_snapshot", { activeSessionId: sessionId })
    expect(data.contextFiles[0]).toMatchObject({ artifact: { type: "context_file", relativePath: "AGENTS.md", sessionId } })
    expect(data.prompts).toContainEqual(expect.objectContaining({ name: "greet", argumentHint: "name" }))
    const skill = data.skills.find((s: Frame) => s.name === "report")
    const digest = createHash("sha256").update([sessionId, "skill", skill.filePath].join("\0")).digest("hex").slice(0, 16)
    expect(skill).toMatchObject({ description: "Local report", sourceInfo: { scope: "project" }, artifact: { id: "artifact_" + digest } })
    expect(JSON.stringify(data)).not.toMatch(/invisible|Private body|Template body|resource-launch-secret/)
    const prompt = (await c.request("get_system_prompt")).data.systemPrompt
    expect(prompt).toContain("定制说明")
    expect(prompt).toContain("Project guidance")
    expect(prompt).not.toContain("resource-launch-secret")
    await c.request("get_tool_definition", {}, false)
    expect((await c.request("get_tool_definition", { name: "mcp.hidden" })).data).toEqual({})
    const { toolDefinition } = (await c.request("get_tool_definition", { name: "python_repl" })).data
    expect(toolDefinition).toMatchObject({ name: "python_repl", parameters: { required: ["code"] } })
    expect(calls).toHaveLength(0)
    await c.request("prompt", { message: "hello" })
    await c.until("agent_end")
    expect(calls[0]!.tools[0]).toMatchObject({ description: toolDefinition.description, parameters: toolDefinition.parameters })
    const limited = connect([...daemon, "--no-skills", "--no-prompt-templates", "--no-context-files"])
    expect((await limited.request("get_resource_snapshot")).data).toMatchObject({ skills: [], prompts: [], contextFiles: [] })
    expect((await limited.request("get_system_prompt")).data.systemPrompt).not.toContain("Project guidance")
  })
}, 30_000)

test("Prime MCP projections exclude untrusted and disabled servers, launch arguments and authorization", async () => {
  await isolated(async ({ ws, home, connect }) => {
    const config = join(home, "config.json")
    writeFileSync(config, JSON.stringify({ ...JSON.parse(readFileSync(config, "utf8")), mcpServers: {
      local: { command: "/usr/bin/false", args: ["mcp-argument-secret"] },
      disabled: { enabled: false, url: "https://invalid.test/?key=mcp-query-secret", headers: { Authorization: "mcp-header-secret" } },
    } }))
    writeFileSync(join(ws, ".mcp.json"), JSON.stringify({ mcpServers: { untrusted: { command: "/usr/bin/false" } } }))
    const c = connect(daemon)
    const { data } = await c.request("get_mcp_connections")
    expect(data.connections).toEqual([{ server: "local", label: "local", connected: false, usesOauth: false,
      transport: "stdio", authKind: "stdio", userDeclared: true, generic: true }])
    expect(data.services[0]).toMatchObject({ serviceId: "local", connectionIds: [], connectionStatus: "not_connected" })
    expect(data.credentials).toEqual([])
    expect(JSON.stringify([data, (await c.request("get_system_prompt")).data])).not.toMatch(/mcp-\w+-secret|\/usr\/bin\/false|invalid\.test/)
  })
}, 30_000)

test("Prime streams saved pages and searches only user and assistant text without switching sessions", async () => {
  await isolated(async ({ ws, connect }) => {
    const c = connect(daemon)
    const first = (await c.request("get_state")).data
    await c.request("prompt", { message: "Before 第一条" })
    await c.until("agent_end")
    await c.request("set_session_name", { name: "name-only" })
    await c.request("new_session")
    await c.request("prompt", { message: "another message" })
    await c.until("agent_end")
    const { sessionId: activeSessionId } = (await c.request("get_state")).data
    const page = await c.request("list_saved_sessions", { activeSessionId, limit: 1, scope: "current" })
    expect(page.data.remaining).toBe(1)
    expect(page.data.sessions[0].id).toBe(activeSessionId)
    expect(page.seen[0]).toEqual({ type: "session_list_item", id: page.frame.id, command: "list_saved_sessions", activeSessionId, session: page.data.sessions[0] })
    expect(page.seen.at(-1)).toMatchObject({ type: "session_list_progress", loaded: 1, total: 1, activeSessionId })
    const last = await c.request("list_saved_sessions", { cwd: ws, cursor: page.data.nextCursor, scope: "all" })
    expect(last.data.sessions[0]).toMatchObject({ path: first.sessionFile, id: first.sessionId, name: "name-only", firstMessage: "Before 第一条", messageCount: 2 })
    expect(last.data.remaining).toBe(0)
    expect(last.data).not.toHaveProperty("nextCursor")
    const find = async (query: string) => (await c.request("search_session_content", { query, sessionDir: dirname(first.sessionFile) })).data.sessionIds
    expect(await find("  bEFORE 第一条  ")).toEqual([first.sessionId])
    expect(await find("MOCK REPLY")).toHaveLength(2)
    expect(await find("name-only")).toEqual([])
    expect(await find("   ")).toEqual([])
    const emptyPage = await c.request("list_saved_sessions", { cwd: dirname(ws), scope: "current", limit: 1 })
    expect(emptyPage.data).toEqual({ sessions: [], remaining: 0 })
    expect(emptyPage.seen).toEqual([])
    await c.request("list_saved_sessions", { cwd: ws, cursor: "unknown" }, false)
    await c.request("search_session_content", {}, false)
    await c.request("search_session_content", { query: "mock", sessionDir: ws }, false)
    await c.request("list_saved_sessions", { cwd: ws, limit: -1 }, false)
    expect((await c.request("get_state")).data.sessionId).toBe(activeSessionId)
  })
}, 30_000)
