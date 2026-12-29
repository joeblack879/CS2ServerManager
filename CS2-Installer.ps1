# CS2 Server Manager - Setup & Installer helpers.
# Dot-sourced by CS2-Server-Manager.ps1. Windows PowerShell 5.1.

$script:SteamCmdUrl = 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd.zip'
$script:MetamodDownloadsUrl = 'https://www.sourcemm.net/downloads.php?branch=dev'
$script:CssReleasesUrl = 'https://api.github.com/repos/roflmuffin/CounterStrikeSharp/releases/latest'
$script:GsltManageUrl = 'https://steamcommunity.com/dev/managegameservers'
$script:BundledPlugins = @('AllPlayerXray', 'ChatSoundboard', 'FunLoadout', 'MapRotation', 'PlayerSpeed', 'SlamMines')
$script:FirewallRulePrefix = 'CS2 Server Manager - '
$script:NetPrivateRemote = @('LocalSubnet', '100.64.0.0/10')

$script:InstallState = [hashtable]::Synchronized(@{
    Busy       = $false
    StatusText = 'Ready'
    LogQueue   = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    Completed  = $false
    Success    = $true
    LastAction = ''
})
$script:ActiveInstallRS = $null
$script:ActiveInstallPS = $null
$script:ActiveInstallAsync = $null
$script:InstallLogTimer = $null
$script:PublicIpText = ''

function Resolve-ManagerPath {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return $script:ManagerDir }
    if ([System.IO.Path]::IsPathRooted($PathValue)) { return $PathValue }
    return [System.IO.Path]::GetFullPath((Join-Path $script:ManagerDir $PathValue))
}

function Test-Cs2ServerDir {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }
    return (Test-Path -LiteralPath (Join-Path $Dir 'game\bin\win64\cs2.exe'))
}

function Find-ExistingCs2Install {
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($c in @(
        $script:RootDir,
        $script:ManagerDir,
        (Join-Path $script:ManagerDir 'cs2-server'),
        (Split-Path -Parent $script:ManagerDir)
    )) {
        if ($c -and -not $candidates.Contains($c)) { [void]$candidates.Add($c) }
    }
    foreach ($c in $candidates) {
        if (Test-Cs2ServerDir $c) { return $c }
    }
    return $null
}

