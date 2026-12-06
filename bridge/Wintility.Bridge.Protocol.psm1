Set-StrictMode -Version 2

$script:WintilityBridgeProtocolVersion = '1.0'
$script:WintilityBridgeMaxRequestBytes = 65536
$script:WintilityBridgeMaxResponseBytes = 8388608
$script:WintilityBridgeMaxRecentRequestIds = 1024
$script:WintilityBridgeMaxNestingDepth = 64
$script:WintilityBridgeOperations = @(
    'GetCapabilities'
    'GetCatalogs'
    'GetTweakDefinition'
    'GetTweakStatus'
    'GetCompatibility'
)
$script:WintilityBridgeRecentRequestIds = @{}
$script:WintilityBridgeRecentRequestOrder = New-Object System.Collections.Queue
$script:WintilityBridgeEngineInitialized = $false

function Get-WintilityBridgeSupportedOperations {
    return @($script:WintilityBridgeOperations)
}

function Initialize-WintilityBridgeEngine {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RootPath)

    $script:WintilityBridgeEngineInitialized = $false
    try {
        $corePath = Join-Path $RootPath 'core\Wintility.Core.psm1'
        $settingsPath = Join-Path $RootPath 'commands\Wintility.Settings.psm1'
        $configPath = Join-Path $RootPath 'config'
        if (-not (Test-Path -LiteralPath $corePath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $settingsPath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $configPath -PathType Container)) {
            throw 'Required engine files are unavailable.'
        }

        Import-Module -Name $corePath -Force -ErrorAction Stop -WarningAction SilentlyContinue
        Set-WintilityRoot -Path $RootPath
        Import-Module -Name $settingsPath -Force -ErrorAction Stop -WarningAction SilentlyContinue
        Set-WintilityRoot -Path $RootPath
        $script:WintilityBridgeEngineInitialized = $true
        return $true
    }
    catch {
        [Console]::Error.WriteLine(('Wintility bridge engine initialization failed: {0}' -f $_.Exception.Message))
        return $false
    }
}

function New-WintilityBridgeSuccessResponse {
    param(
        [Parameter(Mandatory)][string]$RequestId,
        [Parameter(Mandatory)]$Result
    )
    return [PSCustomObject]@{
        protocolVersion = $script:WintilityBridgeProtocolVersion
        requestId       = $RequestId
        success         = $true
        result          = $Result
    }
}

function New-WintilityBridgeErrorResponse {
    param(
        [AllowNull()][string]$RequestId,
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message,
        $Details = @{}
    )
    return [PSCustomObject]@{
        protocolVersion = $script:WintilityBridgeProtocolVersion
        requestId       = $RequestId
        success         = $false
        error           = [PSCustomObject]@{
            code    = $Code
            message = $Message
            details = $Details
        }
    }
}

function Get-WintilityBridgePropertyNames {
    param([Parameter(Mandatory)]$Object)
    return @($Object.PSObject.Properties | ForEach-Object { $_.Name })
}

function Test-WintilityBridgeExactProperties {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Expected
    )
    $actual = @(Get-WintilityBridgePropertyNames -Object $Object)
    if ($actual.Count -ne $Expected.Count) { return $false }
    foreach ($name in $Expected) {
        if (-not ($actual -ccontains $name)) { return $false }
    }
    return $true
}

function Add-WintilityBridgeRequestId {
    param([Parameter(Mandatory)][string]$RequestId)

    if ($script:WintilityBridgeRecentRequestIds.ContainsKey($RequestId)) { return $false }
    $script:WintilityBridgeRecentRequestIds[$RequestId] = $true
    $script:WintilityBridgeRecentRequestOrder.Enqueue($RequestId)
    while ($script:WintilityBridgeRecentRequestOrder.Count -gt $script:WintilityBridgeMaxRecentRequestIds) {
        $oldest = [string]$script:WintilityBridgeRecentRequestOrder.Dequeue()
        [void]$script:WintilityBridgeRecentRequestIds.Remove($oldest)
    }
    return $true
}

