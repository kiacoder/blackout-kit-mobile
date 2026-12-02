# Host-only synthetic output regressions. No ADB, network or device access.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'mihomo_probe_result.ps1')
$count = 0
function Expect-Refusal([scriptblock]$Action) {
    $refused = $false
    try { & $Action } catch { $refused = $true }
    if (!$refused) { throw 'Invalid result accepted' }
    $script:count++
}
$pass = @('INSTRUMENTATION_RESULT: stream=', '', 'MIHOMO_PERF_PASS', 'INSTRUMENTATION_CODE: -1')
Assert-MihomoProbeResult $pass 'MIHOMO_PERF_PASS'
$count++
Expect-Refusal { Assert-MihomoProbeResult @('MIHOMO_PERF_PASS','INSTRUMENTATION_CODE: 0') 'MIHOMO_PERF_PASS' }
Expect-Refusal { Assert-MihomoProbeResult ($pass + 'INSTRUMENTATION_RESULT: shortMsg=Process crashed.') 'MIHOMO_PERF_PASS' }
Expect-Refusal { Assert-MihomoProbeResult ($pass + 'INSTRUMENTATION_CODE: 0') 'MIHOMO_PERF_PASS' }
Expect-Refusal { Assert-MihomoProbeResult ($pass + 'MIHOMO_PERF_PASS') 'MIHOMO_PERF_PASS' }
Expect-Refusal { Assert-MihomoProbeResult @('prefix MIHOMO_PERF_PASS','INSTRUMENTATION_CODE: -1') 'MIHOMO_PERF_PASS' }
$samples = @(
    'MIHOMO_PERF_SAMPLE mode=direct bytes=1048576 connect_ns=100 echo_ns=200',
    'MIHOMO_PERF_SAMPLE mode=direct bytes=1048576 connect_ns=110 echo_ns=210',
    'MIHOMO_PERF_SAMPLE mode=direct bytes=1048576 connect_ns=120 echo_ns=220'
)
Assert-MihomoPerformanceSamples ($pass + $samples) 'direct'
$count++
Expect-Refusal { Assert-MihomoPerformanceSamples $samples 'tunnel' }
Expect-Refusal { Assert-MihomoPerformanceSamples $samples[0..1] 'direct' }
Expect-Refusal { Assert-MihomoPerformanceSamples ($samples + $samples[0]) 'direct' }
Expect-Refusal { Assert-MihomoPerformanceSamples ($samples -replace '1048576','0') 'direct' }
Expect-Refusal { Assert-MihomoPerformanceSamples ($samples -replace 'echo_ns=\d+','echo_ns=0') 'direct' }

$directory = Join-Path ([IO.Path]::GetTempPath()) "mihomo-result-$([Guid]::NewGuid().ToString('N'))"
[IO.Directory]::CreateDirectory($directory) | Out-Null
try {
    $path = Join-Path $directory 'metrics.json'
    Publish-MihomoMetrics $path @('{ "samples": [] }')
    if ((Get-Content -LiteralPath $path -Raw).Trim() -cne '{ "samples": [] }') {
        throw 'Published report changed'
    }
    $count++
    Expect-Refusal { Publish-MihomoMetrics $path @('replacement') }
    if ((Get-Content -LiteralPath $path -Raw).Trim() -cne '{ "samples": [] }') {
        throw 'Existing report overwritten'
    }
    if (@(Get-ChildItem -LiteralPath $directory -Force).Count -ne 1) {
        throw 'Temporary report not cleaned up'
    }
    $count++
    Expect-Refusal { Publish-MihomoMetrics (Join-Path $directory 'missing/report.json') @('unavailable') }
} finally {
    Remove-Item -LiteralPath $directory -Recurse -Force
}

Assert-MihomoInstallResult @('Performing Streamed Install', 'Success')
$count++
Assert-MihomoInstallResult @('fixture.apk: 1 file pushed, 0 skipped. 10.3 MB/s', 'Success')
$count++
Expect-Refusal { Assert-MihomoInstallResult @('fixture.apk: 1 file pushed, 0 skipped. 10.3 MB/s') }
Expect-Refusal { Assert-MihomoInstallResult @('Performing Streamed Install') }
Expect-Refusal { Assert-MihomoInstallResult @('Success', 'Failure [INSTALL_FAILED]') }
Expect-Refusal { Assert-MihomoInstallResult @('Success', 'Success') }

if (Invoke-MihomoCleanupStep 'synthetic failure' { throw 'fixture' }) {
    throw 'Failed cleanup was accepted'
}
$count++
if (!(Invoke-MihomoCleanupStep 'synthetic success' { 'ignored output' })) {
    throw 'Successful subsequent cleanup was rejected'
}
$count++

if ((Get-MihomoProbeFailureSummary @(
    'OPENVPN_CANDIDATE_FAIL phase=mihomo-performance type=PerformanceFailure stage=direct-network',
    'INSTRUMENTATION_CODE: 0'
)) -cne 'code=0 kind=unclassified stage=direct-network') { throw 'Stage evidence missing' }
$count++
if ((Get-MihomoProbeFailureSummary @(
    'INSTRUMENTATION_RESULT: shortMsg=Process crashed.', 'INSTRUMENTATION_CODE: 0'
)) -cne 'code=0 kind=process-crashed stage=unknown') { throw 'Crash evidence missing' }
$count++
if ((Get-MihomoProbeFailureSummary @(
    'INSTRUMENTATION_RESULT: shortMsg=synthetic-secret',
    'OPENVPN_CANDIDATE_FAIL phase=mihomo-performance type=PerformanceFailure stage=synthetic-secret',
    'INSTRUMENTATION_CODE: synthetic-secret'
)) -cne 'code=invalid kind=instrumentation-error stage=unknown') { throw 'Raw evidence escaped' }
$count++
if ((Get-MihomoProbeFailureSummary @('INSTRUMENTATION_CODE: -1','INSTRUMENTATION_CODE: 0')) -cne 'code=multiple kind=unclassified stage=unknown') {
    throw 'Ambiguous status not retained'
}
$count++

