#requires -Version 5.1
# Автоматическое обновление типовой конфигурации информационной базы (тестовая и рабочая).
# Подключается точкой из deploy.ps1 и использует его общие функции (Invoke-Designer, Get-ExtensionStates,
# Connect-ClusterAgent, Set-GateSessionLock, Set-GateJobsLock, Restore-GateLocks, Clear-ProdLocks,
# Wait-ProdWarnLock, Test-ProdPlainLogin, Invoke-GitTypical, Invoke-GitExport, Invoke-GitProdSnapshot).

function Get-ErpUpdateRootDir {
    param([hashtable]$Settings = $cfg)
    $rel = [string](Get-Setting $Settings 'ErpUpdatesDir' 'erp-updates')
    if (-not $rel) { $rel = 'erp-updates' }
    return (Resolve-RootPath $rel)
}

function Get-ErpUpdateMarkerDir {
    param([string]$DeployDir = $deployRoot)
    return (Join-Path $DeployDir 'erp-update')
}

function Read-ErpUpdInfo {
    param([string]$Path)
    $result = [pscustomobject]@{
        Version      = ''
        FromVersions = @()
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $result }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) } catch { return $result }
    $fromList = New-Object System.Collections.Generic.List[string]
    foreach ($raw in $lines) {
        if ($null -eq $raw) { continue }
        $line = $raw.TrimStart([char]0xFEFF).Trim()
        if ($line -match '^(?i)Version\s*=\s*(.+)$') {
            $result.Version = $Matches[1].Trim()
        }
        elseif ($line -match '^(?i)FromVersions\s*=\s*(.+)$') {
            foreach ($part in ($Matches[1] -split '[;,\s]+')) {
                $clean = $part.Trim()
                if ($clean) { $fromList.Add($clean) }
            }
        }
    }
    $result.FromVersions = $fromList.ToArray()
    return $result
}

