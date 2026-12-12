// Role assignment on one resource, identified by resource ID. Used by main.bicep for every assignment.

@description('Resource ID of the scope; must be in this resource group.')
param scopeId string

@description('Stable seed for the assignment name (known at deployment start).')
param nameSeed string

param principalId string

@allowed(['ServicePrincipal', 'User', 'Group'])
param principalType string = 'ServicePrincipal'

@description('Built-in role definition ID.')
param roleDefinitionId string

var segments = split(scopeId, '/')
var providerType = '${segments[6]}/${segments[7]}'
var resourceName = segments[8]

resource searchScope 'Microsoft.Search/searchServices@2023-11-01' existing = if (providerType == 'Microsoft.Search/searchServices') {
  name: resourceName
}

resource openAiScope 'Microsoft.CognitiveServices/accounts@2024-10-01' existing = if (providerType == 'Microsoft.CognitiveServices/accounts') {
  name: resourceName
}

resource siteScope 'Microsoft.Web/sites@2024-04-01' existing = if (providerType == 'Microsoft.Web/sites') {
  name: resourceName
}

var assignmentName = guid(scopeId, nameSeed, roleDefinitionId)
var properties = {
  principalId: principalId
  principalType: principalType
  roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleDefinitionId)
}

resource onSearch 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (providerType == 'Microsoft.Search/searchServices') {
  scope: searchScope
  name: assignmentName
  properties: properties
}

resource onOpenAi 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (providerType == 'Microsoft.CognitiveServices/accounts') {
  scope: openAiScope
  name: assignmentName
  properties: properties
}

resource onSite 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (providerType == 'Microsoft.Web/sites') {
  scope: siteScope
  name: assignmentName
  properties: properties
}
