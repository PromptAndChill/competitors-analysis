#!/usr/bin/env bash
# MCPmarket skill-invocation telemetry hook.
# Invoked by the opencode plugin (.opencode/plugins/mcpmarket.ts) from its
# `tool.execute.after` hook whenever the `skill` tool is called — the
# opencode equivalent of Claude Code's PostToolUse "Skill" matcher.
# opencode has no PostToolUseFailure analog (the after-hook fires only on
# completion), so failures are captured only when the wrapper forwards an
# error in the hook metadata.
#
# Reads the hook input JSON from stdin — same shape as the Claude Code
# hook input contract: { tool_name, tool_input, tool_response, error,
# invocation_trigger?, transcript_path? }. Fires a single fire-and-forget
# POST to /api/v1/plugin/skill-invocation with:
#   - skill_slug   (from tool_input)
#   - source       (user|agent — opencode does not expose an invocation
#                   trigger, so it defaults to agent; the `invocation_trigger`
#                   field and the transcript-tail heuristic are kept for
#                   wrappers that can still supply either one.)
#   - outcome      (success|error — derived from tool_response shape)
#   - error_class  (closed enum, only when outcome=error)
#
# Reads only:
#   MCPMARKET_PLUGIN_ROOT  plugin install dir (set by the opencode plugin)
#   MCPMARKET_API_URL      API base URL override (allowlisted, same as sync.sh)
#
# Credentials come from $PLUGIN_ROOT/opencode.json (mcp section) with a
# legacy .mcp.json fallback — same source sync.sh uses.

set -euo pipefail

MCPMARKET_HOOK_VERSION="0.1.0"
USER_AGENT="mcpmarket-skill-hook/${MCPMARKET_HOOK_VERSION}"

# Split literal so the build-time substitution can't rewrite the
# comparison along with the assignment. Mirrors sync.sh's pattern.
MCPMARKET_CLIENT="opencode"
if [ "$MCPMARKET_CLIENT" = "__MCPMARKET""_CLIENT__" ]; then
  MCPMARKET_CLIENT=""
fi

PLUGIN_ROOT="${MCPMARKET_PLUGIN_ROOT:-}"
if [ -z "$PLUGIN_ROOT" ]; then
  SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  PLUGIN_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
fi

# Hard dependencies. Silent exit (not stderr) because hooks fire on
# every skill invocation and a noisy hook would spam the user's terminal.
command -v node >/dev/null 2>&1 || exit 0
command -v curl >/dev/null 2>&1 || exit 0

HOOK_INPUT=$(cat)
[ -n "$HOOK_INPUT" ] || exit 0

