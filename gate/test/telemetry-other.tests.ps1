#requires -Version 5.1
# Подменяем только запуск отправщика; рабочие точки входа, очередь и запись событий настоящие.
function Disable-TestOperationSender([string]$Sandbox) {
    $spy = @'

function Start-OperationSender {
    param($Settings,$ConfigPath,$InstalledRoot)
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'sender-spy.txt'), "sender`n")
}
'@
    [IO.File]::AppendAllText((Join-Path $Sandbox 'operations.ps1'), $spy, $utf8)
}

function Read-TestEntryEvents([string]$Sandbox, [string]$Name) {
    foreach ($file in @(Get-ChildItem (Join-Path $Sandbox 'deploy\operations') -Filter '*.json*' -File -Recurse | Sort-Object FullName)) {
        if ($file.Name -match '^\d+-(start|step|warn|fail|finish|crash|result)\.json(?:\.sent)?$') {
            $entry = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
            if ($entry.operation -eq $Name) { $entry }
        }
    }
}

@(
    @{
        Name='telemetry-other-update'
        Text='Автообновление сообщает о поиске, проверке комплекта и отказе SHA до запуска установщика'
        Run={
            param($Name)
            $sb = New-Sandbox $Name @{ UpdateRepo='owner/repo'; GitHubTokenPassFile='secrets\github.txt'; RunFilesRepo='owner/private'; RunProgressToGit=$true }
            Disable-TestOperationSender $sb
            $release = New-FakeGateRelease $sb $Name
            $result = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Arguments '-Tag gate-20000101.000000'
            $events = @(Read-TestEntryEvents $sb 'update-gate')
            Check ($result.ExitCode -eq 1 -and $events[0].event -eq 'start') 'обновление не записало начало или потеряло ошибку'
            $steps = @($events | Where-Object event -eq 'step')
            Check ($steps.Count -eq 3 -and $steps[0].step -eq 1 -and $steps[2].step -eq 3 -and $steps[2].total -eq 5) 'не видны поиск, скачивание и проверка'
            Check ($events[-2].event -eq 'fail' -and $events[-1].status -eq 'failed') 'нет отдельной ошибки или финала проверки'
            Check (-not (Test-Path (Join-Path $sb 'installed-marker.txt'))) 'после отказа SHA был вызван установщик'
            Check (-not (ConvertTo-Json -InputObject $events -Depth 5).Contains($release.Secret)) 'в событиях остался секрет'
        }
    }
    @{
        Name='telemetry-other-update-wait'
        Text='Отказ от обновления при старте закрывает ожидание, новый успешный запуск фиксирует установку и код 10'
        Run={
            param($Name)
            $sb = New-Sandbox $Name @{ UpdateRepo='owner/repo'; GitHubTokenPassFile='secrets\github.txt'; RunFilesRepo='owner/private'; RunProgressToGit=$true }
            Disable-TestOperationSender $sb
            $null = New-FakeGateRelease $sb $Name
            $cancel = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Arguments '-Startup' -Answers @(@{Kind='confirm';Header='Доступен гейт';Yes=$false})
            $events = @(Read-TestEntryEvents $sb 'update-gate')
            $wait = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'waitingForOperator' })
            $resume = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'resumed' })
            Check ($cancel.ExitCode -eq 0 -and $wait.Count -eq 1 -and $resume.Count -eq 1 -and $wait[0].waitId -eq $resume[0].waitId -and $wait[0].options.Count -eq 2 -and $resume[0].answer -eq 'answered' -and $resume[0].selected[0] -eq 1) 'не опубликованы выбор и ответ на подтверждение обновления'
            Check ($events[-1].status -eq 'cancelled') 'отказ оператора принят за установку'
            $good = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Arguments '-Latest'
            $records = @(Read-TestEntryEvents $sb 'update-gate' | Where-Object operationId -ne $events[0].operationId)
            Check ($good.ExitCode -eq 10 -and $records[0].event -eq 'start' -and $records[-1].status -eq 'updated' -and $records[-1].exitCode -eq 10) 'не сохранён итог установки'
            Check (@($records | Where-Object event -eq 'step').Count -eq 5 -and (Test-Path (Join-Path $sb 'installed-marker.txt'))) 'нет всех этапов или фактического запуска установщика'
        }
    }
    @{
        Name='telemetry-other-nightly'
        Text='Дочерняя проверка получает ID уже открытого ночного журнала; код ошибки и итог ночи сохраняются'
        Run={
            param($Name)
            $sb = New-Sandbox $Name @{ RunFilesRepo='owner/private'; PublishOperations=$true; NightlyDeniedFrom=0; NightlyDeniedTo=0 }
            Disable-TestOperationSender $sb
            $child = @'
param($OnNotGreen,$OnSessions,$ParentOperationId)
$dir = Join-Path (Join-Path $PSScriptRoot 'deploy\operations') $ParentOperationId
if (-not (Test-Path (Join-Path $dir '00000-start.json'))) { exit 91 }
if (@(Get-ChildItem $dir -Filter '*-finish.json').Count) { exit 92 }
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'child-parent.txt'), $ParentOperationId)
exit 7
'@
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $child, $utf8Bom)
            $result = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            $events = @(Read-TestEntryEvents $sb 'nightly')
            $parentId = [IO.File]::ReadAllText((Join-Path $sb 'child-parent.txt'))
            Check ($result.ExitCode -eq 7 -and $events[-1].exitCode -eq 7) 'потерян код дочернего процесса'
            Check ($events[0].operationId -eq $parentId -and $events[-2].event -eq 'fail' -and $events[-1].status -eq 'failed') 'нет связи с живым родителем или исхода ошибки'
            Check (Test-Path (Join-Path $sb 'nightly\last.json')) 'пропал прежний итог ночного прогона'
        }
    }
    @{
        Name='telemetry-other-nightly-warning'
        Text='Жёлтый прогон даёт WARN и код 2; ошибка загрузки видна отдельно при успешном запасном прогоне'
        Run={
            param($Name)
            foreach ($importFailure in @($false,$true)) {
                $cfg = @{RunFilesRepo='owner/private'; PublishOperations=$true; NightlyDeniedFrom=0; NightlyDeniedTo=0}
                $code = 2
                $verdict = 'YELLOW'
                if ($importFailure) { $cfg.ExtensionsRepo = 'owner/ext'; $code = 0; $verdict = 'GREEN' }
                $sb = New-Sandbox ($Name + '-' + $verdict) $cfg
                Disable-TestOperationSender $sb
                [IO.File]::WriteAllText((Join-Path $sb 'deploy.ps1'), 'exit 3', $utf8Bom)
                $child = @'
param($OnNotGreen,$OnSessions,$ParentOperationId)
$dir = Join-Path $PSScriptRoot 'runs/20010101-120000'
[void][IO.Directory]::CreateDirectory($dir)
[IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), '{"verdict":"VERDICT"}')
exit CODE
'@
                [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $child.Replace('VERDICT',$verdict).Replace('CODE',[string]$code), $utf8Bom)
                $result = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
                $events = @(Read-TestEntryEvents $sb 'nightly')
                $errors = @($events | Where-Object event -eq 'fail')
                $last = [IO.File]::ReadAllText((Join-Path $sb 'nightly/last.json')) | ConvertFrom-Json
                Check ($result.ExitCode -eq $code -and $last.exitCode -eq $code -and $last.verdict -eq $verdict) 'код или вердикт ночного скрипта изменился'
                Check ($events[-2].event -eq 'warn' -and $events[-1].status -eq 'warning' -and $events[-1].exitCode -eq $code) 'нет предупреждения и его финального состояния'
                if ($importFailure) {
                    Check ($errors.Count -eq 1 -and $errors[0].stage -eq 'import' -and $errors[0].exitCode -eq 3) 'потеряна ошибка загрузки перед запасным прогоном'
                } else { Check ($errors.Count -eq 0) 'жёлтый вердикт опубликован как ошибка' }
            }
        }
    }
    @{
        Name='telemetry-other-worker'
        Text='Изолированный Work регистрирует отказ проверки профиля до 1С без запуска отправщика и без реквизитов базы'
        Run={
            param($Name)
            $sb = New-Sandbox $Name
            Disable-TestOperationSender $sb
            $data = @{Spool=(Join-Path $sb 'queue'); GateProfile=(Join-Path $sb 'config.psd1'); WorkRoot=(Join-Path $sb 'work'); Server='other-host'; Base='private_test'; RunFilesRepo='owner/private'; PublishOperations=$true}
            [IO.File]::WriteAllText((Join-Path $sb 'sync-test.psd1'), (ConvertTo-Psd1 $data), $utf8Bom)
            $thrown = $false
            try { . (Join-Path $sb 'delivery-worker.ps1') -Mode Work -Config (Join-Path $sb 'sync-test.psd1') }
            catch { $thrown = $true }
            $events = @(Read-TestEntryEvents $sb 'delivery-work')
            Check ($thrown -and $events[0].event -eq 'start' -and $events[-2].event -eq 'fail' -and $events[-1].status -eq 'failed') 'исполнитель потерял исход проверки профиля'
            Check (-not (Test-Path (Join-Path $sb 'sender-spy.txt'))) 'учётка Work вызвала сетевой отправщик'
            Check ((ConvertTo-Json -InputObject $events -Depth 4) -notmatch 'private_test|other-host') 'в журнал скопированы реквизиты площадки'
            # Проверку из цикла Sync вызываем отдельно: настоящего обмена в этом сценарии нет.
            $settings['DeployDir'] = Join-Path $sb 'deploy'
            $spoolPath = Get-OperationRoot $settings
            $lockFile = Join-Path $spoolPath ((Get-OperationSenderStem (Get-OperationRoute $settings)) + '.lock')
            $guard = [IO.File]::Open($lockFile,'OpenOrCreate','ReadWrite','None')
            try { Resume-WorkerJournalSender } finally { $guard.Dispose() }
            Check (-not (Test-Path (Join-Path $sb 'sender-spy.txt'))) 'при живом отправителе запущен лишний процесс'
            Resume-WorkerJournalSender
            Check (Test-Path (Join-Path $sb 'sender-spy.txt')) 'отложенную запись Work не заметил Sync'
            $settings['DeployDir'] = [string][char]0
            $continued = $true
            try { Resume-WorkerJournalSender } catch { $continued = $false }
            Check $continued 'ошибка каталога телеметрии остановила исполнителя'
        }
    }
    # Отдельно установленный test.cmd может быть скопирован без внешнего install.ps1.
    if (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $ciRoot) 'install.ps1')) {
        @{
            Name='telemetry-other-installer'
            Text='При ручной переустановке отказ проверки среды записан до копирования, модули из старой установки не исполняются'
            Run={
                param($Name)
                $target = New-Sandbox $Name @{PublishOperations=$true;RunFilesRepo='owner/private'}
                $kit = Join-Path $workRoot ($Name + '-kit')
                $ci = Join-Path $kit 'ci'
                [void][IO.Directory]::CreateDirectory((Join-Path $ci 'runtime'))
                Copy-Item (Join-Path (Split-Path -Parent $ciRoot) 'install.ps1') $kit
                foreach ($nameOfFile in 'run.ps1','operation-report.ps1','operations.ps1') { Copy-Item (Join-Path $ciRoot $nameOfFile) $ci }
                Disable-TestOperationSender $ci
                [IO.File]::WriteAllText((Join-Path $ci 'runtime/python-version.txt'), 'invalid')
                [IO.File]::WriteAllText((Join-Path $target 'operations.ps1'), 'throw "Executed old code"')
                $stopped = $false
                try { & (Join-Path $kit 'install.ps1') -Target $target -Unattended }
                catch { $stopped = $_.Exception.Message -match 'X.Y.Z' }
                $events = @(Read-TestEntryEvents $target 'install-gate')
                Check ($stopped -and $events[0].event -eq 'start' -and $events[1].stage -eq 'runtime') 'до проверки среды не открыт журнал установленного профиля'
                Check ($events[-2].event -eq 'fail' -and $events[-1].status -eq 'failed') 'потерян отказ установщика'
                Check ((Test-Path (Join-Path $ci 'sender-spy.txt')) -and -not (Test-Path (Join-Path $ci 'deploy'))) 'отправитель или каталог событий взят не из своего корня'
            }
        }
    }
)
