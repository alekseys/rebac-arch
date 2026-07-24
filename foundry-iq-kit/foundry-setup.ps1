<#
.SYNOPSIS
  Post-deployment configuration of the Foundry (AIServices) account + project:
    1. Create model deployments (tolerating per-model quota/access errors)
    2. Grant the signed-in deployer the data-plane roles (RBAC-only accounts)
    3. Wire the kit's mcp-jena endpoint into the project as a RemoteTool/MCP
       knowledge-source connection (same shape as alesai's knowledge_base tools)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ResourceGroup,
    [Parameter(Mandatory = $true)][string]$AccountName,
    [Parameter(Mandatory = $true)][string]$ProjectName,
    [Parameter(Mandatory = $true)][string]$ProjectId,
    [string]$ModelsJsonPath,
    [bool]$DisableLocalAuth = $true,
    [bool]$GrantDeployerRoles = $true,
    [bool]$WireMcp = $true,
    [string]$McpConnectionName = 'fuseki-kb',
    [string]$McpEndpoint,
    [string]$McpApiKey,
    [string]$McpAuthHeader = 'x-api-key'
)
$ErrorActionPreference = 'Stop'
$apiVersion = '2025-06-01'
$accountId = az cognitiveservices account show -g $ResourceGroup -n $AccountName --query id -o tsv

# --- 1. Model deployments ---
if ($ModelsJsonPath -and (Test-Path $ModelsJsonPath)) {
    $models = Get-Content $ModelsJsonPath -Raw | ConvertFrom-Json
    foreach ($m in @($models)) {
        if (-not $m.name) { continue }
        az cognitiveservices account deployment show -g $ResourceGroup -n $AccountName --deployment-name $m.name --only-show-errors --output none 2>$null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  model '$($m.name)' already deployed - skipping." -ForegroundColor DarkGray
            continue
        }
        Write-Host "  deploying model '$($m.name)' ($($m.model)) ..." -ForegroundColor Green
        $azArgs = @(
            'cognitiveservices', 'account', 'deployment', 'create',
            '-g', $ResourceGroup, '-n', $AccountName,
            '--deployment-name', $m.name,
            '--model-name', $m.model,
            '--model-format', ($(if ($m.format) { $m.format } else { 'OpenAI' })),
            '--sku-name', ($(if ($m.sku) { $m.sku } else { 'GlobalStandard' })),
            '--sku-capacity', ($(if ($m.capacity) { [string]$m.capacity } else { '10' })),
            '--only-show-errors'
        )
        if ($m.version) { $azArgs += @('--model-version', [string]$m.version) }
        az @azArgs --output none
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  ! model '$($m.name)' failed (quota/access?). Continuing." -ForegroundColor Yellow
        }
    }
}

# --- 2. Grant the signed-in deployer data-plane roles (RBAC-only accounts) ---
if ($DisableLocalAuth -and $GrantDeployerRoles) {
    $me = az ad signed-in-user show --query id -o tsv 2>$null
    if ([string]::IsNullOrWhiteSpace($me)) {
        Write-Host "  (could not resolve signed-in user; skipping role grants - assign roles manually)" -ForegroundColor Yellow
    }
    else {
        foreach ($role in @('Cognitive Services User', 'Cognitive Services OpenAI User', 'Azure AI Developer')) {
            az role assignment create --assignee-object-id $me --assignee-principal-type User --role $role --scope $accountId --only-show-errors --output none 2>$null
        }
        Write-Host "  granted deployer: Cognitive Services User / OpenAI User / Azure AI Developer" -ForegroundColor Green
    }
}

# --- 3. MCP knowledge-source connection on the project ---
if ($WireMcp -and $McpEndpoint -and $McpApiKey) {
    $body = @{
        properties = @{
            category      = 'RemoteTool'
            authType      = 'CustomKeys'
            group         = 'GenericProtocol'
            target        = $McpEndpoint
            isSharedToAll = $false
            metadata      = @{ type = 'mcp' }
            credentials   = @{ keys = @{ "$McpAuthHeader" = $McpApiKey } }
        }
    } | ConvertTo-Json -Depth 8
    $tmp = New-TemporaryFile
    [System.IO.File]::WriteAllText($tmp.FullName, $body)
    $url = "https://management.azure.com$ProjectId/connections/$McpConnectionName" + "?api-version=$apiVersion"
    az rest --method put --url $url --body "@$($tmp.FullName)" --headers "Content-Type=application/json" --only-show-errors --output none
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  created MCP knowledge-source connection '$McpConnectionName' -> $McpEndpoint" -ForegroundColor Green
    }
    else {
        Write-Host "  ! could not create the MCP connection automatically; add it in the Foundry portal:" -ForegroundColor Yellow
        Write-Host "      Type: MCP / custom tool | URL: $McpEndpoint | Header: $McpAuthHeader" -ForegroundColor Yellow
    }
}
