#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# Offline checks of the Bicep templates in infra/: each security setting the F9 checks verify must be
# present in the compiled ARM JSON. Needs the Bicep CLI (BICEP_PATH, or bicep on PATH); skipped otherwise.

BeforeDiscovery {
    $script:bicep = if ($env:BICEP_PATH -and (Test-Path $env:BICEP_PATH)) { $env:BICEP_PATH }
                    else { (Get-Command bicep -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
}

Describe 'Bicep templates' -Tag 'Infra' -Skip:(-not $script:bicep) {
    BeforeAll {
        $bicepCli = if ($env:BICEP_PATH -and (Test-Path $env:BICEP_PATH)) { $env:BICEP_PATH }
                    else { (Get-Command bicep -CommandType Application | Select-Object -First 1).Source }
        $infra = Join-Path $PSScriptRoot '../infra'

        function Build-Template([string]$File) {
            $json = & $bicepCli build (Join-Path $infra $File) --stdout 2>$null
            if ($LASTEXITCODE -ne 0) { throw "bicep build $File failed." }
            return ($json -join "`n" | ConvertFrom-Json -AsHashtable -Depth 100)
        }

        # Flattens resources, descending into module deployments. Each entry carries its template, so
        # "[variables('x')]" values can be resolved against the right one.
        function Get-Resources($Template, [string]$Module = 'main') {
            $list = if ($Template.resources -is [System.Collections.IDictionary]) { $Template.resources.Values } else { $Template.resources }
            foreach ($r in $list) {
                [pscustomobject]@{ Module = $Module; Type = $r.type; Resource = $r; Template = $Template }
                if ($r.type -eq 'Microsoft.Resources/deployments') { Get-Resources -Template $r.properties.template -Module $r.name }
            }
        }

        function Resolve-Value($Entry, $Value) {
            if ($Value -is [string] -and $Value -match "^\[variables\('(\w+)'\)\]$") { return $Entry.Template.variables[$Matches[1]] }
            return $Value
        }

        $main = Build-Template 'main.bicep'
        $network = Build-Template 'network.bicep'
        $resources = @(Get-Resources $main)
        $networkResources = @(Get-Resources $network)
    }

    It 'compiles and lints without warnings' {
        foreach ($file in 'main.bicep', 'network.bicep') {
            $output = & $bicepCli lint (Join-Path $infra $file) 2>&1
            $LASTEXITCODE | Should -Be 0 -Because $file
            @($output | Where-Object { $_ -match 'Warning|Error' }).Count | Should -Be 0 -Because ($output -join "`n")
        }
    }

    It 'makes every web app and slot private, HTTPS only, without FTP and with TLS 1.2' {
        $apps = @($resources | Where-Object Type -in 'Microsoft.Web/sites', 'Microsoft.Web/sites/slots')
        $apps.Count | Should -Be 4   # site and agent, each with a slot (the shared module is inlined per app)
        @($resources | Where-Object { $_.Type -eq 'Microsoft.Resources/deployments' -and $_.Resource.name -in 'site', 'agent' }).Count | Should -Be 2
        foreach ($app in $apps) {
            $p = Resolve-Value $app $app.Resource.properties
            $p.httpsOnly | Should -BeTrue
            $p.publicNetworkAccess | Should -Be 'Disabled'
            $p.siteConfig.ftpsState | Should -Be 'Disabled'
            $p.siteConfig.minTlsVersion | Should -Be '1.2'
        }
    }

    It 'turns basic-auth publishing off for SCM and FTP on both apps and their slots' {
        $policies = @($resources | Where-Object Type -like 'Microsoft.Web/sites*/basicPublishingCredentialsPolicies')
        $policies.Count | Should -Be 8
        foreach ($p in $policies) { $p.Resource.properties.allow | Should -BeFalse }
    }

    It 'requires single-tenant Entra authentication on both apps and their slots' {
        $auth = @($resources | Where-Object { $_.Type -like 'Microsoft.Web/sites*/config' -and $_.Resource.name -like '*authsettingsV2*' })
        $auth.Count | Should -Be 4
        foreach ($a in $auth) {
            $s = Resolve-Value $a $a.Resource.properties
            $s.platform.enabled | Should -BeTrue
            $s.globalValidation.requireAuthentication | Should -BeTrue
            $s.identityProviders.azureActiveDirectory.registration.openIdIssuer | Should -Match "parameters\('tenantId'\)"
            $s.identityProviders.azureActiveDirectory.registration.openIdIssuer | Should -Not -Match 'common|organizations|consumers'
        }
    }

    It 'gives the agent a managed identity, the index as a slot setting, and the index from the parameter' {
        $agent = ($resources | Where-Object { $_.Type -eq 'Microsoft.Resources/deployments' -and $_.Resource.name -eq 'agent' }).Resource.properties.parameters
        $agent.systemIdentity.value | Should -BeTrue
        $agent.slotSettingNames.value | Should -Contain 'Agent__LiveIndexName'
        $agent.unauthenticatedClientAction.value | Should -Be 'Return401'
        $agent.appSettings.value.Agent__LiveIndexName | Should -Be "[parameters('agentLiveIndexName')]"
        $agent.corsAllowedOrigins.value.Count | Should -Be 1
    }

    It 'makes AI Search and Azure OpenAI private and keyless' {
        $search = ($resources | Where-Object Type -eq 'Microsoft.Search/searchServices').Resource.properties
        $search.publicNetworkAccess | Should -Be 'disabled'
        $search.disableLocalAuth | Should -BeTrue
        $account = ($resources | Where-Object Type -eq 'Microsoft.CognitiveServices/accounts').Resource.properties
        $account.publicNetworkAccess | Should -Be 'Disabled'
        $account.disableLocalAuth | Should -BeTrue
        $account.networkAcls.defaultAction | Should -Be 'Deny'
    }

    It 'creates private endpoints for both apps, both slots, search and Azure OpenAI' {
        @($main.variables.endpoints | ForEach-Object group | Sort-Object) |
            Should -Be @('account', 'searchService', 'sites', 'sites', 'sites-staging', 'sites-staging')
    }

    It 'assigns only allowed built-in roles' {
        $allowed = 'de139f84-1756-47ae-9be6-808fbbe84772', '7ca78c08-252a-4471-8644-bb5ff32d4ba0', '8ebe5a00-799e-43f5-93ac-243d3dce84a7',
            '1407120a-92aa-4202-b7e9-c0e197c71c8f', '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'
        foreach ($role in $main.variables.roles.Values) { $role | Should -BeIn $allowed }
        @($main.variables.assignments).Count | Should -Be 7
    }

    It 'contains no identifiers: the only GUIDs are role and policy definitions' {
        $known = @(
            'de139f84-1756-47ae-9be6-808fbbe84772', '7ca78c08-252a-4471-8644-bb5ff32d4ba0', '8ebe5a00-799e-43f5-93ac-243d3dce84a7',
            '1407120a-92aa-4202-b7e9-c0e197c71c8f', '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd',
            '6300012e-e9a4-4649-b41f-a85f5c43be91', '71ef260a-8f18-47b7-abcb-62d0673d94dc'
        )
        $forbidden = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635', 'b24988ac-6180-42a0-ab88-20f7382dd24c', '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9'
        foreach ($file in Get-ChildItem $infra -Recurse -Include *.bicep, *.bicepparam) {
            $guids = [regex]::Matches((Get-Content $file -Raw), '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | ForEach-Object Value
            foreach ($g in $guids) {
                $g | Should -BeIn $known -Because $file.Name
                $g | Should -Not -BeIn $forbidden -Because "$($file.Name) must not grant Owner, Contributor or User Access Administrator"
            }
        }
    }

    It 'limits the endpoint subnet to HTTPS from the allowed clients and applies the NSG to private endpoints' {
        $nsg = ($networkResources | Where-Object Type -eq 'Microsoft.Network/networkSecurityGroups').Resource.properties.securityRules
        ($nsg | Where-Object { $_.name -eq 'allow-https-from-clients' }).properties.destinationPortRange | Should -Be '443'
        $deny = $nsg | Where-Object { $_.name -eq 'deny-all-other-inbound' }
        $deny.properties.access | Should -Be 'Deny'
        $deny.properties.priority | Should -Be 4000
        $subnet = $networkResources | Where-Object { $_.Type -eq 'Microsoft.Network/virtualNetworks/subnets' -and $_.Resource.properties.Contains('networkSecurityGroup') }
        $subnet.Resource.properties.privateEndpointNetworkPolicies | Should -Be 'Enabled'
    }
}
