// SOC playbook site and agent API: everything in the SOC resource group except the network
// (network.bicep, deployed by the network team) and the Entra app registration (setup runbook).
// Plan: docs/plans/bicep-infra.md. Each security setting maps to an F9 check; see README.md.

targetScope = 'resourceGroup'

@description('Region for everything except Azure OpenAI.')
param location string = resourceGroup().location

@description('Region of the Azure OpenAI account (2026-12-07 decision: Central US).')
param openAiLocation string = 'centralus'

@description('Prefix for resource names, for example soc-pb. App and search names must be globally unique.')
@minLength(3)
@maxLength(20)
param namePrefix string

param tags object = {}

@description('Entra tenant of the app registration.')
param tenantId string = tenant().tenantId

@description('Client ID of the Entra app registration used by App Service authentication on both apps.')
param authClientId string

@description('Name of the app setting holding the Entra client credential for the site\'s token store (chat panel); empty for none.')
param authCredentialSettingName string = ''

@description('Object ID of the content pipeline\'s service principal.')
param pipelinePrincipalId string

@description('Subnet for private endpoints (output of network.bicep).')
param endpointSubnetId string

@description('Subnet delegated to Microsoft.Web/serverFarms for the agent\'s outbound calls (output of network.bicep).')
param integrationSubnetId string

@description('Private DNS zone privatelink.azurewebsites.net.')
param webDnsZoneId string

@description('Private DNS zone privatelink.search.windows.net.')
param searchDnsZoneId string

@description('Private DNS zone privatelink.openai.azure.com.')
param openAiDnsZoneId string

@allowed(['S1', 'S2', 'S3', 'P0v3', 'P1v3', 'P2v3', 'P3v3'])
param planSku string = 'S1'

@allowed(['basic', 'standard', 'standard2', 'standard3'])
param searchSku string = 'basic'

param searchReplicaCount int = 1

param embeddingDeploymentName string = 'text-embedding-3-small'
param embeddingModelName string = 'text-embedding-3-small'
param embeddingModelVersion string = '1'
param embeddingDimensions int = 1536
param embeddingCapacity int = 50

param chatDeploymentName string = 'chat'

@description('Chat model name. Required: choose it and verify its availability in Central US first.')
param chatModelName string

@description('Chat model version. Required with chatModelName.')
param chatModelVersion string

param chatCapacity int = 30

@description('Index the agent answers from. The infrastructure pipeline passes the current value, so a redeployment does not undo F10 (decision D4).')
param agentLiveIndexName string = 'playbooks-none'

@description('Azure Policy effect for the built-in assignments.')
@allowed(['Audit', 'Deny', 'Disabled'])
param policyEffect string = 'Audit'

@description('Send App Service HTTP logs (which contain user names) to Log Analytics. Off until open question 9 is decided.')
param enableHttpLogs bool = false

var names = {
  plan: '${namePrefix}-plan'
  site: '${namePrefix}-site'
  agent: '${namePrefix}-agent'
  search: toLower('${namePrefix}-search')
  openAi: toLower('${namePrefix}-aoai')
  workspace: '${namePrefix}-law'
  appInsights: '${namePrefix}-appi'
}
var slotName = 'staging'
var apiAudience = 'api://${authClientId}'

// Built-in role definition IDs.
var roles = {
  websiteContributor: 'de139f84-1756-47ae-9be6-808fbbe84772'
  searchServiceContributor: '7ca78c08-252a-4471-8644-bb5ff32d4ba0'
  searchIndexDataContributor: '8ebe5a00-799e-43f5-93ac-243d3dce84a7'
  searchIndexDataReader: '1407120a-92aa-4202-b7e9-c0e197c71c8f'
  openAiUser: '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'
}

module plan 'modules/plan.bicep' = {
  name: 'plan'
  params: {
    name: names.plan
    location: location
    sku: planSku
    tags: tags
  }
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'monitoring'
  params: {
    workspaceName: names.workspace
    appInsightsName: names.appInsights
    location: location
    tags: tags
  }
}

module search 'modules/search.bicep' = {
  name: 'search'
  params: {
    name: names.search
    location: location
    sku: searchSku
    replicaCount: searchReplicaCount
    tags: tags
  }
}

module openAi 'modules/openai.bicep' = {
  name: 'openai'
  params: {
    name: names.openAi
    location: openAiLocation
    embeddingDeploymentName: embeddingDeploymentName
    embeddingModelName: embeddingModelName
    embeddingModelVersion: embeddingModelVersion
    embeddingCapacity: embeddingCapacity
    chatDeploymentName: chatDeploymentName
    chatModelName: chatModelName
    chatModelVersion: chatModelVersion
    chatCapacity: chatCapacity
    tags: tags
  }
}

module site 'modules/webapp.bicep' = {
  name: 'site'
  params: {
    name: names.site
    location: location
    planId: plan.outputs.id
    slotName: slotName
    tenantId: tenantId
    authClientId: authClientId
    authCredentialSettingName: authCredentialSettingName
    unauthenticatedClientAction: 'RedirectToLoginPage'
    tokenStore: true
    // The chat panel calls the agent with an access token for the agent's audience (docs/plans/chat-panel.md).
    loginParameters: ['scope=openid profile offline_access ${apiAudience}/user_impersonation']
    alwaysOn: false
    tags: tags
  }
}

