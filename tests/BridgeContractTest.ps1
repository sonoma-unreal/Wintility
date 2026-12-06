#requires -Version 5.1
# Read-only protocol and bridge integration tests. No system settings are changed.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Failures = 0
$script:Root = Split-Path -Parent $PSScriptRoot
$script:BridgePath = Join-Path $script:Root 'bridge\Wintility.Bridge.ps1'
$script:ProtocolPath = Join-Path $script:Root 'bridge\Wintility.Bridge.Protocol.psm1'
$script:Utf8 = New-Object System.Text.UTF8Encoding -ArgumentList @($false, $true)

function Assert-Check {
    param([string]$Name, [bool]$Condition)
    if ($Condition) {
        Write-Host "[PASS] $Name" -ForegroundColor Green
    }
    else {
        Write-Host "[FAIL] $Name" -ForegroundColor Red
        $script:Failures++
    }
}

function New-RequestLine {
    param(
        [string]$Operation = 'GetCapabilities',
        $Arguments = [PSCustomObject]@{},
        [string]$RequestId = ([Guid]::NewGuid().ToString('D')),
        [string]$ProtocolVersion = '1.0'
    )
    return ConvertTo-Json -InputObject ([PSCustomObject]@{
        protocolVersion = $ProtocolVersion
        requestId       = $RequestId
        operation       = $Operation
        arguments       = $Arguments
    }) -Depth 100 -Compress
}

function Start-BridgeProcess {
    param([string]$Path = $script:BridgePath)
    $currentProcess = Get-Process -Id $PID -ErrorAction Stop
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $currentProcess.Path
    $startInfo.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $Path
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $script:Utf8
    $startInfo.StandardErrorEncoding = $script:Utf8

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    if (-not $process.Start()) { throw 'The bridge process did not start.' }
    $stderrTask = $process.StandardError.ReadToEndAsync()
    return [PSCustomObject]@{ Process = $process; StderrTask = $stderrTask }
}

function Read-BridgeResponse {
    param([Parameter(Mandatory)]$Process)
    $stream = $Process.StandardOutput.BaseStream
    $memory = New-Object System.IO.MemoryStream
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    $readBuffer = New-Object byte[] 1
    while ([DateTime]::UtcNow -lt $deadline) {
        $readTask = $stream.ReadAsync($readBuffer, 0, 1)
        $remaining = [int][math]::Max(1, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if (-not $readTask.Wait($remaining)) {
            $memory.Dispose()
            throw 'Timed out waiting for a bridge response line.'
        }
        if ($readTask.Result -eq 0) {
            $memory.Dispose()
            throw 'The bridge closed stdout before returning a response.'
        }
        $byte = [int]$readBuffer[0]
        if ($byte -eq 10) { break }
        $memory.WriteByte([byte]$byte)
    }
    if ([DateTime]::UtcNow -ge $deadline) {
        $memory.Dispose()
        throw 'Timed out waiting for a bridge response line.'
    }
    $bytes = [byte[]]$memory.ToArray()
    $memory.Dispose()
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
        throw 'Bridge stdout unexpectedly began with a UTF-8 BOM.'
    }
    if ($bytes.Length -gt 0 -and $bytes[$bytes.Length - 1] -eq 13) {
        $trimmed = New-Object byte[] ($bytes.Length - 1)
        if ($trimmed.Length -gt 0) { [Array]::Copy($bytes, $trimmed, $trimmed.Length) }
        $bytes = $trimmed
    }
    try {
        $line = $script:Utf8.GetString($bytes)
        return (ConvertFrom-Json -InputObject $line -ErrorAction Stop)
    }
    catch {
        throw 'Bridge stdout contained invalid UTF-8 or non-JSON output.'
    }
}

function Send-BridgeRequest {
    param(
        [Parameter(Mandatory)]$Process,
        [Parameter(Mandatory)][string]$Line
    )
    $Process.StandardInput.WriteLine($Line)
    $Process.StandardInput.Flush()
    return (Read-BridgeResponse -Process $Process)
}

function Assert-ErrorResponse {
    param(
        [Parameter(Mandatory)]$Response,
        [Parameter(Mandatory)][string]$Code,
        [AllowNull()][string]$RequestId
    )
    Assert-Check "$Code response structure" (
        (-not $Response.success) -and
        ($Response.protocolVersion -eq '1.0') -and
        ($Response.error.code -eq $Code) -and
        ($null -ne $Response.error.message) -and
        ($null -ne $Response.error.details) -and
        ($Response.requestId -eq $RequestId)
    )
}

