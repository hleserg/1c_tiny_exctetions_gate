#requires -Version 5.1
@{
    Name = 'telemetry-sender'
    Text = 'Начало, безопасный пакет, ожидание без новых строк, ответ, обрыв после потери связи и повтор без дублей'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext';PublishOperations=$false}
        $testProfile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $testProfile
        $gh = Get-FakeGh $sb
        $main = (Get-GhHead $gh 'main').Sha
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $testProfile 'run' -LocalOnly
        $id = Split-Path -Leaf $op.Dir
        $path = 'operations/' + $id + '/'
        $route = Get-OperationRoute $settings
        $spool = Get-OperationRoot $settings
        $secrets = Get-PublishSecrets $settings ''
        $first = Read-OperationQueue $spool $route $secrets $false
        Check ($first.Active -and $first.Files.Count -eq 1) 'ожидаем первый пакет сразу после запуска'
        Send-OperationBatch $gh 'gate-runs' $first
        $firstHead = (Get-GhHead $gh 'gate-runs').Sha
        $firstTree = Get-GhFiles $gh $firstHead
        Check ($firstTree.ContainsKey($path + '00000-start.json') -and $firstTree.ContainsKey($path+'status.md')) 'нет первого события и состояния для оператора'
        Check (@($firstTree.Keys | Where-Object { $_ -like 'operations/by-date/*' }).Count -eq 1) 'новую операцию нельзя найти по дате'
        $waitId = [guid]::NewGuid().ToString('N')
        $run = '20000101-130405'
        Write-OperationEvent $op 'step' @{title='Проверка'; step=1;total=2; run=$run;etaSeconds=13;etaUnknown=1;stepEtaSeconds=3}
        Write-OperationEvent $op 'log' @{message='Pwd=hidden-secret';Base='secret-base';user='private-person';summary='private-text'}
        Write-OperationEvent $op 'warn' @{message='tok-git'}
        Write-OperationEvent $op 'step' @{status='waitingForOperator';waitId=$waitId;questionKind='one';question='Продолжить?';options=@('Да','Нет')}
        $second = Read-OperationQueue $spool $route $secrets $false
        Check ($second.Files.Count -eq 4) 'события не накопились одним пакетом'
        $blocked = & {
            function Set-GhBranch { throw 'подставной конфликт ссылки' }
            try { Send-OperationBatch $gh 'gate-runs' $second; return $false } catch { return $true }
        }
        Check ($blocked -and (Get-GhHead $gh 'gate-runs').Sha -eq $firstHead) 'конфликт ссылки не сохранил прежнее состояние'
        Check ([IO.File]::Exists($second.Files[0])) 'непринятый пакет отмечен отправленным'
        Send-OperationBatch $gh 'gate-runs' $second
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $state = $utf8.GetString((Get-GhBlob $gh $tree[$path+'status.json'])) | ConvertFrom-Json
        Check ($state.status -eq 'waitingForOperator' -and $state.wait.waitId -eq $waitId -and $state.wait.options.Count -eq 2) 'не опубликован вопрос с вариантами'
        Check ($state.etaSeconds -eq 13 -and $state.etaUnknown -eq 1 -and $state.stepEtaSeconds -eq 3) 'не переданы частичные оценки времени'
        $live = $utf8.GetString((Get-GhBlob $gh $tree[('live/'+$run+'.txt')]))
        Check ($live.Contains('Продолжить?') -and $live.Contains('Нет') -and $live.Contains('1/2')) 'человекочитаемый журнал потерял вопрос или прогресс'
        foreach ($file in @(Get-ChildItem $op.Dir -Filter '*.json*')) {
            Check (-not ([IO.File]::ReadAllText($file.FullName) -match 'hidden-secret|secret-base|private-person|private-text|tok-git')) 'чувствительный текст попал на диск'
        }
        foreach ($key in $tree.Keys) {
            Check (-not ($utf8.GetString((Get-GhBlob $gh $tree[$key])) -match 'hidden-secret|secret-base|private-person|private-text|tok-git')) 'чувствительный текст попал в Git'
        }
        $quiet = Read-OperationQueue $spool $route $secrets $false
        Check ($quiet.Changes.Count -eq 0) 'пустой опрос создал коммит'
        $checkpoint = Join-Path $op.Dir 'status.checkpoint'
        $state.heartbeatAt = [DateTimeOffset]::UtcNow.AddMinutes(-2).ToString('o')
        Save-GateReportJson $checkpoint $state
        $heartbeat = Read-OperationQueue $spool $route $secrets $false
        Check ($heartbeat.Active -and $heartbeat.Files.Count -eq 0 -and $heartbeat.Changes.Count -gt 0) 'нет heartbeat при живом молчащем процессе'
        Send-OperationBatch $gh 'gate-runs' $heartbeat
        $fresh = Get-OperationSnapshot (Get-Item $op.Dir)
        Check ($fresh.status -eq 'waitingForOperator' -and $fresh.lastSeq -eq 4 -and [DateTimeOffset]$fresh.heartbeatAt -gt [DateTimeOffset]$state.heartbeatAt) 'heartbeat сбросил вопрос или создал ложный шаг'
        Write-OperationEvent $op 'step' @{status='resumed';waitId=$waitId;answer='answered';selected=@(1)}
        Write-OperationEvent $op 'fail' @{title='Проверка';status='failed'}
        Write-OperationEvent $op 'step' @{status='waitingForOperator';waitId=$waitId;question='Повторить?';options=@('Да','Нет')}
        [IO.File]::WriteAllText((Join-Path $op.Dir 'pid.txt'), '0|2000-01-01')
        $foreign = Read-OperationQueue $spool 'other/repo|gate-runs' $secrets $false
        Check ($foreign.Changes.Count -eq 0) 'профиль другой площадки подобрал очередь'
        $oldFake = $env:CI_FAKE_GITHUB
        try {
            $env:CI_FAKE_GITHUB = Join-Path $sb 'fake-github'
            & (Join-Path $sb 'publish.ps1') -WatchOperations -Config $testProfile
            $finalHead = (Get-GhHead $gh 'gate-runs').Sha
            & (Join-Path $sb 'publish.ps1') -WatchOperations -Config $testProfile
        } finally { $env:CI_FAKE_GITHUB = $oldFake }
        $tree = Get-GhFiles $gh $finalHead
        $final = $utf8.GetString((Get-GhBlob $gh $tree[$path+'status.json'])) | ConvertFrom-Json
        Check ($final.status -eq 'interrupted' -and $final.lastSeq -eq 9 -and -not $final.wait -and $final.lastClosedWait.waitId -eq $waitId) 'не восстановлен обрыв во время ожидания'
        Check ($tree.ContainsKey($path+'00008-crash.json') -and $tree.ContainsKey($path+'00003-warn.json') -and $tree.ContainsKey($path+'00006-fail.json')) 'нет отдельных событий для контроля ошибок'
        Check ((Get-GhHead $gh 'gate-runs').Sha -eq $finalHead -and (Get-GhHead $gh 'main').Sha -eq $main) 'досылка продублировала события или затронула main'
    }
}

