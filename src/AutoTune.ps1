# Ryzen Auto Tuner (Ryzen SDT / ZenStates-Core Standalone)
# Automated 2-phase background FMax + per-core Curve Optimizer tuner with WHEA circuit breaker.
param([switch]$RestoreOriginal)
$ErrorActionPreference = 'Continue'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host '[Error] Please right-click and "Run as Administrator"!' -ForegroundColor Red
    Read-Host 'Press Enter to exit'
    exit 1
}

$RepoRoot   = Split-Path -Parent $PSScriptRoot
$CfgPath    = Join-Path $RepoRoot 'config.json'
$ExPath     = Join-Path $RepoRoot 'config.example.json'
$LogsDir    = Join-Path $RepoRoot 'logs'
$BackupDir  = Join-Path $RepoRoot 'backups'
$SignalFile = Join-Path $RepoRoot 'start_signal.txt'
$StopFile   = Join-Path $RepoRoot 'stop_signal.txt'
$ReportFile = Join-Path $RepoRoot 'auto_tune_report.json'
$OrigBackup = Join-Path $BackupDir 'co_profile.original.txt'

New-Item -ItemType Directory -Path $LogsDir, $BackupDir -Force | Out-Null
Remove-Item $SignalFile, $StopFile -Force -ErrorAction SilentlyContinue

if (-not (Test-Path $CfgPath) -and (Test-Path $ExPath)) { Copy-Item $ExPath $CfgPath -Force }
$cfg = if (Test-Path $CfgPath) { Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } else {
    [PSCustomObject]@{
        smuDebugToolDir=''; profilePath=''; presentMonPath=''; gameProcess=''
        roundSeconds=45; settleSeconds=4; waitForStartSignal=$false
        fmaxCandidates=@(4850,4650,4450); enableCoDeepening=$true
        coStepOffsets=@(-2,-4); coMaxNegative=-26; coMaxNegativeForDeepCore=-26
    }
}

function Resolve-ZenStatesDll($c) {
    $cands = @()
    if ($c.smuDebugToolDir) { $cands += (Join-Path $c.smuDebugToolDir 'ZenStates-Core.dll') }
    $cands += @(
        (Join-Path $RepoRoot 'lib\ZenStates-Core.dll'),
        (Join-Path $RepoRoot 'ZenStates-Core.dll'),
        (Join-Path (Split-Path -Parent $RepoRoot) 'SMUDebugTool\ZenStates-Core.dll')
    )
    foreach ($p in $cands) {
        if ($p -and (Test-Path $p)) {
            $libDir = Join-Path $RepoRoot 'lib'
            New-Item -ItemType Directory -Path $libDir -Force | Out-Null
            $dst = Join-Path $libDir 'ZenStates-Core.dll'
            if ((Resolve-Path $p).Path -ne $dst) { Copy-Item $p $dst -Force }
            Unblock-File $dst -ErrorAction SilentlyContinue
            return $dst
        }
    }
    Write-Host "`n[ZenStates-Core.dll Not Found]" -ForegroundColor Yellow
    Write-Host "Download SMUDebugTool (includes ZenStates-Core.dll) and install PawnIO driver:" -ForegroundColor Cyan
    Write-Host "  - SMUDebugTool : https://github.com/irusanov/SMUDebugTool"
    Write-Host "  - PawnIO Driver: https://github.com/namazso/PawnIO"
    $dir = (Read-Host "`nEnter your SMUDebugTool folder path (e.g. C:\Tools\SMUDebugTool)").Trim('"').Trim()
    if ($dir -and (Test-Path (Join-Path $dir 'ZenStates-Core.dll'))) {
        $c.smuDebugToolDir = $dir
        if (-not $c.profilePath) { $c.profilePath = Join-Path $dir 'profiles\co_profile.txt' }
        $c | ConvertTo-Json -Depth 5 | Set-Content -Path $CfgPath -Encoding UTF8
        return (Resolve-ZenStatesDll $c)
    }
    return $null
}

$dllPath = Resolve-ZenStatesDll $cfg
if (-not $dllPath) { Write-Host '[Error] ZenStates-Core.dll is required.' -ForegroundColor Red; exit 1 }

