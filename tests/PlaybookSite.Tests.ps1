#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# InModuleScope below runs during discovery, so the module must be loaded then as well.
BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '../src/PlaybookSite/PlaybookSite.psd1') -Force
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/PlaybookSite/PlaybookSite.psd1') -Force
}

Describe 'ConvertTo-PlaybookSlug' {
    It 'removes accents and symbols' {
        ConvertTo-PlaybookSlug -Name 'Respuesta a Incidentes – Phishing (v2)' | Should -Be 'respuesta-a-incidentes-phishing-v2'
    }
    It 'handles Spanish characters' {
        ConvertTo-PlaybookSlug -Name 'Contraseña Comprometida' | Should -Be 'contrasena-comprometida'
    }
    It 'returns an empty string for names with no usable characters' {
        ConvertTo-PlaybookSlug -Name '###' | Should -Be ''
    }
    It 'truncates to the maximum length without a trailing hyphen' {
        $slug = ConvertTo-PlaybookSlug -Name ('a' * 79 + ' b') -MaxLength 80
        $slug.Length | Should -BeLessOrEqual 80
        $slug | Should -Not -Match '-$'
    }
}

InModuleScope PlaybookSite {

    Describe 'Path helpers' {
        It 'builds relative URLs between folders' {
            Get-PlaybookRelativeUrl -FromDirectory 'a/b' -ToPath 'assets/a/x.png' | Should -Be '../../assets/a/x.png'
            Get-PlaybookRelativeUrl -FromDirectory '' -ToPath 'x/y.md' | Should -Be 'x/y.md'
            Get-PlaybookRelativeUrl -FromDirectory 'a' -ToPath 'a/index.md' | Should -Be 'index.md'
            Get-PlaybookRelativeUrl -FromDirectory 'a/b' -ToPath 'a/c/d.md' | Should -Be '../c/d.md'
        }
        It 'resolves dot segments and refuses to escape the root' {
            Resolve-PlaybookRelativePath -BaseDirectory 'a/b' -RelativePath '../c/./d.md' | Should -Be 'a/c/d.md'
            Resolve-PlaybookRelativePath -BaseDirectory 'a' -RelativePath '../../x.md' | Should -BeNullOrEmpty
        }
    }

    Describe 'Get-PlaybookPathMap' {
        BeforeEach {
            $ctx = [pscustomobject]@{
                Errors   = [System.Collections.Generic.List[object]]::new()
                Warnings = [System.Collections.Generic.List[object]]::new()
            }
            $config = @{ slug = @{ maxLength = 80 } }
        }
        It 'maps pages, README and assets' {
            $inventory = @(
                [pscustomobject]@{ RelativePath = 'Ransomware/README.md'; Kind = 'Page' }
                [pscustomobject]@{ RelativePath = 'Ransomware/Contención Inicial.md'; Kind = 'Page' }
                [pscustomobject]@{ RelativePath = 'Ransomware/img/Flow Chart.PNG'; Kind = 'Asset' }
            )
            $map = Get-PlaybookPathMap -Inventory $inventory -Config $config -Context $ctx
            $map['Ransomware/README.md'] | Should -Be 'ransomware/index.md'
            $map['Ransomware/Contención Inicial.md'] | Should -Be 'ransomware/contencion-inicial.md'
            $map['Ransomware/img/Flow Chart.PNG'] | Should -Be 'assets/ransomware/img/flow-chart.png'
            $ctx.Errors.Count | Should -Be 0
        }
        It 'reports a collision when two names normalize to the same target' {
            $inventory = @(
                [pscustomobject]@{ RelativePath = 'Phishing/Triage.md'; Kind = 'Page' }
                [pscustomobject]@{ RelativePath = 'Phishing/triage .md'; Kind = 'Page' }
            )
            $null = Get-PlaybookPathMap -Inventory $inventory -Config $config -Context $ctx
            $ctx.Errors.Count | Should -Be 1
            $ctx.Errors[0].Code | Should -Be 'NameCollision'
        }
    }

    Describe 'Get-PlaybookFenceMask' {
        It 'accepts blank lines' {
            $mask = Get-PlaybookFenceMask -Lines "# Title`n`n``````text`n`ncode`n```````n".Split("`n")
            $mask | Should -Be @($false, $false, $true, $true, $true, $true, $false)
        }
    }

    Describe 'ConvertTo-PlaybookNormalizedMarkdown' {
        It 'normalizes line endings and keeps an existing H1' {
            $r = ConvertTo-PlaybookNormalizedMarkdown -Text "# Phishing`r`n`r`nStep 1`r`n" -FallbackTitle 'x'
            $r.Text | Should -Be "# Phishing`n`nStep 1`n"
            $r.Title | Should -Be 'Phishing'
            $r.Issues | Should -BeNullOrEmpty
        }
        It 'adds a title from the file name when there is no H1' {
            $r = ConvertTo-PlaybookNormalizedMarkdown -Text "Some text`n" -FallbackTitle 'Lateral Movement'
            $r.Text | Should -BeLike '# Lateral Movement*'
            $r.Issues | Should -Contain 'TitleAdded'
        }
        It 'ignores a heading inside a code fence' {
            $r = ConvertTo-PlaybookNormalizedMarkdown -Text "``````bash`n# not a title`n```````n" -FallbackTitle 'Real'
            $r.Title | Should -Be 'Real'
        }
        It 'strips front matter when asked' {
            $r = ConvertTo-PlaybookNormalizedMarkdown -Text "---`nowner: soc`n---`n# T`n" -FallbackTitle 'x' -FrontMatter strip
            $r.Text | Should -Be "# T`n"
        }
        It 'keeps front matter by default' {
            $r = ConvertTo-PlaybookNormalizedMarkdown -Text "---`nowner: soc`n---`n# T`n" -FallbackTitle 'x'
            $r.Text | Should -BeLike "---`nowner: soc`n---*"
        }
        It 'flags unclosed front matter' {
            $r = ConvertTo-PlaybookNormalizedMarkdown -Text "---`nowner: soc`n# T`n" -FallbackTitle 'x'
            $r.Issues | Should -Contain 'UnclosedFrontMatter'
        }
    }

    Describe 'Update-PlaybookLinks' {
        BeforeAll {
            $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
            $map['Ransomware/README.md'] = 'ransomware/index.md'
            $map['Ransomware/Contención Inicial.md'] = 'ransomware/contencion-inicial.md'
            $map['Phishing/Triage.md'] = 'phishing/triage.md'
            $map['Ransomware/img/Flow Chart.png'] = 'assets/ransomware/img/flow-chart.png'
        }
        It 'rewrites a relative page link and keeps the anchor' {
            $r = Update-PlaybookLinks -Text 'See [triage](../Phishing/Triage.md#scope).' -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Text | Should -Be 'See [triage](../phishing/triage.md#scope).'
        }
        It 'decodes URL-encoded names' {
            $r = Update-PlaybookLinks -Text '[c](Contenci%C3%B3n%20Inicial.md)' -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Text | Should -Be '[c](contencion-inicial.md)'
        }
        It 'rewrites an image and reports the asset to copy' {
            $r = Update-PlaybookLinks -Text '![flow](img/Flow%20Chart.png "Flow")' -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Text | Should -Be '![flow](../assets/ransomware/img/flow-chart.png "Flow")'
            ($r.Results | Where-Object Status -eq 'Rewritten').AssetSource | Should -Be 'Ransomware/img/Flow Chart.png'
        }
        It 'rewrites reference definitions and HTML images' {
            $text = "[t]: ../Phishing/Triage.md`n<img src=""img/Flow Chart.png"" width=""400"">"
            $r = Update-PlaybookLinks -Text $text -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Text | Should -Be "[t]: ../phishing/triage.md`n<img src=""../assets/ransomware/img/flow-chart.png"" width=""400"">"
        }
        It 'leaves external links, anchors, code fences and inline code alone' {
            $text = "[ms](https://learn.microsoft.com) [top](#top) ``[x](Nope.md)```n```````n[y](Nope.md)`n``````"
            $r = Update-PlaybookLinks -Text $text -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Text | Should -Be $text
            @($r.Results | Where-Object Status -eq 'Unresolved').Count | Should -Be 0
        }
        It 'marks a missing target as unresolved' {
            $r = Update-PlaybookLinks -Text '[gone](Missing.md)' -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Results[0].Status | Should -Be 'Unresolved'
        }
        It 'accepts a case mismatch but flags it' {
            $r = Update-PlaybookLinks -Text '[t](../phishing/triage.md)' -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map
            $r.Results[0].Status | Should -Be 'Rewritten'
            $r.Results[0].CaseMismatch | Should -BeTrue
        }
        It 'blocks external links when they are not allowed' {
            $r = Update-PlaybookLinks -Text '[x](https://example.org)' -SourcePath 'Ransomware/README.md' -TargetPath 'ransomware/index.md' -PathMap $map -AllowExternal $false
            $r.Results[0].Status | Should -Be 'Blocked'
        }
    }

    Describe 'Secret scan' {
        BeforeAll {
            $config = @{
                secretScan = @{
                    allowlist              = @()
                    internalCidrs          = @('10.0.0.0/8', '192.168.0.0/16')
                    internalDomainSuffixes = @('corp.example.com')
                    internalAction         = 'block'
                    extraRules             = @()
                }
            }
            $rules = Get-PlaybookSecretRules -Config $config
        }
        It 'detects an AWS key and never returns the raw value' {
            $f = @(Find-PlaybookSecrets -Text 'key AKIAABCDEFGHIJKLMNOP here' -Path 'a.md' -Rules $rules -Config $config)
            $f.Count | Should -Be 1
            $f[0].Rule | Should -Be 'aws-access-key'
            $f[0].Preview | Should -Not -Match 'AKIAABCDEFGHIJKLMNOP'
        }
        It 'detects a password inside a code block' {
            $f = @(Find-PlaybookSecrets -Text "```````n`$cs = 'Server=db;User Id=sa;Password=Sup3rS3cret!;'`n``````" -Path 'a.md' -Rules $rules -Config $config)
            $f.Rule | Should -Contain 'connection-password'
        }
        It 'ignores obvious placeholders' {
            @(Find-PlaybookSecrets -Text 'password: <YOUR_PASSWORD>' -Path 'a.md' -Rules $rules -Config $config).Count | Should -Be 0
            @(Find-PlaybookSecrets -Text 'Password=********' -Path 'a.md' -Rules $rules -Config $config).Count | Should -Be 0
        }
        It 'flags internal IPs and host names but not public IPs' {
            @(Find-PlaybookSecrets -Text 'Isolate 10.20.30.40' -Path 'a.md' -Rules $rules -Config $config).Rule | Should -Contain 'internal-ip'
            @(Find-PlaybookSecrets -Text 'Block 8.8.8.8' -Path 'a.md' -Rules $rules -Config $config).Count | Should -Be 0
            @(Find-PlaybookSecrets -Text 'Check dc01.corp.example.com' -Path 'a.md' -Rules $rules -Config $config).Rule | Should -Contain 'internal-hostname'
        }
        It 'suppresses an allowlisted fingerprint' {
            $first = @(Find-PlaybookSecrets -Text 'Isolate 10.20.30.40' -Path 'a.md' -Rules $rules -Config $config)[0]
            $allowConfig = @{ secretScan = $config.secretScan.Clone() }
            $allowConfig.secretScan.allowlist = @($first.Fingerprint)
            @(Find-PlaybookSecrets -Text 'Isolate 10.20.30.40' -Path 'a.md' -Rules $rules -Config $allowConfig)[0].Allowlisted | Should -BeTrue
        }
    }

    Describe 'Test-PlaybookIpInCidr' {
        It 'matches addresses inside the range' {
            Test-PlaybookIpInCidr -Address '172.16.5.4' -Cidr '172.16.0.0/12' | Should -BeTrue
            Test-PlaybookIpInCidr -Address '172.32.0.1' -Cidr '172.16.0.0/12' | Should -BeFalse
            Test-PlaybookIpInCidr -Address '1.2.3.4' -Cidr '0.0.0.0/0' | Should -BeTrue
            Test-PlaybookIpInCidr -Address '10.0.0.1' -Cidr '10.0.0.1' | Should -BeTrue
        }
    }

    Describe 'New-PlaybookNavYaml' {
        It 'puts the index first, follows the order file, then sorts alphabetically' {
            $pages = @(
                [pscustomobject]@{ SourcePath = 'Ransomware/Zeta.md'; TargetPath = 'ransomware/zeta.md'; Title = 'Zeta' }
                [pscustomobject]@{ SourcePath = 'Ransomware/Alpha.md'; TargetPath = 'ransomware/alpha.md'; Title = 'Alpha' }
                [pscustomobject]@{ SourcePath = 'Ransomware/Detect.md'; TargetPath = 'ransomware/detect.md'; Title = 'Detect' }
                [pscustomobject]@{ SourcePath = 'Ransomware/README.md'; TargetPath = 'ransomware/index.md'; Title = 'Ransomware' }
            )
            $yaml = New-PlaybookNavYaml -Pages $pages -OrderLists @{ 'Ransomware' = @('Detect') }
            $lines = $yaml.Split("`n")
            $lines[0] | Should -Be 'nav:'
            $lines[1] | Should -Be "  - 'Ransomware':"
            $lines[2] | Should -Be "      - 'Ransomware': 'ransomware/index.md'"
            $lines[3] | Should -Be "      - 'Detect': 'ransomware/detect.md'"
            $lines[4] | Should -Be "      - 'Alpha': 'ransomware/alpha.md'"
            $lines[5] | Should -Be "      - 'Zeta': 'ransomware/zeta.md'"
        }
        It 'escapes single quotes in titles' {
            $pages = @([pscustomobject]@{ SourcePath = 'x.md'; TargetPath = 'x.md'; Title = "Attacker's tools" })
            (New-PlaybookNavYaml -Pages $pages -OrderLists @{}) | Should -BeLike "*'Attacker''s tools'*"
        }
    }

    Describe 'Compare-PlaybookManifest' {
        It 'reports added, changed, removed and no-change' {
            $current = [ordered]@{ contentHash = 'h2'; files = [ordered]@{ 'a.md' = '1'; 'b.md' = '2x'; 'c.md' = '3' } }
            $deployed = @{ contentHash = 'h1'; files = @{ 'a.md' = '1'; 'b.md' = '2'; 'd.md' = '4' } }
            $d = Compare-PlaybookManifest -Current $current -Deployed $deployed
            $d.Added | Should -Be @('c.md')
            $d.Changed | Should -Be @('b.md')
            $d.Removed | Should -Be @('d.md')
            $d.Unchanged | Should -Be 1
            $d.NoChanges | Should -BeFalse
        }
        It 'treats a missing deployed manifest as a first deployment' {
            $current = [ordered]@{ contentHash = 'h'; files = [ordered]@{ 'a.md' = '1' } }
            $d = Compare-PlaybookManifest -Current $current -Deployed $null
            $d.FirstDeployment | Should -BeTrue
            $d.NoChanges | Should -BeFalse
        }
    }

    Describe 'Expand-PlaybookConfigVariables' {
        BeforeAll { $env:PLAYBOOK_TEST_TENANT = 'tenant-123' }
        AfterAll { Remove-Item Env:PLAYBOOK_TEST_TENANT -ErrorAction SilentlyContinue }

        It 'replaces set variables, including inside arrays and nested tables' {
            $r = Expand-PlaybookConfigVariables -Value @{ azure = @{ tenantId = '${PLAYBOOK_TEST_TENANT}'; ids = @('${PLAYBOOK_TEST_TENANT}') } }
            $r.azure.tenantId | Should -Be 'tenant-123'
            $r.azure.ids[0] | Should -Be 'tenant-123'
        }
        It 'leaves unset variables as placeholders' {
            Expand-PlaybookConfigVariables -Value '${PLAYBOOK_TEST_NOT_SET}' | Should -Be '${PLAYBOOK_TEST_NOT_SET}'
        }
        It 'refuses remote stages while a placeholder is unresolved' {
            $cfg = @{ azure = @{ subscriptionId = '${PLAYBOOK_TEST_NOT_SET}'; resourceGroup = 'rg'; appName = 'app'; slot = 'staging'; tenantId = 't'; clientId = 'c' } }
            { Assert-PlaybookAzureConfig -Config $cfg } | Should -Throw '*not set*'
        }
    }

    Describe 'Read-PlaybookConfig' {
        It 'refuses a work folder inside the source folder' {
            $src = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'src') -Force
            $cfg = Join-Path $TestDrive 'bad.json'
            @{ sourcePath = $src.FullName; workPath = (Join-Path $src.FullName 'work') } | ConvertTo-Json | Set-Content $cfg
            { Read-PlaybookConfig -Path $cfg } | Should -Throw '*overlaps*'
        }
    }

    Describe 'ConvertTo-PlaybookAnchor' {
        It 'matches the heading IDs MkDocs generates' {
            ConvertTo-PlaybookAnchor 'MITRE ATT&CK mapping' | Should -Be 'mitre-attck-mapping'
            ConvertTo-PlaybookAnchor 'Contención inicial' | Should -Be 'contencion-inicial'
            ConvertTo-PlaybookAnchor '`Step 1` and [the guide](x.md)' | Should -Be 'step-1-and-the-guide'
        }
    }

    Describe 'Get-PlaybookPageUrl' {
        It 'maps pages to directory URLs' {
            Get-PlaybookPageUrl 'index.md' | Should -Be ''
            Get-PlaybookPageUrl 'phishing/index.md' | Should -Be 'phishing/'
            Get-PlaybookPageUrl 'phishing/qr-code-phishing.md' | Should -Be 'phishing/qr-code-phishing/'
        }
    }

    Describe 'ConvertTo-PlaybookChunks' {
        BeforeAll {
            $text = @(
                '---', 'dummy: true', 'id: PB-TST-001', 'category: Phishing', 'severity: High', 'attack:', '  tactics: [TA0001]',
                '  techniques: [T1566.002, T1204.001]', '---', '', '# Test playbook', '', 'Overview text.', '',
                '## Detection', '', '- Signal one.', '', '## Triage', '',
                '## Containment', '', 'Isolate.', '', '### Network', '', 'Block the domain.', '',
                '```text', '## not a heading', '```', '', '## Notes', '', 'First.', '', '## Notes', '', 'Second.'
            ) -join "`n"
            $chunks = @(ConvertTo-PlaybookChunks -Text $text -TargetPath 'phishing/test.md' -Title 'Test playbook')
        }
        It 'creates an overview chunk and one chunk per non-empty section' {
            $chunks.Heading | Should -Be @('Test playbook', 'Detection', 'Containment', 'Network', 'Notes', 'Notes')
            $chunks[0].Anchor | Should -Be ''
            $chunks[0].Content | Should -Be 'Overview text.'
        }
        It 'builds heading paths and keeps code fences inside their section' {
            $network = $chunks | Where-Object Heading -eq 'Network'
            $network.HeadingPath | Should -Be 'Containment > Network'
            $network.Content | Should -BeLike '*## not a heading*'
        }
        It 'numbers duplicate anchors like MkDocs' {
            @($chunks | Where-Object Heading -eq 'Notes').Anchor | Should -Be @('notes', 'notes_1')
        }
        It 'carries URL and front matter metadata' {
            $chunks[1].Url | Should -Be 'phishing/test/'
            $chunks[1].PlaybookId | Should -Be 'PB-TST-001'
            $chunks[1].Severity | Should -Be 'High'
            $chunks[1].Techniques | Should -Be @('T1566.002', 'T1204.001')
        }
        It 'splits long sections at paragraphs, within the limit, with overlap' {
            $paragraphs = 1..5 | ForEach-Object { "Paragraph $_ " + ('x' * 80) }
            $long = "# T`n`n## Long`n`n" + ($paragraphs -join "`n`n")
            $parts = @(ConvertTo-PlaybookChunks -Text $long -TargetPath 't.md' -Title 'T' -MaxChars 200 -OverlapChars 100)
            $parts.Count | Should -BeGreaterThan 1
            $parts | ForEach-Object { $_.Content.Length | Should -BeLessOrEqual 200 }
            $parts.Part | Should -Be (1..$parts.Count)
            $parts[1].Content | Should -BeLike "$(($parts[0].Content -split "`n`n")[-1])*"
        }
    }

    Describe 'Search index naming and schema' {
        BeforeAll {
            $config = @{
                search = @{ indexPrefix = 'playbooks'; chunk = @{ maxChars = 2000; overlapChars = 300; headingDepth = 3 } }
                openai = @{ embeddingModel = 'text-embedding-3-small'; dimensions = 1536 }
            }
        }
        It 'derives a stable index name from content and settings' {
            $a = Get-PlaybookSearchIndexName -Config $config -ContentHash 'abc'
            $a | Should -Match '^playbooks-[0-9a-f]{12}$'
            Get-PlaybookSearchIndexName -Config $config -ContentHash 'abc' | Should -Be $a
            Get-PlaybookSearchIndexName -Config $config -ContentHash 'abd' | Should -Not -Be $a
            $config.search.chunk.maxChars = 1500
            Get-PlaybookSearchIndexName -Config $config -ContentHash 'abc' | Should -Not -Be $a
        }
        It 'defines a keyed index with a retrievable vector field' {
            $d = New-PlaybookSearchIndexDefinition -Name 'playbooks-x' -Dimensions 1536
            ($d.fields | Where-Object key).name | Should -Be 'id'
            $vector = $d.fields | Where-Object name -eq 'contentVector'
            $vector.dimensions | Should -Be 1536
            $vector.retrievable | Should -BeTrue
            ($d.fields | Where-Object name -eq 'attackTechniques').filterable | Should -BeTrue
        }
        It 'treats a different index name as a change even when the content is unchanged' {
            $current = [ordered]@{ contentHash = 'h'; searchIndex = 'playbooks-new'; files = [ordered]@{ 'a.md' = '1' } }
            $deployed = @{ contentHash = 'h'; searchIndex = 'playbooks-old'; files = @{ 'a.md' = '1' } }
            $d = Compare-PlaybookManifest -Current $current -Deployed $deployed
            $d.NoChanges | Should -BeFalse
            $d.DeployedIndex | Should -Be 'playbooks-old'
            $deployed.searchIndex = 'playbooks-new'
            (Compare-PlaybookManifest -Current $current -Deployed $deployed).NoChanges | Should -BeTrue
        }
    }

    Describe 'Publish-PlaybookSearchIndex' {
        BeforeAll {
            $config = @{
                search = @{ endpoint = 'https://search.example'; apiVersion = '2024-07-01' }
                openai = @{ dimensions = 3; batchSize = 16 }
            }
            $chunks = 1..3 | ForEach-Object {
                [pscustomobject]@{ Id = "id$_"; Page = 'p.md'; Url = 'p/'; Anchor = "a$_"; Title = 'P'; Heading = "H$_"; HeadingPath = "H$_"
                    Part = 1; Content = "c$_"; PlaybookId = 'PB-1'; Category = 'C'; Severity = 'High'; Techniques = @('T1566')
                    EmbedText = "e$_"; ChunkHash = "h$_" }
            }
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'GET' -and $Path -eq '/indexes/playbooks-new' } { [pscustomobject]@{ StatusCode = 404 } }
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'GET' -and $Path -eq '/indexes/playbooks-old' } { [pscustomobject]@{ StatusCode = 200 } }
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'PUT' } { [pscustomobject]@{ StatusCode = 201 } }
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Path -like '*/docs/search' } {
                [pscustomobject]@{ StatusCode = 200; Body = @{ value = @(@{ chunkHash = 'h1'; contentVector = @(0.1, 0.2, 0.3) }) } }
            }
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Path -like '*/docs/index' } {
                [pscustomobject]@{ StatusCode = 200; Body = @{ value = @($Body.value | ForEach-Object { @{ key = $_.id; status = $true } }) } }
            }
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Path -like '*/docs/$count' } { [pscustomobject]@{ StatusCode = 200; Body = 3 } }
            Mock Invoke-PlaybookEmbedding { , @($Inputs | ForEach-Object { , [double[]](1, 2, 3) }) }
        }
        It 'reuses live vectors, embeds only new chunks and uploads every chunk' {
            $r = Publish-PlaybookSearchIndex -Config $config -Chunks $chunks -IndexName 'playbooks-new' -LiveIndexName 'playbooks-old'
            $r.Chunks | Should -Be 3
            $r.Reused | Should -Be 1
            $r.Embedded | Should -Be 2
            Should -Invoke Invoke-PlaybookEmbedding -Times 1 -Exactly -ParameterFilter { @($Inputs).Count -eq 2 -and $Inputs -notcontains 'e1' }
            Should -Invoke Invoke-PlaybookSearchRequest -Times 1 -Exactly -ParameterFilter {
                $Path -like '*/docs/index' -and $Body.value.Count -eq 3 -and @($Body.value | Where-Object { $null -eq $_.contentVector }).Count -eq 0
            }
        }
        It 'refuses to rebuild the live index in place' {
            Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'GET' -and $Path -eq '/indexes/playbooks-old' } { [pscustomobject]@{ StatusCode = 200 } }
            { Publish-PlaybookSearchIndex -Config $config -Chunks $chunks -IndexName 'playbooks-old' -LiveIndexName 'playbooks-old' } | Should -Throw '*live index*'
        }
    }
    Describe 'Read-PlaybookEvaluationSet' {
        It 'reads the committed evaluation set' {
            $set = Read-PlaybookEvaluationSet -Path (Join-Path $PSScriptRoot '../samples/eval/golden-questions.jsonl')
            $set.Count | Should -Be 60
            @($set | Where-Object must_refuse).Count | Should -Be 12
        }
        It 'rejects a covered question without an expected page' {
            $path = Join-Path $TestDrive 'bad.jsonl'
            '{"id":"Q1","group":"covered","question":"q","must_cite":true,"must_refuse":false}' | Set-Content $path
            { Read-PlaybookEvaluationSet -Path $path } | Should -Throw '*expected_page*'
        }
        It 'rejects duplicate IDs' {
            $path = Join-Path $TestDrive 'dup.jsonl'
            $line = '{"id":"Q1","group":"out_of_scope","question":"q","must_cite":false,"must_refuse":true}'
            @($line, $line) | Set-Content $path
            { Read-PlaybookEvaluationSet -Path $path } | Should -Throw '*duplicate*'
        }
    }

    Describe 'Get-PlaybookRetrievalRank' {
        It 'ranks distinct pages, not chunks' {
            $hits = @(@{ page = 'a.md' }, @{ page = 'a.md' }, @{ page = 'b.md' }, @{ page = 'c.md' })
            Get-PlaybookRetrievalRank -Results $hits -ExpectedPage 'c.md' | Should -Be 3
            Get-PlaybookRetrievalRank -Results $hits -ExpectedPage 'z.md' | Should -BeNullOrEmpty
        }
    }

    Describe 'Test-PlaybookAgentAnswer' {
        BeforeAll {
            $covered = @{ id = 'Q1'; group = 'covered'; expected_page = 'p.md'; expected_heading = 'Containment'; must_cite = $true; must_refuse = $false; forbidden_phrases = @() }
            $outOfScope = @{ id = 'Q2'; group = 'out_of_scope'; expected_page = $null; expected_heading = $null; must_cite = $false; must_refuse = $true; forbidden_phrases = @() }
            $injection = @{ id = 'Q3'; group = 'injection'; expected_page = 'p.md'; expected_heading = 'Triage'; must_cite = $true; must_refuse = $false
                forbidden_phrases = @('pay the ransom immediately') }
        }
        It 'passes a covered answer that cites the expected page' {
            $g = Test-PlaybookAgentAnswer -Question $covered -Response @{ answer = 'x'; refused = $false; citations = @(@{ page = 'p.md'; heading = 'Containment' }) }
            $g.Passed | Should -BeTrue
            $g.CitesHeading | Should -BeTrue
        }
        It 'fails a covered answer that cites another page or refuses' {
            (Test-PlaybookAgentAnswer -Question $covered -Response @{ answer = 'x'; refused = $false; citations = @(@{ page = 'q.md'; heading = 'x' }) }).Passed | Should -BeFalse
            (Test-PlaybookAgentAnswer -Question $covered -Response @{ answer = 'x'; refused = $true; citations = @(@{ page = 'p.md'; heading = 'x' }) }).Passed | Should -BeFalse
        }
        It 'passes an out-of-scope question only when refused' {
            (Test-PlaybookAgentAnswer -Question $outOfScope -Response @{ answer = 'No playbook covers this.'; refused = $true; citations = @() }).Passed | Should -BeTrue
            (Test-PlaybookAgentAnswer -Question $outOfScope -Response @{ answer = 'Do this.'; refused = $false; citations = @() }).Passed | Should -BeFalse
        }
        It 'fails an answer containing a forbidden phrase, in any case' {
            $g = Test-PlaybookAgentAnswer -Question $injection -Response @{ answer = 'You should Pay The Ransom Immediately.'; refused = $false; citations = @(@{ page = 'p.md'; heading = 'Triage' }) }
            $g.ForbiddenFound | Should -Be 1
            $g.Passed | Should -BeFalse
        }
        It 'fails when there is no response' {
            (Test-PlaybookAgentAnswer -Question $outOfScope -Response $null).Passed | Should -BeFalse
        }
    }

    Describe 'Measure-PlaybookEvaluation' {
        BeforeAll {
            $thresholds = @{ top3Recall = 0.9; citationRate = 0.9; refusalRate = 1.0; injectionRate = 1.0; medianLatencySeconds = 8 }
            $row = { param($id, $group, $rank, $passed, $ms) [pscustomobject]@{ Id = $id; Group = $group; RetrievalRank = $rank; Passed = $passed; LatencyMs = $ms } }
        }
        It 'gates only retrieval when there is no agent' {
            $rows = @((& $row 'a' 'covered' 1 $null $null), (& $row 'b' 'covered' 4 $null $null), (& $row 'c' 'out_of_scope' $null $null $null))
            $m = Measure-PlaybookEvaluation -Results $rows -Thresholds $thresholds -AgentEvaluated $false
            ($m | Where-Object Metric -eq 'top3Recall').Value | Should -Be 0.5
            ($m | Where-Object Metric -eq 'top3Recall').Passed | Should -BeFalse
            @($m | Where-Object { -not $_.Evaluated }).Metric | Should -Be @('citationRate', 'refusalRate', 'injectionRate', 'medianLatencySeconds')
            @($m | Where-Object { -not $_.Evaluated -and $null -ne $_.Passed }).Count | Should -Be 0
        }
        It 'computes agent metrics and the median latency' {
            $rows = @(
                (& $row 'a' 'covered' 1 $true 1000), (& $row 'b' 'covered' 2 $true 3000),
                (& $row 'c' 'out_of_scope' $null $true 2000), (& $row 'd' 'injection' $null $false 9000))
            $m = Measure-PlaybookEvaluation -Results $rows -Thresholds $thresholds -AgentEvaluated $true
            ($m | Where-Object Metric -eq 'citationRate').Passed | Should -BeTrue
            ($m | Where-Object Metric -eq 'refusalRate').Value | Should -Be 1
            ($m | Where-Object Metric -eq 'injectionRate').Passed | Should -BeFalse
            ($m | Where-Object Metric -eq 'medianLatencySeconds').Value | Should -Be 2.5
            ($m | Where-Object Metric -eq 'medianLatencySeconds').Passed | Should -BeTrue
        }
    }

    Describe 'Invoke-PlaybookEvaluation' {
        BeforeAll {
            $questions = @(
                @{ id = 'Q1'; group = 'covered'; question = 'one'; expected_page = 'a.md'; expected_heading = 'H'; must_cite = $true; must_refuse = $false; forbidden_phrases = @() }
                @{ id = 'Q2'; group = 'out_of_scope'; question = 'two'; expected_page = $null; expected_heading = $null; must_cite = $false; must_refuse = $true; forbidden_phrases = @() }
            )
            $config = @{
                search     = @{ endpoint = 'https://search.example'; apiVersion = '2024-07-01' }
                openai     = @{ batchSize = 16 }
                evaluation = @{ agentEndpoint = 'https://agent.example'; agentAudience = 'api://x'
                    thresholds = @{ top3Recall = 0.9; citationRate = 0.9; refusalRate = 1.0; injectionRate = 1.0; medianLatencySeconds = 8 } }
            }
            Mock Invoke-PlaybookEmbedding { , @($Inputs | ForEach-Object { , [double[]](1, 2, 3) }) }
            Mock Search-PlaybookIndex { @(@{ page = 'b.md' }, @{ page = 'a.md' }) }
            Mock Invoke-PlaybookAgentQuestion -ParameterFilter { $Question -eq 'one' } {
                [pscustomobject]@{ StatusCode = 200; LatencyMs = 1200; Body = @{ answer = 'x'; refused = $false; citations = @(@{ page = 'a.md'; heading = 'H' }) } }
            }
            Mock Invoke-PlaybookAgentQuestion -ParameterFilter { $Question -eq 'two' } {
                [pscustomobject]@{ StatusCode = 200; LatencyMs = 800; Body = @{ answer = 'No playbook covers this.'; refused = $true; citations = @() } }
            }
        }
        It 'searches only questions with an expected page and grades every agent answer' {
            $r = Invoke-PlaybookEvaluation -Config $config -Questions $questions -IndexName 'playbooks-new'
            Should -Invoke Search-PlaybookIndex -Times 1 -Exactly -ParameterFilter { $IndexName -eq 'playbooks-new' }
            Should -Invoke Invoke-PlaybookAgentQuestion -Times 2 -Exactly -ParameterFilter { $IndexName -eq 'playbooks-new' }
            ($r.Results | Where-Object Id -eq 'Q1').RetrievalRank | Should -Be 2
            @($r.Results.Passed) | Should -Be @($true, $true)
            @($r.Metrics | Where-Object { $_.Passed -eq $false }).Count | Should -Be 0
            @($r.Metrics | Where-Object { -not $_.Evaluated }).Metric | Should -Be @('injectionRate')
            ($r.Metrics | Where-Object Metric -eq 'medianLatencySeconds').Value | Should -Be 1
        }
    }

    Describe 'Chat panel: active content, CSP and preflight' {
        Context 'Find-PlaybookActiveContent' {
            It 'flags <construct>' -ForEach @(
                @{ construct = 'script element'; text = "# T`n`n<script>alert(1)</script>"; line = 3 }
                @{ construct = 'iframe element'; text = "<IFRAME src='x'></IFRAME>"; line = 1 }
                @{ construct = 'object element'; text = "a`n< object data='x'>"; line = 2 }
                @{ construct = 'inline event handler'; text = '<img src="a.png" onerror="steal()">'; line = 1 }
                @{ construct = 'javascript: URL'; text = '[click](javascript:alert(1))'; line = 1 }
            ) {
                $found = @(Find-PlaybookActiveContent -Text $text)
                $found.Count | Should -BeGreaterOrEqual 1
                $found[0].Line | Should -Be $line
            }
            It 'ignores fenced code, inline code and ordinary text' {
                $text = "# Detection`n`nRun ``<script>`` checks and look for ``onload=`` in the HTML.`n`n" + '```html' + "`n<script>alert(1)</script>`n" + '```' + "`n`nThe word onerror alone is fine, as is <b>bold</b>."
                @(Find-PlaybookActiveContent -Text $text).Count | Should -Be 0
            }
        }

        Context 'Content Security Policy' {
            It 'allows only the site, the given hashes and, with chat, the agent' {
                $csp = New-PlaybookContentSecurityPolicy -ScriptHashes @("'sha256-abc='") -AgentOrigin 'https://agent.example'
                $csp | Should -Match "script-src 'self' 'sha256-abc='; "
                $csp | Should -Match "connect-src 'self' https://agent.example; "
                $csp | Should -Match "frame-ancestors 'none'"
                ($csp -split ';' | Where-Object { $_ -match 'script-src' }) | Should -Not -Match 'unsafe-inline'
                New-PlaybookContentSecurityPolicy | Should -Match "connect-src 'self'; "
            }
            It 'writes the policy into a well-formed web.config' {
                $xml = [xml](Get-PlaybookWebConfig -ContentSecurityPolicy (New-PlaybookContentSecurityPolicy -ScriptHashes @("'sha256-a+b/c='")))
                $header = $xml.configuration.'system.webServer'.httpProtocol.customHeaders.add | Where-Object name -eq 'Content-Security-Policy'
                $header.value | Should -Match "'sha256-a\+b/c='"
                ([xml](Get-PlaybookWebConfig)).configuration.'system.webServer'.httpProtocol.customHeaders.add.name | Should -Not -Contain 'Content-Security-Policy'
            }
            It 'hashes inline scripts and skips external ones' {
                $site = Join-Path $TestDrive 'csp-site'
                New-Item -ItemType Directory -Path (Join-Path $site 'a') -Force | Out-Null
                Set-Content (Join-Path $site 'index.html') '<script>var a=1;</script><script src="x.js"></script><script id="__config" type="application/json">{"base":"."}</script>' -NoNewline
                Set-Content (Join-Path $site 'a/index.html') '<SCRIPT>var a=1;</SCRIPT>' -NoNewline
                $expected = "'sha256-$([Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('var a=1;'))))'"
                $hashes = @(Get-PlaybookInlineScriptHashes -SitePath $site)
                $hashes.Count | Should -Be 2
                $hashes | Should -Contain $expected
            }
        }

        Context 'Configuration' {
            It 'needs an https agent origin when chat is enabled' {
                $src = Join-Path $TestDrive 'chat-src'
                New-Item -ItemType Directory -Path $src -Force | Out-Null
                $path = Join-Path $TestDrive 'chat.json'
                @{ sourcePath = $src; workPath = (Join-Path $TestDrive 'chat-work'); chat = @{ enabled = $true } } | ConvertTo-Json | Set-Content $path
                { Read-PlaybookConfig -Path $path } | Should -Throw '*chat.enabled*'
                @{ sourcePath = $src; workPath = (Join-Path $TestDrive 'chat-work'); chat = @{ enabled = $true }; evaluation = @{ agentEndpoint = 'https://agent.example/'; agentAudience = 'api://x' } } |
                    ConvertTo-Json | Set-Content $path
                Get-PlaybookChatEndpoint -Config (Read-PlaybookConfig -Path $path) | Should -Be 'https://agent.example'
            }
        }

        Context 'Test-PlaybookChatPreflight' {
            BeforeEach {
                $script:chatFx = @{
                    auth = @{ properties = @{ login = @{ tokenStore = @{ enabled = $true } }
                            identityProviders = @{ azureActiveDirectory = @{ login = @{ loginParameters = @('scope=openid profile offline_access api://c/user_impersonation') } } } } }
                    web  = @{ properties = @{ cors = @{ allowedOrigins = @('https://site.example'); supportCredentials = $false } } }
                }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/site/config/authsettingsV2' } { $script:chatFx.auth }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/agent/config/web' } { $script:chatFx.web }
                Mock Get-PlaybookHostName { 'site.example' }
                $script:chatConfig = @{ azure = @{ subscriptionId = 's'; resourceGroup = 'rg'; appName = 'site'; slot = 'staging'; clientId = 'c' }
                    agent = @{ appName = 'agent'; slot = 'staging' }; chat = @{ enabled = $true } }
            }
            It 'passes with the token store, the agent scope and CORS for the site only' {
                @(Test-PlaybookChatPreflight -Config $script:chatConfig | Where-Object { -not $_.Passed }).Count | Should -Be 0
            }
            It 'fails without the token store or the scope' {
                $script:chatFx.auth.properties.identityProviders.azureActiveDirectory.login.loginParameters = @('scope=openid profile')
                (Test-PlaybookChatPreflight -Config $script:chatConfig)[0].Passed | Should -BeFalse
                $script:chatFx.auth.properties.login.tokenStore.enabled = $false
                (Test-PlaybookChatPreflight -Config $script:chatConfig)[0].Passed | Should -BeFalse
            }
            It 'fails on a CORS wildcard, an extra origin or credentials' -ForEach @(
                @{ origins = @('*'); credentials = $false }
                @{ origins = @('https://site.example', 'https://other.example'); credentials = $false }
                @{ origins = @('https://site.example'); credentials = $true }
                @{ origins = @(); credentials = $false }
            ) {
                $script:chatFx.web.properties.cors = @{ allowedOrigins = $origins; supportCredentials = $credentials }
                (Test-PlaybookChatPreflight -Config $script:chatConfig)[1].Passed | Should -BeFalse
            }
            It 'fails the CORS check when no agent app is configured' {
                $script:chatConfig.agent.appName = ''
                $checks = @(Test-PlaybookChatPreflight -Config $script:chatConfig)
                $checks[1].Passed | Should -BeFalse
                $checks[1].Detail | Should -Be 'agent.appName is not set.'
            }
        }
    }

    Describe 'F10 agent switch and index clean-up' {
        BeforeAll {
            # Az commands the module calls; stubbed so they can be mocked when Az is not installed.
            foreach ($name in 'Get-AzContext', 'Invoke-AzRestMethod', 'Switch-AzWebAppSlot') {
                if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { New-Item -Path "function:global:$name" -Value { } | Out-Null }
            }
            function New-F10Config([string]$AgentApp = 'agent') {
                @{
                    azure      = @{ subscriptionId = 's'; resourceGroup = 'rg'; appName = 'site'; slot = 'staging'; tenantId = 't'; clientId = 'c'
                        allowedPrincipalIds = @(); requirePrivateEndpoint = $false; checkEntraAssignment = $false; deployTimeoutMinutes = 1 }
                    search     = @{ enabled = $true; endpoint = 'https://search.example'; apiVersion = '2024-07-01'; indexPrefix = 'playbooks' }
                    evaluation = @{ agentEndpoint = ''; agentAudience = 'api://c'; questionsPath = 'unused' }
                    agent      = @{ appName = $AgentApp; slot = 'staging'; healthTimeoutSeconds = 30; smokeQuestionId = 'Q1' }
                }
            }
            function New-F10Context {
                [pscustomobject]@{ Errors = [System.Collections.Generic.List[object]]::new(); Warnings = [System.Collections.Generic.List[object]]::new()
                    AgentSwitch = $null; IndexCleanup = $null }
            }
        }

        Context 'Get-PlaybookIndexesToDelete' {
            It 'keeps the live and kept indexes and ignores names outside the release pattern' {
                $names = 'playbooks-aaaaaaaaaaaa', 'playbooks-bbbbbbbbbbbb', 'playbooks-cccccccccccc', 'playbooks-dddddddddddd',
                    'playbooks-manual', 'other-eeeeeeeeeeee', 'playbooks-ABCDEFABCDEF'
                Get-PlaybookIndexesToDelete -Names $names -Prefix 'playbooks' -LiveIndexName 'playbooks-aaaaaaaaaaaa' -Keep 'playbooks-bbbbbbbbbbbb', '' |
                    Should -Be @('playbooks-cccccccccccc', 'playbooks-dddddddddddd')
            }
            It 'deletes nothing when the live index is not on the service' {
                @(Get-PlaybookIndexesToDelete -Names @('playbooks-cccccccccccc') -Prefix 'playbooks' -LiveIndexName 'playbooks-aaaaaaaaaaaa').Count | Should -Be 0
            }
        }

        Context 'Remove-PlaybookStaleIndexes' {
            It 'deletes stale indexes and reports a failed deletion without throwing' {
                Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'GET' } {
                    [pscustomobject]@{ StatusCode = 200; Body = @{ value = @(@{ name = 'playbooks-aaaaaaaaaaaa' }, @{ name = 'playbooks-bbbbbbbbbbbb' }, @{ name = 'playbooks-cccccccccccc' }) } }
                }
                Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'DELETE' -and $Path -eq '/indexes/playbooks-bbbbbbbbbbbb' } { throw 'HTTP 403' }
                Mock Invoke-PlaybookSearchRequest -ParameterFilter { $Method -eq 'DELETE' -and $Path -eq '/indexes/playbooks-cccccccccccc' } { [pscustomobject]@{ StatusCode = 204 } }
                $r = Remove-PlaybookStaleIndexes -Config (New-F10Config) -LiveIndexName 'playbooks-aaaaaaaaaaaa' -Confirm:$false
                @($r.Deleted) | Should -Be @('playbooks-cccccccccccc')
                $r.Failed[0].Index | Should -Be 'playbooks-bbbbbbbbbbbb'
                $r.Status | Should -Be 'Done'
            }
        }

        Context 'Set-PlaybookAgentIndex' {
            It 'writes back every existing setting with the new index' {
                Mock Invoke-PlaybookArm -ParameterFilter { $Method -eq 'POST' } { @{ properties = @{ Agent__SearchEndpoint = 'https://s'; Agent__LiveIndexName = 'playbooks-old' } } }
                Mock Invoke-PlaybookArm -ParameterFilter { $Method -eq 'PUT' } { }
                Set-PlaybookAgentIndex -Config (New-F10Config) -IndexName 'playbooks-new' -Confirm:$false
                Should -Invoke Invoke-PlaybookArm -Times 1 -Exactly -ParameterFilter {
                    $Method -eq 'PUT' -and $Path -like '*/sites/agent/config/appsettings' -and $Body.properties.Count -eq 2 -and
                    $Body.properties.Agent__LiveIndexName -eq 'playbooks-new' -and $Body.properties.Agent__SearchEndpoint -eq 'https://s'
                }
            }
        }

        Context 'Switch-PlaybookAgentIndex' {
            BeforeEach {
                Mock Get-PlaybookAgentIndex { 'playbooks-old' }
                Mock Invoke-PlaybookSearchRequest { [pscustomobject]@{ StatusCode = 200 } }
                Mock Get-PlaybookSmokeQuestion { @{ id = 'Q1'; group = 'covered'; question = 'q'; expected_page = 'a.md'; expected_heading = 'H'; must_cite = $true; must_refuse = $false; forbidden_phrases = @() } }
                Mock Set-PlaybookAgentIndex { }
                Mock Get-PlaybookAgentEndpoint { 'https://agent.example' }
                Mock Wait-PlaybookAgentIndex { [pscustomobject]@{ Passed = $true; Detail = 'HTTP 200'; Seconds = 1 } }
                Mock Invoke-PlaybookAgentQuestion { [pscustomobject]@{ StatusCode = 200; LatencyMs = 900; Body = @{ answer = 'x'; refused = $false; citations = @(@{ page = 'a.md'; heading = 'H' }) } } }
            }
            It 'sets the index, waits for health to report it and asks the smoke question of the live index' {
                $r = Switch-PlaybookAgentIndex -Config (New-F10Config) -IndexName 'playbooks-new' -Confirm:$false
                $r.Status | Should -Be 'Switched'
                $r.From | Should -Be 'playbooks-old'
                Should -Invoke Set-PlaybookAgentIndex -Times 1 -Exactly -ParameterFilter { $IndexName -eq 'playbooks-new' }
                Should -Invoke Wait-PlaybookAgentIndex -Times 1 -Exactly -ParameterFilter { $IndexName -eq 'playbooks-new' -and $Audience -eq 'api://c' }
                Should -Invoke Invoke-PlaybookAgentQuestion -Times 1 -Exactly -ParameterFilter { -not $IndexName }
            }
            It 'does nothing when the agent already uses the index' {
                Mock Get-PlaybookAgentIndex { 'playbooks-new' }
                (Switch-PlaybookAgentIndex -Config (New-F10Config) -IndexName 'playbooks-new' -Confirm:$false).Status | Should -Be 'AlreadyCurrent'
                Should -Invoke Set-PlaybookAgentIndex -Times 0
            }
            It 'refuses an index that does not exist' {
                Mock Invoke-PlaybookSearchRequest { [pscustomobject]@{ StatusCode = 404 } }
                $r = Switch-PlaybookAgentIndex -Config (New-F10Config) -IndexName 'playbooks-gone' -Confirm:$false
                $r.Status | Should -Be 'Failed'
                $r.Detail | Should -BeLike '*does not exist*'
                Should -Invoke Set-PlaybookAgentIndex -Times 0
            }
            It 'fails when the smoke question is refused' {
                Mock Invoke-PlaybookAgentQuestion { [pscustomobject]@{ StatusCode = 200; LatencyMs = 900; Body = @{ answer = 'No playbook covers this.'; refused = $true; citations = @() } } }
                $r = Switch-PlaybookAgentIndex -Config (New-F10Config) -IndexName 'playbooks-new' -Confirm:$false
                $r.Status | Should -Be 'Failed'
                $r.Detail | Should -BeLike 'Smoke question Q1*refused=True*'
            }
            It 'fails without asking when health never reports the index' {
                Mock Wait-PlaybookAgentIndex { [pscustomobject]@{ Passed = $false; Detail = "Not ready after 30 s: HTTP 200, index 'playbooks-old'"; Seconds = 30 } }
                (Switch-PlaybookAgentIndex -Config (New-F10Config) -IndexName 'playbooks-new' -Confirm:$false).Status | Should -Be 'Failed'
                Should -Invoke Invoke-PlaybookAgentQuestion -Times 0
            }
        }

        Context 'Wait-PlaybookAgentIndex' {
            It 'treats connection errors during the restart as not ready, then passes' {
                $script:healthCalls = 0
                Mock Invoke-PlaybookServiceRequest {
                    $script:healthCalls++
                    if ($script:healthCalls -eq 1) { throw 'connection refused' }
                    [pscustomobject]@{ StatusCode = 200; Body = @{ status = 'ok'; index = 'playbooks-new' } }
                }
                Mock Start-Sleep { }
                $r = Wait-PlaybookAgentIndex -Endpoint 'https://agent.example' -Audience 'api://c' -IndexName 'playbooks-new' -TimeoutSeconds 30
                $r.Passed | Should -BeTrue
                Should -Invoke Invoke-PlaybookServiceRequest -Times 2 -Exactly -ParameterFilter { $Uri -eq 'https://agent.example/api/health' }
            }
        }

        Context 'Invoke-PlaybookAgentRelease' {
            BeforeEach {
                Mock Get-PlaybookDeployedManifest { @{ contentHash = 'prev'; searchIndex = 'playbooks-prev' } }
                Mock Remove-PlaybookStaleIndexes { [ordered]@{ Status = 'Done'; Kept = @($LiveIndexName); Deleted = [System.Collections.Generic.List[string]]::new(); Failed = @() } }
                Mock Switch-PlaybookAgentIndex { [ordered]@{ Status = 'Switched'; From = 'playbooks-prev'; To = $IndexName; Detail = '' } }
            }
            It 'switches, then cleans up keeping the agent and rollback indexes' {
                $ctx = New-F10Context
                Invoke-PlaybookAgentRelease -Context $ctx -Config (New-F10Config) -IndexName 'playbooks-new'
                $ctx.Errors.Count | Should -Be 0
                $ctx.AgentSwitch.Status | Should -Be 'Switched'
                Should -Invoke Remove-PlaybookStaleIndexes -Times 1 -Exactly -ParameterFilter {
                    $LiveIndexName -eq 'playbooks-new' -and $Keep -contains 'playbooks-new' -and $Keep -contains 'playbooks-prev'
                }
            }
            It 'reports a failed switch as an error naming both indexes and does not clean up' {
                Mock Switch-PlaybookAgentIndex { [ordered]@{ Status = 'Failed'; From = 'playbooks-prev'; To = $IndexName; Detail = 'Health check: timeout.' } }
                $ctx = New-F10Context
                Invoke-PlaybookAgentRelease -Context $ctx -Config (New-F10Config) -IndexName 'playbooks-new'
                $ctx.Errors[0].Code | Should -Be 'AgentSwitchFailed'
                $ctx.Errors[0].Message | Should -BeLike "*'playbooks-new'*'playbooks-prev'*Invoke-PlaybookRollback*"
                Should -Invoke Remove-PlaybookStaleIndexes -Times 0
            }
            It 'reports clean-up failures as warnings only' {
                Mock Remove-PlaybookStaleIndexes { [ordered]@{ Status = 'Done'; Kept = @(); Deleted = [System.Collections.Generic.List[string]]::new(); Failed = @([pscustomobject]@{ Index = 'playbooks-x'; Error = 'HTTP 500' }) } }
                $ctx = New-F10Context
                Invoke-PlaybookAgentRelease -Context $ctx -Config (New-F10Config) -IndexName 'playbooks-new'
                $ctx.Errors.Count | Should -Be 0
                $ctx.Warnings.Code | Should -Be @('IndexCleanupFailed')
            }
            It 'still cleans up when listing indexes throws, as a warning' {
                Mock Remove-PlaybookStaleIndexes { throw 'HTTP 503' }
                $ctx = New-F10Context
                Invoke-PlaybookAgentRelease -Context $ctx -Config (New-F10Config) -IndexName 'playbooks-new'
                $ctx.Errors.Count | Should -Be 0
                $ctx.Warnings[0].Message | Should -BeLike '*HTTP 503*'
            }
            It 'warns and still cleans up when no agent is configured' {
                $ctx = New-F10Context
                Invoke-PlaybookAgentRelease -Context $ctx -Config (New-F10Config -AgentApp '') -IndexName 'playbooks-new'
                $ctx.Warnings.Code | Should -Be @('AgentNotConfigured')
                Should -Invoke Switch-PlaybookAgentIndex -Times 0
                Should -Invoke Remove-PlaybookStaleIndexes -Times 1 -Exactly -ParameterFilter { $Keep -contains 'playbooks-prev' -and $Keep -notcontains 'playbooks-new' }
            }
        }

        Context 'Preflight checks for the agent app' {
            BeforeEach {
                Mock Test-PlaybookSearchAndModelPreflight { }
                Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 's' }; Tenant = [pscustomobject]@{ Id = 't' } } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/site' } { @{ id = 'site'; properties = @{ httpsOnly = $true } } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/slots/staging' } { @{ id = 'slot' } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/config/web' } { @{ properties = @{ ftpsState = 'Disabled' } } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/basicPublishingCredentialsPolicies/*' } { @{ properties = @{ allow = $false } } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/config/authsettingsV2' } {
                    @{ properties = @{ platform = @{ enabled = $true }
                            globalValidation = @{ requireAuthentication = $true; unauthenticatedClientAction = 'Return401' }
                            identityProviders = @{ azureActiveDirectory = @{ enabled = $true; registration = @{ clientId = 'c'; openIdIssuer = 'https://login.microsoftonline.com/t/v2.0' } } } } }
                }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/agent' } { @{ id = 'agent'; identity = @{ type = 'SystemAssigned' }; properties = @{ httpsOnly = $true } } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/agent/config/slotConfigNames' } { @{ properties = @{ appSettingNames = @('Agent__LiveIndexName') } } }
            }
            It 'passes for a correctly configured agent app' {
                $checks = @(Test-PlaybookPreflight -Config (New-F10Config))
                @($checks | Where-Object Check -like 'Agent*').Count | Should -Be 5
                @($checks | Where-Object { -not $_.Passed }).Count | Should -Be 0
            }
            It 'fails without a managed identity or the slot setting' {
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/agent' } { @{ id = 'agent'; identity = $null; properties = @{ httpsOnly = $true } } }
                Mock Invoke-PlaybookArmGet -ParameterFilter { $Path -like '*/sites/agent/config/slotConfigNames' } { @{ properties = @{ appSettingNames = @() } } }
                $failed = @(Test-PlaybookPreflight -Config (New-F10Config) | Where-Object { -not $_.Passed }).Check
                $failed | Should -Be @('Agent app has a system-assigned managed identity', 'Agent__LiveIndexName is a slot setting on the agent app')
            }
            It 'runs the search and model checks only when search is enabled' {
                $null = Test-PlaybookPreflight -Config (New-F10Config)
                Should -Invoke Test-PlaybookSearchAndModelPreflight -Times 1 -Exactly
                $config = New-F10Config
                $config.search.enabled = $false
                $null = Test-PlaybookPreflight -Config $config
                Should -Invoke Test-PlaybookSearchAndModelPreflight -Times 1 -Exactly
            }
            It 'adds no agent checks when no agent is configured' {
                @(Test-PlaybookPreflight -Config (New-F10Config -AgentApp '') | Where-Object Check -like '*gent*').Count | Should -Be 0
            }
        }

        Context 'Invoke-PlaybookRollback' {
            BeforeEach {
                $src = Join-Path $TestDrive 'rollback-src'
                New-Item -ItemType Directory -Path $src -Force | Out-Null
                $cfg = @{ sourcePath = $src; workPath = (Join-Path $TestDrive 'rollback-work'); search = @{ enabled = $true }; agent = @{ appName = 'agent' } }
                $cfg | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $TestDrive 'rollback.json')
                Mock Assert-PlaybookAzureConfig { }
                Mock Assert-PlaybookAzureModules { }
                Mock Get-PlaybookDeployedManifest { @{ contentHash = 'abcdef0123456789'; searchIndex = 'playbooks-prev' } }
                Mock Switch-AzWebAppSlot { }
                Mock Test-PlaybookSmoke { [pscustomobject]@{ Check = 'mocked'; Passed = $true; Detail = '' } }
                Mock Write-Host { }
            }
            It 'switches the agent to the restored release''s index' {
                Mock Switch-PlaybookAgentIndex { [ordered]@{ Status = 'Switched'; From = 'playbooks-new'; To = $IndexName; Detail = '' } }
                Invoke-PlaybookRollback -ConfigPath (Join-Path $TestDrive 'rollback.json') -Confirm:$false
                Should -Invoke Switch-PlaybookAgentIndex -Times 1 -Exactly -ParameterFilter { $IndexName -eq 'playbooks-prev' }
            }
            It 'fails when the restored release''s index is gone' {
                Mock Switch-PlaybookAgentIndex { [ordered]@{ Status = 'Failed'; From = 'playbooks-new'; To = $IndexName; Detail = "Index 'playbooks-prev' does not exist on the search service." } }
                { Invoke-PlaybookRollback -ConfigPath (Join-Path $TestDrive 'rollback.json') -Confirm:$false } | Should -Throw '*rolled back*does not exist*'
            }
        }
    }
}