function Get-RelativeManagerPath {
    param([string]$FullPath)
    if ([string]::IsNullOrWhiteSpace($FullPath)) { return '' }
    try {
        $base = [System.IO.Path]::GetFullPath($script:ManagerDir).TrimEnd('\') + '\'
        $full = [System.IO.Path]::GetFullPath($FullPath)
        if ($full.StartsWith($base, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $full.Substring($base.Length)
            if ($rel) { return ('.\' + $rel) }
        }
    } catch { }
    return $FullPath
}

function Set-ActiveServerDir {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir)) { $Dir = Join-Path $script:ManagerDir 'cs2-server' }
    $script:RootDir = $Dir
    $script:ExePath = Join-Path $script:RootDir 'game\bin\win64\cs2.exe'
    $script:CfgRoot = Join-Path $script:RootDir 'server.cfg'
    $script:CfgGameDir = Join-Path $script:RootDir 'game\csgo\cfg'
    $script:CfgGame = Join-Path $script:CfgGameDir 'server.cfg'
    $script:UpdateBat = Join-Path $script:ManagerDir 'update-cs2-server.bat'
    $script:WeaponRestrictConfig = Join-Path $script:RootDir 'game\csgo\addons\counterstrikesharp\configs\plugins\WeaponRestrict\WeaponRestrict.json'
    if ($script:WorkshopRoots -and $script:WorkshopRoots.Count -ge 2) {
        $script:WorkshopRoots[1] = Join-Path $script:RootDir 'steamapps\workshop\content\730'
    }
    $bundledCfg = Join-Path $script:ManagerDir 'server.cfg'
    if (-not (Test-Path -LiteralPath $script:CfgRoot) -and (Test-Path -LiteralPath $bundledCfg)) {
        try {
            if (-not (Test-Path -LiteralPath $script:RootDir)) {
                New-Item -ItemType Directory -Path $script:RootDir -Force | Out-Null
            }
            Copy-Item -LiteralPath $bundledCfg -Destination $script:CfgRoot -Force
        } catch { }
    }
}

function Get-InstallerSettingsMap {
    $port = 27015
    try {
        if ($ui.TxtGamePort -and [string]$ui.TxtGamePort.Text -match '^\d+$') {
            $p = [int]$ui.TxtGamePort.Text
            if ($p -ge 1 -and $p -le 65535) { $port = $p }
        } elseif ($script:GamePort) {
            $port = [int]$script:GamePort
        }
    } catch { }
    $steam = '.\steamcmd'
    $server = '.\cs2-server'
    $gslt = ''
    $mode = 'Private'
    try { if ($ui.TxtPathSteamCmd) { $steam = ([string]$ui.TxtPathSteamCmd.Text).Trim() } } catch { }
    try { if ($ui.TxtPathServer) { $server = ([string]$ui.TxtPathServer.Text).Trim() } } catch { }
    try { if ($ui.TxtGslt) { $gslt = ([string]$ui.TxtGslt.Text).Trim() } } catch { }
    if ([string]::IsNullOrWhiteSpace($steam)) { $steam = '.\steamcmd' }
    if ([string]::IsNullOrWhiteSpace($server)) { $server = '.\cs2-server' }
    if ($script:NetworkMode -eq 'Public' -or $script:NetworkMode -eq 'Private') { $mode = [string]$script:NetworkMode }
    return @{
        steamCmdDir = $steam
        serverDir   = $server
        gamePort    = $port
        gslt        = $gslt
        networkMode = $mode
    }
}

function Apply-InstallerSettingsToUi {
    if (-not $ui.TxtPathSteamCmd) { return }
    $ui.TxtPathSteamCmd.Text = [string]$script:SteamCmdDirSetting
    $ui.TxtPathServer.Text = [string]$script:ServerDirSetting
    $ui.TxtGamePort.Text = [string]$script:GamePort
    $ui.TxtGslt.Text = [string]$script:Gslt
    Update-InstallDetectUi
    Update-NetworkModeUi
}

function Import-InstallerSettings {
    param($Saved)
    $script:SteamCmdDirSetting = '.\steamcmd'
    $script:ServerDirSetting = '.\cs2-server'
    $script:GamePort = 27015
    $script:RconPort = 27015
    $script:Gslt = ''
    $script:NetworkMode = 'Private'
    if ($null -ne $Saved) {
        if ($Saved.PSObject.Properties['steamCmdDir'] -and [string]$Saved.steamCmdDir) { $script:SteamCmdDirSetting = [string]$Saved.steamCmdDir }
        if ($Saved.PSObject.Properties['serverDir'] -and [string]$Saved.serverDir) { $script:ServerDirSetting = [string]$Saved.serverDir }
        if ($Saved.PSObject.Properties['gamePort'] -and [string]$Saved.gamePort -match '^\d+$') {
            $p = [int]$Saved.gamePort
            if ($p -ge 1 -and $p -le 65535) { $script:GamePort = $p; $script:RconPort = $p }
        }
        if ($Saved.PSObject.Properties['gslt'] -and $null -ne $Saved.gslt) { $script:Gslt = [string]$Saved.gslt }
        if ($Saved.PSObject.Properties['networkMode'] -and ([string]$Saved.networkMode -eq 'Public' -or [string]$Saved.networkMode -eq 'Private')) {
            $script:NetworkMode = [string]$Saved.networkMode
        }
    } else {
        $detected = Find-ExistingCs2Install
        if ($detected) {
            $script:ServerDirSetting = Get-RelativeManagerPath $detected
        }
    }
    Set-ActiveServerDir (Resolve-ManagerPath $script:ServerDirSetting)
}

function Save-InstallerSettingsQuiet {
    $map = Get-InstallerSettingsMap
    $script:SteamCmdDirSetting = [string]$map.steamCmdDir
    $script:ServerDirSetting = [string]$map.serverDir
    $script:GamePort = [int]$map.gamePort
    $script:RconPort = [int]$map.gamePort
    $script:Gslt = [string]$map.gslt
    $script:NetworkMode = [string]$map.networkMode
    Set-ActiveServerDir (Resolve-ManagerPath $script:ServerDirSetting)
    try { [void](Save-SettingsFiles -Quiet) } catch { }
    Update-ConnectLabels
}

function Update-ConnectLabels {
    $port = [int]$script:GamePort
    if ($port -le 0) { $port = 27015 }
    $ui.TxtLocalConnect.Text = 'This PC: connect localhost:' + $port
    $ui.TxtLanConnect.Text = 'Other PCs (LAN): connect ' + $script:LanIp + ':' + $port
}

function Update-InstallDetectUi {
    if (-not $ui.TxtInstallDetect) { return }
    $typed = ''
    try { $typed = ([string]$ui.TxtPathServer.Text).Trim() } catch { }
    if ([string]::IsNullOrWhiteSpace($typed)) { $typed = [string]$script:ServerDirSetting }
    $chosen = Resolve-ManagerPath $typed
    $detected = Find-ExistingCs2Install
    $msg = 'Install folder: ' + $chosen
    if (Test-Cs2ServerDir $chosen) {
        $msg += [Environment]::NewLine + 'Existing CS2 dedicated server found (game\bin\win64\cs2.exe). You can use this install without downloading again.'
        $ui.BtnUseDetected.IsEnabled = $false
    } elseif ($detected) {
        $msg += [Environment]::NewLine + 'Existing install detected at ' + $detected + '. Click Use Detected Install to keep it.'
        $ui.BtnUseDetected.IsEnabled = $true
        $ui.BtnUseDetected.Tag = $detected
    } else {
        $msg += [Environment]::NewLine + 'No dedicated server found yet. Click Install / Update CS2 Server to download SteamCMD and app 730.'
        $ui.BtnUseDetected.IsEnabled = $false
    }
    $ui.TxtInstallDetect.Text = $msg
}

function Write-InstallLog {
    param([string]$Message)
    $stamp = Get-Date -Format 'HH:mm:ss'
    $line = '[' + $stamp + '] ' + $Message
    try { [void]$script:InstallState.LogQueue.Enqueue($line) } catch { }
    try { Write-Log $Message } catch { }
}

function Start-BackgroundInstallTask {
    param(
        [string]$ActionName,
        [scriptblock]$TaskBlock,
        [hashtable]$TaskArgs
    )
    if ($script:InstallState.Busy) {
        [System.Windows.MessageBox]::Show('An installation or update task is already running. Please wait for it to finish.', 'CS2 Server Manager', 'OK', 'Information') | Out-Null
        return
    }
    Save-InstallerSettingsQuiet
    $script:InstallState.Busy = $true
    $script:InstallState.Completed = $false
    $script:InstallState.Success = $true
    $script:InstallState.LastAction = $ActionName
    $script:InstallState.StatusText = 'Running: ' + $ActionName + '...'
    if ($ui.TxtInstallerStatus) { $ui.TxtInstallerStatus.Text = $script:InstallState.StatusText }
    try { $ui.MainTabs.SelectedIndex = 2 } catch { }
    Write-InstallLog ('=== Starting: ' + $ActionName + ' ===')

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($TaskBlock).AddArgument($script:InstallState).AddArgument($TaskArgs)
    $script:ActiveInstallRS = $rs
    $script:ActiveInstallPS = $ps
    $script:ActiveInstallAsync = $ps.BeginInvoke()
}

function Start-InstallLogTimer {
    if ($null -ne $script:InstallLogTimer) { return }
    $script:InstallLogTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:InstallLogTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:InstallLogTimer.Add_Tick({
        try {
            $sb = New-Object System.Text.StringBuilder
            $line = $null
            while ($script:InstallState.LogQueue.TryDequeue([ref]$line)) {
                [void]$sb.AppendLine($line)
            }
            if ($sb.Length -gt 0 -and $ui.TxtInstallLog) {
                $ui.TxtInstallLog.AppendText($sb.ToString())
                $ui.TxtInstallLog.ScrollToEnd()
            }
            if ($script:InstallState.Completed) {
                $script:InstallState.Completed = $false
                $script:InstallState.Busy = $false
                if ($ui.TxtInstallerStatus) { $ui.TxtInstallerStatus.Text = [string]$script:InstallState.StatusText }
                if ($null -ne $script:ActiveInstallPS) {
                    try { [void]$script:ActiveInstallPS.EndInvoke($script:ActiveInstallAsync) } catch { }
                    try { $script:ActiveInstallPS.Dispose() } catch { }
                    try { $script:ActiveInstallRS.Dispose() } catch { }
                    $script:ActiveInstallPS = $null
                    $script:ActiveInstallRS = $null
                    $script:ActiveInstallAsync = $null
                }
                try { Update-InstallDetectUi } catch { }
                try { Write-Log ($script:InstallState.LastAction + ': ' + $script:InstallState.StatusText) } catch { }
            }
        } catch { }
    })
    $script:InstallLogTimer.Start()
}

function Get-InstallTaskArgs {
    return @{
        ManagerDir     = $script:ManagerDir
        SteamCmdDir    = Resolve-ManagerPath $script:SteamCmdDirSetting
        ServerDir      = Resolve-ManagerPath $script:ServerDirSetting
        SteamCmdUrl    = $script:SteamCmdUrl
        MetamodPageUrl = $script:MetamodDownloadsUrl
        CssReleasesUrl = $script:CssReleasesUrl
        Plugins        = @($script:BundledPlugins)
        PatchScript    = Join-Path $script:ManagerDir 'patch-gameinfo.ps1'
    }
}

$script:InstallSteamCmdBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $m)) }
    function Invoke-DownloadFile([string]$Url, [string]$OutFile) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.UserAgent = 'CS2ServerManager/1.1.0'
        $req.AllowAutoRedirect = $true
        $req.Timeout = 120000
        $resp = $req.GetResponse()
        try {
            $in = $resp.GetResponseStream()
            $out = [System.IO.File]::Create($OutFile)
            try { $in.CopyTo($out) } finally { $out.Dispose(); $in.Dispose() }
        } finally { $resp.Dispose() }
    }
    function Expand-ZipTo([string]$ZipPath, [string]$DestDir) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            foreach ($entry in $zip.Entries) {
                $target = Join-Path $DestDir $entry.FullName
                $parent = Split-Path -Parent $target
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            }
        } finally { $zip.Dispose() }
    }
    function Invoke-SteamCmdLogged([string]$SteamExe, [string]$Arguments, [string]$WorkDir) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $SteamExe
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $WorkDir
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $output = New-Object System.Text.StringBuilder
        while ($null -ne ($line = $proc.StandardOutput.ReadLine())) {
            [void]$output.AppendLine($line)
            if ($line.Trim()) { $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $line)) }
        }
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        if ($stderr) {
            [void]$output.AppendLine($stderr)
            foreach ($errLine in ($stderr -split "`r?`n")) {
                if ($errLine.Trim()) { $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] [ERR] ' + $errLine)) }
            }
        }
        return @{ ExitCode = $proc.ExitCode; Output = $output.ToString() }
    }
    function Test-SteamCmdTransient([int]$Code, [string]$Output) {
        if (@(7, 8, 10, 254) -contains $Code) { return $true }
        if ($Output -match '(?i)self[- ]update|Restarting|Update complete|Timeout|timed out|Connection reset|Failed to request|state is 0x|Failed to install app|No connection|HTTP error|Download failed') { return $true }
        return $false
    }
    function Invoke-SteamCmdWithRetry([string]$SteamExe, [string]$Arguments, [string]$WorkDir, [string]$ServerDir) {
        $max = 5
        for ($i = 1; $i -le $max; $i++) {
            & $log ('SteamCMD attempt ' + $i + ' of ' + $max + '...')
            $result = Invoke-SteamCmdLogged -SteamExe $SteamExe -Arguments $Arguments -WorkDir $WorkDir
            $code = [int]$result.ExitCode
            $out = [string]$result.Output
            & $log ('SteamCMD finished with exit code ' + $code + '.')
            $exe = Join-Path $ServerDir 'game\bin\win64\cs2.exe'
            $okText = ($out -match "(?i)Success! App '730'" -or $out -match '(?i)fully installed')
            if (($code -eq 0 -or $okText) -and (Test-Path -LiteralPath $exe)) { return $true }
            if ($i -lt $max -and (Test-SteamCmdTransient $code $out -or -not (Test-Path -LiteralPath $exe))) {
                & $log 'SteamCMD reported a transient error or self-update. Retrying...'
                Start-Sleep -Seconds (3 * $i)
                continue
            }
            if (Test-Path -LiteralPath $exe) { return $true }
            return $false
        }
        return (Test-Path -LiteralPath (Join-Path $ServerDir 'game\bin\win64\cs2.exe'))
    }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $steamDir = [string]$ArgsMap.SteamCmdDir
        $serverDir = [string]$ArgsMap.ServerDir
        $steamUrl = [string]$ArgsMap.SteamCmdUrl
        New-Item -ItemType Directory -Path $steamDir, $serverDir -Force | Out-Null
        $steamExe = Join-Path $steamDir 'steamcmd.exe'
        if (-not (Test-Path -LiteralPath $steamExe)) {
            & $log 'SteamCMD not found. Downloading from Valve...'
            $zipPath = Join-Path $steamDir 'steamcmd.zip'
            Invoke-DownloadFile -Url $steamUrl -OutFile $zipPath
            & $log 'Extracting steamcmd.zip...'
            Expand-ZipTo -ZipPath $zipPath -DestDir $steamDir
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            & $log ('SteamCMD ready at ' + $steamExe)
        } else {
            & $log ('Using SteamCMD at ' + $steamExe)
        }

        & $log 'Bootstrapping SteamCMD (self-update)...'
        [void](Invoke-SteamCmdLogged -SteamExe $steamExe -Arguments '+quit' -WorkDir $steamDir)

        $args = '+force_install_dir "' + $serverDir + '" +login anonymous +app_update 730 validate +quit'
        & $log ('Installing / updating CS2 dedicated server (app 730) into ' + $serverDir)
        $ok = Invoke-SteamCmdWithRetry -SteamExe $steamExe -Arguments $args -WorkDir $steamDir -ServerDir $serverDir
        if (-not $ok) { throw 'CS2 dedicated server install did not finish. Check the log and try again.' }
        & $log 'CS2 dedicated server files are in place.'
        $gi = Join-Path $serverDir 'game\csgo\gameinfo.gi'
        $patch = [string]$ArgsMap.PatchScript
        if ((Test-Path -LiteralPath $gi) -and $patch -and (Test-Path -LiteralPath $patch)) {
            & $log 'Re-applying the Metamod search path in gameinfo.gi after app_update...'
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $patch + '"'), '-GameInfoPath', ('"' + $gi + '"')) -Wait -PassThru -WindowStyle Hidden
            if ($p.ExitCode -ne 0) { & $log ('[WARN] Metamod repair exited with code ' + $p.ExitCode + '. Use Repair Metamod after CS2 update.') }
            else { & $log 'Metamod search path checked after the CS2 update.' }
        }
        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log ('[ERROR] ' + $_.Exception.Message)
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = $(if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' })
    }
}

