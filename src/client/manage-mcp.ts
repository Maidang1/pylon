import { join } from "node:path"
import { isObject, readObject, withManagementLock, writeObject } from "./manage-store"

export const MCP_HELP = `Usage:
  pylon-agent mcp add <name> [--force] [--env CHILD=SOURCE] -- <command> [args...]
  pylon-agent mcp add <name> [--force] --url <http(s)://...> [--bearer-token-env-var NAME] [--header 'Name: value']
  pylon-agent mcp list
  pylon-agent mcp get <name>
  pylon-agent mcp remove <name>

Repeat --env or --header to set multiple values. SOURCE and the bearer token are read from the daemon environment.
Names must match [a-z0-9_-]{1,32}. --force replaces the whole server definition.`

const reloadHint = "Restart pylond with 'pylon-agent daemon restart' to apply this change to already-open workspaces."
const envName = /^[a-zA-Z_][a-zA-Z_0-9]*$/

function serverName(value?: string): string {
  if (!value || !/^[a-z0-9_-]{1,32}$/.test(value)) {
    throw new Error("MCP server names must match [a-z0-9_-]{1,32}.")
  }
  return value
}

function addOptions(args: string[]) {
  const separator = args.indexOf("--")
  const options = separator < 0 ? args : args.slice(0, separator)
  const command = separator < 0 ? undefined : args.slice(separator + 1)
  const seen = new Set<string>()
  const env = new Map<string, string>()
  const headers = new Map<string, string>()
  let url: string | undefined
  let force = false

  function addHeader(name: string, value: string) {
    if (!/^[!#$%&'*+.^_`|~0-9a-zA-Z-]+$/.test(name) || /[\r\n]/.test(value)) {
      throw new Error("Invalid HTTP header. Use --header 'Name: value'.")
    }
    const key = name.toLowerCase()
    if (["content-type", "accept", "mcp-session-id", "mcp-protocol-version"].includes(key)) {
      throw new Error(`pylond sets the ${name} header for the MCP transport.`)
    }
    if (headers.has(key)) throw new Error(`Duplicate HTTP header: ${name}`)
    headers.set(key, value)
  }

  for (let i = 0; i < options.length; i++) {
    const flag = options[i]!
    if (flag !== "--header" && flag !== "--env" && seen.has(flag)) throw new Error(`Duplicate option: ${flag}`)
    seen.add(flag)
    if (flag === "--force") {
      force = true
      continue
    }
    if (!["--env", "--header", "--bearer-token-env-var", "--url"].includes(flag)) {
      throw new Error(`Unknown MCP add option: ${flag}. See 'pylon-agent mcp --help'.`)
    }
    const value = options[++i]
    if (!value || value.startsWith("--")) throw new Error(`${flag} requires a value.`)
    switch (flag) {
      case "--url": {
        const parsed = URL.parse(value)
        if (!parsed || !/^https?:\/\//i.test(value) || !parsed.hostname || parsed.username || parsed.password) {
          throw new Error("--url requires an HTTP(S) URL without embedded credentials.")
        }
        url = value
        break
      }
      case "--bearer-token-env-var":
        if (!envName.test(value)) throw new Error(`${flag} requires an environment variable name.`)
        addHeader("authorization", "Bearer ${" + value + "}")
        break
      case "--header": {
        const colon = value.indexOf(":")
        if (colon < 1) throw new Error("Use --header 'Name: value'.")
        addHeader(value.slice(0, colon).trim(), value.slice(colon + 1).trim())
        break
      }
      case "--env": {
        const [child, source, extra] = value.split("=")
        if (!child || !source || extra !== undefined || !envName.test(child) || !envName.test(source)) {
          throw new Error("--env requires CHILD=SOURCE, both environment variable names.")
        }
        if (env.has(child)) throw new Error(`Duplicate child environment variable: ${child}`)
        env.set(child, "${" + source + "}")
        break
      }
    }
  }

  if (command) {
    if (!command[0]?.trim()) throw new Error("A stdio command is required after --.")
    if (url || headers.size) throw new Error("Use --url and header options only for HTTP servers.")
    const config = { type: "stdio", command: command[0], args: command.slice(1), ...(env.size && { env: Object.fromEntries(env) }) }
    return { force, config }
  }
  if (!url || env.size) throw new Error("Use --url for HTTP, or [--env CHILD=SOURCE] -- <command> [args...] for stdio.")
  return { force, config: { type: "http", url, ...(headers.size && { headers: Object.fromEntries(headers) }) } }
}

function readServers(path: string) {
  const config = readObject(path)
  const servers = config.mcpServers === undefined ? {} : config.mcpServers
  if (!isObject(servers)) throw new Error(`Expected mcpServers to be a JSON object in ${path}`)
  return { config, servers }
}

function transport(entry: unknown): string {
  if (!isObject(entry)) return "invalid"
  if (entry.type === "http" || entry.type === "streamable_http" || ("url" in entry && !("command" in entry))) return "http"
  return "stdio"
}

// A config can also be written by hand. Keep literal header/env credentials out of terminal output.
function displayEntry(entry: unknown): unknown {
  if (!isObject(entry)) return entry
  const result = { ...entry }
  for (const field of ["env", "headers"]) {
    const values = result[field]
    if (!isObject(values)) continue
    result[field] = Object.fromEntries(Object.entries(values).map(([key, value]) => [
      key, typeof value === "string" && /^(Bearer )?\$\{[A-Za-z_][A-Za-z_0-9]*\}$/.test(value) ? value : "[redacted]",
    ]))
  }
  return result
}

export function manageMcp(home: string, args: string[]): string {
  const [action, rawName, ...options] = args
  const path = join(home, "config.json")
  if (action === "list" && args.length === 1) {
    const { servers } = readServers(path)
    const names = Object.keys(servers).sort()
    return names.map(name => `${name}: ${transport(servers[name])}`).join("\n") || "No user-configured MCP servers."
  }
  if (action !== "add" && !((action === "get" || action === "remove") && args.length === 2)) throw new Error(MCP_HELP)
  const name = serverName(rawName)
  const missing = `User MCP server "${name}" was not found.`
  if (action === "get") {
    const { servers } = readServers(path)
    if (!Object.hasOwn(servers, name)) throw new Error(missing)
    return JSON.stringify({ [name]: displayEntry(servers[name]) }, null, 2)
  }

  const add = action === "add" ? addOptions(options) : undefined
  return withManagementLock(home, () => {
    const { config, servers } = readServers(path)
    const exists = Object.hasOwn(servers, name)
    let verb: string
    if (add) {
      if (exists && !add.force) throw new Error(`User MCP server "${name}" already exists. Use --force to replace it.`)
      config.mcpServers = { ...servers, [name]: add.config }
      verb = exists ? "Replaced" : "Added"
    } else {
      if (!exists) throw new Error(missing)
      delete servers[name]
      verb = "Removed"
    }
    writeObject(path, config)
    return `${verb} user MCP server "${name}".\n${reloadHint}`
  })
}