function Stop-BridgeProcess {
    param([Parameter(Mandatory)]$Bridge)
    $process = $Bridge.Process
    if (-not $process.HasExited) {
        $process.StandardInput.Close()
        if (-not $process.WaitForExit(10000)) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            [void]$process.WaitForExit(5000)
        }
    }
    if ($Bridge.StderrTask.IsCompleted) { return [string]$Bridge.StderrTask.Result }
    return ''
}

Write-Host '================================'
Write-Host 'WINTILITY BRIDGE CONTRACT TEST'
Write-Host '================================'

$protocolModule = Import-Module -Name $script:ProtocolPath -Force -PassThru -ErrorAction Stop

# Exercise initialization failure without touching the actual engine files or system state.
$savedConsoleError = [Console]::Error
$diagnosticWriter = New-Object System.IO.StringWriter
try {
    [Console]::SetError($diagnosticWriter)
    $missingRoot = Join-Path $env:TEMP ('WintilityBridgeMissing_' + [Guid]::NewGuid().ToString('N'))
    $initialized = & $protocolModule {
        param($Path)
        Initialize-WintilityBridgeEngine -RootPath $Path
    } $missingRoot
}
finally {
    [Console]::SetError($savedConsoleError)
}
Assert-Check 'Engine initialization failure is explicit' ((-not $initialized) -and ($diagnosticWriter.ToString().Length -gt 0))
$initializationRequest = New-RequestLine -RequestId ([Guid]::NewGuid().ToString('D'))
$initializationFailure = & $protocolModule {
    param($Line)
    Invoke-WintilityBridgeRequest -Line $Line
} $initializationRequest
Assert-Check 'Engine initialization failures have a structured error response' (
    (-not $initializationFailure.success) -and
    ($initializationFailure.error.code -eq 'ENGINE_INITIALIZATION_FAILED')
)
$diagnosticWriter.Dispose()

$engineInitialized = & $protocolModule {
    param($Path)
    Initialize-WintilityBridgeEngine -RootPath $Path
} $script:Root
Assert-Check 'Existing engine initializes without WPF' $engineInitialized
$loadedPresentationFramework = @([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'PresentationFramework' }).Count -gt 0
Assert-Check 'Bridge protocol module does not load WPF' (-not $loadedPresentationFramework)

# Deterministic status cases use injected readers. The test values are in-memory objects only.
$fixtureSetting = [PSCustomObject]@{
    registry = @(
        [PSCustomObject]@{ path = 'HKCU:\Software\BridgeFixture'; name = 'First' }
        [PSCustomObject]@{ path = 'HKCU:\Software\BridgeFixture'; name = 'Second' }
    )
}
$appliedCheckFalse = { param($Setting) $false }
$mixedReader = {
    param($Path, $Name)
    if ($Name -eq 'First') {
        return [PSCustomObject]@{ Exists = $true; Value = 0; Kind = 'DWord' }
    }
    return [PSCustomObject]@{ Exists = $false; Value = $null; Kind = $null }
}
$keyReaderExists = { param($Path) [PSCustomObject]@{ Path = $Path } }
$mixedStatus = & $protocolModule {
    param($Setting, $AppliedCheck, $Reader, $KeyReader)
    Get-WintilityBridgeTweakStatus -Setting $Setting -AppliedCheck $AppliedCheck -RegistryReader $Reader -RegistryKeyReader $KeyReader
} $fixtureSetting $appliedCheckFalse $mixedReader $keyReaderExists
Assert-Check 'Mixed registry values are not reported as off' ($mixedStatus.status -eq 'notAppliedOrMixed')