# Android pretty mode omits the final code when a stream result exists.
# Keep the acceptance gate strict and require raw mode for both invocations.
Expect-Refusal { Assert-MihomoProbeResult @('MIHOMO_PERF_PASS') 'MIHOMO_PERF_PASS' }
$runnerSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'test_mihomo_android_emulator_windows.ps1') -Raw
$invocations = [regex]::Matches($runnerSource, '(?m)^\s*& \$exe -s \$serial shell am instrument [^\r\n]+')
if ($invocations.Count -ne 2) { throw 'Unexpected instrumentation invocation inventory' }
foreach ($invocation in $invocations) {
    if ($invocation.Value -notmatch 'am instrument -w -r -e mode') { throw 'Raw instrumentation mode missing' }
}
$count++
$pipeSamples = @($samples -replace 'MIHOMO_PERF_SAMPLE','MIHOMO_PIPE_SAMPLE')
Assert-MihomoPerformanceSamples $pipeSamples 'direct' -Pipelined
$count++
Expect-Refusal { Assert-MihomoPerformanceSamples $pipeSamples 'direct' }
Expect-Refusal { Assert-MihomoPerformanceSamples $samples 'direct' -Pipelined }
Expect-Refusal { Assert-MihomoPerformanceSamples ($pipeSamples + $samples[0]) 'direct' -Pipelined }
# These invalid arguments must fail before any ADB invocation.
$runnerPath = Join-Path $PSScriptRoot 'test_mihomo_android_emulator_windows.ps1'
Expect-Refusal { & $runnerPath -Serial emulator-0 -DisposableEmulator -InstallTimeoutSeconds 241 }
Expect-Refusal { & $runnerPath -Serial emulator-0 -DisposableEmulator -InstallTimeoutSeconds 59 }
Expect-Refusal { & $runnerPath -Serial emulator-0 -DisposableEmulator -AlreadyInstalled -InstallTimeoutSeconds 180 }
Expect-Refusal { & $runnerPath -Serial emulator-0 -DisposableEmulator -Pipelined }
$longSamples = @(
    'MIHOMO_LONG_SAMPLE mode=direct bytes=8388608 connect_ns=100 echo_ns=200 start_ns=1000 end_ns=1200',
    'MIHOMO_LONG_SAMPLE mode=direct bytes=8388608 connect_ns=110 echo_ns=210 start_ns=1300 end_ns=1510',
    'MIHOMO_LONG_SAMPLE mode=direct bytes=8388608 connect_ns=120 echo_ns=220 start_ns=1600 end_ns=1820'
)
Assert-MihomoPerformanceSamples $longSamples 'direct' -LongRun
$count++
Expect-Refusal { Assert-MihomoPerformanceSamples $longSamples 'direct' }
Expect-Refusal { Assert-MihomoPerformanceSamples $pipeSamples 'direct' -LongRun }
Expect-Refusal { Assert-MihomoPerformanceSamples $longSamples 'direct' -LongRun -Pipelined }
Expect-Refusal { & $runnerPath -Serial emulator-0 -DisposableEmulator -LongRun }
Expect-Refusal { & $runnerPath -Serial emulator-0 -DisposableEmulator -DirectTun -Performance -LongRun -Pipelined -MetricsOutput fixture -EngineApkSha256 ('a'*64) -AlreadyInstalled }
Expect-Refusal { Assert-MihomoPerformanceSamples ($longSamples -replace 'end_ns=1200','end_ns=1201') 'direct' -LongRun }
Expect-Refusal { Assert-MihomoPerformanceSamples ($longSamples -replace 'start_ns=1300 end_ns=1510','start_ns=1100 end_ns=1310') 'direct' -LongRun }
$failure = 'OPENVPN_CANDIDATE_FAIL phase=mihomo-probe type=PayloadFailure stage=ipv4-tcp-read category=SocketException errno=-1'
if ((Get-MihomoProbeFailureSummary @($failure,'INSTRUMENTATION_CODE: 0')) -cne 'code=0 kind=unclassified stage=ipv4-tcp-read category=SocketException errno=-1') { throw 'Payload detail missing' }
$count++
if ((Get-MihomoProbeFailureSummary @(($failure -replace 'SocketException','synthetic-secret'),'INSTRUMENTATION_CODE: 0')) -cne 'code=0 kind=unclassified stage=unknown') { throw 'Unapproved payload category escaped' }
$count++
if ((Get-MihomoProbeFailureSummary @($failure,$failure,'INSTRUMENTATION_CODE: 0')) -cne 'code=0 kind=unclassified stage=unknown') { throw 'Ambiguous payload evidence accepted' }
$count++
Write-Output "MIHOMO_PROBE_RESULT_TESTS_PASS $count"
