import { cliBinary } from "./helpers/cli"
import { afterEach, beforeEach, expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, readlinkSync, renameSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"

const binary = cliBinary
let root: string, home: string, kit: string
beforeEach(() => {
  root = mkdtempSync("/tmp/pylon-native-manage-")
  home = join(root, "home")
  kit = join(root, "kit")
  mkdirSync(home)
  mkdirSync(join(kit, "skills", "review"), { recursive: true })
  writeFileSync(join(kit, "skills", "review", "SKILL.md"), "# Review\n")
})
afterEach(() => rmSync(root, { recursive: true, force: true }))
function cli(...args: string[]) {
  const result = Bun.spawnSync([binary, ...args], {
    cwd: root,
    // Management must work in an installed runtime with no Bun, Node, Python or shell on PATH.
    env: { ...process.env, PYLON_HOME: home, PATH: "" }, stdout: "pipe", stderr: "pipe",
  })
  return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() }
}
function snapshot(base = home) {
  const name = readdirSync(join(base, "packages")).find(name => /^[a-f0-9]{64}$/.test(name))!
  return join(base, "packages", name)
}

test("native management has no language-runtime dependency and preserves child argv", () => {
  expect(cli("mcp", "--help").out).toContain("CHILD=SOURCE")
  expect(cli("mcp", "add", "fixture", "--env", "TOKEN=SOURCE", "--", "node", "--help", "", "two words").code).toBe(0)
  const config = JSON.parse(readFileSync(join(home, "config.json"), "utf8"))
  expect(config.mcpServers.fixture).toEqual({ type: "stdio", command: "node", args: ["--help", "", "two words"], env: { TOKEN: "${SOURCE}" } })
  expect(cli("mcp", "list").out.trim()).toBe("fixture: stdio")
  expect(cli("package", "install", "./kit").code).toBe(0)
  expect(cli("package", "list").out).toContain("skills/review")
})

test("failed link reconciliation restores the previous package and removes newly created links", () => {
  expect(cli("package", "install", "./kit").code).toBe(0)
  const installed = snapshot()
  const receipt = readFileSync(join(installed, "receipt.json"), "utf8")
  writeFileSync(join(kit, "skills", "review", "SKILL.md"), "# New version\n")
  mkdirSync(join(kit, "skills", "extra"))
  writeFileSync(join(kit, "skills", "extra", "SKILL.md"), "# Extra\n")
  mkdirSync(join(kit, "prompts"))
  writeFileSync(join(kit, "prompts", "next.md"), "# Next\n")
  // Preflight sees no next.md. Publishing it fails after the snapshot swap and extra skill link.
  symlinkSync(join(root, "missing-directory"), join(home, "prompts"))
  expect(cli("package", "update", "./kit").code).toBe(1)
  expect(readFileSync(join(home, "skills", "review", "SKILL.md"), "utf8")).toBe("# Review\n")
  expect(readFileSync(join(installed, "receipt.json"), "utf8")).toBe(receipt)
  expect(existsSync(join(home, "skills", "extra"))).toBe(false)
  expect(readdirSync(join(home, "packages")).filter(name => name.startsWith(".change-"))).toEqual([])
  unlinkSync(join(home, "prompts"))
  expect(cli("package", "update", "./kit").code).toBe(0)
  expect(readFileSync(join(home, "skills", "review", "SKILL.md"), "utf8")).toBe("# New version\n")
})

test("native project receipts preserve the previous JSON/SHA256 content format", () => {
  expect(cli("package", "install", "./kit", "--local").code).toBe(0)
  const installed = snapshot(join(root, ".pylon"))
  const receipt = JSON.parse(readFileSync(join(installed, "receipt.json"), "utf8"))
  const bytes = Buffer.from("# Review\n")
  const hash = createHash("sha256").update(JSON.stringify(["directory", ""]))
    .update(JSON.stringify(["file", "SKILL.md", false, bytes.length])).update(bytes).digest("hex")
  expect(receipt).toEqual({ source: "./kit", resources: ["skills/review"], hashes: { "skills/review": hash } })
  expect(installed.endsWith(createHash("sha256").update("./kit").digest("hex"))).toBe(true)
  writeFileSync(join(root, ".pylon", "skills", "review", "notes.md"), "Keep these notes")
  expect(cli("package", "update", "--local").err).toContain("Locally edited")
  rmSync(kit, { recursive: true })
  expect(cli("package", "remove", "./kit", "--local").out).toContain("Kept locally replaced entry")
  expect(lstatSync(join(root, ".pylon", "skills", "review")).isDirectory()).toBe(true)
  expect(readFileSync(join(root, ".pylon", "skills", "review", "notes.md"), "utf8")).toBe("Keep these notes")
})

