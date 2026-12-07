import { homedir } from "node:os"
import { join } from "node:path"
import { manageMcp, MCP_HELP } from "./manage-mcp"
import { managePackage, PACKAGE_HELP } from "./manage-package"

export const MANAGE_HELP = `  pylon-agent mcp <add|list|get|remove>              Manage user MCP servers
  pylon-agent package <install|list|remove|update> [--local]   Manage user or project capability packages`

/** Accepts argv starting at the command group and leaves process exit to the CLI. */
export async function runManageCommand(argv: string[]): Promise<number> {
  try {
    const [group, ...args] = argv
    const home = process.env.PYLON_HOME ?? join(homedir(), ".pylon")
    const help = group === "mcp" ? MCP_HELP : PACKAGE_HELP
    if (group !== "mcp" && group !== "package") throw new Error(MANAGE_HELP)
    const separator = args.indexOf("--")
    const flags = separator < 0 ? args : args.slice(0, separator)
    if (!args.length || flags.some(flag => flag === "--help" || flag === "-h")) {
      console.log(help)
    } else {
      console.log(group === "mcp" ? manageMcp(home, args) : managePackage(home, args))
    }
    return 0
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error))
    return 1
  }
}
