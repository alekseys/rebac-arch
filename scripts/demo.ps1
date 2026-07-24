param(
    [string]$Base = $env:REBAC_API_BASE
)

if (-not $Base) {
    throw "Set -Base <url> or `$env:REBAC_API_BASE (e.g. https://apim-....azure-api.net or http://localhost:8080)."
}
$base = $Base.TrimEnd('/')

function Invoke-Authorize($Label, $Principal, $Roles, $Clearance, $Action, $Resource, $Expected) {
    Write-Host ""
    Write-Host "=== $Label (expected: $Expected) ===" -ForegroundColor Cyan
    $body = @{ action = $Action; resource = $Resource } | ConvertTo-Json -Compress
    $resp = Invoke-RestMethod -Uri "$base/authorize" -Method Post `
        -Headers @{
            "X-Principal-Id"        = $Principal
            "X-Principal-Roles"     = $Roles
            "X-Principal-Clearance" = "$Clearance"
            "Content-Type"          = "application/json"
        } -Body $body -TimeoutSec 30
    $resp | ConvertTo-Json -Depth 5
}

Write-Host "=== healthz ===" -ForegroundColor Cyan
Invoke-RestMethod -Uri "$base/healthz" | ConvertTo-Json -Depth 5

Invoke-Authorize "Alice reads atlas-roadmap"       "alice"       "TeamMember" 2 "read"  "doc-atlas-roadmap"  "ALLOW"
Invoke-Authorize "Alice reads atlas-budget"        "alice"       "TeamMember" 2 "read"  "doc-atlas-budget"   "DENY (clearance)"
Invoke-Authorize "Bob reads atlas-budget"          "bob"         "TeamMember" 3 "read"  "doc-atlas-budget"   "ALLOW"
Invoke-Authorize "Carol reads atlas-roadmap"       "carol"       "TeamMember" 1 "read"  "doc-atlas-roadmap"  "DENY (membership)"
Invoke-Authorize "SP-outsider reads atlas-public"  "sp-outsider" "ReadOnly"   1 "read"  "doc-atlas-public"   "DENY (membership)"
Invoke-Authorize "SP-readonly writes atlas-public" "sp-readonly" "ReadOnly"   1 "write" "doc-atlas-public"   "DENY (action)"
Invoke-Authorize "SP-admin writes orion-incident"  "sp-admin"    "Admin"      3 "write" "doc-orion-incident" "ALLOW (admin)"

Write-Host ""
Write-Host "--- Itron EKG org hierarchy (department + reportsTo) ---" -ForegroundColor DarkCyan
Invoke-Authorize "Bob reads ea-standards (own dept)"      "bob"   "TeamMember" 3 "read" "doc-ea-standards"   "ALLOW (own department)"
Invoke-Authorize "Bob reads finance-budget (subordinate)" "bob"   "TeamMember" 3 "read" "doc-finance-budget" "ALLOW (via reportsTo)"
Invoke-Authorize "Alice reads finance-public (top mgr)"   "alice" "TeamMember" 2 "read" "doc-finance-public" "ALLOW (via reportsTo)"
Invoke-Authorize "Alice reads finance-budget"             "alice" "TeamMember" 2 "read" "doc-finance-budget" "DENY (clearance)"
Invoke-Authorize "Carol reads finance-public (own dept)"  "carol" "TeamMember" 1 "read" "doc-finance-public" "ALLOW (own department)"
Invoke-Authorize "Carol reads ea-standards"               "carol" "TeamMember" 3 "read" "doc-ea-standards"   "DENY (unreachable dept)"

Write-Host ""
Write-Host "=== Alice's visible doc list ===" -ForegroundColor Cyan
Invoke-RestMethod -Uri "$base/documents" -Headers @{
    "X-Principal-Id"        = "alice"
    "X-Principal-Roles"     = "TeamMember"
    "X-Principal-Clearance" = "2"
} | ConvertTo-Json -Depth 5

Write-Host ""
Write-Host "=== Bob's visible doc list ===" -ForegroundColor Cyan
Invoke-RestMethod -Uri "$base/documents" -Headers @{
    "X-Principal-Id"        = "bob"
    "X-Principal-Roles"     = "TeamMember"
    "X-Principal-Clearance" = "3"
} | ConvertTo-Json -Depth 5