test("update all attempts later packages and reports successes alongside failures", () => {
  const a = join(root, "a.md"), z = join(root, "z.md")
  writeFileSync(a, "old a"); writeFileSync(z, "old z")
  expect(cli("package", "install", a).code).toBe(0)
  expect(cli("package", "install", z).code).toBe(0)
  unlinkSync(a); writeFileSync(z, "new z")
  const result = cli("package", "update")
  expect(result.code).toBe(1)
  expect(result.err).toContain("Updated ")
  expect(result.err).toContain("Local package source was not found")
  expect(readFileSync(join(home, "prompts", "z.md"), "utf8")).toBe("new z")
})

test("project snapshots stay movable and reject a symlink into personal capabilities", () => {
  expect(cli("package", "install", "./kit", "--local").code).toBe(0)
  const old = root
  root += "-moved"
  renameSync(old, root)
  home = join(root, "home")
  expect(readlinkSync(join(root, ".pylon", "skills", "review")).startsWith("../")).toBe(true)
  expect(cli("package", "list", "--local").out.split("\n")[0]).toBe("./kit")
  expect(cli("package", "update", "--local").code).toBe(0)
  expect(cli("package", "remove", "./kit", "--local").code).toBe(0)
  rmSync(join(root, ".pylon", "skills"), { recursive: true })
  mkdirSync(join(home, "skills"))
  symlinkSync(join(home, "skills"), join(root, ".pylon", "skills"))
  expect(cli("package", "install", "./kit", "--local").err).toContain("must not be a symlink")
  expect(existsSync(join(home, "skills", "review"))).toBe(false)
})

test("management lock and malformed config never clobber existing bytes", () => {
  const path = join(home, "config.json")
  for (const raw of ["{", "null", '{"mcpServers":42}']) {
    writeFileSync(path, raw)
    expect(cli("mcp", "add", "test", "--", "node").code).toBe(1)
    expect(readFileSync(path, "utf8")).toBe(raw)
    expect(existsSync(join(home, ".manage-lock"))).toBe(false)
  }
  writeFileSync(path, "{}")
  mkdirSync(join(home, ".manage-lock"))
  expect(cli("mcp", "add", "test", "--", "node").err).toContain("Management lock exists")
  expect(readFileSync(path, "utf8")).toBe("{}")
})


test("MCP HTTP validation, header normalization and redaction preserve stored values", () => {
  const path = join(home, "config.json")
  writeFileSync(path, '{"model":"mine"}')
  const url = "HTTPS://Example.test:443/mcp?q=two words"
  expect(cli("mcp", "add", "remote", "--url", url, "--bearer-token-env-var", "TOKEN",
    "--header", "\u00a0X-Team : dev:tools\u3000", "--header", "X-Literal: private-value").code).toBe(0)
  const bytes = readFileSync(path, "utf8")
  expect(JSON.parse(bytes)).toEqual({ model: "mine", mcpServers: { remote: {
    type: "http", url, headers: { authorization: "Bearer ${TOKEN}", "x-team": "dev:tools", "x-literal": "private-value" },
  } } })
  const displayed = cli("mcp", "get", "remote")
  expect(displayed.code).toBe(0)
  expect(JSON.parse(displayed.out).remote.headers).toEqual({ authorization: "Bearer ${TOKEN}", "x-team": "[redacted]", "x-literal": "[redacted]" })
  expect(displayed.out + displayed.err).not.toContain("private-value")
  expect(readFileSync(path, "utf8")).toBe(bytes)
  for (const options of [
    ["--url", "https://user@test"], ["--url", "http://[bad]"],
    ["--url", "http://999.1"], ["--url", "http://test:65536"], ["--url", "http://a%20b"],
    ["--url", "http://a\u00a0b.test"], ["--url", "http://a%E3%80%80b.test"],
    ["--url", "https://test", "--header", "X: one\r\ntwo"],
    ["--url", "https://test", "--header", "Accept: text/plain"],
    ["--url", "https://test", "--header", "X: one", "--header", "x: two"],
    ["--url", "https://test", "--header", "Authorization: literal", "--bearer-token-env-var", "TOKEN"],
  ]) {
    expect(cli("mcp", "add", "remote", "--force", ...options).code).toBe(1)
    expect(readFileSync(path, "utf8")).toBe(bytes)
    expect(existsSync(join(home, ".manage-lock"))).toBe(false)
  }
})