@{
    Name = 'telemetry-sender-backoff'
    Text = 'Фоновый отправитель повторяет пакет после сетевой ошибки и выжидает ограничение GitHub'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext'}
        $testProfile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $testProfile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $testProfile 'update-gate' -LocalOnly
        Write-OperationEvent $op 'finish' @{status='updated';exitCode=10}
        $oldFake = $env:CI_FAKE_GITHUB
        $oldGetHead = (Get-Command Get-GhHead).ScriptBlock
        $probe = @{attempts=0; sleeps=@()}
        try {
            $env:CI_FAKE_GITHUB = Join-Path $sb 'fake-github'
            & {
                function Get-GhHead {
                    param($Gh, $Branch)
                    $probe.attempts++
                    if ($probe.attempts -eq 1) { throw 'недоступна сеть' }
                    if ($probe.attempts -eq 2) {
                        $limited = [Exception]::new('ограничение частоты запросов')
                        $limited.Data['RetryAfterSeconds'] = 71
                        throw $limited
                    }
                    & $oldGetHead $Gh $Branch
                }
                function Start-Sleep { param($Seconds); $probe.sleeps += [int]$Seconds }
                Watch-GateOperations $settings
            }
        } finally { $env:CI_FAKE_GITHUB = $oldFake }
        Check ($probe.attempts -eq 3 -and ($probe.sleeps -join ',') -eq '2,71') 'отправитель не учёл backoff и время повторного запроса GitHub'
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $prefix = 'operations/' + (Split-Path -Leaf $op.Dir) + '/'
        $final = $utf8.GetString((Get-GhBlob $gh $tree[$prefix+'status.json'])) | ConvertFrom-Json
        Check ($final.status -eq 'completed' -and $final.outcome -eq 'updated' -and $final.exitCode -eq 10) 'код перезапуска обновлённого гейта принят за ошибку'
        Check ($tree.ContainsKey($prefix+'00001-finish.json') -and [IO.File]::Exists((Join-Path $op.Dir 'finished.sent'))) 'после восстановления связи потерялся итог'
    }
}

@{
    Name = 'telemetry-sender-routes'
    Text = 'Профили с общей DeployDir разбирают свои очереди и историю, старая очередь привязана к основному профилю'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{PublishOperations=$true;RunFilesRepo='owner/ext'}
        $profileFile = Join-Path $sb 'config.psd1'
        $first = Import-PowerShellDataFile $profileFile
        $other = $first.Clone()
        $other.RunFilesRepo = 'owner/other'
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $spool = Get-OperationRoot $first
        [void][IO.Directory]::CreateDirectory($spool)
        $firstRoute = Get-OperationRoute $first
        $otherRoute = Get-OperationRoute $other
        Check (-not (Test-OperationLegacyRoute $spool $otherRoute)) 'чужой профиль перехватил необозначенную очередь'
        Check (Test-OperationLegacyRoute $spool $firstRoute) 'основной профиль утратил доступ к очереди старых версий'
        $oldRun = '20010101-010203'
        $newRun = '20020101-010203'
        foreach ($run in $oldRun,$newRun) {
            $dir = Join-Path (Split-Path -Parent $spool) $run
            [void][IO.Directory]::CreateDirectory($dir)
            [IO.File]::WriteAllText((Join-Path $dir 'deploy.json'), '{"outcome":"updated","mode":"prepared","time":"2001-01-01T01:02:03Z"}')
            if ($run -eq $newRun) { Set-OperationHistoryRoute $dir $other }
        }
        Get-OperationHistory $spool $otherRoute $false
        Get-OperationHistory $spool $firstRoute $true
        $a = Read-OperationQueue $spool $firstRoute @() $true $true $false
        $b = Read-OperationQueue $spool $otherRoute @() $true $false $false
        Check ($a.Files.Count -eq 1 -and $a.Files[0].Contains($oldRun)) 'в основной репозиторий попадёт чужая история'
        Check ($b.Files.Count -eq 1 -and $b.Files[0].Contains($newRun)) 'дополнительный профиль присвоил старую историю или потерял свой выпуск'
        $op = Start-GateOperation $first $profileFile 'run' -LocalOnly
        Write-OperationEvent $op 'step' @{run=$oldRun}
        $a = Read-OperationQueue $spool $firstRoute @() $true $true $false
        Check (-not @($a.Changes | Where-Object Path -like 'live/*').Count) 'при RunProgressToGit=false отправляется текстовое зеркало'
    }
}

@{
    Name = 'telemetry-sender-current-eta'
    Text = 'Повторный замер на том же шаге заменяет устаревшие оценки, при завершении время до конца отсутствует'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext'}
        $profileFile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profileFile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $profileFile 'run' -LocalOnly
        $spool = Get-OperationRoot $settings
        $route = Get-OperationRoute $settings
        $initial = @{title='Загрузка';status='running';step=1;total=1;stepEtaSeconds=4;etaSeconds=9;etaUnknown=1}
        Write-OperationEvent $op 'step' $initial
        Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route @() $false)

        Write-OperationEvent $op 'step' @{title='Загрузка';status='running';step=1;total=1;stepEtaSeconds=1}
        $batch = Read-OperationQueue $spool $route @() $false
        $state = $batch.Checkpoints[$op.Dir]
        Check ($state.stepEtaSeconds -eq 1 -and -not $state.Contains('etaSeconds') -and -not $state.Contains('etaUnknown')) 'исчезнувшая оценка всего прогона осталась в снимке'
        Send-OperationBatch $gh 'gate-runs' $batch

        Write-OperationEvent $op 'step' @{title='Загрузка';status='running';step=1;total=1}
        $batch = Read-OperationQueue $spool $route @() $false
        Check (-not $batch.Checkpoints[$op.Dir].Contains('stepEtaSeconds')) 'после превышения обычной длительности показывается старая оценка шага'
        Send-OperationBatch $gh 'gate-runs' $batch

        Write-OperationEvent $op 'step' $initial
        Write-OperationEvent $op 'finish' @{status='warning';exitCode=2}
        $batch = Read-OperationQueue $spool $route @() $false
        $final = $batch.Checkpoints[$op.Dir]
        Check ($final.status -eq 'warning' -and $final.exitCode -eq 2 -and -not $final.Contains('stepEtaSeconds') -and -not $final.Contains('etaSeconds') -and -not $final.Contains('etaUnknown')) 'итог с предупреждением сохранил ETA или был принят за ошибку'
    }
}

