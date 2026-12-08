#!/usr/bin/env node

const { spawn } = require("node:child_process")
const { name, optionalDependencies, version } = require("./package.json")

const platformPackage = `${name}-${process.platform}-${process.arch}`

function run() {
  if (!(platformPackage in optionalDependencies)) {
    console.error(`pylon-agent does not support ${process.platform}/${process.arch}.`)
    return 1
  }

  let binary
  try {
    binary = require.resolve(`${platformPackage}/bin/pylon-agent`)
  } catch (error) {
    if (error.code !== "MODULE_NOT_FOUND") throw error
    console.error(`Missing ${platformPackage}@${version}. Reinstall ${name} with --include=optional.`)
    return 1
  }

  const args = process.argv.slice(2)
  if (process.execve) return process.execve(binary, [binary, ...args], process.env)
  // Older Node versions run a child in the same terminal. Forward signals sent
  // directly to the npm command and report the child's exit to its caller.
  const child = spawn(binary, args, { stdio: "inherit" })
  const signals = ["SIGINT", "SIGTERM", "SIGHUP", "SIGQUIT"]
  const handlers = new Map(signals.map(signal => [signal, () => child.kill(signal)]))
  for (const [signal, handler] of handlers) process.on(signal, handler)
  child.on("error", error => {
    console.error(`Unable to start pylon-agent: ${error.message}`)
    process.exitCode = 1
  })
  child.on("close", (status, signal) => {
    for (const [name, handler] of handlers) process.off(name, handler)
    if (signal) process.kill(process.pid, signal)
    else process.exitCode = status ?? 1
  })
}

process.exitCode = run()