test("project directory guards reject dangling symlinks before any operation", () => {
  for (const part of ["", "packages", "skills", "prompts"]) {
    const local = join(root, ".pylon")
    if (part) mkdirSync(local)
    const link = join(local, part)
    const missing = join(root, `missing-${part}`)
    symlinkSync(missing, link)
    for (const args of [["list"], ["install", "./kit"], ["update"], ["remove", "./kit"]]) {
      const result = cli("package", ...args, "--local")
      expect(result.code).toBe(1)
      expect(result.err).toContain("must not be a symlink")
      expect(existsSync(missing)).toBe(false)
      expect(readlinkSync(link)).toBe(missing)
    }
    rmSync(local, { recursive: true, force: true })
  }
})

test("project snapshot hashes use JavaScript UTF-16 filename ordering", () => {
  const skill = join(kit, "skills", "review")
  const names = ["SKILL.md", "\ue000.txt", "\u{10000}.txt"]
  for (const name of names.slice(1)) writeFileSync(join(skill, name), name)
  expect(cli("package", "install", "./kit", "--local").code).toBe(0)
  const installed = snapshot(join(root, ".pylon"))
  const receipt = JSON.parse(readFileSync(join(installed, "receipt.json"), "utf8"))
  const hash = createHash("sha256").update(JSON.stringify(["directory", ""]))
  for (const name of names.sort()) {
    const bytes = readFileSync(join(skill, name))
    hash.update(JSON.stringify(["file", name, false, bytes.length])).update(bytes)
  }
  const expected = hash.digest("hex")
  expect(receipt.hashes["skills/review"]).toBe(expected)
  writeFileSync(join(installed, "receipt.json"), JSON.stringify({ ...receipt, hashes: { "skills/review": expected } }))
  expect(cli("package", "update", "--local").code).toBe(0)
})

test("update detaches dropped edited resources and remove keeps replacements", () => {
  mkdirSync(join(kit, "prompts"))
  writeFileSync(join(kit, "prompts", "old.md"), "old")
  expect(cli("package", "install", "./kit", "--local").code).toBe(0)
  const local = join(root, ".pylon")
  const prompt = join(local, "prompts", "old.md")
  writeFileSync(prompt, "my edit")
  unlinkSync(join(kit, "prompts", "old.md"))
  expect(cli("package", "update", "./kit", "--local").out).toContain("Kept locally replaced entry")
  expect(lstatSync(prompt).isFile()).toBe(true)
  expect(readFileSync(prompt, "utf8")).toBe("my edit")
  const link = join(local, "skills", "review")
  unlinkSync(link)
  symlinkSync(join(root, "not-there"), link)
  expect(cli("package", "remove", "./kit", "--local").out).toContain("Kept locally replaced entry")
  expect(readlinkSync(link)).toBe(join(root, "not-there"))
  expect(readFileSync(prompt, "utf8")).toBe("my edit")
})

test("project executable edits and added symlinks survive uninstall", () => {
  const script = join(kit, "skills", "review", "run.py")
  writeFileSync(script, "print('ok')")
  chmodSync(script, 0o644)
  expect(cli("package", "install", "./kit", "--local").code).toBe(0)
  const skill = join(root, ".pylon", "skills", "review")
  chmodSync(join(skill, "run.py"), 0o755)
  symlinkSync("missing-notes", join(skill, "notes"))
  expect(cli("package", "update", "--local").err).toContain("Locally edited")
  expect(cli("package", "remove", "./kit", "--local").code).toBe(0)
  expect(lstatSync(skill).isDirectory()).toBe(true)
  expect(lstatSync(join(skill, "run.py")).mode & 0o111).not.toBe(0)
  expect(readlinkSync(join(skill, "notes"))).toBe("missing-notes")
})

test("failed snapshot copy leaves receipts, links and locks unchanged", () => {
  expect(cli("package", "install", "./kit").code).toBe(0)
  const installed = snapshot()
  const bytes = readFileSync(join(installed, "receipt.json"), "utf8")
  const link = readlinkSync(join(home, "skills", "review"))
  symlinkSync("missing", join(kit, "skills", "review", "broken"))
  expect(cli("package", "update", "./kit").code).toBe(1)
  expect(readFileSync(join(installed, "receipt.json"), "utf8")).toBe(bytes)
  expect(readFileSync(join(home, "skills", "review", "SKILL.md"), "utf8")).toBe("# Review\n")
  expect(readlinkSync(join(home, "skills", "review"))).toBe(link)
  expect(readdirSync(join(home, "packages")).filter(name => name.startsWith(".change-"))).toEqual([])
  expect(existsSync(join(home, ".manage-lock"))).toBe(false)
})