$script:InstallMetamodBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $m)) }
    function Invoke-DownloadFile([string]$Url, [string]$OutFile) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.UserAgent = 'CS2ServerManager/1.1.0'
        $req.AllowAutoRedirect = $true
        $req.Timeout = 120000
        $resp = $req.GetResponse()
        try {
            $in = $resp.GetResponseStream()
            $out = [System.IO.File]::Create($OutFile)
            try { $in.CopyTo($out) } finally { $out.Dispose(); $in.Dispose() }
        } finally { $resp.Dispose() }
    }
    function Expand-ZipTo([string]$ZipPath, [string]$DestDir) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            foreach ($entry in $zip.Entries) {
                $target = Join-Path $DestDir $entry.FullName
                $parent = Split-Path -Parent $target
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            }
        } finally { $zip.Dispose() }
    }
    function Get-LatestMetamodWindowsUrl([string]$PageUrl) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $html = ''
        try {
            $wc = New-Object System.Net.WebClient
            $wc.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
            $html = $wc.DownloadString($PageUrl)
        } catch { $html = '' }
        if ($html -match 'https://github.com/alliedmodders/metamod-source/releases/download/[^''"\s]+/mmsource-2\.0\.0-git\d+-windows\.zip') {
            return $Matches[0]
        }
        $api = 'https://api.github.com/repos/alliedmodders/metamod-source/releases?per_page=20'
        $wc2 = New-Object System.Net.WebClient
        $wc2.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
        $json = $wc2.DownloadString($api)
        $releases = $json | ConvertFrom-Json
        foreach ($rel in @($releases)) {
            foreach ($asset in @($rel.assets)) {
                $name = [string]$asset.name
                if ($name -match '^mmsource-2\.0\.0-git\d+-windows\.zip$') {
                    return [string]$asset.browser_download_url
                }
            }
        }
        throw 'Could not resolve the latest Metamod:Source 2.x Windows build.'
    }
    function Repair-GameInfo([string]$ServerDir, [string]$PatchScript) {
        $gi = Join-Path $ServerDir 'game\csgo\gameinfo.gi'
        if (-not (Test-Path -LiteralPath $gi)) { throw ('gameinfo.gi not found: ' + $gi) }
        if ($PatchScript -and (Test-Path -LiteralPath $PatchScript)) {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PatchScript + '"'), '-GameInfoPath', ('"' + $gi + '"')) -Wait -PassThru -WindowStyle Hidden
            if ($p.ExitCode -ne 0) { throw ('patch-gameinfo.ps1 failed with exit code ' + $p.ExitCode) }
            return
        }
        $bytes = [IO.File]::ReadAllBytes($gi)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        $text = [IO.File]::ReadAllText($gi)
        if ($text -match 'csgo/addons/metamod') { return }
        $pattern = '(?m)^([ \t]*)Game_LowViolence([ \t]+)csgo_lv([^\r\n]*)(\r?\n)'
        if ($text -notmatch $pattern) { throw 'Game_LowViolence line not found in gameinfo.gi' }
        $nl = if ($text.Contains([string][char]13 + [char]10)) { [string][char]13 + [char]10 } else { [string][char]10 }
        $evaluator = {
            param($m)
            $indent = $m.Groups[1].Value
            $sep = $m.Groups[2].Value
            return $m.Value + $indent + 'Game' + $sep + 'csgo/addons/metamod' + $nl
        }
        $new = [regex]::Replace($text, $pattern, $evaluator, 1)
        $enc = New-Object System.Text.UTF8Encoding($hasBom)
        [IO.File]::WriteAllText($gi, $new, $enc)
    }

    try {
        $serverDir = [string]$ArgsMap.ServerDir
        $csgo = Join-Path $serverDir 'game\csgo'
        if (-not (Test-Path -LiteralPath (Join-Path $serverDir 'game\bin\win64\cs2.exe'))) {
            throw 'cs2.exe was not found. Install the CS2 dedicated server first.'
        }
        $url = Get-LatestMetamodWindowsUrl ([string]$ArgsMap.MetamodPageUrl)
        & $log ('Latest Metamod:Source Windows build: ' + $url)
        $tmpZip = Join-Path $env:TEMP ('mmsource-' + [guid]::NewGuid().ToString('N') + '.zip')
        Invoke-DownloadFile -Url $url -OutFile $tmpZip
        & $log ('Extracting Metamod into ' + $csgo)
        Expand-ZipTo -ZipPath $tmpZip -DestDir $csgo
        Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        Repair-GameInfo -ServerDir $serverDir -PatchScript ([string]$ArgsMap.PatchScript)
        & $log 'Metamod:Source installed and gameinfo.gi patched.'
        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log ('[ERROR] ' + $_.Exception.Message)
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = $(if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' })
    }
}

