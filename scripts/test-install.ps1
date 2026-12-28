# Exercises the published ZIP with Windows PowerShell 5.1. Nothing is installed in the real profile.
param([Parameter(Mandatory)][string]$Packages)
$ErrorActionPreference = 'Stop'
$original = [IO.File]::ReadAllText("$PSScriptRoot\install.ps1")
$version = [IO.File]::ReadAllText("$PSScriptRoot\..\VERSION").Trim()
$id = [Guid]::NewGuid().ToString('N')
$temporary = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$test = Join-Path $temporary "trail-test-$id"
$profileRoot = "$test\Test $([char]0x00E9) [1]"
$library = "$profileRoot\Programs\Trail"
$launcher = "$library\trail.exe"
$agent = "$test\agent"
$registration = "[mcp_servers.trail]`ncommand = $(ConvertTo-Json -InputObject $launcher -Compress)`nargs = [`"mcp`"]`n"
$selector = "$library\installation.json"
$archive = 'trail-windows-x86_64.zip'
$latest = "$test\releases\latest\download"
$pinned = "$test\releases\download\v$version"
$environment = @{}
foreach ($name in 'LOCALAPPDATA','Path','TRAIL_VERSION','TRAIL_HOME','TRAIL_RELEASES_URL','TRAIL_NO_MODIFY_PATH',
    'TRAIL_ARCHIVE_SHA256','TRAIL_COMMAND_LINK_DIR') {
    $environment[$name] = [Environment]::GetEnvironmentVariable($name)
}

function Assert-Equal($Actual, $Expected, $Reason) {
    if ($Actual -cne $Expected) { throw "$Reason. Expected '$Expected', got '$Actual'." }
}

function Assert-Refused($Message, [scriptblock]$Action) {
    try { & $Action } catch {
        if ($_.Exception.Message -notlike $Message) { throw }
        return
    }
    throw "Expected failure matching '$Message'."
}

function Read-Receipt {
    $receipt = [IO.File]::ReadAllText($selector) | ConvertFrom-Json
    Assert-Equal $receipt.schemaVersion 1 'Receipt schema'
    Assert-Equal $receipt.source 'native' 'Installation source'
    Assert-Equal $receipt.version $version 'Installed version'
    if ($receipt.active -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Invalid active version ID' }
    return $receipt
}

# Capture both streams separately, including nonzero exits. The launcher must forward just
# the child's stdout to its caller, including UTF-8 paths in JSON responses.
function Invoke-TestCommand($Arguments, $Command = $launcher) {
    $start = [Diagnostics.ProcessStartInfo]::new($Command, $Arguments)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    # Use the native location under this test's LOCALAPPDATA. The isolated link override
    # would cause a release binary to look for a developer-owned symlink instead.
    [void]$start.EnvironmentVariables.Remove('TRAIL_COMMAND_LINK_DIR')
    $start.EnvironmentVariables['USERPROFILE'] = $profileRoot
    $start.EnvironmentVariables['CODEX_HOME'] = $agent
    $start.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = "$test\claude"
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stderr = $process.StandardError.ReadToEndAsync()
        $stdout = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        return @{ code = $process.ExitCode; stdout = $stdout; stderr = $stderr.Result }
    } finally { $process.Dispose() }
}

function Assert-Inventory($First) {
    $result = Invoke-TestCommand 'cli status --json'
    Assert-Equal $result.code 0 'Status through the launcher'
    if ($result.stdout -cnotmatch '\A\{[^\r\n]+\}\r?\n\z') { throw 'Unexpected stdout around the status JSON' }
    $status = $result.stdout | ConvertFrom-Json
    Assert-Equal $status.command 'cli.status' 'Did not forward the CLI arguments'
    Assert-Equal $status.status 'success' 'Status failed'
    Assert-Equal $status.data.state 'points_here' 'The launcher must select the active package'
    Assert-Equal $status.data.location $launcher 'Native command location'
    $current = @($status.data.inventory.installations | Where-Object { $_.current })
    Assert-Equal $current.Count 1 'Expected one current installation'
    $receipt = Read-Receipt
    $entry = $current[0]
    Assert-Equal $entry.source 'native' 'Inventory source'
    Assert-Equal $entry.version $version 'Inventory version'
    Assert-Equal $entry.cliRequested $receipt.cliRequested 'Inventory CLI request'
    Assert-Equal $entry.desktopRequested $receipt.desktopRequested 'Inventory Desktop request'
    Assert-Equal $entry.pathAdded $receipt.pathAdded 'Inventory PATH ownership'
    Assert-Equal $entry.firstOnPath $First 'Inventory PATH precedence'
    if ($entry.launcher -ne $launcher -or $entry.command -ne "$library\versions\$($receipt.active)\trail.exe") {
        throw 'Inventory does not distinguish the stable command from the active version'
    }
}

