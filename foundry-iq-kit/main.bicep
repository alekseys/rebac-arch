// =====================================================================================
// Foundry IQ Knowledge Kit - Azure Container Apps deployment
// -------------------------------------------------------------------------------------
// Deploys a self-contained "RDF knowledge source" for Microsoft Foundry IQ:
//
//   * Apache Jena Fuseki    - triple store (INTERNAL ingress only; never public)
//   * mcp-jena MCP server   - exposes Fuseki over Streamable HTTP so Foundry IQ can
//                             consume it as a Knowledge Source (EXTERNAL ingress,
//                             protected by an API key)
//   * Azure Files share     - persists the Fuseki TDB2 dataset across restarts
//   * Log Analytics + ACA env
//
// The MCP image is built from the mcp-jena repo by the deploy script (`az acr build`)
// and passed in via mcpServerImage / acr* parameters. Nothing else from the parent
// project is required.
// =====================================================================================

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Name of the Azure Container Apps managed environment to create.')
param acaEnvironmentName string = 'fiq-kit-env'

@description('Name of the Log Analytics workspace to create.')
param laWorkspaceName string = 'fiq-kit-law'

@description('Name of the Fuseki Container App (internal ingress only).')
param fusekiServiceName string = 'fuseki'

@description('Name of the MCP server Container App (external ingress).')
param mcpServerName string = 'mcp-jena'

@description('Fuseki dataset name exposed to Foundry IQ (e.g. "ds").')
param datasetName string = 'ds'

@description('Storage account for the persistent Fuseki data share.')
param storageAccountName string = 'fiqkit${uniqueString(resourceGroup().id)}'

@description('Azure Files share name mounted at /fuseki inside the Fuseki container.')
param fileShareName string = 'fuseki'

@description('Admin password for Fuseki (guards its admin UI / write endpoints). The MCP server authenticates to Fuseki with it.')
@secure()
param fusekiAdminPassword string

@description('Container image for the MCP server, built by the deploy script (e.g. <acr>.azurecr.io/mcp-jena:latest).')
param mcpServerImage string

@description('API key that remote MCP clients (Foundry IQ) must present as a Bearer token or x-api-key header.')
@secure()
param mcpApiKey string

@description('ACR login server hosting the MCP image (empty => pull from a public registry, no creds).')
param acrLoginServer string = ''
param acrUsername string = ''
@secure()
param acrPassword string = ''

// --- Foundry IQ (Azure AI Foundry / AIServices) account + project (optional) ---
@description('Deploy an Azure AI Foundry (AIServices) account + project.')
param deployFoundry bool = false
@description('Name of the Foundry (AIServices) account.')
param foundryAccountName string = 'fiq-foundry'
@description('Name of the Foundry project.')
param foundryProjectName string = 'fiq-project'
@description('Custom subdomain for the Foundry account (must be globally unique). Empty => derived from the account name.')
param foundryCustomSubDomain string = ''
@description('Disable local (key) auth on the Foundry account => Entra/RBAC only. Set false to allow account keys as a fallback.')
param foundryDisableLocalAuth bool = true

// --- Private-registry (ACR) pull configuration for the MCP image. Empty when no ACR. ---
var acrRegistries = empty(acrLoginServer) ? [] : [
  {
    server: acrLoginServer
    username: acrUsername
    passwordSecretRef: 'acr-password'
  }
]
var acrSecrets = empty(acrPassword) ? [] : [
  {
    name: 'acr-password'
    value: acrPassword
  }
]

// ACA managed-environment storage name referenced by the Fuseki volume.
var envStorageName = 'fusekidata'

resource law 'Microsoft.OperationalInsights/workspaces@2020-03-01-preview' = {
  name: laWorkspaceName
  location: location
  properties: any({
    retentionInDays: 30
  })
}

resource acaEnvironment 'Microsoft.App/managedEnvironments@2023-05-01' = {
  name: acaEnvironmentName
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: law.properties.customerId
        sharedKey: law.listKeys().primarySharedKey
      }
    }
  }
}

