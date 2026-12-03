#requires -Version 5.1

@(
    @{
        Name = 'telemetry-menu-import'
        Text = 'ci.exe → Загрузить из git: выгрузка и открытый вопрос уже видны в Git при отсутствии прогона; у отмены один итог'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ RunProgressToGit = $true; RunFilesRepo = 'owner/ext' }
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            Set-GhBranch $gh 'main' (Read-GitStateFile $sb).pendingCommit
            Reset-FakeState $sb
            $observe = {
                $spool = Join-Path $sb 'deploy\operations'
                $start = @(Get-ChildItem -LiteralPath $spool -Recurse -File -Filter '*-start.json*' | Where-Object {
                    ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).operation -eq 'GitImport'
                })
                Check ($start.Count -eq 1) 'до ответа должно быть ровно одно начало импорта из главного меню'
                if ($start.Count -eq 0) { return }
                $prefix = 'operations/' + $start[0].Directory.Name + '/'
                $deadline = [DateTime]::UtcNow.AddSeconds(45)
                $status = $null
                do {
                    $head = (Get-GhHead $gh 'gate-runs').Sha
                    if ($head) {
                        $tree = Get-GhFiles $gh $head
                        if ($tree.ContainsKey($prefix + 'status.json')) {
                            $status = $utf8.GetString((Get-GhBlob $gh $tree[$prefix + 'status.json'])) | ConvertFrom-Json
                            if ($status.status -eq 'waitingForOperator') { break }
                        }
                    }
                    Start-Sleep -Milliseconds 350
                } while ([DateTime]::UtcNow -lt $deadline)
                Check ($null -ne $status -and $status.status -eq 'waitingForOperator') 'статус ожидания не появился в Git до ответа'
                if ($status -and $status.status -eq 'waitingForOperator') {
                    Check ($status.wait.waitId -and $status.wait.question -and @($status.wait.options).Count -gt 0) 'в статусе ожидания нет вопроса или вариантов'
                    $early = @(foreach ($path in @($tree.Keys | Where-Object { $_ -like ($prefix + '*-step.json') })) {
                        $utf8.GetString((Get-GhBlob $gh $tree[$path])) | ConvertFrom-Json
                    })
                    Check (@($early | Where-Object { $_.PSObject.Properties['stage'] -and $_.stage -eq 'snapshot' }).Count -gt 0) 'выгрузка тестовой базы не отражена до создания дочернего прогона'
                }
                $dirs = @(Get-ChildItem -Path (Join-Path $sb 'runs') -Directory -ErrorAction SilentlyContinue)
                Check ($dirs.Count -eq 0) 'проверка ожидания произошла после начала дочернего прогона'
            }
            $result = Invoke-Script -Sandbox $sb -Fake @{ dumps = (New-GitDumps -Adapt 'Процедура ПравкаВTemp() КонецПроцедуры') } -Com $com -Answers @(
                @{ Kind='one'; Header='Гейт расширений'; Item='^Загрузить из git' },
                @{ Kind='one'; Header='правки после прошлой загрузки'; Item='^Отмена'; BeforeAnswer=$observe },
                @{ Kind='one'; Header='Посмотрел'; Item='Вернуться в меню' },
                @{ Kind='one'; Header='Гейт расширений'; Item='^Выход' })
            Check-DeployCommon $result -LocksExpected $false
            Check (-not $result.RunDir -and (Get-Calls $result @('/LoadConfigFromFiles')).Count -eq 0) 'после отмены конфликта через меню началась загрузка'
            Check (@(Get-ChildItem -LiteralPath (Join-Path $sb 'git/ext') -Directory -Filter 'kit-*').Count -eq 0) 'после отмены конфликта через меню появился комплект'
            $events = @(Get-ChildItem -Path (Join-Path $sb 'deploy\operations\*\*-*.json*') -File | ForEach-Object {
                $record = [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json
                if ($record.PSObject.Properties['operation'] -and $record.operation -eq 'GitImport') { $record }
            })
            $finish = @($events | Where-Object event -eq 'finish')
            Check ($finish.Count -eq 1 -and $finish[0].status -eq 'cancelled') 'отмена импорта не закрыла операцию ровно один раз'
            $opened = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'waitingForOperator' })
            $closed = @($events | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'resumed' })
            Check ($opened.Count -eq 1 -and $closed.Count -eq 1 -and $opened[0].waitId -eq $closed[0].waitId) 'ответ оператора не закрывает исходный вопрос'
            Check ((ConvertTo-Json -InputObject $events -Depth 6) -notmatch 'tok-git|erp_temp_test|ПравкаВTemp') 'в телеметрии оказались исходные данные площадки'
        }
    }
    @{
        Name = 'telemetry-run-entry'
        Text = 'отказ продолжения до прогона и чтение снимка из отдельного процесса оставляют начало, родителя и терминальное событие'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ PublishOperations=$true; RunFilesRepo='owner/ext' }
            $parentId = '20260101-101010-' + ('a' * 32)
            $resume = Invoke-Script -Sandbox $sb -Arguments ('-Resume missing-run -ParentOperationId ' + $parentId)
            Check ($resume.ExitCode -eq 1) 'несуществующий прогон ошибочно продолжен'
            $snap = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-SnapshotTemp "{0}" -ParentOperationId {1}' -f (Join-Path $sb 'snap.json'), $parentId) -Com (New-ComState)
            Check ($snap.ExitCode -eq 0) 'не выполнен снимок тестовой базы'
            $events = @(Get-ChildItem -Path (Join-Path $sb 'deploy\operations\*\*-*.json*') -File | ForEach-Object {
                [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json
            })
            foreach ($name in 'run-resume','SnapshotTemp') {
                $start = @($events | Where-Object { $_.event -eq 'start' -and $_.operation -eq $name })
                Check ($start.Count -eq 1 -and $start[0].parentOperationId -eq $parentId) ('потерян родитель или задвоено начало ' + $name)
                $end = @($events | Where-Object { $_.event -eq 'finish' -and $_.operation -eq $name })
                Check ($end.Count -eq 1 -and $end[0].status -eq $(if ($name -eq 'run-resume') { 'failed' } else { 'completed' })) ('неверный финальный статус ' + $name)
            }
        }
    }
    @{
        Name = 'telemetry-menu-run'
        Text = 'прогон из главного меню ведёт один журнал от выбора до зелёного итога при недоступной отправке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ RunProgressToGit=$true; RunFilesRepo='owner/ext' }
            $r = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind='one'; Header='Гейт расширений'; Item='^Прогон на том, что есть' })
            Check-Common $r
            Check-Verdict $r 'GREEN' 0
            $ops = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy\operations') -Directory)
            Check ($ops.Count -eq 1) 'меню запустило несколько журналов одного прогона'
            if ($ops.Count -ne 1) { return }
            $events = @(Get-ChildItem -LiteralPath $ops[0].FullName -Filter '*-*.json*' -File | Sort-Object Name | ForEach-Object {
                [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json
            })
            $id = Split-Path -Leaf $r.RunDir
            Check ($events[0].event -eq 'start' -and $events[0].operation -ceq 'run') 'не зафиксирован выбор прогона'
            $linked = @($events | Where-Object { $_.PSObject.Properties['run'] -and $_.run -eq $id })
            Check ($linked.Count -gt 0 -and $linked[0].artifacts -contains ("live/$id.txt")) 'нет связи прогона с live/<runID>.txt'
            $numbered = @($events | Where-Object { $_.PSObject.Properties['step'] -and $_.PSObject.Properties['total'] -and $_.step -gt 0 -and $_.total -ge $_.step })
            Check ($numbered.Count -gt 0) 'ход прогона записан без шага или общего числа шагов'
            Check ($events[-1].event -eq 'finish' -and $events[-1].status -eq 'completed' -and $events[-1].exitCode -eq 0) 'потерян зелёный итог операции'
        }
    }
)