function Assert-Owners($CLI, $Desktop) {
    $receipt = Read-Receipt
    Assert-Equal $receipt.cliRequested $CLI 'CLI ownership'
    Assert-Equal $receipt.desktopRequested $Desktop 'Desktop ownership'
    $result = Invoke-TestCommand '--version'
    if (!$CLI -and !$Desktop) {
        if (!$result.code -or $result.stderr -notlike '*No Trail components are installed*') {
            throw 'An inactive installation did not refuse the command'
        }
        Assert-Equal $result.stdout '' 'Diagnostic leaked to stdout'
    } else {
        Assert-Equal $result.code 0 'Launcher exit code'
        Assert-Equal ($result.stdout.TrimEnd() -replace ' \(.*') "trail $version" 'Version through the original command'
        $agents = Invoke-TestCommand 'integrations status'
        Assert-Equal $agents.code 0 'Agent status through the original command'
        if (!$agents.stdout.Contains("registered to $launcher") -or $agents.stdout.Contains('connect points it here')) {
            throw "The existing MCP registration no longer selects this Trail. $($agents.stdout)"
        }
    }
    Assert-Equal ([IO.File]::ReadAllText("$agent\config.toml")) $registration 'Rewrote the MCP registration'
}

function Edit-TestArchive($Name, $Append) {
    $zip = [IO.Compression.ZipFile]::Open("$latest\$archive", 'Update')
    try {
        $stream = $zip.GetEntry("trail-windows-x86_64/$Name").Open()
        try {
            if ($Append) { $stream.Position = $stream.Length }
            $stream.WriteByte(10)
        } finally { $stream.Dispose() }
    } finally { $zip.Dispose() }
    $hash = (Get-FileHash -LiteralPath "$latest\$archive" -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText("$latest\$archive.sha256", "$hash  $archive")
    return $hash
}

# Use a disposable registry key for the user PATH. The first piped install runs the original
# script with permanent PATH changes disabled, exactly as downloaded.
$subkey = "Software\TrailInstallerTest-$id"
$isolated = $original.Replace("OpenSubKey('Environment',", "OpenSubKey('$subkey',")
if ($isolated -ceq $original) { throw 'The test could not isolate the user PATH.' }
$install = [scriptblock]::Create($isolated)
$before = '%USERPROFILE%\bin;C:\Example\bin;C:\Example\bin'
$key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($subkey)
function Get-TestPath { $key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') }

try {
    $key.SetValue('Path', $before, 'ExpandString')
    $env:LOCALAPPDATA = $profileRoot
    $env:Path = "$env:SystemRoot\System32;$env:SystemRoot;$PSHOME"
    $env:TRAIL_HOME = "$test\home"
    $env:TRAIL_COMMAND_LINK_DIR = "$test\bin"
    [IO.Directory]::CreateDirectory($agent) | Out-Null
    [IO.File]::WriteAllText("$agent\config.toml", $registration)
    [IO.Directory]::CreateDirectory($env:TRAIL_HOME) | Out-Null
    [IO.File]::WriteAllText("$env:TRAIL_HOME\sample.txt", 'Keep my data')
    $env:TRAIL_ARCHIVE_SHA256 = $null
    $env:TRAIL_RELEASES_URL = ([Uri]"$test\releases").AbsoluteUri
    $env:TRAIL_VERSION = $null
    $env:TRAIL_NO_MODIFY_PATH = '1'
    foreach ($folder in $latest, $pinned) {
        [IO.Directory]::CreateDirectory($folder) | Out-Null
        foreach ($name in $archive, "$archive.sha256") {
            [IO.File]::Copy((Resolve-Path -LiteralPath "$Packages\$name").Path, "$folder\$name")
        }
    }

    # Even an executable with the right name does not make an unmanaged folder ours.
    [IO.Directory]::CreateDirectory($library) | Out-Null
    [IO.File]::WriteAllText($launcher, 'Other command')
    Assert-Refused '*already exists*' { & $install }
    Assert-Equal ([IO.File]::ReadAllText($launcher)) 'Other command' 'Replaced an unrelated executable'
    [IO.Directory]::Move($library, "$test\other")

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    & {
        $Component = 'Desktop'
        $Version = 'unrelated'
        $Remove = $true
        $KeepCLI = $true
        $original | Invoke-Expression
        Assert-Equal $Component 'Desktop' 'Replaced Component in the caller'
        Assert-Equal $Version 'unrelated' 'Replaced Version in the caller'
        Assert-Equal $Remove $true 'Replaced Remove in the caller'
        Assert-Equal $KeepCLI $true 'Replaced KeepCLI in the caller'
    }
    Assert-Equal ([Environment]::GetEnvironmentVariable('Path', 'User')) $userPath 'Changed the real user PATH'
    Assert-Equal (Get-Command trail.exe).Source $launcher 'Session PATH'
    Assert-Equal (Read-Receipt).pathAdded $false 'Claimed a permanent PATH entry'
    Assert-Owners $true $false
    Assert-Inventory $true
    $first = (Read-Receipt).active
    $invalid = Invoke-TestCommand '--no-such-trail-flag'
    $direct = Invoke-TestCommand '--no-such-trail-flag' "$library\versions\$first\trail.exe"
    if (!$invalid.code) { throw 'The launcher swallowed the CLI error' }
    Assert-Equal $invalid.code $direct.code 'Invalid argument exit code'
    Assert-Equal $invalid.stdout $direct.stdout 'Extra launcher output'
    $env:TRAIL_NO_MODIFY_PATH = $null
    $env:TRAIL_VERSION = "v$version"
    $env:TRAIL_ARCHIVE_SHA256 = (Get-FileHash -LiteralPath "$pinned\$archive" -Algorithm SHA256).Hash
    & $install
    Assert-Equal (Read-Receipt).active $first 'Reinstalled an identical package'
    Assert-Equal (Get-TestPath) "$before;$library" 'Did not preserve the existing PATH'
    Assert-Equal (Read-Receipt).pathAdded $true 'Did not record the new PATH entry'
    $env:TRAIL_VERSION = $null
    $env:TRAIL_ARCHIVE_SHA256 = $null

    & $install -Component Desktop -Version $version
    Assert-Owners $true $true
    Assert-Inventory $true
    & $install -Component Desktop -Remove
    Assert-Owners $true $false
    Assert-Equal (Get-TestPath) "$before;$library" 'Lost the original PATH'
    & $install -Remove
    Assert-Owners $false $false
    Assert-Equal (Get-TestPath) $before 'Did not restore the original PATH'

    # Start from a second, empty installation, this time with Desktop before CLI.
    [IO.Directory]::Move($library, "$test\inactive")
    & $install -Component Desktop -Version $version
    Assert-Owners $false $true
    Assert-Inventory $false
    $first = (Read-Receipt).active
    Assert-Equal (Get-TestPath) $before 'Desktop took over the command'
    & $install
    Assert-Owners $true $true
    & $install -Remove
    Assert-Owners $false $true
    & $install -Component Desktop -Remove -KeepCLI
    Assert-Owners $true $false
    Assert-Equal (Get-TestPath) "$before;$library" 'KeepCLI did not restore the command'

    $saved = [IO.File]::ReadAllText($selector)
    [IO.File]::Move($launcher, "$test\missing.exe")
    [IO.File]::WriteAllText($launcher, 'Replaced by another program')
    Assert-Refused 'Cannot verify*' { & $install }
    Assert-Equal ([IO.File]::ReadAllText($launcher)) 'Replaced by another program' 'Overwrote a foreign launcher'
    [IO.File]::Move($launcher, "$test\unknown.exe")
    & $install
    Assert-Owners $true $false
    Assert-Equal (Read-Receipt).active $first 'Repair changed the active version'
    $lock = [IO.File]::Open("$profileRoot\Programs\.trail-install.lock", 'Open', 'ReadWrite', 'None')
    try { Assert-Refused 'Cannot lock*' { & $install -Remove } } finally { $lock.Dispose() }
    Assert-Equal ([IO.File]::ReadAllText($selector)) $saved 'Concurrent install changed the selector'

    # A denied registry write happens after the receipt swap. Undo the entire ownership change.
    $readOnly = $isolated.Replace("OpenSubKey('$subkey', `$true)", "OpenSubKey('$subkey', `$false)")
    if ($readOnly -ceq $isolated) { throw 'The test could not lock the user PATH.' }
    $denied = [scriptblock]::Create($readOnly)
    Assert-Refused '*SetValue*' { & $denied -Remove }
    Assert-Equal ([IO.File]::ReadAllText($selector)) $saved 'Failed activation lost the previous receipt'
    Assert-Equal (Get-TestPath) "$before;$library" 'Failed activation changed PATH'

    Assert-Refused '*X.Y.Z*' { & $install -Version '01.2.3' }
    Assert-Refused '*X.Y.Z*' { & $install -Version '18446744073709551616.0.0' }
    Assert-Refused '*X.Y.Z*' { & $install -Component Desktop }
    $releases = $env:TRAIL_RELEASES_URL
    $env:TRAIL_RELEASES_URL = 'http://example.com/releases'
    try { Assert-Refused '*Use HTTPS*' { & $install } } finally { $env:TRAIL_RELEASES_URL = $releases }
    foreach ($field in 'schemaVersion','active','version') {
        $receipt = $saved | ConvertFrom-Json
        $receipt.$field = @{ schemaVersion = '1'; active = '..\other'; version = '0.00.0' }[$field]
        [IO.File]::WriteAllText($selector, ($receipt | ConvertTo-Json))
        Assert-Refused '*cannot recognize*' { & $install }
    }
    foreach ($bad in ("[$saved]"), ($saved.Replace('{', '{"source":"native",')), ($saved.Replace('{', '{"other":true,'))) {
        [IO.File]::WriteAllText($selector, $bad)
        Assert-Refused '*cannot recognize*' { & $install }
        Assert-Equal ([IO.File]::ReadAllText($selector)) $bad 'Changed an unrecognized selector'
    }
    $receipt = $saved | ConvertFrom-Json
    $receipt.version = '9999.0.0'
    [IO.File]::WriteAllText($selector, ($receipt | ConvertTo-Json))
    Assert-Refused '*is newer*' { & $install }
    Assert-Refused '*shared runtime is newer*' { & $install -Component Desktop -Version $version }
    [IO.File]::WriteAllText($selector, $saved)
    $env:TRAIL_ARCHIVE_SHA256 = 'invalid'
    Assert-Refused '*64 hexadecimal digits*' { & $install }
    $env:TRAIL_ARCHIVE_SHA256 = ''
    if ($null -ne $env:TRAIL_ARCHIVE_SHA256) { Assert-Refused '*64 hexadecimal digits*' { & $install } }
    $env:TRAIL_ARCHIVE_SHA256 = '0' * 64
    Assert-Refused '*does not match TRAIL_ARCHIVE_SHA256*' { & $install }
    $env:TRAIL_ARCHIVE_SHA256 = $null
    [IO.File]::WriteAllText("$latest\$archive.sha256", ('0' * 64) + "  $archive")
    Assert-Refused 'Checksum verification failed*' { & $install }
    Assert-Equal ([IO.File]::ReadAllText($selector)) $saved 'Checksum failure changed the selector'
    Edit-TestArchive 'traild.exe' $false | Out-Null
    Assert-Refused '*Windows x86_64 executable*' { & $install }
    [IO.File]::Copy("$pinned\$archive", "$latest\$archive", $true)
    Edit-TestArchive 'runners/android/Artifacts/trail-runner-android.apk' $true | Out-Null
    Assert-Refused '*Android Runner*' { & $install }
    [IO.File]::Copy("$pinned\$archive", "$latest\$archive", $true)
    Assert-Equal ([IO.File]::ReadAllText($selector)) $saved 'Damaged package changed the selector'

    # Changing just the notice produces a distinct archive with the same real executable.
    $hash = Edit-TestArchive 'NOTICE' $true
    $locked = [IO.File]::Open("$library\versions\$first\NOTICE", 'Open', 'Read', 'None')
    try { & $install } finally { $locked.Dispose() }
    Assert-Owners $true $false
    $updated = Read-Receipt
    Assert-Equal $updated.previous $first 'Wrong previous generation'
    Assert-Equal $updated.archiveSha256 $hash 'Wrong active archive'
    if ($updated.active -eq $first) { throw 'Updated the running version in place' }
    Assert-Equal ([IO.File]::Exists("$library\versions\$first\traild.exe")) $true 'Removed the old daemon'

    # A PATH owned by the user must survive an install and removal.
    & $install -Remove
    $key.SetValue('Path', "$library;$before", 'ExpandString')
    & $install
    Assert-Equal (Read-Receipt).pathAdded $false 'Claimed a user entry'
    & $install -Remove
    Assert-Equal (Get-TestPath) "$library;$before" 'Removed a user entry'
    $key.SetValue('Path', $before, 'ExpandString')
    $other = "$test\other"
    $env:Path = "$other;$env:Path"
    $prior = $env:Path
    & $install
    Assert-Equal $env:Path $prior 'Reordered another installation'
    Assert-Equal (Get-TestPath) $before 'Added another command to the user PATH'
    Assert-Equal (Read-Receipt).pathAdded $false 'Claimed another command'
    Assert-Owners $true $false
    Assert-Inventory $false
    Assert-Equal ([IO.File]::ReadAllText("$env:TRAIL_HOME\sample.txt")) 'Keep my data' 'Removed user data'
    Assert-Equal ([Environment]::GetEnvironmentVariable('Path', 'User')) $userPath 'Changed the real user PATH'
} finally {
    foreach ($name in $environment.Keys) { [Environment]::SetEnvironmentVariable($name, $environment[$name]) }
    $key.Dispose()
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($subkey)
    if ([IO.Directory]::Exists($test)) { Remove-Item -LiteralPath $test -Recurse -Force }
}