$readFailure = { param($Path, $Name) throw 'simulated read failure' }
$unknownStatus = & $protocolModule {
    param($Setting, $AppliedCheck, $Reader, $KeyReader)
    Get-WintilityBridgeTweakStatus -Setting $Setting -AppliedCheck $AppliedCheck -RegistryReader $Reader -RegistryKeyReader $KeyReader
} $fixtureSetting $appliedCheckFalse $readFailure $keyReaderExists
Assert-Check 'Registry read failures produce unknown status' (($unknownStatus.status -eq 'unknown') -and ($unknownStatus.reason -match 'could not be read'))
$unknownStatusResponse = & $protocolModule {
    param($Status)
    New-WintilityBridgeTweakStatusResponse -RequestId '4a4b95d7-b754-4f4a-ae82-8ae09359569f' -Id 'BridgeFixture' -Status $Status
} $unknownStatus
Assert-Check 'Unknown status is reported as STATUS_UNAVAILABLE' (
    (-not $unknownStatusResponse.success) -and
    ($unknownStatusResponse.error.code -eq 'STATUS_UNAVAILABLE') -and
    ($unknownStatusResponse.error.details.status -eq 'unknown') -and
    ($unknownStatusResponse.error.details.reason -eq $unknownStatus.reason)
)

$missingKeyReader = {
    param($Path)
    $missing = New-Object System.Management.Automation.ItemNotFoundException
    throw $missing
}
$missingStatus = & $protocolModule {
    param($Setting, $AppliedCheck, $Reader, $KeyReader)
    Get-WintilityBridgeTweakStatus -Setting $Setting -AppliedCheck $AppliedCheck -RegistryReader $Reader -RegistryKeyReader $KeyReader
} $fixtureSetting $appliedCheckFalse $mixedReader $missingKeyReader
Assert-Check 'Missing keys remain a known non-applied state' ($missingStatus.status -eq 'notAppliedOrMixed')

$alreadyApplied = { param($Setting) $true }
$appliedStatus = & $protocolModule {
    param($Setting, $AppliedCheck, $Reader, $KeyReader)
    Get-WintilityBridgeTweakStatus -Setting $Setting -AppliedCheck $AppliedCheck -RegistryReader $Reader -RegistryKeyReader $KeyReader
} $fixtureSetting $alreadyApplied $readFailure $keyReaderExists
Assert-Check 'Existing engine applied state is preserved' ($appliedStatus.status -eq 'applied')

# Exercise strict UTF-8 decoding directly with an in-memory stream.
$invalidUtf8Bytes = New-Object byte[] 2
$invalidUtf8Bytes[0] = 255
$invalidUtf8Bytes[1] = 10
$invalidUtf8Stream = New-Object System.IO.MemoryStream -ArgumentList (,$invalidUtf8Bytes)
$inputBuffer = New-Object byte[] 4096
$inputOffset = 0
$inputCount = 0
$invalidUtf8Line = Read-WintilityBridgeLine -InputStream $invalidUtf8Stream -Buffer ([ref]$inputBuffer) -Offset ([ref]$inputOffset) -Count ([ref]$inputCount)
$invalidUtf8Stream.Dispose()
Assert-Check 'Invalid UTF-8 is rejected' ($invalidUtf8Line.kind -eq 'InvalidEncoding')

$invalidCatalogRoot = Join-Path $env:TEMP ('WintilityBridgeInvalidCatalog_' + [Guid]::NewGuid().ToString('N'))
$invalidCatalogBridge = $null
try {
    $invalidCatalogBridgeDirectory = Join-Path $invalidCatalogRoot 'bridge'
    New-Item -ItemType Directory -Path $invalidCatalogBridgeDirectory -Force | Out-Null
    Copy-Item -LiteralPath $script:BridgePath -Destination (Join-Path $invalidCatalogBridgeDirectory 'Wintility.Bridge.ps1')
    Copy-Item -LiteralPath $script:ProtocolPath -Destination (Join-Path $invalidCatalogBridgeDirectory 'Wintility.Bridge.Protocol.psm1')
    foreach ($directory in @('core', 'commands', 'config')) {
        Copy-Item -LiteralPath (Join-Path $script:Root $directory) -Destination $invalidCatalogRoot -Recurse
    }
    Set-Content -LiteralPath (Join-Path $invalidCatalogRoot 'config\performance.json') -Value '{"schemaVersion":2,"settings":[]}' -Encoding UTF8
    $invalidCatalogBridge = Start-BridgeProcess -Path (Join-Path $invalidCatalogBridgeDirectory 'Wintility.Bridge.ps1')
    $invalidCatalogResponse = Send-BridgeRequest -Process $invalidCatalogBridge.Process -Line (New-RequestLine -Operation 'GetCatalogs')
    Assert-Check 'Invalid catalogs return CONFIG_INVALID rather than partial metadata' (
        (-not $invalidCatalogResponse.success) -and
        ($invalidCatalogResponse.error.code -eq 'CONFIG_INVALID') -and
        ($invalidCatalogResponse.error.details.catalogs.Count -gt 0)
    )
    $afterInvalidCatalog = Send-BridgeRequest -Process $invalidCatalogBridge.Process -Line (New-RequestLine)
    Assert-Check 'Bridge remains usable after catalog validation failure' $afterInvalidCatalog.success
    [void](Stop-BridgeProcess -Bridge $invalidCatalogBridge)
}
catch {
    Write-Host ('[FAIL] Invalid catalog process test: ' + $_.Exception.Message) -ForegroundColor Red
    $script:Failures++
}
finally {
    if ($null -ne $invalidCatalogBridge) {
        if (-not $invalidCatalogBridge.Process.HasExited) { [void](Stop-BridgeProcess -Bridge $invalidCatalogBridge) }
        $invalidCatalogBridge.Process.Dispose()
    }
    if (Test-Path -LiteralPath $invalidCatalogRoot) {
        Remove-Item -LiteralPath $invalidCatalogRoot -Recurse -Force
    }
}

