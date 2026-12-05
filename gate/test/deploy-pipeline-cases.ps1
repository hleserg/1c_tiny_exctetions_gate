#requires -Version 5.1
# Отдельная область скрипта для часов и состояния остановки UI. Вызывается штатным test/tests.ps1.
param([Parameter(Mandatory)][ValidateSet('overrun','history','overlap')][string]$Case)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ciRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $ciRoot 'stats.ps1')
. (Join-Path $ciRoot 'ui.ps1')
. (Join-Path $ciRoot 'deploy-pipeline.ps1')

function Check {
    param([bool]$Condition, [string]$Text)
    if (-not $Condition) { throw $Text }
}

if ($Case -eq 'overlap') {
    $script:UiChannelDir = 'fixture'
    function Send-UiEvent { param($Data) $script:lastPipelineEvent = $Data }
    function Check-Overlap {
        param([int]$Downtime, [int]$Operator, [int]$Sessions)
        $frame = $script:lastPipelineEvent
        Check ($frame.ContainsKey('downtimeOperatorWaitSeconds') -and $frame.ContainsKey('downtimeSessionWaitSeconds')) 'В снимке отсутствует пересечение простоя с ожиданием'
        Check ($frame.downtimeSeconds -eq $Downtime -and $frame.downtimeOperatorWaitSeconds -is [int] -and
            $frame.downtimeSessionWaitSeconds -is [int] -and $frame.downtimeOperatorWaitSeconds -eq $Operator -and
            $frame.downtimeSessionWaitSeconds -eq $Sessions) ("В {0} с ожидались простой {1}, ответ {2}, сеансы {3}" -f $frame.elapsedSeconds, $Downtime, $Operator, $Sessions)
    }
    Initialize-DeployPipeline
    $clock = [pscustomobject]@{Elapsed=[TimeSpan]::Zero}
    $clock | Add-Member ScriptMethod Stop {}
    $script:DeployPipelineState.clock = $clock
    $epoch = $script:DeployPipelineState.beganUtc
    Set-DeployPipelinePlan execution @(@{id='check';title='Проверка'})
    Check-Overlap 0 0 0

    # Оператор ждёт с 10-й по 50-ю секунду. Ожидание сеансов 20–40 имеет приоритет.
    $clock.Elapsed = [TimeSpan]::FromSeconds(10)
    Set-DeployPipelineWait operator $true
    Set-DeployPipelineWait operator $true
    $clock.Elapsed = [TimeSpan]::FromSeconds(20)
    Set-DeployPipelineWait sessions $true
    $clock.Elapsed = [TimeSpan]::FromSeconds(30)
    Set-DeployPipelineWait operator $false
    $clock.Elapsed = [TimeSpan]::FromSeconds(40)
    Set-DeployPipelineWait sessions $false
    $clock.Elapsed = [TimeSpan]::FromSeconds(50)
    Set-DeployPipelineWait operator $false

    # Границы [15,65] приходят позже и попадают внутрь уже завершённых ожиданий.
    $clock.Elapsed = [TimeSpan]::FromSeconds(55)
    Set-DeployPipelineDowntime $true -At $epoch.AddSeconds(15)
    Check-Overlap 40 15 20
    $clock.Elapsed = [TimeSpan]::FromSeconds(60)
    Set-DeployPipelineWait sessions $true
    $clock.Elapsed = [TimeSpan]::FromSeconds(70)
    Set-DeployPipelineWait operator $true
    $clock.Elapsed = [TimeSpan]::FromSeconds(75)
    Set-DeployPipelineWait sessions $false
    $clock.Elapsed = [TimeSpan]::FromSeconds(80)
    Publish-DeployPipeline
    Check-Overlap 65 20 35
    $clock.Elapsed = [TimeSpan]::FromSeconds(85)
    Set-DeployPipelineDowntime $false -At $epoch.AddSeconds(65)
    Check-Overlap 50 15 25
    $clock.Elapsed = [TimeSpan]::FromSeconds(90)
    Set-DeployPipelineWait operator $false
    Check-Overlap 50 15 25

    # Второй запрет пересекает хвост прошлого ожидания и остаётся активным в итоге.
    $clock.Elapsed = [TimeSpan]::FromSeconds(95)
    Set-DeployPipelineDowntime $true -At $epoch.AddSeconds(88)
    Check-Overlap 57 17 25
    $clock.Elapsed = [TimeSpan]::FromSeconds(96)
    Set-DeployPipelineWait operator $true
    $clock.Elapsed = [TimeSpan]::FromSeconds(100)
    Close-DeployPipeline completed
    Check-Overlap 62 21 25
    $frame = $script:lastPipelineEvent
    Check ($frame.phase -eq 'finished' -and $frame.downtimeActive -and $frame.waitKind -eq '' -and
        $frame.elapsedSeconds -eq 100 -and $frame.operatorWaitSeconds -eq 39 -and $frame.sessionWaitSeconds -eq 35 -and
        $frame.workSeconds -eq 26) 'Финальные итоги должны сохранить пересечение и всё календарное время'
    return
}

