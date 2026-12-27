$ErrorActionPreference = "Stop"
flutter clean
if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }
flutter pub get
if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }
flutter gen-l10n
if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }
dart run build_runner build --delete-conflicting-outputs
if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }
flutter build windows
if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }

Remove-Item "D:\inno" -Force  -Recurse -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path "D:\inno"
Copy-Item -Path "build\windows\x64\runner\Release\*" -Destination "D:\inno" -Recurse
Copy-Item -Path "windows\runner\resources\app_icon.ico" -Destination "D:\inno\logo.ico"

Copy-Item -Path "scripts\windows\x64\*" -Destination "D:\inno" -Recurse -ErrorAction SilentlyContinue
Remove-Item "D:\inno-result" -Force  -Recurse -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path "D:\inno-result"

7z a -tzip "D:\inno-result\app.zip" "D:\inno\*"
if ($LASTEXITCODE -ne 0) { throw "Command failed with exit code $LASTEXITCODE" }

New-Item -ItemType Directory -Force -Path "build\windows\unsigned"
Copy-Item "D:\inno-result\app.zip" "build\windows\unsigned\app.zip"

Write-Output 'Generated Windows zip!'

