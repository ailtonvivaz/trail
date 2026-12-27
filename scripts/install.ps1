# Installs the Trail command line on Windows, for this user only:
#
#   irm https://github.com/ailtonvivaz/trail/releases/latest/download/install.ps1 | iex
#
# $env:TRAIL_VERSION = "X.Y.Z" installs that version instead of the latest.
# The program goes to %LOCALAPPDATA%\Programs\Trail, which joins the user's PATH. No administrator.

# Everything is inside a function called on the last line: a download cut in half runs nothing.
function Install-Trail {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if ($env:OS -ne 'Windows_NT') { throw 'This installer is for Windows.' }
    # Windows on ARM runs this package too.
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Trail requires 64-bit Windows.' }

    $releases = if ($env:TRAIL_RELEASES_URL) { $env:TRAIL_RELEASES_URL } else { 'https://github.com/ailtonvivaz/trail/releases' }
    $source = if ($env:TRAIL_VERSION) { "$releases/download/v$($env:TRAIL_VERSION -replace '^v')" } else { "$releases/latest/download" }
    $archive = 'trail-windows-x86_64.zip'
    $library = Join-Path $env:LOCALAPPDATA 'Programs\Trail'
    $work = Join-Path ([IO.Path]::GetTempPath()) "trail-install-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory $work | Out-Null
    try {
        Write-Host 'Downloading Trail...'
        foreach ($name in $archive, "$archive.sha256") {
            Get-TrailFile "$source/$name" (Join-Path $work $name)
        }
        $expected = ((Get-Content -Raw (Join-Path $work "$archive.sha256")) -split '\s+')[0]
        $actual = (Get-FileHash -Algorithm SHA256 (Join-Path $work $archive)).Hash
        if ($actual -ne $expected) { throw 'Checksum verification failed. Nothing was installed. Download Trail again.' }

        Expand-Archive (Join-Path $work $archive) (Join-Path $work 'new')
        $new = (Get-ChildItem -Directory (Join-Path $work 'new') | Select-Object -First 1).FullName
        $version = & (Join-Path $new 'trail.exe') --version
        if ($LASTEXITCODE -ne 0) { throw 'Could not run Trail on this system. Nothing was installed.' }

        New-Item -ItemType Directory -Force $library | Out-Null
        # Windows lets a running program be renamed but not replaced. Its old file goes at the next install.
        Get-ChildItem $library -Filter '*.old' | Remove-Item -Force -ErrorAction SilentlyContinue
        $moved = @()
        try {
            foreach ($name in 'trail.exe', 'traild.exe') {
                $current = Join-Path $library $name
                if (Test-Path $current) {
                    $old = "$current.$([Guid]::NewGuid().ToString('N')).old"
                    Move-Item $current $old
                    $moved += , @($old, $current)
                }
            }
            Copy-Item (Join-Path $new '*') $library -Recurse -Force
        } catch {
            foreach ($pair in $moved) { Move-Item $pair[0] $pair[1] -Force }
            throw
        }
        Get-ChildItem $library -Filter '*.old' | Remove-Item -Force -ErrorAction SilentlyContinue

        Add-TrailToPath $library
        $short = $version -replace ' \(.*'
        Write-Host "Installed $short"
        Write-Host 'Run trail doctor to check your setup.'
    } finally {
        Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
    }
}

function Get-TrailFile($Address, $Destination) {
    $uri = [Uri]$Address
    if ($uri.IsFile) {
        # A folder on this computer, to try a package before it is published.
        Copy-Item $uri.LocalPath $Destination
        return
    }
    if ($uri.Scheme -ne 'https') { throw 'Use an HTTPS URL for TRAIL_RELEASES_URL.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    try { Invoke-WebRequest -UseBasicParsing $Address -OutFile $Destination } catch { throw "Could not download ${Address}: $_" }
}

function Add-TrailToPath($Folder) {
    if (($env:Path -split ';') -notcontains $Folder) { $env:Path = "$Folder;$env:Path" }
    if ($env:TRAIL_NO_MODIFY_PATH) { return }
    # Read and written as it is stored: entries such as %USERPROFILE%\bin stay that way.
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try {
        $path = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
        if (($path -split ';') -contains $Folder) { return }
        $key.SetValue('Path', (@($Folder) + @($path -split ';' | Where-Object { $_ }) -join ';'), 'ExpandString')
    } finally {
        $key.Close()
    }
    # Setting any variable through .NET tells the open programs that the environment changed.
    [Environment]::SetEnvironmentVariable('TRAIL_INSTALL_NOTICE', $null, 'User')
}

Install-Trail