@{
    Name = 'telemetry-sender-local-recovery'
    Text = 'Повреждённые времена восстанавливаются из отправленных событий, неисправная очередь не мешает соседним'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext'}
        $profileFile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profileFile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $spool = Get-OperationRoot $settings
        $route = Get-OperationRoute $settings
        $run = '20000101-010203'
        foreach ($kind in 'run','run-resume') {
            $op = Start-GateOperation $settings $profileFile $kind -LocalOnly
            $startFile = Join-Path $op.Dir '00000-start.json'
            $start = [IO.File]::ReadAllText($startFile) | ConvertFrom-Json
            $start.time = if ($kind -eq 'run') { '2000-01-01T01:02:03.0000000Z' } else { '2000-01-01T02:02:03.0000000Z' }
            Save-GateReportJson $startFile $start
            Write-OperationEvent $op 'step' @{title='Загрузка';run=$run;step=1;total=3}
            if ($kind -eq 'run') { $older = $op }
            else { $newer = $op; Write-OperationEvent $op 'finish' @{status='completed'} }
            Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route @() $false)
        }
        $live = 'live/' + $run + '.txt'
        $previous = (Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha)[$live]
        $watermark = Join-Path $spool ('mirror-' + $run + '.txt')
        [IO.File]::WriteAllText($watermark, 'повреждено')
        $checkpoint = Join-Path $older.Dir 'status.checkpoint'
        $saved = [IO.File]::ReadAllText($checkpoint) | ConvertFrom-Json
        $saved.startedAt = 'ошибка'
        $saved.heartbeatAt = 'ошибка'
        Save-GateReportJson $checkpoint $saved
        Write-OperationEvent $older 'log' @{message='Проверка'}
        $healthy = Start-GateOperation $settings $profileFile 'Prepare' -LocalOnly
        Write-OperationEvent $healthy 'finish' @{status='completed'}
        $blocked = Start-GateOperation $settings $profileFile 'Prepare' -LocalOnly
        Write-OperationEvent $blocked 'step' @{title='Проверка'}
        $lock = [IO.File]::Open((Join-Path $blocked.Dir '00001-step.json'),'Open','ReadWrite','None')
        try { $batch = Read-OperationQueue $spool $route @() $false }
        finally { $lock.Dispose() }
        Send-OperationBatch $gh 'gate-runs' $batch
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $healthyPath = 'operations/' + (Split-Path -Leaf $healthy.Dir) + '/00001-finish.json'
        $state = Get-OperationSnapshot (Get-Item $older.Dir)
        Check ($tree.ContainsKey($healthyPath) -and $state.lastSeq -eq 2 -and $state.step -eq 1 -and $state.total -eq 3 -and
            [DateTimeOffset]$state.startedAt -eq [DateTimeOffset]'2000-01-01T01:02:03Z') 'затронут здоровый сосед или не восстановлены события старого прогона'
        Check ($tree[$live] -eq $previous -and [DateTimeOffset][IO.File]::ReadAllText($watermark) -eq [DateTimeOffset]'2000-01-01T02:02:03Z') 'старый владелец подменил зеркало завершённого продолжения'
        Check ([IO.File]::Exists((Join-Path $blocked.Dir '00000-start.json')) -and -not $tree.ContainsKey(('operations/' + (Split-Path -Leaf $blocked.Dir) + '/00000-start.json'))) 'непрочитанная операция была частично подтверждена'
        Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route @() $false)
        Check ([IO.File]::Exists((Join-Path $blocked.Dir '00001-step.json.sent'))) 'исправная очередь не дослана после освобождения файла'

        # На этой копии машины осталась только удалённая история после очистки локального архива.
        foreach ($past in $older,$newer) {
            [IO.Directory]::Move($past.Dir,(Join-Path $sb ('archive-' + (Split-Path -Leaf $past.Dir))))
        }
        [IO.File]::WriteAllText($watermark,'повреждено')
        $late = Start-GateOperation $settings $profileFile 'run' -LocalOnly
        $startFile = Join-Path $late.Dir '00000-start.json'
        $start = [IO.File]::ReadAllText($startFile) | ConvertFrom-Json
        $start.time = '2000-01-01T01:32:03.0000000Z'
        Save-GateReportJson $startFile $start
        Write-OperationEvent $late 'step' @{run=$run}
        Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route @() $false)
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        Check ($tree[$live] -eq $previous -and [DateTimeOffset][IO.File]::ReadAllText($watermark) -eq [DateTimeOffset]'2000-01-01T02:02:03Z') 'после очистки архива утрачен последний владелец зеркала в ветке'
        $freshRun = '20000102-010203'
        [IO.File]::WriteAllText((Join-Path $spool ('mirror-'+$freshRun+'.txt')),'повреждено')
        Write-OperationEvent $late 'step' @{run=$freshRun}
        Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route @() $false)
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        Check ($tree.ContainsKey(('live/'+$freshRun+'.txt'))) 'новое зеркало не восстановилось при отсутствии прежнего владельца'
    }
}

