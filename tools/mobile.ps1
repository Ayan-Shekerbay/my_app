param(
    [Parameter(Mandatory)]
    [ValidateSet('analyze', 'test', 'apk')]
    [string]$Command
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$kit = Join-Path $root '.toolchain'
$flutter = Join-Path $kit 'flutter\bin\flutter.bat'
if (!(Test-Path -LiteralPath $flutter)) {
    throw 'Install Flutter 3.38.9 into .toolchain/flutter or use your own Flutter toolchain.'
}
$env:Path = "$(Join-Path $kit 'git\cmd');$env:Path"
$env:PUB_CACHE = Join-Path $kit 'pub-cache'
if (!$env:GRADLE_USER_HOME) { $env:GRADLE_USER_HOME = Join-Path $kit 'gradle' }
$env:ANDROID_USER_HOME = Join-Path $kit 'android-user'
$env:ANDROID_HOME = Join-Path $kit 'android-sdk'
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$jdk = Get-ChildItem -LiteralPath $kit -Directory -Filter 'jdk-17*' | Select-Object -First 1
if ($jdk) { $env:JAVA_HOME = $jdk.FullName }

Push-Location -LiteralPath $root
try {
    switch ($Command) {
        'analyze' { & $flutter analyze }
        'test' { & $flutter test }
        'apk' {
            if (!(Test-Path -LiteralPath (Join-Path $env:ANDROID_HOME 'platforms\android-36\android.jar'))) {
                throw 'Install Android SDK Platform 36 and the project NDK/CMake via sdkmanager after reviewing the Android SDK terms.'
            }
            $vault = Join-Path $env:LOCALAPPDATA 'BilimOMR-Mobile\signing'
            $store = Join-Path $vault 'release.p12'
            $passwordFile = Join-Path $vault 'release-password.dpapi'
            if (!(Test-Path -LiteralPath $store -PathType Leaf) -or
                !(Test-Path -LiteralPath $passwordFile -PathType Leaf)) {
                throw 'Restore the existing BilimOMR Mobile release key and DPAPI credentials before building.'
            }
            $password = ConvertTo-SecureString ([IO.File]::ReadAllText($passwordFile).Trim())
            $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
            $previousGradleOpts = $env:GRADLE_OPTS
            try {
                $env:BILIMOMR_RELEASE_KEYSTORE = $store
                $env:BILIMOMR_RELEASE_ALIAS = 'bilimomr-mobile-release'
                $env:BILIMOMR_RELEASE_PASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
                $env:GRADLE_OPTS = "$previousGradleOpts -Dorg.gradle.daemon=false".Trim()
                & $flutter build apk --release --target-platform android-arm64
            } finally {
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
                $password.Dispose()
                Remove-Item Env:BILIMOMR_RELEASE_KEYSTORE, Env:BILIMOMR_RELEASE_ALIAS, Env:BILIMOMR_RELEASE_PASSWORD -ErrorAction SilentlyContinue
                $env:GRADLE_OPTS = $previousGradleOpts
            }
        }
    }
    exit $LASTEXITCODE
} finally {
    Pop-Location
}
