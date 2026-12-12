// Built-in Azure Policy assignments on the resource group (decision D6 in docs/plans/bicep-infra.md).
// Default: Audit. Switch to Deny after the first clean compliance scan.

@allowed(['Audit', 'Deny', 'Disabled'])
param effect string = 'Audit'

@description('Built-in definitions with an effect parameter accepting Audit, Deny and Disabled.')
param definitions array = [
  {
    name: 'search-local-auth-disabled'
    displayName: 'Azure AI Search services should have local authentication methods disabled'
    id: '6300012e-e9a4-4649-b41f-a85f5c43be91'
  }
  {
    name: 'ai-services-key-access-disabled'
    displayName: 'Azure AI Services resources should have key access disabled (disable local authentication)'
    id: '71ef260a-8f18-47b7-abcb-62d0673d94dc'
  }
]

resource assignments 'Microsoft.Authorization/policyAssignments@2023-04-01' = [for definition in definitions: {
  name: definition.name
  properties: {
    displayName: definition.displayName
    policyDefinitionId: tenantResourceId('Microsoft.Authorization/policyDefinitions', definition.id)
    parameters: {
      effect: {
        value: effect
      }
    }
  }
}]
