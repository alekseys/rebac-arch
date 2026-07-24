#!/usr/bin/env bash
# azd preprovision hook (POSIX / bash).
# Generates the secrets the Bicep template needs and stores them in the azd
# environment so they flow into main.parameters.json on the following provision.
#   - MCP_API_KEY          : protects the public mcp-jena endpoint (Foundry IQ)
#   - FUSEKI_ADMIN_PASSWORD: guards the internal Fuseki admin/write endpoints
# Values are generated only once; re-runs reuse the stored secrets.
set -euo pipefail

gen_secret() { openssl rand -hex "$1"; }

if [ -z "${MCP_API_KEY:-}" ]; then
  azd env set MCP_API_KEY "$(gen_secret 32)" >/dev/null
  echo "Generated MCP_API_KEY (stored in the azd environment)."
else
  echo "Reusing existing MCP_API_KEY from the azd environment."
fi

if [ -z "${FUSEKI_ADMIN_PASSWORD:-}" ]; then
  azd env set FUSEKI_ADMIN_PASSWORD "$(gen_secret 24)" >/dev/null
  echo "Generated FUSEKI_ADMIN_PASSWORD (stored in the azd environment)."
else
  echo "Reusing existing FUSEKI_ADMIN_PASSWORD from the azd environment."
fi
