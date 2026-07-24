@description('Primary location for all resources.')
param location string
param tags object
param environmentName string

param apiServiceName string
param fusekiServiceName string
param apiImageName string
param fusekiImageName string

@description('Refresh interval (seconds) for OPA graph data sync from Fuseki.')
param refreshSeconds int = 30

@description('Auth mode for the PEP. Set to "entra" once Entra app regs are bootstrapped.')
@allowed([
  'dev'
  'entra'
])
param authMode string = 'dev'

@description('Entra tenant id used when authMode == "entra".')
param tenantId string = subscription().tenantId

@description('API audience (app reg App ID URI) used when authMode == "entra".')
param apiAudience string = ''

@description('OID -> TTL principal id map, e.g. "guid1=alice;guid2=bob".')
param oidMap string = ''

@description('Shared secret injected by APIM and required by the API gateway middleware. Empty disables the check (dev mode).')
@secure()
param gatewaySecret string = ''

// ------------------------------------------------------------------
// Foundry IQ knowledge-source integration (mcp-jena + shared Fuseki)
// ------------------------------------------------------------------

@description('Name of the mcp-jena Container App (external ingress, Foundry IQ knowledge source).')
param mcpServiceName string = 'mcp-jena'

@description('mcp-jena image ref. Empty => placeholder; the postdeploy hook builds it via "az acr build" and updates the app.')
param mcpImageName string = ''

@description('API key remote MCP clients (Foundry IQ) must present as a Bearer token or x-api-key header.')
@secure()
param mcpApiKey string

@description('Fuseki admin password. Guards the Fuseki admin/write endpoints (internal only); mcp-jena authenticates with it.')
@secure()
param fusekiAdminPassword string

@description('Fuseki dataset name shared by the API and mcp-jena (e.g. "ds"). Must match the API FUSEKI_URL path.')
param datasetName string = 'ds'

// --- Azure AI Foundry (AIServices) account + project (optional) ---
@description('Deploy an Azure AI Foundry (AIServices) account + project and wire mcp-jena as a knowledge source.')
param deployFoundry bool = false

@description('Name of the Foundry (AIServices) account (globally-unique subdomain when custom subdomain is empty).')
param foundryAccountName string = ''

@description('Name of the Foundry project.')
param foundryProjectName string = 'fiq-project'

@description('Custom subdomain for the Foundry account. Empty => derived from the account name.')
param foundryCustomSubDomain string = ''

@description('Disable local (key) auth on the Foundry account => Entra/RBAC only. Set false to allow account keys.')
param foundryDisableLocalAuth bool = true

// --- Foundry IQ knowledge bases via Azure AI Search (optional) ---
@description('Deploy Azure AI Search + an HR blob container and wire two Foundry IQ knowledge bases (HR blob + mcp-jena). Requires deployFoundry = true.')
param deployKnowledge bool = false

@description('Chat model deployment (on the Foundry account) the AI Search knowledge bases use for retrieval reasoning.')
param knowledgeChatModel string = 'gpt-4o-mini'

@description('Embedding model deployment used to vectorize the HR blob knowledge source.')
param knowledgeEmbeddingModel string = 'text-embedding-3-small'

@description('Skip role assignments on knowledge base resources (e.g., if you lack Microsoft.Authorization/roleAssignments/write permission). You can create them manually afterward.')
param skipRoleAssignments bool = false

var nameToken = uniqueString(subscription().id, environmentName)
var resourceBase = toLower(replace(environmentName, '_', '-'))
var foundryAccount = empty(foundryAccountName) ? 'fdry${nameToken}' : foundryAccountName

// ------------------------------------------------------------------
// Observability + registry + identity
// ------------------------------------------------------------------

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${resourceBase}-${nameToken}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource registry 'Microsoft.ContainerRegistry/registries@2024-11-01-preview' = {
  name: 'cr${toLower(replace(resourceBase, '-', ''))}${nameToken}'
  location: location
  tags: tags
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: 'Enabled'
  }
}

resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: 'id-${resourceBase}-${nameToken}'
  location: location
  tags: tags
}

// AcrPull on the registry for the user-assigned identity used by both apps.
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!skipRoleAssignments) {
  name: guid(registry.id, appIdentity.id, 'AcrPull')
  scope: registry
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ------------------------------------------------------------------
// Container Apps Environment
// ------------------------------------------------------------------

resource env 'Microsoft.App/managedEnvironments@2024-10-02-preview' = {
  name: 'cae-${resourceBase}-${nameToken}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
  }
}

// ------------------------------------------------------------------
// Persistent storage for the shared Fuseki TDB2 dataset (Azure Files)
// ------------------------------------------------------------------

// ------------------------------------------------------------------
// Fuseki container app (internal ingress)
// ------------------------------------------------------------------
// Shared triple store: the API reads it over SPARQL and mcp-jena exposes it to
// Foundry IQ. Runs our custom Apache Jena Fuseki 6.1.0 image (built by azd) in
// in-memory mode, loading data/relationships.ttl (baked into the image at
// /staging) into the "/${datasetName}" dataset at startup. This subscription's
// policy blocks Azure Files (shared-key + public network access disabled), so a
// persistent TDB2 volume cannot be mounted; the dataset is rebuilt from the
// baked TTL on every start. Single replica keeps the dataset consistent.
resource fusekiApp 'Microsoft.App/containerApps@2024-10-02-preview' = {
  name: 'ca-${fusekiServiceName}-${nameToken}'
  location: location
  tags: union(tags, { 'azd-service-name': fusekiServiceName })
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${appIdentity.id}': {} }
  }
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: false
        targetPort: 3030
        transport: 'http'
        allowInsecure: false
      }
      secrets: [
        {
          name: 'fuseki-admin-password'
          value: fusekiAdminPassword
        }
      ]
      registries: [
        {
          server: registry.properties.loginServer
          identity: appIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'fuseki'
          image: empty(fusekiImageName) ? 'mcr.microsoft.com/k8se/quickstart:latest' : fusekiImageName
          command: [ '/opt/fuseki/fuseki-server' ]
          args: [
            '--file=/staging/graph.ttl'
            '--update'
            '/${datasetName}'
          ]
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            { name: 'ADMIN_PASSWORD', secretRef: 'fuseki-admin-password' }
          ]
          probes: [
            {
              type: 'Readiness'
              httpGet: { path: '/$/ping', port: 3030 }
              initialDelaySeconds: 15
              periodSeconds: 10
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
  dependsOn: [
    acrPull
  ]
}

// ------------------------------------------------------------------
// API container app + OPA sidecar (external ingress)
// ------------------------------------------------------------------

resource apiApp 'Microsoft.App/containerApps@2024-10-02-preview' = {
  name: 'ca-${apiServiceName}-${nameToken}'
  location: location
  tags: union(tags, { 'azd-service-name': apiServiceName })
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${appIdentity.id}': {} }
  }
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8000
        transport: 'http'
        allowInsecure: false
      }
      // ACA rejects a secret with an empty value, so only declare the gateway
      // secret when one is actually configured (i.e. an APIM/gateway fronts the
      // API and injects X-Gateway-Secret). Empty => the guard is disabled.
      secrets: empty(gatewaySecret) ? [] : [
        {
          name: 'gateway-secret'
          value: gatewaySecret
        }
      ]
      registries: [
        {
          server: registry.properties.loginServer
          identity: appIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'api'
          image: empty(apiImageName) ? 'mcr.microsoft.com/k8se/quickstart:latest' : apiImageName
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: concat([
            { name: 'FUSEKI_URL',      value: 'http://${fusekiApp.properties.configuration.ingress.fqdn}/${datasetName}/sparql' }
            { name: 'OPA_URL',         value: 'http://localhost:8181' }
            { name: 'POLICY_PATH',     value: '/policy/rebac.rego' }
            { name: 'REFRESH_SECONDS', value: string(refreshSeconds) }
            { name: 'AUTH_MODE',       value: authMode }
            { name: 'TENANT_ID',       value: tenantId }
            { name: 'API_AUDIENCE',    value: apiAudience }
            { name: 'OID_MAP',         value: oidMap }
          ], empty(gatewaySecret) ? [] : [
            { name: 'GATEWAY_SECRET', secretRef: 'gateway-secret' }
          ])
          probes: [
            {
              type: 'Readiness'
              httpGet: { path: '/healthz', port: 8000 }
              initialDelaySeconds: 10
              periodSeconds: 10
            }
          ]
        }
        {
          name: 'opa'
          image: 'openpolicyagent/opa:1.18.2'
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          command: ['/opa']
          args: [
            'run'
            '--server'
            '--addr=127.0.0.1:8181'
            '--log-level=info'
          ]
        }
      ]
      scale: {
        minReplicas: 0
        maxReplicas: 2
      }
    }
  }
  dependsOn: [
    acrPull
  ]
}

