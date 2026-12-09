#requires -Version 5.1
<#
Локальная файловая база метаданных (state\meta-ib) и ускорение сборки/разборки внешних обработок (.epf/.erf)
через ibcmd.exe без запуска GUI Конфигуратора и без расхода серверных сеансов.

Подключается точкой из install.ps1, run.ps1, deploy.ps1. При прямом запуске с ключом -SyncBackground
актуализирует state\meta-ib в фоновом процессе (дамп main.cf и загрузка в файловую базу через ibcmd),
не добавляя шагов в прогон гейта, обновление базы или установщик.
#>
param(
    [switch]$SyncBackground,
    [string]$RootDir = '',
    [string]$ConfigPath = '',
    [string]$ConfigVersion = '',
    [switch]$Force
)

function Get-GateIbcmdPath {
    param(
        [string]$V8Exe = '',
        [string]$ExplicitPath = '',
        [string]$RootDir = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        $resolvedExplicit = if (-not [System.IO.Path]::IsPathRooted($ExplicitPath) -and -not [string]::IsNullOrWhiteSpace($RootDir)) {
            Join-Path $RootDir $ExplicitPath
        }
        else {
            $ExplicitPath
        }
        if (Test-Path -LiteralPath $resolvedExplicit -PathType Leaf) {
            return $resolvedExplicit
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($RootDir)) {
        $portableIbcmd = Join-Path (Join-Path (Join-Path $RootDir '1c-ibcmd') 'bin') 'ibcmd.exe'
        if (Test-Path -LiteralPath $portableIbcmd -PathType Leaf) {
            return $portableIbcmd
        }
    }
    $majorMinor = ''
    $searchRoots = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($V8Exe)) {
        $binDir = Split-Path -Parent $V8Exe
        if ($binDir) {
            $candidate = Join-Path $binDir 'ibcmd.exe'
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
            $verDir = Split-Path -Parent $binDir
            if ($verDir) {
                $verLeaf = Split-Path -Leaf $verDir
                if ($verLeaf -match '^(\d+\.\d+)\.') { $majorMinor = $Matches[1] }
                $parent1c = Split-Path -Parent $verDir
                if ($parent1c -and (Test-Path -LiteralPath $parent1c -PathType Container)) {
                    $searchRoots.Add($parent1c)
                }
            }
        }
    }
    if ($majorMinor) {
        foreach ($pf in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
            if (-not $pf) { continue }
            $p1c = Join-Path $pf '1cv8'
            if ((Test-Path -LiteralPath $p1c -PathType Container) -and ($searchRoots -notcontains $p1c)) {
                $searchRoots.Add($p1c)
            }
        }
        $candidates = New-Object System.Collections.Generic.List[object]
        foreach ($rootDir in $searchRoots) {
            foreach ($dir in @(Get-ChildItem -LiteralPath $rootDir -Directory -ErrorAction SilentlyContinue)) {
                if ($dir.Name -notmatch ('^' + [regex]::Escape($majorMinor) + '\.\d+(?:\.\d+)?$')) { continue }
                $exe = Join-Path (Join-Path $dir.FullName 'bin') 'ibcmd.exe'
                if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { continue }
                $ver = $null
                try { $ver = [version]$dir.Name } catch { $ver = [version]'0.0.0.0' }
                $candidates.Add([pscustomobject]@{ Ver = $ver; Path = $exe })
            }
        }
        if ($candidates.Count -gt 0) {
            $best = $candidates | Sort-Object Ver -Descending | Select-Object -First 1
            return [string]$best.Path
        }
    }
    $cmd = Get-Command 'ibcmd.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd -and $cmd.Path -and (Test-Path -LiteralPath $cmd.Path -PathType Leaf)) {
        return [string]$cmd.Path
    }
    return ''
}

function Get-GateMetaIbPaths {
    param([string]$RootDir)
    $baseDir = Join-Path (Join-Path $RootDir 'state') 'meta-ib'
    $toolsDir = Join-Path $RootDir 'tools'
    return [pscustomobject]@{
        BaseDir      = $baseDir
        DbDir        = (Join-Path $baseDir 'db')
        DbFile       = (Join-Path (Join-Path $baseDir 'db') '1Cv8.1CD')
        DataDir      = (Join-Path $baseDir 'sa-data')
        StateFile    = (Join-Path $baseDir 'meta-state.json')
        LockFile     = (Join-Path $baseDir '.meta-ib.lock')
        SyncLog      = (Join-Path $baseDir 'sync.log')
        EmptyIbDir   = (Join-Path $toolsDir 'empty-ib')
        EmptyDbFile  = (Join-Path (Join-Path $toolsDir 'empty-ib') '1Cv8.1CD')
        EmptyDataDir = (Join-Path $toolsDir 'empty-ib-sa')
    }
}

function Write-GateMetaIbLog {
    param([string]$RootDir, [string]$Message)
    try {
        $paths = Get-GateMetaIbPaths $RootDir
        New-Item -ItemType Directory -Path $paths.BaseDir -Force | Out-Null
        $line = "{0:yyyy-MM-dd HH:mm:ss} {1}`r`n" -f (Get-Date), $Message
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::AppendAllText($paths.SyncLog, $line, $utf8Bom)
    }
    catch {
        Write-Verbose ("meta-ib log skipped: {0}" -f $_.Exception.Message)
    }
}

