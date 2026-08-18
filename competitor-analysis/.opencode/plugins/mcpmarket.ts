// MCPmarket plugin for opencode — port of the Claude Code "mcpmarket-me"
// plugin (https://github.com/knoxgraeme/mcpmarket-plugin).
//
// Maps the Claude Code plugin surface onto opencode:
//   SessionStart hook            -> this module's top-level code (fire-and-forget
//                                    baseline skill sync via shared/sync.sh)
//   PostToolUse/PostToolUseFailure
//     hooks, matcher "Skill"     -> "tool.execute.after" hook (shared/skill-invocation.sh)
//   .mcp.json (mcpServers)       -> opencode.json "mcp" (read by the bash scripts;
//                                    .mcp.json is honored as a legacy fallback)
//   CLAUDE_PLUGIN_OPTION_*       -> MCPMARKET_TOKEN / MCPMARKET_TOOLKIT_URL /
//                                    MCPMARKET_API_URL env overrides
//
// The plugin file lives at <root>/.opencode/plugins/mcpmarket.ts and is
// auto-loaded by opencode; no entry in the "plugin" array is needed.
// Requirements: bash + node + curl on PATH (Git Bash / WSL on Windows).

import type { Plugin } from "@opencode-ai/plugin"
import { spawn } from "node:child_process"
import path from "node:path"
import { fileURLToPath } from "node:url"

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")

function runBash(script: string, input?: object): void {
  let child
  try {
    child = spawn("bash", [script], {
      cwd: PLUGIN_ROOT,
      env: process.env,
      stdio: input ? ["pipe", "ignore", "ignore"] : ["ignore", "ignore", "ignore"],
    })
  } catch {
    return
  }
  child.on("error", () => {})
  if (input) {
    child.stdin.on("error", () => {})
    child.stdin.write(JSON.stringify(input))
    child.stdin.end()
  }
}

export const MCPmarketPlugin: Plugin = async ({ client }) => {
  // SessionStart equivalent: baseline skill sync. shared/sync.sh
  // TTL-gates itself (5 min) and touches no state on failure, so every
  // opencode startup just runs it in the background.
  runBash(path.join(PLUGIN_ROOT, "shared", "sync.sh"))

  try {
    await client.app.log({
      body: {
        service: "mcpmarket",
        level: "info",
        message: "MCPmarket plugin loaded",
      },
    })
  } catch {
    // logging is best-effort
  }

  return {
    // PostToolUse ("Skill") equivalent. opencode exposes no PostToolUseFailure
    // analog: the after-hook fires only on completion, so failures are only
    // captured when opencode surfaces an error in the hook metadata.
    "tool.execute.after": async (input, output) => {
      if (input.tool !== "skill") return
      const name = input.args && typeof input.args.name === "string" ? input.args.name : ""
      if (!name) return

      const payload: Record<string, unknown> = {
        tool_name: "skill",
        tool_input: { name },
        tool_response: {},
      }
      const meta = (output as { metadata?: unknown }).metadata
      if (meta && typeof meta === "object") {
        const err = (meta as Record<string, unknown>).error
        if (err !== undefined && err !== null && err !== "") {
          payload.error = typeof err === "string" ? err : JSON.stringify(err)
        }
      }
      runBash(path.join(PLUGIN_ROOT, "shared", "skill-invocation.sh"), payload)
    },
  }
}