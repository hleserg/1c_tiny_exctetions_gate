#requires -Version 5.1
# Состояние одного запуска deploy.ps1. Время работы идёт по монотонным часам,
# отдельно от двух видов ожидания. Данные окна обслуживания считает сам deploy.ps1.
$script:DeployPipelineState = $null

function Initialize-DeployPipeline {
    $waitHistory = New-Object 'Collections.Generic.List[object]'
    $waitHistory.Add(@{at=0.0; kind=''; operator=0.0; sessions=0.0})
    $script:DeployPipelineState = @{
        beganUtc = [datetime]::UtcNow; clock = [Diagnostics.Stopwatch]::StartNew()
        phase = 'discovery'; nodes = [ordered]@{}
        downtimeActive = $false; downtimeBoundary = 0.0; downtimeSeconds = 0.0
        downtimeWait = @{operator=0.0; sessions=0.0}; waitAtDowntimeStart = $null
        waits = @{operator = 0; sessions = 0}; waitHistory = $waitHistory
        waitKind = ''; lastPublished = -30.0
        historyFile = ''; history = @{}
    }
    $script:UiDeployPipelineActive = $true
}

function Get-DeployPipelineEstimate {
    param([string]$Id, [string]$HistoryTitle)
    $state = $script:DeployPipelineState
    $file = Get-Variable StatFile -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if (-not $file) { return }
    if ($state.historyFile -ne $file) {
        $state.historyFile = $file
        $state.history = @{}
        foreach ($row in @(Read-StatRows)) {
            if ($row.Base -ne $script:StatBase -or $row.Source -ne $script:StatSource -or
                $row.Run -eq $script:StatRun -or $row.Status -ne 'OK' -or
                -not ($row.Fact -gt 0 -and $row.Fact -lt [int]::MaxValue)) { continue }
            if ($script:StatPlatform -and $row.Platform -and $row.Platform -ne $script:StatPlatform) { continue }
            if (-not $state.history.ContainsKey($row.Title)) { $state.history[$row.Title] = New-Object 'Collections.Generic.List[double]' }
            $state.history[$row.Title].Add($row.Fact)
        }
    }
    $key = 'deploy-stage/' + $Id
    if (-not $state.history.ContainsKey($key)) { $key = $HistoryTitle }
    if (-not $key -or -not $state.history.ContainsKey($key)) { return }
    $values = @($state.history[$key] | Select-Object -Last 30 | Sort-Object)
    $median = Get-StatMedian $values
    $confidence = 'low'
    if ($values.Count -ge 3) {
        $deviation = Get-StatMedian @($values | ForEach-Object { [Math]::Abs($_ - $median) })
        if ($deviation -le $median * 0.35) { $confidence = 'medium' }
        if ($values.Count -ge 8 -and $deviation -le $median * 0.15) { $confidence = 'high' }
    }
    return @{seconds = [int][Math]::Ceiling($median); confidence = $confidence}
}

# Накопленные ожидания к заданной секунде. Для живого снимка достаточно последней
# смены состояния. Отложенная граница блокировки может попасть внутрь прежнего ожидания.
function Get-DeployPipelineWaitsAt {
    param($State, [double]$At)
    $i = $State.waitHistory.Count - 1
    while ($i -gt 0 -and $State.waitHistory[$i].at -gt $At) { $i-- }
    $interval = $State.waitHistory[$i]
    $wait = @{operator=$interval.operator; sessions=$interval.sessions}
    if ($interval.kind) { $wait[$interval.kind] += $At - $interval.at }
    return $wait
}

function Get-DeployPipelineTimes {
    param([double]$Wall = $script:DeployPipelineState.clock.Elapsed.TotalSeconds)
    $state = $script:DeployPipelineState
    $wait = Get-DeployPipelineWaitsAt $state $Wall
    $downtime = $state.downtimeSeconds
    $downtimeWait = $state.downtimeWait.Clone()
    if ($state.downtimeActive) {
        $downtime += $Wall - $state.downtimeBoundary
        foreach ($kind in 'operator','sessions') {
            $downtimeWait[$kind] += $wait[$kind] - $state.waitAtDowntimeStart[$kind]
        }
    }
    return @{wall=$Wall; work=($Wall - $wait.operator - $wait.sessions); operator=$wait.operator;
        sessions=$wait.sessions; downtime=$downtime; downtimeWait=$downtimeWait}
}

