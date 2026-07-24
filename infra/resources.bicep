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

@description('Azure Files share name mounted at /fuseki for the persistent TDB2 dataset.')
param fileShareName string = 'fuseki'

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

var nameToken = uniqueString(subscription().id, environmentName)
var resourceBase = toLower(replace(environmentName, '_', '-'))
var foundryAccount = empty(foundryAccountName) ? 'fdry${nameToken}' : foundryAccountName
var storageAccountName = 'st${nameToken}'
var envStorageName = 'fusekidata'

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
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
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

resource storageAccount 'Microsoft.Storage/storageAccounts@2023-01-01' = {
  name: storageAccountName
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

resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2023-01-01' = {
  parent: storageAccount
  name: 'default'
}

resource share 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-01-01' = {
  parent: fileService
  name: fileShareName
  properties: {
    shareQuota: 100
  }
}

// Link the Azure Files share into the ACA environment so Fuseki can mount it.
resource envStorage 'Microsoft.App/managedEnvironments/storages@2024-10-02-preview' = {
  parent: env
  name: envStorageName
  properties: {
    azureFile: {
      accountName: storageAccount.name
      accountKey: storageAccount.listKeys().keys[0].value
      shareName: fileShareName
      accessMode: 'ReadWrite'
    }
  }
  dependsOn: [
    share
  ]
}

// ------------------------------------------------------------------
// Fuseki container app (internal ingress, persistent TDB2 on Azure Files)
// ------------------------------------------------------------------
// Shared triple store: the API reads it over SPARQL and mcp-jena exposes it to
// Foundry IQ. Runs our custom Apache Jena Fuseki 6.1.0 image (built by azd) with
// FUSEKI_BASE=/fuseki mounted from Azure Files; it auto-loads
// configuration/<dataset>.ttl (a TDB2 assembler config uploaded by the
// postdeploy hook) so data survives restarts. A TDB2 dataset must be opened by
// exactly one process, so min=max=1 replica.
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
      volumes: [
        {
          name: 'fuseki-data'
          storageType: 'AzureFile'
          storageName: envStorageName
        }
      ]
      containers: [
        {
          name: 'fuseki'
          image: empty(fusekiImageName) ? 'mcr.microsoft.com/k8se/quickstart:latest' : fusekiImageName
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            { name: 'ADMIN_PASSWORD', secretRef: 'fuseki-admin-password' }
          ]
          volumeMounts: [
            {
              volumeName: 'fuseki-data'
              mountPath: '/fuseki'
            }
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
    envStorage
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
      secrets: [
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
          env: [
            { name: 'FUSEKI_URL',      value: 'http://${fusekiApp.properties.configuration.ingress.fqdn}/${datasetName}/sparql' }
            { name: 'OPA_URL',         value: 'http://localhost:8181' }
            { name: 'POLICY_PATH',     value: '/policy/rebac.rego' }
            { name: 'REFRESH_SECONDS', value: string(refreshSeconds) }
            { name: 'AUTH_MODE',       value: authMode }
            { name: 'TENANT_ID',       value: tenantId }
            { name: 'API_AUDIENCE',    value: apiAudience }
            { name: 'OID_MAP',         value: oidMap }
            { name: 'GATEWAY_SECRET',  secretRef: 'gateway-secret' }
          ]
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
output STORAGE_ACCOUNT_NAME string = storageAccount.name
output FILE_SHARE_NAME string = fileShareName

output FOUNDRY_DEPLOYED bool = deployFoundry
output FOUNDRY_ACCOUNT_NAME string = deployFoundry ? foundryAccount : ''
output FOUNDRY_PROJECT_NAME string = deployFoundry ? foundryProjectName : ''
output FOUNDRY_PROJECT_ID string = foundryProject.?id ?? ''
output FOUNDRY_ENDPOINT string = foundry.?properties.endpoint ?? ''
