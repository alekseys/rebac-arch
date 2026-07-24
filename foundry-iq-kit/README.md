# Foundry IQ Knowledge Kit

A small, self-contained package that deploys an **RDF knowledge source for Microsoft
Foundry IQ** to Azure Container Apps (ACA). Bring your own `.ttl` data — no other part
of the parent project is required.

It deploys:

| Component | Ingress | Purpose |
|-----------|---------|---------|
| **Apache Jena Fuseki** | internal only | SPARQL triple store holding your RDF (persisted on Azure Files) |
| **mcp-jena** MCP server | external (HTTPS) | Exposes Fuseki over Streamable HTTP so Foundry IQ can consume it as a Knowledge Source; protected by an API key |
| **Azure Files share** | — | Persists the Fuseki TDB2 dataset across restarts |
| **Azure AI Foundry** (optional) | — | An `AIServices` account + project with model deployments, mirroring the `alesai` reference, with the mcp-jena endpoint wired in as an MCP knowledge source |

Plus a Log Analytics workspace and an ACA managed environment.

```
Foundry IQ (project) ──MCP conn──▶ mcp-jena (public, API key) ──internal FQDN──▶ Fuseki ──▶ Azure Files (TDB2)
```

Fuseki is **never** exposed publicly. The only public surface is the MCP server, and it
requires the API key.

---

## Prerequisites

- **Azure CLI** installed and logged in: `az login` (and `az account set --subscription <id>` if needed)
- An Azure subscription where you can create resource groups, ACA, ACR, storage, and
  (if enabled) Azure AI Foundry / Cognitive Services
- **PowerShell** users: the `powershell-yaml` module (auto-installed by `deploy.ps1`)
- **bash** users: `yq`, `jq`, and `openssl`
- No Docker required — the MCP image is built server-side with `az acr build`

---

## Quick start

```bash
cp config.sample.yaml config.yaml
# edit config.yaml: set azure.resourceGroup + azure.location, models, and foundry.*
```

### PowerShell

```powershell
./deploy.ps1
```

### bash

```bash
./deploy.sh
```

The script provisions everything, loads the sample data in `rdf/`, configures the Foundry
project (models + the MCP knowledge-source connection), and prints the **MCP URL + API
key** and **Foundry endpoints**.

---

## Use your own knowledge source

1. Replace the files in **`rdf/`** with your own Turtle (`.ttl`) files (delete `sample.ttl`).
2. Re-run `./deploy.ps1` / `./deploy.sh` (fast on re-runs — the image build is skipped),
   or just reload data without redeploying:

   ```powershell
   ./load-rdf.ps1 -McpEndpoint 'https://<fqdn>/mcp' -ApiKey '<key>' -Dataset 'ds'
   ```
   ```bash
   ./load-rdf.sh 'https://<fqdn>/mcp' '<key>' 'ds'
   ```

`load-rdf` converts each file's `@prefix` lines to SPARQL `PREFIX` declarations and sends
the triples as `INSERT DATA { ... }` through the MCP endpoint, in statement-safe batches.

> Note: loading goes through the MCP `execute_sparql_update` tool because Fuseki is
> internal-only. This is ideal for small/medium datasets. For very large bulk loads,
> prefer offline `tdbloader` into the Azure Files share (advanced).

---

## Configure Foundry IQ

Add an **MCP Knowledge Source** with:

| Field | Value |
|-------|-------|
| **Server URL** | the printed `https://<fqdn>/mcp` (include the `/mcp` path) |
| **Transport** | Streamable HTTP |
| **Auth header** | `x-api-key` = `<API_KEY>` (or `Authorization` = `Bearer <API_KEY>`) |

The server advertises these tools: `execute_sparql_query`, `execute_sparql_update`,
`list_graphs`, `sparql_query_templates`.

### Retrieve the URL / key again later

```powershell
az deployment group show -g <rg> -n fiq-kit-deploy --query properties.outputs.mcpServerEndpoint.value -o tsv
az containerapp show -g <rg> -n mcp-jena --query "properties.template.containers[0].env[?name=='API_KEY'].value" -o tsv
```

---

## Settings reference (`config.yaml`)

Everything is configured in `config.yaml` (copy from `config.sample.yaml`). Highlights:

| Key | Notes |
|-----|-------|
| `azure.resourceGroup` / `azure.location` | Required |
| `names.*` | Resource names (ACA env, Log Analytics, Fuseki, MCP, file share) |
| `dataset` | Fuseki dataset name / MCP default dataset |
| `mcp.repo` | Git repo built via `az acr build` |
| `mcp.apiKey` | Blank => auto-generated (printed at the end) |
| `mcp.authHeader` | Header Foundry IQ uses (`x-api-key`) |
| `fuseki.adminPassword` | Blank => auto-generated (internal only) |
| `foundry.enabled` | `false` => deploy only Fuseki + MCP |
| `foundry.accountName` / `projectName` / `customSubDomain` | Foundry (AIServices) account + project |
| `foundry.allowKeyAuth` | `false` (default) => Entra/RBAC only (mirrors `alesai`); `true` => also enable account keys |
| `foundry.grantDeployerRoles` | Grant the signed-in deployer the data-plane roles on RBAC-only accounts |
| `foundry.wireMcpKnowledgeSource` / `mcpConnectionName` | Auto-create the RemoteTool/MCP connection to mcp-jena |
| `foundry.models[]` | Model deployments (name/model/version/format/sku/capacity) |

---

## What gets configured in Foundry

When `foundry.enabled: true`, the kit (via `foundry-setup.*`) also:

1. Creates each **model deployment** in `foundry.models` (per-model quota/access errors are
   tolerated so one bad model doesn't fail the whole run).
2. On RBAC-only accounts, grants the **signed-in deployer** `Cognitive Services User`,
   `Cognitive Services OpenAI User`, and `Azure AI Developer` on the account.
3. Creates a **RemoteTool / MCP connection** (`GenericProtocol`, `CustomKeys`) on the
   project pointing at the mcp-jena endpoint — the same connection shape the `alesai`
   project uses for its knowledge-base MCP tools.

> The generic-MCP connection is best-effort (Foundry IQ's custom-MCP support is new). If
> the automatic creation fails, the script prints the exact URL + header to add the
> connection in the Foundry portal.

---

## Security

- The MCP endpoint is **public** — its only protection is the API key. Keep it secret.
- **Rotate the key** by setting `KIT_MCP_API_KEY` to a new value and redeploying (or clear
  it to auto-generate a fresh one).
- Fuseki admin UI / write endpoints are guarded by `KIT_FUSEKI_ADMIN_PASSWORD` and are not
  reachable from the public internet.

---

## Teardown

```bash
az group delete --name <RESOURCE_GROUP> --yes --no-wait
```

---

## Notes & caveats

- **Single Fuseki replica.** A TDB2 dataset must be opened by exactly one process, so
  Fuseki runs `min=max=1` replica.
- **Persistence** uses an Azure Files (SMB) share mounted at `/fuseki`. If you ever see
  TDB lock/permission errors, confirm the share mounted read-write and that only one
  replica is running.
- Re-running `deploy` is safe/idempotent: the image build is skipped when present, and the
  dataset config upload + RDF load can be repeated.
