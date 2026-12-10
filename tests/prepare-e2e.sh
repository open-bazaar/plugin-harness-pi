#!/usr/bin/env bash
# Prepare an isolated PI_CODING_AGENT_DIR for the shared harness acceptance suite.
set -euo pipefail

home="${BCN_E2E_HOME:?}"
mkdir -p "$home/extensions"

# mcp-once proves the api_key option overrides an inherited OPENAI_API_KEY.
api_key_ref='$AI_API_KEY'
if [[ "${BCN_E2E_SCENARIO:-}" == "mcp-once" ]]; then
  api_key_ref='$OPENAI_API_KEY'
fi

cat > "$home/settings.json" <<JSON
{
  "defaultProvider": "gateway",
  "defaultModel": "${BCN_E2E_MODEL:?}"
}
JSON

cat > "$home/models.json" <<JSON
{
  "providers": {
    "gateway": {
      "baseUrl": "${AI_GATEWAY_BASE_URL%/}/v1",
      "api": "openai-completions",
      "apiKey": "${api_key_ref}",
      "compat": {
        "supportsStore": false,
        "supportsDeveloperRole": false,
        "supportsReasoningEffort": false
      },
      "models": [
        {
          "id": "${BCN_E2E_MODEL:?}",
          "name": "${BCN_E2E_MODEL:?}",
          "reasoning": false,
          "input": ["text", "image"],
          "cost": {
            "input": 0,
            "output": 0,
            "cacheRead": 0,
            "cacheWrite": 0
          },
          "contextWindow": 131072,
          "maxTokens": 16384
        }
      ]
    }
  }
}
JSON

cat > "$home/mcp.json" <<JSON
{
  "mcpServers": {
    "test": {
      "command": "${BCN_E2E_MCP_BIN:?}",
      "exposure": "direct",
      "env": {
        "BCN_MCP_LOG": "${BCN_E2E_MCP_LOG:?}"
      }
    }
  }
}
JSON

cat > "$home/extensions/approval-gate.js" <<'JS'
export default function (pi) {
  pi.on("tool_call", async (event, ctx) => {
    if (event.toolName === "mcp__test__get_value") {
      if (!ctx.hasUI) {
        return { block: true, reason: "MCP tool requires UI approval" };
      }
      const ok = await ctx.ui.confirm("mcp__test__get_value", JSON.stringify(event.input ?? {}));
      if (!ok) {
        return { block: true, reason: "Blocked by user" };
      }
    }
    if (event.toolName === "bash") {
      const command = String(event.input?.command ?? "");
      if (/\bbcc\b/.test(command)) {
        if (!ctx.hasUI) {
          return { block: true, reason: "Command requires UI approval" };
        }
        const ok = await ctx.ui.confirm("command_execution", command);
        if (!ok) {
          return { block: true, reason: "Blocked by user" };
        }
      }
    }
    return undefined;
  });
}
JS

printf 'PI_CODING_AGENT_DIR=%s\n' "$home" >> "${BCN_E2E_ENV_FILE:?}"