function Get-ErpUpdateKits {
    param([string]$RootDir)
    $kits = New-Object System.Collections.Generic.List[object]
    if (-not $RootDir -or -not (Test-Path -LiteralPath $RootDir -PathType Container)) {
        return , $kits.ToArray()
    }
    $dirs = @(Get-ChildItem -LiteralPath $RootDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($dir in $dirs) {
        $meta = $null
        $metaPath = Join-Path $dir.FullName 'update.json'
        if (Test-Path -LiteralPath $metaPath -PathType Leaf) {
            try {
                $rawJson = [System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
                if ($rawJson.Trim()) { $meta = $rawJson | ConvertFrom-Json }
            }
            catch {
                $meta = $null
            }
        }
        $updInfo = Read-ErpUpdInfo (Join-Path $dir.FullName 'UpdInfo.txt')
        $targetVersion = ''
        if ($null -ne $meta) { $targetVersion = [string](Get-JsonValue $meta 'targetVersion' '') }
        if (-not $targetVersion -and $updInfo.Version) { $targetVersion = [string]$updInfo.Version }
        if (-not $targetVersion) { $targetVersion = $dir.Name }

        $configuredFile = ''
        if ($null -ne $meta) {
            $cfgFile = [string](Get-JsonValue $meta 'file' '')
            if ($cfgFile) {
                $configuredFile = if ([System.IO.Path]::IsPathRooted($cfgFile)) { $cfgFile } else { Join-Path $dir.FullName $cfgFile }
            }
        }

        $cfuPath = ''
        $defaultCfu = Join-Path $dir.FullName '1cv8.cfu'
        if (Test-Path -LiteralPath $defaultCfu -PathType Leaf) {
            $cfuPath = $defaultCfu
        }
        else {
            $firstCfu = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.cfu' -File -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1)
            if ($firstCfu.Count -gt 0) { $cfuPath = $firstCfu[0].FullName }
        }

        $cfPath = ''
        $defaultCf = Join-Path $dir.FullName '1cv8.cf'
        if (Test-Path -LiteralPath $defaultCf -PathType Leaf) {
            $cfPath = $defaultCf
        }
        else {
            $firstCf = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.cf' -File -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1)
            if ($firstCf.Count -gt 0) { $cfPath = $firstCf[0].FullName }
        }

        if (-not $configuredFile -and -not $cfuPath -and -not $cfPath) { continue }

        $extItems = New-Object System.Collections.Generic.List[object]
        $extDir = Join-Path $dir.FullName 'ext'
        if (Test-Path -LiteralPath $extDir -PathType Container) {
            foreach ($cfe in @(Get-ChildItem -LiteralPath $extDir -Filter '*.cfe' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
                $extItems.Add([pscustomobject]@{
                    Name = [System.IO.Path]::GetFileNameWithoutExtension($cfe.Name)
                    Kind = 'cfe'
                    Path = $cfe.FullName
                })
            }
            foreach ($sub in @(Get-ChildItem -LiteralPath $extDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                if (Test-Path -LiteralPath (Join-Path $sub.FullName 'Configuration.xml') -PathType Leaf) {
                    $extItems.Add([pscustomobject]@{
                        Name = $sub.Name
                        Kind = 'xml'
                        Path = $sub.FullName
                    })
                }
            }
        }

        $extBranch = if ($null -ne $meta) { [string](Get-JsonValue $meta 'extensionsBranch' '') } else { '' }
        $extPr = if ($null -ne $meta) { [int](Get-JsonValue $meta 'extensionsPr' 0) } else { 0 }
        $notes = if ($null -ne $meta) { [string](Get-JsonValue $meta 'notes' '') } else { '' }

        $kits.Add([pscustomobject]@{
            Name                = $dir.Name
            Dir                 = $dir.FullName
            TargetVersion       = $targetVersion
            ConfiguredFile      = $configuredFile
            CfuPath             = $cfuPath
            CfPath              = $cfPath
            ExtItems            = $extItems.ToArray()
            ExtensionsBranch    = $extBranch
            ExtensionsPr        = $extPr
            Notes               = $notes
            UpdInfoFromVersions = $updInfo.FromVersions
            ConfigJson          = $meta
        })
    }
    return , $kits.ToArray()
}

function Select-ErpUpdateKitFile {
    param($Kit, [string]$CurrentVersion = '')
    if ($null -eq $Kit) { throw 'Комплект обновления не задан.' }
    if ($Kit.ConfiguredFile) {
        if (-not (Test-Path -LiteralPath $Kit.ConfiguredFile -PathType Leaf)) {
            throw ("Файл обновления из update.json не найден: {0}" -f $Kit.ConfiguredFile)
        }
        $ext = [System.IO.Path]::GetExtension($Kit.ConfiguredFile).ToLowerInvariant().TrimStart('.')
        $kind = if ($ext -eq 'cf') { 'cf' } else { 'cfu' }
        return [pscustomobject]@{
            Path   = $Kit.ConfiguredFile
            Kind   = $kind
            Reason = 'указан явно в update.json'
        }
    }
    if ($Kit.CfuPath) {
        $fromList = @($Kit.UpdInfoFromVersions)
        if ($CurrentVersion -and $fromList.Count -gt 0 -and ($fromList -notcontains $CurrentVersion)) {
            if ($Kit.CfPath) {
                return [pscustomobject]@{
                    Path   = $Kit.CfPath
                    Kind   = 'cf'
                    Reason = ("текущей версии {0} нет в списке UpdInfo.txt для .cfu, выбран полный файл .cf" -f $CurrentVersion)
                }
            }
            throw ("Файл обновления .cfu не поддерживает переход с текущей версии {0} (разрешены: {1}), а полный .cf отсутствует в {2}." -f $CurrentVersion, ($fromList -join ', '), $Kit.Dir)
        }
        return [pscustomobject]@{
            Path   = $Kit.CfuPath
            Kind   = 'cfu'
            Reason = 'файл обновления .cfu'
        }
    }
    if ($Kit.CfPath) {
        return [pscustomobject]@{
            Path   = $Kit.CfPath
            Kind   = 'cf'
            Reason = 'полный файл конфигурации .cf'
        }
    }
    throw ("В папке комплекта {0} не найден файл .cfu или .cf." -f $Kit.Dir)
}

function Get-ErpBackupStatus {
    param([string]$BackupDir, [double]$MaxAgeHours = 4)
    if ([string]::IsNullOrWhiteSpace($BackupDir)) {
        return [pscustomobject]@{
            Status        = 'not-configured'
            File          = ''
            LastWriteTime = $null
            AgeHours      = -1.0
            SizeGB        = 0.0
            Error         = ''
        }
    }
    try {
        if (-not (Test-Path -LiteralPath $BackupDir -PathType Container)) {
            return [pscustomobject]@{
                Status        = 'inaccessible'
                File          = ''
                LastWriteTime = $null
                AgeHours      = -1.0
                SizeGB        = 0.0
                Error         = ("каталог резервных копий недоступен: {0}" -f $BackupDir)
            }
        }
        $latest = @(Get-ChildItem -LiteralPath $BackupDir -Filter '*.bak' -File -ErrorAction Stop | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        if ($latest.Count -eq 0) {
            return [pscustomobject]@{
                Status        = 'missing'
                File          = ''
                LastWriteTime = $null
                AgeHours      = -1.0
                SizeGB        = 0.0
                Error         = ("в каталоге {0} нет файлов *.bak" -f $BackupDir)
            }
        }
        $file = $latest[0]
        $ageHours = [Math]::Round(((Get-Date) - $file.LastWriteTime).TotalHours, 2)
        $sizeGB = [Math]::Round($file.Length / 1GB, 2)
        $status = if ($ageHours -le $MaxAgeHours) { 'fresh' } else { 'stale' }
        return [pscustomobject]@{
            Status        = $status
            File          = $file.FullName
            LastWriteTime = $file.LastWriteTime
            AgeHours      = $ageHours
            SizeGB        = $sizeGB
            Error         = ''
        }
    }
    catch {
        return [pscustomobject]@{
            Status        = 'inaccessible'
            File          = ''
            LastWriteTime = $null
            AgeHours      = -1.0
            SizeGB        = 0.0
            Error         = $_.Exception.Message
        }
    }
}

function Invoke-ErpSqlBackup {
    param([string]$Server, [string]$Database, [string]$BackupDir)
    if ([string]::IsNullOrWhiteSpace($Server) -or [string]::IsNullOrWhiteSpace($Database) -or [string]::IsNullOrWhiteSpace($BackupDir)) {
        throw 'Для создания резервной копии через SQL нужны ErpUpdateBackupSqlServer, ErpUpdateBackupSqlDatabase и ErpUpdateBackupDir.'
    }
    if ($Database -cnotmatch '^[A-Za-z0-9_.-]+$') {
        throw ("Недопустимое имя базы SQL для резервного копирования: {0}" -f $Database)
    }
    $sqlcmd = Get-Command -Name 'sqlcmd' -ErrorAction SilentlyContinue
    if ($null -eq $sqlcmd) { throw 'Утилита sqlcmd не найдена на этой машине.' }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $bakPath = Join-Path $BackupDir ("{0}_preupdate_{1}.bak" -f $Database, $stamp)
    $escapedPath = $bakPath.Replace("'", "''")
    $query = "BACKUP DATABASE [$Database] TO DISK = N'$escapedPath' WITH COPY_ONLY, COMPRESSION, CHECKSUM, INIT, STATS = 25;"
    Write-Line ("Создаю резервную копию SQL [{0}] на {1} -> {2}" -f $Database, $Server, $bakPath) 'Cyan'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sqlcmd.Source
    $psi.Arguments = ('-S "{0}" -E -b -Q "{1}"' -f $Server, $query)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $null = $proc.Start()
    Register-UiProcess $proc
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    while (-not $proc.HasExited) {
        Test-UiStop
        Write-UiProgress -Title 'Резервная копия БД (SQL)' -Elapsed $watch.Elapsed.TotalSeconds -Expected 0 -Done -1 -Total 0 -Detail $Database
        Start-Sleep -Milliseconds 300
    }
    Complete-UiProgress
    $outText = $outTask.GetAwaiter().GetResult()
    $errText = $errTask.GetAwaiter().GetResult()
    if ($proc.ExitCode -ne 0) {
        throw ("Резервное копирование SQL завершилось с кодом {0}: {1} {2}" -f $proc.ExitCode, $outText.Trim(), $errText.Trim())
    }
    Write-Line ("  Резервная копия создана за {0} с: {1}" -f [int]$watch.Elapsed.TotalSeconds, $bakPath) 'Green'
    return $bakPath
}

function Save-ErpTempUpdateMarker {
    param(
        [string]$MarkerDir,
        [string]$TargetVersion,
        [string]$FromVersion,
        [string]$BaseName,
        [string]$KitName,
        [string]$UpdateFile,
        [string[]]$RemovedPatches = @(),
        [string[]]$LoadedExtensions = @(),
        [string]$RunDirPath = ''
    )
    if (-not (Test-Path -LiteralPath $MarkerDir)) { New-Item -ItemType Directory -Path $MarkerDir -Force | Out-Null }
    $safeVer = ($TargetVersion -replace '[^A-Za-z0-9_.-]', '_')
    $markerPath = Join-Path $MarkerDir ("temp-{0}.json" -f $safeVer)
    $fileHash = ''
    if ($UpdateFile -and (Test-Path -LiteralPath $UpdateFile -PathType Leaf)) {
        try { $fileHash = (Get-FileHash -LiteralPath $UpdateFile -Algorithm SHA256).Hash } catch { $fileHash = '' }
    }
    $record = [ordered]@{
        targetVersion    = $TargetVersion
        fromVersion      = $FromVersion
        tempBase         = $BaseName
        kitName          = $KitName
        updateFile       = [System.IO.Path]::GetFileName($UpdateFile)
        updateFileSha256 = $fileHash
        removedPatches   = @($RemovedPatches)
        loadedExtensions = @($LoadedExtensions)
        verifiedAt       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        user             = $env:USERNAME
        runDir           = $RunDirPath
    }
    [System.IO.File]::WriteAllText($markerPath, (ConvertTo-Json -InputObject $record -Depth 6), $Utf8Bom)
    return $markerPath
}

function Read-ErpTempUpdateMarker {
    param([string]$MarkerDir, [string]$TargetVersion)
    $safeVer = ($TargetVersion -replace '[^A-Za-z0-9_.-]', '_')
    $markerPath = Join-Path $MarkerDir ("temp-{0}.json" -f $safeVer)
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($markerPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        return ($raw | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Get-ErpReadyProdVersions {
    param([string]$MarkerDir)
    $versions = New-Object System.Collections.Generic.List[string]
    if (-not $MarkerDir -or -not (Test-Path -LiteralPath $MarkerDir -PathType Container)) { return , $versions.ToArray() }
    foreach ($file in @(Get-ChildItem -LiteralPath $MarkerDir -Filter 'temp-*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        try {
            $obj = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $ver = [string](Get-JsonValue $obj 'targetVersion' '')
            if ($ver -and ($versions -notcontains $ver)) { $versions.Add($ver) }
        }
        catch { continue }
    }
    return , $versions.ToArray()
}

function Build-ErpUpdateHelperEpf {
    param([string]$BaseName)
    $srcXml = Resolve-RootPath 'tools\src\ДействияПослеОбновления.xml'
    $fallbackEpf = Resolve-RootPath 'tools\ДействияПослеОбновления.epf'
    if (-not (Test-Path -LiteralPath $srcXml -PathType Leaf)) {
        if (Test-Path -LiteralPath $fallbackEpf -PathType Leaf) { return $fallbackEpf }
        # В песочнице тестов без tools\src используем заглушку рядом с Канарейкой.
        $stubDir = Join-Path $script:RunDir 'erp-helper'
        New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
        $stubEpf = Join-Path $stubDir 'ДействияПослеОбновления.epf'
        [System.IO.File]::WriteAllText($stubEpf, 'fake-erp-helper', (New-Object System.Text.UTF8Encoding($false)))
        return $stubEpf
    }

    $srcFolder = Join-Path (Split-Path -Parent $srcXml) 'ДействияПослеОбновления'
    $hashParts = New-Object System.Collections.Generic.List[string]
    $hashParts.Add((Get-FileHash -LiteralPath $srcXml -Algorithm SHA256).Hash)
    if (Test-Path -LiteralPath $srcFolder -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $srcFolder -Recurse -File | Sort-Object FullName)) {
            $hashParts.Add(("{0}:{1}" -f $f.Name, (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash))
        }
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $srcHash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($hashParts -join '|')))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }

    if (-not (Test-Path -LiteralPath $epfCacheDir)) { New-Item -ItemType Directory -Path $epfCacheDir -Force | Out-Null }
    $cachedEpf = Join-Path $epfCacheDir 'erp-update-helper.epf'
    $cachedHashFile = $cachedEpf + '.sha256'
    if ((Test-Path -LiteralPath $cachedEpf -PathType Leaf) -and (Test-Path -LiteralPath $cachedHashFile -PathType Leaf)) {
        $existingHash = ([System.IO.File]::ReadAllText($cachedHashFile)).Trim()
        if ($existingHash -ceq $srcHash) { return $cachedEpf }
    }

    $tmpEpf = Join-Path $script:RunDir 'erp-update-helper.new.epf'
    if (Test-Path -LiteralPath $tmpEpf) { Remove-Item -LiteralPath $tmpEpf -Force }

    $emptyIb = Resolve-RootPath 'tools\empty-ib'
    $built = $false
    if (Test-Path -LiteralPath $emptyIb -PathType Container) {
        $logPath = Join-Path $script:RunDir 'build_erp_helper.log'
        $argList = @('DESIGNER', ('/F"{0}"' -f $emptyIb), '/DisableStartupDialogs', '/DisableStartupMessages',
            '/LoadExternalDataProcessorOrReportFromFiles', ('"{0}"' -f $srcXml), ('"{0}"' -f $tmpEpf), '/Out', ('"{0}"' -f $logPath))
        $v8Res = Invoke-V8 -Exe $script:V8 -Arguments $argList -TimeoutSec $timeoutLoadSec -Title 'Собрать обработку обновления ИБ' -NoResultLine
        if ($v8Res.ExitCode -eq 0 -and (Test-Path -LiteralPath $tmpEpf -PathType Leaf)) { $built = $true }
    }
    if (-not $built) {
        $res = Invoke-Designer -BaseName $BaseName -Command @('/LoadExternalDataProcessorOrReportFromFiles', ('"{0}"' -f $srcXml), ('"{0}"' -f $tmpEpf)) `
            -LogName 'build_erp_helper_ib.log' -TimeoutSec $timeoutLoadSec -Title 'Собрать обработку обновления ИБ'
        if ($res.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $tmpEpf -PathType Leaf)) {
            throw ("Не удалось собрать обработку ДействияПослеОбновления.epf (код {0}): {1}" -f $res.ExitCode, $res.Text)
        }
    }
    Copy-Item -LiteralPath $tmpEpf -Destination $cachedEpf -Force
    [System.IO.File]::WriteAllText($cachedHashFile, $srcHash, (New-Object System.Text.UTF8Encoding($false)))
    return $cachedEpf
}

function Invoke-ErpUpdateClient {
    param(
        [string]$BaseName,
        [string]$Epf,
        [string]$Parameter,
        [string]$DoneFile,
        [int]$TimeoutSec,
        [string]$Title,
        [string]$StartFile = '',
        [int]$StartTimeoutSec = 180,
        [switch]$NoUnlockCode
    )
    $user = $script:TempUser
    $password = $script:TempPassword
    if ($BaseName -ieq $script:ProdBase) {
        $user = $script:ProdUser
        $password = $script:ProdPassword
    }
    $connection = @(Get-ConnectionArgs -BaseName $BaseName -User $user -Password $password -NoUnlockCode:$NoUnlockCode)
    $argList = @('ENTERPRISE') + $connection + @('/DisableStartupDialogs', '/DisableStartupMessages')
    if ($Epf) { $argList += @('/Execute', ('"{0}"' -f $Epf)) }
    if ($Parameter) { $argList += @('/C"{0}"' -f $Parameter) }
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f (Get-MaskedLine $argLine))
    Write-Host ("  ...  {0}: начато в {1}, жду не дольше {2} мин" -f $Title, (Get-Date -Format 'HH:mm:ss'), [Math]::Max(1, [int][Math]::Ceiling($TimeoutSec / 60.0))) -ForegroundColor DarkGray
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Test-UiStop
    $process = Start-Process -FilePath $script:V8C -ArgumentList $argLine -PassThru
    Register-UiProcess $process
    $null = $process.Handle
    while ($watch.Elapsed.TotalSeconds -lt $TimeoutSec -and -not $process.HasExited) {
        if ($DoneFile -and (Test-Path -LiteralPath $DoneFile -PathType Leaf)) { break }
        if ($StartFile -and $StartTimeoutSec -gt 0 -and $watch.Elapsed.TotalSeconds -ge $StartTimeoutSec -and -not (Test-Path -LiteralPath $StartFile -PathType Leaf)) { break }
        Test-UiStop
        Write-UiProgress -Title $Title -Elapsed $watch.Elapsed.TotalSeconds -Expected (Get-StatPlan $Title) -Done -1 -Total 0 -Detail ''
        Start-Sleep -Milliseconds 250
    }
    Complete-UiProgress
    $done = if ($DoneFile) { Test-Path -LiteralPath $DoneFile -PathType Leaf } else { $process.HasExited }
    if ($DoneFile -and $done) {
        if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
        }
    }
    elseif (-not $process.HasExited) {
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
    }
    $exitCode = if ($process.HasExited) { [int]$process.ExitCode } else { -1 }
    $started = ($done -or -not $StartFile -or (Test-Path -LiteralPath $StartFile -PathType Leaf))
    return [pscustomobject]@{
        Done     = $done
        Started  = $started
        ExitCode = $exitCode
        Seconds  = [int]$watch.Elapsed.TotalSeconds
    }
}

function Invoke-ErpUpdateHelper {
    param(
        [string]$BaseName,
        [string]$Epf,
        [ValidateSet('confirmlegality', 'deferred', 'status')]
        [string]$Action,
        [string]$TargetVersion = '',
        [int]$TimeoutSec = 300,
        [string]$Title = ''
    )
    $helperDir = Join-Path $script:RunDir 'erp-helper'
    New-Item -ItemType Directory -Path $helperDir -Force | Out-Null
    $stamp = Get-Date -Format 'HHmmssfff'
    $outFile = Join-Path $helperDir ("{0}_{1}.txt" -f $Action, $stamp)
    $startFile = $outFile + '.started'
    foreach ($f in @($outFile, $startFile)) {
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
    }
    $paramText = "erpupdate;action={0};out={1}" -f $Action, $outFile
    if ($TargetVersion) { $paramText += ";target={0}" -f $TargetVersion }
    if (-not $Title) { $Title = ("Шаг обновления ИБ: {0}" -f $Action) }

    $client = Invoke-ErpUpdateClient -BaseName $BaseName -Epf $Epf -Parameter $paramText -DoneFile $outFile `
        -StartFile $startFile -StartTimeoutSec ([Math]::Min($TimeoutSec, 300)) -TimeoutSec $TimeoutSec -Title $Title
    if (-not $client.Done) {
        $reason = if (-not $client.Started) { 'обработка не открылась (нет отметки .started)' } else { 'обработка не записала файл результата за отведённое время' }
        Write-UiOperationResult -Title $Title -Status 'FAIL' -Seconds $client.Seconds -Problem $reason
        return [pscustomobject]@{ Ok = $false; Status = 'timeout'; Values = @{}; Error = $reason; Seconds = $client.Seconds }
    }
    $values = Read-KeyValueFile $outFile
    $status = if ($values.ContainsKey('status')) { [string]$values['status'] } else { '' }
    $errText = if ($values.ContainsKey('error')) { [string]$values['error'] } else { '' }
    $ok = ($status -ceq 'ok')
    if (-not $ok -and -not $errText) {
        $errText = ("шаг {0} завершился со статусом «{1}»" -f $Action, $status)
        if ($values.ContainsKey('deferred_errors') -and [int]$values['deferred_errors'] -gt 0) {
            $errText += (" (ошибок отложенной очереди: {0})" -f $values['deferred_errors'])
        }
        if ($values.ContainsKey('deferred_pending') -and [int]$values['deferred_pending'] -gt 0) {
            $errText += (" (осталось в очереди: {0})" -f $values['deferred_pending'])
        }
    }
    Write-UiOperationResult -Title $Title -Status $(if ($ok) { 'OK' } else { 'FAIL' }) -Seconds $client.Seconds -Problem $(if ($ok) { '' } else { $errText })
    return [pscustomobject]@{
        Ok      = $ok
        Status  = $status
        Values  = $values
        Error   = $errText
        Seconds = $client.Seconds
    }
}

function Invoke-ErpExclusiveHandlers {
    param(
        [string]$BaseName,
        [string]$HelperEpf,
        [string]$TargetVersion,
        [int]$TimeoutSec
    )
    # ВАЖНО: запускать СТРОГО БЕЗ ";ЗавершитьРаботуСистемы" — иначе клиент закрывается до запуска
    # обработчиков обновления версии программы.
    $title = "Обработчики обновления ИБ ($BaseName)"
    $client = Invoke-ErpUpdateClient -BaseName $BaseName -Epf '' -Parameter 'ЗапуститьОбновлениеИнформационнойБазы' `
        -DoneFile '' -TimeoutSec $TimeoutSec -Title $title
    if (-not $client.Done) {
        Write-UiOperationResult -Title $title -Status 'FAIL' -Seconds $client.Seconds -Problem ("превышен лимит {0} с" -f $TimeoutSec)
        throw ("Обработчики обновления ИБ на {0} не завершились за {1} с." -f $BaseName, $TimeoutSec)
    }
    Write-UiOperationResult -Title $title -Status 'OK' -Seconds $client.Seconds

    # При реальном запуске 1cv8c.exe может перезапуститься 1 раз после обновления ПараметрыРаботыПрограммы.
    # Проверяем фактическое состояние через helper (status); при необходимости ждём повторного завершения.
    $isFake = -not [string]::IsNullOrEmpty($env:CI_FAKE_SCENARIO)
    if (-not $isFake) { Start-Sleep -Seconds 5 }

    $deadline = (Get-Date).AddSeconds([Math]::Max(60, [int]($TimeoutSec / 2)))
    $lastStatus = $null
    $attempt = 0
    while ($true) {
        $attempt++
        $lastStatus = Invoke-ErpUpdateHelper -BaseName $BaseName -Epf $HelperEpf -Action 'status' -TargetVersion $TargetVersion `
            -TimeoutSec ([Math]::Min(300, $TimeoutSec)) -Title ("Проверить версию дерева обработчиков ($BaseName)")
        if (-not $lastStatus.Ok) {
            throw ("Не удалось проверить состояние обработчиков обновления на {0}: {1}" -f $BaseName, $lastStatus.Error)
        }
        $vMatch = if ($lastStatus.Values.ContainsKey('version_match')) { [string]$lastStatus.Values['version_match'] } else { '1' }
        $treeVer = if ($lastStatus.Values.ContainsKey('tree_version')) { [string]$lastStatus.Values['tree_version'] } else { '' }
        if ($vMatch -eq '1' -or -not $TargetVersion -or -not $treeVer) {
            Write-Line ("  Обработчики обновления ИБ подтверждены (версия дерева: {0})" -f $(if ($treeVer) { $treeVer } else { 'не используется' })) 'Green'
            return $lastStatus
        }
        if ($isFake -or $attempt -ge 3 -or (Get-Date) -ge $deadline) {
            throw ("Версия дерева обработчиков на {0} ({1}) не совпала с целевой ({2}). Проверьте журнал регистрации базы." -f $BaseName, $treeVer, $TargetVersion)
        }
        Write-Line ("  Версия дерева обработчиков пока {0} (ждём {1}), пауза 15 с..." -f $treeVer, $TargetVersion) 'Yellow'
        Start-Sleep -Seconds 15
    }
}

function Remove-ErpPatchExtensions {
    param([string]$BaseName)
    $user = $script:TempUser
    $password = $script:TempPassword
    if ($BaseName -ieq $script:ProdBase) {
        $user = $script:ProdUser
        $password = $script:ProdPassword
    }
    $states = Get-ExtensionStates -BaseName $BaseName -User $user -Password $password
    if (-not $states.Ok) {
        Write-Line ("  [WARN] Не удалось прочитать список расширений {0} для поиска патчей EF_*: {1}" -f $BaseName, $states.Error) 'Yellow'
        return , @()
    }
    $efNames = @($states.Items.Keys | Where-Object { $_ -imatch '^EF_' } | Sort-Object)
    if ($efNames.Count -eq 0) {
        Write-Line ("  Патчей EF_* в {0} нет." -f $BaseName) 'DarkGray'
        return , @()
    }
    $removed = New-Object System.Collections.Generic.List[string]
    foreach ($ef in $efNames) {
        # ЖЁСТКОЕ ПРАВИЛО: удаляем расширения СТРОГО по имени, никогда -AllExtensions.
        $res = Invoke-Designer -BaseName $BaseName -Command @('/DeleteCfg', '-Extension', ('"{0}"' -f $ef)) `
            -LogName ("delete_patch_{0}.log" -f ($ef -replace '[^A-Za-z0-9_.-]', '_')) -TimeoutSec $timeoutLoadSec `
            -Title ("Удалить патч {0} из {1}" -f $ef, $BaseName)
        if ($res.ExitCode -ne 0) {
            throw ("Не удалось удалить патч {0} из {1} (код {2}): {3}" -f $ef, $BaseName, $res.ExitCode, $res.Text)
        }
        $removed.Add($ef)
    }
    return , $removed.ToArray()
}

function Install-ErpKitExtensions {
    param([string]$BaseName, $Kit)
    $items = @($Kit.ExtItems)
    if ($items.Count -eq 0) {
        Write-Line '  Адаптированных расширений в папке ext\ комплекта нет.' 'DarkGray'
        return , @()
    }
    $order = @(Get-Setting $cfg 'Extensions' @())
    $ordered = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($name in $order) {
        foreach ($it in $items) {
            if ($it.Name -ieq $name -and -not $seen.ContainsKey($it.Name)) {
                $ordered.Add($it)
                $seen[$it.Name] = $true
            }
        }
    }
    foreach ($it in ($items | Sort-Object Name)) {
        if (-not $seen.ContainsKey($it.Name)) {
            $ordered.Add($it)
            $seen[$it.Name] = $true
        }
    }

    $loaded = New-Object System.Collections.Generic.List[string]
    foreach ($ext in $ordered) {
        $safe = ($ext.Name -replace '[^A-Za-z0-9_.-]', '_')
        $cmd = if ($ext.Kind -eq 'cfe') {
            @('/LoadCfg', ('"{0}"' -f $ext.Path), '-Extension', ('"{0}"' -f $ext.Name))
        }
        else {
            @('/LoadConfigFromFiles', ('"{0}"' -f $ext.Path), '-Extension', ('"{0}"' -f $ext.Name))
        }
        $loadRes = Invoke-Designer -BaseName $BaseName -Command $cmd -LogName ("load_ext_{0}.log" -f $safe) `
            -TimeoutSec $timeoutLoadSec -Title ("Загрузить расширение {0} в {1}" -f $ext.Name, $BaseName)
        if ($loadRes.ExitCode -ne 0) {
            throw ("Не удалось загрузить расширение {0} в {1} (код {2}): {3}" -f $ext.Name, $BaseName, $loadRes.ExitCode, $loadRes.Text)
        }
        $updRes = Invoke-Designer -BaseName $BaseName -Command @('/UpdateDBCfg', '-Extension', ('"{0}"' -f $ext.Name)) `
            -LogName ("upddb_ext_{0}.log" -f $safe) -TimeoutSec $timeoutUpdateSec `
            -Title ("Применить расширение {0} в {1}" -f $ext.Name, $BaseName)
        if ($updRes.ExitCode -ne 0) {
            throw ("Не удалось применить расширение {0} в {1} (код {2}): {3}" -f $ext.Name, $BaseName, $updRes.ExitCode, $updRes.Text)
        }
        $loaded.Add($ext.Name)
    }
    return , $loaded.ToArray()
}

function Invoke-ErpCanaryCheck {
    param([string]$BaseName, [switch]$NoUnlockCode)
    if (-not (Test-Path -LiteralPath $canaryEpf -PathType Leaf)) {
        Write-Line ("  [WARN] Канарейка не найдена: {0}" -f $canaryEpf) 'Yellow'
        return [pscustomobject]@{ Status = 'WARN'; Text = "нет обработки $canaryEpf" }
    }
    $outFile = Join-Path $script:RunDir ("canary_{0}.txt" -f ($BaseName -replace '[^A-Za-z0-9_.-]', '_'))
    $startFile = $outFile + '.started'
    foreach ($f in @($outFile, $startFile)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
    $waitSec = [int](Get-Setting $cfg 'CanaryWaitSec' 3)
    $client = Invoke-ErpUpdateClient -BaseName $BaseName -Epf $canaryEpf -Parameter ("canary;out={0};wait={1}" -f $outFile, $waitSec) `
        -DoneFile $outFile -StartFile $startFile -StartTimeoutSec $canaryTimeoutSec -TimeoutSec $canaryTimeoutSec `
        -Title ("Канареечный вход ({0})" -f $BaseName) -NoUnlockCode:$NoUnlockCode
    if (-not $client.Done) {
        Write-UiOperationResult -Title ("Канареечный вход ({0})" -f $BaseName) -Status 'FAIL' -Seconds $client.Seconds -Problem 'клиент не записал результат канарейки'
        return [pscustomobject]@{ Status = 'FAIL'; Text = ("не вошёл за {0} с" -f $client.Seconds) }
    }
    $lines = @(Get-Content -LiteralPath $outFile -Encoding UTF8)
    $notApplied = @($lines | Where-Object { $_ -like 'ext=*' -and $_ -like '*|NOT_APPLIED' })
    if (($lines -notcontains 'status=ok') -or $notApplied.Count -gt 0) {
        $problem = if ($notApplied.Count -gt 0) { 'не применены расширения: ' + ($notApplied -join ', ') } else { 'канарейка вернула ошибку' }
        Write-UiOperationResult -Title ("Канареечный вход ({0})" -f $BaseName) -Status 'FAIL' -Seconds $client.Seconds -Problem $problem
        return [pscustomobject]@{ Status = 'FAIL'; Text = $problem }
    }
    Write-UiOperationResult -Title ("Канареечный вход ({0})" -f $BaseName) -Status 'OK' -Seconds $client.Seconds
    return [pscustomobject]@{ Status = 'OK'; Text = ("вошёл за {0} с" -f $client.Seconds) }
}

function Select-ErpKitInteractive {
    param([object[]]$Kits, [string]$KitName, [string]$Header)
    if (@($Kits).Count -eq 0) {
        $dir = Get-ErpUpdateRootDir
        throw ("В каталоге комплектов {0} не найдено ни одной папки с файлом .cfu или .cf." -f $dir)
    }
    if ($KitName) {
        $matched = @($Kits | Where-Object { $_.Name -ieq $KitName -or $_.TargetVersion -ieq $KitName })
        if ($matched.Count -eq 0) {
            throw ("Комплект «{0}» не найден. Доступные: {1}" -f $KitName, ((@($Kits | ForEach-Object { $_.Name })) -join ', '))
        }
        return $matched[0]
    }
    if (-not (Test-UiCanAsk)) {
        if (@($Kits).Count -eq 1) { return $Kits[0] }
        throw 'Задано несколько комплектов обновления: укажите имя комплекта ключом -ErpUpdateKit.'
    }
    $labels = @(foreach ($k in $Kits) {
        $extCount = @($k.ExtItems).Count
        $kindText = if ($k.CfuPath -and $k.CfPath) { '.cfu + .cf' } elseif ($k.CfuPath) { '.cfu' } else { '.cf' }
        $notePart = if ($k.Notes) { " · $($k.Notes)" } else { '' }
        "{0} (версия {1}, {2}, расширений: {3}){4}" -f $k.Name, $k.TargetVersion, $kindText, $extCount, $notePart
    })
    $idx = Select-UiOne -Header $Header -Items $labels -CancelText 'Отмена'
    if ($idx -lt 0) { throw [OperationCanceledException]::new('Выбор комплекта обновления отменён.') }
    return $Kits[$idx]
}

function Invoke-ErpPostUpdateGitSync {
    param($Kit, [string]$TargetVersion, [switch]$Unattended)
    $results = New-Object System.Collections.Generic.List[string]
    if (-not [bool](Get-Setting $cfg 'ErpUpdatePostGitSync' $true)) {
        $results.Add('[SKIP] Синхронизация с Git отключена (ErpUpdatePostGitSync = $false).')
        return , $results.ToArray()
    }
    if (-not (Get-Setting $cfg 'GitHubTokenPassFile' '')) {
        $results.Add('[SKIP] Синхронизация с Git пропущена: не настроен GitHubTokenPassFile.')
        return , $results.ToArray()
    }

    $typicalRepo = [string](Get-Setting $cfg 'TypicalRepo' '')
    if ($typicalRepo) {
        try {
            $tempInfo = Get-ComConfigInfo -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
            if ($tempInfo.Ok -and $TargetVersion -and $tempInfo.Version -ne $TargetVersion) {
                $results.Add(("[WARN] Выгрузка типовой в {0} пропущена: версия {1} ({2}) не совпадает с целевой ({3})." -f $typicalRepo, $script:TempBase, $tempInfo.Version, $TargetVersion))
            }
            else {
                $doTypical = if ($Unattended) { $true } else { Confirm-Ui -Question ("Выгрузить обновлённую типовую конфигурацию ({0}) в Git ({1})?" -f $TargetVersion, $typicalRepo) -Yes 'Да, выгрузить' -No 'Пропустить' }
                if ($doTypical -eq $true) {
                    Invoke-GitTypical
                    $results.Add(("[OK] Типовая конфигурация выгружена в {0} ({1})." -f $typicalRepo, $script:DeployBranchOutcome))
                }
                else {
                    $results.Add(("[SKIP] Выгрузка типовой в {0} пропущена оператором." -f $typicalRepo))
                }
            }
        }
        catch {
            Write-Line ("  [WARN] Выгрузка типовой в Git не удалась: {0}" -f $_.Exception.Message) 'Yellow'
            $results.Add(("[WARN] Типовая в Git: {0}" -f $_.Exception.Message))
        }
    }

    $extRepo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
    if ($extRepo) {
        try {
            $gitSetup = Get-GitSetup
            $gitState = Read-GitState $gitSetup
            if ($Kit.ExtensionsPr -gt 0) {
                try {
                    $pull = Get-GhPull -Gh $gitSetup.Gh -Number $Kit.ExtensionsPr
                    Write-Line ("  PR расширений #{0} ({1}): состояние={2}, mergeable={3}" -f $pull.Number, $pull.Url, $pull.State, $pull.Mergeable) 'Cyan'
                    $results.Add(("[INFO] PR расширений #{0}: {1} ({2})" -f $pull.Number, $pull.State, $pull.Url))
                }
                catch {
                    $results.Add(("[WARN] Не удалось проверить PR #{0}: {1}" -f $Kit.ExtensionsPr, $_.Exception.Message))
                }
            }
            elseif (-not $Unattended) {
                $doExport = Confirm-Ui -Question ("Выгрузить адаптированные расширения из {0} в Git ({1})?" -f $script:TempBase, $extRepo) -Yes 'Да, выгрузить' -No 'Пропустить'
                if ($doExport -eq $true) {
                    Invoke-GitExport -Setup $gitSetup -State $gitState
                    $results.Add(("[OK] Расширения выгружены в {0} ({1})." -f $extRepo, $script:DeployBranchOutcome))
                }
                else {
                    $results.Add('[SKIP] Выгрузка расширений в Git пропущена оператором.')
                }
            }

            $doProdSnap = if ($Unattended) { $false } else { Confirm-Ui -Question ("Записать снимок внешних обработок {0} в ветку {1} ({2})?" -f $script:ProdBase, [string](Get-Setting $cfg 'ExtensionsProdBranch' 'prod'), $extRepo) -Yes 'Да, записать' -No 'Пропустить' }
            if ($doProdSnap -eq $true) {
                Invoke-GitProdSnapshot -Setup $gitSetup
                $results.Add(("[OK] Снимок рабочей в ветку prod выполнен ({0})." -f $script:DeployBranchOutcome))
            }
            else {
                $results.Add('[SKIP] Снимок рабочей в ветку prod пропущен.')
            }
        }
        catch {
            Write-Line ("  [WARN] Синхронизация репозитория расширений не удалась: {0}" -f $_.Exception.Message) 'Yellow'
            $results.Add(("[WARN] Репозиторий расширений: {0}" -f $_.Exception.Message))
        }
    }
    return , $results.ToArray()
}

function Invoke-ErpUpdateTemp {
    param([string]$KitName = '', [switch]$Unattended)

    # ЖЁСТКОЕ ПРАВИЛО: тестовая база не может быть в ForbiddenBases.
    $forbiddenList = @(Get-Setting $cfg 'ForbiddenBases' @() | Where-Object { $_ })
    foreach ($fb in $forbiddenList) {
        if ($script:TempBase -ieq ([string]$fb).Trim()) {
            throw ("Тестовая база «{0}» указана в ForbiddenBases: обновление тестовой остановлено." -f $script:TempBase)
        }
    }
    $allowedList = @(Get-Setting $cfg 'AllowedTestBases' @() | Where-Object { $_ })
    $isAllowedTemp = ($script:TempBase -imatch $TestBasePattern) -or (@($allowedList | Where-Object { $script:TempBase -ieq ([string]$_).Trim() }).Count -gt 0)
    if (-not $isAllowedTemp) {
        throw ("Имя базы «{0}» не похоже на тестовую и отсутствует в AllowedTestBases." -f $script:TempBase)
    }

    $kits = @(Get-ErpUpdateKits -RootDir (Get-ErpUpdateRootDir))
    $kit = Select-ErpKitInteractive -Kits $kits -KitName $KitName -Header ("Выберите комплект обновления для тестовой базы {0}" -f $script:TempBase)

    $cfgBefore = Get-ComConfigInfo -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    $fromVersion = if ($cfgBefore.Ok) { $cfgBefore.Version } else { '' }
    $selectedFile = Select-ErpUpdateKitFile -Kit $kit -CurrentVersion $fromVersion

    Write-UiSection ("Обновление конфигурации тестовой базы {0}: {1} -> {2}" -f $script:TempBase, $(if ($fromVersion) { $fromVersion } else { '?' }), $kit.TargetVersion)
    Write-Line ("  Комплект: {0}" -f $kit.Dir) 'DarkGray'
    Write-Line ("  Файл: {0} ({1})" -f $selectedFile.Path, $selectedFile.Reason) 'DarkGray'
    if (@($kit.ExtItems).Count -gt 0) {
        Write-Line ("  Расширения комплекта: {0}" -f ((@($kit.ExtItems | ForEach-Object { $_.Name })) -join ', ')) 'DarkGray'
    }

    if (-not $Unattended) {
        $go = Confirm-Ui -Question ("Начать обновление конфигурации {0} до версии {1} (файл {2})?" -f $script:TempBase, $kit.TargetVersion, [System.IO.Path]::GetFileName($selectedFile.Path)) -Yes 'Да, обновить' -No 'Отмена' -DefaultNo
        if ($go -ne $true) { throw [OperationCanceledException]::new('Обновление тестовой базы отменено оператором.') }
    }

    $tempLockState = New-GateLockState
    $tempLink = Connect-ClusterAgent
    $tempTarget = $null
    $removedPatches = @()
    $loadedExts = @()
    $handlersTimeoutSec = 60 * [int](Get-Setting $cfg 'ErpUpdateHandlersTimeoutMin' 60)
    $deferredTimeoutSec = 60 * [int](Get-Setting $cfg 'ErpUpdateDeferredTimeoutMin' 60)

    try {
        # Блокировки тестовой базы (обязательно снимаются в finally).
        try {
            $tempTarget = Get-BaseInfo -Link $tempLink -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
            $null = Set-GateJobsLock $tempLockState $tempTarget { param($t) Read-BaseInfoAgain $t $script:TempBase }
            $until = (Get-Date).AddHours([Math]::Max(2, [int](Get-Setting $cfg 'TempSessionLockHours' 2)))
            $msg = "Идёт обновление конфигурации {0} до версии {1}" -f $script:TempBase, $kit.TargetVersion
            Set-GateSessionLock $tempLockState $tempTarget ((Get-Date).AddMinutes(-30)) $until $script:UnlockCode $msg { param($t) Read-BaseInfoAgain $t $script:TempBase }
            $sessions = @(Get-BaseSessions $tempLink $script:TempBase)
            if (@($sessions | Where-Object { -not $_.IsError }).Count -gt 0) {
                $null = Stop-BaseSessions -Link $tempLink -BaseName $script:TempBase
                $null = Stop-BaseSessions -Link $tempLink -BaseName $script:TempBase -Designers
                Wait-DeploySessions -Link $tempLink -BaseName $script:TempBase -Target (Get-SessionTarget $tempLink $script:TempBase) -TimeoutSec 60
            }
            Close-DeployWorkerConnection $tempLink $script:TempBase
        }
        catch {
            Write-Line ("  [WARN] Блокировка кластера {0}: {1}" -f $script:TempBase, $_.Exception.Message) 'Yellow'
        }

        # 1. /UpdateCfg
        $updCfg = Invoke-Designer -BaseName $script:TempBase -Command @('/UpdateCfg', ('"{0}"' -f $selectedFile.Path)) `
            -LogName 'erp_update_cfg.log' -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию {0}" -f $script:TempBase)
        if ($updCfg.ExitCode -ne 0) {
            throw ("Обновление конфигурации (/UpdateCfg) на {0} завершилось с кодом {1}: {2}" -f $script:TempBase, $updCfg.ExitCode, $updCfg.Text)
        }

        # 2. /UpdateDBCfg
        $updDb = Invoke-Designer -BaseName $script:TempBase -Command @('/UpdateDBCfg') `
            -LogName 'erp_update_dbcfg.log' -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию БД {0}" -f $script:TempBase)
        if ($updDb.ExitCode -ne 0) {
            throw ("Обновление конфигурации БД (/UpdateDBCfg) на {0} завершилось с кодом {1}: {2}" -f $script:TempBase, $updDb.ExitCode, $updDb.Text)
        }

        # 3. Удаление патчей EF_* строго поимённо
        $removedPatches = @(Remove-ErpPatchExtensions -BaseName $script:TempBase)

        # 4. Загрузка адаптированных расширений из комплекта
        $loadedExts = @(Install-ErpKitExtensions -BaseName $script:TempBase -Kit $kit)

        # 5. Жёсткая проверка применимости расширений
        $timeoutCheckSec = 60 * [int](Get-Setting $cfg 'TimeoutCheckMin' 120)
        $applyRes = Invoke-Designer -BaseName $script:TempBase -Command @('/CheckCanApplyConfigurationExtensions') `
            -LogName 'erp_check_apply_ext.log' -TimeoutSec $timeoutCheckSec -Title ("Проверить применимость расширений {0}" -f $script:TempBase)
        if ($applyRes.ExitCode -ne 0) {
            throw ("Проверка применимости расширений на {0} не пройдена (код {1}): {2}" -f $script:TempBase, $applyRes.ExitCode, $applyRes.Text)
        }

        # 6. Обработчики обновления ИБ: подтверждение легальности -> монопольные -> отложенные
        $helperEpf = Build-ErpUpdateHelperEpf -BaseName $script:TempBase
        $legRes = Invoke-ErpUpdateHelper -BaseName $script:TempBase -Epf $helperEpf -Action 'confirmlegality' `
            -TargetVersion $kit.TargetVersion -TimeoutSec 300 -Title ("Подтвердить легальность обновлений ({0})" -f $script:TempBase)
        if (-not $legRes.Ok) {
            throw ("Не удалось подтвердить легальность обновлений на {0}: {1}" -f $script:TempBase, $legRes.Error)
        }

        $null = Invoke-ErpExclusiveHandlers -BaseName $script:TempBase -HelperEpf $helperEpf -TargetVersion $kit.TargetVersion -TimeoutSec $handlersTimeoutSec

        $defRes = Invoke-ErpUpdateHelper -BaseName $script:TempBase -Epf $helperEpf -Action 'deferred' `
            -TargetVersion $kit.TargetVersion -TimeoutSec $deferredTimeoutSec -Title ("Выполнить отложенные обработчики ({0})" -f $script:TempBase)
        if (-not $defRes.Ok) {
            throw ("Отложенные обработчики обновления на {0} завершились с ошибкой: {1}" -f $script:TempBase, $defRes.Error)
        }

        # 7. Канареечный вход
        $canaryRes = Invoke-ErpCanaryCheck -BaseName $script:TempBase
        if ($canaryRes.Status -eq 'FAIL') {
            throw ("Канареечный вход в {0} после обновления не прошёл: {1}" -f $script:TempBase, $canaryRes.Text)
        }
    }
    finally {
        if ($null -ne $tempTarget -and ($tempLockState.Expected.Count -gt 0 -or $tempLockState.JobsSet)) {
            try {
                $relJobs = [bool](Get-Setting $cfg 'ReleaseJobsLock' $false)
                $relTarget = Get-BaseInfo -Link (Connect-ClusterAgent) -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
                $released = Restore-GateLocks $tempLockState $relTarget $relJobs { param($t) Read-BaseInfoAgain $t $script:TempBase }
                if ($released) { Write-Line ("Снял с {0}: {1}." -f $script:TempBase, $released) 'Green' }
            }
            catch {
                Write-Line ("  [WARN] Не удалось снять блокировку {0}: {1}" -f $script:TempBase, $_.Exception.Message) 'Yellow'
            }
        }
    }

    # 8. Опциональный прогон гейта / YAxUnit на обновлённой тестовой
    if (-not $Unattended) {
        $runGate = Confirm-Ui -Question ("Обновление {0} завершено. Запустить прогон гейта и модульных тестов (как есть)?" -f $script:TempBase) -Yes 'Да, запустить гейт' -No 'Пропустить'
        if ($runGate -eq $true) {
            $runArgs = @{ AsIs = $true; OnNotGreen = 'Keep'; Config = $configPath }
            if ($UiChannel) { $runArgs['UiChannel'] = $UiChannel }
            & (Join-Path $Root 'run.ps1') @runArgs
            if ($LASTEXITCODE -ne 0) {
                throw ("Прогон гейта на обновлённой {0} завершился с кодом {1}. Маркер готовности к рабочей не записан." -f $script:TempBase, $LASTEXITCODE)
            }
        }
    }

    # 9. Запись маркера готовности для рабочей базы
    $markerPath = Save-ErpTempUpdateMarker -MarkerDir (Get-ErpUpdateMarkerDir) -TargetVersion $kit.TargetVersion `
        -FromVersion $fromVersion -BaseName $script:TempBase -KitName $kit.Name -UpdateFile $selectedFile.Path `
        -RemovedPatches $removedPatches -LoadedExtensions $loadedExts -RunDirPath $script:RunDir

    $summaryLines = @(
        ("Обновление конфигурации тестовой базы {0}" -f $script:TempBase),
        ("Версия: {0} -> {1}" -f $(if ($fromVersion) { $fromVersion } else { '?' }), $kit.TargetVersion),
        ("Файл: {0}" -f $selectedFile.Path),
        ("Удалено патчей EF_*: {0}" -f $removedPatches.Count),
        ("Загружено расширений комплекта: {0}" -f $loadedExts.Count),
        ("Маркер готовности для рабочей: {0}" -f $markerPath)
    )
    [System.IO.File]::WriteAllLines((Join-Path $script:RunDir 'summary.txt'), $summaryLines, $Utf8Bom)
    Write-Line ("ИТОГ: тестовая база {0} обновлена до {1}. Маркер записан: {2}" -f $script:TempBase, $kit.TargetVersion, $markerPath) 'Green'

    # 10. Предложить выгрузить типовую в Git (если настроен TypicalRepo)
    if (-not $Unattended -and (Get-Setting $cfg 'TypicalRepo' '')) {
        $doTypical = Confirm-Ui -Question ("Выгрузить новую типовую конфигурацию ({0}) в Git ({1})?" -f $kit.TargetVersion, [string](Get-Setting $cfg 'TypicalRepo' '')) -Yes 'Да, выгрузить' -No 'Позже'
        if ($doTypical -eq $true) {
            try { Invoke-GitTypical }
            catch { Write-Line ("  [WARN] Выгрузка типовой в Git не удалась: {0}" -f $_.Exception.Message) 'Yellow' }
        }
    }
    return 0
}

function Invoke-ErpUpdateProd {
    param([string]$KitName = '', [switch]$Unattended)

    if (-not $script:ProdBase) { throw 'Рабочая база (ProdBase) не задана в настройках.' }
    if (Test-DeployHourDenied (Get-Date)) {
        throw ("Сейчас {0} — обновлять рабочую в это время запрещено (DeployDeniedFrom/To): окно обновления {1}." -f (Get-Date -Format 'HH:mm'), (Get-DeployWindowText))
    }

    $kits = @(Get-ErpUpdateKits -RootDir (Get-ErpUpdateRootDir))
    $kit = Select-ErpKitInteractive -Kits $kits -KitName $KitName -Header ("Выберите комплект обновления для рабочей базы {0}" -f $script:ProdBase)

    # 1. Обязательная проверка маркера успешного обновления тестовой базы
    $marker = Read-ErpTempUpdateMarker -MarkerDir (Get-ErpUpdateMarkerDir) -TargetVersion $kit.TargetVersion
    if ($null -eq $marker) {
        throw ("Нет подтверждения успешного обновления тестовой базы до версии {0}. Сначала выполните пункт меню «Обновить конфигурацию ERP (тестовая)»." -f $kit.TargetVersion)
    }

    $cfgBefore = Get-ComConfigInfo -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
    $fromVersion = if ($cfgBefore.Ok) { $cfgBefore.Version } else { '' }
    $selectedFile = Select-ErpUpdateKitFile -Kit $kit -CurrentVersion $fromVersion

    # 2. Проверка свежести резервной копии SQL
    $backupDir = [string](Get-Setting $cfg 'ErpUpdateBackupDir' '')
    $maxAgeHours = [double](Get-Setting $cfg 'ErpUpdateBackupMaxAgeHours' 4)
    $bakStatus = Get-ErpBackupStatus -BackupDir $backupDir -MaxAgeHours $maxAgeHours
    Write-UiSection ("Обновление конфигурации рабочей базы {0}: {1} -> {2}" -f $script:ProdBase, $(if ($fromVersion) { $fromVersion } else { '?' }), $kit.TargetVersion)
    Write-Line ("  Тестовая проверена: {0} ({1}, {2})" -f $marker.verifiedAt, $marker.tempBase, $marker.user) 'Green'
    Write-Line ("  Файл: {0} ({1})" -f $selectedFile.Path, $selectedFile.Reason) 'DarkGray'

    switch ($bakStatus.Status) {
        'fresh' {
            Write-Line ("  Резервная копия: {0} ({1} ГБ, возраст {2} ч) — свежая." -f $bakStatus.File, $bakStatus.SizeGB, $bakStatus.AgeHours) 'Green'
        }
        'stale' {
            Write-Line ("  [WARN] Последняя резервная копия устарела: {0} (возраст {1} ч, порог {2} ч)." -f $bakStatus.File, $bakStatus.AgeHours, $maxAgeHours) 'Yellow'
        }
        'missing' {
            Write-Line ("  [WARN] Резервная копия не найдена: {0}" -f $bakStatus.Error) 'Yellow'
        }
        'inaccessible' {
            Write-Line ("  [WARN] Каталог резервных копий недоступен: {0}" -f $bakStatus.Error) 'Yellow'
        }
        default {
            Write-Line '  [WARN] Каталог резервных копий (ErpUpdateBackupDir) не задан.' 'Yellow'
        }
    }

    $sqlSrv = [string](Get-Setting $cfg 'ErpUpdateBackupSqlServer' '')
    $sqlDb = [string](Get-Setting $cfg 'ErpUpdateBackupSqlDatabase' '')
    if ($bakStatus.Status -ne 'fresh' -and $sqlSrv -and $sqlDb -and $backupDir -and -not $Unattended) {
        $makeBak = Confirm-Ui -Question ("Свежей резервной копии нет. Создать COPY_ONLY бэкап SQL [{0}] на {1} сейчас?" -f $sqlDb, $sqlSrv) -Yes 'Да, сделать бэкап' -No 'Нет, без бэкапа из гейта'
        if ($makeBak -eq $true) {
            $null = Invoke-ErpSqlBackup -Server $sqlSrv -Database $sqlDb -BackupDir $backupDir
            $bakStatus = Get-ErpBackupStatus -BackupDir $backupDir -MaxAgeHours $maxAgeHours
        }
    }

    if ($Unattended -and $bakStatus.Status -notin @('fresh', 'not-configured')) {
        throw ("Резервная копия рабочей базы не свежая ({0}): {1}" -f $bakStatus.Status, $bakStatus.Error)
    }
    if (-not $Unattended) {
        $confirmBak = Confirm-Ui -Question ("Подтвердите, что актуальная резервная копия {0} готова и можно начинать обновление до {1}." -f $script:ProdBase, $kit.TargetVersion) -Yes 'Подтверждаю, начать обновление' -No 'Отмена' -DefaultNo
        if ($confirmBak -ne $true) { throw [OperationCanceledException]::new('Обновление рабочей базы отменено до постановки блокировок.') }
    }

    # 3. Блокировки рабочей базы (всегда снимаются в finally через Clear-ProdLocks)
    $script:ProdLockState = New-GateLockState
    $prodLink = Connect-ClusterAgent
    $removedPatches = @()
    $loadedExts = @()
    $handlersTimeoutSec = 60 * [int](Get-Setting $cfg 'ErpUpdateHandlersTimeoutMin' 60)
    $deferredTimeoutSec = 60 * [int](Get-Setting $cfg 'ErpUpdateDeferredTimeoutMin' 60)
    $plainLogin = $null
    $gitResults = @()

    try {
        $prodTarget = Get-BaseInfo -Link $prodLink -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        $existingSessions = @(Get-BaseSessions $prodLink $script:ProdBase | Where-Object { -not $_.IsError })
        $activeUsers = @($existingSessions | Where-Object { -not $_.IsDesigner })

        if ([string]::IsNullOrEmpty($script:UnlockCode)) { $script:UnlockCode = '123' }
        $lockHours = [Math]::Max(2, [int](Get-Setting $cfg 'SessionLockHours' 2))

        if ($activeUsers.Count -gt 0 -and $deployWarnMinutes -gt 0 -and -not $Unattended) {
            $start = (Get-Date).AddMinutes($deployWarnMinutes)
            $until = $start.AddHours($lockHours)
            $script:WarnDurationMinutes = $lockHours * 60
            $msg = "В {0} база закроется для обновления конфигурации до {1}. Сохраните работу и выйдите до {0}." -f $start.ToString('HH:mm'), $kit.TargetVersion
            $script:DeploySessionsReport = 'снятие не подтверждено'
            try { Set-GateSessionLock $script:ProdLockState $prodTarget $start $until $script:UnlockCode $msg { param($t) Read-BaseInfoAgain $t $script:ProdBase } }
            finally { Save-ProdLockFile }
            $script:WarnLockAt = $start
            $script:WarnLockUntil = $until
            Wait-ProdWarnLock
        }
        else {
            $now = Get-Date
            $until = $now.AddHours($lockHours)
            $msg = "Идёт обновление конфигурации {0} до версии {1}, база заблокирована до {2}" -f $script:ProdBase, $kit.TargetVersion, $until.ToString('HH:mm')
            $script:DeploySessionsReport = 'снятие не подтверждено'
            try { Set-GateSessionLock $script:ProdLockState $prodTarget ($now.AddMinutes(-30)) $until $script:UnlockCode $msg { param($t) Read-BaseInfoAgain $t $script:ProdBase } }
            finally { Save-ProdLockFile }
            $script:ProdClosedAt = Get-Date
            if ($existingSessions.Count -gt 0) {
                $null = Stop-BaseSessions -Link $prodLink -BaseName $script:ProdBase
                $null = Stop-BaseSessions -Link $prodLink -BaseName $script:ProdBase -Designers
            }
        }

        # Запрет регламентных заданий
        $script:DeployJobsReport = 'снятие не подтверждено'
        try {
            $jobsSet = Set-GateJobsLock $script:ProdLockState $prodTarget { param($t) Read-BaseInfoAgain $t $script:ProdBase }
            if (-not $jobsSet) { $script:DeployJobsReport = 'стоял до обновления, оставлен' }
        }
        finally { Save-ProdLockFile }
        Close-DeployWorkerConnection $prodLink $script:ProdBase
        Wait-DeploySessions -Link $prodLink -BaseName $script:ProdBase -Target (Get-SessionTarget $prodLink $script:ProdBase) -TimeoutSec 60

        # 4. /UpdateCfg и /UpdateDBCfg
        $updCfg = Invoke-Designer -BaseName $script:ProdBase -Command @('/UpdateCfg', ('"{0}"' -f $selectedFile.Path)) `
            -LogName 'erp_prod_update_cfg.log' -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию {0}" -f $script:ProdBase)
        if ($updCfg.ExitCode -ne 0) {
            throw ("Обновление конфигурации (/UpdateCfg) на {0} завершилось с кодом {1}: {2}" -f $script:ProdBase, $updCfg.ExitCode, $updCfg.Text)
        }

        $updDb = Invoke-Designer -BaseName $script:ProdBase -Command @('/UpdateDBCfg') `
            -LogName 'erp_prod_update_dbcfg.log' -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию БД {0}" -f $script:ProdBase)
        if ($updDb.ExitCode -ne 0) {
            throw ("Обновление конфигурации БД (/UpdateDBCfg) на {0} завершилось с кодом {1}: {2}" -f $script:ProdBase, $updDb.ExitCode, $updDb.Text)
        }

        # 5. Удаление патчей EF_* строго поимённо и загрузка расширений комплекта
        $removedPatches = @(Remove-ErpPatchExtensions -BaseName $script:ProdBase)
        $loadedExts = @(Install-ErpKitExtensions -BaseName $script:ProdBase -Kit $kit)

        # 6. Жёсткая проверка применимости расширений
        $timeoutCheckSec = 60 * [int](Get-Setting $cfg 'TimeoutCheckMin' 120)
        $applyRes = Invoke-Designer -BaseName $script:ProdBase -Command @('/CheckCanApplyConfigurationExtensions') `
            -LogName 'erp_prod_check_apply_ext.log' -TimeoutSec $timeoutCheckSec -Title ("Проверить применимость расширений {0}" -f $script:ProdBase)
        if ($applyRes.ExitCode -ne 0) {
            throw ("Проверка применимости расширений на {0} не пройдена (код {1}): {2}" -f $script:ProdBase, $applyRes.ExitCode, $applyRes.Text)
        }

        # 7. Подтверждение легальности, монопольные и отложенные обработчики
        $helperEpf = Build-ErpUpdateHelperEpf -BaseName $script:ProdBase
        $legRes = Invoke-ErpUpdateHelper -BaseName $script:ProdBase -Epf $helperEpf -Action 'confirmlegality' `
            -TargetVersion $kit.TargetVersion -TimeoutSec 300 -Title ("Подтвердить легальность обновлений ({0})" -f $script:ProdBase)
        if (-not $legRes.Ok) {
            throw ("Не удалось подтвердить легальность обновлений на {0}: {1}" -f $script:ProdBase, $legRes.Error)
        }

        $null = Invoke-ErpExclusiveHandlers -BaseName $script:ProdBase -HelperEpf $helperEpf -TargetVersion $kit.TargetVersion -TimeoutSec $handlersTimeoutSec

        $defRes = Invoke-ErpUpdateHelper -BaseName $script:ProdBase -Epf $helperEpf -Action 'deferred' `
            -TargetVersion $kit.TargetVersion -TimeoutSec $deferredTimeoutSec -Title ("Выполнить отложенные обработчики ({0})" -f $script:ProdBase)
        if (-not $defRes.Ok) {
            throw ("Отложенные обработчики обновления на {0} завершились с ошибкой: {1}" -f $script:ProdBase, $defRes.Error)
        }

        # 8. Канареечный вход с кодом разрешения
        $canaryRes = Invoke-ErpCanaryCheck -BaseName $script:ProdBase
        if ($canaryRes.Status -eq 'FAIL') {
            throw ("Канареечный вход в {0} после обновления не прошёл: {1}" -f $script:ProdBase, $canaryRes.Text)
        }
    }
    finally {
        Clear-ProdLocks
    }

    # 9. Контрольный вход без кода разрешения (/UC) после снятия блокировок
    $plainLogin = Test-ProdPlainLogin
    if ($null -ne $plainLogin) {
        $plColor = if ($plainLogin.Status -eq 'OK') { 'Green' } elseif ($plainLogin.Status -eq 'FAIL') { 'Red' } else { 'Yellow' }
        Write-Line ("[{0}] Вход без кода разрешения: {1}" -f $plainLogin.Status, $plainLogin.Text) $plColor
    }

    # 10. Пост-обновление Git (ошибка не откатывает обновление базы)
    $gitResults = @(Invoke-ErpPostUpdateGitSync -Kit $kit -TargetVersion $kit.TargetVersion -Unattended:$Unattended)

    $summaryLines = New-Object System.Collections.Generic.List[string]
    $summaryLines.Add(("Обновление конфигурации рабочей базы {0}" -f $script:ProdBase))
    $summaryLines.Add(("Версия: {0} -> {1}" -f $(if ($fromVersion) { $fromVersion } else { '?' }), $kit.TargetVersion))
    $summaryLines.Add(("Файл: {0}" -f $selectedFile.Path))
    $summaryLines.Add(("Удалено патчей EF_*: {0}" -f $removedPatches.Count))
    $summaryLines.Add(("Загружено расширений комплекта: {0}" -f $loadedExts.Count))
    $downtime = Get-ProdDowntimeText
    if ($downtime) { $summaryLines.Add($downtime) }
    if ($null -ne $plainLogin) { $summaryLines.Add(("[{0}] Вход без кода разрешения: {1}" -f $plainLogin.Status, $plainLogin.Text)) }
    foreach ($gl in $gitResults) { $summaryLines.Add($gl) }

    [System.IO.File]::WriteAllLines((Join-Path $script:RunDir 'summary.txt'), $summaryLines.ToArray(), $Utf8Bom)
    $record = [ordered]@{
        time             = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        base             = $script:ProdBase
        fromVersion      = $fromVersion
        targetVersion    = $kit.TargetVersion
        kitName          = $kit.Name
        file             = $selectedFile.Path
        backupFile       = $bakStatus.File
        removedPatches   = @($removedPatches)
        loadedExtensions = @($loadedExts)
        plainLogin       = if ($null -ne $plainLogin) { [ordered]@{ status = $plainLogin.Status; text = $plainLogin.Text } } else { $null }
        gitSync          = @($gitResults)
    }
    [System.IO.File]::WriteAllText((Join-Path $script:RunDir 'erp-update.json'), (ConvertTo-Json -InputObject $record -Depth 6), $Utf8Bom)

    if ($null -ne $plainLogin -and $plainLogin.Status -eq 'FAIL') {
        Write-Line ("ИТОГ: база {0} обновлена до {1}, но вход без кода разрешения не подтверждён!" -f $script:ProdBase, $kit.TargetVersion) 'Red'
        return 1
    }
    Write-Line ("ИТОГ: рабочая база {0} обновлена до версии {1}." -f $script:ProdBase, $kit.TargetVersion) 'Green'
    return 0
}
