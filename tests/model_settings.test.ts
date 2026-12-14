import { expect, test } from "bun:test"
import { writeFileSync } from "node:fs"
import { join } from "node:path"
import { editor } from "./helpers/prompt-terminal"

type Client = Awaited<ReturnType<typeof editor>>
const config = { provider: "responses", model: "gpt-5.4", service_tier: "default", reasoning_effort: "medium" }
function submit(t: Client, text: string) {
  t.paste(text)
  t.key("\r")
}
function confirm(t: Client, fields: Record<string, unknown>) {
  t.send("rpc.flushed", { request_id: "config.save" })
  t.send("config.snapshot", { ...config, ...fields })
}

test("thinking filter, cancel, wrap and Space apply only a supported choice", async () => {
  const t = await editor()
  try {
    t.send("config.snapshot", config)
    await t.seen("gpt-5.4 medium")
    submit(t, "/thinking")
    await t.seen("Select thinking level")
    await t.seen("✓  medium")
    t.paste("nomatch")
    await t.seen("No matching levels")
    t.key("\r\x03")
    await t.seen("Select thinking level", false)
    expect(t.count("config.set")).toBe(0)
    submit(t, "/effort")
    await t.seen("Select thinking level")
    t.paste("DEEP")
    await t.seen("Moderate reasoning", false)
    t.key("\x1b[A ")
    expect(await t.request("config.set")).toEqual({ reasoning_effort: "xhigh" })
    t.send("config.snapshot", config)
    await t.seen("Thinking level: xhigh", false)
    confirm(t, { reasoning_effort: "xhigh" })
    await t.seen("Thinking level: xhigh")
    submit(t, "/effort h")
    await t.seen("Thinking level 'h' unavailable")
    submit(t, "/thinking MAX")
    await t.seen("Thinking level 'max' unavailable")
    expect(t.count("config.set")).toBe(1)
    submit(t, "/thinking OFF")
    expect(await t.request("config.set", 2)).toEqual({ reasoning_effort: "none" })
  } finally { await t.close() }
}, 20_000)

test("fast toggles priority/default in launch scope and tier checks the endpoint", async () => {
  const t = await editor("", "", undefined, { model: config.model })
  try {
    t.send("config.snapshot", config)
    await t.seen("gpt-5.4 medium")
    submit(t, "/fast")
    expect(await t.request("config.set")).toEqual({ service_tier: "priority", session_only: true })
    confirm(t, { provider_id: "responses", service_tier: "priority", session_only: true })
    await t.seen("Fast mode: on (session only)")
    await t.seen("gpt-5.4 medium fast")
    submit(t, "/fast")
    expect(await t.request("config.set", 2)).toEqual({ service_tier: "default", session_only: true })
    confirm(t, { provider_id: "responses", session_only: true })
    await t.seen("Fast mode: off")
    submit(t, "/tier FLEX")
    expect(await t.request("config.set", 3)).toEqual({ service_tier: "flex", session_only: true })
    confirm(t, { provider_id: "responses", service_tier: "flex", session_only: true })
    await t.seen("gpt-5.4 medium flex")
    t.send("config.snapshot", { ...config, base_url: "https://chatgpt.com/backend-api/codex" })
    await t.seen("gpt-5.4 medium flex", false)
    submit(t, "/tier flex")
    await t.seen("Service tier 'flex' is not available")
    expect(t.count("config.set")).toBe(3)
  } finally { await t.close() }
}, 20_000)

test("local declarations work at startup, unknown and disabled models do not invent levels", async () => {
  const t = await editor("", "", root => {
    writeFileSync(join(root, "models.json"), JSON.stringify({ providers: { responses: { models: [
      { id: "limited", reasoning_levels: ["low", "high", "bogus"] },
      { id: "disabled", reasoning: false },
    ] } } }))
  })
  try {
    t.send("config.snapshot", { ...config, model: "limited" })
    await t.seen("limited")
    submit(t, "/effort medium")
    await t.seen("Available: default, low, high")
    submit(t, "/fast")
    await t.seen("Fast mode unavailable")
    t.send("config.snapshot", { ...config, model: "disabled" })
    await t.seen("disabled")
    submit(t, "/thinking")
    await t.seen("does not support thinking")
    t.send("config.snapshot", { ...config, model: "private-model" })
    await t.seen("private-model")
    submit(t, "/effort high")
    await t.seen("Thinking levels unknown")
    expect(t.count("config.models.list")).toBe(0)
    expect(t.count("config.set")).toBe(0)
    submit(t, "/effort default")
    expect(await t.request("config.set")).toEqual({ reasoning_effort: "default" })
  } finally { await t.close() }
}, 20_000)

test("custom selection keys, tier inspection, and incomplete replies keep choices honest", async () => {
  const t = await editor("", "", root => {
    writeFileSync(join(root, "keybindings.json"), JSON.stringify({
      "tui.select.confirm": "ctrl+y", "app.clear": "ctrl+g",
    }))
  })
  try {
    t.send("config.snapshot", config)
    await t.seen("gpt-5.4 medium")
    submit(t, "/tier")
    await t.seen("Service tier: default (available: default, flex, priority, auto)")
    await t.seen("/tier · 选择选项")
    t.key("\x15")
    await t.seen("Ask Pylon to do anything")
    submit(t, "/effort")
    await t.seen("Select thinking level")
    t.key("\x07")
    await t.seen("Select thinking level", false)
    submit(t, "/thinking")
    await t.seen("Select thinking level")
    t.key("\x1b[6~\x19")
    expect(await t.request("config.set")).toEqual({ reasoning_effort: "xhigh" })
    t.send("rpc.flushed", { request_id: "config.save" })
    t.send("config.snapshot", { provider: "responses", model: config.model })
    await t.seen("did not confirm the model setting")
    expect(t.frame()).not.toContain("Thinking level: xhigh")
  } finally { await t.close() }
}, 20_000)
