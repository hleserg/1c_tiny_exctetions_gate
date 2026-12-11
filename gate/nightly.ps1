#requires -Version 5.1
<#
.SYNOPSIS
    Ночная проверка тестовой базы: с изменениями из Git или в текущем состоянии.
.DESCRIPTION
    Версия 00000000.000000.

    .\nightly.ps1 -Install [-At 03:30]
        Задание планировщика Windows ci-gate-nightly: каждый день в At (или NightlyAt из config.psd1,
        по умолчанию 03:30) запускать этот скрипт. Время в часы NightlyDeniedFrom..To (по умолчанию 22:00-02:00) не принимается: в это окно
        ставят обновления. Задание - от текущего пользователя (его файлы паролей DPAPI), только пока
        он вошёл в систему; «выполнять для всех пользователей» - в планировщике руками, с паролем.

    .\nightly.ps1 -Uninstall      снять задание.
    .\nightly.ps1 -Status         задание (следующий запуск, итог прошлого) и итог последнего прогона.

    .\nightly.ps1
        Сам ночной прогон: run.ps1 «как есть» без вопросов (-OnNotGreen Keep -OnSessions Continue).
        Задан репозиторий расширений (ExtensionsRepo) - сначала «Загрузить из git» без человека (deploy.ps1
        -GitImport -GitUnattended, раздел 5.23): правки temp уходят веткой и pull request, temp не трогается;
        правок нет, а main ушёл вперёд - прогон гейта с ним, он и есть ночной. Иначе - «как есть».
        Вывод - в nightly\<время>.log, итог - в nightly\last.json и строкой в nightly\history.txt.
        Утром итог виден в меню гейта (ci, .\run.cmd).
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Status,
    [string]$At = '',
    # Задаёт ci.exe; ночному прогону канал не нужен: вопросов нет.
    [string]$UiChannel = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$Root = $PSScriptRoot
$TaskName = 'ci-gate-nightly'
$nightlyDir = Join-Path $Root 'nightly'
$utf8Bom = New-Object System.Text.UTF8Encoding($true)

$cfg = @{}
$configPath = Join-Path $Root 'config.psd1'
if (Test-Path -LiteralPath $configPath) { $cfg = Import-PowerShellDataFile -LiteralPath $configPath }
# Настройки площадки (config.site.psd1) - как в run.ps1: ключа нет в config.psd1 или он там пустой - оттуда.
$siteConfigPath = Join-Path $Root 'config.site.psd1'
if (Test-Path -LiteralPath $siteConfigPath) {
    $siteConfig = Import-PowerShellDataFile -LiteralPath $siteConfigPath
    foreach ($siteKey in @($siteConfig.Keys)) {
        $ownEmpty = $false
        if ($cfg.ContainsKey($siteKey)) {
            $own = $cfg[$siteKey]
            $ownEmpty = ($null -eq $own) -or (($own -is [array]) -and @($own).Count -eq 0) -or (($own -is [string]) -and $own -eq '')
        }
        if (-not $cfg.ContainsKey($siteKey) -or $ownEmpty) { $cfg[$siteKey] = $siteConfig[$siteKey] }
    }
}

function Get-NightlySetting {
    param([string]$Key, $Default)
    if ($cfg.ContainsKey($Key) -and $null -ne $cfg[$Key]) { return $cfg[$Key] }
    return $Default
}

function ConvertTo-NightlyTime {
    # «ЧЧ:ММ» -> DateTime сегодня в это время. Не время или запретные часы (NightlyDeniedFrom..To) - исключение.
    param([string]$Text)
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($Text.Trim(), 'H:mm', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        throw ("Значение «{0}» не задаёт время запуска. Укажите время в формате ЧЧ:ММ в NightlyAt или в параметре -At." -f $Text)
    }
    # ** Хлебников С.Ю. 20261120 Запретные часы ночного прогона - из настроек (по умолчанию 22-02, как было).
    if (Test-NightlyDenied $parsed) {
        throw ("Время {0} попадает в часы {1}, отведённые для резервного копирования и обновления (NightlyDeniedFrom/To). Выберите время за пределами этого интервала." -f $parsed.ToString('HH:mm'), (Get-NightlyDeniedText))
    }
    # ** Хлебников С.Ю. 20261120 конец
    return $parsed
}

