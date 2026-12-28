<#
Backs up Minecraft saves to a local git repository each time Minecraft closes,
then pushes it to GitHub if RemoteUrl is set.

  minecraft-backup.ps1 Backup      make one backup now
  minecraft-backup.ps1 Watch       wait for Minecraft to close, back up, repeat
  minecraft-backup.ps1 Install     start Watch now and at every Windows sign-in
  minecraft-backup.ps1 Uninstall   stop watching (backups are kept)
#>
param(
    [ValidateSet('Backup', 'Watch', 'Install', 'Uninstall')]
    [string]$Action = 'Backup',

    # Defaults. Don't edit these: put your own settings in a file named .env next to
    # this script (see .env.example), then run Install.cmd again.
    [string]$SavesPath = "$env:APPDATA\.minecraft\saves",
    [string]$BackupRepo = (Join-Path $PSScriptRoot 'saves.git'),
    [string]$RemoteUrl = '',
    [string[]]$ProcessNames = @('javaw.exe', 'java.exe'),
    [string]$CommandLinePattern = 'net\.minecraft\.client|\.minecraft[\\/]',
    [int]$PollSeconds = 5,
    [int]$PushRetrySeconds = 15,
    [int]$PendingPushSeconds = 60
)

$ErrorActionPreference = 'Stop'
$LogFile = Join-Path $PSScriptRoot 'backup.log'
$PushPending = $false

function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Read-EnvFile([string]$Path) {
    # Lines look like NAME=value. Blank lines and lines starting with # are skipped.
    $values = @{}
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
            if ($line -match '^\s*([A-Za-z_]+)\s*=\s*(.*?)\s*$') {
                $name = $Matches[1]
                $value = $Matches[2]
                if ($value -match '^"(.*)"$' -or $value -match "^'(.*)'$") { $value = $Matches[1] }
                $values[$name] = $value
            }
        }
    }
    return $values
}

# Settings from .env replace the defaults, unless given on the command line.
$envFile = Read-EnvFile (Join-Path $PSScriptRoot '.env')
if ($envFile['SAVES_PATH'] -and -not $PSBoundParameters.ContainsKey('SavesPath')) {
    $SavesPath = [Environment]::ExpandEnvironmentVariables($envFile['SAVES_PATH'])
}
if ($envFile['BACKUP_REPO'] -and -not $PSBoundParameters.ContainsKey('BackupRepo')) {
    $BackupRepo = [Environment]::ExpandEnvironmentVariables($envFile['BACKUP_REPO'])
}
if ($envFile['REMOTE_URL'] -and -not $PSBoundParameters.ContainsKey('RemoteUrl')) {
    $RemoteUrl = $envFile['REMOTE_URL']
}
if ($envFile['PROCESS_NAMES'] -and -not $PSBoundParameters.ContainsKey('ProcessNames')) {
    $ProcessNames = $envFile['PROCESS_NAMES'] -split '\s*,\s*'
}
# May be set to nothing on purpose (Bedrock), so check that it exists, not its value.
if ($envFile.ContainsKey('COMMAND_LINE_PATTERN') -and -not $PSBoundParameters.ContainsKey('CommandLinePattern')) {
    $CommandLinePattern = $envFile['COMMAND_LINE_PATTERN']
}
if ($envFile['POLL_SECONDS'] -and -not $PSBoundParameters.ContainsKey('PollSeconds')) {
    $PollSeconds = [int]$envFile['POLL_SECONDS']
}

function Find-Git {
    $cmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $default = "$env:ProgramFiles\Git\cmd\git.exe"
    if (Test-Path $default) { return $default }
    throw 'Git was not found. Install it from https://git-scm.com and try again.'
}

function Invoke-Git([string[]]$GitArgs) {
    # Windows PowerShell turns git's stderr into errors, so judge by exit code only.
    $ErrorActionPreference = 'Continue'
    $out = & $script:Git "--git-dir=$BackupRepo" "--work-tree=$SavesPath" @GitArgs 2>&1 |
        ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs[0]) failed: $($out -join ' ')" }
    return $out
}