$script:RepairMetamodBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $m)) }
    try {
        $serverDir = [string]$ArgsMap.ServerDir
        $gi = Join-Path $serverDir 'game\csgo\gameinfo.gi'
        $mm = Join-Path $serverDir 'game\csgo\addons\metamod'
        if (-not (Test-Path -LiteralPath $gi)) { throw 'gameinfo.gi not found. Install or update the CS2 server first.' }
        if (-not (Test-Path -LiteralPath $mm)) { & $log 'Metamod folder is missing. Reinstall Metamod:Source after this repair if plugins still do not load.' }
        $patch = [string]$ArgsMap.PatchScript
        if ($patch -and (Test-Path -LiteralPath $patch)) {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $patch + '"'), '-GameInfoPath', ('"' + $gi + '"')) -Wait -PassThru -WindowStyle Hidden
            if ($p.ExitCode -ne 0) { throw ('patch-gameinfo.ps1 failed with exit code ' + $p.ExitCode) }
        }
        $text = [IO.File]::ReadAllText($gi)
        if ($text -notmatch 'csgo/addons/metamod') { throw 'Metamod search path is still missing from gameinfo.gi.' }
        & $log 'Re-applied the Metamod search path in gameinfo.gi.'
        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log ('[ERROR] ' + $_.Exception.Message)
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = $(if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' })
    }
}

$script:InstallCssBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $m)) }
    function Invoke-DownloadFile([string]$Url, [string]$OutFile) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.UserAgent = 'CS2ServerManager/1.1.0'
        $req.AllowAutoRedirect = $true
        $req.Timeout = 180000
        $resp = $req.GetResponse()
        try {
            $in = $resp.GetResponseStream()
            $out = [System.IO.File]::Create($OutFile)
            try { $in.CopyTo($out) } finally { $out.Dispose(); $in.Dispose() }
        } finally { $resp.Dispose() }
    }
    function Expand-ZipTo([string]$ZipPath, [string]$DestDir) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            foreach ($entry in $zip.Entries) {
                $target = Join-Path $DestDir $entry.FullName
                $parent = Split-Path -Parent $target
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            }
        } finally { $zip.Dispose() }
    }
    try {
        $serverDir = [string]$ArgsMap.ServerDir
        $csgo = Join-Path $serverDir 'game\csgo'
        if (-not (Test-Path -LiteralPath (Join-Path $serverDir 'game\bin\win64\cs2.exe'))) {
            throw 'cs2.exe was not found. Install the CS2 dedicated server first.'
        }
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
        $json = $wc.DownloadString([string]$ArgsMap.CssReleasesUrl)
        $rel = $json | ConvertFrom-Json
        $asset = $null
        foreach ($a in @($rel.assets)) {
            if ([string]$a.name -match '^counterstrikesharp-with-runtime-windows-.*\.zip$') { $asset = $a; break }
        }
        if ($null -eq $asset) { throw 'Latest CounterStrikeSharp release has no Windows runtime ZIP.' }
        $url = [string]$asset.browser_download_url
        & $log ('Latest CounterStrikeSharp with runtime: ' + [string]$rel.tag_name + ' (' + [string]$asset.name + ')')
        $tmpZip = Join-Path $env:TEMP ('cssharp-' + [guid]::NewGuid().ToString('N') + '.zip')
        Invoke-DownloadFile -Url $url -OutFile $tmpZip
        & $log ('Extracting CounterStrikeSharp into ' + $csgo)
        Expand-ZipTo -ZipPath $tmpZip -DestDir $csgo
        Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        $dll = Join-Path $csgo 'addons\counterstrikesharp\api\CounterStrikeSharp.API.dll'
        if (-not (Test-Path -LiteralPath $dll)) {
            & $log 'CounterStrikeSharp extracted. API DLL path may differ by version; continuing.'
        }
        & $log 'CounterStrikeSharp installed.'
        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log ('[ERROR] ' + $_.Exception.Message)
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = $(if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' })
    }
}

