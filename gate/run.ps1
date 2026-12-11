#requires -Version 5.1
<#
.SYNOPSIS
    Гейт комплекта расширений 1С:
    загрузка в тестовую базу, проверки конфигуратором, канареечный вход,
    самопроверка (автозапуск обработки «Выполнить после обновления», сравнение до и после), вердикт.

.DESCRIPTION
    .\run.ps1
        Проверить базу как есть, без загрузки. С этого начинаем: получаем эталон «до».

    .\run.ps1 -Kit D:\ci\inbox\20261114
        Загрузить комплект и проверить. В папке комплекта лежат файлы .cfe
        (в имени файла есть имя расширения) и/или каталоги выгрузки в файлы.
        Вместо папки можно указать архив .zip, один файл .cfe или сам каталог выгрузки.

    .\run.ps1 -AcceptBaseline runs\20261114-120000
        Принять замечания этого прогона как известные. Дальше красным будет только новое.

    .\run.ps1 -Resume last
        Продолжить последний прогон с упавшего шага: шаги до него берутся готовыми, он и всё после - заново.
        -FromStep checks - с этапа (before, backup, load, checks, canary, actions, dumps, selfcheck, unittests) или с номера шага.

    .\run.ps1 -SkipChecks
        Без проверок конфигуратором.

    .\run.ps1 -SkipSelfCheck
        Без самопроверки.

    .\run.ps1 -Kit D:\ci\inbox\20261114 -FreshBefore
        Снять состояние «до загрузки» заново, даже если база не менялась после прошлого прогона.

    .\run.ps1 -Kit D:\ci\inbox\20261114 -OnNotGreen Rollback
        Если вердикт красный или жёлтый с замечаниями, откатить комплект без вопроса.
        Keep - оставить без вопроса, Ask - спросить (так по умолчанию).

    .\run.ps1 -Kit D:\ci\inbox\20261114 -OnSessions Terminate
        Если в базе перед началом есть сеансы: Ask - спросить (так по умолчанию), Continue - работать
        как есть, Exit - выйти, Terminate - поставить блокировку сеансов и завершить их.

    .\run.ps1 -Kit D:\ci\inbox\20261114 -ReleaseJobsLock
        Блокировку регламентных заданий, которую гейт поставил в начале, в конце снять.
        Без ключа она остаётся (или настройка ReleaseJobsLock = $true).

    .\run.ps1 -SavePassword secrets\robot.txt
        Сохранить пароль. Файл шифруется под текущей учёткой Windows на этой машине.

    Код возврата: 0 зелёный, 2 жёлтый (посмотреть глазами), 1 красный.

.NOTES
    Версия 00000000.000000.
    Проверки конфигуратором, канареечный вход, /DumpCfg, /LoadCfg и /UpdateDBCfg с -Extension
    подтверждены прогонами на temp 14-15.11.2026.
    Самопроверка без комплекта выполнена на temp 16.11.2026 (прогон 20261116-092723);
    с комплектом (сравнение до и после) ещё не выполнялась.
    Вопрос про комплект после вердикта и откат (возврат из before, /DeleteCfg -Extension для нового
    расширения) на деле ещё не выполнялись. /LoadConfigFromFiles с -Extension тоже.
    Распаковка архива комплекта и поиск выгрузки в подпапках на деле тоже ещё не выполнялись.
    Загрузка из каталога выгрузки (/LoadConfigFromFiles -Extension) выполнена 17.11.2026, прогон 20261117-002249.
    После вердикта гейт вызывает разбор прогона report.ps1 (report.txt в папке прогона).
    Опрос сеансов при монопольной блокировке (канарейка 20261117 и новее) на деле ещё не выполнялся.
    Чтение сеансов erp_temp через V83.COMConnector проверено 17.11.2026; завершение (TerminateSession) ещё нет.
    Подготовка базы перед прогоном (блокировка регламентных заданий, проверка сеансов, блокировка
    начала сеансов на время прогона) на деле ещё не выполнялась.
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'Run', Position = 0)]
    [string]$Kit = '',

    [switch]$CheckUpdate,

    # Файл настроек вместо config.psd1. И для -AcceptBaseline: эталон - той базы, чей это профиль (#12).
    [Parameter(ParameterSetName = 'Run')]
    [Parameter(ParameterSetName = 'Accept')]
    [string]$Config = '',

    [Parameter(ParameterSetName = 'Run')]
    [switch]$SkipChecks,

    [Parameter(ParameterSetName = 'Run')]
    [switch]$SkipCanary,

    [Parameter(ParameterSetName = 'Run')]
    [switch]$SkipSelfCheck,

    [Parameter(ParameterSetName = 'Run')]
    [switch]$FreshBefore,

    # ** Хлебников С.Ю. 20261202 Принудительная полная проверка всех расширений (-AllExtensions), даже если задан CheckOnly.
    [Parameter(ParameterSetName = 'Run')]
    [switch]$FullCheckConfig,

    # ** Хлебников С.Ю. 20261211 Принудительный полный прогон всех модульных тестов, включая нетронутые внешние обработки.
    [Parameter(ParameterSetName = 'Run')]
    [switch]$FullUnitTests,

    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('Ask', 'Keep', 'Rollback')]
    [string]$OnNotGreen = '',

    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('Ask', 'Continue', 'Exit', 'Terminate')]
    [string]$OnSessions = '',

    [Parameter(ParameterSetName = 'Run')]
    [switch]$ReleaseJobsLock,

    # Служебный запуск для модульных тестов (меню «Тесты»): Run - прогнать тесты, Take - забрать тесты из тестовой
    # базы в файлы, Load - загрузить тесты из файлов в тестовую базу. Без комплекта, проверок и вердикта гейта.
    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('Run', 'Take', 'Load')]
    [string]$Tests = '',

    # ** Хлебников С.Ю. 20261120 Служебный запуск: только одна группа заданий самопроверки (шаг очереди, как в заголовке
    # шага журнала), без комплекта, подготовки базы и эталона - замер группы (раздел 5.25). Сравнить два таких
    # запуска - selfcheck-compare.cmd.
    [string]$SelfCheckGroup = '',

    # ** Хлебников С.Ю. 20261120 Сколько исполнителей самопроверки (1 или 2) - вместо SelfCheckWorkers из config.psd1.
    [int]$SelfCheckWorkers = 0,

    # Один тест «Модуль.Метод» для -Tests Run.
    [Parameter(ParameterSetName = 'Run')]
    [string]$TestFilter = '',

    # ** Хлебников С.Ю. 20261211 Сколько исполнителей модульных тестов YAxUnit (1..4) - вместо UnitTestWorkers из config.psd1.
    [Parameter(ParameterSetName = 'Run')]
    [int]$UnitTestWorkers = 0,

    # Продолжить прогон с упавшего шага: last - последний прогон этой базы, или папка (имя) прогона. Шаги до выбранного
    # берутся готовыми из него, выбранный и всё после - заново.
    [Parameter(ParameterSetName = 'Run')]
    [string]$Resume = '',

    # С какого шага продолжать (-Resume): этап (before, backup, load, checks, canary, actions, dumps, selfcheck, unittests) или
    # номер шага прогона. Без ключа - с первого упавшего.
    [Parameter(ParameterSetName = 'Run')]
    [string]$FromStep = '',

    # Откуда комплект, строкой в итог прогона (summary.txt, verdict.json): «Загрузить из git» передаёт
    # репозиторий и коммит.
    [Parameter(ParameterSetName = 'Run')]
    [string]$KitSource = '',

    # Ветка, из которой комплект («Загрузить из git»): для истории загрузок (раздел 5.24).
    [Parameter(ParameterSetName = 'Run')]
    [string]$KitBranch = '',

    # Вложенный прогон из меню сверяет базу с выбором оператора до первого подключения.
    [Parameter(ParameterSetName = 'Run')]
    [string]$GitMenuServer = '',
    [Parameter(ParameterSetName = 'Run')]
    [string]$GitMenuBase = '',

    # Папка действий после обновления (файлы <ГГГГММДД>-<NN>-<имя>.bsl, раздел 5.24): новые действия гейт выполняет
    # в тестовой базе после загрузки и канареечного входа. Без ключа - папка actions комплекта.
    [Parameter(ParameterSetName = 'Run')]
    [string]$ActionsDir = '',
    [string]$GitCardWatchFile = '',
    [string]$CompletedActionsFile = '',

    # Папка канала интерфейса ci.exe: его задаёт сам ci.exe, руками не нужен.
    [Parameter(ParameterSetName = 'Run')]
    [string]$UiChannel = '',

    [Parameter(ParameterSetName = 'Accept', Mandatory = $true)]
    [string]$AcceptBaseline,

    # С -AcceptBaseline: падения модульных тестов не принимать - в эталон тестов идут только прошедшие.
    [Parameter(ParameterSetName = 'Accept')]
    [switch]$KeepFailures,

    [Parameter(ParameterSetName = 'Password', Mandatory = $true)]
    [string]$SavePassword,

    [Parameter(DontShow)][string]$ParentOperationId = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
# Из ci.exe вывод читается программой: только UTF-8, иначе русский текст придёт в кодировке 866.
if ($UiChannel) {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    # Полосы Write-Progress PowerShell рисует прямо в консоли, поверх экрана ci.exe.
    $ProgressPreference = 'SilentlyContinue'
}

# Блокировку начала сеансов на время прогона ставит гейт (ответ «завершить и продолжить» перед началом).
# Снимает её в конце прогона и при остановке; если скрипт оборвали, она кончится сама через SessionLockHours.
$script:TestLockState = $null
# Блокировку регламентных заданий гейт ставит в начале и обычно оставляет. С ключом -ReleaseJobsLock
# (или настройкой ReleaseJobsLock) снимает в конце, но только если поставил её сам.
$script:JobsLockRelease = $false
# Проверка конфигурации, которая идёт параллельно с остальными шагами, и ожидаемые длительности шагов плана
# (для оценки, сколько осталось всего прогона).
$script:BackgroundCheck = $null
$script:ProcessingBuild = $null
# Что запустить параллельной проверкой, когда основному ходу конфигуратор больше не нужен (Start-PendingBackgroundCheck).
$script:BackgroundCheckQueue = New-Object System.Collections.Generic.List[hashtable]
$script:CheckedStateTask = $null
$script:EmptyBuildIbPath = $null
$script:EmptyBuildIbUnavailable = $false
$script:KnownExtensionHashes = @{}
$script:RunPlanExpected = [ordered]@{}
# Регулярное выражение замечаний проверки конфигурации по модулям тестовых расширений (Get-UtCheckIgnorePattern).
$script:UtCheckIgnore = ''
# Итоги модульных тестов этого прогона (Read-UtJUnit) и карта покрытия, которая ждёт их (#16).
$script:UtRunResults = $null
$script:CoveragePending = $null
# Действия после обновления (раздел 5.24): папка, действия, собранная обработка, что не так, нужен ли шаг; папка
# действий прежнего прогона - для сверки при выборе продолжения.
$script:GateActionsDir = ''
$script:GateActions = @()
$script:GateActionsEpf = ''
$script:VerifiedActionPackage = $null
$script:GateActionsProblem = ''
$script:GateActionsNeeded = $false
$script:PlanActionsDir = ''
# Итог прогона в GitHub (publish.ps1, настройка RunReportRepo): папка прогона, когда она есть и отправка включена.
$script:PublishRunDir = ''
$script:GateOperation = $null
$script:RunTelemetry = $null
$script:ResumeReport = $null
$script:ActiveRunMarker = ''
$script:MaskValues = @()

function Clear-ActiveRunMarker {
    if ($script:ActiveRunMarker -and (Test-Path -LiteralPath $script:ActiveRunMarker)) {
        Remove-Item -LiteralPath $script:ActiveRunMarker -Force -ErrorAction SilentlyContinue
    }
    $script:ActiveRunMarker = ''
}

# Скрипт остановился: причина одной строкой. Место в скрипте показывается только для неожиданной
# ошибки. У остановки по throw с текстом оно ничего не объясняет; отличить её можно по тому,
# что идентификатор ошибки совпадает с её текстом.
trap {
    Write-Host ''
    $runFault = $_
    $reason = $_.Exception.Message
    if (Get-Command Protect-GateReportText -CommandType Function -ErrorAction SilentlyContinue) {
        $reason = Protect-GateReportText -Text $reason -LiteralValues $script:MaskValues
    }
    $hasUiTrap = ($null -ne (Get-Command -Name 'Write-UiStyled' -CommandType Function -ErrorAction SilentlyContinue))
    if ($hasUiTrap) { Write-UiStyled -Text ("Остановлено: {0}" -f $reason) -Color 'Red' -Style 'bad-bold' }
    else { Write-Host ("Остановлено: {0}" -f $reason) -ForegroundColor Red }
    # Проверка конфигурации, запущенная параллельно (ParallelCheckConfig), не должна пережить скрипт.
    Clear-ActiveRunMarker
    if ($null -ne $script:BackgroundCheck) { try { Stop-Process -Id $script:BackgroundCheck.Process.Id -Force -ErrorAction Stop } catch { } }
    if ($null -ne $script:CheckedStateTask -and $null -ne $script:CheckedStateTask.Process -and -not $script:CheckedStateTask.Process.HasExited) { try { Stop-Process -Id $script:CheckedStateTask.Process.Id -Force -ErrorAction Stop } catch { } }
    if ([string]$_.FullyQualifiedErrorId -ne [string]$_.Exception.Message -and $null -ne $_.InvocationInfo) {
        $posLine = "  {0}" -f ($_.InvocationInfo.PositionMessage -split "`r?`n")[0]
        if ($hasUiTrap) { Write-UiStyled -Text $posLine -Color 'DarkGray' } else { Write-Host $posLine -ForegroundColor DarkGray }
    }
    # Итог остановленного прогона - в GitHub: причина, шаги, что успели, конец run.log.
    if (Get-Variable -Name RunLogPath -Scope Script -ErrorAction SilentlyContinue) {
        try {
            Write-RunLog ('Остановлено: ' + $reason)
            $logHint = "Журнал прогона: {0}. Сверь последний выполненный шаг перед повторным запуском." -f $script:RunLogPath
            if ($hasUiTrap) { Write-UiStyled -Text $logHint -Color 'Yellow' } else { Write-Host $logHint -ForegroundColor Yellow }
        } catch { }
    }
    if ($script:RunTelemetry) {
        $cancelled = $_.Exception -is [OperationCanceledException] -or $reason -like 'Продолжение отменено:*' -or $reason -eq 'остановлено из интерфейса ci.exe'
        if ($cancelled) { Complete-RunTelemetry 'cancelled' 1 }
        elseif ([string]$runFault.FullyQualifiedErrorId -eq $runFault.Exception.Message) {
            Write-OperationEvent $script:RunTelemetry 'fail' @{status='failed'}
            Complete-RunTelemetry 'failed' 1
        }
        else {
            Write-OperationEvent $script:RunTelemetry 'crash' @{status='crashed'}
            Complete-RunTelemetry 'crashed' 1
        }
    }
    if ($script:PublishRunDir) { Invoke-RunPublish -Stage 'crash' -Message $reason }
    elseif ($null -ne $script:ResumeReport) {
        $outcome = 'failed'
        if ($reason -eq 'остановлено из интерфейса ci.exe' -or $reason -like 'Продолжение отменено:*') { $outcome = 'cancelled' }
        Complete-GateOperation -Context $script:ResumeReport -Outcome $outcome -Text $reason
    }
    exit 1
}

$Root = $PSScriptRoot
. (Join-Path $Root 'common.ps1')
. (Join-Path $Root 'meta-ib.ps1')
. (Join-Path $Root 'cluster-target.ps1')
. (Join-Path $Root 'operation-report.ps1')
. (Join-Path $Root 'operations.ps1')

function Start-RunTelemetry {
    param([string]$Name)
    $script:RunTelemetry = Start-GateOperation $cfg $configPath $Name $ParentOperationId
    $script:GateOperation = $script:RunTelemetry
    $script:UiOperation = $script:RunTelemetry
    Write-OperationEvent $script:RunTelemetry 'step' @{stage='prepare';title='Подготовка прогона'}
}

function Complete-RunTelemetry {
    param([string]$Status, [int]$Code)
    if (-not $script:RunTelemetry) { return }
    $fields = @{status=$Status;exitCode=$Code}
    if ($script:PublishRunDir) {
        $id = [IO.Path]::GetFileName($script:PublishRunDir)
        $fields.artifacts = @()
        if ($cfg['RunProgressToGit']) { $fields.artifacts += "live/$id.txt" }
        $readme = "runs/$id/README.md"
        $delivered = $false
        $receipt = Join-Path $script:PublishRunDir 'publish.json'
        if ([IO.File]::Exists($receipt)) {
            try {
                $state = (Read-GateReportText $receipt) | ConvertFrom-Json
                $delivered = [bool]($state.PSObject.Properties['filesSent'] -and $state.filesSent)
            } catch { }
        }
        if ($delivered) { $fields.artifacts += $readme }
        else { $fields.pendingArtifacts = @($readme) }
    }
    Write-OperationEvent $script:RunTelemetry 'finish' $fields
    $script:RunTelemetry = $null
    $script:GateOperation = $null
    $script:UiOperation = $null
}
# Версия гейта - из заголовка этого файла (её ставит сборщик); показывается в меню у «Обновить гейт».
$script:GateVersion = 'неизвестна'
$gateVersionFound = [regex]::Match((@(Get-Content -LiteralPath $PSCommandPath -Encoding UTF8 -TotalCount 80) -join "`n"), 'Версия (\d{8}\.\d{6})\.')
if ($gateVersionFound.Success) { $script:GateVersion = $gateVersionFound.Groups[1].Value }
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)

# Имя базы должно быть похоже на тестовую. То же правило, что в обработке «Выполнить после обновления».
$TestBasePattern = 'temp|test|copy|tmp|dev|sandbox|stand|тест|копи|стенд|песочниц'

#region Общие функции (Resolve-RootPath, Get-Setting, Get-MaskedLine, Write-RunLog, Get-PlainPassword — в common.ps1)

function Invoke-RunPublish {
    # Итог прогона - в GitHub (publish.ps1, настройка RunReportRepo, раздел 5.22). Сбой отправки прогон не портит.
    # Pending - отправить то, что не ушло раньше: прогон оборвался или не было связи.
    param([string]$Stage = 'final', [string]$Message = '', [switch]$Pending)
    try {
        if ($null -eq (Get-Variable -Name cfg -Scope Script -ErrorAction SilentlyContinue)) { return }
        if (-not [string](Get-Setting $cfg 'RunReportRepo' '') -and -not ($Pending -and ($cfg['PublishOperations'] -or $cfg['RunProgressToGit']))) { return } # ** Хлебников С.Ю. 20261124
        $publishScript = Join-Path $Root 'publish.ps1'
        if (-not (Test-Path -LiteralPath $publishScript)) { return }
        if ($Pending) { Start-GatePendingReports $configPath; return }
        if (-not $script:PublishRunDir) {
            # Не удалось записать метку передачи: итог останется в исходной папке операции.
            if ($Stage -eq 'final' -and $null -ne $script:ResumeReport) {
                $text = Get-Content -LiteralPath (Join-Path $RunDir 'summary.txt') -Encoding UTF8 -Raw
                Complete-GateOperation -Context $script:ResumeReport -Outcome $verdict -Text $text
            }
            return
        }
        if (Test-GateBackgroundReport $cfg) {
            Add-GateRunReportRequest $script:PublishRunDir $Stage $Message $configPath $cfg
            return
        }
        if ($Stage -eq 'crash' -and $UiStopState.Stopping) {
            # После q отправка файлов не задерживает выход. Штатный -Pending дочитает эту запись.
            $masked = Protect-GateReportText $Message (Get-PublishSecrets $cfg '')
            Save-GateReportJson (Join-Path $script:PublishRunDir 'end.pending') @{kind='crash'; reason=$masked; repo=$cfg['RunReportRepo']; filesRoute=(Get-GateRunFilesRoute $cfg)}
            return
        }
        & $publishScript -RunDir $script:PublishRunDir -Stage $Stage -Message $Message -Config $configPath
    }
    catch { Write-Host ("Итог прогона в GitHub не ушёл: {0}" -f $_.Exception.Message) -ForegroundColor Yellow }
}

function Get-ConnectionArgs {
    param([string]$User, [string]$Password)
    $list = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrEmpty($script:FileBase)) {
        $list.Add(('/F"{0}"' -f $script:FileBase))
    }
    else {
        $list.Add(('/S"{0}\{1}"' -f $script:Server, $script:Base))
    }
    if (-not [string]::IsNullOrEmpty($script:UnlockCode)) {
        $list.Add(('/UC"{0}"' -f $script:UnlockCode))
    }
    # Пустое имя = авторизация текущим пользователем Windows.
    if (-not [string]::IsNullOrEmpty($User)) {
        $list.Add(('/N"{0}"' -f $User))
        if (-not [string]::IsNullOrEmpty($Password)) {
            $list.Add(('/P"{0}"' -f $Password))
        }
    }
    return $list.ToArray()
}

$script:StepMedians = $null

function Get-ExpectedStepSeconds {
    # Сколько шаг обычно идёт: медиана по последним 15 прогонам, где шаг с этим именем прошёл.
    # Нет таких прогонов - 0, тогда строка хода без полосы.
    param([string]$Name, [double]$Size = 0)
    if ([string]::IsNullOrEmpty($Name)) { return 0 }
    # Сначала прогноз по статистике (stats.ps1): размер, время суток, калибровка. Нет записей - медиана, как раньше.
    $statPlan = Get-StatPlan -Title $Name -Size $Size
    if ($statPlan -gt 0) { return $statPlan }
    if ($null -eq $script:StepMedians) {
        $script:StepMedians = @{}
        $samples = @{}
        $runsFolder = Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))
        if (Test-Path -LiteralPath $runsFolder) {
            foreach ($run in @(Get-ChildItem -LiteralPath $runsFolder -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending | Select-Object -First 15)) {
                $file = Join-Path $run.FullName 'verdict.json'
                if (-not (Test-Path -LiteralPath $file)) { continue }
                try { $saved = (Get-Content -LiteralPath $file -Raw -Encoding UTF8) | ConvertFrom-Json } catch { continue }
                foreach ($step in @($saved.steps)) {
                    if ($null -eq $step -or [string]$step.status -ne 'OK' -or [int]$step.seconds -le 0) { continue }
                    $key = [string]$step.name
                    if (-not $samples.ContainsKey($key)) { $samples[$key] = New-Object System.Collections.Generic.List[int] }
                    $samples[$key].Add([int]$step.seconds)
                }
            }
        }
        foreach ($key in $samples.Keys) {
            $sorted = @($samples[$key] | Sort-Object)
            $script:StepMedians[$key] = $sorted[[int][Math]::Floor($sorted.Count / 2)]
        }
    }
    if ($script:StepMedians.ContainsKey($Name)) { return [double]$script:StepMedians[$Name] }
    return 0
}

function Start-RunPlatformProcess {
    param([string]$Exe, [string]$ArgumentLine, [string]$Title, [Diagnostics.ProcessStartInfo]$StartInfo)
    Test-UiStop
    try {
        if ($null -ne $StartInfo) { $process = [Diagnostics.Process]::Start($StartInfo) }
        else { $process = Start-Process -FilePath $Exe -ArgumentList $ArgumentLine -PassThru -ErrorAction Stop }
    }
    catch { throw ("Не удалось запустить {0} для шага «{1}». Проверь путь V8Bin и право запуска программы. Причина: {2}" -f $Exe, $Title, (Get-MaskedLine $_.Exception.Message)) }
    Register-UiProcess $process
    return $process
}

function Invoke-V8 {
    # Запускает 1С и ждёт завершения не дольше таймаута. По таймауту процесс снимается.
    param([string]$Exe, [string[]]$Arguments, [int]$TimeoutSec, [string]$Title = '', [switch]$NoStat)

    $argLine = $Arguments -join ' '
    $shown = [regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')
    Write-RunLog ("> {0} {1}" -f (Split-Path -Leaf $Exe), $shown)

    if ($Title) {
        Write-Host ("  ...  {0}: начато в {1}, жду не дольше {2} мин" -f $Title, (Get-Date -Format 'HH:mm:ss'), [int]($TimeoutSec / 60)) -ForegroundColor DarkGray
    }

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $Exe -ArgumentLine $argLine -Title $Title
    $null = $process.Handle   # без этого ExitCode после ожидания может оказаться пустым

    # Строка хода: полоса по времени прошлых прогонов этого шага или бегающий блок (ui.ps1).
    $finished = Wait-UiProcess -Process $process -Watch $watch -TimeoutSec $TimeoutSec -Title $Title -Expected (Get-ExpectedStepSeconds $Title)
    $exitCode = $null
    if ($finished) {
        $process.WaitForExit()
        $exitCode = $process.ExitCode
    }
    else {
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
    }
    $watch.Stop()

    $seconds = [int]$watch.Elapsed.TotalSeconds
    Write-RunLog ("  код={0} таймаут={1} секунд={2}" -f $exitCode, (-not $finished), $seconds)
    if ($Title -and -not $NoStat) {
        $statStatus = 'FAIL'
        if (-not $finished) { $statStatus = 'TIMEOUT' } elseif ($exitCode -eq 0) { $statStatus = 'OK' }
        Add-StatFact -Title $Title -Seconds $watch.Elapsed.TotalSeconds -Status $statStatus
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        TimedOut = (-not $finished)
        Seconds  = $seconds
    }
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
    elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $text = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    else {
        try {
            $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
            $text = $strictUtf8.GetString($bytes)
        }
        catch {
            $text = [System.Text.Encoding]::GetEncoding(1251).GetString($bytes)
        }
    }
    return @($text -split "`r?`n")
}

function ConvertTo-CheckRecords {
    # Превращает лог проверки в набор записей для сравнения с эталоном.
    # Ошибка компиляции занимает две строки (заголовок и строка кода с меткой <<?>>): склеиваем их в одну запись.
    # Номера строк и версии расширений убираем, иначе известное замечание после любой правки выглядит новым.
    # ** Хлебников С.Ю. 20261202 IgnorePattern исключает замечания тестовых, исключённых и сторонних расширений,
    # в том числе строки «Неразрешимые ссылки», у которых конфигуратор не повторяет имя расширения.
    param([string[]]$Lines, [string]$IgnorePattern = '')
    $set = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    $count = 0
    if ($null -ne $Lines) { $count = $Lines.Length }
    $index = 0
    $currentExtension = ''
    $metaPrefix = '^(?:Справочник|Документ|Отчет|Обработка|ОбщийМодуль|РегистрСведений|РегистрНакопления|РегистрБухгалтерии|РегистрРасчета|БизнесПроцесс|Задача|ПланВидовХарактеристик|ПланСчетов|ПланВидовРасчета|ПланОбмена|Роль|Подсистема|ОбщаяФорма|ОбщаяКоманда|ПодпискаНаСобытие|РегламентноеЗадание|Перечисление|Константа|ХранилищеНастроек|ЖурналДокументов|КритерийОтбора|ФункциональнаяОпция|ОпределяемыйТип|ОбщийРеквизит|Стиль|ЭлементСтиля|Язык|ВебСервис|HTTPСервис|XDTOПакет|Catalog|Document|Report|DataProcessor|CommonModule|InformationRegister|AccumulationRegister|AccountingRegister|CalculationRegister|BusinessProcess|Task|ChartOfCharacteristicTypes|ChartOfAccounts|ChartOfCalculationTypes|ExchangePlan|Role|Subsystem|CommonForm|CommonCommand|EventSubscription|ScheduledJob|Enum|Constant)\.'
    while ($index -lt $count) {
        $line = $Lines[$index]
        $index++
        if ($null -eq $line) { continue }
        $record = $line.Trim().Trim([char]0xFEFF)
        if ($record.Length -eq 0) { continue }
        # ** Хлебников С.Ю. 20261202 Служебная строка конфигуратора при чистой проверке - не замечание.
        if ($record -match '^(?:Ошибок не обнаружено|No errors found)\.?$') { continue }
        # ** Хлебников С.Ю. 20261202 конец
        if ($record.StartsWith('{')) {
            if ($record -match '^\{([^\s\.\{\}]+)\s+') {
                $extCand = $Matches[1]
                if (($extCand + '.') -notmatch $metaPrefix) { $currentExtension = $extCand }
            }
            $record = $record -replace '\(\d+\s*,\s*\d+\)\}', '()}'
            if ($index -lt $count -and $null -ne $Lines[$index] -and $Lines[$index].Contains('<<?>>')) {
                $record = $record + ' :: ' + $Lines[$index].Trim()
                $index++
            }
        }
        else {
            # "Расширение (1.2.3.4): текст" -> "Расширение: текст"
            $record = $record -replace '^(\S+) \([^)]*\): ', '$1: '
            if ($record -match '^([^\s\.\:]+):\s+') {
                $extCand = $Matches[1]
                if (($extCand + '.') -notmatch $metaPrefix) { $currentExtension = $extCand }
            }
            elseif ($record -match '^([^\s\.]+)\s+([^\s]+)') {
                $extCand = $Matches[1]
                $objCand = $Matches[2]
                if (($extCand + '.') -notmatch $metaPrefix -and $objCand -match $metaPrefix) {
                    $currentExtension = $extCand
                }
            }
        }
        if ($IgnorePattern) {
            if ($record -match $IgnorePattern) { continue }
            if ($record.Contains('Неразрешимые ссылки') -and $currentExtension -and (($currentExtension + ' ') -match $IgnorePattern)) { continue }
        }
        [void]$set.Add($record)
    }
    return @($set)
    # ** Хлебников С.Ю. 20261202 конец
}

function Get-RecordKind {
    # Вид замечания и его вес. Красные блокируют выкладку, жёлтые нужно посмотреть глазами.
    param([string]$Record)
    if ($Record.StartsWith('{')) { return [pscustomobject]@{ Kind = 'ошибка компиляции'; Red = $true } }
    if ($Record.Contains('Неразрешимые ссылки')) { return [pscustomobject]@{ Kind = 'неразрешимые ссылки'; Red = $true } }
    if ($Record.Contains('Возможно ошибочн')) { return [pscustomobject]@{ Kind = 'возможно ошибочное обращение'; Red = $false } }
    if ($Record.Contains('Отсутствует обработчик')) { return [pscustomobject]@{ Kind = 'отсутствует обработчик'; Red = $false } }
    return [pscustomobject]@{ Kind = 'прочее'; Red = $true }
}

function Test-DesignerBusy {
    # Пакетный конфигуратор не подключился: конфигурация этой базы открыта в другом конфигураторе.
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($null -eq $line) { continue }
        if ($line.Contains('уже работает конфигуратор') -or $line.Contains('уже открыта Конфигуратором') -or $line.Contains('Ошибка блокировки информационной базы для конфигурирования')) { return $true }
    }
    return $false
}

function Compare-WithBaseline {
    param([string[]]$Current, [string]$BaselineFile)
    $hasBaseline = Test-Path -LiteralPath $BaselineFile
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    if ($hasBaseline) {
        foreach ($line in [System.IO.File]::ReadAllLines($BaselineFile, [System.Text.Encoding]::UTF8)) {
            [void]$known.Add($line)
        }
    }
    $new = New-Object System.Collections.Generic.List[string]
    $present = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($line in $Current) {
        [void]$present.Add($line)
        if (-not $known.Contains($line)) { $new.Add($line) }
    }
    $missing = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($line in $known) {
        if (-not $present.Contains($line)) { [void]$missing.Add($line) }
    }
    return [pscustomobject]@{
        HasBaseline = $hasBaseline
        NewLines    = $new.ToArray()
        KnownCount  = $known.Count
        GoneCount   = $missing.Count
        Missing     = @($missing)
    }
}

function Get-LogTail {
    param([string[]]$Lines, [int]$Count = 4)
    $meaningful = @($Lines | Where-Object { $null -ne $_ -and $_.Trim().Length -gt 0 })
    if ($meaningful.Count -eq 0) { return 'лог пуст' }
    $tail = @($meaningful | Select-Object -Last $Count)
    return ($tail -join ' | ')
}

function New-StepTelemetryDiagnostic {
    param([string]$Kind, [string]$Code, [hashtable]$Counts = $null, [string[]]$Items = @())
    $diag = [ordered]@{ kind = $Kind; code = $Code }
    if ($null -ne $Counts -and $Counts.Count -gt 0) { $diag.counts = $Counts }
    $cleanItems = @($Items | Where-Object { $_ } | Select-Object -Unique -First 20)
    if ($cleanItems.Count -gt 0) { $diag.items = $cleanItems }
    return $diag
}

function Get-SelfCheckRecordTelemetryKey {
    param([string]$Line)
    if (-not $Line -or $Line -cnotmatch '^\[(ОШИБКА|ВНИМАНИЕ|ПРОПУСК)\]\s+(.+)$') { return $null }
    $lvl = $Matches[1]
    $rest = $Matches[2].Trim()
    $sep = $rest.IndexOf(' :: ')
    if ($sep -gt 0) { $rawKey = $rest.Substring(0, $sep).Trim() }
    else { $rawKey = ($rest -split '\s+', 2)[0].Trim() }
    $rawKey = $rawKey.TrimEnd(':', ',', ';', '.')
    if (-not $rawKey -or $rawKey -cnotmatch '^[\p{L}\p{Nd}_.-]+(?:[\|/:][\p{L}\p{Nd}_.-]+){0,6}$') { return $null }
    return ('{0}:{1}' -f $lvl, $rawKey)
}

function Get-CheckRecordTelemetryKey {
    param([string]$Line)
    if (-not $Line) { return $null }
    $trimmed = $Line.TrimStart(' ', "`t", '{')
    if ($trimmed -cmatch '^([\p{L}_][\p{L}\p{Nd}_]*(?:\.[\p{L}_][\p{L}\p{Nd}_]*)+)') { return $Matches[1] }
    return $null
}

function Add-StepResult {
    param(
        [string]$Name,
        [ValidateSet('OK', 'WARN', 'FAIL', 'SKIP')][string]$Status,
        [string]$Detail = '',
        [string]$Log = '',
        [int]$Seconds = 0,
        # Шаг взят готовым из прежнего прогона (продолжение с упавшего шага): имя прогона, где он выполнялся.
        [string]$From = '',
        [hashtable]$UnitTests,
        [hashtable]$Diagnostic = $null
    )
    Test-UiStop
    # phase - этап прогона, к которому относится шаг: по этапам продолжение берёт шаги готовыми.
    $Detail = Get-MaskedLine $Detail
    $step = [pscustomobject]@{
        name    = $Name
        status  = $Status
        detail  = $Detail
        log     = $Log
        seconds = $Seconds
        phase   = $script:StepPhase
        from    = $From
    }
    $script:Steps.Add($step)
    Write-UiTelemetryResult -Title $Name -Status $Status -Seconds $Seconds -UnitTests $UnitTests -Diagnostic $Diagnostic
    if ($script:StepsLogPath) {
        try { [System.IO.File]::AppendAllText($script:StepsLogPath, ((ConvertTo-Json -InputObject $step -Compress -Depth 3) + "`r`n"), $Utf8Bom) } catch { }
    }
    $color = 'Gray'
    if ($Status -eq 'OK') { $color = 'Green' }
    if ($Status -eq 'WARN') { $color = 'Yellow' }
    if ($Status -eq 'FAIL') { $color = 'Red' }
    $fromMark = ''
    if ($From) { $fromMark = (' (из прогона {0})' -f $From) }
    Write-Host ("[{0,-4}] {1}{2}" -f $Status, $Name, $fromMark) -ForegroundColor $color
    if ($Detail) {
        $detailLimit = if ($Status -in @('WARN', 'FAIL')) { 420 } else { 360 }
        $detailColor = if ($Status -in @('OK', 'SKIP')) { 'DarkGray' } elseif ($Status -eq 'WARN') { 'Yellow' } else { 'Red' }
        if ($script:UiChannelDir -and $Detail.Length -gt $detailLimit) {
            $preview = $Detail.Substring(0, $detailLimit).TrimEnd() + '…'
            Write-UiStyled -Text ("       {0}" -f $preview) -Color $detailColor
            $detailLines = @($Detail -split '(?:;\s+|\s+\|\s+)' | Where-Object { $_.Trim() })
            if ($detailLines.Count -le 1) { $detailLines = @($Detail) }
            Write-UiFold -Title ("Подробности: {0}" -f $Name) -Summary ("символов: {0}" -f $Detail.Length) -Lines $detailLines -Style $(if ($Status -eq 'FAIL') { 'bad' } elseif ($Status -eq 'WARN') { 'warn' } else { 'dim' }) -ConsoleLimit 0
        }
        else {
            Write-UiStyled -Text ("       {0}" -f $Detail) -Color $detailColor
        }
    }
    Write-RunLog ("[{0}] {1}{2}: {3}" -f $Status, $Name, $fromMark, $Detail)
    if ($Log -and $Status -in @('WARN', 'FAIL')) {
        $location = "Файл шага: $Log"
        if (-not (Test-Path -LiteralPath $Log -PathType Leaf -ErrorAction SilentlyContinue)) { $location = "Ожидался файл шага: $Log" }
        Write-UiStyled -Text ('       ' + (Get-MaskedLine $location)) -Color 'DarkGray'
        Write-RunLog $location
    }
}

$script:WinApiReady = $false

function Initialize-WinApi {
    # Функции Windows для перечисления и съёмки окон процесса. Если не собрались, прогон идёт дальше без снимков.
    if ($script:WinApiReady) { return $true }
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        Add-Type -ReferencedAssemblies 'System.Drawing' -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;

public static class CiWindows
{
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder text, int maxCount);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    private static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public static IntPtr[] VisibleWindows(int processId)
    {
        List<IntPtr> found = new List<IntPtr>();
        EnumWindowsProc callback = delegate(IntPtr hWnd, IntPtr lParam)
        {
            uint windowProcessId;
            GetWindowThreadProcessId(hWnd, out windowProcessId);
            if (windowProcessId == (uint)processId && IsWindowVisible(hWnd))
            {
                found.Add(hWnd);
            }
            return true;
        };
        EnumWindows(callback, IntPtr.Zero);
        GC.KeepAlive(callback);
        return found.ToArray();
    }

    public static string Describe(IntPtr hWnd)
    {
        StringBuilder title = new StringBuilder(512);
        StringBuilder className = new StringBuilder(256);
        GetWindowText(hWnd, title, title.Capacity);
        GetClassName(hWnd, className, className.Capacity);
        RECT rect;
        GetWindowRect(hWnd, out rect);
        return string.Format("\"{0}\" [{1}, {2}x{3}]", title, className, rect.Right - rect.Left, rect.Bottom - rect.Top);
    }

    public static bool Capture(IntPtr hWnd, string path)
    {
        RECT rect;
        if (!GetWindowRect(hWnd, out rect))
        {
            return false;
        }
        int width = rect.Right - rect.Left;
        int height = rect.Bottom - rect.Top;
        if (width < 50 || height < 30)
        {
            return false;
        }
        bool printed;
        using (Bitmap bitmap = new Bitmap(width, height))
        {
            using (Graphics graphics = Graphics.FromImage(bitmap))
            {
                IntPtr hdc = graphics.GetHdc();
                printed = PrintWindow(hWnd, hdc, 2);
                graphics.ReleaseHdc(hdc);
            }
            bitmap.Save(path, ImageFormat.Png);
        }
        return printed;
    }
}
'@
        $script:WinApiReady = $true
    }
    catch {
        Write-RunLog ("Не удалось подготовить съёмку окон: {0}" -f $_.Exception.Message)
    }
    return $script:WinApiReady
}

function Save-ProcessWindows {
    # Заголовки и снимки видимых окон процесса. Снимается только сам клиент, остальной экран в кадр не попадает.
    param([int]$ProcessId, [string]$FilePrefix)
    $descriptions = New-Object System.Collections.Generic.List[string]
    if (-not (Initialize-WinApi)) {
        $descriptions.Add('окна перечислить не удалось')
        return $descriptions.ToArray()
    }
    try {
        $number = 0
        foreach ($handle in [CiWindows]::VisibleWindows($ProcessId)) {
            $number++
            $description = [CiWindows]::Describe($handle)
            $shotName = ''
            try {
                $shotPath = "{0}_window{1}.png" -f $FilePrefix, $number
                if ([CiWindows]::Capture($handle, $shotPath)) { $shotName = Split-Path -Leaf $shotPath }
            }
            catch { }
            if ($shotName) { $description = "{0} снимок {1}" -f $description, $shotName }
            $descriptions.Add($description)
        }
        if ($number -eq 0) { $descriptions.Add('видимых окон у клиента нет') }
    }
    catch {
        $descriptions.Add(("окна перечислить не удалось: {0}" -f $_.Exception.Message))
    }
    return $descriptions.ToArray()
}

#endregion

#region Самопроверка: разбор файлов обработки «Выполнить после обновления»

# Строка журнала самопроверки с записью: «ЧЧ:мм:сс [ВИД] текст». Продолжение записи идёт с отступом в 20 пробелов.
$SelfCheckLineRegex = New-Object System.Text.RegularExpressions.Regex('^\d\d:\d\d:\d\d \[(ОК|ОШИБКА|ВНИМАНИЕ|ПРОПУСК|ИНФО)\]\s*(.*)$')
$SelfCheckIndent = '                    '
$SelfCheckBrokenTask = 'задание не завершилось: клиент 1С завис или закрылся, результата нет'

function Read-KeyValueFile {
    # Файл из строк «ключ=значение» -> таблица. Файла нет или он ещё пишется - таблица пустая.
    param([string]$Path)
    $table = @{}
    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path)) { return $table }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) }
    catch { return $table }
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        $position = $clean.IndexOf('=')
        if ($position -le 0) { continue }
        $table[$clean.Substring(0, $position).Trim()] = $clean.Substring($position + 1)
    }
    return $table
}

function Read-SelfCheckPiece {
    # Часть журнала: заголовок из строк «@@имя=значение» до строки «@@journal», дальше строки журнала.
    param([string]$Path)
    # После строк журнала могут идти снимки шагов: строка «@@snapshots», дальше блоки
    # «@@snap <ключ>», строки текста с «|» в начале, «@@snap-end». В журнал и записи они не идут.
    $header = @{}
    $blocks = New-Object System.Collections.Generic.List[string]
    $body = New-Object System.Collections.Generic.List[string]
    $snapshots = [ordered]@{}
    $inBody = $false
    $inSnapshots = $false
    $snapKey = $null
    $snapLines = $null
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        if ($null -eq $line) { continue }
        if ($inSnapshots) {
            if ($line.StartsWith('@@snap ', [System.StringComparison]::Ordinal)) {
                $snapKey = $line.Substring(7).Trim()
                $snapLines = New-Object System.Collections.Generic.List[string]
            }
            elseif ($line -eq '@@snap-end') {
                if ($null -ne $snapKey -and $snapKey.Length -gt 0) { $snapshots[$snapKey] = $snapLines.ToArray() }
                $snapKey = $null
                $snapLines = $null
            }
            elseif ($null -ne $snapLines -and $line.StartsWith('|', [System.StringComparison]::Ordinal)) {
                $snapLines.Add($line.Substring(1))
            }
            continue
        }
        if ($inBody) {
            if ($line -eq '@@snapshots') { $inSnapshots = $true; continue }
            $body.Add($line)
            continue
        }
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean -eq '@@journal') { $inBody = $true; continue }
        if ($clean.StartsWith('@@')) {
            $position = $clean.IndexOf('=')
            if ($position -le 2) { continue }
            $key = $clean.Substring(2, $position - 2)
            # Шаги самопроверки (@@block, по строке на шаг) - списком: по ним ci.exe рисует второй трубопровод.
            if ($key -eq 'block') { $blocks.Add($clean.Substring($position + 1)); continue }
            $header[$key] = $clean.Substring($position + 1)
        }
    }
    return [pscustomobject]@{ Header = $header; Blocks = $blocks.ToArray(); Body = $body.ToArray(); Snapshots = $snapshots; Complete = $inBody }
}

function Get-SelfCheckPieceFiles {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -Filter 'p*.txt' -File | Where-Object { $_.Name -match '^p\d{6}\.txt$' } | Sort-Object Name)
}

function Format-SelfCheckText {
    # Убирает из текста записи то, что меняется от прогона к прогону само по себе.
    param([string]$Text)
    $result = [regex]::Replace($Text, '\(\d+(\s*,\s*\d+)?\)\}', '()}')     # номера строк модулей в текстах ошибок
    $result = [regex]::Replace($result, '\d+ мс', 'N мс')                   # длительности
    $result = [regex]::Replace($result, '\d{8}\.\d{6}', '<сборка>')         # версии вида ГГГГММДД.ЧЧММСС
    $result = [regex]::Replace($result, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>')
    # Даты, время и числа: счётчики запусков, записей, «последний запуск в ...» меняются между «до» и «после»
    # сами по себе. Прогон 20261117-002249: запись об ошибке регламентного задания подрядчика содержала число
    # запусков и время последнего, и без этой замены каждый прогон давал бы её как новую ошибку.
    $result = [regex]::Replace($result, '\d{1,2}\.\d{1,2}\.\d{4}(\s+\d{1,2}:\d{2}(:\d{2})?)?', '<дата>')
    $result = [regex]::Replace($result, '\d{1,2}:\d{2}:\d{2}', '<время>')
    $result = [regex]::Replace($result, '\b\d+\b', 'N')
    return $result
}

function ConvertTo-SelfCheckRecords {
    # Строки журнала одного задания -> записи «[ВИД] ключ задания :: текст». Записи ИНФО в сравнение не идут.
    param([string]$Key, [string[]]$Lines)
    $records = New-Object System.Collections.Generic.List[string]
    $current = $null
    foreach ($line in $Lines) {
        if ($null -eq $line) { continue }
        $found = $SelfCheckLineRegex.Match($line)
        if ($found.Success) {
            if ($null -ne $current) { $records.Add($current) }
            $current = $null
            $kind = $found.Groups[1].Value
            if ($kind -cne 'ИНФО') {
                $text = Format-SelfCheckText $found.Groups[2].Value.Trim()
                $current = '[{0}] {1} :: {2}' -f $kind, $Key, $text
            }
            continue
        }
        if ($line.StartsWith($SelfCheckIndent, [System.StringComparison]::Ordinal)) {
            # Продолжение записи. Продолжение записи ИНФО пропускается вместе с ней.
            if ($null -ne $current) {
                $part = Format-SelfCheckText $line.Trim()
                if ($part.Length -gt 0) { $current = $current + ' || ' + $part }
            }
            continue
        }
        # Заголовок шага, итог шага, пустая строка: запись закончилась.
        if ($null -ne $current) { $records.Add($current) }
        $current = $null
    }
    if ($null -ne $current) { $records.Add($current) }
    return $records.ToArray()
}

function Read-SelfCheckKnown {
    # Записи эталона самопроверки множеством - для экрана хода: какие ошибки, предупреждения и пропуски уже
    # известны. Приводятся так же, как в Compare-SelfCheck. Эталона нет - $null.
    param([string]$ReferenceFile)
    if (-not $ReferenceFile -or -not (Test-Path -LiteralPath $ReferenceFile)) { return $null }
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($line in [System.IO.File]::ReadAllLines($ReferenceFile, [System.Text.Encoding]::UTF8)) {
        if ($null -ne $line) { [void]$known.Add((Format-SelfCheckText $line.TrimStart([char]0xFEFF))) }
    }
    return , $known
}

function Add-SelfCheckKnownCounts {
    # Экран хода самопроверки: сколько ошибок, предупреждений и пропусков каждого шага уже есть в эталоне.
    # Сверка - по тексту записи, как в вердикте (Compare-SelfCheck), а не по числу: новая ошибка на месте
    # прежней должна остаться красной. State: Known - множество эталона, ByStep - «шаг -> три числа»,
    # Pieces - сколько частей журнала уже разобрано, Key и Step - задание, которое объявила последняя из них.
    # Строки части относятся к заданию, объявленному предыдущей частью. Последняя часть берётся, когда ей больше
    # двух секунд (или итог уже записан): её могут ещё дописывать.
    param($State, [object[]]$Files, [bool]$Finished)
    if ($null -eq $State -or $null -eq $State.Known) { return }
    while ($State.Pieces -lt $Files.Count) {
        $file = $Files[$State.Pieces]
        $isLast = ($State.Pieces -eq $Files.Count - 1)
        if ($isLast -and -not $Finished -and ((Get-Date) - $file.LastWriteTime).TotalSeconds -lt 2) { break }
        $piece = $null
        try { $piece = Read-SelfCheckPiece $file.FullName } catch { break }
        if (-not $piece.Complete) { break }
        foreach ($record in @(ConvertTo-SelfCheckRecords -Key $State.Key -Lines $piece.Body)) {
            $slot = -1
            if ($record.StartsWith('[ОШИБКА]', [System.StringComparison]::Ordinal)) { $slot = 0 }
            elseif ($record.StartsWith('[ВНИМАНИЕ]', [System.StringComparison]::Ordinal)) { $slot = 1 }
            elseif ($record.StartsWith('[ПРОПУСК]', [System.StringComparison]::Ordinal)) { $slot = 2 }
            if ($slot -lt 0 -or -not $State.Known.Contains((Format-SelfCheckText $record))) { continue }
            if (-not $State.ByStep.ContainsKey($State.Step)) { $State.ByStep[$State.Step] = @(0, 0, 0) }
            $State.ByStep[$State.Step][$slot]++
        }
        if ($piece.Header.ContainsKey('key')) {
            $State.Key = [string]$piece.Header['key']
            $State.Step = [string](Get-Setting $piece.Header 'step' '')
        }
        else { $State.Key = '(конец)'; $State.Step = '' }
        $State.Pieces++
    }
}


function Write-SelfCheckKnownFile {
    # Известное по шагам - обработке самопроверки: её экран в окне 1С красит карточку шага только по новому.
    # Файл known.txt в папке сеанса, строка на шаг: «ошибок/внимание/пропусков|имя шага». Пишется, когда
    # изменился, через временный файл: обработка читает его в начале каждого задания. Не записался
    # (обработка как раз читает) - запишется в следующий раз.
    param($State, [string]$Path)
    if ($null -eq $State -or $null -eq $State.Known) { return }
    $text = (@($State.ByStep.Keys | Sort-Object | ForEach-Object { '{0}|{1}' -f (@($State.ByStep[$_]) -join '/'), $_ }) -join "`r`n")
    if ($text -ceq [string]$State.Written) { return }
    try {
        [System.IO.File]::WriteAllText(($Path + '.tmp'), ($text + "`r`n"), $Utf8Bom)
        Move-Item -LiteralPath ($Path + '.tmp') -Destination $Path -Force
        $State.Written = $text
    }
    catch { }
}


function Compare-SelfCheck {
    # Сравнивает записи самопроверки с эталоном. Новое - то, чего в эталоне нет.
    param([string[]]$Current, [string]$ReferenceFile)
    $hasReference = Test-Path -LiteralPath $ReferenceFile
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    if ($hasReference) {
        foreach ($line in [System.IO.File]::ReadAllLines($ReferenceFile, [System.Text.Encoding]::UTF8)) {
            # Эталон, снятый прежней версией гейта, приводится к нынешнему виду: замены в Format-SelfCheckText
            # только добавлялись, повторное применение к уже приведённой записи ничего не меняет.
            if ($null -ne $line) { [void]$known.Add((Format-SelfCheckText $line.TrimStart([char]0xFEFF))) }
        }
    }
    $present = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $newErrors = New-Object System.Collections.Generic.List[string]
    $newWarnings = New-Object System.Collections.Generic.List[string]
    $newSkips = New-Object System.Collections.Generic.List[string]
    $errorsTotal = 0
    foreach ($currentRecord in $Current) {
        $record = Format-SelfCheckText $currentRecord
        if (-not $present.Add($record)) { continue }
        $isError = $record.StartsWith('[ОШИБКА]', [System.StringComparison]::Ordinal)
        if ($isError) { $errorsTotal++ }
        if ($known.Contains($record)) { continue }
        if ($isError) { $newErrors.Add($record) }
        elseif ($record.StartsWith('[ВНИМАНИЕ]', [System.StringComparison]::Ordinal)) { $newWarnings.Add($record) }
        elseif ($record.StartsWith('[ПРОПУСК]', [System.StringComparison]::Ordinal)) { $newSkips.Add($record) }
    }
    $fixedErrors = 0
    $goneOk = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($record in $known) {
        if ($present.Contains($record)) { continue }
        if ($record.StartsWith('[ОШИБКА]', [System.StringComparison]::Ordinal)) { $fixedErrors++ }
        elseif ($record.StartsWith('[ОК]', [System.StringComparison]::Ordinal)) { [void]$goneOk.Add($record) }
    }
    return [pscustomobject]@{
        HasReference = $hasReference
        NewErrors    = $newErrors.ToArray()
        NewWarnings  = $newWarnings.ToArray()
        NewSkips     = $newSkips.ToArray()
        ErrorsTotal  = $errorsTotal
        FixedErrors  = $fixedErrors
        GoneOk       = $goneOk.Count
        GoneOkRecords = @($goneOk)
    }
}

function Format-SelfCheckSnapshot {
    # Текст снимка -> строки для сравнения. XML (сообщение обмена) разбирается и раскладывается по строкам
    # с отступами, из него убираются поля заголовка, которые меняются при каждой выгрузке сами по себе:
    # дата создания и номера сообщений; у дат последнего обновления (LastUpdate) значение заменяется на «*» -
    # сами поля остаются, чтобы было видно, если их стало больше или меньше. Не XML - строки как есть, без хвостовых пробелов.
    param([string[]]$Lines)
    $text = ($Lines -join "`n").Trim()
    if ($text.StartsWith('<')) {
        try {
            $document = New-Object System.Xml.XmlDocument
            $document.PreserveWhitespace = $false
            $document.LoadXml($text)
            # Объявление XML (кодировка) убирается: при записи в строку оно мешает и сравнивать в нём нечего.
            foreach ($child in @($document.ChildNodes)) { if ($child -is [System.Xml.XmlDeclaration]) { [void]$document.RemoveChild($child) } }
            $volatile = @($document.SelectNodes("//*[local-name()='CreationDate' or local-name()='MessageNo' or local-name()='ReceivedNo']"))
            foreach ($node in $volatile) { [void]$node.ParentNode.RemoveChild($node) }
            # LastUpdate в заголовке сообщения - даты, которые сдвигаются сами между прогонами (прогоны 18 и 19.11.2026:
            # «снимки изменились», а разница - только в них).
            foreach ($node in @($document.SelectNodes("//*[local-name()='LastUpdate']"))) { $node.InnerText = '*' }
            $settings = New-Object System.Xml.XmlWriterSettings
            $settings.Indent = $true
            $settings.IndentChars = '  '
            $settings.OmitXmlDeclaration = $true
            $settings.NewLineChars = "`n"
            $builder = New-Object System.Text.StringBuilder
            $writer = [System.Xml.XmlWriter]::Create($builder, $settings)
            $document.Save($writer)
            $writer.Close()
            return , @($builder.ToString().Split("`n") | ForEach-Object { $_.TrimEnd() } | Where-Object { $_.Length -gt 0 })
        }
        catch { }
    }
    return , @($Lines | ForEach-Object { $_.TrimEnd() })
}

function Write-SelfCheckSnapshots {
    # Снимки -> файл: блоки «@@snap <ключ>», строки с «|» в начале, «@@snap-end». Ключи по порядку.
    param($Snapshots, [string]$Path)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($key in @($Snapshots.Keys | Sort-Object)) {
        $lines.Add('@@snap ' + $key)
        foreach ($line in @($Snapshots[$key])) { $lines.Add('|' + $line) }
        $lines.Add('@@snap-end')
    }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), $Utf8Bom)
}

function Read-SelfCheckSnapshots {
    # Файл снимков -> таблица «ключ -> строки». Файла нет - таблица пустая.
    param([string]$Path)
    $result = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $result }
    $key = $null
    $lines = $null
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith('@@snap ', [System.StringComparison]::Ordinal)) {
            $key = $clean.Substring(7).Trim()
            $lines = New-Object System.Collections.Generic.List[string]
        }
        elseif ($clean -eq '@@snap-end') {
            if ($null -ne $key) { $result[$key] = $lines.ToArray() }
            $key = $null
            $lines = $null
        }
        elseif ($null -ne $lines -and $clean.StartsWith('|', [System.StringComparison]::Ordinal)) {
            $lines.Add($clean.Substring(1))
        }
    }
    return $result
}

#region Обмены: итоги пробной выгрузки «до» и «после»

function Write-ExchangeResults {
    # Итоги выгрузки -> файл «состояние<TAB>узел|объект|УИД<TAB>описание ошибки», ключи по порядку.
    param($Results, [string]$Path)
    $lines = @($Results.Keys | Sort-Object | ForEach-Object { '{0}{1}{2}{1}{3}' -f $Results[$_].State, "`t", $_, $Results[$_].Text })
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, $Utf8Bom)
}

function Read-ExchangeResults {
    # Файл итогов выгрузки -> таблица «ключ -> State, Text». Файла нет - $null.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $table = [ordered]@{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $parts = $line.TrimStart([char]0xFEFF).Split("`t")
        if ($parts.Count -lt 2 -or -not $parts[1]) { continue }
        $text = ''
        if ($parts.Count -ge 3) { $text = $parts[2] }
        $table[$parts[1]] = [pscustomobject]@{ State = $parts[0]; Text = $text }
    }
    return $table
}

function Read-ExchangeSnapshotKeys {
    # Ключи «узел|объект|УИД» тех объектов, чьи XML-снимки «обмен|...» есть в файле снимков эталона.
    param([string]$Path)
    $keys = @{}
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $keys }
    $prefix = '@@snap обмен|'
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
            $exchangeKey = $clean.Substring($prefix.Length).Trim()
            if ($exchangeKey.Length -gt 0) { $keys[$exchangeKey] = $true }
        }
    }
    return $keys
}

function Write-ExchangeSetFile {
    # Набор объектов прогона «до» для «после»: строки «узел<TAB>полное имя<TAB>УИД[<TAB>снимок]» (параметр exch= обработки).
    # Четвёртая колонка «снимок» помечает объекты, чей XML-снимок «обмен|...» есть в эталоне, чтобы «после»
    # снимало те же сообщения обмена и они не пропадали при сравнении снимков.
    param($Results, [string]$Path, $SnapshotKeys = $null)
    $hasSnapshots = ($null -ne $SnapshotKeys -and $SnapshotKeys.Count -gt 0)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($key in @($Results.Keys | Sort-Object)) {
        $k = [string]$key
        $parts = $k.Split('|')
        if ($parts.Count -lt 3) { continue }
        $row = '{0}{1}{2}{1}{3}' -f $parts[0], "`t", $parts[1], $parts[2]
        if ($hasSnapshots -and $SnapshotKeys.ContainsKey($k)) { $row += "`tснимок" }
        $lines.Add($row)
    }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), $Utf8Bom)
}

function Format-ExchangeKey {
    # «узел|Документ.Х|УИД» -> «узел: Документ.Х <УИД>» для текстов шага.
    param([string]$Key)
    $parts = $Key.Split('|')
    if ($parts.Count -ge 3) { return ('{0}: {1} {2}' -f $parts[0], $parts[1], $parts[2]) }
    return $Key
}

function Compare-ExchangeResults {
    # Итоги выгрузки «до» и «после» по одному набору объектов:
    # Broken - выгрузился до, упал после (комплект сломал обмен); StillBroken - упал и до, и после
    # (обмен сломан ещё до загрузки комплекта); Fixed - упал до, выгрузился после; NewFailed - объекта в «до» нет,
    # после упал; Gone - объект был в «до», после его нет (не выгружался).
    param($Before, $After)
    $broken = New-Object System.Collections.Generic.List[string]
    $still = New-Object System.Collections.Generic.List[string]
    $fixed = New-Object System.Collections.Generic.List[string]
    $newFailed = New-Object System.Collections.Generic.List[string]
    $gone = New-Object System.Collections.Generic.List[string]
    $brokenKeys = New-Object System.Collections.Generic.List[string]
    $stillKeys = New-Object System.Collections.Generic.List[string]
    $newFailedKeys = New-Object System.Collections.Generic.List[string]
    $okAfter = 0
    foreach ($key in @($After.Keys)) {
        $now = $After[$key]
        if ($now.State -eq 'ok') { $okAfter++ }
        $was = $null
        if ($null -ne $Before -and $Before.Contains($key)) { $was = $Before[$key] }
        $label = Format-ExchangeKey $key
        if ($now.State -ne 'ok') { $label += (': ' + $now.Text) }
        if ($null -eq $was) {
            if ($now.State -ne 'ok') { $newFailed.Add($label); $newFailedKeys.Add([string]$key) }
            continue
        }
        if ($was.State -eq 'ok' -and $now.State -ne 'ok') { $broken.Add($label); $brokenKeys.Add([string]$key) }
        elseif ($was.State -ne 'ok' -and $now.State -ne 'ok') { $still.Add($label); $stillKeys.Add([string]$key) }
        elseif ($was.State -ne 'ok' -and $now.State -eq 'ok') { $fixed.Add(((Format-ExchangeKey $key) + ' (было: ' + $was.Text + ')')) }
    }
    if ($null -ne $Before) {
        foreach ($key in @($Before.Keys)) { if (-not $After.Contains($key)) { $gone.Add((Format-ExchangeKey $key)) } }
    }
    return [pscustomobject]@{
        Total = @($After.Keys).Count; OkAfter = $okAfter
        Broken = $broken.ToArray(); StillBroken = $still.ToArray(); Fixed = $fixed.ToArray()
        NewFailed = $newFailed.ToArray(); Gone = $gone.ToArray()
        BrokenKeys = $brokenKeys.ToArray(); StillBrokenKeys = $stillKeys.ToArray(); NewFailedKeys = $newFailedKeys.ToArray()
    }
}

function Invoke-ExchangeCompareStep {
    # Шаг «Обмены: до и после». Красный - выгрузка, которая была целой до загрузки комплекта (или в эталоне), упала
    # после, либо упал объект, которого в «до» не было. Жёлтый - обмен сломан ещё до загрузки комплекта: в эталоне
    # это не прячется, строка идёт и в начало report.txt. Починившаяся выгрузка - сведения. Правила обмена изменены
    # (R3), а выгрузок нет - жёлтый: обмен не проверен. Строки для report.txt - в exchange-compare.txt.
    param($After, $BeforeFile, [bool]$WithKit)
    $stepName = 'Обмены: до и после'
    $before = Read-ExchangeResults $BeforeFile
    $changed = @($script:ExchangeRulesChanged)
    if ($After.Count -eq 0) {
        if ($changed.Count -gt 0) {
            $detail = "правила обмена изменены, а обмен не проверен: шаг «Обмены» самопроверки ни одного объекта не выгрузил (нет узлов, нет объектов или запись запрещена - причина в журнале самопроверки). Изменения: {0}" -f ((@($changed | Select-Object -First 3)) -join ' | ')
            [System.IO.File]::WriteAllLines((Join-Path $RunDir 'exchange-compare.txt'), [string[]]@(('ВНИМАНИЕ' + "`t" + $detail)), $Utf8Bom)
            $exchDiag = New-StepTelemetryDiagnostic -Kind 'exchange' -Code 'not_checked' -Counts @{ exchangeTotal = 0; rulesChanged = $changed.Count }
            Add-StepResult -Name $stepName -Status 'WARN' -Detail $detail -Diagnostic $exchDiag
        }
        return
    }
    $comparison = Compare-ExchangeResults -Before $before -After $After
    $whenBefore = 'до загрузки комплекта'
    if (-not $WithKit) { $whenBefore = 'в эталоне (прошлый принятый прогон)' }
    $parts = New-Object System.Collections.Generic.List[string]
    $reportLines = New-Object System.Collections.Generic.List[string]
    $parts.Add(("выгружено объектов {0}, без ошибок {1}" -f $comparison.Total, $comparison.OkAfter))
    if ($null -eq $before) { $parts.Add('итогов «до» нет: сравнивать не с чем, упавшая выгрузка считается новой') }
    if ($comparison.Broken.Count -gt 0) {
        $text = "выгрузка упала, а {0} проходила: {1}" -f $whenBefore, ((@($comparison.Broken | Select-Object -First 3)) -join ' | ')
        $parts.Add($text); $reportLines.Add(('ОШИБКА' + "`t" + $text))
    }
    if ($comparison.NewFailed.Count -gt 0) {
        $text = "выгрузка упала, объекта {0} не было: {1}" -f $whenBefore, ((@($comparison.NewFailed | Select-Object -First 3)) -join ' | ')
        $parts.Add($text); $reportLines.Add(('ОШИБКА' + "`t" + $text))
    }
    if ($comparison.StillBroken.Count -gt 0) {
        $text = "обмен сломан ещё {0}: {1}" -f $whenBefore, ((@($comparison.StillBroken | Select-Object -First 3)) -join ' | ')
        if ($comparison.StillBroken.Count -gt 3) { $text += (" и ещё {0}" -f ($comparison.StillBroken.Count - 3)) }
        $parts.Add($text); $reportLines.Add(('ВНИМАНИЕ' + "`t" + $text))
    }
    if ($comparison.Fixed.Count -gt 0) {
        $text = "выгрузка починилась: {0}" -f ((@($comparison.Fixed | Select-Object -First 3)) -join ' | ')
        $parts.Add($text); $reportLines.Add(('ИНФО' + "`t" + $text))
    }
    if ($comparison.Gone.Count -gt 0) { $parts.Add(("объектов из «до», которые после не выгружались: {0}" -f $comparison.Gone.Count)) }
    if ($changed.Count -gt 0) { $parts.Add(("правила обмена изменены: {0}" -f ((@($changed | Select-Object -First 3)) -join ' | '))) }
    $status = 'OK'
    if ($comparison.StillBroken.Count -gt 0) { $status = 'WARN' }
    if ($comparison.Broken.Count -gt 0 -or $comparison.NewFailed.Count -gt 0) { $status = 'FAIL' }
    $exchReasons = @()
    if ($comparison.Broken.Count -gt 0) { $exchReasons += 'broken' }
    if ($comparison.NewFailed.Count -gt 0) { $exchReasons += 'new_failed' }
    if ($comparison.StillBroken.Count -gt 0) { $exchReasons += 'still_broken' }
    $exchCode = if ($exchReasons.Count -eq 0) { 'passed' } elseif ($exchReasons.Count -eq 1) { $exchReasons[0] } else { 'multiple' }
    $exchItems = @($comparison.BrokenKeys) + @($comparison.NewFailedKeys) + @($comparison.StillBrokenKeys)
    $exchCounts = @{
        exchangeTotal = $comparison.Total; exchangeOk = $comparison.OkAfter
        broken = $comparison.Broken.Count; newFailed = $comparison.NewFailed.Count; stillBroken = $comparison.StillBroken.Count
        fixed = $comparison.Fixed.Count; gone = $comparison.Gone.Count; rulesChanged = $changed.Count
    }
    $exchDiag = New-StepTelemetryDiagnostic -Kind 'exchange' -Code $exchCode -Counts $exchCounts -Items $exchItems
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'exchange-compare.txt'), $reportLines.ToArray(), $Utf8Bom)
    Add-StepResult -Name $stepName -Status $status -Detail ($parts -join '; ') -Log (Join-Path $RunDir 'selfcheck-after.exchange.txt') -Diagnostic $exchDiag
}

#endregion

#region Карта покрытия

# Папки выгрузки расширения -> вид объекта метаданных, как он пишется в полном имени (Документ.Х).
$CoverageTypeNames = @{
    Catalogs = 'Справочник'; Documents = 'Документ'; CommonModules = 'ОбщийМодуль'; DataProcessors = 'Обработка'
    Reports = 'Отчет'; InformationRegisters = 'РегистрСведений'; AccumulationRegisters = 'РегистрНакопления'
    AccountingRegisters = 'РегистрБухгалтерии'; CalculationRegisters = 'РегистрРасчета'; Enums = 'Перечисление'
    CommonForms = 'ОбщаяФорма'; Constants = 'Константа'; ChartsOfCharacteristicTypes = 'ПланВидовХарактеристик'
    ChartsOfAccounts = 'ПланСчетов'; ExchangePlans = 'ПланОбмена'; BusinessProcesses = 'БизнесПроцесс'; Tasks = 'Задача'
    DocumentJournals = 'ЖурналДокументов'; CommonCommands = 'ОбщаяКоманда'; HTTPServices = 'HTTPСервис'; WebServices = 'WebСервис'
}
# Тип источника подписки (DocumentObject.Х) -> вид объекта.
$CoverageSourceTypes = @{
    DocumentObject = 'Документ'; CatalogObject = 'Справочник'; InformationRegisterRecordSet = 'РегистрСведений'
    AccumulationRegisterRecordSet = 'РегистрНакопления'; AccountingRegisterRecordSet = 'РегистрБухгалтерии'
    ChartOfCharacteristicTypesObject = 'ПланВидовХарактеристик'; ExchangePlanObject = 'ПланОбмена'
    BusinessProcessObject = 'БизнесПроцесс'; TaskObject = 'Задача'; DocumentManager = 'Документ'; CatalogManager = 'Справочник'
}
$CoverageObjectRegex = New-Object System.Text.RegularExpressions.Regex('(?<![\wА-Яа-яЁё])(Документ|Справочник|РегистрСведений|РегистрНакопления|РегистрБухгалтерии|ПланВидовХарактеристик|ПланОбмена|БизнесПроцесс|Задача|Обработка|Отчет|ОбщийМодуль)\.[\wА-Яа-яЁё]+')
# Имена коллекций (Документы.Х - так пишет полные имена ядро самопроверки) и английские виды (CommonModule.Х - так
# пишут @Проверяет тестов) -> вид в единственном числе, как в полном имени объекта.
$CoverageKindAliases = @{
    'Документы' = 'Документ'; 'Справочники' = 'Справочник'; 'РегистрыСведений' = 'РегистрСведений'; 'РегистрыНакопления' = 'РегистрНакопления'
    'РегистрыБухгалтерии' = 'РегистрБухгалтерии'; 'РегистрыРасчета' = 'РегистрРасчета'; 'ПланыВидовХарактеристик' = 'ПланВидовХарактеристик'
    'ПланыСчетов' = 'ПланСчетов'; 'ПланыВидовРасчета' = 'ПланВидовРасчета'; 'ПланыОбмена' = 'ПланОбмена'; 'БизнесПроцессы' = 'БизнесПроцесс'
    'Задачи' = 'Задача'; 'Обработки' = 'Обработка'; 'Отчеты' = 'Отчет'; 'Перечисления' = 'Перечисление'; 'Константы' = 'Константа'
    'ЖурналыДокументов' = 'ЖурналДокументов'; 'ОбщиеМодули' = 'ОбщийМодуль'; 'ОбщиеФормы' = 'ОбщаяФорма'
    'CommonModule' = 'ОбщийМодуль'; 'Document' = 'Документ'; 'Catalog' = 'Справочник'; 'InformationRegister' = 'РегистрСведений'
    'AccumulationRegister' = 'РегистрНакопления'; 'AccountingRegister' = 'РегистрБухгалтерии'; 'CalculationRegister' = 'РегистрРасчета'
    'DataProcessor' = 'Обработка'; 'Report' = 'Отчет'; 'ExchangePlan' = 'ПланОбмена'; 'ChartOfCharacteristicTypes' = 'ПланВидовХарактеристик'
    'ChartOfAccounts' = 'ПланСчетов'; 'BusinessProcess' = 'БизнесПроцесс'; 'Task' = 'Задача'; 'Enum' = 'Перечисление'; 'Constant' = 'Константа'
    'CommonForm' = 'ОбщаяФорма'; 'DocumentJournal' = 'ЖурналДокументов'
}
$CoverageKindAliasRegex = New-Object System.Text.RegularExpressions.Regex(('(?<![\wА-Яа-яЁё])(' + ((@($CoverageKindAliases.Keys | Sort-Object -Property Length -Descending) | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\.'))
# Шаги самопроверки, которые пишут в базу (в отменяемой транзакции): после них сработала подписка «на всё».
$CoverageWriteSteps = @('ПерепроведениеДокументов', 'ОперацииСДокументами', 'ОперацииСоСправочниками', 'ОтменаПроведенияДокументов')
# Перехваты правил обмена на загрузку: шаг «Обмены» только выгружает, их он не задевает.
$ExchangeReceiveRegex = New-Object System.Text.RegularExpressions.Regex('_Получение|^ПроизвестиЧтениеДанных$|ПередЗаписьюПолученныхДанных|ПослеЗагрузки|ОткрытьФайлЗагрузки|ЗагрузитьДанные|ВыполнитьЗагрузкуДанных|ЧтениеДанных')

function ConvertTo-CoverageText {
    # Имена коллекций и английские виды в тексте - в единственное число: «Документы.Х», «Document.Х» -> «Документ.Х».
    param([string]$Text)
    return $CoverageKindAliasRegex.Replace($Text, { param($found) $CoverageKindAliases[$found.Groups[1].Value] + '.' })
}

function Get-CoverageHints {
    # «Что проверяется» из явных указаний: в записи самопроверки - «покрывает: Вид.Объект.Метод, ...» (так пакет
    # говорит, что его шаг прогнал, например, загрузку данных), в тесте - @Проверяет. Указание: Object (Вид.Имя) и
    # Method (может быть пустым). Вид - в единственном числе, английские виды и коллекции приводятся.
    param([string[]]$Texts, [string]$Source)
    $hints = New-Object System.Collections.Generic.List[object]
    foreach ($text in @($Texts)) {
        if (-not $text) { continue }
        foreach ($piece in ([string]$text -split '[,;\r\n]')) {
            $clean = (ConvertTo-CoverageText $piece.Trim()).Trim().TrimEnd('.')
            $found = [regex]::Match($clean, '^([\wА-Яа-яЁё]+)\.([\wА-Яа-яЁё]+)(?:\.([\wА-Яа-яЁё]+))?')
            if (-not $found.Success) { continue }
            $hints.Add([pscustomobject]@{ Object = ('{0}.{1}' -f $found.Groups[1].Value, $found.Groups[2].Value); Method = $found.Groups[3].Value; Source = $Source })
        }
    }
    return , $hints.ToArray()
}

function Get-CoverageItems {
    # Что добавило расширение - по его выгрузке в файлы. Элемент: Key (для сравнения прогонов), Kind, Text,
    # Objects (объекты метаданных, через которые его можно задеть), Module (общий модуль: только компиляция).
    # Перехваты методов (&Перед, &После, &Вместо, &ИзменениеИКонтроль) - по тексту модулей; формы - модуль формы;
    # подписки на события и регламентные задания - по описанию; свои (не заимствованные) документы и справочники.
    param([string]$Dir, [string]$Extension)
    $items = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $Dir)) { return , $items.ToArray() }
    $prefixLength = (Resolve-Path -LiteralPath $Dir).ProviderPath.TrimEnd('\', '/').Length + 1
    $annotationRegex = New-Object System.Text.RegularExpressions.Regex('^\s*&(Перед|После|Вместо|ИзменениеИКонтроль)\s*\(\s*"([^"]+)"')
    foreach ($file in @(Get-ChildItem -LiteralPath $Dir -Recurse -File)) {
        $relative = $file.FullName.Substring($prefixLength).Replace('\', '/')
        $parts = $relative.Split('/')
        if ($parts.Count -lt 2 -or -not $CoverageTypeNames.ContainsKey($parts[0])) { continue }
        $typeName = $CoverageTypeNames[$parts[0]]
        $name = $parts[1]
        if ($name.EndsWith('.xml')) { $name = $name.Substring(0, $name.Length - 4) }
        $object = '{0}.{1}' -f $typeName, $name
        $rest = ''
        if ($parts.Count -gt 2) { $rest = ($parts[2..($parts.Count - 1)] -join '/') }

        if ($relative.EndsWith('.bsl')) {
            $part = $rest
            $formName = ''
            if ($rest -eq 'Ext/ObjectModule.bsl') { $part = 'модуль объекта' }
            elseif ($rest -eq 'Ext/ManagerModule.bsl') { $part = 'модуль менеджера' }
            elseif ($rest -eq 'Ext/RecordSetModule.bsl') { $part = 'модуль набора записей' }
            elseif ($rest -eq 'Ext/Module.bsl') { $part = 'модуль' }
            elseif ($rest -match '^Forms/([^/]+)/Ext/Form/Module\.bsl$') { $formName = $Matches[1]; $part = 'форма ' + $formName }
            elseif ($rest -match '^Ext/Form/Module\.bsl$') { $formName = $name; $part = 'форма' }
            $module = ''
            if ($typeName -eq 'ОбщийМодуль') { $module = $name }
            $lines = @([System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8))
            $intercepts = 0
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $found = $annotationRegex.Match($lines[$i])
                if (-not $found.Success) { continue }
                $intercepts++
                $isExchangeRule = (Test-ExchangeRuleMethod -Module $name -Target $found.Groups[2].Value -TypeName $typeName)
                $direction = ''
                if ($isExchangeRule) { $direction = 'send'; if ($ExchangeReceiveRegex.IsMatch($found.Groups[2].Value)) { $direction = 'receive' } }
                $items.Add([pscustomobject]@{
                        Key = ('перехват|{0}|{1}|{2}|{3}' -f $Extension, $object, $part, $found.Groups[2].Value)
                        Kind = 'перехват'; Text = ('{0}, {1}: &{2}("{3}")' -f $object, $part, $found.Groups[1].Value, $found.Groups[2].Value)
                        Objects = @($object); Module = $module; Target = $found.Groups[2].Value
                        ExchangeRule = $isExchangeRule; ExchangeDirection = $direction
                    })
            }
            if ($formName -and $intercepts -eq 0) {
                # Модуль формы без перехватов: свои обработчики событий формы.
                $items.Add([pscustomobject]@{
                        Key = ('форма|{0}|{1}|{2}' -f $Extension, $object, $formName); Kind = 'форма'
                        Text = ('{0}, {1}: свои обработчики' -f $object, $part); Objects = @($object); Module = ''; Target = ''
                    })
            }
            continue
        }
        if ($rest -ne '') { continue }
        # Файл описания объекта (<Вид>/<Имя>.xml).
        $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
        $own = ($text -notmatch '<ObjectBelonging>\s*Adopted\s*</ObjectBelonging>')
        if ($own -and ($parts[0] -eq 'Documents' -or $parts[0] -eq 'Catalogs' -or $parts[0] -like '*Registers' -or $parts[0] -eq 'DataProcessors' -or $parts[0] -eq 'Reports')) {
            $items.Add([pscustomobject]@{
                    Key = ('объект|{0}|{1}' -f $Extension, $object); Kind = 'объект'
                    Text = ('{0}: новый объект расширения' -f $object); Objects = @($object); Module = ''; Target = ''
                })
        }
        elseif ($own -and $parts[0] -eq 'CommonModules') {
            # Свой общий модуль: задет, если его вызвал шаг самопроверки (имя модуля в записи) или тест; иначе - только компиляция.
            $items.Add([pscustomobject]@{
                    Key = ('модуль|{0}|{1}' -f $Extension, $object); Kind = 'модуль'
                    Text = ('{0}: свой общий модуль' -f $object); Objects = @($object); Module = $name; Target = ''
                })
        }
    }
    # Подписки на события и регламентные задания: в выгрузке это EventSubscriptions/<Имя>.xml и ScheduledJobs/<Имя>.xml.
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $Dir 'EventSubscriptions') -Filter '*.xml' -File -ErrorAction SilentlyContinue)) {
        $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
        $sources = New-Object System.Collections.Generic.List[string]
        foreach ($match in [regex]::Matches($text, '<v8:Type>\s*(?:cfg:)?(\w+)(?:\.([\wА-Яа-яЁё]+))?\s*</v8:Type>')) {
            $kind = $match.Groups[1].Value
            if (-not $CoverageSourceTypes.ContainsKey($kind)) { continue }
            # Без имени (DocumentObject) - все объекты этого вида.
            if ($match.Groups[2].Value) { $sources.Add(('{0}.{1}' -f $CoverageSourceTypes[$kind], $match.Groups[2].Value)) }
            else { $sources.Add(('{0}.*' -f $CoverageSourceTypes[$kind])) }
        }
        $handler = [regex]::Match($text, '<Handler>\s*([^<]+?)\s*</Handler>').Groups[1].Value
        $subscription = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        $sourceText = 'источники: все объекты'
        if ($sources.Count -gt 0) { $sourceText = 'источники: ' + (@($sources | Select-Object -First 5) -join ', ') }
        # Обработчик CommonModule.Модуль.Метод - для указаний тестов.
        $handlerObject = ''
        $handlerMethod = ''
        $handlerFound = [regex]::Match((ConvertTo-CoverageText $handler), '^([\wА-Яа-яЁё]+\.[\wА-Яа-яЁё]+)\.([\wА-Яа-яЁё]+)$')
        if ($handlerFound.Success) { $handlerObject = $handlerFound.Groups[1].Value; $handlerMethod = $handlerFound.Groups[2].Value }
        $items.Add([pscustomobject]@{
                Key = ('подписка|{0}|{1}' -f $Extension, $subscription); Kind = 'подписка'
                Text = ('Подписка {0} -> {1}, {2}' -f $subscription, $handler, $sourceText); Objects = $sources.ToArray(); Module = ''; Target = ''
                HandlerObject = $handlerObject; HandlerMethod = $handlerMethod
            })
    }
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $Dir 'ScheduledJobs') -Filter '*.xml' -File -ErrorAction SilentlyContinue)) {
        $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
        $method = [regex]::Match($text, '<MethodName>\s*([^<]+?)\s*</MethodName>').Groups[1].Value
        $job = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        $jobObject = ''
        $jobMethod = ''
        $jobFound = [regex]::Match((ConvertTo-CoverageText $method), '^([\wА-Яа-яЁё]+\.[\wА-Яа-яЁё]+)\.([\wА-Яа-яЁё]+)$')
        if ($jobFound.Success) { $jobObject = $jobFound.Groups[1].Value; $jobMethod = $jobFound.Groups[2].Value }
        $items.Add([pscustomobject]@{
                Key = ('регламентное|{0}|{1}' -f $Extension, $job); Kind = 'регламентное'
                Text = ('Регламентное задание {0} -> {1}: самопроверка регламентные задания не выполняет' -f $job, $method); Objects = @(); Module = ''; Target = ''
                HandlerObject = $jobObject; HandlerMethod = $jobMethod
            })
    }
    return , $items.ToArray()
}

function Measure-Coverage {
    # Чем задета каждая доработка в самопроверке. Уровни: covered - проверяется, compiled - модуль только
    # компилируется, none - ничем не задета. Records - записи самопроверки «[ВИД] ключ :: текст».
    # Чем covered:
    # - объект побывал в задании самопроверки, кроме компиляции (операции, перепроведение, формы...);
    # - общий модуль назван в записи («Модуль.Метод»: шаг его вызвал);
    # - явное указание (Hints): «покрывает: Вид.Объект.Метод» в записи самопроверки или @Проверяет теста;
    # - перехват правил обмена на отправку - шаг «Обмены» что-то выгрузил (ExchangeRan); на загрузку - только указанием:
    #   шаг «Обмены» только выгружает;
    # - подписка «на все объекты» - самопроверка что-то записывала.
    # Полные имена в записях ядро пишет и коллекциями (Документы.Х), и видом (Документ.Х): приводятся к виду.
    param([object[]]$Items, [string[]]$Records, [bool]$ExchangeRan = $false, [object[]]$Hints = @())
    $exercised = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $compiled = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $plain = New-Object System.Text.StringBuilder
    $hintTexts = New-Object System.Collections.Generic.List[string]
    $wrote = $false
    foreach ($raw in $Records) {
        $record = ConvertTo-CoverageText ([string]$raw)
        $parts = [regex]::Match($record, '^\[([^\]]+)\] (.*?) :: (.*)$')
        $kind = $parts.Groups[1].Value
        $key = $parts.Groups[2].Value
        # ПРОПУСК - действие не выполнялось (нет данных, нечего печатать): объекты в нём не проверены, указание
        # «покрывает:» в нём - тоже (#16).
        if ($kind -eq 'ПРОПУСК') { continue }
        $hintFound = [regex]::Match($parts.Groups[3].Value, '(?i)покрывает:\s*(.+)$')
        if ($hintFound.Success) { $hintTexts.Add($hintFound.Groups[1].Value) }
        if ($key -eq 'КомпиляцияМодулей' -or $key.StartsWith('КомпиляцияМодулей/') -or $key.StartsWith('КомпиляцияМодулей|')) {
            # «КомпиляцияМодулей/ОбщийМодуль|Имя», «.../Менеджер|Документ.Имя» (так пишет ядро); прежний вид - «КомпиляцияМодулей|Общий|Имя».
            $pieces = @($key.Substring('КомпиляцияМодулей'.Length).TrimStart('/', '|').Split('|') | Where-Object { $_ })
            if ($pieces.Count -ge 2) {
                $name = $pieces[$pieces.Count - 1]
                [void]$compiled.Add($name)
                if ($pieces[0] -eq 'ОбщийМодуль' -or $pieces[0] -eq 'Общий') { [void]$compiled.Add('ОбщийМодуль.' + $name) }
            }
            foreach ($match in $CoverageObjectRegex.Matches($record)) { [void]$compiled.Add($match.Value) }
            continue
        }
        foreach ($step in $CoverageWriteSteps) { if ($key -eq $step -or $key.StartsWith($step + '/') -or $key.StartsWith($step + '|')) { $wrote = $true } }
        [void]$plain.AppendLine($record)
        foreach ($match in $CoverageObjectRegex.Matches($record)) { [void]$exercised.Add($match.Value) }
    }
    $plainText = $plain.ToString()
    $recordHints = Get-CoverageHints -Texts $hintTexts.ToArray() -Source 'самопроверка'
    $allHints = @(@($Hints) + @($recordHints) | Where-Object { $null -ne $_ })
    $mentioned = @{}
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        $level = 'none'
        $note = ''
        $isExchangeRule = ($null -ne $item.PSObject.Properties['ExchangeRule'] -and [bool]$item.ExchangeRule)
        $direction = ''
        if ($null -ne $item.PSObject.Properties['ExchangeDirection']) { $direction = [string]$item.ExchangeDirection }
        $target = ''
        if ($null -ne $item.PSObject.Properties['Target']) { $target = [string]$item.Target }
        $handlerObject = ''
        $handlerMethod = ''
        if ($null -ne $item.PSObject.Properties['HandlerObject']) { $handlerObject = [string]$item.HandlerObject; $handlerMethod = [string]$item.HandlerMethod }
        foreach ($hint in $allHints) {
            $hit = $false
            foreach ($object in @($item.Objects)) {
                if ([string]$object -ieq $hint.Object -and (-not $hint.Method -or -not $target -or $hint.Method -ieq $target)) { $hit = $true }
            }
            if ($handlerObject -and $hint.Object -ieq $handlerObject -and (-not $hint.Method -or $hint.Method -ieq $handlerMethod)) { $hit = $true }
            if ($hit) { $level = 'covered'; $note = (' (проверяет {0})' -f $hint.Source); break }
        }
        if ($level -eq 'none' -and $isExchangeRule) {
            if ($direction -ne 'receive' -and $ExchangeRan) { $level = 'covered' }
        }
        elseif ($level -eq 'none') {
            foreach ($object in @($item.Objects)) {
                $object = [string]$object
                if ($object.EndsWith('.*')) {
                    $prefix = $object.Substring(0, $object.Length - 1)
                    foreach ($seen in $exercised) { if ($seen.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { $level = 'covered'; break } }
                }
                elseif ($exercised.Contains($object)) { $level = 'covered' }
                if ($level -eq 'covered') { break }
            }
            if ($level -eq 'none' -and $item.Kind -eq 'подписка' -and @($item.Objects).Count -eq 0 -and $wrote) { $level = 'covered'; $note = ' (срабатывает на любой записи)' }
            if ($level -eq 'none' -and $item.Module) {
                $module = [string]$item.Module
                if (-not $mentioned.ContainsKey($module)) {
                    $mentioned[$module] = [regex]::IsMatch($plainText, ('(?<![\wА-Яа-яЁё])' + [regex]::Escape($module) + '\.'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                }
                if ($mentioned[$module]) { $level = 'covered' }
            }
        }
        if ($level -eq 'none' -and $item.Module -and $compiled.Contains([string]$item.Module)) { $level = 'compiled' }
        if ($level -eq 'none') { foreach ($object in @($item.Objects)) { if ($compiled.Contains([string]$object)) { $level = 'compiled'; break } } }
        $result.Add([pscustomobject]@{ Key = $item.Key; Kind = $item.Kind; Text = ($item.Text + $note); Level = $level })
    }
    return , $result.ToArray()
}

function Read-CoverageFile {
    # Карта покрытия из файла «уровень<TAB>ключ<TAB>текст» -> таблица «ключ -> уровень». Файла нет - $null.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $table = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $parts = $line.TrimStart([char]0xFEFF).Split("`t")
        if ($parts.Count -ge 2) { $table[$parts[1]] = $parts[0] }
    }
    return $table
}

function Write-CoverageFile {
    param([object[]]$Items, [string]$Path)
    $lines = @($Items | Sort-Object Key | ForEach-Object { '{0}{1}{2}{1}{3}' -f $_.Level, "`t", $_.Key, $_.Text })
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, $Utf8Bom)
}

function Sync-ExtensionDumpFromSource {
    # ** Хлебников С.Ю. 20261202 Копирует уже загруженную XML-выгрузку комплекта в папку дампа без лишнего вызова конфигуратора.
    param([string]$SourceDir, [string]$TargetDir)
    $srcNorm = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\', '/')
    $dstNorm = [System.IO.Path]::GetFullPath($TargetDir).TrimEnd('\', '/')
    if ($srcNorm -ine $dstNorm) {
        if (Test-Path -LiteralPath $TargetDir) { Remove-Item -LiteralPath $TargetDir -Recurse -Force }
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
        Copy-Item -Path (Join-Path $SourceDir '*') -Destination $TargetDir -Recurse -Force
    }
    $hashMarker = Join-Path $TargetDir 'dump-hash.txt'
    if (Test-Path -LiteralPath $hashMarker) { Remove-Item -LiteralPath $hashMarker -Force -ErrorAction SilentlyContinue }
}

function Get-PartialLoadListFile {
    # ** Хлебников С.Ю. 20261202 Формирует -listFile для частичной загрузки /LoadConfigFromFiles, если изменились только
    # существующие файлы (без добавления/удаления и без правки Configuration.xml). Иначе возвращает $null (полная загрузка).
    param(
        [string]$SourceDir,
        [string]$DumpDir,
        [string]$KnownHash = '',
        [string]$OutListPath,
        [int]$MaxFiles = 50,
        [switch]$SkipHashCheck
    )
    if (-not $partialExtLoad) { return $null }
    if (-not $SourceDir -or -not (Test-Path -LiteralPath (Join-Path $SourceDir 'Configuration.xml'))) { return $null }
    if (-not $DumpDir -or -not (Test-Path -LiteralPath (Join-Path $DumpDir 'Configuration.xml'))) { return $null }
    if (-not $SkipHashCheck) {
        if (-not $KnownHash) { return $null }
        $hashMarker = Join-Path $DumpDir 'dump-hash.txt'
        if (-not (Test-Path -LiteralPath $hashMarker)) { return $null }
        if (([System.IO.File]::ReadAllText($hashMarker)).Trim() -ne $KnownHash) { return $null }
    }
    $srcRoot = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\', '/')
    $dstRoot = [System.IO.Path]::GetFullPath($DumpDir).TrimEnd('\', '/')
    $srcFiles = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $srcRoot -Recurse -File)) {
        $rel = $f.FullName.Substring($srcRoot.Length + 1).Replace('/', '\')
        if ($rel -ieq 'dump-hash.txt' -or $rel -ieq 'ConfigDumpInfo.xml') { continue }
        $srcFiles[$rel.ToLowerInvariant()] = [pscustomobject]@{ Rel = $rel; Full = $f.FullName }
    }
    $dstFiles = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $dstRoot -Recurse -File)) {
        $rel = $f.FullName.Substring($dstRoot.Length + 1).Replace('/', '\')
        if ($rel -ieq 'dump-hash.txt' -or $rel -ieq 'ConfigDumpInfo.xml') { continue }
        $dstFiles[$rel.ToLowerInvariant()] = [pscustomobject]@{ Rel = $rel; Full = $f.FullName }
    }
    if ($srcFiles.Count -eq 0 -or $srcFiles.Count -ne $dstFiles.Count) { return $null }
    $changed = New-Object System.Collections.Generic.List[string]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($key in @($srcFiles.Keys)) {
            if (-not $dstFiles.ContainsKey($key)) { return $null }
            $srcItem = $srcFiles[$key]
            $dstItem = $dstFiles[$key]
            $h1 = [BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($srcItem.Full)))
            $h2 = [BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($dstItem.Full)))
            if ($h1 -ne $h2) {
                if ($key -eq 'configuration.xml') { return $null }
                $changed.Add($srcItem.Rel)
                if ($changed.Count -gt $MaxFiles) { return $null }
            }
        }
    }
    finally { $sha.Dispose() }
    if ($changed.Count -eq 0) { return $null }
    [System.IO.File]::WriteAllLines($OutListPath, [string[]]@($changed.ToArray() | Sort-Object), $Utf8Bom)
    return [pscustomobject]@{ ListFile = $OutListPath; Count = $changed.Count }
}

function Update-ExtensionDumpHashes {
    # ** Хлебников С.Ю. 20261202 Обновляет baseline-дамп и dump-hash.txt после успешной самопроверки «после», чтобы на
    # следующем прогоне XML-загрузка могла использовать частичный /LoadConfigFromFiles -listFile даже при выключенных Coverage/ExchangeRules.
    param([string[]]$Parts)
    if ($null -eq $Parts -or @($Parts).Count -eq 0) { return }
    $hashes = @{}
    foreach ($line in @($Parts)) {
        if ($null -eq $line -or -not ([string]$line).StartsWith('ext=')) { continue }
        $cols = ([string]$line).Substring(4).Split('|')
        if ($cols.Count -ge 4 -and $cols[0] -and $cols[3]) { $hashes[$cols[0]] = $cols[3] }
    }
    if ($hashes.Count -eq 0) { return }
    $dumpRoot = Join-Path $baselineDir 'dump'
    foreach ($kitItem in @($kitItems)) {
        if ($kitItem.Kind -eq 'files' -and $kitItem.Loaded -and $hashes.ContainsKey([string]$kitItem.Name)) {
            $extName = [string]$kitItem.Name
            $dir = Join-Path $dumpRoot $extName
            $alreadySynced = ($null -ne $script:ExtensionDumps -and $null -ne $script:ExtensionDumps.Dirs -and $script:ExtensionDumps.Dirs.Contains($extName))
            if (-not $alreadySynced -and $kitItem.Path -and (Test-Path -LiteralPath (Join-Path $kitItem.Path 'Configuration.xml'))) {
                Sync-ExtensionDumpFromSource -Source $kitItem.Path -Target $dir
                $alreadySynced = $true
            }
            if ($alreadySynced -and (Test-Path -LiteralPath (Join-Path $dir 'Configuration.xml'))) {
                [System.IO.File]::WriteAllText((Join-Path $dir 'dump-hash.txt'), [string]$hashes[$extName], [System.Text.Encoding]::ASCII)
            }
        }
    }
}
# ** Хлебников С.Ю. 20261202 конец

function Remove-OrphanedDumpObjects {
    # ** Хлебников С.Ю. 20261210 Удаление осиротевших файлов удалённых объектов из кеша выгрузки по <ChildObjects> из Configuration.xml.
    param([string]$Dir)
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return }
    $cfgPath = Join-Path $Dir 'Configuration.xml'
    if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) { return }
    $typeFolders = @{
        AccumulationRegister        = 'AccumulationRegisters'
        AccountingRegister          = 'AccountingRegisters'
        BusinessProcess             = 'BusinessProcesses'
        CalculationRegister         = 'CalculationRegisters'
        Catalog                     = 'Catalogs'
        ChartOfAccounts             = 'ChartsOfAccounts'
        ChartOfCalculationTypes     = 'ChartsOfCalculationTypes'
        ChartOfCharacteristicTypes  = 'ChartsOfCharacteristicTypes'
        CommandGroup                = 'CommandGroups'
        CommonAttribute             = 'CommonAttributes'
        CommonCommand               = 'CommonCommands'
        CommonForm                  = 'CommonForms'
        CommonModule                = 'CommonModules'
        CommonPicture               = 'CommonPictures'
        CommonTemplate              = 'CommonTemplates'
        Constant                    = 'Constants'
        DataProcessor               = 'DataProcessors'
        DefinedType                 = 'DefinedTypes'
        Document                    = 'Documents'
        DocumentJournal             = 'DocumentJournals'
        DocumentNumerator           = 'DocumentNumerators'
        Enum                        = 'Enums'
        EventSubscription           = 'EventSubscriptions'
        ExchangePlan                = 'ExchangePlans'
        FilterCriterion             = 'FilterCriteria'
        FunctionalOption            = 'FunctionalOptions'
        FunctionalOptionsParameter  = 'FunctionalOptionsParameters'
        HTTPService                 = 'HTTPServices'
        InformationRegister         = 'InformationRegisters'
        Interface                   = 'Interfaces'
        Language                    = 'Languages'
        Report                      = 'Reports'
        Role                        = 'Roles'
        ScheduledJob                = 'ScheduledJobs'
        Sequence                    = 'Sequences'
        SessionParameter            = 'SessionParameters'
        SettingsStorage             = 'SettingsStorages'
        Style                       = 'Styles'
        StyleItem                   = 'StyleItems'
        Subsystem                   = 'Subsystems'
        Task                        = 'Tasks'
        WebService                  = 'WebServices'
        WSReference                 = 'WSReferences'
        XDTOPackage                 = 'XDTOPackages'
    }
    $expected = @{}
    $childCount = 0
    try {
        [xml]$cfgXml = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8)
        $cfgNode = $null
        if ($null -ne $cfgXml -and $null -ne $cfgXml.PSObject.Properties['MetaDataObject']) {
            $cfgNode = $cfgXml.MetaDataObject.Configuration
        }
        $childObjects = $null
        if ($null -ne $cfgNode -and $null -ne $cfgNode.PSObject.Properties['ChildObjects']) {
            $childObjects = $cfgNode.ChildObjects
        }
        if ($null -ne $childObjects) {
            foreach ($node in @($childObjects.ChildNodes)) {
                if ($node.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
                $folder = $typeFolders[$node.LocalName]
                if (-not $folder) { continue }
                $objName = ([string]$node.InnerText).Trim()
                if (-not $objName) { continue }
                if (-not $expected.ContainsKey($folder)) {
                    $expected[$folder] = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                }
                [void]$expected[$folder].Add($objName)
                $childCount++
            }
        }
    }
    catch {
        return
    }
    if ($childCount -eq 0) { return }

    $knownFolders = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($folder in $typeFolders.Values) { [void]$knownFolders.Add($folder) }

    foreach ($folderDir in @(Get-ChildItem -LiteralPath $Dir -Directory)) {
        if (-not $knownFolders.Contains($folderDir.Name)) { continue }
        $allowed = $null
        if ($expected.ContainsKey($folderDir.Name)) { $allowed = $expected[$folderDir.Name] }
        foreach ($item in @(Get-ChildItem -LiteralPath $folderDir.FullName -Force)) {
            if ($item.PSIsContainer) {
                if ($null -eq $allowed -or -not $allowed.Contains($item.Name)) {
                    Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            elseif ($item.Extension -ieq '.xml') {
                $objName = $item.Name.Substring(0, $item.Name.Length - 4)
                if ($null -eq $allowed -or -not $allowed.Contains($objName)) {
                    Remove-Item -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
        if (@(Get-ChildItem -LiteralPath $folderDir.FullName -Force).Count -eq 0) {
            Remove-Item -LiteralPath $folderDir.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}
# ** Хлебников С.Ю. 20261210 конец

function Invoke-ExtensionDumps {
    # Расширения из Extensions выгружаются в файлы: постоянная папка baseline\<база>\dump, повторно - только изменения
    # (-update). Выгрузку берут карта покрытия и проверка правил обмена. Итог: Dirs - расширение -> папка
    # (только выгрузившиеся), Problems - что не выгрузилось. Расширения, которого в базе нет, просто нет в Dirs.
    $dumpRoot = Join-Path $baselineDir 'dump'
    $dirs = [ordered]@{}
    $problems = New-Object System.Collections.Generic.List[string]
    # ** Хлебников С.Ю. 20261202 Расширение, только что загруженное из XML-файлов комплекта, уже лежит на диске;
    # неизменившиеся расширения с совпавшей хеш-суммой в базе повторно конфигуратором не выгружаем.
    $xmlLoaded = @{}
    foreach ($kitItem in @($kitItems)) {
        if ($kitItem.Kind -eq 'files' -and $kitItem.Loaded -and $kitItem.Path -and (Test-Path -LiteralPath (Join-Path $kitItem.Path 'Configuration.xml'))) {
            $xmlLoaded[[string]$kitItem.Name] = [string]$kitItem.Path
        }
    }
    foreach ($extension in $knownExtensions) {
        $extension = [string]$extension
        $dir = Join-Path $dumpRoot $extension
        $hashMarker = Join-Path $dir 'dump-hash.txt'
        if ($xmlLoaded.ContainsKey($extension)) {
            Sync-ExtensionDumpFromSource -SourceDir $xmlLoaded[$extension] -TargetDir $dir
            Remove-OrphanedDumpObjects -Dir $dir
            Write-RunLog ("Выгрузка {0}: взята из XML комплекта без конфигуратора" -f $extension)
            $dirs[$extension] = $dir
            continue
        }
        $knownHash = ''
        if ($script:KnownExtensionHashes.ContainsKey($extension)) { $knownHash = [string]$script:KnownExtensionHashes[$extension] }
        if ($knownHash -and (Test-Path -LiteralPath (Join-Path $dir 'Configuration.xml')) -and (Test-Path -LiteralPath $hashMarker)) {
            $savedHash = ([System.IO.File]::ReadAllText($hashMarker)).Trim()
            if ($savedHash -eq $knownHash) {
                Remove-OrphanedDumpObjects -Dir $dir
                Write-RunLog ("Выгрузка {0}: хеш-сумма в базе не изменилась, переиспользован прошлый дамп" -f $extension)
                $dirs[$extension] = $dir
                continue
            }
        }
        $hasDump = Test-Path -LiteralPath (Join-Path $dir 'ConfigDumpInfo.xml')
        $command = @('/DumpConfigToFiles', ('"{0}"' -f $dir), '-Extension', $extension)
        if ($hasDump) { $command += '-update' }
        else {
            # ** Хлебников С.Ю. 20261210 Полная выгрузка без -update не удаляет старые файлы исчезнувших объектов.
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $result = Invoke-Designer -Command $command -LogName ("dump_{0}.log" -f $extension) -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} в файлы" -f $extension)
        if ($result.ExitCode -ne 0 -and $hasDump -and -not $result.TimedOut) {
            # Выгрузка с -update бывает недовольна прежней: заново целиком.
            Remove-Item -LiteralPath $dir -Recurse -Force
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $result = Invoke-Designer -Command @('/DumpConfigToFiles', ('"{0}"' -f $dir), '-Extension', $extension) `
                -LogName ("dump_{0}_full.log" -f $extension) -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} в файлы целиком" -f $extension)
        }
        if ($result.ExitCode -ne 0) {
            $logText = (@($result.Lines | Where-Object { $_ }) -join ' ')
            if ($logText -match 'не найден') {
                if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
                continue
            }
            $problems.Add(("{0} не выгрузилось: {1}" -f $extension, $logText))
            continue
        }
        if ($knownHash) {
            try { [System.IO.File]::WriteAllText($hashMarker, $knownHash, (New-Object System.Text.UTF8Encoding($false))) } catch { }
        }
        elseif (Test-Path -LiteralPath $hashMarker) { Remove-Item -LiteralPath $hashMarker -Force -ErrorAction SilentlyContinue }
        Remove-OrphanedDumpObjects -Dir $dir
        $dirs[$extension] = $dir
    }
    return [pscustomobject]@{ Dirs = $dirs; Problems = $problems.ToArray() }
}

function Invoke-CoverageStep {
    # Шаг «Карта покрытия»: из выгрузки расширений (Invoke-ExtensionDumps) - что они добавили, против записей
    # самопроверки - чем это задето. Новое непокрытое (его не было в эталоне карты или там оно было покрыто) - жёлтое.
    # Эталон карты двигается сам, когда нового непокрытого нет, или ключом -AcceptBaseline.
    # Перехваты правил обмена считаются покрытыми шагом «Обмены», только если он что-то выгрузил (ExchangeRan).
    # TestResults - итоги модульных тестов этого прогона (Key, Status): @Проверяет считается только у теста, который
    # зарегистрирован, не выключен и прошёл (OK) в этом прогоне, и ни один его вариант (контекст, параметры) не упал,
    # а модуль загрузился (#16). Тесты не прогонялись - указания тестов не в счёт.
    param([string[]]$Records, [bool]$ExchangeRan = $false, [object[]]$TestResults = $null)
    $stepName = 'Карта покрытия'
    $allItems = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[string]
    if ($null -eq $script:ExtensionDumps) { $script:ExtensionDumps = Invoke-ExtensionDumps }
    foreach ($problem in @($script:ExtensionDumps.Problems)) { $problems.Add($problem) }
    foreach ($extension in @($script:ExtensionDumps.Dirs.Keys)) {
        foreach ($item in (Get-CoverageItems -Dir $script:ExtensionDumps.Dirs[$extension] -Extension $extension)) { $allItems.Add($item) }
    }
    # Модульные тесты: @Проверяет теста, который выполнился в этом прогоне и прошёл, - доработка проверяется.
    $testHints = New-Object System.Collections.Generic.List[object]
    $testsNote = ''
    if (@($unitTestExtensions).Count -gt 0) {
        $passedTests = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        # ** Хлебников С.Ю. 20261120 Тест с упавшим вариантом (другой контекст, другие параметры) и тесты модуля, который
        # не загрузился, покрытие не дают, даже если где-то прошли. Пропущенный вариант (SKIP) - ни за, ни против (#16).
        $failedTests = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $failedModules = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($result in @($TestResults | Where-Object { $null -ne $_ })) {
            $resultKey = ([string]$result.Key -replace '\s*\[.*$', '')
            if ($result.Status -eq 'OK') { [void]$passedTests.Add($resultKey) }
            elseif ($result.Status -eq 'FAIL' -or $result.Status -eq 'ERROR') {
                if ($result.Method) { [void]$failedTests.Add($resultKey) } else { [void]$failedModules.Add([string]$result.Module) }
            }
        }
        # ** Хлебников С.Ю. 20261120 конец
        if ($null -eq $TestResults) { $testsNote = '; модульные тесты в этом прогоне не выполнялись - их @Проверяет не учтены' }
        try {
            $catalogs = Get-UtCatalogs
            foreach ($catalog in $catalogs) {
                foreach ($test in @($catalog.Tests | Where-Object { -not $_.Disabled -and $_.Registered -and $_.Checks -and $passedTests.Contains([string]$_.Key) -and -not $failedTests.Contains([string]$_.Key) -and -not $failedModules.Contains([string]$_.Module) })) {
                    foreach ($hint in (Get-CoverageHints -Texts @([string]$test.Checks) -Source ('тест ' + $test.Key))) { $testHints.Add($hint) }
                }
            }
        }
        catch { Write-RunLog ("Карта покрытия: каталог тестов не прочитан: {0}" -f $_.Exception.Message) }
    }
    $measured = Measure-Coverage -Items $allItems.ToArray() -Records $Records -ExchangeRan $ExchangeRan -Hints $testHints.ToArray()
    $coverageFile = Join-Path $RunDir 'coverage.txt'
    Write-CoverageFile -Items $measured -Path $coverageFile
    $reference = Read-CoverageFile $coverageReferenceFile
    $newUncovered = New-Object System.Collections.Generic.List[object]
    if ($null -ne $reference) {
        foreach ($item in $measured) {
            if ($item.Level -eq 'covered') { continue }
            if (-not $reference.ContainsKey($item.Key) -or $reference[$item.Key] -eq 'covered') { $newUncovered.Add($item) }
        }
    }
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'coverage.new.txt'), [string[]]@($newUncovered | ForEach-Object { '{0}{1}{2}{1}{3}' -f $_.Level, "`t", $_.Key, $_.Text }), $Utf8Bom)

    # Изменён перехват правил обмена на загрузку (R3), а загрузку ничто не проверяло: шаг «Обмены» только выгружает.
    $receiveUnchecked = New-Object System.Collections.Generic.List[string]
    foreach ($change in @($script:ExchangeRulesChanged)) {
        if ([string]$change -notmatch '^(изменён|новый) перехват: ') { continue }
        $changeTarget = [regex]::Match([string]$change, '&[\wА-Яа-яЁё]+\("([^"]+)"\)').Groups[1].Value
        if (-not $changeTarget -or -not $ExchangeReceiveRegex.IsMatch($changeTarget)) { continue }
        $checked = @($measured | Where-Object { $_.Level -eq 'covered' -and $_.Key.StartsWith('перехват|') -and $_.Key.EndsWith('|' + $changeTarget) -and ([string]$change).Contains($_.Key.Split('|')[2]) })
        if ($checked.Count -eq 0) { $receiveUnchecked.Add([string]$change) }
    }

    $covered = @($measured | Where-Object { $_.Level -eq 'covered' }).Count
    $compiledOnly = @($measured | Where-Object { $_.Level -eq 'compiled' }).Count
    $none = @($measured | Where-Object { $_.Level -eq 'none' }).Count
    $detail = "доработок {0}: проверяется {1}, только компиляция {2}, не покрыто {3}" -f $measured.Count, $covered, $compiledOnly, $none
    if ($null -eq $reference) { $detail += '; эталона карты ещё нет, этот прогон станет им' }
    elseif ($newUncovered.Count -eq 0) { $detail += ". Новых пробелов в покрытии по сравнению с эталоном нет" }
    else { $detail += (". Новых пробелов в покрытии по сравнению с эталоном: {0}" -f $newUncovered.Count) }
    if ($newUncovered.Count -gt 0) { $detail += ('. Новое непокрытое: ' + (@($newUncovered | Select-Object -First 3 | ForEach-Object { $_.Text }) -join ' | ')) }
    if ($testHints.Count -gt 0) { $detail += (". В описаниях прошедших тестов указано связей с доработками: {0} (@Проверяет)" -f $testHints.Count) }
    $detail += $testsNote
    if ($receiveUnchecked.Count -gt 0) { $detail += ('. Изменён перехват правил обмена на загрузку, а загрузку ничто не проверяло (шаг «Обмены» только выгружает): ' + (@($receiveUnchecked | Select-Object -First 3) -join ' | ')) }
    $detail += '; карта - coverage.txt'
    if ($problems.Count -gt 0) { $detail += ('. ' + ($problems -join ' | ')) }

    $status = 'OK'
    if ($newUncovered.Count -gt 0 -or $problems.Count -gt 0 -or $receiveUnchecked.Count -gt 0) { $status = 'WARN' }
    if ($status -eq 'OK') { Copy-Item -LiteralPath $coverageFile -Destination $coverageReferenceFile -Force }
    $covReasons = @()
    if ($newUncovered.Count -gt 0) { $covReasons += 'new_uncovered' }
    if ($receiveUnchecked.Count -gt 0) { $covReasons += 'receive_unchecked' }
    if ($problems.Count -gt 0) { $covReasons += 'problems' }
    $covCode = if ($covReasons.Count -eq 0) { 'passed' } elseif ($covReasons.Count -eq 1) { $covReasons[0] } else { 'multiple' }
    $covItems = @($newUncovered | ForEach-Object { [string]$_.Key })
    $covCounts = @{
        total = $measured.Count; covered = $covered; compiledOnly = $compiledOnly; uncovered = $none
        newUncovered = $newUncovered.Count; testHints = $testHints.Count; receiveUnchecked = $receiveUnchecked.Count; problems = $problems.Count
    }
    $covDiag = New-StepTelemetryDiagnostic -Kind 'coverage' -Code $covCode -Counts $covCounts -Items $covItems
    Add-StepResult -Name $stepName -Status $status -Detail $detail -Log $coverageFile -Diagnostic $covDiag
}

#endregion

#region Правила обмена: проверка по выгрузке расширений, без 1С

# Методы правил обмена: конвертация объектов (ПКО), обработка данных (ПОД) и их заполнение в менеджере обмена.
$ExchangeRuleTargetRegex = New-Object System.Text.RegularExpressions.Regex('^(ДобавитьПКО_|ПКО_|ДобавитьПОД_|ПОД_)|^(ЗаполнитьПравилаКонвертацииОбъектов|ЗаполнитьПравилаОбработкиДанных)$')
$BslAnnotationRegex = New-Object System.Text.RegularExpressions.Regex('^\s*&(Перед|После|Вместо|ИзменениеИКонтроль)\s*\(\s*"([^"]+)"')
$BslMethodRegex = New-Object System.Text.RegularExpressions.Regex('^\s*(?:Асинх\s+)?(Процедура|Функция)\s+([\wА-Яа-яЁё]+)\s*\(', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
$BslMethodEndRegex = New-Object System.Text.RegularExpressions.Regex('^\s*(КонецПроцедуры|КонецФункции)\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
$BslMarkRegex = New-Object System.Text.RegularExpressions.Regex('//.*[А-Яа-яЁёA-Za-z]{2,}.*(\b\d{8}\b|\b\d{1,2}\.\d{1,2}\.\d{2,4}\b)|//.*(\b\d{8}\b|\b\d{1,2}\.\d{1,2}\.\d{2,4}\b).*[А-Яа-яЁёA-Za-z]{2,}')

function Test-ExchangeRuleMethod {
    # Перехват относится к правилам обмена: метод ПКО/ПОД или их заполнения, любой перехват в менеджере обмена
    # через универсальный формат и в ОбменДаннымиXDTOСервер.
    param([string]$Module, [string]$Target, [string]$TypeName = 'ОбщийМодуль')
    if ($ExchangeRuleTargetRegex.IsMatch($Target)) { return $true }
    if ($TypeName -eq 'ОбщийМодуль' -and ($Module -like 'МенеджерОбменаЧерезУниверсальныйФормат*' -or $Module -eq 'ОбменДаннымиXDTOСервер')) { return $true }
    return $false
}

function ConvertTo-BslCodeLines {
    # Строки модуля без комментариев: «//» вне строковых литералов и всё после. Литералы остаются, многострочные
    # литералы («|» в начале строки) учитываются.
    param([string[]]$Lines)
    $result = New-Object System.Collections.Generic.List[string]
    $inString = $false
    foreach ($line in $Lines) {
        if ($null -eq $line) { $result.Add(''); continue }
        $builder = New-Object System.Text.StringBuilder
        $index = 0
        $length = $line.Length
        while ($index -lt $length) {
            $char = $line[$index]
            if ($inString) {
                [void]$builder.Append($char)
                if ($char -eq '"') { $inString = $false }
                $index++
                continue
            }
            if ($char -eq '"') { $inString = $true; [void]$builder.Append($char); $index++; continue }
            if ($char -eq '/' -and $index + 1 -lt $length -and $line[$index + 1] -eq '/') { break }
            [void]$builder.Append($char)
            $index++
        }
        $result.Add($builder.ToString())
    }
    return , $result.ToArray()
}

function Get-BslMethods {
    # Методы модуля: имя, перехват (вид и метод), первая и последняя строка (с 1), признак строк в #Удаление.
    param([string[]]$Lines)
    $methods = New-Object System.Collections.Generic.List[object]
    $annotationKind = ''
    $annotationTarget = ''
    $annotationLine = 0
    $current = $null
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if ($null -eq $current) {
            $found = $BslAnnotationRegex.Match($line)
            if ($found.Success) { $annotationKind = $found.Groups[1].Value; $annotationTarget = $found.Groups[2].Value; $annotationLine = $i + 1; continue }
            $declaration = $BslMethodRegex.Match($line)
            if ($declaration.Success) {
                $current = [pscustomobject]@{
                    Name = $declaration.Groups[2].Value; Kind = $annotationKind; Target = $annotationTarget
                    AnnotationLine = $annotationLine; Start = $i + 1; End = $Lines.Count
                }
                $annotationKind = ''; $annotationTarget = ''; $annotationLine = 0
                continue
            }
            $trimmed = $line.Trim()
            # Директивы компиляции и пустые строки между аннотацией и объявлением аннотацию не сбрасывают.
            if ($trimmed -ne '' -and -not $trimmed.StartsWith('&') -and -not $trimmed.StartsWith('//')) { $annotationKind = ''; $annotationTarget = ''; $annotationLine = 0 }
            continue
        }
        if ($BslMethodEndRegex.IsMatch($line)) { $current.End = $i + 1; $methods.Add($current); $current = $null }
    }
    if ($null -ne $current) { $methods.Add($current) }
    return , $methods.ToArray()
}

function Get-BslDeletedLines {
    # Номера строк (с 1) внутри #Удаление ... #КонецУдаления: этого кода в перехвате нет.
    param([string[]]$Lines)
    $deleted = New-Object 'System.Collections.Generic.HashSet[int]'
    $inDeletion = $false
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $trimmed = ([string]$Lines[$i]).Trim()
        if ($trimmed -match '^#Удаление\b') { $inDeletion = $true; [void]$deleted.Add($i + 1); continue }
        if ($trimmed -match '^#КонецУдаления\b') { $inDeletion = $false; [void]$deleted.Add($i + 1); continue }
        if ($inDeletion) { [void]$deleted.Add($i + 1) }
    }
    return , $deleted
}

function Get-BslInsertedLines {
    # Номера строк (с 1) внутри #Вставка ... #КонецВставки.
    param([string[]]$Lines)
    $inserted = New-Object 'System.Collections.Generic.HashSet[int]'
    $inInsertion = $false
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $trimmed = ([string]$Lines[$i]).Trim()
        if ($trimmed -match '^#Вставка\b') { $inInsertion = $true; continue }
        if ($trimmed -match '^#КонецВставки\b') { $inInsertion = $false; continue }
        if ($inInsertion) { [void]$inserted.Add($i + 1) }
    }
    return , $inserted
}

function Get-BslCalls {
    # Вызовы метода (ДобавитьПКС и т.п.) в строках кода без комментариев: строка вызова и аргументы верхнего
    # уровня как текст. FromLine, ToLine - диапазон строк (с 1).
    param([string[]]$CodeLines, [string]$MethodName, [int]$FromLine, [int]$ToLine)
    $calls = New-Object System.Collections.Generic.List[object]
    $callRegex = New-Object System.Text.RegularExpressions.Regex(('(?<![\wА-Яа-яЁё.])' + [regex]::Escape($MethodName) + '\s*\('))
    $lineStarts = New-Object System.Collections.Generic.List[int]
    $builder = New-Object System.Text.StringBuilder
    for ($i = $FromLine; $i -le $ToLine -and $i -le $CodeLines.Count; $i++) {
        $lineStarts.Add($builder.Length)
        [void]$builder.Append($CodeLines[$i - 1]).Append("`n")
    }
    $text = $builder.ToString()
    foreach ($match in $callRegex.Matches($text)) {
        $position = $match.Index + $match.Length
        $depth = 1
        $inString = $false
        $arguments = New-Object System.Collections.Generic.List[string]
        $argument = New-Object System.Text.StringBuilder
        while ($position -lt $text.Length -and $depth -gt 0) {
            $char = $text[$position]
            if ($inString) {
                if ($char -eq '"') { $inString = $false }
                [void]$argument.Append($char)
            }
            elseif ($char -eq '"') { $inString = $true; [void]$argument.Append($char) }
            elseif ($char -eq '(') { $depth++; [void]$argument.Append($char) }
            elseif ($char -eq ')') {
                $depth--
                if ($depth -gt 0) { [void]$argument.Append($char) }
            }
            elseif ($char -eq ',' -and $depth -eq 1) { $arguments.Add($argument.ToString()); $argument = New-Object System.Text.StringBuilder }
            elseif ($char -eq "`n") { [void]$argument.Append(' ') }
            else { [void]$argument.Append($char) }
            $position++
        }
        $arguments.Add($argument.ToString())
        # Строка вызова: последняя начавшаяся до позиции совпадения.
        $lineIndex = 0
        for ($k = 0; $k -lt $lineStarts.Count; $k++) { if ($lineStarts[$k] -le $match.Index) { $lineIndex = $k } else { break } }
        $calls.Add([pscustomobject]@{ Line = $FromLine + $lineIndex; Arguments = @($arguments | ForEach-Object { $_.Trim() }) })
    }
    return , $calls.ToArray()
}

function Get-BslLiteral {
    # Текст аргумента -> значение строкового литерала; не литерал - $null.
    param([string]$Argument)
    $value = $Argument.Trim()
    if ($value -match '^"((?:[^"]|"")*)"$') { return $Matches[1].Replace('""', '"') }
    return $null
}

function Get-ExchangeRuleModules {
    # Модули выгрузок расширений, которые нужно разобрать: где есть перехваты или ДобавитьПКС/ДобавитьПКТЧ.
    # Заодно все перехваты всех модулей (для исключений R1: есть ли перехват, который гарантирует ключ).
    param($Dumps)
    $modules = New-Object System.Collections.Generic.List[object]
    $intercepts = New-Object System.Collections.Generic.List[object]
    foreach ($extension in @($Dumps.Dirs.Keys)) {
        $dir = [string]$Dumps.Dirs[$extension]
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $prefixLength = (Resolve-Path -LiteralPath $dir).ProviderPath.TrimEnd('\', '/').Length + 1
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.bsl')) {
            $relative = $file.FullName.Substring($prefixLength).Replace('\', '/')
            $parts = $relative.Split('/')
            if ($parts.Count -lt 2 -or -not $CoverageTypeNames.ContainsKey($parts[0])) { continue }
            $typeName = $CoverageTypeNames[$parts[0]]
            $name = $parts[1]
            $lines = @([System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8))
            $hasInterest = $false
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $found = $BslAnnotationRegex.Match($lines[$i])
                if ($found.Success) {
                    $intercepts.Add([pscustomobject]@{ Extension = $extension; Object = ('{0}.{1}' -f $typeName, $name); Target = $found.Groups[2].Value })
                    if (Test-ExchangeRuleMethod -Module $name -Target $found.Groups[2].Value -TypeName $typeName) { $hasInterest = $true }
                }
                elseif (-not $hasInterest -and ($lines[$i].Contains('ДобавитьПКС') -or $lines[$i].Contains('ДобавитьПКТЧ') -or $lines[$i].Contains('ПриОтправкеДанных'))) { $hasInterest = $true }
            }
            $isContractor = (@($contractorExtensions | Where-Object { [string]$_ -eq $extension }).Count -gt 0)
            if (-not $hasInterest -and -not $isContractor) { continue }
            $modules.Add([pscustomobject]@{
                    Extension = $extension; TypeName = $typeName; Name = $name; Object = ('{0}.{1}' -f $typeName, $name)
                    Part = $relative; Lines = $lines; Interest = $hasInterest; Contractor = $isContractor
                })
        }
    }
    return [pscustomobject]@{ Modules = $modules.ToArray(); Intercepts = $intercepts.ToArray() }
}

function Get-ExchangeRuleFindings {
    # Правила R1-R4 по выгрузкам расширений. Замечание: Rule, Level (ОШИБКА, ВНИМАНИЕ, ИНФО), Key (без номеров
    # строк - для эталона), Text. State - перехваты правил обмена: ключ -> хеш тела и текст (для R3).
    param($Dumps, [object[]]$Exceptions)
    $parsed = Get-ExchangeRuleModules $Dumps
    $findings = New-Object System.Collections.Generic.List[object]
    $state = [ordered]@{}
    $handlers = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $structureRegex = New-Object System.Text.RegularExpressions.Regex('ОбъектДанных\s*=\s*Неопределено(?![\wА-Яа-яЁё])')
    $byNameRegex = New-Object System.Text.RegularExpressions.Regex('ИзСтруктуры|Из_Структуры')
    $ruleNameRegex = New-Object System.Text.RegularExpressions.Regex('ИмяПКО\s*=\s*"([^"]+)"')
    $handlerRegex = New-Object System.Text.RegularExpressions.Regex('ПриОтправкеДанных\s*=\s*"([^"]+)"')
    # Начало участка правила в методе заполнения: правило добавляют в таблицу правил или находят в ней.
    $segmentStartRegex = New-Object System.Text.RegularExpressions.Regex('Правила[\wА-Яа-яЁё]*\s*\.\s*(Добавить|Найти)\s*\(', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    # Имя правила участка: ИмяПКО = "..." или Найти("...", ...).
    $segmentRuleRegex = New-Object System.Text.RegularExpressions.Regex('(?:ИмяПКО\s*=\s*|Найти\s*\(\s*)"([^"]+)"')
    # Источник - объект метаданных: у такого правила структуры нет.
    $objectSourceRegex = New-Object System.Text.RegularExpressions.Regex('ОбъектДанных\s*=\s*Метаданные')

    foreach ($module in $parsed.Modules) {
        if (-not $module.Interest) { continue }
        $code = ConvertTo-BslCodeLines $module.Lines
        $deleted = Get-BslDeletedLines $module.Lines
        foreach ($method in (Get-BslMethods $module.Lines)) {
            # Свои функции правил (ДобавитьПКО_... без перехвата) тоже разбираются: правило со структурой может быть
            # и новым, но признак структуры у них - только ОбъектДанных = Неопределено.
            $ownRule = (-not $method.Target -and $method.Name -match 'ДобавитьПКО_')
            if (-not $method.Target -and -not $ownRule) { continue }
            if ($method.Target -and -not (Test-ExchangeRuleMethod -Module $module.Name -Target $method.Target -TypeName $module.TypeName)) { continue }
            $place = '{0}, {1}, {2}' -f $module.Extension, $module.Object, $method.Name
            if ($method.Target) {
                $place = '{0}, {1}, {2} (&{3}("{4}"))' -f $module.Extension, $module.Object, $method.Name, $method.Kind, $method.Target
                # R3: состояние перехвата - хеш тела.
                $bodyLines = @($module.Lines[($method.AnnotationLine - 1)..($method.End - 1)] | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' })
                $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($bodyLines -join "`n")))
                $state[('{0}|{1}|{2}|{3}' -f $module.Extension, $module.Object, $method.Kind, $method.Target)] = [pscustomobject]@{
                    Hash = ([System.BitConverter]::ToString($hashBytes).Replace('-', '')); Text = $place
                }
            }
            if ($method.Kind -eq 'Перед') { continue }

            $liveText = (@($method.Start..$method.End | Where-Object { -not $deleted.Contains($_) } | ForEach-Object { $code[$_ - 1] })) -join "`n"
            $isStructureMethod = $structureRegex.IsMatch($liveText) -or ($method.Target -and $byNameRegex.IsMatch($method.Target))
            if ($isStructureMethod) { foreach ($handlerMatch in $handlerRegex.Matches($liveText)) { [void]$handlers.Add($handlerMatch.Groups[1].Value) } }

            # Участки правил: метод одного правила (ДобавитьПКО_..., ИзменениеИКонтроль) - одним участком; в остальных
            # (заполнение правил и т.п.) участок начинается там, где правило добавляют или находят в таблице правил.
            $segments = New-Object System.Collections.Generic.List[object]
            $singleRule = ($ownRule -or $method.Kind -eq 'ИзменениеИКонтроль' -or $method.Target.StartsWith('ДобавитьПКО_'))
            if ($singleRule) {
                $ruleName = ''
                $ruleMatch = $ruleNameRegex.Match($liveText)
                if ($ruleMatch.Success) { $ruleName = $ruleMatch.Groups[1].Value }
                elseif ($method.Target.StartsWith('ДобавитьПКО_')) { $ruleName = $method.Target.Substring(12) }
                elseif ($ownRule) { $ruleName = $method.Name }
                $isStructure = $structureRegex.IsMatch($liveText)
                $byName = $false
                if (-not $isStructure -and $method.Kind -ne 'ИзменениеИКонтроль' -and $method.Target -and $byNameRegex.IsMatch($method.Target)) { $isStructure = $true; $byName = $true }
                $segments.Add([pscustomobject]@{ From = $method.Start; To = $method.End; Rule = $ruleName; Structure = $isStructure; ByName = $byName })
            }
            else {
                $starts = New-Object System.Collections.Generic.List[int]
                for ($n = $method.Start; $n -le $method.End; $n++) {
                    if ($deleted.Contains($n)) { continue }
                    if ($segmentStartRegex.IsMatch($code[$n - 1])) { $starts.Add($n) }
                }
                for ($s = 0; $s -lt $starts.Count; $s++) {
                    $from = $starts[$s]
                    $to = $method.End
                    if ($s + 1 -lt $starts.Count) { $to = $starts[$s + 1] - 1 }
                    $segmentText = (@($from..$to | Where-Object { -not $deleted.Contains($_) } | ForEach-Object { $code[$_ - 1] })) -join "`n"
                    $isStructure = $structureRegex.IsMatch($segmentText)
                    $byName = $false
                    $ruleName = ''
                    $named = $segmentRuleRegex.Match($segmentText)
                    if ($named.Success) { $ruleName = $named.Groups[1].Value }
                    if (-not $isStructure -and $named.Success -and $byNameRegex.IsMatch($ruleName) -and -not $objectSourceRegex.IsMatch($segmentText)) { $isStructure = $true; $byName = $true }
                    $segments.Add([pscustomobject]@{ From = $from; To = $to; Rule = $ruleName; Structure = $isStructure; ByName = $byName })
                }
            }

            foreach ($segment in $segments) {
            if (-not $segment.Structure) { continue }
            $ruleName = $segment.Rule
            $byName = $segment.ByName
            foreach ($callName in @('ДобавитьПКС', 'ДобавитьПКТЧ')) {
                foreach ($call in (Get-BslCalls -CodeLines $code -MethodName $callName -FromLine $segment.From -ToLine $segment.To)) {
                    if ($deleted.Contains($call.Line)) { continue }
                    if ($call.Arguments.Count -lt 2) { continue }
                    $second = [string]$call.Arguments[1]
                    $formatProperty = ''
                    if ($call.Arguments.Count -ge 3) {
                        $formatLiteral = Get-BslLiteral ([string]$call.Arguments[2])
                        if ($null -ne $formatLiteral) { $formatProperty = $formatLiteral } else { $formatProperty = [string]$call.Arguments[2] }
                    }
                    $literal = Get-BslLiteral $second
                    if ($second -eq '' -or ($null -ne $literal -and $literal -eq '')) { continue }
                    $how = ''
                    if ($byName) { $how = ' Правило со структурой определено по имени.' }
                    $why = ('{0} собирает источник структурой, ВыгрузитьСвойство прочитает ДанныеИБ[свойство] и упадёт, если в структуре нет такого ключа; в типовой так не делает ни одно правило со структурой. Исправить: пустое свойство конфигурации, значение - ключом структуры с именем свойства формата.' -f ('правило ' + $ruleName))
                    if ($null -eq $literal) {
                        $findings.Add([pscustomobject]@{
                                Rule = 'R1'; Level = 'ВНИМАНИЕ'
                                Key = ('R1|{0}|{1}|{2}|{3}|{4}' -f $module.Extension, $module.Object, $method.Name, $callName, $second)
                                Text = ('R1 {0}, строка {1}: {2} со свойством конфигурации из выражения «{3}» (формат «{4}»): проверь, что оно пустое. {5}{6}' -f $place, $call.Line, $callName, $second, $formatProperty, $why, $how)
                            })
                        continue
                    }
                    $text = ('R1 {0}, строка {1}: {2} задаёт свойство конфигурации «{3}» (свойство формата «{4}»), а {5}{6}' -f $place, $call.Line, $callName, $literal, $formatProperty, $why, $how)
                    $level = 'ОШИБКА'
                    foreach ($exception in $Exceptions) {
                        $exRule = [string](Get-Setting $exception 'Rule' '')
                        $exProperty = [string](Get-Setting $exception 'Property' '')
                        if ($exRule -ne $ruleName -or $exProperty -ne $literal) { continue }
                        # Перехватов-гарантий может быть несколько (структуру собирают разные функции): нужны все.
                        $guardExtension = [string](Get-Setting $exception 'GuardExtension' '')
                        $guardMethods = @(Get-Setting $exception 'GuardMethod' @() | Where-Object { $_ } | ForEach-Object { [string]$_ })
                        $reason = [string](Get-Setting $exception 'Reason' '')
                        $missing = @($guardMethods | Where-Object { $method0 = $_; @($parsed.Intercepts | Where-Object { $_.Extension -eq $guardExtension -and $_.Target -eq $method0 }).Count -eq 0 })
                        if ($guardMethods.Count -gt 0 -and $missing.Count -eq 0) {
                            $level = 'ИНФО'
                            $text = ('R1 {0}, строка {1}: {2} «{3}» снято исключением: {4}. Ключ в структуре гарантирует перехват {5} / {6}.' -f $place, $call.Line, $callName, $literal, $reason, $guardExtension, ($guardMethods -join ', '))
                        }
                        else {
                            $text += (' Исключение площадки для этого правила есть, но перехвата {0} / {1} в выгрузке нет: оно не действует.' -f $guardExtension, $(if ($guardMethods.Count -eq 0) { '(в исключении не указан GuardMethod)' } else { $missing -join ', ' }))
                        }
                    }
                    $findings.Add([pscustomobject]@{
                            Rule = 'R1'; Level = $level
                            Key = ('R1|{0}|{1}|{2}|{3}|{4}' -f $module.Extension, $module.Object, $method.Name, $callName, $literal)
                            Text = $text
                        })
                }
            }
            }
        }
    }

    # R2: обработчики ПриОтправкеДанных правил со структурой обращаются к ДанныеИБ без Свойство().
    $fieldRegex = New-Object System.Text.RegularExpressions.Regex('ДанныеИБ\s*(\.\s*([\wА-Яа-яЁё]+)|\[)')
    foreach ($module in $parsed.Modules) {
        if (-not $module.Interest) { continue }
        $code = $null
        foreach ($method in (Get-BslMethods $module.Lines)) {
            $handlerName = $method.Name
            if ($method.Target) { $handlerName = $method.Target }
            $isHandler = $handlers.Contains($handlerName) -or ($handlerName -match '(ИзСтруктуры|Из_Структуры).*ПриОтправкеДанных$')
            if (-not $isHandler) { continue }
            if ($null -eq $code) { $code = ConvertTo-BslCodeLines $module.Lines }
            $inserted = $null
            if ($method.Kind -eq 'ИзменениеИКонтроль') { $inserted = Get-BslInsertedLines $module.Lines }
            $deleted = Get-BslDeletedLines $module.Lines
            $fields = New-Object System.Collections.Generic.List[string]
            $safe = $false
            for ($n = $method.Start; $n -le $method.End; $n++) {
                if ($deleted.Contains($n)) { continue }
                if ($null -ne $inserted -and -not $inserted.Contains($n)) { continue }
                $lineCode = $code[$n - 1]
                if ($lineCode -match 'ДанныеИБ\s*\.\s*Свойство\s*\(') { $safe = $true }
                foreach ($fieldMatch in $fieldRegex.Matches($lineCode)) {
                    $field = $fieldMatch.Groups[2].Value
                    if ($field -eq 'Свойство') { continue }
                    if (-not $field) { $field = '[...]' }
                    $fields.Add(('{0} (строка {1})' -f $field, $n))
                }
            }
            if ($fields.Count -eq 0 -or $safe) { continue }
            $place = '{0}, {1}, {2}' -f $module.Extension, $module.Object, $method.Name
            if ($method.Target) { $place += (' (&{0}("{1}"))' -f $method.Kind, $method.Target) }
            $findings.Add([pscustomobject]@{
                    Rule = 'R2'; Level = 'ВНИМАНИЕ'
                    Key = ('R2|{0}|{1}|{2}' -f $module.Extension, $module.Object, $method.Name)
                    Text = ('R2 {0}: обработчик ПриОтправкеДанных правила со структурой обращается к ДанныеИБ без Свойство(): {1}. В структуре такого ключа может не быть. Эвристика, не блокирует.' -f $place, ((@($fields | Select-Object -First 5)) -join ', '))
                })
        }
    }

    # R4: в расширениях подрядчиков #Вставка, #Удаление и перехваты без пометки автора с датой рядом.
    foreach ($module in $parsed.Modules) {
        if (-not $module.Contractor) { continue }
        $methods = Get-BslMethods $module.Lines
        $counter = @{}
        for ($i = 0; $i -lt $module.Lines.Count; $i++) {
            $line = [string]$module.Lines[$i]
            $kind = ''
            if ($line -match '^\s*#(Вставка|Удаление)\b') { $kind = '#' + $Matches[1] }
            elseif ($BslAnnotationRegex.IsMatch($line)) { $kind = 'перехват' }
            if (-not $kind) { continue }
            $marked = $false
            for ($k = [Math]::Max(0, $i - 3); $k -le [Math]::Min($module.Lines.Count - 1, $i + 1); $k++) {
                if ($BslMarkRegex.IsMatch([string]$module.Lines[$k])) { $marked = $true; break }
            }
            if ($marked) { continue }
            $methodName = '(вне метода)'
            foreach ($method in $methods) {
                if (($i + 1) -ge $method.Start -and ($i + 1) -le $method.End) { $methodName = $method.Name; break }
                if ($kind -eq 'перехват' -and $method.AnnotationLine -eq ($i + 1)) { $methodName = $method.Name; break }
            }
            $counterKey = '{0}|{1}' -f $methodName, $kind
            if (-not $counter.ContainsKey($counterKey)) { $counter[$counterKey] = 0 }
            $counter[$counterKey]++
            $findings.Add([pscustomobject]@{
                    Rule = 'R4'; Level = 'ИНФО'
                    Key = ('R4|{0}|{1}|{2}|{3}|{4}' -f $module.Extension, $module.Object, $methodName, $kind, $counter[$counterKey])
                    Text = ('R4 {0}, {1}, {2}, строка {3}: {4} без пометки автора с датой рядом (регламент: «// ** Фамилия И.О. ГГГГММДД что и зачем»).' -f $module.Extension, $module.Object, $methodName, ($i + 1), $kind)
                })
        }
    }
    $sha.Dispose()
    return [pscustomobject]@{ Findings = $findings.ToArray(); State = $state; Modules = $parsed.Modules.Count }
}

function Read-ExchangeRuleState {
    # Эталон перехватов правил обмена: «ключ<TAB>хеш<TAB>текст» -> таблица. Файла нет - $null.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $table = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $parts = $line.TrimStart([char]0xFEFF).Split("`t")
        if ($parts.Count -ge 2) { $table[$parts[0]] = $parts[1] }
    }
    return $table
}

function Invoke-ExchangeRulesStep {
    # Шаг «Правила обмена»: R1 (ОШИБКА, эталоном не снимается; снимает только исключение площадки с живым
    # перехватом-гарантией), R2 и R1 по выражению (ВНИМАНИЕ: жёлтое только новое против эталона), R3 (без цвета:
    # что изменилось в перехватах правил обмена против эталона - в отчёт и в шаг «Обмены: до и после»),
    # R4 (ИНФО: справочно в exchange-rules.txt, статус шага и вердикт не меняет).
    param($Dumps)
    $stepName = 'Правила обмена'
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    if ($null -eq $Dumps -or @($Dumps.Dirs.Keys).Count -eq 0) {
        $detail = 'выгрузки расширений нет, проверять нечего'
        if ($null -ne $Dumps -and @($Dumps.Problems).Count -gt 0) { $detail += ('. ' + (@($Dumps.Problems) -join ' | ')) }
        $erEmptyDiag = New-StepTelemetryDiagnostic -Kind 'exchange_rules' -Code 'no_dumps' -Counts @{ problems = $(if ($null -ne $Dumps) { @($Dumps.Problems).Count } else { 0 }) }
        Add-StepResult -Name $stepName -Status 'WARN' -Detail $detail -Diagnostic $erEmptyDiag
        return
    }
    $result = Get-ExchangeRuleFindings -Dumps $Dumps -Exceptions $exchangeRuleExceptions

    # R3: перехваты правил обмена против эталона.
    $reference = Read-ExchangeRuleState $exchangeRulesStateFile
    $changes = New-Object System.Collections.Generic.List[string]
    if ($null -ne $reference) {
        foreach ($key in @($result.State.Keys)) {
            if (-not $reference.ContainsKey($key)) { $changes.Add(('новый перехват: ' + $result.State[$key].Text)) }
            elseif ($reference[$key] -ne $result.State[$key].Hash) { $changes.Add(('изменён перехват: ' + $result.State[$key].Text)) }
        }
        foreach ($key in @($reference.Keys)) { if (-not $result.State.Contains($key)) { $changes.Add(('перехвата больше нет: ' + $key)) } }
    }
    $script:ExchangeRulesChanged = $changes.ToArray()
    $stateFile = Join-Path $RunDir 'exchange-rules.state.txt'
    [System.IO.File]::WriteAllLines($stateFile, [string[]]@($result.State.Keys | Sort-Object | ForEach-Object { '{0}{1}{2}{1}{3}' -f $_, "`t", $result.State[$_].Hash, $result.State[$_].Text }), $Utf8Bom)
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'exchange-rules.changes.txt'), $changes.ToArray(), $Utf8Bom)

    # Замечания: все - в exchange-rules.txt, ключи предупреждений - в exchange-rules.findings.txt (эталон R2 и R1 по выражению).
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $hasFindingsReference = Test-Path -LiteralPath $exchangeRulesFindingsFile
    if ($hasFindingsReference) { foreach ($line in [System.IO.File]::ReadAllLines($exchangeRulesFindingsFile, [System.Text.Encoding]::UTF8)) { [void]$known.Add($line.TrimStart([char]0xFEFF)) } }
    $errors = @($result.Findings | Where-Object { $_.Level -eq 'ОШИБКА' })
    $warnings = @($result.Findings | Where-Object { $_.Level -eq 'ВНИМАНИЕ' })
    $r1Excluded = @($result.Findings | Where-Object { $_.Rule -eq 'R1' -and $_.Level -eq 'ИНФО' })
    $r4Infos = @($result.Findings | Where-Object { $_.Rule -eq 'R4' })
    $newWarnings = @($warnings | Where-Object { -not $known.Contains($_.Key) })
    $logFile = Join-Path $RunDir 'exchange-rules.txt'
    [System.IO.File]::WriteAllLines($logFile, [string[]]@($result.Findings | ForEach-Object { '[{0}] {1}' -f $_.Level, $_.Text }), $Utf8Bom)
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'exchange-rules.findings.txt'), [string[]]@($warnings | ForEach-Object { $_.Key } | Sort-Object -Unique), $Utf8Bom)
    $newFile = Join-Path $RunDir 'exchange-rules.new.txt'
    [System.IO.File]::WriteAllLines($newFile, [string[]]@((@($errors) + @($newWarnings)) | ForEach-Object { '[{0}] {1}' -f $_.Level, $_.Text }), $Utf8Bom)

    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add(("перехватов правил обмена {0}, модулей разобрано {1}" -f $result.State.Count, $result.Modules))
    $parts.Add(("R1: ошибок {0}, снято исключением {1}" -f $errors.Count, $r1Excluded.Count))
    $parts.Add(("R2 и R1 по выражению: замечаний {0}, новых {1}" -f $warnings.Count, $newWarnings.Count))
    if ($null -eq $reference) { $parts.Add('эталона перехватов ещё нет, этот прогон станет им') }
    else { $parts.Add(("R3: изменений в перехватах правил обмена {0}" -f $changes.Count)) }
    if (@($contractorExtensions).Count -eq 0) { $parts.Add('R4 не проверялось: ContractorExtensions пустой') }
    elseif ($r4Infos.Count -gt 0) { $parts.Add(("R4 (справка): записей {0}" -f $r4Infos.Count)) }
    if (@($Dumps.Problems).Count -gt 0) { $parts.Add((@($Dumps.Problems) -join ' | ')) }
    $sample = @((@($errors) + @($newWarnings)) | Select-Object -First 2 | ForEach-Object { if ($_.Text.Length -gt 260) { $_.Text.Substring(0, 260) + '...' } else { $_.Text } })
    $detail = ($parts -join '; ') + '; всё - в exchange-rules.txt'
    if ($sample.Count -gt 0) { $detail += ('. Начало: ' + ($sample -join ' | ')) }

    $status = 'OK'
    if ($newWarnings.Count -gt 0 -or @($Dumps.Problems).Count -gt 0) { $status = 'WARN' }
    if ($errors.Count -gt 0) { $status = 'FAIL' }
    # Эталон перехватов и замечаний двигается сам, только когда шаг зелёный.
    if ($status -eq 'OK') {
        if (-not (Test-Path -LiteralPath $baselineDir)) { New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null }
        Copy-Item -LiteralPath $stateFile -Destination $exchangeRulesStateFile -Force
        Copy-Item -LiteralPath (Join-Path $RunDir 'exchange-rules.findings.txt') -Destination $exchangeRulesFindingsFile -Force
    }
    $watch.Stop()
    $erReasons = @()
    if ($errors.Count -gt 0) { $erReasons += 'r1_errors' }
    if ($newWarnings.Count -gt 0) { $erReasons += 'new_warnings' }
    if (@($Dumps.Problems).Count -gt 0) { $erReasons += 'problems' }
    $erCode = if ($erReasons.Count -eq 0) { 'passed' } elseif ($erReasons.Count -eq 1) { $erReasons[0] } else { 'multiple' }
    $erItems = @((@($errors) + @($newWarnings)) | ForEach-Object { [string]$_.Key })
    $erCounts = @{
        hooks = $result.State.Count; modules = $result.Modules
        r1Errors = $errors.Count; r1Excluded = $r1Excluded.Count
        r2Warnings = $warnings.Count; r2NewWarnings = $newWarnings.Count
        r3Changes = $changes.Count; r4Info = $r4Infos.Count; problems = @($Dumps.Problems).Count
    }
    $erDiag = New-StepTelemetryDiagnostic -Kind 'exchange_rules' -Code $erCode -Counts $erCounts -Items $erItems
    Add-StepResult -Name $stepName -Status $status -Detail $detail -Log $logFile -Seconds ([int]$watch.Elapsed.TotalSeconds) -Diagnostic $erDiag
}

#endregion

#region Время ключевых операций

function Read-MetricsHistory {
    # История замеров базы: stats\metrics.csv, строки «время<TAB>база<TAB>прогон<TAB>метка<TAB>ключ<TAB>мс».
    # Возвращает таблицу «ключ -> список мс» по порядку записи.
    param([string]$Path, [string]$Base)
    $table = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $table }
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $parts = $line.TrimStart([char]0xFEFF).Split("`t")
        if ($parts.Count -lt 6 -or $parts[1] -ne $Base) { continue }
        $ms = 0
        if (-not [int]::TryParse($parts[5], [ref]$ms)) { continue }
        if (-not $table.ContainsKey($parts[4])) { $table[$parts[4]] = New-Object System.Collections.Generic.List[int] }
        $table[$parts[4]].Add($ms)
    }
    return $table
}

function Add-MetricsHistory {
    param([string]$Path, [string]$Base, [string]$Label, $Metrics)
    if ($Metrics.Count -eq 0) { return }
    $folder = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $lines = @($Metrics.Keys | Sort-Object | ForEach-Object { '{0}{1}{2}{1}{3}{1}{4}{1}{5}{1}{6}' -f $stamp, "`t", $Base, $runId, $Label, $_, $Metrics[$_] })
    [System.IO.File]::AppendAllText($Path, (($lines -join "`r`n") + "`r`n"), $Utf8Bom)
}

function Invoke-MetricsStep {
    # Шаг «Время ключевых операций»: замеры самопроверки (проведение, печать, отчёты, сценарии) против истории
    # по той же базе и тому же ключу. Заметно медленнее - дольше медианы последних MetricHistory замеров в
    # MetricSlowFactor раз и на MetricMinDeltaMs мс; замеров в истории меньше MetricMinHistory - не сравнивается.
    # Замеры «до» (старый код) пишутся в историю первыми: с ними и сравниваются замеры «после».
    param($Before, $After)
    $stepName = 'Время ключевых операций'
    $historyFile = Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'StatsDir' 'stats'))) 'metrics.csv'
    $factor = [double](Get-Setting $cfg 'MetricSlowFactor' 1.5)
    $minDelta = [int](Get-Setting $cfg 'MetricMinDeltaMs' 500)
    $minHistory = [int](Get-Setting $cfg 'MetricMinHistory' 3)
    $depth = [int](Get-Setting $cfg 'MetricHistory' 10)

    Add-MetricsHistory -Path $historyFile -Base $baseKey -Label 'before' -Metrics $Before
    $history = Read-MetricsHistory -Path $historyFile -Base $baseKey
    $slow = New-Object System.Collections.Generic.List[object]
    $compared = 0
    foreach ($key in @($After.Keys | Sort-Object)) {
        if (-not $history.ContainsKey($key)) { continue }
        $values = @($history[$key] | ForEach-Object { $_ })
        if ($values.Count -gt $depth) { $values = @($values | Select-Object -Last $depth) }
        if ($values.Count -lt $minHistory) { continue }
        $compared++
        $sorted = @($values | Sort-Object)
        $median = [double]$sorted[[int][Math]::Floor(($sorted.Count - 1) / 2)]
        if ($sorted.Count % 2 -eq 0) { $median = ([double]$sorted[$sorted.Count / 2 - 1] + [double]$sorted[$sorted.Count / 2]) / 2 }
        $now = [int]$After[$key]
        if ($now -gt $median * $factor -and ($now - $median) -ge $minDelta) {
            $slow.Add([pscustomobject]@{ Key = $key; Now = $now; Median = [int]$median; Ratio = ($now / [Math]::Max($median, 1)) })
        }
    }
    Add-MetricsHistory -Path $historyFile -Base $baseKey -Label 'after' -Metrics $After

    $slowLines = @($slow | Sort-Object Ratio -Descending | ForEach-Object { '{0} мс, обычно {1} мс (в {2:0.0} раза): {3}' -f $_.Now, $_.Median, $_.Ratio, $_.Key })
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'metrics-slow.txt'), [string[]]$slowLines, $Utf8Bom)
    $detail = "замеров {0}, сравнено с историей {1}, заметно медленнее {2}" -f $After.Count, $compared, $slow.Count
    if ($compared -eq 0) { $detail += ("; истории пока мало (нужно замеров: {0}), прогон её пополнил" -f $minHistory) }
    if ($slow.Count -gt 0) { $detail += ('. ' + (@($slowLines | Select-Object -First 3) -join ' | ') + '; все - metrics-slow.txt') }
    $status = 'OK'
    if ($slow.Count -gt 0) { $status = 'WARN' }
    $mCode = if ($slow.Count -gt 0) { 'slow_operations' } elseif ($compared -eq 0) { 'insufficient_history' } else { 'passed' }
    $mItems = @($slow | Sort-Object Ratio -Descending | ForEach-Object { [string]$_.Key })
    $mDiag = New-StepTelemetryDiagnostic -Kind 'metrics' -Code $mCode -Counts @{ measured = $After.Count; compared = $compared; slow = $slow.Count } -Items $mItems
    Add-StepResult -Name $stepName -Status $status -Detail $detail -Log (Join-Path $RunDir 'metrics-slow.txt') -Diagnostic $mDiag
}

#endregion

function Get-MaskedSnapshotLine {
    # Строка снимка без того, что меняется само при каждом прогоне (см. SnapshotMasks).
    param([string]$Line, [string[]]$Masks)
    foreach ($mask in $Masks) { $Line = [regex]::Replace($Line, $mask, '*') }
    return $Line
}

function Compare-SelfCheckSnapshots {
    # Снимки прогона против эталонных. Изменился снимок с тем же ключом - это замечание: тот же объект
    # выгрузился по-другому. Новый ключ или пропавший - только сведения: объект для снимка выбирается
    # в базе заново («последний проведённый документ») и может смениться сам по себе.
    # Разница по изменённым снимкам пишется в DiffPath: строки, которые ушли («-») и появились («+»).
    # SnapshotMasks - регулярные выражения: что они находят в строке снимка, заменяется на «*» с обеих сторон
    # (дата создания сообщения обмена, идентификаторы, которые 1С создаёт заново при каждом проведении).
    param($Current, [string]$ReferenceFile, [string]$DiffPath)
    $reference = Read-SelfCheckSnapshots $ReferenceFile
    # По умолчанию - поля заголовка сообщения обмена: XML-снимок, который не разобрался (обрезан), ими не отличается.
    $masks = @(Get-Setting $cfg 'SnapshotMasks' @('(?<=<(?:\w+:)?(?:CreationDate|MessageNo|ReceivedNo|LastUpdate)>)[^<]*') | Where-Object { $_ })
    $changed = New-Object System.Collections.Generic.List[string]
    $added = New-Object System.Collections.Generic.List[string]
    $diff = New-Object System.Collections.Generic.List[string]
    foreach ($key in @($Current.Keys | Sort-Object)) {
        if (-not $reference.ContainsKey($key)) { $added.Add($key); continue }
        $was = @(@($reference[$key]) | ForEach-Object { Get-MaskedSnapshotLine -Line ([string]$_) -Masks $masks })
        $now = @(@($Current[$key]) | ForEach-Object { Get-MaskedSnapshotLine -Line ([string]$_) -Masks $masks })
        # ** Хлебников С.Ю. 20261210 Для снимков движений порядок однотипных строк регистров недетерминирован.
        if ($key.StartsWith('движения|')) {
            [string[]]$wasArr = @($was)
            [string[]]$nowArr = @($now)
            [Array]::Sort($wasArr, [System.StringComparer]::Ordinal)
            [Array]::Sort($nowArr, [System.StringComparer]::Ordinal)
            $was = $wasArr
            $now = $nowArr
        }
        # ** Хлебников С.Ю. 20261210 конец
        if (($was -join "`n") -ceq ($now -join "`n")) { continue }
        $changed.Add($key)
        # Разница по строкам с учётом повторов: сколько раз строка была и сколько стала.
        $counts = @{}
        foreach ($line in $was) { if ($counts.ContainsKey($line)) { $counts[$line]-- } else { $counts[$line] = -1 } }
        foreach ($line in $now) { if ($counts.ContainsKey($line)) { $counts[$line]++ } else { $counts[$line] = 1 } }
        $diff.Add('### ' + $key)
        foreach ($line in $was) { if ($counts[$line] -lt 0) { $diff.Add('- ' + $line); $counts[$line]++ } }
        foreach ($line in $now) { if ($counts[$line] -gt 0) { $diff.Add('+ ' + $line); $counts[$line]-- } }
        if ($diff[$diff.Count - 1] -ceq ('### ' + $key)) { $diff.Add('  (те же строки, другой порядок)') }
        $diff.Add('')
    }
    $gone = New-Object System.Collections.Generic.List[string]
    foreach ($key in @($reference.Keys | Sort-Object)) { if (-not $Current.Contains($key)) { $gone.Add($key) } }
    if ($changed.Count -gt 0 -and $DiffPath) { [System.IO.File]::WriteAllLines($DiffPath, $diff.ToArray(), $Utf8Bom) }
    # ** Хлебников С.Ю. 20261120 Новые и пропавшие снимки - поимённо, рядом с разницей (*.snapshots.keys.txt): разбор
    # прогона показывает их тем, у кого папки прогона нет. Только сведения, на вердикт не влияют.
    if ($DiffPath -match '\.diff\.txt$' -and (Test-Path -LiteralPath $ReferenceFile) -and ($added.Count -gt 0 -or $gone.Count -gt 0)) {
        $keyLines = @($added | ForEach-Object { "+`t" + $_ }) + @($gone | ForEach-Object { "-`t" + $_ })
        [System.IO.File]::WriteAllLines(($DiffPath -replace '\.diff\.txt$', '.keys.txt'), [string[]]$keyLines, $Utf8Bom)
    }
    # ** Хлебников С.Ю. 20261120 конец
    return [pscustomobject]@{
        HasReference = (Test-Path -LiteralPath $ReferenceFile)
        Total        = @($Current.Keys).Count
        Changed      = $changed.ToArray()
        Added        = $added.ToArray()
        Gone         = $gone.ToArray()
    }
}

#endregion

#region Режимы без прогона

if ($PSCmdlet.ParameterSetName -eq 'Password') {
    $target = Resolve-RootPath $SavePassword
    $targetDir = Split-Path -Parent $target
    if ($targetDir -and -not (Test-Path -LiteralPath $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir | Out-Null
    }
    $secure = Read-Host -AsSecureString -Prompt 'Пароль (на экране не виден)'
    $secure | ConvertFrom-SecureString | Set-Content -LiteralPath $target -Encoding ASCII
    Write-Host "Сохранено: $target"
    Write-Host 'Расшифровать файл можно только под этой учёткой Windows и только на этой машине.'
    exit 0
}

# ** Хлебников С.Ю. 20261120 Падения модульных тестов при принятии в эталон - отдельным решением, во всех интерактивных
# путях (меню и «Оставить и принять» после вердикта): принять остальное (снимки, самопроверку), а падения оставить новыми.
# $true - падения не принимать (KeepFailures). Падений нет - вопроса нет, $false.
function Get-AcceptKeepFailures {
    param([string]$RunPath, [string]$RunName)
    $unitFile = Join-Path $RunPath 'unittests.txt'
    if (-not (Test-Path -LiteralPath $unitFile)) { return $false }
    $unitFailed = @([System.IO.File]::ReadAllLines($unitFile, [System.Text.Encoding]::UTF8) | Where-Object { ([string]$_).TrimStart([char]0xFEFF) -match '^(FAIL|ERROR)\t' }).Count
    if ($unitFailed -eq 0) { return $false }
    $withFailures = Confirm-Ui -Question ('В прогоне {0} падают модульные тесты ({1}). Их тоже принять как известные?' -f $RunName, $unitFailed) -Yes 'Да, и падения' -No 'Нет, падения оставить новыми'
    return ($withFailures -ne $true)
}
# ** Хлебников С.Ю. 20261120 конец

function Write-AcceptResult {
    param($Report, [string]$Text, [switch]$Warning)
    if ($Warning) { Write-Host $Text -ForegroundColor Yellow } else { Write-Host $Text }
    Add-GateOperationLine -Context $Report -Text $Text
}

function Set-AcceptedBaseline {
    # Принять замечания прогона как известные: записать их в эталон базы. Зовут ключ -AcceptBaseline
    # и пункт меню «Принять новое последнего прогона в эталон». Ошибка - исключением.
    # ** Хлебников С.Ю. 20261120 KeepFailures - частичное принятие: в эталон тестов из прогона идут только OK,
    # у падений, пропусков и пропавших тестов остаётся прежняя запись (новое падение остаётся новым).
    param([string]$RunPath, [switch]$KeepFailures, $Report)
    $acceptDir = $RunPath
    $verdictFile = Join-Path $acceptDir 'verdict.json'
    if (-not (Test-Path -LiteralPath $verdictFile)) { throw "Не нашёл verdict.json в $acceptDir" }
    $acceptMeta = Get-Content -LiteralPath $verdictFile -Raw -Encoding UTF8 | ConvertFrom-Json
    # В итогах прогонов, сделанных до появления отката, этого поля нет.
    $kitDecisionProperty = $acceptMeta.PSObject.Properties['kitDecision']
    if ($null -ne $kitDecisionProperty -and @('rolledBack', 'rollbackFailed') -contains [string]$kitDecisionProperty.Value) {
        throw "Комплект прогона $($acceptMeta.runId) откатывали: его замечания принять как известные нельзя, в базе стоит не он."
    }
    $baselineTarget = Join-Path (Join-Path $Root 'baseline') $acceptMeta.baseKey
    if (-not (Test-Path -LiteralPath $baselineTarget)) {
        New-Item -ItemType Directory -Path $baselineTarget | Out-Null
    }
    # ** Хлебников С.Ю. 20261202 Принимаем только логи проверок конфигуратора; checked-state.log сюда не относится.
    $logFiles = @(Get-ChildItem -LiteralPath $acceptDir -Filter 'check*.log' -File | Where-Object {
        $_.Name -like 'checkconfig_*.log' -or $_.Name -like 'checkmodules_*.log' -or $_.Name -ieq 'checkcanapply.log'
    })
    # ** Хлебников С.Ю. 20261202 конец
    $acceptSelfCheck = Join-Path $acceptDir 'selfcheck-after.norm.txt'
    $acceptUnit = Join-Path $acceptDir 'unittests.txt'
    if ($logFiles.Count -eq 0 -and -not (Test-Path -LiteralPath $acceptSelfCheck) -and -not (Test-Path -LiteralPath $acceptUnit)) {
        throw "В $acceptDir нет ни логов проверок (check*.log), ни записей самопроверки (selfcheck-after.norm.txt), ни результатов модульных тестов (unittests.txt): принимать нечего."
    }
    $acceptScope = 'full'
    if (Test-Path -LiteralPath $acceptUnit) {
        $unitTarget = Join-Path $baselineTarget 'unittests.txt'
        if ($KeepFailures) {
            # Только прошедшие: строки эталона по ключу, OK прогона их заменяют или добавляются.
            $acceptScope = 'partial'
            $kept = [ordered]@{}
            if (Test-Path -LiteralPath $unitTarget) {
                foreach ($line in [System.IO.File]::ReadAllLines($unitTarget, [System.Text.Encoding]::UTF8)) {
                    $clean = ([string]$line).TrimStart([char]0xFEFF)
                    $parts = $clean.Split("`t")
                    if ($parts.Length -ge 2) { $kept[$parts[1]] = $clean }
                }
            }
            $takenOk = 0
            $leftFailed = 0
            foreach ($line in [System.IO.File]::ReadAllLines($acceptUnit, [System.Text.Encoding]::UTF8)) {
                $clean = ([string]$line).TrimStart([char]0xFEFF)
                $parts = $clean.Split("`t")
                if ($parts.Length -lt 2) { continue }
                if ($parts[0] -eq 'OK') { $kept[$parts[1]] = $clean; $takenOk++ }
                elseif ($parts[0] -eq 'FAIL' -or $parts[0] -eq 'ERROR') { $leftFailed++ }
            }
            [System.IO.File]::WriteAllLines($unitTarget, [string[]]@($kept.Values), $Utf8Bom)
            Write-AcceptResult $Report ("Принято как известное: прошедшие модульные тесты ({0}); падения ({1}) не приняты - останутся новыми" -f $takenOk, $leftFailed)
        }
        else {
            # Результаты модульных тестов того прогона: его падения становятся известными.
            Copy-Item -LiteralPath $acceptUnit -Destination $unitTarget -Force
            Write-AcceptResult $Report 'Принято как известное: результаты модульных тестов'
        }
    }
    # ** Хлебников С.Ю. 20261120 конец
    foreach ($file in $logFiles) {
        $acceptLines = @(Read-V8Log $file.FullName)
        if (Test-DesignerBusy $acceptLines) {
            Write-AcceptResult $Report ("Пропущено: {0} - в том прогоне конфигуратор был занят, проверка не выполнялась" -f $file.Name) -Warning
            continue
        }
        # ** Хлебников С.Ю. 20261202 Если в прогоне есть уже отфильтрованный *.norm.txt, берём его; иначе разбираем сырой журнал без обращения к $cfg.
        $normSource = Join-Path $acceptDir ($file.BaseName + '.norm.txt')
        if (Test-Path -LiteralPath $normSource) {
            $acceptRecords = @([System.IO.File]::ReadAllLines($normSource, [System.Text.Encoding]::UTF8) | ForEach-Object { ([string]$_).Trim().TrimStart([char]0xFEFF) } | Where-Object { $_ -ne '' -and $_ -notmatch '^(?:Ошибок не обнаружено|No errors found)\.?$' })
        }
        else {
            $acceptRecords = @(ConvertTo-CheckRecords $acceptLines)
            if ($acceptRecords.Count -eq 0) {
                Write-AcceptResult $Report ("Пропущено: {0} - в прогоне нет подтверждённого результата проверки" -f $file.Name) -Warning
                continue
            }
        }
        # ** Хлебников С.Ю. 20261202 конец
        [System.IO.File]::WriteAllLines((Join-Path $baselineTarget ($file.BaseName + '.norm.txt')), [string[]]$acceptRecords, $Utf8Bom)
        Write-AcceptResult $Report ("Принято как известное: {0}, записей {1}" -f $file.BaseName, $acceptRecords.Count)
    }
    if (Test-Path -LiteralPath $acceptSelfCheck) {
        # Состояние базы после того прогона становится эталоном самопроверки.
        $acceptRecords = @([System.IO.File]::ReadAllLines($acceptSelfCheck, [System.Text.Encoding]::UTF8))
        [System.IO.File]::WriteAllLines((Join-Path $baselineTarget 'selfcheck.norm.txt'), [string[]]$acceptRecords, $Utf8Bom)
        $acceptInfo = @(
            ("run={0}" -f $acceptMeta.runId),
            'label=accepted',
            'fingerprint=',
            ("time={0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        )
        [System.IO.File]::WriteAllLines((Join-Path $baselineTarget 'selfcheck.info.txt'), [string[]]$acceptInfo, $Utf8Bom)
        Write-AcceptResult $Report ("Принято как известное: самопроверка, записей {0}" -f $acceptRecords.Count)
        # Снимки того прогона (сообщения обмена) становятся эталонными.
        # Карта покрытия того прогона становится эталоном: её непокрытое больше не новое.
        $acceptCoverage = Join-Path $acceptDir 'coverage.txt'
        if (Test-Path -LiteralPath $acceptCoverage) {
            Copy-Item -LiteralPath $acceptCoverage -Destination (Join-Path $baselineTarget 'coverage.txt') -Force
            Write-AcceptResult $Report 'Принято как известное: карта покрытия'
        }
        $acceptSnapshots = Join-Path $acceptDir 'selfcheck-after.snapshots.txt'
        if (Test-Path -LiteralPath $acceptSnapshots) {
            Copy-Item -LiteralPath $acceptSnapshots -Destination (Join-Path $baselineTarget 'selfcheck.snapshots.txt') -Force
            Write-AcceptResult $Report 'Принято как известное: снимки самопроверки'
        }
        # Итоги пробной выгрузки шага «Обмены» того прогона становятся эталонными.
        $acceptExchange = Join-Path $acceptDir 'selfcheck-after.exchange.txt'
        if (Test-Path -LiteralPath $acceptExchange) {
            Copy-Item -LiteralPath $acceptExchange -Destination (Join-Path $baselineTarget 'selfcheck.exchange.txt') -Force
            Write-AcceptResult $Report 'Принято как известное: итоги выгрузки шага «Обмены»'
        }
    }
    # Проверка правил обмена того прогона: перехваты и замечания R2 и R1 по выражению становятся известными (R1-ошибка эталоном не снимается).
    foreach ($acceptPair in @(@('exchange-rules.state.txt', 'exchange-rules.state.txt'), @('exchange-rules.findings.txt', 'exchange-rules.findings.txt'))) {
        $acceptFile = Join-Path $acceptDir $acceptPair[0]
        if (Test-Path -LiteralPath $acceptFile) {
            Copy-Item -LiteralPath $acceptFile -Destination (Join-Path $baselineTarget $acceptPair[1]) -Force
            Write-AcceptResult $Report ("Принято как известное: {0}" -f $acceptPair[0])
        }
    }
    # Отметка в папке прогона: в списке прогонов он виден как принятый, второй раз его не предлагают.
    [System.IO.File]::WriteAllLines((Join-Path $acceptDir 'accepted.txt'), [string[]]@(('time={0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')), ('scope={0}' -f $acceptScope)), $Utf8Bom)
    Write-AcceptResult $Report "Эталон базы «$($acceptMeta.baseKey)» обновлён: $baselineTarget"
}

function Invoke-AcceptBaseline {
    param([string]$RunPath, [switch]$KeepFailures, [switch]$AskKeepFailures, $MenuRun)
    $report = Start-GateOperationReport -Operation 'accept-baseline' -Config $configPath
    $outcome = 'cancelled'
    $detail = 'Принятие в эталон отменено.'
    try {
        Add-GateOperationLine -Context $report -Text ('Прогон: {0}' -f $RunPath)
        $RunPath = Resolve-RootPath $RunPath
        if ($null -ne $MenuRun -and -not (Confirm-AcceptFromMenu -Run $MenuRun)) {
            Write-Host '  Не принято.'
            return
        }
        if ($AskKeepFailures) { $KeepFailures = Get-AcceptKeepFailures -RunPath $RunPath -RunName (Split-Path -Leaf $RunPath) }
        Set-AcceptedBaseline -RunPath $RunPath -KeepFailures:$KeepFailures -Report $report
        $outcome = 'accepted'
        $detail = ''
        if ($null -ne $MenuRun) { Write-Host ('  Принято: новое прогона {0} теперь известное.' -f $MenuRun.Dir.Name) -ForegroundColor Green }
    }
    catch {
        $detail = $_.Exception.Message
        if ($detail -ne 'остановлено из интерфейса ci.exe') { $outcome = 'failed' }
        if ($null -eq $MenuRun -or $outcome -eq 'cancelled') { throw }
        Write-Host ('  Не принято: {0}' -f $detail) -ForegroundColor Red
    }
    finally {
        if ($script:GateOperation -and $script:GateOperation.Name -eq 'accept') {
            $script:GateOperation.FinalStatus = $outcome
            if ($null -eq $MenuRun) {
                Write-OperationEvent $script:GateOperation 'finish' @{status=$outcome}
            }
        }
        Complete-GateOperation -Context $report -Outcome $outcome -Text $detail
    }
}

$configPath = $Config
if ([string]::IsNullOrWhiteSpace($configPath)) { $configPath = Join-Path $Root 'config.psd1' }
elseif (-not [IO.Path]::IsPathRooted($configPath)) { $configPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($configPath) }

if ($Resume) {
    $script:ResumeReport = Start-GateOperationReport -Operation 'resume' -Config $configPath
    Add-GateOperationLine -Context $script:ResumeReport -Text ('Продолжение прогона {0}' -f $Resume)
    if ($FromStep) { Add-GateOperationLine -Context $script:ResumeReport -Text ('Выбран шаг: {0}' -f $FromStep) }
}
if ($PSCmdlet.ParameterSetName -eq 'Accept') {
    try {
        if (Test-Path -LiteralPath $configPath) {
            $cfg = Read-PublishConfig $configPath
            $script:GateOperation = Start-GateOperation $cfg $configPath 'accept' $ParentOperationId
        }
    } catch { Write-Warning 'Не удалось открыть журнал принятия эталона.' }
    Invoke-AcceptBaseline -RunPath $AcceptBaseline -KeepFailures:$KeepFailures
    exit 0
}

#endregion

#region Подготовка прогона

if (-not (Test-Path -LiteralPath $configPath)) { throw "Нет файла настроек: $configPath. Проверь путь в -Config или создай config.psd1 по config.example.psd1 и укажи подключение к тестовой базе." }
$configPath = (Get-Item -LiteralPath $configPath).FullName
$cfg = Import-PowerShellDataFile -LiteralPath $configPath
# Настройки площадки из поставки гейта (config.site.psd1 рядом с run.ps1, его кладёт установщик и заменяет
# при каждой установке): ключ, которого нет в config.psd1, берётся оттуда. Свой ключ в config.psd1 важнее, но пустой
# (@() или '') настройку площадки не закрывает: такие пустые строки дописывали config.example.psd1 и прежние настройки.
$siteConfigPath = Join-Path $Root 'config.site.psd1'
$script:SiteSettingKeys = @()
if (Test-Path -LiteralPath $siteConfigPath) {
    $siteConfig = Import-PowerShellDataFile -LiteralPath $siteConfigPath
    foreach ($siteKey in @($siteConfig.Keys)) {
        $ownEmpty = $false
        if ($cfg.ContainsKey($siteKey)) {
            $own = $cfg[$siteKey]
            $ownEmpty = ($null -eq $own) -or (($own -is [array]) -and @($own).Count -eq 0) -or (($own -is [string]) -and $own -eq '')
        }
        if (-not $cfg.ContainsKey($siteKey) -or $ownEmpty) { $cfg[$siteKey] = $siteConfig[$siteKey]; $script:SiteSettingKeys += [string]$siteKey }
    }
    # ** Хлебников С.Ю. 20261202 Площадка может принудительно задать флаги проверки конфигурации на ранее установленных гейтах.
    if ($siteConfig.ContainsKey('CheckConfigFlagsFromSite') -and [bool]$siteConfig['CheckConfigFlagsFromSite'] -and $siteConfig.ContainsKey('CheckConfigFlags')) {
        $cfg['CheckConfigFlags'] = $siteConfig['CheckConfigFlags']
        if ($script:SiteSettingKeys -notcontains 'CheckConfigFlags') { $script:SiteSettingKeys += 'CheckConfigFlags' }
    }
    # ** Хлебников С.Ю. 20261202 конец
}

. (Join-Path $Root 'ui.ps1')
Initialize-Ui -Channel $UiChannel
$menuKeys = @($PSBoundParameters.Keys | Where-Object { $_ -notin @('UiChannel','CheckUpdate') })
$showMainMenu = $PSCmdlet.ParameterSetName -eq 'Run' -and $menuKeys.Count -eq 0 -and (Test-UiCanAsk)
if (-not $showMainMenu) {
    $runOperationName = 'run'
    if ($Resume) { $runOperationName = 'run-resume' }
    elseif ($Tests) { $runOperationName = 'unit-' + $Tests.ToLowerInvariant() }
    elseif ($SelfCheckGroup) { $runOperationName = 'selfcheck-group' }
    Start-RunTelemetry $runOperationName
}

$script:Server = [string](Get-Setting $cfg 'Server' '')
$script:Base = [string](Get-Setting $cfg 'Base' '')
$script:FileBase = [string](Get-Setting $cfg 'File' '')
if ($PSBoundParameters.ContainsKey('GitMenuBase') -or $PSBoundParameters.ContainsKey('GitMenuServer')) {
    if (-not ($Kit -or $ActionsDir) -or -not $GitMenuServer -or -not $GitMenuBase -or $script:FileBase -or
        $GitMenuServer -ine $script:Server -or $GitMenuBase -ine $script:Base) {
        throw ("Назначение прогона не совпадает с выбранной базой {0}\{1}. Проверьте профиль и выберите загрузку заново." -f $GitMenuServer,$GitMenuBase)
    }
}
# Код разрешения входа (/UC): нужен, когда в базе установлена блокировка начала сеансов с кодом.
# Код разрешения входа: один и тот же для блокировки, которую ставит гейт, и для всех входов в базу. Пусто - 0.
$script:UnlockCode = [string](Get-Setting $cfg 'UnlockCode' '0')
if ([string]::IsNullOrWhiteSpace($script:UnlockCode)) { $script:UnlockCode = '0' }
if ($script:UnlockCode.Length -ge 6) { $script:MaskValues = @($script:MaskValues) + @($script:UnlockCode) }

if ([string]::IsNullOrEmpty($script:FileBase)) {
    if ([string]::IsNullOrEmpty($script:Server) -or [string]::IsNullOrEmpty($script:Base)) {
        throw 'В config.psd1 не заполнены Server и Base (или File для файловой базы).'
    }
    $baseKey = $script:Base
}
else {
    $baseKey = Split-Path -Leaf $script:FileBase
}

# Главная защита: этот скрипт загружает расширения и обновляет конфигурацию базы данных.
$baseNameToCheck = $baseKey
$forbidden = @(Get-Setting $cfg 'ForbiddenBases' @() | Where-Object { $_ })
foreach ($name in $forbidden) {
    if ($baseNameToCheck -ieq ([string]$name).Trim()) { throw "База «$baseNameToCheck» в списке запрещённых (ForbiddenBases). Выбери разрешённую тестовую копию в $configPath. Подключение остановлено до запуска 1С." }
}
$prodBaseCheck = ([string](Get-Setting $cfg 'ProdBase' '')).Trim()
if ($prodBaseCheck -and ($baseNameToCheck -ieq $prodBaseCheck)) {
    throw "База «$baseNameToCheck» указана как рабочая (ProdBase) и не может использоваться как тестовая. Подключение остановлено до запуска 1С."
}
if (-not (Test-GateAllowedTestBaseName -BaseName $baseNameToCheck -Config $cfg -Pattern $TestBasePattern)) {
    throw "База «$baseNameToCheck» не похожа на тестовую и не указана в AllowedTestBases. Проверь Server и Base (или File) в $configPath и выбери тестовую копию. Подключение остановлено до запуска 1С."
}

$binDir = [string](Get-Setting $cfg 'V8Bin' '')
if ([string]::IsNullOrWhiteSpace($binDir)) { throw "В $configPath не задан V8Bin. Укажи каталог bin установленной платформы 1С с 1cv8.exe и 1cv8c.exe." }
$v8 = Join-Path $binDir '1cv8.exe'
$v8c = Join-Path $binDir '1cv8c.exe'
if (-not (Test-Path -LiteralPath $v8)) { throw "Не нашёл конфигуратор: $v8. Поправь V8Bin в config.psd1." }

$excludedExtensions = @(Get-Setting $cfg 'ExcludedExtensions' @() | Where-Object { $_ })
$excludedProcessings = @(Get-Setting $cfg 'ExcludedProcessings' @() | Where-Object { $_ })
$knownExtensions = @(Get-Setting $cfg 'Extensions' @() | Where-Object { $_ -and $_ -notin $excludedExtensions })

# Модульные тесты YAxUnit (unittests.ps1). Тестовые расширения (UnitTestExtensions) грузятся из файлов UnitTestsDir\<имя>
# только в тестовую базу и только ради их тестов: комплектом они не грузятся и в рабочую не уходят. Движок (UnitTestEngine,
# расширение YAxUnit) ставится в тестовую базу руками.
. (Join-Path $Root 'unittests.ps1')
$unitTestExtensions = @(Get-Setting $cfg 'UnitTestExtensions' @() | Where-Object { $_ } | ForEach-Object { [string]$_ })
$unitTestEngine = [string](Get-Setting $cfg 'UnitTestEngine' 'YAXUNIT')
$unitTestsDir = Resolve-RootPath ([string](Get-Setting $cfg 'UnitTestsDir' 'tests'))
$unitStateDir = Resolve-RootPath ([string](Get-Setting $cfg 'UnitTestStateDir' 'state\unittests'))
$unitTestAuthor = [string](Get-Setting $cfg 'UnitTestAuthor' '')
$unitTestTimeoutSec = 60 * [int](Get-Setting $cfg 'UnitTestTimeoutMin' 30)
$runUnitTests = ([bool](Get-Setting $cfg 'RunUnitTests' $true) -and $unitTestExtensions.Count -gt 0)
$unitTestSkipUntouchedProcessings = [bool](Get-Setting $cfg 'UnitTestSkipUntouchedProcessings' $false)
$unitTestWorkerCount = [int](Get-Setting $cfg 'UnitTestWorkers' 1)
if ($UnitTestWorkers -gt 0) { $unitTestWorkerCount = $UnitTestWorkers }
if ($unitTestWorkerCount -lt 1 -or $unitTestWorkerCount -gt 4) {
    throw "UnitTestWorkers: допустимо от 1 до 4, а стоит $unitTestWorkerCount."
}
$unitTestWorkerAffinity = @(Get-Setting $cfg 'UnitTestWorkerAffinity' @() | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() })
foreach ($unitName in $unitTestExtensions) {
    if (@($knownExtensions) -contains $unitName -or @(Get-Setting $cfg 'DeployExtensions' @()) -contains $unitName -or $unitName -ieq $unitTestEngine) {
        throw ("Тестовое расширение {0} есть в Extensions или DeployExtensions config.psd1 (или совпадает с движком UnitTestEngine): тесты не грузятся комплектом и не уходят в рабочую. Оставь его только в UnitTestExtensions." -f $unitName)
    }
}

# Меню запуска без ключей: прогон на том, что есть, или прогон с обновлением из inbox.
# Обновления в inbox - каждое расширение (файл .cfe, каталог выгрузки, архив .zip) и каждая внешняя обработка
# (файл .epf или .erf, каталог выгрузки обработки). Обработки гейт пока только показывает.
$inboxDir = Resolve-RootPath ([string](Get-Setting $cfg 'InboxDir' 'inbox'))
# «Входящие» приёмки поставок и её реестр (раздел 5.26): оттуда - только через git (deploy.ps1 -Delivery), прямой
# загрузкой в temp ни меню, ни -Kit, ни продолжение прогона их не берут.
$deliveryInboxDir = Resolve-RootPath ([string](Get-Setting $cfg 'DeliveryInboxDir' 'Входящие'))
$deliveryStoreDir = Resolve-RootPath ([string](Get-Setting $cfg 'DeliveryDir' 'deliveries'))
function Test-DeliveryPath {
    # Путь внутри «Входящих» или реестра поставок.
    param([string]$Path)
    if (-not $Path) { return $false }
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    foreach ($dir in @($deliveryInboxDir, $deliveryStoreDir)) {
        if (-not $dir) { continue }
        $root = [System.IO.Path]::GetFullPath($dir).TrimEnd('\')
        if ($full -ieq $root -or $full.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}
# Меню и вопросы (ui.ps1): из ci.exe их рисует ci.exe, без него - консоль.
. (Join-Path $Root 'locks.ps1')
. (Join-Path $Root 'canary-users.ps1')
. (Join-Path $Root 'post-update.ps1')
:GateUiWork do {
$UiStopState.Boundary = $true
Test-UiStop

# Статистика длительностей шагов: план и факт (stats.ps1, журнал stats\durations.csv).
. (Join-Path $Root 'stats.ps1')
Initialize-Stats -Dir (Resolve-RootPath ([string](Get-Setting $cfg 'StatsDir' 'stats'))) -Source 'gate' -Base $script:Base `
    -Days ([int](Get-Setting $cfg 'StatsDays' 120)) -Platform ([regex]::Match($binDir, '\d+\.\d+\.\d+\.\d+').Value)
$script:MenuItems = @()

function Get-ConfigurationName {
    # Имя расширения из Configuration.xml выгрузки. Через XPath: у узла XML есть своё свойство Name.
    param([string]$XmlText)
    try {
        [xml]$document = $XmlText
        $node = $document.SelectSingleNode("/*[local-name()='MetaDataObject']/*[local-name()='Configuration']/*[local-name()='Properties']/*[local-name()='Name']")
        if ($null -ne $node) { return [string]$node.InnerText }
    }
    catch { }
    return ''
}

function Get-ExtensionFromFileName {
    param([string]$FileName)
    $matched = @($knownExtensions | Where-Object { $FileName.IndexOf([string]$_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 } | Sort-Object { $_.Length } -Descending)
    if ($matched.Count -gt 0) { return [string]$matched[0] }
    return ''
}

function Test-ProcessorDump {
    # Каталог выгрузки внешней обработки или отчёта: в корне .xml с ExternalDataProcessor или ExternalReport.
    # Возвращает имя обработки или пустую строку.
    param([string]$Dir)
    $info = Get-ProcessorDumpInfo $Dir
    if ($null -eq $info) { return '' }
    return [string]$info.Name
}

function Get-ProcessorDumpInfo {
    # То же, подробно: корневой .xml, имя и отчёт ли это. Не выгрузка обработки - $null.
    param([string]$Dir)
    foreach ($file in @(Get-ChildItem -LiteralPath $Dir -Filter '*.xml' -File)) {
        $head = ''
        try {
            $reader = New-Object System.IO.StreamReader($file.FullName, [System.Text.Encoding]::UTF8)
            $buffer = New-Object char[] 4096
            $count = $reader.Read($buffer, 0, $buffer.Length)
            $reader.Close()
            $head = New-Object string($buffer, 0, $count)
        }
        catch { continue }
        if ($head.Contains('<ExternalDataProcessor')) { return [pscustomobject]@{ Xml = $file.FullName; Name = $file.BaseName; IsReport = $false } }
        if ($head.Contains('<ExternalReport')) { return [pscustomobject]@{ Xml = $file.FullName; Name = $file.BaseName; IsReport = $true } }
    }
    return $null
}

function Get-ZipContentNames {
    # Что в архиве, без распаковки: имена расширений из Configuration.xml и из имён .cfe, обработки .epf и .erf.
    param([string]$ZipPath)
    $extensions = New-Object System.Collections.Generic.List[string]
    $processors = New-Object System.Collections.Generic.List[string]
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = $null
    try {
        $archive = [System.IO.Compression.ZipFile]::Open($ZipPath, [System.IO.Compression.ZipArchiveMode]::Read, [System.Text.Encoding]::GetEncoding(866))
        foreach ($entry in $archive.Entries) {
            $entryName = $entry.FullName.Replace('\', '/')
            $depth = $entryName.Split('/').Count
            if ($entry.Name -eq 'Configuration.xml' -and $depth -le 4) {
                $reader = New-Object System.IO.StreamReader($entry.Open(), [System.Text.Encoding]::UTF8)
                $name = Get-ConfigurationName $reader.ReadToEnd()
                $reader.Close()
                if ($name -and -not $extensions.Contains($name)) { $extensions.Add($name) }
            }
            elseif ($entry.Name -match '\.cfe$') {
                $name = Get-ExtensionFromFileName $entry.Name
                if (-not $name) { $name = $entry.Name + ' (расширение не опознано)' }
                if (-not $extensions.Contains($name)) { $extensions.Add($name) }
            }
            elseif ($entry.Name -match '\.(epf|erf)$') { $processors.Add($entry.Name) }
        }
    }
    catch { $extensions.Add(('архив не прочитан: ' + $_.Exception.Message)) }
    finally { if ($null -ne $archive) { $archive.Dispose() } }
    return [pscustomobject]@{ Extensions = $extensions.ToArray(); Processors = $processors.ToArray() }
}

function Add-InboxItems {
    # Обход inbox. Каталог выгрузки - одно обновление, внутрь него поиск не заходит.
    param([string]$Dir, [int]$Depth, $Items)
    foreach ($child in @(Get-ChildItem -LiteralPath $Dir | Sort-Object Name)) {
        # «Входящие» приёмки поставок внутри inbox - не обновления для прямой загрузки (раздел 5.26).
        if (Test-DeliveryPath $child.FullName) { continue }
        $relative = $child.FullName.Substring($inboxDir.TrimEnd('\').Length + 1)
        if (-not $child.PSIsContainer) {
            $type = $child.Extension.ToLowerInvariant()
            if ($type -eq '.cfe') {
                $name = Get-ExtensionFromFileName $child.BaseName
                $Items.Add([pscustomobject]@{ Path = $child.FullName; Relative = $relative; Kind = 'cfe'; Names = @($name); Usable = [bool]$name
                        Note = $(if ($name) { "расширение $name" } else { 'не понял, какое расширение: в имени нет имени из Extensions' }) })
            }
            elseif ($type -eq '.zip') {
                $content = Get-ZipContentNames $child.FullName
                $note = 'архив: ' + ((@($content.Extensions) + @($content.Processors | ForEach-Object { 'обработка ' + $_ })) -join ', ')
                $usable = (@($content.Extensions | Where-Object { -not $_.StartsWith('архив не прочитан') }).Count + @($content.Processors).Count) -gt 0
                $Items.Add([pscustomobject]@{ Path = $child.FullName; Relative = $relative; Kind = 'zip'; Names = @(@($content.Extensions) + @($content.Processors)); Usable = $usable; Note = $note })
            }
            elseif ($type -eq '.epf' -or $type -eq '.erf') {
                $what = 'внешняя обработка'
                if ($type -eq '.erf') { $what = 'внешний отчёт' }
                $Items.Add([pscustomobject]@{ Path = $child.FullName; Relative = $relative; Kind = 'epf'; Names = @($child.BaseName); Usable = $true; Note = ("{0} {1}: запись в справочник «Дополнительные отчёты и обработки»" -f $what, $child.Name) })
            }
            continue
        }
        $configuration = Join-Path $child.FullName 'Configuration.xml'
        if (Test-Path -LiteralPath $configuration -PathType Leaf) {
            $name = Get-ConfigurationName (Get-Content -LiteralPath $configuration -Raw -Encoding UTF8)
            $Items.Add([pscustomobject]@{ Path = $child.FullName; Relative = $relative; Kind = 'files'; Names = @($name); Usable = [bool]$name
                    Note = $(if ($name) { "выгрузка в файлы, расширение $name" } else { 'выгрузка в файлы, имя расширения не прочиталось' }) })
            continue
        }
        $processor = Get-ProcessorDumpInfo $child.FullName
        if ($null -ne $processor) {
            $what = 'внешней обработки'
            if ($processor.IsReport) { $what = 'внешнего отчёта' }
            $Items.Add([pscustomobject]@{ Path = $child.FullName; Relative = $relative; Kind = 'epfdir'; Names = @($processor.Name); Usable = $true
                    Note = ("выгрузка {0} {1} в файлы: соберу и запишу в справочник" -f $what, $processor.Name) })
            continue
        }
        if ($Depth -lt 3) { Add-InboxItems -Dir $child.FullName -Depth ($Depth + 1) -Items $Items }
    }
}


function Copy-RunFiles {
    # Копирует файлы прогона в inbox\<папка>, чтобы их можно было прогнать или отдать. Возвращает папку.
    param([string[]]$Sources, [string]$FolderName)
    $target = Join-Path $inboxDir $FolderName
    if (Test-Path -LiteralPath $target) { $target = $target + '_' + (Get-Date -Format 'HHmmss') }
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    foreach ($source in $Sources) { Copy-Item -LiteralPath $source -Destination $target -Recurse -Force }
    return $target
}

function Get-RunUpdateFiles {
    # Файл обновления прогона: перенесённый из inbox (папка inbox прогона), иначе - пути комплекта из verdict.json,
    # если они ещё есть на диске (в том числе распакованные архивы в kit\).
    param([string]$RunPath, $Verdict)
    $moved = Join-Path $RunPath 'inbox'
    if (Test-Path -LiteralPath $moved) { return @(Get-ChildItem -LiteralPath $moved | ForEach-Object { $_.FullName }) }
    $paths = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Verdict -and $null -ne $Verdict.PSObject.Properties['kitItems']) {
        foreach ($item in @($Verdict.kitItems)) {
            $path = [string]$item.path
            if ($path -and (Test-Path -LiteralPath $path) -and -not $paths.Contains($path)) { $paths.Add($path) }
        }
    }
    if ($null -ne $Verdict -and $null -ne $Verdict.PSObject.Properties['kitProcessings']) {
        foreach ($item in @($Verdict.kitProcessings)) {
            $path = [string]$item.path
            if ($path -and (Test-Path -LiteralPath $path) -and -not $paths.Contains($path)) { $paths.Add($path) }
        }
    }
    return $paths.ToArray()
}

function Get-RunListText {
    # Строка прогона для списка: вердикт, комплект, решение по комплекту.
    param($Verdict)
    $verdictNames = @{ GREEN = 'зелёный'; YELLOW = 'жёлтый'; RED = 'красный' }
    $decisionNames = @{ kept = 'оставлен'; rolledBack = 'откачен'; rollbackFailed = 'откат не полностью' }
    if ($null -eq $Verdict) { return 'Вердикт недоступен' }
    $code = [string]$Verdict.verdict
    $text = $code
    if ($verdictNames.ContainsKey($code)) { $text = $verdictNames[$code] }
    $kitText = [string](Get-UiField $Verdict 'kit' '')
    if ($kitText) { $text += ' / ' + $kitText } else { $text += ' / без комплекта' }
    if ($null -ne $Verdict.PSObject.Properties['kitDecision']) {
        $decision = [string]$Verdict.kitDecision
        if ($decision -and $decisionNames.ContainsKey($decision)) { $text += ' (' + $decisionNames[$decision] + ')' }
    }
    return $text
}

function Get-RunNewLines {
    # Что нового нашёл прогон: по файлу *.new.txt - имя шага и число записей.
    param([string]$RunPath)
    $result = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $RunPath -Filter '*.new.txt' -File | Sort-Object Name)) {
        $count = @([System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
        if ($count -gt 0) { $result += ('{0}: {1}' -f ($file.Name -replace '\.new\.txt$', ''), $count) }
    }
    return , @($result)
}

function Get-AcceptableRun {
    # Последний прогон этой базы, новое которого можно принять в эталон: жёлтый или красный, комплект
    # не откатывали, ещё не принят, есть что принимать. Принимать можно только последний прогон: после него
    # база не менялась, и его записи - её нынешнее состояние. Возвращает @{ Dir; Verdict } или $null.
    $runsRootAccept = Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))
    if (-not (Test-Path -LiteralPath $runsRootAccept)) { return $null }
    $last = @(Get-ChildItem -LiteralPath $runsRootAccept -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending | Select-Object -First 1)
    if ($last.Count -eq 0) { return $null }
    $verdictFile = Join-Path $last[0].FullName 'verdict.json'
    if (-not (Test-Path -LiteralPath $verdictFile)) { return $null }
    try { $verdict = (Get-Content -LiteralPath $verdictFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { return $null }
    if ([string]$verdict.baseKey -ne $baseKey) { return $null }
    if (@('YELLOW', 'RED') -notcontains [string]$verdict.verdict) { return $null }
    $decision = $verdict.PSObject.Properties['kitDecision']
    if ($null -ne $decision -and @('rolledBack', 'rollbackFailed') -contains [string]$decision.Value) { return $null }
    if (Test-Path -LiteralPath (Join-Path $last[0].FullName 'accepted.txt')) { return $null }
    $hasLogs = @(Get-ChildItem -LiteralPath $last[0].FullName -Filter 'check*.log' -File).Count -gt 0
    if (-not $hasLogs -and -not (Test-Path -LiteralPath (Join-Path $last[0].FullName 'selfcheck-after.norm.txt'))) { return $null }
    return [pscustomobject]@{ Dir = $last[0]; Verdict = $verdict }
}

function Confirm-AcceptFromMenu {
    # Показать, что именно станет известным, и переспросить перед записью эталона.
    param($Run)
    $runName = $Run.Dir.Name
    $red = ([string]$Run.Verdict.verdict -eq 'RED')
    $newLines = Get-RunNewLines -RunPath $Run.Dir.FullName
    $more = @('Станет известным и больше не будет красить прогоны:')
    if ($newLines.Count -gt 0) { $more += @($newLines | ForEach-Object { '  ' + $_ }) } else { $more += '  новых записей в файлах *.new.txt нет (принимается состояние базы после прогона)' }
    $more += 'Ошибку обмена R1 и «обмен сломан до загрузки» эталон не прячет.'
    $kind = 'warn'
    if ($red) {
        $kind = 'bad'
        $more += 'Прогон КРАСНЫЙ: принимай, только если разобрал ошибки и они допустимы (например, были в базе и раньше).'
    }
    Show-UiTitle -Text ('Принять новое прогона {0} ({1}) в эталон' -f $runName, (Get-RunListText $Run.Verdict)) -Kind $kind -More $more
    $yesText = 'Принять в эталон'
    if ($red) { $yesText = 'Принять, хотя прогон красный' }
    $sure = Confirm-Ui -Question ('Принять новое прогона {0} в эталон? Что внутри - report.txt и *.new.txt в папке прогона.' -f $runName) -Yes $yesText -No 'Не принимать'
    return ($sure -eq $true)
}

function Show-RecentRuns {
    # Последние прогоны: вердикт, комплект, решение; по любому - итог, разбор, папка, файл обновления, прежние версии.
    $runsRootMenu = Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))
    while ($true) {
        $runs = @()
        if (Test-Path -LiteralPath $runsRootMenu) {
            $runs = @(Get-ChildItem -LiteralPath $runsRootMenu -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } |
                Sort-Object Name -Descending | Select-Object -First 30)
        }
        if ($runs.Count -eq 0) { Write-Host '  Прогонов нет.'; return }
        $rows = @()
        $labels = @()
        foreach ($run in $runs) {
            $verdict = $null
            $verdictFile = Join-Path $run.FullName 'verdict.json'
            if (Test-Path -LiteralPath $verdictFile) {
                try { $verdict = (Get-Content -LiteralPath $verdictFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { $verdict = $null }
            }
            if (-not (Get-UiField $verdict 'verdict' '')) { $verdict = $null }
            $rows += [pscustomobject]@{ Dir = $run; Verdict = $verdict }
            $acceptedMark = ''
            if (Test-Path -LiteralPath (Join-Path $run.FullName 'accepted.txt')) { $acceptedMark = ' · принят в эталон' }
            # ** Хлебников С.Ю. 20261120 Выпущен в рабочую (released.txt пишет deploy): с отклонением - если несмотря на гейт.
            $releasedFile = Join-Path $run.FullName 'released.txt'
            if (Test-Path -LiteralPath $releasedFile) {
                $releasedLast = @([System.IO.File]::ReadAllLines($releasedFile, [System.Text.Encoding]::UTF8) | Where-Object { $_ } | Select-Object -Last 1)
                if ($releasedLast.Count -gt 0 -and ([string]$releasedLast[0]).Contains("riskAccepted=1")) { $acceptedMark += ' · выпущен с отклонением' }
                else { $acceptedMark += ' · выпущен' }
            }
            # ** Хлебников С.Ю. 20261120 конец
            $resumeMark = ''
            if ($null -ne $verdict) {
                $resumeInfo = Get-UiField $verdict 'resume' $null
                if ($null -ne $resumeInfo) { $resumeMark = (' · ↻ продолжение {0}' -f (Get-UiField $resumeInfo 'from' '')) }
            }
            $labels += ('{0}  {1}{2}{3}' -f $run.Name, (Get-RunListText $verdict), $resumeMark, $acceptedMark)
        }
        $index = Select-UiOne -Header 'Последние прогоны' -Items $labels
        if ($index -lt 0) { return }
        $row = $rows[$index]
        $runPath = $row.Dir.FullName

        while ($true) {
            $summaryFile = Join-Path $runPath 'summary.txt'
            $reportFile = Join-Path $runPath 'report.txt'
            $kind = 'info'
            if ($null -ne $row.Verdict) {
                $code = [string]$row.Verdict.verdict
                if ($code -eq 'GREEN') { $kind = 'ok' } elseif ($code -eq 'YELLOW') { $kind = 'warn' } elseif ($code -eq 'RED') { $kind = 'bad' }
            }
            $short = New-Object System.Collections.Generic.List[string]
            if ($null -eq $row.Verdict) {
                $logFile = Join-Path $runPath 'run.log'
                if (Test-Path -LiteralPath $logFile -PathType Leaf) {
                    $reasonLine = Get-Content -LiteralPath $logFile -Encoding UTF8 -Tail 40 -ErrorAction SilentlyContinue |
                        Where-Object { $_ -match '^\d{2}:\d{2}:\d{2} Остановлено: ' } | Select-Object -Last 1
                    if ($reasonLine) { $short.Add($reasonLine.Substring(9)) }
                    $short.Add(('Журнал прогона — {0}' -f $logFile))
                } else { $short.Add('Журнал run.log недоступен.') }
            }
            if (Test-Path -LiteralPath $reportFile) {
                $inShort = $false
                foreach ($line in @([System.IO.File]::ReadAllLines($reportFile, [System.Text.Encoding]::UTF8))) {
                    if ($line -eq 'КОРОТКО') { $inShort = $true; continue }
                    if ($inShort) { if ([string]::IsNullOrWhiteSpace($line)) { break }; $short.Add($line.Trim()) }
                }
            }
            Show-UiTitle -Text ('Прогон {0}: {1}' -f $row.Dir.Name, (Get-RunListText $row.Verdict)) -Kind $kind -More $short.ToArray()

            $updateFiles = @(Get-RunUpdateFiles -RunPath $runPath -Verdict $row.Verdict)
            $beforeFiles = @()
            $beforeDir = Join-Path $runPath 'before'
            if (Test-Path -LiteralPath $beforeDir) { $beforeFiles = @(Get-ChildItem -LiteralPath $beforeDir -Filter '*.cfe' -File | ForEach-Object { $_.FullName }) }
            $actions = New-Object System.Collections.Generic.List[object]
            $actions.Add([pscustomobject]@{ Key = 'summary'; Label = 'Итог по шагам (summary.txt)' })
            if (Test-Path -LiteralPath $reportFile) { $actions.Add([pscustomobject]@{ Key = 'report'; Label = 'Разбор целиком (report.txt)' }) }
            $actions.Add([pscustomobject]@{ Key = 'folder'; Label = 'Открыть папку прогона' })
            if ($updateFiles.Count -gt 0) { $actions.Add([pscustomobject]@{ Key = 'update'; Label = ('Вытащить файл обновления в inbox: ' + (@($updateFiles | ForEach-Object { Split-Path -Leaf $_ }) -join '; ')) }) }
            if ($beforeFiles.Count -gt 0) { $actions.Add([pscustomobject]@{ Key = 'before'; Label = ('Вытащить прежние версии в inbox: ' + (@($beforeFiles | ForEach-Object { Split-Path -Leaf $_ }) -join '; ')) }) }
            $acceptable = Get-AcceptableRun
            $canAccept = ($null -ne $acceptable -and $acceptable.Dir.FullName -eq $runPath)
            if ($canAccept) { $actions.Add([pscustomobject]@{ Key = 'accept'; Label = 'Принять новое этого прогона в эталон (станет известным)' }) }
            $resumeTarget = Get-ResumeTargetDir
            if ($resumeTarget -and [System.IO.Path]::GetFullPath($resumeTarget).TrimEnd('\') -eq [System.IO.Path]::GetFullPath($runPath).TrimEnd('\') -and (Get-ResumeMenuHint $resumeTarget)) {
                $actions.Add([pscustomobject]@{ Key = 'resume'; Label = 'Продолжить прогон с упавшего шага…' })
            }
            $actions.Add([pscustomobject]@{ Key = 'back'; Label = 'Назад к списку' })
            $notes = @()
            if (Test-Path -LiteralPath (Join-Path $runPath 'accepted.txt')) { $notes += 'новое этого прогона уже принято в эталон' }
            elseif (-not $canAccept -and $null -ne $row.Verdict -and @('YELLOW', 'RED') -contains [string]$row.Verdict.verdict) {
                $notes += 'в эталон принимается только последний прогон, комплект которого не откатывали'
            }
            if ($updateFiles.Count -eq 0) { $notes += 'файла обновления у прогона нет' }
            $picked = Select-UiOne -Header 'Что сделать' -Items @($actions | ForEach-Object { $_.Label }) -Notes $notes
            if ($picked -lt 0 -or $actions[$picked].Key -eq 'back') { break }
            switch ($actions[$picked].Key) {
                'summary' {
                    if (Test-Path -LiteralPath $summaryFile) { Show-UiPager -Lines @([System.IO.File]::ReadAllLines($summaryFile, [System.Text.Encoding]::UTF8)) -Header ('summary.txt, прогон ' + $row.Dir.Name) }
                    else { Write-Host '  Итог по шагам недоступен. Подробности — в run.log этого прогона.' -ForegroundColor Yellow }
                }
                'report' { Show-UiPager -Lines @([System.IO.File]::ReadAllLines($reportFile, [System.Text.Encoding]::UTF8)) -Header ('report.txt, прогон ' + $row.Dir.Name) }
                'folder' { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $runPath) }
                'accept' { Invoke-AcceptBaseline -RunPath $acceptable.Dir.FullName -AskKeepFailures -MenuRun $acceptable }
                'resume' {
                    # Продолжение выбрано - карточка и список закрываются, гейт идёт продолжать (запрос - в $script:ResumeRequest).
                    $script:ResumeRequest = Read-MenuResumeRequest -Dir $runPath
                    if ($null -ne $script:ResumeRequest) { return }
                }
                'update' {
                    $target = Copy-RunFiles -Sources $updateFiles -FolderName ('из_прогона_' + $row.Dir.Name)
                    Write-Host ("  Скопировал в {0}" -f $target) -ForegroundColor Green
                }
                'before' {
                    $target = Copy-RunFiles -Sources $beforeFiles -FolderName ('прежние_из_прогона_' + $row.Dir.Name)
                    Write-Host ("  Скопировал в {0}" -f $target) -ForegroundColor Green
                }
            }
            # Действие что-то вывело (не окно просмотра и не папка) - сначала посмотреть, потом снова карточка.
            if (@('accept', 'update', 'before') -contains $actions[$picked].Key -or ($actions[$picked].Key -eq 'summary' -and -not (Test-Path -LiteralPath $summaryFile))) {
                Wait-UiAcknowledge -Label 'Вернуться к прогону'
            }
        }
    }
}

#region Продолжение прогона с упавшего шага

# Продолжение - новый прогон. Этапы до выбранного он берёт готовыми из прежнего прогона цепочки: шаги с их итогами
# и файлами, сведения о комплекте. Выбранный этап и всё после него выполняются заново. Подготовка базы, загрузка
# тестовых расширений и вердикт - всегда заново. «До» (самопроверка до загрузки, прежние версии расширений, копия
# эталона перед загрузкой) - всегда от первого прогона цепочки: снимать их заново с базы, в которой уже стоит
# комплект, нельзя. Ночной прогон и deploy ничего не продолжают.
$script:ResumePhases = @('before', 'backup', 'load', 'checks', 'canary', 'actions', 'dumps', 'selfcheck', 'unittests')
$script:ResumePhaseTitles = @{
    before = 'Самопроверка до загрузки'; backup = 'Сохранение текущих версий'; load = 'Загрузка комплекта'
    checks = 'Проверки конфигуратором'; canary = 'Канареечный вход'; actions = 'Действия после обновления'
    dumps = 'Выгрузка расширений и правила обмена'; selfcheck = 'Самопроверка после загрузки'; unittests = 'Модульные тесты'
}
# Этапы, итог которых зависит от того, что стоит в базе: готовыми их можно взять, только если база с тех пор та же.
$script:ResumeBasePhases = @('checks', 'canary', 'actions', 'dumps', 'selfcheck', 'unittests')
# Файлы этапа в папке прогона (маски имён): при продолжении копируются из прежнего прогона вместе с шагами - по ним
# строится разбор прогона и принимается эталон.
$script:ResumePhaseFiles = @{
    before = @('selfcheck-before*'); backup = @('backup_*.log')
    load = @('load_*.log', 'update_*.log', 'build_*.log', 'sessions_*.txt', 'epf')
    checks = @('check*'); canary = @('canary_*'); actions = @('actions*'); dumps = @('dump_*.log', 'exchange-rules.*')
    selfcheck = @('selfcheck-after*', 'exchange-compare.txt', 'exchange-set.txt', 'coverage*.txt', 'metrics-slow.txt')
    unittests = @('unittests*')
}
# Этап, к которому относятся шаги, которые сейчас пишутся (Add-StepResult): по нему продолжение берёт шаги готовыми.
$script:StepPhase = ''
# Шаги по ходу прогона, строкой JSON на шаг (steps.jsonl): если прогон оборвался до вердикта, шаги берутся отсюда.
$script:StepsLogPath = ''
# Сведения этого прогона для продолжения (resume.json): этапы, комплект, «до» цепочки.
$script:RunState = $null
# Этот прогон - продолжение: прежний прогон, с какого этапа, что берётся готовым.
$script:ResumeRun = $null
# Что выбрали в меню или ключом -Resume: план и этап.
$script:ResumeRequest = $null
# Комплект продолжения: обновления прежнего прогона (или новые из inbox для тех же имён).
$script:ResumeKitFound = @()
# Папка действий после обновления прежнего прогона: продолжение выполняет те же действия.
$script:ResumeActionsDir = ''

function ConvertTo-ResumeText {
    # Значение настройки строкой, одинаковой при каждом чтении config.psd1: ключи таблиц - по алфавиту,
    # пустой список - как не заданная настройка.
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($key in @($Value.Keys | ForEach-Object { [string]$_ } | Sort-Object)) { $parts.Add(('{0}={1}' -f $key, (ConvertTo-ResumeText $Value[$key]))) }
        return '{' + ($parts -join ';') + '}'
    }
    if ($Value -is [System.Array]) {
        if (@($Value).Count -eq 0) { return '' }
        return '[' + ((@($Value) | ForEach-Object { ConvertTo-ResumeText $_ }) -join ',') + ']'
    }
    return [string]$Value
}

function Get-ResumeFileStamp {
    # Хеш файла обработки (самопроверка, канарейка): по нему видно, что её пересобрали.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'нет файла' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-GateActionsStamp {
    # Отпечаток папки действий (имена и содержимое файлов): по нему продолжение видит, что действия поменялись.
    param([string]$Dir)
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return 'нет действий' }
    $parts = @(Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Extension -ieq '.bsl' -or $_.Name -ieq 'dependencies.json' } | Sort-Object Name | ForEach-Object {
            '{0}={1}' -f $_.Name, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash })
    if ($parts.Count -eq 0) { return 'нет действий' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    return [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($parts -join "`n")))).Replace('-', '')
}

function Get-PhaseInputs {
    # От чего, кроме базы, зависит итог этапа: настройки, ключи запуска, файлы обработок. Изменилось что-то из этого -
    # этап готовым не берётся. Значения - строками.
    param([string]$Phase)
    $keys = @()
    $files = [ordered]@{}
    $flags = [ordered]@{}
    $selfCheckKeys = @('RunSelfCheck', 'SelfCheckDocs', 'SelfCheckForms', 'SelfCheckPost', 'SelfCheckSkipDocs', 'SelfCheckNotOlder', 'ExchangeMode', 'ExchangeQueuePerType', 'ExchangeQueueTotal')
    $selfCheckFile = Resolve-RootPath ([string](Get-Setting $cfg 'SelfCheckEpf' 'tools\ВыполнитьПослеОбновления.epf'))
    switch ($Phase) {
        'load' { $keys = @('ProcessingAllForms') }
        'before' { $keys = $selfCheckKeys; $files['SelfCheckEpf'] = $selfCheckFile; $flags['-SkipSelfCheck'] = [bool]$SkipSelfCheck }
        'checks' {
            $keys = @('CheckOnly', 'RunCheckConfig', 'CheckConfigFlags', 'RunCheckModules', 'CheckModulesFlags', 'RunCheckCanApply')
            $flags['-SkipChecks'] = [bool]$SkipChecks
        }
        'canary' {
            $keys = @('CanaryUsers', 'CanaryWaitSec')
            if ($cfg.ContainsKey('PriorityCanaryUsers')) {
                $keys += 'PriorityCanaryUsers'
                $flags['Режимы входа'] = (@(Get-GateCanaryProfiles $cfg | ForEach-Object { $_.Mode }) -join ',')
            }
            $files['CanaryEpf'] = Resolve-RootPath ([string](Get-Setting $cfg 'CanaryEpf' 'tools\Канарейка.epf'))
            $flags['-SkipCanary'] = [bool]$SkipCanary
        }
        'dumps' { $keys = @('Extensions', 'ExchangeRules', 'ExchangeRuleExceptions', 'ContractorExtensions', 'Coverage') }
        'selfcheck' {
            $keys = @($selfCheckKeys) + @('SnapshotMasks', 'Coverage')
            $files['SelfCheckEpf'] = $selfCheckFile
            $flags['-SkipSelfCheck'] = [bool]$SkipSelfCheck
        }
        'unittests' { $keys = @('UnitTestExtensions', 'UnitTestEngine', 'RunUnitTests') }
        'actions' {
            $keys = @('ActionsRegister', 'HistoryRegister')
            # Папка ещё не выбрана (меню продолжения) - та, что будет: -ActionsDir или папка прежнего прогона.
            $actionsDirNow = $script:GateActionsDir
            if (-not $actionsDirNow -and $ActionsDir) { $actionsDirNow = Resolve-RootPath $ActionsDir }
            if (-not $actionsDirNow) { $actionsDirNow = $script:PlanActionsDir }
            $flags['действия'] = Get-GateActionsStamp $actionsDirNow
        }
    }
    $inputs = [ordered]@{}
    foreach ($key in $keys) { $inputs[$key] = ConvertTo-ResumeText (Get-Setting $cfg $key $null) }
    foreach ($name in @($files.Keys)) { $inputs[$name] = 'файл ' + (Get-ResumeFileStamp $files[$name]) }
    foreach ($name in @($flags.Keys)) { $inputs[$name] = [string]$flags[$name] }
    return $inputs
}

function Compare-PhaseInputs {
    # Какие настройки этапа изменились с прежнего прогона (имена). Сведений о настройках нет - так и сказано.
    param($Before, $Now)
    $changed = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Before) { $changed.Add('нет сведений о настройках'); return , $changed.ToArray() }
    foreach ($key in @($Now.Keys)) {
        $old = Get-UiField $Before ([string]$key) $null
        if ($null -eq $old -or [string]$old -ne [string]$Now[$key]) { $changed.Add([string]$key) }
    }
    return , $changed.ToArray()
}

function Get-KitSourceHash {
    # Отпечаток обновления комплекта: хеш файла (.cfe, .epf, .erf) или каталога выгрузки. По нему продолжение видит,
    # что обновление другое и загрузку надо повторить.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return '' }
    if (Test-Path -LiteralPath $Path -PathType Leaf) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $hash = [string](Get-UtDirHash $Path)
    if ($hash) { return $hash }
    # Каталог выгрузки обработки (Configuration.xml в нём нет): пути и содержимое файлов как есть.
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $buffer = New-Object System.IO.MemoryStream
    foreach ($file in @(Get-UtFiles $Path | Sort-Object { $_.Rel })) {
        $nameBytes = [System.Text.Encoding]::UTF8.GetBytes($file.Rel + "`n")
        $buffer.Write($nameBytes, 0, $nameBytes.Length)
        $bytes = [System.IO.File]::ReadAllBytes($file.Full)
        $buffer.Write($bytes, 0, $bytes.Length)
    }
    return (-join @($sha.ComputeHash($buffer.ToArray()) | ForEach-Object { $_.ToString('x2') }))
}

function Read-BaseExtensions {
    # Расширения базы из сведений самопроверки (info.txt, строки «ext=Имя|Версия|Состояние|Хеш-сумма»):
    # имя -> «версия|состояние|хеш». Тестовые расширения и движок тестов не в счёт: их гейт грузит сам в каждом
    # прогоне. $null - сведений нет или они записаны не целиком (нет строки fingerprint=).
    # Основная конфигурация (config=) и платформа (platform=) - тоже: от них зависят проверки, и продолжение с
    # другой типовой или платформой готовыми их брать не должно (#13). Ключи в скобках - не расширения.
    param([string]$InfoFile)
    if (-not $InfoFile -or -not (Test-Path -LiteralPath $InfoFile)) { return $null }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($InfoFile, [System.Text.Encoding]::UTF8)) } catch { return $null }
    $skip = @(@($unitTestExtensions) + @($unitTestEngine) | Where-Object { $_ })
    $complete = $false
    $map = [ordered]@{}
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith('fingerprint=', [System.StringComparison]::Ordinal)) { $complete = $true }
        if ($clean.StartsWith('config=', [System.StringComparison]::Ordinal) -and $clean.Length -gt 7) { $map['(основная конфигурация)'] = $clean.Substring(7).Trim(); continue }
        if ($clean.StartsWith('platform=', [System.StringComparison]::Ordinal) -and $clean.Length -gt 9) { $map['(платформа)'] = $clean.Substring(9).Trim(); continue }
        if (-not $clean.StartsWith('ext=', [System.StringComparison]::Ordinal)) { continue }
        $parts = $clean.Substring(4).Split('|')
        $name = $parts[0].Trim()
        if (-not $name -or @($skip | Where-Object { $_ -ieq $name }).Count -gt 0) { continue }
        $map[$name] = (@($parts | Select-Object -Skip 1) -join '|')
    }
    if (-not $complete) { return $null }
    return $map
}

function Compare-BaseExtensions {
    # Что в расширениях базы не так, как было: строки для человека. Пусто - то же самое.
    param($Expected, $Actual)
    $diff = New-Object System.Collections.Generic.List[string]
    foreach ($name in @($Expected.Keys)) {
        if (-not $Actual.Contains($name)) { $diff.Add(('{0}: в базе больше нет' -f $name)); continue }
        if ([string]$Actual[$name] -eq [string]$Expected[$name]) { continue }
        $old = ([string]$Expected[$name]).Split('|')
        $new = ([string]$Actual[$name]).Split('|')
        if ($old[0] -ne $new[0]) { $diff.Add(('{0}: версия {1} -> {2}' -f $name, $old[0], $new[0])) }
        elseif ($old.Count -gt 1 -and $new.Count -gt 1 -and $old[1] -ne $new[1]) { $diff.Add(('{0}: {1} -> {2}' -f $name, $old[1], $new[1])) }
        else { $diff.Add(('{0}: изменено - версия та же ({1}), хеш-сумма другая (загружали заново или правили в конфигураторе)' -f $name, $old[0])) }
    }
    foreach ($name in @($Actual.Keys)) { if (-not $Expected.Contains($name)) { $diff.Add(('{0}: новое в базе' -f $name)) } }
    return , $diff.ToArray()
}

function Read-RunRecord {
    # Прогон для продолжения: resume.json (этапы и комплект), verdict.json, шаги (из verdict.json, а если прогон
    # оборвался до вердикта - из steps.jsonl) и отметка «принят в эталон».
    param([string]$Dir)
    $record = [pscustomobject]@{ Dir = $Dir; Name = (Split-Path -Leaf $Dir); State = $null; Verdict = $null; Steps = @(); Accepted = $false }
    foreach ($pair in @(@('State', 'resume.json'), @('Verdict', 'verdict.json'))) {
        $file = Join-Path $Dir $pair[1]
        if (-not (Test-Path -LiteralPath $file)) { continue }
        try { $record.($pair[0]) = [System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json } catch { }
    }
    if ($null -ne $record.Verdict) { $record.Steps = @(Get-UiField $record.Verdict 'steps' @()) }
    else {
        $stepsFile = Join-Path $Dir 'steps.jsonl'
        if (Test-Path -LiteralPath $stepsFile) {
            $list = New-Object System.Collections.Generic.List[object]
            foreach ($line in [System.IO.File]::ReadAllLines($stepsFile, [System.Text.Encoding]::UTF8)) {
                $clean = $line.TrimStart([char]0xFEFF).Trim()
                if (-not $clean) { continue }
                try { $list.Add(($clean | ConvertFrom-Json)) } catch { }
            }
            $record.Steps = $list.ToArray()
        }
    }
    $record.Accepted = (Test-Path -LiteralPath (Join-Path $Dir 'accepted.txt'))
    return $record
}

function Get-LastRunDir {
    # Последний прогон в папке прогонов (по имени - времени). Пусто - прогонов нет.
    $root = Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))
    if (-not (Test-Path -LiteralPath $root)) { return '' }
    $last = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending | Select-Object -First 1)
    if ($last.Count -eq 0) { return '' }
    return $last[0].FullName
}

function Get-ResumeTargetDir {
    # Какой прогон можно продолжить: последний. Продолжение, которое оборвалось, ничего не сделав (отменили на
    # подготовке базы или на проверке базы), не в счёт: тогда продолжается прогон, который продолжали.
    $dir = Get-LastRunDir
    for ($guard = 0; $dir -and $guard -lt 50; $guard++) {
        $record = Read-RunRecord $dir
        if ($null -eq $record.State -or $null -ne $record.Verdict) { return $dir }
        $from = [string](Get-UiField $record.State 'from' '')
        $phases = Get-UiField $record.State 'phases' $null
        $phaseCount = 0
        if ($null -ne $phases) { $phaseCount = @($phases.PSObject.Properties).Count }
        if (-not $from -or $phaseCount -gt 0) { return $dir }
        $previous = Join-Path (Split-Path -Parent $dir) $from
        if (-not (Test-Path -LiteralPath $previous)) { return $dir }
        $dir = $previous
    }
    return $dir
}

function New-MenuItem {
    # Пункт меню гейта: Key - что делать (строка таблицы $menuSlots), Label - подпись, она не меняется; Hint -
    # переменное и подробности, их показывают серым рядом с подписью.
    param([string]$Key, [string]$Label, [string]$Hint = '')
    return [pscustomobject]@{ Key = $Key; Label = $Label; Hint = $Hint }
}

function Get-DeployResumeMenuHint {
    # Здесь читаем только журнал. Проверка целевой базы и права продолжить выполняются в deploy.ps1 под блокировкой.
    param([string]$Dir, [string]$BaseName)
    if (-not $BaseName -or -not [IO.Directory]::Exists($Dir)) { return '' }
    foreach ($dirInfo in @(Get-ChildItem -LiteralPath $Dir -Directory | Where-Object Name -match '^\d{8}-\d{6}$' | Sort-Object Name -Descending)) {
        $path = Join-Path $dirInfo.FullName 'deploy.json'
        if (-not [IO.File]::Exists($path)) {
            if ([IO.File]::Exists((Join-Path $dirInfo.FullName 'summary.txt'))) { return '' }
            continue
        }
        try { $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { return '' }
        if ((Get-UiField $record 'base' '') -ine $BaseName) { continue }
        $outcome = Get-UiField $record 'outcome' ''
        $label = switch ($outcome) {
            'actionsFailed' { 'действия после обновления' }
            'checksFailed' { 'проверки после обновления' }
            'updated' {
                if ((Get-UiField $record 'mode' '') -notin @('rollback','asis') -and
                    ((Get-UiField $record 'pendingStep' '') -eq 'checks' -or
                    @(Get-UiField $record 'light' @() | Where-Object status -eq 'FAIL').Count)) { 'проверки после обновления' }
            }
            'failed' { 'сверить последнюю запись выпуска' }
            'inProgress' { 'сверить состояние незавершённой установки' }
            'interrupted' { 'сверить состояние прерванной установки' }
        }
        if ($label) { return ("{0} · {1}" -f $dirInfo.Name, $label) }
        if ($outcome -eq 'updated' -and (Get-UiField $record 'mode' '') -eq 'epf' -and
            -not (Get-UiField $record 'resumeOf' '') -and @(Get-UiField $record 'processings' @()).Count -gt 0 -and
            @(Get-UiField $record 'extensions' @()).Count -eq 0) { continue }
        return ''
    }
    return ''
}

function Get-ResumeMenuHint {
    # Пояснение пункта меню «Продолжить прогон с упавшего шага»: какой прогон и чем кончился. Пункт есть, если
    # последний прогон этой базы не зелёный и записан гейтом с продолжением; пусто - пункта нет. Можно ли на самом
    # деле и с какого шага, считает Get-ResumePlan, когда пункт выбран.
    param([string]$Dir)
    if (-not $Dir) { return '' }
    $record = Read-RunRecord $Dir
    if ($null -eq $record.State -or [string](Get-UiField $record.State 'baseKey' '') -ne $baseKey) { return '' }
    if ($null -ne $record.Verdict) {
        if ([string](Get-UiField $record.Verdict 'verdict' '') -eq 'GREEN') { return '' }
        if ([string](Get-UiField $record.Verdict 'kitDecision' '') -eq 'rollbackFailed') { return '' }
    }
    return ('{0} ({1})' -f $record.Name, (Get-RunListText $record.Verdict))
}

function Get-InboxList {
    # Обновления в inbox сейчас (Add-InboxItems).
    $list = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $inboxDir) { Add-InboxItems -Dir $inboxDir -Depth 0 -Items $list }
    return , $list.ToArray()
}

function Get-ResumePhaseTitle {
    param([string]$Phase, [bool]$WithKit)
    if ($Phase -eq 'selfcheck' -and -not $WithKit) { return 'Самопроверка' }
    return [string]$script:ResumePhaseTitles[$Phase]
}

function Resolve-ResumeKitSource {
    # Обновление комплекта прежнего прогона для продолжения. Есть в inbox новое для того же расширения (или
    # обработки) - берётся оно, самое свежее, и загрузка идёт заново. Нет - прежний файл: по его пути, а если его
    # перенесли из inbox в папку прогона - оттуда.
    param($Entry, [string]$PrevDir, $InboxList, [bool]$Processing)
    $name = [string](Get-UiField $Entry 'name' '')
    $kind = [string](Get-UiField $Entry 'kind' '')
    $path = [string](Get-UiField $Entry 'path' '')
    $inboxItem = [string](Get-UiField $Entry 'inboxItem' '')
    # ** Хлебников С.Ю. 20261124 В прежнем прогоне path мог содержать короткое имя Windows, а inboxItem полное.
    if ($path) { $path = [IO.Path]::GetFullPath($path).TrimEnd('\') }
    if ($inboxItem) { $inboxItem = [IO.Path]::GetFullPath($inboxItem).TrimEnd('\') }
    # ** Хлебников С.Ю. 20261124 конец
    $prevHash = [string](Get-UiField $Entry 'hash' '')
    $current = ''
    if ($path -and (Test-Path -LiteralPath $path)) { $current = $path }
    elseif ($inboxItem -and $path -and ($path -eq $inboxItem -or $path.StartsWith($inboxItem + '\', [System.StringComparison]::OrdinalIgnoreCase))) { # ** Хлебников С.Ю. 20261124
        $moved = Join-Path (Join-Path $PrevDir 'inbox') ((Split-Path -Leaf $inboxItem) + $path.Substring($inboxItem.Length))
        $ref = [string](Get-UiField $Entry 'targetRef' '')
        if ($Processing -and $ref -match '^[a-fA-F0-9-]{36}$') {
            $scoped = Join-Path (Join-Path (Join-Path $PrevDir 'inbox') $ref) (Split-Path -Leaf $moved)
            if (Test-Path -LiteralPath $scoped) { $moved = $scoped }
        }
        if (Test-Path -LiteralPath $moved) { $current = $moved }
    }
    $kinds = @('cfe', 'files')
    if ($Processing) { $kinds = @('epf', 'epfdir') }
    $candidates = @($InboxList | Where-Object {
            $_.Usable -and $kinds -contains $_.Kind -and @($_.Names).Count -eq 1 -and [string]@($_.Names)[0] -ieq $name -and $_.Path -ne $current })
    if ($Processing) {
        # ** Хлебников С.Ю. 20261124 Идентичность адресной поставки сохраняется и при повторе.
        $savedRef = [string](Get-UiField $Entry 'targetRef' '')
        $savedGuard = [string](Get-UiField $Entry 'expectedTargetHash' '')
        if ($current -and (Test-Path -LiteralPath ($current + '.gate.json'))) {
            $proof = [IO.File]::ReadAllText($current + '.gate.json') | ConvertFrom-Json
            $ref = [string](Get-UiField $proof 'ref' '')
            $guard = [string](Get-UiField $proof 'expectedTargetHash' '')
            if (($savedRef -and $ref -ne $savedRef) -or ($savedGuard -and ($guard -ne $savedGuard -or [string]$proof.sha256 -ne [string]$Entry.expectSha256))) {
                throw ("Изменились ссылка, файл или условие записи {0}, повторите сравнение" -f $name)
            }
            $savedRef = $ref
            $savedGuard = $guard
        } elseif ($savedGuard -and $current) { throw ("Утеряна ссылка и условие записи {0}, повторите сравнение" -f $name) }
        $candidates = @($candidates | Where-Object {
            $proof = $_.Path + '.gate.json'
            $ref = ''
            $guard = ''
            if (Test-Path -LiteralPath $proof) {
                $target = [IO.File]::ReadAllText($proof) | ConvertFrom-Json
                $ref = [string](Get-UiField $target 'ref' '')
                $guard = [string](Get-UiField $target 'expectedTargetHash' '')
            }
            $ref -eq $savedRef -and (-not $savedGuard -or $guard)
        })
    }
    $source = [pscustomobject]@{ Name = $name; Kind = $kind; Path = $current; InboxItem = ''; Hash = ''; PrevHash = $prevHash; Changed = $false; Missing = $false; Note = '' }
    if ($candidates.Count -gt 0) {
        $replacement = @($candidates | Sort-Object { (Get-Item -LiteralPath $_.Path).LastWriteTime } -Descending)[0]
        $source.Kind = [string]$replacement.Kind
        $source.Path = [string]$replacement.Path
        $source.InboxItem = [string]$replacement.Path
        $source.Hash = Get-KitSourceHash $source.Path
        $source.Changed = ($source.Hash -ne $prevHash)
        if ($source.Changed) { $source.Note = ('{0}: новое из inbox ({1}) - загрузка заново' -f $name, $replacement.Relative) }
        else { $source.Note = ('{0}: в inbox тот же файл, что в прогоне ({1})' -f $name, $replacement.Relative) }
        return $source
    }
    if (-not $current) {
        $source.Missing = $true
        $source.Note = ('{0}: файла обновления больше нет ({1})' -f $name, $path)
        return $source
    }
    if ($inboxItem -and $current -eq $path -and (Test-Path -LiteralPath $inboxItem)) { $source.InboxItem = $inboxItem }
    $source.Hash = Get-KitSourceHash $current
    $source.Changed = [bool]($prevHash -and $source.Hash -ne $prevHash)
    if ($source.Changed) { $source.Note = ('{0}: файл {1} изменился после прогона - загрузка заново' -f $name, $current) }
    else { $source.Note = ('{0}: тот же файл, что в прогоне ({1})' -f $name, (Split-Path -Leaf $current)) }
    return $source
}

function Get-ResumePlan {
    # Можно ли продолжить прогон и с какого этапа. Rows - этапы прогона по порядку: шаги, можно ли начать отсюда и
    # почему нельзя, нужна ли проверка базы (Strict - готовыми берутся шаги после загрузки; Info - готовой берётся
    # только загрузка). Default - с какого этапа продолжать: первый упавший или невыполненный.
    param([string]$Dir, $InboxList)
    $plan = [pscustomobject]@{
        Ok = $false; Reason = ''; Dir = $Dir; Name = (Split-Path -Leaf $Dir); Record = $null; Rows = @(); Default = ''
        Sources = @(); Notes = @(); Target = $null; Decision = ''; WithKit = $false; Touched = $false; Root = ''
    }
    $record = Read-RunRecord $Dir
    $plan.Record = $record
    $state = $record.State
    if ($null -eq $state) { $plan.Reason = 'прогон сделан версией гейта без продолжения (в папке нет resume.json): только новый прогон'; return $plan }
    if ([string](Get-UiField $state 'baseKey' '') -ne $baseKey) { $plan.Reason = ('прогон другой базы ({0})' -f (Get-UiField $state 'baseKey' '')); return $plan }
    $targetDir = Get-ResumeTargetDir
    if (-not $targetDir -or [System.IO.Path]::GetFullPath($targetDir).TrimEnd('\') -ne [System.IO.Path]::GetFullPath($Dir).TrimEnd('\')) {
        $plan.Reason = 'продолжить можно только последний прогон: после этого были другие'
        return $plan
    }
    $plan.Root = [string](Get-UiField $state 'root' $plan.Name)
    $verdictCode = ''
    $decision = ''
    if ($null -ne $record.Verdict) {
        $verdictCode = [string](Get-UiField $record.Verdict 'verdict' '')
        $decision = [string](Get-UiField $record.Verdict 'kitDecision' '')
    }
    $plan.Decision = $decision
    if ($verdictCode -eq 'GREEN') { $plan.Reason = 'прогон зелёный: продолжать нечего'; return $plan }
    if ($decision -eq 'rollbackFailed') { $plan.Reason = 'откат комплекта после прогона прошёл не полностью, база в промежуточном состоянии: только новый прогон'; return $plan }

    # Комплект: те же расширения и обработки, что в прогоне; новое в inbox для того же имени - вместо прежнего.
    $kitState = Get-UiField $state 'kit' $null
    $sources = New-Object System.Collections.Generic.List[object]
    $touchedCount = 0
    foreach ($entry in @(Get-UiField $kitState 'items' @())) {
        $sources.Add((Resolve-ResumeKitSource -Entry $entry -PrevDir $Dir -InboxList $InboxList -Processing $false))
        if ([bool](Get-UiField $entry 'touched' $false)) { $touchedCount++ }
    }
    foreach ($entry in @(Get-UiField $kitState 'processings' @())) {
        $sources.Add((Resolve-ResumeKitSource -Entry $entry -PrevDir $Dir -InboxList $InboxList -Processing $true))
        if ([bool](Get-UiField $entry 'touched' $false)) { $touchedCount++ }
    }
    $plan.Sources = $sources.ToArray()
    $missing = @($sources | Where-Object { $_.Missing })
    if ($missing.Count -gt 0) { $plan.Reason = ('нет обновления комплекта: ' + (@($missing | ForEach-Object { $_.Note }) -join '; ')); return $plan }
    $plan.WithKit = ($sources.Count -gt 0)
    $plan.Touched = ($touchedCount -gt 0 -and $decision -ne 'rolledBack')
    $changedKit = @($sources | Where-Object { $_.Changed })

    # С чем сравнивать базу: сведения самопроверки «после» (расширения после загрузки), иначе - проверка базы
    # прежнего продолжения.
    $plan.Target = Read-BaseExtensions (Join-Path $Dir 'selfcheck-after\try1\info.txt')
    if ($null -eq $plan.Target) { $plan.Target = Read-BaseExtensions (Join-Path $Dir 'resume-check\info.txt') }

    # Можно ли взять этап готовым и почему нельзя.
    $prevGate = [string](Get-UiField $state 'gateVersion' '')
    $script:PlanActionsDir = [string](Get-UiField $state 'actionsDir' '')
    $phasesState = Get-UiField $state 'phases' $null
    $reusable = @{}
    $why = @{}
    foreach ($phase in $script:ResumePhases) {
        $phaseState = Get-UiField $phasesState $phase $null
        $st = [string](Get-UiField $phaseState 'state' 'missing')
        $reason = ''
        if ($st -eq 'missing') { $reason = 'прогон до него не дошёл' }
        elseif ($st -eq 'skipped') { $reason = 'не выполнялся (пропущен после ошибки раньше)' }
        elseif ($st -eq 'failed') { $reason = 'не прошёл' }
        elseif ($st -eq 'na' -and -not $plan.WithKit -and @('before', 'backup', 'load') -contains $phase) { $reason = '' }
        else {
            $changedInputs = Compare-PhaseInputs (Get-UiField $phaseState 'inputs' $null) (Get-PhaseInputs $phase)
            if ($changedInputs.Count -gt 0) { $reason = ('изменились настройки: ' + ($changedInputs -join ', ')) }
            elseif ($st -ne 'na' -and $prevGate -ne $script:GateVersion -and @('before', 'backup') -notcontains $phase) { $reason = ('гейт обновлён ({0} -> {1})' -f $prevGate, $script:GateVersion) }
            elseif ($st -ne 'na' -and $phase -eq 'load' -and $changedKit.Count -gt 0) { $reason = ('в комплекте новое: ' + (@($changedKit | ForEach-Object { $_.Name }) -join ', ')) }
            elseif ($st -ne 'na' -and $decision -eq 'rolledBack' -and ($phase -eq 'load' -or $script:ResumeBasePhases -contains $phase)) { $reason = 'комплект после прогона откачен' }
        }
        $reusable[$phase] = ($reason -eq '')
        $why[$phase] = $reason
    }

    $rows = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $script:ResumePhases.Count; $i++) {
        $phase = $script:ResumePhases[$i]
        $st = [string](Get-UiField (Get-UiField $phasesState $phase $null) 'state' 'missing')
        if ($st -eq 'na') { continue }
        if (-not $plan.WithKit -and @('before', 'backup', 'load') -contains $phase) { continue }
        $steps = @($record.Steps | Where-Object { [string](Get-UiField $_ 'phase' '') -eq $phase })
        $blocker = ''
        $strict = $false
        $info = $false
        for ($j = 0; $j -lt $i; $j++) {
            $earlier = $script:ResumePhases[$j]
            if (-not $reusable[$earlier] -and -not $blocker) { $blocker = ('«{0}» готовым не взять: {1}' -f (Get-ResumePhaseTitle $earlier $plan.WithKit), $why[$earlier]) }
            $earlierState = [string](Get-UiField (Get-UiField $phasesState $earlier $null) 'state' 'missing')
            if ($earlierState -ne 'done') { continue }
            if ($script:ResumeBasePhases -contains $earlier) { $strict = $true }
            if ($earlier -eq 'load') { $info = $true }
        }
        if ($strict) { $info = $false }
        if (-not $blocker -and $plan.Touched -and @('before', 'backup') -contains $phase) {
            $blocker = ('в базе стоит комплект прогона {0}: «до» и прежние версии берутся только из первого прогона цепочки ({1})' -f $plan.Name, $plan.Root)
        }
        $rows.Add([pscustomobject]@{
                Phase = $phase; Index = $i; Title = (Get-ResumePhaseTitle $phase $plan.WithKit); Steps = $steps; State = $st
                Allowed = (-not $blocker); Reason = $blocker; Strict = $strict; Info = $info
            })
    }
    if ($rows.Count -eq 0) { $plan.Reason = 'в прогоне нет шагов, с которых можно начать'; return $plan }

    # С какого этапа по умолчанию: первый, где что-то упало или не выполнялось; нет такого - первый с замечаниями.
    # Новое в комплекте - не позже загрузки. Начать с него нельзя - ближайший раньше, с которого можно.
    $defaultRow = $null
    foreach ($row in $rows) {
        $failedHere = @($row.Steps | Where-Object { [string](Get-UiField $_ 'status' '') -eq 'FAIL' }).Count -gt 0
        if ($failedHere -or @('missing', 'skipped', 'failed') -contains $row.State) { $defaultRow = $row; break }
    }
    if ($null -eq $defaultRow) {
        foreach ($row in $rows) {
            if (@($row.Steps | Where-Object { @('WARN', 'SKIP') -contains [string](Get-UiField $_ 'status' '') }).Count -gt 0) { $defaultRow = $row; break }
        }
    }
    if ($null -eq $defaultRow) { $defaultRow = $rows[$rows.Count - 1] }
    $loadRow = @($rows | Where-Object { $_.Phase -eq 'load' })
    if ($changedKit.Count -gt 0 -and $loadRow.Count -gt 0 -and $loadRow[0].Index -lt $defaultRow.Index) { $defaultRow = $loadRow[0] }
    if (-not $defaultRow.Allowed) {
        $candidate = @($rows | Where-Object { $_.Allowed -and $_.Index -le $defaultRow.Index } | Select-Object -Last 1)
        if ($candidate.Count -eq 0) { $candidate = @($rows | Where-Object { $_.Allowed } | Select-Object -First 1) }
        if ($candidate.Count -eq 0) { $plan.Reason = ('продолжить не с чего: {0}' -f $defaultRow.Reason); $plan.Rows = $rows.ToArray(); return $plan }
        $defaultRow = $candidate[0]
    }

    $notes = New-Object System.Collections.Generic.List[string]
    foreach ($source in $plan.Sources) { $notes.Add(('комплект: ' + $source.Note)) }
    if ($null -eq $plan.Target) { $notes.Add(('проверить, что база не менялась после прогона {0}, не с чем: самопроверка «после» в нём не выполнялась' -f $plan.Name)) }
    if ($prevGate -ne $script:GateVersion) { $notes.Add(('гейт обновлён после прогона: {0} -> {1}' -f $prevGate, $script:GateVersion)) }
    if ($decision -eq 'rolledBack') { $notes.Add('комплект после прогона откачен') }
    if ($plan.Root -ne $plan.Name) { $notes.Add(('прогон {0} - продолжение; первый прогон цепочки - {1}' -f $plan.Name, $plan.Root)) }
    $plan.Rows = $rows.ToArray()
    $plan.Notes = $notes.ToArray()
    $plan.Default = $defaultRow.Phase
    $plan.Ok = $true
    return $plan
}

function Format-ResumeRow {
    # Строка этапа в меню продолжения: шаги с итогами и можно ли начать отсюда.
    param($Row)
    $stepsText = 'шагов не было'
    if ($Row.State -eq 'missing') { $stepsText = 'прогон до него не дошёл' }
    $shown = @($Row.Steps | ForEach-Object { '{0} [{1}]' -f (Get-UiField $_ 'name' ''), (Get-UiField $_ 'status' '') })
    if ($shown.Count -gt 3) { $shown = @($shown | Select-Object -First 3) + @(('и ещё {0}' -f ($shown.Count - 3))) }
    if ($shown.Count -gt 0) { $stepsText = $shown -join ', ' }
    $tail = 'можно начать отсюда'
    if ($Row.Strict) { $tail += ' (сначала проверка, что база та же)' }
    if (-not $Row.Allowed) { $tail = 'нельзя: ' + $Row.Reason }
    return ('{0}: {1} - {2}' -f $Row.Title, $stepsText, $tail)
}

function New-ResumeRequest {
    param($Plan, [string]$Phase)
    $row = @($Plan.Rows | Where-Object { $_.Phase -eq $Phase })[0]
    return [pscustomobject]@{ Plan = $Plan; Phase = $Phase; Row = $row; Unverified = [bool]($row.Strict -and $null -eq $Plan.Target) }
}

function Get-ResumeRequestLines {
    # Что сделает продолжение: что берётся готовым, что заново, откуда комплект, как проверяется база.
    param($Request)
    $plan = $Request.Plan
    $reused = @($plan.Rows | Where-Object { $_.Index -lt $Request.Row.Index } | ForEach-Object { $_.Title })
    $again = @($plan.Rows | Where-Object { $_.Index -ge $Request.Row.Index } | ForEach-Object { $_.Title })
    $lines = New-Object System.Collections.Generic.List[string]
    if ($reused.Count -gt 0) { $lines.Add(('Готовым из прогона {0}: {1}.' -f $plan.Name, ($reused -join ', '))) }
    else { $lines.Add('Готовым ничего не берётся: все шаги заново.') }
    $lines.Add(('Заново: {0}; потом вердикт.' -f ($again -join ', ')))
    foreach ($source in $plan.Sources) { $lines.Add(('Комплект: ' + $source.Note)) }
    if ($Request.Row.Strict -and $null -ne $plan.Target) {
        $lines.Add(('Сначала - короткий сеанс самопроверки без заданий: расширения базы должны быть те же, что после загрузки в прогоне {0}. Не те - спрошу, что делать.' -f $plan.Name))
    }
    elseif ($Request.Unverified) {
        $lines.Add(('Проверить базу не с чем: самопроверка «после» в прогоне {0} не выполнялась. Шаги после загрузки возьмутся готовыми как есть - продолжай, только если в {1} после прогона ничего не загружали и не правили.' -f $plan.Name, $baseKey))
    }
    elseif ($Request.Row.Info) {
        $lines.Add('Загрузку не повторяю: проверки пойдут по тому, что стоит в базе сейчас (правки в temp после прогона - тоже).')
    }
    if ($Request.Phase -eq 'load' -and $plan.Touched) {
        $lines.Add('Комплект загрузится заново поверх того, что стоит в базе: правки в его расширениях, сделанные в temp после прогона, пропадут.')
    }
    return , $lines.ToArray()
}

function Select-ResumeStart {
    # Меню продолжения: этапы прежнего прогона, с какого начать (выбор стоит на упавшем), и подтверждение - что
    # берётся готовым, что заново, откуда комплект. Возвращает запрос продолжения или $null.
    param($Plan)
    while ($true) {
        $keys = New-Object System.Collections.Generic.List[string]
        $labels = New-Object System.Collections.Generic.List[string]
        $defaultKey = ''
        for ($i = 0; $i -lt $Plan.Rows.Count; $i++) {
            $keys.Add([string]($i + 1))
            $labels.Add((Format-ResumeRow $Plan.Rows[$i]))
            if ($Plan.Rows[$i].Phase -eq $Plan.Default) { $defaultKey = [string]($i + 1) }
        }
        $keys.Add('0')
        $labels.Add('Назад')
        $answer = Read-UiChoice -Header ('Продолжить прогон {0}: с какого шага (он и всё после него - заново)' -f $Plan.Name) -Keys $keys.ToArray() -Labels $labels.ToArray() `
            -CancelKey '0' -Notes $Plan.Notes -DefaultKey $defaultKey
        if (-not $answer -or $answer -eq '0') { return $null }
        $row = $Plan.Rows[[int]$answer - 1]
        if (-not $row.Allowed) {
            Write-Host ('  С «{0}» продолжить нельзя: {1}' -f $row.Title, $row.Reason) -ForegroundColor Yellow
            Wait-UiAcknowledge -Label 'Выбрать другой шаг'
            continue
        }
        $request = New-ResumeRequest -Plan $Plan -Phase $row.Phase
        Show-UiTitle -Text ('Продолжение прогона {0} с «{1}»' -f $Plan.Name, $row.Title) -Kind 'info' -More (Get-ResumeRequestLines $request)
        $question = 'Продолжить прогон?'
        $yes = 'Продолжить'
        if ($request.Unverified) {
            $question = ('Проверить базу не с чем. В {0} после прогона {1} ничего не загружали и не правили?' -f $baseKey, $Plan.Name)
            $yes = 'Не меняли, продолжить'
        }
        $sure = Confirm-Ui -Question $question -Yes $yes -No 'Выбрать другой шаг'
        if ($sure -eq $true) { return $request }
        if ($null -eq $sure) { return $null }
    }
}

function Read-MenuResumeRequest {
    param([string]$Dir, $InboxList)
    $sourceOperation = $script:GateOperation
    Start-RunTelemetry 'run-resume'
    $script:ResumeReport = Start-GateOperationReport -Operation 'resume' -Config $configPath
    Add-GateOperationLine -Context $script:ResumeReport -Text ('Продолжение прогона {0}' -f $Dir)
    if (-not $PSBoundParameters.ContainsKey('InboxList')) { $InboxList = Get-InboxList }
    $plan = Get-ResumePlan -Dir $Dir -InboxList $InboxList
    if (-not $plan.Ok) {
        $reason = 'Продолжить прогон {0} нельзя: {1}' -f (Split-Path -Leaf $Dir), $plan.Reason
        Complete-GateOperation -Context $script:ResumeReport -Outcome 'failed' -Text $reason
        $script:ResumeReport = $null
        Complete-RunTelemetry 'failed' 1
        $script:GateOperation = $sourceOperation
        $script:UiOperation = $sourceOperation
        Write-Host ('  ' + $reason) -ForegroundColor Yellow
        Wait-UiAcknowledge
        return $null
    }
    $request = Select-ResumeStart -Plan $plan
    if ($null -eq $request) {
        Complete-GateOperation -Context $script:ResumeReport -Outcome 'cancelled' -Text 'Выбор шага для продолжения отменён.'
        $script:ResumeReport = $null
        Complete-RunTelemetry 'cancelled' 0
        $script:GateOperation = $sourceOperation
        $script:UiOperation = $sourceOperation
    }
    return $request
}

function Resolve-ResumeFromStep {
    # Ключ -FromStep: имя этапа (checks, canary, ...) или номер шага прогона (по порядку в summary.txt, с 1).
    param($Plan, [string]$Text)
    $value = $Text.Trim()
    $phase = ''
    if ($value -match '^\d+$') {
        $number = [int]$value
        $steps = @($Plan.Record.Steps)
        if ($number -lt 1 -or $number -gt $steps.Count) { throw ("-FromStep {0}: в прогоне {1} шагов {2}" -f $value, $Plan.Name, $steps.Count) }
        $phase = [string](Get-UiField $steps[$number - 1] 'phase' '')
        if ($script:ResumePhases -notcontains $phase) { throw ("-FromStep {0}: с шага «{1}» продолжать нельзя, он выполняется в каждом прогоне сам" -f $value, (Get-UiField $steps[$number - 1] 'name' '')) }
    }
    elseif ($script:ResumePhases -contains $value.ToLowerInvariant()) { $phase = $value.ToLowerInvariant() }
    else { throw ("-FromStep {0}: нужен номер шага или этап: {1}" -f $value, ($script:ResumePhases -join ', ')) }
    $row = @($Plan.Rows | Where-Object { $_.Phase -eq $phase })
    if ($row.Count -eq 0) { throw ("-FromStep {0}: этапа «{1}» в прогоне {2} не было" -f $value, (Get-ResumePhaseTitle $phase $Plan.WithKit), $Plan.Name) }
    if (-not $row[0].Allowed) { throw ("с «{0}» продолжить нельзя: {1}" -f $row[0].Title, $row[0].Reason) }
    return $phase
}

function Initialize-Resume {
    # Продолжение выбрано: что берётся готовым (этапы до выбранного), откуда «до» цепочки, какой комплект.
    param($Request)
    $plan = $Request.Plan
    $state = $plan.Record.State
    $reused = @{}
    for ($i = 0; $i -lt $Request.Row.Index; $i++) { $reused[$script:ResumePhases[$i]] = $true }
    $script:ResumeRun = [pscustomobject]@{
        Plan = $plan; PrevDir = $plan.Dir; PrevName = $plan.Name; Start = $Request.Phase; StartRow = $Request.Row
        Reused = $reused; Unverified = [bool]$Request.Unverified; State = $state; Steps = @($plan.Record.Steps)
        Strict = [bool]$Request.Row.Strict; Info = [bool]$Request.Row.Info
    }
    $script:RunState.from = $plan.Name
    $script:RunState.start = $Request.Phase
    if ($reused.Count -gt 0) { $script:RunState.root = $plan.Root }
    if ($reused.ContainsKey('backup')) { $script:RunState.referenceSnapshotDir = [string](Get-UiField $state 'referenceSnapshotDir' '') }
    if ($reused.ContainsKey('before')) {
        $script:RunState.exchangeBefore = [string](Get-UiField $state 'exchangeBefore' '')
        $script:RunState.metricsBeforeSaved = [bool](Get-UiField $state 'metricsBeforeSaved' $false)
    }
    $script:RunState.accepted = ([bool](Get-UiField $state 'accepted' $false) -or $plan.Record.Accepted)
    $script:ResumeActionsDir = [string](Get-UiField $state 'actionsDir' '')
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($source in $plan.Sources) {
        $entry = [pscustomobject]@{ Kind = $source.Kind; Path = $source.Path }
        if ($source.InboxItem) { $entry | Add-Member -NotePropertyName InboxItem -NotePropertyValue $source.InboxItem -Force }
        $found.Add($entry)
    }
    $script:ResumeKitFound = $found.ToArray()
    $reusedTitles = @($plan.Rows | Where-Object { $_.Index -lt $Request.Row.Index } | ForEach-Object { $_.Title })
    $reusedText = 'ничего'
    if ($reusedTitles.Count -gt 0) { $reusedText = $reusedTitles -join ', ' }
    Write-Host ("Продолжение прогона {0} с «{1}». Готовым из него: {2}" -f $plan.Name, $Request.Row.Title, $reusedText) -ForegroundColor Cyan
    Write-RunLog ("Продолжение прогона {0} (первый в цепочке {1}) с этапа {2}; готовым: {3}" -f $plan.Name, $script:RunState.root, $Request.Phase, $reusedText)
    foreach ($source in $plan.Sources) { Write-RunLog ('Комплект продолжения: ' + $source.Note) }
}

function Set-ResumeStart {
    # Начало продолжения перенесено (база изменилась после прежнего прогона): этапы с этого - заново.
    param([string]$Phase)
    $row = @($script:ResumeRun.Plan.Rows | Where-Object { $_.Phase -eq $Phase })[0]
    $reused = @{}
    for ($i = 0; $i -lt $row.Index; $i++) { $reused[$script:ResumePhases[$i]] = $true }
    $script:ResumeRun.Start = $Phase
    $script:ResumeRun.StartRow = $row
    $script:ResumeRun.Reused = $reused
    $script:ResumeRun.Strict = $false
    $script:ResumeRun.Info = [bool]$row.Info
    $script:RunState.start = $Phase
    Write-RunLog ('Продолжение: начало перенесено на этап ' + $Phase)
}

function Set-ResumeKitFields {
    # Комплект продолжения. Прежние версии и «было ли в базе» - из первого прогона цепочки (этап сохранения взят
    # готовым). «Загружено» - из прежнего прогона, если комплект не откатывали: откат продолжения должен вернуть и то,
    # что загрузил прежний прогон. У обработки, которую прежний прогон уже записал, прежней остаётся версия до цепочки.
    $prevKit = Get-UiField $script:ResumeRun.State 'kit' $null
    $kept = ($script:ResumeRun.Plan.Decision -ne 'rolledBack')
    foreach ($item in $kitItems) {
        $prev = @(@(Get-UiField $prevKit 'items' @()) | Where-Object { [string](Get-UiField $_ 'name' '') -eq $item.Name } | Select-Object -First 1)
        if ($prev.Count -eq 0) { continue }
        if ($script:ResumeRun.Reused.ContainsKey('backup')) {
            $item.Backup = [string](Get-UiField $prev[0] 'backup' '')
            $item.WasInBase = [string](Get-UiField $prev[0] 'wasInBase' 'unknown')
        }
        if ($kept) {
            $item.LoadTried = [bool](Get-UiField $prev[0] 'loadTried' $false)
            $item.Touched = [bool](Get-UiField $prev[0] 'touched' $false)
            # Загрузка взята готовой: загружено ли целиком - как в прежнем прогоне.
            if ($script:ResumeRun.Reused.ContainsKey('load')) { $item.Loaded = [bool](Get-UiField $prev[0] 'loaded' $false) }
        }
    }
    foreach ($proc in $kitProcessings) {
        $prev = @(@(Get-UiField $prevKit 'processings' @()) | Where-Object {
            [string](Get-UiField $_ 'name' '') -eq $proc.Name -and [string](Get-UiField $_ 'targetRef' '') -eq $proc.TargetRef
        } | Select-Object -First 1)
        if ($prev.Count -eq 0) { continue }
        $old = $prev[0]
        if ($kept -and [bool](Get-UiField $old 'touched' $false)) {
            $proc.Tried = $true
            $proc.Touched = $true
            $proc.OldB64 = [string](Get-UiField $old 'oldB64' '')
            $proc.OldFile = [string](Get-UiField $old 'oldFile' '')
            $proc.OldVersion = [string](Get-UiField $old 'oldVersion' '')
            $proc.IsNew = [string](Get-UiField $old 'isNew' 'unknown')
            $proc.Ref = [string](Get-UiField $old 'ref' '')
            $proc.ObjectName = [string](Get-UiField $old 'objectName' '')
            $proc.TargetFolder = [string](Get-UiField $old 'folder' $proc.TargetFolder)
            $proc.AppliedSha256 = [string](Get-UiField $old 'appliedSha256' '')
            $proc.LoadedSha256 = [string](Get-UiField $old 'loadedSha256' '')
            $proc.RegisteredCard = [string](Get-UiField $old 'registeredCard' '')
            $proc | Add-Member -NotePropertyName KeepRoot -NotePropertyValue $true -Force
        }
        if ($script:ResumeRun.Reused.ContainsKey('load')) {
            if ($kept) { $proc.Loaded = [bool](Get-UiField $old 'loaded' $false) }
            $proc.NewVersion = [string](Get-UiField $old 'newVersion' '')
            $builtFile = [string](Get-UiField $old 'file' '')
            if ($builtFile -and (Test-Path -LiteralPath $builtFile)) { $proc.File = $builtFile }
        }
    }
}

function Save-RunState {
    # resume.json прогона: этапы, комплект, «до» цепочки - всё, чтобы прогон можно было продолжить. Пишется по ходу.
    if ($null -eq $script:RunState) { return }
    $items = @($kitItems | ForEach-Object {
            [ordered]@{
                name = $_.Name; kind = $_.Kind; path = $_.Path; hash = [string]$_.Hash; inboxItem = [string]$_.InboxItem
                wasInBase = [string]$_.WasInBase; backup = [string]$_.Backup; loadTried = [bool]$_.LoadTried; touched = [bool]$_.Touched
                loaded = [bool]$_.Loaded
            } })
    $processings = @($kitProcessings | ForEach-Object {
            [ordered]@{
                name = $_.Name; kind = $_.Kind; path = $_.Path; hash = [string]$_.Hash; inboxItem = [string]$_.InboxItem; file = [string]$_.File
                fileName = [string]$_.FileName; objectName = [string]$_.ObjectName; ref = [string]$_.Ref; isNew = [string]$_.IsNew
                targetRef = [string]$_.TargetRef; folder = [string]$_.TargetFolder; expectedTargetHash = [string]$_.ExpectedTargetHash; expectSha256 = [string]$_.ExpectSha256; appliedSha256 = [string]$_.AppliedSha256; registeredCard = [string]$_.RegisteredCard; loadedSha256 = [string]$_.LoadedSha256
                oldVersion = [string]$_.OldVersion; newVersion = [string]$_.NewVersion; oldB64 = [string]$_.OldB64; oldFile = [string]$_.OldFile
                tried = [bool]$_.Tried; touched = [bool]$_.Touched; loaded = [bool]$_.Loaded
            } })
    $script:RunState.kit = [ordered]@{ items = $items; processings = $processings }
    try { [System.IO.File]::WriteAllText((Join-Path $RunDir 'resume.json'), (ConvertTo-Json -InputObject $script:RunState -Depth 8), $Utf8Bom) }
    catch { Write-RunLog ('resume.json не записался: ' + $_.Exception.Message) }
}

function Set-PhaseState {
    # Этап прогона кончился: done - выполнен (каким бы ни вышел итог), na - в этом прогоне не нужен, skipped - пропущен
    # после ошибки раньше, failed - не прошёл так, что дальше нельзя (загрузка). Готовым берётся только done и na.
    param([string]$Phase, [string]$State, [string]$From = '')
    if ($null -eq $script:RunState) { return }
    if (-not $From) { $From = $runId }
    Test-UiStop
    $script:RunState.phases[$Phase] = [ordered]@{ state = $State; inputs = (Get-PhaseInputs $Phase); from = $From }
    Save-RunState
}

function Copy-PhaseFiles {
    # Файлы этапа - из прежнего прогона в папку этого (что уже есть, не трогается).
    param([string]$Phase)
    foreach ($pattern in @($script:ResumePhaseFiles[$Phase])) {
        foreach ($item in @(Get-ChildItem -LiteralPath $script:ResumeRun.PrevDir -Filter $pattern -ErrorAction SilentlyContinue)) {
            $target = Join-Path $RunDir $item.Name
            if (Test-Path -LiteralPath $target) { continue }
            try { Copy-Item -LiteralPath $item.FullName -Destination $target -Recurse -Force }
            catch { Write-RunLog ("Продолжение: не скопировал {0}: {1}" -f $item.FullName, $_.Exception.Message) }
        }
    }
}

function Restore-Phase {
    # Этап берётся готовым из прежнего прогона: его шаги - с пометкой «из прогона», файлы - копией. $true - взят.
    param([string]$Phase)
    if ($null -eq $script:ResumeRun -or -not $script:ResumeRun.Reused.ContainsKey($Phase)) { return $false }
    $script:StepPhase = $Phase
    Copy-PhaseFiles -Phase $Phase
    $prevDir = [System.IO.Path]::GetFullPath($script:ResumeRun.PrevDir).TrimEnd('\')
    foreach ($step in @($script:ResumeRun.Steps | Where-Object { [string](Get-UiField $_ 'phase' '') -eq $Phase })) {
        $origin = [string](Get-UiField $step 'from' '')
        if (-not $origin) { $origin = $script:ResumeRun.PrevName }
        $log = [string](Get-UiField $step 'log' '')
        if ($log -and $log.StartsWith($prevDir + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $copied = Join-Path $RunDir $log.Substring($prevDir.Length + 1)
            if (Test-Path -LiteralPath $copied) { $log = $copied }
        }
        Add-StepResult -Name ([string](Get-UiField $step 'name' '')) -Status ([string](Get-UiField $step 'status' 'SKIP')) -Detail ([string](Get-UiField $step 'detail' '')) `
            -Log $log -Seconds ([int](Get-UiField $step 'seconds' 0)) -From $origin
    }
    $prevPhase = Get-UiField (Get-UiField $script:ResumeRun.State 'phases' $null) $Phase $null
    Set-PhaseState -Phase $Phase -State ([string](Get-UiField $prevPhase 'state' 'done')) -From ([string](Get-UiField $prevPhase 'from' $script:ResumeRun.PrevName))
    return $true
}

function Restore-ChainReferences {
    # Этапы, которые продолжение выполняет заново, сравниваются с тем же эталоном, что в первом прогоне цепочки: с его
    # копией перед загрузкой (before-selfcheck первого прогона). Прогон цепочки принимали в эталон - эталон не
    # трогается: принятое важнее.
    if ($null -eq $script:ResumeRun -or [bool]$script:RunState.accepted) { return }
    $snapshot = [string]$script:RunState.referenceSnapshotDir
    if (-not $snapshot -or -not (Test-Path -LiteralPath $snapshot)) { return }
    $names = @()
    if (-not $script:ResumeRun.Reused.ContainsKey('dumps')) { $names += @('exchange-rules.state.txt', 'exchange-rules.findings.txt') }
    if (-not $script:ResumeRun.Reused.ContainsKey('selfcheck')) { $names += @('selfcheck.norm.txt', 'selfcheck.info.txt', 'selfcheck.snapshots.txt', 'selfcheck.exchange.txt', 'coverage.txt') }
    foreach ($name in $names) {
        $saved = Join-Path $snapshot $name
        $current = Join-Path $baselineDir $name
        if (Test-Path -LiteralPath $saved) { Copy-Item -LiteralPath $saved -Destination $current -Force }
        elseif (Test-Path -LiteralPath $current) { Remove-Item -LiteralPath $current -Force }
    }
    if ($names.Count -gt 0) { Write-RunLog ('Продолжение: эталон этапов, которые идут заново, - из копии первого прогона цепочки: ' + ($names -join ', ')) }
}

function Get-ResumeExchangeBefore {
    # Итоги выгрузки шага «Обмены» до загрузки - из первого прогона цепочки: файл самопроверки «до» (скопирован в этот
    # прогон) или эталон на тот момент (копия перед загрузкой).
    $kind = [string]$script:RunState.exchangeBefore
    if ($kind -eq 'run') {
        $file = Join-Path $RunDir 'selfcheck-before.exchange.txt'
        if (Test-Path -LiteralPath $file) { return $file }
    }
    if ($kind -eq 'baseline') {
        $snapshot = [string]$script:RunState.referenceSnapshotDir
        if ($snapshot -and (Test-Path -LiteralPath (Join-Path $snapshot 'selfcheck.exchange.txt'))) { return (Join-Path $snapshot 'selfcheck.exchange.txt') }
        if (Test-Path -LiteralPath $selfCheckExchangeFile) { return $selfCheckExchangeFile }
    }
    return ''
}

function Get-ResumeBeforeMetrics {
    # Замеры самопроверки «до» первого прогона цепочки - если в историю замеров их ещё не записали.
    $metrics = @{}
    if ([bool]$script:RunState.metricsBeforeSaved) { return $metrics }
    $file = Join-Path $RunDir 'selfcheck-before.metrics.txt'
    if (-not (Test-Path -LiteralPath $file)) { return $metrics }
    foreach ($line in [System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8)) {
        $parts = $line.TrimStart([char]0xFEFF).Split("`t")
        $value = 0
        if ($parts.Count -ge 2 -and [int]::TryParse($parts[0], [ref]$value)) { $metrics[$parts[1]] = $value }
    }
    return $metrics
}

function Invoke-ResumeBaseCheck {
    # Перед продолжением: та ли база, что после загрузки в прежнем прогоне. Сеанс самопроверки без заданий (start= за
    # концом очереди): обработка записывает сведения о базе - расширения и их хеш-суммы - и закрывается.
    # Строго (готовыми берутся шаги после загрузки): база другая - эти шаги готовыми брать нельзя, вопрос.
    # Не строго (готовой берётся только загрузка) - для отчёта: что в базе изменилось после прогона.
    $r = $script:ResumeRun
    if (-not $r.Strict -and -not $r.Info) { return }
    $stepName = 'Проверка базы перед продолжением'
    $script:StepPhase = 'resume'
    $target = $r.Plan.Target
    $prevName = $r.PrevName
    if ($null -eq $target) {
        if ($r.Strict) {
            Add-StepResult -Name $stepName -Status 'WARN' -Detail ("не проверялась: сравнить не с чем, самопроверка «после» в прогоне {0} не выполнялась. Шаги после загрузки взяты готовыми по подтверждению, что в {1} после прогона ничего не меняли" -f $prevName, $baseKey)
        }
        return
    }
    $current = $null
    $failure = ''
    if ($selfCheckOff) { $failure = $selfCheckOff }
    else {
        $session = Invoke-SelfCheckSession -OutDir (Join-Path $RunDir 'resume-check') -Known '' -StartFrom 999999 -Title $stepName
        $current = Read-BaseExtensions (Join-Path $session.Dir 'info.txt')
        if ($null -eq $current) { $failure = ('сведения о базе не получены: сеанс самопроверки кончился как {0}' -f $session.State) }
    }
    if ($null -eq $current) {
        if (-not $r.Strict) {
            Add-StepResult -Name $stepName -Status 'OK' -Detail ("загрузка взята готовой из прогона {0}; что в базе изменилось после него, узнать не получилось ({1}). Проверки ниже идут по тому, что стоит в базе" -f $prevName, $failure)
            return
        }
        $go = $false
        if (Test-UiCanAsk) {
            $go = ((Confirm-Ui -Question ("Проверить базу не получилось ({0}). В {1} после прогона {2} ничего не загружали и не правили? Тогда шаги после загрузки возьмутся готовыми." -f $failure, $baseKey, $prevName) -Yes 'Не меняли, продолжить' -No 'Выйти') -eq $true)
        }
        if (-not $go) { throw ("продолжение отменено: база не проверена ({0})" -f $failure) }
        Add-StepResult -Name $stepName -Status 'WARN' -Detail ("не проверена ({0}); шаги после загрузки взяты готовыми по подтверждению, что в {1} после прогона {2} ничего не меняли" -f $failure, $baseKey, $prevName)
        return
    }
    $diff = Compare-BaseExtensions -Expected $target -Actual $current
    if ($diff.Count -eq 0) {
        $extensionCount = @($current.Keys | Where-Object { -not ([string]$_).StartsWith('(') }).Count
        Add-StepResult -Name $stepName -Status 'OK' -Detail ("база та же, что после загрузки в прогоне {0}: расширений {1}, хеш-суммы, версия типовой и платформа совпали" -f $prevName, $extensionCount)
        return
    }
    $diffText = ($diff -join '; ')
    Write-RunLog ('Проверка базы перед продолжением: ' + $diffText)
    if (-not $r.Strict) {
        Add-StepResult -Name $stepName -Status 'OK' -Detail ("загрузка взята готовой из прогона {0}; после него в базе изменилось: {1}. Проверки ниже идут по тому, что стоит в базе сейчас" -f $prevName, $diffText)
        return
    }
    # База не та: шаги после загрузки готовыми брать нельзя. Можно начать с проверок - загрузку не повторять
    # и проверить то, что стоит в базе (правки в temp после прогона - тоже).
    $fallback = @($r.Plan.Rows | Where-Object { $_.Phase -eq 'checks' -and $_.Allowed })
    $fallbackLabel = 'Выполнить все шаги заново: проверить то, что стоит в базе'
    if ($r.Plan.WithKit) { $fallbackLabel = 'Продолжить с «Проверки конфигуратором»: загрузку не повторять, проверить то, что стоит в базе' }
    $answer = ''
    if ($fallback.Count -gt 0 -and (Test-UiCanAsk)) {
        $answer = Read-UiChoice -Header ("База изменилась после прогона {0}: {1}" -f $prevName, $diffText) -Keys @('1', '2') -CancelKey '2' -Labels @($fallbackLabel, 'Выйти')
    }
    if ($answer -ne '1') {
        $hint = ''
        if ($fallback.Count -gt 0) { $hint = '. Продолжить с проверок: .\run.ps1 -Resume last -FromStep checks' }
        throw ("база изменилась после прогона {0}: {1}{2}" -f $prevName, $diffText, $hint)
    }
    Set-ResumeStart -Phase 'checks'
    Add-StepResult -Name $stepName -Status 'OK' -Detail ("после прогона {0} в базе изменилось: {1}. Шаги после загрузки - заново" -f $prevName, $diffText)
}

#endregion

#region Модульные тесты YAxUnit

# Тестовые расширения (UnitTestExtensions) - только в тестовой базе. Источник - папка UnitTestsDir\<имя> (выгрузка
# в файлы: из комплекта гейта или забранная из temp). Состояние - state\unittests\<имя>.state.txt: хеш файлов,
# которые грузились последними (sourcehash), и хеш выгрузки temp сразу после загрузки (temphash). Хеш выгрузки
# temp не тот - тесты правили в конфигураторе temp; гейт их тогда сам не затирает.

function Get-UtStatePath {
    param([string]$Extension)
    return (Join-Path $unitStateDir ($Extension + '.state.txt'))
}

function Save-UtState {
    param([string]$Extension, [hashtable]$Values)
    New-Item -ItemType Directory -Path $unitStateDir -Force | Out-Null
    $lines = @($Values.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $Values[$_] })
    [System.IO.File]::WriteAllLines((Get-UtStatePath $Extension), [string[]]$lines, $Utf8Bom)
}

function Get-UtTempDir {
    # Выгрузка тестового расширения из тестовой базы: по ней каталог тестов, хеш и «Забрать тесты из temp».
    param([string]$Extension)
    return (Join-Path (Join-Path $unitStateDir $Extension) 'temp')
}

function Invoke-UtDump {
    # ** Хлебников С.Ю. 20261202 Выгрузить тестовое расширение тестовой базы в файлы: повторно - через -update
    # (при ошибке -убьём папку и выгрузим целиком). Missing - расширения в базе нет.
    param([string]$Extension, [string]$Dir, [string]$LogName)
    $hasDump = Test-Path -LiteralPath (Join-Path $Dir 'ConfigDumpInfo.xml')
    if (-not $hasDump) {
        if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    $command = @('/DumpConfigToFiles', ('"{0}"' -f $Dir), '-Extension', $Extension)
    if ($hasDump) { $command += '-update' }
    $result = Invoke-Designer -Command $command -LogName $LogName `
        -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} из {1}" -f $Extension, $baseKey)
    $text = (@($result.Lines | Where-Object { $_ }) -join ' ')
    $ok = ($result.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $Dir 'Configuration.xml')))
    $missing = (-not $ok -and -not $result.TimedOut -and $text -match 'не найден')
    if (-not $ok -and $hasDump -and -not $missing -and -not $result.TimedOut) {
        Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $result = Invoke-Designer -Command @('/DumpConfigToFiles', ('"{0}"' -f $Dir), '-Extension', $Extension) -LogName $LogName `
            -TimeoutSec $timeoutLoadSec -Title ("Выгрузить {0} из {1}" -f $Extension, $baseKey)
        $text = (@($result.Lines | Where-Object { $_ }) -join ' ')
        $ok = ($result.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $Dir 'Configuration.xml')))
        $missing = (-not $ok -and -not $result.TimedOut -and $text -match 'не найден')
    }
    if (-not $ok) { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    return [pscustomobject]@{ Ok = $ok; Missing = $missing; Text = $text; Result = $result }
}

function New-UtZip {
    # Архив папки: имена в UTF-8 и с «/» (так их понимает любой распаковщик).
    param([string]$Dir, [string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    New-Item -ItemType Directory -Path (Split-Path -Parent $ZipPath) -Force | Out-Null
    if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
    $prefix = Split-Path -Leaf $Dir
    $archive = [System.IO.Compression.ZipFile]::Open($ZipPath, [System.IO.Compression.ZipArchiveMode]::Create, [System.Text.Encoding]::UTF8)
    try {
        foreach ($file in @(Get-UtFiles $Dir)) {
            $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.Full, ($prefix + '/' + $file.Rel))
        }
    }
    finally { $archive.Dispose() }
    return $ZipPath
}

function Invoke-UtTake {
    # «Забрать тесты из temp»: выгрузка temp становится папкой UnitTestsDir\<имя> (прежняя - в UnitTestsDir\.old),
    # архив для отправки - в out\. Состояние: файлы и temp совпадают, отметка taken - когда забрали.
    param([string]$Extension, [string]$DumpDir)
    $source = Join-Path $unitTestsDir $Extension
    if (Test-Path -LiteralPath $source) {
        $oldRoot = Join-Path $unitTestsDir '.old'
        New-Item -ItemType Directory -Path $oldRoot -Force | Out-Null
        Move-Item -LiteralPath $source -Destination (Join-Path $oldRoot ('{0}_{1}' -f $Extension, $runId)) -Force
    }
    New-Item -ItemType Directory -Path $unitTestsDir -Force | Out-Null
    Copy-Item -LiteralPath $DumpDir -Destination $source -Recurse -Force
    $zip = New-UtZip -Dir $source -ZipPath (Join-Path (Resolve-RootPath 'out') ('{0}_{1}.zip' -f $Extension, $runId))
    $state = Read-KeyValueFile (Get-UtStatePath $Extension)
    $state['sourcehash'] = Get-UtDirHash $source
    $state['temphash'] = Get-UtDirHash $DumpDir
    $state['taken'] = $runId
    $state['takenzip'] = $zip
    Save-UtState -Extension $Extension -Values $state
    Write-RunLog ("Тесты {0} забраны из {1} в {2}, архив {3}" -f $Extension, $baseKey, $source, $zip)
    return $zip
}

function Invoke-UtLoad {
    # Загрузить тестовое расширение из файлов в тестовую базу, обновить конфигурацию БД и снять выгрузку temp.
    # Шаг «Тесты: загрузить <имя>» - жёлтый, если не вышло: на сам комплект это не влияет.
    param([string]$Extension, [string]$Source, [string]$SourceHash)
    $stepName = 'Тесты: загрузить {0}' -f $Extension
    $utDumpDir = Get-UtTempDir $Extension
    $partial = Get-PartialLoadListFile -SourceDir $Source -DumpDir $utDumpDir -OutListPath (Join-Path $RunDir ("ut_load_list_{0}.txt" -f $Extension)) -SkipHashCheck
    $result = $null
    if ($null -ne $partial) {
        Write-RunLog ("Тесты {0}: частичная загрузка ({1} ф.) через -listFile" -f $Extension, $partial.Count)
        $result = Invoke-Designer -Command @('/LoadConfigFromFiles', ('"{0}"' -f $Source), '-Extension', $Extension, '-listFile', ('"{0}"' -f $partial.ListFile), '-updateConfigDumpInfo') `
            -LogName ("ut_load_{0}_partial.log" -f $Extension) -TimeoutSec $timeoutLoadSec -Title ("Загрузить {0} из файлов" -f $Extension)
        if ($result.ExitCode -ne 0 -and -not $result.TimedOut) {
            Write-RunLog ("Тесты {0}: частичная загрузка не удалась, повторяю полную" -f $Extension)
            $result = $null
        }
    }
    if ($null -eq $result) {
        $result = Invoke-Designer -Command @('/LoadConfigFromFiles', ('"{0}"' -f $Source), '-Extension', $Extension) -LogName ("ut_load_{0}.log" -f $Extension) `
            -TimeoutSec $timeoutLoadSec -Title ("Загрузить {0} из файлов" -f $Extension)
    }
    if ($result.ExitCode -ne 0) {
        $why = 'таймаут, процесс снят'
        if (-not $result.TimedOut) { $why = 'код {0}: {1}' -f $result.ExitCode, (Get-LogTail $result.Lines) }
        Add-StepResult -Name $stepName -Status 'WARN' -Detail ("не загрузилось из {0}: {1}. Тесты прогоняются как есть в {2}" -f $Source, $why, $baseKey) -Log $result.Log -Seconds $result.Seconds
        return $false
    }
    $update = Invoke-Designer -Command @('/UpdateDBCfg', '-Extension', $Extension) -LogName ("ut_update_{0}.log" -f $Extension) `
        -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию БД {0}" -f $Extension)
    if ($update.ExitCode -ne 0) {
        $why = 'таймаут, процесс снят'
        if (-not $update.TimedOut) { $why = 'код {0}: {1}' -f $update.ExitCode, (Get-LogTail $update.Lines) }
        if (($update.Lines -join ' ').Contains('исключительной блокировки')) { $why += '. Обновлению нужен монопольный доступ: в базе есть другие сеансы' }
        Add-StepResult -Name $stepName -Status 'WARN' -Detail ("загрузилось, но конфигурация БД не обновилась: {0}" -f $why) -Log $update.Log -Seconds ($result.Seconds + $update.Seconds)
        return $false
    }
    $dumpDir = Get-UtTempDir $Extension
    $dump = Invoke-UtDump -Extension $Extension -Dir $dumpDir -LogName ("ut_dump_{0}_after.log" -f $Extension)
    $state = @{ sourcehash = $SourceHash; loaded = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); run = $runId; temphash = '' }
    if ($dump.Ok) { $state['temphash'] = Get-UtDirHash $dumpDir }
    Save-UtState -Extension $Extension -Values $state
    $detail = 'из {0}, {1} с' -f $Source, ($result.Seconds + $update.Seconds)
    if (-not $dump.Ok) { $detail += ('; выгрузить обратно не вышло ({0}): правки в конфигураторе temp гейт заметить не сможет' -f $dump.Text) }
    Add-StepResult -Name $stepName -Status 'OK' -Detail $detail -Log $result.Log -Seconds ($result.Seconds + $update.Seconds)
    return $true
}

function Test-UtSourceChanged {
    # Для плана прогона: файлы тестов изменились с прошлой загрузки (или ещё не грузились).
    param([string]$Extension)
    $hash = Get-UtDirHash (Join-Path $unitTestsDir $Extension)
    if (-not $hash) { return $false }
    return ($hash -ne [string](Get-Setting (Read-KeyValueFile (Get-UtStatePath $Extension)) 'sourcehash' ''))
}

function Invoke-UtPrepare {
    # Перед проверками конфигуратором: тестовые расширения в temp - из файлов (если файлы новые) или как есть.
    # Правили в конфигураторе temp, а файлы новые - вопрос: не загружать / загрузить из файлов / забрать temp в файлы.
    # Без человека - не загружать. Force - кнопка «Загрузить тесты в temp»: грузить, даже если файлы не менялись.
    param([bool]$Force = $false)
    foreach ($extension in $unitTestExtensions) {
        $source = Join-Path $unitTestsDir $extension
        $sourceHash = Get-UtDirHash $source
        $state = Read-KeyValueFile (Get-UtStatePath $extension)
        $knownTemp = [string](Get-Setting $state 'temphash' '')
        $knownSource = [string](Get-Setting $state 'sourcehash' '')
        $taken = [string](Get-Setting $state 'taken' '')
        $dumpDir = Get-UtTempDir $extension
        $dump = Invoke-UtDump -Extension $extension -Dir $dumpDir -LogName ("ut_dump_{0}.log" -f $extension)
        if (-not $dump.Ok -and -not $dump.Missing) {
            Add-StepResult -Name ('Тесты: выгрузить {0}' -f $extension) -Status 'WARN' -Detail ("не выгрузилось из {0}: {1}. Тесты не загружаются, каталога тестов нет" -f $baseKey, $dump.Text) -Log $dump.Result.Log -Seconds $dump.Result.Seconds
            continue
        }
        $tempHash = ''
        if ($dump.Ok) { $tempHash = Get-UtDirHash $dumpDir }
        if (-not $sourceHash) {
            if ($dump.Missing) { Write-RunLog ("Тестов {0} нет ни в {1}, ни в файлах ({2})" -f $extension, $baseKey, $source) }
            else { Write-RunLog ("Тесты {0}: файлов {1} нет, прогоняются как есть в {2}; забрать в файлы - меню «Тесты»" -f $extension, $source, $baseKey) }
            continue
        }
        $edited = ($dump.Ok -and $knownTemp -and $tempHash -ne $knownTemp)
        if (-not $Force -and -not $dump.Missing -and $sourceHash -eq $knownSource) {
            if ($edited) { Write-RunLog ("Тесты {0}: в {1} правлены в конфигураторе после загрузки - прогоняются как есть; не забудь «Забрать тесты из temp»" -f $extension, $baseKey) }
            continue
        }
        $conflict = ''
        if ($edited) { $conflict = 'в {0} тесты правили в конфигураторе после загрузки, а файлы тестов другие' -f $baseKey }
        elseif ($dump.Ok -and -not $knownTemp) { $conflict = 'в {0} уже есть {1}, а гейт его не грузил (создано в конфигураторе?)' -f $baseKey, $extension }
        elseif ($taken -and $sourceHash -ne $knownSource -and -not $Force) {
            $conflict = 'тесты забирались из {0} ({1}, архив {2}), а в файлах теперь другие: если архив ещё не отправлен в репозиторий, правки из temp пропадут' -f $baseKey, $taken, [string](Get-Setting $state 'takenzip' '')
        }
        if ($conflict) {
            # Копия того, что сейчас в temp, - в папке прогона: что бы ни выбрали, правки не теряются.
            $backup = Join-Path $RunDir ('unittests\{0}-temp-before' -f $extension)
            New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
            Copy-Item -LiteralPath $dumpDir -Destination $backup -Recurse -Force
            $answer = '1'
            if (Test-UiCanAsk) {
                $answer = Read-UiChoice -Header ("Тесты {0}: {1}" -f $extension, $conflict) -Keys @('1', '2', '3') -Labels @(
                    ('Не загружать: тесты прогоняются как в {0}' -f $baseKey),
                    ('Загрузить из файлов {0}: правки в {1} заменятся (их копия - в папке прогона)' -f $source, $baseKey),
                    ('Забрать тесты из {0} в файлы и не загружать (архив для отправки - в out)' -f $baseKey)) -CancelKey '1' `
                    -Notes @(('копия тестов из {0}: {1}' -f $baseKey, $backup))
            }
            Write-RunLog ("Тесты {0}: {1}; ответ {2}" -f $extension, $conflict, $answer)
            if ($answer -eq '1') {
                Add-StepResult -Name ('Тесты: загрузить {0}' -f $extension) -Status 'WARN' -Detail ("не загружено: {0}. Тесты прогоняются как в {1}; копия - {2}" -f $conflict, $baseKey, $backup)
                continue
            }
            if ($answer -eq '3') {
                $zip = Invoke-UtTake -Extension $extension -DumpDir $dumpDir
                Add-StepResult -Name ('Тесты: загрузить {0}' -f $extension) -Status 'OK' -Detail ("не загружено: тесты забраны из {0} в {1}, архив для отправки {2}" -f $baseKey, $source, $zip)
                continue
            }
        }
        $null = Invoke-UtLoad -Extension $extension -Source $source -SourceHash $sourceHash
    }
}

function Get-UtCatalogs {
    # Каталоги тестов по выгрузкам temp (Get-UtTempDir), в папку прогона: unittests-<имя>.catalog.txt и .json.
    $all = New-Object System.Collections.Generic.List[object]
    foreach ($extension in $unitTestExtensions) {
        $dir = Get-UtTempDir $extension
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'Configuration.xml'))) { continue }
        try {
            $catalog = Get-UtCatalog -Dir $dir -Extension $extension
            Write-UtCatalog -Catalog $catalog -Dir $RunDir -Prefix ('unittests-' + $extension)
            $all.Add($catalog)
        }
        catch { Write-RunLog ("Каталог тестов {0} не собрался: {1}" -f $extension, $_.Exception.Message) }
    }
    return , $all.ToArray()
}

function Test-UtEngineMissing {
    # Движка нет в базе: канарейка этого прогона перечислила расширения сеанса, а его среди них нет. Не знаем - $false.
    foreach ($file in @(Get-ChildItem -LiteralPath $RunDir -Filter 'canary_*.txt' -File -ErrorAction SilentlyContinue)) {
        $lines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8 | Where-Object { $_ -like 'ext=*' })
        if ($lines.Count -eq 0) { continue }
        $names = @($lines | ForEach-Object { ($_.Substring(4) -split '\|')[0].Trim() })
        return (@($names | Where-Object { $_ -ieq $unitTestEngine }).Count -eq 0)
    }
    return $false
}

function Test-UtJunitSettled {
    # Отчёт jUnit целый (кончается </testsuites>) и не менялся SettleSec секунд. Раньше файл не открывается: движок
    # мог ещё писать, а чтение в этот момент мешает записи.
    param([string]$Path, [int]$SettleSec)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $item -or ((Get-Date) - $item.LastWriteTime).TotalSeconds -lt $SettleSec) { return $false }
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) } catch { return $false }
    return $text.TrimEnd().EndsWith('</testsuites>')
}

function Send-UtLogLines {
    param([string[]]$Lines)
    # Строки движка идут в отдельное окно как данные, даже если выглядят как вопрос или вердикт.
    $safe = @(foreach ($line in $Lines) {
        $text = Get-MaskedLine $line
        if ($adminPassword) { $text = $text.Replace($adminPassword, '***') }
        if ($text.Length -gt 16384) { $text.Substring(0, 16384) + '…' } else { $text }
    })
    if ($safe.Count -gt 0) { Send-UiEvent @{kind = 'test-log'; lines = $safe} }
}

function Receive-UtConsole {
    param($ConsoleRead)
    if ($null -eq $ConsoleRead) { return }
    $lines = New-Object System.Collections.Generic.List[string]
    while ($null -ne $ConsoleRead.Next -and $ConsoleRead.Next.IsCompleted -and $lines.Count -lt 64) {
        if ($ConsoleRead.Next.IsFaulted -or $ConsoleRead.Next.IsCanceled) { $ConsoleRead.Next = $null; break }
        $line = $ConsoleRead.Next.GetAwaiter().GetResult()
        if ($null -eq $line) { $ConsoleRead.Next = $null; break }
        $lines.Add($line)
        $ConsoleRead.Next = $ConsoleRead.Reader.ReadLineAsync()
    }
    if ($lines.Count) { Send-UtLogLines $lines.ToArray() }
}

function Invoke-UtSession {
    # Сеанс YAxUnit: тонкий клиент с /C"RunUnitTests=<файл настроек>". Итог - файл кода возврата (exitcode.txt)
    # и отчёт jUnit. Начало работы движка - появился его лог. State: done, exited, nostart, timeout; junit - кода
    # возврата нет, а отчёт целый (движок упал после него): итог берётся по отчёту.
    param([string]$OutDir, [string[]]$Tests = @(), [string]$Title, [string]$StatTitle = '', [int]$TestCount = 0)
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $junit = Join-Path $OutDir 'junit.xml'
    $exitFile = Join-Path $OutDir 'exitcode.txt'
    $logFile = Join-Path $OutDir 'yaxunit.log'
    # Итоги прошлого сеанса в той же папке (продолжение прогона) приняли бы за итог этого.
    foreach ($stale in @($junit, $exitFile)) { if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force } }
    $filter = [ordered]@{ extensions = @($unitTestExtensions) }
    if (@($Tests).Count -gt 0) { $filter['tests'] = @($Tests) }
    $settings = [ordered]@{
        filter = $filter; reportFormat = 'jUnit'; reportPath = $junit; closeAfterTests = $true; showReport = $false
        exitCode = $exitFile; logging = [ordered]@{ file = $logFile; level = 'info' }
    }
    $interactiveLog = [bool]$script:UiChannelDir
    if ($interactiveLog) {
        $settings.logging['console'] = $true
        $priorLog = Get-Item -LiteralPath $logFile -ErrorAction SilentlyContinue
    }
    $configFile = Join-Path $OutDir 'yaxunit.json'
    [System.IO.File]::WriteAllText($configFile, (ConvertTo-Json -InputObject $settings -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    if ($configFile -match '[;"]') { throw 'в пути к папке прогона не должно быть точки с запятой и кавычек' }
    $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
        '/DisableStartupDialogs', '/DisableStartupMessages', ('/C"RunUnitTests={0}"' -f $configFile))
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f ([regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')))
    $statKey = $Title
    if ($StatTitle) { $statKey = $StatTitle }
    $expected = Get-ExpectedStepSeconds -Name $statKey -Size $TestCount
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $consoleRead = $null
    if ($interactiveLog) {
        $info = New-Object System.Diagnostics.ProcessStartInfo($v8c, $argLine)
        $info.WorkingDirectory = (Get-Location).ProviderPath
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $process = Start-RunPlatformProcess -Exe $v8c -StartInfo $info -Title $Title
        $reader = $process.StandardOutput
        $consoleRead = @{ Reader = $reader; Next = $reader.ReadLineAsync() }
        Send-UiEvent @{kind = 'test-log'; title = 'YAxUnit · вывод клиента'}
    } else {
        $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title $Title
    }
    $null = $process.Handle
    $state = ''
    $detail = 'клиент запускается'
    try {
        while ($true) {
            Receive-UtConsole $consoleRead
            if (Test-Path -LiteralPath $exitFile) { $state = 'done'; break }
            if ($process.HasExited) {
                Wait-UiDelay -Seconds 2
                if (Test-Path -LiteralPath $exitFile) { $state = 'done' } else { $state = 'exited' }
                break
            }
            $started = Test-Path -LiteralPath $logFile
            if (-not $started -and $watch.Elapsed.TotalSeconds -ge $selfCheckStartTimeoutSec) { $state = 'nostart'; break }
            if ($watch.Elapsed.TotalSeconds -ge $unitTestTimeoutSec) { $state = 'timeout'; break }
            # Отчёт jUnit дописан, а кода возврата нет и через 15 с: движок упал после отчёта (прогон 19.11 - не смог
            # дописать свой лог). Итог - по отчёту.
            if (Test-UtJunitSettled -Path $junit -SettleSec 15) { $state = 'junit'; break }
            if ($started) {
                # Лог движка на ходу не читается: YAxUnit открывает его на запись монопольно, и чтение гейта в этот момент
                # роняет движок («Ошибка совместного доступа к файлу»). Размер файла берётся без открытия.
                $detail = 'тесты идут'
                try { $detail = 'тесты идут, лог движка {0} КБ' -f [int]((Get-Item -LiteralPath $logFile -ErrorAction Stop).Length / 1024) } catch { }
            }
            Write-UiProgress -Title $Title -Elapsed $watch.Elapsed.TotalSeconds -Expected $expected -Detail $detail
            Step-BackgroundCheckQueue
            if ($consoleRead -and $consoleRead.Next -and $consoleRead.Next.IsCompleted) { continue }
            Start-Sleep -Milliseconds 500
        }
        Complete-UiProgress
        # Клиент закрылся без кода возврата, но отчёт целый - итог по отчёту.
        if ($state -eq 'exited' -and (Test-UtJunitSettled -Path $junit -SettleSec 0)) { $state = 'junit' }
        $windows = @()
        if ($state -eq 'done') {
            # Код возврата записан, отчёт - перед ним; клиент закрывается сам.
            $exitWait = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $process.WaitForExit(250) -and $exitWait.Elapsed.TotalSeconds -lt 60) { Test-UiStop; Receive-UtConsole $consoleRead }
            if (-not $process.HasExited) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
        }
        elseif ($state -eq 'junit') {
            Write-RunLog '  YAxUnit: отчёт jUnit есть, кода возврата нет - итог по отчёту'
            if (-not $process.HasExited) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
        }
        elseif (-not $process.HasExited) {
            $windows = @(Save-ProcessWindows -ProcessId $process.Id -FilePrefix (Join-Path $OutDir 'client'))
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
        }
    } finally {
        if ($consoleRead) { $consoleRead.Reader.Dispose() }
    }
    if ($interactiveLog -and $process.WaitForExit(2000)) {
        # Только закрывшийся клиент освободил файл; там могут быть дополнительные строки с сервера.
        $item = Get-Item -LiteralPath $logFile -ErrorAction SilentlyContinue
        if ($item -and ($null -eq $priorLog -or $item.LastWriteTimeUtc -ne $priorLog.LastWriteTimeUtc -or $item.Length -ne $priorLog.Length)) {
            try {
                $tail = @(Get-Content -LiteralPath $logFile -Tail 6000 -Encoding UTF8 -ErrorAction Stop)
                Send-UiEvent @{kind = 'test-log'; title = 'YAxUnit · yaxunit.log'}
                for ($i = 0; $i -lt $tail.Count; $i += 64) {
                    Send-UtLogLines $tail[$i..([Math]::Min($i + 63, $tail.Count - 1))]
                }
            } catch { Write-RunLog ('  Не удалось показать журнал YAxUnit: ' + $_.Exception.Message) }
        }
    }
    $code = ''
    if (Test-Path -LiteralPath $exitFile) { $code = ([System.IO.File]::ReadAllText($exitFile, [System.Text.Encoding]::UTF8)).Trim().TrimStart([char]0xFEFF) }
    $statStatus = 'FAIL'
    if ($state -eq 'done' -or $state -eq 'junit') { $statStatus = 'OK' }
    Add-StatFact -Title $statKey -Seconds $watch.Elapsed.TotalSeconds -Status $statStatus -Size $TestCount
    $exitCode = ''
    if ($process.HasExited) { $exitCode = $process.ExitCode }
    return [pscustomobject]@{ State = $state; Seconds = [int]$watch.Elapsed.TotalSeconds; Code = $code; Junit = $junit; Log = $logFile
        Windows = $windows; ExitCode = $exitCode }
}

function Get-UtPreviousModuleWeights {
    # ** Хлебников С.Ю. 20261211 Веса модулей (мс) для равномерной балансировки исполнителей YAxUnit:
    # сначала baseline\unittests.timings.txt, при отсутствии - последний unittests.timings.txt среди свежих прогонов.
    $baseTimings = Join-Path $baselineDir 'unittests.timings.txt'
    if (Test-Path -LiteralPath $baseTimings -PathType Leaf) {
        $weights = Read-UtTimings $baseTimings
        if ($weights.Count -gt 0) { return $weights }
    }
    $runsParent = if ($RunDir) { Split-Path -Parent $RunDir } else { '' }
    if ($runsParent -and (Test-Path -LiteralPath $runsParent -PathType Container)) {
        $recentDirs = @(Get-ChildItem -LiteralPath $runsParent -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 10)
        foreach ($d in $recentDirs) {
            if ($d.FullName -ieq $RunDir) { continue }
            $cand = Join-Path $d.FullName 'unittests.timings.txt'
            if (Test-Path -LiteralPath $cand -PathType Leaf) {
                $weights = Read-UtTimings $cand
                if ($weights.Count -gt 0) { return $weights }
            }
        }
    }
    return @{}
}

function Save-UtBaselineTimings {
    # ** Хлебников С.Ю. 20261211 Обновляет baseline\unittests.timings.txt, сохраняя веса пропущенных модулей.
    param([object[]]$Results, [string]$Path)
    if (-not $Path -or @($Results).Count -eq 0) { return }
    $byKey = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        foreach ($rawLine in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
            $clean = ([string]$rawLine).TrimStart([char]0xFEFF).Trim()
            if (-not $clean -or $clean.StartsWith("ms`t")) { continue }
            $parts = $clean.Split("`t")
            if ($parts.Length -ge 3) { $byKey[$parts[2]] = $clean }
        }
    }
    foreach ($item in $Results) {
        $ms = [int][Math]::Max(0, [Math]::Round(([double]$item.Seconds) * 1000))
        $status = ([string]$item.Status) -replace '[\r\n\t]+', ' '
        $key = ([string]$item.Key) -replace '[\r\n\t]+', ' '
        $byKey[$key] = ("{0}`t{1}`t{2}" -f $ms, $status, $key)
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("ms`tstatus`tkey")
    foreach ($entry in $byKey.Values) { $lines.Add([string]$entry) }
    $dir = Split-Path -Parent $Path
    if ($dir) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), $Utf8Bom)
}

function Invoke-UtParallelSessions {
    # ** Хлебников С.Ю. 20261211 Параллельный запуск YAxUnit в W тонких клиентов (подпапки w1..wW) с единым
    # таймаутом, повтором упавшего исполнителя и слиянием jUnit в общий unittests\junit.xml.
    param([string]$OutDir, [object[]]$Shards, [string]$Title, [string]$StatTitle = '', [int]$TestCount = 0)
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $mergedJunit = Join-Path $OutDir 'junit.xml'
    $mergedLog = Join-Path $OutDir 'yaxunit.log'
    foreach ($stale in @($mergedJunit, (Join-Path $OutDir 'exitcode.txt'))) {
        if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force }
    }

    $workerCount = @($Shards).Count
    $statKey = $Title
    if ($StatTitle) { $statKey = $StatTitle }
    $expected = Get-ExpectedStepSeconds -Name $statKey -Size $TestCount
    $watch = [System.Diagnostics.Stopwatch]::StartNew()

    $startWorker = {
        param($Worker)
        New-Item -ItemType Directory -Path $Worker.Dir -Force | Out-Null
        foreach ($stale in @($Worker.Junit, $Worker.ExitFile, $Worker.Log)) {
            if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force }
        }
        $filter = [ordered]@{ extensions = @($unitTestExtensions); tests = @($Worker.Tests) }
        $settings = [ordered]@{
            filter = $filter; reportFormat = 'jUnit'; reportPath = $Worker.Junit; closeAfterTests = $true; showReport = $false
            exitCode = $Worker.ExitFile; logging = [ordered]@{ file = $Worker.Log; level = 'info' }
        }
        [System.IO.File]::WriteAllText($Worker.ConfigFile, (ConvertTo-Json -InputObject $settings -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        if ($Worker.ConfigFile -match '[;"]') { throw 'в пути к папке прогона не должно быть точки с запятой и кавычек' }
        $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
            '/DisableStartupDialogs', '/DisableStartupMessages', ('/C"RunUnitTests={0}"' -f $Worker.ConfigFile))
        $argLine = $argList -join ' '
        Write-RunLog ("> 1cv8c.exe [w{0}/{1}, тестов {2}] {3}" -f $Worker.Index, $workerCount, @($Worker.Tests).Count, ([regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')))
        $Worker.Tries++
        $Worker.State = ''
        $Worker.Watch = [System.Diagnostics.Stopwatch]::StartNew()
        $Worker.Process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title ("{0} [w{1}/{2}]" -f $Title, $Worker.Index, $workerCount)
        $null = $Worker.Process.Handle
    }

    $workers = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $workerCount; $i++) {
        $wIdx = $i + 1
        $wDir = Join-Path $OutDir ("w{0}" -f $wIdx)
        $worker = [pscustomobject]@{
            Index      = $wIdx
            Dir        = $wDir
            Tests      = @($Shards[$i])
            Junit      = Join-Path $wDir 'junit.xml'
            ExitFile   = Join-Path $wDir 'exitcode.txt'
            Log        = Join-Path $wDir 'yaxunit.log'
            ConfigFile = Join-Path $wDir 'yaxunit.json'
            Process    = $null
            Watch      = $null
            State      = ''
            Tries      = 0
            Seconds    = 0
            Code       = ''
            ExitCode   = ''
            Windows    = @()
            RetryNote  = ''
            FirstLog   = ''
        }
        if ($i -gt 0) { Start-Sleep -Milliseconds 1500 }
        & $startWorker $worker
        $workers.Add($worker)
    }

    $fatalWorker = $null
    try {
        while ($true) {
            $activeCount = 0
            $doneCount = 0
            $totalLogKb = 0
            foreach ($w in $workers) {
                if ($w.State -eq 'done' -or $w.State -eq 'junit') { $doneCount++; continue }
                $activeCount++
                $newState = ''
                if (Test-Path -LiteralPath $w.ExitFile) { $newState = 'done' }
                elseif ($w.Process.HasExited) {
                    Wait-UiDelay -Seconds 2
                    if (Test-Path -LiteralPath $w.ExitFile) { $newState = 'done' }
                    elseif (Test-UtJunitSettled -Path $w.Junit -SettleSec 0) { $newState = 'junit' }
                    else { $newState = 'exited' }
                }
                else {
                    $started = Test-Path -LiteralPath $w.Log
                    if (-not $started -and $w.Watch.Elapsed.TotalSeconds -ge $selfCheckStartTimeoutSec) { $newState = 'nostart' }
                    elseif ($watch.Elapsed.TotalSeconds -ge $unitTestTimeoutSec) { $newState = 'timeout' }
                    elseif (Test-UtJunitSettled -Path $w.Junit -SettleSec 15) { $newState = 'junit' }
                    elseif ($started) {
                        try { $totalLogKb += [int]((Get-Item -LiteralPath $w.Log -ErrorAction Stop).Length / 1024) } catch { }
                    }
                }
                if ($newState) {
                    $w.Seconds += [int]$w.Watch.Elapsed.TotalSeconds
                    if ($w.Process.HasExited) { $w.ExitCode = $w.Process.ExitCode }
                    if ($newState -eq 'exited' -and $w.Tries -lt 2 -and -not $script:StopRun) {
                        $firstDiag = Get-UtLogDiagnostic $w.Log
                        $try1Log = Join-Path $w.Dir 'yaxunit.try1.log'
                        if (Test-Path -LiteralPath $w.Log -PathType Leaf) {
                            Copy-Item -LiteralPath $w.Log -Destination $try1Log -Force
                            $w.FirstLog = ("unittests\w{0}\yaxunit.try1.log" -f $w.Index)
                        }
                        $w.RetryNote = ("w{0} со второй попытки (код {1}, {2} с; {3})" -f $w.Index, $w.ExitCode, $w.Seconds, $firstDiag)
                        Write-RunLog ("  YAxUnit w{0}/{1}: попытка 1 закрылась без итога (код {2}, {3} с; {4}) - повторяю один раз" -f $w.Index, $workerCount, $w.ExitCode, $w.Seconds, $firstDiag)
                        Wait-UiDelay -Seconds 2
                        & $startWorker $w
                        continue
                    }
                    $w.State = $newState
                    if ($newState -eq 'done' -or $newState -eq 'junit') {
                        if ($newState -eq 'junit') {
                            Write-RunLog ("  YAxUnit w{0}/{1}: отчёт jUnit есть, кода возврата нет - итог по отчёту" -f $w.Index, $workerCount)
                            if (-not $w.Process.HasExited) { try { Stop-Process -Id $w.Process.Id -Force -ErrorAction Stop } catch { } }
                        }
                        $doneCount++
                        $activeCount--
                    }
                    else {
                        $fatalWorker = $w
                        break
                    }
                }
            }
            if ($null -ne $fatalWorker -or $activeCount -eq 0 -or $script:StopRun) { break }
            $detail = "исполнители: готово {0} из {1}, логи {2} КБ" -f $doneCount, $workerCount, $totalLogKb
            Write-UiProgress -Title $Title -Elapsed $watch.Elapsed.TotalSeconds -Expected $expected -Detail $detail
            Step-BackgroundCheckQueue
            Start-Sleep -Milliseconds 500
        }
        Complete-UiProgress

        foreach ($w in $workers) {
            if ($null -eq $w.Process) { continue }
            if ($w.State -eq 'done') {
                $exitWait = [System.Diagnostics.Stopwatch]::StartNew()
                while (-not $w.Process.WaitForExit(250) -and $exitWait.Elapsed.TotalSeconds -lt 60) { Test-UiStop }
                if (-not $w.Process.HasExited) { try { Stop-Process -Id $w.Process.Id -Force -ErrorAction Stop } catch { } }
            }
            elseif (-not $w.Process.HasExited) {
                if ($null -ne $fatalWorker -and $w.Index -eq $fatalWorker.Index) {
                    $w.Windows = @(Save-ProcessWindows -ProcessId $w.Process.Id -FilePrefix (Join-Path $w.Dir 'client'))
                }
                try { Stop-Process -Id $w.Process.Id -Force -ErrorAction Stop } catch { }
            }
            if ($w.Process.HasExited -and $w.ExitCode -eq '') { $w.ExitCode = $w.Process.ExitCode }
            if (Test-Path -LiteralPath $w.ExitFile) {
                $w.Code = ([System.IO.File]::ReadAllText($w.ExitFile, [System.Text.Encoding]::UTF8)).Trim().TrimStart([char]0xFEFF)
            }
        }
    }
    finally {
        foreach ($w in $workers) {
            if ($null -ne $w.Process -and -not $w.Process.HasExited) {
                try { Stop-Process -Id $w.Process.Id -Force -ErrorAction Stop } catch { }
            }
        }
    }

    # Сводный журнал исполнителей в unittests\yaxunit.log.
    $logParts = New-Object System.Collections.Generic.List[string]
    foreach ($w in $workers) {
        $logParts.Add(("=== Исполнитель w{0}/{1} (тестов: {2}, состояние: {3}, {4} с) ===" -f $w.Index, $workerCount, @($w.Tests).Count, $w.State, $w.Seconds))
        if (Test-Path -LiteralPath $w.Log -PathType Leaf) {
            try { $logParts.Add((Get-UtText $w.Log)) } catch { $logParts.Add("не удалось прочитать " + $w.Log) }
        }
    }
    [System.IO.File]::WriteAllText($mergedLog, ($logParts -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))

    $wallSeconds = [int]$watch.Elapsed.TotalSeconds
    $workerTimes = (@($workers | ForEach-Object { "w{0}: {1} с" -f $_.Index, $_.Seconds }) -join ', ')
    $retryNotes = @($workers | Where-Object { $_.RetryNote } | ForEach-Object { $_.RetryNote })
    $retryText = if ($retryNotes.Count -gt 0) { ' (' + ($retryNotes -join '; ') + ')' } else { '' }
    $firstLogs = @($workers | Where-Object { $_.FirstLog } | ForEach-Object { $_.FirstLog })
    $firstLogText = if ($firstLogs.Count -gt 0) { ($firstLogs -join ', ') } else { '' }

    if ($null -ne $fatalWorker) {
        Add-StatFact -Title $statKey -Seconds $watch.Elapsed.TotalSeconds -Status 'FAIL' -Size $TestCount
        return [pscustomobject]@{
            State = $fatalWorker.State; Seconds = $wallSeconds; Code = $fatalWorker.Code; Junit = $mergedJunit
            Log = $fatalWorker.Log; Windows = $fatalWorker.Windows; ExitCode = $fatalWorker.ExitCode
            RetryNote = $retryText; FirstLog = $firstLogText; Workers = $workerCount; WorkerTimes = $workerTimes
        }
    }

    $junitPaths = @($workers | Where-Object { Test-Path -LiteralPath $_.Junit -PathType Leaf } | ForEach-Object { $_.Junit })
    if ($junitPaths.Count -eq $workerCount) {
        $null = Merge-UtJUnitFiles -Paths $junitPaths -OutPath $mergedJunit
    }

    $overallState = 'done'
    if (@($workers | Where-Object { $_.State -eq 'junit' }).Count -gt 0) { $overallState = 'junit' }
    $overallCode = '0'
    foreach ($w in $workers) {
        if ($w.State -ne 'done') { continue }
        if ($w.Code -notin @('0', '1')) { $overallCode = $w.Code; break }
        if ($w.Code -eq '1') { $overallCode = '1' }
    }
    Add-StatFact -Title $statKey -Seconds $watch.Elapsed.TotalSeconds -Status 'OK' -Size $TestCount
    return [pscustomobject]@{
        State = $overallState; Seconds = $wallSeconds; Code = $overallCode; Junit = $mergedJunit
        Log = $mergedLog; Windows = @(); ExitCode = 0
        RetryNote = $retryText; FirstLog = $firstLogText; Workers = $workerCount; WorkerTimes = $workerTimes
    }
}

function Get-UtLogDiagnostic {
    param([string]$LogPath)
    if (-not $LogPath -or -not (Test-Path -LiteralPath $LogPath -PathType Leaf)) { return 'yaxunit.log не создан' }
    try {
        $lines = @([System.IO.File]::ReadAllLines($LogPath, [System.Text.Encoding]::UTF8) |
            ForEach-Object { $_.Trim().TrimStart([char]0xFEFF) } |
            Where-Object { $_ })
    } catch { return ('не удалось прочитать yaxunit.log: ' + $_.Exception.Message) }
    if ($lines.Count -eq 0) { return 'yaxunit.log пуст' }
    $lastErrIdx = -1
    $lastStartIdx = -1
    $lastFinishIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '\[ERR\]') { $lastErrIdx = $i }
        if ($line -match 'Запуск теста\b') { $lastStartIdx = $i }
        if ($line -match 'Завершен тест\b') { $lastFinishIdx = $i }
    }
    $parts = New-Object System.Collections.Generic.List[string]
    if ($lastStartIdx -ge 0 -and $lastStartIdx -gt $lastFinishIdx) {
        $parts.Add('оборвался на: ' + $lines[$lastStartIdx])
    }
    elseif ($lastStartIdx -ge 0) {
        $parts.Add('последний старт: ' + $lines[$lastStartIdx])
    }
    if ($lastErrIdx -ge 0) {
        $errText = $lines[$lastErrIdx]
        if ($lastErrIdx + 1 -lt $lines.Count -and $lines[$lastErrIdx + 1] -notmatch '^\d{2}:\d{2}:\d{2}\.\d{3}\s+\[') {
            $errText += ' ' + $lines[$lastErrIdx + 1]
        }
        $parts.Add('ошибка: ' + $errText)
    }
    if ($parts.Count -eq 0) {
        $parts.Add('последняя строка: ' + $lines[$lines.Count - 1])
    }
    $joined = ($parts -join '; ') -replace '\s+', ' '
    if ($joined.Length -gt 280) { $joined = $joined.Substring(0, 277) + '...' }
    return $joined
}

# ** Хлебников С.Ю. 20261207 Для комплекта только из внешних обработок ищем тесты YAxUnit с подходящим @Проверяет.
function Get-UtProcessingTargets {
    # Без @() при вызове (см. Get-UtCatalogs): возвращает одномерный string[] через унарную запятую.
    param([object[]]$Processings = @())
    if (-not $unitTestsDir -or @($unitTestExtensions).Count -eq 0 -or @($Processings).Count -eq 0) { return , [string[]]@() }
    $targets = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($proc in $Processings) {
        if ($null -eq $proc) { continue }
        if ($proc.PSObject.Properties['Name'] -and $proc.Name) { $null = $targets.Add([string]$proc.Name) }
        if ($proc.PSObject.Properties['ObjectName'] -and $proc.ObjectName) { $null = $targets.Add([string]$proc.ObjectName) }
    }
    if ($targets.Count -eq 0) { return , [string[]]@() }
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($extension in $unitTestExtensions) {
        $dir = Join-Path $unitTestsDir $extension
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'Configuration.xml'))) {
            $dir = Get-UtTempDir $extension
        }
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'Configuration.xml'))) { continue }
        try {
            $catalog = Get-UtCatalog -Dir $dir -Extension $extension
        }
        catch {
            Write-RunLog ("Подбор тестов для обработок ({0}): {1}" -f $extension, $_.Exception.Message)
            continue
        }
        foreach ($test in @($catalog.Tests)) {
            if (-not $test.Registered -or $test.Disabled -or -not $test.Checks) { continue }
            foreach ($token in ([string]$test.Checks -split '[,;\r\n]+')) {
                $trimmed = $token.Trim()
                if ($trimmed -match '^(?:ExternalDataProcessor|ExternalReport|ВнешняяОбработка|ВнешнийОтчет)\.([^.\s]+)') {
                    if ($targets.Contains($Matches[1])) {
                        $found.Add([string]$test.Key)
                        break
                    }
                }
            }
        }
    }
    return , [string[]]@($found.ToArray() | Sort-Object -Unique)
}
# ** Хлебников С.Ю. 20261207 конец

function Invoke-UtStep {
    # Шаг «Модульные тесты»: каталог тестов (замечания к описаниям), прогон YAxUnit, сравнение с эталоном.
    # Новое падение - красный; замечания к описаниям - жёлтый; известные падения (есть в эталоне) - не новое.
    # Filter - один тест «Модуль.Метод» (кнопка «Прогнать этот тест»): эталон тогда не трогается.
    # SkipTests - намеренно пропущенные по области тесты (например нетронутые внешние обработки): карта покрытия и эталон работают штатно.
    param([string]$StepName = 'Модульные тесты', [string]$Filter = '', [string[]]$FilterTests = @(), [string[]]$SkipTests = @())
    $outDir = Join-Path $RunDir 'unittests'
    # Функции Get-Ut..., которые возвращают «, массив», - без @(): иначе массив в массиве.
    $catalogs = Get-UtCatalogs
    if ($catalogs.Count -eq 0) {
        # Выгрузки тестовых расширений нет: в базе их нет (и файлов тоже) или выгрузка не удалась (об этом - свой шаг выше).
        Add-StepResult -Name $StepName -Status 'WARN' -Detail ("в {0} нет тестовых расширений {1} (или они не выгрузились): тесты не прогнаны. Файлы тестов - {2}\<имя>" -f $baseKey, ($unitTestExtensions -join ', '), $unitTestsDir) -UnitTests (New-UtTelemetry -Code catalog_missing)
        return
    }
    $known = New-Object System.Collections.Generic.List[object]
    $problems = 0
    foreach ($catalog in $catalogs) {
        foreach ($test in @($catalog.Tests)) { $known.Add($test) }
        $problems += @($catalog.Problems).Count
    }
    $disabled = @($known | Where-Object { $_.Disabled })
    $effectiveFilter = @()
    if ($Filter) { $effectiveFilter = @($Filter) }
    elseif (@($FilterTests).Count -gt 0) { $effectiveFilter = @($FilterTests) }
    $isFiltered = ($effectiveFilter.Count -gt 0)
    $skipSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not $isFiltered) {
        foreach ($skipKey in @($SkipTests)) {
            if ($skipKey) { $null = $skipSet.Add([string]$skipKey) }
        }
    }
    $activeTests = @($known | Where-Object { -not $_.Disabled -and $_.Registered -and -not $skipSet.Contains([string]$_.Key) } | ForEach-Object { $_.Key })
    $whitelist = @()
    if ($isFiltered) { $whitelist = $effectiveFilter }
    elseif ($disabled.Count -gt 0 -or $skipSet.Count -gt 0) { $whitelist = $activeTests }
    if (($isFiltered -or $disabled.Count -gt 0 -or $skipSet.Count -gt 0) -and $whitelist.Count -eq 0) {
        if ($skipSet.Count -gt 0 -and $disabled.Count -eq 0) {
            Add-StepResult -Name $StepName -Status 'OK' -Detail ("запускать нечего: все тесты относятся к нетронутым внешним обработкам ({0}; полный прогон: -FullUnitTests)" -f $skipSet.Count) -UnitTests (New-UtTelemetry -Code all_disabled -Counts @{scopedSkipped=$skipSet.Count})
        }
        else {
            Add-StepResult -Name $StepName -Status 'OK' -Detail ("запускать нечего: все тесты выключены (@Выключен), выключено {0}" -f $disabled.Count) -UnitTests (New-UtTelemetry -Code all_disabled -Counts @{disabled=$disabled.Count})
        }
        return
    }
    $statTitle = $StepName
    $statTestCount = 0
    if ($Filter) { $statTestCount = 1 }
    elseif ($isFiltered) {
        $statTitle = 'Модульные тесты (выборка)'
        $statTestCount = $whitelist.Count
    }
    else { $statTestCount = $activeTests.Count }
    $utShards = @()
    if ($unitTestWorkerCount -gt 1 -and -not $Filter) {
        $shardInput = if ($isFiltered) { $effectiveFilter } else { $activeTests }
        $moduleWeights = Get-UtPreviousModuleWeights
        $utShards = Split-UtShards -TestKeys $shardInput -Workers $unitTestWorkerCount -ModuleWeights $moduleWeights -AffinityPatterns $unitTestWorkerAffinity
    }
    if ($utShards.Count -gt 1) {
        $session = Invoke-UtParallelSessions -OutDir $outDir -Shards $utShards -Title $StepName -StatTitle $statTitle -TestCount $statTestCount
    }
    else {
        $session = Invoke-UtSession -OutDir $outDir -Tests $whitelist -Title $StepName -StatTitle $statTitle -TestCount $statTestCount
        if ($session.State -eq 'exited' -and -not $script:StopRun) {
            $firstSec = $session.Seconds
            $firstExit = $session.ExitCode
            $firstDiag = Get-UtLogDiagnostic $session.Log
            $try1Log = Join-Path $outDir 'yaxunit.try1.log'
            if (Test-Path -LiteralPath $session.Log -PathType Leaf) {
                Copy-Item -LiteralPath $session.Log -Destination $try1Log -Force
                Remove-Item -LiteralPath $session.Log -Force
            }
            Write-RunLog ("  YAxUnit: попытка 1 закрылась без итога (код {0}, {1} с; {2}) - повторяю один раз" -f $firstExit, $firstSec, $firstDiag)
            Wait-UiDelay -Seconds 2
            $retry = Invoke-UtSession -OutDir $outDir -Tests $whitelist -Title ($StepName + ' (повтор)') -StatTitle $statTitle -TestCount $statTestCount
            $firstLogRel = ''
            if (Test-Path -LiteralPath $try1Log -PathType Leaf) { $firstLogRel = 'unittests\yaxunit.try1.log' }
            $session = [pscustomobject]@{
                State = $retry.State
                Seconds = ($firstSec + $retry.Seconds)
                Code = $retry.Code
                Junit = $retry.Junit
                Log = $retry.Log
                Windows = $retry.Windows
                ExitCode = $retry.ExitCode
                RetryNote = (' (со второй попытки: первая закрылась с кодом {0} через {1} с; {2})' -f $firstExit, $firstSec, $firstDiag)
                FirstLog = $firstLogRel
            }
        }
    }
    if ($session.State -ne 'done' -and $session.State -ne 'junit') {
        $windowsText = ''
        if (@($session.Windows).Count -gt 0) { $windowsText = '. Окна клиента: ' + (@($session.Windows) -join '; ') }
        $diag = Get-UtLogDiagnostic $session.Log
        $firstLogNote = ''
        if ($session.PSObject.Properties['FirstLog'] -and $session.FirstLog) { $firstLogNote = (', первая попытка: ' + $session.FirstLog) }
        switch ($session.State) {
            'nostart' {
                if (Test-UtEngineMissing) {
                    Add-StepResult -Name $StepName -Status 'WARN' -Detail ("в {0} нет расширения {1} (движок YAxUnit ставится руками, см. readme.txt): тесты не прогнаны" -f $baseKey, $unitTestEngine) -Seconds $session.Seconds -UnitTests (New-UtTelemetry -Code engine_missing)
                    return
                }
                $text = 'За {0} с YAxUnit не создал yaxunit.log. Проверь вход тонким клиентом в {2}, подключение расширения {1} и путь к unittests\yaxunit.json в run.log{3}.' -f $session.Seconds, $unitTestEngine, $baseKey, $windowsText
            }
            'exited' { $text = 'Клиент закрылся без итога YAxUnit (код {0}). Последнее в yaxunit.log: {1}{2}. Сверь unittests\yaxunit.log и журнал регистрации 1С, затем повтори модульные тесты.' -f $session.ExitCode, $diag, $firstLogNote }
            default { $text = 'За {0} с YAxUnit не завершил тесты (UnitTestTimeoutMin){1}. Последнее в yaxunit.log: {2}. Проверь выполнение в журнале регистрации 1С.' -f $session.Seconds, $windowsText, $diag }
        }
        $code = switch ($session.State) { 'nostart' { 'client_no_start' }; 'exited' { 'client_exited' }; default { 'timeout' } }
        $counts = @{}
        if ($session.State -eq 'exited' -and $null -ne $session.ExitCode) { $counts.exitCode = $session.ExitCode }
        Add-StepResult -Name $StepName -Status 'FAIL' -Detail $text -Log $session.Log -Seconds $session.Seconds -UnitTests (New-UtTelemetry -Code $code -Counts $counts)
        return
    }
    if (-not (Test-Path -LiteralPath $session.Junit)) {
        Add-StepResult -Name $StepName -Status 'FAIL' -Detail ("YAxUnit записал код {0}, но отчёта jUnit нет: {1}. Проверь запись файла по журналу unittests\yaxunit.log и повтори модульные тесты." -f $session.Code, $session.Junit) -Log $session.Log -Seconds $session.Seconds -UnitTests (New-UtTelemetry -Code report_missing -Counts @{exitCode=$session.Code})
        return
    }
    $results = @()
    try { $results = Read-UtJUnit $session.Junit }
    catch {
        Add-StepResult -Name $StepName -Status 'FAIL' -Detail ("Не удалось прочитать отчёт jUnit. Проверь завершение записи в unittests\yaxunit.log и повтори модульные тесты. Ошибка чтения: {0}" -f $_.Exception.Message) -Log $session.Junit -Seconds $session.Seconds -UnitTests (New-UtTelemetry -Code report_invalid)
        return
    }
    # Для карты покрытия: что выполнилось и с каким итогом (одиночный/выборочный прогон карту не строит).
    if (-not $isFiltered) { $script:UtRunResults = @($results) }
    if ($results.Count -gt 0) { Write-UtTimings -Results $results -Path (Join-Path $RunDir 'unittests.timings.txt') }
    $expectedTests = $activeTests
    if ($isFiltered) { $expectedTests = $effectiveFilter }
    $reported = @{}
    foreach ($result in $results) {
        if ($result.Method) { $reported[($result.Key -replace '\s*\[.*$', '')] = $true }
    }
    $missing = @($expectedTests | Where-Object { -not $reported.ContainsKey($_) })
    $failed = @($results | Where-Object { Test-UtFailed $_.Status })
    $issue = ''
    $counts = @{expected=$expectedTests.Count; reported=$results.Count; failed=$failed.Count; missing=$missing.Count; passed=@($results | Where-Object { $_.Status -eq 'OK' }).Count; skipped=@($results | Where-Object { $_.Status -eq 'SKIP' }).Count; assertionFailed=@($results | Where-Object { $_.Status -eq 'FAIL' }).Count; runtimeErrors=@($results | Where-Object { $_.Status -eq 'ERROR' }).Count; catalogProblems=$problems; disabled=$disabled.Count}
    if ($session.State -eq 'done') { $counts.exitCode = $session.Code }
    if ($results.Count -eq 0) { $issue = 'в отчёте jUnit нет результатов тестов' }
    elseif ($missing.Count -gt 0) {
        $issue = 'в отчёте jUnit нет результатов запланированных тестов ({0}): {1}' -f $missing.Count, (($missing | Select-Object -First 5) -join ', ')
        if ($failed.Count -gt 0) { $issue += ('. Ошибка: {0}' -f $failed[0].Message) }
    }
    elseif ($session.State -eq 'done' -and (($session.Code -notin @('0', '1')) -or (($session.Code -eq '1') -ne ($failed.Count -gt 0)))) {
        $issue = 'код возврата YAxUnit «{0}», падений в jUnit: {1}' -f $session.Code, $failed.Count
    }
    if ($issue) {
        # Отчёт остаётся в папке прогона. unittests.txt доступен для принятия вручную только после этой проверки.
        $issue += '. Сверь unittests\exitcode.txt, junit.xml и последние записи yaxunit.log. После устранения расхождения повтори модульные тесты.'
        $code = if ($results.Count -eq 0) { 'report_empty' } elseif ($missing.Count -gt 0) { 'report_incomplete' } else { 'exit_mismatch' }
        Add-StepResult -Name $StepName -Status 'FAIL' -Detail $issue -Log $session.Junit -Seconds $session.Seconds -UnitTests (New-UtTelemetry -Code $code -Counts $counts -Catalog $known -Results $failed -Missing $missing)
        return
    }
    $resultFile = Join-Path $RunDir 'unittests.txt'
    [System.IO.File]::WriteAllLines($resultFile, [string[]]@($results | ForEach-Object { Format-UtResultLine $_ }), $Utf8Bom)
    $comparison = Compare-UtResults -Current $results -BaselineFile $unitBaselineFile
    $passed = @($results | Where-Object { $_.Status -eq 'OK' }).Count
    $skippedCount = @($results | Where-Object { $_.Status -eq 'SKIP' }).Count
    # ** Хлебников С.Ю. 20261120 Пустой и неполный отчёт - красный выше (сверка с запланированными). Здесь - тесты,
    # что были в эталоне, а в каталоге их больше нет (Gone): жёлтый, эталон их не теряет.
    $goneCount = 0
    if (-not $isFiltered) {
        $effectiveGone = @($comparison.Gone | Where-Object { -not $skipSet.Contains(($_ -replace '\s*\[.*$', '')) })
        $goneCount = $effectiveGone.Count
    }
    $changedCount = @($comparison.ReasonChanged).Count
    # ** Хлебников С.Ю. 20261120 конец
    $detail = 'Прошло {0} из {1}.' -f $passed, $results.Count
    if ($skipSet.Count -gt 0) { $detail += (' Пропущено тестов нетронутых внешних обработок: {0} (полный прогон: -FullUnitTests).' -f $skipSet.Count) }
    if (@($comparison.NewFailed).Count -gt 0) { $detail += (' Новых падений {0}.' -f @($comparison.NewFailed).Count) }
    if (@($comparison.KnownFailed).Count -gt 0) { $detail += (' Падений, уже принятых в эталон: {0}.' -f @($comparison.KnownFailed).Count) }
    if ($changedCount -gt 0) { $detail += (' У {0} из них изменилась причина (unittests.changed.txt).' -f $changedCount) }
    if ($skippedCount -gt 0) { $detail += (' Пропущено {0}.' -f $skippedCount) }
    if ($disabled.Count -gt 0 -and -not $isFiltered) { $detail += (' Выключено в настройках тестов: {0}.' -f $disabled.Count) }
    if (@($comparison.Fixed).Count -gt 0) { $detail += (' Теперь проходят: {0}.' -f @($comparison.Fixed).Count) }
    if ($goneCount -gt 0) { $detail += (' Тестов из эталона, которых больше нет в каталоге: {0}. Изменение принимается вручную.' -f $goneCount) }
    if (-not $comparison.HasBaseline) { $detail += ' Эталона для сравнения пока нет.' }
    if ($problems -gt 0) { $detail += (' Замечаний к описаниям тестов: {0} (unittests-*.catalog.txt).' -f $problems) }
    if ($session.State -eq 'junit') { $detail += ' Кода возврата YAxUnit нет. Результаты взяты из junit.xml.' }
    $detail += (' Время {0} с.' -f $session.Seconds)
    if ($session.PSObject.Properties['Workers'] -and [int]$session.Workers -gt 1) {
        $detail += (' Исполнителей: {0} ({1}).' -f $session.Workers, $session.WorkerTimes)
    }
    if ($session.PSObject.Properties['RetryNote'] -and $session.RetryNote) { $detail += $session.RetryNote }
    $status = 'OK'
    if (@($comparison.NewFailed).Count -gt 0) {
        $status = 'FAIL'
        $detail += ' Открой unittests.new.txt и полный стек в unittests\junit.xml. После исправления повтори упавшие тесты.'
        $newLines = @($comparison.NewFailed | ForEach-Object { Format-UtResultLine $_ })
        [System.IO.File]::WriteAllLines((Join-Path $RunDir 'unittests.new.txt'), [string[]]$newLines, $Utf8Bom)
    }
    elseif ($problems -gt 0 -or $goneCount -gt 0 -or $changedCount -gt 0) { $status = 'WARN' }
    if ($failed.Count -gt 0) {
        $presentations = @{}
        foreach ($test in $known) { $presentations[$test.Key] = $test.Presentation }
        $shown = @($comparison.NewFailed)
        if ($shown.Count -eq 0) { $shown = @($comparison.ReasonChanged | ForEach-Object { $_.Result }) }
        if ($shown.Count -eq 0) { $shown = @($comparison.KnownFailed) }
        $detail += ([Environment]::NewLine + '       ' + (Format-UtFailureSummary -Results $shown -Presentations $presentations))
    }
    if ($changedCount -gt 0) {
        $changedLines = @($comparison.ReasonChanged | ForEach-Object { ("{0}`t{1}`tбыло: {2} {3}`tстало: {4} {5}" -f $_.Result.Status, $_.Result.Key, $_.BeforeStatus, $_.BeforeMessage, $_.Result.Status, (([string]$_.Result.Message) -replace '\s+', ' ')) })
        [System.IO.File]::WriteAllLines((Join-Path $RunDir 'unittests.changed.txt'), [string[]]$changedLines, $Utf8Bom)
    }
    # ** Хлебников С.Ю. 20261120 Эталон двигается сам, когда новых падений нет, - но только по подтверждённым OK
    # (Merge-UtBaseline): у падений, пропусков и пропавших тестов остаётся прежняя запись, и следующий прогон снова
    # их покажет. Прогон одного теста эталон не трогает. Целиком - только принятием.
    if ($status -ne 'FAIL' -and -not $isFiltered) {
        New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null
        $mergedLines = Merge-UtBaseline -Current $results -BaselineFile $unitBaselineFile
        [System.IO.File]::WriteAllLines($unitBaselineFile, [string[]]$mergedLines, $Utf8Bom)
        Save-UtBaselineTimings -Results $results -Path (Join-Path $baselineDir 'unittests.timings.txt')
    }
    # ** Хлебников С.Ю. 20261120 конец
    $counts.newFailed = @($comparison.NewFailed).Count
    $counts.knownFailed = @($comparison.KnownFailed).Count
    $counts.gone = $goneCount
    $counts.changed = $changedCount
    if ($skipSet.Count -gt 0) { $counts.scopedSkipped = $skipSet.Count }
    if ($session.PSObject.Properties['Workers'] -and [int]$session.Workers -gt 1) { $counts.workers = [int]$session.Workers }
    $code = if ($status -eq 'FAIL') { 'new_failure' } elseif ($status -eq 'WARN') { 'baseline_difference' } elseif ($failed.Count -gt 0) { 'known_failure' } else { 'passed' }
    Add-StepResult -Name $StepName -Status $status -Detail $detail -Log $session.Junit -Seconds $session.Seconds -UnitTests (New-UtTelemetry -Code $code -Counts $counts -Catalog $known -Results $failed)
}

function Get-UtCheckIgnorePattern {
    # Замечания проверки конфигурации по модулям тестовых расширений в сравнение не идут: тестовое расширение не видит
    # движок YAxUnit (другое расширение) и модули других расширений, конфигуратор пишет «Переменная не определена»
    # на каждый тест. Модуль теста, который не компилируется, видно в шаге «Модульные тесты».
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($extension in $unitTestExtensions) {
        $modules = Join-Path (Get-UtTempDir $extension) 'CommonModules'
        if (-not (Test-Path -LiteralPath $modules)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $modules -Filter '*.xml' -File)) { $names.Add([regex]::Escape($file.BaseName)) }
    }
    $parts = New-Object System.Collections.Generic.List[string]
    if ($names.Count -gt 0) { $parts.Add(('(ОбщийМодуль|CommonModule)\.({0})\.' -f ($names.ToArray() -join '|'))) }
    foreach ($extension in $unitTestExtensions) { $parts.Add(('^\{{?\[?{0}\b' -f [regex]::Escape($extension))) }
    # Сам движок тестов (UnitTestEngine): живёт только в тестовой базе, в рабочую не уходит. Его замечания
    # («YAXUNIT: Не найден метод ...» в проверке применимости - перехват обработчика, которого нет в конфигурации) не в счёт.
    $engine = [string](Get-Setting $cfg 'UnitTestEngine' 'YAXUNIT')
    if ($engine) { $parts.Add(('^\{{?\[?{0}\b' -f [regex]::Escape($engine))) }
    # ** Хлебников С.Ю. 20261202 Исключённые (ExcludedExtensions) и сторонние (CheckIgnoreExtensions) расширения не засоряют эталон проверок.
    foreach ($extension in @($excludedExtensions)) {
        if ($extension) { $parts.Add(('^\{{?\[?{0}\b' -f [regex]::Escape([string]$extension))) }
    }
    foreach ($extension in @(Get-Setting $cfg 'CheckIgnoreExtensions' @() | Where-Object { $_ })) {
        $parts.Add(('^\{{?\[?{0}\b' -f [regex]::Escape([string]$extension)))
    }
    # ** Хлебников С.Ю. 20261202 конец
    if ($parts.Count -eq 0) { return '' }
    return ('(' + ($parts.ToArray() -join ')|(') + ')')
}

function Get-UtLastResults {
    # Последний результат каждого теста «Модуль.Метод»: из unittests.txt прогонов гейта и прогонов тестов, свежие поверх старых.
    $files = New-Object System.Collections.Generic.List[object]
    foreach ($root in @((Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))), (Resolve-RootPath 'tests-runs'))) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.Name -ne 'operations' } | Sort-Object Name -Descending | Select-Object -First 30)) {
            $file = Join-Path $dir.FullName 'unittests.txt'
            if (Test-Path -LiteralPath $file) { $files.Add([pscustomobject]@{ Path = $file; Run = $dir.Name; Time = (Get-Item -LiteralPath $file).LastWriteTime }) }
        }
    }
    $map = @{}
    foreach ($entry in @($files.ToArray() | Sort-Object Time)) {
        foreach ($line in [System.IO.File]::ReadAllLines($entry.Path, [System.Text.Encoding]::UTF8)) {
            $parts = ([string]$line).TrimStart([char]0xFEFF).Split("`t")
            if ($parts.Length -lt 2) { continue }
            $key = $parts[1] -replace '\s*\[.*$', ''
            $message = ''
            if ($parts.Length -gt 2) { $message = $parts[2] }
            $map[$key] = [pscustomobject]@{ Status = $parts[0]; Run = $entry.Run; Message = $message }
        }
    }
    return $map
}

function Get-UtMenuCatalog {
    # Каталог для меню: по выгрузке temp (что сейчас в базе), а если её нет - по файлам tests\<имя>.
    param([string]$Extension)
    $tempDir = Get-UtTempDir $Extension
    $source = Join-Path $unitTestsDir $Extension
    foreach ($candidate in @(@($tempDir, ('выгрузка {0}' -f $baseKey)), @($source, ('файлы {0}' -f $source)))) {
        if (Test-Path -LiteralPath (Join-Path $candidate[0] 'Configuration.xml')) {
            $catalog = Get-UtCatalog -Dir $candidate[0] -Extension $Extension
            return [pscustomobject]@{ Catalog = $catalog; From = $candidate[1] }
        }
    }
    return $null
}

function Invoke-UtChild {
    # Служебный запуск гейта для тестов (run.ps1 -Tests ...) - тем же каналом ci.exe; потом посмотреть итог.
    param([string]$Mode, [string]$Filter = '')
    $childArgs = @{ Tests = $Mode }
    if ($script:GateOperation) { $childArgs['ParentOperationId'] = [IO.Path]::GetFileName($script:GateOperation.Dir) }
    if ($Filter) { $childArgs['TestFilter'] = $Filter }
    if ($UiChannel) { $childArgs['UiChannel'] = $UiChannel }
    try { & (Join-Path $Root 'run.ps1') @childArgs }
    catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
    Wait-UiAcknowledge -Label 'Вернуться к тестам'
}

function Show-UtCard {
    # Карточка теста: описание из шапки, последний результат; прогнать один, выключить/включить, открыть файл.
    param($Test, [string]$Extension, $Results)
    while ($true) {
        $notes = New-Object System.Collections.Generic.List[string]
        $notes.Add(('Тест: {0}' -f $Test.Key))
        if ($Test.Subsystem) { $notes.Add(('Подсистема: {0}' -f $Test.Subsystem)) }
        foreach ($pair in @(@('Проверяет', $Test.Checks), @('Как', $Test.How), @('Зачем', $Test.Why), @('Автор', $Test.Author))) {
            if ($pair[1]) { $notes.Add(('{0}: {1}' -f $pair[0], ($pair[1] -replace "`n", ' '))) } else { $notes.Add(('{0}: (не описано)' -f $pair[0])) }
        }
        if (@($Test.Tags).Count -gt 0) { $notes.Add(('Теги: {0}' -f (@($Test.Tags) -join ', '))) }
        if ($Test.Disabled) { $notes.Add(('ВЫКЛЮЧЕН: {0}' -f $Test.Disabled)) }
        if ($Results.ContainsKey($Test.Key)) {
            $last = $Results[$Test.Key]
            $text = 'Последний результат: {0} (прогон {1})' -f $last.Status, $last.Run
            if ($last.Message) { $text += (': ' + $last.Message) }
            $notes.Add($text)
        }
        else { $notes.Add('Последний результат: тест ещё не запускался') }
        foreach ($problem in @($Test.Problems)) { $notes.Add(('Замечание: {0}' -f $problem)) }
        $actions = New-Object System.Collections.Generic.List[object]
        $actions.Add([pscustomobject]@{ Key = 'run'; Label = ('Прогнать только этот тест в {0}' -f $baseKey) })
        if ($Test.Disabled) { $actions.Add([pscustomobject]@{ Key = 'enable'; Label = 'Включить (убрать @Выключен в файлах)' }) }
        else { $actions.Add([pscustomobject]@{ Key = 'disable'; Label = 'Выключить с причиной (@Выключен в файлах)' }) }
        $actions.Add([pscustomobject]@{ Key = 'open'; Label = ('Открыть файл модуля ({0}, строка {1})' -f $Test.File, $Test.Line) })
        $actions.Add([pscustomobject]@{ Key = 'back'; Label = 'Назад к списку' })
        $picked = Select-UiOne -Header $Test.Presentation -Items @($actions | ForEach-Object { $_.Label }) -Notes $notes.ToArray()
        if ($picked -lt 0 -or $actions[$picked].Key -eq 'back') { return }
        $source = Join-Path $unitTestsDir $Extension
        switch ($actions[$picked].Key) {
            'run' { Invoke-UtChild -Mode 'Run' -Filter $Test.Key; return }
            'open' {
                $file = Join-Path $source ($Test.File.Replace('/', '\'))
                if (-not (Test-Path -LiteralPath $file)) { $file = Join-Path (Get-UtTempDir $Extension) ($Test.File.Replace('/', '\')) }
                if (Test-Path -LiteralPath $file) { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"{0}"' -f $file) }
                else { Write-Host ("  Файла нет: {0}" -f $file) -ForegroundColor Yellow; Wait-UiAcknowledge -Label 'Вернуться к тесту' }
            }
            'disable' {
                $reason = Read-UiText -Prompt ('Почему выключаем {0} (попадёт в шапку теста)' -f $Test.Key) -CancelAsNull
                if (-not $reason) { continue }
                $mark = $reason
                if ($unitTestAuthor) { $mark = '{0} ({1} {2:yyyyMMdd})' -f $reason, $unitTestAuthor, (Get-Date) }
                try {
                    $path = Set-UtDisabled -Dir $source -Module $Test.Module -Method $Test.Method -Reason $mark
                    $Test.Disabled = $mark
                    Write-Host ("  Выключен в {0}. В {1} - после загрузки тестов (следующий прогон загрузит сам, или «Загрузить тесты в temp»)." -f $path, $baseKey) -ForegroundColor Green
                }
                catch { Write-Host ("  Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
                Wait-UiAcknowledge -Label 'Вернуться к тесту'
            }
            'enable' {
                try {
                    $path = Set-UtDisabled -Dir $source -Module $Test.Module -Method $Test.Method -Reason ''
                    $Test.Disabled = ''
                    Write-Host ("  Включен в {0}. В {1} - после загрузки тестов." -f $path, $baseKey) -ForegroundColor Green
                }
                catch { Write-Host ("  Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
                Wait-UiAcknowledge -Label 'Вернуться к тесту'
            }
        }
    }
}

function New-UtFromMenu {
    # «Новый тест по шаблону»: модуль (есть или новый в подсистеме), имя, описание - шапка и регистрация в файлах.
    param([string]$Extension)
    $source = Join-Path $unitTestsDir $Extension
    if (-not (Test-Path -LiteralPath (Join-Path $source 'Configuration.xml'))) {
        Write-Host ("  Файлов тестов нет ({0}): сначала «Забрать тесты из temp» или поставь комплект с тестами." -f $source) -ForegroundColor Yellow
        return
    }
    $catalog = Get-UtCatalog -Dir $source -Extension $Extension
    $modules = @($catalog.Modules | Where-Object { -not $_.Helper } | Sort-Object Name)
    $labels = @($modules | ForEach-Object { '{0} ({1}, тестов {2})' -f $_.Name, $_.Subsystem, $_.Tests }) + @('Новый модуль тестов')
    $index = Select-UiOne -Header ('Новый тест {0}: в какой модуль' -f $Extension) -Items $labels -Notes @('Модуль тестов - по соглашению YAxUnit: ОМ_<общий модуль>, Док_<документ>_МО, Спр_<справочник>_ММ и т.п.')
    if ($index -lt 0) { return }
    $moduleName = ''
    $subsystem = ''
    if ($index -eq $modules.Count) {
        $subsystems = Get-UtSubsystemList $source
        if ($subsystems.Count -eq 0) { Write-Host '  В файлах тестов нет подсистем.' -ForegroundColor Yellow; return }
        $subIndex = Select-UiOne -Header 'Подсистема нового модуля тестов' -Items @($subsystems | ForEach-Object { '{0} - {1}' -f $_.Path, $_.Synonym })
        if ($subIndex -lt 0) { return }
        $subsystem = $subsystems[$subIndex].Path
        $moduleName = Read-UiText -Prompt 'Имя модуля тестов (ОМ_<общий модуль>, Док_<документ>_МО ...)' -CancelAsNull
        if (-not $moduleName) { return }
    }
    else { $moduleName = $modules[$index].Name }
    $method = Read-UiText -Prompt 'Имя процедуры теста (латиница не нужна: ПлановаяДатаНеВВыходной)' -CancelAsNull
    if (-not $method) { return }
    $presentation = Read-UiText -Prompt '@Тест - что проверяет тест, одной фразой (это же имя теста в отчёте)' -CancelAsNull
    if (-not $presentation) { return }
    $checks = Read-UiText -Prompt '@Проверяет - объект и метод (CommonModule.Имя.Метод, Document.Имя.ОбработкаПроведения)' -CancelAsNull
    if (-not $checks) { return }
    $how = [string](Read-UiText -Prompt '@Как - как проверяем: данные, вызов, что сравниваем (можно потом в файле)')
    $why = [string](Read-UiText -Prompt '@Зачем - какая ошибка была, какое требование, номер ТЗ (можно потом в файле)')
    $tags = [string](Read-UiText -Prompt '@Теги через запятую (необязательно)')
    $author = $unitTestAuthor
    if (-not $author) { $author = [string](Read-UiText -Prompt '@Автор - Фамилия И.О. (дата добавится сама)') }
    $author = ('{0} {1:yyyyMMdd}' -f $author, (Get-Date)).Trim()
    if (-not $how) { $how = 'ОПИСАТЬ' }
    if (-not $why) { $why = 'ОПИСАТЬ' }
    try {
        if ($subsystem) { $path = New-UtModule -Dir $source -Name $moduleName -Subsystem $subsystem -Method $method -Presentation $presentation -Checks $checks -How $how -Why $why -Author $author -Tags $tags }
        else { $path = Add-UtTest -Dir $source -Module $moduleName -Method $method -Presentation $presentation -Checks $checks -How $how -Why $why -Author $author -Tags $tags }
        Write-Host ("  Тест-заготовка в {0}: допиши тело (там проверка-заглушка «Истина - это истина»). В {1} - после загрузки тестов." -f $path, $baseKey) -ForegroundColor Green
        if ($how -eq 'ОПИСАТЬ' -or $why -eq 'ОПИСАТЬ') { Write-Host '  В шапке стоит «ОПИСАТЬ»: допиши @Как и @Зачем.' -ForegroundColor Yellow }
    }
    catch { Write-Host ("  Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
}

function Show-UtMenu {
    # Меню «Тесты»: список с описаниями и последними результатами, прогон, новый тест, проверка описаний,
    # забрать из temp в файлы, загрузить из файлов в temp.
    while ($true) {
        $notes = New-Object System.Collections.Generic.List[string]
        foreach ($extension in $unitTestExtensions) {
            $source = Join-Path $unitTestsDir $extension
            $state = Read-KeyValueFile (Get-UtStatePath $extension)
            $line = '{0}: файлы {1}' -f $extension, $source
            if (-not (Test-Path -LiteralPath (Join-Path $source 'Configuration.xml'))) { $line += ' (нет)' }
            $loaded = [string](Get-Setting $state 'loaded' '')
            if ($loaded) { $line += ('; в {0} загружены {1}' -f $baseKey, $loaded) } else { $line += ('; гейт в {0} их ещё не грузил' -f $baseKey) }
            $taken = [string](Get-Setting $state 'taken' '')
            if ($taken) { $line += ('; забраны из {0} {1}' -f $baseKey, $taken) }
            $notes.Add($line)
        }
        $notes.Add(('Движок: расширение {0} в {1} ставится руками (см. readme.txt, раздел про модульные тесты).' -f $unitTestEngine, $baseKey))
        $items = @(
            [pscustomobject]@{ Key = 'list'; Label = 'Список тестов: описание, последний результат, прогнать один' },
            [pscustomobject]@{ Key = 'run'; Label = ('Прогнать все тесты в {0} (без комплекта и проверок)' -f $baseKey) },
            [pscustomobject]@{ Key = 'new'; Label = 'Новый тест по шаблону (в файлах)' },
            [pscustomobject]@{ Key = 'check'; Label = 'Проверить описания тестов в файлах' },
            [pscustomobject]@{ Key = 'take'; Label = ('Забрать тесты из {0} в файлы (после правки в конфигураторе)' -f $baseKey) },
            [pscustomobject]@{ Key = 'load'; Label = ('Загрузить тесты из файлов в {0}' -f $baseKey) },
            [pscustomobject]@{ Key = 'back'; Label = 'Назад' })
        $picked = Select-UiOne -Header 'Модульные тесты (YAxUnit)' -Items @($items | ForEach-Object { $_.Label }) -Notes $notes.ToArray()
        if ($picked -lt 0 -or $items[$picked].Key -eq 'back') { return }
        switch ($items[$picked].Key) {
            'run' { Invoke-UtChild -Mode 'Run' }
            'take' { Invoke-UtChild -Mode 'Take' }
            'load' { Invoke-UtChild -Mode 'Load' }
            'new' {
                foreach ($extension in $unitTestExtensions) { New-UtFromMenu -Extension $extension }
                Wait-UiAcknowledge -Label 'Вернуться к тестам'
            }
            'check' {
                $lines = New-Object System.Collections.Generic.List[string]
                foreach ($extension in $unitTestExtensions) {
                    $source = Join-Path $unitTestsDir $extension
                    if (-not (Test-Path -LiteralPath (Join-Path $source 'Configuration.xml'))) { $lines.Add(('{0}: файлов нет ({1})' -f $extension, $source)); continue }
                    $catalog = Get-UtCatalog -Dir $source -Extension $extension
                    $lines.Add(('{0}: тестов {1}, замечаний к описаниям {2}' -f $extension, @($catalog.Tests).Count, @($catalog.Problems).Count))
                    foreach ($problem in @($catalog.Problems)) { $lines.Add(('  ' + (Format-UtProblem $problem))) }
                }
                Show-UiPager -Lines $lines.ToArray() -Header 'Описания тестов в файлах'
            }
            'list' {
                $results = Get-UtLastResults
                while ($true) {
                    $entries = New-Object System.Collections.Generic.List[object]
                    $from = @()
                    foreach ($extension in $unitTestExtensions) {
                        $found = Get-UtMenuCatalog -Extension $extension
                        if ($null -eq $found) { continue }
                        $from += ('{0}: {1}' -f $extension, $found.From)
                        foreach ($test in @($found.Catalog.Tests | Sort-Object Subsystem, Key)) { $entries.Add([pscustomobject]@{ Test = $test; Extension = $extension }) }
                    }
                    if ($entries.Count -eq 0) {
                        Write-Host '  Тестов нет: ни выгрузки temp, ни файлов. Сначала прогон гейта или «Забрать тесты из temp».' -ForegroundColor Yellow
                        Wait-UiAcknowledge -Label 'Вернуться к тестам'
                        break
                    }
                    $labels = @($entries | ForEach-Object {
                            $mark = '  -  '
                            if ($results.ContainsKey($_.Test.Key)) { $mark = '[{0}]' -f $results[$_.Test.Key].Status }
                            if ($_.Test.Disabled) { $mark = '[ВЫКЛ]' }
                            $warn = ''
                            if (@($_.Test.Problems).Count -gt 0) { $warn = ' ! описание' }
                            '{0} {1} - {2}{3}' -f $mark, $_.Test.Key, $_.Test.Presentation, $warn
                        })
                    $index = Select-UiOne -Header ('Тесты ({0})' -f $entries.Count) -Items $labels -Notes (@('Каталог: ' + ($from -join '; ')) + @('Статус - последний результат из прогонов; «! описание» - замечания к шапке'))
                    if ($index -lt 0) { break }
                    Show-UtCard -Test $entries[$index].Test -Extension $entries[$index].Extension -Results $results
                    $results = Get-UtLastResults
                }
            }
        }
    }
}

#endregion

# Итоги прежних прогонов, которые не ушли в GitHub (прогон оборвался, не было связи), - до всего остального.
if ($showMainMenu -and (Test-OperationEnabled $cfg)) { Start-OperationSender $cfg $configPath }
if (-not ($Tests -or $SelfCheckGroup)) { Invoke-RunPublish -Pending } # ** Хлебников С.Ю. 20261120 служебные запуски не публикуются

function Invoke-MenuUpdate {
    param($MenuOffer = $null)
    $updateArgs = @{ Config = $configPath }
    if ($MenuOffer) { $updateArgs['MenuOffer'] = $MenuOffer }
    if ($UiChannel) { $updateArgs['UiChannel'] = $UiChannel }
    & (Join-Path $Root 'update.ps1') @updateArgs
    $updateCode = $LASTEXITCODE
    if ($updateCode -eq 10) {
        if ($UiChannel) {
            $afterUpdate = Read-UiChoice -Header 'Гейт обновлён, а работает ещё прежний. Что дальше?' -Keys @('1', '2') -Labels @('Перезапустить ci: новый откроется в этом же окне', 'Закрыть ci') -CancelKey '2' -DefaultKey '1' -Dock
            Send-UiClose -Restart:($afterUpdate -eq '1')
            if ($afterUpdate -eq '1') { Write-Host 'Гейт обновлён: перезапускаю ci.' -ForegroundColor Green }
            else { Write-Host 'Гейт обновлён: закрываю ci, новый - при следующем запуске.' -ForegroundColor Green }
            # Эту строку видно, только если ci.exe события close не знает (он старше этой кнопки).
            Write-Host 'Если окно ci осталось на этом экране - закрой его и открой снова.' -ForegroundColor DarkGray
        }
        else {
            Wait-UiAcknowledge -Label 'Закрыть'
            Write-Host 'Гейт обновлён: запусти гейт заново.' -ForegroundColor Green
        }
        exit 0
    }
}

function Write-MenuUpdateNote {
    param($State, [int]$QuestionId)
    if (-not $State.Checked) {
        try {
            if (-not $State.Worker) {
                # Собственный runspace читает каталог. Результат с адресом комплекта остаётся в памяти гейта.
                $State.Worker = [PowerShell]::Create()
                $null = $State.Worker.AddCommand((Join-Path $Root 'update.ps1')).AddParameter('Config', $configPath).AddParameter('Startup').AddParameter('ProbeOnly')
                $State.Task = $State.Worker.BeginInvoke()
            }
            if (-not $State.Task.IsCompleted) { return $false }
            $result = @($State.Worker.EndInvoke($State.Task))
            if ($State.Worker.HadErrors -or $result.Count -ne 1) { throw 'Проверка релизов не завершилась.' }
            $State.Offer = $result[0].Offer
            if ($State.Offer) {
                $State.Note = 'Доступна версия {0}. Нажмите m, чтобы обновить гейт.' -f $State.Offer.Release.Version
            }
        } catch { $State.Note = 'Не удалось проверить обновления. Нажмите m, чтобы повторить проверку.' }
        if ($State.Worker) { $State.Worker.Dispose(); $State.Worker = $null }
        $State.Checked = $true
    }
    if ($State.Note) { Send-UiEvent @{ kind = 'menu-note'; id = $QuestionId; detail = $State.Note } }
    if (-not $State.Offer) { $State.Note = '' }
    return $true
}

# Меню - при запуске без ключей (ключ -UiChannel от ci.exe не в счёт).
if ($showMainMenu) {
    $choice = ''
    $startupCheck = @{ Checked = $false; Worker = $null; Task = $null; Offer = $null; Note = '' }
    $menuIdle = $null
    if ($CheckUpdate -and $UiChannel -and (Get-Setting $cfg 'CheckUpdatesOnStartup' $true) -and [string](Get-Setting $cfg 'UpdateRepo' '')) {
        $menuIdle = { param($questionId) Write-MenuUpdateNote $startupCheck $questionId }
    }
    # Слоты меню: порядок строк - порядок пунктов на экране, у пункта - группа и своя клавиша. Клавиша не зависит от
    # того, какие условные пункты сейчас показаны (inbox пуст, прогон зелёный, подготовки нет): «d» - всегда
    # «Обновить рабочую базу». Новый пункт меню - новая строка здесь (клавиши - из 1-9, a-z, без повторов).
    $menuSlots = @(
        @('kit', 'Тестовая база', '1'), @('asis', 'Тестовая база', '2'), @('resume', 'Тестовая база', '3'),
        @('gitimport', 'Тестовая база', '4'), @('gitexport', 'Тестовая база', '5'), @('delivery', 'Тестовая база', 's'), @('accept', 'Тестовая база', '6'),
        @('runs', 'Тестовая база', '7'), @('tests', 'Тестовая база', '8'), @('templocks', 'Тестовая база', 'q'), @('erpupdatetemp', 'Тестовая база', 'x'),
        @('sitemigration', 'Перенос данных', 'w'),
        @('precheck', 'Рабочая база', '9'), @('applyprep', 'Рабочая база', 'a'), @('prepare', 'Рабочая база', 'b'),
        @('cancelprep', 'Рабочая база', 'c'), @('deploy', 'Рабочая база', 'd'), @('resumedeploy', 'Рабочая база', 'v'), @('rollback', 'Рабочая база', 'e'),
        @('basestate', 'Рабочая база', 'f'), @('prodclose', 'Рабочая база', 't'), @('prodopen', 'Рабочая база', 'u'), @('prodlocks', 'Рабочая база', 'r'), @('erpupdateprod', 'Рабочая база', 'y'),
        @('cmpext', 'Сравнить и забрать', 'g'), @('cmpepf', 'Сравнить и забрать', 'h'), @('pullext', 'Сравнить и забрать', 'i'),
        @('pullepf', 'Сравнить и забрать', 'j'), @('gitprod', 'Сравнить и забрать', 'k'),
        @('settings', 'Гейт', 'l'), @('update', 'Гейт', 'm'), @('stats', 'Гейт', 'n'), @('comcheck', 'Гейт', 'o'), @('exit', 'Гейт', 'p'))
    try {
    while ($true) {
        # inbox - заново на каждом круге меню: «Подтянуть из рабочей» кладёт туда новое.
        $inboxList = New-Object System.Collections.Generic.List[object]
        if (Test-Path -LiteralPath $inboxDir) { Add-InboxItems -Dir $inboxDir -Depth 0 -Items $inboxList }
        $usable = @($inboxList | Where-Object { $_.Usable })
        $unusable = @($inboxList | Where-Object { -not $_.Usable })
        # Подпись пункта не меняется; переменное (сколько в inbox, какой прогон, какая версия, что подготовлено) и
        # подробности - в пояснении: его показывают серым рядом с подписью.
        $menu = New-Object System.Collections.Generic.List[object]
        $closeNote = ''
        if ($usable.Count -gt 0) { $menu.Add((New-MenuItem 'kit' 'Прогон с обновлением из inbox' ('обновлений в inbox: {0}' -f $usable.Count))) }
        $menu.Add((New-MenuItem 'asis' 'Прогон на том, что есть в базе'))
        # Последний прогон не зелёный - его можно продолжить с упавшего шага, не гоняя всё заново.
        $resumeDir = Get-ResumeTargetDir
        $resumeHint = Get-ResumeMenuHint $resumeDir
        if ($resumeHint) { $menu.Add((New-MenuItem 'resume' 'Продолжить прогон с упавшего шага' $resumeHint)) }
        # Расширения и обработки через git (deploy.ps1 -GitImport/-GitExport, раздел 5.23).
        $gitRepo = [string](Get-Setting $cfg 'ExtensionsRepo' '')
        if ($gitRepo -and (Test-Path -LiteralPath (Join-Path $Root 'deploy.ps1'))) {
            $importBranch = [string](Get-Setting $cfg 'ExtensionsBranch' 'main')
            $menu.Add((New-MenuItem 'gitimport' 'Загрузить из git' ('в {0} из {1}, ветка {2}' -f $script:Base, $gitRepo, $importBranch)))
            $menu.Add((New-MenuItem 'gitexport' 'Выгрузить temp в git' ('правки {0} - веткой и pull request' -f $script:Base)))
            # Приёмка поставок подрядчика (раздел 5.26): «Входящие» -> git -> CI -> temp -> гейт.
            $deliveryWaiting = 0
            if (Test-Path -LiteralPath $deliveryInboxDir) { $deliveryWaiting = @(Get-ChildItem -LiteralPath $deliveryInboxDir -ErrorAction SilentlyContinue).Count }
            $deliveryOpen = 0
            $deliveryIndex = Join-Path $deliveryStoreDir 'open.txt'
            if (Test-Path -LiteralPath $deliveryIndex) { $deliveryOpen = @([System.IO.File]::ReadAllLines($deliveryIndex) | Where-Object { $_ }).Count }
            $menu.Add((New-MenuItem 'delivery' 'Приёмка поставок' ('во «Входящих» {0}, в работе {1}' -f $deliveryWaiting, $deliveryOpen)))
            $menu.Add((New-MenuItem 'gitprod' 'Снимок внешних обработок рабочей в git' ('ветка {0}, рабочую только читает' -f [string](Get-Setting $cfg 'ExtensionsProdBranch' 'prod'))))
        }
        $acceptable = Get-AcceptableRun
        if ($null -ne $acceptable) {
            $menu.Add((New-MenuItem 'accept' 'Принять новое последнего прогона в эталон' ('{0}, {1}' -f $acceptable.Dir.Name, (Get-RunListText $acceptable.Verdict))))
        }
        $menu.Add((New-MenuItem 'runs' 'Результаты последних прогонов'))
        $siteMigrationMenu = Join-Path $Root 'site-migration\menu.ps1'
        if (Test-Path -LiteralPath $siteMigrationMenu -PathType Leaf) {
            $menu.Add((New-MenuItem 'sitemigration' 'Перенос УТ и бухгалтерии' 'запуск, настройки баз и результаты переноса'))
        }
        if ($unitTestExtensions.Count -gt 0) { $menu.Add((New-MenuItem 'tests' 'Модульные тесты' ('список, прогон, новый тест, забрать из {0}' -f $script:Base))) }
        $menu.Add((New-MenuItem 'stats' 'Статистика длительностей' 'план и факт'))
        $menu.Add((New-MenuItem 'settings' 'Настройки гейта'))
        if ([string](Get-Setting $cfg 'UpdateRepo' '')) { $menu.Add((New-MenuItem 'update' 'Обновить гейт из GitHub' ('стоит {0}' -f $script:GateVersion))) }
        if (Test-Path -LiteralPath (Join-Path $Root 'deploy.ps1')) {
            $menu.Add((New-MenuItem 'deploy' 'Обновить рабочую базу' 'за один заход, без подготовки'))
            $deployDir = Resolve-RootPath ([string](Get-Setting $cfg 'DeployDir' 'deploy'))
            $deployHint = Get-DeployResumeMenuHint $deployDir ([string](Get-Setting $cfg 'ProdBase' ''))
            if ($deployHint) { $menu.Add((New-MenuItem 'resumedeploy' 'Продолжить обновление с проваленного шага' $deployHint)) }
            # Обновление в два приёма (deploy.ps1 -Prepare/-ApplyPrepared/-CancelPrepared): подготовка - без блокировок,
            # пользователи работают; что подготовлено - в deploy\prepared.json.
            $preparedFile = Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'DeployDir' 'deploy'))) 'prepared.json'
            $preparedState = $null
            $preparedBroken = $false
            if (Test-Path -LiteralPath $preparedFile) {
                try { $preparedState = [System.IO.File]::ReadAllText($preparedFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json }
                catch { $preparedBroken = $true }
            }
            if ($null -eq $preparedState -and -not $preparedBroken) {
                $menu.Add((New-MenuItem 'prepare' 'Подготовить обновление рабочей' 'копии и загрузка без применения, пользователи работают'))
            }
            else {
                $preparedNames = @(foreach ($preparedItem in @(Get-UiField $preparedState 'extensions' @())) { [string](Get-UiField $preparedItem 'name' '') }) -join ', '
                $preparedTime = [string](Get-UiField $preparedState 'timeText' '?')
                if ($null -ne $preparedState -and -not [bool](Get-UiField $preparedState 'partial' $false)) {
                    $menu.Add((New-MenuItem 'applyprep' 'Обновить рабочую подготовленным' ('{0}; подготовлено {1}' -f $preparedNames, $preparedTime)))
                }
                $menu.Add((New-MenuItem 'prepare' 'Подготовить обновление рабочей' 'заново: прошлая подготовка отменяется'))
                $menu.Add((New-MenuItem 'cancelprep' 'Отменить подготовку рабочей' 'вернуть расширения к применённым версиям'))
            }
            $menu.Add((New-MenuItem 'basestate' 'Показать состояние баз' 'блокировки и сеансы'))
            # ** Хлебников С.Ю. 20261120 Закрыть рабочую для пользователей и открыть (deploy.ps1 -CloseBase/-OpenBase). Закрыта -
            # есть deploy\close\closed-<рабочая>.json: тогда вместо «Закрыть» - «Открыть» и строка над меню.
            $closeProd = [string](Get-Setting $cfg 'ProdBase' '')
            $closeFile = ''
            if ($closeProd) { $closeFile = Join-Path (Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'DeployDir' 'deploy'))) 'close') ('closed-{0}.json' -f $closeProd) }
            if ($closeFile -and (Test-Path -LiteralPath $closeFile)) {
                $closeHint = 'снять блокировки, поставленные закрытием'
                try {
                    $closeState = [System.IO.File]::ReadAllText($closeFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                    $closeWhen = [string](Get-UiField $closeState 'closedAt' '')
                    if ([string](Get-UiField $closeState 'status' '') -ne 'closed') { $closeHint = 'закрытие не закончено - снять то, что оно поставило' }
                    elseif ($closeWhen) { $closeHint = ('закрыта {0}, вход до {1}' -f $closeWhen, [string](Get-UiField $closeState 'until' '?')) }
                }
                catch { $closeHint = 'файл закрытия не читается - смотри «Показать состояние баз»' }
                $menu.Add((New-MenuItem 'prodopen' 'Открыть рабочую базу' $closeHint))
                $closeNote = ('рабочая {0} закрыта гейтом для пользователей ({1}): открыть - «Открыть рабочую базу»' -f $closeProd, $closeHint)
            }
            else {
                $closeMinutes = [double](Get-Setting $cfg 'CloseWarnMinutes' 10)
                $closeWarnText = 'сразу'
                if ($closeMinutes -gt 0) { $closeWarnText = ('через {0} мин' -f $closeMinutes) }
                $menu.Add((New-MenuItem 'prodclose' 'Закрыть рабочую базу' ('предупредить пользователей, {0} завершить сеансы, запретить вход и регламентные' -f $closeWarnText)))
            }
            # ** Хлебников С.Ю. 20261120 конец
            # Блокировки руками (deploy.ps1 -ManualLocks): поставить или снять, каждое изменение - выбором человека.
            $menu.Add((New-MenuItem 'templocks' 'Блокировки тестовой базы' ('{0}: поставить или снять начало сеансов, регламентные задания' -f $script:Base)))
            $menu.Add((New-MenuItem 'prodlocks' 'Блокировки рабочей базы' ('{0}: поставить или снять начало сеансов, регламентные задания' -f [string](Get-Setting $cfg 'ProdBase' 'рабочая'))))
            # Автоматическое обновление типовой конфигурации (deploy.ps1 -ErpUpdateTemp / -ErpUpdateProd).
            $erpUpdRel = [string](Get-Setting $cfg 'ErpUpdatesDir' 'erp-updates')
            if (-not $erpUpdRel) { $erpUpdRel = 'erp-updates' }
            $erpUpdDir = Resolve-RootPath $erpUpdRel
            $erpKitCount = 0
            if (Test-Path -LiteralPath $erpUpdDir -PathType Container) {
                $erpKitCount = @(Get-ChildItem -LiteralPath $erpUpdDir -Directory -ErrorAction SilentlyContinue).Count
            }
            $erpTempHint = if ($erpKitCount -gt 0) { 'комплектов в {0}: {1}' -f $erpUpdRel, $erpKitCount } else { 'положите комплект в {0}\<версия>' -f $erpUpdRel }
            $menu.Add((New-MenuItem 'erpupdatetemp' 'Обновить конфигурацию ERP (тестовая)' $erpTempHint))
            $erpMarkerDir = Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'DeployDir' 'deploy'))) 'erp-update'
            $erpReadyVers = @()
            if (Test-Path -LiteralPath $erpMarkerDir -PathType Container) {
                $erpReadyVers = @(Get-ChildItem -LiteralPath $erpMarkerDir -Filter 'temp-*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | ForEach-Object { $_.BaseName.Substring(5) })
            }
            $erpProdHint = if ($erpReadyVers.Count -gt 0) { 'проверено на тестовой: {0}' -f ($erpReadyVers -join ', ') } else { 'сначала обновите и проверьте тестовую' }
            $menu.Add((New-MenuItem 'erpupdateprod' 'Обновить конфигурацию ERP (рабочая)' $erpProdHint))
            $menu.Add((New-MenuItem 'comcheck' 'Проверка внешнего соединения (COM)' ('с {0}: как читаются расширения, только читает' -f $script:Base)))
            $menu.Add((New-MenuItem 'cmpext' 'Сравнить расширения' 'рабочая и temp'))
            $menu.Add((New-MenuItem 'cmpepf' 'Сравнить внешние обработки' 'рабочая и temp'))
            $menu.Add((New-MenuItem 'precheck' 'Проверка рабочей перед обновлением' 'что изменит загрузка, каких настроек нет; только читает'))
            $menu.Add((New-MenuItem 'rollback' 'Откатить изменения выпуска' 'выбрать выпуск и посмотреть, какие расширения и обработки вернутся'))
            $menu.Add((New-MenuItem 'pullext' 'Подтянуть расширения из рабочей' 'в inbox'))
            $menu.Add((New-MenuItem 'pullepf' 'Подтянуть обработки из рабочей' 'в inbox'))
        }
        $menu.Add((New-MenuItem 'exit' 'Выход'))
        $notes = @()
        # Итог ночного прогона (nightly.ps1) - первой строкой: его смотрят утром.
        $nightlyLast = Join-Path $Root 'nightly\last.json'
        if (Test-Path -LiteralPath $nightlyLast) {
            try {
                $nightly = [System.IO.File]::ReadAllText($nightlyLast, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                $nightlyNames = @{ GREEN = 'ЗЕЛЁНЫЙ'; YELLOW = 'ЖЁЛТЫЙ'; RED = 'КРАСНЫЙ'; NONE = 'итога нет' }
                $nightlyVerdict = [string]$nightly.verdict
                if ($nightlyNames.ContainsKey($nightlyVerdict)) { $nightlyVerdict = $nightlyNames[$nightlyVerdict] }
                $nightlyNote = "ночной прогон {0}: {1}, прогон {2}" -f $nightly.time, $nightlyVerdict, $nightly.runId
                $nightlyMode = [string](Get-UiField $nightly 'mode' '')
                if ($nightlyMode) { $nightlyNote += (' · ' + $nightlyMode) }
                $nightlyCommit = [string](Get-UiField $nightly 'commit' '')
                if ($nightlyCommit) { $nightlyNote += (' · ' + $nightlyCommit.Substring(0, [Math]::Min(7, $nightlyCommit.Length))) }
                $nightlyTime = [datetime]::MinValue
                if ([datetime]::TryParseExact([string]$nightly.time, 'yyyy-MM-dd HH:mm:ss', $null, [System.Globalization.DateTimeStyles]::None, [ref]$nightlyTime) -and ((Get-Date) - $nightlyTime).TotalHours -gt 36) {
                    $nightlyNote += ' - давно: проверь задание (.\nightly.ps1 -Status)'
                }
                $notes += $nightlyNote
            }
            catch { $notes += 'ночной прогон: nightly\last.json не читается' }
        }
        # ** Хлебников С.Ю. 20261120 Рабочая закрыта гейтом - строкой над меню, пока не откроют.
        if ($closeNote) { $notes += $closeNote }
        if ($usable.Count -eq 0) { $notes += 'в inbox нет обновлений расширений и обработок: прогон с обновлением недоступен' }
        # На экран - в порядке слотов: группа за группой, заголовок группы - у её первого показанного пункта.
        $menuShown = New-Object System.Collections.Generic.List[object]
        $menuSections = New-Object System.Collections.Generic.List[string]
        $menuKeys = New-Object System.Collections.Generic.List[string]
        $menuGroup = ''
        foreach ($slot in $menuSlots) {
            foreach ($entry in @($menu | Where-Object { $_.Key -eq $slot[0] })) {
                $menuShown.Add($entry)
                if ($slot[1] -ne $menuGroup) { $menuSections.Add([string]$slot[1]) } else { $menuSections.Add('') }
                $menuGroup = [string]$slot[1]
                $menuKeys.Add([string]$slot[2])
            }
        }
        if ($menuShown.Count -ne $menu.Count) {
            $slotNames = @($menuSlots | ForEach-Object { $_[0] })
            throw ('у пункта меню нет слота в $menuSlots: {0}' -f (@($menu | Where-Object { $slotNames -notcontains $_.Key } | ForEach-Object { $_.Key }) -join ', '))
        }
        $picked = Select-UiOne -MainMenu -OnIdle $menuIdle -Header ("Гейт расширений: {0} на {1}" -f $script:Base, $script:Server) -Items @($menuShown | ForEach-Object { $_.Label }) -Notes $notes -Sections $menuSections.ToArray() -Keys $menuKeys.ToArray() -Hints @($menuShown | ForEach-Object { [string]$_.Hint })
        if ($picked -lt 0) { $choice = 'exit' } else { $choice = $menuShown[$picked].Key }
        if ($choice -eq 'exit') { Write-Host 'Выход.'; Send-UiClose; exit 0 }
        # Экран ci.exe - с чистого листа: шаги и вердикт прошлого действия не должны висеть над следующим.
        Send-UiReset
        # ** Хлебников С.Ю. 20261124 Прогоны уже публикует run.ps1, действия с базами и Git — deploy.ps1.
        $previousOperation = $script:UiOperation
        $menuOperation = $null
        $menuStatus = 'closed'
        if ($choice -in @('asis','kit')) { Start-RunTelemetry 'run' }
        if ($choice -in @('accept','stats','tests','runs')) {
            $menuOperation = Start-GateOperation $cfg $configPath $choice
            $script:GateOperation = $menuOperation
            $script:UiOperation = $menuOperation
        }
        try {
        # ** Хлебников С.Ю. 20261124 конец
        if ($choice -eq 'deploy') {
            if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -UiChannel $UiChannel } else { & (Join-Path $Root 'deploy.ps1') }
            exit $LASTEXITCODE
        }
        if ($choice -eq 'resumedeploy') {
            if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -Resume -UiChannel $UiChannel -Config $configPath } else { & (Join-Path $Root 'deploy.ps1') -Resume -Config $configPath }
            exit $LASTEXITCODE
        }
        if ($choice -eq 'applyprep') {
            if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -ApplyPrepared -UiChannel $UiChannel } else { & (Join-Path $Root 'deploy.ps1') -ApplyPrepared }
            exit $LASTEXITCODE
        }
        if ($choice -eq 'prepare' -or $choice -eq 'cancelprep') {
            # Подготовка и её отмена: без блокировок и сеансов рабочей - и обратно в меню, там появится
            # «Обновить рабочую подготовленным».
            $prepareArgs = @{ Prepare = ($choice -eq 'prepare'); CancelPrepared = ($choice -eq 'cancelprep') }
            if ($UiChannel) { $prepareArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @prepareArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'rollback') {
            if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -Rollback -UiChannel $UiChannel } else { & (Join-Path $Root 'deploy.ps1') -Rollback }
            exit $LASTEXITCODE
        }
        if ($choice -eq 'cmpext' -or $choice -eq 'cmpepf') {
            # Только чтение: разница temp и рабочей - и обратно в меню.
            $compareArgs = @{ CompareExtensions = ($choice -eq 'cmpext'); CompareProcessings = ($choice -eq 'cmpepf') }
            if ($UiChannel) { $compareArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @compareArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'precheck') {
            # Только чтение: «Выполнить после обновления» в рабочей в режиме precheck - и обратно в меню.
            try {
                if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -ProdPreCheck -UiChannel $UiChannel } else { & (Join-Path $Root 'deploy.ps1') -ProdPreCheck }
            }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'comcheck') {
            # Только чтение, только temp: каким способом через внешнее соединение читаются расширения - и обратно в меню.
            try {
                if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -ComCheck -UiChannel $UiChannel } else { & (Join-Path $Root 'deploy.ps1') -ComCheck }
            }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'templocks' -or $choice -eq 'prodlocks') {
            $locksWhich = 'Temp'
            if ($choice -eq 'prodlocks') { $locksWhich = 'Prod' }
            try {
                if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -ManualLocks -LocksBase $locksWhich -UiChannel $UiChannel }
                else { & (Join-Path $Root 'deploy.ps1') -ManualLocks -LocksBase $locksWhich }
            }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'prodclose' -or $choice -eq 'prodopen') {
            # ** Хлебников С.Ю. 20261120 Закрыть или открыть рабочую (deploy.ps1 -CloseBase/-OpenBase) - и обратно в меню.
            $closeArgs = @{ LocksBase = 'Prod'; CloseBase = ($choice -eq 'prodclose'); OpenBase = ($choice -eq 'prodopen') }
            if ($UiChannel) { $closeArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @closeArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'basestate') {
            # Только чтение: блокировки и сеансы temp и рабочей - и обратно в меню.
            try {
                if ($UiChannel) { & (Join-Path $Root 'deploy.ps1') -BaseState -UiChannel $UiChannel } else { & (Join-Path $Root 'deploy.ps1') -BaseState }
            }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'delivery') {
            # Приёмка поставок (deploy.ps1 -Delivery, раздел 5.26): вопросы - только решения по поставке. Потом - в меню.
            $deliveryArgs = @{ Delivery = $true }
            if ($UiChannel) { $deliveryArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @deliveryArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'erpupdatetemp' -or $choice -eq 'erpupdateprod') {
            $erpArgs = @{ ErpUpdateTemp = ($choice -eq 'erpupdatetemp'); ErpUpdateProd = ($choice -eq 'erpupdateprod'); Config = $configPath }
            if ($UiChannel) { $erpArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @erpArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'gitimport' -or $choice -eq 'gitexport' -or $choice -eq 'gitprod') {
            # Загрузить из git - проверка правок temp, потом обычный прогон с тем, что изменилось в main (его ведёт
            # deploy.ps1 отдельным процессом run.ps1); выгрузить - коммит или ветка и pull request; снимок рабочей -
            # её внешние обработки в ветку prod. Потом - в меню.
            $gitArgs = @{ GitImport = ($choice -eq 'gitimport'); GitExport = ($choice -eq 'gitexport'); GitProd = ($choice -eq 'gitprod') }
            if ($choice -eq 'gitimport') {
                $gitArgs['GitImportMenuTarget'] = @{ Server = $script:Server; Base = $script:Base; Repo = $gitRepo; Branch = $importBranch }
                $gitArgs['Config'] = $configPath
            }
            if ($UiChannel) { $gitArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @gitArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'pullext' -or $choice -eq 'pullepf') {
            # Взять из рабочей в inbox и вернуться в меню: новое уже в списке «Прогон с обновлением из inbox».
            $pullArgs = @{ PullExtensions = ($choice -eq 'pullext'); PullProcessings = ($choice -eq 'pullepf') }
            if ($UiChannel) { $pullArgs['UiChannel'] = $UiChannel }
            try { & (Join-Path $Root 'deploy.ps1') @pullArgs }
            catch { Write-Host ("Не получилось: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'update') {
            # update.ps1: релизы GitHub, выбрать, поставить. Код 10 - поставлен: скрипты и ci.exe на диске уже новые,
            # а работают прежние. Меню здесь больше не открывается: в ci.exe - перезапустить его или закрыть (событие
            # close, новый ci.exe - в этом же окне), в консоли - выйти.
            $menuIdle = $null
            $offer = $startupCheck.Offer
            $startupCheck.Offer = $null
            Invoke-MenuUpdate -MenuOffer $offer
            if (-not $offer -or $LASTEXITCODE -ne 0) { Wait-UiAcknowledge }
            continue
        }
        if ($choice -eq 'settings') {
            # Настройки читаются при старте скрипта: после правки меню начинается заново.
            if ($UiChannel) { & (Join-Path $Root 'settings.ps1') -UiChannel $UiChannel } else { & (Join-Path $Root 'settings.ps1') }
            Write-Host 'Чтобы гейт взял новые настройки, запусти его заново (в ci - Enter или Esc).'
            exit 0
        }
        if ($choice -eq 'accept') {
            Invoke-AcceptBaseline -RunPath $acceptable.Dir.FullName -AskKeepFailures -MenuRun $acceptable
            Wait-UiAcknowledge
            continue
        }
        if ($choice -eq 'stats') {
            Show-UiPager -Lines @(Get-StatReportLines) -Header 'Статистика длительностей шагов'
            continue
        }
        if ($choice -eq 'sitemigration') {
            try { & $siteMigrationMenu -GateRoot $Root -GateSettings $cfg }
            catch { Write-Host ("  Перенос данных: {0}" -f $_.Exception.Message) -ForegroundColor Red }
            continue
        }
        if ($choice -eq 'tests') {
            Show-UtMenu
            continue
        }
        if ($choice -eq 'resume') {
            $script:ResumeRequest = Read-MenuResumeRequest -Dir $resumeDir -InboxList $inboxList.ToArray()
            if ($null -eq $script:ResumeRequest) { continue }
            break
        }
        if ($choice -ne 'runs') { break }
        Show-RecentRuns
        if ($null -ne $script:ResumeRequest) { $choice = 'resume'; break }
        # ** Хлебников С.Ю. 20261124 Записываем также выход из пункта меню и исключение.
        } catch { $menuStatus = 'failed'; throw }
        finally {
            if ($menuOperation) {
                if ($menuOperation.FinalStatus) { $menuStatus = $menuOperation.FinalStatus }
                Write-OperationEvent $menuOperation 'finish' @{status=$menuStatus}
            }
            if ($script:RunTelemetry) {
                $script:GateOperation = $script:RunTelemetry
                $script:UiOperation = $script:RunTelemetry
            } else {
                $script:GateOperation = $previousOperation
                $script:UiOperation = $previousOperation
            }
        }
        # ** Хлебников С.Ю. 20261124 конец
    }
    } finally {
        if ($startupCheck.Worker) {
            try { $startupCheck.Worker.Stop() } finally { $startupCheck.Worker.Dispose() }
        }
    }

    if ($choice -eq 'kit') {
        # Отметить обновления. У одного расширения или обработки - одно обновление: два экземпляра в комплекте нельзя.
        $shown = @($usable)
        $labels = @($shown | ForEach-Object { '{0}  {1}' -f $_.Relative, $_.Note })
        $notes = @($unusable | ForEach-Object { 'недоступно: {0} - {1}' -f $_.Relative, $_.Note })
        $preselected = @()
        while ($true) {
            $kitGroups = @($shown | ForEach-Object { @($_.Names) -join '|' })
            $picked = Select-UiMany -Header 'Что грузим в erp_temp' -Items $labels -Preselected $preselected -Notes $notes -Groups $kitGroups
            if ($null -eq $picked) { Complete-RunTelemetry 'cancelled' 0; Write-Host 'Отмена.'; exit 0 }
            $selectedItems = @($picked | ForEach-Object { $shown[$_] })
            $seen = @{}
            $clash = ''
            foreach ($item in $selectedItems) {
                foreach ($name in @($item.Names)) {
                    if ($seen.ContainsKey($name)) { $clash = $name }
                    $seen[$name] = $true
                }
            }
            if (-not $clash) { break }
            Write-Host ("  {0} отмечено дважды: оставь одно обновление." -f $clash) -ForegroundColor Yellow
            $preselected = @($picked)
        }
        $script:MenuItems = @($selectedItems)
    }
}
# Продолжение ключом -Resume: план - как в меню, этап - -FromStep или первый упавший.
if ($Resume) {
    if ($Kit -or $Tests -or $SelfCheckGroup -or $SkipChecks -or $SkipCanary -or $SkipSelfCheck -or $FreshBefore) {
        throw 'С -Resume нельзя -Kit, -Tests, -SelfCheckGroup, -SkipChecks, -SkipCanary, -SkipSelfCheck и -FreshBefore: продолжение берёт комплект и шаги прежнего прогона.'
    }
    $resumeDir = ''
    if ($Resume -ieq 'last') { $resumeDir = Get-ResumeTargetDir }
    else {
        foreach ($candidate in @((Resolve-RootPath $Resume), (Join-Path (Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))) $Resume))) {
            if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Container)) { $resumeDir = (Resolve-Path -LiteralPath $candidate).ProviderPath; break }
        }
    }
    if (-not $resumeDir) { throw ("Нет прогона для продолжения: {0}" -f $Resume) }
    $resumePlan = Get-ResumePlan -Dir $resumeDir -InboxList (Get-InboxList)
    if (-not $resumePlan.Ok) { throw ("Продолжить прогон {0} нельзя: {1}" -f (Split-Path -Leaf $resumeDir), $resumePlan.Reason) }
    $resumePhase = $resumePlan.Default
    if ($FromStep) { $resumePhase = Resolve-ResumeFromStep -Plan $resumePlan -Text $FromStep }
    $cliRequest = New-ResumeRequest -Plan $resumePlan -Phase $resumePhase
    foreach ($line in (Get-ResumeRequestLines $cliRequest)) { Write-Host ('  ' + $line) }
    if ($cliRequest.Unverified) {
        $sure = $null
        if (Test-UiCanAsk) { $sure = Confirm-Ui -Question ('Проверить базу не с чем. В {0} после прогона {1} ничего не загружали и не правили?' -f $baseKey, $resumePlan.Name) -Yes 'Не меняли, продолжить' -No 'Выйти' }
        if ($sure -ne $true) { throw 'Продолжение отменено: базу проверить не с чем, а подтверждения, что её не меняли, нет.' }
    }
    $script:ResumeRequest = $cliRequest
}
elseif ($FromStep) { throw '-FromStep - только вместе с -Resume.' }
$checkOnly = @(Get-Setting $cfg 'CheckOnly' @() | Where-Object { $_ })
if ($FullCheckConfig) { $checkOnly = @() }
$fastEpfBuild = [bool](Get-Setting $cfg 'FastEpfBuild' $true)
$useIbcmdMetaIb = [bool](Get-Setting $cfg 'UseIbcmdMetaIb' $true)
$ibcmdExe = [string](Get-Setting $cfg 'IbcmdExe' '1c-ibcmd\bin\ibcmd.exe')
$script:IbcmdMissingLogged = $false
$script:MetaIbNeedsSync = $false
$script:DetectedConfigVersion = ''
$cacheProcessingBuilds = [bool](Get-Setting $cfg 'CacheProcessingBuilds' $true)
$fullCheckRemindRuns = [int](Get-Setting $cfg 'FullCheckRemindRuns' 10)
$partialExtLoad = [bool](Get-Setting $cfg 'PartialExtLoad' $true)
$parallelCheckCanApply = [bool](Get-Setting $cfg 'ParallelCheckCanApply' $false)
$batchProcessingRegister = [bool](Get-Setting $cfg 'BatchProcessingRegister' $false)

$timeoutLoadSec = 60 * [int](Get-Setting $cfg 'TimeoutLoadMin' 30)
$timeoutUpdateSec = 60 * [int](Get-Setting $cfg 'TimeoutUpdateMin' 120)
$timeoutCheckSec = 60 * [int](Get-Setting $cfg 'TimeoutCheckMin' 120)

$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$runsRoot = Resolve-RootPath ([string](Get-Setting $cfg 'RunsDir' 'runs'))
# Захватываем имя атомарно: два процесса в одну секунду не должны писать в один журнал.
if (-not $Tests -and -not $SelfCheckGroup) {
    $null = [IO.Directory]::CreateDirectory($runsRoot)
    while ($true) {
        $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
        $RunDir = Join-Path $runsRoot $runId
        try { New-Item -ItemType Directory -Path $RunDir -ErrorAction Stop | Out-Null; break }
        catch [IO.IOException] {
            if (-not [IO.Directory]::Exists($RunDir)) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
    $script:ActiveRunMarker = Join-Path $runsRoot ('active-run.{0}.pid' -f $PID)
    try {
        $markerProc = Get-Process -Id $PID
        [System.IO.File]::WriteAllText($script:ActiveRunMarker, ('run|{0}|{1}|{2}' -f $runId, $PID, $markerProc.StartTime.ToString('o')), $Utf8Bom)
    } catch { $script:ActiveRunMarker = '' }
}
# Служебные запуски для тестов (-Tests) - в tests-runs: в список прогонов гейта и в эталон они не попадают.
if ($Tests) { $RunDir = Join-Path (Resolve-RootPath 'tests-runs') ('{0}-{1}' -f $runId, $Tests.ToLowerInvariant()) }
# ** Хлебников С.Ю. 20261120 Замеры одной группы самопроверки (-SelfCheckGroup) - в selfcheck-runs: имя папки - время запуска.
if ($SelfCheckGroup) { $RunDir = Join-Path (Resolve-RootPath 'selfcheck-runs') $runId }
if ($Tests -or $SelfCheckGroup) { New-Item -ItemType Directory -Path $RunDir -Force | Out-Null }
$script:RunLogPath = Join-Path $RunDir 'run.log'
if ($UiChannel) { Send-UiEvent @{ kind = 'run-log'; text = $script:RunLogPath } }
$script:Steps = New-Object System.Collections.Generic.List[object]
# Сведения для продолжения прогона с упавшего шага: шаги по ходу (steps.jsonl), этапы и комплект (resume.json).
$kitItems = @()
$kitProcessings = @()
if (-not ($Tests -or $SelfCheckGroup)) {
    if ($ParentOperationId -cmatch '^\d{8}-\d{6}-[a-f0-9]{32}$') {
        try { [IO.File]::WriteAllText((Join-Path $RunDir 'parent-operation.id'), $ParentOperationId) }
        catch { Write-Warning 'Не удалось записать связь прогона с вызывающей операцией.' }
    }
    $runFields = @{run=$runId;stage='prepare';title='Подготовка прогона'}
    if ($cfg['RunProgressToGit']) { $runFields.artifacts = @("live/$runId.txt") }
    Write-OperationEvent $script:RunTelemetry 'step' $runFields
    $script:StepsLogPath = Join-Path $RunDir 'steps.jsonl'
    $script:RunState = [ordered]@{
        version = 1; runId = $runId; baseKey = $baseKey; gateVersion = $script:GateVersion
        root = $runId; from = ''; start = ''
        phases = [ordered]@{}; kit = $null
        referenceSnapshotDir = ''; exchangeBefore = ''; metricsBeforeSaved = $false; accepted = $false
    }
    # Итог в GitHub: какой процесс ведёт прогон - чтобы потом отличить живой прогон от оборвавшегося.
    if ([string](Get-Setting $cfg 'RunReportRepo' '')) {
        try {
            if ($null -ne $script:ResumeReport) {
                Move-GateOperationToRun -Context $script:ResumeReport -RunDir $RunDir
                if (-not $script:ResumeReport.Done) { throw 'Не удалось передать отчёт в папку продолжения.' }
            }
            else {
                $operation = 'run'
                if ($null -ne $script:ResumeRequest) { $operation = 'resume' }
                $launch = New-GateLaunchMetadata -Operation $operation
                $launch['repo'] = [string]$cfg.RunReportRepo
                $launch['filesRoute'] = Get-GateRunFilesRoute $cfg
                Save-GateReportJson -Path (Join-Path $RunDir 'run-launch.json') -Value $launch
            }
            # pid.txt появляется последним: до этого оборванное продолжение досылается как отдельная операция.
            $selfProcess = Get-Process -Id $PID
            [System.IO.File]::WriteAllText((Join-Path $RunDir 'pid.txt'), ('{0}|{1}' -f $PID, $selfProcess.StartTime.ToString('o')), $Utf8Bom)
            $script:PublishRunDir = $RunDir
            $script:ResumeReport = $null
        }
        catch {
            if ($null -ne $script:ResumeReport) { $script:ResumeReport.Done = $false }
            Write-Host ('Не записаны сведения о запуске гейта: {0}' -f $_.Exception.Message) -ForegroundColor Yellow
        }
        if (-not $script:RunTelemetry -and $script:PublishRunDir -and (Get-Setting $cfg 'RunProgressToGit' $false) -and [string](Get-Setting $cfg 'RunFilesRepo' '')) {
            try {
                # Задание принадлежит процессу прогона. Сетевое ожидание не задерживает проверки 1С.
                $null = Start-Job -ArgumentList (Join-Path $Root 'publish.ps1'), $configPath, $RunDir -ScriptBlock {
                    param($publisher, $profilePath, $dir)
                    & $publisher -WatchProgress -Config $profilePath -RunDir $dir
                } -ErrorAction Stop
            } catch { Write-RunLog ('Не запущена промежуточная публикация: ' + $_.Exception.Message) }
        }
    }
    if ($null -ne $script:ResumeRequest) { Initialize-Resume -Request $script:ResumeRequest }
}
if ($script:SiteSettingKeys.Count -gt 0) { Write-RunLog ("Настройки площадки из config.site.psd1: {0}" -f ($script:SiteSettingKeys -join ', ')) }
$baselineDir = Join-Path (Join-Path $Root 'baseline') $baseKey
$unitBaselineFile = Join-Path $baselineDir 'unittests.txt'

$adminUser = [string](Get-Setting $cfg 'AdminUser' '')
$adminPassword = Get-GateAdminPassword -Config $cfg -Server $script:Server -Base $script:Base -User $adminUser -PassFile ([string](Get-Setting $cfg 'AdminPassFile' ''))
$designerBase = @('DESIGNER') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) +
    @('/DisableStartupDialogs', '/DisableStartupMessages')

# Самопроверка: обработка «Выполнить после обновления» в режиме автозапуска. Запускается под той же учёткой,
# что и конфигуратор: обработке нужны полные права.
$runSelfCheck = [bool](Get-Setting $cfg 'RunSelfCheck' $true)
$selfCheckEpf = Resolve-RootPath ([string](Get-Setting $cfg 'SelfCheckEpf' 'tools\ВыполнитьПослеОбновления.epf'))
$selfCheckDocs = [int](Get-Setting $cfg 'SelfCheckDocs' 3)
$selfCheckForms = [bool](Get-Setting $cfg 'SelfCheckForms' $true)
$selfCheckPost = [bool](Get-Setting $cfg 'SelfCheckPost' $true)
$selfCheckSkipDocs = ([string](Get-Setting $cfg 'SelfCheckSkipDocs' '')).Trim()
$selfCheckNotOlder = ([string](Get-Setting $cfg 'SelfCheckNotOlder' '')).Trim()
$selfCheckTimeoutSec = 60 * [int](Get-Setting $cfg 'SelfCheckTimeoutMin' 120)
$selfCheckStallSec = 60 * [int](Get-Setting $cfg 'SelfCheckStallMin' 20)
$selfCheckStartTimeoutSec = [int](Get-Setting $cfg 'SelfCheckStartTimeoutSec' 300)
$selfCheckRestarts = [int](Get-Setting $cfg 'SelfCheckRestarts' 2)
if (($selfCheckSkipDocs + $selfCheckNotOlder + $RunDir + $selfCheckEpf) -match '[;"]') {
    throw 'В SelfCheckSkipDocs, SelfCheckNotOlder, пути к обработке самопроверки и пути к папке прогонов не должно быть точки с запятой и кавычек.'
}
# ** Хлебников С.Ю. 20261120 Два исполнителя самопроверки (раздел 5.25): SelfCheckWorkers = 2 и группа, которую они
# делят, - SelfCheckSplitGroup (шаг очереди, как в заголовке шага журнала). По умолчанию один исполнитель.
# Имена переменных - не как у ключей запуска -SelfCheckWorkers и -SelfCheckGroup: в PowerShell регистр не различается.
$selfCheckWorkerCount = [int](Get-Setting $cfg 'SelfCheckWorkers' 1)
if ($SelfCheckWorkers -gt 0) { $selfCheckWorkerCount = $SelfCheckWorkers }
$selfCheckSplit = ([string](Get-Setting $cfg 'SelfCheckSplitGroup' '')).Trim()
if ($selfCheckWorkerCount -lt 1 -or $selfCheckWorkerCount -gt 2) { throw "SelfCheckWorkers: допустимо 1 или 2, а стоит $selfCheckWorkerCount." }
if (($selfCheckSplit + $SelfCheckGroup) -match '[;"]') { throw 'В SelfCheckSplitGroup и -SelfCheckGroup не должно быть точки с запятой и кавычек.' }
$fuseCanaryWithActions = [bool](Get-Setting $cfg 'FuseCanaryWithActions' $false)
$selfCheckBgWorkers = [int](Get-Setting $cfg 'SelfCheckBgWorkers' 0)
if ($selfCheckBgWorkers -lt 0 -or $selfCheckBgWorkers -gt 8) { throw "SelfCheckBgWorkers: допустимо от 0 до 8, а стоит $selfCheckBgWorkers." }
$selfCheckBgModule = ([string](Get-Setting $cfg 'SelfCheckBgModule' 'АГБТ_ФоновыйЗапускСамопроверки')).Trim()
if ($selfCheckBgModule -match '[;"]') { throw 'В SelfCheckBgModule не должно быть точки с запятой и кавычек.' }
$isLocalServer = ($script:Server -match '^(localhost|127\.0\.0\.1|\.)($|:)')
if ($selfCheckBgWorkers -gt 0 -and $isLocalServer -and ($script:SiteSettingKeys -contains 'SelfCheckBgWorkers')) {
    Write-RunLog ("Локальный сервер ({0}): ограничиваю SelfCheckBgWorkers ({1} -> 0) из-за лимита сеансов лицензии разработчика" -f $script:Server, $selfCheckBgWorkers)
    $selfCheckBgWorkers = 0
}
if ($unitTestWorkerCount -gt 2 -and $isLocalServer -and ($script:SiteSettingKeys -contains 'UnitTestWorkers') -and $UnitTestWorkers -le 0) {
    Write-RunLog ("Локальный сервер ({0}): ограничиваю UnitTestWorkers ({1} -> 2) из-за лимита сеансов лицензии разработчика" -f $script:Server, $unitTestWorkerCount)
    $unitTestWorkerCount = 2
}
# ** Хлебников С.Ю. 20261120 конец

# Эталон самопроверки базы: записи последнего состояния, в котором не было ничего нового.
# В selfcheck.last.txt - отпечаток состояния базы после последней самопроверки гейта.
$selfCheckReferenceFile = Join-Path $baselineDir 'selfcheck.norm.txt'
$selfCheckReferenceInfoFile = Join-Path $baselineDir 'selfcheck.info.txt'
$selfCheckLastFile = Join-Path $baselineDir 'selfcheck.last.txt'
# Эталонные снимки шагов самопроверки (сообщения обмена): с ними сравниваются снимки «после».
$selfCheckSnapshotsFile = Join-Path $baselineDir 'selfcheck.snapshots.txt'
# Эталон карты покрытия (что из доработок чем задето) и включатель шага.
$coverageReferenceFile = Join-Path $baselineDir 'coverage.txt'
$runCoverage = [bool](Get-Setting $cfg 'Coverage' $true)
# Шаг «Обмены» самопроверки (раздел 5.17): Full - объекты пакета, очередь узла и срезы пакета; Light - только объекты
# пакета. Лимиты очереди узла: на вид и всего. Итоги выгрузки по объектам - эталон selfcheck.exchange.txt.
$exchangeMode = ([string](Get-Setting $cfg 'ExchangeMode' 'Full')).Trim()
if (@('Full', 'Light') -notcontains $exchangeMode) {
    throw "Настройка ExchangeMode в config.psd1: допустимо Full или Light, а стоит «$exchangeMode»."
}
$exchangeQueuePerType = [int](Get-Setting $cfg 'ExchangeQueuePerType' 5)
$exchangeQueueTotal = [int](Get-Setting $cfg 'ExchangeQueueTotal' 50)
$selfCheckExchangeFile = Join-Path $baselineDir 'selfcheck.exchange.txt'
if ($baselineDir -match '[;"]') { throw 'В пути к папке эталонов не должно быть точки с запятой и кавычек.' }
# Проверка правил обмена по выгрузке расширений, без 1С (раздел 5.18): правила R1-R4, исключения площадки,
# расширения подрядчиков для R4. Эталон: состояние перехватов правил обмена и принятые замечания.
$runExchangeRules = [bool](Get-Setting $cfg 'ExchangeRules' $true)
$exchangeRuleExceptions = @(Get-Setting $cfg 'ExchangeRuleExceptions' @() | Where-Object { $_ })
$contractorExtensions = @(Get-Setting $cfg 'ContractorExtensions' @() | Where-Object { $_ })
$exchangeRulesStateFile = Join-Path $baselineDir 'exchange-rules.state.txt'
$exchangeRulesFindingsFile = Join-Path $baselineDir 'exchange-rules.findings.txt'
# Что изменилось в перехватах правил обмена (R3) и выгрузки расширений этого прогона (общие для карты покрытия
# и проверки правил обмена).
$script:ExchangeRulesChanged = @()
$script:ExtensionDumps = $null

$selfCheckOff = ''
if ($SkipSelfCheck) { $selfCheckOff = 'отключено ключом -SkipSelfCheck' }
elseif (-not $runSelfCheck) { $selfCheckOff = 'выключено в config.psd1 (RunSelfCheck)' }
elseif (-not (Test-Path -LiteralPath $selfCheckEpf)) { $selfCheckOff = "нет обработки $selfCheckEpf (как собрать, см. readme.txt)" }
elseif (-not (Test-Path -LiteralPath $v8c)) { $selfCheckOff = "нет тонкого клиента $v8c" }

# Что делать с загруженным комплектом, если вердикт красный или жёлтый с замечаниями:
# Ask - спросить, Keep - оставить в базе, Rollback - откатить. Ключ запуска важнее настройки.
$kitPolicy = $OnNotGreen
if (-not $kitPolicy) { $kitPolicy = [string](Get-Setting $cfg 'OnNotGreen' 'Ask') }
if (@('Ask', 'Keep', 'Rollback') -notcontains $kitPolicy) {
    throw "Настройка OnNotGreen в config.psd1: допустимо Ask, Keep или Rollback, а стоит «$kitPolicy»."
}

# Что делать, если перед началом прогона в базе есть сеансы: Ask - спросить, Continue - работать как есть,
# Exit - выйти, Terminate - поставить блокировку начала сеансов и завершить сеансы. Ключ запуска важнее настройки.
$sessionPolicy = $OnSessions
if (-not $sessionPolicy) { $sessionPolicy = [string](Get-Setting $cfg 'OnSessions' 'Ask') }
if (@('Ask', 'Continue', 'Exit', 'Terminate') -notcontains $sessionPolicy) {
    throw "Настройка OnSessions в config.psd1: допустимо Ask, Continue, Exit или Terminate, а стоит «$sessionPolicy»."
}
$sessionLockHours = [int](Get-Setting $cfg 'SessionLockHours' 2)
$tempSessionLockHours = [int](Get-Setting $cfg 'TempSessionLockHours' 1)
$autoTerminateTempUsers = @((Get-Setting $cfg 'AutoTerminateTempUsers' @()) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' })
$script:JobsLockRelease = ([bool]$ReleaseJobsLock -or [bool](Get-Setting $cfg 'ReleaseJobsLock' $false))
if ($sessionLockHours -lt 1) { $sessionLockHours = 1 }
if ($tempSessionLockHours -lt 1) { $tempSessionLockHours = 1 }

# Сюда перед загрузкой копируется эталон самопроверки: откат комплекта возвращает и его.
$referenceSnapshotDir = Join-Path $RunDir 'before-selfcheck'

Write-UiSection ("Прогон {0}, база {1}" -f $runId, $baseKey)
# ** Хлебников С.Ю. 20261120 База - в шапку ci.exe (событие context): видно и в узком окне.
if ($UiChannel) { Send-UiEvent @{ kind = 'context'; text = ('база ' + $baseKey) } }
Write-UiStyled -Text ("Папка прогона: {0}" -f $RunDir) -Color 'DarkGray'
Write-RunLog ("Прогон {0}, база {1}, комплект: {2}" -f $runId, $baseKey, $Kit)

function Resolve-TestDesignerBusy {
    # Конфигуратор тестовой базы открыт в другом сеансе - дальше идти нельзя, пока он открыт. Сначала - не наша ли
    # это параллельная проверка конфигурации: её дождаться. Потом вопрос: закрыть отсюда (только конфигураторы этой
    # базы) или ждать, пока закроют сами. Отмена - прогон завершается с записью «отменено пользователем».
    # Без человека (ночной запуск) - $false: шаг падает, как раньше.
    param([string]$Title)
    if ($null -ne $script:BackgroundCheck) {
        # Идёт ли она ещё, гейт знает точно: процесс его. Так бывает редко - проверка стартует, когда основному ходу
        # конфигуратор уже не нужен (Start-PendingBackgroundCheck); сюда попадает, например, откат комплекта.
        $ours = $script:BackgroundCheck
        if (-not $ours.Process.HasExited) {
            Write-Host ("  {0}: конфигуратор занят нашей параллельной проверкой конфигурации (идёт с {1}) - жду её, потом повторю шаг" -f $Title, (Get-Date).AddSeconds(-$ours.Watch.Elapsed.TotalSeconds).ToString('HH:mm:ss')) -ForegroundColor Yellow
        }
        else {
            Write-Host ("  {0}: конфигуратор занят; наша параллельная проверка конфигурации уже закончилась - забираю её итог и повторяю шаг" -f $Title) -ForegroundColor Yellow
        }
        Write-RunLog ("Конфигуратор занят ({0}): жду параллельную проверку конфигурации" -f $Title)
        Complete-BackgroundCheck
        return $true
    }
    if (-not (Test-UiCanAsk)) { return $false }
    # Сеансы - через агент сервера; файловая база или агент не ответил - без списка и без «закрыть отсюда».
    $link = $null
    $designers = @()
    try {
        $link = Connect-TestBaseAgent
        $designers = @(Get-TestBaseSessions $link | Where-Object { -not $_.IsError -and $_.IsDesigner })
    }
    catch { $link = $null; Write-Host ("  сеансы базы не прочитал: {0}" -f $_.Exception.Message) -ForegroundColor Yellow }
    Write-Host ("  {0}: открыт конфигуратор {1} - дальше нельзя, пока он открыт" -f $Title, $script:Base) -ForegroundColor Yellow
    foreach ($entry in $designers) { Write-Host ('    ' + $entry.Text) -ForegroundColor Yellow }
    $answer = Read-UiChoice -Header ("Открыт конфигуратор {0}: «{1}» не может идти дальше. Закрой его сам - гейт увидит и продолжит, или:" -f $script:Base, $Title) `
        -Keys @('1', '2') -Labels @('Закрыть отсюда (сеанс прерывается, несохранённые правки в нём пропадут)', 'Отмена (прогон завершится)') -CancelKey '2' -Poll {
        if ($null -eq $link) { return '' }
        $nowSessions = @(Get-TestBaseSessions $link)
        if (@($nowSessions | Where-Object { $_.IsError }).Count -eq 0 -and @($nowSessions | Where-Object { $_.IsDesigner }).Count -eq 0) { return 'closed' }
        return ''
    }
    if ($answer -eq '2') {
        Write-RunLog ("Отменено пользователем: открыт конфигуратор {0} ({1})" -f $script:Base, $Title)
        throw ("отменено пользователем: открыт конфигуратор {0}, «{1}» не выполнено" -f $script:Base, $Title)
    }
    if ($answer -eq '1' -and $null -ne $link) {
        foreach ($line in @(Stop-TestBaseSessions -Link $link -Designers)) { Write-Host ('  ' + $line) }
        for ($wait = 0; $wait -lt 10; $wait++) {
            Wait-UiDelay -Seconds 3
            if (@(Get-TestBaseSessions $link | Where-Object { -not $_.IsError -and $_.IsDesigner }).Count -eq 0) { break }
        }
    }
    Write-Host ("  конфигуратор {0} закрыт, повторяю: {1}" -f $script:Base, $Title) -ForegroundColor Green
    Write-RunLog ("Конфигуратор {0} закрыт ({1}), повтор: {2}" -f $script:Base, $answer, $Title)
    return $true
}

function Invoke-Designer {
    # Пакетный конфигуратор тестовой базы. Она открыта в другом конфигураторе - вопрос (Resolve-TestDesignerBusy)
    # и повтор той же команды.
    param([string[]]$Command, [string]$LogName, [int]$TimeoutSec, [string]$Title = '')
    $logPath = Join-Path $RunDir $LogName
    $argList = $designerBase + $Command + @('/Out', ('"{0}"' -f $logPath))
    while ($true) {
        $result = Invoke-V8 -Exe $v8 -Arguments $argList -TimeoutSec $TimeoutSec -Title $Title
        $lines = @(Read-V8Log $logPath)
        if ($result.ExitCode -eq 0 -or $result.TimedOut -or -not (Test-DesignerBusy $lines)) { break }
        $busyTitle = $Title
        if (-not $busyTitle) { $busyTitle = $LogName }
        if (-not (Resolve-TestDesignerBusy -Title $busyTitle)) { break }
    }
    return [pscustomobject]@{
        ExitCode = $result.ExitCode
        TimedOut = $result.TimedOut
        Seconds  = $result.Seconds
        Log      = $logPath
        Lines    = $lines
    }
}

# Get-ToolSourceHash — в common.ps1.

# ** Хлебников С.Ю. 20261202 Локальная пустая файловая база для быстрой сборки EPF/ERF (~1 с вместо ~45-60 с на сервере).

function Get-EmptyBuildIb {
    if (-not $fastEpfBuild -or $script:EmptyBuildIbUnavailable) { return '' }
    if ($null -ne $script:EmptyBuildIbPath) { return [string]$script:EmptyBuildIbPath }
    $ibDir = Resolve-RootPath 'tools\empty-ib'
    if ((Test-Path -LiteralPath (Join-Path $ibDir '1Cv8.1CD')) -or (Test-Path -LiteralPath (Join-Path $ibDir 'fake1c-created.txt'))) {
        $script:EmptyBuildIbPath = $ibDir
        return $ibDir
    }
    try {
        New-Item -ItemType Directory -Path $ibDir -Force | Out-Null
        $createLog = Join-Path $RunDir 'empty_ib_create.log'
        $created = Invoke-V8 -Exe $v8 -Arguments @('CREATEINFOBASE', ('File="{0}"' -f $ibDir), '/DisableStartupDialogs', '/Out', ('"{0}"' -f $createLog)) `
            -TimeoutSec 120 -Title 'Создать локальную базу для сборки обработок' -NoStat
        if ($created.ExitCode -eq 0 -and ((Test-Path -LiteralPath (Join-Path $ibDir '1Cv8.1CD')) -or (Test-Path -LiteralPath (Join-Path $ibDir 'fake1c-created.txt')))) {
            $script:EmptyBuildIbPath = $ibDir
            return $ibDir
        }
        Write-RunLog ("Локальная база сборки не создана (код {0}), сборка пойдёт через основную базу" -f $created.ExitCode)
    }
    catch {
        Write-RunLog ("Локальная база сборки недоступна ({0}), сборка пойдёт через основную базу" -f $_.Exception.Message)
    }
    $script:EmptyBuildIbUnavailable = $true
    $script:EmptyBuildIbPath = ''
    return ''
}

function Invoke-EmptyIbDesigner {
    param([string[]]$Command, [string]$LogName, [int]$TimeoutSec, [string]$Title = '')
    $ibDir = Get-EmptyBuildIb
    if (-not $ibDir) { return $null }
    # Отдельный файл лога, чтобы откат на основной конфигуратор не затирал причину отказа локальной базы.
    $emptyLogName = if ($LogName -match '\.log$') { $LogName -replace '\.log$', '.empty.log' } else { $LogName + '.empty.log' }
    $logPath = Join-Path $RunDir $emptyLogName
    $argList = @('DESIGNER', ('/F"{0}"' -f $ibDir), '/DisableStartupDialogs', '/DisableStartupMessages') + $Command + @('/Out', ('"{0}"' -f $logPath))
    $result = Invoke-V8 -Exe $v8 -Arguments $argList -TimeoutSec $TimeoutSec -Title $Title -NoStat
    $lines = @(Read-V8Log $logPath)
    if ($result.TimedOut -or $result.ExitCode -ne 0) {
        $why = (@($lines | Where-Object { $_ -and $_.Trim() }) | Select-Object -First 2) -join ' | '
        if (-not $why) { $why = 'лог пуст' }
        Write-RunLog ("Локальная база сборки не сработала (код {0}, лог {1}): {2} — отключаю empty-ib на остаток прогона" -f $result.ExitCode, $emptyLogName, $why)
        $script:EmptyBuildIbUnavailable = $true
    }
    return [pscustomobject]@{
        ExitCode = $result.ExitCode
        TimedOut = $result.TimedOut
        Seconds  = $result.Seconds
        Log      = $logPath
        Lines    = $lines
    }
}
# ** Хлебников С.Ю. 20261202 конец

function Update-GateTools {
    # Обработки гейта (самопроверка, канарейка) - из исходников поставки tools\src (их кладёт install.ps1): собраны
    # не из них (отпечаток в <обработка>.source.txt другой или его нет) - сборка конфигуратором (сначала в локальной
    # пустой файловой базе, при неудаче - через тестовую базу), прежняя - в <обработка>.old.
    param([bool]$SkipCanaryTool = $false)
    $sourceDir = Resolve-RootPath 'tools\src'
    if (-not (Test-Path -LiteralPath $sourceDir)) { return }
    $tools = @(
        @{ Xml = 'ВыполнитьПослеОбновления.xml'; Epf = $selfCheckEpf; Title = 'самопроверки'; IsCanary = $false },
        @{ Xml = 'Канарейка.xml'; Epf = (Resolve-RootPath ([string](Get-Setting $cfg 'CanaryEpf' 'tools\Канарейка.epf'))); Title = 'канарейки'; IsCanary = $true })
    foreach ($tool in $tools) {
        if ($SkipCanaryTool -and $tool.IsCanary) { continue }
        $xml = Join-Path $sourceDir $tool.Xml
        if (-not (Test-Path -LiteralPath $xml)) { continue }
        $hash = Get-ToolSourceHash $xml
        $marker = $tool.Epf + '.source.txt'
        $built = ''
        if (Test-Path -LiteralPath $marker) { $built = ([System.IO.File]::ReadAllText($marker)).Trim() }
        if ((Test-Path -LiteralPath $tool.Epf) -and $built -eq $hash) { continue }
        $newFile = [System.IO.Path]::ChangeExtension($tool.Epf, '.new.epf')
        if (Test-Path -LiteralPath $newFile) { Remove-Item -LiteralPath $newFile -Force }
        New-Item -ItemType Directory -Path (Split-Path -Parent $tool.Epf) -Force | Out-Null
        $buildCmd = @('/LoadExternalDataProcessorOrReportFromFiles', ('"{0}"' -f $xml), ('"{0}"' -f $newFile))
        $logName = 'build_tool_{0}.log' -f [System.IO.Path]::GetFileNameWithoutExtension($tool.Xml)
        $buildTitle = "Собрать обработку {0} из поставки" -f $tool.Title
        $allowEmptyTool = ($fastEpfBuild -and -not (Test-EpfXmlNeedsConfigMetadata -Xml $xml))
        $result = Invoke-FastEpfBuild -XmlPath $xml -OutFile $newFile -LogName $logName -TimeoutSec $timeoutLoadSec -Title $buildTitle -AllowEmptyIb:$allowEmptyTool
        if ($null -eq $result) {
            $result = Invoke-EmptyIbDesigner -Command $buildCmd -LogName $logName -TimeoutSec $timeoutLoadSec -Title $buildTitle
        }
        if ($null -eq $result -or $result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $newFile)) {
            if (Test-Path -LiteralPath $newFile) { Remove-Item -LiteralPath $newFile -Force -ErrorAction SilentlyContinue }
            $result = Invoke-Designer -Command $buildCmd -LogName $logName -TimeoutSec $timeoutLoadSec -Title $buildTitle
        }
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $newFile)) {
            $why = (@($result.Lines | Where-Object { $_ }) | Select-Object -First 2) -join ' | '
            if ($why) { $why = ': ' + $why }
            $detail = 'обработка {0} из поставки не собралась (код {1}{2}), прогон - с прежней {3}' -f $tool.Title, $result.ExitCode, $why, $tool.Epf
            if (-not (Test-Path -LiteralPath $tool.Epf)) { $detail = 'обработка {0} из поставки не собралась (код {1}{2}), прежней нет' -f $tool.Title, $result.ExitCode, $why }
            Write-UiStyled -Text ('  ! ' + $detail) -Color 'Yellow'
            Add-StepResult -Name 'Сборка обработок гейта' -Status 'WARN' -Detail $detail
            continue
        }
        if (Test-Path -LiteralPath $tool.Epf) { Copy-Item -LiteralPath $tool.Epf -Destination ($tool.Epf + '.old') -Force }
        Move-Item -LiteralPath $newFile -Destination $tool.Epf -Force
        [System.IO.File]::WriteAllText($marker, $hash, (New-Object System.Text.UTF8Encoding($false)))
        Write-UiStyled -Text ("  √ Обработка {0} собрана из поставки" -f $tool.Title) -Color 'Green'
        Write-RunLog ("Обработка {0} собрана из {1} в {2} (прежняя - {2}.old), отпечаток {3}" -f $tool.Title, $xml, $tool.Epf, $hash)
    }
}

#region Действия после обновления

# Действия после обновления (раздел 5.24): то, что меняет данные и настройки базы после загрузки расширений.
# Файл действия - actions\<ГГГГММДД>-<NN>-<имя>.bsl: шапка (// @Действие, @Зачем, @Автор, @Задача) и тело
# процедуры с параметром Журнал (Массив строк). Гейт вставляет действия в обработку «Действия после обновления»
# (исходники - tools\src), собирает её конфигуратором в начале прогона и запускает после канареечного входа.
# Выполненные (запись в регистре ActionsRegister) обработка не повторяет; загрузку пишет в HistoryRegister.

# Папка actions внутри комплекта (так её кладёт «Загрузить из git»).
$script:KitActionsDir = ''

function Get-GateActions {
    # Действия из папки по порядку имён: Id - имя файла без .bsl, шапка, тело и Problems - что не так (пусто - годится).
    param([string]$Dir)
    $list = New-Object System.Collections.Generic.List[object]
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return , $list.ToArray() }
    foreach ($file in @(Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Extension -ieq '.bsl' } | Sort-Object Name)) {
        $id = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        $problems = New-Object System.Collections.Generic.List[string]
        if ($id -notmatch '^\d{8}-\d{2}-[0-9A-Za-zА-Яа-яЁё_-]+$') { $problems.Add('имя файла не по образцу <ГГГГММДД>-<NN>-<имя>.bsl') }
        if ($id.Length -gt 150) { $problems.Add('имя длиннее 150 знаков') }
        $text = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
        $head = @{}
        foreach ($line in $text.Split("`n")) {
            $found = [regex]::Match($line, '^\s*//\s*@(Действие|Зачем|Автор|Задача)\s+(\S.*?)\s*$')
            if ($found.Success -and -not $head.ContainsKey($found.Groups[1].Value)) { $head[$found.Groups[1].Value] = $found.Groups[2].Value }
        }
        foreach ($tag in @('Действие', 'Зачем', 'Автор', 'Задача')) { if (-not $head.ContainsKey($tag)) { $problems.Add(('в шапке нет @' + $tag)) } }
        # Файл - тело одной процедуры: объявления методов и директивы в нём не к месту. По умолчанию каждое действие
        # идёт в своей транзакции; опциональная директива «// @БезТранзакции» допускает внутренние пакетные транзакции.
        $noTransaction = [regex]::IsMatch($text, '(?m)^\s*//\s*@БезТранзакции\s*$')
        if ($text -match '(?im)^\s*(Процедура|Функция|КонецПроцедуры|КонецФункции|Procedure|Function|EndProcedure|EndFunction)(\s|\(|;|$)') {
            $problems.Add('в файле объявлен метод: файл - тело одной процедуры, без «Процедура ... КонецПроцедуры»')
        }
        if ($text -match '(?m)^\s*&') { $problems.Add('в файле директива компиляции (&...)') }
        if (-not $noTransaction -and $text -match '(?i)(НачатьТранзакцию|ЗафиксироватьТранзакцию|ОтменитьТранзакцию|BeginTransaction|CommitTransaction|RollbackTransaction)\s*\(') {
            $problems.Add('в файле управление транзакцией: каждое действие и так идёт в своей транзакции (или добавь // @БезТранзакции)')
        }
        # ** Хлебников С.Ю. 20261203 Действие закрепляет хеш своих условий для целевой базы при сборке EPF.
        $pins = @([regex]::Matches($text, '(?m)^\s*//\s*@УсловияВыпуска\b([^\r\n]*)'))
        $targetHash = ''
        if ($pins.Count) {
            $targetHash = $pins[0].Groups[1].Value.Trim()
            if ($pins.Count -ne 1 -or $targetHash -notmatch '^[0-9a-f]{64}$') { $problems.Add('для @УсловияВыпуска нужен один SHA-256') }
        }
        # ** Хлебников С.Ю. 20261203 конец
        $list.Add([pscustomobject]@{
                TargetHash = $targetHash
                NoTransaction = $noTransaction
                Id = $id; File = $file.FullName; Title = [string]$head['Действие']; Why = [string]$head['Зачем']
                Author = [string]$head['Автор']; Task = [string]$head['Задача']; Body = $text; Problems = $problems.ToArray()
            })
    }
    return , $list.ToArray()
}

function New-GateActionsSource {
    # Исходники обработки с действиями: шаблон из tools\src, между метками @@ДЕЙСТВИЯ - список действий, выбор
    # по номеру и сами действия. Возвращает путь к корневому XML или бросает исключение.
    param($List, [string]$Target)
    $source = Resolve-RootPath 'tools\src'
    $xml = Join-Path $source 'ДействияПослеОбновления.xml'
    if (-not (Test-Path -LiteralPath $xml)) { throw ('нет исходников обработки «Действия после обновления» ({0}): переустанови гейт («Обновить гейт из GitHub»)' -f $xml) }
    if (Test-Path -LiteralPath $Target) { Remove-Item -LiteralPath $Target -Recurse -Force }
    New-Item -ItemType Directory -Path $Target -Force | Out-Null
    Copy-Item -LiteralPath $xml -Destination $Target -Force
    Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления') -Destination $Target -Recurse -Force
    $module = Join-Path $Target 'ДействияПослеОбновления\Ext\ObjectModule.bsl'
    $text = [System.IO.File]::ReadAllText($module, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
    $begin = '// @@ДЕЙСТВИЯ: НАЧАЛО@@'
    $end = '// @@ДЕЙСТВИЯ: КОНЕЦ@@'
    $from = $text.IndexOf($begin)
    $to = $text.IndexOf($end)
    if ($from -lt 0 -or $to -lt $from) { throw 'в модуле объекта обработки «Действия после обновления» нет меток @@ДЕЙСТВИЯ' }
    $code = New-Object System.Collections.Generic.List[string]
    $code.Add($begin)
    $code.Add(('// Вставлено гейтом {0}: действий {1}. Руками не править.' -f $script:GateVersion, @($List).Count))
    $code.Add('')
    $code.Add('Функция СписокДействий()')
    $code.Add('')
    $code.Add("`tСписок = Новый Массив;")
    foreach ($action in $List) { $code.Add(("`tСписок.Добавить(""{0}"");" -f $action.Id)) }
    $code.Add("`tВозврат Список;")
    $code.Add('')
    $code.Add('КонецФункции')
    $code.Add('')
    $code.Add('Функция ДействиеБезТранзакции(Номер)')
    $code.Add('')
    $noTxNums = New-Object System.Collections.Generic.List[int]
    $idx = 0
    foreach ($action in $List) {
        $idx++
        if ($action.PSObject.Properties['NoTransaction'] -and [bool]$action.NoTransaction) { $noTxNums.Add($idx) }
    }
    if ($noTxNums.Count -gt 0) {
        $cond = (@($noTxNums | ForEach-Object { "Номер = $_" }) -join ' Или ')
        $code.Add(("`tВозврат ({0});" -f $cond))
    }
    else {
        $code.Add("`tВозврат Ложь;")
    }
    $code.Add('')
    $code.Add('КонецФункции')
    $code.Add('')
    $code.Add('Процедура ВыполнитьДействиеПоНомеру(Номер, Журнал)')
    $code.Add('')
    $number = 0
    foreach ($action in $List) {
        $number++
        if ($number -eq 1) { $code.Add(("`tЕсли Номер = {0} Тогда" -f $number)) } else { $code.Add(("`tИначеЕсли Номер = {0} Тогда" -f $number)) }
        $code.Add(("`t`tДействие{0}(Журнал);" -f $number))
    }
    if ($number -gt 0) { $code.Add("`tИначе") }
    $indent = "`t"
    if ($number -gt 0) { $indent = "`t`t" }
    $code.Add(($indent + 'ВызватьИсключение СтрШаблон(НСтр("ru = ''Действия с номером %1 в этой сборке нет''"), Номер);'))
    if ($number -gt 0) { $code.Add("`tКонецЕсли;") }
    $code.Add('')
    $code.Add('КонецПроцедуры')
    $number = 0
    foreach ($action in $List) {
        $number++
        $code.Add('')
        $code.Add(('// {0}: {1}' -f $action.Id, $action.Title))
        $code.Add(('// Файл actions\{0}.bsl, автор: {1}, задача: {2}.' -f $action.Id, $action.Author, $action.Task))
        $code.Add(('Процедура Действие{0}(Журнал)' -f $number))
        $code.Add('')
        foreach ($line in $action.Body.TrimEnd().Split("`n")) {
            if ($line.Trim()) { $code.Add(("`t" + $line.TrimEnd())) } else { $code.Add('') }
        }
        $code.Add('')
        $code.Add('КонецПроцедуры')
    }
    $code.Add($end)
    $text = $text.Substring(0, $from) + ($code -join "`n") + $text.Substring($to + $end.Length)
    [System.IO.File]::WriteAllText($module, $text.Replace("`n", "`r`n"), $Utf8Bom)
    return (Join-Path $Target 'ДействияПослеОбновления.xml')
}

function Invoke-GateActionPrecheckProcess {
    param(
        [string]$ConnLine,
        [string]$Register,
        [string]$DesignerLib,
        [int]$TimeoutSec = 15,
        [string]$WorkerFile = '',
        [string]$ProgressTitle = 'Проверяю выполненные действия'
    )
    $tempScript = ''
    $outFile = Join-Path ([System.IO.Path]::GetTempPath()) ('gate-actions-' + [guid]::NewGuid().ToString('N') + '.json')
    $createdScript = $false
    if (-not $WorkerFile) {
        $tempScript = Join-Path ([System.IO.Path]::GetTempPath()) ('gate-actions-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $createdScript = $true
        $workerCode = @'
$ErrorActionPreference = 'Stop'
$line = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_LINE', 'Process')
$regName = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_REG', 'Process')
$outPath = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_OUT', 'Process')
$libPath = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_LIB', 'Process')
. $libPath
$connector = New-Object -ComObject V83.COMConnector
$connection = $null
try {
    $connection = $connector.Connect($line)
    $metadata = Get-WorkerMember $connection 'Metadata'
    $registers = Get-WorkerMember $metadata 'InformationRegisters'
    $doneIds = New-Object System.Collections.Generic.List[string]
    if ($null -ne (Get-WorkerMember $registers 'Find' @($regName))) {
        $text = "ВЫБРАТЬ РАЗЛИЧНЫЕ Выполненные.Действие КАК Действие ИЗ РегистрСведений.$regName КАК Выполненные"
        $query = Get-WorkerMember $connection 'NewObject' @('Query', $text)
        $result = Get-WorkerMember $query 'Execute' @()
        $rows = Get-WorkerMember $result 'Select' @()
        while (Get-WorkerMember $rows 'Next' @()) {
            $actionId = [string](Get-WorkerMember $rows 'Действие')
            if ($actionId) { $doneIds.Add($actionId) }
        }
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($outPath, (ConvertTo-Json -InputObject @{ ok = $true; ids = @($doneIds.ToArray()) } -Depth 4), $utf8NoBom)
}
catch {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($outPath, (ConvertTo-Json -InputObject @{ ok = $false; error = [string]$_.Exception.Message } -Depth 4), $utf8NoBom)
    exit 1
}
finally {
    foreach ($obj in @($connection, $connector)) {
        if ($null -ne $obj -and [Runtime.InteropServices.Marshal]::IsComObject($obj)) {
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($obj)
        }
    }
}
'@
        [System.IO.File]::WriteAllText($tempScript, $workerCode, (New-Object System.Text.UTF8Encoding($true)))
    }
    else {
        $tempScript = $WorkerFile
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $tempScript
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['CI_GATE_ACTION_LINE'] = $ConnLine
    $psi.EnvironmentVariables['CI_GATE_ACTION_REG'] = $Register
    $psi.EnvironmentVariables['CI_GATE_ACTION_OUT'] = $outFile
    $psi.EnvironmentVariables['CI_GATE_ACTION_LIB'] = $DesignerLib

    $proc = $null
    $progressShown = $false
    $hasUiProgress = [bool](Get-Command Write-UiProgress -ErrorAction SilentlyContinue)
    $hasUiStop = [bool](Get-Command Test-UiStop -ErrorAction SilentlyContinue)
    $limitSec = [Math]::Max(1, $TimeoutSec)
    if ($ProgressTitle) {
        Write-Host ("  ...  {0}: старт в {1}, жду не дольше {2} с" -f $ProgressTitle, (Get-Date -Format 'HH:mm:ss'), $limitSec) -ForegroundColor DarkGray
    }
    try {
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $proc.HasExited -and $watch.Elapsed.TotalSeconds -lt $limitSec) {
            if ($hasUiStop) { Test-UiStop }
            if ($hasUiProgress -and $ProgressTitle) {
                Write-UiProgress -Title $ProgressTitle -Elapsed $watch.Elapsed.TotalSeconds -Expected $limitSec -Detail ("жду до {0} с" -f $limitSec)
                $progressShown = $true
            }
            Start-Sleep -Milliseconds 200
        }
        if (-not $proc.HasExited) {
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            try { [void]$proc.WaitForExit(2000) } catch { }
            return [pscustomobject]@{ Ok = $false; TimedOut = $true; Done = $null; Error = ("таймаут {0} с" -f $limitSec) }
        }
        $proc.WaitForExit()
        $stderrText = ''
        try { if ($errTask.Wait(1000)) { $stderrText = [string]$errTask.Result } } catch { }
        $null = $outTask
        if (-not (Test-Path -LiteralPath $outFile -PathType Leaf)) {
            $errMsg = if ($stderrText) { $stderrText.Trim() } else { "код $($proc.ExitCode)" }
            return [pscustomobject]@{ Ok = $false; TimedOut = $false; Done = $null; Error = $errMsg }
        }
        $parsed = [System.IO.File]::ReadAllText($outFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
        if (-not [bool]$parsed.ok) {
            return [pscustomobject]@{ Ok = $false; TimedOut = $false; Done = $null; Error = [string]$parsed.error }
        }
        $done = @{}
        foreach ($aid in @($parsed.ids)) {
            $s = [string]$aid
            if ($s) { $done[$s] = $true }
        }
        return [pscustomobject]@{ Ok = $true; TimedOut = $false; Done = $done; Error = '' }
    }
    finally {
        if ($progressShown -and (Get-Command Complete-UiProgress -ErrorAction SilentlyContinue)) {
            try { Complete-UiProgress } catch { }
        }
        if ($null -ne $proc) {
            if (-not $proc.HasExited) {
                try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
            $proc.Dispose()
        }
        if ($createdScript -and $tempScript -and (Test-Path -LiteralPath $tempScript)) {
            Remove-Item -LiteralPath $tempScript -Force -ErrorAction SilentlyContinue
        }
        if ($outFile -and (Test-Path -LiteralPath $outFile)) {
            Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-GateCompletedActions {
    param([string]$Register)
    if (-not $Register -or $Register -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { return $null }
    if ($CompletedActionsFile -and (Test-Path -LiteralPath $CompletedActionsFile -PathType Leaf)) {
        try {
            $snap = [System.IO.File]::ReadAllText($CompletedActionsFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $snapReg = if ($snap.PSObject.Properties['register']) { [string]$snap.register } else { '' }
            $snapBase = if ($snap.PSObject.Properties['baseKey']) { [string]$snap.baseKey } else { '' }
            $snapUtcRaw = if ($snap.PSObject.Properties['capturedUtc']) { [string]$snap.capturedUtc } else { '' }
            $fresh = $true
            if ($snapUtcRaw) {
                $parsedUtc = [DateTime]::MinValue
                if ([DateTime]::TryParse($snapUtcRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedUtc)) {
                    if (([DateTime]::UtcNow - $parsedUtc.ToUniversalTime()).TotalMinutes -gt 30) { $fresh = $false }
                }
            }
            if ($fresh -and $snapReg -ceq $Register -and (-not $snapBase -or $snapBase -ieq $baseKey)) {
                $done = @{}
                foreach ($aid in @($snap.ids)) {
                    $s = [string]$aid
                    if ($s) { $done[$s] = $true }
                }
                Write-RunLog ("Выполненные действия получены из снимка GitImport: {0}" -f $done.Count)
                return $done
            }
        }
        catch {
            Write-RunLog ("Снимок выполненных действий не прочитан ({0}), читаю из базы." -f $_.Exception.Message)
        }
    }
    $fakeFile = [string]$env:CI_FAKE_COM
    $v8Info = (Get-Item -LiteralPath $v8).VersionInfo
    $isReal1c = [bool]($v8Info.CompanyName -or $v8Info.ProductName)
    if ($fakeFile) {
        if ($isReal1c) { throw ("Задан CI_FAKE_COM (подставной COM для тестов), но V8Bin указывает на настоящую 1С: {0}" -f $v8) }
        try {
            $fakeComPath = Join-Path $Root 'test\fakecom.ps1'
            if (-not (Test-Path -LiteralPath $fakeComPath)) { return $null }
            . $fakeComPath
            $connector = New-FakeComConnector $fakeFile
            $line = 'Srvr="{0}";Ref="{1}";' -f $script:Server, $baseKey
            $connection = $connector.Connect($line)
            $registers = $connection.Metadata.InformationRegisters
            if ($null -eq $registers.Find($Register)) { return @{} }
            $text = "ВЫБРАТЬ РАЗЛИЧНЫЕ Выполненные.Действие КАК Действие ИЗ РегистрСведений.$Register КАК Выполненные"
            $query = $connection.NewObject('Query', $text)
            $rows = $query.Execute().Select()
            $done = @{}
            while ($rows.Next()) {
                $actionId = [string]$rows.Действие
                if ($actionId) { $done[$actionId] = $true }
            }
            return $done
        }
        catch {
            Write-RunLog ("Не удалось прочитать выполненные действия через подставной COM: {0}" -f $_.Exception.Message)
            return $null
        }
    }
    if (-not $isReal1c -or -not [string]::IsNullOrEmpty($script:FileBase) -or
        [string]::IsNullOrEmpty($script:Server) -or [string]::IsNullOrEmpty($script:Base)) {
        return $null
    }
    $connLine = 'Srvr="{0}";Ref="{1}";' -f $script:Server, $script:Base
    if ($adminUser) { $connLine += 'Usr="{0}";' -f $adminUser.Replace('"', '""') }
    if ($adminPassword) { $connLine += 'Pwd="{0}";' -f $adminPassword.Replace('"', '""') }
    if ($script:UnlockCode) { $connLine += 'UC="{0}";' -f $script:UnlockCode.Replace('"', '""') }
    $precheckTimeoutSec = [Math]::Max(1, [int](Get-Setting $cfg 'ActionsPrecheckTimeoutSec' 15))
    try {
        $res = Invoke-GateActionPrecheckProcess -ConnLine $connLine -Register $Register -DesignerLib (Join-Path $Root 'delivery-designer.ps1') -TimeoutSec $precheckTimeoutSec
        if ($res.TimedOut) {
            Write-RunLog ("Чтение выполненных действий перед стартом не ответило за {0} с." -f $precheckTimeoutSec)
            return $null
        }
        if (-not $res.Ok) {
            if ($res.Error) { Write-RunLog ("Чтение выполненных действий перед стартом не удалось: {0}" -f (Get-MaskedLine $res.Error)) }
            return $null
        }
        return $res.Done
    }
    catch [OperationCanceledException] { throw }
    catch {
        Write-RunLog ("Чтение выполненных действий перед стартом не удалось: {0}" -f (Get-MaskedLine $_.Exception.Message))
        return $null
    }
}

function Initialize-GateActions {
    # Какие действия выполнять в этом прогоне и сборка обработки. Нужна ли обработка вообще: есть действия или
    # прогон грузит расширения, а регистр истории задан. Не собралась при действиях - шаг потом будет красным.
    param([string]$KitActionsDir)
    $dir = ''
    if ($ActionsDir) { $dir = Resolve-RootPath $ActionsDir }
    elseif ($KitActionsDir) { $dir = $KitActionsDir }
    elseif ($script:ResumeActionsDir -and (Test-Path -LiteralPath $script:ResumeActionsDir)) { $dir = $script:ResumeActionsDir }
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) { throw ('Нет папки действий после обновления: {0}' -f $dir) }
    $script:GateActionsDir = $dir
    if ($null -ne $script:RunState) { $script:RunState['actionsDir'] = $dir }
    $script:GateActions = Get-GateActions $dir
    $script:GateActionDependencies = $null
    if ($dir -and (Test-Path -LiteralPath (Join-Path $dir 'dependencies.json'))) {
        $script:GateActionDependencies = [IO.File]::ReadAllText((Join-Path $dir 'dependencies.json')) | ConvertFrom-Json
        Assert-GateActionDependencies $script:GateActionDependencies @($script:GateActions | ForEach-Object { $_.Id })
    }
    $historyRegister = [string](Get-Setting $cfg 'HistoryRegister' '')
    $script:GateActionsNeeded = ($script:GateActions.Count -gt 0 -or (($kitItems.Count + $kitProcessings.Count) -gt 0 -and [bool]$historyRegister))
    if (-not $script:GateActionsNeeded) { return }
    # Продолжение берёт этап действий готовым из прежнего прогона: собирать обработку незачем.
    if ($null -ne $script:ResumeRun -and $script:ResumeRun.Reused.ContainsKey('actions')) { return }
    if ($script:GateActions.Count -gt 0) {
        $actionsRegister = [string](Get-Setting $cfg 'ActionsRegister' '')
        $doneActionsMap = Get-GateCompletedActions -Register $actionsRegister
        if ($null -ne $doneActionsMap) {
            $pending = @($script:GateActions | Where-Object { -not $doneActionsMap.ContainsKey($_.Id) })
            $already = @($script:GateActions | Where-Object { $doneActionsMap.ContainsKey($_.Id) })
            Write-RunLog ("Действия после обновления ({0}): всего {1}, новых {2}, выполнены ранее {3}" -f $dir, $script:GateActions.Count, $pending.Count, $already.Count)
            foreach ($action in $script:GateActions) {
                $mark = if ($doneActionsMap.ContainsKey($action.Id)) { '[уже]' } else { '[нов]' }
                Write-RunLog ("  {0} {1}  {2}" -f $mark, $action.Id, $action.Title)
            }
            Write-UiSection 'ДЕЙСТВИЯ ПОСЛЕ ОБНОВЛЕНИЯ'
            $alreadyLines = @($already | ForEach-Object { if ($_.Title) { "= {0} · {1}" -f $_.Id, $_.Title } else { "= {0}" -f $_.Id } })
            if ($pending.Count -eq 0) {
                Write-UiFold -Title ("Новых действий нет (в комплекте {0}, все выполнены ранее)" -f $script:GateActions.Count) -Summary 'будут пропущены' -Lines $alreadyLines -Style 'dim' -ConsoleLimit 0
            }
            else {
                if ($pending.Count -le 5) {
                    foreach ($action in $pending) {
                        $actLine = if ($action.Title) { "  + {0} · {1}" -f $action.Id, $action.Title } else { "  + {0}" -f $action.Id }
                        Write-UiStyled -Text $actLine -Color 'Cyan'
                    }
                }
                else {
                    $pendingSummary = "{0} … {1}" -f $pending[0].Id, $pending[-1].Id
                    $pendingLines = @($pending | ForEach-Object { if ($_.Title) { "+ {0} · {1}" -f $_.Id, $_.Title } else { "+ {0}" -f $_.Id } })
                    Write-UiFold -Title ("Запланировано новых действий ({0})" -f $pending.Count) -Summary $pendingSummary -Lines $pendingLines -Style 'accent' -ConsoleLimit 5
                }
                if ($already.Count -gt 0) {
                    Write-UiFold -Title ("Выполнены ранее ({0})" -f $already.Count) -Summary 'будут пропущены' -Lines $alreadyLines -Style 'dim' -ConsoleLimit 0
                }
            }
        }
        else {
            Write-RunLog ("Действия после обновления ({0}): {1}" -f $dir, $script:GateActions.Count)
            foreach ($action in $script:GateActions) { Write-RunLog ("  {0}  {1}" -f $action.Id, $action.Title) }
            Write-UiSection 'ДЕЙСТВИЯ ПОСЛЕ ОБНОВЛЕНИЯ'
            if ($script:GateActions.Count -le 5) {
                foreach ($action in $script:GateActions) {
                    $actLine = if ($action.Title) { "  • {0} · {1}" -f $action.Id, $action.Title } else { "  • {0}" -f $action.Id }
                    Write-UiStyled -Text $actLine -Color 'Gray'
                }
            }
            else {
                $actSummary = "{0} … {1}" -f $script:GateActions[0].Id, $script:GateActions[-1].Id
                $actLines = @($script:GateActions | ForEach-Object { if ($_.Title) { "{0} · {1}" -f $_.Id, $_.Title } else { [string]$_.Id } })
                Write-UiFold -Title ("Действия в комплекте ({0})" -f $script:GateActions.Count) -Summary $actSummary -Lines $actLines -Style 'accent' -ConsoleLimit 5
            }
        }
    }
    $bad = @($script:GateActions | Where-Object { $_.Problems.Count -gt 0 })
    if ($bad.Count -gt 0) {
        $script:GateActionsProblem = 'действия с ошибками в файлах, ни одно не выполнялось: ' + ((@($bad | ForEach-Object { '{0} - {1}' -f $_.Id, ($_.Problems -join '; ') })) -join ' | ')
        return
    }
    if ($script:GateActions.Count -gt 0 -and -not [string](Get-Setting $cfg 'ActionsRegister' '')) {
        $script:GateActionsProblem = 'не задан ActionsRegister (регистр сведений выполненных действий): действия не выполнялись'
        return
    }
    try {
        $xml = New-GateActionsSource -List $script:GateActions -Target (Join-Path $RunDir 'actions\src')
        $epf = Join-Path $RunDir 'actions\ДействияПослеОбновления.epf'
        # ** Хлебников С.Ю. 20261202 Кэшируем собранный EPF по отпечатку шаблона и списка действий (и собираем в пустой локальной базе).
        $actionsHash = Get-ToolSourceHash $xml
        $cacheDir = Resolve-RootPath 'tools\cache'
        $cachedEpf = Join-Path $cacheDir ('actions-' + $actionsHash.Substring(0, 16) + '.epf')
        if (Test-Path -LiteralPath $cachedEpf -PathType Leaf) {
            Copy-Item -LiteralPath $cachedEpf -Destination $epf -Force
            $script:GateActionsEpf = $epf
            Write-RunLog ("Действия после обновления: обработка взята из кэша {0}, действий {1}" -f $cachedEpf, $script:GateActions.Count)
        }
        else {
            $buildCmd = @('/LoadExternalDataProcessorOrReportFromFiles', ('"{0}"' -f $xml), ('"{0}"' -f $epf))
            $allowEmptyActions = ($fastEpfBuild -and -not (Test-EpfXmlNeedsConfigMetadata -Xml $xml))
            $result = Invoke-FastEpfBuild -XmlPath $xml -OutFile $epf -LogName 'actions_build.log' -TimeoutSec $timeoutLoadSec -Title 'Собрать обработку действий после обновления' -AllowEmptyIb:$allowEmptyActions
            if ($null -eq $result) {
                $result = Invoke-EmptyIbDesigner -Command $buildCmd -LogName 'actions_build.log' -TimeoutSec $timeoutLoadSec -Title 'Собрать обработку действий после обновления'
            }
            if ($null -eq $result -or $result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $epf)) {
                if (Test-Path -LiteralPath $epf) { Remove-Item -LiteralPath $epf -Force -ErrorAction SilentlyContinue }
                $result = Invoke-Designer -Command $buildCmd -LogName 'actions_build.log' -TimeoutSec $timeoutLoadSec -Title 'Собрать обработку действий после обновления'
            }
            if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $epf)) {
                $why = (@($result.Lines | Where-Object { $_ }) | Select-Object -First 3) -join ' | '
                throw ('обработка не собралась (код {0}): {1}' -f $result.ExitCode, $why)
            }
            try {
                New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
                Copy-Item -LiteralPath $epf -Destination $cachedEpf -Force
            } catch { }
            $script:GateActionsEpf = $epf
            Write-RunLog ("Действия после обновления: обработка собрана, {0}, действий {1}" -f $epf, $script:GateActions.Count)
        }
    }
    catch { $script:GateActionsProblem = 'обработка «Действия после обновления» не собрана: ' + $_.Exception.Message }
}

function Get-GateActionsKind {
    # Вид загрузки для истории.
    if ($kitItems.Count -eq 0 -and $kitProcessings.Count -eq 0) { return 'действия после обновления' }
    if ($KitSource -like 'git *') { return 'загрузка из git' }
    return 'комплект'
}

function Complete-CanaryStepResult {
    # Разбирает итог канарейки из файла outFile (обычного или совмещённого с действиями) и пишет шаг.
    # Возвращает $true, если вход прошёл (OK или WARN без NOT_APPLIED), иначе $false (FAIL).
    param(
        $User,
        [int]$UserNumber,
        [string]$OutFile,
        $Process = $null,
        [double]$ElapsedSeconds = 0,
        [bool]$FileAppeared = $false,
        [bool]$ProcessExited = $false,
        [int]$TimeoutSec = 300
    )
    $stepName = "Канареечный вход: $($User.Label)"
    $seconds = [int]$ElapsedSeconds
    if ($FileAppeared) {
        $content = @(Get-Content -LiteralPath $OutFile -Encoding UTF8)
        $statusLine = @($content | Where-Object { $_ -like 'status=*' } | Select-Object -First 1)
        $status = ''
        if ($statusLine.Count -gt 0) { $status = ([string]$statusLine[0]).Substring(7).Trim() }
        $notApplied = @($content | Where-Object { $_ -like 'ext=*|NOT_APPLIED' } | ForEach-Object { ($_.Substring(4) -split '\|')[0] })
        $activeCount = @($content | Where-Object { $_ -like 'ext=*|active' }).Count
        $extensionError = @($content | Where-Object { $_ -like 'exterror=*' } | Select-Object -First 1)
        $identityError = Test-GateCanaryIdentity $User $content
        $canaryStat = 'FAIL'
        if ($status -eq 'ok' -and -not $identityError -and $notApplied.Count -eq 0) { $canaryStat = 'OK' }
        Add-StatFact -Title $stepName -Seconds $ElapsedSeconds -Status $canaryStat

        if ($identityError) {
            $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'login_failed' -Counts @{ activeExtensions = $activeCount; notApplied = $notApplied.Count }
            Add-StepResult -Name $stepName -Status 'FAIL' -Detail $identityError -Log $OutFile -Seconds $seconds -Diagnostic $canDiag
            return $false
        }
        elseif ($status -ne 'ok') {
            $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'login_failed' -Counts @{ activeExtensions = $activeCount; notApplied = $notApplied.Count }
            Add-StepResult -Name $stepName -Status 'FAIL' -Detail ("сеанс стартовал, но канарейка сообщила: {0}" -f ($content -join ' | ')) -Log $OutFile -Seconds $seconds -Diagnostic $canDiag
            return $false
        }
        elseif ($notApplied.Count -gt 0) {
            $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'not_applied' -Counts @{ activeExtensions = $activeCount; notApplied = $notApplied.Count } -Items $notApplied
            Add-StepResult -Name $stepName -Status 'FAIL' -Detail ("Расширения есть в базе, но не применились в сеансе: {0}. Сверь шаг «Проверка применимости» и журнал регистрации под этим пользователем." -f ($notApplied -join ', ')) -Log $OutFile -Seconds $seconds -Diagnostic $canDiag
            return $false
        }
        elseif ($extensionError.Count -gt 0) {
            $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'extensions_unverified' -Counts @{ activeExtensions = $activeCount }
            Add-StepResult -Name $stepName -Status 'WARN' -Detail ("вошёл за {0} с, но применение расширений не проверено: состав расширений не прочитан ({1})" -f $seconds, ([string]$extensionError[0]).Substring(9).Trim()) -Log $OutFile -Seconds $seconds -Diagnostic $canDiag
            return $true
        }
        else {
            $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'passed' -Counts @{ activeExtensions = $activeCount }
            Add-StepResult -Name $stepName -Status 'OK' -Detail ("вошёл за {0} с, расширений в сеансе: {1}" -f $seconds, $activeCount) -Log $OutFile -Seconds $seconds -Diagnostic $canDiag
            return $true
        }
    }
    elseif ($ProcessExited) {
        $code = if ($null -ne $Process) { $Process.ExitCode } else { 0 }
        $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'login_failed' -Counts @{ exitCode = $code }
        Add-StepResult -Name $stepName -Status 'FAIL' -Detail ("Клиент закрылся сам, результата нет (код {0}). Проверь вход под пользователем этого шага и журнал регистрации базы за время запуска." -f $code) -Seconds $seconds -Diagnostic $canDiag
        return $false
    }
    else {
        $windows = @()
        if ($null -ne $Process) {
            $windows = @(Save-ProcessWindows -ProcessId $Process.Id -FilePrefix (Join-Path $RunDir ("canary_{0}" -f $UserNumber)))
            try { Stop-Process -Id $Process.Id -Force -ErrorAction Stop } catch { }
            [System.IO.File]::WriteAllLines((Join-Path $RunDir ("canary_{0}_windows.txt" -f $UserNumber)), [string[]]$windows, $Utf8Bom)
        }
        if (Test-Path -LiteralPath ($OutFile + '.started')) {
            $stage = 'обработка открылась и разобрала параметр запуска, но результат не записала'
        }
        else {
            $stage = 'обработка не открылась, либо не сработал её обработчик ПриОткрытии, либо до неё не дошёл параметр запуска'
        }
        $detail = "За {0} с результата нет: {1}. Проверь журнал регистрации за время входа и список окон клиента canary_{2}_windows.txt." -f $TimeoutSec, $stage, $UserNumber
        if ($windows.Count -gt 0) { $detail += (' Окна клиента: ' + ($windows -join ' | ')) }
        $canDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'timeout'
        Add-StepResult -Name $stepName -Status 'FAIL' -Detail $detail -Seconds $seconds -Diagnostic $canDiag
        return $false
    }
}

function Invoke-GateActionsStep {
    # Запуск обработки «Действия после обновления» тонким клиентом и разбор её итога: шаг «Действия после
    # обновления», журнал действий - actions\log.txt, итог обработки - actions.txt.
    # При совмещении с канарейкой ($script:FusedCanaryActive) сначала выполняется канареечная проверка и
    # сохраняется canary_N.txt; если она не пройдена, действия не выполняются.
    $stepName = 'Действия после обновления'
    $paramsFile = Join-Path $RunDir 'actions\params.txt'
    $outFile = Join-Path $RunDir 'actions.txt'
    $fused = [bool]$script:FusedCanaryActive
    $canaryOutFile = ''
    if ($fused) { $canaryOutFile = Join-Path $RunDir ("canary_{0}.txt" -f $script:FusedCanaryIndex) }
    $commit = ''
    if ($KitSource -match '@([0-9a-fA-F]{7,40})\s*$') { $commit = $Matches[1] }
    $items = @(@($kitItems | ForEach-Object { if ($_.Version) { '{0} {1}' -f $_.Name, $_.Version } else { $_.Name } }) + @($kitProcessings | ForEach-Object { $_.Name })) -join ', '
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('done=' + [string](Get-Setting $cfg 'ActionsRegister' '')))
    $lines.Add(('history=' + [string](Get-Setting $cfg 'HistoryRegister' '')))
    $lines.Add(('run=' + $runId))
    $lines.Add(('commit=' + $commit))
    $lines.Add(('branch=' + $KitBranch))
    $lines.Add(('gate=' + $script:GateVersion))
    $lines.Add(('kind=' + (Get-GateActionsKind)))
    $lines.Add(('items=' + $items))
    foreach ($action in $script:GateActions) { $lines.Add(('action=' + $action.Id)) }
    if ($GitCardWatchFile) {
        foreach ($ref in [IO.File]::ReadAllLines($GitCardWatchFile)) { $lines.Add(('watch-card=' + [guid]::Parse($ref).ToString())) }
    }
    [System.IO.File]::WriteAllLines($paramsFile, [string[]]$lines, $Utf8Bom)

    $testedHash = (Get-FileHash -LiteralPath $script:GateActionsEpf -Algorithm SHA256).Hash
    $timeoutSec = [int](Get-Setting $cfg 'ActionsTimeoutSec' 1800)
    if ($fused) { $timeoutSec = [Math]::Max($timeoutSec, $canaryTimeoutSec + 60) }
    $cParam = 'actions;in={0};out={1}' -f $paramsFile, $outFile
    if ($fused) { $cParam += (';canaryout={0};canarywait={1}' -f $canaryOutFile, $canaryWaitSec) }
    $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
        '/DisableStartupDialogs', '/DisableStartupMessages',
        '/Execute', ('"{0}"' -f $script:GateActionsEpf),
        ('/C"{0}"' -f $cParam))
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f (Get-MaskedLine $argLine))
    $progressTitle = if ($fused) { "Канареечный вход и действия" } else { $stepName }
    Write-Host ("  ...  {0}: клиент запущен в {1}, жду не дольше {2} с" -f $progressTitle, (Get-Date -Format 'HH:mm:ss'), $timeoutSec) -ForegroundColor DarkGray
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title $progressTitle
    $null = $process.Handle
    $appeared = $false
    while ($watch.Elapsed.TotalSeconds -lt $timeoutSec) {
        if (Test-Path -LiteralPath $outFile) { $appeared = $true; break }
        if ($process.HasExited) { break }
        Write-UiProgress -Title $progressTitle -Elapsed $watch.Elapsed.TotalSeconds -Expected (Get-ExpectedStepSeconds $stepName)
        Start-Sleep -Milliseconds 250
    }
    Complete-UiProgress
    if (-not $appeared -and (Test-Path -LiteralPath $outFile)) { $appeared = $true }
    $seconds = [int]$watch.Elapsed.TotalSeconds
    $canaryOk = $true
    if ($fused) {
        $canaryAppeared = (Test-Path -LiteralPath $canaryOutFile)
        if ($appeared -or $canaryAppeared) {
            if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
        }
        $phaseBeforeCanary = $script:StepPhase
        $script:StepPhase = 'canary'
        $canaryOk = Complete-CanaryStepResult -User $script:FusedCanaryUserObj -UserNumber $script:FusedCanaryIndex `
            -OutFile $canaryOutFile -Process $process -ElapsedSeconds $watch.Elapsed.TotalSeconds `
            -FileAppeared $canaryAppeared -ProcessExited ($process.HasExited) -TimeoutSec $timeoutSec
        Set-PhaseState 'canary' 'done'
        $script:StepPhase = $phaseBeforeCanary
        if (-not $appeared -and -not $canaryOk) {
            $script:FusedActionsPhaseState = 'skipped'
            Add-StepResult -Name $stepName -Status 'SKIP' -Detail 'пропущено: канареечный вход не прошёл' -Seconds $seconds
            return
        }
    }
    if (-not $appeared) {
        $exitedBeforeStop = $process.HasExited
        if (-not $exitedBeforeStop) {
            # PrintWindow ждёт ответа окна. Снимок зависшего клиента мог остановить обработку тайм-аута.
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop }
            catch { Write-RunLog ('Не удалось остановить клиент действий (PID {0}): {1}' -f $process.Id, $_.Exception.Message) }
        }
        $stage = 'нет отметки об открытии обработки. Проверь вход в базу и запуск обработки по журналу регистрации 1С'
        if (Test-Path -LiteralPath ($outFile + '.started')) {
            $stage = 'обработка открылась, но не записала actions.txt. Действия могли выполниться частично. Перед повтором сверь идентификаторы из actions\params.txt с регистром выполненных действий'
        }
        if ($exitedBeforeStop) { $stage += ('. Клиент закрылся с кодом {0}' -f $process.ExitCode) }
        Add-StatFact -Title $stepName -Seconds $watch.Elapsed.TotalSeconds -Status 'FAIL'
        $actFailCounts = @{}
        if ($exitedBeforeStop) { $actFailCounts.exitCode = $process.ExitCode }
        $actFailCode = if ($exitedBeforeStop) { 'exec_failed' } else { 'timeout' }
        $actFailDiag = New-StepTelemetryDiagnostic -Kind 'actions' -Code $actFailCode -Counts $actFailCounts
        Add-StepResult -Name $stepName -Status 'FAIL' -Detail ('за {0} с итога нет: {1}' -f $seconds, $stage) -Log $paramsFile -Seconds $seconds -Diagnostic $actFailDiag
        return
    }
    if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
    $result = @([System.IO.File]::ReadAllLines($outFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) })
    $value = { param([string]$Key) $row = @($result | Where-Object { $_.StartsWith($Key + '=') } | Select-Object -Last 1); if ($row.Count -eq 0) { return '' }; return $row[0].Substring($Key.Length + 1) }
    $status = & $value 'status'
    if ($status -eq 'canary_failed') {
        $script:FusedActionsPhaseState = 'skipped'
        Add-StepResult -Name $stepName -Status 'SKIP' -Detail 'пропущено: канареечная проверка не пройдена, действия не выполнялись' -Log $outFile -Seconds $seconds
        return
    }
    $register = & $value 'done-register'
    $history = & $value 'history'
    $done = New-Object System.Collections.Generic.List[string]
    $already = New-Object System.Collections.Generic.List[string]
    $notRun = New-Object System.Collections.Generic.List[string]
    $failed = ''
    foreach ($row in @($result | Where-Object { $_.StartsWith('action=') })) {
        $parts = $row.Substring(7).Split([char[]]@('|'), 3)
        $how = ''
        if ($parts.Length -gt 1) { $how = $parts[1] }
        if ($how -eq 'done') { $done.Add($parts[0]) }
        elseif ($how -eq 'already') { $already.Add($parts[0]) }
        elseif ($how -eq 'failed') { $text = ''; if ($parts.Length -gt 2) { $text = $parts[2] }; $failed = ('{0}: {1}' -f $parts[0], $text) }
        else { $notRun.Add($parts[0]) }
    }
    $logRows = @($result | Where-Object { $_.StartsWith('log=') } | ForEach-Object { $_.Substring(4).Replace('|', ': ') })
    $logFile = Join-Path $RunDir 'actions\log.txt'
    if ($logRows.Count -gt 0) { [System.IO.File]::WriteAllLines($logFile, [string[]]$logRows, $Utf8Bom) }

    $historyText = ''
    if ($history -eq 'ok') { $historyText = 'загрузка записана в историю' }
    elseif ($history -eq 'missing') { $historyText = ('регистра истории {0} в базе нет' -f [string](Get-Setting $cfg 'HistoryRegister' '')) }
    elseif ($history -eq 'notset') { $historyText = 'история загрузок не задана (HistoryRegister)' }
    elseif ($history -like 'error*') { $historyText = 'загрузку в историю записать не удалось (шаг «История загрузок»)' }
    $parts = New-Object System.Collections.Generic.List[string]
    $stepStatus = 'OK'
    if ($status -eq 'error') {
        $stepStatus = 'FAIL'
        $parts.Add(('обработка не выполнила действия: {0}' -f (& $value 'error')))
    }
    elseif ($register -and $register -ne 'ok' -and $script:GateActions.Count -gt 0) {
        $stepStatus = 'FAIL'
        $why = Get-ActionRegisterProblem $register ([string](Get-Setting $cfg 'ActionsRegister' ''))
        if (-not $why) { $why = $register }
        $parts.Add(('{0}: действия не выполнялись ({1})' -f $why, $script:GateActions.Count))
    }
    else {
        if ($failed) { $stepStatus = 'FAIL'; $parts.Add(('упало действие {0}' -f $failed)) }
        if ($done.Count -gt 0) { $parts.Add(('выполнено сейчас: {0}' -f ($done -join ', '))) }
        if ($already.Count -gt 0) { $parts.Add(('выполнены раньше: {0}' -f $already.Count)) }
        if ($notRun.Count -gt 0) { $parts.Add(('не выполнялись: {0}' -f ($notRun -join ', '))) }
        if ($script:GateActions.Count -eq 0) { $parts.Add('действий нет') }
        elseif ($status -ne 'ok' -and -not $failed) { $stepStatus = 'FAIL'; $parts.Add(('итог обработки: {0}' -f $status)) }
    }
    if ($stepStatus -eq 'OK' -and $script:GateActions.Count -gt 0) {
        $ids = @($script:GateActions | ForEach-Object { $_.Id })
        try {
            Assert-ActionResult -Lines $result -Ids $ids
            $script:VerifiedActionPackage = [pscustomobject]@{ ids = $ids; sha256 = $testedHash
                done = [string](Get-Setting $cfg 'ActionsRegister' ''); history = [string](Get-Setting $cfg 'HistoryRegister' '')
                commit = $commit; branch = $KitBranch }
            $pins = @{}
            foreach ($action in $script:GateActions) { if ($action.PSObject.Properties['TargetHash'] -and $action.TargetHash) { $pins[$action.Id] = $action.TargetHash } }
            if ($pins.Count) { $script:VerifiedActionPackage | Add-Member -NotePropertyName targetRuleHashes -NotePropertyValue $pins }
            $proofFile = Join-Path $RunDir 'actions\verified.json'
            if ($null -ne $script:GateActionDependencies) {
                $script:VerifiedActionPackage | Add-Member -NotePropertyName dependencies -NotePropertyValue $script:GateActionDependencies
            }
            [IO.File]::WriteAllText($proofFile, ($script:VerifiedActionPackage | ConvertTo-Json -Depth 6), $Utf8Bom)
        } catch { $script:VerifiedActionPackage = $null; $stepStatus = 'FAIL'; $parts.Add($_.Exception.Message) }
    }
    if ($stepStatus -eq 'FAIL') { $parts.Add('Перед повтором сверь идентификаторы из actions.txt с регистром выполненных действий.') }
    if ($historyText) { $parts.Add($historyText) }
    if ($logRows.Count -gt 0) { $parts.Add(('журнал действий - actions\log.txt: {0}' -f ((@($logRows | Select-Object -First 3)) -join ' | '))) }
    $actCode = if ($stepStatus -eq 'FAIL') { 'failed' } elseif ($stepStatus -eq 'WARN') { 'warning' } else { 'passed' }
    $actItems = @($done.ToArray()) + @($notRun.ToArray())
    $actDiag = New-StepTelemetryDiagnostic -Kind 'actions' -Code $actCode -Counts @{ total = $script:GateActions.Count } -Items $actItems
    Add-StatFact -Title $stepName -Seconds $watch.Elapsed.TotalSeconds -Status $stepStatus
    Add-StepResult -Name $stepName -Status $stepStatus -Detail ($parts -join '; ') -Log $outFile -Seconds $seconds -Diagnostic $actDiag
    if ($history -like 'error*') {
        $histDiag = New-StepTelemetryDiagnostic -Kind 'actions' -Code 'warning'
        Add-StepResult -Name 'История загрузок' -Status 'WARN' -Detail ('запись в {0} не удалась: {1}' -f [string](Get-Setting $cfg 'HistoryRegister' ''), $history.Substring(5).TrimStart('|')) -Diagnostic $histDiag
    }
}

#endregion

function Start-DesignerBackground {
    # Конфигуратор с командой - без ожидания: процесс идёт параллельно со следующими шагами.
    # Итог берёт Complete-BackgroundCheck. Тот же журнал вызова и маскировка паролей, что у Invoke-V8.
    param([string[]]$Command, [string]$LogName, [int]$TimeoutSec, [string]$Title, [string]$FileKey = '', [bool]$UseEmptyIb = $false)
    $logPath = Join-Path $RunDir $LogName
    $baseArgs = $designerBase
    $usedEmptyIb = $false
    if ($UseEmptyIb) {
        $ibDir = Get-EmptyBuildIb
        if ($ibDir) {
            $baseArgs = @('DESIGNER', ('/F"{0}"' -f $ibDir), '/DisableStartupDialogs', '/DisableStartupMessages')
            $usedEmptyIb = $true
        }
    }
    $argLine = ($baseArgs + $Command + @('/Out', ('"{0}"' -f $logPath))) -join ' '
    $marker = '(параллельно)'
    if (-not $FileKey) { $marker = '(фоновая сборка)' }
    Write-RunLog ("> {0} {1} {2}" -f (Split-Path -Leaf $v8), [regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"'), $marker)
    Write-Host ("  ...  {0}: начато в {1}, идёт параллельно с остальными шагами" -f $Title, (Get-Date -Format 'HH:mm:ss')) -ForegroundColor DarkGray
    $expected = [double](Get-ExpectedStepSeconds $Title)
    $startedUtc = [datetime]::UtcNow
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $v8 -ArgumentLine $argLine -Title $Title
    $null = $process.Handle
    return [pscustomobject]@{
        Process = $process; Watch = $watch; Log = $logPath; TimeoutSec = $TimeoutSec; Title = $Title; FileKey = $FileKey; TimedOut = $false
        StartedUtc = $startedUtc; Expected = $expected; Command = $Command; LogName = $LogName; UsedEmptyIb = $usedEmptyIb
    }
}

function Start-PendingBackgroundCheck {
    # ** Хлебников С.Ю. 20261202 Запускает следующую параллельную проверку конфигурации из очереди, когда основному
    # ходу конфигуратор больше не нужен (самопроверка и тесты идут тонким клиентом). Очередь позволяет проверять
    # несколько расширений из CheckOnly параллельно в фоне по одному (у базы один конфигуратор).
    if ($null -ne $script:BackgroundCheck -or $script:BackgroundCheckQueue.Count -eq 0) { return }
    if ($script:StopRun) {
        $phaseBefore = $script:StepPhase
        $script:StepPhase = 'checks'
        while ($script:BackgroundCheckQueue.Count -gt 0) {
            $pending = $script:BackgroundCheckQueue[0]
            $script:BackgroundCheckQueue.RemoveAt(0)
            Add-StepResult -Name $pending.Title -Status 'SKIP' -Detail 'пропущено: прогон остановлен'
        }
        Set-PhaseState 'checks' 'skipped'
        $script:StepPhase = $phaseBefore
        return
    }
    $next = $script:BackgroundCheckQueue[0]
    $script:BackgroundCheckQueue.RemoveAt(0)
    $script:BackgroundCheck = Start-DesignerBackground -Command $next.Command -LogName $next.LogName -TimeoutSec $next.TimeoutSec -Title $next.Title -FileKey $next.FileKey
}

function Complete-CurrentBackgroundCheck {
    # Ждёт текущую параллельную проверку конфигурации (или забирает уже завершившуюся) и оценивает её.
    if ($null -eq $script:BackgroundCheck) { return }
    $phaseBefore = $script:StepPhase
    $script:StepPhase = 'checks'
    $background = $script:BackgroundCheck
    # ** Хлебников С.Ю. 20261120 Сколько основной ход простоял, дожидаясь параллельной проверки: это время прогона,
    # которое она не спрятала за другими шагами (разбор времени прогона, timeline.ps1).
    $waitWatch = [System.Diagnostics.Stopwatch]::StartNew()
    if (-not $background.Process.HasExited) {
        Write-RunLog ("  {0}: жду её перед вердиктом, она идёт уже {1} с" -f $background.Title, [int]$background.Watch.Elapsed.TotalSeconds)
    }
    # ** Хлебников С.Ю. 20261120 конец
    $finished = Wait-UiProcess -Process $background.Process -Watch $background.Watch -TimeoutSec $background.TimeoutSec -Title $background.Title -Expected $background.Expected
    $exitCode = $null
    if ($finished) { $background.Process.WaitForExit(); $exitCode = $background.Process.ExitCode }
    else { try { Stop-Process -Id $background.Process.Id -Force -ErrorAction Stop } catch { } }
    $background.Watch.Stop()
    $waitWatch.Stop()
    $seconds = [int]$background.Watch.Elapsed.TotalSeconds
    Write-RunLog ("  {0}: код={1} таймаут={2} секунд={3} ждали={4}" -f $background.Title, $exitCode, (-not $finished), $seconds, [int]$waitWatch.Elapsed.TotalSeconds)
    $script:BackgroundCheck = $null
    $result = [pscustomobject]@{ ExitCode = $exitCode; TimedOut = (-not $finished); Seconds = $seconds; Log = $background.Log; Lines = @(Read-V8Log $background.Log) }
    if ($finished -and $exitCode -ne 0 -and $exitCode -ne 101 -and (Test-DesignerBusy $result.Lines)) {
        # Конфигуратор базы был занят (другой шаг гейта или чужой сеанс) - проверка не выполнялась. Повтор сейчас,
        # уже не параллельно; занят и теперь - вопрос, как у остальных шагов (Invoke-Designer).
        Write-Host ("  {0}: конфигуратор был занят, проверка не выполнялась - повторяю сейчас" -f $background.Title) -ForegroundColor Yellow
        Write-RunLog ("{0}: конфигуратор был занят ({1}) - повтор без параллели" -f $background.Title, (Get-LogTail $result.Lines 2))
        $result = Invoke-Designer -Command $background.Command -LogName $background.LogName -TimeoutSec $background.TimeoutSec -Title $background.Title
    }
    else {
        $statStatus = 'FAIL'
        if (-not $finished) { $statStatus = 'TIMEOUT' } elseif ($exitCode -eq 0 -or $exitCode -eq 101) { $statStatus = 'OK' }
        Add-StatFact -Title $background.Title -Seconds $background.Watch.Elapsed.TotalSeconds -Status $statStatus
    }
    Add-CheckStep -Name $background.Title -Result $result -FileKey $background.FileKey -Blocking $true
    if ($script:BackgroundCheckQueue.Count -eq 0) { Set-PhaseState 'checks' 'done' }
    $script:StepPhase = $phaseBefore
}

function Step-BackgroundCheckQueue {
    # Неблокирующий опрос: если текущая фоновая проверка завершилась, забираем её итог и сразу запускаем следующую из очереди.
    if ($null -ne $script:BackgroundCheck -and $script:BackgroundCheck.Process.HasExited) {
        Complete-CurrentBackgroundCheck
        Start-PendingBackgroundCheck
    }
    elseif ($null -eq $script:BackgroundCheck -and $script:BackgroundCheckQueue.Count -gt 0 -and $script:StepPhase -in @('selfcheck', 'unittests')) {
        Start-PendingBackgroundCheck
    }
}

function Complete-BackgroundCheck {
    # Дождаться текущей параллельной проверки и выполнить оставшиеся в очереди (если ещё есть).
    while ($true) {
        if ($null -eq $script:BackgroundCheck) { Start-PendingBackgroundCheck }
        if ($null -eq $script:BackgroundCheck) { break }
        Complete-CurrentBackgroundCheck
    }
}

function Get-FullCheckStatePath {
    return (Join-Path $baselineDir 'checkconfig.full.txt')
}

function Show-FullCheckReminder {
    # ** Хлебников С.Ю. 20261202 Неблокирующая подсказка на старте, если CheckOnly гоняется уже N прогонов без -FullCheckConfig.
    if ($fullCheckRemindRuns -le 0 -or $FullCheckConfig -or $checkOnly.Count -eq 0 -or $processingOnly -or $SkipChecks) { return }
    $statePath = Get-FullCheckStatePath
    $state = Read-KeyValueFile $statePath
    $since = 0
    if ($state.ContainsKey('runs_since_full')) { [void][int]::TryParse([string]$state['runs_since_full'], [ref]$since) }
    if ($since -lt $fullCheckRemindRuns) { return }
    $lastFull = [string](Get-Setting $state 'last_full' '')
    if ([string]::IsNullOrWhiteSpace($lastFull)) { $lastFull = 'ещё не выполнялась' }
    $msg = "Совет: полная проверка всех расширений (-FullCheckConfig) не выполнялась уже {0} прогонов (последняя: {1}). Прогон идёт дальше с CheckOnly без остановки." -f $since, $lastFull
    Write-Host $msg -ForegroundColor Yellow
    Write-RunLog $msg
}

function Save-FullCheckCounter {
    param([bool]$WasFullAll)
    if ($processingOnly -or $SkipChecks -or -not [bool](Get-Setting $cfg 'RunCheckConfig' $true)) { return }
    try {
        New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null
        $statePath = Get-FullCheckStatePath
        $state = Read-KeyValueFile $statePath
        $since = 0
        if ($state.ContainsKey('runs_since_full')) { [void][int]::TryParse([string]$state['runs_since_full'], [ref]$since) }
        $lastFull = [string](Get-Setting $state 'last_full' '')
        if ($WasFullAll) { $since = 0; $lastFull = $runId }
        else { $since++ }
        [System.IO.File]::WriteAllLines($statePath, @(('runs_since_full=' + $since), ('last_full=' + $lastFull)), $Utf8Bom)
    } catch { }
}

function Get-RunRemainingSeconds {
    # Сколько ещё идти прогону: ожидаемое время шагов плана, которых ещё нет в итогах, минус то, что текущий шаг
    # уже прошёл. Параллельная проверка конфигурации (и её очередь) считается отдельно: осталось - большее из двух.
    # Unknown - сколько оставшихся шагов без статистики (их время в оценку не входит).
    param([string]$Title, [double]$Elapsed, [double]$Expected)
    $doneNames = @($script:Steps | ForEach-Object { [string]$_.name })
    $sequential = 0.0
    $unknown = 0
    $currentSeen = $false
    $bgTitles = New-Object System.Collections.Generic.List[string]
    if ($null -ne $script:BackgroundCheck) { $bgTitles.Add([string]$script:BackgroundCheck.Title) }
    foreach ($queued in @($script:BackgroundCheckQueue)) { $bgTitles.Add([string]$queued.Title) }
    foreach ($name in @($script:RunPlanExpected.Keys)) {
        if ($bgTitles.Contains($name) -or $name.StartsWith('Подготовка')) { continue }
        $isDone = $false
        foreach ($doneName in $doneNames) {
            if ($doneName.StartsWith($name, [System.StringComparison]::OrdinalIgnoreCase) -or $name.StartsWith($doneName, [System.StringComparison]::OrdinalIgnoreCase)) { $isDone = $true; break }
        }
        if ($isDone) { continue }
        $planned = [double]$script:RunPlanExpected[$name]
        if (-not $currentSeen -and $Title -and ($Title.StartsWith($name, [System.StringComparison]::OrdinalIgnoreCase) -or $name.StartsWith($Title, [System.StringComparison]::OrdinalIgnoreCase))) {
            $currentSeen = $true
            $currentExpected = [Math]::Max($planned, $Expected)
            if ($currentExpected -gt 0) { $sequential += [Math]::Max(0, $currentExpected - $Elapsed) } else { $unknown++ }
            continue
        }
        if ($planned -gt 0) { $sequential += $planned } else { $unknown++ }
    }
    $total = $sequential
    $bgLeft = 0.0
    if ($null -ne $script:BackgroundCheck) {
        $bgLeft += [Math]::Max(0, $script:BackgroundCheck.Expected - $script:BackgroundCheck.Watch.Elapsed.TotalSeconds)
        if ($Title -eq [string]$script:BackgroundCheck.Title) { $bgLeft = [Math]::Max(0, [Math]::Max($script:BackgroundCheck.Expected, $Expected) - $Elapsed) }
    }
    foreach ($queued in @($script:BackgroundCheckQueue)) {
        if ($script:RunPlanExpected.Contains([string]$queued.Title)) { $bgLeft += [double]$script:RunPlanExpected[[string]$queued.Title] }
    }
    if ($bgLeft -gt 0) { $total = [Math]::Max($sequential, $bgLeft) }
    return [pscustomobject]@{ Seconds = [int]$total; Unknown = $unknown }
}

function Split-KitName {
    # Из имени вида <база>_<расширение>_<дата> достаёт базу-источник и метку выгрузки. Чего нет, то пустое.
    param([string]$ItemName, [string]$ExtensionName)
    $source = ''
    $label = ''
    $position = $ItemName.IndexOf($ExtensionName, [System.StringComparison]::OrdinalIgnoreCase)
    if ($position -ge 0) {
        $source = $ItemName.Substring(0, $position).Trim('_', ' ', '-')
        $label = $ItemName.Substring($position + $ExtensionName.Length).Trim('_', ' ', '-')
    }
    return [pscustomobject]@{ Source = $source; Label = $label }
}

function Add-SimpleStep {
    # Шаг «сделал или не сделал»: загрузка, обновление, выгрузка.
    param([string]$Name, $Result, [bool]$Blocking)
    $badStatus = 'WARN'
    if ($Blocking) { $badStatus = 'FAIL' }
    if ($Result.TimedOut) {
        $detail = "Таймаут конфигуратора через {0} с. Последние строки: {1}. Перед повтором проверь журнал и какие изменения шага успели примениться." -f $Result.Seconds, (Get-LogTail $Result.Lines)
        $diag = New-StepTelemetryDiagnostic -Kind 'generic' -Code 'timeout'
        Add-StepResult -Name $Name -Status $badStatus -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $diag
        return $false
    }
    if ($Result.ExitCode -eq 0) {
        $diag = New-StepTelemetryDiagnostic -Kind 'generic' -Code 'passed'
        Add-StepResult -Name $Name -Status 'OK' -Detail ("{0} с" -f $Result.Seconds) -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $diag
        return $true
    }
    if (Test-DesignerBusy $Result.Lines) {
        $script:StopRun = $true
        $detail = "конфигуратор этой базы открыт в другом сеансе: закрой его и запусти прогон заново. {0}" -f (Get-LogTail $Result.Lines 2)
        $diag = New-StepTelemetryDiagnostic -Kind 'generic' -Code 'designer_busy'
        Add-StepResult -Name $Name -Status 'FAIL' -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $diag
        return $false
    }
    $detail = "Конфигуратор вернул код {0}. Сообщение 1С: {1}. Проверь журнал шага и устрани указанную причину перед повтором." -f $Result.ExitCode, (Get-LogTail $Result.Lines)
    $diag = New-StepTelemetryDiagnostic -Kind 'generic' -Code 'exec_failed' -Counts @{ exitCode = $Result.ExitCode }
    Add-StepResult -Name $Name -Status $badStatus -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $diag
    return $false
}

function Add-CheckStep {
    # Шаг проверки. Оценивается не код возврата, а новые относительно эталона записи:
    # ошибки компиляции, неразрешимые ссылки и всё незнакомое блокируют, «возможно ошибочное» только предупреждает.
    param([string]$Name, $Result, [string]$FileKey, [bool]$Blocking)
    $badStatus = 'WARN'
    if ($Blocking) { $badStatus = 'FAIL' }

    # ** Хлебников С.Ю. 20261202 Фильтр исключает тестовые, исключённые и сторонние расширения (с учётом контекста строк без префикса).
    $rawRecords = @(ConvertTo-CheckRecords $Result.Lines)
    if ($Result.ExitCode -eq 101 -and $rawRecords.Count -eq 0 -and -not $Result.TimedOut) {
        # До исключения известных сообщений: у выполненной проверки с кодом 101 должна быть хотя бы одна запись.
        $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'empty_log_101' -Counts @{ exitCode = $Result.ExitCode }
        Add-StepResult -Name $Name -Status $badStatus -Detail 'Код 101, но в журнале конфигуратора нет замечаний или файл /Out отсутствует. Проверь право записи в папку прогона и повтори проверку. Сравнение с эталоном не выполнено.' -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
        return
    }
    $records = $rawRecords
    $utIgnored = 0
    if ($script:UtCheckIgnore) {
        $kept = @(ConvertTo-CheckRecords $Result.Lines -IgnorePattern $script:UtCheckIgnore)
        $utIgnored = $rawRecords.Count - $kept.Count
        $records = $kept
        if ($utIgnored -gt 0) { Write-RunLog ("{0}: замечаний по тестовым и исключённым расширениям не в счёт: {1}" -f $Name, $utIgnored) }
    }
    # ** Хлебников С.Ю. 20261202 конец

    if ($Result.TimedOut) {
        $detail = "Таймаут проверки конфигуратором через {0} с. Последние строки: {1}. Проверь журнал и длительность предыдущего прогона, затем повтори проверку (TimeoutCheckMin)." -f $Result.Seconds, (Get-LogTail $Result.Lines)
        $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'timeout'
        Add-StepResult -Name $Name -Status $badStatus -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
        return
    }
    if (Test-DesignerBusy $Result.Lines) {
        $script:StopRun = $true
        $detail = "конфигуратор этой базы открыт в другом сеансе: закрой его и запусти прогон заново. {0}" -f (Get-LogTail $Result.Lines 2)
        $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'designer_busy'
        Add-StepResult -Name $Name -Status 'FAIL' -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
        return
    }
    # 0 - чисто, 101 - проверка выполнена и нашла замечания. Любой другой код - проверка не выполнилась.
    if ($Result.ExitCode -ne 0 -and $Result.ExitCode -ne 101) {
        $detail = "код {0}, проверка не выполнилась: {1}. Устрани причину из журнала конфигуратора и повтори проверку." -f $Result.ExitCode, (Get-LogTail $Result.Lines 3)
        $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'exec_failed' -Counts @{ exitCode = $Result.ExitCode }
        Add-StepResult -Name $Name -Status $badStatus -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
        return
    }
    # Записи - только у проверки, которая выполнилась: иначе разбор (report.ps1) сравнивал бы с эталоном текст
    # ошибки запуска и писал «исправлено» всё, что в эталоне (прогон 19.11: «исправлено 1399»).
    [System.IO.File]::WriteAllLines((Join-Path $RunDir ($FileKey + '.norm.txt')), [string[]]$records, $Utf8Bom)

    $comparison = Compare-WithBaseline -Current $records -BaselineFile (Join-Path $baselineDir ($FileKey + '.norm.txt'))
    # Сохраняем и пустую разницу: другой локальный эталон не должен менять отчёт по архиву.
    [System.IO.File]::WriteAllLines((Join-Path $RunDir ($FileKey + '.missing.txt')), [string[]]$comparison.Missing, $Utf8Bom)

    if (-not $comparison.HasBaseline) {
        if ($records.Count -eq 0) {
            $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'passed' -Counts @{ known = 0; newLines = 0 }
            Add-StepResult -Name $Name -Status 'OK' -Detail ("замечаний нет, {0} с" -f $Result.Seconds) -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
            return
        }
        $detail = "замечаний: {0}, эталона нет. Открой журнал, исправь ошибки и повтори проверку. Известные замечания можно принять после проверки. Первая запись: {1}" -f $records.Count, $records[0]
        $chkItems = @($records | ForEach-Object { Get-CheckRecordTelemetryKey $_ } | Where-Object { $_ })
        $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'no_baseline' -Counts @{ newLines = $records.Count; exitCode = $Result.ExitCode } -Items $chkItems
        Add-StepResult -Name $Name -Status $badStatus -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
        return
    }

    $newRed = New-Object System.Collections.Generic.List[string]
    $newYellow = New-Object System.Collections.Generic.List[string]
    $kindCounts = [ordered]@{}
    foreach ($record in $comparison.NewLines) {
        $kind = Get-RecordKind $record
        if ($kind.Red) { $newRed.Add($record) } else { $newYellow.Add($record) }
        if ($kindCounts.Contains($kind.Kind)) { $kindCounts[$kind.Kind] = $kindCounts[$kind.Kind] + 1 } else { $kindCounts[$kind.Kind] = 1 }
    }
    $knownNow = $records.Count - $comparison.NewLines.Count
    $tail = "известных: {0}" -f $knownNow
    if ($comparison.Missing.Count -gt 0) {
        $rawSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($line in $rawRecords) { [void]$rawSet.Add($line) }
        $filtered = @($comparison.Missing | Where-Object { $rawSet.Contains($_) })
        $absent = $comparison.Missing.Count - $filtered.Count
        if ($filtered.Count -gt 0) { $tail += (", исключено фильтром: {0}" -f $filtered.Count) }
        if ($absent -gt 0) { $tail += (", больше нет в журнале: {0}" -f $absent) }
    }

    if ($comparison.NewLines.Count -eq 0) {
        $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code 'passed' -Counts @{ known = $knownNow; missing = $comparison.Missing.Count; newLines = 0 }
        Add-StepResult -Name $Name -Status 'OK' -Detail ("новых замечаний нет, {0}, {1} с" -f $tail, $Result.Seconds) -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
        return
    }

    # Блокирующие в начале файла.
    $newOrdered = @($newRed.ToArray()) + @($newYellow.ToArray())
    [System.IO.File]::WriteAllLines((Join-Path $RunDir ($FileKey + '.new.txt')), [string[]]$newOrdered, $Utf8Bom)

    $kindText = (@($kindCounts.Keys | ForEach-Object { "{0}: {1}" -f $_, $kindCounts[$_] }) -join ', ')
    $sample = (@($newOrdered | Select-Object -First 3 | ForEach-Object { if ($_.Length -gt 220) { $_.Substring(0, 220) + '...' } else { $_ } }) -join ' | ')
    $detail = "новых замечаний: {0} ({1}), файл {2}.new.txt; {3}. {4}" -f $comparison.NewLines.Count, $kindText, $FileKey, $tail, $sample
    $chkItems = @($newOrdered | ForEach-Object { Get-CheckRecordTelemetryKey $_ } | Where-Object { $_ })
    $chkCode = if ($newRed.Count -gt 0) { 'new_errors' } else { 'new_warnings' }
    $chkDiag = New-StepTelemetryDiagnostic -Kind 'config_check' -Code $chkCode -Counts @{
        newLines = $comparison.NewLines.Count; newRed = $newRed.Count; newYellow = $newYellow.Count
        known = $knownNow; missing = $comparison.Missing.Count; exitCode = $Result.ExitCode
    } -Items $chkItems
    if ($newRed.Count -gt 0) {
        Add-StepResult -Name $Name -Status $badStatus -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
    }
    else {
        Add-StepResult -Name $Name -Status 'WARN' -Detail $detail -Log $Result.Log -Seconds $Result.Seconds -Diagnostic $chkDiag
    }
}

function Save-SelfCheckReference {
    # Записи прогона становятся эталоном самопроверки этой базы.
    # Снимки шагов становятся эталонными вместе с записями. Снимков нет - эталонных снимков тоже нет.
    # Итоги пробной выгрузки шага «Обмены» - тоже: с ними сравнивается следующий прогон, когда «до» не снимается.
    param([string[]]$Records, [string]$Label, [string]$Fingerprint, $Snapshots = $null, $Exchange = $null)
    if (-not (Test-Path -LiteralPath $baselineDir)) { New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null }
    [System.IO.File]::WriteAllLines($selfCheckReferenceFile, [string[]]@($Records), $Utf8Bom)
    if ($null -ne $Snapshots -and $Snapshots.Count -gt 0) { Write-SelfCheckSnapshots -Snapshots $Snapshots -Path $selfCheckSnapshotsFile }
    elseif (Test-Path -LiteralPath $selfCheckSnapshotsFile) { Remove-Item -LiteralPath $selfCheckSnapshotsFile -Force }
    if ($null -ne $Exchange -and $Exchange.Count -gt 0) { Write-ExchangeResults -Results $Exchange -Path $selfCheckExchangeFile }
    elseif (Test-Path -LiteralPath $selfCheckExchangeFile) { Remove-Item -LiteralPath $selfCheckExchangeFile -Force }
    $info = @(
        ("run={0}" -f $runId),
        ("label={0}" -f $Label),
        ("fingerprint={0}" -f $Fingerprint),
        ("time={0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    )
    [System.IO.File]::WriteAllLines($selfCheckReferenceInfoFile, [string[]]$info, $Utf8Bom)
    Write-RunLog ("Эталон самопроверки обновлён: {0}, записей {1}" -f $Label, @($Records).Count)
}

function Save-SelfCheckLastState {
    # Отпечаток состояния базы после самопроверки гейта. Пока он не изменился, состояние «до загрузки»
    # заново не снимается. Пустой (ненадёжный) отпечаток стирает прежний: тогда «до» снимается каждый раз.
    # ** Хлебников С.Ю. 20261120 Рядом с отпечатком - его состав (строки «part:» из info.txt обработки): по нему
    # следующий прогон пишет, что именно изменилось, если «до загрузки» придётся снимать заново.
    param([string]$Fingerprint, [string[]]$Parts = @())
    if (-not (Test-Path -LiteralPath $baselineDir)) { New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null }
    if ($Fingerprint) {
        $lastState = New-Object System.Collections.Generic.List[string]
        $lastState.Add(("fingerprint={0}" -f $Fingerprint))
        $lastState.Add(("run={0}" -f $runId))
        foreach ($part in @($Parts | Where-Object { $_ })) { $lastState.Add(('part:' + $part)) }
        [System.IO.File]::WriteAllLines($selfCheckLastFile, $lastState.ToArray(), $Utf8Bom)
    }
    elseif (Test-Path -LiteralPath $selfCheckLastFile) {
        Remove-Item -LiteralPath $selfCheckLastFile -Force
    }
}

# ** Хлебников С.Ю. 20261120 Состав отпечатка самопроверки: строки info.txt, из которых обработка его считает.
# selfchecksrc - хеш кода обработки (обработка прежней версии его не пишет, у неё в отпечатке номер сборки selfcheck).
$SelfCheckFingerprintKeys = @('selfcheck', 'selfchecksrc', 'config', 'params', 'docsboundary', 'pack', 'ignoreext', 'ext')

function Get-SelfCheckFingerprintParts {
    # Строки состава отпечатка из info.txt сеанса, в порядке файла. Файла нет - пустой массив.
    param([string]$InfoFile)
    $parts = New-Object System.Collections.Generic.List[string]
    if (-not $InfoFile -or -not (Test-Path -LiteralPath $InfoFile)) { return $parts.ToArray() }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($InfoFile, [System.Text.Encoding]::UTF8)) } catch { return $parts.ToArray() }
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        $position = $clean.IndexOf('=')
        if ($position -le 0) { continue }
        if ($SelfCheckFingerprintKeys -contains $clean.Substring(0, $position)) { $parts.Add($clean) }
    }
    return $parts.ToArray()
}

function Read-SelfCheckLastParts {
    # Состав отпечатка прошлой самопроверки гейта из selfcheck.last.txt (строки «part:»). Гейт прежней версии
    # состав не писал - пустой массив.
    $parts = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $selfCheckLastFile)) { return $parts.ToArray() }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($selfCheckLastFile, [System.Text.Encoding]::UTF8)) } catch { return $parts.ToArray() }
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith('part:', [System.StringComparison]::Ordinal)) { $parts.Add($clean.Substring(5)) }
    }
    return $parts.ToArray()
}

function Get-SelfCheckFingerprintChanges {
    # Что изменилось в составе отпечатка между прошлой самопроверкой гейта и этой: по строке на изменение.
    param([string[]]$Old, [string[]]$New)
    $tables = @{ old = @{}; new = @{} }
    $extensions = @{ old = [ordered]@{}; new = [ordered]@{} }
    foreach ($side in @('old', 'new')) {
        $lines = $Old
        if ($side -eq 'new') { $lines = $New }
        foreach ($line in @($lines)) {
            if ($null -eq $line) { continue }
            $position = $line.IndexOf('=')
            if ($position -le 0) { continue }
            $key = $line.Substring(0, $position)
            $value = $line.Substring($position + 1)
            if ($key -eq 'ext') { $extensions[$side][$value.Split('|')[0]] = $value.Split('|') }
            else { $tables[$side][$key] = $value }
        }
    }
    $changes = New-Object System.Collections.Generic.List[string]
    $oldBuild = [string](Get-Setting $tables.old 'selfcheck' '')
    $newBuild = [string](Get-Setting $tables.new 'selfcheck' '')
    $oldSource = [string](Get-Setting $tables.old 'selfchecksrc' '')
    $newSource = [string](Get-Setting $tables.new 'selfchecksrc' '')
    if ($oldSource -and $newSource) {
        if ($oldSource -ne $newSource) { $changes.Add(("изменился код обработки самопроверки (сборка {0} -> {1})" -f $oldBuild, $newBuild)) }
    }
    elseif ($newSource) {
        $changes.Add(("отпечаток теперь считается по коду обработки, а не по номеру сборки (сборка {0} -> {1}): после такого обновления гейта «до загрузки» снимается один раз" -f $oldBuild, $newBuild))
    }
    elseif ($oldSource) {
        $changes.Add(("у обработки самопроверки нет хеша исходников (собрана не сборщиком гейта?), в отпечатке номер сборки {0}" -f $newBuild))
    }
    elseif ($oldBuild -ne $newBuild) {
        $changes.Add(("другая сборка обработки самопроверки: {0} -> {1}" -f $oldBuild, $newBuild))
    }
    $named = [ordered]@{ config = 'конфигурация'; params = 'параметры самопроверки'; docsboundary = 'граница даты документов'; pack = 'пакет сценариев' }
    foreach ($key in @($named.Keys)) {
        $was = [string](Get-Setting $tables.old $key '')
        $now = [string](Get-Setting $tables.new $key '')
        if ($was -ne $now) { $changes.Add(("{0}: {1} -> {2}" -f $named[$key], $was, $now)) }
    }
    $ignoredExtSet = @{}
    foreach ($cfgIgnore in (@($unitTestExtensions) + @($unitTestEngine) + @($excludedExtensions))) {
        $n = [string]$cfgIgnore
        if ($n.Trim()) { $ignoredExtSet[$n.Trim().ToLowerInvariant()] = $true }
    }
    foreach ($sideKey in @('old', 'new')) {
        $igText = [string](Get-Setting $tables[$sideKey] 'ignoreext' '')
        if ($igText) {
            foreach ($igName in @($igText.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })) { $ignoredExtSet[$igName.ToLowerInvariant()] = $true }
        }
    }
    foreach ($name in @($extensions.new.Keys)) {
        if ($ignoredExtSet.ContainsKey(([string]$name).ToLowerInvariant())) { continue }
        if (-not $extensions.old.Contains($name)) { $changes.Add(("расширение {0}: появилось" -f $name)); continue }
        $was = [string[]]$extensions.old[$name]
        $now = [string[]]$extensions.new[$name]
        $what = New-Object System.Collections.Generic.List[string]
        if ($was.Count -gt 1 -and $now.Count -gt 1 -and $was[1] -ne $now[1]) { $what.Add(("версия {0} -> {1}" -f $was[1], $now[1])) }
        if ($was.Count -gt 2 -and $now.Count -gt 2 -and $was[2] -ne $now[2]) { $what.Add(("{0} -> {1}" -f $was[2], $now[2])) }
        if ($what.Count -eq 0 -and ($was -join '|') -ne ($now -join '|')) { $what.Add('загружено заново без смены версии (другая хеш-сумма)') }
        if ($what.Count -gt 0) { $changes.Add(("расширение {0}: {1}" -f $name, ($what.ToArray() -join ', '))) }
    }
    foreach ($name in @($extensions.old.Keys)) {
        if ($ignoredExtSet.ContainsKey(([string]$name).ToLowerInvariant())) { continue }
        if (-not $extensions.new.Contains($name)) { $changes.Add(("расширение {0}: удалено" -f $name)) }
    }
    return $changes.ToArray()
}

function Get-SelfCheckBeforeReason {
    # Почему самопроверка «до загрузки» выполнялась полностью, а не взята из эталона: условие и, если отпечаток
    # другой, изменившиеся части. Known - отпечаток прошлой самопроверки, который передавался обработке.
    param([string]$Known, [string]$Fingerprint, [string[]]$Parts)
    if ($FreshBefore) { return 'задан ключ -FreshBefore' }
    if (-not (Test-Path -LiteralPath $selfCheckReferenceFile)) { return 'эталона самопроверки ещё нет' }
    if (-not (Test-Path -LiteralPath $selfCheckLastFile)) {
        return 'нет отпечатка прошлой самопроверки гейта (прошлый прогон откатил комплект, отпечаток был ненадёжным или самопроверки ещё не было)'
    }
    if (-not $Known) { return 'отпечаток прошлой самопроверки в selfcheck.last.txt не похож на отпечаток' }
    if (-not $Fingerprint) { return 'отпечаток этого прогона ненадёжный: обработка не получила хеш-сумму расширения' }
    if ($Fingerprint -eq $Known) { return 'отпечаток тот же, но обработка выполнила самопроверку' }
    $oldParts = @(Read-SelfCheckLastParts)
    if ($oldParts.Count -eq 0) { return 'отпечаток другой; что в нём изменилось, не узнать: прошлый гейт записал отпечаток без состава' }
    $changes = @(Get-SelfCheckFingerprintChanges -Old $oldParts -New $Parts)
    if ($changes.Count -eq 0) { return 'отпечаток другой, а записанный состав тот же' }
    return ($changes -join '; ')
}
# ** Хлебников С.Ю. 20261120 конец

function Get-SelfCheckScreenText {
    # Шапка экрана хода в окне 1С: что это за сеанс самопроверки и зачем он запущен - по имени шага прогона.
    # Обработка сама этого не знает: у неё один заголовок на все случаи. Caption - заголовок, Why - пояснение
    # под ним. В тексте не бывает «;» и кавычек: по «;» делится параметр запуска, кавычки его закрывают.
    param([string]$Title, [int]$StartFrom)
    $caption = $Title
    $why = ''
    if ($StartFrom -ge 999999) {
        $why = 'Заданий нет: гейт читает только сведения о базе - та ли она, что была в прерванном прогоне'
    }
    elseif ($Title -eq 'Самопроверка до загрузки') {
        $caption = 'Самопроверка до загрузки комплекта'
        $why = 'Комплект ещё не загружен: снимаю состояние базы как есть - с ним сравнится самопроверка после загрузки'
    }
    elseif ($Title -eq 'Самопроверка после загрузки') {
        $caption = 'Самопроверка после загрузки комплекта'
        $why = 'Комплект загружен: проверяю базу с ним - новое относительно эталона попадёт в вердикт'
    }
    elseif ($Title -eq 'Самопроверка') {
        $caption = 'Самопроверка базы как есть'
        $why = 'Комплекта нет: проверяю базу в нынешнем состоянии - новое относительно эталона попадёт в вердикт'
    }
    if ($StartFrom -gt 0 -and $StartFrom -lt 999999 -and $why) { $why += (', продолжение с задания {0}' -f ($StartFrom + 1)) }
    $clean = { param([string]$Text) ([regex]::Replace($Text, '[;"\r\n]', ' ')).Trim() }
    return [pscustomobject]@{ Caption = (& $clean $caption); Why = (& $clean $why) }
}

function Start-SelfCheckSession {
    # Запускает один сеанс обработки «Выполнить после обновления» в режиме автозапуска, не дожидаясь его.
    # ** Хлебников С.Ю. 20261120 Запуск, опрос и итог сеанса - тремя функциями (Start-, Update-, Complete-SelfCheckSession):
    # два исполнителя (Invoke-SelfCheckLanes) опрашивают два сеанса по очереди. Один сеанс - Invoke-SelfCheckSession.
    # Extra - дополнительные части параметра запуска (only=, split=, worker=). Lane - номер исполнителя (0 - один).
    param([string]$OutDir, [string]$Known, [int]$StartFrom, [string]$Title, [string]$ExchangeSetFile = '', [string[]]$Extra = @(), [int]$Lane = 0)

    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

    $launch = New-Object System.Collections.Generic.List[string]
    $launch.Add('selfcheck')
    $launch.Add(("out={0}" -f $OutDir))
    $launch.Add(("docs={0}" -f $selfCheckDocs))
    if (-not $selfCheckForms) { $launch.Add('forms=0') }
    if (-not $selfCheckPost) { $launch.Add('post=0') }
    if ($selfCheckSkipDocs) { $launch.Add(("skip={0}" -f $selfCheckSkipDocs)) }
    if ($selfCheckNotOlder) { $launch.Add(("notolder={0}" -f $selfCheckNotOlder)) }
    if ($Known) { $launch.Add(("known={0}" -f $Known)) }
    # ** Хлебников С.Ю. 20261202 Тестовые и исключённые расширения не сбрасывают эталон «до загрузки».
    $ignoreExtList = @(@($unitTestExtensions) + @($unitTestEngine) + @($excludedExtensions) | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Sort-Object -Unique)
    if ($ignoreExtList.Count -gt 0) { $launch.Add(("ignoreext={0}" -f ($ignoreExtList -join ','))) }
    # Что из найденного уже в эталоне - для экранов хода: шаг красится только по новому (Add-SelfCheckKnownCounts).
    # ci.exe получает это событием subplan, обработка (её экран в окне 1С) - файлом known.txt: читать его просит
    # часть tiles=1; обработка, которая этой части не знает, её пропускает.
    $knownState = @{ Known = (Read-SelfCheckKnown $selfCheckReferenceFile); ByStep = @{}; Pieces = 0; Key = '(начало)'; Step = ''; Written = $null }
    $knownFile = Join-Path $OutDir 'known.txt'
    if ($null -ne $knownState.Known) {
        try { [System.IO.File]::WriteAllText($knownFile, '', $Utf8Bom); $knownState.Written = ''; $launch.Add('tiles=1') } catch { }
    }
    if ($StartFrom -gt 0) { $launch.Add(("start={0}" -f $StartFrom)) }
    # Шапка экрана в окне 1С: что за сеанс и зачем (части caption= и why=; обработка, которая их не знает, пропускает).
    $screenText = Get-SelfCheckScreenText -Title $Title -StartFrom $StartFrom
    $caption = $screenText.Caption
    if ($caption -and $Lane -gt 0) { $caption = ('{0}, исполнитель {1}' -f $caption, $Lane) }
    if ($caption) { $launch.Add(("caption={0}" -f $caption)) }
    if ($screenText.Why) { $launch.Add(("why={0}" -f $screenText.Why)) }
    # Шаг «Обмены»: режим, лимиты очереди узла и набор объектов прогона «до» (тот же набор для «после»).
    if ($exchangeMode -eq 'Light') { $launch.Add('exchmode=light') }
    $launch.Add(("exchq={0}/{1}" -f $exchangeQueuePerType, $exchangeQueueTotal))
    if ($ExchangeSetFile) { $launch.Add(("exch={0}" -f $ExchangeSetFile)) }
    foreach ($part in @($Extra | Where-Object { $_ })) { $launch.Add($part) }

    $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
        '/DisableStartupDialogs',
        '/DisableStartupMessages',
        '/Execute', ('"{0}"' -f $selfCheckEpf),
        ('/C"{0}"' -f ($launch.ToArray() -join ';'))
    )
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f ([regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')))

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $idle = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title $Title
    $null = $process.Handle

    return [pscustomobject]@{
        OutDir = $OutDir; Title = $Title; StartFrom = $StartFrom; Lane = $Lane
        Process = $process; Watch = $watch; Idle = $idle
        ResultFile = (Join-Path $OutDir 'result.txt'); StartedFile = (Join-Path $OutDir 'started.txt')
        KnownState = $knownState; KnownFile = $knownFile
        State = ''; Started = $false; PieceCount = -1; Waiting = $false
        Progress = 'клиент запускается'; Done = -1; Total = 0; Header = @{}; Blocks = @()
    }
}

function Update-SelfCheckSession {
    # Один опрос сеанса: чем он кончился - в State (пусто - идёт), ход - в Progress, Done, Total, заголовок последней
    # части журнала - в Header. Waiting - сеанс ждёт сигнала гейта (второй исполнитель до старта, первый - пока
    # второй не закончил): так он не считается зависшим.
    param($Session)
    Test-UiStop
    if ($Session.State) { return }
    $OutDir = $Session.OutDir
    $Title = $Session.Title
    if (Test-Path -LiteralPath $Session.ResultFile) { $Session.State = 'result'; return }
    if ($Session.Process.HasExited) {
        # Итог мог записаться в последний момент.
        Wait-UiDelay -Seconds 2
        if (Test-Path -LiteralPath $Session.ResultFile) { $Session.State = 'result' } else { $Session.State = 'exited' }
        return
    }
    if (-not $Session.Started) {
        if (Test-Path -LiteralPath $Session.StartedFile) { $Session.Started = $true; $Session.Idle.Restart() }
        elseif ($Session.Watch.Elapsed.TotalSeconds -ge $selfCheckStartTimeoutSec) { $Session.State = 'nostart'; return }
    }
    else {
        $countNow = @(Get-SelfCheckPieceFiles $OutDir).Count
        if ($countNow -ne $Session.PieceCount -or $Session.Waiting) { $Session.PieceCount = $countNow; $Session.Idle.Restart() }
        elseif ($Session.Idle.Elapsed.TotalSeconds -ge $selfCheckStallSec) { $Session.State = 'stalled'; return }
        if ($Session.Watch.Elapsed.TotalSeconds -ge $selfCheckTimeoutSec) { $Session.State = 'timeout'; return }
    }

    # Ход: какое задание из скольких - по последней части журнала; полоса настоящая.
    $Session.Progress = 'клиент запускается'
    if ($Session.Started) { $Session.Progress = 'обработка открылась, готовит задания' }
    $files = @(Get-SelfCheckPieceFiles $OutDir)
    if ($files.Count -gt 0) {
        try {
            $lastPiece = Read-SelfCheckPiece $files[$files.Count - 1].FullName
            $Session.Header = $lastPiece.Header
            if ($lastPiece.Header.ContainsKey('n')) {
                $Session.Done = [int]$lastPiece.Header['n']
                $Session.Total = [int]$lastPiece.Header['total']
                $Session.Progress = "задание {0} из {1}: {2}" -f ($Session.Done + 1), $Session.Total, $lastPiece.Header['title']
            }
            if ($lastPiece.Blocks.Count -gt 0) {
                $Session.Blocks = $lastPiece.Blocks
                try { Add-SelfCheckKnownCounts -State $Session.KnownState -Files $files -Finished $false; Write-SelfCheckKnownFile -State $Session.KnownState -Path $Session.KnownFile } catch { }
                if ($Session.Lane -le 1) { Send-UiSubPlan -Title $Title -Current ([string]$lastPiece.Header['step']) -Task ([string]$lastPiece.Header['title']) -Blocks $lastPiece.Blocks -Known $Session.KnownState.ByStep }
            }
        }
        catch { }
    }
}

function Complete-SelfCheckSession {
    # Сеанс кончился (State не пустой): закрыть клиент, снять окна, если он не дописал итог, прочитать последнюю
    # целую часть журнала. Ответ - тот же, что у Invoke-SelfCheckSession.
    param($Session)
    Test-UiStop
    $state = $Session.State
    $process = $Session.Process
    $OutDir = $Session.OutDir
    $windows = @()
    if ($state -eq 'result') {
        # После записи итога обработка закрывает 1С сама.
        if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
        }
    }
    elseif ($state -ne 'exited') {
        # Сначала снимаем окна клиента, потом закрываем его.
        $windows = @(Save-ProcessWindows -ProcessId $process.Id -FilePrefix (Join-Path $OutDir 'client'))
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
        [System.IO.File]::WriteAllLines((Join-Path $OutDir 'client_windows.txt'), [string[]]$windows, $Utf8Bom)
    }
    $Session.Watch.Stop()
    # Сеанс на сервере закрывается не мгновенно: следующий шаг не должен на него наткнуться.
    Wait-UiDelay -Seconds 5

    # Последняя целая часть журнала говорит, какое задание выполнялось.
    $lastN = -1
    $lastKey = ''
    $lastTitle = ''
    $total = 0
    $files = @(Get-SelfCheckPieceFiles $OutDir)
    for ($index = $files.Count - 1; $index -ge 0; $index--) {
        $piece = $null
        try { $piece = Read-SelfCheckPiece $files[$index].FullName } catch { continue }
        if (-not $piece.Complete) { continue }
        if ($piece.Header.ContainsKey('n')) {
            $lastN = [int]$piece.Header['n']
            $lastKey = [string](Get-Setting $piece.Header 'key' '')
            $lastTitle = [string](Get-Setting $piece.Header 'title' '')
            $total = [int](Get-Setting $piece.Header 'total' 0)
        }
        break
    }
    if ($total -le 0 -and $Session.Total -gt 0) { $total = $Session.Total }

    $who = 'самопроверка'
    if ($Session.Lane -gt 0) { $who = 'самопроверка (исполнитель {0})' -f $Session.Lane }
    Write-RunLog ("  {0}: сеанс кончился как {1}, секунд {2}, частей журнала {3}, последнее задание {4}" -f $who, $state, [int]$Session.Watch.Elapsed.TotalSeconds, $files.Count, $lastN)
    # Статистика: целый прогон самопроверки - OK, продолжение после остановки - PART (в прогноз не идёт),
    # «база та же, не запускалась» - SKIP. Размер - число заданий. Исполнитель из двух - PART: это часть самопроверки.
    $statStatus = 'FAIL'
    if ($state -eq 'result') {
        $statStatus = 'OK'
        if ($Session.StartFrom -gt 0 -or $Session.Lane -gt 0) { $statStatus = 'PART' }
        if ([string](Get-Setting (Read-KeyValueFile $Session.ResultFile) 'status' '') -ne 'done') { $statStatus = 'SKIP' }
    }
    Add-StatFact -Title $Session.Title -Seconds $Session.Watch.Elapsed.TotalSeconds -Status $statStatus -Size $total

    return [pscustomobject]@{
        State      = $state
        Dir        = $OutDir
        Seconds    = [int]$Session.Watch.Elapsed.TotalSeconds
        Result     = (Read-KeyValueFile $Session.ResultFile)
        Info       = (Read-KeyValueFile (Join-Path $OutDir 'info.txt'))
        Windows    = $windows
        LastN      = $lastN
        LastKey    = $lastKey
        LastTitle  = $lastTitle
        Total      = $total
        PieceCount = $files.Count
        Lane       = $Session.Lane
    }
}

function Invoke-SelfCheckSession {
    # Один сеанс обработки «Выполнить после обновления» в режиме автозапуска.
    # Чем кончился: result - обработка записала итог; exited - клиент закрылся без итога;
    # nostart - обработка не открылась; stalled - новых частей журнала нет дольше SelfCheckStallMin;
    # timeout - сеанс идёт дольше SelfCheckTimeoutMin.
    param([string]$OutDir, [string]$Known, [int]$StartFrom, [string]$Title, [string]$ExchangeSetFile = '', [string[]]$Extra = @())

    $session = Start-SelfCheckSession -OutDir $OutDir -Known $Known -StartFrom $StartFrom -Title $Title -ExchangeSetFile $ExchangeSetFile -Extra $Extra
    $progressShown = $false
    while ($true) {
        Step-BackgroundCheckQueue
        Update-SelfCheckSession $session
        if ($session.State) { break }
        # 3 секунды до следующей проверки файлов - анимация строки хода.
        for ($frame = 0; $frame -lt 12; $frame++) {
            Write-UiProgress -Title $Title -Elapsed $session.Watch.Elapsed.TotalSeconds -Expected (Get-ExpectedStepSeconds $Title) -Done $session.Done -Total $session.Total -Detail $session.Progress
            $progressShown = $true
            if ($session.Process.HasExited -or (Test-Path -LiteralPath $session.ResultFile)) { break }
            Start-Sleep -Milliseconds 250
        }
    }
    if ($progressShown) { Complete-UiProgress }
    return (Complete-SelfCheckSession $session)
}

# ** Хлебников С.Ю. 20261120 Два исполнителя самопроверки (раздел 5.25).
# Группу заданий (SelfCheckSplitGroup) делят два сеанса обработки: первый выполняет всё остальное и половину
# группы, второй - другую половину. Сигналы - файл par.txt в папке сеанса: go=1 - второму начинать (первый дошёл
# до группы), done2=1 - первому идти дальше (второй закончил), stop=1 - второму не начинать. Второй сеанс
# запускается, только когда первый записал список заданий (plan.txt): обработка прежней версии деления не знает,
# и второй сеанс выполнил бы всю самопроверку одновременно с первым. Итог сводится по ключам заданий
# (Get-SelfCheckLaneProblems): каждое задание списка - ровно один раз и у своего исполнителя.

function New-SelfCheckLane {
    param([int]$Number, [string[]]$Extra, [string]$Known)
    return [pscustomobject]@{
        Number = $Number; Extra = $Extra; Known = $Known; Attempt = 0; StartFrom = 0; Current = $null
        Sessions = (New-Object System.Collections.Generic.List[object]); Finished = $false; State = ''
        Signals = (New-Object System.Collections.Generic.List[string]); Problems = (New-Object System.Collections.Generic.List[string])
    }
}

function Write-SelfCheckLaneSignal {
    # Сигнал исполнителю: строка в par.txt папки его сеанса. Сигналы копятся: перезапущенный сеанс получает их сразу.
    param($Lane, [string]$Signal = '')
    if ($Signal -and -not $Lane.Signals.Contains($Signal)) { $Lane.Signals.Add($Signal) }
    if ($null -eq $Lane.Current -or $Lane.Signals.Count -eq 0) { return }
    $path = Join-Path $Lane.Current.OutDir 'par.txt'
    # Файл пишется на месте, а не заменой: удалить файл, который сеанс сейчас читает, Windows не даст. Открыт без
    # права записи - повтор. Короткий файл пишется целиком; недописанное сеанс прочтёт как «сигнала нет» и перечитает.
    for ($try = 1; $try -le 20; $try++) {
        try { [System.IO.File]::WriteAllLines($path, $Lane.Signals.ToArray(), $Utf8Bom); return }
        catch { Start-Sleep -Milliseconds 250 }
    }
    Write-RunLog ("Самопроверка: сигнал исполнителю {0} не записался в {1}" -f $Lane.Number, $path)
}

function Start-SelfCheckLane {
    # Очередной сеанс исполнителя: папка w<номер>-try<попытка>, сигналы - до запуска клиента.
    param($Lane, [string]$BaseDir, [string]$Title, [string]$ExchangeSetFile)
    $Lane.Attempt++
    $dir = Join-Path $BaseDir ("w{0}-try{1}" -f $Lane.Number, $Lane.Attempt)
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    if ($Lane.Signals.Count -gt 0) { [System.IO.File]::WriteAllLines((Join-Path $dir 'par.txt'), $Lane.Signals.ToArray(), $Utf8Bom) }
    $known = ''
    if ($Lane.Attempt -eq 1) { $known = $Lane.Known }
    $Lane.Current = Start-SelfCheckSession -OutDir $dir -Known $known -StartFrom $Lane.StartFrom -Title $Title -ExchangeSetFile $ExchangeSetFile -Extra $Lane.Extra -Lane $Lane.Number
}

function Invoke-SelfCheckLanes {
    # Самопроверка двумя исполнителями. Ответ: Sessions - сеансы первого, потом второго (как у одного исполнителя),
    # Problems, State (как у Invoke-SelfCheck), Lanes - исполнители для сверки заданий.
    param([string]$BaseDir, [string]$Known, [string]$Title, [string]$ExchangeSetFile, [string]$Group, [string[]]$Extra, [string[]]$ExtraFirst = @(), [string[]]$ExtraSecond = @())
    $first = New-SelfCheckLane -Number 1 -Extra (@($Extra) + @($ExtraFirst) + @(("split={0}" -f $Group), 'worker=1')) -Known $Known
    $second = New-SelfCheckLane -Number 2 -Extra (@($Extra) + @($ExtraSecond) + @(("split={0}" -f $Group), 'worker=2')) -Known ''
    $lanes = @($first, $second)
    # ** Хлебников С.Ю. 20261123 В полном прогоне начинают с общей очереди независимых чтений.
    $earlyReads = ($Extra -contains 'earlyreads=1')
    if ($earlyReads) { Write-RunLog 'Самопроверка: два исполнителя делят независимые проверки в начале прогона' }
    else { Write-RunLog ("Самопроверка: два исполнителя, группу «{0}» делят пополам" -f $Group) }
    # ** Хлебников С.Ю. 20261123 конец
    Start-SelfCheckLane -Lane $first -BaseDir $BaseDir -Title $Title -ExchangeSetFile $ExchangeSetFile
    $go = $false
    $secondStarted = $false
    $progressShown = $false
    while ($true) {
        Step-BackgroundCheckQueue
        # Второй - только когда первый записал список заданий: значит, обработка умеет делить группу.
        if (-not $secondStarted -and -not $second.Finished -and $null -ne $first.Current -and (Test-Path -LiteralPath (Join-Path $first.Current.OutDir 'plan.txt'))) {
            Start-SelfCheckLane -Lane $second -BaseDir $BaseDir -Title $Title -ExchangeSetFile $ExchangeSetFile
            $secondStarted = $true
        }
        foreach ($lane in $lanes) {
            if ($lane.Finished -or $null -eq $lane.Current) { continue }
            $session = $lane.Current
            if ($lane.Number -eq 2) { $session.Waiting = (-not $go) }
            else { $session.Waiting = ([string](Get-Setting $session.Header 'wait' '') -eq '1' -and -not $first.Signals.Contains('done2=1')) }
            Update-SelfCheckSession $session
            if ($lane.Number -eq 1 -and -not $go -and ([string](Get-Setting $session.Header 'group' '') -eq '1' -or [string](Get-Setting $session.Header 'wait' '') -eq '1')) {
                $go = $true
                if ($earlyReads) { Write-RunLog 'Самопроверка: начались независимые проверки, второму исполнителю - начинать' }
                else { Write-RunLog ("Самопроверка: первый исполнитель дошёл до группы «{0}», второму - начинать" -f $Group) }
                Write-SelfCheckLaneSignal -Lane $second -Signal 'go=1'
            }
            # ** Хлебников С.Ю. 20261128 Сигнал из части журнала означает, что все чтения второго закончены.
            # После него второй обращается только к модулям. Его итог и полный список заданий проверяем как обычно.
            if ($lane.Number -eq 2 -and $go -and ($Extra -contains 'overlapcompile=1') -and
                -not $first.Signals.Contains('done2=1') -and [string](Get-Setting $session.Header 'compileonly' '') -eq '1') {
                Write-SelfCheckLaneSignal -Lane $first -Signal 'done2=1'
                Write-RunLog 'Самопроверка: второй закончил чтение данных и проверяет модули, первый продолжает основные проверки'
            }
            # ** Хлебников С.Ю. 20261128 конец
            if (-not $session.State) { continue }

            $ended = Complete-SelfCheckSession $session
            $lane.Sessions.Add($ended)
            $lane.Current = $null
            if ($ended.State -eq 'result') {
                $lane.Finished = $true
                $lane.State = [string](Get-Setting $ended.Result 'status' 'failed')
            }
            elseif ($ended.State -eq 'nostart') {
                $lane.Finished = $true
                $lane.State = 'nostart'
                $lane.Problems.Add(("исполнитель {0}: обработка не открылась за {1} с" -f $lane.Number, $selfCheckStartTimeoutSec))
            }
            else {
                # Сеанс оборвался: как у одного исполнителя - перезапуск со следующего задания.
                $place = 'до первого задания'
                if ($ended.LastN -ge 0) { $place = "на задании {0} из {1}: {2}" -f ($ended.LastN + 1), $ended.Total, $ended.LastTitle }
                $what = 'клиент 1С закрылся без итога'
                if ($ended.State -eq 'stalled') { $what = "нет движения {0} мин, клиент остановлен" -f [int]($selfCheckStallSec / 60) }
                if ($ended.State -eq 'timeout') { $what = "сеанс идёт дольше {0} мин, клиент остановлен" -f [int]($selfCheckTimeoutSec / 60) }
                $problem = "исполнитель {0}, сеанс {1}: {2} {3}" -f $lane.Number, $lane.Attempt, $what, $place
                if ($ended.Windows.Count -gt 0) { $problem += ("; окна клиента: {0}" -f ($ended.Windows -join '; ')) }
                $lane.Problems.Add($problem)
                if ($ended.State -eq 'timeout' -or $ended.LastN -lt 0 -or $lane.Attempt -gt $selfCheckRestarts) {
                    $lane.Finished = $true
                    $lane.State = 'incomplete'
                }
                else {
                    $lane.StartFrom = $ended.LastN + 1
                    Write-Host ("       исполнитель {0}: {1} {2}. Перезапускаю со следующего задания" -f $lane.Number, $what, $place) -ForegroundColor Yellow
                    Start-SelfCheckLane -Lane $lane -BaseDir $BaseDir -Title $Title -ExchangeSetFile $ExchangeSetFile
                }
            }
            if ($lane.Number -eq 2 -and $lane.Finished) {
                Write-RunLog ("Самопроверка: второй исполнитель закончил ({0})" -f $lane.State)
                Write-SelfCheckLaneSignal -Lane $first -Signal 'done2=1'
            }
            if ($lane.Number -eq 1 -and $lane.Finished -and -not $second.Finished) {
                if (-not $secondStarted) {
                    # Первый кончил раньше, чем второй запустился: база та же, отказ, обработка прежней версии (списка
                    # нет, группу она не делит) или группу делить не стали - тогда у второго нет заданий. Если они
                    # всё же есть, сверка заданий покажет их невыполненными.
                    $second.Finished = $true
                    $second.State = 'notneeded'
                }
                elseif (-not $go) {
                    Write-SelfCheckLaneSignal -Lane $second -Signal 'stop=1'
                }
            }
        }
        if ($first.Finished -and $second.Finished) { break }
        # 3 секунды до следующей проверки - строка хода по первому исполнителю, второй - в пояснении.
        $shown = $first.Current
        if ($null -eq $shown) { $shown = $second.Current }
        $detail = ''
        if ($null -ne $first.Current) { $detail = 'исп. 1: ' + $first.Current.Progress }
        if ($null -ne $second.Current) {
            $secondText = $second.Current.Progress
            if (-not $go) { $secondText = 'ждёт, пока первый дойдёт до группы' }
            $detail = ($detail + '; исп. 2: ' + $secondText).TrimStart(';', ' ')
        }
        for ($frame = 0; $frame -lt 12; $frame++) {
            if ($null -eq $shown) { break }
            Write-UiProgress -Title $Title -Elapsed $shown.Watch.Elapsed.TotalSeconds -Expected (Get-ExpectedStepSeconds $Title) -Done $shown.Done -Total $shown.Total -Detail $detail
            $progressShown = $true
            if ($shown.Process.HasExited -or (Test-Path -LiteralPath $shown.ResultFile)) { break }
            Start-Sleep -Milliseconds 250
        }
    }
    if ($progressShown) { Complete-UiProgress }

    $sessions = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[string]
    foreach ($lane in $lanes) {
        foreach ($item in $lane.Sessions) { $sessions.Add($item) }
        foreach ($item in $lane.Problems) { $problems.Add($item) }
    }
    $state = $first.State
    if ($state -eq 'done' -and @('done', 'stopped', 'notneeded') -notcontains $second.State) { $state = 'incomplete' }
    return [pscustomobject]@{ Sessions = $sessions; Problems = $problems; State = $state; Lanes = $lanes }
}

function Read-SelfCheckPlan {
    # plan.txt исполнителя: «номер<TAB>исполнитель<TAB>ключ задания». Нет файла - $null.
    param([string]$Dir)
    $path = Join-Path $Dir 'plan.txt'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($line in [System.IO.File]::ReadAllLines($path, [System.Text.Encoding]::UTF8)) {
        if ($null -eq $line) { continue }
        $fields = $line.TrimStart([char]0xFEFF).Split("`t")
        if ($fields.Count -lt 3) { continue }
        $rows.Add([pscustomobject]@{ N = $fields[0]; Lane = [int]$fields[1]; Key = ($fields[2..($fields.Count - 1)] -join "`t") })
    }
    return $rows.ToArray()
}

function Get-SelfCheckLaneProblems {
    # Сверка заданий двух исполнителей с их списком: каждое задание - ровно один раз и у своего исполнителя.
    # Ожидание второго - не задание. Строки сверки - в selfcheck-<Label>.lanes.txt. Ответ - проблемы для итога шага.
    param($Lanes, [string]$Label)
    $problems = New-Object System.Collections.Generic.List[string]
    $first = $Lanes[0]
    if ($first.Sessions.Count -eq 0) { return $problems.ToArray() }
    $plan = Read-SelfCheckPlan $first.Sessions[0].Dir
    if ($null -eq $plan) {
        # Обработка прежней версии деления не знает: второй не запускался, первый выполнил всё - как один исполнитель.
        if ($Lanes[1].Sessions.Count -eq 0) {
            Write-RunLog 'Самопроверка: обработка не записала список заданий (plan.txt) - группу не делит, шла одним исполнителем'
            return $problems.ToArray()
        }
        $problems.Add('первый исполнитель не записал список заданий (plan.txt): задания исполнителей не сверить')
        return $problems.ToArray()
    }
    $planText = (@($plan | ForEach-Object { '{0}|{1}' -f $_.Lane, $_.Key }) -join "`n")
    foreach ($lane in $Lanes) {
        foreach ($session in $lane.Sessions) {
            if ($lane.Number -eq 1 -and $session -eq $first.Sessions[0]) { continue }
            $other = Read-SelfCheckPlan $session.Dir
            if ($null -eq $other) { continue }
            $otherText = (@($other | ForEach-Object { '{0}|{1}' -f $_.Lane, $_.Key }) -join "`n")
            if ($otherText -ne $planText) { $problems.Add(("у исполнителя {0} (сеанс {1}) другой список заданий, чем у первого: исполнители видят базу по-разному" -f $lane.Number, (Split-Path -Leaf $session.Dir))) }
        }
    }
    $expected = @{}
    $done = @{}
    foreach ($row in $plan) {
        $id = '{0}|{1}' -f $row.Lane, $row.Key
        if (-not $expected.ContainsKey($id)) { $expected[$id] = 0 }
        $expected[$id]++
    }
    foreach ($lane in $Lanes) {
        foreach ($session in $lane.Sessions) {
            foreach ($file in @(Get-SelfCheckPieceFiles $session.Dir)) {
                $piece = $null
                try { $piece = Read-SelfCheckPiece $file.FullName } catch { continue }
                if (-not $piece.Header.ContainsKey('n')) { continue }
                $key = [string](Get-Setting $piece.Header 'key' '')
                if ([string](Get-Setting $piece.Header 'wait' '') -eq '1' -or $key.StartsWith('Ожидание/')) { continue }
                $id = '{0}|{1}' -f $lane.Number, $key
                if (-not $done.ContainsKey($id)) { $done[$id] = 0 }
                $done[$id]++
            }
        }
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $missing = New-Object System.Collections.Generic.List[string]
    $extra = New-Object System.Collections.Generic.List[string]
    foreach ($id in @(@($expected.Keys) + @($done.Keys) | Sort-Object -Unique)) {
        $want = 0
        if ($expected.ContainsKey($id)) { $want = $expected[$id] }
        $got = 0
        if ($done.ContainsKey($id)) { $got = $done[$id] }
        $laneNumber = $id.Substring(0, $id.IndexOf('|'))
        $taskKey = $id.Substring($id.IndexOf('|') + 1)
        $lines.Add(("{0}`t{1}`t{2}`t{3}" -f $laneNumber, $taskKey, $want, $got))
        if ($got -lt $want) { $missing.Add(("{0} (исполнитель {1})" -f $taskKey, $laneNumber)) }
        if ($got -gt $want) { $extra.Add(("{0} (исполнитель {1}, раз {2})" -f $taskKey, $laneNumber, $got)) }
    }
    [System.IO.File]::WriteAllLines((Join-Path $RunDir ("selfcheck-{0}.lanes.txt" -f $Label)), $lines.ToArray(), $Utf8Bom)
    if ($missing.Count -gt 0) {
        $shown = @($missing | Select-Object -First 10) -join '; '
        if ($missing.Count -gt 10) { $shown += ('; и ещё {0}' -f ($missing.Count - 10)) }
        $problems.Add(("не выполнены задания из списка ({0}): {1}; всё - selfcheck-{2}.lanes.txt" -f $missing.Count, $shown, $Label))
    }
    if ($extra.Count -gt 0) {
        $problems.Add(("задания сверх списка или повторно ({0}): {1}" -f $extra.Count, (@($extra | Select-Object -First 10) -join '; ')))
    }
    Write-RunLog ("Самопроверка: сверка заданий исполнителей - по списку {0}, не выполнено {1}, лишних {2}" -f $plan.Count, $missing.Count, $extra.Count)
    return $problems.ToArray()
}
# ** Хлебников С.Ю. 20261120 конец

function Invoke-SelfCheck {
    # Самопроверка базы целиком: сеансы обработки с перезапуском после зависшего задания, сборка журнала
    # и записей для сравнения. Итог: done - выполнена; same - база не менялась, не запускалась;
    # incomplete - выполнена не до конца; nostart, refused, failed - не выполнялась.
    # ** Хлебников С.Ю. 20261120 OnlyGroup - только одна группа заданий (служебный запуск -SelfCheckGroup); Workers -
    # исполнителей (0 - из настроек). Два исполнителя делят SelfCheckSplitGroup, в служебном запуске - саму группу.
    param([string]$Label, [string]$Known, [string]$Title, [string]$ExchangeSetFile = '', [string]$OnlyGroup = '', [int]$Workers = 0)

    $baseDir = Join-Path $RunDir ("selfcheck-{0}" -f $Label)
    $sessions = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[string]
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $state = ''
    $startFrom = 0
    $attempt = 0
    # ** Хлебников С.Ю. 20261120 Одна группа и два исполнителя
    $extraParts = @()
    if ($OnlyGroup) { $extraParts += ("only={0}" -f $OnlyGroup) }
    $workerCount = $Workers
    if ($workerCount -le 0) { $workerCount = $selfCheckWorkerCount }
    $splitGroup = $selfCheckSplit
    if ($OnlyGroup) { $splitGroup = $OnlyGroup }
    elseif ($workerCount -ge 2 -and $splitGroup -and [bool](Get-Setting $cfg 'SelfCheckEarlyReads' $false)) {
        # ** Хлебников С.Ю. 20261123 Два сеанса делят чтения до перехода к операциям с документами.
        $extraParts += @('earlyreads=1', 'overlapcompile=1')
    }
    $extraFirst = @()
    $extraSecond = @()
    $b64TempFile = ''
    if ($selfCheckBgWorkers -gt 0 -and -not $OnlyGroup -and (Test-Path -LiteralPath $selfCheckEpf)) {
        New-Item -ItemType Directory -Path $baseDir -Force | Out-Null
        $b64TempFile = Join-Path $baseDir 'selfcheck.b64'
        [System.IO.File]::WriteAllText($b64TempFile, [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($selfCheckEpf)), [System.Text.Encoding]::ASCII)
        $extraFirst = @(("bgworkers={0}" -f $selfCheckBgWorkers), ("bgmod={0}" -f $selfCheckBgModule), ("epfb64={0}" -f $b64TempFile))
        $extraSecond = @('bgmode=1')
    }
    $laneRun = $null
    # ** Хлебников С.Ю. 20261120 конец

    Write-Host ("  ...  {0}: начато в {1}; сеанс не дольше {2} мин, без движения не дольше {3} мин" -f $Title, (Get-Date -Format 'HH:mm:ss'), [int]($selfCheckTimeoutSec / 60), [int]($selfCheckStallSec / 60)) -ForegroundColor DarkGray

    try {
    # ** Хлебников С.Ю. 20261120 Два исполнителя - свой цикл сеансов (Invoke-SelfCheckLanes), сборка журнала та же.
    if ($workerCount -ge 2 -and $splitGroup) {
        $laneRun = Invoke-SelfCheckLanes -BaseDir $baseDir -Known $Known -Title $Title -ExchangeSetFile $ExchangeSetFile -Group $splitGroup -Extra $extraParts -ExtraFirst $extraFirst -ExtraSecond $extraSecond
        foreach ($item in $laneRun.Sessions) { $sessions.Add($item) }
        foreach ($item in $laneRun.Problems) { $problems.Add($item) }
        $state = $laneRun.State
    }
    # ** Хлебников С.Ю. 20261120 конец

    while ($null -eq $laneRun) {
        $attempt++
        $knownNow = ''
        if ($attempt -eq 1) { $knownNow = $Known }
        $session = Invoke-SelfCheckSession -OutDir (Join-Path $baseDir ("try{0}" -f $attempt)) -Known $knownNow -StartFrom $startFrom -Title $Title -ExchangeSetFile $ExchangeSetFile -Extra (@($extraParts) + @($extraFirst))
        $sessions.Add($session)

        if ($session.State -eq 'result') {
            $state = [string](Get-Setting $session.Result 'status' 'failed')
            break
        }
        if ($session.State -eq 'nostart') { $state = 'nostart'; break }

        # Сеанс оборвался: завис, вышло время или клиент закрылся.
        $place = 'до первого задания'
        if ($session.LastN -ge 0) { $place = "на задании {0} из {1}: {2}" -f ($session.LastN + 1), $session.Total, $session.LastTitle }
        $what = 'клиент 1С закрылся без итога'
        if ($session.State -eq 'stalled') { $what = "нет движения {0} мин, клиент остановлен" -f [int]($selfCheckStallSec / 60) }
        if ($session.State -eq 'timeout') { $what = "сеанс идёт дольше {0} мин, клиент остановлен" -f [int]($selfCheckTimeoutSec / 60) }
        $problem = "сеанс {0}: {1} {2}" -f $attempt, $what, $place
        if ($session.Windows.Count -gt 0) { $problem += ("; окна клиента: {0}" -f ($session.Windows -join '; ')) }
        $problems.Add($problem)

        if ($session.State -eq 'timeout' -or $session.LastN -lt 0 -or $attempt -gt $selfCheckRestarts) { $state = 'incomplete'; break }
        $startFrom = $session.LastN + 1
        Write-Host ("       {0} {1}. Перезапускаю со следующего задания" -f $what, $place) -ForegroundColor Yellow
    }
    }
    finally {
        if ($b64TempFile -and (Test-Path -LiteralPath $b64TempFile)) {
            Remove-Item -LiteralPath $b64TempFile -Force -ErrorAction SilentlyContinue
        }
    }

    # Обработка открылась, но не дошла ни до одного задания: это не «неполный прогон», а «не выполнялась».
    if ($state -eq 'incomplete' -and $sessions.Count -eq 1 -and $sessions[0].LastN -lt 0) { $state = 'failed' }
    # ** Хлебников С.Ю. 20261120 Два исполнителя: каждое задание списка - ровно один раз, иначе прогон неполный.
    if ($null -ne $laneRun -and $sessions.Count -gt 0 -and ($state -eq 'done' -or $state -eq 'incomplete')) {
        $laneProblems = @(Get-SelfCheckLaneProblems -Lanes $laneRun.Lanes -Label $Label)
        foreach ($item in $laneProblems) { $problems.Add($item) }
        if ($laneProblems.Count -gt 0 -and $state -eq 'done') { $state = 'incomplete' }
    }
    if ($state -eq 'nostart' -and $sessions.Count -eq 0) { $state = 'failed' }
    # ** Хлебников С.Ю. 20261120 конец

    # Журнал и записи собираются из частей всех сеансов. Строки части относятся к заданию,
    # которое объявила предыдущая часть.
    $journal = New-Object System.Collections.Generic.List[string]
    $records = New-Object System.Collections.Generic.List[string]
    $snapshots = [ordered]@{}
    $metrics = @{}
    $exchange = [ordered]@{}
    $timings = New-Object System.Collections.Generic.List[object]
    $timingsInvariant = [System.Globalization.CultureInfo]::InvariantCulture
    $number = 0
    foreach ($session in $sessions) {
        $number++
        if ($sessions.Count -gt 1 -and $session.Lane -gt 0) { $journal.Add(("##### исполнитель {0}, сеанс {1} #####" -f $session.Lane, $number)) }
        elseif ($sessions.Count -gt 1) { $journal.Add(("##### сеанс {0} #####" -f $number)) }
        $key = '(начало)'
        $worker = if ($session.Lane -gt 0) { 'w' + $session.Lane } else { 'w1' }
        $prevTask = $null
        foreach ($file in @(Get-SelfCheckPieceFiles $session.Dir)) {
            $piece = $null
            try { $piece = Read-SelfCheckPiece $file.FullName }
            catch {
                $prevTask = $null
                $problems.Add(("сеанс {0}: часть журнала {1} не прочитана: {2}. Проверь доступ к файлу." -f $number, $file.FullName, (Get-MaskedLine $_.Exception.Message)))
                continue
            }
            if ($null -ne $prevTask) {
                $ms = -1
                $parsedMs = 0
                $nextTime = [datetime]::MinValue
                if ($piece.Header.ContainsKey('elapsed') -and [int]::TryParse([string]$piece.Header['elapsed'], [ref]$parsedMs) -and $parsedMs -ge 0) {
                    $ms = $parsedMs
                }
                elseif ($null -ne $prevTask.Time -and $piece.Header.ContainsKey('time') -and [datetime]::TryParseExact([string]$piece.Header['time'], 'yyyy-MM-dd HH:mm:ss', $timingsInvariant, [System.Globalization.DateTimeStyles]::None, [ref]$nextTime)) {
                    $ms = [int][Math]::Max(0, [Math]::Round(($nextTime - $prevTask.Time).TotalMilliseconds))
                }
                $timings.Add([pscustomobject]@{ Ms = $ms; Worker = $prevTask.Worker; Group = $prevTask.Group; Key = $prevTask.Key; Title = $prevTask.Title })
                $prevTask = $null
            }
            foreach ($line in $piece.Body) { $journal.Add($line) }
            foreach ($record in @(ConvertTo-SelfCheckRecords -Key $key -Lines $piece.Body)) { $records.Add($record) }
            foreach ($snapKey in @($piece.Snapshots.Keys)) {
                # «время|...» - замер длительности операции: не снимок, а число миллисекунд (шаг «Время ключевых операций»).
                if ($snapKey.StartsWith('время|')) {
                    $msText = (@($piece.Snapshots[$snapKey]) -join '').Trim()
                    $msValue = 0
                    if ([int]::TryParse($msText, [ref]$msValue)) { $metrics[$snapKey.Substring(6)] = $msValue }
                    continue
                }
                # «выгрузка|<узел>|<объект>|<УИД>» - итог пробной выгрузки объекта в шаге «Обмены»: ok или fail
                # и описание ошибки. Не снимок: по этим итогам сравниваются «до» и «после» (Compare-ExchangeResults).
                if ($snapKey.StartsWith('выгрузка|')) {
                    $exchangeLines = @($piece.Snapshots[$snapKey] | Where-Object { $null -ne $_ })
                    $exchangeState = 'fail'
                    if ($exchangeLines.Count -gt 0 -and ([string]$exchangeLines[0]).Trim() -eq 'ok') { $exchangeState = 'ok' }
                    $exchangeText = ''
                    if ($exchangeLines.Count -gt 1) { $exchangeText = ((@($exchangeLines | Select-Object -Skip 1) -join ' ').Trim()) }
                    $exchange[$snapKey.Substring(9)] = [pscustomobject]@{ State = $exchangeState; Text = $exchangeText }
                    continue
                }
                $snapshots[$snapKey] = Format-SelfCheckSnapshot $piece.Snapshots[$snapKey]
            }
            if ($piece.Header.ContainsKey('n') -and $piece.Header.ContainsKey('key')) {
                $taskTime = $null
                $parsedTime = [datetime]::MinValue
                if ($piece.Header.ContainsKey('time') -and [datetime]::TryParseExact([string]$piece.Header['time'], 'yyyy-MM-dd HH:mm:ss', $timingsInvariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsedTime)) {
                    $taskTime = $parsedTime
                }
                $taskKey = ([string]$piece.Header['key']) -replace '[\r\n\t]+', ' '
                $taskGroup = ''
                if ($piece.Header.ContainsKey('step')) { $taskGroup = ([string]$piece.Header['step']) -replace '[\r\n\t]+', ' ' }
                if (-not $taskGroup) { $taskGroup = $taskKey.Split('/')[0] }
                $taskTitle = ''
                if ($piece.Header.ContainsKey('title')) { $taskTitle = ([string]$piece.Header['title']) -replace '[\r\n\t]+', ' ' }
                $prevTask = @{ Worker = $worker; Group = $taskGroup; Key = $taskKey; Title = $taskTitle; Time = $taskTime }
            }
            if ($piece.Header.ContainsKey('key')) { $key = [string]$piece.Header['key'] }
            else { $key = '(конец)' }
        }
        if ($null -ne $prevTask) {
            $ms = -1
            $resultFile = Join-Path $session.Dir 'result.txt'
            if ($null -ne $prevTask.Time -and (Test-Path -LiteralPath $resultFile)) {
                $endStamp = (Get-Item -LiteralPath $resultFile).LastWriteTime
                $ms = [int][Math]::Max(0, [Math]::Round(($endStamp - $prevTask.Time).TotalMilliseconds))
            }
            $timings.Add([pscustomobject]@{ Ms = $ms; Worker = $prevTask.Worker; Group = $prevTask.Group; Key = $prevTask.Key; Title = $prevTask.Title })
        }
        if ($session.State -ne 'result' -and $session.LastN -ge 0) {
            # Задание, на котором сеанс оборвался, считается ошибкой этого задания.
            $records.Add(('[ОШИБКА] {0} :: {1}' -f $session.LastKey, $SelfCheckBrokenTask))
            $journal.Add(("{0} [ОШИБКА]   {1}: {2} (запись гейта)" -f (Get-Date -Format 'HH:mm:ss'), $session.LastTitle, $SelfCheckBrokenTask))
        }
        if ($session.State -eq 'result') {
            $writeErrors = [int](Get-Setting $session.Result 'writeerrors' 0)
            $declared = [int](Get-Setting $session.Result 'pieces' 0)
            if ($writeErrors -gt 0 -or $declared -ne $session.PieceCount) {
                $problems.Add(("сеанс {0}: журнал записан не полностью (частей по счёту обработки {1}, на диске {2}, ошибок записи {3})" -f $number, $declared, $session.PieceCount, $writeErrors))
            }
        }
    }

    $journalPath = Join-Path $RunDir ("selfcheck-{0}.journal.txt" -f $Label)
    [System.IO.File]::WriteAllLines($journalPath, $journal.ToArray(), $Utf8Bom)
    [System.IO.File]::WriteAllLines((Join-Path $RunDir ("selfcheck-{0}.norm.txt" -f $Label)), $records.ToArray(), $Utf8Bom)
    # Снимки шагов (сообщения обмена и т.п.) - уже приведённые к виду для сравнения. Файл пишется,
    # только если снимки есть: обработка прежней версии их не присылает.
    if ($snapshots.Count -gt 0) { Write-SelfCheckSnapshots -Snapshots $snapshots -Path (Join-Path $RunDir ("selfcheck-{0}.snapshots.txt" -f $Label)) }
    if ($exchange.Count -gt 0) { Write-ExchangeResults -Results $exchange -Path (Join-Path $RunDir ("selfcheck-{0}.exchange.txt" -f $Label)) }
    if ($metrics.Count -gt 0) {
        [System.IO.File]::WriteAllLines((Join-Path $RunDir ("selfcheck-{0}.metrics.txt" -f $Label)), [string[]]@($metrics.Keys | Sort-Object | ForEach-Object { '{0}{1}{2}' -f $metrics[$_], "`t", $_ }), $Utf8Bom)
    }
    if ($timings.Count -gt 0) {
        $timingLines = New-Object System.Collections.Generic.List[string]
        $timingLines.Add("ms`tworker`tgroup`tkey`ttitle")
        foreach ($row in @($timings | Sort-Object -Property @{ Expression = { $_.Ms }; Descending = $true }, @{ Expression = { $_.Key }; Ascending = $true })) {
            $timingLines.Add(("{0}`t{1}`t{2}`t{3}`t{4}" -f $row.Ms, $row.Worker, $row.Group, $row.Key, $row.Title))
        }
        [System.IO.File]::WriteAllLines((Join-Path $RunDir ("selfcheck-{0}.timings.txt" -f $Label)), $timingLines.ToArray(), $Utf8Bom)
    }

    # Отпечаток состояния базы на начало первого сеанса. Ненадёжный отпечаток не используется вовсе.
    $fingerprint = ''
    $firstInfo = $sessions[0].Info
    $candidate = [string](Get-Setting $firstInfo 'fingerprint' '')
    if ($candidate -match '^[0-9a-f]{64}$' -and [string](Get-Setting $firstInfo 'fingerprintreliable' '0') -eq '1') { $fingerprint = $candidate }
    # ** Хлебников С.Ю. 20261120 Из чего отпечаток посчитан - для Save-SelfCheckLastState и Get-SelfCheckBeforeReason.
    $fingerprintParts = @(Get-SelfCheckFingerprintParts (Join-Path $sessions[0].Dir 'info.txt'))

    $lastSession = $sessions[$sessions.Count - 1]
    $watch.Stop()
    if ($null -ne $laneRun -and -not $OnlyGroup) {
        $overallStatus = 'FAIL'
        if ($state -eq 'same') { $overallStatus = 'SKIP' }
        elseif ($state -eq 'done' -and @($laneRun.Lanes | Where-Object { $_.Attempt -gt 1 }).Count -eq 0) { $overallStatus = 'OK' }
        elseif ($state -eq 'done') { $overallStatus = 'PART' }
        $scSize = $timings.Count
        if ($scSize -le 0 -and $lastSession.Total -gt 0) { $scSize = $lastSession.Total }
        Add-StatFact -Title $Title -Seconds $watch.Elapsed.TotalSeconds -Status $overallStatus -Size $scSize
    }
    return [pscustomobject]@{
        State       = $state
        Records     = $records.ToArray()
        Problems    = $problems.ToArray()
        Fingerprint = $fingerprint
        FingerprintParts = $fingerprintParts
        Seconds     = [int]$watch.Elapsed.TotalSeconds
        Journal     = $journalPath
        Snapshots   = $snapshots
        Metrics     = $metrics
        Exchange    = $exchange
        Message     = [string](Get-Setting $lastSession.Result 'message' '')
        Windows     = $lastSession.Windows
        Sessions    = $sessions.Count
    }
}

function Get-SelfCheckFailure {
    # Почему самопроверка не выполнялась вовсе: текст для вердикта.
    param($Run)
    if ($Run.State -eq 'nostart') {
        $text = "обработка не открылась за {0} с: нет файла started.txt (нет права открывать внешние обработки, включена защита от опасных действий, либо сеанс не стартовал)" -f $selfCheckStartTimeoutSec
        $text += '. Проверь вход в тестовую базу под пользователем прогона и его право открыть обработку.'
        if ($Run.Windows.Count -gt 0) { $text += ("; окна клиента: {0}" -f ($Run.Windows -join '; ')) }
        return $text
    }
    if ($Run.State -eq 'refused') { return ("обработка отказалась работать: {0}. Сверь базу и параметры самопроверки в run.log, затем повтори шаг." -f $Run.Message) }
    $reason = $Run.Message
    if ([string]::IsNullOrEmpty($reason)) { $reason = ($Run.Problems -join ' | ') }
    return ("обработка открылась, но тестирование не началось: {0}. Проверь журнал регистрации 1С за время запуска и результат сеанса в папке самопроверки." -f $reason)
}

function Test-KitBackupFile {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    return ((Get-Item -LiteralPath $Path -ErrorAction Stop).Length -gt 0)
}

function Get-ExtensionHashesFromInfo {
    # ** Хлебников С.Ю. 20261202 Хеш-суммы расширений из info.txt самопроверки: позволяют пропустить лишний /DumpConfigToFiles.
    param([string]$InfoFile)
    $hashes = @{}
    if (-not $InfoFile -or -not (Test-Path -LiteralPath $InfoFile)) { return $hashes }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($InfoFile, [System.Text.Encoding]::UTF8)) } catch { return $hashes }
    $complete = $false
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith('fingerprint=', [System.StringComparison]::Ordinal)) { $complete = $true }
        if ($clean.StartsWith('ext=', [System.StringComparison]::Ordinal)) {
            $parts = $clean.Substring(4).Split('|')
            if ($parts.Count -ge 4 -and $parts[0].Trim() -and $parts[3].Trim()) {
                $hashes[$parts[0].Trim()] = $parts[3].Trim()
            }
        }
    }
    if (-not $complete) { return @{} }
    return $hashes
}

function Get-ExtensionNamesBefore {
    # Имена расширений, которые стояли в базе до загрузки: строки «ext=Имя|...» из сведений самопроверки «до».
    # $null - узнать не удалось: самопроверка до загрузки не выполнялась или обработка не открылась.
    param([string]$InfoFile)
    if (-not (Test-Path -LiteralPath $InfoFile)) { return $null }
    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($InfoFile, [System.Text.Encoding]::UTF8)) }
    catch { return $null }
    $complete = $false
    $names = @{}
    foreach ($line in $lines) {
        if ($null -eq $line) { continue }
        $clean = $line.TrimStart([char]0xFEFF)
        # Строка с отпечатком идёт после списка расширений: есть она - список записан целиком.
        if ($clean.StartsWith('fingerprint=', [System.StringComparison]::Ordinal)) { $complete = $true }
        if ($clean.StartsWith('ext=', [System.StringComparison]::Ordinal)) {
            $name = $clean.Substring(4).Split('|')[0].Trim()
            if ($name) { $names[$name] = $true }
        }
    }
    if (-not $complete) { return $null }
    return $names
}

function Invoke-KitRollback {
    # Возвращает расширения комплекта к состоянию до загрузки. Прежняя версия загружается из before\,
    # расширение, которого до загрузки в базе не было, удаляется. Удаление - только одного расширения
    # по имени (/DeleteCfg -Extension); ключ -AllExtensions здесь не используется никогда.
    param($Plan)
    $lines = New-Object System.Collections.Generic.List[string]
    $allDone = $true
    foreach ($entry in $Plan) {
        if ($entry.Action -eq 'skip' -or $entry.Action -eq 'none') {
            # skip - расширение не загружалось, в базе прежнее; none - загрузилось, а вернуть нечем.
            if ($entry.Action -eq 'none') { $allDone = $false }
            $lines.Add(("[----] {0}" -f $entry.Text))
            continue
        }
        if ([string]::IsNullOrWhiteSpace($entry.Name)) { throw 'Откат: пустое имя расширения.' }

        if ($entry.Action -eq 'epfrestore' -or $entry.Action -eq 'epfremove') {
            # Внешняя обработка: прежняя версия записывается в справочник тем же режимом regepf, новая
            # снимается режимом unregepf - по имени объекта и ссылке элемента вместе, чужой элемент не заденет.
            $proc = $entry.Processing
            $rollbackDir = Join-Path (Get-ProcessingDirectory $proc) 'rollback'
            $guard = ''
            if ($proc.ExpectedTargetHash) {
                $guard = $proc.AppliedSha256
                if (-not $guard) {
                    $allDone = $false
                    $lines.Add(("[FAIL] {0}: нет подтверждения записанного файла, перед откатом нужна сверка" -f $proc.Name))
                    continue
                }
            }
            if ($entry.Action -eq 'epfrestore') {
                $done = 'прежняя версия записана в справочник'
                $session = Invoke-ProcessingSession -Mode 'regepf' -OutDir $rollbackDir -TextFile $entry.Backup -Name $proc.FileName -Ref $proc.TargetRef -ExpectedTargetHash $guard -Title ("Вернуть в справочник прежнюю {0}" -f $proc.Name)
            }
            else {
                $done = 'снята из справочника: публикация «Отключена», помечена на удаление'
                $session = Invoke-ProcessingSession -Mode 'unregepf' -OutDir $rollbackDir -Name $proc.ObjectName -Ref $proc.Ref -ExpectedTargetHash $guard -Title ("Снять из справочника {0}" -f $proc.Name)
            }
            if ($session.State -eq 'result' -and $session.Status -eq 'done') {
                $line = "[OK  ] {0}: {1}" -f $entry.Name, $done
                Write-Host $line -ForegroundColor Green
            }
            else {
                $allDone = $false
                $why = $session.Message
                if ($session.State -ne 'result') { $why = Get-ProcessingFailure $session }
                $line = "[FAIL] {0}: не откатилось - {1}. Итог: {2}" -f $entry.Name, $why, $session.ResultFile
                if ($entry.Action -eq 'epfrestore' -and $proc.OldFile) { $line += (". Прежняя версия файлом: {0}" -f $proc.OldFile) }
                Write-Host $line -ForegroundColor Red
            }
            Write-RunLog $line
            $lines.Add($line)
            continue
        }

        if ($entry.Action -eq 'delete') {
            $done = 'удалено из базы'
            $result = Invoke-Designer -Command @('/DeleteCfg', '-Extension', $entry.Name) `
                -LogName ("rollback_delete_{0}.log" -f $entry.Name) -TimeoutSec $timeoutUpdateSec -Title ("Удалить {0}" -f $entry.Name)
        }
        else {
            $done = 'прежняя версия загружена, конфигурация БД обновлена'
            $result = Invoke-Designer -Command @('/LoadCfg', ('"{0}"' -f $entry.Backup), '-Extension', $entry.Name) `
                -LogName ("rollback_load_{0}.log" -f $entry.Name) -TimeoutSec $timeoutLoadSec -Title ("Вернуть прежнее {0}" -f $entry.Name)
            if ($result.ExitCode -eq 0 -and -not $result.TimedOut) {
                $result = Invoke-Designer -Command @('/UpdateDBCfg', '-Extension', $entry.Name) `
                    -LogName ("rollback_update_{0}.log" -f $entry.Name) -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию БД {0}" -f $entry.Name)
            }
        }

        if ($result.ExitCode -eq 0 -and -not $result.TimedOut) {
            $line = "[OK  ] {0}: {1}" -f $entry.Name, $done
            Write-Host $line -ForegroundColor Green
        }
        else {
            $allDone = $false
            $why = "код {0}: {1}" -f $result.ExitCode, (Get-LogTail $result.Lines)
            if ($result.TimedOut) { $why = 'таймаут, процесс снят' }
            elseif (Test-DesignerBusy $result.Lines) { $why = 'конфигуратор этой базы открыт в другом сеансе' }
            $line = "[FAIL] {0}: не откатилось - {1}. Лог: {2}" -f $entry.Name, $why, (Split-Path -Leaf $result.Log)
            Write-Host $line -ForegroundColor Red
        }
        Write-RunLog $line
        $lines.Add($line)
    }
    return [pscustomobject]@{ Done = $allDone; Lines = $lines.ToArray() }
}

# Get-SessionAppName, Format-ClusterSession — в common.ps1.

function Connect-TestBaseAgent {
    # Агент сервера 1С (COM, V83.COMConnector) для тестовой базы. Имя базы проверяется ещё раз:
    # запрещённые и нетестовые базы отсечены при запуске, но здесь гейт трогает сеансы и свойства базы.
    # Возвращает Connector, Agent, кластеры, в которые пустило, и тексты ошибок.
    $targetBase = $script:Base
    foreach ($name in @(Get-Setting $cfg 'ForbiddenBases' @() | Where-Object { $_ })) {
        if ($targetBase -ieq ([string]$name).Trim()) { throw "Агент сервера: база «$targetBase» в списке запрещённых." }
    }
    $prodBaseCheck = ([string](Get-Setting $cfg 'ProdBase' '')).Trim()
    if ($prodBaseCheck -and ($targetBase -ieq $prodBaseCheck)) { throw "Агент сервера: база «$targetBase» указана как рабочая (ProdBase)." }
    if (-not (Test-GateAllowedTestBaseName -BaseName $targetBase -Config $cfg -Pattern $TestBasePattern)) { throw "Агент сервера: база «$targetBase» не похожа на тестовую и не указана в AllowedTestBases." }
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
        $link.Connector = New-Object -ComObject V83.COMConnector
        $link.Agent = $link.Connector.ConnectAgent($agentAddress)
    }
    catch {
        $link.Errors = @(("не подключился к агенту сервера {0}: {1}" -f $agentAddress, $_.Exception.Message))
        return $link
    }
    $clusters = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($cluster in @($link.Agent.GetClusters())) {
        try {
            $link.Agent.Authenticate($cluster, $link.ClusterUser, $link.ClusterPassword)
            $clusters.Add($cluster)
        }
        catch {
            $errors.Add(("кластер {0}: не пустил ({1}); если у кластера есть администратор - заполни ClusterAdmin и ClusterAdminPassFile" -f $cluster.HostName, $_.Exception.Message))
        }
    }
    $link.Clusters = $clusters.ToArray()
    $link.Errors = $errors.ToArray()
    return $link
}

function Get-TestBaseSessions {
    # Сеансы тестовой базы по данным агента сервера: имя базы сравнивается целиком.
    # Возвращает объекты: Text - для человека, User - имя пользователя 1С, IsDesigner - конфигуратор, IsError - не получилось прочитать.
    param($Link)
    $list = New-Object System.Collections.Generic.List[object]
    try {
        $target = Resolve-ClusterBase $Link $script:Base $adminUser $adminPassword
        foreach ($session in @($Link.Agent.GetInfoBaseSessions($target.Cluster, $target.ShortBase))) {
            $userName = ''
            try { $userName = [string]$session.userName } catch { $userName = '' }
            $list.Add([pscustomobject]@{ Text = (Format-ClusterSession $session); User = $userName; IsDesigner = ([string]$session.AppID -eq 'Designer'); IsError = $false })
        }
    }
    catch { $list.Add([pscustomobject]@{ Text = $_.Exception.Message; User = ''; IsDesigner = $false; IsError = $true }) }
    return $list.ToArray()
}

function Test-AutoTerminateTempSessions {
    param([object[]]$Sessions, [string[]]$Patterns)
    if ($null -eq $Sessions -or $Sessions.Count -eq 0 -or $null -eq $Patterns -or $Patterns.Count -eq 0) { return $false }
    foreach ($entry in $Sessions) {
        if ($null -eq $entry -or $entry.IsError -or $entry.IsDesigner) { return $false }
        $userName = ''
        if ($entry.PSObject.Properties['User']) { $userName = ([string]$entry.User).Trim() }
        if ([string]::IsNullOrEmpty($userName)) { return $false }
        $matched = $false
        foreach ($pattern in $Patterns) {
            if ($userName -ilike $pattern) { $matched = $true; break }
        }
        if (-not $matched) { return $false }
    }
    return $true
}

function Get-TestBaseInfoBase {
    param($Link)
    return (Get-CurrentClusterBase $Link $script:Base $adminUser $adminPassword)
}

function Read-TestBaseInfoBase {
    param($Target)
    return (Read-ClusterBaseAgain $Target $script:Base)
}

function Set-TestBaseSessionLock {
    # Блокировка начала сеансов тестовой базы на время прогона, с кодом разрешения входа.
    # Срок - SessionLockHours: если скрипт оборвут, блокировка кончится сама.
    # Чужую блокировку (стояла до гейта) не трогаем.
    param($Target, [string]$Code, [int]$Hours)
    $infoBase = Read-TestBaseInfoBase $Target
    if ([bool]$infoBase.SessionsDenied) {
        $existing = [string]$infoBase.PermissionCode
        if ($existing -cne $Code) {
            return ("блокировка сеансов уже стоит, не моя, код разрешения у неё другой: впиши его в UnlockCode, иначе гейт в базу не войдёт")
        }
        return 'блокировка сеансов уже стоит, не моя: не трогаю и в конце не снимаю'
    }
    $until = (Get-Date).AddHours($Hours)
    # С запасом назад: часы сервера 1С и этой машины могут расходиться на минуты.
    $message = "Идёт проверка расширений, база заблокирована до {0}" -f $until.ToString('HH:mm')
    Set-GateSessionLock $script:TestLockState $Target ((Get-Date).AddMinutes(-30)) $until $Code $message { param($t) Read-TestBaseInfoBase $t }
    Write-RunLog ("Блокировка начала сеансов {0} поставлена до {1}" -f $script:Base, $until.ToString('yyyy-MM-dd HH:mm'))
    return ("поставил блокировку начала сеансов до {0} (код разрешения из UnlockCode); сниму в конце прогона" -f $until.ToString('HH:mm'))
}

function Clear-TestBaseLocks {
    $state = $script:TestLockState
    $releaseJobs = $script:JobsLockRelease -or $UiStopState.Stopping
    if ($null -eq $state -or (-not $state.Expected.Count -and -not ($state.JobsSet -and $releaseJobs))) { return }
    try {
        $target = Get-TestBaseInfoBase (Connect-TestBaseAgent)
        $released = Restore-GateLocks $state $target $releaseJobs { param($t) Read-TestBaseInfoBase $t }
        if ($released) {
            $text = "Снял у {0}: {1}." -f $script:Base, $released
            Write-Host $text
            Write-RunLog $text
        }
    }
    catch {
        $text = "Снятие блокировок {0} не подтверждено: {1}. Проверь свойства базы в консоли кластера." -f $script:Base, $_.Exception.Message
        Write-Host $text -ForegroundColor Yellow
        Write-RunLog $text
    }
}

function Stop-TestBaseSessions {
    # Завершает сеансы тестовой базы через агент сервера 1С - так же, как кнопка «Завершить работу
    # пользователей» в БСП. Только сеансы базы $script:Base: имя сравнивается целиком.
    # Конфигураторы не трогаются: в них могут быть несохранённые правки. С -Designers наоборот: завершаются
    # только конфигураторы (ответ «закрыть отсюда» перед началом прогона).
    # Возвращает строки для человека.
    param($Link = $null, [switch]$Designers)
    $lines = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrEmpty($script:FileBase)) {
        $lines.Add('база файловая: завершать сеансы через агент сервера нечем')
        return $lines.ToArray()
    }
    if ($null -eq $Link) { $Link = Connect-TestBaseAgent }
    $target = Resolve-ClusterBase $Link $script:Base $adminUser $adminPassword
    $killed = 0
    foreach ($session in @($Link.Agent.GetInfoBaseSessions($target.Cluster, $target.ShortBase))) {
        $description = Format-ClusterSession $session
        $isDesigner = ([string]$session.AppID -eq 'Designer')
        if ($Designers -and -not $isDesigner) { continue }
        if ($isDesigner -and -not $Designers) {
            $lines.Add(("{0} - конфигуратор, не трогаю: закрой его сам" -f $description))
            continue
        }
        try {
            Test-UiStop
            $Link.Agent.TerminateSession($target.Cluster, $session)
            $killed++
            $lines.Add(("{0} - завершён" -f $description))
        }
        catch {
            $lines.Add(("{0} - не завершился: {1}" -f $description, $_.Exception.Message))
        }
    }
    if ($killed -eq 0 -and $lines.Count -eq 0) {
        if ($Designers) { $lines.Add(("конфигураторов базы {0} не нашёл" -f $script:Base)) }
        else { $lines.Add(("сеансов базы {0} не нашёл" -f $script:Base)) }
    }
    foreach ($line in $lines) { Write-RunLog ('Завершение сеансов: ' + $line) }
    return $lines.ToArray()
}

function Get-BlockingSessions {
    # Кто сейчас сидит в базе: короткий вход канарейкой, она пишет чужие сеансы и активные фоновые задания
    # (строки session= и job=). Возвращает строки для человека; файл - в папке прогона.
    param([string]$FileName)
    $lines = New-Object System.Collections.Generic.List[string]
    $epf = Resolve-RootPath ([string](Get-Setting $cfg 'CanaryEpf' 'tools\Канарейка.epf'))
    if (-not (Test-Path -LiteralPath $epf) -or -not (Test-Path -LiteralPath $v8c)) {
        $lines.Add('кто мешает, узнать не получилось: нет обработки канарейки или тонкого клиента')
        return $lines.ToArray()
    }
    $outFile = Join-Path $RunDir $FileName
    $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
        '/DisableStartupDialogs', '/DisableStartupMessages', '/Execute', ('"{0}"' -f $epf),
        ('/C"canary;out={0};wait=1"' -f $outFile))
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f ([regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')))
    Write-Host ("  ...  Смотрю, кто сидит в базе: вход в {0}" -f (Get-Date -Format 'HH:mm:ss')) -ForegroundColor DarkGray
    $timeoutSec = [int](Get-Setting $cfg 'CanaryTimeoutSec' 300)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title 'Получить список сеансов'
    $null = $process.Handle
    while ($watch.Elapsed.TotalSeconds -lt $timeoutSec -and -not (Test-Path -LiteralPath $outFile) -and -not $process.HasExited) {
        Write-UiProgress -Title 'Смотрю, кто сидит в базе' -Elapsed $watch.Elapsed.TotalSeconds
        Start-Sleep -Milliseconds 250
    }
    Complete-UiProgress
    if (-not (Test-Path -LiteralPath $outFile)) {
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
        $lines.Add(("кто мешает, узнать не получилось: вход в базу за {0} с не удался" -f [int]$watch.Elapsed.TotalSeconds))
        return $lines.ToArray()
    }
    if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }

    $content = @(Get-Content -LiteralPath $outFile -Encoding UTF8)
    $sessions = @($content | Where-Object { $_ -like 'session=*' })
    $jobs = @($content | Where-Object { $_ -like 'job=*' })
    $sessionError = @($content | Where-Object { $_ -like 'sessionserror=*' })
    if ($sessionError.Count -gt 0) {
        $lines.Add(('список сеансов недоступен: ' + $sessionError[0].Substring(14)))
        return $lines.ToArray()
    }
    if ($sessions.Count -eq 0 -and $jobs.Count -eq 0) {
        if (@($content | Where-Object { $_ -like 'canary=*' -and $_ -lt 'canary=20261117' }).Count -gt 0) {
            $lines.Add('обработка канарейки старая и сеансов не пишет: положи в tools сборку 20261117 или новее')
        }
        else {
            $lines.Add('сейчас в базе чужих сеансов и активных фоновых заданий нет: мешавший сеанс уже закрылся')
        }
        return $lines.ToArray()
    }
    foreach ($row in $sessions) {
        $parts = @($row.Substring(8).Split('|') + @('', '', '', '', '', ''))
        $text = "сеанс {0}: {1}, с {2}" -f $parts[0], (Get-SessionAppName $parts[1]), $parts[2]
        if ($parts[3]) { $text += (", пользователь {0}" -f $parts[3]) }
        if ($parts[4]) { $text += (", компьютер {0}" -f $parts[4]) }
        if ($parts[5]) {
            $job = @($parts[5].Split('/') + @('', '', '', ''))
            $text += (", задание «{0}»" -f $job[0])
            if ($job[3]) { $text += (" (регламентное {0})" -f $job[3]) }
        }
        $lines.Add($text)
    }
    foreach ($row in $jobs) {
        $job = @($row.Substring(4).Split('/') + @('', '', '', ''))
        $text = "фоновое задание «{0}», метод {1}, с {2}" -f $job[0], $job[1], $job[2]
        if ($job[3]) { $text += (", регламентное {0}" -f $job[3]) }
        $lines.Add($text)
    }
    return $lines.ToArray()
}

# Один конфигуратор собирает следующий файл, пока тонкий клиент работает с текущей карточкой.
function Get-ProcessingDirectory {
    param($Processing)
    $name = $Processing.Name
    if ($Processing.TargetRef) { $name += '~' + $Processing.TargetRef }
    return (Join-Path $processingsDir $name)
}

function Get-ProcessingBuildCachePath {
    # Безопасный кэш собранных внешних обработок/отчётов в tools\cache\epf-<hash16><.epf|.erf>.
    # Ключ зависит от побайтового SHA-256 всех файлов исходников, пути платформы 1С, а для cfg:-обработок —
    # дополнительно от контекста базы и загружаемых в этом прогоне расширений.
    param($Processing, [bool]$UseEmptyIb)
    if (-not $cacheProcessingBuilds -or -not $Processing.Xml -or -not (Test-Path -LiteralPath $Processing.Xml -PathType Leaf)) { return '' }
    try {
        $srcHash = Get-ToolSourceHash $Processing.Xml
        if (-not $srcHash) { return '' }
        $parts = New-Object System.Collections.Generic.List[string]
        $parts.Add('epf-v1')
        $parts.Add([string]$v8)
        $parts.Add($srcHash)
        if ($UseEmptyIb) {
            $parts.Add('nocfg')
        }
        else {
            $parts.Add('cfg')
            $parts.Add([string]$baseKey)
            foreach ($baseMeta in @((Join-Path $baselineDir 'selfcheck.last.txt'), (Join-Path (Join-Path $baselineDir 'dump') 'dump-hash.txt'))) {
                if (Test-Path -LiteralPath $baseMeta -PathType Leaf) {
                    $fi = Get-Item -LiteralPath $baseMeta
                    $parts.Add(('{0}:{1}:{2}' -f $fi.Name, $fi.Length, $fi.LastWriteTimeUtc.Ticks))
                }
            }
            foreach ($ki in @($kitItems)) {
                $kName = [string](Get-UiField $ki 'Name' '')
                $kPath = [string](Get-UiField $ki 'Path' '')
                if (-not $kName) { continue }
                if ($kPath -and (Test-Path -LiteralPath $kPath -PathType Leaf)) {
                    $kFi = Get-Item -LiteralPath $kPath
                    $parts.Add(('ext:{0}:{1}:{2}' -f $kName, $kFi.Length, $kFi.LastWriteTimeUtc.Ticks))
                }
                elseif ($kPath -and (Test-Path -LiteralPath $kPath -PathType Container)) {
                    $kXml = Join-Path $kPath 'Configuration.xml'
                    $kHash = if (Test-Path -LiteralPath $kXml -PathType Leaf) { Get-ToolSourceHash $kXml } else { '' }
                    $parts.Add(('extdir:{0}:{1}' -f $kName, $kHash))
                }
                else {
                    $parts.Add('ext:' + $kName)
                }
            }
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $keyBytes = [System.Text.Encoding]::UTF8.GetBytes(($parts.ToArray() -join '|'))
            $keyHex = [System.BitConverter]::ToString($sha.ComputeHash($keyBytes)).Replace('-', '').ToLowerInvariant()
        }
        finally { $sha.Dispose() }
        $ext = [System.IO.Path]::GetExtension([string]$Processing.FileName)
        if (-not $ext) { $ext = '.epf' }
        return (Join-Path (Resolve-RootPath 'tools\cache') ('epf-' + $keyHex.Substring(0, 16) + $ext.ToLowerInvariant()))
    }
    catch { return '' }
}

function Save-ProcessingBuildCache {
    param([string]$SourceFile, [string]$CachePath)
    if (-not $CachePath -or -not $SourceFile -or -not (Test-Path -LiteralPath $SourceFile -PathType Leaf)) { return }
    try {
        $cacheDir = Split-Path -Parent $CachePath
        if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null }
        $tmp = $CachePath + '.tmp.' + $PID
        [System.IO.File]::Copy($SourceFile, $tmp, $true)
        Move-Item -LiteralPath $tmp -Destination $CachePath -Force
        # Ограничиваем объём кэша 120 последними собранными обработками.
        $cachedFiles = @(Get-ChildItem -LiteralPath $cacheDir -Filter 'epf-*' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
        if ($cachedFiles.Count -gt 120) {
            foreach ($old in @($cachedFiles | Select-Object -Skip 120)) {
                Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch { }
}

function Get-ProcessingBuildArgs {
    param($Processing)
    $dir = Get-ProcessingDirectory $Processing
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $file = Join-Path $dir $Processing.FileName
    $useEmpty = ($fastEpfBuild -and -not (Test-EpfXmlNeedsConfigMetadata -Xml $Processing.Xml))
    $cachePath = Get-ProcessingBuildCachePath -Processing $Processing -UseEmptyIb $useEmpty
    return @{
        Command    = @('/LoadExternalDataProcessorOrReportFromFiles', ('"{0}"' -f $Processing.Xml), ('"{0}"' -f $file))
        LogName    = ("build_{0}.log" -f (Split-Path -Leaf $dir))
        TimeoutSec = $timeoutLoadSec
        Title      = ("Собрать {0} из файлов" -f $Processing.Name)
        UseEmptyIb = $useEmpty
        XmlPath    = $Processing.Xml
        OutputFile = $file
        CachePath  = $cachePath
    }
}

function Stop-ProcessingBuild {
    $build = $script:ProcessingBuild
    if ($null -ne $build -and -not $build.Process.HasExited) {
        try { $build.Process.Kill() } catch [System.InvalidOperationException] { }
        $build.Process.WaitForExit()
    }
}

# ** Хлебников С.Ю. 20261202 Фоновый снимок temp для обновления рабочей (deploy.ps1 -SnapshotTemp).
# Запускается после самопроверки перед модульными тестами, чтобы не превышать лимит 3 одновременных сеансов
# на комьюнити-лицензии разработчика (1 YAxUnit + 1 COM + максимум 1 фоновый конфигуратор).
function Start-CheckedStateSnapshot {
    if ($null -ne $script:CheckedStateTask) { return }
    if (-not [string](Get-Setting $cfg 'ProdBase' '') -or -not (Test-Path -LiteralPath (Join-Path $Root 'deploy.ps1'))) { return }
    $checkedFile = Join-Path $RunDir 'checked-state.json'
    $snapshotLog = Join-Path $RunDir 'checked-state.log'
    $snapshotArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f (Join-Path $Root 'deploy.ps1')), '-SnapshotTemp', ('"{0}"' -f $checkedFile))
    if ($script:RunTelemetry) { $snapshotArgs += @('-ParentOperationId', [IO.Path]::GetFileName($script:RunTelemetry.Dir)) }
    if ($Config) { $snapshotArgs += @('-Config', ('"{0}"' -f $Config)) }
    try {
        Test-UiStop
        $snapshotProcess = Start-Process -FilePath 'powershell.exe' -ArgumentList ($snapshotArgs -join ' ') -NoNewWindow -PassThru -RedirectStandardOutput $snapshotLog -RedirectStandardError ($snapshotLog + '.err')
        Register-UiProcess $snapshotProcess
        $script:CheckedStateTask = [pscustomobject]@{
            Process     = $snapshotProcess
            CheckedFile = $checkedFile
            Deadline    = (Get-Date).AddSeconds([int](Get-Setting $cfg 'ComTimeoutSec' 300) * 4 + 60)
        }
    }
    catch {
        if ([string]$_.Exception.Message -eq 'остановлено из интерфейса ci.exe') { throw }
        $script:CheckedStateTask = [pscustomobject]@{ Process = $null; CheckedFile = $checkedFile; Deadline = (Get-Date); StartError = [string]$_.Exception.Message }
    }
}

function Stop-CheckedStateSnapshot {
    if ($null -eq $script:CheckedStateTask) { return }
    $proc = $script:CheckedStateTask.Process
    if ($null -ne $proc) {
        if (-not $proc.HasExited) { try { $proc.Kill() } catch { } }
        try { $null = $UiStopState.Children.Remove($proc); $proc.Dispose() } catch { }
    }
    $script:CheckedStateTask = $null
}

function Complete-CheckedStateSnapshot {
    $script:CheckedState = $null
    if (-not [string](Get-Setting $cfg 'ProdBase' '') -or -not (Test-Path -LiteralPath (Join-Path $Root 'deploy.ps1'))) { return }
    if ($null -eq $script:CheckedStateTask) {
        Write-Host 'Снимок temp для обновления рабочей (хеш-суммы расширений и обработок, только чтение)...' -ForegroundColor DarkGray
        Start-CheckedStateSnapshot
    }
    $task = $script:CheckedStateTask
    if ($null -eq $task) { return }
    try {
        if ($null -ne $task.PSObject.Properties['StartError'] -and $task.StartError) { throw $task.StartError }
        $snapshotProcess = $task.Process
        if (-not $snapshotProcess.HasExited) {
            Write-Host 'Снимок temp для обновления рабочей (дожидаюсь фонового снимка)...' -ForegroundColor DarkGray
        }
        while (-not $snapshotProcess.WaitForExit(250)) {
            Test-UiStop
            if ((Get-Date) -gt $task.Deadline) { try { $snapshotProcess.Kill() } catch { }; throw 'не уложился в срок' }
        }
        if (-not (Test-Path -LiteralPath $task.CheckedFile)) { throw ('файла снимка нет (код {0}), см. checked-state.log' -f $snapshotProcess.ExitCode) }
        $script:CheckedState = [System.IO.File]::ReadAllText($task.CheckedFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
    }
    catch {
        if ([string]$_.Exception.Message -eq 'остановлено из интерфейса ci.exe') { throw }
        $script:CheckedState = [pscustomobject]@{ ok = $false; error = [string]$_.Exception.Message }
    }
    finally {
        Stop-CheckedStateSnapshot
    }
    if ([bool](Get-UiField $script:CheckedState 'ok' $false)) { Write-RunLog 'Снимок temp для обновления рабочей снят' }
    else { Write-RunLog ('Снимок temp для обновления рабочей не снят: ' + [string](Get-UiField $script:CheckedState 'error' '')) }
}
# ** Хлебников С.Ю. 20261202 конец

function Test-EmptyIbBuildNeedsFallback {
    # ** Хлебников С.Ю. 20261202 Повтор в основной базе, если локальная пустая ИБ не создала файл,
    # оказалась недоступна или не хватило метаданных конфигурации.
    param([int]$ExitCode, [bool]$TimedOut, [string[]]$Lines, [string]$OutputFile)
    if ($TimedOut) { return $false }
    if ($ExitCode -eq 0) {
        return ([bool]$OutputFile -and -not (Test-Path -LiteralPath $OutputFile))
    }
    $text = (@($Lines) -join ' ')
    if ([string]::IsNullOrWhiteSpace($text)) { return $true }
    return ($text -match 'метадан|конфигурац|Тип не определен|Неизвестный тип|информационн\w+ баз|1Cv8\.1CD|Каталог базы|не обнаружен|Не удалось загрузить|Ошибка при загрузке|cfg:')
}

function Invoke-FastEpfBuild {
    param(
        [string]$XmlPath,
        [string]$OutFile,
        [string]$LogName,
        [int]$TimeoutSec,
        [string]$Title,
        [switch]$AllowEmptyIb
    )
    $useMeta = [bool](Get-Variable -Name 'useIbcmdMetaIb' -Scope Script -ErrorAction SilentlyContinue | ForEach-Object { $_.Value })
    $v8Path = [string](Get-Variable -Name 'v8' -Scope Script -ErrorAction SilentlyContinue | ForEach-Object { $_.Value })
    if (-not $v8Path) { $v8Path = [string](Get-Variable -Name 'v8' -ErrorAction SilentlyContinue | ForEach-Object { $_.Value }) }
    $ibcmdPath = [string](Get-Variable -Name 'ibcmdExe' -Scope Script -ErrorAction SilentlyContinue | ForEach-Object { $_.Value })
    if ($useMeta -and $v8Path -and $XmlPath -and (Get-Command Invoke-IbcmdImportEpf -ErrorAction SilentlyContinue)) {
        $ibLog = Join-Path $RunDir ('ibcmd_' + $LogName)
        if ($AllowEmptyIb) {
            $ibEmpty = Invoke-IbcmdImportEpf -RootDir $script:Root -V8Exe $v8Path -IbcmdExe $ibcmdPath -XmlPath $XmlPath -OutFile $OutFile -LogPath $ibLog -TimeoutSec $TimeoutSec -UseEmptyIb
            if ($ibEmpty.Ok -and (Test-Path -LiteralPath $OutFile -PathType Leaf)) {
                Write-RunLog ("{0}: собрано через ibcmd (empty-ib, {1} с)" -f $Title, $ibEmpty.Seconds)
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = $ibEmpty.Seconds; Log = $ibEmpty.Log; Lines = $ibEmpty.Lines }
            }
            if ($ibEmpty.Reason -eq 'no-ibcmd') {
                if (-not $script:IbcmdMissingLogged) {
                    $script:IbcmdMissingLogged = $true
                    Write-RunLog 'ibcmd.exe не найден (искал в 1c-ibcmd\bin, рядом с 1cv8.exe и в каталогах 1cv8) — сборка обработок идёт через Конфигуратор; для ускорения положите портативный bin в ci\1c-ibcmd\bin или установите компонент «Сервер 1С:Предприятия 8» без сервиса'
                }
            }
            elseif ($ibEmpty.Reason) {
                Write-RunLog ("{0}: ibcmd (empty-ib) не смог собрать ({1}), переключаюсь на Конфигуратор" -f $Title, $ibEmpty.Reason)
            }
        }
        else {
            $ib = Invoke-IbcmdImportEpf -RootDir $script:Root -V8Exe $v8Path -IbcmdExe $ibcmdPath -XmlPath $XmlPath -OutFile $OutFile -LogPath $ibLog -TimeoutSec $TimeoutSec
            if ($ib.Ok -and (Test-Path -LiteralPath $OutFile -PathType Leaf)) {
                Write-RunLog ("{0}: собрано через ibcmd (meta-ib, {1} с)" -f $Title, $ib.Seconds)
                return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = $ib.Seconds; Log = $ib.Log; Lines = $ib.Lines }
            }
            if ($ib.NeedsSync) { $script:MetaIbNeedsSync = $true }
            if ($ib.Reason -eq 'no-ibcmd') {
                if (-not $script:IbcmdMissingLogged) {
                    $script:IbcmdMissingLogged = $true
                    Write-RunLog 'ibcmd.exe не найден (искал в 1c-ibcmd\bin, рядом с 1cv8.exe и в каталогах 1cv8) — сборка обработок идёт через Конфигуратор; для ускорения положите портативный bin в ci\1c-ibcmd\bin или установите компонент «Сервер 1С:Предприятия 8» без сервиса'
                }
            }
            elseif ($ib.Reason) {
                Write-RunLog ("{0}: ibcmd не смог собрать ({1}), переключаюсь на Конфигуратор" -f $Title, $ib.Reason)
            }
        }
    }
    return $null
}

function Complete-ProcessingBuild {
    param([hashtable]$BuildArgs)
    $build = $script:ProcessingBuild
    $outFile = [string](Get-Setting $BuildArgs 'OutputFile' '')
    $cachePath = [string](Get-Setting $BuildArgs 'CachePath' '')
    $xmlPath = [string](Get-Setting $BuildArgs 'XmlPath' '')
    if ($null -eq $build) {
        if ($cachePath -and $outFile -and (Test-Path -LiteralPath $cachePath -PathType Leaf)) {
            [System.IO.File]::Copy($cachePath, $outFile, $true)
            try { (Get-Item -LiteralPath $cachePath).LastWriteTimeUtc = [DateTime]::UtcNow } catch { }
            Write-RunLog ("{0}: взята из кэша {1}" -f $BuildArgs.Title, $cachePath)
            return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = 0; Log = ''; Lines = @() }
        }
        $useEmpty = [bool](Get-Setting $BuildArgs 'UseEmptyIb' $false)
        $designerArgs = @{ Command = $BuildArgs.Command; LogName = $BuildArgs.LogName; TimeoutSec = $BuildArgs.TimeoutSec; Title = $BuildArgs.Title }
        $built = $null
        if ($xmlPath -and $outFile) {
            $built = Invoke-FastEpfBuild -XmlPath $xmlPath -OutFile $outFile -LogName $BuildArgs.LogName -TimeoutSec $BuildArgs.TimeoutSec -Title $BuildArgs.Title -AllowEmptyIb:$useEmpty
        }
        if ($null -eq $built -and $useEmpty) {
            $fast = Invoke-EmptyIbDesigner @designerArgs
            if ($null -ne $fast) {
                if (-not (Test-EmptyIbBuildNeedsFallback -ExitCode $fast.ExitCode -TimedOut $fast.TimedOut -Lines $fast.Lines -OutputFile $outFile)) {
                    $built = $fast
                }
                else {
                    Write-RunLog ("{0}: сборка в локальной базе не удалась, повторяю через основную базу" -f $BuildArgs.Title)
                }
            }
        }
        if ($null -eq $built) { $built = Invoke-Designer @designerArgs }
        if ($built.ExitCode -eq 0 -and -not $built.TimedOut -and $outFile -and (Test-Path -LiteralPath $outFile -PathType Leaf)) {
            Save-ProcessingBuildCache -SourceFile $outFile -CachePath $cachePath
        }
        return $built
    }
    $wait = [System.Diagnostics.Stopwatch]::StartNew()
    $finished = Wait-UiProcess -Process $build.Process -Watch $build.Watch -TimeoutSec $build.TimeoutSec -Title $build.Title -Expected $build.Expected
    if (-not $finished) { $build.TimedOut = $true; Stop-ProcessingBuild }
    $build.Process.WaitForExit()
    $seconds = [Math]::Max(0.0, ($build.Process.ExitTime.ToUniversalTime() - $build.StartedUtc).TotalSeconds)
    $timedOut = $build.TimedOut -or ($seconds -gt $build.TimeoutSec)
    $wait.Stop()
    $code = $build.Process.ExitCode
    $usedEmptyIb = [bool](Get-UiField $build 'UsedEmptyIb' $false)
    $null = $UiStopState.Children.Remove($build.Process)
    $build.Process.Dispose()
    $script:ProcessingBuild = $null
    Write-RunLog ("  Фоновая сборка {0}: секунд={1} ждали={2} код={3} таймаут={4}" -f $build.Title, [int]$seconds, [int]$wait.Elapsed.TotalSeconds, $code, $timedOut)
    $lines = @(Read-V8Log $build.Log)
    if ($usedEmptyIb -and (Test-EmptyIbBuildNeedsFallback -ExitCode $code -TimedOut $timedOut -Lines $lines -OutputFile $outFile)) {
        $why = (@($lines | Where-Object { $_ -and $_.Trim() }) | Select-Object -First 2) -join ' | '
        if (-not $why) { $why = 'лог пуст' }
        Write-RunLog ("{0}: фоновая сборка в локальной базе не удалась (код {1}: {2}), отключаю empty-ib и повторяю через основную базу" -f $build.Title, $code, $why)
        $script:EmptyBuildIbUnavailable = $true
        $fallback = Invoke-Designer -Command $BuildArgs.Command -LogName $BuildArgs.LogName -TimeoutSec $BuildArgs.TimeoutSec -Title $BuildArgs.Title
        if ($fallback.ExitCode -eq 0 -and -not $fallback.TimedOut -and $outFile -and (Test-Path -LiteralPath $outFile -PathType Leaf)) {
            Save-ProcessingBuildCache -SourceFile $outFile -CachePath $cachePath
        }
        return $fallback
    }
    if (-not $timedOut -and $code -ne 0 -and (Test-DesignerBusy $lines)) {
        Write-RunLog ("{0}: конфигуратор был занят, повтор после записи карточки" -f $build.Title)
        $retried = Invoke-Designer -Command $BuildArgs.Command -LogName $BuildArgs.LogName -TimeoutSec $BuildArgs.TimeoutSec -Title $BuildArgs.Title
        if ($retried.ExitCode -eq 0 -and -not $retried.TimedOut -and $outFile -and (Test-Path -LiteralPath $outFile -PathType Leaf)) {
            Save-ProcessingBuildCache -SourceFile $outFile -CachePath $cachePath
        }
        return $retried
    }
    $status = 'FAIL'
    if ($timedOut) { $status = 'TIMEOUT' } elseif ($code -eq 0) { $status = 'OK' }
    Add-StatFact -Title $build.Title -Seconds $seconds -Status $status
    if ($code -eq 0 -and -not $timedOut -and $outFile -and (Test-Path -LiteralPath $outFile -PathType Leaf)) {
        Save-ProcessingBuildCache -SourceFile $outFile -CachePath $cachePath
    }
    return [pscustomobject]@{ ExitCode = $code; TimedOut = $timedOut; Seconds = [int]$seconds; Log = $build.Log; Lines = $lines }
}

function Invoke-ProcessingSession {
    # Один сеанс «Выполнить после обновления» в режиме regepf или unregepf.
    # regepf - записать обработку в справочник «Дополнительные отчёты и обработки»: новую добавить,
    #   а если элемент с тем же именем объекта уже есть - обновить; прежняя версия ложится в old.b64.
    #   Файл обработки передаётся в base64: File - сам .epf/.erf, TextFile - файл, уже готовый в base64 (откат из old.b64).
    # unregepf - снять обработку, которую добавил гейт: по имени объекта и ссылке элемента вместе.
    # State: result - итог записан; exited - клиент закрылся без итога; nostart - обработка не открылась;
    # timeout - итога нет дольше ProcessingTimeoutSec.
    param([string]$Mode, [string]$OutDir, [string]$File = '', [string]$TextFile = '', [string]$Name, [string]$Ref = '', [string]$Title, [string]$ExpectedTargetHash = '', [string]$ExpectedSha256 = '')

    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $launch = New-Object System.Collections.Generic.List[string]
    $launch.Add($Mode)
    $launch.Add(("out={0}" -f $OutDir))
    $launch.Add(("name={0}" -f $Name))
    if ($Mode -eq 'regepf') {
        if ([bool](Get-Setting $cfg 'ProcessingAllForms' $false) -and -not $TextFile) { $launch.Add('allforms=1') }
        $newB64 = Join-Path $OutDir 'new.b64'
        if ($TextFile) { Copy-Item -LiteralPath $TextFile -Destination $newB64 -Force }
        else {
            $bytes = [IO.File]::ReadAllBytes($File)
            if ($ExpectedSha256) {
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
                if ($actual -ne $ExpectedSha256) { throw ("Изменился файл перед регистрацией: {0}" -f $Name) }
            }
            [IO.File]::WriteAllText($newB64, [Convert]::ToBase64String($bytes), [Text.Encoding]::ASCII)
        }
        # ** Хлебников С.Ю. 20261124 Старый исполнитель не увидит file= и не сможет пропустить условие записи.
        if ($ExpectedTargetHash) { $launch.Add(("casfile={0}||{1}" -f $ExpectedTargetHash, $newB64)) }
        else { $launch.Add(("file={0}" -f $newB64)) }
    }
    if ($Mode -eq 'unregepf' -and $ExpectedTargetHash) { $launch.Add(("casref={0}|{1}" -f $ExpectedTargetHash, $Ref)) }
    elseif ($Ref) { $launch.Add(("ref={0}" -f $Ref)) }

    $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
        '/DisableStartupDialogs',
        '/DisableStartupMessages',
        '/Execute', ('"{0}"' -f $selfCheckEpf),
        ('/C"{0}"' -f ($launch.ToArray() -join ';'))
    )
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f ([regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')))

    $resultFile = Join-Path $OutDir 'result.txt'
    $startedFile = Join-Path $OutDir 'started.txt'
    $oldFile = Join-Path $OutDir 'old.b64'
    $timeoutSec = [int](Get-Setting $cfg 'ProcessingTimeoutSec' 600)
    $expected = Get-ExpectedStepSeconds $Title

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title $Title
    $null = $process.Handle
    $state = ''
    while ($true) {
        $build = $script:ProcessingBuild
        if ($null -ne $build -and -not $build.Process.HasExited -and $build.Watch.Elapsed.TotalSeconds -ge $build.TimeoutSec) {
            $build.TimedOut = $true
            Stop-ProcessingBuild
        }
        if (Test-Path -LiteralPath $resultFile) { $state = 'result'; break }
        if ($process.HasExited) {
            Wait-UiDelay -Seconds 2
            if (Test-Path -LiteralPath $resultFile) { $state = 'result' } else { $state = 'exited' }
            break
        }
        $started = Test-Path -LiteralPath $startedFile
        if (-not $started -and $watch.Elapsed.TotalSeconds -ge $selfCheckStartTimeoutSec) { $state = 'nostart'; break }
        if ($watch.Elapsed.TotalSeconds -ge $timeoutSec) { $state = 'timeout'; break }
        $detail = 'клиент запускается'
        if (Test-Path -LiteralPath $oldFile) { $detail = 'прежняя версия сохранена, записываю новую и проверяю формы' }
        elseif ($started) { $detail = 'обработка открылась, работает со справочником' }
        Write-UiProgress -Title $Title -Elapsed $watch.Elapsed.TotalSeconds -Expected $expected -Detail $detail
        Start-Sleep -Milliseconds 250
    }
    Complete-UiProgress

    $windows = @()
    if ($state -eq 'result') {
        # Итог записан; клиент закрывается сам, файл дописан, когда процесс вышел.
        if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
    }
    elseif (-not $process.HasExited) {
        $windows = @(Save-ProcessWindows -ProcessId $process.Id -FilePrefix (Join-Path $OutDir 'client'))
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
    }

    $values = @{}
    $formErrors = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $resultFile) {
        foreach ($line in @([System.IO.File]::ReadAllLines($resultFile, [System.Text.Encoding]::UTF8))) {
            $clean = ([string]$line).TrimStart([char]0xFEFF)
            $position = $clean.IndexOf('=')
            if ($position -le 0) { continue }
            $key = $clean.Substring(0, $position).Trim()
            $value = $clean.Substring($position + 1)
            if ($key -eq 'formerror') { $formErrors.Add($value); continue }
            if (-not $values.ContainsKey($key)) { $values[$key] = $value }
        }
    }
    $started = [string](Get-Setting (Read-KeyValueFile $startedFile) 'started' '')
    $status = [string](Get-Setting $values 'status' '')
    $statStatus = 'FAIL'
    if ($status -eq 'done') { $statStatus = 'OK' }
    Add-StatFact -Title $Title -Seconds $watch.Elapsed.TotalSeconds -Status $statStatus

    $savedOld = ''
    if (Test-Path -LiteralPath $oldFile) { $savedOld = $oldFile }
    return [pscustomobject]@{
        State = $state; Status = $status; Message = [string](Get-Setting $values 'message' ''); Values = $values
        FormErrors = $formErrors.ToArray(); Seconds = [int]$watch.Elapsed.TotalSeconds; ResultFile = $resultFile
        OldB64 = $savedOld; Started = $started; Windows = $windows; ExitCode = $(if ($process.HasExited) { $process.ExitCode } else { '' })
    }
}

function Read-ProcessingResultFromDir {
    # ** Хлебников С.Ю. 20261202 Разбор result.txt и old.b64 одного элемента пакетной записи regepfbatch.
    param([string]$OutDir, [string]$FallbackState, [int]$Seconds, [string]$Started, [object[]]$Windows, $ExitCode)
    $resultFile = Join-Path $OutDir 'result.txt'
    $oldFile = Join-Path $OutDir 'old.b64'
    $values = @{}
    $formErrors = New-Object System.Collections.Generic.List[string]
    $state = $FallbackState
    if (Test-Path -LiteralPath $resultFile) {
        $state = 'result'
        foreach ($line in @([System.IO.File]::ReadAllLines($resultFile, [System.Text.Encoding]::UTF8))) {
            $clean = ([string]$line).TrimStart([char]0xFEFF)
            $position = $clean.IndexOf('=')
            if ($position -le 0) { continue }
            $key = $clean.Substring(0, $position).Trim()
            $value = $clean.Substring($position + 1)
            if ($key -eq 'formerror') { $formErrors.Add($value); continue }
            if (-not $values.ContainsKey($key)) { $values[$key] = $value }
        }
    }
    $savedOld = ''
    if (Test-Path -LiteralPath $oldFile) { $savedOld = $oldFile }
    return [pscustomobject]@{
        State = $state; Status = [string](Get-Setting $values 'status' ''); Message = [string](Get-Setting $values 'message' ''); Values = $values
        FormErrors = $formErrors.ToArray(); Seconds = $Seconds; ResultFile = $resultFile
        OldB64 = $savedOld; Started = $Started; Windows = $Windows; ExitCode = $ExitCode
    }
}

function Invoke-ProcessingBatchSession {
    # ** Хлебников С.Ю. 20261202 Пакетная запись нескольких обработок за один запуск 1cv8c.exe (режим regepfbatch).
    param([object[]]$Items, [string]$BatchDir, [string]$Title)
    New-Item -ItemType Directory -Path $BatchDir -Force | Out-Null
    $manifestPath = Join-Path $BatchDir 'manifest.tsv'
    $manifestLines = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Items)) {
        New-Item -ItemType Directory -Path $entry.OutDir -Force | Out-Null
        $newB64 = Join-Path $entry.OutDir 'new.b64'
        $bytes = [IO.File]::ReadAllBytes($entry.File)
        if ($entry.ExpectedSha256) {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
            if ($actual -ne $entry.ExpectedSha256) { throw ("Изменился файл перед регистрацией: {0}" -f $entry.Name) }
        }
        [IO.File]::WriteAllText($newB64, [Convert]::ToBase64String($bytes), [Text.Encoding]::ASCII)
        $cols = @($entry.OutDir, $newB64, $entry.Name, [string]$entry.Ref, [string]$entry.ExpectedTargetHash, '')
        $manifestLines.Add(($cols -join "`t"))
    }
    [System.IO.File]::WriteAllLines($manifestPath, [string[]]$manifestLines.ToArray(), $Utf8Bom)

    $launch = New-Object System.Collections.Generic.List[string]
    $launch.Add('regepfbatch')
    $launch.Add(("out={0}" -f $BatchDir))
    $launch.Add(("manifest={0}" -f $manifestPath))
    if ([bool](Get-Setting $cfg 'ProcessingAllForms' $false)) { $launch.Add('allforms=1') }

    $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) + @(
        '/DisableStartupDialogs',
        '/DisableStartupMessages',
        '/Execute', ('"{0}"' -f $selfCheckEpf),
        ('/C"{0}"' -f ($launch.ToArray() -join ';'))
    )
    $argLine = $argList -join ' '
    Write-RunLog ("> 1cv8c.exe {0}" -f ([regex]::Replace([regex]::Replace($argLine, '/P"[^"]*"', '/P"***"'), '/UC"[^"]*"', '/UC"***"')))

    $doneFile = Join-Path $BatchDir 'done.txt'
    $startedFile = Join-Path $BatchDir 'started.txt'
    $timeoutSec = [int](Get-Setting $cfg 'ProcessingTimeoutSec' 600) * [Math]::Max(1, $Items.Count)
    $expected = Get-ExpectedStepSeconds -Name $Title -Size $Items.Count

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title $Title
    $null = $process.Handle
    $state = ''
    while ($true) {
        if (Test-Path -LiteralPath $doneFile) { $state = 'done'; break }
        if ($process.HasExited) {
            Wait-UiDelay -Seconds 2
            if (Test-Path -LiteralPath $doneFile) { $state = 'done' } else { $state = 'exited' }
            break
        }
        $started = Test-Path -LiteralPath $startedFile
        if (-not $started -and $watch.Elapsed.TotalSeconds -ge $selfCheckStartTimeoutSec) { $state = 'nostart'; break }
        if ($watch.Elapsed.TotalSeconds -ge $timeoutSec) { $state = 'timeout'; break }
        $doneCount = @($Items | Where-Object { Test-Path -LiteralPath (Join-Path $_.OutDir 'result.txt') }).Count
        $detail = 'клиент запускается'
        if ($started) { $detail = 'записано {0} из {1}' -f $doneCount, $Items.Count }
        Write-UiProgress -Title $Title -Elapsed $watch.Elapsed.TotalSeconds -Expected $expected -Detail $detail
        Start-Sleep -Milliseconds 250
    }
    Complete-UiProgress

    $windows = @()
    if ($state -eq 'done') {
        if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
    }
    elseif (-not $process.HasExited) {
        $windows = @(Save-ProcessWindows -ProcessId $process.Id -FilePrefix (Join-Path $BatchDir 'client'))
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
    }
    $startedVer = [string](Get-Setting (Read-KeyValueFile $startedFile) 'started' '')
    $exitCode = $(if ($process.HasExited) { $process.ExitCode } else { '' })
    $elapsedSec = [int]$watch.Elapsed.TotalSeconds
    $perItemSec = [int][Math]::Max(1, [Math]::Round($elapsedSec / [Math]::Max(1, $Items.Count)))
    $fallback = $state
    if ($fallback -eq 'done') { $fallback = 'exited' }
    $sessions = New-Object System.Collections.Generic.List[object]
    foreach ($entry in @($Items)) {
        $sessions.Add((Read-ProcessingResultFromDir -OutDir $entry.OutDir -FallbackState $fallback -Seconds $perItemSec -Started $startedVer -Windows $windows -ExitCode $exitCode))
    }
    $batchStat = 'FAIL'
    if ($state -eq 'done' -and (@($sessions | Where-Object { $_.Status -ne 'done' }).Count -eq 0)) { $batchStat = 'OK' }
    Add-StatFact -Title $Title -Seconds $watch.Elapsed.TotalSeconds -Status $batchStat -Size $Items.Count
    return $sessions.ToArray()
}
# ** Хлебников С.Ю. 20261202 конец

function Get-ProcessingFailure {
    # Почему сеанс regepf/unregepf не дал итога - одной строкой для шага.
    param($Session)
    switch ($Session.State) {
        'nostart' {
            return ("За {0} с обработка «Выполнить после обновления» не подтвердила запуск. Проверь вход в базу тем же пользователем и версию обработки (режимы regepf и unregepf - со сборки 20261117)." -f $Session.Seconds)
        }
        'exited' {
            if ($Session.Started) { return ("клиент закрылся без итога (код {0}); сборка обработки {1}: если она старше 20261117, режима regepf в ней нет" -f $Session.ExitCode, $Session.Started) }
            return ("Клиент закрылся без итога (код {0}), обработка не отметила запуск. Сверь журнал регистрации 1С за время входа и версию обработки." -f $Session.ExitCode)
        }
        'timeout' {
            return ("За {0} с итога нет. Перед повтором сверь версию карточки в справочнике дополнительных обработок и журнал регистрации 1С. Окна клиента: {1}" -f $Session.Seconds, (@($Session.Windows) -join '; '))
        }
    }
    return $Session.Message
}

#endregion

#region Комплект: что грузим

function Get-KitDirect {
    # Что лежит прямо в папке. Если в ней самой есть Configuration.xml, она и есть каталог выгрузки в файлы.
    # Иначе это её файлы .cfe и подпапки, в корне которых есть Configuration.xml.
    # Внешние обработки и отчёты: файлы .epf и .erf и каталоги их выгрузки в файлы (Kind epf и epfdir).
    param([string]$Dir)
    $found = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath (Join-Path $Dir 'Configuration.xml') -PathType Leaf) {
        $found.Add([pscustomobject]@{ Kind = 'files'; Path = $Dir })
        return $found.ToArray()
    }
    if ($null -ne (Get-ProcessorDumpInfo $Dir)) {
        $found.Add([pscustomobject]@{ Kind = 'epfdir'; Path = $Dir })
        return $found.ToArray()
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $Dir -File)) {
        $type = $file.Extension.ToLowerInvariant()
        if ($type -eq '.cfe') { $found.Add([pscustomobject]@{ Kind = 'cfe'; Path = $file.FullName }) }
        elseif ($type -eq '.epf' -or $type -eq '.erf') { $found.Add([pscustomobject]@{ Kind = 'epf'; Path = $file.FullName }) }
    }
    foreach ($sub in @(Get-ChildItem -LiteralPath $Dir -Directory)) {
        if (Test-Path -LiteralPath (Join-Path $sub.FullName 'Configuration.xml') -PathType Leaf) {
            $found.Add([pscustomobject]@{ Kind = 'files'; Path = $sub.FullName })
        }
        elseif ($null -ne (Get-ProcessorDumpInfo $sub.FullName)) {
            $found.Add([pscustomobject]@{ Kind = 'epfdir'; Path = $sub.FullName })
        }
    }
    return $found.ToArray()
}

function Find-KitContent {
    # То же, но если прямо в папке ничего нет, смотрит в подпапки: так находится выгрузка, которую
    # при упаковке завернули в лишнюю папку. Внутрь каталога выгрузки поиск не заходит.
    param([string]$Dir, [int]$Depth)
    $found = @(Get-KitDirect $Dir)
    if ($found.Count -gt 0 -or $Depth -le 0) { return $found }
    foreach ($sub in @(Get-ChildItem -LiteralPath $Dir -Directory)) {
        $found += @(Find-KitContent -Dir $sub.FullName -Depth ($Depth - 1))
    }
    return $found
}

function Expand-KitArchive {
    # Распаковывает архив комплекта в папку прогона (kit\<имя архива>) и возвращает путь к распакованному.
    param([string]$ZipPath)
    $target = Join-Path (Join-Path $RunDir 'kit') ([System.IO.Path]::GetFileNameWithoutExtension($ZipPath))
    if (Test-Path -LiteralPath $target) { throw "В комплекте два архива с одним именем: $([System.IO.Path]::GetFileName($ZipPath))" }
    Write-Host ("Распаковываю {0}" -f $ZipPath) -ForegroundColor DarkGray
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        # Проводник и 7-Zip пишут русские имена файлов в кодировке 866. Имена в UTF-8 в архиве помечены
        # и читаются правильно при любой кодировке, указанной здесь.
        [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $target, [System.Text.Encoding]::GetEncoding(866))
    }
    catch {
        throw ("Не распаковался архив {0}. Распакуй его руками и укажи в -Kit папку. Причина: {1}" -f $ZipPath, $_.Exception.Message)
    }
    Write-RunLog ("Архив комплекта {0} распакован в {1}" -f $ZipPath, $target)
    return $target
}

function Get-EntryInboxItem {
    param($Entry)
    if ($null -ne $Entry.PSObject.Properties['InboxItem']) { return [string]$Entry.InboxItem }
    return ''
}

function New-KitProcessing {
    # Запись комплекта о внешней обработке или отчёте. Name - имя без расширения файла, так обработка
    # называется в шагах. FileName - имя файла, с которым она ляжет в справочник: по расширению .erf
    # БСП понимает, что это отчёт. File - файл, который пойдёт в справочник; у выгрузки в файлы он
    # появляется после сборки.
    param($Entry)
    $path = [string]$Entry.Path
    $xml = ''
    if ($Entry.Kind -eq 'epf') {
        $file = Get-Item -LiteralPath $path
        $isReport = ($file.Extension.ToLowerInvariant() -eq '.erf')
        $name = $file.BaseName
        $fileName = $file.Name
        $source = $file.FullName
    }
    else {
        $info = Get-ProcessorDumpInfo $path
        if ($null -eq $info) { throw "В $path нет корневого .xml внешней обработки или отчёта." }
        $isReport = [bool]$info.IsReport
        $name = [string]$info.Name
        $xml = [string]$info.Xml
        $fileName = $name + '.epf'
        if ($isReport) { $fileName = $name + '.erf' }
        $source = ''
    }
    $what = 'внешняя обработка'
    if ($isReport) { $what = 'внешний отчёт' }
    # <путь>.gate.json (кладёт «Загрузить из git», раздел 5.26): в какой элемент справочника писать и какой sha256
    # должен быть у файла. Без него - как раньше: элемент с тем же именем объекта.
    $targetRef = ''
    $targetFolder = ''
    $expectSha = ''
    $expectedTargetHash = ''
    $sidecar = $path.TrimEnd('\') + '.gate.json'
    if (Test-Path -LiteralPath $sidecar) {
        try {
            $target = [System.IO.File]::ReadAllText($sidecar, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            if ($null -ne $target.PSObject.Properties['ref']) { $targetRef = [string]$target.ref }
            if ($null -ne $target.PSObject.Properties['folder']) { $targetFolder = [string]$target.folder }
            if ($null -ne $target.PSObject.Properties['expectedTargetHash']) {
                $expectedTargetHash = [string]$target.expectedTargetHash
                if (-not $targetRef -or $expectedTargetHash -notmatch '^(absent|[a-f0-9]{64})$' -or [string]$target.sha256 -notmatch '^[a-f0-9]{64}$' -or $Entry.Kind -ne 'epf') {
                    throw 'для переноса из базы нужны исходный файл, ссылка, SHA-256 источника и ожидаемое состояние цели'
                }
            }
            if ($null -ne $target.PSObject.Properties['sha256']) { $expectSha = ([string]$target.sha256).ToLowerInvariant() }
        }
        catch { throw ("{0} не разобрался: {1}" -f $sidecar, $_.Exception.Message) }
        if ($targetRef -and $targetRef -notmatch '^[0-9a-fA-F-]{36}$') { throw ("{0}: ref «{1}» - не уникальный идентификатор элемента" -f $sidecar, $targetRef) }
    }
    return [pscustomobject]@{
        Name = $name; Kind = [string]$Entry.Kind; Path = $path; Xml = $xml; FileName = $fileName; File = $source
        IsReport = $isReport; What = $what; Tried = $false; Touched = $false; Loaded = $false; IsNew = 'unknown'; Ref = ''; ObjectName = ''
        OldVersion = ''; NewVersion = ''; OldB64 = ''; OldFile = ''; InboxItem = (Get-EntryInboxItem $Entry)
        TargetRef = $targetRef; TargetFolder = $targetFolder; ExpectSha256 = $expectSha; ExpectedTargetHash = $expectedTargetHash; AppliedSha256 = ''; LoadedSha256 = ''; RegisteredCard = ''; Registration = ''
    }
}

$kitItems = @()
$kitProcessings = @()
if ($script:ResumeKitFound.Count -gt 0) {
    # Продолжение: комплект прежнего прогона (новое из inbox для тех же имён - вместо прежнего).
    $kitFound = @($script:ResumeKitFound)
    $Kit = 'продолжение {0}: {1}' -f $script:ResumeRun.PrevName, (@($script:ResumeRun.Plan.Sources | ForEach-Object { $_.Name }) -join ', ')
    Write-RunLog ("Комплект продолжения: {0}" -f $Kit)
}
elseif ($script:MenuItems.Count -gt 0) {
    # Комплект из отмеченных в меню обновлений inbox. Каждая запись помнит, откуда она: после прогона
    # обновление, которое осталось в базе, переносится из inbox в папку прогона.
    $Kit = (@($script:MenuItems | ForEach-Object { $_.Relative }) -join ', ')
    $kitFound = @()
    foreach ($menuItem in $script:MenuItems) {
        $found = @()
        if ($menuItem.Kind -eq 'zip') { $found = @(Find-KitContent -Dir (Expand-KitArchive $menuItem.Path) -Depth 2) }
        else { $found = @([pscustomobject]@{ Kind = $menuItem.Kind; Path = $menuItem.Path }) }
        foreach ($entry in $found) { $entry | Add-Member -NotePropertyName InboxItem -NotePropertyValue $menuItem.Path -Force }
        $kitFound += $found
    }
    Write-RunLog ("Комплект из меню: {0}" -f $Kit)
}
if (-not [string]::IsNullOrWhiteSpace($Kit)) {
    if ($script:MenuItems.Count -eq 0 -and $script:ResumeKitFound.Count -eq 0) {
    $kitPath = [IO.Path]::GetFullPath((Resolve-RootPath $Kit)) # ** Хлебников С.Ю. 20261124 Сохраняем путь, пока исходный файл существует.
    if (Test-DeliveryPath $kitPath) {
        throw ("{0} - поставка подрядчика («Входящие» или реестр поставок): в temp она идёт только через git - приёмкой поставок (меню «Приёмка поставок», deploy.ps1 -Delivery), а не прямой загрузкой." -f $kitPath)
    }
    $kitFound = @()
    if (Test-Path -LiteralPath (Join-Path $kitPath 'actions') -PathType Container) { $script:KitActionsDir = Join-Path $kitPath 'actions' }

    if (Test-Path -LiteralPath $kitPath -PathType Container) {
        $kitFound = @(Get-KitDirect $kitPath)
        $kitArchives = @(Get-ChildItem -LiteralPath $kitPath -Filter '*.zip' -File)
        if ($kitFound.Count -eq 0) {
            # Прямо в папке ничего нет: смотрим архивы в ней и подпапки.
            foreach ($archive in $kitArchives) {
                $kitFound += @(Find-KitContent -Dir (Expand-KitArchive $archive.FullName) -Depth 2)
            }
            foreach ($sub in @(Get-ChildItem -LiteralPath $kitPath -Directory)) {
                $kitFound += @(Find-KitContent -Dir $sub.FullName -Depth 1)
            }
        }
        elseif ($kitArchives.Count -gt 0) {
            $archiveNames = (@($kitArchives | ForEach-Object { $_.Name }) -join ', ')
            Write-Host ("Архивы в папке комплекта не разбираю ({0}): в ней уже лежат .cfe или каталог выгрузки." -f $archiveNames) -ForegroundColor DarkGray
        }
    }
    elseif (Test-Path -LiteralPath $kitPath -PathType Leaf) {
        $kitFileType = [System.IO.Path]::GetExtension($kitPath).ToLowerInvariant()
        if ($kitFileType -eq '.zip') {
            $kitFound = @(Find-KitContent -Dir (Expand-KitArchive $kitPath) -Depth 2)
        }
        elseif ($kitFileType -eq '.cfe') {
            $kitFound = @([pscustomobject]@{ Kind = 'cfe'; Path = $kitPath })
        }
        elseif ($kitFileType -eq '.epf' -or $kitFileType -eq '.erf') {
            $kitFound = @([pscustomobject]@{ Kind = 'epf'; Path = $kitPath })
        }
        else {
            throw "Комплект - это папка, архив .zip, файл .cfe или внешняя обработка .epf/.erf, а $kitPath - файл другого вида."
        }
    }
    else {
        throw "Нет такой папки или файла комплекта: $kitPath"
    }

    if ($kitFound.Count -eq 0) {
        throw "В комплекте $kitPath не нашёл ни файлов .cfe, ни каталога выгрузки в файлы (папки с Configuration.xml), ни внешних обработок (.epf, .erf, выгрузка обработки в файлы). Смотрел саму папку, архивы .zip в ней и подпапки."
    }
    # Комплект из inbox: после прогона он переносится в папку прогона, если остался в базе.
    $kitFull = [System.IO.Path]::GetFullPath($kitPath).TrimEnd('\')
    $inboxFull = [System.IO.Path]::GetFullPath($inboxDir).TrimEnd('\')
    if ($kitFull.StartsWith($inboxFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        foreach ($entry in $kitFound) { $entry | Add-Member -NotePropertyName InboxItem -NotePropertyValue $kitFull -Force }
    }
    }
    if ($kitFound.Count -eq 0) { throw 'В отмеченных обновлениях не нашёл ни файлов .cfe, ни каталога выгрузки в файлы, ни внешних обработок.' }

    foreach ($entry in $kitFound) {
        if ($entry.Kind -eq 'epf' -or $entry.Kind -eq 'epfdir') {
            # Внешняя обработка или отчёт: в базе это элемент справочника «Дополнительные отчёты и обработки».
            $processing = New-KitProcessing -Entry $entry
            if ($processing.Name -notin $excludedProcessings) { $kitProcessings += $processing }
            continue
        }
        if ($entry.Kind -eq 'cfe') {
            $file = Get-Item -LiteralPath $entry.Path
            # Принятый формат имени выгрузки: <база>_<расширение>_<дата>.cfe. Годится и просто <расширение>....cfe.
            if (@($excludedExtensions | Where-Object { $file.BaseName.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count) { continue }
            $matched = @($knownExtensions | Where-Object { $file.BaseName.IndexOf([string]$_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 } | Sort-Object { $_.Length } -Descending)
            if ($matched.Count -eq 0) {
                throw "Не понял, какое расширение лежит в файле $($file.Name). В имени файла должно быть имя расширения из списка Extensions в config.psd1, например erp_temp_Адаптация_20261115.cfe."
            }
            $extensionName = [string]$matched[0]
            $strangers = @($matched | Where-Object { $extensionName.IndexOf([string]$_, [System.StringComparison]::OrdinalIgnoreCase) -lt 0 })
            if ($strangers.Count -gt 0) {
                throw "В имени файла $($file.Name) встречаются имена двух расширений: $extensionName и $($strangers -join ', '). Переименуй файл."
            }
            $nameParts = Split-KitName -ItemName $file.BaseName -ExtensionName $extensionName
            $kitItems += [pscustomobject]@{ Name = $extensionName; Kind = 'cfe'; Path = $file.FullName; Version = ''; Source = $nameParts.Source; Label = $nameParts.Label; WasInBase = 'unknown'; Backup = ''; LoadTried = $false; Touched = $false; Loaded = $false; InboxItem = (Get-EntryInboxItem $entry) }
            continue
        }

        $dir = Get-Item -LiteralPath $entry.Path
        $configurationXml = Join-Path $dir.FullName 'Configuration.xml'
        $extensionName = ''
        $extensionVersion = ''
        try {
            # Через XPath, а не через точку: у узла XML есть собственное свойство Name, с ним легко перепутать.
            [xml]$document = Get-Content -LiteralPath $configurationXml -Raw -Encoding UTF8
            $propertiesPath = "/*[local-name()='MetaDataObject']/*[local-name()='Configuration']/*[local-name()='Properties']"
            $nameNode = $document.SelectSingleNode($propertiesPath + "/*[local-name()='Name']")
            $versionNode = $document.SelectSingleNode($propertiesPath + "/*[local-name()='Version']")
            if ($null -ne $nameNode) { $extensionName = [string]$nameNode.InnerText }
            if ($null -ne $versionNode) { $extensionVersion = [string]$versionNode.InnerText }
        }
        catch {
            throw "Не смог прочитать имя расширения из $configurationXml : $($_.Exception.Message)"
        }
        if ([string]::IsNullOrWhiteSpace($extensionName)) { throw "В $configurationXml пустое имя расширения." }
        if ($extensionName -in $excludedExtensions) { continue }
        $nameParts = Split-KitName -ItemName $dir.Name -ExtensionName $extensionName
        $kitItems += [pscustomobject]@{ Name = $extensionName; Kind = 'files'; Path = $dir.FullName; Version = $extensionVersion; Source = $nameParts.Source; Label = $nameParts.Label; WasInBase = 'unknown'; Backup = ''; LoadTried = $false; Touched = $false; Loaded = $false; InboxItem = (Get-EntryInboxItem $entry) }
    }

    $duplicates = @($kitItems | Group-Object -Property Name | Where-Object { $_.Count -gt 1 })
    if ($duplicates.Count -gt 0) {
        throw ("В комплекте расширение встречается дважды: {0}" -f (@($duplicates | ForEach-Object { $_.Name }) -join ', '))
    }
    # Одноимённые обработки в разные элементы справочника (ref из .gate.json) - можно; в один и тот же - нет.
    $duplicates = @($kitProcessings | Group-Object -Property { '{0}|{1}' -f $_.Name, $_.TargetRef } | Where-Object { $_.Count -gt 1 })
    if ($duplicates.Count -gt 0) {
        throw ("В комплекте внешняя обработка встречается дважды: {0}" -f (@($duplicates | ForEach-Object { ($_.Name -split '\|')[0] }) -join ', '))
    }

    # Порядок загрузки = порядок в списке Extensions (нижний слой первым); незнакомые расширения идут последними.
    $order = @{}
    $index = 0
    foreach ($name in $knownExtensions) { $order[$name] = $index; $index++ }
    $kitItems = @($kitItems | Sort-Object { if ($order.ContainsKey($_.Name)) { $order[$_.Name] } else { 1000 } })

    Write-RunLog ("Комплект: расширений {0}, обработок {1}" -f $kitItems.Count, $kitProcessings.Count)
    foreach ($item in $kitItems) {
        $origin = ''
        if ($item.Source) { $origin += (" из базы {0}" -f $item.Source) }
        if ($item.Label) { $origin += (" метка {0}" -f $item.Label) }
        if ($item.Version) { $origin += (" версия {0}" -f $item.Version) }
        Write-RunLog ("  {0}  [{1}]{2}  {3}" -f $item.Name, $item.Kind, $origin, $item.Path)
    }
    foreach ($proc in $kitProcessings) {
        Write-RunLog ("  {0}  [{1}, {2}]  {3}" -f $proc.Name, $proc.Kind, $proc.What, $proc.Path)
    }

    Write-UiSection 'КОМПЛЕКТ'
    if (($kitItems.Count + $kitProcessings.Count) -gt 1) {
        $parts = New-Object System.Collections.Generic.List[string]
        if ($kitItems.Count -gt 0) { $parts.Add(("расширений: {0}" -f $kitItems.Count)) }
        if ($kitProcessings.Count -gt 0) { $parts.Add(("внешних обработок: {0}" -f $kitProcessings.Count)) }
        Write-UiStyled -Text ('  ' + ($parts.ToArray() -join ', ')) -Color 'DarkGray'
    }
    $maxKitExt = 0
    foreach ($item in $kitItems) { if ($item.Name.Length -gt $maxKitExt) { $maxKitExt = $item.Name.Length } }
    foreach ($item in $kitItems) {
        $meta = New-Object System.Collections.Generic.List[string]
        if ($item.Version) { $meta.Add(("версия {0}" -f $item.Version)) }
        if ($item.Source) { $meta.Add(("из {0}" -f $item.Source)) }
        if ($item.Label) { $meta.Add([string]$item.Label) }
        $kindText = if ($item.Kind -eq 'files') { 'из файлов' } else { '.cfe' }
        $meta.Add($kindText)
        Write-UiStyled -Text ("  + {0} · {1}" -f $item.Name.PadRight($maxKitExt), ($meta.ToArray() -join ' · ')) -Color 'Green'
    }
    if ($kitProcessings.Count -gt 0) {
        $procLines = New-Object System.Collections.Generic.List[string]
        foreach ($proc in $kitProcessings) {
            $kindText = if ($proc.Kind -eq 'epfdir') { 'из файлов' } else { 'файл' }
            $procLines.Add(("{0} · {1} ({2})" -f $proc.Name, $proc.What, $kindText))
        }
        if ($kitProcessings.Count -le 5) {
            foreach ($pl in $procLines) { Write-UiStyled -Text ('  + ' + $pl) -Color 'Green' }
        }
        else {
            $firstTwo = @($kitProcessings | Select-Object -First 2 | ForEach-Object { $_.Name })
            $previewText = $firstTwo -join ', '
            $shownNames = $firstTwo.Count
            if ($previewText.Length -gt 36 -and $firstTwo.Count -gt 1) {
                $previewText = $firstTwo[0]
                $shownNames = 1
            }
            $restCount = $kitProcessings.Count - $shownNames
            $procSummary = "{0} и ещё {1}" -f $previewText, $restCount
            Write-UiFold -Title ("Внешние обработки ({0})" -f $kitProcessings.Count) -Summary $procSummary -Lines $procLines.ToArray() -Style 'accent' -ConsoleLimit 5
        }
    }
}
else {
    Write-UiStyled -Text 'Комплект не задан: проверяю базу как есть, ничего не загружаю.' -Color 'DarkGray'
}
# Отпечатки обновлений комплекта: по ним продолжение видит, что в inbox новое и загрузку надо повторить.
foreach ($item in $kitItems) { $item | Add-Member -NotePropertyName Hash -NotePropertyValue (Get-KitSourceHash $item.Path) -Force }
foreach ($proc in $kitProcessings) { $proc | Add-Member -NotePropertyName Hash -NotePropertyValue (Get-KitSourceHash $proc.Path) -Force }
if ($null -ne $script:ResumeRun) { Set-ResumeKitFields }
Save-RunState

#endregion

#region Служебные запуски для модульных тестов

# Меню «Тесты» (ключ -Tests): только тестовые расширения, без комплекта, подготовки базы, проверок и вердикта гейта.
if ($Tests) {
    if (-not $script:FileBase -and $Tests -ne 'Take') {
        # Цель в кластере запоминается с начала запуска. Не определилась - как и в прогоне: стоп только на двух
        # регистрациях одного имени, в остальном гейт в кластере ничего не трогает и идёт дальше.
        try { $null = Get-TestBaseInfoBase (Connect-TestBaseAgent) }
        catch { if ($_.Exception.Message -match '^Неоднозначная цель') { throw } }
    }
    if ($unitTestExtensions.Count -eq 0) { throw 'модульных тестов нет: в config.psd1 пустой UnitTestExtensions' }
    $serviceFailed = 0
    if ($Tests -eq 'Take') {
        foreach ($extension in $unitTestExtensions) {
            $dumpDir = Get-UtTempDir $extension
            $dump = Invoke-UtDump -Extension $extension -Dir $dumpDir -LogName ("ut_dump_{0}.log" -f $extension)
            if (-not $dump.Ok) {
                $serviceFailed++
                $why = $dump.Text
                if ($dump.Missing) { $why = 'в базе его нет' }
                Write-Host ("Тесты {0} из {1} не выгрузились: {2}" -f $extension, $baseKey, $why) -ForegroundColor Red
                continue
            }
            $zip = Invoke-UtTake -Extension $extension -DumpDir $dumpDir
            $taken = Get-UtCatalog -Dir (Join-Path $unitTestsDir $extension) -Extension $extension
            Write-Host ("Тесты {0} забраны из {1} в {2}: тестов {3}, замечаний к описаниям {4}." -f $extension, $baseKey, (Join-Path $unitTestsDir $extension), @($taken.Tests).Count, @($taken.Problems).Count) -ForegroundColor Green
            foreach ($problem in @($taken.Problems | Select-Object -First 10)) { Write-Host ('  ' + (Format-UtProblem $problem)) -ForegroundColor Yellow }
            Write-Host ("Архив для отправки в репозиторий площадки: {0}" -f $zip) -ForegroundColor Green
        }
    }
    else {
        Invoke-UtPrepare -Force ($Tests -eq 'Load')
        if ($Tests -eq 'Run') {
            $runStepName = 'Модульные тесты'
            if ($TestFilter) { $runStepName = 'Модульный тест {0}' -f $TestFilter }
            Invoke-UtStep -StepName $runStepName -Filter $TestFilter
        }
        $serviceFailed = @($script:Steps | Where-Object { $_.status -eq 'FAIL' }).Count
        if ($script:Steps.Count -eq 0) { Write-Host 'Загружать нечего: файлы тестов не менялись или их нет (подробности - run.log).' }
    }
    Write-Host ("Папка запуска: {0}" -f $RunDir)
    if ($serviceFailed -gt 0) { Complete-RunTelemetry 'failed' 1; exit 1 }
    Complete-RunTelemetry 'completed' 0
    exit 0
}

# ** Хлебников С.Ю. 20261120 Служебный запуск одной группы самопроверки (-SelfCheckGroup, раздел 5.25): замер группы
# одним или двумя исполнителями (-SelfCheckWorkers) на свободной тестовой базе. Без комплекта, подготовки базы,
# проверок и вердикта гейта; эталон и отпечаток самопроверки не меняются. Итог - group-run.txt в папке запуска,
# сравнить два запуска - selfcheck-compare.cmd <папка> <папка>.
if ($SelfCheckGroup) {
    if ($Kit -or $script:MenuItems.Count -gt 0) { throw 'С -SelfCheckGroup комплект не грузится: замер идёт на базе как есть.' }
    # Обработка самопроверки - из этой поставки, как перед прогоном.
    Update-GateTools
    if ($selfCheckOff -like 'нет обработки*' -and (Test-Path -LiteralPath $selfCheckEpf)) {
        $selfCheckOff = ''
        if (-not (Test-Path -LiteralPath $v8c)) { $selfCheckOff = "нет тонкого клиента $v8c" }
    }
    if ($selfCheckOff) { throw ('самопроверка не запустится: ' + $selfCheckOff) }
    $groupTitle = 'Самопроверка группы'
    Write-RunLog ("Служебный запуск: группа самопроверки «{0}», исполнителей {1}" -f $SelfCheckGroup, $selfCheckWorkerCount)
    $groupRun = Invoke-SelfCheck -Label 'group' -Known '' -Title $groupTitle -OnlyGroup $SelfCheckGroup -Workers $selfCheckWorkerCount
    $groupCount = @{}
    foreach ($kind in @('ОШИБКА', 'ВНИМАНИЕ', 'ПРОПУСК', 'ОК')) {
        $groupCount[$kind] = @($groupRun.Records | Where-Object { $_.StartsWith('[' + $kind + ']') }).Count
    }
    $groupSource = ''
    foreach ($part in @($groupRun.FingerprintParts)) { if ([string]$part -like 'selfchecksrc=*') { $groupSource = ([string]$part).Substring(13) } }
    $groupLines = New-Object System.Collections.Generic.List[string]
    foreach ($pair in @(
            @('group', $SelfCheckGroup), @('workers', $selfCheckWorkerCount), @('state', $groupRun.State), @('seconds', $groupRun.Seconds),
            @('records', @($groupRun.Records).Count), @('errors', $groupCount['ОШИБКА']), @('warnings', $groupCount['ВНИМАНИЕ']),
            @('skipped', $groupCount['ПРОПУСК']), @('ok', $groupCount['ОК']), @('sessions', $groupRun.Sessions), @('base', $baseKey),
            @('gate', $script:GateVersion), @('selfchecksrc', $groupSource), @('started', $runId))) {
        $groupLines.Add(('{0}={1}' -f $pair[0], $pair[1]))
    }
    foreach ($problem in @($groupRun.Problems)) { $groupLines.Add(('problem=' + $problem)) }
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'group-run.txt'), $groupLines.ToArray(), $Utf8Bom)
    $groupStatus = 'OK'
    if ($groupRun.State -ne 'done' -or @($groupRun.Problems).Count -gt 0) { $groupStatus = 'WARN' }
    if (@('nostart', 'refused', 'failed') -contains $groupRun.State) { $groupStatus = 'FAIL' }
    $groupDetail = 'исполнителей {0}, {1} с; записей {2}: ошибок {3}, внимание {4}, пропусков {5}; итог - group-run.txt' -f $selfCheckWorkerCount, $groupRun.Seconds, @($groupRun.Records).Count, $groupCount['ОШИБКА'], $groupCount['ВНИМАНИЕ'], $groupCount['ПРОПУСК']
    if (@($groupRun.Problems).Count -gt 0) { $groupDetail += ('. Неполный: ' + (@($groupRun.Problems) -join ' | ')) }
    if ($groupStatus -eq 'FAIL') { $groupDetail = Get-SelfCheckFailure $groupRun }
    Add-StepResult -Name ('Самопроверка группы «{0}»' -f $SelfCheckGroup) -Status $groupStatus -Detail $groupDetail -Log $groupRun.Journal -Seconds $groupRun.Seconds
    Write-Host ("Папка запуска: {0}" -f $RunDir)
    if ($groupStatus -eq 'FAIL') { Complete-RunTelemetry 'failed' 1; exit 1 }
    Complete-RunTelemetry $(if ($groupStatus -eq 'WARN') { 'warning' } else { 'completed' }) 0
    exit 0
}
# ** Хлебников С.Ю. 20261120 конец

#endregion

#region Шаги

# Размеры того, что грузится: от них зависит длительность загрузки и обновления (stats.ps1).
foreach ($item in $kitItems) { Set-StatSize -Ext $item.Name -Path $item.Path }
foreach ($proc in $kitProcessings) { Set-StatSize -Ext $proc.Name -Path $proc.Path }
if ($unitTestsDir) { foreach ($unitName in $unitTestExtensions) { Set-StatSize -Ext $unitName -Path (Join-Path $unitTestsDir $unitName) } }
Set-StatRun $runId

# Комплект только из внешних обработок: конфигурация базы не меняется. Проверки конфигуратором, канарейка
# и самопроверка смотрят конфигурацию и расширения - им здесь проверять нечего. Обработку проверяет сам
# режим regepf: после записи она подключается, как её подключает БСП, создаются объект и формы.
$processingOnly = ($kitItems.Count -eq 0 -and $kitProcessings.Count -gt 0)
$processingOnlyText = 'комплект только из внешних обработок: конфигурация и расширения не менялись, обработку проверила запись в справочник'
$processingUnitTests = [string[]]@()
if ($processingOnly -and $runUnitTests) { $processingUnitTests = Get-UtProcessingTargets -Processings $kitProcessings }
$runUnitTestsThisRun = ($runUnitTests -and (-not $processingOnly -or $processingUnitTests.Count -gt 0))

# ** Хлебников С.Ю. 20261202 Проверка конфигурации (все расширения или очередь CheckOnly) идёт параллельно с остальными
# шагами после загрузки: самопроверка и модульные тесты от неё не зависят. Итог берётся перед вердиктом.
$parallelCheckConfig = ([bool](Get-Setting $cfg 'ParallelCheckConfig' $true) -and [bool](Get-Setting $cfg 'RunCheckConfig' $true) -and -not [bool](Get-Setting $cfg 'RunCheckModules' $false))

# Неблокирующая подсказка на старте, если CheckOnly гоняется уже N прогонов без -FullCheckConfig.
Show-FullCheckReminder

# Действия после обновления (раздел 5.24): обработка с ними собирается сейчас, пока конфигуратор ничем не занят.
Initialize-GateActions -KitActionsDir $script:KitActionsDir
$canaryUsers = @(Get-GateCanaryProfiles $cfg)
$planCanary = @($canaryUsers | Where-Object { -not ($_.Mode -eq 'Missing' -and $_.Optional) })
$fusedCanaryUser = $null
if ($fuseCanaryWithActions -and -not $SkipCanary -and -not $processingOnly -and $script:GateActionsNeeded -and -not $script:GateActionsProblem -and $adminUser -and (Test-Path -LiteralPath $v8c)) {
    $match = @($planCanary | Where-Object { $_.Name -eq $adminUser -and $_.Mode -in @('Password', 'LocalCredential', 'Legacy') } | Select-Object -First 1)
    if ($match.Count -eq 1) { $fusedCanaryUser = $match[0] }
}
$skipCanaryTool = $processingOnly -or ($null -ne $fusedCanaryUser -and $planCanary.Count -eq 1 -and ($null -eq $script:ResumeRun -or -not $script:ResumeRun.Reused.ContainsKey('canary')))
# Обработки гейта собраны не из этой поставки (обновление из GitHub их не собирает) - собрать сейчас, до первого
# запуска самопроверки и канарейки. На комплекте из одних обработок или совмещённой канарейке Канарейка.epf не пересобирается.
Update-GateTools -SkipCanaryTool $skipCanaryTool
if ($selfCheckOff -like 'нет обработки*' -and (Test-Path -LiteralPath $selfCheckEpf)) {
    $selfCheckOff = ''
    if (-not (Test-Path -LiteralPath $v8c)) { $selfCheckOff = "нет тонкого клиента $v8c" }
}

# План прогона для ci.exe: шаги, которые пойдут, если ничего не упадёт.
$planSteps = New-Object System.Collections.Generic.List[string]
$planSteps.Add('Подготовка базы')
if ($null -ne $script:ResumeRun -and ($script:ResumeRun.Strict -or ($script:ResumeRun.Info -and $null -ne $script:ResumeRun.Plan.Target))) { $planSteps.Add('Проверка базы перед продолжением') }
if ($kitItems.Count -gt 0 -and -not $selfCheckOff) { $planSteps.Add('Самопроверка до загрузки') }
foreach ($item in $kitItems) { $planSteps.Add(("Сохранить текущее {0}" -f $item.Name)) }
foreach ($item in $kitItems) {
    $planSteps.Add(("Загрузить {0}" -f $item.Name))
    $planSteps.Add(("Обновить конфигурацию БД {0}" -f $item.Name))
}
foreach ($proc in $kitProcessings) {
    if ($proc.Kind -eq 'epfdir') { $planSteps.Add(("Собрать {0} из файлов" -f $proc.Name)) }
    $planSteps.Add(("Записать в справочник {0}" -f $proc.Name))
}
if ($runUnitTestsThisRun) {
    foreach ($unitName in $unitTestExtensions) { if (Test-UtSourceChanged $unitName) { $planSteps.Add(('Тесты: загрузить {0}' -f $unitName)) } }
}
if ($processingOnly) { $planSteps.Add('Проверки конфигуратором, канарейка, самопроверка') }
elseif (-not $SkipChecks) {
    $planKeys = @('all')
    if ($checkOnly.Count -gt 0) { $planKeys = @($checkOnly | ForEach-Object { [string]$_ }) }
    foreach ($planKey in $planKeys) {
        if ([bool](Get-Setting $cfg 'RunCheckModules' $false)) { $planSteps.Add(("Синтаксис-контроль ({0})" -f $planKey)) }
        if ([bool](Get-Setting $cfg 'RunCheckConfig' $true) -and -not $parallelCheckConfig) { $planSteps.Add(("Проверка конфигурации ({0})" -f $planKey)) }
    }
    if ([bool](Get-Setting $cfg 'RunCheckCanApply' $true) -and -not ($parallelCheckConfig -and $parallelCheckCanApply)) { $planSteps.Add('Проверка применимости') }
}
if ($processingOnly) { Write-RunLog 'План: комплект только из внешних обработок, канарейки нет' }
elseif ($SkipCanary -or $planCanary.Count -eq 0) { $planSteps.Add('Канареечный вход') }
else {
    foreach ($planUser in $planCanary) {
        $planSteps.Add(("Канареечный вход: {0}" -f $planUser.Label))
    }
}
if ($script:GateActionsNeeded) { $planSteps.Add('Действия после обновления') }
if ($processingOnly) { Write-RunLog 'План: комплект только из внешних обработок, самопроверки нет' }
if (-not $processingOnly -and $runExchangeRules) { $planSteps.Add('Правила обмена') }
if (-not $processingOnly -and ($runSelfCheck -or $SkipSelfCheck)) {
    if ($kitItems.Count -gt 0) { $planSteps.Add('Самопроверка после загрузки') } else { $planSteps.Add('Самопроверка') }
    # С модульными тестами карта покрытия - после них (#16).
    if ($runCoverage -and -not $SkipSelfCheck -and -not ($runUnitTests -and -not $processingOnly)) { $planSteps.Add('Карта покрытия') }
}
if ($runUnitTestsThisRun) { $planSteps.Add('Модульные тесты') }
if ($runUnitTests -and -not $processingOnly -and $runCoverage -and -not $SkipSelfCheck -and ($runSelfCheck -or $SkipSelfCheck)) { $planSteps.Add('Карта покрытия') }
# Параллельная проверка конфигурации кончается последней - перед вердиктом. Её итог может появиться и раньше
# (шагу понадобился конфигуратор - гейт её дождался): экрану она названа параллельной, чтобы ранний итог
# не закрывал шаги, которые ещё идут.
$planParallel = @()
if ($parallelCheckConfig -and -not $processingOnly -and -not $SkipChecks) {
    if ([bool](Get-Setting $cfg 'RunCheckCanApply' $true) -and $parallelCheckCanApply) {
        $planSteps.Add('Проверка применимости')
        $planParallel += 'Проверка применимости'
    }
    $parallelPlanKeys = @('all')
    if ($checkOnly.Count -gt 0) { $parallelPlanKeys = @($checkOnly | ForEach-Object { [string]$_ }) }
    foreach ($planKey in $parallelPlanKeys) {
        $planSteps.Add(("Проверка конфигурации ({0})" -f $planKey))
        $planParallel += ("Проверка конфигурации ({0})" -f $planKey)
    }
}
foreach ($planName in $planSteps) {
    $statPlanName = $planName
    if ($processingOnly -and $planName -eq 'Модульные тесты') { $statPlanName = 'Модульные тесты (выборка)' }
    $script:RunPlanExpected[$planName] = [double](Get-ExpectedStepSeconds $statPlanName)
}
Send-UiPlan -StepNames $planSteps.ToArray() -Parallel $planParallel

# 0. Подготовка базы. Блокировка регламентных заданий ставится всегда и остаётся: у копии рабочей базы
# рабочее расписание (закрытие месяца ночью, обмены), и фоновое задание срывает обновление БД.
# Потом проверка, есть ли в базе сеансы: обновлению БД нужен монопольный доступ.
$script:PrepLines = New-Object System.Collections.Generic.List[string]
function Add-PrepLine {
    param([string]$Text, [string]$Color = 'Gray')
    # Строки подготовки уходят в итог прогона и в GitHub: чувствительное закрывается здесь же.
    $Text = Get-MaskedLine $Text
    $script:PrepLines.Add($Text)
    Write-UiStyled -Text ('  • ' + $Text) -Color $Color
    Write-RunLog ('Подготовка базы: ' + $Text)
}

$script:TestLockState = New-GateLockState
try {
Write-UiSection 'ПОДГОТОВКА БАЗЫ'
if (-not [string]::IsNullOrEmpty($script:FileBase)) {
    Add-PrepLine 'база файловая: блокировки ставятся через кластер, здесь их нет; сеансы не проверяю'
}
else {
    Test-UiStop
    $prepLink = Connect-TestBaseAgent
    $prepTarget = $null
    try {
        $prepTarget = Get-TestBaseInfoBase $prepLink
        if (Set-GateJobsLock $script:TestLockState $prepTarget { param($t) Read-TestBaseInfoBase $t }) {
            if ($script:JobsLockRelease) { Add-PrepLine 'поставил блокировку регламентных заданий; в конце прогона сниму (-ReleaseJobsLock)' 'Green' }
            else { Add-PrepLine 'поставил блокировку регламентных заданий; она остаётся и после прогона' 'Green' }
        }
        else { Add-PrepLine 'блокировка регламентных заданий уже стоит' }
    }
    catch {
        # Одно имя базы на две регистрации - настройка противоречива, на этом прогон встаёт (#5).
        # Остальное (агент сервера не ответил, кластер или база не пустили, адрес кластера не сошёлся с Server) -
        # цели в кластере нет: гейт там ничего не трогает, прогон идёт без блокировок и списка сеансов.
        if ($_.Exception.Message -match '^Неоднозначная цель') { throw }
        $prepTarget = $null
        Add-PrepLine ("блокировку регламентных заданий поставить не смог: {0}. Поставь её в консоли кластера (erp_temp - Свойства) или задай AdminUser с паролем" -f $_.Exception.Message) 'Yellow'
    }

    $prepCanAsk = Test-UiCanAsk

    $prepSessions = @(Get-TestBaseSessions $prepLink)
    $prepErrors = @($prepSessions | Where-Object { $_.IsError })
    foreach ($entry in $prepErrors) { Add-PrepLine ('сеансы проверить не смог: ' + $entry.Text) 'Yellow' }

    # Открытый конфигуратор - первым делом: пока он открыт, пакетный конфигуратор гейта базу не получит.
    $prepDesigners = @($prepSessions | Where-Object { -not $_.IsError -and $_.IsDesigner })
    if ($prepDesigners.Count -gt 0) {
        Add-PrepLine ("открыт конфигуратор {0}: закрой его, чтобы продолжить" -f $script:Base) 'Yellow'
        foreach ($entry in $prepDesigners) { Add-PrepLine ('  ' + $entry.Text) 'Yellow' }
        $answer = ''
        if ($prepCanAsk) {
            # Пока ждём ответа, раз в 3 секунды смотрим сеансы: закрыл конфигуратор сам - гейт продолжает без ответа.
            $answer = Read-UiChoice -Header ("Открыт конфигуратор {0}. Закрой его сам - гейт увидит и продолжит, или:" -f $script:Base) `
                -Keys @('1', '2') -Labels @('Закрыть отсюда (сеанс прерывается, несохранённые правки в нём пропадут)', 'Отмена') -CancelKey '2' -Poll {
                $nowSessions = @(Get-TestBaseSessions $prepLink)
                # Список не прочитался - это не «закрыли», ждём дальше.
                if (@($nowSessions | Where-Object { $_.IsError }).Count -eq 0 -and @($nowSessions | Where-Object { $_.IsDesigner }).Count -eq 0) { return 'closed' }
                return ''
            }
        }
        if ($answer -eq 'closed') {
            Add-PrepLine 'конфигуратор закрыли, продолжаю' 'Green'
            Write-RunLog 'Конфигуратор закрыт вручную'
            $prepSessions = @(Get-TestBaseSessions $prepLink | Where-Object { -not $_.IsError })
        }
        elseif ($answer -eq '1') {
            foreach ($line in @(Stop-TestBaseSessions -Link $prepLink -Designers)) { Add-PrepLine $line }
            # Сеанс уходит не мгновенно: ждём до 30 секунд.
            $leftDesigners = @()
            for ($wait = 0; $wait -lt 10; $wait++) {
                Wait-UiDelay -Seconds 3
                $prepSessions = @(Get-TestBaseSessions $prepLink | Where-Object { -not $_.IsError })
                $leftDesigners = @($prepSessions | Where-Object { $_.IsDesigner })
                if ($leftDesigners.Count -eq 0) { break }
            }
            if ($leftDesigners.Count -gt 0) {
                foreach ($entry in $leftDesigners) { Add-PrepLine ('не закрылся: ' + $entry.Text) 'Red' }
                throw ("конфигуратор {0} за 30 секунд не закрылся. Закрой его сам или удали сеанс в консоли кластера и запусти заново" -f $script:Base)
            }
            Add-PrepLine 'конфигуратор закрыт' 'Green'
        }
        else {
            Write-RunLog 'Выход: открыт конфигуратор'
            if ($prepCanAsk) { throw ("открыт конфигуратор {0}, отмена по ответу" -f $script:Base) }
            throw ("открыт конфигуратор {0}, а спросить некого (запуск без консоли). Закрой его и запусти заново" -f $script:Base)
        }
    }

    $prepOthers = @($prepSessions | Where-Object { -not $_.IsError -and -not $_.IsDesigner })
    if ($prepErrors.Count -eq 0 -and $prepOthers.Count -eq 0) {
        Add-PrepLine ("в {0} других сеансов нет" -f $script:Base) 'Green'
    }
    elseif ($prepOthers.Count -gt 0 -and $processingOnly -and $script:GateActions.Count -eq 0) {
        # Одну регистрацию обработок можно выполнять при работающих пользователях.
        Add-PrepLine ("в {0} есть сеансы: {1}; комплекту из одних обработок они не мешают" -f $script:Base, $prepOthers.Count)
    }
    elseif ($prepOthers.Count -gt 0) {
        Add-PrepLine ("в {0} есть сеансы: {1}" -f $script:Base, $prepOthers.Count) 'Yellow'
        foreach ($entry in $prepOthers) { Add-PrepLine ('  ' + $entry.Text) 'Yellow' }

        $choice = $sessionPolicy
        if ($choice -eq 'Ask') {
            if ($prepErrors.Count -eq 0 -and (Test-AutoTerminateTempSessions -Sessions $prepOthers -Patterns $autoTerminateTempUsers)) {
                $matchedUsers = @($prepOthers | ForEach-Object { ([string]$_.User).Trim() } | Sort-Object -Unique)
                $choice = 'Terminate'
                Add-PrepLine ("в {0} только разрешённые для автозавершения сеансы ({1}): ставлю блокировку на {2} ч и завершаю их автоматически; блокировку сниму после обновления" -f $script:Base, ($matchedUsers -join ', '), $tempSessionLockHours) 'Cyan'
            }
            elseif ($prepCanAsk) {
                # Пока ждём ответа, раз в 3 секунды смотрим сеансы: ушли сами - блокировка и дальше без ответа.
                $script:PrepLastCount = $prepOthers.Count
                $sessionHeader = 'В {0} есть сеансы: {1}. Можно дождаться, пока закончатся сами, или:'
                $answer = Read-UiChoice -Header ($sessionHeader -f $script:Base, $prepOthers.Count) `
                    -Keys @('1', '2', '3') -CancelKey '2' -SessionLines @($prepOthers | ForEach-Object { $_.Text }) -Labels @(
                    'Продолжить так',
                    'Выйти',
                    ("Поставить блокировку начала сеансов на {0} ч, завершить сеансы и продолжить" -f $tempSessionLockHours)) -Poll {
                    $nowSessions = @(Get-TestBaseSessions $prepLink)
                    # Список не прочитался - это не «никого нет», ждём дальше. Конфигуратор тоже считается.
                    if (@($nowSessions | Where-Object { $_.IsError }).Count -gt 0) { return '' }
                    if ($nowSessions.Count -eq 0) { return 'empty' }
                    if (@($nowSessions | Where-Object { $_.IsDesigner }).Count -eq 0 -and (Test-AutoTerminateTempSessions -Sessions $nowSessions -Patterns $autoTerminateTempUsers)) { return 'auto' }
                    Update-UiSessionList -Lines @($nowSessions | ForEach-Object { $_.Text }) -Header ($sessionHeader -f $script:Base, $nowSessions.Count)
                    if ($nowSessions.Count -ne $script:PrepLastCount) {
                        $script:PrepLastCount = $nowSessions.Count
                        Write-Host ("  сеансов осталось: {0}" -f $nowSessions.Count) -ForegroundColor DarkGray
                    }
                    return ''
                }
                $choice = @{ '1' = 'Continue'; '2' = 'Exit'; '3' = 'Terminate'; 'empty' = 'Emptied'; 'auto' = 'AutoTerminate' }[$answer]
                if ($choice -eq 'AutoTerminate') {
                    Add-PrepLine ("посторонние сеансы {0} ушли, остались только разрешённые для автозавершения: ставлю блокировку на {1} ч и завершаю их автоматически" -f $script:Base, $tempSessionLockHours) 'Cyan'
                    $choice = 'Terminate'
                }
            }
            else {
                $choice = 'Continue'
                Add-PrepLine 'спросить некого, запуск без консоли: продолжаю так'
            }
        }
        else {
            Add-PrepLine ("ответ задан ключом -OnSessions или настройкой OnSessions: {0}" -f $choice)
        }

        if ($choice -eq 'Exit') {
            Write-RunLog 'Выход: в базе есть сеансы'
            throw ("в {0} есть сеансы, выход по ответу. Сеансы перечислены выше и в {1}" -f $script:Base, $script:RunLogPath)
        }
        if ($choice -eq 'Continue') {
            Add-PrepLine 'продолжаю с сеансами в базе: обновление БД может упереться в монопольную блокировку'
        }
        if ($choice -eq 'Emptied') {
            Add-PrepLine ("сеансы {0} закончились сами" -f $script:Base) 'Green'
            Write-RunLog 'Сеансы закончились, пока ждали ответа'
        }
        if ($choice -eq 'Terminate' -or $choice -eq 'Emptied') {
            $lockCode = $script:UnlockCode
            if ([string]::IsNullOrEmpty($lockCode)) {
                # Без кода гейт сам в заблокированную базу не войдёт. Код дальше используется во всех запусках.
                $lockCode = '123'
                $script:UnlockCode = $lockCode
                $designerBase = @('DESIGNER') + @(Get-ConnectionArgs -User $adminUser -Password $adminPassword) +
                    @('/DisableStartupDialogs', '/DisableStartupMessages')
                Add-PrepLine 'UnlockCode пустой: на этот прогон взят код разрешения входа по умолчанию; задай свой в Настройки, Базы, UnlockCode'
            }
            if ($null -eq $prepTarget) {
                Add-PrepLine 'блокировку начала сеансов поставить не смог (нет входа в свойства базы, см. выше): сеансы могут вернуться' 'Yellow'
            }
            else {
                try { Add-PrepLine (Set-TestBaseSessionLock -Target $prepTarget -Code $lockCode -Hours $tempSessionLockHours) 'Green' }
                catch { Add-PrepLine ("блокировку начала сеансов поставить не смог: {0}. Сеансы могут вернуться" -f $_.Exception.Message) 'Yellow' }
            }
            if ($choice -eq 'Terminate') {
                foreach ($line in @(Stop-TestBaseSessions -Link $prepLink)) { Add-PrepLine $line }
            }
            $leftSessions = @(Get-TestBaseSessions $prepLink | Where-Object { -not $_.IsError })
            if ($leftSessions.Count -eq 0) { Add-PrepLine ("в {0} сеансов больше нет" -f $script:Base) 'Green' }
            else {
                foreach ($entry in $leftSessions) { Add-PrepLine ('осталось: ' + $entry.Text) 'Yellow' }
            }
        }
    }
}

$proceed = $true
Write-UiSection 'ХОД ПРОГОНА'

# Копия эталона на начало прогона: по ней разбор прогона (report.ps1) считает, что исправлено,
# даже если эталон потом сдвинется. Эталон самопроверки копируется ещё раз перед сравнением «после».
$referenceCopyDir = Join-Path $RunDir 'reference'
if (Test-Path -LiteralPath $baselineDir) {
    $referenceFiles = @(Get-ChildItem -LiteralPath $baselineDir -Filter '*.norm.txt' -File)
    if ($referenceFiles.Count -gt 0) {
        New-Item -ItemType Directory -Path $referenceCopyDir -Force | Out-Null
        foreach ($file in $referenceFiles) { Copy-Item -LiteralPath $file.FullName -Destination $referenceCopyDir -Force }
    }
}
$script:StopRun = $false

# Замеры самопроверки до загрузки (старый код): идут в историю раньше замеров после, см. Invoke-MetricsStep.
$beforeMetrics = @{}
# Итоги выгрузки шага «Обмены» до загрузки: файл прогона или эталон (если «до» не снималась). Из него же -
# набор объектов для «после» (exch=): «до» и «после» сравниваются на одном наборе.
$exchangeBeforeFile = ''
$exchangeSetFile = ''

# Продолжение: та ли база, что после загрузки в прежнем прогоне (когда шаги после загрузки берутся готовыми).
if ($null -ne $script:ResumeRun) { Invoke-ResumeBaseCheck }

# 1. Самопроверка до загрузки: состояние, с которым будет сравниваться состояние после.
# Заодно из её сведений известно, какие расширения стояли в базе до загрузки.
# Если база не менялась после прошлой самопроверки гейта, заново она не выполняется: эталон уже есть.
$script:StepPhase = 'before'
if (Restore-Phase 'before') {
    # «До» - из первого прогона цепочки: итоги выгрузки обменов и замеры (если их ещё не записали в историю).
    $exchangeBeforeFile = Get-ResumeExchangeBefore
    $beforeMetrics = Get-ResumeBeforeMetrics
}
elseif ($kitItems.Count -gt 0 -and -not $selfCheckOff) {
    $stepName = 'Самопроверка до загрузки'
    $known = ''
    if (-not $FreshBefore -and (Test-Path -LiteralPath $selfCheckReferenceFile)) {
        $known = [string](Get-Setting (Read-KeyValueFile $selfCheckLastFile) 'fingerprint' '')
        if ($known -notmatch '^[0-9a-f]{64}$') { $known = '' }
    }
    $before = Invoke-SelfCheck -Label 'before' -Known $known -Title $stepName
    $errorsBefore = @($before.Records | Where-Object { $_.StartsWith('[ОШИБКА]') }).Count
    $minutes = [int][Math]::Ceiling($before.Seconds / 60)

    if ($before.State -eq 'same') {
        if (Test-Path -LiteralPath $selfCheckExchangeFile) { $exchangeBeforeFile = $selfCheckExchangeFile }
        $referenceInfo = Read-KeyValueFile $selfCheckReferenceInfoFile
        $detail = "не запускалась: расширения и параметры те же, что после прошлой самопроверки гейта. Сравнение будет с эталоном самопроверки от прогона {0}" -f (Get-Setting $referenceInfo 'run' 'неизвестно')
        Add-StepResult -Name $stepName -Status 'OK' -Detail $detail -Seconds $before.Seconds
    }
    elseif ($before.State -eq 'done' -or $before.State -eq 'incomplete') {
        # ** Хлебников С.Ю. 20261120 Почему «до» снималась полностью - до записи нового отпечатка: сравнивается с прошлым.
        $fullReason = Get-SelfCheckBeforeReason -Known $known -Fingerprint $before.Fingerprint -Parts $before.FingerprintParts
        Write-RunLog ('Самопроверка до загрузки выполнялась полностью: ' + $fullReason)
        # ** Хлебников С.Ю. 20261120 конец
        Save-SelfCheckReference -Records $before.Records -Label 'before' -Fingerprint $before.Fingerprint -Snapshots $before.Snapshots -Exchange $before.Exchange
        Save-SelfCheckLastState -Fingerprint $before.Fingerprint -Parts $before.FingerprintParts
        $beforeMetrics = $before.Metrics
        if ($before.Exchange.Count -gt 0) { $exchangeBeforeFile = Join-Path $RunDir 'selfcheck-before.exchange.txt' }
        $detail = "состояние до загрузки снято и стало эталоном самопроверки: записей {0}, из них ошибок {1}; {2} мин" -f $before.Records.Count, $errorsBefore, $minutes
        $detail += ('; снималось заново, потому что ' + $fullReason) # ** Хлебников С.Ю. 20261120
        if ($before.Problems.Count -gt 0) {
            $detail += ('. Прогон неполный: ' + ($before.Problems -join ' | '))
            $beforeDiag = New-StepTelemetryDiagnostic -Kind 'selfcheck' -Code 'incomplete' -Counts @{ records = $before.Records.Count; errorsTotal = $errorsBefore; problems = $before.Problems.Count }
            Add-StepResult -Name $stepName -Status 'WARN' -Detail $detail -Log $before.Journal -Seconds $before.Seconds -Diagnostic $beforeDiag
        }
        else {
            $beforeDiag = New-StepTelemetryDiagnostic -Kind 'selfcheck' -Code 'passed' -Counts @{ records = $before.Records.Count; errorsTotal = $errorsBefore }
            Add-StepResult -Name $stepName -Status 'OK' -Detail $detail -Log $before.Journal -Seconds $before.Seconds -Diagnostic $beforeDiag
        }
    }
    else {
        $detail = "{0}. Состояние до загрузки не снято" -f (Get-SelfCheckFailure $before)
        if (Test-Path -LiteralPath $selfCheckReferenceFile) { $detail += ': сравнение будет с прежним эталоном самопроверки' }
        else { $detail += ': сравнивать будет не с чем' }
        $beforeFailDiag = New-StepTelemetryDiagnostic -Kind 'selfcheck' -Code 'failed'
        Add-StepResult -Name $stepName -Status 'WARN' -Detail $detail -Log $before.Journal -Seconds $before.Seconds -Diagnostic $beforeFailDiag
    }
    if ($exchangeBeforeFile -and $exchangeBeforeFile -eq $selfCheckExchangeFile) { $script:RunState.exchangeBefore = 'baseline' }
    elseif ($exchangeBeforeFile) { $script:RunState.exchangeBefore = 'run' }
    Set-PhaseState 'before' 'done'
}
else { Set-PhaseState 'before' 'na' }

# 2. Сохраняем то, что стоит в базе сейчас, чтобы было куда откатиться.
$script:StepPhase = 'backup'
if (Restore-Phase 'backup') {
    # Прежние версии и копия эталона перед загрузкой - из первого прогона цепочки.
    if ($script:RunState.referenceSnapshotDir) { $referenceSnapshotDir = [string]$script:RunState.referenceSnapshotDir }
    Restore-ChainReferences
    foreach ($item in $kitItems) {
        if ($item.WasInBase -eq 'no' -or (Test-KitBackupFile $item.Backup)) { continue }
        Add-StepResult -Name ("Проверить копию {0}" -f $item.Name) -Status 'FAIL' -Detail 'в предыдущем прогоне нет пригодной копии для отката'
        $proceed = $false
    }
    if (-not $proceed) { Set-PhaseState 'backup' 'failed' }
}
elseif ($kitItems.Count -gt 0) {
    # Какие расширения были в базе до загрузки. Без самопроверки «до» это неизвестно; тогда про расширение
    # понятно только одно: если его удалось выгрузить, значит, оно было.
    $beforeInfoPath = Join-Path $RunDir 'selfcheck-before\try1\info.txt'
    if (-not (Test-Path -LiteralPath $beforeInfoPath)) { $beforeInfoPath = Join-Path $RunDir 'selfcheck-before\w1-try1\info.txt' }
    $extensionsBefore = Get-ExtensionNamesBefore $beforeInfoPath
    $script:KnownExtensionHashes = Get-ExtensionHashesFromInfo $beforeInfoPath
    if (Test-Path -LiteralPath $beforeInfoPath -PathType Leaf) {
        foreach ($infoLine in @(Get-Content -LiteralPath $beforeInfoPath -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($infoLine -match '^\s*config=(.+)$') {
                $rawCfgVer = $Matches[1].Trim()
                if ($rawCfgVer -match '(\S+)$') { $script:DetectedConfigVersion = $Matches[1].Trim() }
                break
            }
        }
    }

    New-Item -ItemType Directory -Path $referenceSnapshotDir -Force | Out-Null
    foreach ($file in @($selfCheckReferenceFile, $selfCheckReferenceInfoFile, $selfCheckLastFile, $selfCheckSnapshotsFile, $selfCheckExchangeFile, $coverageReferenceFile, $exchangeRulesStateFile, $exchangeRulesFindingsFile, $unitBaselineFile)) {
        if (Test-Path -LiteralPath $file) { Copy-Item -LiteralPath $file -Destination $referenceSnapshotDir -Force }
    }

    $beforeDir = Join-Path $RunDir 'before'
    New-Item -ItemType Directory -Path $beforeDir -Force | Out-Null
    foreach ($item in $kitItems) {
        $stepName = "Сохранить текущее {0}" -f $item.Name
        $listed = 'unknown'
        if ($null -ne $extensionsBefore) {
            if ($extensionsBefore.ContainsKey($item.Name)) { $listed = 'yes' } else { $listed = 'no' }
        }
        $backupFile = Join-Path $beforeDir ("{0}_{1}_{2}.cfe" -f $baseKey, $item.Name, (Get-Date -Format 'yyyyMMdd'))
        $result = Invoke-Designer -Command @('/DumpCfg', ('"{0}"' -f $backupFile), '-Extension', $item.Name) `
            -LogName ("backup_{0}.log" -f $item.Name) -TimeoutSec $timeoutLoadSec -Title $stepName
        $dumped = ($result.ExitCode -eq 0 -and -not $result.TimedOut -and (Test-KitBackupFile $backupFile))

        # Новым расширение считается, только когда сошлись оба признака: его нет в списке расширений
        # из самопроверки и конфигуратор сообщил, что расширение не найдено.
        $missingExtension = ($result.Lines -match 'расширени[ея].*не найден|не найден[оа]? расширение')
        if ($listed -eq 'no' -and $result.ExitCode -ne 0 -and -not $result.TimedOut -and $missingExtension -and -not (Test-DesignerBusy $result.Lines)) {
            $item.WasInBase = 'no'
            Add-StepResult -Name $stepName -Status 'OK' -Detail 'расширения в базе ещё нет, оно новое: сохранять нечего' -Log $result.Log -Seconds $result.Seconds
            continue
        }
        if ($listed -eq 'yes') { $item.WasInBase = 'yes' }
        if (-not $result.TimedOut -and $result.ExitCode -eq 0 -and -not $dumped) {
            Add-StepResult -Name $stepName -Status 'FAIL' -Detail 'конфигуратор вернул 0, но файл резервной копии отсутствует или пуст' -Log $result.Log -Seconds $result.Seconds
            $proceed = $false
            continue
        }
        if (-not (Add-SimpleStep -Name $stepName -Result $result -Blocking $true)) {
            $proceed = $false
            continue
        }
        $item.Backup = $backupFile
        $item.WasInBase = 'yes'
    }
    $script:RunState.referenceSnapshotDir = $referenceSnapshotDir
    if ($proceed) { Set-PhaseState 'backup' 'done' } else { Set-PhaseState 'backup' 'failed' }
}
else { Set-PhaseState 'backup' 'na' }

# 3. Загрузка и обновление конфигурации базы данных.
$script:UpdateBlockers = @()
$script:StepPhase = 'load'
# Загрузка взята готовой из прежнего прогона: комплект уже в базе, грузить нечего.
$loadReused = Restore-Phase 'load'
foreach ($item in $kitItems) {
    if ($loadReused) { break }
    if (-not $proceed) {
        Add-StepResult -Name ("Загрузить {0}" -f $item.Name) -Status 'SKIP' -Detail 'пропущено: предыдущий шаг не прошёл'
        continue
    }
    if ($item.Kind -eq 'cfe') {
        $command = @('/LoadCfg', ('"{0}"' -f $item.Path), '-Extension', $item.Name)
        $result = Invoke-Designer -Command $command -LogName ("load_{0}.log" -f $item.Name) -TimeoutSec $timeoutLoadSec -Title ("Загрузить {0}" -f $item.Name)
    }
    else {
        # ** Хлебников С.Ю. 20261202 Частичная загрузка XML через -listFile при совпадении baseline-дампа с базой.
        $knownHash = ''
        if ($script:KnownExtensionHashes.ContainsKey([string]$item.Name)) { $knownHash = [string]$script:KnownExtensionHashes[[string]$item.Name] }
        $dumpDir = Join-Path (Join-Path $baselineDir 'dump') ([string]$item.Name)
        $partial = Get-PartialLoadListFile -SourceDir $item.Path -DumpDir $dumpDir -KnownHash $knownHash -OutListPath (Join-Path $RunDir ("load_list_{0}.txt" -f $item.Name))
        $result = $null
        if ($null -ne $partial) {
            Write-RunLog ("Загрузка {0}: частичная ({1} ф.) через -listFile" -f $item.Name, $partial.Count)
            $partialCmd = @('/LoadConfigFromFiles', ('"{0}"' -f $item.Path), '-Extension', $item.Name, '-listFile', ('"{0}"' -f $partial.ListFile), '-updateConfigDumpInfo')
            $result = Invoke-Designer -Command $partialCmd -LogName ("load_{0}_partial.log" -f $item.Name) -TimeoutSec $timeoutLoadSec -Title ("Загрузить {0}" -f $item.Name)
            if ($result.ExitCode -ne 0 -and -not $result.TimedOut) {
                Write-RunLog ("Загрузка {0}: частичная не удалась (код {1}), повторяю полную" -f $item.Name, $result.ExitCode)
                $result = $null
            }
        }
        if ($null -eq $result) {
            $command = @('/LoadConfigFromFiles', ('"{0}"' -f $item.Path), '-Extension', $item.Name)
            $result = Invoke-Designer -Command $command -LogName ("load_{0}.log" -f $item.Name) -TimeoutSec $timeoutLoadSec -Title ("Загрузить {0}" -f $item.Name)
        }
    }
    $item.LoadTried = $true
    # С этого места расширение в базе уже не прежнее: при откате его надо возвращать.
    if ($result.ExitCode -eq 0 -or $result.TimedOut) {
        $item.Touched = $true
        if ($script:KnownExtensionHashes.ContainsKey([string]$item.Name)) { $script:KnownExtensionHashes.Remove([string]$item.Name) }
    }
    $proceed = Add-SimpleStep -Name ("Загрузить {0}" -f $item.Name) -Result $result -Blocking $true
    if (-not $proceed) { continue }

    $attempt = 0
    while ($true) {
        $attempt++
        $logName = "update_{0}.log" -f $item.Name
        if ($attempt -gt 1) { $logName = "update_{0}_{1}.log" -f $item.Name, $attempt }
        $result = Invoke-Designer -Command @('/UpdateDBCfg', '-Extension', $item.Name) `
            -LogName $logName -TimeoutSec $timeoutUpdateSec -Title ("Обновить конфигурацию БД {0}" -f $item.Name)
        $lockedOut = ($result.ExitCode -ne 0 -and -not $result.TimedOut -and (($result.Lines -join ' ').Contains('исключительной блокировки')))
        if (-not $lockedOut) { break }

        # Обновлению нужен монопольный доступ, а в базе кто-то есть. Выясняем кто и пишем, что с этим делать.
        $who = @(Get-BlockingSessions -FileName ("sessions_{0}_{1}.txt" -f $item.Name, $attempt))
        $hasJob = @($who | Where-Object { $_.Contains('фоновое задание') }).Count -gt 0
        Write-Host ("       Обновлению БД {0} мешают другие сеансы erp_temp:" -f $item.Name) -ForegroundColor Yellow
        foreach ($line in $who) { Write-Host ('         ' + $line) -ForegroundColor Yellow; Write-RunLog ('Мешает: ' + $line) }
        if ($hasJob) {
            Write-Host '       Фоновые задания - регламентные задания самой erp_temp (у копии рабочей базы рабочее расписание).' -ForegroundColor Yellow
            Write-Host '       Отменить: в erp_temp «Регламентные и фоновые задания» или удалить сеанс в консоли кластера.' -ForegroundColor Yellow
            Write-Host '       Чтобы не стартовали снова: в консоли кластера у erp_temp включить «Блокировка регламентных заданий».' -ForegroundColor Yellow
        }
        else {
            Write-Host '       Закрыть эти сеансы (или удалить их в консоли кластера) и повторить.' -ForegroundColor Yellow
        }
        $script:UpdateBlockers = $who

        if (-not (Test-UiCanAsk)) { break }
        $canTerminate = [string]::IsNullOrEmpty($script:FileBase)
        $lockKeys = @('1', '2')
        $lockLabels = @('Повторить обновление БД (сначала убери мешающие сеансы сам)', 'Не повторять, прогон дальше не идёт')
        if ($canTerminate) {
            $lockKeys += '3'
            $lockLabels += ("Завершить сеансы {0} (кроме конфигураторов) и сразу повторить" -f $script:Base)
        }
        $answer = Read-UiChoice -Header ("Обновлению БД {0} мешают другие сеансы {1}" -f $item.Name, $script:Base) -Keys $lockKeys -Labels $lockLabels -CancelKey '2'
        if ($answer -eq '3') {
            foreach ($line in @(Stop-TestBaseSessions)) { Write-Host ('         ' + $line) }
            continue
        }
        if ($answer -ne '1') { break }
    }
    $proceed = Add-SimpleStep -Name ("Обновить конфигурацию БД {0}" -f $item.Name) -Result $result -Blocking $true
    # Загружено - только когда и загрузка, и обновление БД прошли: по этому «Загрузить из git» решает, на main ли temp.
    $item.Loaded = $proceed
    if ($item.Loaded) { Save-RunState }
    if (-not $proceed -and $null -ne $script:UpdateBlockers -and @($script:UpdateBlockers).Count -gt 0) {
        $lastStep = $script:Steps[$script:Steps.Count - 1]
        $lastStep.detail = $lastStep.detail + '. Мешали: ' + (@($script:UpdateBlockers) -join '; ')
    }
}

# 3а. Внешние обработки и отчёты: запись в справочник «Дополнительные отчёты и обработки». Выгрузку в файлы
# сначала собирает конфигуратор. Запись делает «Выполнить после обновления» (режим regepf) через БСП, как
# загрузка из файла в форме элемента; прежняя версия перед записью ложится в epf\<имя>\old.b64 - это откат.
$processingsDir = Join-Path $RunDir 'epf'
$parallelBuild = [bool](Get-Setting $cfg 'ParallelProcessingBuild' $true)
$batchSessions = $null
$batchReadySha = @{}
$batchShaFailedIndex = -1
# ** Хлебников С.Ю. 20261202 Пакетная запись нескольких обработок за один сеанс тонкого клиента (regepfbatch).
if ($batchProcessingRegister -and -not $loadReused -and $proceed -and $kitProcessings.Count -ge 2 -and -not ($selfCheckOff -and -not (Test-Path -LiteralPath $selfCheckEpf)) -and (Test-Path -LiteralPath $v8c)) {
    $batchInput = New-Object System.Collections.Generic.List[object]
    $batchBuiltOk = $true
    for ($bi = 0; $bi -lt $kitProcessings.Count; $bi++) {
        $proc = $kitProcessings[$bi]
        $proc.Loaded = $false
        $procDir = Get-ProcessingDirectory $proc
        if ($proc.Kind -eq 'epfdir') {
            $buildArgs = Get-ProcessingBuildArgs $proc
            $builtFile = Join-Path $procDir $proc.FileName
            $result = Complete-ProcessingBuild $buildArgs
            if ($result.ExitCode -eq 0 -and -not $result.TimedOut -and -not (Test-Path -LiteralPath $builtFile)) {
                $buildMissingDiag = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'build_failed' -Counts @{ exitCode = $result.ExitCode }
                Add-StepResult -Name $buildArgs.Title -Status 'FAIL' -Detail ("Конфигуратор завершился с кодом 0, но не создал {0}. Проверь журнал сборки, XML выгрузки и доступ на запись в папку прогона." -f $proc.FileName) -Log $result.Log -Seconds $result.Seconds -Diagnostic $buildMissingDiag
                $proceed = $false; $batchBuiltOk = $false; break
            }
            $proceed = Add-SimpleStep -Name $buildArgs.Title -Result $result -Blocking $true
            if (-not $proceed) { $batchBuiltOk = $false; break }
            $proc.File = $builtFile
        }
        $actualSha = ''
        if ($proc.File -and (Test-Path -LiteralPath $proc.File)) {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { $actualSha = -join @($sha.ComputeHash([System.IO.File]::ReadAllBytes($proc.File)) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
        }
        $batchReadySha[$proc] = $actualSha
        if ($null -ne $proc.PSObject.Properties['ExpectSha256'] -and $proc.ExpectSha256 -and $actualSha -ne $proc.ExpectSha256) {
            $shaMismatchDiag = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'hash_mismatch'
            Add-StepResult -Name ("Записать в справочник {0}" -f $proc.Name) -Status 'FAIL' -Detail ("SHA-256 файла {0}, а в Git записан {1}. Регистрация остановлена до записи. Получи заново файл из проверяемого коммита и сверь его контрольную сумму." -f $actualSha, $proc.ExpectSha256) -Diagnostic $shaMismatchDiag
            $batchShaFailedIndex = $bi
            $proceed = $false; $batchBuiltOk = $false; break
        }
        $guard = $proc.ExpectedTargetHash
        if ($guard -and $proc.AppliedSha256) { $guard = $proc.AppliedSha256 }
        $batchInput.Add([pscustomobject]@{
            OutDir = (Join-Path $procDir 'register'); File = $proc.File; Name = $proc.FileName
            Ref = $proc.TargetRef; ExpectedTargetHash = $guard; ExpectedSha256 = $proc.ExpectSha256
        })
    }
    if ($batchBuiltOk -and $batchInput.Count -ge 2) {
        $batchSessions = Invoke-ProcessingBatchSession -Items $batchInput.ToArray() -BatchDir (Join-Path $processingsDir 'batch') -Title ("Записать обработки в справочник ({0} шт.)" -f $batchInput.Count)
    }
}
for ($procIndex = 0; $procIndex -lt $kitProcessings.Count; $procIndex++) {
    $proc = $kitProcessings[$procIndex]
    if ($loadReused) { break }
    if ($procIndex -eq $batchShaFailedIndex) { continue }
    # В продолжении прежний Loaded относится к предыдущей попытке записи этой карточки.
    $proc.Loaded = $false
    $registerName = "Записать в справочник {0}" -f $proc.Name
    $batchHasOutcome = ($null -ne $batchSessions -and ($batchSessions[$procIndex].State -eq 'result' -or [bool]$batchSessions[$procIndex].OldB64))
    if (-not $proceed -and -not $batchHasOutcome) {
        Add-StepResult -Name $registerName -Status 'SKIP' -Detail 'пропущено: предыдущий шаг не прошёл'
        continue
    }
    if ($selfCheckOff -and -not (Test-Path -LiteralPath $selfCheckEpf)) {
        Add-StepResult -Name $registerName -Status 'FAIL' -Detail ("Регистрация не началась: нет обработки {0}. Восстанови её из той же версии поставки гейта и повтори шаг." -f $selfCheckEpf)
        $proceed = $false
        continue
    }
    if (-not (Test-Path -LiteralPath $v8c)) {
        Add-StepResult -Name $registerName -Status 'FAIL' -Detail ("Регистрация не началась: нет тонкого клиента {0}. Проверь V8Bin и установку тонкого клиента." -f $v8c)
        $proceed = $false
        continue
    }
    $procDir = Get-ProcessingDirectory $proc
    $targetRef = $proc.TargetRef

    if ($null -ne $batchSessions) {
        $actualSha = [string]$batchReadySha[$proc]
        $proc.Tried = $true
        $session = $batchSessions[$procIndex]
    }
    else {
        if ($proc.Kind -eq 'epfdir') {
            $buildArgs = Get-ProcessingBuildArgs $proc
            $buildName = $buildArgs.Title
            $builtFile = Join-Path $procDir $proc.FileName
            $result = Complete-ProcessingBuild $buildArgs
            if ($result.ExitCode -eq 0 -and -not $result.TimedOut -and -not (Test-Path -LiteralPath $builtFile)) {
                $buildMissingDiag2 = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'build_failed' -Counts @{ exitCode = $result.ExitCode }
                Add-StepResult -Name $buildName -Status 'FAIL' -Detail ("Конфигуратор завершился с кодом 0, но не создал {0}. Проверь журнал сборки, XML выгрузки и доступ на запись в папку прогона." -f $proc.FileName) -Log $result.Log -Seconds $result.Seconds -Diagnostic $buildMissingDiag2
                $proceed = $false
                continue
            }
            $proceed = Add-SimpleStep -Name $buildName -Result $result -Blocking $true
            if (-not $proceed) { continue }
            $proc.File = $builtFile
        }

        # SHA-256 загружаемого файла считаем всегда: для binaries сверяем с git, для остальных запоминаем после записи.
        $actualSha = ''
        if ($proc.File -and (Test-Path -LiteralPath $proc.File)) {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { $actualSha = -join @($sha.ComputeHash([System.IO.File]::ReadAllBytes($proc.File)) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
        }
        # Файл целиком (раздел 5.26): ставится только с тем sha256, что записан в git.
        if ($null -ne $proc.PSObject.Properties['ExpectSha256'] -and $proc.ExpectSha256) {
            if ($actualSha -ne $proc.ExpectSha256) {
                $shaMismatchDiag2 = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'hash_mismatch'
                Add-StepResult -Name $registerName -Status 'FAIL' -Detail ("SHA-256 файла {0}, а в Git записан {1}. Регистрация остановлена до записи. Получи заново файл из проверяемого коммита и сверь его контрольную сумму." -f $actualSha, $proc.ExpectSha256) -Diagnostic $shaMismatchDiag2
                $proceed = $false
                continue
            }
        }
        if ($parallelBuild -and $procIndex + 1 -lt $kitProcessings.Count) {
            $nextProcessing = $kitProcessings[$procIndex + 1]
            if ($nextProcessing.Kind -eq 'epfdir') {
                try {
                    $nextBuild = Get-ProcessingBuildArgs $nextProcessing
                    $nextCache = [string](Get-Setting $nextBuild 'CachePath' '')
                    $nextCanIbcmd = $false
                    if ($useIbcmdMetaIb -and $v8 -and (Get-Command Get-GateIbcmdPath -ErrorAction SilentlyContinue) -and (Get-GateIbcmdPath -V8Exe $v8 -ExplicitPath $ibcmdExe -RootDir $script:Root)) {
                        if ($nextBuild.UseEmptyIb) {
                            $nextCanIbcmd = $true
                        }
                        else {
                            $mPaths = Get-GateMetaIbPaths $script:Root
                            $mState = Read-GateMetaIbState $script:Root
                            if ((Test-Path -LiteralPath $mPaths.DbFile -PathType Leaf) -and -not (Test-GateMetaIbLocked $script:Root) -and -not ($null -ne $mState -and $mState.needsRefresh)) {
                                $nextCanIbcmd = $true
                            }
                        }
                    }
                    if (-not ($nextCache -and (Test-Path -LiteralPath $nextCache -PathType Leaf)) -and -not $nextCanIbcmd) {
                        $script:ProcessingBuild = Start-DesignerBackground -Command $nextBuild.Command -LogName $nextBuild.LogName -TimeoutSec $nextBuild.TimeoutSec -Title $nextBuild.Title -UseEmptyIb ([bool]$nextBuild.UseEmptyIb)
                    }
                }
                catch {
                    Write-RunLog ("Сборка {0} начнётся по очереди: {1}" -f $nextProcessing.Name, $_.Exception.Message)
                }
            }
        }
        $proc.Tried = $true
        $guard = $proc.ExpectedTargetHash
        if ($guard -and $proc.AppliedSha256) { $guard = $proc.AppliedSha256 }
        $session = Invoke-ProcessingSession -Mode 'regepf' -OutDir (Join-Path $procDir 'register') -File $proc.File -Name $proc.FileName -Ref $targetRef -Title $registerName -ExpectedTargetHash $guard -ExpectedSha256 $proc.ExpectSha256
    }
    $values = $session.Values
    $proc.ObjectName = [string](Get-Setting $values 'objname' '')
    $proc.Ref = [string](Get-Setting $values 'ref' '')
    $proc.NewVersion = [string](Get-Setting $values 'objversion' '')
    # Продолжение цепочки, где прежний прогон эту обработку уже записал: прежней остаётся версия до цепочки (её вернёт
    # откат), а не та, что записал прежний прогон.
    $keepRoot = ($null -ne $proc.PSObject.Properties['KeepRoot'])
    if (-not $keepRoot) { $proc.OldVersion = [string](Get-Setting $values 'oldversion' '') }
    if ($session.OldB64 -and -not $keepRoot) {
        $proc.OldB64 = $session.OldB64
        # Прежняя версия - ещё и обычным файлом: его можно открыть или загрузить в форме элемента руками.
        try {
            $proc.OldFile = Join-Path $procDir ('прежняя_' + $proc.FileName)
            [System.IO.File]::WriteAllBytes($proc.OldFile, [Convert]::FromBase64String([System.IO.File]::ReadAllText($session.OldB64).Trim()))
        }
        catch { $proc.OldFile = ''; Write-RunLog ("Прежняя версия {0} не раскодировалась: {1}" -f $proc.Name, $_.Exception.Message) }
    }
    $isNewText = [string](Get-Setting $values 'isnew' '')
    if ($keepRoot) { }
    elseif ($isNewText -eq '1') { $proc.IsNew = 'yes' }
    elseif ($isNewText -eq '0') { $proc.IsNew = 'no' }

    if ($session.State -ne 'result') {
        # Итога нет: записалась ли обработка, неизвестно. Если прежняя версия успела сохраниться, откат возможен.
        $proc.Touched = $true
        $regFailDiag = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'register_failed'
        Add-StepResult -Name $registerName -Status 'FAIL' -Detail (Get-ProcessingFailure $session) -Log $session.ResultFile -Seconds $session.Seconds -Diagnostic $regFailDiag
        $proceed = $false
        continue
    }
    if ($session.Status -ne 'done' -and -not $proc.Ref) {
        # Не записана: справочник не менялся.
        $regFailDiag2 = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'register_failed'
        Add-StepResult -Name $registerName -Status 'FAIL' -Detail ("не записана: {0}" -f $session.Message) -Log $session.ResultFile -Seconds $session.Seconds -Diagnostic $regFailDiag2
        $proceed = $false
        continue
    }
    $proc.Touched = $true
    if ($targetRef -and $proc.Ref -and $proc.Ref -ne $targetRef) {
        $refMismatchDiag = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'ref_mismatch'
        Add-StepResult -Name $registerName -Status 'FAIL' -Detail ("записалась не в тот элемент справочника: {0}, ждали {1}" -f $proc.Ref, $targetRef) -Log $session.ResultFile -Seconds $session.Seconds -Diagnostic $refMismatchDiag
        $proceed = $false
        continue
    }
    # ** Хлебников С.Ю. 20261124 Подтверждённый хеш нужен для повтора и отката под той же блокировкой.
    if ($session.Status -eq 'done' -and $proc.ExpectedTargetHash -and $proc.Ref -eq $targetRef) { $proc.AppliedSha256 = $proc.ExpectSha256 }
    # Что поменяла запись в карточке (команды, назначение, публикация) - отдельно, для отчёта приёмки (раздел 5.26).
    $registration = @()
    foreach ($pair in @(@('commandsold', 'команды были'), @('commandsnew', 'команды стали'), @('targetsold', 'назначение было'), @('targetsnew', 'назначение стало'), @('publication', 'публикация'), @('targetskept', 'назначение сохранено'))) {
        $value = [string](Get-Setting $values $pair[0] '')
        if ($value) { $registration += ('{0}: {1}' -f $pair[1], $value) }
    }
    $proc.Registration = ($registration -join '; ')

    $what = 'обновлена'
    if ($proc.IsNew -eq 'yes') { $what = 'добавлена новым элементом' }
    $detail = "{0} {1} {2}" -f $proc.What, $proc.ObjectName, $what
    if ($proc.OldVersion -or $proc.NewVersion) { $detail += (", версия {0} -> {1}" -f $(if ($proc.OldVersion) { $proc.OldVersion } else { '-' }), $(if ($proc.NewVersion) { $proc.NewVersion } else { '-' })) }
    $detail += (", вид {0}, команд {1}, форм {2}" -f (Get-Setting $values 'kind' '?'), (Get-Setting $values 'commands' '?'), (Get-Setting $values 'forms' '?'))
    if ($values.ContainsKey('formprobes')) { $detail += (", выполнено проб форм {0}" -f $values['formprobes']) }
    $problems = New-Object System.Collections.Generic.List[string]
    if ($session.Status -ne 'done') { $problems.Add($session.Message) }
    if ([string](Get-Setting $values 'check' '') -eq 'error') { $problems.Add(("не подключилась после записи: {0}" -f (Get-Setting $values 'checkerror' ''))) }
    foreach ($formError in $session.FormErrors) { $problems.Add(("форма не создаётся: {0}" -f $formError)) }
    if ($problems.Count -gt 0) {
        $probeFailDiag = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'probe_failed' -Counts @{ problems = $problems.Count }
        Add-StepResult -Name $registerName -Status 'FAIL' -Detail ($detail + '. ' + ($problems -join ' | ')) -Log $session.ResultFile -Seconds $session.Seconds -Diagnostic $probeFailDiag
        if ($null -ne $batchSessions -and $session.Status -ne 'done') { $proceed = $false }
    }
    else {
        $regOkDiag = New-StepTelemetryDiagnostic -Kind 'processing' -Code 'passed'
        Add-StepResult -Name $registerName -Status 'OK' -Detail ($detail + '; объект подключён, проверка завершена') -Log $session.ResultFile -Seconds $session.Seconds -Diagnostic $regOkDiag
        $proc.Loaded = $true
        $proc.LoadedSha256 = $actualSha
        if ($values['cardjson']) {
            $registered = ConvertFrom-Json -InputObject $values['cardjson']
            $registered.targets = @($registered.targets | Where-Object { $_ } | Sort-Object -Unique)
            foreach ($pair in @{ref=$proc.Ref; folder=$proc.TargetFolder; file=$proc.FileName; fileHash=('sha256:' + $actualSha)}.GetEnumerator()) {
                $registered | Add-Member -NotePropertyName $pair.Key -NotePropertyValue $pair.Value
            }
            $proc.RegisteredCard = ConvertTo-Json -InputObject $registered -Compress -Depth 4
        }
        Save-RunState
    }
}

# После ошибки записи следующая сборка могла уже начаться. Завершаем свой процесс до других вызовов конфигуратора.
if ($null -ne $script:ProcessingBuild) {
    Stop-ProcessingBuild
    $null = $UiStopState.Children.Remove($script:ProcessingBuild.Process)
    $script:ProcessingBuild.Process.Dispose()
    $script:ProcessingBuild = $null
}

if (-not $loadReused) {
    if (($kitItems.Count + $kitProcessings.Count) -eq 0) { Set-PhaseState 'load' 'na' }
    elseif ($proceed -and @($kitProcessings | Where-Object { -not $_.Loaded }).Count -eq 0) { Set-PhaseState 'load' 'done' }
    else { Set-PhaseState 'load' 'failed' }
}

# 3б. Тестовые расширения (модульные тесты YAxUnit): из файлов в тестовую базу, если файлы новые, - до проверок,
# пока конфигуратор свободен. Комплект не прошёл или он только из внешних обработок - тесты не нужны.
# Выполняется в каждом прогоне, и в продолжении тоже: готовой не берётся.
$script:StepPhase = 'testsload'
if ($processingOnly -and $runUnitTests -and $proceed -and -not $script:StopRun) {
    $processingUnitTests = Get-UtProcessingTargets -Processings $kitProcessings
    $runUnitTestsThisRun = ($processingUnitTests.Count -gt 0)
}
if ($runUnitTestsThisRun -and $proceed -and -not $script:StopRun) {
    Invoke-UtPrepare
}
# Замечания тестовых расширений и движка тестов - не в счёт, и когда тесты не гоняются: в базе они всё равно стоят.
$script:UtCheckIgnore = Get-UtCheckIgnorePattern

# 4. Проверки конфигуратором.
$script:StepPhase = 'checks'
# Как кончился этап (для продолжения). Проверка конфигурации идёт параллельно - этап кончится вместе с ней.
$checksState = 'done'
if (Restore-Phase 'checks') {
    $checksState = ''
}
elseif ($processingOnly) {
    # Один шаг вместо трёх пропусков: пропуск красит вердикт в жёлтый, а здесь проверять нечего.
    Add-StepResult -Name 'Проверки конфигуратором, канарейка, самопроверка' -Status 'OK' -Detail ("не нужны: {0}" -f $processingOnlyText)
}
elseif ($SkipChecks) {
    Add-StepResult -Name 'Проверки конфигуратором' -Status 'SKIP' -Detail 'отключено ключом -SkipChecks'
}
elseif (-not $proceed) {
    Add-StepResult -Name 'Проверки конфигуратором' -Status 'SKIP' -Detail 'пропущено: загрузка не прошла'
    $checksState = 'skipped'
}
else {
    $targets = @()
    if ($checkOnly.Count -gt 0) {
        foreach ($name in $checkOnly) { $targets += [pscustomobject]@{ Key = [string]$name; Selector = @('-Extension', [string]$name) } }
    }
    else {
        $targets += [pscustomobject]@{ Key = 'all'; Selector = @('-AllExtensions') }
    }

    $checkModulesFlags = [string](Get-Setting $cfg 'CheckModulesFlags' '-ThinClient -Server -ExternalConnection')
    # ** Хлебников С.Ю. 20261202 Без -ExtendedModulesCheck: на расширениях он даёт тысячи ложных «Возможно ошибочное свойство/параметр».
    $checkConfigFlags = [string](Get-Setting $cfg 'CheckConfigFlags' '-ConfigLogIntegrity -IncorrectReferences -ThinClient -Server -ExternalConnection')
    # ** Хлебников С.Ю. 20261202 конец
    # Прогон 14.11 показал: проверка конфигурации находит те же ошибки компиляции, что и синтаксис-контроль,
    # поэтому отдельный синтаксис-контроль по умолчанию выключен (минус 12 минут).
    $runCheckModules = [bool](Get-Setting $cfg 'RunCheckModules' $false)
    $runCheckConfig = [bool](Get-Setting $cfg 'RunCheckConfig' $true)

    foreach ($target in $targets) {
        if ($runCheckModules -and -not $script:StopRun) {
            $result = Invoke-Designer -Command (@('/CheckModules', $checkModulesFlags) + $target.Selector) `
                -LogName ("checkmodules_{0}.log" -f $target.Key) -TimeoutSec $timeoutCheckSec -Title ("Синтаксис-контроль ({0})" -f $target.Key)
            Add-CheckStep -Name ("Синтаксис-контроль ({0})" -f $target.Key) -Result $result `
                -FileKey ("checkmodules_{0}" -f $target.Key) -Blocking $true
        }

        if ($runCheckConfig -and -not $script:StopRun -and -not $parallelCheckConfig) {
            $result = Invoke-Designer -Command (@('/CheckConfig', $checkConfigFlags) + $target.Selector) `
                -LogName ("checkconfig_{0}.log" -f $target.Key) -TimeoutSec $timeoutCheckSec -Title ("Проверка конфигурации ({0})" -f $target.Key)
            Add-CheckStep -Name ("Проверка конфигурации ({0})" -f $target.Key) -Result $result `
                -FileKey ("checkconfig_{0}" -f $target.Key) -Blocking $true
        }
    }

    if ([bool](Get-Setting $cfg 'RunCheckCanApply' $true) -and -not $script:StopRun) {
        if ($parallelCheckConfig -and $parallelCheckCanApply) {
            # ** Хлебников С.Ю. 20261202 Проверка применимости ставится первой в фоновую очередь конфигуратора
            # перед /CheckConfig и идёт параллельно с самопроверкой и тестами (без задержки канарейки и без лишних сеансов).
            $script:BackgroundCheckQueue.Add(@{
                Command = @('/CheckCanApplyConfigurationExtensions'); LogName = 'checkcanapply.log'
                TimeoutSec = $timeoutCheckSec; Title = 'Проверка применимости'; FileKey = 'checkcanapply'
            })
        }
        else {
            # Новая строка здесь - это, например, перехват метода, которого в типовой уже нет: блокирует.
            $result = Invoke-Designer -Command @('/CheckCanApplyConfigurationExtensions') `
                -LogName 'checkcanapply.log' -TimeoutSec $timeoutCheckSec -Title 'Проверка применимости'
            Add-CheckStep -Name 'Проверка применимости' -Result $result -FileKey 'checkcanapply' -Blocking $true
        }
    }

    # Параллельная проверка конфигурации здесь только назначается: стартует она перед самопроверкой
    # (Start-PendingBackgroundCheck), когда основному ходу конфигуратор больше не нужен. К базе подключается один
    # конфигуратор: проверка, запущенная здесь, занимала его, и выгрузка расширений в файлы (шаг 5а) ждала её всю -
    # параллельно успевала пройти только канарейка. И не вместе с проверкой применимости: та тоже конфигуратор
    # (прогон 19.11: применимость захватила базу первой). Итог - в Complete-BackgroundCheck перед вердиктом.
    if ($runCheckConfig -and -not $script:StopRun -and $parallelCheckConfig) {
        foreach ($target in $targets) {
            $script:BackgroundCheckQueue.Add(@{
                Command = (@('/CheckConfig', $checkConfigFlags) + $target.Selector); LogName = ("checkconfig_{0}.log" -f $target.Key)
                TimeoutSec = $timeoutCheckSec; Title = ("Проверка конфигурации ({0})" -f $target.Key); FileKey = ("checkconfig_{0}" -f $target.Key)
            })
        }
    }

    if ($script:StopRun) {
        Add-StepResult -Name 'Остальные проверки конфигуратором' -Status 'SKIP' -Detail 'пропущено: конфигуратор базы занят'
        $checksState = 'skipped'
    }
}
if ($checksState -and ($null -ne $script:BackgroundCheck -or $script:BackgroundCheckQueue.Count -gt 0)) { $checksState = '' }
if ($checksState) { Set-PhaseState 'checks' $checksState }

# 5. Канареечный вход: сеанс стартует, сервер отвечает, расширения применились.
$canaryEpf = Resolve-RootPath ([string](Get-Setting $cfg 'CanaryEpf' 'tools\Канарейка.epf'))
$canaryWaitSec = [int](Get-Setting $cfg 'CanaryWaitSec' 10)
$canaryTimeoutSec = [int](Get-Setting $cfg 'CanaryTimeoutSec' 300)
$script:FusedCanaryActive = $false
$script:FusedCanaryIndex = 0
$script:FusedCanaryUserObj = $null
$script:FusedActionsPhaseState = ''

$script:StepPhase = 'canary'
$canaryState = 'done'
if (Restore-Phase 'canary') {
    $canaryState = ''
}
elseif ($processingOnly) {
    Write-RunLog ('Канареечный вход не нужен: ' + $processingOnlyText)
    $canaryState = 'na'
}
elseif ($SkipCanary) {
    Add-StepResult -Name 'Канареечный вход' -Status 'SKIP' -Detail 'отключено ключом -SkipCanary'
}
elseif (-not $proceed) {
    Add-StepResult -Name 'Канареечный вход' -Status 'SKIP' -Detail 'пропущено: загрузка не прошла'
    $canaryState = 'skipped'
}
elseif ($canaryUsers.Count -eq 0) {
    $canNoUsersDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'no_users'
    Add-StepResult -Name 'Канареечный вход' -Status 'WARN' -Detail 'Проверка входа пропущена: в config.psd1 пустой список CanaryUsers. Укажи пользователей для проверки и повтори вход.' -Diagnostic $canNoUsersDiag
}
elseif (-not (Test-Path -LiteralPath $v8c)) {
    $canNoClientDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'missing_client'
    Add-StepResult -Name 'Канареечный вход' -Status 'WARN' -Detail "нет тонкого клиента $v8c" -Diagnostic $canNoClientDiag
}
else {
    $actionsWillRun = ($script:GateActionsNeeded -and -not $script:GateActionsProblem -and -not $script:StopRun -and ($null -eq $script:ResumeRun -or -not $script:ResumeRun.Reused.ContainsKey('actions')))
    $userNumber = 0
    foreach ($user in $canaryUsers) {
        $userNumber++
        $stepName = "Канареечный вход: $($user.Label)"
        if ($user.Optional -and $user.Mode -eq 'Missing') {
            $notice = "$stepName пропущен: нет доменной учётки или сохранённого пароля для этого входа."
            Write-Host $notice
            Write-RunLog $notice
            continue
        }
        if ($actionsWillRun -and ($null -ne $fusedCanaryUser) -and ($user -eq $fusedCanaryUser)) {
            $script:FusedCanaryActive = $true
            $script:FusedCanaryIndex = $userNumber
            $script:FusedCanaryUserObj = $user
            Write-RunLog ("Канареечный вход ({0}) совмещён с шагом «Действия после обновления»" -f $user.Label)
            continue
        }
        if (-not (Test-Path -LiteralPath $canaryEpf)) {
            $canNoEpfDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'missing_epf'
            Add-StepResult -Name $stepName -Status 'WARN' -Detail "Проверка входа пропущена. Восстанови обработку $canaryEpf из поставки гейта и повтори вход." -Diagnostic $canNoEpfDiag
            continue
        }
        try { $authArgs = @(Get-GateCanaryAuthArgs $user) }
        catch {
            $canAuthFailDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'login_failed'
            Add-StepResult -Name $stepName -Status 'FAIL' -Detail ("Не удалось подготовить вход: {0}" -f $_.Exception.Message) -Diagnostic $canAuthFailDiag
            continue
        }
        $outFile = Join-Path $RunDir ("canary_{0}.txt" -f $userNumber)
        $argList = @('ENTERPRISE') + @(Get-ConnectionArgs -User '' -Password '') + $authArgs + @(
            '/DisableStartupDialogs',
            '/DisableStartupMessages',
            '/Execute', ('"{0}"' -f $canaryEpf),
            ('/C"canary;out={0};wait={1}"' -f $outFile, $canaryWaitSec)
        )
        $argLine = $argList -join ' '
        Write-RunLog ("> 1cv8c.exe {0}" -f (Format-GateCanaryCommand $argList))

        Write-Host ("  ...  {0}: клиент запущен в {1}, жду не дольше {2} с" -f $stepName, (Get-Date -Format 'HH:mm:ss'), $canaryTimeoutSec) -ForegroundColor DarkGray
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try { $process = Start-RunPlatformProcess -Exe $v8c -ArgumentLine $argLine -Title $stepName }
        catch {
            $canStartFailDiag = New-StepTelemetryDiagnostic -Kind 'canary' -Code 'login_failed'
            Add-StepResult -Name $stepName -Status 'FAIL' -Detail $_.Exception.Message -Diagnostic $canStartFailDiag
            continue
        }
        $null = $process.Handle

        # Ждём файл результата. Клиент после записи закрывается сам.
        $fileAppeared = $false
        while ($watch.Elapsed.TotalSeconds -lt $canaryTimeoutSec) {
            if (Test-Path -LiteralPath $outFile) { $fileAppeared = $true; break }
            if ($process.HasExited) { break }
            Write-UiProgress -Title $stepName -Elapsed $watch.Elapsed.TotalSeconds -Expected (Get-ExpectedStepSeconds $stepName)
            Start-Sleep -Milliseconds 250
        }
        Complete-UiProgress
        if (-not $fileAppeared -and (Test-Path -LiteralPath $outFile)) { $fileAppeared = $true }
        if ($fileAppeared) {
            if (-not (Wait-UiProcess -Process $process -TimeoutSec 60)) {
                try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
            }
        }
        $null = Complete-CanaryStepResult -User $user -UserNumber $userNumber -OutFile $outFile -Process $process `
            -ElapsedSeconds $watch.Elapsed.TotalSeconds -FileAppeared $fileAppeared -ProcessExited ($process.HasExited) -TimeoutSec $canaryTimeoutSec
    }
    if ($script:FusedCanaryActive) { $canaryState = '' }
}
if ($canaryState) { Set-PhaseState 'canary' $canaryState }

# 5б. Действия после обновления (раздел 5.24): новые действия из комплекта или -ActionsDir и запись загрузки
# в историю. После канареечного входа: в базу, которая не открывается, действия не пустить.
$script:StepPhase = 'actions'
$actionsState = 'done'
if (Restore-Phase 'actions') {
    $actionsState = ''
    $proofFile = Join-Path $RunDir 'actions\verified.json'
    if (Test-Path -LiteralPath $proofFile) {
        $script:VerifiedActionPackage = Get-Content -LiteralPath $proofFile -Raw -Encoding UTF8 | ConvertFrom-Json
    }
}
elseif (-not $script:GateActionsNeeded) { $actionsState = 'na' }
elseif (-not $proceed -or $script:StopRun) {
    Add-StepResult -Name 'Действия после обновления' -Status 'SKIP' -Detail 'пропущено: загрузка не прошла'
    $actionsState = 'skipped'
}
elseif ($script:GateActionsProblem) {
    $problemStatus = 'FAIL'
    if ($script:GateActions.Count -eq 0) { $problemStatus = 'WARN' }
    $actProbCode = if ($problemStatus -eq 'WARN') { 'warning' } else { 'failed' }
    $actProbDiag = New-StepTelemetryDiagnostic -Kind 'actions' -Code $actProbCode -Counts @{ total = $script:GateActions.Count }
    Add-StepResult -Name 'Действия после обновления' -Status $problemStatus -Detail $script:GateActionsProblem -Diagnostic $actProbDiag
}
elseif (-not (Test-Path -LiteralPath $v8c)) {
    $actNoClientDiag = New-StepTelemetryDiagnostic -Kind 'actions' -Code 'missing_client'
    Add-StepResult -Name 'Действия после обновления' -Status 'FAIL' -Detail "нет тонкого клиента ${v8c}: действия не выполнялись" -Diagnostic $actNoClientDiag
}
else {
    Invoke-GateActionsStep
    if ($script:FusedActionsPhaseState) { $actionsState = $script:FusedActionsPhaseState }
}
if ($actionsState) { Set-PhaseState 'actions' $actionsState }

# 5а. Выгрузка расширений в файлы и проверка правил обмена по ней (без 1С). Идёт до самопроверки «после»:
# что изменилось в правилах обмена (R3), нужно знать до её итогов. Та же выгрузка - для карты покрытия.
$script:StepPhase = 'dumps'
if (Restore-Phase 'dumps') {
    # Что изменилось в перехватах правил обмена (R3) - из прогона, где была выгрузка: шаг «Обмены» покажет это снова.
    $changesFile = Join-Path $RunDir 'exchange-rules.changes.txt'
    if (Test-Path -LiteralPath $changesFile) {
        $script:ExchangeRulesChanged = @([System.IO.File]::ReadAllLines($changesFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
    }
}
elseif (-not $processingOnly -and $proceed -and -not $script:StopRun -and (($runCoverage -and -not $SkipSelfCheck) -or $runExchangeRules)) {
    $script:ExtensionDumps = Invoke-ExtensionDumps
    if ($runExchangeRules) { Invoke-ExchangeRulesStep -Dumps $script:ExtensionDumps }
    Set-PhaseState 'dumps' 'done'
}
elseif ($processingOnly -or -not (($runCoverage -and -not $SkipSelfCheck) -or $runExchangeRules)) { Set-PhaseState 'dumps' 'na' }
else { Set-PhaseState 'dumps' 'skipped' }

# Набор объектов для шага «Обмены» после загрузки - из прогона «до» (с комплектом). Без комплекта набор
# собирается заново: очередь узла и срезы - то, что уйдёт ближайшим обменом, - а итоги сравниваются с эталоном.
if ($kitItems.Count -gt 0 -and $exchangeBeforeFile) {
    $exchangeSetFile = Join-Path $RunDir 'exchange-set.txt'
    $beforeExchange = Read-ExchangeResults $exchangeBeforeFile
    if ($null -ne $beforeExchange -and $beforeExchange.Count -gt 0) {
        $exchangeSnapshotKeys = Read-ExchangeSnapshotKeys $selfCheckSnapshotsFile
        Write-ExchangeSetFile -Results $beforeExchange -Path $exchangeSetFile -SnapshotKeys $exchangeSnapshotKeys
    }
    else { $exchangeSetFile = '' }
}
if ($kitItems.Count -eq 0 -and (Test-Path -LiteralPath $selfCheckExchangeFile)) {
    $referenceExchangeCopy = Join-Path $referenceCopyDir 'selfcheck.exchange.txt'
    New-Item -ItemType Directory -Path $referenceCopyDir -Force | Out-Null
    Copy-Item -LiteralPath $selfCheckExchangeFile -Destination $referenceExchangeCopy -Force
    $exchangeBeforeFile = $referenceExchangeCopy
}

# Конфигуратор основному ходу больше не нужен (самопроверка и тесты - тонкий клиент): параллельная проверка
# конфигурации стартует здесь и идёт вместе с ними.
Start-PendingBackgroundCheck

# 6. Самопроверка: автозапуск обработки «Выполнить после обновления». Красное - только то, чего нет в эталоне
# самопроверки: новые ошибки. Новые предупреждения и пропуски - жёлтое.
$afterName = 'Самопроверка'
if ($kitItems.Count -gt 0) { $afterName = 'Самопроверка после загрузки' }
$canaryFailed = (@($script:Steps | Where-Object { $_.name -like 'Канареечный вход*' -and $_.status -eq 'FAIL' }).Count -gt 0)

$script:StepPhase = 'selfcheck'
$selfCheckState = 'done'
if (Restore-Phase 'selfcheck') {
    $selfCheckState = ''
}
elseif ($processingOnly) {
    Write-RunLog ('Самопроверка не нужна: ' + $processingOnlyText)
    $selfCheckState = 'na'
}
elseif ($SkipSelfCheck) {
    Add-StepResult -Name $afterName -Status 'SKIP' -Detail $selfCheckOff
}
elseif (-not $runSelfCheck) {
    Write-RunLog 'Самопроверка выключена в config.psd1 (RunSelfCheck).'
    $selfCheckState = 'na'
}
elseif ($selfCheckOff) {
    $scDisabledDiag = New-StepTelemetryDiagnostic -Kind 'selfcheck' -Code 'disabled'
    Add-StepResult -Name $afterName -Status 'WARN' -Detail $selfCheckOff -Diagnostic $scDisabledDiag
}
elseif (-not $proceed) {
    Add-StepResult -Name $afterName -Status 'SKIP' -Detail 'пропущено: загрузка не прошла'
    $selfCheckState = 'skipped'
}
elseif ($canaryFailed) {
    Add-StepResult -Name $afterName -Status 'SKIP' -Detail 'пропущено: канареечный вход не прошёл, сеанс не запускается'
    $selfCheckState = 'skipped'
}
else {
    $after = Invoke-SelfCheck -Label 'after' -Known '' -Title $afterName -ExchangeSetFile $exchangeSetFile
    $minutes = [int][Math]::Ceiling($after.Seconds / 60)

    if ($after.State -ne 'done' -and $after.State -ne 'incomplete') {
        $scFailDiag = New-StepTelemetryDiagnostic -Kind 'selfcheck' -Code 'failed' -Counts @{ records = $after.Records.Count; problems = $after.Problems.Count }
        Add-StepResult -Name $afterName -Status 'FAIL' -Detail (Get-SelfCheckFailure $after) -Log $after.Journal -Seconds $after.Seconds -Diagnostic $scFailDiag
    }
    else {
        Save-SelfCheckLastState -Fingerprint $after.Fingerprint -Parts $after.FingerprintParts
        Update-ExtensionDumpHashes -Parts $after.FingerprintParts

        if (Test-Path -LiteralPath $selfCheckReferenceFile) {
            New-Item -ItemType Directory -Path $referenceCopyDir -Force | Out-Null
            Copy-Item -LiteralPath $selfCheckReferenceFile -Destination $referenceCopyDir -Force
        }
        $comparison = Compare-SelfCheck -Current $after.Records -ReferenceFile $selfCheckReferenceFile
        # Сохраняем и пустую разницу: другой локальный эталон не должен менять отчёт по архиву.
        [System.IO.File]::WriteAllLines((Join-Path $RunDir 'selfcheck-after.gone-ok.txt'), [string[]]$comparison.GoneOkRecords, $Utf8Bom)
        $newAll = @($comparison.NewErrors) + @($comparison.NewWarnings) + @($comparison.NewSkips)
        if ($newAll.Count -gt 0) {
            [System.IO.File]::WriteAllLines((Join-Path $RunDir 'selfcheck-after.new.txt'), [string[]]$newAll, $Utf8Bom)
        }

        $tail = "записей {0}, ошибок всего {1}; {2} мин; журнал selfcheck-after.journal.txt" -f $after.Records.Count, $comparison.ErrorsTotal, $minutes
        if ($after.Problems.Count -gt 0) { $tail += ('. Прогон неполный: ' + ($after.Problems -join ' | ')) }

        # Снимки шагов (сообщения обмена): тот же объект выгрузился по-другому - замечание (жёлтый).
        # Красным не делается: сообщение может измениться и по делу, решает человек, глядя на разницу.
        $snapshotChanged = 0
        $snapshotComparison = $null
        if ($after.Snapshots.Count -gt 0 -or (Test-Path -LiteralPath $selfCheckSnapshotsFile)) {
            if (Test-Path -LiteralPath $selfCheckSnapshotsFile) {
                New-Item -ItemType Directory -Path $referenceCopyDir -Force | Out-Null
                Copy-Item -LiteralPath $selfCheckSnapshotsFile -Destination $referenceCopyDir -Force
            }
            $snapshotComparison = Compare-SelfCheckSnapshots -Current $after.Snapshots -ReferenceFile $selfCheckSnapshotsFile -DiffPath (Join-Path $RunDir 'selfcheck-after.snapshots.diff.txt')
            $snapshotChanged = $snapshotComparison.Changed.Count
            if (-not $snapshotComparison.HasReference) {
                $tail += ("; снимков {0}, эталонных снимков ещё нет" -f $snapshotComparison.Total)
            }
            else {
                $tail += ("; снимков {0}, изменились {1}, новых {2}, пропало {3}" -f $snapshotComparison.Total, $snapshotChanged, $snapshotComparison.Added.Count, $snapshotComparison.Gone.Count)
                if ($snapshotChanged -gt 0) {
                    $tail += (". Изменившиеся снимки: {0}; разница в selfcheck-after.snapshots.diff.txt" -f ((@($snapshotComparison.Changed | Select-Object -First 3)) -join ' | '))
                }
            }
            Write-RunLog ("Снимки самопроверки: всего {0}, изменились {1}, новых {2}, пропало {3}" -f $snapshotComparison.Total, $snapshotChanged, $snapshotComparison.Added.Count, $snapshotComparison.Gone.Count)
        }

        $scCounts = @{
            records = $after.Records.Count
            errorsTotal = $comparison.ErrorsTotal
            newErrors = $comparison.NewErrors.Count
            newWarnings = $comparison.NewWarnings.Count
            newSkips = $comparison.NewSkips.Count
            knownErrors = ($comparison.ErrorsTotal - $comparison.NewErrors.Count)
            fixedErrors = $comparison.FixedErrors
            goneOk = $comparison.GoneOk
            problems = $after.Problems.Count
            snapshotsTotal = $(if ($null -ne $snapshotComparison) { $snapshotComparison.Total } else { $after.Snapshots.Count })
            snapshotsChanged = $snapshotChanged
            snapshotsAdded = $(if ($null -ne $snapshotComparison) { $snapshotComparison.Added.Count } else { 0 })
            snapshotsGone = $(if ($null -ne $snapshotComparison) { $snapshotComparison.Gone.Count } else { 0 })
        }
        $scItems = New-Object System.Collections.Generic.List[string]
        foreach ($newRec in $newAll) {
            $recKey = Get-SelfCheckRecordTelemetryKey $newRec
            if ($recKey) { $scItems.Add($recKey) }
        }
        if ($null -ne $snapshotComparison -and $snapshotChanged -gt 0) {
            foreach ($chg in @($snapshotComparison.Changed)) { if ($chg) { $scItems.Add([string]$chg) } }
        }

        if (-not $comparison.HasReference) {
            if ($kitItems.Count -eq 0 -and $after.State -eq 'done') {
                Save-SelfCheckReference -Records $after.Records -Label 'after' -Fingerprint $after.Fingerprint -Snapshots $after.Snapshots -Exchange $after.Exchange
                $status = 'OK'
                if ($comparison.ErrorsTotal -gt 0 -or $after.Problems.Count -gt 0) { $status = 'WARN' }
                $detail = "эталона самопроверки не было: этот прогон стал эталоном, дальше красным будет только новое. Ошибки этого прогона посмотри в selfcheck-after.norm.txt. {0}" -f $tail
                $scCode = if ($status -eq 'OK') { 'passed' } else { 'no_reference' }
            }
            else {
                $status = 'WARN'
                if ($comparison.ErrorsTotal -gt 0) { $status = 'FAIL' }
                $detail = "сравнить не с чем: эталона самопроверки нет, а этот прогон эталоном стать не может (состояние до загрузки не снято либо прогон неполный). {0}" -f $tail
                $scCode = 'no_reference'
            }
        }
        else {
            $knownErrors = $comparison.ErrorsTotal - $comparison.NewErrors.Count
            $detail = "новых ошибок: {0}, новых предупреждений: {1}, новых пропусков: {2}; известных ошибок: {3}" -f $comparison.NewErrors.Count, $comparison.NewWarnings.Count, $comparison.NewSkips.Count, $knownErrors
            if ($comparison.FixedErrors -gt 0) { $detail += (", ошибок эталона, которых больше нет: {0}" -f $comparison.FixedErrors) }
            if ($comparison.GoneOk -gt 0) {
                $detail += (", проверок «ОК» из эталона, которых больше нет: {0} (selfcheck-after.gone-ok.txt)" -f $comparison.GoneOk)
            }
            $detail += ('; ' + $tail)
            if ($newAll.Count -gt 0) {
                $sample = (@($newAll | Select-Object -First 2 | ForEach-Object { if ($_.Length -gt 220) { $_.Substring(0, 220) + '...' } else { $_ } }) -join ' | ')
                $detail += (". Новое лежит в selfcheck-after.new.txt, начало: {0}" -f $sample)
            }

            if ($comparison.NewErrors.Count -gt 0) { $status = 'FAIL' }
            elseif ($newAll.Count -gt 0 -or $after.Problems.Count -gt 0 -or $snapshotChanged -gt 0) { $status = 'WARN' }
            else { $status = 'OK' }

            $scReasons = @()
            if ($comparison.NewErrors.Count -gt 0) { $scReasons += 'new_errors' }
            if ($comparison.NewWarnings.Count -gt 0) { $scReasons += 'new_warnings' }
            if ($comparison.NewSkips.Count -gt 0) { $scReasons += 'new_skips' }
            if ($snapshotChanged -gt 0) { $scReasons += 'snapshot_changed' }
            if ($after.Problems.Count -gt 0) { $scReasons += 'incomplete' }
            $scCode = if ($scReasons.Count -eq 0) { 'passed' } elseif ($scReasons.Count -eq 1) { $scReasons[0] } else { 'multiple' }

            # Эталон двигается сам, только когда нового нет совсем. Иначе - после просмотра, ключом -AcceptBaseline.
            if ($status -eq 'OK' -and $after.State -eq 'done') {
                Save-SelfCheckReference -Records $after.Records -Label 'after' -Fingerprint $after.Fingerprint -Snapshots $after.Snapshots -Exchange $after.Exchange
            }
        }
        $scDiag = New-StepTelemetryDiagnostic -Kind 'selfcheck' -Code $scCode -Counts $scCounts -Items $scItems.ToArray()
        Add-StepResult -Name $afterName -Status $status -Detail $detail -Log $after.Journal -Seconds $after.Seconds -Diagnostic $scDiag
        # Обмены: итоги выгрузки «после» против «до» (с комплектом) или эталона (без комплекта).
        Invoke-ExchangeCompareStep -After $after.Exchange -BeforeFile $exchangeBeforeFile -WithKit ($kitItems.Count -gt 0)
        # Карта покрытия - по записям этой самопроверки; при неполном прогоне покрытие было бы занижено.
        if ($runCoverage -and $after.State -eq 'done' -and -not $script:StopRun) {
            # Модульные тесты идут после самопроверки: карта ждёт их итога, чтобы @Проверяет считался только у
            # прошедших тестов (#16). Шаг карты остаётся в этапе самопроверки.
            if ($runUnitTests -and -not $processingOnly) { $script:CoveragePending = @{ Records = $after.Records; ExchangeRan = ($after.Exchange.Count -gt 0) } }
            else { Invoke-CoverageStep -Records $after.Records -ExchangeRan ($after.Exchange.Count -gt 0) }
        }
        if ($after.Metrics.Count -gt 0 -or $beforeMetrics.Count -gt 0) {
            Invoke-MetricsStep -Before $beforeMetrics -After $after.Metrics
            # Замеры «до» уже в истории: продолжение цепочки второй раз их не пишет.
            if ($beforeMetrics.Count -gt 0) { $script:RunState.metricsBeforeSaved = $true }
        }
    }
}
if ($selfCheckState) { Set-PhaseState 'selfcheck' $selfCheckState }

#endregion

# 7. Модульные тесты YAxUnit: после самопроверки, пока проверка конфигурации ещё идёт параллельно.
Step-BackgroundCheckQueue
$script:StepPhase = 'unittests'
if (Restore-Phase 'unittests') {
    # Взяты готовыми из прежнего прогона.
}
elseif ($runUnitTestsThisRun) {
    $canaryBroken = (@($script:Steps | Where-Object { $_.name -like 'Канареечный вход*' -and $_.status -eq 'FAIL' }).Count -gt 0)
    $unitState = 'skipped'
    if (-not $proceed) { Add-StepResult -Name 'Модульные тесты' -Status 'SKIP' -Detail 'пропущено: загрузка не прошла' }
    elseif ($script:StopRun) { Add-StepResult -Name 'Модульные тесты' -Status 'SKIP' -Detail 'пропущено: прогон остановлен' }
    elseif ($canaryBroken) { Add-StepResult -Name 'Модульные тесты' -Status 'SKIP' -Detail 'пропущено: канареечный вход не прошёл, сеанс не запускается' }
    else {
        # Запускаем снимок temp параллельно с YAxUnit (на локальном сервере с 2+ исполнителями YAxUnit откладываем до Complete-CheckedStateSnapshot, чтобы не превышать лимит 3 сеансов).
        if (-not ($isLocalServer -and $unitTestWorkerCount -ge 2)) {
            Start-CheckedStateSnapshot
        }
        if ($processingOnly) {
            Write-RunLog ("Модульные тесты для внешних обработок (@Проверяет): {0}" -f ($processingUnitTests -join ', '))
            Invoke-UtStep -FilterTests $processingUnitTests
        }
        elseif ($unitTestSkipUntouchedProcessings -and -not $FullUnitTests) {
            $includedProcs = New-Object System.Collections.Generic.List[string]
            foreach ($proc in @($kitProcessings)) {
                if ($null -eq $proc) { continue }
                if ($proc.PSObject.Properties['Name'] -and $proc.Name) { $includedProcs.Add([string]$proc.Name) }
                if ($proc.PSObject.Properties['ObjectName'] -and $proc.ObjectName) { $includedProcs.Add([string]$proc.ObjectName) }
            }
            $allCatalogTests = New-Object System.Collections.Generic.List[object]
            foreach ($cat in (Get-UtCatalogs)) {
                foreach ($t in @($cat.Tests)) { $allCatalogTests.Add($t) }
            }
            $scopedSkipTests = Get-UtPureExternalProcessingSkipTests -Tests $allCatalogTests.ToArray() -IncludedProcessings $includedProcs.ToArray()
            if ($scopedSkipTests.Count -gt 0) {
                Write-RunLog ("Модульные тесты: пропущено {0} тестов нетронутых внешних обработок (-FullUnitTests для полного прогона)" -f $scopedSkipTests.Count)
                Invoke-UtStep -SkipTests $scopedSkipTests
            }
            else { Invoke-UtStep }
        }
        else { Invoke-UtStep }
        $unitState = 'done'
    }
    Set-PhaseState 'unittests' $unitState
}
else { Set-PhaseState 'unittests' 'na' }
# Карта покрытия, отложенная до итога модульных тестов: шаг - этапа самопроверки (продолжение берёт его с ним).
if ($null -ne $script:CoveragePending) {
    $pendingCoverage = $script:CoveragePending
    $script:CoveragePending = $null
    if (-not $script:StopRun) {
        $script:StepPhase = 'selfcheck'
        Invoke-CoverageStep -Records $pendingCoverage.Records -ExchangeRan $pendingCoverage.ExchangeRan -TestResults $script:UtRunResults
        $script:StepPhase = 'unittests'
    }
}

# Проверка конфигурации, которая шла параллельно (одна или очередь CheckOnly): дождаться и оценить, как обычно.
Start-PendingBackgroundCheck
if ($null -ne $script:BackgroundCheck -or $script:BackgroundCheckQueue.Count -gt 0) { Complete-BackgroundCheck }
Save-FullCheckCounter -WasFullAll ($checkOnly.Count -eq 0)

#region Вердикт

Complete-CheckedStateSnapshot
$dependencies = Get-UiField $script:VerifiedActionPackage 'dependencies' $null
if ($null -ne $dependencies -and (Get-Setting $cfg 'ProdBase' '')) {
    try {
        if (-not (Get-UiField $script:CheckedState 'ok' $false)) { throw 'нет снимка базы после проверки' }
        foreach ($row in $dependencies.PSObject.Properties) {
            foreach ($dep in $row.Value) {
                $kind,$name = $dep.Split('/',2)
                if ($kind -eq 'after') { continue }
                if ($kind -eq 'extension') {
                    $item = Get-UiField $script:CheckedState.extensions $name $null
                    if (-not (Get-UiField $item 'hash' '')) { throw ("{0}: в снимке нет расширения {1}" -f $row.Name,$name) }
                } else {
                    $cards = @($script:CheckedState.processingCards.PSObject.Properties | Where-Object { $_.Value.name -eq $name -and $_.Value.hash })
                    if ($cards.Count -gt 1) {
                        $kitCard = @($kitProcessings | Where-Object { $_.ObjectName -eq $name })
                        if ($kitCard.Count -eq 1) {
                            $ref = [string](Get-UiField $kitCard[0] 'TargetRef' '')
                            if (-not $ref) { $ref = [string]$kitCard[0].Ref }
                            $cards = @($cards | Where-Object Name -eq $ref)
                        }
                    }
                    if ($cards.Count -ne 1) { throw ("{0}: в снимке требуется одна проверенная карточка {1}" -f $row.Name,$name) }
                }
            }
        }
    } catch {
        $script:VerifiedActionPackage = $null
        $proofFile = Join-Path $RunDir 'actions\verified.json'
        if (Test-Path -LiteralPath $proofFile) { Remove-Item -LiteralPath $proofFile -ErrorAction Stop }
        $depDiag = New-StepTelemetryDiagnostic -Kind 'actions' -Code 'failed'
        Add-StepResult -Name 'Зависимости действий' -Status 'FAIL' -Detail $_.Exception.Message -Diagnostic $depDiag
    }
}
$failed = @($script:Steps | Where-Object { $_.status -eq 'FAIL' })
$warned = @($script:Steps | Where-Object { $_.status -eq 'WARN' })
$skipped = @($script:Steps | Where-Object { $_.status -eq 'SKIP' })

$verdict = 'GREEN'
$exitCode = 0
if ($warned.Count -gt 0 -or $skipped.Count -gt 0) { $verdict = 'YELLOW'; $exitCode = 2 }
if ($failed.Count -gt 0) { $verdict = 'RED'; $exitCode = 1 }

function Write-RunSummary {
    # Итог прогона: verdict.json для машины и summary.txt для человека. Если после вердикта решали,
    # что делать с комплектом, итог записывается второй раз, уже с этим решением.
    param([string]$KitDecision, [string[]]$Aftermath)
    # Продолжение: откуда и с какого этапа (в списке прогонов - «↻ продолжение»).
    $resumeInfo = $null
    if ($null -ne $script:ResumeRun) {
        $resumeInfo = [pscustomobject]@{ from = $script:ResumeRun.PrevName; root = [string]$script:RunState.root; start = $script:ResumeRun.Start; startTitle = [string]$script:ResumeRun.StartRow.Title }
    }
    $summary = [pscustomobject]@{
        runId       = $runId
        baseKey     = $baseKey
        kit         = $Kit
        kitItems    = @($kitItems | ForEach-Object { [pscustomobject]@{ name = $_.Name; kind = $_.Kind; version = $_.Version; source = $_.Source; label = $_.Label; path = $_.Path; wasInBase = $_.WasInBase; loadTried = [bool]$_.LoadTried; touched = [bool]$_.Touched; loaded = [bool]$_.Loaded } })
        kitSource   = $KitSource
        kitProcessings = @($kitProcessings | ForEach-Object { [pscustomobject]@{ name = $_.Name; kind = $_.Kind; fileName = $_.FileName; isReport = $_.IsReport; path = $_.Path; file = $_.File; objectName = $_.ObjectName; ref = $_.Ref; isNew = $_.IsNew; oldVersion = $_.OldVersion; newVersion = $_.NewVersion; oldB64 = $_.OldB64; oldFile = $_.OldFile; touched = $_.Touched; tried = [bool]$_.Tried; loaded = [bool]$_.Loaded; targetRef = [string](Get-UiField $_ 'TargetRef' ''); folder = [string](Get-UiField $_ 'TargetFolder' ''); expectSha256 = [string](Get-UiField $_ 'ExpectSha256' ''); registeredCard = [string](Get-UiField $_ 'RegisteredCard' ''); loadedSha256 = [string](Get-UiField $_ 'LoadedSha256' ''); registration = [string](Get-UiField $_ 'Registration' '') } })
        verdict     = $verdict
        failed      = $failed.Count
        warned      = $warned.Count
        skipped     = $skipped.Count
        steps       = $script:Steps.ToArray()
        kitDecision = $KitDecision
        aftermath   = @($Aftermath)
        preparation = @($script:PrepLines)
        gateVersion = $script:GateVersion
        resume      = $resumeInfo
        verifiedActions = $script:VerifiedActionPackage
        requestedActionIds = @($script:GateActions | ForEach-Object { $_.Id })
        checkedState = $script:CheckedState
    }
    [System.IO.File]::WriteAllText((Join-Path $RunDir 'verdict.json'), ($summary | ConvertTo-Json -Depth 6), $Utf8Bom)

    $text = New-Object System.Collections.Generic.List[string]
    $text.Add(("Прогон {0}, база {1}" -f $runId, $baseKey))
    $text.Add(("Комплект: {0}" -f $Kit))
    if ($KitSource) { $text.Add(("Откуда комплект: {0}" -f $KitSource)) }
    $text.Add(("Вердикт: {0}" -f $verdict))
    if ($null -ne $resumeInfo) { $text.Add(("Продолжение прогона {0} с «{1}»: шаги раньше взяты из прежних прогонов готовыми (помечены «из прогона»)" -f $resumeInfo.from, $resumeInfo.startTitle)) }
    $text.Add('')
    if ($script:PrepLines.Count -gt 0) {
        $text.Add('Подготовка базы:')
        foreach ($line in $script:PrepLines) { $text.Add(('  ' + $line)) }
        $text.Add('')
    }
    foreach ($step in $script:Steps) {
        $fromMark = ''
        if ($step.from) { $fromMark = (' (из прогона {0})' -f $step.from) }
        $text.Add(("[{0,-4}] {1}{2}" -f $step.status, $step.name, $fromMark))
        if ($step.detail) { $text.Add(("       {0}" -f $step.detail)) }
    }
    if (@($Aftermath).Count -gt 0) {
        $text.Add('')
        $text.Add('После вердикта:')
        foreach ($line in $Aftermath) { $text.Add(('  ' + $line)) }
    }
    [System.IO.File]::WriteAllLines((Join-Path $RunDir 'summary.txt'), $text.ToArray(), $Utf8Bom)
    Save-RunState
}

# Итог пишется сразу: вопрос про комплект может ждать ответа сколько угодно.
Write-RunLog ('Вердикт: ' + [string]$verdict) # ** Хлебников С.Ю. 20261120 отметка времени вердикта для разбора времени (timeline.ps1)
Write-RunSummary -KitDecision '' -Aftermath @()

function Invoke-RunReport {
    # Разбор прогона (report.ps1): где и какая ошибка, почему, что делать. Сбой разбора прогон не портит.
    param([bool]$Quiet)
    $reportScript = Join-Path $Root 'report.ps1'
    if (-not (Test-Path -LiteralPath $reportScript)) {
        if (-not $Quiet) { Write-Host 'Разбора прогона нет: рядом с run.ps1 нет report.ps1.' -ForegroundColor DarkGray }
        return
    }
    try {
        if ($Quiet) { & $reportScript -RunDir $RunDir -Quiet } else { & $reportScript -RunDir $RunDir }
    }
    catch {
        # Где именно упало: файл, строка и её текст - иначе по «Argument types do not match» не найти.
        $where = ''
        if ($null -ne $_.InvocationInfo) {
            $where = " ({0}, строка {1}: {2})" -f (Split-Path -Leaf ([string]$_.InvocationInfo.ScriptName)), $_.InvocationInfo.ScriptLineNumber, ([string]$_.InvocationInfo.Line).Trim()
        }
        Write-Host ("Разбор прогона не получился: {0}{1}. Запустить отдельно: .\report.cmd `"{2}`"" -f $_.Exception.Message, $where, $RunDir) -ForegroundColor Yellow
        Write-RunLog ("Разбор прогона не получился: {0}{1}`r`n{2}" -f $_.Exception.Message, $where, $_.ScriptStackTrace)
    }
}

# План и факт по шагам: насколько прогноз длительности совпал (stats.ps1).
$statLines = @(Get-StatRunLines)
if ($statLines.Count -gt 0) {
    Write-RunLog ("Длительность шагов, факт и план:`r`n" + ($statLines -join "`r`n"))
    $slowCount = @($statLines | Where-Object { $_ -match '\+(\d+)%' -and [int]$Matches[1] -ge 50 }).Count
    $statSummary = if ($slowCount -gt 0) { "шагов: {0}, заметно дольше плана: {1}" -f $statLines.Count, $slowCount } else { "шагов: {0}" -f $statLines.Count }
    Write-UiFold -Title 'Длительность шагов (факт и план)' -Summary $statSummary -Lines $statLines -Style 'dim' -ConsoleLimit 0
}

$verdictSectionStyle = if ($verdict -eq 'GREEN') { 'ok' } elseif ($verdict -eq 'YELLOW') { 'warn' } else { 'bad' }
Write-UiSection 'ИТОГ ПРОГОНА' $verdictSectionStyle
if ($verdict -eq 'GREEN') {
    Write-UiStyled -Text 'ВЕРДИКТ: ЗЕЛЁНЫЙ. Этот слой проверок пройден.' -Color 'Green' -Style 'ok-bold'
}
elseif ($verdict -eq 'YELLOW') {
    Write-UiStyled -Text 'ВЕРДИКТ: ЖЁЛТЫЙ. Красного нет, но есть что посмотреть глазами или шаги были пропущены.' -Color 'Yellow' -Style 'warn-bold'
}
else {
    Write-UiStyled -Text 'ВЕРДИКТ: КРАСНЫЙ. В рабочую этот комплект не ставим.' -Color 'Red' -Style 'bad-bold'
}
Write-UiStyled -Text ("Итог и логи: {0}" -f $RunDir) -Color 'DarkGray'
if ($verdict -ne 'GREEN') { Invoke-RunReport -Quiet $false } else { Invoke-RunReport -Quiet $true }

# До первого сообщения в git, пока оператор ещё не выбирал судьбу комплекта.
try { & (Join-Path $Root 'timeline.ps1') -RunDir $RunDir -Quiet }
catch { Write-RunLog ("Разбор времени прогона не получился: {0}" -f $_.Exception.Message) }

# Что делать с комплектом. Вопрос задаётся, когда комплект загружался, а вердикт красный или жёлтый
# с замечаниями. Жёлтый только из-за шагов, пропущенных ключами, вопроса не вызывает.
$tried = @($kitItems | Where-Object { $_.LoadTried })
$touched = @($tried | Where-Object { $_.Touched })
$triedProcessings = @($kitProcessings | Where-Object { $_.Tried })
$touchedProcessings = @($triedProcessings | Where-Object { $_.Touched })
$anyTouched = $touched.Count + $touchedProcessings.Count
$decision = ''

if (($kitItems.Count + $kitProcessings.Count) -gt 0 -and $anyTouched -eq 0) {
    Write-Host 'Ничего из комплекта в базу не загрузилось: откатывать нечего.'
}
elseif ($anyTouched -gt 0 -and ($failed.Count + $warned.Count) -eq 0) {
    if ($touched.Count -gt 0) { Write-Host ("Комплект остаётся в базе. Прежние версии расширений сохранены в {0}" -f (Join-Path $RunDir 'before')) }
    else { Write-Host 'Комплект остаётся в базе.' }
    if ($touchedProcessings.Count -gt 0) { Write-Host ("Прежние версии обработок (где они были) сохранены в {0}" -f $processingsDir) }
}
elseif ($anyTouched -gt 0) {
    # Откат идёт в порядке, обратном загрузке: сначала обработки (они записывались последними), потом расширения.
    [array]::Reverse($tried)
    [array]::Reverse($triedProcessings)
    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($proc in $triedProcessings) {
        if (-not $proc.Touched) {
            $plan.Add([pscustomobject]@{ Name = $proc.Name; Action = 'skip'; Backup = ''; Processing = $proc
                    Text = ("{0}: в справочник не записана, откатывать нечего" -f $proc.Name) })
        }
        elseif ($proc.OldB64) {
            $plan.Add([pscustomobject]@{ Name = $proc.Name; Action = 'epfrestore'; Backup = $proc.OldB64; Processing = $proc
                    Text = ("{0}: вернуть в справочник прежнюю версию{1}" -f $proc.Name, $(if ($proc.OldVersion) { ' ' + $proc.OldVersion } else { '' })) })
        }
        elseif ($proc.IsNew -eq 'yes' -and $proc.Ref) {
            $plan.Add([pscustomobject]@{ Name = $proc.Name; Action = 'epfremove'; Backup = ''; Processing = $proc
                    Text = ("{0}: снять из справочника (публикация «Отключена», пометка удаления) - до записи её там не было" -f $proc.Name) })
        }
        else {
            $plan.Add([pscustomobject]@{ Name = $proc.Name; Action = 'none'; Backup = ''; Processing = $proc
                    Text = ("{0}: останется как есть - неизвестно, что было в справочнике до записи" -f $proc.Name) })
        }
    }
    foreach ($item in $tried) {
        if (-not $item.Touched) {
            $plan.Add([pscustomobject]@{ Name = $item.Name; Action = 'skip'; Backup = ''
                    Text = ("{0}: не загрузилось, откатывать нечего" -f $item.Name) })
        }
        elseif ($item.WasInBase -eq 'no') {
            $plan.Add([pscustomobject]@{ Name = $item.Name; Action = 'delete'; Backup = ''
                    Text = ("{0}: удалить из базы, до загрузки его там не было" -f $item.Name) })
        }
        elseif ($item.Backup) {
            $plan.Add([pscustomobject]@{ Name = $item.Name; Action = 'restore'; Backup = $item.Backup
                    Text = ("{0}: вернуть прежнюю версию из before\{1}" -f $item.Name, (Split-Path -Leaf $item.Backup)) })
        }
        else {
            $reason = 'прежняя версия не сохранена'
            if ($item.WasInBase -eq 'unknown') { $reason = 'неизвестно, было ли оно в базе до загрузки, и прежняя версия не сохранена' }
            $plan.Add([pscustomobject]@{ Name = $item.Name; Action = 'none'; Backup = ''
                    Text = ("{0}: останется как есть - {1}" -f $item.Name, $reason) })
        }
    }
    $actionable = @($plan | Where-Object { @('delete', 'restore', 'epfrestore', 'epfremove') -contains $_.Action })
    $aftermath = New-Object System.Collections.Generic.List[string]
    $decision = 'kept'
    $acceptAfterDecision = $false

    Write-Host ''
    if ($actionable.Count -eq 0) {
        Write-Host 'Комплект остался в базе, и откатить его скрипт не может:' -ForegroundColor Yellow
        $aftermath.Add('Комплект оставлен в базе: откатить нечем.')
        foreach ($entry in $plan) {
            Write-Host ('  ' + $entry.Text)
            $aftermath.Add($entry.Text)
        }
    }
    else {
        if ($plan.Count -le 4) {
            Write-UiStyled -Text ("Комплект загружен в {0}. Что сделает откат:" -f $baseKey) -Color 'Gray'
            foreach ($entry in $plan) { Write-UiStyled -Text ('  ' + $entry.Text) -Color 'DarkGray' }
        }
        else {
            Write-UiFold -Title ("План отката комплекта в {0} ({1})" -f $baseKey, $plan.Count) -Summary 'действия при откате' -Lines @($plan | ForEach-Object { $_.Text }) -Style 'dim' -ConsoleLimit 4
        }

        $rollback = $false
        if ($kitPolicy -eq 'Rollback') {
            $rollback = $true
            Write-Host 'Откатываю без вопроса: так задано ключом -OnNotGreen или настройкой OnNotGreen.'
        }
        elseif ($kitPolicy -eq 'Keep') {
            Write-Host 'Комплект оставлен в базе: так задано ключом -OnNotGreen или настройкой OnNotGreen.'
            $aftermath.Add('Комплект оставлен в базе: так задано ключом -OnNotGreen или настройкой OnNotGreen.')
        }
        else {
            $canAsk = Test-UiCanAsk
            $answer = ''
            if ($canAsk) {
                # Вопрос может ждать сколько угодно: вердикт уходит в GitHub сразу, решение допишется потом.
                Invoke-RunPublish -Stage 'verdict'
                # В ci.exe - кнопками внизу: чтобы решить, итог прогона над вопросом должен быть виден.
                $acceptLabel = 'Оставить и принять новое в эталон'
                if ($verdict -eq 'RED') { $acceptLabel = 'Оставить и принять новое в эталон (прогон КРАСНЫЙ)' }
                $picked = Read-UiChoice -Header ("Комплект в {0}: оставить или откатить?" -f $baseKey) -Keys @('1', '2', '3') `
                    -Labels @('Оставить', $acceptLabel, 'Откатить') -DefaultKey '1' -Dock -Danger @(2) `
                    -Notes @('Esc оставит комплект в базе. Эталон сохранится прежним.', 'Новое этого прогона - в report.txt и *.new.txt. «Принять в эталон» - оно станет известным и больше не будет красить прогоны.')
                if ($picked -eq '1') { $answer = '1' }
                elseif ($picked -eq '2') { $answer = '1'; $acceptAfterDecision = $true }
                elseif ($picked -eq '3') { $answer = '2' }
            }
            if ($answer -eq '2') {
                $rollback = $true
            }
            elseif ($answer -eq '1') {
                $aftermath.Add('Комплект оставлен в базе: так решено после вердикта.')
            }
            elseif ($canAsk) {
                Write-Host 'Ответа нет (Esc): комплект оставлен в базе.'
                $aftermath.Add('Комплект оставлен в базе: на вопрос не ответили.')
            }
            else {
                Write-Host 'Спросить некого, запуск без консоли: комплект оставлен в базе.'
                $aftermath.Add('Комплект оставлен в базе: вопрос задать было некому.')
            }
        }

        if ($rollback) {
            $outcome = Invoke-KitRollback -Plan $plan.ToArray()
            if ($outcome.Done) {
                $decision = 'rolledBack'
                $aftermath.Add('Откат выполнен: комплект возвращён к состоянию до загрузки.')
                # Эталон самопроверки, отпечаток и эталон модульных тестов возвращаются к тем, что были перед загрузкой.
                foreach ($name in @('selfcheck.norm.txt', 'selfcheck.info.txt', 'selfcheck.last.txt', 'selfcheck.snapshots.txt', 'coverage.txt', 'unittests.txt')) {
                    $savedFile = Join-Path $referenceSnapshotDir $name
                    $currentFile = Join-Path $baselineDir $name
                    if (Test-Path -LiteralPath $savedFile) { Copy-Item -LiteralPath $savedFile -Destination $currentFile -Force }
                    elseif (Test-Path -LiteralPath $currentFile) { Remove-Item -LiteralPath $currentFile -Force }
                }
                Write-UiStyled -Text 'Откат выполнен: комплект возвращён к состоянию до загрузки.' -Color 'Green'
                Write-UiStyled -Text 'Проверить базу после отката: .\run.cmd -SkipChecks (вход и самопроверка).' -Color 'DarkGray'
            }
            else {
                $decision = 'rollbackFailed'
                $aftermath.Add('Откат выполнен не полностью: база в промежуточном состоянии.')
                # Отпечаток убирается: в следующем прогоне состояние «до загрузки» снимется заново.
                if (Test-Path -LiteralPath $selfCheckLastFile) { Remove-Item -LiteralPath $selfCheckLastFile -Force }
                Write-UiStyled -Text 'Откат выполнен не полностью: база в промежуточном состоянии. Что не получилось, видно выше и в логах rollback_*.log.' -Color 'Red'
                Write-UiStyled -Text ("Прежние версии лежат в {0}: закрой конфигуратор и загрузи их оттуда." -f (Join-Path $RunDir 'before')) -Color 'Yellow'
            }
            foreach ($line in $outcome.Lines) { $aftermath.Add($line) }
        }
    }
    if ($acceptAfterDecision -and $decision -eq 'kept') {
        try {
            Invoke-AcceptBaseline -RunPath $RunDir -AskKeepFailures:(Test-UiCanAsk)
            $aftermath.Add('Новое этого прогона принято в эталон.')
            Write-UiStyled -Text 'Новое этого прогона принято в эталон.' -Color 'Green'
        }
        catch {
            $aftermath.Add(('В эталон не принято: {0}' -f $_.Exception.Message))
            Write-UiStyled -Text ('В эталон не принято: {0}' -f $_.Exception.Message) -Color 'Red'
        }
    }
    Write-RunLog ("Решение по комплекту после вердикта: {0}" -f $decision)
    Write-RunSummary -KitDecision $decision -Aftermath $aftermath.ToArray()
    Invoke-RunReport -Quiet $true
}

# После отката принимать замечания прогона незачем: в базе стоит уже не этот комплект.
if ($decision -ne 'rolledBack' -and $decision -ne 'rollbackFailed' -and $verdict -ne 'GREEN' -and -not (Test-Path -LiteralPath (Join-Path $RunDir 'accepted.txt'))) {
    if ($UiChannel) { Write-UiStyled -Text 'Принять новое этого прогона в эталон: Enter или Esc - в меню, пункт «Принять новое последнего прогона в эталон».' -Color 'DarkGray' }
    else { Write-Host ("Принять новое этого прогона в эталон: .\run.cmd без ключей - пункт меню, или .\run.ps1 -AcceptBaseline `"{0}`"" -f $RunDir) }
}
# Не зелёный: после исправления прогон можно продолжить с упавшего шага, не гоняя всё заново.
if ($verdict -ne 'GREEN' -and $decision -ne 'rollbackFailed' -and $null -ne $script:RunState) {
    if ($UiChannel) { Write-UiStyled -Text 'Продолжить с упавшего шага, когда исправишь: Enter или Esc - в меню, пункт «Продолжить прогон … с упавшего шага».' -Color 'DarkGray' }
    else { Write-Host 'Продолжить с упавшего шага, когда исправишь: .\run.cmd без ключей - пункт меню, или .\run.ps1 -Resume last' }
}

# Обновления, которые остались в базе, переносятся из inbox в папку прогона: в inbox остаётся то, что ещё
# не стоит в erp_temp. Откаченный комплект остаётся в inbox.
if ($decision -ne 'rolledBack' -and $decision -ne 'rollbackFailed') {
    $movedFrom = @(@($kitItems) + @($kitProcessings) | Where-Object { $_.Touched -and $_.InboxItem } | ForEach-Object { $_.InboxItem } | Sort-Object -Unique)
    if ($movedFrom.Count -gt 0) {
        $movedDir = Join-Path $RunDir 'inbox'
        New-Item -ItemType Directory -Path $movedDir -Force | Out-Null
        $inboxFull = [System.IO.Path]::GetFullPath($inboxDir).TrimEnd('\')
        $movedOk = New-Object System.Collections.Generic.List[string]
        foreach ($source in $movedFrom) {
            if (-not (Test-Path -LiteralPath $source)) { continue }
            try {
                $parent = Split-Path -Parent $source
                # ** Хлебников С.Ю. 20261124 При продолжении из runs применяются те же ссылка и ограничения записи.
                $proof = $source + '.gate.json'
                $destination = $movedDir
                if (Test-Path -LiteralPath $proof -PathType Leaf) {
                    $target = [IO.File]::ReadAllText($proof) | ConvertFrom-Json
                    $ref = [string](Get-UiField $target 'ref' '')
                    if ($ref) {
                        $destination = Join-Path $movedDir ([guid]::Parse($ref).ToString())
                        New-Item -ItemType Directory -Path $destination -Force -ErrorAction Stop | Out-Null
                    }
                    Copy-Item -LiteralPath $proof -Destination $destination -Force -ErrorAction Stop
                }
                Move-Item -LiteralPath $source -Destination $destination -Force -ErrorAction Stop
                if (Test-Path -LiteralPath $proof -PathType Leaf) { Remove-Item -LiteralPath $proof -ErrorAction Stop }
                $movedOk.Add((Split-Path -Leaf $source))
                Write-RunLog ("Перенесено из inbox: {0}" -f $source)
                # Опустевшие папки inbox (inbox\<дата>) убираются, сам inbox остаётся.
                while ($parent -and ([System.IO.Path]::GetFullPath($parent).TrimEnd('\')).Length -gt $inboxFull.Length -and
                    @(Get-ChildItem -LiteralPath $parent -Force).Count -eq 0) {
                    $next = Split-Path -Parent $parent
                    Remove-Item -LiteralPath $parent -Force
                    $parent = $next
                }
            }
            catch {
                Write-UiStyled -Text ("Не перенёс {0}: {1}" -f (Split-Path -Leaf $source), $_.Exception.Message) -Color 'Yellow'
                Write-RunLog ("Не перенесено из inbox: {0}: {1}" -f $source, $_.Exception.Message)
            }
        }
        if ($movedOk.Count -gt 0) {
            if ($movedOk.Count -le 3) {
                Write-UiStyled -Text ("Из inbox перенесено в папку прогона: {0}" -f ($movedOk.ToArray() -join ', ')) -Color 'DarkGray'
            }
            else {
                Write-UiFold -Title ("Перенесено из inbox в папку прогона ({0})" -f $movedOk.Count) -Summary 'полный список' -Lines $movedOk.ToArray() -Style 'dim' -ConsoleLimit 3
            }
        }
    }
}

}
finally {
    try { Stop-ProcessingBuild } finally { try { Stop-CheckedStateSnapshot } finally { Clear-TestBaseLocks } }
}
if ($useIbcmdMetaIb -and (Get-Command Start-GateMetaIbBackgroundSync -ErrorAction SilentlyContinue)) {
    try {
        if (-not $script:DetectedConfigVersion) {
            foreach ($infoRel in @('selfcheck-before\try1\info.txt', 'selfcheck-before\w1-try1\info.txt', 'selfcheck-after\try1\info.txt', 'selfcheck-after\w1-try1\info.txt')) {
                $infoFile = Join-Path $RunDir $infoRel
                if (-not (Test-Path -LiteralPath $infoFile -PathType Leaf)) { continue }
                foreach ($infoLine in @(Get-Content -LiteralPath $infoFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                    if ($infoLine -match '^\s*config=(.+)$') {
                        $rawCfgVer = $Matches[1].Trim()
                        if ($rawCfgVer -match '(\S+)$') { $script:DetectedConfigVersion = $Matches[1].Trim(); break }
                    }
                }
                if ($script:DetectedConfigVersion) { break }
            }
        }
        $null = Start-GateMetaIbBackgroundSync -RootDir $script:Root -ConfigPath $Config -ConfigVersion $script:DetectedConfigVersion
    }
    catch {
        Write-RunLog ("Фоновое обновление meta-ib не запущено: {0}" -f $_.Exception.Message)
    }
}
Invoke-RunPublish -Stage 'final'
$runOutcome = 'completed'
if ($exitCode -eq 2) { $runOutcome = 'warning' }
elseif ($exitCode -ne 0) { $runOutcome = 'failed' }
Complete-RunTelemetry $runOutcome $exitCode
Clear-ActiveRunMarker
exit $exitCode

#endregion
} while ($false)
if ($UiStopState.Stopping) { throw [OperationCanceledException]::new('остановлено из интерфейса ci.exe') }
