# Silent Ryzen SDT profile applier: writes BOTH per-core CO and FMax from co_profile.txt via ZenStates-Core.dll
param([string]$Reason = 'Manual')
$ErrorActionPreference = 'Continue'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$CfgPath  = Join-Path $RepoRoot 'config.json'
$LogPath  = Join-Path $RepoRoot 'apply_log.txt'

function Write-ApplyLog($msg) {
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Reason, $msg
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
    try { $all = Get-Content $LogPath -ErrorAction SilentlyContinue; if ($all.Count -gt 50) { $all[-50..-1] | Set-Content $LogPath -Encoding UTF8 } } catch {}
}

$cfg = if (Test-Path $CfgPath) { Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
$dllPath = $null
foreach ($p in @($(if($cfg -and $cfg.smuDebugToolDir){Join-Path $cfg.smuDebugToolDir 'ZenStates-Core.dll'}), (Join-Path $RepoRoot 'lib\ZenStates-Core.dll'), (Join-Path $RepoRoot 'ZenStates-Core.dll'))) {
    if ($p -and (Test-Path $p)) { $dllPath = $p; break }
}
$profilePath = if ($cfg -and $cfg.profilePath) { $cfg.profilePath } elseif ($cfg -and $cfg.smuDebugToolDir) { Join-Path $cfg.smuDebugToolDir 'profiles\co_profile.txt' } else { Join-Path $RepoRoot 'backups\co_profile.txt' }

if (-not $dllPath) { Write-ApplyLog 'ERROR: ZenStates-Core.dll not found'; exit 1 }
if (-not (Test-Path $profilePath)) { Write-ApplyLog "ERROR: Profile not found at $profilePath"; exit 1 }

$coMap = @{}; $fmax = $null
foreach ($raw in (Get-Content $profilePath -ErrorAction SilentlyContinue)) {
    $line = $raw.Trim()
    if ($line -match '^\[(\d+),(-?\d+)\]$') { $coMap[[int]$Matches[1]] = [int]$Matches[2] }
    elseif ($line -match '^fmax=(\d+)$') { $fmax = [int]$Matches[1] }
}

try {
    $coreCount = [int](Get-CimInstance Win32_Processor | Select-Object -First 1).NumberOfCores
    $coresPerCcd = if ($coreCount -le 8) { $coreCount } elseif ($coreCount -eq 12) { 6 } else { 8 }
    Unblock-File $dllPath -ErrorAction SilentlyContinue
    Add-Type -Path $dllPath
    $cpu = New-Object ZenStates.Core.Cpu((New-Object ZenStates.Core.CoreOptions))
    try {
        $coOk = $true; $applied = @()
        for ($i = 0; $i -lt $coreCount; $i++) {
            $val = if ($coMap.ContainsKey($i)) { $coMap[$i] } else { 0 }
            $ccd = [int][math]::Floor($i / $coresPerCcd); $core = [int]($i % $coresPerCcd)
            if (-not [bool]$cpu.SetPsmMarginSingleCore([uint32]$core, [uint32]$ccd, [uint32]0, [int]$val)) { $coOk = $false }
            $applied += "${i}:${val}"
        }
        $fmaxOk = $null
        if ($null -ne $fmax -and $fmax -ge 2000 -and $fmax -le 7000) {
            $fmaxOk = [bool]$cpu.SetFMax([uint32]$fmax)
            Start-Sleep -Milliseconds 300
        }
        $rb = 0; try { $rb = [int]$cpu.GetFMax() } catch {}
        Write-ApplyLog ("Applied OK | CO({0})=[{1}] | TargetFMax={2} (SetOk={3}, ReadBack={4} MHz)" -f $coOk, ($applied -join ','), $fmax, $fmaxOk, $rb)
    } finally { $cpu.Dispose() }
} catch { Write-ApplyLog ("EXCEPTION: " + $_.Exception.Message); exit 1 }