// --- Storage account + file share for persistent Fuseki data (TDB2 lives here) ---
resource storageAccount 'Microsoft.Storage/storageAccounts@2023-01-01' = {
  name: storageAccountName
  location: location
  sku: {
    name: 'Standard_LRS'
  }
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

// Link the Azure Files share into the ACA environment so container apps can mount it.
resource envStorage 'Microsoft.App/managedEnvironments/storages@2023-05-01' = {
  parent: acaEnvironment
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

// --- Apache Jena Fuseki (INTERNAL ingress only) ---
// Single replica: the TDB2 dataset on the mounted share must be opened by exactly one
// Fuseki process (TDB lock). The dataset is defined by a TDB2 assembler config that the
// deploy script uploads to <share>/configuration/<datasetName>.ttl, so data persists.
resource fuseki 'Microsoft.App/containerApps@2023-05-01' = {
  name: fusekiServiceName
  location: location
  properties: {
    environmentId: acaEnvironment.id
    configuration: {
      ingress: {
        allowInsecure: true
        clientCertificateMode: 'ignore'
        targetPort: 3030
        external: false
        stickySessions: {
          affinity: 'none'
        }
        transport: 'http'
      }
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
          image: 'stain/jena-fuseki:latest'
          name: fusekiServiceName
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            {
              name: 'ADMIN_PASSWORD'
              value: fusekiAdminPassword
            }
          ]
          volumeMounts: [
            {
              volumeName: 'fuseki-data'
              mountPath: '/fuseki'
            }
          ]
        }
      ]
      scale: {
        maxReplicas: 1
        minReplicas: 1
      }
      terminationGracePeriodSeconds: 30
    }
  }
  dependsOn: [
    envStorage
  ]
}

// --- mcp-jena MCP server (EXTERNAL ingress, API-key protected) ---
// Reaches Fuseki over the ACA environment-internal FQDN, never the public internet.
resource mcp 'Microsoft.App/containerApps@2023-05-01' = {
  name: mcpServerName
  location: location
  properties: {
    environmentId: acaEnvironment.id
    configuration: {
      registries: acrRegistries
      secrets: acrSecrets
      ingress: {
        allowInsecure: false
        clientCertificateMode: 'ignore'
        targetPort: 8080
        external: true
        stickySessions: {
          affinity: 'none'
        }
        transport: 'http'
      }
    }
    template: {
      containers: [
        {
          image: mcpServerImage
          name: mcpServerName
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            {
              name: 'MCP_TRANSPORT'
              value: 'http'
            }
            {
              name: 'PORT'
              value: '8080'
            }
            {
              name: 'API_KEY'
              // This app is on PUBLIC ingress, so it MUST have an API key. Referencing a
              // non-existent property when empty fails the deployment instead of exposing
              // an unauthenticated public endpoint.
              value: empty(mcpApiKey) ? any(json('{}')).KIT_MCP_API_KEY_must_be_set : mcpApiKey
            }
            {
              name: 'JENA_FUSEKI_URL'
              value: 'http://${fuseki.properties.configuration.ingress.fqdn}'
            }
            {
              name: 'DEFAULT_DATASET'
              value: datasetName
            }
            {
              name: 'JENA_USERNAME'
              value: 'admin'
            }
            {
              name: 'JENA_PASSWORD'
              value: fusekiAdminPassword
            }
          ]
          probes: [
            {
              type: 'liveness'
              failureThreshold: 5
              httpGet: {
                path: '/health'
                port: 8080
                scheme: 'http'
              }
              initialDelaySeconds: 20
              periodSeconds: 120
              successThreshold: 1
              timeoutSeconds: 10
            }
          ]
        }
      ]
      scale: {
        maxReplicas: 1
        minReplicas: 1
      }
      terminationGracePeriodSeconds: 10
    }
  }
}

// --- Foundry IQ (AIServices) account + project. Model deployments and the MCP
//     knowledge-source connection are created by the deploy script (foundry-setup.*)
//     so per-model quota errors are tolerated and the connection secret stays out
//     of the ARM deployment history. ---
resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' = if (deployFoundry) {
  name: foundryAccountName
  location: location
  kind: 'AIServices'
  sku: {
    name: 'S0'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    customSubDomainName: empty(foundryCustomSubDomain) ? toLower(foundryAccountName) : foundryCustomSubDomain
    disableLocalAuth: foundryDisableLocalAuth
    publicNetworkAccess: 'Enabled'
    // Enables Foundry "projects" on this account (like the alesai reference).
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

// --- Outputs consumed by the deploy script / used to configure Foundry IQ ---
output mcpServerFqdn string = mcp.properties.configuration.ingress.fqdn
output mcpServerEndpoint string = 'https://${mcp.properties.configuration.ingress.fqdn}/mcp'
output fusekiInternalFqdn string = fuseki.properties.configuration.ingress.fqdn
output datasetName string = datasetName
output storageAccountName string = storageAccount.name
output fileShareName string = fileShareName
output foundryDeployed bool = deployFoundry
output foundryAccountName string = foundry.?name ?? ''
output foundryEndpoint string = foundry.?properties.endpoint ?? ''
output foundryProjectName string = deployFoundry ? foundryProjectName : ''
output foundryProjectId string = foundryProject.?id ?? ''
