#Requires -Version 5.1
<#
.SYNOPSIS
    Metadata-driven Script Catalog & PowerShell AST Parameter Discovery (PS 5.1 StrictMode).
.DESCRIPTION
    Supports the 5 Azure Well-Architected Framework pillars (Reliability, Security,
    Cost Optimization, Operational Excellence, Performance Efficiency) and makes
    shelved one-off PowerShell/Bash scripts immediately actionable by:
      1. Discovering param(...) definitions natively via the PS 5.1 AST parser (no execution).
      2. Loading curated Quick Actions from Scripts/catalog.json.
      3. Auto-registering any additional .ps1/.sh payloads dropped into Scripts/.
      4. Persisting imported one-off scripts into Scripts/Custom/ + catalog.json.
#>

Set-StrictMode -Version Latest

$script:WafPillars = @(
    'Operational Excellence',
    'Reliability',
    'Security',
    'Cost Optimization',
    'Performance Efficiency'
)

function Get-WafPillars {
    [CmdletBinding()]
    param()
    return $script:WafPillars
}

function Get-ScriptParametersFromAst {
    <#
    .SYNOPSIS
        Parses PowerShell script text using the native PS 5.1 AST parser to extract param() metadata
        without executing the script. Returns an array of parameter definition hashtables.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$ScriptContent
    )

    $results = New-Object 'System.Collections.Generic.List[hashtable]'
    if ([string]::IsNullOrWhiteSpace($ScriptContent)) {
        return $results.ToArray()
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($ScriptContent, [ref]$tokens, [ref]$parseErrors)
    if ($null -eq $ast -or $null -eq $ast.ParamBlock) {
        return $results.ToArray()
    }

    foreach ($p in $ast.ParamBlock.Parameters) {
        $paramName = $p.Name.VariablePath.UserPath
        if ([string]::IsNullOrWhiteSpace($paramName)) {
            continue
        }

        $defaultVal = ''
        if ($null -ne $p.DefaultValue) {
            $rawDefault = $p.DefaultValue.Extent.Text.Trim()
            # Strip simple surrounding single/double quotes for cleaner DataGrid defaults.
            if (($rawDefault.Length -ge 2) -and (
                ($rawDefault.StartsWith("'") -and $rawDefault.EndsWith("'")) -or
                ($rawDefault.StartsWith('"') -and $rawDefault.EndsWith('"'))
            )) {
                $defaultVal = $rawDefault.Substring(1, $rawDefault.Length - 2)
            }
            else {
                $defaultVal = $rawDefault
            }
        }

        $isRequired = $false
        $typeLabel = ''
        foreach ($attr in $p.Attributes) {
            if ($attr -is [System.Management.Automation.Language.TypeConstraintAst]) {
                $typeLabel = $attr.TypeName.FullName
            }
            elseif ($attr -is [System.Management.Automation.Language.AttributeAst]) {
                $attrName = $attr.TypeName.Name
                if ($attrName -eq 'Parameter') {
                    foreach ($namedArg in $attr.NamedArguments) {
                        if ($namedArg.ArgumentName -eq 'Mandatory') {
                            $argText = if ($namedArg.ExpressionOmitted) { '$true' } else { $namedArg.Argument.Extent.Text.Trim() }
                            if ($argText -match '(?i)\$true|1') {
                                $isRequired = $true
                            }
                        }
                    }
                }
            }
        }

        $desc = if (-not [string]::IsNullOrWhiteSpace($typeLabel)) { "[$typeLabel]" } else { 'Discovered from param()' }

        $results.Add(@{
            Name         = $paramName
            DefaultValue = $defaultVal
            Description  = $desc
            IsRequired   = $isRequired
            Source       = 'AST'
        })
    }

    return $results.ToArray()
}

