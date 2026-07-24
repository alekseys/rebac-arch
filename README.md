# ReBAC POC

End-to-end **Relationship-Based Access Control** demonstrator. Implements the
*authorization slice* of a knowledge-graph-backed retrieval architecture and
stubs everything upstream (ingestion) and downstream (retrieval / agent UX).

Live demo (if deployed): the deployed URL is written to `.azure/<env>/.env`
as `APIM_URL` after `azd up`.

## Architecture

```
Caller (browser / curl / agent)
        │  HTTPS
        ▼
┌──────────────────────────────────────────────────────┐
│ Azure API Management  (Consumption tier)             │
│   - global rate-limit: 60 calls / minute             │
│   - injects  X-Gateway-Secret  on every forward      │
└──────────────────────────────────────────────────────┘
        │  HTTPS + X-Gateway-Secret
        ▼
┌──────────────────────────────────────────────────────┐
│ Azure Container Apps Environment                     │
│                                                      │
│  ca-api  (external ingress)                          │
│   ├─ FastAPI  :8000   ← policy enforcement point     │
│   │    - gateway-secret middleware (bypass block)    │
│   │    - single-page playground UI at /              │
│   └─ OPA sidecar 127.0.0.1:8181 ← decision engine    │
│           │                                          │
│           │ SPARQL pull every 30s                    │
│           ▼                                          │
│  ca-fuseki  (internal ingress ONLY)                  │
│   └─ Apache Jena Fuseki 6.1.0 :3030                  │
│       persistent TDB2 dataset on Azure Files         │
│           ▲                                          │
│           │ internal FQDN (never public)             │
│  ca-mcp-jena  (external ingress, API-key)            │
│   └─ mcp-jena :8080  ← Foundry IQ knowledge source   │
└──────────────────────────────────────────────────────┘
        ▲  Streamable HTTP + x-api-key
        │
  Microsoft Foundry IQ (optional AIServices project)

Entra ID  (optional, off by default):
  rebac-api app reg      (appRoles: ReadOnly, TeamMember, Admin)
  rebac-client-sp-*      (three test service principals)
```

| Target arch block | This POC | Status |
|---|---|---|
| Public gateway with abuse controls | Azure API Management (Consumption tier) | real |
| RDF triplestore | Apache Jena Fuseki container, TTL-seeded, in-memory | real |
| Policy Decision Point | OPA sidecar next to the API | real |
| Policy Enforcement Point | FastAPI middleware + explicit `/authorize` endpoint | real |
| 3-tier sensitivity model | `:sensitivity` predicate + Rego `>=` comparison | real |
| Entra ID + appRoles | App regs + `AUTH_MODE=entra` code path | real (opt-in) |
| KG ingestion pipeline | Hand-edited `data/relationships.ttl` | **stubbed** |
| SharePoint / Purview labels | Encoded as `:sensitivity` on doc triples | **stubbed** |
| AI Search / retrieval engine | Hardcoded doc catalogue in the API | **stubbed** |
| Agent / chat front-end | Built-in single-page playground at `/` | **stubbed** |

## Repo layout

| Path | Purpose |
|---|---|
| [data/relationships.ttl](data/relationships.ttl) | Stubbed graph: principals, v-teams, docs, sensitivity tiers |
| [policy/rebac.rego](policy/rebac.rego) | OPA policy — the **only** place authorization rules live |
| [policy/rebac_test.rego](policy/rebac_test.rego) | `opa test` unit tests over the policy |
| [services/api/](services/api/) | FastAPI PEP, OPA client, Fuseki SPARQL client, playground UI |
| [services/opa/Dockerfile](services/opa/Dockerfile) | Thin wrapper around `openpolicyagent/opa` for local dev |
| [services/fuseki/Dockerfile](services/fuseki/Dockerfile) | Builds Apache Jena Fuseki 6.1.0 from the official ASF release (Java 21) with the demo TTL baked in |
| [tests/cases.yaml](tests/cases.yaml) | End-to-end allow/deny matrix |
| [tests/test_authz.py](tests/test_authz.py) | pytest harness — runs the matrix against a live API |
| [infra/main.bicep](infra/main.bicep) | azd entrypoint |
| [infra/resources.bicep](infra/resources.bicep) | ACR, Container Apps Env, three Container Apps (api+opa, fuseki, mcp-jena), Azure Files, optional Foundry |
| [infra/apim-policy.xml](infra/apim-policy.xml) | APIM inbound policy (rate-limit + secret injection) |
| [foundry-iq-kit/](foundry-iq-kit/) | mcp-jena helpers reused by the deployment: TDB2 dataset template, `load-rdf.*`, `foundry-setup.*` |
| [scripts/azd/](scripts/azd/) | azd `preprovision` (secret generation) + `postdeploy` (mcp image build, data load, Foundry wiring) hooks |
| [scripts/bootstrap-entra.sh](scripts/bootstrap-entra.sh) | Provisions Entra app regs + appRole assignments |
| [scripts/demo.ps1](scripts/demo.ps1) | Scripted allow/deny walkthrough against any endpoint |

## Quick start — local

Requires Docker.

```bash
docker compose up --build
```

