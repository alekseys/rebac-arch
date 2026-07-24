<#
.SYNOPSIS
Create role assignments for container apps and Foundry IQ knowledge base resources after deployment.

.DESCRIPTION
If you deployed with SKIP_ROLE_ASSIGNMENTS=true due to lacking Microsoft.Authorization/roleAssignments/write permission,
run this script afterward (when you have elevated permissions) to create ALL the role assignments needed for:
1. Container apps to pull images from the ACR registry (AcrPull)
2. AI Search to read the HR blob container (Storage Blob Data Reader)
3. AI Search to call the Foundry account's OpenAI models (Cognitive Services OpenAI User)

.PARAMETER ResourceGroup
The Azure resource group containing the resources.

.PARAMETER SubscriptionId
The Azure subscription ID.

.EXAMPLE
./scripts/setup-knowledge-roles.ps1 -ResourceGroup "rg-ekg3" -SubscriptionId "b9c57f9a-d9b6-4fa9-8180-ab85d7f2b672"
#>

param(
    [Parameter(Mandatory = $true)]
    [string] $ResourceGroup,

    [Parameter(Mandatory = $true)]
    [string] $SubscriptionId
)

$ErrorActionPreference = "Stop"

Write-Host "Setting up all role assignments..."
Write-Host "Resource Group: $ResourceGroup"
Write-Host "Subscription: $SubscriptionId"

# Set active subscription
az account set --subscription $SubscriptionId
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to set subscription"
}

# Get the container apps user-assigned identity principal ID
Write-Host ""
Write-Host "Looking up container apps identity..."
$appIdentity = az identity list --resource-group $ResourceGroup --query "[0]" -o json | ConvertFrom-Json
if (-not $appIdentity) {
    Write-Error "No user-assigned identity found in $ResourceGroup"
}
$appIdentityPrincipalId = $appIdentity.principalId
Write-Host "Container apps identity principal ID: $appIdentityPrincipalId"

# Find the ACR registry
Write-Host ""
Write-Host "Looking up ACR registry..."
$registryName = az acr list --resource-group $ResourceGroup --query "[0].name" -o tsv
if ([string]::IsNullOrEmpty($registryName)) {
    Write-Error "No container registry found in $ResourceGroup"
}
Write-Host "Found registry: $registryName"

$registryResourceId = az acr show `
    --name $registryName `
    --resource-group $ResourceGroup `
    --query "id" -o tsv

# Create role assignment 1: AcrPull on the registry for container apps
Write-Host ""
Write-Host "Creating 'AcrPull' role assignment on registry for container apps..."
$acrPullRoleId = "7f951dda-4ed3-4680-a7ca-43fe172d538d"

az role assignment create `
    --assignee-object-id $appIdentityPrincipalId `
    --assignee-principal-type ServicePrincipal `
    --role-definition-id $acrPullRoleId `
    --scope $registryResourceId

if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to create AcrPull role assignment"
}
Write-Host "✓ AcrPull role assignment created"

# Check if knowledge bases were deployed
$search = az search list --resource-group $ResourceGroup --query "[0]" -o json 2>/dev/null | ConvertFrom-Json 2>/dev/null
if ($search) {
    # Find the AI Search service
    $searchName = $search.name
    Write-Host ""
    Write-Host "Found AI Search service: $searchName"

    # Get the Search service principal ID
    $searchPrincipalId = $search.identity.principalId

    if ([string]::IsNullOrEmpty($searchPrincipalId)) {
        Write-Error "Failed to get Search service principal ID"
    }
    Write-Host "Search service principal ID: $searchPrincipalId"

    # Find the storage account
    Write-Host ""
    Write-Host "Looking up storage account..."
    $storageAccount = az storage account list --resource-group $ResourceGroup --query "[0].name" -o tsv
    if ([string]::IsNullOrEmpty($storageAccount)) {
        Write-Error "No storage account found in $ResourceGroup"
    }
    Write-Host "Found storage account: $storageAccount"

    $storageResourceId = az storage account show `
        --name $storageAccount `
        --resource-group $ResourceGroup `
        --query "id" -o tsv

    # Find the Foundry account
    Write-Host ""
    Write-Host "Looking up Foundry account..."
    $foundryName = az cognitiveservices account list --resource-group $ResourceGroup --query "[?kind=='AIServices'].name" -o tsv
    if ([string]::IsNullOrEmpty($foundryName)) {
        Write-Host "(No Foundry account found — skipping knowledge base role assignments)"
    } else {
        Write-Host "Found Foundry account: $foundryName"

        $foundryResourceId = az cognitiveservices account show `
            --name $foundryName `
            --resource-group $ResourceGroup `
            --query "id" -o tsv

        # Create role assignment 2: Storage Blob Data Reader on storage account
        Write-Host ""
        Write-Host "Creating 'Storage Blob Data Reader' role assignment on storage account..."
        $storageReaderRoleId = "2a2b9908-6ea1-4ae2-8e65-a410df84e7d1"

        az role assignment create `
            --assignee-object-id $searchPrincipalId `
            --assignee-principal-type ServicePrincipal `
            --role-definition-id $storageReaderRoleId `
            --scope $storageResourceId

        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to create Storage Blob Data Reader role assignment"
        }
        Write-Host "✓ Storage Blob Data Reader role assignment created"

        # Create role assignment 3: Cognitive Services OpenAI User on Foundry account
        Write-Host ""
        Write-Host "Creating 'Cognitive Services OpenAI User' role assignment on Foundry account..."
        $openAiUserRoleId = "5e0bd9bd-7b93-4f28-af87-19fc36ad61bd"

        az role assignment create `
            --assignee-object-id $searchPrincipalId `
            --assignee-principal-type ServicePrincipal `
            --role-definition-id $openAiUserRoleId `
            --scope $foundryResourceId

        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to create Cognitive Services OpenAI User role assignment"
        }
        Write-Host "✓ Cognitive Services OpenAI User role assignment created"
    }
} else {
    Write-Host ""
    Write-Host "(No AI Search found — skipping knowledge base role assignments)"
}

Write-Host ""
Write-Host "✓ All role assignments created successfully!"

