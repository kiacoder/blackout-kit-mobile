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
Write-Output "MIHOMO_PROBE_RESULT_TESTS_PASS $count"
