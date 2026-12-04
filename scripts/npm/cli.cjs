#!/usr/bin/env node

const { spawnSync } = require("node:child_process")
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

  const result = spawnSync(binary, process.argv.slice(2), { stdio: "inherit" })
  if (result.error) {
    console.error(`Unable to start pylon-agent: ${result.error.message}`)
    return 1
  }
  if (result.signal) process.kill(process.pid, result.signal)
  return result.status ?? 1
}

process.exitCode = run()
