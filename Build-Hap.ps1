param([string]$Studio = "$env:ProgramFiles\Huawei\DevEco Studio", [string]$Jdk = '', [ValidateSet('debug','release')][string]$Mode = 'debug')
$ErrorActionPreference = 'Stop'
$Studio = (Resolve-Path $Studio).Path
if (!$Jdk) { $Jdk = "$Studio/jbr" }
if (!(Test-Path "$Jdk/bin/java.exe")) { throw 'Supply a JDK using -Jdk.' }
$env:DEVECO_SDK_HOME = "$Studio/sdk"
$env:DEVECO_NODE_HOME = "$Studio/tools/node"
$env:JAVA_HOME = $Jdk
$env:Path = "$env:DEVECO_NODE_HOME;$Jdk/bin;$Studio/tools/ohpm/bin;$Studio/tools/hvigor/bin;$env:Path"
if (!(Test-Path "$PSScriptRoot/entry/libs/arm64-v8a/libclashrust.so")) { throw 'Run Build-Core.ps1 first.' }
Push-Location $PSScriptRoot
try {
    & "$Studio/tools/ohpm/bin/ohpm.bat" install --all
    if ($LASTEXITCODE) { throw 'OHPM failed' }
    if (Test-Path -LiteralPath '.sign/sign-config.json5') {
        $config = Get-Content -Raw -LiteralPath build-profile.json5 | ConvertFrom-Json
        $product = $config.app.products | Where-Object name -eq 'default'
        if (!$product.signingConfig) {
            throw 'Set app.products[0].signingConfig to default in build-profile.json5, matching the local DevEco signing scheme.'
        }
    }
    & "$Studio/tools/hvigor/bin/hvigorw.bat" --mode module -p module=entry@default -p product=default -p "buildMode=$Mode" assembleHap --no-daemon
    if ($LASTEXITCODE) { throw 'Hvigor failed' }
    Get-ChildItem entry/build/default/outputs/default/*.hap
} finally { Pop-Location }
