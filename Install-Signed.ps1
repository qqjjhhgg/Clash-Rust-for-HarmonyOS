param(
    [string]$Hap = "$PSScriptRoot/entry/build/default/outputs/default/entry-default-signed.hap",
    [string]$Hdc = '',
    [string]$Model = 'GEM-W00'
)
$ErrorActionPreference = 'Stop'
if (!(Test-Path -LiteralPath $Hap -PathType Leaf) -or $Hap -notmatch '-signed\.hap$') {
    throw 'Build the signed HAP with DevEco Studio first. An unsigned HAP cannot be installed.'
}
if (!$Hdc) {
    $cmd = Get-Command hdc.exe -ErrorAction SilentlyContinue
    if ($cmd) { $Hdc = $cmd.Source }
    elseif ($env:DEVECO_SDK_HOME) { $Hdc = "$env:DEVECO_SDK_HOME/default/openharmony/toolchains/hdc.exe" }
    else { $Hdc = "$env:ProgramFiles/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe" }
}
if (!(Test-Path -LiteralPath $Hdc -PathType Leaf)) { throw 'Pass -Hdc with the full path of hdc.exe.' }
$devices = @(& $Hdc list targets -v | Where-Object { $_ -match '\sUSB\s+Connected\s' })
if ($devices.Count -ne 1) { throw 'Connect exactly one authorized USB debug device.' }
$key = ($devices[0].Trim() -split '\s+')[0]
$actual = (& $Hdc -t $key shell param get const.product.model | Out-String).Trim()
if ($actual -ne $Model) { throw "Unexpected device model $actual." }
$result = & $Hdc -t $key install (Resolve-Path -LiteralPath $Hap).Path
$result
if ($LASTEXITCODE -ne 0 -or ($result -join ' ') -notmatch 'success') { throw 'Installation not confirmed.' }
$launch = & $Hdc -t $key shell aa start -a EntryAbility -b com.yl.clashrust
$launch
if (($launch -join ' ') -match '10106102') { throw 'Installed. Unlock the device and open Clash Rust.' }
if ($LASTEXITCODE -ne 0 -or ($launch -join ' ') -match 'error:|failed') { throw 'Application installed but launch was not confirmed.' }

