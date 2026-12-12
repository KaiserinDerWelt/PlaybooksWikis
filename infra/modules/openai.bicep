// Azure OpenAI account with the embedding and chat deployments: private, Entra authentication only
// (F9 checks 19-23, 25).

param name string

@description('Region of the account; Central US per the 2026-12-07 decision.')
param location string

param tags object = {}

param embeddingDeploymentName string
param embeddingModelName string
param embeddingModelVersion string

@description('Tokens per minute, in thousands.')
param embeddingCapacity int

param chatDeploymentName string

@description('Chat model name. No default: choose it and verify Central US availability first.')
param chatModelName string

param chatModelVersion string

@description('Tokens per minute, in thousands.')
param chatCapacity int

resource account 'Microsoft.CognitiveServices/accounts@2024-10-01' = {
  name: name
  location: location
  tags: tags
  kind: 'OpenAI'
  sku: {
    name: 'S0'
  }
  properties: {
    customSubDomainName: name
    publicNetworkAccess: 'Disabled'
    disableLocalAuth: true
    networkAcls: {
      defaultAction: 'Deny'
    }
  }
}

resource embedding 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: account
  name: embeddingDeploymentName
  sku: {
    name: 'Standard'
    capacity: embeddingCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: embeddingModelName
      version: embeddingModelVersion
    }
  }
}

// Deployments on one account are created one at a time.
resource chat 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: account
  name: chatDeploymentName
  dependsOn: [embedding]
  sku: {
    name: 'Standard'
    capacity: chatCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: chatModelName
      version: chatModelVersion
    }
  }
}

output id string = account.id
output name string = account.name
output endpoint string = account.properties.endpoint
