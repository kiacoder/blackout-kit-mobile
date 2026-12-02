# Pure validation helpers for the disposable-emulator runner.
function Assert-MihomoProbeResult([string[]]$Lines, [string]$PassMarker) {
    if (@($Lines | Where-Object { $_.Trim() -ceq $PassMarker }).Count -ne 1 -or
        @($Lines | Where-Object { $_.Trim() -ceq 'INSTRUMENTATION_CODE: -1' }).Count -ne 1 -or
        @($Lines | Where-Object { $_ -match '^\s*INSTRUMENTATION_CODE:' }).Count -ne 1 -or
        ($Lines -join "`n") -match 'shortMsg=|INSTRUMENTATION_FAILED|INSTRUMENTATION_ABORTED') {
        throw 'Independent probe incomplete'
    }
}

function Assert-MihomoPerformanceSamples([string[]]$Lines, [ValidateSet('direct','tunnel')][string]$Mode) {
    $pattern = "^MIHOMO_PERF_SAMPLE mode=$Mode bytes=1048576 connect_ns=[1-9][0-9]* echo_ns=[1-9][0-9]*$"
    if (@($Lines | Where-Object { $_ -cmatch $pattern }).Count -ne 3 -or
        @($Lines | Where-Object { $_ -match '^MIHOMO_PERF_SAMPLE ' }).Count -ne 3) {
        throw 'Performance sample inventory invalid'
    }
}
