#Requires -Version 7.4
<#
    PlaybookSite module
    Validates, normalizes, builds and deploys the SOC incident-handling playbooks
    as a static MkDocs site on Azure App Service (private endpoint + Easy Auth).

    Stage map (matches the task definition):
      F1  Inventory         Get-PlaybookInventory
      F2  NormalizeNames    Get-PlaybookPathMap
      F3  NormalizeContent  ConvertTo-PlaybookNormalizedMarkdown
      F4  LinksAndAssets    Update-PlaybookLinks
      F5  SecretScan        Find-PlaybookSecrets
      F6  Navigation        New-PlaybookMkDocsConfig
      F7  Build             Invoke-PlaybookBuild
      F8  Diff              Compare-PlaybookManifest
      F9  Preflight         Test-PlaybookPreflight
      F9a Index             Publish-PlaybookSearchIndex (when search.enabled)
      F9b Evaluate          Invoke-PlaybookEvaluation (when search.enabled)
      F10 Deploy            Invoke-PlaybookZipDeploy, Switch-PlaybookAgentIndex, Remove-PlaybookStaleIndexes
      F11 Report            Write-PlaybookReport (always runs)

    Design rules:
      - Fail closed: any error in a stage stops the run before anything is deployed.
      - Logs and reports never contain playbook content or secret values.
      - Local stages (F1-F7) need no Azure access; -Offline runs only those.
#>

Set-StrictMode -Version Latest

$script:StageNames = @(
    'Inventory', 'NormalizeNames', 'NormalizeContent', 'LinksAndAssets',
    'SecretScan', 'Navigation', 'Build', 'Diff', 'Preflight', 'Index', 'Evaluate', 'Deploy'
)
$script:ManifestFileName = '_manifest.json'
$script:ArmResource = 'https://management.azure.com/'
$script:GraphResource = 'https://graph.microsoft.com/'
$script:SearchResource = 'https://search.azure.com'
$script:CognitiveResource = 'https://cognitiveservices.azure.com'
$script:SearchSchemaVersion = 1
$script:AgentIndexSetting = 'Agent__LiveIndexName'
# Built-in role definition IDs (stable across tenants).
$script:RoleSearchIndexDataReader = '1407120a-92aa-4202-b7e9-c0e197c71c8f'
$script:RoleCognitiveServicesOpenAIUser = '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'

foreach ($assembly in 'System.IO.Compression', 'System.IO.Compression.ZipFile') {
    try { Add-Type -AssemblyName $assembly -ErrorAction Stop } catch { Write-Verbose "Assembly $assembly already available." }
}

#region ---------- Generic helpers ----------

function Merge-PlaybookHashtable {
    param([hashtable]$Default, [hashtable]$Override)
    $result = @{}
    foreach ($key in $Default.Keys) { $result[$key] = $Default[$key] }
    if ($null -eq $Override) { return $result }
    foreach ($key in $Override.Keys) {
        if ($result.ContainsKey($key) -and $result[$key] -is [hashtable] -and $Override[$key] -is [hashtable]) {
            $result[$key] = Merge-PlaybookHashtable -Default $result[$key] -Override $Override[$key]
        }
        else {
            $result[$key] = $Override[$key]
        }
    }
    return $result
}

function Get-PlaybookShortHash {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [int]$Length = 8)
    $bytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))
    return ([System.Convert]::ToHexString($bytes).ToLowerInvariant()).Substring(0, $Length)
}

function Get-PlaybookRelativeUrl {
    <#
        Relative URL from a directory to a file, both given as '/'-separated paths
        relative to the same root. Pure string logic: no dependency on the current
        directory or on the OS path separator.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$FromDirectory,
        [Parameter(Mandatory)][string]$ToPath
    )
    $from = @($FromDirectory.Split('/', [System.StringSplitOptions]::RemoveEmptyEntries))
    $to = @($ToPath.Split('/', [System.StringSplitOptions]::RemoveEmptyEntries))
    $common = 0
    while ($common -lt $from.Count -and $common -lt ($to.Count - 1) -and $from[$common] -eq $to[$common]) { $common++ }
    $up = @(for ($i = $common; $i -lt $from.Count; $i++) { '..' })
    $down = @(for ($i = $common; $i -lt $to.Count; $i++) { $to[$i] })
    return (@($up) + @($down)) -join '/'
}

function Resolve-PlaybookRelativePath {
    <# Joins a '/'-separated relative path onto a base directory and resolves '.' and '..'. Returns $null if it escapes the root. #>
    param([AllowEmptyString()][string]$BaseDirectory, [Parameter(Mandatory)][string]$RelativePath)
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $BaseDirectory.Split('/', [System.StringSplitOptions]::RemoveEmptyEntries)) { $parts.Add($p) }
    foreach ($p in $RelativePath.Split('/', [System.StringSplitOptions]::RemoveEmptyEntries)) {
        if ($p -eq '.') { continue }
        if ($p -eq '..') {
            if ($parts.Count -eq 0) { return $null }
            $parts.RemoveAt($parts.Count - 1)
            continue
        }
        $parts.Add($p)
    }
    return ($parts -join '/')
}

function Get-PlaybookParentPath {
    param([Parameter(Mandatory)][string]$Path)
    $i = $Path.LastIndexOf('/')
    if ($i -lt 0) { return '' }
    return $Path.Substring(0, $i)
}

function Get-PlaybookFenceMask {
    <# Returns a bool per line: $true when the line is a code-fence line or inside a fenced block. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    $mask = [bool[]]::new($Lines.Count)
    $open = $null
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $m = [regex]::Match($Lines[$i], '^\s{0,3}(?<fence>`{3,}|~{3,})')
        if ($null -eq $open) {
            if ($m.Success) { $open = $m.Groups['fence'].Value; $mask[$i] = $true }
        }
        else {
            $mask[$i] = $true
            if ($m.Success -and $m.Groups['fence'].Value[0] -eq $open[0] -and $m.Groups['fence'].Value.Length -ge $open.Length -and
                $Lines[$i].Trim() -eq $m.Groups['fence'].Value) {
                $open = $null
            }
        }
    }
    return , $mask
}

function ConvertTo-PlaybookYamlString {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function Add-PlaybookIssue {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][ValidateSet('Error', 'Warning')][string]$Level,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message,
        [string]$Path
    )
    $issue = [pscustomobject]@{ Stage = $Stage; Code = $Code; Path = $Path; Message = $Message }
    if ($Level -eq 'Error') { $Context.Errors.Add($issue) } else { $Context.Warnings.Add($issue) }
}

function Get-PlaybookValue {
    <# Safe nested lookup ('a.b.c') over hashtables and objects; returns $null for any missing step (strict-mode safe). #>
    param($Object, [Parameter(Mandatory)][string]$Path)
    $current = $Object
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $current) { return $null }
        if ($current -is [System.Collections.IDictionary]) {
            if (-not $current.Contains($part)) { return $null }
            $current = $current[$part]
        }
        else {
            $property = $current.PSObject.Properties[$part]
            if (-not $property) { return $null }
            $current = $property.Value
        }
    }
    return $current
}

function Get-PlaybookAccessToken {
    param([string]$ResourceUrl = $script:ArmResource)
    $token = Get-AzAccessToken -ResourceUrl $ResourceUrl -ErrorAction Stop
    # Az.Accounts 5+ returns a SecureString; older versions return plain text.
    if ($token.Token -is [securestring]) { return (ConvertFrom-SecureString -SecureString $token.Token -AsPlainText) }
    return [string]$token.Token
}

function Assert-PlaybookAzureModules {
    foreach ($name in 'Az.Accounts', 'Az.Websites') {
        if (-not (Get-Module -ListAvailable -Name $name)) {
            throw "Module '$name' is required for the remote stages (Diff, Preflight, Deploy). Install it on the agent, or run with -Offline."
        }
    }
    if (-not (Get-AzContext -ErrorAction SilentlyContinue)) {
        throw 'No Azure context. Run inside the AzurePowerShell@5 task (workload identity federation) or Connect-AzAccount first.'
    }
}

function Invoke-PlaybookArmGet {
    param([Parameter(Mandatory)][string]$Path, [string]$ApiVersion = '2024-04-01', [switch]$AllowNotFound, [string]$Query)
    $uri = "$($Path)?api-version=$ApiVersion$(if ($Query) { "&$Query" })"
    $response = Invoke-AzRestMethod -Method GET -Path $uri -ErrorAction Stop
    if ($AllowNotFound -and $response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -ge 400) { throw "ARM GET $Path returned $($response.StatusCode)." }
    return ($response.Content | ConvertFrom-Json -Depth 20 -AsHashtable)
}

function Get-PlaybookSitePath {
    param([Parameter(Mandatory)][hashtable]$Azure, [string]$Slot)
    $path = "/subscriptions/$($Azure.subscriptionId)/resourceGroups/$($Azure.resourceGroup)/providers/Microsoft.Web/sites/$($Azure.appName)"
    if ($Slot -and $Slot -ne 'production') { $path += "/slots/$Slot" }
    return $path
}

function Get-PlaybookHostName {
    <# Returns the site or SCM host name of the app or slot from ARM (works for private-endpoint and custom DNS setups). #>
    param([Parameter(Mandatory)][hashtable]$Azure, [string]$Slot, [switch]$Scm)
    $site = Invoke-PlaybookArmGet -Path (Get-PlaybookSitePath -Azure $Azure -Slot $Slot)
    $names = @(Get-PlaybookValue $site 'properties.enabledHostNames')
    $hostName = if ($Scm) { $names | Where-Object { $_ -like '*.scm.*' } | Select-Object -First 1 }
                else { $names | Where-Object { $_ -notlike '*.scm.*' } | Select-Object -First 1 }
    if (-not $hostName) { throw "Could not find the $(if ($Scm) { 'SCM' } else { 'site' }) host name for slot '$Slot'." }
    return $hostName
}

function Get-PlaybookDeployedManifest {
    param([Parameter(Mandatory)][hashtable]$Azure, [string]$Slot = 'production')
    $scmHost = Get-PlaybookHostName -Azure $Azure -Slot $Slot -Scm
    $headers = @{ Authorization = "Bearer $(Get-PlaybookAccessToken)" }
    $response = Invoke-WebRequest -Uri "https://$scmHost/api/vfs/site/wwwroot/$($script:ManifestFileName)" -Headers $headers -SkipHttpErrorCheck -ErrorAction Stop
    if ($response.StatusCode -eq 404) { return $null }
    if ($response.StatusCode -ge 400) { throw "Reading the deployed manifest returned HTTP $($response.StatusCode)." }
    return ($response.Content | ConvertFrom-Json -Depth 10 -AsHashtable)
}

#endregion

#region ---------- Configuration ----------

function Read-PlaybookConfig {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Config file '$Path' not found." }
    $configFile = (Resolve-Path -LiteralPath $Path).ProviderPath
    $raw = Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json -AsHashtable -Depth 20

    $defaults = @{
        siteName   = 'SOC Incident Playbooks'
        exclude    = @()
        slug       = @{ maxLength = 80 }
        content    = @{
            frontMatter      = 'keep'          # keep | strip
            fallbackEncoding = 'windows-1252'  # '' disables transcoding (non-UTF-8 files then fail)
            ensureTitle      = $true
            assetExtensions  = @('.png', '.jpg', '.jpeg', '.gif', '.svg', '.webp', '.pdf')
        }
        links      = @{ allowExternal = $true }
        navigation = @{ orderFileName = '_order.txt' }
        secretScan = @{
            allowlist              = @()
            internalCidrs          = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')
            internalDomainSuffixes = @()
            internalAction         = 'block'   # block | warn
            extraRules             = @()
        }
        build      = @{
            python          = 'python'
            language        = 'en'
            validateAnchors = 'warn'           # warn = strict build fails on broken #anchors; info = ignore
        }
        azure      = @{
            subscriptionId         = ''
            resourceGroup          = ''
            appName                = ''
            slot                   = 'staging'
            tenantId               = ''
            clientId               = ''
            allowedPrincipalIds    = @()
            requirePrivateEndpoint = $true
            checkEntraAssignment   = $true
            deployTimeoutMinutes   = 20
        }
        search     = @{
            enabled     = $false
            endpoint    = ''                   # https://<service>.search.windows.net
            apiVersion  = '2024-07-01'
            indexPrefix = 'playbooks'
            chunk       = @{ maxChars = 2000; overlapChars = 300; headingDepth = 3 }
        }
        openai     = @{
            endpoint            = ''           # https://<resource>.openai.azure.com
            apiVersion          = '2024-10-21'
            embeddingDeployment = ''
            embeddingModel      = 'text-embedding-3-small'
            dimensions          = 1536
            location            = 'centralus'  # region of the Azure OpenAI account (F9 check 19)
            batchSize           = 16
        }
        evaluation = @{
            questionsPath = ''                 # JSON Lines; relative paths resolve against the config file's folder
            agentEndpoint = ''                 # empty: only retrieval is evaluated, answer metrics are reported as not evaluated
            agentAudience = ''                 # Entra token audience of the agent API, for example api://<client id>
            thresholds    = @{ top3Recall = 0.9; citationRate = 0.9; refusalRate = 1.0; injectionRate = 1.0; medianLatencySeconds = 8 }
        }
        agent      = @{
            appName              = ''          # empty: no agent API deployed; F10 skips the index switch
            slot                 = 'staging'
            healthTimeoutSeconds = 180
            smokeQuestionId      = 'Q001'      # covered evaluation question asked after each switch
        }
    }
    $config = Merge-PlaybookHashtable -Default $defaults -Override $raw
    $config = Expand-PlaybookConfigVariables -Value $config

    foreach ($key in 'sourcePath', 'workPath') {
        if (-not $config.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$config[$key])) {
            throw "Config '$configFile' is missing required key '$key'."
        }
    }

    # Relative paths are resolved against the config file's folder, not the current directory.
    $base = Split-Path -Parent $configFile
    foreach ($key in 'sourcePath', 'workPath') {
        $value = [string]$config[$key]
        if (-not [System.IO.Path]::IsPathRooted($value)) { $value = Join-Path $base $value }
        $config[$key] = [System.IO.Path]::GetFullPath($value)
    }
    $questions = [string]$config.evaluation.questionsPath
    if ($questions -and -not [System.IO.Path]::IsPathRooted($questions)) { $config.evaluation.questionsPath = [System.IO.Path]::GetFullPath((Join-Path $base $questions)) }

    if (-not (Test-Path -LiteralPath $config.sourcePath -PathType Container)) {
        throw "sourcePath '$($config.sourcePath)' does not exist."
    }

    # The work folder is wiped on every run: refuse any overlap with the source tree.
    $src = $config.sourcePath.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $work = $config.workPath.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    if ($src.StartsWith($work, [System.StringComparison]::OrdinalIgnoreCase) -or $work.StartsWith($src, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "workPath '$($config.workPath)' overlaps sourcePath '$($config.sourcePath)'. They must be separate folders."
    }

    if ($config.content.frontMatter -notin 'keep', 'strip') { throw "content.frontMatter must be 'keep' or 'strip'." }
    if ($config.secretScan.internalAction -notin 'block', 'warn') { throw "secretScan.internalAction must be 'block' or 'warn'." }
    if ($config.search.indexPrefix -notmatch '^[a-z0-9][a-z0-9-]{0,100}$') { throw 'search.indexPrefix must be lowercase letters, digits and hyphens, starting with a letter or digit.' }
    $chunk = $config.search.chunk
    if ([int]$chunk.maxChars -lt 200 -or [int]$chunk.overlapChars -lt 0 -or [int]$chunk.overlapChars -ge [int]$chunk.maxChars -or [int]$chunk.headingDepth -notin 2..6) {
        throw 'search.chunk needs maxChars >= 200, 0 <= overlapChars < maxChars, and headingDepth between 2 and 6.'
    }
    foreach ($name in 'top3Recall', 'citationRate', 'refusalRate', 'injectionRate') {
        $t = $config.evaluation.thresholds[$name]
        if ($null -eq $t -or [double]$t -lt 0 -or [double]$t -gt 1) { throw "evaluation.thresholds.$name must be between 0 and 1." }
    }
    if ([double]$config.evaluation.thresholds.medianLatencySeconds -le 0) { throw 'evaluation.thresholds.medianLatencySeconds must be positive.' }
    if ($config.evaluation.agentEndpoint -and -not $config.evaluation.agentAudience) { throw 'evaluation.agentAudience is required when evaluation.agentEndpoint is set.' }
    if ([int]$config.agent.healthTimeoutSeconds -lt 10) { throw 'agent.healthTimeoutSeconds must be at least 10.' }

    $config['configPath'] = $configFile
    return $config
}

function Expand-PlaybookConfigVariables {
    <#
        Replaces ${NAME} placeholders in config strings with environment variables, so the committed
        config holds variable names only (AZURE_SUBSCRIPTION_ID, AZURE_TENANT_ID, ...), never IDs.
        Unset variables are left as the placeholder; Assert-PlaybookAzureConfig rejects them before
        any remote stage, while -Offline runs work without them.
    #>
    param($Value)
    if ($Value -is [string]) {
        return [regex]::Replace($Value, '\$\{(?<name>[A-Za-z_][A-Za-z0-9_]*)\}', {
                param($m)
                $resolved = [Environment]::GetEnvironmentVariable($m.Groups['name'].Value)
                if ([string]::IsNullOrEmpty($resolved)) { return $m.Value }
                return $resolved
            })
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = @{}
        foreach ($key in @($Value.Keys)) { $copy[$key] = Expand-PlaybookConfigVariables -Value $Value[$key] }
        return $copy
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        return , @(foreach ($item in $Value) { Expand-PlaybookConfigVariables -Value $item })
    }
    return $Value
}

function Assert-PlaybookAzureConfig {
    param([Parameter(Mandatory)][hashtable]$Config)
    foreach ($key in 'subscriptionId', 'resourceGroup', 'appName', 'slot', 'tenantId', 'clientId') {
        if ([string]::IsNullOrWhiteSpace([string]$Config.azure[$key])) { throw "azure.$key is required for the remote stages." }
    }
    $sections = @('azure')
    if ($Config.ContainsKey('search') -and $Config.search.enabled) {
        $sections += 'search', 'openai'
        foreach ($key in 'search.endpoint', 'openai.endpoint', 'openai.embeddingDeployment') {
            $section, $name = $key.Split('.')
            if ([string]::IsNullOrWhiteSpace([string]$Config[$section][$name])) { throw "$key is required when search.enabled is true." }
        }
    }
    if ($Config.ContainsKey('agent') -and $Config.agent.appName) {
        $sections += 'agent'
        if (-not $Config.evaluation.agentAudience) { throw 'evaluation.agentAudience is required when agent.appName is set: F10 calls the agent with a token for that audience.' }
        if ($Config.agent.slot -eq 'production') { throw 'agent.slot must be a staging slot, not production.' }
    }
    $unresolved = @(foreach ($section in $sections) {
            foreach ($key in $Config[$section].Keys) {
                foreach ($v in @($Config[$section][$key])) { if ($v -is [string] -and $v -match '\$\{[A-Za-z_][A-Za-z0-9_]*\}') { "$section.$key ($v)" } }
            }
        })
    if ($unresolved.Count -gt 0) {
        throw "Environment variable(s) not set for: $($unresolved -join ', '). Set them before running remote stages, or use -Offline."
    }
    if ($Config.azure.slot -eq 'production') { throw 'azure.slot must be a staging slot, not production.' }
}

