<#
.SYNOPSIS
    PUBG FPS Booster system report for Windows.

.DESCRIPTION
    Reads profiles.json, measures the Windows settings that move PUBG's frame
    time, and prints a drift table. Report only: nothing is written to the
    system or to the game.

.PARAMETER Preset
    Preset key from profiles.json: balanced, competitive, esports.

.PARAMETER Profiles
    Path to profiles.json. Defaults to the file next to this script.

.PARAMETER Json
    Emit the report as JSON instead of a table.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\boost.ps1 -Preset competitive

.NOTES
    Target PowerShell 5.1 (ships with Windows 10 / 11).
#>

[CmdletBinding()]
param(
    [string]$Preset,
    [string]$Profiles,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if (-not $Profiles) {
    $Profiles = Join-Path $PSScriptRoot 'profiles.json'
}

if (-not (Test-Path -LiteralPath $Profiles)) {
    Write-Error "profiles.json not found: $Profiles"
    exit 2
}

try {
    $data = Get-Content -LiteralPath $Profiles -Raw -Encoding UTF8 | ConvertFrom-Json
}
catch {
    Write-Error "profiles.json is not valid JSON: $($_.Exception.Message)"
    exit 2
}

if ($data.schema -ne 1) {
    Write-Error "unsupported schema $($data.schema), expected 1"
    exit 2
}

if (-not $Preset) {
    $Preset = $data.default_preset
}
if (-not $Preset) {
    $Preset = ($data.presets | Get-Member -MemberType NoteProperty | Select-Object -First 1).Name
}

$presetNames = $data.presets | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name
if ($presetNames -notcontains $Preset) {
    Write-Error "unknown preset '$Preset'; available: $($presetNames -join ', ')"
    exit 2
}

$settings = $data.presets.$Preset

function Get-RegValue {
    param([string]$Path, [string]$Name)

    try {
        $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    }
    catch {
        return $null
    }
}

function New-Row {
    param([string]$Name, [string]$Current, [string]$Target, [string]$Status)

    return [pscustomobject]@{
        Parameter = $Name
        Current   = $Current
        Target    = $Target
        Status    = $Status
    }
}

$rows = New-Object System.Collections.Generic.List[object]

# --- GPU scheduling (HAGS) ---------------------------------------------------
$hags = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode'
if ($null -eq $hags) {
    $rows.Add((New-Row 'GPU scheduling' 'unset' 'on' 'n/a'))
}
elseif ([int]$hags -eq 2) {
    $rows.Add((New-Row 'GPU scheduling' 'on' 'on' 'ok'))
}
else {
    $rows.Add((New-Row 'GPU scheduling' 'off' 'on' 'change'))
}

# --- GameDVR ----------------------------------------------------------------
$dvr = Get-RegValue 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled'
if ($null -eq $dvr) {
    $rows.Add((New-Row 'GameDVR' 'unset' 'off' 'change'))
}
elseif ([int]$dvr -eq 0) {
    $rows.Add((New-Row 'GameDVR' 'off' 'off' 'ok'))
}
else {
    $rows.Add((New-Row 'GameDVR' 'on' 'off' 'change'))
}

# --- Game Mode --------------------------------------------------------------
$gameMode = Get-RegValue 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled'
if ($null -eq $gameMode) {
    $rows.Add((New-Row 'Game Mode' 'unset' 'on' 'change'))
}
elseif ([int]$gameMode -eq 1) {
    $rows.Add((New-Row 'Game Mode' 'on' 'on' 'ok'))
}
else {
    $rows.Add((New-Row 'Game Mode' 'off' 'on' 'change'))
}

# --- active power plan ------------------------------------------------------
# Read the GUID: scheme names are localised, GUIDs are not.
$knownPlans = @{
    '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' = 'High performance'
    'e9a42b02-d5df-448d-aa00-03f14749eb61' = 'Ultimate performance'
    '381b4222-f694-41f0-9685-ff5bb260df2e' = 'Balanced'
    'a1841308-3541-4fab-bc81-f71556f20b4a' = 'Power saver'
}
$powerPlan = 'unknown'
try {
    $scheme = (powercfg /getactivescheme) -join ' '
    $guidMatch = [regex]::Match(
        $scheme,
        '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    )
    if ($guidMatch.Success) {
        $guid = $guidMatch.Value.ToLowerInvariant()
        if ($knownPlans.ContainsKey($guid)) {
            $powerPlan = $knownPlans[$guid]
        }
        else {
            $nameMatch = [regex]::Match($scheme, '\(([^)]+)\)')
            if ($nameMatch.Success) {
                $powerPlan = "$($nameMatch.Groups[1].Value) (custom)"
            }
            else {
                $powerPlan = 'custom'
            }
        }
    }
}
catch {
    $powerPlan = 'unknown'
}
if ($powerPlan -match 'High performance|Ultimate') {
    $powerStatus = 'ok'
}
else {
    $powerStatus = 'change'
}
$rows.Add((New-Row 'Power plan' $powerPlan 'High performance' $powerStatus))

# --- game process -----------------------------------------------------------
$gameProcess = 'TslGame'
if ($data.process) {
    $gameProcess = [System.IO.Path]::GetFileNameWithoutExtension($data.process)
}
$running = Get-Process -Name $gameProcess -ErrorAction SilentlyContinue
if ($running) {
    $rows.Add((New-Row 'PUBG running' 'yes' 'yes' 'manual'))
}
else {
    $rows.Add((New-Row 'PUBG running' 'no' 'yes' 'manual'))
}

# --- preset-side values -----------------------------------------------------
$rows.Add((New-Row 'Priority preset' 'applied by booster' ([string]$settings.priority) 'manual'))
$pacing = 'off'
if ($settings.frame_pacing) { $pacing = 'on' }
$rows.Add((New-Row 'Frame pacing' 'applied by booster' $pacing 'manual'))
$rows.Add((New-Row 'Target refresh' 'match your monitor' ("$($settings.target_hz) Hz") 'manual'))

if ($Json) {
    # Lower-case keys keep this output identical in shape to boost.py --json.
    $jsonRows = @()
    foreach ($row in $rows) {
        $jsonRows += [pscustomobject]@{
            name    = $row.Parameter
            current = $row.Current
            target  = $row.Target
            status  = $row.Status
        }
    }
    $payload = [pscustomobject]@{
        preset   = $Preset
        platform = 'Windows'
        game     = $data.game
        rows     = $jsonRows
    }
    $payload | ConvertTo-Json -Depth 5
}
else {
    Write-Host ("preset: {0}   platform: Windows" -f $Preset)
    $rows | Format-Table -AutoSize | Out-String -Width 120
}

$drift = @($rows | Where-Object { $_.Status -eq 'change' })
if ($drift.Count -eq 0) {
    Write-Host 'no drift: system settings match this preset'
    exit 0
}

Write-Host ("{0} setting(s) differ from preset '{1}'" -f $drift.Count, $Preset)
exit 1