function Initialize-Repo {
    if (-not (Test-Path (Join-Path $BackupRepo 'HEAD'))) {
        Invoke-Git @('init', '--quiet') | Out-Null
        Write-Log "Created backup repository at $BackupRepo"
    }
    # Applied each time so personal git settings can never alter or skip world files.
    $settings = [ordered]@{
        'user.name'      = 'Minecraft Backup'
        'user.email'     = 'minecraft-backup@localhost'
        'commit.gpgsign' = 'false'
        'core.autocrlf'  = 'false'
        'core.longpaths' = 'true'
        'core.safecrlf'  = 'false'
        # Give up on a push that has sent nothing for 10 minutes, so it can be retried.
        'http.lowSpeedLimit' = '1'
        'http.lowSpeedTime'  = '600'
        'core.hooksPath' = "$BackupRepo/hooks-disabled"
    }
    foreach ($key in $settings.Keys) { Invoke-Git @('config', $key, $settings[$key]) | Out-Null }
    $info = Join-Path $BackupRepo 'info'
    New-Item -ItemType Directory -Force -Path $info | Out-Null
    Set-Content -Path (Join-Path $info 'attributes') -Encoding ASCII `
        -Value '* -text -filter -ident -working-tree-encoding -export-ignore -export-subst'
}

function Test-RemoteUpToDate {
    $local = "$(Invoke-Git @('rev-parse', 'HEAD'))".Trim()
    foreach ($line in Invoke-Git @('ls-remote', $RemoteUrl, 'refs/heads/main')) {
        if ($line -match '^([0-9a-f]{40,64})\s+refs/heads/main$') { return $Matches[1] -eq $local }
    }
    return $false
}

function Send-Backup {
    Invoke-Git @('push', '--quiet', $RemoteUrl, 'HEAD:refs/heads/main') | Out-Null
    $script:PushPending = $false
    Write-Log 'Pushed to GitHub.'
}

function Push-Backup([switch]$CheckFirst) {
    if (-not $RemoteUrl) { return }
    # Stays true until GitHub has everything, so Watch knows to keep trying.
    # A failed push never fails the backup: the next push sends everything missing.
    $script:PushPending = $true
    foreach ($try in 1..3) {
        try {
            if ($CheckFirst) {
                if (Test-RemoteUpToDate) {
                    $script:PushPending = $false
                    Write-Log 'GitHub is up to date.'
                    return
                }
                Write-Log 'GitHub is missing backups. Pushing them now.'
            }
            Send-Backup
            return
        }
        catch {
            Write-Log "PUSH ERROR (try $try of 3): $($_.Exception.Message)"
            if ($try -lt 3) { Start-Sleep -Seconds $PushRetrySeconds }
        }
    }
    Write-Log 'Not pushed yet. The backup is safe on this PC and will be pushed when GitHub can be reached.'
}

function Backup-Saves {
    if (-not (Test-Path $SavesPath)) { throw "Saves folder not found: $SavesPath" }
    $script:Git = Find-Git

    $lock = New-Object System.Threading.Mutex($false, 'MinecraftBackupRun')
    try { $null = $lock.WaitOne() } catch [System.Threading.AbandonedMutexException] { }
    try {
        Initialize-Repo

        # Left behind if the PC was switched off in the middle of a backup.
        $stale = Join-Path $BackupRepo 'index.lock'
        if (Test-Path $stale) { Remove-Item $stale -Force }

        Get-ChildItem -Path $SavesPath -Directory | ForEach-Object {
            if (Test-Path (Join-Path $_.FullName '.git')) {
                Write-Log "WARNING: '$($_.Name)' has its own .git, so its files may not be backed up here."
            }
        }

        # --force: include files even if a datapack's .gitignore lists them.
        Invoke-Git @('add', '--all', '--force', '--', $SavesPath, ':(exclude,glob)**/session.lock') | Out-Null

        if (-not (Invoke-Git @('status', '--porcelain', '--untracked-files=no'))) {
            Write-Log 'No changes since the last backup.'
            Push-Backup -CheckFirst
            return
        }
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        Invoke-Git @('commit', '--quiet', '-m', "Backup $stamp") | Out-Null
        Write-Log "Saved: Backup $stamp"
        Push-Backup
    }
    finally {
        $lock.ReleaseMutex()
        $lock.Dispose()
    }
}

function Get-MinecraftProcess {
    $filter = ($ProcessNames | ForEach-Object { "Name='$_'" }) -join ' OR '
    Get-CimInstance Win32_Process -Filter $filter |
        Where-Object { -not $CommandLinePattern -or $_.CommandLine -match $CommandLinePattern }
}

function Invoke-BackupWithRetry {
    foreach ($try in 1..3) {
        try { Backup-Saves; return }
        catch {
            Write-Log "ERROR (try $try of 3): $($_.Exception.Message)"
            if ($try -lt 3) { Start-Sleep -Seconds 10 }
        }
    }
}

function Watch-Minecraft {
    $single = New-Object System.Threading.Mutex($false, 'MinecraftBackupWatch')
    try { $isFirst = $single.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $isFirst = $true }
    if (-not $isFirst) { Write-Log 'Already watching.'; return }

    # Nobody can see a sign-in prompt from a hidden window, so fail instead of hanging.
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'

    Write-Log 'Watching for Minecraft.'
    # Start as "was running" so the first pass backs up any session missed earlier
    # and checks that GitHub has every backup.
    $wasRunning = $true
    $nextPush = Get-Date
    while ($true) {
        try {
            $running = [bool](Get-MinecraftProcess)
            if ($running -and -not $wasRunning) { Write-Log 'Minecraft started.' }
            if ($wasRunning -and -not $running) {
                Invoke-BackupWithRetry
                $nextPush = (Get-Date).AddSeconds($PendingPushSeconds)
            }
            $wasRunning = $running

            # A push was cut off, for example by closing the laptop. Keep trying,
            # without logging each failure, until it gets through.
            if ($script:PushPending -and (Get-Date) -ge $nextPush) {
                try { Send-Backup } catch { }
                $nextPush = (Get-Date).AddSeconds($PendingPushSeconds)
            }
        }
        catch { Write-Log "ERROR: $($_.Exception.Message)" }
        Start-Sleep -Seconds $PollSeconds
    }
}

function Get-ShortcutPath { Join-Path ([Environment]::GetFolderPath('Startup')) 'Minecraft Backup.lnk' }

function Stop-Watcher {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like "*-File*$PSCommandPath*Watch*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
}

function Install-Watcher {
    $script:Git = Find-Git
    if (-not (Test-Path $SavesPath)) { throw "Saves folder not found: $SavesPath" }
    if ($RemoteUrl) {
        # Opens the GitHub sign-in window now if needed; git remembers it afterwards.
        Write-Host 'Checking access to GitHub...'
        & $script:Git ls-remote $RemoteUrl | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Cannot reach $RemoteUrl. Check the address and your GitHub sign-in." }
    }
    Stop-Watcher
    $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Get-ShortcutPath))
    $shortcut.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $shortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" Watch"
    $shortcut.WorkingDirectory = $PSScriptRoot
    $shortcut.WindowStyle = 7
    $shortcut.Save()
    Start-Process -FilePath (Get-ShortcutPath)
    Write-Log 'Installed. Backups will run whenever Minecraft closes.'
}

function Uninstall-Watcher {
    Stop-Watcher
    if (Test-Path (Get-ShortcutPath)) { Remove-Item (Get-ShortcutPath) }
    Write-Log "Uninstalled. Existing backups are still in $BackupRepo"
}

switch ($Action) {
    'Backup'    { Backup-Saves }
    'Watch'     { Watch-Minecraft }
    'Install'   { Install-Watcher }
    'Uninstall' { Uninstall-Watcher }
}