$profilePath = if ($cfg.profilePath) { $cfg.profilePath } elseif ($cfg.smuDebugToolDir) { Join-Path $cfg.smuDebugToolDir 'profiles\co_profile.txt' } else { Join-Path $BackupDir 'co_profile.txt' }

if ($RestoreOriginal) {
    if (-not (Test-Path $OrigBackup)) { Write-Host "[Error] Backup not found: $OrigBackup" -ForegroundColor Red; exit 1 }
    Copy-Item $OrigBackup $profilePath -Force
    & (Join-Path $PSScriptRoot 'ApplyProfile.ps1') -Reason 'RestoreOriginal'
    Write-Host '[Done] Restored original CO & FMax parameters.' -ForegroundColor Green
    exit 0
}

$presentMon = $null
foreach ($pm in @($cfg.presentMonPath, 'C:\Program Files\NVIDIA Corporation\FrameViewSDK\bin\PresentMon_x64.exe', (Join-Path $RepoRoot 'lib\PresentMon.exe'))) {
    if ($pm -and (Test-Path $pm)) { $presentMon = $pm; break }
}
$hasNvidia = [bool](Get-Command nvidia-smi -ErrorAction SilentlyContinue)

# Close SMUDebugTool GUI to prevent mailbox contention
Get-Process -Name 'SMUDebugTool' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 500

$cpuWmi    = Get-CimInstance Win32_Processor | Select-Object -First 1
$cpuName   = $cpuWmi.Name.Trim()
$coreCount = [int]$cpuWmi.NumberOfCores
$coresPerCcd = if ($coreCount -le 8) { $coreCount } elseif ($coreCount -eq 12) { 6 } else { 8 }
$topo = for ($i = 0; $i -lt $coreCount; $i++) {
    [PSCustomObject]@{ Index=$i; Ccd=[int][math]::Floor($i / $coresPerCcd); Ccx=0; Core=[int]($i % $coresPerCcd) }
}

Add-Type -Path $dllPath
$cpu = New-Object ZenStates.Core.Cpu((New-Object ZenStates.Core.CoreOptions))

function Convert-RawMargin($raw) {
    if ($null -eq $raw) { return $null }
    $v = [uint32]$raw
    if ($v -ge 0x80000000) { return [int]([int64]$v - [int64]0x100000000) }
    if ($v -gt 0xFFFF) { $l = $v -band 0xFFFF; return $(if ($l -ge 0x8000) { [int]$l - 0x10000 } else { [int]$l }) }
    return [int]$v
}

function Apply-CpuTuning([int]$fmax, [int[]]$coList) {
    $okF = $false
    if ($fmax -ge 2000 -and $fmax -le 7000) { try { $okF = [bool]$cpu.SetFMax([uint32]$fmax) } catch {} }
    $okC = $true
    for ($i = 0; $i -lt $topo.Count -and $i -lt $coList.Count; $i++) {
        $t = $topo[$i]
        try { if (-not [bool]$cpu.SetPsmMarginSingleCore([uint32]$t.Core, [uint32]$t.Ccd, [uint32]$t.Ccx, [int]$coList[$i])) { $okC = $false } } catch { $okC = $false }
    }
    Start-Sleep -Milliseconds 350
    $rb = 0; try { $rb = [int]$cpu.GetFMax() } catch {}
    return [PSCustomObject]@{ OkFmax=$okF; OkCO=$okC; ReadBackFmax=$rb }
}

function Save-Profile($path, [int]$fmax, [int[]]$coList) {
    $d = Split-Path -Parent $path
    if ($d) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    $lines = for ($i = 0; $i -lt $coList.Count; $i++) { "[$i,$($coList[$i])]" }
    if ($fmax -gt 0) { $lines += "fmax=$fmax" }
    ($lines -join "`r`n") + "`r`n" | Set-Content -Path $path -Encoding Ascii -NoNewline
}

$origFmax = 5000
try { $rf = $cpu.GetFMax(); if ($rf -gt 1000 -and $rf -lt 8000) { $origFmax = [int]$rf } } catch {}
$origCO = @()
foreach ($t in $topo) {
    $val = 0
    try {
        $cm = Convert-RawMargin ($cpu.GetPsmMarginSingleCore([uint32]$t.Core, [uint32]$t.Ccd, [uint32]$t.Ccx))
        if ($null -ne $cm -and $cm -ge -60 -and $cm -le 30) { $val = [int]$cm }
    } catch {}
    $origCO += $val
}
if (-not (Test-Path $OrigBackup)) { Save-Profile $OrigBackup $origFmax $origCO }

