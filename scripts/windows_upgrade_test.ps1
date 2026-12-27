# Only run in a fresh hosted job. No desktop image or profile leaves this machine.
param([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][int]$Build)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') {
    throw 'Only run on a disposable GitHub-hosted Windows runner'
}
$profileDir = Join-Path $env:APPDATA 'com.anxcye\anx_reader'
$testDir = Join-Path $env:RUNNER_TEMP 'anx-upgrade'
$install = Join-Path $testDir 'installed'
$portable = Join-Path $testDir 'portable'
$old = Join-Path $testDir 'stable2017.exe'
$packages = Join-Path (Resolve-Path 'windows-artifacts') "Anx-Reader-windows-$Version"

$browser = Join-Path $testDir 'browser'

function Get-ReaderInstall {
    foreach ($hive in 'HKLM:', 'HKCU:') {
        $keys = "$hive\Software\Microsoft\Windows\CurrentVersion\Uninstall"
        if (!(Test-Path $keys)) { continue }
        Get-ItemProperty "$keys\*" |
            Where-Object { $_.DisplayName -like 'AnxReader*' }
    }
}
if ((Test-Path $profileDir) -or (Test-Path $testDir) -or (Get-ReaderInstall) -or
    (Get-Process anx_reader -ErrorAction SilentlyContinue)) {
    throw 'Expected no prior installation, user data or app process'
}
New-Item -ItemType Directory -Path $testDir | Out-Null
Invoke-WebRequest -Uri 'https://github.com/fcki1984/anx-reader/releases/download/fork-2.0.17-0fd9f98/Anx-Reader-windows-2.0.17.exe' -OutFile $old `
    -TimeoutSec 180 -MaximumRetryCount 3 -RetryIntervalSec 4
if ((Get-FileHash $old).Hash -ne '61bf83e475dd65ec181ea19aa1ba828f8242929c3b2391950e1ffb9d66e8ca4e') {
    throw 'Wrong 2.0.17 Windows installer'
}

function Test-UnsignedReader([string]$File) {
    # This fork has no Windows signing step. Surface any change to that contract.
    $status = (Get-AuthenticodeSignature -LiteralPath $File).Status
    if ($status -ne 'NotSigned') { throw "Unexpected Authenticode status $status for $File" }
    Write-Host "PASS $([IO.Path]::GetFileName($File)) Authenticode: $status"
}

function Install-Reader([string]$Installer, [string]$Expected) {
    Test-UnsignedReader $Installer
    $flags = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /CURRENTUSER'
    if ($Expected -eq '2.0.17') { $flags += " /DIR=""$install""" }
    # The second installer must find the original directory on its own.
    $setup = Start-Process $Installer -ArgumentList $flags -Wait -PassThru
    if ($setup.ExitCode -ne 0) { throw "Setup failed with exit code $($setup.ExitCode)" }
    $entries = @(Get-ReaderInstall)
    if ($entries.Count -ne 1 -or $entries[0].DisplayVersion -ne $Expected -or
        $entries[0].PSChildName -notlike '*32610E5D-B613-420A-B68F-A57E2102BCE3*' -or
        $entries[0].InstallLocation.TrimEnd('\') -ne $install) {
        throw "Expected one original Inno AppId installed in place at version $Expected"
    }
    return $entries[0].PSPath
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class AnxWindow {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
}
'@

function Find-ReaderColor($App, [string]$Color, [switch]$Center) {
    $rgb = [System.Drawing.ColorTranslator]::FromHtml("#$Color")
    $until = [DateTime]::UtcNow.AddSeconds(35)
    while ([DateTime]::UtcNow -lt $until) {
        Start-Sleep -Milliseconds 400
        $App.Refresh()
        if ($App.HasExited) { throw 'Reader exited before showing book' }
        $window = $App.MainWindowHandle
        if ($window -eq 0) { continue }
        [void][AnxWindow]::SetForegroundWindow($window)
        if ([AnxWindow]::GetForegroundWindow() -ne $window) { continue }
        $rect = [AnxWindow+Rect]::new()
        if (![AnxWindow]::GetWindowRect($window, [ref]$rect)) { continue }
        $width = $rect.Right - $rect.Left
        $height = $rect.Bottom - $rect.Top
        $bitmap = [System.Drawing.Bitmap]::new($width, $height)
        $canvas = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $canvas.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bitmap.Size)
            $x0 = if ($Center) { [int]($width / 2) } else { 12 }
            $y0 = if ($Center) { [int]($height / 2) } else { 12 }
            for ($y = $y0; $y -lt $height - 12; $y += 12) {
                for ($x = $x0; $x -lt $width - 12; $x += 12) {
                    $pixel = $bitmap.GetPixel($x, $y)
                    if ([Math]::Abs($pixel.R - $rgb.R) -lt 6 -and [Math]::Abs($pixel.G - $rgb.G) -lt 6 -and
                        [Math]::Abs($pixel.B - $rgb.B) -lt 6) {
                        return [System.Drawing.Point]::new($rect.Left + $x, $rect.Top + $y)
                    }
                    if ($Center) { break }
                }
                if ($Center) { break }
            }
        } finally {
            $canvas.Dispose()
            $bitmap.Dispose()
        }
    }
    throw "Synthetic cover or page $Color was not rendered in the foreground reader"
}

function Start-Reader([string]$Exe) {
    # Keep the original process handle. A process looked up by PID can finish
    # and satisfy WaitForExit while its ExitCode is no longer available.
    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = Split-Path -Parent $Exe
    $start.Environment['TMP'] = $browser
    $start.Environment['TEMP'] = $browser
    $start.Environment['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = '--disable-background-networking --disable-component-update --disable-sync --proxy-server=http://127.0.0.1:9 --proxy-bypass-list=localhost;127.0.0.1'
    return [Diagnostics.Process]::Start($start)
}

function Close-Reader($App, [string]$Stage) {
    $App.Refresh()
    if ($App.HasExited) { throw "$Stage exited before close (code $($App.ExitCode))" }
    if (!$App.CloseMainWindow()) { throw "$Stage rejected the main window close request" }
    if (!$App.WaitForExit(30000)) { throw "$Stage did not exit within 30 seconds" }
    $code = $App.ExitCode
    if ($null -eq $code) { throw "$Stage exited without an available exit code" }
    if ($code -ne 0) { throw ("$Stage exited with code {0} (0x{0:X8})" -f $code) }
    Write-Host "PASS $Stage closed with exit code 0"
}

function Test-Reader([string]$Dir, [string]$Expected, [string]$PageColor, [switch]$Turn) {
    $exe = Join-Path $Dir 'anx_reader.exe'
    Test-UnsignedReader $exe
    $metadata = (Get-Item $exe).VersionInfo
    if ($metadata.CompanyName -ne 'com.anxcye' -or $metadata.ProductName -ne 'anx_reader' -or
        $metadata.ProductVersion -ne $Expected) {
        throw "Windows product metadata would change the storage path or version at $Dir"
    }
    $manifest = Get-Content (Join-Path $Dir 'data\flutter_assets\pubspec.yaml')
    if ($manifest -notcontains "version: $Expected") { throw "Wrong bundled version at $Dir" }
    $action = if (!$PageColor) { 'empty library' } elseif ($Turn) { 'page turn' } else { "resume $PageColor" }
    $stage = "$Expected $(Split-Path -Leaf $Dir) $action"
    Write-Host "Starting reader $stage"
    $app = Start-Reader $exe
    try {
        if (!$PageColor) {
            $until = [DateTime]::UtcNow.AddSeconds(60)
            do {
                Start-Sleep -Milliseconds 500
                $app.Refresh()
                if ($app.HasExited -or [DateTime]::UtcNow -ge $until) { throw '2.0.17 startup failed' }
            } until ($app.MainWindowHandle -ne 0 -and $app.Responding -and
                (Test-Path "$profileDir\databases\app_database.db"))
            Start-Sleep -Seconds 2
        } else {
            $point = Find-ReaderColor $app 'de2093'
            if ([AnxWindow]::GetForegroundWindow() -ne $app.MainWindowHandle) { throw 'Lost focus' }
            [System.Windows.Forms.Cursor]::Position = $point
            [AnxWindow]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 70
            [AnxWindow]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
            [void](Find-ReaderColor $app $PageColor -Center)
            if ($Turn) {
                [System.Windows.Forms.SendKeys]::SendWait('{RIGHT}')
                [void](Find-ReaderColor $app '235edb' -Center)
            }
            Start-Sleep -Seconds 2
            Write-Host "PASS opened local comic at $Expected in $Dir"
        }
        Close-Reader $app $stage
    } catch {
        # Both versions log bounded shutdown steps. Only surface the known
        # step and result, never complete log lines, paths or profile data.
        foreach ($line in (Get-Content -LiteralPath "$profileDir\anx_reader.log" -Tail 80 -ErrorAction SilentlyContinue)) {
            if ($line -match '\[onWindowClose: (forcing exit|(?:save window bounds|hide window|save reading progress|stop local server|dispose webview environment|close database|destroy window) (?:done in|failed or timed out after) \d+ms)') {
                Write-Host "Reader shutdown: $($Matches[1])"
            }
        }
        throw
    } finally {
        if (!$app.HasExited) { $app.Kill(); $app.WaitForExit() }
        $app.Dispose()
    }
}

function Test-Library([string]$Stage) {
    python scripts/upgrade_fixture.py $Stage
    if ($LASTEXITCODE -ne 0) { throw "Fixture check failed at $Stage" }
}

# Keep the installed and portable readers offline except for loopback. Scope
# rules to these two disposable executables, not to the runner or Dart SDK.
New-Item -ItemType Directory -Path $browser | Out-Null
$profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
if (!$profiles.Count -or @($profiles | Where-Object { $_.Enabled -ne 'True' }).Count) {
    throw 'Windows Firewall must be enabled for the offline reader check'
}
$group = 'AnxReaderUpgrade-' + [guid]::NewGuid().ToString()
try {
    foreach ($dir in $install, $portable) {
        New-NetFirewallRule -DisplayName "$group-$([IO.Path]::GetFileName($dir))" -Group $group `
            -Direction Outbound -Action Block -Profile Any -Program "$dir\anx_reader.exe" `
            -RemoteAddress '0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255','::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff' | Out-Null
    }
    if (@(Get-NetFirewallRule -Group $group -PolicyStore ActiveStore | Where-Object {
        $_.Enabled -eq 'True' -and $_.Action -eq 'Block' -and $_.Direction -eq 'Outbound'
    }).Count -ne 2) { throw 'Reader offline rules are not active' }
    Write-Host 'PASS installed and portable reader executable egress restricted to loopback'
    $key = Install-Reader $old '2.0.17'
    New-Item -ItemType Directory -Path $profileDir | Out-Null
    @{
        'flutter.lastAppVersion' = '2.0.17+6865'
        'flutter.bookshelfListView' = $true
        'flutter.locale' = 'en'
        'flutter.lastShowUpdate' = [DateTime]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content "$profileDir\shared_preferences.json" -Encoding utf8NoBOM
    Test-Reader $install '2.0.17+6865' ''
    Test-Library create
    Test-Reader $install '2.0.17+6865' '12bdad'
    Test-Library 2
    if ((Install-Reader "$packages.exe" $Version) -ne $key) { throw 'Changed uninstall key' }
    Test-Library 2
    Expand-Archive "$packages.zip" -DestinationPath $portable
    foreach ($file in 'anx_reader.exe', 'data\app.so', 'flutter_windows.dll', 'pdfium.dll') {
        if ((Get-FileHash "$install\$file").Hash -ne (Get-FileHash "$portable\$file").Hash) {
            throw "Installed and portable binaries differ at $file"
        }
    }
    Test-Reader $install "$Version+$Build" '12bdad' -Turn
    Test-Library 3
    Test-Reader $portable "$Version+$Build" '235edb'
    Test-Library 3

    # No application or hub data is uploaded. Reopen the original comic in the
    # installed app while the fixture server is already stopped.
    python -B -u scripts/windows_cloud_test.py cloud
    if ($LASTEXITCODE -ne 0) { throw 'Installed Windows sign-in or cloud isolation failed' }
    Test-Reader $install "$Version+$Build" '235edb'
    Test-Library 3
    python -B -u scripts/windows_cloud_test.py local
    if ($LASTEXITCODE -ne 0) { throw 'Installed offline local WebView2 profile check failed' }
} finally {
    Get-NetFirewallRule -Group $group -ErrorAction SilentlyContinue | Remove-NetFirewallRule
}