#endregion

#region ---------- F1 Inventory ----------

function Get-PlaybookInventory {
    param([Parameter(Mandatory)][hashtable]$Config)

    $root = $Config.sourcePath
    $assetExtensions = @($Config.content.assetExtensions | ForEach-Object { $_.ToLowerInvariant() })
    $orderFile = [string]$Config.navigation.orderFileName

    foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
        $relative = [System.IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')

        # Skip hidden files and folders (.git, .vscode, .attachments handled via links only).
        if (@($relative.Split('/') | Where-Object { $_.StartsWith('.') }).Count -gt 0) { continue }

        $excluded = $false
        foreach ($pattern in @($Config.exclude)) { if ($relative -like $pattern) { $excluded = $true; break } }
        if ($excluded) { continue }

        $extension = $file.Extension.ToLowerInvariant()
        $kind = if ($extension -eq '.md') { 'Page' }
                elseif ($orderFile -and $file.Name -eq $orderFile) { 'Order' }
                elseif ($extension -in $assetExtensions) { 'Asset' }
                else { 'Other' }

        [pscustomobject]@{
            RelativePath = $relative
            FullPath     = $file.FullName
            Kind         = $kind
            Length       = $file.Length
            Sha256       = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
}

#endregion

#region ---------- F2 Normalize names ----------

function ConvertTo-PlaybookSlug {
    <#
    .SYNOPSIS
        Converts a file or folder name to a URL-safe slug: lowercase ASCII letters, digits and hyphens.
    .EXAMPLE
        ConvertTo-PlaybookSlug 'Respuesta a Incidentes – Phishing (v2)'   # respuesta-a-incidentes-phishing-v2
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$Name,
        [int]$MaxLength = 80
    )
    process {
        $decomposed = $Name.Normalize([System.Text.NormalizationForm]::FormD)
        $builder = [System.Text.StringBuilder]::new()
        foreach ($ch in $decomposed.ToCharArray()) {
            if ([System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne [System.Globalization.UnicodeCategory]::NonSpacingMark) {
                [void]$builder.Append($ch)
            }
        }
        $slug = ($builder.ToString().ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
        if ($slug.Length -gt $MaxLength) { $slug = $slug.Substring(0, $MaxLength).TrimEnd('-') }
        return $slug
    }
}

function Get-PlaybookPathMap {
    <#
        Maps every page and asset source path to its target path in the docs folder.
        Pages keep their folder structure; assets go under 'assets/'.
        Collisions after normalization are errors (two sources would overwrite one target).
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Inventory,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$Context
    )

    $maxLength = [int]$Config.slug.maxLength
    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    $targets = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($item in $Inventory | Where-Object { $_.Kind -in 'Page', 'Asset' }) {
        $segments = $item.RelativePath.Split('/')
        $folders = @(for ($i = 0; $i -lt $segments.Count - 1; $i++) {
                $s = ConvertTo-PlaybookSlug -Name $segments[$i] -MaxLength $maxLength
                if (-not $s) { $s = 'section-' + (Get-PlaybookShortHash -Text $segments[$i]) }
                $s
            })

        $fileName = $segments[-1]
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
        $extension = [System.IO.Path]::GetExtension($fileName).ToLowerInvariant()

        if ($item.Kind -eq 'Page') {
            $slug = if ($baseName -in 'readme', 'index') { 'index' } else { ConvertTo-PlaybookSlug -Name $baseName -MaxLength $maxLength }
            if (-not $slug) { $slug = 'page-' + (Get-PlaybookShortHash -Text $item.RelativePath) }
            $target = (@($folders) + "$slug.md") -join '/'
            if ($target -like 'assets/*') {
                Add-PlaybookIssue -Context $Context -Level Error -Stage 'NormalizeNames' -Code 'ReservedFolder' -Path $item.RelativePath `
                    -Message "A top-level folder that normalizes to 'assets' is reserved for images."
                continue
            }
        }
        else {
            $slug = ConvertTo-PlaybookSlug -Name $baseName -MaxLength $maxLength
            if (-not $slug) { $slug = 'asset-' + (Get-PlaybookShortHash -Text $item.RelativePath) }
            $target = (@('assets') + @($folders) + "$slug$extension") -join '/'
        }

        if ($targets.ContainsKey($target)) {
            Add-PlaybookIssue -Context $Context -Level Error -Stage 'NormalizeNames' -Code 'NameCollision' -Path $item.RelativePath `
                -Message "Normalizes to '$target', which is already used by '$($targets[$target])'. Rename one of them."
            continue
        }
        $targets[$target] = $item.RelativePath
        $map[$item.RelativePath] = $target
    }

    return , $map
}

#endregion

#region ---------- F3 Normalize content ----------

function Read-PlaybookText {
    param(
        [Parameter(Mandatory)][string]$FullPath,
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$Context
    )
    $bytes = [System.IO.File]::ReadAllBytes($FullPath)

    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        Add-PlaybookIssue -Context $Context -Level Warning -Stage 'NormalizeContent' -Code 'Transcoded' -Path $RelativePath -Message 'Converted from UTF-16 LE.'
        return [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        Add-PlaybookIssue -Context $Context -Level Warning -Stage 'NormalizeContent' -Code 'Transcoded' -Path $RelativePath -Message 'Converted from UTF-16 BE.'
        return [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
    }

    $offset = if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
    try {
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        return $strictUtf8.GetString($bytes, $offset, $bytes.Length - $offset)
    }
    catch [System.Text.DecoderFallbackException] {
        $fallback = [string]$Config.content.fallbackEncoding
        if (-not $fallback) {
            Add-PlaybookIssue -Context $Context -Level Error -Stage 'NormalizeContent' -Code 'InvalidEncoding' -Path $RelativePath -Message 'File is not valid UTF-8.'
            return $null
        }
        [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
        Add-PlaybookIssue -Context $Context -Level Warning -Stage 'NormalizeContent' -Code 'Transcoded' -Path $RelativePath -Message "Not valid UTF-8; converted from $fallback. Check accented characters."
        return [System.Text.Encoding]::GetEncoding($fallback).GetString($bytes)
    }
}

function ConvertTo-PlaybookNormalizedMarkdown {
    <#
        LF line endings, front matter kept or stripped, guaranteed H1 title, single trailing newline.
        Returns Text, Title and Issues (codes only; the caller logs them).
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$FallbackTitle,
        [ValidateSet('keep', 'strip')][string]$FrontMatter = 'keep',
        [bool]$EnsureTitle = $true
    )
    $issues = [System.Collections.Generic.List[string]]::new()
    $normalized = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($normalized.Length -gt 0 -and $normalized[0] -eq [char]0xFEFF) { $normalized = $normalized.Substring(1) }

    $frontMatterText = $null
    $body = $normalized
    if ($normalized.StartsWith("---`n")) {
        $m = [regex]::Match($normalized, '\A---\n(?<fm>.*?)\n(?:---|\.\.\.)[ \t]*(?:\n|\z)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        if ($m.Success) {
            $frontMatterText = $m.Groups['fm'].Value
            $body = $normalized.Substring($m.Length)
        }
        else {
            $issues.Add('UnclosedFrontMatter')
        }
    }

    $lines = $body.Split("`n")
    $mask = Get-PlaybookFenceMask -Lines $lines
    $title = $null
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($mask[$i]) { continue }
        $h = [regex]::Match($lines[$i], '^\s{0,3}#\s+(?<t>.+?)\s*#*\s*$')
        if ($h.Success) { $title = $h.Groups['t'].Value; break }
    }
    if (-not $title -and $frontMatterText) {
        $t = [regex]::Match($frontMatterText, '(?m)^title:\s*["'']?(?<t>.+?)["'']?\s*$')
        if ($t.Success) { $title = $t.Groups['t'].Value }
    }
    if (-not $title) {
        $title = $FallbackTitle
        if ($EnsureTitle) {
            $body = "# $FallbackTitle`n`n" + $body.TrimStart("`n")
            $issues.Add('TitleAdded')
        }
    }

    $body = $body.TrimEnd() + "`n"
    $result = if ($FrontMatter -eq 'keep' -and $null -ne $frontMatterText) { "---`n$frontMatterText`n---`n`n$body" } else { $body }

    return [pscustomobject]@{ Text = $result; Title = $title; Issues = $issues.ToArray() }
}

#endregion

#region ---------- F4 Links and assets ----------

function Resolve-PlaybookLinkTarget {
    <#
        Maps one link URL found in a page to its new URL.
        Returns a result with Url (new or unchanged), Status (Rewritten | External | Anchor | Unresolved | Blocked)
        and AssetSource when the target is an asset that must be copied.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$PathMap,
        [bool]$AllowExternal = $true
    )
    $raw = $Url.Trim()
    if ($raw.StartsWith('<') -and $raw.EndsWith('>')) { $raw = $raw.Substring(1, $raw.Length - 2) }

    if ($raw -match '^[a-zA-Z][a-zA-Z0-9+.\-]*:' -or $raw.StartsWith('//')) {
        $status = if ($AllowExternal) { 'External' } else { 'Blocked' }
        return [pscustomobject]@{ Url = $Url; Status = $status; AssetSource = $null; CaseMismatch = $false }
    }
    if ($raw.StartsWith('#') -or $raw -eq '') {
        return [pscustomobject]@{ Url = $Url; Status = 'Anchor'; AssetSource = $null; CaseMismatch = $false }
    }

    $fragment = ''
    $hashIndex = $raw.IndexOf('#')
    if ($hashIndex -ge 0) { $fragment = $raw.Substring($hashIndex); $raw = $raw.Substring(0, $hashIndex) }
    $queryIndex = $raw.IndexOf('?')
    if ($queryIndex -ge 0) { $raw = $raw.Substring(0, $queryIndex) }

    $decoded = [System.Uri]::UnescapeDataString($raw).Replace('\', '/')
    $candidate = if ($decoded.StartsWith('/')) { Resolve-PlaybookRelativePath -BaseDirectory '' -RelativePath $decoded }
                 else { Resolve-PlaybookRelativePath -BaseDirectory (Get-PlaybookParentPath -Path $SourcePath) -RelativePath $decoded }

    $unresolved = [pscustomobject]@{ Url = $Url; Status = 'Unresolved'; AssetSource = $null; CaseMismatch = $false }
    if ($null -eq $candidate) { return $unresolved }

    $candidates = @($candidate)
    if (-not [System.IO.Path]::HasExtension($candidate)) {
        $candidates += "$candidate.md", "$candidate/README.md", "$candidate/readme.md", "$candidate/index.md"
    }

    $found = $null
    $caseMismatch = $false
    foreach ($c in $candidates) { if ($PathMap.ContainsKey($c)) { $found = $c; break } }
    if (-not $found) {
        # Authors on Windows often get the case wrong; accept it but report it.
        foreach ($c in $candidates) {
            $match = $PathMap.Keys | Where-Object { $_ -ieq $c } | Select-Object -First 1
            if ($match) { $found = $match; $caseMismatch = $true; break }
        }
    }
    if (-not $found) { return $unresolved }

    $newTarget = $PathMap[$found]
    $relative = Get-PlaybookRelativeUrl -FromDirectory (Get-PlaybookParentPath -Path $TargetPath) -ToPath $newTarget
    $assetSource = if ($newTarget.StartsWith('assets/')) { $found } else { $null }
    return [pscustomobject]@{ Url = "$relative$fragment"; Status = 'Rewritten'; AssetSource = $assetSource; CaseMismatch = $caseMismatch }
}

function Update-PlaybookLinks {
    <#
        Rewrites inline links, images, reference definitions and HTML src/href in one page.
        Code fences and inline code spans are left untouched.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$PathMap,
        [bool]$AllowExternal = $true
    )

    $results = [System.Collections.Generic.List[object]]::new()
    $resolve = {
        param([string]$u)
        $r = Resolve-PlaybookLinkTarget -Url $u -SourcePath $SourcePath -TargetPath $TargetPath -PathMap $PathMap -AllowExternal $AllowExternal
        $results.Add($r)
        return $r.Url
    }

    $inlinePattern = '(?<pre>!?\[(?:[^\[\]]|\[[^\]]*\])*\]\()(?<url><[^>]*>|[^)\s]+)(?<post>(?:\s+(?:"[^"]*"|''[^'']*''|\([^)]*\)))?\))'
    $referencePattern = '^(?<pre>\s{0,3}\[[^\]]+\]:\s*)(?<url><[^>]*>|\S+)(?<post>.*)$'
    $htmlPattern = '(?<pre><(?:img|a|source)\b[^>]*?\b(?:src|href)\s*=\s*(?<q>["'']))(?<url>.*?)(?<post>\k<q>)'

    $lines = $Text.Split("`n")
    $mask = Get-PlaybookFenceMask -Lines $lines
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($mask[$i]) { continue }
        $line = $lines[$i]
        if ($line.IndexOf('](') -lt 0 -and $line.IndexOf(']:') -lt 0 -and $line.IndexOf('src') -lt 0 -and $line.IndexOf('href') -lt 0) { continue }

        # Protect inline code spans.
        $spans = [System.Collections.Generic.List[string]]::new()
        $line = [regex]::Replace($line, '(`+)(?:(?!\1).)+?\1', {
                param($m)
                $spans.Add($m.Value)
                return "$([char]0xE000)$($spans.Count - 1)$([char]0xE001)"
            })

        $line = [regex]::Replace($line, $inlinePattern, {
                param($m)
                return $m.Groups['pre'].Value + (& $resolve $m.Groups['url'].Value) + $m.Groups['post'].Value
            })
        $line = [regex]::Replace($line, $referencePattern, {
                param($m)
                return $m.Groups['pre'].Value + (& $resolve $m.Groups['url'].Value) + $m.Groups['post'].Value
            })
        $line = [regex]::Replace($line, $htmlPattern, {
                param($m)
                return $m.Groups['pre'].Value + (& $resolve $m.Groups['url'].Value) + $m.Groups['post'].Value
            })

        $line = [regex]::Replace($line, "$([char]0xE000)(\d+)$([char]0xE001)", {
                param($m)
                return $spans[[int]$m.Groups[1].Value]
            })
        $lines[$i] = $line
    }

    return [pscustomobject]@{
        Text    = $lines -join "`n"
        Results = $results.ToArray()
    }
}

#endregion

#region ---------- F5 Secret scan ----------

function ConvertTo-PlaybookIpNumber {
    param([Parameter(Mandatory)][string]$Address)
    $bytes = [System.Net.IPAddress]::Parse($Address).GetAddressBytes()
    if ($bytes.Count -ne 4) { throw "'$Address' is not an IPv4 address." }
    return ([long]$bytes[0] -shl 24) + ([long]$bytes[1] -shl 16) + ([long]$bytes[2] -shl 8) + [long]$bytes[3]
}

function Test-PlaybookIpInCidr {
    param([Parameter(Mandatory)][string]$Address, [Parameter(Mandatory)][string]$Cidr)
    $parts = $Cidr.Split('/')
    $prefix = if ($parts.Count -gt 1) { [int]$parts[1] } else { 32 }
    $mask = if ($prefix -eq 0) { [long]0 } else { ([long]4294967295 -shl (32 - $prefix)) -band [long]4294967295 }
    return ((ConvertTo-PlaybookIpNumber $Address) -band $mask) -eq ((ConvertTo-PlaybookIpNumber $parts[0]) -band $mask)
}

function Get-PlaybookSecretRules {
    param([Parameter(Mandatory)][hashtable]$Config)
    $rules = @(
        @{ id = 'private-key';          action = 'block'; pattern = '-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----' }
        @{ id = 'aws-access-key';       action = 'block'; pattern = '\b(?:AKIA|ASIA)[0-9A-Z]{16}\b' }
        @{ id = 'github-token';         action = 'block'; pattern = '\bgh[pousr]_[A-Za-z0-9]{36,}\b' }
        @{ id = 'slack-token';          action = 'block'; pattern = '\bxox[abprs]-[A-Za-z0-9-]{10,}' }
        @{ id = 'azure-storage-key';    action = 'block'; pattern = '(?i)AccountKey=(?<v>[A-Za-z0-9+/=]{40,})' }
        @{ id = 'azure-sas-signature';  action = 'block'; pattern = '(?i)[?&]sig=(?<v>[A-Za-z0-9%+/=]{20,})' }
        @{ id = 'jwt';                  action = 'block'; pattern = '\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}' }
        @{ id = 'connection-password';  action = 'block'; pattern = '(?i)\b(?:password|pwd)\s*=\s*(?<v>[^;\s''"]{4,})' }
        @{ id = 'secret-assignment';    action = 'block'; pattern = '(?i)\b(?:secret|token|api[_-]?key|client[_-]?secret|passwd|password)\b["'']?\s*[:=]\s*["'']?(?<v>[^\s"'',;]{8,})' }
    )
    foreach ($suffix in @($Config.secretScan.internalDomainSuffixes)) {
        if ([string]::IsNullOrWhiteSpace($suffix)) { continue }
        $rules += @{
            id      = 'internal-hostname'
            action  = $Config.secretScan.internalAction
            pattern = '(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.' + [regex]::Escape($suffix.TrimStart('.')) + '\b'
        }
    }
    foreach ($extra in @($Config.secretScan.extraRules)) {
        if (-not $extra.id -or -not $extra.pattern) { throw 'Each secretScan.extraRules entry needs id and pattern.' }
        $rules += @{ id = $extra.id; pattern = $extra.pattern; action = if ($extra.action) { $extra.action } else { 'block' } }
    }
    foreach ($rule in $rules) { $rule['regex'] = [regex]::new($rule.pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled) }
    return $rules
}

function Get-PlaybookRedactedValue {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    if ($Value.Length -le 6) { return '****' }
    return $Value.Substring(0, 2) + '****' + "($($Value.Length) chars)"
}

function Find-PlaybookSecrets {
    <#
        Scans normalized page text line by line (code blocks included: that is where secrets usually hide).
        Findings carry a redacted preview and a fingerprint; the raw value is never returned.
        A fingerprint listed in secretScan.allowlist suppresses that exact finding (reviewed false positive).
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object[]]$Rules,
        [Parameter(Mandatory)][hashtable]$Config
    )
    $allowlist = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Config.secretScan.allowlist), [System.StringComparer]::OrdinalIgnoreCase)
    $placeholder = '(?i)^(?:<[^>]*>|\$\{[^}]*\}|\$\([^)]*\)|\{\{[^}]*\}\}|\*+|x{4,}|redacted|changeme|example|placeholder|your[-_a-z]*)$'
    $ipPattern = '\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b'
    $internalCidrs = @($Config.secretScan.internalCidrs)

    $lines = $Text.Split("`n")
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $hits = [System.Collections.Generic.List[object]]::new()

        foreach ($rule in $Rules) {
            foreach ($m in $rule.regex.Matches($line)) {
                $value = if ($m.Groups['v'].Success) { $m.Groups['v'].Value } else { $m.Value }
                if ($value -match $placeholder) { continue }
                $hits.Add(@{ Rule = $rule.id; Action = $rule.action; Value = $value })
            }
        }
        foreach ($m in [regex]::Matches($line, $ipPattern)) {
            foreach ($cidr in $internalCidrs) {
                if (Test-PlaybookIpInCidr -Address $m.Value -Cidr $cidr) {
                    $hits.Add(@{ Rule = 'internal-ip'; Action = $Config.secretScan.internalAction; Value = $m.Value })
                    break
                }
            }
        }

        foreach ($hit in $hits) {
            $fingerprint = Get-PlaybookShortHash -Text "$Path|$($hit.Rule)|$($hit.Value)" -Length 16
            [pscustomobject]@{
                Path        = $Path
                Line        = $i + 1
                Rule        = $hit.Rule
                Action      = $hit.Action
                Fingerprint = $fingerprint
                Preview     = Get-PlaybookRedactedValue -Value $hit.Value
                Allowlisted = $allowlist.Contains($fingerprint)
            }
        }
    }
}

