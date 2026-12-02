#requires -Version 5.1
# ** Хлебников С.Ю. 20261123 Два прохода общей локальной папки: сеть отдельно от Конфигуратора.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Sync','Work')][string]$Mode,
      [Parameter(Mandatory)][string]$Config, [switch]$Watch)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. "$PSScriptRoot\github.ps1"
. "$PSScriptRoot\delivery-parcel.ps1"
. "$PSScriptRoot\delivery-designer.ps1"
$settings = Import-PowerShellDataFile -LiteralPath $Config
$spool = [IO.Path]::GetFullPath($settings.Spool)
[void][IO.Directory]::CreateDirectory($spool)

# Профили Work и Sync раздельные. Журнал общий, сеть и файл токена доступны только Sync.
$journalEnabled = $false
if (($settings['PublishOperations'] -or $settings['RunProgressToGit']) -and $settings['RunFilesRepo']) {
    try {
        . (Join-Path $PSScriptRoot 'operations.ps1')
        $journalEnabled = $true
    } catch { Write-Warning 'Модуль журнала операций недоступен. Проверьте комплект исполнителя.' }
}

function Start-WorkerJournal([string]$Name, [string]$Title) {
    if ($journalEnabled) {
        $op = Start-GateOperation $settings $Config $Name -LocalOnly:($Mode -eq 'Work')
        Write-OperationEvent $op 'step' @{title=$Title}
        return $op
    }
}

function Complete-WorkerJournal($Operation, [string]$Status) {
    if ($Operation) {
        if ($Status -eq 'failed') { Write-OperationEvent $Operation 'fail' @{status='failed'} }
        Write-OperationEvent $Operation 'finish' @{status=$Status}
    }
}

function Resume-WorkerJournalSender {
    # Один общий отправитель; после аварии он досылает и уже начатую операцию без новых строк.
    try {
        $root = Get-OperationRoot $settings
        if (-not [IO.Directory]::Exists($root)) { return }
        $route = Get-OperationRoute $settings
        $lockFile = Join-Path $root ((Get-OperationSenderStem $route) + '.lock')
        try { $probe = [IO.File]::Open($lockFile,'OpenOrCreate','ReadWrite','None') }
        catch [IO.IOException] { return }
        $probe.Dispose()
        foreach ($dir in [IO.Directory]::EnumerateDirectories($root)) {
            $routeFile = Join-Path $dir 'route.txt'
            if (-not [IO.File]::Exists($routeFile) -or [IO.File]::ReadAllText($routeFile) -cne $route) { continue }
            if (-not [IO.File]::Exists((Join-Path $dir 'finished.sent'))) {
                Start-OperationSender $settings $Config
                return
            }
        }
    } catch { Write-Warning 'Проверка очереди журнала не удалась. Проверьте DeployDir и права учётной записи обмена.' }
}

function Read-WorkerSecret([string]$Path) {
    try { $secure = ConvertTo-SecureString ([IO.File]::ReadAllText($Path)) }
    catch { throw "Не удалось прочитать файл секрета $Path. Проверьте путь и сохраните секрет под учётной записью Windows, которая запускает исполнителя." }
    try { return [Net.NetworkCredential]::new('',$secure).Password }
    finally { $secure.Dispose() }
}

function Sync-WorkerQueue($Gh, $Operation) {
    $transferOperation = $Operation
    $transferStatus = 'failed'
    try {
    Assert-ParcelRepo $Gh
    $queue = Read-ParcelQueue $Gh
    foreach ($path in @($queue.Files.Keys | Sort-Object)) {
        if ($path -cnotmatch '^jobs/([a-f0-9]{64})/job\.json$') { continue }
        $key = $Matches[1]
        if ($queue.Files.ContainsKey("jobs/$key/result.json")) { continue }
        $dir = Join-Path $spool $key
        $ready = Join-Path $dir 'job.json'
        $problem = Join-Path $dir 'problem.json'
        $done = Join-Path $dir 'result.json'
        if (-not $transferOperation -and (-not [IO.File]::Exists($ready) -or [IO.File]::Exists($done) -or
                ([IO.File]::Exists($problem) -and -not $queue.Files.ContainsKey("jobs/$key/problem.json")))) {
            $transferOperation = Start-WorkerJournal 'delivery-sync' 'Обмен заданиями поставки'
        }
        $job = Get-ParcelJson $Gh $queue $path
        if ((Get-ParcelId $job) -cne $key) { throw 'Идентификатор задания не совпал с манифестом' }
        [void][IO.Directory]::CreateDirectory($dir)
        if (-not [IO.File]::Exists($ready)) {
            if ($transferOperation) { Write-OperationEvent $transferOperation 'step' @{title='Получение файлов задания'} }
            [IO.File]::WriteAllBytes((Join-Path $dir 'job.bin'),(Read-ParcelPayload $Gh $queue "jobs/$key/job.bin" $job.input))
            [IO.File]::WriteAllText("$ready.tmp",($job | ConvertTo-Json -Compress))
            [IO.File]::Move("$ready.tmp",$ready)
        }
        if ([IO.File]::Exists($problem) -and -not $queue.Files.ContainsKey("jobs/$key/problem.json")) {
            $notice = @{version=1; job=$key; input=$job.input; note="Исполнитель остановил задание. Откройте на стенде Spool\$key\problem.json и журнал попытки в WorkRoot."}
            Publish-Parcel $Gh $queue $key problem $notice @()
            $queue = Read-ParcelQueue $Gh
        }
        if ([IO.File]::Exists($done)) {
            if ($transferOperation) { Write-OperationEvent $transferOperation 'step' @{title='Отправка результата задания'} }
            $result = [IO.File]::ReadAllText($done) | ConvertFrom-Json
            if ($result.job -cne $key -or $result.input -cne $job.input) { throw 'Локальный ответ от другого задания' }
            $payload = [IO.File]::ReadAllBytes((Join-Path $dir 'result.bin'))
            if ((Get-ParcelHash $payload) -cne $result.output) { throw 'Повреждён локальный результат' }
            Publish-Parcel $Gh $queue $key result $result $payload
            $queue = Read-ParcelQueue $Gh
        }
    }
    $transferStatus = 'completed'
    } finally {
        if (-not $Operation) { Complete-WorkerJournal $transferOperation $transferStatus }
    }
}