$startupFixtureRoot = Join-Path $env:TEMP ('WintilityBridgeStartupFailure_' + [Guid]::NewGuid().ToString('N'))
$startupFixtureDirectory = Join-Path $startupFixtureRoot 'bridge'
$startupFixtureBridge = Join-Path $startupFixtureDirectory 'Wintility.Bridge.ps1'
$startupFixtureProcess = $null
try {
    New-Item -ItemType Directory -Path $startupFixtureDirectory -Force | Out-Null
    Copy-Item -LiteralPath $script:BridgePath -Destination $startupFixtureBridge
    Copy-Item -LiteralPath $script:ProtocolPath -Destination (Join-Path $startupFixtureDirectory 'Wintility.Bridge.Protocol.psm1')
    $startupFixtureProcess = Start-BridgeProcess -Path $startupFixtureBridge
    $startupFailureResponse = Send-BridgeRequest -Process $startupFixtureProcess.Process -Line (New-RequestLine)
    Assert-Check 'Process startup engine failures return ENGINE_INITIALIZATION_FAILED' (
        (-not $startupFailureResponse.success) -and
        ($startupFailureResponse.error.code -eq 'ENGINE_INITIALIZATION_FAILED')
    )
    $startupStderr = Stop-BridgeProcess -Bridge $startupFixtureProcess
    Assert-Check 'Engine initialization diagnostics go to stderr' ($startupStderr -match 'engine initialization failed')
    Assert-Check 'Bridge remains usable through EOF after engine initialization failure' (
        ($startupFixtureProcess.Process.ExitCode -eq 0) -and
        ($startupFixtureProcess.Process.StandardOutput.BaseStream.ReadByte() -eq -1)
    )
}
catch {
    Write-Host ('[FAIL] Engine initialization process test: ' + $_.Exception.Message) -ForegroundColor Red
    $script:Failures++
}
finally {
    if ($null -ne $startupFixtureProcess) {
        if (-not $startupFixtureProcess.Process.HasExited) { [void](Stop-BridgeProcess -Bridge $startupFixtureProcess) }
        $startupFixtureProcess.Process.Dispose()
    }
    if (Test-Path -LiteralPath $startupFixtureRoot) {
        Remove-Item -LiteralPath $startupFixtureRoot -Recurse -Force
    }
}

