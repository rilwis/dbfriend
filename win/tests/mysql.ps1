# Starts a throwaway MySQL server on port 33999 with the sample data. For the CI machine, which has MySQL installed.
$ErrorActionPreference = 'Stop'
$bin = (Get-Item 'C:\Program Files\MySQL\MySQL Server 8*\bin' | Select-Object -First 1).FullName
$data = Join-Path $env:RUNNER_TEMP 'dbfriend-mysql'
& "$bin\mysqld.exe" --no-defaults --initialize-insecure "--datadir=$data"
Start-Process "$bin\mysqld.exe" -ArgumentList '--no-defaults', "--datadir=$data", '--port=33999', '--bind-address=127.0.0.1', '--mysqlx=OFF', '--loose-mysql-native-password=ON', '--max_allowed_packet=64M' -WindowStyle Hidden
foreach ($i in 1..60) {
    & "$bin\mysqladmin.exe" --no-defaults '-h127.0.0.1' -P33999 -uroot ping 2>$null | Out-Null
    if (-not $LASTEXITCODE) { break }
    Start-Sleep -Milliseconds 500
}
$seed = (Resolve-Path "$PSScriptRoot\..\..\shared\tests\seed.sql").Path -replace '\\', '/'
& "$bin\mysql.exe" --no-defaults '-h127.0.0.1' -P33999 -uroot --default-character-set=utf8mb4 -e "source $seed"
if ($LASTEXITCODE) { throw 'Loading the sample data failed' }
"MYSQL_CLIENT=$bin\mysql.exe" >> $env:GITHUB_ENV
'DBFRIEND_TEST_PORT=33999' >> $env:GITHUB_ENV