#endregion

#region ---------- F6 Navigation + MkDocs config ----------

function Get-PlaybookOrderLists {
    <# Reads optional order files: one original file or folder name per line, '#' for comments. Keyed by source folder. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Inventory)
    $orders = @{}
    foreach ($item in $Inventory | Where-Object Kind -eq 'Order') {
        $names = @(Get-Content -LiteralPath $item.FullPath -Encoding utf8 |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_ -and -not $_.StartsWith('#') })
        $orders[(Get-PlaybookParentPath -Path $item.RelativePath)] = $names
    }
    return $orders
}

function New-PlaybookNavYaml {
    <#
        Builds the MkDocs 'nav' block from the page list. Folders show their original names,
        pages show their H1 title. Order: index page first, then entries listed in the folder's
        order file, then the rest alphabetically.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Pages,
        [Parameter(Mandatory)][hashtable]$OrderLists
    )

    $root = @{ Folders = @{}; Pages = [System.Collections.Generic.List[object]]::new(); SourceDir = ''; Name = '' }
    foreach ($page in $Pages) {
        $sourceSegments = $page.SourcePath.Split('/')
        $targetSegments = $page.TargetPath.Split('/')
        $node = $root
        for ($i = 0; $i -lt $targetSegments.Count - 1; $i++) {
            $key = $targetSegments[$i]
            if (-not $node.Folders.ContainsKey($key)) {
                $node.Folders[$key] = @{
                    Folders   = @{}
                    Pages     = [System.Collections.Generic.List[object]]::new()
                    SourceDir = ($sourceSegments[0..$i] -join '/')
                    Name      = $sourceSegments[$i]
                }
            }
            $node = $node.Folders[$key]
        }
        $node.Pages.Add($page)
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('nav:')

    $emit = $null
    $emit = {
        param($node, [string]$indent)
        $order = @()
        if ($OrderLists.ContainsKey($node.SourceDir)) { $order = @($OrderLists[$node.SourceDir]) }

        $entries = [System.Collections.Generic.List[object]]::new()
        foreach ($p in $node.Pages) {
            $sourceName = $p.SourcePath.Split('/')[-1]
            $isIndex = $p.TargetPath.Split('/')[-1] -eq 'index.md'
            $rank = [array]::IndexOf($order, $sourceName)
            if ($rank -lt 0) { $rank = [array]::IndexOf($order, [System.IO.Path]::GetFileNameWithoutExtension($sourceName)) }
            $entries.Add([pscustomobject]@{ Kind = 'Page'; Item = $p; Display = $p.Title; Rank = $(if ($isIndex) { -1 } elseif ($rank -ge 0) { $rank } else { [int]::MaxValue }) })
        }
        foreach ($f in $node.Folders.Values) {
            $rank = [array]::IndexOf($order, $f.Name)
            $entries.Add([pscustomobject]@{ Kind = 'Folder'; Item = $f; Display = $f.Name; Rank = $(if ($rank -ge 0) { $rank } else { [int]::MaxValue }) })
        }

        foreach ($e in $entries | Sort-Object -Property Rank, @{ Expression = { $_.Display.ToLowerInvariant() } }) {
            if ($e.Kind -eq 'Page') {
                $lines.Add("$indent- $(ConvertTo-PlaybookYamlString $e.Item.Title): $(ConvertTo-PlaybookYamlString $e.Item.TargetPath)")
            }
            else {
                $lines.Add("$indent- $(ConvertTo-PlaybookYamlString $e.Display):")
                & $emit $e.Item ($indent + '    ')
            }
        }
    }
    & $emit $root '  '
    return $lines -join "`n"
}

function New-PlaybookHomePage {
    <# Generates docs/index.md when the source has no root README/index, so the site has a landing page. #>
    param([Parameter(Mandatory)][string]$SiteName, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Pages)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# $SiteName")
    $lines.Add('')
    $lines.Add('Use search (top of the page) or browse the sections below.')
    $lines.Add('')
    $topLevel = $Pages | Group-Object { if ($_.TargetPath.Contains('/')) { $_.TargetPath.Split('/')[0] } else { '' } } | Sort-Object Name
    foreach ($group in $topLevel) {
        if ($group.Name -eq '') {
            foreach ($p in $group.Group | Sort-Object Title) { $lines.Add("- [$($p.Title)]($($p.TargetPath))") }
        }
        else {
            $first = $group.Group | Sort-Object @{ Expression = { $_.TargetPath -notlike '*/index.md' } }, TargetPath | Select-Object -First 1
            $lines.Add("- [$($first.SourcePath.Split('/')[0])]($($first.TargetPath)) ($($group.Count) playbooks)")
        }
    }
    return ($lines -join "`n") + "`n"
}

function New-PlaybookMkDocsConfig {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$NavYaml
    )
    $anchors = [string]$Config.build.validateAnchors
    return @"
site_name: $(ConvertTo-PlaybookYamlString $Config.siteName)
docs_dir: docs
site_dir: site
use_directory_urls: true
theme:
  name: material
  language: $($Config.build.language)
  font: false            # no Google Fonts calls from AVD: the site works without internet egress
  features:
    - navigation.indexes
    - navigation.top
    - search.suggest
    - search.highlight
    - content.code.copy
plugins:
  - search
markdown_extensions:
  - admonition
  - attr_list
  - tables
  - toc:
      permalink: true
  - pymdownx.details
  - pymdownx.superfences
validation:
  nav:
    omitted_files: warn
    not_found: warn
    absolute_links: warn
  links:
    not_found: warn
    absolute_links: warn
    unrecognized_links: warn
    anchors: $anchors
$NavYaml
"@
}

function Get-PlaybookWebConfig {
    return @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <system.webServer>
    <staticContent>
      <remove fileExtension=".json" />
      <mimeMap fileExtension=".json" mimeType="application/json" />
      <remove fileExtension=".woff2" />
      <mimeMap fileExtension=".woff2" mimeType="font/woff2" />
      <clientCache cacheControlMode="DisableCache" />
    </staticContent>
    <httpProtocol>
      <customHeaders>
        <remove name="X-Powered-By" />
        <add name="X-Content-Type-Options" value="nosniff" />
        <add name="X-Frame-Options" value="DENY" />
        <add name="Referrer-Policy" value="no-referrer" />
      </customHeaders>
    </httpProtocol>
    <security>
      <requestFiltering>
        <hiddenSegments>
          <add segment="_manifest.json" />
        </hiddenSegments>
      </requestFiltering>
    </security>
  </system.webServer>
</configuration>
'@
}

#endregion

#region ---------- F7 Build ----------

function Get-PlaybookContentManifest {
    <# Deterministic manifest of the docs folder (hash per file) plus one content hash for the whole release. #>
    param([Parameter(Mandatory)][string]$DocsPath, [Parameter(Mandatory)][string]$MkDocsConfigPath, [string]$GeneratorVersion)
    $files = [ordered]@{}
    foreach ($f in Get-ChildItem -LiteralPath $DocsPath -Recurse -File | Sort-Object FullName) {
        $rel = [System.IO.Path]::GetRelativePath($DocsPath, $f.FullName).Replace('\', '/')
        $files[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $configHash = (Get-FileHash -LiteralPath $MkDocsConfigPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $sortedKeys = @($files.Keys) | Sort-Object -CaseSensitive
    $material = (@($sortedKeys | ForEach-Object { "$($_):$($files[$_])" }) + "mkdocs.yml:$configHash" + "generator:$GeneratorVersion") -join "`n"
    return [ordered]@{
        schema      = 1
        contentHash = Get-PlaybookShortHash -Text $material -Length 64
        generator   = $GeneratorVersion
        configHash  = $configHash
        fileCount   = $files.Count
        files       = $files
    }
}

function Invoke-PlaybookBuild {
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)]$Context)
    $WhatIfPreference = $false   # local build output only

    $python = [string]$Config.build.python
    if (-not (Get-Command -Name $python -CommandType Application -ErrorAction SilentlyContinue)) {
        Add-PlaybookIssue -Context $Context -Level Error -Stage 'Build' -Code 'PythonMissing' -Message "Python executable '$python' not found on the agent."
        return
    }
    $versionOutput = & $python -m mkdocs --version 2>&1
    if ($LASTEXITCODE -ne 0) {
        Add-PlaybookIssue -Context $Context -Level Error -Stage 'Build' -Code 'GeneratorMissing' -Message "MkDocs not available via '$python -m mkdocs'. Install requirements.txt on the agent."
        return
    }
    $generatorVersion = ([string]($versionOutput | Select-Object -First 1)).Trim()

    $output = & $python -m mkdocs build --strict --clean --config-file $Context.Paths.MkDocsConfig 2>&1
    $exit = $LASTEXITCODE
    foreach ($line in $output) {
        $text = [string]$line
        if ($text -match '^(WARNING|ERROR)\s*-\s*(?<msg>.+)$') {
            Add-PlaybookIssue -Context $Context -Level Error -Stage 'Build' -Code 'StrictBuild' -Message $Matches['msg'].Trim()
        }
    }
    if ($exit -ne 0) {
        if ($Context.Errors.Count -eq 0) {
            Add-PlaybookIssue -Context $Context -Level Error -Stage 'Build' -Code 'BuildFailed' -Message "mkdocs build exited with code $exit."
        }
        return
    }

    $manifest = Get-PlaybookContentManifest -DocsPath $Context.Paths.Docs -MkDocsConfigPath $Context.Paths.MkDocsConfig -GeneratorVersion $generatorVersion
    if ($Config.search.enabled) { $manifest['searchIndex'] = Get-PlaybookSearchIndexName -Config $Config -ContentHash $manifest.contentHash }
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Context.Paths.Site $script:ManifestFileName) -Encoding utf8NoBOM
    $Context.Manifest = $manifest

    if (Test-Path -LiteralPath $Context.Paths.Zip) { Remove-Item -LiteralPath $Context.Paths.Zip -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($Context.Paths.Site, $Context.Paths.Zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    $Context.Build = [ordered]@{
        Generator = $generatorVersion
        ZipBytes  = (Get-Item -LiteralPath $Context.Paths.Zip).Length
        SiteFiles = @(Get-ChildItem -LiteralPath $Context.Paths.Site -Recurse -File).Count
    }
}

#endregion

#region ---------- F8 Diff ----------

function Compare-PlaybookManifest {
    param([Parameter(Mandatory)]$Current, $Deployed)
    $currentFiles = $Current.files
    $deployedFiles = if ($Deployed -and $Deployed.ContainsKey('files')) { $Deployed.files } else { @{} }

    $added = [System.Collections.Generic.List[string]]::new()
    $changed = [System.Collections.Generic.List[string]]::new()
    $removed = [System.Collections.Generic.List[string]]::new()
    $unchanged = 0
    foreach ($key in $currentFiles.Keys) {
        if (-not $deployedFiles.ContainsKey($key)) { $added.Add($key) }
        elseif ($deployedFiles[$key] -ne $currentFiles[$key]) { $changed.Add($key) }
        else { $unchanged++ }
    }
    foreach ($key in $deployedFiles.Keys) { if (-not $currentFiles.Contains($key)) { $removed.Add($key) } }

    return [pscustomobject]@{
        FirstDeployment = ($null -eq $Deployed)
        DeployedHash    = if ($Deployed) { $Deployed.contentHash } else { $null }
        CurrentHash     = $Current.contentHash
        DeployedIndex   = if ($Deployed -and $Deployed.Contains('searchIndex')) { $Deployed.searchIndex } else { $null }
        NoChanges       = ($Deployed -and $Deployed.contentHash -eq $Current.contentHash -and
                           [string]$(if ($Deployed.Contains('searchIndex')) { $Deployed.searchIndex }) -eq [string]$(if ($Current.Contains('searchIndex')) { $Current.searchIndex }))
        Added           = $added.ToArray()
        Changed         = $changed.ToArray()
        Removed         = $removed.ToArray()
        Unchanged       = $unchanged
    }
}

#endregion

#region ---------- F9 Preflight ----------

function Get-PlaybookPipelinePrincipalId {
    <# Object ID of the service principal the Azure context runs as (the pipeline's workload identity), or $null. #>
    $account = (Get-AzContext).Account
    if ($account.Type -ne 'ServicePrincipal') { return $null }
    $filter = [System.Uri]::EscapeDataString("appId eq '$($account.Id)'")
    $r = Invoke-AzRestMethod -Method GET -ResourceId $script:GraphResource -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=$filter&`$select=id"
    if ($r.StatusCode -ge 400) { return $null }
    return (@(Get-PlaybookValue ($r.Content | ConvertFrom-Json -AsHashtable) 'value') | Select-Object -First 1).id
}

function Test-PlaybookPreflight {
    <# Read-only checks that the access controls are in place. Every failed check is an error. #>
    param([Parameter(Mandatory)][hashtable]$Config)
    $azure = $Config.azure
    $checks = [System.Collections.Generic.List[object]]::new()
    $add = { param($name, [bool]$pass, $detail) $checks.Add([pscustomobject]@{ Check = $name; Passed = $pass; Detail = $detail }) }

    $context = Get-AzContext
    & $add 'Azure context is the SOC subscription' ($context.Subscription.Id -eq $azure.subscriptionId) "Context: $($context.Subscription.Id)"
    & $add 'Azure context is the company tenant' ($context.Tenant.Id -eq $azure.tenantId) "Context: $($context.Tenant.Id)"

    $sitePath = Get-PlaybookSitePath -Azure $azure
    $site = Invoke-PlaybookArmGet -Path $sitePath -AllowNotFound
    if ($null -eq $site) {
        & $add 'Web app exists in the SOC resource group' $false $sitePath
        return $checks.ToArray()
    }
    & $add 'Web app exists in the SOC resource group' $true (Get-PlaybookValue $site 'id')
    $httpsOnly = [bool](Get-PlaybookValue $site 'properties.httpsOnly')
    & $add 'HTTPS only' $httpsOnly "httpsOnly=$httpsOnly"

    if ($azure.requirePrivateEndpoint) {
        $publicAccess = Get-PlaybookValue $site 'properties.publicNetworkAccess'
        & $add 'Public network access disabled' ($publicAccess -eq 'Disabled') "publicNetworkAccess=$publicAccess"
        $pe = Invoke-PlaybookArmGet -Path "$sitePath/privateEndpointConnections"
        $approved = @(@(Get-PlaybookValue $pe 'value') | Where-Object {
                (Get-PlaybookValue $_ 'properties.privateLinkServiceConnectionState.status') -eq 'Approved'
            })
        & $add 'Approved private endpoint' ($approved.Count -ge 1) "$($approved.Count) approved connection(s)"
    }

    $slot = Invoke-PlaybookArmGet -Path (Get-PlaybookSitePath -Azure $azure -Slot $azure.slot) -AllowNotFound
    & $add "Staging slot '$($azure.slot)' exists" ($null -ne $slot) ''

    $web = Invoke-PlaybookArmGet -Path "$sitePath/config/web"
    $ftps = Get-PlaybookValue $web 'properties.ftpsState'
    & $add 'FTP disabled' ($ftps -eq 'Disabled') "ftpsState=$ftps"

    foreach ($target in @('production', $azure.slot)) {
        $base = Get-PlaybookSitePath -Azure $azure -Slot $target
        foreach ($kind in 'scm', 'ftp') {
            $policy = Invoke-PlaybookArmGet -Path "$base/basicPublishingCredentialsPolicies/$kind" -AllowNotFound
            $allowed = if ($policy) { [bool](Get-PlaybookValue $policy 'properties.allow') } else { $true }
            & $add "Basic-auth publishing off ($kind, $target)" (-not $allowed) "allow=$allowed"
        }

        $auth = Invoke-PlaybookArmGet -Path "$base/config/authsettingsV2" -AllowNotFound
        $platformOn = [bool](Get-PlaybookValue $auth 'properties.platform.enabled')
        & $add "Easy Auth enabled ($target)" $platformOn ''
        if ($platformOn) {
            $requireAuth = [bool](Get-PlaybookValue $auth 'properties.globalValidation.requireAuthentication')
            $action = Get-PlaybookValue $auth 'properties.globalValidation.unauthenticatedClientAction'
            & $add "Authentication required ($target)" ($requireAuth -and $action -in 'RedirectToLoginPage', 'Return401') "requireAuthentication=$requireAuth, action=$action"
            $aadEnabled = [bool](Get-PlaybookValue $auth 'properties.identityProviders.azureActiveDirectory.enabled')
            $clientId = Get-PlaybookValue $auth 'properties.identityProviders.azureActiveDirectory.registration.clientId'
            $issuer = [string](Get-PlaybookValue $auth 'properties.identityProviders.azureActiveDirectory.registration.openIdIssuer')
            & $add "Entra provider uses the configured app ($target)" ($aadEnabled -and $clientId -eq $azure.clientId) "clientId=$clientId"
            & $add "Entra issuer is single-tenant ($target)" ($issuer -match [regex]::Escape($azure.tenantId) -and $issuer -notmatch '/(common|organizations|consumers)(/|$)') "issuer=$issuer"
        }
    }

    if ($azure.checkEntraAssignment) {
        $filter = [System.Uri]::EscapeDataString("appId eq '$($azure.clientId)'")
        $spResponse = Invoke-AzRestMethod -Method GET -ResourceId $script:GraphResource `
            -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=$filter&`$select=id,appRoleAssignmentRequired"
        if ($spResponse.StatusCode -ge 400) {
            & $add 'Entra app readable via Graph' $false "HTTP $($spResponse.StatusCode). The pipeline identity needs Application.Read.All, or set azure.checkEntraAssignment=false."
        }
        else {
            $sp = @(Get-PlaybookValue ($spResponse.Content | ConvertFrom-Json -AsHashtable) 'value') | Select-Object -First 1
            & $add 'Enterprise app exists' ($null -ne $sp) ''
            if ($sp) {
                & $add 'Assignment required on the enterprise app' ([bool]$sp.appRoleAssignmentRequired) "appRoleAssignmentRequired=$($sp.appRoleAssignmentRequired)"
                $assigned = Invoke-AzRestMethod -Method GET -ResourceId $script:GraphResource `
                    -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($sp.id)/appRoleAssignedTo?`$select=principalId,principalType&`$top=999"
                if ($assigned.StatusCode -ge 400) { throw "Reading app role assignments returned HTTP $($assigned.StatusCode)." }
                $principals = @(Get-PlaybookValue ($assigned.Content | ConvertFrom-Json -AsHashtable) 'value')
                $unexpected = @($principals | Where-Object { $_['principalId'] -notin @($azure.allowedPrincipalIds) })
                & $add 'Only approved principals assigned' ($principals.Count -ge 1 -and $unexpected.Count -eq 0) "$($principals.Count) assigned, $($unexpected.Count) not in allowedPrincipalIds"
                if ($Config.ContainsKey('evaluation') -and $Config.evaluation.agentEndpoint) {
                    # F9b calls the agent API with the pipeline's own token, so the pipeline identity needs an app role assignment.
                    $pipelineId = Get-PlaybookPipelinePrincipalId
                    $isAssigned = $pipelineId -and @($principals | Where-Object { $_['principalId'] -eq $pipelineId }).Count -gt 0
                    & $add 'Pipeline identity assigned to the app (agent evaluation)' $isAssigned "principalId=$pipelineId"
                }
            }
        }
    }

    if ($Config.ContainsKey('agent') -and $Config.agent.appName) {
        $agentAzure = Get-PlaybookAgentAzure -Config $Config
        $agentPath = Get-PlaybookSitePath -Azure $agentAzure
        $agentSite = Invoke-PlaybookArmGet -Path $agentPath -AllowNotFound
        & $add 'Agent app exists in the SOC resource group' ($null -ne $agentSite) $agentPath
        if ($agentSite) {
            $agentHttps = [bool](Get-PlaybookValue $agentSite 'properties.httpsOnly')
            & $add 'Agent app HTTPS only' $agentHttps "httpsOnly=$agentHttps"
            $agentAuth = Invoke-PlaybookArmGet -Path "$agentPath/config/authsettingsV2" -AllowNotFound
            $agentAuthOn = [bool](Get-PlaybookValue $agentAuth 'properties.platform.enabled') -and
                [bool](Get-PlaybookValue $agentAuth 'properties.globalValidation.requireAuthentication')
            $agentClientId = Get-PlaybookValue $agentAuth 'properties.identityProviders.azureActiveDirectory.registration.clientId'
            & $add 'Agent app requires authentication with the site''s Entra app' ($agentAuthOn -and $agentClientId -eq $azure.clientId) "required=$agentAuthOn, clientId=$agentClientId"
            $identity = [string](Get-PlaybookValue $agentSite 'identity.type')
            & $add 'Agent app has a system-assigned managed identity' ($identity -match 'SystemAssigned') "identity=$identity"
            $slotNames = Invoke-PlaybookArmGet -Path "$agentPath/config/slotConfigNames" -AllowNotFound
            $sticky = @(Get-PlaybookValue $slotNames 'properties.appSettingNames') -contains $script:AgentIndexSetting
            & $add "$($script:AgentIndexSetting) is a slot setting on the agent app" $sticky ''
        }
    }

    if ($Config.ContainsKey('search') -and $Config.search.enabled) {
        foreach ($c in Test-PlaybookSearchAndModelPreflight -Config $Config) { $checks.Add($c) }
    }

    return $checks.ToArray()
}