function Test-NightlyDenied {
    # Попадает ли время в запретные часы ночного прогона (NightlyDeniedFrom..To, по умолчанию 22-02).
    param([datetime]$At)
    $nightFrom = [int](Get-NightlySetting 'NightlyDeniedFrom' 22)
    $nightTo = [int](Get-NightlySetting 'NightlyDeniedTo' 2)
    if ($nightFrom -gt $nightTo) { return ($At.Hour -ge $nightFrom -or $At.Hour -lt $nightTo) }
    if ($nightFrom -lt $nightTo) { return ($At.Hour -ge $nightFrom -and $At.Hour -lt $nightTo) }
    return $false
}

function Get-NightlyDeniedText {
    return ('{0:00}:00-{1:00}:00' -f [int](Get-NightlySetting 'NightlyDeniedFrom' 22), [int](Get-NightlySetting 'NightlyDeniedTo' 2))
}

if ($Install) {
    $timeText = $At
    if (-not $timeText) { $timeText = [string](Get-NightlySetting 'NightlyAt' '03:30') }
    try { $time = ConvertTo-NightlyTime $timeText }
    catch { Write-Host ("Задание не создано: {0}" -f $_.Exception.Message) -ForegroundColor Red; exit 1 }
    $script = Join-Path $Root 'nightly.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $script) -WorkingDirectory $Root
    $trigger = New-ScheduledTaskTrigger -Daily -At $time
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 6)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Force `
        -Description 'Гейт 1С проверяет тестовую базу. При настроенном репозитории сначала сверяет Git и при необходимости загружает изменения. Иначе проверяет текущее состояние базы.' | Out-Null
    Write-Host ("Задание {0}: каждый день в {1}, от пользователя {2}, пока он в системе." -f $TaskName, $time.ToString('HH:mm'), $env:USERNAME) -ForegroundColor Green
    Write-Host 'Итог - nightly\last.json, утром он виден в меню гейта.'
    exit 0
}

if ($Uninstall) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $task) { Write-Host ("Задания {0} нет." -f $TaskName); exit 0 }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host ("Задание {0} снято." -f $TaskName) -ForegroundColor Green
    exit 0
}

if ($Status) {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $task) { Write-Host ("Задания {0} нет: поставить - .\nightly.ps1 -Install" -f $TaskName) }
    else {
        $info = Get-ScheduledTaskInfo -TaskName $TaskName
        Write-Host ("Задание {0}: {1}; следующий запуск {2}; прошлый {3}, код {4}" -f $TaskName, $task.State, $info.NextRunTime, $info.LastRunTime, $info.LastTaskResult)
    }
    $lastFile = Join-Path $nightlyDir 'last.json'
    if (Test-Path -LiteralPath $lastFile) {
        $last = [System.IO.File]::ReadAllText($lastFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
        $description = ''
        if ($last.PSObject.Properties['mode']) { $description = ' · ' + $last.mode }
        if ($last.PSObject.Properties['commit'] -and $last.commit) { $description += ' · ' + $last.commit }
        Write-Host ("Последний ночной прогон: {0}{4}, вердикт {1}, прогон {2}, вывод {3}" -f $last.time, $last.verdict, $last.runId, $last.log, $description)
    }
    else { Write-Host 'Ночных прогонов ещё не было.' }
    exit 0
}

# Ночной прогон. Один родительский журнал связывает импорт и проверку в отдельных процессах.
if (Test-Path -LiteralPath (Join-Path $Root 'common.ps1')) { . (Join-Path $Root 'common.ps1') }
. (Join-Path $Root 'operations.ps1')
. (Join-Path $Root 'operation-report.ps1')

$nightlyBlockingOps = @('run', 'run-resume', 'GitImport', 'GitExport', 'Deploy', 'Prepare', 'ApplyPrepared', 'Delivery', 'tests', 'nightly')

function Test-NightlyPidAlive {
    param([string]$PidText, [string]$StartText = '')
    $procId = 0
    if (-not [int]::TryParse($PidText.Trim(), [ref]$procId) -or $procId -le 0) { return $false }
    if ($procId -eq $PID) { return $false }
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($null -eq $proc) { return $false }
    if (-not $StartText) { return $true }
    try {
        if ($proc.StartTime.ToString('o') -eq $StartText.Trim()) { return $true }
        if ([Environment]::OSVersion.Platform -ne [PlatformID]::Unix) { return $false }
        $expected = [datetimeoffset]::Parse($StartText.Trim(), [System.Globalization.CultureInfo]::InvariantCulture)
        return ([Math]::Abs(($proc.StartTime.ToUniversalTime() - $expected.UtcDateTime).TotalMilliseconds) -lt 50)
    } catch { return $true }
}

function Find-LocalActiveGateRun {
    param([string]$RunsRoot, [string]$OwnOperationId = '')
    # 1) Маркеры активных прогонов и операций (runs\ и deploy\) - работают даже без RunReportRepo и PublishOperations.
    $markerRoots = New-Object System.Collections.Generic.List[string]
    if ($RunsRoot) { $markerRoots.Add($RunsRoot) }
    $deployDirSetting = [string](Get-NightlySetting 'DeployDir' 'deploy')
    if (-not $deployDirSetting) { $deployDirSetting = 'deploy' }
    $deployRoot = if ([System.IO.Path]::IsPathRooted($deployDirSetting)) { $deployDirSetting } else { Join-Path $Root $deployDirSetting }
    if ($deployRoot -and ($markerRoots -notcontains $deployRoot)) { $markerRoots.Add($deployRoot) }
    foreach ($markerRoot in $markerRoots) {
        if (-not (Test-Path -LiteralPath $markerRoot)) { continue }
        foreach ($marker in @(Get-ChildItem -LiteralPath $markerRoot -Filter 'active-run.*.pid' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            try {
                $raw = [System.IO.File]::ReadAllText($marker.FullName, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Trim()
                if (-not $raw) { continue }
                $parts = $raw.Split('|')
                if ($parts.Count -lt 3) { continue }
                $startPart = if ($parts.Count -ge 4) { $parts[3] } else { '' }
                if (Test-NightlyPidAlive -PidText $parts[2] -StartText $startPart) {
                    $label = if ($parts[1]) { $parts[1] } else { $marker.Name }
                    $detailText = if ($parts[0] -eq 'run') { "локальный прогон {0} (PID {1})" -f $label, $parts[2] } else { "локальная операция {0} ({1}, PID {2})" -f $parts[0], $label, $parts[2] }
                    return [pscustomobject]@{ Source = 'local-marker'; Operation = $parts[0]; RunId = $label; Detail = $detailText }
                }
            } catch { }
        }
    }
    if ($RunsRoot -and (Test-Path -LiteralPath $RunsRoot)) {
        # 2) Незавершённые папки прогонов с живым pid.txt (без verdict.json).
        foreach ($dir in @(Get-ChildItem -LiteralPath $RunsRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending)) {
            if (Test-Path -LiteralPath (Join-Path $dir.FullName 'verdict.json')) { continue }
            $pidFile = Join-Path $dir.FullName 'pid.txt'
            if (-not (Test-Path -LiteralPath $pidFile)) { continue }
            try {
                $raw = [System.IO.File]::ReadAllText($pidFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Trim()
                $parts = $raw.Split('|')
                if ($parts.Count -ge 1 -and (Test-NightlyPidAlive -PidText $parts[0] -StartText $(if ($parts.Count -ge 2) { $parts[1] } else { '' }))) {
                    return [pscustomobject]@{ Source = 'local-run'; Operation = 'run'; RunId = $dir.Name; Detail = ("локальный прогон {0} (PID {1})" -f $dir.Name, $parts[0]) }
                }
            } catch { }
        }
    }
    # 3) Живые локальные операции гейта (deploy\operations и runs\operations) без *-finish.json*.
    $opRoots = New-Object System.Collections.Generic.List[string]
    try {
        $primaryOps = Get-OperationRoot $cfg
        if ($primaryOps) { $opRoots.Add($primaryOps) }
    } catch { }
    if ($RunsRoot) {
        $altOps = Join-Path $RunsRoot 'operations'
        if ($opRoots -notcontains $altOps) { $opRoots.Add($altOps) }
    }
    foreach ($opsRoot in $opRoots) {
        if (-not (Test-Path -LiteralPath $opsRoot)) { continue }
        foreach ($opDir in @(Get-ChildItem -LiteralPath $opsRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
            if ($OwnOperationId -and $opDir.Name -eq $OwnOperationId) { continue }
            if (@(Get-ChildItem -LiteralPath $opDir.FullName -Filter '*-finish.json*' -File -ErrorAction SilentlyContinue).Count -gt 0) { continue }
            $pidFile = Join-Path $opDir.FullName 'pid.txt'
            if (-not (Test-Path -LiteralPath $pidFile)) { continue }
            try {
                $raw = [System.IO.File]::ReadAllText($pidFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Trim()
                $parts = $raw.Split('|')
                if ($parts.Count -lt 1 -or -not (Test-NightlyPidAlive -PidText $parts[0] -StartText $(if ($parts.Count -ge 2) { $parts[1] } else { '' }))) { continue }
                $opName = ''
                foreach ($startName in @('00000-start.json', '00000-start.json.sent')) {
                    $startPath = Join-Path $opDir.FullName $startName
                    if (Test-Path -LiteralPath $startPath) {
                        $startObj = [System.IO.File]::ReadAllText($startPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                        if ($null -ne $startObj -and $null -ne $startObj.PSObject.Properties['operation']) { $opName = [string]$startObj.operation }
                        break
                    }
                }
                if ($opName -and ($nightlyBlockingOps -contains $opName)) {
                    return [pscustomobject]@{ Source = 'local-operation'; Operation = $opName; RunId = $opDir.Name; Detail = ("локальная операция {0} ({1}, PID {2})" -f $opName, $opDir.Name, $parts[0]) }
                }
            } catch { }
        }
    }
    return $null
}

function Find-RemoteActiveGateRun {
    param([string]$OwnOperationId = '')
    try {
        if (-not (Test-OperationEnabled $cfg)) { return $null }
        $repo = [string](Get-NightlySetting 'RunFilesRepo' '')
        if ($repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { return $null }
        $ghScript = Join-Path $Root 'github.ps1'
        if (-not (Test-Path -LiteralPath $ghScript)) { return $null }
        $fakeDir = [string]$env:CI_FAKE_GITHUB
        $token = ''
        if ($fakeDir) {
            $token = 'fake'
        }
        else {
            $passFile = [string](Get-NightlySetting 'GitHubTokenPassFile' '')
            if (-not $passFile) { return $null }
            if ($passFile -eq 'gh-keyring') {
                if (-not (Get-Command Get-GhKeyringToken -CommandType Function -ErrorAction SilentlyContinue)) { return $null }
                $token = Get-GhKeyringToken
            }
            else {
                $tokenPath = $passFile
                if (-not [System.IO.Path]::IsPathRooted($tokenPath)) { $tokenPath = Join-Path $Root $tokenPath }
                $token = Read-GateTokenFile $tokenPath
            }
            if (-not $token) { return $null }
        }
        if (-not (Get-Command New-GhContext -CommandType Function -ErrorAction SilentlyContinue)) { . $ghScript }
        $branch = [string](Get-NightlySetting 'RunFilesBranch' 'gate-runs')
        if (-not $branch) { $branch = 'gate-runs' }
        $gh = New-GhContext -Repo $repo -Token $token
        $nowUtc = [DateTimeOffset]::UtcNow
        $dates = @($nowUtc.ToString('yyyy-MM-dd'), $nowUtc.AddDays(-1).ToString('yyyy-MM-dd'))
        $candidateIds = New-Object System.Collections.Generic.List[string]
        $fakeFiles = $null
        if ($gh.FakeDir) {
            $head = Get-GhHead -Gh $gh -Branch $branch
            if (-not $head.Sha) { return $null }
            $fakeFiles = Get-GhFiles -Gh $gh -Commit $head.Sha
            foreach ($key in @($fakeFiles.Keys)) {
                if ($key -match '^operations/by-date/([^/]+)/([^/]+)\.json$' -and ($dates -contains $Matches[1])) {
                    $candidateIds.Add($Matches[2])
                }
            }
        }
        else {
            foreach ($d in $dates) {
                $ans = Invoke-GhApi -Gh $gh -Method 'GET' -Path ('/repos/{0}/contents/operations/by-date/{1}?ref={2}' -f $gh.Repo, $d, [uri]::EscapeDataString($branch)) -AllowStatus @(404)
                if ($ans.Status -ne 200) { continue }
                $entries = @($ans.Text | ConvertFrom-Json)
                foreach ($entry in $entries) {
                    if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['name'] -and ([string]$entry.name) -like '*.json') {
                        $candidateIds.Add([IO.Path]::GetFileNameWithoutExtension([string]$entry.name))
                    }
                }
            }
        }
        $topIds = @($candidateIds | Sort-Object -Unique -Descending)
        foreach ($opId in $topIds) {
            if ($OwnOperationId -and $opId -eq $OwnOperationId) { continue }
            $statusPath = 'operations/{0}/status.json' -f $opId
            $st = $null
            if ($gh.FakeDir) {
                if (-not $fakeFiles.ContainsKey($statusPath)) { continue }
                $rawBytes = Get-GhBlob -Gh $gh -Sha $fakeFiles[$statusPath]
                $st = [System.Text.Encoding]::UTF8.GetString($rawBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
            }
            else {
                $stAns = Invoke-GhApi -Gh $gh -Method 'GET' -Path ('/repos/{0}/contents/{1}?ref={2}' -f $gh.Repo, $statusPath, [uri]::EscapeDataString($branch)) -AllowStatus @(404)
                if ($stAns.Status -ne 200) { continue }
                $contentObj = $stAns.Text | ConvertFrom-Json
                if ($null -eq $contentObj -or $null -eq $contentObj.PSObject.Properties['content']) { continue }
                $decoded = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String(([string]$contentObj.content -replace '\s', ''))).TrimStart([char]0xFEFF)
                $st = $decoded | ConvertFrom-Json
            }
            if ($null -eq $st) { continue }
            $stStatus = if ($null -ne $st.PSObject.Properties['status']) { [string]$st.status } else { '' }
            if ($stStatus -notin @('running', 'waitingForOperator')) { continue }
            $stOp = if ($null -ne $st.PSObject.Properties['operation']) { [string]$st.operation } else { '' }
            if (-not $stOp -or ($nightlyBlockingOps -notcontains $stOp)) { continue }
            $latestAt = [DateTimeOffset]::MinValue
            foreach ($field in @('heartbeatAt', 'lastEventAt', 'startedAt')) {
                if ($null -ne $st.PSObject.Properties[$field] -and $st.$field) {
                    $parsedAt = [DateTimeOffset]::MinValue
                    if ([DateTimeOffset]::TryParse([string]$st.$field, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedAt)) {
                        if ($parsedAt -gt $latestAt) { $latestAt = $parsedAt }
                    }
                }
            }
            if ($latestAt -eq [DateTimeOffset]::MinValue -or ($nowUtc - $latestAt).TotalMinutes -gt 20) { continue }
            $stRun = if ($null -ne $st.PSObject.Properties['run']) { [string]$st.run } else { '' }
            $stTitle = if ($null -ne $st.PSObject.Properties['title']) { [string]$st.title } else { '' }
            $label = if ($stRun) { $stRun } else { $opId }
            $detail = "удалённая операция {0} ({1})" -f $stOp, $label
            if ($stTitle) { $detail += (", шаг: {0}" -f $stTitle) }
            return [pscustomobject]@{ Source = 'github'; Operation = $stOp; RunId = $label; Detail = $detail }
        }
    } catch { }
    return $null
}

function Find-ActiveGateRun {
    param([string]$RunsRoot, [string]$OwnOperationId = '')
    $local = Find-LocalActiveGateRun -RunsRoot $RunsRoot -OwnOperationId $OwnOperationId
    if ($null -ne $local) { return $local }
    return (Find-RemoteActiveGateRun -OwnOperationId $OwnOperationId)
}

$nightOperation = Start-GateOperation $cfg $configPath 'nightly'
$ownOperationId = ''
$childArguments = @()
if ($nightOperation) {
    $ownOperationId = [IO.Path]::GetFileName($nightOperation.Dir)
    $childArguments = @('-ParentOperationId', $ownOperationId)
}
$nightOutcome = 'failed'
$exitCode = 1
$runId = ''
try {
Write-OperationEvent $nightOperation 'step' @{title='Подготовка ночного прогона'}
New-Item -ItemType Directory -Path $nightlyDir -Force | Out-Null
$started = Get-Date
$stamp = $started.ToString('yyyyMMdd-HHmmss')
$logFile = Join-Path $nightlyDir ($stamp + '.log')
# Задание стартует и с опозданием (компьютер спал - StartWhenAvailable): по расписанию время разрешённое, а на деле
# уже запретные часы. Тогда ни загрузки из git, ни прогона (#11).
if (Test-NightlyDenied $started) {
    $note = ('ночной прогон не запущен: фактический старт {0} - в запретные часы {1} (NightlyDeniedFrom/To), в них бэкап и обновление рабочей' -f $started.ToString('HH:mm'), (Get-NightlyDeniedText))
    [System.IO.File]::WriteAllLines($logFile, [string[]]@($note), $utf8Bom)
    $record = [ordered]@{ time = $started.ToString('yyyy-MM-dd HH:mm:ss'); finished = $started.ToString('yyyy-MM-dd HH:mm:ss'); runId = ''; verdict = 'NONE'; exitCode = 0; log = $logFile; note = $note; mode = 'Запуск пропущен'; commit = '' }
    [System.IO.File]::WriteAllText((Join-Path $nightlyDir 'last.json'), (ConvertTo-Json -InputObject $record), $utf8Bom)
    [System.IO.File]::AppendAllText((Join-Path $nightlyDir 'history.txt'), ("{0}`t{1}`t{2}`t{3}`r`n" -f $record.time, 'NONE', '', 0), $utf8Bom)
    Write-Host $note
    $nightOutcome = 'skipped'
    $exitCode = 0
    exit 0
}
$runsRoot = Join-Path $Root ([string](Get-NightlySetting 'RunsDir' 'runs'))
if ([System.IO.Path]::IsPathRooted([string](Get-NightlySetting 'RunsDir' 'runs'))) { $runsRoot = [string](Get-NightlySetting 'RunsDir' 'runs') }
$activeRun = Find-ActiveGateRun -RunsRoot $runsRoot -OwnOperationId $ownOperationId
if ($null -ne $activeRun) {
    $note = ('ночной прогон отменён на эту ночь: уже идёт {0}' -f $activeRun.Detail)
    [System.IO.File]::WriteAllLines($logFile, [string[]]@($note), $utf8Bom)
    $record = [ordered]@{ time = $started.ToString('yyyy-MM-dd HH:mm:ss'); finished = $started.ToString('yyyy-MM-dd HH:mm:ss'); runId = ''; verdict = 'NONE'; exitCode = 0; log = $logFile; note = $note; mode = 'Отменён: шёл другой прогон'; commit = '' }
    [System.IO.File]::WriteAllText((Join-Path $nightlyDir 'last.json'), (ConvertTo-Json -InputObject $record), $utf8Bom)
    [System.IO.File]::AppendAllText((Join-Path $nightlyDir 'history.txt'), ("{0}`t{1}`t{2}`t{3}`r`n" -f $record.time, 'NONE', '', 0), $utf8Bom)
    Write-Host $note
    $nightOutcome = 'skipped'
    $exitCode = 0
    exit 0
}
$known = @{}
if (Test-Path -LiteralPath $runsRoot) { foreach ($dir in @(Get-ChildItem -LiteralPath $runsRoot -Directory)) { $known[$dir.Name] = $true } }

