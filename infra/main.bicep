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
  }
}

output AZURE_LOCATION string = location
output AZURE_TENANT_ID string = tenant().tenantId
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = resources.outputs.AZURE_CONTAINER_REGISTRY_ENDPOINT
output AZURE_CONTAINER_REGISTRY_NAME string = resources.outputs.AZURE_CONTAINER_REGISTRY_NAME
output AZURE_RESOURCE_GROUP string = rg.name
output API_URL string = resources.outputs.API_URL
output FUSEKI_INTERNAL_URL string = resources.outputs.FUSEKI_INTERNAL_URL
