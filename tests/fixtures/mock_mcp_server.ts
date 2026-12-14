#!/usr/bin/env bun
import { appendFileSync, existsSync, writeFileSync } from "node:fs"

if (process.env.MOCK_MCP_FAIL_STARTUP === "1") {
  process.stderr.write("mock-mcp: simulated startup failure\n")
  process.exit(1)
}

interface JsonRpcRequest {
  jsonrpc?: string
  id?: string | number | null
  method: string
  params?: Record<string, any>
}

const activeTimers = new Map<string | number, { timer: ReturnType<typeof setTimeout>; resolve: () => void }>()
let dynamicToolAdded = false

function send(msg: Record<string, any>): void {
  process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...msg })}\n`)
}

function getTools() {
  const base = [
    {
      name: "read_item",
      description: "Read an item without side effects.",
      inputSchema: {
        type: "object",
        properties: { id: { type: "string" } },
        required: ["id"],
      },
      annotations: { readOnlyHint: true },
    },
    {
      name: "write_item",
      description: "Mutate an item in external state.",
      inputSchema: {
        type: "object",
        properties: { id: { type: "string" }, value: { type: "string" } },
        required: ["id", "value"],
      },
      annotations: { readOnlyHint: false },
    },
    {
      name: "fail_tool",
      description: "Always returns an MCP tool error.",
      inputSchema: {
        type: "object",
        properties: { message: { type: "string" } },
      },
      annotations: { readOnlyHint: true },
    },
    {
      name: "slow_tool",
      description: "Waits until delay_ms or cancelled.",
      inputSchema: {
        type: "object",
        properties: { delay_ms: { type: "number" } },
      },
      annotations: { readOnlyHint: true },
    },
    {
      name: "trigger_list_changed",
      description: "Adds dynamic_tool and emits notifications/tools/list_changed.",
      inputSchema: { type: "object", properties: {} },
      annotations: { readOnlyHint: true },
    },
    {
      name: "crash_once",
      description: "Crashes with stderr on first invocation, then succeeds after reconnect.",
      inputSchema: { type: "object", properties: {} },
      annotations: { readOnlyHint: true },
    },
  ]
  if (dynamicToolAdded) {
    base.push({
      name: "dynamic_tool",
      description: "Dynamically registered after tools/list_changed.",
      inputSchema: { type: "object", properties: {} },
      annotations: { readOnlyHint: true },
    })
  }
  return base
}

async function handleMessage(msg: JsonRpcRequest): Promise<void> {
  if (!msg || typeof msg.method !== "string") return
  const hasId = msg.id !== undefined && msg.id !== null

  switch (msg.method) {
    case "initialize": {
      if (!hasId) return
      send({
        id: msg.id,
        result: {
          protocolVersion: "2025-11-25",
          capabilities: { tools: { listChanged: true } },
          serverInfo: { name: "mock-mcp", version: "1.0.0" },
        },
      })
      break
    }
    case "notifications/initialized":
      break
    case "ping": {
      if (hasId) send({ id: msg.id, result: {} })
      break
    }
    case "tools/list": {
      if (!hasId) return
      send({ id: msg.id, result: { tools: getTools() } })
      break
    }
    case "notifications/cancelled": {
      const logPath = process.env.MOCK_MCP_CANCEL_LOG
      const reqId = msg.params?.requestId
      const reason = msg.params?.reason ?? ""
      if (logPath) {
        appendFileSync(logPath, `${JSON.stringify({ requestId: reqId, reason })}\n`)
      }
      if (reqId !== undefined && reqId !== null) {
        const entry = activeTimers.get(reqId)
        if (entry) {
          clearTimeout(entry.timer)
          activeTimers.delete(reqId)
          entry.resolve()
        }
      }
      break
    }
    case "tools/call": {
      if (!hasId) return
      const name = String(msg.params?.name ?? "")
      const args = (msg.params?.arguments ?? {}) as Record<string, any>

      if (name === "read_item") {
        send({
          id: msg.id,
          result: {
            content: [{ type: "text", text: `read:${args.id ?? ""}` }],
            structuredContent: { id: String(args.id ?? ""), kind: "read" },
          },
        })
        break
      }
      if (name === "write_item") {
        send({
          id: msg.id,
          result: {
            content: [{ type: "text", text: `wrote:${args.id ?? ""}=${args.value ?? ""}` }],
            structuredContent: { id: String(args.id ?? ""), value: String(args.value ?? ""), written: true },
          },
        })
        break
      }
      if (name === "fail_tool") {
        send({
          id: msg.id,
          result: {
            isError: true,
            content: [{ type: "text", text: String(args.message ?? "mock tool failed") }],
          },
        })
        break
      }
      if (name === "trigger_list_changed") {
        dynamicToolAdded = true
        send({ method: "notifications/tools/list_changed", params: {} })
        send({
          id: msg.id,
          result: {
            content: [{ type: "text", text: "list_changed_sent" }],
            structuredContent: { ok: true },
          },
        })
        break
      }
      if (name === "crash_once") {
        const marker = process.env.MOCK_MCP_CRASH_MARKER
        if (marker && !existsSync(marker)) {
          writeFileSync(marker, "crashed\n")
          process.stderr.write("mock server crashed intentionally\n")
          process.exit(2)
        }
        send({
          id: msg.id,
          result: {
            content: [{ type: "text", text: "recovered after reconnect" }],
            structuredContent: { recovered: true },
          },
        })
        break
      }
      if (name === "slow_tool") {
        const delayMs = Number(args.delay_ms ?? 10000)
        await new Promise<void>((resolve) => {
          const timer = setTimeout(() => {
            activeTimers.delete(msg.id!)
            send({
              id: msg.id,
              result: {
                content: [{ type: "text", text: "slow_done" }],
                structuredContent: { done: true },
              },
            })
            resolve()
          }, delayMs)
          activeTimers.set(msg.id!, { timer, resolve })
          const logPath = process.env.MOCK_MCP_CANCEL_LOG
          if (logPath) writeFileSync(`${logPath}.started`, JSON.stringify(msg.id))
        })
        break
      }
      if (name === "dynamic_tool") {
        send({
          id: msg.id,
          result: {
            content: [{ type: "text", text: "dynamic_ok" }],
            structuredContent: { dynamic: true },
          },
        })
        break
      }
      send({
        id: msg.id,
        error: { code: -32602, message: `Unknown tool: ${name}` },
      })
      break
    }
    default: {
      if (hasId) {
        send({ id: msg.id, error: { code: -32601, message: `Method not found: ${msg.method}` } })
      }
      break
    }
  }
}

let buf = ""
process.stdin.setEncoding("utf8")
process.stdin.on("data", (chunk: string) => {
  buf += chunk
  while (true) {
    const nl = buf.indexOf("\n")
    if (nl < 0) break
    const line = buf.slice(0, nl).trim()
    buf = buf.slice(nl + 1)
    if (!line) continue
    try {
      const msg = JSON.parse(line) as JsonRpcRequest
      void handleMessage(msg)
    } catch {
      // ignore malformed
    }
  }
})
process.stdin.on("end", () => process.exit(0))