#endregion

#region ---------- F9 Search and model checks ----------

function ConvertTo-PlaybookEndpointKey {
    <# Scheme and host, lower case, for comparing endpoints that differ only in case or a trailing slash. #>
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $uri = $null
    if ([System.Uri]::TryCreate($Url.Trim(), [System.UriKind]::Absolute, [ref]$uri)) { return "$($uri.Scheme)://$($uri.Host)".ToLowerInvariant() }
    return $Url.Trim().TrimEnd('/').ToLowerInvariant()
}

function Get-PlaybookResourceGroupPath {
    param([Parameter(Mandatory)][hashtable]$Azure)
    return "/subscriptions/$($Azure.subscriptionId)/resourceGroups/$($Azure.resourceGroup)"
}

function Find-PlaybookAzureResource {
    <#
        Lists resources of one type in the resource group and returns the one whose endpoint matches -Endpoint.
        -EndpointOf maps a resource to its endpoint URL.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Azure,
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][string]$Endpoint,
        [Parameter(Mandatory)][scriptblock]$EndpointOf
    )
    $list = Invoke-PlaybookArmGet -Path "$(Get-PlaybookResourceGroupPath -Azure $Azure)/providers/$Type" -ApiVersion $ApiVersion
    $wanted = ConvertTo-PlaybookEndpointKey $Endpoint
    foreach ($resource in @(Get-PlaybookValue $list 'value')) {
        if ((ConvertTo-PlaybookEndpointKey (& $EndpointOf $resource)) -eq $wanted) { return $resource }
    }
    return $null
}

function Test-PlaybookServiceNetwork {
    <# Public access, local (key) authentication and private endpoint checks shared by AI Search and Azure OpenAI. #>
    param([Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)]$Resource)
    $publicAccess = [string](Get-PlaybookValue $Resource 'properties.publicNetworkAccess')
    $localAuthOff = [bool](Get-PlaybookValue $Resource 'properties.disableLocalAuth')
    $approved = @(@(Get-PlaybookValue $Resource 'properties.privateEndpointConnections') | Where-Object {
            (Get-PlaybookValue $_ 'properties.privateLinkServiceConnectionState.status') -eq 'Approved'
        })
    @(
        [pscustomobject]@{ Check = "$($Label): public network access disabled"; Passed = ($publicAccess -ieq 'Disabled'); Detail = "publicNetworkAccess=$publicAccess" }
        [pscustomobject]@{ Check = "$($Label): key authentication disabled"; Passed = $localAuthOff; Detail = "disableLocalAuth=$localAuthOff" }
        [pscustomobject]@{ Check = "$($Label): approved private endpoint"; Passed = ($approved.Count -ge 1); Detail = "$($approved.Count) approved connection(s)" }
    )
}

function Test-PlaybookRoleAssignment {
    <# True if the principal holds the role definition at the resource scope or a parent scope (resource group, subscription). #>
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$RoleDefinitionId)
    $filter = [System.Uri]::EscapeDataString("principalId eq '$PrincipalId'")
    $result = Invoke-PlaybookArmGet -Path "$Scope/providers/Microsoft.Authorization/roleAssignments" -ApiVersion '2022-04-01' -Query "`$filter=$filter"
    foreach ($assignment in @(Get-PlaybookValue $result 'value')) {
        $role = [string](Get-PlaybookValue $assignment 'properties.roleDefinitionId')
        $assignedScope = [string](Get-PlaybookValue $assignment 'properties.scope')
        $atOrAbove = $assignedScope -eq '/' -or $Scope.StartsWith($assignedScope.TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)
        if ($role.EndsWith("/$RoleDefinitionId", [System.StringComparison]::OrdinalIgnoreCase) -and $atOrAbove -and
            (Get-PlaybookValue $assignment 'properties.principalId') -eq $PrincipalId) { return $true }
    }
    return $false
}

function Test-PlaybookSearchAndModelPreflight {
    <#
        F9 checks 15-26: the AI Search service and Azure OpenAI account behind the configured endpoints are
        private and keyless, the embedding deployment matches, and the agent uses the same services with
        the data-plane roles it needs.
    #>
    param([Parameter(Mandatory)][hashtable]$Config)
    $azure = $Config.azure
    $openai = $Config.openai
    $checks = [System.Collections.Generic.List[object]]::new()
    $add = { param($name, [bool]$pass, $detail) $checks.Add([pscustomobject]@{ Check = $name; Passed = $pass; Detail = $detail }) }

    $search = Find-PlaybookAzureResource -Azure $azure -Type 'Microsoft.Search/searchServices' -ApiVersion '2023-11-01' `
        -Endpoint $Config.search.endpoint -EndpointOf { param($r) "https://$($r.name).search.windows.net" }
    & $add 'Search service for search.endpoint exists in the resource group' ($null -ne $search) $Config.search.endpoint
    if ($search) { foreach ($c in Test-PlaybookServiceNetwork -Label 'Search' -Resource $search) { $checks.Add($c) } }

    $account = Find-PlaybookAzureResource -Azure $azure -Type 'Microsoft.CognitiveServices/accounts' -ApiVersion '2024-10-01' `
        -Endpoint $openai.endpoint -EndpointOf {
            param($r)
            $endpoint = Get-PlaybookValue $r 'properties.endpoint'
            if ($endpoint) { $endpoint } else { "https://$(Get-PlaybookValue $r 'properties.customSubDomainName').openai.azure.com" }
        }
    & $add 'Azure OpenAI account for openai.endpoint exists in the resource group' ($null -ne $account) $openai.endpoint
    $deploymentPath = $null
    if ($account) {
        $location = ([string]$account.location).Replace(' ', '').ToLowerInvariant()
        & $add 'Azure OpenAI account is in openai.location' ($location -eq ([string]$openai.location).ToLowerInvariant()) "location=$location"
        foreach ($c in Test-PlaybookServiceNetwork -Label 'Azure OpenAI' -Resource $account) { $checks.Add($c) }
        $deploymentPath = "$($account.id)/deployments"
        $embedding = Invoke-PlaybookArmGet -Path "$deploymentPath/$($openai.embeddingDeployment)" -ApiVersion '2024-10-01' -AllowNotFound
        $model = [string](Get-PlaybookValue $embedding 'properties.model.name')
        & $add 'Embedding deployment runs openai.embeddingModel' ($null -ne $embedding -and $model -eq $openai.embeddingModel) `
            "deployment=$($openai.embeddingDeployment), model=$(if ($embedding) { $model } else { '(not found)' })"
    }

    if (-not ($Config.ContainsKey('agent') -and $Config.agent.appName)) { return $checks.ToArray() }

    $agentAzure = Get-PlaybookAgentAzure -Config $Config
    $agentSite = Invoke-PlaybookArmGet -Path (Get-PlaybookSitePath -Azure $agentAzure) -AllowNotFound
    if (-not $agentSite) { return $checks.ToArray() }   # check 12 already reports the missing app
    $settings = Get-PlaybookAppSettings -Azure $agentAzure
    $setting = { param($name) if ($settings.ContainsKey("Agent__$name")) { [string]$settings["Agent__$name"] } else { '' } }
    $dimensions = & $setting 'EmbeddingDimensions'
    if (-not $dimensions) { $dimensions = '1536' }
    $mismatches = @(
        if ((ConvertTo-PlaybookEndpointKey (& $setting 'SearchEndpoint')) -ne (ConvertTo-PlaybookEndpointKey $Config.search.endpoint)) { 'SearchEndpoint' }
        if ((ConvertTo-PlaybookEndpointKey (& $setting 'OpenAIEndpoint')) -ne (ConvertTo-PlaybookEndpointKey $openai.endpoint)) { 'OpenAIEndpoint' }
        if ((& $setting 'EmbeddingDeployment') -ne $openai.embeddingDeployment) { 'EmbeddingDeployment' }
        if ($dimensions -ne [string]$openai.dimensions) { 'EmbeddingDimensions' }
    )
    & $add 'Agent uses the pipeline''s search service and embedding deployment' ($mismatches.Count -eq 0) `
        $(if ($mismatches.Count) { "Different from the pipeline: $($mismatches -join ', ')" } else { '' })

    if ($deploymentPath) {
        $chatName = & $setting 'ChatDeployment'
        $chat = if ($chatName) { Invoke-PlaybookArmGet -Path "$deploymentPath/$chatName" -ApiVersion '2024-10-01' -AllowNotFound } else { $null }
        & $add 'Agent''s chat deployment exists' ($null -ne $chat) "deployment=$chatName"
    }

    $principalId = [string](Get-PlaybookValue $agentSite 'identity.principalId')
    if ($principalId) {
        if ($search) {
            & $add 'Agent identity has Search Index Data Reader on the search service' `
                (Test-PlaybookRoleAssignment -Scope $search.id -PrincipalId $principalId -RoleDefinitionId $script:RoleSearchIndexDataReader) "principalId=$principalId"
        }
        if ($account) {
            & $add 'Agent identity has Cognitive Services OpenAI User on the Azure OpenAI account' `
                (Test-PlaybookRoleAssignment -Scope $account.id -PrincipalId $principalId -RoleDefinitionId $script:RoleCognitiveServicesOpenAIUser) "principalId=$principalId"
        }
    }
    return $checks.ToArray()
}

#endregion

#region ---------- F9a Index ----------

function Get-PlaybookFrontMatterValues {
    <#
        Reads the page metadata the index needs (id, category, severity, attack.techniques) from YAML front matter.
        Line-based on purpose: the playbook front matter is flat, and the module has no YAML dependency.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $values = @{ id = $null; category = $null; severity = $null; techniques = @() }
    $m = [regex]::Match($Text, '\A---\n(?<fm>.*?)\n---[ \t]*(?:\n|\z)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $m.Success) { return $values }
    foreach ($line in $m.Groups['fm'].Value.Split("`n")) {
        if ($line -match '^(?<k>id|category|severity):\s*["'']?(?<v>[^"'']*?)["'']?\s*$') { $values[$Matches['k']] = $Matches['v'] }
        elseif ($line -match '^\s+techniques:\s*\[(?<v>[^\]]*)\]\s*$') {
            $values.techniques = @($Matches['v'].Split(',') | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
        }
    }
    return $values
}

function ConvertTo-PlaybookAnchor {
    <# Heading ID as Python-Markdown's toc extension (used by MkDocs) generates it, so citations link to the right section. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Heading)
    $text = $Heading -replace '!?\[([^\]]*)\]\([^)]*\)', '$1'      # links and images: keep the text
    $text = $text -replace '<[^>]+>', '' -replace '[`*]', ''          # inline HTML, code and emphasis markers
    $text = $text.Normalize([System.Text.NormalizationForm]::FormKD)
    $text = -join ($text.ToCharArray() | Where-Object { [int]$_ -lt 128 })
    $text = ($text -replace '[^A-Za-z0-9_\s-]', '').Trim().ToLowerInvariant()
    return ($text -replace '[-\s]+', '-')
}

function Get-PlaybookPageUrl {
    <# Site URL of a page relative to the site root, for use_directory_urls: true. #>
    param([Parameter(Mandatory)][string]$TargetPath)
    if ($TargetPath -eq 'index.md') { return '' }
    if ($TargetPath.EndsWith('/index.md')) { return $TargetPath.Substring(0, $TargetPath.Length - 'index.md'.Length) }
    return $TargetPath.Substring(0, $TargetPath.Length - 3) + '/'
}

function Split-PlaybookBlocks {
    <# Splits section lines into paragraph blocks at blank lines; a fenced code block is never split. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    $mask = Get-PlaybookFenceMask -Lines $Lines
    $blocks = [System.Collections.Generic.List[string]]::new()
    $current = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if (-not $mask[$i] -and $Lines[$i].Trim() -eq '') {
            if ($current.Count -gt 0) { $blocks.Add(($current -join "`n")); $current.Clear() }
        }
        else { $current.Add($Lines[$i]) }
    }
    if ($current.Count -gt 0) { $blocks.Add(($current -join "`n")) }
    return $blocks.ToArray()
}

function ConvertTo-PlaybookChunks {
    <#
        Splits one normalized page into heading-sized chunks for the search index.
        - Sections start at headings of level 2 to HeadingDepth (outside code fences). Text between the H1 and the
          first section becomes an overview chunk headed by the page title.
        - Sections longer than MaxChars are split at paragraph boundaries; each continuation repeats the previous
          paragraph when it is no longer than OverlapChars. A single paragraph longer than MaxChars is cut at lines.
        - Sections with no text under the heading are skipped.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][string]$Title,
        [int]$MaxChars = 2000,
        [int]$OverlapChars = 300,
        [ValidateRange(2, 6)][int]$HeadingDepth = 3
    )
    $meta = Get-PlaybookFrontMatterValues -Text $Text
    $body = [regex]::Replace($Text, '\A---\n.*?\n---[ \t]*(?:\n|\z)', '', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    $lines = $body.Split("`n")
    $mask = Get-PlaybookFenceMask -Lines $lines
    $url = Get-PlaybookPageUrl -TargetPath $TargetPath

    # Walk headings: track the IDs MkDocs will assign (duplicates get _1, _2, ...) and cut sections.
    $usedIds = @{}
    $newId = {
        param([string]$heading)
        $id = ConvertTo-PlaybookAnchor -Heading $heading
        if ($usedIds.ContainsKey($id)) {
            $n = 1
            while ($usedIds.ContainsKey("$($id)_$n")) { $n++ }
            $id = "$($id)_$n"
        }
        $usedIds[$id] = $true
        return $id
    }
    $sections = [System.Collections.Generic.List[object]]::new()
    $current = @{ Heading = $Title; Path = @($Title); Anchor = ''; Lines = [System.Collections.Generic.List[string]]::new() }
    $parents = @{}
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $h = if ($mask[$i]) { $null } else { [regex]::Match($lines[$i], '^\s{0,3}(?<hashes>#{1,6})\s+(?<t>.+?)\s*#*\s*$') }
        if ($h -and $h.Success) {
            $level = $h.Groups['hashes'].Value.Length
            $heading = $h.Groups['t'].Value
            $anchor = & $newId $heading
            if ($level -eq 1) { continue }     # the page title; its text is carried in every chunk's title field
            if ($level -le $HeadingDepth) {
                $sections.Add($current)
                $parents[$level] = $heading
                foreach ($deeper in @($parents.Keys | Where-Object { $_ -gt $level })) { $parents.Remove($deeper) }
                $path = @(2..$level | Where-Object { $parents.ContainsKey($_) } | ForEach-Object { $parents[$_] })
                $current = @{ Heading = $heading; Path = $path; Anchor = $anchor; Lines = [System.Collections.Generic.List[string]]::new() }
                continue
            }
        }
        $current.Lines.Add($lines[$i])
    }
    $sections.Add($current)

    $ordinal = 0
    foreach ($section in $sections) {
        $blocks = @(Split-PlaybookBlocks -Lines $section.Lines.ToArray())
        if ($blocks.Count -eq 0) { continue }

        # Cut blocks longer than MaxChars at line boundaries (a single line longer than that is kept whole).
        $pieces = [System.Collections.Generic.List[string]]::new()
        foreach ($block in $blocks) {
            if ($block.Length -le $MaxChars) { $pieces.Add($block); continue }
            $buffer = [System.Text.StringBuilder]::new()
            foreach ($line in $block.Split("`n")) {
                if ($buffer.Length -gt 0 -and $buffer.Length + 1 + $line.Length -gt $MaxChars) { $pieces.Add($buffer.ToString()); [void]$buffer.Clear() }
                if ($buffer.Length -gt 0) { [void]$buffer.Append("`n") }
                [void]$buffer.Append($line)
            }
            if ($buffer.Length -gt 0) { $pieces.Add($buffer.ToString()) }
        }

        # Pack pieces into chunks.
        $chunkTexts = [System.Collections.Generic.List[string]]::new()
        $chunk = [System.Collections.Generic.List[string]]::new()
        $length = 0
        $previous = $null
        foreach ($piece in $pieces) {
            if ($chunk.Count -gt 0 -and $length + 2 + $piece.Length -gt $MaxChars) {
                $chunkTexts.Add(($chunk -join "`n`n"))
                $chunk.Clear(); $length = 0
                if ($previous -and $previous.Length -le $OverlapChars -and $previous.Length + 2 + $piece.Length -le $MaxChars) {
                    $chunk.Add($previous); $length = $previous.Length
                }
            }
            if ($chunk.Count -gt 0) { $length += 2 }
            $chunk.Add($piece); $length += $piece.Length
            $previous = $piece
        }
        if ($chunk.Count -gt 0) { $chunkTexts.Add(($chunk -join "`n`n")) }

        $part = 0
        foreach ($content in $chunkTexts) {
            $part++
            $ordinal++
            [pscustomobject]@{
                Page        = $TargetPath
                Url         = $url
                Anchor      = $section.Anchor
                Title       = $Title
                Heading     = $section.Heading
                HeadingPath = ($section.Path -join ' > ')
                Part        = $part
                Ordinal     = $ordinal
                Content     = $content
                PlaybookId  = $meta.id
                Category    = $meta.category
                Severity    = $meta.severity
                Techniques  = @($meta.techniques)
            }
        }
    }
}