function Get-WintilityBridgeRequestId {
    param($Request)
    if ($null -eq $Request -or $null -eq $Request.PSObject) { return $null }
    $property = $Request.PSObject.Properties['requestId']
    if ($null -eq $property -or $property.Value -isnot [string]) { return $null }
    $parsed = [Guid]::Empty
    if (-not [Guid]::TryParseExact([string]$property.Value, 'D', [ref]$parsed)) { return $null }
    return $parsed.ToString('D').ToLowerInvariant()
}

function Skip-WintilityBridgeJsonWhitespace {
    param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][ref]$Index)
    while ($Index.Value -lt $Json.Length) {
        $character = [char]$Json[$Index.Value]
        if (" `t`r`n".IndexOf($character) -lt 0) { break }
        $Index.Value++
    }
}

function Read-WintilityBridgeJsonString {
    param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][ref]$Index)
    $builder = New-Object System.Text.StringBuilder
    $Index.Value++
    while ($Index.Value -lt $Json.Length) {
        $character = [char]$Json[$Index.Value]
        $Index.Value++
        if ($character -eq '"') { return $builder.ToString() }
        if ($character -ne '\') {
            [void]$builder.Append($character)
            continue
        }

        $escape = [char]$Json[$Index.Value]
        $Index.Value++
        switch ($escape) {
            '"'  { [void]$builder.Append('"') }
            '\'  { [void]$builder.Append('\') }
            '/'  { [void]$builder.Append('/') }
            'b'  { [void]$builder.Append([char]8) }
            'f'  { [void]$builder.Append([char]12) }
            'n'  { [void]$builder.Append([char]10) }
            'r'  { [void]$builder.Append([char]13) }
            't'  { [void]$builder.Append([char]9) }
            'u'  {
                $hex = $Json.Substring($Index.Value, 4)
                $Index.Value += 4
                $codeUnit = [Convert]::ToInt32($hex, 16)
                [void]$builder.Append([char]$codeUnit)
            }
        }
    }
    return $builder.ToString()
}

function Read-WintilityBridgeJsonValue {
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][ref]$Index,
        [int]$Depth = 0
    )
    if ($Depth -gt $script:WintilityBridgeMaxNestingDepth) { return $false }
    Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
    if ($Index.Value -ge $Json.Length) { return $true }

    $character = [char]$Json[$Index.Value]
    if ($character -eq '{') {
        $Index.Value++
        Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
        $names = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([System.StringComparer]::Ordinal)
        if ($Json[$Index.Value] -eq '}') {
            $Index.Value++
            return $true
        }
        while ($Index.Value -lt $Json.Length) {
            $name = Read-WintilityBridgeJsonString -Json $Json -Index $Index
            if (-not $names.Add($name)) { return $false }
            Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
            $Index.Value++
            $isValid = Read-WintilityBridgeJsonValue -Json $Json -Index $Index -Depth ($Depth + 1)
            if (-not $isValid) { return $false }
            Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
            if ($Json[$Index.Value] -eq '}') {
                $Index.Value++
                return $true
            }
            $Index.Value++
            Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
        }
        return $false
    }
    if ($character -eq '[') {
        $Index.Value++
        Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
        if ($Json[$Index.Value] -eq ']') {
            $Index.Value++
            return $true
        }
        while ($Index.Value -lt $Json.Length) {
            $isValid = Read-WintilityBridgeJsonValue -Json $Json -Index $Index -Depth ($Depth + 1)
            if (-not $isValid) { return $false }
            Skip-WintilityBridgeJsonWhitespace -Json $Json -Index $Index
            if ($Json[$Index.Value] -eq ']') {
                $Index.Value++
                return $true
            }
            $Index.Value++
        }
        return $false
    }
    if ($character -eq '"') {
        [void](Read-WintilityBridgeJsonString -Json $Json -Index $Index)
        return $true
    }

    while ($Index.Value -lt $Json.Length) {
        $character = [char]$Json[$Index.Value]
        if (" `t`r`n,]}".IndexOf($character) -ge 0) { break }
        $Index.Value++
    }
    return $true
}

