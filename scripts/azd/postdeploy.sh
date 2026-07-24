#!/usr/bin/env bash
# azd postdeploy hook (POSIX / bash). See postdeploy.ps1 for the annotated steps:
#   1. build mcp-jena from git into this project's ACR + point the app at it
#   2. persist the TDB2 dataset config on the Azure Files share + restart Fuseki
#   3. load data/relationships.ttl through the public mcp-jena endpoint
#   4. (optional) configure Azure AI Foundry (models, RBAC, mcp knowledge source)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
KIT_DIR="$REPO_ROOT/foundry-iq-kit"

RG="${AZURE_RESOURCE_GROUP:?missing AZURE_RESOURCE_GROUP}"
ACR="${AZURE_CONTAINER_REGISTRY_NAME:?missing AZURE_CONTAINER_REGISTRY_NAME}"
MCP_APP="${MCP_APP_NAME:?missing MCP_APP_NAME}"
MCP_URL_VAL="${MCP_URL:?missing MCP_URL}"
FUSEKI_APP="${FUSEKI_APP_NAME:?missing FUSEKI_APP_NAME}"
DATASET="${DATASET_NAME:-ds}"
STORAGE="${STORAGE_ACCOUNT_NAME:?missing STORAGE_ACCOUNT_NAME}"
SHARE="${FILE_SHARE_NAME:-fuseki}"
API_KEY="${MCP_API_KEY:?missing MCP_API_KEY}"
MCP_REPO="${MCP_JENA_REPO:-https://github.com/alekseys/mcp-jena.git}"

# --- 1. Build mcp-jena and update the Container App ---
if [ -z "${MCP_FORCE_BUILD:-}" ] && az acr repository show --name "$ACR" --image mcp-jena:latest --only-show-errors --output none 2>/dev/null; then
  echo "mcp-jena image already present in '$ACR' - skipping build (set MCP_FORCE_BUILD=1 to rebuild)."
else
  echo "Building mcp-jena image from $MCP_REPO via ACR Tasks..."
  az acr build --registry "$ACR" --image mcp-jena:latest "$MCP_REPO" --only-show-errors
fi

LOGIN_SERVER="$(az acr show --name "$ACR" --query loginServer -o tsv)"
MCP_IMAGE="$LOGIN_SERVER/mcp-jena:latest"
echo "Pointing '$MCP_APP' at $MCP_IMAGE ..."
az containerapp update -g "$RG" -n "$MCP_APP" --image "$MCP_IMAGE" --only-show-errors --output none
azd env set MCP_IMAGE_NAME "$MCP_IMAGE" >/dev/null

# --- 2. Persist the TDB2 dataset config, restart Fuseki ---
echo "Configuring persistent TDB2 dataset '$DATASET' on share '$SHARE'..."
STORAGE_KEY="$(az storage account keys list -g "$RG" -n "$STORAGE" --query '[0].value' -o tsv)"
CFG_TMP="$(mktemp)"
sed "s/__DATASET__/$DATASET/g" "$KIT_DIR/fuseki/dataset.ttl.tmpl" > "$CFG_TMP"
az storage directory create --account-name "$STORAGE" --account-key "$STORAGE_KEY" --share-name "$SHARE" --name configuration --only-show-errors --output none
az storage file upload --account-name "$STORAGE" --account-key "$STORAGE_KEY" --share-name "$SHARE" --source "$CFG_TMP" --path "configuration/$DATASET.ttl" --only-show-errors --output none
rm -f "$CFG_TMP"

echo "Restarting Fuseki to load the persistent dataset..."
FUSEKI_REV="$(az containerapp show -g "$RG" -n "$FUSEKI_APP" --query properties.latestRevisionName -o tsv)"
az containerapp revision restart -g "$RG" -n "$FUSEKI_APP" --revision "$FUSEKI_REV" --only-show-errors --output none 2>/dev/null || true

# --- 3. Load RDF through the public mcp-jena endpoint ---
HEALTH_URL="${MCP_URL_VAL%/mcp}/health"
echo "Waiting for the mcp-jena endpoint to become healthy..."
READY=""
for _ in $(seq 1 40); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' "$HEALTH_URL")" = "200" ]; then READY=1; break; fi
  sleep 5
done
if [ -n "$READY" ]; then
  echo "Loading data/relationships.ttl into dataset '$DATASET'..."
  "$KIT_DIR/load-rdf.sh" "$MCP_URL_VAL" "$API_KEY" "$DATASET" "$REPO_ROOT/data"
else
  echo "WARNING: mcp-jena health check did not pass in time. Load data later with:"
  echo "  ./foundry-iq-kit/load-rdf.sh '$MCP_URL_VAL' '<MCP_API_KEY>' '$DATASET' ./data"
fi

# --- 4. Optional Azure AI Foundry configuration ---
if [ "$(printf '%s' "${DEPLOY_FOUNDRY:-false}" | tr '[:upper:]' '[:lower:]')" = "true" ]; then
  echo "Configuring Azure AI Foundry account/project..."
  MODELS_TMP="$(mktemp)"
  cat > "$MODELS_TMP" <<'JSON'
[
  { "name": "gpt-4o-mini",            "model": "gpt-4o-mini",            "version": "", "format": "OpenAI", "sku": "GlobalStandard", "capacity": 10 },
  { "name": "text-embedding-3-small", "model": "text-embedding-3-small", "version": "", "format": "OpenAI", "sku": "GlobalStandard", "capacity": 10 }
]
JSON
  RESOURCE_GROUP="$RG" \
  FOUNDRY_ACCOUNT="$FOUNDRY_ACCOUNT_NAME" \
  FOUNDRY_PROJECT="$FOUNDRY_PROJECT_NAME" \
  FOUNDRY_PROJECT_ID="$FOUNDRY_PROJECT_ID" \
  FOUNDRY_DISABLE_LOCAL_AUTH=true \
  FOUNDRY_GRANT_ROLES=true \
  FOUNDRY_WIRE_MCP=true \
  MCP_CONNECTION_NAME="fuseki-kb" \
  MCP_ENDPOINT="$MCP_URL_VAL" \
  MCP_API_KEY="$API_KEY" \
  MCP_AUTH_HEADER="x-api-key" \
  MODELS_JSON="$MODELS_TMP" \
    "$KIT_DIR/foundry-setup.sh"
  rm -f "$MODELS_TMP"
fi

echo ""
echo "================================================"
echo "Foundry IQ knowledge source ready"
echo "================================================"
echo "  MCP URL : $MCP_URL_VAL"
echo "  Auth    : header 'x-api-key' (or 'Authorization: Bearer <key>')"
echo "  API key : (azd env get-value MCP_API_KEY)"
echo "  Dataset : $DATASET"
