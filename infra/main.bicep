targetScope = 'subscription'

@minLength(1)
@maxLength(64)
@description('Name of the azd environment. Used to derive resource names.')
param environmentName string

@description('Primary location for all resources.')
param location string

@description('Tag value used by azd to map services to container apps.')
param apiServiceName string = 'api'
param fusekiServiceName string = 'fuseki'

@description('Image refs are injected by azd after the build step.')
param apiImageName string = ''
param fusekiImageName string = ''

@description('Shared secret injected by APIM and required by the API gateway middleware. Empty disables the check.')
@secure()
param gatewaySecret string = ''

@description('mcp-jena image ref. Empty on first deploy; the postdeploy hook builds it and updates the app.')
param mcpImageName string = ''

@description('API key remote MCP clients (Foundry IQ) must present. Supplied by the preprovision hook.')
@secure()
param mcpApiKey string = ''

@description('Fuseki admin password (internal only). Supplied by the preprovision hook.')
@secure()
param fusekiAdminPassword string = ''

@description('Fuseki dataset name shared by the API and mcp-jena.')
param datasetName string = 'ds'

@description('Deploy Azure AI Foundry (AIServices) account + project. "true"/"false".')
param deployFoundry string = 'false'

@description('Deploy Azure AI Search + HR blob container and wire two Foundry IQ knowledge bases. "true"/"false". Requires deployFoundry=true.')
param deployKnowledge string = 'false'

@description('Chat model deployment used by the AI Search knowledge bases for retrieval reasoning.')
param knowledgeChatModel string = 'gpt-4o-mini'

@description('Embedding model deployment used to vectorize the HR blob knowledge source.')
param knowledgeEmbeddingModel string = 'text-embedding-3-small'

@description('Skip role assignments on knowledge base resources (e.g., if you lack Microsoft.Authorization/roleAssignments/write permission). You can create them manually afterward.')
param skipRoleAssignments string = 'false'

@description('Foundry (AIServices) account name. Empty => derived from a unique token.')
param foundryAccountName string = ''

@description('Foundry project name.')
param foundryProjectName string = 'fiq-project'

var tags = {
  'azd-env-name': environmentName
}

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-${environmentName}'
  location: location
  tags: tags
}

module resources './resources.bicep' = {
  name: 'resources'
  scope: rg
  params: {
    location: location
    tags: tags
    environmentName: environmentName
    apiServiceName: apiServiceName
    fusekiServiceName: fusekiServiceName
    apiImageName: apiImageName
    fusekiImageName: fusekiImageName
    gatewaySecret: gatewaySecret
    mcpImageName: mcpImageName
    mcpApiKey: mcpApiKey
    fusekiAdminPassword: fusekiAdminPassword
    datasetName: datasetName
    deployFoundry: toLower(deployFoundry) == 'true'
    foundryAccountName: foundryAccountName
    foundryProjectName: foundryProjectName
    deployKnowledge: toLower(deployKnowledge) == 'true'
    knowledgeChatModel: knowledgeChatModel
    knowledgeEmbeddingModel: knowledgeEmbeddingModel
    skipRoleAssignments: toLower(skipRoleAssignments) == 'true'
  }
}

output AZURE_LOCATION string = location
output AZURE_TENANT_ID string = tenant().tenantId
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = resources.outputs.AZURE_CONTAINER_REGISTRY_ENDPOINT
output AZURE_CONTAINER_REGISTRY_NAME string = resources.outputs.AZURE_CONTAINER_REGISTRY_NAME
output AZURE_RESOURCE_GROUP string = rg.name
output API_URL string = resources.outputs.API_URL
output FUSEKI_INTERNAL_URL string = resources.outputs.FUSEKI_INTERNAL_URL

output MCP_APP_NAME string = resources.outputs.MCP_APP_NAME
output MCP_URL string = resources.outputs.MCP_URL
output FUSEKI_APP_NAME string = resources.outputs.FUSEKI_APP_NAME
output DATASET_NAME string = resources.outputs.DATASET_NAME

output FOUNDRY_DEPLOYED bool = resources.outputs.FOUNDRY_DEPLOYED
output FOUNDRY_ACCOUNT_NAME string = resources.outputs.FOUNDRY_ACCOUNT_NAME
output FOUNDRY_PROJECT_NAME string = resources.outputs.FOUNDRY_PROJECT_NAME
output FOUNDRY_PROJECT_ID string = resources.outputs.FOUNDRY_PROJECT_ID
output FOUNDRY_ENDPOINT string = resources.outputs.FOUNDRY_ENDPOINT

output KNOWLEDGE_DEPLOYED bool = resources.outputs.KNOWLEDGE_DEPLOYED
output SEARCH_NAME string = resources.outputs.SEARCH_NAME
output SEARCH_ENDPOINT string = resources.outputs.SEARCH_ENDPOINT
output HR_STORAGE_ACCOUNT string = resources.outputs.HR_STORAGE_ACCOUNT
output HR_STORAGE_RESOURCE_ID string = resources.outputs.HR_STORAGE_RESOURCE_ID
output HR_CONTAINER string = resources.outputs.HR_CONTAINER
output AOAI_RESOURCE_URI string = resources.outputs.AOAI_RESOURCE_URI
output KNOWLEDGE_CHAT_MODEL string = resources.outputs.KNOWLEDGE_CHAT_MODEL
output KNOWLEDGE_EMBEDDING_MODEL string = resources.outputs.KNOWLEDGE_EMBEDDING_MODEL
