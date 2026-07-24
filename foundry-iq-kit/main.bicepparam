using './main.bicep'

// All values are supplied by the deploy script (deploy.ps1 / deploy.sh) via environment
// variables. Edit settings.ps1 / settings.sh, not this file.
param location = readEnvironmentVariable('KIT_LOCATION', 'eastus2')
param acaEnvironmentName = readEnvironmentVariable('KIT_ACA_ENV_NAME', 'fiq-kit-env')
param laWorkspaceName = readEnvironmentVariable('KIT_LAW_NAME', 'fiq-kit-law')
param fusekiServiceName = readEnvironmentVariable('KIT_FUSEKI_NAME', 'fuseki')
param mcpServerName = readEnvironmentVariable('KIT_MCP_NAME', 'mcp-jena')
param datasetName = readEnvironmentVariable('KIT_DATASET', 'ds')
param fileShareName = readEnvironmentVariable('KIT_FILE_SHARE', 'fuseki')

param fusekiAdminPassword = readEnvironmentVariable('KIT_FUSEKI_ADMIN_PASSWORD')
param mcpServerImage = readEnvironmentVariable('KIT_MCP_IMAGE')
param mcpApiKey = readEnvironmentVariable('KIT_MCP_API_KEY')

param acrLoginServer = readEnvironmentVariable('KIT_ACR_LOGIN_SERVER', '')
param acrUsername = readEnvironmentVariable('KIT_ACR_USERNAME', '')
param acrPassword = readEnvironmentVariable('KIT_ACR_PASSWORD', '')

param deployFoundry = bool(readEnvironmentVariable('KIT_FOUNDRY_ENABLED', 'false'))
param foundryAccountName = readEnvironmentVariable('KIT_FOUNDRY_ACCOUNT', 'fiq-foundry')
param foundryProjectName = readEnvironmentVariable('KIT_FOUNDRY_PROJECT', 'fiq-project')
param foundryCustomSubDomain = readEnvironmentVariable('KIT_FOUNDRY_SUBDOMAIN', '')
param foundryDisableLocalAuth = bool(readEnvironmentVariable('KIT_FOUNDRY_DISABLE_LOCAL_AUTH', 'true'))
