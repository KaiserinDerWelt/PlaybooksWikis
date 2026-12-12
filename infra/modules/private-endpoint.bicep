// Private endpoint with a DNS zone group, so the private DNS zone gets the endpoint's A record.

param name string
param location string
param subnetId string

@description('Resource the endpoint connects to.')
param targetId string

@description('Sub-resource, for example sites, sites-staging, searchService or account.')
param groupId string

@description('Private DNS zone for the sub-resource.')
param dnsZoneId string

param tags object = {}

resource endpoint 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: name
  location: location
  tags: tags
  properties: {
    subnet: {
      id: subnetId
    }
    privateLinkServiceConnections: [
      {
        name: name
        properties: {
          privateLinkServiceId: targetId
          groupIds: [groupId]
        }
      }
    ]
  }
}

resource dnsGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: endpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'zone'
        properties: {
          privateDnsZoneId: dnsZoneId
        }
      }
    ]
  }
}