function Test-WintilityBridgeJsonHasUniqueProperties {
    param([Parameter(Mandatory)][string]$Json)
    $index = 0
    return [bool](Read-WintilityBridgeJsonValue -Json $Json -Index ([ref]$index) -Depth 0)
}

function Get-WintilityBridgeValidatedCatalogs {
    $problems = New-Object System.Collections.Generic.List[object]
    $tweakNames = @(Get-WintilityTweakConfigNames)
    $allNames = @(Get-WintilityConfigNames)

    foreach ($name in $allNames) {
        $config = Get-WintilityConfig -Name $name -ErrorAction Stop
        if (-not $config.Success) {
            $problems.Add([PSCustomObject]@{
                configId = $name
                problems = @($config.Problems)
            })
        }
    }
    if ($problems.Count -eq 0) {
        $presetProblems = @(Test-WintilityPresetReferences -ErrorAction Stop)
        if ($presetProblems.Count -gt 0) {
            $problems.Add([PSCustomObject]@{
                configId = 'presets'
                problems = $presetProblems
            })
        }
    }

    if ($problems.Count -gt 0) {
        return [PSCustomObject]@{
            Success  = $false
            Problems = $problems.ToArray()
        }
    }

    $catalogs = New-Object System.Collections.Generic.List[object]
    foreach ($name in $tweakNames) {
        $config = Get-WintilityConfig -Name $name -ErrorAction Stop
        $catalogs.Add([PSCustomObject]@{
            id            = $name
            schemaVersion = $config.Data.schemaVersion
            settingCount  = @($config.Data.settings).Count
        })
    }
    $presetConfig = Get-WintilityConfig -Name 'presets' -ErrorAction Stop
    return [PSCustomObject]@{
        Success  = $true
        Problems = @()
        Catalogs = $catalogs.ToArray()
        Presets  = [PSCustomObject]@{
            schemaVersion = $presetConfig.Data.schemaVersion
            presetCount   = @($presetConfig.Data.presets).Count
            items         = @($presetConfig.Data.presets)
        }
    }
}

function Get-WintilityBridgeRuntimeArchitecture {
    $runtimeInfo = [Type]::GetType('System.Runtime.InteropServices.RuntimeInformation, System.Runtime.InteropServices.RuntimeInformation', $false)
    if ($null -ne $runtimeInfo) {
        $property = $runtimeInfo.GetProperty('ProcessArchitecture')
        if ($null -ne $property) {
            $architecture = ([string]$property.GetValue($null, $null)).ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace($architecture)) { return $architecture }
        }
    }

    $processPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    if ([string]::IsNullOrWhiteSpace($processPath)) {
        throw 'The current process executable could not be identified.'
    }
    $stream = [System.IO.File]::Open(
        $processPath,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    $reader = New-Object System.IO.BinaryReader -ArgumentList $stream
    try {
        if ($stream.Length -lt 64) { throw 'The process executable has an invalid PE header.' }
        $dosSignature = $reader.ReadUInt16()
        if ($dosSignature -ne 0x5A4D) { throw 'The process executable has an invalid DOS header.' }
        $stream.Position = 0x3C
        $peOffset = $reader.ReadInt32()
        if ($peOffset -lt 64 -or $peOffset -gt ($stream.Length - 6)) {
            throw 'The process executable has an invalid PE header offset.'
        }
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) { throw 'The process executable has an invalid PE signature.' }
        $machine = $reader.ReadUInt16()
        switch ($machine) {
            0x014C { return 'x86' }
            0x8664 { return 'x64' }
            0x01C4 { return 'arm' }
            0xAA64 { return 'arm64' }
            0x0200 { return 'ia64' }
            default { return ('unknown-0x{0:X4}' -f $machine) }
        }
    }
    finally {
        $reader.Dispose()
    }
}

