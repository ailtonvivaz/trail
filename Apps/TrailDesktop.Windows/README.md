# Trail Desktop for Windows

Trail Desktop is a WPF client for the local Trail daemon. The Windows x64 package
includes the .NET 10 runtime, the Trail CLI, the daemon and the Android Runner.
Keep the extracted folder together. Trail Desktop starts the daemon through the
copy of `trail.exe` beside `TrailDesktop.exe`.

## Open a scenario

Press Ctrl+O in Trail Desktop to choose a `.trail` file. In File Explorer, use
**Open with** and choose the extracted `TrailDesktop.exe`. Choose **Always** if
you want double-clicking a scenario to open it in Trail Desktop. The portable
ZIP leaves your default apps unchanged. Keep the folder in its chosen location.

Opening a file validates the scenario in a separate window. It runs only when
you choose to run it.

## Build a package

Use a Windows x64 machine with Python 3.11 or later and the .NET 10 SDK with
Windows Desktop support. Use the CLI ZIP and its matching `.zip.sha256` checksum
from the same source revision. To create those inputs, install the Rust toolchain
specified in `rust/rust-toolchain.toml`, the MSVC build tools, JDK 17 and the Android
SDK with platform 36. Configure `ANDROID_HOME` and run these PowerShell commands
from the repository root.

```powershell
Push-Location android
try {
    .\gradlew.bat :app:packageRunnerArtifact
    if ($LASTEXITCODE) { throw "Runner packaging failed" }
} finally { Pop-Location }
py -3 scripts/package-cli.py --output rust/target/package
```

If the CLI ZIP is already available, start here. Pass its path to the packaging
script. Use `--dotnet` to select an SDK outside `PATH`. The script honors the
NuGet package folders resolved by the SDK, including `NUGET_PACKAGES`.

```powershell
py -3 Apps/TrailDesktop.Windows/package.py rust/target/package/trail-windows-x86_64.zip
```

The script checks the CLI checksum and the exact archive layout from
`scripts/package-cli.py`, then verifies the Runner APK against its manifest.
It publishes `TrailDesktop.csproj` in Release mode with `-p:TrailBin` pointing at
the extracted CLI. It compares both published executables with their CLI originals,
adds the licenses and checks the ZIP entries before writing the SHA-256 checksum.

The output files are `Apps/TrailDesktop.Windows/publish/TrailDesktop-win-x64.zip`
and `TrailDesktop-win-x64.zip.sha256`. Inside the ZIP, `TrailDesktop-win-x64/`
contains the following files and directories.

```text
TrailDesktop.exe
trail.exe
traild.exe
runners/android/Artifacts/trail-runner-android.apk
runners/android/Artifacts/trail-runner-android.manifest.json
LICENSE
NOTICE
THIRD_PARTY_LICENSES.txt
TRAIL-RUST-LICENSES.txt
licenses/
```

The `licenses` directory contains the SDK license and third-party notices,
plus the license and any notices shipped by the exact NuGet runtime packs
resolved for this build, `Microsoft.NETCore.App.Runtime.win-x64` and
`Microsoft.WindowsDesktop.App.Runtime.win-x64`.

## Run the Windows regression checks

From the repository root on Windows, run the checks with the .NET 10 SDK.
They use the client assembly directly and run offline.

```powershell
dotnet run --project Tests/Windows/TrailDesktop.Tests
```

## Verify the extracted app

In a new PowerShell window, run the following from the repository root. The
temporary folder holds the extracted app and a separate `TRAIL_HOME` for the
desktop app, CLI and daemon. Keep that shell open until the check finishes.

```powershell
$zip = Resolve-Path Apps/TrailDesktop.Windows/publish/TrailDesktop-win-x64.zip
$expected = ((Get-Content -Raw "$zip.sha256") -split '\s+')[0]
if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $expected) { throw "Checksum mismatch" }
$check = Join-Path $env:TEMP ("trail-desktop-" + [guid]::NewGuid())
Expand-Archive -LiteralPath $zip -DestinationPath $check
$bundle = Join-Path $check "TrailDesktop-win-x64"
$env:TRAIL_HOME = Join-Path $check "home"
$cli = Join-Path $bundle "trail.exe"
& $cli --version
try {
    & $cli daemon start
    if ($LASTEXITCODE) { throw "Daemon startup failed" }
    & $cli daemon status
    Start-Process -FilePath (Join-Path $bundle "TrailDesktop.exe") -Wait
} finally { & $cli daemon stop }
```

Check the device list and Captures in the app. Close the app and its child
windows to let the last command stop the isolated daemon.
