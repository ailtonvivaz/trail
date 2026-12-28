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
    $requested = $env:TRAIL_VERSION -replace '^v'
    $source = "$releases/latest/download"
    if ($env:TRAIL_VERSION) {
        if ($requested -notmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') { throw 'Use X.Y.Z for TRAIL_VERSION.' }
        $source = "$releases/download/v$requested"
    }
    $archive = 'trail-windows-x86_64.zip'
    $library = Join-Path $env:LOCALAPPDATA 'Programs\Trail'
    if ((Test-Path -LiteralPath $library) -and !(Test-Path -LiteralPath "$library\trail.exe" -PathType Leaf)) {
        throw "$library already exists. Move or rename it and run the installer again."
    }
    # Stage on the destination volume so each move is a rename.
    $parent = Split-Path $library
    $work = Join-Path $parent "trail-install-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        Write-Host 'Downloading Trail...'
        foreach ($name in $archive, "$archive.sha256") {
            Get-TrailFile "$source/$name" (Join-Path $work $name)
        }
        $expected = (Get-Content -LiteralPath "$work\$archive.sha256" -Raw).TrimEnd()
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath "$work\$archive").Hash
        if ("$actual  $archive" -ne $expected) { throw 'Checksum verification failed. Nothing was installed. Download Trail again.' }

        Expand-Archive -LiteralPath (Join-Path $work $archive) -DestinationPath "$work\new"
        $new = "$work\new\trail-windows-x86_64"
        $items = @('trail.exe', 'traild.exe', 'runners', 'LICENSE', 'NOTICE', 'THIRD_PARTY_LICENSES.txt', 'TRAIL-RUST-LICENSES.txt')
        foreach ($name in $items + 'runners\android\Artifacts') {
            if (!(Test-Path -LiteralPath "$new\$name")) { throw "The Trail package is missing $name. Download Trail again." }
        }
        $version = & "$new\trail.exe" --version
        if ($LASTEXITCODE -ne 0) { throw 'Could not run Trail on this system. Nothing was installed.' }
        $short = $version -replace ' \(.*'
        if ($requested -and $short -ne "trail $requested") { throw "The package does not contain Trail $requested." }

        if (!(Test-Path -LiteralPath $library)) {
            [IO.Directory]::Move($new, $library)
        } else {
            Update-TrailFiles $library $new $items
        }
        Add-TrailToPath $library
        Write-Host "Installed $short"
        Write-Host 'Run trail doctor to check your setup.'
    } finally {
        try { Remove-Item -LiteralPath $work -Recurse -Force }
        catch { Write-Warning "Could not remove ${work}: $_" }
    }
}

function Update-TrailFiles($Library, $New, $Items) {
    # Windows allows a running executable to be renamed. Keep its backup until the process exits.
    $backup = "$Library\.trail-backup-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $backup | Out-Null
    $saved = @()
    $installed = @()
    try {
        foreach ($name in $Items) {
            if (Test-Path -LiteralPath "$Library\$name") {
                Move-Item -LiteralPath "$Library\$name" -Destination "$backup\$name"
                $saved += $name
            }
            Move-Item -LiteralPath "$New\$name" -Destination "$Library\$name"
            $installed += $name
        }
    } catch {
        $failure = "Could not replace ${name}: $_"
        foreach ($name in $installed) { Move-Item -LiteralPath "$Library\$name" -Destination "$New\$name" }
        foreach ($name in $saved) { Move-Item -LiteralPath "$backup\$name" -Destination "$Library\$name" }
        Remove-Item -LiteralPath $backup
        throw $failure
    }
    Rename-Item -LiteralPath $backup -NewName "$(Split-Path $backup -Leaf).old"
    foreach ($old in Get-ChildItem -LiteralPath $Library -Force) {
        if ($old.Name -notmatch '^(\.trail-backup-|traild?\.exe\.)[0-9a-f]{32}\.old$') { continue }
        try { Remove-Item -LiteralPath $old.FullName -Recurse -Force }
        catch { Write-Verbose "Keeping $($old.FullName) until the next installation: $_" }
    }
}

function Get-TrailFile($Address, $Destination) {
    $uri = [Uri]$Address
    if ($uri.IsFile -and !$uri.IsUnc -and $Address.StartsWith('file:///')) {
        # A folder on this computer, to try a package before it is published.
        Copy-Item -LiteralPath $uri.LocalPath -Destination $Destination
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
        Write-Host "Adding $Folder to your user PATH."
        $updated = (@($Folder) + @($path -split ';' | Where-Object { $_ })) -join ';'
        $key.SetValue('Path', $updated, 'ExpandString')
    } finally {
        $key.Close()
    }
    # Setting any variable through .NET tells the open programs that the environment changed.
    [Environment]::SetEnvironmentVariable('TRAIL_INSTALL_' + [Guid]::NewGuid().ToString('N'), $null, 'User')
}

Install-Trail
