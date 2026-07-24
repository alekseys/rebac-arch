# =====================================================================================
# Foundry IQ Knowledge Kit - deploy (PowerShell), driven by config.yaml
#
#   1. Reads config.yaml
#   2. Creates the resource group
#   3. Builds the mcp-jena image server-side (az acr build)
#   4. Deploys Fuseki (internal) + MCP (external) + persistent Azure Files share,
#      and (optionally) an Azure AI Foundry account + project (Bicep)
#   5. Persists the Fuseki dataset (TDB2 assembler config on the share) + loads rdf/
#   6. Configures Foundry: model deployments, deployer RBAC, and the mcp-jena
#      MCP knowledge-source connection (foundry-setup.ps1)
#
# Prereqs: Azure CLI (az login). The 'powershell-yaml' module is auto-installed.
# Copy config.sample.yaml to config.yaml and edit it first.
# =====================================================================================
$ErrorActionPreference = 'Stop'
Set-Location -Path $PSScriptRoot

$configPath = Join-Path $PSScriptRoot 'config.yaml'
if (-not (Test-Path $configPath)) {
    Write-Host "ERROR: config.yaml not found. Copy config.sample.yaml to config.yaml and edit it." -ForegroundColor Red
    exit 1
}
if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
    Write-Host "Installing the 'powershell-yaml' module (CurrentUser scope)..." -ForegroundColor Green
    Install-Module powershell-yaml -Scope CurrentUser -Force -AllowClobber
}
Import-Module powershell-yaml
$cfg = ConvertFrom-Yaml (Get-Content $configPath -Raw)

# --- Map config.yaml -> variables + KIT_* env for the Bicep param file ---
$RESOURCE_GROUP = $cfg.azure.resourceGroup
$env:KIT_LOCATION = $cfg.azure.location
$env:KIT_ACA_ENV_NAME = $cfg.names.acaEnvironment
$env:KIT_LAW_NAME = $cfg.names.logAnalytics
$env:KIT_FUSEKI_NAME = $cfg.names.fuseki
$env:KIT_MCP_NAME = $cfg.names.mcp
$env:KIT_FILE_SHARE = $cfg.names.fileShare
$env:KIT_DATASET = $cfg.dataset
if ($cfg.mcp.apiKey) { $env:KIT_MCP_API_KEY = $cfg.mcp.apiKey }
if ($cfg.fuseki.adminPassword) { $env:KIT_FUSEKI_ADMIN_PASSWORD = $cfg.fuseki.adminPassword }

$MCP_JENA_REPO = $cfg.mcp.repo
$dataset = if ($cfg.dataset) { $cfg.dataset } else { 'ds' }
$fusekiName = if ($cfg.names.fuseki) { $cfg.names.fuseki } else { 'fuseki' }

$foundryEnabled = [bool]$cfg.foundry.enabled
$env:KIT_FOUNDRY_ENABLED = ("$foundryEnabled").ToLower()
if ($foundryEnabled) {
    $env:KIT_FOUNDRY_ACCOUNT = $cfg.foundry.accountName
    $env:KIT_FOUNDRY_PROJECT = $cfg.foundry.projectName
    $env:KIT_FOUNDRY_SUBDOMAIN = [string]$cfg.foundry.customSubDomain
    # allowKeyAuth => local auth NOT disabled
    $env:KIT_FOUNDRY_DISABLE_LOCAL_AUTH = ((-not [bool]$cfg.foundry.allowKeyAuth) ? 'true' : 'false')
}

if ([string]::IsNullOrWhiteSpace($RESOURCE_GROUP)) { Write-Host "ERROR: azure.resourceGroup missing in config.yaml" -ForegroundColor Red; exit 1 }
if ([string]::IsNullOrWhiteSpace($env:KIT_LOCATION)) { Write-Host "ERROR: azure.location missing in config.yaml" -ForegroundColor Red; exit 1 }

Write-Host "================================================" -ForegroundColor Cyan
Write-Host "Foundry IQ Knowledge Kit - Deployment" -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan

Write-Host "Creating resource group '$RESOURCE_GROUP' ..." -ForegroundColor Green
az group create --name $RESOURCE_GROUP --location $env:KIT_LOCATION --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: az group create failed" -ForegroundColor Red; exit 1 }