test("package mutations respect the shared user lock and the separate project lock", () => {
  expect(cli("package", "install", "./kit").code).toBe(0)
  const receipt = readFileSync(join(snapshot(), "receipt.json"), "utf8")
  const lock = join(home, ".manage-lock")
  mkdirSync(lock)
  for (const args of [["install", "./kit"], ["update", "./kit"], ["update"], ["remove", "./kit"]]) {
    expect(cli("package", ...args).err).toContain("Management lock exists")
    expect(lstatSync(lock).isDirectory()).toBe(true)
    expect(readFileSync(join(snapshot(), "receipt.json"), "utf8")).toBe(receipt)
  }
  expect(cli("package", "list").code).toBe(0)
  expect(cli("mcp", "list").code).toBe(0)
  expect(cli("package", "install", "./kit", "--local").code).toBe(0)
  const localLock = join(root, ".pylon", ".manage-lock")
  mkdirSync(localLock)
  expect(cli("package", "remove", "./kit", "--local").err).toContain("Management lock exists")
  rmSync(localLock, { recursive: true })
  expect(cli("package", "remove", "./kit", "--local").code).toBe(0)
  rmSync(lock, { recursive: true })
  expect(cli("package", "remove", "./kit").code).toBe(0)
})


test("project directories cannot alias the user store through live symlinks", () => {
  const personal = join(root, "personal")
  mkdirSync(personal)
  writeFileSync(join(personal, "sentinel"), "do not touch")
  for (const part of ["", "packages", "skills", "prompts"]) {
    const local = join(root, ".pylon")
    if (part) mkdirSync(local)
    symlinkSync(personal, join(local, part))
    expect(cli("package", "install", "./kit", "--local").err).toContain("must not be a symlink")
    expect(readdirSync(personal)).toEqual(["sentinel"])
    expect(readFileSync(join(personal, "sentinel"), "utf8")).toBe("do not touch")
    rmSync(local, { recursive: true, force: true })
  }
  home = join(root, ".pylon")
  expect(cli("package", "install", "./kit", "--local").err).toContain("also PYLON_HOME")
  expect(existsSync(home)).toBe(false)
})


test("MCP URL authority cases agree with the previous URL parser", () => {
  for (const url of [
    "https://test", "http://localhost:0/a b?q=x#y", "http://[::1]:65535/mcp",
    "http://@test", "http://:@test", "https:///test/path", "http://127.1",
    "http://0x7f000001", "http://test/path@user", "https://例子.test",
    "http://test:", "http://test:000000000000000000000000000080",
    "https://", "http://user@test", "http://a%20b", "http://test:65536",
    "http://[bad]", "http://[::1]x", "http://[fe80::1%eth0]",
    "http://999.1", "http://1.2.3.4.5", "http://test.123", "http://%zz",
  ]) {
    const parsed = URL.parse(url)
    const accepted = !!(parsed && /^https?:\/\//i.test(url) && parsed.hostname && !parsed.username && !parsed.password)
    const result = cli("mcp", "add", "url", "--force", "--url", url)
    expect(result.code).toBe(accepted ? 0 : 1)
    if (accepted) expect(JSON.parse(readFileSync(join(home, "config.json"), "utf8")).mcpServers.url.url).toBe(url)
  }
})

test("handwritten MCP credentials are redacted without resolving references", () => {
  const path = join(home, "config.json")
  const bytes = JSON.stringify({ mcpServers: { handmade: {
    command: "node", env: { TOKEN: "literal-env-value", REF: "${HOME}", N: 42 },
    headers: { reference: "Bearer ${HOME}", invalid: "${KEY} suffix", literal: "literal-header-value", nil: null },
  } } })
  writeFileSync(path, bytes)
  const result = cli("mcp", "get", "handmade")
  expect(result.code).toBe(0)
  expect(JSON.parse(result.out).handmade).toEqual({ command: "node",
    env: { TOKEN: "[redacted]", REF: "${HOME}", N: "[redacted]" },
    headers: { reference: "Bearer ${HOME}", invalid: "[redacted]", literal: "[redacted]", nil: "[redacted]" },
  })
  expect(readFileSync(path, "utf8")).toBe(bytes)
})
