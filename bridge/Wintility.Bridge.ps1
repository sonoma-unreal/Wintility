#requires -Version 5.1
[CmdletBinding()]
param()

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'

$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList @($false, $true)
$stdoutWriter = $null
$protocolModule = $null

try {
    $stdout = [Console]::OpenStandardOutput()
    $stdoutWriter = New-Object System.IO.StreamWriter -ArgumentList @($stdout, $utf8NoBom)
    $stdoutWriter.AutoFlush = $true
    $stdoutWriter.NewLine = "`n"

    # Prevent any host-oriented output from reaching the protocol stream.
    [Console]::SetOut([System.IO.TextWriter]::Null)

    $protocolPath = Join-Path $PSScriptRoot 'Wintility.Bridge.Protocol.psm1'
    $protocolModule = Import-Module -Name $protocolPath -Force -PassThru -ErrorAction Stop -WarningAction SilentlyContinue

    $rootPath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..') -ErrorAction Stop).Path
    [void](Initialize-WintilityBridgeEngine -RootPath $rootPath)

    $inputStream = [Console]::OpenStandardInput()
    $inputBuffer = New-Object byte[] 4096
    $inputOffset = 0
    $inputCount = 0

    while ($true) {
        $line = Read-WintilityBridgeLine -InputStream $inputStream -Buffer ([ref]$inputBuffer) -Offset ([ref]$inputOffset) -Count ([ref]$inputCount)
        if ($line.kind -eq 'EndOfStream') { break }

        if ($line.kind -eq 'TooLarge') {
            $response = New-WintilityBridgeErrorResponse -RequestId $null -Code 'INVALID_REQUEST' -Message 'The request line exceeds the configured size limit.' -Details @{ maxRequestBytes = (Get-WintilityBridgeLimits).maxRequestBytes }
        }
        elseif ($line.kind -eq 'InvalidEncoding') {
            $response = New-WintilityBridgeErrorResponse -RequestId $null -Code 'INVALID_JSON' -Message 'The request line is not valid UTF-8 JSON.'
        }
        else {
            try {
                $response = Invoke-WintilityBridgeRequest -Line $line.text
            }
            catch {
                [Console]::Error.WriteLine(('Wintility bridge dispatcher failure: {0}' -f $_.Exception.Message))
                $response = New-WintilityBridgeErrorResponse -RequestId $null -Code 'INTERNAL_ERROR' -Message 'The request could not be processed.'
            }
        }

        try {
            $json = ConvertTo-WintilityBridgeJson -Response $response
            $stdoutWriter.WriteLine($json)
        }
        catch {
            [Console]::Error.WriteLine(('Wintility bridge response serialization failed: {0}' -f $_.Exception.Message))
            exit 2
        }
    }

    $stdoutWriter.Flush()
    exit 0
}
catch {
    [Console]::Error.WriteLine(('Wintility bridge startup failed: {0}' -f $_.Exception.Message))
    exit 1
}
finally {
    if ($null -ne $stdoutWriter) { $stdoutWriter.Dispose() }
}
