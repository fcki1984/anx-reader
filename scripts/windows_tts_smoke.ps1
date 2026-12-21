# Run after packaging. Uses the real system SAPI engine and a temporary WAV
# sink so a hosted runner needs no speakers or audio endpoint.
$ErrorActionPreference = 'Stop'
flutter build windows --debug --no-pub --target=integration_test/windows_tts_smoke.dart
if ($LASTEXITCODE -ne 0) { throw 'Windows narration smoke build failed' }
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $dir | Out-Null
$env:ANX_TTS_TEST_WAV = Join-Path $dir 'speech.wav'
$env:ANX_TTS_TEST_EVENTS = Join-Path $dir 'events.txt'
$exe = Resolve-Path 'build/windows/x64/runner/Debug/anx_reader.exe'
$app = $null
try {
    $app = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
    $timeout = [DateTime]::UtcNow.AddMinutes(6)
    $samples = [ordered]@{}
    $closed = $false
    $geometry = $false
    $seen = 0
    while ([DateTime]::UtcNow -lt $timeout) {
        Start-Sleep -Milliseconds 80
        $app.Refresh()
        if ($app.HasExited) { throw "TTS process exited early ($($app.ExitCode))" }
        if (!(Test-Path $env:ANX_TTS_TEST_EVENTS)) { continue }
        $events = @(Get-Content $env:ANX_TTS_TEST_EVENTS)
        while ($seen -lt $events.Count) {
            $eventLine = $events[$seen++]
            if ($eventLine -like 'FAIL*') { throw $eventLine }
            if ($eventLine -like 'geometry *') {
                Write-Host $eventLine
                $geometry = $true
                continue
            }
            if ($eventLine -eq 'close') {
                if (!$app.CloseMainWindow() -or !$app.WaitForExit(15000)) { throw 'TTS window failed to close' }
                if ($app.ExitCode -ne 0) { throw "Crash during close ($($app.ExitCode))" }
                $closed = $true
                break
            }
            $stage = $eventLine.Split(' ')[0]
            $samples[$stage] = $app.HandleCount
            Write-Host "SAPI $eventLine HandleCount=$($app.HandleCount) delta=$($app.HandleCount - $samples['idle'])"
        }
        if ($closed) { break }
    }
    if (!$geometry -or !$closed -or $samples.Count -ne 8) { throw 'Missing SAPI milestones' }
    if (Select-String -Quiet -Pattern 'FAIL' -Path $env:ANX_TTS_TEST_EVENTS) { throw 'Late SAPI callback' }
    if ((Get-Item $env:ANX_TTS_TEST_WAV).Length -le 44) { throw 'No synthesized WAV samples' }
    if (($samples['released'] - $samples['idle']) -gt 32) { throw 'Unexpected SAPI handle growth' }
    Write-Host 'Windows native SAPI synthesis, cancellation, switching and window exit passed'
} finally {
    if ($app -and !$app.HasExited) { $app.Kill(); $app.WaitForExit() }
    Remove-Item -Path $dir -Recurse -Force
    Remove-Item Env:ANX_TTS_TEST_EVENTS,Env:ANX_TTS_TEST_WAV -ErrorAction SilentlyContinue
}
