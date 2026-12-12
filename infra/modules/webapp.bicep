// One App Service app with a staging slot, configured identically on both: private, HTTPS only,
// no FTP, no basic-auth publishing, App Service authentication required with the SOC's Entra app.
// Each setting here is verified by an F9 check (see infra/README.md).

param name string
param location string
param planId string
param tags object = {}

@description('Name of the deployment slot used for releases and rollback.')
param slotName string = 'staging'

@description('Entra tenant of the app registration.')
param tenantId string

@description('Client ID of the Entra app registration used by App Service authentication.')
param authClientId string

@description('Name of the app setting holding the Entra client credential for the authorization code flow; empty for none. The value itself is set outside Bicep.')
param authCredentialSettingName string = ''

@description('RedirectToLoginPage for the site; Return401 for an API.')
@allowed(['RedirectToLoginPage', 'Return401'])
param unauthenticatedClientAction string

@description('Token audiences accepted besides the client ID.')
param allowedAudiences array = []

@description('Extra login parameters, for example a scope for the token store.')
param loginParameters array = []

@description('Keep tokens in the App Service token store (needed for the site chat panel).')
param tokenStore bool = false

@description('System-assigned managed identity.')
param systemIdentity bool = false

@description('Subnet for outbound VNet integration; empty for none.')
param integrationSubnetId string = ''

@description('Windows .NET stack version, for example v10.0; empty for a static site.')
param netFrameworkVersion string = ''

@description('App settings for production and the slot.')
param appSettings object = {}

@description('App settings that stay with their slot on a swap.')
param slotSettingNames array = []

@description('Origins allowed by CORS; empty disables CORS.')
param corsAllowedOrigins array = []

param alwaysOn bool = true

// Literal values here (not union()) keep each security setting visible in the compiled template, where
// tests/Infra.Tests.ps1 asserts it. Optional settings are null when unused.
var siteProperties = {
  serverFarmId: planId
  httpsOnly: true
  publicNetworkAccess: 'Disabled'
  clientAffinityEnabled: false
  virtualNetworkSubnetId: empty(integrationSubnetId) ? null : integrationSubnetId
  siteConfig: {
    ftpsState: 'Disabled'
    minTlsVersion: '1.2'
    scmMinTlsVersion: '1.2'
    http20Enabled: true
    alwaysOn: alwaysOn
    vnetRouteAllEnabled: !empty(integrationSubnetId)
    netFrameworkVersion: empty(netFrameworkVersion) ? null : netFrameworkVersion
    metadata: empty(netFrameworkVersion) ? null : [
      {
        name: 'CURRENT_STACK'
        value: 'dotnet'
      }
    ]
    cors: empty(corsAllowedOrigins) ? null : {
      allowedOrigins: corsAllowedOrigins
      supportCredentials: false
    }
  }
}

var identity = {
  type: systemIdentity ? 'SystemAssigned' : 'None'
}

var authSettings = {
  platform: {
    enabled: true
  }
  globalValidation: {
    requireAuthentication: true
    unauthenticatedClientAction: unauthenticatedClientAction
    redirectToProvider: 'azureactivedirectory'
  }
  httpSettings: {
    requireHttps: true
  }
  identityProviders: {
    azureActiveDirectory: {
      enabled: true
      registration: {
        clientId: authClientId
        openIdIssuer: '${environment().authentication.loginEndpoint}${tenantId}/v2.0'
        clientSecretSettingName: empty(authCredentialSettingName) ? null : authCredentialSettingName
      }
      validation: {
        allowedAudiences: union([authClientId], allowedAudiences)
      }
      login: {
        loginParameters: loginParameters
      }
    }
  }
  login: {
    tokenStore: {
      enabled: tokenStore
    }
  }
}

resource site 'Microsoft.Web/sites@2024-04-01' = {
  name: name
  location: location
  tags: tags
  kind: 'app'
  identity: identity
  properties: siteProperties
}

resource siteAuth 'Microsoft.Web/sites/config@2024-04-01' = {
  parent: site
  name: 'authsettingsV2'
  properties: authSettings
}

resource siteAppSettings 'Microsoft.Web/sites/config@2024-04-01' = if (!empty(appSettings)) {
  parent: site
  name: 'appsettings'
  properties: appSettings
}

resource slotConfigNames 'Microsoft.Web/sites/config@2024-04-01' = {
  parent: site
  name: 'slotConfigNames'
  properties: {
    appSettingNames: slotSettingNames
  }
}

resource siteScm 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: site
  name: 'scm'
  properties: {
    allow: false
  }
}

resource siteFtp 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: site
  name: 'ftp'
  properties: {
    allow: false
  }
}

resource slot 'Microsoft.Web/sites/slots@2024-04-01' = {
  parent: site
  name: slotName
  location: location
  tags: tags
  kind: 'app'
  identity: identity
  properties: siteProperties
}

resource slotAuth 'Microsoft.Web/sites/slots/config@2024-04-01' = {
  parent: slot
  name: 'authsettingsV2'
  properties: authSettings
}

resource slotAppSettings 'Microsoft.Web/sites/slots/config@2024-04-01' = if (!empty(appSettings)) {
  parent: slot
  name: 'appsettings'
  properties: appSettings
}

resource slotScm 'Microsoft.Web/sites/slots/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: slot
  name: 'scm'
  properties: {
    allow: false
  }
}

resource slotFtp 'Microsoft.Web/sites/slots/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: slot
  name: 'ftp'
  properties: {
    allow: false
  }
}

output id string = site.id
output name string = site.name
output defaultHostName string = site.properties.defaultHostName
output principalId string = systemIdentity ? site.identity.principalId : ''
