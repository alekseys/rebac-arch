# Local dev against an already-running Fuseki (on host :3030).
# Discovers the first named graph, adds data/relationships.ttl (the ReBAC
# bridge) into it, then runs the app scoped to that graph. Fuseki is NOT
# started here (use `docker compose up` if you want the bundled one instead).

$graph = & "$PSScriptRoot\scripts\seed-local-fuseki.ps1" -FusekiBase "http://localhost:3030/ekg"
if (-not $graph) { Write-Host "Seeding failed; aborting." -ForegroundColor Red; exit 1 }

$env:FUSEKI_URL = "http://host.docker.internal:3030/ekg/sparql"
$env:FUSEKI_GRAPH = $graph          # query the discovered named graph
$env:REFRESH_SECONDS = "0"          # load once at startup; no 30s polling
docker compose up --build --no-deps opa api