$bridge = $null
$stderr = ''
try {
    $bridge = Start-BridgeProcess
    $process = $bridge.Process

    $capabilityId = [Guid]::NewGuid().ToString('D')
    $capabilities = Send-BridgeRequest -Process $process -Line (New-RequestLine -RequestId $capabilityId)
    Assert-Check 'Capabilities response echoes UUID and protocol version' (($capabilities.success) -and ($capabilities.requestId -eq $capabilityId) -and ($capabilities.protocolVersion -eq '1.0'))
    Assert-Check 'Capabilities include actual runtime and process architecture' (
        ($capabilities.result.powerShellVersion -eq $PSVersionTable.PSVersion.ToString()) -and
        ($capabilities.result.powerShellEdition -eq $PSVersionTable.PSEdition) -and
        ($capabilities.result.is64BitProcess -eq [Environment]::Is64BitProcess) -and
        ($capabilities.result.pointerSizeBits -eq ([IntPtr]::Size * 8)) -and
        (@('x86','x64','arm','arm64','ia64') -contains $capabilities.result.processArchitecture -or $capabilities.result.processArchitecture -match '^unknown-0x[0-9A-F]{4}$') -and
        ($capabilities.result.processArchitecture -match '^unknown-0x[0-9A-F]{4}$' -or
            (($capabilities.result.processArchitecture -in @('x64','arm64','ia64')) -eq $capabilities.result.is64BitProcess)) -and
        ($capabilities.result.supportedOperations.Count -eq 5)
    )
    Assert-Check 'Capabilities include documented limits' (
        ($capabilities.result.limits.maxRequestBytes -eq 65536) -and
        ($capabilities.result.limits.maxResponseBytes -eq 8388608) -and
        ($capabilities.result.limits.maxRecentRequestIds -eq 1024) -and
        ($capabilities.result.limits.maxNestingDepth -eq 64)
    )

    $catalogResponse = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetCatalogs')
    $catalogFiles = @('personalization', 'performance', 'privacy', 'ads', 'internet', 'storage', 'debloat')
    Assert-Check 'Catalog operation returns all seven validated catalogs and presets' (
        ($catalogResponse.success) -and
        ($catalogResponse.result.catalogs.Count -eq 7) -and
        ($catalogResponse.result.presets.presetCount -eq 3) -and
        ($catalogResponse.result.presets.schemaVersion -eq 1) -and
        ($catalogResponse.result.presets.items.Count -eq 3)
    )
    foreach ($catalogId in $catalogFiles) {
        $sourcePath = Join-Path $script:Root ('config\' + $catalogId + '.json')
        $source = Get-Content -LiteralPath $sourcePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $actual = @($catalogResponse.result.catalogs | Where-Object { $_.id -eq $catalogId }) | Select-Object -First 1
        Assert-Check "Catalog metadata matches $catalogId.json" (
            ($null -ne $actual) -and
            ($actual.schemaVersion -eq $source.schemaVersion) -and
            ($actual.settingCount -eq @($source.settings).Count)
        )
    }
    $sourcePresets = Get-Content -LiteralPath (Join-Path $script:Root 'config\presets.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $actualPresetsJson = ConvertTo-Json -InputObject @($catalogResponse.result.presets.items) -Depth 100 -Compress
    $sourcePresetsJson = ConvertTo-Json -InputObject @($sourcePresets.presets) -Depth 100 -Compress
    Assert-Check 'Preset definitions are returned without reconstruction' ($actualPresetsJson -eq $sourcePresetsJson)

    $definitionId = [Guid]::NewGuid().ToString('D')
    $definition = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetTweakDefinition' -Arguments ([PSCustomObject]@{ id = 'DisableBackgroundApps' }) -RequestId $definitionId)
    $sourcePerformance = Get-Content -LiteralPath (Join-Path $script:Root 'config\performance.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $sourceDefinition = @($sourcePerformance.settings | Where-Object { $_.id -eq 'DisableBackgroundApps' }) | Select-Object -First 1
    $actualDefinitionJson = ConvertTo-Json -InputObject $definition.result -Depth 100 -Compress
    $sourceDefinitionJson = ConvertTo-Json -InputObject $sourceDefinition -Depth 100 -Compress
    Assert-Check 'Tweak definition preserves the complete source object' (($definition.success) -and ($definition.requestId -eq $definitionId) -and ($actualDefinitionJson -eq $sourceDefinitionJson))

    $status = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetTweakStatus' -Arguments ([PSCustomObject]@{ id = 'DisableBackgroundApps' }))
    $validStatuses = @('applied', 'notAppliedOrMixed')
    $statusValid = ($status.success -and ($validStatuses -contains $status.result.status) -and ($status.result.id -eq 'DisableBackgroundApps'))
    if (-not $status.success) {
        $statusValid = ($status.error.code -eq 'STATUS_UNAVAILABLE') -and ($status.error.details.status -eq 'unknown')
    }
    Assert-Check 'Live tweak status is read-only and has a documented status' $statusValid

    $compatibility = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetCompatibility' -Arguments ([PSCustomObject]@{ id = 'DisableBackgroundApps' }))
    Assert-Check 'Compatibility reflects environment and definition requirements' (
        ($compatibility.success) -and
        ($compatibility.result.environment.IsWindowsOS -eq $capabilities.result.isWindowsOS) -and
        ($compatibility.result.environment.IsAdmin -eq $capabilities.result.isAdmin) -and
        ($compatibility.result.requirements.requiresAdmin -eq $definition.result.requiresAdmin) -and
        ($compatibility.result.requirements.risk -eq $definition.result.risk) -and
        ($compatibility.result.compatibility.status -eq 'unknown')
    )

    $response = Send-BridgeRequest -Process $process -Line '{'
    Assert-ErrorResponse -Response $response -Code 'INVALID_JSON' -RequestId $null

    $response = Send-BridgeRequest -Process $process -Line '{"protocolVersion":"1.0","requestId":"bad-id","operation":"GetCapabilities","arguments":{}}'
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $null

    $missingVersionId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line ('{"requestId":"' + $missingVersionId + '","operation":"GetCapabilities","arguments":{}}')
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $missingVersionId

    $unsupportedId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -ProtocolVersion '2.0' -RequestId $unsupportedId)
    Assert-ErrorResponse -Response $response -Code 'UNSUPPORTED_PROTOCOL_VERSION' -RequestId $unsupportedId

    $missingOperationId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line ('{"protocolVersion":"1.0","requestId":"' + $missingOperationId + '","arguments":{}}')
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $missingOperationId

    $unknownOperationId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'Invoke-Expression' -RequestId $unknownOperationId)
    Assert-ErrorResponse -Response $response -Code 'UNKNOWN_OPERATION' -RequestId $unknownOperationId

    $missingArgumentsId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line ('{"protocolVersion":"1.0","requestId":"' + $missingArgumentsId + '","operation":"GetCapabilities"}')
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $missingArgumentsId

    $invalidArgumentsId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetTweakDefinition' -Arguments ([PSCustomObject]@{ id = 42 }) -RequestId $invalidArgumentsId)
    Assert-ErrorResponse -Response $response -Code 'INVALID_ARGUMENT' -RequestId $invalidArgumentsId

    $unknownTweakId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetTweakDefinition' -Arguments ([PSCustomObject]@{ id = 'UnknownTweak' }) -RequestId $unknownTweakId)
    Assert-ErrorResponse -Response $response -Code 'NOT_FOUND' -RequestId $unknownTweakId

    $unknownStatusId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetTweakStatus' -Arguments ([PSCustomObject]@{ id = 'UnknownTweak' }) -RequestId $unknownStatusId)
    Assert-ErrorResponse -Response $response -Code 'NOT_FOUND' -RequestId $unknownStatusId

    $unknownCompatibilityId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetCompatibility' -Arguments ([PSCustomObject]@{ id = 'UnknownTweak' }) -RequestId $unknownCompatibilityId)
    Assert-ErrorResponse -Response $response -Code 'NOT_FOUND' -RequestId $unknownCompatibilityId

    $unknownFieldId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line ('{"protocolVersion":"1.0","requestId":"' + $unknownFieldId + '","operation":"GetCapabilities","arguments":{},"extra":true}')
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $unknownFieldId

    $duplicateField = Send-BridgeRequest -Process $process -Line '{"protocolVersion":"1.0","requestId":"d6c6d842-10fd-4a56-a21c-6e32e0f99935","operation":"GetCapabilities","operation":"GetCatalogs","arguments":{}}'
    Assert-ErrorResponse -Response $duplicateField -Code 'INVALID_REQUEST' -RequestId $null

    $escapedDuplicateField = Send-BridgeRequest -Process $process -Line '{"protocolVersion":"1.0","requestId":"d6c6d842-10fd-4a56-a21c-6e32e0f99936","operation":"GetCapabilities","arguments":{"id":"DisableBackgroundApps","\u0069d":"UnknownTweak"}}'
    Assert-ErrorResponse -Response $escapedDuplicateField -Code 'INVALID_REQUEST' -RequestId $null

    $unknownArgumentId = [Guid]::NewGuid().ToString('D')
    $response = Send-BridgeRequest -Process $process -Line (New-RequestLine -Operation 'GetTweakDefinition' -Arguments ([PSCustomObject]@{ id = 'DisableBackgroundApps'; extra = $true }) -RequestId $unknownArgumentId)
    Assert-ErrorResponse -Response $response -Code 'INVALID_ARGUMENT' -RequestId $unknownArgumentId

    $deepNestingId = [Guid]::NewGuid().ToString('D')
    $deepArguments = '{"nested":' + ('[' * 65) + '0' + (']' * 65) + '}'
    $deepNestingLine = '{"protocolVersion":"1.0","requestId":"' + $deepNestingId + '","operation":"GetCapabilities","arguments":' + $deepArguments + '}'
    $response = Send-BridgeRequest -Process $process -Line $deepNestingLine
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $null

    $duplicateId = [Guid]::NewGuid().ToString('D')
    $duplicateRequest = New-RequestLine -RequestId $duplicateId
    $firstDuplicateResponse = Send-BridgeRequest -Process $process -Line $duplicateRequest
    $secondDuplicateResponse = Send-BridgeRequest -Process $process -Line $duplicateRequest
    Assert-Check 'Duplicate request IDs are rejected within the session' (($firstDuplicateResponse.success) -and ($secondDuplicateResponse.error.code -eq 'DUPLICATE_REQUEST_ID') -and ($secondDuplicateResponse.requestId -eq $duplicateId))

    $oversizedLine = 'x' * 65537
    $response = Send-BridgeRequest -Process $process -Line $oversizedLine
    Assert-ErrorResponse -Response $response -Code 'INVALID_REQUEST' -RequestId $null
    $afterOversized = Send-BridgeRequest -Process $process -Line (New-RequestLine)
    Assert-Check 'Bridge continues after discarding an oversized line' $afterOversized.success

    $process.StandardInput.Close()
    Assert-Check 'Bridge exits cleanly on stdin EOF' ($process.WaitForExit(10000) -and ($process.ExitCode -eq 0))
    Assert-Check 'No unstructured or extra stdout lines were emitted' ($process.StandardOutput.BaseStream.ReadByte() -eq -1)
    if ($bridge.StderrTask.IsCompleted) {
        $stderr = [string]$bridge.StderrTask.Result
    }
    Assert-Check 'Successful requests produced no diagnostic noise' ([string]::IsNullOrWhiteSpace($stderr))
}
catch {
    Write-Host ('[FAIL] Bridge integration: ' + $_.Exception.Message) -ForegroundColor Red
    $script:Failures++
}
finally {
    if ($null -ne $bridge) {
        if (-not $bridge.Process.HasExited) { $stderr = Stop-BridgeProcess -Bridge $bridge }
        $bridge.Process.Dispose()
    }
}

# Unexpected process termination is observed by the parent; translating it to a
# client-facing error belongs to the future C# process supervisor.
$terminationBridge = $null
try {
    $terminationBridge = Start-BridgeProcess
    $terminationProcessId = $terminationBridge.Process.Id
    Stop-Process -Id $terminationProcessId -Force -ErrorAction Stop
    $terminated = $terminationBridge.Process.WaitForExit(10000)
    $stdoutClosed = ($terminationBridge.Process.StandardOutput.BaseStream.ReadByte() -eq -1)
    Assert-Check 'Unexpected bridge termination closes the process streams' ($terminated -and $stdoutClosed)
}
catch {
    Write-Host ('[FAIL] Unexpected process termination test: ' + $_.Exception.Message) -ForegroundColor Red
    $script:Failures++
}
finally {
    if ($null -ne $terminationBridge) {
        if (-not $terminationBridge.Process.HasExited) {
            Stop-Process -Id $terminationBridge.Process.Id -Force -ErrorAction SilentlyContinue
            [void]$terminationBridge.Process.WaitForExit(5000)
        }
        $terminationBridge.Process.Dispose()
    }
}

# Verify the response-size fallback without spawning or changing Windows state.
$largeResponse = [PSCustomObject]@{
    protocolVersion = '1.0'
    requestId = [Guid]::NewGuid().ToString('D')
    success = $true
    result = [PSCustomObject]@{ payload = ('x' * 8388609) }
}
$limitedJson = ConvertTo-WintilityBridgeJson -Response $largeResponse
$limitedResponse = ConvertFrom-Json -InputObject $limitedJson
Assert-Check 'Oversized results become RESPONSE_TOO_LARGE' ((-not $limitedResponse.success) -and ($limitedResponse.error.code -eq 'RESPONSE_TOO_LARGE'))

Write-Host ''
if ($script:Failures -eq 0) {
    Write-Host 'RESULT: PASS' -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: FAIL ($($script:Failures) check(s))" -ForegroundColor Red
exit 1
