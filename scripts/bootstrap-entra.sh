#!/usr/bin/env bash
# Bootstraps Entra ID app registrations for the ReBAC POC.
#
# Creates:
#   - 1 API app registration with appRoles: ReadOnly, TeamMember, Admin
#   - 3 client app registrations (Alice user-ish + 2 service principals)
#   - assigns roles to each client
#   - prints an OID_MAP suitable for the API's env var
#
# Requires: az CLI logged in to the target tenant.
# Usage:    ./scripts/bootstrap-entra.sh <env-name>

set -euo pipefail

ENV_NAME="${1:-rebac-poc}"
API_APP_NAME="${ENV_NAME}-api"

echo ">> creating API app registration: ${API_APP_NAME}"

API_APP_ID=$(az ad app create \
  --display-name "${API_APP_NAME}" \
  --identifier-uris "api://${API_APP_NAME}" \
  --query appId -o tsv)

API_OBJECT_ID=$(az ad app show --id "${API_APP_ID}" --query id -o tsv)

# appRoles cannot be set on `app create` for some CLI versions — patch them in.
APP_ROLES='[
  {"id":"11111111-1111-1111-1111-111111111111","allowedMemberTypes":["User","Application"],"description":"Read-only access","displayName":"ReadOnly","value":"ReadOnly","isEnabled":true},
  {"id":"22222222-2222-2222-2222-222222222222","allowedMemberTypes":["User","Application"],"description":"Member of an owning v-team","displayName":"TeamMember","value":"TeamMember","isEnabled":true},
  {"id":"33333333-3333-3333-3333-333333333333","allowedMemberTypes":["User","Application"],"description":"Break-glass admin","displayName":"Admin","value":"Admin","isEnabled":true}
]'

az rest --method PATCH \
  --url "https://graph.microsoft.com/v1.0/applications/${API_OBJECT_ID}" \
  --headers "Content-Type=application/json" \
  --body "{\"appRoles\": ${APP_ROLES}}"

# Ensure SP exists for the API.
az ad sp create --id "${API_APP_ID}" >/dev/null 2>&1 || true
API_SP_OBJECT_ID=$(az ad sp show --id "${API_APP_ID}" --query id -o tsv)

declare -A CLIENTS=(
  ["sp-readonly"]="ReadOnly:11111111-1111-1111-1111-111111111111"
  ["sp-admin"]="Admin:33333333-3333-3333-3333-333333333333"
  ["sp-outsider"]="none:none"
)

OID_MAP_PAIRS=()

for client in "${!CLIENTS[@]}"; do
  spec="${CLIENTS[$client]}"
  role_name="${spec%%:*}"
  role_id="${spec##*:}"
  display="${ENV_NAME}-${client}"

  echo ">> creating client app: ${display}"
  CLIENT_APP_ID=$(az ad app create --display-name "${display}" --query appId -o tsv)
  az ad sp create --id "${CLIENT_APP_ID}" >/dev/null 2>&1 || true
  CLIENT_SP_OBJECT_ID=$(az ad sp show --id "${CLIENT_APP_ID}" --query id -o tsv)

  if [[ "${role_name}" != "none" ]]; then
    echo ">> assigning appRole ${role_name} on API to ${display}"
    az rest --method POST \
      --url "https://graph.microsoft.com/v1.0/servicePrincipals/${CLIENT_SP_OBJECT_ID}/appRoleAssignments" \
      --headers "Content-Type=application/json" \
      --body "{\"principalId\":\"${CLIENT_SP_OBJECT_ID}\",\"resourceId\":\"${API_SP_OBJECT_ID}\",\"appRoleId\":\"${role_id}\"}"
  fi

  OID_MAP_PAIRS+=("${CLIENT_SP_OBJECT_ID}=${client}")
done

OID_MAP="$(IFS=';'; echo "${OID_MAP_PAIRS[*]}")"

cat <<EOF

================================================================================
Bootstrap complete.

Set these for azd (and the API container env):

  azd env set AZURE_TENANT_ID    $(az account show --query tenantId -o tsv)
  azd env set API_AUDIENCE       api://${API_APP_NAME}
  azd env set OID_MAP            "${OID_MAP}"
  azd env set AUTH_MODE          entra

Then redeploy:

  azd deploy api

================================================================================
EOF