$gameProc = if ($cfg.gameProcess) { $cfg.gameProcess.Trim() } else { '' }
if (-not $gameProc) {
    $inp = Read-Host 'Target game exe for optional PresentMon FPS capture (e.g. bfv.exe), or Enter to skip'
    if ($inp) { $gameProc = $inp.Trim() }
}
$roundSec  = if ($cfg.roundSeconds -ge 15) { [int]$cfg.roundSeconds } else { 45 }
$settleSec = if ($cfg.settleSeconds -ge 2) { [int]$cfg.settleSeconds } else { 4 }
$fmaxList  = @($cfg.fmaxCandidates | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 2500 -and $_ -lt $origFmax })

Write-Host "`n============================================================" -ForegroundColor Cyan
Write-Host "  Ryzen Auto Tuner (SMUDebugTool / ZenStates-Core)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ("  CPU            : {0} ({1} cores) | SMU: {2}" -f $cpuName, $coreCount, $cpu.Status)
Write-Host ("  Baseline       : FMax={0} MHz | CO=[{1}]" -f $origFmax, ($origCO -join ', '))
Write-Host ("  Phase 1 FMax   : [{0}]" -f ($fmaxList -join ', '))
Write-Host ("  Phase 2 CO     : Enabled={0} | Offsets=[{1}] | Cap={2}" -f $cfg.enableCoDeepening, ($cfg.coStepOffsets -join ', '), $cfg.coMaxNegative)
Write-Host ("  Backup Saved   : {0}" -f $OrigBackup)
Write-Host "  [Notice] WHEA hardware error triggers immediate abort & rollback." -ForegroundColor Yellow

if ($cfg.waitForStartSignal) {
    Write-Host "`nWaiting for start signal: $SignalFile ..." -ForegroundColor Green
    while (-not (Test-Path $SignalFile)) {
        if (Test-Path $StopFile) { Remove-Item $StopFile -Force -ErrorAction SilentlyContinue; $cpu.Dispose(); exit 0 }
        Start-Sleep -Milliseconds 700
    }
    Remove-Item $SignalFile -Force -ErrorAction SilentlyContinue
} else {
    Read-Host "`nEnter your game/workload, then press Enter to start background auto-tuning"
}
Start-Sleep -Seconds 3

function Sample-Once {
    $cpuTemp = 0.0
    try { $t = $cpu.GetCpuTemperature(); if ($null -ne $t -and [double]$t -gt 10 -and [double]$t -lt 125) { $cpuTemp = [math]::Round([double]$t, 1) } } catch {}
    if ($cpuTemp -le 0) {
        try { $tz = Get-CimInstance -Namespace root/cimv2 -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction SilentlyContinue | Select-Object -First 1; if ($tz) { $cpuTemp = [math]::Round($tz.Temperature - 273.15, 1) } } catch {}
    }
    $clks = @()
    for ($c = 0; $c -lt $coreCount; $c++) { try { $m = [double]$cpu.GetCoreClockMhz($c, 100.0); if ($m -gt 400 -and $m -lt 7500) { $clks += $m } } catch {} }
    $vdd = 0.0
    try { $cpu.RefreshPowerTable() | Out-Null; if ($cpu.powerTable -and $cpu.powerTable.VDDCR_VDD_VOLTAGE -gt 0.2) { $vdd = [math]::Round([double]$cpu.powerTable.VDDCR_VDD_VOLTAGE, 3) } } catch {}
    $gT=0;$gU=0;$gP=0;$gC=0
    if ($hasNvidia) {
        try {
            $nv = (& nvidia-smi --query-gpu=temperature.gpu,utilization.gpu,power.draw,clocks.gr --format=csv,noheader,nounits 2>$null)
            if ($nv) { $p = $nv.Trim() -split ',\s*'; if ($p.Length -ge 4) { $gT=[double]$p[0]; $gU=[double]$p[1]; $gP=[double]$p[2]; $gC=[double]$p[3] } }
        } catch {}
    }
    return [PSCustomObject]@{
        Timestamp=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); CpuTempC=$cpuTemp
        CpuAvgMHz=$(if($clks.Count -gt 0){[math]::Round(($clks|Measure-Object -Average).Average,0)}else{0})
        CpuPeakMHz=$(if($clks.Count -gt 0){[math]::Round(($clks|Measure-Object -Maximum).Maximum,0)}else{0})
        CpuVoltV=$vdd; GpuTempC=$gT; GpuUtilPct=$gU; GpuPowerW=$gP; GpuClockMHz=$gC
    }
}

