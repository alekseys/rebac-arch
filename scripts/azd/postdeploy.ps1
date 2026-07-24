# azd postdeploy hook (Windows / PowerShell).
# Finishes the parts of the deployment that Bicep cannot do declaratively:
#   1. Build the mcp-jena image from its upstream git repo into this project's ACR
#      (az acr build) and point the mcp-jena Container App at it.
#   2. Load the project's RDF (data/relationships.ttl) into Fuseki through the
#      public, API-key-protected mcp-jena endpoint. (Fuseki also bakes this TTL
#      in-memory at startup; this re-load is a best-effort connectivity check.)
#   3. (optional) Configure Azure AI Foundry: model deployments, deployer RBAC,
#      and the mcp-jena knowledge-source connection.
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$kitDir = Join-Path $repoRoot 'foundry-iq-kit'

# --- Inputs from the azd environment / Bicep outputs ---
$rg = $env:AZURE_RESOURCE_GROUP
$acrName = $env:AZURE_CONTAINER_REGISTRY_NAME
$mcpAppName = $env:MCP_APP_NAME
$mcpUrl = $env:MCP_URL
$dataset = if ($env:DATASET_NAME) { $env:DATASET_NAME } else { 'ds' }
$mcpApiKey = $env:MCP_API_KEY
$mcpRepo = if ($env:MCP_JENA_REPO) { $env:MCP_JENA_REPO } else { 'https://github.com/alekseys/mcp-jena.git' }

if ([string]::IsNullOrWhiteSpace($rg) -or [string]::IsNullOrWhiteSpace($acrName)) {
    Write-Host "ERROR: expected azd provision outputs (AZURE_RESOURCE_GROUP / AZURE_CONTAINER_REGISTRY_NAME) are missing." -ForegroundColor Red
    exit 1
}

# --- 1. Build the mcp-jena image and update the Container App ---
$mcpImageExists = $false
if ([string]::IsNullOrWhiteSpace($env:MCP_FORCE_BUILD)) {
    az acr repository show --name $acrName --image mcp-jena:latest --only-show-errors --output none 2>$null
    if ($LASTEXITCODE -eq 0) { $mcpImageExists = $true }
}
if ($mcpImageExists) {
    Write-Host "mcp-jena image already present in '$acrName' - skipping build (set MCP_FORCE_BUILD=1 to rebuild)." -ForegroundColor Green
}
else {
    Write-Host "Building mcp-jena image from $mcpRepo via ACR Tasks..." -ForegroundColor Green
    az acr build --registry $acrName --image mcp-jena:latest $mcpRepo --only-show-errors
    if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: az acr build failed" -ForegroundColor Red; exit 1 }
}

$loginServer = az acr show --name $acrName --query loginServer -o tsv
$mcpImage = "$loginServer/mcp-jena:latest"
Write-Host "Pointing '$mcpAppName' at $mcpImage ..." -ForegroundColor Green
az containerapp update -g $rg -n $mcpAppName --image $mcpImage --only-show-errors --output none
if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: failed to update the mcp-jena Container App image" -ForegroundColor Red; exit 1 }
# Persist the image ref so subsequent `azd up` runs bind it during provision.
azd env set MCP_IMAGE_NAME $mcpImage | Out-Null

# --- 2. Load the project's RDF through the public mcp-jena endpoint ---
$healthUrl = $mcpUrl -replace '/mcp$', '/health'
Write-Host "Waiting for the mcp-jena endpoint to become healthy..." -ForegroundColor Green
$ready = $false
for ($i = 0; $i -lt 40; $i++) {
    $code = (curl.exe -s -o $null -w "%{http_code}" $healthUrl)
    if ($code -eq '200') { $ready = $true; break }
    Start-Sleep -Seconds 5
}
if ($ready) {
    Write-Host "Loading data/relationships.ttl into dataset '$dataset'..." -ForegroundColor Green
    & (Join-Path $kitDir 'load-rdf.ps1') -McpEndpoint $mcpUrl -ApiKey $mcpApiKey -Dataset $dataset -RdfDir (Join-Path $repoRoot 'data')
}
else {
    Write-Host "WARNING: mcp-jena health check did not pass in time. Load data later with:" -ForegroundColor Yellow
    Write-Host "  ./foundry-iq-kit/load-rdf.ps1 -McpEndpoint '$mcpUrl' -ApiKey '<MCP_API_KEY>' -Dataset '$dataset' -RdfDir ./data" -ForegroundColor Yellow
}

