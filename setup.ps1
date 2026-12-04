<#
  AI Brief setup. Run from this folder in PowerShell:
      powershell -ExecutionPolicy Bypass -File .\setup.ps1             # install / update
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Name Sam   # set the name in the greeting
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Uninstall  # remove tasks + skin
  Safe to re-run. Ranking is free (config.json "ranker"); no API keys needed.
#>
param([switch]$Uninstall, [switch]$SkipFetch, [string]$Name)

$ErrorActionPreference = 'Stop'
$ProjectDir = $PSScriptRoot
$VenvPy     = Join-Path $ProjectDir '.venv\Scripts\python.exe'
$VenvPyw    = Join-Path $ProjectDir '.venv\Scripts\pythonw.exe'
$RmExe      = Join-Path $env:ProgramFiles 'Rainmeter\Rainmeter.exe'
$RmIni      = Join-Path $env:APPDATA 'Rainmeter\Rainmeter.ini'
$TaskNames  = @('AIBrief - Daily 7AM', 'AIBrief - At Logon')

function Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }

function Get-SkinsDir {
    if (Test-Path $RmIni) {
        $line = Get-Content $RmIni | Where-Object { $_ -match '^\s*SkinPath\s*=' } | Select-Object -First 1
        if ($line) { return [Environment]::ExpandEnvironmentVariables(($line -split '=', 2)[1].Trim()) }
    }
    return Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Rainmeter\Skins'
}

function Test-RainmeterRunning { [bool](Get-Process Rainmeter -ErrorAction SilentlyContinue) }

# ------------------------------------------------------------------ uninstall
if ($Uninstall) {
    Step 'Removing scheduled tasks'
    foreach ($t in $TaskNames) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    if (Test-RainmeterRunning) { & $RmExe '!DeactivateConfig' 'AIBrief'; Start-Sleep 2 }
    $dest = Join-Path (Get-SkinsDir) 'AIBrief'
    if (Test-Path $dest) { Step "Removing skin folder $dest"; Remove-Item $dest -Recurse -Force }
    Write-Host "Done. The project folder ($ProjectDir) and Rainmeter itself were left in place."
    Write-Host "To remove Rainmeter too:  winget uninstall Rainmeter.Rainmeter"
    exit 0
}

# ------------------------------------------------------------------ python venv
Step 'Python virtual environment'
if (-not (Test-Path $VenvPy)) {
    if (Get-Command py -ErrorAction SilentlyContinue) { py -3 -m venv (Join-Path $ProjectDir '.venv') }
    else { python -m venv (Join-Path $ProjectDir '.venv') }
}
& $VenvPy -m pip install --quiet --upgrade pip
& $VenvPy -m pip install --quiet -r (Join-Path $ProjectDir 'requirements.txt')
if ($LASTEXITCODE -ne 0) { throw 'pip install failed' }

# ------------------------------------------------------------------ personal config
# config.json is your personal copy (gitignored); config.example.json is the template in the repo.
Step 'Config'
$Config = Join-Path $ProjectDir 'config.json'
if (-not (Test-Path $Config)) { Copy-Item (Join-Path $ProjectDir 'config.example.json') $Config }
$current = & $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --get-name
if (-not $Name -and -not $current) {
    try { $Name = Read-Host 'Your first name for the greeting (Enter to skip)' } catch { $Name = '' }
}
if ($Name) {
    & $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --set-name $Name
    Write-Host "Greeting name set to: $Name"
} elseif ($current) { Write-Host "Greeting name: $current" }
else { Write-Host 'No name set; the widget will just say "Good morning". Re-run with -Name <you> to add one.' }

# ------------------------------------------------------------------ Rainmeter
Step 'Rainmeter'
if (-not (Test-Path $RmExe)) {
    Write-Host 'Installing Rainmeter with winget...'
    winget install --id Rainmeter.Rainmeter -e --silent --accept-package-agreements --accept-source-agreements
    if (-not (Test-Path $RmExe)) { throw "Rainmeter install failed. Install it from https://www.rainmeter.net and re-run." }
}
if (-not (Test-Path $RmIni)) {   # first launch creates Rainmeter.ini and the Skins folder
    Start-Process $RmExe; Start-Sleep 6
}