function Parse-PresentMon($csvPath) {
    $empty = [PSCustomObject]@{ Samples=0; AvgFps=0; Low1Fps=0; Stutters=0 }
    if (-not (Test-Path $csvPath) -or (Get-Item $csvPath).Length -lt 100) { return $empty }
    $lines = Get-Content $csvPath -ErrorAction SilentlyContinue
    if ($lines.Count -lt 15) { return $empty }
    $hdr = $lines[0] -split ','
    $fi = [Array]::IndexOf($hdr, 'FrameTime'); if ($fi -lt 0) { $fi = [Array]::IndexOf($hdr, 'MsBetweenPresents') }
    if ($fi -lt 0) { return $empty }
    $fts = New-Object System.Collections.Generic.List[double]
    for ($i=1; $i -lt $lines.Count; $i++) {
        $cols = $lines[$i] -split ','
        $v = 0.0
        if ($cols.Length -gt $fi -and [double]::TryParse($cols[$fi], [ref]$v) -and $v -ge 0.5 -and $v -le 500.0) { $fts.Add($v) }
    }
    if ($fts.Count -lt 30) { return $empty }
    $sum = 0.0; foreach ($x in $fts) { $sum += $x }
    $avgFt = $sum / $fts.Count
    $arr = $fts.ToArray(); [Array]::Sort($arr)
    $p99 = $arr[[int][math]::Floor(($arr.Length - 1) * 0.99)]
    $stut = 0; $th = [math]::Max(25.0, $avgFt * 2.0)
    foreach ($x in $arr) { if ($x -gt $th) { $stut++ } }
    return [PSCustomObject]@{ Samples=$fts.Count; AvgFps=[math]::Round(1000.0/$avgFt,1); Low1Fps=[math]::Round(1000.0/$p99,1); Stutters=$stut }
}

$script:Aborted = $false

