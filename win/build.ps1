# .\build.ps1        tests the app and builds ..\dist\dbfriend.exe
# Needs Blood 0.0.23, LLVM and the Visual Studio C++ build tools: see README.md.
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

if (-not (Get-Command blood -ErrorAction SilentlyContinue)) { throw 'Blood is missing. See README.md.' }

New-Item -ItemType Directory -Force ..\dist | Out-Null
blood test
if ($LASTEXITCODE -ne 0) { throw 'The tests failed.' }
blood build dbfriend.main --release -o ..\dist\dbfriend.exe
if ($LASTEXITCODE -ne 0) { throw 'The build failed.' }

$exe = Get-Item ..\dist\dbfriend.exe
'Built {0} ({1:N1} MB)' -f $exe.FullName, ($exe.Length / 1MB)