@{
    Name = 'telemetry-sender-deploy-pipeline'
    Text = 'План выпуска переживает вопросы, перестроение курсора и завершение; локальные названия не уходят в журнал'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext'}
        $profileFile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profileFile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $profileFile 'deploy' -LocalOnly
        $route = Get-OperationRoute $settings
        $spool = Get-OperationRoot $settings
        $prefix = 'operations/' + (Split-Path -Leaf $op.Dir) + '/'
        $secrets = Get-PublishSecrets $settings ''

        $plan = @{
            phase='discovery'; nodes=@(@{id='target';title='СкрытоеИмяБазы';status='active';elapsedSeconds=1})
            done=0;total=1;elapsedSeconds=2;etaSeconds=0;etaUnknown=1;confidence='unknown'
            waitKind='';operatorWaitSeconds=0;sessionWaitSeconds=0
        }
        Write-OperationEvent $op 'step' @{pipeline=$plan}
        $batch = Read-OperationQueue $spool $route $secrets $false
        $first = $batch.Checkpoints[$op.Dir].pipeline
        Check ($batch.Checkpoints[$op.Dir].tail.Count -eq 1) 'замер плана вытесняет сообщения из текстового хвоста'
        Check ($first.phase -eq 'discovery' -and $first.nodes.Count -eq 1 -and $first.nodes[0].id -eq 'target' -and
            $first.nodes[0].status -eq 'active' -and -not $first.nodes[0].Contains('expectedSeconds')) 'потерян первоначальный план или появилась ложная оценка'
        Check (-not $first.Contains('workSeconds') -and -not $first.Contains('downtimeSeconds') -and
            -not $first.Contains('downtimeActive') -and -not $first.nodes[0].Contains('overdue')) 'старому плану приписаны неизвестные длительности или предупреждения'
        Send-OperationBatch $gh 'gate-runs' $batch

        $plan.phase='execution'; $plan.total=4; $plan.done=2; $plan.elapsedSeconds=20
        $plan.waitKind='sessions'; $plan.sessionWaitSeconds=6; $plan.confidence='low'
        $plan.etaSeconds=15
        $plan.nodes=@(
            @{id='target';title='СкрытоеИмяБазы';status='done';elapsedSeconds=3},
            @{id='load-0123456789abcdef0123';title='ПарольИФайл';status='active';elapsedSeconds=2;expectedSeconds=17;private='ЛишнийРеквизит'},
            @{id='untrusted-private-person';title='ЧужоеИмя';status='pending';elapsedSeconds=0},
            @{id='canary-0123456789abcdef0123';title='ЛичныйПрофиль';status='skipped';elapsedSeconds=0}
        )
        $plan.Command='СекретнаяСтрока'
        Write-OperationEvent $op 'step' @{pipeline=$plan}
        $batch=Read-OperationQueue $spool $route $secrets $false
        $public=$batch.Checkpoints[$op.Dir].pipeline
        Check ($public.nodes.Count -eq 4 -and $public.nodes[1].id -ceq 'load-0123456789abcdef0123' -and
            $public.nodes[1].expectedSeconds -eq 17 -and $public.nodes[2].id -ceq 'stage-3' -and
            $public.nodes[3].title -ceq 'Канареечный вход') 'потеряны идентификаторы или раскрыто незнакомое локальное имя'
        $md=$utf8.GetString(($batch.Changes | Where-Object Path -eq ($prefix+'status.md')).Bytes)
        Check ($md.Contains('Ожидается завершение сеансов') -and $md.Contains('15 с по известным этапам') -and
            $md.Contains('Загрузка расширения') -and $md.Contains('сеансов — 6 с')) 'в Markdown нет ожидания сеансов, этапов или частичной оценки'
        Send-OperationBatch $gh 'gate-runs' $batch

        # Вопрос приходит отдельным событием, длительную очередь опубликованных строк можно восстановить без checkpoint.
        $plan.waitKind='operator'; $plan.operatorWaitSeconds=9
        Write-OperationEvent $op 'step' @{pipeline=$plan}
        $waitId=[guid]::NewGuid().ToString('N')
        Write-OperationEvent $op 'step' @{status='waitingForOperator';waitId=$waitId;question='Продолжить?';options=@('Да','Нет')}
        Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route $secrets $false)
        $checkpoint=Join-Path $op.Dir 'status.checkpoint'
        [IO.File]::Move($checkpoint,($checkpoint+'.previous'))
        foreach ($n in 1..21) { Write-OperationEvent $op 'log' @{message='Проверка'} }
        # Повреждённый новый замер не должен заменять последний достоверный план.
        Write-OperationEvent $op 'step' @{pipeline=@{phase='execution';nodes='Повреждено'}}
        $duplicate=$plan.Clone()
        $duplicate.nodes=@($plan.nodes[0],$plan.nodes[0]); $duplicate.total=2
        Write-OperationEvent $op 'step' @{pipeline=$duplicate}
        $batch=Read-OperationQueue $spool $route $secrets $false
        $recovered=$batch.Checkpoints[$op.Dir]
        Check ($recovered.status -eq 'waitingForOperator' -and $recovered.wait.waitId -eq $waitId -and
            $recovered.pipeline.waitKind -eq 'operator' -and $recovered.pipeline.nodes.Count -eq 4 -and
            $recovered.pipeline.operatorWaitSeconds -eq 9 -and $recovered.tail.Count -eq 20) 'после перезапуска, сокращения хвоста или неверного замера потерян открытый план'
        Send-OperationBatch $gh 'gate-runs' $batch

        Write-OperationEvent $op 'step' @{status='resumed';waitId=$waitId;answer='answered';selected=@(0)}
        $plan.phase='finished'; $plan.waitKind=''; $plan.confidence='unknown'; $plan.etaSeconds=0; $plan.etaUnknown=0
        $plan.nodes[1].status='failed'; $plan.nodes[2].status='notrun'
        Write-OperationEvent $op 'step' @{pipeline=$plan}
        $batch=Read-OperationQueue $spool $route $secrets $false
        Check ($batch.Checkpoints[$op.Dir].status -eq 'running' -and $batch.Checkpoints[$op.Dir].pipeline.phase -eq 'finished') 'последний замер преждевременно объявил успех операции'
        Send-OperationBatch $gh 'gate-runs' $batch
        Write-OperationEvent $op 'finish' @{status='failed';exitCode=1}
        $batch=Read-OperationQueue $spool $route $secrets $false
        Send-OperationBatch $gh 'gate-runs' $batch
        $tree=Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $json=$utf8.GetString((Get-GhBlob $gh $tree[$prefix+'status.json'])) | ConvertFrom-Json
        $md=$utf8.GetString((Get-GhBlob $gh $tree[$prefix+'status.md']))
        Check ($json.status -eq 'failed' -and $json.pipeline.nodes[1].status -eq 'failed' -and
            $json.pipeline.nodes[2].status -eq 'notrun' -and $json.pipeline.sessionWaitSeconds -eq 6 -and
            $md.Contains('не выполнялся') -and -not $md.Contains('Осталось работы')) 'итог операции потерял отрицательные этапы или сохранил активную оценку'
        $private='СкрытоеИмяБазы|ПарольИФайл|ЧужоеИмя|ЛишнийРеквизит|СекретнаяСтрока|ЛичныйПрофиль|untrusted-private-person'
        foreach($file in Get-ChildItem -LiteralPath $op.Dir -File){
            Check (-not ([IO.File]::ReadAllText($file.FullName) -match $private)) 'локальное событие или checkpoint содержит исходную личную подпись'
        }
        foreach($key in $tree.Keys){
            Check (-not ($utf8.GetString((Get-GhBlob $gh $tree[$key])) -match $private)) 'чувствительная подпись прошла в публикуемый журнал'
        }
    }
}