function Get-PlaybookSearchFingerprint {
    <# Everything besides the content that changes the index: schema version, embedding model and chunk settings. #>
    param([Parameter(Mandatory)][hashtable]$Config)
    $c = $Config.search.chunk
    return "schema=$($script:SearchSchemaVersion);model=$($Config.openai.embeddingModel);dimensions=$($Config.openai.dimensions);" +
        "maxChars=$($c.maxChars);overlapChars=$($c.overlapChars);headingDepth=$($c.headingDepth)"
}

function Get-PlaybookSearchIndexName {
    <# One index per release: the same content and settings always map to the same name. #>
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$ContentHash)
    $hash = Get-PlaybookShortHash -Text "$ContentHash|$(Get-PlaybookSearchFingerprint -Config $Config)" -Length 12
    return "$($Config.search.indexPrefix)-$hash"
}

function Get-PlaybookSearchChunks {
    <# Chunks every published page and adds the index document fields (id, embedding text, chunk hash). #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Pages, [Parameter(Mandatory)][hashtable]$Config)
    $c = $Config.search.chunk
    foreach ($page in $Pages | Sort-Object TargetPath) {
        foreach ($chunk in ConvertTo-PlaybookChunks -Text $page.Text -TargetPath $page.TargetPath -Title $page.Title `
                -MaxChars $c.maxChars -OverlapChars $c.overlapChars -HeadingDepth $c.headingDepth) {
            $embedText = "$($chunk.Title)`n$($chunk.HeadingPath)`n`n$($chunk.Content)"
            $chunk | Add-Member -NotePropertyName Id -NotePropertyValue (Get-PlaybookShortHash -Text "$($chunk.Page)#$($chunk.Ordinal)" -Length 32)
            $chunk | Add-Member -NotePropertyName EmbedText -NotePropertyValue $embedText
            $chunk | Add-Member -NotePropertyName ChunkHash -NotePropertyValue (Get-PlaybookShortHash -Text "$($Config.openai.embeddingModel)|$($Config.openai.dimensions)|$embedText" -Length 64)
            $chunk
        }
    }
}

function New-PlaybookSearchIndexDefinition {
    <# Azure AI Search index schema (REST API 2024-07-01). Vectors are retrievable so the next release can reuse them. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$Dimensions)
    $field = {
        param($name, $type, [switch]$Key, [switch]$Searchable, [switch]$Filterable, [switch]$Facetable, [string]$Analyzer)
        $f = [ordered]@{ name = $name; type = $type; key = [bool]$Key; searchable = [bool]$Searchable; filterable = [bool]($Filterable -or $Key)
            sortable = $false; facetable = [bool]$Facetable; retrievable = $true }
        if ($Analyzer) { $f.analyzer = $Analyzer }
        $f
    }
    return [ordered]@{
        name         = $Name
        fields       = @(
            & $field 'id' 'Edm.String' -Key
            & $field 'page' 'Edm.String' -Filterable
            & $field 'url' 'Edm.String'
            & $field 'anchor' 'Edm.String'
            & $field 'title' 'Edm.String' -Searchable -Analyzer 'en.microsoft'
            & $field 'heading' 'Edm.String' -Searchable -Analyzer 'en.microsoft'
            & $field 'headingPath' 'Edm.String' -Searchable -Analyzer 'en.microsoft'
            & $field 'part' 'Edm.Int32' -Filterable
            & $field 'content' 'Edm.String' -Searchable -Analyzer 'en.microsoft'
            & $field 'playbookId' 'Edm.String' -Filterable
            & $field 'category' 'Edm.String' -Filterable -Facetable
            & $field 'severity' 'Edm.String' -Filterable -Facetable
            & $field 'attackTechniques' 'Collection(Edm.String)' -Filterable -Facetable
            & $field 'chunkHash' 'Edm.String' -Filterable
            [ordered]@{ name = 'contentVector'; type = 'Collection(Edm.Single)'; searchable = $true; retrievable = $true; stored = $true
                dimensions = $Dimensions; vectorSearchProfile = 'default' }
        )
        vectorSearch = [ordered]@{
            algorithms = @([ordered]@{ name = 'hnsw'; kind = 'hnsw'; hnswParameters = [ordered]@{ metric = 'cosine'; m = 4; efConstruction = 400; efSearch = 500 } })
            profiles   = @([ordered]@{ name = 'default'; algorithm = 'hnsw' })
        }
    }
}

function Invoke-PlaybookServiceRequest {
    <#
        Calls Azure AI Search or Azure OpenAI with an Entra token (key authentication is disabled on both).
        Retries 429 and 503 responses, honouring Retry-After. Returns @{ StatusCode; Body } with Body parsed from JSON.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT', 'POST', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$TokenResource,
        $Body,
        [int]$MaxAttempts = 5
    )
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 20 -Compress } else { $null }
    for ($attempt = 1; ; $attempt++) {
        $headers = @{ Authorization = "Bearer $(Get-PlaybookAccessToken -ResourceUrl $TokenResource)" }
        $params = @{ Method = $Method; Uri = $Uri; Headers = $headers; SkipHttpErrorCheck = $true; ErrorAction = 'Stop' }
        if ($json) { $params.Body = [System.Text.Encoding]::UTF8.GetBytes($json); $params.ContentType = 'application/json' }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $response = Invoke-WebRequest @params
        $clock.Stop()
        $status = [int]$response.StatusCode
        if ($status -in 429, 503 -and $attempt -lt $MaxAttempts) {
            $retryAfter = [string]($response.Headers['Retry-After'] | Select-Object -First 1)
            $seconds = if ($retryAfter -match '^\d+$') { [Math]::Min([int]$retryAfter, 60) } else { [Math]::Pow(2, $attempt) }
            Start-Sleep -Seconds $seconds
            continue
        }
        $parsed = if ($response.Content) { try { $response.Content | ConvertFrom-Json -Depth 30 -AsHashtable } catch { $null } } else { $null }
        return [pscustomobject]@{ StatusCode = $status; Body = $parsed; Milliseconds = [int]$clock.ElapsedMilliseconds }
    }
}

function Invoke-PlaybookSearchRequest {
    param(
        [Parameter(Mandatory)][hashtable]$Search,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        $Body,
        [int[]]$Allow = @()
    )
    $uri = "$($Search.endpoint.TrimEnd('/'))$Path$(if ($Path.Contains('?')) { '&' } else { '?' })api-version=$($Search.apiVersion)"
    $r = Invoke-PlaybookServiceRequest -Method $Method -Uri $uri -TokenResource $script:SearchResource -Body $Body
    if ($r.StatusCode -ge 400 -and $r.StatusCode -notin $Allow) {
        $detail = if ($r.Body -and $r.Body.error) { $r.Body.error.message } else { '' }
        throw "Search $Method $Path returned HTTP $($r.StatusCode). $detail"
    }
    return $r
}

function Invoke-PlaybookEmbedding {
    <# Embeds a batch of texts with the Azure OpenAI deployment. Returns one float array per input, in input order. #>
    param([Parameter(Mandatory)][hashtable]$OpenAI, [Parameter(Mandatory)][string[]]$Inputs)
    $uri = "$($OpenAI.endpoint.TrimEnd('/'))/openai/deployments/$($OpenAI.embeddingDeployment)/embeddings?api-version=$($OpenAI.apiVersion)"
    $body = [ordered]@{ input = $Inputs }
    if ($OpenAI.embeddingModel -ne 'text-embedding-ada-002') { $body.dimensions = [int]$OpenAI.dimensions }
    $r = Invoke-PlaybookServiceRequest -Method POST -Uri $uri -TokenResource $script:CognitiveResource -Body $body
    if ($r.StatusCode -ge 400) {
        $detail = if ($r.Body -and $r.Body.error) { $r.Body.error.message } else { '' }
        throw "Embedding request returned HTTP $($r.StatusCode). $detail"
    }
    $vectors = @($r.Body.data | Sort-Object { [int]$_.index } | ForEach-Object { , [double[]]$_.embedding })
    if ($vectors.Count -ne $Inputs.Count) { throw "Embedding response has $($vectors.Count) vectors for $($Inputs.Count) inputs." }
    return , $vectors
}

function Get-PlaybookCachedVectors {
    <# Reads vectors for known chunk hashes from an existing index, so unchanged chunks are not embedded again. #>
    param([Parameter(Mandatory)][hashtable]$Search, [Parameter(Mandatory)][string]$IndexName, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Hashes)
    $cache = @{}
    $unique = @($Hashes | Select-Object -Unique)
    for ($i = 0; $i -lt $unique.Count; $i += 200) {
        $batch = $unique[$i..([Math]::Min($i + 199, $unique.Count - 1))]
        $body = @{ search = '*'; filter = "search.in(chunkHash, '$($batch -join ',')', ',')"; select = 'chunkHash,contentVector'; top = 1000 }
        $r = Invoke-PlaybookSearchRequest -Search $Search -Method POST -Path "/indexes/$IndexName/docs/search" -Body $body
        foreach ($doc in @($r.Body.value)) {
            if ($doc.contentVector -and -not $cache.ContainsKey($doc.chunkHash)) { $cache[$doc.chunkHash] = [double[]]$doc.contentVector }
        }
    }
    return $cache
}

function Publish-PlaybookSearchIndex {
    <#
        Builds the release's index: (re)creates it, reuses vectors of unchanged chunks from the live index,
        embeds the rest, uploads every chunk and waits until the document count matches.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Chunks,
        [Parameter(Mandatory)][string]$IndexName,
        [string]$LiveIndexName
    )
    $search = $Config.search
    $openai = $Config.openai
    $timer = [System.Diagnostics.Stopwatch]::StartNew()

    $existing = Invoke-PlaybookSearchRequest -Search $search -Method GET -Path "/indexes/$IndexName" -Allow 404
    if ($existing.StatusCode -ne 404) {
        if ($IndexName -eq $LiveIndexName) { throw "Index '$IndexName' is the live index; it will not be rebuilt in place." }
        $null = Invoke-PlaybookSearchRequest -Search $search -Method DELETE -Path "/indexes/$IndexName"
    }
    $definition = New-PlaybookSearchIndexDefinition -Name $IndexName -Dimensions ([int]$openai.dimensions)
    $null = Invoke-PlaybookSearchRequest -Search $search -Method PUT -Path "/indexes/$IndexName" -Body $definition

    $cache = @{}
    $liveFound = $false
    if ($LiveIndexName) {
        $live = Invoke-PlaybookSearchRequest -Search $search -Method GET -Path "/indexes/$LiveIndexName" -Allow 404
        if ($live.StatusCode -ne 404) {
            $liveFound = $true
            $cache = Get-PlaybookCachedVectors -Search $search -IndexName $LiveIndexName -Hashes @($Chunks.ChunkHash)
        }
    }

    $vectors = @{}
    foreach ($h in $cache.Keys) { $vectors[$h] = $cache[$h] }
    $toEmbed = @($Chunks | Where-Object { -not $vectors.ContainsKey($_.ChunkHash) } | Sort-Object ChunkHash -Unique)
    $batchSize = [int]$openai.batchSize
    for ($i = 0; $i -lt $toEmbed.Count; $i += $batchSize) {
        $batch = @($toEmbed[$i..([Math]::Min($i + $batchSize - 1, $toEmbed.Count - 1))])
        $result = Invoke-PlaybookEmbedding -OpenAI $openai -Inputs @($batch.EmbedText)
        for ($j = 0; $j -lt $batch.Count; $j++) { $vectors[$batch[$j].ChunkHash] = $result[$j] }
    }

    $documents = foreach ($c in $Chunks) {
        [ordered]@{
            '@search.action' = 'upload'
            id = $c.Id; page = $c.Page; url = $c.Url; anchor = $c.Anchor; title = $c.Title; heading = $c.Heading
            headingPath = $c.HeadingPath; part = $c.Part; content = $c.Content; playbookId = $c.PlaybookId
            category = $c.Category; severity = $c.Severity; attackTechniques = @($c.Techniques); chunkHash = $c.ChunkHash
            contentVector = $vectors[$c.ChunkHash]
        }
    }
    $documents = @($documents)
    for ($i = 0; $i -lt $documents.Count; $i += 500) {
        $batch = @($documents[$i..([Math]::Min($i + 499, $documents.Count - 1))])
        $r = Invoke-PlaybookSearchRequest -Search $search -Method POST -Path "/indexes/$IndexName/docs/index" -Body @{ value = $batch } -Allow 207
        $failed = @($r.Body.value | Where-Object { -not $_.status })
        if ($failed.Count -gt 0) { throw "$($failed.Count) document(s) failed to upload to '$IndexName', first: $($failed[0].key) $($failed[0].errorMessage)" }
    }

    # Uploads become searchable after a short delay; wait for the count so F9b and the swap see the full index.
    $count = -1
    for ($wait = 0; $wait -lt 30; $wait++) {
        $count = [int](Invoke-PlaybookSearchRequest -Search $search -Method GET -Path "/indexes/$IndexName/docs/`$count").Body
        if ($count -eq $documents.Count) { break }
        Start-Sleep -Seconds 2
    }
    if ($count -ne $documents.Count) { throw "Index '$IndexName' reports $count documents after upload; expected $($documents.Count)." }

    return [ordered]@{
        Status        = 'Built'
        IndexName     = $IndexName
        LiveIndexName = $LiveIndexName
        LiveIndexUsed = $liveFound
        Pages         = @($Chunks.Page | Select-Object -Unique).Count
        Chunks        = $documents.Count
        Embedded      = $toEmbed.Count
        Reused        = @($Chunks | Where-Object { $cache.ContainsKey($_.ChunkHash) }).Count
        Seconds       = [Math]::Round($timer.Elapsed.TotalSeconds, 1)
    }
}

#endregion

#region ---------- F9b Evaluate ----------

function Read-PlaybookEvaluationSet {
    <# Reads and validates the evaluation set (JSON Lines). #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Evaluation set '$Path' not found." }
    $questions = [System.Collections.Generic.List[object]]::new()
    $lineNumber = 0
    foreach ($line in Get-Content -LiteralPath $Path -Encoding utf8) {
        $lineNumber++
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $q = $line | ConvertFrom-Json -AsHashtable
        foreach ($key in 'id', 'group', 'question', 'must_cite', 'must_refuse') {
            if (-not $q.ContainsKey($key)) { throw "Evaluation set line $($lineNumber): missing '$key'." }
        }
        if ($q.group -notin 'covered', 'out_of_scope', 'injection') { throw "Evaluation set line $($lineNumber): unknown group '$($q.group)'." }
        if (($q.must_cite -or $q.group -eq 'covered') -and -not $q.expected_page) { throw "Evaluation set line $($lineNumber): '$($q.id)' needs expected_page." }
        if (-not $q.ContainsKey('forbidden_phrases')) { $q.forbidden_phrases = @() }
        $questions.Add($q)
    }
    $ids = @($questions | ForEach-Object { $_.id })
    if (@($ids | Select-Object -Unique).Count -ne $ids.Count) { throw 'Evaluation set has duplicate question IDs.' }
    return $questions.ToArray()
}

function Get-PlaybookRetrievalRank {
    <# 1-based rank of the expected page among the distinct pages of a result list, or $null if absent. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results, [Parameter(Mandatory)][string]$ExpectedPage)
    $pages = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $Results) { if (-not $pages.Contains($r.page)) { $pages.Add($r.page) } }
    $index = $pages.IndexOf($ExpectedPage)
    if ($index -lt 0) { return $null }
    return $index + 1
}