Open the playground at [http://localhost:8080/](http://localhost:8080/) or run
the scripted demo:

```powershell
$env:REBAC_API_BASE = "http://localhost:8080"
./scripts/demo.ps1
```

Or hand-craft requests:

```bash
# Alice (TeamMember in vteam-atlas, clearance 2) reads internal Atlas roadmap.
curl -s http://localhost:8080/authorize \
  -H 'X-Principal-Id: alice' \
  -H 'X-Principal-Roles: TeamMember' \
  -H 'X-Principal-Clearance: 2' \
  -H 'Content-Type: application/json' \
  -d '{"action":"read","resource":"doc-atlas-roadmap"}' | jq
```

## Test the policy in isolation

```bash
opa test policy/
```

## Deploy to Azure

Prerequisites: `azd`, `az`, Docker, an Azure subscription.

```bash
azd auth login
azd init            # if this is the first time
azd env set GATEWAY_SECRET (openssl rand -hex 24)   # or any 32+ char random string
azd up
```

On Windows/PowerShell (no `openssl`), generate the secret with .NET instead:

```powershell
azd env set GATEWAY_SECRET ([Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(24)).ToLower())
azd up
```

`azd up` provisions the resource group, Container Apps Environment, Container
Registry, the three Container Apps (api+opa, fuseki, mcp-jena), Azure Files, and
the APIM instance. Around that:

- the **preprovision** hook auto-generates `MCP_API_KEY` and
  `FUSEKI_ADMIN_PASSWORD` into the azd environment (only once; reused on re-runs);
- the **postdeploy** hook builds the **mcp-jena** image from its upstream git
  repo (`az acr build`) into this project's ACR, points the mcp-jena app at it,
  uploads the persistent TDB2 dataset config to the Azure Files share, restarts
  Fuseki, and loads `data/relationships.ttl` through the public mcp-jena endpoint.

The gateway URL is written to `APIM_URL` in the azd env. Retrieve the Foundry IQ
knowledge-source values with:

```powershell
azd env get-value MCP_URL          # https://<fqdn>/mcp  (Server URL, Streamable HTTP)
azd env get-value MCP_API_KEY      # x-api-key / Bearer token
```

To point the demo script at the deployed gateway:

```powershell
$env:REBAC_API_BASE = azd env get-value APIM_URL
./scripts/demo.ps1
```

### mcp-jena knowledge source (Foundry IQ)

The **mcp-jena** Container App exposes the shared Fuseki over Streamable HTTP as
an MCP Knowledge Source. Add it to Foundry IQ with Server URL = `MCP_URL`,
transport **Streamable HTTP**, and auth header `x-api-key = <MCP_API_KEY>`.

The upstream image comes from an external git repo. Override it with
`azd env set MCP_JENA_REPO <git-url>` before `azd up`, or force a rebuild with
`azd env set MCP_FORCE_BUILD 1`.

### Optional: Azure AI Foundry

To also provision an Azure AI Foundry (AIServices) account + project with model
deployments and the mcp-jena knowledge-source connection pre-wired:

```powershell
azd env set DEPLOY_FOUNDRY true
azd up
```

### Editing the graph or the policy

- Change `data/relationships.ttl`, run `azd deploy fuseki`. The API picks up
  the new graph on the next 30 s sync cycle.
- Change `policy/rebac.rego`, run `opa test policy/`, then `azd deploy api`.
  The API re-uploads the policy to OPA at startup.

### Enable real Entra ID auth (optional)

```bash
./scripts/bootstrap-entra.sh <env-name>
# follow the printed `azd env set` commands, then:
azd deploy api
```

After this the API rejects requests without a valid Entra JWT. Service
principals authenticate via client credentials; their `oid` claim is mapped
to TTL principal ids via the `OID_MAP` env var.

## Security notes

- **Gateway secret pattern.** The API is publicly reachable via APIM but
  refuses any request that doesn't carry an `X-Gateway-Secret` matching a
  48-char random value known only to APIM and the container. This prevents
  bypass of the rate-limiter for callers who guess the ACA URL directly.
- **Fuseki is internal-only.** No public ingress on the graph store. Fuseki's
  `ADMIN_PASSWORD` in the Dockerfile is decorative — the admin UI is never
  reachable from outside the container network.
- **Auth defaults to dev mode.** `AUTH_MODE=dev` accepts `X-Principal-*`
  headers as truth — safe because APIM is in front and forwards on behalf of
  authenticated callers. For production, set `AUTH_MODE=entra`.
- **Closed-world policy.** OPA's `default allow := false` means a Fuseki
  outage produces deny-by-default, never accidental allow.

## What this proves

A single decision endpoint where:

1. Identity comes from Entra ID (via JWT once bootstrapped).
2. Relationships come from RDF triples queried over SPARQL — the same wire
   protocol a production enterprise knowledge graph would expose.
3. Sensitivity tiers gate access (ABAC overlay on ReBAC).
4. Decisions are emitted by OPA — policy lives outside the app code in
   ~30 lines of Rego that can be `git blame`d, signed, and unit-tested.
5. Swapping Fuseki for the real graph endpoint is one URL change; the policy
   and the code do not change.
