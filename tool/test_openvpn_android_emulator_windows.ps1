# Run only against a disposable, already booted x86-64 emulator.
# The fixture contains synthetic keys and no external traffic is forwarded.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidatePattern('^emulator-[0-9]+$')][string]$Serial,
    [switch]$DisposableEmulator,
    [string]$Apk,
    [string]$TestApk,
    [ValidateSet("cert:tcp","encrypted-login:udp","login-only:tcp","hold:tcp","tls-auth:udp","tls-crypt:udp","tls-crypt-v2:udp","tls13:tcp","handover:tcp","dualstack:tcp")][string[]]$Cases = @("cert:tcp","encrypted-login:udp","login-only:tcp","hold:tcp")
)
$ErrorActionPreference = 'Stop'
if (!$DisposableEmulator) { throw 'Explicit disposable-emulator confirmation required.' }
$root = Split-Path -Parent $PSScriptRoot
$sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
$adb = Join-Path $sdk 'platform-tools\adb.exe'
$package = 'com.blackoutkit.vpn.openvpntest'
$runner = "$package.test/com.blackoutkit.vpn.OpenVpnCandidateAcceptance"
$apk = if ($Apk) { (Resolve-Path -LiteralPath $Apk).Path } else { Join-Path $root '.cache/openvpn3-emulator-apks/blackout-openvpn-emulator.apk' }
$test = if ($TestApk) { (Resolve-Path -LiteralPath $TestApk).Path } else { Join-Path $root '.cache/openvpn3-emulator-apks/blackout-openvpn-emulator-instrumentation.apk' }
if ((& $adb -s $Serial shell getprop ro.kernel.qemu).Trim() -ne '1' -or
    (& $adb -s $Serial shell getprop ro.product.cpu.abi).Trim() -ne 'x86_64') {
    throw 'Expected an x86-64 Android emulator.'
}
Push-Location $root
try {
    & python -m tool.stage_openvpn_candidate --emulator --apk $apk --aapt "$sdk\build-tools\35.0.0\aapt.exe"
    if ($LASTEXITCODE -ne 0) { throw 'Wrong emulator APK.' }
    & $adb -s $Serial install -r $apk
    if ($LASTEXITCODE -ne 0) { throw 'Candidate install failed.' }
    & $adb -s $Serial install -r $test
    if ($LASTEXITCODE -ne 0) { throw 'Test APK install failed.' }
    & $adb -s $Serial shell cmd appops set $package ACTIVATE_VPN allow
    if ($LASTEXITCODE -ne 0) { throw 'Disposable emulator VPN permission failed.' }
    foreach ($case in $Cases) {
        $mode, $transport = $case.Split(':')
        $name = "blackout-emulator-lab-$PID"
        $out = Join-Path $root ('.cache\openvpn-android-fixture-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force $out | Out-Null
        $started = $false
        $restoreWifi = $false
        $job = $null
        try {
            & docker run -d --rm --name $name --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_BIND_SERVICE --device /dev/net/tun --security-opt no-new-privileges --sysctl net.ipv4.ip_forward=0 --sysctl net.ipv6.conf.all.forwarding=0 -p "127.0.0.1:11940:11940/$transport" -v "${root}:/repo:ro" -v "${out}:/fixture" blackout-openvpn-server-lab:review bash /repo/tool/test_openvpn_android_fixture.sh $mode $transport | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Fixture startup failed.' }
            $started = $true
            $profile = Join-Path $out 'profile.ovpn'
            $encoded = $null
            for ($i=0; $i -lt 60 -and !$encoded; $i++) {
                if (Test-Path $profile) {
                    try { $encoded = [Convert]::ToBase64String([IO.File]::ReadAllBytes($profile)) }
                    catch [IO.IOException] { }
                }
                if (!$encoded) { Start-Sleep -Milliseconds 500 }
            }
            if (!$encoded) { throw 'Fixture never became ready.' }
            if ($mode -eq 'handover') {
                $wifi = (& $adb -s $Serial shell cmd wifi status) -join "`n"
                if ($wifi -notmatch 'Wifi is enabled' -or $wifi -notmatch 'AndroidWifi') { throw 'Synthetic AndroidWifi unavailable' }
                & $adb -s $Serial shell run-as $package rm -f files/ovpn-fixture-ready files/ovpn-fixture-restored
                if ($LASTEXITCODE -ne 0) { throw 'Fixture marker reset failed' }
                $job = Start-Job -ScriptBlock { param($exe,$serial,$profile,$runner)
                    & $exe -s $serial shell am instrument -w -e fixture $profile -e mode handover $runner
                } -ArgumentList $adb,$Serial,$encoded,$runner
                $ready = $false
                for ($i=0; $i -lt 100; $i++) {
                    if ($job.State -ne 'Running' -and $job.State -ne 'NotStarted') { break }
                    $status = & $adb -s $Serial shell "run-as $package sh -c 'test -f files/ovpn-fixture-ready && echo READY'"
                    if ($status -contains 'READY') { $ready = $true; break }
                    Start-Sleep -Milliseconds 500
                }
                if (!$ready) { Receive-Job $job; throw 'OpenVPN handover fixture did not become ready' }
                Start-Sleep -Seconds 5
                $restoreWifi = $true
                & $adb -s $Serial shell svc wifi disable
                if ($LASTEXITCODE -ne 0) { throw 'Synthetic Wi-Fi loss failed' }
                Start-Sleep -Seconds 12
                $wifi = (& $adb -s $Serial shell cmd wifi status) -join "`n"
                if ($wifi -notmatch 'Wifi is disabled') { throw 'Wi-Fi loss not established' }
                & $adb -s $Serial shell svc wifi enable
                if ($LASTEXITCODE -ne 0) { throw 'Synthetic Wi-Fi restoration failed' }
                $restored = $false
                for ($i=0; $i -lt 60; $i++) {
                    $wifi = (& $adb -s $Serial shell cmd wifi status) -join "`n"
                    if ($wifi -match 'AndroidWifi' -and $wifi -match 'Wifi is enabled') { $restored = $true; break }
                    Start-Sleep -Milliseconds 500
                }
                if (!$restored) { throw 'Wi-Fi restoration unverified' }
                & $adb -s $Serial shell run-as $package touch files/ovpn-fixture-restored
                if ($LASTEXITCODE -ne 0) { throw 'Restoration marker failed' }
                $null = Wait-Job $job -Timeout 85
                $result = Receive-Job $job
            } else {
                $result = & $adb -s $Serial shell am instrument -w -e fixture $encoded -e mode $mode $runner
            }
            $result
            if (($result -join "`n") -notmatch 'OPENVPN_ANDROID_TRAFFIC_PASS') {
                & docker logs $name
                throw "Android acceptance failed: $case"
            }
            Write-Output "PASS $case"
        } finally {
            if ($restoreWifi) { & $adb -s $Serial shell svc wifi enable }
            if ($job) { & $adb -s $Serial shell am force-stop $package; Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force }
            if ($started) { & docker stop -t 3 $name | Out-Null }
            Remove-Item -LiteralPath $out -Recurse -Force
        }
    }
} finally {
    & $adb -s $Serial shell cmd appops set $package ACTIVATE_VPN default
    Pop-Location
}