@{
    Name = 'telemetry-sender-deploy-orphan'
    Text = 'После потери процесса опубликованный план закрыт на последнем замере, подтверждённые результаты сохранены'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext'}
        $profileFile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profileFile
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $profileFile 'deploy' -LocalOnly
        $plan=@{
            phase='execution';done=1;total=4;elapsedSeconds=29;etaSeconds=18;etaUnknown=1;confidence='low'
            waitKind='sessions';operatorWaitSeconds=3;sessionWaitSeconds=11;workSeconds=15;downtimeSeconds=26;downtimeActive=$true
            nodes=@(
                @{id='target';status='done';elapsedSeconds=3},
                @{id='apply-check';status='failed';elapsedSeconds=4},
                @{id='sessions';status='active';elapsedSeconds=5;expectedSeconds=23},
                @{id='actions';status='pending';elapsedSeconds=0}
            )
        }
        Write-OperationEvent $op 'step' @{pipeline=$plan}
        [IO.File]::WriteAllText((Join-Path $op.Dir 'pid.txt'),'0|2000-01-01')
        $batch=Read-OperationQueue (Get-OperationRoot $settings) (Get-OperationRoute $settings) @() $false
        $status=$utf8.GetString(($batch.Changes | Where-Object Path -like '*/status.json').Bytes) | ConvertFrom-Json
        $end=$status.pipeline
        Check ($status.status -eq 'interrupted' -and $end.phase -eq 'finished' -and $end.waitKind -ceq '' -and
            $end.etaSeconds -eq 0 -and $end.etaUnknown -eq 0 -and $end.confidence -eq 'unknown') 'у прерванного процесса сохранились ожидание или прогноз'
        Check (($end.nodes.status -join ',') -ceq 'done,failed,notrun,notrun' -and $end.done -eq 1 -and
            $end.nodes[2].elapsedSeconds -eq 5 -and $end.elapsedSeconds -eq 29 -and
            $end.operatorWaitSeconds -eq 3 -and $end.sessionWaitSeconds -eq 11 -and $end.workSeconds -eq 15 -and
            $end.downtimeSeconds -eq 26 -and $end.downtimeActive) 'потеряны результаты или приписана работа после последнего замера'
        $md=$utf8.GetString(($batch.Changes | Where-Object Path -like '*/status.md').Bytes)
        Check (-not $md.Contains('Ожидается завершение сеансов') -and $md.Contains('не выполнялся') -and
            $md.Contains('На последнем замере простой продолжался') -and -not $md.Contains('Простой продолжается.')) 'в итоговом Markdown осталось активное ожидание'
    }
}

@{
    Name = 'telemetry-sender-deploy-timing'
    Text = 'Предупреждение о длительности и пересекающийся простой публикуются без локальных названий и смены итога'
    Run = {
        param($Name)
        $sb=New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext'}
        $profileFile=Join-Path $sb 'config.psd1'
        $settings=Import-PowerShellDataFile $profileFile
        $gh=Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op=Start-GateOperation $settings $profileFile 'deploy' -LocalOnly
        $spool=Get-OperationRoot $settings
        $route=Get-OperationRoute $settings
        $prefix='operations/' + (Split-Path -Leaf $op.Dir) + '/'
        $plan=@{
            phase='execution';done=0;total=1;elapsedSeconds=130;workSeconds=105;operatorWaitSeconds=25;sessionWaitSeconds=0
            downtimeSeconds=115;downtimeActive=$true;waitKind='operator';etaSeconds=0;etaUnknown=1;confidence='unknown'
            nodes=@(@{id='load-0123456789abcdef0123';title='ЗакрытоеИмяРасширения';status='active';elapsedSeconds=105;expectedSeconds=30;overdue=$true})
        }
        Write-OperationEvent $op 'step' @{status='waitingForOperator';waitId=[guid]::NewGuid().ToString('N');question='Продолжить?'}
        Write-OperationEvent $op 'warn' @{stage='DeployEstimateOverrun';pipeline=$plan;title='ЗакрытоеИмяРасширения';status='resumed'}
        $path=(Get-ChildItem -LiteralPath $op.Dir -Filter '*-warn.json').FullName
        $raw=[IO.File]::ReadAllText($path)
        Check (-not $raw.Contains('ЗакрытоеИмяРасширения')) 'публичный пакет предупреждения принял локальный заголовок'
        # И отправитель нормализует уже записанное событие при чтении очереди.
        $wire=$raw | ConvertFrom-Json
        $wire | Add-Member NoteProperty message 'ЗакрытоеИмяФайла'
        $wire | Add-Member NoteProperty status 'resumed' -Force
        [IO.File]::WriteAllText($path, (ConvertTo-Json $wire -Depth 6 -Compress))
        $batch=Read-OperationQueue $spool $route @() $false
        $status=$batch.Checkpoints[$op.Dir]
        $timing=$status.pipeline
        Check ($status.status -eq 'waitingForOperator' -and $timing.elapsedSeconds -eq 130 -and $timing.workSeconds -eq 105 -and
            $timing.downtimeSeconds -eq 115 -and $timing.downtimeActive -is [bool] -and $timing.downtimeActive -and
            $timing.nodes[0].overdue -is [bool] -and $timing.nodes[0].overdue -and $timing.nodes[0].status -eq 'active') 'предупреждение отменило вопрос, изменило результат этапа или потеряло независимые интервалы'
        $md=$utf8.GetString(($batch.Changes | Where-Object Path -eq ($prefix+'status.md')).Bytes)
        Check ($md.Contains('Время работы — 105 с') -and $md.Contains('Простой базы — 115 с') -and $md.Contains('Простой продолжается') -and
            $md.Contains('Загрузка расширения — выполняется, 105 с при оценке 30 с') -and $md.Contains('значительно дольше оценки по истории') -and
            $status.tail[-1].Contains('Время этапа значительно превысило оценку по истории')) 'в статусе не видны простой, время работы или внимание к длительности'
        Send-OperationBatch $gh 'gate-runs' $batch
        foreach ($bad in @(@{key='workSeconds';value=-1},@{key='downtimeSeconds';value='ЗакрытоеИмяФайла'},@{key='downtimeActive';value='false'})) {
            $badPlan=$plan.Clone(); $badPlan[$bad.key]=$bad.value
            Check ($null -eq (ConvertTo-OperationPipeline $badPlan @())) 'план принял некорректный реквизит длительности или строку вместо флага'
        }
        $badPlan=$plan.Clone(); $badPlan.nodes=@($plan.nodes[0].Clone()); $badPlan.nodes[0].overdue='true'
        Check ($null -eq (ConvertTo-OperationPipeline $badPlan @())) 'некорректный тип отметки превышения принят как истина'
        $exportPlan=$plan.Clone(); $exportPlan.total=2
        $exportPlan.nodes=@(@{id='export-processings-temp';status='done';elapsedSeconds=38},@{id='export-processings-prod';status='active';elapsedSeconds=15})
        $export=ConvertTo-OperationPipeline $exportPlan @()
        Check ($export.nodes[0].title -ceq 'Выгрузка обработок тестовой базы' -and $export.nodes[1].title -ceq 'Выгрузка обработок рабочей базы') 'публичные этапы двух выгрузок неразличимы'
        $plan.phase='finished'; $plan.done=1; $plan.waitKind=''; $plan.etaUnknown=0; $plan.downtimeActive=$false
        $plan.nodes[0].status='done'
        Write-OperationEvent $op 'step' @{pipeline=$plan}
        Write-OperationEvent $op 'finish' @{status='updated';exitCode=0}
        Send-OperationBatch $gh 'gate-runs' (Read-OperationQueue $spool $route @() $false)
        $tree=Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $final=$utf8.GetString((Get-GhBlob $gh $tree[$prefix+'status.json'])) | ConvertFrom-Json
        $warnings=@($tree.Keys | Where-Object { $_ -like ($prefix+'*-warn.json') })
        Check ($warnings.Count -eq 1 -and $final.status -eq 'completed' -and $final.outcome -eq 'updated' -and $final.exitCode -eq 0 -and
            $final.pipeline.nodes[0].status -eq 'done' -and $final.pipeline.nodes[0].overdue -and
            $final.pipeline.downtimeActive -is [bool] -and -not $final.pipeline.downtimeActive) 'предупреждение о времени изменило успешный итог или осталось активное ожидание'
        $warn=$utf8.GetString((Get-GhBlob $gh $tree[$warnings[0]])) | ConvertFrom-Json
        Check ($warn.level -ceq 'WARN' -and $warn.stage -ceq 'DeployEstimateOverrun' -and $warn.pipeline.nodes[0].overdue -and
            -not $warn.PSObject.Properties['message'] -and -not $warn.PSObject.Properties['status']) 'в удалённом предупреждении потеряна причина или остались произвольные поля'
        foreach ($key in $tree.Keys) {
            Check (-not ($utf8.GetString((Get-GhBlob $gh $tree[$key])) -match 'ЗакрытоеИмя')) 'имя локального объекта попало в публикацию'
        }
    }
}


