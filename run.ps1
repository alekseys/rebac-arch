$env:FUSEKI_URL = "http://host.docker.internal:3030/ekg/sparql"
$env:REFRESH_SECONDS = "0"   # load the graph once at startup; no 30s polling
# Query a specific named graph (multi-tenant). Leave unset for the default graph:
$env:FUSEKI_GRAPH = "urn:itron:ekg:hr"
docker compose up --build --no-deps opa api