function ConvertTo-ParameterItems {
    <#
    .SYNOPSIS
        Converts parameter hashtable/PSCustomObject definitions into [AzureOps.ParameterItem[]] rows.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        $Definitions
    )

    $list = New-Object 'System.Collections.Generic.List[AzureOps.ParameterItem]'
    if ($null -eq $Definitions) {
        return $list.ToArray()
    }

    foreach ($def in @($Definitions)) {
        if ($null -eq $def) { continue }
        $name = [string](Get-SafeProperty -InputObject $def -PropertyName 'Name' -DefaultValue '')
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        $defaultVal = [string](Get-SafeProperty -InputObject $def -PropertyName 'DefaultValue' -DefaultValue '')
        $valueVal   = [string](Get-SafeProperty -InputObject $def -PropertyName 'Value' -DefaultValue $defaultVal)
        $desc       = [string](Get-SafeProperty -InputObject $def -PropertyName 'Description' -DefaultValue '')
        $req        = [bool](Get-SafeProperty -InputObject $def -PropertyName 'IsRequired' -DefaultValue $false)
        $src        = [string](Get-SafeProperty -InputObject $def -PropertyName 'Source' -DefaultValue 'Catalog')

        $row = New-Object AzureOps.ParameterItem
        $row.Name         = $name
        $row.DefaultValue = $defaultVal
        $row.Value        = $valueVal
        $row.Description  = $desc
        $row.IsRequired   = $req
        $row.Source       = $src
        $list.Add($row)
    }

    return $list.ToArray()
}

