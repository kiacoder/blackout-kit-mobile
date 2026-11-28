# Build pinned direct-TUN Mihomo ARM candidates. Does not stage or publish an APK.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Source,
    [Parameter(Mandatory=$true)][string]$Output,
    [string]$Ndk = (Join-Path $env:LOCALAPPDATA 'Android\Sdk\ndk\28.2.13676358')
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$Source = (Resolve-Path -LiteralPath $Source).Path
$Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
if (Test-Path -LiteralPath $Output) { throw 'Refusing to overwrite output' }
$pin = '0455d0d28c4526937380505153e65a843d8612e8'
$head = & git -C $Source rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $head -ne $pin) { throw 'Source revision mismatch' }
$dirty = & git -C $Source status --porcelain
if ($LASTEXITCODE -ne 0 -or $dirty) { throw 'Source must be clean' }
$compilerDir = Join-Path $Ndk 'toolchains\llvm\prebuilt\windows-x86_64\bin'
$compilers = @{
    'arm64-v8a' = 'aarch64-linux-android24-clang.cmd'
    'armeabi-v7a' = 'armv7a-linux-androideabi24-clang.cmd'
}
foreach ($compiler in $compilers.Values) {
    if (!(Test-Path -LiteralPath (Join-Path $compilerDir $compiler) -PathType Leaf)) {
        throw 'Pinned NDK compiler missing'
    }
}
New-Item -ItemType Directory -Path $Output | Out-Null
$overlay = Join-Path $Output 'overlay'
$variables = @('GOTOOLCHAIN','GOOS','GOARCH','GOARM','CGO_ENABLED','CC')
$previous = @{}
foreach ($name in $variables) { $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
try {
    & python (Join-Path $root 'tool\prepare_mihomo_direct_overlay.py') --source $Source --output $overlay
    if ($LASTEXITCODE -ne 0) { throw 'Overlay preparation failed' }
    Push-Location $Source
    try {
        $env:GOTOOLCHAIN = 'go1.26.11'
        $env:GOOS = 'android'
        $env:CGO_ENABLED = '1'
        $version = & go version
        if ($LASTEXITCODE -ne 0 -or $version -notmatch '^go version go1\.26\.11 ') { throw 'Go toolchain mismatch' }
        & go mod verify
        if ($LASTEXITCODE -ne 0) { throw 'Go module verification failed' }
        foreach ($abi in @('arm64-v8a','armeabi-v7a')) {
            $dest = Join-Path $Output $abi
            New-Item -ItemType Directory -Path $dest | Out-Null
            if ($abi -eq 'arm64-v8a') {
                $env:GOARCH = 'arm64'
                Remove-Item Env:GOARM -ErrorAction SilentlyContinue
            } else {
                $env:GOARCH = 'arm'
                $env:GOARM = '7'
            }
            $env:CC = Join-Path $compilerDir $compilers[$abi]
            $binary = Join-Path $dest 'libmihomo.so'
            & go build -overlay (Join-Path $overlay 'overlay.json') -mod=readonly -buildmode=pie -tags with_gvisor -trimpath -ldflags '-X github.com/metacubex/mihomo/constant.Version=v1.19.34' -o $binary .
            if ($LASTEXITCODE -ne 0) { throw "Build failed: $abi" }
            & python (Join-Path $root 'tool\check_android_artifact.py') --binary $binary --abi $abi --min-sdk 24
            if ($LASTEXITCODE -ne 0) { throw "ELF verification failed: $abi" }
        }
    } finally { Pop-Location }
    Push-Location $root
    try {
        & python -c 'import json,sys; from pathlib import Path; from tool.stage_mihomo import inspect_candidates; print(json.dumps(inspect_candidates(Path(sys.argv[1]),Path(sys.argv[2])),indent=2))' $Output $Source
        if ($LASTEXITCODE -ne 0) { throw 'Candidate identity verification failed' }
    } finally { Pop-Location }
} finally {
    foreach ($name in $variables) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
}
Write-Output 'ARM direct-TUN candidates built and inspected; no APK or device acceptance.'