// ------------------------------------------------------------------
// mcp-jena container app (external ingress, API-key protected)
// ------------------------------------------------------------------
// Exposes the shared Fuseki over Streamable HTTP so Foundry IQ can consume it as
// an MCP knowledge source. Reaches Fuseki over the ACA-internal FQDN (never public).
// The image is built by the postdeploy hook (`az acr build`) into this project's ACR.
resource mcpApp 'Microsoft.App/containerApps@2024-10-02-preview' = {
  name: 'ca-${mcpServiceName}-${nameToken}'
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${appIdentity.id}': {} }
  }
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'http'
        allowInsecure: false
      }
      secrets: [
        {
          name: 'mcp-api-key'
          value: mcpApiKey
        }
        {
          name: 'fuseki-admin-password'
          value: fusekiAdminPassword
        }
      ]
      registries: [
        {
          server: registry.properties.loginServer
          identity: appIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'mcp-jena'
          image: empty(mcpImageName) ? 'mcr.microsoft.com/k8se/quickstart:latest' : mcpImageName
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            { name: 'MCP_TRANSPORT',   value: 'http' }
            { name: 'PORT',            value: '8080' }
            { name: 'API_KEY',         secretRef: 'mcp-api-key' }
            { name: 'JENA_FUSEKI_URL', value: 'http://${fusekiApp.properties.configuration.ingress.fqdn}' }
            { name: 'DEFAULT_DATASET', value: datasetName }
            { name: 'JENA_USERNAME',   value: 'admin' }
            { name: 'JENA_PASSWORD',   secretRef: 'fuseki-admin-password' }
          ]
          probes: [
            {
              type: 'Liveness'
              httpGet: { path: '/health', port: 8080 }
              initialDelaySeconds: 20
              periodSeconds: 120
              failureThreshold: 5
              timeoutSeconds: 10
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
  dependsOn: [
    acrPull
  ]
}

// ------------------------------------------------------------------
// Azure AI Foundry (AIServices) account + project (optional)
// ------------------------------------------------------------------
// Model deployments and the mcp-jena knowledge-source connection are created by
// the postdeploy hook (foundry-setup.*) so per-model quota errors are tolerated
// and the connection secret stays out of the ARM deployment history.
resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' = if (deployFoundry) {
  name: foundryAccount
  location: location
  tags: tags
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    customSubDomainName: empty(foundryCustomSubDomain) ? toLower(foundryAccount) : foundryCustomSubDomain
    disableLocalAuth: foundryDisableLocalAuth
    publicNetworkAccess: 'Enabled'
    allowProjectManagement: true
  }
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2025-06-01' = if (deployFoundry) {
  parent: foundry
  name: foundryProjectName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {}
}

// ------------------------------------------------------------------
// Foundry IQ knowledge bases via Azure AI Search (optional)
// ------------------------------------------------------------------
// Mirrors the reference `alesai` project: an AI Search service hosts the
// "knowledge bases" (agentic retrieval), each exposed as an MCP endpoint and
// wired into the Foundry project as a RemoteTool connection by the postdeploy
// hook (foundry-iq-kit/knowledge-setup.ps1). Two knowledge sources:
//   * ks-hr   (azureBlob)   -> the hrdocs container (HR policies; empty for now)
//   * ks-jena (mcpServer)   -> the deployed mcp-jena endpoint
var knowledgeStorageName = 'stkb${nameToken}'
var searchName = 'srch${nameToken}'
var hrContainerName = 'hrdocs'

