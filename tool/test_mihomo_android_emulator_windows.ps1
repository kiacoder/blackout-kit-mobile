# Disposable emulator only. The upstream fixture never connects to external hosts.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][ValidatePattern('^emulator-[0-9]+$')][string]$Serial,
      [switch]$DisposableEmulator, [switch]$DirectTun, [switch]$Hold, [switch]$AlreadyInstalled, [switch]$Handover,
      [string]$ApkDirectory, [switch]$NonStreamingInstall, [switch]$Performance, [switch]$Pipelined, [switch]$LongRun, [string]$MetricsOutput,
      [ValidatePattern('^[0-9a-fA-F]{64}$')][string]$EngineApkSha256,
      [ValidateRange(60,240)][int]$InstallTimeoutSeconds = 120)
$ErrorActionPreference = 'Stop'
if ($Handover -and (!$DirectTun -or $Hold)) { throw 'Handover requires direct mode without Hold' }
if ($Hold -and !$DirectTun) { throw 'Hold fixture requires direct TUN' }
if (!$DisposableEmulator) { throw 'Explicit disposable emulator confirmation required' }
if ($AlreadyInstalled -and $ApkDirectory) { throw 'Choose installed packages or an explicit APK directory, not both' }
if ($AlreadyInstalled -and ($NonStreamingInstall -or $PSBoundParameters.ContainsKey('InstallTimeoutSeconds'))) {
    throw 'Install options require APK installation'
}
if ($DirectTun -and !$AlreadyInstalled -and !$ApkDirectory) { throw 'Direct mode requires an explicit APK directory or verified installed packages' }
if ($Performance -and (!$DirectTun -or $Hold -or $Handover -or !$MetricsOutput -or !$EngineApkSha256)) {
    throw 'Performance requires normal direct mode, a new metrics path and the expected engine APK hash'
}
if (($Pipelined -or $LongRun) -and !$Performance) { throw 'Extended workload requires Performance' }
if ($Pipelined -and $LongRun) { throw 'Choose one workload' }
if (!$Performance -and ($MetricsOutput -or $EngineApkSha256)) { throw 'Metrics options require Performance' }
if ($Performance -and (Test-Path -LiteralPath $MetricsOutput)) { throw 'Metrics output already exists' }
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'mihomo_probe_result.ps1')
$sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
$adb = Join-Path $sdk 'platform-tools\adb.exe'
if ((& $adb -s $Serial shell getprop ro.kernel.qemu).Trim() -ne '1' -or
    (& $adb -s $Serial shell getprop ro.product.cpu.abi).Trim() -ne 'x86_64') {
    throw 'Expected disposable x86-64 emulator'
}
$engine = 'com.blackoutkit.vpn.mihomotest'
$probe = 'com.blackoutkit.vpn.openvpntest'
$name = "blackout-mihomo-lab-$PID"
$job = $null
$started = $false
$restoreWifi = $false
$consentAttempted = $false
$pendingMetrics = $null
try {
    if (!$AlreadyInstalled) {
        $files = if ($ApkDirectory) {
            $directory = (Resolve-Path -LiteralPath $ApkDirectory).Path
            @('engine.apk','engine-test.apk','probe.apk','probe-test.apk') |
                ForEach-Object { Join-Path $directory $_ }
        } else {
            @('.cache/openvpn3-emulator-apks/blackout-openvpn-emulator.apk',
              '.cache/openvpn3-emulator-apks/blackout-openvpn-emulator-instrumentation.apk',
              '.cache/mihomo-emulator-apks/mihomo-emulator.apk',
              '.cache/mihomo-emulator-apks/mihomo-emulator-instrumentation.apk') |
                ForEach-Object { Join-Path $root $_ }
        }
        foreach ($file in $files) {
            if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing APK: $file" }
        }
        foreach ($file in $files) {
            $installJob = Start-Job -ScriptBlock { param($exe,$serial,$apk,$nonStreaming)
                # ADB reports transfer progress on stderr even on success.
                # Preserve both streams as text, but require exit code and
                # the exact Success marker before accepting installation.
                $ErrorActionPreference = 'Continue'
                $installArgs = @('-s', $serial, 'install')
                if ($nonStreaming) { $installArgs += '--no-streaming' }
                $installArgs += @('-r', $apk)
                & $exe @installArgs 2>&1 | ForEach-Object { $_.ToString() }
                if ($LASTEXITCODE -ne 0) { throw 'APK installation transport failed' }
            } -ArgumentList $adb,$Serial,$file,([bool]$NonStreamingInstall)
            try {
                if (!(Wait-Job $installJob -Timeout $InstallTimeoutSeconds)) {
                    throw "APK installation deadline exceeded: $([IO.Path]::GetFileName($file)) ($InstallTimeoutSeconds seconds)"
                }
                $result = @(Receive-Job $installJob)
                $result
                if ($installJob.State -ne 'Completed') { throw 'APK installation job failed' }
                Assert-MihomoInstallResult $result
            } finally {
                Stop-Job $installJob -ErrorAction SilentlyContinue
                Remove-Job $installJob -Force
            }
        }
    }
    # Even a failed command might have applied the setting; reset after
    # every attempted consent change, but never before this stage is reached.
    $consentAttempted = $true
    & $adb -s $Serial shell cmd appops set $engine ACTIVATE_VPN allow
    if ($LASTEXITCODE -ne 0) { throw 'Consent setup failed' }
    & docker run --rm -d --name $name --cap-drop ALL --security-opt no-new-privileges --sysctl net.ipv4.ip_forward=0 --sysctl net.ipv6.conf.all.forwarding=0 -p 127.0.0.1:11940:11940/tcp -p 127.0.0.1:11940:11940/udp -v "${root}:/repo:ro" blackout-openvpn-server-lab:review python3 /repo/tool/mihomo_android_socks_fixture.py | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Fixture failed to start' }
    $started = $true
    $fixtureReady = $false
    for ($i=0; $i -lt 40; $i++) {
        $startup = & docker logs $name
        if ($startup -contains 'MIHOMO_FIXTURE_READY') { $fixtureReady = $true; break }
        if ($LASTEXITCODE -ne 0) { throw 'Fixture exited before readiness' }
        Start-Sleep -Milliseconds 250
    }
    if (!$fixtureReady) { throw 'Fixture readiness not confirmed' }
    & $adb -s $Serial shell run-as $engine rm -f files/mihomo-fixture-ready files/mihomo-fixture-stop files/mihomo-fixture-held files/mihomo-fixture-change files/mihomo-fixture-armed files/mihomo-fixture-recovered
    if ($LASTEXITCODE -ne 0) { throw 'Could not reset fixture markers' }
    $probeRunner = "$probe.test/com.blackoutkit.vpn.OpenVpnCandidateAcceptance"
    function Assert-Sentinel([string]$mode) {
        Invoke-BoundedProbe $mode 65 'MIHOMO_SENTINEL_PASS'
    }
    # Retain only numeric exit reason metadata for this exact private probe
    # package; do not dump unrelated logcat entries or raw exit descriptions.
    function Write-ProbeExitEvidence {
        try {
            $lines = & $adb -s $Serial shell dumpsys activity exit-info $probe 2>$null
            if ($LASTEXITCODE -ne 0) { Write-Output 'MIHOMO_PROBE_EXIT_INFO_UNAVAILABLE'; return }
            $count = 0
            foreach ($line in $lines) {
                if ($line -match '\breason=(\d+)\s*\(([A-Z_ -]{1,48})\)') {
                    Write-Output "MIHOMO_PROBE_EXIT_HISTORY reason=$($Matches[1]) label=$($Matches[2])"
                    $count++
                    if ($count -ge 3) { break }
                }
            }
            if ($count -eq 0) { Write-Output 'MIHOMO_PROBE_EXIT_INFO_UNAVAILABLE' }
        } catch { Write-Output 'MIHOMO_PROBE_EXIT_INFO_UNAVAILABLE' }
    }
    function Invoke-BoundedProbe([string]$mode, [int]$timeoutSeconds, [string]$passMarker) {
        $probeJob = Start-Job -ScriptBlock { param($exe,$serial,$runner,$mode)
            & $exe -s $serial shell am instrument -w -r -e mode $mode $runner
            if ($LASTEXITCODE -ne 0) { throw 'ADB instrumentation transport failed' }
        } -ArgumentList $adb,$Serial,$probeRunner,$mode
        $output = @()
        $phase = 'deadline'
        try {
            if (!(Wait-Job $probeJob -Timeout $timeoutSeconds)) {
                throw 'Independent probe deadline exceeded'
            }
            $phase = 'transport'
            $output = @(Receive-Job $probeJob)
            if ($probeJob.State -ne 'Completed') { throw 'Independent probe job failed' }
            $phase = 'result'
            Assert-MihomoProbeResult $output $passMarker
            $output
        } catch {
            # Output written inside a function captured by the caller is lost
            # when it throws. Put sanitized evidence in the terminating error.
            $summary = Get-MihomoProbeFailureSummary $output
            $exitEvidence = @(Write-ProbeExitEvidence) -join '; '
            throw "Independent probe failed mode=$mode phase=$phase $summary; $exitEvidence"
        } finally {
            Stop-Job $probeJob -ErrorAction SilentlyContinue
            Remove-Job $probeJob -Force
        }
    }
    function Invoke-PerformanceProbe([ValidateSet('direct','tunnel')][string]$mode) {
        $prefix = if ($LongRun) { 'mihomo-long' } elseif ($Pipelined) { 'mihomo-pipe' } else { 'mihomo-perf' }
        $pass = if ($LongRun) { 'MIHOMO_LONG_PASS' } elseif ($Pipelined) { 'MIHOMO_PIPE_PASS' } else { 'MIHOMO_PERF_PASS' }
        $deadline = if ($LongRun) { 170 } else { 65 }
        $output = @(Invoke-BoundedProbe "$prefix-$mode" $deadline $pass)
        $output
        Assert-MihomoPerformanceSamples $output $mode -Pipelined:$Pipelined -LongRun:$LongRun
    }
    if ($Performance) { Invoke-PerformanceProbe 'direct' }
    if ($Hold) { Assert-Sentinel 'mihomo-sentinel-open' }
    $runner = "$engine.test/com.blackoutkit.vpn.MihomoEmulatorAcceptance"
    $serviceMode = if ($Hold) { 'hold' } elseif ($Handover) { 'handover' } elseif ($Performance) { 'performance' } else { 'normal' }
    $job = Start-Job -ScriptBlock { param($exe,$serial,$runner,$mode)
        & $exe -s $serial shell am instrument -w -r -e mode $mode $runner
        if ($LASTEXITCODE -ne 0) { throw 'Service instrumentation transport failed' }
    } -ArgumentList $adb,$Serial,$runner,$serviceMode
    $ready = $false
    for ($i=0; $i -lt 120; $i++) {
        if ($job.State -ne 'Running' -and $job.State -ne 'NotStarted') { break }
        $status = & $adb -s $Serial shell "run-as $engine sh -c 'test -f files/mihomo-fixture-ready && echo READY'"
        if ($status -contains 'READY') { $ready = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (!$ready) { Receive-Job $job; & docker logs $name; throw 'Engine readiness failed' }
    $mode = if ($DirectTun) { 'mihomo-direct-probe' } else { 'mihomo-probe' }
    try {
        Invoke-BoundedProbe $mode 65 'MIHOMO_ANDROID_PROBE_PASS'
    } catch {
        & docker logs $name
        throw
    }
    if ($Performance) {
        $activeReport = $null
        if ($LongRun) {
            # Collect candidate windows concurrently, then validate actual
            # overlap against device BOOTTIME payload intervals offline.
            $sampleJob = Start-Job -ScriptBlock { param($script,$exe,$serial,$package,$hash)
                & python $script --adb $exe --serial $serial --package $package --disposable-emulator --uid-processes --expected-apk-sha256 $hash --scenario connected --samples 12 --interval 0 --cpu-method top-window --capture-cpu-window --active-cpu-only
                if ($LASTEXITCODE -ne 0) { throw 'Concurrent metrics collection failed' }
            } -ArgumentList (Join-Path $root 'tool\device_metrics.py'),$adb,$Serial,$engine,$EngineApkSha256
            try {
                Invoke-PerformanceProbe 'tunnel'
                if (!(Wait-Job $sampleJob -Timeout 90)) { throw 'Concurrent metrics deadline exceeded' }
                $active = @(Receive-Job $sampleJob)
                if ($sampleJob.State -ne 'Completed') { throw 'Concurrent metrics job failed' }
                $activeReport = ($active -join "`n") | ConvertFrom-Json
            } finally {
                Stop-Job $sampleJob -ErrorAction SilentlyContinue
                Remove-Job $sampleJob -Force
            }
        } else {
            Invoke-PerformanceProbe 'tunnel'
        }
        # Sample the established but otherwise idle connection after the workload.
        $metrics = & python (Join-Path $root 'tool\device_metrics.py') --adb $adb --serial $Serial --package $engine --disposable-emulator --uid-processes --expected-apk-sha256 $EngineApkSha256 --scenario connected --samples 3 --interval 5 --cpu-method top-window
        if ($LASTEXITCODE -ne 0) { throw 'UID metrics collection failed' }
        $report = ($metrics -join "`n") | ConvertFrom-Json
        if (@($report.samples | Where-Object { $_.inventory_stable -and $_.process_count -ge 2 -and $null -ne $_.pss_kib }).Count -ne 3) {
            throw 'Full connected PSS inventory was not established'
        }
        if ($LongRun) {
            $report | Add-Member -NotePropertyName active_candidates -NotePropertyValue $activeReport
            $pendingMetrics = @($report | ConvertTo-Json -Depth 10)
        } else {
            $pendingMetrics = @($metrics)
        }
    }
    if ($Handover) {
        $wifi = (& $adb -s $Serial shell cmd wifi status) -join "`n"
        if ($wifi -notmatch 'Wifi is enabled' -or $wifi -notmatch 'AndroidWifi') {
            throw 'Synthetic AndroidWifi baseline unavailable'
        }
        Start-Sleep -Seconds 6
        & $adb -s $Serial shell run-as $engine touch files/mihomo-fixture-change
        if ($LASTEXITCODE -ne 0) { throw 'Could not arm handover test' }
        $armed = $false
        for ($i=0; $i -lt 20; $i++) {
            $status = & $adb -s $Serial shell "run-as $engine sh -c 'test -f files/mihomo-fixture-armed && echo ARMED'"
            if ($status -contains 'ARMED') { $armed = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (!$armed) { throw 'Handover test did not arm' }
        $restoreWifi = $true
        & $adb -s $Serial shell svc wifi disable
        if ($LASTEXITCODE -ne 0) { throw 'Synthetic Wi-Fi loss failed' }
        Start-Sleep -Seconds 8
        $wifi = (& $adb -s $Serial shell cmd wifi status) -join "`n"
        if ($wifi -notmatch 'Wifi is disabled') { throw 'Wi-Fi loss not established' }
        & $adb -s $Serial shell svc wifi enable
        if ($LASTEXITCODE -ne 0) { throw 'Synthetic Wi-Fi restoration failed' }
        $recovered = $false
        for ($i=0; $i -lt 90; $i++) {
            if ($job.State -ne 'Running' -and $job.State -ne 'NotStarted') { break }
            $status = & $adb -s $Serial shell "run-as $engine sh -c 'test -f files/mihomo-fixture-recovered && echo RECOVERED'"
            if ($status -contains 'RECOVERED') { $recovered = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (!$recovered) { Receive-Job $job; throw 'Handover recovery unverified' }
        Invoke-BoundedProbe 'mihomo-direct-probe' 65 'MIHOMO_ANDROID_PROBE_PASS'
        Write-Output 'MIHOMO_RETAINED_HANDOVER_PASS'
    }
    if ($Hold) {
        Assert-Sentinel 'mihomo-sentinel-blocked'
        $child = (& $adb -s $Serial shell run-as $engine pidof libmihomo.so).Trim()
        if ($child -notmatch '^[0-9]+$') { throw 'Expected one direct native fixture child' }
        $exe = (& $adb -s $Serial shell run-as $engine readlink "/proc/$child/exe").Trim()
        if ($exe -notmatch '/com\.blackoutkit\.vpn\.mihomotest-[^/]+/lib/x86_64/libmihomo\.so$') {
            throw 'Native child identity not established'
        }
        & $adb -s $Serial shell run-as $engine kill -9 $child
        if ($LASTEXITCODE -ne 0) { throw 'Fixture child failure injection failed' }
        $held = $false
        for ($i=0; $i -lt 30; $i++) {
            $status = & $adb -s $Serial shell "run-as $engine sh -c 'test -f files/mihomo-fixture-held && echo HELD'"
            if ($status -contains 'HELD') { $held = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (!$held) { throw 'VPN did not retain interface after native exit' }
        Assert-Sentinel 'mihomo-sentinel-blocked'
    }
    & $adb -s $Serial shell run-as $engine touch files/mihomo-fixture-stop
    if ($LASTEXITCODE -ne 0) { throw 'Stop request failed' }
    if (!(Wait-Job $job -Timeout 25)) { throw 'Service cleanup deadline exceeded' }
    $result = @(Receive-Job $job)
    $result
    if ($job.State -ne 'Completed') { throw 'Service instrumentation failed' }
    Assert-MihomoProbeResult $result 'MIHOMO_ANDROID_SERVICE_PASS'
    if ($Hold) { Assert-Sentinel 'mihomo-sentinel-open' }
    $logs = & docker logs $name
    if ($LASTEXITCODE -ne 0) { throw 'Upstream fixture evidence unavailable' }
    $logs
    $markers = @('TCP_FIXTURE_PASS','UDP_FIXTURE_PASS','DNS_FIXTURE_PASS','AAAA_FIXTURE_PASS')
    if ($DirectTun) { $markers += @('TCP6_FIXTURE_PASS','UDP6_FIXTURE_PASS','DNS6_FIXTURE_PASS','AAAA6_FIXTURE_PASS') }
    $minimum = if ($DirectTun -and $Handover) { 4 } elseif ($DirectTun) { 2 } else { 1 }
    foreach ($marker in $markers) {
        if (@($logs | Where-Object { $_ -eq $marker }).Count -lt $minimum) {
            throw "Upstream did not observe $marker at least $minimum times"
        }
    }
    if ($Performance) {
        $bulkMarker = if ($LongRun) { 'LONG_FIXTURE_PASS' } else { 'BULK_FIXTURE_PASS' }
        $otherMarker = if ($LongRun) { 'BULK_FIXTURE_PASS' } else { 'LONG_FIXTURE_PASS' }
        if (@($logs | Where-Object { $_ -ceq $bulkMarker }).Count -ne 6 -or
            ($logs -contains $otherMarker) -or ($logs -contains 'BULK_FIXTURE_MISMATCH')) {
            throw 'Bulk upstream inventory mismatch'
        }
    }
    if ($Hold -and @($logs | Where-Object { $_ -eq 'DIRECT_SENTINEL_PASS' }).Count -ne 2) { throw 'Sentinel upstream count mismatch' }
} finally {
    $cleanupFailed = $false
    if ($restoreWifi) {
        if (!(Invoke-MihomoCleanupStep 'Wi-Fi restore' {
            & $adb -s $Serial shell svc wifi enable
            if ($LASTEXITCODE -ne 0) { throw 'Wi-Fi restore failed' }
        })) { $cleanupFailed = $true }
    }
    foreach ($package in @($engine, $probe)) {
        if (!(Invoke-MihomoCleanupStep 'private app stop' {
            & $adb -s $Serial shell am force-stop $package
            if ($LASTEXITCODE -ne 0) { throw 'App stop failed' }
        })) { $cleanupFailed = $true }
    }
    if ($consentAttempted) {
        if (!(Invoke-MihomoCleanupStep 'VPN consent reset' {
            & $adb -s $Serial shell cmd appops set $engine ACTIVATE_VPN default
            if ($LASTEXITCODE -ne 0) { throw 'Consent reset failed' }
        })) { $cleanupFailed = $true }
    }
    if ($job) {
        if (!(Invoke-MihomoCleanupStep 'service job disposal' {
            Stop-Job $job -ErrorAction SilentlyContinue
            Remove-Job $job -Force
        })) { $cleanupFailed = $true }
    }
    if ($started) {
        if (!(Invoke-MihomoCleanupStep 'local fixture stop' {
            & docker stop -t 2 $name
            if ($LASTEXITCODE -ne 0) { throw 'Fixture stop failed' }
        })) { $cleanupFailed = $true }
    }
}
# An exception in the acceptance body skips publication. A successful body
# still needs successful host cleanup before its result becomes authoritative.
if ($cleanupFailed) { throw 'Acceptance cleanup incomplete' }
if ($Performance) {
    if (!$pendingMetrics) { throw 'Connected metrics unavailable' }
    Publish-MihomoMetrics $MetricsOutput $pendingMetrics
    Write-Output 'MIHOMO_CONNECTED_PSS_PASS'
}
Write-Output 'MIHOMO_ANDROID_ACCEPTANCE_PASS'
