# Pure validation helpers for the disposable-emulator runner.
function Assert-MihomoProbeResult([string[]]$Lines, [string]$PassMarker) {
    if (@($Lines | Where-Object { $_.Trim() -ceq $PassMarker }).Count -ne 1 -or
        @($Lines | Where-Object { $_.Trim() -ceq 'INSTRUMENTATION_CODE: -1' }).Count -ne 1 -or
        @($Lines | Where-Object { $_ -match '^\s*INSTRUMENTATION_CODE:' }).Count -ne 1 -or
        ($Lines -join "`n") -match 'shortMsg=|INSTRUMENTATION_FAILED|INSTRUMENTATION_ABORTED') {
        throw 'Independent probe incomplete'
    }
}

function Assert-MihomoPerformanceSamples([string[]]$Lines, [ValidateSet('direct','tunnel')][string]$Mode,
        [switch]$Pipelined, [switch]$LongRun) {
    if ($Pipelined -and $LongRun) { throw 'Choose one workload' }
    $marker = if ($LongRun) { 'MIHOMO_LONG_SAMPLE' } elseif ($Pipelined) { 'MIHOMO_PIPE_SAMPLE' } else { 'MIHOMO_PERF_SAMPLE' }
    $bytes = if ($LongRun) { 8388608 } else { 1048576 }
    $suffix = if ($LongRun) { ' start_ns=[1-9][0-9]{0,17} end_ns=[1-9][0-9]{0,17}' } else { '' }
    $pattern = "^$marker mode=$Mode bytes=$bytes connect_ns=[1-9][0-9]* echo_ns=[1-9][0-9]*$suffix$"
    if (@($Lines | Where-Object { $_ -cmatch $pattern }).Count -ne 3 -or
        @($Lines | Where-Object { $_ -match '^MIHOMO_(PERF|PIPE|LONG)_SAMPLE ' }).Count -ne 3) {
        throw 'Performance sample inventory invalid'
    }
    if ($LongRun) {
        $priorEnd = [long]0
        foreach ($line in @($Lines | Where-Object { $_ -cmatch $pattern })) {
            if ($line -cnotmatch ' echo_ns=([1-9][0-9]{0,14}) start_ns=([1-9][0-9]{0,17}) end_ns=([1-9][0-9]{0,17})$') {
                throw 'Long sample timing invalid'
            }
            $elapsed = [long]$Matches[1]
            $start = [long]$Matches[2]
            $end = [long]$Matches[3]
            if ($elapsed -ge 45000000000 -or $end - $start -ne $elapsed -or $start -lt $priorEnd) {
                throw 'Long sample timing inconsistent'
            }
            $priorEnd = $end
        }
    }
}

# Publish only after all acceptance gates. A same-directory move prevents
# a partially written final report and refuses any existing destination.
function Publish-MihomoMetrics([string]$Path, [string[]]$Lines) {
    $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $directory = [IO.Path]::GetDirectoryName($destination)
    if (![IO.Directory]::Exists($directory)) { throw 'Metrics directory unavailable' }
    $temporary = [IO.Path]::Combine($directory, ".mihomo-metrics-$([Guid]::NewGuid().ToString('N')).tmp")
    $created = $false
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $created = $true
        try {
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Lines -join "`n") + "`n")
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        [IO.File]::Move($temporary, $destination)
    } finally {
        if ($created -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Assert-MihomoInstallResult([string[]]$Lines) {
    if (@($Lines | Where-Object { $_.Trim() -ceq 'Success' }).Count -ne 1 -or
        ($Lines -join "`n") -match '(?im)^\s*(Failure|Error|adb: failed)') {
        throw 'APK installation not confirmed'
    }
}

# A failing cleanup operation must not prevent the remaining cleanup steps
# or replace the original acceptance error.
function Invoke-MihomoCleanupStep([string]$Label, [scriptblock]$Action) {
    try {
        & $Action | Out-Null
        return $true
    } catch {
        Write-Warning "Cleanup incomplete: $Label"
        return $false
    }
}

# Only fixed categories and narrowly bounded synthetic instrumentation
# metadata may escape a failed probe. Never attach raw error text.
function Get-MihomoProbeFailureSummary([string[]]$Lines) {
    $codes = @($Lines | Where-Object { $_ -match '^\s*INSTRUMENTATION_CODE:' })
    $code = 'missing'
    if ($codes.Count -gt 1) { $code = 'multiple' }
    elseif ($codes.Count -eq 1) {
        if ($codes[0] -match '^\s*INSTRUMENTATION_CODE:\s*(-?[0-9]{1,6})\s*$') {
            $code = $Matches[1]
        } else { $code = 'invalid' }
    }
    $kind = 'unclassified'
    if (@($Lines | Where-Object { $_.Trim() -ceq 'INSTRUMENTATION_RESULT: shortMsg=Process crashed.' }).Count) {
        $kind = 'process-crashed'
    } elseif (@($Lines | Where-Object { $_ -match '^\s*INSTRUMENTATION_(FAILED|ABORTED)' }).Count) {
        $kind = 'instrumentation-aborted'
    } elseif (@($Lines | Where-Object { $_ -match '^\s*INSTRUMENTATION_RESULT: shortMsg=' }).Count) {
        $kind = 'instrumentation-error'
    }
    $stage = 'unknown'
    foreach ($line in $Lines) {
        if ($line -cmatch '^OPENVPN_CANDIDATE_FAIL phase=mihomo-performance type=PerformanceFailure stage=(direct-network|vpn-network|socks-auth|socks-connect|echo-deadline|echo-integrity)$') {
            $stage = $Matches[1]
            break
        }
    }
    # Only one exact, allowlisted independent payload failure may supplement
    # the summary. Never attach exception messages or arbitrary endpoint text.
    $payload = @($Lines | Where-Object { $_ -cmatch '^OPENVPN_CANDIDATE_FAIL phase=mihomo-probe type=PayloadFailure stage=(ipv4|ipv6)-(tcp-connect|tcp-echo|tcp-write|tcp-read|tcp-integrity|udp-echo|dns-a|dns-aaaa) category=(SocketException|SocketTimeoutException|ConnectException|PortUnreachableException|EOFException|InterruptedIOException|IOException|AssertionError) errno=(-1|[0-9]{1,3})$' })
    if ($payload.Count -eq 1) {
        $detail = $payload[0] -creplace '^OPENVPN_CANDIDATE_FAIL phase=mihomo-probe type=PayloadFailure ', ''
        return "code=$code kind=$kind $detail"
    }
    "code=$code kind=$kind stage=$stage"
}