# Отдельный процесс: у run.ps1 свои trap и exit, ночной скрипт должен дожить до итога.
# Строки stderr при 2>&1 в PowerShell 5.1 становятся ошибками: при Stop они прервали бы ночной скрипт.
$output = @()
$exitCode = 0
$gitRan = $false
$importFailed = $false
$mode = 'Текущее состояние базы'
$commit = ''
$importRun = ''
$extensionsRepo = [string](Get-NightlySetting 'ExtensionsRepo' '')
if ($extensionsRepo -and (Test-Path -LiteralPath (Join-Path $Root 'deploy.ps1')) -and (Test-Path -LiteralPath (Join-Path $Root 'github.ps1'))) {
    # Сначала - «Загрузить из git» без человека. Его итог - git\<репозиторий>\last-import.json: был ли прогон гейта.
    $gitDirSetting = [string](Get-NightlySetting 'GitDir' 'git')
    $gitRoot = $gitDirSetting
    if (-not [System.IO.Path]::IsPathRooted($gitRoot)) { $gitRoot = Join-Path $Root $gitRoot }
    $importFile = Join-Path (Join-Path $gitRoot ($extensionsRepo.Split('/')[-1])) 'last-import.json'
    if (Test-Path -LiteralPath $importFile) { Remove-Item -LiteralPath $importFile -Force }
    $ErrorActionPreference = 'Continue'
    Write-OperationEvent $nightOperation 'step' @{title='Загрузка из Git'}
    $output += @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'deploy.ps1') -GitImport -GitUnattended -FullUnitTests -FullCheckConfig @childArguments 2>&1)
    $exitCode = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if (Test-Path -LiteralPath $importFile) {
        try {
            $import = [System.IO.File]::ReadAllText($importFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $gitRan = [bool]$import.ran
            if ($gitRan) {
                $mode = 'Прогон с изменениями из Git'
                if ($import.PSObject.Properties['commit']) { $commit = [string]$import.commit }
                if ($import.PSObject.Properties['run']) { $importRun = [string]$import.run }
            }
            $output += ('Загрузка из git: {0}' -f [string]$import.note)
        }
        catch { $output += ('Не удалось прочитать итог загрузки из Git. Проверьте файл {0} и вывод импорта в {1}. {2}' -f $importFile, $logFile, $_.Exception.Message) }
    }
    else { $output += 'Загрузка из git не дошла до итога (см. вывод выше): ночной прогон - «как есть».' }
    if (-not $gitRan -and $exitCode -ne 0) {
        $importFailed = $true
        Write-OperationEvent $nightOperation 'fail' @{stage='import';status='failed';exitCode=$exitCode}
    }
}
if (-not $gitRan) {
    $ErrorActionPreference = 'Continue'
    Write-OperationEvent $nightOperation 'step' @{title='Ночная проверка тестовой базы'}
    $output += @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'run.ps1') -OnNotGreen Keep -OnSessions Continue -FullUnitTests -FullCheckConfig @childArguments 2>&1)
    $exitCode = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
}
[System.IO.File]::WriteAllLines($logFile, [string[]]@($output | ForEach-Object { [string]$_ }), $utf8Bom)
# Прогон оборвался (упал процесс, его сняли) - итог в GitHub отправит publish.ps1 -Pending, если отправка включена.
try { Start-GatePendingReports $configPath $cfg }
catch { Write-Warning 'Не удалось запустить отправку прежних итогов. Повторите publish.ps1 -Pending.' }