$script:DeployPluginsBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $m)) }
    try {
        $managerDir = [string]$ArgsMap.ManagerDir
        $serverDir = [string]$ArgsMap.ServerDir
        $csgo = Join-Path $serverDir 'game\csgo'
        if (-not (Test-Path -LiteralPath $csgo)) { throw 'game\csgo is not present yet. Install the CS2 dedicated server first.' }
        $pluginRoot = Join-Path $csgo 'addons\counterstrikesharp\plugins'
        $configRoot = Join-Path $csgo 'addons\counterstrikesharp\configs\plugins'
        New-Item -ItemType Directory -Path $pluginRoot, $configRoot -Force | Out-Null
        foreach ($name in @($ArgsMap.Plugins)) {
            $srcPlugin = Join-Path $managerDir ('game\csgo\addons\counterstrikesharp\plugins\' + $name)
            if (-not (Test-Path -LiteralPath $srcPlugin)) {
                $srcPlugin = Join-Path $managerDir ('plugins\' + $name + '\bin')
            }
            if (Test-Path -LiteralPath $srcPlugin) {
                $dst = Join-Path $pluginRoot $name
                New-Item -ItemType Directory -Path $dst -Force | Out-Null
                Copy-Item -Path (Join-Path $srcPlugin '*') -Destination $dst -Recurse -Force
                & $log ('Deployed plugin ' + $name)
            } else {
                & $log ('[WARN] Bundled plugin not found: ' + $name)
            }
            $srcCfg = Join-Path $managerDir ('game\csgo\addons\counterstrikesharp\configs\plugins\' + $name)
            if (-not (Test-Path -LiteralPath $srcCfg)) {
                $srcCfg = Join-Path $managerDir ('plugins\' + $name + '\bin')
            }
            if (Test-Path -LiteralPath $srcCfg) {
                $dstCfg = Join-Path $configRoot $name
                New-Item -ItemType Directory -Path $dstCfg -Force | Out-Null
                Get-ChildItem -LiteralPath $srcCfg -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dstCfg $_.Name) -Force
                }
            }
        }
        $modeSrc = Join-Path $managerDir 'game\csgo\cfg\gamemode_deathmatch_server.cfg'
        $modeDstDir = Join-Path $csgo 'cfg'
        if (Test-Path -LiteralPath $modeSrc) {
            New-Item -ItemType Directory -Path $modeDstDir -Force | Out-Null
            Copy-Item -LiteralPath $modeSrc -Destination (Join-Path $modeDstDir 'gamemode_deathmatch_server.cfg') -Force
            & $log 'Deployed gamemode_deathmatch_server.cfg'
        }
        $cfgSrc = Join-Path $managerDir 'server.cfg'
        $cfgDst = Join-Path $serverDir 'server.cfg'
        if ((Test-Path -LiteralPath $cfgSrc) -and -not (Test-Path -LiteralPath $cfgDst)) {
            Copy-Item -LiteralPath $cfgSrc -Destination $cfgDst -Force
            & $log 'Copied starter server.cfg into the server folder.'
        }
        & $log 'Bundled plugins and configs are in place.'
        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log ('[ERROR] ' + $_.Exception.Message)
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = $(if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' })
    }
}

$script:FullInstallBlock = {
    param($State, $ArgsMap)
    $log = { param($m) $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $m)) }
    function Invoke-DownloadFile([string]$Url, [string]$OutFile) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.UserAgent = 'CS2ServerManager/1.1.0'
        $req.AllowAutoRedirect = $true
        $req.Timeout = 180000
        $resp = $req.GetResponse()
        try {
            $in = $resp.GetResponseStream()
            $out = [System.IO.File]::Create($OutFile)
            try { $in.CopyTo($out) } finally { $out.Dispose(); $in.Dispose() }
        } finally { $resp.Dispose() }
    }
    function Expand-ZipTo([string]$ZipPath, [string]$DestDir) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            foreach ($entry in $zip.Entries) {
                $target = Join-Path $DestDir $entry.FullName
                $parent = Split-Path -Parent $target
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            }
        } finally { $zip.Dispose() }
    }
    function Invoke-SteamCmdLogged([string]$SteamExe, [string]$Arguments, [string]$WorkDir) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $SteamExe
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $WorkDir
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $output = New-Object System.Text.StringBuilder
        while ($null -ne ($line = $proc.StandardOutput.ReadLine())) {
            [void]$output.AppendLine($line)
            if ($line.Trim()) { $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $line)) }
        }
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        if ($stderr) {
            [void]$output.AppendLine($stderr)
            foreach ($errLine in ($stderr -split "`r?`n")) {
                if ($errLine.Trim()) { $State.LogQueue.Enqueue(('[' + (Get-Date).ToString('HH:mm:ss') + '] [ERR] ' + $errLine)) }
            }
        }
        return @{ ExitCode = $proc.ExitCode; Output = $output.ToString() }
    }
    function Test-SteamCmdTransient([int]$Code, [string]$Output) {
        if (@(7, 8, 10, 254) -contains $Code) { return $true }
        if ($Output -match '(?i)self[- ]update|Restarting|Update complete|Timeout|timed out|Connection reset|Failed to request|state is 0x|Failed to install app|No connection|HTTP error|Download failed') { return $true }
        return $false
    }
    function Get-LatestMetamodWindowsUrl([string]$PageUrl) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $html = ''
        try {
            $wc = New-Object System.Net.WebClient
            $wc.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
            $html = $wc.DownloadString($PageUrl)
        } catch { $html = '' }
        if ($html -match 'https://github.com/alliedmodders/metamod-source/releases/download/[^''"\s]+/mmsource-2\.0\.0-git\d+-windows\.zip') {
            return $Matches[0]
        }
        $api = 'https://api.github.com/repos/alliedmodders/metamod-source/releases?per_page=20'
        $wc2 = New-Object System.Net.WebClient
        $wc2.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
        $json = $wc2.DownloadString($api)
        $releases = $json | ConvertFrom-Json
        foreach ($rel in @($releases)) {
            foreach ($asset in @($rel.assets)) {
                if ([string]$asset.name -match '^mmsource-2\.0\.0-git\d+-windows\.zip$') {
                    return [string]$asset.browser_download_url
                }
            }
        }
        throw 'Could not resolve the latest Metamod:Source 2.x Windows build.'
    }
    function Repair-GameInfo([string]$ServerDir, [string]$PatchScript) {
        $gi = Join-Path $ServerDir 'game\csgo\gameinfo.gi'
        if (-not (Test-Path -LiteralPath $gi)) { throw ('gameinfo.gi not found: ' + $gi) }
        if ($PatchScript -and (Test-Path -LiteralPath $PatchScript)) {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PatchScript + '"'), '-GameInfoPath', ('"' + $gi + '"')) -Wait -PassThru -WindowStyle Hidden
            if ($p.ExitCode -ne 0) { throw ('patch-gameinfo.ps1 failed with exit code ' + $p.ExitCode) }
        }
    }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $steamDir = [string]$ArgsMap.SteamCmdDir
        $serverDir = [string]$ArgsMap.ServerDir
        $managerDir = [string]$ArgsMap.ManagerDir
        New-Item -ItemType Directory -Path $steamDir, $serverDir -Force | Out-Null
        $steamExe = Join-Path $steamDir 'steamcmd.exe'
        if (-not (Test-Path -LiteralPath $steamExe)) {
            & $log 'SteamCMD not found. Downloading from Valve...'
            $zipPath = Join-Path $steamDir 'steamcmd.zip'
            Invoke-DownloadFile -Url ([string]$ArgsMap.SteamCmdUrl) -OutFile $zipPath
            Expand-ZipTo -ZipPath $zipPath -DestDir $steamDir
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            & $log 'SteamCMD extracted.'
        }
        & $log 'Bootstrapping SteamCMD (self-update)...'
        [void](Invoke-SteamCmdLogged -SteamExe $steamExe -Arguments '+quit' -WorkDir $steamDir)

        $steamArgs = '+force_install_dir "' + $serverDir + '" +login anonymous +app_update 730 validate +quit'
        $ok = $false
        for ($i = 1; $i -le 5; $i++) {
            & $log ('SteamCMD app_update 730 attempt ' + $i + ' of 5...')
            $result = Invoke-SteamCmdLogged -SteamExe $steamExe -Arguments $steamArgs -WorkDir $steamDir
            $code = [int]$result.ExitCode
            $out = [string]$result.Output
            & $log ('SteamCMD finished with exit code ' + $code + '.')
            $exe = Join-Path $serverDir 'game\bin\win64\cs2.exe'
            if ((($code -eq 0) -or ($out -match "(?i)Success! App '730'") -or ($out -match '(?i)fully installed')) -and (Test-Path -LiteralPath $exe)) { $ok = $true; break }
            if ($i -lt 5 -and ((Test-SteamCmdTransient $code $out) -or -not (Test-Path -LiteralPath $exe))) {
                & $log 'Retrying SteamCMD after a transient error or self-update...'
                Start-Sleep -Seconds (3 * $i)
                continue
            }
            if (Test-Path -LiteralPath $exe) { $ok = $true; break }
        }
        if (-not $ok) { throw 'CS2 dedicated server install did not finish.' }
        & $log 'CS2 dedicated server is installed. Re-applying Metamod, CounterStrikeSharp, and bundled plugins...'

        $csgo = Join-Path $serverDir 'game\csgo'
        $mmUrl = Get-LatestMetamodWindowsUrl ([string]$ArgsMap.MetamodPageUrl)
        & $log ('Metamod: ' + $mmUrl)
        $mmZip = Join-Path $env:TEMP ('mmsource-' + [guid]::NewGuid().ToString('N') + '.zip')
        Invoke-DownloadFile -Url $mmUrl -OutFile $mmZip
        Expand-ZipTo -ZipPath $mmZip -DestDir $csgo
        Remove-Item -LiteralPath $mmZip -Force -ErrorAction SilentlyContinue
        Repair-GameInfo -ServerDir $serverDir -PatchScript ([string]$ArgsMap.PatchScript)
        & $log 'Metamod installed and gameinfo.gi patched after the CS2 update.'

        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
        $rel = ($wc.DownloadString([string]$ArgsMap.CssReleasesUrl) | ConvertFrom-Json)
        $asset = $null
        foreach ($a in @($rel.assets)) {
            if ([string]$a.name -match '^counterstrikesharp-with-runtime-windows-.*\.zip$') { $asset = $a; break }
        }
        if ($null -eq $asset) { throw 'Latest CounterStrikeSharp release has no Windows runtime ZIP.' }
        & $log ('CounterStrikeSharp: ' + [string]$asset.name)
        $cssZip = Join-Path $env:TEMP ('cssharp-' + [guid]::NewGuid().ToString('N') + '.zip')
        Invoke-DownloadFile -Url ([string]$asset.browser_download_url) -OutFile $cssZip
        Expand-ZipTo -ZipPath $cssZip -DestDir $csgo
        Remove-Item -LiteralPath $cssZip -Force -ErrorAction SilentlyContinue

        $pluginRoot = Join-Path $csgo 'addons\counterstrikesharp\plugins'
        $configRoot = Join-Path $csgo 'addons\counterstrikesharp\configs\plugins'
        New-Item -ItemType Directory -Path $pluginRoot, $configRoot -Force | Out-Null
        foreach ($name in @($ArgsMap.Plugins)) {
            $srcPlugin = Join-Path $managerDir ('game\csgo\addons\counterstrikesharp\plugins\' + $name)
            if (-not (Test-Path -LiteralPath $srcPlugin)) { $srcPlugin = Join-Path $managerDir ('plugins\' + $name + '\bin') }
            if (Test-Path -LiteralPath $srcPlugin) {
                $dst = Join-Path $pluginRoot $name
                New-Item -ItemType Directory -Path $dst -Force | Out-Null
                Copy-Item -Path (Join-Path $srcPlugin '*') -Destination $dst -Recurse -Force
                & $log ('Deployed plugin ' + $name)
            }
            $srcCfg = Join-Path $managerDir ('game\csgo\addons\counterstrikesharp\configs\plugins\' + $name)
            if (Test-Path -LiteralPath $srcCfg) {
                $dstCfg = Join-Path $configRoot $name
                New-Item -ItemType Directory -Path $dstCfg -Force | Out-Null
                Get-ChildItem -LiteralPath $srcCfg -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dstCfg $_.Name) -Force
                }
            }
        }
        $modeSrc = Join-Path $managerDir 'game\csgo\cfg\gamemode_deathmatch_server.cfg'
        if (Test-Path -LiteralPath $modeSrc) {
            New-Item -ItemType Directory -Path (Join-Path $csgo 'cfg') -Force | Out-Null
            Copy-Item -LiteralPath $modeSrc -Destination (Join-Path $csgo 'cfg\gamemode_deathmatch_server.cfg') -Force
        }
        Repair-GameInfo -ServerDir $serverDir -PatchScript ([string]$ArgsMap.PatchScript)
        & $log 'Full install finished. You can start the server from the main window.'
        $State.Success = $true
        & $log '=== Completed ==='
    } catch {
        $State.Success = $false
        & $log ('[ERROR] ' + $_.Exception.Message)
    } finally {
        $State.Busy = $false
        $State.Completed = $true
        $State.StatusText = $(if ($State.Success) { 'Completed successfully' } else { 'Finished with errors' })
    }
}