@{
    Name = 'telemetry-unittests-technical'
    Text = 'Код причины и счётчики тестов без сообщений, контекста и параметров; сохраняются после перехода к вопросу'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext';PublishOperations=$false}
        $profile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        . (Join-Path $sb 'unittests.ps1')
        $op = Start-GateOperation $settings $profile 'run' -LocalOnly
        $catalog = @([pscustomobject]@{Key='TestModule.TestMethod'},[pscustomobject]@{Key='TestModule.MissingMethod'})
        $results = @([pscustomobject]@{Key='TestModule.TestMethod [SENSITIVE_CONTEXT] #2';Message='SENSITIVE_MESSAGE';Name='SENSITIVE_NAME';Status='FAIL'},
                     [pscustomobject]@{Key='Person.Secret [SENSITIVE_CONTEXT]';Message='SENSITIVE_VALUE';Status='ERROR'})
        $d = New-UtTelemetry -Code report_incomplete -Counts @{expected=3;reported=2;failed=2;missing=1;runtimeErrors=1;message='SENSITIVE_RAW'} -Catalog $catalog -Results $results -Missing @('TestModule.MissingMethod')
        $d.testIds += @('TestModule.TestMethod [SENSITIVE_CONTEXT]', 'TestModule.Bad/Private')
        Write-OperationEvent $op 'fail' @{title='Модульные тесты';step=2;total=3;status='FAIL';unitTests=$d}
        Write-OperationEvent $op 'step' @{title='Карта покрытия';step=3;total=3;status='WARN'}
        Write-OperationEvent $op 'step' @{status='waitingForOperator';waitId=[guid]::NewGuid().ToString('N');question='Продолжить?';options=@('Да','Нет')}
        $queue = Read-OperationQueue (Get-OperationRoot $settings) (Get-OperationRoute $settings) (Get-PublishSecrets $settings '') $false
        Send-OperationBatch $gh 'gate-runs' $queue
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $path = 'operations/'+(Split-Path -Leaf $op.Dir)+'/'
        $state = $utf8.GetString((Get-GhBlob $gh $tree[$path+'status.json'])) | ConvertFrom-Json
        Check ($state.status -eq 'waitingForOperator' -and $state.unitTests.code -eq 'report_incomplete' -and $state.unitTests.failed -eq 2 -and $state.unitTests.missing -eq 1) 'потерян диагноз тестов'
        Check ($state.unitTests.testIds.Count -eq 2 -and $state.unitTests.testIds -contains 'TestModule.TestMethod' -and $state.unitTests.testIds -contains 'TestModule.MissingMethod') 'не отфильтрованы идентификаторы'
        foreach ($key in $tree.Keys) {
            Check (-not ($utf8.GetString((Get-GhBlob $gh $tree[$key])) -match 'SENSITIVE_|Person\.Secret|Bad/Private')) 'в опубликованных данных есть чувствительные поля'
        }
        $md = $utf8.GetString((Get-GhBlob $gh $tree[$path+'status.md']))
        Check ($md.Contains('report_incomplete') -and $md.Contains('TestModule.TestMethod')) 'диагностика отсутствует в читаемом статусе'
    }
}


@{
    Name = 'telemetry-unittests-entrypoint'
    Text = 'Реальный вход run.ps1 с подставной 1С передаёт причину нового падения и неполного отчёта'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{
            Server=''; File=(Join-Path $workRoot ($Name+'\erp_temp_test')); UnitTestExtensions=@('Тесты')
            PublishOperations=$true; RunFilesRepo='owner/ext'
        }
        $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
        $cases = @(
            @{code='new_failure'; scenario=$unitMinusFails; ids=@('ОМ_Пример.Вычитание')},
            @{code='report_incomplete'; scenario=@{cases=@($unitAllOk.cases[0])}; ids=@('ОМ_Пример.Вычитание')}
        )
        foreach ($case in $cases) {
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{absent=@('Тесты');unittests=@($case.scenario)}
            Check-Common $r; Check-Verdict $r 'RED' 1; Check-Step $r 'Модульные тесты' 'FAIL'
            $records = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy\operations') -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object Name -match '^\d+-fail\.json(?:\.sent)?$' | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json })
            $match = @($records | Where-Object { $_.PSObject.Properties['unitTests'] -and $_.unitTests.code -eq $case.code })
            Check ($match.Count -gt 0) ('нет события '+$case.code)
            if ($match.Count -gt 0) {
                $u = $match[-1].unitTests
                Check ($u.testIds -contains $case.ids[0]) ('нет технического ключа '+$case.code)
                Check (-not (($u | ConvertTo-Json -Depth 5) -match 'ожидали 2|Сервер|Вычитание двух чисел')) 'текст ошибки/контекст попал в телеметрию'
            }
        }
    }
}