$runId = ''
$verdict = 'NONE'
if (Test-Path -LiteralPath $runsRoot) {
    $fresh = @(Get-ChildItem -LiteralPath $runsRoot -Directory | Where-Object { (-not $importRun -or $_.Name -eq $importRun) -and -not $known.ContainsKey($_.Name) -and $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name | Select-Object -Last 1)
    if ($fresh.Count -gt 0) {
        $runId = $fresh[0].Name
        $verdictFile = Join-Path $fresh[0].FullName 'verdict.json'
        if (Test-Path -LiteralPath $verdictFile) {
            $verdictData = [System.IO.File]::ReadAllText($verdictFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $verdict = [string]$verdictData.verdict
        }
    }
}
$record = [ordered]@{
    time     = $started.ToString('yyyy-MM-dd HH:mm:ss')
    finished = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    runId    = $runId
    verdict  = $verdict
    mode     = $mode
    commit   = $commit
    exitCode = $exitCode
    log      = $logFile
}
[System.IO.File]::WriteAllText((Join-Path $nightlyDir 'last.json'), (ConvertTo-Json -InputObject $record), $utf8Bom)
[System.IO.File]::AppendAllText((Join-Path $nightlyDir 'history.txt'), ("{0}`t{1}`t{2}`t{3}`r`n" -f $record.time, $verdict, $runId, $exitCode), $utf8Bom)
$modeText = $mode
if ($commit) { $modeText += (' · ' + $commit) }
Write-Host ("Ночной прогон: {4}, вердикт {0}, прогон {1}, код {2}. Вывод - {3}" -f $verdict, $runId, $exitCode, $logFile, $modeText)
# Код 2 у обычного run.ps1 означает жёлтый вердикт. У импорта дополнительно сверяем итог его прогона.
if ($exitCode -eq 2 -and (-not $gitRan -or $verdict -eq 'YELLOW')) { $nightOutcome = 'warning' }
elseif ($exitCode -eq 0) {
    $nightOutcome = if ($importFailed -or $verdict -eq 'YELLOW') { 'warning' } else { 'completed' }
}
exit $exitCode
} catch {
    $exitCode = 1
    throw
} finally {
    if ($nightOutcome -eq 'warning') { Write-OperationEvent $nightOperation 'warn' @{status='warning';exitCode=$exitCode} }
    if ($nightOutcome -eq 'failed') { Write-OperationEvent $nightOperation 'fail' @{status='failed';exitCode=$exitCode} }
    $fields = @{status=$nightOutcome;exitCode=$exitCode}
    if ($runId) {
        $fields['run'] = $runId
        if ($cfg['RunProgressToGit']) { $fields['artifacts'] = @("live/$runId.txt") }
    }
    Write-OperationEvent $nightOperation 'finish' $fields
}