if ($Case -eq 'overrun') {
    $script:UiChannelDir = 'fixture'
    $script:UiOperation = [pscustomobject]@{}
    function Send-UiEvent { param($Data) $script:lastPipelineEvent = $Data }
    function Write-OperationEvent {
        param($Operation,$Event,$Fields)
        if ($Event -eq 'warn') { $script:overrunEvents.Add($Fields) }
    }
    $script:overrunEvents = New-Object 'Collections.Generic.List[object]'
    $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    try {
        Initialize-Stats -Dir $dir -Source deploy -Base fixture -Run old
        foreach ($step in @(@('export-processings-prod',467),@('dump-temp',26),@('apply',193),@('report',20))) {
            Add-StatFact -Title ('deploy-stage/' + $step[0]) -Seconds $step[1] -PipelineStage
        }
        Set-StatRun current
        Initialize-DeployPipeline
        $clock = [pscustomobject]@{Elapsed=[TimeSpan]::Zero}
        $clock | Add-Member ScriptMethod Stop {}
        $script:DeployPipelineState.clock = $clock
        $epoch = $script:DeployPipelineState.beganUtc
        Set-DeployPipelinePlan discovery @(@{id='export-processings-prod';title='Выгрузка обработок'})
        Start-DeployPipelineStep export-processings-prod
        $clock.Elapsed = [TimeSpan]::FromSeconds(467)
        Publish-DeployPipeline
        Check ($script:lastPipelineEvent.etaUnknown -eq 1 -and $script:overrunEvents.Count -eq 0) 'В 7:47 остаток исчерпан, существенного превышения ещё нет'
        $clock.Elapsed = [TimeSpan]::FromSeconds(575)
        Complete-DeployPipelineStep export-processings-prod
        Check ($script:overrunEvents.Count -eq 1 -and $script:lastPipelineEvent.nodes[0].overdue) 'При 9:35 вместо 7:47 нужен один сигнал даже без промежуточного замера'
        Set-DeployPipelinePlan execution @(@{id='dump-temp';title='Выгрузка расширения'},@{id='apply';title='Обновление конфигурации'},@{id='report';title='Итог'})
        Start-DeployPipelineStep dump-temp
        $clock.Elapsed = [TimeSpan]::FromSeconds(770)
        Publish-DeployPipeline
        Check ($script:lastPipelineEvent.etaUnknown -eq 1 -and $script:lastPipelineEvent.etaSeconds -eq 213 -and $script:overrunEvents.Count -eq 2) 'При 3:15 вместо 0:26 известен остаток только следующих этапов'
        Complete-DeployPipelineStep dump-temp
        # Дополнительные ожидания задаём в фикстуре отдельно от длительностей наблюдавшегося выпуска.
        Set-DeployPipelineWait operator $true
        $clock.Elapsed = [TimeSpan]::FromSeconds(830)
        Set-DeployPipelineWait operator $false
        Set-DeployPipelineWait sessions $true
        $clock.Elapsed = [TimeSpan]::FromSeconds(860)
        Set-DeployPipelineWait sessions $false
        $clock.Elapsed = [TimeSpan]::FromSeconds(1005)
        Set-DeployPipelineDowntime $true -At $epoch.AddSeconds(1000)
        Start-DeployPipelineStep apply
        $clock.Elapsed = [TimeSpan]::FromSeconds(1198)
        Publish-DeployPipeline
        Check ($script:lastPipelineEvent.etaSeconds -eq 20 -and $script:lastPipelineEvent.etaUnknown -eq 1) 'При 3:13 остаток активной загрузки неизвестен'
        $clock.Elapsed = [TimeSpan]::FromSeconds(2592)
        Publish-DeployPipeline
        $actual = $script:lastPipelineEvent.nodes[2]
        Check ($actual.expectedSeconds -eq 193 -and $actual.elapsedSeconds -eq 1587 -and $actual.overdue -and
            $script:lastPipelineEvent.etaUnknown -eq 1 -and $script:lastPipelineEvent.etaSeconds -eq 20) 'Снимок отличает превышение 26:27 от известных следующих этапов'
        Complete-DeployPipelineStep apply
        $clock.Elapsed = [TimeSpan]::FromSeconds(3984)
        Set-DeployPipelineDowntime $false -At $epoch.AddSeconds(3983)
        Start-DeployPipelineStep report
        $clock.Elapsed = [TimeSpan]::FromSeconds(4004)
        Complete-DeployPipelineStep report
        $clock.Elapsed = [TimeSpan]::FromSeconds(5245)
        Close-DeployPipeline completed
        $end = $script:lastPipelineEvent
        Check ($end.elapsedSeconds -eq 5245 -and $end.downtimeSeconds -eq 2983 -and -not $end.downtimeActive -and
            $end.operatorWaitSeconds -eq 60 -and $end.sessionWaitSeconds -eq 30 -and $end.workSeconds -eq 5155) 'Простой 49:43 пересекается с работой и не вычитается второй раз'
        Check ($script:overrunEvents.Count -eq 3 -and @($script:overrunEvents | Where-Object stage -ne 'DeployEstimateOverrun').Count -eq 0 -and
            $end.done -eq 4 -and $end.phase -eq 'finished') 'Сигналы о времени не повторяются и не превращают успешные этапы в ошибку'
    } finally { if (Test-Path $dir) { Remove-Item -LiteralPath $dir -Recurse -Force } }
}