resource knowledgeStorage 'Microsoft.Storage/storageAccounts@2023-05-01' = if (deployKnowledge) {
  name: knowledgeStorageName
  location: location
  tags: tags
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

resource hrBlobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = if (deployKnowledge) {
  parent: knowledgeStorage
  name: 'default'
}

resource hrContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = if (deployKnowledge) {
  parent: hrBlobService
  name: hrContainerName
  properties: {
    publicAccess: 'None'
  }
}

resource search 'Microsoft.Search/searchServices@2024-06-01-preview' = if (deployKnowledge) {
  name: searchName
  location: location
  tags: tags
  sku: { name: 'basic' }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    replicaCount: 1
    partitionCount: 1
    hostingMode: 'default'
    semanticSearch: 'standard'
    publicNetworkAccess: 'enabled'
  }
}

// AI Search reads the HR blob container via its managed identity (no shared key).
resource searchStorageReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployKnowledge && !skipRoleAssignments) {
  name: guid(knowledgeStorage.id, searchName, 'StorageBlobDataReader')
  scope: knowledgeStorage
  properties: {
    // Storage Blob Data Reader
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1')
    principalId: search!.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// AI Search calls the Foundry account for embeddings + retrieval-reasoning models.
resource searchOpenAiUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployKnowledge && deployFoundry && !skipRoleAssignments) {
  name: guid(foundry.id, searchName, 'CognitiveServicesOpenAIUser')
  scope: foundry
  properties: {
    // Cognitive Services OpenAI User
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd')
    principalId: search!.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// ------------------------------------------------------------------
// Outputs
// ------------------------------------------------------------------

output AZURE_CONTAINER_REGISTRY_ENDPOINT string = registry.properties.loginServer
output AZURE_CONTAINER_REGISTRY_NAME string = registry.name
output API_URL string = 'https://${apiApp.properties.configuration.ingress.fqdn}'
output FUSEKI_INTERNAL_URL string = 'http://${fusekiApp.properties.configuration.ingress.fqdn}/${datasetName}/sparql'

output MCP_APP_NAME string = mcpApp.name
output MCP_URL string = 'https://${mcpApp.properties.configuration.ingress.fqdn}/mcp'
output FUSEKI_APP_NAME string = fusekiApp.name
output DATASET_NAME string = datasetName

output FOUNDRY_DEPLOYED bool = deployFoundry
output FOUNDRY_ACCOUNT_NAME string = deployFoundry ? foundryAccount : ''
output FOUNDRY_PROJECT_NAME string = deployFoundry ? foundryProjectName : ''
output FOUNDRY_PROJECT_ID string = foundryProject.?id ?? ''
output FOUNDRY_ENDPOINT string = foundry.?properties.endpoint ?? ''

output KNOWLEDGE_DEPLOYED bool = deployKnowledge
output SEARCH_NAME string = deployKnowledge ? searchName : ''
output SEARCH_ENDPOINT string = deployKnowledge ? 'https://${searchName}.search.windows.net' : ''
output HR_STORAGE_ACCOUNT string = deployKnowledge ? knowledgeStorageName : ''
output HR_STORAGE_RESOURCE_ID string = deployKnowledge ? knowledgeStorage.id : ''
output HR_CONTAINER string = deployKnowledge ? hrContainerName : ''
output AOAI_RESOURCE_URI string = deployKnowledge && deployFoundry ? 'https://${toLower(foundryAccount)}.openai.azure.com' : ''
output KNOWLEDGE_CHAT_MODEL string = knowledgeChatModel
output KNOWLEDGE_EMBEDDING_MODEL string = knowledgeEmbeddingModel
