# azd preprovision hook (Windows / PowerShell).
# Generates the secrets the Bicep template needs and stores them in the azd
# environment so they flow into main.parameters.json on the following provision.
#   - MCP_API_KEY          : protects the public mcp-jena endpoint (Foundry IQ)
#   - FUSEKI_ADMIN_PASSWORD: guards the internal Fuseki admin/write endpoints
# Values are generated only once; re-runs reuse the stored secrets.
$ErrorActionPreference = 'Stop'

function New-Secret([int]$Bytes) {
    [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes($Bytes)).ToLower()
}

if ([string]::IsNullOrWhiteSpace($env:MCP_API_KEY)) {
    $key = New-Secret 32
    azd env set MCP_API_KEY $key | Out-Null
    Write-Host "Generated MCP_API_KEY (stored in the azd environment)." -ForegroundColor Yellow
}
else {
    Write-Host "Reusing existing MCP_API_KEY from the azd environment." -ForegroundColor Green
}

if ([string]::IsNullOrWhiteSpace($env:FUSEKI_ADMIN_PASSWORD)) {
    $pwd = New-Secret 24
    azd env set FUSEKI_ADMIN_PASSWORD $pwd | Out-Null
    Write-Host "Generated FUSEKI_ADMIN_PASSWORD (stored in the azd environment)." -ForegroundColor Yellow
}
else {
    Write-Host "Reusing existing FUSEKI_ADMIN_PASSWORD from the azd environment." -ForegroundColor Green
}
