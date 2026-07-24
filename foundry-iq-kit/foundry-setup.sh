#!/usr/bin/env bash
# Post-deployment configuration of the Foundry (AIServices) account + project:
#   1. Create model deployments (tolerating per-model quota/access errors)
#   2. Grant the signed-in deployer the data-plane roles (RBAC-only accounts)
#   3. Wire the kit's mcp-jena endpoint into the project as a RemoteTool/MCP
#      knowledge-source connection
#
# Env in: RESOURCE_GROUP, FOUNDRY_ACCOUNT, FOUNDRY_PROJECT, FOUNDRY_PROJECT_ID,
#         FOUNDRY_DISABLE_LOCAL_AUTH, FOUNDRY_GRANT_ROLES, FOUNDRY_WIRE_MCP,
#         MCP_CONNECTION_NAME, MCP_ENDPOINT, MCP_API_KEY, MCP_AUTH_HEADER, MODELS_JSON
set -euo pipefail
API_VERSION="2025-06-01"
ACCOUNT_ID="$(az cognitiveservices account show -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" --query id -o tsv)"

# --- 1. Model deployments ---
if [ -n "${MODELS_JSON:-}" ] && [ -f "$MODELS_JSON" ]; then
  count="$(jq 'length' "$MODELS_JSON")"
  for i in $(seq 0 $((count - 1))); do
    name="$(jq -r ".[$i].name // empty" "$MODELS_JSON")"
    [ -n "$name" ] || continue
    model="$(jq -r ".[$i].model" "$MODELS_JSON")"
    version="$(jq -r ".[$i].version // empty" "$MODELS_JSON")"
    format="$(jq -r ".[$i].format // \"OpenAI\"" "$MODELS_JSON")"
    sku="$(jq -r ".[$i].sku // \"GlobalStandard\"" "$MODELS_JSON")"
    capacity="$(jq -r ".[$i].capacity // 10" "$MODELS_JSON")"
    if az cognitiveservices account deployment show -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" --deployment-name "$name" --only-show-errors --output none 2>/dev/null; then
      echo "  model '$name' already deployed - skipping."
      continue
    fi
    echo "  deploying model '$name' ($model) ..."
    args=(cognitiveservices account deployment create -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT"
      --deployment-name "$name" --model-name "$model" --model-format "$format"
      --sku-name "$sku" --sku-capacity "$capacity" --only-show-errors)
    [ -n "$version" ] && args+=(--model-version "$version")
    if ! az "${args[@]}" --output none; then
      echo "  ! model '$name' failed (quota/access?). Continuing."
    fi
  done
fi

# --- 2. Grant the signed-in deployer data-plane roles (RBAC-only accounts) ---
if [ "${FOUNDRY_DISABLE_LOCAL_AUTH:-true}" = "true" ] && [ "${FOUNDRY_GRANT_ROLES:-true}" = "true" ]; then
  ME="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
  if [ -z "$ME" ]; then
    echo "  (could not resolve signed-in user; skipping role grants - assign roles manually)"
  else
    for role in "Cognitive Services User" "Cognitive Services OpenAI User" "Azure AI Developer"; do
      az role assignment create --assignee-object-id "$ME" --assignee-principal-type User --role "$role" --scope "$ACCOUNT_ID" --only-show-errors --output none 2>/dev/null || true
    done
    echo "  granted deployer: Cognitive Services User / OpenAI User / Azure AI Developer"
  fi
fi

# --- 3. MCP knowledge-source connection on the project ---
if [ "${FOUNDRY_WIRE_MCP:-true}" = "true" ] && [ -n "${MCP_ENDPOINT:-}" ] && [ -n "${MCP_API_KEY:-}" ]; then
  BODY="$(jq -n --arg t "$MCP_ENDPOINT" --arg h "${MCP_AUTH_HEADER:-x-api-key}" --arg k "$MCP_API_KEY" \
    '{properties:{category:"RemoteTool",authType:"CustomKeys",group:"GenericProtocol",target:$t,isSharedToAll:false,metadata:{type:"mcp"},credentials:{keys:{($h):$k}}}}')"
  TMP="$(mktemp)"; printf '%s' "$BODY" > "$TMP"
  URL="https://management.azure.com${FOUNDRY_PROJECT_ID}/connections/${MCP_CONNECTION_NAME:-fuseki-kb}?api-version=${API_VERSION}"
  if az rest --method put --url "$URL" --body "@$TMP" --headers "Content-Type=application/json" --only-show-errors --output none; then
    echo "  created MCP knowledge-source connection '${MCP_CONNECTION_NAME:-fuseki-kb}' -> $MCP_ENDPOINT"
  else
    echo "  ! could not create the MCP connection automatically; add it in the Foundry portal:"
    echo "      Type: MCP / custom tool | URL: $MCP_ENDPOINT | Header: ${MCP_AUTH_HEADER:-x-api-key}"
  fi
  rm -f "$TMP"
fi