if ($Case -eq 'history') {
    $script:UiChannelDir = 'fake'
    $script:UiOperation = $null
    function Send-UiEvent { param($Data) $script:lastPipelineEvent = $Data }
    $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    try {
        Initialize-Stats -Dir $dir -Source 'deploy' -Base 'fixture' -Run 'previous'
        foreach ($fact in @(10, 12, 14)) { Add-StatFact -Title 'deploy-stage/inspect' -Seconds $fact -PipelineStage }
        Add-StatFact -Title 'deploy-stage/inspect' -Seconds 600 -Status 'FAIL' -PipelineStage
        Add-StatFact -Title 'Сохранить копию' -Seconds 45
        Set-StatRun 'current'
        Initialize-DeployPipeline
        # Управляем часами, не замедляя тест ожиданиями.
        $clock = [pscustomobject]@{Elapsed=[TimeSpan]::Zero}
        $clock | Add-Member ScriptMethod Stop {}
        $script:DeployPipelineState.clock = $clock
        Set-DeployPipelinePlan discovery @(@{id='inspect';title='Сверка'})
        Check ($script:lastPipelineEvent.etaSeconds -eq 12 -and $script:lastPipelineEvent.confidence -eq 'medium') 'Оценка по успешной истории'
        Start-DeployPipelineStep inspect
        $clock.Elapsed = [TimeSpan]::FromSeconds(3)
        Set-DeployPipelineWait sessions $true
        $clock.Elapsed = [TimeSpan]::FromSeconds(8)
        Set-DeployPipelineWait operator $true
        $clock.Elapsed = [TimeSpan]::FromSeconds(12)
        Set-DeployPipelineWait sessions $false
        $clock.Elapsed = [TimeSpan]::FromSeconds(19)
        Set-DeployPipelineWait operator $false
        Check ($script:lastPipelineEvent.etaSeconds -eq 9 -and $script:lastPipelineEvent.sessionWaitSeconds -eq 9 -and $script:lastPipelineEvent.operatorWaitSeconds -eq 7) 'Ожидание должно замораживать оценку и учитываться один раз'
        Complete-DeployPipelineStep inspect
        Set-DeployPipelinePlan execution @(@{id='backup';title='Копия';historyTitle='Сохранить копию'},@{id='check';title='Сверка'},@{id='check';title='Сверка'})
        Check ($script:lastPipelineEvent.done -eq 1 -and $script:lastPipelineEvent.total -eq 3 -and $script:lastPipelineEvent.etaSeconds -eq 45 -and $script:lastPipelineEvent.etaUnknown -eq 1) 'Уточнение плана сохраняет сделанное и отличает неизвестное от нуля'
        Start-DeployPipelineStep backup
        $clock.Elapsed = [TimeSpan]::FromSeconds(69)
        Publish-DeployPipeline -Heartbeat
        Check ($script:lastPipelineEvent.etaUnknown -eq 2) 'При превышении оценки оставшаяся длительность неизвестна'
        Complete-DeployPipelineStep backup
        Complete-DeployPipelineStep backup
        Start-DeployPipelineStep recovery 'Возврат из копии'
        Close-DeployPipeline failed
        Close-DeployPipeline failed
        Check ($script:lastPipelineEvent.phase -eq 'finished' -and $script:lastPipelineEvent.nodes[2].status -eq 'notrun' -and $script:lastPipelineEvent.nodes[3].status -eq 'failed') 'Окончание при ошибке сохраняет незапущенный шаг и динамическую восстановительную операцию'
        $facts = @(Read-StatRows | Where-Object { $_.Run -eq 'current' -and $_.Kind -eq 'deploy-stage' })
        Check ($facts.Count -eq 2 -and @($facts | Where-Object { $_.Title -eq 'deploy-stage/inspect' -and $_.Fact -eq 3 }).Count -eq 1 -and
            @($facts | Where-Object { $_.Title -eq 'deploy-stage/backup' -and $_.Fact -eq 50 }).Count -eq 1) 'В историю записывается только работа, один раз'
        Set-StatRun 'next'
        Initialize-DeployPipeline
        Set-DeployPipelinePlan execution @(@{id='backup';title='Другое название';historyTitle='Сохранить копию'},
            @{id='confirm-base';title='Имя базы';operatorOnly=$true})
        Check ($script:lastPipelineEvent.etaSeconds -eq 50 -and $script:lastPipelineEvent.etaUnknown -eq 0 -and
            $script:lastPipelineEvent.confidence -eq 'low' -and $script:lastPipelineEvent.done -eq 0) 'Следующий выпуск использует длительность стабильного ID и исключает ожидание имени'
        Close-DeployPipeline cancelled
    } finally { if (Test-Path $dir) { Remove-Item -LiteralPath $dir -Recurse -Force } }
}
