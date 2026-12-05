#requires -Version 5.1
@(
    @{
        Name = 'deploy-archive-completed-actions'
        Text = 'После успешного обновления рабочей базы выполненные действия переносятся в actions/archive/, dependencies.json обновляется без висячих after/ ссылок; при сбое действий архив не запускается, а ошибка GitHub не отменяет успешный выпуск.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ ActionsRegister = 'ВыполненныеДействия'; HistoryRegister = 'ЖурналОбновлений' }
            $gh = Get-FakeGh $sb
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            $a = '20261201-01-Первое'
            $b = '20261201-02-Второе'
            $c = '20261201-03-Третье'
            $d = '20261201-04-Упало'
            $makeBody = {
                param([string]$Title)
                return $utf8.GetBytes("// @Действие $Title`r`n// @Зачем для теста`r`n// @Автор Тест`r`n// @Задача 1`r`nЖурнал.Добавить(`"ok`");`r`n")
            }
            $bytesA = & $makeBody 'Первое'
            $bytesB = & $makeBody 'Второе'
            $bytesC = & $makeBody 'Третье'
            $depsInitial = @"
{
  "$a": [],
  "$b": [
    "after/$a"
  ],
  "$c": [
    "extension/Адаптация",
    "after/$a",
    "after/$b"
  ]
}
"@.Replace("`r`n", "`n")
            $seedCommit = New-GhCommit -Gh $gh -Parent $head -Changes @(
                [pscustomobject]@{ Path = "actions/$a.bsl"; Bytes = $bytesA },
                [pscustomobject]@{ Path = "actions/$b.bsl"; Bytes = $bytesB },
                [pscustomobject]@{ Path = "actions/$c.bsl"; Bytes = $bytesC },
                [pscustomobject]@{ Path = 'actions/dependencies.json'; Bytes = $utf8.GetBytes($depsInitial) }
            ) -Message 'Добавить тестовые действия'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $seedCommit

            $writeRun = {
                param([string]$RunId, [string[]]$Ids)
                $runDir = Join-Path $sb ("runs\$RunId")
                $actionDir = Join-Path $runDir 'actions'
                New-Item -ItemType Directory -Path $actionDir -Force | Out-Null
                $epf = Join-Path $actionDir 'ДействияПослеОбновления.epf'
                [IO.File]::WriteAllBytes($epf, [byte[]]@(65, 66))
                $proof = @{
                    ids = $Ids; sha256 = (Get-FileHash -LiteralPath $epf).Hash; commit = $seedCommit; branch = 'main'
                    done = 'ВыполненныеДействия'; history = 'ЖурналОбновлений'
                }
                $checked = @{ ok = $true; extensions = @{ 'Адаптация' = @{ hash = 'h2' }; 'Доработки' = @{ hash = 'hd' } }; processings = @{} }
                $verdict = @{
                    baseKey = 'erp_temp_test'; verdict = 'GREEN'; kit = ''; steps = @(); kitDecision = ''; gateVersion = 'test'
                    checkedState = $checked; requestedActionIds = $Ids; verifiedActions = $proof; kitProcessings = @()
                }
                [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 8), $utf8)
                [IO.File]::WriteAllLines((Join-Path $runDir 'actions.txt'), (@($Ids | ForEach-Object { "action=$_`|already" }) + @('status=ok')), $utf8)
            }

            $answers = @(@{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Выполнить только проверенные действия' }, $deployNameAnswer)

            # 1a. Частичный перенос: A и B выполнены в erp_base, C ещё нет.
            & $writeRun '20261205-010000' @($a, $b)
            $com = New-ComState -TempHash 'h2' -ProdHash 'h2'
            $com.bases.erp_base.doneActions = @($a, $b)
            $r1 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ already = @($a, $b) }) }
            Check-DeployCommon $r1
            Check ($r1.ExitCode -eq 0) ("кейс 1a: ожидали код 0, получили {0}" -f $r1.ExitCode)
            $head1 = (Get-GhHead -Gh $gh -Branch 'main').Sha
            Check ($head1 -ne $seedCommit) 'кейс 1a: коммит архивации не создан'
            $files1 = Get-GhFiles -Gh $gh -Commit $head1
            Check (-not $files1.ContainsKey("actions/$a.bsl") -and -not $files1.ContainsKey("actions/$b.bsl")) 'кейс 1a: исходные файлы A и B не удалены из actions/'
            Check ($files1.ContainsKey("actions/archive/$a.bsl") -and $files1.ContainsKey("actions/archive/$b.bsl")) 'кейс 1a: A и B не перенесены в actions/archive/'
            Check ($files1.ContainsKey("actions/$c.bsl")) 'кейс 1a: невыполненное действие C удалено преждевременно'
            $archA = Get-GhBlob -Gh $gh -Sha $files1["actions/archive/$a.bsl"]
            Check (([Convert]::ToBase64String($archA)) -ceq ([Convert]::ToBase64String($bytesA))) 'кейс 1a: содержимое A искажено при переносе'
            $deps1Text = [Text.Encoding]::UTF8.GetString((Get-GhBlob -Gh $gh -Sha $files1['actions/dependencies.json']))
            $deps1Obj = $deps1Text | ConvertFrom-Json
            Check ((@($deps1Obj.PSObject.Properties.Name) -join ',') -ceq $c) ("кейс 1a: неверные ключи в dependencies.json: {0}" -f $deps1Text)
            Check ((@($deps1Obj.$c) -join ',') -ceq 'extension/Адаптация') ("кейс 1a: не почищены after/ ссылки у C: {0}" -f $deps1Text)
            $rec1 = Get-DeployRecord $sb
            Check ($null -ne $rec1 -and $null -ne $rec1.archivedActions -and (@($rec1.archivedActions.ids) -join ',') -ceq "$a,$b") 'кейс 1a: в deploy.json не записаны archivedActions'

            # 1b. Перенос последнего действия C и идемпотентность при повторе.
            & $writeRun '20261205-020000' @($c)
            $com.bases.erp_base.doneActions = @($a, $b, $c)
            Reset-FakeState $sb
            $r2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ already = @($c) }) }
            Check-DeployCommon $r2
            Check ($r2.ExitCode -eq 0) 'кейс 1b: перенос последнего действия завершился с ошибкой'
            $head2 = (Get-GhHead -Gh $gh -Branch 'main').Sha
            $files2 = Get-GhFiles -Gh $gh -Commit $head2
            Check (-not $files2.ContainsKey("actions/$c.bsl") -and $files2.ContainsKey("actions/archive/$c.bsl")) 'кейс 1b: C не перенесено в actions/archive/'
            $deps2Text = [Text.Encoding]::UTF8.GetString((Get-GhBlob -Gh $gh -Sha $files2['actions/dependencies.json']))
            Check ($deps2Text -ceq "{}`n") ("кейс 1b: пустой dependencies.json должен быть '{{}}`n', получено: {0}" -f $deps2Text)

            $reqBefore = @([IO.File]::ReadAllLines((Join-Path $sb 'fake-github\requests.log')) | Where-Object { $_ -like 'commit *' }).Count
            & $writeRun '20261205-025000' @($c)
            Reset-FakeState $sb
            $r2dup = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ already = @($c) }) }
            Check-DeployCommon $r2dup
            Check ($r2dup.ExitCode -eq 0 -and (Get-GhHead -Gh $gh -Branch 'main').Sha -ceq $head2) 'кейс 1b: повтор создал лишний коммит'
            $reqAfter = @([IO.File]::ReadAllLines((Join-Path $sb 'fake-github\requests.log')) | Where-Object { $_ -like 'commit *' }).Count
            Check ($reqAfter -eq $reqBefore) 'кейс 1b: при отсутствии новых архивов вызвался New-GhCommit'

            # 1c. Сбой действий (actionsFailed): архивация не запускается.
            $withD = New-GhCommit -Gh $gh -Parent $head2 -Changes @(
                [pscustomobject]@{ Path = "actions/$d.bsl"; Bytes = (& $makeBody 'Упало') },
                [pscustomobject]@{ Path = 'actions/dependencies.json'; Bytes = $utf8.GetBytes("{`n  `"$d`": []`n}`n") }
            ) -Message 'Добавить действие D'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $withD
            & $writeRun '20261205-030000' @($d)
            $com.bases.erp_base.doneActions = @($a, $b, $c)
            Reset-FakeState $sb
            $r3 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ fail = $d }) }
            Check-DeployCommon $r3
            Check ($r3.ExitCode -ne 0 -and (Get-GhHead -Gh $gh -Branch 'main').Sha -ceq $withD) 'кейс 1c: при actionsFailed изменился main'

            # 1d. Ошибка GitHub (битый токен) не отменяет успешный выпуск, а пишет WARN.
            [IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), 'broken-token-data', $utf8)
            $com.bases.erp_base.doneActions = @($a, $b, $c, $d)
            Reset-FakeState $sb
            $r4 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ already = @($d) }) }
            Check-DeployCommon $r4
            Check ($r4.ExitCode -eq 0) ("кейс 1d: ошибка архивации уронила выпуск (код {0})" -f $r4.ExitCode)
            $rec4 = Get-DeployRecord $sb
            Check ($null -ne $rec4 -and $rec4.outcome -ceq 'updated') 'кейс 1d: outcome должен остаться updated'
            Check (@($r4.Output | Where-Object { $_ -match '\[WARN\] Архив действий:' }).Count -eq 1) 'кейс 1d: нет предупреждения [WARN] Архив действий'
        }
    },
    @{
        Name = 'run-actions-display-status'
        Text = 'При старте run.ps1 не называет уже выполненные действия «Запланировано действий (N)»: разделяет новые и выполненные через COM либо пишет «Действия в комплекте (N)» без COM.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name @{ File = ''; Server = 'fake'; Base = 'erp_temp_test'; ActionsRegister = 'ВыполненныеДействия'; RunCheckConfig = $false; RunCheckCanApply = $false; RunSelfCheck = $false; RunUnitTests = $false }
            $source = Join-Path (Split-Path -Parent $ciRoot) 'epf'
            $toolsSrc = New-Item -ItemType Directory -Path (Join-Path $sb 'tools\src') -Force
            Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления.xml'), (Join-Path $source 'ДействияПослеОбновления') -Destination $toolsSrc.FullName -Recurse
            $actDir = New-Item -ItemType Directory -Path (Join-Path $sb 'test-actions') -Force
            $ids = @()
            for ($i = 1; $i -le 6; $i++) {
                $id = ('20261201-0{0}-Действие{0}' -f $i)
                $ids += $id
                [IO.File]::WriteAllLines((Join-Path $actDir.FullName "$id.bsl"), @(
                    "// @Действие Действие $i",
                    '// @Зачем проверка вывода',
                    '// @Автор Тест',
                    '// @Задача 1',
                    'Журнал.Добавить("ok");'
                ), $utf8Bom)
            }

            # 2a. С CI_FAKE_COM и всеми 6 выполненными действиями.
            $com = New-ComState
            $com.bases.erp_temp_test.doneActions = $ids
            $rAllDone = Invoke-Script -Sandbox $sb -Arguments '-ActionsDir test-actions -OnNotGreen Keep' -Com $com -Fake @{ actions = @(@{ already = $ids }) }
            Check-Common $rAllDone
            Check ($rAllDone.ExitCode -eq 0) 'кейс 2a: run.ps1 упал'
            $outAll = $rAllDone.Output -join "`n"
            Check ($outAll.Contains('Новых действий нет (в комплекте 6, все выполнены ранее)')) 'кейс 2a: нет сообщения «Новых действий нет»'
            Check (-not $outAll.Contains('Запланировано действий (6)')) 'кейс 2a: осталась ложная фраза «Запланировано действий (6)»'
            Check-Step $rAllDone 'Действия после обновления' 'OK'

            # 2b. С CI_FAKE_COM: 4 выполнены, 2 новых.
            $com.bases.erp_temp_test.doneActions = @($ids[0..3])
            Reset-FakeState $sb
            $rMixed = Invoke-Script -Sandbox $sb -Arguments '-ActionsDir test-actions -OnNotGreen Keep' -Com $com -Fake @{ actions = @(@{ already = @($ids[0..3]) }) }
            Check-Common $rMixed
            Check ($rMixed.ExitCode -eq 0) 'кейс 2b: run.ps1 упал'
            $outMixed = $rMixed.Output -join "`n"
            Check ($outMixed.Contains($ids[4]) -and $outMixed.Contains($ids[5])) 'кейс 2b: новые действия не показаны'
            Check ($outMixed.Contains('Выполнены ранее (4)')) 'кейс 2b: не показана группа выполненных ранее (4)'
            Check (-not $outMixed.Contains('Запланировано действий (6)')) 'кейс 2b: осталась ложная фраза «Запланировано действий (6)»'

            # 2c. Без CI_FAKE_COM (как на файловой базе): «Действия в комплекте (6)».
            Remove-Item -LiteralPath (Join-Path $sb 'fake\com.json') -Force
            Reset-FakeState $sb
            $rNoCom = Invoke-Script -Sandbox $sb -Arguments '-ActionsDir test-actions -OnNotGreen Keep' -Fake @{ actions = @(@{ already = $ids }) }
            Check-Common $rNoCom
            Check ($rNoCom.ExitCode -eq 0) 'кейс 2c: run.ps1 упал'
            $outNoCom = $rNoCom.Output -join "`n"
            Check ($outNoCom.Contains('Действия в комплекте (6)')) 'кейс 2c: нет заголовка «Действия в комплекте (6)»'
            Check (-not $outNoCom.Contains('Запланировано действий (6)')) 'кейс 2c: осталась ложная фраза «Запланировано действий (6)»'
        }
    },
    @{
        Name = 'git-import-completed-actions-and-file-lines'
        Text = 'GitImport передаёт выполненные действия в run.ps1 через -CompletedActionsFile без повторного COM, а длинные списки файлов (>6) не превращаются в System.Object[] и сворачиваются в кат.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ ActionsRegister = 'ВыполненныеДействия'; HistoryRegister = 'ЖурналОбновлений'; PublishOperations = $true }
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            $stateFile = Join-Path $sb 'git\ext\state.json'
            $state = Read-GitStateFile $sb
            $state.commit = $base; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)

            $ids = @()
            $changes = @()
            for ($i = 1; $i -le 8; $i++) {
                $id = ('20261201-0{0}-Действие{0}' -f $i)
                $ids += $id
                $changes += [pscustomobject]@{
                    Path  = "actions/$id.bsl"
                    Bytes = $utf8.GetBytes("// @Действие Действие $i`n// @Зачем тест`n// @Автор Тест`n// @Задача 1`nЖурнал.Добавить(`"ok`");`n")
                }
            }
            $head = New-GhCommit -Gh $gh -Parent $base -Changes $changes -Message 'Добавить 8 действий'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head

            $com.bases.erp_temp_test.doneActions = @($ids[0..5])
            $argsCapture = Join-Path $sb 'captured-run-args.txt'
            $stubRun = @"
param()
[IO.File]::WriteAllLines('$argsCapture', `$args, [Text.UTF8Encoding]::new(`$false))
exit 0
"@
            $origRun = [IO.File]::ReadAllText((Join-Path $sb 'run.ps1'), $utf8)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $stubRun, $utf8Bom)

            Reset-FakeState $sb
            $imp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check-DeployCommon $imp -LocksExpected $false
            Check ($imp.ExitCode -eq 0) ("GitImport завершился с кодом {0}" -f $imp.ExitCode)
            Check (Test-Path -LiteralPath $argsCapture) 'stub run.ps1 не получил аргументы'
            $passedArgs = [IO.File]::ReadAllLines($argsCapture, $utf8)
            $idxFile = [Array]::IndexOf($passedArgs, '-CompletedActionsFile')
            Check ($idxFile -ge 0 -and ($idxFile + 1) -lt $passedArgs.Count) 'GitImport не передал -CompletedActionsFile в run.ps1'
            $snapPath = $passedArgs[$idxFile + 1]
            Check (Test-Path -LiteralPath $snapPath) ("файл снимка действий не найден: {0}" -f $snapPath)

            $impOut = $imp.Output -join "`n"
            Check (-not $impOut.Contains('System.Object[]')) 'в выводе GitImport обнаружен System.Object[]'
            Check ($impOut.Contains('Список файлов (')) 'длинный список из 8 файлов не свернулся в Write-UiFold'
            $opFiles = @(Get-ChildItem -Path (Join-Path $sb 'fake-github') -Recurse -File -Filter 'summary.md' -ErrorAction SilentlyContinue)
            if ($opFiles.Count -gt 0) {
                $opText = [IO.File]::ReadAllText($opFiles[0].FullName, $utf8)
                Check (-not $opText.Contains('System.Object[]')) 'в отчёте операции остался System.Object[]'
                Check ($opText.Contains('actions/20261201-01-Действие1.bsl')) 'в отчёте операции нет имён файлов'
            }

            # Теперь запускаем настоящий run.ps1 без COM, передавая ему снимок из GitImport.
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $origRun, $utf8Bom)
            $source = Join-Path (Split-Path -Parent $ciRoot) 'epf'
            $toolsSrc = New-Item -ItemType Directory -Path (Join-Path $sb 'tools\src') -Force
            Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления.xml'), (Join-Path $source 'ДействияПослеОбновления') -Destination $toolsSrc.FullName -Recurse
            $actDir = New-Item -ItemType Directory -Path (Join-Path $sb 'kit-actions') -Force
            foreach ($id in $ids) {
                [IO.File]::WriteAllLines((Join-Path $actDir.FullName "$id.bsl"), @(
                    "// @Действие $id", '// @Зачем тест', '// @Автор Тест', '// @Задача 1', 'Журнал.Добавить("ok");'
                ), $utf8Bom)
            }
            Remove-Item -LiteralPath (Join-Path $sb 'fake\com.json') -Force
            Reset-FakeState $sb
            $rRun = Invoke-Script -Sandbox $sb -Arguments ("-ActionsDir kit-actions -CompletedActionsFile `"{0}`" -OnNotGreen Keep" -f $snapPath) -Fake @{ actions = @(@{ already = @($ids[0..5]) }) }
            Check-Common $rRun
            Check ($rRun.ExitCode -eq 0) ("run.ps1 со снимком действий упал: {0}" -f $rRun.ExitCode)
            $runOut = $rRun.Output -join "`n"
            Check ($runOut.Contains('Выполнены ранее (6)')) 'run.ps1 не показал 6 выполненных ранее из снимка'
            Check ($runOut.Contains($ids[6]) -and $runOut.Contains($ids[7])) 'run.ps1 не показал 2 новых действия'
            $runLogPath = Join-Path $rRun.RunDir 'run.log'
            $runLog = [IO.File]::ReadAllText($runLogPath, $utf8)
            Check ($runLog.Contains('Выполненные действия получены из снимка GitImport: 6')) 'в run.log нет записи о получении снимка из GitImport'
            Check (@([IO.File]::ReadAllLines($runLogPath, $utf8) | Where-Object { $_ -match 'ibcmd\.exe не найден' }).Count -eq 1) 'подсказка об отсутствии ibcmd.exe должна записываться ровно 1 раз'
        }
    },
    @{
        Name = 'run-actions-precheck-process-timeout'
        Text = 'Invoke-GateActionPrecheckProcess завершает зависший дочерний процесс по таймауту без блокировки и читает успешный результат через env.'
        Run = {
            param($Name)
            $runLines = [IO.File]::ReadAllLines((Join-Path $ciRoot 'run.ps1'), $utf8)
            $startIdx = -1; $endIdx = -1
            for ($i = 0; $i -lt $runLines.Count; $i++) {
                if ($runLines[$i] -match '^function Invoke-GateActionPrecheckProcess\s*\{') { $startIdx = $i }
                elseif ($startIdx -ge 0 -and $runLines[$i] -match '^function Get-GateCompletedActions\s*\{') { $endIdx = $i - 1; break }
            }
            Check ($startIdx -ge 0 -and $endIdx -gt $startIdx) 'функция Invoke-GateActionPrecheckProcess не найдена в run.ps1'
            $fnCode = ($runLines[$startIdx..$endIdx]) -join "`r`n"
            . ([ScriptBlock]::Create($fnCode))

            $dir = Join-Path $workRoot $Name
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
            New-Item -ItemType Directory -Path $dir -Force | Out-Null

            # 1) Быстрый успешный воркер проверяет передачу параметров через EnvironmentVariables.
            $okWorker = Join-Path $dir 'ok-worker.ps1'
            [IO.File]::WriteAllText($okWorker, @'
$out = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_OUT', 'Process')
$line = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_LINE', 'Process')
$reg = [Environment]::GetEnvironmentVariable('CI_GATE_ACTION_REG', 'Process')
$ok = ($line -eq 'Srvr="s";Ref="b";Pwd="secret";' -and $reg -eq 'РегДействий')
[IO.File]::WriteAllText($out, (ConvertTo-Json @{ ok = $ok; ids = @('20261201-01-Тест') }), [Text.UTF8Encoding]::new($false))
'@, $utf8Bom)
            $resOk = Invoke-GateActionPrecheckProcess -ConnLine 'Srvr="s";Ref="b";Pwd="secret";' -Register 'РегДействий' -DesignerLib 'stub.ps1' -TimeoutSec 10 -WorkerFile $okWorker
            Check ($resOk.Ok -and -not $resOk.TimedOut -and $resOk.Done.ContainsKey('20261201-01-Тест')) 'быстрый воркер Invoke-GateActionPrecheckProcess не вернул ожидаемый результат'

            # 2) Зависший воркер (sleep 30s) должен быть убит за <= 4s, а индикатор ожидания — показан и завершён.
            $script:UiProgressCount = 0
            $script:UiProgressDoneCount = 0
            function Write-UiProgress { param([string]$Title, [double]$Elapsed, [double]$Expected = 0, [int]$Done = -1, [int]$Total = 0, [string]$Detail = '') $script:UiProgressCount++ }
            function Complete-UiProgress { $script:UiProgressDoneCount++ }
            $slowWorker = Join-Path $dir 'slow-worker.ps1'
            $marker = Join-Path $dir 'slow.pid'
            [IO.File]::WriteAllText($slowWorker, ("`[IO.File]::WriteAllText('{0}', [string]`$PID)`r`nStart-Sleep -Seconds 30" -f $marker), $utf8Bom)
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $resSlow = Invoke-GateActionPrecheckProcess -ConnLine 'stub' -Register 'РегДействий' -DesignerLib 'stub.ps1' -TimeoutSec 1 -WorkerFile $slowWorker
            $sw.Stop()
            Check (-not $resSlow.Ok -and $resSlow.TimedOut) 'зависший воркер не вернул TimedOut=$true'
            Check ($script:UiProgressCount -gt 0 -and $script:UiProgressDoneCount -ge 1) ("не отработал индикатор ожидания Write-UiProgress/Complete-UiProgress: progress={0}, complete={1}" -f $script:UiProgressCount, $script:UiProgressDoneCount)
            Check ($sw.Elapsed.TotalSeconds -lt 6) ("таймаут длился слишком долго: {0:F1} с" -f $sw.Elapsed.TotalSeconds)
            if (Test-Path -LiteralPath $marker) {
                $slowPid = [int]([IO.File]::ReadAllText($marker).Trim())
                Start-Sleep -Milliseconds 150
                $alive = Get-Process -Id $slowPid -ErrorAction SilentlyContinue
                Check ($null -eq $alive) ("процесс воркера PID={0} не был завершён по таймауту" -f $slowPid)
            }
        }
    }
)
