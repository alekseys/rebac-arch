#!/usr/bin/env bash
# =====================================================================================
# Foundry IQ Knowledge Kit - deploy (bash), driven by config.yaml
#
#   1. Reads config.yaml (requires yq)
#   2. Creates the resource group
#   3. Builds the mcp-jena image server-side (az acr build)
#   4. Deploys Fuseki + MCP + persistent share, and (optionally) a Foundry account+project
#   5. Persists the Fuseki dataset + loads rdf/
#   6. Configures Foundry: models, deployer RBAC, MCP knowledge-source connection
#
# Prereqs: Azure CLI (az login), yq, jq, openssl. No Docker needed.
# Copy config.sample.yaml to config.yaml and edit it first.
# =====================================================================================
set -euo pipefail
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f ./config.yaml ] || { echo "ERROR: config.yaml not found. Copy config.sample.yaml to config.yaml and edit it."; exit 1; }
for tool in az yq jq openssl; do command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: '$tool' is required."; exit 1; }; done

y() { yq -r "$1" config.yaml; }
ynull() { local v; v="$(yq -r "$1" config.yaml)"; [ "$v" = "null" ] && echo "" || echo "$v"; }

RESOURCE_GROUP="$(y '.azure.resourceGroup')"
export KIT_LOCATION="$(y '.azure.location')"
export KIT_ACA_ENV_NAME="$(y '.names.acaEnvironment')"
export KIT_LAW_NAME="$(y '.names.logAnalytics')"
export KIT_FUSEKI_NAME="$(y '.names.fuseki')"
export KIT_MCP_NAME="$(y '.names.mcp')"
export KIT_FILE_SHARE="$(y '.names.fileShare')"
export KIT_DATASET="$(y '.dataset')"
MCP_JENA_REPO="$(y '.mcp.repo')"
MCP_AUTH_HEADER="$(y '.mcp.authHeader')"
[ -n "$(ynull '.mcp.apiKey')" ] && export KIT_MCP_API_KEY="$(ynull '.mcp.apiKey')"
[ -n "$(ynull '.fuseki.adminPassword')" ] && export KIT_FUSEKI_ADMIN_PASSWORD="$(ynull '.fuseki.adminPassword')"

DATASET="${KIT_DATASET:-ds}"
FUSEKI_NAME="${KIT_FUSEKI_NAME:-fuseki}"

FOUNDRY_ENABLED="$(y '.foundry.enabled')"
export KIT_FOUNDRY_ENABLED="$FOUNDRY_ENABLED"
if [ "$FOUNDRY_ENABLED" = "true" ]; then
  export KIT_FOUNDRY_ACCOUNT="$(y '.foundry.accountName')"
  export KIT_FOUNDRY_PROJECT="$(y '.foundry.projectName')"
  export KIT_FOUNDRY_SUBDOMAIN="$(ynull '.foundry.customSubDomain')"
  if [ "$(y '.foundry.allowKeyAuth')" = "true" ]; then export KIT_FOUNDRY_DISABLE_LOCAL_AUTH="false"; else export KIT_FOUNDRY_DISABLE_LOCAL_AUTH="true"; fi
fi

: "${RESOURCE_GROUP:?azure.resourceGroup missing in config.yaml}"
: "${KIT_LOCATION:?azure.location missing in config.yaml}"

echo "================================================"
echo "Foundry IQ Knowledge Kit - Deployment"
echo "================================================"

echo "Creating resource group '$RESOURCE_GROUP' ..."
az group create --name "$RESOURCE_GROUP" --location "$KIT_LOCATION" --only-show-errors >/dev/null

# --- Build the MCP server image server-side ---
SUB_ID="$(az account show --query id -o tsv)"
HASH="$(printf '%s' "${RESOURCE_GROUP}${SUB_ID}" | sha256sum | cut -c1-12)"
ACR_NAME="fiqkit${HASH}"
echo "Ensuring Azure Container Registry '$ACR_NAME' ..."
az acr create --resource-group "$RESOURCE_GROUP" --name "$ACR_NAME" --sku Basic --admin-enabled true --only-show-errors >/dev/null

if [ -z "${KIT_MCP_FORCE_BUILD:-}" ] && az acr repository show --name "$ACR_NAME" --image mcp-jena:latest --only-show-errors --output none 2>/dev/null; then
  echo "MCP image already present in ACR - skipping build (set KIT_MCP_FORCE_BUILD=1 to rebuild)."
else
  echo "Building MCP image from $MCP_JENA_REPO via ACR Tasks ..."
  az acr build --registry "$ACR_NAME" --image mcp-jena:latest "$MCP_JENA_REPO" --only-show-errors
fi

export KIT_ACR_LOGIN_SERVER="$(az acr show --name "$ACR_NAME" --query loginServer -o tsv)"
export KIT_MCP_IMAGE="${KIT_ACR_LOGIN_SERVER}/mcp-jena:latest"
export KIT_ACR_USERNAME="$(az acr credential show --name "$ACR_NAME" --query username -o tsv)"
export KIT_ACR_PASSWORD="$(az acr credential show --name "$ACR_NAME" --query 'passwords[0].value' -o tsv)"