var agentSettings = {
  Agent__SearchEndpoint: search.outputs.endpoint
  Agent__LiveIndexName: agentLiveIndexName
  Agent__OpenAIEndpoint: openAi.outputs.endpoint
  Agent__ChatDeployment: chatDeploymentName
  Agent__EmbeddingDeployment: embeddingDeploymentName
  Agent__EmbeddingDimensions: string(embeddingDimensions)
  Agent__PipelinePrincipalIds__0: pipelinePrincipalId
  APPLICATIONINSIGHTS_CONNECTION_STRING: monitoring.outputs.appInsightsConnectionString
  ApplicationInsightsAgent_EXTENSION_VERSION: '~2'
  Logging__ApplicationInsights__LogLevel__PlaybookAgent: 'Information'
}

module agent 'modules/webapp.bicep' = {
  name: 'agent'
  params: {
    name: names.agent
    location: location
    planId: plan.outputs.id
    slotName: slotName
    tenantId: tenantId
    authClientId: authClientId
    unauthenticatedClientAction: 'Return401'
    allowedAudiences: [apiAudience]
    systemIdentity: true
    integrationSubnetId: integrationSubnetId
    netFrameworkVersion: 'v10.0'
    appSettings: agentSettings
    slotSettingNames: ['Agent__LiveIndexName']
    corsAllowedOrigins: ['https://${names.site}.azurewebsites.net']
    tags: tags
  }
}

// Resource IDs known at deployment start (loops cannot iterate over module outputs).
var ids = {
  site: resourceId('Microsoft.Web/sites', names.site)
  agent: resourceId('Microsoft.Web/sites', names.agent)
  search: resourceId('Microsoft.Search/searchServices', names.search)
  openAi: resourceId('Microsoft.CognitiveServices/accounts', names.openAi)
}

var endpoints = [
  { name: '${names.site}-pe', target: ids.site, group: 'sites', zone: webDnsZoneId }
  { name: '${names.site}-${slotName}-pe', target: ids.site, group: 'sites-staging', zone: webDnsZoneId }
  { name: '${names.agent}-pe', target: ids.agent, group: 'sites', zone: webDnsZoneId }
  { name: '${names.agent}-${slotName}-pe', target: ids.agent, group: 'sites-staging', zone: webDnsZoneId }
  { name: '${names.search}-pe', target: ids.search, group: 'searchService', zone: searchDnsZoneId }
  { name: '${names.openAi}-pe', target: ids.openAi, group: 'account', zone: openAiDnsZoneId }
]

@batchSize(1)
module privateEndpoints 'modules/private-endpoint.bicep' = [for pe in endpoints: {
  name: pe.name
  dependsOn: [site, agent, search, openAi]
  params: {
    name: pe.name
    location: location
    subnetId: endpointSubnetId
    targetId: pe.target
    groupId: pe.group
    dnsZoneId: pe.zone
    tags: tags
  }
}]

// Role assignments: the agent's managed identity and the content pipeline's service principal.
var assignments = [
  { principal: 'agent', scope: ids.search, role: roles.searchIndexDataReader }
  { principal: 'agent', scope: ids.openAi, role: roles.openAiUser }
  { principal: 'pipeline', scope: ids.site, role: roles.websiteContributor }
  { principal: 'pipeline', scope: ids.agent, role: roles.websiteContributor }
  { principal: 'pipeline', scope: ids.search, role: roles.searchServiceContributor }
  { principal: 'pipeline', scope: ids.search, role: roles.searchIndexDataContributor }
  { principal: 'pipeline', scope: ids.openAi, role: roles.openAiUser }
]

module roleAssignments 'modules/role.bicep' = [for (a, i) in assignments: {
  name: 'role-${i}'
  dependsOn: [site] // agent, search and Azure OpenAI are implicit through agent.outputs
  params: {
    scopeId: a.scope
    nameSeed: a.principal == 'agent' ? names.agent : pipelinePrincipalId
    principalId: a.principal == 'agent' ? agent.outputs.principalId : pipelinePrincipalId
    roleDefinitionId: a.role
  }
}]

module policy 'modules/policy.bicep' = {
  name: 'policy'
  params: {
    effect: policyEffect
  }
}

resource siteExisting 'Microsoft.Web/sites@2024-04-01' existing = {
  name: names.site
}

resource agentExisting 'Microsoft.Web/sites@2024-04-01' existing = {
  name: names.agent
}

resource siteHttpLogs 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (enableHttpLogs) {
  scope: siteExisting
  name: 'http-logs'
  dependsOn: [site]
  properties: {
    workspaceId: monitoring.outputs.workspaceId
    logs: [
      {
        category: 'AppServiceHTTPLogs'
        enabled: true
      }
    ]
  }
}

resource agentHttpLogs 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = if (enableHttpLogs) {
  scope: agentExisting
  name: 'http-logs'
  dependsOn: [agent]
  properties: {
    workspaceId: monitoring.outputs.workspaceId
    logs: [
      {
        category: 'AppServiceHTTPLogs'
        enabled: true
      }
    ]
  }
}

// Values for config/playbooksite.config.json and the pipeline variables.
output siteAppName string = site.outputs.name
output agentAppName string = agent.outputs.name
output searchEndpoint string = search.outputs.endpoint
output openAiEndpoint string = openAi.outputs.endpoint
output embeddingDeploymentName string = embeddingDeploymentName
output agentAudience string = apiAudience
output agentPrincipalId string = agent.outputs.principalId
