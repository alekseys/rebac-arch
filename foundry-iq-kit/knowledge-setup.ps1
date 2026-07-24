<#
.SYNOPSIS
  Configure Foundry IQ knowledge bases backed by Azure AI Search, mirroring the
  reference `alesai` project.

  Creates, on the AI Search service:
    * knowledge source  ks-hr    (kind: azureBlob)   -> the HR blob container
    * knowledge source  ks-jena  (kind: mcpServer)    -> the mcp-jena endpoint
    * knowledge base     kb-hr    -> [ks-hr]
    * knowledge base     kb-jena  -> [ks-jena]

  Then wires each knowledge base into the Foundry project as connections:
    * one CognitiveSearch connection to the search service
    * one RemoteTool connection per knowledge base (type knowledgeBase_MCP),
      target https://<search>.search.windows.net/knowledgebases/<kb>/mcp

  AI Search reads the HR blob container via its managed identity (ResourceId
  connection string), so no storage account key is needed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ResourceGroup,
    [Parameter(Mandatory = $true)][string]$SearchName,
    [Parameter(Mandatory = $true)][string]$SearchEndpoint,      # https://<name>.search.windows.net
    [Parameter(Mandatory = $true)][string]$ProjectId,           # ARM id of the Foundry project
    [Parameter(Mandatory = $true)][string]$McpEndpoint,         # https://<fqdn>/mcp
    [Parameter(Mandatory = $true)][string]$McpApiKey,
    [string]$McpAuthHeader = 'x-api-key',
    [Parameter(Mandatory = $true)][string]$HrStorageResourceId, # /subscriptions/.../storageAccounts/<name>
    [string]$HrContainer = 'hrdocs',
    [Parameter(Mandatory = $true)][string]$AoaiResourceUri,     # https://<account>.openai.azure.com
    [string]$ChatModel = 'gpt-4o-mini',
    [string]$EmbeddingModel = 'text-embedding-3-small'
)
$ErrorActionPreference = 'Stop'

# Data-plane API versions.
$searchApi = '2026-05-01-preview'   # knowledge sources / knowledge bases (agentic retrieval)
$connApi = '2025-06-01'             # Foundry project connections (management plane)

# services.ai.azure.com endpoint used by AI Search ingestion.
$aiServicesUri = $AoaiResourceUri -replace '\.openai\.azure\.com', '.services.ai.azure.com'

Write-Host "Configuring Foundry IQ knowledge bases on '$SearchName'..." -ForegroundColor Green
$searchKey = az search admin-key show --service-name $SearchName -g $ResourceGroup --query primaryKey -o tsv
$queryKey = az search query-key list --service-name $SearchName -g $ResourceGroup --query "[0].key" -o tsv
if ([string]::IsNullOrWhiteSpace($searchKey)) { Write-Host "ERROR: could not read the AI Search admin key" -ForegroundColor Red; exit 1 }
$searchHeaders = @{ 'api-key' = $searchKey; 'Content-Type' = 'application/json' }

function Put-Search([string]$path, [hashtable]$body) {
    $uri = "$SearchEndpoint/$path`?api-version=$searchApi"
    $json = $body | ConvertTo-Json -Depth 20
    try {
        Invoke-RestMethod -Uri $uri -Method Put -Headers $searchHeaders -Body $json | Out-Null
        Write-Host "  [ok] $path" -ForegroundColor Green
    }
    catch {
        Write-Host "  [!] $path failed: $($_.Exception.Message)" -ForegroundColor Yellow
        if ($_.ErrorDetails.Message) { Write-Host "      $($_.ErrorDetails.Message)" -ForegroundColor DarkYellow }
    }
}

# --- 1. Knowledge sources -------------------------------------------------
Put-Search "knowledgeSources/ks-hr" @{
    name        = 'ks-hr'
    kind        = 'azureBlob'
    description = 'HR policies'
    azureBlobParameters = @{
        # Managed-identity connection string (no account key).
        connectionString = "ResourceId=$HrStorageResourceId;"
        containerName    = $HrContainer
        folderPath       = ''
        ingestionParameters = @{
            embeddingModel = @{
                kind = 'azureOpenAI'
                azureOpenAIParameters = @{
                    resourceUri  = $AoaiResourceUri
                    deploymentId = $EmbeddingModel
                    modelName    = $EmbeddingModel
                }
            }
            aiServices = @{ uri = $aiServicesUri }
        }
    }
}