# --- 3. Optional Azure AI Foundry configuration ---
if ("$($env:DEPLOY_FOUNDRY)".ToLower() -eq 'true') {
    Write-Host "Configuring Azure AI Foundry account/project..." -ForegroundColor Green
    $models = @(
        [ordered]@{ name = 'gpt-4o-mini';            model = 'gpt-4o-mini';            version = ''; format = 'OpenAI'; sku = 'GlobalStandard'; capacity = 10 },
        [ordered]@{ name = 'text-embedding-3-small'; model = 'text-embedding-3-small'; version = ''; format = 'OpenAI'; sku = 'GlobalStandard'; capacity = 10 }
    )
    $modelsTmp = New-TemporaryFile
    ($models | ConvertTo-Json -Depth 6) | Set-Content -Path $modelsTmp.FullName -Encoding utf8
    & (Join-Path $kitDir 'foundry-setup.ps1') `
        -ResourceGroup $rg `
        -AccountName $env:FOUNDRY_ACCOUNT_NAME `
        -ProjectName $env:FOUNDRY_PROJECT_NAME `
        -ProjectId $env:FOUNDRY_PROJECT_ID `
        -ModelsJsonPath $modelsTmp.FullName `
        -DisableLocalAuth $true `
        -GrantDeployerRoles $true `
        -WireMcp $true `
        -McpConnectionName 'fuseki-kb' `
        -McpEndpoint $mcpUrl `
        -McpApiKey $mcpApiKey `
        -McpAuthHeader 'x-api-key'
    Remove-Item $modelsTmp -Force -ErrorAction SilentlyContinue
}

# --- 4. Optional Foundry IQ knowledge bases via Azure AI Search ---
if ("$($env:DEPLOY_KNOWLEDGE)".ToLower() -eq 'true') {
    if ("$($env:DEPLOY_FOUNDRY)".ToLower() -ne 'true') {
        Write-Host "WARNING: DEPLOY_KNOWLEDGE requires DEPLOY_FOUNDRY=true; skipping." -ForegroundColor Yellow
    }
    else {
        $chat = if ($env:KNOWLEDGE_CHAT_MODEL) { $env:KNOWLEDGE_CHAT_MODEL } else { 'gpt-4o-mini' }
        $emb = if ($env:KNOWLEDGE_EMBEDDING_MODEL) { $env:KNOWLEDGE_EMBEDDING_MODEL } else { 'text-embedding-3-small' }
        & (Join-Path $kitDir 'knowledge-setup.ps1') `
            -ResourceGroup $rg `
            -SearchName $env:SEARCH_NAME `
            -SearchEndpoint $env:SEARCH_ENDPOINT `
            -ProjectId $env:FOUNDRY_PROJECT_ID `
            -McpEndpoint $mcpUrl `
            -McpApiKey $mcpApiKey `
            -McpAuthHeader 'x-api-key' `
            -HrStorageResourceId $env:HR_STORAGE_RESOURCE_ID `
            -HrContainer $env:HR_CONTAINER `
            -AoaiResourceUri $env:AOAI_RESOURCE_URI `
            -ChatModel $chat `
            -EmbeddingModel $emb
    }
}

Write-Host ""
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "Foundry IQ knowledge source ready" -ForegroundColor Green
Write-Host "================================================" -ForegroundColor Cyan
Write-Host "  MCP URL : $mcpUrl" -ForegroundColor Gray
Write-Host "  Auth    : header 'x-api-key' (or 'Authorization: Bearer <key>')" -ForegroundColor Gray
Write-Host "  API key : (stored in azd env MCP_API_KEY; run 'azd env get-value MCP_API_KEY')" -ForegroundColor Gray
Write-Host "  Dataset : $dataset" -ForegroundColor Gray
