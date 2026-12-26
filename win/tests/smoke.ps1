# Runs the real app: takes screenshots, and updates itself from a fake release.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class Native {
    public struct Rect { public int L, T, R, B; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr w, out Rect r);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr w, IntPtr dc, uint flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessageTimeout(IntPtr w, uint message, IntPtr wp, string lp, uint flags, uint wait, out IntPtr result);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr w, uint message, IntPtr wp, IntPtr lp);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr w, uint message, IntPtr wp, string lp);
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr w, uint message, IntPtr wp, IntPtr lp);
    [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr w, int id);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string type, string title);
}
'@
[Native]::SetProcessDPIAware() | Out-Null
$shots = New-Item -ItemType Directory -Force target/shots
$work = New-Item -ItemType Directory -Force (Join-Path $env:RUNNER_TEMP 'dbfriend')
$release = Resolve-Path ../dist/DBFriend.exe
"Size: $([math]::Round((Get-Item $release).Length / 1MB, 2)) MB"

function Shot($process, $name) { $process.Refresh(); ShotWindow $process.MainWindowHandle $name }
function ShotWindow($window, $name) {
    $r = New-Object Native+Rect
    [Native]::GetWindowRect($window, [ref]$r) | Out-Null
    $b = New-Object Drawing.Bitmap ($r.R - $r.L), ($r.B - $r.T)
    $g = [Drawing.Graphics]::FromImage($b)
    $dc = $g.GetHdc()
    [Native]::PrintWindow($window, $dc, 2) | Out-Null
    $g.ReleaseHdc($dc)
    $b.Save((Join-Path $shots "$name.png"))
}

function Theme($light) {
    Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme $light -Type DWord
    $result = [IntPtr]::Zero
    [Native]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [IntPtr]::Zero, 'ImmersiveColorSet', 2, 2000, [ref]$result) | Out-Null
    Start-Sleep 1
}

# The app itself
$p = Start-Process $release -PassThru
Start-Sleep 3
Shot $p 'empty'
Theme 0; Shot $p 'empty-dark'; Theme 1
"Memory: $([math]::Round($p.PrivateMemorySize64 / 1MB, 1)) MB"
# About, from the system menu
[Native]::PostMessage($p.MainWindowHandle, 0x112, [IntPtr]0x10, [IntPtr]::Zero) | Out-Null; Start-Sleep 1
$about = [Native]::FindWindow('#32770', 'About DBFriend')
if ($about -eq [IntPtr]::Zero) { throw 'No About window' }
ShotWindow $about 'about'
[Native]::PostMessage($about, 0x466, [IntPtr]1, [IntPtr]::Zero) | Out-Null; Start-Sleep 1
$p.CloseMainWindow() | Out-Null
if (-not $p.WaitForExit(5000)) { throw 'The app did not close' }