function Invoke-WorkerJob($Profile,$Job,[string]$Key,[string]$Dir,$Operation) {
    if ((Get-ParcelId $Job) -cne $Key) { throw 'Изменился манифест задания' }
    $file = Join-Path $Dir 'job.bin'
    $inputBytes = [IO.File]::ReadAllBytes($file)
    if ((Get-ParcelHash $inputBytes) -cne $Job.input) { throw "Контрольная сумма $file не совпала с job.json. Сверьте оригинал с файлом задания в очереди." }
    if ($Operation) { Write-OperationEvent $Operation 'step' @{title='Проверка конфигурации';step=2;total=4} }
    $actualConfig = Get-WorkerMetadata $Profile
    if ($actualConfig -cne $Job.config) { throw ("Для задания нужна конфигурация «{0}», на стенде «{1}». Сверьте GateProfile и версию выделенной тестовой копии." -f $Job.config, $actualConfig) }
    $attempt = Join-Path $Profile.WorkRoot ([Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($attempt)
    $type = $Job.operation.Split('-')[1]
    $tree = Join-Path $attempt 'tree'
    $binary = Join-Path $attempt ("object.$type")
    $archive = Join-Path $attempt 'tree.zip'
    if ($Operation) { Write-OperationEvent $Operation 'step' @{title='Обработка задания Конфигуратором';step=3;total=4} }
    if ($Job.operation.StartsWith('expand-')) {
        [IO.File]::WriteAllBytes($binary,$inputBytes)
        if ($type -eq 'cfe') { Invoke-WorkerExtension $Profile expand $binary $tree $attempt }
        else {
            [void][IO.Directory]::CreateDirectory($tree)
            Invoke-WorkerDesigner $Profile @('/DumpExternalDataProcessorOrReportToFiles',('"{0}\dump.xml"' -f $tree),('"{0}"' -f $binary)) (Join-Path $attempt 'dump.log')
        }
        New-ParcelArchive $tree $archive
        $output = $archive
    }
    else {
        [IO.File]::WriteAllBytes($archive,$inputBytes)
        Expand-ParcelArchive $archive $tree
        if ($type -eq 'cfe') { Invoke-WorkerExtension $Profile build $tree $binary $attempt }
        else {
            $roots = @([IO.Directory]::GetFiles($tree,'*.xml'))
            if ($roots.Count -ne 1) { throw "Для сборки обработки нужен один корневой XML. Найдено $($roots.Count) в $tree. Проверьте состав выгрузки." }
            Invoke-WorkerDesigner $Profile @('/LoadExternalDataProcessorOrReportFromFiles',('"{0}"' -f $roots[0]),('"{0}"' -f $binary)) (Join-Path $attempt 'build.log')
        }
        $output = $binary
    }
    if ($Operation) { Write-OperationEvent $Operation 'step' @{title='Сохранение результата';step=4;total=4} }
    $payload = [IO.File]::ReadAllBytes($output)
    if (-not $payload.Length) { throw '1С вернула пустой файл' }
    $result = [ordered]@{version=1; job=$Key; input=$Job.input; status='ok'; output=(Get-ParcelHash $payload)}
    [IO.File]::WriteAllBytes((Join-Path $Dir 'result.bin'),$payload)
    $done = Join-Path $Dir 'result.json'
    [IO.File]::WriteAllText("$done.tmp",($result | ConvertTo-Json -Compress))
    [IO.File]::Move("$done.tmp",$done)
}

$workerKind = 'delivery-' + $Mode.ToLowerInvariant()
$startupOperation = Start-WorkerJournal $workerKind 'Подготовка исполнителя поставки'
$startupStatus = 'failed'
try {
if ($Mode -eq 'Sync') {
    $gh = New-GhContext $settings.Repo (Read-WorkerSecret $settings.TokenFile)
    if ($settings.ContainsKey('GitCache')) {
        . "$PSScriptRoot\delivery-git.ps1"
        Initialize-WorkerGit $gh $settings
    }
    $guardDir = $spool
}
else {
    $db = Import-PowerShellDataFile -LiteralPath $settings.GateProfile
    if ($settings.Server -ine $db.Server -or $settings.Base -ine $db.Base -or $db.Base -eq $db.ProdBase -or
        ($db.Server.Split(':')[0] -notin @($env:COMPUTERNAME,'localhost','127.0.0.1')) -or
        $db.ForbiddenBases -contains $db.Base -or $db.Server -notmatch '^[\w.-]+(:\d+)?$' -or
        $db.Base -notmatch '^[\w]+$' -or $db.Base -notmatch 'temp|test|copy|tmp|dev|sandbox|stand|тест|копи|стенд|песочниц') {
        throw 'Цель исполнителя не совпала с разрешённой серверной тестовой базой. Сверьте Server и Base в профиле исполнителя и GateProfile. Выберите выделенную тестовую копию на этом компьютере.'
    }
    $passFile = Join-Path (Split-Path -Parent $settings.GateProfile) $db.AdminPassFile
    $profile = @{Server=$db.Server; Base=$db.Base; Designer=(Join-Path $db.V8Bin '1cv8.exe'); User=$db.AdminUser
        Password=(Read-WorkerSecret $passFile); WorkRoot=[IO.Path]::GetFullPath($settings.WorkRoot)}
    if (($profile.Password + $profile.User) -match '["\r\n]' -or $profile.Password.EndsWith('\')) { throw 'Параметр входа нельзя безопасно передать Конфигуратору' }
    $guardDir = $profile.WorkRoot
    [void][IO.Directory]::CreateDirectory($guardDir)
}
$guardFile = Join-Path $guardDir ("delivery-$Mode.lock")
try { $guard = [IO.File]::Open($guardFile,'OpenOrCreate','ReadWrite','None') }
catch { throw ("Не удалось открыть {0} для режима {1}. Проверьте, запущен ли второй исполнитель в этом режиме, и права на папку. {2}" -f $guardFile, $Mode, $_.Exception.Message) }
try {
    $nextSenderCheck = [datetime]::MinValue
    do {
        if ($Mode -eq 'Work' -and $startupOperation) {
            Complete-WorkerJournal $startupOperation 'completed'
            $startupOperation = $null
        }
        if ($Mode -eq 'Sync') {
            # Work мог начать офлайн-задание после предыдущего прохода Sync.
            if ($journalEnabled -and -not $startupOperation -and [datetime]::UtcNow -ge $nextSenderCheck) {
                $nextSenderCheck = [datetime]::UtcNow.AddSeconds(30)
                Resume-WorkerJournalSender
            }
            Sync-WorkerQueue $gh $startupOperation
        }
        else {
            foreach ($dir in @(Get-ChildItem -LiteralPath $spool -Directory | Where-Object Name -cmatch '^[a-f0-9]{64}$')) {
                $ready = Join-Path $dir.FullName 'job.json'
                if ([IO.File]::Exists($ready) -and -not [IO.File]::Exists((Join-Path $dir.FullName 'result.json'))) {
                    $problem = Join-Path $dir.FullName 'problem.json'
                    if ([IO.File]::Exists($problem)) { continue }
                    $jobOperation = Start-WorkerJournal 'delivery-work' 'Проверка задания поставки'
                    $jobStatus = 'failed'
                    try {
                        Invoke-WorkerJob $profile ([IO.File]::ReadAllText($ready) | ConvertFrom-Json) $dir.Name $dir.FullName $jobOperation
                        $jobStatus = 'completed'
                    }
                    catch {
                        $reason = $_.Exception.Message
                        if ($profile.Password) { $reason = $reason.Replace($profile.Password, '***') }
                        [IO.File]::WriteAllText("$problem.tmp",(@{error=$reason} | ConvertTo-Json))
                        [IO.File]::Move("$problem.tmp",$problem)
                        throw ("Задание {0} остановлено. Откройте {1}. {2}" -f $dir.Name, $problem, $reason)
                    } finally {
                        Complete-WorkerJournal $jobOperation $jobStatus
                    }
                }
            }
        }
        if ($startupOperation) {
            Complete-WorkerJournal $startupOperation 'completed'
            $startupOperation = $null
        }
        if ($Watch) { Start-Sleep -Seconds 15 }
    } while ($Watch)
} finally { $guard.Dispose() }
$startupStatus = 'completed'
} finally {
    Complete-WorkerJournal $startupOperation $startupStatus
}
# ** Хлебников С.Ю. 20261123 конец