@{
    Name = 'telemetry-sender-title-only-step'
    Text = 'Шаг с одним title после нумерованного шага в status.md выводится как «Этап: ...», без «Шаг /N:»'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{RunProgressToGit=$true;RunFilesRepo='owner/ext';PublishOperations=$false}
        $profile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $profile 'deploy' -LocalOnly
        Write-OperationEvent $op 'step' @{title='Подготовка'; step=1; total=3}
        Write-OperationEvent $op 'step' @{title='Выгрузка обработок'}
        $queue = Read-OperationQueue (Get-OperationRoot $settings) (Get-OperationRoute $settings) (Get-PublishSecrets $settings '') $false
        Send-OperationBatch $gh 'gate-runs' $queue
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $path = 'operations/' + (Split-Path -Leaf $op.Dir) + '/'
        $md = $utf8.GetString((Get-GhBlob $gh $tree[$path + 'status.md']))
        Check ($md.Contains('Этап: Выгрузка обработок')) ("в status.md ожидалось «Этап: Выгрузка обработок», получили:`n" + $md)
        Check (-not ($md -match 'Шаг\s*/')) ("в status.md не должно быть «Шаг /N:», получили:`n" + $md)
    }
}

@{
    Name = 'telemetry-step-diagnostics-contract'
    Text = 'Диагностика шагов (diagnostic), список замечаний (stepIssues) и сжатие повторов running в tail'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{ RunProgressToGit=$true; RunFilesRepo='owner/ext'; PublishOperations=$false }
        $profile = Join-Path $sb 'config.psd1'
        $settings = Import-PowerShellDataFile $profile
        $gh = Get-FakeGh $sb
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused')
        . (Join-Path $sb 'operations.ps1')
        $op = Start-GateOperation $settings $profile 'run' -LocalOnly
        $spool = Get-OperationRoot $settings
        $route = Get-OperationRoute $settings
        $secrets = Get-PublishSecrets $settings ''
        $run = '20261209-020224'
        $snapKey = 'движения|Документ.Пример|11111111-2222-3333-4444-555555555555'
        $diag1 = @{
            kind = 'selfcheck'
            code = 'snapshot_changed'
            counts = @{ records = 847; snapshotsTotal = 44; snapshotsChanged = 1 }
            items = @($snapKey, 'C:\secret\file.txt', '\\srv\share', 'user@example.test', 'Pwd=123', 'свободный текст с пробелами', 'tok-git')
        }
        Write-OperationEvent $op 'step' @{ title='Самопроверка после загрузки'; step=17; total=20; status='WARN'; seconds=903; run=$run; diagnostic=$diag1 }
        Write-OperationEvent $op 'warn' @{ title='Самопроверка после загрузки'; step=17; total=20; status='WARN'; seconds=903; run=$run; diagnostic=$diag1 }

        $diag2 = @{
            kind = 'coverage'
            code = 'new_uncovered'
            counts = @{ total = 10; covered = 7; uncovered = 3; newUncovered = 1 }
            items = @('модуль|Модуль_А|ОбщийМодуль.Пример')
        }
        Write-OperationEvent $op 'step' @{ title='Карта покрытия'; step=19; total=20; status='WARN'; seconds=4; run=$run; diagnostic=$diag2 }
        Write-OperationEvent $op 'warn' @{ title='Карта покрытия'; step=19; total=20; status='WARN'; seconds=4; run=$run; diagnostic=$diag2 }

        # Повреждённая диагностика и запись без schemaVersion должны безопасно отбрасываться.
        Write-OperationEvent $op 'step' @{ title='Проверка'; step=1; total=20; status='OK'; diagnostic=@{ kind='unknown_kind'; code='bad_code'; items=@('bad item') } }
        foreach ($n in 1..25) {
            Write-OperationEvent $op 'step' @{ title='Модульные тесты'; step=18; total=20; status='running'; done=$n; unitsTotal=25; run=$run }
        }

        $batch = Read-OperationQueue $spool $route $secrets $false
        Send-OperationBatch $gh 'gate-runs' $batch
        $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
        $prefix = 'operations/' + (Split-Path -Leaf $op.Dir) + '/'
        $statusRaw = $utf8.GetString((Get-GhBlob $gh $tree[$prefix + 'status.json']))
        Check (-not $statusRaw.Contains('OrderedDictionary')) 'вложенные словари diagnostic сериализовались как OrderedDictionary'
        $state = $statusRaw | ConvertFrom-Json
        Check ($state.PSObject.Properties['stepIssues'] -and @($state.stepIssues).Count -eq 2) ("ждали ровно 2 записи в stepIssues без дублей, получили: " + (@($state.stepIssues).Count))
        if (@($state.stepIssues).Count -eq 2) {
            $first = $state.stepIssues[0]
            Check ($first.diagnostic.kind -eq 'selfcheck' -and $first.diagnostic.code -eq 'snapshot_changed' -and
                $first.diagnostic.counts.snapshotsChanged -eq 1 -and
                @($first.diagnostic.items).Count -eq 1 -and $first.diagnostic.items[0] -ceq $snapKey) 'первое замечание потеряло диагностику или пропустило небезопасный элемент'
        }
        $runningTail = @($state.tail | Where-Object { $_ -match 'step\s+running\s+Модульные тесты' })
        Check ($runningTail.Count -eq 1 -and $runningTail[0] -match '\(25/25\)') ("running-тики не сжались в tail: " + ($state.tail -join ' || '))
        Check ((@($state.tail | Where-Object { $_ -match 'Самопроверка после загрузки' })).Count -gt 0) 'строка WARN вытеснена из tail'

        foreach ($path in @($tree.Keys)) {
            $content = $utf8.GetString((Get-GhBlob $gh $tree[$path]))
            Check ($content -notmatch 'secret|srv|example\.test|Pwd=123|свободный текст|tok-git') ("чувствительные данные попали в Git ($path)")
        }
        foreach ($file in @(Get-ChildItem $op.Dir -Filter '*.json*')) {
            $raw = [IO.File]::ReadAllText($file.FullName)
            Check ($raw -notmatch 'secret|srv|example\.test|Pwd=123|свободный текст|tok-git') ("чувствительные данные попали на диск ($($file.Name))")
        }

        $md = $utf8.GetString((Get-GhBlob $gh $tree[$prefix + 'status.md']))
        $live = $utf8.GetString((Get-GhBlob $gh $tree[('live/' + $run + '.txt')]))
        foreach ($doc in @($md, $live)) {
            Check ($doc.Contains('Замечания и ошибки шагов (2):')) ("нет секции замечаний в отчёте:`n" + $doc)
            Check ($doc.Contains('изменились снимки') -and $doc.Contains('новые пробелы покрытия') -and
                $doc.Contains($snapKey) -and $doc.Contains('модуль|Модуль_А|ОбщийМодуль.Пример')) ("нет расшифровки или технических ключей в отчёте:`n" + $doc)
        }

        # После сброса checkpoint восстановление из отправленных событий и перечитывание snapshot сохраняет stepIssues.
        $recovered = Get-OperationSnapshot (Get-Item $op.Dir) $secrets
        Check ($recovered.ContainsKey('stepIssues') -and @($recovered.stepIssues).Count -eq 2) 'stepIssues не сохранился при чтении status.checkpoint'
    }
}