# The work of the app, on a throwaway MySQL. The numbers are the ids at the top of app.rs.
$p = Start-Process $release -PassThru
Start-Sleep 3; $p.Refresh()
$main = $p.MainWindowHandle
function Control($id) { [Native]::GetDlgItem($main, $id) }
function Fill($id, $text) { [Native]::SendMessage((Control $id), 0xC, [IntPtr]::Zero, $text) | Out-Null }
function Click($id) { [Native]::PostMessage((Control $id), 0xF5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null; Start-Sleep 2 }
function Key($window, $key) { [Native]::PostMessage($window, 0x100, [IntPtr]$key, [IntPtr]::Zero) | Out-Null; Start-Sleep 1 }
function Pick($id, $select, $index, $code) {
    [Native]::SendMessage((Control $id), $select, [IntPtr]$index, [IntPtr]::Zero) | Out-Null
    [Native]::PostMessage($main, 0x111, [IntPtr]($code * 65536 + $id), (Control $id)) | Out-Null
    Start-Sleep 2
}
function Rows { [Native]::SendMessage((Control 50), 0x1004, [IntPtr]::Zero, [IntPtr]::Zero).ToInt64() }
function ExpectRows($what, $want) { $n = Rows; "$what -> $n rows"; if ($n -ne $want) { Shot $p 'failed'; throw $what } }
function Sql($text) { & $env:MYSQL_CLIENT --no-defaults '-h127.0.0.1' -P33999 -uroot --default-character-set=utf8mb4 -N -B -e $text }
function ExpectSql($what, $text, $want) { $v = (Sql $text) -join '|'; "$what -> $v"; if ($v -ne $want) { Shot $p 'failed'; throw $what } }

Fill 11 '33999'; Fill 12 'native'; Fill 13 'wrong'; Click 14
Shot $p 'wrong-password'
Fill 13 'natpw'; Click 14
Fill 21 'customers'; Pick 22 0x186 0 1
ExpectRows 'Open a table' 103
Shot $p 'table'
Theme 0; Shot $p 'table-dark'; Theme 1
Fill 30 'id = 1'; Start-Sleep 2
ExpectRows 'Condition' 1
$grid = Control 50
Key $grid 0x27; Key $grid 0x71 # Right, F2
$editor = [Native]::GetDlgItem($grid, 1)
Shot $p 'edit'
[Native]::SendMessage($editor, 0xC, [IntPtr]::Zero, "it's OK") | Out-Null
Key $editor 0x0D
ExpectSql 'Edit' 'select name from dbf_shop.customers where id = 1' "it's OK"
Key $grid 0x71
[Native]::SendMessage($editor, 0xC, [IntPtr]::Zero, 'dropped') | Out-Null
Key $editor 0x1B
ExpectSql 'Esc' 'select name from dbf_shop.customers where id = 1' "it's OK"
Fill 30 ''; Start-Sleep 2
Click 31
Shot $p 'new-row'
[Native]::SendMessage($editor, 0xC, [IntPtr]::Zero, 'New one') | Out-Null
Key $editor 0x0D; Key $grid 0x26 # Return, then Up leaves the row
ExpectSql 'New row' "select count(*) from dbf_shop.customers where name = 'New one'" '1'
ExpectRows 'Rows after adding' 104
# Two conditions: id between 1 and 9, and name contains User
Click 37; Click 37
Shot $p 'conditions'
[Native]::SendMessage((Control 101), 0x14E, [IntPtr]0, [IntPtr]::Zero) | Out-Null
[Native]::SendMessage((Control 102), 0x14E, [IntPtr]10, [IntPtr]::Zero) | Out-Null
[Native]::SendMessage((Control 111), 0x14E, [IntPtr]1, [IntPtr]::Zero) | Out-Null
Fill 103 '1 and 9'; Fill 113 'User'; Start-Sleep 2
ExpectRows 'Two conditions' 6
Click 38
ExpectRows 'Any of them' 103
Click 104; Click 104
ExpectRows 'No conditions' 104
# Structure
Click 45
ExpectRows 'Columns' 5
Shot $p 'columns'
Click 31
$form = [Native]::FindWindow('DBFriendForm', 'Add Column')
if ($form -eq [IntPtr]::Zero) { Shot $p 'failed'; throw 'No form' }
ShotWindow $form 'add-column'
[Native]::SendMessage([Native]::GetDlgItem($form, 200), 0xC, [IntPtr]::Zero, 'age') | Out-Null
[Native]::SendMessage([Native]::GetDlgItem($form, 201), 0xC, [IntPtr]::Zero, 'int') | Out-Null
[Native]::PostMessage([Native]::GetDlgItem($form, 1), 0xF5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
Start-Sleep 3
ExpectRows 'Add a column' 6
Click 46
ExpectRows 'Indexes' 2
# Tabs: a page of SQL, then back to the table by closing it
Click 34
Fill 40 'select 1; select id, name from customers limit 7'
Click 42
ExpectRows 'SQL' 7
Shot $p 'sql'
Theme 0; Shot $p 'sql-dark'; Theme 1
Fill 21 'orders'; Pick 22 0x186 0 1
ExpectRows 'Another table' 2
Shot $p 'tabs'
# The screenshot of the README
Sql "source $((Resolve-Path ../shared/tests/wp_options.sql).Path -replace '\\', '/')"
Click 33
Fill 21 'wp_options'; Pick 22 0x186 0 1
ExpectRows 'WordPress options' 8
Key $grid 0x28; Key $grid 0x28; Key $grid 0x28; Key $grid 0x27; Key $grid 0x27 # Down to wp_user_roles, right to its value
Fill 21 ''; Start-Sleep 1
Shot $p 'details'
$p.CloseMainWindow() | Out-Null
if (-not $p.WaitForExit(5000)) { throw 'The app did not close' }

# Updating, with a throwaway key and a local server
$bash = 'C:\Program Files\Git\bin\bash.exe'
$feed = New-Item -ItemType Directory -Force "$work/feed/9.9.9"
Push-Location $work
& $bash -c 'openssl ecparam -name prime256v1 -genkey -noout -out key.pem && openssl ec -in key.pem -pubout -outform DER | tail -c 64 > key.bin'
Pop-Location
$env:APP_UPDATE_KEY = "$work/key.bin"
$env:APP_FEED = 'http://127.0.0.1:8123'
foreach ($v in '1.0.0', '9.9.9') {
    $env:APP_VERSION = $v
    cargo build --release --locked --target-dir target/update
    if ($LASTEXITCODE) { throw 'build' }
    Copy-Item target/update/release/dbfriend.exe "$work/$v.exe"
}
Copy-Item "$work/9.9.9.exe" "$feed/DBFriend.exe"
Set-Content "$work/feed/latest" '{"tag_name":"9.9.9"}'
& $bash ./sign.sh 9.9.9 "$($feed.FullName -replace '\\', '/')/DBFriend.exe" "$("$work" -replace '\\', '/')/key.pem"
$server = Start-Process python -ArgumentList '-m', 'http.server', '8123', '--bind', '127.0.0.1', '-d', "$work/feed" -PassThru -WindowStyle Hidden
Start-Sleep 2

$home1 = New-Item -ItemType Directory -Force "$work/app"
$app = "$home1\DBFriend.exe"
function Version { (Get-Item $app).VersionInfo.ProductVersion }
function Running { @(Get-Process DBFriend -ErrorAction SilentlyContinue | Where-Object Path -eq $app) }
function Fresh { Remove-Item "$home1/*" -Force; Copy-Item "$work/1.0.0.exe" $app; Start-Process $app -ArgumentList '--background' -PassThru }
function Expect($what, $want) { $v = Version; "$what -> $v, running: $((Running).Count), files: $((Get-ChildItem $home1).Name -join ', ')"; if ($v -ne $want) { throw $what } }

$p = Fresh; Start-Sleep 4; Expect 'Before quitting' '1.0.0'
$p.CloseMainWindow() | Out-Null; $p.WaitForExit(5000) | Out-Null; Start-Sleep 1
Expect 'Quit' '9.9.9'
if ((Running).Count) { throw 'Should stay closed' }

$p = Fresh; Start-Sleep 14; Expect 'Left unused' '9.9.9'
if ((Running).Count -ne 1) { throw 'Should have reopened' }
Running | Stop-Process; Start-Sleep 1

$bytes = [IO.File]::ReadAllBytes("$feed/DBFriend.exe"); $bytes[5000] = $bytes[5000] -bxor 1; [IO.File]::WriteAllBytes("$feed/DBFriend.exe", $bytes)
$p = Fresh; Start-Sleep 12; Expect 'Changed download' '1.0.0'
Shot (Running)[0] 'update-button'
Running | Stop-Process
$server | Stop-Process
