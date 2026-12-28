# Installs the Trail command line on 64-bit Windows for the current user.
#   irm https://gettrail.dev/install.ps1 | iex
#
# TRAIL_VERSION=X.Y.Z selects a release. TRAIL_NO_MODIFY_PATH=1 leaves the user PATH alone.
# Set TRAIL_ARCHIVE_SHA256 to the expected ZIP hash from a trusted source for an additional check.
# A Desktop installer can request the same runtime with -Component Desktop -Version X.Y.Z.
# -Remove releases just that component's claim. -KeepCLI retains the command after Desktop.
# Keep parameters and helpers out of the caller's session, including when read from a pipe.
& {
    param(
        [ValidateSet('CLI', 'Desktop')][string]$Component = 'CLI',
        [string]$Version = $env:TRAIL_VERSION,
        [switch]$Remove,
        [switch]$KeepCLI
    )
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if ($env:OS -ne 'Windows_NT' -or ![Environment]::Is64BitOperatingSystem) { throw 'Trail requires 64-bit Windows.' }
    if ($KeepCLI -and !($Remove -and $Component -eq 'Desktop')) { throw 'Use -KeepCLI with -Component Desktop -Remove.' }
    $requested = $Version -replace '^v'
    $number = '(?:0|[1-9][0-9]*)'
    $semver = "$number\.$number\.$number"
    function Test-TrailVersion($Text) {
        if ($Text -isnot [string] -or $Text -cnotmatch "\A$semver\z") { return $false }
        foreach ($part in $Text.Split('.')) {
            if ($null -eq ($part -as [uint64])) { return $false }
        }
        return $true
    }
    if (!$Remove -and ($Version -or $Component -eq 'Desktop') -and !(Test-TrailVersion $requested)) {
        throw 'Choose a Trail version in the form X.Y.Z.'
    }
    $pin = $env:TRAIL_ARCHIVE_SHA256
    if (!$Remove -and $null -ne $pin -and $pin -notmatch '\A[0-9a-f]{64}\z') { throw 'TRAIL_ARCHIVE_SHA256 must have 64 hexadecimal digits.' }

    function Assert-TrailPath($Path) {
        if (([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Trail cannot install through a link at $Path."
        }
    }

    function Read-TrailInstallation($Folder) {
        if (![IO.Directory]::Exists($Folder)) { return }
        Assert-TrailPath $Folder
        $file = "$Folder\installation.json"
        if (![IO.File]::Exists($file)) { throw "$Folder already exists. Move or rename it and run the installer again." }
        Assert-TrailPath $file
        if ([IO.FileInfo]::new($file).Length -gt 16384) { throw 'The Trail installation record is too large.' }
        # ConvertFrom-Json can collapse duplicate keys or accept a single-object array.
        # This schema has only simple scalar fields, with no paths or escaped strings.
        $text = [IO.File]::ReadAllText($file)
        $fields = 'schemaVersion','source','version','active','archiveSha256','cliRequested','desktopRequested','pathAdded','previous'
        $seen = @{}
        if ($text -cnotmatch '\A\s*\{[^{}\[\]\\]*\}\s*\z') { throw "Trail cannot recognize the installation at $Folder." }
        foreach ($member in $text.Trim().TrimStart('{').TrimEnd('}').Split(',')) {
            if (!($member -cmatch '\A\s*"([A-Za-z0-9]+)"\s*:\s*(?:"[A-Za-z0-9.]+"|1|true|false|null)\s*\z') -or
                $Matches[1] -cnotin $fields -or $seen.ContainsKey($Matches[1])) {
                throw "Trail cannot recognize the installation at $Folder."
            }
            $seen[$Matches[1]] = $true
        }
        $receipt = $text | ConvertFrom-Json
        $generation = '\A[0-9a-f]{32}\z'
        if (($receipt.schemaVersion -isnot [int] -and $receipt.schemaVersion -isnot [long]) -or $receipt.schemaVersion -ne 1 -or
            $receipt.source -isnot [string] -or $receipt.source -cne 'native' -or
            $receipt.active -isnot [string] -or $receipt.active -cnotmatch $generation -or
            ($null -ne $receipt.previous -and ($receipt.previous -isnot [string] -or
                $receipt.previous -cnotmatch $generation -or $receipt.previous -ceq $receipt.active)) -or
            !(Test-TrailVersion $receipt.version) -or
            $receipt.archiveSha256 -isnot [string] -or $receipt.archiveSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
            $receipt.cliRequested -isnot [bool] -or $receipt.desktopRequested -isnot [bool] -or
            $receipt.pathAdded -isnot [bool]) { throw "Trail cannot recognize the installation at $Folder." }
        Assert-TrailPath "$Folder\versions"
        Assert-TrailPath "$Folder\versions\$($receipt.active)"
        return $receipt
    }

    # Resolve latest once. Never follow a redirect until its scheme has been checked.
    function Get-TrailDownload([Uri]$Address, [string]$Destination) {
        if ($Address.IsFile -and !$Address.IsUnc -and $Address.OriginalString.StartsWith('file:///')) {
            [IO.File]::Copy($Address.LocalPath, $Destination)
            return
        }
        foreach ($hop in 0..8) {
            if ($Address.Scheme -ne 'https') { throw 'Use HTTPS for Trail downloads.' }
            if (!$Destination -and $Address.AbsolutePath -cmatch "/tag/v($semver)\z") {
                return $Matches[1]
            }
            $request = [Net.HttpWebRequest]::Create($Address)
            $request.AllowAutoRedirect = $false
            $request.UserAgent = 'Trail Installer'
            $response = $request.GetResponse()
            try {
                if ([int]$response.StatusCode -in 301,302,303,307,308) {
                    $Address = [Uri]::new($Address, $response.Headers['Location'])
                    continue
                }
                if (!$Destination -or [int]$response.StatusCode -ne 200) { throw "Could not download Trail from $($Address.Host)." }
                $stream = [IO.File]::Create($Destination)
                try { $response.GetResponseStream().CopyTo($stream) } finally { $stream.Dispose() }
                return
            } finally { $response.Dispose() }
        }
        throw 'Too many redirects while downloading Trail.'
    }

    function Assert-TrailExecutable($Path) {
        $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
        try {
            if ($reader.BaseStream.Length -ge 64 -and $reader.ReadUInt16() -eq 0x5A4D) {
                $reader.BaseStream.Position = 60
                $offset = $reader.ReadUInt32()
                if ($offset -ge 64 -and $offset -le ($reader.BaseStream.Length - 26)) {
                    $reader.BaseStream.Position = $offset
                    if ($reader.ReadUInt32() -eq 0x4550 -and $reader.ReadUInt16() -eq 0x8664) {
                        $reader.BaseStream.Position = $offset + 24
                        if ($reader.ReadUInt16() -eq 0x20B) { return }
                    }
                }
            }
            throw "Expected a Windows x86_64 executable at $Path."
        } finally { $reader.Dispose() }
    }

    function Get-TrailVersion($Command, $Work) {
        $start = [Diagnostics.ProcessStartInfo]::new($Command, '--version')
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.WorkingDirectory = $Work
        $start.EnvironmentVariables['TRAIL_HOME'] = "$Work\home"
        $start.EnvironmentVariables['TRAIL_COMMAND_LINK_DIR'] = "$Work\bin"
        $process = [Diagnostics.Process]::Start($start)
        try {
            $reported = $process.StandardOutput.ReadToEnd().TrimEnd()
            $process.WaitForExit()
            if ($process.ExitCode -eq 0 -and $reported -cmatch "\Atrail ($semver)(?: \(.*\))?\z") { return $Matches[1] }
            throw 'Could not run the installed Trail command on this system.'
        } finally { $process.Dispose() }
    }

    function Assert-TrailUpgrade($Target, $Installed) {
        if (!(Test-TrailVersion $Target)) { throw 'The release has an invalid Trail version.' }
        if (!$Installed) { return }
        $candidate = [uint64[]]$Target.Split('.')
        $current = [uint64[]]$Installed.version.Split('.')
        foreach ($index in 0..2) {
            if ($candidate[$index] -gt $current[$index]) { return }
            if ($candidate[$index] -eq $current[$index]) { continue }
            if ($Component -eq 'Desktop' -or $Installed.desktopRequested) {
                throw 'The shared runtime is newer. Choose a matching release of Trail Desktop.'
            }
            if (!$Version) { throw "Trail $($Installed.version) is newer. Choose -Version $Target to downgrade." }
            return
        }
    }

    function Get-TrailPackage($Work, $Requested, $Installed) {
        $releases = if ($env:TRAIL_RELEASES_URL) { $env:TRAIL_RELEASES_URL.TrimEnd('/') } else { 'https://github.com/ailtonvivaz/trail/releases' }
        $archive = 'trail-windows-x86_64.zip'
        $tls = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol = $tls -bor [Net.SecurityProtocolType]::Tls12
            if (!$Requested -and !$releases.StartsWith('file:///')) { $Requested = Get-TrailDownload "$releases/latest" }
            if ($Requested) { Assert-TrailUpgrade $Requested $Installed }
            $source = if ($Requested) { "$releases/download/v$Requested" } else { "$releases/latest/download" }
            foreach ($name in $archive, "$archive.sha256") { Get-TrailDownload "$source/$name" "$Work\$name" }
        } finally { [Net.ServicePointManager]::SecurityProtocol = $tls }
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath "$Work\$archive").Hash.ToLowerInvariant()
        if ($pin -and $hash -ne $pin) { throw 'The package does not match TRAIL_ARCHIVE_SHA256.' }
        if ([IO.File]::ReadAllText("$Work\$archive.sha256").TrimEnd() -cne "$hash  $archive") {
            throw 'Checksum verification failed. Nothing was installed. Download Trail again.'
        }

        # Extract only the release files. No entry can provide its own destination path.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead("$Work\$archive")
        try {
            $folder = "$Work\package"
            [IO.Directory]::CreateDirectory("$folder\runners\android\Artifacts") | Out-Null
            foreach ($name in $packageFiles) {
                $item = $zip.GetEntry("trail-windows-x86_64/$name")
                if (!$item -or !$item.Length) { throw "The Trail package is missing $name." }
                [IO.Compression.ZipFileExtensions]::ExtractToFile($item, "$folder\$name")
                if ($name.EndsWith('.exe')) { Assert-TrailExecutable "$folder\$name" }
            }
        } finally { $zip.Dispose() }
        $runner = "$folder\runners\android\Artifacts\trail-runner-android"
        $manifest = [IO.File]::ReadAllText("$runner.manifest.json") | ConvertFrom-Json
        if (($manifest.formatVersion -isnot [int] -and $manifest.formatVersion -isnot [long]) -or $manifest.formatVersion -ne 1 -or
            $manifest.apk -isnot [string] -or $manifest.apk -cne 'trail-runner-android.apk' -or $manifest.apkSHA256 -isnot [string] -or
            $manifest.apkSHA256 -ne (Get-FileHash -Algorithm SHA256 -LiteralPath "$runner.apk").Hash) {
            throw 'The Android Runner does not match its manifest.'
        }
        $actual = Get-TrailVersion "$folder\trail.exe" $Work
        if ($Requested -and $actual -ne $Requested) { throw "The package does not contain Trail $Requested." }
        if (!$Requested) { Assert-TrailUpgrade $actual $Installed }
        return @{ version = $actual; archiveSha256 = $hash }
    }

    function Test-TrailSameFile($Left, $Right) {
        if (![IO.File]::Exists($Left) -or ![IO.File]::Exists($Right)) { return $false }
        Assert-TrailPath $Left
        Assert-TrailPath $Right
        return (Get-FileHash -Algorithm SHA256 -LiteralPath $Left).Hash -eq (Get-FileHash -Algorithm SHA256 -LiteralPath $Right).Hash
    }

    # Append only. Preserve expansions, ordering, duplicate user entries and the registry value type.
    function Edit-TrailPath([string]$Path, $Folder, $Add) {
        $entries = [Collections.Generic.List[string]]::new()
        foreach ($entry in ($Path -split ';')) {
            if ($Add -and [Environment]::ExpandEnvironmentVariables($entry.Trim().Trim('"')).TrimEnd('\') -eq $Folder) {
                return $Path
            }
            $entries.Add($entry)
        }
        if (!$Add) {
            [void]$entries.Remove($Folder)
            return $entries -join ';'
        }
        if ($Path) { return "$Path;$Folder" }
        return $Folder
    }

    $packageFiles = @(
        'trail.exe', 'traild.exe', 'trail-launcher.exe', 'LICENSE', 'NOTICE',
        'THIRD_PARTY_LICENSES.txt', 'TRAIL-RUST-LICENSES.txt',
        'runners/android/Artifacts/trail-runner-android.apk',
        'runners/android/Artifacts/trail-runner-android.manifest.json'
    )
    if ($env:LOCALAPPDATA -notmatch '\A[A-Za-z]:[\\/]' -or $env:LOCALAPPDATA.Contains(';')) {
        throw 'LOCALAPPDATA must be a local folder that can be added to PATH.'
    }
    $parent = Join-Path $env:LOCALAPPDATA 'Programs'
    $library = "$parent\Trail"
    $launcher = "$library\trail.exe"
    $selector = "$library\installation.json"
    $work = "$parent\trail-install-$([Guid]::NewGuid().ToString('N'))"
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    Assert-TrailPath $parent
    $lockFile = "$parent\.trail-install.lock"
    if ([IO.File]::Exists($lockFile)) { Assert-TrailPath $lockFile }
    try { $lock = [IO.File]::Open($lockFile, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw "Cannot lock the Trail installation. Check for another installer. $_" }

    $key = $null
    $keepWork = $false
    try {
        $old = Read-TrailInstallation $library
        if ($Remove -and !$old) { return }
        $cli = $old -and $old.cliRequested
        $desktop = $old -and $old.desktopRequested
        if ($Component -eq 'CLI') { $cli = !$Remove } else { $desktop = !$Remove }
        if ($KeepCLI) { $cli = $true }

        [IO.Directory]::CreateDirectory($work) | Out-Null
        $root = if ($old) { $library } else { "$work\root" }
        $replaceLauncher = $false
        $restoreLauncher = $old -and !$Remove -and ![IO.File]::Exists($launcher)
        if ($old) {
            $current = "$root\versions\$($old.active)"
            # The previous launcher can still be present if an upgrade stopped after the selector swap.
            if (!$restoreLauncher -and !(Test-TrailSameFile $launcher "$current\trail-launcher.exe")) {
                if (!$old.previous) { throw "Cannot verify $launcher. No files were replaced." }
                $previous = "$root\versions\$($old.previous)"
                Assert-TrailPath $previous
                if (!(Test-TrailSameFile $launcher "$previous\trail-launcher.exe")) {
                    throw "Cannot verify $launcher. No files were replaced."
                }
            }
        }
        $next = [ordered]@{
            schemaVersion = 1; source = 'native'; active = $null; previous = $null
            version = $null; archiveSha256 = $null
            cliRequested = $cli; desktopRequested = $desktop; pathAdded = $false
        }
        if ($old) {
            foreach ($field in 'active', 'previous', 'version', 'archiveSha256', 'pathAdded') { $next[$field] = $old.$field }
        }
        if (!$Remove) {
            Write-Host 'Downloading Trail...'
            $package = Get-TrailPackage $work $requested $old
            $reuse = $old -and $package.archiveSha256 -ceq $old.archiveSha256
            if ($reuse) {
                foreach ($name in $packageFiles) {
                    if (!(Test-TrailSameFile "$current\$name" "$work\package\$name")) { $reuse = $false; break }
                }
            }
            $next.version = $package.version
            $next.archiveSha256 = $package.archiveSha256
            if (!$reuse) {
                $next.previous = $next.active
                $next.active = [Guid]::NewGuid().ToString('N')
                [IO.Directory]::CreateDirectory("$root\versions") | Out-Null
                [IO.Directory]::Move("$work\package", "$root\versions\$($next.active)")
            }
            $candidate = "$root\versions\$($next.active)\trail-launcher.exe"
            $replaceLauncher = $old -and !(Test-TrailSameFile $launcher $candidate)
        }

        $sessionPath = $env:Path
        $changePath = $false
        $conflict = $false
        if ($Component -eq 'CLI' -or $KeepCLI) {
            $found = $ExecutionContext.SessionState.InvokeCommand.GetCommand('trail', 'Application')
            $conflict = $cli -and $found -and $found.Path -ne $launcher
            if ($conflict) {
                Write-Warning "Another command is on PATH at $($found.Path). Run $launcher to use this installation."
            } elseif ($cli -or $next.pathAdded) {
                $sessionPath = Edit-TrailPath $env:Path $library $cli
                if (!$env:TRAIL_NO_MODIFY_PATH) {
                    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
                    $before = $key.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
                    $kind = if ($null -eq $before) { 'ExpandString' } else { $key.GetValueKind('Path') }
                    $after = Edit-TrailPath $before $library $cli
                    $changePath = $after -cne [string]$before
                    if ($changePath -or !$cli) { $next.pathAdded = $cli }
                }
            }
        }

        # The selector is the only mutable reference to a complete version. Never update a running
        # program's folder in place. Old daemons still need their original files after the switch.
        $bytes = [Text.Encoding]::UTF8.GetBytes(($next | ConvertTo-Json -Compress))
        $stream = [IO.File]::Create("$work\next.json")
        try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
        $activated = $false
        $launcherChanged = $false
        try {
            if ($old) {
                [IO.File]::Replace("$work\next.json", $selector, "$work\old.json")
                $activated = $true
                if ($replaceLauncher) {
                    [IO.File]::Copy($candidate, "$work\new.exe")
                    if ($restoreLauncher) { [IO.File]::Move("$work\new.exe", $launcher) }
                    else { [IO.File]::Replace("$work\new.exe", $launcher, "$work\old.exe") }
                    $launcherChanged = $true
                }
            } else {
                [IO.File]::Copy($candidate, "$root\trail.exe")
                [IO.File]::Move("$work\next.json", "$root\installation.json")
                [IO.Directory]::Move($root, $library)
                $activated = $true
            }
            if (!$Remove -and (Get-TrailVersion $launcher $work) -cne $next.version) {
                throw 'The newly installed command does not match the selected version.'
            }
            if ($changePath) {
                if ($key.GetValue('Path', $null, 'DoNotExpandEnvironmentNames') -cne $before) {
                    throw 'Your PATH changed during installation. Try again.'
                }
                Write-Host 'Updating your user PATH.'
                if ($after) { $key.SetValue('Path', $after, $kind) } else { $key.DeleteValue('Path') }
            }
        } catch {
            $failure = $_
            $keepWork = $true
            if ($launcherChanged) {
                if ($restoreLauncher) { [IO.File]::Move($launcher, "$work\failed.exe") }
                else { [IO.File]::Replace("$work\old.exe", $launcher, "$work\failed.exe") }
            }
            if ($activated) {
                if ($old) { [IO.File]::Replace("$work\old.json", $selector, "$work\failed.json") }
                else { [IO.Directory]::Move($library, $root) }
            }
            $keepWork = $false
            throw $failure
        }
        $env:Path = $sessionPath
        if ($changePath) {
            # Notify open programs without expanding the stored PATH.
            try { [Environment]::SetEnvironmentVariable('TRAIL_INSTALL_' + [Guid]::NewGuid().ToString('N'), $null, 'User') }
            catch { Write-Warning "Could not notify other programs of the PATH change. $_" }
        }
        if (!$cli -and !$desktop) {
            Write-Host "Trail is inactive. Your data and runtime files remain on disk. Run the installer again to reactivate Trail."
        } elseif ($Remove) {
            Write-Host "Removed the $Component dependency. The shared Trail runtime is still installed."
        } else {
            Write-Host "Installed Trail $($next.version)"
            if ($cli -and !$conflict) { Write-Host 'Run trail doctor to check your setup.' }
        }
    } finally {
        if ($key) { $key.Dispose() }
        if ($keepWork) { Write-Warning "Trail could not finish recovery. Keep the previous files in $work." }
        elseif ([IO.Directory]::Exists($work)) {
            try { Remove-Item -LiteralPath $work -Recurse -Force }
            catch { Write-Warning "Could not remove $work. $_" }
        }
        $lock.Dispose()
    }
} @args
