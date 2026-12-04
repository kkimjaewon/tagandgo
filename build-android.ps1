<#
    Builds the Tag and Go (Tag&Go) Android APKs.

    Customer app (default):  .\build-android.ps1
        package com.tagandgo.pilot      label Tag&Go    opens the customer home screen

    Merchant (POS) app:      .\build-android.ps1 -Role merchant
        package com.tagandgo.pilot.pos  label Tag&Go POS  opens the counter POS screen

    Both:                    .\build-android.ps1 -Role all

    Both roles share the same MainActivity, NFC reader bridge and server API calls.
    Only the role marker in the packaged page (meta taggo-app-role) and the manifest
    package/label differ, so the customer app keeps its existing applicationId and can be
    updated in place, while the merchant app installs next to it.

    Requirements: Node.js 22.13+ on PATH (tools/android-bundle.mjs assembles the page),
    Android SDK build-tools 35.0.0 / platform android-35 and a JDK 17 toolchain.
#>
param(
    [ValidateSet('customer', 'merchant', 'all')]
    [string] $Role = 'customer',
    [string] $SdkRoot = $env:ANDROID_HOME,
    [string] $JdkRoot = $env:JAVA_HOME
)

$ErrorActionPreference = 'Stop'
$tagGoDev = Join-Path $env:LOCALAPPDATA 'TagAndGoDev'
if (-not $SdkRoot) { $SdkRoot = Join-Path $tagGoDev 'sdk' }
if (-not $JdkRoot) {
    $JdkRoot = (Get-ChildItem -LiteralPath $tagGoDev -Directory -Filter 'jdk-17*' | Select-Object -First 1).FullName
}
$env:JAVA_HOME = $JdkRoot
$env:Path = "$JdkRoot\bin;$env:Path"
$sdkTools = Join-Path $SdkRoot 'build-tools\35.0.0'
$androidJar = Join-Path $SdkRoot 'platforms\android-35\android.jar'
$scratch = Join-Path $tagGoDev ('build-' + [Guid]::NewGuid().ToString('N'))
$apkOut = Join-Path $PSScriptRoot 'dist'
$webSource = Join-Path $PSScriptRoot 'www'
$bundleScript = Join-Path $PSScriptRoot 'tools\android-bundle.mjs'

$node = (Get-Command node -ErrorAction SilentlyContinue)
if (-not $node) { throw 'Node.js 22.13 or newer is required on PATH to assemble the Android page (tools/android-bundle.mjs).' }

$targets = [ordered]@{
    customer = @{
        Manifest = Join-Path $PSScriptRoot 'android\AndroidManifest.xml'
        Apk      = 'TagAndGo-Android.apk'
        Alias    = 'Coffee-Pass-Android.apk'
    }
    merchant = @{
        Manifest = Join-Path $PSScriptRoot 'android\AndroidManifest.merchant.xml'
        Apk      = 'TagAndGo-POS-Android.apk'
        Alias    = $null
    }
}
$selected = if ($Role -eq 'all') { @('customer', 'merchant') } else { @($Role) }

function Invoke-BuildStep([string] $Program, [string[]] $Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Build step failed ($LASTEXITCODE): $Program" }
}

function Get-ManifestPackage([string] $Path) {
    $text = [IO.File]::ReadAllText($Path)
    $match = [regex]::Match($text, 'package="([^"]+)"')
    if (-not $match.Success) { throw "No package name in $Path" }
    return $match.Groups[1].Value
}

New-Item -ItemType Directory -Force -Path $apkOut, $scratch | Out-Null

$keystore = Join-Path $tagGoDev 'taggo-debug.jks'
if (-not (Test-Path -LiteralPath $keystore)) {
    Invoke-BuildStep "$JdkRoot\bin\keytool.exe" @('-genkeypair','-keystore',$keystore,'-storepass','android',
        '-alias','taggo-debug','-keypass','android','-keyalg','RSA','-keysize','2048','-validity','3650',
        '-dname','CN=TagAndGo Pilot','-storetype','JKS')
}

$built = @()
Push-Location -LiteralPath $scratch
try {
    foreach ($name in $selected) {
        $target = $targets[$name]
        $package = Get-ManifestPackage $target.Manifest
        $roleDir = Join-Path $scratch $name
        $packagePath = $package.Replace('.', '\')
        New-Item -ItemType Directory -Force -Path "$roleDir\classes","$roleDir\dex","$roleDir\generated","$roleDir\src\$packagePath" | Out-Null

        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'android') -Destination "$roleDir\android" -Recurse
        New-Item -ItemType Directory -Force -Path "$roleDir\android\res\raw" | Out-Null
        Copy-Item -LiteralPath $target.Manifest -Destination "$roleDir\android\AndroidManifest.xml" -Force

        Invoke-BuildStep $node.Source @($bundleScript, '--role', $name, '--source', $webSource,
            '--out', "$roleDir\android\res\raw\taggo_page.html")

        $java = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'android\src\com\tagandgo\pilot\MainActivity.java'))
        $java = $java.Replace('package com.tagandgo.pilot;', "package $package;")
        [IO.File]::WriteAllText("$roleDir\src\$packagePath\MainActivity.java", $java)

        Push-Location -LiteralPath $roleDir
        try {
            Invoke-BuildStep "$sdkTools\aapt2.exe" @('compile','--dir','android\res','-o','res.zip')
            Invoke-BuildStep "$sdkTools\aapt2.exe" @('link','-o','base.apk','-I',$androidJar,
                '--manifest','android\AndroidManifest.xml','--java','generated','res.zip')
            Invoke-BuildStep "$JdkRoot\bin\javac.exe" @('-encoding','UTF-8','--release','8','-classpath',$androidJar,
                '-d','classes',"generated\$packagePath\R.java","src\$packagePath\MainActivity.java")
            Invoke-BuildStep "$JdkRoot\bin\jar.exe" @('cf','classes.jar','-C','classes','.')
            Invoke-BuildStep "$sdkTools\d8.bat" @('--min-api','26','--lib',$androidJar,'--output','dex','classes.jar')
            Invoke-BuildStep "$JdkRoot\bin\jar.exe" @('uf','base.apk','-C','dex','classes.dex')
            Invoke-BuildStep "$sdkTools\zipalign.exe" @('-f','4','base.apk','aligned.apk')
            Invoke-BuildStep "$sdkTools\apksigner.bat" @('sign','--ks',$keystore,'--ks-pass','pass:android',
                '--key-pass','pass:android','--ks-key-alias','taggo-debug','--v4-signing-enabled','false','--out','signed.apk','aligned.apk')
            Invoke-BuildStep "$sdkTools\apksigner.bat" @('verify','--verbose','signed.apk')
            Copy-Item -LiteralPath 'signed.apk' -Destination (Join-Path $apkOut $target.Apk) -Force
            if ($target.Alias) { Copy-Item -LiteralPath 'signed.apk' -Destination (Join-Path $apkOut $target.Alias) -Force }
            $built += (Join-Path $apkOut $target.Apk)
        } finally {
            Pop-Location
        }
        Write-Host "built $name ($package) -> $($target.Apk)"
    }
} finally {
    Pop-Location
}

$built | ForEach-Object { Get-Item -LiteralPath $_ | Select-Object FullName, Length }