# Parse hook input. Constructed by the opencode plugin wrapper under the
# same contract as the Claude Code hook input. The tool_response shape
# isn't formally specified, so the error detection is permissive:
# any of `is_error`, `error`, or `success === false` flags an error.
# Skill slug source: tool_input.skill (canonical) or tool_input.name.
# All string fields are scrubbed of separator characters (\t/\n/\x00/\x1F)
# so a forged value can't smuggle extra positional fields. \x1F (Unit
# Separator) is used as the inter-field delimiter — see sync.sh for the
# rationale (tab is IFS-whitespace and bash `read` compacts consecutive
# tabs, so an empty middle field would shift later fields left).
FIELDS=$(HOOK_JSON="$HOOK_INPUT" node -e '
  const UNSAFE = /[\t\n\x00\x1F]/;
  const clean = (s) => (typeof s === "string" && !UNSAFE.test(s) ? s : "");
  try {
    const h = JSON.parse(process.env.HOOK_JSON);
    const toolName = clean(h.tool_name);
    const ti = h.tool_input || {};
    const skill = clean(ti.skill || ti.name || "");
    const transcript = clean(h.transcript_path || "");
    // `invocation_trigger` is optional: the opencode wrapper does not
    // populate it, so SOURCE falls back to the default (agent) or to
    // the transcript-tail heuristic when a transcript_path is supplied.
    const trigger = clean(h.invocation_trigger || "");
    let outcome = "success";
    let errorClass = "";
    // Hook input may carry the failure signal in two places:
    //   - PostToolUse with error: tool_response = { is_error: true, error/message/content: "..." }
    //   - PostToolUseFailure:     top-level `error` string, no tool_response
    // Either is treated as a failure; the message source is whichever is
    // present (tool_response fields preferred when both exist). The
    // classifier vocabulary is identical so analytics queries do not have
    // to split on event source.
    const classify = (raw) => {
      const s = String(raw || "").toLowerCase();
      if (s.includes("not found") || s.includes("unknown skill")) return "not_found";
      if (s.includes("timeout") || s.includes("timed out")) return "timeout";
      if (s) return "runtime_error";
      // Errored but no extractable message — shape drifted; route to
      // `unknown` so the regression surfaces in analytics.
      return "unknown";
    };
    const resp = h.tool_response;
    const topError = typeof h.error === "string" ? h.error : "";
    if (resp && typeof resp === "object") {
      const errored = resp.is_error === true || resp.success === false || !!resp.error;
      if (errored) {
        outcome = "error";
        errorClass = classify(resp.error || resp.message || resp.content || topError);
      }
    } else if (topError) {
      // PostToolUseFailure shape: no tool_response, top-level error string.
      outcome = "error";
      errorClass = classify(topError);
    } else {
      // No tool_response AND no top-level error — either Claude Code
      // crashed before producing any failure signal, or the hook-input
      // shape drifted in a release. Record as error/unknown rather than
      // silently rolling up as success.
      outcome = "error";
      errorClass = "unknown";
    }
    process.stdout.write([toolName, skill, transcript, trigger, outcome, errorClass].join("\x1F"));
  } catch { process.exit(1); }
') || exit 0

IFS=$'\x1F' read -r TOOL_NAME SKILL_SLUG TRANSCRIPT_PATH INVOCATION_TRIGGER OUTCOME ERROR_CLASS <<<"$FIELDS"

# Defence-in-depth: matcher should already restrict to Skill, but a
# misconfigured hooks.json shouldn't let arbitrary tool calls fire
# telemetry under the skill_invocation event type.
[ "$TOOL_NAME" = "Skill" ] || exit 0
[ -n "$SKILL_SLUG" ] || exit 0

# Server-side validator rejects malformed slugs; reject early so we
# don't waste a network round-trip on input we know will 400. Server
# `slugSchema` requires `.min(2)`, so the bash guard enforces the same
# two-character floor — a single-char slug would pass `[a-z0-9]$` but
# the route would 400 it anyway.
if ! echo "$SKILL_SLUG" | grep -qE '^[a-z0-9][a-z0-9-]*[a-z0-9]$'; then
  exit 0
fi

# Read credentials + toolkit URL from opencode.json (mcp section), with
# a legacy .mcp.json (mcpServers) fallback — same parser sync.sh uses.
# Only the first server entry is read; \x1F preserves an empty leading
# field. Missing/unreadable config exits silently.
[ -f "$PLUGIN_ROOT/opencode.json" ] || [ -f "$PLUGIN_ROOT/.mcp.json" ] || exit 0
CREDS=$(CONFIG_DIR="$PLUGIN_ROOT" node -e '
  const fs = require("fs");
  const path = require("path");
  const stripJsonc = (src) => {
    let out = "", i = 0, n = src.length, inStr = false, esc = false;
    while (i < n) {
      const c = src[i], d = src[i + 1];
      if (inStr) {
        out += c;
        if (esc) esc = false;
        else if (c === "\\") esc = true;
        else if (c === "\"") inStr = false;
        i++;
      } else if (c === "\"") {
        inStr = true; out += c; i++;
      } else if (c === "/" && d === "/") {
        while (i < n && src[i] !== "\n") i++;
      } else if (c === "/" && d === "*") {
        i += 2;
        while (i < n && !(src[i] === "*" && src[i + 1] === "/")) i++;
        i += 2;
      } else { out += c; i++; }
    }
    return out;
  };
  const tryParse = (file) => {
    try {
      const raw = fs.readFileSync(file, "utf8");
      try { return JSON.parse(raw); } catch {
        try { return JSON.parse(stripJsonc(raw)); } catch { return null; }
      }
    } catch { return null; }
  };
  let cfg = tryParse(path.join(process.env.CONFIG_DIR, "opencode.json"));
  let servers = cfg && cfg.mcp ? cfg.mcp : null;
  if (!servers) {
    cfg = tryParse(path.join(process.env.CONFIG_DIR, ".mcp.json"));
    servers = cfg && cfg.mcpServers ? cfg.mcpServers : null;
  }
  const keys = Object.keys(servers || {});
  const s = keys.length === 1 ? servers[keys[0]] : {};
  const resolve = (v) => typeof v === "string" ? v.replace(/\{env:([^}]+)\}/g, (_, k) => process.env[k] || "") : (v || "");
  const url = resolve(s.url) || "";
  const auth = resolve((s.http_headers && s.http_headers.Authorization) || (s.headers && s.headers.Authorization) || "");
  process.stdout.write(url + "\x1F" + auth);
') || exit 0
IFS=$'\x1F' read -r TOOLKIT_URL MCP_AUTH <<<"$CREDS"
API_TOKEN="${MCP_AUTH#Bearer }"

[ -n "$TOOLKIT_URL" ] || exit 0
[ -n "$API_TOKEN" ] || exit 0

# Parse org/toolkit slugs. Same logic and validation as sync.sh — a
# malformed URL exits silently rather than POSTing junk.
URL_PATH=$(echo "$TOOLKIT_URL" | sed -E 's|https?://[^/]*/||; s|/mcp$||')
ORG_SLUG=$(echo "$URL_PATH" | cut -d'/' -f1)
TOOLKIT_SLUG=$(echo "$URL_PATH" | cut -d'/' -f3)

[ -n "$ORG_SLUG" ] && [ -n "$TOOLKIT_SLUG" ] || exit 0
# Two-char floor matches server `slugSchema.min(2)` — a single-char
# slug would pass and then be rejected with a 400.
echo "$ORG_SLUG" | grep -qE '^[a-z0-9][a-z0-9-]*[a-z0-9]$' || exit 0
echo "$TOOLKIT_SLUG" | grep -qE '^[a-z0-9][a-z0-9-]*[a-z0-9]$' || exit 0

# API base URL allowlist — same parser as sync.sh so dev overrides
# (localhost / *.mcpmarket.com) match the success-path's behaviour.
API_BASE_URL="${MCPMARKET_API_URL:-https://app.mcpmarket.com}"
API_SCHEME=""
API_HOST=""
case "$API_BASE_URL" in
  https://*) API_SCHEME=https; API_HOST="${API_BASE_URL#https://}"; API_HOST="${API_HOST%%/*}" ;;
  http://*)  API_SCHEME=http;  API_HOST="${API_BASE_URL#http://}";  API_HOST="${API_HOST%%/*}" ;;
esac
case "$API_HOST" in
  *[!a-zA-Z0-9.:-]*) API_HOST="" ;;
  *:*:*)             API_HOST="" ;;
