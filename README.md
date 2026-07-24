# ReBAC POC

End-to-end **Relationship-Based Access Control** demonstrator. Implements the
*authorization slice* of a knowledge-graph-backed retrieval architecture and
stubs everything upstream (ingestion) and downstream (retrieval / agent UX).

Live demo (if deployed): the deployed URL is written to `.azure/<env>/.env`
as `APIM_URL` after `azd up`.

## Run it locally — two ways

Requires Docker. Both serve the playground at
[http://localhost:8080/](http://localhost:8080/).

**1. Self-contained (bundled Fuseki).** Brings up Fuseki + OPA + API, with all TTL files in 
`/data` folder baked into Fuseki's default graph:

```bash
docker compose up --build
```

**2. Against a Fuseki you already run (multi-tenant named graph).** Point at an
existing Fuseki on `localhost:3030`; [run.ps1](run.ps1) discovers its **first
named graph**, injects only `data/relationships.ttl` (the ReBAC bridge) into it,
and runs the app scoped to that graph:

```powershell
./run.ps1
```

See [Quick start — local](#quick-start--local) for details, environment
variables (`FUSEKI_URL`, `FUSEKI_GRAPH`, `REFRESH_SECONDS`), and the bash
equivalents.

## Deploy to Azure — self-contained (with Foundry IQ)

One command provisions the whole stack to Azure Container Apps. Fuseki is
**self-contained**: all TTL files in `/data` (`relationships.ttl` +
`itron-ekg.ttl`) are baked into its image and loaded into the default graph, so
no external graph is required. Turn on Foundry IQ to also provision an Azure AI
Foundry project (and, optionally, two Azure AI Search knowledge bases):

```powershell
azd auth login
azd env set DEPLOY_FOUNDRY true      # Azure AI Foundry (AIServices) project + models
azd env set DEPLOY_KNOWLEDGE true    # optional: two knowledge bases (HR blob + mcp-jena)
azd up
```

This deploys **api+opa**, **fuseki** (all graph files baked in), and
**mcp-jena**, then wires mcp-jena into Foundry IQ. For a plain deploy without
Foundry, just run `azd up`. See [Deploy to Azure](#deploy-to-azure) for the full
walkthrough, the gateway-secret note, and knowledge-base caveats (Azure AI
Search is a paid, preview resource).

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
│       in-memory dataset (loaded from baked TTL)      │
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
| [data/relationships.ttl](data/relationships.ttl) | Stubbed ReBAC graph: principals, v-teams, docs, sensitivity tiers, and the org bridge (`:holdsPosition`, department-owned docs) |
| [data/itron-ekg.ttl](data/itron-ekg.ttl) | Itron EKG org graph (positions, departments, cost centers, `reportsTo`, RDF-star temporal provenance). Loaded alongside `relationships.ttl`; kept verbatim so existing EKG apps still work |
| [policy/rebac.rego](policy/rebac.rego) | OPA policy — the **only** place authorization rules live |
| [policy/rebac_test.rego](policy/rebac_test.rego) | `opa test` unit tests over the policy |
| [services/api/](services/api/) | FastAPI PEP, OPA client, Fuseki SPARQL client, playground UI |
| [services/opa/Dockerfile](services/opa/Dockerfile) | Thin wrapper around `openpolicyagent/opa` for local dev |
| [services/fuseki/Dockerfile](services/fuseki/Dockerfile) | Builds Apache Jena Fuseki 6.1.0 from the official ASF release (Java 21) with the demo TTL baked in |
| [tests/cases.yaml](tests/cases.yaml) | End-to-end allow/deny matrix |
| [tests/test_authz.py](tests/test_authz.py) | pytest harness — runs the matrix against a live API |
| [infra/main.bicep](infra/main.bicep) | azd entrypoint |
| [infra/resources.bicep](infra/resources.bicep) | ACR, Container Apps Env, three Container Apps (api+opa, fuseki, mcp-jena), optional Foundry |
| [infra/apim-policy.xml](infra/apim-policy.xml) | APIM inbound policy (rate-limit + secret injection) |
| [foundry-iq-kit/](foundry-iq-kit/) | mcp-jena + Foundry helpers reused by the deployment: `load-rdf.*`, `foundry-setup.*`, and `knowledge-setup.ps1` (AI Search knowledge bases) |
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

### Use a Fuseki already running on your host

The API connects to whatever `FUSEKI_URL` points at (default: the bundled
`fuseki` container). To skip the bundled container and use a Fuseki already
running on your machine at `localhost:3030`, start only the `api` + `opa`
services and override the URL — from a container, the host is reached via
`host.docker.internal`:

```powershell
$env:FUSEKI_URL = "http://host.docker.internal:3030/ds/sparql"
docker compose up --build --no-deps opa api
```

```bash
FUSEKI_URL="http://host.docker.internal:3030/ds/sparql" docker compose up --build --no-deps opa api
```

The `--no-deps` flag (plus `depends_on: required: false` on the API) skips the
bundled `fuseki` service. Your host Fuseki must serve the dataset at the path in
`FUSEKI_URL` (default `/ds`); load it with the combined graph via
`fuseki-server --file=data/relationships.ttl --file=data/itron-ekg.ttl --update /ds`
or your own loader. Adjust the dataset name in `FUSEKI_URL` if it differs.

#### Multi-tenant: seed the ReBAC bridge into an existing named graph

If your host Fuseki already holds tenant data in a **named graph** (e.g. the
Itron EKG org graph), use [run.ps1](run.ps1). It discovers the **first named
graph**, adds `data/relationships.ttl` (the ReBAC bridge only — principals,
`:holdsPosition`, department-owned docs) into it, then runs the app scoped to
that graph (`FUSEKI_GRAPH`) with polling disabled:

```powershell
./run.ps1
```

This mirrors the Azure deployment (where **both** `relationships.ttl` and
`itron-ekg.ttl` are baked into the Fuseki image and loaded into the default
graph); locally, only `relationships.ttl` is injected into your existing named
graph. Target a specific graph instead of discovering one:

```powershell
./scripts/seed-local-fuseki.ps1 -FusekiBase http://localhost:3030/ekg -Graph urn:itron:ekg:hr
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

## Access model

Two ownership dimensions share one policy in [policy/rebac.rego](policy/rebac.rego):

1. **V-team membership** — a document `:ownedBy` a v-team is readable by that
   team's members (subject to clearance ≥ sensitivity).
2. **Org hierarchy (Itron EKG)** — a document `:ownedBy` a *department* is
   readable by any principal whose position is in that department **or** who
   (transitively) manages a position in it, via the EKG `reportsTo` chain.

The org graph in [data/itron-ekg.ttl](data/itron-ekg.ttl) is loaded unchanged
alongside the ReBAC graph; a thin bridge in
[data/relationships.ttl](data/relationships.ttl) only adds
`:holdsPosition` links and department-owned documents in the `http://rebac.demo/`
namespace, so apps that consume the EKG on its own are unaffected.

Demo chain (`P-3 → P-2 → P-1`; P-1/P-2 in **D-10**, P-3 in **D-20**):

| Principal | Position | Reaches departments |
|---|---|---|
| alice | P-1 (top) | D-10, D-20 |
| bob | P-2 | D-10, D-20 |
| carol | P-3 | D-20 |

The transitive reach is computed with OPA's `graph.reachable` (Rego forbids
recursive rules).

## Test the policy in isolation

```bash
opa test policy/
```

## Deploy to Azure

Prerequisites: `azd`, `az`, Docker, an Azure subscription.

```bash
azd auth login
azd init            # if this is the first time
azd up
```

> **Gateway secret (optional).** The API includes a bypass-prevention middleware
> that, when `GATEWAY_SECRET` is set, rejects any request lacking a matching
> `X-Gateway-Secret` header. This deployment exposes the API with **direct**
> external ingress (no APIM/gateway in front), so leave `GATEWAY_SECRET` unset
> for browser access. Only set it if you place a gateway (e.g. APIM) in front
> that injects the header — otherwise the endpoint returns `403 Forbidden`.

`azd up` provisions the resource group, Container Apps Environment, Container
Registry, and the three Container Apps (api+opa, fuseki, mcp-jena). Around that:

- the **preprovision** hook auto-generates `MCP_API_KEY` and
  `FUSEKI_ADMIN_PASSWORD` into the azd environment (only once; reused on re-runs);
- the **postdeploy** hook builds the **mcp-jena** image from its upstream git
  repo (`az acr build`) into this project's ACR, points the mcp-jena app at it,
  and loads `data/relationships.ttl` through the public mcp-jena endpoint.

Fuseki runs in-memory, loading `data/relationships.ttl` (baked into its image)
into the dataset at startup. This subscription's policy blocks Azure Files
(shared-key + public network access disabled), so the dataset is rebuilt from
the baked TTL on each restart — edit `data/relationships.ttl` and run
`azd deploy fuseki` to change it.

The API URL is written to `API_URL` in the azd env. Retrieve the Foundry IQ
knowledge-source values with:

```powershell
azd env get-value MCP_URL          # https://<fqdn>/mcp  (Server URL, Streamable HTTP)
azd env get-value MCP_API_KEY      # x-api-key / Bearer token
```

To point the demo script at the deployed API:

```powershell
$env:REBAC_API_BASE = azd env get-value API_URL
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

### Optional: Foundry IQ knowledge bases (Azure AI Search)

Mirrors the reference `alesai` project: provisions an **Azure AI Search**
service (plus an HR blob container) and configures **two knowledge bases**, each
exposed as an MCP endpoint and wired into the Foundry project as a `RemoteTool`
connection:

| Knowledge base | Knowledge source | Backing data |
|---|---|---|
| `kb-hr` | `ks-hr` (`azureBlob`) | HR policies in the `hrdocs` blob container (empty until you upload docs) |
| `kb-jena` | `ks-jena` (`mcpServer`) | the deployed **mcp-jena** endpoint (ReBAC / Itron EKG graph) |

```powershell
azd env set DEPLOY_FOUNDRY true       # required
azd env set DEPLOY_KNOWLEDGE true
azd up
```

The postdeploy hook ([foundry-iq-kit/knowledge-setup.ps1](foundry-iq-kit/knowledge-setup.ps1))
creates the knowledge sources, knowledge bases, and Foundry connections. AI
Search reads the HR container via its **managed identity** (no storage key).
Optional model overrides: `KNOWLEDGE_CHAT_MODEL`, `KNOWLEDGE_EMBEDDING_MODEL`.

Upload HR policies any time (ingestion picks them up):

```powershell
az storage blob upload-batch --account-name (azd env get-value HR_STORAGE_ACCOUNT) `
  --auth-mode login -d (azd env get-value HR_CONTAINER) -s ./hr-policies
```

> Azure AI Search (Basic tier, semantic ranker) is a **paid** resource and the
> knowledge-base APIs are **preview**. Leave `DEPLOY_KNOWLEDGE=false` (default)
> if you don't need it.

### Editing the graph or the policy

- Change `data/relationships.ttl` or `data/itron-ekg.ttl`, run
  `azd deploy fuseki`. Both files are baked into the Fuseki image and combined
  into one in-memory dataset; the API picks up the new graph on the next 30 s
  sync cycle.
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