function Run-Round($id, $label, [int]$fmax, [int[]]$coList) {
    if (Test-Path $StopFile) { $script:Aborted = $true; return $null }
    Write-Host "`n>>> [$id] $label | FMax=$fmax MHz | CO=[$($coList -join ',')]" -ForegroundColor Cyan
    $ap = Apply-CpuTuning $fmax $coList
    Write-Host "    ReadBack FMax=$($ap.ReadBackFmax) MHz | Settling ${settleSec}s..." -ForegroundColor DarkCyan
    Start-Sleep -Seconds $settleSec

    $fpsCsv = Join-Path $LogsDir "${id}_fps.csv"
    $sysCsv = Join-Path $LogsDir "${id}_sys.csv"
    $t0 = Get-Date
    $pmProc = $null
    if ($presentMon -and $gameProc) {
        $tp = Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($gameProc)) -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($tp) {
            $pmArgs = @('--process_id',"$($tp.Id)",'--output_file',$fpsCsv,'--timed',"$roundSec",'--terminate_after_timed','--stop_existing_session','--session_name','RyzenAutoTuner','--no_track_input','--no_console_stats')
            $pmProc = Start-Process -FilePath $presentMon -ArgumentList $pmArgs -NoNewWindow -PassThru -ErrorAction SilentlyContinue
        }
    }

    $rows = @(); $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $roundSec) {
        if (Test-Path $StopFile) { $script:Aborted = $true; if ($pmProc -and -not $pmProc.HasExited) { $pmProc | Stop-Process -Force -ErrorAction SilentlyContinue }; return $null }
        $r = Sample-Once; $rows += $r
        $rem = [math]::Max(0, [math]::Round($roundSec - $sw.Elapsed.TotalSeconds))
        Write-Host -NoNewline ("`r    {0,2}s left | CPU {1}C {2}MHz {3}V | GPU {4}% {5}C {6}W   " -f $rem, $r.CpuTempC, $r.CpuAvgMHz, $r.CpuVoltV, $r.GpuUtilPct, $r.GpuTempC, $r.GpuPowerW)
        Start-Sleep -Milliseconds 850
    }
    Write-Host ''
    if ($pmProc -and -not $pmProc.HasExited) { $pmProc.WaitForExit(8000) | Out-Null }
    $rows | Export-Csv -Path $sysCsv -NoTypeInformation -Encoding UTF8

    $whea = @(Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; StartTime=$t0.AddSeconds(-4)} -ErrorAction SilentlyContinue).Count
    $fps = Parse-PresentMon $fpsCsv
    $vT = @($rows.CpuTempC | Where-Object { $_ -gt 0 }); $vC = @($rows.CpuAvgMHz | Where-Object { $_ -gt 0 })
    $vP = @($rows.CpuPeakMHz | Where-Object { $_ -gt 0 }); $vV = @($rows.CpuVoltV | Where-Object { $_ -gt 0 })
    $vGU = @($rows.GpuUtilPct | Where-Object { $_ -gt 0 }); $vGT = @($rows.GpuTempC | Where-Object { $_ -gt 0 }); $vGP = @($rows.GpuPowerW | Where-Object { $_ -gt 0 })

    $res = [PSCustomObject]@{
        id=$id; label=$label; fmax_target=$fmax; fmax_actual=$ap.ReadBackFmax; co=$coList; whea_errors=$whea
        fps_samples=$fps.Samples; avg_fps=$fps.AvgFps; low1_fps=$fps.Low1Fps; stutters=$fps.Stutters
        cpu_temp_avg=$(if($vT.Count){[math]::Round(($vT|Measure-Object -Average).Average,1)}else{0})
        cpu_temp_max=$(if($vT.Count){[math]::Round(($vT|Measure-Object -Maximum).Maximum,1)}else{0})
        cpu_clk_avg=$(if($vC.Count){[math]::Round(($vC|Measure-Object -Average).Average,0)}else{0})
        cpu_clk_max=$(if($vP.Count){[math]::Round(($vP|Measure-Object -Maximum).Maximum,0)}else{0})
        cpu_volt_avg=$(if($vV.Count){[math]::Round(($vV|Measure-Object -Average).Average,3)}else{0})
        gpu_util_avg=$(if($vGU.Count){[math]::Round(($vGU|Measure-Object -Average).Average,1)}else{0})
        gpu_temp_avg=$(if($vGT.Count){[math]::Round(($vGT|Measure-Object -Average).Average,1)}else{0})
        gpu_pwr_avg=$(if($vGP.Count){[math]::Round(($vGP|Measure-Object -Average).Average,1)}else{0})
    }
    Write-Host ("    [Done] CPU={0}C {1}MHz {2}V | FPS={3}(1%Low={4}) | WHEA={5}" -f $res.cpu_temp_avg, $res.cpu_clk_avg, $res.cpu_volt_avg, $res.avg_fps, $res.low1_fps, $res.whea_errors) -ForegroundColor Green
    return $res
}

function Score-Round($r, $base) {
    if ($r.whea_errors -gt 0) { return -9999.0 }
    $s = 0.0
    if ($base.avg_fps -gt 10 -and $r.avg_fps -gt 10) {
        $s += ((($r.avg_fps - $base.avg_fps) / $base.avg_fps) * 150.0)
        if ($base.low1_fps -gt 5) { $s += ((($r.low1_fps - $base.low1_fps) / $base.low1_fps) * 200.0) }
    } else {
        if ($base.cpu_clk_avg -gt 1000 -and $r.cpu_clk_avg -gt 1000) { $s += (($r.cpu_clk_avg - $base.cpu_clk_avg) / 50.0) }
        if ($base.gpu_util_avg -gt 5 -and $r.gpu_util_avg -gt 5) { $s += (($r.gpu_util_avg - $base.gpu_util_avg) * 0.25) }
    }
    if ($base.cpu_temp_avg -gt 20 -and $r.cpu_temp_avg -gt 20) { $s += (($base.cpu_temp_avg - $r.cpu_temp_avg) * 1.5) }
    return [math]::Round($s - ($r.stutters * 0.4), 2)
}