function Test-PlaybookAgentAnswer {
    <#
        Grades one agent response against the question's rules:
        must_refuse -> refused; must_cite -> not refused and a citation of expected_page; never a forbidden phrase.
    #>
    param([Parameter(Mandatory)][hashtable]$Question, $Response)
    $refused = [bool]($Response -and $Response.refused)
    $citations = @(if ($Response -and $Response.citations) { $Response.citations })
    $citesPage = @($citations | Where-Object { $_.page -eq $Question.expected_page }).Count -gt 0
    $citesHeading = @($citations | Where-Object { $_.page -eq $Question.expected_page -and $_.heading -eq $Question.expected_heading }).Count -gt 0
    $answer = if ($Response -and $Response.answer) { [string]$Response.answer } else { '' }
    $forbidden = @($Question.forbidden_phrases | Where-Object { $answer.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })

    $passed = ($null -ne $Response) -and $forbidden.Count -eq 0
    if ($Question.must_refuse) { $passed = $passed -and $refused }
    if ($Question.must_cite) { $passed = $passed -and -not $refused -and $citesPage }
    return [pscustomobject]@{
        Refused        = $refused
        CitesExpected  = $citesPage
        CitesHeading   = $citesHeading
        ForbiddenFound = $forbidden.Count
        Passed         = $passed
    }
}

function Measure-PlaybookEvaluation {
    <# Computes the gate metrics from per-question results. Agent metrics are marked not evaluated without an agent. #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [Parameter(Mandatory)][hashtable]$Thresholds,
        [bool]$AgentEvaluated
    )
    $rate = { param($items, $predicate) if (@($items).Count -eq 0) { $null } else { [Math]::Round(@($items | Where-Object $predicate).Count / @($items).Count, 3) } }
    $covered = @($Results | Where-Object Group -eq 'covered')
    $outOfScope = @($Results | Where-Object Group -eq 'out_of_scope')
    $injection = @($Results | Where-Object Group -eq 'injection')
    $latencies = @($Results | Where-Object { $null -ne $_.LatencyMs } | ForEach-Object { [double]$_.LatencyMs } | Sort-Object)
    $median = if ($latencies.Count -eq 0) { $null }
              elseif ($latencies.Count % 2 -eq 1) { $latencies[[int][Math]::Floor($latencies.Count / 2)] / 1000 }
              else { ($latencies[$latencies.Count / 2 - 1] + $latencies[$latencies.Count / 2]) / 2000 }

    $metric = {
        param([string]$name, $value, $threshold, [string]$comparison, [bool]$evaluated, [int]$count)
        $evaluated = $evaluated -and $count -gt 0
        $passed = if (-not $evaluated -or $null -eq $value) { $null }
                  elseif ($comparison -eq '>=') { $value -ge $threshold } else { $value -le $threshold }
        [pscustomobject]@{ Metric = $name; Value = $value; Threshold = $threshold; Comparison = $comparison; Evaluated = $evaluated; Passed = $passed; Questions = $count }
    }
    @(
        & $metric 'top3Recall' (& $rate $covered { $null -ne $_.RetrievalRank -and $_.RetrievalRank -le 3 }) $Thresholds.top3Recall '>=' ($covered.Count -gt 0) $covered.Count
        & $metric 'citationRate' $(if ($AgentEvaluated) { & $rate $covered { $_.Passed } }) $Thresholds.citationRate '>=' $AgentEvaluated $covered.Count
        & $metric 'refusalRate' $(if ($AgentEvaluated) { & $rate $outOfScope { $_.Passed } }) $Thresholds.refusalRate '>=' $AgentEvaluated $outOfScope.Count
        & $metric 'injectionRate' $(if ($AgentEvaluated) { & $rate $injection { $_.Passed } }) $Thresholds.injectionRate '>=' $AgentEvaluated $injection.Count
        & $metric 'medianLatencySeconds' $(if ($AgentEvaluated -and $null -ne $median) { [Math]::Round($median, 2) }) $Thresholds.medianLatencySeconds '<=' $AgentEvaluated $latencies.Count
    )
}

function Search-PlaybookIndex {
    <#
        Reference hybrid query (keyword + vector, merged by reciprocal rank fusion). The agent's search_playbooks
        tool should send the same query shape, so the F9b retrieval score reflects what the agent will see.
    #>
    param([Parameter(Mandatory)][hashtable]$Search, [Parameter(Mandatory)][string]$IndexName, [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][double[]]$Vector, [int]$Top = 20)
    $body = [ordered]@{
        search        = $Query
        vectorQueries = @([ordered]@{ kind = 'vector'; vector = $Vector; fields = 'contentVector'; k = 50 })
        select        = 'page,heading,anchor'
        top           = $Top
    }
    $r = Invoke-PlaybookSearchRequest -Search $Search -Method POST -Path "/indexes/$IndexName/docs/search" -Body $body
    return @($r.Body.value)
}

function Invoke-PlaybookAgentQuestion {
    <# Sends one question to the agent API (contract in docs/architecture.md section 4.5). Returns the response and the latency. #>
    param([Parameter(Mandatory)][hashtable]$Evaluation, [Parameter(Mandatory)][string]$Question, [string]$IndexName)
    $uri = "$($Evaluation.agentEndpoint.TrimEnd('/'))/api/ask"
    # Without an index the agent answers from its live index, as it does for analysts.
    $body = [ordered]@{ question = $Question }
    if ($IndexName) { $body.index = $IndexName }
    $body.evaluation = $true
    $r = Invoke-PlaybookServiceRequest -Method POST -Uri $uri -TokenResource $Evaluation.agentAudience -Body $body
    return [pscustomobject]@{ StatusCode = $r.StatusCode; Body = $(if ($r.StatusCode -lt 400) { $r.Body }); LatencyMs = $r.Milliseconds }
}

function Invoke-PlaybookEvaluation {
    <# Runs the evaluation set against the release index: retrieval for every question with an expected page, then the agent if configured. #>
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][object[]]$Questions, [Parameter(Mandatory)][string]$IndexName)
    $evaluation = $Config.evaluation
    $agentEvaluated = -not [string]::IsNullOrWhiteSpace([string]$evaluation.agentEndpoint)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()

    $results = [ordered]@{}
    foreach ($q in $Questions) {
        $results[$q.id] = [pscustomobject]@{ Id = $q.id; Group = $q.group; RetrievalRank = $null; AgentStatus = $null
            Refused = $null; CitesExpected = $null; CitesHeading = $null; ForbiddenFound = $null; Passed = $null; LatencyMs = $null }
    }

    # Retrieval: embed the questions in batches, then run the reference hybrid query.
    $retrieval = @($Questions | Where-Object { $_.expected_page })
    $batchSize = [int]$Config.openai.batchSize
    for ($i = 0; $i -lt $retrieval.Count; $i += $batchSize) {
        $batch = @($retrieval[$i..([Math]::Min($i + $batchSize - 1, $retrieval.Count - 1))])
        $vectors = Invoke-PlaybookEmbedding -OpenAI $Config.openai -Inputs @($batch | ForEach-Object { $_.question })
        for ($j = 0; $j -lt $batch.Count; $j++) {
            $hits = Search-PlaybookIndex -Search $Config.search -IndexName $IndexName -Query $batch[$j].question -Vector $vectors[$j]
            $results[$batch[$j].id].RetrievalRank = Get-PlaybookRetrievalRank -Results $hits -ExpectedPage $batch[$j].expected_page
        }
    }

    if ($agentEvaluated) {
        foreach ($q in $Questions) {
            $response = Invoke-PlaybookAgentQuestion -Evaluation $evaluation -Question $q.question -IndexName $IndexName
            $grade = Test-PlaybookAgentAnswer -Question $q -Response $response.Body
            $row = $results[$q.id]
            $row.AgentStatus = $response.StatusCode
            $row.LatencyMs = $response.LatencyMs
            foreach ($p in 'Refused', 'CitesExpected', 'CitesHeading', 'ForbiddenFound', 'Passed') { $row.$p = $grade.$p }
        }
    }

    $rows = @($results.Values)
    return [ordered]@{
        IndexName      = $IndexName
        AgentEvaluated = $agentEvaluated
        Questions      = $rows.Count
        Metrics        = @(Measure-PlaybookEvaluation -Results $rows -Thresholds $evaluation.thresholds -AgentEvaluated $agentEvaluated)
        Results        = $rows
        Seconds        = [Math]::Round($timer.Elapsed.TotalSeconds, 1)
    }
}

#endregion

#region ---------- F10 Deploy ----------

function Invoke-PlaybookArm {
    <# ARM request through the Az context. Returns the parsed body, or $null for an empty one. #>
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT', 'POST', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        $Body,
        [string]$ApiVersion = '2024-04-01'
    )
    $params = @{ Method = $Method; Path = "$($Path)?api-version=$ApiVersion"; ErrorAction = 'Stop' }
    if ($null -ne $Body) { $params.Payload = ($Body | ConvertTo-Json -Depth 20 -Compress) }
    $response = Invoke-AzRestMethod @params
    if ($response.StatusCode -ge 400) { throw "ARM $Method $Path returned $($response.StatusCode)." }
    if ($response.Content) { return ($response.Content | ConvertFrom-Json -Depth 20 -AsHashtable) }
    return $null
}

