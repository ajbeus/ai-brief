<#
  AI Brief setup. Run from this folder in PowerShell:
      powershell -ExecutionPolicy Bypass -File .\setup.ps1             # install / update
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Name Sam   # set the name in the greeting
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Uninstall  # remove tasks + skin
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -ResolveOnly  # just show where the skin would go
  Safe to re-run. Ranking is free (config.json "ranker"); no API keys needed.
#>
param([switch]$Uninstall, [switch]$SkipFetch, [string]$Name, [switch]$ResolveOnly)

$ErrorActionPreference = 'Stop'
$ProjectDir = $PSScriptRoot
$VenvPy     = Join-Path $ProjectDir '.venv\Scripts\python.exe'
$VenvPyw    = Join-Path $ProjectDir '.venv\Scripts\pythonw.exe'
$RmExe      = Join-Path $env:ProgramFiles 'Rainmeter\Rainmeter.exe'
if (-not (Test-Path $RmExe) -and ${env:ProgramFiles(x86)} -and (Test-Path (Join-Path ${env:ProgramFiles(x86)} 'Rainmeter\Rainmeter.exe'))) {
    $RmExe = Join-Path ${env:ProgramFiles(x86)} 'Rainmeter\Rainmeter.exe'
}
$RmIni      = Join-Path $env:APPDATA 'Rainmeter\Rainmeter.ini'
$TaskNames  = @('AIBrief - Daily 7AM', 'AIBrief - At Logon')

function Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }

# ------------------------------------------------------------------ Rainmeter skins folder
# Rainmeter's Skins folder is NOT always %USERPROFILE%\Documents (OneDrive / folder redirection moves it),
# so try, in order: (a) SkinPath in Rainmeter.ini, (b) %USERPROFILE%\Documents\Rainmeter\Skins,
# (c) the real "My Documents" folder\Rainmeter\Skins. The first one that exists wins.
function Get-IniSkinPath {
    if (-not (Test-Path $RmIni)) { return $null }
    $line = Get-Content $RmIni | Where-Object { $_ -match '^\s*SkinPath\s*=' } | Select-Object -First 1
    if (-not $line) { return $null }
    $p = [Environment]::ExpandEnvironmentVariables(($line -split '=', 2)[1].Trim()).TrimEnd('\')
    if ($p) { return $p } else { return $null }
}

function Get-SkinsCandidates {
    $list = @()
    $ini = Get-IniSkinPath
    if ($ini) { $list += [pscustomobject]@{ Label = 'a. SkinPath in Rainmeter.ini'; Path = $ini } }
    $list += [pscustomobject]@{ Label = 'b. %USERPROFILE%\Documents'; Path = (Join-Path $env:USERPROFILE 'Documents\Rainmeter\Skins') }
    $myDocs = [Environment]::GetFolderPath('MyDocuments')
    if ($myDocs) { $list += [pscustomobject]@{ Label = 'c. MyDocuments (follows OneDrive)'; Path = (Join-Path $myDocs 'Rainmeter\Skins') } }
    return $list
}

function Find-SkinsDir([switch]$Quiet) {
    foreach ($c in Get-SkinsCandidates) {
        $exists = Test-Path -LiteralPath $c.Path -PathType Container
        if (-not $Quiet) { Write-Host ("    {0,-36} {1}  [{2}]" -f $c.Label, $c.Path, $(if ($exists) { 'exists' } else { 'missing' })) }
        if ($exists) { return $c.Path }
    }
    return $null
}

function Install-Rainmeter {
    if (Test-Path $RmExe) { return }
    Write-Host 'Rainmeter is not installed; installing it with winget...'
    winget install --id Rainmeter.Rainmeter -e --silent --accept-package-agreements --accept-source-agreements
    if (-not (Test-Path $RmExe)) { throw 'Rainmeter install failed. Install it from https://www.rainmeter.net and re-run setup.ps1.' }
}

function Resolve-SkinsDir {
    Write-Host '    Looking for the Rainmeter Skins folder:'
    $dir = Find-SkinsDir
    if ($dir) { return $dir }

    # None exist yet: Rainmeter creates its ini and Skins folder on first launch.
    Install-Rainmeter
    if (-not (Test-RainmeterRunning)) { Write-Host '    Launching Rainmeter once so it creates its Skins folder...'; Start-Process $RmExe }
    for ($i = 0; $i -lt 15 -and -not (Test-Path $RmIni); $i++) { Start-Sleep 1 }
    Start-Sleep 2   # let it finish writing
    Write-Host '    Re-checking:'
    $dir = Find-SkinsDir
    if ($dir) { return $dir }

    # Still nothing: use where Rainmeter will look (its ini SkinPath, else the real Documents folder) and create it.
    $ini = Get-IniSkinPath
    if ($ini) { return $ini }
    $last = (Get-SkinsCandidates)[-1].Path
    Write-Host "    No Skins folder found; creating Rainmeter's default: $last" -ForegroundColor Yellow
    return $last
}

function Test-RainmeterRunning { [bool](Get-Process Rainmeter -ErrorAction SilentlyContinue) }

if ($ResolveOnly) {
    $d = Resolve-SkinsDir
    Write-Host "Resolved Skins folder: $d" -ForegroundColor Green
    Write-Host "AIBrief would be installed to: $(Join-Path $d 'AIBrief')"
    exit 0
}

# ------------------------------------------------------------------ uninstall
if ($Uninstall) {
    Step 'Removing scheduled tasks'
    foreach ($t in $TaskNames) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    if (Test-RainmeterRunning) { & $RmExe '!DeactivateConfig' 'AIBrief'; Start-Sleep 2 }
    $configured = if (Test-Path $VenvPy) { & $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --get-skin-dir } else { $null }
    $dest = if ($configured) { $configured } else { Join-Path (Resolve-SkinsDir) 'AIBrief' }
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

# ------------------------------------------------------------------ Rainmeter + skins folder
Step 'Rainmeter'
$SkinsDir = Resolve-SkinsDir
Install-Rainmeter
$Dest     = Join-Path $SkinsDir 'AIBrief'
$Res      = Join-Path $Dest '@Resources'
Write-Host "    Skins folder: $SkinsDir" -ForegroundColor Green
Write-Host "    Installing AIBrief to: $Dest" -ForegroundColor Green

# Tell fetch_news.py where to write news.inc (must match where the skin's @Include looks)
& $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --set-skins-dir $SkinsDir
if ($LASTEXITCODE -ne 0) { throw 'Could not save skins_dir to config.json' }

Step "Copying skin to $Dest"
foreach ($d in @($SkinsDir, $Dest, $Res)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
Copy-Item -LiteralPath (Join-Path $ProjectDir 'skin\AIBrief\AIBrief.ini') -Destination (Join-Path $Dest 'AIBrief.ini') -Force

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

# ------------------------------------------------------------------ final check
Step 'Final check'
$fetchDir = & $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --get-skin-dir
$checks = @(
    @{ Name = 'AIBrief.ini';                          Ok = (Test-Path -LiteralPath (Join-Path $Dest 'AIBrief.ini')) },
    @{ Name = '@Resources\news.inc';                  Ok = (Test-Path -LiteralPath (Join-Path $Res 'news.inc')) },
    @{ Name = 'fetch_news.py writes to this folder';  Ok = ((Resolve-Path -LiteralPath $fetchDir -ErrorAction SilentlyContinue).Path -eq (Resolve-Path -LiteralPath $Dest).Path) }
)
$failed = $false
foreach ($c in $checks) {
    if ($c.Ok) { Write-Host "    OK    $($c.Name)" -ForegroundColor Green } else { Write-Host "    FAIL  $($c.Name)" -ForegroundColor Red; $failed = $true }
}
Write-Host "    Skin folder: $Dest"
if ($failed) { Write-Host 'Setup finished with problems (see FAIL lines above).' -ForegroundColor Red; exit 1 }
Write-Host "Setup complete. Skin: $Dest" -ForegroundColor Green