function Get-WintilityBridgeCapabilities {
    $version = Get-WintilityVersion -ErrorAction Stop
    $environment = Get-WintilityEnvironment -ErrorAction Stop
    $powerShellEdition = [string]$PSVersionTable.PSEdition
    if ([string]::IsNullOrWhiteSpace($powerShellEdition)) {
        throw 'The PowerShell edition could not be detected.'
    }

    return [PSCustomObject]@{
        product                  = $version.Product
        engineVersion            = $version.Version
        edition                  = $version.Edition
        powerShellVersion        = $environment.PowerShellVersion
        powerShellMajor          = $environment.PowerShellMajor
        isPowerShell7            = $environment.IsPowerShell7
        isWindowsOS              = $environment.IsWindowsOS
        windowsBuild             = $environment.WindowBuild
        isAdmin                  = $environment.IsAdmin
        powerShellEdition        = $powerShellEdition
        processArchitecture      = Get-WintilityBridgeRuntimeArchitecture
        is64BitProcess           = [Environment]::Is64BitProcess
        pointerSizeBits          = ([IntPtr]::Size * 8)
        protocolVersion          = $script:WintilityBridgeProtocolVersion
        supportedOperations      = @(Get-WintilityBridgeSupportedOperations)
        limits                   = Get-WintilityBridgeLimits
    }
}

function Get-WintilityBridgeTweakStatus {
    param(
        [Parameter(Mandatory)]$Setting,
        [scriptblock]$AppliedCheck,
        [scriptblock]$RegistryReader,
        [scriptblock]$RegistryKeyReader
    )

    if ($null -eq $AppliedCheck) {
        $AppliedCheck = {
            param($CurrentSetting)
            Test-WintilitySettingApplied -Setting $CurrentSetting -ErrorAction Stop
        }
    }
    if ($null -eq $RegistryReader) {
        $RegistryReader = {
            param($Path, $Name)
            Get-WintilityRegistryValue -Path $Path -Name $Name -ErrorAction Stop
        }
    }
    if ($null -eq $RegistryKeyReader) {
        $RegistryKeyReader = {
            param($Path)
            Get-Item -LiteralPath $Path -ErrorAction Stop
        }
    }

    $oldErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Stop'
    try {
        $isApplied = [bool](& $AppliedCheck $Setting)
        if ($isApplied) {
            return [PSCustomObject]@{ status = 'applied'; reason = $null }
        }

        foreach ($entry in @(Get-WintilityRegistryEntries -Setting $Setting -ErrorAction Stop)) {
            $current = & $RegistryReader $entry.path $entry.name
            if ($null -eq $current -or $null -eq $current.PSObject.Properties['Exists']) {
                throw 'The registry reader returned an invalid state.'
            }
            if (-not [bool]$current.Exists) {
                try {
                    $null = & $RegistryKeyReader $entry.path
                }
                catch {
                    if ($_.CategoryInfo.Category -ne [System.Management.Automation.ErrorCategory]::ObjectNotFound -and
                        $_.Exception -isnot [System.Management.Automation.ItemNotFoundException]) {
                        throw
                    }
                }
            }
        }
        return [PSCustomObject]@{ status = 'notAppliedOrMixed'; reason = $null }
    }
    catch {
        return [PSCustomObject]@{
            status = 'unknown'
            reason = 'One or more configured registry values could not be read safely.'
        }
    }
    finally {
        $ErrorActionPreference = $oldErrorActionPreference
    }
}