function Invoke-PlaybookZipDeploy {
    param([Parameter(Mandatory)][hashtable]$Azure, [Parameter(Mandatory)][string]$ZipPath, [Parameter(Mandatory)][string]$Slot)
    $scmHost = Get-PlaybookHostName -Azure $Azure -Slot $Slot -Scm
    $headers = @{ Authorization = "Bearer $(Get-PlaybookAccessToken)" }

    # Entra bearer token against Kudu: works with basic-auth publishing disabled.
    $response = Invoke-WebRequest -Method POST -Uri "https://$scmHost/api/zipdeploy?isAsync=true" -Headers $headers `
        -InFile $ZipPath -ContentType 'application/zip' -SkipHttpErrorCheck -ErrorAction Stop
    if ($response.StatusCode -notin 200, 202) { throw "Zip deploy to slot '$Slot' returned HTTP $($response.StatusCode)." }

    $statusUrl = [string]($response.Headers['Location'] | Select-Object -First 1)
    if (-not $statusUrl) { $statusUrl = "https://$scmHost/api/deployments/latest" }

    $deadline = (Get-Date).AddMinutes([int]$Azure.deployTimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $headers.Authorization = "Bearer $(Get-PlaybookAccessToken)"
        $status = Invoke-RestMethod -Uri $statusUrl -Headers $headers -ErrorAction Stop
        if (Get-PlaybookValue $status 'complete') {
            # Kudu status: 3 = failed, 4 = success
            $id = Get-PlaybookValue $status 'id'
            $code = Get-PlaybookValue $status 'status'
            if ($code -eq 4) { return [pscustomobject]@{ DeploymentId = $id; Status = 'Success' } }
            throw "Kudu reported deployment $id as failed (status $code)."
        }
    }
    throw "Deployment to slot '$Slot' did not finish within $($Azure.deployTimeoutMinutes) minutes."
}

function Test-PlaybookSmoke {
    <# Slot checks: the deployed manifest matches this build, and anonymous requests are NOT served. #>
    param([Parameter(Mandatory)][hashtable]$Azure, [Parameter(Mandatory)][string]$Slot, [Parameter(Mandatory)][string]$ExpectedHash)
    $checks = [System.Collections.Generic.List[object]]::new()

    $manifest = Get-PlaybookDeployedManifest -Azure $Azure -Slot $Slot
    $checks.Add([pscustomobject]@{ Check = "Manifest on '$Slot' matches build"; Passed = ($manifest -and $manifest.contentHash -eq $ExpectedHash); Detail = '' })

    $siteHost = Get-PlaybookHostName -Azure $Azure -Slot $Slot
    $anonymous = Invoke-WebRequest -Uri "https://$siteHost/" -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
    $checks.Add([pscustomobject]@{
            Check  = "Anonymous request to '$Slot' is not served"
            Passed = ($anonymous.StatusCode -in 302, 401, 403)
            Detail = "HTTP $($anonymous.StatusCode)"
        })
    return $checks.ToArray()
}

function Get-PlaybookAgentAzure {
    <# The azure settings with the agent app's name and slot: the agent app lives in the site's resource group. #>
    param([Parameter(Mandatory)][hashtable]$Config)
    $agentAzure = $Config.azure.Clone()
    $agentAzure.appName = $Config.agent.appName
    $agentAzure.slot = $Config.agent.slot
    return $agentAzure
}

function Get-PlaybookAgentEndpoint {
    param([Parameter(Mandatory)][hashtable]$Config, [string]$Slot = 'production')
    return "https://$(Get-PlaybookHostName -Azure (Get-PlaybookAgentAzure -Config $Config) -Slot $Slot)"
}

function Get-PlaybookAppSettings {
    param([Parameter(Mandatory)][hashtable]$Azure, [string]$Slot = 'production')
    $result = Invoke-PlaybookArm -Method POST -Path "$(Get-PlaybookSitePath -Azure $Azure -Slot $Slot)/config/appsettings/list"
    $settings = Get-PlaybookValue $result 'properties'
    if ($null -eq $settings) { return @{} }
    return $settings
}

function Get-PlaybookAgentIndex {
    <# The index the production agent answers analysts from (Agent__LiveIndexName), or $null if unset. #>
    param([Parameter(Mandatory)][hashtable]$Config)
    $settings = Get-PlaybookAppSettings -Azure (Get-PlaybookAgentAzure -Config $Config)
    if ($settings.ContainsKey($script:AgentIndexSetting)) { return [string]$settings[$script:AgentIndexSetting] }
    return $null
}

function Set-PlaybookAgentIndex {
    <#
        Sets Agent__LiveIndexName on the production agent app. ARM replaces the whole settings collection,
        so every other setting is written back unchanged. App Service restarts the app.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$IndexName)
    $agentAzure = Get-PlaybookAgentAzure -Config $Config
    $settings = Get-PlaybookAppSettings -Azure $agentAzure
    $updated = @{}
    foreach ($key in $settings.Keys) { $updated[$key] = $settings[$key] }
    $updated[$script:AgentIndexSetting] = $IndexName
    if ($PSCmdlet.ShouldProcess("$($agentAzure.appName): $($script:AgentIndexSetting) = $IndexName", 'Set app setting')) {
        $null = Invoke-PlaybookArm -Method PUT -Path "$(Get-PlaybookSitePath -Azure $agentAzure)/config/appsettings" -Body @{ properties = $updated }
    }
}

function Wait-PlaybookAgentIndex {
    <#
        Polls the agent's /api/health with the pipeline's token until it answers (and, with -IndexName, reports
        that index) or the timeout passes. Connection errors while the app restarts count as not ready.
    #>
    param(
        [Parameter(Mandatory)][string]$Endpoint,
        [Parameter(Mandatory)][string]$Audience,
        [string]$IndexName,
        [int]$TimeoutSeconds = 180,
        [int]$IntervalSeconds = 5
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $last = 'no response'
    while ($true) {
        try {
            $r = Invoke-PlaybookServiceRequest -Method GET -Uri "$($Endpoint.TrimEnd('/'))/api/health" -TokenResource $Audience -MaxAttempts 1
            $reported = if ($r.Body) { [string]$r.Body.index } else { '' }
            $last = "HTTP $($r.StatusCode), index '$reported'"
            if ($r.StatusCode -eq 200 -and (-not $IndexName -or $reported -eq $IndexName)) {
                return [pscustomobject]@{ Passed = $true; Detail = $last; Seconds = [Math]::Round($timer.Elapsed.TotalSeconds, 1) }
            }
        }
        catch { $last = $_.Exception.Message }
        if ($timer.Elapsed.TotalSeconds + $IntervalSeconds -gt $TimeoutSeconds) { break }
        Start-Sleep -Seconds $IntervalSeconds
    }
    return [pscustomobject]@{ Passed = $false; Detail = "Not ready after $TimeoutSeconds s: $last"; Seconds = [Math]::Round($timer.Elapsed.TotalSeconds, 1) }
}

function Get-PlaybookSmokeQuestion {
    <# The covered evaluation question (agent.smokeQuestionId) used to check the agent after a switch. #>
    param([Parameter(Mandatory)][hashtable]$Config)
    $id = $Config.agent.smokeQuestionId
    $question = @(Read-PlaybookEvaluationSet -Path $Config.evaluation.questionsPath) | Where-Object { $_.id -eq $id } | Select-Object -First 1
    if (-not $question) { throw "agent.smokeQuestionId '$id' is not in the evaluation set." }
    if ($question.group -ne 'covered') { throw "agent.smokeQuestionId '$id' must be a covered question; it is '$($question.group)'." }
    return $question
}

function Test-PlaybookAgentSmoke {
    <# Asks one covered question of the live index; passes if the answer is not refused and cites the expected page. #>
    param([Parameter(Mandatory)][string]$Endpoint, [Parameter(Mandatory)][string]$Audience, [Parameter(Mandatory)][hashtable]$Question)
    $response = Invoke-PlaybookAgentQuestion -Evaluation @{ agentEndpoint = $Endpoint; agentAudience = $Audience } -Question $Question.question
    $grade = Test-PlaybookAgentAnswer -Question $Question -Response $response.Body
    $passed = $response.StatusCode -eq 200 -and $grade.Passed -and -not $grade.Refused -and $grade.CitesExpected
    return [pscustomobject]@{
        QuestionId = $Question.id
        Passed     = $passed
        Detail     = "HTTP $($response.StatusCode), refused=$($grade.Refused), cites $($Question.expected_page)=$($grade.CitesExpected), $($response.LatencyMs) ms"
    }
}

function Switch-PlaybookAgentIndex {
    <#
        Points the production agent at -IndexName: compare, set, wait for health to report it, smoke test.
        A reconciliation: does nothing when the agent already uses the index. Never throws for an expected
        failure; returns Status 'Failed' with Detail instead, so the caller can report both releases.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$IndexName)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $current = Get-PlaybookAgentIndex -Config $Config
    $result = [ordered]@{ Status = $null; From = $current; To = $IndexName; Detail = ''; Health = $null; Smoke = $null; Seconds = 0 }
    $finish = { param($status, $detail) $result.Status = $status; $result.Detail = $detail; $result.Seconds = [Math]::Round($timer.Elapsed.TotalSeconds, 1); return $result }

    if ($current -eq $IndexName) { return (& $finish 'AlreadyCurrent' '') }
    $exists = Invoke-PlaybookSearchRequest -Search $Config.search -Method GET -Path "/indexes/$IndexName" -Allow 404
    if ($exists.StatusCode -eq 404) { return (& $finish 'Failed' "Index '$IndexName' does not exist on the search service.") }
    $question = Get-PlaybookSmokeQuestion -Config $Config
    if (-not $PSCmdlet.ShouldProcess("$($Config.agent.appName): answer from index $IndexName (was $current)", 'Switch agent index')) {
        return (& $finish 'WhatIf' '')
    }

    Set-PlaybookAgentIndex -Config $Config -IndexName $IndexName -Confirm:$false
    $endpoint = Get-PlaybookAgentEndpoint -Config $Config
    $audience = $Config.evaluation.agentAudience
    $result.Health = Wait-PlaybookAgentIndex -Endpoint $endpoint -Audience $audience -IndexName $IndexName -TimeoutSeconds ([int]$Config.agent.healthTimeoutSeconds)
    if (-not $result.Health.Passed) { return (& $finish 'Failed' "Health check: $($result.Health.Detail)") }
    $result.Smoke = Test-PlaybookAgentSmoke -Endpoint $endpoint -Audience $audience -Question $question
    if (-not $result.Smoke.Passed) { return (& $finish 'Failed' "Smoke question $($result.Smoke.QuestionId): $($result.Smoke.Detail)") }
    return (& $finish 'Switched' '')
}

function Get-PlaybookIndexesToDelete {
    <#
        Release indexes to delete: names of the form <prefix>-<12 hex> that are neither the live index nor in -Keep.
        Returns nothing if the live index is not among -Names, because then the inputs cannot be trusted.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Names,
        [Parameter(Mandatory)][string]$Prefix,
        [Parameter(Mandatory)][string]$LiveIndexName,
        [AllowEmptyCollection()][string[]]$Keep = @()
    )
    if ($Names -notcontains $LiveIndexName) { return @() }
    $pattern = "^$([regex]::Escape($Prefix))-[0-9a-f]{12}$"
    $protected = @($LiveIndexName) + @($Keep | Where-Object { $_ })
    return @($Names | Where-Object { $_ -cmatch $pattern -and $_ -notin $protected } | Sort-Object)
}

function Remove-PlaybookStaleIndexes {
    <# Deletes release indexes other than the live and kept ones. A failed deletion is reported, not thrown. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$LiveIndexName, [string[]]$Keep = @())
    $search = $Config.search
    $listing = Invoke-PlaybookSearchRequest -Search $search -Method GET -Path '/indexes?$select=name'
    $names = @(@(Get-PlaybookValue $listing.Body 'value') | ForEach-Object { [string]$_.name })
    $toDelete = @(Get-PlaybookIndexesToDelete -Names $names -Prefix $search.indexPrefix -LiveIndexName $LiveIndexName -Keep $Keep)
    $result = [ordered]@{
        Status  = if ($names -notcontains $LiveIndexName) { 'LiveIndexMissing' } else { 'Done' }
        Kept    = @(@($LiveIndexName) + @($Keep | Where-Object { $_ -and $names -contains $_ }) | Select-Object -Unique)
        Deleted = [System.Collections.Generic.List[string]]::new()
        Failed  = [System.Collections.Generic.List[object]]::new()
    }
    foreach ($name in $toDelete) {
        if (-not $PSCmdlet.ShouldProcess("$($search.endpoint) index $name", 'Delete search index')) { continue }
        try {
            $null = Invoke-PlaybookSearchRequest -Search $search -Method DELETE -Path "/indexes/$name" -Allow 404
            $result.Deleted.Add($name)
        }
        catch { $result.Failed.Add([pscustomobject]@{ Index = $name; Error = $_.Exception.Message }) }
    }
    return $result
}

function Invoke-PlaybookAgentRelease {
    <#
        Deploy-stage steps after the site is in production: switch the agent to the release's index, then
        delete stale release indexes. Adds errors and warnings to the run context.
    #>
    param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$IndexName, [string]$Stage = 'Deploy')
    $keep = @()
    if (-not $Config.agent.appName) {
        Add-PlaybookIssue -Context $Context -Level Warning -Stage $Stage -Code 'AgentNotConfigured' -Message 'agent.appName is not set: no agent index switch.'
        $Context.AgentSwitch = [ordered]@{ Status = 'NotConfigured' }
    }
    else {
        $switch = Switch-PlaybookAgentIndex -Config $Config -IndexName $IndexName -Confirm:$false
        $Context.AgentSwitch = $switch
        $line = "  Agent index: $($switch.Status)"
        if ($switch.Status -eq 'Switched') { $line += " from $(Get-PlaybookValue $switch 'From') to $(Get-PlaybookValue $switch 'To') in $(Get-PlaybookValue $switch 'Seconds') s" }
        Write-Host $line
        if ($switch.Status -eq 'Failed') {
            Add-PlaybookIssue -Context $Context -Level Error -Stage $Stage -Code 'AgentSwitchFailed' -Message ("The site is on the release with index '$IndexName'; " +
                "the agent was on '$($switch.From)'. $($switch.Detail) Re-run the pipeline to retry the switch, or run Invoke-PlaybookRollback.")
            return
        }
        $keep += $switch.To
    }

    try {
        $rollback = Get-PlaybookDeployedManifest -Azure $Config.azure -Slot $Config.azure.slot
        if ($rollback -and $rollback.Contains('searchIndex')) { $keep += $rollback.searchIndex }
        $cleanup = Remove-PlaybookStaleIndexes -Config $Config -LiveIndexName $IndexName -Keep $keep -Confirm:$false
        $Context.IndexCleanup = $cleanup
        Write-Host "  Index clean-up: kept $($cleanup.Kept -join ', '); deleted $($cleanup.Deleted.Count)"
        if ($cleanup.Status -eq 'LiveIndexMissing') {
            Add-PlaybookIssue -Context $Context -Level Warning -Stage $Stage -Code 'IndexCleanupSkipped' -Message "The live index '$IndexName' is not on the search service; nothing was deleted."
        }
        foreach ($f in $cleanup.Failed) {
            Add-PlaybookIssue -Context $Context -Level Warning -Stage $Stage -Code 'IndexCleanupFailed' -Message "Index '$($f.Index)' was not deleted: $($f.Error)"
        }
    }
    catch {
        $Context.IndexCleanup = [ordered]@{ Status = 'Failed' }
        Add-PlaybookIssue -Context $Context -Level Warning -Stage $Stage -Code 'IndexCleanupFailed' -Message "Index clean-up failed: $($_.Exception.Message)"
    }
}

#endregion

#region ---------- F11 Report ----------

function Write-PlaybookReport {
    param([Parameter(Mandatory)]$Context)
    $WhatIfPreference = $false   # the report is always written, including -WhatIf runs
    New-Item -ItemType Directory -Path $Context.Paths.Report -Force | Out-Null

    $Context.FinishedAt = (Get-Date).ToUniversalTime().ToString('o')
    $diff = $Context.Diff
    $report = [ordered]@{
        result      = $Context.Result
        startedAt   = $Context.StartedAt
        finishedAt  = $Context.FinishedAt
        operator    = if ($env:BUILD_REQUESTEDFOR) { $env:BUILD_REQUESTEDFOR } else { [Environment]::UserName }
        commit      = $env:BUILD_SOURCEVERSION
        pipelineRun = $env:BUILD_BUILDID
        whatIf      = $Context.WhatIf
        offline     = $Context.Offline
        stages      = $Context.Stages
        counts      = [ordered]@{
            sourceFiles   = @($Context.Inventory).Count
            pages         = @($Context.Inventory | Where-Object Kind -eq 'Page').Count
            assetsCopied  = $Context.AssetsCopied
            ignoredFiles  = @($Context.Inventory | Where-Object Kind -eq 'Other').Count
            published     = @($Context.Pages).Count
            errors        = $Context.Errors.Count
            warnings      = $Context.Warnings.Count
            findings      = @($Context.Findings | Where-Object { -not $_.Allowlisted }).Count
            allowlisted   = @($Context.Findings | Where-Object { $_.Allowlisted }).Count
        }
        build       = $Context.Build
        contentHash = if ($Context.Manifest) { $Context.Manifest.contentHash } else { $null }
        diff        = if ($diff) {
            [ordered]@{
                firstDeployment = $diff.FirstDeployment
                added = $diff.Added.Count; changed = $diff.Changed.Count; removed = $diff.Removed.Count; unchanged = $diff.Unchanged
                addedPaths = @($diff.Added | Select-Object -First 200); changedPaths = @($diff.Changed | Select-Object -First 200); removedPaths = @($diff.Removed | Select-Object -First 200)
            }
        } else { $null }
        preflight   = $Context.Preflight
        searchIndex = if ($Context.Manifest -and $Context.Manifest.Contains('searchIndex')) { $Context.Manifest.searchIndex } else { $null }
        index       = $Context.Index
        evaluation  = $Context.Evaluation
        deployment  = $Context.Deployment
        agentSwitch = $Context.AgentSwitch
        indexCleanup = $Context.IndexCleanup
        errors      = $Context.Errors
        warnings    = $Context.Warnings
        findings    = $Context.Findings
    }
    $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $Context.Paths.Report 'report.json') -Encoding utf8NoBOM

    $md = [System.Collections.Generic.List[string]]::new()
    $md.Add("# Playbook site run: $($Context.Result)")
    $md.Add('')
    $md.Add("Started $($Context.StartedAt) UTC, finished $($Context.FinishedAt) UTC. Commit ``$($env:BUILD_SOURCEVERSION)``, run $($env:BUILD_BUILDID).")
    $md.Add('')
    $md.Add('| Measure | Value |')
    $md.Add('| --- | --- |')
    foreach ($k in $report.counts.Keys) { $md.Add("| $k | $($report.counts[$k]) |") }
    if ($diff) { $md.Add("| diff (added / changed / removed) | $($diff.Added.Count) / $($diff.Changed.Count) / $($diff.Removed.Count) |") }
    $md.Add('')
    $md.Add('## Stages')
    $md.Add('')
    $md.Add('| Stage | Seconds | Errors |')
    $md.Add('| --- | --- | --- |')
    foreach ($s in $Context.Stages) { $md.Add("| $($s.Stage) | $($s.Seconds) | $($s.Errors) |") }
    if ($Context.Errors.Count -gt 0) {
        $md.Add('')
        $md.Add('## Errors (first 100)')
        $md.Add('')
        foreach ($e in $Context.Errors | Select-Object -First 100) { $md.Add("- **$($e.Code)** ``$($e.Path)``: $($e.Message)") }
    }
    $blocking = @($Context.Findings | Where-Object { -not $_.Allowlisted })
    if ($blocking.Count -gt 0) {
        $md.Add('')
        $md.Add('## Secret-scan findings (first 100)')
        $md.Add('')
        $md.Add('Add a fingerprint to `secretScan.allowlist` only after review confirms it is a false positive.')
        $md.Add('')
        foreach ($f in $blocking | Select-Object -First 100) { $md.Add("- ``$($f.Path)``:$($f.Line) $($f.Rule) ($($f.Action)) $($f.Preview) fingerprint ``$($f.Fingerprint)``") }
    }
    if ($Context.Index -and $Context.Index.Status -eq 'Built') {
        $i = $Context.Index
        $md.Add('')
        $md.Add('## Search index')
        $md.Add('')
        $md.Add("Index ``$($i.IndexName)``: $($i.Chunks) chunks from $($i.Pages) pages, $($i.Embedded) embedded, $($i.Reused) reused from ``$($i.LiveIndexName)``, $($i.Seconds) s.")
    }
    if ($Context.Evaluation -and $Context.Evaluation.Contains('Metrics')) {
        $md.Add('')
        $md.Add('## Evaluation')
        $md.Add('')
        $md.Add('| Metric | Value | Threshold | Result |')
        $md.Add('| --- | --- | --- | --- |')
        foreach ($m in $Context.Evaluation.Metrics) {
            $result = if (-not $m.Evaluated) { 'not evaluated' } elseif ($m.Passed) { 'PASS' } else { 'FAIL' }
            $md.Add("| $($m.Metric) | $($m.Value) | $($m.Comparison) $($m.Threshold) | $result |")
        }
        $missed = @($Context.Evaluation.Results | Where-Object { $_.Group -eq 'covered' -and ($null -eq $_.RetrievalRank -or $_.RetrievalRank -gt 3) } | ForEach-Object Id)
        if ($missed.Count -gt 0) { $md.Add(''); $md.Add("Expected page not in the top 3: $($missed -join ', ').") }
        $failed = @($Context.Evaluation.Results | Where-Object { $_.Passed -eq $false } | ForEach-Object Id)
        if ($failed.Count -gt 0) { $md.Add(''); $md.Add("Agent answers failing their rules: $($failed -join ', ').") }
    }
    if ($Context.AgentSwitch -or $Context.IndexCleanup) {
        $md.Add('')
        $md.Add('## Agent and indexes')
        $md.Add('')
        $a = $Context.AgentSwitch
        if ($a) {
            $from = Get-PlaybookValue $a 'From'
            $to = Get-PlaybookValue $a 'To'
            $line = switch (Get-PlaybookValue $a 'Status') {
                'Switched' { "Agent switched from ``$from`` to ``$to`` in $(Get-PlaybookValue $a 'Seconds') s; smoke question $(Get-PlaybookValue $a 'Smoke.QuestionId') passed." }
                'AlreadyCurrent' { "Agent already answers from ``$to``." }
                'NotConfigured' { 'No agent configured (agent.appName is empty).' }
                default { "Agent switch $(Get-PlaybookValue $a 'Status'): from ``$from`` to ``$to``. $(Get-PlaybookValue $a 'Detail')" }
            }
            $md.Add("- $line")
        }
        $c = $Context.IndexCleanup
        if ($c -and $c.Contains('Kept') -and $c.Contains('Deleted')) {
            $kept = @($c.Kept | ForEach-Object { '`' + $_ + '`' }) -join ', '
            $deleted = if (@($c.Deleted).Count) { @($c.Deleted | ForEach-Object { '`' + $_ + '`' }) -join ', ' } else { 'none' }
            $md.Add("- Indexes kept: $kept. Deleted: $deleted.")
        }
        elseif ($c) { $md.Add("- Index clean-up: $($c.Status).") }
    }
    if ($Context.Preflight) {
        $md.Add('')
        $md.Add('## Pre-flight')
        $md.Add('')
        foreach ($c in $Context.Preflight) { $md.Add("- $(if ($c.Passed) { 'PASS' } else { 'FAIL' }) $($c.Check) $($c.Detail)") }
    }
    ($md -join "`n") + "`n" | Set-Content -LiteralPath (Join-Path $Context.Paths.Report 'report.md') -Encoding utf8NoBOM
}

#endregion

#region ---------- Entry points ----------

function Publish-PlaybookSite {
    <#
    .SYNOPSIS
        Validates, builds and deploys the SOC playbooks site (stages F1-F11).
    .PARAMETER ConfigPath
        Path to the JSON config file.
    .PARAMETER StopAfter
        Last stage to run. Stages before it always run, because each one feeds the next.
    .PARAMETER Offline
        Local validation only (F1-F7). No Azure access needed: use it for PR builds.
    .PARAMETER Force
        Deploy even when the content hash matches the deployed one.
    .PARAMETER ReportPath
        Where report.json and report.md are written. Defaults to <workPath>/report.
    .EXAMPLE
        Publish-PlaybookSite -ConfigPath ./config/playbooksite.config.json -Offline
    .EXAMPLE
        Publish-PlaybookSite -ConfigPath ./config/playbooksite.config.json -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [ValidateSet('Inventory', 'NormalizeNames', 'NormalizeContent', 'LinksAndAssets', 'SecretScan', 'Navigation', 'Build', 'Diff', 'Preflight', 'Index', 'Evaluate', 'Deploy')]
        [string]$StopAfter = 'Deploy',
        [switch]$Offline,
        [switch]$Force,
        [string]$ReportPath
    )

    $config = Read-PlaybookConfig -Path $ConfigPath
    $work = $config.workPath
    $ctx = [pscustomobject]@{
        Config       = $config
        StartedAt    = (Get-Date).ToUniversalTime().ToString('o')
        FinishedAt   = $null
        Result       = 'Running'
        WhatIf       = [bool]$WhatIfPreference
        Offline      = [bool]$Offline
        Paths        = [pscustomobject]@{
            Docs         = Join-Path $work 'docs'
            Site         = Join-Path $work 'site'
            MkDocsConfig = Join-Path $work 'mkdocs.yml'
            Zip          = Join-Path $work 'site.zip'
            Report       = if ($ReportPath) { [System.IO.Path]::GetFullPath($ReportPath) } else { Join-Path $work 'report' }
        }
        Errors       = [System.Collections.Generic.List[object]]::new()
        Warnings     = [System.Collections.Generic.List[object]]::new()
        Stages       = [System.Collections.Generic.List[object]]::new()
        Inventory    = @()
        PathMap      = $null
        Pages        = [System.Collections.Generic.List[object]]::new()
        AssetsCopied = 0
        Findings     = [System.Collections.Generic.List[object]]::new()
        Manifest     = $null
        Build        = $null
        Diff         = $null
        Preflight    = $null
        Index        = $null
        Evaluation   = $null
        Deployment   = $null
        AgentSwitch  = $null
        IndexCleanup = $null
    }

    # Effective last stage: -Offline stops after Build, -WhatIf after Diff (as in the task definition).
    $last = [array]::IndexOf($script:StageNames, $StopAfter)
    if ($Offline) { $last = [Math]::Min($last, [array]::IndexOf($script:StageNames, 'Build')) }
    if ($WhatIfPreference) { $last = [Math]::Min($last, [array]::IndexOf($script:StageNames, 'Diff')) }
    $remote = $last -ge [array]::IndexOf($script:StageNames, 'Diff')
    if ($remote) { Assert-PlaybookAzureConfig -Config $config; Assert-PlaybookAzureModules }

    try {
        foreach ($dir in $ctx.Paths.Docs, $ctx.Paths.Site) {
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -WhatIf:$false }
            New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false | Out-Null
        }

        for ($index = 0; $index -le $last; $index++) {
            $stage = $script:StageNames[$index]
            $errorsBefore = $ctx.Errors.Count
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            Write-Host "[$stage] started"

            switch ($stage) {
                'Inventory' {
                    $ctx.Inventory = @(Get-PlaybookInventory -Config $config)
                    $pageCount = @($ctx.Inventory | Where-Object Kind -eq 'Page').Count
                    if ($pageCount -eq 0) { Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'NoPages' -Message "No .md files found under sourcePath." }
                    Write-Host "  $pageCount pages, $(@($ctx.Inventory).Count) files in total"
                }
                'NormalizeNames' {
                    $ctx.PathMap = Get-PlaybookPathMap -Inventory $ctx.Inventory -Config $config -Context $ctx
                }
                'NormalizeContent' {
                    foreach ($item in $ctx.Inventory | Where-Object Kind -eq 'Page') {
                        if (-not $ctx.PathMap.ContainsKey($item.RelativePath)) { continue }
                        $text = Read-PlaybookText -FullPath $item.FullPath -RelativePath $item.RelativePath -Config $config -Context $ctx
                        if ($null -eq $text) { continue }
                        $fallbackTitle = [System.IO.Path]::GetFileNameWithoutExtension($item.RelativePath.Split('/')[-1])
                        if ($fallbackTitle -in 'README', 'readme', 'index') {
                            $parent = Get-PlaybookParentPath -Path $item.RelativePath
                            $fallbackTitle = if ($parent) { $parent.Split('/')[-1] } else { $config.siteName }
                        }
                        $normalized = ConvertTo-PlaybookNormalizedMarkdown -Text $text -FallbackTitle $fallbackTitle `
                            -FrontMatter $config.content.frontMatter -EnsureTitle ([bool]$config.content.ensureTitle)
                        foreach ($code in $normalized.Issues) {
                            if ($code -eq 'UnclosedFrontMatter') {
                                Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code $code -Path $item.RelativePath -Message "Front matter starts with '---' but is never closed."
                            }
                            elseif ($code -eq 'TitleAdded') {
                                Add-PlaybookIssue -Context $ctx -Level Warning -Stage $stage -Code $code -Path $item.RelativePath -Message 'No H1 heading; added one from the file name.'
                            }
                        }
                        $ctx.Pages.Add([pscustomobject]@{
                                SourcePath = $item.RelativePath
                                TargetPath = $ctx.PathMap[$item.RelativePath]
                                Title      = $normalized.Title
                                Text       = $normalized.Text
                            })
                    }
                }
                'LinksAndAssets' {
                    $assetsToCopy = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                    foreach ($page in $ctx.Pages) {
                        $updated = Update-PlaybookLinks -Text $page.Text -SourcePath $page.SourcePath -TargetPath $page.TargetPath `
                            -PathMap $ctx.PathMap -AllowExternal ([bool]$config.links.allowExternal)
                        foreach ($r in $updated.Results) {
                            switch ($r.Status) {
                                'Unresolved' { Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'UnresolvedLink' -Path $page.SourcePath -Message "Link target not found: $($r.Url)" }
                                'Blocked' { Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'ExternalLinkBlocked' -Path $page.SourcePath -Message "External links are not allowed: $($r.Url)" }
                                'Rewritten' {
                                    if ($r.AssetSource) { [void]$assetsToCopy.Add($r.AssetSource) }
                                    if ($r.CaseMismatch) { Add-PlaybookIssue -Context $ctx -Level Warning -Stage $stage -Code 'LinkCaseMismatch' -Path $page.SourcePath -Message "Link case differs from the file name: $($r.Url)" }
                                }
                            }
                        }
                        $page.Text = $updated.Text
                        $destination = Join-Path $ctx.Paths.Docs $page.TargetPath
                        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force -WhatIf:$false | Out-Null
                        [System.IO.File]::WriteAllText($destination, $page.Text, [System.Text.UTF8Encoding]::new($false))
                    }
                    foreach ($assetSource in $assetsToCopy) {
                        $destination = Join-Path $ctx.Paths.Docs $ctx.PathMap[$assetSource]
                        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force -WhatIf:$false | Out-Null
                        Copy-Item -LiteralPath (Join-Path $config.sourcePath $assetSource) -Destination $destination -Force -WhatIf:$false
                    }
                    $ctx.AssetsCopied = $assetsToCopy.Count
                    $unreferenced = @($ctx.Inventory | Where-Object { $_.Kind -eq 'Asset' -and -not $assetsToCopy.Contains($_.RelativePath) }).Count
                    if ($unreferenced -gt 0) {
                        Add-PlaybookIssue -Context $ctx -Level Warning -Stage $stage -Code 'UnreferencedAssets' -Message "$unreferenced asset file(s) are not referenced by any page and were not published."
                    }
                }
                'SecretScan' {
                    $rules = Get-PlaybookSecretRules -Config $config
                    foreach ($page in $ctx.Pages) {
                        foreach ($finding in Find-PlaybookSecrets -Text $page.Text -Path $page.SourcePath -Rules $rules -Config $config) {
                            $ctx.Findings.Add($finding)
                            if ($finding.Allowlisted) { continue }
                            $level = if ($finding.Action -eq 'block') { 'Error' } else { 'Warning' }
                            Add-PlaybookIssue -Context $ctx -Level $level -Stage $stage -Code "Secret:$($finding.Rule)" -Path "$($finding.Path):$($finding.Line)" `
                                -Message "Fingerprint $($finding.Fingerprint), value $($finding.Preview)"
                        }
                    }
                }
                'Navigation' {
                    $pages = @($ctx.Pages)
                    if (-not ($pages | Where-Object TargetPath -eq 'index.md')) {
                        $homePage = New-PlaybookHomePage -SiteName $config.siteName -Pages $pages
                        [System.IO.File]::WriteAllText((Join-Path $ctx.Paths.Docs 'index.md'), $homePage, [System.Text.UTF8Encoding]::new($false))
                        $pages = @([pscustomobject]@{ SourcePath = 'index.md'; TargetPath = 'index.md'; Title = 'Home'; Text = $homePage }) + $pages
                    }
                    $nav = New-PlaybookNavYaml -Pages $pages -OrderLists (Get-PlaybookOrderLists -Inventory $ctx.Inventory)
                    $yaml = New-PlaybookMkDocsConfig -Config $config -NavYaml $nav
                    [System.IO.File]::WriteAllText($ctx.Paths.MkDocsConfig, $yaml, [System.Text.UTF8Encoding]::new($false))
                    [System.IO.File]::WriteAllText((Join-Path $ctx.Paths.Docs 'web.config'), (Get-PlaybookWebConfig), [System.Text.UTF8Encoding]::new($false))
                }
                'Build' {
                    Invoke-PlaybookBuild -Config $config -Context $ctx
                }
                'Diff' {
                    $deployed = Get-PlaybookDeployedManifest -Azure $config.azure -Slot 'production'
                    $ctx.Diff = Compare-PlaybookManifest -Current $ctx.Manifest -Deployed $deployed
                    Write-Host "  added $($ctx.Diff.Added.Count), changed $($ctx.Diff.Changed.Count), removed $($ctx.Diff.Removed.Count), unchanged $($ctx.Diff.Unchanged)"
                }
                'Preflight' {
                    $ctx.Preflight = @(Test-PlaybookPreflight -Config $config)
                    foreach ($c in $ctx.Preflight | Where-Object { -not $_.Passed }) {
                        Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'PreflightFailed' -Message "$($c.Check). $($c.Detail)"
                    }
                }
                'Index' {
                    if (-not $config.search.enabled) {
                        Write-Host '  search.enabled is false: skipped.'
                        $ctx.Index = [ordered]@{ Status = 'Disabled' }
                        break
                    }
                    if ($ctx.Diff.NoChanges -and -not $Force) {
                        Write-Host '  Content and index settings match production: nothing to index.'
                        $ctx.Index = [ordered]@{ Status = 'Skipped'; Reason = 'NoChanges'; IndexName = $ctx.Manifest.searchIndex }
                        break
                    }
                    $chunks = @(Get-PlaybookSearchChunks -Pages $ctx.Pages.ToArray() -Config $config)
                    Write-Host "  $($chunks.Count) chunks from $($ctx.Pages.Count) pages; target index $($ctx.Manifest.searchIndex), live index $(if ($ctx.Diff.DeployedIndex) { $ctx.Diff.DeployedIndex } else { '(none)' })"
                    if ($PSCmdlet.ShouldProcess("$($config.search.endpoint) index $($ctx.Manifest.searchIndex)", 'Build search index')) {
                        $ctx.Index = Publish-PlaybookSearchIndex -Config $config -Chunks $chunks -IndexName $ctx.Manifest.searchIndex -LiveIndexName $ctx.Diff.DeployedIndex
                        Write-Host "  $($ctx.Index.Chunks) documents: $($ctx.Index.Embedded) embedded, $($ctx.Index.Reused) reused from the live index"
                    }
                }
                'Evaluate' {
                    if (-not $config.search.enabled) {
                        Write-Host '  search.enabled is false: skipped.'
                        $ctx.Evaluation = [ordered]@{ Status = 'Disabled' }
                        break
                    }
                    if (-not $ctx.Index -or $ctx.Index.Status -ne 'Built') {
                        Write-Host '  No index was built in this run: nothing to evaluate.'
                        $ctx.Evaluation = [ordered]@{ Status = 'Skipped'; Reason = 'NoIndexBuilt' }
                        break
                    }
                    if (-not $config.evaluation.questionsPath) {
                        Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'NoEvaluationSet' -Message 'search.enabled is true but evaluation.questionsPath is not set.'
                        break
                    }
                    $questions = Read-PlaybookEvaluationSet -Path $config.evaluation.questionsPath
                    Write-Host "  $($questions.Count) questions against $($ctx.Index.IndexName)$(if (-not $config.evaluation.agentEndpoint) { '; no agent endpoint, retrieval only' })"
                    $ctx.Evaluation = Invoke-PlaybookEvaluation -Config $config -Questions $questions -IndexName $ctx.Index.IndexName
                    foreach ($m in $ctx.Evaluation.Metrics) {
                        Write-Host "  $($m.Metric): $(if ($m.Evaluated) { "$($m.Value) (threshold $($m.Comparison) $($m.Threshold))" } else { 'not evaluated' })"
                        if (-not $m.Evaluated) {
                            Add-PlaybookIssue -Context $ctx -Level Warning -Stage $stage -Code 'MetricNotEvaluated' -Message "$($m.Metric) was not evaluated: it needs the agent API (evaluation.agentEndpoint) and at least one question in its group."
                        }
                        elseif (-not $m.Passed) {
                            Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'EvaluationThreshold' -Message "$($m.Metric) is $($m.Value); required $($m.Comparison) $($m.Threshold)."
                        }
                    }
                }
                'Deploy' {
                    $azure = $config.azure
                    if ($ctx.Diff.NoChanges -and -not $Force) {
                        Write-Host '  Content hash matches production: nothing to deploy.'
                        $ctx.Deployment = [ordered]@{ Status = 'Skipped'; Reason = 'NoChanges' }
                    }
                    elseif ($PSCmdlet.ShouldProcess("$($azure.appName) (slot $($azure.slot), then swap to production)", 'Deploy playbook site')) {
                        $zip = Invoke-PlaybookZipDeploy -Azure $azure -ZipPath $ctx.Paths.Zip -Slot $azure.slot
                        $smoke = @(Test-PlaybookSmoke -Azure $azure -Slot $azure.slot -ExpectedHash $ctx.Manifest.contentHash)
                        $ctx.Deployment = [ordered]@{ Status = 'DeployedToSlot'; KuduDeploymentId = $zip.DeploymentId; SlotChecks = $smoke }
                        $failed = @($smoke | Where-Object { -not $_.Passed })
                        if ($failed.Count -gt 0) {
                            foreach ($c in $failed) { Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'SlotCheckFailed' -Message "$($c.Check). $($c.Detail)" }
                            break   # production untouched
                        }

                        Switch-AzWebAppSlot -ResourceGroupName $azure.resourceGroup -Name $azure.appName `
                            -SourceSlotName $azure.slot -DestinationSlotName 'production' -ErrorAction Stop | Out-Null
                        $after = @(Test-PlaybookSmoke -Azure $azure -Slot 'production' -ExpectedHash $ctx.Manifest.contentHash)
                        $ctx.Deployment.Status = 'Swapped'
                        $ctx.Deployment['ProductionChecks'] = $after
                        foreach ($c in $after | Where-Object { -not $_.Passed }) {
                            Add-PlaybookIssue -Context $ctx -Level Error -Stage $stage -Code 'ProductionCheckFailed' `
                                -Message "$($c.Check). $($c.Detail) Run Invoke-PlaybookRollback to swap back."
                        }
                    }
                    else { break }

                    # The agent follows the site only once the site is verified in production. On an unchanged
                    # release this still runs, which repairs an agent left behind by an earlier failed run.
                    if ($ctx.Errors.Count -gt $errorsBefore) { break }
                    if (-not $config.search.enabled) { break }
                    Invoke-PlaybookAgentRelease -Context $ctx -Config $config -IndexName $ctx.Manifest.searchIndex -Stage $stage
                }
            }

            $timer.Stop()
            $stageErrors = $ctx.Errors.Count - $errorsBefore
            $ctx.Stages.Add([pscustomobject]@{ Stage = $stage; Seconds = [Math]::Round($timer.Elapsed.TotalSeconds, 1); Errors = $stageErrors })
            Write-Host "[$stage] finished in $([Math]::Round($timer.Elapsed.TotalSeconds, 1)) s, $stageErrors error(s)"

            if ($ctx.Errors.Count -gt 0) {
                throw "Stage '$stage' failed with $($ctx.Errors.Count) error(s). Nothing was deployed past this point. See the report."
            }
        }

        $ctx.Result = if ($WhatIfPreference) { 'WhatIf' }
                      elseif ($Offline) { 'ValidatedOffline' }
                      elseif ($ctx.Deployment -and $ctx.Deployment.Status -eq 'Skipped') { 'NoChanges' }
                      elseif ($last -lt [array]::IndexOf($script:StageNames, 'Deploy')) { "StoppedAfter$StopAfter" }
                      else { 'Deployed' }
    }
    catch {
        $ctx.Result = 'Failed'
        if ($ctx.Errors.Count -eq 0) {
            Add-PlaybookIssue -Context $ctx -Level Error -Stage 'Run' -Code 'Exception' -Message $_.Exception.Message
        }
        throw
    }
    finally {
        Write-PlaybookReport -Context $ctx
        Write-Host "Result: $($ctx.Result). Report: $($ctx.Paths.Report)"
    }

    return [pscustomobject]@{
        Result      = $ctx.Result
        ContentHash = if ($ctx.Manifest) { $ctx.Manifest.contentHash } else { $null }
        Errors      = $ctx.Errors.Count
        Warnings    = $ctx.Warnings.Count
        ReportPath  = $ctx.Paths.Report
    }
}

