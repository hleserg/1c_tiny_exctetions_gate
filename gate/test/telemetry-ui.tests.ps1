#requires -Version 5.1

@{
    Name = 'telemetry-ui-channel'
    Text = 'Канал ci.exe фиксирует ход шага и пару ожидание/ответ, исключает данные из заголовков, сеансов и ввода.'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        $fixture = @'
param([string]$UiChannel)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'operations.ps1')
$dir = [IO.Directory]::CreateDirectory((Join-Path $PSScriptRoot 'events'))
$GateOperation = [pscustomobject]@{Dir=$dir.FullName;Name='run';Next=0;LastTitle='';FinalStatus=''}
. (Join-Path $PSScriptRoot 'ui.ps1')
Initialize-Ui -Channel $UiChannel
function Get-RunRemainingSeconds { return [pscustomobject]@{Seconds=60;Unknown=1} }
$GateOperation | Add-Member -NotePropertyName TelemetryExtensionNames -NotePropertyValue @('Модуль_А','Модуль_Б','PRIVATE-path','test@example.test')
$title = 'Загрузить Модуль_Б'
Send-UiPlan @('Выгрузить Модуль_А из PRIVATE-db',$title,'Загрузить Модуль_Б_extra','Загрузить PRIVATE-path','Загрузить test@example.test')
Write-UiTelemetryLog $GateOperation 'Проверяю, не правили ли PRIVATE-db после прошлой загрузки: PRIVATE-meta'
Write-UiTelemetryLog $GateOperation 'Проверяю, не правили ли PRIVATE-db после прошлой загрузки: PRIVATE-meta2'
Write-UiTelemetryLog $GateOperation 'PRIVATE-noise'
Write-UiTelemetryLog $GateOperation 'Подготовка записана: PRIVATE-path'
Write-UiTelemetryLog $GateOperation 'Откат к состоянию до PRIVATE-date: PRIVATE-extensions'
Write-UiProgress $title 2 45 3 7 'PRIVATE-detail'
Write-UiProgress $title 3 45 4 7 'PRIVATE-next'
Write-UiOperationResult $title WARN 5 'PRIVATE-error'
Write-UiOperationResult $title FAIL 6 'PRIVATE-error'
$choice = Read-UiChoice 'Открыт конфигуратор PRIVATE-db' @('x','y') @('PRIVATE-item','Отмена') -SessionLines @('PRIVATE-session')
if ($choice -ne 'x') { throw 'нарушен выбор из списка' }
$many = Select-UiMany 'PRIVATE-header' @('PRIVATE-name1','PRIVATE-name2')
if (@($many).Count -ne 2) { throw 'нарушен множественный выбор' }
if (-not (Confirm-Ui 'PRIVATE-confirm' 'PRIVATE-yes' 'PRIVATE-no')) { throw 'нарушено подтверждение' }
$value = Read-UiText 'PRIVATE-password-prompt' -Default 'PRIVATE-default' -Secret -CancelAsNull
if ($value -cne 'PRIVATE-answer') { throw 'нарушен ввод пароля' }
$value = Read-UiText 'PRIVATE-cancel' -CancelAsNull
if ($null -ne $value) { throw 'нарушена отмена' }
Show-UiPager -Header 'PRIVATE-view' -Lines @('PRIVATE-line')
$auto = Read-UiChoice 'PRIVATE-poll' @('1') @('PRIVATE-choice') -Poll { 'PRIVATE-auto' }
if ($auto -cne 'PRIVATE-auto') { throw 'нарушено автоматическое закрытие' }
# stop поступает уже после открытия вопроса, как при q в ci.exe.
try {
    $null = Read-UiChoice 'PRIVATE-stop' @('1') @('PRIVATE-choice') -Poll {
        [IO.File]::WriteAllText((Join-Path $UiChannel 'stop'),'1')
        return ''
    }
    throw 'остановка не произошла'
} catch [OperationCanceledException] {}
'@
        [IO.File]::WriteAllText((Join-Path $sb 'telemetry-dialog.ps1'), $fixture, $utf8Bom)
        $r = Invoke-Script -Sandbox $sb -Script 'telemetry-dialog.ps1' -Answers @(
            @{Kind='one';Index=0}, @{Kind='many';Indexes=@(0,1)}, @{Kind='confirm';Yes=$true},
            @{Kind='text';Text='PRIVATE-answer'}, @{Kind='text';Cancel=$true}, @{Kind='one';Wait=$true}, @{Kind='one';Wait=$true})
        Check ($r.ExitCode -eq 0 -and -not $r.TimedOut -and $r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0) ('нарушен протокол канала: ' + ($r.Stderr -join ' '))
        $rows = @(Get-ChildItem -LiteralPath (Join-Path $sb 'events') -Filter '*.json' | Sort-Object Name | ForEach-Object { [IO.File]::ReadAllText($_.FullName) })
        Check (($rows -join '') -notmatch 'PRIVATE-') 'в телеметрии есть данные из произвольного текста'
        $events = @($rows | ForEach-Object { $_ | ConvertFrom-Json })
        $log = @($events | Where-Object event -eq 'log')
        Check (($log.category -join ',') -ceq 'git-compare,prepare-saved,rollback' -and $log[0].message -match 'Git' -and
            $log[1].message -match 'сохранено' -and $log[2].message -match 'откат') 'журнал импорта, подготовки или отката не содержит ожидаемых отметок'
        $plan = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'planned' })
        Check ($plan.Count -eq 1 -and $plan[0].total -eq 5 -and
            ($plan[0].steps -join '|') -ceq 'Выгрузка расширения (Модуль_А)|Загрузка расширения (Модуль_Б)|Загрузка расширения|Загрузка расширения|Загрузка расширения') 'план не содержит обезличенного списка шагов'
        $progress = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'running' })
        Check ($progress.Count -eq 1 -and $progress[0].step -eq 2 -and $progress[0].total -eq 5 -and $progress[0].done -eq 3 -and $progress[0].unitsTotal -eq 7 -and
            $progress[0].elapsedSeconds -eq 2 -and $progress[0].etaSeconds -eq 60 -and $progress[0].etaUnknown -eq 1) 'позиция, счётчики, время, ETA или ограничение частоты записей неверны'
        Check (@($events | Where-Object { $_.event -eq 'warn' }).Count -eq 1 -and @($events | Where-Object { $_.event -eq 'fail' }).Count -eq 1) 'нет отдельных событий WARN/FAIL'
        $waits = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'waitingForOperator' })
        $ends = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'resumed' })
        Check ($waits.Count -eq 8 -and $ends.Count -eq 8) 'для одного из вопросов потерялось открытие или закрытие'
        Check (@($waits.waitId | Select-Object -Unique).Count -eq 8) 'идентификаторы вопросов повторяются'
        for ($i=0; $i -lt $ends.Count; $i++) {
            Check ($waits[$i].waitId -ceq $ends[$i].waitId -and $ends[$i].elapsedSeconds -ge 0) 'закрытие не связано с открытием'
        }
        Check ($waits[0].question -match 'Конфигуратор' -and ($waits[0].options -join ',') -ceq 'Пункт 1,Отмена' -and
            $waits[3].question -match 'секретное' -and $waits[3].options.Count -eq 0) 'вопрос и варианты не распознаются'
        Check (($ends.answer -join ',') -ceq 'answered,answered,answered,answered,cancelled,closed,automatic,interrupted') 'причины закрытия ожиданий неверны'
        Check (($ends[0].selected -join ',') -ceq '0' -and ($ends[1].selected -join ',') -ceq '0,1' -and
            ($ends[2].selected -join ',') -ceq '0' -and $ends[3].selected.Count -eq 0) 'выбор оператора не соответствует индексам вариантов'
    }
}