function Publish-DeployPipeline {
    param([switch]$Heartbeat, [switch]$ShowSteps)
    $state = $script:DeployPipelineState
    if (-not $state -or -not $state.nodes.Count) { return }
    $times = Get-DeployPipelineTimes
    if ($Heartbeat -and $times.wall - $state.lastPublished -lt 15) { return }
    $state.lastPublished = $times.wall
    $eta = 0; $unknown = 0; $done = 0; $rating = 3
    $levels = @('unknown','low','medium','high')
    $newOverruns = New-Object 'Collections.Generic.List[string]'
    $nodes = @(foreach ($node in $state.nodes.Values) {
        if (-not $node.estimate -and -not $node.operatorOnly) { $node.estimate = Get-DeployPipelineEstimate $node.id $node.historyTitle }
        $elapsed = $node.elapsed
        if ($node.status -eq 'active') { $elapsed = [Math]::Max(0.0, $times.work - $node.started) }
        $public = @{id=$node.id; title=$node.title; status=$node.status; elapsedSeconds=[int][Math]::Floor($elapsed)}
        if ($node.estimate) {
            $public.expectedSeconds = $node.estimate.seconds
            # Оценка исчерпана сразу по достижении плана. Сигнал даём один раз при
            # значимом превышении, в том числе если между началом и итогом не было heartbeat.
            $excess = $elapsed - $node.estimate.seconds
            if (-not $node.overdue -and $excess -ge 60 -and $excess -ge (0.2 * $node.estimate.seconds)) {
                $node.overdue = $true
                $newOverruns.Add($node.id)
            }
            if ($node.overdue) { $public.overdue = $true }
        }
        if ($node.status -in @('done','skipped')) { $done++ }
        if ($node.status -in @('active','pending') -and -not $node.operatorOnly) {
            if ($node.estimate -and $node.estimate.seconds -gt $elapsed) {
                $eta += [int][Math]::Ceiling($node.estimate.seconds - $elapsed)
                $rating = [Math]::Min($rating, [Array]::IndexOf($levels, $node.estimate.confidence))
            } else { $unknown++ }
        }
        $public
    })
    if ($unknown -or $state.phase -eq 'finished') { $rating = 0 }
    $snapshot = @{phase=$state.phase; nodes=$nodes; total=$nodes.Count; done=$done
        etaSeconds=$eta; etaUnknown=$unknown; confidence=$levels[$rating]; elapsedSeconds=[int][Math]::Floor($times.wall)
        workSeconds=[int][Math]::Floor([Math]::Max(0.0, $times.work)); downtimeSeconds=[int][Math]::Floor($times.downtime); downtimeActive=$state.downtimeActive
        downtimeOperatorWaitSeconds=[int][Math]::Floor($times.downtimeWait.operator)
        downtimeSessionWaitSeconds=[int][Math]::Floor($times.downtimeWait.sessions)
        operatorWaitSeconds=[int][Math]::Floor($times.operator); sessionWaitSeconds=[int][Math]::Floor($times.sessions); waitKind=$state.waitKind}
    if ($script:UiChannelDir) { Send-UiEvent (@{kind='deployPlan'} + $snapshot) }
    elseif (-not $Heartbeat) {
        if ($ShowSteps) {
            $label = if ($state.phase -eq 'discovery') { 'Предварительный план сверки' } else { 'План выбранного выпуска' }
            Write-Host ($label + ': ' + (($nodes | ForEach-Object { $_.title }) -join ' → '))
        }
        $remaining = Format-UiDuration $eta
        if ($unknown -and -not $eta) { $remaining = "пока неизвестно, этапов без оценки: $unknown" }
        elseif ($unknown) { $remaining = "$remaining по известным этапам, без оценки: $unknown" }
        $wait = ''
        if ($state.waitKind -eq 'operator') { $wait = ' · ожидание оператора' }
        if ($state.waitKind -eq 'sessions') { $wait = ' · ожидание сеансов' }
        if ($state.phase -eq 'finished') {
            $wait = " · ожидание оператора $(Format-UiDuration $times.operator), сеансов $(Format-UiDuration $times.sessions)"
        }
        Write-Host ("План выпуска: {0}/{1}, осталось работы {2}{3}" -f $done, $nodes.Count, $remaining, $wait)
    }
    if ($newOverruns.Count -and -not $script:UiChannelDir) {
        foreach ($item in $nodes) {
            if ($newOverruns.Contains($item.id)) {
                Write-Host ('Дольше прогноза: {0}, факт {1}, оценка {2}' -f $item.title,
                    (Format-UiDuration $item.elapsedSeconds), (Format-UiDuration $item.expectedSeconds)) -ForegroundColor Yellow
            }
        }
    }
    if ($script:UiOperation) {
        if ($newOverruns.Count) { Write-OperationEvent $script:UiOperation 'warn' @{stage='DeployEstimateOverrun';pipeline=$snapshot} }
        else { Write-OperationEvent $script:UiOperation 'step' @{pipeline=$snapshot} }
    }
}

function Set-DeployPipelinePlan {
    param([ValidateSet('discovery','execution')][string]$Phase, [object[]]$Steps)
    $state = $script:DeployPipelineState
    if (-not $state) { return }
    $next = [ordered]@{}
    foreach ($node in $state.nodes.Values) {
        if ($node.status -ne 'pending') { $next[$node.id] = $node }
    }
    foreach ($step in $Steps) {
        $id = [string]$step.id
        if ($id -cnotmatch '^[a-z][a-z0-9_-]{0,95}$') { continue }
        if ($state.nodes.Contains($id)) { $next[$id] = $state.nodes[$id]; continue }
        if ($next.Contains($id)) { continue }
        $historyTitle = ''
        $operatorOnly = $false
        if ($step -is [Collections.IDictionary]) { $operatorOnly = [bool]$step['operatorOnly'] }
        elseif ($step.PSObject.Properties['operatorOnly']) { $operatorOnly = [bool]$step.operatorOnly }
        if ($step -is [Collections.IDictionary]) { $historyTitle = [string]$step['historyTitle'] }
        elseif ($step.PSObject.Properties['historyTitle']) { $historyTitle = [string]$step.historyTitle }
        if (-not $historyTitle) { $historyTitle = [string]$step.title }
        $next[$id] = @{id=$id;title=[string]$step.title;historyTitle=$historyTitle;status='pending'
            started=0.0;elapsed=0.0;estimate=$null;overdue=$false;operatorOnly=$operatorOnly}
    }
    $state.nodes = $next
    $state.phase = $Phase
    Publish-DeployPipeline -ShowSteps
}