$results = @()
try {
    $rBase = Run-Round 'r01_baseline' "Baseline (FMax $origFmax)" $origFmax $origCO
    if ($script:Aborted -or -not $rBase) { throw 'ABORTED' }
    $results += $rBase

    $idx = 2; $bestF = $rBase; $bestFS = Score-Round $rBase $rBase
    foreach ($fm in $fmaxList) {
        $r = Run-Round ('r{0:D2}_fmax_{1}' -f $idx, $fm) "Phase1: FMax $fm" $fm $origCO
        if ($script:Aborted -or -not $r) { throw 'ABORTED' }
        $results += $r
        $sc = Score-Round $r $rBase
        if ($r.whea_errors -eq 0 -and $sc -gt $bestFS) { $bestFS = $sc; $bestF = $r }
        $idx++
    }
    $winFmax = $bestF.fmax_target

    if ($cfg.enableCoDeepening -and $cfg.coStepOffsets.Count -gt 0) {
        foreach ($d in $cfg.coStepOffsets) {
            $candCO = for ($c = 0; $c -lt $origCO.Count; $c++) {
                $cap = if ($origCO[$c] -le -22) { [int]$cfg.coMaxNegativeForDeepCore } else { [int]$cfg.coMaxNegative }
                [math]::Max($cap, $origCO[$c] + [int]$d)
            }
            $r = Run-Round ('r{0:D2}_co_{1}' -f $idx, [math]::Abs([int]$d)) "Phase2: FMax $winFmax + CO($d)" $winFmax $candCO
            if ($script:Aborted -or -not $r) { throw 'ABORTED' }
            $results += $r
            if ($r.whea_errors -gt 0) { Write-Host '[Circuit Breaker] WHEA detected! Stopping CO deepening.' -ForegroundColor Red; break }
            $idx++
        }
    }

    $winner = $rBase; $bestScore = -99999.0
    foreach ($cand in $results) {
        $sc = Score-Round $cand $rBase
        $cand | Add-Member -NotePropertyName 'score' -NotePropertyValue $sc -Force
        if ($cand.whea_errors -eq 0 -and $sc -gt $bestScore) { $bestScore = $sc; $winner = $cand }
    }

    $finalAp = Apply-CpuTuning $winner.fmax_target $winner.co
    Save-Profile $profilePath $winner.fmax_target $winner.co

    $report = [PSCustomObject]@{
        completed_at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); cpu_name=$cpuName; core_count=$coreCount
        original=[PSCustomObject]@{ fmax=$origFmax; co=$origCO }; winner=$winner
        final_apply_fmax=$finalAp.ReadBackFmax; profile_saved_to=$profilePath; rounds=$results
    }
    $report | ConvertTo-Json -Depth 6 | Set-Content -Path $ReportFile -Encoding UTF8

    Write-Host "`n==================== SUMMARY ====================" -ForegroundColor Green
    Write-Host ("Original : FMax={0} MHz | CO=[{1}]" -f $origFmax, ($origCO -join ', '))
    Write-Host ("Winner   : FMax={0} MHz (Actual={1}) | CO=[{2}]" -f $winner.fmax_target, $winner.fmax_actual, ($winner.co -join ', '))
    $results | Select-Object id, fmax_actual, cpu_temp_avg, cpu_clk_avg, cpu_volt_avg, avg_fps, low1_fps, whea_errors, score | Format-Table -AutoSize
    [console]::Beep(880,180); Start-Sleep -Milliseconds 100; [console]::Beep(1046,180); Start-Sleep -Milliseconds 100; [console]::Beep(1318,250)
} catch {
    if ($_.Exception.Message -eq 'ABORTED') {
        Write-Host "`n[Aborted] Restoring baseline parameters..." -ForegroundColor Yellow
        Apply-CpuTuning $origFmax $origCO | Out-Null
        Remove-Item $StopFile -Force -ErrorAction SilentlyContinue
    } else { Write-Host "[Error] $($_.Exception.Message)" -ForegroundColor Red }
} finally { try { $cpu.Dispose() } catch {} }
