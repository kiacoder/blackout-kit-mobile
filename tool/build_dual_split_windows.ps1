# Private test packages only. Run with no other Gradle build active.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Arm64Baseline,
    [Parameter(Mandatory=$true)][string]$Armv7Baseline,
    [Parameter(Mandatory=$true)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]{0,80}$')][string]$Checkpoint,
    [ValidateRange(0,10485760)][int]$MaxGrowthBytes = 1048576
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$baselines = @{
    'arm64-v8a' = (Resolve-Path -LiteralPath $Arm64Baseline).Path
    'armeabi-v7a' = (Resolve-Path -LiteralPath $Armv7Baseline).Path
}
$sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk\build-tools\35.0.0'
$signer = Join-Path $sdk 'apksigner.bat'
$aapt = Join-Path $sdk 'aapt.exe'
$destination = Join-Path $root ".cache\$Checkpoint"
if (Test-Path -LiteralPath $destination) { throw 'Checkpoint already exists' }
Push-Location $root
try {
    foreach ($abi in @('arm64-v8a','armeabi-v7a')) {
        $base = $baselines[$abi]
        if ($base.StartsWith((Join-Path $root 'build\'), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Baselines must be retained outside generated build output'
        }
        python -m tool.verify_dual_engine_apk --direct --abi $abi --apk $base --aapt $aapt
        if ($LASTEXITCODE) { throw "Baseline engine verification failed: $abi" }
        & $signer verify $base
        if ($LASTEXITCODE) { throw "Baseline signature verification failed: $abi" }
    }
    New-Item -ItemType Directory -Path $destination | Out-Null
    # Retain old generated state for diagnosis; never alter retained baselines.
    foreach ($entry in @(
        @{path='build\app\outputs\apk\debug'; name='previous-apk-output'},
        @{path='build\app\intermediates\incremental\packageDebug'; name='previous-package-state'}
    )) {
        if (Test-Path -LiteralPath $entry.path) {
            $item = Get-Item -LiteralPath $entry.path
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected build reparse point' }
            Move-Item -LiteralPath $entry.path -Destination (Join-Path $destination $entry.name)
        }
    }
    Push-Location android
    try {
        $ErrorActionPreference = 'Continue'
        & .\gradlew.bat ':app:assembleDebug' '-PenableDualEngineTest=true' '-PenableOpenVpnCandidate=true' '-PenableMihomo=true' '-PenableMihomoDirectTun=true' '-Ptarget-platform=android-arm,android-arm64' '-Psplit-per-abi=true' '--offline' '--console=plain' '--max-workers=1' *> (Join-Path $destination 'build.log')
        $rc = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($rc) { throw 'Private split build failed; see checkpoint build.log' }
    } finally { Pop-Location }
    $verified = @()
    foreach ($abi in @('arm64-v8a','armeabi-v7a')) {
        $apk = "build\app\outputs\apk\debug\app-$abi-debug.apk"
        python -m tool.verify_dual_engine_apk --direct --abi $abi --apk $apk --aapt $aapt
        if ($LASTEXITCODE) { throw "Candidate engine verification failed: $abi" }
        & $signer verify --verbose $apk
        if ($LASTEXITCODE) { throw "Candidate signature verification failed: $abi" }
        python -m tool.apk_size_report --baseline $baselines[$abi] --candidate $apk --abi $abi --max-growth-bytes $MaxGrowthBytes | Set-Content -LiteralPath (Join-Path $destination "size-$abi.json") -Encoding UTF8
        if ($LASTEXITCODE) { throw "APK size budget failed: $abi" }
        $hash = (Get-FileHash -LiteralPath $apk).Hash.ToLowerInvariant()
        $verified += @{abi=$abi; source=$apk; name="dual-direct-$abi-$($hash.Substring(0,8)).apk"; sha256=$hash; bytes=(Get-Item -LiteralPath $apk).Length}
    }
    # Publish both only after both pass the complete gate.
    foreach ($artifact in $verified) {
        Copy-Item -LiteralPath $artifact.source -Destination (Join-Path $destination $artifact.name)
        Write-Output "VERIFIED_SPLIT $($artifact.abi) $($artifact.bytes) $($artifact.sha256) $($artifact.name)"
    }
    Write-Output 'PRIVATE_SPLIT_SIZE_GATE_PASS'
} finally { Pop-Location }