$SkinsDir = Get-SkinsDir
$Dest     = Join-Path $SkinsDir 'AIBrief'
$Res      = Join-Path $Dest '@Resources'
Step "Copying skin to $Dest"
New-Item -ItemType Directory -Force $Res | Out-Null
Copy-Item (Join-Path $ProjectDir 'skin\AIBrief\AIBrief.ini') $Dest -Force

# paths.inc: always regenerated, tells the skin where python and the script live
@"
[Variables]
ProjectDir=$ProjectDir
PythonExe=$VenvPy
"@ | Out-File (Join-Path $Res 'paths.inc') -Encoding Unicode

# settings.inc: user-editable, only created once. Rainmeter already applies Windows display
# scaling, so 1 gives the intended ~420px (logical) card at any scaling level.
$settings = Join-Path $Res 'settings.inc'
if (-not (Test-Path $settings)) {
@"
[Variables]
; Widget size multiplier: 1 = normal, 1.25 = bigger, 0.85 = smaller. Right-click skin > Refresh after editing.
Scale=1
"@ | Out-File $settings -Encoding Unicode
}

# placeholders so the skin never loads empty
foreach ($f in @(@('news.inc', "today's"), @('weekly.inc', "this week's"))) {
    $p = Join-Path $Res $f[0]
    if (-not (Test-Path $p)) {
@"
[Variables]
Title1=Fetching $($f[1]) AI news...
Why1=This updates automatically in a minute.
Empty1=0
"@ | Out-File $p -Encoding Unicode
    }
}

# ------------------------------------------------------------------ first fetch
if (-not $SkipFetch) {
    Step 'Running fetch_news.py once'
    & $VenvPy (Join-Path $ProjectDir 'fetch_news.py')
    if ($LASTEXITCODE -ne 0) { Write-Host "fetch_news.py exited with $LASTEXITCODE (see fetch_news.log)" -ForegroundColor Yellow }
}

# ------------------------------------------------------------------ load skin
Step 'Loading the skin'
if (-not (Test-RainmeterRunning)) { Start-Process $RmExe; Start-Sleep 5 }
& $RmExe '!RefreshApp'; Start-Sleep 3
& $RmExe '!ActivateConfig' 'AIBrief' 'AIBrief.ini'; Start-Sleep 2
& $RmExe '!ZPos' '-2' 'AIBrief'          # on desktop, not always-on-top
& $RmExe '!Draggable' '1' 'AIBrief'
& $RmExe '!KeepOnScreen' '1' 'AIBrief'

# ------------------------------------------------------------------ scheduled tasks
Step 'Registering scheduled tasks'
$action   = New-ScheduledTaskAction -Execute $VenvPyw -Argument "`"$ProjectDir\fetch_news.py`"" -WorkingDirectory $ProjectDir
$settingsT = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
              -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

$daily = New-ScheduledTaskTrigger -Daily -At '07:00'
Register-ScheduledTask -TaskName $TaskNames[0] -Action $action -Trigger $daily -Settings $settingsT -Principal $principal `
    -Description 'Fetch the AI Brief Rainmeter widget news every morning.' -Force | Out-Null

$logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$logon.Delay = 'PT1M'   # give the network a minute after logon
Register-ScheduledTask -TaskName $TaskNames[1] -Action $action -Trigger $logon -Settings $settingsT -Principal $principal `
    -Description 'Fetch the AI Brief Rainmeter widget news at logon.' -Force | Out-Null

Get-ScheduledTask -TaskName 'AIBrief*' | Select-Object TaskName, State | Format-Table -AutoSize
Write-Host "Setup complete. Skin: $Dest" -ForegroundColor Green
