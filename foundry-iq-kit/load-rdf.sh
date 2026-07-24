#!/usr/bin/env bash
# Load local Turtle (.ttl) files into the deployed Fuseki dataset THROUGH the public,
# API-key-protected MCP server (execute_sparql_update). Fuseki itself is internal-only,
# so this is the supported ingress path for loading data from your workstation.
#
# Usage: ./load-rdf.sh <mcp-endpoint> <api-key> [dataset] [rdf-dir] [max-chars]
set -euo pipefail

MCP_ENDPOINT="${1:?Usage: load-rdf.sh <mcp-endpoint> <api-key> [dataset] [rdf-dir] [max-chars]}"
API_KEY="${2:?api key required}"
DATASET="${3:-ds}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RDF_DIR="${4:-$SCRIPT_DIR/rdf}"
MAX_CHARS="${5:-60000}"

command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required (used to JSON-encode SPARQL safely)."; exit 1; }
[ -d "$RDF_DIR" ] || { echo "ERROR: RDF directory not found: $RDF_DIR"; exit 1; }

COMMON=(-H "Authorization: Bearer $API_KEY" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream")

# --- MCP handshake: initialize -> capture session id -> notifications/initialized ---
HDR="$(mktemp)"
curl -s -D "$HDR" -o /dev/null -X POST "$MCP_ENDPOINT" "${COMMON[@]}" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"load-rdf","version":"1.0"}}}'
SID="$(grep -i '^mcp-session-id:' "$HDR" | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d '\r\n')"
rm -f "$HDR"
[ -n "$SID" ] || { echo "ERROR: MCP initialize failed (no session id). Check endpoint/key."; exit 1; }
curl -s -o /dev/null -X POST "$MCP_ENDPOINT" "${COMMON[@]}" -H "mcp-session-id: $SID" \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'

send_update() {
  # $1 = SPARQL update text
  local payload
  payload="$(jq -n --arg u "$1" --arg d "$DATASET" \
    '{jsonrpc:"2.0",id:(now|tostring),method:"tools/call",params:{name:"execute_sparql_update",arguments:{update:$u,dataset:$d}}}')"
  local resp
  resp="$(curl -s -X POST "$MCP_ENDPOINT" "${COMMON[@]}" -H "mcp-session-id: $SID" --data-binary "$payload")"
  if echo "$resp" | grep -qE '"isError"[[:space:]]*:[[:space:]]*true|"error"[[:space:]]*:[[:space:]]*\{'; then
    echo "  ! update rejected: $resp"
    return 1
  fi
  return 0
}

shopt -s nullglob
FILES=("$RDF_DIR"/*.ttl)
[ ${#FILES[@]} -gt 0 ] || { echo "No .ttl files found in $RDF_DIR"; exit 0; }

total_ok=0
for f in "${FILES[@]}"; do
  prefixes=""
  body=""
  batches=0
  ok=0
  flush() {
    [ -n "$body" ] || return 0
    batches=$((batches+1))
    if send_update "${prefixes}INSERT DATA {
${body}}"; then ok=$((ok+1)); fi
    body=""
  }
  while IFS= read -r line || [ -n "$line" ]; do
    trim="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    if printf '%s' "$trim" | grep -qE '^@prefix[[:space:]]+\S+[[:space:]]+<[^>]*>[[:space:]]*\.$'; then
      pfx="$(printf '%s' "$trim" | sed -E 's/^@prefix[[:space:]]+(\S+)[[:space:]]+<([^>]*)>[[:space:]]*\.$/PREFIX \1 <\2>/')"
      prefixes="${prefixes}${pfx}
"
      continue
    fi
    case "$trim" in @base*) continue ;; "") continue ;; esac
    body="${body}${line}
"
    case "$trim" in
      *.) [ "${#body}" -ge "$MAX_CHARS" ] && flush ;;
    esac
  done < "$f"
  flush

  if [ "$ok" -eq "$batches" ] && [ "$batches" -gt 0 ]; then
    echo "Loaded $(basename "$f")  ($ok/$batches batch(es))"
    total_ok=$((total_ok+1))
  else
    echo "Loaded $(basename "$f")  ($ok/$batches batch(es)) - some batches failed"
  fi
done
echo "RDF load complete: $total_ok/${#FILES[@]} file(s) fully loaded into dataset '$DATASET'."