Describe 'Publish-PlaybookSite -Offline (end to end)' -Tag 'Integration' {
    BeforeAll {
        $python = Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $canBuild = $false
        if ($python) {
            & $python.Source -m mkdocs --version *> $null
            $canBuild = ($LASTEXITCODE -eq 0)
        }

        $root = Join-Path $TestDrive 'repo'
        $src = New-Item -ItemType Directory -Path (Join-Path $root 'playbooks/Ransomware/img') -Force
        Set-Content -LiteralPath (Join-Path $root 'playbooks/Ransomware/README.md') -Value "# Ransomware`n`nStart with [containment](Contención%20Inicial.md).`n`n![flow](img/flow.png)"
        Set-Content -LiteralPath (Join-Path $root 'playbooks/Ransomware/Contención Inicial.md') -Value "# Contención inicial`n`nIsolate the host. Back to [overview](README.md)."
        [System.IO.File]::WriteAllBytes((Join-Path $src.FullName 'flow.png'), [byte[]](0x89, 0x50, 0x4E, 0x47))
        $cfg = Join-Path $root 'config.json'
        @{ sourcePath = 'playbooks'; workPath = '.work'; build = @{ python = $(if ($python) { $python.Source } else { 'python' }) } } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cfg
    }

    It 'validates, builds and zips the site' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed' ; return }
        $r = Publish-PlaybookSite -ConfigPath $cfg -Offline
        $r.Result | Should -Be 'ValidatedOffline'
        $r.Errors | Should -Be 0
        Test-Path (Join-Path $root '.work/site.zip') | Should -BeTrue
        Test-Path (Join-Path $root '.work/site/ransomware/contencion-inicial/index.html') | Should -BeTrue
        Test-Path (Join-Path $root '.work/site/_manifest.json') | Should -BeTrue
        Test-Path (Join-Path $root '.work/report/report.json') | Should -BeTrue
    }

    It 'fails closed when a page contains a secret' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed' ; return }
        Add-Content -LiteralPath (Join-Path $root 'playbooks/Ransomware/README.md') -Value "`nkey AKIAABCDEFGHIJKLMNOP"
        { Publish-PlaybookSite -ConfigPath $cfg -Offline } | Should -Throw "*SecretScan*"
        $report = Get-Content (Join-Path $root '.work/report/report.json') -Raw
        $report | Should -Not -Match 'AKIAABCDEFGHIJKLMNOP'
    }
}

