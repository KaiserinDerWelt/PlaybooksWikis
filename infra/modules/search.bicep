// Azure AI Search: private, Entra authentication only (F9 checks 15-18).

param name string
param location string
param tags object = {}

@allowed(['basic', 'standard', 'standard2', 'standard3'])
param sku string = 'basic'

@minValue(1)
param replicaCount int = 1

@minValue(1)
param partitionCount int = 1

resource search 'Microsoft.Search/searchServices@2023-11-01' = {
  name: name
  location: location
  tags: tags
  sku: {
    name: sku
  }
  properties: {
    replicaCount: replicaCount
    partitionCount: partitionCount
    hostingMode: 'default'
    publicNetworkAccess: 'disabled'
    disableLocalAuth: true
  }
}

output id string = search.id
output name string = search.name
output endpoint string = 'https://${search.name}.search.windows.net'