function Get-ActionCatalog {
    <#
    .SYNOPSIS
        Loads Quick Actions & Script Library entries from Scripts/catalog.json and discovers any
        unregistered .ps1/.sh files in Scripts/ so shelved scripts dropped into the folder show up immediately.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptsDir
    )

    if (-not (Test-Path -LiteralPath $ScriptsDir)) {
        New-Item -ItemType Directory -Path $ScriptsDir -Force | Out-Null
    }

    $catalogPath = Join-Path $ScriptsDir 'catalog.json'
    $actions = New-Object 'System.Collections.Generic.List[AzureOps.ActionItem]'
    $registeredPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    if (Test-Path -LiteralPath $catalogPath) {
        try {
            $rawJson = [System.IO.File]::ReadAllText($catalogPath, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
                $parsed = $rawJson | ConvertFrom-Json
                foreach ($entry in @($parsed)) {
                    $relPath = [string](Get-SafeProperty -InputObject $entry -PropertyName 'path' -DefaultValue '')
                    if ([string]::IsNullOrWhiteSpace($relPath)) { continue }

                    $fullPath = Join-Path $ScriptsDir ($relPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
                    if (-not (Test-Path -LiteralPath $fullPath)) { continue }

                    [void]$registeredPaths.Add([System.IO.Path]::GetFullPath($fullPath))

                    $paramsRaw = Get-SafeProperty -InputObject $entry -PropertyName 'parameters' -DefaultValue @()
                    $paramsJson = ConvertTo-Json -InputObject @($paramsRaw) -Compress -Depth 4
                    if ([string]::IsNullOrWhiteSpace($paramsJson)) { $paramsJson = '[]' }

                    $item = New-Object AzureOps.ActionItem
                    $item.Id             = [string](Get-SafeProperty -InputObject $entry -PropertyName 'id' -DefaultValue ([Guid]::NewGuid().ToString('N')))
                    $item.Name           = [string](Get-SafeProperty -InputObject $entry -PropertyName 'name' -DefaultValue ([System.IO.Path]::GetFileNameWithoutExtension($fullPath)))
                    $item.Description    = [string](Get-SafeProperty -InputObject $entry -PropertyName 'description' -DefaultValue '')
                    $item.Pillar         = [string](Get-SafeProperty -InputObject $entry -PropertyName 'pillar' -DefaultValue 'Operational Excellence')
                    $item.Category       = [string](Get-SafeProperty -InputObject $entry -PropertyName 'category' -DefaultValue 'Operations')
                    $item.OsType         = [string](Get-SafeProperty -InputObject $entry -PropertyName 'osType' -DefaultValue 'Both')
                    $item.CommandId      = [string](Get-SafeProperty -InputObject $entry -PropertyName 'commandId' -DefaultValue 'Auto')
                    $item.ScriptPath     = [System.IO.Path]::GetFullPath($fullPath)
                    $item.RiskLevel      = [string](Get-SafeProperty -InputObject $entry -PropertyName 'riskLevel' -DefaultValue 'Low')
                    $item.Source         = [string](Get-SafeProperty -InputObject $entry -PropertyName 'source' -DefaultValue 'BuiltIn')
                    $item.ParametersJson = $paramsJson
                    $actions.Add($item)
                }
            }
        }
        catch {
            # Malformed catalog falls back cleanly to filesystem discovery.
        }
    }

    # Auto-discover unregistered scripts dropped into Scripts/ (including Scripts/Custom/)
    $files = @(Get-ChildItem -Path $ScriptsDir -Recurse -File -Include '*.ps1', '*.sh' | Sort-Object FullName)
    foreach ($f in $files) {
        $normFull = [System.IO.Path]::GetFullPath($f.FullName)
        if ($registeredPaths.Contains($normFull)) {
            continue
        }

        $isLinux = ($f.Extension -eq '.sh')
        $osType = if ($isLinux) { 'Linux' } else { 'Windows' }
        $cmdId = if ($isLinux) { 'RunShellScript' } else { 'RunPowerShellScript' }
        $rel = $normFull.Substring($ScriptsDir.Length).TrimStart('\', '/')
        $pillarGuess = if ($rel -match '(?i)Security') { 'Security' }
                       elseif ($rel -match '(?i)Reliability') { 'Reliability' }
                       elseif ($rel -match '(?i)Cost') { 'Cost Optimization' }
                       elseif ($rel -match '(?i)Performance') { 'Performance Efficiency' }
                       else { 'Operational Excellence' }

        $item = New-Object AzureOps.ActionItem
        $item.Id             = "auto-$($f.BaseName)"
        $item.Name           = $f.BaseName
        $item.Description    = "Auto-discovered script: $rel"
        $item.Pillar         = $pillarGuess
        $item.Category       = if ($rel -match '(?i)^Custom') { 'Imported' } else { 'Custom' }
        $item.OsType         = $osType
        $item.CommandId      = $cmdId
        $item.ScriptPath     = $normFull
        $item.RiskLevel      = 'Medium'
        $item.Source         = 'Custom'
        $item.ParametersJson = '[]'
        $actions.Add($item)
    }

    return $actions.ToArray()
}

function Save-CatalogEntry {
    <#
    .SYNOPSIS
        Registers or updates an imported one-off script entry in Scripts/catalog.json.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptsDir,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [string]$Description = '',
        [string]$Pillar = 'Operational Excellence',
        [string]$Category = 'Imported',
        [string]$OsType = 'Windows',
        [string]$CommandId = 'RunPowerShellScript',
        [string]$RiskLevel = 'Medium',
        [object[]]$Parameters = @()
    )

    $catalogPath = Join-Path $ScriptsDir 'catalog.json'
    $entries = New-Object 'System.Collections.Generic.List[object]'

    if (Test-Path -LiteralPath $catalogPath) {
        $raw = [System.IO.File]::ReadAllText($catalogPath, [System.Text.Encoding]::UTF8)
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            foreach ($e in @($raw | ConvertFrom-Json)) {
                $existingPath = [string](Get-SafeProperty -InputObject $e -PropertyName 'path' -DefaultValue '')
                if ($existingPath -ne ($RelativePath -replace '\\', '/')) {
                    $entries.Add($e)
                }
            }
        }
    }

    $normalizedRel = ($RelativePath -replace '\\', '/')
    $newEntry = [ordered]@{
        id          = "custom-$([System.IO.Path]::GetFileNameWithoutExtension($normalizedRel).ToLowerInvariant() -replace '[^a-z0-9]+', '-')"
        name        = $Name
        description = $Description
        pillar      = $Pillar
        category    = $Category
        osType      = $OsType
        commandId   = $CommandId
        path        = $normalizedRel
        riskLevel   = $RiskLevel
        source      = 'Custom'
        parameters  = @($Parameters)
    }

    $entries.Add([PSCustomObject]$newEntry)

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $jsonOut = ConvertTo-Json -InputObject $entries.ToArray() -Depth 5
    [System.IO.File]::WriteAllText($catalogPath, $jsonOut, $utf8NoBom)
    return $catalogPath
}