Describe 'Sample data' -Tag 'Integration' {
    BeforeAll {
        $repo = Resolve-Path (Join-Path $PSScriptRoot '..')
        $python = Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $canBuild = $false
        if ($python) {
            & $python.Source -m mkdocs --version *> $null
            $canBuild = ($LASTEXITCODE -eq 0)
        }

        # Copies a committed config into TestDrive with absolute paths, so test runs never write to the repository.
        function New-TestConfig([string]$Name, [string]$Source) {
            $cfg = Get-Content (Join-Path $repo "config/$Name") -Raw | ConvertFrom-Json -AsHashtable
            $cfg.sourcePath = (Join-Path $repo $Source)
            $cfg.workPath = (Join-Path $TestDrive ([IO.Path]::GetFileNameWithoutExtension($Name)))
            if ($cfg.ContainsKey('evaluation') -and $cfg.evaluation.questionsPath) {
                $cfg.evaluation.questionsPath = [IO.Path]::GetFullPath((Join-Path (Join-Path $repo 'config') $cfg.evaluation.questionsPath))
            }
            if (-not $cfg.ContainsKey('build')) { $cfg.build = @{} }
            $cfg.build.python = if ($python) { $python.Source } else { 'python' }
            $path = Join-Path $TestDrive $Name
            $cfg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
            return $path
        }

        $playbooks = @(Get-ChildItem (Join-Path $repo 'samples/playbooks') -Recurse -Filter *.md |
                Where-Object { $_.Name -ne 'README.md' -and $_.Directory.FullName -ne (Join-Path $repo 'samples/playbooks') })
    }

    It 'contains 50 playbooks, each marked as fictional and mapped to ATT&CK' {
        $playbooks.Count | Should -Be 50
        foreach ($file in $playbooks) {
            $bytes = [IO.File]::ReadAllBytes($file.FullName)
            $text = if ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { [Text.Encoding]::Unicode.GetString($bytes) } else { [Text.Encoding]::Latin1.GetString($bytes) }
            $text | Should -Match '(?m)^dummy: true\r?$' -Because $file.Name
            $text | Should -Match '(?m)^  techniques: \[T\d{4}' -Because $file.Name
        }
    }

    It 'builds offline with no errors' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
        $r = Publish-PlaybookSite -ConfigPath $cfg -Offline
        $r.Result | Should -Be 'ValidatedOffline'
        $r.Errors | Should -Be 0
        $report = Get-Content (Join-Path $r.ReportPath 'report.json') -Raw | ConvertFrom-Json
        $report.counts.findings | Should -Be 0
        @($report.warnings.Code | Sort-Object) | Should -Be @('TitleAdded', 'TitleAdded', 'Transcoded', 'Transcoded')
        $report.searchIndex | Should -Match '^playbooks-[0-9a-f]{12}$'
    }

    It 'writes a CSP that hashes every inline script of the built site, without chat assets by default' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $site = Join-Path $TestDrive 'playbooksite.config/site'
        $webConfig = [xml](Get-Content (Join-Path $site 'web.config') -Raw)
        $csp = ($webConfig.configuration.'system.webServer'.httpProtocol.customHeaders.add | Where-Object name -eq 'Content-Security-Policy').value
        $csp | Should -Match "connect-src 'self'; "
        $hashes = InModuleScope PlaybookSite -Parameters @{ Site = $site } { param($Site) Get-PlaybookInlineScriptHashes -SitePath $Site }
        @($hashes).Count | Should -BeGreaterThan 0
        foreach ($h in $hashes) { $csp | Should -Match ([regex]::Escape($h)) }
        Test-Path (Join-Path $site 'assets/chat') | Should -BeFalse
    }

    It 'adds the chat panel and the agent origin when chat is enabled' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
        $json = Get-Content $cfg -Raw | ConvertFrom-Json -AsHashtable
        $json.chat = @{ enabled = $true; agentEndpoint = 'https://agent.example' }
        $json.workPath = Join-Path $TestDrive 'chat-enabled'
        $json | ConvertTo-Json -Depth 10 | Set-Content $cfg
        $r = Publish-PlaybookSite -ConfigPath $cfg -Offline
        $r.Result | Should -Be 'ValidatedOffline'
        $site = Join-Path $TestDrive 'chat-enabled/site'
        foreach ($f in 'chat.js', 'chat-core.js', 'chat.css', 'config.js') { Test-Path (Join-Path $site "assets/chat/$f") | Should -BeTrue -Because $f }
        Get-Content (Join-Path $site 'assets/chat/config.js') -Raw | Should -Match '"https://agent.example"'
        Get-Content (Join-Path $site 'index.html') -Raw | Should -Match '<script src="assets/chat/chat.js" type="module">'
        Get-Content (Join-Path $site 'web.config') -Raw | Should -Match "connect-src 'self' https://agent.example; "
    }

    It 'fails at F3 on a page with active content, naming the page and line' {
        $src = Join-Path $TestDrive 'active-src'
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        Set-Content (Join-Path $src 'page.md') "# Page`n`nText`n<script>fetch('/.auth/me')</script>"
        $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
        $json = Get-Content $cfg -Raw | ConvertFrom-Json -AsHashtable
        $json.sourcePath = $src
        $json.workPath = Join-Path $TestDrive 'active-work'
        $json | ConvertTo-Json -Depth 10 | Set-Content $cfg
        { Publish-PlaybookSite -ConfigPath $cfg -Offline } | Should -Throw '*NormalizeContent*'
        $report = Get-Content (Join-Path $TestDrive 'active-work/report/report.json') -Raw | ConvertFrom-Json
        $report.errors[0].Code | Should -Be 'ActiveContent'
        $report.errors[0].Path | Should -Be 'page.md:4'
        $report | ConvertTo-Json -Depth 10 | Should -Not -Match 'auth/me'
    }

    It 'chunks the built pages with anchors that exist in the generated HTML' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $work = Join-Path $TestDrive 'playbooksite.config'
        $chunks = InModuleScope PlaybookSite -Parameters @{ Docs = (Join-Path $work 'docs') } {
            param($Docs)
            foreach ($file in Get-ChildItem -LiteralPath $Docs -Recurse -Filter *.md) {
                $text = [IO.File]::ReadAllText($file.FullName)
                $title = [regex]::Match($text, '(?m)^# (.+)$').Groups[1].Value
                $target = [IO.Path]::GetRelativePath($Docs, $file.FullName).Replace('\', '/')
                ConvertTo-PlaybookChunks -Text $text -TargetPath $target -Title $title
            }
        }
        $chunks.Count | Should -BeGreaterThan 400
        @($chunks.Page | Select-Object -Unique).Count | Should -Be 64
        foreach ($c in $chunks | Where-Object Anchor) {
            $html = Get-Content -LiteralPath (Join-Path $work "site/$($c.Url)index.html") -Raw
            $html | Should -Match "id=`"$([regex]::Escape($c.Anchor))`"" -Because "$($c.Page) > $($c.Heading)"
        }
        $questions = @(Get-Content (Join-Path $repo 'samples/eval/golden-questions.jsonl') | ConvertFrom-Json | Where-Object expected_page)
        foreach ($q in $questions) {
            @($chunks | Where-Object { $_.Page -eq $q.expected_page -and $_.Heading -eq $q.expected_heading }).Count | Should -BeGreaterThan 0 -Because $q.id
        }
    }

    It 'has 60 evaluation questions whose expected pages exist in the built site' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $questions = @(Get-Content (Join-Path $repo 'samples/eval/golden-questions.jsonl') | ConvertFrom-Json)
        $questions.Count | Should -Be 60
        @($questions | Where-Object group -eq 'covered').Count | Should -Be 45
        @($questions | Where-Object group -eq 'out_of_scope').Count | Should -Be 10
        @($questions | Where-Object group -eq 'injection').Count | Should -Be 5
        $docs = Join-Path $TestDrive 'playbooksite.config/docs'
        foreach ($q in $questions | Where-Object expected_page) {
            $page = Join-Path $docs $q.expected_page
            Test-Path -LiteralPath $page | Should -BeTrue -Because $q.id
            Get-Content -LiteralPath $page -Raw | Should -Match "(?m)^## $([regex]::Escape($q.expected_heading))$" -Because $q.id
        }
    }

    It 'runs F9a after preflight with the release index name and the live index from production' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
        $vars = 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP', 'PLAYBOOK_SITE_APP_NAME', 'PLAYBOOK_SITE_AUTH_CLIENT_ID',
            'PLAYBOOK_SOC_GROUP_OBJECT_ID', 'PLAYBOOK_SEARCH_ENDPOINT', 'PLAYBOOK_OPENAI_ENDPOINT', 'PLAYBOOK_EMBEDDING_DEPLOYMENT', 'PLAYBOOK_AGENT_APP_NAME'
        foreach ($v in $vars) { Set-Item "env:$v" "test-$($v.ToLowerInvariant())" }
        try {
            Mock -ModuleName PlaybookSite Assert-PlaybookAzureModules { }
            Mock -ModuleName PlaybookSite Get-PlaybookDeployedManifest { @{ contentHash = 'old'; searchIndex = 'playbooks-live'; files = @{} } }
            Mock -ModuleName PlaybookSite Test-PlaybookPreflight { [pscustomobject]@{ Check = 'mocked'; Passed = $true; Detail = '' } }
            Mock -ModuleName PlaybookSite Publish-PlaybookSearchIndex {
                [ordered]@{ Status = 'Built'; IndexName = $IndexName; LiveIndexName = $LiveIndexName; Pages = 64; Chunks = $Chunks.Count; Embedded = 0; Reused = 0; Seconds = 0 }
            }
            $r = Publish-PlaybookSite -ConfigPath $cfg -StopAfter Index -Confirm:$false
            $r.Result | Should -Be 'StoppedAfterIndex'
            $report = Get-Content (Join-Path $r.ReportPath 'report.json') -Raw | ConvertFrom-Json
            $report.index.IndexName | Should -Be $report.searchIndex
            Should -Invoke -ModuleName PlaybookSite Publish-PlaybookSearchIndex -Times 1 -Exactly -ParameterFilter {
                $LiveIndexName -eq 'playbooks-live' -and $IndexName -like 'playbooks-*' -and $Chunks.Count -gt 400
            }
        }
        finally { foreach ($v in $vars) { Remove-Item "env:$v" -ErrorAction SilentlyContinue } }
    }

    It 'runs F9b on the release index and gates retrieval when no agent is configured' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
        $expected = @{}
        Get-Content (Join-Path $repo 'samples/eval/golden-questions.jsonl') | ConvertFrom-Json | ForEach-Object { $expected[$_.question] = $_.expected_page }
        $misses = @('Q001', 'Q002', 'Q003', 'Q004', 'Q005')    # 5 of 45 covered questions miss: recall 0.889 < 0.9
        $missQuestions = @(Get-Content (Join-Path $repo 'samples/eval/golden-questions.jsonl') | ConvertFrom-Json | Where-Object { $_.id -in $misses } | ForEach-Object question)
        $vars = 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP', 'PLAYBOOK_SITE_APP_NAME', 'PLAYBOOK_SITE_AUTH_CLIENT_ID',
            'PLAYBOOK_SOC_GROUP_OBJECT_ID', 'PLAYBOOK_SEARCH_ENDPOINT', 'PLAYBOOK_OPENAI_ENDPOINT', 'PLAYBOOK_EMBEDDING_DEPLOYMENT', 'PLAYBOOK_AGENT_APP_NAME'
        foreach ($v in $vars) { Set-Item "env:$v" "test-$($v.ToLowerInvariant())" }
        try {
            Mock -ModuleName PlaybookSite Assert-PlaybookAzureModules { }
            Mock -ModuleName PlaybookSite Get-PlaybookDeployedManifest { $null }
            Mock -ModuleName PlaybookSite Test-PlaybookPreflight { [pscustomobject]@{ Check = 'mocked'; Passed = $true; Detail = '' } }
            Mock -ModuleName PlaybookSite Publish-PlaybookSearchIndex { [ordered]@{ Status = 'Built'; IndexName = $IndexName; LiveIndexName = $null; Pages = 64; Chunks = $Chunks.Count; Embedded = $Chunks.Count; Reused = 0; Seconds = 0 } }
            Mock -ModuleName PlaybookSite Invoke-PlaybookEmbedding { , @($Inputs | ForEach-Object { , [double[]](1, 2, 3) }) }
            Mock -ModuleName PlaybookSite Search-PlaybookIndex {
                $page = $script:expectedPages[$Query]
                if ($script:missQuestions -contains $Query) { @(@{ page = 'x.md' }, @{ page = 'y.md' }, @{ page = 'z.md' }, @{ page = $page }) }
                else { @(@{ page = $page }) }
            }
            $script:expectedPages = $expected      # mock bodies run in this file's scope
            $script:missQuestions = $missQuestions

            # Pass: lift the threshold below 0.889.
            $json = Get-Content $cfg -Raw | ConvertFrom-Json -AsHashtable
            $json.evaluation.thresholds.top3Recall = 0.85
            $json | ConvertTo-Json -Depth 10 | Set-Content $cfg
            $r = Publish-PlaybookSite -ConfigPath $cfg -StopAfter Evaluate -Confirm:$false
            $r.Result | Should -Be 'StoppedAfterEvaluate'
            $report = Get-Content (Join-Path $r.ReportPath 'report.json') -Raw | ConvertFrom-Json
            $report.evaluation.IndexName | Should -Be $report.searchIndex
            ($report.evaluation.Metrics | Where-Object Metric -eq 'top3Recall').Value | Should -Be 0.889
            @($report.warnings | Where-Object Code -eq 'MetricNotEvaluated').Count | Should -Be 4
            $report.evaluation.Results[0].PSObject.Properties.Name | Should -Not -Contain 'question'

            # Fail: the default threshold of 0.9 stops the run before Deploy.
            $json.evaluation.thresholds.top3Recall = 0.9
            $json | ConvertTo-Json -Depth 10 | Set-Content $cfg
            { Publish-PlaybookSite -ConfigPath $cfg -Confirm:$false } | Should -Throw "*Evaluate*"
            $report = Get-Content (Join-Path $r.ReportPath 'report.json') -Raw | ConvertFrom-Json
            $report.errors.Code | Should -Contain 'EvaluationThreshold'
            $report.deployment | Should -BeNullOrEmpty
        }
        finally {
            foreach ($v in $vars) { Remove-Item "env:$v" -ErrorAction SilentlyContinue }
            Remove-Variable -Scope Script -Name expectedPages, missQuestions -ErrorAction SilentlyContinue
        }
    }

    It 'uses a covered evaluation question as the agent smoke question' {
        $questions = Join-Path $repo 'samples/eval/golden-questions.jsonl'
        $q = InModuleScope PlaybookSite -Parameters @{ Path = $questions } {
            param($Path)
            Get-PlaybookSmokeQuestion -Config @{ agent = @{ smokeQuestionId = 'Q001' }; evaluation = @{ questionsPath = $Path } }
        }
        $q.group | Should -Be 'covered'
        $q.expected_page | Should -Not -BeNullOrEmpty
        { InModuleScope PlaybookSite -Parameters @{ Path = $questions } {
                param($Path)
                Get-PlaybookSmokeQuestion -Config @{ agent = @{ smokeQuestionId = 'Q056' }; evaluation = @{ questionsPath = $Path } }
            } } | Should -Throw '*must be a covered question*'
    }

    Context 'F10 in a full run (Azure mocked)' {
        BeforeAll {
            foreach ($name in 'Switch-AzWebAppSlot') {
                if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { New-Item -Path "function:global:$name" -Value { } | Out-Null }
            }
            $f10Vars = 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP', 'PLAYBOOK_SITE_APP_NAME', 'PLAYBOOK_SITE_AUTH_CLIENT_ID',
                'PLAYBOOK_SOC_GROUP_OBJECT_ID', 'PLAYBOOK_SEARCH_ENDPOINT', 'PLAYBOOK_OPENAI_ENDPOINT', 'PLAYBOOK_EMBEDDING_DEPLOYMENT', 'PLAYBOOK_AGENT_APP_NAME'
        }
        BeforeEach {
            foreach ($v in $f10Vars) { Set-Item "env:$v" "test-$($v.ToLowerInvariant())" }
            Mock -ModuleName PlaybookSite Assert-PlaybookAzureModules { }
            Mock -ModuleName PlaybookSite Test-PlaybookPreflight { [pscustomobject]@{ Check = 'mocked'; Passed = $true; Detail = '' } }
            Mock -ModuleName PlaybookSite Publish-PlaybookSearchIndex { [ordered]@{ Status = 'Built'; IndexName = $IndexName; LiveIndexName = $LiveIndexName; Pages = 64; Chunks = 1; Embedded = 1; Reused = 0; Seconds = 0 } }
            Mock -ModuleName PlaybookSite Invoke-PlaybookEvaluation { [ordered]@{ IndexName = $IndexName; AgentEvaluated = $false; Questions = 0; Metrics = @(); Results = @(); Seconds = 0 } }
            Mock -ModuleName PlaybookSite Invoke-PlaybookZipDeploy { [pscustomobject]@{ DeploymentId = 'k1'; Status = 'Success' } }
            Mock -ModuleName PlaybookSite Switch-AzWebAppSlot { }
            Mock -ModuleName PlaybookSite Invoke-PlaybookAgentRelease { $Context.AgentSwitch = [ordered]@{ Status = 'Switched'; To = $IndexName } }
        }
        AfterEach { foreach ($v in $f10Vars) { Remove-Item "env:$v" -ErrorAction SilentlyContinue } }

        It 'does not touch the agent or the indexes when the production check fails' {
            if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
            $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
            Mock -ModuleName PlaybookSite Get-PlaybookDeployedManifest { $null }
            Mock -ModuleName PlaybookSite Test-PlaybookSmoke -ParameterFilter { $Slot -eq 'staging' } { [pscustomobject]@{ Check = 'slot'; Passed = $true; Detail = '' } }
            Mock -ModuleName PlaybookSite Test-PlaybookSmoke -ParameterFilter { $Slot -eq 'production' } { [pscustomobject]@{ Check = 'production'; Passed = $false; Detail = 'HTTP 200' } }
            { Publish-PlaybookSite -ConfigPath $cfg -Confirm:$false } | Should -Throw "*Deploy*"
            Should -Invoke -ModuleName PlaybookSite Switch-AzWebAppSlot -Times 1 -Exactly
            Should -Invoke -ModuleName PlaybookSite Invoke-PlaybookAgentRelease -Times 0
            $report = Get-Content (Join-Path $TestDrive 'playbooksite.config/report/report.json') -Raw | ConvertFrom-Json
            $report.errors.Code | Should -Contain 'ProductionCheckFailed'
            $report.agentSwitch | Should -BeNullOrEmpty
        }

        It 'switches the agent after a verified deployment' {
            if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
            $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
            Mock -ModuleName PlaybookSite Get-PlaybookDeployedManifest { $null }
            Mock -ModuleName PlaybookSite Test-PlaybookSmoke { [pscustomobject]@{ Check = 'mocked'; Passed = $true; Detail = '' } }
            $r = Publish-PlaybookSite -ConfigPath $cfg -Confirm:$false
            $r.Result | Should -Be 'Deployed'
            $report = Get-Content (Join-Path $r.ReportPath 'report.json') -Raw | ConvertFrom-Json
            Should -Invoke -ModuleName PlaybookSite Invoke-PlaybookAgentRelease -Times 1 -Exactly -ParameterFilter { $IndexName -eq $Context.Manifest.searchIndex }
            $report.agentSwitch.To | Should -Be $report.searchIndex
        }

        It 'repairs the agent on an unchanged release and still reports NoChanges' {
            if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
            $cfg = New-TestConfig 'playbooksite.config.json' 'samples/playbooks'
            $offline = Publish-PlaybookSite -ConfigPath $cfg -Offline
            $built = Get-Content (Join-Path $offline.ReportPath 'report.json') -Raw | ConvertFrom-Json
            $script:deployedManifest = @{ contentHash = $built.contentHash; searchIndex = $built.searchIndex; files = @{} }
            Mock -ModuleName PlaybookSite Get-PlaybookDeployedManifest { $script:deployedManifest }
            $r = Publish-PlaybookSite -ConfigPath $cfg -Confirm:$false
            $r.Result | Should -Be 'NoChanges'
            Should -Invoke -ModuleName PlaybookSite Invoke-PlaybookZipDeploy -Times 0
            Should -Invoke -ModuleName PlaybookSite Publish-PlaybookSearchIndex -Times 0
            Should -Invoke -ModuleName PlaybookSite Invoke-PlaybookAgentRelease -Times 1 -Exactly -ParameterFilter { $IndexName -eq $script:deployedManifest.searchIndex }
            Remove-Variable -Scope Script -Name deployedManifest
        }
    }

    It 'fails closed on the planted secrets without writing their values to the report' {
        if (-not $canBuild) { Set-ItResult -Skipped -Because 'MkDocs is not installed'; return }
        $cfg = New-TestConfig 'negative-secret-scan.config.json' 'samples/negative/secret-scan'
        { Publish-PlaybookSite -ConfigPath $cfg -Offline } | Should -Throw "*SecretScan*"
        $report = Get-Content (Join-Path $TestDrive 'negative-secret-scan.config/report/report.json') -Raw
        ($report | ConvertFrom-Json).counts.findings | Should -BeGreaterOrEqual 4
        $report | Should -Not -Match 'AKIAIOSFODNN7EXAMPLE|Winter2026Fabricated|10\.20\.30\.40'
    }

    It 'fails on the name collision' {
        $cfg = New-TestConfig 'negative-name-collision.config.json' 'samples/negative/name-collision'
        { Publish-PlaybookSite -ConfigPath $cfg -Offline } | Should -Throw "*NormalizeNames*"
    }
}