@{
    Name = 'telemetry-selfcheck-warn-entrypoint'
    Text = 'Реальный вход run.ps1 передаёт diagnostic для самопроверки (снимки и предупреждения) и точные имена шагов обменов/метрик'
    Run = {
        param($Name)
        $sb = New-GitSandbox $Name -Extra @{
            Server=''; File=(Join-Path $workRoot ($Name + '\erp_temp_test'))
            PublishOperations=$true; RunProgressToGit=$true; RunFilesRepo='owner/ext'
        }
        $snapKey = 'движения|Документ.Пример|11111111-2222-3333-4444-555555555555'
        $metricKey = 'отчет|ТестОтчет'
        $tasks1 = @(
            @{ key='Окружение'; title='Окружение'; step='Окружение'; lines=@('[ОК] Под полными правами') },
            @{ key='Обмены'; title='Обмены'; step='Обмены'; lines=@('[ОК] Выгрузка работает')
                snapshots=@{ $snapKey='Регистр | Сумма=100'; ('время|' + $metricKey)='120' } }
        )
        $tasks2 = @(
            @{ key='Окружение'; title='Окружение'; step='Окружение'; lines=@('[ОК] Под полными правами') },
            @{ key='Обмены'; title='Обмены'; step='Обмены'; lines=@('[ВНИМАНИЕ] ТестМодуль :: СекретноеОписание ФИО')
                snapshots=@{ $snapKey='Регистр | Сумма=200'; ('время|' + $metricKey)='120' } }
        )
        $r1 = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ selfcheck=@(@{ tasks=$tasks1; fingerprint='v1' }) }
        Check-Common $r1; Check-Verdict $r1 'GREEN' 0

        Reset-FakeState $sb
        $r2 = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ selfcheck=@(@{ tasks=$tasks2; fingerprint='v2' }) }
        Check-Common $r2; Check-Verdict $r2 'YELLOW' 2
        Check-Step $r2 'Самопроверка' 'WARN'

        $runDirs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy\operations') -Directory | Where-Object {
            $_.Name -match '^\d{8}-\d{6}-[0-9a-f]{32}$' -and
            @(Get-ChildItem -LiteralPath $_.FullName -Filter '00000-start.json*' | Where-Object {
                ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).operation -eq 'run'
            }).Count -gt 0
        } | Sort-Object Name)
        Check ($runDirs.Count -ge 2) ("ждали минимум 2 операции run, получили: " + $runDirs.Count)
        $opDir = $runDirs[-1]
        $events = @(Get-ChildItem -LiteralPath $opDir.FullName -File -Filter '*-*.json*' | Where-Object Name -match '^\d{5,}-[a-z]+\.json(?:\.sent)?$' | Sort-Object Name | ForEach-Object {
            [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json
        })
        $warnSelf = @($events | Where-Object { $_.event -eq 'warn' -and $_.title -eq 'Самопроверка' })
        Check ($warnSelf.Count -eq 1) ("ждали 1 warn по самопроверке, получили: " + $warnSelf.Count)
        if ($warnSelf.Count -eq 1) {
            $d = $warnSelf[0].diagnostic
            Check ($null -ne $d -and $d.kind -eq 'selfcheck' -and $d.code -eq 'multiple' -and
                $d.counts.snapshotsChanged -eq 1 -and $d.counts.newWarnings -eq 1 -and
                ($d.items -contains $snapKey) -and ($d.items -contains 'ВНИМАНИЕ:Обмены')) ("неверная диагностика самопроверки: " + ($warnSelf[0] | ConvertTo-Json -Depth 6))
        }
        $metricsSteps = @($events | Where-Object { $_.PSObject.Properties['title'] -and $_.title -eq 'Время ключевых операций' })
        Check ($metricsSteps.Count -gt 0) 'шаг «Время ключевых операций» не получил точное название в телеметрии'
        $gh = Get-FakeGh $sb
        $prefix = 'operations/' + $opDir.Name + '/'
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        $tree = @{}
        do {
            $head = (Get-GhHead $gh 'gate-runs').Sha
            if ($head) {
                $tree = Get-GhFiles $gh $head
                if ($tree.ContainsKey($prefix + 'status.md')) {
                    $mdNow = $utf8.GetString((Get-GhBlob $gh $tree[$prefix + 'status.md']))
                    if ($mdNow.Contains('Замечания и ошибки шагов (1):')) { break }
                }
            }
            Start-Sleep -Milliseconds 300
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not $tree.ContainsKey($prefix + 'status.md')) {
            & (Join-Path $sb 'publish.ps1') -WatchOperations -Config (Join-Path $sb 'config.psd1')
            $head = (Get-GhHead $gh 'gate-runs').Sha
            if ($head) { $tree = Get-GhFiles $gh $head }
        }
        Check ($tree.ContainsKey($prefix + 'status.md')) 'в Git нет status.md прогона'
        if ($tree.ContainsKey($prefix + 'status.md')) {
            $md = $utf8.GetString((Get-GhBlob $gh $tree[$prefix + 'status.md']))
            Check ($md.Contains('Замечания и ошибки шагов (1):') -and $md.Contains($snapKey) -and $md.Contains('ВНИМАНИЕ:Обмены')) ("в status.md прогона нет секции замечаний:`n" + $md)
        }
        $allText = ($events | ConvertTo-Json -Depth 6)
        Check ($allText -notmatch 'СекретноеОписание|ФИО') 'в телеметрию утекло описание из самопроверки'
    }
}