@{
    Name = 'telemetry-ui-console'
    Text = 'Без ci.exe прогресс и ожидание попадают в тот же журнал. Ошибка чтения закрывает вопрос.'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        $dir = [IO.Directory]::CreateDirectory((Join-Path $sb 'events'))
        $GateOperation = [pscustomobject]@{Dir=$dir.FullName;Name='run';Next=0;LastTitle='';FinalStatus=''}
        . (Join-Path $sb 'operations.ps1')
        . (Join-Path $sb 'ui.ps1')
        $script:UiAnimate = $false
        Send-UiPlan @('Подготовка базы')
        Write-UiProgress 'Подготовка базы' 0
        function Read-Host { return 'PRIVATE-console-input' }
        $value = Read-UiText 'PRIVATE-question' -Default 'PRIVATE-default'
        Check ($value -ceq 'PRIVATE-console-input') 'значение при консольном вводе изменилось'
        function Read-Host { throw 'PRIVATE-terminal-error' }
        $failed = $false
        try { $null = Read-UiText 'PRIVATE-question' } catch { $failed = $true }
        Check $failed 'ошибка ввода не дошла до вызывающей стороны'
        $rows = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.json' | Sort-Object Name | ForEach-Object { [IO.File]::ReadAllText($_.FullName) })
        Check (($rows -join '') -notmatch 'PRIVATE-') 'значение консольного ввода попало в телеметрию'
        $events = @($rows | ForEach-Object { $_ | ConvertFrom-Json })
        Check (($events.status -join ',') -ceq 'planned,running,waitingForOperator,resumed,waitingForOperator,resumed') 'неполная последовательность событий консольного запуска'
        $ends = @($events | Where-Object { $_.status -eq 'resumed' })
        Check (($ends.answer -join ',') -ceq 'answered,interrupted') 'причины окончания ожидания в консоли неверны'
    }
}

