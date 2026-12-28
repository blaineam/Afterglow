# Tries Afterglow Streamer on this Windows computer's own screen and says what works, with no phone:
#   powershell -ExecutionPolicy Bypass -File test_streamer_windows.ps1 [-Folder F] [-Json FILE] [options of afterglow-check]
# afterglow-check.exe and afterglow-streamer.exe are in the folder, by default this script's own.
# Exit code 0: everything asked for works. 1: something doesn't. 2: it couldn't be tried.
#
# Windows shows a screen only to programs in the session of the person signed in, which a service or
# an SSH connection is not in. From there this runs the check as a one-time task in that person's
# session, reads the answer back, and takes the task and its files away again. Nothing is installed.
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Folder = $PSScriptRoot,
    [string]$Json = '',
    [int]$Wait = 240,
    [switch]$ViaTask,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Options = @()
)
$ErrorActionPreference = 'Stop'
function Stop-Untried([string]$Why) { Write-Output "Couldn't be tried: $Why"; exit 2 }

$Options = @($Options | Where-Object { $_ })
foreach ($o in $Options) { if ($o -notmatch '^[A-Za-z0-9:,./\[\]-]+$') { Stop-Untried "'$o' isn't an option of afterglow-check" } }
$Folder = (Resolve-Path $Folder).Path
$Programs = 'afterglow-check.exe', 'afterglow-streamer.exe' | ForEach-Object { Join-Path $Folder $_ }
foreach ($p in $Programs) { if (-not (Test-Path $p)) { Stop-Untried "$p isn't there" } }

if ((Get-Process -Id $PID).SessionId -ne 0 -and -not $ViaTask) {
    if ($Json) { $Options += '--json', $Json }
    & $Programs[0] @Options
    exit $LASTEXITCODE
}

$User = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $User) {
    # Not filled in for everyone who is signed in: whose desktop is it, then?
    $Desktop = Get-CimInstance Win32_Process -Filter "Name = 'explorer.exe'" | Select-Object -First 1
    if ($Desktop) { $o = Invoke-CimMethod -InputObject $Desktop -MethodName GetOwner; if ($o.User) { $User = "$($o.Domain)\$($o.User)" } }
}
if (-not $User) { Stop-Untried 'nobody is signed in to this computer, so it has no screen to show' }
if (Get-Process LogonUI -ErrorAction SilentlyContinue) { Stop-Untried 'the screen is locked. Unlock it and try again' }

# Where that person can read it too, whoever this is.
$Name = "Afterglow check $PID"
$Place = Join-Path $env:ProgramData $Name
New-Item -ItemType Directory -Force $Place | Out-Null
try {
    Copy-Item $Programs $Place
    $Batch = Join-Path $Place 'run.cmd'
    Set-Content -Encoding ascii $Batch @(
        '@echo off'
        'cd /d "%~dp0"'
        "afterglow-check.exe $($Options -join ' ') --json `"%TEMP%\$Name.json`" > `"%TEMP%\$Name.txt`" 2>&1"
        'set code=%ERRORLEVEL%'
        "copy /y `"%TEMP%\$Name.json`" result.json > nul 2>&1"
        "copy /y `"%TEMP%\$Name.txt`" said.txt > nul 2>&1"
        "del `"%TEMP%\$Name.json`" `"%TEMP%\$Name.txt`" > nul 2>&1"
        '> code.tmp echo %code%' # not 'echo 0> file', where the 0 would be the file's handle
        'ren code.tmp code.txt'
    )
    $Task = @{
        TaskName  = $Name
        Action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\cmd.exe" -Argument "/c `"`"$Batch`"`""
        Principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited
        Settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds $Wait)
    }
    Register-ScheduledTask @Task -Force | Out-Null
    Start-ScheduledTask -TaskName $Name
    $Code = Join-Path $Place 'code.txt'
    $Until = (Get-Date).AddSeconds($Wait)
    while (-not (Test-Path $Code) -and (Get-Date) -lt $Until) { Start-Sleep -Milliseconds 300 }
    if (-not (Test-Path $Code)) {
        $State = (Get-ScheduledTaskInfo -TaskName $Name).LastTaskResult
        Stop-Untried ("the check gave no answer in $Wait seconds (task result 0x{0:x})" -f $State)
    }
    $Said = Join-Path $Place 'said.txt'
    if (Test-Path $Said) { Get-Content -Encoding utf8 $Said }
    $Result = Join-Path $Place 'result.json'
    if ($Json -and (Test-Path $Result)) { Copy-Item -Force $Result $Json }
    $Number = "$(Get-Content $Code | Select-Object -First 1)".Trim()
    if ($Number -notmatch '^\d+$') { Stop-Untried 'the check ended without an answer' }
    exit [int]$Number
} finally {
    Stop-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
    Remove-Item -Recurse -Force $Place -ErrorAction SilentlyContinue
}