# --- Auto-generate secrets if not pinned ---
[ -z "${KIT_FUSEKI_ADMIN_PASSWORD:-}" ] && { export KIT_FUSEKI_ADMIN_PASSWORD="$(openssl rand -hex 24)"; echo "Generated Fuseki admin password (internal only)."; }
[ -z "${KIT_MCP_API_KEY:-}" ] && { export KIT_MCP_API_KEY="$(openssl rand -hex 32)"; echo "Generated MCP API key (shown at the end for Foundry IQ)."; }

# --- Deploy Bicep ---
echo "Deploying Bicep template..."
az deployment group create --name fiq-kit-deploy --resource-group "$RESOURCE_GROUP" \
  --template-file main.bicep --parameters main.bicepparam --only-show-errors --output none
echo "Deployment completed successfully"

Q() { az deployment group show -g "$RESOURCE_GROUP" -n fiq-kit-deploy --query "properties.outputs.$1.value" -o tsv; }
MCP_ENDPOINT="$(Q mcpServerEndpoint)"
STORAGE_ACCOUNT="$(Q storageAccountName)"
FILE_SHARE="$(Q fileShareName)"

# --- Persistent TDB2 dataset config + restart Fuseki ---
echo "Configuring persistent TDB2 dataset '$DATASET' on the Azure Files share..."
STORAGE_KEY="$(az storage account keys list -g "$RESOURCE_GROUP" -n "$STORAGE_ACCOUNT" --query '[0].value' -o tsv)"
[ -n "$STORAGE_KEY" ] || { echo "ERROR: could not read storage key"; exit 1; }
CFG_TMP="$(mktemp)"
sed "s/__DATASET__/${DATASET}/g" fuseki/dataset.ttl.tmpl > "$CFG_TMP"
az storage directory create --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" --share-name "$FILE_SHARE" --name configuration --only-show-errors --output none
az storage file upload --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" --share-name "$FILE_SHARE" --source "$CFG_TMP" --path "configuration/${DATASET}.ttl" --only-show-errors --output none
rm -f "$CFG_TMP"

echo "Restarting Fuseki to load the persistent dataset..."
FUSEKI_REV="$(az containerapp show -g "$RESOURCE_GROUP" -n "$FUSEKI_NAME" --query properties.latestRevisionName -o tsv)"
az containerapp revision restart -g "$RESOURCE_GROUP" -n "$FUSEKI_NAME" --revision "$FUSEKI_REV" --only-show-errors --output none

# --- Wait for MCP health, then load RDF ---
HEALTH_URL="${MCP_ENDPOINT%/mcp}/health"
echo "Waiting for MCP server to become healthy..."
READY=false
for _ in $(seq 1 30); do
  CODE="$(curl -s -o /dev/null -w '%{http_code}' "$HEALTH_URL" || true)"
  if [ "$CODE" = "200" ]; then READY=true; break; fi
  sleep 5
done
if [ "$READY" = true ]; then
  echo "Loading rdf/*.ttl into dataset '$DATASET' via the MCP endpoint..."
  ./load-rdf.sh "$MCP_ENDPOINT" "$KIT_MCP_API_KEY" "$DATASET"
else
  echo "WARNING: MCP health check did not pass in time; run ./load-rdf.sh manually later."
fi

# --- Configure Foundry (models, RBAC, MCP knowledge-source connection) ---
if [ "$FOUNDRY_ENABLED" = "true" ]; then
  echo "Configuring Azure AI Foundry account/project..."
  MODELS_JSON_FILE="$(mktemp)"
  yq -o=json '.foundry.models' config.yaml > "$MODELS_JSON_FILE"
  export RESOURCE_GROUP FOUNDRY_ACCOUNT FOUNDRY_PROJECT FOUNDRY_PROJECT_ID
  export FOUNDRY_ACCOUNT="$(Q foundryAccountName)"
  export FOUNDRY_PROJECT="$(Q foundryProjectName)"
  export FOUNDRY_PROJECT_ID="$(Q foundryProjectId)"
  export FOUNDRY_DISABLE_LOCAL_AUTH="$KIT_FOUNDRY_DISABLE_LOCAL_AUTH"
  export FOUNDRY_GRANT_ROLES="$(y '.foundry.grantDeployerRoles')"
  export FOUNDRY_WIRE_MCP="$(y '.foundry.wireMcpKnowledgeSource')"
  export MCP_CONNECTION_NAME="$(y '.foundry.mcpConnectionName')"
  export MCP_ENDPOINT MCP_API_KEY="$KIT_MCP_API_KEY" MCP_AUTH_HEADER
  export MODELS_JSON="$MODELS_JSON_FILE"
  ./foundry-setup.sh
  rm -f "$MODELS_JSON_FILE"
fi

echo ""
echo "================================================"
echo "Deployment Complete"
echo "================================================"
echo "MCP Knowledge Source (for a Foundry IQ MCP connection):"
echo "  URL     : $MCP_ENDPOINT"
echo "  Auth    : header '$MCP_AUTH_HEADER' (or 'Authorization: Bearer <key>')"
echo "  API key : $KIT_MCP_API_KEY"
echo "  Dataset : $DATASET"
if [ "$FOUNDRY_ENABLED" = "true" ]; then
  echo ""
  echo "Azure AI Foundry:"
  echo "  Account  : $(Q foundryAccountName)"
  echo "  Endpoint : $(Q foundryEndpoint)"
  echo "  Project  : $(Q foundryProjectName)"
  echo "  MCP conn : $(y '.foundry.mcpConnectionName') -> $MCP_ENDPOINT"
fi