# --- Build the MCP server image server-side (no Docker required) ---
$subId = az account show --query id -o tsv
$sha = [System.Security.Cryptography.SHA256]::Create()
$hash = [Convert]::ToHexString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$RESOURCE_GROUP$subId"))).ToLower()
$acrName = "fiqkit" + $hash.Substring(0, 12)
Write-Host "Ensuring Azure Container Registry '$acrName' ..." -ForegroundColor Green
az acr create --resource-group $RESOURCE_GROUP --name $acrName --sku Basic --admin-enabled true --only-show-errors | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: az acr create failed" -ForegroundColor Red; exit 1 }

$mcpImageExists = $false
if ([string]::IsNullOrWhiteSpace($env:KIT_MCP_FORCE_BUILD)) {
    az acr repository show --name $acrName --image mcp-jena:latest --only-show-errors --output none 2>$null
    if ($LASTEXITCODE -eq 0) { $mcpImageExists = $true }
}
if ($mcpImageExists) {
    Write-Host "MCP image already present in ACR - skipping build (set KIT_MCP_FORCE_BUILD=1 to rebuild)." -ForegroundColor Green
}
else {
    Write-Host "Building MCP image from $MCP_JENA_REPO via ACR Tasks ..." -ForegroundColor Green
    az acr build --registry $acrName --image mcp-jena:latest $MCP_JENA_REPO --only-show-errors
    if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: az acr build failed" -ForegroundColor Red; exit 1 }
}

$env:KIT_ACR_LOGIN_SERVER = az acr show --name $acrName --query loginServer -o tsv
$env:KIT_MCP_IMAGE = "$($env:KIT_ACR_LOGIN_SERVER)/mcp-jena:latest"
$env:KIT_ACR_USERNAME = az acr credential show --name $acrName --query username -o tsv
$env:KIT_ACR_PASSWORD = az acr credential show --name $acrName --query "passwords[0].value" -o tsv

# --- Auto-generate secrets if the caller didn't pin them ---
if ([string]::IsNullOrWhiteSpace($env:KIT_FUSEKI_ADMIN_PASSWORD)) {
    $env:KIT_FUSEKI_ADMIN_PASSWORD = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(24)).ToLower()
    Write-Host "Generated Fuseki admin password (internal only)." -ForegroundColor Yellow
}
if ([string]::IsNullOrWhiteSpace($env:KIT_MCP_API_KEY)) {
    $env:KIT_MCP_API_KEY = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLower()
    Write-Host "Generated MCP API key (shown at the end for Foundry IQ)." -ForegroundColor Yellow
}

# --- Deploy the Bicep template ---
Write-Host "Deploying Bicep template..." -ForegroundColor Green
$deploymentOutput = az deployment group create `
    --name fiq-kit-deploy `
    --resource-group $RESOURCE_GROUP `
    --template-file main.bicep `
    --parameters main.bicepparam `
    --only-show-errors `
    --output json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: Deployment failed" -ForegroundColor Red; exit 1 }
Write-Host "Deployment completed successfully" -ForegroundColor Green

$o = $deploymentOutput.properties.outputs
$mcpEndpoint = $o.mcpServerEndpoint.value
$storageAccountName = $o.storageAccountName.value
$fileShareName = $o.fileShareName.value

# --- Upload the TDB2 assembler config so the dataset persists across restarts ---
Write-Host "Configuring persistent TDB2 dataset '$dataset' on the Azure Files share..." -ForegroundColor Green
$storageKey = az storage account keys list -g $RESOURCE_GROUP -n $storageAccountName --query "[0].value" -o tsv
if ([string]::IsNullOrWhiteSpace($storageKey)) { Write-Host "ERROR: could not read storage key" -ForegroundColor Red; exit 1 }

$cfgTtl = (Get-Content (Join-Path $PSScriptRoot 'fuseki/dataset.ttl.tmpl') -Raw) -replace '__DATASET__', $dataset
$cfgTmp = New-TemporaryFile
[System.IO.File]::WriteAllText($cfgTmp.FullName, $cfgTtl)
az storage directory create --account-name $storageAccountName --account-key $storageKey --share-name $fileShareName --name configuration --only-show-errors --output none
az storage file upload --account-name $storageAccountName --account-key $storageKey --share-name $fileShareName --source $cfgTmp.FullName --path "configuration/$dataset.ttl" --only-show-errors --output none
Remove-Item $cfgTmp -Force -ErrorAction SilentlyContinue