function New-WintilityBridgeTweakStatusResponse {
    param(
        [Parameter(Mandatory)][string]$RequestId,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)]$Status
    )
    if ($Status.status -eq 'unknown') {
        return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'STATUS_UNAVAILABLE' -Message 'The current tweak status could not be determined.' -Details @{
            status = 'unknown'
            reason = $Status.reason
        })
    }
    if ($Status.status -notin @('applied', 'notAppliedOrMixed')) {
        throw 'The status evaluator returned an unsupported status.'
    }
    return (New-WintilityBridgeSuccessResponse -RequestId $RequestId -Result ([PSCustomObject]@{
        id     = $Id
        status = $Status.status
    }))
}

function Invoke-WintilityBridgeOperation {
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)]$Arguments,
        [Parameter(Mandatory)][string]$RequestId
    )

    if (-not $script:WintilityBridgeEngineInitialized) {
        return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'ENGINE_INITIALIZATION_FAILED' -Message 'The existing engine could not be initialized.')
    }

    try {
        switch -CaseSensitive ($Operation) {
            'GetCapabilities' {
                return (New-WintilityBridgeSuccessResponse -RequestId $RequestId -Result (Get-WintilityBridgeCapabilities))
            }
            'GetCatalogs' {
                $catalogs = Get-WintilityBridgeValidatedCatalogs
                if (-not $catalogs.Success) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'CONFIG_INVALID' -Message 'One or more optimization catalogs failed validation.' -Details @{ catalogs = @($catalogs.Problems) })
                }
                $result = [PSCustomObject]@{
                    catalogs = @($catalogs.Catalogs)
                    presets  = $catalogs.Presets
                }
                return (New-WintilityBridgeSuccessResponse -RequestId $RequestId -Result $result)
            }
            'GetTweakDefinition' {
                $catalogs = Get-WintilityBridgeValidatedCatalogs
                if (-not $catalogs.Success) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'CONFIG_INVALID' -Message 'One or more optimization catalogs failed validation.' -Details @{ catalogs = @($catalogs.Problems) })
                }
                $setting = Find-WintilitySetting -Id $Arguments.id -ErrorAction Stop
                if ($null -eq $setting) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'NOT_FOUND' -Message 'No tweak has the requested identifier.')
                }
                return (New-WintilityBridgeSuccessResponse -RequestId $RequestId -Result $setting)
            }
            'GetTweakStatus' {
                $catalogs = Get-WintilityBridgeValidatedCatalogs
                if (-not $catalogs.Success) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'CONFIG_INVALID' -Message 'One or more optimization catalogs failed validation.' -Details @{ catalogs = @($catalogs.Problems) })
                }
                $setting = Find-WintilitySetting -Id $Arguments.id -ErrorAction Stop
                if ($null -eq $setting) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'NOT_FOUND' -Message 'No tweak has the requested identifier.')
                }
                $status = Get-WintilityBridgeTweakStatus -Setting $setting
                return (New-WintilityBridgeTweakStatusResponse -RequestId $RequestId -Id $setting.id -Status $status)
            }
            'GetCompatibility' {
                $catalogs = Get-WintilityBridgeValidatedCatalogs
                if (-not $catalogs.Success) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'CONFIG_INVALID' -Message 'One or more optimization catalogs failed validation.' -Details @{ catalogs = @($catalogs.Problems) })
                }
                $setting = Find-WintilitySetting -Id $Arguments.id -ErrorAction Stop
                if ($null -eq $setting) {
                    return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'NOT_FOUND' -Message 'No tweak has the requested identifier.')
                }
                $environment = Get-WintilityEnvironment -ErrorAction Stop
                $requirements = [ordered]@{
                    requiresAdmin   = [bool]$setting.requiresAdmin
                    requiresRestart = [bool]$setting.requiresRestart
                    requiresLogoff  = [bool]$setting.requiresLogoff
                    risk            = [string]$setting.risk
                    reversible      = [bool]$setting.reversible
                    action          = [string]$setting.action
                    isAdmin         = [bool]$environment.IsAdmin
                    adminSatisfied  = ((-not [bool]$setting.requiresAdmin) -or [bool]$environment.IsAdmin)
                }
                if ($null -ne $setting.PSObject.Properties['requiresExplorerRestart']) {
                    $requirements.requiresExplorerRestart = [bool]$setting.requiresExplorerRestart
                }
                return (New-WintilityBridgeSuccessResponse -RequestId $RequestId -Result ([PSCustomObject]@{
                    environment = $environment
                    requirements = [PSCustomObject]$requirements
                    compatibility = [PSCustomObject]@{
                        status = 'unknown'
                        reason = 'The current catalog does not define per-tweak Windows build compatibility.'
                    }
                }))
            }
        }
    }
    catch {
        [Console]::Error.WriteLine(('Wintility bridge operation failed ({0}): {1}' -f $Operation, $_.Exception.Message))
        return (New-WintilityBridgeErrorResponse -RequestId $RequestId -Code 'INTERNAL_ERROR' -Message 'The requested operation could not be completed.')
    }
}

