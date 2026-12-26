# .\build.ps1        builds ..\dist\DBFriend.exe
# .\build.ps1 test   runs the tests
$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    if ($args[0] -eq 'test') {
        cargo test --release --locked -- --nocapture --test-threads 4
        exit $LASTEXITCODE
    }
    cargo build --release --locked
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
    New-Item -ItemType Directory -Force ..\dist | Out-Null
    Copy-Item target\release\dbfriend.exe ..\dist\DBFriend.exe
    "$([math]::Round((Get-Item ..\dist\DBFriend.exe).Length / 1MB, 2)) MB  dist\DBFriend.exe"
} finally { Pop-Location }