function Get-ManagerFirewallRuleDefs {
    $port = [int]$script:GamePort
    if ($port -le 0) { $port = 27015 }
    return @(
        @{ Name = 'CS2 Server Manager - Game UDP'; Proto = 'UDP'; Port = $port; Kind = 'Game' },
        @{ Name = 'CS2 Server Manager - Game TCP'; Proto = 'TCP'; Port = $port; Kind = 'GameTcp' },
        @{ Name = 'CS2 Server Manager - RCON TCP'; Proto = 'TCP'; Port = $port; Kind = 'Rcon' }
    )
}

function Get-RemoteScopeKind {
    param([string]$Remote)
    $parts = @(([string]$Remote -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($parts.Count -eq 1 -and $parts[0] -ieq 'Any') { return 'Any' }
    $norm = @($parts | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
    $hasLocal = ($norm -contains 'localsubnet')
    $hasTail = [bool](@($norm | Where-Object { $_ -like '100.64.0.0/10' -or $_ -like '100.64.0.0/255.192.0.0' }).Count)
    if ($hasLocal -and $hasTail -and $norm.Count -eq 2) { return 'Private' }
    return 'Other'
}

function Get-ManagerFirewallSnapshot {
    $rows = New-Object System.Collections.ArrayList
    foreach ($d in (Get-ManagerFirewallRuleDefs)) {
        $rules = @(Get-NetFirewallRule -DisplayName $d.Name -ErrorAction SilentlyContinue)
        if ($rules.Count -eq 0) {
            [void]$rows.Add([pscustomobject]@{ Name = $d.Name; Kind = $d.Kind; Exists = $false; Remote = ''; Scope = 'Missing' })
            continue
        }
        foreach ($rule in $rules) {
            $af = $rule | Get-NetFirewallAddressFilter
            $remote = (@($af.RemoteAddress) | ForEach-Object { [string]$_ }) -join ','
            $scope = Get-RemoteScopeKind $remote
            if ([string]$rule.Enabled -ne 'True' -or [string]$rule.Action -ne 'Allow') { $scope = 'Other' }
            [void]$rows.Add([pscustomobject]@{ Name = $d.Name; Kind = $d.Kind; Exists = $true; Remote = $remote; Scope = $scope })
        }
    }
    return $rows.ToArray()
}

function Get-DetectedNetworkMode {
    try {
        $snap = @(Get-ManagerFirewallSnapshot)
        $present = @($snap | Where-Object { $_.Exists })
        $info = @{ Mode = 'Unknown'; Snapshot = $snap }
        if ($present.Count -eq 0) { $info.Mode = 'Incomplete'; return $info }
        if ($present.Count -lt $snap.Count) { $info.Mode = 'Incomplete'; return $info }
        $game = @($snap | Where-Object { $_.Kind -eq 'Game' })
        $tcp = @($snap | Where-Object { $_.Kind -eq 'GameTcp' -or $_.Kind -eq 'Rcon' })
        $gamePrivate = (@($game | Where-Object { $_.Scope -ne 'Private' }).Count -eq 0)
        $gamePublic = (@($game | Where-Object { $_.Scope -ne 'Any' }).Count -eq 0)
        $tcpOk = (@($tcp | Where-Object { $_.Scope -ne 'Private' }).Count -eq 0)
        if ($gamePrivate -and $tcpOk) { $info.Mode = 'Private' }
        elseif ($gamePublic -and $tcpOk) { $info.Mode = 'Public' }
        else { $info.Mode = 'Mixed' }
        return $info
    } catch {
        return @{ Mode = 'Unknown'; Snapshot = @() }
    }
}

function New-NetworkModeHelperScript {
    param(
        [ValidateSet('Private', 'Public')][string]$Mode,
        [string]$ResultPath
    )
    $gameRemote = if ($Mode -eq 'Public') { "@('Any')" } else { "@('LocalSubnet','100.64.0.0/10')" }
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('$ErrorActionPreference = ''Continue''')
    [void]$lines.Add('$resultPath = ''' + $ResultPath.Replace("'", "''") + '''')
    [void]$lines.Add('try {')
    [void]$lines.Add('  $rules = @(')
    foreach ($d in (Get-ManagerFirewallRuleDefs)) {
        $remote = if ($d.Kind -eq 'Rcon' -or $d.Kind -eq 'GameTcp') { "@('LocalSubnet','100.64.0.0/10')" } else { $gameRemote }
        [void]$lines.Add("    @{ Name='$($d.Name)'; Proto='$($d.Proto)'; Port=$([int]$d.Port); Remote=$remote }")
    }
    [void]$lines.Add('  )')
    [void]$lines.Add('  foreach ($r in $rules) {')
    [void]$lines.Add('    Get-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue')
    [void]$lines.Add('    New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Action Allow -Protocol $r.Proto -LocalPort $r.Port -RemoteAddress $r.Remote -Description ''CS2 Server Manager rule'' | Out-Null')
    [void]$lines.Add('  }')
    [void]$lines.Add('  if (Test-Path -LiteralPath $resultPath) { }')
    [void]$lines.Add('  Set-Content -LiteralPath $resultPath -Value ''OK'' -Encoding ASCII')
    [void]$lines.Add('} catch {')
    [void]$lines.Add('  Set-Content -LiteralPath $resultPath -Value (''FAIL: '' + $_.Exception.Message) -Encoding ASCII')
    [void]$lines.Add('  exit 1')
    [void]$lines.Add('}')
    return ($lines -join [Environment]::NewLine)
}

function Invoke-NetworkModeFirewallChange {
    param([ValidateSet('Private', 'Public')][string]$Mode)
    $stamp = [guid]::NewGuid().ToString('N')
    $resultPath = Join-Path $env:TEMP ('CS2ServerManager_NetMode_Result_' + $stamp + '.txt')
    $scriptPath = Join-Path $env:TEMP ('CS2ServerManager_NetMode_' + $stamp + '.ps1')
    $body = New-NetworkModeHelperScript -Mode $Mode -ResultPath $resultPath
    [System.IO.File]::WriteAllText($scriptPath, $body, (New-Object System.Text.UTF8Encoding $true))
    $outcome = @{ Ok = $false; Cancelled = $false; Message = '' }
    try {
        $isAdmin = $false
        try {
            $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        } catch { }
        if ($isAdmin) {
            $p = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $scriptPath + '"')) -Wait -PassThru -WindowStyle Hidden
        } else {
            $p = Start-Process powershell.exe -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $scriptPath + '"')) -Wait -PassThru -WindowStyle Hidden
        }
        if (Test-Path -LiteralPath $resultPath) {
            $txt = ([string](Get-Content -LiteralPath $resultPath -Raw)).Trim()
            if ($txt -eq 'OK') { $outcome.Ok = $true }
            else { $outcome.Message = $txt }
        } else {
            $outcome.Message = 'The firewall helper did not report a result.'
        }
    } catch {
        $msg = [string]$_.Exception.Message
        if ($msg -match '(?i)cancel') {
            $outcome.Cancelled = $true
            $outcome.Message = $msg
        } else {
            $outcome.Message = $msg
        }
    } finally {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    }
    return $outcome
}

function Update-NetworkModeUi {
    if (-not $ui.TxtNetworkModeBadge) { return }
    $info = Get-DetectedNetworkMode
    $mode = [string]$info.Mode
    switch ($mode) {
        'Private' { $ui.TxtNetworkModeBadge.Text = 'PRIVATE'; $ui.BadgeNetworkMode.Background = Get-Brush '#166534' }
        'Public'  { $ui.TxtNetworkModeBadge.Text = 'PUBLIC';  $ui.BadgeNetworkMode.Background = Get-Brush '#B45309' }
        'Mixed'   { $ui.TxtNetworkModeBadge.Text = 'MIXED';   $ui.BadgeNetworkMode.Background = Get-Brush '#991B1B' }
        'Incomplete' { $ui.TxtNetworkModeBadge.Text = 'NOT SET'; $ui.BadgeNetworkMode.Background = Get-Brush '#991B1B' }
        default   { $ui.TxtNetworkModeBadge.Text = 'UNKNOWN'; $ui.BadgeNetworkMode.Background = Get-Brush '#374151' }
    }
    $port = [int]$script:GamePort
    $ui.TxtNetworkModeDetail.Text = 'Private limits game UDP ' + $port + ' to this local network plus Tailscale (100.64.0.0/10). Public allows game UDP from anywhere. CS2 RCON uses TCP on the same port, so TCP stays limited to the local network plus Tailscale in both modes. Changing mode asks for Windows administrator permission and only edits rules named "CS2 Server Manager - ...".'
    if ($mode -eq 'Public' -or $script:NetworkMode -eq 'Public') {
        $lan = [string]$script:LanIp
        $pub = if ($script:PublicIpText) { $script:PublicIpText } else { 'looking up...' }
        $check = @(
            ('Router port-forward checklist (forward to this PC, LAN IP {0}):' -f $lan),
            ('  [ ] UDP ' + $port + '  (game traffic)'),
            ('  [ ] Do NOT forward TCP ' + $port + ' (CS2 RCON uses this port; the manager keeps TCP on LAN + Tailscale only).'),
            '  [ ] Create a Game Server Login Token (GSLT) and paste it above. Public internet servers need it.',
            ('Public IP: {0}. Outside players connect with: connect YOUR_PUBLIC_IP:{1}' -f $pub, $port)
        ) -join [Environment]::NewLine
        $ui.TxtPublicChecklist.Text = $check
        $ui.PanelPublicChecklist.Visibility = 'Visible'
    } else {
        $ui.PanelPublicChecklist.Visibility = 'Collapsed'
    }
}

function Set-NetworkMode {
    param([ValidateSet('Private', 'Public')][string]$Mode)
    Save-InstallerSettingsQuiet
    Write-InstallLog ('Applying ' + $Mode + ' firewall mode. Approve the Windows administrator prompt if it appears...')
    $outcome = Invoke-NetworkModeFirewallChange -Mode $Mode
    if ($outcome.Cancelled) {
        Write-InstallLog 'Public/Private change cancelled at the UAC prompt.'
        Update-NetworkModeUi
        return
    }
    if (-not $outcome.Ok) {
        Write-InstallLog ('[WARN] Public/Private change failed: ' + $outcome.Message)
        Update-NetworkModeUi
        return
    }
    $script:NetworkMode = $Mode
    Save-InstallerSettingsQuiet
    Write-InstallLog ('Server access set to ' + $Mode + '. RCON stays limited to the local network and Tailscale.')
    Update-NetworkModeUi
}

function Start-PublicIpLookup {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'CS2ServerManager/1.1.0')
        $ip = ([string]$wc.DownloadString('https://api.ipify.org')).Trim()
        if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { $script:PublicIpText = $ip }
        else { $script:PublicIpText = 'unavailable' }
    } catch {
        $script:PublicIpText = 'unavailable'
    }
}

function Initialize-InstallerUi {
    Apply-InstallerSettingsToUi
    Start-InstallLogTimer
    try { Start-PublicIpLookup } catch { }
    Update-NetworkModeUi
    $detected = Find-ExistingCs2Install
    if ($detected -and -not (Test-Cs2ServerDir (Resolve-ManagerPath $script:ServerDirSetting))) {
        Write-Log ('Existing CS2 install detected at ' + $detected + '. Open Setup & Installer to use it.')
    } elseif (-not (Test-Cs2ServerDir $script:RootDir)) {
        Write-Log 'No CS2 dedicated server found yet. Open Setup & Installer and click Install.'
        try { $ui.MainTabs.SelectedIndex = 2 } catch { }
    }
}

function Register-InstallerEvents {
    $ui.BtnBrowseServer.Add_Click({
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
            $dlg.Description = 'Choose the CS2 dedicated server folder'
            $dlg.ShowNewFolderButton = $true
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                $ui.TxtPathServer.Text = Get-RelativeManagerPath $dlg.SelectedPath
                Update-InstallDetectUi
            }
        } catch { Write-Log ('Browse failed: ' + $_.Exception.Message) }
    })
    $ui.BtnSavePaths.Add_Click({
        try {
            Save-InstallerSettingsQuiet
            Update-InstallDetectUi
            Write-Log ('Saved install paths. Server folder: ' + $script:RootDir)
        } catch { Write-Log ('Save paths failed: ' + $_.Exception.Message) }
    })
    $ui.BtnUseDetected.Add_Click({
        try {
            $detected = [string]$ui.BtnUseDetected.Tag
            if (-not $detected) { $detected = Find-ExistingCs2Install }
            if (-not $detected) { Write-Log 'No existing install was detected.'; return }
            $ui.TxtPathServer.Text = Get-RelativeManagerPath $detected
            Save-InstallerSettingsQuiet
            Update-InstallDetectUi
            Write-Log ('Using existing CS2 install at ' + $detected)
        } catch { Write-Log ('Use detected install failed: ' + $_.Exception.Message) }
    })
    $ui.TxtPathServer.Add_LostFocus({ try { Update-InstallDetectUi } catch { } })
    $ui.BtnInstallAll.Add_Click({
        try {
            if (@(Get-DedicatedServerProcesses).Count -gt 0) {
                $answer = [System.Windows.MessageBox]::Show("The dedicated server is running. Stop it before installing or updating?`n`nYes = stop and continue.", 'CS2 Server Manager', 'YesNo', 'Warning')
                if ($answer -ne 'Yes') { return }
                Stop-DedicatedServer
            }
            Start-BackgroundInstallTask -ActionName 'Full install (SteamCMD + CS2 + Metamod + CounterStrikeSharp + plugins)' -TaskBlock $script:FullInstallBlock -TaskArgs (Get-InstallTaskArgs)
        } catch { Write-Log ('Install failed: ' + $_.Exception.Message) }
    })
    $ui.BtnInstallServer.Add_Click({
        try {
            if (@(Get-DedicatedServerProcesses).Count -gt 0) {
                $answer = [System.Windows.MessageBox]::Show("The dedicated server is running. Updating while it runs can fail.`n`nStop the server and continue?", 'CS2 Server Manager', 'YesNo', 'Warning')
                if ($answer -ne 'Yes') { return }
                Stop-DedicatedServer
            }
            Start-BackgroundInstallTask -ActionName 'Install / Update CS2 Server (SteamCMD)' -TaskBlock $script:InstallSteamCmdBlock -TaskArgs (Get-InstallTaskArgs)
        } catch { Write-Log ('SteamCMD install failed: ' + $_.Exception.Message) }
    })
    $ui.BtnInstallMetamod.Add_Click({
        try { Start-BackgroundInstallTask -ActionName 'Install / Update Metamod:Source' -TaskBlock $script:InstallMetamodBlock -TaskArgs (Get-InstallTaskArgs) } catch { Write-Log ('Metamod install failed: ' + $_.Exception.Message) }
    })
    $ui.BtnInstallCss.Add_Click({
        try { Start-BackgroundInstallTask -ActionName 'Install / Update CounterStrikeSharp' -TaskBlock $script:InstallCssBlock -TaskArgs (Get-InstallTaskArgs) } catch { Write-Log ('CounterStrikeSharp install failed: ' + $_.Exception.Message) }
    })
    $ui.BtnDeployPlugins.Add_Click({
        try { Start-BackgroundInstallTask -ActionName 'Redeploy bundled plugins and configs' -TaskBlock $script:DeployPluginsBlock -TaskArgs (Get-InstallTaskArgs) } catch { Write-Log ('Plugin deploy failed: ' + $_.Exception.Message) }
    })
    $ui.BtnRepairMetamod.Add_Click({
        try { Start-BackgroundInstallTask -ActionName 'Repair Metamod after CS2 update' -TaskBlock $script:RepairMetamodBlock -TaskArgs (Get-InstallTaskArgs) } catch { Write-Log ('Metamod repair failed: ' + $_.Exception.Message) }
    })
    $ui.BtnNetworkPrivate.Add_Click({ try { Set-NetworkMode 'Private' } catch { Write-Log ('Firewall failed: ' + $_.Exception.Message) } })
    $ui.BtnNetworkPublic.Add_Click({ try { Set-NetworkMode 'Public' } catch { Write-Log ('Firewall failed: ' + $_.Exception.Message) } })
    $ui.BtnNetworkRefresh.Add_Click({ try { Update-NetworkModeUi } catch { Write-Log ('Firewall refresh failed: ' + $_.Exception.Message) } })
    $ui.BtnClearInstallLog.Add_Click({ try { $ui.TxtInstallLog.Clear() } catch { } })
    $ui.LnkGslt.Add_RequestNavigate({
        param($sender, $e)
        try { Start-Process $e.Uri.AbsoluteUri | Out-Null } catch { }
        $e.Handled = $true
    })
    $ui.TxtGamePort.Add_LostFocus({
        try { Save-InstallerSettingsQuiet; Update-NetworkModeUi } catch { }
    })
    $ui.TxtGslt.Add_LostFocus({
        try { Save-InstallerSettingsQuiet } catch { }
    })
}