function Invoke-WintilityBridgeRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)

    $request = $null
    try {
        $request = ConvertFrom-Json -InputObject $Line -ErrorAction Stop
    }
    catch {
        return (New-WintilityBridgeErrorResponse -RequestId $null -Code 'INVALID_JSON' -Message 'The request line is not valid JSON.')
    }
    if (-not (Test-WintilityBridgeJsonHasUniqueProperties -Json $Line)) {
        return (New-WintilityBridgeErrorResponse -RequestId $null -Code 'INVALID_REQUEST' -Message 'The request contains duplicate JSON properties or excessive nesting.')
    }
    if ($null -eq $request -or $request -isnot [PSCustomObject]) {
        return (New-WintilityBridgeErrorResponse -RequestId $null -Code 'INVALID_REQUEST' -Message 'The request must be a JSON object.')
    }

    $requestId = Get-WintilityBridgeRequestId -Request $request
    if ($null -eq $requestId) {
        return (New-WintilityBridgeErrorResponse -RequestId $null -Code 'INVALID_REQUEST' -Message 'The requestId must be a UUID in canonical format.')
    }
    if (-not (Add-WintilityBridgeRequestId -RequestId $requestId)) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'DUPLICATE_REQUEST_ID' -Message 'The requestId was already used recently.')
    }

    if (-not (Test-WintilityBridgeExactProperties -Object $request -Expected @('protocolVersion', 'requestId', 'operation', 'arguments'))) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_REQUEST' -Message 'The request has missing or unknown fields.')
    }
    if ($request.protocolVersion -isnot [string]) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_REQUEST' -Message 'protocolVersion must be a string.')
    }
    if ($request.protocolVersion -cne $script:WintilityBridgeProtocolVersion) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'UNSUPPORTED_PROTOCOL_VERSION' -Message 'The requested protocol version is not supported.')
    }
    if ($request.operation -isnot [string] -or [string]::IsNullOrWhiteSpace($request.operation)) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_REQUEST' -Message 'operation must be a non-empty string.')
    }
    if (-not ($script:WintilityBridgeOperations -ccontains $request.operation)) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'UNKNOWN_OPERATION' -Message 'The requested operation is not supported.')
    }
    if ($request.arguments -isnot [PSCustomObject]) {
        return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_REQUEST' -Message 'arguments must be a JSON object.')
    }

    if ($request.operation -eq 'GetCapabilities' -or $request.operation -eq 'GetCatalogs') {
        if (-not (Test-WintilityBridgeExactProperties -Object $request.arguments -Expected @())) {
            return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_ARGUMENT' -Message 'This operation does not accept arguments.')
        }
    }
    else {
        if (-not (Test-WintilityBridgeExactProperties -Object $request.arguments -Expected @('id'))) {
            return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_ARGUMENT' -Message 'The arguments object must contain only id.')
        }
        if ($request.arguments.id -isnot [string] -or
            $request.arguments.id -notmatch '^[A-Za-z][A-Za-z0-9]{2,63}$') {
            return (New-WintilityBridgeErrorResponse -RequestId $requestId -Code 'INVALID_ARGUMENT' -Message 'id must be a valid catalog identifier.')
        }
    }

    return (Invoke-WintilityBridgeOperation -Operation $request.operation -Arguments $request.arguments -RequestId $requestId)
}

