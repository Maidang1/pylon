import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs"
import { randomUUID } from "node:crypto"
import { join } from "node:path"

export function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value)
}

export function readObject(path: string): Record<string, unknown> {
  let raw: string
  try {
    raw = readFileSync(path, "utf8")
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return {}
    throw error
  }
  let value: unknown
  try {
    value = JSON.parse(raw)
  } catch {
    throw new Error(`Invalid JSON in ${path}`)
  }
  if (!isObject(value)) throw new Error(`Expected a JSON object in ${path}`)
  return value
}

export function writeObject(path: string, value: object): void {
  const temp = path + "." + randomUUID() + ".tmp"
  try {
    writeFileSync(temp, JSON.stringify(value, null, 2) + "\n", { flag: "wx", mode: 0o600 })
    renameSync(temp, path)
  } finally {
    rmSync(temp, { force: true })
  }
}

export function withManagementLock<T>(home: string, change: () => T): T {
  mkdirSync(home, { recursive: true, mode: 0o700 })
  const lock = join(home, ".manage-lock")
  try {
    mkdirSync(lock, { mode: 0o700 })
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error
    throw new Error(`Management lock exists at ${lock}. Retry after the other command finishes, or remove the empty lock directory if it was interrupted.`)
  }
  try {
    return change()
  } finally {
    rmSync(lock, { recursive: true })
  }
}
