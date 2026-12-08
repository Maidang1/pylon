import { resolve } from "node:path"

// Tests always exercise the native launcher, including release-bundle overrides.
export const cliBinary = resolve(process.env.PYLON_CLI_BINARY ?? resolve(import.meta.dir, "../../zig/zig-out/bin/pylon-agent"))
