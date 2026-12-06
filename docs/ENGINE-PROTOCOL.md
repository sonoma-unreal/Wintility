# Wintility PowerShell Engine Protocol

## Purpose and status

This document describes protocol version `1.0` implemented by the read-only PowerShell bridge. The bridge keeps the existing PowerShell engine authoritative and exposes only five allowlisted operations. It does not expose registry writes, optimization execution, backup/restore, arbitrary commands, script paths, or executable selection.

The bridge is launched as a separate process with a fixed script path, for example:

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File .\bridge\Wintility.Bridge.ps1
```

PowerShell 7 can run the same bridge with `pwsh.exe` when that runtime is installed and separately tested. The bridge reports the runtime actually executing it. The bridge itself does not select or launch a PowerShell runtime.

## Transport and framing

- Standard input and standard output carry UTF-8 JSON Lines.
- Each input line is one complete request. Each response is one complete JSON object followed by LF.
- CRLF input is accepted. A final request without a trailing newline is processed at EOF.
- Empty lines and invalid UTF-8 lines receive structured errors.
- Stdout is protocol-only. Diagnostics are sent to stderr; engine log initialization is not invoked.
- Requests are processed sequentially in one process. EOF on stdin ends the process.
- The bridge initializes Core and the Settings engine module once. The Settings module imports the non-WPF Shell module; the bridge does not import the WPF UI module or WPF assemblies.
- Engine initialization failure is logged to stderr. The process remains available and returns `ENGINE_INITIALIZATION_FAILED` for otherwise valid requests.
- This milestone has no C# supervisor and cannot impose a parent-side operation timeout. A future host must enforce request timeouts and detect process termination.

## Limits

| Limit | Value | Behavior |
|---|---:|---|
| Request line | 65,536 UTF-8 bytes before LF, including an optional CR | The rest of an oversized line is discarded; `INVALID_REQUEST` is returned with `maxRequestBytes`. |
| Response JSON | 8,388,608 UTF-8 bytes, excluding LF | The response is replaced with `RESPONSE_TOO_LARGE`; JSON is never truncated. |
| Recent request IDs | 1,024 | A UUID is rejected with `DUPLICATE_REQUEST_ID` while it remains in the recent-ID window. |
| JSON nesting | 64 levels (root is level 0) | Deeper input is rejected with `INVALID_REQUEST`. |

The bridge uses explicit UTF-8 without a BOM for decoding and encoding. Byte limits are measured on UTF-8 bytes, not PowerShell string length.

## Request schema

Every request must have exactly these four properties; unknown, missing, and duplicate JSON properties (including duplicate names written using JSON escapes) are rejected:

```json
{
  "protocolVersion": "1.0",
  "requestId": "c9b9e871-6b39-45cf-b63c-049a7316f62d",
  "operation": "GetCapabilities",
  "arguments": {}
}
```

- `protocolVersion` is the string `"1.0"`.
- `requestId` is a UUID in canonical `D` format. It is normalized to lowercase in responses.
- `operation` is an exact, case-sensitive allowlisted name.
- `arguments` is a JSON object. Its allowed properties depend on the operation.
- `GetCapabilities` and `GetCatalogs` require an empty arguments object.
- `GetTweakDefinition`, `GetTweakStatus`, and `GetCompatibility` require exactly one string property, `id`. IDs must match the catalog identifier pattern `^[A-Za-z][A-Za-z0-9]{2,63}$`.
- The bridge accepts no caller-supplied command, registry path, script path, executable path, or PowerShell arguments.
- Duplicate JSON property names are rejected case-sensitively after JSON escape decoding, including duplicates at nested levels.

Malformed JSON and invalid/missing UUIDs receive `requestId: null`, because no valid correlation ID can be echoed. A syntactically valid UUID is recorded before the remaining request fields are validated, so a later request cannot reuse it within the recent-ID window.

## Response schema

Success:

```json
{
  "protocolVersion": "1.0",
  "requestId": "c9b9e871-6b39-45cf-b63c-049a7316f62d",
  "success": true,
  "result": {}
}
```

Failure:

```json
{
  "protocolVersion": "1.0",
  "requestId": "c9b9e871-6b39-45cf-b63c-049a7316f62d",
  "success": false,
  "error": {
    "code": "UNKNOWN_OPERATION",
    "message": "The requested operation is not supported.",
    "details": {}
  }
}
```

Responses always use protocol version `1.0`; they echo a valid normalized request UUID. Failure messages are stable, generic text. Internal exceptions and paths are written to stderr rather than returned.

## Operations

### `GetCapabilities`

Arguments: `{}`.

Uses `Get-WintilityVersion` and `Get-WintilityEnvironment`, plus values read from the actual PowerShell process. It returns product, engine version, edition, PowerShell version/major/edition, PowerShell 7 flag, Windows flag/build, administrator status, process architecture/bitness, protocol version, supported operations, and protocol limits. Architecture comes from the runtime's process-architecture API when available; the PowerShell 5.1 fallback inspects the PE machine type of the current process executable. The environment variable `PROCESSOR_ARCHITECTURE` is not used as the source of truth.

Successful example:

```json
{"protocolVersion":"1.0","requestId":"c9b9e871-6b39-45cf-b63c-049a7316f62d","operation":"GetCapabilities","arguments":{}}
{"protocolVersion":"1.0","requestId":"c9b9e871-6b39-45cf-b63c-049a7316f62d","success":true,"result":{"product":"Wintility","engineVersion":"5.2","edition":"Fall Update","powerShellVersion":"5.1.26100.10068","powerShellMajor":5,"isPowerShell7":false,"isWindowsOS":true,"windowsBuild":26100,"isAdmin":false,"powerShellEdition":"Desktop","processArchitecture":"x64","is64BitProcess":true,"pointerSizeBits":64,"protocolVersion":"1.0","supportedOperations":["GetCapabilities","GetCatalogs","GetTweakDefinition","GetTweakStatus","GetCompatibility"],"limits":{"maxRequestBytes":65536,"maxResponseBytes":8388608,"maxRecentRequestIds":1024,"maxNestingDepth":64}}}
```

The runtime and host values in this example are illustrative; actual values come from the process.

Failed example (unexpected argument):

```json
{"protocolVersion":"1.0","requestId":"6af75fe9-65c7-41af-8883-b02698c49328","operation":"GetCapabilities","arguments":{"verbose":true}}
{"protocolVersion":"1.0","requestId":"6af75fe9-65c7-41af-8883-b02698c49328","success":false,"error":{"code":"INVALID_ARGUMENT","message":"This operation does not accept arguments.","details":{}}}
```

### `GetCatalogs`

Arguments: `{}`.

Uses `Get-WintilityTweakConfigNames`, `Get-WintilityConfigNames`, `Get-WintilityConfig`, and preset-reference validation. It returns the seven existing tweak catalog IDs, schema versions, setting counts, and the original preset objects under a separate `presets` object with its schema version and count. It validates every catalog, presets, and preset references before returning anything. Any validation failure returns `CONFIG_INVALID`, not a partial list.

Successful example:

```json
{"protocolVersion":"1.0","requestId":"bf9e62a1-9e45-4670-93cc-9170adce1b26","operation":"GetCatalogs","arguments":{}}
{"protocolVersion":"1.0","requestId":"bf9e62a1-9e45-4670-93cc-9170adce1b26","success":true,"result":{"catalogs":[{"id":"personalization","schemaVersion":1,"settingCount":30},{"id":"performance","schemaVersion":1,"settingCount":10},{"id":"privacy","schemaVersion":1,"settingCount":12},{"id":"ads","schemaVersion":1,"settingCount":9},{"id":"internet","schemaVersion":1,"settingCount":7},{"id":"storage","schemaVersion":1,"settingCount":5},{"id":"debloat","schemaVersion":1,"settingCount":14}],"presets":{"schemaVersion":1,"presetCount":3,"items":[{"name":"Performance","description":"Conservative performance settings. Nothing here removes features.","settings":["DisableTransparency","DisableBackgroundApps"]},{"name":"Privacy","description":"Limits ad personalization. Does not disable telemetry.","settings":["DisableAdvertisingId","DisableTailoredExperiences"]},{"name":"Gaming","description":"Gaming-oriented settings. Each one has a cost, shown in its description.","settings":["EnableHardwareGpuScheduling","DisableGameDvr"]}]}}}
```

Failed example (invalid catalog or preset references):

```json
{"protocolVersion":"1.0","requestId":"ccf388c0-bad0-498f-b45c-29a65e51639d","operation":"GetCatalogs","arguments":{}}
{"protocolVersion":"1.0","requestId":"ccf388c0-bad0-498f-b45c-29a65e51639d","success":false,"error":{"code":"CONFIG_INVALID","message":"One or more optimization catalogs failed validation.","details":{"catalogs":[{"configId":"performance","problems":["performance.json has an unsupported schemaVersion."]}]}}}
```

The failing detail is illustrative; the current catalog files validate successfully in the contract tests.

### `GetTweakDefinition`

Arguments: `{"id":"DisableBackgroundApps"}`.

Uses `Find-WintilitySetting -Id` and returns the complete original setting object without reconstructing or renaming fields.

Successful example:

```json
{"protocolVersion":"1.0","requestId":"7296a45e-212b-4569-9dbb-533c2137be20","operation":"GetTweakDefinition","arguments":{"id":"DisableBackgroundApps"}}
{"protocolVersion":"1.0","requestId":"7296a45e-212b-4569-9dbb-533c2137be20","success":true,"result":{"id":"DisableBackgroundApps","name":"Stop apps running in the background","description":"Blocks Store apps from running in the background. Apps may miss notifications and sync until you open them.","tab":"Performance","category":"Background","icon":"PowerOff","risk":"Medium","action":"registry","requiresAdmin":false,"requiresRestart":false,"requiresLogoff":false,"reversible":true,"enabledByDefault":false,"registry":{"path":"HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications","name":"GlobalUserDisabled","type":"DWord","appliedValue":1,"defaultValue":0}}}
```

Failed example (unknown but well-formed ID):

```json
{"protocolVersion":"1.0","requestId":"f0cc1d86-4a56-45a3-81fc-df914ef805e5","operation":"GetTweakDefinition","arguments":{"id":"UnknownTweak"}}
{"protocolVersion":"1.0","requestId":"f0cc1d86-4a56-45a3-81fc-df914ef805e5","success":false,"error":{"code":"NOT_FOUND","message":"No tweak has the requested identifier.","details":{}}}
```

### `GetTweakStatus`

Arguments: `{"id":"DisableBackgroundApps"}`.

Uses `Find-WintilitySetting` and `Test-WintilitySettingApplied`. A false result is further checked with existing registry-reading functions to distinguish ordinary missing/mismatched values from read errors. It never writes registry data.

Successful example:

```json
{"protocolVersion":"1.0","requestId":"4aa46285-4da7-45f1-b7f6-41d722db5d70","operation":"GetTweakStatus","arguments":{"id":"DisableBackgroundApps"}}
{"protocolVersion":"1.0","requestId":"4aa46285-4da7-45f1-b7f6-41d722db5d70","success":true,"result":{"id":"DisableBackgroundApps","status":"notAppliedOrMixed"}}
```

`applied` means the existing engine’s value comparison matches. `notAppliedOrMixed` means at least one configured value does not match; it does not mean the tweak is definitely off. A read failure returns `STATUS_UNAVAILABLE` with `details.status` set to `unknown`.

Failed example (unavailable read):

```json
{"protocolVersion":"1.0","requestId":"b57c3b0f-f111-4dde-9e66-9848dd08fa20","operation":"GetTweakStatus","arguments":{"id":"DisableBackgroundApps"}}
{"protocolVersion":"1.0","requestId":"b57c3b0f-f111-4dde-9e66-9848dd08fa20","success":false,"error":{"code":"STATUS_UNAVAILABLE","message":"The current tweak status could not be determined.","details":{"status":"unknown","reason":"One or more configured registry values could not be read safely."}}}
```

### `GetCompatibility`

Arguments: `{"id":"DisableBackgroundApps"}`.

Uses `Get-WintilityEnvironment` and the selected original definition. It returns the current environment and requirements actually present in that definition. Compatibility is explicitly `unknown` because the catalogs do not provide a complete per-tweak Windows build matrix.

Successful example:

```json
{"protocolVersion":"1.0","requestId":"0ac03524-a958-4bdf-b166-99c326c53b50","operation":"GetCompatibility","arguments":{"id":"DisableBackgroundApps"}}
{"protocolVersion":"1.0","requestId":"0ac03524-a958-4bdf-b166-99c326c53b50","success":true,"result":{"environment":{"PowerShellVersion":"5.1.26100.10068","PowerShellMajor":5,"IsPowerShell7":false,"IsWindowsOS":true,"WindowBuild":26100,"IsAdmin":false},"requirements":{"requiresAdmin":false,"requiresRestart":false,"requiresLogoff":false,"risk":"Medium","reversible":true,"action":"registry","isAdmin":false,"adminSatisfied":true},"compatibility":{"status":"unknown","reason":"The current catalog does not define per-tweak Windows build compatibility."}}}
```

Failed example (unknown ID):

```json
{"protocolVersion":"1.0","requestId":"2db88369-7d83-481b-9a9f-801dbdfb35df","operation":"GetCompatibility","arguments":{"id":"UnknownTweak"}}
{"protocolVersion":"1.0","requestId":"2db88369-7d83-481b-9a9f-801dbdfb35df","success":false,"error":{"code":"NOT_FOUND","message":"No tweak has the requested identifier.","details":{}}}
```

## Error codes

| Code | Meaning |
|---|---|
| `INVALID_JSON` | The request line is not valid JSON or valid UTF-8 JSON. |
| `INVALID_REQUEST` | The request is not an object, has missing/unknown/duplicate fields, an invalid UUID, exceeds the request-line limit, or exceeds the JSON nesting limit. |
| `UNSUPPORTED_PROTOCOL_VERSION` | The request uses a protocol version other than `1.0`. |
| `UNKNOWN_OPERATION` | The operation is not in the exact allowlist. |
| `INVALID_ARGUMENT` | Operation arguments have missing, unknown, or incorrectly typed fields. |
| `NOT_FOUND` | No catalog definition has the valid requested ID. |
| `CONFIG_INVALID` | A required catalog or preset reference failed validation. Details identify catalog IDs and validation messages. |
| `STATUS_UNAVAILABLE` | A status read failed; error details contain `status: "unknown"` and a non-sensitive reason. |
| `ENGINE_INITIALIZATION_FAILED` | Core or the Settings engine could not initialize. |
| `INTERNAL_ERROR` | An unexpected operation or dispatcher error occurred. |
| `DUPLICATE_REQUEST_ID` | A valid UUID was already used within the recent-ID window. |
| `RESPONSE_TOO_LARGE` | A serialized response would exceed the response byte limit. |

## Status limitations

`Test-WintilitySettingApplied` returns only a boolean. It compares each configured value against `appliedValue`, but does not compare the registry value kind. A false result can represent an untouched, reverted, externally changed, or partially applied tweak. The bridge reports this as `notAppliedOrMixed`; it does not infer a definite “off” state.

The bridge catches registry read errors and checks key access when the existing reader reports a missing value. If Windows reports an inaccessible key as simply absent without an error, the existing registry provider cannot distinguish that case from a missing key. Registry reads are also point-in-time observations and can race with external changes. Process bitness is included because registry views can differ.
