<#
  AI Brief setup. Run from this folder in PowerShell:
      powershell -ExecutionPolicy Bypass -File .\setup.ps1             # install / update
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Name Sam   # set the name in the greeting
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Uninstall  # remove tasks + skin
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -ResolveOnly  # just show where the skin would go
      powershell -ExecutionPolicy Bypass -File .\setup.ps1 -UpdateSkinPath  # point Rainmeter at that folder (Rainmeter closed)
  Safe to re-run. Ranking is free (config.json "ranker"); no API keys needed.
#>
param(
    [switch]$Uninstall, [switch]$SkipFetch, [string]$Name, [switch]$ResolveOnly,
    # Testing only: simulate other machines without touching real Windows folder settings.
    [string]$MockMyDocuments, [string]$MockRainmeterExe, [switch]$StopAfterCopy,
    [switch]$UpdateSkinPath   # set Rainmeter.ini SkinPath to the AIBrief folder without asking (Rainmeter must be closed)
)

$ErrorActionPreference = 'Stop'
$ProjectDir = $PSScriptRoot
$VenvPy     = Join-Path $ProjectDir '.venv\Scripts\python.exe'
$VenvPyw    = Join-Path $ProjectDir '.venv\Scripts\pythonw.exe'
$RmExe      = Join-Path $env:ProgramFiles 'Rainmeter\Rainmeter.exe'
if (-not (Test-Path $RmExe) -and ${env:ProgramFiles(x86)} -and (Test-Path (Join-Path ${env:ProgramFiles(x86)} 'Rainmeter\Rainmeter.exe'))) {
    $RmExe = Join-Path ${env:ProgramFiles(x86)} 'Rainmeter\Rainmeter.exe'
}
if ($MockRainmeterExe) { $RmExe = $MockRainmeterExe }
$RmIni      = Join-Path $env:APPDATA 'Rainmeter\Rainmeter.ini'
$TaskNames  = @('AIBrief - Daily 7AM', 'AIBrief - At Logon')

function Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }

# ------------------------------------------------------------------ Rainmeter skins folder
# Rainmeter's Skins folder is NOT always %USERPROFILE%\Documents (OneDrive / folder redirection moves it).
# Use the first of these that exists: (a) SkinPath in Rainmeter.ini, (b) %USERPROFILE%\Documents\Rainmeter\Skins,
# (c) the real "My Documents" folder\Rainmeter\Skins. If none exist, see Resolve-SkinsDir for the fallback.
# NOTE: every function here must return exactly one value. Native commands (winget, Rainmeter.exe) are piped
# to Out-Host so their console output can't leak into a returned path (that was the "every path missing" bug).
function Get-IniSkinPath {
    if (-not (Test-Path -LiteralPath $RmIni)) { return $null }
    $line = Get-Content -LiteralPath $RmIni | Where-Object { $_ -match '^\s*SkinPath\s*=' } | Select-Object -First 1
    if (-not $line) { return $null }
    $p = [Environment]::ExpandEnvironmentVariables(($line -split '=', 2)[1].Trim()).TrimEnd('\')
    if ($p) { return $p } else { return $null }
}

function Get-MyDocumentsDir {
    if ($MockMyDocuments) { return $MockMyDocuments }
    return [Environment]::GetFolderPath('MyDocuments')
}

# Where Rainmeter itself will look for skins: its ini SkinPath, or its default (My Documents\Rainmeter\Skins).
function Get-RainmeterEffectiveSkinPath {
    $ini = Get-IniSkinPath
    if ($ini) { return $ini }
    $d = Get-MyDocumentsDir
    if ($d) { return (Join-Path $d 'Rainmeter\Skins') }
    return $null
}

function Get-SkinsCandidates {
    $list = @()
    $ini = Get-IniSkinPath
    if ($ini) { $list += [pscustomobject]@{ Label = 'a. SkinPath in Rainmeter.ini'; Path = $ini } }
    $list += [pscustomobject]@{ Label = 'b. %USERPROFILE%\Documents'; Path = (Join-Path $env:USERPROFILE 'Documents\Rainmeter\Skins') }
    $myDocs = Get-MyDocumentsDir
    if ($myDocs) { $list += [pscustomobject]@{ Label = 'c. MyDocuments (follows OneDrive)'; Path = (Join-Path $myDocs 'Rainmeter\Skins') } }
    return $list
}

function Find-SkinsDir {
    foreach ($c in Get-SkinsCandidates) {
        $exists = Test-Path -LiteralPath $c.Path -PathType Container
        Write-Host ("    {0,-36} {1}  [{2}]" -f $c.Label, $c.Path, $(if ($exists) { 'exists' } else { 'missing' }))
        if ($exists) { return $c.Path }
    }
    return $null
}

# The OneDrive root a path lives under (e.g. C:\Users\me\OneDrive - Contoso), or $null if not under OneDrive.
function Get-OneDriveRoot([string]$Path) {
    $parts = $Path -split '[\\/]'
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if ($parts[$i] -match '^OneDrive( - .+)?$') { return ($parts[0..$i] -join '\') }
    }
    return $null
}

# Safe to create = its OneDrive root exists (if any), and its drive exists.
function Test-CanCreateUnder([string]$Path) {
    if (-not $Path) { return $false }
    $root = [IO.Path]::GetPathRoot($Path)
    if (-not $root -or -not (Test-Path -LiteralPath $root)) { return $false }
    $od = Get-OneDriveRoot $Path
    if ($od -and -not (Test-Path -LiteralPath $od -PathType Container)) { return $false }
    return $true
}

function Install-Rainmeter {
    if (Test-Path -LiteralPath $RmExe) { return }
    Write-Host '    Rainmeter is not installed; installing it with winget...'
    winget install --id Rainmeter.Rainmeter -e --silent --accept-package-agreements --accept-source-agreements | Out-Host
    if (-not (Test-Path -LiteralPath $RmExe)) { throw 'Rainmeter install failed. Install it from https://www.rainmeter.net and re-run setup.ps1.' }
}

function Test-RainmeterRunning { [bool](Get-Process Rainmeter -ErrorAction SilentlyContinue) }

function Resolve-SkinsDir([switch]$NoInstall) {
    Write-Host '    Looking for the Rainmeter Skins folder:'
    $dir = Find-SkinsDir
    if ($dir) { return [string]$dir }

    if (-not $NoInstall) {
        # Nothing exists yet: Rainmeter creates its ini (and usually its Skins folder) on first launch.
        Install-Rainmeter
        if (-not (Test-RainmeterRunning)) {
            Write-Host '    Launching Rainmeter once so it creates its settings...'
            Start-Process -FilePath $RmExe | Out-Null
        }
        for ($i = 0; $i -lt 15 -and -not (Test-Path -LiteralPath $RmIni); $i++) { Start-Sleep 1 }
        Start-Sleep 2   # let it finish writing
        Write-Host '    Re-checking:'
        $dir = Find-SkinsDir
        if ($dir) { return [string]$dir }
    }

    # Still nothing exists ("missing" is not fatal): pick a folder we can safely create.
    # 1) Rainmeter.ini's SkinPath, but only if its OneDrive root (if any) actually exists on this machine.
    # 2) Otherwise %USERPROFILE%\Documents\Rainmeter\Skins. Never create folders under a missing OneDrive root.
    $ini = Get-IniSkinPath
    if ($ini -and (Test-CanCreateUnder $ini)) {
        Write-Host "    None exist; will create Rainmeter's SkinPath: $ini" -ForegroundColor Yellow
        return [string]$ini
    }
    if ($ini) { Write-Host "    Rainmeter.ini SkinPath is under a OneDrive folder that doesn't exist here ($(Get-OneDriveRoot $ini)); not using it." -ForegroundColor Yellow }
    $fallback = Join-Path $env:USERPROFILE 'Documents\Rainmeter\Skins'
    if (-not (Test-CanCreateUnder $fallback)) { throw "Can't find or create a Rainmeter Skins folder (tried $fallback)." }
    Write-Host "    None exist; will create: $fallback" -ForegroundColor Yellow
    return [string]$fallback
}

# Make Rainmeter look where AIBrief was installed (only when Rainmeter isn't running).
function Set-IniSkinPath([string]$Dir) {
    $value = $Dir.TrimEnd('\') + '\'
    $lines = @()
    if (Test-Path -LiteralPath $RmIni) { $lines = @(Get-Content -LiteralPath $RmIni) }
    else { New-Item -ItemType Directory -Force -Path (Split-Path $RmIni) | Out-Null }
    $idx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*SkinPath\s*=') { $idx = $i; break } }
    if ($idx -ge 0) { $lines[$idx] = "SkinPath=$value" }
    else {
        $hdr = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*\[Rainmeter\]\s*$') { $hdr = $i; break } }
        if ($hdr -ge 0) { $lines = $lines[0..$hdr] + "SkinPath=$value" + $(if ($hdr + 1 -lt $lines.Count) { $lines[($hdr + 1)..($lines.Count - 1)] } else { @() }) }
        else { $lines = @('[Rainmeter]', "SkinPath=$value") + $lines }
    }
    $lines | Out-File -LiteralPath $RmIni -Encoding Unicode   # Rainmeter.ini is UTF-16
}

function Sync-RainmeterSkinPath([string]$Chosen) {
    $effective = Get-RainmeterEffectiveSkinPath
    if ($effective -and ($effective.TrimEnd('\') -ieq $Chosen.TrimEnd('\'))) { return }
    Write-Host ''
    Write-Host '    NOTE: Rainmeter is set to look for skins in:' -ForegroundColor Yellow
    Write-Host "          $effective" -ForegroundColor Yellow
    Write-Host '          but AIBrief was installed to:' -ForegroundColor Yellow
    Write-Host "          $Chosen" -ForegroundColor Yellow
    if (Test-RainmeterRunning) {
        Write-Host '    Rainmeter is running, so I will not edit its settings. To fix it yourself:' -ForegroundColor Yellow
        Write-Host '      1. Right-click the Rainmeter tray icon > Exit'
        Write-Host '      2. Run:  powershell -ExecutionPolicy Bypass -File .\setup.ps1 -UpdateSkinPath -SkipFetch'
        Write-Host "         (or open $RmIni and under [Rainmeter] set  SkinPath=$($Chosen.TrimEnd('\'))\ )"
        Write-Host '      3. Start Rainmeter again'
        return
    }
    $answer = if ($UpdateSkinPath) { 'y' } else { try { Read-Host '    Update Rainmeter''s SkinPath to the AIBrief folder? [y/N]' } catch { '' } }
    if ($answer -match '^(y|yes)$') {
        Set-IniSkinPath $Chosen
        Write-Host "    Updated SkinPath in $RmIni" -ForegroundColor Green
    } else {
        Write-Host "    Left SkinPath unchanged. Re-run with -UpdateSkinPath (while Rainmeter is closed) to change it." -ForegroundColor Yellow
    }
}

if ($ResolveOnly) {
    $d = @(Resolve-SkinsDir -NoInstall)
    Write-Host "Resolved Skins folder: $($d[0])" -ForegroundColor Green
    Write-Host "AIBrief would be installed to: $(Join-Path $d[0] 'AIBrief')"
    Write-Host "Rainmeter looks in: $(Get-RainmeterEffectiveSkinPath)"
    exit 0
}

# ------------------------------------------------------------------ uninstall
if ($Uninstall) {
    Step 'Removing scheduled tasks'
    foreach ($t in $TaskNames) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    if (Test-RainmeterRunning) { & $RmExe '!DeactivateConfig' 'AIBrief'; Start-Sleep 2 }
    $configured = if (Test-Path $VenvPy) { & $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --get-skin-dir } else { $null }
    if (-not $configured) { $found = Find-SkinsDir; if ($found) { $configured = Join-Path $found 'AIBrief' } }
    $dest = $configured
    if ($dest -and (Test-Path -LiteralPath (Join-Path $dest 'AIBrief.ini'))) { Step "Removing skin folder $dest"; Remove-Item -LiteralPath $dest -Recurse -Force }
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
$resolved = @(Resolve-SkinsDir)
if ($resolved.Count -ne 1 -or -not $resolved[0] -or "$($resolved[0])" -match "[`r`n]") {
    throw "Internal error: could not resolve a single Skins folder (got: $($resolved -join ' | '))"
}
$SkinsDir = [string]$resolved[0]
Install-Rainmeter
$Dest     = Join-Path $SkinsDir 'AIBrief'
$Res      = Join-Path $Dest '@Resources'
Write-Host "    Skins folder: $SkinsDir" -ForegroundColor Green
Write-Host "    Installing AIBrief to: $Dest" -ForegroundColor Green

# Tell fetch_news.py where to write news.inc (must match where the skin's @Include looks)
& $VenvPy (Join-Path $ProjectDir 'fetch_news.py') --set-skins-dir $SkinsDir
if ($LASTEXITCODE -ne 0) { throw 'Could not save skins_dir to config.json' }

Step "Copying skin to $Dest"
foreach ($d in @($SkinsDir, $Dest, $Res)) {
    try { New-Item -ItemType Directory -Force -Path $d -ErrorAction Stop | Out-Null } catch { }
    if (-not (Test-Path -LiteralPath $d -PathType Container)) {
        throw "Could not create folder: $d`n  Check that the drive/OneDrive folder exists and you have write access, then re-run setup.ps1."
    }
}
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

Write-Host ("    Test-Path AIBrief.ini : {0}" -f (Test-Path -LiteralPath (Join-Path $Dest 'AIBrief.ini')))
Write-Host ("    Test-Path news.inc    : {0}" -f (Test-Path -LiteralPath (Join-Path $Res 'news.inc')))
Sync-RainmeterSkinPath $SkinsDir
if (Test-RainmeterRunning) { & $RmExe '!RefreshApp' | Out-Host; Write-Host '    Refreshed Rainmeter.' }
if ($StopAfterCopy) { Write-Host 'StopAfterCopy: copy step finished.'; exit 0 }

# ------------------------------------------------------------------ first fetch
if (-not $SkipFetch) {
    Step 'Running fetch_news.py once'
    & $VenvPy (Join-Path $ProjectDir 'fetch_news.py')
    if ($LASTEXITCODE -ne 0) { Write-Host "fetch_news.py exited with $LASTEXITCODE (see fetch_news.log)" -ForegroundColor Yellow }
}

# ------------------------------------------------------------------ load skin
Step 'Loading the skin'
if (-not (Test-RainmeterRunning)) { Start-Process -FilePath $RmExe | Out-Null; Start-Sleep 5 }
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
