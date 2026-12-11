#requires -Version 5.1
<#
.SYNOPSIS
    Обновление рабочей базы расширениями из тестовой.

.DESCRIPTION
    .\deploy.ps1
        Показать итог последнего прогона гейта и что из этого следует, сравнить расширения тестовой
        и рабочей базы и предложить обновить: все изменённые или выбранные.

    .\deploy.ps1 -StatusOnly
        Только показать итог гейта и сравнение, ничего не обновлять.

    .\deploy.ps1 -Resume
        Продолжить последний выпуск этой базы с подтверждённой стадии по его deploy.json и проверенному прогону.

    .\deploy.ps1 -Rollback
        Выбрать выпуск, посмотреть состав отката и вернуть перечисленные объекты.
        После отката можно подтянуть те же объекты в тестовую базу.

    .\deploy.ps1 -PullExtensions / -PullProcessings
        Положить в inbox расширения (внешние обработки) рабочей базы, которые отличаются от temp.

    .\deploy.ps1 -ProdPreCheck
        Проверка рабочей базы перед обновлением: «Выполнить после обновления» в режиме precheck - то же, что кнопка
        «Проверка перед обновлением (только чтение)» в её форме. Что изменит загрузка комплекта и каких настроек
        не хватает. Рабочую только читает: ни блокировок, ни записи.

    .\deploy.ps1 -ComCheck
        Диагностика внешнего соединения (COM) с temp: что PowerShell видит у объектов 1С и каким способом читаются
        расширения конфигурации (версии, хеш-суммы). Только чтение, рабочую не трогает. Журнал - deploy\comcheck.

    .\deploy.ps1 -Prepare / -ApplyPrepared / -CancelPrepared
        Обновление в два приёма. -Prepare: резервные копии, взять из temp и загрузить новые версии расширений
        в конфигурацию рабочей базы - без обновления конфигурации БД, без блокировок и без завершения сеансов
        (пользователи работают на прежних версиях). -ApplyPrepared: сеансы, блокировки, обновление конфигурации
        БД, внешние обработки, проверки, отчёт. -CancelPrepared: вернуть расширения рабочей к применённым версиям.

    .\deploy.ps1 -GitExport / -GitImport
        Репозиторий расширений (ExtensionsRepo, раздел 5.23): выгрузить temp в git - ветка temp/<время> и pull
        request, включая первую выгрузку. Загрузить из git - проверка правок temp и обычный
        прогон гейта с тем, что изменилось в main. Рабочую базу не трогает.

    .\deploy.ps1 -CloseBase / -OpenBase [-LocksBase Prod|Temp]
        Закрыть базу для пользователей: предупредить (блокировка начала сеансов с времени через CloseWarnMinutes,
        10 минут), в это время запретить регламентные задания и завершить оставшиеся сеансы; конфигуратор - по
        вопросу. Блокировки остаются, пока базу не откроют: -OpenBase снимает только то, что поставило закрытие
        (deploy\close\closed-<база>.json). Только с человеком у экрана.

    Внешние обработки и отчёты справочника «Дополнительные отчёты и обработки» сравниваются так же:
    изменённые и новые в temp можно обновить вместе с расширениями или отдельно («Обновить только
    внешние обработки»: без блокировок рабочей базы, без обновления конфигурации БД). Записывает их
    «Выполнить после обновления» в режиме regepf; прежняя версия сохраняется до записи - это откат.

    .\deploy.ps1 -Delivery [-DeliveryUnattended] [-DeliveryId <номер>]
        Приёмка поставок подрядчика (раздел 5.26): файлы .cfe, .epf, .erf или папка комплекта из «Входящих» -
        реестр (оригинал, SHA-256), разбор в технической базе, объединение с main, pull request и CI, слияние
        проверенного SHA, загрузка в temp под блокировкой и прогон гейта. Рабочую базу не трогает.

    .\deploy.ps1 -NoDump
        Ничего не делает: сравнение теперь по хеш-суммам через внешнее соединение, без выгрузки.
        Ключ оставлен, чтобы старые ярлыки не ломались.

    Порядок обновления: проверка открытого конфигуратора и сеансов рабочей базы (как в гейте), блокировка
    регламентных заданий на время обновления, резервные копии расширений, загрузка новых версий
    из тестовой базы, обновление конфигурации БД, лёгкий прогон без записи в базу (канареечный вход,
    проверка применимости, самопроверка только на чтение), отчёт об изменениях в базу знаний.

.NOTES
    Версия 00000000.000000.
    На деле ещё не выполнялся.
#>
[CmdletBinding()]
param(
    [string]$Config = '',
    [switch]$StatusOnly,
    [switch]$NoDump,
    # Откат рабочей базы к состоянию до одного из прошлых обновлений.
    [switch]$Rollback,
    [switch]$Resume,
    # Обновление в два приёма: подготовить (резервные копии и загрузка новых версий в конфигурацию рабочей без
    # обновления конфигурации БД - пользователи работают), обновить подготовленным, отменить подготовку.
    [switch]$Prepare,
    [switch]$ApplyPrepared,
    [switch]$CancelPrepared,
    # Взять из рабочей в inbox расширения или внешние обработки, которые отличаются от temp.
    [switch]$PullExtensions,
    [switch]$PullProcessings,
    # Показать состояние баз (блокировка начала сеансов, её даты и сообщение, блокировка регламентных, сеансы) и выйти.
    [switch]$BaseState,
    # Поставить или снять руками блокировку начала сеансов и блокировку регламентных заданий базы LocksBase
    # (Temp - тестовая, Prod - рабочая). Только с человеком: каждое изменение - его выбором, на рабочей - с подтверждением.
    [switch]$ManualLocks,
    # ** Хлебников С.Ю. 20261120 Закрыть базу LocksBase для пользователей (предупредить, через CloseWarnMinutes - запрет
    # входа и регламентных, завершить сеансы) и открыть её снова: снять то, что поставило закрытие.
    [switch]$CloseBase,
    [switch]$OpenBase,
    [ValidateSet('Temp', 'Prod')]
    [string]$LocksBase = 'Prod',
    # Сравнить temp и рабочую и показать разницу: расширения (по выгрузкам в файлы) или внешние обработки. Только чтение.
    [switch]$CompareExtensions,
    [switch]$CompareProcessings,
    # Проверка рабочей перед обновлением («Выполнить после обновления», режим precheck). Рабочую только читает.
    [switch]$ProdPreCheck,
    # Диагностика внешнего соединения (COM) с temp: каким способом читаются расширения. Только чтение, только temp.
    [switch]$ComCheck,
    # Снимок temp для прогона гейта (run.ps1 в конце проверок): хеш-суммы расширений и внешних обработок - в файл
    # JSON. По нему обновление рабочей сверяет, что в temp то, что проверял прогон. Только чтение, только temp.
    [string]$SnapshotTemp = '',
    # Репозиторий расширений (ExtensionsRepo): выгрузить temp в git или загрузить из git в temp. Рабочую не трогает.
    [switch]$GitExport,
    [switch]$GitImport,
    # Цель, которую оператор выбрал в главном меню run.ps1.
    [hashtable]$GitImportMenuTarget,
    # Снимок внешних обработок рабочей в ветку prod репозитория расширений (ExtensionsProdBranch). Рабочую только читает.
    [switch]$GitProd,
    # Типовая конфигурация temp - в репозиторий TypicalRepo (только для чтения агентами), если её версия изменилась.
    # Делается и в конце -GitExport.
    [switch]$GitTypical,
    # С -GitImport: без человека (ночной прогон): правки temp - веткой и pull request, temp не трогается;
    # правок нет и main ушёл вперёд - прогон гейта с ним без вопросов (-OnNotGreen Keep).
    [switch]$GitUnattended,
    # С -GitImport: грузить только этот коммит main (полный SHA); main уже другой - не грузить.
    [string]$GitCommit = '',
    # ** Хлебников С.Ю. 20261211 Передать -FullUnitTests, -FullCheckConfig и -UnitTestWorkers в дочерний run.ps1 (например, из ночного прогона).
    [switch]$FullUnitTests,
    [switch]$FullCheckConfig,
    [int]$UnitTestWorkers = 0,
    # Приёмка поставок подрядчика (раздел 5.26): «Входящие» -> разбор в технической базе -> объединение с git ->
    # pull request и CI -> загрузка проверенного SHA в temp -> гейт. DeliveryUnattended - без человека: решения
    # ждут, остальное идёт само. DeliveryId - только эта поставка.
    [switch]$Delivery,
    [switch]$DeliveryUnattended,
    [string]$DeliveryId = '',
    # Автоматическое обновление типовой конфигурации информационной базы (тестовая и рабочая).
    [switch]$ErpUpdateTemp,
    [switch]$ErpUpdateProd,
    [string]$ErpUpdateKit = '',
    [switch]$ErpUpdateUnattended,
    # Папка канала интерфейса ci.exe: его задаёт сам ci.exe (или run.ps1 из ci.exe), руками не нужен.
    [string]$UiChannel = '',
    [Parameter(DontShow)][string]$ParentOperationId = '',
    [Parameter(DontShow)]$OperationContext = $null # ** Хлебников С.Ю. 20261124 Локальный журнал этого запуска.
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if ($UiChannel) {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    # Полосы Write-Progress PowerShell рисует прямо в консоли, поверх экрана ci.exe.
    $ProgressPreference = 'SilentlyContinue'
}

# До входа в подготовку у этого запуска нет собственных блокировок.
$script:ProdLockState = $null
$deployLink = $null
# ** Хлебников С.Ю. 20261120 Простой рабочей (#24): когда базу закрыли для пользователей и когда открыли снова.
$script:ProdClosedAt = $null
$script:ProdOpenedAt = $null
# Блокировка начала сеансов стояла до запуска (код тот же) и оставлена: после обновления база закрыта не нами.
$script:SessionLockKept = $false
$script:DeployReport = $null
$script:ShowDeployStages = $false
$script:DeployReportDeferred = $false
$script:DeployReportOutcome = ''
$script:DeployBranchOutcome = 'completed'
$script:DeploySessionsReport = 'этот запуск не ставил'
$script:DeployJobsReport = 'этот запуск не ставил'
$script:ActiveDeployMarker = ''

function Clear-ActiveDeployMarker {
    if ($script:ActiveDeployMarker -and (Test-Path -LiteralPath $script:ActiveDeployMarker)) {
        Remove-Item -LiteralPath $script:ActiveDeployMarker -Force -ErrorAction SilentlyContinue
    }
    $script:ActiveDeployMarker = ''
}

trap {
    $deployFault = $_
    $deployError = $_.Exception.Message
    if (Get-Variable MaskValues -Scope Script -ErrorAction SilentlyContinue) { $deployError = Get-MaskedLine $deployError }
    $errorOutcome = 'failed'
    if ($_.Exception -is [OperationCanceledException]) { $errorOutcome = 'cancelled' }
    $hasUiTrap = ($null -ne (Get-Command -Name 'Write-UiStyled' -CommandType Function -ErrorAction SilentlyContinue))
    if ($hasUiTrap) { Write-UiStyled -Text ("Остановлено: {0}" -f $deployError) -Color 'Red' -Style 'bad-bold' }
    else { Write-Host ''; Write-Host ("Остановлено: {0}" -f $deployError) -ForegroundColor Red }
    if ([string]$_.FullyQualifiedErrorId -ne [string]$_.Exception.Message -and $null -ne $_.InvocationInfo) {
        $posLine = "  {0}" -f ($_.InvocationInfo.PositionMessage -split "`r?`n")[0]
        if ($hasUiTrap) { Write-UiStyled -Text $posLine -Color 'DarkGray' } else { Write-Host $posLine -ForegroundColor DarkGray }
    }
    if ((Get-Variable -Name GateOperation -Scope Script -ErrorAction SilentlyContinue) -and $script:GateOperation) {
        # ** Хлебников С.Ю. 20261124 Фиксируем место сбоя без текста с путями, паролями и ответами оператора.
        $status = if ($_.Exception -is [OperationCanceledException]) { 'cancelled' } else { 'failed' }
        $script:GateOperation.FinalStatus = $status
        $fields = @{status=$status; category=[string]$_.CategoryInfo.Category}
        if ($_.InvocationInfo -and $_.InvocationInfo.ScriptName) {
            $fields.script = [IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
            $fields.line = $_.InvocationInfo.ScriptLineNumber
        }
        if ($status -eq 'failed') {
            if ([string]$deployFault.FullyQualifiedErrorId -eq $deployFault.Exception.Message) {
                Write-OperationEvent $script:GateOperation 'fail' $fields
            } else {
                Write-OperationEvent $script:GateOperation 'crash' $fields
            }
        } else { Write-OperationEvent $script:GateOperation 'result' $fields }
        # ** Хлебников С.Ю. 20261124 конец
    }
    if ($null -ne $script:ProdLockState) {
        try { Clear-ProdLocks } catch { Write-Host ("Блокировки снять не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Yellow }
    }
    if ($null -ne $script:DeployReport) {
        Add-GateOperationLine -Context $script:DeployReport -Text $deployError
        Complete-DeployReport $errorOutcome
    }
    if ($script:ShowDeployStages) { Close-DeployPipeline -Outcome $errorOutcome }
    Clear-ActiveDeployMarker
    exit 1
}

$Root = $PSScriptRoot
. (Join-Path $Root 'common.ps1')
. (Join-Path $Root 'meta-ib.ps1')
. (Join-Path $Root 'operation-report.ps1')
. (Join-Path $Root 'cluster-target.ps1')
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$TestBasePattern = 'temp|test|copy|tmp|dev|sandbox|stand|тест|копи|стенд|песочниц'
$SelfCheckLineRegex = New-Object System.Text.RegularExpressions.Regex('^\d\d:\d\d:\d\d \[(ОК|ОШИБКА|ВНИМАНИЕ|ПРОПУСК|ИНФО)\]\s*(.*)$')
$SelfCheckIndent = '                    '

#region Общие функции (Resolve-RootPath, Get-Setting, Write-RunLog, Get-PlainPassword, Get-MaskedLine — в common.ps1)

# Значения, которые в выводе и журнале заменяются звёздочками целиком (Get-MaskedLine): код разрешения входа.
$script:MaskValues = @()

function Complete-DeployReport {
    param([string]$Outcome)
    if ($null -eq $script:DeployReport) { return }
    if ($script:DeployReportDeferred) {
        Add-GateOperationLine -Context $script:DeployReport -Text ("Блокировка начала сеансов: {0}. Запрет регламентных заданий: {1}." -f $script:DeploySessionsReport, $script:DeployJobsReport)
        if ($null -ne $script:ProdClosedAt -and ($null -eq $script:ProdOpenedAt -or $script:DeploySessionsReport -eq 'снятие не подтверждено')) {
            Add-GateOperationLine -Context $script:DeployReport -Text ('Простой: вход закрыт в {0}, время открытия не подтверждено.' -f $script:ProdClosedAt)
        }
    }
    Complete-GateOperation -Context $script:DeployReport -Outcome $Outcome
}

function Set-DeployReportResult {
    # Выход до захвата deploy.lock завершает отчёт здесь. Под блокировками только запоминаем исход.
    param([string]$Outcome, [string]$Text = '', [switch]$Show)
    if ($Show) { Write-Host $Text }
    $script:DeployReportOutcome = $Outcome
    if ($script:GateOperation) {
        # Код возврата оставляем вызывающему. Ветви просмотра, отмены и частичного применения различаются в журнале.
        Write-OperationEvent $script:GateOperation 'result' @{status=$Outcome}
        if ($Outcome -eq 'cancelled') { $script:GateOperation.FinalStatus = 'cancelled' }
        elseif ($Outcome -in @('partial','blocked','conflict','pending','moved','rolled-back')) { $script:GateOperation.FinalStatus = 'warning' }
        elseif ($Outcome -in @('failed','nostart','noverdict')) { $script:GateOperation.FinalStatus = 'failed' }
    }
    if ($script:ShowDeployStages -and -not $script:DeployReportDeferred) { Close-DeployPipeline -Outcome $Outcome }
    if ($null -eq $script:DeployReport) { return }
    if ($Text) { Add-GateOperationLine -Context $script:DeployReport -Text $Text }
    if (-not $script:DeployReportDeferred) { Complete-DeployReport $Outcome }
}

function Write-Line {
    # Строка в консоль (в ci.exe с сохранением цвета) и в run.log.
    param([string]$Text, [string]$Color = 'Gray')
    $Text = Get-MaskedLine $Text
    Write-UiStyled -Text $Text -Color $Color
    Write-RunLog $Text
    # ** Хлебников С.Ю. 20261124 Итог операции, в том числе подготовки, без сырых команд и их аргументов.
    if ($script:GateOperation -and $Text -match '^\s*\[(WARN|FAIL)\]') {
        $level = $Matches[1].ToLowerInvariant()
        Write-OperationEvent $script:GateOperation $level @{level=$level}
    }
    if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text $Text }
}

function Write-SectionLine {
    # Заголовок раздела: в ci.exe с линией-разделителем, в run.log и отчёт - чистым текстом.
    param([string]$Title, [string]$Style = 'accent', [switch]$NoReport)
    $Title = Get-MaskedLine $Title
    Write-UiSection -Title $Title -Style $Style
    Write-RunLog $Title
    if (-not $NoReport -and $null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text $Title }
}

function Get-ConnectionArgs {
    # Строка соединения с базой кластера. Код разрешения входа - если в базе стоит блокировка сеансов.
    param([string]$BaseName, [string]$User, [string]$Password, [switch]$NoUnlockCode)
    $list = New-Object System.Collections.Generic.List[string]
    $list.Add(('/S"{0}\{1}"' -f $script:Server, $BaseName))
    if (-not $NoUnlockCode -and -not [string]::IsNullOrEmpty($script:UnlockCode)) { $list.Add(('/UC"{0}"' -f $script:UnlockCode)) }
    if (-not [string]::IsNullOrEmpty($User)) {
        $list.Add(('/N"{0}"' -f $User))
        if (-not [string]::IsNullOrEmpty($Password)) { $list.Add(('/P"{0}"' -f $Password)) }
    }
    return $list.ToArray()
}

function Invoke-V8 {
    # Запускает 1С и ждёт завершения не дольше таймаута. По таймауту процесс снимается.
    # NoResultLine - строку итога операции («готово за ...») напишет вызывающий: у него есть текст ошибки из лога 1С.
    param([string]$Exe, [string[]]$Arguments, [int]$TimeoutSec, [string]$Title = '', [switch]$NoResultLine)
    $argLine = $Arguments -join ' '
    Write-RunLog ("> {0} {1}" -f (Split-Path -Leaf $Exe), (Get-MaskedLine $argLine))
    if ($Title) {
        Write-Host ("  ...  {0}: начато в {1}, жду не дольше {2} мин" -f $Title, (Get-Date -Format 'HH:mm:ss'), [int]($TimeoutSec / 60)) -ForegroundColor DarkGray
    }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Test-UiStop
    $process = Start-Process -FilePath $Exe -ArgumentList $argLine -PassThru
    Register-UiProcess $process
    $null = $process.Handle
    # Строка хода (ui.ps1): полоса по прогнозу из статистики (stats.ps1) или бегающий блок.
    $finished = Wait-UiProcess -Process $process -Watch $watch -TimeoutSec $TimeoutSec -Title $Title -Expected (Get-StatPlan $Title)
    $exitCode = $null
    if ($finished) { $process.WaitForExit(); $exitCode = $process.ExitCode }
    else { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
    $watch.Stop()
    $seconds = [int]$watch.Elapsed.TotalSeconds
    Write-RunLog ("  код={0} таймаут={1} секунд={2}" -f $exitCode, (-not $finished), $seconds)
    if ($Title) {
        $statStatus = 'FAIL'
        if (-not $finished) { $statStatus = 'TIMEOUT' } elseif ($exitCode -eq 0) { $statStatus = 'OK' }
        Add-StatFact -Title $Title -Seconds $watch.Elapsed.TotalSeconds -Status $statStatus
        if (-not $NoResultLine) {
            $problem = ''
            if (-not $finished) { $problem = 'не уложилось в {0} мин, процесс снят' -f [int]($TimeoutSec / 60) }
            elseif ($exitCode -ne 0) { $problem = 'код {0}' -f $exitCode }
            $resultStatus = 'FAIL'
            if ($statStatus -eq 'OK') { $resultStatus = 'OK' }
            Write-UiOperationResult -Title $Title -Status $resultStatus -Seconds $seconds -Problem $problem
        }
    }
    return [pscustomobject]@{ ExitCode = $exitCode; TimedOut = (-not $finished); Seconds = $seconds }
}

function Read-V8Log {
    # Лог 1С бывает и в UTF-8, и в cp1251: определяем по содержимому.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -eq 0) { return @() }
    $text = $null
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $text = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    else {
        try { $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($bytes) }
        catch { $text = [System.Text.Encoding]::GetEncoding(1251).GetString($bytes) }
    }
    return @($text -split "`r?`n")
}

function Test-DesignerBusy {
    # Пакетный конфигуратор не подключился: конфигурация базы открыта в другом конфигураторе.
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($null -eq $line) { continue }
        # ** Хлебников С.Ю. 20261123 Распознавать блокировку независимо от регистра, переносов и формулировки журнала 1С.
        if ($line -match '(?i)уже\s+работает\s+конфигуратор|уже\s+открыта\s+конфигуратором|ошибка\s+блокировки\s+информационной\s+базы\s+для\s+конфигурирования') { return $true }
        # ** Хлебников С.Ю. 20261123 конец
    }
    return $false
}

function Resolve-DesignerBusy {
    # Конфигуратор базы открыт в другом сеансе - дальше идти нельзя, пока он открыт. Спрашиваем: закрыть отсюда
    # (только конфигураторы этой базы, имя - целиком) или ждать, пока закроют сами (опрос раз в 3 секунды).
    # Отмена - прогон завершается с записью «отменено пользователем». Без человека - $false (как раньше: ошибка шага).
    param([string]$BaseName, [string]$Title)
    if (-not (Test-UiCanAsk)) { return $false }
    $link = Connect-ClusterAgent
    $designers = @(Get-BaseSessions $link $BaseName | Where-Object { -not $_.IsError -and $_.IsDesigner })
    Write-Line ("  {0}: открыт конфигуратор {1} - дальше нельзя, пока он открыт" -f $Title, $BaseName) 'Yellow'
    foreach ($entry in $designers) { Write-Line ('    ' + $entry.Text) 'Yellow' }
    $answer = Read-UiChoice -Header ("Открыт конфигуратор {0}: «{1}» не может идти дальше. Закрой его сам - скрипт увидит и продолжит, или:" -f $BaseName, $Title) `
        -Keys @('1', '2') -Labels @('Закрыть отсюда (сеанс прерывается, несохранённые правки в нём пропадут)', 'Отмена (прогон завершится)') -CancelKey '2' -Poll {
        $now = @(Get-BaseSessions $link $BaseName)
        if (@($now | Where-Object { $_.IsError }).Count -eq 0 -and @($now | Where-Object { $_.IsDesigner }).Count -eq 0) { return 'closed' }
        return ''
    }
    if ($answer -eq '2') {
        Write-RunLog ("Отменено пользователем: открыт конфигуратор {0} ({1})" -f $BaseName, $Title)
        throw [OperationCanceledException]::new(("отменено пользователем: открыт конфигуратор {0}, «{1}» не выполнено" -f $BaseName, $Title))
    }
    if ($answer -eq '1') {
        foreach ($line in @(Stop-BaseSessions -Link $link -BaseName $BaseName -Designers)) { Write-Line ('  ' + $line) }
        for ($wait = 0; $wait -lt 10; $wait++) {
            Wait-UiDelay -Seconds 3
            if (@(Get-BaseSessions $link $BaseName | Where-Object { -not $_.IsError -and $_.IsDesigner }).Count -eq 0) { break }
        }
    }
    # ** Хлебников С.Ю. 20261123 Не объявлять сеанс закрытым, пока агент кластера не подтвердил освобождение.
    $remaining = @(Get-BaseSessions $link $BaseName)
    if (@($remaining | Where-Object { $_.IsError -or $_.IsDesigner }).Count -gt 0) {
        Write-Line ("  конфигуратор {0} всё ещё открыт или сеансы не удалось проверить; повторять выгрузку нельзя" -f $BaseName) 'Red'
        return $false
    }
    Write-Line ("  конфигуратор {0} закрыт, повторяю: {1}" -f $BaseName, $Title) 'Green'
    Write-RunLog ("Конфигуратор {0} закрыт ({1}), повтор: {2}" -f $BaseName, $answer, $Title)
    return $true
    # ** Хлебников С.Ю. 20261123 конец
}

function Invoke-V8Group {
    # Параллельный запуск нескольких процессов 1cv8/1cv8c с общей полосой хода, таймаутом и мгновенной остановкой по q.
    param([hashtable[]]$Tasks, [string]$ProgressTitle = '')
    Test-UiStop
    $plan = 0.0
    $maxTimeout = 60
    foreach ($task in @($Tasks)) {
        $p = [double](Get-StatPlan ([string]$task.Title))
        if ($p -gt $plan) { $plan = $p }
        if ([int]$task.TimeoutSec -gt $maxTimeout) { $maxTimeout = [int]$task.TimeoutSec }
        $argLine = @($task.Arguments) -join ' '
        Write-RunLog ("> {0} {1}" -f (Split-Path -Leaf ([string]$task.Exe)), (Get-MaskedLine $argLine))
        if ($task.Title) {
            Write-Host ("  ...  {0}: начато в {1}, жду не дольше {2} мин" -f $task.Title, (Get-Date -Format 'HH:mm:ss'), [int]([int]$task.TimeoutSec / 60)) -ForegroundColor DarkGray
        }
    }
    if (-not $ProgressTitle -and @($Tasks).Count -gt 0) { $ProgressTitle = [string]$Tasks[0].Title }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $slots = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($task in @($Tasks)) {
            $argLine = @($task.Arguments) -join ' '
            $proc = Start-Process -FilePath ([string]$task.Exe) -ArgumentList $argLine -PassThru
            Register-UiProcess $proc
            $null = $proc.Handle
            $slots.Add([pscustomobject]@{
                Title = [string]$task.Title; TimeoutSec = [int]$task.TimeoutSec
                Process = $proc; Done = $false; TimedOut = $false; ExitCode = $null; Seconds = 0; RawSeconds = 0.0
            })
        }
        while ($true) {
            Test-UiStop
            $allDone = $true
            $nowElapsed = $watch.Elapsed.TotalSeconds
            foreach ($slot in $slots) {
                if ($slot.Done) { continue }
                if ($slot.Process.HasExited) {
                    $slot.Process.WaitForExit()
                    $slot.ExitCode = $slot.Process.ExitCode
                    $slot.RawSeconds = $nowElapsed
                    $slot.Seconds = [int]$nowElapsed
                    $slot.Done = $true
                }
                elseif ($nowElapsed -ge $slot.TimeoutSec) {
                    $slot.TimedOut = $true
                    $slot.RawSeconds = $nowElapsed
                    $slot.Seconds = [int]$nowElapsed
                    try { Stop-Process -Id $slot.Process.Id -Force -ErrorAction Stop } catch { }
                    $slot.Done = $true
                }
                else { $allDone = $false }
            }
            if ($allDone) { Test-UiStop; break }
            Write-UiProgress -Title $ProgressTitle -Elapsed $nowElapsed -Expected $plan
            Start-Sleep -Milliseconds 250
        }
        Complete-UiProgress
    }
    finally {
        Complete-UiProgress
        foreach ($slot in $slots) {
            if ($null -ne $slot.Process) {
                if (-not $slot.Process.HasExited) {
                    try { Stop-Process -Id $slot.Process.Id -Force -ErrorAction Stop } catch { }
                }
                $null = $UiStopState.Children.Remove($slot.Process)
            }
        }
    }
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($slot in $slots) {
        Write-RunLog ("  [{0}] код={1} таймаут={2} секунд={3}" -f $slot.Title, $slot.ExitCode, $slot.TimedOut, $slot.Seconds)
        if ($slot.Title) {
            $statStatus = 'FAIL'
            if ($slot.TimedOut) { $statStatus = 'TIMEOUT' } elseif ($slot.ExitCode -eq 0) { $statStatus = 'OK' }
            Add-StatFact -Title $slot.Title -Seconds $slot.RawSeconds -Status $statStatus
        }
        $results.Add([pscustomobject]@{ ExitCode = $slot.ExitCode; TimedOut = $slot.TimedOut; Seconds = $slot.Seconds })
    }
    return $results.ToArray()
}

function Complete-DesignerCall {
    param([string]$BaseName, [string]$LogName, [string]$LogPath, [int]$TimeoutSec, [string]$Title, $V8Result)
    $lines = @(Read-V8Log $LogPath)
    if ($null -ne $script:DeployReport -and $V8Result.ExitCode -ne 0 -and $lines.Count -gt 0) {
        Add-GateOperationLine -Context $script:DeployReport -Text ("{0}, код {1}:`n{2}" -f $LogName, $V8Result.ExitCode, ($lines -join "`n"))
    }
    if ($Title) {
        $problem = ''
        if ($V8Result.TimedOut) { $problem = "Конфигуратор $BaseName превысил лимит $TimeoutSec с. Процесс остановлен. Проверь последнюю запись в $LogPath." }
        elseif ($V8Result.ExitCode -ne 0) {
            $detail = (@($lines | Where-Object { $_ }) | Select-Object -First 3) -join ' '
            if (-not $detail) { $detail = 'Конфигуратор не записал причину. Проверь журнал регистрации базы за время шага.' }
            $problem = Get-MaskedLine ("Конфигуратор {0} завершился с кодом {1}. {2} Журнал шага: {3}" -f $BaseName, $V8Result.ExitCode, $detail, $LogPath)
        }
        $resultStatus = 'OK'
        if ($problem) { $resultStatus = 'FAIL' }
        Write-UiOperationResult -Title $Title -Status $resultStatus -Seconds $V8Result.Seconds -Problem $problem
    }
    return [pscustomobject]@{
        ExitCode = $V8Result.ExitCode
        TimedOut = $V8Result.TimedOut
        Seconds  = $V8Result.Seconds
        Log      = $LogPath
        Lines    = $lines
        Text     = (($lines | Where-Object { $_ }) -join ' ')
    }
}

function New-DesignerInvocation {
    param([string]$BaseName, [string[]]$Command, [string]$LogName)
    $user = $script:TempUser
    $password = $script:TempPassword
    if ($BaseName -ieq $script:ProdBase) { $user = $script:ProdUser; $password = $script:ProdPassword }
    $logPath = Join-Path $script:RunDir $LogName
    $argList = @('DESIGNER') + @(Get-ConnectionArgs -BaseName $BaseName -User $user -Password $password) +
        @('/DisableStartupDialogs', '/DisableStartupMessages') + $Command + @('/Out', ('"{0}"' -f $logPath))
    return [pscustomobject]@{ User = $user; Password = $password; LogPath = $logPath; ArgList = $argList }
}

function Invoke-Designer {
    # Пакетный конфигуратор указанной базы. Лог - в папке запуска. База открыта в другом конфигураторе -
    # вопрос (Resolve-DesignerBusy) и повтор той же команды.
    param([string]$BaseName, [string[]]$Command, [string]$LogName, [int]$TimeoutSec, [string]$Title = '')
    $inv = New-DesignerInvocation -BaseName $BaseName -Command $Command -LogName $LogName
    while ($true) {
        if ($null -ne $deployLink -and $BaseName -ieq $script:ProdBase -and $Command[0] -in @('/LoadCfg', '/LoadConfigFromFiles', '/DeleteCfg', '/UpdateCfg', '/UpdateDBCfg')) {
            $null = Get-BaseInfo $deployLink $BaseName $inv.User $inv.Password
            Close-DeployWorkerConnection $deployLink $BaseName
        }
        $v8Res = Invoke-V8 -Exe $script:V8 -Arguments $inv.ArgList -TimeoutSec $TimeoutSec -Title $Title -NoResultLine
        $out = Complete-DesignerCall -BaseName $BaseName -LogName $LogName -LogPath $inv.LogPath -TimeoutSec $TimeoutSec -Title $Title -V8Result $v8Res
        if ($out.ExitCode -eq 0 -or $out.TimedOut -or -not (Test-DesignerBusy $out.Lines)) { return $out }
        if (-not (Resolve-DesignerBusy -BaseName $BaseName -Title (Get-NonEmptyTitle $Title $LogName))) { return $out }
    }
}

function Invoke-DesignerPair {
    # Одновременный запуск двух конфигураторов на разных базах (например, erp_base || erp_temp).
    param([hashtable]$Left, [hashtable]$Right, [string]$ProgressTitle = '')
    $specs = @($Left, $Right)
    $tasks = New-Object System.Collections.Generic.List[hashtable]
    $invs = New-Object System.Collections.Generic.List[object]
    foreach ($sp in $specs) {
        $inv = New-DesignerInvocation -BaseName $sp.BaseName -Command $sp.Command -LogName $sp.LogName
        if ($null -ne $deployLink -and $sp.BaseName -ieq $script:ProdBase -and $sp.Command[0] -in @('/LoadCfg', '/LoadConfigFromFiles', '/DeleteCfg', '/UpdateCfg', '/UpdateDBCfg')) {
            $null = Get-BaseInfo $deployLink $sp.BaseName $inv.User $inv.Password
            Close-DeployWorkerConnection $deployLink $sp.BaseName
        }
        $invs.Add($inv)
        $tasks.Add(@{ Exe = $script:V8; Arguments = $inv.ArgList; TimeoutSec = [int]$sp.TimeoutSec; Title = [string]$sp.Title })
    }
    if (-not $ProgressTitle) { $ProgressTitle = [string]$Left.Title }
    $v8Results = @(Invoke-V8Group -Tasks $tasks.ToArray() -ProgressTitle $ProgressTitle)
    $outputs = New-Object System.Collections.Generic.List[object]
    for ($idx = 0; $idx -lt 2; $idx++) {
        $sp = $specs[$idx]
        $inv = $invs[$idx]
        $res = Complete-DesignerCall -BaseName $sp.BaseName -LogName $sp.LogName -LogPath $inv.LogPath -TimeoutSec ([int]$sp.TimeoutSec) -Title ([string]$sp.Title) -V8Result $v8Results[$idx]
        if ($res.ExitCode -ne 0 -and -not $res.TimedOut -and (Test-DesignerBusy $res.Lines)) {
            if (Resolve-DesignerBusy -BaseName $sp.BaseName -Title (Get-NonEmptyTitle $sp.Title $sp.LogName)) {
                $res = Invoke-Designer -BaseName $sp.BaseName -Command $sp.Command -LogName $sp.LogName -TimeoutSec ([int]$sp.TimeoutSec) -Title ([string]$sp.Title)
            }
        }
        $outputs.Add($res)
    }
    return $outputs.ToArray()
}

function Get-NonEmptyTitle {
    param([string]$Title, [string]$Fallback)
    if ($Title) { return $Title }
    return $Fallback
}

function Read-KeyValueFile {
    param([string]$Path)
    $table = @{}
    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path)) { return $table }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) } catch { return $table }
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        $position = $clean.IndexOf('=')
        if ($position -le 0) { continue }
        $table[$clean.Substring(0, $position).Trim()] = $clean.Substring($position + 1)
    }
    return $table
}

function Set-ConfigSetting {
    # Значение настройки в config.psd1 - только в её строке, комментарии остаются; нет строки - добавляется
    # перед «}». Перед первой правкой - копия config.psd1.bak; не читается после правки - прежний файл обратно.
    param([string]$Path, [string]$Key, [string]$Literal)
    $text = [System.IO.File]::ReadAllText($Path)
    # Шаблон - в одинарных кавычках: в двойных PowerShell принял бы $(...) за вставку выражения и выполнил бы его.
    $valuePattern = '(?:''(?:[^'']|'''')*''|\$(?:true|false)|-?\d+|@\([^()\r\n]*\))'
    $found = [regex]::Matches($text, '(?m)^(?<lead>[ \t]*' + [regex]::Escape($Key) + '[ \t]*=[ \t]*)' + $valuePattern)
    if ($found.Count -gt 1) { throw "в config.psd1 настройка $Key встречается $($found.Count) раза: поправь файл руками" }
    if ($found.Count -eq 1) {
        $match = $found[0]
        $text = $text.Substring(0, $match.Index) + $match.Groups['lead'].Value + $Literal + $text.Substring($match.Index + $match.Length)
    }
    else {
        $end = $text.LastIndexOf('}')
        if ($end -lt 0) { throw 'config.psd1: не нашёл закрывающую скобку' }
        $text = $text.Substring(0, $end).TrimEnd() + "`r`n`r`n    $Key = $Literal`r`n" + $text.Substring($end)
    }
    if (-not (Test-Path -LiteralPath ($Path + '.bak'))) { Copy-Item -LiteralPath $Path -Destination ($Path + '.bak') }
    $previous = [System.IO.File]::ReadAllBytes($Path)
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($true)))
    try { $null = Import-PowerShellDataFile -LiteralPath $Path }
    catch {
        [System.IO.File]::WriteAllBytes($Path, $previous)
        throw ("после правки config.psd1 не читается, вернул прежний: {0}" -f $_.Exception.Message)
    }
}

function ConvertTo-Html {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

#endregion

#region Агент сервера 1С: сеансы и свойства базы

# Get-SessionAppName, Format-ClusterSession — в common.ps1.

function Connect-ClusterAgent {
    $link = [pscustomobject]@{
        Connector       = $null
        Agent           = $null
        Server          = $script:Server
        AliasBinding    = $cfg['ClusterAliasBinding']
        Clusters        = @()
        Errors          = @()
        ClusterUser     = [string](Get-Setting $cfg 'ClusterAdmin' '')
        ClusterPassword = [string](Get-PlainPassword ([string](Get-Setting $cfg 'ClusterAdminPassFile' '')))
    }
    if ($link.AliasBinding) { $link | Add-Member NoteProperty RacPath (Join-Path $binDir 'rac.exe') }
    $agentAddress = [string](Get-Setting $cfg 'ClusterAgent' '')
    if (-not $agentAddress) { $agentAddress = 'tcp://' + ($script:Server -split ':')[0] }
    try {
        $link.Connector = New-V8Connector
        $link.Agent = $link.Connector.ConnectAgent($agentAddress)
    }
    catch {
        $link.Errors = @(("не подключился к агенту сервера {0}: {1}" -f $agentAddress, $_.Exception.Message))
        return $link
    }
    $clusters = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($cluster in @($link.Agent.GetClusters())) {
        try { $link.Agent.Authenticate($cluster, $link.ClusterUser, $link.ClusterPassword); $clusters.Add($cluster) }
        catch { $errors.Add(("кластер {0}: не пустил ({1})" -f $cluster.HostName, $_.Exception.Message)) }
    }
    $link.Clusters = $clusters.ToArray()
    $link.Errors = $errors.ToArray()
    return $link
}

function Get-SessionTarget {
    param($Link, [string]$BaseName)
    if ($BaseName -ieq $script:ProdBase) { return (Resolve-ClusterBase $Link $BaseName $script:ProdUser $script:ProdPassword) }
    if ($BaseName -ieq $script:TempBase) { return (Resolve-ClusterBase $Link $BaseName $script:TempUser $script:TempPassword) }
    throw ("База {0} отсутствует в текущем профиле." -f $BaseName)
}

function Get-BaseSessions {
    # Сеансы базы по данным агента: имя базы сравнивается целиком.
    param($Link, [string]$BaseName, $Target = $null)
    $list = New-Object System.Collections.Generic.List[object]
    try {
        if ($null -eq $Target) { $Target = Get-SessionTarget $Link $BaseName }
        foreach ($session in @($Link.Agent.GetInfoBaseSessions($target.Cluster, $target.ShortBase))) {
            if ($null -eq $session) { continue }
            $userName = ''
            try { $userName = [string]$session.userName } catch { $userName = '' }
            $list.Add([pscustomobject]@{ Text = (Format-ClusterSession $session); User = $userName; IsDesigner = ([string]$session.AppID -eq 'Designer'); IsError = $false })
        }
    }
    catch { $list.Add([pscustomobject]@{ Text = $_.Exception.Message; User = ''; IsDesigner = $false; IsError = $true }) }
    return $list.ToArray()
}

function Stop-BaseSessions {
    # Завершает сеансы базы. Без -Designers конфигураторы не трогаются, с -Designers - только они.
    param($Link, [string]$BaseName, [switch]$Designers, $Target = $null)
    $lines = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Target) { $Target = Get-SessionTarget $Link $BaseName }
    foreach ($session in @($Link.Agent.GetInfoBaseSessions($target.Cluster, $target.ShortBase))) {
        if ($null -eq $session) { continue }
        $isDesigner = ([string]$session.AppID -eq 'Designer')
        if ([bool]$Designers -ne $isDesigner) { continue }
        $description = Format-ClusterSession $session
        Test-UiStop
        try { $Link.Agent.TerminateSession($target.Cluster, $session); $lines.Add(("{0} - команда завершения принята" -f $description)) }
        catch { $lines.Add(("{0} - не завершился: {1}" -f $description, $_.Exception.Message)) }
    }
    foreach ($line in $lines) { Write-RunLog ('Завершение сеансов: ' + $line) }
    return $lines.ToArray()
}

# ** Хлебников С.Ю. 20261124 Свои соединения с рабочим процессом закрываем до проверки монопольного доступа.
function Close-DeployWorkerConnection {
    param($Link, [string]$BaseName)
    if ($null -eq $Link -or -not $Link.PSObject.Properties['Targets'] -or -not $Link.Targets.ContainsKey($BaseName)) { return }
    $target = $Link.Targets[$BaseName]
    $Link.Targets.Remove($BaseName)
    foreach ($key in 'InfoBase', 'Process') {
        $value = $target.$key
        $target.$key = $null
        if ($null -ne $value -and [Runtime.InteropServices.Marshal]::IsComObject($value)) {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($value)
        }
    }
}

function Get-ProdSessionAddress {
    param($Link)
    $target = Get-SessionTarget $Link $script:ProdBase
    $address = [pscustomobject]@{ Cluster = $target.Cluster; ShortBase = $target.ShortBase }
    foreach ($owner in @($Link, $deployLink, $prepLink, $script:WarnLink)) { Close-DeployWorkerConnection $owner $script:ProdBase }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    return $address
}

function Stop-ProdSessionsForDeploy {
    param($Link)
    $address = Get-ProdSessionAddress $Link
    $lines = @(Stop-BaseSessions -Link $Link -BaseName $script:ProdBase -Target $address)
    $accepted = New-Object System.Collections.Generic.List[string]
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        Write-RunLog ('  ' + $line)
        if ($line -match 'команда завершения принята$') { $accepted.Add($line) }
        else { $problems.Add($line) }
    }
    if ($accepted.Count -gt 3 -and $problems.Count -eq 0) {
        $summary = "  Завершение сеансов: команда принята для {0}" -f $accepted.Count
        Write-UiStyled -Text $summary -Color 'Green'
        if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text $summary }
        Write-UiFold -Title ("Завершённые сеансы ({0})" -f $accepted.Count) -Summary 'команда завершения принята' -Lines $accepted.ToArray() -Style 'dim' -ConsoleLimit 0
    }
    else {
        foreach ($line in $accepted) { Write-Line ('  ' + $line) 'DarkGray' }
        foreach ($line in $problems) { Write-Line ('  ' + $line) 'Yellow' }
    }
    $script:AwaitProdSessions = $true
}

function Wait-DeploySessions {
    param($Link, [string]$BaseName, $Target, [int]$TimeoutSec = 60)
    $waiting = $false
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $nextReport = 0
        do {
            Test-UiStop
            $sessions = @(Get-BaseSessions $Link $BaseName -Target $Target)
            $errors = @($sessions | Where-Object IsError)
            if ($errors.Count) { throw ("Не удалось прочитать сеансы {0}: {1}" -f $BaseName, ($errors.Text -join '; ')) }
            if (-not $sessions.Count) { Write-Line ("  В {0} сеансов не осталось" -f $BaseName) 'Green'; return }
            if (-not $waiting) { $waiting = $true; Set-DeployPipelineWait -Kind sessions -Active $true }
            if ($clock.Elapsed.TotalSeconds -ge $nextReport) {
                Write-Line ("  Жду завершения сеансов {0}, осталось {1}" -f $BaseName, $sessions.Count) 'Yellow'
                $nextReport += 10
            }
            if ($clock.Elapsed.TotalSeconds -ge $TimeoutSec) { break }
            Start-Sleep -Milliseconds 500
        } while ($true)
        throw ("В {0} остались сеансы через {1} с: {2}" -f $BaseName, $TimeoutSec, ($sessions.Text -join '; '))
    } finally { if ($waiting) { Set-DeployPipelineWait -Kind sessions -Active $false } }
}
# ** Хлебников С.Ю. 20261124 конец

function Get-BaseInfo {
    param($Link, [string]$BaseName, [string]$User, [string]$Password)
    return (Get-CurrentClusterBase $Link $BaseName $User $Password)
}

function Read-BaseInfoAgain {
    param($Target, [string]$BaseName)
    return (Read-ClusterBaseAgain $Target $BaseName)
}

function Wait-ProdWarnLock {
    # Вариант «Предупредить пользователей» в вопросе о сеансах: блокировка начала сеансов стоит с будущего
    # времени, пользователи видят предупреждение, а deploy делает то, что рабочую не меняет (выгрузки,
    # резервные копии, взять из temp). Загрузке и обновлению БД нужна закрытая база: здесь дождаться начала
    # блокировки (или пока все выйдут сами), дать клиентам закрыться самим, оставшиеся сеансы завершить.
    # Раньше времени (все вышли или «не ждать») начало блокировки переносится на сейчас - иначе в базу можно
    # было бы войти посреди обновления.
    $lockAt = [datetime]$script:WarnLockAt
    $script:WarnLockAt = $null
    # Клиенты БСП проверяют блокировку раз в минуту: после её начала - минута с запасом, чтобы закрылись сами,
    # но не дольше самого предупреждения.
    $graceSec = [Math]::Min(70, [Math]::Max(3, [int]($deployWarnMinutes * 60)))
    $script:WarnLockStart = $lockAt
    $script:WarnDeadline = $lockAt.AddSeconds($graceSec)
    $script:WarnLink = Connect-ClusterAgent
    $script:WarnShown = ''
    Write-UiSection 'Закрытие рабочей базы:' 'warn'
    $header = "Пользователи {0} предупреждены: в {1} база закрывается, в {2} оставшиеся сеансы deploy завершит сам; все выйдут раньше - продолжит сразу. Или:" -f `
        $script:ProdBase, $lockAt.ToString('HH:mm'), $script:WarnDeadline.ToString('HH:mm:ss')
    Set-DeployPipelineWait -Kind sessions -Active $true
    try {
        $answer = Read-UiChoice -Header $header -Dock -Keys @('1', '2') -CancelKey '2' -Labels @(
            'Не ждать: закрыть базу и завершить сеансы сейчас',
            'Отмена: в рабочую ничего не загружать, блокировки снять') -Poll {
            $list = @(Get-BaseSessions $script:WarnLink $script:ProdBase)
            $late = ((Get-Date) -ge $script:WarnDeadline)
            if (@($list | Where-Object { $_.IsError }).Count -gt 0) { if ($late) { return 'time' }; return '' }
            $users = @($list | Where-Object { -not $_.IsDesigner })
            if ($users.Count -eq 0) { return 'empty' }
            if ($late) { return 'time' }
            $minutesLeft = [int][Math]::Ceiling(($script:WarnLockStart - (Get-Date)).TotalMinutes)
            $shown = "база закрыта, сеансов осталось: {0}" -f $users.Count
            if ($minutesLeft -gt 0) { $shown = "до закрытия {0} мин, сеансов: {1}" -f $minutesLeft, $users.Count }
            if ($shown -ne $script:WarnShown) { $script:WarnShown = $shown; Write-Host ('  ' + $shown) -ForegroundColor DarkGray }
            return ''
        }
    } finally { Set-DeployPipelineWait -Kind sessions -Active $false }
    if ($answer -eq '2') { throw [OperationCanceledException]::new(("обновление {0} отменено во время предупреждения пользователей: в рабочую ничего не загружено" -f $script:ProdBase)) }
    if ($answer -eq 'empty') { Write-Line ("  в {0} сеансов не осталось" -f $script:ProdBase) 'Green' }
    if ($answer -eq 'time') { Write-Line ("  {0}: завершаю оставшиеся сеансы" -f (Get-Date -Format 'HH:mm')) }
    if ($script:ProdLockState.Expected.Count) {
        $target = Get-BaseInfo -Link $script:WarnLink -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        $infoBase = Read-BaseInfoAgain $target $script:ProdBase
        if (-not (Test-GateSessionLock $script:ProdLockState $infoBase)) {
            throw 'блокировку начала сеансов изменили во время предупреждения пользователей'
        }
        if ((Get-Date) -lt $lockAt) {
            $until = [datetime]$script:WarnLockUntil
            $message = "Идёт обновление. Плановая длительность блокировки — {0} мин." -f $script:WarnDurationMinutes
            $script:DeploySessionsReport = 'снятие не подтверждено'
            try { Set-GateSessionLock $script:ProdLockState $target ((Get-Date).AddMinutes(-30)) $until $script:UnlockCode $message { param($t) Read-BaseInfoAgain $t $script:ProdBase } }
            finally { Save-ProdLockFile }
            Write-Line '  блокировка начала сеансов действует с этой минуты' 'Green'
            Write-RunLog 'Начало блокировки сеансов перенесено на сейчас'
            $script:ProdClosedAt = Get-Date
        }
        else { $script:ProdClosedAt = $lockAt }
        Set-DeployPipelineDowntime -Active $true -At $script:ProdClosedAt
    }
    Stop-ProdSessionsForDeploy $script:WarnLink
}

function Test-ProdPlainLogin {
    # ** Хлебников С.Ю. 20261120 Вход без кода разрешения (#2). «Проверил: блокировок нет» - это флажки в кластере;
    # здесь - сам вход, каким его увидит пользователь: тонкий клиент с «Канарейкой» без /UC. Только чтение.
    # Возвращает Status (OK, FAIL, WARN, SKIP) и Text. Исход обновления от него не зависит: расширения уже
    # обновлены (или откачены), не получился только вход.
    if ($script:SessionLockKept) {
        return [pscustomobject]@{ Status = 'SKIP'; Text = 'не проверял: блокировка начала сеансов стояла до обновления и оставлена, без кода в базу не войти' }
    }
    if ($plainLoginTimeoutSec -le 0) { return [pscustomobject]@{ Status = 'SKIP'; Text = 'не проверял: PlainLoginTimeoutSec = 0' } }
    if (-not (Test-Path -LiteralPath $canaryEpf)) { return [pscustomobject]@{ Status = 'WARN'; Text = "не проверял: нет обработки $canaryEpf" } }
    $plainFile = Join-Path $script:RunDir 'canary-plain.txt'
    try {
        # При ручном открытии базы папка журнала общая для нескольких запусков.
        if (Test-Path -LiteralPath $plainFile) { Remove-Item -LiteralPath $plainFile -ErrorAction Stop }
        $user = Get-GateCanaryProfiles $cfg -Deploy | Where-Object { -not $_.Optional } | Select-Object -First 1
        $client = Invoke-ProdClient -CanaryProfile $user -Epf $canaryEpf -Parameter ("canary;out={0};wait=3" -f $plainFile) -DoneFile $plainFile `
            -TimeoutSec $plainLoginTimeoutSec -Title 'Вход без кода разрешения' -NoUnlockCode
    }
    catch { return [pscustomobject]@{ Status = 'FAIL'; Text = ("клиент не запустился: {0}" -f $_.Exception.Message) } }
    if ($client.Done) {
        $lines = @(Get-Content -LiteralPath $plainFile -Encoding UTF8)
        $identityError = Test-GateCanaryIdentity $user $lines
        if ($identityError) { return [pscustomobject]@{ Status = 'FAIL'; Text = $identityError } }
        if ($lines -notcontains 'status=ok') { return [pscustomobject]@{ Status = 'FAIL'; Text = 'Канарейка не подтвердила успешный вход.' } }
        return [pscustomobject]@{ Status = 'OK'; Text = ("вошёл за {0} с {1}" -f $client.Seconds, $user.Label).Trim() }
    }
    # Не вошёл. Снятие блокировок - ещё раз (если прошлое не подтвердилось, оно повторится), и что в свойствах сейчас.
    Clear-ProdLocks
    $now = 'свойства базы прочитать не смог'
    try {
        $target = Get-BaseInfo -Link (Connect-ClusterAgent) -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        if ([bool](Read-BaseInfoAgain $target $script:ProdBase).SessionsDenied) { $now = 'в свойствах базы блокировка начала сеансов стоит' }
        else { $now = 'в свойствах базы блокировки начала сеансов нет' }
    }
    catch { $now = ('свойства базы прочитать не смог: ' + $_.Exception.Message) }
    return [pscustomobject]@{ Status = 'FAIL'; Text = ("за {0} с не вошёл; {1}. Войди в {2} обычным ярлыком; не пускает - консоль кластера, свойства базы: снять «Блокировка начала сеансов включена»" -f $client.Seconds, $now, $script:ProdBase) }
}

function Get-ProdDowntimeText {
    # Сколько рабочая была закрыта для пользователей этим запуском: от начала блокировки сеансов до её снятия.
    if ($null -eq $script:ProdClosedAt -or $null -eq $script:ProdOpenedAt) { return '' }
    $span = [datetime]$script:ProdOpenedAt - [datetime]$script:ProdClosedAt
    if ($span.TotalSeconds -lt 0) { $span = [timespan]::Zero }
    return ("Простой {0}: {1} мин {2:00} с (вход закрыт в {3}, открыт в {4})" -f $script:ProdBase, [int][Math]::Floor($span.TotalMinutes), $span.Seconds,
        ([datetime]$script:ProdClosedAt).ToString('HH:mm:ss'), ([datetime]$script:ProdOpenedAt).ToString('HH:mm:ss'))
}

function Clear-ProdLocks {
    $state = $script:ProdLockState
    if ($null -eq $state -or (-not $state.Expected.Count -and -not $state.JobsSet)) {
        Complete-DeployPipelineStep -Id unlock -Status skipped
        return
    }
    Start-DeployPipelineStep -Id unlock
    for ($try = 1; $try -le 2; $try++) {
        try {
            $target = Get-BaseInfo -Link (Connect-ClusterAgent) -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
            $lockWarnings = @()
            $released = & {
                [CmdletBinding()] param()
                Restore-GateLocks $state $target $true { param($t) Read-BaseInfoAgain $t $script:ProdBase }
            } -WarningVariable lockWarnings
            foreach ($warning in $lockWarnings) {
                if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ([string]$warning) }
            }
            if (([string]$released).Contains('начала сеансов') -and $lockWarnings.Count -eq 0) { $script:DeploySessionsReport = 'снята, проверено' }
            if (([string]$released).Contains('регламентных заданий')) { $script:DeployJobsReport = 'снят, проверено' }
            if ($released) { Write-Line ("Снял с {0}: {1}." -f $script:ProdBase, $released) 'Green' }
            # ** Хлебников С.Ю. 20261120 Простой (#24): считается, только если базу закрывал этот запуск и он же открыл.
            if ($released -and ([string]$released).Contains('начала сеансов') -and $null -ne $script:ProdClosedAt -and $null -eq $script:ProdOpenedAt) {
                $script:ProdOpenedAt = Get-Date
                Set-DeployPipelineDowntime -Active $false -At $script:ProdOpenedAt
                $downtime = Get-ProdDowntimeText
                Write-Line ('  ' + $downtime)
                Write-RunLog $downtime
            }
            Save-ProdLockFile
            Complete-DeployPipelineStep -Id unlock -Status $(if ($state.Expected.Count -or $state.JobsSet -or $lockWarnings.Count) { 'failed' } else { 'done' })
            return
        }
        catch {
            if ($try -lt 2 -and ($state.Expected.Count -or $state.JobsSet)) { Start-Sleep -Seconds 5; continue }
            Write-Line ("НЕ СНЯЛ или не подтвердил снятие блокировок {0}: {1}. Проверь свойства базы в консоли кластера." -f $script:ProdBase, $_.Exception.Message) 'Red'
        }
        break
    }
    Save-ProdLockFile
    Complete-DeployPipelineStep -Id unlock -Status failed
}

# ** Хлебников С.Ю. 20261120 Блокировки этого запуска - в файле locks.json папки запуска (#29): что стояло до запуска
# (Before), что поставил он сам в том виде, в каком вернул кластер (Expected), ставил ли запрет регламентных (JobsSet),
# метка в сообщении. Снял всё - файла нет. Процесс погиб - по файлу при следующем запуске снимается только своё.
function ConvertTo-LockJson {
    # Настройки запрета сеансов -> для JSON: даты - строкой с точным временем ('o'), чтобы прочитать их назад без потерь.
    param($Settings)
    if ($null -eq $Settings) { return $null }
    $out = [ordered]@{}
    foreach ($key in @($Settings.Keys)) {
        $value = $Settings[$key]
        if ($value -is [datetime]) { $value = $value.ToString('o') }
        $out[$key] = $value
    }
    return $out
}

function ConvertFrom-LockJson {
    # Назад в hashtable для Test-GateSessionSettings / Restore-GateLocks.
    param($Settings)
    if ($null -eq $Settings) { return $null }
    $out = @{}
    foreach ($prop in $Settings.PSObject.Properties) {
        $value = $prop.Value
        if (($prop.Name -eq 'DeniedFrom' -or $prop.Name -eq 'DeniedTo') -and $null -ne $value -and [string]$value) {
            $value = [datetime]::Parse([string]$value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        }
        elseif ($prop.Name -eq 'SessionsDenied') { $value = [bool]$value }
        elseif ($prop.Name -eq 'DeniedFrom' -or $prop.Name -eq 'DeniedTo') { $value = $null }
        $out[$prop.Name] = $value
    }
    return $out
}

function Save-ProdLockFile {
    $lockFile = Join-Path $script:RunDir 'locks.json'
    $state = $script:ProdLockState
    try {
        if ($null -eq $state -or (-not $state.Expected.Count -and -not $state.JobsSet)) {
            if (Test-Path -LiteralPath $lockFile) { Remove-Item -LiteralPath $lockFile -Force }
            return
        }
        $processStart = ''
        try { $processStart = (Get-Process -Id $PID).StartTime.ToString('yyyy-MM-ddTHH:mm:ss') } catch { $processStart = '' }
        # Цель - кластер и ИБ (как в журнале обновления): то же имя базы на другом кластере - не наша.
        $identity = ''
        if ($null -ne $deployTarget) { $identity = [string]$deployTarget.Identity }
        $record = [ordered]@{
            base = $script:ProdBase; target = $identity; pid = $PID; processStart = $processStart; marker = $state.Marker; jobsSet = [bool]$state.JobsSet
            before = (ConvertTo-LockJson $state.Before); expected = @(foreach ($one in $state.Expected) { ConvertTo-LockJson $one })
        }
        Save-DeployJournalFile -Path $lockFile -Record $record
    }
    catch { Write-RunLog ('locks.json не записался: ' + $_.Exception.Message) }
}

function Resolve-InterruptedLocks {
    # locks.json запусков, чей процесс уже не живёт: что из блокировок рабочей до сих пор их, и - по вопросу - снять
    # только своё (Restore-GateLocks возвращает запрет сеансов к параметрам до запуска). Чужое и изменённое не трогается.
    # Возвращает, у скольких запусков нашлись свои блокировки (снятые или оставленные).
    # ReadOnly (-StatusOnly: без deploy.lock) - только показать, ничего не снимать.
    param([switch]$ReadOnly)
    if (-not (Test-Path -LiteralPath $deployRoot)) { return 0 }
    $found = 0
    foreach ($dir in @(Get-ChildItem -LiteralPath $deployRoot -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name)) {
        $lockFile = Join-Path $dir.FullName 'locks.json'
        if (-not (Test-Path -LiteralPath $lockFile)) { continue }
        if ($dir.FullName -eq $script:RunDir) { continue }
        $record = $null
        try { $record = (Get-Content -LiteralPath $lockFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { continue }
        if ([string](Get-JsonValue $record 'base' '') -ne $script:ProdBase) { continue }
        $lockPid = [int](Get-JsonValue $record 'pid' 0)
        if ($lockPid -gt 0) {
            $alive = Get-Process -Id $lockPid -ErrorAction SilentlyContinue
            if ($null -ne $alive) {
                $startText = ''
                try { $startText = $alive.StartTime.ToString('yyyy-MM-ddTHH:mm:ss') } catch { $startText = '' }
                if (-not $startText -or $startText -eq [string](Get-JsonValue $record 'processStart' '')) { throw ("обновление {0} {1} ещё идёт (процесс {2}): дождись его конца" -f $script:ProdBase, $dir.Name, $lockPid) }
            }
        }
        $state = New-GateLockState
        $state.Marker = [string](Get-JsonValue $record 'marker' '')
        $state.JobsSet = [bool](Get-JsonValue $record 'jobsSet' $false)
        $state.Before = ConvertFrom-LockJson (Get-JsonValue $record 'before' $null)
        $state.Expected = @(foreach ($one in @(Get-JsonValue $record 'expected' @())) { ConvertFrom-LockJson $one })
        $target = Get-BaseInfo -Link (Connect-ClusterAgent) -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        $savedTarget = [string](Get-JsonValue $record 'target' '')
        if (-not $savedTarget -or $savedTarget -cne [string]$target.Identity) {
            # Сверять нечего: другая цель или цель не записана. Файл остаётся - он про ту базу, где ставились блокировки.
            Write-Line ("  locks.json прерванного обновления {0}: кластер или ИБ не совпадает с текущим профилем {1}\{2} - не сверяю и не снимаю. Блокировки той базы - консоль кластера." -f $dir.Name, $script:Server, $script:ProdBase) 'Yellow'
            Write-RunLog ("locks.json {0}: цель «{1}» не совпала с текущей" -f $dir.Name, $savedTarget)
            continue
        }
        $now = Read-BaseInfoAgain $target $script:ProdBase
        $own = New-Object System.Collections.Generic.List[string]
        $foreign = New-Object System.Collections.Generic.List[string]
        if ($state.Expected.Count) {
            if ($null -ne $state.Before -and (Test-GateSessionLock $state $now)) { $own.Add('блокировка начала сеансов (поставил прерванный запуск; вернётся к параметрам до него)') }
            else {
                $state.Expected = @()
                if ([bool]$now.SessionsDenied) { $foreign.Add('блокировка начала сеансов стоит, но не та, что ставил прерванный запуск - не трогаю') }
            }
        }
        if ($state.JobsSet) {
            if ([bool]$now.ScheduledJobsDenied) { $own.Add('запрет регламентных заданий (ставил прерванный запуск; владельца у флага нет - если его с тех пор поставил кто-то другой, ответь «нет»)') }
            else { $state.JobsSet = $false }
        }
        Write-RunLog ("Блокировки прерванного обновления {0}: своих {1}, чужих {2}" -f $dir.Name, $own.Count, $foreign.Count)
        if ($own.Count -eq 0) {
            foreach ($line in $foreign) { Write-Line ('  ' + $line) 'Yellow' }
            Write-Line ("  блокировок прерванного обновления {0} на {1} нет" -f $dir.Name, $script:ProdBase) 'Green'
            if (-not $ReadOnly) { Remove-Item -LiteralPath $lockFile -Force }
            continue
        }
        Show-UiTitle -Text ("Прерванное обновление {0} оставило на {1} блокировки" -f $dir.Name, $script:ProdBase) -Kind 'bad' -More (@($own.ToArray()) + @($foreign.ToArray()))
        if ($ReadOnly) { Write-Line '  только просмотр: не снимаю. Снять - обычным запуском обновления рабочей.' 'Yellow'; continue }
        $found++
        if (-not (Test-UiCanAsk)) { Write-Line '  не снимаю: спросить некого. Снять - консоль кластера или deploy в меню гейта.' 'Yellow'; continue }
        $release = Confirm-Ui -Question ("Снять блокировки {0}, оставленные прерванным обновлением {1}: {2}?" -f $script:ProdBase, $dir.Name, ($own -join '; ')) -Yes 'Да, снять' -No 'Нет, оставить' -DefaultNo
        if ($release -ne $true) { Write-Line '  оставил как есть. Снять потом - этим же вопросом при следующем запуске или в консоли кластера.' 'Yellow'; continue }
        $released = Restore-GateLocks $state $target $true { param($t) Read-BaseInfoAgain $t $script:ProdBase }
        if ($released) { Write-Line ("Снял с {0}: {1} (оставило прерванное обновление {2})." -f $script:ProdBase, $released, $dir.Name) 'Green' }
        Write-RunLog ("Сняты блокировки прерванного обновления {0}: {1}" -f $dir.Name, $released)
        Remove-Item -LiteralPath $lockFile -Force
    }
    return $found
}
# ** Хлебников С.Ю. 20261120 конец

#endregion

#region Настройки

$configPath = $Config
if ([string]::IsNullOrWhiteSpace($configPath)) { $configPath = Join-Path $Root 'config.psd1' }
if (-not (Test-Path -LiteralPath $configPath)) { throw "Нет файла настроек: $configPath" }
# Дочерние запуски run.ps1 (принять в эталон, прогон после отката) - с тем же профилем, полным путём (#12).
$childConfig = @{}
if ($Config) { $childConfig['Config'] = (Resolve-Path -LiteralPath $configPath).Path }

function Read-DeployConfig {
    # config.psd1 и настройки площадки (config.site.psd1 из поставки) - так же, как в run.ps1: ключа нет в config.psd1
    # или он там пустой (@() или '') - берётся из config.site.psd1.
    $read = Import-PowerShellDataFile -LiteralPath $configPath
    $sitePath = Join-Path $Root 'config.site.psd1'
    if (Test-Path -LiteralPath $sitePath) {
        $site = Import-PowerShellDataFile -LiteralPath $sitePath
        foreach ($siteKey in @($site.Keys)) {
            # ** Хлебников С.Ю. 20261203 Установленный профиль может содержать прежнюю таблицу условий. Сохраняем условия обеих сторон.
            if ($siteKey -eq 'DeployActionTargets' -and $read[$siteKey] -is [hashtable]) {
                foreach ($id in $site[$siteKey].Keys) {
                    if ($read[$siteKey].ContainsKey($id)) {
                        $read[$siteKey][$id] = @($site[$siteKey][$id]) + @($read[$siteKey][$id])
                    } else { $read[$siteKey][$id] = $site[$siteKey][$id] }
                }
                continue
            }
            # ** Хлебников С.Ю. 20261203 конец
            $ownEmpty = $false
            if ($read.ContainsKey($siteKey)) {
                $own = $read[$siteKey]
                $ownEmpty = ($null -eq $own) -or (($own -is [array]) -and @($own).Count -eq 0) -or (($own -is [string]) -and $own -eq '')
            }
            if (-not $read.ContainsKey($siteKey) -or $ownEmpty) { $read[$siteKey] = $site[$siteKey] }
        }
    }
    # ** Хлебников С.Ю. 20261124 Управляемое окно площадки распространяется и на установленные ранее профили.
    if ((Test-Path -LiteralPath $sitePath) -and $site['DeployWindowFromSite']) {
        foreach ($key in 'DeployDeniedFrom','DeployDeniedTo') {
            if ($site[$key] -isnot [int] -or $site[$key] -lt 0 -or $site[$key] -gt 23) { throw ("Неверная граница окна площадки: {0}" -f $key) }
            $read[$key] = $site[$key]
        }
        # ** Хлебников С.Ю. 20261124 Равные границы отключают запрет и в управляемом профиле площадки.
    }
    # ** Хлебников С.Ю. 20261124 конец
    return $read
}

# ** Хлебников С.Ю. 20261124 Возврат из диалога до начала записи сохраняет подготовленный комплект.
function Write-DeployCancellation {
    param([string]$Stage)
    if ($script:GateOperation) {
        $script:GateOperation.FinalStatus = 'cancelled'
        Write-OperationEvent $script:GateOperation 'result' @{status='cancelled'; stage=$Stage}
    }
    Set-DeployReportResult 'cancelled' -Show -Text 'Оператор отменил обновление до записи.'
}
# ** Хлебников С.Ю. 20261124 конец

if ($PSBoundParameters.ContainsKey('GitImportMenuTarget')) {
    $fromMenu = $MyInvocation.ScriptName -eq (Join-Path $Root 'run.ps1')
    # После открытия журнала операций deploy.ps1 повторно вызывает себя с теми же параметрами.
    $fromOperation = $OperationContext -and $MyInvocation.ScriptName -eq $PSCommandPath
    if (-not $GitImport -or $GitUnattended -or -not ($fromMenu -or $fromOperation)) {
        throw 'Выбор загрузки из Git передаёт только интерактивное главное меню.'
    }
}
if ($Resume) {
    $otherModes = @($PSBoundParameters.Keys | Where-Object { $_ -notin @('Config','Resume','UiChannel','OperationContext','ParentOperationId') -and
        $_ -notin [System.Management.Automation.Cmdlet]::CommonParameters })
    if ($otherModes.Count) { throw 'Продолжение обновления запускается отдельным ключом -Resume.' }
}
$cfg = Read-DeployConfig
# ** Хлебников С.Ю. 20261124 Один журнал на вызов из меню, CMD или планировщика. Код возврата сохраняется.
. (Join-Path $Root 'operations.ps1')
$script:GateOperation = $OperationContext
if ($script:GateOperation) { $childConfig['ParentOperationId'] = [IO.Path]::GetFileName($script:GateOperation.Dir) }
if (-not $OperationContext) {
    $kind = 'Deploy'
    foreach ($flag in 'Prepare','ApplyPrepared','CancelPrepared','Resume','Rollback','StatusOnly','CompareExtensions','CompareProcessings','BaseState','ProdPreCheck','ComCheck','ManualLocks','CloseBase','OpenBase','PullExtensions','PullProcessings','GitExport','GitImport','GitProd','GitTypical','Delivery','ErpUpdateTemp','ErpUpdateProd','SnapshotTemp') {
        if ($PSBoundParameters[$flag]) { $kind = $flag; break }
    }
    if ($kind -in @('Deploy', 'Prepare', 'ApplyPrepared', 'Resume', 'Rollback', 'GitImport', 'GitExport', 'Delivery', 'ErpUpdateTemp', 'ErpUpdateProd')) {
        try {
            $markerDir = Resolve-RootPath ([string](Get-Setting $cfg 'DeployDir' 'deploy'))
            $null = [IO.Directory]::CreateDirectory($markerDir)
            $script:ActiveDeployMarker = Join-Path $markerDir ('active-run.{0}.pid' -f $PID)
            $markerProc = Get-Process -Id $PID
            [System.IO.File]::WriteAllText($script:ActiveDeployMarker, ('{0}|{1}|{2}|{3}' -f $kind, (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID, $markerProc.StartTime.ToString('o')), $Utf8Bom)
        } catch { $script:ActiveDeployMarker = '' }
    }
    $operation = Start-GateOperation $cfg $configPath $kind $ParentOperationId
    if ($operation) {
        $code = 1
        try {
            $LASTEXITCODE = 0
            & $PSCommandPath @PSBoundParameters -OperationContext $operation
            $code = $LASTEXITCODE
        } finally {
            Clear-ActiveDeployMarker
            # ** Хлебников С.Ю. 20261124 Вложенный запуск мог записать результат до возврата управления в меню.
            $status = $operation.FinalStatus
            if (-not $status) { $status = if ($code -eq 0) { 'completed' } else { 'failed' } }
            if ($code -ne 0 -and $status -ne 'cancelled') {
                $status = if ($GitImport -and $code -eq 2) { 'warning' } else { 'failed' }
            }
            # ** Хлебников С.Ю. 20261124 конец
            # После записи deploy.json старый контракт возвращает ошибку частично завершённого выпуска.
            if ($status -eq 'failed' -and $code -eq 0 -and -not $SnapshotTemp) { $code = 1 }
            Write-OperationEvent $operation 'finish' @{status=$status;exitCode=$code}
        }
        exit $code
    }
}
# ** Хлебников С.Ю. 20261124 конец

. (Join-Path $Root 'ui.ps1')
. (Join-Path $Root 'deploy-pipeline.ps1')
Initialize-Ui -Channel $UiChannel
:GateUiWork do {
$UiStopState.Boundary = $true
Test-UiStop
Write-OperationEvent $script:GateOperation 'step' @{stage='prepare';title='Подготовка операции'}

# Выбираем тот же вход, что разбор ключей ниже. Снимок состава для run.ps1 — внутренний шаг его прогона.
if (-not $SnapshotTemp) {
    $reportModes = [ordered]@{
        'base-state' = $BaseState; 'manual-locks' = $ManualLocks; 'close-base' = $CloseBase; 'open-base' = $OpenBase
        'com-check' = $ComCheck; 'prod-precheck' = $ProdPreCheck
        'compare-extensions' = $CompareExtensions; 'compare-processings' = $CompareProcessings
        'pull-extensions' = $PullExtensions; 'pull-processings' = $PullProcessings; 'delivery' = $Delivery
        'erp-update-temp' = $ErpUpdateTemp; 'erp-update-prod' = $ErpUpdateProd
        'git-typical' = $GitTypical; 'git-prod' = $GitProd; 'git-export' = $GitExport; 'git-import' = $GitImport
        'cancel-prepared' = $CancelPrepared; 'rollback' = $Rollback; 'prepare' = $Prepare
        'apply-prepared' = $ApplyPrepared; 'resume-deploy' = $Resume; 'status' = $StatusOnly; 'deploy' = $true
    }
    foreach ($key in $reportModes.Keys) {
        if ($reportModes[$key]) {
            $reportConfig = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($configPath)
            if ($key -in @('deploy','prepare','apply-prepared','cancel-prepared','rollback','resume-deploy')) {
                Initialize-DeployPipeline
                $script:ShowDeployStages = $true
                $discovery = @(
                    @{ id='profile'; title='Настройки и окружение' }
                    @{ id='target'; title='Проверка цели и предыдущих обновлений' }
                    if ($Rollback) { @{ id='release-history'; title='Выпуск и его резервные копии' } }
                    elseif (-not $CancelPrepared) {
                        @{ id='verdict'; title='Проверенный прогон гейта' }
                        @{ id='compare-extensions'; title='Сравнение расширений' }
                        @{ id='export-processings-temp'; title='Выгрузка обработок тестовой базы'; historyTitle=("Выгрузить обработки {0}" -f $cfg['Base']) }
                        @{ id='export-processings-prod'; title='Выгрузка обработок рабочей базы'; historyTitle=("Выгрузить обработки {0}" -f $cfg['ProdBase']) }
                        @{ id='compare-processings'; title='Сравнение внешних обработок' }
                        @{ id='selection'; title='Выбор состава обновления' }
                    }
                    if (-not $CancelPrepared) { @{ id='preflight'; title='Проверка выбранного состава и окна обновления' } }
                )
                Set-DeployPipelinePlan -Phase discovery -Steps $discovery
                Start-DeployPipelineStep -Id profile
            }
            $script:DeployReport = Start-GateOperationReport -Operation $key -Config $reportConfig
            break
        }
    }
}

# Меню и вопросы (ui.ps1): из ci.exe их рисует ci.exe, без него - консоль. Нужны уже здесь: если в настройках
# чего-то не хватает, скрипт спрашивает и записывает в config.psd1.
. (Join-Path $Root 'locks.ps1')
. (Join-Path $Root 'canary-users.ps1')
. (Join-Path $Root 'post-update.ps1')


$script:Server = [string](Get-Setting $cfg 'Server' '')
$script:TempBase = [string](Get-Setting $cfg 'Base' '')
$script:ProdBase = [string](Get-Setting $cfg 'ProdBase' '')
# Код разрешения входа: один и тот же для блокировки рабочей и для всех входов (конфигуратор, внешнее соединение). Пусто - 0.
$script:UnlockCode = [string](Get-Setting $cfg 'UnlockCode' '0')
if ([string]::IsNullOrWhiteSpace($script:UnlockCode)) { $script:UnlockCode = '0' }
if ($script:UnlockCode.Length -ge 6) { $script:MaskValues = @($script:MaskValues) + @($script:UnlockCode) }
if (-not [string]::IsNullOrEmpty([string](Get-Setting $cfg 'File' ''))) { throw 'Скрипт обновления работает только с базами кластера: в config.psd1 заполнено File.' }
if (-not $script:Server -or -not $script:TempBase) { throw 'В config.psd1 не заполнены Server и Base.' }
if (-not $script:ProdBase) {
    # Рабочая база не задана: спросить один раз и записать в config.psd1 (и в ForbiddenBases, если её там нет).
    $forbiddenList = @(Get-Setting $cfg 'ForbiddenBases' @() | Where-Object { $_ })
    $guess = ''
    if ($forbiddenList.Count -eq 1) { $guess = [string]$forbiddenList[0] }
    if (-not (Test-UiCanAsk)) {
        if (-not $guess) { throw "В config.psd1 нет ProdBase - имени рабочей базы в кластере. Задай его: ci -> Настройки -> Базы -> ProdBase." }
        $script:ProdBase = $guess
    }
    else {
        while (-not $script:ProdBase) {
            $typed = Read-UiText -Prompt ("Имя рабочей базы в кластере {0} (запишу в config.psd1, больше не спрошу)" -f $script:Server) -Default $guess -CancelAsNull
            if ($null -eq $typed) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход: рабочая база не задана.'; exit 0 }
            $script:ProdBase = $typed.Trim()
        }
        Set-ConfigSetting -Path $configPath -Key 'ProdBase' -Literal ("'" + $script:ProdBase.Replace("'", "''") + "'")
        if (@($forbiddenList | Where-Object { [string]$_ -ieq $script:ProdBase }).Count -eq 0) {
            $newList = @($forbiddenList) + @($script:ProdBase)
            Set-ConfigSetting -Path $configPath -Key 'ForbiddenBases' -Literal ('@(' + (@($newList | ForEach-Object { "'" + ([string]$_).Replace("'", "''") + "'" }) -join ', ') + ')')
            Write-Host ("Рабочая база {0} записана в config.psd1 (ProdBase) и добавлена в ForbiddenBases: гейт её не тронет." -f $script:ProdBase) -ForegroundColor Green
        }
        else { Write-Host ("Рабочая база {0} записана в config.psd1 (ProdBase)." -f $script:ProdBase) -ForegroundColor Green }
        $cfg = Read-DeployConfig
    }
}

# Защита от перепутанных баз. Тестовая должна быть похожа на тестовую (или явно в AllowedTestBases), рабочая - нет;
# рабочая обязана стоять в ForbiddenBases и не может входить в AllowedTestBases: тогда гейт её не тронет.
if ($script:ProdBase -ieq $script:TempBase) { throw 'ProdBase и Base - одна и та же база.' }
$forbidden = @(Get-Setting $cfg 'ForbiddenBases' @() | Where-Object { $_ })
foreach ($name in $forbidden) {
    if ($script:TempBase -ieq ([string]$name).Trim()) { throw "Тестовая база «$($script:TempBase)» в списке запрещённых (ForbiddenBases)." }
}
if (-not (Test-GateAllowedTestBaseName -BaseName $script:TempBase -Config $cfg -Pattern $TestBasePattern)) { throw "Тестовая база «$($script:TempBase)» не похожа на тестовую и не указана в AllowedTestBases." }
if ($script:ProdBase -match $TestBasePattern) { throw "Рабочая база «$($script:ProdBase)» похожа по имени на тестовую: проверь ProdBase." }
foreach ($allowed in @(Get-Setting $cfg 'AllowedTestBases' @() | Where-Object { $_ })) {
    if ($script:ProdBase -ieq ([string]$allowed).Trim()) { throw "Рабочая база «$($script:ProdBase)» указана в AllowedTestBases: проверь настройки." }
}
if (@($forbidden | Where-Object { ([string]$_).Trim() -ieq $script:ProdBase }).Count -eq 0) {
    throw "Рабочей базы «$($script:ProdBase)» нет в ForbiddenBases: допиши её туда, иначе её мог бы тронуть гейт."
}
# ** Хлебников С.Ю. 20261120 Базы - в шапку ci.exe (событие context): после того как рабочая точно определена.
if ($UiChannel) { Send-UiEvent @{ kind = 'context'; text = ('рабочая {0} · temp {1}' -f $script:ProdBase, $script:TempBase) } }

$binDir = [string](Get-Setting $cfg 'V8Bin' '')
$script:V8 = Join-Path $binDir '1cv8.exe'
$script:V8C = Join-Path $binDir '1cv8c.exe'
if (-not (Test-Path -LiteralPath $script:V8)) { throw "Не нашёл конфигуратор: $($script:V8)" }
# Подставной COM - только для тестов без 1С и только с подставной 1С: с настоящим 1cv8.exe скрипт отказывается,
# иначе подставной COM «не видел» бы сеансов и блокировок, а конфигуратор работал бы с настоящей рабочей базой.
$script:FakeComScript = ''
if ($env:CI_FAKE_COM) {
    $v8Info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($script:V8)
    if ($v8Info.CompanyName -or $v8Info.ProductName) { throw ("Задан CI_FAKE_COM (подставной COM для тестов), а {0} - настоящая 1С. Убери переменную CI_FAKE_COM." -f $script:V8) }
    $script:FakeComScript = Join-Path $Root 'test\fakecom.ps1'
    . $script:FakeComScript
}

$script:TempUser = [string](Get-Setting $cfg 'AdminUser' '')
$script:TempPassword = Get-GateAdminPassword -Config $cfg -Server $script:Server -Base $script:TempBase -User $script:TempUser -PassFile ([string](Get-Setting $cfg 'AdminPassFile' ''))
# Пустые ProdAdminUser и ProdAdminPassFile - как у тестовой базы.
$script:ProdUser = [string](Get-Setting $cfg 'ProdAdminUser' '')
$prodPassFile = [string](Get-Setting $cfg 'ProdAdminPassFile' '')
if (-not $script:ProdUser) {
    $script:ProdUser = $script:TempUser
    if (-not $prodPassFile) { $prodPassFile = [string](Get-Setting $cfg 'AdminPassFile' '') }
}
$script:ProdPassword = Get-GateAdminPassword -Config $cfg -Server $script:Server -Base $script:ProdBase -User $script:ProdUser -PassFile $prodPassFile

$deployExtensions = @(Get-Setting $cfg 'DeployExtensions' @() | Where-Object { $_ })
if ($deployExtensions.Count -eq 0) { $deployExtensions = @(Get-Setting $cfg 'Extensions' @() | Where-Object { $_ }) }
if ($deployExtensions.Count -eq 0) { throw 'В config.psd1 пустые DeployExtensions и Extensions: нечего обновлять.' }
# Тестовые расширения и движок тестов живут только в тестовой базе: в рабочую они не уходят никогда.
$unitOnly = @(@(Get-Setting $cfg 'UnitTestExtensions' @() | Where-Object { $_ }) + @([string](Get-Setting $cfg 'UnitTestEngine' 'YAXUNIT')) | Where-Object { $_ })
foreach ($name in $deployExtensions) {
    if (@($unitOnly | Where-Object { [string]$_ -ieq [string]$name }).Count -gt 0) {
        throw ("{0} - тестовое расширение (UnitTestExtensions или UnitTestEngine), а стоит в DeployExtensions/Extensions config.psd1: в рабочую тесты не уходят. Убери его оттуда." -f $name)
    }
}
# ** Хлебников С.Ю. 20261124 Обработки поставщиков переносятся исходным файлом из проверенной базы.
$excludedExtensions = @(Get-Setting $cfg 'ExcludedExtensions' @() | Where-Object { $_ })
$excludedProcessings = @(Get-Setting $cfg 'ExcludedProcessings' @() | Where-Object { $_ })
$deployExtensions = @($deployExtensions | Where-Object { $_ -notin $excludedExtensions })
$vendorProcessings = @(Get-Setting $cfg 'VendorProcessings' @() | Where-Object { $_ })
$retainedVendorProcessings = @{}
$newProcessingNotifyEmail = [string](Get-Setting $cfg 'NewProcessingNotifyEmail' '')
$newProcessingNotifyUser = [string](Get-Setting $cfg 'NewProcessingNotifyUser' '')
$script:UseIbcmdMetaIb = [bool](Get-Setting $cfg 'UseIbcmdMetaIb' $true)
$script:IbcmdExe = [string](Get-Setting $cfg 'IbcmdExe' '1c-ibcmd\bin\ibcmd.exe')
$script:IbcmdMissingLogged = $false
$script:MetaIbNeedsSync = $false
$script:MetaIbConfigVersion = ''
# ** Хлебников С.Ю. 20261124 конец
$deniedFrom = [int](Get-Setting $cfg 'DeployDeniedFrom' 22)
$deniedTo = [int](Get-Setting $cfg 'DeployDeniedTo' 2)
# ** Хлебников С.Ю. 20261120 Часы обновления рабочей - из настроек (DeployDeniedFrom/To): подсказка, проверка перед
# подтверждением и повторно после него (пока ждали ответа, могло наступить запретное время), конец окна для прогноза.
function Test-DeployHourDenied {
    param([datetime]$At)
    if ($deniedFrom -eq $deniedTo) { return $false }
    if ($deniedFrom -gt $deniedTo) { return ($At.Hour -ge $deniedFrom -or $At.Hour -lt $deniedTo) }
    return ($At.Hour -ge $deniedFrom -and $At.Hour -lt $deniedTo)
}
function Get-DeployWindowText {
    # Когда рабочую обновлять можно: с конца запрета до его начала.
    if ($deniedFrom -eq $deniedTo) { return 'в любое время (DeployDeniedFrom = DeployDeniedTo)' }
    return ('с {0:00}:00 до {1:00}:00' -f $deniedTo, $deniedFrom)
}
function Get-DeployWindowEnd {
    # Когда кончится разрешённое окно, если сейчас оно идёт: ближайшее начало запрета. $null - запрета нет.
    param([datetime]$At)
    if ($deniedFrom -eq $deniedTo) { return $null }
    $end = $At.Date.AddHours($deniedFrom)
    if ($end -le $At) { $end = $end.AddDays(1) }
    return $end
}
# ** Хлебников С.Ю. 20261120 конец
$script:WarnLink = $null
$script:AwaitProdSessions = $false
$script:ContinueWithProdSessions = $false
$script:PendingImmediateLock = $false
$sessionLockHours = [int](Get-Setting $cfg 'SessionLockHours' 2)
if ($sessionLockHours -lt 1) { $sessionLockHours = 1 }
$tempSessionLockHours = [int](Get-Setting $cfg 'TempSessionLockHours' 1)
if ($tempSessionLockHours -lt 1) { $tempSessionLockHours = 1 }
# Предупреждение пользователей рабочей перед обновлением: за сколько минут до начала блокировки сеансов.
# Клиенты БСП это время показывают предупреждение и в назначенный час закрываются сами, deploy тем
# временем делает выгрузки и резервные копии. 0 - без предупреждения.
$deployWarnMinutes = [double](Get-Setting $cfg 'DeployWarnMinutes' 10)
if ($deployWarnMinutes -lt 0) { $deployWarnMinutes = 0 }
$script:WarnLockAt = $null
$script:WarnLockUntil = $null
$script:WarnDurationMinutes = 0
$script:ImmediateLockDurationMinutes = 0
# ** Хлебников С.Ю. 20261120 Закрыть базу (-CloseBase): за сколько минут до закрытия предупреждать пользователей.
# 0 - варианта с предупреждением нет, только «закрыть сейчас».
$closeWarnMinutes = [double](Get-Setting $cfg 'CloseWarnMinutes' 10)
if ($closeWarnMinutes -lt 0) { $closeWarnMinutes = 0 }
$prodSelfCheckForms = [bool](Get-Setting $cfg 'ProdSelfCheckForms' $false)
$prodSelfCheckTimeoutMin = [int](Get-Setting $cfg 'ProdSelfCheckTimeoutMin' 60)
# Сколько ждать ответа на «оставить или откатить» после проверок на рабочей. Нет ответа - обновление
# остаётся: блокировки рабочей (сеансы, регламентные) не должны висеть до утра из-за вопроса. 0 - не спрашивать.
$deployKeepTimeoutMin = [int](Get-Setting $cfg 'DeployKeepTimeoutMin' 10)
if ($deployKeepTimeoutMin -lt 0) { $deployKeepTimeoutMin = 0 }
$timeoutLoadSec = 60 * [int](Get-Setting $cfg 'TimeoutLoadMin' 30)
$timeoutUpdateSec = 60 * [int](Get-Setting $cfg 'TimeoutUpdateMin' 120)
$canaryEpf = Resolve-RootPath ([string](Get-Setting $cfg 'CanaryEpf' 'tools\Канарейка.epf'))
$selfCheckEpf = Resolve-RootPath ([string](Get-Setting $cfg 'SelfCheckEpf' 'tools\ВыполнитьПослеОбновления.epf'))
$canaryTimeoutSec = [int](Get-Setting $cfg 'CanaryTimeoutSec' 300)
# ** Хлебников С.Ю. 20261120 Вход без кода разрешения после снятия блокировок (#2): сколько ждать, 0 - не проверять.
$plainLoginTimeoutSec = [int](Get-Setting $cfg 'PlainLoginTimeoutSec' 180)
if ($plainLoginTimeoutSec -lt 0) { $plainLoginTimeoutSec = 0 }
$comTimeoutSec = [int](Get-Setting $cfg 'ComTimeoutSec' 300)
# Сколько ждать один сеанс записи внешней обработки в справочник (regepf, unregepf).
$processingTimeoutSec = [int](Get-Setting $cfg 'ProcessingTimeoutSec' 600)
# Глубина ЖР при сверке дат обработок: auto (дней с последнего обновления рабочей базы, без истории 5), число дней или 0 (не читать ЖР).
$processingEventLogDaysSetting = Get-Setting $cfg 'ProcessingEventLogDays' 'auto'
$script:LastLoggedEventLogDays = $null
# Способ получения разницы обработок в отчёте: git (через GitHub compare / ссылку, без 32 выгрузок), off (только версии/хэши) или designer (прежние выгрузки).
$deployReportProcessingDiffRaw = Get-Setting $cfg 'DeployReportProcessingDiff' 'git'
$deployReportProcessingDiff = if ($deployReportProcessingDiffRaw -is [bool]) {
    if ($deployReportProcessingDiffRaw) { 'designer' } else { 'off' }
} else {
    $diffModeText = ([string]$deployReportProcessingDiffRaw).Trim().ToLowerInvariant()
    if ($diffModeText -in @('0', 'false', 'off', 'none', 'no')) { 'off' }
    elseif ($diffModeText -in @('1', 'true', 'designer', 'full')) { 'designer' }
    else { 'git' }
}
$batchProcessingRegister = [bool](Get-Setting $cfg 'BatchProcessingRegister' $true)
$checkIgnoreExtensions = @(Get-Setting $cfg 'CheckIgnoreExtensions' @() | Where-Object { $_ })


# Статистика длительностей шагов: тот же журнал, что у гейта, база - рабочая (stats.ps1).
. (Join-Path $Root 'stats.ps1')
Initialize-Stats -Dir (Resolve-RootPath ([string](Get-Setting $cfg 'StatsDir' 'stats'))) -Source 'deploy' -Base $script:ProdBase `
    -Days ([int](Get-Setting $cfg 'StatsDays' 120)) -Platform ([regex]::Match($binDir, '\d+\.\d+\.\d+\.\d+').Value)
if ($script:ShowDeployStages) { Publish-DeployPipeline }

$deployRoot = Resolve-RootPath ([string](Get-Setting $cfg 'DeployDir' 'deploy'))
$mirrorRoot = Join-Path $deployRoot 'mirror'
$epfCacheDir = Join-Path $deployRoot 'epf-cache'
$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$viewOnly = ($BaseState -or $ManualLocks -or $CloseBase -or $OpenBase -or $CompareExtensions -or $CompareProcessings -or $ProdPreCheck -or $ComCheck -or $GitExport -or $GitImport -or $GitProd -or $GitTypical -or $Delivery -or $ErpUpdateTemp -or $ErpUpdateProd)
if ($viewOnly) {
    # Показать состояние или сравнить - не запуск обновления: своей папки запуска нет (в истории обновлений его не видно),
    # журнал - в deploy\state\run.log, каждый раз заново.
    $viewName = 'state'
    if ($ManualLocks) { $viewName = 'locks' }
    # ** Хлебников С.Ю. 20261120 Закрыть и открыть базу: журнал - deploy\close\run.log, там же файл закрытия и history.log.
    if ($CloseBase -or $OpenBase) { $viewName = 'close' }
    if ($CompareExtensions) { $viewName = 'compare-ext' } elseif ($CompareProcessings) { $viewName = 'compare-epf' } elseif ($ProdPreCheck) { $viewName = 'precheck' } elseif ($ComCheck) { $viewName = 'comcheck' } elseif ($GitExport -or $GitImport -or $GitProd -or $GitTypical) { $viewName = 'git' } elseif ($Delivery) { $viewName = 'delivery' } elseif ($ErpUpdateTemp -or $ErpUpdateProd) { $viewName = Join-Path 'erp-update' ('run-' + $runId) }
    $script:RunDir = Join-Path $deployRoot $viewName
    New-Item -ItemType Directory -Path $script:RunDir -Force | Out-Null
    $script:RunLogPath = Join-Path $script:RunDir 'run.log'
    [System.IO.File]::WriteAllText($script:RunLogPath, '', $Utf8Bom)
}
else {
    # Каждая попытка сохраняет свой журнал, в том числе два запуска в одну секунду.
    $null = [IO.Directory]::CreateDirectory($deployRoot)
    while ($true) {
        $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
        $script:RunDir = Join-Path $deployRoot $runId
        try { New-Item -ItemType Directory -Path $script:RunDir -ErrorAction Stop | Out-Null; break }
        catch [IO.IOException] {
            if (-not [IO.Directory]::Exists($script:RunDir)) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
    $script:RunLogPath = Join-Path $script:RunDir 'run.log'
    Set-StatRun $runId
    if ($null -ne $script:DeployReport) {
        try { [IO.File]::WriteAllText((Join-Path $script:RunDir 'operation-report.txt'), $script:DeployReport.Dir, $Utf8Bom) }
        catch { Write-Warning ("Не записал ссылку на отчёт операции: {0}" -f $_.Exception.Message) }
    }
}
if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'run-log'; text = $script:RunLogPath } }
if (-not $viewOnly) { Set-OperationHistoryRoute $script:RunDir $cfg }
if ($script:GateOperation -and -not $viewOnly) { Write-OperationEvent $script:GateOperation 'step' @{run=$runId;stage='prepare'} }
$runsRoot = Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))

if (-not $viewOnly) {
    Write-Host ''
    Write-UiSection ("Обновление рабочей базы {0} из {1}, запуск {2}" -f $script:ProdBase, $script:TempBase, $runId)
    Write-Host ("Папка запуска: {0}" -f $script:RunDir)
    Write-RunLog ("Запуск {0}: {1} -> {2}" -f $runId, $script:TempBase, $script:ProdBase)
}

#endregion

#region Выгрузки, сравнение, история обновлений (функции)

function Get-JsonValue {
    param($Object, [string]$Name, $Default)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-SelfCheckEvidence {
    # Что проверил прогон, у которого нет снимка temp (рабочая не была настроена или прогон старый): база и хеш-суммы
    # расширений из сведений самопроверки «после» (selfcheck-after\tryN\info.txt, последняя целая попытка) - тот же
    # вид, что checkedState (#7). Обработок в этих сведениях нет: их совпадение не устанавливается.
    param([string]$Dir)
    $tries = @(Get-ChildItem -LiteralPath (Join-Path $Dir 'selfcheck-after') -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^try\d+$' } | Sort-Object { [int]$_.Name.Substring(3) } -Descending)
    foreach ($try in $tries) {
        $info = Join-Path $try.FullName 'info.txt'
        if (-not (Test-Path -LiteralPath $info)) { continue }
        $lines = @([System.IO.File]::ReadAllLines($info, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) })
        # Без fingerprint= сведения записаны не целиком.
        if (@($lines | Where-Object { $_.StartsWith('fingerprint=') }).Count -eq 0) { continue }
        $extensions = [ordered]@{}
        $base = ''
        foreach ($line in $lines) {
            if ($line.StartsWith('base=')) { $base = $line.Substring(5).Trim() }
            if (-not $line.StartsWith('ext=')) { continue }
            $parts = $line.Substring(4).Split('|')
            if ($parts.Count -ge 4 -and $parts[0].Trim()) { $extensions[$parts[0].Trim()] = [pscustomobject]@{ version = $parts[1]; hash = $parts[3].Trim() } }
        }
        return [pscustomobject]@{ ok = $true; base = $base; extensions = [pscustomobject]$extensions; processings = $null; fromSelfCheck = $true }
    }
    return $null
}

function Update-Mirror {
    # Выгрузка расширения базы в файлы, в постоянную папку зеркала. Если выгрузка там уже есть - только
    # изменения (-update), не получилось - заново целиком.
    param([string]$BaseName, [string]$Extension)
    return (Update-DumpDir -BaseName $BaseName -Extension $Extension -Dir (Join-Path (Join-Path $mirrorRoot $BaseName) $Extension))
}

function Update-DumpDir {
    # Выгрузка расширения базы в файлы в папку Dir: есть прежняя - только изменения (-update), иначе целиком.
    param([string]$BaseName, [string]$Extension, [string]$Dir)
    $dir = $Dir
    $hasDump = Test-Path -LiteralPath (Join-Path $dir 'ConfigDumpInfo.xml')
    $logName = "dump_{0}_{1}.log" -f $BaseName, $Extension
    $command = @('/DumpConfigToFiles', ('"{0}"' -f $dir), '-Extension', $Extension)
    if ($hasDump) { $command += '-update' }
    else {
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $result = Invoke-Designer -BaseName $BaseName -Command $command -LogName $logName -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} из {1}" -f $Extension, $BaseName)
    if ($result.ExitCode -ne 0 -and $hasDump -and -not $result.TimedOut) {
        Remove-Item -LiteralPath $dir -Recurse -Force
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $result = Invoke-Designer -BaseName $BaseName -Command @('/DumpConfigToFiles', ('"{0}"' -f $dir), '-Extension', $Extension) `
            -LogName $logName -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} из {1} целиком" -f $Extension, $BaseName)
    }
    $absent = ($result.ExitCode -ne 0 -and $result.Text -match 'не найден')
    if ($absent -and (Test-Path -LiteralPath $dir)) { Remove-Item -LiteralPath $dir -Recurse -Force }
    return [pscustomobject]@{
        Ok     = ($result.ExitCode -eq 0)
        Absent = $absent
        Dir    = $dir
        Detail = $result.Text
        Busy   = ($result.Text.Contains('уже работает конфигуратор') -or $result.Text.Contains('уже открыта Конфигуратором'))
    }
}

function Get-TreeHashes {
    # Файлы выгрузки и их хеши. ConfigDumpInfo.xml служебный, в сравнение не идёт.
    param([string]$Dir)
    $table = @{}
    if ([string]::IsNullOrEmpty($Dir) -or -not (Test-Path -LiteralPath $Dir)) { return $table }
    $prefixLength = (Resolve-Path -LiteralPath $Dir).ProviderPath.TrimEnd('\').Length + 1
    $sha = [System.Security.Cryptography.SHA256]::Create()
    foreach ($file in @(Get-ChildItem -LiteralPath $Dir -Recurse -File)) {
        Test-UiStop
        $relative = $file.FullName.Substring($prefixLength).Replace('\', '/')
        if ($relative -eq 'ConfigDumpInfo.xml') { continue }
        $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
        $table[$relative] = [System.BitConverter]::ToString($sha.ComputeHash($bytes))
    }
    return $table
}

function Get-ExtensionVersion {
    param([string]$Dir)
    $path = Join-Path $Dir 'Configuration.xml'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        [xml]$document = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        $node = $document.SelectSingleNode("/*[local-name()='MetaDataObject']/*[local-name()='Configuration']/*[local-name()='Properties']/*[local-name()='Version']")
        if ($null -ne $node) { return [string]$node.InnerText }
    }
    catch { }
    return ''
}

function Invoke-UiBackgroundGroup {
    # Параллельный запуск нескольких STA-воркеров (например, чтение temp и рабочей одновременно) с общей полосой хода и остановкой по q.
    param([hashtable[]]$Tasks, [int]$TimeoutSec, [string]$ProgressTitle = '')
    Test-UiStop
    $worker = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
try {
    # Windows PowerShell пишет stdin в кодировке родителя, включая BOM на консоли UTF-8/UTF-16.
    $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::ASCII, $true)
    try { $xml = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($reader.ReadToEnd())) } finally { $reader.Dispose() }
    $call = [System.Management.Automation.PSSerializer]::Deserialize($xml)
    $values = [object[]]$call.Arguments
    $output = @(& ([scriptblock]::Create($call.Script)) @values)
    $result = $null
    if ($output.Count) { $result = $output[-1] }
    [Console]::Out.Write([System.Management.Automation.PSSerializer]::Serialize($result, 16))
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
'@
    $encodedWorker = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($worker))
    $plan = 0.0
    foreach ($task in @($Tasks)) {
        $p = [double](Get-StatPlan ([string]$task.Title))
        if ($p -gt $plan) { $plan = $p }
    }
    if (-not $ProgressTitle -and @($Tasks).Count -gt 0) { $ProgressTitle = [string]$Tasks[0].Title }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-UiProgress -Title $ProgressTitle -Elapsed 0 -Expected $plan
    $slots = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($task in @($Tasks)) {
            $info = [Diagnostics.ProcessStartInfo]::new()
            $info.FileName = Join-Path $PSHOME 'powershell.exe'
            $info.Arguments = '-NoLogo -NoProfile -NonInteractive -STA -OutputFormat Text -EncodedCommand ' + $encodedWorker
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.RedirectStandardInput = $true
            $info.RedirectStandardOutput = $true
            $info.RedirectStandardError = $true
            $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
            $payload = [System.Management.Automation.PSSerializer]::Serialize(@{ Script = $task.Script.ToString(); Arguments = $task.Arguments }, 16)
            $proc = [Diagnostics.Process]::Start($info)
            Register-UiProcess $proc
            $null = $proc.Handle
            $readOut = $proc.StandardOutput.ReadToEndAsync()
            $readErr = $proc.StandardError.ReadToEndAsync()
            $proc.StandardInput.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload)))
            $proc.StandardInput.Close()
            $slots.Add([pscustomobject]@{
                Title = [string]$task.Title; Process = $proc; ReadOut = $readOut; ReadErr = $readErr
                Done = $false; FinishedAt = 0.0; Result = $null; Error = ''; Status = 'OK'
            })
        }
        while ($true) {
            Test-UiStop
            $allDone = $true
            foreach ($slot in $slots) {
                if (-not $slot.Done) {
                    if ($slot.Process.HasExited) {
                        $slot.Done = $true
                        $slot.FinishedAt = $watch.Elapsed.TotalSeconds
                    }
                    else { $allDone = $false }
                }
            }
            if ($allDone) { Test-UiStop; break }
            if ($watch.Elapsed.TotalSeconds -ge $TimeoutSec) { break }
            Write-UiProgress -Title $ProgressTitle -Elapsed $watch.Elapsed.TotalSeconds -Expected $plan
            Start-Sleep -Milliseconds 250
        }
        Complete-UiProgress
        foreach ($slot in $slots) {
            try {
                if ($slot.Done -or $slot.Process.HasExited) {
                    $slot.Process.WaitForExit()
                    if (-not $slot.Done) { $slot.Done = $true; $slot.FinishedAt = $watch.Elapsed.TotalSeconds }
                    $text = $slot.ReadOut.GetAwaiter().GetResult()
                    if ($slot.Process.ExitCode -eq 0) { $slot.Result = [System.Management.Automation.PSSerializer]::Deserialize($text) }
                    else {
                        $slot.Error = $slot.ReadErr.GetAwaiter().GetResult().Trim()
                        if (-not $slot.Error) { $slot.Error = "процесс чтения 1С завершился с кодом $($slot.Process.ExitCode)" }
                        $slot.Status = 'FAIL'
                    }
                }
                else {
                    $slot.Status = 'TIMEOUT'
                    $slot.Error = "нет ответа за $TimeoutSec с (настройка ComTimeoutSec)"
                    $slot.FinishedAt = $watch.Elapsed.TotalSeconds
                }
            }
            catch {
                $slot.Error = $_.Exception.GetBaseException().Message
                $slot.Status = 'FAIL'
                if ($slot.FinishedAt -le 0) { $slot.FinishedAt = $watch.Elapsed.TotalSeconds }
            }
        }
    }
    finally {
        Complete-UiProgress
        foreach ($slot in $slots) {
            if ($null -ne $slot.Process) {
                if (-not $slot.Process.HasExited) {
                    try { $slot.Process.Kill() } catch [InvalidOperationException] { }
                    try { $slot.Process.WaitForExit() } catch { }
                }
                $null = $UiStopState.Children.Remove($slot.Process)
                $slot.Process.Dispose()
            }
        }
    }
    $outputs = New-Object System.Collections.Generic.List[object]
    foreach ($slot in $slots) {
        Add-StatFact -Title $slot.Title -Seconds ([Math]::Max(0.0, $slot.FinishedAt)) -Status $slot.Status
        $outputs.Add([pscustomobject]@{ Ok = ($slot.Status -eq 'OK'); Error = $slot.Error; Result = $slot.Result })
    }
    return $outputs.ToArray()
}

function Invoke-UiBackground {
    # У зависшего вызова COM нет кооперативной отмены. Отдельный STA-процесс можно снять, оставив родителю блокировки.
    param([scriptblock]$Script, [object[]]$Arguments, [string]$Title, [int]$TimeoutSec, [string]$ProgressTitle = $Title)
    $results = @(Invoke-UiBackgroundGroup -Tasks @(@{ Script = $Script; Arguments = $Arguments; Title = $Title }) -TimeoutSec $TimeoutSec -ProgressTitle $ProgressTitle)
    return $results[0]
}

function New-V8Connector {
    # V83.COMConnector. В тестах без 1С (переменная CI_FAKE_COM - файл сценария) - подставной из test\fakecom.ps1.
    if ($script:FakeComScript) { return New-FakeComConnector $env:CI_FAKE_COM }
    return New-Object -ComObject V83.COMConnector
}

function Get-ComConnectionLine {
    param([string]$BaseName, [string]$User, [string]$Password)
    $line = 'Srvr="{0}";Ref="{1}";' -f $script:Server, $BaseName
    if ($User) { $line += 'Usr="{0}";' -f $User.Replace('"', '""') }
    if ($Password) { $line += 'Pwd="{0}";' -f $Password.Replace('"', '""') }
    # Код разрешения: в базу, заблокированную самим deploy (или с тем же кодом), внешнее соединение тоже входит.
    if ($script:UnlockCode) { $line += 'UC="{0}";' -f $script:UnlockCode.Replace('"', '""') }
    return $line
}

function Assert-ProdActionLock {
    if ($script:ContinueWithProdSessions) { return }
    if ($null -eq $prepTarget) { throw 'для действий нужен доступ к свойствам рабочей базы' }
    try {
        $live = (Get-BaseInfo $prepLink $script:ProdBase $script:ProdUser $script:ProdPassword).InfoBase
        $now = Get-Date
        if (-not $live.SessionsDenied -or $live.PermissionCode -cne $script:UnlockCode -or
            ($live.DeniedFrom -and [datetime]$live.DeniedFrom -gt $now) -or
            ($live.DeniedTo -and ([datetime]$live.DeniedTo).Year -ge 1900 -and ([datetime]$live.DeniedTo -lt $now))) {
            throw 'блокировка входа в рабочую базу не подтверждена'
        }
    } finally { Close-DeployWorkerConnection $prepLink $script:ProdBase }
}

function Get-ExtensionStates {
    # Расширения базы через внешнее соединение (COM): имя, версия, хеш-сумма. Только чтение, конфигуратор
    # не нужен: работает и при пользователях в базе. Соединение идёт в фоне со строкой хода и таймаутом
    # ComTimeoutSec: первое внешнее соединение к большой базе бывает долгим. Не получилось - Ok = $false.
    param([string]$BaseName, [string]$User, [string]$Password)
    $reader = {
        # FakeScript и FakeFile - подставной COM тестов (см. New-V8Connector): в дочернем процессе функций скрипта нет.
        param([string]$Line, [string]$FakeScript, [string]$FakeFile)
        $items = @{}
        if ($FakeScript) { . $FakeScript; $connector = New-FakeComConnector $FakeFile }
        else { $connector = New-Object -ComObject V83.COMConnector }
        # Член объекта 1С. Настоящий COM - поздним связыванием (IDispatch) напрямую: PowerShell видит у объектов 1С
        # не всё - РасширенияКонфигурации у соединения приходило пустым, хотя Метаданные и запросы работали.
        # Arguments не $null - вызов метода (без параметров - @()). Параметры - без обёрток PowerShell: в массиве
        # они сами не снимаются, и 1С получила бы не свой объект. Запятая - чтобы коллекция 1С не развернулась
        # в элементы по дороге. Подставной COM тестов - обычные объекты PowerShell.
        $member = {
            param($Object, [string]$Name, [object[]]$Arguments = $null)
            if ($null -eq $Object) { throw ("нет объекта, у которого брать «{0}»" -f $Name) }
            if ([Runtime.InteropServices.Marshal]::IsComObject($Object)) {
                $flags = [System.Reflection.BindingFlags]::GetProperty
                $raw = $null
                if ($null -ne $Arguments) {
                    $flags = [System.Reflection.BindingFlags]::InvokeMethod
                    $raw = New-Object 'object[]' $Arguments.Count
                    for ($k = 0; $k -lt $Arguments.Count; $k++) { if ($null -ne $Arguments[$k]) { $raw[$k] = $Arguments[$k].PSObject.BaseObject } }
                }
                # Тип System.__ComObject - по имени: он внутренний, а позднее связывание идёт через него.
                $comType = [type]::GetType('System.__ComObject')
                if ($null -eq $comType) { $comType = $Object.GetType() }
                try { return , ($comType.InvokeMember($Name, $flags, $null, $Object, $raw)) }
                catch {
                    $memberError = $_.Exception
                    while ($null -ne $memberError.InnerException) { $memberError = $memberError.InnerException }
                    throw ("{0}: {1}" -f $Name, [string]$memberError.Message)
                }
            }
            if ($null -ne $Arguments) { return , ($Object.$Name.Invoke($Arguments)) }
            return , ($Object.$Name)
        }
        # Ошибка соединения - её текстом (блокировка сеансов, пароль), а не «null-valued expression» дальше.
        try { $connection = $connector.Connect($Line) }
        catch {
            $connectError = $_.Exception
            while ($null -ne $connectError.InnerException) { $connectError = $connectError.InnerException }
            throw ([string]$connectError.Message)
        }
        try {
            # Расширения из базы данных; не вышло (источник не виден через COM) - Получить() без параметров.
            # Каждый шаг проверяется: «пусто» говорит, на каком вызове, а не «null-valued expression».
            if ($null -eq $connection) { throw 'внешнее соединение не вернуло объект соединения' }
            $manager = $null
            $managerError = ''
            foreach ($managerName in @('ConfigurationExtensions', 'РасширенияКонфигурации')) {
                try { $manager = & $member $connection $managerName }
                catch { $manager = $null; $managerError = [string]$_.Exception.Message }
                if ($null -ne $manager) { break }
            }
            if ($null -eq $manager) {
                if (-not $managerError) { $managerError = 'свойство пустое' }
                throw ('РасширенияКонфигурации недоступны через внешнее соединение: {0} (диагностика - .\deploy.ps1 -ComCheck)' -f $managerError)
            }
            $list = $null
            $source = $null
            try { $source = & $member (& $member $connection 'ConfigurationExtensionsSource') 'Database' } catch { $source = $null }
            if ($null -ne $source) { try { $list = & $member $manager 'Get' @((& $member $connection 'NewObject' @('Structure')), $source) } catch { $list = $null } }
            if ($null -eq $list) { $list = & $member $manager 'Get' @() }
            if ($null -eq $list) { throw 'РасширенияКонфигурации.Получить() вернул пусто' }
            $count = [int](& $member $list 'Count' @())
            for ($i = 0; $i -lt $count; $i++) {
                $extension = & $member $list 'Get' @($i)
                $hash = ''
                try { $hash = [string](& $member $connection 'Base64String' @((& $member $extension 'HashSum'))) } catch { $hash = '' }
                $items[[string](& $member $extension 'Name')] = [pscustomobject]@{ Version = [string](& $member $extension 'Version'); Hash = $hash }
            }
        }
        finally {
            foreach ($comObject in @($connection, $connector)) {
                if ($null -ne $comObject -and [Runtime.InteropServices.Marshal]::IsComObject($comObject)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject) }
            }
        }
        return $items
    }
    $call = Invoke-UiBackground -Script $reader -Arguments @((Get-ComConnectionLine $BaseName $User $Password), $script:FakeComScript, [string]$env:CI_FAKE_COM) `
        -Title ("Прочитать расширения {0}" -f $BaseName) -TimeoutSec $comTimeoutSec
    $message = $call.Error
    if ($Password -and $message) { $message = $message.Replace($Password, '***') }
    if (-not $call.Ok -or -not ($call.Result -is [hashtable])) {
        if (-not $message) { $message = 'внешнее соединение ничего не вернуло' }
        if (Test-SessionLockError $message) { $message = 'Начало сеанса с информационной базой запрещено' }
        Write-RunLog ("Расширения {0} через COM не получены: {1}" -f $BaseName, $message)
        return [pscustomobject]@{ Ok = $false; Error = $message; Items = @{} }
    }
    Write-RunLog ("Расширения {0} через COM: {1}" -f $BaseName, (@($call.Result.Keys | Sort-Object) -join ', '))
    return [pscustomobject]@{ Ok = $true; Error = ''; Items = $call.Result }
}

function Test-SessionLockError {
    # Ошибка входа - это блокировка начала сеансов с другим кодом разрешения (не тем, что в UnlockCode)?
    param([string]$Message)
    if (-not $Message) { return $false }
    return ($Message -match 'Начало сеанса с информационной базой запрещено|начало сеансов.*запрещено')
}

function Test-AuthError {
    # Ошибка входа - пользователь или пароль не подошли?
    param([string]$Message)
    if (-not $Message) { return $false }
    return ($Message -match 'не идентифицирован|Неправильное имя пользователя или пароль|не прошел аутентификацию|не прошёл аутентификацию')
}

function Assert-ProdOpen {
    # В рабочую не войти - дальше не идём: ни сравнить, ни обновить, а следующие соединения только ждут
    # таймаута. Причину - понятным текстом и что поправить.
    param($States)
    if ($States.Ok) { return }
    $text = ([string]$States.Error -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' '
    if (Test-SessionLockError $States.Error) {
        Write-Line ("  {0}: стоит блокировка начала сеансов, и код разрешения у неё не тот, что в UnlockCode: {1}" -f $script:ProdBase, $text) 'Red'
        Write-Line '  Если блокировку ставил ты - впиши её код в Настройки, Базы, UnlockCode и запусти снова. Или сними её в консоли кластера.' 'Red'
    }
    elseif (Test-AuthError $States.Error) {
        Write-Line ("  {0}: вход не прошёл - {1}" -f $script:ProdBase, $text) 'Red'
        Write-Line ("  Админ рабочей - Настройки, Пользователи и пароли: ProdAdminUser и ProdAdminPassFile (сейчас пользователь «{0}»). Пустые - берутся AdminUser и пароль temp." -f $script:ProdUser) 'Red'
    }
    else { return }
    Write-RunLog ("В рабочую не войти: {0}" -f $text)
    # Не авария, а состояние рабочей: выходим без «Остановлено», блокировок deploy к этому моменту не ставил.
    Set-DeployReportResult 'failed' -Text $States.Error
    exit 2
}

function Get-MirrorHash {
    # Хеш-сумма расширения рабочей базы на момент последней выгрузки зеркала (hash.txt рядом с выгрузкой).
    param([string]$Dir)
    $file = Join-Path $Dir 'hash.txt'
    if (-not (Test-Path -LiteralPath $file)) { return '' }
    return ([System.IO.File]::ReadAllText($file)).Trim()
}

function Save-MirrorHashes {
    # Запоминает хеш-суммы расширений рабочей базы рядом с её выгрузками: по ним «как есть» видит,
    # что в рабочую загрузили руками после прошлого раза.
    param([string[]]$Names)
    $states = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
    if (-not $states.Ok) { return }
    foreach ($name in $Names) {
        $dir = Join-Path (Join-Path $mirrorRoot $script:ProdBase) $name
        if (-not $states.Items.ContainsKey($name)) { continue }
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText((Join-Path $dir 'hash.txt'), $states.Items[$name].Hash)
    }
}

function Get-LastGateExtensionHash {
    # Хеш расширения, установленный последним выпуском гейта по журналу deploy.json.
    # Нужен, когда прошлый выпуск применил расширение, но не обновил зеркало/hash.txt (например, actionsFailed).
    # Останавливается на первом (самом свежем) выпуске, который затрагивал это расширение:
    # более старые выпуски до отката или ручного «как есть» не используются.
    param([object[]]$History, [string]$Name, [string]$TargetId = '')
    if (-not $Name -or $null -eq $History -or $History.Count -eq 0) { return '' }
    foreach ($record in $History) {
        $recTarget = [string](Get-JsonValue $record 'target' '')
        if ($TargetId -and $recTarget -and $recTarget -cne $TargetId) { continue }
        $exts = @(Get-JsonValue $record 'extensions' @())
        $hit = @($exts | Where-Object { [string](Get-JsonValue $_ 'name' '') -eq $Name } | Select-Object -First 1)
        if ($hit.Count -eq 0) { continue }
        $recMode = [string](Get-JsonValue $record 'mode' '')
        if ($recMode -in @('rollback', 'asis')) { return '' }
        $recOutcome = [string](Get-JsonValue $record 'outcome' '')
        if ($recOutcome -eq 'interrupted') {
            $stage = [string](Get-JsonValue $hit[0] 'stage' '')
            if ($stage -in @('pending', 'backup')) { continue }
            if ($stage -ne 'applied') { return '' }
        }
        $rowHash = [string](Get-JsonValue $hit[0] 'newHash' '')
        if ($rowHash) { return $rowHash }
        $gateRec = Get-JsonValue $record 'gate' $null
        $installed = @(Get-JsonValue $gateRec 'installed' @())
        $instHit = @($installed | Where-Object { [string](Get-JsonValue $_ 'name' '') -eq $Name } | Select-Object -First 1)
        if ($instHit.Count -gt 0) {
            $h = [string](Get-JsonValue $instHit[0] 'hash' '')
            if ($h) { return $h }
        }
        return ''
    }
    return ''
}

function Get-DeployHistory {
    # Обновления рабочей базы, после которых база осталась обновлённой (deploy.json, у старых запусков - summary.txt
    # и резервные копии в before\). Новые сверху.
    $list = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $deployRoot)) { return $list.ToArray() }
    foreach ($dir in @(Get-ChildItem -LiteralPath $deployRoot -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending)) {
        $jsonFile = Join-Path $dir.FullName 'deploy.json'
        $record = $null
        if (Test-Path -LiteralPath $jsonFile) {
            try { $record = (Get-Content -LiteralPath $jsonFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { $record = $null }
            # Прерванное (после разбора при старте deploy - 'interrupted') тоже в списке: откат вернёт то, что успело.
            if ($null -eq $record -or -not (Get-JsonValue $record 'outcome' '')) { continue }
            if ($record.outcome -eq 'failed') {
                # После частичного выпуска копии остаются у того запуска, который записывал объект.
                $saved = Get-JsonValue $record 'checkpoint' $null
                if (-not $saved -or $saved.runId -cne $dir.Name -or $saved.base -ine $record.base -or $saved.target -cne $record.target -or
                    $saved.step -notin @('applied','writing','written') -or @($saved.extensions | Where-Object stage -ne 'applied').Count) { continue }
                $record.extensions = @($saved.extensions)
                $record.processings = @(foreach ($item in $saved.processings) {
                    try { $stage = Resolve-ResumeProcessingStage $item $dir.Name } catch { continue }
                    if ($stage -eq 'written') { $item }
                })
                if ((@($record.extensions).Count + @($record.processings).Count) -eq 0) { continue }
            }
            elseif ($record.outcome -notin @('updated', 'interrupted', 'actionsFailed', 'checksFailed')) { continue }
            if ([string](Get-JsonValue $record 'base' '') -ne $script:ProdBase) { continue }
        }
        else {
            # Запуск до deploy.json: что откатывать, видно по резервным копиям before\<рабочая>_<расширение>_<дата>.cfe.
            $summaryFile = Join-Path $dir.FullName 'summary.txt'
            if (-not (Test-Path -LiteralPath $summaryFile)) { continue }
            $summaryText = [System.IO.File]::ReadAllText($summaryFile)
            if ($summaryText -notmatch 'Итог: обновлено') { continue }
            $extensionsList = @()
            foreach ($name in $deployExtensions) {
                $backupFile = @(Get-ChildItem -LiteralPath (Join-Path $dir.FullName 'before') -Filter ("{0}_{1}_*.cfe" -f $script:ProdBase, $name) -File -ErrorAction SilentlyContinue | Select-Object -First 1)
                if ($summaryText -match [regex]::Escape([string]$name)) {
                    $backupPath = ''
                    if ($backupFile.Count -gt 0) { $backupPath = 'before\' + $backupFile[0].Name }
                    $extensionsList += [pscustomobject]@{ name = [string]$name; status = ''; backup = $backupPath; oldVersion = ''; newVersion = '' }
                }
            }
            $record = [pscustomobject]@{ runId = $dir.Name; time = ([datetime]::ParseExact($dir.Name, 'yyyyMMdd-HHmmss', $null)).ToString('yyyy-MM-ddTHH:mm:ss')
                base = $script:ProdBase; mode = ''; outcome = 'updated'; rollbackOf = ''; user = ''; gate = $null; riskAccepted = $false; risks = @()
                extensions = $extensionsList; processings = @(); light = @(); article = '' }
        }
        $record | Add-Member -NotePropertyName Dir -NotePropertyValue $dir.FullName -Force
        $list.Add($record)
    }
    return $list.ToArray()
}

function Resolve-ProcessingEventLogDays {
    # Авто-глубина ЖР: сколько дней рабочая база не обновлялась (минимум 1, без истории 5, верхний порог 90).
    $raw = [string]$processingEventLogDaysSetting
    $parsed = 0
    if ($raw -and [int]::TryParse($raw.Trim(), [ref]$parsed)) {
        return $(if ($parsed -le 0) { 0 } else { $parsed })
    }
    $targetVar = Get-Variable -Name deployTarget -ErrorAction SilentlyContinue
    $targetId = if ($null -ne $targetVar -and $null -ne $targetVar.Value) { [string]$targetVar.Value.Identity } else { '' }
    $lastAt = $null
    foreach ($rec in @(Get-DeployHistory)) {
        if ([string](Get-JsonValue $rec 'mode' '') -eq 'rollback') { continue }
        $recTarget = [string](Get-JsonValue $rec 'target' '')
        if ($targetId -and $recTarget -and $recTarget -cne $targetId) { continue }
        $timeText = [string](Get-JsonValue $rec 'time' '')
        if ($timeText) {
            try { $lastAt = [datetime]::Parse($timeText, [System.Globalization.CultureInfo]::InvariantCulture); break } catch { }
        }
        $rid = [string](Get-JsonValue $rec 'runId' '')
        if ($rid -match '^\d{8}-\d{6}$') {
            try { $lastAt = [datetime]::ParseExact($rid, 'yyyyMMdd-HHmmss', $null); break } catch { }
        }
    }
    $days = 5
    $reason = 'история обновлений не найдена'
    if ($null -ne $lastAt) {
        $daysSince = ([datetime]::Today - $lastAt.Date).Days
        $days = [Math]::Min(90, [Math]::Max(1, $daysSince))
        $reason = "последнее обновление $($lastAt.ToString('yyyy-MM-dd'))"
    }
    if ($script:LastLoggedEventLogDays -ne $days) {
        $script:LastLoggedEventLogDays = $days
        Write-RunLog ("ЖР обработок: глубина {0} дн. ({1})" -f $days, $reason)
    }
    return $days
}

function Get-DeployModeText {
    param($Record)
    $mode = [string](Get-JsonValue $Record 'mode' '')
    $names = @{ '1' = 'все из temp'; '2' = 'выбранные из temp'; 'epf' = 'только внешние обработки'; 'actions' = 'проверенные действия'; 'resume-cards' = 'оставшиеся обработки выпуска'; 'asis' = 'как есть'; 'rollback' = 'откат'; 'prepared' = 'подготовленным' }
    if ($names.ContainsKey($mode)) { return $names[$mode] }
    return 'обновление'
}

function Get-DeployLabel {
    # Строка списка откатов: когда, сколько расширений и обработок, как обновляли, чем кончился лёгкий прогон.
    param($Record)
    $when = [datetime]::ParseExact([string]$Record.runId, 'yyyyMMdd-HHmmss', $null)
    $extCount = @(Get-JsonValue $Record 'extensions' @()).Count
    $epfCount = @(Get-JsonValue $Record 'processings' @()).Count
    $light = @(Get-JsonValue $Record 'light' @())
    $lightText = 'лёгкий прогон: нет данных'
    if ($light.Count -gt 0) {
        $bad = @($light | Where-Object { $_.status -eq 'FAIL' }).Count
        $warn = @($light | Where-Object { $_.status -eq 'WARN' }).Count
        if ($bad -gt 0) { $lightText = "лёгкий прогон: красного $bad" }
        elseif ($warn -gt 0) { $lightText = "лёгкий прогон: жёлтого $warn" }
        else { $lightText = 'лёгкий прогон: зелёный' }
    }
    $flag = ''
    if ([bool](Get-JsonValue $Record 'riskAccepted' $false)) { $flag = ', НЕСМОТРЯ НА ГЕЙТ' }
    if ([string](Get-JsonValue $Record 'outcome' '') -eq 'interrupted') { $flag += ', ПРЕРВАНО' }
    if ([string](Get-JsonValue $Record 'outcome' '') -eq 'failed') { $flag += ', ПРИМЕНЕНО ЧАСТИЧНО' }
    return ("{0:dd.MM.yyyy HH:mm}  расширений {1}, обработок {2}  ({3}{4}; {5})" -f $when, $extCount, $epfCount, (Get-DeployModeText $Record), $flag, $lightText)
}

function Get-DeployDetailLines {
    # Подробно об обновлении: расширения и обработки раздельно, резервные копии, гейт, лёгкий прогон, что после.
    param($Record, [object[]]$History)
    $lines = New-Object System.Collections.Generic.List[string]
    $when = [datetime]::ParseExact([string]$Record.runId, 'yyyyMMdd-HHmmss', $null)
    $lines.Add(("Обновление {0} от {1:dd.MM.yyyy HH:mm} ({2})" -f $script:ProdBase, $when, (Get-DeployModeText $Record)))
    $user = [string](Get-JsonValue $Record 'user' '')
    if ($user) { $lines.Add("Выполнил: $user") }
    $origin = [string](Get-JsonValue $Record 'resumeOf' '')
    if ($origin) { $lines.Add(("Продолжение выпуска {0}. Здесь перечислены записи этой попытки. Для полного отката выбирай попытки от последней к исходной." -f $origin)) }
    $rollbackOf = [string](Get-JsonValue $Record 'rollbackOf' '')
    if ($rollbackOf) { $lines.Add("Это был откат к состоянию до обновления $rollbackOf") }
    $lines.Add("Папка: $($Record.Dir)")
    $lines.Add('')

    $extensions = @(Get-JsonValue $Record 'extensions' @())
    $lines.Add(("РАСШИРЕНИЯ ({0})" -f $extensions.Count))
    if ($extensions.Count -eq 0) { $lines.Add('  нет') }
    foreach ($item in $extensions) {
        $versions = ''
        if ($item.oldVersion -or $item.newVersion) { $versions = ("  версия {0} -> {1}" -f $item.oldVersion, $item.newVersion) }
        $backupText = 'резервной копии нет: расширения до обновления не было, откатом не удаляется'
        if ($item.backup) {
            $backupPath = Join-Path $Record.Dir $item.backup
            if (Test-Path -LiteralPath $backupPath) { $backupText = "откат вернёт резервную копию $($item.backup)" }
            else { $backupText = "РЕЗЕРВНОЙ КОПИИ НЕТ НА ДИСКЕ: $($item.backup)" }
        }
        $lines.Add(("  - {0}{1}" -f $item.name, $versions))
        $lines.Add(("      {0}" -f $backupText))
    }
    $lines.Add('')
    $processings = @(Get-JsonValue $Record 'processings' @())
    $lines.Add(("ВНЕШНИЕ ОБРАБОТКИ ({0})" -f $processings.Count))
    if ($processings.Count -eq 0) { $lines.Add('  нет: в этом обновлении обработки не менялись') }
    foreach ($item in $processings) {
        $title = [string](Get-JsonValue $item 'title' '')
        $label = [string]$item.name
        if ($title) { $label = '{0} ({1})' -f $item.name, $title }
        $oldVersion = [string](Get-JsonValue $item 'oldVersion' '')
        $newVersion = [string](Get-JsonValue $item 'newVersion' '')
        if ($oldVersion -or $newVersion) { $label += ("  версия {0} -> {1}" -f $oldVersion, $newVersion) }
        $lines.Add(("  - {0}" -f $label))
        $backup = [string](Get-JsonValue $item 'backup' '')
        $file = [string](Get-JsonValue $item 'file' '')
        $backupText = 'прежней версии нет и новой не отмечена: откатом не трогается'
        if ([string](Get-JsonValue $item 'action' '') -eq 'unregister') {
            if ($file -and (Test-Path -LiteralPath (Join-Path $Record.Dir $file))) { $backupText = "была снята из справочника; откат запишет её снова из $file" }
            else { $backupText = 'была снята из справочника; файла для отката нет' }
        }
        elseif ($backup) {
            if (Test-Path -LiteralPath (Join-Path $Record.Dir $backup)) { $backupText = "откат вернёт прежнюю версию $backup" }
            else { $backupText = "РЕЗЕРВНОЙ КОПИИ НЕТ НА ДИСКЕ: $backup" }
        }
        elseif ([string](Get-JsonValue $item 'isNew' '') -eq 'yes') { $backupText = 'новая: откат снимет её из справочника (публикация «Отключена», пометка удаления)' }
        $lines.Add(("      {0}" -f $backupText))
    }
    $lines.Add('')

    $gate = Get-JsonValue $Record 'gate' $null
    if ($null -ne $gate) { $lines.Add(("Гейт перед обновлением: прогон {0}, вердикт {1}" -f (Get-JsonValue $gate 'run' ''), (Get-JsonValue $gate 'verdict' ''))) }
    if ([bool](Get-JsonValue $Record 'riskAccepted' $false)) {
        $lines.Add(("ОБНОВЛЯЛИ НЕСМОТРЯ НА ГЕЙТ: {0}" -f (@(Get-JsonValue $Record 'risks' @()) -join '; ')))
        $reasonText = [string](Get-JsonValue $Record 'riskReason' '')
        if (-not $reasonText) { $reasonText = 'не записана' }
        $lines.Add(("Причина выпуска: {0}" -f $reasonText))
    }
    $light = @(Get-JsonValue $Record 'light' @())
    $lines.Add('Лёгкий прогон после обновления:')
    if ($light.Count -eq 0) { $lines.Add('  нет данных') }
    foreach ($item in $light) { $lines.Add(("  [{0}] {1}: {2}" -f $item.status, $item.name, $item.text)) }
    $plainRecord = Get-JsonValue $Record 'plainLogin' $null
    if ($null -ne $plainRecord) { $lines.Add(("Вход без кода разрешения после снятия блокировок: [{0}] {1}" -f (Get-JsonValue $plainRecord 'status' ''), (Get-JsonValue $plainRecord 'text' ''))) }
    $downtimeRecord = Get-JsonValue $Record 'downtimeSec' $null
    if ($null -ne $downtimeRecord) {
        $lines.Add(("Простой базы: {0} мин {1:00} с (вход закрыт {2}, открыт {3})" -f [int][Math]::Floor([int]$downtimeRecord / 60), ([int]$downtimeRecord % 60),
                (Get-JsonValue $Record 'closedAt' ''), (Get-JsonValue $Record 'openedAt' '')))
    }
    $article = [string](Get-JsonValue $Record 'article' '')
    if ($article) { $lines.Add("Отчёт: $article") }

    # Что было после: откат вернёт и их изменения по тем же расширениям.
    $names = @($extensions | ForEach-Object { [string]$_.name })
    $later = @($History | Where-Object { [string]$_.runId -gt [string]$Record.runId -and @(@(Get-JsonValue $_ 'extensions' @()) | Where-Object { $names -contains [string]$_.name }).Count -gt 0 })
    if ($later.Count -gt 0) {
        $lines.Add('')
        $lines.Add(("ПОСЛЕ ЭТОГО ТЕ ЖЕ РАСШИРЕНИЯ ОБНОВЛЯЛИ ЕЩЁ {0} РАЗ: откат уберёт и эти изменения" -f $later.Count))
        foreach ($item in $later) { $lines.Add(('  ' + (Get-DeployLabel $item))) }
    }
    return $lines.ToArray()
}

function Get-ExtensionData {
    # Расширение рабочей (или любой) базы в файл .cfe через внешнее соединение; не вышло - конфигуратором.
    param([string]$BaseName, [string]$User, [string]$Password, [string]$Name, [string]$Path)
    $connector = $null
    $connection = $null
    try {
        $connector = New-V8Connector
        $connection = $connector.Connect((Get-ComConnectionLine $BaseName $User $Password))
        $list = $connection.ConfigurationExtensions.Get($connection.NewObject('Structure'), $connection.ConfigurationExtensionsSource.Database)
        for ($i = 0; $i -lt [int]$list.Count(); $i++) {
            $extension = $list.Get($i)
            if ([string]$extension.Name -ne $Name) { continue }
            $extension.GetData().Write($Path)
            break
        }
    }
    catch { Write-RunLog ("Расширение {0} из {1} через COM не получено: {2}" -f $Name, $BaseName, $_.Exception.Message) }
    finally {
        if ($null -ne $connection) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($connection) } catch { } }
        if ($null -ne $connector) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($connector) } catch { } }
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    }
    if (Test-Path -LiteralPath $Path) { return $true }
    $result = Invoke-Designer -BaseName $BaseName -Command @('/DumpCfg', ('"{0}"' -f $Path), '-Extension', $Name) `
        -LogName ("pull_{0}.log" -f $Name) -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} из {1}" -f $Name, $BaseName)
    return ($result.ExitCode -eq 0 -and (Test-Path -LiteralPath $Path))
}

function New-ExportProcessingsTask {
    # Формирует фоновое задание COM-чтения обработок, расширений и (опционально) регистра выполненных действий за один сеанс.
    param(
        [string]$BaseName,
        [string]$User,
        [string]$Password,
        [string]$Dir,
        [switch]$All,
        [switch]$WithDates,
        [switch]$ForGit,
        [switch]$WithSchedules,
        [switch]$WithExtensionStates,
        [switch]$HashesOnly,
        [switch]$SkipProcessings,
        [string]$CacheDir = '',
        [string]$ReadActionRegister = '',
        [string[]]$ActionIds = @(),
        [int]$EventLogDays = -1
    )
    if ($EventLogDays -lt 0) {
        $EventLogDays = if (($All -or $WithDates) -and -not $HashesOnly -and -not $SkipProcessings) { Resolve-ProcessingEventLogDays } else { 0 }
    }
    if (-not $HashesOnly -and -not $SkipProcessings) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
    if ($CacheDir -and -not $HashesOnly -and -not $SkipProcessings) { New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null }
    $reader = {
        param(
            [string]$Line,
            [string]$Dir,
            [string]$FakeScript,
            [string]$FakeFile,
            [bool]$All,
            [bool]$ReadDates,
            [string[]]$ExcludedProcessings,
            [bool]$WithSchedules,
            [bool]$ReadExtensions,
            [bool]$HashesOnly,
            [bool]$SkipProcessings,
            [string]$CacheDir,
            [string]$ActionRegister,
            [string[]]$ActionIds,
            [int]$EventLogDays
        )
        if ($FakeScript) { . $FakeScript; $connector = New-FakeComConnector $FakeFile }
        else { $connector = New-Object -ComObject V83.COMConnector }
        $member = {
            param($Object, [string]$Name, [object[]]$Arguments = $null)
            if ($null -eq $Object) { throw ("нет объекта, у которого брать «{0}»" -f $Name) }
            if ([Runtime.InteropServices.Marshal]::IsComObject($Object)) {
                $flags = [System.Reflection.BindingFlags]::GetProperty
                $raw = $null
                if ($null -ne $Arguments) {
                    $flags = [System.Reflection.BindingFlags]::InvokeMethod
                    $raw = New-Object 'object[]' $Arguments.Count
                    for ($k = 0; $k -lt $Arguments.Count; $k++) { if ($null -ne $Arguments[$k]) { $raw[$k] = $Arguments[$k].PSObject.BaseObject } }
                }
                $comType = [type]::GetType('System.__ComObject')
                if ($null -eq $comType) { $comType = $Object.GetType() }
                return , ($comType.InvokeMember($Name, $flags, $null, $Object, $raw))
            }
            if ($null -ne $Arguments) { return , ($Object.$Name.Invoke($Arguments)) }
            return , ($Object.$Name)
        }
        $connection = $null
        $found = New-Object System.Collections.Generic.List[object]
        $extItems = @{}
        $extOk = $false
        $extError = ''
        $actionDone = @{}
        $actionDoneOk = $false
        $eventLogSince = ''
        try {
            try { $connection = $connector.Connect($Line) }
            catch {
                $connectError = $_.Exception
                while ($null -ne $connectError.InnerException) { $connectError = $connectError.InnerException }
                throw ([string]$connectError.Message)
            }
            # Читаем расширения первыми в сеансе: контракты (emergency-stop-com) опираются на чтение расширений до обработок.
            if ($ReadExtensions -and $null -ne $connection) {
                try {
                    $manager = $null
                    $managerError = ''
                    foreach ($managerName in @('ConfigurationExtensions', 'РасширенияКонфигурации')) {
                        try { $manager = & $member $connection $managerName }
                        catch { $manager = $null; $managerError = [string]$_.Exception.Message }
                        if ($null -ne $manager) { break }
                    }
                    if ($null -eq $manager) {
                        if (-not $managerError) { $managerError = 'свойство пустое' }
                        throw ('расширения не прочитаны: РасширенияКонфигурации недоступны через внешнее соединение: {0} (диагностика - .\deploy.ps1 -ComCheck)' -f $managerError)
                    }
                    $list = $null
                    $source = $null
                    try { $source = & $member (& $member $connection 'ConfigurationExtensionsSource') 'Database' } catch { $source = $null }
                    if ($null -ne $source) { try { $list = & $member $manager 'Get' @((& $member $connection 'NewObject' @('Structure')), $source) } catch { $list = $null } }
                    if ($null -eq $list) { $list = & $member $manager 'Get' @() }
                    if ($null -eq $list) { throw 'расширения не прочитаны: РасширенияКонфигурации.Получить() вернул пусто' }
                    $extCount = [int](& $member $list 'Count' @())
                    for ($ei = 0; $ei -lt $extCount; $ei++) {
                        $extension = & $member $list 'Get' @($ei)
                        $extHash = ''
                        try { $extHash = [string](& $member $connection 'Base64String' @((& $member $extension 'HashSum'))) } catch { $extHash = '' }
                        $extItems[[string](& $member $extension 'Name')] = [pscustomobject]@{ Version = [string](& $member $extension 'Version'); Hash = $extHash }
                    }
                    $extOk = $true
                }
                catch {
                    $extOk = $false
                    $extItems = @{}
                    $extError = [string]$_.Exception.Message
                }
            }
            if (-not $SkipProcessings) {
                $query = $connection.NewObject('Query')
                $queryText = 'ВЫБРАТЬ Спр.Наименование КАК Title, Спр.ИмяОбъекта КАК ObjName, Спр.Версия КАК Version, ' +
                    'ПРЕДСТАВЛЕНИЕ(Спр.Вид) КАК Kind, Спр.ХранилищеОбработки КАК Storage, Спр.ПометкаУдаления КАК Deleted, ' +
                    'ПРЕДСТАВЛЕНИЕ(Спр.Публикация) КАК Use, Спр.БезопасныйРежим КАК SafeMode, Спр.Ссылка КАК Ref ' +
                    'ИЗ Справочник.ДополнительныеОтчетыИОбработки КАК Спр'
                if (-not $All) { $queryText += ' ГДЕ НЕ Спр.ПометкаУдаления' }
                $query.Text = $queryText
                $selection = $query.Execute().Select()
                $shaEnum = $null
                if ([Runtime.InteropServices.Marshal]::IsComObject($connection)) {
                    try {
                        $hashFunc = & $member $connection 'HashFunction'
                        $shaEnum = & $member $hashFunc 'SHA256'
                    } catch { $shaEnum = $null }
                }
                $sha = [System.Security.Cryptography.SHA256]::Create()
                try {
                    while ($selection.Next()) {
                        # Поля - по номеру (Получить(Индекс)) в порядке запроса: обращение по псевдониму через COM на
                        # рабочей дало «The property 'ObjName' cannot be found».
                        $title = [string]$selection.Get(0)
                        $objName = [string]$selection.Get(1)
                        $version = [string]$selection.Get(2)
                        $kind = [string]$selection.Get(3)
                        if (-not $objName -or $objName -in $ExcludedProcessings) { continue }
                        $extension = '.epf'
                        if ($kind -match 'тч[её]т') { $extension = '.erf' }
                        # ** Хлебников С.Ю. 20261124 Одно имя может относиться к нескольким карточкам.
                        $refId = [guid]::Parse([string]$connection.String($selection.Get(8).UUID())).ToString()
                        $refDir = Join-Path $Dir $refId
                        $file = Join-Path $refDir ($objName + $extension)
                        $entry = [pscustomobject]@{
                            ObjName = $objName; Title = $title; Version = $version; File = ''; Hash = ''; Kind = $kind
                            Deleted = [bool]$selection.Get(5); Use = [string]$selection.Get(6); SafeMode = [bool]$selection.Get(7); Ref = $refId
                            Targets = @(); TargetsError = ''; CardUpdatedAt = ''; CardDateSource = ''; FileUpdatedAt = ''; Schedules = @()
                        }
                        if ($All) { $found.Add($entry) }
                        # ** Хлебников С.Ю. 20261124 конец
                        $storage = $selection.Get(4)
                        if ($null -eq $storage -or $storage -is [System.DBNull]) { continue }
                        $data = $storage.Get()
                        if ($null -eq $data -or $data -is [System.DBNull]) { continue }
                        $hash = ''
                        if ($null -ne $shaEnum) {
                            try {
                                $hasher = & $member $connection 'NewObject' @('DataHashing', $shaEnum)
                                $null = & $member $hasher 'Append' @($data)
                                $sumData = & $member $hasher 'HashSum'
                                $hex = [regex]::Replace(([string](& $member $connection 'GetHexStringFromBinaryData' @($sumData))).ToUpperInvariant(), '[^0-9A-F]', '')
                                if ($hex.Length -eq 64) { $hash = [regex]::Replace($hex, '(..)(?!$)', '$1-') }
                            } catch { $hash = '' }
                        }
                        if ($HashesOnly) {
                            if (-not $hash) {
                                New-Item -ItemType Directory -Path $Dir -Force | Out-Null
                                $tmpFile = Join-Path $Dir ($refId + '.bin')
                                $data.Write($tmpFile)
                                if (-not (Test-Path -LiteralPath $tmpFile)) { continue }
                                $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($tmpFile)))
                                Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
                            }
                            $entry.Hash = $hash
                            if (-not $All) { $found.Add($entry) }
                            continue
                        }
                        New-Item -ItemType Directory -Path $refDir -Force | Out-Null
                        $cachedUsed = $false
                        $cacheFile = ''
                        if ($CacheDir -and $hash) {
                            $cacheFile = Join-Path $CacheDir ($hash.Replace('-', '').ToLowerInvariant() + '.bin')
                            if (Test-Path -LiteralPath $cacheFile) {
                                try {
                                    Copy-Item -LiteralPath $cacheFile -Destination $file -Force -ErrorAction Stop
                                    $cachedUsed = $true
                                } catch { $cachedUsed = $false }
                            }
                        }
                        if (-not $cachedUsed) {
                            $data.Write($file)
                            if (-not (Test-Path -LiteralPath $file)) { continue }
                            if (-not $hash) { $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($file))) }
                            if ($CacheDir -and $hash) {
                                $cacheFile = Join-Path $CacheDir ($hash.Replace('-', '').ToLowerInvariant() + '.bin')
                                if (-not (Test-Path -LiteralPath $cacheFile)) {
                                    try {
                                        if (-not (Test-Path -LiteralPath $CacheDir)) { New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null }
                                        $tmpCache = '{0}.{1}.tmp' -f $cacheFile, $PID
                                        Copy-Item -LiteralPath $file -Destination $tmpCache -Force -ErrorAction Stop
                                        if (-not (Test-Path -LiteralPath $cacheFile)) { Move-Item -LiteralPath $tmpCache -Destination $cacheFile -Force -ErrorAction SilentlyContinue }
                                        else { Remove-Item -LiteralPath $tmpCache -Force -ErrorAction SilentlyContinue }
                                    } catch { }
                                }
                            }
                        }
                        $entry.File = $file
                        $entry.Hash = $hash
                        if (-not $All) { $found.Add($entry) }
                    }
                }
                finally { $sha.Dispose() }
                # ** Хлебников С.Ю. 20261124 Читаем даты в той же базе, что и файлы; отсутствие права на ЖР допустимо.
                if ($ReadDates -and $found.Count) {
                    $byRef = @{}
                    foreach ($entry in $found) { $byRef[$entry.Ref] = $entry }
                    try {
                        $dates = $connection.NewObject('Query')
                        $dates.Text = 'ВЫБРАТЬ В.Объект, МАКСИМУМ(В.ДатаВерсии) КАК ДатаКарточки ИЗ РегистрСведений.ВерсииОбъектов КАК В ' +
                            'ГДЕ В.Объект ССЫЛКА Справочник.ДополнительныеОтчетыИОбработки СГРУППИРОВАТЬ ПО В.Объект'
                        $rows = $dates.Execute().Select()
                        while ($rows.Next()) {
                            $id = [string]$connection.String($rows.Get(0).UUID())
                            if ($byRef.ContainsKey($id)) {
                                $byRef[$id].CardUpdatedAt = ([datetime]$rows.Get(1)).ToString('yyyy-MM-ddTHH:mm:ss')
                                $byRef[$id].CardDateSource = 'БСП'
                            }
                        }
                    } catch { } # Регистр необязателен для других конфигураций.
                    if ($EventLogDays -gt 0) {
                        try {
                            $events = $connection.NewObject('ValueTable')
                            $filter = $connection.NewObject('Structure')
                            $kinds = $connection.NewObject('Array')
                            foreach ($kindName in @('_$Data$_.Update','_$Data$_.New','Gate.ProcessingFileChanged')) { [void]$kinds.Add($kindName) }
                            $filter.Insert('Событие', $kinds)
                            # PowerShell 5.1 получает свойства глобального контекста 1С через IDispatch.
                            if ($FakeScript) {
                                $meta = $connection.Metadata
                                $committed = 'Зафиксирована'
                            } else {
                                $comType = [type]::GetType('System.__ComObject')
                                $metadata = $comType.InvokeMember('Metadata','GetProperty',$null,$connection,$null)
                                $meta = $metadata.FindByFullName('Справочник.ДополнительныеОтчетыИОбработки')
                                $statuses = $comType.InvokeMember('СтатусТранзакцииЗаписиЖурналаРегистрации','GetProperty',$null,$connection,$null)
                                $committed = $comType.InvokeMember('Зафиксирована','GetProperty',$null,$statuses,$null)
                            }
                            $filter.Insert('Метаданные', $meta)
                            $filter.Insert('СтатусТранзакции', $committed)
                            $dayWindows = New-Object System.Collections.Generic.List[int]
                            foreach ($candidateDay in @($EventLogDays, 30, 7, 1)) {
                                if ($candidateDay -gt 0 -and $candidateDay -le $EventLogDays -and -not $dayWindows.Contains($candidateDay)) {
                                    $dayWindows.Add($candidateDay)
                                }
                            }
                            if ($dayWindows.Count -eq 0) { $dayWindows.Add($EventLogDays) }
                            $count = 0
                            foreach ($days in $dayWindows) {
                                $windowStart = [datetime]::Today.AddDays(-$days)
                                $filter.Insert('ДатаНачала', $windowStart)
                                $connection.UnloadEventLog($events, $filter, 'Дата,Событие,Данные,Комментарий', [Type]::Missing, 5001)
                                $count = $events.Count()
                                if ($count -le 5000) { $eventLogSince = $windowStart.ToString('yyyy-MM-ddTHH:mm:ss'); break }
                            }
                            $journal = @{}
                            if ($count -le 5000) {
                                for ($i = 0; $i -lt $count; $i++) {
                                    $eventRow = $events.Get($i)
                                    $id = [string]$connection.String($eventRow.Get(2).UUID())
                                    if (-not $byRef.ContainsKey($id)) { continue }
                                    if (-not $journal.ContainsKey($id)) { $journal[$id] = @{ FileAt=''; Hash=''; CardAt='' } }
                                    $at = ([datetime]$eventRow.Get(0)).ToString('yyyy-MM-ddTHH:mm:ss')
                                    $record = $journal[$id]
                                    if ($eventRow.Get(1) -eq 'Gate.ProcessingFileChanged') {
                                        $hash = [string]$eventRow.Get(3)
                                        if ($at -gt $record.FileAt) { $record.FileAt = $at; $record.Hash = $hash }
                                        elseif ($at -eq $record.FileAt -and $record.Hash -ne $hash) { $record.Hash = '' }
                                    } elseif ($at -gt $record.CardAt) { $record.CardAt = $at }
                                }
                                foreach ($id in $journal.Keys) {
                                    $entry = $byRef[$id]
                                    if ($entry.Hash -and $entry.Hash.Replace('-', '') -eq $journal[$id].Hash) {
                                        $entry.FileUpdatedAt = $journal[$id].FileAt
                                    }
                                    if ($journal[$id].CardAt -gt $entry.CardUpdatedAt) {
                                        $entry.CardUpdatedAt = $journal[$id].CardAt
                                        $entry.CardDateSource = 'ЖР'
                                    }
                                }
                            }
                        } catch { } # У пользователя сравнения может отсутствовать право на ЖР.
                    }
                    foreach ($entry in $found) {
                        if ($entry.CardUpdatedAt -gt $entry.FileUpdatedAt) { $entry.FileUpdatedAt = '' }
                    }
                }
                # ** Хлебников С.Ю. 20261124 конец
                if ($All -and $found.Count -gt 0) {
                    $targets = @{}
                    $targetsError = ''
                    try {
                        $targetQuery = $connection.NewObject('Query')
                        $targetQuery.Text = 'ВЫБРАТЬ Назн.Ссылка КАК Ref, Назн.ОбъектНазначения.ПолноеИмя КАК Target ' +
                            'ИЗ Справочник.ДополнительныеОтчетыИОбработки.Назначение КАК Назн'
                        $targetSelection = $targetQuery.Execute().Select()
                        while ($targetSelection.Next()) {
                            $refId = [string]$connection.String($targetSelection.Get(0).UUID())
                            $target = [string]$targetSelection.Get(1)
                            if (-not $target) { continue }
                            if (-not $targets.ContainsKey($refId)) { $targets[$refId] = New-Object System.Collections.Generic.List[string] }
                            if (-not $targets[$refId].Contains($target)) { $targets[$refId].Add($target) }
                        }
                    }
                    catch { $targetsError = [string]$_.Exception.Message }
                    foreach ($entry in $found) {
                        if ($targetsError) { $entry.TargetsError = $targetsError }
                        elseif ($targets.ContainsKey($entry.Ref)) { $entry.Targets = @($targets[$entry.Ref] | Sort-Object) }
                    }
                }
                if ($WithSchedules -and $found.Count) {
                    $schedulesByRef = @{}
                    $comTypeSch = [type]::GetType('System.__ComObject')
                    try {
                        $schQuery = $connection.NewObject('Query')
                        $schQuery.Text = 'ВЫБРАТЬ К.Ссылка, К.Идентификатор, К.Представление, К.РегламентноеЗаданиеGUID ' +
                            'ИЗ Справочник.ДополнительныеОтчетыИОбработки.Команды КАК К ' +
                            'ГДЕ К.ВариантЗапуска = ЗНАЧЕНИЕ(Перечисление.СпособыВызоваДополнительныхОбработок.ВызовСерверногоМетода)'
                        $schSelection = $schQuery.Execute().Select()
                        $rjMgr = $null
                        if ($FakeScript) { $rjMgr = $connection.ScheduledJobs }
                        else { $rjMgr = $comTypeSch.InvokeMember('РегламентныеЗадания', 'GetProperty', $null, $connection, $null) }
                        while ($schSelection.Next()) {
                            $refId = [string]$connection.String($schSelection.Get(0).UUID())
                            $cmdId = [string]$schSelection.Get(1)
                            $cmdPres = [string]$schSelection.Get(2)
                            $jobGuid = $schSelection.Get(3)
                            if (-not $cmdId -or $null -eq $jobGuid) { continue }
                            $job = $null
                            if ($FakeScript) {
                                if ($null -ne $rjMgr) { $job = $rjMgr.FindByUUID($jobGuid) }
                                if ($null -ne $job) {
                                    $schedObj = $job.Schedule
                                    $schedItem = [pscustomobject]@{
                                        commandId = $cmdId; presentation = $cmdPres; enabled = [bool]$job.Enabled
                                        scheduleData = [string]$connection.ValueToStringInternal($schedObj)
                                        scheduleText = [string]$connection.String($schedObj)
                                    }
                                    if (-not $schedulesByRef.ContainsKey($refId)) { $schedulesByRef[$refId] = New-Object System.Collections.Generic.List[object] }
                                    $schedulesByRef[$refId].Add($schedItem)
                                }
                            }
                            else {
                                $job = $comTypeSch.InvokeMember('НайтиПоУникальномуИдентификатору', 'InvokeMethod', $null, $rjMgr, @($jobGuid))
                                if ($null -ne $job) {
                                    $schedObj = $comTypeSch.InvokeMember('Расписание', 'GetProperty', $null, $job, $null)
                                    $enabledVal = [bool]($comTypeSch.InvokeMember('Использование', 'GetProperty', $null, $job, $null))
                                    $schedItem = [pscustomobject]@{
                                        commandId = $cmdId; presentation = $cmdPres; enabled = $enabledVal
                                        scheduleData = [string]$connection.ValueToStringInternal($schedObj)
                                        scheduleText = [string]$connection.String($schedObj)
                                    }
                                    if (-not $schedulesByRef.ContainsKey($refId)) { $schedulesByRef[$refId] = New-Object System.Collections.Generic.List[object] }
                                    $schedulesByRef[$refId].Add($schedItem)
                                }
                            }
                        }
                    }
                    catch { }
                    foreach ($entry in $found) {
                        if ($schedulesByRef.ContainsKey($entry.Ref)) { $entry.Schedules = @($schedulesByRef[$entry.Ref].ToArray()) }
                    }
                }
            }
            if ($ActionRegister -and $ActionRegister -cmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') {
                try {
                    if (@($ActionIds).Count -gt 0) {
                        $qText = "ВЫБРАТЬ ПЕРВЫЕ 1 Выполненные.Действие ИЗ РегистрСведений.$ActionRegister КАК Выполненные ГДЕ Выполненные.Действие = &Действие"
                        foreach ($aid in $ActionIds) {
                            if (-not $aid) { continue }
                            $aq = & $member $connection 'NewObject' @('Query', $qText)
                            $null = & $member $aq 'SetParameter' @('Действие', $aid)
                            $ares = & $member $aq 'Execute' @()
                            if (-not (& $member $ares 'IsEmpty' @())) { $actionDone[$aid] = $true }
                        }
                        $actionDoneOk = $true
                    }
                    else {
                        $regMeta = & $member $connection 'Metadata'
                        $regColl = & $member $regMeta 'InformationRegisters'
                        if ($null -ne (& $member $regColl 'Find' @($ActionRegister))) {
                            $qText = "ВЫБРАТЬ РАЗЛИЧНЫЕ Выполненные.Действие КАК Действие ИЗ РегистрСведений.$ActionRegister КАК Выполненные"
                            $aq = & $member $connection 'NewObject' @('Query', $qText)
                            $ares = & $member $aq 'Execute' @()
                            $arows = & $member $ares 'Select' @()
                            while (& $member $arows 'Next' @()) {
                                $aid = [string](& $member $arows 'Действие')
                                if ($aid) { $actionDone[$aid] = $true }
                            }
                        }
                        $actionDoneOk = $true
                    }
                }
                catch {
                    $actionDoneOk = $false
                    $actionDone = @{}
                }
            }
        }
        finally {
            foreach ($comObject in @($connection, $connector)) {
                if ($null -ne $comObject -and [Runtime.InteropServices.Marshal]::IsComObject($comObject)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject) }
            }
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
        }
        return [pscustomobject]@{
            Items = @($found.ToArray()); Extensions = $extItems; ExtensionsOk = $extOk; ExtensionsError = $extError
            ActionDone = $actionDone; ActionDoneOk = $actionDoneOk; EventLogSince = $eventLogSince
        }
    }
    $progressTitle = "Читаю внешние отчёты и обработки из $BaseName"
    if ($ForGit) { $progressTitle += ' для сверки с Git' }
    $taskArgs = @(
        (Get-ComConnectionLine $BaseName $User $Password),
        $Dir,
        $script:FakeComScript,
        [string]$env:CI_FAKE_COM,
        [bool]$All,
        [bool]($All -or $WithDates),
        $excludedProcessings,
        [bool]$WithSchedules,
        [bool]$WithExtensionStates,
        [bool]$HashesOnly,
        [bool]$SkipProcessings,
        [string]$CacheDir,
        [string]$ReadActionRegister,
        @($ActionIds),
        [int]$EventLogDays
    )
    return [pscustomobject]@{
        BaseName = $BaseName; Password = $Password; ProgressTitle = $progressTitle
        ExpectStructured = $true
        Task = @{ Script = $reader; Arguments = $taskArgs; Title = ("Выгрузить обработки {0}" -f $BaseName) }
    }
}

function Complete-ExportProcessingsCall {
    param($Descriptor, $Call)
    $message = $Call.Error
    if ($Descriptor.Password -and $message) { $message = $message.Replace($Descriptor.Password, '***') }
    if (-not $Call.Ok) {
        if (-not $message) { $message = 'внешнее соединение ничего не вернуло' }
        Write-RunLog ("Обработки {0} через COM не выгружены: {1}" -f $Descriptor.BaseName, $message)
        return [pscustomobject]@{
            Ok = $false; Error = $message; Items = @(); Extensions = @{}; ExtensionsOk = $false
            ExtensionsError = $message; ActionDone = @{}; ActionDoneOk = $false; EventLogSince = ''
        }
    }
    if ($null -ne $Call.Result -and $null -ne $Call.Result.PSObject.Properties['Items']) {
        $items = @($Call.Result.Items | Where-Object { $null -ne $_ })
        $extItems = if ($Call.Result.Extensions -is [hashtable]) { $Call.Result.Extensions } else { @{} }
        $extOk = [bool]$Call.Result.ExtensionsOk
        $extErr = [string](Get-JsonValue $Call.Result 'ExtensionsError' '')
        if ($Descriptor.Password -and $extErr) { $extErr = $extErr.Replace($Descriptor.Password, '***') }
        $actDone = if ($Call.Result.ActionDone -is [hashtable]) { $Call.Result.ActionDone } else { @{} }
        $actDoneOk = [bool](Get-JsonValue $Call.Result 'ActionDoneOk' $false)
        $evSince = [string](Get-JsonValue $Call.Result 'EventLogSince' '')
        if ($extOk) { Write-RunLog ("Расширения {0} через COM (вместе с обработками): {1}" -f $Descriptor.BaseName, (@($extItems.Keys | Sort-Object) -join ', ')) }
        elseif ($extErr) { Write-RunLog ("Расширения {0} через COM не прочитаны: {1}" -f $Descriptor.BaseName, $extErr) }
        return [pscustomobject]@{
            Ok = $true; Error = ''; Items = $items; Extensions = $extItems; ExtensionsOk = $extOk
            ExtensionsError = $extErr; ActionDone = $actDone; ActionDoneOk = $actDoneOk; EventLogSince = $evSince
        }
    }
    $items = @($Call.Result | Where-Object { $null -ne $_ })
    return [pscustomobject]@{
        Ok = $true; Error = ''; Items = $items; Extensions = @{}; ExtensionsOk = $false
        ExtensionsError = ''; ActionDone = @{}; ActionDoneOk = $false; EventLogSince = ''
    }
}

function Export-Processings {
    # Внешние обработки и отчёты базы (справочник ДополнительныеОтчетыИОбработки) в файлы папки Dir или только хеши (-HashesOnly).
    param(
        [string]$BaseName, [string]$User, [string]$Password, [string]$Dir,
        [switch]$All, [switch]$WithDates, [switch]$ForGit, [switch]$WithSchedules, [switch]$WithExtensionStates,
        [switch]$HashesOnly, [switch]$SkipProcessings, [string]$CacheDir = '',
        [string]$ReadActionRegister = '', [string[]]$ActionIds = @(), [int]$EventLogDays = -1
    )
    $desc = New-ExportProcessingsTask @PSBoundParameters
    $call = Invoke-UiBackground -ProgressTitle $desc.ProgressTitle -Script $desc.Task.Script -Arguments $desc.Task.Arguments `
        -Title $desc.Task.Title -TimeoutSec ($comTimeoutSec * 3)
    return (Complete-ExportProcessingsCall -Descriptor $desc -Call $call)
}

function Export-ProcessingsPair {
    # Параллельное чтение temp и рабочей баз через COM за один интервал ожидания.
    param([hashtable]$TempParams, [hashtable]$ProdParams, [string]$ProgressTitle = '')
    if (-not $TempParams.ContainsKey('EventLogDays') -and -not $ProdParams.ContainsKey('EventLogDays')) {
        $autoDays = Resolve-ProcessingEventLogDays
        $TempParams = $TempParams.Clone(); $TempParams['EventLogDays'] = $autoDays
        $ProdParams = $ProdParams.Clone(); $ProdParams['EventLogDays'] = $autoDays
    }
    $tDesc = New-ExportProcessingsTask @TempParams
    $pDesc = New-ExportProcessingsTask @ProdParams
    if (-not $ProgressTitle) { $ProgressTitle = ("Читаю расширения и обработки {0} и {1}" -f $tDesc.BaseName, $pDesc.BaseName) }
    $calls = @(Invoke-UiBackgroundGroup -Tasks @($tDesc.Task, $pDesc.Task) -TimeoutSec ($comTimeoutSec * 3) -ProgressTitle $ProgressTitle)
    return [pscustomobject]@{
        Temp = (Complete-ExportProcessingsCall -Descriptor $tDesc -Call $calls[0])
        Prod = (Complete-ExportProcessingsCall -Descriptor $pDesc -Call $calls[1])
    }
}

function Invoke-ProdClient {
    # Тонкий клиент рабочей базы с внешней обработкой; ждём файл $DoneFile не дольше $TimeoutSec.
    # StartFile - отметка «обработка открылась и поняла параметр запуска»: нет её за StartTimeoutSec - дальше не ждём
    # (вход не удался или сборка обработки этого режима не знает); в ответе Started.
    # NoUnlockCode - вход как у пользователя, без кода разрешения (/UC): проверка, что база открыта.
    param([string]$Epf, [string]$Parameter, [string]$DoneFile, [int]$TimeoutSec, [string]$Title, [string]$StartFile = '', [int]$StartTimeoutSec = 0, [switch]$NoUnlockCode, $CanaryProfile = $null)
    if ($null -ne $CanaryProfile -and $CanaryProfile.Mode -ne 'DeployAdmin') {
        $connection = @(Get-ConnectionArgs -BaseName $script:ProdBase -User '' -Password '' -NoUnlockCode:$NoUnlockCode) + @(Get-GateCanaryAuthArgs $CanaryProfile)
    } else {
        $connection = @(Get-ConnectionArgs -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -NoUnlockCode:$NoUnlockCode)
    }
    $argList = @('ENTERPRISE') + $connection + @(
        '/DisableStartupDialogs', '/DisableStartupMessages', '/Execute', ('"{0}"' -f $Epf), ('/C"{0}"' -f $Parameter))
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f (Format-GateCanaryCommand $argList))
    Write-Host ("  ...  {0}: начато в {1}, жду не дольше {2} мин" -f $Title, (Get-Date -Format 'HH:mm:ss'), [int]($TimeoutSec / 60)) -ForegroundColor DarkGray
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Test-UiStop
    $process = Start-Process -FilePath $script:V8C -ArgumentList $argLine -PassThru
    Register-UiProcess $process
    $null = $process.Handle
    # Строка хода. У самопроверки - настоящая полоса по заданиям: последняя часть журнала в папке итога.
    $outDir = Split-Path -Parent $DoneFile
    $nextLook = 0
    $done = -1
    $total = 0
    $detail = ''
    while ($watch.Elapsed.TotalSeconds -lt $TimeoutSec -and -not (Test-Path -LiteralPath $DoneFile) -and -not $process.HasExited) {
        if ($StartFile -and $StartTimeoutSec -gt 0 -and $watch.Elapsed.TotalSeconds -ge $StartTimeoutSec -and -not (Test-Path -LiteralPath $StartFile)) { break }
        if ($watch.Elapsed.TotalSeconds -ge $nextLook) {
            $nextLook = $watch.Elapsed.TotalSeconds + 3
            $last = @(Get-ChildItem -LiteralPath $outDir -Filter 'p*.txt' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^p\d{6}\.txt$' } | Sort-Object Name | Select-Object -Last 1)
            if ($last.Count -gt 0) {
                try {
                    $header = @{}
                    $blocks = New-Object System.Collections.Generic.List[string]
                    foreach ($line in [System.IO.File]::ReadAllLines($last[0].FullName, [System.Text.Encoding]::UTF8)) {
                        $clean = $line.TrimStart([char]0xFEFF)
                        if ($clean -eq '@@journal') { break }
                        $position = $clean.IndexOf('=')
                        if (-not $clean.StartsWith('@@') -or $position -le 2) { continue }
                        if ($clean.StartsWith('@@block=')) { $blocks.Add($clean.Substring($position + 1)); continue }
                        $header[$clean.Substring(2, $position - 2)] = $clean.Substring($position + 1)
                    }
                    if ($header.ContainsKey('n') -and $header.ContainsKey('total')) {
                        $done = [int]$header['n']
                        $total = [int]$header['total']
                        $detail = 'задание {0} из {1}: {2}' -f ($done + 1), $total, $header['title']
                    }
                    # Шаги самопроверки - вторым трубопроводом в ci.exe.
                    if ($blocks.Count -gt 0) { Send-UiSubPlan -Title $Title -Current ([string]$header['step']) -Task ([string]$header['title']) -Blocks $blocks.ToArray() }
                }
                catch { }
            }
        }
        Write-UiProgress -Title $Title -Elapsed $watch.Elapsed.TotalSeconds -Expected (Get-StatPlan $Title) -Done $done -Total $total -Detail $detail
        Start-Sleep -Milliseconds 250
    }
    Complete-UiProgress
    $done = Test-Path -LiteralPath $DoneFile
    if ($done) { if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } } }
    elseif (-not $process.HasExited) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
    $statStatus = 'TIMEOUT'
    if ($done) { $statStatus = 'OK' }
    Add-StatFact -Title $Title -Seconds $watch.Elapsed.TotalSeconds -Status $statStatus -Size ([Math]::Max(0, $total))
    $started = ($done -or -not $StartFile -or (Test-Path -LiteralPath $StartFile))
    return [pscustomobject]@{ Done = $done; Seconds = [int]$watch.Elapsed.TotalSeconds; Started = $started }
}

function Write-ProdProcessingInput {
    param([string]$OutDir, [string]$File = '', [string]$TextFile = '', [string]$Name, [string]$GuardVersion = '', [string]$ExpectedHash = '', [string]$ExpectedTargetHash = '', $NewMeta = $null)
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $newB64 = Join-Path $OutDir 'new.b64'
    if ($TextFile) { Copy-Item -LiteralPath $TextFile -Destination $newB64 -Force }
    else {
        $bytes = [System.IO.File]::ReadAllBytes($File)
        # ** Хлебников С.Ю. 20261124 Сверяем именно те байты, которые отдаём на регистрацию.
        if ($GuardVersion -or $ExpectedTargetHash) {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actual -ne $ExpectedHash.Replace('-', '')) { throw ("{0}: файл изменился перед записью" -f $Name) }
        }
        # ** Хлебников С.Ю. 20261124 конец
        [System.IO.File]::WriteAllText($newB64, [Convert]::ToBase64String($bytes), [System.Text.Encoding]::ASCII)
    }
    $metaFile = ''
    if ($null -ne $NewMeta) {
        $metaFile = Join-Path $OutDir 'new-meta.json'
        [System.IO.File]::WriteAllText($metaFile, (ConvertTo-Json -InputObject $NewMeta -Depth 8 -Compress), (New-Object System.Text.UTF8Encoding($false)))
    }
    return [pscustomobject]@{ NewB64 = $newB64; MetaFile = $metaFile }
}

function Read-ProdProcessingSessionResult {
    param([string]$OutDir, [int]$Seconds)
    $resultFile = Join-Path $OutDir 'result.txt'
    $values = @{}
    $formErrors = New-Object System.Collections.Generic.List[string]
    $hasResult = Test-Path -LiteralPath $resultFile
    if ($hasResult) {
        foreach ($line in @([System.IO.File]::ReadAllLines($resultFile, [System.Text.Encoding]::UTF8))) {
            $clean = ([string]$line).TrimStart([char]0xFEFF)
            $position = $clean.IndexOf('=')
            if ($position -le 0) { continue }
            $key = $clean.Substring(0, $position).Trim()
            if ($key -eq 'formerror') { $formErrors.Add($clean.Substring($position + 1)); continue }
            if (-not $values.ContainsKey($key)) { $values[$key] = $clean.Substring($position + 1) }
        }
    }
    $oldFile = Join-Path $OutDir 'old.b64'
    $savedOld = ''
    if (Test-Path -LiteralPath $oldFile) { $savedOld = $oldFile }
    $message = [string](Get-Setting $values 'message' '')
    if (-not $hasResult) {
        $message = ("Клиент {0} за {1} с не создал {2}. Результат записи неизвестен. Перед повтором сравни версию и файл карточки со снимком. Проверь вход клиента и журнал регистрации в момент запуска." -f $script:ProdBase, $Seconds, $resultFile)
    }
    $itemSeconds = $null
    $elapsedMsText = [string](Get-Setting $values 'elapsedms' '')
    $elapsedMsVal = 0.0
    if ($elapsedMsText -and [double]::TryParse($elapsedMsText.Replace(',', '.'), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$elapsedMsVal) -and $elapsedMsVal -ge 0) {
        $itemSeconds = $elapsedMsVal / 1000.0
    }
    return [pscustomobject]@{
        Done = $hasResult; Status = [string](Get-Setting $values 'status' ''); Message = $message; Values = $values
        FormErrors = $formErrors.ToArray(); OldB64 = $savedOld; Seconds = $Seconds; ItemSeconds = $itemSeconds; ResultFile = $resultFile
    }
}

function Invoke-ProdProcessing {
    # Один сеанс «Выполнить после обновления» на рабочей базе в режиме regepf или unregepf - тот же, что у гейта
    # на temp. regepf: записать обработку в справочник «Дополнительные отчёты и обработки» (элемент с тем же
    # именем объекта обновляется, иначе добавляется новый); прежняя версия до записи ложится в old.b64 папки
    # OutDir, без неё обработка не заменяется. File - сам .epf/.erf, TextFile - уже base64 (откат из old.b64).
    # unregepf: снять обработку - по имени объекта и ссылке элемента вместе.
    param([string]$Mode, [string]$OutDir, [string]$File = '', [string]$TextFile = '', [string]$Name, [string]$Ref = '', [string]$Title, [string]$GuardVersion = '', [string]$ExpectedHash = '', [string]$ExpectedTargetHash = '', $NewMeta = $null)
    $null = Get-BaseInfo $deployLink $script:ProdBase $script:ProdUser $script:ProdPassword
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add($Mode)
    $parts.Add(("out={0}" -f $OutDir))
    $parts.Add(("name={0}" -f $Name))
    if ($Mode -eq 'regepf') {
        $inp = Write-ProdProcessingInput -OutDir $OutDir -File $File -TextFile $TextFile -Name $Name -GuardVersion $GuardVersion -ExpectedHash $ExpectedHash -ExpectedTargetHash $ExpectedTargetHash -NewMeta $NewMeta
        # ** Хлебников С.Ю. 20261124 Старый клиент не получает file= и не сможет выполнить запись без сравнения.
        if ($ExpectedTargetHash) { $parts.Add(("casfile={0}|{1}|{2}" -f $ExpectedTargetHash, $GuardVersion, $inp.NewB64)) }
        elseif ($GuardVersion) { $parts.Add(("guardfile={0}|{1}" -f $GuardVersion, $inp.NewB64)) }
        else { $parts.Add(("file={0}" -f $inp.NewB64)) }
        # ** Хлебников С.Ю. 20261124 конец
        if ($inp.MetaFile) { $parts.Add(("newmeta={0}" -f $inp.MetaFile)) }
    }
    if ($Ref) { $parts.Add(("ref={0}" -f $Ref)) }
    $resultFile = Join-Path $OutDir 'result.txt'
    $client = Invoke-ProdClient -Epf $selfCheckEpf -Parameter ($parts.ToArray() -join ';') -DoneFile $resultFile -TimeoutSec $processingTimeoutSec -Title $Title
    $res = Read-ProdProcessingSessionResult -OutDir $OutDir -Seconds $client.Seconds
    if (-not $client.Done) {
        $res.Done = $false
        $res.Message = ("Клиент {0} за {1} с не создал {2}. Результат записи неизвестен. Перед повтором сравни версию и файл карточки со снимком. Проверь вход клиента и журнал регистрации в момент запуска." -f $script:ProdBase, $client.Seconds, $resultFile)
    }
    return $res
}

function Invoke-ProdProcessingBatch {
    # Пакетная запись нескольких обработок за один сеанс тонкого клиента (regepfbatch).
    param([object[]]$Items, [string]$BatchDir, [string]$Title)
    $null = Get-BaseInfo $deployLink $script:ProdBase $script:ProdUser $script:ProdPassword
    New-Item -ItemType Directory -Path $BatchDir -Force | Out-Null
    $manifestLines = New-Object System.Collections.Generic.List[string]
    $outDirs = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Items)) {
        $outDir = [string]$item.OutDir
        $inp = Write-ProdProcessingInput -OutDir $outDir -File ([string]$item.File) -TextFile ([string]$item.TextFile) -Name ([string]$item.Name) `
            -GuardVersion ([string]$item.GuardVersion) -ExpectedHash ([string]$item.ExpectedHash) -ExpectedTargetHash ([string]$item.ExpectedTargetHash) -NewMeta $item.NewMeta
        $manifestLines.Add((@(
            $outDir
            $inp.NewB64
            [string]$item.Name
            [string]$item.Ref
            [string]$item.ExpectedTargetHash
            [string]$item.GuardVersion
            $inp.MetaFile
        ) -join "`t"))
        $outDirs.Add($outDir)
    }
    $manifestPath = Join-Path $BatchDir 'manifest.tsv'
    [System.IO.File]::WriteAllLines($manifestPath, $manifestLines.ToArray(), (New-Object System.Text.UTF8Encoding($false)))
    $doneFile = Join-Path $BatchDir 'done.txt'
    $timeout = [Math]::Max($processingTimeoutSec, $processingTimeoutSec * @($Items).Count)
    $client = Invoke-ProdClient -Epf $selfCheckEpf -Parameter ("regepfbatch;out={0};manifest={1}" -f $BatchDir, $manifestPath) -DoneFile $doneFile -TimeoutSec $timeout -Title $Title
    $sessions = New-Object System.Collections.Generic.List[object]
    foreach ($outDir in $outDirs) {
        $sessions.Add((Read-ProdProcessingSessionResult -OutDir $outDir -Seconds $client.Seconds))
    }
    return $sessions.ToArray()
}

# ** Хлебников С.Ю. 20261124 Версии поставщика сравниваются по числам, недостающие компоненты равны нулю.
function ConvertTo-VendorVersion {
    param([string]$Text, [string]$Name)
    if ($Text.Trim() -notmatch '^[0-9]{1,9}(\.[0-9]{1,9}){0,3}$') {
        throw ("{0}: не удалось сравнить версию «{1}». Нужна сверка карточки." -f $Name, $Text)
    }
    $parts = @($Text.Trim().Split('.')) + @('0', '0', '0')
    return [version]($parts[0..3] -join '.')
}
# ** Хлебников С.Ю. 20261124 конец

# ** Хлебников С.Ю. 20261124 Дату изменения карточки показываем с источником.
function Format-ProcessingDate {
    param($Item)
    if (Get-JsonValue $Item 'FileUpdatedAt' '') { return ('{0} (файл, ЖР)' -f $Item.FileUpdatedAt.Replace('T',' ')) }
    if (Get-JsonValue $Item 'CardUpdatedAt' '') { return ('{0} (карточка, {1})' -f $Item.CardUpdatedAt.Replace('T',' '), $Item.CardDateSource) }
    return 'дата неизвестна'
}
# ** Хлебников С.Ю. 20261124 конец

function Format-ProcessingCompareText {
    # Краткое описание изменения обработки: версии (если отличаются или указаны) и даты (только когда они известны).
    param($ProdItem, $TempItem)
    $pDate = Format-ProcessingDate $ProdItem
    $tDate = Format-ProcessingDate $TempItem
    $hasDates = ($pDate -ne 'дата неизвестна' -or $tDate -ne 'дата неизвестна')
    $pVer = [string](Get-JsonValue $ProdItem 'Version' '')
    $tVer = [string](Get-JsonValue $TempItem 'Version' '')
    $parts = New-Object System.Collections.Generic.List[string]
    if ($pVer -or $tVer) {
        if ($pVer -and $tVer -and $pVer -ne $tVer) { $parts.Add(("{0} → {1}" -f $pVer, $tVer)) }
        elseif ($tVer) { $parts.Add(("версия {0}" -f $tVer)) }
    }
    if ($hasDates) { $parts.Add(("рабочая {0}, temp {1}" -f $pDate, $tDate)) }
    if ($parts.Count -eq 0) { return 'изменена' }
    return ($parts -join ', ')
}

function Test-ProcessingCardActive {
    param($Item)
    if ($null -eq $Item) { return $false }
    if ([bool](Get-JsonValue $Item 'Deleted' $false)) { return $false }
    $use = [string](Get-JsonValue $Item 'Use' '')
    return ($use -ne 'Отключена')
}

function Compare-Processings {
    # Внешние обработки temp против рабочей: изменённые в temp и новые. Те, что есть только в рабочей,
    # не трогаются: скрипт обновления обработки из рабочей не удаляет.
    # Skipped - опциональный список, куда складываются пропущенные карточки (для вывода пользователю и в отчёт).
    param($TempExport, $ProdExport, [array]$PinnedCards = @(), $Skipped = $null)
    $prodEventLogSince = if ($ProdExport -is [System.Collections.IDictionary]) {
        if ($ProdExport.Contains('EventLogSince') -and $null -ne $ProdExport['EventLogSince']) { [string]$ProdExport['EventLogSince'] } else { '' }
    } else {
        [string](Get-JsonValue $ProdExport 'EventLogSince' '')
    }
    $prodByRef = @{}
    foreach ($item in $ProdExport.Items) { $prodByRef[$item.Ref] = $item }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($TempExport.Items | Sort-Object ObjName, Ref)) {
        $prodItem = $prodByRef[$item.Ref]
        $confirmedDuplicates = $false
        $sameName = @($ProdExport.Items | Where-Object ObjName -eq $item.ObjName)
        if ($sameName.Count -gt 1 -and @($PinnedCards | Where-Object { $_.name -eq $item.ObjName -and $_.ref -eq $item.Ref }).Count) {
            $active = Resolve-ActionProcessingCard -Items $sameName -Name $item.ObjName -Ref $item.Ref
            $confirmedDuplicates = $active.Ref -eq $item.Ref
        }
        # ** Хлебников С.Ю. 20261124 Совпадение имён карточек или непонятная версия требуют решения.
        if ($vendorProcessings -contains $item.ObjName) {
            if (@($TempExport.Items | Where-Object ObjName -eq $item.ObjName).Count -ne 1 -or
                ($sameName.Count -gt 1 -and -not $confirmedDuplicates)) {
                throw ("{0}: несколько карточек с одним именем объекта, выпуск остановлен" -f $item.ObjName)
            }
        }
        if ($null -ne $prodItem -and $prodItem.Hash -eq $item.Hash) { continue }
        if ($vendorProcessings -contains $item.ObjName) {
            $candidateVersion = ConvertTo-VendorVersion $item.Version $item.ObjName
            if ($null -ne $prodItem -and (ConvertTo-VendorVersion $prodItem.Version $item.ObjName) -gt $candidateVersion) {
                $retainedVendorProcessings[$item.ObjName] = @{TempHash=$item.Hash; ProdHash=$prodItem.Hash; Version=$prodItem.Version}
                $msg = "{0}: в рабочей новее ({1}, temp {2}), оставляю рабочую версию" -f $item.ObjName, $prodItem.Version, $item.Version
                Write-Line ('  ' + $msg)
                continue
            }
        }
        $itemActive = Test-ProcessingCardActive $item
        $sameNameTemp = @($TempExport.Items | Where-Object ObjName -eq $item.ObjName)
        $sameNameTempActive = @($sameNameTemp | Where-Object { Test-ProcessingCardActive $_ })
        $sameNameProdActive = @($sameName | Where-Object { Test-ProcessingCardActive $_ })
        if ($vendorProcessings -notcontains $item.ObjName -and -not $itemActive -and $sameNameTempActive.Count -gt 0) {
            # Архивная отключённая карточка в temp при наличии действующей карточки с тем же именем объекта не мешает обновлению.
            continue
        }
        $matchedByActive = $false
        $matchedByName = $false
        if ($vendorProcessings -notcontains $item.ObjName -and $itemActive -and $sameNameTempActive.Count -eq 1 -and $sameNameProdActive.Count -eq 1) {
            if ($null -ne $prodItem -and $prodItem.ObjName -eq $item.ObjName -and (Test-ProcessingCardActive $prodItem)) {
                $matchedByActive = $true
            } elseif ($null -eq $prodItem) {
                $candidateProd = $sameNameProdActive[0]
                $claimedByOther = @($TempExport.Items | Where-Object { $_.Ref -eq $candidateProd.Ref -and $_.ObjName -ne $item.ObjName })
                if ($claimedByOther.Count -eq 0) {
                    $prodItem = $candidateProd
                    $matchedByName = $true
                    if ($prodItem.Hash -eq $item.Hash) { continue }
                }
            }
        }
        $needsSkip = (-not $matchedByActive -and -not $matchedByName) -and (
            $sameNameTempActive.Count -gt 1 -or
            ($sameNameTemp.Count -gt 1 -and -not $itemActive) -or
            (-not $confirmedDuplicates -and @($sameName | Where-Object Ref -ne $item.Ref).Count -gt 0) -or
            ($prodItem -and $prodItem.ObjName -ne $item.ObjName)
        )
        if ($needsSkip) {
            $tempVer = [string](Get-JsonValue $item 'Version' '')
            $tempUse = [string](Get-JsonValue $item 'Use' '')
            $tempDesc = if ($tempVer) { ("версия {0}" -f $tempVer) } else { 'без версии' }
            if ($tempUse -and $tempUse -ne 'Используется') { $tempDesc += (", {0}" -f $tempUse) }
            $prodParts = @($sameName | ForEach-Object {
                $pv = [string](Get-JsonValue $_ 'Version' '')
                $pu = [string](Get-JsonValue $_ 'Use' '')
                $pd = @()
                if ($pv) { $pd += ("версия {0}" -f $pv) }
                if ($pu) { $pd += $pu }
                if ($_.ObjName -ne $item.ObjName) { $pd += ("объект {0}" -f $_.ObjName) }
                "[{0}] ({1})" -f $_.Ref, $(if ($pd.Count) { $pd -join ', ' } else { 'без сведений' })
            })
            if ($prodItem -and @($sameName | Where-Object Ref -eq $prodItem.Ref).Count -eq 0) {
                $prodParts += ("[{0}] (объект {1}, версия {2})" -f $prodItem.Ref, $prodItem.ObjName, [string](Get-JsonValue $prodItem 'Version' ''))
            }
            $prodText = if ($prodParts.Count) { "; рабочая: " + ($prodParts -join '; ') } else { '' }
            $msg = "{0} [{1}] ({2}){3}: расходятся ссылки или имена карточек; пропускаю до сверки" -f $item.ObjName, $item.Ref, $tempDesc, $prodText
            if ($null -ne $Skipped) {
                $Skipped.Add($msg)
                Write-RunLog ('  ' + $msg)
            }
            else { Write-Line ('  ' + $msg) 'Yellow' }
            continue
        }
        if ($prodItem -and $prodItem.FileUpdatedAt -and $item.FileUpdatedAt -and $prodItem.FileUpdatedAt -gt $item.FileUpdatedAt) {
            $msg = "{0}: оставляю более свежий файл рабочей. Рабочая {1}, temp {2}" -f $item.ObjName, (Format-ProcessingDate $prodItem), (Format-ProcessingDate $item)
            if ($null -ne $Skipped) {
                $Skipped.Add($msg)
                Write-RunLog ('  ' + $msg)
            }
            else { Write-Line ('  ' + $msg) 'Yellow' }
            continue
        }
        # ** Хлебников С.Ю. 20261124 конец
        $targetRef = if ($null -ne $prodItem) { $prodItem.Ref } else { $item.Ref }
        $entry = [pscustomobject]@{
            RefAtComparison = $targetRef; TempRef = $item.Ref; RefMatchedByName = [bool]$matchedByName
            ExpectedTargetHash = 'absent'; Preselect = ($null -eq $prodItem)
            ObjName = $item.ObjName; Title = $item.Title; FileName = (Split-Path -Leaf $item.File); TempFile = $item.File
            TempHash = $item.Hash; TempVersion = $item.Version; ProdVersion = ''; ProdFile = ''; Status = 'new'; Text = 'новая'
            Schedules = @((Get-JsonValue $item 'Schedules' @()))
        }
        if ($null -ne $prodItem) {
            $entry.ProdVersion = $prodItem.Version
            $entry.ProdFile = $prodItem.File
            $entry.Status = 'changed'
            $entry.ExpectedTargetHash = $prodItem.Hash.Replace('-', '').ToLowerInvariant()
            $prodUpperBound = if ($prodItem.FileUpdatedAt) {
                [string]$prodItem.FileUpdatedAt
            } elseif ($prodEventLogSince) {
                if ($prodItem.CardUpdatedAt -and [string]$prodItem.CardUpdatedAt -gt $prodEventLogSince) {
                    [string]$prodItem.CardUpdatedAt
                } else {
                    $prodEventLogSince
                }
            } else {
                ''
            }
            $entry.Preselect = [bool]($item.FileUpdatedAt -and $prodUpperBound -and $item.FileUpdatedAt -gt $prodUpperBound)
            $entry.Text = Format-ProcessingCompareText -ProdItem $prodItem -TempItem $item
            if ($matchedByName) { $entry.Text += ', разные ссылки (temp → рабочая)' }
        }
        $list.Add($entry)
    }
    return , @($list.ToArray())
}

# Сверяем файлы до закрытия рабочей, а затем повторно перед вызовом обработчика.
function Assert-ActionExtensionState {
    param($Snapshot, $Current, [hashtable]$PlannedHashes)
    if (-not $Current.Ok) { throw ("Состав расширений {0} прочитать не удалось. {1}. Проверь подключение и повтори сверку." -f $script:ProdBase, $Current.Error) }
    foreach ($name in $deployExtensions) {
        $expected = Get-JsonValue $Snapshot.extensions $name $null
        $item = $Current.Items[$name]
        if (-not $expected -and -not $item -and -not $PlannedHashes.ContainsKey($name)) { continue }
        $actualHash = if ($PlannedHashes.ContainsKey($name)) { $PlannedHashes[$name] } elseif ($item) { $item.Hash }
        $expectedHash = Get-JsonValue $expected 'hash' ''
        if ($expectedHash -and $expectedHash -eq $actualHash) { continue }
        $currentText = if ($item) { "$($item.Version), $($item.Hash)" } else { 'отсутствует' }
        $verifiedText = if ($expected) { "$(Get-JsonValue $expected 'version' 'версия не указана'), $expectedHash" } else { 'отсутствует в снимке' }
        throw ("Расширение «{0}» в {1}: {2}. В прогоне {3} на {4}: {5}. Сверь выбранные расширения и установи проверенный состав перед запуском действий." -f $name, $script:ProdBase, $currentText, $lastRun.Name, $script:TempBase, $verifiedText)
    }
}

function Resolve-ActionProcessingCard {
    param([array]$Items, [string]$Name, [string]$Ref)
    $cards = @($Items | Where-Object ObjName -eq $Name)
    if ($cards.Count -eq 0) { return $null }
    $card = $null
    if ($cards.Count -eq 1) { return $cards[0] }
    if ($Ref) {
        $byRef = @($cards | Where-Object Ref -eq $Ref)
        if ($byRef.Count -eq 1) { $card = $byRef[0] }
    }
    if ($null -eq $card) {
        $activeCards = @($cards | Where-Object { Test-ProcessingCardActive $_ })
        if ($activeCards.Count -eq 1) { $card = $activeCards[0] }
    }
    if ($card) {
        if ($card.Use -ne 'Используется') {
            $state = if ($card.Use) { $card.Use } else { 'не указана' }
            throw ("«{0}»: в {1} целевая карточка «{2}» [{3}], публикация «{4}». Сверь её назначение и статус публикации перед повтором." -f $Name,$script:ProdBase,$card.Title,$card.Ref,$state)
        }
        $other = @($cards | Where-Object { $_.Ref -ne $card.Ref -and (Test-ProcessingCardActive $_) })
        if ($other.Count -eq 0) { return $card }
    }
    $listed = @($cards | ForEach-Object {
        $state = if ($_.Use) { $_.Use } else { 'не указана' }
        '«{0}» [{1}], версия {2}, публикация «{3}»' -f $_.Title,$_.Ref,$_.Version,$state
    })
    throw ("«{0}»: в {1} несколько одноимённых карточек. Ссылка проверенного файла [{2}]. {3}. Сверь ссылки и назначение. При нескольких карточках у целевой должна быть публикация «Используется», у остальных — «Отключена»." -f $Name,$script:ProdBase,$Ref,($listed -join '. '))
}

function Get-ActionProcessingProblems {
    param($Verdict, $ProdExport, [array]$Planned, [array]$Candidates, $TempExport, [switch]$AfterWrite,
        [array]$Files = @(Get-JsonValue $Verdict 'kitProcessings' @()), $AddToSelection = $null)
    $snapshot = $Verdict.checkedState
    foreach ($proc in @($Files | Where-Object { $_ })) {
        $name = [string](Get-JsonValue $proc 'objectName' '')
        if (-not $name) {
            "В прогоне $($lastRun.Name) не записано имя объекта для файла $(Get-JsonValue $proc 'fileName' 'комплекта'). Повтори тестовый прогон перед выполнением действий."
            continue
        }
        $ref = [string](Get-JsonValue $proc 'targetRef' '')
        if (-not $ref) { $ref = [string](Get-JsonValue $proc 'ref' '') }
        $byRef = Get-JsonValue $snapshot 'processingCards' $null
        $expected = Get-JsonValue (Get-JsonValue $snapshot 'processings' $null) $name $null
        if ($byRef -and -not $ref) {
            $sameName = @($byRef.PSObject.Properties | Where-Object { $_.Value.name -eq $name })
            if ($sameName.Count -ne 1) {
                "В прогоне $($lastRun.Name) не указана ссылка на проверенную карточку «$name». По имени найдено $($sameName.Count). Повтори проверку комплекта с выбранной карточкой в $script:TempBase."
                continue
            }
            $ref = $sameName[0].Name
        }
        if ($byRef -and $ref) {
            $expected = Get-JsonValue $byRef $ref $null
            if ($expected -and $expected.name -ne $name) { $expected = $null }
        }
        if (-not (Get-JsonValue $expected 'hash' '') -or
            ((Get-JsonValue $proc 'newVersion' '') -and (Get-JsonValue $expected 'version' '') -ne $proc.newVersion)) {
            "В снимке прогона $($lastRun.Name) нет проверенного файла карточки «$name» [$ref]. Повтори прогон комплекта в $script:TempBase и проверь снимок состава."
            continue
        }
        if (-not $byRef -and $TempExport -and @($TempExport.Items | Where-Object ObjName -eq $name).Count -gt 1) {
            # Старый снимок хранит один хеш на имя. Подтверждаем его проверенным файлом из папки прогона.
            $savedFile = [string](Get-JsonValue $proc 'file' '')
            $prefix = $lastRun.FullName.TrimEnd('\') + '\'
            if (-not $savedFile -or -not [IO.Path]::GetFullPath($savedFile).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
                -not [IO.File]::Exists($savedFile) -or (Get-FileHash -LiteralPath $savedFile).Hash -ne $expected.hash.Replace('-','')) {
                "В $script:TempBase несколько карточек «$name». Старый снимок прогона $($lastRun.Name) хранит одну запись на имя. Файл этого прогона не подтвердил карточку [$ref]. Повтори проверку комплекта в тестовой базе для получения снимка по ссылкам."
                continue
            }
        }
        try { $card = Resolve-ActionProcessingCard -Items $ProdExport.Items -Name $name -Ref $ref }
        catch { $_.Exception.Message; continue }
        $selectedFile = @($Planned | Where-Object { $_.ObjName -eq $name -and (-not $ref -or $_.RefAtComparison -eq $ref -or [string](Get-JsonValue $_ 'TempRef' '') -eq $ref) })
        if ($selectedFile.Count -eq 1 -and $selectedFile[0].TempHash -eq $expected.hash) { continue }
        $retained = $retainedVendorProcessings[$name]
        if ($null -ne $card) {
            if ($card.Hash -eq $expected.hash) { continue }
            if ($retained -and $retained.TempHash -eq $expected.hash -and $card.Hash -eq $retained.ProdHash -and $card.Version -eq $retained.Version) { continue }
            $actual = "в $script:ProdBase версия $($card.Version), файл отличается от проверенного"
        } else {
            $actual = "в $script:ProdBase нет карточки с файлом"
        }
        $candidate = @($Candidates | Where-Object { $_.ObjName -eq $name -and $_.TempHash -eq $expected.hash -and (-not $ref -or $_.RefAtComparison -eq $ref -or [string](Get-JsonValue $_ 'TempRef' '') -eq $ref) })
        if (-not $AfterWrite -and $candidate.Count -eq 1) {
            if ($null -ne $AddToSelection -and $selectedFile.Count -eq 0) {
                if (-not $AddToSelection.Contains($candidate[0])) { $AddToSelection.Add($candidate[0]) }
                continue
            }
            $remedy = "Выбери этот файл в списке выпуска или в «Обновить только внешние обработки», затем повтори действия."
        } elseif ($null -ne $card) {
            $source = [string](Get-JsonValue $proc 'file' '')
            $remedy = "Сверь назначение карточки «$($card.Title)». Если это нужная карточка, выбери в ней «Обновить из файла…», запиши и повтори действия."
            if ($source) { $remedy += " Файл прогона: $source." }
        } else {
            $remedy = "Сверь карточки по ссылке и назначению в справочнике «Дополнительные отчёты и обработки». Подготовь однозначное соответствие проверенному файлу, затем повтори действия."
        }
        $why = ''
        if ($null -ne $card -and $ref -and $card.Ref -ne $ref) {
            if (-not $AfterWrite -and $candidate.Count -eq 1) {
                $why = " У карточек разные ссылки: $script:ProdBase [$($card.Ref)], $script:TempBase [$ref] (сопоставлены единственные действующие карточки)."
            } else {
                $why = " У карточек разные ссылки: $script:ProdBase [$($card.Ref)], $script:TempBase [$ref]. Гейт не выбирает получателя по одному названию."
            }
        } elseif ($null -ne $TempExport -and @($TempExport.Items | Where-Object ObjName -eq $name).Count -gt 1) {
            $why = " В $script:TempBase несколько карточек с этим именем. Ссылка проверенной карточки [$ref]."
        }
        "«$name»: $actual. В прогоне $($lastRun.Name) на $script:TempBase проверена версия $(Get-JsonValue $expected 'version' 'не указана').$why $remedy"
    }
}

# У зависимости бывает свой файл в уже установленном справочнике, даже когда его не перевозили в комплекте.
function Get-ActionFileSpec {
    param($Verdict, [string]$Name)
    $files = @(Get-JsonValue $Verdict 'kitProcessings' @() | Where-Object { $_.objectName -eq $Name })
    if ($files.Count -eq 1) { return $files[0] }
    $cards = Get-JsonValue $Verdict.checkedState 'processingCards' $null
    if ($null -eq $cards) { throw "В проверенном снимке нет ссылок карточек для зависимости $Name." }
    $matchesByName = @($cards.PSObject.Properties | Where-Object { $_.Value.name -eq $Name })
    if ($matchesByName.Count -ne 1 -or $files.Count -gt 1) {
        throw ("Зависимость {0}: в проверенном снимке требуется однозначная карточка." -f $Name)
    }
    return [pscustomobject]@{objectName=$Name;targetRef=$matchesByName[0].Name;newVersion=$matchesByName[0].Value.version}
}

function Get-ReleaseActionPlan {
    param($Verdict, $Extensions, [hashtable]$PlannedHashes, $InstalledFiles, [array]$PlannedFiles, [string[]]$Ids, [hashtable]$Done = @{})
    $ready = New-Object System.Collections.Generic.List[string]
    $deferred = [ordered]@{}
    $reasons = @{}
    foreach ($id in $Ids) {
        if ($Done.ContainsKey($id)) { $ready.Add($id); continue }
        $missing = @(foreach ($dep in $Verdict.verifiedActions.dependencies.$id) {
            if (-not $reasons.ContainsKey($dep)) {
                $kind,$name = $dep.Split('/',2)
                $reason = ''
                switch ($kind) {
                    'after' { if (-not $ready.Contains($name)) { $reason = "сначала действие $name" } }
                    'extension' {
                        $expected = Get-JsonValue $Verdict.checkedState.extensions $name $null
                        if (-not $expected -or -not $expected.hash) { throw "Для действия $id в снимке нет расширения $name." }
                        if (-not $Extensions.Ok) { throw "Не удалось прочитать расширения для действия $id." }
                        $hash = if ($PlannedHashes.ContainsKey($name)) { $PlannedHashes[$name] } elseif ($Extensions.Items.ContainsKey($name)) { $Extensions.Items[$name].Hash }
                        if ($expected.hash -ne $hash) { $reason = "нужно расширение $name версии $($expected.version)" }
                    }
                    'processing' {
                        if (-not (Get-JsonValue $InstalledFiles 'Ok' $false)) {
                            $reason = "не удалось сверить файл $name"
                        } else {
                            $spec = Get-ActionFileSpec $Verdict $name
                            $issues = @(Get-ActionProcessingProblems $Verdict $InstalledFiles $PlannedFiles @() $null -Files @($spec))
                            if ($issues.Count) { $reason = "нужен проверенный файл $name. " + ($issues -join ' ') }
                        }
                    }
                }
                $reasons[$dep] = $reason
            }
            if ($reasons[$dep]) { $reasons[$dep] }
        })
        if ($missing.Count) { $deferred[$id] = $missing -join ' ' } else { $ready.Add($id) }
    }
    return [pscustomobject]@{Ids=$ready.ToArray(); Deferred=$deferred}
}

function Get-ProcessingDump {
    # Файл обработки -> выгрузка в файлы (для разницы в отчёте). Конфигуратор нужен любой базы: берётся temp.
    # Не вышло - пустая строка, отчёт будет без разницы по модулям.
    param([string]$File, [string]$Dir, [string]$Title)
    if (-not $File -or -not (Test-Path -LiteralPath $File)) { return '' }
    if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    if ($script:UseIbcmdMetaIb -and $script:V8 -and (Get-Command Invoke-IbcmdExportEpf -ErrorAction SilentlyContinue)) {
        $ibLog = Join-Path $script:RunDir ("ibcmd_epfdump_{0}.log" -f (Split-Path -Leaf $Dir))
        # ** Хлебников С.Ю. 20261207 Берём корень гейта $script:Root: внутри Add-GitProcessingSnapshot параметр $Root перекрывает его папкой processings.
        $ibExport = Invoke-IbcmdExportEpf -RootDir $script:Root -V8Exe $script:V8 -IbcmdExe $script:IbcmdExe -File $File -OutDir $Dir -LogPath $ibLog -TimeoutSec $timeoutLoadSec
        if ($ibExport.Ok) {
            Write-RunLog ("{0}: выгружено через ibcmd (meta-ib, {1} с)" -f $Title, $ibExport.Seconds)
            return $Dir
        }
        if ($ibExport.NeedsSync) { $script:MetaIbNeedsSync = $true }
        if ($ibExport.Reason -eq 'no-ibcmd') {
            if (-not $script:IbcmdMissingLogged) {
                $script:IbcmdMissingLogged = $true
                Write-RunLog 'ibcmd.exe не найден (искал в 1c-ibcmd\bin, рядом с 1cv8.exe и в каталогах 1cv8) — разборка/сборка обработок идёт через Конфигуратор; для ускорения положите портативный bin в ci\1c-ibcmd\bin или установите компонент «Сервер 1С:Предприятия 8» без сервиса'
            }
        }
        elseif ($ibExport.Reason) {
            Write-RunLog ("{0}: ibcmd не смог выгрузить ({1}), переключаюсь на Конфигуратор" -f $Title, $ibExport.Reason)
        }
        if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    $rootXml = Join-Path $Dir ([System.IO.Path]::GetFileNameWithoutExtension($File) + '.xml')
    $result = Invoke-Designer -BaseName $script:TempBase -Command @('/DumpExternalDataProcessorOrReportToFiles', ('"{0}"' -f $rootXml), ('"{0}"' -f $File)) `
        -LogName ("epfdump_{0}.log" -f (Split-Path -Leaf $Dir)) -TimeoutSec $timeoutLoadSec -Title $Title
    if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $rootXml)) {
        Write-RunLog ("Выгрузка {0} в файлы не получилась: {1}" -f $File, $result.Text)
        return ''
    }
    return $Dir
}

function Get-DeployObjectStepId {
    # Имя объекта нужно для локального заголовка. В идентификаторе остаётся только устойчивый отпечаток.
    param([string]$Kind, [string]$Name)
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($Name))
        return $Kind + '-' + [BitConverter]::ToString($bytes, 0, 10).Replace('-', '').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function Get-ProcessingStepTitle {
    # Имя шага записи обработки: одно и то же в плане ci.exe, в строке хода и в статистике длительностей.
    param($Proc)
    if ($Proc.Action -eq 'unregister') { return ("Снять из справочника {0}" -f $Proc.ObjName) }
    return ("Записать в справочник {0}" -f $Proc.ObjName)
}

function Write-ProcessingBackup {
    # Прежняя версия обработки (old.b64 сеанса regepf) - в before\processings\ как резервная копия этого обновления,
    # и рядом обычным файлом, чтобы её можно было открыть или загрузить руками. Возвращает путь копии base64.
    param($Proc, [string]$OldB64)
    $dir = Join-Path $beforeDir 'processings'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $target = Join-Path $dir ($Proc.ObjName + '.b64')
    Copy-Item -LiteralPath $OldB64 -Destination $target -Force
    try {
        $plain = Join-Path $dir ('прежняя_' + $Proc.FileName)
        [System.IO.File]::WriteAllBytes($plain, [Convert]::FromBase64String([System.IO.File]::ReadAllText($OldB64).Trim()))
    }
    catch { Write-RunLog ("Прежняя версия {0} не раскодировалась: {1}" -f $Proc.ObjName, $_.Exception.Message) }
    return $target
}
#endregion

#region Разница по выгрузкам в файлы (отчёт об изменениях, сравнение temp и рабочей)

$objectTypeNames = @{
    Catalogs = 'Справочник'; Documents = 'Документ'; CommonModules = 'Общий модуль'; DataProcessors = 'Обработка'
    Reports = 'Отчёт'; InformationRegisters = 'Регистр сведений'; AccumulationRegisters = 'Регистр накопления'
    AccountingRegisters = 'Регистр бухгалтерии'; CalculationRegisters = 'Регистр расчёта'; Enums = 'Перечисление'
    Roles = 'Роль'; CommonForms = 'Общая форма'; Subsystems = 'Подсистема'; Constants = 'Константа'
    ScheduledJobs = 'Регламентное задание'; EventSubscriptions = 'Подписка на событие'; CommonCommands = 'Общая команда'
    CommonTemplates = 'Общий макет'; CommonPictures = 'Общая картинка'; HTTPServices = 'HTTP-сервис'; WebServices = 'Веб-сервис'
    DocumentJournals = 'Журнал документов'; ChartsOfCharacteristicTypes = 'План видов характеристик'
    ChartsOfAccounts = 'План счетов'; ChartsOfCalculationTypes = 'План видов расчёта'; BusinessProcesses = 'Бизнес-процесс'
    Tasks = 'Задача'; ExchangePlans = 'План обмена'; FilterCriteria = 'Критерий отбора'; DefinedTypes = 'Определяемый тип'
    FunctionalOptions = 'Функциональная опция'; FunctionalOptionsParameters = 'Параметр функциональных опций'
    SessionParameters = 'Параметр сеанса'; CommonAttributes = 'Общий реквизит'; CommandGroups = 'Группа команд'
    XDTOPackages = 'Пакет XDTO'; StyleItems = 'Элемент стиля'; Styles = 'Стиль'; Languages = 'Язык'
    DocumentNumerators = 'Нумератор'; Sequences = 'Последовательность'; SettingsStorages = 'Хранилище настроек'
}

function Get-ObjectKey {
    # Путь файла выгрузки -> объект метаданных и его часть.
    param([string]$Relative)
    $parts = $Relative.Split('/')
    if ($parts.Count -lt 2 -or -not $objectTypeNames.ContainsKey($parts[0])) {
        return [pscustomobject]@{ Object = 'Свойства расширения'; Part = $Relative }
    }
    $name = $parts[1]
    if ($name.EndsWith('.xml')) { $name = $name.Substring(0, $name.Length - 4) }
    $object = '{0}.{1}' -f $objectTypeNames[$parts[0]], $name
    $rest = ''
    if ($parts.Count -gt 2) { $rest = ($parts[2..($parts.Count - 1)] -join '/') }
    $part = switch -Regex ($rest) {
        '^$' { 'свойства объекта (реквизиты, состав)'; break }
        '^Ext/ObjectModule\.bsl$' { 'модуль объекта'; break }
        '^Ext/ManagerModule\.bsl$' { 'модуль менеджера'; break }
        '^Ext/RecordSetModule\.bsl$' { 'модуль набора записей'; break }
        '^Ext/Module\.bsl$' { 'модуль'; break }
        '^Ext/ValueManagerModule\.bsl$' { 'модуль менеджера значения'; break }
        '^Ext/CommandModule\.bsl$' { 'модуль команды'; break }
        '^Ext/Rights\.xml$' { 'права'; break }
        '^Ext/Predefined\.xml$' { 'предопределённые'; break }
        '^Forms/([^/]+)\.xml$' { 'форма {0}: свойства' -f $Matches[1]; break }
        '^Forms/([^/]+)/Ext/Form\.xml$' { 'форма {0}: элементы и реквизиты' -f $Matches[1]; break }
        '^Forms/([^/]+)/Ext/Form/Module\.bsl$' { 'форма {0}: модуль' -f $Matches[1]; break }
        '^Commands/([^/]+)/Ext/CommandModule\.bsl$' { 'команда {0}: модуль' -f $Matches[1]; break }
        '^Templates/([^/]+?)(\.xml|/.*)$' { 'макет {0}' -f $Matches[1]; break }
        default { $rest }
    }
    return [pscustomobject]@{ Object = $object; Part = [string]$part }
}

function Get-BslMethods {
    # Процедуры и функции модуля: имя -> текст и перехват (&Перед, &После, &Вместо, &ИзменениеИКонтроль).
    param([string]$Path)
    $methods = @{}
    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path)) { return $methods }
    $current = $null
    $intercept = ''
    $buffer = $null
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $trim = $line.Trim()
        if ($null -eq $current) {
            $found = [regex]::Match($trim, '^&(Перед|После|Вместо|ИзменениеИКонтроль)\s*\(\s*"([^"]+)"')
            if ($found.Success) { $intercept = '&{0}("{1}")' -f $found.Groups[1].Value, $found.Groups[2].Value; continue }
            $found = [regex]::Match($trim, '^(?:Асинх\s+)?(Процедура|Функция)\s+([\w]+)\s*\(', 'IgnoreCase')
            if ($found.Success) {
                $current = $found.Groups[2].Value
                $buffer = New-Object System.Collections.Generic.List[string]
                $buffer.Add($trim)
            }
            continue
        }
        $buffer.Add($trim)
        if ($trim -match '^Конец(Процедуры|Функции)') {
            $methods[$current] = [pscustomobject]@{ Text = ($buffer -join "`n"); Intercept = $intercept }
            $current = $null
            $intercept = ''
        }
    }
    return $methods
}

function Get-AuthorMarks {
    # Новые пометки авторов (// ** ...): строки, которых не было в старом модуле.
    param([string]$OldPath, [string]$NewPath)
    $old = @{}
    if ($OldPath -and (Test-Path -LiteralPath $OldPath)) { foreach ($line in [System.IO.File]::ReadAllLines($OldPath, [System.Text.Encoding]::UTF8)) { $old[$line.Trim()] = $true } }
    $marks = New-Object System.Collections.Generic.List[string]
    if (-not $NewPath -or -not (Test-Path -LiteralPath $NewPath)) { return $marks.ToArray() }
    foreach ($line in [System.IO.File]::ReadAllLines($NewPath, [System.Text.Encoding]::UTF8)) {
        $trim = $line.Trim()
        if ($trim -match '^//\s*\*\*' -and -not $old.ContainsKey($trim) -and -not $marks.Contains($trim)) { $marks.Add($trim) }
    }
    return $marks.ToArray()
}

function Get-ExtensionChanges {
    # Что изменилось в расширении: объекты новые, удалённые, изменённые (по частям), процедуры модулей, пометки авторов.
    # KeyPrefix - для выгрузки внешней обработки: её файлы лежат без папки вида объекта, с ним они
    # читаются как объект «Обработка.<имя>» (модуль объекта, формы, макеты).
    param([string]$OldDir, [string]$NewDir, [string]$KeyPrefix = '')
    $oldHashes = Get-TreeHashes $OldDir
    $newHashes = Get-TreeHashes $NewDir
    $objects = @{}
    $marks = New-Object System.Collections.Generic.List[string]
    $allKeys = @(@($oldHashes.Keys) + @($newHashes.Keys) | Sort-Object -Unique)
    foreach ($relative in $allKeys) {
        $inOld = $oldHashes.ContainsKey($relative)
        $inNew = $newHashes.ContainsKey($relative)
        if ($inOld -and $inNew -and $oldHashes[$relative] -eq $newHashes[$relative]) { continue }
        $key = Get-ObjectKey ($KeyPrefix + $relative)
        if (-not $objects.ContainsKey($key.Object)) {
            $objects[$key.Object] = [pscustomobject]@{ Name = $key.Object; Added = $false; Removed = $false; Parts = (New-Object System.Collections.Generic.List[string]) }
        }
        $object = $objects[$key.Object]
        $isObjectFile = (($KeyPrefix + $relative) -match '^[^/]+/[^/]+\.xml$')
        if ($isObjectFile -and -not $inOld) { $object.Added = $true }
        if ($isObjectFile -and -not $inNew) { $object.Removed = $true }
        $partText = $key.Part
        if (-not $inOld) { $partText = $partText + ' - новое' }
        elseif (-not $inNew) { $partText = $partText + ' - удалено' }
        if ($relative.EndsWith('.bsl')) {
            $oldPath = ''
            if ($OldDir) { $oldPath = Join-Path $OldDir $relative.Replace('/', '\') }
            $newPath = Join-Path $NewDir $relative.Replace('/', '\')
            $oldMethods = Get-BslMethods $oldPath
            $newMethods = Get-BslMethods $newPath
            $methodNotes = New-Object System.Collections.Generic.List[string]
            foreach ($name in @($newMethods.Keys | Sort-Object)) {
                $label = $name
                if ($newMethods[$name].Intercept) { $label = '{0} ({1})' -f $name, $newMethods[$name].Intercept }
                if (-not $oldMethods.ContainsKey($name)) { $methodNotes.Add('+ ' + $label) }
                elseif ($oldMethods[$name].Text -ne $newMethods[$name].Text) { $methodNotes.Add('~ ' + $label) }
            }
            foreach ($name in @($oldMethods.Keys | Sort-Object)) { if (-not $newMethods.ContainsKey($name)) { $methodNotes.Add('- ' + $name) } }
            if ($methodNotes.Count -gt 0) { $partText = $partText + ': ' + ($methodNotes -join '; ') }
            elseif ($inOld -and $inNew) { $partText = $partText + ': изменения вне процедур (переменные, комментарии, области)' }
            foreach ($mark in @(Get-AuthorMarks $oldPath $newPath)) { if (-not $marks.Contains($mark)) { $marks.Add($mark) } }
        }
        $object.Parts.Add($partText)
    }
    return [pscustomobject]@{ Objects = @($objects.Values | Sort-Object Name); Marks = $marks.ToArray() }
}

#endregion

#region Состояние баз

function Format-LockDate {
    # Дата блокировки из кластера: пустая дата 1С (0001 или 0100 год) - «не задана».
    param($Value)
    if ($null -eq $Value) { return 'не задана' }
    try { $date = [datetime]$Value } catch { return [string]$Value }
    if ($date.Year -lt 1900) { return 'не задана' }
    return $date.ToString('dd.MM.yyyy HH:mm')
}

# ** Хлебников С.Ю. 20261120 Закрытие базы (-CloseBase/-OpenBase): что поставило закрытие - в deploy\close\closed-<база>.json
# (что стояло до него, что поставило оно само в том виде, как вернул кластер, ставило ли запрет регламентных, метка).
# Файл есть - база закрыта этим пунктом или закрытие оборвалось; -OpenBase снимает по нему только своё.
function Get-CloseFile {
    param([string]$BaseName)
    return (Join-Path (Join-Path $deployRoot 'close') ('closed-{0}.json' -f $BaseName))
}

function Read-CloseRecord {
    # Запись закрытия базы. Нет файла - $null; не читается - исключение: что стоит на базе от закрытия, неизвестно.
    param([string]$BaseName)
    $file = Get-CloseFile $BaseName
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { return ([System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json) }
    catch {
        throw ("файл закрытия {0} не читается ({1}): что поставило закрытие, неизвестно. Блокировки - «Блокировки рабочей базы» или консоль кластера, файл потом убрать руками" -f $file, $_.Exception.Message)
    }
}

function Get-OpenBaseHint {
    param([string]$BaseName)
    if ($BaseName -ieq $script:ProdBase) { return 'открыть - пункт меню гейта «Открыть рабочую базу» (deploy.ps1 -OpenBase)' }
    return 'открыть - deploy.ps1 -OpenBase -LocksBase Temp'
}

function Get-CloseRecordText {
    # Одной строкой: закрыта или закрытие оборвалось, когда и кем, до какого времени вход, запрещало ли регламентные.
    param($Record)
    $text = 'закрыта гейтом'
    if ([string](Get-JsonValue $Record 'status' '') -ne 'closed') { $text = 'закрытие гейтом не закончено' }
    $when = [string](Get-JsonValue $Record 'closedAt' '')
    if (-not $when) { $when = [string](Get-JsonValue $Record 'startedAt' '') }
    if ($when) { $text += (' ' + $when) }
    $by = [string](Get-JsonValue $Record 'by' '')
    if ($by) { $text += (', пользователь Windows ' + $by) }
    $until = [string](Get-JsonValue $Record 'until' '')
    if ($until) { $text += (', вход закрыт до ' + $until) }
    if ([bool](Get-JsonValue $Record 'jobsSet' $false)) { $text += ', регламентные задания запрещены' }
    return $text
}
# ** Хлебников С.Ю. 20261120 конец

function Show-BaseState {
    # Блокировки базы и сеансы - только чтение, ничего не меняется.
    param($Link, [string]$BaseName, [string]$User, [string]$Password)
    Write-Host ''
    Write-Line ("{0}" -f $BaseName) 'Cyan'
    # ** Хлебников С.Ю. 20261120 Закрыта ли база пунктом «Закрыть» (файл закрытия).
    try {
        $closeRecord = Read-CloseRecord $BaseName
        if ($null -ne $closeRecord) { Write-Line ('  {0}; {1}' -f (Get-CloseRecordText $closeRecord), (Get-OpenBaseHint $BaseName)) 'Yellow' }
    }
    catch { Write-Line ('  ' + $_.Exception.Message) 'Yellow' }
    try { $info = (Get-BaseInfo -Link $Link -BaseName $BaseName -User $User -Password $Password).InfoBase }
    catch { Write-Line ("  свойства базы в кластере не прочитал: {0}" -f $_.Exception.Message) 'Yellow'; $info = $null }
    if ($null -ne $info) {
        if ([bool]$info.SessionsDenied) {
            $now = Get-Date
            $fromText = Format-LockDate $info.DeniedFrom
            $toText = Format-LockDate $info.DeniedTo
            $active = $true
            try { if ($fromText -ne 'не задана' -and $now -lt [datetime]$info.DeniedFrom) { $active = $false } } catch { }
            try { if ($toText -ne 'не задана' -and $now -gt [datetime]$info.DeniedTo) { $active = $false } } catch { }
            $activeText = 'действует сейчас'
            if (-not $active) { $activeText = 'включена, но сейчас вне её срока' }
            Write-Line ("  Блокировка начала сеансов: ВКЛЮЧЕНА, {0}" -f $activeText) 'Red'
            Write-Line ("    с {0} по {1}" -f $fromText, $toText)
            if ([string]$info.DeniedMessage) { Write-Line ("    сообщение: {0}" -f ([string]$info.DeniedMessage).Trim()) }
            $code = [string]$info.PermissionCode
            if (-not $code) { Write-Line '    код разрешения: не задан (войти нельзя никому)' 'Yellow' }
            elseif ($code -eq $script:UnlockCode) { Write-Line '    код разрешения: тот же, что UnlockCode - гейт и deploy в неё войдут' 'Green' }
            else { Write-Line '    код разрешения: другой, не UnlockCode - гейт и deploy в неё не войдут' 'Yellow' }
        }
        else { Write-Line '  Блокировка начала сеансов: нет' 'Green' }
        if ([bool]$info.ScheduledJobsDenied) { Write-Line '  Блокировка регламентных заданий: ВКЛЮЧЕНА' 'Red' }
        else { Write-Line '  Блокировка регламентных заданий: нет' 'Green' }
    }
    $sessions = @(Get-BaseSessions $Link $BaseName)
    $errors = @($sessions | Where-Object { $_.IsError })
    foreach ($entry in $errors) { Write-Line ("  сеансы не прочитал: {0}" -f $entry.Text) 'Yellow' }
    $live = @($sessions | Where-Object { -not $_.IsError })
    if ($errors.Count -eq 0) {
        $designers = @($live | Where-Object { $_.IsDesigner })
        Write-Line ("  Сеансов: {0}, из них конфигураторов: {1}" -f $live.Count, $designers.Count)
        foreach ($entry in $designers) { Write-Line ('    ' + $entry.Text) 'Yellow' }
    }
}

if ($BaseState) {
    Write-SectionLine ("СОСТОЯНИЕ БАЗ на {0}" -f (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'))
    $stateLink = Connect-ClusterAgent
    Show-BaseState -Link $stateLink -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    Show-BaseState -Link $stateLink -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
    Set-DeployReportResult 'completed'
    exit 0
}

function Get-NextClockTime {
    # Ближайшие часы:минуты не раньше чем через 10 минут: «до 02:00» днём - это ближайшая ночь.
    param([int]$Hour)
    $at = (Get-Date).Date.AddHours($Hour)
    if ($at -le (Get-Date).AddMinutes(10)) { $at = $at.AddDays(1) }
    return $at
}

function Invoke-ManualLocks {
    # Блокировки базы руками: показать, что стоит, и по выбору человека поставить или снять блокировку начала сеансов
    # и блокировку регламентных заданий. Сеансы не завершаются. Каждое изменение - запись свойств базы в кластере и
    # проверка повторным чтением; в журнале deploy\locks\run.log - кто что поменял.
    param([string]$Which)
    $baseName = $script:TempBase; $user = $script:TempUser; $password = $script:TempPassword
    if ($Which -eq 'Prod') { $baseName = $script:ProdBase; $user = $script:ProdUser; $password = $script:ProdPassword }
    $isProd = ($Which -eq 'Prod')
    if (-not (Test-UiCanAsk)) { throw 'блокировки руками - только с человеком у экрана: запусти из меню гейта' }
    # Пока идёт обновление рабочей (deploy.lock занят), блокировки руками не трогаются: обновление ведёт их само.
    $guard = $null
    try { $guard = [System.IO.File]::Open((Join-Path $deployRoot 'deploy.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw 'идёт обновление рабочей (deploy.lock занят другим запуском): блокировки руками не трогаю, дождись его конца' }
    try {
        Write-SectionLine ("БЛОКИРОВКИ {0}" -f $baseName)
        Write-RunLog ("Блокировки руками: {0}, пользователь Windows {1}" -f $baseName, [Environment]::UserName)
        while ($true) {
            $link = Connect-ClusterAgent
            Show-BaseState -Link $link -BaseName $baseName -User $user -Password $password
            $target = Get-BaseInfo -Link $link -BaseName $baseName -User $user -Password $password
            $info = Read-BaseInfoAgain $target $baseName
            $sessionsOn = [bool]$info.SessionsDenied
            $jobsOn = [bool]$info.ScheduledJobsDenied
            $keys = @('1', '2', '0')
            $labels = @('Поставить блокировку начала сеансов', 'Поставить блокировку регламентных заданий', 'Готово, выйти')
            if ($sessionsOn) { $labels[0] = 'Снять блокировку начала сеансов' }
            if ($jobsOn) { $labels[1] = 'Снять блокировку регламентных заданий' }
            # ** Хлебников С.Ю. 20261120 База закрыта пунктом «Закрыть»: открывать лучше им - снимется и его запрет регламентных.
            $lockNotes = New-Object System.Collections.Generic.List[string]
            $lockNotes.Add('Сеансы, которые уже открыты, не завершаются.')
            try {
                $closeRecord = Read-CloseRecord $baseName
                if ($null -ne $closeRecord) { $lockNotes.Add(('База {0}. Открывать лучше там же: снимется и запрет регламентных, поставленный закрытием; {1}.' -f (Get-CloseRecordText $closeRecord), (Get-OpenBaseHint $baseName))) }
            }
            catch { $lockNotes.Add($_.Exception.Message) }
            $answer = Read-UiChoice -Header ("Блокировки {0}: что сделать?" -f $baseName) -Keys $keys -Labels $labels -CancelKey '0' -DefaultKey '0' `
                -Notes $lockNotes.ToArray()
            if ($answer -ne '1' -and $answer -ne '2') { break }
            $done = ''
            if ($answer -eq '1' -and -not $sessionsOn) {
                $until1 = (Get-Date).AddHours(1); $until3 = (Get-Date).AddHours(3)
                $night = Get-NextClockTime 2; $morning = Get-NextClockTime 8
                $period = Read-UiChoice -Header ("Блокировка начала сеансов {0}: до какого времени?" -f $baseName) -Keys @('1', '2', '3', '4', '0') -Labels @(
                    ('на час, до {0}' -f $until1.ToString('HH:mm')), ('на 3 часа, до {0}' -f $until3.ToString('HH:mm')),
                    ('до {0}' -f $night.ToString('dd.MM HH:mm')), ('до {0}' -f $morning.ToString('dd.MM HH:mm')), 'Не ставить') -CancelKey '0' -DefaultKey '0'
                $until = $null
                switch ($period) { '1' { $until = $until1 } '2' { $until = $until3 } '3' { $until = $night } '4' { $until = $morning } }
                if ($null -eq $until) { continue }
                $code = $script:UnlockCode
                if ([string]::IsNullOrEmpty($code)) { $code = '123'; Write-Line '  UnlockCode пустой: код разрешения входа - 123 (как у обновления рабочей)' 'Yellow' }
                if ($isProd -and -not (Confirm-Ui -Question ("Закрыть вход в {0} до {1}? Новые сеансы не откроются (кроме входа с кодом разрешения), открытые останутся." -f $baseName, $until.ToString('dd.MM HH:mm')) -Yes 'Да, закрыть вход' -No 'Нет' -DefaultNo)) { continue }
                $from = (Get-Date).AddMinutes(-30)
                $info.DeniedFrom = $from.AddTicks(-($from.Ticks % [timespan]::TicksPerSecond))
                $info.DeniedTo = $until.AddTicks(-($until.Ticks % [timespan]::TicksPerSecond))
                $info.PermissionCode = $code
                $info.DeniedMessage = ('Технические работы, вход в программу закрыт до {0}' -f $until.ToString('dd.MM HH:mm'))
                $info.SessionsDenied = $true
                $null = $target.Process.UpdateInfoBase($info)
                $check = Read-BaseInfoAgain $target $baseName
                if (-not [bool]$check.SessionsDenied -or [string]$check.PermissionCode -cne $code) { throw 'запись блокировки начала сеансов не подтвердилась: проверь в консоли кластера' }
                $done = ('поставил блокировку начала сеансов до {0}' -f $until.ToString('dd.MM HH:mm'))
            }
            elseif ($answer -eq '1') {
                if ([string]$info.PermissionCode -cne [string]$script:UnlockCode) {
                    Write-Line '  код разрешения у этой блокировки не тот, что UnlockCode: её ставил не гейт (консоль кластера, админ)' 'Yellow'
                }
                if ($isProd -and -not (Confirm-Ui -Question ("Открыть вход в {0}? Блокировка начала сеансов будет снята." -f $baseName) -Yes 'Да, открыть вход' -No 'Нет' -DefaultNo)) { continue }
                $info.SessionsDenied = $false
                $null = $target.Process.UpdateInfoBase($info)
                if ([bool](Read-BaseInfoAgain $target $baseName).SessionsDenied) { throw 'снятие блокировки начала сеансов не подтвердилось: проверь в консоли кластера' }
                $done = 'снял блокировку начала сеансов'
            }
            elseif (-not $jobsOn) {
                if ($isProd -and -not (Confirm-Ui -Question ("Запретить регламентные задания {0}? Обмены и прочие задания не запустятся, пока запрет не снимут." -f $baseName) -Yes 'Да, запретить' -No 'Нет' -DefaultNo)) { continue }
                $info.ScheduledJobsDenied = $true
                $null = $target.Process.UpdateInfoBase($info)
                if (-not [bool](Read-BaseInfoAgain $target $baseName).ScheduledJobsDenied) { throw 'запрет регламентных заданий не подтвердился: проверь в консоли кластера' }
                $done = 'поставил блокировку регламентных заданий'
            }
            else {
                if ($isProd -and -not (Confirm-Ui -Question ("Снять запрет регламентных заданий {0}? Задания начнут запускаться по расписанию." -f $baseName) -Yes 'Да, снять' -No 'Нет' -DefaultNo)) { continue }
                $info.ScheduledJobsDenied = $false
                $null = $target.Process.UpdateInfoBase($info)
                if ([bool](Read-BaseInfoAgain $target $baseName).ScheduledJobsDenied) { throw 'снятие запрета регламентных заданий не подтвердилось: проверь в консоли кластера' }
                $done = 'снял блокировку регламентных заданий'
            }
            Write-Line ("  {0}: {1}" -f $baseName, $done) 'Green'
            Write-RunLog ("{0}: {1}" -f $baseName, $done)
            Write-Host ''
        }
    }
    finally { if ($null -ne $guard) { $guard.Dispose() } }
}

if ($ManualLocks) {
    Invoke-ManualLocks $LocksBase
    Set-DeployReportResult 'completed'
    exit 0
}

# ** Хлебников С.Ю. 20261120 Закрыть базу для пользователей и открыть её (-CloseBase/-OpenBase). Закрытие: предупреждение
# (блокировка начала сеансов с времени через CloseWarnMinutes - клиенты БСП показывают предупреждение и в это время
# закрываются сами), в это время запрет регламентных заданий и завершение оставшихся сеансов, конфигуратор - по
# вопросу. Блокировки остаются до открытия - ради них пункт и нужен; что поставлено - в файле закрытия. Не дошло до
# завершения сеансов (отмена, ошибка) - всё, что успело поставить, снимается сразу. Открытие снимает только своё.
function Format-CloseMinutes {
    param([double]$Minutes)
    if ($Minutes -eq [Math]::Floor($Minutes)) { return ([string][int]$Minutes) }
    return $Minutes.ToString('0.##', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Save-CloseRecord {
    # Файл закрытия - заменой (обрыв посреди записи не портит прежний); своих блокировок не осталось - файл убирается.
    param([string]$BaseName, $State, $Info)
    $file = Get-CloseFile $BaseName
    if ($null -eq $State -or (-not $State.Expected.Count -and -not $State.JobsSet)) {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        return
    }
    New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
    $record = [ordered]@{}
    foreach ($key in @($Info.Keys)) { $record[$key] = $Info[$key] }
    $record['marker'] = $State.Marker
    $record['jobsSet'] = [bool]$State.JobsSet
    $record['before'] = ConvertTo-LockJson $State.Before
    $record['expected'] = @(foreach ($one in $State.Expected) { ConvertTo-LockJson $one })
    $temp = $file + '.tmp'
    [System.IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $record -Depth 6), $Utf8Bom)
    # [NullString]::Value - без резервной копии: $null PowerShell передал бы пустой строкой.
    if (Test-Path -LiteralPath $file) { [System.IO.File]::Replace($temp, $file, [NullString]::Value) }
    else { [System.IO.File]::Move($temp, $file) }
}

function Get-CloseLockState {
    # Блокировки закрытия из его файла - в том виде, в каком их ждут Test-GateSessionLock и Restore-GateLocks.
    param($Record)
    $state = New-GateLockState
    $state.Marker = [string](Get-JsonValue $Record 'marker' '')
    $state.JobsSet = [bool](Get-JsonValue $Record 'jobsSet' $false)
    $state.Before = ConvertFrom-LockJson (Get-JsonValue $Record 'before' $null)
    $state.Expected = @(foreach ($one in @(Get-JsonValue $Record 'expected' @())) { ConvertFrom-LockJson $one })
    return $state
}

function Write-CloseHistory {
    # Закрытия и открытия баз - в deploy\close\history.log, не стирается (run.log папки пишется каждый раз заново).
    param([string]$Text)
    $file = Join-Path (Join-Path $deployRoot 'close') 'history.log'
    try { [System.IO.File]::AppendAllText($file, ("{0} {1}`r`n" -f (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'), (Get-MaskedLine $Text)), $Utf8Bom) }
    catch { Write-RunLog ('history.log не записался: ' + $_.Exception.Message) }
}

function Wait-CloseWarning {
    # После предупреждения: ждать начала блокировки и ещё минуту (клиенты БСП проверяют её раз в минуту и закрываются
    # сами), все вышли раньше - сразу. Ответ: '1' - не ждать, '2' - отмена, 'empty' - вышли все, 'time' - время вышло.
    param([datetime]$LockAt)
    $graceSec = [Math]::Min(70, [Math]::Max(3, [int]($closeWarnMinutes * 60)))
    $script:CloseLockAt = $LockAt
    $script:CloseDeadline = $LockAt.AddSeconds($graceSec)
    $script:CloseLink = Connect-ClusterAgent
    $script:CloseShown = ''
    $header = "Пользователи {0} предупреждены: в {1} вход закрывается, в {2} оставшиеся сеансы завершу сам; все выйдут раньше - закрою сразу. Или:" -f `
        $script:CloseBaseName, $LockAt.ToString('HH:mm'), $script:CloseDeadline.ToString('HH:mm:ss')
    return (Read-UiChoice -Header $header -Dock -Keys @('1', '2') -CancelKey '2' -Labels @(
            'Не ждать: закрыть сейчас и завершить сеансы',
            'Отмена: снять предупреждение, базу не закрывать') -Poll {
            $list = @(Get-BaseSessions $script:CloseLink $script:CloseBaseName)
            $late = ((Get-Date) -ge $script:CloseDeadline)
            if (@($list | Where-Object { $_.IsError }).Count -gt 0) { if ($late) { return 'time' }; return '' }
            $users = @($list | Where-Object { -not $_.IsDesigner })
            if ($users.Count -eq 0) { return 'empty' }
            if ($late) { return 'time' }
            $minutesLeft = [int][Math]::Ceiling(($script:CloseLockAt - (Get-Date)).TotalMinutes)
            $shown = "вход закрыт, сеансов осталось: {0}" -f $users.Count
            if ($minutesLeft -gt 0) { $shown = "до закрытия {0} мин, сеансов: {1}" -f $minutesLeft, $users.Count }
            if ($shown -ne $script:CloseShown) { $script:CloseShown = $shown; Write-Host ('  ' + $shown) -ForegroundColor DarkGray }
            return ''
        })
}

function Get-UserSessions {
    # Сеансы базы, кроме конфигуратора. Failed - список не прочитан: пустой Users тогда не значит «никого нет»
    # (ревью #44). Что не прочиталось - в журнал и на экран.
    param($Link, [string]$BaseName)
    $all = @(Get-BaseSessions $Link $BaseName)
    $errors = @($all | Where-Object { $_.IsError })
    foreach ($entry in $errors) { Write-Line ('  сеансы не прочитал: ' + $entry.Text) 'Yellow' }
    return [pscustomobject]@{ Users = @($all | Where-Object { -not $_.IsError -and -not $_.IsDesigner }); Failed = ($errors.Count -gt 0) }
}

function Invoke-CloseBase {
    param([string]$Which)
    $baseName = $script:TempBase; $user = $script:TempUser; $password = $script:TempPassword
    if ($Which -eq 'Prod') { $baseName = $script:ProdBase; $user = $script:ProdUser; $password = $script:ProdPassword }
    $isProd = ($Which -eq 'Prod')
    # Для проверок внутри ожидания (Poll) и повторного чтения свойств: блок кода видит только переменные скрипта.
    $script:CloseBaseName = $baseName
    if (-not (Test-UiCanAsk)) { throw 'закрыть базу - только с человеком у экрана: запусти из меню гейта' }
    # Пока идёт обновление рабочей или блокировки руками (deploy.lock занят), базу не закрываю: блокировки ведут они.
    $guard = $null
    try { $guard = [System.IO.File]::Open((Join-Path $deployRoot 'deploy.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw 'deploy.lock занят другим запуском (обновление рабочей, блокировки руками): базу не закрываю, дождись его конца' }
    $state = $null
    $info = [ordered]@{}
    # Дошли до завершения сеансов - блокировки остаются, что бы ни случилось дальше; до того - снимаются в finally.
    $keep = $false
    try {
        Write-Line ("ЗАКРЫТЬ {0} ДЛЯ ПОЛЬЗОВАТЕЛЕЙ" -f $baseName) 'Cyan'
        Write-RunLog ("Закрыть базу: {0}, пользователь Windows {1}" -f $baseName, [Environment]::UserName)
        $record = Read-CloseRecord $baseName
        if ($null -ne $record) {
            $script:DeployBranchOutcome = 'unchanged'
            Write-Line ("  {0} уже {1}; {2}" -f $baseName, (Get-CloseRecordText $record), (Get-OpenBaseHint $baseName)) 'Yellow'
            return
        }
        $link = Connect-ClusterAgent
        Show-BaseState -Link $link -BaseName $baseName -User $user -Password $password
        $target = Get-BaseInfo -Link $link -BaseName $baseName -User $user -Password $password
        $current = Read-BaseInfoAgain $target $baseName
        if ([bool]$current.SessionsDenied) {
            $script:DeployBranchOutcome = 'blocked'
            Write-Line ("  на {0} уже стоит блокировка начала сеансов: закрываю только базу без неё. Сними её («Блокировки рабочей базы» или консоль кластера) и закрой снова." -f $baseName) 'Yellow'
            return
        }

        $keys = New-Object System.Collections.Generic.List[string]
        $labels = New-Object System.Collections.Generic.List[string]
        if ($closeWarnMinutes -gt 0) { $keys.Add('1'); $labels.Add(("Предупредить пользователей и закрыть через {0} мин" -f (Format-CloseMinutes $closeWarnMinutes))) }
        $keys.Add('2'); $labels.Add('Закрыть сейчас, без предупреждения')
        $keys.Add('0'); $labels.Add('Отмена')
        $how = Read-UiChoice -Header ("Закрыть {0} для пользователей: когда?" -f $baseName) -Keys $keys.ToArray() -Labels $labels.ToArray() -CancelKey '0' -DefaultKey $keys[0] -Notes @(
            'В назначенное время вход закрывается (кроме входа с кодом разрешения), регламентные задания запрещаются, оставшиеся сеансы завершаются; конфигуратор - по вопросу.',
            ('Блокировки остаются, пока базу не откроют: {0}.' -f (Get-OpenBaseHint $baseName)))
        if ($how -ne '1' -and $how -ne '2') { Write-Line '  отмена: ничего не менял'; $script:DeployBranchOutcome = 'cancelled'; return }
        $warn = ($how -eq '1')
        $lockAt = Get-Date
        if ($warn) { $lockAt = $lockAt.AddSeconds($closeWarnMinutes * 60) }

        $until1 = $lockAt.AddHours(1); $until3 = $lockAt.AddHours(3)
        $night = Get-NextClockTime 2; $morning = Get-NextClockTime 8
        if ($night -le $lockAt.AddMinutes(30)) { $night = $night.AddDays(1) }
        if ($morning -le $lockAt.AddMinutes(30)) { $morning = $morning.AddDays(1) }
        $period = Read-UiChoice -Header ("Вход в {0} закрыть до какого времени?" -f $baseName) -Keys @('1', '2', '3', '4', '0') -Labels @(
            ('на час, до {0}' -f $until1.ToString('dd.MM HH:mm')), ('на 3 часа, до {0}' -f $until3.ToString('dd.MM HH:mm')),
            ('до {0}' -f $night.ToString('dd.MM HH:mm')), ('до {0}' -f $morning.ToString('dd.MM HH:mm')), 'Отмена') -CancelKey '0' -DefaultKey '2' -Notes @(
            'Открыть раньше - тем же меню. Срок - на случай, если забыть открыть: в это время вход откроется сам, а запрет регламентных заданий останется до «Открыть».')
        $until = $null
        switch ($period) { '1' { $until = $until1 } '2' { $until = $until3 } '3' { $until = $night } '4' { $until = $morning } }
        if ($null -eq $until) { Write-Line '  отмена: ничего не менял'; $script:DeployBranchOutcome = 'cancelled'; return }

        $whenText = 'Сейчас вход закроется'
        if ($warn) { $whenText = ('Сейчас пользователи увидят предупреждение, в {0} вход закроется' -f $lockAt.ToString('HH:mm')) }
        if ($isProd) {
            $question = "Закрыть {0}? {1} до {2} (кроме входа с кодом разрешения), регламентные задания будут запрещены, оставшиеся сеансы - завершены." -f `
                $baseName, $whenText, $until.ToString('dd.MM HH:mm')
            if (-not (Confirm-Ui -Question $question -Yes 'Да, закрыть' -No 'Нет' -DefaultNo)) { Write-Line '  отмена: ничего не менял'; $script:DeployBranchOutcome = 'cancelled'; return }
        }

        $state = New-GateLockState
        $info['base'] = $baseName
        $info['which'] = $Which
        $info['target'] = [string]$target.Identity
        $info['status'] = 'warning'
        $info['by'] = [Environment]::UserName
        $info['startedAt'] = (Get-Date).ToString('dd.MM.yyyy HH:mm:ss')
        $info['lockAt'] = $lockAt.ToString('dd.MM.yyyy HH:mm')
        $info['until'] = $until.ToString('dd.MM.yyyy HH:mm')
        $info['closedAt'] = ''
        $from = $lockAt
        $message = "Технические работы: в {0} программа закроется, вход будет закрыт до {1}. Сохраните работу и выйдите из программы до {0}." -f `
            $lockAt.ToString('HH:mm'), $until.ToString('dd.MM HH:mm')
        if (-not $warn) {
            # Сразу: начало на 30 минут раньше - часы сервера и этой машины могут расходиться.
            $from = $lockAt.AddMinutes(-30)
            $message = "Технические работы, вход в программу закрыт до {0}" -f $until.ToString('dd.MM HH:mm')
        }
        try { Set-GateSessionLock $state $target $from $until $script:UnlockCode $message { param($t) Read-BaseInfoAgain $t $script:CloseBaseName } }
        finally { Save-CloseRecord $baseName $state $info }
        if ($warn) {
            Write-Line ("  поставил блокировку начала сеансов с {0} до {1}: пользователи видят предупреждение, в {0} их программы закроются сами" -f $lockAt.ToString('HH:mm'), $until.ToString('dd.MM HH:mm')) 'Green'
            Write-RunLog ("Предупреждение пользователей {0}: блокировка начала сеансов с {1}" -f $baseName, $lockAt.ToString('HH:mm:ss'))
            $answer = Wait-CloseWarning $lockAt
            if ($answer -eq '2') { Write-Line '  закрытие отменено: снимаю предупреждение, база остаётся открытой' 'Yellow'; $script:DeployBranchOutcome = 'cancelled'; return }
            if ($answer -eq 'empty') { Write-Line ("  в {0} сеансов пользователей не осталось" -f $baseName) 'Green' }
            if ($answer -eq 'time') { Write-Line ("  {0}: время вышло" -f (Get-Date -Format 'HH:mm')) }
        }

        # Свойства - заново: за время ожидания соединение с агентом могло устареть, новое подтверждает ту же цель.
        $link = Connect-ClusterAgent
        $target = Get-BaseInfo -Link $link -BaseName $baseName -User $user -Password $password
        $current = Read-BaseInfoAgain $target $baseName
        if (-not (Test-GateSessionLock $state $current)) { throw 'блокировку начала сеансов изменили или сняли во время предупреждения: базу не закрываю' }
        # Регламентные - до завершения сеансов: иначе фоновые задания запустятся снова.
        $jobsNew = $false
        try { $jobsNew = Set-GateJobsLock $state $target { param($t) Read-BaseInfoAgain $t $script:CloseBaseName } }
        finally { Save-CloseRecord $baseName $state $info }
        if ($jobsNew) { Write-Line '  поставил блокировку регламентных заданий' 'Green' }
        else { Write-Line '  регламентные задания были запрещены до закрытия: так и оставляю, при открытии этот запрет не снимется' }
        if ($warn) {
            # Сообщение - уже не предупреждение, а «вход закрыт»: его видит тот, кто пробует войти. Все вышли раньше
            # или «не ждать» - начало блокировки ещё и переносится на сейчас, иначе до него в базу можно было бы войти.
            $early = ((Get-Date) -lt $lockAt)
            $from = $lockAt
            if ($early) { $from = (Get-Date).AddMinutes(-30) }
            $message = "Технические работы, вход в программу закрыт до {0}" -f $until.ToString('dd.MM HH:mm')
            try { Set-GateSessionLock $state $target $from $until $script:UnlockCode $message { param($t) Read-BaseInfoAgain $t $script:CloseBaseName } }
            finally { Save-CloseRecord $baseName $state $info }
            if ($early) { Write-Line '  блокировка начала сеансов действует с этой минуты' 'Green' }
        }

        $info['status'] = 'closed'
        $info['closedAt'] = (Get-Date).ToString('dd.MM.yyyy HH:mm:ss')
        Save-CloseRecord $baseName $state $info
        Test-UiStop
        $keep = $true
        $jobsText = 'регламентные задания запрещены'
        if (-not $state.JobsSet) { $jobsText = 'регламентные задания были запрещены до закрытия' }
        Write-CloseHistory ("{0} закрыта: вход до {1}, {2}; пользователь Windows {3}" -f $baseName, $until.ToString('dd.MM.yyyy HH:mm'), $jobsText, [Environment]::UserName)

        # Сеансы, кроме конфигуратора: завершить; зависший клиент или фоновое задание может уйти не сразу - до трёх раз.
        # Список не прочитался - не «никого нет»: прочитать ещё раз, завершать - когда прочитался.
        $seen = Get-UserSessions $link $baseName
        $stopped = 0
        for ($try = 1; $try -le 3 -and ($seen.Failed -or $seen.Users.Count -gt 0); $try++) {
            if (-not $seen.Failed) {
                try {
                    foreach ($line in @(Stop-BaseSessions -Link $link -BaseName $baseName)) {
                        Write-Line ('  ' + $line)
                        if ($line.EndsWith(' - команда завершения принята')) { $stopped++ }
                    }
                }
                catch { Write-Line ('  завершить сеансы не смог: ' + $_.Exception.Message) 'Yellow' }
            }
            Wait-UiDelay -Seconds 3
            $seen = Get-UserSessions $link $baseName
        }
        $sessionsDone = (-not $seen.Failed -and $seen.Users.Count -eq 0)
        if ($seen.Failed) { Write-Line '  сеансы прочитать не смог: завершены ли все, не знаю' 'Yellow' }
        elseif ($seen.Users.Count -gt 0) {
            Write-Line ("  не завершились сеансы: {0}" -f $seen.Users.Count) 'Yellow'
            foreach ($entry in $seen.Users) { Write-Line ('    ' + $entry.Text) 'Yellow' }
        }
        $designers = @(Get-BaseSessions $link $baseName | Where-Object { -not $_.IsError -and $_.IsDesigner })
        if ($designers.Count -gt 0) {
            foreach ($entry in $designers) { Write-Line ('  конфигуратор: ' + $entry.Text) 'Yellow' }
            $script:CloseLink = $link
            $answer = Read-UiChoice -Header ("В {0} открыт конфигуратор. Закрой его сам - увижу и продолжу, или:" -f $baseName) -Keys @('1', '2') -CancelKey '2' -DefaultKey '2' -Labels @(
                'Закрыть отсюда (сеанс прерывается, несохранённые правки в нём пропадут)', 'Оставить конфигуратор открытым') -Poll {
                $now = @(Get-BaseSessions $script:CloseLink $script:CloseBaseName)
                if (@($now | Where-Object { $_.IsError }).Count -eq 0 -and @($now | Where-Object { $_.IsDesigner }).Count -eq 0) { return 'closed' }
                return ''
            }
            if ($answer -eq '1') { foreach ($line in @(Stop-BaseSessions -Link $link -BaseName $baseName -Designers)) { Write-Line ('  ' + $line) } }
            elseif ($answer -eq 'closed') { Write-Line '  конфигуратор закрыт' 'Green' }
            else { Write-Line '  конфигуратор оставил открытым' }
        }

        Write-Host ''
        if ($sessionsDone) {
            Write-Line ("{0} ЗАКРЫТА: вход закрыт до {1} (войти можно только с кодом разрешения UnlockCode), {2}, завершено сеансов: {3}." -f `
                $baseName, $until.ToString('dd.MM.yyyy HH:mm'), $jobsText, $stopped) 'Green'
        }
        else {
            # Вход закрыт, но что сеансов пользователей не осталось, не подтверждено: не зелёный итог и код возврата 1.
            $script:CloseUnconfirmed = $true
            Write-Line ("{0}: ВХОД ЗАКРЫТ до {1}, {2}, но сеансы пользователей завершены не все или не прочитаны (завершено: {3}). Проверь «Показать состояние баз»; оставшиеся - консоль кластера." -f `
                $baseName, $until.ToString('dd.MM.yyyy HH:mm'), $jobsText, $stopped) 'Yellow'
        }
        Write-Line ('  ' + (Get-OpenBaseHint $baseName) + '. Блокировки снимутся только те, что поставило закрытие.')
    }
    finally {
        if (-not $keep -and $null -ne $state -and ($state.Expected.Count -or $state.JobsSet)) {
            try {
                $undoTarget = Get-BaseInfo -Link (Connect-ClusterAgent) -BaseName $baseName -User $user -Password $password
                $released = Restore-GateLocks $state $undoTarget $true { param($t) Read-BaseInfoAgain $t $script:CloseBaseName }
                if ($released) { Write-Line ("  снял с {0}: {1} - база открыта, как была до закрытия" -f $baseName, $released) 'Green' }
                Write-RunLog ("Закрытие {0} не закончено, снято: {1}" -f $baseName, $released)
            }
            catch { Write-Line ("  НЕ СНЯЛ или не подтвердил снятие блокировок {0}: {1}. {2}; или консоль кластера." -f $baseName, $_.Exception.Message, (Get-OpenBaseHint $baseName)) 'Red' }
            try { Save-CloseRecord $baseName $state $info } catch { Write-Line ('  файл закрытия не записался: ' + $_.Exception.Message) 'Red' }
        }
        if ($null -ne $guard) { $guard.Dispose() }
    }
}

function Invoke-OpenBase {
    # Открыть базу, закрытую -CloseBase: по файлу закрытия снять только своё - блокировку начала сеансов (к параметрам
    # до закрытия, если её с тех пор не меняли) и запрет регламентных (если его ставило закрытие). Чужое не трогается.
    # На рабочей потом - вход без кода разрешения, как после обновления.
    param([string]$Which)
    $baseName = $script:TempBase; $user = $script:TempUser; $password = $script:TempPassword
    if ($Which -eq 'Prod') { $baseName = $script:ProdBase; $user = $script:ProdUser; $password = $script:ProdPassword }
    $isProd = ($Which -eq 'Prod')
    $script:CloseBaseName = $baseName
    if (-not (Test-UiCanAsk)) { throw 'открыть базу - только с человеком у экрана: запусти из меню гейта' }
    $guard = $null
    try { $guard = [System.IO.File]::Open((Join-Path $deployRoot 'deploy.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw 'deploy.lock занят другим запуском (обновление рабочей, блокировки руками, закрытие базы): дождись его конца' }
    try {
        Write-Line ("ОТКРЫТЬ {0} ДЛЯ ПОЛЬЗОВАТЕЛЕЙ" -f $baseName) 'Cyan'
        Write-RunLog ("Открыть базу: {0}, пользователь Windows {1}" -f $baseName, [Environment]::UserName)
        $record = Read-CloseRecord $baseName
        $link = Connect-ClusterAgent
        Show-BaseState -Link $link -BaseName $baseName -User $user -Password $password
        if ($null -eq $record) {
            $script:DeployBranchOutcome = 'unchanged'
            Write-Line ("  {0} не закрывалась пунктом «Закрыть»: снимать нечего. Блокировки руками - «Блокировки рабочей базы»." -f $baseName) 'Yellow'
            return
        }
        $target = Get-BaseInfo -Link $link -BaseName $baseName -User $user -Password $password
        $savedTarget = [string](Get-JsonValue $record 'target' '')
        if (-not $savedTarget -or $savedTarget -cne [string]$target.Identity) {
            # Сверять нечего: файл про ту базу, где ставились блокировки, - он остаётся.
            Write-Line ("  файл закрытия {0} записан для другого кластера или ИБ, чем в текущем профиле {1}\{2}: не сверяю и не снимаю. Блокировки той базы - консоль кластера." -f (Get-CloseFile $baseName), $script:Server, $baseName) 'Yellow'
            $script:DeployBranchOutcome = 'blocked'
            Write-RunLog ("Файл закрытия: цель «{0}» не совпала с текущей" -f $savedTarget)
            return
        }
        $state = Get-CloseLockState $record
        $now = Read-BaseInfoAgain $target $baseName
        $own = New-Object System.Collections.Generic.List[string]
        if ($state.Expected.Count) {
            if ($null -ne $state.Before -and (Test-GateSessionLock $state $now)) { $own.Add('блокировку начала сеансов') }
            else {
                $state.Expected = @()
                if ([bool]$now.SessionsDenied) { Write-Line '  блокировка начала сеансов стоит, но не та, что ставило закрытие (её поменяли): не трогаю' 'Yellow' }
            }
        }
        if ($state.JobsSet) {
            if ([bool]$now.ScheduledJobsDenied) { $own.Add('запрет регламентных заданий') }
            else { $state.JobsSet = $false }
        }
        if ($own.Count -eq 0) {
            Write-Line ("  блокировок, поставленных закрытием, на {0} уже нет: убираю файл закрытия" -f $baseName) 'Green'
            Save-CloseRecord $baseName $null @{}
            $script:DeployBranchOutcome = 'unchanged'
            Write-CloseHistory ("{0}: файл закрытия убран, блокировок закрытия на базе уже не было" -f $baseName)
            return
        }
        if ($isProd -and -not (Confirm-Ui -Question ("Открыть {0}: снять {1}?" -f $baseName, ($own -join ' и ')) -Yes 'Да, открыть' -No 'Нет' -DefaultNo)) {
            $script:DeployBranchOutcome = 'cancelled'
            Write-Line '  оставил как есть: база закрыта'
            return
        }
        $released = Restore-GateLocks $state $target $true { param($t) Read-BaseInfoAgain $t $script:CloseBaseName }
        # Снятое подтверждено (иначе Restore-GateLocks остановился бы) - файл больше не нужен.
        Save-CloseRecord $baseName $null @{}
        if ($released) { Write-Line ("Снял с {0}: {1}." -f $baseName, $released) 'Green' }
        $lockReleased = ($released -and ([string]$released).Contains('начала сеансов'))
        $closedText = [string](Get-JsonValue $record 'closedAt' '')
        $closedAt = [datetime]::MinValue
        if ($lockReleased -and $closedText -and [datetime]::TryParseExact($closedText, 'dd.MM.yyyy HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$closedAt)) {
            $span = (Get-Date) - $closedAt
            if ($span.TotalSeconds -lt 0) { $span = [timespan]::Zero }
            Write-Line ("  Простой {0}: {1} ч {2:00} мин (вход закрыт {3}, открыт {4})" -f $baseName, [int][Math]::Floor($span.TotalHours), $span.Minutes, $closedText, (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'))
        }
        Write-CloseHistory ("{0} открыта, снял: {1}; пользователь Windows {2}" -f $baseName, $released, [Environment]::UserName)
        if ($isProd -and $lockReleased) {
            $plainLogin = Test-ProdPlainLogin
            $plainColor = 'Green'
            if ($plainLogin.Status -eq 'FAIL') { $plainColor = 'Red' } elseif ($plainLogin.Status -ne 'OK') { $plainColor = 'Yellow' }
            Write-Line ("[{0}] Вход без кода разрешения: {1}" -f $plainLogin.Status, $plainLogin.Text) $plainColor
        }
    }
    finally { if ($null -ne $guard) { $guard.Dispose() } }
}

if ($CloseBase -and $OpenBase) { throw '-CloseBase и -OpenBase вместе не задаются: закрыть или открыть' }
if ($CloseBase) {
    $script:CloseUnconfirmed = $false
    Invoke-CloseBase $LocksBase
    if ($script:CloseUnconfirmed) { Set-DeployReportResult 'failed'; exit 1 }
    Set-DeployReportResult $script:DeployBranchOutcome
    exit 0
}
if ($OpenBase) {
    Invoke-OpenBase $LocksBase
    Set-DeployReportResult $script:DeployBranchOutcome
    exit 0
}
# ** Хлебников С.Ю. 20261120 конец

# Get-ToolSourceHash — в common.ps1.

function Update-SelfCheckEpf {
    param([switch]$RequireCurrent) # ** Хлебников С.Ю. 20261124 Для записи с guardfile нужен действующий исполнитель.
    # Обработка самопроверки - из исходников поставки tools\src, как её собирает гейт перед прогоном (run.ps1,
    # Update-GateTools): после обновления гейта и до первого прогона на диске ещё прежняя сборка, а нужный режим мог
    # появиться только в новой. Собирает конфигуратор тестовой базы - рабочая для этого не открывается.
    # Не собралась - работаем с прежней.
    $xml = Join-Path (Resolve-RootPath 'tools\src') 'ВыполнитьПослеОбновления.xml'
    if (-not (Test-Path -LiteralPath $xml)) {
        if ($RequireCurrent) { throw 'Нет исходников исполнителя регистрации с проверкой версии' }
        return
    }
    $hash = Get-ToolSourceHash $xml
    $marker = $selfCheckEpf + '.source.txt'
    $built = ''
    if (Test-Path -LiteralPath $marker) { $built = ([System.IO.File]::ReadAllText($marker)).Trim() }
    if ((Test-Path -LiteralPath $selfCheckEpf) -and $built -eq $hash) { return }
    Write-Line '  обработка самопроверки собрана не из текущей поставки: собираю заново (конфигуратор тестовой базы)'
    $newFile = [System.IO.Path]::ChangeExtension($selfCheckEpf, '.new.epf')
    if (Test-Path -LiteralPath $newFile) { Remove-Item -LiteralPath $newFile -Force }
    New-Item -ItemType Directory -Path (Split-Path -Parent $selfCheckEpf) -Force | Out-Null
    $result = $null
    if ($script:UseIbcmdMetaIb -and $script:V8 -and (Get-Command Invoke-IbcmdImportEpf -ErrorAction SilentlyContinue)) {
        $ibLog = Join-Path $script:RunDir 'ibcmd_build_tool_ВыполнитьПослеОбновления.log'
        $useEmptySelfCheck = -not (Test-EpfXmlNeedsConfigMetadata -Xml $xml)
        $ib = if ($useEmptySelfCheck) {
            Invoke-IbcmdImportEpf -RootDir $script:Root -V8Exe $script:V8 -IbcmdExe $script:IbcmdExe -XmlPath $xml -OutFile $newFile -LogPath $ibLog -TimeoutSec $timeoutLoadSec -UseEmptyIb
        }
        else {
            Invoke-IbcmdImportEpf -RootDir $script:Root -V8Exe $script:V8 -IbcmdExe $script:IbcmdExe -XmlPath $xml -OutFile $newFile -LogPath $ibLog -TimeoutSec $timeoutLoadSec
        }
        if ($ib.Ok -and (Test-Path -LiteralPath $newFile -PathType Leaf)) {
            Write-RunLog ("Собрать обработку самопроверки из поставки: собрано через ibcmd ({0} с)" -f $ib.Seconds)
            $result = [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = $ib.Seconds; Log = $ib.Log; Lines = $ib.Lines }
        }
        else {
            if ($ib.NeedsSync) { $script:MetaIbNeedsSync = $true }
            if ($ib.Reason -eq 'no-ibcmd') {
                if (-not $script:IbcmdMissingLogged) {
                    $script:IbcmdMissingLogged = $true
                    Write-RunLog 'ibcmd.exe не найден (искал в 1c-ibcmd\bin, рядом с 1cv8.exe и в каталогах 1cv8) — разборка/сборка обработок идёт через Конфигуратор; для ускорения положите портативный bin в ci\1c-ibcmd\bin или установите компонент «Сервер 1С:Предприятия 8» без сервиса'
                }
            }
            elseif ($ib.Reason) {
                Write-RunLog ("Собрать обработку самопроверки из поставки: ibcmd не смог собрать ({0}), переключаюсь на Конфигуратор" -f $ib.Reason)
            }
        }
    }
    if ($null -eq $result) {
        $result = Invoke-Designer -BaseName $script:TempBase -Command @('/LoadExternalDataProcessorOrReportFromFiles', ('"{0}"' -f $xml), ('"{0}"' -f $newFile)) `
            -LogName 'build_tool_ВыполнитьПослеОбновления.log' -TimeoutSec $timeoutLoadSec -Title 'Собрать обработку самопроверки из поставки'
    }
    if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $newFile)) {
        if ($RequireCurrent) { throw 'Не собрался исполнитель регистрации с проверкой версии' }
        Write-Line ("  обработка самопроверки из поставки не собралась (код {0}): {1}. Беру прежнюю." -f $result.ExitCode, $result.Text) 'Yellow'
        return
    }
    if (Test-Path -LiteralPath $selfCheckEpf) { Copy-Item -LiteralPath $selfCheckEpf -Destination ($selfCheckEpf + '.old') -Force }
    Move-Item -LiteralPath $newFile -Destination $selfCheckEpf -Force
    [System.IO.File]::WriteAllText($marker, $hash, (New-Object System.Text.UTF8Encoding($false)))
    Write-RunLog ("Обработка самопроверки собрана из поставки: {0} (прежняя - {0}.old)" -f $selfCheckEpf)
    Write-Line '  √ Обработка самопроверки собрана из поставки' 'Green'
}

# ** Хлебников С.Ю. 20261202 Снимок расширений и обработок за одно COM-соединение; SHA-256 файлов - в памяти 1С через DataHashing (с откатом на запись во временный файл).
function Get-BaseSnapshotData {
    param([string]$BaseName, [string]$User, [string]$Password, [string]$Dir)
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    $reader = {
        param([string]$Line, [string]$Dir, [string]$FakeScript, [string]$FakeFile, [string[]]$ExcludedProcessings)
        if ($FakeScript) { . $FakeScript; $connector = New-FakeComConnector $FakeFile }
        else { $connector = New-Object -ComObject V83.COMConnector }
        $member = {
            param($Object, [string]$Name, [object[]]$Arguments = $null)
            if ($null -eq $Object) { throw ("нет объекта, у которого брать «{0}»" -f $Name) }
            if ([Runtime.InteropServices.Marshal]::IsComObject($Object)) {
                $flags = [System.Reflection.BindingFlags]::GetProperty
                $raw = $null
                if ($null -ne $Arguments) {
                    $flags = [System.Reflection.BindingFlags]::InvokeMethod
                    $raw = New-Object 'object[]' $Arguments.Count
                    for ($k = 0; $k -lt $Arguments.Count; $k++) { if ($null -ne $Arguments[$k]) { $raw[$k] = $Arguments[$k].PSObject.BaseObject } }
                }
                $comType = [type]::GetType('System.__ComObject')
                if ($null -eq $comType) { $comType = $Object.GetType() }
                try { return , ($comType.InvokeMember($Name, $flags, $null, $Object, $raw)) }
                catch {
                    $memberError = $_.Exception
                    while ($null -ne $memberError.InnerException) { $memberError = $memberError.InnerException }
                    throw ("{0}: {1}" -f $Name, [string]$memberError.Message)
                }
            }
            if ($null -ne $Arguments) { return , ($Object.$Name.Invoke($Arguments)) }
            return , ($Object.$Name)
        }
        $connection = $null
        $extItems = @{}
        $procFound = New-Object System.Collections.Generic.List[object]
        $configVersion = ''
        $stage = 'подключение'
        try {
            try { $connection = $connector.Connect($Line) }
            catch {
                $connectError = $_.Exception
                while ($null -ne $connectError.InnerException) { $connectError = $connectError.InnerException }
                throw ([string]$connectError.Message)
            }
            if ($null -eq $connection) { throw 'внешнее соединение не вернуло объект соединения' }
            try { $configVersion = [string](& $member (& $member $connection 'Metadata') 'Version') } catch { $configVersion = '' }

            $stage = 'расширения'
            $manager = $null
            $managerError = ''
            foreach ($managerName in @('ConfigurationExtensions', 'РасширенияКонфигурации')) {
                try { $manager = & $member $connection $managerName }
                catch { $manager = $null; $managerError = [string]$_.Exception.Message }
                if ($null -ne $manager) { break }
            }
            if ($null -eq $manager) {
                if (-not $managerError) { $managerError = 'свойство пустое' }
                throw ('расширения не прочитаны: РасширенияКонфигурации недоступны через внешнее соединение: {0} (диагностика - .\deploy.ps1 -ComCheck)' -f $managerError)
            }
            $list = $null
            $source = $null
            try { $source = & $member (& $member $connection 'ConfigurationExtensionsSource') 'Database' } catch { $source = $null }
            if ($null -ne $source) { try { $list = & $member $manager 'Get' @((& $member $connection 'NewObject' @('Structure')), $source) } catch { $list = $null } }
            if ($null -eq $list) { $list = & $member $manager 'Get' @() }
            if ($null -eq $list) { throw 'расширения не прочитаны: РасширенияКонфигурации.Получить() вернул пусто' }
            $count = [int](& $member $list 'Count' @())
            for ($i = 0; $i -lt $count; $i++) {
                $extension = & $member $list 'Get' @($i)
                $hash = ''
                try { $hash = [string](& $member $connection 'Base64String' @((& $member $extension 'HashSum'))) } catch { $hash = '' }
                $extItems[[string](& $member $extension 'Name')] = [pscustomobject]@{ Version = [string](& $member $extension 'Version'); Hash = $hash }
            }

            $stage = 'обработки'
            $query = $connection.NewObject('Query')
            $query.Text = 'ВЫБРАТЬ Спр.Наименование КАК Title, Спр.ИмяОбъекта КАК ObjName, Спр.Версия КАК Version, ' +
                'ПРЕДСТАВЛЕНИЕ(Спр.Вид) КАК Kind, Спр.ХранилищеОбработки КАК Storage, Спр.ПометкаУдаления КАК Deleted, ' +
                'ПРЕДСТАВЛЕНИЕ(Спр.Публикация) КАК Use, Спр.БезопасныйРежим КАК SafeMode, Спр.Ссылка КАК Ref ' +
                'ИЗ Справочник.ДополнительныеОтчетыИОбработки КАК Спр ГДЕ НЕ Спр.ПометкаУдаления'
            $selection = $query.Execute().Select()
            $shaEnum = $null
            if ([Runtime.InteropServices.Marshal]::IsComObject($connection)) {
                try {
                    $hashFunc = & $member $connection 'HashFunction'
                    $shaEnum = & $member $hashFunc 'SHA256'
                } catch { $shaEnum = $null }
            }
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                while ($selection.Next()) {
                    $objName = [string]$selection.Get(1)
                    $version = [string]$selection.Get(2)
                    if (-not $objName -or $objName -in $ExcludedProcessings) { continue }
                    $storage = $selection.Get(4)
                    if ($null -eq $storage -or $storage -is [System.DBNull]) { continue }
                    $data = $storage.Get()
                    if ($null -eq $data -or $data -is [System.DBNull]) { continue }
                    $refId = [guid]::Parse([string]$connection.String($selection.Get(8).UUID())).ToString()
                    $hash = ''
                    if ($null -ne $shaEnum) {
                        try {
                            $hasher = & $member $connection 'NewObject' @('DataHashing', $shaEnum)
                            $null = & $member $hasher 'Append' @($data)
                            $sumData = & $member $hasher 'HashSum'
                            $hex = [regex]::Replace(([string](& $member $connection 'GetHexStringFromBinaryData' @($sumData))).ToUpperInvariant(), '[^0-9A-F]', '')
                            if ($hex.Length -eq 64) { $hash = [regex]::Replace($hex, '(..)(?!$)', '$1-') }
                        } catch { $hash = '' }
                    }
                    if (-not $hash) {
                        $tmpFile = Join-Path $Dir ($refId + '.bin')
                        $data.Write($tmpFile)
                        if (-not (Test-Path -LiteralPath $tmpFile)) { continue }
                        $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($tmpFile)))
                        Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
                    }
                    $procFound.Add([pscustomobject]@{ ObjName = $objName; Version = $version; Hash = $hash; Ref = $refId })
                }
            }
            finally { $sha.Dispose() }
        }
        catch {
            if ($stage -eq 'обработки' -and [string]$_.Exception.Message -notlike 'обработки не выгружены:*') {
                throw ('обработки не выгружены: ' + [string]$_.Exception.Message)
            }
            throw
        }
        finally {
            foreach ($comObject in @($connection, $connector)) {
                if ($null -ne $comObject -and [Runtime.InteropServices.Marshal]::IsComObject($comObject)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject) }
            }
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
        }
        return [pscustomobject]@{ Extensions = $extItems; Processings = @($procFound.ToArray()); ConfigVersion = $configVersion }
    }
    $call = Invoke-UiBackground -ProgressTitle ("Прочитать расширения и обработки {0}" -f $BaseName) -Script $reader `
        -Arguments @((Get-ComConnectionLine $BaseName $User $Password), $Dir, $script:FakeComScript, [string]$env:CI_FAKE_COM, $excludedProcessings) `
        -Title ("Снимок {0}" -f $BaseName) -TimeoutSec ($comTimeoutSec * 3)
    $message = $call.Error
    if ($Password -and $message) { $message = $message.Replace($Password, '***') }
    if (-not $call.Ok -or $null -eq $call.Result) {
        if (-not $message) { $message = 'внешнее соединение ничего не вернуло' }
        if (Test-SessionLockError $message) { $message = 'Начало сеанса с информационной базой запрещено' }
        Write-RunLog ("Снимок {0} через COM не снят: {1}" -f $BaseName, $message)
        return [pscustomobject]@{ Ok = $false; Error = $message; Extensions = @{}; Processings = @(); ConfigVersion = '' }
    }
    return [pscustomobject]@{ Ok = $true; Error = ''; Extensions = $call.Result.Extensions; Processings = @($call.Result.Processings | Where-Object { $null -ne $_ }); ConfigVersion = [string](Get-UiField $call.Result 'ConfigVersion' '') }
}
# ** Хлебников С.Ю. 20261202 конец

# ** Хлебников С.Ю. 20261120 Снимок «что проверено» (#27): расширения - хеш-сумма конфигурации из базы, обработки -
# хеш файла справочника. Ошибка - в файле (ok = false), а не исключением: прогон гейта от снимка не зависит.
if ($SnapshotTemp) {
    $snapshot = [ordered]@{ time = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); base = $script:TempBase; ok = $false; error = ''; extensions = [ordered]@{}; processings = [ordered]@{}; processingCards = [ordered]@{} }
    try {
        $snapData = Get-BaseSnapshotData -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword -Dir (Join-Path $script:RunDir 'snapshot')
        if (-not $snapData.Ok) { throw $snapData.Error }
        foreach ($snapName in @($snapData.Extensions.Keys | Sort-Object)) {
            $snapItem = $snapData.Extensions[$snapName]
            $snapshot.extensions[[string]$snapName] = [ordered]@{ version = [string]$snapItem.Version; hash = [string]$snapItem.Hash }
        }
        foreach ($snapProc in @($snapData.Processings | Sort-Object ObjName)) {
            $snapshot.processingCards[[string]$snapProc.Ref] = [ordered]@{ name = $snapProc.ObjName; version = $snapProc.Version; hash = $snapProc.Hash }
            $snapshot.processings[[string]$snapProc.ObjName] = [ordered]@{ version = [string]$snapProc.Version; hash = [string]$snapProc.Hash }
        }
        $snapshot.ok = $true
        if ($snapData.ConfigVersion) { $script:MetaIbConfigVersion = [string]$snapData.ConfigVersion }
    }
    catch {
        $snapshot.error = [string]$_.Exception.Message
        if ($script:GateOperation) {
            Write-OperationEvent $script:GateOperation 'fail' @{stage='snapshot';status='failed'}
            $script:GateOperation.FinalStatus = 'failed'
        }
    }
    [System.IO.File]::WriteAllText($SnapshotTemp, (ConvertTo-Json -InputObject $snapshot -Depth 5), $Utf8Bom)
    if ($script:UseIbcmdMetaIb -and $snapshot.ok -and (Get-Command Start-GateMetaIbBackgroundSync -ErrorAction SilentlyContinue)) {
        try {
            $null = Start-GateMetaIbBackgroundSync -RootDir $script:Root -ConfigPath $Config -ConfigVersion $script:MetaIbConfigVersion
        }
        catch {
            Write-RunLog ("Фоновое обновление meta-ib не запущено: {0}" -f $_.Exception.Message)
        }
    }
    exit 0
}
# ** Хлебников С.Ю. 20261120 конец

if ($ComCheck) {
    # Диагностика внешнего соединения с temp. Чтение расширений через COM на машине гейта не работало: соединение
    # есть, а РасширенияКонфигурации у него в PowerShell пусто (тесты этого не видят: в них COM подставной).
    # Здесь - каждая попытка добраться до расширений и что она вернула, потом - итог обычного чтения
    # (Get-ExtensionStates). Только чтение, только temp: рабочая не трогается.
    Write-Host ''
    Write-SectionLine ("ПРОВЕРКА ВНЕШНЕГО СОЕДИНЕНИЯ С {0}, {1}" -f $script:TempBase, (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'))
    Write-Line ("  PowerShell {0}, процесс {1}-битный; только чтение, {2} не трогаю" -f $PSVersionTable.PSVersion, ([IntPtr]::Size * 8), $script:ProdBase)
    $probe = {
        param([string]$Line, [string]$FakeScript, [string]$FakeFile)
        $report = New-Object System.Collections.Generic.List[string]
        function Add-Probe {
            # Одна попытка: что вернула или чем упала. Действие отдаёт значение через запятую (коллекция 1С цела).
            param([string]$Label, [scriptblock]$Action)
            $value = $null
            try {
                $value = & $Action
                $text = 'пусто'
                if ($null -ne $value) {
                    if ([Runtime.InteropServices.Marshal]::IsComObject($value)) { $text = 'объект COM' }
                    else {
                        $text = [string]$value
                        if ($text.Length -gt 90) { $text = $text.Substring(0, 90) + '...' }
                        $text = '{0} «{1}»' -f $value.GetType().Name, $text
                    }
                }
                $report.Add(('[{0}] {1}: {2}' -f $(if ($null -ne $value) { 'есть' } else { 'пусто' }), $Label, $text))
            }
            catch {
                $failure = $_.Exception
                while ($null -ne $failure.InnerException) { $failure = $failure.InnerException }
                $report.Add(('[ошибка] {0}: {1}' -f $Label, (([string]$failure.Message) -replace '\s+', ' ')))
                $value = $null
            }
            return , $value
        }
        $late = {
            # Позднее связывание (IDispatch) напрямую, мимо PowerShell.
            param($Object, [string]$Name, [object[]]$Arguments = $null)
            $flags = [System.Reflection.BindingFlags]::GetProperty
            $raw = $null
            if ($null -ne $Arguments) {
                $flags = [System.Reflection.BindingFlags]::InvokeMethod
                $raw = New-Object 'object[]' $Arguments.Count
                for ($k = 0; $k -lt $Arguments.Count; $k++) { if ($null -ne $Arguments[$k]) { $raw[$k] = $Arguments[$k].PSObject.BaseObject } }
            }
            $comType = [type]::GetType('System.__ComObject')
            if ($null -eq $comType) { $comType = $Object.GetType() }
            return , ($comType.InvokeMember($Name, $flags, $null, $Object, $raw))
        }
        if ($FakeScript) { . $FakeScript; $connector = New-FakeComConnector $FakeFile }
        else { $connector = New-Object -ComObject V83.COMConnector }
        $connection = $null
        try {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            try { $connection = $connector.Connect($Line) }
            catch {
                $connectError = $_.Exception
                while ($null -ne $connectError.InnerException) { $connectError = $connectError.InnerException }
                $report.Add(('[ошибка] соединение: {0}' -f [string]$connectError.Message))
                return , $report.ToArray()
            }
            $report.Add(('[есть] соединение: за {0} с; объект COM: {1}' -f [int]$watch.Elapsed.TotalSeconds, [Runtime.InteropServices.Marshal]::IsComObject($connection)))
            try {
                $names = @($connection | Get-Member -ErrorAction Stop | ForEach-Object { [string]$_.Name })
                $about = @($names | Where-Object { $_ -match 'xtension|асширени|etadata|етаданн|NewObject' })
                $report.Add(('[есть] PowerShell видит у соединения членов: {0}; из нужных: {1}' -f $names.Count, $(if ($about.Count -gt 0) { $about -join ', ' } else { 'ни одного' })))
            }
            catch { $report.Add(('[ошибка] список членов соединения (Get-Member): {0}' -f [string]$_.Exception.Message)) }
            $conCom = [Runtime.InteropServices.Marshal]::IsComObject($connection)
            if (-not $conCom) { $report.Add('[есть] соединение - не объект COM (подставное): позднее связывание не проверяю') }
            $null = Add-Probe 'Метаданные.Версия, как видит PowerShell' { , $connection.Metadata.Version }
            if ($conCom) { $null = Add-Probe 'Метаданные.Версия, позднее связывание' { , (& $late (& $late $connection 'Metadata') 'Version') } }
            $managers = @(
                (Add-Probe 'менеджер, PowerShell: соединение.ConfigurationExtensions' { , $connection.ConfigurationExtensions }),
                (Add-Probe 'менеджер, PowerShell: соединение.РасширенияКонфигурации' { , $connection.'РасширенияКонфигурации' }),
                $(if ($conCom) { (Add-Probe 'менеджер, позднее связывание: ConfigurationExtensions' { , (& $late $connection 'ConfigurationExtensions') }) } else { $null }),
                $(if ($conCom) { (Add-Probe 'менеджер, позднее связывание: РасширенияКонфигурации' { , (& $late $connection 'РасширенияКонфигурации') }) } else { $null })
            )
            $manager = $null
            foreach ($candidate in $managers) { if ($null -ne $candidate) { $manager = $candidate; break } }
            if ($null -eq $manager) { $report.Add('[пусто] менеджер расширений не получен ни одним способом: дальше проверять нечем') }
            else {
                $isCom = [Runtime.InteropServices.Marshal]::IsComObject($manager)
                $lists = @(
                    (Add-Probe 'список, PowerShell: менеджер.Get()' { , $manager.Get() }),
                    $(if ($isCom) { (Add-Probe 'список, позднее связывание: Get()' { , (& $late $manager 'Get' @()) }) } else { $null }),
                    $(if ($isCom) { (Add-Probe 'список, позднее связывание: Получить()' { , (& $late $manager 'Получить' @()) }) } else { $null })
                )
                $list = $null
                foreach ($candidate in $lists) { if ($null -ne $candidate) { $list = $candidate; break } }
                if ($null -eq $list) { $report.Add('[пусто] список расширений не получен ни одним способом') }
                else {
                    $listCom = [Runtime.InteropServices.Marshal]::IsComObject($list)
                    $null = Add-Probe 'количество, PowerShell: список.Count()' { , $list.Count() }
                    if ($listCom) { $null = Add-Probe 'количество, позднее связывание: Count()' { , (& $late $list 'Count' @()) } }
                    $first = Add-Probe 'первое расширение, PowerShell: список.Get(0)' { , $list.Get(0) }
                    if ($null -eq $first -and $listCom) { $first = Add-Probe 'первое расширение, позднее связывание: Get(0)' { , (& $late $list 'Get' @(0)) } }
                    if ($null -ne $first) {
                        $firstCom = [Runtime.InteropServices.Marshal]::IsComObject($first)
                        $null = Add-Probe 'имя и версия, PowerShell' { , ('{0} {1}' -f $first.Name, $first.Version) }
                        if ($firstCom) { $null = Add-Probe 'имя и версия, позднее связывание' { , ('{0} {1}' -f (& $late $first 'Name'), (& $late $first 'Version')) } }
                        $null = Add-Probe 'хеш-сумма, PowerShell: соединение.Base64String(расширение.HashSum)' { , $connection.Base64String($first.HashSum) }
                        if ($firstCom) { $null = Add-Probe 'хеш-сумма, позднее связывание' { , (& $late $connection 'Base64String' @((& $late $first 'HashSum'))) } }
                    }
                }
                $null = Add-Probe 'источник «база данных», PowerShell: соединение.ConfigurationExtensionsSource.Database' { , $connection.ConfigurationExtensionsSource.Database }
                if ($isCom) { $null = Add-Probe 'источник «база данных», позднее связывание' { , (& $late (& $late $connection 'ConfigurationExtensionsSource') 'Database') } }
            }
        }
        finally {
            foreach ($comObject in @($connection, $connector)) {
                if ($null -ne $comObject -and [Runtime.InteropServices.Marshal]::IsComObject($comObject)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject) }
            }
        }
        return , $report.ToArray()
    }
    $call = Invoke-UiBackground -Script $probe -Arguments @((Get-ComConnectionLine $script:TempBase $script:TempUser $script:TempPassword), $script:FakeComScript, [string]$env:CI_FAKE_COM) `
        -Title ("Проверить внешнее соединение с {0}" -f $script:TempBase) -TimeoutSec ($comTimeoutSec * 2)
    $probeLines = @()
    if ($call.Ok -and $null -ne $call.Result) { $probeLines = @($call.Result | ForEach-Object { [string]$_ }) }
    foreach ($line in $probeLines) {
        $color = 'Gray'
        if ($line.StartsWith('[ошибка]')) { $color = 'Red' } elseif ($line.StartsWith('[пусто]')) { $color = 'Yellow' } elseif ($line.StartsWith('[есть]')) { $color = 'Green' }
        if ($script:TempPassword) { $line = $line.Replace($script:TempPassword, '***') }
        Write-Line ('  ' + $line) $color
    }
    if (-not $call.Ok) {
        $probeError = [string]$call.Error
        if ($script:TempPassword -and $probeError) { $probeError = $probeError.Replace($script:TempPassword, '***') }
        Write-Line ("  проверка оборвалась: {0}" -f $probeError) 'Red'
    }
    Write-Host ''
    Write-Line 'Обычное чтение расширений (им пользуются сравнение и обновление):'
    $comStates = Get-ExtensionStates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    if ($comStates.Ok) {
        foreach ($name in @($comStates.Items.Keys | Sort-Object)) { Write-Line ("  {0}: версия {1}, хеш-сумма {2}" -f $name, $(if ($comStates.Items[$name].Version) { [string]$comStates.Items[$name].Version } else { '?' }), $(if ($comStates.Items[$name].Hash) { 'есть' } else { 'нет' })) }
        Write-Line ("ИТОГ: расширения {0} через внешнее соединение читаются: {1}. В базе ничего не изменено. Журнал: {2}" -f $script:TempBase, $comStates.Items.Count, $script:RunLogPath) 'Green'
        Set-DeployReportResult 'completed'
        exit 0
    }
    Write-Line ("  не прочитал: {0}" -f $comStates.Error) 'Red'
    Write-Line ("ИТОГ: расширения {0} через внешнее соединение не читаются - сравнение идёт по выгрузкам. В базе ничего не изменено. Журнал: {1}" -f $script:TempBase, $script:RunLogPath) 'Yellow'
    Set-DeployReportResult 'failed'
    exit 1
}

if ($ProdPreCheck) {
    # Проверка рабочей перед обновлением: клиент рабочей базы с обработкой самопроверки в режиме precheck. Обработка
    # выполняет два шага - «Окружение» и «ПередОбновлением» (их пишет пакет сценариев базы) - и только читает.
    # Здесь - ни блокировок, ни завершения сеансов, ни конфигуратора рабочей.
    Write-SectionLine ("ПРОВЕРКА {0} ПЕРЕД ОБНОВЛЕНИЕМ, {1}" -f $script:ProdBase, (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'))
    Write-Line '  Только чтение: в базу ничего не пишется, блокировки не ставятся, сеансы не трогаются.'
    Update-SelfCheckEpf
    if (-not (Test-Path -LiteralPath $selfCheckEpf)) { throw ("нет обработки самопроверки: {0}" -f $selfCheckEpf) }
    $preDir = Join-Path $script:RunDir 'out'
    if (Test-Path -LiteralPath $preDir) { Remove-Item -LiteralPath $preDir -Recurse -Force }
    New-Item -ItemType Directory -Path $preDir -Force | Out-Null
    $preJournalCopy = Join-Path $script:RunDir 'precheck.txt'
    if (Test-Path -LiteralPath $preJournalCopy) { Remove-Item -LiteralPath $preJournalCopy -Force }
    $preTimeoutSec = 900
    $client = Invoke-ProdClient -Epf $selfCheckEpf -Parameter ("precheck;out={0}" -f $preDir) -DoneFile (Join-Path $preDir 'result.txt') `
        -TimeoutSec $preTimeoutSec -Title 'Проверка перед обновлением' -StartFile (Join-Path $preDir 'started.txt') -StartTimeoutSec $canaryTimeoutSec
    if (-not $client.Started) {
        throw ("обработка в {0} не начала проверку за {1} с. Либо вход не удался (пользователь, пароль, блокировка начала сеансов), либо обработка {2} собрана до появления этого режима: запусти любой прогон гейта - он пересоберёт её из поставки" -f $script:ProdBase, $canaryTimeoutSec, $selfCheckEpf)
    }
    if (-not $client.Done) { throw ("проверка не закончилась за {0} мин; что успела записать - в {1}" -f [int]($preTimeoutSec / 60), $preDir) }
    $preResult = Read-KeyValueFile (Join-Path $preDir 'result.txt')
    $preStatus = [string](Get-Setting $preResult 'status' '')
    if ($preStatus -ne 'done') { throw ("обработка ответила «{0}»: {1}" -f $preStatus, (Get-Setting $preResult 'message' '')) }
    $preJournal = Join-Path $preDir 'precheck.txt'
    if (-not (Test-Path -LiteralPath $preJournal)) { throw ("обработка ответила «done», а журнала проверки нет: {0}" -f $preJournal) }
    $preLines = @([System.IO.File]::ReadAllLines($preJournal, [System.Text.Encoding]::UTF8))
    [System.IO.File]::WriteAllLines($preJournalCopy, [string[]]$preLines, $Utf8Bom)
    # Журнал - на экран целиком: записи ОШИБКА красным, ВНИМАНИЕ жёлтым; строки продолжения - цветом своей записи.
    $preTagRegex = New-Object System.Text.RegularExpressions.Regex('^\s*(?:\d\d:\d\d:\d\d )?\[(ОК|ОШИБКА|ВНИМАНИЕ|ПРОПУСК|ИНФО)\]')
    $preCounts = @{ 'ОК' = 0; 'ОШИБКА' = 0; 'ВНИМАНИЕ' = 0; 'ПРОПУСК' = 0; 'ИНФО' = 0 }
    $preColor = 'Gray'
    Write-Host ''
    foreach ($line in $preLines) {
        $text = ([string]$line).TrimStart([char]0xFEFF)
        $found = $preTagRegex.Match($text)
        if ($found.Success) {
            $tag = $found.Groups[1].Value
            $preCounts[$tag] = $preCounts[$tag] + 1
            $preColor = 'Gray'
            if ($tag -ceq 'ОШИБКА') { $preColor = 'Red' } elseif ($tag -ceq 'ВНИМАНИЕ' -or $tag -ceq 'ПРОПУСК') { $preColor = 'Yellow' }
        }
        elseif ($text.StartsWith('===')) { $preColor = 'Cyan' }
        elseif (-not $text.StartsWith($SelfCheckIndent, [System.StringComparison]::Ordinal)) { $preColor = 'Gray' }
        Write-Line ('  ' + $text) $preColor
    }
    Write-Host ''
    $preTotal = 'ошибок {0}, предупреждений {1}, пропусков {2}' -f $preCounts['ОШИБКА'], $preCounts['ВНИМАНИЕ'], $preCounts['ПРОПУСК']
    $preTotalColor = 'Green'
    if ($preCounts['ОШИБКА'] -gt 0) { $preTotalColor = 'Red' } elseif ($preCounts['ВНИМАНИЕ'] + $preCounts['ПРОПУСК'] -gt 0) { $preTotalColor = 'Yellow' }
    Write-Line ("Проверка {0} перед обновлением: {1}. В базе ничего не изменено. Журнал: {2}" -f $script:ProdBase, $preTotal, $preJournalCopy) $preTotalColor
    Set-DeployReportResult $(if ($preCounts['ОШИБКА'] -gt 0) { 'failed' } else { 'completed' })
    exit 0
}

function Get-NonEmpty {
    param([string]$Value, [string]$Default)
    if ([string]::IsNullOrEmpty($Value)) { return $Default }
    return $Value
}

function Write-ChangeGroups {
    # Разница одного расширения или обработки: в консоль и в html. Было - рабочая, стало - temp.
    param($Changes, [System.Text.StringBuilder]$Html)
    $groups = @(
        @{ Title = 'Есть только в temp (новые)'; Items = @($Changes.Objects | Where-Object { $_.Added }) },
        @{ Title = 'Есть только в рабочей (в temp удалены)'; Items = @($Changes.Objects | Where-Object { $_.Removed }) },
        @{ Title = 'Отличаются'; Items = @($Changes.Objects | Where-Object { -not $_.Added -and -not $_.Removed }) }
    )
    foreach ($group in $groups) {
        if ($group.Items.Count -eq 0) { continue }
        Write-Line ("    {0}:" -f $group.Title) 'Yellow'
        [void]$Html.Append(('<h3>{0}</h3><ul>' -f (ConvertTo-Html $group.Title)))
        foreach ($object in $group.Items) {
            Write-Line ("      {0}" -f $object.Name)
            [void]$Html.Append(('<li><b>{0}</b><ul>' -f (ConvertTo-Html $object.Name)))
            foreach ($part in $object.Parts) {
                Write-Line ("        {0}" -f $part) 'DarkGray'
                [void]$Html.Append(('<li>{0}</li>' -f (ConvertTo-Html $part)))
            }
            [void]$Html.Append('</ul></li>')
        }
        [void]$Html.Append('</ul>')
    }
    if (@($Changes.Marks).Count -gt 0) {
        Write-Line '    Пометки авторов, которых нет в рабочей:' 'Yellow'
        [void]$Html.Append('<h3>Пометки авторов, которых нет в рабочей</h3><ul>')
        foreach ($mark in $Changes.Marks) { Write-Line ("      {0}" -f $mark) 'DarkGray'; [void]$Html.Append(('<li>{0}</li>' -f (ConvertTo-Html $mark))) }
        [void]$Html.Append('</ul>')
    }
}

if ($CompareExtensions) {
    # Расширения temp и рабочей: версии и хеши через COM (быстро), где отличаются или не прочитались -
    # выгрузка обеих баз в файлы (конфигуратор, только чтение; повторно - только изменения) и разница по
    # объектам и процедурам. Было - рабочая, стало - temp: то, что принесёт обновление.
    Write-SectionLine ("СРАВНЕНИЕ РАСШИРЕНИЙ: {0} (было) и {1} (стало), {2}" -f $script:ProdBase, $script:TempBase, (Get-Date -Format 'dd.MM.yyyy HH:mm'))
    $cmpTemp = Get-ExtensionStates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    $cmpProd = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
    if (-not $cmpTemp.Ok) { Write-Line ("  {0}: через COM не прочитал - {1}; сравню по выгрузкам" -f $script:TempBase, $cmpTemp.Error) 'Yellow' }
    if (-not $cmpProd.Ok) { Write-Line ("  {0}: через COM не прочитал - {1}; сравню по выгрузкам" -f $script:ProdBase, $cmpProd.Error) 'Yellow' }
    $cmpHtml = New-Object System.Text.StringBuilder
    [void]$cmpHtml.Append('<html><head><meta charset="utf-8"></head><body>')
    [void]$cmpHtml.Append(('<h1>Расширения: {0} и {1}, {2}</h1><p>Было - рабочая, стало - temp: то, что принесёт обновление.</p>' -f (ConvertTo-Html $script:ProdBase), (ConvertTo-Html $script:TempBase), (Get-Date -Format 'dd.MM.yyyy HH:mm')))
    $cmpDiffer = 0
    $cmpFailed = 0
    foreach ($name in $deployExtensions) {
        Write-Host ''
        $tempVersion = ''; $prodVersion = ''
        if ($cmpTemp.Ok -and $cmpTemp.Items.ContainsKey($name)) { $tempVersion = [string]$cmpTemp.Items[$name].Version }
        if ($cmpProd.Ok -and $cmpProd.Items.ContainsKey($name)) { $prodVersion = [string]$cmpProd.Items[$name].Version }
        $versions = "temp {0}, рабочая {1}" -f (Get-NonEmpty $tempVersion '?'), (Get-NonEmpty $prodVersion '?')
        if ($cmpTemp.Ok -and $cmpProd.Ok) {
            $inTemp = $cmpTemp.Items.ContainsKey($name); $inProd = $cmpProd.Items.ContainsKey($name)
            if (-not $inTemp -and -not $inProd) { Write-Line ("  {0}: нет ни в temp, ни в рабочей" -f $name) 'DarkGray'; continue }
            if ($inTemp -and $inProd -and $cmpTemp.Items[$name].Hash -and $cmpTemp.Items[$name].Hash -eq $cmpProd.Items[$name].Hash) {
                Write-Line ("  {0}: одинаковые ({1})" -f $name, $versions) 'Green'
                [void]$cmpHtml.Append(('<h2>{0}: одинаковые</h2><p>{1}</p>' -f (ConvertTo-Html $name), (ConvertTo-Html $versions)))
                continue
            }
        }
        Write-Line ("  {0}: {1} - выгружаю обе базы в файлы" -f $name, $versions) 'Cyan'
        $tempDump = Update-DumpDir -BaseName $script:TempBase -Extension $name -Dir (Join-Path (Join-Path $script:RunDir 'temp') $name)
        $prodDump = Update-DumpDir -BaseName $script:ProdBase -Extension $name -Dir (Join-Path (Join-Path $script:RunDir 'prod') $name)
        if (-not $tempDump.Ok -and -not $tempDump.Absent) { Write-Line ("    из {0} не выгрузил: {1}" -f $script:TempBase, $tempDump.Detail) 'Red'; $cmpFailed++; continue }
        if (-not $prodDump.Ok -and -not $prodDump.Absent) { Write-Line ("    из {0} не выгрузил: {1}" -f $script:ProdBase, $prodDump.Detail) 'Red'; $cmpFailed++; continue }
        [void]$cmpHtml.Append(('<h2>{0}</h2><p>{1}</p>' -f (ConvertTo-Html $name), (ConvertTo-Html $versions)))
        if ($tempDump.Absent) { Write-Line '    в temp его нет: обновление его не принесёт' 'Yellow'; [void]$cmpHtml.Append('<p>В temp его нет.</p>'); continue }
        if ($prodDump.Absent) { Write-Line '    в рабочей его нет: обновление добавит целиком' 'Yellow'; [void]$cmpHtml.Append('<p>В рабочей его нет: обновление добавит целиком.</p>') }
        $prodDir = ''
        if ($prodDump.Ok) { $prodDir = $prodDump.Dir }
        $changes = Get-ExtensionChanges -OldDir $prodDir -NewDir $tempDump.Dir
        if (@($changes.Objects).Count -eq 0) {
            Write-Line '    по выгрузкам отличий нет (разница только в служебных данных)' 'Green'
            [void]$cmpHtml.Append('<p>По выгрузкам отличий нет.</p>')
            continue
        }
        $cmpDiffer++
        Write-ChangeGroups -Changes $changes -Html $cmpHtml
    }
    [void]$cmpHtml.Append('<p>Обозначения: + новая процедура, ~ изменена, - удалена.</p></body></html>')
    $cmpFile = Join-Path $script:RunDir 'compare.html'
    [System.IO.File]::WriteAllText($cmpFile, $cmpHtml.ToString(), $Utf8Bom)
    Write-Host ''
    $cmpColor = 'Cyan'
    $cmpFailText = ''
    if ($cmpFailed -gt 0) { $cmpColor = 'Red'; $cmpFailText = (", НЕ СРАВНИЛИСЬ: {0} (см. выше)" -f $cmpFailed) }
    Write-Line ("Отличаются расширений: {0}{1}. Обозначения: + новая процедура, ~ изменена, - удалена. Отчёт: {2}" -f $cmpDiffer, $cmpFailText, $cmpFile) $cmpColor
    Set-DeployReportResult $(if ($cmpFailed) { 'partial' } else { 'completed' })
    exit 0
}

if ($CompareProcessings) {
    # Внешние обработки справочника «Дополнительные отчёты и обработки» temp и рабочей: через COM (только
    # чтение), по имени объекта. Отличаются - выгрузка обоих файлов в файлы конфигуратором temp и разница
    # по модулям и формам. Было - рабочая, стало - temp.
    Write-SectionLine ("СРАВНЕНИЕ ВНЕШНИХ ОБРАБОТОК: {0} (было) и {1} (стало), {2}" -f $script:ProdBase, $script:TempBase, (Get-Date -Format 'dd.MM.yyyy HH:mm'))
    foreach ($side in @('temp', 'prod', 'dump')) { $sideDir = Join-Path $script:RunDir $side; if (Test-Path -LiteralPath $sideDir) { Remove-Item -LiteralPath $sideDir -Recurse -Force } }
    $tempList = Export-Processings -WithDates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword -Dir (Join-Path $script:RunDir 'temp')
    $prodList = Export-Processings -WithDates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Dir (Join-Path $script:RunDir 'prod')
    if (-not $tempList.Ok) { Write-Line ("  {0}: не выгрузил - {1}" -f $script:TempBase, $tempList.Error) 'Red' }
    if (-not $prodList.Ok) { Write-Line ("  {0}: не выгрузил - {1}" -f $script:ProdBase, $prodList.Error) 'Red' }
    if (-not $tempList.Ok -or -not $prodList.Ok) { Set-DeployReportResult 'failed'; exit 1 }
    $tempByRef = @{}; foreach ($item in @($tempList.Items)) { $tempByRef[[string]$item.Ref] = $item }
    $prodByRef = @{}; foreach ($item in @($prodList.Items)) { $prodByRef[[string]$item.Ref] = $item }
    $cmpHtml = New-Object System.Text.StringBuilder
    [void]$cmpHtml.Append('<html><head><meta charset="utf-8"></head><body>')
    [void]$cmpHtml.Append(('<h1>Внешние обработки: {0} и {1}, {2}</h1><p>Было - рабочая, стало - temp.</p>' -f (ConvertTo-Html $script:ProdBase), (ConvertTo-Html $script:TempBase), (Get-Date -Format 'dd.MM.yyyy HH:mm')))
    $same = 0; $differ = 0
    $cmpIncomplete = $false
    foreach ($ref in @(@($tempByRef.Keys) + @($prodByRef.Keys) | Sort-Object -Unique)) {
        $inTemp = $tempByRef.ContainsKey($ref); $inProd = $prodByRef.ContainsKey($ref)
        $card = if ($inTemp) { $tempByRef[$ref] } else { $prodByRef[$ref] }
        $name = ('{0} [{1}]' -f $card.ObjName, $ref)
        if ($inTemp -and $inProd -and $tempByRef[$ref].Hash -eq $prodByRef[$ref].Hash) { $same++; continue }
        $differ++
        Write-Host ''
        if (-not $inProd) {
            Write-Line ("  {0} ({1}, {2}): есть только в temp" -f $name, $tempByRef[$ref].Title, (Format-ProcessingDate $tempByRef[$ref])) 'Yellow'
            [void]$cmpHtml.Append(('<h2>{0}: есть только в temp</h2><p>{1}, {2}</p>' -f (ConvertTo-Html $name), (ConvertTo-Html $tempByRef[$ref].Title), (ConvertTo-Html (Format-ProcessingDate $tempByRef[$ref]))))
            continue
        }
        if (-not $inTemp) {
            Write-Line ("  {0} ({1}, {2}): есть только в рабочей" -f $name, $prodByRef[$ref].Title, (Format-ProcessingDate $prodByRef[$ref])) 'Yellow'
            [void]$cmpHtml.Append(('<h2>{0}: есть только в рабочей</h2><p>{1}, {2}</p>' -f (ConvertTo-Html $name), (ConvertTo-Html $prodByRef[$ref].Title), (ConvertTo-Html (Format-ProcessingDate $prodByRef[$ref]))))
            continue
        }
        $dates = "temp {0}, рабочая {1}" -f (Format-ProcessingDate $tempByRef[$ref]), (Format-ProcessingDate $prodByRef[$ref])
        Write-Line ("  {0} ({1}): отличается, {2}" -f $name, $tempByRef[$ref].Title, $dates) 'Yellow'
        [void]$cmpHtml.Append(('<h2>{0}: отличается</h2><p>{1}, {2}</p>' -f (ConvertTo-Html $name), (ConvertTo-Html $tempByRef[$ref].Title), (ConvertTo-Html $dates)))
        $dumpRoot = Join-Path $script:RunDir 'dump'
        $newDump = Get-ProcessingDump -File $tempByRef[$ref].File -Dir (Join-Path $dumpRoot ($ref + '-temp')) -Title ("Выгрузить в файлы {0} из temp" -f $name)
        $oldDump = Get-ProcessingDump -File $prodByRef[$ref].File -Dir (Join-Path $dumpRoot ($ref + '-prod')) -Title ("Выгрузить в файлы {0} из рабочей" -f $name)
        if (-not $newDump -or -not $oldDump) { Write-Line '    в файлы не выгрузилась: разницы по модулям нет, см. run.log' 'Red'; $cmpIncomplete = $true; continue }
        $changes = Get-ExtensionChanges -OldDir $oldDump -NewDir $newDump -KeyPrefix 'DataProcessors/'
        if (@($changes.Objects).Count -eq 0) { Write-Line '    по выгрузке отличий нет: разница в самом файле (служебные данные)' 'DarkGray'; continue }
        Write-ChangeGroups -Changes $changes -Html $cmpHtml
    }
    [void]$cmpHtml.Append('<p>Обозначения: + новая процедура, ~ изменена, - удалена.</p></body></html>')
    $cmpFile = Join-Path $script:RunDir 'compare.html'
    [System.IO.File]::WriteAllText($cmpFile, $cmpHtml.ToString(), $Utf8Bom)
    Write-Host ''
    Write-Line ("Обработок: одинаковых {0}, отличаются {1}. Отчёт: {2}" -f $same, $differ, $cmpFile) 'Cyan'
    Set-DeployReportResult $(if ($cmpIncomplete) { 'partial' } else { 'completed' })
    exit 0
}

#endregion

#region Подтянуть из рабочей

# Подтянуть из рабочей: расширения или внешние обработки, которые в рабочей не такие, как в temp, - в inbox.
# Дальше с ними работают как с любым обновлением в inbox: меню гейта, «Прогон с обновлением из inbox».
if ($PullExtensions -or $PullProcessings) {
    if (-not (Test-UiCanAsk)) { throw 'подтянуть из рабочей можно только из консоли или ci.exe' }
    $inboxRoot = Resolve-RootPath ([string](Get-Setting $cfg 'InboxDir' 'inbox'))
    $pullStamp = Get-Date -Format 'yyyyMMdd-HHmm'

    if ($PullExtensions) {
        Write-Host ''
        Write-UiSection ("ПОДТЯНУТЬ РАСШИРЕНИЯ ИЗ {0}" -f $script:ProdBase)
        Write-Host '  Читаю расширения обеих баз через внешнее соединение (только чтение).' -ForegroundColor DarkGray
        $tempStates = Get-ExtensionStates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
        $prodStates = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        Assert-ProdOpen $prodStates
        if (-not $prodStates.Ok) { throw ("расширения {0} не прочитал: {1}" -f $script:ProdBase, $prodStates.Error) }
        if (-not $tempStates.Ok) { Write-Line ("  {0} не прочитал ({1}): покажу все расширения рабочей" -f $script:TempBase, $tempStates.Error) 'Yellow' }
        $differ = New-Object System.Collections.Generic.List[object]
        foreach ($name in @($prodStates.Items.Keys | Sort-Object)) {
            $prodItem = $prodStates.Items[$name]
            $text = ''
            if (-not $tempStates.Ok) { $text = 'сравнить не удалось' }
            elseif (-not $tempStates.Items.ContainsKey($name)) { $text = "в $($script:TempBase) нет" }
            elseif ($tempStates.Items[$name].Hash -ne $prodItem.Hash) { $text = ("в рабочей другое (рабочая {0}, temp {1})" -f $prodItem.Version, $tempStates.Items[$name].Version) }
            else { Write-Line ("  {0}: одинаковое" -f $name) 'Green'; continue }
            Write-Line ("  {0}: {1}" -f $name, $text) 'Yellow'
            $differ.Add([pscustomobject]@{ Name = $name; Text = $text })
        }
        if ($differ.Count -eq 0) { Write-Line 'Все расширения рабочей такие же, как в temp: подтягивать нечего.' 'Green'; Set-DeployReportResult 'unchanged'; exit 0 }
        $labels = @($differ | ForEach-Object { '{0}  {1}' -f $_.Name, $_.Text })
        $picked = Select-UiMany -Header ("Какие расширения взять из {0} в inbox" -f $script:ProdBase) -Items $labels -Preselected @(0..($differ.Count - 1))
        if ($null -eq $picked) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не брал.'; exit 0 }
        $targetDir = Join-Path $inboxRoot ("из_рабочей_{0}" -f $pullStamp)
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        $taken = 0
        foreach ($index in $picked) {
            $name = $differ[$index].Name
            $file = Join-Path $targetDir ("{0}_{1}_{2}.cfe" -f $script:ProdBase, $name, (Get-Date -Format 'yyyyMMdd'))
            if (Get-ExtensionData -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Name $name -Path $file) {
                Write-Line ("[OK]   Взять {0} из {1}: {2}" -f $name, $script:ProdBase, $file) 'Green'
                $taken++
            }
            else { Write-Line ("[FAIL] Не создан файл расширения «{0}» из {1}. В {2} найди результат внешнего соединения и выгрузки Конфигуратором. После устранения причины повтори выгрузку этого расширения." -f $name, $script:ProdBase, $script:RunLogPath) 'Red' }
        }
        Write-Host ''
        Write-Line ("Положил в inbox: {0} из {1}, папка {2}." -f $taken, $picked.Count, $targetDir)
        Write-Line 'Дальше: меню гейта, «Прогон с обновлением из inbox» - они там в списке.'
        Set-DeployReportResult $(if ($taken -lt $picked.Count) { 'partial' } else { 'completed' })
        exit 0
    }

    Write-Host ''
    Write-UiSection ("ПОДТЯНУТЬ ВНЕШНИЕ ОБРАБОТКИ ИЗ {0}" -f $script:ProdBase)
    Write-Host '  Выгружаю обработки и отчёты справочника «Дополнительные отчёты и обработки» обеих баз (только чтение).' -ForegroundColor DarkGray
    $prodExport = Export-Processings -WithDates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Dir (Join-Path $script:RunDir 'processings\prod')
    $tempExport = Export-Processings -WithDates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword -Dir (Join-Path $script:RunDir 'processings\temp')
    if (-not $prodExport.Ok) { throw ("обработки {0} не выгрузил: {1}" -f $script:ProdBase, $prodExport.Error) }
    if (-not $tempExport.Ok) { throw ("Не удалось сравнить {0}: {1}" -f $script:TempBase, $tempExport.Error) }
    # ** Хлебников С.Ю. 20261124 В inbox переносим исходные байты и ссылку карточки. Дата выгрузки ничего не говорит о возрасте файла.
    $tempByRef = @{}
    foreach ($item in $tempExport.Items) { $tempByRef[$item.Ref] = $item }
    $differ = New-Object System.Collections.Generic.List[object]
    $defaults = New-Object System.Collections.Generic.List[int]
    foreach ($item in @($prodExport.Items | Sort-Object ObjName, Ref)) {
        $other = $tempByRef[$item.Ref]
        if ($other -and $other.Hash -eq $item.Hash) { continue }
        if (($other -and $other.ObjName -ne $item.ObjName) -or
            @($tempExport.Items | Where-Object { $_.ObjName -eq $item.ObjName -and $_.Ref -ne $item.Ref }).Count -or
            @($prodExport.Items | Where-Object { $_.ObjName -eq $item.ObjName -and $_.Ref -ne $item.Ref }).Count) {
            Write-Line ("  {0} [{1}]: несколько карточек или изменено имя, требуется сверка" -f $item.ObjName, $item.Ref) 'Yellow'
            continue
        }
        $expected = 'absent'
        if ($null -eq $other) {
            $text = ("в temp нет; рабочая {0}" -f (Format-ProcessingDate $item))
        } else {
            if ($vendorProcessings -contains $item.ObjName -and (ConvertTo-VendorVersion $other.Version $item.ObjName) -gt (ConvertTo-VendorVersion $item.Version $item.ObjName)) {
                Write-Line ("  {0}: в temp более новая версия поставщика, пропускаю" -f $item.ObjName) 'Yellow'
                continue
            }
            $expected = $other.Hash.Replace('-', '').ToLowerInvariant()
            $text = ("рабочая {0}, temp {1}" -f (Format-ProcessingDate $item), (Format-ProcessingDate $other))
            if ($item.FileUpdatedAt -and $other.FileUpdatedAt) {
                if ($item.FileUpdatedAt -lt $other.FileUpdatedAt) { Write-Line ("  {0}: в temp файл новее; {1}" -f $item.ObjName, $text); continue }
                if ($item.FileUpdatedAt -gt $other.FileUpdatedAt) { $defaults.Add($differ.Count) }
            }
        }
        $differ.Add([pscustomobject]@{ Item = $item; Text = $text; Expected = $expected })
    }
    Write-Line ("  обработок в рабочей: {0}, отличаются от temp: {1}" -f $prodExport.Items.Count, $differ.Count)
    if (-not $differ.Count) { Write-Line 'Нет обработок для переноса из рабочей.'; Set-DeployReportResult 'unchanged'; exit 0 }
    $labels = @($differ | ForEach-Object { '{0} [{1}]  {2}' -f $_.Item.ObjName, $_.Item.Ref, $_.Text })
    $picked = Select-UiMany -Header ("Какие обработки взять из {0} в inbox" -f $script:ProdBase) -Items $labels -Preselected $defaults.ToArray() -AllowEmpty
    if ($null -eq $picked -or -not @($picked).Count) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не брал.'; exit 0 }
    $targetDir = Join-Path $inboxRoot ("обработки_из_рабочей_{0}" -f $pullStamp)
    # Публикуем комплект одной операцией в том же томе. Незавершённое копирование не видно меню inbox.
    $stage = Join-Path (Split-Path -Parent $inboxRoot) ('gate-pull-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -ErrorAction Stop | Out-Null
    foreach ($index in $picked) {
        $choice = $differ[$index]
        $item = $choice.Item
        $folder = Join-Path $stage $item.Ref
        New-Item -ItemType Directory -Path $folder | Out-Null
        $file = Join-Path $folder (Split-Path -Leaf $item.File)
        Copy-Item -LiteralPath $item.File -Destination $file -ErrorAction Stop
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -ne $item.Hash.Replace('-', '')) { throw ("Изменился файл {0} при копировании" -f $item.ObjName) }
        $proof = [ordered]@{ ref = $item.Ref; sha256 = $hash; expectedTargetHash = $choice.Expected }
        [IO.File]::WriteAllText($file + '.gate.json', ($proof | ConvertTo-Json -Compress), $Utf8Bom)
    }
    New-Item -ItemType Directory -Path $inboxRoot -Force -ErrorAction Stop | Out-Null
    [IO.Directory]::Move($stage, $targetDir)
    # ** Хлебников С.Ю. 20261124 конец
    Write-Host ''
    Write-Line ("Положил в inbox: {0}, папка {1}." -f @($picked).Count, $targetDir)
    Write-Line 'Дальше: меню гейта, «Прогон с обновлением из inbox» - гейт запишет их в справочник temp и проверит.'
    Set-DeployReportResult 'completed'
    exit 0
}

#endregion

#region Расширения и обработки в git

# Репозиторий расширений (ExtensionsRepo): то, что стоит в temp, - в git, и обратно. Раскладка: extensions/<имя> -
# выгрузка расширения в файлы, processings/<имя> - выгрузка внешней обработки или отчёта в файлы; ConfigDumpInfo.xml
# не хранится. Git на машине гейта не нужен: GitHub API (github.ps1), тот же токен GitHubTokenPassFile.
# Какому коммиту соответствует temp - git\<репозиторий>\state.json: по нему видно, правили ли temp после загрузки.

function Get-GitSetup {
    $repo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
    if (-not $repo) { throw 'не задан репозиторий расширений: «Настройки - Обновление гейта и git», ExtensionsRepo' }
    $tokenFile = [string](Get-Setting $cfg 'GitHubTokenPassFile' '')
    if (-not $tokenFile) { throw 'нет токена GitHub: «Настройки - Обновление гейта и git», GitHubTokenPassFile' }
    $gh = New-GhContext -Repo $repo -Token ([string](Get-PlainPassword $tokenFile)).Trim()
    $root = Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'GitDir' 'git'))) ($repo.Split('/')[1])
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    return [pscustomobject]@{
        Gh = $gh; Repo = $repo; Branch = [string](Get-Setting $cfg 'ExtensionsBranch' 'main')
        Root = $root; Work = (Join-Path $root 'work'); StatePath = (Join-Path $root 'state.json'); RunsDir = $runsRoot; BaseKey = $script:TempBase
    }
}

function ConvertTo-GitStateMap {
    param($Source)
    $map = [hashtable]::new([StringComparer]::Ordinal)
    if ($null -eq $Source) { return $map }
    if ($Source -is [System.Collections.IDictionary]) {
        foreach ($key in $Source.Keys) {
            $val = $Source[$key]
            # В PS 5.1 [pscustomobject] совпадает с [PSObject] и ловит строки ConvertTo-Json.
            if ($val -is [System.Collections.IDictionary] -or $val -is [System.Management.Automation.PSCustomObject]) { $map[[string]$key] = ConvertTo-GitStateMap $val }
            elseif ($null -ne $val) { $map[[string]$key] = [string]$val }
            else { $map[[string]$key] = '' }
        }
        return $map
    }
    if ($Source -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in $Source.PSObject.Properties) {
            $val = $prop.Value
            if ($val -is [System.Collections.IDictionary] -or $val -is [System.Management.Automation.PSCustomObject]) { $map[[string]$prop.Name] = ConvertTo-GitStateMap $val }
            elseif ($null -ne $val) { $map[[string]$prop.Name] = [string]$val }
            else { $map[[string]$prop.Name] = '' }
        }
    }
    return $map
}

function Get-GitStateSyncTarget {
    param($Setup)
    if ($null -eq $Setup -or -not $Setup.Repo -or -not $Setup.BaseKey) { return $null }
    if (-not [bool](Get-Setting $cfg 'SyncGitState' $true)) { return $null }
    $runFilesRepo = [string](Get-Setting $cfg 'RunFilesRepo' '')
    $runFilesBranch = [string](Get-Setting $cfg 'RunFilesBranch' '')
    if (-not $runFilesRepo -or -not $runFilesBranch -or $runFilesRepo -cne $Setup.Repo) { return $null }
    $baseKeyNorm = ([string]$Setup.BaseKey).Trim().ToLowerInvariant()
    $hash8 = (Get-GitTextSha256 $baseKeyNorm).Substring(0, 8)
    $safeBase = ($baseKeyNorm -replace '[^a-z0-9._-]', '_').Trim('_')
    if (-not $safeBase) { $safeBase = 'base' }
    if ($safeBase.Length -gt 32) { $safeBase = $safeBase.Substring(0, 32).TrimEnd('_') }
    return [pscustomobject]@{ Branch = $runFilesBranch; Path = ('git-state/' + $safeBase + '-' + $hash8 + '.json') }
}

function Get-GitUtcTime {
    param([string]$Text)
    $parsed = [datetime]::MinValue
    if ($Text -and [datetime]::TryParse($Text, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal), [ref]$parsed)) {
        return $parsed
    }
    return [datetime]::MinValue
}

function Get-GitStateTimestamp {
    param($State)
    if ($null -eq $State) { return [datetime]::MinValue }
    $utcText = if ($State.Contains('updatedUtc')) { [string]$State['updatedUtc'] } else { '' }
    $parsed = Get-GitUtcTime $utcText
    if ($parsed -gt [datetime]::MinValue) { return $parsed }
    $localText = if ($State.Contains('time')) { [string]$State['time'] } else { '' }
    if ($localText -and [datetime]::TryParseExact($localText, 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)) {
        return $parsed.ToUniversalTime()
    }
    return [datetime]::MinValue
}

function ConvertTo-GitCanonicalObject {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        $ordered = [ordered]@{}
        foreach ($k in @($Value.Keys | Sort-Object -CaseSensitive)) {
            $ordered[[string]$k] = ConvertTo-GitCanonicalObject $Value[$k]
        }
        return $ordered
    }
    if ($Value -is [System.Array] -or ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [string]))) {
        $items = New-Object System.Collections.Generic.List[object]
        foreach ($el in $Value) { $items.Add((ConvertTo-GitCanonicalObject $el)) }
        return , @($items.ToArray())
    }
    return $Value
}

function Get-GitStateComparableJson {
    param($State)
    $copy = [ordered]@{}
    foreach ($k in @($State.Keys | Sort-Object -CaseSensitive)) {
        if ($k -ceq 'time' -or $k -ceq 'updatedUtc') { continue }
        if ($k -ceq 'actionsDone') {
            $copy[$k] = @(@($State[$k]) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        }
        else {
            $copy[$k] = ConvertTo-GitCanonicalObject $State[$k]
        }
    }
    return (ConvertTo-Json -InputObject $copy -Depth 7 -Compress)
}

function Merge-GitLoadedReceiptMap {
    param($LocalMap, $RemoteMap, $ClearedMap, [string]$Prefix, [bool]$TakeRemote, [string[]]$MatchKeys, [string[]]$BackfillKeys)
    $loc = ConvertTo-GitStateMap $LocalMap
    $rem = ConvertTo-GitStateMap $RemoteMap
    $merged = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($k in @($loc.Keys + $rem.Keys | Select-Object -Unique)) {
        $hasLoc = $loc.ContainsKey($k) -and ($loc[$k] -is [System.Collections.IDictionary])
        $hasRem = $rem.ContainsKey($k) -and ($rem[$k] -is [System.Collections.IDictionary])
        if (-not $hasLoc -and -not $hasRem) { continue }
        $locTime = if ($hasLoc) { Get-GitUtcTime ([string]$loc[$k]['updatedUtc']) } else { [datetime]::MinValue }
        $remTime = if ($hasRem) { Get-GitUtcTime ([string]$rem[$k]['updatedUtc']) } else { [datetime]::MinValue }
        $useRem = (-not $hasLoc) -or ($hasRem -and (($remTime -gt $locTime) -or ($remTime -eq $locTime -and $TakeRemote)))
        $pick = ConvertTo-GitStateMap $(if ($useRem) { $rem[$k] } else { $loc[$k] })
        $other = $(if ($useRem) { if ($hasLoc) { $loc[$k] } else { $null } } else { if ($hasRem) { $rem[$k] } else { $null } })
        $bestTime = if ($useRem) { $remTime } else { $locTime }
        foreach ($bf in $BackfillKeys) {
            if ($pick.ContainsKey($bf) -and $null -ne $pick[$bf] -and $pick[$bf] -isnot [string]) { $pick[$bf] = '' }
        }
        if ($null -ne $other) {
            $sameIdentity = $true
            foreach ($mk in $MatchKeys) {
                if ([string]$pick[$mk] -cne [string]$other[$mk]) { $sameIdentity = $false; break }
            }
            if ($sameIdentity) {
                foreach ($bf in $BackfillKeys) {
                    $pickOk = $pick.ContainsKey($bf) -and ($pick[$bf] -is [string]) -and [string]$pick[$bf]
                    $otherVal = if ($other.ContainsKey($bf)) { $other[$bf] } else { $null }
                    if (-not $pickOk -and ($otherVal -is [string]) -and $otherVal) { $pick[$bf] = $otherVal }
                }
            }
        }
        $clrKey = $Prefix + $k
        $clrTime = if ($ClearedMap.ContainsKey($clrKey)) { Get-GitUtcTime ([string]$ClearedMap[$clrKey]) } else { [datetime]::MinValue }
        if ($clrTime -gt [datetime]::MinValue -and $clrTime -ge $bestTime) { continue }
        if ($bestTime -gt $clrTime) { [void]$ClearedMap.Remove($clrKey) }
        $merged[$k] = $pick
    }
    return $merged
}

function Merge-GitState {
    param($Local, $Remote)
    if ($null -eq $Remote -or [string]$Remote['repo'] -cne [string]$Local['repo']) { return $false }
    if ([string]$Local['baseKey'] -and [string]$Remote['baseKey'] -and [string]$Local['baseKey'] -ine [string]$Remote['baseKey']) { return $false }
    $localCommit = [string]$Local['commit']
    $remoteCommit = [string]$Remote['commit']
    $localTime = Get-GitStateTimestamp $Local
    $remoteTime = Get-GitStateTimestamp $Remote
    $takeRemote = $false
    if (-not $localCommit -and $remoteCommit) { $takeRemote = $true }
    elseif ($remoteCommit -and $remoteTime -gt $localTime) { $takeRemote = $true }

    $winner = if ($takeRemote) { $Remote } else { $Local }
    $loser = if ($takeRemote) { $Local } else { $Remote }
    $changed = $false

    foreach ($scalar in @('baseKey', 'commit', 'how', 'run', 'time', 'updatedUtc', 'pendingBranch', 'pendingNumber', 'pendingUrl', 'pendingCommit', 'actionDependenciesBlob', 'reviewCardBlob')) {
        if ($takeRemote -and [string]$Remote[$scalar] -and [string]$Local[$scalar] -cne [string]$Remote[$scalar]) {
            $Local[$scalar] = $Remote[$scalar]
            $changed = $true
        }
        elseif ($takeRemote -and $scalar -cne 'baseKey' -and [string]$Local[$scalar] -cne [string]$Remote[$scalar]) {
            $Local[$scalar] = $Remote[$scalar]
            $changed = $true
        }
    }

    $mergedActions = @(@($Local['actionsDone']) + @($Remote['actionsDone']) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $oldActionsJoined = (@($Local['actionsDone']) | Sort-Object -Unique) -join "`n"
    $newActionsJoined = ($mergedActions) -join "`n"
    if ($oldActionsJoined -cne $newActionsJoined) {
        $Local['actionsDone'] = $mergedActions
        $changed = $true
    }

    $mergedRetired = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($k in @($loser['retiredCards'].Keys)) { $mergedRetired[$k] = $loser['retiredCards'][$k] }
    foreach ($k in @($winner['retiredCards'].Keys)) { $mergedRetired[$k] = $winner['retiredCards'][$k] }
    if ((ConvertTo-Json (ConvertTo-GitCanonicalObject $Local['retiredCards']) -Depth 4 -Compress) -cne (ConvertTo-Json (ConvertTo-GitCanonicalObject $mergedRetired) -Depth 4 -Compress)) {
        $Local['retiredCards'] = $mergedRetired
        $changed = $true
    }

    $mergedCleared = [hashtable]::new([StringComparer]::Ordinal)
    $locCleared = ConvertTo-GitStateMap $Local['loadedCleared']
    $remCleared = ConvertTo-GitStateMap $Remote['loadedCleared']
    foreach ($ck in @($locCleared.Keys + $remCleared.Keys | Select-Object -Unique)) {
        $ctL = if ($locCleared.ContainsKey($ck)) { Get-GitUtcTime ([string]$locCleared[$ck]) } else { [datetime]::MinValue }
        $ctR = if ($remCleared.ContainsKey($ck)) { Get-GitUtcTime ([string]$remCleared[$ck]) } else { [datetime]::MinValue }
        if ($ctR -gt $ctL) { $mergedCleared[$ck] = [string]$remCleared[$ck] }
        elseif ($locCleared.ContainsKey($ck)) { $mergedCleared[$ck] = [string]$locCleared[$ck] }
        elseif ($remCleared.ContainsKey($ck)) { $mergedCleared[$ck] = [string]$remCleared[$ck] }
    }

    $mergedExt = Merge-GitLoadedReceiptMap -LocalMap $Local['loadedExtensions'] -RemoteMap $Remote['loadedExtensions'] -ClearedMap $mergedCleared -Prefix 'ext:' -TakeRemote $takeRemote -MatchKeys @('commit') -BackfillKeys @('hash', 'dumpSha256', 'sourcePrint', 'updatedUtc')
    if ((ConvertTo-Json (ConvertTo-GitCanonicalObject $Local['loadedExtensions']) -Depth 6 -Compress) -cne (ConvertTo-Json (ConvertTo-GitCanonicalObject $mergedExt) -Depth 6 -Compress)) {
        $Local['loadedExtensions'] = $mergedExt
        $changed = $true
    }

    $mergedProc = Merge-GitLoadedReceiptMap -LocalMap $Local['loadedProcessings'] -RemoteMap $Remote['loadedProcessings'] -ClearedMap $mergedCleared -Prefix 'proc:' -TakeRemote $takeRemote -MatchKeys @('sha256', 'ref') -BackfillKeys @('version', 'gitVersion', 'card', 'cardJson', 'gitCardJson', 'sourcePrint', 'commit', 'updatedUtc')
    if ((ConvertTo-Json (ConvertTo-GitCanonicalObject $Local['loadedProcessings']) -Depth 6 -Compress) -cne (ConvertTo-Json (ConvertTo-GitCanonicalObject $mergedProc) -Depth 6 -Compress)) {
        $Local['loadedProcessings'] = $mergedProc
        $changed = $true
    }

    if ((ConvertTo-Json (ConvertTo-GitCanonicalObject $Local['loadedCleared']) -Depth 4 -Compress) -cne (ConvertTo-Json (ConvertTo-GitCanonicalObject $mergedCleared) -Depth 4 -Compress)) {
        $Local['loadedCleared'] = $mergedCleared
        $changed = $true
    }
    return $changed
}

function ConvertFrom-GitStateJson {
    param([string]$Text, [string]$ExpectedRepo, [string]$ExpectedBaseKey = '')
    $state = [ordered]@{
        repo = $ExpectedRepo; baseKey = $ExpectedBaseKey; commit = ''; how = ''; run = ''; time = ''; updatedUtc = ''; pendingBranch = ''; pendingNumber = 0; pendingUrl = ''; pendingCommit = ''; actionsDone = @(); actionDependenciesBlob = ''
        retiredCards = @{}; reviewCardBlob = ''
        loadedExtensions = [hashtable]::new([StringComparer]::Ordinal); loadedProcessings = [hashtable]::new([StringComparer]::Ordinal)
        loadedCleared = [hashtable]::new([StringComparer]::Ordinal)
    }
    $read = $Text.TrimStart([char]0xFEFF) | ConvertFrom-Json
    foreach ($name in @($state.Keys)) { if ($null -ne $read.PSObject.Properties[$name]) { $state[$name] = $read.$name } }
    $state['actionsDone'] = @(@($state['actionsDone']) | ForEach-Object { [string]$_ } | Where-Object { $_ })
    $state['retiredCards'] = ConvertTo-GitStateMap $state['retiredCards']
    $state['loadedExtensions'] = ConvertTo-GitStateMap $state['loadedExtensions']
    $state['loadedProcessings'] = ConvertTo-GitStateMap $state['loadedProcessings']
    foreach ($pk in @($state['loadedProcessings'].Keys)) {
        $rec = $state['loadedProcessings'][$pk]
        if ($rec -is [System.Collections.IDictionary]) {
            foreach ($rk in @('cardJson', 'gitCardJson')) {
                if ($rec.ContainsKey($rk) -and $null -ne $rec[$rk] -and $rec[$rk] -isnot [string]) { $rec[$rk] = '' }
            }
        }
    }
    $state['loadedCleared'] = ConvertTo-GitStateMap $state['loadedCleared']
    if (-not [string]$state['baseKey'] -and $ExpectedBaseKey) { $state['baseKey'] = $ExpectedBaseKey }
    return $state
}

function Read-GitState {
    # commit - чему соответствует temp; pending* - pull request с правками temp, ещё не слитый в main; actionsDone -
    # действия после обновления (actions/*.bsl), которые прогоны гейта выполнили в temp или нашли выполненными;
    # loadedExtensions/loadedProcessings - что сам гейт уже загрузил в temp (в том числе в прогоне без verdict.json).
    param($Setup)
    $state = [ordered]@{
        repo = $Setup.Repo; baseKey = $Setup.BaseKey; commit = ''; how = ''; run = ''; time = ''; updatedUtc = ''; pendingBranch = ''; pendingNumber = 0; pendingUrl = ''; pendingCommit = ''; actionsDone = @(); actionDependenciesBlob = ''
        retiredCards = @{}; reviewCardBlob = ''
        loadedExtensions = [hashtable]::new([StringComparer]::Ordinal); loadedProcessings = [hashtable]::new([StringComparer]::Ordinal)
        loadedCleared = [hashtable]::new([StringComparer]::Ordinal)
    }
    if (Test-Path -LiteralPath $Setup.StatePath) {
        try {
            $state = ConvertFrom-GitStateJson -Text ([System.IO.File]::ReadAllText($Setup.StatePath, [System.Text.Encoding]::UTF8)) -ExpectedRepo $Setup.Repo -ExpectedBaseKey $Setup.BaseKey
        }
        catch { Write-RunLog ("git: state.json не прочитан: {0}" -f $_.Exception.Message) }
    }
    $baseMismatch = ([string]$state['baseKey'] -and $Setup.BaseKey -and [string]$state['baseKey'] -ine $Setup.BaseKey)
    if ([string]$state['repo'] -ne $Setup.Repo -or $baseMismatch) {
        foreach ($name in @('commit', 'how', 'run', 'time', 'updatedUtc', 'pendingBranch', 'pendingUrl', 'pendingCommit')) { $state[$name] = '' }
        $state['pendingNumber'] = 0
        $state['actionsDone'] = @()
        $state['actionDependenciesBlob'] = ''
        $state['loadedExtensions'] = [hashtable]::new([StringComparer]::Ordinal)
        $state['loadedProcessings'] = [hashtable]::new([StringComparer]::Ordinal)
        $state['loadedCleared'] = [hashtable]::new([StringComparer]::Ordinal)
        $state['retiredCards'] = @{}
        $state['reviewCardBlob'] = ''
        $state['repo'] = $Setup.Repo
        $state['baseKey'] = $Setup.BaseKey
    }
    $syncTarget = Get-GitStateSyncTarget $Setup
    if ($null -ne $syncTarget) {
        try {
            $head = Get-GhHead -Gh $Setup.Gh -Branch $syncTarget.Branch
            if ($head.Sha) {
                $blob = Get-GhFileAtRevision -Gh $Setup.Gh -Revision $head.Sha -Path $syncTarget.Path
                if ($blob) {
                    $remoteText = (New-Object System.Text.UTF8Encoding($false)).GetString((Get-GhBlob -Gh $Setup.Gh -Sha $blob))
                    $remoteState = ConvertFrom-GitStateJson -Text $remoteText -ExpectedRepo $Setup.Repo -ExpectedBaseKey $Setup.BaseKey
                    if (Merge-GitState -Local $state -Remote $remoteState) {
                        [System.IO.File]::WriteAllText($Setup.StatePath, (ConvertTo-Json -InputObject $state -Depth 6), $Utf8Bom)
                        Write-RunLog ("git: общее состояние {0} получено из ветки {1}" -f $syncTarget.Path, $syncTarget.Branch)
                    }
                }
            }
        }
        catch {
            Write-RunLog ("git: не прочитал общее состояние {0} (продолжаю локально): {1}" -f $syncTarget.Path, $_.Exception.Message)
        }
    }
    return $state
}

function Save-GitState {
    param($Setup, $State, [switch]$LocalOnly)
    if ($Setup.BaseKey -and -not [string]$State['baseKey']) { $State['baseKey'] = $Setup.BaseKey }
    $State['time'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $State['updatedUtc'] = [DateTime]::UtcNow.ToString('o')
    [System.IO.File]::WriteAllText($Setup.StatePath, (ConvertTo-Json -InputObject $State -Depth 6), $Utf8Bom)
    if ($LocalOnly) { return }
    $syncTarget = Get-GitStateSyncTarget $Setup
    if ($null -eq $syncTarget) { return }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $head = Get-GhHead -Gh $Setup.Gh -Branch $syncTarget.Branch
            if (-not $head.Sha) { return }
            $blob = Get-GhFileAtRevision -Gh $Setup.Gh -Revision $head.Sha -Path $syncTarget.Path
            if ($blob) {
                $remoteText = $utf8NoBom.GetString((Get-GhBlob -Gh $Setup.Gh -Sha $blob))
                $remoteState = ConvertFrom-GitStateJson -Text $remoteText -ExpectedRepo $Setup.Repo -ExpectedBaseKey $Setup.BaseKey
                if ((Get-GitStateComparableJson $State) -ceq (Get-GitStateComparableJson $remoteState)) { return }
                if (Merge-GitState -Local $State -Remote $remoteState) {
                    [System.IO.File]::WriteAllText($Setup.StatePath, (ConvertTo-Json -InputObject $State -Depth 6), $Utf8Bom)
                    if ((Get-GitStateComparableJson $State) -ceq (Get-GitStateComparableJson $remoteState)) { return }
                }
            }
            $bytes = $utf8NoBom.GetBytes((ConvertTo-Json -InputObject $State -Depth 6))
            $commitSha = New-GhCommit -Gh $Setup.Gh -Parent $head.Sha -Changes @([pscustomobject]@{ Path = $syncTarget.Path; Bytes = $bytes }) -Message ("Состояние git для {0}" -f $Setup.BaseKey)
            Set-GhBranch -Gh $Setup.Gh -Branch $syncTarget.Branch -Sha $commitSha
            Write-RunLog ("git: общее состояние {0} сохранено в ветку {1} ({2})" -f $syncTarget.Path, $syncTarget.Branch, (Get-GitShort $commitSha))
            return
        }
        catch {
            $msg = [string]$_.Exception.Message
            if ($attempt -lt 4 -and $msg -match '422|fast.?forward|перематывается') {
                Start-Sleep -Milliseconds (300 * $attempt)
                continue
            }
            Write-RunLog ("git: общее состояние {0} не отправлено (продолжаю локально): {1}" -f $syncTarget.Path, $msg)
            return
        }
    }
}

function Get-GitShort {
    param([string]$Sha)
    if ($Sha.Length -ge 7) { return $Sha.Substring(0, 7) }
    return $Sha
}

function Get-GitFolders {
    # Что ведётся в git: имена папок extensions/<имя> и processings/<имя> среди путей файлов. HasProcessings - в git
    # есть processings/ (папки или manifest.json): тогда ведутся все элементы справочника обработок.
    param([hashtable]$Files)
    $extensions = New-Object System.Collections.Generic.List[string]
    $processings = New-Object System.Collections.Generic.List[string]
    $hasProcessings = $false
    foreach ($path in @($Files.Keys)) {
        $parts = ([string]$path).Split('/')
        if ($parts[0] -eq 'processings' -and $parts.Count -ge 2) { $hasProcessings = $true }
        if ($parts.Count -lt 3) { continue }
        if ($parts[0] -eq 'extensions' -and $parts[1] -notin $excludedExtensions -and -not $extensions.Contains($parts[1])) { $extensions.Add($parts[1]) }
        elseif ($parts[0] -eq 'processings' -and ($parts[1] -split '~', 2)[0] -notin $excludedProcessings -and -not $processings.Contains($parts[1])) { $processings.Add($parts[1]) }
    }
    return [pscustomobject]@{ Extensions = @($extensions | Sort-Object); Processings = @($processings | Sort-Object); HasProcessings = $hasProcessings }
}

function Get-GitProcessingFolders {
    # Папка в processings/ для каждого элемента справочника обработок (ссылка -> папка). Основной элемент имени
    # объекта - тот, в который пишет загрузка (не помечен на удаление, используемый - первым, режим regepf), - в папке
    # <имя объекта>; остальные с тем же именем - в <имя объекта>~<8 знаков ссылки>, их «Загрузить из git» не грузит.
    param($Items)
    $folders = @{}
    foreach ($group in @($Items | Group-Object ObjName)) {
        $ordered = @($group.Group | Sort-Object @{ Expression = { [int][bool]$_.Deleted } }, @{ Expression = { if ([string]$_.Use -eq 'Используется') { 0 } else { 1 } } }, @{ Expression = { [string]$_.Ref } })
        for ($index = 0; $index -lt $ordered.Count; $index++) {
            $item = $ordered[$index]
            if ($index -eq 0 -and -not $item.Deleted) { $folders[[string]$item.Ref] = [string]$item.ObjName }
            else { $folders[[string]$item.Ref] = '{0}~{1}' -f $item.ObjName, ([string]$item.Ref).Substring(0, [Math]::Min(8, ([string]$item.Ref).Length)) }
        }
    }
    return $folders
}

function Get-GitProcessingManifest {
    # processings/manifest.json: что за элемент справочника за каждой папкой. Пишет гейт при выгрузке из temp; при
    # загрузке из git привязывает каталог к карточке. Регистрацию и последующие изменения различаем по ссылке.
    param($Items, [hashtable]$Folders)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('[')
    $sorted = @($Items | Sort-Object @{ Expression = { [string]$Folders[[string]$_.Ref] } })
    for ($index = 0; $index -lt $sorted.Count; $index++) {
        $item = $sorted[$index]
        $folder = 'null'
        $file = 'null'
        $hash = 'null'
        if ($item.File) {
            $folder = ConvertTo-GhJsonString ([string]$Folders[[string]$item.Ref])
            $file = ConvertTo-GhJsonString (Split-Path -Leaf $item.File)
            $hash = ConvertTo-GhJsonString ('sha256:' + ([string]$item.Hash).Replace('-', '').ToLowerInvariant())
        }
        $targets = '[' + ((@($item.Targets) | Where-Object { $_ } | ForEach-Object { ConvertTo-GhJsonString ([string]$_) }) -join ', ') + ']'
        $fields = New-Object System.Collections.Generic.List[string]
        $fields.Add(('"folder": ' + $folder))
        $fields.Add(('"objectName": ' + (ConvertTo-GhJsonString ([string]$item.ObjName))))
        $fields.Add(('"title": ' + (ConvertTo-GhJsonString ([string]$item.Title))))
        $fields.Add(('"kind": ' + (ConvertTo-GhJsonString ([string]$item.Kind))))
        $fields.Add(('"fileUpdatedAt": ' + $(if ($item.FileUpdatedAt) { ConvertTo-GhJsonString $item.FileUpdatedAt } else { 'null' })))
        $fields.Add(('"fileDateSource": ' + $(if ($item.FileUpdatedAt) { '"Gate.ProcessingFileChanged"' } else { 'null' })))
        $fields.Add(('"cardUpdatedAt": ' + $(if ($item.CardUpdatedAt) { ConvertTo-GhJsonString $item.CardUpdatedAt } else { 'null' })))
        $fields.Add(('"cardDateSource": ' + $(if ($item.CardDateSource) { ConvertTo-GhJsonString $item.CardDateSource } else { 'null' })))
        $fields.Add(('"version": ' + (ConvertTo-GhJsonString ([string]$item.Version))))
        $fields.Add(('"use": ' + (ConvertTo-GhJsonString ([string]$item.Use))))
        $fields.Add(('"safeMode": ' + ([string][bool]$item.SafeMode).ToLowerInvariant()))
        $fields.Add(('"deleted": ' + ([string][bool]$item.Deleted).ToLowerInvariant()))
        $fields.Add(('"ref": ' + (ConvertTo-GhJsonString ([string]$item.Ref))))
        $fields.Add(('"file": ' + $file))
        $fields.Add(('"fileHash": ' + $hash))
        if ($item.TargetsError) { $fields.Add(('"targets": null')); $fields.Add(('"targetsError": ' + (ConvertTo-GhJsonString ([string]$item.TargetsError)))) }
        else { $fields.Add(('"targets": ' + $targets)) }
        $tail = ''
        if ($index -lt $sorted.Count - 1) { $tail = ',' }
        $lines.Add('  {')
        $lines.Add(('    ' + ($fields -join (",`n    "))))
        $lines.Add(('  }' + $tail))
    }
    $lines.Add(']')
    return ($lines -join "`n") + "`n"
}

function Add-GitSnapshotFiles {
    # Файлы папки выгрузки -> путь в репозитории (Prefix + путь через /). ConfigDumpInfo.xml не берётся.
    param([hashtable]$Files, [string]$Dir, [string]$Prefix)
    $full = [System.IO.Path]::GetFullPath($Dir).TrimEnd('\', '/')
    foreach ($file in @(Get-ChildItem -LiteralPath $Dir -Recurse -File)) {
        Test-UiStop
        $relative = $file.FullName.Substring($full.Length + 1).Replace('\', '/')
        if ($relative -eq 'ConfigDumpInfo.xml') { continue }
        $repoPath = $Prefix + $relative
        if ($Prefix.StartsWith('processings/', [System.StringComparison]::Ordinal) -and -not (Test-GitProcessingDumpPath $repoPath)) { continue }
        $Files[$repoPath] = $file.FullName
    }
}

function Get-TempSnapshot {
    # Выгрузить из temp расширения, которые ведутся в git, и (WithProcessings) все элементы справочника обработок
    # в рабочую папку git\<репозиторий>\work. Files: путь в репозитории -> файл на диске; Missing: чего в temp нет;
    # Prefixes: что выгрузилось (у обработок - вся processings/); Processings и Folders - элементы справочника и их папки.
    param($Setup, [string[]]$Extensions, [switch]$WithProcessings, [switch]$WithActionDone)
    $files = @{}
    $missing = New-Object System.Collections.Generic.List[string]
    $prefixes = New-Object System.Collections.Generic.List[string]
    $names = @($Extensions | Where-Object { $_ -and $_ -notin $excludedExtensions })
    $exported = 0
    Send-UiPlan -StepNames @($names | ForEach-Object { 'Выгрузить {0} из {1}' -f $_, $script:TempBase }) -Operations
    try {
        if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'snapshot-extensions'; done = 0; total = $names.Count } }
        foreach ($name in $names) {
            $dump = Update-DumpDir -BaseName $script:TempBase -Extension $name -Dir (Join-Path (Join-Path $Setup.Work 'extensions') $name)
            if ($dump.Absent) { $missing.Add(('расширение ' + $name)); continue }
            if (-not $dump.Ok) { throw ("{0} из {1} не выгрузилось в файлы: {2}" -f $name, $script:TempBase, $dump.Detail) }
            Add-GitSnapshotFiles -Files $files -Dir $dump.Dir -Prefix ('extensions/' + $name + '/')
            $prefixes.Add(('extensions/' + $name + '/'))
            $exported++
            if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'snapshot-extensions'; done = $exported; total = $names.Count } }
        }
        $items = @()
        $folders = @{}
        $skipped = @()
        $extItems = @{}
        $actionDone = @{}
        $actionDoneOk = $false
        $eventLogSince = ''
        if ($names.Count -gt 0) {
            Write-Line ("Выгружено расширений из {0}: {1} из {2}" -f $script:TempBase, $exported, $names.Count)
        }
        $extLoaded = $false
        $actionsRegister = if ($WithActionDone) { [string](Get-Setting $cfg 'ActionsRegister' '') } else { '' }
        if ($WithProcessings) {
            $taken = Add-GitProcessingSnapshot -Files $files -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword `
                -Root (Join-Path $Setup.Work 'processings') -EpfDir (Join-Path $script:RunDir 'epf') -Source 'temp' `
                -WithExtensionStates:($names.Count -gt 0) -ReadActionRegister $actionsRegister
            $items = $taken.Items
            $folders = $taken.Folders
            $skipped = @($taken.Skipped)
            $prefixes.Add('processings/')
            if ($names.Count -gt 0 -and $taken.ExtensionsOk -and $null -ne $taken.Extensions) {
                $extItems = $taken.Extensions
                $extLoaded = $true
            }
            if ($taken.ActionDoneOk -and $null -ne $taken.ActionDone) {
                $actionDone = $taken.ActionDone
                $actionDoneOk = $true
            }
        }
        if ($names.Count -gt 0 -and -not $extLoaded) {
            $extStates = Get-ExtensionStates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
            if ($extStates.Ok -and $null -ne $extStates.Items) { $extItems = $extStates.Items }
        }
        return [pscustomobject]@{
            Files = $files; Missing = $missing.ToArray(); Prefixes = $prefixes.ToArray(); Extensions = $extItems
            Processings = $items; Folders = $folders; Skipped = $skipped; ActionDone = $actionDone; ActionDoneOk = $actionDoneOk
        }
    }
    finally {
        if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'snapshot-extensions'; done = 0; total = 0 } }
    }
}

function Add-GitProcessingSnapshot {
    # Все элементы справочника обработок базы (внешнее соединение, только чтение) - выгрузкой в файлы в папку Root
    # (конфигуратор temp) и manifest.json; в Files - пути processings/... Возвращает Items и Folders.
    param([hashtable]$Files, [string]$BaseName, [string]$User, [string]$Password, [string]$Root, [string]$EpfDir, [string]$Source, [switch]$WithExtensionStates, [string]$ReadActionRegister = '')
    if (Test-Path -LiteralPath $EpfDir) { Remove-Item -LiteralPath $EpfDir -Recurse -Force }
    $export = Export-Processings -BaseName $BaseName -User $User -Password $Password -Dir $EpfDir -All -ForGit -WithExtensionStates:$WithExtensionStates -ReadActionRegister $ReadActionRegister
    if (-not $export.Ok) { throw ("обработки {0} не выгрузил: {1}" -f $BaseName, $export.Error) }
    $items = @($export.Items)
    $folders = Get-GitProcessingFolders $items
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    # Выгрузка в файлы - запуск конфигуратора на каждый файл. Файл тот же, что в прошлый раз (хеш, тот же
    # конфигуратор), - выгрузка с прошлого раза: ночью и на каждой загрузке из git иначе ушли бы десятки минут.
    $cachePath = Join-Path (Split-Path -Parent $Root) 'processings.cache.json'
    $cache = @{}
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $read = [System.IO.File]::ReadAllText($cachePath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            foreach ($property in $read.PSObject.Properties) { $cache[$property.Name] = [string]$property.Value }
        }
        catch { Write-RunLog ("git: {0} не прочитан, обработки выгружаю заново: {1}" -f $cachePath, $_.Exception.Message) }
    }
    $savedCache = [ordered]@{}
    foreach ($cacheKey in $cache.Keys) { $savedCache[$cacheKey] = $cache[$cacheKey] }
    $kept = [ordered]@{}
    $skipped = @()
    $dumpedCount = 0
    $withFile = @($items | Where-Object { $_.File } | Sort-Object @{ Expression = { [string]$folders[[string]$_.Ref] } })
    # Сколько выгружать конфигуратором (не с прошлого раза) - чтобы в строке хода было «N из M».
    $isFresh = { param($Entry) $entryFolder = [string]$folders[[string]$Entry.Ref]; ($cache.Contains($entryFolder) -and $cache[$entryFolder] -eq ('{0}|{1}' -f $Entry.Hash, $script:V8) -and (Test-Path -LiteralPath (Join-Path (Join-Path $Root $entryFolder) ($Entry.ObjName + '.xml')))) }
    $toDump = @($withFile | Where-Object { -not (& $isFresh $_) }).Count
    if ($toDump -gt 0) { Write-Line ("  обработок {0} с файлом {1}: выгрузить в файлы {2}, остальные - с прошлого раза" -f $BaseName, $withFile.Count, $toDump) }
    foreach ($item in $withFile) {
        Test-UiStop
        $folder = [string]$folders[[string]$item.Ref]
        $dir = Join-Path $Root $folder
        $key = '{0}|{1}' -f $item.Hash, $script:V8
        if (-not (& $isFresh $item)) {
            $dumpedCount++
            $dumped = Get-ProcessingDump -File $item.File -Dir $dir -Title ("Выгрузить в файлы {0} из {1} ({2} из {3})" -f $folder, $Source, $dumpedCount, $toDump)
            if (-not $dumped) {
                # Принятая файлом целиком (binaries/manifest.json, тот же sha256) не выгружается в файлы - так и задумано.
                $itemSha = ([string]$item.Hash).Replace('-', '').ToLowerInvariant()
                if ($null -ne $script:GitBinaryShas -and $script:GitBinaryShas.ContainsKey($itemSha)) {
                    Write-RunLog ("git: {0} - принята файлом целиком (sha256 {1}), в файлы не выгружаю" -f $folder, $itemSha)
                    $skipped += $folder
                    continue
                }
                throw ("обработка {0} ({1}) из {2} не выгрузилась в файлы, см. run.log" -f $folder, $item.Title, $BaseName)
            }
            # ** Хлебников С.Ю. 20261207 Фиксируем кеш после каждой выгруженной обработки атомарно, чтобы прерывание не теряло прогресс.
            $savedCache[$folder] = $key
            $tmpCache = $cachePath + '.tmp'
            [System.IO.File]::WriteAllText($tmpCache, (ConvertTo-Json -InputObject $savedCache), $Utf8Bom)
            Move-Item -LiteralPath $tmpCache -Destination $cachePath -Force
            # ** Хлебников С.Ю. 20261207 конец
        }
        $kept[$folder] = $key
        Add-GitSnapshotFiles -Files $Files -Dir $dir -Prefix ('processings/' + $folder + '/')
    }
    # Папки элементов, которых в справочнике больше нет, - долой из рабочей папки: иначе попали бы в сравнение.
    foreach ($old in @(Get-ChildItem -LiteralPath $Root -Directory)) { if (-not $kept.Contains($old.Name)) { Remove-Item -LiteralPath $old.FullName -Recurse -Force } }
    [System.IO.File]::WriteAllText($cachePath, (ConvertTo-Json -InputObject $kept), $Utf8Bom)
    $manifest = Join-Path $Root 'manifest.json'
    [System.IO.File]::WriteAllText($manifest, (Get-GitProcessingManifest -Items $items -Folders $folders), (New-Object System.Text.UTF8Encoding($false)))
    $Files['processings/manifest.json'] = $manifest
    Write-RunLog ("git: обработок {0} в справочнике {1}, с файлом {2}, выгружено конфигуратором {3}, остальные - с прошлого раза" -f $BaseName, $items.Count, $kept.Count, $dumpedCount)
    return [pscustomobject]@{
        Items = $items; Folders = $folders; Skipped = $skipped; Extensions = $export.Extensions
        ExtensionsOk = [bool]$export.ExtensionsOk; ActionDone = $export.ActionDone; ActionDoneOk = [bool]$export.ActionDoneOk
    }
}

function Read-GitJsonFile {
    # JSON-файл коммита (Files - Get-GhFiles этого коммита) как объект; нет файла или не разобрался - $null.
    param($Setup, [hashtable]$Files, [string]$Path)
    if (-not $Files.ContainsKey($Path)) { return $null }
    try {
        $bytes = Get-GhBlob -Gh $Setup.Gh -Sha ([string]$Files[$Path])
        $text = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes).TrimStart([char]0xFEFF)
        if (-not $text.Trim()) { return $null }
        return (ConvertFrom-Json -InputObject $text)
    }
    catch { Write-RunLog ("git: {0} не прочитан: {1}" -f $Path, $_.Exception.Message); return $null }
}

function Get-GitManifestRefs {
    # processings/manifest.json коммита: папка -> элемент справочника (ref, objectName, file). По ним загрузка пишет
    # обработку в свой элемент, а не в первый с тем же именем объекта.
    param($Setup, [hashtable]$Files)
    $refs = @{}
    $manifest = Read-GitJsonFile -Setup $Setup -Files $Files -Path 'processings/manifest.json'
    foreach ($item in @($manifest)) {
        if ($null -eq $item -or $null -eq $item.PSObject.Properties['folder'] -or -not [string]$item.folder) { continue }
        $refs[[string]$item.folder] = $item
    }
    return $refs
}

function Get-GitBinaries {
    # binaries/manifest.json коммита (раздел 5.26): обработки, принятые файлом целиком (защищённые, непрозрачные) -
    # папка -> запись (folder, objectName, file, sha256, ref). Файл - binaries/<папка>/<файл>, ставится только с этим sha256.
    param($Setup, [hashtable]$Files)
    $list = @{}
    $manifest = Read-GitJsonFile -Setup $Setup -Files $Files -Path 'binaries/manifest.json'
    foreach ($item in @($manifest)) {
        if ($null -eq $item -or $null -eq $item.PSObject.Properties['folder'] -or -not [string]$item.folder) { continue }
        if ([string](Get-UiField $item 'objectName' '') -in $excludedProcessings -or [string]$item.folder -in $excludedProcessings) { continue }
        $list[[string]$item.folder] = $item
    }
    return $list
}

function Initialize-GitBinaryShas {
    # sha256 файлов, принятых целиком (binaries/manifest.json данных коммитов): такие элементы справочника temp не
    # выгружаются в файлы (Add-GitProcessingSnapshot) и не считаются правкой temp.
    param($Setup, $FileSets)
    $script:GitBinaryShas = @{}
    foreach ($files in @($FileSets)) {
        if ($null -eq $files) { continue }
        $binaries = Get-GitBinaries -Setup $Setup -Files $files
        foreach ($folder in @($binaries.Keys)) { $script:GitBinaryShas[([string]$binaries[$folder].sha256).ToLowerInvariant()] = $folder }
    }
}

function Test-GitProcessingDumpPath {
    # 1С выгружает из .epf/.erf только <ИмяОбъекта>.xml и каталог <ИмяОбъекта>/...
    # Сопроводительные файлы репозитория внутри processings/<папка>/ (README.md, tests/* и т.д.)
    # в дамп 1С не попадают и не должны вызывать ложный дрифт, удаление в PR или лишнюю пересборку.
    param([string]$Path)
    if ($Path -cnotmatch '^processings/([^/]+)/(.+)$') { return $true }
    $folder = $Matches[1]
    $rel = $Matches[2]
    $objName = ($folder -split '~', 2)[0]
    if (-not $objName) { return $true }
    return ($rel -ceq ($objName + '.xml') -or $rel.StartsWith($objName + '/', [System.StringComparison]::Ordinal))
}

function Get-GitSkippedPaths {
    # Пути папок processings/<папка>/ коммита, которые выгрузка temp пропустила (обработка принята файлом целиком)
    # или которые не относятся к выгрузке 1С (README.md, tests/* и т.д.).
    param($Snapshot, [hashtable]$Files)
    $skippedFolders = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::Ordinal)
    foreach ($folder in @($Snapshot.Skipped)) { if ($folder) { [void]$skippedFolders.Add([string]$folder) } }
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($path in $Files.Keys) {
        $s = [string]$path
        if (-not $s.StartsWith('processings/', [System.StringComparison]::Ordinal)) { continue }
        $slash = $s.IndexOf('/', 12)
        if ($slash -lt 0) { continue }
        if (-not (Test-GitProcessingDumpPath $s)) {
            $paths.Add($s)
            continue
        }
        $folder = $s.Substring(12, $slash - 12)
        if ($skippedFolders.Contains($folder) -or (($folder -split '~', 2)[0] -in $excludedProcessings)) {
            $paths.Add($s)
        }
    }
    return , @($paths.ToArray())
}

function Test-GitPrefix {
    param([string]$Path, [string[]]$Prefixes)
    foreach ($prefix in @($Prefixes)) { if ($Path.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $true } }
    return $false
}

function Compare-GitSnapshot {
    # Чем выгрузка temp отличается от файлов коммита - только в выгрузившихся папках. Path, Kind (add, change,
    # delete), File (файл на диске), Sha (git-хеш файла). Ignore - пути, которые не сравниваются.
    param([hashtable]$Local, [hashtable]$Remote, [string[]]$Prefixes, [string[]]$Ignore = @(), [hashtable]$LocalShas)
    $ignoreSet = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ig in @($Ignore)) { if ($null -ne $ig) { [void]$ignoreSet.Add([string]$ig) } }
    $changes = New-Object System.Collections.Generic.List[object]
    $localKeys = New-Object System.Collections.Generic.List[string]
    foreach ($path in $Local.Keys) {
        $s = [string]$path
        if (-not $ignoreSet.Contains($s)) { $localKeys.Add($s) }
    }
    $localKeys.Sort([System.StringComparer]::OrdinalIgnoreCase)
    $shaObj = if ($null -eq $LocalShas) { [System.Security.Cryptography.SHA1]::Create() } else { $null }
    try {
        foreach ($path in $localKeys) {
            $sha = if ($null -ne $LocalShas) { $LocalShas[$path] } else { Get-GitBlobSha ([System.IO.File]::ReadAllBytes($Local[$path])) -Sha $shaObj }
            if (-not $Remote.ContainsKey($path)) { $changes.Add([pscustomobject]@{ Path = $path; Kind = 'add'; File = $Local[$path]; Sha = $sha }) }
            elseif ([string]$Remote[$path] -ne $sha) { $changes.Add([pscustomobject]@{ Path = $path; Kind = 'change'; File = $Local[$path]; Sha = $sha }) }
        }
    }
    finally { if ($null -ne $shaObj) { $shaObj.Dispose() } }
    $remoteKeys = New-Object System.Collections.Generic.List[string]
    foreach ($path in $Remote.Keys) {
        $s = [string]$path
        if (-not $ignoreSet.Contains($s) -and -not $Local.ContainsKey($s) -and (Test-GitPrefix $s $Prefixes)) { $remoteKeys.Add($s) }
    }
    $remoteKeys.Sort([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $remoteKeys) {
        $changes.Add([pscustomobject]@{ Path = $path; Kind = 'delete'; File = ''; Sha = '' })
    }
    return , @($changes.ToArray())
}

function Get-GitChangeLines {
    # По папкам: «extensions/X: изменено 2, новых 1, удалено 0».
    param($Changes)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($group in @($Changes | Group-Object { $parts = ([string]$_.Path).Split('/'); if ($parts.Count -ge 3) { $parts[0] + '/' + $parts[1] } else { [string]$_.Path } } | Sort-Object Name)) {
        $kinds = @($group.Group | ForEach-Object { $_.Kind })
        $lines.Add(("{0}: изменено {1}, новых {2}, удалено {3}" -f $group.Name, @($kinds | Where-Object { $_ -eq 'change' }).Count, @($kinds | Where-Object { $_ -eq 'add' }).Count, @($kinds | Where-Object { $_ -eq 'delete' }).Count))
    }
    return , @($lines.ToArray())
}

function Get-GitFileLines {
    # Изменения по файлам: «~ путь» (изменён), «+ путь» (новый), «- путь» (удалён); не больше Limit строк, остальное -
    # числом. Дополняет строки по папкам (Get-GitChangeLines): на экране видно не только сколько, но и что.
    param($Changes, [int]$Limit = 10)
    $lines = New-Object System.Collections.Generic.List[string]
    $list = @($Changes | Sort-Object Path)
    foreach ($change in @($list | Select-Object -First $Limit)) {
        $mark = '~'
        if ($change.Kind -eq 'add') { $mark = '+' } elseif ($change.Kind -eq 'delete') { $mark = '-' }
        $lines.Add(('{0} {1}' -f $mark, $change.Path))
    }
    if ($list.Count -gt $Limit) { $lines.Add(('... и ещё файлов: {0}' -f ($list.Count - $Limit))) }
    return , @($lines.ToArray())
}

function New-GitVerifiedCommit {
    # Коммит изменений поверх Parent и проверка: в дереве нового коммита каждый файл с тем же хешем, что на диске,
    # удалённых нет. Не сошлось - исключение, ветки не двигаются.
    param($Setup, [string]$Parent, $Changes, [string]$Message)
    $list = @($Changes | ForEach-Object {
            if ($_.Kind -eq 'delete') { [pscustomobject]@{ Path = $_.Path; Bytes = $null } }
            else { [pscustomobject]@{ Path = $_.Path; Bytes = [System.IO.File]::ReadAllBytes($_.File) } }
        })
    if ($list.Count -eq 0) { throw 'нет изменений для коммита. Ветки не трогаю' }
    if ($Parent) {
        $parentFiles = Get-GhFiles -Gh $Setup.Gh -Commit $Parent
        $hasEffectiveChange = $false
        foreach ($item in $Changes) {
            if ($item.Kind -eq 'delete') {
                if ($parentFiles.ContainsKey($item.Path)) { $hasEffectiveChange = $true; break }
            }
            else {
                $itemSha = if ($item.PSObject.Properties['Sha'] -and $item.Sha) { [string]$item.Sha } else { Get-GitBlobSha ([System.IO.File]::ReadAllBytes($item.File)) }
                if (-not $parentFiles.ContainsKey($item.Path) -or [string]$parentFiles[$item.Path] -cne $itemSha) { $hasEffectiveChange = $true; break }
            }
        }
        if (-not $hasEffectiveChange) {
            throw ("изменения полностью совпадают с коммитом {0}: пустой коммит не создаю. Ветки не трогаю" -f (Get-GitShort $Parent))
        }
    }
    $sha = New-GhCommit -Gh $Setup.Gh -Parent $Parent -Changes $list -Message $Message
    $check = Get-GhFiles -Gh $Setup.Gh -Commit $sha
    $bad = @($Changes | Where-Object { ($_.Kind -eq 'delete' -and $check.ContainsKey($_.Path)) -or ($_.Kind -ne 'delete' -and [string]$check[$_.Path] -ne $_.Sha) })
    if ($bad.Count -gt 0) {
        throw ("коммит {0} не сошёлся с выгрузкой: файлов {1}, например {2}. Ветки не трогаю" -f (Get-GitShort $sha), $bad.Count, $bad[0].Path)
    }
    Write-RunLog ("git: коммит {0} поверх {1}, файлов {2}" -f $sha, $Parent, @($Changes).Count)
    return $sha
}

function Get-GitReadme {
    return (@(
            '# Расширения и внешние обработки',
            '',
            'В `extensions/<имя>/` лежат расширения, в `processings/<имя>/` — обработки, отчёты и печатные формы из тестовой базы.',
            '',
            'При выгрузке гейт сохраняет карточки справочника «Дополнительные отчёты и обработки» в `processings/manifest.json`.',
            'Основная карточка получает каталог с именем объекта, одноимённые — каталог `<имя>~<8 знаков ссылки>`.',
            'При загрузке изменённого дубля гейт берёт ссылку на карточку из манифеста. Дубль без ссылки или с пометкой удаления пропускает.',
            '',
            'Файлы действий после обновления лежат в `actions/`. При приёмке поставки гейт ведёт журналы в `deliveries/`.',
            'Для обработки, принятой целым файлом, гейт сверяет SHA-256 из `binaries/manifest.json`.',
            'Служебный файл конфигуратора `ConfigDumpInfo.xml` в Git не хранится.',
            '',
            '`main` - то, что должно стоять в тестовой базе. Правки - веткой и pull request. В тестовую базу main загружает гейт',
            '(«Загрузить из git»: проверки, канарейка, самопроверка, тесты); правки, сделанные прямо в тестовой базе, гейт выгружает',
            'веткой `temp/<время>` и pull request («Выгрузить temp в git»).',
            '',
            'Концы строк git не трогает (`.gitattributes`: `* -text`): файлы байт в байт такие, как их выгружает конфигуратор.'
        ) -join "`n") + "`n"
}

function Select-GitTracked {
    # Первая выгрузка: что вести в git. Расширения - из Extensions (тестовые не берутся), отмечает человек; обработки -
    # да или нет: если да, то все элементы справочника temp. $null - отмена.
    param($Setup)
    $candidates = @(@(Get-Setting $cfg 'Extensions' @()) | Where-Object { $_ } | ForEach-Object { [string]$_ } |
            Where-Object { $name = $_; @($unitOnly | Where-Object { [string]$_ -ieq $name }).Count -eq 0 })
    if ($candidates.Count -eq 0) { throw 'в настройке Extensions нет расширений' }
    $picked = Select-UiMany -Header ("Первая выгрузка в {0}: какие расширения {1} вести в git" -f $Setup.Repo, $script:TempBase) -Items $candidates -Preselected @(0..($candidates.Count - 1)) `
        -Notes @('Вендорские и чужие расширения можно не брать: их обновления приходят файлами .cfe.')
    if ($null -eq $picked) { return $null }
    $extensions = @($picked | ForEach-Object { $candidates[$_] })
    $withProcessings = $false
    $epfDir = Join-Path $script:RunDir 'epf-list'
    $export = Export-Processings -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword -Dir $epfDir -All
    if (-not $export.Ok) { throw ("обработки {0} не прочитал: {1}" -f $script:TempBase, $export.Error) }
    $items = @($export.Items)
    if ($items.Count -gt 0) {
        $deleted = @($items | Where-Object { $_.Deleted }).Count
        $want = Confirm-Ui -Question ("Вести в git и внешние обработки, отчёты и печатные формы {0}? Все элементы справочника: {1}, из них помечены на удаление {2}. По папке на элемент и processings/manifest.json." -f $script:TempBase, $items.Count, $deleted) -Yes 'Да, все' -No 'Нет, только расширения'
        if ($null -eq $want) { return $null }
        $withProcessings = [bool]$want
    }
    return [pscustomobject]@{ Extensions = $extensions; Processings = @(); HasProcessings = $withProcessings }
}

function Clear-GitLoadedForChanges {
    # После выгрузки правок в PR основой для затронутых объектов становится новый снимок State.commit:
    # прежнюю пообъектную запись загрузки снимаем, чтобы повторная сверка и обратный откат правки работали точно.
    param($State, $Changes)
    if (-not $State.Contains('loadedCleared') -or $null -eq $State['loadedCleared']) {
        $State['loadedCleared'] = [hashtable]::new([StringComparer]::Ordinal)
    }
    $clearedUtc = [DateTime]::UtcNow.ToString('o')
    foreach ($ch in @($Changes)) {
        if ($null -eq $ch) { continue }
        $chPath = [string]$ch.Path
        if ($chPath -cmatch '^extensions/([^/]+)/') {
            $extName = $Matches[1]
            if ($State.Contains('loadedExtensions') -and $null -ne $State['loadedExtensions'] -and $State['loadedExtensions'].ContainsKey($extName)) {
                $State['loadedExtensions'].Remove($extName)
            }
            $State['loadedCleared']['ext:' + $extName] = $clearedUtc
        }
        elseif ($chPath -cmatch '^processings/([^/]+)/') {
            $procFolder = $Matches[1]
            if ($State.Contains('loadedProcessings') -and $null -ne $State['loadedProcessings'] -and $State['loadedProcessings'].ContainsKey($procFolder)) {
                $State['loadedProcessings'].Remove($procFolder)
            }
            $State['loadedCleared']['proc:' + $procFolder] = $clearedUtc
        }
    }
}

function New-GitTempBranch {
    # Снимок temp поверх Base. Только новая ветка и PR. Отмечаем снимок в state.json после создания PR.
    # Открытый PR выгрузки, и снимок - поверх его же коммита: новый коммит в ту же ветку, второго PR нет.
    param($Setup, $State, [string]$Base, $Changes, [string]$Note = '')
    $stamp = Get-Date
    $manifestChange = @($Changes | Where-Object { $_.Path -ceq 'processings/manifest.json' -and $_.Kind -ne 'delete' })
    $subject = "Правки $script:TempBase"
    $titleSubject = 'Правки temp'
    $intro = "Правки, сделанные прямо в $script:TempBase, - выгружены гейтом («Выгрузить temp в git»)."
    if ($Changes.Count -eq 1 -and $Changes[0].Path -eq 'processings/manifest.json') {
        $subject = "Снимок карточек обработок $script:TempBase"
        $titleSubject = $subject
        $intro = 'Исходники совпадают с основой снимка. Гейт выгрузил сведения справочника внешних обработок в processings/manifest.json.'
    }
    if ([int]$State['pendingNumber'] -gt 0 -and [string]$State['pendingBranch'] -and $Base -eq [string]$State['pendingCommit']) {
        $open = $null
        try { $open = Get-GhPull -Gh $Setup.Gh -Number ([int]$State['pendingNumber']) }
        catch { Write-RunLog ("git: pull request #{0} не прочитан, выгружаю новым: {1}" -f $State['pendingNumber'], $_.Exception.Message) }
        if ($null -ne $open -and $open.State -eq 'open' -and $open.HeadRef -eq [string]$State['pendingBranch'] -and $open.Head -eq $Base) {
            $sha = New-GitVerifiedCommit -Setup $Setup -Parent $Base -Changes $Changes -Message ("{0} от {1}" -f $subject, $stamp.ToString('dd.MM.yyyy HH:mm'))
            Set-GhBranch -Gh $Setup.Gh -Branch $open.HeadRef -Sha $sha
            $comment = New-Object System.Collections.Generic.List[string]
            $comment.Add(("{0} от {1} (коммит {2}) - в этот же pull request." -f $subject, $stamp.ToString('dd.MM.yyyy HH:mm'), $sha))
            foreach ($line in (Get-GitChangeLines $Changes)) { $comment.Add(('- ' + $line)) }
            try { Add-GhComment -Gh $Setup.Gh -Number $open.Number -Body ($comment -join "`n") }
            catch { Write-RunLog ("git: комментарий к pull request #{0} не записан: {1}" -f $open.Number, $_.Exception.Message) }
            $State['commit'] = $sha
            $State['how'] = 'export'
            $State['pendingCommit'] = $sha
            if ($manifestChange.Count) { $State['reviewCardBlob'] = $manifestChange[0].Sha }
            Clear-GitLoadedForChanges -State $State -Changes $Changes
            Save-GitState $Setup $State
            Write-Line ("Дописал в открытый pull request #{0} (ветка {1}): коммит {2}. Дождись CI для новой версии PR." -f $open.Number, $open.HeadRef, (Get-GitShort $sha)) 'Green'
            return [pscustomobject]@{ Branch = $open.HeadRef; Sha = $sha; Number = $open.Number; Url = $open.Url; Continued = $true }
        }
    }
    $branchName = 'temp/' + $stamp.ToString('yyyyMMdd-HHmmss')
    # Такая ветка уже есть (две выгрузки в одну секунду) - с номером.
    for ($suffix = 2; (Get-GhHead -Gh $Setup.Gh -Branch $branchName).Sha -and $suffix -lt 20; $suffix++) {
        $branchName = 'temp/{0}-{1}' -f $stamp.ToString('yyyyMMdd-HHmmss'), $suffix
    }
    $lines = Get-GitChangeLines $Changes
    $sha = New-GitVerifiedCommit -Setup $Setup -Parent $Base -Changes $Changes -Message ("{0} от {1}" -f $subject, $stamp.ToString('dd.MM.yyyy HH:mm'))
    Set-GhBranch -Gh $Setup.Gh -Branch $branchName -Sha $sha -Create
    $body = New-Object System.Collections.Generic.List[string]
    $body.Add($intro)
    $body.Add('')
    $body.Add(("Основа снимка: {0}. Коммит для проверки: {1}." -f $Base, $sha))
    $body.Add('Перед слиянием проверь разницу и дождись успешных проверок CI для текущей версии PR. Если проверок нет, оставь PR открытым.')
    $body.Add('')
    foreach ($line in $lines) { $body.Add(('- ' + $line)) }
    $body.Add('')
    $body.Add('<details><summary>Файлы</summary>')
    $body.Add('')
    foreach ($change in @($Changes | Select-Object -First 200)) {
        $mark = '~'
        if ($change.Kind -eq 'add') { $mark = '+' } elseif ($change.Kind -eq 'delete') { $mark = '-' }
        $body.Add(('    {0} {1}' -f $mark, $change.Path))
    }
    if (@($Changes).Count -gt 200) { $body.Add(('    … и ещё {0}' -f (@($Changes).Count - 200))) }
    $body.Add('')
    $body.Add('</details>')
    $title = "{0} {1}" -f $titleSubject, $stamp.ToString('dd.MM.yyyy HH:mm')
    if ($Note) { $title += ' (' + $Note + ')' }
    try {
        $pull = New-GhPull -Gh $Setup.Gh -Head $branchName -Base $Setup.Branch -Title $title -Body ($body -join "`n")
    }
    catch {
        throw ("Снимок {0} в ветке {1}. Создание PR в {2} не подтверждено. Проверь открытые PR этой ветки на GitHub. Ошибка: {3}" -f $sha, $branchName, $Setup.Branch, $_.Exception.Message)
    }
    $State['commit'] = $sha
    $State['how'] = 'export'
    $State['pendingBranch'] = $branchName
    $State['pendingNumber'] = $pull.Number
    $State['pendingUrl'] = $pull.Url
    $State['pendingCommit'] = $sha
    $State['reviewCardBlob'] = if ($manifestChange.Count) { $manifestChange[0].Sha } else { '' }
    Clear-GitLoadedForChanges -State $State -Changes $Changes
    Save-GitState $Setup $State
    Write-Line ("Выгрузил: ветка {0}, коммит {1}, pull request #{2}: {3}" -f $branchName, (Get-GitShort $sha), $pull.Number, $pull.Url) 'Green'
    Write-Line ("Чтобы включить снимок в {0}, проверь изменения, дождись успешного CI и выбери Create a merge commit." -f $Setup.Branch)
    return [pscustomobject]@{ Branch = $branchName; Sha = $sha; Number = $pull.Number; Url = $pull.Url; Continued = $false }
}

function Get-GitComparisonBase {
    # Закрытый без слияния снимок не должен стать родителем новой выгрузки. Сверяем живую базу целиком
    # с общим предком и main. Если в закрытую ветку добавили чужой коммит, оставляем её на проверке.
    param($Setup, $State, [string]$Head, [ref]$OpenSnapshot)
    $known = [string]$State['commit']
    if (-not $known -or $known -cne $State['pendingCommit'] -or [int]$State['pendingNumber'] -le 0 -or $known -ceq $Head) { return $known }
    try { $pr = Get-GhPull $Setup.Gh ([int]$State['pendingNumber']) }
    catch { Write-RunLog ("git: статус PR #{0} не прочитан, сохраняю основу {1}: {2}" -f $State['pendingNumber'],$known,$_.Exception.Message); return $known }
    if ($pr.Merged -or $pr.Head -cne $known -or $pr.HeadRef -cne $State['pendingBranch'] -or $pr.BaseRef -cne $Setup.Branch) { return $known }
    if ($pr.State -eq 'open' -and $null -ne $OpenSnapshot) { $OpenSnapshot.Value = $known }
    if ($pr.State -eq 'closed') {
        $base = ''
        if (-not (Test-GhContains -Gh $Setup.Gh -Branch '' -Head $Head -Commit $known -MergeBase ([ref]$base)) -and $base) {
            Write-RunLog ("git: PR #{0} закрыт без слияния, сверяю базу с {1} и {2}" -f $pr.Number,$base,$Head)
            return $base
        }
    }
    return $known
}

function Read-GitRegistrationHistory {
    # Старый манифест служит источником сведений о регистрации. Запрос по пути не требует всего дерева.
    param($Gh, [string]$Commit, [string]$Path)
    $blob = Get-GhFileAtRevision $Gh $Commit $Path
    if (-not $blob) { return }
    $json = [Text.Encoding]::UTF8.GetString((Get-GhBlob $Gh $blob)).TrimStart([char]0xfeff).Trim()
    if ($json.StartsWith('[')) {
        try { return (ConvertFrom-Json -InputObject $json -ErrorAction Stop) }
        catch { Write-RunLog ("git: не удалось прочитать {0} в {1}: {2}" -f $Path,$Commit,$_.Exception.Message) }
    }
    else { Write-RunLog ("git: в {0} коммита {1} ожидался массив карточек" -f $Path,$Commit) }
}

function Restore-GitRegistrationVersions {
    # В старом state.json остались commit/ref/SHA, версия записи есть в локальном verdict.json.
    param($Setup, $State, $Snapshot, $HeadFiles, [string]$Head)
    $path = 'processings/manifest.json'
    $incomplete = @($State['loadedProcessings'].Keys | Where-Object { -not $State['loadedProcessings'][$_]['version'] })
    if (-not $incomplete.Count -or -not $Snapshot.Files.ContainsKey($path) -or -not $HeadFiles.ContainsKey($path) -or -not [IO.Directory]::Exists($Setup.RunsDir)) { return $false }
    $actual = Read-GitCardRows ([IO.File]::ReadAllBytes($Snapshot.Files[$path]))
    $main = Read-GitCardRows (Get-GhBlob $Setup.Gh $HeadFiles[$path])
    $wanted = @{}
    foreach ($folder in $incomplete) {
        $record = $State['loadedProcessings'][$folder]
        $ref = $record['ref']
        if (-not $ref -or -not $actual.Contains($ref) -or -not $main.Contains($ref) -or $record['commit'] -notmatch '^[0-9a-f]{40}$') { continue }
        $live = $actual[$ref]
        if ($live.folder -ceq $folder -and $live.fileHash -ceq ('sha256:' + $record['sha256']) -and
            (Get-GitCardValue $live 'version') -cne (Get-GitCardValue $main[$ref] 'version')) { $wanted[$folder] = $record }
    }
    if (-not $wanted.Count) { return $false }
    $commits = @{}
    $commits[$Head] = $main.Values
    $restored = $false
    foreach ($dir in @(Get-ChildItem -LiteralPath $Setup.RunsDir -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending)) {
        $file = Join-Path $dir.FullName 'verdict.json'
        if (-not [IO.File]::Exists($file)) { continue }
        try { $run = [IO.File]::ReadAllText($file).TrimStart([char]0xfeff) | ConvertFrom-Json -ErrorAction Stop }
        catch { continue }
        if ((Get-UiField $run 'runId' '') -cne $dir.Name -or (Get-UiField $run 'baseKey' '') -ine $Setup.BaseKey -or
            (Get-UiField $run 'kitDecision' '') -in @('rolledBack','rollbackFailed') -or
            @(Get-ChildItem -LiteralPath $dir.FullName -File -Filter 'rollback_*.log').Count) { continue }
        foreach ($proc in (Get-UiField $run 'kitProcessings' @())) {
            $folder = [string](Get-UiField $proc 'folder' '')
            if (-not $wanted.ContainsKey($folder) -or -not (Get-UiField $proc 'loaded' $false)) { continue }
            $record = $wanted[$folder]
            $ref = $record['ref']
            $commit = $record['commit']
            if ((Get-UiField $run 'kitSource' '') -cne ('git ' + $Setup.Repo + '@' + $commit) -or
                (Get-UiField $proc 'ref' '') -ine $ref -or (Get-UiField $proc 'loadedSha256' '') -ine $record['sha256'] -or -not (Get-UiField $proc 'newVersion' '')) { continue }
            if (-not $commits.ContainsKey($commit)) {
                $commits[$commit] = @(Read-GitRegistrationHistory $Setup.Gh $commit $path)
            }
            # Ссылка и папка должны указывать на одну строку. Чужие незаполненные ссылки в истории допустимы.
            $candidates = @($commits[$commit] | Where-Object {
                $ref -ieq (Get-UiField $_ 'ref' '') -or $folder -ieq (Get-UiField $_ 'folder' '')
            })
            if ($candidates.Count -ne 1) { continue }
            $original = $candidates[0]
            if ($ref -ine (Get-UiField $original 'ref' '') -or $folder -cne (Get-UiField $original 'folder' '') -or
                (Get-UiField $original 'version' $null) -isnot [string]) { continue }
            $record['version'] = [string]$proc.newVersion
            $record['gitVersion'] = [string]$original.version
            $record['gitCardJson'] = [string](ConvertTo-Json -InputObject $original -Compress -Depth 5)
            $wanted.Remove($folder)
            $restored = $true
            Write-RunLog ("git: восстановлена версия {0} из подтверждённой регистрации {1}" -f $folder,$dir.Name)
        }
        if (-not $wanted.Count) { break }
    }
    return $restored
}

function Test-GitRegisteredVersionSnapshot {
    # Снимок прошлого гейта мог перенести только version поверх прежнего хеша Git.
    param($Setup, $State, $Snapshot, [string]$Before, [string]$After)
    $previous = Read-GitCardRows (Get-GhBlob $Setup.Gh $Before)
    $published = Read-GitCardRows (Get-GhBlob $Setup.Gh $After)
    if ($previous.Count -ne $published.Count) { return $false }
    $live = Read-GitCardRows ([IO.File]::ReadAllBytes($Snapshot.Files['processings/manifest.json']))
    $verified = $false
    foreach ($ref in $published.Keys) {
        if (-not $previous.Contains($ref)) { return $false }
        $old = $previous[$ref]
        $row = $published[$ref]
        if (@($old.PSObject.Properties).Count -ne @($row.PSObject.Properties).Count) { return $false }
        foreach ($prop in $old.PSObject.Properties) {
            if (-not $row.PSObject.Properties[$prop.Name]) { return $false }
            if ($prop.Name -cne 'version' -and (Get-GitCardValue $old $prop.Name) -cne (Get-GitCardValue $row $prop.Name)) { return $false }
        }
        if ((Get-GitCardValue $old 'version') -ceq (Get-GitCardValue $row 'version')) { continue }
        if (-not $row.folder -or -not $live.Contains($ref)) { return $false }
        $record = $State['loadedProcessings'][[string]$row.folder]
        if (-not $record -or $record['ref'] -ine $ref -or $record['version'] -cne $row.version -or $record['gitVersion'] -cne $old.version -or
            $live[$ref].folder -cne $row.folder -or $live[$ref].fileHash -cne ('sha256:' + $record['sha256'])) { return $false }
        $verified = $true
    }
    return $verified
}

function Get-GitOpenCardSnapshotBase {
    # Старая версия могла открыть PR до установки исправления. Проверяем именно дерево этого PR:
    # все добавленные файлы из подтверждённого архива, каждый blob совпадает с выгрузкой базы,
    # в манифесте нет самостоятельных правок. Любое расхождение оставляет PR на проверке.
    param($Setup, $State, [string]$Pending, [string]$Head, $Snapshot, $PendingFiles, $HeadFiles)
    if (-not $Pending -or (-not $State['loadedProcessings'].Count -and -not $State['retiredCards'].Count -and -not (Get-Setting $cfg 'GitProcessingCardProofs' @()))) { return $null }
    $manifest = 'processings/manifest.json'
    if (-not $PendingFiles.ContainsKey($manifest) -or -not $Snapshot.Files.ContainsKey($manifest)) { return $null }
    $ancestor = ''
    if ((Test-GhContains -Gh $Setup.Gh -Branch '' -Head $Head -Commit $Pending -MergeBase ([ref]$ancestor)) -or -not $ancestor) { return $null }
    $prior = if ($ancestor -ceq $Head) { $HeadFiles } else { Get-GhFiles $Setup.Gh $ancestor }
    if (-not $prior.ContainsKey($manifest) -or $prior[$manifest] -ceq $PendingFiles[$manifest]) { return $null }
    foreach ($path in $prior.Keys) { if (-not $PendingFiles.ContainsKey($path)) { return $null } }
    $added = @{}
    foreach ($path in $PendingFiles.Keys) {
        if ($path -ceq $manifest -or $PendingFiles[$path] -ceq $prior[$path]) { continue }
        if ($prior.ContainsKey($path) -or $path -cnotmatch '^processings/[^/]+~[0-9a-fA-F]{8}/' -or -not $Snapshot.Files.ContainsKey($path)) { return $null }
        $file = $Snapshot.Files[$path]
        if ((Get-GitBlobSha ([IO.File]::ReadAllBytes($file))) -cne $PendingFiles[$path]) { return $null }
        $added[$path] = $file
    }
    if (-not $added.Count) {
        if (-not (Test-GitRegisteredVersionSnapshot $Setup $State $Snapshot $prior[$manifest] $PendingFiles[$manifest])) { return $null }
    }
    elseif (-not (Test-GitArchivedSnapshotManifest $Setup $State $added $prior $HeadFiles $PendingFiles[$manifest])) { return $null }
    $current = Get-GhPull $Setup.Gh ([int]$State['pendingNumber'])
    if ($current.State -ne 'open' -or $current.Head -cne $Pending -or $current.HeadRef -cne $State['pendingBranch'] -or $current.BaseRef -cne $Setup.Branch) { return $null }
    Write-RunLog ("git: в открытом PR #{0} подтверждён только прежний результат загрузки, сверяю temp с {1}" -f $State['pendingNumber'],$ancestor)
    return @{Commit=$ancestor; Files=$prior}
}

function Test-GitArchivedSnapshotManifest {
    param($Setup, $State, $added, $prior, $HeadFiles, [string]$ManifestBlob)
    $manifest = 'processings/manifest.json'
    $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($dir)
    try {
        $file = Join-Path $dir 'manifest.json'
        [IO.File]::WriteAllBytes($file, (Get-GhBlob $Setup.Gh $ManifestBlob))
        $added[$manifest] = $file
        $copy = @{Files=$added}
        $cards = Get-GitCardComparison $Setup $State $copy $prior $HeadFiles
        if ($copy.Files.Count -ne 1 -or (Select-GitCardChanges $cards @() $copy).Count) { return $null }
        # Прежний гейт писал полные строки. Пропавшие поля или незнакомые правки формата нельзя объявить служебными.
        $fields = @('ref','folder','objectName','title','kind','use','safeMode','deleted','targets','version','file','fileHash')
        $dates = @('fileUpdatedAt','fileDateSource','cardUpdatedAt','cardDateSource')
        foreach ($ref in $cards.Before.Keys) { if (-not $cards.Actual.Contains($ref)) { return $null } }
        foreach ($row in $cards.Actual.Values) {
            $old = $cards.Before[$row.ref]
            if ($old) {
                foreach ($property in $old.PSObject.Properties) {
                    if ($property.Name -notin $dates -and -not $row.PSObject.Properties[$property.Name]) { return $null }
                }
            }
            foreach ($property in $row.PSObject.Properties) {
                if ($property.Name -notin $fields -and $property.Name -notin $dates -and
                    (Get-GitCardValue $row $property.Name) -cne (Get-GitCardValue $old $property.Name)) { return $null }
            }
        }
        return $true
    }
    finally { [IO.Directory]::Delete($dir, $true) }
}

function Sync-GitStateActionDone {
    param($State, $Snapshot)
    if ($null -eq $State -or $null -eq $Snapshot -or -not $Snapshot.PSObject.Properties['ActionDoneOk'] -or -not $Snapshot.ActionDoneOk -or $null -eq $Snapshot.ActionDone) { return $false }
    if ($Snapshot.ActionDone.Count -eq 0) { return $false }
    $known = @($State['actionsDone'])
    $added = @($Snapshot.ActionDone.Keys | Where-Object { $_ -and $known -notcontains $_ })
    if ($added.Count -eq 0) { return $false }
    $State['actionsDone'] = @(@($known + $added) | Sort-Object -Unique)
    return $true
}

function Sync-GitLoadedFromRuns {
    # Восстанавливает квитанции loadedExtensions/loadedProcessings из последних прогонов runs/, если прогон
    # успел загрузить объекты (без отката), но state.json не обновился из-за остановки или обрыва.
    param($Setup, $State, $Snapshot, [hashtable]$HeadFiles, [string]$Head)
    if ($null -eq $Setup -or $null -eq $State -or $null -eq $Snapshot -or -not $Setup.RunsDir -or -not (Test-Path -LiteralPath $Setup.RunsDir -PathType Container)) { return $false }
    if (-not $State.Contains('loadedExtensions') -or $null -eq $State['loadedExtensions']) { $State['loadedExtensions'] = [hashtable]::new([StringComparer]::Ordinal) }
    if (-not $State.Contains('loadedProcessings') -or $null -eq $State['loadedProcessings']) { $State['loadedProcessings'] = [hashtable]::new([StringComparer]::Ordinal) }

    $extSnapshots = @{}
    if ($null -ne $Snapshot.PSObject.Properties['Extensions'] -and $null -ne $Snapshot.Extensions) {
        foreach ($extName in @($Snapshot.Extensions.Keys)) {
            $extEntry = $Snapshot.Extensions[$extName]
            if ($null -ne $extEntry -and $null -ne $extEntry.PSObject.Properties['Hash'] -and $extEntry.Hash) {
                $extSnapshots[[string]$extName] = [string]$extEntry.Hash
            }
        }
    }
    $procSnapshots = @{}
    if ($null -ne $Snapshot.PSObject.Properties['Processings'] -and $null -ne $Snapshot.PSObject.Properties['Folders']) {
        foreach ($pItem in @($Snapshot.Processings)) {
            $pRef = [string]$pItem.Ref
            if (-not $pRef -or -not $Snapshot.Folders.ContainsKey($pRef)) { continue }
            $pFolder = [string]$Snapshot.Folders[$pRef]
            $pHash = ([string]$pItem.Hash).Replace('-', '').ToLowerInvariant()
            if ($pFolder -and $pHash) { $procSnapshots[$pFolder] = @{ ref = $pRef; sha256 = $pHash } }
        }
    }
    if ($extSnapshots.Count -eq 0 -and $procSnapshots.Count -eq 0) { return $false }

    $changed = $false
    $commitTrees = @{}
    $gitCards = $null
    $resolvedExt = @{}
    $resolvedProc = @{}
    $repoPattern = '^git\s+' + [regex]::Escape([string]$Setup.Repo) + '@([0-9a-f]{40})$'
    $cleared = if ($State.Contains('loadedCleared') -and $null -ne $State['loadedCleared']) { $State['loadedCleared'] } else { $null }
    $clearedIsDict = ($null -ne $cleared -and ($cleared -is [System.Collections.IDictionary]))

    $runDirs = @(Get-ChildItem -LiteralPath $Setup.RunsDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending | Select-Object -First 20)
    foreach ($dir in $runDirs) {
        if (@(Get-ChildItem -LiteralPath $dir.FullName -Filter 'rollback_*.log' -File -ErrorAction SilentlyContinue).Count -gt 0) { continue }
        $verdictFile = Join-Path $dir.FullName 'verdict.json'
        $resumeFile = Join-Path $dir.FullName 'resume.json'
        $items = @()
        $processings = @()
        $checkedExtensions = $null
        $runCommit = ''
        $runUtc = [DateTime]::MinValue
        $verdictObj = $null
        $resumeObj = $null

        if (Test-Path -LiteralPath $verdictFile -PathType Leaf) {
            try { $verdictObj = [IO.File]::ReadAllText($verdictFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop }
            catch { $verdictObj = $null }
            if ($null -ne $verdictObj) {
                $vRun = [string](Get-UiField $verdictObj 'runId' '')
                if ($vRun -and $vRun -cne $dir.Name) { continue }
                $vBase = [string](Get-UiField $verdictObj 'baseKey' '')
                if ($vBase -and $Setup.BaseKey -and $vBase -ine $Setup.BaseKey) { continue }
                $decision = [string](Get-UiField $verdictObj 'kitDecision' '')
                if ($decision -eq 'rolledBack' -or $decision -eq 'rollbackFailed') { continue }
                $kSrc = [string](Get-UiField $verdictObj 'kitSource' '')
                if ($kSrc -cmatch $repoPattern) { $runCommit = $Matches[1] }
                $items = @((Get-UiField $verdictObj 'kitItems' @()) | Where-Object { $null -ne $_ })
                $processings = @((Get-UiField $verdictObj 'kitProcessings' @()) | Where-Object { $null -ne $_ })
                $cs = Get-UiField $verdictObj 'checkedState' $null
                if ($null -ne $cs -and [bool](Get-UiField $cs 'ok' $false)) { $checkedExtensions = Get-UiField $cs 'extensions' $null }
                $runUtc = [IO.File]::GetLastWriteTimeUtc($verdictFile)
            }
        }
        if ($null -eq $verdictObj -and (Test-Path -LiteralPath $resumeFile -PathType Leaf)) {
            try { $resumeObj = [IO.File]::ReadAllText($resumeFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop }
            catch { $resumeObj = $null }
            if ($null -ne $resumeObj) {
                $rRun = [string](Get-UiField $resumeObj 'runId' '')
                if ($rRun -and $rRun -cne $dir.Name) { continue }
                $rBase = [string](Get-UiField $resumeObj 'baseKey' '')
                if ($rBase -and $Setup.BaseKey -and $rBase -ine $Setup.BaseKey) { continue }
                $kSrc = [string](Get-UiField $resumeObj 'kitSource' '')
                if ($kSrc -cmatch $repoPattern) { $runCommit = $Matches[1] }
                $kit = Get-UiField $resumeObj 'kit' $null
                if ($null -ne $kit) {
                    $items = @((Get-UiField $kit 'items' @()) | Where-Object { $null -ne $_ })
                    $processings = @((Get-UiField $kit 'processings' @()) | Where-Object { $null -ne $_ })
                }
                $csFile = Join-Path $dir.FullName 'checked-state.json'
                if (Test-Path -LiteralPath $csFile -PathType Leaf) {
                    try {
                        $cs = [IO.File]::ReadAllText($csFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop
                        if ($null -ne $cs -and [bool](Get-UiField $cs 'ok' $false)) { $checkedExtensions = Get-UiField $cs 'extensions' $null }
                    }
                    catch { }
                }
                $runUtc = [IO.File]::GetLastWriteTimeUtc($resumeFile)
            }
        }
        if (-not $runCommit) { continue }

        foreach ($item in $items) {
            if (-not [bool](Get-UiField $item 'loaded' $false)) { continue }
            $name = [string](Get-UiField $item 'name' '')
            if (-not $name -or $resolvedExt.Contains($name) -or -not $extSnapshots.Contains($name)) { continue }
            $extHash = [string](Get-UiField $item 'loadedHash' '')
            if (-not $extHash -and $null -ne $checkedExtensions) {
                $extEntry = Get-UiField $checkedExtensions $name $null
                if ($null -ne $extEntry) { $extHash = [string](Get-UiField $extEntry 'hash' '') }
            }
            if (-not $extHash -or $extHash -cne $extSnapshots[$name]) { continue }
            $resolvedExt[$name] = $true
            $existing = if ($State['loadedExtensions'].Contains($name)) { $State['loadedExtensions'][$name] } else { $null }
            if ($null -ne $existing -and ($existing -is [System.Collections.IDictionary]) -and [string]$existing['hash'] -ceq $extHash -and [string]$existing['commit'] -ceq $runCommit) { continue }
            if ($clearedIsDict -and $cleared.Contains('ext:' + $name)) {
                $clrTime = Get-GitUtcTime ([string]$cleared['ext:' + $name])
                if ($clrTime -gt $runUtc) { continue }
            }
            if (-not $commitTrees.Contains($runCommit)) {
                if ($runCommit -ceq $Head) { $commitTrees[$runCommit] = $HeadFiles }
                else {
                    try { $commitTrees[$runCommit] = Get-GhFiles -Gh $Setup.Gh -Commit $runCommit }
                    catch { $commitTrees[$runCommit] = $null }
                }
            }
            $treeFiles = $commitTrees[$runCommit]
            if ($null -eq $treeFiles) { continue }
            $extPrefix = 'extensions/' + $name + '/'
            $sourcePrint = Get-GitFolderPrint $treeFiles $extPrefix
            if (-not $sourcePrint) { continue }
            $extRec = @{ commit = $runCommit; sourcePrint = $sourcePrint; hash = $extHash; updatedUtc = [DateTime]::UtcNow.ToString('o') }
            $State['loadedExtensions'][$name] = $extRec
            if ($clearedIsDict) { [void]$cleared.Remove('ext:' + $name) }
            $changed = $true
            Write-RunLog ("git: восстановлена квитанция расширения {0} из прогона {1} (коммит {2})" -f $name, $dir.Name, (Get-GitShort $runCommit))
        }

        foreach ($proc in $processings) {
            if (-not [bool](Get-UiField $proc 'loaded' $false)) { continue }
            $folder = [string](Get-UiField $proc 'folder' '')
            if (-not $folder) { $folder = [string](Get-UiField $proc 'name' '') }
            if (-not $folder -or $resolvedProc.Contains($folder) -or -not $procSnapshots.Contains($folder)) { continue }
            $sha = ([string](Get-UiField $proc 'loadedSha256' '')).ToLowerInvariant()
            $cardJson = [string](Get-UiField $proc 'registeredCard' '')
            if ($sha -notmatch '^[0-9a-f]{64}$' -and $cardJson) {
                try {
                    $cardObj = ConvertFrom-Json -InputObject $cardJson
                    $fh = [string](Get-UiField $cardObj 'fileHash' '')
                    if ($fh -cmatch '^sha256:([0-9a-fA-F]{64})$') { $sha = $Matches[1].ToLowerInvariant() }
                }
                catch { }
            }
            if ($sha -notmatch '^[0-9a-f]{64}$') { continue }
            $curProc = $procSnapshots[$folder]
            $ref = [string](Get-UiField $proc 'ref' '')
            if (-not $ref) { $ref = [string]$curProc.ref }
            if ($curProc.sha256 -cne $sha -or ($ref -and $curProc.ref -cne $ref)) { continue }
            $resolvedProc[$folder] = $true
            $existing = if ($State['loadedProcessings'].Contains($folder)) { $State['loadedProcessings'][$folder] } else { $null }
            if ($null -ne $existing -and ($existing -is [System.Collections.IDictionary]) -and [string]$existing['sha256'] -ceq $sha -and [string]$existing['commit'] -ceq $runCommit) { continue }
            if ($clearedIsDict -and $cleared.Contains('proc:' + $folder)) {
                $clrTime = Get-GitUtcTime ([string]$cleared['proc:' + $folder])
                if ($clrTime -gt $runUtc) { continue }
            }
            if (-not $commitTrees.Contains($runCommit)) {
                if ($runCommit -ceq $Head) { $commitTrees[$runCommit] = $HeadFiles }
                else {
                    try { $commitTrees[$runCommit] = Get-GhFiles -Gh $Setup.Gh -Commit $runCommit }
                    catch { $commitTrees[$runCommit] = $null }
                }
            }
            $treeFiles = $commitTrees[$runCommit]
            if ($null -eq $treeFiles) { continue }
            $prefix = 'processings/' + $folder + '/'
            $sourcePrint = Get-GitFolderPrint $treeFiles $prefix -DumpOnly
            if (-not $sourcePrint -and -not $treeFiles.Contains('binaries/' + $folder + '/' + [string](Get-UiField $proc 'fileName' ''))) { continue }
            $rec = @{ commit = $runCommit; ref = $ref; sha256 = $sha; sourcePrint = $sourcePrint; version = [string](Get-UiField $proc 'newVersion' '') }
            if ($cardJson) {
                try {
                    $row = ConvertFrom-Json -InputObject $cardJson
                    if ($row.ref -eq $ref -and $row.fileHash -ceq ('sha256:' + $sha)) {
                        $row.folder = $folder
                        $rec['version'] = [string]$row.version
                        $rec['card'] = Get-GitCardFingerprint $row
                        $rec['cardJson'] = [string](ConvertTo-Json -InputObject $row -Compress -Depth 5)
                    }
                }
                catch { }
            }
            if (($rec['cardJson'] -or $rec['version']) -and $HeadFiles.Contains('processings/manifest.json')) {
                if ($null -eq $gitCards) {
                    try { $gitCards = Read-GitCardRows (Get-GhBlob $Setup.Gh $HeadFiles['processings/manifest.json']) }
                    catch { $gitCards = $null }
                }
                if ($null -ne $gitCards -and $gitCards.Contains($ref)) {
                    $rec['gitCardJson'] = [string](ConvertTo-Json -InputObject $gitCards[$ref] -Compress -Depth 5)
                    $rec['gitVersion'] = [string](Get-UiField $gitCards[$ref] 'version' '')
                }
            }
            $rec['updatedUtc'] = [DateTime]::UtcNow.ToString('o')
            $State['loadedProcessings'][$folder] = $rec
            if ($clearedIsDict) { [void]$cleared.Remove('proc:' + $folder) }
            $changed = $true
            Write-RunLog ("git: восстановлена квитанция обработки {0} из прогона {1} (коммит {2})" -f $folder, $dir.Name, (Get-GitShort $runCommit))
        }
    }
    return $changed
}

function Invoke-GitExport {
    # Первая и последующие выгрузки идут одним путём: снимок в новой ветке и PR.
    param($Setup, $State)
    $head = Get-GhHead -Gh $Setup.Gh -Branch $Setup.Branch
    if (-not $head.Sha) { throw ("В {0} нет ветки {1} для PR. Создай её с начальным коммитом, настрой проверки PR и повтори выгрузку." -f $Setup.Repo, $Setup.Branch) }
    $openSnapshot = ''
    $base = Get-GitComparisonBase $Setup $State $head.Sha ([ref]$openSnapshot)
    if (-not $base) { $base = $head.Sha }
    $baseFiles = Get-GhFiles -Gh $Setup.Gh -Commit $base
    $headFiles = $baseFiles
    if ($base -ne $head.Sha) { $headFiles = Get-GhFiles -Gh $Setup.Gh -Commit $head.Sha }
    $tracked = Get-GitFolders $baseFiles
    $bootstrap = (@($tracked.Extensions).Count -eq 0) -and -not $tracked.HasProcessings
    if ($bootstrap) {
        $tracked = Select-GitTracked $Setup
        if ($null -eq $tracked) { Write-Line 'Отмена: ничего не выгружал.'; $script:DeployBranchOutcome = 'cancelled'; return }
    }
    $processingsText = 'нет'
    if ($tracked.HasProcessings) { $processingsText = 'все из справочника' }
    Write-Line ("Выгружаю из {0} в файлы: расширения {1}; обработки {2}" -f $script:TempBase, (Get-NonEmpty (@($tracked.Extensions) -join ', ') 'нет'), $processingsText) 'Cyan'
    Initialize-GitBinaryShas -Setup $Setup -FileSets @($baseFiles, $headFiles)
    # ** Хлебников С.Ю. 20261123 Перед выгрузкой temp в git спросить о завершении занятого конфигуратора.
    # Иначе первая /DumpConfigToFiles падает, и приёмка поставки прерывается, не предложив оператору выбор.
    if (@($tracked.Extensions).Count -gt 0 -or $tracked.HasProcessings) {
        $exportLink = Connect-ClusterAgent
        $exportSessions = @(Get-BaseSessions $exportLink $script:TempBase)
        if (@($exportSessions | Where-Object { $_.IsError }).Count -gt 0) {
            throw ("Не удалось проверить сеансы конфигуратора {0}; выгрузка не начата" -f $script:TempBase)
        }
        if (@($exportSessions | Where-Object { $_.IsDesigner }).Count -gt 0) {
            if (-not (Resolve-DesignerBusy -BaseName $script:TempBase -Title 'Выгрузить temp в git')) {
                throw ("Конфигуратор {0} занят; выгрузка не начата" -f $script:TempBase)
            }
        }
    }
    # ** Хлебников С.Ю. 20261123 конец
    $wantActionDone = $tracked.HasProcessings -and [bool](Get-Setting $cfg 'ActionsRegister' '')
    $snapshot = Get-TempSnapshot -Setup $Setup -Extensions $tracked.Extensions -WithProcessings:$tracked.HasProcessings -WithActionDone:$wantActionDone
    foreach ($item in $snapshot.Missing) { Write-Line ("  в {0} нет: {1} - в git остаётся как есть" -f $script:TempBase, $item) 'Yellow' }
    $exportStateChanged = $false
    if (Sync-GitStateActionDone -State $State -Snapshot $snapshot) { $exportStateChanged = $true }
    if (Sync-GitLoadedFromRuns -Setup $Setup -State $State -Snapshot $snapshot -HeadFiles $headFiles -Head $head.Sha) { $exportStateChanged = $true }
    if (Restore-GitRegistrationVersions $Setup $State $snapshot $headFiles $head.Sha) { $exportStateChanged = $true }
    if ($exportStateChanged) { Save-GitState $Setup $State }
    $reviewed = Get-GitOpenCardSnapshotBase $Setup $State $openSnapshot $head.Sha $snapshot $baseFiles $headFiles
    if ($reviewed) { $base = $reviewed.Commit; $baseFiles = $reviewed.Files }
    $cards = Get-GitCardComparison $Setup $State $snapshot $baseFiles $headFiles
    $comparison = Get-GitSnapshotComparison $Setup $snapshot.Files $baseFiles $headFiles $base $head.Sha $State $snapshot
    $changes = Compare-GitSnapshot -Local $snapshot.Files -Remote $comparison.Known -Prefixes $snapshot.Prefixes -Ignore (Get-GitSkippedPaths $snapshot $baseFiles) -LocalShas $comparison.LocalShas
    $manifest = 'processings/manifest.json'
    $publishedFolders = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($folder in $comparison.PublishedProcessings.Keys) { $publishedFolders[$folder] = $comparison.PublishedProcessings[$folder] }
    if ($base -ne $head.Sha -or $comparison.PublishedVersion) {
        $sameFolders = @{}
        $keptChanges = New-Object System.Collections.Generic.List[object]
        foreach ($ch in $changes) {
            if ($ch.Path -cne $manifest -and (Test-GitSameAsHead $ch $comparison.Head)) {
                if ($ch.Path -cmatch '^processings/([^/]+)/') { $sameFolders[$Matches[1]] = $true }
                continue
            }
            $keptChanges.Add($ch)
        }
        $changes = @($keptChanges.ToArray())
        if ($sameFolders.Count -gt 0) {
            $remainingFolders = @{}
            foreach ($ch in $changes) {
                if ($ch.Path -cne $manifest -and $ch.Path -cmatch '^processings/([^/]+)/') { $remainingFolders[$Matches[1]] = $true }
            }
            foreach ($f in $sameFolders.Keys) {
                if (-not $remainingFolders.ContainsKey($f)) { $publishedFolders[$f] = $head.Sha }
            }
        }
    }
    $changes = Select-GitCardChanges $cards $changes $snapshot -PublishedProcessings $publishedFolders -Setup $Setup
    if ($changes.Count -eq 0) {
        if ($comparison.PublishedVersion) { Write-Line ("Версия из базы уже есть в истории {0}: выгружать нечего." -f $Setup.Branch) 'Green' }
        elseif ($base -ne $head.Sha) { Write-Line ("В {0} нет новых правок: выгружать нечего." -f $script:TempBase) 'Green' }
        else { Write-Line ("{0} совпадает с git (коммит {1}): выгружать нечего." -f $script:TempBase, (Get-GitShort $base)) 'Green' }
        if (-not [string]$State['commit'] -and $base) { $State['commit'] = $base; $State['how'] = 'export'; Save-GitState $Setup $State }
        $script:DeployBranchOutcome = 'unchanged'
        return
    }
    if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ((Get-GitFileLines $changes -Limit ([int]::MaxValue)) -join "`n") }
    foreach ($line in (Get-GitChangeLines $changes)) { Write-Line ('  ' + $line) }
    foreach ($mc in @($changes | Where-Object { $_.Path -ceq 'processings/manifest.json' -and $_.PSObject.Properties['CardNotes'] -and @($_.CardNotes).Count -gt 0 })) {
        Write-Line ('    карточки: ' + ((@($mc.CardNotes) | Select-Object -First 8) -join '; ')) 'DarkGray'
    }
    if ($bootstrap) {
        $repoFiles = [ordered]@{ 'README.md' = (Get-GitReadme); '.gitattributes' = "* -text`n" }
        foreach ($path in $repoFiles.Keys) {
            if ($baseFiles.ContainsKey($path)) { continue }
            $file = Join-Path $Setup.Root $path
            [System.IO.File]::WriteAllText($file, $repoFiles[$path], (New-Object System.Text.UTF8Encoding($false)))
            $changes += [pscustomobject]@{ Path = $path; Kind = 'add'; File = $file; Sha = (Get-GitBlobSha ([System.IO.File]::ReadAllBytes($file))) }
        }
    }
    $question = "Выгрузить правки {0} веткой temp/<время> и открыть pull request в {1}?" -f $script:TempBase, $Setup.Branch
    if ($changes.Count -eq 1 -and $changes[0].Path -eq 'processings/manifest.json') {
        Write-Line 'Исходники совпадают. Изменились сведения о карточках внешних обработок.' 'Green'
        $question = "Выгрузить снимок карточек веткой temp/<время> и открыть pull request в {0}?" -f $Setup.Branch
    }
    $answer = Confirm-Ui -Question $question -Yes 'Выгрузить' -No 'Отмена'
    if (-not $answer) { Write-Line 'Отмена: ничего не выгружал.'; $script:DeployBranchOutcome = 'cancelled'; return }
    $null = New-GitTempBranch -Setup $Setup -State $State -Base $base -Changes $changes
    $script:DeployBranchOutcome = 'pull-request'
}

function Get-GitFileSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (-join @($sha.ComputeHash([System.IO.File]::ReadAllBytes($Path)) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
}

function Get-GitTextSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (-join @($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
}

function Write-GitKitTarget {
    # <файл или папка комплекта>.gate.json: в какой элемент справочника писать (ref) и какой sha256 у файла ждать.
    # Его читает run.ps1 (New-KitProcessing): запись - режимом regepf с ref=, файл с другим хешем не ставится.
    param([string]$Path, [string]$Ref, [string]$Folder, [string]$Sha256)
    $record = [ordered]@{ ref = $Ref; folder = $Folder; sha256 = $Sha256 }
    [System.IO.File]::WriteAllText(($Path.TrimEnd('\', '/') + '.gate.json'), (ConvertTo-Json -InputObject $record), (New-Object System.Text.UTF8Encoding($false)))
}

function Get-GitFolderPrint {
    # Отпечаток папки: её файлы и хеши одной строкой - сравнить папку в main с тем, что в temp.
    param([hashtable]$Shas, [string]$Prefix, [switch]$DumpOnly)
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($k in $Shas.Keys) {
        $s = [string]$k
        if ($s.StartsWith($Prefix, [System.StringComparison]::Ordinal) -and (-not $DumpOnly -or (Test-GitProcessingDumpPath $s))) { $keys.Add($s) }
    }
    if ($keys.Count -eq 0) { return '' }
    $keys.Sort([System.StringComparer]::OrdinalIgnoreCase)
    $sb = New-Object System.Text.StringBuilder ($keys.Count * 64)
    for ($i = 0; $i -lt $keys.Count; $i++) {
        if ($i -gt 0) { [void]$sb.Append("`n") }
        $k = $keys[$i]
        [void]$sb.Append($k).Append('=').Append([string]$Shas[$k])
    }
    return $sb.ToString()
}

function Get-GitFolderPrintMap {
    # За один проход строит отпечатки для всех папок extensions/<имя>/ и processings/<имя>/.
    param([hashtable]$Shas, [switch]$DumpOnly)
    $groups = @{}
    foreach ($k in $Shas.Keys) {
        $s = [string]$k
        $first = $s.IndexOf('/')
        if ($first -le 0) { continue }
        $top = $s.Substring(0, $first)
        if ($top -cne 'extensions' -and $top -cne 'processings') { continue }
        $second = $s.IndexOf('/', $first + 1)
        if ($second -le $first + 1) { continue }
        if ($DumpOnly -and $top -ceq 'processings' -and -not (Test-GitProcessingDumpPath $s)) { continue }
        $prefix = $s.Substring(0, $second + 1)
        $list = $groups[$prefix]
        if ($null -eq $list) {
            $list = New-Object System.Collections.Generic.List[string]
            $groups[$prefix] = $list
        }
        $list.Add($s)
    }
    $result = @{}
    foreach ($prefix in $groups.Keys) {
        $list = $groups[$prefix]
        $list.Sort([System.StringComparer]::OrdinalIgnoreCase)
        $sb = New-Object System.Text.StringBuilder ($list.Count * 64)
        for ($i = 0; $i -lt $list.Count; $i++) {
            if ($i -gt 0) { [void]$sb.Append("`n") }
            $key = $list[$i]
            [void]$sb.Append($key).Append('=').Append([string]$Shas[$key])
        }
        $result[$prefix] = $sb.ToString()
    }
    return $result
}

function Save-GitImportResult {
    # Чем кончилась загрузка - для ночного прогона (nightly.ps1) и приёмки поставок (delivery.ps1): был ли прогон
    # гейта, какой, что сказать. Outcome - коротко для программ: drift (правки temp ушли в PR), pending (PR с
    # правками temp не слит), moved (main не тот коммит, что просили), same (temp уже на main), ran (прогон был),
    # loaded (temp теперь на main), partial (загрузилось не всё), rolledback, noverdict, nostart, cancel.
    param($Setup, [bool]$Ran, [string]$Run, [int]$Code, [string]$Note, [string]$Outcome = '', [string]$Commit = '')
    $record = [ordered]@{ time = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); ran = $Ran; run = $Run; code = $Code; note = $Note; outcome = $Outcome; commit = $Commit }
    $script:GitImportLast = [pscustomobject]$record
    [System.IO.File]::WriteAllText((Join-Path $Setup.Root 'last-import.json'), (ConvertTo-Json -InputObject $record), $Utf8Bom)
}

function Remove-GitXmlDumpNode {
    param([System.Xml.XmlNode]$Node)
    $parent = $Node.ParentNode
    $indent = $Node.PreviousSibling
    if ($null -ne $indent -and $indent.NodeType -eq 'Whitespace') { $null = $parent.RemoveChild($indent) }
    $null = $parent.RemoveChild($Node)
}

function Get-GitDumpComparisonText {
    # Меняем только служебные узлы выгрузки. Пробелы в значениях, комментарии, порядок команд и реквизитов сохраняются.
    param([byte[]]$Bytes, [string]$Kind, [bool]$FromDump)
    if ($Kind -eq 'bsl') {
        # Однобайтовое отображение сохраняет все байты, кроме CRLF и ведущего UTF-8 BOM, включая пробелы и отступы.
        $bslText = [Text.Encoding]::GetEncoding(28591).GetString($Bytes)
        if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
            $bslText = $bslText.Substring(3)
        }
        return $bslText.Replace("`r`n", "`n")
    }
    if ($Kind -eq 'help') {
        $htmlText = [Text.Encoding]::UTF8.GetString($Bytes).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
        $blockTags = '(?:!doctype|/?(?:html|head|meta|link|title|style|script|body|ul|ol|li|dl|dt|dd|h[1-6]|p|div|table|thead|tbody|tfoot|tr|th|td|colgroup|col|hr|blockquote|section|article|header|footer))'
        $parts = [regex]::Split($htmlText, '(?is)(<pre\b[^>]*>.*?</pre>|<textarea\b[^>]*>.*?</textarea>)')
        for ($i = 0; $i -lt $parts.Count; $i++) {
            if ($parts[$i] -match '(?is)^<(?:pre|textarea)\b') { continue }
            $seg = [regex]::Replace($parts[$i], ('(?i)(<' + $blockTags + '\b[^>]*>)\s+(?=<)'), '$1')
            $parts[$i] = [regex]::Replace($seg, ('(?i)(>)\s+(?=<' + $blockTags + '\b[^>]*>)'), '$1')
        }
        return ($parts -join '').Trim()
    }
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.XmlResolver = $null
    $stream = [System.IO.MemoryStream]::new($Bytes, $false)
    $reader = [System.Xml.XmlReader]::Create($stream) # DTD запрещён по умолчанию.
    try { $xml.Load($reader) }
    catch [System.Xml.XmlException] { return $null }
    finally { $reader.Dispose(); $stream.Dispose() }
    $ns = [System.Xml.XmlNamespaceManager]::new($xml.NameTable)
    $ns.AddNamespace('f', 'http://v8.1c.ru/8.3/xcf/logform')
    $ns.AddNamespace('m', 'http://v8.1c.ru/8.3/MDClasses')
    $ns.AddNamespace('v', 'http://v8.1c.ru/8.1/data/core')
    $ns.AddNamespace('r', 'http://v8.1c.ru/8.3/xcf/readable')
    $ns.AddNamespace('xsi', 'http://www.w3.org/2001/XMLSchema-instance')
    if ($Kind -eq 'schema') {
        $ns.AddNamespace('dcs', 'http://v8.1c.ru/8.1/data-composition-system/schema')
        $ns.AddNamespace('dcsset', 'http://v8.1c.ru/8.1/data-composition-system/settings')
        $ns.AddNamespace('dcscor', 'http://v8.1c.ru/8.1/data-composition-system/core')
        if (-not $xml.SelectSingleNode('/dcs:DataCompositionSchema', $ns)) { return $null }
        # Конфигуратор дописывает пространства имён оформления даже в вариантах, которые их не используют.
        $styleNamespaces = @{
            style = 'http://v8.1c.ru/8.1/data/ui/style'
            sys = 'http://v8.1c.ru/8.1/data/ui/fonts/system'
            web = 'http://v8.1c.ru/8.1/data/ui/colors/web'
            win = 'http://v8.1c.ru/8.1/data/ui/colors/windows'
        }
        foreach ($settings in $xml.SelectNodes('/dcs:DataCompositionSchema/dcs:settingsVariant/dcsset:settings', $ns)) {
            foreach ($attr in @($settings.Attributes)) {
                if ($attr.Prefix -cne 'xmlns' -or $styleNamespaces[$attr.LocalName] -cne $attr.Value) { continue }
                if (-not $settings.OuterXml.Contains($attr.LocalName + ':')) { $null = $settings.RemoveAttributeNode($attr) }
            }
        }
        # Конфигуратор 8.3.27 выгружает calculatedField перед totalField и переносит dataParameters после filter.
        $dcsRoot = $xml.SelectSingleNode('/dcs:DataCompositionSchema', $ns)
        if ($null -ne $dcsRoot) {
            $calcNodes = @($dcsRoot.SelectNodes('dcs:calculatedField', $ns))
            $totalNodes = @($dcsRoot.SelectNodes('dcs:totalField', $ns))
            if ($calcNodes.Count -gt 0 -and $totalNodes.Count -gt 0) {
                $anchor = $calcNodes[$calcNodes.Count - 1]
                foreach ($tf in $totalNodes) {
                    $indent = $tf.PreviousSibling
                    if ($null -ne $indent -and $indent.NodeType -eq 'Whitespace') { $null = $dcsRoot.RemoveChild($indent) }
                    $null = $dcsRoot.RemoveChild($tf)
                    $null = $dcsRoot.InsertAfter($tf, $anchor)
                    $anchor = $tf
                }
            }
        }
        foreach ($settingsOwner in @($xml.SelectNodes('//dcsset:settings[dcsset:filter and dcsset:dataParameters] | //dcsset:item[dcsset:filter and dcsset:dataParameters]', $ns))) {
            $filterNode = $settingsOwner.SelectSingleNode('dcsset:filter', $ns)
            $dpNodes = @($settingsOwner.SelectNodes('dcsset:dataParameters', $ns))
            if ($null -ne $filterNode -and $dpNodes.Count -gt 0) {
                $anchor = $filterNode
                foreach ($dp in $dpNodes) {
                    $indent = $dp.PreviousSibling
                    if ($null -ne $indent -and $indent.NodeType -eq 'Whitespace') { $null = $settingsOwner.RemoveChild($indent) }
                    $null = $settingsOwner.RemoveChild($dp)
                    $null = $settingsOwner.InsertAfter($dp, $anchor)
                    $anchor = $dp
                }
            }
        }
        # Конфигуратор 8.3.27 при выгрузке СКД опускает viewMode=QuickAccess у любых элементов с userSettingID
        # (отборов, параметров данных и т.д.), а простой непустой ValueListType разворачивает в dcsset:right.
        foreach ($usItem in @($xml.SelectNodes('//*[dcsset:userSettingID[normalize-space()]]', $ns))) {
            foreach ($vm in @($usItem.SelectNodes("dcsset:viewMode[not(@* | *) and text()='QuickAccess']", $ns))) {
                Remove-GitXmlDumpNode $vm
            }
        }
        $xsiNs = 'http://www.w3.org/2001/XMLSchema-instance'
        $dcssetNs = 'http://v8.1c.ru/8.1/data-composition-system/settings'
        $vNs = 'http://v8.1c.ru/8.1/data/core'
        $resolveXsiType = {
            param([System.Xml.XmlElement]$Elem)
            $rawType = $Elem.GetAttribute('type', $xsiNs)
            if (-not $rawType) { return $null }
            if ($rawType -cmatch '^([A-Za-z_][A-Za-z0-9_.-]*):(.+)$') {
                $tUri = $Elem.GetNamespaceOfPrefix($Matches[1])
                if (-not $tUri) { return $null }
                return [pscustomobject]@{ Uri = $tUri; Local = $Matches[2] }
            }
            return [pscustomobject]@{ Uri = $Elem.GetNamespaceOfPrefix(''); Local = $rawType }
        }
        foreach ($filterItem in @($xml.SelectNodes('//dcsset:item', $ns))) {
            $itemType = & $resolveXsiType $filterItem
            if ($null -eq $itemType -or $itemType.Uri -cne $dcssetNs -or $itemType.Local -cne 'FilterItemComparison') { continue }
            foreach ($rightNode in @($filterItem.SelectNodes('dcsset:right', $ns))) {
                $rType = & $resolveXsiType $rightNode
                if ($null -eq $rType -or $rType.Uri -cne $vNs -or $rType.Local -cne 'ValueListType') { continue }
                $canFlatten = $true
                $itemValues = New-Object System.Collections.Generic.List[System.Xml.XmlElement]
                foreach ($rc in @($rightNode.ChildNodes)) {
                    if ($rc.NodeType -eq 'Whitespace') { continue }
                    if ($rc.NodeType -ne 'Element' -or $rc.NamespaceURI -cne $vNs) { $canFlatten = $false; break }
                    if ($rc.LocalName -ceq 'valueType') {
                        if ($rc.HasAttributes -or $rc.SelectNodes('* | comment() | processing-instruction() | text()[normalize-space()]').Count -gt 0) {
                            $canFlatten = $false; break
                        }
                    }
                    elseif ($rc.LocalName -ceq 'lastId') {
                        if ($rc.SelectNodes('* | comment() | processing-instruction()').Count -gt 0) {
                            $canFlatten = $false; break
                        }
                    }
                    elseif ($rc.LocalName -ceq 'item') {
                        if ($rc.HasAttributes) { $canFlatten = $false; break }
                        $itemElems = New-Object System.Collections.Generic.List[System.Xml.XmlElement]
                        foreach ($ic in @($rc.ChildNodes)) {
                            if ($ic.NodeType -eq 'Whitespace') { continue }
                            if ($ic.NodeType -eq 'Element') { $itemElems.Add($ic) }
                            else { $canFlatten = $false; break }
                        }
                        if (-not $canFlatten -or $itemElems.Count -ne 1 -or $itemElems[0].NamespaceURI -cne $vNs -or $itemElems[0].LocalName -cne 'value') {
                            $canFlatten = $false; break
                        }
                        $itemValues.Add($itemElems[0])
                    }
                    else { $canFlatten = $false; break }
                }
                if (-not $canFlatten -or $itemValues.Count -lt 1) { continue }
                foreach ($valEl in $itemValues) {
                    $newRight = $xml.CreateElement($rightNode.Prefix, 'right', $rightNode.NamespaceURI)
                    foreach ($vAttr in @($valEl.Attributes)) {
                        $null = $newRight.Attributes.Append([System.Xml.XmlAttribute]$vAttr.CloneNode($true))
                    }
                    foreach ($vChild in @($valEl.ChildNodes)) {
                        $null = $newRight.AppendChild($vChild.CloneNode($true))
                    }
                    $null = $filterItem.InsertBefore($newRight, $rightNode)
                }
                Remove-GitXmlDumpNode $rightNode
            }
        }
        # ** Хлебников С.Ю. 20261207 конец
    }
    elseif ($Kind -eq 'xml') {
        if ($xml.LastChild.NodeType -eq 'Whitespace') { $null = $xml.RemoveChild($xml.LastChild) }
        return $xml.OuterXml.Replace("`r`n", "`n")
    }
    elseif ($Kind -eq 'rights') {
        $ns.AddNamespace('ro', 'http://v8.1c.ru/8.2/roles')
        if (-not $xml.SelectSingleNode('/ro:Rights', $ns)) { return $null }
        $decl = $xml.FirstChild
        if ($null -ne $decl -and $decl.NodeType -eq 'XmlDeclaration' -and $decl.Encoding -ieq 'utf-8') { $decl.Encoding = '' }
        foreach ($child in @($xml.ChildNodes)) {
            if ($child.NodeType -eq 'Whitespace') { $null = $xml.RemoveChild($child) }
        }
        # Конфигуратор выгружает блоки object, right и restrictionTemplate в собственном порядке.
        # Перестановка по уникальным именам не меняет права; состав, значения, флаги и тексты RLS сверяются.
        $objects = $xml.SelectNodes('/ro:Rights/ro:object', $ns)
        $byObject = [Collections.Generic.SortedDictionary[string,System.Xml.XmlNode]]::new([StringComparer]::Ordinal)
        foreach ($obj in $objects) {
            $nameNodes = $obj.SelectNodes('ro:name', $ns)
            if ($nameNodes.Count -ne 1 -or $nameNodes[0].HasAttributes -or $nameNodes[0].ChildNodes.Count -ne 1 -or $nameNodes[0].FirstChild.NodeType -ne 'Text') { return $null }
            $objName = $nameNodes[0].InnerText
            if (-not $objName -or $byObject.ContainsKey($objName)) { return $null }
            $objCopy = $obj.CloneNode($true)
            $rights = $objCopy.SelectNodes('ro:right', $ns)
            if ($rights.Count -gt 0) {
                $byRight = [Collections.Generic.SortedDictionary[string,System.Xml.XmlNode]]::new([StringComparer]::Ordinal)
                foreach ($right in $rights) {
                    $rNameNodes = $right.SelectNodes('ro:name', $ns)
                    if ($rNameNodes.Count -ne 1 -or $rNameNodes[0].HasAttributes -or $rNameNodes[0].ChildNodes.Count -ne 1 -or $rNameNodes[0].FirstChild.NodeType -ne 'Text') { return $null }
                    $rName = $rNameNodes[0].InnerText
                    if (-not $rName -or $byRight.ContainsKey($rName)) { return $null }
                    $byRight.Add($rName, $right.CloneNode($true))
                }
                if ($rights.Count -gt 1) {
                    $ri = 0
                    foreach ($sortedRight in $byRight.Values) {
                        $null = $objCopy.ReplaceChild($sortedRight, $rights[$ri++])
                    }
                }
            }
            $byObject.Add($objName, $objCopy)
        }
        $oi = 0
        foreach ($sortedObj in $byObject.Values) {
            $null = $objects[$oi].ParentNode.ReplaceChild($sortedObj, $objects[$oi])
            $oi++
        }
        $templates = $xml.SelectNodes('/ro:Rights/ro:restrictionTemplate', $ns)
        if ($templates.Count -gt 0) {
            $byTemplate = [Collections.Generic.SortedDictionary[string,System.Xml.XmlNode]]::new([StringComparer]::Ordinal)
            foreach ($tmpl in $templates) {
                $tNameNodes = $tmpl.SelectNodes('ro:name', $ns)
                if ($tNameNodes.Count -ne 1 -or $tNameNodes[0].HasAttributes -or $tNameNodes[0].ChildNodes.Count -ne 1 -or $tNameNodes[0].FirstChild.NodeType -ne 'Text') { return $null }
                $tName = $tNameNodes[0].InnerText
                if (-not $tName -or $byTemplate.ContainsKey($tName)) { return $null }
                $byTemplate.Add($tName, $tmpl.CloneNode($true))
            }
            if ($templates.Count -gt 1) {
                $ti = 0
                foreach ($sortedTmpl in $byTemplate.Values) {
                    $null = $templates[$ti].ParentNode.ReplaceChild($sortedTmpl, $templates[$ti])
                    $ti++
                }
            }
        }
        foreach ($element in $xml.SelectNodes('//*[* and not(text()[normalize-space()])]')) {
            $children = @($element.ChildNodes)
            if ($children.Where({ $_.NodeType -in @('Text', 'CDATA') }, 'First').Count) { continue }
            foreach ($child in $children) {
                if ($child.NodeType -eq 'Whitespace') { $null = $element.RemoveChild($child) }
            }
        }
        return $xml.OuterXml.Replace("`r`n", "`n")
    }
    elseif ($Kind -eq 'criterion') {
        $nodes = $xml.SelectNodes('/m:MetaDataObject/m:FilterCriterion/m:Properties/m:Type/v:Type', $ns)
        if ($nodes.Count -eq 0) { return $null }
        $names = New-Object 'System.Collections.Generic.List[string]'
        foreach ($node in $nodes) {
            if ($node.HasAttributes -or $node.ChildNodes.Count -ne 1 -or $node.FirstChild.NodeType -ne 'Text') { return $null }
            $names.Add($node.InnerText)
        }
        $names.Sort([StringComparer]::Ordinal)
        for ($i = 0; $i -lt $nodes.Count; $i++) { $nodes[$i].InnerText = $names[$i] }
    }
    else {
        if ($Kind -eq 'version') {
            $versions = $xml.SelectNodes('/m:MetaDataObject/m:Configuration/m:Properties/m:Version', $ns)
            if ($versions.Count -ne 1 -or $versions[0].HasAttributes -or $versions[0].ChildNodes.Count -ne 1 -or $versions[0].FirstChild.NodeType -ne 'Text') { return $null }
            $versions[0].InnerText = ''
            return $xml.OuterXml
        }
        if ($Kind -in @('module', 'document')) {
            if (-not $xml.SelectSingleNode('/m:MetaDataObject/m:Document', $ns)) { return $null }
            # Конфигуратор группирует ссылки на формы. Порядок самих форм и остальных объектов остаётся значимым.
            $forms = $xml.SelectNodes('/m:MetaDataObject/m:Document/m:ChildObjects/m:Form', $ns)
            foreach ($form in @($forms)) {
                if ($form.HasAttributes -or $form.ChildNodes.Count -ne 1 -or $form.FirstChild.NodeType -ne 'Text') { return $null }
                $parent = $form.ParentNode
                Remove-GitXmlDumpNode $form
                $null = $parent.AppendChild($form)
            }
            if ($Kind -eq 'module' -and $FromDump) {
                $markers = $xml.SelectNodes("/m:MetaDataObject/m:Document[m:Properties/m:ObjectBelonging='Adopted']/m:InternalInfo/r:PropertyState[r:Property='ObjectModule']", $ns)
                if ($markers.Count -eq 1 -and $markers[0].SelectSingleNode("self::*[not(@*) and count(*)=2 and r:State='Extended' and not(*/@* | */* | .//comment() | .//processing-instruction() | text()[normalize-space()])]", $ns)) {
                    Remove-GitXmlDumpNode $markers[0]
                }
            }
            return $xml.OuterXml
        }
        if (-not $xml.SelectSingleNode('/f:Form', $ns)) { return $null }
        $decl = $xml.FirstChild
        if ($decl.NodeType -eq 'XmlDeclaration' -and $decl.Encoding -ieq 'utf-8') { $decl.Encoding = '' }
        if ($xml.LastChild.NodeType -eq 'Whitespace') { $null = $xml.RemoveChild($xml.LastChild) }

        foreach ($form in $xml.SelectNodes('/f:Form | /f:Form/f:BaseForm', $ns)) {
            $empty = $form.SelectSingleNode('f:Attributes[not(@*|node())]', $ns)
            if ($empty -and $form.SelectNodes('f:Attributes', $ns).Count -eq 1) { Remove-GitXmlDumpNode $empty }
            # События с разными именами независимы. Обработчики одного события остаются в исходном порядке.
            $events = $form.SelectNodes('f:Events/f:Event', $ns)
            $byName = [Collections.Generic.SortedDictionary[string,Collections.ArrayList]]::new([StringComparer]::Ordinal)
            foreach ($event in $events) {
                $name = $event.GetAttribute('name')
                if (-not $name) { return $null }
                if (-not $byName.ContainsKey($name)) { $byName.Add($name, [Collections.ArrayList]::new()) }
                $null = $byName[$name].Add($event.CloneNode($true))
            }
            $i = 0
            foreach ($group in $byName.Values) {
                foreach ($copy in $group) {
                    $event = $events[$i++]
                    $null = $event.ParentNode.ReplaceChild($copy, $event)
                }
            }
            # Конфигуратор ставит условное оформление после всех реквизитов. Порядок самих реквизитов значим.
            $appearance = $form.SelectSingleNode('f:Attributes[count(f:ConditionalAppearance)=1 and not(*[not(self::f:Attribute or self::f:ConditionalAppearance)] | comment() | processing-instruction() | text()[normalize-space()])]/f:ConditionalAppearance', $ns)
            if ($appearance) {
                $attributes = $appearance.ParentNode
                Remove-GitXmlDumpNode $appearance
                $null = $attributes.AppendChild($appearance)
            }
            $qualifiers = $form.SelectNodes("f:Attributes/f:Attribute/f:Type[count(*)=2 and v:Type='xs:string']/v:StringQualifiers[count(*)=2 and v:Length='0' and v:AllowedLength='Variable' and not(@* | */@* | */* | .//comment() | .//processing-instruction() | text()[normalize-space()])]", $ns)
            foreach ($q in $qualifiers) {
                if ($q.ParentNode.SelectSingleNode('v:Type', $ns).GetNamespaceOfPrefix('xs') -ceq 'http://www.w3.org/2001/XMLSchema') { Remove-GitXmlDumpNode $q }
            }
            # В исходнике тип строки может быть записан в одну строку. При выгрузке внутри Type появляются отступы.
            foreach ($type in $form.SelectNodes("f:Attributes/f:Attribute/f:Type[count(*)=1 and v:Type='xs:string']", $ns)) {
                if ($type.SelectSingleNode('v:Type', $ns).GetNamespaceOfPrefix('xs') -cne 'http://www.w3.org/2001/XMLSchema') { continue }
                foreach ($space in @($type.ChildNodes)) {
                    if ($space.NodeType -eq 'Whitespace') { $null = $type.RemoveChild($space) }
                }
            }
            # Конфигуратор дописывает значение по умолчанию formatted="false" у заголовков формы. formatted="true" сохраняется.
            foreach ($title in $form.SelectNodes('.//f:Title[@formatted="false"]', $ns)) {
                $title.RemoveAttribute('formatted')
            }
            # Конфигуратор дописывает значение по умолчанию <CheckBoxType>Auto</CheckBoxType> у флажков формы.
            foreach ($cb in $form.SelectNodes('.//f:CheckBoxField/f:CheckBoxType[not(@* | *) and text()="Auto"]', $ns)) {
                Remove-GitXmlDumpNode $cb
            }
            # Конфигуратор опускает значение по умолчанию <Representation>WeakSeparation</Representation> у обычных групп.
            foreach ($rep in @($form.SelectNodes('.//f:UsualGroup/f:Representation[not(@* | *) and text()="WeakSeparation"]', $ns))) {
                Remove-GitXmlDumpNode $rep
            }
            # Конфигуратор дописывает пустой <RowFilter xsi:nil="true"/> у таблиц формы.
            foreach ($rf in @($form.SelectNodes('.//f:Table/f:RowFilter[@xsi:nil="true" and not(* | text()[normalize-space()])]', $ns))) {
                Remove-GitXmlDumpNode $rf
            }
            # Конфигуратор дописывает пустые автогенерируемые <ExtendedTooltip name="<Parent>РасширеннаяПодсказка|ExtendedTooltip" id="..."/>.
            foreach ($et in @($form.SelectNodes('.//f:ExtendedTooltip[not(*) and not(comment()) and not(processing-instruction()) and not(text()[normalize-space()])]', $ns))) {
                $etName = $et.GetAttribute('name')
                $etId = $et.GetAttribute('id')
                $parentEl = $et.ParentNode
                if (-not $etName -or -not $etId -or $null -eq $parentEl -or $parentEl.NodeType -ne 'Element') { continue }
                $hasExtraAttr = $false
                foreach ($attr in @($et.Attributes)) {
                    if ($attr.LocalName -cne 'name' -and $attr.LocalName -cne 'id') { $hasExtraAttr = $true; break }
                }
                if ($hasExtraAttr) { continue }
                $parentName = $parentEl.GetAttribute('name')
                if ($parentName -and ($etName -ceq ($parentName + 'РасширеннаяПодсказка') -or $etName -ceq ($parentName + 'ExtendedTooltip'))) {
                    Remove-GitXmlDumpNode $et
                }
            }
            # Порядок дочерних свойств внутри отдельной команды/реквизита (<Title>, <Action>, <Type>, ...) не меняет семантику,
            # тогда как порядок самих команд и реквизитов сохраняется.
            foreach ($item in $form.SelectNodes('f:Commands/f:Command | f:Attributes/f:Attribute', $ns)) {
                $children = @($item.ChildNodes)
                $sortedMap = [Collections.Generic.SortedDictionary[string,System.Xml.XmlElement]]::new([StringComparer]::Ordinal)
                $elems = New-Object System.Collections.Generic.List[System.Xml.XmlElement]
                $canSort = $true
                foreach ($child in $children) {
                    if ($child.NodeType -eq 'Element') {
                        $key = $child.NamespaceURI + '|' + $child.LocalName
                        if ($sortedMap.ContainsKey($key)) { $canSort = $false; break }
                        $sortedMap.Add($key, $child)
                        $elems.Add($child)
                    }
                    elseif ($child.NodeType -ne 'Whitespace') {
                        $canSort = $false
                        break
                    }
                }
                if (-not $canSort -or $elems.Count -le 1) { continue }
                $sorted = @($sortedMap.Values)
                $inOrder = $true
                for ($si = 0; $si -lt $elems.Count; $si++) {
                    if (-not [object]::ReferenceEquals($elems[$si], $sorted[$si])) { $inOrder = $false; break }
                }
                if ($inOrder) { continue }
                foreach ($child in $children) {
                    if ($child.NodeType -eq 'Whitespace' -or $child.NodeType -eq 'Element') { $null = $item.RemoveChild($child) }
                }
                foreach ($el in $sorted) { $null = $item.AppendChild($el) }
            }
        }
    }
    if ($Kind -in @('form', 'schema')) {
        # Имя префикса пространства имён в v8:Type (например cfg: и d4p1:) при том же URI значения не меняет.
        foreach ($typeNode in $xml.SelectNodes('//v:Type', $ns)) {
            if ($typeNode.ChildNodes.Count -ne 1 -or $typeNode.FirstChild.NodeType -ne 'Text') { continue }
            $text = $typeNode.InnerText
            if ($text -cnotmatch '^([A-Za-z_][A-Za-z0-9_.-]*):(.+)$') { continue }
            $prefix = $Matches[1]
            $localName = $Matches[2]
            $uri = $typeNode.GetNamespaceOfPrefix($prefix)
            if (-not $uri) { continue }
            $typeNode.InnerText = '{' + $uri + '}' + $localName
            foreach ($attr in @($typeNode.Attributes)) {
                if ($attr.Prefix -ceq 'xmlns' -and $attr.LocalName -ceq $prefix -and $attr.Value -ceq $uri) {
                    $null = $typeNode.RemoveAttributeNode($attr)
                }
            }
        }
        if ($Kind -eq 'schema') {
            foreach ($attr in @($xml.DocumentElement.Attributes)) {
                if ($attr.Prefix -ceq 'xmlns' -and $attr.Value -ceq 'http://v8.1c.ru/8.1/data/enterprise/current-config' -and -not $xml.DocumentElement.OuterXml.Contains($attr.LocalName + ':')) {
                    $null = $xml.DocumentElement.RemoveAttributeNode($attr)
                }
            }
        }
        # Убираем отступы только между узлами. Текст, CDATA и xml:space="preserve" сохраняются.
        foreach ($element in $xml.SelectNodes('//*[* and not(text()[normalize-space()])]')) {
            $children = @($element.ChildNodes)
            if ($children.Where({ $_.NodeType -in @('Text', 'CDATA') }, 'First').Count) { continue }
            foreach ($child in $children) {
                if ($child.NodeType -eq 'Whitespace') { $null = $element.RemoveChild($child) }
            }
        }
    }
    return $xml.OuterXml
}

function Read-GitCardRows {
    param([byte[]]$Bytes)
    $json = [Text.Encoding]::UTF8.GetString($Bytes).TrimStart([char]0xfeff).Trim()
    if (-not $json.StartsWith('[')) { throw 'Ожидался массив карточек processings/manifest.json.' }
    $rows = [ordered]@{}
    foreach ($row in (ConvertFrom-Json -InputObject $json -ErrorAction Stop)) {
        if (-not $row.ref -or $rows.Contains($row.ref)) { throw 'Пустая или повторная ссылка карточки в manifest.json.' }
        $rows[$row.ref] = $row
    }
    return $rows
}

function Get-GitCardFingerprint {
    # Даты журнала служебные. Остальные поля, включая массив назначений, типы и SHA файла, должны совпасть.
    param($Row)
    if ($null -eq $Row -or $Row.PSObject.Properties['targetsError']) { return '' }
    $values = [ordered]@{}
    foreach ($key in 'ref','folder','objectName','title','kind','use','safeMode','deleted','targets','version','file','fileHash') {
        $property = $Row.PSObject.Properties[$key]
        if ($null -eq $property -or $null -eq $property.Value) { return '' }
        $values[$key] = $property.Value
    }
    return Get-GitBlobSha ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $values -Depth 4 -Compress)))
}

function Format-GitCardRows {
    param($Rows)
    $blocks = foreach ($row in @($Rows.Values | Sort-Object folder)) {
        $fields = foreach ($property in $row.PSObject.Properties) {
            $v = $property.Value
            if ($null -eq $v) { $json = 'null' }
            elseif ($v -is [string]) { $json = ConvertTo-GhJsonString $v }
            elseif ($property.Name -eq 'targets' -and $null -ne $v) {
                $json = '[' + ((@($v) | ForEach-Object { ConvertTo-GhJsonString $_ }) -join ', ') + ']'
            }
            else { $json = ConvertTo-Json -InputObject $v -Compress -Depth 8 }
            '    ' + (ConvertTo-GhJsonString $property.Name) + ': ' + $json
        }
        "  {`n" + ($fields -join ",`n") + "`n  }"
    }
    return "[`n" + (@($blocks) -join ",`n") + "`n]`n"
}

function Get-GitCardProof {
    param($Setup, $State, $HeadFiles, $Row, [hashtable]$ActionDone = $null)
    $ref = [string]$Row.ref
    $folder = [string]$Row.folder
    $signature = Get-GitCardFingerprint $Row
    if (-not $signature) { return '' }
    if ($State['retiredCards'][$ref] -ceq $signature) { return 'retired' }
    $record = $State['loadedProcessings'][$folder]
    $loaded = $null -ne $record -and $record['ref'] -eq $ref -and ('sha256:' + $record['sha256']) -ceq $Row.fileHash
    if ($loaded -and $record['card'] -ceq $signature) { return 'registered' }
    # Переход со старой поставки: только подтверждённый снимок конкретного результата записи или действия.
    foreach ($proof in (Get-Setting $cfg 'GitProcessingCardProofs' @())) {
        if ($proof.Repo -cne $Setup.Repo -or $proof.Ref -ne $ref -or $proof.Fingerprint -cne $signature) { continue }
        if ($proof.ContainsKey('Action')) {
            $actionCompleted = ($State['actionsDone'] -contains $proof.Action) -or ($null -ne $ActionDone -and $ActionDone.ContainsKey($proof.Action))
            if ($Row.deleted -and $Row.use -ceq 'Отключена' -and $actionCompleted -and
                ($HeadFiles['actions/' + $proof.Action + '.bsl'] -ceq $proof.ActionBlob -or
                 $HeadFiles['actions/archive/' + $proof.Action + '.bsl'] -ceq $proof.ActionBlob)) { return 'retired' }
        }
        elseif ($loaded) { return 'registered' }
    }
    return ''
}

function Get-GitCardComparison {
    param($Setup, $State, $Snapshot, $BaseFiles, $HeadFiles)
    $path = 'processings/manifest.json'
    if (-not $Snapshot.Files.ContainsKey($path)) { return $null }
    $before = [ordered]@{}
    if ($BaseFiles.ContainsKey($path)) { $before = Read-GitCardRows (Get-GhBlob $Setup.Gh $BaseFiles[$path]) }
    $head = $before
    if ($BaseFiles[$path] -ne $HeadFiles[$path]) {
        $head = [ordered]@{}
        if ($HeadFiles.ContainsKey($path)) { $head = Read-GitCardRows (Get-GhBlob $Setup.Gh $HeadFiles[$path]) }
    }
    $actual = Read-GitCardRows ([IO.File]::ReadAllBytes($Snapshot.Files[$path]))
    $liveActionDone = if ($null -ne $Snapshot -and $Snapshot.PSObject.Properties['ActionDoneOk'] -and $Snapshot.ActionDoneOk -and $null -ne $Snapshot.ActionDone) { $Snapshot.ActionDone } else { $null }
    $headFolders = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($hfPath in $HeadFiles.Keys) {
        $hfStr = [string]$hfPath
        if ($hfStr -cmatch '^processings/([^/]+)/(.+)$') {
            $hfFolder = $Matches[1]
            $hfRel = $Matches[2]
            $hfObj = ($hfFolder -split '~', 2)[0]
            if (-not $hfObj -or $hfRel -ceq ($hfObj + '.xml') -or $hfRel.StartsWith($hfObj + '/', [System.StringComparison]::Ordinal)) {
                $headFolders[$hfFolder] = $true
            }
        }
    }
    $proven = @{}
    foreach ($row in $actual.Values) {
        $proof = Get-GitCardProof $Setup $State $HeadFiles $row -ActionDone $liveActionDone
        if (-not $proof) { continue }
        if ($proof -eq 'registered') { $proven[$row.ref] = $proof; continue }
        if ($before.Contains($row.ref) -or $head.Contains($row.ref)) { continue }
        $prefix = 'processings/' + $row.folder + '/'
        if ((Get-GitFolderPrint $BaseFiles $prefix) -or (Get-GitFolderPrint $HeadFiles $prefix)) { continue }
        $proven[$row.ref] = $proof
        foreach ($file in @($Snapshot.Files.Keys)) {
            if ($file.StartsWith($prefix, [StringComparison]::Ordinal)) { $Snapshot.Files.Remove($file) }
        }
    }
    $excluded = @(Get-Setting $cfg 'ExcludedProcessings' @())
    $legacyVersions = @{}
    foreach ($entry in (Get-Setting $cfg 'GitProcessingLegacyVersions' @())) {
        if ($entry.Repo -ceq $Setup.Repo) { $legacyVersions[$entry.Ref] = $entry }
    }
    return @{ Before=$before; Head=$head; Actual=$actual; Excluded=$excluded; LegacyVersions=$legacyVersions; HasManifest=$BaseFiles.ContainsKey($path); Proven=$proven; Loaded=$State['loadedProcessings']; HeadFolders=$headFolders }
}

function Get-GitCardValue {
    param($Row, [string]$Name)
    if ($null -eq $Row -or $null -eq $Row.PSObject.Properties[$Name]) { return '' }
    if ($null -eq $Row.PSObject.Properties[$Name].Value) { return 'null' }
    return ConvertTo-Json -InputObject $Row.PSObject.Properties[$Name].Value -Depth 8 -Compress
}

function Get-GitPublishedProcessingVersions {
    # Версии карточки, подтверждённые для опубликованной обработки: из manifest.json совпавшего коммита
    # и из кода регистрации ObjectModule.bsl (включая усечение реквизита «Версия» БСП до 10 символов).
    param($Setup, [string]$Folder, [string]$Commit, [string]$Ref, [hashtable]$Local = $null)
    $versions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($Commit -and $null -ne $Setup) {
        try {
            $mBlob = Get-GhFileAtRevision $Setup.Gh $Commit 'processings/manifest.json'
            if ($mBlob) {
                $rows = Read-GitCardRows (Get-GhBlob $Setup.Gh $mBlob)
                if ($Ref -and $rows.Contains($Ref) -and $null -ne $rows[$Ref].PSObject.Properties['version'] -and $null -ne $rows[$Ref].version) {
                    [void]$versions.Add([string]$rows[$Ref].version)
                }
            }
        }
        catch { Write-RunLog ("git: не прочитана версия {0} в manifest.json коммита {1}: {2}" -f $Folder, (Get-GitShort $Commit), $_.Exception.Message) }
    }
    $objName = ($Folder -split '~', 2)[0]
    if ($objName -and $null -ne $Local) {
        $modRel = 'processings/' + $Folder + '/' + $objName + '/Ext/ObjectModule.bsl'
        if ($Local.ContainsKey($modRel)) {
            $modFile = [string]$Local[$modRel]
            if ($modFile -and (Test-Path -LiteralPath $modFile -PathType Leaf)) {
                $modText = [System.IO.File]::ReadAllText($modFile, [System.Text.Encoding]::UTF8)
                foreach ($m in [regex]::Matches($modText, '(?im)(?:\.Версия\s*=\s*|Вставить\(\s*"Версия"\s*,\s*)"([^"\r\n]+)"')) {
                    $v = $m.Groups[1].Value
                    [void]$versions.Add($v)
                    if ($v.Length -gt 10) { [void]$versions.Add($v.Substring(0, 10)) }
                }
                $regMatch = [regex]::Match($modText, '(?is)(?:Функция|Процедура)\s+СведенияОВнешнейОбработке\s*\([^)]*\).*?Конец(?:Функции|Процедуры)')
                if ($regMatch.Success) {
                    foreach ($regLine in ($regMatch.Value -split "`r?`n")) {
                        if ($regLine -match '^\s*//') { continue }
                        foreach ($m in [regex]::Matches($regLine, '(?im)(?:^|[\s;.])Версия\s*=\s*"([^"\r\n]+)"')) {
                            $v = $m.Groups[1].Value
                            [void]$versions.Add($v)
                            if ($v.Length -gt 10) { [void]$versions.Add($v.Substring(0, 10)) }
                        }
                    }
                }
            }
        }
    }
    return , $versions
}

function Select-GitCardChanges {
    # Собираем PR поверх его точной основы. Неизменённые карточки остаются из Git даже в смешанном PR.
    param($Cards, $Changes, $Snapshot, [hashtable]$PublishedProcessings = $null, $Setup = $null)
    if ($null -eq $Cards) { return ,@($Changes) }
    $manifest = 'processings/manifest.json'
    $changesOut = @($Changes | Where-Object { $_.Path -cne $manifest })
    $folders = @{}
    foreach ($change in $changesOut) {
        if ($change.Path -cmatch '^processings/([^/]+)/') { $folders[$Matches[1]] = $true }
    }
    $dumpFolders = [hashtable]::new([StringComparer]::Ordinal)
    $snapFiles = $null
    if ($null -ne $Snapshot) {
        if ($Snapshot -is [System.Collections.IDictionary]) {
            if ($Snapshot.Contains('Files')) { $snapFiles = $Snapshot['Files'] }
        }
        elseif ($null -ne $Snapshot.PSObject.Properties['Files']) { $snapFiles = $Snapshot.Files }
    }
    if ($null -ne $snapFiles) {
        foreach ($snapPath in $snapFiles.Keys) {
            $snapStr = [string]$snapPath
            if ($snapStr -cmatch '^processings/([^/]+)/(.+)$') {
                $snapFolder = $Matches[1]
                $snapRel = $Matches[2]
                $snapObj = ($snapFolder -split '~', 2)[0]
                if (-not $snapObj -or $snapRel -ceq ($snapObj + '.xml') -or $snapRel.StartsWith($snapObj + '/', [System.StringComparison]::Ordinal)) {
                    $dumpFolders[$snapFolder] = $true
                }
            }
        }
    }
    $skippedSet = [hashtable]::new([StringComparer]::Ordinal)
    $snapSkipped = $null
    if ($null -ne $Snapshot) {
        if ($Snapshot -is [System.Collections.IDictionary]) {
            if ($Snapshot.Contains('Skipped')) { $snapSkipped = $Snapshot['Skipped'] }
        }
        elseif ($null -ne $Snapshot.PSObject.Properties['Skipped']) { $snapSkipped = $Snapshot.Skipped }
    }
    if ($null -ne $snapSkipped) {
        foreach ($sk in @($snapSkipped)) { if ($sk) { $skippedSet[[string]$sk] = $true } }
    }
    $vendorVar = Get-Variable -Name vendorProcessings -ValueOnly -ErrorAction SilentlyContinue
    $vendorList = @(if ($null -ne $vendorVar) { $vendorVar } else {
        $cfgVar = Get-Variable -Name cfg -ValueOnly -ErrorAction SilentlyContinue
        if ($null -ne $cfgVar) { Get-Setting $cfgVar 'VendorProcessings' @() | Where-Object { $_ } }
    })
    $hasPublishedVersionFn = $null -ne (Get-Command -Name 'Get-GitPublishedProcessingVersions' -CommandType Function -ErrorAction SilentlyContinue)
    $cardNotes = New-Object System.Collections.Generic.List[string]
    $result = [ordered]@{}
    $changed = $false
    foreach ($ref in $Cards.Before.Keys) {
        if ($Cards.Actual.Contains($ref) -or -not $Cards.Head.Contains($ref) -or
            ($Cards.Before[$ref].PSObject.Properties['objectName'] -and $Cards.Before[$ref].objectName -in $Cards.Excluded)) { $result[$ref] = $Cards.Before[$ref] }
        else {
            $changed = $true
            $delFolder = if ($Cards.Before[$ref].PSObject.Properties['folder'] -and $Cards.Before[$ref].folder) { [string]$Cards.Before[$ref].folder } else { [string]$ref }
            $cardNotes.Add(("{0}: удалена карточка" -f $delFolder))
        }
    }
    foreach ($ref in $Cards.Actual.Keys) {
        $row = $Cards.Actual[$ref]
        $old = $Cards.Before[$ref]
        $head = $Cards.Head[$ref]
        $folderName = if ($row.PSObject.Properties['folder'] -and $row.folder) { [string]$row.folder } else { '' }
        $objName = if ($row.PSObject.Properties['objectName'] -and $row.objectName) { [string]$row.objectName } else { '' }
        $source = $folderName -and $folders.ContainsKey($folderName)
        $publishedFolder = $null -ne $PublishedProcessings -and $folderName -and $PublishedProcessings.ContainsKey($folderName)
        $isVendorOrExcluded = ($objName -and ($objName -in $vendorList -or $objName -in $Cards.Excluded)) -or
            ($folderName -and ($folderName -in $vendorList -or $skippedSet.ContainsKey($folderName)))
        $sourceMatchesGit = $publishedFolder -or (-not $source -and $folderName -and -not $isVendorOrExcluded -and $dumpFolders.ContainsKey($folderName))
        if ($null -eq $old) {
            if (-not $source -and ($Cards.Proven[$ref] -or ((Get-GitCardFingerprint $row) -and (Get-GitCardFingerprint $row) -ceq (Get-GitCardFingerprint $head)))) { continue }
            $rowDeleted = [bool]($row.PSObject.Properties['deleted'] -and $row.deleted)
            $rowUse = if ($row.PSObject.Properties['use'] -and $null -ne $row.use) { [string]$row.use } else { '' }
            $rowTargets = @(if ($row.PSObject.Properties['targets'] -and $null -ne $row.targets) { $row.targets })
            if ($sourceMatchesGit -and $Cards.HasManifest -and -not $folderName.Contains('~') -and
                $Cards.ContainsKey('HeadFolders') -and $Cards.HeadFolders.ContainsKey($folderName) -and
                -not $rowDeleted -and
                $rowUse -ceq 'Используется' -and
                @($rowTargets).Count -eq 0) {
                $newVer = if ($row.PSObject.Properties['version'] -and $null -ne $row.version) { [string]$row.version } else { '' }
                $pubCommit = if ($publishedFolder) { [string]$PublishedProcessings[$folderName] } else { '' }
                $allowedNew = $null
                if ($hasPublishedVersionFn) {
                    $allowedNew = Get-GitPublishedProcessingVersions -Setup $Setup -Folder $folderName -Commit $pubCommit -Ref $ref -Local $snapFiles
                }
                if (-not $newVer -or ($null -ne $allowedNew -and $allowedNew.Contains($newVer))) { continue }
            }
            $result[$ref] = $row
            $changed = $true
            $cardNotes.Add(("{0}: новая карточка" -f $(if ($folderName) { $folderName } else { $ref })))
            continue
        }
        if ($source) {
            if ((ConvertTo-Json -InputObject $old -Depth 6 -Compress) -cne (ConvertTo-Json -InputObject $row -Depth 6 -Compress)) {
                $result[$ref] = $row
                $changed = $true
                $cardNotes.Add(("{0}: карточка обновлена с исходниками" -f $(if ($folderName) { $folderName } else { $ref })))
            }
            continue
        }
        $fields = @('objectName','title','kind','use','safeMode','deleted','targets','folder','file','fileHash','version')
        if ($sourceMatchesGit) {
            $fields = @($fields -ne 'fileHash')
        }
        $written = $null
        $atRegistration = $null
        if ($folderName) {
            $record = $Cards.Loaded[$folderName]
            if ($null -ne $record -and $record['ref'] -eq $ref) {
                if ($record.ContainsKey('cardJson') -and ($record['cardJson'] -is [string])) {
                    $cj = ([string]$record['cardJson']).TrimStart()
                    if ($cj.StartsWith('{')) {
                        try { $written = ConvertFrom-Json -InputObject $cj } catch { $written = $null }
                    }
                }
                if ($record.ContainsKey('gitCardJson') -and ($record['gitCardJson'] -is [string])) {
                    $gcj = ([string]$record['gitCardJson']).TrimStart()
                    if ($gcj.StartsWith('{')) {
                        try { $atRegistration = ConvertFrom-Json -InputObject $gcj } catch { $atRegistration = $null }
                    }
                }
                if (('sha256:' + $record['sha256']) -ceq $row.fileHash) {
                    if ($null -eq $atRegistration -or (Get-GitCardValue $atRegistration 'fileHash') -ceq (Get-GitCardValue $old 'fileHash')) { $fields = @($fields -ne 'fileHash') }
                    $legacy = $Cards.LegacyVersions[$ref]
                    $baseVersion = if ($old.PSObject.Properties['version']) { [string]$old.version } else { '' }
                    if (($record['version'] -and $record['version'] -ceq $row.version -and $record['gitVersion'] -ceq $baseVersion) -or
                        ($null -ne $legacy -and $legacy.Sha256 -ceq $record['sha256'] -and $legacy.Version -ceq $row.version -and $legacy.GitVersion -ceq $baseVersion)) {
                        $fields = @($fields -ne 'version')
                    }
                }
            }
        }
        if ($sourceMatchesGit -and ($fields -contains 'version') -and $row.PSObject.Properties['version'] -and $null -ne $row.version) {
            $verVal = Get-GitCardValue $row 'version'
            if ($verVal -and $verVal -cne (Get-GitCardValue $old 'version') -and $verVal -cne (Get-GitCardValue $head 'version')) {
                $pubCommit = if ($publishedFolder) { [string]$PublishedProcessings[$folderName] } else { '' }
                $allowedVersions = $null
                if ($hasPublishedVersionFn) {
                    $allowedVersions = Get-GitPublishedProcessingVersions -Setup $Setup -Folder $folderName -Commit $pubCommit -Ref $ref -Local $snapFiles
                }
                if ($null -ne $allowedVersions -and $allowedVersions.Contains([string]$row.version)) { $fields = @($fields -ne 'version') }
            }
        }
        $rowChangedFields = New-Object System.Collections.Generic.List[string]
        foreach ($field in $fields) {
            $value = Get-GitCardValue $row $field
            $oldValue = Get-GitCardValue $old $field
            if (-not $value -or $value -ceq $oldValue -or $value -ceq (Get-GitCardValue $head $field)) { continue }
            # После публикации ручной правки прежняя квитанция не должна скрывать возврат к прежнему значению.
            if ($null -ne $written -and $null -ne $atRegistration -and $value -ceq (Get-GitCardValue $written $field) -and
                $oldValue -ceq (Get-GitCardValue $atRegistration $field)) { continue }
            if ($field -eq 'targets' -and $row.PSObject.Properties['targetsError']) { throw 'Назначение изменённой карточки прочитать не удалось.' }
            # Копия нужна: строка основы ещё используется для проверки результата действий.
            if ([object]::ReferenceEquals($result[$ref], $old)) { $result[$ref] = $old.PSObject.Copy() }
            $property = $result[$ref].PSObject.Properties[$field]
            if ($property) { $property.Value = $row.PSObject.Properties[$field].Value }
            else { $result[$ref] | Add-Member -NotePropertyName $field -NotePropertyValue $row.PSObject.Properties[$field].Value }
            $changed = $true
            $rowChangedFields.Add($field)
        }
        if ($rowChangedFields.Count -gt 0) {
            $cardNotes.Add(("{0}: {1}" -f $(if ($folderName) { $folderName } else { $ref }), ($rowChangedFields -join ', ')))
        }
    }
    if ($changed) {
        $file = Join-Path (Split-Path -Parent $Snapshot.Files[$manifest]) 'manifest.changes.json'
        $bytes = [Text.Encoding]::UTF8.GetBytes((Format-GitCardRows $result))
        [IO.File]::WriteAllBytes($file, $bytes)
        $kind = if ($Cards.HasManifest) { 'change' } else { 'add' }
        $notesArray = @($cardNotes.ToArray())
        if ($notesArray.Count -gt 0 -and
            $null -ne (Get-Variable -Name GateOperation -Scope Script -ErrorAction SilentlyContinue) -and
            (Get-Variable -Name RunLogPath -Scope Script -ValueOnly -ErrorAction SilentlyContinue) -and
            $null -ne (Get-Variable -Name Utf8Bom -ErrorAction SilentlyContinue)) {
            Write-RunLog ("git: карточки manifest.json ({0}): {1}" -f $notesArray.Count, ($notesArray -join '; '))
        }
        $changesOut += [pscustomobject]@{ Path=$manifest; Kind=$kind; File=$file; Sha=(Get-GitBlobSha $bytes); CardNotes=$notesArray }
    }
    return ,@($changesOut)
}

function Get-GitRetirementCandidates {
    # Рассматриваем только переход из отслеживаемой карточки с известным файлом в удалённую из дерева.
    param($Cards, $HeadFiles)
    $expected = @{}
    if ($null -eq $Cards) { return $expected }
    foreach ($row in $Cards.Before.Values) {
        if ((Get-UiField $row 'deleted' $true) -or -not (Get-UiField $row 'folder' '') -or $Cards.Head.Contains($row.ref) -or -not $Cards.Actual.Contains($row.ref)) { continue }
        if (Get-GitFolderPrint $HeadFiles ('processings/' + $row.folder + '/')) { continue }
        $before = $Cards.Actual[$row.ref]
        $signature = Get-GitCardFingerprint $row
        if (-not $signature -or ((Get-GitCardFingerprint $before) -cne $signature -and $Cards.Proven[$row.ref] -ne 'registered')) { continue }
        $archived = $before.PSObject.Copy()
        $archived.use = 'Отключена'
        $archived.deleted = $true
        $archived.folder = $archived.objectName + '~' + $archived.ref.Substring(0,8)
        $expected[$archived.ref] = Get-GitCardFingerprint $archived
    }
    return $expected
}

function Get-GitProcessingCardSettings {
    # JSON в XML-представлении .NET сохраняет типы значений настроек.
    param([byte[]]$Bytes, [string[]]$Fields)
    Add-Type -AssemblyName System.Runtime.Serialization
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $reader = [Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader($Bytes, [Xml.XmlDictionaryReaderQuotas]::Max)
    try { $xml.Load($reader) }
    catch [System.Xml.XmlException] { return $null }
    finally { $reader.Dispose() }
    if ($xml.DocumentElement.GetAttribute('type') -ne 'array') { return $null }
    $cards = @{}
    foreach ($row in $xml.DocumentElement.ChildNodes) {
        if ($row.GetAttribute('type') -ne 'object' -or $null -eq $row.SelectSingleNode('ref[@type="string"]')) { return $null }
        $ref = $row.SelectSingleNode('ref').InnerText
        if (-not $ref -or $cards.ContainsKey($ref)) { return $null }
        $settings = @{}
        foreach ($name in $Fields) {
            $node = $row.SelectSingleNode($name)
            if ($node -and $node.GetAttribute('type') -ne 'null') { $settings[$name] = $node.OuterXml }
        }
        $cards[$ref] = $settings
    }
    return $cards
}

function Test-GitProcessingCardChanges {
    param([hashtable]$Current, [hashtable]$Previous, [hashtable]$Published, [string[]]$Fields)
    if ($null -eq $Current -or $null -eq $Previous -or $null -eq $Published) {
        throw 'Не удалось сравнить настройки карточек в processings/manifest.json.'
    }
    foreach ($ref in @($Current.Keys) + @($Previous.Keys)) {
        if (-not $Current.ContainsKey($ref)) { if ($Published.ContainsKey($ref)) { return $true }; continue }
        if (-not $Previous.ContainsKey($ref) -and -not $Published.ContainsKey($ref)) { return $true }
        foreach ($name in $Fields) {
            $value = $Current[$ref][$name]
            if ($Previous.ContainsKey($ref) -and $value -ceq $Previous[$ref][$name]) { continue }
            if (-not $Published.ContainsKey($ref) -or $value -cne $Published[$ref][$name]) { return $true }
        }
    }
    return $false
}

function Get-GitDumpComparisonKind {
    param([string]$Path, [hashtable]$Local, [hashtable]$Remote)
    if ($Path -match '^(?:extensions|processings)/[^/]+/(?:.+/)?Forms/[^/]+/Ext/Form\.xml$') { return 'form' }
    if ($Path -match '^(?:extensions|processings)/[^/]+/(?:.+/)?Templates/[^/]+/Ext/Template\.xml$') { return 'schema' }
    if ($Path -match '^(?:extensions|processings)/[^/]+/.+/Ext/Help/[^/]+\.html$') { return 'help' }
    if ($Path -match '^(?:extensions|processings)/.+\.bsl$') { return 'bsl' }
    if ($Path -match '^extensions/[^/]+/FilterCriteria/[^/]+\.xml$') { return 'criterion' }
    if ($Path -match '^extensions/[^/]+/Documents/[^/]+\.xml$') {
        $module = $Path.Substring(0, $Path.Length - 4) + '/Ext/ObjectModule.bsl'
        if ($Local.ContainsKey($module) -and $Remote.ContainsKey($module)) { return 'module' }
        return 'document'
    }
    if ($Path -match '^extensions/[^/]+/Roles/[^/]+/Ext/Rights\.xml$') { return 'rights' }
    if ($Path -match '^(?:extensions|processings)/[^/]+/.+\.xml$' -and
        $Path -notmatch '^extensions/[^/]+/Configuration\.xml$' -and
        $Path -notmatch '/Roles/[^/]+/Ext/Rights\.xml$') { return 'xml' }
    return ''
}

function Test-GitDumpComparisonMatch {
    param($Setup, [byte[]]$Bytes, [string]$Kind, [string]$SourceSha)
    $dump = Get-GitDumpComparisonText $Bytes $Kind $true
    if ($null -eq $dump) { return $false }
    $source = Get-GitDumpComparisonText (Get-GhBlob -Gh $Setup.Gh -Sha $SourceSha) $Kind $false
    if ([string]::Equals($dump, $source, [StringComparison]::Ordinal)) { return $true }
    # Когда отметка Extended уже есть в исходнике, сравним документ и с сохранённой отметкой.
    return ($Kind -eq 'module' -and [string]::Equals((Get-GitDumpComparisonText $Bytes $Kind $false), $source, [StringComparison]::Ordinal))
}

function Test-GitRoleDumpPair {
    # Пара Git blob для роли, проверенной на площадке загрузкой, повторной выгрузкой и тестом права.
    param($Setup, [string]$Path, [string]$DumpBlob, [string]$SourceBlob)
    if ($Path -cnotmatch '^extensions/[^/]+/Roles/[^/]+/Ext/Rights\.xml$' -or -not $SourceBlob) { return $false }
    foreach ($pair in (Get-Setting $cfg 'GitRoleDumpPairs' @())) {
        if ($pair.Repo -ceq $Setup.Repo -and $pair.Path -ceq $Path -and $pair.SourceBlob -ceq $SourceBlob -and $pair.DumpBlob -ceq $DumpBlob) { return $true }
    }
    return $false
}

function Get-GitDumpComparisonFiles {
    # Копия таблицы хешей только для сравнения. В комплект скачиваются оригинальные файлы коммита.
    param($Setup, [hashtable]$Local, [hashtable]$LocalShas, [hashtable]$Remote, [hashtable]$Cache, [string[]]$SkipPrefixes = @())
    $files = $Remote.Clone()
    $hasSkip = ($null -ne $SkipPrefixes -and $SkipPrefixes.Count -gt 0)
    foreach ($path in $Local.Keys) {
        if (-not $Remote.ContainsKey($path) -or $LocalShas[$path] -eq $Remote[$path]) { continue }
        if ($hasSkip -and (Test-GitPrefix ([string]$path) $SkipPrefixes)) { continue }
        if (Test-GitRoleDumpPair $Setup $path $LocalShas[$path] $Remote[$path]) {
            $files[$path] = $LocalShas[$path]
            continue
        }
        $kind = Get-GitDumpComparisonKind $path $Local $Remote
        if (-not $kind) { continue }
        $key = $kind + '/' + $LocalShas[$path] + '/' + $Remote[$path]
        if (-not $Cache.ContainsKey($key)) {
            $Cache[$key] = Test-GitDumpComparisonMatch $Setup ([IO.File]::ReadAllBytes($Local[$path])) $kind $Remote[$path]
        }
        if ($Cache[$key]) { $files[$path] = $LocalShas[$path] }
    }
    return $files
}

function Test-GitPublishedVersion {
    param($Setup, [string]$Path, [byte[]]$Bytes, [string]$Blob, [string]$Before, [string]$Known, [string]$Head)
    if (-not (Test-GitDumpComparisonMatch $Setup $Bytes 'version' $Before)) { return $false }
    try { return (Test-GhPathInRange $Setup.Gh $Known $Head $Path { param($revision) (Get-GhFileAtRevision $Setup.Gh $revision $Path) -eq $Blob }) }
    catch { Write-RunLog ("git: история {0} не подтверждена, сохраняю изменение: {1}" -f $Path, $_.Exception.Message); return $false }
}

function Get-GitRelativeFiles {
    param([hashtable]$Files, [string]$Folder)
    $result = [hashtable]::new([StringComparer]::Ordinal)
    $prefix = $Folder + '/'
    foreach ($path in $Files.Keys) {
        Test-UiStop
        if ($path.StartsWith($prefix, [StringComparison]::Ordinal)) { $result[$path.Substring($prefix.Length)] = $Files[$path] }
    }
    return $result
}

function Test-GitPublishedProcessing {
    param($Setup, [string]$Folder, [hashtable]$Files, [string]$KnownCommit, [string]$HeadCommit, [hashtable]$Before, [hashtable]$Current, [hashtable]$Local = $null, [hashtable]$Cache = $null, $MatchedCommit = $null)
    $expectedAll = Get-GitRelativeFiles $Files $Folder
    $expected = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($rel in $expectedAll.Keys) {
        if (Test-GitProcessingDumpPath ($Folder + '/' + $rel)) { $expected[$rel] = $expectedAll[$rel] }
    }
    if ($expected.Count -eq 0) { return $false }
    # При старой выгрузке в PR не попадали файлы из main. Для неизменённого пути снимка допускаем
    # также версию из main, но все файлы вместе должны совпасть с одной опубликованной обработкой.
    $alternates = @{}
    if ($null -ne $Before -and $null -ne $Current) {
        foreach ($rel in $expected.Keys) {
            $path = $Folder + '/' + $rel
            if ($Before[$path] -eq $expected[$rel] -and $Current[$path]) { $alternates[$rel] = $Current[$path] }
        }
    }
    try {
        return (Test-GhPathInRange $Setup.Gh $KnownCommit $HeadCommit $Folder {
            param($revision)
            $rawTree = if ($Setup.Gh.FakeDir) { Get-GitRelativeFiles (Get-GhFiles $Setup.Gh $revision) $Folder }
                       else { Get-GhFiles $Setup.Gh ([uri]::EscapeDataString($revision + ':' + $Folder)) }
            $tree = [hashtable]::new([StringComparer]::Ordinal)
            foreach ($rel in $rawTree.Keys) {
                if (Test-GitProcessingDumpPath ($Folder + '/' + $rel)) { $tree[$rel] = $rawTree[$rel] }
            }
            if ($tree.Count -ne $expected.Count) { return $false }
            foreach ($rel in $tree.Keys) {
                if (-not $expected.ContainsKey($rel)) { return $false }
                if ($tree[$rel] -eq $expected[$rel] -or $tree[$rel] -eq $alternates[$rel]) { continue }
                $path = $Folder + '/' + $rel
                $kind = Get-GitDumpComparisonKind $path $Files $Files
                if (-not $kind) { return $false }
                $cacheKey = $kind + '/' + $expected[$rel] + '/' + $tree[$rel]
                $matched = $false
                if ($null -ne $Cache -and $Cache.ContainsKey($cacheKey)) { $matched = [bool]$Cache[$cacheKey] }
                else {
                    $bytes = $null
                    if ($null -ne $Local -and $Local.ContainsKey($path)) { $bytes = [IO.File]::ReadAllBytes($Local[$path]) }
                    else { $bytes = Get-GhBlob -Gh $Setup.Gh -Sha $expected[$rel] }
                    $matched = Test-GitDumpComparisonMatch $Setup $bytes $kind $tree[$rel]
                    if ($null -ne $Cache) { $Cache[$cacheKey] = $matched }
                }
                if (-not $matched) { return $false }
            }
            if ($MatchedCommit -is [ref]) { $MatchedCommit.Value = $revision }
            return $true
        })
    }
    catch { Write-RunLog ("git: не подтвердил версию {0} в истории: {1}" -f $Folder, $_.Exception.Message); return $false }
}

function Test-GitPublishedExtension {
    param($Setup, [string]$Folder, [hashtable]$Files, [string]$KnownCommit, [string]$HeadCommit, [hashtable]$Local = $null, [hashtable]$Cache = $null, $MatchedCommit = $null)
    $expected = Get-GitRelativeFiles $Files $Folder
    if ($expected.Count -eq 0 -or -not $expected.ContainsKey('Configuration.xml')) { return $false }
    $cfgPath = $Folder + '/Configuration.xml'
    $cfgBytes = $null
    if ($null -ne $Local -and $Local.ContainsKey($cfgPath)) { $cfgBytes = [IO.File]::ReadAllBytes($Local[$cfgPath]) }
    else { $cfgBytes = Get-GhBlob -Gh $Setup.Gh -Sha $expected['Configuration.xml'] }
    $cfgVerNorm = Get-GitDumpComparisonText $cfgBytes 'version' $true
    try {
        return (Test-GhPathInRange $Setup.Gh $KnownCommit $HeadCommit $Folder {
            param($revision)
            $cfgRevBlob = Get-GhFileAtRevision $Setup.Gh $revision $cfgPath
            if (-not $cfgRevBlob) { return $false }
            if ($cfgRevBlob -cne $expected['Configuration.xml']) {
                $revCfgBytes = Get-GhBlob -Gh $Setup.Gh -Sha $cfgRevBlob
                $revVerNorm = Get-GitDumpComparisonText $revCfgBytes 'version' $false
                if ($null -eq $cfgVerNorm -or $null -eq $revVerNorm -or -not [string]::Equals($cfgVerNorm, $revVerNorm, [StringComparison]::Ordinal)) { return $false }
                # Быстрая отсечка по самому тегу <Version>, т.к. Test-GitDumpComparisonText 'version' зануляет Version.
                $v1 = if (([Text.Encoding]::UTF8.GetString($cfgBytes)) -match '<Version>([^<]*)</Version>') { $Matches[1].Trim() } else { '' }
                $v2 = if (([Text.Encoding]::UTF8.GetString($revCfgBytes)) -match '<Version>([^<]*)</Version>') { $Matches[1].Trim() } else { '' }
                if ($v1 -cne $v2) { return $false }
            }
            $tree = if ($Setup.Gh.FakeDir) { Get-GitRelativeFiles (Get-GhFiles $Setup.Gh $revision) $Folder }
                    else { Get-GhFiles $Setup.Gh ([uri]::EscapeDataString($revision + ':' + $Folder)) }
            if ($tree.Count -ne $expected.Count) { return $false }
            foreach ($rel in $tree.Keys) {
                if (-not $expected.ContainsKey($rel)) { return $false }
                if ($tree[$rel] -eq $expected[$rel]) { continue }
                $path = $Folder + '/' + $rel
                if ($rel -ceq 'Configuration.xml') { continue }
                $kind = Get-GitDumpComparisonKind $path $Files $Files
                if (-not $kind) { return $false }
                $cacheKey = $kind + '/' + $expected[$rel] + '/' + $tree[$rel]
                $matched = $false
                if ($null -ne $Cache -and $Cache.ContainsKey($cacheKey)) { $matched = [bool]$Cache[$cacheKey] }
                else {
                    $bytes = $null
                    if ($null -ne $Local -and $Local.ContainsKey($path)) { $bytes = [IO.File]::ReadAllBytes($Local[$path]) }
                    else { $bytes = Get-GhBlob -Gh $Setup.Gh -Sha $expected[$rel] }
                    $matched = Test-GitDumpComparisonMatch $Setup $bytes $kind $tree[$rel]
                    if ($null -ne $Cache) { $Cache[$cacheKey] = $matched }
                }
                if (-not $matched) { return $false }
            }
            if ($MatchedCommit -is [ref]) { $MatchedCommit.Value = $revision }
            return $true
        })
    }
    catch { Write-RunLog ("git: не подтвердил расширение {0} в истории: {1}" -f $Folder, $_.Exception.Message); return $false }
}

function Test-GitProcessingIbcmdMatch {
    # Каноническая сверка спорной обработки через ibcmd: собираем и выгружаем исходники из Git тем же
    # движком 1С, чтобы сравнить выгрузку 1С с выгрузкой 1С без догадок по XML/HTML. Результат кэшируется.
    param($Setup, [string]$Folder, [hashtable]$CommitFiles, [hashtable]$Local, [hashtable]$LocalShas)
    if ($null -eq $Setup -or -not $CommitFiles -or -not $Local -or -not $LocalShas -or -not $Setup.Work) { return $false }
    if ($null -ne $Setup.Gh -and $Setup.Gh.FakeDir) { return $false }
    if (-not (Get-Command Get-GateIbcmdPath -ErrorAction SilentlyContinue) -or
        -not (Get-Command Invoke-IbcmdImportEpf -ErrorAction SilentlyContinue) -or
        -not (Get-Command Invoke-IbcmdExportEpf -ErrorAction SilentlyContinue)) { return $false }
    $useIbcmdVar = Get-Variable -Name UseIbcmdMetaIb -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $useIbcmdVar -and -not [bool]$useIbcmdVar.Value) { return $false }
    $v8Path = if (Get-Variable -Name V8 -Scope Script -ErrorAction SilentlyContinue) { [string]$script:V8 } else { '' }
    $rootPath = if (Get-Variable -Name Root -Scope Script -ErrorAction SilentlyContinue) { [string]$script:Root } else { '' }
    $ibcmdVar = Get-Variable -Name IbcmdExe -Scope Script -ErrorAction SilentlyContinue
    $ibcmdCfg = if ($null -ne $ibcmdVar -and -not [string]::IsNullOrWhiteSpace([string]$ibcmdVar.Value)) { [string]$ibcmdVar.Value }
                elseif ((Get-Variable -Name cfg -Scope Script -ErrorAction SilentlyContinue) -and $null -ne $cfg) { [string](Get-Setting $cfg 'IbcmdExe' '1c-ibcmd\bin\ibcmd.exe') }
                else { '' }
    $ibcmdExe = Get-GateIbcmdPath -V8Exe $v8Path -ExplicitPath $ibcmdCfg -RootDir $rootPath
    if (-not $ibcmdExe) { return $false }

    $folderPrefix = $Folder.TrimEnd('/') + '/'
    $folderName = if ($folderPrefix -cmatch '^processings/([^/]+)/$') { $Matches[1] } else { '' }
    $objName = ($folderName -split '~', 2)[0]
    if (-not $folderName -or -not $objName) { return $false }

    $srcShas = [ordered]@{}
    foreach ($p in @($CommitFiles.Keys | Sort-Object)) {
        $ps = [string]$p
        if (-not $ps.StartsWith($folderPrefix, [StringComparison]::Ordinal)) { continue }
        $rel = $ps.Substring($folderPrefix.Length)
        if ($rel -ceq ($objName + '.xml') -or $rel.StartsWith($objName + '/', [StringComparison]::Ordinal)) {
            $srcShas[$rel] = [string]$CommitFiles[$ps]
        }
    }
    $localRels = [ordered]@{}
    foreach ($p in @($Local.Keys | Sort-Object)) {
        $ps = [string]$p
        if (-not $ps.StartsWith($folderPrefix, [StringComparison]::Ordinal)) { continue }
        $rel = $ps.Substring($folderPrefix.Length)
        if ($rel -ceq ($objName + '.xml') -or $rel.StartsWith($objName + '/', [StringComparison]::Ordinal)) {
            $localRels[$rel] = $ps
        }
    }
    if ($srcShas.Count -eq 0 -or $localRels.Count -eq 0 -or -not $srcShas.Contains($objName + '.xml')) { return $false }

    $printLines = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $srcShas.Keys) { $printLines.Add($rel + '=' + $srcShas[$rel]) }
    $ibcmdVer = ''
    try { $ibcmdVer = [string]([System.Diagnostics.FileVersionInfo]::GetVersionInfo($ibcmdExe).FileVersion) } catch { $ibcmdVer = $ibcmdExe }
    $cacheKey = Get-GitTextSha256 ($folderPrefix + '|' + $ibcmdVer + '|' + ($printLines -join "`n"))
    $cacheRoot = Join-Path $Setup.Work 'canonical-processings'
    $cacheFile = Join-Path $cacheRoot ($cacheKey + '.json')
    $canonicalShas = $null
    if (Test-Path -LiteralPath $cacheFile -PathType Leaf) {
        try {
            $cached = [IO.File]::ReadAllText($cacheFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $cached -and $null -ne $cached.PSObject.Properties['files']) {
                $canonicalShas = @{}
                foreach ($prop in $cached.files.PSObject.Properties) { $canonicalShas[$prop.Name] = [string]$prop.Value }
            }
        }
        catch { $canonicalShas = $null }
    }

    $tmpDir = ''
    try {
        if ($null -eq $canonicalShas) {
            $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('gate-canon-' + [guid]::NewGuid().ToString('N'))
            $srcDir = Join-Path $tmpDir 'src'
            $epfPath = Join-Path $tmpDir ($objName + '.epf')
            $outDir = Join-Path $tmpDir 'out'
            [void][IO.Directory]::CreateDirectory($srcDir)
            foreach ($rel in $srcShas.Keys) {
                $dst = Join-Path $srcDir ($rel.Replace('/', '\'))
                $dstParent = Split-Path -Parent $dst
                if ($dstParent -and -not (Test-Path -LiteralPath $dstParent -PathType Container)) { [void][IO.Directory]::CreateDirectory($dstParent) }
                [IO.File]::WriteAllBytes($dst, (Get-GhBlob -Gh $Setup.Gh -Sha $srcShas[$rel]))
            }
            $rootXml = Join-Path $srcDir ($objName + '.xml')
            $needsMeta = $true
            if (Get-Command Test-EpfXmlNeedsConfigMetadata -ErrorAction SilentlyContinue) {
                $needsMeta = [bool](Test-EpfXmlNeedsConfigMetadata -Path $srcDir)
            }
            $timeoutVar = Get-Variable -Name timeoutLoadSec -Scope Script -ErrorAction SilentlyContinue
            $ibTimeout = if ($null -ne $timeoutVar -and [int]$timeoutVar.Value -gt 0) { [int]$timeoutVar.Value } else { 180 }
            if (Get-Command Write-Line -ErrorAction SilentlyContinue) {
                Write-Line ("  каноническая сверка обработки {0} (ibcmd)..." -f $folderName) 'DarkGray'
            }
            $impRes = Invoke-IbcmdImportEpf -RootDir $rootPath -V8Exe $v8Path -XmlPath $rootXml -OutFile $epfPath -LogPath (Join-Path $tmpDir 'import.log') -TimeoutSec $ibTimeout -UseEmptyIb:(-not $needsMeta) -IbcmdExe $ibcmdExe -Title ("Собрать {0} (каноническая сверка ibcmd)" -f $folderName)
            if ($null -eq $impRes -or -not $impRes.Ok) {
                Write-RunLog ("git: канонизация {0} через ibcmd (import) не удалась: {1}" -f $folderName, $(if ($impRes) { $impRes.Reason } else { 'null' }))
                return $false
            }
            $expRes = Invoke-IbcmdExportEpf -RootDir $rootPath -V8Exe $v8Path -File $epfPath -OutDir $outDir -LogPath (Join-Path $tmpDir 'export.log') -TimeoutSec $ibTimeout -UseEmptyIb:(-not $needsMeta) -IbcmdExe $ibcmdExe -Title ("Выгрузить в файлы {0} (каноническая сверка ibcmd)" -f $folderName)
            if ($null -eq $expRes -or -not $expRes.Ok) {
                Write-RunLog ("git: канонизация {0} через ibcmd (export) не удалась: {1}" -f $folderName, $(if ($expRes) { $expRes.Reason } else { 'null' }))
                return $false
            }
            $canonicalShas = @{}
            $shaObj = [System.Security.Cryptography.SHA1]::Create()
            try {
                $rootPrefixLen = $outDir.TrimEnd('\', '/').Length + 1
                foreach ($f in @(Get-ChildItem -LiteralPath $outDir -Recurse -File)) {
                    $relPath = $f.FullName.Substring($rootPrefixLen).Replace('\', '/')
                    if ($relPath -cne ($objName + '.xml') -and -not $relPath.StartsWith('Ext/', [StringComparison]::Ordinal) -and -not $relPath.StartsWith('Forms/', [StringComparison]::Ordinal) -and -not $relPath.StartsWith('Templates/', [StringComparison]::Ordinal) -and -not $relPath.StartsWith($objName + '/', [StringComparison]::Ordinal)) {
                        continue
                    }
                    $normRel = if ($relPath -ceq ($objName + '.xml') -or $relPath.StartsWith($objName + '/', [StringComparison]::Ordinal)) { $relPath } else { $objName + '/' + $relPath }
                    $canonicalShas[$normRel] = Get-GitBlobSha ([IO.File]::ReadAllBytes($f.FullName)) -Sha $shaObj
                }
            }
            finally { $shaObj.Dispose() }
            if ($canonicalShas.Count -gt 0) {
                [void][IO.Directory]::CreateDirectory($cacheRoot)
                $payload = [ordered]@{ folder = $folderName; key = $cacheKey; files = $canonicalShas }
                [IO.File]::WriteAllText($cacheFile, (ConvertTo-Json -InputObject $payload -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
            }
        }
        if ($null -eq $canonicalShas -or $canonicalShas.Count -ne $localRels.Count) { return $false }
        foreach ($rel in $localRels.Keys) {
            if (-not $canonicalShas.ContainsKey($rel)) { return $false }
            $fullPathKey = $localRels[$rel]
            if ([string]$canonicalShas[$rel] -cne [string]$LocalShas[$fullPathKey]) { return $false }
        }
        Write-RunLog ("git: обработка {0} совпала с канонической выгрузкой ibcmd" -f $folderName)
        return $true
    }
    catch {
        Write-RunLog ("git: ошибка канонической сверки {0} через ibcmd: {1}" -f $folderName, $_.Exception.Message)
        return $false
    }
    finally {
        if ($tmpDir -and (Test-Path -LiteralPath $tmpDir)) {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-GitSnapshotComparison {
    # Хеши выгрузки считаем один раз. Совпадающие пары XML для основы снимка и main читаем один раз.
    param($Setup, [hashtable]$Local, [hashtable]$KnownFiles, [hashtable]$HeadFiles, [string]$KnownCommit, [string]$HeadCommit, $State = $null, $Snapshot = $null)
    $localShas = @{}
    $shaObj = [System.Security.Cryptography.SHA1]::Create()
    try {
        $i = 0
        foreach ($path in $Local.Keys) {
            if (($i -band 255) -eq 0) { Test-UiStop }
            $i++
            $localShas[$path] = Get-GitBlobSha ([IO.File]::ReadAllBytes($Local[$path])) -Sha $shaObj
        }
    }
    finally { $shaObj.Dispose() }
    $localPrints = Get-GitFolderPrintMap $localShas -DumpOnly
    $knownPrints = Get-GitFolderPrintMap $KnownFiles -DumpOnly
    $headPrints = if ([object]::ReferenceEquals($KnownFiles, $HeadFiles)) { $knownPrints } else { Get-GitFolderPrintMap $HeadFiles -DumpOnly }
    $knownSource = $KnownFiles
    $publishedVersion = $false
    $publishedProcessings = [hashtable]::new([StringComparer]::Ordinal)
    # Если прежний прогон оборвался после загрузки расширения (до verdict.json), базой для этого расширения
    # служит фактически загруженный гейтом коммит, а не устаревший общий state.commit.
    if ($null -ne $State -and $State.Contains('loadedExtensions') -and $State['loadedExtensions'].Count -gt 0) {
        $commitCache = @{}
        $clonedKnown = $false
        foreach ($extName in @($State['loadedExtensions'].Keys)) {
            $rec = $State['loadedExtensions'][$extName]
            if ($null -eq $rec -or -not ($rec -is [System.Collections.IDictionary])) { continue }
            $extCommit = [string]$rec['commit']
            if (-not $extCommit -or $extCommit -eq $KnownCommit) { continue }
            $extPrefix = 'extensions/' + $extName + '/'
            $recPrint = [string]$rec['sourcePrint']
            $kPrint = if ($knownPrints.ContainsKey($extPrefix)) { [string]$knownPrints[$extPrefix] } else { '' }
            if ($recPrint -and $recPrint -ceq $kPrint) { continue }
            $extFiles = $null
            if ($commitCache.ContainsKey($extCommit)) { $extFiles = $commitCache[$extCommit] }
            else {
                try { $extFiles = Get-GhFiles -Gh $Setup.Gh -Commit $extCommit }
                catch { Write-RunLog ("git: коммит {0} загруженного расширения {1} не прочитан: {2}" -f (Get-GitShort $extCommit), $extName, $_.Exception.Message); $extFiles = $null }
                $commitCache[$extCommit] = $extFiles
            }
            if ($null -eq $extFiles) { continue }
            if (-not $clonedKnown) { $knownSource = $KnownFiles.Clone(); $clonedKnown = $true }
            foreach ($k in @($knownSource.Keys)) {
                if (([string]$k).StartsWith($extPrefix, [StringComparison]::Ordinal)) { $knownSource.Remove($k) }
            }
            foreach ($k in @($extFiles.Keys)) {
                if (([string]$k).StartsWith($extPrefix, [StringComparison]::Ordinal)) { $knownSource[$k] = $extFiles[$k] }
            }
            $publishedVersion = $true
        }
    }
    # Сначала определяем расширения и обработки, которые уже подтверждены по HashSum+dumpSha256 или SHA-256 бинарника:
    # для них не нужно скачивать blob из GitHub и парсить XML в Get-GitDumpComparisonFiles.
    $verifiedKnownPrefixes = New-Object System.Collections.Generic.List[string]
    $verifiedHeadPrefixes = New-Object System.Collections.Generic.List[string]
    $verifiedLogs = New-Object System.Collections.Generic.List[string]
    if ($null -ne $State -and $null -ne $Snapshot -and $State.Contains('loadedExtensions') -and $State['loadedExtensions'].Count -gt 0 -and
        $null -ne $Snapshot.PSObject.Properties['Extensions'] -and $null -ne $Snapshot.Extensions -and $Snapshot.Extensions.Count -gt 0) {
        foreach ($extName in @($State['loadedExtensions'].Keys)) {
            $rec = $State['loadedExtensions'][$extName]
            if ($null -eq $rec -or -not ($rec -is [System.Collections.IDictionary])) { continue }
            $recHash = [string]$rec['hash']
            $recDumpSha = ([string]$rec['dumpSha256']).ToLowerInvariant()
            $recPrint = [string]$rec['sourcePrint']
            if (-not $recHash -or $recDumpSha -notmatch '^[0-9a-f]{64}$' -or -not $Snapshot.Extensions.ContainsKey($extName)) { continue }
            $curExt = $Snapshot.Extensions[$extName]
            $curHash = if ($null -ne $curExt -and $null -ne $curExt.PSObject.Properties['Hash']) { [string]$curExt.Hash } else { '' }
            if (-not $curHash -or $curHash -cne $recHash) { continue }
            $prefix = 'extensions/' + $extName + '/'
            $hasK = $knownPrints.ContainsKey($prefix) -and [bool]$knownPrints[$prefix]
            $hasH = $headPrints.ContainsKey($prefix) -and [bool]$headPrints[$prefix]
            if (-not $hasK -and -not $hasH) { continue }
            $lPrint = if ($localPrints.ContainsKey($prefix)) { [string]$localPrints[$prefix] } else { '' }
            if (-not $lPrint) { continue }
            $curDumpSha = Get-GitTextSha256 $lPrint
            if ($curDumpSha -cne $recDumpSha) { continue }
            $verifiedKnownPrefixes.Add($prefix)
            $headPrint = if ($headPrints.ContainsKey($prefix)) { [string]$headPrints[$prefix] } else { '' }
            if ($recPrint -and $recPrint -ceq $headPrint) { $verifiedHeadPrefixes.Add($prefix) }
            $shortHash = if ($recHash.Length -gt 12) { $recHash.Substring(0, 12) } else { $recHash }
            $verifiedLogs.Add(("git: расширение {0} по HashSum ({1}) и дампу ({2}) совпадает с загруженным гейтом" -f $extName, $shortHash, $recDumpSha.Substring(0, 12)))
        }
    }
    if ($null -ne $State -and $null -ne $Snapshot -and $State.Contains('loadedProcessings') -and $State['loadedProcessings'].Count -gt 0 -and
        $null -ne $Snapshot.PSObject.Properties['Processings'] -and $null -ne $Snapshot.PSObject.Properties['Folders']) {
        $procByFolder = @{}
        foreach ($item in @($Snapshot.Processings)) {
            $itemRef = [string]$item.Ref
            if (-not $itemRef -or -not $Snapshot.Folders.ContainsKey($itemRef)) { continue }
            $itemFolder = [string]$Snapshot.Folders[$itemRef]
            $itemHash = ([string]$item.Hash).Replace('-', '').ToLowerInvariant()
            if ($itemFolder -and $itemHash) { $procByFolder[$itemFolder] = @{ ref = $itemRef; sha256 = $itemHash } }
        }
        foreach ($folder in @($State['loadedProcessings'].Keys)) {
            $rec = $State['loadedProcessings'][$folder]
            if ($null -eq $rec -or -not ($rec -is [System.Collections.IDictionary])) { continue }
            $recSha = ([string]$rec['sha256']).ToLowerInvariant()
            $recRef = [string]$rec['ref']
            $recPrint = [string]$rec['sourcePrint']
            if ($recSha -notmatch '^[0-9a-f]{64}$' -or -not $procByFolder.ContainsKey($folder)) { continue }
            $cur = $procByFolder[$folder]
            if ($cur.sha256 -cne $recSha) { continue }
            if ($recRef -and $cur.ref -cne $recRef) { continue }
            $prefix = 'processings/' + $folder + '/'
            $hasK = $knownPrints.ContainsKey($prefix) -and [bool]$knownPrints[$prefix]
            $hasH = $headPrints.ContainsKey($prefix) -and [bool]$headPrints[$prefix]
            if (-not $hasK -and -not $hasH) { continue }
            if (-not $localPrints.ContainsKey($prefix) -or -not $localPrints[$prefix]) { continue }
            $verifiedKnownPrefixes.Add($prefix)
            $headPrint = if ($headPrints.ContainsKey($prefix)) { [string]$headPrints[$prefix] } else { '' }
            if ($recPrint -and $recPrint -ceq $headPrint) { $verifiedHeadPrefixes.Add($prefix) }
            $verifiedLogs.Add(("git: обработка {0} по SHA-256 ({1}) совпадает с загруженной гейтом" -f $folder, $recSha.Substring(0, 12)))
        }
    }

    $cache = @{}
    $skipKnown = $verifiedKnownPrefixes.ToArray()
    $skipHead = $verifiedHeadPrefixes.ToArray()
    $known = Get-GitDumpComparisonFiles $Setup $Local $localShas $knownSource $cache -SkipPrefixes $skipKnown
    $head = $known
    $needSeparateHead = (-not [object]::ReferenceEquals($knownSource, $HeadFiles)) -or ($skipKnown.Count -ne $skipHead.Count)
    if ($needSeparateHead) {
        $head = Get-GitDumpComparisonFiles $Setup $Local $localShas $HeadFiles $cache -SkipPrefixes $skipHead
    }
    if ($skipKnown.Count -gt 0) {
        $publishedVersion = $true
        $known = $known.Clone()
        foreach ($k in @($known.Keys)) { if (Test-GitPrefix ([string]$k) $skipKnown) { $known.Remove($k) } }
        foreach ($k in $localShas.Keys) { if (Test-GitPrefix ([string]$k) $skipKnown) { $known[$k] = $localShas[$k] } }
        if ($skipHead.Count -gt 0) {
            if ([object]::ReferenceEquals($known, $head)) { $head = $known }
            else {
                $head = $head.Clone()
                foreach ($k in @($head.Keys)) { if (Test-GitPrefix ([string]$k) $skipHead) { $head.Remove($k) } }
                foreach ($k in $localShas.Keys) { if (Test-GitPrefix ([string]$k) $skipHead) { $head[$k] = $localShas[$k] } }
            }
        }
        foreach ($logLine in $verifiedLogs) { Write-RunLog $logLine }
    }
    # Каноническая сверка через ibcmd для спорных обработок, у которых остались расхождения после быстрого сравнения.
    $ibFolders = @{}
    foreach ($path in @($Local.Keys) + @($known.Keys)) {
        if ($path -cmatch '^(processings/[^/]+)/' -and (Test-GitProcessingDumpPath $path) -and $localShas[$path] -ne $known[$path] -and $localShas[$path] -ne $head[$path]) {
            $ibFolders[$Matches[1]] = $true
        }
    }
    if ($ibFolders.Count -gt 0) {
        $knownClonedIb = $false
        $headClonedIb = $false
        foreach ($folder in $ibFolders.Keys) {
            if (Test-GitProcessingIbcmdMatch -Setup $Setup -Folder $folder -CommitFiles $HeadFiles -Local $Local -LocalShas $localShas) {
                if (-not $headClonedIb) { $head = $head.Clone(); $headClonedIb = $true }
                foreach ($rel in (Get-GitRelativeFiles $head $folder).Keys) { $head.Remove($folder + '/' + $rel) }
                foreach ($rel in (Get-GitRelativeFiles $localShas $folder).Keys) { $p = $folder + '/' + $rel; $head[$p] = $localShas[$p] }
                if (-not $knownClonedIb) { $known = $known.Clone(); $knownClonedIb = $true }
                foreach ($rel in (Get-GitRelativeFiles $known $folder).Keys) { $known.Remove($folder + '/' + $rel) }
                foreach ($rel in (Get-GitRelativeFiles $localShas $folder).Keys) { $p = $folder + '/' + $rel; $known[$p] = $localShas[$p] }
                if ($folder -cmatch '^processings/([^/]+)$') { $publishedProcessings[$Matches[1]] = $HeadCommit }
            }
            elseif ($KnownCommit -ne $HeadCommit -and (Test-GitProcessingIbcmdMatch -Setup $Setup -Folder $folder -CommitFiles $KnownFiles -Local $Local -LocalShas $localShas)) {
                if (-not $knownClonedIb) { $known = $known.Clone(); $knownClonedIb = $true }
                foreach ($rel in (Get-GitRelativeFiles $known $folder).Keys) { $known.Remove($folder + '/' + $rel) }
                foreach ($rel in (Get-GitRelativeFiles $localShas $folder).Keys) { $p = $folder + '/' + $rel; $known[$p] = $localShas[$p] }
            }
        }
    }
    if ($KnownCommit -and $HeadCommit -and $KnownCommit -ne $HeadCommit) {
        # Для загрузки остаются байты текущего main. История влияет только на поиск прямых правок.
        $known = $known.Clone()
        $folders = @{}
        foreach ($path in @($Local.Keys) + @($known.Keys)) {
            if ($path -cmatch '^(processings/[^/]+)/' -and (Test-GitProcessingDumpPath $path) -and $localShas[$path] -ne $known[$path] -and $localShas[$path] -ne $head[$path]) { $folders[$Matches[1]] = $true }
        }
        foreach ($folder in $folders.Keys) {
            $matchedCommit = ''
            if (-not (Test-GitPublishedProcessing $Setup $folder $localShas $KnownCommit $HeadCommit $null $null $Local $cache ([ref]$matchedCommit))) { continue }
            foreach ($rel in (Get-GitRelativeFiles $known $folder).Keys) { $known.Remove($folder + '/' + $rel) }
            foreach ($rel in (Get-GitRelativeFiles $localShas $folder).Keys) { $path = $folder + '/' + $rel; $known[$path] = $localShas[$path] }
            $publishedVersion = $true
            if ($folder -cmatch '^processings/([^/]+)$') { $publishedProcessings[$Matches[1]] = $matchedCommit }
            Write-RunLog ("git: все файлы {0} совпали с одной опубликованной версией" -f $folder)
        }
        $extFolders = @{}
        foreach ($path in @($Local.Keys) + @($known.Keys)) {
            if ($path -cmatch '^(extensions/[^/]+)/' -and $localShas[$path] -ne $known[$path] -and $localShas[$path] -ne $head[$path]) {
                $extFolders[$Matches[1]] = $true
            }
        }
        $isUnmergedPendingBase = $false
        if ($null -ne $State -and [string]$State['pendingCommit'] -and $KnownCommit -ceq [string]$State['pendingCommit']) {
            try { $isUnmergedPendingBase = -not (Test-GhContains -Gh $Setup.Gh -Branch '' -Commit $KnownCommit -Head $HeadCommit) }
            catch { $isUnmergedPendingBase = $true }
        }
        foreach ($extFolder in $extFolders.Keys) {
            $matchedExtCommit = ''
            if (-not $isUnmergedPendingBase -and (Test-GitPublishedExtension $Setup $extFolder $localShas $KnownCommit $HeadCommit $Local $cache ([ref]$matchedExtCommit))) {
                foreach ($rel in (Get-GitRelativeFiles $known $extFolder).Keys) { $known.Remove($extFolder + '/' + $rel) }
                foreach ($rel in (Get-GitRelativeFiles $localShas $extFolder).Keys) { $path = $extFolder + '/' + $rel; $known[$path] = $localShas[$path] }
                $publishedVersion = $true
                Write-RunLog ("git: все файлы {0} совпали с опубликованной версией {1}" -f $extFolder, (Get-GitShort $matchedExtCommit))
                continue
            }
            $cfgPath = $extFolder + '/Configuration.xml'
            if ($Local.ContainsKey($cfgPath) -and $known.ContainsKey($cfgPath) -and $localShas[$cfgPath] -ne $known[$cfgPath]) {
                if (Test-GitPublishedVersion $Setup $cfgPath ([IO.File]::ReadAllBytes($Local[$cfgPath])) $localShas[$cfgPath] $known[$cfgPath] $KnownCommit $HeadCommit) {
                    $known[$cfgPath] = $localShas[$cfgPath]
                    $publishedVersion = $true
                    Write-RunLog ("git: {0} совпадает с опубликованной версией в истории {1}" -f $cfgPath, $Setup.Branch)
                }
            }
        }
    }
    return [pscustomobject]@{ LocalShas = $localShas; Known = $known; Head = $head; PublishedVersion = $publishedVersion; PublishedProcessings = $publishedProcessings }
}

function Test-GitSameAsHead {
    # Правка temp совпадает с main: так бывает, когда прежняя загрузка оборвалась на середине - часть объектов уже
    # стоит в temp в версии main. Это не правка temp: её не выгружать, а догрузить остальное.
    param($Change, [hashtable]$HeadFiles)
    if ($Change.Kind -eq 'delete') { return (-not $HeadFiles.ContainsKey([string]$Change.Path)) }
    return ($HeadFiles.ContainsKey([string]$Change.Path) -and [string]$HeadFiles[[string]$Change.Path] -eq [string]$Change.Sha)
}

function Test-GitPendingSourceChanges {
    # В старом состоянии гейта может оставаться PR со служебным XML. Проверяем всю ветку от общего предка,
    # в том числе коммиты, добавленные после первого снимка. При неполных данных сохраняем ожидание.
    param($Setup, $State, [string]$Head)
    $pending = [string]$State['pendingCommit']
    if (-not $pending) { return $false }
    $base = ''
    if (Test-GhContains -Gh $Setup.Gh -Branch '' -Head $Head -Commit $pending -MergeBase ([ref]$base)) { return $false }
    if (-not $base -or -not $State['pendingBranch']) { return $true }
    if ((Get-GhHead -Gh $Setup.Gh -Branch $State['pendingBranch']).Sha -ne $pending) { return $true }
    $before = Get-GhFiles -Gh $Setup.Gh -Commit $base
    $after = Get-GhFiles -Gh $Setup.Gh -Commit $pending
    if ($before.Count -eq 0 -or $before.Count -ne $after.Count) { return $true }
    $targetFiles = $null
    $publishedFolders = @{}
    foreach ($path in $after.Keys) {
        if (-not $before.ContainsKey($path)) { return $true }
        if ($after[$path] -eq $before[$path]) { continue }
        if ($path -ceq 'processings/manifest.json') {
            $fields = @('objectName','title','kind','use','safeMode','deleted','targets','folder','file')
            if ($State['reviewCardBlob'] -ceq $after[$path]) { $fields += 'fileHash','version' }
            $pendingCards = Get-GitProcessingCardSettings (Get-GhBlob $Setup.Gh $after[$path]) $fields
            $baseCards = Get-GitProcessingCardSettings (Get-GhBlob $Setup.Gh $before[$path]) $fields
            if ($null -eq $baseCards -or $null -eq $pendingCards) { return $true }
            if ($null -eq $targetFiles) { $targetFiles = Get-GhFiles $Setup.Gh $Head }
            if (-not $targetFiles.ContainsKey($path)) { return $true }
            $mainCards = Get-GitProcessingCardSettings (Get-GhBlob $Setup.Gh $targetFiles[$path]) $fields
            if (Test-GitProcessingCardChanges $pendingCards $baseCards $mainCards $fields) { return $true }
            continue
        }
        if ($path -cmatch '/Roles/[^/]+/Ext/Rights\.xml$' -and (Get-Setting $cfg 'GitRoleDumpPairs' @())) {
            if (Test-GitRoleDumpPair $Setup $path $after[$path] $before[$path]) { continue }
            if ($null -eq $targetFiles) { $targetFiles = Get-GhFiles $Setup.Gh $Head }
            if (Test-GitRoleDumpPair $Setup $path $after[$path] $targetFiles[$path]) { continue }
        }
        if ($path -match '^extensions/[^/]+/Configuration\.xml$' -and (Test-GitPublishedVersion $Setup $path (Get-GhBlob $Setup.Gh $after[$path]) $after[$path] $before[$path] $base $Head)) { continue }
        $kind = Get-GitDumpComparisonKind $path $after $before
        if ($kind) {
            $dump = Get-GhBlob -Gh $Setup.Gh -Sha $after[$path]
            if (Test-GitDumpComparisonMatch $Setup $dump $kind $before[$path]) { continue }
            if ($null -eq $targetFiles) { $targetFiles = Get-GhFiles $Setup.Gh $Head }
            if ($targetFiles.ContainsKey($path) -and (Test-GitDumpComparisonMatch $Setup $dump $kind $targetFiles[$path])) { continue }
        }
        if ($path -cnotmatch '^(processings/[^/]+)/') { return $true }
        $folder = $Matches[1]
        if (-not $publishedFolders.ContainsKey($folder)) {
            if ($null -eq $targetFiles) { $targetFiles = Get-GhFiles $Setup.Gh $Head }
            $publishedFolders[$folder] = Test-GitPublishedProcessing $Setup $folder $after $base $Head $before $targetFiles
        }
        if (-not $publishedFolders[$folder]) { return $true }
    }
    return $false
}

function Invoke-GitImport {
    # «Загрузить из git»: правили ли temp после прошлой загрузки (выгрузка и сравнение с известным коммитом), не висят
    # ли правки temp в неслитом pull request, потом - обычный прогон гейта отдельным процессом с тем, что изменилось
    # в main. Правки temp можно сохранить веткой и PR. После публикации оператор может сразу продолжить загрузку выбранного коммита.
    # Комплект оставлен и загрузилось всё - temp соответствует main. Unattended - без вопросов (ночью).
    # Возвращает код прогона.
    # ExpectCommit - грузить только этот коммит (приёмка поставки: проверенный SHA); main другой - не грузить.
    param($Setup, $State, [switch]$Unattended, [string]$ExpectCommit = '')
    $menuConfirmed = $null -ne $GitImportMenuTarget
    if ($menuConfirmed -and ($GitImportMenuTarget.Server -ine $script:Server -or $GitImportMenuTarget.Base -ine $script:TempBase -or
        $GitImportMenuTarget.Repo -cne $Setup.Repo -or $GitImportMenuTarget.Branch -cne $Setup.Branch)) {
        throw ("После выбора в меню изменилось назначение загрузки: {0}\{1}, {2}@{3} → {4}\{5}, {6}@{7}. Выберите загрузку заново." -f
            $GitImportMenuTarget.Server, $GitImportMenuTarget.Base, $GitImportMenuTarget.Repo, $GitImportMenuTarget.Branch,
            $script:Server, $script:TempBase, $Setup.Repo, $Setup.Branch)
    }
    Write-OperationEvent $script:GateOperation 'step' @{stage='git-read';title='Чтение состояния ветки Git';step=1;total=5}
    Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code 0 -Note 'загрузка не закончилась' -Outcome 'nostart'
    $head = Get-GhHead -Gh $Setup.Gh -Branch $Setup.Branch
    if (-not $head.Sha) { throw ("в {0} ({1}) пусто: сначала «Выгрузить temp в git»" -f $Setup.Repo, $Setup.Branch) }
    if ($ExpectCommit -and $head.Sha -ne $ExpectCommit) {
        Write-Line ("{0} сейчас на {1}, а грузить велено {2}: не гружу." -f $Setup.Branch, (Get-GitShort $head.Sha), (Get-GitShort $ExpectCommit)) 'Yellow'
        Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code 0 -Note ('main не на ' + $ExpectCommit) -Outcome 'moved' -Commit $head.Sha
        return 0
    }
    $headFiles = Get-GhFiles -Gh $Setup.Gh -Commit $head.Sha
    $openSnapshot = ''
    $known = Get-GitComparisonBase $Setup $State $head.Sha ([ref]$openSnapshot)
    $supersededSnapshot = $known -and $known -cne [string]$State['commit']
    $knownFiles = $headFiles
    if ($known -and $known -ne $head.Sha) {
        try { $knownFiles = Get-GhFiles -Gh $Setup.Gh -Commit $known }
        catch { $menuConfirmed = $false; Write-Line ("  коммита {0}, которому соответствовал temp, в {1} нет: сравниваю с {2}" -f (Get-GitShort $known), $Setup.Repo, $Setup.Branch) 'Yellow'; $known = ''; $knownFiles = $headFiles }
    }
    $knownName = Get-GitShort $known
    if (-not $known) { $knownName = ('{0} ({1})' -f $Setup.Branch, (Get-GitShort $head.Sha)) }
    $tracked = Get-GitFolders $knownFiles
    $withProcessings = $tracked.HasProcessings -or (Get-GitFolders $headFiles).HasProcessings
    $hasHeadActions = @($headFiles.Keys | Where-Object { ([string]$_) -match '^actions/[^/]+\.bsl$' }).Count -gt 0
    Write-UiSection ("ЗАГРУЗКА ИЗ GIT: {0} → {1}" -f $Setup.Branch, $script:TempBase)
    Write-Line ("Проверяю, не правили ли {0} после прошлой загрузки: выгружаю и сравниваю с коммитом {1}" -f $script:TempBase, $knownName) 'DarkGray'
    Write-OperationEvent $script:GateOperation 'step' @{stage='snapshot';title='Выгрузка тестовой базы для сравнения';step=2;total=5}
    Initialize-GitBinaryShas -Setup $Setup -FileSets @($knownFiles, $headFiles)
    $wantActionDone = ($withProcessings -or $hasHeadActions) -and [bool](Get-Setting $cfg 'ActionsRegister' '')
    $snapshot = Get-TempSnapshot -Setup $Setup -Extensions $tracked.Extensions -WithProcessings:$withProcessings -WithActionDone:$wantActionDone
    Write-OperationEvent $script:GateOperation 'step' @{stage='compare';title='Сравнение выгрузки с Git';step=3;total=5}
    $importStateChanged = $false
    if (Sync-GitLoadedFromRuns -Setup $Setup -State $State -Snapshot $snapshot -HeadFiles $headFiles -Head $head.Sha) { $importStateChanged = $true }
    if (Restore-GitRegistrationVersions $Setup $State $snapshot $headFiles $head.Sha) { $importStateChanged = $true }
    if ($importStateChanged) { Save-GitState $Setup $State }
    $reviewed = Get-GitOpenCardSnapshotBase $Setup $State $openSnapshot $head.Sha $snapshot $knownFiles $headFiles
    if ($reviewed) { $known = $reviewed.Commit; $knownFiles = $reviewed.Files; $knownName = Get-GitShort $known; $supersededSnapshot = $true }
    $cards = Get-GitCardComparison $Setup $State $snapshot $knownFiles $headFiles
    $skippedPaths = Get-GitSkippedPaths $snapshot $knownFiles
    # ** Хлебников С.Ю. 20261124 SHA и ссылка из снимка подтверждают исходный EPF поставщика, даже если выгрузка форм отличается.
    $manifestRefs = Get-GitManifestRefs -Setup $Setup -Files $headFiles
    $vendorFolders = @{}
    $vendorSkipPrefixes = New-Object System.Collections.Generic.List[string]
    foreach ($folder in $manifestRefs.Keys) {
        $card = $manifestRefs[$folder]
        $objectName = Get-UiField $card 'objectName' ''
        if ($objectName -in $excludedProcessings -or $vendorProcessings -notcontains $objectName) { continue }
        $wanted = [string](Get-UiField $card 'fileHash' '')
        $ref = [string](Get-UiField $card 'ref' '')
        $originals = @($snapshot.Processings | Where-Object {
            $_.Ref -eq $ref -and $_.ObjName -eq $card.objectName -and -not $_.Deleted -and
                ('sha256:' + ([string]$_.Hash).Replace('-', '')) -eq $wanted
        })
        $vendorFolders[$folder] = $wanted -match '^sha256:[0-9a-f]{64}$' -and $ref -and $originals.Count -eq 1
        if ($vendorFolders[$folder]) { $vendorSkipPrefixes.Add('processings/' + $folder + '/') }
    }
    if ($vendorSkipPrefixes.Count -gt 0) {
        $vPrefixes = $vendorSkipPrefixes.ToArray()
        $extraSkipped = New-Object System.Collections.Generic.List[string]
        foreach ($p in $skippedPaths) { $extraSkipped.Add([string]$p) }
        foreach ($k in $snapshot.Files.Keys) { if (Test-GitPrefix ([string]$k) $vPrefixes) { $extraSkipped.Add([string]$k) } }
        foreach ($k in $knownFiles.Keys) { if (Test-GitPrefix ([string]$k) $vPrefixes) { $extraSkipped.Add([string]$k) } }
        $skippedPaths = $extraSkipped.ToArray()
    }
    # ** Хлебников С.Ю. 20261124 конец
    $comparison = Get-GitSnapshotComparison $Setup $snapshot.Files $knownFiles $headFiles $known $head.Sha $State $snapshot
    $localShas = $comparison.LocalShas
    $compareKnown = $comparison.Known
    $compareHead = $comparison.Head
    $drift = Compare-GitSnapshot -Local $snapshot.Files -Remote $compareKnown -Prefixes $snapshot.Prefixes -Ignore $skippedPaths -LocalShas $localShas
    $publishedFolders = [hashtable]::new([StringComparer]::Ordinal)
    foreach ($folder in $comparison.PublishedProcessings.Keys) { $publishedFolders[$folder] = $comparison.PublishedProcessings[$folder] }
    # Совпадающее с main - не правка temp, а недогруженная прежняя загрузка (раздел 5.26: обрыв после первого объекта).
    $sameAsHead = @()
    if ($drift.Count -gt 0 -and $head.Sha -and (($known -and $known -ne $head.Sha) -or $comparison.PublishedVersion)) {
        $sameAsHead = @($drift | Where-Object { Test-GitSameAsHead $_ $compareHead })
        if ($sameAsHead.Count -gt 0) {
            Write-Line ("  в {0} уже как в {1} (прежняя загрузка оборвалась?): {2} - это не правки, догружаю остальное" -f $script:TempBase, $Setup.Branch, (@($sameAsHead | ForEach-Object { $_.Path } | Select-Object -First 3) -join ', ')) 'Yellow'
            $drift = @($drift | Where-Object { -not (Test-GitSameAsHead $_ $compareHead) })
            $remainingFolders = @{}
            foreach ($ch in $drift) {
                if ($ch.Path -cne 'processings/manifest.json' -and $ch.Path -cmatch '^processings/([^/]+)/') { $remainingFolders[$Matches[1]] = $true }
            }
            foreach ($ch in $sameAsHead) {
                if ($ch.Path -cmatch '^processings/([^/]+)/' -and -not $remainingFolders.ContainsKey($Matches[1])) {
                    $publishedFolders[$Matches[1]] = $head.Sha
                }
            }
        }
    }
    $drift = Select-GitCardChanges $cards $drift $snapshot -PublishedProcessings $publishedFolders -Setup $Setup
    # Итог сверки - на экран и когда правок нет: иначе по выводу не понять, чем кончилась проверка.
    if ($drift.Count -eq 0) {
        if ($comparison.PublishedVersion) { Write-Line ("  новых правок нет. Версия из {0} уже есть в истории {1}." -f $script:TempBase, $Setup.Branch) 'Green' }
        else { Write-Line ("  правок нет: {0} совпадает с коммитом {1}" -f $script:TempBase, $knownName) 'Green' }
    }
    if ($drift.Count -gt 0) {
        Write-Line ("В {0} есть правки, которых нет в git (коммит {1}):" -f $script:TempBase, $knownName) 'Yellow'
        $allDriftFiles = [string[]](Get-GitFileLines $drift -Limit ([int]::MaxValue))
        if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ($allDriftFiles -join "`n") }
        foreach ($line in (Get-GitChangeLines $drift)) { Write-Line ('  ' + $line) 'Yellow' }
        foreach ($mc in @($drift | Where-Object { $_.Path -ceq 'processings/manifest.json' -and $_.PSObject.Properties['CardNotes'] -and @($_.CardNotes).Count -gt 0 })) {
            Write-Line ('    карточки: ' + ((@($mc.CardNotes) | Select-Object -First 8) -join '; ')) 'Yellow'
        }
        if ($allDriftFiles.Count -le 6) {
            foreach ($line in $allDriftFiles) { Write-Line ('    ' + $line) 'Yellow' }
        }
        else {
            foreach ($line in $allDriftFiles) { Write-RunLog ('    ' + $line) }
            Write-UiFold -Title ("Изменённые файлы ({0})" -f $allDriftFiles.Count) -Summary 'полный список' -Lines $allDriftFiles -Style 'warn'
        }
        $driftBase = $known
        if (-not $driftBase) { $driftBase = $head.Sha }
        $menuConfirmed = $false
        $saveDrift = $true
        if (-not $Unattended) {
            $choice = Select-UiOne -Header ("В {0} правки после прошлой загрузки из git: что делать?" -f $script:TempBase) -Items @(
                'Выгрузить правки temp в Git (создать или дополнить PR)',
                ('Загрузить {0} всё равно: правки temp пропадут' -f $Setup.Branch),
                'Отмена') -Danger @(1)
            if ($choice -ne 0 -and $choice -ne 1) { Write-Line ("Отмена: {0} не трогаю." -f $script:TempBase); Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code 0 -Note 'отмена' -Outcome 'cancel'; return 0 }
            $saveDrift = $choice -eq 0
        }
        if ($saveDrift) {
            $note = ''
            if ($Unattended) { $note = 'выгружено ночью' }
            $made = New-GitTempBranch -Setup $Setup -State $State -Base $driftBase -Changes $drift -Note $note
            Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code 0 -Note ("правки temp - веткой {0}, pull request #{1}; temp не трогал" -f $made.Branch, $made.Number) -Outcome 'drift' -Commit $made.Sha
            if ($Unattended) { return 0 }
            $next = Select-UiOne -Header ("Правки {0} сохранены в PR #{1}" -f $script:TempBase, $made.Number) -Items @(
                'Завершить без загрузки',
                'Продолжить загрузку из Git') -Danger @(1) -Notes @($made.Url, ("В базе правки заменит версия из {0}. Снимок останется в PR." -f $Setup.Branch))
            if ($next -ne 1) { return 0 }
        }
        if (-not $Unattended) { $menuConfirmed = $true }
        Write-Line ("Загружаю {0} поверх правок {1}: так решили." -f $Setup.Branch, $script:TempBase) 'Yellow'
    }
    elseif (-not $supersededSnapshot -and (Test-GitPendingSourceChanges $Setup $State $head.Sha)) {
        $menuConfirmed = $false
        if ($Unattended) {
            Write-Line ("Правки {0} из pull request #{1} ещё не в {2}: без человека {2} не гружу." -f $script:TempBase, $State['pendingNumber'], $Setup.Branch) 'Yellow'
            Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code 0 -Note ("pull request #{0} с правками temp не слит: main не грузил" -f $State['pendingNumber']) -Outcome 'pending' -Commit $head.Sha
            return 0
        }
        $choice = Select-UiOne -Header ("Правки {0} из pull request #{1} ещё не в {2}: загрузка {2} уберёт их из temp" -f $script:TempBase, $State['pendingNumber'], $Setup.Branch) -Items @(
            ('Загрузить {0} всё равно: правки из pull request уйдут из temp' -f $Setup.Branch),
            'Отмена: сначала слить pull request') -Danger @(0) -Notes @([string]$State['pendingUrl'])
        if ($choice -ne 0) { Write-Line ("Отмена: {0} не трогаю." -f $script:TempBase); $script:DeployBranchOutcome = 'cancelled'; return 0 }
        $menuConfirmed = $true
    }
    # Что грузить: папки main, которые не такие, как в temp (в том числе новые).
    $headTracked = Get-GitFolders $headFiles
    $compareHeadPrints = Get-GitFolderPrintMap $compareHead -DumpOnly
    $localPrintsMap = Get-GitFolderPrintMap $localShas -DumpOnly
    $toLoad = New-Object System.Collections.Generic.List[object]
    foreach ($name in @($headTracked.Extensions)) {
        $prefix = 'extensions/' + $name + '/'
        $hp = if ($compareHeadPrints.ContainsKey($prefix)) { [string]$compareHeadPrints[$prefix] } else { '' }
        $lp = if ($localPrintsMap.ContainsKey($prefix)) { [string]$localPrintsMap[$prefix] } else { '' }
        if ($hp -ne $lp) { $toLoad.Add([pscustomobject]@{ Kind = 'extension'; Name = $name; Prefix = $prefix; Ref = ''; Binary = $null }) }
    }
    # Элемент справочника каждой папки - из manifest.json main: запись идёт в него (regepf с ref=), а не в первый
    # элемент с тем же именем объекта. Обработки, принятые файлом целиком, - из binaries/ (раздел 5.26).
    $binaries = Get-GitBinaries -Setup $Setup -Files $headFiles
    foreach ($name in @($headTracked.Processings)) {
        $prefix = 'processings/' + $name + '/'
        if ($binaries.ContainsKey($name) -or ($manifestRefs.ContainsKey($name) -and [string]$manifestRefs[$name].objectName -in $excludedProcessings)) { continue }
        # ** Хлебников С.Ю. 20261124 Архивная карточка не обновляется и не требует оригинала для регистрации.
        if ($vendorFolders.ContainsKey($name) -and [bool](Get-UiField $manifestRefs[$name] 'deleted' $false)) {
            Write-Line ("  {0}: карточка помечена на удаление, пропускаю" -f $name) 'Yellow'
            continue
        }
        # ** Хлебников С.Ю. 20261124 Обработку поставщика из распакованных исходников не собираем.
        if ($vendorFolders.ContainsKey($name) -or $vendorProcessings -contains $name) {
            if ($vendorFolders[$name]) { continue }
            throw ("{0}: исходный EPF с SHA-256 из manifest.json не подтверждён в temp. Нужен оригинал в binaries/." -f $name)
        }
        # ** Хлебников С.Ю. 20261124 конец
        $hp = if ($compareHeadPrints.ContainsKey($prefix)) { [string]$compareHeadPrints[$prefix] } else { '' }
        $lp = if ($localPrintsMap.ContainsKey($prefix)) { [string]$localPrintsMap[$prefix] } else { '' }
        if ($hp -eq $lp) { continue }
        $ref = ''
        if ($manifestRefs.ContainsKey($name)) { $ref = [string]$manifestRefs[$name].ref }
        # <имя>~<ссылка> - не основной элемент с этим именем объекта: без ссылки из manifest.json загрузка писала бы в
        # основной - такую не гружу.
        if ($name.Contains('~') -and -not $ref) { $menuConfirmed = $false; Write-Line ("  {0}: в {1} не такая, как в {2}, но это не основной элемент справочника с этим именем и его ссылки нет в manifest.json - не гружу" -f $prefix.TrimEnd('/'), $Setup.Branch, $script:TempBase) 'Yellow'; continue }
        # Помеченный на удаление элемент не обновляется: запись в него - не то, что ждут от правки в git.
        if ($name.Contains('~') -and [bool](Get-UiField $manifestRefs[$name] 'deleted' $false)) { Write-Line ("  {0}: в {1} не такая, как в {2}, но это не основной элемент справочника с этим именем, он помечен на удаление - не гружу" -f $prefix.TrimEnd('/'), $Setup.Branch, $script:TempBase) 'Yellow'; continue }
        $toLoad.Add([pscustomobject]@{ Kind = 'processing'; Name = $name; Prefix = $prefix; Ref = $ref; Binary = $null })
    }
    foreach ($name in @($binaries.Keys | Sort-Object)) {
        $entry = $binaries[$name]
        $wanted = ([string]$entry.sha256).ToLowerInvariant()
        $ref = [string]$entry.ref
        if (-not $ref -and $manifestRefs.ContainsKey($name)) { $ref = [string]$manifestRefs[$name].ref }
        # Уже стоит - только если этот файл в той самой карточке (по ссылке; новая - по имени объекта), а не где-то в
        # справочнике: у одноимённых карточек может быть тот же файл.
        $inTemp = @($snapshot.Processings | Where-Object {
                ([string]$_.Hash).Replace('-', '').ToLowerInvariant() -eq $wanted -and $(if ($ref) { [string]$_.Ref -eq $ref } else { [string]$_.ObjName -eq [string]$entry.objectName }) })
        if ($inTemp.Count -gt 0) { continue }
        $toLoad.Add([pscustomobject]@{ Kind = 'binary'; Name = $name; Prefix = ('binaries/' + $name + '/'); Ref = $ref; Binary = $entry })
    }
    foreach ($name in @($tracked.Extensions | Where-Object { @($headTracked.Extensions) -notcontains $_ })) { $menuConfirmed = $false; Write-Line ("  в {0} больше нет расширения {1}: из {2} не убираю" -f $Setup.Branch, $name, $script:TempBase) 'Yellow' }
    foreach ($name in @($tracked.Processings | Where-Object { @($headTracked.Processings) -notcontains $_ })) { $menuConfirmed = $false; Write-Line ("  в {0} больше нет обработки {1}: из {2} не убираю" -f $Setup.Branch, $name, $script:TempBase) 'Yellow' }
    # Действия после обновления (раздел 5.24) - actions/*.bsl в main. В прогон идут все: выполненные обработка
    # пропускает по регистру. Прогон только ради действий - если есть файлы, которых нет среди выполненных в temp.
    $actionFiles = @(@($headFiles.Keys) | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^actions/[^/]+\.bsl$' } | Sort-Object)
    $doneIds = @($State['actionsDone'])
    $depsPath = 'actions/dependencies.json'
    $depsBlob = [string]$headFiles[$depsPath]
    $depsChanged = $actionFiles.Count -gt 0 -and $depsBlob -cne [string]$State['actionDependenciesBlob']
    $newActions = @($actionFiles | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) } | Where-Object { $doneIds -notcontains $_ })
    if ($toLoad.Count -eq 0 -and $newActions.Count -eq 0 -and -not $depsChanged) {
        Write-Line ("{0} уже совпадает с {1} (коммит {2}): загружать нечего." -f $script:TempBase, $Setup.Branch, (Get-GitShort $head.Sha)) 'Green'
        Set-GitLoaded -Setup $Setup -State $State -Commit $head.Sha -Run '' -Snapshot $snapshot
        Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code 0 -Note ('temp уже на ' + $Setup.Branch) -Outcome 'same' -Commit $head.Sha
        return 0
    }
    $whatList = @($toLoad | ForEach-Object { if ($_.Kind -eq 'extension') { 'расширение ' + $_.Name } elseif ($_.Kind -eq 'binary') { 'обработка файлом целиком ' + $_.Name } else { 'обработка ' + $_.Name } })
    if ($depsChanged) { $whatList += 'зависимости действий' }
    if ($newActions.Count -gt 0) { $whatList += ('действия после обновления ({0}): {1}' -f $newActions.Count, ($newActions -join ', ')) }
    $what = $whatList -join ', '
    # Что изменит загрузка - на экран до вопроса: файлы main против того, что в temp сейчас. Вопрос после ответа с
    # экрана уходит, а по выводу должно быть видно, что и почему грузилось.
    $incoming = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $toLoad) {
        foreach ($path in @($headFiles.Keys)) {
            if (-not ([string]$path).StartsWith($entry.Prefix, [System.StringComparison]::Ordinal)) { continue }
            if ($entry.Kind -eq 'processing' -and -not (Test-GitProcessingDumpPath ([string]$path))) { continue }
            if (-not $localShas.ContainsKey($path)) { $incoming.Add([pscustomobject]@{ Path = [string]$path; Kind = 'add' }) }
            elseif ([string]$localShas[$path] -ne [string]$compareHead[$path]) { $incoming.Add([pscustomobject]@{ Path = [string]$path; Kind = 'change' }) }
        }
        foreach ($path in @($localShas.Keys)) {
            if (([string]$path).StartsWith($entry.Prefix, [System.StringComparison]::Ordinal) -and -not $headFiles.ContainsKey($path)) { $incoming.Add([pscustomobject]@{ Path = [string]$path; Kind = 'delete' }) }
        }
    }
    foreach ($id in $newActions) { $incoming.Add([pscustomobject]@{ Path = ('actions/{0}.bsl' -f $id); Kind = 'add' }) }
    Write-UiSection ("Загрузка изменит в {0} ({1}, {2})" -f $script:TempBase, $Setup.Branch, (Get-GitShort $head.Sha))
    $allIncomingFiles = [string[]](Get-GitFileLines $incoming -Limit ([int]::MaxValue))
    if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ($allIncomingFiles -join "`n") }
    foreach ($line in (Get-GitChangeLines $incoming)) { Write-Line ('  ' + $line) }
    if ($allIncomingFiles.Count -le 6) {
        foreach ($line in $allIncomingFiles) { Write-Line ('    ' + $line) 'DarkGray' }
    }
    else {
        foreach ($line in $allIncomingFiles) { Write-RunLog ('    ' + $line) }
        Write-UiFold -Title ("Список файлов ({0})" -f $allIncomingFiles.Count) -Summary 'полный список' -Lines $allIncomingFiles -Style 'dim'
    }
    if ($Unattended -or $menuConfirmed) { Write-Line ("Загружаю в {0} из {1} (коммит {2}): {3}" -f $script:TempBase, $Setup.Branch, (Get-GitShort $head.Sha), $what) 'Cyan' }
    else {
        $answer = Confirm-Ui -Question ("Загрузить в {0} из {1} (коммит {2}): {3} - прогоном гейта?" -f $script:TempBase, $Setup.Branch, (Get-GitShort $head.Sha), $what) -Yes 'Загрузить' -No 'Отмена'
        if (-not $answer) { Write-Line ("Отмена: {0} не трогаю." -f $script:TempBase); $script:DeployBranchOutcome = 'cancelled'; return 0 }
    }

    # Комплект: выгрузки изменившихся папок из main, каждая - своей папкой (гейт сам видит, что в ней), и действия -
    # папкой actions. Только действия - комплекта нет, прогон с -ActionsDir.
    Write-OperationEvent $script:GateOperation 'step' @{stage='prepare-kit';title='Подготовка комплекта из Git';step=4;total=5}
    $kitName = 'kit-{0}-{1}' -f (Get-GitShort $head.Sha), (Get-Date -Format 'yyyyMMdd-HHmmss')
    if ($toLoad.Count -eq 0) { $kitName = 'actions-{0}-{1}' -f (Get-GitShort $head.Sha), (Get-Date -Format 'yyyyMMdd-HHmmss') }
    $source = Join-Path $Setup.Root ($kitName + '-src')
    $kitDir = Join-Path $Setup.Root $kitName
    $prefixes = @($toLoad | ForEach-Object { $_.Prefix })
    if ($actionFiles.Count -gt 0) { $prefixes += 'actions/' }
    $count = Save-GhFiles -Gh $Setup.Gh -Commit $head.Sha -Prefixes $prefixes -Target $source -Expected $headFiles
    Write-RunLog ("git: из {0} скачано файлов {1} в {2}" -f (Get-GitShort $head.Sha), $count, $source)
    New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
    foreach ($entry in $toLoad) {
        if ($entry.Kind -eq 'binary') {
            # Файл целиком: в корень комплекта под своим именем, рядом - что за элемент и какой sha256 ждём.
            $fileName = [string]$entry.Binary.file
            $from = Join-Path (Join-Path (Join-Path $source 'binaries') $entry.Name) $fileName
            $target = Join-Path $kitDir $fileName
            if (Test-Path -LiteralPath $target) { throw ("в комплекте два файла {0}: переименуй один в binaries/manifest.json" -f $fileName) }
            Move-Item -LiteralPath $from -Destination $target
            $actual = Get-GitFileSha256 $target
            if ($actual -ne ([string]$entry.Binary.sha256).ToLowerInvariant()) { throw ("binaries/{0}/{1}: sha256 {2}, а в manifest.json {3} - не гружу" -f $entry.Name, $fileName, $actual, $entry.Binary.sha256) }
            Write-GitKitTarget -Path $target -Ref $entry.Ref -Folder $entry.Name -Sha256 $actual
            continue
        }
        $folder = 'extensions'
        $target = Join-Path $kitDir $entry.Name
        if ($entry.Kind -eq 'processing') {
            $folder = 'processings'
            if (Test-Path -LiteralPath $target) { $target = Join-Path $kitDir ('epf_' + $entry.Name) }
        }
        Move-Item -LiteralPath (Join-Path (Join-Path $source $folder) $entry.Name) -Destination $target
        if ($entry.Kind -eq 'processing') { Write-GitKitTarget -Path $target -Ref $entry.Ref -Folder $entry.Name -Sha256 '' }
    }
    $actionsDir = ''
    if ($actionFiles.Count -gt 0) {
        $actionsDir = Join-Path $kitDir 'actions'
        New-Item -ItemType Directory -Path $actionsDir -Force | Out-Null
        foreach ($path in $actionFiles) { Move-Item -LiteralPath (Join-Path (Join-Path $source 'actions') ($path.Substring(8))) -Destination $actionsDir }
        if ($depsBlob) { Copy-Item -LiteralPath (Join-Path $source $depsPath) -Destination $actionsDir }
    }
    Remove-Item -LiteralPath $source -Recurse -Force

    # Прогон гейта - отдельным процессом (у run.ps1 свои trap и exit). Start-Process без перенаправления: процесс
    # пишет прямо в ту же консоль или в тот же канал ci.exe, вопросы задаёт сам. «& powershell.exe» внутри функции
    # забрал бы весь вывод в её результат - хода прогона не было бы видно.
    $quote = { param([string]$Text) '"' + $Text.Replace('"', '\"') + '"' }
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $quote (Join-Path $Root 'run.ps1')))
    if ($script:GateOperation) { $runArgs += @('-ParentOperationId', [IO.Path]::GetFileName($script:GateOperation.Dir)) }
    if ($toLoad.Count -gt 0) { $runArgs += @('-Kit', (& $quote $kitDir)) }
    else { $runArgs += @('-ActionsDir', (& $quote $actionsDir)) }
    $runArgs += @('-KitSource', (& $quote ("git {0}@{1}" -f $Setup.Repo, [string]$head.Sha)), '-KitBranch', (& $quote $Setup.Branch))
    if ($null -ne $GitImportMenuTarget) {
        $runArgs += @('-GitMenuServer', (& $quote $script:Server), '-GitMenuBase', (& $quote $script:TempBase))
    }
    if ($Config) { $runArgs += @('-Config', (& $quote $Config)) }
    if ($UiChannel) { $runArgs += @('-UiChannel', (& $quote $UiChannel)) }
    if ($FullUnitTests) { $runArgs += '-FullUnitTests' }
    if ($FullCheckConfig) { $runArgs += '-FullCheckConfig' }
    if ($UnitTestWorkers -gt 0) { $runArgs += @('-UnitTestWorkers', [string]$UnitTestWorkers) }
    # Без человека - как ночной прогон: вопросов нет, комплект остаётся (temp идёт за main, красное видно в итоге).
    if ($Unattended) {
        if ($toLoad.Count -gt 0) { $runArgs += @('-OnNotGreen', 'Keep') }
        $runArgs += @('-OnSessions', 'Continue')
    }
    $retiring = Get-GitRetirementCandidates $cards $headFiles
    if ($retiring.Count -and $actionFiles.Count) {
        $watchFile = Join-Path $script:RunDir 'git-card-refs.txt'
        [IO.File]::WriteAllLines($watchFile, [string[]]@($retiring.Keys | Sort-Object), $Utf8Bom)
        $runArgs += @('-GitCardWatchFile', (& $quote $watchFile))
    }
    $actionsRegister = [string](Get-Setting $cfg 'ActionsRegister' '')
    if ($actionFiles.Count -gt 0 -and $actionsRegister -and $snapshot.ActionDoneOk) {
        $completedActionsPath = Join-Path $script:RunDir 'completed-actions.json'
        $completedPayload = [ordered]@{
            baseKey     = [string]$script:TempBase
            register    = $actionsRegister
            capturedUtc = [DateTime]::UtcNow.ToString('o')
            ids         = @($snapshot.ActionDone.Keys | Sort-Object)
        }
        [IO.File]::WriteAllText($completedActionsPath, (ConvertTo-Json -InputObject $completedPayload -Depth 4), $Utf8Bom)
        $runArgs += @('-CompletedActionsFile', (& $quote $completedActionsPath))
    }
    $before = @{}
    if (Test-Path -LiteralPath $runsRoot) { foreach ($dir in @(Get-ChildItem -LiteralPath $runsRoot -Directory)) { $before[$dir.Name] = $true } }
    if ($toLoad.Count -gt 0) { Write-Line ("Прогон гейта с комплектом из git: {0}" -f $kitDir) 'Cyan' }
    else { Write-Line ("Прогон гейта с действиями после обновления из git: {0}" -f $actionsDir) 'Cyan' }
    Test-UiStop
    Write-OperationEvent $script:GateOperation 'step' @{stage='run';title='Прогон гейта';step=5;total=5}
    $process = Start-Process -FilePath 'powershell.exe' -ArgumentList ($runArgs -join ' ') -NoNewWindow -PassThru
    $null = $process.Handle
    $process.WaitForExit()  # вложенный гейт сам снимает свои блокировки
    $runCode = $process.ExitCode
    $fresh = @()
    if (Test-Path -LiteralPath $runsRoot) {
        $candidates = @(Get-ChildItem -LiteralPath $runsRoot -Directory | Where-Object {
            -not $before.ContainsKey($_.Name) -and $_.Name -match '^\d{8}-\d{6}$'
        })
        $owned = @(foreach ($candidate in $candidates) {
            $owner = Join-Path $candidate.FullName 'pid.txt'
            $parent = Join-Path $candidate.FullName 'parent-operation.id'
            try {
                if ($script:GateOperation -and [IO.File]::Exists($parent)) {
                    if ([IO.File]::ReadAllText($parent) -ceq [IO.Path]::GetFileName($script:GateOperation.Dir)) { $candidate }
                }
                elseif ([IO.File]::Exists($owner) -and ([IO.File]::ReadAllText($owner) -split '\|')[0] -eq [string]$process.Id) { $candidate }
            } catch { }
        })
        if ($owned.Count -eq 1) {
            $fresh = $owned
            $childId = $owned[0].Name
            $childFields = @{run=$childId;stage='run'}
            if ($cfg['RunProgressToGit']) { $childFields.artifacts = @("live/$childId.txt") }
            Write-OperationEvent $script:GateOperation 'step' $childFields
        }
        elseif ($candidates.Count -eq 1) { $fresh = $candidates }
        elseif ($candidates.Count -gt 1) {
            throw 'Несколько одновременных прогонов без подтверждённого владельца. Состояние загрузки из Git сохранено без привязки к чужому прогону.'
        }
    }
    if ($fresh.Count -eq 0) {
        Test-UiStop
        Write-Line 'Прогон не начался: temp не трогал, состояние git не меняю.' 'Yellow'
        Save-GitImportResult -Setup $Setup -Ran $false -Run '' -Code $runCode -Note 'прогон гейта с комплектом из git не начался' -Outcome 'nostart' -Commit $head.Sha
        return $runCode
    }
    Save-GitImportResult -Setup $Setup -Ran $true -Run $fresh[0].Name -Code $runCode -Note ('загрузка из git, коммит ' + (Get-GitShort $head.Sha)) -Outcome 'ran' -Commit $head.Sha
    # Выполненные действия - в состояние при любом исходе: откат комплекта данных не возвращает, а выполненное
    # обработка всё равно не повторит. Упавшее и невыполненное - нет: следующая загрузка запустит их снова.
    $actionsResult = Join-Path $fresh[0].FullName 'actions.txt'
    $failedActions = @()
    if (Test-Path -LiteralPath $actionsResult) {
        $lines = [IO.File]::ReadAllLines($actionsResult, [Text.Encoding]::UTF8)
        $rows = @($lines | Where-Object { $_.StartsWith('action=') })
        $doneNow = @($rows | ForEach-Object { $parts = $_.Substring(7).Split([char[]]@('|'), 3); if ($parts.Length -gt 1 -and ($parts[1] -eq 'done' -or $parts[1] -eq 'already')) { $parts[0] } })
        $failedActions = @($rows | ForEach-Object { $parts = $_.Substring(7).Split([char[]]@('|'), 3); if ($parts.Length -lt 2 -or ($parts[1] -ne 'done' -and $parts[1] -ne 'already')) { $parts[0] } })
        $performed = @($rows | ForEach-Object { if ($_ -match '^action=([^|]+)\|done\|') { $Matches[1] } })
        $savedArchive = $false
        foreach ($line in $lines) {
            if ($line -cmatch '^archived=([^|]+)\|([0-9a-fA-F-]{36})\|([^|]+)$') {
                $id, $ref, $publication = $Matches[1], $Matches[2], $Matches[3]
                if ($performed -ccontains $id -and $retiring.ContainsKey($ref) -and $publication -ceq $cards.Actual[$ref].use) {
                    $State['retiredCards'][$ref] = $retiring[$ref]
                    $savedArchive = $true
                }
            }
        }
        $knownDone = @($State['actionsDone'])
        $added = @($doneNow | Where-Object { $knownDone -notcontains $_ })
        $uiStopRequested = [bool]((Get-Variable -Name UiStopState -ValueOnly -ErrorAction SilentlyContinue) -and ($UiStopState.Stopping -or ($UiStopState.Path -and [IO.File]::Exists($UiStopState.Path))))
        if ($added.Count -gt 0 -or $savedArchive) {
            $State['actionsDone'] = @(@($knownDone + $added) | Sort-Object -Unique)
            Save-GitState $Setup $State -LocalOnly:$uiStopRequested
        }
    }
    if ($newActions.Count -gt 0 -and -not (Test-Path -LiteralPath $actionsResult)) { $failedActions = $newActions }
    if ($depsChanged -and $failedActions.Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $fresh[0].FullName 'actions\verified.json'))) {
        $State['actionDependenciesBlob'] = $depsBlob
        $uiStopRequested = [bool]((Get-Variable -Name UiStopState -ValueOnly -ErrorAction SilentlyContinue) -and ($UiStopState.Stopping -or ($UiStopState.Path -and [IO.File]::Exists($UiStopState.Path))))
        Save-GitState $Setup $State -LocalOnly:$uiStopRequested
    }
    if ($failedActions.Count -gt 0) { Write-Line ("Действия после обновления не выполнены: {0} - следующая загрузка из git запустит их снова." -f ($failedActions -join ', ')) 'Yellow' }
    if ($toLoad.Count -eq 0) {
        # Только действия: расширения и обработки temp и так на main.
        Set-GitLoaded -Setup $Setup -State $State -Commit $head.Sha -Run $fresh[0].Name -Snapshot $snapshot
        Test-UiStop
        Save-GitImportResult -Setup $Setup -Ran $true -Run $fresh[0].Name -Code $runCode -Note 'только действия после обновления' -Outcome 'loaded' -Commit $head.Sha
        if ($failedActions.Count -eq 0) { Write-Line ("{0} на {1}, коммит {2}: действия после обновления выполнены (прогон {3})." -f $script:TempBase, $Setup.Branch, (Get-GitShort $head.Sha), $fresh[0].Name) 'Green' }
        return $runCode
    }
    $verdictFile = Join-Path $fresh[0].FullName 'verdict.json'
    if (-not (Test-Path -LiteralPath $verdictFile)) {
        Save-GitLoadedObjects -Setup $Setup -State $State -RunDir $fresh[0].FullName -RunId $fresh[0].Name -Commit $head.Sha -HeadFiles $headFiles -ToLoad $toLoad.ToArray() -Verdict $null -KitDir $kitDir
        Test-UiStop
        Write-Line ("Прогон {0} без итога: состояние git не меняю, temp смотреть по прогону." -f $fresh[0].Name) 'Yellow'
        Save-GitImportResult -Setup $Setup -Ran $true -Run $fresh[0].Name -Code $runCode -Note 'прогон без итога' -Outcome 'noverdict' -Commit $head.Sha
        return $runCode
    }
    $result = [System.IO.File]::ReadAllText($verdictFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
    $decision = [string]$result.kitDecision
    # temp на main - только если загрузилось всё, что грузили: каждое расширение загружено и обновлено, каждая
    # обработка собрана и записана (loaded), и итог - этого прогона. Пропущенное после ошибки - тоже не загружено.
    $loadedItems = @(@($result.kitItems) + @($result.kitProcessings) | Where-Object { $null -ne $_ })
    $notLoaded = @($loadedItems | Where-Object { $null -eq $_.PSObject.Properties['loaded'] -or -not $_.loaded } | ForEach-Object { [string]$_.name })
    if ($loadedItems.Count -lt $toLoad.Count) { $notLoaded += ('в прогоне элементов {0} из {1}' -f $loadedItems.Count, $toLoad.Count) }
    $verdictRun = ''
    if ($null -ne $result.PSObject.Properties['runId']) { $verdictRun = [string]$result.runId }
    if ($verdictRun -ne $fresh[0].Name) { $notLoaded += ('итог другого прогона ({0})' -f $verdictRun) }
    if ($decision -eq 'rolledBack' -or $decision -eq 'rollbackFailed') {
        Write-Line ("Комплект из git откачен (прогон {0}): {1} - как до загрузки, состояние git не меняю." -f $fresh[0].Name, $script:TempBase) 'Yellow'
        Save-GitImportResult -Setup $Setup -Ran $true -Run $fresh[0].Name -Code $runCode -Note ('откат: ' + $decision) -Outcome 'rolledback' -Commit $head.Sha
    }
    elseif ($notLoaded.Count -gt 0) {
        Save-GitLoadedObjects -Setup $Setup -State $State -RunDir $fresh[0].FullName -RunId $fresh[0].Name -Commit $head.Sha -HeadFiles $headFiles -ToLoad $toLoad.ToArray() -Verdict $result -KitDir $kitDir
        Write-Line ("Загрузилось не всё ({0}): {1} не соответствует {2}, состояние git не меняю." -f ($notLoaded -join ', '), $script:TempBase, $Setup.Branch) 'Yellow'
        Save-GitImportResult -Setup $Setup -Ran $true -Run $fresh[0].Name -Code $runCode -Note ('загрузилось не всё: ' + ($notLoaded -join ', ')) -Outcome 'partial' -Commit $head.Sha
    }
    else {
        Save-GitLoadedObjects -Setup $Setup -State $State -RunDir $fresh[0].FullName -RunId $fresh[0].Name -Commit $head.Sha -HeadFiles $headFiles -ToLoad $toLoad.ToArray() -Verdict $result -KitDir $kitDir
        Set-GitLoaded -Setup $Setup -State $State -Commit $head.Sha -Run $fresh[0].Name -Snapshot $snapshot
        Write-Line ("{0} теперь на {1}, коммит {2} (прогон {3}, вердикт {4})." -f $script:TempBase, $Setup.Branch, (Get-GitShort $head.Sha), $fresh[0].Name, $result.verdict) 'Green'
        Save-GitImportResult -Setup $Setup -Ran $true -Run $fresh[0].Name -Code $runCode -Note ('загрузка из git, коммит ' + (Get-GitShort $head.Sha)) -Outcome 'loaded' -Commit $head.Sha
    }
    Test-UiStop
    return $runCode
}

function Get-GitProdReadme {
    # PROD.md ветки prod: что в ней и откуда. Без даты: иначе каждый снимок был бы «с правками».
    return (@(
            '# Ветка prod: что стоит в рабочей базе',
            '',
            ('Пишет только гейт («Снимок внешних обработок рабочей в git», deploy.ps1 -GitProd). Рабочую базу {0} он только читает' -f $script:ProdBase),
            ('(внешнее соединение, запрос к справочнику «Дополнительные отчёты и обработки»), в файлы выгружает конфигуратор тестовой базы {0}.' -f $script:TempBase),
            'Руками и агентами здесь ничего не правят.',
            '',
            '- `processings/` - внешние обработки, отчёты и печатные формы рабочей базы, раскладка как в `main`; `processings/manifest.json` - что за элементом каждой папки.',
            '- Расширений рабочей базы здесь пока нет.',
            '',
            'Разница с тестовой базой - сравнение веток `main...prod` на GitHub, папка `processings/`.'
        ) -join "`n") + "`n"
}

function Invoke-GitProdSnapshot {
    # Снимок внешних обработок рабочей в ветку prod: все элементы справочника (только чтение), выгрузка в файлы
    # конфигуратором temp, manifest.json, PROD.md. Ветки prod нет - создаётся от main без расширений. Main не трогает.
    param($Setup)
    $prodBranch = [string](Get-Setting $cfg 'ExtensionsProdBranch' 'prod')
    if ($prodBranch -eq 'main') { throw 'Для снимков рабочей укажи отдельную ветку в ExtensionsProdBranch (например, prod).' }
    if ($prodBranch -eq $Setup.Branch) { throw ("ExtensionsProdBranch и ExtensionsBranch - одна ветка ({0}): снимок рабочей затёр бы то, что должно стоять в temp" -f $prodBranch) }
    $main = Get-GhHead -Gh $Setup.Gh -Branch $Setup.Branch
    if (-not $main.Sha) { throw ("в {0} ({1}) пусто: сначала «Выгрузить temp в git»" -f $Setup.Repo, $Setup.Branch) }
    $prod = Get-GhHead -Gh $Setup.Gh -Branch $prodBranch
    $base = $prod.Sha
    if (-not $base) { $base = $main.Sha }
    $baseFiles = Get-GhFiles -Gh $Setup.Gh -Commit $base
    Write-Line ("Читаю внешние обработки {0} (только чтение) и выгружаю в файлы конфигуратором {1}" -f $script:ProdBase, $script:TempBase) 'Cyan'
    $files = @{}
    $work = Join-Path $Setup.Root 'work-prod'
    $taken = Add-GitProcessingSnapshot -Files $files -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword `
        -Root (Join-Path $work 'processings') -EpfDir (Join-Path $script:RunDir 'epf-prod') -Source 'рабочей'
    $readme = Join-Path $work 'PROD.md'
    [System.IO.File]::WriteAllText($readme, (Get-GitProdReadme), (New-Object System.Text.UTF8Encoding($false)))
    $files['PROD.md'] = $readme
    # Первый снимок - от main: расширений temp в ветке рабочей быть не должно.
    $prefixes = @('processings/', 'PROD.md')
    if (-not $prod.Sha) { $prefixes += 'extensions/' }
    $changes = Compare-GitSnapshot -Local $files -Remote $baseFiles -Prefixes $prefixes
    $withFile = @($taken.Items | Where-Object { $_.File }).Count
    Write-Line ("  в справочнике {0}: элементов {1}, с файлом {2}, помечены на удаление {3}" -f $script:ProdBase, @($taken.Items).Count, $withFile, @($taken.Items | Where-Object { $_.Deleted }).Count)
    if ($changes.Count -eq 0) {
        Write-Line ("Обработки {0} - те же, что в ветке {1} (коммит {2}): записывать нечего." -f $script:ProdBase, $prodBranch, (Get-GitShort $base)) 'Green'
        $script:DeployBranchOutcome = 'unchanged'
        return
    }
    if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ((Get-GitFileLines $changes -Limit ([int]::MaxValue)) -join "`n") }
    foreach ($line in (Get-GitChangeLines $changes)) { Write-Line ('  ' + $line) }
    foreach ($mc in @($changes | Where-Object { $_.Path -ceq 'processings/manifest.json' -and $_.PSObject.Properties['CardNotes'] -and @($_.CardNotes).Count -gt 0 })) {
        Write-Line ('    карточки: ' + ((@($mc.CardNotes) | Select-Object -First 8) -join '; ')) 'DarkGray'
    }
    $where = 'обновить ветку {0}' -f $prodBranch
    if (-not $prod.Sha) { $where = 'создать ветку {0} от {1} (без расширений)' -f $prodBranch, $Setup.Branch }
    $answer = Confirm-Ui -Question ("Записать снимок обработок {0} в git: {1}?" -f $script:ProdBase, $where) -Yes 'Записать' -No 'Отмена'
    if (-not $answer) { Write-Line 'Отмена: в git ничего не писал.'; $script:DeployBranchOutcome = 'cancelled'; return }
    $sha = New-GitVerifiedCommit -Setup $Setup -Parent $base -Changes $changes -Message ("Снимок внешних обработок {0} от {1}" -f $script:ProdBase, (Get-Date).ToString('dd.MM.yyyy HH:mm'))
    if ($prod.Sha) { Set-GhBranch -Gh $Setup.Gh -Branch $prodBranch -Sha $sha }
    else { Set-GhBranch -Gh $Setup.Gh -Branch $prodBranch -Sha $sha -Create }
    Write-Line ("Записал в {0} ({1}): коммит {2}. Разница с temp: https://github.com/{0}/compare/{3}...{1}" -f $Setup.Repo, $prodBranch, (Get-GitShort $sha), $Setup.Branch) 'Green'
}

function Get-ComConfigInfo {
    # Имя, синоним и версия основной конфигурации базы - внешним соединением (только чтение). Не вышло - Ok = $false.
    param([string]$BaseName, [string]$User, [string]$Password)
    $reader = {
        param([string]$Line, [string]$FakeScript, [string]$FakeFile)
        if ($FakeScript) { . $FakeScript; $connector = New-FakeComConnector $FakeFile }
        else { $connector = New-Object -ComObject V83.COMConnector }
        $connection = $null
        try {
            try { $connection = $connector.Connect($Line) }
            catch {
                $connectError = $_.Exception
                while ($null -ne $connectError.InnerException) { $connectError = $connectError.InnerException }
                throw ([string]$connectError.Message)
            }
            # Свойства - поздним связыванием (IDispatch), мимо PowerShell: у объектов 1С нет описания типов, и PowerShell
            # их свойства иногда не видит - отдаёт $null без ошибки (20.11.2026 так пришли пустые имя и версия типовой).
            # Подставной COM тестов - обычные объекты PowerShell.
            $get = {
                param($Object, [string]$Name)
                if ($null -eq $Object) { throw ("нет объекта, у которого брать «{0}»" -f $Name) }
                if (-not [Runtime.InteropServices.Marshal]::IsComObject($Object)) { return , ($Object.$Name) }
                $comType = [type]::GetType('System.__ComObject')
                if ($null -eq $comType) { $comType = $Object.GetType() }
                try { return , ($comType.InvokeMember($Name, [System.Reflection.BindingFlags]::GetProperty, $null, $Object, $null)) }
                catch {
                    $memberError = $_.Exception
                    while ($null -ne $memberError.InnerException) { $memberError = $memberError.InnerException }
                    throw ("{0}: {1}" -f $Name, [string]$memberError.Message)
                }
            }
            $metadata = & $get $connection 'Metadata'
            # Вызывающий код читает первую запись массива.
            return , @([pscustomobject]@{ Name = [string](& $get $metadata 'Name'); Synonym = [string](& $get $metadata 'Synonym'); Version = [string](& $get $metadata 'Version') })
        }
        finally {
            foreach ($comObject in @($connection, $connector)) {
                if ($null -ne $comObject -and [Runtime.InteropServices.Marshal]::IsComObject($comObject)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject) }
            }
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
        }
    }
    $call = Invoke-UiBackground -Script $reader -Arguments @((Get-ComConnectionLine $BaseName $User $Password), $script:FakeComScript, [string]$env:CI_FAKE_COM) `
        -Title ("Версия конфигурации {0}" -f $BaseName) -TimeoutSec $comTimeoutSec
    $message = $call.Error
    if ($Password -and $message) { $message = $message.Replace($Password, '***') }
    if (-not $call.Ok -or $null -eq $call.Result) {
        if (-not $message) { $message = 'внешнее соединение ничего не вернуло' }
        return [pscustomobject]@{ Ok = $false; Error = $message; Name = ''; Synonym = ''; Version = '' }
    }
    $info = @($call.Result)[0]
    $name = [string]$info.Name
    $version = [string]$info.Version
    # Пустые имя или версия - не прочитал, а не «версия пустая»: с пустой версией сравнение «та же, что в прошлый раз»
    # совпало бы и после обновления типовой.
    if (-not $name -or -not $version) {
        return [pscustomobject]@{ Ok = $false; Error = ("внешнее соединение вернуло пустые имя или версию конфигурации (имя «{0}», версия «{1}»)" -f $name, $version); Name = ''; Synonym = ''; Version = '' }
    }
    return [pscustomobject]@{ Ok = $true; Error = ''; Name = $name; Synonym = [string]$info.Synonym; Version = $version }
}

function Update-TypicalDump {
    # Основная конфигурация temp в файлы (без -Extension): есть прежняя выгрузка - только изменения (-update),
    # не вышло или нет её - целиком.
    param([string]$Dir)
    $timeout = 60 * [int](Get-Setting $cfg 'TypicalDumpTimeoutMin' 180)
    $hasDump = Test-Path -LiteralPath (Join-Path $Dir 'ConfigDumpInfo.xml')
    $command = @('/DumpConfigToFiles', ('"{0}"' -f $Dir))
    if ($hasDump) { $command += '-update' }
    else {
        if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    $result = Invoke-Designer -BaseName $script:TempBase -Command $command -LogName 'dump_typical.log' -TimeoutSec $timeout -Title ("Выгрузить типовую {0} в файлы" -f $script:TempBase)
    if ($result.ExitCode -ne 0 -and $hasDump -and -not $result.TimedOut) {
        Remove-Item -LiteralPath $Dir -Recurse -Force
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $result = Invoke-Designer -BaseName $script:TempBase -Command @('/DumpConfigToFiles', ('"{0}"' -f $Dir)) -LogName 'dump_typical.log' -TimeoutSec $timeout -Title ("Выгрузить типовую {0} в файлы целиком" -f $script:TempBase)
    }
    if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $Dir 'Configuration.xml'))) {
        throw ("типовая {0} в файлы не выгрузилась (код {1}): {2}" -f $script:TempBase, $result.ExitCode, $result.Text)
    }
}

function Get-TypicalReadme {
    param($Info, [string[]]$Big, [string]$ExtensionsRepo)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('# Типовая конфигурация {0} ({1}), версия {2}' -f $Info.Synonym, $Info.Name, $Info.Version))
    $lines.Add('')
    $lines.Add(('Гейт публикует снимок основной конфигурации базы `{0}` при первой выгрузке и при смене версии. Имя и версия этого снимка указаны в [Configuration.xml](Configuration.xml).' -f $script:TempBase))
    $lines.Add('')
    $where = 'в репозитории расширений'
    if ($ExtensionsRepo) { $where = '[в репозитории расширений](https://github.com/{0})' -f $ExtensionsRepo }
    $lines.Add(('Снимок предназначен для чтения. Доработки ведутся {0}. Основную конфигурацию базы обновляют файлом .cfu от 1С. Публикацией в эту ветку управляет гейт.' -f $where))
    $lines.Add('')
    $lines.Add('## Как найти изменение')
    $lines.Add('')
    $lines.Add('Выбери два коммита выгрузки в истории. Команда `git diff --stat <до> <после>` покажет состав изменений. Для модуля подставь его путь в `git diff <до> <после> -- <путь>`.')
    $lines.Add('')
    $lines.Add('## Состав снимка')
    $lines.Add('')
    $lines.Add('- Служебный файл конфигуратора `ConfigDumpInfo.xml` исключён при выгрузке.')
    if (@($Big).Count -gt 0) {
        $lines.Add('- Гейт исключил из этого снимка следующие файлы размером более 50 МиБ.')
        foreach ($path in @($Big)) { $lines.Add(('  - `{0}`' -f $path)) }
    }
    else { $lines.Add('- В этом снимке все файлы укладываются в порог гейта 50 МиБ.') }
    return ($lines -join "`n") + "`n"
}

function Invoke-GitTypical {
    # Типовая temp - в репозиторий TypicalRepo портативным git (через REST сотня тысяч файлов не пролезает). Версия
    # та же, что в прошлый раз, - ничего не делает; иначе вопрос, выгрузка в файлы, коммит поверх ветки, push.
    # Репозиторий git - отдельно от выгрузки (repo.git): конфигуратор может стереть выгрузку и выгрузить заново.
    $repo = [string](Get-Setting $cfg 'TypicalRepo' '')
    if (-not $repo) {
        $script:DeployBranchOutcome = 'skipped'
        Add-GateOperationLine -Context $script:DeployReport -Text 'Типовая не выгружалась: в профиле не задан TypicalRepo.'
        return
    }
    if ($repo -eq [string](Get-Setting $cfg 'ExtensionsRepo' '')) { throw 'TypicalRepo совпадает с ExtensionsRepo. Для выгрузки типовой нужен отдельный репозиторий.' }
    $branch = [string](Get-Setting $cfg 'TypicalBranch' 'main')
    if ($repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw ("TypicalRepo «{0}» - не в виде владелец/имя" -f $repo) }
    $typicalRoot = Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'GitDir' 'git'))) ($repo.Split('/')[1])
    New-Item -ItemType Directory -Path $typicalRoot -Force | Out-Null
    $statePath = Join-Path $typicalRoot 'typical.json'
    $state = [ordered]@{ repo = $repo; name = ''; version = ''; commit = ''; time = '' }
    if (Test-Path -LiteralPath $statePath) {
        try {
            $read = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            foreach ($name in @($state.Keys)) { if ($null -ne $read.PSObject.Properties[$name]) { $state[$name] = [string]$read.$name } }
        }
        catch { Write-RunLog ("git: {0} не прочитан: {1}" -f $statePath, $_.Exception.Message) }
    }
    if ($state['repo'] -ne $repo) { $state['version'] = ''; $state['commit'] = ''; $state['repo'] = $repo }
    Write-Host ''
    Write-Line ("Типовая {0} - в {1}: смотрю версию" -f $script:TempBase, $repo) 'Cyan'
    $info = Get-ComConfigInfo -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    if (-not $info.Ok) { Write-Line ("  версию конфигурации {0} не прочитал: {1}. Типовую не выгружаю." -f $script:TempBase, $info.Error) 'Yellow'; $script:DeployBranchOutcome = 'failed'; return }
    $title = '{0} ({1}) {2}' -f $info.Synonym, $info.Name, $info.Version
    if (-not $state['version'] -and $state['commit']) {
        # Коммит есть, а версии при нём нет: до 20.11.2026 версия могла прочитаться пустой (свойства COM 1С), выгрузка
        # и коммит при этом прошли. Версию того коммита - из его Configuration.xml (repo.git цел, даже если выгрузку
        # удалили): та же, что в temp, - дописываю её, выгрузку не повторяю. Другая или не прочиталась (temp могли
        # обновить после того запуска) - обычный путь: вопрос и выгрузка.
        $committed = ''
        $gitDir = Join-Path $typicalRoot 'repo.git'
        if (Test-Path -LiteralPath (Join-Path $gitDir 'HEAD')) {
            $git = Get-PortableGit -ToolsDir (Resolve-RootPath 'tools') -Exe ([string](Get-Setting $cfg 'GitExe' ''))
            $show = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $typicalRoot -Arguments @('show', ($state['commit'] + ':Configuration.xml')) -AllowFail
            if ($show.ExitCode -eq 0 -and $show.Output -match '<Version>([^<]*)</Version>') { $committed = $Matches[1].Trim() }
        }
        if ($committed -and $committed -eq $info.Version) {
            $state['name'] = $info.Name
            $state['version'] = $info.Version
            $state['time'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            [System.IO.File]::WriteAllText($statePath, (ConvertTo-Json -InputObject $state), $Utf8Bom)
            Write-Line ("  типовая {0}: в {1} коммит {2} записан без версии, в нём та же версия - дописал её, выгружать нечего." -f $title, $repo, (Get-GitShort $state['commit'])) 'Green'
            $script:DeployBranchOutcome = 'unchanged'
            return
        }
        $seen = $committed
        if (-not $seen) { $seen = 'не прочитал' }
        Write-Line ("  в {0} коммит {1} записан без версии; версия в нём - {2}, в {3} - {4}: выгружаю как новую." -f $repo, (Get-GitShort $state['commit']), $seen, $script:TempBase, $info.Version) 'Yellow'
    }
    if ($state['version'] -eq $info.Version -and $state['commit']) {
        Write-Line ("  типовая {0} уже в {1} (коммит {2}): выгружать нечего." -f $title, $repo, (Get-GitShort $state['commit'])) 'Green'
        $script:DeployBranchOutcome = 'unchanged'
        return
    }
    $question = "Выгрузить и типовую {0} в {1} (только для чтения агентами)? Первый раз долго: выгрузка в файлы и отправка около гигабайта, порядка часа." -f $title, $repo
    if ($state['version']) { $question = "Типовая в {0} обновилась: {1} -> {2}. Выгрузить новую версию в {3}?" -f $script:TempBase, $state['version'], $info.Version, $repo }
    $answer = Confirm-Ui -Question $question -Yes 'Выгрузить' -No 'Не сейчас'
    if (-not $answer) { Write-Line '  типовую не выгружаю: спрошу в следующий раз.'; $script:DeployBranchOutcome = 'cancelled'; return }
    # Токен - до выгрузки: выгрузка в файлы идёт долго, и без токена она пропала бы зря.
    $tokenFile = [string](Get-Setting $cfg 'GitHubTokenPassFile' '')
    if (-not $tokenFile) { throw 'нет токена GitHub: «Настройки - Обновление гейта и git», GitHubTokenPassFile' }
    $token = ([string](Get-PlainPassword $tokenFile)).Trim()
    $url = 'https://github.com/{0}.git' -f $repo
    if ($env:CI_FAKE_GIT_REMOTE) { $url = [string]$env:CI_FAKE_GIT_REMOTE; $token = '' }
    $git = Get-PortableGit -ToolsDir (Resolve-RootPath 'tools') -Exe ([string](Get-Setting $cfg 'GitExe' ''))
    Write-Line ("  git: {0}" -f $git)
    $dump = Join-Path $typicalRoot 'dump'
    # Место: выгрузка ERP в файлы - гигабайты и сотня тысяч файлов, плюс объекты git. Не хватит - не начинаю, иначе
    # кончится место на диске машины гейта (было: выгрузка вручную съела диск целиком).
    $hasDump = Test-Path -LiteralPath (Join-Path $dump 'ConfigDumpInfo.xml')
    $needGb = [double](Get-Setting $cfg 'TypicalMinFreeGB' 12)
    if ($hasDump) { $needGb = [Math]::Max(2, $needGb / 4) }
    $drive = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($typicalRoot)))
    $freeGb = [Math]::Round($drive.AvailableFreeSpace / 1GB, 1)
    if ($freeGb -lt $needGb) {
        Write-Line ("  на диске {0} свободно {1} ГБ, а выгрузке типовой нужно не меньше {2} ГБ (настройка TypicalMinFreeGB): не выгружаю. Освободи место или перенеси GitDir на другой диск." -f $drive.Name, $freeGb, $needGb) 'Yellow'
        $script:DeployBranchOutcome = 'unchanged'
        return
    }
    Write-Line ("  выгружаю типовую {0} в файлы: {1} (первый раз - надолго; на диске {2} свободно {3} ГБ)" -f $script:TempBase, $dump, $drive.Name, $freeGb)
    # Колонка шагов ci.exe: весь путь типовой виден заранее. Названия - заголовки операций ниже; шаг, которого не
    # было (коммит уже сделан прошлым запуском), останется «не выполнялся».
    Send-UiPlan -Operations -StepNames @(
        ('Выгрузить типовую {0} в файлы' -f $script:TempBase), 'Типовая: git fetch (что сейчас в GitHub)', 'Подготовить файлы к коммиту (git add)',
        'Типовая: git commit', 'Упаковать объекты перед отправкой (git repack)', 'Типовая: git push (отправка в GitHub)')
    Update-TypicalDump -Dir $dump
    # Конфигуратор может оставить повреждённый XML даже при наличии Configuration.xml.
    # Прочитать потоками до записи git-индекса. Пути с # и % передавать как файлы, а не URI.
    $xmlSettings = New-Object System.Xml.XmlReaderSettings
    $xmlSettings.XmlResolver = $null
    try {
        Get-ChildItem -LiteralPath $dump -Filter '*.xml' -Recurse -File -ErrorAction Stop | ForEach-Object {
            $xmlFile = $_.FullName
            $stream = [System.IO.File]::OpenRead($xmlFile)
            $reader = $null
            try {
                $reader = [System.Xml.XmlReader]::Create($stream, $xmlSettings)
                while ($reader.Read()) { }
            }
            catch { throw ("Не удалось прочитать XML выгрузки типовой {0}: {1}" -f $xmlFile, $_.Exception.Message) }
            finally {
                if ($null -ne $reader) { $reader.Dispose() }
                $stream.Dispose()
            }
        }
    }
    catch {
        $marker = Join-Path $dump 'ConfigDumpInfo.xml'
        if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force -ErrorAction Stop }
        throw
    }
    # Больше 50 МБ GitHub не любит (больше 100 МБ - не примет): такие файлы - мимо git, их список - в README.
    $dumpFull = [System.IO.Path]::GetFullPath($dump).TrimEnd('\', '/')
    $big = @(Get-ChildItem -LiteralPath $dump -Recurse -File | Where-Object { $_.Length -gt 50MB } | ForEach-Object { $_.FullName.Substring($dumpFull.Length + 1).Replace('\', '/') } | Sort-Object)
    [System.IO.File]::WriteAllText((Join-Path $dump 'README.md'), (Get-TypicalReadme -Info $info -Big $big -ExtensionsRepo ([string](Get-Setting $cfg 'ExtensionsRepo' ''))), (New-Object System.Text.UTF8Encoding($false)))
    $gitDir = Join-Path $typicalRoot 'repo.git'
    if (-not (Test-Path -LiteralPath (Join-Path $gitDir 'HEAD'))) { $null = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('init', '--quiet') }
    $exclude = Join-Path (Join-Path $gitDir 'info') 'exclude'
    New-Item -ItemType Directory -Path (Split-Path -Parent $exclude) -Force | Out-Null
    [System.IO.File]::WriteAllText($exclude, ((@('# Пишет гейт: служебный файл конфигуратора и файлы больше 50 МБ.', '/ConfigDumpInfo.xml') + @($big | ForEach-Object { '/' + $_ })) -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))
    # Коммит - поверх того, что сейчас в ветке на GitHub (её могли двигать не отсюда); пустой репозиторий - первый коммит.
    $fetch = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('fetch', '--depth', '1', '--no-tags', $url, $branch) -Token $token -TimeoutSec 3600 -AllowFail -Title 'Типовая: git fetch (что сейчас в GitHub)'
    if ($fetch.ExitCode -eq 0) {
        $remoteSha = (Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('rev-parse', 'FETCH_HEAD')).Output.Trim()
        $null = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('update-ref', 'HEAD', $remoteSha)
    }
    elseif ($fetch.Output -notmatch "couldn't find remote ref") { throw ("git fetch из {0}: {1}" -f $repo, (@($fetch.Output -split "`r?`n" | Where-Object { $_ } | Select-Object -Last 2) -join ' | ')) }
    # index.lock от оборванного git (таймаут, остановка, снятый процесс): с ним «git add» не начинается. Убирается,
    # только если с этим репозиторием сейчас не работает другой git.
    $indexLock = Join-Path $gitDir 'index.lock'
    if (Test-Path -LiteralPath $indexLock) {
        $busy = @()
        try { $busy = @(Get-CimInstance Win32_Process -Filter "name='git.exe'" -ErrorAction Stop | Where-Object { ([string]$_.CommandLine).Contains($gitDir) }) } catch { $busy = @() }
        if ($busy.Count -gt 0) { throw ("с репозиторием типовой уже работает другой git (процесс {0}): дождись его или сними" -f $busy[0].ProcessId) }
        Remove-Item -LiteralPath $indexLock -Force
        Write-Line '  убрал index.lock от прошлого оборванного запуска'
    }
    # Файлы - сразу в один pack, а не объект на файл (core.bigFileThreshold=1: «большим» считается любой файл, такие
    # git пишет в pack потоком). Объект на файл - это двести тысяч мелких файлов в repo.git, и каждый проверяет
    # антивирус при записи и при чтении: первая выгрузка 19.11.2026 упаковывала их часами. В таком pack нет
    # дельта-сжатия - его делает пережатие перед первой отправкой (ниже), уже из одного файла.
    Write-Line '  складываю в git: сотня тысяч файлов - в первый раз десятки минут'
    $null = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('add', '-A') -TimeoutSec 14400 -Title 'Подготовить файлы к коммиту (git add)' -Config @('core.bigFileThreshold=1')
    $staged = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('diff', '--cached', '--quiet') -AllowFail
    $hasHead = ((Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('rev-parse', '--verify', '--quiet', 'HEAD') -AllowFail).ExitCode -eq 0)
    if ($staged.ExitCode -eq 0 -and $fetch.ExitCode -eq 0) {
        $state['commit'] = (Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('rev-parse', 'HEAD')).Output.Trim()
        Write-Line ("  в {0} уже ровно это: коммит {1}" -f $repo, (Get-GitShort $state['commit'])) 'Green'
    }
    else {
        if ($staged.ExitCode -eq 0 -and $hasHead) {
            # Коммит сделан прошлым запуском, который оборвался до отправки (таймаут, остановка): второй раз
            # коммитить нечего («nothing to commit»), остаётся отправить.
            Write-Line '  коммит уже сделан прошлым запуском: остаётся отправить'
        }
        else {
            $messageFile = Join-Path $typicalRoot 'commit-message.txt'
            [System.IO.File]::WriteAllText($messageFile, ("Типовая {0} из {1}`n`nВыгрузка в файлы конфигуратором, {2}. Файлов больше 50 МБ мимо git: {3}.`n" -f $title, $script:TempBase, (Get-Date).ToString('dd.MM.yyyy HH:mm'), @($big).Count), (New-Object System.Text.UTF8Encoding($false)))
            $null = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('commit', '--quiet', '--no-verify', '-F', $messageFile) -TimeoutSec 7200 -Title 'Типовая: git commit'
        }
        # Упаковка - до отправки: всё в один pack, отправка берёт его готовым. Первая отправка (в хранилище ещё пусто) -
        # с пересчётом дельта-сжатия (-f): после add оно не делалось, без него pack втрое больше. Дальше - без -f:
        # пересчитывать всю типовую ради нескольких тысяч изменённых файлов незачем. Не вышло - отправка упакует сама.
        $repackArgs = @('repack', '-a', '-d', '-q')
        if ($fetch.ExitCode -ne 0) { $repackArgs = @('repack', '-a', '-d', '-f', '-q') }
        $null = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments $repackArgs -TimeoutSec 14400 -AllowFail -Title 'Упаковать объекты перед отправкой (git repack)'
        Write-Line ("  отправляю в {0} (ветка {1}; первый раз - надолго)" -f $repo, $branch)
        $null = Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('push', '--no-verify', $url, ('HEAD:refs/heads/' + $branch)) -Token $token -TimeoutSec 14400 -Title 'Типовая: git push (отправка в GitHub)'
        $state['commit'] = (Invoke-GitCli -Git $git -GitDir $gitDir -WorkTree $dump -Arguments @('rev-parse', 'HEAD')).Output.Trim()
        Write-Line ("Типовая {0} - в {1}: коммит {2}, https://github.com/{1}" -f $title, $repo, (Get-GitShort $state['commit'])) 'Green'
    }
    if (@($big).Count -gt 0) { Write-Line ("  мимо git (больше 50 МБ): {0}" -f (@($big) -join ', ')) 'Yellow' }
    # Место после: выгрузку - долой, если не держим (объекты git уже сжаты перед отправкой).
    if (-not [bool](Get-Setting $cfg 'TypicalKeepDump' $false)) {
        Remove-Item -LiteralPath $dump -Recurse -Force -ErrorAction SilentlyContinue
        Write-Line '  выгрузку в файлы удалил (TypicalKeepDump выключен): следующая версия выгрузится целиком'
    }
    $state['name'] = $info.Name
    $state['version'] = $info.Version
    $state['time'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    [System.IO.File]::WriteAllText($statePath, (ConvertTo-Json -InputObject $state), $Utf8Bom)
}

function Save-GitLoadedObjects {
    # Сохраняет пообъектно, что сам гейт уже успел загрузить в temp в этом прогоне (если отката не было).
    # Для обработок пишем SHA-256 бинарного файла и отпечаток исходников в Git, для расширений - загруженный коммит.
    param($Setup, $State, [string]$RunDir, [string]$RunId, [string]$Commit, [hashtable]$HeadFiles, $ToLoad, $Verdict = $null, [switch]$SkipExtensions, [string]$KitDir = '')
    if (-not $Commit) { return }
    $uiStopRequested = [bool]((Get-Variable -Name UiStopState -ValueOnly -ErrorAction SilentlyContinue) -and ($UiStopState.Stopping -or ($UiStopState.Path -and [IO.File]::Exists($UiStopState.Path))))
    $rollbackLogs = @(Get-ChildItem -LiteralPath $RunDir -Filter 'rollback_*.log' -File -ErrorAction SilentlyContinue)
    if ($rollbackLogs.Count -gt 0) { return }
    $items = @()
    $processings = @()
    if ($null -ne $Verdict) {
        $verdictRun = [string](Get-UiField $Verdict 'runId' '')
        if ($verdictRun -and $verdictRun -ne $RunId) { return }
        $decision = [string](Get-UiField $Verdict 'kitDecision' '')
        if ($decision -eq 'rolledBack' -or $decision -eq 'rollbackFailed') { return }
        if ($null -ne $Verdict.PSObject.Properties['kitItems']) { $items = @($Verdict.kitItems | Where-Object { $null -ne $_ }) }
        if ($null -ne $Verdict.PSObject.Properties['kitProcessings']) { $processings = @($Verdict.kitProcessings | Where-Object { $null -ne $_ }) }
    }
    else {
        $resumeFile = Join-Path $RunDir 'resume.json'
        if (-not (Test-Path -LiteralPath $resumeFile)) { return }
        try {
            $resume = [System.IO.File]::ReadAllText($resumeFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $resumeRun = [string](Get-UiField $resume 'runId' '')
            if ($resumeRun -and $resumeRun -ne $RunId) { return }
            $kit = Get-UiField $resume 'kit' $null
            if ($null -eq $kit) { return }
            $items = @((Get-UiField $kit 'items' @()) | Where-Object { $null -ne $_ })
            $processings = @((Get-UiField $kit 'processings' @()) | Where-Object { $null -ne $_ })
        }
        catch { Write-RunLog ("git: resume.json прогона {0} не прочитан: {1}" -f $RunId, $_.Exception.Message); return }
    }
    if (-not $State.Contains('loadedExtensions') -or $null -eq $State['loadedExtensions']) { $State['loadedExtensions'] = [hashtable]::new([StringComparer]::Ordinal) }
    if (-not $State.Contains('loadedProcessings') -or $null -eq $State['loadedProcessings']) { $State['loadedProcessings'] = [hashtable]::new([StringComparer]::Ordinal) }
    $wantedExt = @{}
    $wantedProc = @()
    if ($null -ne $ToLoad) {
        foreach ($entry in $ToLoad) {
            if ($null -eq $entry) { continue }
            if ($entry.Kind -eq 'extension') { $wantedExt[[string]$entry.Name] = $true }
            elseif ($entry.Kind -eq 'processing') { $wantedProc += $entry }
        }
    }
    $checkedExtensions = $null
    if ($null -ne $Verdict) {
        $cs = Get-UiField $Verdict 'checkedState' $null
        if ($null -ne $cs -and [bool](Get-UiField $cs 'ok' $false)) { $checkedExtensions = Get-UiField $cs 'extensions' $null }
    }
    else {
        $csFile = Join-Path $RunDir 'checked-state.json'
        if (Test-Path -LiteralPath $csFile) {
            try {
                $cs = [System.IO.File]::ReadAllText($csFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                if ($null -ne $cs -and [bool](Get-UiField $cs 'ok' $false)) { $checkedExtensions = Get-UiField $cs 'extensions' $null }
            }
            catch { Write-RunLog ("git: checked-state.json прогона {0} не прочитан: {1}" -f $RunId, $_.Exception.Message) }
        }
    }
    $changed = $false
    if (-not $SkipExtensions) {
        foreach ($item in $items) {
            if (-not [bool](Get-UiField $item 'loaded' $false)) { continue }
            $name = [string](Get-UiField $item 'name' '')
            if (-not $name -or -not $wantedExt.ContainsKey($name)) { continue }
            $extHash = [string](Get-UiField $item 'loadedHash' '')
            if (-not $extHash -and $null -ne $checkedExtensions) {
                $extEntry = Get-UiField $checkedExtensions $name $null
                if ($null -ne $extEntry) { $extHash = [string](Get-UiField $extEntry 'hash' '') }
            }
            $extRecord = @{ commit = $Commit; sourcePrint = (Get-GitFolderPrint $HeadFiles ('extensions/' + $name + '/')) }
            if ($extHash) {
                $extRecord['hash'] = $extHash
                $extDumpSha = ''
                if (-not $uiStopRequested) {
                    $extDumpDir = Join-Path (Join-Path $Setup.Work 'extensions') $name
                    try {
                        $postDump = Update-DumpDir -BaseName $script:TempBase -Extension $name -Dir $extDumpDir
                        if ($postDump.Ok) {
                            $postFiles = @{}
                            $extPrefix = 'extensions/' + $name + '/'
                            Add-GitSnapshotFiles -Files $postFiles -Dir $postDump.Dir -Prefix $extPrefix
                            if ($postFiles.Count -gt 0) {
                                $postShas = @{}
                                foreach ($postPath in $postFiles.Keys) { $postShas[$postPath] = Get-GitBlobSha ([System.IO.File]::ReadAllBytes($postFiles[$postPath])) }
                                $extDumpSha = Get-GitTextSha256 (Get-GitFolderPrint $postShas $extPrefix)
                            }
                        }
                    }
                    catch {
                        Write-RunLog ("git: контрольный дамп расширения {0} после загрузки не снят: {1}" -f $name, $_.Exception.Message)
                    }
                }
                if ($extDumpSha) {
                    $extRecord['dumpSha256'] = $extDumpSha
                }
            }
            $extRecord['updatedUtc'] = [DateTime]::UtcNow.ToString('o')
            $State['loadedExtensions'][$name] = $extRecord
            if ($State.Contains('loadedCleared') -and $null -ne $State['loadedCleared']) {
                [void]$State['loadedCleared'].Remove('ext:' + $name)
            }
            $changed = $true
        }
    }
    $gitCards = $null
    $procCacheUpdates = @{}
    foreach ($proc in $processings) {
        if (-not [bool](Get-UiField $proc 'loaded' $false)) { continue }
        $sha = ([string](Get-UiField $proc 'loadedSha256' '')).ToLowerInvariant()
        $cardJson = [string](Get-UiField $proc 'registeredCard' '')
        if ($sha -notmatch '^[0-9a-f]{64}$' -and $cardJson) {
            try {
                $cardObj = ConvertFrom-Json -InputObject $cardJson
                $fh = [string](Get-UiField $cardObj 'fileHash' '')
                if ($fh -cmatch '^sha256:([0-9a-fA-F]{64})$') { $sha = $Matches[1].ToLowerInvariant() }
            }
            catch { }
        }
        if ($sha -notmatch '^[0-9a-f]{64}$') { continue }
        $folder = [string](Get-UiField $proc 'folder' '')
        $ref = [string](Get-UiField $proc 'ref' '')
        if (-not $folder) {
            $procName = [string](Get-UiField $proc 'name' '')
            $match = @($wantedProc | Where-Object { ($ref -and $_.Ref -eq $ref) -or ($procName -and $_.Name -eq $procName) } | Select-Object -First 1)
            if ($match.Count -gt 0) { $folder = [string]$match[0].Name }
        }
        if (-not $folder) { continue }
        $prefix = 'processings/' + $folder + '/'
        $sourcePrint = Get-GitFolderPrint $HeadFiles $prefix -DumpOnly
        if (-not $sourcePrint -and -not $HeadFiles.ContainsKey(('binaries/' + $folder + '/' + [string](Get-UiField $proc 'fileName' '')))) { continue }
        $record = @{ commit = $Commit; ref = $ref; sha256 = $sha; sourcePrint = $sourcePrint }
        $record['version'] = [string](Get-UiField $proc 'newVersion' '')
        if ($cardJson) {
            $row = ConvertFrom-Json -InputObject $cardJson
            if ($row.ref -eq $ref -and $row.fileHash -ceq ('sha256:' + $sha)) {
                $row.folder = $folder
                $record['version'] = [string]$row.version
                $record['card'] = Get-GitCardFingerprint $row
                $record['cardJson'] = [string](ConvertTo-Json -InputObject $row -Compress -Depth 5)
            }
        }
        if (-not $uiStopRequested -and ($record['cardJson'] -or $record['version']) -and $HeadFiles.ContainsKey('processings/manifest.json')) {
            if ($null -eq $gitCards) { $gitCards = Read-GitCardRows (Get-GhBlob $Setup.Gh $HeadFiles['processings/manifest.json']) }
            if ($gitCards.Contains($ref)) {
                $record['gitCardJson'] = [string](ConvertTo-Json -InputObject $gitCards[$ref] -Compress -Depth 5)
                $record['gitVersion'] = [string](Get-UiField $gitCards[$ref] 'version' '')
            }
        }
        $record['updatedUtc'] = [DateTime]::UtcNow.ToString('o')
        $State['loadedProcessings'][$folder] = $record
        if ($State.Contains('loadedCleared') -and $null -ne $State['loadedCleared']) {
            [void]$State['loadedCleared'].Remove('proc:' + $folder)
        }
        $changed = $true
        # Прогреваем work\processings и processings.cache.json исходниками из комплекта для только что загруженной обработки:
        # при следующем GitImport, если SHA-256 бинарника в temp не изменился, Конфигуратор не будет тратить ~1 мин на её повторную выгрузку.
        if ($KitDir -and $sourcePrint) {
            $srcDir = Join-Path $KitDir $folder
            if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) { $srcDir = Join-Path $KitDir ('epf_' + $folder) }
            if (Test-Path -LiteralPath $srcDir -PathType Container) {
                $objName = [string](Get-UiField $proc 'objectName' '')
                if (-not $objName) { $objName = ($folder -split '~', 2)[0] }
                if (Test-Path -LiteralPath (Join-Path $srcDir ($objName + '.xml')) -PathType Leaf) {
                    $procCacheUpdates[$folder] = @{ SourceDir = $srcDir; Sha = $sha }
                }
            }
        }
    }
    if ($procCacheUpdates.Count -gt 0 -and $Setup.Work) {
        try {
            $procWorkRoot = Join-Path $Setup.Work 'processings'
            $cachePath = Join-Path $Setup.Work 'processings.cache.json'
            New-Item -ItemType Directory -Path $procWorkRoot -Force | Out-Null
            $procCache = [ordered]@{}
            if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
                $existing = [System.IO.File]::ReadAllText($cachePath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                foreach ($p in $existing.PSObject.Properties) { $procCache[$p.Name] = [string]$p.Value }
            }
            foreach ($folder in $procCacheUpdates.Keys) {
                $upd = $procCacheUpdates[$folder]
                $dstDir = Join-Path $procWorkRoot $folder
                if (Test-Path -LiteralPath $dstDir) { Remove-Item -LiteralPath $dstDir -Recurse -Force }
                Copy-Item -LiteralPath $upd.SourceDir -Destination $dstDir -Recurse -Force
                $dashHash = (($upd.Sha.ToUpperInvariant() -replace '(.{2})(?=.)', '$1-'))
                $procCache[$folder] = '{0}|{1}' -f $dashHash, $script:V8
            }
            [System.IO.File]::WriteAllText($cachePath, (ConvertTo-Json -InputObject $procCache), $Utf8Bom)
            Write-RunLog ("git: кэш выгрузки обработок обновлён после загрузки ({0} шт.)" -f $procCacheUpdates.Count)
        }
        catch { Write-RunLog ("git: не обновил кэш выгрузки обработок: {0}" -f $_.Exception.Message) }
    }
    if ($changed) { Save-GitState $Setup $State -LocalOnly:$uiStopRequested }
}

function Set-GitLoaded {
    # Сюда попадаем после сверки или завершённой загрузки. Оператор подтвердил замену либо коммит PR уже в main.
    param($Setup, $State, [string]$Commit, [string]$Run, $Snapshot = $null)
    $uiStopRequested = [bool]((Get-Variable -Name UiStopState -ValueOnly -ErrorAction SilentlyContinue) -and ($UiStopState.Stopping -or ($UiStopState.Path -and [IO.File]::Exists($UiStopState.Path))))
    $beforeJson = Get-GitStateComparableJson $State
    $sameCommitLoad = ([string]$State['commit'] -ceq $Commit -and [string]$State['how'] -ceq 'load')
    $State['commit'] = $Commit
    $State['how'] = 'load'
    if ($Run -or -not $sameCommitLoad) { $State['run'] = $Run }
    if ($null -ne $Snapshot) { [void](Sync-GitStateActionDone -State $State -Snapshot $Snapshot) }
    $keptExt = [hashtable]::new([StringComparer]::Ordinal)
    $dropUtc = [DateTime]::UtcNow.ToString('o')
    if ($State.Contains('loadedExtensions') -and $null -ne $State['loadedExtensions']) {
        foreach ($extName in @($State['loadedExtensions'].Keys)) {
            $rec = $State['loadedExtensions'][$extName]
            if ($null -ne $rec -and ($rec -is [System.Collections.IDictionary]) -and [string]$rec['hash']) {
                $keptExt[$extName] = $rec
            }
            else {
                if (-not $State.Contains('loadedCleared') -or $null -eq $State['loadedCleared']) {
                    $State['loadedCleared'] = [hashtable]::new([StringComparer]::Ordinal)
                }
                $State['loadedCleared']['ext:' + $extName] = $dropUtc
            }
        }
    }
    $State['loadedExtensions'] = $keptExt
    if ([string]$State['pendingCommit']) {
        foreach ($name in @('pendingBranch', 'pendingUrl', 'pendingCommit')) { $State[$name] = '' }
        $State['pendingNumber'] = 0
    }
    if (-not (Test-Path -LiteralPath $Setup.StatePath) -or (Get-GitStateComparableJson $State) -cne $beforeJson) {
        Save-GitState $Setup $State -LocalOnly:$uiStopRequested
    }
}

if ($Delivery) {
    # Приёмка поставок (раздел 5.26): свой файл, подключается точкой - пользуется функциями git этого скрипта.
    if (-not $DeliveryUnattended -and -not (Test-UiCanAsk)) { throw 'приёмку поставок с вопросами - из консоли или ci.exe; без человека - deploy.ps1 -Delivery -DeliveryUnattended' }
    . (Join-Path $Root 'github.ps1')
    . (Join-Path $Root 'delivery.ps1')
    $deliveryCode = Invoke-Delivery -Unattended:$DeliveryUnattended -OnlyId $DeliveryId
    Set-DeployReportResult $(if ($deliveryCode -ne 0) { 'failed' } else { 'completed' })
    exit $deliveryCode
}

if ($ErpUpdateTemp -and $ErpUpdateProd) { throw '-ErpUpdateTemp и -ErpUpdateProd вместе не задаются' }
if ($ErpUpdateTemp -or $ErpUpdateProd) {
    if (-not $ErpUpdateUnattended -and -not (Test-UiCanAsk)) { throw 'обновление типовой конфигурации запускается из консоли или ci.exe (без человека - с ключом -ErpUpdateUnattended)' }
    . (Join-Path $Root 'github.ps1')
    . (Join-Path $Root 'erp-update.ps1')
    $erpCode = if ($ErpUpdateTemp) { Invoke-ErpUpdateTemp -KitName $ErpUpdateKit -Unattended:$ErpUpdateUnattended } else { Invoke-ErpUpdateProd -KitName $ErpUpdateKit -Unattended:$ErpUpdateUnattended }
    Set-DeployReportResult $(if ($erpCode -ne 0) { 'failed' } else { 'completed' })
    exit $erpCode
}

if ($GitExport -or $GitImport -or $GitProd -or $GitTypical) {
    if (-not $GitUnattended -and -not (Test-UiCanAsk)) { throw 'выгрузить в git и загрузить из git можно только из консоли или ci.exe (без человека - deploy.ps1 -GitImport -GitUnattended)' }
    if ($GitUnattended -and ($GitProd -or $GitTypical)) { throw 'снимок рабочей и типовую в git без человека пока не выгружаю: запусти из меню' }
    if ($GitUnattended -and $GitExport) { throw 'выгрузка в git без человека не бывает: первую выгрузку и выбор делает человек' }
    . (Join-Path $Root 'github.ps1')
    if ($GitTypical) {
        Invoke-GitTypical
        Set-DeployReportResult $script:DeployBranchOutcome
        exit 0
    }
    $gitSetup = Get-GitSetup
    $gitState = Read-GitState $gitSetup
    if ($GitProd) {
        Write-UiSection ("СНИМОК ВНЕШНИХ ОБРАБОТОК {0} В GIT ({1}, ветка {2})" -f $script:ProdBase, $gitSetup.Repo, [string](Get-Setting $cfg 'ExtensionsProdBranch' 'prod'))
        Invoke-GitProdSnapshot -Setup $gitSetup
        Set-DeployReportResult $script:DeployBranchOutcome
        exit 0
    }
    if ($GitExport) {
        Write-UiSection ("ВЫГРУЗИТЬ {0} В GIT ({1}, {2})" -f $script:TempBase, $gitSetup.Repo, $gitSetup.Branch)
        Invoke-GitExport -Setup $gitSetup -State $gitState
        # Типовая - туда же, если задан TypicalRepo и её версия изменилась (после обновления типовой).
        Set-DeployReportResult $script:DeployBranchOutcome
        if ($null -ne $script:DeployReport -and (Get-Setting $cfg 'TypicalRepo' '')) {
            $script:DeployReport = Start-GateOperationReport -Operation 'git-typical' -Config $reportConfig
        }
        else { $script:DeployReport = $null }
        $script:DeployBranchOutcome = 'completed'
        Invoke-GitTypical
        Set-DeployReportResult $script:DeployBranchOutcome
        exit 0
    }
    Write-UiSection ("ЗАГРУЗИТЬ ИЗ GIT В {0} ({1}, {2})" -f $script:TempBase, $gitSetup.Repo, $gitSetup.Branch)
    $gitCode = Invoke-GitImport -Setup $gitSetup -State $gitState -Unattended:$GitUnattended -ExpectCommit $GitCommit
    $importOutcome = [string]$script:GitImportLast.outcome
    $importNote = $script:GitImportLast.note
    if ($script:DeployBranchOutcome -eq 'cancelled') {
        $importOutcome = 'cancelled'
        $importNote = 'Отмена загрузки из git.'
    }
    $importNames = @{ drift = 'pull-request'; cancel = 'cancelled'; same = 'unchanged'; rolledback = 'rolled-back' }
    if ($importNames.ContainsKey($importOutcome)) { $importOutcome = $importNames[$importOutcome] }
    if ($null -ne $script:DeployReport -and $importOutcome -in @('pull-request', 'pending') -and $gitState['pendingNumber']) {
        # Конфликт подтверждает только GitHub для этого PR. Неизвестный статус оставляет исход ветки или ожидания.
        try {
            $pull = Get-GhPull -Gh $gitSetup.Gh -Number ([int]$gitState['pendingNumber'])
            if ($pull.State -eq 'open' -and $pull.Mergeable -eq $false) {
                Add-GateOperationLine -Context $script:DeployReport -Text ('Конфликт слияния PR #{0}: {1}' -f $pull.Number, $pull.Url)
                $importOutcome = 'conflict'
            }
        } catch { Add-GateOperationLine -Context $script:DeployReport -Text ('Статус слияния PR не прочитан: ' + $_.Exception.Message) }
    }
    Set-DeployReportResult $importOutcome -Text ('{0}. Коммит {1}, прогон {2}, код {3}.' -f $importNote, $script:GitImportLast.commit, $script:GitImportLast.run, $gitCode)
    exit $gitCode
}

#endregion

#region Подготовленное обновление рабочей

# Обновление в два приёма. «Подготовить» (-Prepare): резервные копии, взять из temp и загрузить новые версии
# расширений в конфигурацию рабочей базы - без обновления конфигурации БД, без блокировок и без завершения сеансов:
# пользователи работают на прежних, применённых версиях. «Обновить подготовленным» (-ApplyPrepared): сеансы,
# блокировки, обновление конфигурации БД, внешние обработки, проверки, отчёт. «Отменить подготовку»
# (-CancelPrepared): конфигурации расширений рабочей возвращаются к применённым. Что подготовлено - в
# deploy\prepared.json (пути полные); файлы - в папке запуска подготовки. Пока подготовка есть, одним проходом
# и откатом рабочую не трогаем: резервная копия сняла бы загруженную, а не применённую версию.
if (@(@($Prepare, $ApplyPrepared, $CancelPrepared, $Rollback) | Where-Object { $_ }).Count -gt 1) { throw 'ключи -Prepare, -ApplyPrepared, -CancelPrepared и -Rollback - по одному за запуск' }
$preparedPath = Join-Path $deployRoot 'prepared.json'
$preparedRunId = ''
$preparedWhen = ''

function Read-PreparedState {
    # Подготовленное обновление рабочей или $null, если его нет.
    if (-not (Test-Path -LiteralPath $preparedPath)) { return $null }
    try {
        $state = [System.IO.File]::ReadAllText($preparedPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
        if (-not $state -or -not $state.PSObject.Properties['base']) { throw 'отсутствует запись о базе' }
        return $state
    }
    catch { throw ("подготовленное обновление не читается ({0}): {1}" -f $preparedPath, $_.Exception.Message) }
}

function Get-PreparedItems {
    # Расширения подготовки для отмены: Name, Status, Backup (полный путь или пусто).
    param($State)
    foreach ($item in @(Get-JsonValue $State 'extensions' @())) {
        [pscustomobject]@{ Name = [string](Get-JsonValue $item 'name' ''); Status = [string](Get-JsonValue $item 'status' ''); Backup = [string](Get-JsonValue $item 'backup' '') }
    }
}

function Get-PreparedText {
    # «Адаптация (1.0 -> 2.0), Доработки (3 -> 4)»
    param($State)
    $parts = @(foreach ($item in @(Get-JsonValue $State 'extensions' @())) {
            '{0} ({1} -> {2})' -f (Get-JsonValue $item 'name' ''), (Get-NonEmpty ([string](Get-JsonValue $item 'oldVersion' '')) 'нет'), (Get-NonEmpty ([string](Get-JsonValue $item 'newVersion' '')) '?')
        })
    return ($parts -join ', ')
}

function Get-PreparedRollbackFailedText {
    # Применение подготовки откатилось не полностью (#10): что вернулось, что нет и что делать. Пусто - не было.
    param($State)
    $failure = Get-JsonValue $State 'rollbackFailed' $null
    if ($null -eq $failure) { return '' }
    $items = @(Get-JsonValue $failure 'items' @()) -join '; '
    if (-not $items) { $items = 'по элементам - в журнале запуска' }
    return ("откат обновления подготовленным {0} (запуск {1}) прошёл не полностью: {2}. Рабочая частично на новых версиях, новые изменения не начинаю. Для восстановления выбери «Откатить изменения выпуска» и проверь список объектов, журнал - deploy\{1}" -f $script:ProdBase, (Get-JsonValue $failure 'run' '?'), $items)
}

function Set-PreparedRollbackFailed {
    # Неполный откат обновления подготовленным: prepared.json остаётся и получает отметку с итогом по элементам.
    param([string[]]$Items)
    $state = Read-PreparedState
    if ($null -eq $state) { return }
    $state | Add-Member -NotePropertyName rollbackFailed -NotePropertyValue ([ordered]@{ run = (Split-Path -Leaf $script:RunDir); at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); items = @($Items) }) -Force
    $next = $preparedPath + '.tmp'
    [System.IO.File]::WriteAllText($next, (ConvertTo-Json -InputObject $state -Depth 6), $Utf8Bom)
    [System.IO.File]::Replace($next, $preparedPath, [System.Management.Automation.Language.NullString]::Value)
    Write-RunLog ("Подготовка отмечена: откат прошёл не полностью ({0})" -f (@($Items) -join '; '))
}

function Get-PreparedBusyText {
    param([string]$What, $State)
    $failedText = Get-PreparedRollbackFailedText $State
    if ($failedText) { return ("{0} сейчас нельзя: {1}" -f $What, $failedText) }
    return ("{0} сейчас нельзя: есть подготовленное обновление от {1} ({2}) - в конфигурацию {3} загружены новые версии, не применённые. Сначала «Обновить рабочую подготовленным» или «Отменить подготовку»." -f $What, (Get-JsonValue $State 'timeText' '?'), (Get-PreparedText $State), $script:ProdBase)
}

function Save-PreparedState {
    # deploy\prepared.json: что загружено в конфигурацию рабочей и не применено. Хеш рабочей читается после
    # загрузки: по нему «Обновить подготовленным» увидит, что рабочую с тех пор меняли.
    param([object[]]$Entries, [bool]$Partial, $TempStates, [string]$GateRun, [bool]$ReadProd = $true)
    # ReadProd = $false - не читать: до загрузки хеш ещё не тот, а когда внешнее соединение не отвечает,
    # каждая попытка - минута ожидания впустую.
    $prodNow = $null
    if ($ReadProd) { $prodNow = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword }
    $items = @(foreach ($entry in $Entries) {
            $oldVersion = [string]$entry.ProdVersion
            if (-not $oldVersion -and $entry.OldDir -and (Test-Path -LiteralPath $entry.OldDir)) { $oldVersion = [string](Get-ExtensionVersion $entry.OldDir) }
            $newVersion = [string]$entry.TempVersion
            if (-not $newVersion -and $entry.NewDir -and (Test-Path -LiteralPath $entry.NewDir)) { $newVersion = [string](Get-ExtensionVersion $entry.NewDir) }
            $tempHash = ''
            if ($null -ne $TempStates -and $TempStates.Ok -and $TempStates.Items.ContainsKey($entry.Name)) { $tempHash = [string]$TempStates.Items[$entry.Name].Hash }
            $prodHash = ''
            if ($null -ne $prodNow -and $prodNow.Ok -and $prodNow.Items.ContainsKey($entry.Name)) { $prodHash = [string]$prodNow.Items[$entry.Name].Hash }
            [ordered]@{ name = [string]$entry.Name; status = [string]$entry.Status; oldVersion = $oldVersion; newVersion = $newVersion
                backup = [string]$entry.Backup; newFile = [string]$entry.NewFile; oldDir = [string]$entry.OldDir; newDir = [string]$entry.NewDir
                tempHash = $tempHash; prodHash = $prodHash }
        })
    $state = [ordered]@{
        runId      = $runId
        timeText   = (Get-Date).ToString('dd.MM.yyyy HH:mm')
        base       = $script:ProdBase
        target     = $deployTarget.Identity
        tempBase   = $script:TempBase
        user       = $env:USERNAME
        partial    = $Partial
        gate       = $GateRun
        actionsHash = [string](Get-JsonValue (Get-JsonValue $lastVerdict 'verifiedActions' $null) 'sha256' '')
        extensions = $items
    }
    $next = $preparedPath + '.tmp'
    [System.IO.File]::WriteAllText($next, (ConvertTo-Json -InputObject $state -Depth 5), $Utf8Bom)
    if ([System.IO.File]::Exists($preparedPath)) { [System.IO.File]::Replace($next, $preparedPath, [System.Management.Automation.Language.NullString]::Value) }
    else { [System.IO.File]::Move($next, $preparedPath) }
    Write-RunLog ("Подготовка записана: {0}" -f $preparedPath)
}

function Undo-PreparedExtensions {
    # Возвращает конфигурации расширений рабочей к применённым версиям, в обратном порядке: загружается резервная
    # копия, снятая до загрузки (она и есть применённая версия). Новое расширение (в рабочей его не было)
    # удаляется по имени. Конфигурация БД не обновляется, блокировки и сеансы не трогаются. Items - записи
    # с Name, Status, Backup. Команды - только те, что и при обновлении: «возврат к конфигурации БД»
    # (/RollbackCfg) для расширения на рабочей не проверен и здесь не используется.
    param([object[]]$Items)
    $ok = $true
    $list = @($Items)
    [array]::Reverse($list)
    foreach ($item in $list) {
        $name = [string]$item.Name
        $backup = [string]$item.Backup
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/LoadCfg', ('"{0}"' -f $backup), '-Extension', $name) `
                -LogName ("unprepare_load_{0}.log" -f $name) -TimeoutSec $timeoutLoadSec -Title ("Отмена подготовки: вернуть {0} из резервной копии" -f $name)
        }
        elseif ([string]$item.Status -eq 'new' -and -not $backup) {
            # Удаляется одно расширение по имени. Ключа -AllExtensions здесь нет.
            $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/DeleteCfg', '-Extension', $name) `
                -LogName ("unprepare_delete_{0}.log" -f $name) -TimeoutSec $timeoutLoadSec -Title ("Отмена подготовки: удалить новое {0}" -f $name)
            if ($result.ExitCode -ne 0) {
                # Загрузка могла не успеть: расширения в рабочей нет - удалять нечего.
                $existing = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
                if ($existing.Ok -and -not $existing.Items.ContainsKey($name)) {
                    Write-Line ("  {0}: в {1} его нет - удалять нечего" -f $name, $script:ProdBase) 'Green'
                    continue
                }
            }
        }
        else {
            Write-Line ("  {0}: резервной копии нет ({1}) - вернуть нечем" -f $name, $backup) 'Red'
            $ok = $false
            continue
        }
        if ($result.ExitCode -eq 0 -and -not $backup) { Write-Line ("  {0}: удалено - до подготовки его в рабочей не было" -f $name) 'Green' }
        elseif ($result.ExitCode -eq 0) { Write-Line ("  {0}: возвращено к применённой версии" -f $name) 'Green' }
        else { Write-Line ("  {0}: вернуть не получилось - {1}" -f $name, $result.Text) 'Red'; $ok = $false }
    }
    return $ok
}

function Assert-DeployRecordTarget {
    param($Record, [string]$Identity, [string]$Path)
    if ([string](Get-JsonValue $Record 'base' '') -ine $script:ProdBase) {
        throw ("Другая база: запись {0} не соответствует ProdBase текущего профиля." -f $Path)
    }
    $saved = [string](Get-JsonValue $Record 'target' '')
    if (-not $saved) {
        # Запись сделал гейт прежней версии: идентификатора кластера и ИБ в ней нет, сверить можно только имя базы.
        # Отказ сделал бы недоступным штатный откат всех прежних обновлений, поэтому решает человек; без человека -
        # отказ, как и был.
        $sure = $null
        if (Test-UiCanAsk) {
            $sure = Confirm-Ui -Question ("В записи {0} нет идентификатора кластера и базы: её сделал гейт прежней версии. Она относится к {1}\{2}?" -f $Path, $script:Server, $script:ProdBase) -Yes 'Да, к этой базе' -No 'Нет, выйти'
        }
        if ($sure -ne $true) {
            throw [OperationCanceledException]::new(("В записи {0} нет идентификатора кластера и ИБ, и подтверждения, что она относится к {1}\{2}, нет. Ничего не менял." -f $Path, $script:Server, $script:ProdBase))
        }
        Write-RunLog ("Запись {0} без идентификатора цели: человек подтвердил, что она относится к {1}\{2}" -f $Path, $script:Server, $script:ProdBase)
        return
    }
    if ($saved -cne $Identity) { throw ("Кластер или ИБ текущего профиля не совпадает с целью в {0}." -f $Path) }
}

if ($script:ShowDeployStages) {
    Complete-DeployPipelineStep -Id profile
    Start-DeployPipelineStep -Id target
}
$writeRun = (-not $StatusOnly -or $Prepare -or $ApplyPrepared -or $CancelPrepared -or $Rollback)
$deployGuard = $null
if ($writeRun) {
    try { $deployGuard = [System.IO.File]::Open((Join-Path $deployRoot 'deploy.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw ("Не получил исключительный доступ к каталогу обновлений {0}. Проверь права и другие запуски deploy." -f $deployRoot) }
}
$script:DeployReportDeferred = $true
$script:DeployReportOutcome = 'cancelled'   # штатная остановка конвейера тоже выполняет finally
try {
$prepared = Read-PreparedState
$deployTarget = $null
if ($writeRun -and (-not $CancelPrepared -or $null -ne $prepared)) {
    $deployLink = Connect-ClusterAgent
    $deployTarget = Get-BaseInfo $deployLink $script:ProdBase $script:ProdUser $script:ProdPassword
    if ($null -ne $prepared) { Assert-DeployRecordTarget $prepared $deployTarget.Identity $preparedPath }
    if (-not $CancelPrepared) { $null = Get-BaseInfo $deployLink $script:TempBase $script:TempUser $script:TempPassword }
}

if ($CancelPrepared) {
    if (-not (Test-UiCanAsk)) { throw 'отмена подготовки только из консоли или ci.exe' }
    if ($null -eq $prepared) { Write-Line ("Подготовленного обновления {0} нет: отменять нечего." -f $script:ProdBase); Set-DeployReportResult 'unchanged'; exit 0 }
    # Отмена грузит копии в конфигурацию без обновления БД: после неполного отката это не восстановление (#10).
    $failedText = Get-PreparedRollbackFailedText $prepared
    if ($failedText) { throw $failedText }
    Write-Host ''
    Write-Line ("ОТМЕНА ПОДГОТОВКИ {0}" -f $script:ProdBase) 'Cyan'
    Write-Line ("  подготовлено {0}: {1}" -f (Get-JsonValue $prepared 'timeText' '?'), (Get-PreparedText $prepared))
    Complete-DeployPipelineStep -Id target
    Set-DeployPipelinePlan -Phase execution -Steps @(
        @{ id='confirm-cancel'; title='Подтверждение отмены подготовки'; operatorOnly=$true }
        @{ id='undo-prepared'; title='Возврат расширений к применённым версиям' }
    )
    Start-DeployPipelineStep -Id confirm-cancel
    $sure = Confirm-Ui -Question ("Вернуть расширения {0} к применённым версиям? В конфигурацию рабочей загрузятся резервные копии, снятые до подготовки; база данных, блокировки и сеансы не затрагиваются." -f $script:ProdBase) -Yes 'Да, отменить подготовку' -No 'Нет, выйти'
    if ($sure -ne $true) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не менял.'; exit 0 }
    Complete-DeployPipelineStep -Id confirm-cancel
    Start-DeployPipelineStep -Id undo-prepared
    if (Undo-PreparedExtensions -Items @(Get-PreparedItems $prepared)) {
        Remove-Item -LiteralPath $preparedPath -Force
        Write-Line ("ИТОГ: подготовка отменена, расширения {0} - как применены." -f $script:ProdBase) 'Green'
        Complete-DeployPipelineStep -Id undo-prepared
        Set-DeployReportResult 'preparation-cancelled'
        exit 0
    }
    Complete-DeployPipelineStep -Id undo-prepared -Status failed
    Write-Line ("ИТОГ: подготовка отменена не полностью (см. выше). {0} оставлен: повтори отмену." -f $preparedPath) 'Red'
    Set-DeployReportResult 'failed'
    exit 1
}

# ** Хлебников С.Ю. 20261120 Журнал обновления (#29). deploy.json пишется с outcome = inProgress до первой записи
# в рабочую и переписывается после каждого шага объекта (stage: pending, backup, loading, loaded, applying, applied;
# у обработок writing, written) - заменой файла целиком, так что на диске всегда целый JSON. Процесс погиб
# (окно закрыли, машина перезагрузилась) - при следующем запуске deploy журнал разбирается: что успело, сверка
# рабочей по хеш-суммам (только чтение), запись становится «прервано» и попадает в список откатов.
function Resolve-ResumeProcessingStage {
    param($Item,[string]$Attempt)
    $stage = [string](Get-JsonValue $Item 'stage' 'written')
    if ($stage -ne 'writing') { return $stage }
    $name = [string]$Item.name
    if ($name -notmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw 'Продолжение: неверное имя обработки в журнале.' }
    $path = Join-Path (Join-Path $deployRoot $Attempt) ("epf\{0}\result.txt" -f $name)
    if ([IO.File]::Exists($path)) {
        $receipt = [IO.File]::ReadAllLines($path)
        # Сервер заполняет ref после фиксации. При отмене транзакции возвращается структура с objname и пустым ref.
        if ($receipt -ccontains ('objname=' + $name) -and @($receipt | Where-Object { $_ -clike 'status=*' }).Count -eq 1 -and
            @($receipt | Where-Object { $_ -clike 'ref=*' }).Count -eq 1) {
            if ($receipt -ccontains 'status=failed' -and $receipt -ccontains 'ref=' -and $receipt -ccontains 'check=') { return 'pending' }
            if ($receipt -ccontains 'status=done' -and $receipt -ccontains ('ref=' + $Item.cardRef)) {
                $Item.ref = $Item.cardRef
                if ($receipt -ccontains 'isnew=1') { $Item | Add-Member -NotePropertyName isNew -NotePropertyValue 'yes' -Force }
                return 'written'
            }
        }
    }
    throw ("Продолжение: исход записи «{0}» неизвестен. Сверь рабочую карточку и квитанцию {1}." -f $name,$path)
}

function Merge-ResumeProcessingStages {
    param($Record,[string]$Attempt,$Updates)
    $byRef = @{}
    foreach ($item in $Record.processings) {
        $ref = [string](Get-JsonValue $item 'cardRef' '')
        if (-not $ref -or $byRef.ContainsKey($ref)) { throw 'Продолжение: нет однозначной ссылки для каждой выбранной обработки.' }
        $byRef.Add($ref,$item)
        $item | Add-Member -NotePropertyName receiptRun -NotePropertyValue $Attempt -Force
    }
    # От исходной установки к последней попытке: уже записанная карточка больше не может стать ожидающей.
    for ($i = $Updates.Count - 1; $i -ge 0; $i--) {
        $later = $Updates[$i]
        if ($later.gate.run -cne $Record.gate.run -or $later.gate.verdictHash -ine $Record.gate.verdictHash -or @($later.extensions).Count -ne 0) { throw 'Продолжение: состав промежуточной попытки не соответствует исходному выпуску.' }
        foreach ($next in $later.processings) {
            $ref = [string](Get-JsonValue $next 'cardRef' '')
            $prior = $byRef[$ref]
            $priorStage = ''
            if ($null -ne $prior) { $priorStage = Resolve-ResumeProcessingStage $prior $prior.receiptRun }
            if ($null -eq $prior -or $prior.name -cne $next.name -or $prior.newHash -ne $next.newHash -or
                $priorStage -eq 'written') { throw 'Продолжение: нарушена последовательность записей карточки в журналах попыток.' }
            $stage = Resolve-ResumeProcessingStage $next $later.runId
            $prior.stage = $stage
            $prior.ref = $next.ref
            $prior.receiptRun = $later.runId
        }
    }
    foreach ($item in $Record.processings) { $item.stage = Resolve-ResumeProcessingStage $item $item.receiptRun }
}

function Get-DeployResumeSource {
    # Под deploy.lock берём последнюю установку этой базы. Поздний откат или другой выпуск закрывает прежний повтор.
    $originalId = ''
    $attempts = New-Object System.Collections.Generic.List[object]
    foreach ($dir in @(Get-ChildItem -LiteralPath $deployRoot -Directory | Where-Object Name -match '^\d{8}-\d{6}$' | Sort-Object Name -Descending)) {
        $path = Join-Path $dir.FullName 'deploy.json'
        if (-not [IO.File]::Exists($path)) {
            if ([IO.File]::Exists((Join-Path $dir.FullName 'summary.txt'))) { throw ("Продолжение: у установки {0} нет журнала deploy.json." -f $dir.Name) }
            continue
        }
        try { $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json }
        catch { throw ("Продолжение: не прочитан журнал {0}." -f $path) }
        if (-not (Get-JsonValue $record 'base' '')) { throw ("Продолжение: в журнале {0} не указана база." -f $path) }
        if ($record.base -ine $script:ProdBase) { continue }
        $outcome = [string](Get-JsonValue $record 'outcome' '')
        $step = [string](Get-JsonValue $record 'step' '')
        if ($record.runId -cne $dir.Name -or [string](Get-JsonValue $record 'target' '') -cne $deployTarget.Identity -or
            [string](Get-JsonValue $record 'tempBase' '') -ine $script:TempBase) {
            throw ("Продолжение: журнал {0} не подтверждает регистрацию рабочей базы и имя тестовой в этом профиле." -f $path)
        }
        $keptChecks = $outcome -eq 'updated' -and $record.mode -notin @('rollback','asis') -and
            ((Get-JsonValue $record 'pendingStep' '') -eq 'checks' -or @(Get-JsonValue $record 'light' @() | Where-Object status -eq 'FAIL').Count -gt 0)
        if ($keptChecks) { $outcome = 'checksFailed' }
        if ($outcome -eq 'updated' -and -not (Get-JsonValue $record 'resumeOf' '') -and $record.mode -eq 'epf' -and @($record.extensions).Count -eq 0 -and @($record.processings).Count) {
            foreach ($repair in $record.processings) { $resumeRepairs.Add($repair) }
            continue
        }
        if ($outcome -eq 'updated') { throw ("Продолжение: установка {0} уже завершена. Повтор не требуется." -f $dir.Name) }
        $completedWrites = $outcome -in @('actionsFailed','checksFailed')
        if ($outcome -eq 'interrupted' -and $step -eq 'start' -and (Get-JsonValue $record 'resumeOf' '') -and
            (@($record.extensions).Count + @($record.processings).Count) -eq 0) { $completedWrites = $true }
        if ($outcome -eq 'checksFailed' -or ($outcome -eq 'interrupted' -and $step -in @('checks','checksPending'))) { $script:resumeChecksOnly = $true }
        if ($outcome -eq 'failed' -and (Get-JsonValue $record 'checkpoint' $null) -and (Get-JsonValue $record.checkpoint 'step' '') -in @('start','applied','writing','written')) {
            $preparation = [string](Get-JsonValue $record 'preparedRun' '')
            $record = $record.checkpoint
            if ($preparation -and -not (Get-JsonValue $record 'preparedRun' '')) { $record | Add-Member -NotePropertyName preparedRun -NotePropertyValue $preparation -Force }
            if ($record.runId -cne $dir.Name -or $record.target -cne $deployTarget.Identity -or $record.tempBase -ine $script:TempBase -or $record.base -ine $script:ProdBase) {
                throw ("Продолжение: сохранённая стадия не относится к установке {0} этой базы." -f $dir.Name)
            }
            $step = $record.step
            $outcome = 'interrupted'
        }
        $beforeWrite = $outcome -eq 'interrupted' -and $step -eq 'start' -and $record.mode -in @('1','2','epf') -and
            (@($record.extensions).Count + @($record.processings).Count) -gt 0 -and
            @($record.extensions | Where-Object { $_.stage -notin @('pending','backup') }).Count -eq 0 -and
            @($record.processings | Where-Object stage -ne 'pending').Count -eq 0
        $parentId = [string](Get-JsonValue $record 'resumeOf' '')
        if ($outcome -eq 'interrupted' -and $step -in @('actions','applied','written','checks','checksPending')) {
            $completedWrites = @($record.extensions | Where-Object stage -ne 'applied').Count -eq 0 -and
                @($record.processings | Where-Object stage -ne 'written').Count -eq 0
        }
        $atCards = $outcome -eq 'interrupted' -and $step -in @('start','applied','writing','written') -and
            @($record.extensions | Where-Object stage -ne 'applied').Count -eq 0 -and @($record.processings).Count -gt 0 -and
            @($record.processings | Where-Object { $_.stage -notin @('written','writing','pending') }).Count -eq 0
        if (-not $parentId) {
            if ($beforeWrite) { $script:resumeBeforeWrite = $true }
            elseif ($atCards) {
                Merge-ResumeProcessingStages $record $dir.Name $attempts
                $script:resumeCardWork = @($record.processings | Where-Object stage -eq 'pending').Count -gt 0
                if ($script:resumeCardWork -and $script:resumeChecksOnly) { throw 'Продолжение: журнал проверок противоречит незавершённой записи карточек.' }
                $completedWrites = -not $script:resumeCardWork
            }
        }
        if (-not $completedWrites -and -not $beforeWrite -and -not $atCards) {
            throw ("Продолжение: итог последней установки {0} — {1} ({2}). Для сверки открой {3}. После незавершённой записи проверь состояние базы и резервные копии этого выпуска в меню отката." -f $dir.Name,$outcome,$step,$path)
        }
        $resultFile = Join-Path $dir.FullName 'actions\result.txt'
        if ([IO.File]::Exists($resultFile)) {
            foreach ($line in [IO.File]::ReadAllLines($resultFile)) {
                if ($line -cmatch '^action=([^|]+)\|(done|already)(\||$)') { $resumeDoneEvidence[$Matches[1]] = $true }
            }
        }
        if ($parentId) {
            if (@($record.processings).Count) { $attempts.Add($record) }
            if ($parentId -cnotmatch '^\d{8}-\d{6}$' -or $parentId -ge $dir.Name -or ($originalId -and $parentId -cne $originalId)) {
                throw ("Продолжение: нарушена связь с исходной установкой в журнале {0}." -f $path)
            }
            $originalId = $parentId
            continue
        }
        $gateRun = [string](Get-JsonValue (Get-JsonValue $record 'gate' $null) 'run' '')
        $checkWithoutActions = ($outcome -in @('interrupted','checksFailed')) -and ($completedWrites -or $script:resumeCardWork) -and $record.mode -in @('1','2','epf','prepared') -and
            [string](Get-JsonValue $record.gate 'verdictHash' '') -match '^[a-f0-9]{64}$' -and
            (Get-JsonValue $record 'actionsRequired' $true) -eq $false
        if ($keptChecks -and -not (Get-JsonValue $record 'actions' $null) -and (@($record.extensions).Count + @($record.processings).Count) -gt 0) { $checkWithoutActions = $true }
        if ($checkWithoutActions -and -not $script:resumeCardWork) { $script:resumeChecksOnly = $true }
        if (($originalId -and $dir.Name -cne $originalId) -or $gateRun -cnotmatch '^\d{8}-\d{6}$' -or
            (-not $beforeWrite -and -not $checkWithoutActions -and [string](Get-JsonValue (Get-JsonValue $record 'actions' $null) 'gateRun' '') -cne $gateRun)) {
            throw ("Продолжение: журнал {0} не подтверждает прогон и исполнитель исходной установки." -f $path)
        }
        return $record
    }
    throw ("Продолжение: журнал установки для {0} не найден." -f $script:ProdBase)
}

function Assert-ResumeProof {
    param($Record,$Verdict,[string]$Path)
    $proof = Get-JsonValue $Verdict 'verifiedActions' $null
    $ids = @(Get-JsonValue $proof 'ids' @())
    $savedActions = Get-JsonValue $Record 'actions' $null
    if ($null -ne $Record.PSObject.Properties['plannedActionIds']) {
        $plannedIds = @($Record.plannedActionIds)
        if ($null -eq (Get-JsonValue $proof 'dependencies' $null) -or
            (@($ids | Where-Object { $plannedIds -ccontains $_ }) -join '|') -cne ($plannedIds -join '|')) {
            throw 'Продолжение: выбор действий не соответствует проверенному списку.'
        }
        $ids = $plannedIds
    }
    $savedHash = [string](Get-JsonValue $Record.gate 'verdictHash' (Get-JsonValue $savedActions 'verdictHash' ''))
    if (($resumeBeforeWrite -or $resumeCardWork) -and -not $savedHash) { throw 'Продолжение: в журнале нет хеша проверенного прогона до записи.' }
    $needsActions = $null -ne $savedActions -or (-not $resumeBeforeWrite -and -not $resumeChecksOnly -and -not $resumeCardWork)
    if (($needsActions -and (-not $ids.Count -or ([string]$Record.actions.sha256) -notmatch '^[0-9a-f]{64}$' -or
        $Record.actions.sha256 -ine (Get-JsonValue $proof 'sha256' '') -or
        ($Record.actions.ids -join '|') -cne ($ids -join '|'))) -or
        $Verdict.baseKey -ine $script:TempBase -or $Record.gate.verdict -cne $Verdict.verdict -or
        [string](Get-JsonValue $Record.gate 'kitSource' '') -cne [string](Get-JsonValue $Verdict 'kitSource' '') -or
        ($savedHash -and $savedHash -ine (Get-FileHash -LiteralPath $Path).Hash)) {
        throw 'Продолжение: состав исходного прогона или проверенный исполнитель действий отличается от журнала установки.'
    }
    foreach ($repair in $resumeRepairs) {
        if ($resumeBeforeWrite -or $repair.action -ne 'register' -or $repair.status -ne 'OK' -or
            @($Verdict.kitProcessings | Where-Object objectName -eq $repair.name).Count -ne 1) {
            throw ("Продолжение: после исходной установки отдельно меняли обработку {0}, которая не подтверждена как исправление этого комплекта." -f $repair.name)
        }
    }
    if (-not (Get-JsonValue (Get-JsonValue $Verdict 'checkedState' $null) 'ok' $false)) { throw 'Продолжение: нет проверенного снимка тестовой базы.' }
}

function Read-ProdActionProgress {
    param($Actions)
    $readDone = {
        param($Line,$Register,[string[]]$Ids,$Library,$FakeScript,$FakeFile)
        if ($Register -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw 'Неверное имя регистра выполненных действий.' }
        if ($FakeScript) {
            . $FakeScript
            $connector = New-FakeComConnector $FakeFile
            $member = { param($Object,$Name,[object[]]$Arguments) return ,($Object.$Name.Invoke($Arguments)) }
        } else {
            . $Library
            $connector = New-Object -ComObject V83.COMConnector
            $member = ${function:Get-WorkerMember}
        }
        $connection = $null
        try {
            $connection = $connector.Connect($Line)
            $done = @{}
            $text = "ВЫБРАТЬ ПЕРВЫЕ 1 Выполненные.Действие ИЗ РегистрСведений.$Register КАК Выполненные ГДЕ Выполненные.Действие = &Действие"
            foreach ($id in $Ids) {
                $query = & $member $connection 'NewObject' @('Query',$text)
                $null = & $member $query 'SetParameter' @('Действие',$id)
                $result = & $member $query 'Execute' @()
                if (-not (& $member $result 'IsEmpty' @())) { $done[$id] = $true }
            }
            return $done
        } finally {
            foreach ($obj in @($connection,$connector)) {
                if ($null -ne $obj -and [Runtime.InteropServices.Marshal]::IsComObject($obj)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($obj) }
            }
        }
    }
    $arguments = @((Get-ComConnectionLine $script:ProdBase $script:ProdUser $script:ProdPassword), $Actions.done,
        $Actions.ids,(Join-Path $Root 'delivery-designer.ps1'),$script:FakeComScript,[string]$env:CI_FAKE_COM)
    return Invoke-UiBackground -Script $readDone -Arguments $arguments -Title 'Сверить журнал с регистром выполненных действий' -TimeoutSec $comTimeoutSec
}

function Read-ProdCompletedActions {
    param([Parameter(Mandatory)][string]$Register)
    if ($Register -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw 'Неверное имя регистра выполненных действий.' }
    $readAll = {
        param($Line, $RegisterName, $Library, $FakeScript, $FakeFile)
        if ($RegisterName -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw 'Неверное имя регистра выполненных действий.' }
        if ($FakeScript) {
            . $FakeScript
            $connector = New-FakeComConnector $FakeFile
            $member = { param($Object, $Name, [object[]]$Arguments = $null) if ($null -ne $Arguments) { return , ($Object.$Name.Invoke($Arguments)) }; return , ($Object.$Name) }
        } else {
            . $Library
            $connector = New-Object -ComObject V83.COMConnector
            $member = ${function:Get-WorkerMember}
        }
        $connection = $null
        try {
            $connection = $connector.Connect($Line)
            $metadata = & $member $connection 'Metadata'
            $registers = & $member $metadata 'InformationRegisters'
            if ($null -eq (& $member $registers 'Find' @($RegisterName))) { return @{} }
            $done = @{}
            $text = "ВЫБРАТЬ РАЗЛИЧНЫЕ Выполненные.Действие КАК Действие ИЗ РегистрСведений.$RegisterName КАК Выполненные"
            $query = & $member $connection 'NewObject' @('Query', $text)
            $result = & $member $query 'Execute' @()
            $rows = & $member $result 'Select' @()
            while (& $member $rows 'Next' @()) {
                $actionId = [string](& $member $rows 'Действие')
                if ($actionId) { $done[$actionId] = $true }
            }
            return $done
        } finally {
            foreach ($obj in @($connection, $connector)) {
                if ($null -ne $obj -and [Runtime.InteropServices.Marshal]::IsComObject($obj)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($obj) }
            }
        }
    }
    $arguments = @((Get-ComConnectionLine $script:ProdBase $script:ProdUser $script:ProdPassword), $Register,
        (Join-Path $Root 'delivery-designer.ps1'), $script:FakeComScript, [string]$env:CI_FAKE_COM)
    return Invoke-UiBackground -Script $readAll -Arguments $arguments -Title 'Прочитать выполненные действия рабочей базы' -TimeoutSec $comTimeoutSec
}

function Assert-ResumeProgress {
    $progress = Read-ProdActionProgress $prodActions
    if (-not $progress.Ok -or $progress.Result -isnot [hashtable]) { throw ("Продолжение: не прочитан регистр выполненных действий. {0}" -f (Get-MaskedLine $progress.Error)) }
    foreach ($id in $resumeDoneEvidence.Keys) {
        if (-not $progress.Result.ContainsKey($id)) { throw ("Продолжение: действие {0} отмечено выполненным в журнале, а в регистре рабочей базы его нет. Проверь историю восстановления базы." -f $id) }
    }
    foreach ($id in $progress.Result.Keys) { $resumeDoneEvidence[$id] = $true }
    $remaining = @($prodActions.ids | Where-Object { -not $progress.Result.ContainsKey($_) })
    if ($resumeChecksOnly -and $remaining.Count) { throw 'Продолжение проверок: регистр не подтверждает все действия исходного выпуска.' }
    if ($remaining.Count) {
        Write-Line ("По регистру выполнено {0} из {1}. Осталось: {2}." -f $progress.Result.Count,$prodActions.ids.Count,($remaining -join ', '))
    } else {
        Write-Line ("По регистру выполнено {0} из {1}. Повторная запись этих действий не требуется." -f $progress.Result.Count,$prodActions.ids.Count)
    }
}

function Get-ResumeProcessingProof {
    param($Item)
    $name = [string]$Item.name
    $sourceRef = [string](Get-JsonValue $Item 'cardRef' '')
    $targetRef = [string](Get-JsonValue $Item 'ref' '')
    $cards = Get-JsonValue $lastVerdict.checkedState 'processingCards' $null
    if ($null -ne $cards) {
        if ($sourceRef) { $card = Get-JsonValue $cards $sourceRef $null }
        else {
            $card = Get-JsonValue $cards $targetRef $null
            if (-not $card) {
                $matches = @($cards.PSObject.Properties | Where-Object { $_.Value.name -eq $name })
                if ($matches.Count -eq 1) { $card = $matches[0].Value }
            }
        }
        if ($card -and $card.name -eq $name -and $card.hash) { return $card }
        throw ("Продолжение: снимок не подтверждает карточку {0} [{1}] и её файл." -f $name,$sourceRef)
    }
    # Старый снимок содержит один хеш на имя. Подтвердить его можно единственной карточкой источника
    # с тем же файлом либо хешем выбранного файла в журнале установки.
    $expected = Get-JsonValue $lastVerdict.checkedState.processings $name $null
    if (-not $expected -or -not $expected.hash) { return $null }
    $savedHash = [string](Get-JsonValue $Item 'newHash' '')
    if ($savedHash -and $savedHash -eq $expected.hash) { return $expected }
    $sources = @($tempProcExport.Items | Where-Object ObjName -eq $name)
    if ($tempProcExport.Ok -and $sources.Count -eq 1 -and $sources[0].Hash -eq $expected.hash -and
        (-not $sourceRef -or $sources[0].Ref -eq $sourceRef)) { return $expected }
    throw ("Продолжение: старый снимок {0} не подтверждает однозначный файл исходной карточки." -f $name)
}

function Assert-ResumeBeforeWrite {
    param($TempStates,$ProdStates,$ProdProcessings)
    foreach ($prior in @($resumeSource.extensions | Where-Object { -not $resumeCardWork })) {
        $name = $prior.name
        $expected = Get-JsonValue $lastVerdict.checkedState.extensions $name $null
        $old = [string]$prior.oldHash
        if (-not $ProdStates.Ok -or -not $TempStates.Ok -or -not $expected -or -not $expected.hash -or
            $prior.newHash -cne $expected.hash -or -not $TempStates.Items.ContainsKey($name) -or $TempStates.Items[$name].Hash -cne $expected.hash -or
            ($old -and (-not $ProdStates.Items.ContainsKey($name) -or $ProdStates.Items[$name].Hash -cne $old)) -or
            (-not $old -and ($prior.status -ne 'new' -or $ProdStates.Items.ContainsKey($name)))) {
            throw ("Продолжение: {0}, прежнее состояние рабочей или проверенная версия тестовой не совпадают с журналом." -f $name)
        }
    }
    foreach ($prior in @($resumeSource.processings | Where-Object { -not $resumeCardWork -or $_.stage -eq 'pending' })) {
        $name = $prior.name
        $choice = @($selectedProcessings | Where-Object ObjName -eq $name)
        $expected = Get-ResumeProcessingProof $prior
        $sameRef = @($ProdProcessings.Items | Where-Object Ref -eq $prior.cardRef)
        if (@($sameRef | Where-Object ObjName -ne $name).Count) { throw ("Продолжение: ссылка {0} принадлежит другой обработке." -f $prior.cardRef) }
        $actual = @(Resolve-ActionProcessingCard -Items $ProdProcessings.Items -Name $name -Ref $prior.cardRef | Where-Object { $_ })
        if ($prior.oldHash -eq 'absent' -and @($ProdProcessings.Items | Where-Object ObjName -eq $name).Count) { throw ("Продолжение: карточка {0} уже существует." -f $name) }
        if (-not $ProdProcessings.Ok -or -not $prior.oldHash -or -not $prior.cardRef -or $prior.action -ne 'register' -or
            -not $expected -or -not $expected.hash -or $prior.newHash -ne $expected.hash -or $choice.Count -ne 1 -or
            $choice[0].ExpectedTargetHash -ine $prior.oldHash -or $choice[0].TempHash -ne $prior.newHash -or
            ($prior.oldHash -eq 'absent' -and $actual.Count) -or ($prior.oldHash -ne 'absent' -and
                ($actual.Count -ne 1 -or $actual[0].Ref -ne $prior.cardRef -or $actual[0].Hash.Replace('-','') -ine $prior.oldHash))) {
            throw ("Продолжение: {0}, исходная карточка или файл не совпадают с зафиксированной выборкой." -f $name)
        }
    }
}

function Assert-ResumeInstalled {
    param($ExtensionStates,$ProcessingExport)
    foreach ($item in $resumeSource.extensions) {
        $name = [string]$item.name
        $installed = @(Get-JsonValue $resumeSource.gate 'installed' @() | Where-Object name -eq $name)
        $hash = [string](Get-JsonValue $item 'newHash' '')
        if ($installed.Count -eq 1) { $hash = [string]$installed[0].hash }
        $expected = Get-JsonValue $lastVerdict.checkedState.extensions $name $null
        if ($name -notin $deployExtensions -or -not $hash -or $hash -cne (Get-JsonValue $expected 'hash' '') -or
            -not $ExtensionStates.Ok -or -not $ExtensionStates.Items.ContainsKey($name) -or $ExtensionStates.Items[$name].Hash -cne $hash) {
            throw ("Продолжение: установленное расширение {0} не совпадает с проверенным выпуском. Сверь журнал установки и версию в рабочей." -f $name)
        }
    }
    foreach ($item in @($resumeSource.processings | Where-Object { -not $resumeCardWork -or $_.stage -eq 'written' }) + $resumeRepairs.ToArray()) {
        $name = [string]$item.name
        $expected = Get-ResumeProcessingProof $item
        $actual = @(Resolve-ActionProcessingCard -Items $ProcessingExport.Items -Name $name -Ref $item.ref | Where-Object { $_ })
        if ((Get-JsonValue $item 'stage' '') -eq 'written' -and @($resumeRepairs | Where-Object { $_.ref -eq $item.ref -and $_.name -eq $name }).Count -eq 0) {
            if ($name -notmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw 'Продолжение: в журнале неверное имя объекта обработки.' }
            $attempt = [string](Get-JsonValue $item 'receiptRun' $resumeOf)
            $receiptPath = Join-Path (Join-Path (Join-Path $deployRoot $attempt) ('epf\' + $name)) 'result.txt'
            if (-not [IO.File]::Exists($receiptPath)) { throw ("Продолжение: для {0} нет результата подключения и проверки форм в {1}." -f $name,$receiptPath) }
            $receipt = [IO.File]::ReadAllLines($receiptPath)
            if ($receipt -cnotcontains 'status=done' -or $receipt -cnotcontains ('ref=' + $item.ref) -or
                @($receipt | Where-Object { $_ -match '^(formerror=|check=error$)' }).Count) {
                throw ("Продолжение: документированной успешной проверки карточки {0} нет. Проверь {1}." -f $name,$receiptPath)
            }
        }
        if ($name -in $excludedProcessings -or $item.action -ne 'register' -or -not $ProcessingExport.Ok -or
            -not (Get-JsonValue $expected 'hash' '') -or $actual.Count -ne 1 -or $actual[0].Hash -ne $expected.hash -or
            ($item.ref -and $item.ref -ne $actual[0].Ref)) {
            throw ("Продолжение: записанная обработка {0} не подтверждена по карточке и хешу проверенного выпуска." -f $name)
        }
    }
}

function Save-DeployJournalFile {
    param([string]$Path, $Record)
    $temp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Record -Depth 6), $Utf8Bom)
    # [NullString]::Value - без резервной копии: $null PowerShell передал бы пустой строкой.
    if (Test-Path -LiteralPath $Path) { [System.IO.File]::Replace($temp, $Path, [NullString]::Value) }
    else { [System.IO.File]::Move($temp, $Path) }
}

function Save-DeployJournal {
    # Журнал этого запуска: что выбрано, стадия каждого объекта, резервные копии, хеш-суммы до и после.
    param([string]$Step = '')
    if (-not $script:JournalOn) { return $true }
    $journal = [ordered]@{
        runId = $runId; time = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss'); base = $script:ProdBase; tempBase = $script:TempBase
        user = $env:USERNAME; mode = $mode; outcome = 'inProgress'; step = $Step; rollbackOf = $rollbackOf
        pid = $PID; processStart = $script:JournalProcessStart
        target = $deployTarget.Identity; preparedRun = $preparedRunId; actionsRequired = ($null -ne $prodActions)
        gate = $script:JournalGate; riskAccepted = $riskAccepted; risks = @($gateRisks); riskReason = $riskReason
        extensions = @(foreach ($journalEntry in $selected) {
                $journalBackup = ''
                if ($journalEntry.Backup) { $journalBackup = 'before\' + (Split-Path -Leaf $journalEntry.Backup) }
                [ordered]@{ name = $journalEntry.Name; status = $journalEntry.Status; backup = $journalBackup; oldVersion = $journalEntry.ProdVersion; newVersion = $journalEntry.TempVersion
                    stage = [string]$journalEntry.Stage; oldHash = [string]$journalEntry.OldHash; newHash = [string]$journalEntry.NewHash }
            })
        processings = @(foreach ($journalProc in $selectedProcessings) {
                $journalProcBackup = ''
                if ((Get-JsonValue $journalProc 'Backup' '')) { $journalProcBackup = 'before\processings\' + (Split-Path -Leaf ([string]$journalProc.Backup)) }
                # Снятая обработка (unregister): её файл - для отката, как в итоговой записи.
                $journalProcFile = ''
                if ((Get-JsonValue $journalProc 'RemovedFile' '')) { $journalProcFile = 'before\processings\' + (Split-Path -Leaf ([string]$journalProc.RemovedFile)) }
                [ordered]@{ name = $journalProc.ObjName; fileName = [string](Get-JsonValue $journalProc 'FileName' ''); action = [string](Get-JsonValue $journalProc 'Action' '')
                    cardRef = [string](Get-JsonValue $journalProc 'RefAtComparison' ''); oldHash = [string](Get-JsonValue $journalProc 'ExpectedTargetHash' ''); newHash = [string](Get-JsonValue $journalProc 'TempHash' '')
                    ref = [string](Get-JsonValue $journalProc 'Ref' ''); isNew = [string](Get-JsonValue $journalProc 'IsNew' ''); backup = $journalProcBackup; file = $journalProcFile
                    oldVersion = [string](Get-JsonValue $journalProc 'ProdVersion' ''); newVersion = [string](Get-JsonValue $journalProc 'TempVersion' ''); stage = [string](Get-JsonValue $journalProc 'Stage' 'pending') }
            })
        light = @(); article = ''
    }
    if ($resumeOf -and -not $resumeBeforeWrite) { $journal['resumeOf'] = $resumeOf }
    if ($null -ne $actionPlan) {
        $journal['plannedActionIds'] = @($actionPlan.Ids)
        $journal['deferredActions'] = $actionPlan.Deferred
    }
    if ($null -ne $prodActions) {
        $journal['actions'] = @{ ids = @($prodActions.ids); sha256 = $prodActions.sha256; gateRun = $lastRun.Name; verdictHash = $actionVerdictHash }
    }
    try { Save-DeployJournalFile -Path (Join-Path $script:RunDir 'deploy.json') -Record $journal; return $true }
    catch {
        # Без записанного журнала следующий шаг в рабочую не начинается: после обрыва восстановление его не увидит.
        Write-Line ('[FAIL] Журнал обновления не записался: ' + $_.Exception.Message) 'Red'
        Write-RunLog ("Журнал обновления $script:RunDir\deploy.json не записан. Проверь свободное место и доступ на запись. Перед повтором сверь последнее подтверждённое изменение базы. " + $_.Exception.Message)
        return $false
    }
}

function Set-DeployStage {
    # $false - журнал не записался: следующий шаг в рабочую делать нельзя.
    param($Item, [string]$Stage)
    $Item | Add-Member -NotePropertyName Stage -NotePropertyValue $Stage -Force
    return (Save-DeployJournal -Step $Stage)
}

function Resolve-InterruptedDeploys {
    # Журналы inProgress, чей процесс уже не живёт: разбор, сверка рабочей (только чтение), outcome = interrupted.
    # Возвращает, сколько нашлось.
    if (-not (Test-Path -LiteralPath $deployRoot)) { return 0 }
    $found = 0
    foreach ($dir in @(Get-ChildItem -LiteralPath $deployRoot -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name)) {
        $jsonFile = Join-Path $dir.FullName 'deploy.json'
        if (-not (Test-Path -LiteralPath $jsonFile)) { continue }
        $record = $null
        try { $record = (Get-Content -LiteralPath $jsonFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { continue }
        if ([string](Get-JsonValue $record 'outcome' '') -ne 'inProgress') { continue }
        if ([string](Get-JsonValue $record 'base' '') -ne $script:ProdBase) { continue }
        $journalPid = [int](Get-JsonValue $record 'pid' 0)
        $alive = $null
        if ($journalPid -gt 0) { $alive = Get-Process -Id $journalPid -ErrorAction SilentlyContinue }
        if ($null -ne $alive) {
            $startText = ''
            try { $startText = $alive.StartTime.ToString('yyyy-MM-ddTHH:mm:ss') } catch { $startText = '' }
            if (-not $startText -or $startText -eq [string](Get-JsonValue $record 'processStart' '')) {
                throw ("обновление {0} {1} ещё идёт (процесс {2}): дождись его конца" -f $script:ProdBase, $dir.Name, $journalPid)
            }
        }
        $found++
        $lines = New-Object System.Collections.Generic.List[string]
        $prodNow = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        $stageNames = @{ pending = 'не начиналось'; backup = 'резервная копия снята, загрузки не было'; loading = 'шла загрузка'; loaded = 'загружено'; applying = 'шло обновление конфигурации БД'; applied = 'применено'; writing = 'шла запись'; written = 'записана' }
        foreach ($item in @(Get-JsonValue $record 'extensions' @())) {
            $stage = [string](Get-JsonValue $item 'stage' 'pending')
            $stageText = $stage
            if ($stageNames.ContainsKey($stage)) { $stageText = $stageNames[$stage] }
            $nowText = 'сверить не удалось: хеш-сумма рабочей не прочитана'
            if ($prodNow.Ok -and $prodNow.Items.ContainsKey([string]$item.name)) {
                $nowHash = [string]$prodNow.Items[[string]$item.name].Hash
                if ($nowHash -and $nowHash -eq [string](Get-JsonValue $item 'newHash' '')) { $nowText = 'в конфигурации рабочей новая версия (применена ли к БД - по журналу)' }
                elseif ($nowHash -and $nowHash -eq [string](Get-JsonValue $item 'oldHash' '')) { $nowText = 'в рабочей прежняя версия' }
                else { $nowText = 'исход неизвестен: хеш-сумма ни прежняя, ни новая' }
            }
            elseif ($prodNow.Ok) { $nowText = 'в рабочей его нет' }
            $backupText = 'копии нет - откатом не вернуть'
            if ([string](Get-JsonValue $item 'backup' '') -and (Test-Path -LiteralPath (Join-Path $dir.FullName ([string]$item.backup)))) { $backupText = 'копия есть' }
            $lines.Add(("{0}: {1}; {2}; {3}" -f $item.name, $stageText, $nowText, $backupText))
        }
        foreach ($item in @(Get-JsonValue $record 'processings' @())) {
            $stage = [string](Get-JsonValue $item 'stage' 'pending')
            $stageText = $stage
            if ($stageNames.ContainsKey($stage)) { $stageText = $stageNames[$stage] }
            # Запись оборвалась: прежняя версия обработка «Выполнить после обновления» сохраняет в epf\<имя>\old.b64
            # до изменения справочника - она и есть копия для отката.
            if ($stage -eq 'writing' -and -not [string](Get-JsonValue $item 'backup' '')) {
                $sessionOld = Join-Path (Join-Path (Join-Path $dir.FullName 'epf') ([string]$item.name)) 'old.b64'
                if (Test-Path -LiteralPath $sessionOld) {
                    $recoveredDir = Join-Path $dir.FullName 'before\processings'
                    New-Item -ItemType Directory -Path $recoveredDir -Force | Out-Null
                    Copy-Item -LiteralPath $sessionOld -Destination (Join-Path $recoveredDir ([string]$item.name + '.b64')) -Force
                    $item | Add-Member -NotePropertyName backup -NotePropertyValue ('before\processings\' + [string]$item.name + '.b64') -Force
                }
            }
            $backupText = 'копии нет - откатом не вернуть, проверить карточку руками'
            if ([string](Get-JsonValue $item 'backup' '')) { $backupText = 'копия есть' }
            if ($stage -eq 'writing') { $stageText = 'исход неизвестен (запись шла)' }
            $lines.Add(("обработка {0}: {1}; {2}" -f $item.name, $stageText, $backupText))
        }
        $record.outcome = 'interrupted'
        $record | Add-Member -NotePropertyName interruptCheck -NotePropertyValue @($lines.ToArray()) -Force
        $record | Add-Member -NotePropertyName interruptFoundAt -NotePropertyValue ((Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')) -Force
        Save-DeployJournalFile -Path $jsonFile -Record $record
        Write-RunLog ("Прерванное обновление {0}: {1}" -f $dir.Name, ($lines -join ' | '))
        $more = @($lines.ToArray()) + @(
            'Блокировки, которые ставил этот запуск, - выше, отдельным вопросом; остальные - «Состояние баз» и консоль кластера.',
            'Для отката выбери «Откатить изменения выпуска», затем выпуск с пометкой ПРЕРВАНО. Перед подтверждением появится список объектов.',
            'Проверить рабочую - «Проверить рабочую базу (только читает)».')
        Show-UiTitle -Text ("Обновление {0} {1} прервано (процесс не закончил)" -f $script:ProdBase, $dir.Name) -Kind 'bad' -More $more
    }
    return $found
}
# ** Хлебников С.Ю. 20261120 конец

if (-not $Prepare -and -not $CancelPrepared) {
    $lockedBefore = Resolve-InterruptedLocks -ReadOnly:(-not $writeRun)
    $interrupted = Resolve-InterruptedDeploys
    if (($interrupted -gt 0 -or $lockedBefore -gt 0) -and -not $Rollback) {
        Write-Line 'Сначала - разобраться с прерванным обновлением (см. выше). Выход, ничего не менял.' 'Yellow'
        Set-DeployReportResult 'blocked'
        exit 0
    }
}

#endregion
#region Итог последнего прогона гейта

$resumeSource = $null
$resumeDoneEvidence = @{}
$resumeRepairs = New-Object System.Collections.Generic.List[object]
$resumeChecksOnly = $false
$resumeBeforeWrite = $false
$resumeCardWork = $false
$resumePreparedHash = ''
$actionVerdictHash = ''
$resumeOf = ''
$resumeChecks = $false
$prodActions = $null
$actionPlan = $null
$doneBeforeRelease = @{}
$scopedActionIds = @()
$deployActionEpf = ''
$rollbackOf = ''
# Внешние обработки этого запуска. Action: register - записать (Source - файл, SourceB64 - уже base64),
# unregister - снять по имени объекта и ссылке (Ref).
$selectedProcessings = @()
Complete-DeployPipelineStep -Id target
if ($Rollback) { Start-DeployPipelineStep -Id release-history } else { Start-DeployPipelineStep -Id verdict }
if ($Rollback) {
    # Откат рабочей базы: к состоянию до выбранного обновления, из его резервных копий. Дальше - обычный путь
    # обновления (блокировки, резервные копии текущего состояния, загрузка, обновление БД, лёгкий прогон, отчёт).
    if (-not (Test-UiCanAsk)) { throw 'откат рабочей базы только из консоли или ci.exe: без человека скрипт ничего не откатывает' }
    # После неполного отката обновления подготовленным откат - и есть восстановление: он разрешён (#10).
    if ($null -ne $prepared -and -not (Get-PreparedRollbackFailedText $prepared)) { throw (Get-PreparedBusyText 'Откат' $prepared) }
    $ciLines = New-Object System.Collections.Generic.List[string]
    $advice = New-Object System.Collections.Generic.List[object]
    $gateRisks = New-Object System.Collections.Generic.List[string]
    $gateRedItems = New-Object System.Collections.Generic.List[string]
    $lastRun = $null
    $lastVerdict = $null
    $riskAccepted = $false
    $gateRed = $false
    $riskReason = ''
    $checkedNote = ''

    $history = @(Get-DeployHistory)
    Write-Host ''
    Write-UiSection ("ОТКАТ {0}" -f $script:ProdBase) 'warn'

    $historyTitle = "Откат {0}: последние обновления" -f $script:ProdBase
    if ($history.Count -eq 0) {
        $null = Select-UiOne -Header $historyTitle -Items @('Назад') -Notes @('У гейта пока нет сохранённых выпусков для отката.')
        Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не откатывал.'
        exit 0
    }
    $target = $null
    while ($null -eq $target) {
        $items = New-Object System.Collections.Generic.List[string]
        $items.Add(("Откатить изменения последнего выпуска ({0:dd.MM.yyyy HH:mm})" -f [datetime]::ParseExact([string]$history[0].runId, 'yyyyMMdd-HHmmss', $null)))
        foreach ($record in $history) { $items.Add((Get-DeployLabel $record)) }
        $items.Add('Назад')
        $index = Select-UiOne -Header $historyTitle -Items $items.ToArray() -Notes @('Выбери выпуск. Перед откатом гейт покажет состав изменений.') -Danger @(0)
        if ($index -lt 0 -or $index -eq $items.Count - 1) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не откатывал.'; exit 0 }
        if ($index -eq 0) { $target = $history[0]; break }
        # Подробно об обновлении - и две кнопки на том же экране: «Откатить» и «Отмена».
        $record = $history[$index - 1]
        $action = Select-UiOne -Header ("Обновление {0}" -f (Get-DeployLabel $record)) -Notes @(Get-DeployDetailLines -Record $record -History $history | ForEach-Object { if ($_) { $_ } else { ' ' } }) `
            -Items @('Откатить', 'Отмена') -Danger @(0)
        if ($action -eq 0) { $target = $record }
    }

    Assert-DeployRecordTarget $target $deployTarget.Identity $target.Dir

    # Что вернётся: расширения обновления с резервной копией. Без копии (новые) откатом не удаляются.
    $selected = @()
    $skippedNew = @()
    foreach ($item in @(Get-JsonValue $target 'extensions' @())) {
        $backupPath = ''
        if ($item.backup) { $backupPath = Join-Path $target.Dir $item.backup }
        if (-not $backupPath) { $skippedNew += [string]$item.name; continue }
        if (-not (Test-Path -LiteralPath $backupPath)) { throw ("нет резервной копии {0}: откат {1} невозможен" -f $backupPath, $target.runId) }
        $name = [string]$item.name
        $selected += [pscustomobject]@{ Name = $name; Status = 'changed'; Text = 'откат'
            TempDir = (Join-Path (Join-Path $mirrorRoot $script:TempBase) $name); ProdDir = (Join-Path (Join-Path $mirrorRoot $script:ProdBase) $name)
            TempVersion = [string]$item.oldVersion; ProdVersion = [string]$item.newVersion; Changed = 0; SnapshotDir = ''; SnapshotTime = ''
            ProdPresent = $true; ProdText = ''; ProdChanged = -1; InTemp = $false
            Backup = ''; NewFile = $backupPath; Loaded = $false; OldDir = ''; NewDir = ''; RollbackDir = '' }
    }
    # Внешние обработки того обновления: прежняя версия записывается обратно, новая снимается из справочника.
    $skippedProcessings = @()
    foreach ($item in @(Get-JsonValue $target 'processings' @())) {
        $objName = [string](Get-JsonValue $item 'name' '')
        $fileName = [string](Get-JsonValue $item 'fileName' '')
        $backup = [string](Get-JsonValue $item 'backup' '')
        $ref = [string](Get-JsonValue $item 'ref' '')
        $action = [string](Get-JsonValue $item 'action' 'register')
        $entry = [pscustomobject]@{ ObjName = $objName; Title = [string](Get-JsonValue $item 'title' ''); FileName = $fileName; TempFile = ''
            TempVersion = [string](Get-JsonValue $item 'oldVersion' ''); ProdVersion = [string](Get-JsonValue $item 'newVersion' ''); ProdFile = ''
            Status = 'changed'; Text = 'откат'; Action = 'register'; Source = ''; SourceB64 = ''; Ref = ''; RollbackCardRef = $ref }
        if ($action -eq 'unregister') {
            # Тот запуск снял обработку: откат записывает её снова из файла, который тогда сняли.
            $file = [string](Get-JsonValue $item 'file' '')
            if ($file -and (Test-Path -LiteralPath (Join-Path $target.Dir $file))) { $entry.Source = Join-Path $target.Dir $file; $selectedProcessings += $entry }
            else { $skippedProcessings += $objName }
            continue
        }
        if ($backup) {
            $backupPath = Join-Path $target.Dir $backup
            if (-not (Test-Path -LiteralPath $backupPath)) { throw ("нет резервной копии {0}: откат {1} невозможен" -f $backupPath, $target.runId) }
            $entry.SourceB64 = $backupPath
            $selectedProcessings += $entry
        }
        elseif ([string](Get-JsonValue $item 'isNew' '') -eq 'yes' -and $ref) {
            $entry.Action = 'unregister'
            $entry.Ref = $ref
            $entry.Status = 'new'
            $file = [string](Get-JsonValue $item 'file' '')
            if ($file) { $entry.TempFile = Join-Path $target.Dir $file }
            $selectedProcessings += $entry
        }
        else { $skippedProcessings += $objName }
    }
    if ($selected.Count -eq 0 -and $selectedProcessings.Count -eq 0) { Write-Line 'В этом обновлении нет ни расширений, ни обработок с резервной копией: откатывать нечего.' 'Yellow'; Set-DeployReportResult 'unchanged'; exit 0 }

    $returned = @(@($selected | ForEach-Object { $_.Name }) + @($selectedProcessings | Where-Object { $_.Action -eq 'register' } | ForEach-Object { $_.ObjName }))
    $changes = New-Object System.Collections.Generic.List[string]
    $changes.Add(("Точно откатить изменения выпуска {0} в базе {1}?" -f $target.runId, $script:ProdBase))
    if ($returned.Count -gt 0) { $changes.Add(('Восстановить из копий: ' + ($returned -join ', '))) }
    $removed = @($selectedProcessings | Where-Object { $_.Action -eq 'unregister' } | ForEach-Object { $_.ObjName })
    if ($removed.Count -gt 0) { $changes.Add(('Снять новые обработки из справочника: ' + ($removed -join ', '))) }
    if ($skippedNew.Count -gt 0) { $changes.Add(('Останутся в базе новые расширения: ' + ($skippedNew -join ', '))) }
    if ($skippedProcessings.Count -gt 0) { $changes.Add(('Останутся обработки без копий: ' + ($skippedProcessings -join ', '))) }
    $sure = Confirm-Ui -Question ($changes -join [Environment]::NewLine) -Yes 'Откатить изменения выпуска' -No 'Отмена' -DangerYes -DefaultNo
    if ($sure -ne $true) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не откатывал.'; exit 0 }
    Complete-DeployPipelineStep -Id release-history
    Start-DeployPipelineStep -Id preflight
    $mode = 'rollback'
    $rollbackOf = [string]$target.runId
    $ciLines.Add(("Откат к состоянию до обновления {0} ({1})." -f $target.runId, (Get-DeployLabel $target)))
    $rollbackNames = @(@($selected | ForEach-Object { $_.Name }) + @($selectedProcessings | ForEach-Object { $_.ObjName })) -join ', '
    Write-RunLog ("Откат к состоянию до {0}: {1}" -f $target.runId, $rollbackNames)
    Write-Host ''
    Write-Line ("Откатываю изменения выпуска {1} в базе {0}: {2}" -f $script:ProdBase, $target.runId, $rollbackNames) 'Cyan'
}
else {
    $lastRun = $null
    $lastVerdict = $null
    if ($Resume) {
        $resumeSource = Get-DeployResumeSource
        $resumeOf = [string]$resumeSource.runId
        $resumeChecks = -not $resumeBeforeWrite
        $gateId = [string]$resumeSource.gate.run
        $verdictPath = Join-Path (Join-Path $runsRoot $gateId) 'verdict.json'
        if (-not [IO.File]::Exists($verdictPath)) { throw ("Продолжение: нет verdict.json исходного прогона {0}." -f $gateId) }
        $lastRun = Get-Item -LiteralPath (Split-Path -Parent $verdictPath)
        $lastVerdict = [IO.File]::ReadAllText($verdictPath) | ConvertFrom-Json
        Assert-ResumeProof $resumeSource $lastVerdict $verdictPath
        $resumeStep = if ($resumeBeforeWrite) { 'загрузка исходной выборки' } elseif ($resumeCardWork) { 'оставшиеся выбранные внешние обработки' } elseif ($resumeChecksOnly) { 'проверки после обновления' } else { 'действия после обновления' }
        Write-Line ("Продолжение обновления {0}. Следующий шаг: {1}. Проверенный прогон: {2}." -f $resumeOf,$resumeStep,$gateId)
    }
    elseif (Test-Path -LiteralPath $runsRoot) {
        $candidates = @(Get-ChildItem -LiteralPath $runsRoot -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending)
        foreach ($candidate in $candidates) {
            $verdictFile = Join-Path $candidate.FullName 'verdict.json'
            if (Test-Path -LiteralPath $verdictFile) {
                $candidateVerdict = (Get-Content -LiteralPath $verdictFile -Raw -Encoding UTF8) | ConvertFrom-Json
                # Каталог прогонов общий на несколько тестовых баз: прогон другой базы - не про этот temp (#7).
                $candidateBase = [string](Get-JsonValue $candidateVerdict 'baseKey' '')
                if ($candidateBase -and $script:TempBase -and $candidateBase -ine $script:TempBase) {
                    Write-RunLog ("Прогон {0} - базы {1}, а temp - {2}: не берётся" -f $candidate.Name, $candidateBase, $script:TempBase)
                    continue
                }
                $lastRun = $candidate
                $lastVerdict = $candidateVerdict
                break
            }
        }
    }
    # ** Хлебников С.Ю. 20261120 «Обновить подготовленным» - по прогону, с которым готовили (prepared.gate), а не по
    # последнему: подготовили красный A, потом прошёл зелёный B - применяется A, и вердикт - его.
    $preparedGateMissing = ''
    if ($ApplyPrepared -and $null -ne $prepared) {
        $preparedGateName = [string](Get-JsonValue $prepared 'gate' '')
        if ($preparedGateName) {
            $preparedGateDir = Join-Path $runsRoot $preparedGateName
            $preparedVerdictFile = Join-Path $preparedGateDir 'verdict.json'
            if (Test-Path -LiteralPath $preparedVerdictFile) {
                $lastRun = Get-Item -LiteralPath $preparedGateDir
                $lastVerdict = (Get-Content -LiteralPath $preparedVerdictFile -Raw -Encoding UTF8) | ConvertFrom-Json
            }
            else { $lastRun = $null; $lastVerdict = $null; $preparedGateMissing = $preparedGateName }
        }
    }
    # ** Хлебников С.Ю. 20261120 конец

    $ciLines = New-Object System.Collections.Generic.List[string]     # для отчёта
    $advice = New-Object System.Collections.Generic.List[object]      # рекомендации: Kind = do / dont / note
    # Итог гейта - справочно: обновлять или нет, решает человек. Но если гейта нет, он красный или его комплект
    # откатили - перед обновлением переспросить, а красное из гейта унести в отчёт с пометкой «проверить».
    $gateRisks = New-Object System.Collections.Generic.List[string]
    $gateRedItems = New-Object System.Collections.Generic.List[string]
    $gateRed = $false
    $riskReason = ''

    Write-UiSection 'ПОСЛЕДНИЙ ПРОГОН ГЕЙТА'
    if ($null -eq $lastRun -and $preparedGateMissing) {
        Write-Line ("  прогона подготовки {0} нет в папке прогонов" -f $preparedGateMissing) 'Yellow'
        $ciLines.Add(("Прогона подготовки {0} нет." -f $preparedGateMissing))
        $gateRisks.Add(("прогона {0}, с которым готовили обновление, нет" -f $preparedGateMissing))
    }
    elseif ($null -eq $lastRun) {
        Write-Line '  прогонов гейта нет' 'Yellow'
        $ciLines.Add('Прогонов гейта нет.')
        $gateRisks.Add('прогонов гейта нет')
        $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = 'не обновлять, пока комплект не прошёл гейт: .\run.cmd -Kit inbox\<дата>' })
    }
    else {
        $verdict = [string](Get-JsonValue $lastVerdict 'verdict' '')
        $decision = [string](Get-JsonValue $lastVerdict 'kitDecision' '')
        $kitText = [string](Get-JsonValue $lastVerdict 'kit' '')
        $runTime = [datetime]::ParseExact($lastRun.Name, 'yyyyMMdd-HHmmss', $null)
        $ageHours = [int]((Get-Date) - $runTime).TotalHours
        $verdictName = @{ GREEN = 'ЗЕЛЁНЫЙ'; YELLOW = 'ЖЁЛТЫЙ'; RED = 'КРАСНЫЙ' }
        $verdictText = $verdict
        if ($verdictName.ContainsKey($verdict)) { $verdictText = $verdictName[$verdict] }
        $color = 'Gray'
        if ($verdict -eq 'GREEN') { $color = 'Green' } elseif ($verdict -eq 'YELLOW') { $color = 'Yellow' } elseif ($verdict -eq 'RED') { $color = 'Red' }
        Write-Line ("  {0} · {1} ч назад · вердикт {2}" -f $lastRun.Name, $ageHours, $verdictText) $color
        $ciLines.Add(("Прогон гейта {0} ({1} ч до обновления): вердикт {2}." -f $lastRun.Name, $ageHours, $verdictText))
        if ($kitText) { Write-Line ("  комплект: {0}" -f $kitText) 'DarkGray'; $ciLines.Add(("Комплект: {0}." -f $kitText)) }
        $decisionNames = @{ kept = 'оставлен в базе'; rolledBack = 'откачен'; rollbackFailed = 'откат прошёл не полностью' }
        if ($decision -and $decision -ne 'kept' -and $decisionNames.ContainsKey($decision)) { Write-Line ("  комплект после вердикта: {0}" -f $decisionNames[$decision]) 'Yellow' }
        # Принятие в эталон вердикт этого прогона не меняет (он уже записан), но говорит: новое разобрано и признано
        # допустимым. Зелёным станет следующий прогон, который сравнится с этим эталоном.
        $acceptedFile = Join-Path $lastRun.FullName 'accepted.txt'
        $gateAccepted = (Test-Path -LiteralPath $acceptedFile)
        if ($gateAccepted) {
            $acceptedAt = ([string](@([System.IO.File]::ReadAllLines($acceptedFile, [System.Text.Encoding]::UTF8)) | Select-Object -First 1)) -replace '^time=', ''
            Write-Line ("  новое принято в эталон {0}" -f $acceptedAt) 'Green'
            $ciLines.Add(("Новое этого прогона принято в эталон {0}." -f $acceptedAt))
        }

        $badSteps = @(@(Get-JsonValue $lastVerdict 'steps' @()) | Where-Object { $_.status -eq 'FAIL' -or $_.status -eq 'WARN' })
        foreach ($step in $badSteps) {
            $stepColor = 'Yellow'
            if ($step.status -eq 'FAIL') { $stepColor = 'Red' }
            Write-Line ("  [{0}] {1}" -f $step.status, $step.name) $stepColor
            $ciLines.Add(("[{0}] {1}" -f $step.status, $step.name))
        }

        # Короткая часть разбора прогона: до 4 строк сразу, больше - в кликабельный кат.
        $reportFile = Join-Path $lastRun.FullName 'report.txt'
        if (Test-Path -LiteralPath $reportFile) {
            $inShort = $false
            $shortLines = New-Object System.Collections.Generic.List[string]
            foreach ($line in @([System.IO.File]::ReadAllLines($reportFile, [System.Text.Encoding]::UTF8))) {
                if ($line -eq 'КОРОТКО') { $inShort = $true; continue }
                if ($inShort) {
                    if ([string]::IsNullOrWhiteSpace($line)) { break }
                    $shortLines.Add($line.Trim())
                    $ciLines.Add($line.Trim())
                }
            }
            if ($shortLines.Count -gt 0 -and $shortLines.Count -le 4) {
                foreach ($sl in $shortLines) { Write-UiStyled -Text ('  ' + $sl) -Color 'Gray' }
            }
            elseif ($shortLines.Count -gt 4) {
                Write-UiFold -Title ("Разбор прогона ({0})" -f $shortLines.Count) -Summary 'краткие замечания из report.txt' -Lines $shortLines.ToArray() -Style 'warn'
            }
        }

        # Красное из гейта: упавшие шаги и красные строки разбора.
        if ($verdict -eq 'RED') { $gateRisks.Add(("гейт {0} красный" -f $lastRun.Name)); $gateRed = $true }
        if ($decision -eq 'rolledBack' -or $decision -eq 'rollbackFailed') { $gateRisks.Add('комплект последнего прогона гейта откатили: в temp не то, что он проверял') }
        foreach ($step in @($badSteps | Where-Object { $_.status -eq 'FAIL' })) {
            $detail = [string](Get-JsonValue $step 'detail' '')
            if ($detail) { $gateRedItems.Add(("{0}: {1}" -f $step.name, $detail)) } else { $gateRedItems.Add([string]$step.name) }
        }
        if (Test-Path -LiteralPath $reportFile) {
            foreach ($line in @([System.IO.File]::ReadAllLines($reportFile, [System.Text.Encoding]::UTF8))) {
                if ($line.TrimStart().StartsWith('[КРАСН]') -and $gateRedItems.Count -lt 40) { $gateRedItems.Add($line.Trim()) }
            }
        }

        # Рекомендации по итогу прогона.
        if ($decision -eq 'rolledBack' -or $decision -eq 'rollbackFailed') {
            $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = 'комплект последнего прогона откатили: в temp сейчас не то, что проверял гейт. Сначала прогон гейта заново' })
        }
        if ($verdict -eq 'GREEN') {
            $advice.Add([pscustomobject]@{ Kind = 'do'; Text = 'гейт зелёный: можно обновлять. Перед этим пройти сценарий проверки на temp, если он есть' })
        }
        elseif ($verdict -eq 'YELLOW' -and $gateAccepted) {
            $advice.Add([pscustomobject]@{ Kind = 'do'; Text = 'гейт жёлтый, его новое принято в эталон (разобрано): можно обновлять' })
        }
        elseif ($verdict -eq 'YELLOW') {
            $advice.Add([pscustomobject]@{ Kind = 'do'; Text = 'гейт жёлтый: посмотреть новое в report.txt. Если допустимо - обновлять' })
        }
        elseif ($verdict -eq 'RED') {
            $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = 'гейт красный: не обновлять, пока ошибки не исправлены или не признаны неважными' })
        }
        if (@($badSteps | Where-Object { $_.status -eq 'FAIL' -and ([string]$_.name).StartsWith('Обновить конфигурацию БД') }).Count -gt 0) {
            $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = 'в temp не прошло обновление конфигурации БД: расширение загружено, но к базе не применено и не проверено. Сначала довести гейт' })
        }
        if (@($badSteps | Where-Object { ([string]$_.name).StartsWith('Канареечный вход') -and $_.status -eq 'FAIL' }).Count -gt 0) {
            $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = 'в temp не удался вход: в рабочей будет так же' })
        }
        if ($ageHours -gt 24) {
            $advice.Add([pscustomobject]@{ Kind = 'note'; Text = ("прогону {0} ч: если temp с тех пор меняли, сначала новый прогон гейта" -f $ageHours) })
        }
    }
    if ($deniedFrom -ne $deniedTo) {
        $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = ("обновлять {0} только {1} (DeployDeniedFrom/To): обновлению нужен монопольный доступ" -f $script:ProdBase, (Get-DeployWindowText)) })
    } # ** Хлебников С.Ю. 20261124

    #endregion

    #region Сравнение расширений temp и рабочей

    Complete-DeployPipelineStep -Id verdict
    Start-DeployPipelineStep -Id compare-extensions
    Write-UiSection ("РАСШИРЕНИЯ: {0} ПРОТИВ {1}" -f $script:TempBase, $script:ProdBase)

    # Сравнение расширений и выгрузка обработок обеих баз выполняются параллельно по одному COM-сеансу на базу.
    if (-not $script:UiChannelDir) {
        Write-Host '  Читаю расширения и обработки обеих баз через внешнее соединение (только чтение, параллельно).' -ForegroundColor DarkGray
    }
    $prefetchActionReg = ''
    $prefetchActionIds = @()
    if (-not $Prepare -and $null -ne $lastVerdict) {
        $va = Get-JsonValue $lastVerdict 'verifiedActions' $null
        if ($null -ne $va -and $null -ne (Get-JsonValue $va 'dependencies' $null) -and [string](Get-JsonValue $va 'done' '')) {
            $prefetchActionReg = [string]$va.done
            $prefetchActionIds = @($va.ids | Where-Object { $_ })
        }
    }
    $tempExportParams = @{
        BaseName = $script:TempBase; User = $script:TempUser; Password = $script:TempPassword
        Dir = (Join-Path $script:RunDir 'processings\temp'); WithDates = $true; WithSchedules = $true
        WithExtensionStates = $true; CacheDir = $epfCacheDir
    }
    $prodExportParams = @{
        BaseName = $script:ProdBase; User = $script:ProdUser; Password = $script:ProdPassword
        Dir = (Join-Path $script:RunDir 'processings\prod'); WithDates = $true
        WithExtensionStates = $true; CacheDir = $epfCacheDir
        ReadActionRegister = $prefetchActionReg; ActionIds = $prefetchActionIds
    }
    $pairExport = Export-ProcessingsPair -TempParams $tempExportParams -ProdParams $prodExportParams
    $tempProcExport = $pairExport.Temp
    $prodProcExport = $pairExport.Prod
    $tempStates = [pscustomobject]@{
        Ok = ($tempProcExport.Ok -and $tempProcExport.ExtensionsOk)
        Error = $(if (-not $tempProcExport.Ok) { $tempProcExport.Error } else { $tempProcExport.ExtensionsError })
        Items = $tempProcExport.Extensions
    }
    $prodStates = [pscustomobject]@{
        Ok = ($prodProcExport.Ok -and $prodProcExport.ExtensionsOk)
        Error = $(if (-not $prodProcExport.Ok) { $prodProcExport.Error } else { $prodProcExport.ExtensionsError })
        Items = $prodProcExport.Extensions
    }
    $prefetchedActionDone = $prodProcExport.ActionDone
    $prefetchedActionDoneOk = [bool]$prodProcExport.ActionDoneOk
    if (-not $tempStates.Ok) { Write-Line ("  {0}: не прочитал - {1}" -f $script:TempBase, $tempStates.Error) 'Yellow' }
    Assert-ProdOpen $prodStates
    if (-not $prodStates.Ok) { Write-Line ("  {0}: не прочитал - {1}" -f $script:ProdBase, $prodStates.Error) 'Yellow' }

    $deployHistory = @(Get-DeployHistory)
    $extensions = New-Object System.Collections.Generic.List[object]
    foreach ($name in $deployExtensions) {
        $name = [string]$name
        $tempDir = Join-Path (Join-Path $mirrorRoot $script:TempBase) $name
        $prodDir = Join-Path (Join-Path $mirrorRoot $script:ProdBase) $name
        $entry = [pscustomobject]@{ Name = $name; Status = ''; Text = ''; TempDir = $tempDir; ProdDir = $prodDir; TempVersion = ''; ProdVersion = ''; Changed = 0
            SnapshotDir = ''; SnapshotTime = ''; ProdPresent = $false; ProdText = ''; ProdChanged = -1; InTemp = $false }

        $inTemp = $tempStates.Ok -and $tempStates.Items.ContainsKey($name)
        $inProd = $prodStates.Ok -and $prodStates.Items.ContainsKey($name)
        if ($inTemp) { $entry.TempVersion = $tempStates.Items[$name].Version }
        if ($inProd) { $entry.ProdVersion = $prodStates.Items[$name].Version }
        $entry.InTemp = $inTemp -or -not $tempStates.Ok
        $entry.ProdPresent = $inProd -or (-not $prodStates.Ok -and (Test-Path -LiteralPath (Join-Path $prodDir 'Configuration.xml')))

        # Что в рабочей поменялось с прошлого раза (для «как есть»): хеш сейчас против хеша зеркала
        # и последнего выпуска гейта из deploy.json (если прошлый выпуск остановился на actionsFailed/checksFailed
        # и не успел обновить зеркало, хеш в deploy.json всё равно подтверждает выпуск гейтом).
        if ($inProd) {
            $currentHash = [string]$prodStates.Items[$name].Hash
            $savedHash = Get-MirrorHash $prodDir
            $historyHash = ''
            if ($currentHash -and $savedHash -ne $currentHash) {
                $targetId = if ($null -ne $deployTarget) { [string]$deployTarget.Identity } else { '' }
                $historyHash = Get-LastGateExtensionHash -History $deployHistory -Name $name -TargetId $targetId
            }
            if ($savedHash -and $savedHash -eq $currentHash) {
                $entry.ProdChanged = 0
                $entry.ProdText = 'в рабочей без изменений с прошлого обновления'
            }
            elseif ($historyHash -and $historyHash -eq $currentHash) {
                $entry.ProdChanged = 0
                $entry.ProdText = 'в рабочей без изменений с прошлого обновления'
                Write-RunLog ("  {0}: хеш в рабочей совпадает с последним выпуском гейта в истории (зеркало устарело)" -f $name)
            }
            elseif (-not $savedHash -and -not $historyHash) {
                $entry.ProdText = 'снимка после прошлого обновления нет'
            }
            else {
                $entry.ProdChanged = 1
                $entry.ProdText = 'в рабочей изменено после прошлого обновления (загружали руками?)'
            }
        }

        if (-not $tempStates.Ok -or -not $prodStates.Ok) {
            $entry.Status = 'unknown'
            $entry.Text = 'сравнить не удалось (см. выше): можно обновить, отчёт покажет разницу'
        }
        elseif (-not $inTemp -and -not $inProd) { $entry.Status = 'absent'; $entry.Text = 'нет ни в temp, ни в рабочей' }
        elseif (-not $inTemp) { $entry.Status = 'noTemp'; $entry.Text = "в $($script:TempBase) нет" }
        elseif (-not $inProd) { $entry.Status = 'new'; $entry.Text = "есть только в $($script:TempBase), в рабочей его ещё нет" }
        elseif ($tempStates.Items[$name].Hash -and $tempStates.Items[$name].Hash -eq $prodStates.Items[$name].Hash) { $entry.Status = 'same'; $entry.Text = 'одинаковое' }
        else { $entry.Status = 'changed'; $entry.Text = "изменено в $($script:TempBase), в рабочей - прежнее" }
        $extensions.Add($entry)
    }

    $pending = @($extensions | Where-Object { $_.Status -eq 'changed' -or $_.Status -eq 'new' -or $_.Status -eq 'unknown' })
    $fromTemp = @($extensions | Where-Object { $_.InTemp -and $_.Status -ne 'noTemp' -and $_.Status -ne 'absent' })
    $maxExtName = 0
    foreach ($entry in $extensions) { if ($entry.Name.Length -gt $maxExtName) { $maxExtName = $entry.Name.Length } }
    foreach ($entry in $extensions) {
        $padded = $entry.Name.PadRight($maxExtName)
        switch ($entry.Status) {
            'changed' {
                $ver = if ($entry.ProdVersion -or $entry.TempVersion) { "{0} → {1}" -f (Get-NonEmpty $entry.ProdVersion '?'), (Get-NonEmpty $entry.TempVersion '?') } else { 'отличается' }
                Write-Line ("  ~ {0} · {1} · обновить" -f $padded, $ver) 'Yellow'
            }
            'new' {
                $ver = if ($entry.TempVersion) { $entry.TempVersion } else { 'без версии' }
                Write-Line ("  + {0} · {1} · новое (в рабочей нет)" -f $padded, $ver) 'Yellow'
            }
            'same' {
                $ver = if ($entry.ProdVersion) { $entry.ProdVersion } elseif ($entry.TempVersion) { $entry.TempVersion } else { '' }
                if ($ver) { Write-Line ("  = {0} · {1} · без изменений" -f $padded, $ver) 'Green' }
                else { Write-Line ("  = {0} · без изменений" -f $padded) 'Green' }
            }
            'unknown' {
                Write-Line ("  ! {0} · сравнить не удалось (можно обновить)" -f $padded) 'Yellow'
            }
            default {
                Write-Line ("  - {0} · {1}" -f $padded, $entry.Text) 'DarkGray'
            }
        }
        if ($entry.ProdChanged -gt 0) {
            Write-Line ("    ! {0}" -f $entry.ProdText) 'Yellow'
        }
        elseif ($entry.ProdText -and $entry.ProdChanged -lt 0 -and $deployHistory.Count -eq 0) {
            Write-Line ("      ({0})" -f $entry.ProdText) 'DarkGray'
        }
    }
    $asisCandidates = @($extensions | Where-Object { $_.ProdPresent })
    if (@($asisCandidates | Where-Object { $_.ProdChanged -gt 0 }).Count -gt 0) {
        $advice.Add([pscustomobject]@{ Kind = 'note'; Text = 'в рабочей конфигурации расширений есть изменения с прошлой выгрузки: если их загрузили руками - «Обновить как есть»' })
    }
    if ($pending.Count -eq 0) {
        $advice.Add([pscustomobject]@{ Kind = 'note'; Text = 'по хеш-суммам расширения в рабочей такие же, как в temp: обновлять нечего (загрузить всё равно можно - «Обновить выбранные»)' })
    }
    foreach ($entry in @($pending | Where-Object { $_.Status -eq 'new' })) {
        $advice.Add([pscustomobject]@{ Kind = 'note'; Text = ("{0} в рабочую придёт впервые: после загрузки проверить у него «Безопасный режим» и «Защиту от опасных действий»" -f $entry.Name) })
    }

    Complete-DeployPipelineStep -Id compare-extensions
    # Внешние обработки и отчёты: файлы из справочника обеих баз, сравнение по хешу файла. Только чтение.
    Write-UiSection ("ВНЕШНИЕ ОБРАБОТКИ: {0} ПРОТИВ {1}" -f $script:TempBase, $script:ProdBase)
    if (-not $script:UiChannelDir) {
        Write-Host '  Выгружаю обработки и отчёты справочника «Дополнительные отчёты и обработки» обеих баз (только чтение).' -ForegroundColor DarkGray
    }
    $processingsPending = @()
    $skippedProcessings = New-Object System.Collections.Generic.List[string]
    Start-DeployPipelineStep -Id export-processings-temp
    Complete-DeployPipelineStep -Id export-processings-temp -Status $(if ($tempProcExport.Ok) { 'done' } else { 'failed' })
    Start-DeployPipelineStep -Id export-processings-prod
    Complete-DeployPipelineStep -Id export-processings-prod -Status $(if ($prodProcExport.Ok) { 'done' } else { 'failed' })
    if ($tempProcExport.Ok -and $prodProcExport.Ok) { Start-DeployPipelineStep -Id compare-processings }
    if (-not $tempProcExport.Ok) { Write-Line ("  {0}: не выгрузил - {1}" -f $script:TempBase, $tempProcExport.Error) 'Yellow' }
    if (-not $prodProcExport.Ok) { Write-Line ("  {0}: не выгрузил - {1}" -f $script:ProdBase, $prodProcExport.Error) 'Yellow' }
    if ($Resume -and -not $resumeBeforeWrite) { Assert-ResumeInstalled $prodStates $prodProcExport }
    if ($tempProcExport.Ok -and $prodProcExport.Ok) {
        # Сравнить не удалось - обработки не предлагаются: вслепую в рабочую их не пишем.
        $pinnedCards = @(if ($Resume) {
            foreach ($row in @($resumeSource.processings) + $resumeRepairs.ToArray()) {
                [pscustomobject]@{name=$row.name; ref=(Get-JsonValue $row 'cardRef' (Get-JsonValue $row 'ref' ''))}
            }
            foreach ($row in @(Get-JsonValue $lastVerdict 'kitProcessings' @())) {
                [pscustomobject]@{name=$row.objectName;ref=(Get-JsonValue $row 'targetRef' (Get-JsonValue $row 'ref' ''))}
            }
        })
        $processingsPending = Compare-Processings -TempExport $tempProcExport -ProdExport $prodProcExport -PinnedCards $pinnedCards -Skipped $skippedProcessings
        $newProcCount = @($processingsPending | Where-Object { $_.Status -eq 'new' }).Count
        $chgProcCount = $processingsPending.Count - $newProcCount
        $procSummary = "  {0}: {1}, {2}: {3} · обновить: {4}" -f $script:TempBase, $tempProcExport.Items.Count, $script:ProdBase, $prodProcExport.Items.Count, $processingsPending.Count
        if ($processingsPending.Count -gt 0) { $procSummary += (" (+{0}, ~{1})" -f $newProcCount, $chgProcCount) }
        if ($skippedProcessings.Count -gt 0) { $procSummary += (" · пропущено: {0}" -f $skippedProcessings.Count) }
        Write-Line $procSummary $(if ($processingsPending.Count -gt 0) { 'Gray' } else { 'DarkGray' })
        $shownProcLimit = 10
        $procLines = New-Object System.Collections.Generic.List[string]
        foreach ($proc in $processingsPending) {
            $mark = if ($proc.Status -eq 'new') { '+' } else { '~' }
            $titleSuffix = if ($proc.Title -and $proc.Title -ne $proc.ObjName) { " · $($proc.Title)" } else { '' }
            $procLines.Add(("{0} {1} · {2}{3}" -f $mark, $proc.ObjName, $proc.Text, $titleSuffix))
        }
        $inlineCount = if ($procLines.Count -le 12) { $procLines.Count } else { $shownProcLimit }
        for ($pi = 0; $pi -lt $inlineCount; $pi++) {
            $pColor = if ($processingsPending[$pi].Status -eq 'new') { 'Green' } else { 'Yellow' }
            Write-Line ('  ' + $procLines[$pi]) $pColor
        }
        if ($procLines.Count -gt $inlineCount) {
            $restLines = @($procLines.ToArray()[$inlineCount..($procLines.Count - 1)])
            foreach ($rl in $restLines) {
                Write-RunLog ('  ' + $rl)
                if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ('  ' + $rl) }
            }
            Write-UiFold -Title ("Ещё обработок к обновлению ({0})" -f $restLines.Count) -Summary 'полный список' -Lines $restLines -Style 'warn'
        }
        if ($skippedProcessings.Count -gt 0) {
            if ($null -ne $script:DeployReport) {
                Add-GateOperationLine -Context $script:DeployReport -Text ("  Пропущено карточек до сверки ({0}) — НЕ войдут в обновление:" -f $skippedProcessings.Count)
                foreach ($sl in $skippedProcessings) {
                    Add-GateOperationLine -Context $script:DeployReport -Text ('    ! ' + $sl)
                }
            }
            Write-UiFold -Title ("Пропущены карточки ({0})" -f $skippedProcessings.Count) -Summary 'ссылки/имена или свежее в рабочей' -Lines $skippedProcessings.ToArray() -Style 'warn' -Expanded -ConsoleLimit 25
            $advice.Add([pscustomobject]@{ Kind = 'dont'; Text = ("пропущено карточек внешних обработок ({0}) — они НЕ войдут в обновление до ручной сверки" -f $skippedProcessings.Count) })
        }
        if ($processingsPending.Count -gt 0 -and -not (Test-Path -LiteralPath $selfCheckEpf)) {
            $advice.Add([pscustomobject]@{ Kind = 'note'; Text = ("внешние обработки записывать нечем: нет {0} (SelfCheckEpf)" -f $selfCheckEpf) })
            $processingsPending = @()
        }
    }
    else {
        $advice.Add([pscustomobject]@{ Kind = 'note'; Text = 'внешние обработки сравнить не удалось: в этот раз они не обновляются' })
    }

    Complete-DeployPipelineStep -Id compare-processings -Status $(if ($tempProcExport.Ok -and $prodProcExport.Ok) { 'done' } else { 'skipped' })
    Start-DeployPipelineStep -Id selection
    Write-UiSection 'ЧТО ДАЛЬШЕ'
    foreach ($item in $advice) {
        $prefix = '  • '
        $color = 'Gray'
        if ($item.Kind -eq 'do') { $prefix = '  можно: '; $color = 'Green' }
        if ($item.Kind -eq 'dont') { $prefix = '  не советую: '; $color = 'Red' }
        Write-Line ($prefix + $item.Text) $color
    }

    if ($null -ne $lastVerdict -and (-not $ApplyPrepared -or (Get-JsonValue $prepared 'gate' ''))) {
        $prodActions = Get-JsonValue $lastVerdict 'verifiedActions' $null
        if (($resumeChecksOnly -or $resumeCardWork) -and -not (Get-JsonValue $resumeSource 'actions' $null)) { $prodActions = $null }
    }
    if ($StatusOnly) {
        Write-Host ''
        Set-DeployReportResult 'completed' -Show -Text 'Только просмотр (-StatusOnly): ничего не обновляю.'
        exit 0
    }

    #endregion

    #region Что обновлять

    if (-not (Test-UiCanAsk)) { throw 'обновление рабочей базы только из консоли: без человека скрипт ничего не обновляет' }
    # Прошлый откат подготовленного прошёл не полностью: ни новой подготовки, ни обновления - сначала восстановление (#10).
    if ($null -ne $prepared -and (Get-PreparedRollbackFailedText $prepared)) { throw (Get-PreparedRollbackFailedText $prepared) }
    if ($null -ne $prepared -and -not $Prepare -and -not $ApplyPrepared) {
        if (-not $Resume -or $resumeSource.mode -ne 'prepared' -or $resumeBeforeWrite -or $prepared.partial -or
            $prepared.runId -cne (Get-JsonValue $resumeSource 'preparedRun' '') -or $prepared.gate -cne $resumeSource.gate.run -or
            $prepared.target -cne $deployTarget.Identity -or $prepared.tempBase -ine $script:TempBase -or
            @($prepared.extensions).Count -ne @($resumeSource.extensions).Count) { throw (Get-PreparedBusyText 'Обновление одним проходом' $prepared) }
        foreach ($item in $prepared.extensions) {
            $applied = @($resumeSource.extensions | Where-Object { $_.name -eq $item.name -and (Get-JsonValue $_ 'stage' '') -eq 'applied' -and $_.newHash -ceq $item.tempHash })
            if (-not $item.tempHash -or $applied.Count -ne 1) { throw (Get-PreparedBusyText 'Продолжение' $prepared) }
        }
        $resumePreparedHash = (Get-FileHash -LiteralPath $preparedPath).Hash
    }

    # Кнопки - всегда, что бы ни показал гейт и сравнение: решает человек.
    # «Все» - все необновлённые (изменённые в temp, новые, несравнённые); если таких нет - все из temp заново.
    # «Выбранные» - список необновленных, галочки ставит человек. Замечания гейта после «Обновить все»
    # сбрасываются (принимаются в эталон): они либо исправлены, либо неважны.
    $allTargets = @($pending)
    if ($allTargets.Count -eq 0) { $allTargets = @($fromTemp) }
    $mode = ''
    if ($ApplyPrepared) {
        # Обновить подготовленным: что загружено при подготовке, то и применяется. Сверка: temp и рабочая с тех пор
        # не менялись (по хеш-суммам через внешнее соединение, если они читаются).
        if ($null -eq $prepared) { throw 'подготовленного обновления нет: сначала «Подготовить обновление рабочей»' }
        $failedText = Get-PreparedRollbackFailedText $prepared
        if ($failedText) { throw $failedText }
        if ([bool](Get-JsonValue $prepared 'partial' $false)) { throw 'подготовка не закончена (часть расширений не загрузилась): «Отменить подготовку рабочей» или «Подготовить обновление рабочей» заново' }
        if ([string](Get-JsonValue $prepared 'base' '') -ne $script:ProdBase) { throw ("подготовлено для базы {0}, а рабочая сейчас {1}" -f (Get-JsonValue $prepared 'base' '?'), $script:ProdBase) }
        $preparedRunId = [string](Get-JsonValue $prepared 'runId' '')
        $preparedWhen = [string](Get-JsonValue $prepared 'timeText' '')
        Write-UiSection 'ПОДГОТОВЛЕННОЕ ОБНОВЛЕНИЕ'
        Write-Line ("  подготовлено {0}: {1}" -f $preparedWhen, (Get-PreparedText $prepared))
        $preparedByName = @{}
        $preparedSelected = @()
        $preparedChanged = New-Object System.Collections.Generic.List[string]
        $preparedCompared = 0
        foreach ($item in @(Get-JsonValue $prepared 'extensions' @())) {
            $name = [string](Get-JsonValue $item 'name' '')
            $match = @($extensions | Where-Object { $_.Name -eq $name })
            if ($match.Count -eq 0) { throw ("в подготовленном обновлении есть {0}, а в DeployExtensions его нет" -f $name) }
            $backupPath = [string](Get-JsonValue $item 'backup' '')
            if ($backupPath -and -not (Test-Path -LiteralPath $backupPath)) { throw ("нет резервной копии подготовки {0}: «Отменить подготовку» и подготовить заново" -f $backupPath) }
            $preparedByName[$name] = $item
            $preparedSelected += $match[0]
            $tempThen = [string](Get-JsonValue $item 'tempHash' '')
            if ($tempThen -and $tempStates.Ok -and $tempStates.Items.ContainsKey($name) -and $tempStates.Items[$name].Hash) {
                $preparedCompared++
                if ($tempStates.Items[$name].Hash -ne $tempThen) { $preparedChanged.Add(("{0}: в {1} после подготовки изменено - в рабочую загружена версия на момент подготовки, не нынешняя" -f $name, $script:TempBase)) }
            }
            $prodThen = [string](Get-JsonValue $item 'prodHash' '')
            if ($prodThen -and $prodStates.Ok -and $prodStates.Items.ContainsKey($name) -and $prodStates.Items[$name].Hash) {
                $preparedCompared++
                if ($prodStates.Items[$name].Hash -ne $prodThen) { $preparedChanged.Add(("{0}: в {1} после подготовки что-то меняли (хеш расширения другой)" -f $name, $script:ProdBase)) }
            }
        }
        if ($preparedChanged.Count -gt 0) {
            foreach ($line in $preparedChanged) { Write-Line ('  ' + $line) 'Yellow' }
            # ** Хлебников С.Ю. 20261120 Изменения после подготовки - риск, как красный гейт: вопрос один, ответ «да» -
            # riskAccepted, и они уходят в отчёт и deploy.json. Надёжнее - «Подготовить обновление рабочей» заново.
            foreach ($line in $preparedChanged) { $gateRisks.Add(('после подготовки изменено - ' + $line)) }
            Write-RunLog ('Обновление подготовленным несмотря на: ' + ($preparedChanged -join '; '))
        }
        elseif ($preparedCompared -gt 0) { Write-Line ("  с подготовки {0} и {1} не менялись" -f $script:TempBase, $script:ProdBase) 'Green' }
        else { Write-Line '  сверить с подготовкой не удалось: хеш-суммы расширений через внешнее соединение не прочитаны' 'Yellow' }
        $mode = 'prepared'
    }
    if ($Resume) { $mode = if ($resumeBeforeWrite) { [string]$resumeSource.mode } elseif ($resumeCardWork) { 'resume-cards' } else { 'actions' } }
    if (-not $ApplyPrepared -and -not $Resume) {
    $modeMenu = New-Object System.Collections.Generic.List[object]
    $allExtensionsLabel = "Обновить все расширения из {0} в {1} ({2})" -f $script:TempBase, $script:ProdBase, (@($allTargets | ForEach-Object { $_.Name }) -join ', ')
    if ($processingsPending.Count -gt 0) { $allExtensionsLabel += ' и выбранные обработки' }
    $modeMenu.Add([pscustomobject]@{ Key = '1'; Label = $allExtensionsLabel })
    $modeMenu.Add([pscustomobject]@{ Key = '2'; Label = 'Обновить выбранные расширения' })
    if ($processingsPending.Count -gt 0) {
        $modeMenu.Add([pscustomobject]@{ Key = 'epf'; Label = ("Обновить только внешние обработки ({0}): без блокировок рабочей и обновления конфигурации БД" -f $processingsPending.Count) })
    }
    if ($null -ne $prodActions) {
        $modeMenu.Add([pscustomobject]@{ Key = 'actions'; Label = ('Выполнить только проверенные действия: ' + ($prodActions.ids -join ', ')) })
    }
    $modeMenu.Add([pscustomobject]@{ Key = 'asis'; Label = 'Обновить как есть: ничего не загружать, только обновить конфигурацию БД (изменения уже загружены руками)' })
    $modeMenu.Add([pscustomobject]@{ Key = 'exit'; Label = 'Выход' })
    $modeNotes = @()
    if ($pending.Count -eq 0 -and $fromTemp.Count -gt 0) { $modeNotes += 'необновлённых нет: в рабочей всё как в temp. «Обновить все» загрузит их заново' }
    if ($fromTemp.Count -eq 0) { $modeNotes += 'в temp нет ни одного расширения из DeployExtensions: загружать из temp неоткуда' }
    $modeHeader = ("Обновление {0}" -f $script:ProdBase)
    if ($Prepare) {
        # Подготовка: только расширения из temp. Внешние обработки записываются при обновлении; «как есть» здесь не нужно.
        $modeMenu = New-Object System.Collections.Generic.List[object]
        $modeMenu.Add([pscustomobject]@{ Key = '1'; Label = ("Подготовить все расширения из {0} в {1} ({2})" -f $script:TempBase, $script:ProdBase, (@($allTargets | ForEach-Object { $_.Name }) -join ', ')) })
        $modeMenu.Add([pscustomobject]@{ Key = '2'; Label = 'Подготовить выбранные расширения' })
        $modeMenu.Add([pscustomobject]@{ Key = 'exit'; Label = 'Выход' })
        $modeHeader = ("Подготовка обновления {0}" -f $script:ProdBase)
    }
    $modeIndex = Select-UiOne -Header $modeHeader -Items @($modeMenu | ForEach-Object { $_.Label }) -Notes $modeNotes
    if ($modeIndex -lt 0 -or $modeMenu[$modeIndex].Key -eq 'exit') { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не обновлял.'; exit 0 }
    $mode = $modeMenu[$modeIndex].Key
    if (($mode -eq '1' -or $mode -eq '2') -and $fromTemp.Count -eq 0 -and $processingsPending.Count -eq 0) { Write-Host 'В temp нечего брать: выход, ничего не обновлял.'; Set-DeployReportResult 'unchanged' -Text 'В temp нечего брать.'; exit 0 }
    }

    $selected = @()
    if ($resumeBeforeWrite -or $resumeCardWork) {
        $selected = @(foreach ($prior in @($resumeSource.extensions | Where-Object { -not $resumeCardWork })) {
            $match = @($fromTemp | Where-Object Name -eq $prior.name)
            if ($match.Count -ne 1) { throw ("Продолжение: расширение {0} отсутствует в текущем профиле или в тестовой базе." -f $prior.name) }
            $match[0]
        })
        $selectedProcessings = @(foreach ($prior in @($resumeSource.processings | Where-Object { -not $resumeCardWork -or $_.stage -eq 'pending' })) {
            $match = @($processingsPending | Where-Object { $_.ObjName -eq $prior.name -and $_.RefAtComparison -eq $prior.cardRef })
            if ($match.Count -ne 1) { throw ("Продолжение: карточка {0} изменилась или исключена из сравнения." -f $prior.name) }
            $match[0]
        })
        Assert-ResumeBeforeWrite $tempStates $prodStates $prodProcExport
    }
    elseif ($mode -eq '1') {
        $selected = @($allTargets)
    }
    elseif ($mode -eq 'prepared') {
        # Обновить подготовленным: ровно то, что загружено при подготовке.
        $selected = @($preparedSelected)
    }
    elseif ($mode -in @('epf', 'actions')) {
        $selected = @()
    }
    elseif ($mode -eq 'asis') {
        # Отмечены те, что изменились в рабочей с прошлой выгрузки; если таких нет или сравнить не с чем - все.
        if ($asisCandidates.Count -eq 0) { $asisCandidates = @($extensions) }
        $labels = @($asisCandidates | ForEach-Object { '{0}  {1}' -f $_.Name, (@($_.ProdText, 'в рабочей не найдено') | Where-Object { $_ } | Select-Object -First 1) })
        $preselected = @()
        for ($i = 0; $i -lt $asisCandidates.Count; $i++) { if ($asisCandidates[$i].ProdChanged -gt 0) { $preselected += $i } }
        if ($preselected.Count -eq 0) { $preselected = @(0..($asisCandidates.Count - 1)) }
        $picked = Select-UiMany -Header 'Каким расширениям обновить конфигурацию БД' -Items $labels -Preselected $preselected
        if ($null -eq $picked) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не обновлял.'; exit 0 }
        $selected = @($picked | Sort-Object | ForEach-Object { $asisCandidates[$_] })
    }
    else {
        # Список необновленных расширений; галочки ставит человек. Необновлённых нет - список всех из temp.
        $choices = @($pending)
        $header = ("Какие необновлённые расширения загрузить из {0} в {1}" -f $script:TempBase, $script:ProdBase)
        if ($choices.Count -eq 0) { $choices = @($fromTemp); $header = ("Необновлённых нет. Какие расширения загрузить из {0} в {1} заново" -f $script:TempBase, $script:ProdBase) }
        $labels = @($choices | ForEach-Object { '{0}  {1}' -f $_.Name, $_.Text })
        $filesWithActions = $processingsPending.Count -gt 0 -and $null -ne (Get-JsonValue $prodActions 'dependencies' $null) -and -not $Prepare
        $notes = @()
        if ($filesWithActions) { $notes = @('Enter без расширений — выбрать внешние файлы и выполнить доступные действия.') }
        $picked = if (-not $choices.Count -and $filesWithActions) { ,([int[]]@()) } else {
            Select-UiMany -Header $header -Items $labels -Notes $notes -AllowEmpty:$filesWithActions
        }
        if ($null -eq $picked) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не обновлял.'; exit 0 }
        $selected = @($picked | Sort-Object | ForEach-Object { $choices[$_] })
    }

    # Внешние обработки - отдельным списком после расширений. «Все» и «Только обработки» - отмечены все,
    # «Выбранные» и «подготовленным» - ни одной (подготовка касалась только расширений). В «как есть» обработки
    # не трогаются. Enter без отметок - не записывать ни одной и идти дальше с расширениями: раньше пустой выбор
    # не принимался, а Esc выходил из обновления - обновить расширения, не трогая обработки, было нельзя
    # (рабочая 19.11: в списке были обработки, которые в рабочей новее, чем в temp).
    if (-not $Resume -and $mode -notin @('asis','actions') -and -not $Prepare -and $processingsPending.Count -gt 0) {
        $procLabels = @($processingsPending | ForEach-Object {
            if ($_.Title -and $_.Title -ne $_.ObjName) { '{0}  {1}  ({2})' -f $_.ObjName, $_.Text, $_.Title }
            else { '{0}  {1}' -f $_.ObjName, $_.Text }
        })
        $procPreselected = @()
        if ($mode -eq '1' -or $mode -eq 'epf') {
            $procPreselected = @(for ($i = 0; $i -lt $processingsPending.Count; $i++) { if ($processingsPending[$i].Preselect) { $i } })
        }
        $procNotes = @(('Отмеченное запишется в {0} поверх того, что там есть: галочки по умолчанию стоят у новых карточек и файлов с подтверждённой более поздней датой. Если есть только дата карточки, реши вручную.' -f $script:ProdBase),
            'Enter без отметок - обработки не трогать.')
        $procPicked = Select-UiMany -Header ("Какие внешние обработки записать в {0}" -f $script:ProdBase) -Items $procLabels -Preselected $procPreselected -Notes $procNotes -AllowEmpty
        if ($null -eq $procPicked) { Write-DeployCancellation 'SelectProcessings'; exit 0 } # ** Хлебников С.Ю. 20261124
        if (@($procPicked).Count -eq 0) { Write-Line '  внешние обработки: не отмечено ни одной - не трогаю' }
        $selectedProcessings = @($procPicked | Sort-Object | ForEach-Object { $processingsPending[$_] })
    }
    if ($selected.Count -eq 0 -and $selectedProcessings.Count -eq 0 -and $mode -ne 'actions') { Set-DeployReportResult 'cancelled' -Show -Text 'Ничего не выбрано: выход, ничего не обновлял.'; exit 0 }
    Complete-DeployPipelineStep -Id selection
    Start-DeployPipelineStep -Id preflight
    $plannedHashes = @{}
    foreach ($entry in $selected) {
        if ($mode -eq 'prepared') { $plannedHashes[$entry.Name] = Get-JsonValue $preparedByName[$entry.Name] 'tempHash' '' }
        elseif ($tempStates.Ok -and $tempStates.Items.ContainsKey($entry.Name)) { $plannedHashes[$entry.Name] = $tempStates.Items[$entry.Name].Hash }
        else { $plannedHashes[$entry.Name] = '' }
    }
    if (-not $Prepare -and $mode -in @('1','2','prepared','actions','resume-cards') -and $null -ne (Get-JsonValue $prodActions 'dependencies' $null)) {
        if ($prefetchedActionDoneOk -and $prefetchActionReg -ceq [string]$prodActions.done -and ($prefetchedActionDone -is [hashtable])) {
            $doneBeforeRelease = $prefetchedActionDone
        } else {
            $progress = Read-ProdActionProgress $prodActions
            if ($progress.Ok -and $progress.Result -is [hashtable]) { $doneBeforeRelease = $progress.Result }
        }
    }
    if (-not $Prepare -and -not $Resume -and $mode -in @('1','2','prepared') -and $null -ne $prodActions -and
        $processingsPending.Count -and (Get-JsonValue (Get-JsonValue $lastVerdict 'checkedState' $null) 'ok' $false)) {
        $requirements = Get-JsonValue $prodActions 'dependencies' $null
        $requiredFiles = @(Get-JsonValue $lastVerdict 'kitProcessings' @())
        if ($null -ne $requirements) {
            Assert-GateActionDependencies $requirements $prodActions.ids
            $components = @(@($selected | ForEach-Object { 'extension/' + $_.Name }) + @($selectedProcessings | ForEach-Object { 'processing/' + $_.ObjName }))
            $possible = Get-ReleaseActionPlan $lastVerdict $prodStates $plannedHashes $prodProcExport $processingsPending $prodActions.ids $doneBeforeRelease
            $prerequisites = @{}
            $needed = @(for ($i = $possible.Ids.Count - 1; $i -ge 0; $i--) {
                $id = $possible.Ids[$i]
                if ($doneBeforeRelease.ContainsKey($id)) { continue }
                if ($prerequisites.ContainsKey($id) -or @($requirements.$id | Where-Object { $components -contains $_ }).Count) {
                    foreach ($dep in $requirements.$id) {
                        if ($dep -clike 'processing/*') { $dep }
                        elseif ($dep -clike 'after/*') { $prerequisites[$dep.Substring(6)] = $true }
                    }
                }
            })
            $requiredFiles = @(foreach ($dep in @($needed | Sort-Object -Unique)) { Get-ActionFileSpec $lastVerdict ($dep.Split('/',2)[1]) })
        }
        $addFiles = New-Object System.Collections.Generic.List[object]
        $null = @(Get-ActionProcessingProblems $lastVerdict $prodProcExport $selectedProcessings $processingsPending $tempProcExport -Files $requiredFiles -AddToSelection $addFiles)
        foreach ($file in $addFiles) {
            $selectedProcessings += $file
            $why = if ($null -ne $requirements) { @($prodActions.ids | Where-Object { $requirements.$_ -contains ('processing/' + $file.ObjName) }) -join ', ' } else { 'состав ранее проверенного прогона' }
            $line = "Добавлен проверенный файл $($file.ObjName) версии $($file.TempVersion). Требует: $why."
            Write-Line $line
            $ciLines.Add($line)
        }
    }
    if ($selectedProcessings.Count) {
        $hasVendor = @($selectedProcessings | Where-Object { $vendorProcessings -contains $_.ObjName }).Count -gt 0
        Update-SelfCheckEpf -RequireCurrent:$hasVendor
    }
    foreach ($proc in $selectedProcessings) {
        $proc | Add-Member -NotePropertyName Action -NotePropertyValue 'register' -Force
        # ** Хлебников С.Ю. 20261124 Проверенный файл поставщика переносится из temp побайтно.
        if ($vendorProcessings -contains $proc.ObjName) {
            $checked = Get-JsonValue $lastVerdict 'checkedState' $null
            $checkedFile = Get-JsonValue (Get-JsonValue $checked 'processings' $null) $proc.ObjName $null
            $wanted = ([string](Get-JsonValue $checkedFile 'hash' '')).Replace('-', '')
            if (-not (Get-JsonValue $checked 'ok' $false) -or $wanted -notmatch '^[0-9a-f]{64}$' -or
                $wanted -ne ([string]$proc.TempHash).Replace('-', '') -or (Get-FileHash -LiteralPath $proc.TempFile -Algorithm SHA256).Hash -ne $wanted) {
                throw ("{0}: SHA-256 файла поставщика не подтверждён проверенным прогоном temp" -f $proc.ObjName)
            }
        }
        # ** Хлебников С.Ю. 20261124 конец
        $proc | Add-Member -NotePropertyName Source -NotePropertyValue $proc.TempFile -Force
        $proc | Add-Member -NotePropertyName SourceB64 -NotePropertyValue '' -Force
        $proc | Add-Member -NotePropertyName Ref -NotePropertyValue '' -Force
    }

    # Что с чем сравнивает отчёт и чем откатывать. Из temp: было - рабочая, стало - temp, откат - резервная копия .cfe.
    # Как есть: было - прежняя выгрузка рабочей (до ручной загрузки), стало - рабочая сейчас, откат - загрузка
    # прежней выгрузки из файлов.
    foreach ($entry in $selected) {
        $entry | Add-Member -NotePropertyName Backup -NotePropertyValue '' -Force
        $entry | Add-Member -NotePropertyName NewFile -NotePropertyValue '' -Force
        $entry | Add-Member -NotePropertyName Loaded -NotePropertyValue $false -Force
        if ($mode -eq 'asis') {
            $entry | Add-Member -NotePropertyName OldDir -NotePropertyValue $entry.SnapshotDir -Force
            $entry | Add-Member -NotePropertyName NewDir -NotePropertyValue $entry.ProdDir -Force
            $entry | Add-Member -NotePropertyName RollbackDir -NotePropertyValue $entry.SnapshotDir -Force
        }
        else {
            $entry | Add-Member -NotePropertyName OldDir -NotePropertyValue $entry.ProdDir -Force
            $entry | Add-Member -NotePropertyName NewDir -NotePropertyValue $entry.TempDir -Force
            $entry | Add-Member -NotePropertyName RollbackDir -NotePropertyValue '' -Force
        }
    }

    if ($mode -eq 'prepared') {
        # Что было и что стало - из подготовки: версии, резервная копия (снята до загрузки), выгрузки для отчёта.
        foreach ($entry in $selected) {
            $item = $preparedByName[$entry.Name]
            $entry.Status = [string](Get-JsonValue $item 'status' 'changed')
            $entry.ProdVersion = [string](Get-JsonValue $item 'oldVersion' '')
            $entry.TempVersion = [string](Get-JsonValue $item 'newVersion' '')
            $entry.ProdPresent = ($entry.Status -ne 'new')
            $entry.Backup = [string](Get-JsonValue $item 'backup' '')
            $entry.NewFile = [string](Get-JsonValue $item 'newFile' '')
            $entry.Loaded = $true
            $entry.OldDir = ''
            $entry.NewDir = ''
            $keptDir = [string](Get-JsonValue $item 'oldDir' '')
            if ($keptDir -and (Test-Path -LiteralPath $keptDir)) { $entry.OldDir = $keptDir }
            $keptDir = [string](Get-JsonValue $item 'newDir' '')
            if ($keptDir -and (Test-Path -LiteralPath $keptDir)) { $entry.NewDir = $keptDir }
        }
    }
    # Порядок - как в DeployExtensions (нижний слой первым).
    Write-Host ''
    if ($mode -eq 'asis') { Write-Line ("Обновляю конфигурацию БД {0} как есть: {1}" -f $script:ProdBase, (@($selected | ForEach-Object { $_.Name }) -join ', ')) 'Cyan' }
    elseif ($Prepare) { Write-Line ("Готовлю обновление {0} (загрузка в конфигурацию без применения): {1}" -f $script:ProdBase, (@($selected | ForEach-Object { $_.Name }) -join ', ')) 'Cyan' }
    elseif ($mode -eq 'prepared') { Write-Line ("Обновляю {0} подготовленным: {1}" -f $script:ProdBase, (@($selected | ForEach-Object { $_.Name }) -join ', ')) 'Cyan' }
    elseif ($selected.Count -gt 0) { Write-Line ("Обновляю в {0}: {1}" -f $script:ProdBase, (@($selected | ForEach-Object { $_.Name }) -join ', ')) 'Cyan' }
    if ($selectedProcessings.Count -gt 0) { Write-Line ("Внешние обработки в {0}: {1}" -f $script:ProdBase, (@($selectedProcessings | ForEach-Object { $_.ObjName }) -join ', ')) 'Cyan' }

    # ** Хлебников С.Ю. 20261120 Что проверил прогон (#27): хеш-суммы temp на конец его проверок (checkedState в
    # verdict.json) против того, что сейчас уходит в рабочую. Разошлось - это другой комплект: риск, вопрос заново.
    # Снимка нет (старый прогон, «как есть», COM не прочитался) - честная отметка, не риск.
    $checkedNote = ''
    if ($null -ne $lastRun -and $mode -ne 'asis') {
        $checked = Get-JsonValue $lastVerdict 'checkedState' $null
        # Снимка нет или он не снялся - что проверено, видно по сведениям самопроверки «после» этого прогона (#7).
        if ($null -eq $checked -or -not [bool](Get-JsonValue $checked 'ok' $false)) {
            $evidence = Get-SelfCheckEvidence $lastRun.FullName
            if ($null -ne $evidence) { $checked = $evidence; Write-RunLog ("Что проверил прогон {0} - по сведениям самопроверки «после»" -f $lastRun.Name) }
        }
        if ($null -eq $checked) { $checkedNote = ("проверка этого состава не подтверждена: в прогоне {0} нет снимка temp" -f $lastRun.Name) }
        elseif (-not [bool](Get-JsonValue $checked 'ok' $false)) { $checkedNote = ("проверка этого состава не подтверждена: снимок temp прогона {0} не снялся ({1})" -f $lastRun.Name, [string](Get-JsonValue $checked 'error' '')) }
        else {
            $checkedExt = Get-JsonValue $checked 'extensions' $null
            $checkedProc = Get-JsonValue $checked 'processings' $null
            $fromSelfCheck = [bool](Get-JsonValue $checked 'fromSelfCheck' $false)
            $mismatch = New-Object System.Collections.Generic.List[string]
            $unconfirmed = New-Object System.Collections.Generic.List[string]
            $checkedBase = [string](Get-JsonValue $checked 'base' '')
            if ($checkedBase -and $script:TempBase -and $checkedBase -ine $script:TempBase -and $checkedBase -notlike ('*\' + $script:TempBase)) {
                $mismatch.Add(("прогон проверял другую базу ({0})" -f $checkedBase))
            }
            foreach ($checkEntry in $selected) {
                $nowHash = ''
                if ($mode -eq 'prepared') { $nowHash = [string](Get-JsonValue $preparedByName[$checkEntry.Name] 'tempHash' '') }
                elseif ($tempStates.Ok -and $tempStates.Items.ContainsKey($checkEntry.Name)) { $nowHash = [string]$tempStates.Items[$checkEntry.Name].Hash }
                $thenItem = $null
                if ($null -ne $checkedExt) { $thenItem = Get-JsonValue $checkedExt $checkEntry.Name $null }
                if ($null -eq $thenItem) { $mismatch.Add(("{0}: прогон его не проверял" -f $checkEntry.Name)); continue }
                $thenHash = [string](Get-JsonValue $thenItem 'hash' '')
                if (-not $nowHash -or -not $thenHash) { $unconfirmed.Add([string]$checkEntry.Name); continue }
                if ($nowHash -ne $thenHash) { $mismatch.Add(("{0}: в temp не то, что проверял прогон" -f $checkEntry.Name)) }
            }
            foreach ($checkProc in $selectedProcessings) {
                # Сведения самопроверки обработок не содержат: совпадение не установлено, но и не расхождение.
                if ($fromSelfCheck) { $unconfirmed.Add([string]$checkProc.ObjName); continue }
                $nowItem = @($tempProcExport.Items | Where-Object { $_.ObjName -eq $checkProc.ObjName } | Select-Object -First 1)
                $thenItem = $null
                if ($null -ne $checkedProc) { $thenItem = Get-JsonValue $checkedProc $checkProc.ObjName $null }
                if ($null -eq $thenItem) { $mismatch.Add(("{0}: прогон эту обработку не проверял" -f $checkProc.ObjName)); continue }
                if ($nowItem.Count -eq 0 -or -not [string]$nowItem[0].Hash) { $unconfirmed.Add([string]$checkProc.ObjName); continue }
                if ([string]$nowItem[0].Hash -ne [string](Get-JsonValue $thenItem 'hash' '')) { $mismatch.Add(("{0}: в temp не та обработка, что проверял прогон" -f $checkProc.ObjName)) }
            }
            if ($mismatch.Count -gt 0) {
                $gateRisks.Add(("состав расходится с проверенным прогоном {0}: {1}" -f $lastRun.Name, ($mismatch -join '; ')))
                foreach ($line in $mismatch) { Write-Line ('  ' + $line) 'Yellow' }
            }
            if ($unconfirmed.Count -gt 0) { $checkedNote = ("совпадение с проверенным не установлено (хеш не прочитан): {0}" -f ($unconfirmed -join ', ')) }
            elseif ($mismatch.Count -eq 0 -and ($selected.Count + @($selectedProcessings).Count) -gt 0) { Write-Line ("  состав совпадает с проверенным прогоном {0}" -f $lastRun.Name) 'Green' }
        }
        if ($checkedNote) { Write-Line ('  ' + $checkedNote) 'Yellow'; $ciLines.Add(($checkedNote + '.')) }
    }
    # ** Хлебников С.Ю. 20261120 конец

    # Гейт красный, его нет или комплект откатили: переспросить. Да - едем, красное гейта уходит в отчёт.
    $riskAccepted = $false
    if ($gateRisks.Count -gt 0) {
        $question = "Обновить {0}, хотя {1}? Красное из гейта попадёт в отчёт с пометкой «проверить работоспособность»." -f $script:ProdBase, ($gateRisks -join '; ')
        if ($Prepare) { $question = "Готовить обновление {0}, хотя {1}? Новые версии загрузятся в конфигурацию рабочей (без применения)." -f $script:ProdBase, ($gateRisks -join '; ') }
        $sure = Confirm-Ui -Question $question -Yes 'Да, обновлять' -No 'Нет, выйти'
        if ($sure -ne $true) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не обновлял.'; exit 0 }
        $riskAccepted = $true
        Write-RunLog ('Обновление несмотря на: ' + ($gateRisks -join '; '))
        Write-Line ("  Обновляю, несмотря на: {0}" -f ($gateRisks -join '; ')) 'Yellow'
        # ** Хлебников С.Ю. 20261120 Выпуск с красным гейтом - с причиной одной строкой: она уходит в deploy.json,
        # отчёт, статью и отметку released.txt прогона. Прогон остаётся красным, в эталон он сам не принимается.
        if ($gateRed) {
            for ($attempt = 1; $attempt -le 3 -and -not $riskReason; $attempt++) {
                $typedReason = Read-UiText -Prompt 'Причина выпуска с красным гейтом (одной строкой, попадёт в отчёт)' -CancelAsNull
                if ($null -eq $typedReason) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, ничего не обновлял.'; exit 0 }
                $riskReason = ([string]$typedReason).Trim()
                if (-not $riskReason) { Write-Line '  Без причины красный комплект не выпускаю: напиши её одной строкой (Esc - выйти).' 'Yellow' }
            }
            if (-not $riskReason) { Set-DeployReportResult 'cancelled' -Show -Text 'Причина не указана - выход, ничего не обновлял.'; exit 0 }
            Write-RunLog ('Причина выпуска с красным гейтом: ' + $riskReason)
            Write-Line ("  Причина: {0}" -f $riskReason) 'Yellow'
            $ciLines.Add(("Выпуск с красным гейтом, причина: {0}." -f $riskReason))
        }
        # ** Хлебников С.Ю. 20261120 конец
    }
}

if ($ApplyPrepared -and $null -ne $prepared -and $null -ne $prepared.PSObject.Properties['actionsHash']) {
    $preparedHash = [string]$prepared.actionsHash
    $runHash = [string](Get-JsonValue $prodActions 'sha256' '')
    if ($preparedHash -ne $runHash) { throw 'проверенный исполнитель изменился или утрачен после подготовки' }
}
# Подготовка сохраняет ссылку на проверенный прогон. Его EPF копируем при применении до первой записи.
$actionsWithTargets = $prodActions # ** Хлебников С.Ю. 20261124 Подготовка тоже проверяет данные до загрузки.
if ($Prepare -or $mode -in @('asis','epf','rollback')) { $prodActions = $null }
elseif ($null -ne $lastRun -and -not $resumeChecksOnly -and (-not $resumeCardWork -or $null -ne $prodActions) -and (-not $ApplyPrepared -or (Get-JsonValue $prepared 'gate' ''))) {
    $requested = @(Get-JsonValue $lastVerdict 'requestedActionIds' @() | Where-Object { $_ })
    $oldParams = Join-Path $lastRun.FullName 'actions\params.txt'
    if ($null -eq $prodActions -and ($requested.Count -gt 0 -or
            ((Test-Path -LiteralPath $oldParams) -and (Select-String -LiteralPath $oldParams -Pattern '^action=' -Quiet -Encoding UTF8)))) {
        throw 'нет подтверждённого исполнителя действий этого прогона: повтори проверку в тестовой базе'
    }
}
if ($null -ne $prodActions) {
    if ($resumeChecksOnly) { $requested = @(Get-JsonValue $lastVerdict 'requestedActionIds' @()) }
    if (($prodActions.ids -join '|') -cne ($requested -join '|')) { throw 'список проверенных действий отличается от заявленного' }
    if ($lastVerdict.baseKey -ine $script:TempBase -or $lastVerdict.kitDecision -in @('rolledBack','rollbackFailed')) {
        throw 'прогон действий относится к другой базе или комплект откачен'
    }
    if ($prodActions.done -cne [string](Get-Setting $cfg 'ActionsRegister' '') -or
        $prodActions.history -cne [string](Get-Setting $cfg 'HistoryRegister' '')) {
        throw 'регистры действий изменились после прогона: повтори проверку в тестовой базе'
    }
    try {
        $snapshot = Get-JsonValue $lastVerdict 'checkedState' $null
        if (-not (Get-JsonValue $snapshot 'ok' $false)) { throw ("Прогон {0} не сохранил состав базы {1}. Повтори тестовый прогон и проверь снимок состава." -f $lastRun.Name, $script:TempBase) }
        if ($null -ne (Get-JsonValue $prodActions 'dependencies' $null)) {
            Assert-GateActionDependencies $prodActions.dependencies $requested
            $scopedActionIds = @($requested)
            if ($Resume -and $null -ne $resumeSource.PSObject.Properties['plannedActionIds']) { $scopedActionIds = @($resumeSource.plannedActionIds) }
            $actionPlan = Get-ReleaseActionPlan $lastVerdict $prodStates $plannedHashes $prodProcExport $selectedProcessings $scopedActionIds $doneBeforeRelease
            if ($Resume -and $actionPlan.Ids.Count -ne $scopedActionIds.Count) { throw 'Изменились зависимости действий исходного выпуска. Сверьте состав базы.' }
            foreach ($id in $actionPlan.Deferred.Keys) {
                $note = "Отложено действие $id — $($actionPlan.Deferred[$id])"
                Write-Line $note 'Yellow'
                $ciLines.Add($note)
            }
            $prodActions = $prodActions.PSObject.Copy()
            $prodActions.ids = $actionPlan.Ids
        } else {
            Assert-ActionExtensionState $snapshot $prodStates $plannedHashes
        }
        if ($null -eq $actionPlan -and @(Get-JsonValue $lastVerdict 'kitProcessings' @() | Where-Object { $_ }).Count -gt 0) {
            if (-not $prodProcExport.Ok) { throw ("Не удалось прочитать файлы справочника в {0}. {1}. Проверь подключение и повтори сверку." -f $script:ProdBase, $prodProcExport.Error) }
            $problems = @(Get-ActionProcessingProblems $lastVerdict $prodProcExport $selectedProcessings $processingsPending $tempProcExport)
            if ($problems.Count) { throw ($problems -join [Environment]::NewLine) }
        }
    } catch {
        throw ("Перед выпуском в {0} сверка остановилась. Действия не запускались. Этот запуск ещё не закрывал базу. {1}" -f $script:ProdBase, $_.Exception.Message)
    }
    if ($null -ne $actionPlan -and $actionPlan.Ids.Count -eq 0) {
        $prodActions = $null
        $actionsWithTargets = $null
        if ($mode -eq 'actions' -and -not $Resume) {
            Set-DeployReportResult 'unchanged' -Show -Text 'Для действий нужны перечисленные выше компоненты. Запись не требуется.'
            exit 0
        }
    } else {
        $actionsWithTargets = $prodActions
        $workActions = Join-Path $script:RunDir 'actions'
        New-Item -ItemType Directory -Path $workActions -Force | Out-Null
        $deployActionEpf = Join-Path $workActions 'ДействияПослеОбновления.epf'
        Copy-VerifiedActionEpf $lastRun.FullName $deployActionEpf $prodActions.sha256
        if ($Resume -and -not $resumeBeforeWrite) { Assert-ResumeProgress }
    }
}
if ($Resume -and $null -ne $resumeSource.PSObject.Properties['deferredActions']) {
    if ($null -eq $actionPlan) { $actionPlan = [pscustomobject]@{Ids=@();Deferred=[ordered]@{}} }
    foreach ($row in $resumeSource.deferredActions.PSObject.Properties) { $actionPlan.Deferred[$row.Name] = $row.Value }
}
if ($null -ne $lastRun -and $null -ne $lastVerdict -and -not $Rollback) {
    $verdictBytes = [IO.File]::ReadAllBytes((Join-Path $lastRun.FullName 'verdict.json'))
    $verdictCopy = [Text.Encoding]::UTF8.GetString($verdictBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
    if ((ConvertTo-Json $lastVerdict -Depth 60 -Compress) -cne (ConvertTo-Json $verdictCopy -Depth 60 -Compress)) { throw 'Состав проверенного прогона изменился во время сверки.' }
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $actionVerdictHash = [BitConverter]::ToString($hasher.ComputeHash($verdictBytes)).Replace('-','') } finally { $hasher.Dispose() }
}

# ** Хлебников С.Ю. 20261124 Чтение до подготовки, блокировок, завершения сеансов и обновления.
if ($null -ne $actionsWithTargets -and $mode -notin @('asis','epf','rollback')) {
    $targetRules = Get-Setting $cfg 'DeployActionTargets' @{}
    $pins = @{}
    $checkedPins = Get-JsonValue $actionsWithTargets 'targetRuleHashes' $null
    if ($null -ne $checkedPins) {
        foreach ($entry in $checkedPins.PSObject.Properties) { $pins[$entry.Name] = $entry.Value }
    }
    $targetIds = @($actionsWithTargets.ids | Where-Object { $targetRules.ContainsKey($_) -or $pins.ContainsKey($_) })
    if ($targetIds.Count) {
        $checkTargets = {
            param($Line, $Register, $Rules, $Ids, $Library, $FakeScript, $FakeFile, $TargetServer, $TargetBase, $Pins)
            . $Library
            if ($FakeScript) { . $FakeScript; $connector = New-FakeComConnector $FakeFile }
            else { $connector = New-Object -ComObject V83.COMConnector }
            $connection = $null
            try {
                $connection = $connector.Connect($Line)
                Assert-GateActionTargets $connection $Register $Rules $Ids $TargetServer $TargetBase $Pins
            } finally {
                foreach ($obj in @($connection, $connector)) {
                    if ($null -ne $obj -and [Runtime.InteropServices.Marshal]::IsComObject($obj)) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($obj) }
                }
                [GC]::Collect()
                [GC]::WaitForPendingFinalizers()
            }
        }
        $argsForCheck = @((Get-ComConnectionLine $script:ProdBase $script:ProdUser $script:ProdPassword), [string](Get-Setting $cfg 'ActionsRegister' ''),
            $targetRules, $targetIds, (Join-Path $Root 'post-update.ps1'), $script:FakeComScript, [string]$env:CI_FAKE_COM, $script:Server, $script:ProdBase, $pins)
        $precheck = Invoke-UiBackground -Script $checkTargets -Arguments $argsForCheck -Title 'Проверить условия действий в рабочей базе' -TimeoutSec $comTimeoutSec
        if (-not $precheck.Ok) {
            $problem = Get-ActionErrorSummary (Get-MaskedLine $precheck.Error)
            Write-OperationEvent $script:GateOperation 'result' @{stage='actionPrecheck';status='failed'}
            throw ("Проверка перед выпуском: {0} В этом запуске рабочая база не изменена." -f $problem)
        }
        Write-OperationEvent $script:GateOperation 'result' @{stage='actionPrecheck';status='ok'}
    }
}
# ** Хлебников С.Ю. 20261124 конец

if ((Test-DeployHourDenied (Get-Date)) -and -not $Prepare) { throw ("сейчас {0} - обновлять рабочую в это время запрещено (DeployDeniedFrom/To): рабочую базу обновляем только {1}" -f (Get-Date -Format 'HH:mm'), (Get-DeployWindowText)) }

# Состав известен по результатам сверки. Метки window сохраняют прежний набор шагов защитного прогноза.
Complete-DeployPipelineStep -Id preflight
$needExclusive = (($selected.Count -gt 0 -or $null -ne $prodActions -or $resumeChecks) -and -not $Prepare)
$deployCanaries = @()
if (-not $Prepare -and ($selected.Count -gt 0 -or $resumeChecks)) { $deployCanaries = @(Get-GateCanaryProfiles $cfg -Deploy) }
$execution = @(
    @{ id='confirm-base'; title='Подтверждение рабочей базы'; operatorOnly=$true }
    if ($needExclusive) { @{ id='sessions'; title='Подготовка рабочей базы'; window=$true } }
    if (-not $Prepare -and ($selected.Count -or $selectedProcessings.Count -or $null -ne $prodActions -or $resumeChecks)) {
        @{ id='journal'; title='Открытие журнала выпуска' }
    }
    if ($Prepare -and $null -ne $prepared) { @{ id='undo-prepared'; title='Отмена прежней подготовки' } }
    if ($mode -eq 'prepared' -and $selected.Count) { @{ id='prepared-copies'; title='Резервные копии из подготовки' } }
    foreach ($entry in @($selected | Where-Object { $mode -ne 'prepared' })) {
        @{ id=(Get-DeployObjectStepId 'dump-prod' $entry.Name); title=("Выгрузить {0} из {1}" -f $entry.Name, $script:ProdBase); window=$true }
        if ($mode -notin @('asis','rollback')) {
            @{ id=(Get-DeployObjectStepId 'dump-temp' $entry.Name); title=("Выгрузить {0} из {1}" -f $entry.Name, $script:TempBase); window=$true }
        }
    }
    if ($mode -notin @('asis','prepared')) {
        foreach ($entry in $selected) {
            if ($entry.ProdPresent -or $entry.Status -eq 'unknown') {
                @{ id=(Get-DeployObjectStepId 'backup' $entry.Name); title=("Резервная копия {0}" -f $entry.Name); window=[bool]$entry.ProdPresent }
            }
            if ($mode -ne 'rollback') {
                @{ id=(Get-DeployObjectStepId 'take' $entry.Name); title=("Взять {0} из {1}" -f $entry.Name, $script:TempBase); window=$true }
            }
        }
    }
    if ($selected.Count -gt 0 -or $null -ne $prodActions -or $resumeChecks) { @{ id='verify-before-write'; title='Сверка перед записью' } }
    if ($mode -notin @('asis','prepared')) {
        foreach ($entry in $selected) {
            @{ id=(Get-DeployObjectStepId 'load' $entry.Name); title=("Загрузить {0} в {1}" -f $entry.Name, $script:ProdBase); window=$true }
        }
    }
    if ($Prepare) { @{ id='seal-prepared'; title='Сохранение подготовленного обновления' } }
    else {
        foreach ($entry in $selected) {
            @{ id=(Get-DeployObjectStepId 'apply' $entry.Name); title=("Обновить конфигурацию БД {0}" -f $entry.Name); window=$true }
        }
        $cardOccurrences = @{}
        foreach ($proc in $selectedProcessings) {
            $cardRef = [string](Get-JsonValue $proc 'RefAtComparison' (Get-JsonValue $proc 'RollbackCardRef' ''))
            if (-not $cardRef) { $cardRef = [string](Get-JsonValue $proc 'Ref' '') }
            if (-not $cardRef) { $cardRef = $proc.FileName }
            $cardKey = Get-DeployObjectStepId 'processing' ($proc.Action, $proc.ObjName, $cardRef -join '|')
            $cardOccurrences[$cardKey] = 1 + [int]$cardOccurrences[$cardKey]
            $cardStep = $cardKey
            if ($cardOccurrences[$cardKey] -gt 1) { $cardStep += '-' + $cardOccurrences[$cardKey] }
            $proc | Add-Member -NotePropertyName PipelineStep -NotePropertyValue $cardStep -Force
            @{ id=$cardStep; title=(Get-ProcessingStepTitle $proc); window=$true }
        }
        if ($null -ne $prodActions) {
            if ($resumeChecksOnly) { @{ id='verify-actions'; title='Сверка ранее выполненных действий' } }
            else { @{ id='actions'; title='Действия после обновления'; window=$true } }
        }
        if ($selected.Count -gt 0 -or $resumeChecks) {
            @{ id='apply-check'; title='Проверка применимости'; historyTitle='Проверка применимости расширений'; window=$true }
            foreach ($user in $deployCanaries) {
                if ($user.Mode -eq 'Missing' -and $user.Optional) { continue }
                $title = 'Канареечный вход'
                if ($user.Label) { $title += ': ' + $user.Label }
                # У именных профилей уникальное Name; единственный безымянный профиль — встроенный DeployAdmin.
                $canaryStep = if ($user.Name) { Get-DeployObjectStepId 'canary' $user.Name } else { 'canary-admin' }
                $user | Add-Member -NotePropertyName PipelineStep -NotePropertyValue $canaryStep -Force
                @{ id=$canaryStep; title=$title; window=$true }
            }
            @{ id='selfcheck'; title='Самопроверка на чтение'; window=$true }
        }
        if ($needExclusive) { @{ id='unlock'; title='Снятие блокировок' } }
        if ($needExclusive -and $plainLoginTimeoutSec -gt 0) {
            @{ id='plain-login'; title='Вход без кода разрешения'; window=($selected.Count -gt 0 -or $resumeChecks) }
        }
        @{ id='report'; title='Отчёт об изменениях' }
        @{ id='article'; title='Статья в базу знаний'; window=$true }
        if ($selected.Count -gt 0 -or $resumeChecks) { @{ id='mirror'; title='Сохранение состояния расширений' } }
        @{ id='release-record'; title='Итог выпуска' }
    }
)
Set-DeployPipelinePlan -Phase execution -Steps $execution
Start-DeployPipelineStep -Id confirm-base

# ** Хлебников С.Ю. 20261120 Сводка прямо перед вводом имени: цель, операция, что было и что станет, обработки
# (и ноль), гейт и причина выпуска - всё, что выше могло уехать за край экрана.
$confirmLines = New-Object System.Collections.Generic.List[string]
$operationNames = @{ 'resume-cards' = 'запись оставшихся обработок исходного выпуска'; 'actions' = 'выполнение проверенных действий'; '1' = 'обновление одним проходом (все из temp)'; '2' = 'обновление одним проходом (выбранные из temp)'; 'epf' = 'только внешние обработки'; 'asis' = 'обновление конфигурации БД как есть'; 'rollback' = 'откат'; 'prepared' = 'применение подготовленного' }
$operationText = 'обновление'
if ($operationNames.ContainsKey([string]$mode)) { $operationText = $operationNames[[string]$mode] }
if ($resumeChecksOnly) { $operationText = 'проверки оставленного обновления' }
if ($Prepare) { $operationText = 'подготовка: загрузка в конфигурацию без применения, пользователи работают' }
$confirmLines.Add(("Операция: {0}" -f $operationText))
if ($Resume) { $confirmLines.Add(("Продолжение выпуска {0}. Этап: {1}." -f $resumeOf,$resumeStep)) }
foreach ($confirmEntry in $selected) {
    $fromText = [string]$confirmEntry.ProdVersion
    if (-not $confirmEntry.ProdPresent) { $fromText = 'нет' } elseif (-not $fromText) { $fromText = '?' }
    $toText = [string]$confirmEntry.TempVersion
    if ($mode -eq 'rollback') { $toText = 'резервная копия' } elseif ($mode -eq 'asis') { $toText = 'как загружено' } elseif (-not $toText) { $toText = '?' }
    $confirmLines.Add(("  {0}: {1} -> {2}" -f $confirmEntry.Name, $fromText, $toText))
}
if ($selected.Count -eq 0) { $confirmLines.Add('  расширений: 0') }
$confirmLines.Add(("Внешние обработки: {0}" -f @($selectedProcessings).Count))
foreach ($confirmProc in $selectedProcessings) { $confirmLines.Add(("  {0}" -f $confirmProc.ObjName)) }
if ($null -ne $lastRun) { $confirmLines.Add(("Гейт: прогон {0}, вердикт {1}" -f $lastRun.Name, [string](Get-JsonValue $lastVerdict 'verdict' ''))) }
elseif ($mode -ne 'rollback') { $confirmLines.Add('Гейт: прогонов нет') }
if ($riskReason) { $confirmLines.Add(("Выпуск с красным гейтом, причина: {0}" -f $riskReason)) }
if ($mode -ne 'rollback' -and $checkedNote) { $confirmLines.Add(("Проверка: {0}" -f $checkedNote)) }
if ($null -ne $prodActions) { $confirmLines.Add(('Действия прогона {0}: {1}' -f $lastRun.Name, ($prodActions.ids -join ', '))) }
if ($null -ne $actionPlan -and $actionPlan.Deferred.Count) { $confirmLines.Add(('Отложены до установки зависимостей: ' + ($actionPlan.Deferred.Keys -join ', '))) }
if (-not $Prepare -and $deniedFrom -ne $deniedTo) { $confirmLines.Add(("Окно обновления: {0}" -f (Get-DeployWindowText))) } # ** Хлебников С.Ю. 20261124
Show-UiTitle -Text ("Перед записью в {0}" -f $script:ProdBase) -Kind 'warn' -More $confirmLines.ToArray()
Write-RunLog ('Сводка перед подтверждением: ' + ($confirmLines -join ' | '))
# ** Хлебников С.Ю. 20261120 конец

Write-Host ("  Это рабочая база. Чтобы продолжить, набери её имя ({0}) и Enter:" -f $script:ProdBase) -ForegroundColor Yellow
$typedName = Read-UiText -Prompt ("Это рабочая база. Чтобы продолжить, набери её имя ({0})" -f $script:ProdBase) -CancelAsNull
if ([string]::IsNullOrWhiteSpace($typedName)) { Write-DeployCancellation 'ConfirmBase'; exit 0 } # ** Хлебников С.Ю. 20261124
if ($typedName -cne $script:ProdBase) { throw 'имя базы набрано не так: обновление отменено' }
Write-RunLog 'Подтверждено именем базы'
Complete-DeployPipelineStep -Id confirm-base
# ** Хлебников С.Ю. 20261120 Пока ждали ввода имени, могло наступить запретное время: сверка ещё раз перед первой записью.
if ((Test-DeployHourDenied (Get-Date)) -and -not $Prepare) { throw ("пока ждал подтверждения, наступило {0} - обновлять рабочую в это время запрещено (DeployDeniedFrom/To): рабочую базу обновляем только {1}. В рабочую ничего не записано" -f (Get-Date -Format 'HH:mm'), (Get-DeployWindowText)) }

#endregion

#region Подготовка рабочей базы

# ** Хлебников С.Ю. 20261120 Прогноз длительности против конца окна: до первой записи, остановиться ещё можно.
if (-not $Prepare) {
    $forecastSeconds = 0.0
    foreach ($planned in $execution) { if ($planned['window']) { $forecastSeconds += [double](Get-StatPlan -Title $planned.title) } }
    $windowEnd = Get-DeployWindowEnd (Get-Date)
    if ($forecastSeconds -gt 0 -and $null -ne $windowEnd) {
        $finishAt = (Get-Date).AddSeconds($forecastSeconds)
        if ($finishAt -gt $windowEnd) {
            $goOn = Confirm-Ui -Question ("По прогнозу обновление займёт ~{0} мин и закончится около {1:HH:mm}, а окно обновления - до {2:HH:mm}. Начинать?" -f [Math]::Ceiling($forecastSeconds / 60), $finishAt, $windowEnd) -Yes 'Да, начинать' -No 'Нет, выйти'
            if ($goOn -ne $true) { Set-DeployReportResult 'cancelled' -Show -Text 'Выход, в рабочую ничего не записано.'; exit 0 }
            Write-RunLog ("Начато, хотя прогноз выходит за окно: до {0:HH:mm}, окно до {1:HH:mm}" -f $finishAt, $windowEnd)
        }
    }
}
# ** Хлебников С.Ю. 20261120 конец

# Подготовка рабочей базы (запрет регламентных заданий, проверка конфигураторов и сеансов). Свои изменения возвращаем через finally.
if ($needExclusive) { $script:ProdLockState = New-GateLockState }
try {

if ($needExclusive) {
    Start-DeployPipelineStep -Id sessions
    Write-UiSection 'Подготовка рабочей базы'
    $prepLink = Connect-ClusterAgent
    $prepTarget = Get-BaseInfo -Link $prepLink -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
    try {
        # Запись прошла, а чтение-подтверждение упало: JobsSet уже true - в locks.json это должно попасть и так.
        $script:DeployJobsReport = 'снятие не подтверждено'
        try { $jobsLocked = Set-GateJobsLock $script:ProdLockState $prepTarget { param($t) Read-BaseInfoAgain $t $script:ProdBase } }
        finally { Save-ProdLockFile }
        if (-not $jobsLocked) { $script:DeployJobsReport = 'стоял до обновления, оставлен' }
        if ($jobsLocked) {
            Write-Line '  поставил блокировку регламентных заданий на время обновления; в конце сниму' 'Green'
        }
        else { Write-Line '  блокировка регламентных заданий уже стоит, оставляю её' }
    }
    catch {
        $prepTarget = $null
        Write-Line ("  блокировку регламентных заданий поставить не смог: {0}" -f $_.Exception.Message) 'Yellow'
        Write-Line '  без неё регламентное задание может сорвать обновление БД; блокировку сеансов тоже не поставить' 'Yellow'
    }

    # Открытый конфигуратор рабочей базы.
    $sessions = @(Get-BaseSessions $prepLink $script:ProdBase)
    foreach ($entry in @($sessions | Where-Object { $_.IsError })) { Write-Line ('  сеансы проверить не смог: ' + $entry.Text) 'Yellow' }
    $designers = @($sessions | Where-Object { -not $_.IsError -and $_.IsDesigner })
    if ($designers.Count -gt 0) {
        Write-Line ("  открыт конфигуратор {0}: закрой его, чтобы продолжить" -f $script:ProdBase) 'Yellow'
        foreach ($entry in $designers) { Write-Line ('    ' + $entry.Text) 'Yellow' }
        $answer = Read-UiChoice -Header ("Открыт конфигуратор {0}. Закрой его сам - скрипт увидит и продолжит, или:" -f $script:ProdBase) `
            -Keys @('1', '2') -Labels @('Закрыть отсюда (сеанс прерывается, несохранённые правки в нём пропадут)', 'Отмена') -CancelKey '2' -Poll {
            $now = @(Get-BaseSessions $prepLink $script:ProdBase)
            if (@($now | Where-Object { $_.IsError }).Count -eq 0 -and @($now | Where-Object { $_.IsDesigner }).Count -eq 0) { return 'closed' }
            return ''
        }
        if ($answer -eq '2') { throw [OperationCanceledException]::new(("открыт конфигуратор {0}, отмена по ответу" -f $script:ProdBase)) }
        if ($answer -eq '1') {
            foreach ($line in @(Stop-BaseSessions -Link $prepLink -BaseName $script:ProdBase -Designers)) { Write-Line ('  ' + $line) }
            $left = @()
            for ($wait = 0; $wait -lt 10; $wait++) {
                Wait-UiDelay -Seconds 3
                $left = @(Get-BaseSessions $prepLink $script:ProdBase | Where-Object { -not $_.IsError -and $_.IsDesigner })
                if ($left.Count -eq 0) { break }
            }
            if ($left.Count -gt 0) { throw ("конфигуратор {0} за 30 секунд не закрылся" -f $script:ProdBase) }
        }
        Write-Line '  конфигуратор закрыт' 'Green'
    }

    # Открытый конфигуратор temp: выгрузки расширений из temp (что ставить и отчёт об изменениях) с ним падают
    # «Ошибка блокировки информационной базы для конфигурирования». Закрыть до начала, а не узнать посреди.
    $tempSessions = @(Get-BaseSessions $prepLink $script:TempBase)
    foreach ($entry in @($tempSessions | Where-Object { $_.IsError })) { Write-Line ('  сеансы {0} проверить не смог: {1}' -f $script:TempBase, $entry.Text) 'Yellow' }
    $tempDesigners = @($tempSessions | Where-Object { -not $_.IsError -and $_.IsDesigner })
    if ($tempDesigners.Count -gt 0) {
        Write-Line ("  открыт конфигуратор {0}: выгрузки из него с ним не пройдут" -f $script:TempBase) 'Yellow'
        foreach ($entry in $tempDesigners) { Write-Line ('    ' + $entry.Text) 'Yellow' }
        $answer = Read-UiChoice -Header ("Открыт конфигуратор {0}. Закрой его сам - скрипт увидит и продолжит, или:" -f $script:TempBase) `
            -Keys @('1', '2') -Labels @('Закрыть отсюда (сеанс прерывается, несохранённые правки в нём пропадут)', 'Отмена') -CancelKey '2' -Poll {
            $now = @(Get-BaseSessions $prepLink $script:TempBase)
            if (@($now | Where-Object { $_.IsError }).Count -eq 0 -and @($now | Where-Object { $_.IsDesigner }).Count -eq 0) { return 'closed' }
            return ''
        }
        if ($answer -eq '2') { throw [OperationCanceledException]::new(("открыт конфигуратор {0}, отмена по ответу" -f $script:TempBase)) }
        if ($answer -eq '1') {
            foreach ($line in @(Stop-BaseSessions -Link $prepLink -BaseName $script:TempBase -Designers)) { Write-Line ('  ' + $line) }
            $left = @()
            for ($wait = 0; $wait -lt 10; $wait++) {
                Wait-UiDelay -Seconds 3
                $left = @(Get-BaseSessions $prepLink $script:TempBase | Where-Object { -not $_.IsError -and $_.IsDesigner })
                if ($left.Count -eq 0) { break }
            }
            if ($left.Count -gt 0) { throw ("конфигуратор {0} за 30 секунд не закрылся" -f $script:TempBase) }
        }
        Write-Line ("  конфигуратор {0} закрыт" -f $script:TempBase) 'Green'
    }

    function Read-ProdLockDurationMinutes {
        param([string]$CancelMessage = 'Закрытие базы отменено до установки блокировки.')
        do {
            $typed = Read-UiText -Prompt 'На сколько минут планируется закрыть базу? Этот срок увидят пользователи' -Default ([string]($sessionLockHours * 60)) -CancelAsNull
            if ($null -eq $typed) { throw [OperationCanceledException]::new($CancelMessage) }
            $minutes = 0
            if ([int]::TryParse($typed, [ref]$minutes) -and $minutes -gt 0) { return $minutes }
            Write-Line 'Введите целое число минут больше нуля.' 'Yellow'
        } while ($true)
    }

    function Set-ProdSessionLock {
        # Блокировка начала сеансов рабочей. С Warn - начало в будущем (предупреждение пользователям): до него
        # сеансы пускаются, клиенты БСП раз в минуту видят блокировку, показывают предупреждение со временем
        # и в это время закрываются сами; оставшихся перед загрузкой завершает Wait-ProdWarnLock. Без предупреждения -
        # сразу (начало на 30 минут назад: часы сервера и этой машины могут расходиться).
        param($Target, [switch]$Warn)
        if ($null -eq $Target) { Write-Line '  блокировку начала сеансов поставить не смог (нет входа в свойства базы): сеансы могут вернуться' 'Yellow'; return }
        $infoBase = Read-BaseInfoAgain $Target $script:ProdBase
        if ([bool]$infoBase.SessionsDenied) {
            $existing = [string]$infoBase.PermissionCode
            if ($existing -cne $script:UnlockCode) {
                throw ("в {0} уже стоит чужая блокировка сеансов с другим кодом: впиши его в UnlockCode или сними блокировку" -f $script:ProdBase)
            }
            $now = Get-Date
            if (($null -ne $infoBase.DeniedFrom -and [datetime]$infoBase.DeniedFrom -gt $now) -or
                ($null -ne $infoBase.DeniedTo -and ([datetime]$infoBase.DeniedTo).Year -ge 1900 -and [datetime]$infoBase.DeniedTo -lt $now)) {
                throw 'в свойствах уже стоит блокировка начала сеансов с другим периодом, оставляю её расписание'
            }
            $script:DeploySessionsReport = 'стояла до обновления, оставлена'
            Write-Line '  блокировка начала сеансов уже стоит (код тот же), оставляю её'
            $script:SessionLockKept = $true
            if ($Warn) {
                Write-Line '  предупреждать не буду: блокировка уже стоит; оставшиеся сеансы завершу перед загрузкой'
                $script:WarnLockAt = Get-Date
            }
            return
        }
        if ([string]::IsNullOrEmpty($script:UnlockCode)) { $script:UnlockCode = '123'; Write-Line '  UnlockCode пустой: на этот запуск взят код разрешения входа по умолчанию. Задай свой: Настройки, Базы, UnlockCode.' }
        $start = Get-Date
        if ($Warn) {
            $script:WarnDurationMinutes = Read-ProdLockDurationMinutes -CancelMessage 'Предупреждение отменено до отправки.'
            $start = (Get-Date).AddSeconds($deployWarnMinutes * 60)
        }
        $lockMinutes = $sessionLockHours * 60
        if ($Warn -and $script:WarnDurationMinutes -gt $lockMinutes) { $lockMinutes = $script:WarnDurationMinutes }
        elseif (-not $Warn -and $script:ImmediateLockDurationMinutes -gt $lockMinutes) { $lockMinutes = $script:ImmediateLockDurationMinutes }
        $until = $start.AddMinutes($lockMinutes)
        $from = $start
        if (-not $Warn) {
            $from = $start.AddMinutes(-30)
            if ($script:ImmediateLockDurationMinutes -gt 0) {
                $message = "Идёт обновление. Плановая длительность блокировки — {0} мин." -f $script:ImmediateLockDurationMinutes
            }
            else {
                $message = "Идёт обновление расширений, база заблокирована до {0}" -f $until.ToString('HH:mm')
            }
        }
        else {
            $message = "В {0} база закроется для обновления ориентировочно на {1} мин. Сохраните работу и выйдите из программы до {0}." -f $start.ToString('HH:mm'), $script:WarnDurationMinutes
        }
        $script:DeploySessionsReport = 'снятие не подтверждено'
        try { Set-GateSessionLock $script:ProdLockState $Target $from $until $script:UnlockCode $message { param($t) Read-BaseInfoAgain $t $script:ProdBase } }
        finally { Save-ProdLockFile }
        if (-not $Warn) {
            $script:ProdClosedAt = Get-Date
            Set-DeployPipelineDowntime -Active $true -At $script:ProdClosedAt
            if ($script:ImmediateLockDurationMinutes -gt 0) {
                Write-Line ("  поставил блокировку начала сеансов до {0} (плановая длительность — {1} мин); сниму в конце" -f $until.ToString('HH:mm'), $script:ImmediateLockDurationMinutes) 'Green'
                Write-RunLog ("Блокировка начала сеансов без предупреждения: плановая длительность {0} мин, технический срок до {1}" -f $script:ImmediateLockDurationMinutes, $until.ToString('HH:mm:ss'))
            }
            else {
                Write-Line ("  поставил блокировку начала сеансов до {0}; сниму в конце" -f $until.ToString('HH:mm')) 'Green'
            }
            return
        }
        $script:WarnLockAt = $start
        $script:WarnLockUntil = $until
        Write-Line ("  поставил блокировку начала сеансов с {0} до {1}: пользователи видят предупреждение, в {0} их программы закроются сами; сниму в конце" -f $start.ToString('HH:mm'), $until.ToString('HH:mm')) 'Green'
        Write-Line '  пока они сохраняются - выгрузки и резервные копии; загрузка в рабочую - после закрытия'
        Write-RunLog ("Предупреждение пользователей: блокировка начала сеансов с {0}, плановая длительность {1} мин" -f $start.ToString('HH:mm:ss'), $script:WarnDurationMinutes)
    }

    $canDeferImmediateLock = (-not $Prepare -and $mode -notin @('prepared', 'actions', 'resume-cards') -and $selected.Count -gt 0 -and $null -ne $prepTarget)
    $setOrDeferImmediateLock = {
        param([switch]$ForceImmediate)
        if ($ForceImmediate -or -not $canDeferImmediateLock) {
            Set-ProdSessionLock $prepTarget
            return $false
        }
        $preLockInfo = Read-BaseInfoAgain $prepTarget $script:ProdBase
        if ([bool]$preLockInfo.SessionsDenied) {
            Set-ProdSessionLock $prepTarget
            return $false
        }
        $script:PendingImmediateLock = $true
        Write-Line '  блокировку входа поставлю сразу после выгрузок и резервных копий (до записи)' 'DarkGray'
        return $true
    }
    # Другие сеансы рабочей базы. Обновлению БД нужен монопольный доступ.
    $others = @(Get-BaseSessions $prepLink $script:ProdBase | Where-Object { -not $_.IsError -and -not $_.IsDesigner })
    if ($others.Count -eq 0) {
        Write-Line ("  в {0} других сеансов нет" -f $script:ProdBase) 'Green'
        $null = & $setOrDeferImmediateLock
    }
    else {
        $sessionTexts = @($others | ForEach-Object { $_.Text })
        if ($others.Count -le 5) {
            Write-Line ("  в {0} есть сеансы: {1}" -f $script:ProdBase, $others.Count) 'Yellow'
            foreach ($entry in $others) { Write-Line ('    ' + $entry.Text) 'Yellow' }
        }
        else {
            $thinCount = @($sessionTexts | Where-Object { $_ -match 'тонкий клиент' }).Count
            $comCount = @($sessionTexts | Where-Object { $_ -match 'COMConsole' }).Count
            $otherCount = $others.Count - $thinCount - $comCount
            $kindParts = New-Object System.Collections.Generic.List[string]
            if ($thinCount -gt 0) { $kindParts.Add("тонких: $thinCount") }
            if ($comCount -gt 0) { $kindParts.Add("COM: $comCount") }
            if ($otherCount -gt 0) { $kindParts.Add("прочих: $otherCount") }
            $kindSummary = $kindParts -join ', '
            Write-RunLog ("  в {0} есть сеансы: {1} ({2})" -f $script:ProdBase, $others.Count, $kindSummary)
            foreach ($sText in $sessionTexts) { Write-RunLog ('    ' + $sText) }
            if ($null -ne $script:DeployReport) {
                Add-GateOperationLine -Context $script:DeployReport -Text ("  в {0} есть сеансы: {1} ({2})" -f $script:ProdBase, $others.Count, $kindSummary)
            }
            Write-UiFold -Title ("Сеансы в {0}: {1}" -f $script:ProdBase, $others.Count) -Summary $kindSummary -Lines $sessionTexts -Style 'warn' -ConsoleLimit 5
        }
        $script:LastSessionCount = $others.Count
        $continueLabel = 'Продолжить так (обновление БД может упереться в монопольную блокировку)'
        if ($selected.Count -gt 0 -and $null -ne $prodActions) {
            $continueLabel = 'Продолжить так (обновление БД может упереться в монопольную блокировку, а действия — в блокировки данных)'
        }
        elseif ($selected.Count -eq 0 -and $null -ne $prodActions) {
            $continueLabel = 'Продолжить так (без блокировки входа; действия могут упереться в блокировки данных)'
        }
        elseif ($selected.Count -eq 0 -and $resumeChecks) {
            $continueLabel = 'Продолжить так (без блокировки входа; проверки пойдут при работающих пользователях)'
        }
        $sessionKeys = @('1', '2', '3')
        $sessionLabels = @(
            $continueLabel,
            'Выйти',
            'Поставить блокировку начала сеансов без предупреждения, завершить сеансы и продолжить')
        $sessionDefault = ''
        if ($deployWarnMinutes -gt 0) {
            $sessionKeys += '4'
            $sessionLabels += ("Предупредить пользователей и закрыть базу через {0} мин; пока они сохраняются - выгрузки и резервные копии, оставшиеся сеансы завершить перед загрузкой" -f $deployWarnMinutes)
            $sessionDefault = '4'
        }
        $sessionHeader = 'В {0} есть сеансы: {1}. Можно дождаться, пока закончатся сами, или:'
        Set-DeployPipelineWait -Kind sessions -Active $true
        try {
            $answer = Read-UiChoice -Header ($sessionHeader -f $script:ProdBase, $others.Count) `
                -Keys $sessionKeys -CancelKey '2' -SessionLines @($others | ForEach-Object { $_.Text }) -DefaultKey $sessionDefault -Labels $sessionLabels -Poll {
                $now = @(Get-BaseSessions $prepLink $script:ProdBase)
                if (@($now | Where-Object { $_.IsError }).Count -gt 0) { return '' }
                if ($now.Count -eq 0) { return 'empty' }
                Update-UiSessionList -Lines @($now | ForEach-Object { $_.Text }) -Header ($sessionHeader -f $script:ProdBase, $now.Count)
                if ($now.Count -ne $script:LastSessionCount) {
                    $script:LastSessionCount = $now.Count
                    Write-Host ("  сеансов осталось: {0}" -f $now.Count) -ForegroundColor DarkGray
                }
                return ''
            }
        } finally { Set-DeployPipelineWait -Kind sessions -Active $false }
        if ($answer -eq '2') { throw [OperationCanceledException]::new(("в {0} есть сеансы, выход по ответу" -f $script:ProdBase)) }
        if ($answer -eq 'empty') { Write-Line '  сеансы закончились сами' 'Green'; $null = & $setOrDeferImmediateLock }
        if ($answer -eq '3') {
            $script:ImmediateLockDurationMinutes = 0
            if ($null -ne $prepTarget) {
                $preLockInfo = Read-BaseInfoAgain $prepTarget $script:ProdBase
                if (-not [bool]$preLockInfo.SessionsDenied) {
                    $script:ImmediateLockDurationMinutes = Read-ProdLockDurationMinutes -CancelMessage 'Закрытие базы отменено до установки блокировки.'
                }
            }
            $deferred = & $setOrDeferImmediateLock
            if (-not $deferred) { Stop-ProdSessionsForDeploy $prepLink }
        }
        if ($answer -eq '4') {
            if ($null -eq $prepTarget) {
                Write-Line '  предупредить пользователей не могу (нет входа в свойства базы): оставшиеся сеансы завершу перед загрузкой' 'Yellow'
                $script:WarnLockAt = Get-Date
            }
            else { Set-ProdSessionLock $prepTarget -Warn }
        }
        if ($answer -eq '1') {
            $script:ContinueWithProdSessions = $true
            $script:DeploySessionsReport = 'не ставилась (продолжено с сеансами)'
            Write-Line '  продолжаю с сеансами в базе'
        }
    }
    Complete-DeployPipelineStep -Id sessions
}
else {
    Write-Host ''
    if ($Prepare) { Write-Line ("Подготовка: блокировки {0} не ставятся, сеансы не завершаются - пользователи работают дальше на применённых версиях." -f $script:ProdBase) }
    else { Write-Line ("Только внешние обработки: блокировки {0} не нужны, пользователи работают дальше." -f $script:ProdBase) }
}

#endregion

#region Резервные копии, загрузка, обновление БД

$beforeDir = Join-Path $script:RunDir 'before'
$newDir = Join-Path $script:RunDir 'new'
New-Item -ItemType Directory -Path $beforeDir, $newDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd'
$failed = $false
$touched = New-Object System.Collections.Generic.List[object]
# Внешние обработки, которые этот запуск записал в справочник рабочей или снял оттуда (для отката и deploy.json).
$touchedProcessings = New-Object System.Collections.Generic.List[object]

$script:JournalOn = $false
if (-not $failed -and -not $Prepare -and (($selected.Count + @($selectedProcessings).Count) -gt 0 -or $null -ne $prodActions -or $resumeChecks)) {
    $script:JournalOn = $true
    Start-DeployPipelineStep -Id journal
    try { $script:JournalProcessStart = (Get-Process -Id $PID).StartTime.ToString('yyyy-MM-ddTHH:mm:ss') } catch { $script:JournalProcessStart = '' }
    $script:JournalGate = $null
    if ($null -ne $lastRun) { $script:JournalGate = [ordered]@{ verdictHash = $actionVerdictHash; run = $lastRun.Name; verdict = [string](Get-JsonValue $lastVerdict 'verdict' ''); kitSource = [string](Get-JsonValue $lastVerdict 'kitSource' '') } }
    foreach ($journalEntry in $selected) {
        $oldHashNow = ''
        $newHashNow = ''
        if ($mode -ne 'rollback' -and $mode -ne 'asis') {
            if ((Get-Variable -Name prodStates -ErrorAction SilentlyContinue) -and $null -ne $prodStates -and $prodStates.Ok -and $prodStates.Items.ContainsKey($journalEntry.Name)) { $oldHashNow = [string]$prodStates.Items[$journalEntry.Name].Hash }
            if ($mode -eq 'prepared') { $newHashNow = [string](Get-JsonValue $preparedByName[$journalEntry.Name] 'tempHash' '') }
            elseif ((Get-Variable -Name tempStates -ErrorAction SilentlyContinue) -and $null -ne $tempStates -and $tempStates.Ok -and $tempStates.Items.ContainsKey($journalEntry.Name)) { $newHashNow = [string]$tempStates.Items[$journalEntry.Name].Hash }
        }
        $journalEntry | Add-Member -NotePropertyName OldHash -NotePropertyValue $oldHashNow -Force
        $journalEntry | Add-Member -NotePropertyName NewHash -NotePropertyValue $newHashNow -Force
        $startStage = 'pending'
        if ($journalEntry.Backup) { $startStage = 'backup' }
        if ($mode -eq 'prepared') { $startStage = 'loaded' }
        $journalEntry | Add-Member -NotePropertyName Stage -NotePropertyValue $startStage -Force
    }
    foreach ($journalProc in $selectedProcessings) { $journalProc | Add-Member -NotePropertyName Stage -NotePropertyValue 'pending' -Force }
    if (-not (Save-DeployJournal -Step 'start')) { $failed = $true }
    Complete-DeployPipelineStep -Id journal -Status $(if ($failed) { 'failed' } else { 'done' })
}

if ($Prepare -and $null -ne $prepared) {
    # Повторная подготовка: в конфигурации рабочей лежат загруженные, не применённые версии прошлой подготовки.
    # Резервная копия и выгрузка сняли бы их, а не применённые, поэтому сначала прошлая подготовка отменяется.
    Write-Host ''
    Write-Line ("Прошлая подготовка от {0} ({1}): отменяю её, потом готовлю заново" -f (Get-JsonValue $prepared 'timeText' '?'), (Get-PreparedText $prepared)) 'Cyan'
    Start-DeployPipelineStep -Id undo-prepared
    if (-not (Undo-PreparedExtensions -Items @(Get-PreparedItems $prepared))) { throw ("прошлую подготовку отменить не удалось (см. выше): новая не начата, {0} оставлен" -f $preparedPath) }
    Remove-Item -LiteralPath $preparedPath -Force
    Complete-DeployPipelineStep -Id undo-prepared
    $prepared = $null
}
if ($mode -eq 'prepared') {
    Start-DeployPipelineStep -Id prepared-copies
    # Резервные копии подготовки - в папку этого запуска: по его deploy.json работает откат обновления.
    foreach ($entry in $selected) {
        if ($entry.Backup) {
            $backupCopy = Join-Path $beforeDir (Split-Path -Leaf $entry.Backup)
            Copy-Item -LiteralPath $entry.Backup -Destination $backupCopy -Force
            $entry.Backup = $backupCopy
        }
        $touched.Add($entry)
    }
    Complete-DeployPipelineStep -Id prepared-copies
    Write-Line ("  загрузки нет: новые версии загружены в конфигурацию {0} при подготовке {1}; обновляю конфигурацию БД" -f $script:ProdBase, $preparedWhen)
}

# Выгрузки в файлы для отчёта об изменениях и для отката «как есть». Конфигуратору рабочей никто не мешает
# (открытый закрыт выше), пользователи - нет: монопольный доступ выгрузкам и резервным копиям не нужен, поэтому
# они выполняются до закрытия базы, а пары prod || temp идут параллельно. Неизменённое зеркало переиспользуется.
if ($selected.Count -gt 0 -and $mode -ne 'prepared') {
    Write-UiSection 'Выгрузки для отчёта об изменениях'
}
$snapshotRoot = Join-Path $script:RunDir 'prod-before'
foreach ($entry in @($selected | Where-Object { $mode -ne 'prepared' })) {
    $prodDumpStep = Get-DeployObjectStepId 'dump-prod' $entry.Name
    $tempDumpStep = Get-DeployObjectStepId 'dump-temp' $entry.Name
    $prodTitle = "Выгрузить {0} из {1}" -f $entry.Name, $script:ProdBase
    $tempTitle = "Выгрузить {0} из {1}" -f $entry.Name, $script:TempBase
    if ($mode -eq 'asis') {
        $entry.OldDir = ''
        $entry.RollbackDir = ''
        if (Test-Path -LiteralPath (Join-Path $entry.ProdDir 'Configuration.xml')) {
            $entry.SnapshotDir = Join-Path $snapshotRoot $entry.Name
            $entry.SnapshotTime = (Get-Item -LiteralPath (Join-Path $entry.ProdDir 'Configuration.xml')).LastWriteTime.ToString('dd.MM.yyyy HH:mm')
            New-Item -ItemType Directory -Path $snapshotRoot -Force | Out-Null
            Copy-Item -LiteralPath $entry.ProdDir -Destination $entry.SnapshotDir -Recurse -Force
            $entry.OldDir = $entry.SnapshotDir
            $entry.RollbackDir = $entry.SnapshotDir
        }
    }

    $skipProdDump = ($mode -notin @('asis', 'rollback') -and $entry.ProdChanged -eq 0 -and (Test-Path -LiteralPath (Join-Path $entry.ProdDir 'Configuration.xml')))
    $needTempDump = ($mode -notin @('asis', 'rollback'))
    $tempCurHash = ''
    if ($needTempDump -and $tempStates.Ok -and $tempStates.Items.ContainsKey($entry.Name)) {
        $tempCurHash = [string]$tempStates.Items[$entry.Name].Hash
    }
    $skipTempDump = ($needTempDump -and $tempCurHash -and (Get-MirrorHash $entry.TempDir) -eq $tempCurHash -and (Test-Path -LiteralPath (Join-Path $entry.TempDir 'Configuration.xml')))

    Start-DeployPipelineStep -Id $prodDumpStep
    if ($needTempDump) { Start-DeployPipelineStep -Id $tempDumpStep }

    $prodDump = $null
    $tempDump = $null
    if ($skipProdDump) {
        $entry.ProdPresent = $true
        $entry.OldDir = $entry.ProdDir
        Write-Line ("[OK]   {0}: зеркало актуально (пропущено)" -f $prodTitle) 'DarkGray'
        Complete-DeployPipelineStep -Id $prodDumpStep -Status skipped
    }
    if ($skipTempDump) {
        $entry.NewDir = $entry.TempDir
        Write-Line ("[OK]   {0}: зеркало актуально (пропущено)" -f $tempTitle) 'DarkGray'
        Complete-DeployPipelineStep -Id $tempDumpStep -Status skipped
    }

    if (-not $skipProdDump -and $needTempDump -and -not $skipTempDump) {
        # Запускаем выгрузки prod и temp одновременно, с автоматическим переходом на одиночный retry при -update.
        $pHasDump = Test-Path -LiteralPath (Join-Path $entry.ProdDir 'ConfigDumpInfo.xml')
        $tHasDump = Test-Path -LiteralPath (Join-Path $entry.TempDir 'ConfigDumpInfo.xml')
        $pCmd = @('/DumpConfigToFiles', ('"{0}"' -f $entry.ProdDir), '-Extension', $entry.Name)
        if ($pHasDump) { $pCmd += '-update' } else { if (Test-Path -LiteralPath $entry.ProdDir) { Remove-Item -LiteralPath $entry.ProdDir -Recurse -Force }; New-Item -ItemType Directory -Path $entry.ProdDir -Force | Out-Null }
        $tCmd = @('/DumpConfigToFiles', ('"{0}"' -f $entry.TempDir), '-Extension', $entry.Name)
        if ($tHasDump) { $tCmd += '-update' } else { if (Test-Path -LiteralPath $entry.TempDir) { Remove-Item -LiteralPath $entry.TempDir -Recurse -Force }; New-Item -ItemType Directory -Path $entry.TempDir -Force | Out-Null }

        $pairRes = @(Invoke-DesignerPair -Left @{ BaseName = $script:ProdBase; Command = $pCmd; LogName = ("dump_{0}_{1}.log" -f $script:ProdBase, $entry.Name); TimeoutSec = $timeoutLoadSec; Title = $prodTitle } `
            -Right @{ BaseName = $script:TempBase; Command = $tCmd; LogName = ("dump_{0}_{1}.log" -f $script:TempBase, $entry.Name); TimeoutSec = $timeoutLoadSec; Title = $tempTitle } `
            -ProgressTitle ("Выгрузить {0} из {1} и {2}" -f $entry.Name, $script:ProdBase, $script:TempBase))

        $pRes = $pairRes[0]
        $pAbsent = ($pRes.ExitCode -ne 0 -and $pRes.Text -match 'не найден')
        if ($pRes.ExitCode -ne 0 -and $pHasDump -and -not $pRes.TimedOut -and -not $pAbsent) {
            $prodDump = Update-Mirror -BaseName $script:ProdBase -Extension $entry.Name
        } else {
            if ($pAbsent -and (Test-Path -LiteralPath $entry.ProdDir)) { Remove-Item -LiteralPath $entry.ProdDir -Recurse -Force }
            $prodDump = [pscustomobject]@{ Ok = ($pRes.ExitCode -eq 0); Absent = $pAbsent; Dir = $entry.ProdDir; Detail = $pRes.Text }
        }
        $tRes = $pairRes[1]
        $tAbsent = ($tRes.ExitCode -ne 0 -and $tRes.Text -match 'не найден')
        if ($tRes.ExitCode -ne 0 -and $tHasDump -and -not $tRes.TimedOut -and -not $tAbsent) {
            $tempDump = Update-Mirror -BaseName $script:TempBase -Extension $entry.Name
        } else {
            if ($tAbsent -and (Test-Path -LiteralPath $entry.TempDir)) { Remove-Item -LiteralPath $entry.TempDir -Recurse -Force }
            $tempDump = [pscustomobject]@{ Ok = ($tRes.ExitCode -eq 0); Absent = $tAbsent; Dir = $entry.TempDir; Detail = $tRes.Text }
        }
    }
    else {
        if (-not $skipProdDump) { $prodDump = Update-Mirror -BaseName $script:ProdBase -Extension $entry.Name }
        if ($needTempDump -and -not $skipTempDump) { $tempDump = Update-Mirror -BaseName $script:TempBase -Extension $entry.Name }
    }

    if (-not $skipProdDump) {
        if ($prodDump.Ok) { $entry.ProdPresent = $true } elseif ($prodDump.Absent) { $entry.ProdPresent = $false }
        if ($Prepare -and $prodDump.Absent) { $entry.Status = 'new' }
        if ($prodDump.Ok) { Write-Line ("[OK]   {0}" -f $prodTitle) 'Green' }
        elseif ($prodDump.Absent) { Write-Line ("[OK]   {0}: в рабочей его нет" -f $prodTitle) 'Green' }
        else { Write-Line ("[WARN] {0}: {1}" -f $prodTitle, $prodDump.Detail) 'Yellow' }
        Complete-DeployPipelineStep -Id $prodDumpStep -Status $(if ($prodDump.Ok) { 'done' } elseif ($prodDump.Absent) { 'skipped' } else { 'failed' })
        if ($mode -eq 'asis') {
            $entry.NewDir = ''
            if ($prodDump.Ok) { $entry.NewDir = $entry.ProdDir }
            continue
        }
        $entry.OldDir = ''
        if ($prodDump.Ok) { $entry.OldDir = $entry.ProdDir }
    }
    if ($mode -eq 'asis') { continue }
    if ($mode -eq 'rollback') { $entry.NewDir = ''; continue }
    if (-not $skipTempDump) {
        $entry.NewDir = ''
        Complete-DeployPipelineStep -Id $tempDumpStep -Status $(if ($tempDump.Ok) { 'done' } else { 'failed' })
        if ($tempDump.Ok) {
            $entry.NewDir = $entry.TempDir
            if ($tempCurHash) { try { [System.IO.File]::WriteAllText((Join-Path $entry.TempDir 'hash.txt'), $tempCurHash) } catch { } }
            Write-Line ("[OK]   {0}" -f $tempTitle) 'Green'
        }
        else { Write-Line ("[WARN] {0}: {1}" -f $tempTitle, $tempDump.Detail) 'Yellow' }
    }
}

if ($mode -eq 'asis') {
    # Ничего не загружается: расширения уже в конфигурации рабочей. Откатывать - к прежней выгрузке.
    foreach ($entry in $selected) { $touched.Add($entry) }
    Write-Line '  загрузки нет: обновляю конфигурацию БД тем, что уже загружено в рабочую'
}
foreach ($entry in @($selected | Where-Object { $mode -ne 'asis' -and $mode -ne 'prepared' })) {
    $backupStep = Get-DeployObjectStepId 'backup' $entry.Name
    $takeStep = Get-DeployObjectStepId 'take' $entry.Name
    if (-not $entry.ProdPresent -and $entry.Status -eq 'unknown' -and $mode -ne 'rollback') {
        Start-DeployPipelineStep -Id $backupStep -Title ("Резервная копия {0}" -f $entry.Name)
        Complete-DeployPipelineStep -Id $backupStep -Status failed
        Write-Line ("[FAIL] Резервная копия {0}: неизвестно, есть ли оно в рабочей (сравнение и выгрузка не прошли) - без копии не гружу" -f $entry.Name) 'Red'
        $failed = $true; break
    }
    if ($entry.ProdPresent -and $mode -ne 'rollback') {
        # Одновременные резервная копия рабочей базы (backup) и получение .cfe из тестовой (take).
        Start-DeployPipelineStep -Id $backupStep -Title ("Резервная копия {0}" -f $entry.Name)
        Start-DeployPipelineStep -Id $takeStep
        $backup = Join-Path $beforeDir ("{0}_{1}_{2}.cfe" -f $script:ProdBase, $entry.Name, $stamp)
        $newFile = Join-Path $newDir ("{0}_{1}_{2}.cfe" -f $script:TempBase, $entry.Name, $stamp)
        $pair = @(Invoke-DesignerPair `
            -Left @{ BaseName = $script:ProdBase; Command = @('/DumpCfg', ('"{0}"' -f $backup), '-Extension', $entry.Name); LogName = ("backup_{0}.log" -f $entry.Name); TimeoutSec = $timeoutLoadSec; Title = ("Резервная копия {0}" -f $entry.Name) } `
            -Right @{ BaseName = $script:TempBase; Command = @('/DumpCfg', ('"{0}"' -f $newFile), '-Extension', $entry.Name); LogName = ("take_{0}.log" -f $entry.Name); TimeoutSec = $timeoutLoadSec; Title = ("Взять {0} из {1}" -f $entry.Name, $script:TempBase) } `
            -ProgressTitle ("Резервная копия и получение {0}" -f $entry.Name))
        $bRes = $pair[0]
        $tRes = $pair[1]
        if ($bRes.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $backup)) {
            Complete-DeployPipelineStep -Id $backupStep -Status failed
            Write-Line ("[FAIL] Резервная копия «{0}» из {1} не готова. Конфигуратор вернул код {2}. {3} Проверь файл {4} и журнал {5}. Для продолжения нужна читаемая копия." -f $entry.Name, $script:ProdBase, $bRes.ExitCode, $bRes.Text, $backup, $bRes.Log) 'Red'
            if ($tRes.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $newFile)) { Complete-DeployPipelineStep -Id $takeStep -Status failed }
            else { $entry.NewFile = $newFile; Complete-DeployPipelineStep -Id $takeStep }
            $failed = $true; break
        }
        $entry.Backup = $backup
        Complete-DeployPipelineStep -Id $backupStep
        Write-Line ("[OK]   Резервная копия {0}: before\{1}" -f $entry.Name, (Split-Path -Leaf $backup)) 'Green'
        if ($tRes.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $newFile)) {
            Complete-DeployPipelineStep -Id $takeStep -Status failed
            Write-Line ("[FAIL] Взять {0} из {1}: файл {2} не готов для загрузки. Код Конфигуратора {3}. {4} Проверь выгрузку по журналу {5}." -f $entry.Name, $script:TempBase, $newFile, $tRes.ExitCode, $tRes.Text, $tRes.Log) 'Red'
            $failed = $true; break
        }
        Complete-DeployPipelineStep -Id $takeStep
        $entry.NewFile = $newFile
        Set-StatSize -Ext $entry.Name -Path $newFile
        Write-Line ("[OK]   Взять {0} из {1}: {2} с" -f $entry.Name, $script:TempBase, $tRes.Seconds) 'Green'
        continue
    }
    if ($entry.ProdPresent) {
        Start-DeployPipelineStep -Id $backupStep -Title ("Резервная копия {0}" -f $entry.Name)
        $backup = Join-Path $beforeDir ("{0}_{1}_{2}.cfe" -f $script:ProdBase, $entry.Name, $stamp)
        $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/DumpCfg', ('"{0}"' -f $backup), '-Extension', $entry.Name) `
            -LogName ("backup_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Резервная копия {0}" -f $entry.Name)
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $backup)) {
            Complete-DeployPipelineStep -Id $backupStep -Status failed
            Write-Line ("[FAIL] Резервная копия «{0}» из {1} не готова. Конфигуратор вернул код {2}. {3} Проверь файл {4} и журнал {5}. Для продолжения нужна читаемая копия." -f $entry.Name, $script:ProdBase, $result.ExitCode, $result.Text, $backup, $result.Log) 'Red'
            $failed = $true; break
        }
        $entry.Backup = $backup
        Complete-DeployPipelineStep -Id $backupStep
        Write-Line ("[OK]   Резервная копия {0}: before\{1}" -f $entry.Name, (Split-Path -Leaf $backup)) 'Green'
    }
    else { Complete-DeployPipelineStep -Id $backupStep -Status skipped }
    if ($mode -eq 'rollback') { Set-StatSize -Ext $entry.Name -Path $entry.NewFile; continue }

    Start-DeployPipelineStep -Id $takeStep
    $newFile = Join-Path $newDir ("{0}_{1}_{2}.cfe" -f $script:TempBase, $entry.Name, $stamp)
    $result = Invoke-Designer -BaseName $script:TempBase -Command @('/DumpCfg', ('"{0}"' -f $newFile), '-Extension', $entry.Name) `
        -LogName ("take_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Взять {0} из {1}" -f $entry.Name, $script:TempBase)
    if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $newFile)) {
        Complete-DeployPipelineStep -Id $takeStep -Status failed
        Write-Line ("[FAIL] Взять {0} из {1}: файл {2} не готов для загрузки. Код Конфигуратора {3}. {4} Проверь выгрузку по журналу {5}." -f $entry.Name, $script:TempBase, $newFile, $result.ExitCode, $result.Text, $result.Log) 'Red'
        $failed = $true; break
    }
    Complete-DeployPipelineStep -Id $takeStep
    $entry.NewFile = $newFile
    Set-StatSize -Ext $entry.Name -Path $newFile
    Write-Line ("[OK]   Взять {0} из {1}: {2} с" -f $entry.Name, $script:TempBase, $result.Seconds) 'Green'
}

$verifyBeforeWrite = ($selected.Count -gt 0 -or $null -ne $prodActions -or $resumeChecks) -and -not $failed
if ($verifyBeforeWrite) { Start-DeployPipelineStep -Id verify-before-write }
if ($Prepare -and -not $failed) {
    # Выгрузки «было» и «стало» - в папку подготовки: к обновлению зеркала могут уйти вперёд, а отчёт об изменениях
    # и версии строятся по ним. Не скопировалось - остаётся путь к зеркалу, подготовке это не мешает.
    foreach ($entry in $selected) {
        try {
            if ($entry.OldDir -and (Test-Path -LiteralPath $entry.OldDir)) {
                $keptRoot = Join-Path $script:RunDir 'prod-before'
                New-Item -ItemType Directory -Path $keptRoot -Force | Out-Null
                Copy-Item -LiteralPath $entry.OldDir -Destination (Join-Path $keptRoot $entry.Name) -Recurse -Force
                $entry.OldDir = Join-Path $keptRoot $entry.Name
            }
            if ($entry.NewDir -and (Test-Path -LiteralPath $entry.NewDir)) {
                $keptRoot = Join-Path $script:RunDir 'temp-new'
                New-Item -ItemType Directory -Path $keptRoot -Force | Out-Null
                Copy-Item -LiteralPath $entry.NewDir -Destination (Join-Path $keptRoot $entry.Name) -Recurse -Force
                $entry.NewDir = Join-Path $keptRoot $entry.Name
            }
        }
        catch { Write-Line ("  выгрузки {0} в папку подготовки не скопировались: {1}; отчёт возьмёт зеркало" -f $entry.Name, $_.Exception.Message) 'Yellow' }
    }
}
if ($Prepare -and -not $failed) {
    # Записывается до первой загрузки, как незаконченная: оборвётся посреди загрузки (окно закрыли, питание) -
    # «Обновить одним проходом» и откат не пойдут, пока подготовку не отменят или не повторят.
    $preparedGate = ''
    if ($null -ne $lastRun) { $preparedGate = [string]$lastRun.Name }
    Save-PreparedState -Entries $selected -Partial $true -TempStates $tempStates -GateRun $preparedGate -ReadProd $false
}
# Сначала проверяем, что temp не изменился (чтение без блокировки рабочей). Если стояло отложенное закрытие — ставим блокировку прямо перед записью.
if (-not $failed -and @('1', '2') -contains [string]$mode -and $selected.Count -gt 0 -and (Get-Variable -Name tempStates -ErrorAction SilentlyContinue) -and $null -ne $tempStates -and $tempStates.Ok) {
    $tempAfterTake = Get-ExtensionStates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    $movedInTemp = New-Object System.Collections.Generic.List[string]
    foreach ($takenEntry in $selected) {
        $hashBefore = ''
        if ($tempStates.Items.ContainsKey($takenEntry.Name)) { $hashBefore = [string]$tempStates.Items[$takenEntry.Name].Hash }
        $hashAfter = ''
        if ($tempAfterTake.Ok -and $tempAfterTake.Items.ContainsKey($takenEntry.Name)) { $hashAfter = [string]$tempAfterTake.Items[$takenEntry.Name].Hash }
        if (-not $tempAfterTake.Ok) { continue }
        if ($hashBefore -ne $hashAfter) { $movedInTemp.Add([string]$takenEntry.Name) }
    }
    if (-not $tempAfterTake.Ok) { Write-Line ("  хеш-суммы {0} после выгрузки не перечитаны: {1}" -f $script:TempBase, $tempAfterTake.Error) 'Yellow' }
    if ($movedInTemp.Count -gt 0) {
        Write-Line ("[FAIL] {0} изменили в {1} во время обновления (хеш-сумма другая, чем при сверке): {2}. В рабочую не гружу - запусти обновление заново." -f ($movedInTemp -join ', '), $script:TempBase, $script:ProdBase) 'Red'
        Write-RunLog ('temp изменён во время обновления: ' + ($movedInTemp -join ', '))
        $failed = $true
    }
}
if (-not $failed -and $script:PendingImmediateLock) {
    Set-ProdSessionLock $prepTarget
    Stop-ProdSessionsForDeploy $prepLink
    $script:PendingImmediateLock = $false
}
# Дальше рабочая меняется: при предупреждении пользователей - дождаться закрытия базы.
if (-not $failed -and $null -ne $script:WarnLockAt) { Wait-ProdWarnLock }
if (-not $failed -and -not $script:ContinueWithProdSessions -and ($script:AwaitProdSessions -or $null -ne $prodActions -or $resumeChecks)) {
    $address = Get-ProdSessionAddress $prepLink
    Wait-DeploySessions $prepLink $script:ProdBase $address
    if ($null -ne $prodActions -or $null -ne $prepTarget) { Assert-ProdActionLock }
}
# ** Хлебников С.Ю. 20261120 Пока шли вопросы и выгрузки, temp могли поменять: хеш-суммы - ещё раз, после того как
# расширения взяты из temp. Не совпали с теми, по которым сверялся проверенный прогон, - в рабочую не грузим.
if (($resumeBeforeWrite -or $resumeCardWork) -and -not $failed) {
    $currentTemp = Get-ExtensionStates -BaseName $script:TempBase -User $script:TempUser -Password $script:TempPassword
    $currentProd = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
    $currentProc = $null
    if ($selectedProcessings.Count) {
        $currentProc = Export-Processings -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Dir (Join-Path $script:RunDir 'resume-before-write') -HashesOnly
    }
    if ($resumeCardWork) { Assert-ResumeInstalled $currentProd $currentProc }
    Assert-ResumeBeforeWrite $currentTemp $currentProd $currentProc
}
# ** Хлебников С.Ю. 20261120 конец
# ** Хлебников С.Ю. 20261120 Журнал обновления - до первой записи в рабочую (не при подготовке: у неё prepared.json).
if ($script:JournalOn -and -not $failed) {
    foreach ($entry in $selected) {
        if ($entry.Stage -eq 'pending' -and $entry.Backup) { $entry.Stage = 'backup' }
    }
    if (-not (Save-DeployJournal -Step 'start')) { $failed = $true }
}
# ** Хлебников С.Ю. 20261120 конец

if ($verifyBeforeWrite) { Complete-DeployPipelineStep -Id verify-before-write -Status $(if ($failed) { 'failed' } else { 'done' }) }
if (-not $failed -and $mode -ne 'asis' -and $mode -ne 'prepared') {
    foreach ($entry in $selected) {
        $objectStep = Get-DeployObjectStepId 'load' $entry.Name
        Start-DeployPipelineStep -Id $objectStep
        if (-not (Set-DeployStage $entry 'loading')) { Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break }
        $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/LoadCfg', ('"{0}"' -f $entry.NewFile), '-Extension', $entry.Name) `
            -LogName ("load_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Загрузить {0} в {1}" -f $entry.Name, $script:ProdBase)
        if ($result.ExitCode -eq 0 -or $result.TimedOut) { $entry.Loaded = $true; $touched.Add($entry) }
        if ($result.ExitCode -eq 0 -and -not (Set-DeployStage $entry 'loaded')) { Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break }
        if ($result.ExitCode -ne 0) {
            Write-Line ("[FAIL] Загрузить {0} в {1}: Конфигуратор вернул код {2}. {3} Проверь журнал {4} и состояние загрузки в deploy.json перед повтором." -f $entry.Name, $script:ProdBase, $result.ExitCode, $result.Text, $result.Log) 'Red'
            Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break
        }
        Write-Line ("[OK]   Загрузить {0} в {1}: {2} с" -f $entry.Name, $script:ProdBase, $result.Seconds) 'Green'
        Complete-DeployPipelineStep -Id $objectStep
    }
}

if ($Prepare) {
    # Подготовка кончается здесь: новые версии в конфигурации рабочей, конфигурация БД не обновлялась. Дальше -
    # «Обновить подготовленным» или «Отменить подготовку»; блокировок не было - снимать нечего.
    Write-Host ''
    if ($failed) {
        if (Test-Path -LiteralPath $preparedPath) {
            # Загрузка начиналась: что-то из выбранного уже в конфигурации рабочей (не применено).
            Write-Line ("Подготовка не прошла, а в конфигурацию {0} уже загружалось (не применено): {1}" -f $script:ProdBase, (@($selected | ForEach-Object { $_.Name }) -join ', ')) 'Red'
            # Без ответа дальше не идём: решение важное.
            $undoNow = $null
            while ($null -eq $undoNow) {
                $undoNow = Confirm-Ui -Question 'Вернуть расширения к применённым версиям? (Нет - оставить загруженным, не применяя)' -Yes 'Вернуть' -No 'Оставить'
            }
            if ($undoNow) {
                Start-DeployPipelineStep -Id recover-preparation -Title 'Возврат расширений после прерванной подготовки'
                $undone = Undo-PreparedExtensions -Items $selected
                Complete-DeployPipelineStep -Id recover-preparation -Status $(if ($undone) { 'done' } else { 'failed' })
            }
            if ($undoNow -and $undone) {
                Remove-Item -LiteralPath $preparedPath -Force
                Write-Line ("ИТОГ: подготовка не прошла, расширения {0} возвращены к применённым версиям." -f $script:ProdBase) 'Red'
            }
            else { Write-Line ("ИТОГ: подготовка не закончена. В конфигурации {0} остались загруженные, не применённые версии: «Отменить подготовку рабочей» или «Подготовить обновление рабочей» заново." -f $script:ProdBase) 'Red' }
        }
        else { Write-Line ("ИТОГ: подготовка не прошла, в конфигурации {0} ничего не изменено." -f $script:ProdBase) 'Red' }
        Set-DeployReportResult 'failed'
        exit 1
    }
    Start-DeployPipelineStep -Id seal-prepared
    Save-PreparedState -Entries $selected -Partial $false -TempStates $tempStates -GateRun $preparedGate -ReadProd ([bool]$prodStates.Ok)
    foreach ($entry in $selected) {
        Add-GateOperationLine -Context $script:DeployReport -Text ('Подготовлено {0}: {1} → {2} (ещё не применено).' -f $entry.Name, $entry.ProdVersion, $entry.TempVersion)
    }
    Write-Line ("ИТОГ: подготовлено. В конфигурацию {0} загружены, но не применены: {1}." -f $script:ProdBase, (@($selected | ForEach-Object { $_.Name }) -join ', ')) 'Green'
    Write-Line '  Пользователи работают на прежних версиях. Дальше - «Обновить рабочую подготовленным» (в разрешённые часы) или «Отменить подготовку».'
    Write-Line ("  До обновления не нажимать «Обновить конфигурацию базы данных» в конфигураторе {0}: подготовленное применится сразу." -f $script:ProdBase) 'Yellow'
    Write-Line ("  Резервные копии: {0}" -f $beforeDir)
    Complete-DeployPipelineStep -Id seal-prepared
    Set-DeployReportResult 'prepared'
    exit 0
}
# Конфигурация БД обновляется после загрузки всех расширений.
if (-not $failed) {
    foreach ($entry in $selected) {
        $objectStep = Get-DeployObjectStepId 'apply' $entry.Name
        Start-DeployPipelineStep -Id $objectStep
        $attempt = 0
        if ($script:JournalOn -and -not (Set-DeployStage $entry 'applying')) { Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break }
        while ($true) {
            $attempt++
            $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/UpdateDBCfg', '-Extension', $entry.Name) `
                -LogName ("update_{0}_{1}.log" -f $entry.Name, $attempt) -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию БД {0}" -f $entry.Name)
            if ($result.ExitCode -eq 0) { break }
            $locked = (-not $result.TimedOut -and $result.Text.Contains('исключительной блокировки'))
            if (-not $locked) { break }
            Write-Line ("  обновлению БД {0} мешают сеансы {1}:" -f $entry.Name, $script:ProdBase) 'Yellow'
            $linkNow = Connect-ClusterAgent
            foreach ($item in @(Get-BaseSessions $linkNow $script:ProdBase)) { Write-Line ('    ' + $item.Text) 'Yellow' }
            $answer = Read-UiChoice -Header ("Обновлению БД {0} мешают сеансы {1}" -f $entry.Name, $script:ProdBase) -Keys @('1', '2', '3') -CancelKey '2' `
                -Labels @('Повторить (сначала убери мешающих сам)', 'Не повторять', 'Завершить сеансы (кроме конфигураторов) и сразу повторить')
            if ($answer -eq '2') { break }
            if ($answer -eq '3') { foreach ($line in @(Stop-BaseSessions -Link $linkNow -BaseName $script:ProdBase)) { Write-Line ('  ' + $line) } }
        }
        if ($result.ExitCode -ne 0) {
            Write-Line ("[FAIL] Обновить конфигурацию БД {0} в {1}: применение не подтверждено. Код Конфигуратора {2}. {3} Проверь журнал {4} и список применённых расширений в deploy.json." -f $entry.Name, $script:ProdBase, $result.ExitCode, $result.Text, $result.Log) 'Red'
            Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break
        }
        Write-Line ("[OK]   Обновить конфигурацию БД {0}: {1} с" -f $entry.Name, $result.Seconds) 'Green'
        if ($script:JournalOn -and -not (Set-DeployStage $entry 'applied')) { Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break }
        Complete-DeployPipelineStep -Id $objectStep
    }
}

# Внешние обработки - после расширений и обновления БД: обработкам бывают нужны объекты из расширений.
# Пишет «Выполнить после обновления» (regepf) через БСП, как загрузка из файла в форме элемента; прежняя
# версия до записи ложится в before\processings\ - это откат. Подключение и формы проверяются там же.
function Initialize-DeployProcessingEntry {
    param($Proc)
    $Proc | Add-Member -NotePropertyName Backup -NotePropertyValue '' -Force
    $Proc | Add-Member -NotePropertyName RemovedFile -NotePropertyValue '' -Force
    $Proc | Add-Member -NotePropertyName IsNew -NotePropertyValue '' -Force
    $Proc | Add-Member -NotePropertyName OldVersion -NotePropertyValue $Proc.ProdVersion -Force
    $Proc | Add-Member -NotePropertyName NewVersion -NotePropertyValue $Proc.TempVersion -Force
    $Proc | Add-Member -NotePropertyName Problems -NotePropertyValue @() -Force
}

function New-DeployProcessingRegSpec {
    param($Proc, [string]$OutDir)
    # ** Хлебников С.Ю. 20261124 Запись под блокировкой допустима при той же версии, что была на сравнении.
    $guardVersion = ''
    $expectedHash = ''
    if ($mode -ne 'rollback' -and $vendorProcessings -contains $Proc.ObjName) {
        $expectedHash = $Proc.TempHash
        $guardVersion = if ($Proc.ProdVersion) { $Proc.ProdVersion.Trim() } else { 'absent' }
    }
    $targetHash = ''
    $targetRef = ''
    if ($mode -ne 'rollback') {
        $expectedHash = $Proc.TempHash
        $targetHash = $Proc.ExpectedTargetHash
        $targetRef = $Proc.RefAtComparison
    }
    $newMeta = $null
    if ($mode -ne 'rollback' -and $targetHash -eq 'absent') {
        $newMeta = [ordered]@{
            schedules = @((Get-JsonValue $Proc 'Schedules' @()))
            notifyEmail = $newProcessingNotifyEmail
            notifyUser = $newProcessingNotifyUser
            prodBase = $script:ProdBase
            tempBase = $script:TempBase
        }
    }
    return [pscustomobject]@{
        OutDir = $OutDir; File = [string]$Proc.Source; TextFile = [string]$Proc.SourceB64
        Name = [string]$Proc.FileName; Ref = $targetRef; GuardVersion = $guardVersion
        ExpectedHash = $expectedHash; ExpectedTargetHash = $targetHash; NewMeta = $newMeta
    }
}

function Complete-DeployProcessingRegResult {
    param($Proc, $Session, [string]$Title, [string]$ObjectStep, [Nullable[double]]$ElapsedSeconds = $null)
    $values = $Session.Values
    $Proc.Ref = [string](Get-Setting $values 'ref' '')
    if ([string](Get-Setting $values 'objversion' '')) { $Proc.NewVersion = [string](Get-Setting $values 'objversion' '') }
    if ([string](Get-Setting $values 'oldversion' '')) { $Proc.OldVersion = [string](Get-Setting $values 'oldversion' '') }
    $isNewText = [string](Get-Setting $values 'isnew' '')
    if ($isNewText -eq '1') { $Proc.IsNew = 'yes' } elseif ($isNewText -eq '0') { $Proc.IsNew = 'no' }
    if ($Session.OldB64) { $Proc.Backup = Write-ProcessingBackup -Proc $Proc -OldB64 $Session.OldB64 }
    if ($Session.Done -and ($Session.Status -eq 'done' -or $Proc.Ref)) { $null = Set-DeployStage $Proc 'written' } else { $null = Save-DeployJournal -Step 'writing' }
    if (-not $Session.Done) {
        # Итога нет: записалась ли обработка, неизвестно. Прежняя версия успела сохраниться - откат возможен.
        $touchedProcessings.Add($Proc)
        Write-Line ("[FAIL] {0}: {1}" -f $Title, $Session.Message) 'Red'
        Complete-DeployPipelineStep -Id $ObjectStep -Status failed -ElapsedSeconds $ElapsedSeconds
        return $false
    }
    if ($Session.Status -ne 'done' -and -not $Proc.Ref) {
        # Не записана: справочник не менялся.
        Write-Line ("[FAIL] {0}: не записана, {1}" -f $Title, $Session.Message) 'Red'
        Complete-DeployPipelineStep -Id $ObjectStep -Status failed -ElapsedSeconds $ElapsedSeconds
        return $false
    }
    $touchedProcessings.Add($Proc)
    $problems = New-Object System.Collections.Generic.List[string]
    if ($Session.Status -ne 'done') { $problems.Add($Session.Message) }
    if ([string](Get-Setting $values 'check' '') -eq 'error') { $problems.Add(("не подключилась после записи: {0}" -f (Get-Setting $values 'checkerror' ''))) }
    foreach ($formError in $Session.FormErrors) { $problems.Add(("форма не создаётся: {0}" -f $formError)) }
    $Proc.Problems = $problems.ToArray()
    $Proc | Add-Member -NotePropertyName NeedsSetup -NotePropertyValue ([string](Get-Setting $values 'needssetup' '') -eq '1') -Force
    $Proc | Add-Member -NotePropertyName SetupReason -NotePropertyValue ([string](Get-Setting $values 'setupreason' '')) -Force
    $Proc | Add-Member -NotePropertyName SchedulesApplied -NotePropertyValue ([string](Get-Setting $values 'schedulesapplied' '')) -Force
    $Proc | Add-Member -NotePropertyName NotifyMail -NotePropertyValue ([string](Get-Setting $values 'notifymail' '')) -Force
    $Proc | Add-Member -NotePropertyName NotifyTask -NotePropertyValue ([string](Get-Setting $values 'notifytask' '')) -Force
    $what = 'обновлена'
    if ($Proc.IsNew -eq 'yes') { $what = 'добавлена' }
    $oldVerText = if ($Proc.OldVersion) { $Proc.OldVersion } else { '-' }
    $newVerText = if ($Proc.NewVersion) { $Proc.NewVersion } else { '-' }
    $formsCount = Get-Setting $values 'forms' '?'
    $detail = "{0}, версия {1} -> {2}, форм {3}" -f $what, $oldVerText, $newVerText, $formsCount
    if ($values.ContainsKey('formprobes')) { $detail += (", выполнено проб форм {0}" -f $values['formprobes']) }
    if ($problems.Count -gt 0) { Write-Line ("[WARN] {0}: {1}. {2}" -f $Title, $detail, ($problems -join ' | ')) 'Yellow' }
    else {
        Write-RunLog ("[OK  ] {0}: {1}; объект подключён, проверка завершена" -f $Title, $detail)
        $shortVer = if ($oldVerText -ne '-' -or $newVerText -ne '-') { " {0} → {1}" -f $oldVerText, $newVerText } else { '' }
        $shortLine = "[OK  ] {0} · {1}{2} (форм: {3})" -f $Title, $what, $shortVer, $formsCount
        Write-UiStyled -Text $shortLine -Color 'Green'
        if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text $shortLine }
    }
    if ($Proc.NeedsSetup) {
        $setupBanner = "[!] НУЖНА НАСТРОЙКА: {0} - новая обработка в {1} ({2})" -f $Title, $script:ProdBase, $Proc.SetupReason
        Write-Line $setupBanner 'Yellow'
        if ($Proc.SchedulesApplied) { Write-Line ("    расписание из {0}: {1}" -f $script:TempBase, $Proc.SchedulesApplied) 'Yellow' }
        Write-Line ("    настройки (ХранилищеОбщихНастроек) из {0} не переносились - открой и проверь обработку в {1}" -f $script:TempBase, $script:ProdBase) 'Yellow'
        if ($Proc.NotifyMail) { Write-Line ("    письмо 1С: {0}" -f $Proc.NotifyMail) 'DarkGray' }
        if ($Proc.NotifyTask) { Write-Line ("    задача 1С: {0}" -f $Proc.NotifyTask) 'DarkGray' }
        if ($null -ne $script:DeployReport) {
            Add-GateOperationLine -Context $script:DeployReport -Text $setupBanner
            if ($Proc.SchedulesApplied) { Add-GateOperationLine -Context $script:DeployReport -Text ("  расписание из {0}: {1}" -f $script:TempBase, $Proc.SchedulesApplied) }
        }
    }
    Complete-DeployPipelineStep -Id $ObjectStep -ElapsedSeconds $ElapsedSeconds
    return $true
}

if (-not $failed -and $selectedProcessings.Count -gt 0) {
    Write-UiSection 'Запись внешних обработок'
    $procRoot = Join-Path $script:RunDir 'epf'
    $procIndex = 0
    $batchIndex = 0
    while ($procIndex -lt $selectedProcessings.Count -and -not $failed) {
        $proc = $selectedProcessings[$procIndex]
        if ($proc.Action -eq 'unregister') {
            $objectStep = $proc.PipelineStep
            Start-DeployPipelineStep -Id $objectStep
            $title = Get-ProcessingStepTitle $proc
            $procDir = Join-Path $procRoot $proc.ObjName
            Initialize-DeployProcessingEntry $proc
            # Снять новую обработку (откат). Файл того, что снимается, - в before\: откат этого отката запишет его снова.
            if ($proc.TempFile -and (Test-Path -LiteralPath $proc.TempFile)) {
                $removedDir = Join-Path $beforeDir 'processings'
                New-Item -ItemType Directory -Path $removedDir -Force | Out-Null
                $proc.RemovedFile = Join-Path $removedDir $proc.FileName
                Copy-Item -LiteralPath $proc.TempFile -Destination $proc.RemovedFile -Force
            }
            if (-not (Set-DeployStage $proc 'writing')) { Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break }
            $session = Invoke-ProdProcessing -Mode 'unregepf' -OutDir $procDir -Name $proc.ObjName -Ref $proc.Ref -Title $title
            if (-not $session.Done -or $session.Status -ne 'done') {
                Write-Line ("[FAIL] {0}: {1}" -f $title, $session.Message) 'Red'
                Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break
            }
            $touchedProcessings.Add($proc)
            $null = Set-DeployStage $proc 'written'
            Write-Line ("[OK]   {0}: публикация «Отключена», пометка удаления" -f $title) 'Green'
            Complete-DeployPipelineStep -Id $objectStep
            $procIndex++
            continue
        }
        $batchGroup = New-Object System.Collections.Generic.List[object]
        while ($procIndex -lt $selectedProcessings.Count -and $selectedProcessings[$procIndex].Action -ne 'unregister') {
            $batchGroup.Add($selectedProcessings[$procIndex])
            $procIndex++
        }
        if ($batchProcessingRegister -and $batchGroup.Count -ge 2) {
            $batchIndex++
            $batchSpecs = New-Object System.Collections.Generic.List[object]
            foreach ($item in $batchGroup) {
                Initialize-DeployProcessingEntry $item
                Start-DeployPipelineStep -Id $item.PipelineStep
                if (-not (Set-DeployStage $item 'writing')) {
                    Complete-DeployPipelineStep -Id $item.PipelineStep -Status failed
                    $failed = $true
                    break
                }
                $batchSpecs.Add((New-DeployProcessingRegSpec -Proc $item -OutDir (Join-Path $procRoot $item.ObjName)))
            }
            if ($failed) {
                foreach ($rem in $batchGroup) {
                    if ($rem.PipelineStep -and (Get-UiField $rem 'Stage' '') -ne 'writing') { Complete-DeployPipelineStep -Id $rem.PipelineStep -Status skipped }
                }
                break
            }
            $sessions = @(Invoke-ProdProcessingBatch -Items $batchSpecs.ToArray() -BatchDir (Join-Path $procRoot ("batch_{0}" -f $batchIndex)) -Title ("Запись обработок ({0} шт.)" -f $batchGroup.Count))
            $ranCount = @($sessions | Where-Object { $_.Done }).Count
            if ($ranCount -le 0) { $ranCount = $batchGroup.Count }
            $batchStartNode = if ($script:DeployPipelineState -and $batchGroup[0].PipelineStep -and $script:DeployPipelineState.nodes.Contains($batchGroup[0].PipelineStep)) { $script:DeployPipelineState.nodes[$batchGroup[0].PipelineStep] } else { $null }
            $batchWallSeconds = if ($null -ne $batchStartNode -and $batchStartNode.status -eq 'active') { [Math]::Max(0.0, (Get-DeployPipelineTimes).work - $batchStartNode.started) } else { [double](@($sessions | Select-Object -First 1 | ForEach-Object { $_.Seconds })[0]) }
            for ($k = 0; $k -lt $batchGroup.Count; $k++) {
                $item = $batchGroup[$k]
                $title = Get-ProcessingStepTitle $item
                $itemElapsed = if ($null -ne $sessions[$k].ItemSeconds) { [double]$sessions[$k].ItemSeconds } elseif ($sessions[$k].Done) { $batchWallSeconds / [double]$ranCount } else { 0.0 }
                $okItem = Complete-DeployProcessingRegResult -Proc $item -Session $sessions[$k] -Title $title -ObjectStep $item.PipelineStep -ElapsedSeconds $itemElapsed
                if (-not $okItem) {
                    $failed = $true
                    for ($m = $k + 1; $m -lt $batchGroup.Count; $m++) { Complete-DeployPipelineStep -Id $batchGroup[$m].PipelineStep -Status skipped }
                    break
                }
            }
        }
        else {
            foreach ($item in $batchGroup) {
                $objectStep = $item.PipelineStep
                Start-DeployPipelineStep -Id $objectStep
                $title = Get-ProcessingStepTitle $item
                $procDir = Join-Path $procRoot $item.ObjName
                Initialize-DeployProcessingEntry $item
                if (-not (Set-DeployStage $item 'writing')) { Complete-DeployPipelineStep -Id $objectStep -Status failed; $failed = $true; break }
                $spec = New-DeployProcessingRegSpec -Proc $item -OutDir $procDir
                $session = Invoke-ProdProcessing -Mode 'regepf' -OutDir $spec.OutDir -File $spec.File -TextFile $spec.TextFile -Name $spec.Name -Ref $spec.Ref -Title $title -GuardVersion $spec.GuardVersion -ExpectedHash $spec.ExpectedHash -ExpectedTargetHash $spec.ExpectedTargetHash -NewMeta $spec.NewMeta
                if (-not (Complete-DeployProcessingRegResult -Proc $item -Session $session -Title $title -ObjectStep $objectStep)) {
                    $failed = $true; break
                }
            }
        }
    }
}

function Invoke-ProdRollback {
    # Возвращает рабочую базу к резервным копиям: в обратном порядке; новое расширение удаляется по имени.
    # Сначала внешние обработки (их писали последними): прежняя версия - обратно в справочник, новая снимается,
    # снятая - записывается снова. Итог по каждому - в $script:RollbackResults.
    $ok = $true
    $script:RollbackResults = New-Object System.Collections.Generic.List[string]
    Start-DeployPipelineStep -Id recovery -Title 'Возврат к резервным копиям'
    $procList = @($touchedProcessings.ToArray())
    [array]::Reverse($procList)
    foreach ($proc in $procList) {
        $procDir = Join-Path (Join-Path $script:RunDir 'epf-rollback') $proc.ObjName
        $session = $null
        if ($proc.Action -eq 'unregister') {
            if ($proc.RemovedFile) {
                $session = Invoke-ProdProcessing -Mode 'regepf' -OutDir $procDir -File $proc.RemovedFile -Name $proc.FileName -Title ("Откат: записать снова {0}" -f $proc.ObjName)
            }
        }
        elseif ($proc.Backup) {
            $session = Invoke-ProdProcessing -Mode 'regepf' -OutDir $procDir -TextFile $proc.Backup -Name $proc.FileName -Title ("Откат: вернуть прежнюю {0}" -f $proc.ObjName)
        }
        elseif ($proc.IsNew -eq 'yes' -and $proc.Ref) {
            $session = Invoke-ProdProcessing -Mode 'unregepf' -OutDir $procDir -Name $proc.ObjName -Ref $proc.Ref -Title ("Откат: снять новую {0}" -f $proc.ObjName)
        }
        if ($null -eq $session) {
            Write-Line ("  откат {0}: откатывать не к чему (прежней версии нет, и новой она не отмечена)" -f $proc.ObjName) 'Yellow'
            $script:RollbackResults.Add(("обработка {0}: не возвращена - откатывать не к чему" -f $proc.ObjName))
            $ok = $false
            continue
        }
        if ($session.Done -and $session.Status -eq 'done') { Write-Line ("  откат {0}: готово" -f $proc.ObjName) 'Green'; $script:RollbackResults.Add(("обработка {0}: возвращена" -f $proc.ObjName)) }
        else { Write-Line ("  откат {0} не прошёл: {1}" -f $proc.ObjName, $session.Message) 'Red'; $script:RollbackResults.Add(("обработка {0}: не возвращена - {1}" -f $proc.ObjName, $session.Message)); $ok = $false }
    }
    $list = @($touched.ToArray())
    [array]::Reverse($list)
    foreach ($entry in $list) {
        if ($entry.Backup) {
            $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/LoadCfg', ('"{0}"' -f $entry.Backup), '-Extension', $entry.Name) `
                -LogName ("rollback_load_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Откат: вернуть {0}" -f $entry.Name)
            if ($result.ExitCode -eq 0) {
                $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/UpdateDBCfg', '-Extension', $entry.Name) `
                    -LogName ("rollback_update_{0}.log" -f $entry.Name) -TimeoutSec $timeoutUpdateSec -Title ("Откат: обновить БД {0}" -f $entry.Name)
            }
        }
        elseif ($entry.RollbackDir) {
            # «Как есть»: прежняя выгрузка рабочей в файлах загружается обратно.
            $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/LoadConfigFromFiles', ('"{0}"' -f $entry.RollbackDir), '-Extension', $entry.Name) `
                -LogName ("rollback_load_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Откат: вернуть {0} из выгрузки {1}" -f $entry.Name, $entry.SnapshotTime)
            if ($result.ExitCode -eq 0) {
                $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/UpdateDBCfg', '-Extension', $entry.Name) `
                    -LogName ("rollback_update_{0}.log" -f $entry.Name) -TimeoutSec $timeoutUpdateSec -Title ("Откат: обновить БД {0}" -f $entry.Name)
            }
        }
        elseif ($entry.Status -ne 'new') {
            Write-Line ("  откат {0}: откатывать не к чему (прежней выгрузки нет)" -f $entry.Name) 'Yellow'
            $script:RollbackResults.Add(("{0}: не возвращено - копии нет" -f $entry.Name))
            $ok = $false
            continue
        }
        else {
            # Удаляется одно расширение по имени. Ключа -AllExtensions здесь нет.
            $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/DeleteCfg', '-Extension', $entry.Name) `
                -LogName ("rollback_delete_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Откат: удалить новое {0}" -f $entry.Name)
        }
        if ($result.ExitCode -eq 0) { Write-Line ("  откат {0}: готово" -f $entry.Name) 'Green'; $script:RollbackResults.Add(("{0}: возвращено" -f $entry.Name)) }
        else { Write-Line ("  откат {0} не прошёл: {1}" -f $entry.Name, $result.Text) 'Red'; $script:RollbackResults.Add(("{0}: не возвращено - {1}" -f $entry.Name, $result.Text)); $ok = $false }
    }
    Complete-DeployPipelineStep -Id recovery -Status $(if ($ok) { 'done' } else { 'failed' })
    return $ok
}
$script:RollbackResults = New-Object System.Collections.Generic.List[string]

$outcome = 'updated'
if ($failed) {
    $outcome = 'failed'
    if ($touched.Count -gt 0 -or $touchedProcessings.Count -gt 0) {
        Write-Host ''
        $touchedNames = @(@($touched | ForEach-Object { $_.Name }) + @($touchedProcessings | ForEach-Object { $_.ObjName })) -join ', '
        Write-Line ("Обновление не прошло, а в {0} уже загружено: {1}" -f $script:ProdBase, $touchedNames) 'Red'
        # Без ответа дальше не идём: решение важное.
        $rollbackNow = $null
        while ($null -eq $rollbackNow) {
            $rollbackNow = Confirm-Ui -Question 'Откатить? (к резервным копиям, а при «как есть» - к прежней выгрузке рабочей; Нет - оставить как есть)' -Yes 'Откатить' -No 'Оставить' -DangerYes
        }
        Add-GateOperationLine -Context $script:DeployReport -Text $(if ($rollbackNow) { 'Решение: откатить.' } else { 'Решение: оставить.' })
        if ($rollbackNow) {
            if (Invoke-ProdRollback) { $outcome = 'rolledBack' } else { $outcome = 'rollbackFailed' }
        }
    }
}

#endregion

#region Лёгкий прогон без записи в базу

$light = New-Object System.Collections.Generic.List[object]   # Status OK/WARN/FAIL, Name, Text
$selfCheckErrors = New-Object System.Collections.Generic.List[string]

function Add-Light {
    param([string]$Status, [string]$Name, [string]$Text)
    $Text = Get-MaskedLine $Text
    $light.Add([pscustomobject]@{ Status = $Status; Name = $Name; Text = $Text })
    $color = 'Green'
    if ($Status -eq 'WARN') { $color = 'Yellow' }
    if ($Status -eq 'FAIL') { $color = 'Red' }
    Write-Line ("[{0,-4}] {1}: {2}" -f $Status, $Name, $Text) $color
}

if ($outcome -eq 'updated' -and $null -ne $prodActions) {
    $actionsStep = if ($resumeChecksOnly) { 'verify-actions' } else { 'actions' }
    Start-DeployPipelineStep -Id $actionsStep
    $actionClientStarted = $false
    try {
        $actionStage = if ($resumeChecksOnly) { 'checksPending' } else { 'actions' }
        if (-not (Save-DeployJournal -Step $actionStage)) { throw 'не записана стадия действий в deploy.json' }
        Assert-ProdActionLock
        if ($Resume -and -not $resumeBeforeWrite) {
            $lockedExt = $null
            $lockedProc = $null
            if (@($resumeSource.extensions).Count) { $lockedExt = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword }
            if (@($resumeSource.processings).Count -or $resumeRepairs.Count) {
                $lockedProc = Export-Processings -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Dir (Join-Path $workActions 'resume-processings')
            }
            Assert-ResumeInstalled $lockedExt $lockedProc
            Assert-ResumeProgress
        }
        $snapshot = Get-JsonValue $lastVerdict 'checkedState' $null
        if (-not (Get-JsonValue $snapshot 'ok' $false)) { throw 'нет снимка состава проверенной базы' }
        $testedProcs = @(Get-JsonValue $lastVerdict 'kitProcessings' @() | Where-Object { $_ })
        $needsProcSnapshot = ($testedProcs.Count -gt 0)
        $actionRegToRead = ''
        $actionIdsToRead = @()
        if ($null -ne $actionPlan) {
            $actionRegToRead = [string]$prodActions.done
            $actionIdsToRead = @($prodActions.ids | Where-Object { $_ })
            if (@($prodActions.ids | Where-Object { @($prodActions.dependencies.$_ -clike 'processing/*').Count }).Count -gt 0) {
                $needsProcSnapshot = $true
            }
        }
        $singleActionRead = Export-Processings -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword `
            -Dir (Join-Path $workActions 'compare') -WithExtensionStates -HashesOnly -SkipProcessings:(-not $needsProcSnapshot) `
            -ReadActionRegister $actionRegToRead -ActionIds $actionIdsToRead
        $current = [pscustomobject]@{
            Ok = ($singleActionRead.Ok -and $singleActionRead.ExtensionsOk)
            Error = $(if (-not $singleActionRead.Ok) { $singleActionRead.Error } else { $singleActionRead.ExtensionsError })
            Items = $singleActionRead.Extensions
        }
        if (-not $current.Ok) { throw ('состав рабочей базы не прочитан: ' + $current.Error) }
        if ($null -eq $actionPlan) { Assert-ActionExtensionState $snapshot $current @{} }
        if ($null -ne $actionPlan) {
            $lockedDone = @{}
            if ($singleActionRead.ActionDoneOk -and $singleActionRead.ActionDone -is [hashtable]) {
                $lockedDone = $singleActionRead.ActionDone
            } else {
                $progress = Read-ProdActionProgress $prodActions
                if ($progress.Ok -and $progress.Result -is [hashtable]) { $lockedDone = $progress.Result }
            }
            $requiresFiles = @($prodActions.ids | Where-Object { -not $lockedDone.ContainsKey($_) -and @($prodActions.dependencies.$_ -clike 'processing/*').Count })
            $actualProcs = if ($requiresFiles.Count) { $singleActionRead } else { $null }
            $lockedPlan = Get-ReleaseActionPlan $lastVerdict $current @{} $actualProcs @() $prodActions.ids $lockedDone
            if ($lockedPlan.Deferred.Count) { throw ('После записи изменилась зависимость действия: ' + ($lockedPlan.Deferred.Values -join ' ')) }
        } elseif ($testedProcs.Count -gt 0) {
            $actualProcs = $singleActionRead
            if (-not $actualProcs.Ok) { throw ('не удалось сверить состав обработок: ' + $actualProcs.Error) }
            $problems = @(Get-ActionProcessingProblems $lastVerdict $actualProcs @() @() $tempProcExport -AfterWrite)
            if ($problems.Count) { throw ($problems -join [Environment]::NewLine) }
        }
        if ($resumeChecksOnly) {
            $resumeActionsText = if ($script:ContinueWithProdSessions) { 'Ранее закончены. Записи регистра подтверждены без блокировки входа.' } else { 'Ранее закончены. Записи регистра подтверждены под блокировкой.' }
            Add-Light 'OK' 'Действия после обновления' $resumeActionsText
        } else {
            $paramsFile = Join-Path $workActions 'params.txt'
            $outFile = Join-Path $workActions 'result.txt'
            $params = @('kind=обновление рабочей', ('run=' + $runId), ('commit=' + $prodActions.commit),
                ('branch=' + $prodActions.branch), ('gate=' + $lastVerdict.gateVersion), ('done=' + $prodActions.done),
                ('history=' + $prodActions.history), ('items=' + ((@($selected | ForEach-Object { $_.Name }) + @($selectedProcessings | ForEach-Object { $_.ObjName })) -join ', ')))
            $params += @($prodActions.ids | ForEach-Object { 'action=' + $_ })
            if ($null -ne $actionPlan -and $prodActions.ids.Count -ne $lastVerdict.verifiedActions.ids.Count) {
                $params += @($lastVerdict.verifiedActions.ids | ForEach-Object { 'compiled=' + $_ })
            }
            [IO.File]::WriteAllLines($paramsFile, [string[]]$params, $Utf8Bom)
            if (Test-Path -LiteralPath $outFile) { throw 'в каталоге этого запуска уже есть результат действий' }
            Assert-ProdActionLock
            $actionClientStarted = $true
            $client = Invoke-ProdClient -Epf $deployActionEpf -Parameter ("actions;in={0};out={1}" -f $paramsFile, $outFile) -DoneFile $outFile -TimeoutSec ([int](Get-Setting $cfg 'ActionsTimeoutSec' 1800)) -Title 'Действия после обновления'
            if (-not $client.Done) { throw 'клиент не записал итог; при повторе регистр пропустит выполненные действия' }
            $result = [IO.File]::ReadAllLines($outFile)
            Assert-ActionResult -Lines $result -Ids $prodActions.ids -Register $prodActions.done
            $actionRaw = @($result | Where-Object { $_ -like 'action=*' })
            $doneActions = New-Object System.Collections.Generic.List[string]
            $alreadyActions = New-Object System.Collections.Generic.List[string]
            $actionFoldLines = New-Object System.Collections.Generic.List[string]
            foreach ($aLine in $actionRaw) {
                $parts = $aLine.Substring(7).Split('|')
                $aId = $parts[0]
                $aState = if ($parts.Count -ge 2) { $parts[1] } else { '' }
                $aMs = if ($parts.Count -ge 3) { $parts[2] } else { '' }
                if ($aState -eq 'done') {
                    $dur = ''
                    $msVal = 0
                    if ($aMs -and [int]::TryParse($aMs, [ref]$msVal)) {
                        $dur = if ($msVal -ge 1000) { " ({0} с)" -f [int][Math]::Round($msVal / 1000.0) } else { " ({0} мс)" -f $msVal }
                    }
                    $doneActions.Add($aId + $dur)
                    $actionFoldLines.Add(("  √ {0}{1}" -f $aId, $dur))
                }
                else {
                    $alreadyActions.Add($aId)
                    $actionFoldLines.Add(("  = {0} (уже выполнено ранее)" -f $aId))
                }
            }
            Write-RunLog ('Действия после обновления (подробно): ' + ($actionRaw -join '; '))
            $actionSummary = "выполнено {0}, уже выполнены ранее {1}" -f $doneActions.Count, $alreadyActions.Count
            if ($doneActions.Count -gt 0 -and $doneActions.Count -le 3) {
                $actionSummary += (': ' + ($doneActions -join ', '))
            }
            Add-Light 'OK' 'Действия после обновления' $actionSummary
            if ($actionFoldLines.Count -gt 0) {
                Write-UiFold -Title ("Подробности действий ({0})" -f $actionFoldLines.Count) -Summary ("выполнено: {0}, ранее: {1}" -f $doneActions.Count, $alreadyActions.Count) -Lines $actionFoldLines.ToArray() -Style 'ok' -ConsoleLimit 0
            }
            if ($prodActions.history -and $result -cnotcontains 'history=ok') { Add-Light 'WARN' 'История обновлений' 'загрузка не записана в регистр истории; подробности в actions\result.txt' }
        }
        Complete-DeployPipelineStep -Id $actionsStep
    } catch {
        $outcome = if ($resumeChecksOnly) { 'checksFailed' } else { 'actionsFailed' }
        Complete-DeployPipelineStep -Id $actionsStep -Status failed
        $actionState = if ($actionClientStarted) { "Клиент действий вызван. Перед повтором сверь выполненные действия в регистре $($prodActions.done) и итог в $workActions." } else { 'Действия не запускались. Исправь причину остановки перед повтором.' }
        Add-Light 'FAIL' 'Действия после обновления' ("{0} {1}" -f $actionState, $_.Exception.Message)
    }
}

if ($outcome -eq 'updated') {
    Write-Host ''
    if (($resumeChecksOnly -or $resumeCardWork) -and $null -eq $prodActions) {
        Assert-ProdActionLock
        $lockedExt = Get-ExtensionStates -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword
        $lockedProc = $null
        if (@($resumeSource.processings).Count -or $resumeRepairs.Count) {
            $lockedProc = Export-Processings -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Dir (Join-Path $script:RunDir 'resume-processings')
        }
        Assert-ResumeInstalled $lockedExt $lockedProc
    }
    if ($script:JournalOn -and -not (Save-DeployJournal -Step 'checks')) { throw 'Не сохранена стадия итоговых проверок в deploy.json.' }
    Write-UiSection 'Лёгкий прогон (только чтение)'

    # Если действие остановилось, оценка подключения обработок исходного выпуска ещё не попала в лёгкий прогон.
    if ($Resume -and -not $resumeBeforeWrite) {
        foreach ($item in @($resumeSource.processings | Where-Object { (Get-JsonValue $_ 'status' '') -eq 'WARN' })) {
            $repair = @($resumeRepairs | Where-Object { $_.ref -eq $item.ref -and $_.name -eq $item.name })
            if (-not $repair.Count) { Add-Light 'FAIL' $item.name ('После записи исходного выпуска: ' + (@($item.problems) -join ' | ')) }
        }
    }
    # Внешние обработки: подключение и формы проверил сам сеанс записи (regepf); здесь - его итог.
    if ($touchedProcessings.Count -gt 0) {
        $procProblems = @($touchedProcessings | Where-Object { @($_.Problems).Count -gt 0 })
        if ($procProblems.Count -gt 0) {
            Add-Light 'FAIL' 'Внешние обработки' (@($procProblems | ForEach-Object { '{0}: {1}' -f $_.ObjName, (@($_.Problems) -join ' | ') }) -join '; ')
        }
        else { Add-Light 'OK' 'Внешние обработки' ("записано {0}: подключаются, формы создаются" -f $touchedProcessings.Count) }
    }

    if ($selected.Count -eq 0 -and -not $resumeChecks) {
        # Расширения не менялись: проверка применимости, вход и самопроверка ничего нового не покажут.
        Write-Line '  расширения не менялись: проверка применимости, канареечный вход и самопроверка не нужны' 'DarkGray'
    }
    else {
        # Проверка применимости расширений (только чтение, конфигуратор) идёт параллельно с канарейкой и самопроверкой.
        $applyTitle = 'Проверка применимости расширений'
        $applyInv = New-DesignerInvocation -BaseName $script:ProdBase -Command @('/CheckCanApplyConfigurationExtensions', '-AllExtensions') -LogName 'checkcanapply.log'
        $applyArgLine = @($applyInv.ArgList) -join ' '
        $applyProc = $null
        $applyTimedOut = $false
        $applyExit = $null
        $applyWatch = $null
        try {
            Start-DeployPipelineStep -Id apply-check
            Write-RunLog ("> {0} {1}" -f (Split-Path -Leaf $script:V8), (Get-MaskedLine $applyArgLine))
            Write-Host ("  ...  {0}: начато в {1}, жду не дольше {2} мин (параллельно с канарейкой и самопроверкой)" -f $applyTitle, (Get-Date -Format 'HH:mm:ss'), [int]($timeoutLoadSec / 60)) -ForegroundColor DarkGray
            $applyProc = Start-Process -FilePath $script:V8 -ArgumentList $applyArgLine -PassThru
            Register-UiProcess $applyProc
            $null = $applyProc.Handle
            $applyWatch = [System.Diagnostics.Stopwatch]::StartNew()

            # Канареечный вход: применились ли расширения в сеансе.
            if (Test-Path -LiteralPath $canaryEpf) {
                $index = 0
                foreach ($user in $deployCanaries) {
                    $index++
                    $title = 'Канареечный вход'
                    $fileName = 'canary.txt'
                    if ($user.Label) {
                        $title += ': ' + $user.Label
                        $fileName = 'canary_{0}.txt' -f $index
                    }
                    if ($user.Mode -eq 'Missing' -and $user.Optional) {
                        Write-Line "$title пропущен: нет доменной учётки или сохранённого пароля для этого входа."
                        continue
                    }
                    $canaryStep = $user.PipelineStep
                    Start-DeployPipelineStep -Id $canaryStep
                    $canaryFile = Join-Path $script:RunDir $fileName
                    try { $client = Invoke-ProdClient -Epf $canaryEpf -Parameter ("canary;out={0};wait=10" -f $canaryFile) -DoneFile $canaryFile -TimeoutSec $canaryTimeoutSec -Title $title -CanaryProfile $user }
                    catch { Complete-DeployPipelineStep -Id $canaryStep -Status failed; Add-Light 'FAIL' $title $_.Exception.Message; continue }
                    if (-not $client.Done) { Add-Light 'FAIL' $title ("Проверочный клиент {0} за {1} с не записал {2}. Проверь вход указанного пользователя по журналу регистрации базы и повтори проверку входа." -f $script:ProdBase, $client.Seconds, $canaryFile) }
                    else {
                        $content = @(Get-Content -LiteralPath $canaryFile -Encoding UTF8)
                        $notApplied = @($content | Where-Object { $_ -like 'ext=*|NOT_APPLIED' } | ForEach-Object { ($_.Substring(4) -split '\|')[0] })
                        $status = @($content | Where-Object { $_ -like 'status=*' } | Select-Object -First 1)
                        $extensionError = @($content | Where-Object { $_ -like 'exterror=*' } | Select-Object -First 1)
                        $identityError = Test-GateCanaryIdentity $user $content
                        if ($identityError) { Add-Light 'FAIL' $title $identityError }
                        elseif ($status.Count -eq 0 -or ([string]$status[0]).Substring(7).Trim() -ne 'ok') { Add-Light 'FAIL' $title ($content -join ' | ') }
                        elseif ($notApplied.Count -gt 0) { Add-Light 'FAIL' $title ("не применились в сеансе: {0}" -f ($notApplied -join ', ')) }
                        elseif ($extensionError.Count -gt 0) {
                            # Вход удался, а применились ли расширения, неизвестно: список не прочитан (#17).
                            Add-Light 'WARN' $title ("вошёл за {0} с, но применение расширений не проверено: состав расширений не прочитан ({1})" -f $client.Seconds, ([string]$extensionError[0]).Substring(9).Trim())
                        }
                        else { Add-Light 'OK' $title ("вошёл за {0} с, расширения применились" -f $client.Seconds) }
                    }
                    Complete-DeployPipelineStep -Id $canaryStep -Status $(if ($light[$light.Count - 1].Status -eq 'FAIL') { 'failed' } else { 'done' })
                }
            }
            else { Add-Light 'WARN' 'Канареечный вход' "нет обработки $canaryEpf" }

            # Самопроверка только на чтение: write=0, post=0; формы - по настройке ProdSelfCheckForms.
            if (Test-Path -LiteralPath $selfCheckEpf) {
                Start-DeployPipelineStep -Id selfcheck
                $selfDir = Join-Path $script:RunDir 'selfcheck'
                New-Item -ItemType Directory -Path $selfDir -Force | Out-Null
                $parameter = "selfcheck;out={0};docs=3;write=0;post=0" -f $selfDir
                if (-not $prodSelfCheckForms) { $parameter += ';forms=0' }
                $resultFile = Join-Path $selfDir 'result.txt'
                $client = Invoke-ProdClient -Epf $selfCheckEpf -Parameter $parameter -DoneFile $resultFile -TimeoutSec (60 * $prodSelfCheckTimeoutMin) -Title 'Самопроверка на чтение'
                $resultTable = Read-KeyValueFile $resultFile
                $state = [string](Get-Setting $resultTable 'status' '')
                # Записи ОШИБКА из частей журнала.
                $journal = New-Object System.Collections.Generic.List[string]
                foreach ($file in @(Get-ChildItem -LiteralPath $selfDir -Filter 'p*.txt' -File | Where-Object { $_.Name -match '^p\d{6}\.txt$' } | Sort-Object Name)) {
                    $inBody = $false
                    foreach ($line in [System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8)) {
                        if ($inBody) { $journal.Add($line); continue }
                        if ($line.TrimStart([char]0xFEFF) -eq '@@journal') { $inBody = $true }
                    }
                }
                [System.IO.File]::WriteAllLines((Join-Path $script:RunDir 'selfcheck.journal.txt'), $journal.ToArray(), $Utf8Bom)
                $current = $null
                foreach ($line in $journal) {
                    $found = $SelfCheckLineRegex.Match($line)
                    if ($found.Success) {
                        if ($null -ne $current) { $selfCheckErrors.Add($current) }
                        $current = $null
                        if ($found.Groups[1].Value -ceq 'ОШИБКА') { $current = $found.Groups[2].Value.Trim() }
                        continue
                    }
                    if ($null -ne $current -and $line.StartsWith($SelfCheckIndent, [System.StringComparison]::Ordinal)) { $current = $current + ' ' + $line.Trim(); continue }
                    if ($null -ne $current) { $selfCheckErrors.Add($current); $current = $null }
                }
                if ($null -ne $current) { $selfCheckErrors.Add($current) }
                $counts = "заданий без ошибок {0}, ошибок {1}, предупреждений {2}, пропущено {3}" -f (Get-Setting $resultTable 'ok' '?'), (Get-Setting $resultTable 'errors' '?'), (Get-Setting $resultTable 'warnings' '?'), (Get-Setting $resultTable 'skipped' '?')
                if ($null -ne $script:DeployReport) {
                    Add-GateOperationLine -Context $script:DeployReport -Text ('Самопроверка на чтение: ' + $counts)
                    foreach ($message in $selfCheckErrors) { Add-GateOperationLine -Context $script:DeployReport -Text ('ОШИБКА: ' + $message) }
                }
                if (-not $client.Done) { Add-Light 'FAIL' 'Самопроверка на чтение' ("не закончилась за {0} мин; журнал - selfcheck.journal.txt" -f $prodSelfCheckTimeoutMin) }
                elseif ($state -eq 'refused') { Add-Light 'FAIL' 'Самопроверка на чтение' ("обработка отказалась: {0}. Нужна сборка с режимом «только чтение» для рабочей базы" -f (Get-Setting $resultTable 'message' '')) }
                elseif ($state -ne 'done') { Add-Light 'FAIL' 'Самопроверка на чтение' ("итог {0}: {1}" -f $state, (Get-Setting $resultTable 'message' '')) }
                elseif ($selfCheckErrors.Count -gt 0) { Add-Light 'WARN' 'Самопроверка на чтение' ($counts + '; ошибки перечислены в отчёте') }
                else { Add-Light 'OK' 'Самопроверка на чтение' $counts }
                Complete-DeployPipelineStep -Id selfcheck -Status $(if ($light[$light.Count - 1].Status -eq 'FAIL') { 'failed' } else { 'done' })
            }
            else { Complete-DeployPipelineStep -Id selfcheck -Status skipped; Add-Light 'WARN' 'Самопроверка на чтение' "нет обработки $selfCheckEpf" }

            # Дожидаемся завершения фоновой проверки применимости расширений.
            $applyPlan = Get-StatPlan $applyTitle
            while ($true) {
                Test-UiStop
                if ($applyProc.HasExited) {
                    $applyProc.WaitForExit()
                    $applyExit = $applyProc.ExitCode
                    break
                }
                $elapsed = $applyWatch.Elapsed.TotalSeconds
                if ($elapsed -ge $timeoutLoadSec) {
                    $applyTimedOut = $true
                    try { Stop-Process -Id $applyProc.Id -Force -ErrorAction Stop } catch { }
                    break
                }
                Write-UiProgress -Title $applyTitle -Elapsed $elapsed -Expected $applyPlan
                Start-Sleep -Milliseconds 250
            }
            Complete-UiProgress
        }
        finally {
            Complete-UiProgress
            if ($null -ne $applyProc) {
                if (-not $applyProc.HasExited) {
                    try { Stop-Process -Id $applyProc.Id -Force -ErrorAction Stop } catch { }
                }
                $null = $UiStopState.Children.Remove($applyProc)
            }
        }
        $applyRawSec = if ($null -ne $applyWatch) { $applyWatch.Elapsed.TotalSeconds } else { 0.0 }
        Write-RunLog ("  [{0}] код={1} таймаут={2} секунд={3}" -f $applyTitle, $applyExit, $applyTimedOut, [int]$applyRawSec)
        $statStatus = 'FAIL'
        if ($applyTimedOut) { $statStatus = 'TIMEOUT' } elseif ($applyExit -eq 0) { $statStatus = 'OK' }
        Add-StatFact -Title $applyTitle -Seconds $applyRawSec -Status $statStatus
        $applyV8Res = [pscustomobject]@{ ExitCode = $applyExit; TimedOut = $applyTimedOut; Seconds = [int]$applyRawSec }
        $result = Complete-DesignerCall -BaseName $script:ProdBase -LogName 'checkcanapply.log' -LogPath $applyInv.LogPath -TimeoutSec $timeoutLoadSec -Title $applyTitle -V8Result $applyV8Res
        if ($result.ExitCode -ne 0 -and -not $result.TimedOut -and (Test-DesignerBusy $result.Lines)) {
            if (Resolve-DesignerBusy -BaseName $script:ProdBase -Title $applyTitle) {
                $result = Invoke-Designer -BaseName $script:ProdBase -Command @('/CheckCanApplyConfigurationExtensions', '-AllExtensions') -LogName 'checkcanapply.log' -TimeoutSec $timeoutLoadSec -Title $applyTitle
            }
        }
        $applyRawLines = @($result.Lines | Where-Object { $_ -and $_.Trim() })
        $applyIgnoreParts = New-Object System.Collections.Generic.List[string]
        foreach ($ignoreExt in (@($excludedExtensions) + @($checkIgnoreExtensions))) {
            $ignoreName = [string]$ignoreExt
            if ($ignoreName.Trim()) { $applyIgnoreParts.Add(('^\{{?\[?{0}\b' -f [regex]::Escape($ignoreName.Trim()))) }
        }
        $applyIgnoreRx = if ($applyIgnoreParts.Count -gt 0) { '(' + ($applyIgnoreParts.ToArray() -join ')|(') + ')' } else { '' }
        $applyLines = New-Object System.Collections.Generic.List[string]
        $applyIgnored = New-Object System.Collections.Generic.List[string]
        foreach ($lineText in $applyRawLines) {
            if ($applyIgnoreRx -and $lineText.Trim() -match $applyIgnoreRx) { $applyIgnored.Add($lineText) }
            else { $applyLines.Add($lineText) }
        }
        foreach ($ignoredLine in $applyIgnored) { Write-RunLog ("  [CheckIgnore] {0}" -f $ignoredLine) }
        # Код 0 ещё не «замечаний нет»: на рабочей 18.11 конфигуратор вернул 0 и написал в журнал, что у
        # расширения не найдены методы из аннотаций. Смотрим и на строки журнала.
        if ($result.ExitCode -in @(0, 101) -and $applyLines.Count -eq 0) {
            $okText = if ($applyIgnored.Count -gt 0) { ("замечаний нет (проигнорировано {0})" -f $applyIgnored.Count) } else { 'замечаний нет' }
            Add-Light 'OK' 'Проверка применимости' $okText
        }
        elseif ($result.ExitCode -eq 0) { Add-Light 'WARN' 'Проверка применимости' ("замечаний {0} (код 0), первое: {1}" -f $applyLines.Count, ($applyLines[0])) }
        elseif ($result.ExitCode -eq 101) { Add-Light 'WARN' 'Проверка применимости' ("замечаний {0}, первое: {1}" -f $applyLines.Count, ($applyLines[0])) }
        else { Add-Light 'FAIL' 'Проверка применимости' ("Конфигуратор {0} вернул код {1}. {2} Открой журнал {3} и проверь применимость расширений повторно после исправления." -f $script:ProdBase, $result.ExitCode, $result.Text, $result.Log) }
        Complete-DeployPipelineStep -Id apply-check -Status $(if ($result.ExitCode -in @(0,101)) { 'done' } else { 'failed' })
        if ($null -ne $script:DeployReport -and $applyLines.Count -gt 0) {
            Add-GateOperationLine -Context $script:DeployReport -Text ("Журнал проверки применимости:`n" + ($applyLines.ToArray() -join "`n"))
        }
    }

    if ($Resume -and @($light | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0) {
        $outcome = 'checksFailed'
        Write-Line ("Проверки продолжения не прошли. Для отката выбери исходный выпуск {0}: резервные копии находятся в его папке." -f $resumeOf) 'Red'
    }
    elseif (@($light | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0) {
        # Решение - после всех проверок, и итог их - перед глазами: сводка здесь, вопрос в ci.exe - кнопками
        # внизу экрана (журнал над ним листается). Отчёт об изменениях и статья в базу знаний - после ответа:
        # в них пишется, оставлено обновление или откачено.
        Write-SectionLine 'ИТОГ ПРОВЕРОК ПОСЛЕ ОБНОВЛЕНИЯ' 'warn'
        foreach ($item in $light) {
            $itemColor = 'Green'
            if ($item.Status -eq 'FAIL') { $itemColor = 'Red' } elseif ($item.Status -eq 'WARN') { $itemColor = 'Yellow' }
            Write-Line ("  [{0}] {1}: {2}" -f $item.Status, $item.Name, $item.Text) $itemColor
        }
        Write-Line 'Лёгкий прогон нашёл проблемы.' 'Red'
        $keepUpdate = $null
        if ($deployKeepTimeoutMin -eq 0) {
            $keepUpdate = $true
            Write-Line '  DeployKeepTimeoutMin = 0: не спрашиваю, обновление оставлено' 'Yellow'
        }
        $keepDeadline = (Get-Date).AddMinutes($deployKeepTimeoutMin)
        while ($null -eq $keepUpdate) {
            $leftMin = [Math]::Max(1, [int][Math]::Ceiling(($keepDeadline - (Get-Date)).TotalMinutes))
            $picked = Read-UiChoice -Header ("Проверки нашли проблемы. Оставить обновление в {0}?" -f $script:ProdBase) -Keys @('1', '2') `
                -Labels @('Оставить', 'Откатить к резервным копиям') -DefaultKey '1' -Dock `
                -Notes @(("Итог проверок - над вопросом, журнал листается. Без ответа ещё ~{0} мин - обновление остаётся (DeployKeepTimeoutMin)." -f $leftMin)) `
                -Poll { if ((Get-Date) -ge $keepDeadline) { return 'timeout' } return '' }
            if ($picked -eq '1') { $keepUpdate = $true }
            elseif ($picked -eq '2') { $keepUpdate = $false }
            elseif ($picked -eq 'timeout' -or (Get-Date) -ge $keepDeadline) {
                $keepUpdate = $true
                Write-Line ("  ответа нет {0} мин: обновление оставлено" -f $deployKeepTimeoutMin) 'Yellow'
                Write-RunLog ("Ответа на «оставить или откатить» нет {0} мин: обновление оставлено" -f $deployKeepTimeoutMin)
            }
        }
        Add-GateOperationLine -Context $script:DeployReport -Text $(if ($keepUpdate) { 'Решение: оставить.' } else { 'Решение: откатить.' })
        if (-not $keepUpdate) {
            if (Invoke-ProdRollback) { $outcome = 'rolledBack' } else { $outcome = 'rollbackFailed' }
        }
    }
}

#endregion

# ** Хлебников С.Ю. 20261120 Блокировки рабочей снимаются здесь, а не в самом конце (#24). Закрытая база нужна до
# конца обновления конфигурации БД и на время отката - к этой строке и то и другое позади, при любом исходе.
# Отчёт, статья в базу знаний, выгрузки рабочей в файлы и хеш-суммы пользователям не мешают: идут при открытой
# базе. В конце скрипта и в trap снятие вызывается ещё раз - повторный вызов ничего не делает.
Clear-ProdLocks
# Вход без кода разрешения (#2) - сразу после снятия, до отчёта и статьи: только если базу закрывал этот запуск.
$plainLogin = $null
if ($null -ne $script:ProdClosedAt -or $script:SessionLockKept) {
    if ($plainLoginTimeoutSec -gt 0) { Start-DeployPipelineStep -Id plain-login }
    $plainLogin = Test-ProdPlainLogin
    if ($plainLoginTimeoutSec -gt 0) { Complete-DeployPipelineStep -Id plain-login -Status $(if ($plainLogin.Status -eq 'FAIL') { 'failed' } elseif ($plainLogin.Status -eq 'SKIP') { 'skipped' } else { 'done' }) }
    $plainColor = 'Green'
    if ($plainLogin.Status -eq 'FAIL') { $plainColor = 'Red' } elseif ($plainLogin.Status -ne 'OK') { $plainColor = 'Yellow' }
    Write-Line ("[{0}] Вход без кода разрешения: {1}" -f $plainLogin.Status, $plainLogin.Text) $plainColor
}
# ** Хлебников С.Ю. 20261120 конец

if ($needExclusive -and $plainLoginTimeoutSec -gt 0 -and $null -eq $plainLogin) { Complete-DeployPipelineStep -Id plain-login -Status skipped }

Start-DeployPipelineStep -Id report
#region Отчёт об изменениях

$reportTitle = "Обновление расширений {0} от {1}" -f $script:ProdBase, (Get-Date -Format 'dd.MM.yyyy HH:mm')
if ($mode -eq 'asis') { $reportTitle = "Обновление конфигурации БД {0} как есть от {1}" -f $script:ProdBase, (Get-Date -Format 'dd.MM.yyyy HH:mm') }
if ($mode -eq 'epf') { $reportTitle = "Обновление внешних обработок {0} от {1}" -f $script:ProdBase, (Get-Date -Format 'dd.MM.yyyy HH:mm') }
if ($mode -eq 'prepared') { $reportTitle = "Обновление расширений {0} подготовленным от {1}" -f $script:ProdBase, (Get-Date -Format 'dd.MM.yyyy HH:mm') }
if ($mode -eq 'rollback') { $reportTitle = "Откат расширений {0} к состоянию до обновления {1}, от {2}" -f $script:ProdBase, $rollbackOf, (Get-Date -Format 'dd.MM.yyyy HH:mm') }
$outcomeNames = @{ checksFailed = 'проверки после продолжения не прошли'; actionsFailed = 'обновление применено, действия не подтверждены'; updated = 'обновлено'; failed = 'обновление не прошло'; rolledBack = 'обновление откачено'; rollbackFailed = 'откат прошёл не полностью' }
$html = New-Object System.Text.StringBuilder
[void]$html.Append('<html><head><meta charset="utf-8"></head><body>')
[void]$html.Append(('<h1>{0}</h1>' -f (ConvertTo-Html $reportTitle)))
if ($mode -eq 'prepared') { [void]$html.Append(('<p>{0}</p>' -f (ConvertTo-Html ("Новые версии загружены в конфигурацию рабочей базы при подготовке {0} (пользователи при этом работали); сейчас обновлена конфигурация базы данных." -f $preparedWhen)))) }
if ($mode -eq 'asis') { [void]$html.Append('<p>Расширения загружены в конфигурацию рабочей базы руками; скрипт только обновил конфигурацию базы данных и проверил.</p>') }
[void]$html.Append(('<p>Из {0} в {1}. Итог: <b>{2}</b>. Выполнил: {3}. Папка запуска: {4}.</p>' -f (ConvertTo-Html $script:TempBase), (ConvertTo-Html $script:ProdBase), (ConvertTo-Html $outcomeNames[$outcome]), (ConvertTo-Html $env:USERNAME), (ConvertTo-Html $script:RunDir)))
if ($riskAccepted) {
    [void]$html.Append('<div style="border:2px solid #c0392b;padding:8px 12px;margin:10px 0;background:#fdecea">')
    [void]$html.Append(('<h2 style="color:#c0392b;margin-top:0">Обновлено несмотря на гейт: проверить работоспособность</h2><p>{0}.</p>' -f (ConvertTo-Html ($gateRisks -join '; '))))
    if ($riskReason) { [void]$html.Append(('<p>Причина выпуска: {0}</p>' -f (ConvertTo-Html $riskReason))) }
    if ($gateRedItems.Count -gt 0) {
        [void]$html.Append('<p>Что гейт нашёл красного - проверить в рабочей базе в первую очередь:</p><ul>')
        foreach ($item in $gateRedItems) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $item))) }
        [void]$html.Append('</ul>')
    }
    else { [void]$html.Append('<p>Гейт не проверял этот комплект: проверить основные сценарии доработок руками.</p>') }
    [void]$html.Append('</div>')
}
[void]$html.Append('<h2>Гейт (справочно)</h2><ul>')
foreach ($line in $ciLines) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $line))) }
[void]$html.Append('</ul>')
$downtimeReport = Get-ProdDowntimeText
if ($downtimeReport) { [void]$html.Append(('<p>{0}.</p>' -f (ConvertTo-Html $downtimeReport))) }
if ($null -ne $plainLogin) { [void]$html.Append(('<p>Вход без кода разрешения после снятия блокировок: [{0}] {1}.</p>' -f $plainLogin.Status, (ConvertTo-Html $plainLogin.Text))) }
[void]$html.Append('<h2>Лёгкий прогон после обновления</h2>')
if ($light.Count -eq 0) { [void]$html.Append('<p>Не выполнялся: обновление не прошло.</p>') }
else {
    [void]$html.Append('<ul>')
    foreach ($item in $light) { [void]$html.Append(('<li>[{0}] {1}: {2}</li>' -f $item.Status, (ConvertTo-Html $item.Name), (ConvertTo-Html $item.Text))) }
    [void]$html.Append('</ul>')
    if ($selfCheckErrors.Count -gt 0) {
        [void]$html.Append('<p>Ошибки самопроверки на чтение:</p><ul>')
        foreach ($line in @($selfCheckErrors | Select-Object -First 50)) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $line))) }
        if ($selfCheckErrors.Count -gt 50) { [void]$html.Append(('<li>и ещё {0}, см. selfcheck.journal.txt</li>' -f ($selfCheckErrors.Count - 50))) }
        [void]$html.Append('</ul>')
    }
}

foreach ($entry in $selected) {
    [void]$html.Append(('<h2>{0}</h2>' -f (ConvertTo-Html $entry.Name)))
    $oldVersion = ''
    if ($entry.OldDir -and (Test-Path -LiteralPath $entry.OldDir)) { $oldVersion = Get-ExtensionVersion $entry.OldDir }
    if (-not $entry.NewDir) {
        if ($mode -eq 'rollback') {
            [void]$html.Append(('<p>{0}</p>' -f (ConvertTo-Html ("Откат: версия {0} -> {1} (резервная копия из обновления {2})." -f $entry.ProdVersion, $entry.TempVersion, $rollbackOf))))
        }
        else { [void]$html.Append('<p>Выгрузка в файлы не получилась: разницы по объектам нет, см. run.log.</p>') }
        continue
    }
    $newVersion = Get-ExtensionVersion $entry.NewDir
    if ($mode -eq 'asis' -and $null -ne $script:DeployReport) {
        Add-GateOperationLine -Context $script:DeployReport -Text ('По выгрузкам {0}: {1} → {2}' -f $entry.Name, (Get-NonEmpty $oldVersion '?'), (Get-NonEmpty $newVersion '?'))
    }
    if (-not $entry.OldDir) {
        [void]$html.Append(('<p>Версия {0}. Прежней выгрузки рабочей нет: с чем сравнить, неизвестно, ниже - всё расширение как новое.</p>' -f (ConvertTo-Html $newVersion)))
    }
    elseif ($entry.Status -eq 'new' -and $mode -ne 'asis') { [void]$html.Append(('<p>{0}</p>' -f (ConvertTo-Html ('версия {0} - новое расширение' -f $newVersion)))) }
    else { [void]$html.Append(('<p>{0}</p>' -f (ConvertTo-Html ('версия {0} → {1}' -f $oldVersion, $newVersion)))) }
    if ($mode -eq 'asis' -and $entry.OldDir) {
        [void]$html.Append(('<p>Сравнение с выгрузкой рабочей от {0}.</p>' -f (ConvertTo-Html $entry.SnapshotTime)))
    }
    $changes = Get-ExtensionChanges -OldDir $entry.OldDir -NewDir $entry.NewDir
    $groups = @(
        @{ Title = 'Новые объекты'; Items = @($changes.Objects | Where-Object { $_.Added }) },
        @{ Title = 'Удалённые объекты'; Items = @($changes.Objects | Where-Object { $_.Removed }) },
        @{ Title = 'Изменённые объекты'; Items = @($changes.Objects | Where-Object { -not $_.Added -and -not $_.Removed }) }
    )
    foreach ($group in $groups) {
        if ($group.Items.Count -eq 0) { continue }
        [void]$html.Append(('<h3>{0}</h3><ul>' -f $group.Title))
        foreach ($object in $group.Items) {
            [void]$html.Append(('<li><b>{0}</b><ul>' -f (ConvertTo-Html $object.Name)))
            foreach ($part in $object.Parts) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $part))) }
            [void]$html.Append('</ul></li>')
        }
        [void]$html.Append('</ul>')
    }
    if ($changes.Marks.Count -gt 0) {
        [void]$html.Append('<h3>Пометки авторов в новом коде</h3><ul>')
        foreach ($mark in $changes.Marks) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $mark))) }
        [void]$html.Append('</ul>')
    }
}
function Resolve-DeployGitCommit {
    # Определяет текущий git-коммит репозитория расширений (из local git/<repo>/state.json или verifiedActions).
    $repo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
    if ($repo) {
        $repoName = $repo.Split('/')[-1]
        $statePath = Join-Path (Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'GitDir' 'git'))) $repoName) 'state.json'
        if (Test-Path -LiteralPath $statePath) {
            try {
                $st = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                $c = [string](Get-JsonValue $st 'commit' '')
                if ($c) { return $c }
            } catch { }
        }
    }
    if ($null -ne $prodActions -and [string](Get-JsonValue $prodActions 'commit' '')) {
        return [string]$prodActions.commit
    }
    if ($null -ne $lastVerdict -and [string](Get-JsonValue $lastVerdict 'gitCommit' '')) {
        return [string]$lastVerdict.gitCommit
    }
    return ''
}

function Get-PreviousProdGitCommit {
    param([string]$CurrentCommit)
    if (-not (Get-Command Get-DeployHistory -CommandType Function -ErrorAction SilentlyContinue)) { return '' }
    $targetId = if ($null -ne $deployTarget) { [string]$deployTarget.Identity } else { '' }
    foreach ($rec in @(Get-DeployHistory)) {
        $recTarget = [string](Get-JsonValue $rec 'target' '')
        if ($targetId -and $recTarget -and $recTarget -cne $targetId) { continue }
        if ([string](Get-JsonValue $rec 'outcome' '') -notin @('updated', 'actionsFailed', 'checksFailed')) { continue }
        if ([string](Get-JsonValue $rec 'mode' '') -eq 'rollback') { continue }
        $c = [string](Get-JsonValue $rec 'gitCommit' '')
        if ($c -and $c -cne $CurrentCommit) { return $c }
    }
    return ''
}

function Get-GitProcessingReportDiff {
    # Разница внешних обработок по истории GitHub (compare base...head) без 32 запусков Конфигуратора.
    param([string]$NewCommit)
    $repo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
    $branch = [string](Get-Setting $cfg 'ExtensionsBranch' 'main')
    if (-not $branch) { $branch = 'main' }
    $repoUrl = if ($repo) { 'https://github.com/' + $repo } else { '' }
    $oldCommit = Get-PreviousProdGitCommit -CurrentCommit $NewCommit
    $info = [pscustomobject]@{
        Ok = $false; CompareUrl = ''; OldCommit = $oldCommit; NewCommit = $NewCommit
        RepoUrl = $repoUrl; Branch = $branch; ByName = @{}; Error = ''
    }
    $tokenFile = [string](Get-Setting $cfg 'GitHubTokenPassFile' '')
    if (-not $repo -or (-not $tokenFile -and -not $env:CI_FAKE_GITHUB) -or -not $oldCommit -or -not $NewCommit -or $oldCommit -ceq $NewCommit) {
        return $info
    }
    try {
        if (-not (Get-Command Get-GhCompare -CommandType Function -ErrorAction SilentlyContinue)) {
            . (Join-Path $Root 'github.ps1')
        }
        $gh = $null
        if ($env:CI_FAKE_GITHUB) {
            $gh = [pscustomobject]@{ Repo = $repo; Token = ''; FakeDir = $env:CI_FAKE_GITHUB }
        } else {
            $gh = (Get-GitSetup).Gh
        }
        $cmp = Get-GhCompare -Gh $gh -Base $oldCommit -Head $newCommit
        if ($cmp.Ok) {
            $info.Ok = $true
            $info.CompareUrl = $cmp.Url
            foreach ($file in @($cmp.Files)) {
                $fn = ([string]$file.filename).Replace('\', '/')
                if ($fn -notlike 'processings/*') { continue }
                $parts = $fn.Split('/')
                if ($parts.Count -lt 3) { continue }
                $folderName = ($parts[1] -split '~', 2)[0]
                if (-not $folderName) { continue }
                if (-not $info.ByName.ContainsKey($folderName)) {
                    $info.ByName[$folderName] = [pscustomobject]@{
                        Parts = (New-Object System.Collections.Generic.List[string])
                        Marks = (New-Object System.Collections.Generic.List[string])
                    }
                }
                $bucket = $info.ByName[$folderName]
                $relPath = ($parts[2..($parts.Count - 1)] -join '/')
                $key = Get-ObjectKey ('DataProcessors/' + $relPath)
                if ($key.Part -and -not $bucket.Parts.Contains($key.Part)) { $bucket.Parts.Add($key.Part) }
                if ($file.patch) {
                    foreach ($pLine in ($file.patch -split "`r?`n")) {
                        if ($pLine.StartsWith('+') -and -not $pLine.StartsWith('+++')) {
                            $trim = $pLine.Substring(1).Trim()
                            if ($trim -match '^//\s*\*\*' -and -not $bucket.Marks.Contains($trim)) { $bucket.Marks.Add($trim) }
                        }
                    }
                }
            }
        }
    }
    catch {
        $info.Error = [string]$_.Exception.Message
        Write-RunLog ("Разница обработок по Git для отчёта не получена: {0}" -f (Get-MaskedLine $info.Error))
    }
    return $info
}

# Внешние обработки: что записано и что поменялось по модулям и формам. По умолчанию (git / off) без 32 выгрузок Конфигуратором.
$currentDeployGitCommit = Resolve-DeployGitCommit
$gitProcDiff = $null
if ($touchedProcessings.Count -gt 0) {
    [void]$html.Append('<h2>Внешние обработки</h2>')
    if ($mode -ne 'rollback' -and $deployReportProcessingDiff -eq 'git') {
        $gitProcDiff = Get-GitProcessingReportDiff -NewCommit $currentDeployGitCommit
        if ($gitProcDiff.CompareUrl) {
            $oldShort = if ($gitProcDiff.OldCommit.Length -ge 7) { $gitProcDiff.OldCommit.Substring(0, 7) } else { $gitProcDiff.OldCommit }
            $newShort = if ($gitProcDiff.NewCommit.Length -ge 7) { $gitProcDiff.NewCommit.Substring(0, 7) } else { $gitProcDiff.NewCommit }
            [void]$html.Append(('<p>Изменения в Git: <a href="{0}">{1}..{2}</a>.</p>' -f (ConvertTo-Html $gitProcDiff.CompareUrl), (ConvertTo-Html $oldShort), (ConvertTo-Html $newShort)))
        }
        elseif ($gitProcDiff.RepoUrl) {
            $procRootUrl = '{0}/tree/{1}/processings' -f $gitProcDiff.RepoUrl, [uri]::EscapeDataString($gitProcDiff.Branch)
            [void]$html.Append(('<p>Репозиторий обработок: <a href="{0}">processings в Git</a>.</p>' -f (ConvertTo-Html $procRootUrl)))
        }
    }
    elseif ($mode -ne 'rollback' -and $deployReportProcessingDiff -eq 'off') {
        $repo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
        $branch = [string](Get-Setting $cfg 'ExtensionsBranch' 'main')
        if (-not $branch) { $branch = 'main' }
        if ($repo) {
            $procRootUrl = 'https://github.com/{0}/tree/{1}/processings' -f $repo, [uri]::EscapeDataString($branch)
            [void]$html.Append(('<p>Репозиторий обработок: <a href="{0}">processings в Git</a>.</p>' -f (ConvertTo-Html $procRootUrl)))
        }
    }
    foreach ($proc in $touchedProcessings) {
        $procTitle = $proc.ObjName
        if ($proc.Title) { $procTitle = '{0} ({1})' -f $proc.ObjName, $proc.Title }
        [void]$html.Append(('<h3>{0}</h3>' -f (ConvertTo-Html $procTitle)))
        if ($proc.Action -eq 'unregister') { [void]$html.Append('<p>Снята из справочника: публикация «Отключена», пометка удаления.</p>'); continue }
        $what = 'обновлена'
        if ($proc.IsNew -eq 'yes') { $what = 'добавлена новым элементом справочника' }
        [void]$html.Append(('<p>{0}</p>' -f (ConvertTo-Html ('{0}, версия {1} → {2}' -f $what, $proc.OldVersion, $proc.NewVersion))))
        if (Get-JsonValue $proc 'NeedsSetup' $false) {
            [void]$html.Append('<div style="border:2px solid #d35400;padding:8px 12px;margin:8px 0;background:#fef5e7">')
            [void]$html.Append(('<p style="color:#d35400;margin:0"><b>Требуется настройка новой обработки:</b> {0}</p>' -f (ConvertTo-Html ([string](Get-JsonValue $proc 'SetupReason' '')))))
            $apSched = [string](Get-JsonValue $proc 'SchedulesApplied' '')
            if ($apSched) { [void]$html.Append(('<p style="margin:4px 0 0 0">Расписание перенесено из {0}: {1}</p>' -f (ConvertTo-Html $script:TempBase), (ConvertTo-Html $apSched))) }
            [void]$html.Append('<p style="margin:4px 0 0 0">Настройки из тестовой базы не переносились — проверь карточку и настройки в рабочей базе.</p></div>')
        }
        if (@($proc.Problems).Count -gt 0) {
            [void]$html.Append('<p style="color:#c0392b">После записи:</p><ul>')
            foreach ($problem in @($proc.Problems)) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $problem))) }
            [void]$html.Append('</ul>')
        }
        if ($mode -eq 'rollback') { continue }
        if ($deployReportProcessingDiff -eq 'designer') {
            $dumpRoot = Join-Path $script:RunDir 'epf-dump'
            $newDump = Get-ProcessingDump -File $proc.Source -Dir (Join-Path $dumpRoot ($proc.ObjName + '-new')) -Title ("Выгрузить в файлы {0} из temp" -f $proc.ObjName)
            if (-not $newDump) { [void]$html.Append('<p>Выгрузка обработки в файлы не получилась: разницы по модулям нет, см. run.log.</p>'); continue }
            $oldDump = ''
            if ($proc.ProdFile) { $oldDump = Get-ProcessingDump -File $proc.ProdFile -Dir (Join-Path $dumpRoot ($proc.ObjName + '-old')) -Title ("Выгрузить в файлы {0} из рабочей" -f $proc.ObjName) }
            $changes = Get-ExtensionChanges -OldDir $oldDump -NewDir $newDump -KeyPrefix 'DataProcessors/'
            if ($changes.Objects.Count -eq 0) { [void]$html.Append('<p>По выгрузке в файлы отличий нет: разница в самом файле (например, порядок или служебные данные).</p>') }
            else {
                [void]$html.Append('<ul>')
                foreach ($object in $changes.Objects) { foreach ($part in $object.Parts) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $part))) } }
                [void]$html.Append('</ul>')
            }
            if ($changes.Marks.Count -gt 0) {
                [void]$html.Append('<p>Пометки авторов в новом коде:</p><ul>')
                foreach ($mark in $changes.Marks) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $mark))) }
                [void]$html.Append('</ul>')
            }
        }
        elseif ($deployReportProcessingDiff -eq 'git' -and $null -ne $gitProcDiff) {
            if ($gitProcDiff.ByName.ContainsKey($proc.ObjName)) {
                $gDiff = $gitProcDiff.ByName[$proc.ObjName]
                if ($gDiff.Parts.Count -gt 0) {
                    [void]$html.Append('<ul>')
                    foreach ($part in $gDiff.Parts) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $part))) }
                    [void]$html.Append('</ul>')
                }
                if ($gDiff.Marks.Count -gt 0) {
                    [void]$html.Append('<p>Пометки авторов в новом коде:</p><ul>')
                    foreach ($mark in $gDiff.Marks) { [void]$html.Append(('<li>{0}</li>' -f (ConvertTo-Html $mark))) }
                    [void]$html.Append('</ul>')
                }
            }
            elseif ($gitProcDiff.Ok) {
                [void]$html.Append('<p>По сравнению коммитов Git изменений файлов обработки не найдено (возможно, обновлены служебные данные или бинарный файл).</p>')
            }
            if ($gitProcDiff.RepoUrl) {
                $histUrl = '{0}/commits/{1}/processings/{2}' -f $gitProcDiff.RepoUrl, [uri]::EscapeDataString($gitProcDiff.Branch), [uri]::EscapeDataString($proc.ObjName)
                [void]$html.Append(('<p><a href="{0}">История изменений {1} в Git</a></p>' -f (ConvertTo-Html $histUrl), (ConvertTo-Html $proc.ObjName)))
            }
        }
        elseif ($deployReportProcessingDiff -eq 'off') {
            $repo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
            $branch = [string](Get-Setting $cfg 'ExtensionsBranch' 'main')
            if (-not $branch) { $branch = 'main' }
            if ($repo) {
                $histUrl = 'https://github.com/{0}/commits/{1}/processings/{2}' -f $repo, [uri]::EscapeDataString($branch), [uri]::EscapeDataString($proc.ObjName)
                [void]$html.Append(('<p><a href="{0}">История изменений {1} в Git</a></p>' -f (ConvertTo-Html $histUrl), (ConvertTo-Html $proc.ObjName)))
            }
        }
    }
}

if ($mode -eq 'asis') { [void]$html.Append('<p>Обозначения: + новая процедура, ~ изменена, - удалена. Отчёт собран скриптом обновления по выгрузкам расширений в файлы: старая версия - прежняя выгрузка рабочей базы, новая - рабочая база сейчас.</p>') }
else { [void]$html.Append('<p>Обозначения: + новая процедура, ~ изменена, - удалена. Отчёт собран скриптом обновления по выгрузкам расширений в файлы: старая версия - из рабочей базы до обновления, новая - из тестовой.</p>') }
[void]$html.Append('</body></html>')
$articleFile = Join-Path $script:RunDir 'article.html'
[System.IO.File]::WriteAllText($articleFile, $html.ToString(), $Utf8Bom)
$articlesDir = Join-Path $deployRoot 'articles'
New-Item -ItemType Directory -Path $articlesDir -Force | Out-Null
Copy-Item -LiteralPath $articleFile -Destination (Join-Path $articlesDir ("{0}.html" -f $runId)) -Force
Write-Host ''
Write-Line ("Отчёт: {0}" -f $articleFile)

# Статья в базу знаний рабочей базы (справочник БЗ_СтатьиБазыЗнаний), если база не откачена к прежнему.
Complete-DeployPipelineStep -Id report
if ($outcome -eq 'updated' -and (Test-Path -LiteralPath $selfCheckEpf)) {
    Start-DeployPipelineStep -Id article
    $kbDir = Join-Path $script:RunDir 'kbarticle'
    New-Item -ItemType Directory -Path $kbDir -Force | Out-Null
    $kbResult = Join-Path $kbDir 'result.txt'
    $client = Invoke-ProdClient -Epf $selfCheckEpf -Parameter ("kbarticle;out={0};file={1};title={2}" -f $kbDir, $articleFile, $reportTitle) `
        -DoneFile $kbResult -TimeoutSec 600 -Title 'Статья в базу знаний'
    $kbTable = Read-KeyValueFile $kbResult
    if ($client.Done -and [string](Get-Setting $kbTable 'status' '') -eq 'done') {
        Complete-DeployPipelineStep -Id article
        Write-Line ("[OK]   Статья в базу знаний: {0}" -f (Get-Setting $kbTable 'message' $reportTitle)) 'Green'
    }
    else {
        Complete-DeployPipelineStep -Id article -Status failed
        Write-Line ("[WARN] Статья в базу знаний: не записалась, {0}. Отчёт лежит в {1}, его можно вставить кнопкой обработки «Создать статью базы знаний»." -f (Get-Setting $kbTable 'message' 'нет результата'), $articleFile) 'Yellow'
    }
}

#endregion

#region Итог

# Выгрузки рабочей базы и хеш-суммы - после любого исхода, при котором расширения остались применёнными
# (в том числе actionsFailed, checksFailed, частичный failed без отката и продолжение -Resume),
# иначе следующий запуск ложно решит, что расширения в рабочей загружали руками.
$mirrorNames = New-Object System.Collections.Generic.List[string]
if ($outcome -in @('updated', 'actionsFailed', 'checksFailed')) {
    foreach ($entry in $selected) {
        if ($entry.Name -and $mirrorNames -notcontains $entry.Name) { $mirrorNames.Add([string]$entry.Name) }
    }
    if ($Resume -and -not $resumeBeforeWrite -and $null -ne $resumeSource) {
        foreach ($prior in @(Get-JsonValue $resumeSource 'extensions' @())) {
            $priorName = [string](Get-JsonValue $prior 'name' '')
            if ($priorName -and $mirrorNames -notcontains $priorName) { $mirrorNames.Add($priorName) }
        }
    }
}
elseif ($outcome -eq 'failed') {
    foreach ($entry in $touched) {
        if ((Get-UiField $entry 'Stage' '') -eq 'applied' -and $entry.Name -and $mirrorNames -notcontains $entry.Name) {
            $mirrorNames.Add([string]$entry.Name)
        }
    }
}
if ($outcome -ne 'updated' -or -not (Test-Path -LiteralPath $selfCheckEpf)) { Complete-DeployPipelineStep -Id article -Status skipped }
if ($mirrorNames.Count -gt 0) {
    Start-DeployPipelineStep -Id mirror -Title 'Сохранение состояния расширений'
    # ** Хлебников С.Ю. 20261120 База уже открыта (#24): сбой выгрузки или чтения хеш-сумм исход обновления не меняет.
    # Копируем применённое состояние из NewDir и пишем уже известный newHash без лишних запусков Конфигуратора и COM.
    try {
        $entryByName = @{}
        $knownMirrorHashes = @{}
        foreach ($entry in @($selected)) {
            $eName = [string]$entry.Name
            if (-not $eName) { continue }
            $entryByName[$eName] = $entry
            $kh = [string](Get-UiField $entry 'NewHash' '')
            if (-not $kh -and $mode -notin @('rollback', 'asis')) {
                if ($mode -eq 'prepared' -and $null -ne (Get-Variable -Name preparedByName -ErrorAction SilentlyContinue) -and $preparedByName.ContainsKey($eName)) {
                    $kh = [string](Get-JsonValue $preparedByName[$eName] 'tempHash' '')
                }
                elseif ($null -ne (Get-Variable -Name tempStates -ErrorAction SilentlyContinue) -and $null -ne $tempStates -and $tempStates.Ok -and $tempStates.Items.ContainsKey($eName)) {
                    $kh = [string]$tempStates.Items[$eName].Hash
                }
            }
            if ($mode -notin @('rollback', 'asis') -and $kh) { $knownMirrorHashes[$eName] = $kh }
        }
        $needComHashNames = New-Object System.Collections.Generic.List[string]
        foreach ($mirrorName in $mirrorNames) {
            $prodMirrorDir = Join-Path (Join-Path $mirrorRoot $script:ProdBase) $mirrorName
            if ($mode -notin @('asis', 'rollback')) {
                $entry = if ($entryByName.ContainsKey($mirrorName)) { $entryByName[$mirrorName] } else { $null }
                $srcDir = if ($null -ne $entry) { [string]$entry.NewDir } else { '' }
                if ($srcDir -and (Test-Path -LiteralPath (Join-Path $srcDir 'Configuration.xml')) -and $srcDir -ine $prodMirrorDir) {
                    if (Test-Path -LiteralPath $prodMirrorDir) { Remove-Item -LiteralPath $prodMirrorDir -Recurse -Force }
                    $mirrorParent = Split-Path -Parent $prodMirrorDir
                    if ($mirrorParent -and -not (Test-Path -LiteralPath $mirrorParent)) { New-Item -ItemType Directory -Path $mirrorParent -Force | Out-Null }
                    Copy-Item -LiteralPath $srcDir -Destination $prodMirrorDir -Recurse -Force
                    $staleHash = Join-Path $prodMirrorDir 'hash.txt'
                    if (Test-Path -LiteralPath $staleHash) { Remove-Item -LiteralPath $staleHash -Force }
                }
                else { $null = Update-Mirror -BaseName $script:ProdBase -Extension $mirrorName }
            }
            if ($knownMirrorHashes.ContainsKey($mirrorName)) {
                if (-not (Test-Path -LiteralPath $prodMirrorDir)) { New-Item -ItemType Directory -Path $prodMirrorDir -Force | Out-Null }
                [System.IO.File]::WriteAllText((Join-Path $prodMirrorDir 'hash.txt'), $knownMirrorHashes[$mirrorName])
            }
            else { $needComHashNames.Add($mirrorName) }
        }
        # Хеш-суммы рабочей после обновления: следующий запуск по ним увидит ручную загрузку («как есть»).
        if ($needComHashNames.Count -gt 0) { Save-MirrorHashes -Names $needComHashNames.ToArray() }
        Complete-DeployPipelineStep -Id mirror
    }
    catch {
        Complete-DeployPipelineStep -Id mirror -Status failed
        Write-Line ("[WARN] Выгрузка {0} после обновления не получилась: {1}. Обновление остаётся; следующее сравнение выгрузит рабочую заново." -f $script:ProdBase, $_.Exception.Message) 'Yellow'
    }
    # ** Хлебников С.Ю. 20261120 конец
}

Start-DeployPipelineStep -Id release-record
# Обновили подготовленным или откатили его - подготовки больше нет. Не прошло и не откатывали - остаётся:
# «Обновить подготовленным» можно повторить, подготовку - отменить.
# Откат прошёл не полностью - подготовка остаётся с отметкой: следующий запуск покажет, что рабочую надо восстановить (#10).
if ($mode -eq 'prepared' -and $outcome -eq 'rollbackFailed' -and (Test-Path -LiteralPath $preparedPath)) { Set-PreparedRollbackFailed -Items @($script:RollbackResults) }
if ($mode -eq 'prepared' -and $outcome -ne 'failed' -and $outcome -ne 'rollbackFailed' -and (Test-Path -LiteralPath $preparedPath)) { Remove-Item -LiteralPath $preparedPath -Force }
if ($resumePreparedHash -and $outcome -in @('updated','actionsFailed','checksFailed') -and (Test-Path -LiteralPath $preparedPath)) {
    if ((Get-FileHash -LiteralPath $preparedPath).Hash -eq $resumePreparedHash) { Remove-Item -LiteralPath $preparedPath -Force }
    else { Write-Line 'Файл подготовки изменился во время продолжения. Проверь его в меню рабочей базы.' 'Yellow' }
}
# Восстановление после неполного отката подготовленного прошло: подготовки больше нет.
if ($mode -eq 'rollback' -and $outcome -eq 'updated' -and $null -ne $prepared -and (Get-PreparedRollbackFailedText $prepared) -and (Test-Path -LiteralPath $preparedPath)) {
    Remove-Item -LiteralPath $preparedPath -Force
    Write-Line ("  подготовка {0} после восстановления снята" -f $script:ProdBase) 'DarkGray'
}

Clear-ProdLocks

$archivedProdActions = $null
if ($outcome -eq 'updated') {
    # ** Хлебников С.Ю. 20261120 «Обновить все» больше не принимает прогон в эталон молча (после снятия блокировок:
    # вопрос может ждать ответа долго, а пользователи и регламентные задания ждать не должны). Выпуск несмотря на гейт -
    # эталон не трогается: падения останутся новыми, пока их не исправят или не примут вручную. Жёлтый, ещё не
    # принятый - вопрос, по умолчанию «не принимать». Зелёный - как раньше (нового в нём нет).
    if ($mode -eq '1' -and $null -ne $lastRun -and ($null -eq $actionPlan -or -not $actionPlan.Deferred.Count)) {
        $lastVerdictText = [string](Get-JsonValue $lastVerdict 'verdict' '')
        $lastAccepted = Test-Path -LiteralPath (Join-Path $lastRun.FullName 'accepted.txt')
        if ($riskAccepted) {
            Write-Line ("Эталон не тронут: обновлено несмотря на гейт, новое прогона {0} останется новым, пока его не исправят или не примут вручную (меню гейта)." -f $lastRun.Name) 'Yellow'
        }
        elseif ($lastVerdictText -eq 'YELLOW' -and -not $lastAccepted) {
            $acceptNow = Confirm-Ui -Question ("Принять новое прогона {0} (жёлтый) в эталон? Тогда следующий прогон будет считать его известным. Что внутри - report.txt прогона." -f $lastRun.Name) -Yes 'Принять в эталон' -No 'Не принимать' -DefaultNo
            if ($acceptNow -eq $true) {
                Write-Line ("Принимаю новое прогона {0} в эталон." -f $lastRun.Name)
                & (Join-Path $Root 'run.ps1') -AcceptBaseline $lastRun.FullName @childConfig
            }
            else { Write-Line ("Эталон не тронут: новое прогона {0} останется новым." -f $lastRun.Name) }
        }
        elseif ($lastVerdictText -eq 'GREEN' -and -not $lastAccepted) {
            & (Join-Path $Root 'run.ps1') -AcceptBaseline $lastRun.FullName @childConfig
        }
    }
    # Отметка в папке прогона: его комплект выпущен в рабочую этим обновлением (вердикт прогона не меняется).
    if ($null -ne $lastRun -and $mode -ne 'rollback' -and ($null -eq $actionPlan -or -not $actionPlan.Deferred.Count)) {
        $releasedLine = ("time={0}`tdeploy={1}`tbase={2}`tmode={3}`tuser={4}`triskAccepted={5}`treason={6}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $runId, $script:ProdBase, $mode, $env:USERNAME, [int][bool]$riskAccepted, ($riskReason -replace '[\t\r\n]+', ' '))
        try { [System.IO.File]::AppendAllText((Join-Path $lastRun.FullName 'released.txt'), $releasedLine + "`r`n", $Utf8Bom) }
        catch { Write-Line ("Отметка выпуска в прогоне {0} не записалась: {1}" -f $lastRun.Name, $_.Exception.Message) 'Yellow' }
        # Разбор прогона - заново: в шапке report.txt появится строка выпуска.
        try { & (Join-Path $Root 'report.ps1') -RunDir $lastRun.FullName -Quiet | Out-Null }
        catch { Write-RunLog ('report.txt прогона не пересобран: ' + $_.Exception.Message) }
    }
    # ** Хлебников С.Ю. 20261120 конец
    if (-not $Prepare -and $mode -notin @('rollback', 'asis') -and $null -ne $prodActions -and [string]$prodActions.done -and
        [bool](Get-Setting $cfg 'AutoArchiveProdActions' $true) -and
        [bool](Get-Setting $cfg 'ExtensionsRepo' '') -and [bool](Get-Setting $cfg 'GitHubTokenPassFile' '')) {
        try {
            if (-not (Get-Command New-GhContext -CommandType Function -ErrorAction SilentlyContinue)) {
                . (Join-Path $Root 'github.ps1')
            }
            $doneProgress = Read-ProdCompletedActions -Register ([string]$prodActions.done)
            if (-not $doneProgress.Ok -or $doneProgress.Result -isnot [hashtable]) {
                throw ("не прочитан регистр выполненных действий рабочей базы: {0}" -f (Get-MaskedLine $doneProgress.Error))
            }
            $gitSetup = Get-GitSetup
            $archiveResult = Invoke-ArchiveCompletedActions -Setup $gitSetup -CompletedIds $doneProgress.Result -ProdBase $script:ProdBase -DeployRunId $runId
            if (-not $archiveResult.Skipped -and $archiveResult.Archived.Count -gt 0) {
                $archivedProdActions = $archiveResult
                $shortSha = if ($archiveResult.Commit.Length -ge 7) { $archiveResult.Commit.Substring(0, 7) } else { $archiveResult.Commit }
                $detail = if ($archiveResult.Archived.Count -le 3) {
                    "{0} (коммит {1})" -f ($archiveResult.Archived -join ', '), $shortSha
                } else {
                    "{0} шт. (коммит {1})" -f $archiveResult.Archived.Count, $shortSha
                }
                Add-Light 'OK' 'Архив действий' ("перенесено в actions/archive ({0}): {1}" -f $archiveResult.Archived.Count, $detail)
                if ($archiveResult.Archived.Count -gt 3) {
                    Write-UiFold -Title ("Перенесены в actions/archive ({0})" -f $archiveResult.Archived.Count) -Summary ("коммит " + $shortSha) -Lines @($archiveResult.Archived) -Style 'ok' -ConsoleLimit 0
                }
            }
        } catch {
            Add-Light 'WARN' 'Архив действий' ("не удалось перенести выполненные действия в архив: {0}" -f (Get-MaskedLine $_.Exception.Message))
        }
    }
}

$summary = New-Object System.Collections.Generic.List[string]
$summary.Add($reportTitle)
$summary.Add(('Итог: ' + $outcomeNames[$outcome]))
if ($null -ne $actionPlan -and $actionPlan.Deferred.Count) { $summary.Add(('Отложены до установки зависимостей: ' + ($actionPlan.Deferred.Keys -join ', '))) }
if ($Resume) { $summary.Add(('Продолжение исходного выпуска ' + $resumeOf)) }
if ($resumeCardWork) { $summary.Add(("Резервные копии записанных в этой попытке карточек — в {0}. Копии ранее применённых объектов — в исходных установках. Откатывай попытки в обратном порядке." -f $beforeDir)) }
if ($riskAccepted) { $summary.Add(('Несмотря на гейт: ' + ($gateRisks -join '; '))) }
if ($riskReason) { $summary.Add(('Причина выпуска: ' + $riskReason)) }
$summary.Add(('Расширения: ' + (@($selected | ForEach-Object { $_.Name }) -join ', ')))
if ($selectedProcessings.Count -gt 0) { $summary.Add(('Внешние обработки: ' + (@($touchedProcessings | ForEach-Object { $_.ObjName }) -join ', '))) }
foreach ($sp in @($touchedProcessings | Where-Object { (Get-JsonValue $_ 'NeedsSetup' $false) })) {
    $line = '[!] Настроить новую обработку {0}: {1}' -f $sp.ObjName, (Get-JsonValue $sp 'SetupReason' '')
    if (Get-JsonValue $sp 'SchedulesApplied' '') { $line += ' | расписание: ' + $sp.SchedulesApplied }
    $summary.Add($line)
}
foreach ($item in $light) { $summary.Add(('[{0}] {1}: {2}' -f $item.Status, $item.Name, $item.Text)) }
$downtimeLine = Get-ProdDowntimeText
if ($downtimeLine) { $summary.Add($downtimeLine) }
if ($null -ne $plainLogin) { $summary.Add(('[{0}] Вход без кода разрешения: {1}' -f $plainLogin.Status, $plainLogin.Text)) }
$summary.Add(('Резервные копии: ' + $beforeDir))
[System.IO.File]::WriteAllLines((Join-Path $script:RunDir 'summary.txt'), $summary.ToArray(), $Utf8Bom)

# deploy.json - что было в этом обновлении: по нему список откатов (-Rollback) и подробности.
# Расширения и внешние обработки - отдельными списками. Резервные копии - пути от папки запуска.
$recordExtensions = @(foreach ($entry in $selected) {
        $backupRelative = ''
        if ($entry.Backup) { $backupRelative = 'before\' + (Split-Path -Leaf $entry.Backup) }
        $oldVersion = $entry.ProdVersion
        $newVersion = $entry.TempVersion
        $installedHash = [string](Get-UiField $entry 'NewHash' '')
        if (-not $installedHash -and $mode -notin @('rollback', 'asis')) {
            if ($mode -eq 'prepared' -and $null -ne (Get-Variable -Name preparedByName -ErrorAction SilentlyContinue) -and $preparedByName.ContainsKey($entry.Name)) {
                $installedHash = [string](Get-JsonValue $preparedByName[$entry.Name] 'tempHash' '')
            }
            elseif ($null -ne (Get-Variable -Name tempStates -ErrorAction SilentlyContinue) -and $null -ne $tempStates -and $tempStates.Ok -and $tempStates.Items.ContainsKey($entry.Name)) {
                $installedHash = [string]$tempStates.Items[$entry.Name].Hash
            }
        }
        if ($mode -eq 'asis') { $newVersion = $entry.ProdVersion; $oldVersion = ''; $installedHash = '' }
        [ordered]@{ name = $entry.Name; status = $entry.Status; backup = $backupRelative; oldVersion = $oldVersion; newVersion = $newVersion; newHash = $installedHash }
    })
# Внешние обработки: что записано или снято. backup - прежняя версия в base64 (откат запишет её обратно),
# file - файл, который записан (или снят): по нему откат этого обновления снятую запишет снова.
$recordProcessings = @(foreach ($proc in $touchedProcessings) {
        $backupRelative = ''
        if ($proc.Backup) { $backupRelative = 'before\processings\' + (Split-Path -Leaf $proc.Backup) }
        $fileRelative = ''
        if ($proc.Action -eq 'unregister' -and $proc.RemovedFile) { $fileRelative = 'before\processings\' + (Split-Path -Leaf $proc.RemovedFile) }
        elseif ($proc.Source -and $proc.Source.StartsWith($script:RunDir + '\', [System.StringComparison]::OrdinalIgnoreCase)) { $fileRelative = $proc.Source.Substring($script:RunDir.Length + 1) }
        $procStatus = 'OK'
        if (@($proc.Problems).Count -gt 0) { $procStatus = 'WARN' }
        [ordered]@{ name = $proc.ObjName; title = $proc.Title; fileName = $proc.FileName; action = $proc.Action; isNew = $proc.IsNew; ref = $proc.Ref
            cardRef = [string](Get-JsonValue $proc 'RefAtComparison' ''); newHash = [string](Get-JsonValue $proc 'TempHash' '')
            oldVersion = $proc.OldVersion; newVersion = $proc.NewVersion; backup = $backupRelative; file = $fileRelative; status = $procStatus; problems = @($proc.Problems)
            needsSetup = [bool](Get-JsonValue $proc 'NeedsSetup' $false); setupReason = [string](Get-JsonValue $proc 'SetupReason' '')
            schedulesApplied = [string](Get-JsonValue $proc 'SchedulesApplied' ''); notifyMail = [string](Get-JsonValue $proc 'NotifyMail' '')
            notifyTask = [string](Get-JsonValue $proc 'NotifyTask' '') }
    })
if ($null -ne $script:DeployReport) {
    Add-GateOperationLine -Context $script:DeployReport -Text ($summary -join "`n")
    if ($outcome -notin @('updated', 'actionsFailed')) {
        Add-GateOperationLine -Context $script:DeployReport -Text 'Версии ниже — до операции и в выбранном комплекте. Что удалось вернуть, указано в результатах отката.'
    }
    foreach ($item in $recordExtensions) {
        Add-GateOperationLine -Context $script:DeployReport -Text ('Расширение {0}: {1} → {2} ({3})' -f $item.name, (Get-NonEmpty $item.oldVersion '?'), (Get-NonEmpty $item.newVersion '?'), $item.status)
    }
    foreach ($item in $recordProcessings) {
        Add-GateOperationLine -Context $script:DeployReport -Text ('Обработка {0}: {1} → {2} ({3}, {4})' -f $item.name, (Get-NonEmpty $item.oldVersion '?'), (Get-NonEmpty $item.newVersion '?'), $item.action, $item.status)
    }
    foreach ($message in $script:RollbackResults) { Add-GateOperationLine -Context $script:DeployReport -Text $message }
}
$recordGate = $null
if ($null -ne $lastRun) {
    # ** Хлебников С.Ю. 20261120 Связь «вход - прогон - установка»: откуда комплект (полный коммит), что проверено, что выпущено.
    $recordGate = [ordered]@{ run = $lastRun.Name; verdictHash = $actionVerdictHash; verdict = [string](Get-JsonValue $lastVerdict 'verdict' ''); kitSource = [string](Get-JsonValue $lastVerdict 'kitSource' ''); checkedNote = $checkedNote
        installed = @(foreach ($entry in $selected) { $installedHash = ''; if ($mode -eq 'asis') { $installedHash = '' } elseif ($mode -eq 'prepared') { $installedHash = [string](Get-JsonValue $preparedByName[$entry.Name] 'tempHash' '') } elseif ($null -ne $tempStates -and $tempStates.Ok -and $tempStates.Items.ContainsKey($entry.Name)) { $installedHash = [string]$tempStates.Items[$entry.Name].Hash }; [ordered]@{ name = $entry.Name; hash = $installedHash } }) }
}
$record = [ordered]@{
    runId        = $runId
    time         = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    base         = $script:ProdBase
    target       = $deployTarget.Identity
    tempBase     = $script:TempBase
    user         = $env:USERNAME
    mode         = $mode
    outcome      = $outcome
    rollbackOf   = $rollbackOf
    preparedRun  = $preparedRunId
    actionsRequired = ($null -ne $prodActions)
    gate         = $recordGate
    riskAccepted = $riskAccepted
    risks        = @($gateRisks)
    riskReason   = $riskReason
    extensions   = $recordExtensions
    processings  = $recordProcessings
    light        = @(foreach ($item in $light) { [ordered]@{ status = $item.Status; name = $item.Name; text = $item.Text } })
    article      = $articleFile
    gitCommit    = $(if ((Get-Variable -Name currentDeployGitCommit -ErrorAction SilentlyContinue) -and $currentDeployGitCommit) { $currentDeployGitCommit } else { '' })
}
# ** Хлебников С.Ю. 20261120 Простой и вход без кода разрешения (#24, #2) - в запись об обновлении.
if ($null -ne $script:ProdClosedAt -and $null -ne $script:ProdOpenedAt) {
    $record['closedAt'] = ([datetime]$script:ProdClosedAt).ToString('yyyy-MM-ddTHH:mm:ss')
    $record['openedAt'] = ([datetime]$script:ProdOpenedAt).ToString('yyyy-MM-ddTHH:mm:ss')
    $record['downtimeSec'] = [int][Math]::Max(0, ([datetime]$script:ProdOpenedAt - [datetime]$script:ProdClosedAt).TotalSeconds)
}
if ($null -ne $prodActions) { $record['actions'] = [ordered]@{ ids = @($prodActions.ids); sha256 = $prodActions.sha256; gateRun = $lastRun.Name; result = 'actions\result.txt' } }
if ($null -ne $archivedProdActions) { $record['archivedActions'] = [ordered]@{ ids = @($archivedProdActions.Archived); commit = $archivedProdActions.Commit } }
if ($null -ne $actionPlan) {
    $record['plannedActionIds'] = @($actionPlan.Ids)
    $record['deferredActions'] = $actionPlan.Deferred
    if ($actionPlan.Deferred.Count) { Write-Line ('Действия отложены: ' + ($actionPlan.Deferred.Keys -join ', ')) 'Yellow' }
}
if ($null -ne $plainLogin) { $record['plainLogin'] = [ordered]@{ status = $plainLogin.Status; text = $plainLogin.Text } }
if ($outcome -eq 'updated' -and $mode -notin @('rollback','asis') -and @($light | Where-Object Status -eq 'FAIL').Count) {
    $record['pendingStep'] = 'checks'
    Write-Line 'Обновление оставлено. После исправления выбери «Продолжить обновление с проваленного шага», чтобы повторить проверки.' 'Yellow'
}
if ($outcome -eq 'failed') {
    $checkpointFile = Join-Path $script:RunDir 'deploy.json'
    if ([IO.File]::Exists($checkpointFile)) { $record['checkpoint'] = [IO.File]::ReadAllText($checkpointFile) | ConvertFrom-Json }
}
if ($resumeBeforeWrite) { $record['restartedFrom'] = $resumeOf }
elseif ($resumeOf) { $record['resumeOf'] = $resumeOf }
if ($null -ne $prodActions) { $record.actions['verdictHash'] = $actionVerdictHash }
Save-DeployJournalFile -Path (Join-Path $script:RunDir 'deploy.json') -Record $record

Write-Host ''
$finalColor = 'Green'
if ($outcome -ne 'updated') {
    $finalColor = 'Red'
    if ($script:GateOperation) { $script:GateOperation.FinalStatus = 'failed' } # ** Хлебников С.Ю. 20261124 Результат внутреннего запуска для журнала и ci.exe.
}
# План и факт по шагам: насколько прогноз длительности совпал (stats.ps1).
$statLines = @(Get-StatRunLines)
if ($statLines.Count -gt 0) {
    Write-RunLog ("Длительность шагов, факт и план:`r`n" + ($statLines -join "`r`n"))
    Add-GateOperationLine -Context $script:DeployReport -Text ("Длительность шагов, факт и план:`n" + ($statLines -join "`n"))
    $slowCount = @($statLines | Where-Object { $_ -match '\+(\d+)%' -and [int]$Matches[1] -ge 50 }).Count
    $statSummary = if ($slowCount -gt 0) { "шагов: {0}, заметно дольше плана: {1}" -f $statLines.Count, $slowCount } else { "шагов: {0}" -f $statLines.Count }
    Write-UiFold -Title 'Длительность шагов (факт и план)' -Summary $statSummary -Lines $statLines -Style 'dim' -ConsoleLimit 0
}
Write-Line ("ИТОГ: {0}. Резервные копии: {1}" -f $outcomeNames[$outcome], $beforeDir) $finalColor
# ** Хлебников С.Ю. 20261124 Причина частичного выпуска рядом с итогом, когда оператор вернулся к экрану.
if ($outcome -eq 'actionsFailed') {
    $errorStep = $light | Where-Object { $_.Name -eq 'Действия после обновления' -and $_.Status -eq 'FAIL' } | Select-Object -First 1
    if ($errorStep) { Write-Line (Get-ActionErrorSummary $errorStep.Text) 'Red' }
    Write-Line 'После исправления выбери «Продолжить обновление с проваленного шага». Гейт сверит исходный выпуск, выполненные действия пропустит регистр.' 'Yellow'
}
# ** Хлебников С.Ю. 20261124 конец
if ($null -ne $plainLogin -and $plainLogin.Status -eq 'FAIL') {
    Write-Line ("ВХОД В {0} БЕЗ КОДА РАЗРЕШЕНИЯ НЕ ПРОШЁЛ: {1}." -f $script:ProdBase, $plainLogin.Text) 'Red'
}
if ($riskAccepted -and $outcome -eq 'updated') {
    Write-Line ("ПРОВЕРИТЬ РАБОТОСПОСОБНОСТЬ: обновлено, хотя {0}." -f ($gateRisks -join '; ')) 'Red'
    if ($riskReason) { Write-Line ("  причина выпуска: {0}" -f $riskReason) 'Red' }
    if ($null -ne $script:DeployReport) { Add-GateOperationLine -Context $script:DeployReport -Text ($gateRedItems -join "`n") }
    foreach ($item in @($gateRedItems | Select-Object -First 15)) { Write-Line ("  [КРАСН] {0}" -f $item) 'Red' }
}
$setupNeeded = @($touchedProcessings | Where-Object { (Get-JsonValue $_ 'NeedsSetup' $false) })
if ($setupNeeded.Count -gt 0 -and $outcome -notin @('rolledBack', 'rollbackFailed')) {
    Write-Host ''
    Write-Line ("ВНИМАНИЕ — НОВЫЕ ОБРАБОТКИ ТРЕБУЮТ НАСТРОЙКИ И ПРОВЕРКИ В {0}:" -f $script:ProdBase) 'Yellow'
    foreach ($sp in $setupNeeded) {
        Write-Line ("  [!] {0} ({1}): {2}" -f $sp.Title, $sp.ObjName, (Get-JsonValue $sp 'SetupReason' '')) 'Yellow'
        if (Get-JsonValue $sp 'SchedulesApplied' '') { Write-Line ("      расписание из {0}: {1}" -f $script:TempBase, $sp.SchedulesApplied) 'Yellow' }
        Write-Line ("      настройки из {0} не переносились; проверь карточку в {1} (почта: {2}, задача: {3})" -f $script:TempBase, $script:ProdBase, (Get-NonEmpty (Get-JsonValue $sp 'NotifyMail' '') '-'), (Get-NonEmpty (Get-JsonValue $sp 'NotifyTask' '') '-')) 'Yellow'
    }
}

# После отката: то же состояние - в temp, чтобы temp и рабочая не разошлись. Берутся те же резервные копии,
# гейт идёт обычным прогоном с комплектом из них, без выбора.
if ($mode -eq 'rollback' -and $outcome -eq 'updated') {
    Write-Host ''
    $pullTemp = Confirm-Ui -Question ("База обновлена, подтянуть изменения в темп? (откатанные расширения выгружаются из {0} и гейт прогоняет их на {1} как обычно)" -f $script:ProdBase, $script:TempBase) -Yes 'Да, подтянуть' -No 'Нет'
    if ($pullTemp -eq $true) {
        # Выбора нет: берутся ровно те расширения, что откатывали, - выгрузкой из рабочей, какими они стали.
        $inboxRoot = Resolve-RootPath ([string](Get-Setting $cfg 'InboxDir' 'inbox'))
        $kitDir = Join-Path $inboxRoot ("из_рабочей_{0}" -f (Get-Date -Format 'yyyyMMdd-HHmm'))
        New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
        $taken = 0
        foreach ($entry in $selected) {
            $file = Join-Path $kitDir ("{0}_{1}_{2}.cfe" -f $script:ProdBase, $entry.Name, (Get-Date -Format 'yyyyMMdd'))
            if (Get-ExtensionData -BaseName $script:ProdBase -User $script:ProdUser -Password $script:ProdPassword -Name $entry.Name -Path $file) {
                Write-Line ("[OK]   Выгрузить {0} из {1} для temp" -f $entry.Name, $script:ProdBase) 'Green'
                $taken++
            }
            else {
                # Не выгрузилось - то же самое лежит в резервной копии, которую только что загрузили в рабочую.
                Copy-Item -LiteralPath $entry.NewFile -Destination $file -Force
                Write-Line ("[WARN] Выгрузить {0} из {1}: не вышло, беру загруженную резервную копию" -f $entry.Name, $script:ProdBase) 'Yellow'
                $taken++
            }
        }
        # Внешние обработки, возвращённые откатом, - в тот же комплект файлами: гейт запишет их в справочник temp.
        foreach ($proc in @($touchedProcessings | Where-Object { $_.Action -eq 'register' })) {
            $procFile = Join-Path $kitDir $proc.FileName
            try {
                if ($proc.SourceB64) { [System.IO.File]::WriteAllBytes($procFile, [Convert]::FromBase64String([System.IO.File]::ReadAllText($proc.SourceB64).Trim())) }
                else { Copy-Item -LiteralPath $proc.Source -Destination $procFile -Force }
                Write-Line ("[OK]   Внешняя обработка {0} для temp" -f $proc.ObjName) 'Green'
                $taken++
            }
            catch { Write-Line ("[WARN] Внешняя обработка {0} для temp: не получилась, {1}" -f $proc.ObjName, $_.Exception.Message) 'Yellow' }
        }
        foreach ($proc in @($touchedProcessings | Where-Object { $_.Action -eq 'unregister' })) {
            Write-Line ("[WARN] {0} снята из справочника рабочей; в temp её снять руками (гейт снимает только то, что записал сам)" -f $proc.ObjName) 'Yellow'
        }
        Write-Line ("Комплект для temp: {0}, файлов {1}. Запускаю гейт." -f $kitDir, $taken) 'Cyan'
        if ($UiChannel) { & (Join-Path $Root 'run.ps1') -Kit $kitDir -UiChannel $UiChannel @childConfig } else { & (Join-Path $Root 'run.ps1') -Kit $kitDir @childConfig }
    }
}
Complete-DeployPipelineStep -Id release-record
$releaseOutcome = switch ($outcome) {
    'updated' {
        if (@($light | Where-Object { $_.Status -eq 'FAIL' }).Count -gt 0) { 'kept-after-failed-checks' }
        elseif ($Rollback) { 'rolled-back' }
        else { 'updated' }
    }
    'rolledBack' { 'rolled-back' }
    'rollbackFailed' { 'rollback-failed' }
    'actionsFailed' { 'actions-failed' }
    default { 'failed' }
}
Set-DeployReportResult $releaseOutcome
if ($outcome -eq 'updated') { exit 0 }
exit 1

}
finally {
    # Обязательное снятие блокировок рабочей базы. Если уже сняли выше - повторно ничего не делается.
    Clear-ProdLocks
}

#endregion
}
catch {
    # Причину запишет trap после последней попытки снять свои блокировки.
    $script:DeployReportOutcome = ''
    throw
}
finally {
    Clear-ActiveDeployMarker
    if ($null -ne $deployGuard) { $deployGuard.Dispose() }
    if ($script:UseIbcmdMetaIb -and $script:MetaIbNeedsSync -and -not $UiStopState.Stopping -and (Get-Command Start-GateMetaIbBackgroundSync -ErrorAction SilentlyContinue)) {
        try {
            $null = Start-GateMetaIbBackgroundSync -RootDir $script:Root -ConfigPath $Config -ConfigVersion $script:MetaIbConfigVersion
        }
        catch {
            Write-RunLog ("Фоновое обновление meta-ib не запущено: {0}" -f $_.Exception.Message)
        }
    }
    if ($script:ShowDeployStages -and $script:DeployReportOutcome -and -not $UiStopState.Stopping) {
        Close-DeployPipeline -Outcome $script:DeployReportOutcome
    }
    if ($script:DeployReportOutcome -and -not $UiStopState.Stopping) { Complete-DeployReport $script:DeployReportOutcome }
}
} while ($false)
if ($UiStopState.Stopping) { throw [OperationCanceledException]::new('остановлено из интерфейса ci.exe') }