function ConvertTo-WintilityBridgeJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Response)

    $json = ConvertTo-Json -InputObject $Response -Depth 100 -Compress -ErrorAction Stop
    $utf8 = New-Object System.Text.UTF8Encoding -ArgumentList @($false, $true)
    $byteCount = $utf8.GetByteCount($json)
    if ($byteCount -gt $script:WintilityBridgeMaxResponseBytes) {
        $id = $null
        if ($null -ne $Response.PSObject.Properties['requestId']) { $id = [string]$Response.requestId }
        $limited = New-WintilityBridgeErrorResponse -RequestId $id -Code 'RESPONSE_TOO_LARGE' -Message 'The response exceeds the configured size limit.'
        $json = ConvertTo-Json -InputObject $limited -Depth 10 -Compress -ErrorAction Stop
    }
    return $json
}

function Read-WintilityBridgeLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.IO.Stream]$InputStream,
        [Parameter(Mandatory)][ref]$Buffer,
        [Parameter(Mandatory)][ref]$Offset,
        [Parameter(Mandatory)][ref]$Count
    )

    $memory = New-Object System.IO.MemoryStream
    $tooLarge = $false
    $received = $false
    while ($true) {
        if ($Offset.Value -ge $Count.Value) {
            $Count.Value = $InputStream.Read($Buffer.Value, 0, $Buffer.Value.Length)
            $Offset.Value = 0
            if ($Count.Value -eq 0) { break }
        }

        $byte = [int]$Buffer.Value[$Offset.Value]
        $Offset.Value++
        $received = $true
        if ($byte -eq 10) { break }
        if (-not $tooLarge) {
            if ($memory.Length -ge $script:WintilityBridgeMaxRequestBytes) {
                $tooLarge = $true
            }
            else {
                $memory.WriteByte([byte]$byte)
            }
        }
    }

    if (-not $received -and $memory.Length -eq 0 -and -not $tooLarge) {
        $memory.Dispose()
        return [PSCustomObject]@{ kind = 'EndOfStream'; text = $null }
    }
    if ($tooLarge) {
        $memory.Dispose()
        return [PSCustomObject]@{ kind = 'TooLarge'; text = $null }
    }

    $bytes = [byte[]]$memory.ToArray()
    $memory.Dispose()
    if ($bytes.Length -gt 0 -and $bytes[$bytes.Length - 1] -eq 13) {
        $trimmed = New-Object byte[] ($bytes.Length - 1)
        if ($trimmed.Length -gt 0) { [Array]::Copy($bytes, $trimmed, $trimmed.Length) }
        $bytes = $trimmed
    }
    try {
        $decoder = New-Object System.Text.UTF8Encoding -ArgumentList @($false, $true)
        return [PSCustomObject]@{ kind = 'Line'; text = $decoder.GetString($bytes) }
    }
    catch {
        return [PSCustomObject]@{ kind = 'InvalidEncoding'; text = $null }
    }
}

function Get-WintilityBridgeLimits {
    return [PSCustomObject]@{
        maxRequestBytes  = $script:WintilityBridgeMaxRequestBytes
        maxResponseBytes = $script:WintilityBridgeMaxResponseBytes
        maxRecentRequestIds = $script:WintilityBridgeMaxRecentRequestIds
        maxNestingDepth = $script:WintilityBridgeMaxNestingDepth
    }
}

Export-ModuleMember -Function Initialize-WintilityBridgeEngine, Invoke-WintilityBridgeRequest, ConvertTo-WintilityBridgeJson, Read-WintilityBridgeLine, Get-WintilityBridgeSupportedOperations, Get-WintilityBridgeLimits, New-WintilityBridgeErrorResponse