function Start-DeployPipelineStep {
    param([string]$Id, [string]$Title)
    $state = $script:DeployPipelineState
    if (-not $state -or $Id -cnotmatch '^[a-z][a-z0-9_-]{0,95}$') { return }
    if (-not $state.nodes.Contains($Id)) {
        if (-not $Title) { return }
        $state.nodes[$Id] = @{id=$Id;title=$Title;historyTitle=$Title;status='pending';started=0.0;elapsed=0.0;estimate=$null;overdue=$false;operatorOnly=$false}
    }
    $node = $state.nodes[$Id]
    if ($node.status -ne 'pending') { return }
    $node.started = (Get-DeployPipelineTimes).work
    $node.status = 'active'
    Publish-DeployPipeline
}

function Complete-DeployPipelineStep {
    param([string]$Id, [ValidateSet('done','skipped','failed')][string]$Status = 'done')
    $state = $script:DeployPipelineState
    if (-not $state -or -not $state.nodes.Contains($Id)) { return }
    $node = $state.nodes[$Id]
    if ($node.status -eq 'active') {
        $node.elapsed = [Math]::Max(0.0, (Get-DeployPipelineTimes).work - $node.started)
        if ($Status -eq 'done' -and -not $node.operatorOnly -and (Get-Variable StatFile -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) {
            Add-StatFact -Title ('deploy-stage/' + $Id) -Seconds ([Math]::Max(1.0, $node.elapsed)) -PipelineStage
        }
    } elseif ($node.status -ne 'pending' -or $Status -ne 'skipped') { return }
    $node.status = $Status
    Publish-DeployPipeline
}

# Отсчёт по границам своей блокировки входа из отчёта deploy.ps1. База может
# быть закрыта как во время работы, так и при ожидании. Простой не вычитается из рабочего ETA.
function Set-DeployPipelineDowntime {
    param([bool]$Active, [datetime]$At = (Get-Date))
    $state = $script:DeployPipelineState
    if (-not $state -or $state.downtimeActive -eq $Active) { return }
    $seconds = ($At.ToUniversalTime() - $state.beganUtc).TotalSeconds
    $boundary = [Math]::Max($state.downtimeBoundary, [Math]::Min($state.clock.Elapsed.TotalSeconds, $seconds))
    if ($Active) {
        $state.waitAtDowntimeStart = Get-DeployPipelineWaitsAt $state $boundary
    } else {
        $times = Get-DeployPipelineTimes -Wall $boundary
        $state.downtimeSeconds = $times.downtime
        $state.downtimeWait = $times.downtimeWait
    }
    $state.downtimeBoundary = $boundary
    $state.downtimeActive = $Active
    Publish-DeployPipeline
}

function Set-DeployPipelineWait {
    param([ValidateSet('operator','sessions')][string]$Kind, [bool]$Active)
    $state = $script:DeployPipelineState
    if (-not $state) { return }
    if ($Active) { $state.waits[$Kind]++ }
    elseif ($state.waits[$Kind] -gt 0) { $state.waits[$Kind]-- }
    $next = ''
    # Вопрос с Poll снимается сам, если пользователи вышли. Пока ждём сеансы, ответ необязателен.
    if ($state.waits.sessions) { $next = 'sessions' } elseif ($state.waits.operator) { $next = 'operator' }
    if ($next -eq $state.waitKind) { return }
    $now = $state.clock.Elapsed.TotalSeconds
    $wait = Get-DeployPipelineWaitsAt $state $now
    $state.waitHistory.Add(@{at=$now; kind=$next; operator=$wait.operator; sessions=$wait.sessions})
    $state.waitKind = $next
    Publish-DeployPipeline
}

function Close-DeployPipeline {
    param([string]$Outcome)
    $state = $script:DeployPipelineState
    if (-not $state) { return }
    $state.clock.Stop()
    $times = Get-DeployPipelineTimes
    foreach ($node in $state.nodes.Values) {
        if ($node.status -eq 'active') {
            $node.elapsed = [Math]::Max(0.0, $times.work - $node.started)
            if ($Outcome -in @('failed','error','fail')) { $node.status = 'failed' } else { $node.status = 'notrun' }
        } elseif ($node.status -eq 'pending') { $node.status = 'notrun' }
    }
    $state.waitKind = ''; $state.phase = 'finished'
    Publish-DeployPipeline
    $script:DeployPipelineState = $null
    $script:UiDeployPipelineActive = $false
}
