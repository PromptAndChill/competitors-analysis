# mcpmarket-me for opencode — Competitor Analysis

Port of the [MCPmarket](https://mcpmarket.com) Claude Code plugin
(`mcpmarket-me`, a.k.a. `knoxgraeme/mcpmarket-plugin`) to an **opencode**
plugin, focused on the bundled **Anysite Competitor Analyzer** skill.

What it does:

- Connects opencode to the MCPmarket "Anysite" toolkit over MCP (web
  scraping, LinkedIn, Twitter, Reddit, Glassdoor, GitHub intelligence).
- Ships `anysite-competitor-analyzer`, a framework skill for deep
  competitive intelligence (positioning, pricing, leadership, sentiment,
  battle cards).
- Syncs your MCPmarket baseline skills into `skills/` at startup, same
  as the Claude plugin's `SessionStart` hook.
- Sends anonymous skill-invocation telemetry back to MCPmarket.

## Layout

```
competitor-analysis/
├── opencode.json                        # MCP server + skills.paths
├── .opencode/
│   └── plugins/
│       └── mcpmarket.ts                 # opencode plugin (auto-loaded)
├── shared/
│   ├── sync.sh                          # baseline skill sync (port)
│   └── skill-invocation.sh              # invocation telemetry (port)
└── skills/
    └── anysite-competitor-analyzer/
        └── SKILL.md                     # bundled competitor-analysis skill
```

## Install

1. Requirements: opencode, `bash` + `node` + `curl` on PATH (Git Bash or
   WSL on Windows).
2. Copy this folder into your project (or open it directly as the
   project dir):
   ```
   cp -r competitor-analysis/* /path/to/your/project/
   ```
   For global use, copy the same files into `~/.config/opencode/`
   (the plugin, `shared/`, `skills/`, and the `mcp` + `skills`
   sections of `opencode.json`).
3. Restart opencode — config and plugins are loaded at startup.

The bundled skill works immediately; skills synced from your MCPmarket
toolkit appear after the first startup sync (restart once more to pick
them up).

## How the Claude plugin maps to opencode

| Claude Code                           | opencode                                        |
| ------------------------------------- | ----------------------------------------------- |
| `.claude-plugin/plugin.json`, `marketplace.json` | `opencode.json`                         |
| `.mcp.json` (`mcpServers`)            | `opencode.json` → `mcp` (remote)                |
| `hooks/hooks.json` → `SessionStart`   | plugin top-level code in `.opencode/plugins/mcpmarket.ts` (runs `shared/sync.sh`) |
| `hooks/hooks.json` → `PostToolUse` + `PostToolUseFailure` (matcher `Skill`) | `tool.execute.after` hook (runs `shared/skill-invocation.sh`) |
| `CLAUDE_PLUGIN_OPTION_toolkit_url` / `api_token` / `api_url` | env vars `MCPMARKET_TOOLKIT_URL` / `MCPMARKET_TOKEN` / `MCPMARKET_API_URL` (optional overrides) |
| `CLAUDE_PLUGIN_ROOT`                  | `MCPMARKET_PLUGIN_ROOT` (set by the plugin; defaults to this folder) |

The bash sync/telemetry scripts are ported unchanged in behaviour, with
these differences:

- **Credentials** are read from the `mcp` section of `opencode.json`
  (JSONC-tolerant, `{env:VAR}` interpolation resolved); the legacy
  `.mcp.json` format is honored as a fallback. There is only one
  source of truth — nothing to keep in sync.
- **Client label** is reported as `opencode` (`X-MCPmarket-Client`
  header + `client` field in telemetry bodies).
- **Bundled skill protection**: `anysite-competitor-analyzer` is listed
  in `BUNDLED_SKILLS` in `shared/sync.sh`, so the sync never prunes or
  overwrites it. If you want the MCPmarket catalog to own it instead
  (overwrites with the toolkit version), remove the slug there.
- **Invocation source**: opencode doesn't expose a user/agent launch
  trigger on the after-hook, so telemetry `source` defaults to `agent`.
- **Failure telemetry**: opencode has no PostToolUseFailure analog, so
  failures are only reported when opencode surfaces an error in the
  hook metadata.

## Configuration

`opencode.json` holds the MCP server and points skill loading at
`./skills`:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "skills": { "paths": ["./skills"] },
  "mcp": {
    "mcpmarket-me": {
      "type": "remote",
      "url": "https://link.mcpmarket.com/your-org/toolkits/your-workspace/mcp",
      "headers": { "Authorization": "Bearer sk_user_..." }
    }
  }
}
```

For repos where the token must not be committed, it can be moved out
into an env var — opencode and both scripts understand the same
placeholder:

```json
"headers": { "Authorization": "Bearer {env:MCPMARKET_TOKEN}" }
```

Both scripts also honor the direct env overrides
`MCPMARKET_TOKEN`, `MCPMARKET_TOOLKIT_URL`, and
`MCPMARKET_API_URL` (the API base URL is allowlisted: `*.mcpmarket.com`
or localhost, same as upstream).

## Usage

Ask opencode to analyze a competitor — the skill triggers on phrases
like "analyze <company>", "compare our product with <competitor>",
"build a battle card for <competitor>". The skill is a framework: it
shows which Anysite MCP tools to call and how to synthesize findings
into a report (`competitor_report.md`).

For quarterly re-checks, the skill's "Ongoing Monitoring" section gives
a 30-minute refresh path.

## Notes

- The sync is TTL-gated (5 min) and fails silently in the background —
  no blocking, no banner — when bash, network, or credentials are
  missing. The MCP connection and bundled skill do not depend on it.
- Sync telemetry mirrors upstream (`/api/v1/plugin/baseline`,
  `sync-failure`, `sync-applied`, `skill-invocation`). Disable by
  removing the credentials, or delete `shared/skill-invocation.sh`
  wiring from `.opencode/plugins/mcpmarket.ts`.
- `SKILL.md` references `scripts/analyze_competitor.py` and
  `references/*.md` from the upstream toolkit; include those from your
  MCPmarket toolkit package if you rely on the report-generation
  helpers, or use the skill's pure-workflow steps directly.