@{
    Name = 'telemetry-ui-stage-and-diagnostic'
    Text = 'Get-UiTelemetryStage различает новые шаги, а Write-UiTelemetryResult передаёт diagnostic без утечки $Problem'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        $dir = [IO.Directory]::CreateDirectory((Join-Path $sb 'events'))
        $GateOperation = [pscustomobject]@{Dir=$dir.FullName;Name='run';Next=0;LastTitle='';FinalStatus='';TelemetryExtensionNames=@('Модуль_А')}
        . (Join-Path $sb 'operations.ps1')
        . (Join-Path $sb 'ui.ps1')
        $expected = @{
            'Обмены: до и после' = 'Обмены: до и после'
            'Время ключевых операций' = 'Время ключевых операций'
            'Зависимости действий' = 'Зависимости действий'
            'История загрузок' = 'История загрузок'
            'Проверки конфигуратором' = 'Проверки конфигуратором'
            'Остальные проверки конфигуратором' = 'Остальные проверки конфигуратором'
            'Сборка обработок гейта' = 'Сборка обработок гейта'
            'Проверить копию Модуль_А' = 'Проверка резервной копии'
            'Тесты: выгрузить Тесты' = 'Выгрузка тестов'
        }
        foreach ($inputTitle in $expected.Keys) {
            $actual = Get-UiTelemetryStage $inputTitle
            Check ($actual -ceq $expected[$inputTitle]) ("для '$inputTitle' ждали '$($expected[$inputTitle])', получили '$actual'")
        }
        $diag = @{ kind='exchange'; code='broken'; counts=@{ broken=1 }; items=@('Бухгалтерия|Документ.Пример|11111111-2222-3333-4444-555555555555') }
        Write-UiTelemetryResult -Title 'Обмены: до и после' -Status 'FAIL' -Seconds 3 -Diagnostic $diag
        Write-UiOperationResult -Title 'Время ключевых операций' -Status 'WARN' -Seconds 2 -Problem 'PRIVATE-problem-text'
        $rows = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.json' | Sort-Object Name | ForEach-Object { [IO.File]::ReadAllText($_.FullName) })
        Check (($rows -join '') -notmatch 'PRIVATE-problem-text') 'текст $Problem утек в телеметрию'
        $events = @($rows | ForEach-Object { $_ | ConvertFrom-Json })
        $failEv = @($events | Where-Object event -eq 'fail')
        Check ($failEv.Count -eq 1 -and $failEv[0].title -ceq 'Обмены: до и после' -and $failEv[0].diagnostic.code -ceq 'broken') 'Write-UiTelemetryResult потерял заголовок или diagnostic'
    }
}
