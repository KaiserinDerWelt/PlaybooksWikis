// Windows App Service plan shared by the site and the agent API.
// Standard (S1) is the lowest tier with deployment slots; Basic supports private endpoints but not slots.

@description('Plan name.')
param name string

param location string

@description('Standard or Premium SKU (deployment slots need Standard or higher).')
@allowed(['S1', 'S2', 'S3', 'P0v3', 'P1v3', 'P2v3', 'P3v3'])
param sku string = 'S1'

param tags object = {}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: name
  location: location
  tags: tags
  kind: 'app'
  sku: {
    name: sku
  }
  properties: {
    reserved: false // Windows
  }
}

output id string = plan.id