function Read-GateMetaIbState {
    param([string]$RootDir)
    $paths = Get-GateMetaIbPaths $RootDir
    if (-not (Test-Path -LiteralPath $paths.StateFile -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($paths.StateFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $parsed = ConvertFrom-Json -InputObject $raw
        $cfgVer = ''
        if ($parsed.PSObject.Properties['configVersion'] -and $null -ne $parsed.configVersion) { $cfgVer = [string]$parsed.configVersion }
        $builtAt = ''
        if ($parsed.PSObject.Properties['builtAt'] -and $null -ne $parsed.builtAt) { $builtAt = [string]$parsed.builtAt }
        $needsRefresh = $false
        if ($parsed.PSObject.Properties['needsRefresh']) { $needsRefresh = [bool]$parsed.needsRefresh }
        return @{
            configVersion   = $cfgVer
            builtAt         = $builtAt
            needsRefresh    = $needsRefresh
            hasApply        = $false
            seesExtMetadata = $false
        }
    }
    catch { return $null }
}

function Write-GateMetaIbState {
    param([string]$RootDir, [hashtable]$State)
    $paths = Get-GateMetaIbPaths $RootDir
    New-Item -ItemType Directory -Path $paths.BaseDir -Force | Out-Null
    $payload = [ordered]@{
        configVersion   = [string]($(if ($State.ContainsKey('configVersion')) { $State['configVersion'] } else { '' }))
        builtAt         = [string]($(if ($State.ContainsKey('builtAt')) { $State['builtAt'] } else { (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') }))
        needsRefresh    = [bool]($(if ($State.ContainsKey('needsRefresh')) { $State['needsRefresh'] } else { $false }))
        hasApply        = $false
        seesExtMetadata = $false
    }
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($paths.StateFile, (ConvertTo-Json -InputObject $payload -Depth 4), $utf8Bom)
}

function Set-GateMetaIbNeedsRefresh {
    param([string]$RootDir, [string]$Reason = '')
    try {
        $paths = Get-GateMetaIbPaths $RootDir
        if (-not (Test-Path -LiteralPath $paths.DbFile -PathType Leaf)) { return }
        $state = Read-GateMetaIbState $RootDir
        if ($null -eq $state) { $state = @{ configVersion = ''; builtAt = ''; needsRefresh = $true } }
        else { $state['needsRefresh'] = $true }
        Write-GateMetaIbState -RootDir $RootDir -State $state
        if ($Reason) { Write-GateMetaIbLog -RootDir $RootDir -Message ("needsRefresh=true: {0}" -f $Reason) }
    }
    catch {
        Write-Verbose ("meta-ib flag update skipped: {0}" -f $_.Exception.Message)
    }
}

function Test-GateMetaIbLocked {
    param([string]$RootDir)
    $paths = Get-GateMetaIbPaths $RootDir
    if (-not (Test-Path -LiteralPath $paths.LockFile -PathType Leaf)) { return $false }
    try {
        $stream = [System.IO.File]::Open($paths.LockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $stream.Dispose()
        return $false
    }
    catch [System.IO.IOException] {
        return $true
    }
    catch {
        return $false
    }
}

function Test-EpfXmlNeedsConfigMetadata {
    # ** Хлебников С.Ю. 20261202 Если XML выгрузки обработки ссылается на типы основной конфигурации (cfg:), сборка
    # должна идти через основную базу; иначе обработка гарантированно собирается в локальной пустой базе за ~1 с.
    # Игнорируем объявление пространства имён xmlns:cfg= и собственный тип внешней обработки/отчёта
    # (cfg:ExternalDataProcessorObject.* / cfg:ExternalReportObject.*), присутствующие в каждой форме.
    param([string]$Xml)
    if (-not $Xml -or -not (Test-Path -LiteralPath $Xml -PathType Leaf)) { return $true }
    $files = @(Get-Item -LiteralPath $Xml)
    $dir = Join-Path (Split-Path -Parent $Xml) ([System.IO.Path]::GetFileNameWithoutExtension($Xml))
    if (Test-Path -LiteralPath $dir -PathType Container) {
        $files += @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.xml')
    }
    foreach ($file in $files) {
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
            if ($text.Contains('cfg:') -and [regex]::IsMatch($text, 'cfg:(?!ExternalDataProcessorObject\.|ExternalReportObject\.)[A-Za-z0-9_.\p{IsCyrillic}]+')) {
                return $true
            }
        }
        catch { return $true }
    }
    return $false
}

function Test-EpfXmlHasUnresolvedRefs {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $true }
    $files = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $files.Add((Get-Item -LiteralPath $Path))
        $subDir = Join-Path (Split-Path -Parent $Path) ([System.IO.Path]::GetFileNameWithoutExtension($Path))
        if (Test-Path -LiteralPath $subDir -PathType Container) {
            foreach ($item in @(Get-ChildItem -LiteralPath $subDir -Recurse -File -Filter '*.xml')) { $files.Add($item) }
        }
    }
    else {
        foreach ($item in @(Get-ChildItem -LiteralPath $Path -Recurse -File -Filter '*.xml')) { $files.Add($item) }
    }
    if ($files.Count -eq 0) { return $true }
    foreach ($file in $files) {
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
            if ($text.Contains('<v8:TypeId>') -or $text -match '<DataPath>\d+/\d+:[0-9a-fA-F]{8}-') {
                return $true
            }
        }
        catch { return $true }
    }
    return $false
}

function Format-IbcmdArgLine {
    param([string[]]$Arguments)
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($arg in @($Arguments)) {
        if ($null -eq $arg) { continue }
        $s = [string]$arg
        if ($s -match '[\s"]') {
            $escaped = ($s -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
            $parts.Add('"' + $escaped + '"')
        }
        else {
            $parts.Add($s)
        }
    }
    return ($parts.ToArray() -join ' ')
}

function Invoke-GateIbcmd {
    param(
        [string]$IbcmdExe,
        [string[]]$Arguments,
        [int]$TimeoutSec = 300,
        [string]$LogPath = '',
        [string]$Title = ''
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $IbcmdExe
    $psi.Arguments = Format-IbcmdArgLine $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $timedOut = $false
    $exitCode = -1
    $lines = @()
    $text = ''
    $waitSeconds = [Math]::Max(1, $TimeoutSec)
    $useUiWait = [bool]($Title -and (Get-Command Wait-UiProcess -ErrorAction SilentlyContinue))
    $hasUiProgress = [bool]($Title -and (Get-Command Write-UiProgress -ErrorAction SilentlyContinue))
    $hasCompleteProgress = [bool]($Title -and (Get-Command Complete-UiProgress -ErrorAction SilentlyContinue))
    $hasRegisterProcess = [bool](Get-Command Register-UiProcess -ErrorAction SilentlyContinue)
    $started = $false
    try {
        if ($hasUiProgress) { Write-UiProgress -Title $Title -Elapsed 0 }
        [void]$proc.Start()
        $started = $true
        if ($hasRegisterProcess) { Register-UiProcess $proc }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $finished = if ($useUiWait) {
            Wait-UiProcess -Process $proc -Watch $watch -TimeoutSec $waitSeconds -Title $Title
        }
        else {
            $proc.WaitForExit($waitSeconds * 1000)
        }
        if (-not $finished) {
            $timedOut = $true
            try { $proc.Kill() } catch [System.InvalidOperationException] { }
            try { [void]$proc.WaitForExit(5000) } catch [System.InvalidOperationException] { }
        }
        else {
            $proc.WaitForExit()
            $exitCode = $proc.ExitCode
        }
        $stdout = ''
        $stderr = ''
        try { if ($outTask.Wait(2000)) { $stdout = [string]$outTask.Result } } catch { $stdout = '' }
        try { if ($errTask.Wait(2000)) { $stderr = [string]$errTask.Result } } catch { $stderr = '' }
        $combined = (@($stdout, $stderr) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`r`n"
        $text = $combined.Trim()
        if ($text) { $lines = @($text -split '\r?\n' | Where-Object { $_ -ne $null }) }
        if ($LogPath) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $LogPath) -Force | Out-Null
            $utf8Bom = New-Object System.Text.UTF8Encoding($true)
            [System.IO.File]::WriteAllText($LogPath, $combined, $utf8Bom)
        }
    }
    finally {
        if ($started) {
            try {
                if (-not $proc.HasExited) {
                    $proc.Kill()
                    [void]$proc.WaitForExit(3000)
                }
            }
            catch { }
        }
        if ($hasCompleteProgress) { Complete-UiProgress }
        $uiStopVar = Get-Variable -Name UiStopState -ErrorAction SilentlyContinue
        if ($null -ne $uiStopVar -and $null -ne $uiStopVar.Value -and $null -ne $uiStopVar.Value.Children) {
            [void]$uiStopVar.Value.Children.Remove($proc)
        }
        $watch.Stop()
        $proc.Dispose()
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        TimedOut = $timedOut
        Seconds  = [int][Math]::Round($watch.Elapsed.TotalSeconds)
        Log      = $LogPath
        Lines    = $lines
        Text     = (($lines | Where-Object { $_ }) -join ' ')
    }
}

function Initialize-GateEmptyIb {
    param([string]$RootDir, [string]$IbcmdExe, [string]$LogDir = '')
    $paths = Get-GateMetaIbPaths $RootDir
    New-Item -ItemType Directory -Path $paths.EmptyIbDir -Force | Out-Null
    New-Item -ItemType Directory -Path $paths.EmptyDataDir -Force | Out-Null
    if (Test-Path -LiteralPath $paths.EmptyDbFile -PathType Leaf) { return $true }
    if ([string]::IsNullOrWhiteSpace($IbcmdExe)) { return $false }
    $logPath = ''
    if ($LogDir) { $logPath = Join-Path $LogDir 'empty_ib_ibcmd_create.log' }
    $res = Invoke-GateIbcmd -IbcmdExe $IbcmdExe -Arguments @(
        'infobase', 'create',
        ('--data=' + $paths.EmptyDataDir),
        ('--database-path=' + $paths.EmptyIbDir)
    ) -TimeoutSec 60 -LogPath $logPath
    return ($res.ExitCode -eq 0 -and -not $res.TimedOut -and (Test-Path -LiteralPath $paths.EmptyDbFile -PathType Leaf))
}

function Invoke-IbcmdExportEpf {
    param(
        [string]$RootDir,
        [string]$V8Exe,
        [string]$File,
        [string]$OutDir,
        [string]$LogPath = '',
        [int]$TimeoutSec = 180,
        [switch]$UseEmptyIb,
        [string]$IbcmdExe = '',
        [string]$Title = ''
    )
    $ibcmd = Get-GateIbcmdPath -V8Exe $V8Exe -ExplicitPath $IbcmdExe -RootDir $RootDir
    if (-not $ibcmd) {
        return [pscustomobject]@{ Ok = $false; Reason = 'no-ibcmd'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = $false; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
    }
    $paths = Get-GateMetaIbPaths $RootDir
    $dbDir = $paths.DbDir
    $dataDir = $paths.DataDir
    if ($UseEmptyIb) {
        $logParent = if ($LogPath) { Split-Path -Parent $LogPath } else { '' }
        if (-not (Initialize-GateEmptyIb -RootDir $RootDir -IbcmdExe $ibcmd -LogDir $logParent)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'empty-ib-failed'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = $false; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
        $dbDir = $paths.EmptyIbDir
        $dataDir = $paths.EmptyDataDir
    }
    else {
        if (-not (Test-Path -LiteralPath $paths.DbFile -PathType Leaf)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'no-meta-ib'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = $true; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
        if (Test-GateMetaIbLocked $RootDir) {
            return [pscustomobject]@{ Ok = $false; Reason = 'busy'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = $false; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
        $state = Read-GateMetaIbState $RootDir
        if ($null -ne $state -and $state.needsRefresh) {
            return [pscustomobject]@{ Ok = $false; Reason = 'needs-refresh'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = $true; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
    }

    if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Recurse -Force }
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

    $res = Invoke-GateIbcmd -IbcmdExe $ibcmd -Arguments @(
        'config', 'export',
        ('--data=' + $dataDir),
        ('--database-path=' + $dbDir),
        ('--file=' + $File),
        $OutDir
    ) -TimeoutSec $TimeoutSec -LogPath $LogPath -Title $Title

    if ($res.TimedOut -or $res.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ibcmd-failed'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = (-not $UseEmptyIb); ExitCode = $res.ExitCode; TimedOut = $res.TimedOut; Seconds = $res.Seconds; Log = $res.Log; Lines = $res.Lines; Text = $res.Text }
    }
    $xmlFiles = @(Get-ChildItem -LiteralPath $OutDir -Filter '*.xml' -File -ErrorAction SilentlyContinue)
    if ($xmlFiles.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'empty-export'; NeedsFallback = $true; UnresolvedRefs = $false; NeedsSync = $false; ExitCode = $res.ExitCode; TimedOut = $false; Seconds = $res.Seconds; Log = $res.Log; Lines = $res.Lines; Text = $res.Text }
    }
    if (Test-EpfXmlHasUnresolvedRefs -Path $OutDir) {
        Get-ChildItem -LiteralPath $OutDir -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        if (-not $UseEmptyIb) { Set-GateMetaIbNeedsRefresh -RootDir $RootDir -Reason ("unresolved refs exporting {0}" -f (Split-Path -Leaf $File)) }
        return [pscustomobject]@{ Ok = $false; Reason = 'unresolved-refs'; NeedsFallback = $true; UnresolvedRefs = $true; NeedsSync = (-not $UseEmptyIb); ExitCode = 1; TimedOut = $false; Seconds = $res.Seconds; Log = $res.Log; Lines = $res.Lines; Text = 'в выгрузке обнаружены неразрешённые UUID-ссылки' }
    }
    return [pscustomobject]@{ Ok = $true; Dir = $OutDir; Reason = ''; NeedsFallback = $false; UnresolvedRefs = $false; NeedsSync = $false; ExitCode = 0; TimedOut = $false; Seconds = $res.Seconds; Log = $res.Log; Lines = $res.Lines; Text = $res.Text }
}

function Invoke-IbcmdImportEpf {
    param(
        [string]$RootDir,
        [string]$V8Exe,
        [string]$XmlPath,
        [string]$OutFile,
        [string]$LogPath = '',
        [int]$TimeoutSec = 180,
        [switch]$UseEmptyIb,
        [string]$IbcmdExe = '',
        [string]$Title = ''
    )
    $ibcmd = Get-GateIbcmdPath -V8Exe $V8Exe -ExplicitPath $IbcmdExe -RootDir $RootDir
    if (-not $ibcmd) {
        return [pscustomobject]@{ Ok = $false; Reason = 'no-ibcmd'; NeedsFallback = $true; UnknownType = $false; NeedsSync = $false; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
    }
    $paths = Get-GateMetaIbPaths $RootDir
    $dbDir = $paths.DbDir
    $dataDir = $paths.DataDir
    if ($UseEmptyIb) {
        $logParent = if ($LogPath) { Split-Path -Parent $LogPath } else { '' }
        if (-not (Initialize-GateEmptyIb -RootDir $RootDir -IbcmdExe $ibcmd -LogDir $logParent)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'empty-ib-failed'; NeedsFallback = $true; UnknownType = $false; NeedsSync = $false; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
        $dbDir = $paths.EmptyIbDir
        $dataDir = $paths.EmptyDataDir
    }
    else {
        if (-not (Test-Path -LiteralPath $paths.DbFile -PathType Leaf)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'no-meta-ib'; NeedsFallback = $true; UnknownType = $false; NeedsSync = $true; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
        if (Test-GateMetaIbLocked $RootDir) {
            return [pscustomobject]@{ Ok = $false; Reason = 'busy'; NeedsFallback = $true; UnknownType = $false; NeedsSync = $false; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
        $state = Read-GateMetaIbState $RootDir
        if ($null -ne $state -and $state.needsRefresh) {
            return [pscustomobject]@{ Ok = $false; Reason = 'needs-refresh'; NeedsFallback = $true; UnknownType = $false; NeedsSync = $true; ExitCode = -1; TimedOut = $false; Seconds = 0; Log = $LogPath; Lines = @(); Text = '' }
        }
    }

    $outParent = Split-Path -Parent $OutFile
    if ($outParent) { New-Item -ItemType Directory -Path $outParent -Force | Out-Null }
    if (Test-Path -LiteralPath $OutFile -PathType Leaf) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue }

    $res = Invoke-GateIbcmd -IbcmdExe $ibcmd -Arguments @(
        'config', 'import',
        ('--data=' + $dataDir),
        ('--database-path=' + $dbDir),
        ('--out=' + $OutFile),
        $XmlPath
    ) -TimeoutSec $TimeoutSec -LogPath $LogPath -Title $Title

    if ($res.ExitCode -eq 0 -and -not $res.TimedOut -and (Test-Path -LiteralPath $OutFile -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $true; OutFile = $OutFile; Reason = ''; NeedsFallback = $false; UnknownType = $false; NeedsSync = $false; ExitCode = 0; TimedOut = $false; Seconds = $res.Seconds; Log = $res.Log; Lines = $res.Lines; Text = $res.Text }
    }
    if (Test-Path -LiteralPath $OutFile -PathType Leaf) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue }
    $unknown = ($res.Text -match 'Неизвестное имя типа|неизвестный предопределенный элемент|Unknown type|Unknown predefined')
    if ($unknown -and -not $UseEmptyIb) {
        Set-GateMetaIbNeedsRefresh -RootDir $RootDir -Reason ("unknown type building {0}" -f (Split-Path -Leaf $XmlPath))
    }
    return [pscustomobject]@{ Ok = $false; OutFile = ''; Reason = 'ibcmd-failed'; NeedsFallback = $true; UnknownType = $unknown; NeedsSync = ($unknown -and -not $UseEmptyIb); ExitCode = $res.ExitCode; TimedOut = $res.TimedOut; Seconds = $res.Seconds; Log = $res.Log; Lines = $res.Lines; Text = $res.Text }
}

function Invoke-GateDumpMainCf {
    param([string]$V8Exe, [string[]]$ConnectionArgs, [string]$OutCfPath, [string]$LogPath, [int]$TimeoutSec = 600)
    $argLine = (@('DESIGNER') + @($ConnectionArgs) + @('/DisableStartupDialogs', '/DisableStartupMessages', '/DumpCfg', ('"{0}"' -f $OutCfPath), '/Out', ('"{0}"' -f $LogPath))) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $V8Exe
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $exitCode = -1
    $timedOut = $false
    try {
        [void]$proc.Start()
        if (-not $proc.WaitForExit([Math]::Max(1, $TimeoutSec) * 1000)) {
            $timedOut = $true
            try { $proc.Kill() } catch [System.InvalidOperationException] { }
        }
        else {
            $proc.WaitForExit()
            $exitCode = $proc.ExitCode
        }
    }
    finally {
        $watch.Stop()
        $proc.Dispose()
    }
    return [pscustomobject]@{ ExitCode = $exitCode; TimedOut = $timedOut; Seconds = [int][Math]::Round($watch.Elapsed.TotalSeconds) }
}

function Sync-GateMetaIb {
    param(
        [string]$RootDir,
        [string]$V8Exe,
        [string[]]$ConnectionArgs,
        [string]$ConfigVersion = '',
        [int]$TimeoutSec = 600,
        [switch]$Force,
        [string]$IbcmdExe = ''
    )
    $ibcmd = Get-GateIbcmdPath -V8Exe $V8Exe -ExplicitPath $IbcmdExe -RootDir $RootDir
    if (-not $ibcmd -or -not $V8Exe -or -not (Test-Path -LiteralPath $V8Exe -PathType Leaf)) {
        return [pscustomobject]@{ Ready = $false; Action = 'unavailable'; Reason = 'no-ibcmd-or-v8'; DbDir = ''; DataDir = '' }
    }
    $paths = Get-GateMetaIbPaths $RootDir
    $state = Read-GateMetaIbState $RootDir
    $hasDb = (Test-Path -LiteralPath $paths.DbFile -PathType Leaf)
    if ($hasDb -and -not $Force -and ($null -eq $state -or -not $state.needsRefresh)) {
        if ($null -eq $state -and $ConfigVersion) {
            Write-GateMetaIbState -RootDir $RootDir -State @{ configVersion = $ConfigVersion; builtAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); needsRefresh = $false }
            return [pscustomobject]@{ Ready = $true; Action = 'up-to-date'; Reason = ''; DbDir = $paths.DbDir; DataDir = $paths.DataDir }
        }
        if ($null -ne $state) {
            if ([string]::IsNullOrEmpty($ConfigVersion) -or $state.configVersion -eq $ConfigVersion) {
                return [pscustomobject]@{ Ready = $true; Action = 'up-to-date'; Reason = ''; DbDir = $paths.DbDir; DataDir = $paths.DataDir }
            }
            if ([string]::IsNullOrEmpty($state.configVersion)) {
                $state['configVersion'] = $ConfigVersion
                Write-GateMetaIbState -RootDir $RootDir -State $state
                return [pscustomobject]@{ Ready = $true; Action = 'up-to-date'; Reason = ''; DbDir = $paths.DbDir; DataDir = $paths.DataDir }
            }
        }
    }

    New-Item -ItemType Directory -Path $paths.BaseDir -Force | Out-Null
    $lockStream = $null
    try {
        $lockStream = [System.IO.File]::Open($paths.LockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    }
    catch [System.IO.IOException] {
        return [pscustomobject]@{ Ready = $false; Action = 'busy'; Reason = 'locked'; DbDir = ''; DataDir = '' }
    }

    # ** Хлебников С.Ю. 20261207 Подчищаем осиротевшие временные каталоги после прерванного фонового обновления.
    $orphaned = @()
    foreach ($dir in @(Get-ChildItem -LiteralPath $paths.BaseDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\.(stage|old-db|old-data)-[0-9a-f]{8}$' })) {
        try {
            Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop
            $orphaned += $dir.Name
        }
        catch {
            Write-GateMetaIbLog -RootDir $RootDir -Message ("orphan cleanup skipped ({0}): {1}" -f $dir.Name, $_.Exception.Message)
        }
    }
    if ($orphaned.Count -gt 0) {
        Write-GateMetaIbLog -RootDir $RootDir -Message ("cleaned orphaned dirs: {0}" -f ($orphaned -join ', '))
    }
    # ** Хлебников С.Ю. 20261207 конец

    $stage = Join-Path $paths.BaseDir ('.stage-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $oldDb = ''
    $oldData = ''
    try {
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        $stageDb = Join-Path $stage 'db'
        $stageData = Join-Path $stage 'sa-data'
        $mainCf = Join-Path $stage 'main.cf'
        $dumpLog = Join-Path $stage 'dumpcfg.log'
        $createLog = Join-Path $stage 'ib_create.log'
        $loadLog = Join-Path $stage 'ib_load.log'

        Write-GateMetaIbLog -RootDir $RootDir -Message ("sync start (ver={0}, force={1}, hadDb={2})" -f $ConfigVersion, [bool]$Force, $hasDb)
        $dump = Invoke-GateDumpMainCf -V8Exe $V8Exe -ConnectionArgs $ConnectionArgs -OutCfPath $mainCf -LogPath $dumpLog -TimeoutSec $TimeoutSec
        if ($dump.TimedOut -or $dump.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $mainCf -PathType Leaf)) {
            Write-GateMetaIbLog -RootDir $RootDir -Message ("DumpCfg failed: rc={0} timeout={1}" -f $dump.ExitCode, $dump.TimedOut)
            return [pscustomobject]@{ Ready = $false; Action = 'failed'; Reason = 'dumpcfg'; DbDir = ''; DataDir = '' }
        }

        $cr = Invoke-GateIbcmd -IbcmdExe $ibcmd -Arguments @('infobase', 'create', ('--data=' + $stageData), ('--database-path=' + $stageDb)) -TimeoutSec 120 -LogPath $createLog
        if ($cr.TimedOut -or $cr.ExitCode -ne 0) {
            Write-GateMetaIbLog -RootDir $RootDir -Message ("infobase create failed: rc={0} {1}" -f $cr.ExitCode, $cr.Text)
            return [pscustomobject]@{ Ready = $false; Action = 'failed'; Reason = 'ibcmd-create'; DbDir = ''; DataDir = '' }
        }

        $ld = Invoke-GateIbcmd -IbcmdExe $ibcmd -Arguments @('config', 'load', ('--data=' + $stageData), ('--database-path=' + $stageDb), '--force', $mainCf) -TimeoutSec $TimeoutSec -LogPath $loadLog
        if (Test-Path -LiteralPath $mainCf -PathType Leaf) { Remove-Item -LiteralPath $mainCf -Force -ErrorAction SilentlyContinue }
        if ($ld.TimedOut -or $ld.ExitCode -ne 0) {
            Write-GateMetaIbLog -RootDir $RootDir -Message ("config load failed: rc={0} {1}" -f $ld.ExitCode, $ld.Text)
            return [pscustomobject]@{ Ready = $false; Action = 'failed'; Reason = 'ibcmd-load'; DbDir = ''; DataDir = '' }
        }

        $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
        if (Test-Path -LiteralPath $paths.DbDir) {
            $oldDb = Join-Path $paths.BaseDir ('.old-db-' + $suffix)
            Move-Item -LiteralPath $paths.DbDir -Destination $oldDb -Force
        }
        if (Test-Path -LiteralPath $paths.DataDir) {
            $oldData = Join-Path $paths.BaseDir ('.old-data-' + $suffix)
            Move-Item -LiteralPath $paths.DataDir -Destination $oldData -Force
        }
        Move-Item -LiteralPath $stageDb -Destination $paths.DbDir -Force
        Move-Item -LiteralPath $stageData -Destination $paths.DataDir -Force

        Write-GateMetaIbState -RootDir $RootDir -State @{
            configVersion = $ConfigVersion
            builtAt       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
            needsRefresh  = $false
        }
        $action = if ($hasDb) { 'updated' } else { 'created' }
        Write-GateMetaIbLog -RootDir $RootDir -Message ("sync ok: action={0} ver={1} loadSec={2}" -f $action, $ConfigVersion, $ld.Seconds)
        return [pscustomobject]@{ Ready = $true; Action = $action; Reason = ''; DbDir = $paths.DbDir; DataDir = $paths.DataDir }
    }
    finally {
        foreach ($cleanup in @($stage, $oldDb, $oldData)) {
            if ($cleanup -and (Test-Path -LiteralPath $cleanup)) { Remove-Item -LiteralPath $cleanup -Recurse -Force -ErrorAction SilentlyContinue }
        }
        if ($null -ne $lockStream) { $lockStream.Dispose() }
    }
}

function Read-GateMetaIbEffectiveConfig {
    param([string]$RootDir, [string]$ConfigPath = '')
    $merged = @{}
    $sitePath = Join-Path $RootDir 'config.site.psd1'
    if (Test-Path -LiteralPath $sitePath -PathType Leaf) {
        try {
            $site = Import-PowerShellDataFile -LiteralPath $sitePath
            foreach ($k in $site.Keys) { $merged[$k] = $site[$k] }
        }
        catch {
            Write-Verbose ("config.site.psd1 ignored: {0}" -f $_.Exception.Message)
        }
    }
    $targetConfig = if ($ConfigPath) { $ConfigPath } else { Join-Path $RootDir 'config.psd1' }
    if (Test-Path -LiteralPath $targetConfig -PathType Leaf) {
        $own = Import-PowerShellDataFile -LiteralPath $targetConfig
        foreach ($k in $own.Keys) { $merged[$k] = $own[$k] }
    }
    return $merged
}

function Test-GateMetaIbConfigRunnable {
    param([hashtable]$Config, [string]$RootDir)
    if ($null -eq $Config -or $Config.Count -eq 0) { return $false }
    if ($Config.ContainsKey('UseIbcmdMetaIb') -and -not [bool]$Config['UseIbcmdMetaIb']) { return $false }
    $binDir = if ($Config.ContainsKey('V8Bin')) { [string]$Config['V8Bin'] } else { '' }
    if (-not $binDir) { return $false }
    $v8Exe = Join-Path $binDir '1cv8.exe'
    if (-not (Test-Path -LiteralPath $v8Exe -PathType Leaf)) { return $false }
    $explicitIbcmd = if ($Config.ContainsKey('IbcmdExe')) { [string]$Config['IbcmdExe'] } else { '' }
    if (-not (Get-GateIbcmdPath -V8Exe $v8Exe -ExplicitPath $explicitIbcmd -RootDir $RootDir)) { return $false }
    $fileBase = if ($Config.ContainsKey('File')) { [string]$Config['File'] } else { '' }
    if ($fileBase) { return (Test-Path -LiteralPath $fileBase) }
    $server = if ($Config.ContainsKey('Server')) { [string]$Config['Server'] } else { '' }
    $base = if ($Config.ContainsKey('Base')) { [string]$Config['Base'] } else { '' }
    if (-not $server -or -not $base) { return $false }
    if (Get-Command Test-GateAllowedTestBaseName -CommandType Function -ErrorAction SilentlyContinue) {
        if (-not $Config.ContainsKey('ForbiddenBases')) {
            $cfgWithDefault = @{} + $Config
            $cfgWithDefault['ForbiddenBases'] = @('erp_base')
            return (Test-GateAllowedTestBaseName -BaseName $base -Config $cfgWithDefault)
        }
        return (Test-GateAllowedTestBaseName -BaseName $base -Config $Config)
    }
    $forbidden = if ($Config.ContainsKey('ForbiddenBases')) { @($Config['ForbiddenBases']) } else { @('erp_base') }
    foreach ($item in $forbidden) {
        if ($item -and [string]$item -ieq $base) { return $false }
    }
    $prod = if ($Config.ContainsKey('ProdBase')) { [string]$Config['ProdBase'] } else { '' }
    if ($prod -and $prod.Trim() -ieq $base) { return $false }
    if ($base -match '(?i)temp|test|copy|tmp|dev|sandbox|stand|тест|копи|стенд|песочниц') { return $true }
    $allowed = if ($Config.ContainsKey('AllowedTestBases')) { @($Config['AllowedTestBases']) } else { @() }
    foreach ($item in $allowed) {
        if ($item -and ([string]$item).Trim() -ieq $base) { return $true }
    }
    return $false
}

function Sync-GateMetaIbFromConfig {
    param([string]$RootDir, [string]$ConfigPath = '', [string]$ConfigVersion = '', [switch]$Force)
    if ([string]::IsNullOrWhiteSpace($RootDir)) { $RootDir = $PSScriptRoot }
    $script:Root = $RootDir
    $commonPath = Join-Path $RootDir 'common.ps1'
    if (Test-Path -LiteralPath $commonPath -PathType Leaf) { . $commonPath }
    $cfg = Read-GateMetaIbEffectiveConfig -RootDir $RootDir -ConfigPath $ConfigPath
    if (-not (Test-GateMetaIbConfigRunnable -Config $cfg -RootDir $RootDir)) {
        return [pscustomobject]@{ Ready = $false; Action = 'skipped'; Reason = 'not-configured'; DbDir = ''; DataDir = '' }
    }
    $v8Exe = Join-Path ([string]$cfg['V8Bin']) '1cv8.exe'
    $conn = New-Object System.Collections.Generic.List[string]
    $fileBase = if ($cfg.ContainsKey('File')) { [string]$cfg['File'] } else { '' }
    if ($fileBase) { $conn.Add(('/F"{0}"' -f $fileBase)) }
    else { $conn.Add(('/S"{0}\{1}"' -f [string]$cfg['Server'], [string]$cfg['Base'])) }
    $unlock = if ($cfg.ContainsKey('UnlockCode')) { [string]$cfg['UnlockCode'] } else { '' }
    if ($unlock) { $conn.Add(('/UC"{0}"' -f $unlock)) }
    $user = if ($cfg.ContainsKey('AdminUser')) { [string]$cfg['AdminUser'] } else { '' }
    if ($user) {
        $conn.Add(('/N"{0}"' -f $user))
        $passFile = if ($cfg.ContainsKey('AdminPassFile')) { [string]$cfg['AdminPassFile'] } else { '' }
        $pass = Get-GateAdminPassword -Config $cfg -Server ([string]$cfg['Server']) -Base ([string]$cfg['Base']) -User $user -PassFile $passFile
        if ($pass) { $conn.Add(('/P"{0}"' -f $pass)) }
    }
    $explicitIbcmd = if ($cfg.ContainsKey('IbcmdExe')) { [string]$cfg['IbcmdExe'] } else { '' }
    return (Sync-GateMetaIb -RootDir $RootDir -V8Exe $v8Exe -ConnectionArgs $conn.ToArray() -ConfigVersion $ConfigVersion -Force:$Force -IbcmdExe $explicitIbcmd)
}

function Start-GateMetaIbBackgroundSync {
    param(
        [string]$RootDir,
        [string]$ConfigPath = '',
        [string]$ConfigVersion = '',
        [switch]$Force
    )
    if ($env:CI_SKIP_META_IB -eq '1' -or $env:CI_FAKE_COM) { return $false }
    $selfScript = Join-Path $RootDir 'meta-ib.ps1'
    if (-not (Test-Path -LiteralPath $selfScript -PathType Leaf)) { return $false }
    $cfg = Read-GateMetaIbEffectiveConfig -RootDir $RootDir -ConfigPath $ConfigPath
    if (-not (Test-GateMetaIbConfigRunnable -Config $cfg -RootDir $RootDir)) { return $false }
    if (Test-GateMetaIbLocked $RootDir) { return $false }
    $paths = Get-GateMetaIbPaths $RootDir
    $state = Read-GateMetaIbState $RootDir
    $hasDb = (Test-Path -LiteralPath $paths.DbFile -PathType Leaf)
    if ($hasDb -and -not $Force -and ($null -eq $state -or -not $state.needsRefresh)) {
        if ($null -ne $state -and [string]::IsNullOrEmpty($state.configVersion) -and $ConfigVersion) {
            $state['configVersion'] = $ConfigVersion
            Write-GateMetaIbState -RootDir $RootDir -State $state
            return $false
        }
        if ($null -ne $state -and ([string]::IsNullOrEmpty($ConfigVersion) -or $state.configVersion -eq $ConfigVersion)) {
            return $false
        }
    }
    $args = New-Object System.Collections.Generic.List[string]
    foreach ($part in @('-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $selfScript, '-SyncBackground', '-RootDir', $RootDir)) {
        $args.Add($part)
    }
    if ($ConfigPath) { $args.Add('-ConfigPath'); $args.Add($ConfigPath) }
    if ($ConfigVersion) { $args.Add('-ConfigVersion'); $args.Add($ConfigVersion) }
    if ($Force) { $args.Add('-Force') }
    try {
        [void](Start-Process -FilePath 'powershell.exe' -ArgumentList (Format-IbcmdArgLine $args.ToArray()) -WindowStyle Hidden)
        return $true
    }
    catch {
        Write-GateMetaIbLog -RootDir $RootDir -Message ("background launch failed: {0}" -f $_.Exception.Message)
        return $false
    }
}

if ($SyncBackground) {
    $null = Sync-GateMetaIbFromConfig -RootDir $RootDir -ConfigPath $ConfigPath -ConfigVersion $ConfigVersion -Force:$Force
}