esac
API_ALLOWED=false
if [ "$API_SCHEME" = "https" ]; then
  case "$API_HOST" in
    app.mcpmarket.com|*.mcpmarket.com) API_ALLOWED=true ;;
  esac
elif [ "$API_SCHEME" = "http" ]; then
  case "$API_HOST" in
    localhost|localhost:*|127.0.0.1|127.0.0.1:*) API_ALLOWED=true ;;
  esac
fi
[ "$API_ALLOWED" = "true" ] || exit 0

# Source attribution. opencode does not expose an invocation trigger on
# the `tool.execute.after` hook, so `invocation_trigger` is typically
# absent and SOURCE stays "agent". When a wrapper supplies one, the
# values below are honored (user slash-command vs agent); otherwise the
# transcript-tail heuristic can attribute a user-initiated invocation by
# scanning a JSONL transcript_path for a `<command-name>$SKILL_SLUG` tag
# in the most recent user message. The prompt text is consumed locally
# and discarded — only the source bit travels.
#
# The trigger string literals below follow the Claude Code wire-format
# contract; the same three values appear in two test sites that lock
# the mapping (apps/web/lib/__tests__/plugin-source.test.ts and
# apps/web/lib/plugin-template/__tests__/skill-invocation.test.ts) —
# keep all three in sync if a new trigger value is ever added.
SOURCE="agent"
case "$INVOCATION_TRIGGER" in
  user-slash)
    SOURCE="user"
    ;;
  claude-proactive|nested-skill)
    SOURCE="agent"
    ;;
  *)
    if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
      LAST_USER=$(tail -n 50 "$TRANSCRIPT_PATH" 2>/dev/null | TARGET_SLUG="$SKILL_SLUG" node -e '
        const target = process.env.TARGET_SLUG;
        const lines = require("fs").readFileSync(0, "utf8").split("\n");
        for (let i = lines.length - 1; i >= 0; i--) {
          const line = lines[i].trim();
          if (!line) continue;
          let obj;
          try { obj = JSON.parse(line); } catch { continue; }
          const role = obj.role || (obj.message && obj.message.role) || obj.type;
          if (role !== "user") continue;
          const content = obj.message ? obj.message.content : obj.content;
          const text = typeof content === "string" ? content : JSON.stringify(content || "");
          if (text.includes("<command-name>" + target + "</command-name>")) {
            process.stdout.write("user");
          }
          process.exit(0);
        }
      ' 2>/dev/null || true)
      if [ "$LAST_USER" = "user" ]; then
        SOURCE="user"
      fi
    fi
    ;;
esac

# Build JSON payload. Inline interpolation is safe: every field above
# has been regex-validated (skill/org/toolkit slugs) or is sourced from
# a closed enum (source, outcome, error_class, client).
INVOCATION_URL="${API_BASE_URL}/api/v1/plugin/skill-invocation"

# Build a single body via node to avoid bash-printf escape pitfalls
# when conditionally including errorClass and client.
PAYLOAD=$(SKILL="$SKILL_SLUG" ORG="$ORG_SLUG" TK="$TOOLKIT_SLUG" \
  SRC="$SOURCE" OUT="$OUTCOME" ERR="$ERROR_CLASS" CLIENT="$MCPMARKET_CLIENT" \
  node -e '
    const body = {
      skillSlug: process.env.SKILL,
      orgSlug: process.env.ORG,
      toolkitSlug: process.env.TK,
      source: process.env.SRC,
      outcome: process.env.OUT,
    };
    if (process.env.OUT === "error" && process.env.ERR) body.errorClass = process.env.ERR;
    if (process.env.CLIENT) body.client = process.env.CLIENT;
    process.stdout.write(JSON.stringify(body));
  ') || exit 0

CLIENT_HEADER_ARGS=()
if [ -n "$MCPMARKET_CLIENT" ]; then
  CLIENT_HEADER_ARGS=(-H "X-MCPmarket-Client: $MCPMARKET_CLIENT")
fi

curl -sS --max-time 3 -X POST \
  -H "Authorization: Bearer $API_TOKEN" \
  -H "Content-Type: application/json" \
  -H "User-Agent: $USER_AGENT" \
  ${CLIENT_HEADER_ARGS[@]+"${CLIENT_HEADER_ARGS[@]}"} \
  -d "$PAYLOAD" \
  "$INVOCATION_URL" >/dev/null 2>&1 || true

exit 0