Put-Search "knowledgeSources/ks-jena" @{
    name        = 'ks-jena'
    kind        = 'mcpServer'
    description = 'ReBAC / Itron EKG graph exposed by mcp-jena'
    mcpServerParameters = @{
        serverURL = $McpEndpoint
        authentication = @{
            kind = 'storedHeaders'
            storedHeadersParameters = @{ headers = @{ "$McpAuthHeader" = $McpApiKey } }
        }
        tools = @(
            @{ name = 'execute_sparql_query';   inclusionMode = 'reranked'; outputParsing = @{ kind = 'auto' } }
            @{ name = 'execute_sparql_update';  inclusionMode = 'reranked'; outputParsing = @{ kind = 'auto' } }
            @{ name = 'list_graphs';            inclusionMode = 'reranked'; outputParsing = @{ kind = 'auto' } }
            @{ name = 'sparql_query_templates'; inclusionMode = 'reranked'; outputParsing = @{ kind = 'auto' } }
        )
    }
}

# --- 2. Knowledge bases ---------------------------------------------------
$chatModel = @{
    kind = 'azureOpenAI'
    azureOpenAIParameters = @{
        resourceUri  = $AoaiResourceUri
        deploymentId = $ChatModel
        modelName    = $ChatModel
    }
}

Put-Search "knowledgeBases/kb-hr" @{
    name                  = 'kb-hr'
    description           = 'HR policies knowledge base'
    retrievalInstructions = 'Prioritize kb-hr for HR-related questions unless another source is specified.'
    outputMode            = 'extractiveData'
    knowledgeSources      = @(@{ name = 'ks-hr' })
    models                = @($chatModel)
    retrievalReasoningEffort = @{ kind = 'medium' }
}

Put-Search "knowledgeBases/kb-jena" @{
    name                  = 'kb-jena'
    description           = 'ReBAC / Itron EKG graph (SPARQL over mcp-jena)'
    retrievalInstructions = 'Use SPARQL 1.1 queries (Apache Jena Fuseki) to answer graph questions.'
    outputMode            = 'extractiveData'
    knowledgeSources      = @(@{ name = 'ks-jena' })
    models                = @($chatModel)
    retrievalReasoningEffort = @{ kind = 'medium' }
}

# --- 3. Foundry project connections --------------------------------------
function Put-Connection([string]$name, [hashtable]$properties) {
    $body = @{ properties = $properties } | ConvertTo-Json -Depth 12
    $tmp = New-TemporaryFile
    [System.IO.File]::WriteAllText($tmp.FullName, $body)
    $url = "https://management.azure.com$ProjectId/connections/$name`?api-version=$connApi"
    az rest --method put --url $url --body "@$($tmp.FullName)" --headers "Content-Type=application/json" --only-show-errors --output none
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    if ($LASTEXITCODE -eq 0) { Write-Host "  [ok] connection $name" -ForegroundColor Green }
    else { Write-Host "  [!] connection $name failed (add it in the Foundry portal)" -ForegroundColor Yellow }
}

# CognitiveSearch connection to the search service.
Put-Connection 'kb-search' @{
    category      = 'CognitiveSearch'
    authType      = 'ApiKey'
    target        = "$SearchEndpoint/"
    isSharedToAll = $false
    credentials   = @{ key = $searchKey }
    metadata      = @{ type = 'azure_ai_search'; ApiType = 'Azure' }
}

# One RemoteTool (knowledgeBase_MCP) connection per knowledge base.
foreach ($kb in @('kb-hr', 'kb-jena')) {
    Put-Connection "kb-$kb" @{
        category      = 'RemoteTool'
        authType      = 'CustomKeys'
        group         = 'GenericProtocol'
        target        = "$SearchEndpoint/knowledgebases/$kb/mcp?api-version=$searchApi"
        isSharedToAll = $false
        metadata      = @{ knowledgeBaseName = $kb; type = 'knowledgeBase_MCP' }
        credentials   = @{ keys = @{ 'api-key' = $queryKey } }
    }
}

Write-Host ""
Write-Host "Knowledge bases configured:" -ForegroundColor Cyan
Write-Host "  kb-hr   -> ks-hr   (Azure Blob: $HrContainer, empty until you upload HR docs)" -ForegroundColor Gray
Write-Host "  kb-jena -> ks-jena (mcp-jena: $McpEndpoint)" -ForegroundColor Gray
Write-Host "Upload HR policies later with:" -ForegroundColor Gray
Write-Host "  az storage blob upload-batch --account-name <acct> --auth-mode login -d $HrContainer -s <folder>" -ForegroundColor DarkGray
