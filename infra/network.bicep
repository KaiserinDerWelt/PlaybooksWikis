// Network pieces owned by the network team (decision D2 in docs/plans/bicep-infra.md). Deploy into
// the resource group of the existing virtual network; main.bicep takes the outputs as parameters.

@description('Existing virtual network that is peered with AVD and hosts the pipeline agent.')
param virtualNetworkName string

param location string = resourceGroup().location

param endpointSubnetName string = 'snet-playbooks-endpoints'
param endpointSubnetPrefix string

param integrationSubnetName string = 'snet-playbooks-integration'
param integrationSubnetPrefix string

@description('Address prefixes of the AVD session-host subnets: the only clients of the site and the agent.')
param avdPrefixes array

@description('Address prefix of the self-hosted pipeline agent subnet.')
param pipelineAgentPrefix string

@description('Existing private DNS zones in this resource group to link to the virtual network.')
param dnsZoneNames array = [
  'privatelink.azurewebsites.net'
  'privatelink.search.windows.net'
  'privatelink.openai.azure.com'
]

param tags object = {}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' existing = {
  name: virtualNetworkName
}

// App Service access restrictions do not apply to private-endpoint traffic, so this NSG is the
// control that limits who can reach the endpoints (architecture section 1). Network policies must be
// enabled on the subnet for an NSG to apply to private endpoints.
resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: '${endpointSubnetName}-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'allow-https-from-clients'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefixes: concat(avdPrefixes, [pipelineAgentPrefix, integrationSubnetPrefix])
          sourcePortRange: '*'
          destinationAddressPrefix: endpointSubnetPrefix
          destinationPortRange: '443'
        }
      }
      {
        name: 'deny-all-other-inbound'
        properties: {
          priority: 4000
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource endpointSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' = {
  parent: vnet
  name: endpointSubnetName
  properties: {
    addressPrefix: endpointSubnetPrefix
    networkSecurityGroup: {
      id: nsg.id
    }
    privateEndpointNetworkPolicies: 'Enabled'
  }
}

resource integrationSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' = {
  parent: vnet
  name: integrationSubnetName
  dependsOn: [endpointSubnet] // subnets of one VNet are updated one at a time
  properties: {
    addressPrefix: integrationSubnetPrefix
    delegations: [
      {
        name: 'web'
        properties: {
          serviceName: 'Microsoft.Web/serverFarms'
        }
      }
    ]
  }
}

resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' existing = [for zone in dnsZoneNames: {
  name: zone
}]

resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [for (zone, i) in dnsZoneNames: {
  parent: zones[i]
  name: '${virtualNetworkName}-link'
  location: 'global'
  tags: tags
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}]

output endpointSubnetId string = endpointSubnet.id
output integrationSubnetId string = integrationSubnet.id
output dnsZoneIds array = [for (zone, i) in dnsZoneNames: zones[i].id]
