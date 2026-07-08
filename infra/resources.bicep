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

var nameToken = uniqueString(subscription().id, environmentName)
var resourceBase = toLower(replace(environmentName, '_', '-'))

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
// Fuseki container app (internal ingress)
// ------------------------------------------------------------------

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
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          probes: [
            {
              type: 'Readiness'
              httpGet: { path: '/$/ping', port: 3030 }
              initialDelaySeconds: 10
              periodSeconds: 10
            }
          ]
        }
      ]
      scale: {
        minReplicas: 0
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
            { name: 'FUSEKI_URL',      value: 'http://${fusekiApp.properties.configuration.ingress.fqdn}/ds/sparql' }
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
          image: 'openpolicyagent/opa:1.18.1'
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
// Outputs
// ------------------------------------------------------------------

output AZURE_CONTAINER_REGISTRY_ENDPOINT string = registry.properties.loginServer
output AZURE_CONTAINER_REGISTRY_NAME string = registry.name
output API_URL string = 'https://${apiApp.properties.configuration.ingress.fqdn}'
output FUSEKI_INTERNAL_URL string = 'http://${fusekiApp.properties.configuration.ingress.fqdn}/ds/sparql'