Write-Host "Restarting Fuseki to load the persistent dataset..." -ForegroundColor Green
$fusekiRev = az containerapp show -g $RESOURCE_GROUP -n $fusekiName --query properties.latestRevisionName -o tsv
az containerapp revision restart -g $RESOURCE_GROUP -n $fusekiName --revision $fusekiRev --only-show-errors --output none

# --- Wait for the MCP endpoint to be healthy, then load RDF ---
$healthUrl = $mcpEndpoint -replace '/mcp$', '/health'
Write-Host "Waiting for MCP server to become healthy..." -ForegroundColor Green
$ready = $false
for ($i = 0; $i -lt 30; $i++) {
    $code = (curl.exe -s -o $null -w "%{http_code}" $healthUrl)
    if ($code -eq '200') { $ready = $true; break }
    Start-Sleep -Seconds 5
}
if ($ready) {
    Write-Host "Loading rdf/*.ttl into dataset '$dataset' via the MCP endpoint..." -ForegroundColor Green
    & (Join-Path $PSScriptRoot 'load-rdf.ps1') -McpEndpoint $mcpEndpoint -ApiKey $env:KIT_MCP_API_KEY -Dataset $dataset
}
else {
    Write-Host "WARNING: MCP health check did not pass in time; run load-rdf.ps1 manually later." -ForegroundColor Yellow
}

# --- Configure Foundry (models, RBAC, MCP knowledge-source connection) ---
if ($foundryEnabled) {
    Write-Host "Configuring Azure AI Foundry account/project..." -ForegroundColor Green
    $modelsTmp = New-TemporaryFile
    ($cfg.foundry.models | ConvertTo-Json -Depth 6) | Set-Content -Path $modelsTmp.FullName -Encoding utf8
    & (Join-Path $PSScriptRoot 'foundry-setup.ps1') `
        -ResourceGroup $RESOURCE_GROUP `
        -AccountName $o.foundryAccountName.value `
        -ProjectName $o.foundryProjectName.value `
        -ProjectId $o.foundryProjectId.value `
        -ModelsJsonPath $modelsTmp.FullName `
        -DisableLocalAuth ([bool](-not $cfg.foundry.allowKeyAuth)) `
        -GrantDeployerRoles ([bool]$cfg.foundry.grantDeployerRoles) `
        -WireMcp ([bool]$cfg.foundry.wireMcpKnowledgeSource) `
        -McpConnectionName ([string]$cfg.foundry.mcpConnectionName) `
        -McpEndpoint $mcpEndpoint `
        -McpApiKey $env:KIT_MCP_API_KEY `
        -McpAuthHeader ([string]$cfg.mcp.authHeader)
    Remove-Item $modelsTmp -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "Deployment Complete" -ForegroundColor Green
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "MCP Knowledge Source (for a Foundry IQ MCP connection):" -ForegroundColor White
Write-Host "  URL     : $mcpEndpoint" -ForegroundColor Gray
Write-Host "  Auth    : header '$($cfg.mcp.authHeader)' (or 'Authorization: Bearer <key>')" -ForegroundColor Gray
Write-Host "  API key : $($env:KIT_MCP_API_KEY)" -ForegroundColor Gray
Write-Host "  Dataset : $dataset" -ForegroundColor Gray
if ($foundryEnabled) {
    Write-Host ""
    Write-Host "Azure AI Foundry:" -ForegroundColor White
    Write-Host "  Account  : $($o.foundryAccountName.value)" -ForegroundColor Gray
    Write-Host "  Endpoint : $($o.foundryEndpoint.value)" -ForegroundColor Gray
    Write-Host "  Project  : $($o.foundryProjectName.value)" -ForegroundColor Gray
    Write-Host "  MCP conn : $($cfg.foundry.mcpConnectionName) -> $mcpEndpoint" -ForegroundColor Gray
}
