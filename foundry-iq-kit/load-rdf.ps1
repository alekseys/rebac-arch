<#
.SYNOPSIS
  Load local Turtle (.ttl) files into the deployed Fuseki dataset THROUGH the public,
  API-key-protected MCP server (execute_sparql_update). Fuseki itself is internal-only,
  so this is the supported ingress path for loading data from your workstation.

.NOTES
  Each file's @prefix declarations become SPARQL PREFIX lines; the remaining triples are
  wrapped in `INSERT DATA { ... }` and sent in size-bounded batches (split only at
  statement boundaries, i.e. lines ending in '.').
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$McpEndpoint,   # https://<fqdn>/mcp
    [Parameter(Mandatory = $true)][string]$ApiKey,
    [string]$Dataset = 'ds',
    [string]$RdfDir,
    [int]$MaxChars = 60000
)

$ErrorActionPreference = 'Stop'
if (-not $RdfDir) { $RdfDir = Join-Path $PSScriptRoot 'rdf' }
if (-not (Test-Path $RdfDir)) { throw "RDF directory not found: $RdfDir" }

$commonHeaders = @(
    '-H', "Authorization: Bearer $ApiKey",
    '-H', 'Content-Type: application/json',
    '-H', 'Accept: application/json, text/event-stream'
)

# --- MCP handshake: initialize -> capture session id -> notifications/initialized ---
$hdrFile = New-TemporaryFile
$initBody = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"load-rdf","version":"1.0"}}}'
curl.exe -s -D $hdrFile.FullName -o $null -X POST $McpEndpoint @commonHeaders -d $initBody
$sid = (Select-String -Path $hdrFile.FullName -Pattern 'mcp-session-id:\s*(.+)').Matches.Groups[1].Value
Remove-Item $hdrFile -Force -ErrorAction SilentlyContinue
if ([string]::IsNullOrWhiteSpace($sid)) {
    throw "MCP initialize failed (no session id). Check the endpoint URL and API key."
}
$sid = $sid.Trim()
$sessionHeaders = @('-H', "mcp-session-id: $sid")
curl.exe -s -o $null -X POST $McpEndpoint @commonHeaders @sessionHeaders -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'

function Send-Update {
    param([string]$UpdateSparql)
    $payload = @{
        jsonrpc = '2.0'
        id      = [guid]::NewGuid().ToString()
        method  = 'tools/call'
        params  = @{
            name      = 'execute_sparql_update'
            arguments = @{ update = $UpdateSparql; dataset = $Dataset }
        }
    } | ConvertTo-Json -Depth 8 -Compress

    $tmp = New-TemporaryFile
    [System.IO.File]::WriteAllText($tmp.FullName, $payload)
    $resp = curl.exe -s -X POST $McpEndpoint @commonHeaders @sessionHeaders --data-binary "@$($tmp.FullName)"
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue

    if ($resp -match '"isError"\s*:\s*true' -or $resp -match '"error"\s*:\s*\{') {
        Write-Host "  ! update rejected: $resp" -ForegroundColor Red
        return $false
    }
    return $true
}

$files = Get-ChildItem -Path $RdfDir -Filter *.ttl -File | Sort-Object Name
if (-not $files) { Write-Host "No .ttl files found in $RdfDir" -ForegroundColor Yellow; return }

$totalOk = 0
foreach ($f in $files) {
    $prefixes = [System.Text.StringBuilder]::new()
    $body = [System.Text.StringBuilder]::new()
    $batches = 0
    $ok = 0

    foreach ($line in [System.IO.File]::ReadLines($f.FullName)) {
        $trim = $line.Trim()
        if ($trim -match '^@prefix\s+(\S+)\s+<([^>]*)>\s*\.$') {
            [void]$prefixes.AppendLine("PREFIX $($Matches[1]) <$($Matches[2])>")
            continue
        }
        if ($trim -match '^@base\b') { continue }
        if ($trim.Length -eq 0) { continue }

        [void]$body.AppendLine($line)
        if ($trim.EndsWith('.') -and $body.Length -ge $MaxChars) {
            $update = $prefixes.ToString() + "INSERT DATA {`n" + $body.ToString() + "}"
            $batches++
            if (Send-Update $update) { $ok++ }
            [void]$body.Clear()
        }
    }
    if ($body.Length -gt 0) {
        $update = $prefixes.ToString() + "INSERT DATA {`n" + $body.ToString() + "}"
        $batches++
        if (Send-Update $update) { $ok++ }
    }

    if ($ok -eq $batches -and $batches -gt 0) {
        Write-Host "Loaded $($f.Name)  ($ok/$batches batch(es))" -ForegroundColor Green
        $totalOk++
    }
    else {
        Write-Host "Loaded $($f.Name)  ($ok/$batches batch(es)) - some batches failed" -ForegroundColor Yellow
    }
}
Write-Host "RDF load complete: $totalOk/$($files.Count) file(s) fully loaded into dataset '$Dataset'." -ForegroundColor Cyan