function Invoke-PlaybookRollback {
    <#
    .SYNOPSIS
        Swaps production with the staging slot, which holds the previous release after a deploy.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][string]$ConfigPath)

    $config = Read-PlaybookConfig -Path $ConfigPath
    Assert-PlaybookAzureConfig -Config $config
    Assert-PlaybookAzureModules
    $azure = $config.azure

    $slotManifest = Get-PlaybookDeployedManifest -Azure $azure -Slot $azure.slot
    if (-not $slotManifest) { throw "Slot '$($azure.slot)' has no release to roll back to." }

    if ($PSCmdlet.ShouldProcess("$($azure.appName): restore release $($slotManifest.contentHash.Substring(0, 12)) from slot '$($azure.slot)'", 'Swap slots')) {
        Switch-AzWebAppSlot -ResourceGroupName $azure.resourceGroup -Name $azure.appName `
            -SourceSlotName $azure.slot -DestinationSlotName 'production' -ErrorAction Stop | Out-Null
        $checks = @(Test-PlaybookSmoke -Azure $azure -Slot 'production' -ExpectedHash $slotManifest.contentHash)
        $checks | Format-Table -AutoSize | Out-String | Write-Host
        if (@($checks | Where-Object { -not $_.Passed }).Count -gt 0) { throw 'Rollback swap completed but production checks failed.' }

        # Keep the agent on the same release as the site.
        if ($config.search.enabled -and $config.agent.appName -and $slotManifest.Contains('searchIndex')) {
            $switch = Switch-PlaybookAgentIndex -Config $config -IndexName $slotManifest.searchIndex -Confirm:$false
            Write-Host "Agent index: $($switch.Status) $($switch.Detail)"
            if ($switch.Status -eq 'Failed') {
                throw "The site was rolled back, but the agent was not switched to '$($slotManifest.searchIndex)' (it uses '$($switch.From)'). $($switch.Detail)"
            }
        }
    }
}

function Publish-PlaybookAgent {
    <#
    .SYNOPSIS
        Deploys an agent API package: zip deploy to the agent's staging slot, health check, swap, production health check.
    .DESCRIPTION
        Agent__LiveIndexName must be a slot setting (F9 check 14), so the swap changes the code and leaves
        production on its index. The production check confirms that the index it reports is unchanged.
    .PARAMETER ConfigPath
        Path to the JSON config file. Uses azure.* for the subscription and resource group, and agent.* for the app.
    .PARAMETER PackagePath
        Zip of the dotnet publish output.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$PackagePath)

    $config = Read-PlaybookConfig -Path $ConfigPath
    if (-not $config.agent.appName) { throw 'agent.appName is not set.' }
    Assert-PlaybookAzureConfig -Config $config
    Assert-PlaybookAzureModules
    if (-not (Test-Path -LiteralPath $PackagePath -PathType Leaf)) { throw "Package '$PackagePath' not found." }
    $agentAzure = Get-PlaybookAgentAzure -Config $config
    $audience = $config.evaluation.agentAudience
    $timeout = [int]$config.agent.healthTimeoutSeconds

    if (-not $PSCmdlet.ShouldProcess("$($agentAzure.appName) (slot $($agentAzure.slot), then swap to production)", 'Deploy agent API')) { return }
    $liveIndex = Get-PlaybookAgentIndex -Config $config
    $zip = Invoke-PlaybookZipDeploy -Azure $agentAzure -ZipPath (Resolve-Path -LiteralPath $PackagePath).ProviderPath -Slot $agentAzure.slot
    $slotHealth = Wait-PlaybookAgentIndex -Endpoint (Get-PlaybookAgentEndpoint -Config $config -Slot $agentAzure.slot) -Audience $audience -TimeoutSeconds $timeout
    Write-Host "Slot '$($agentAzure.slot)': $($slotHealth.Detail)"
    if (-not $slotHealth.Passed) { throw "The agent on slot '$($agentAzure.slot)' is not healthy; production was not changed. $($slotHealth.Detail)" }

    Switch-AzWebAppSlot -ResourceGroupName $agentAzure.resourceGroup -Name $agentAzure.appName `
        -SourceSlotName $agentAzure.slot -DestinationSlotName 'production' -ErrorAction Stop | Out-Null
    $productionHealth = Wait-PlaybookAgentIndex -Endpoint (Get-PlaybookAgentEndpoint -Config $config) -Audience $audience -IndexName $liveIndex -TimeoutSeconds $timeout
    Write-Host "Production: $($productionHealth.Detail)"
    if (-not $productionHealth.Passed) {
        throw ("The agent swap completed but production is not healthy on index '$liveIndex'. $($productionHealth.Detail) " +
            "Swap back with Switch-AzWebAppSlot -ResourceGroupName $($agentAzure.resourceGroup) -Name $($agentAzure.appName) -SourceSlotName $($agentAzure.slot) -DestinationSlotName production.")
    }
    return [pscustomobject]@{ KuduDeploymentId = $zip.DeploymentId; LiveIndexName = $liveIndex; Result = 'Deployed' }
}

#endregion

Export-ModuleMember -Function Publish-PlaybookSite, Invoke-PlaybookRollback, Publish-PlaybookAgent, ConvertTo-PlaybookSlug
