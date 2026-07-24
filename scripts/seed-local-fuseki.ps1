<#
.SYNOPSIS
  Seed an already-running (external) Fuseki for local dev.

  Discovers the FIRST named graph in the dataset and adds data/relationships.ttl
  (the ReBAC bridge: principals, :holdsPosition, department-owned docs) into it,
  leaving the existing tenant data (and itron-ekg.ttl) untouched.

  Prints the discovered graph URI as its only pipeline output, so run.ps1 can
  capture it and set FUSEKI_GRAPH. Use -Graph to target a specific graph instead
  of discovering one.

.NOTES
  This is the local counterpart to the Azure deployment, where BOTH TTLs are
  baked into the Fuseki image and loaded into the default graph. Locally, Fuseki
  is already running with your own (possibly multi-tenant) data in named graphs,
  so we only inject relationships.ttl into the first named graph.
#>
[CmdletBinding()]
param(
    # Dataset base URL on the host (no trailing /sparql), e.g. http://localhost:3030/ekg
    [string]$FusekiBase = 'http://localhost:3030/ekg',
    [string]$TtlPath = 'data/relationships.ttl',
    # Optional: target this graph instead of discovering the first named graph.
    [string]$Graph = ''
)
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$ttl = Join-Path $repoRoot $TtlPath
if (-not (Test-Path $ttl)) { Write-Host "ERROR: $TtlPath not found" -ForegroundColor Red; exit 1 }

$base = $FusekiBase.TrimEnd('/')
$queryUri = "$base/sparql"

# --- Discover the first named graph (unless one was supplied) ---
if ([string]::IsNullOrWhiteSpace($Graph)) {
    Write-Host "Discovering first named graph in $base ..." -ForegroundColor Green
    $q = 'SELECT DISTINCT ?g WHERE { GRAPH ?g { ?s ?p ?o } } ORDER BY ?g'
    try {
        $resp = Invoke-RestMethod -Uri $queryUri -Method Post -Body @{ query = $q } `
            -ContentType 'application/x-www-form-urlencoded' `
            -Headers @{ Accept = 'application/sparql-results+json' }
    }
    catch {
        Write-Host "ERROR: could not query $queryUri : $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    $Graph = $resp.results.bindings | ForEach-Object { $_.g.value } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($Graph)) {
        Write-Host "ERROR: no named graph found in $base. Load your tenant data first, or pass -Graph <uri>." -ForegroundColor Red
        exit 1
    }
    Write-Host "  first named graph: $Graph" -ForegroundColor Gray
}

# --- Add relationships.ttl into that named graph (Graph Store Protocol) ---
# POST = merge (add) rather than replace; RDF is a set so re-runs don't duplicate.
Write-Host "Adding $TtlPath into <$Graph> ..." -ForegroundColor Green
$enc = [uri]::EscapeDataString($Graph)
$loaded = $false
foreach ($gsp in @("$base/data?graph=$enc", "$base`?graph=$enc")) {
    try {
        Invoke-RestMethod -Uri $gsp -Method Post -InFile $ttl -ContentType 'text/turtle' | Out-Null
        $loaded = $true
        break
    }
    catch {
        # try the next candidate GSP endpoint
    }
}
if (-not $loaded) {
    Write-Host "ERROR: could not upload to the graph store. Ensure the dataset allows updates (GSP)." -ForegroundColor Red
    exit 1
}
Write-Host "  done." -ForegroundColor Green

# Sole pipeline output: the graph URI (so callers can set FUSEKI_GRAPH).
Write-Output $Graph
