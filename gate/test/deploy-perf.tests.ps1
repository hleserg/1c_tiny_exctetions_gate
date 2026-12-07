#requires -Version 5.1
@(
    @{
        Name = 'deploy-perf-report-git-default'
        Text = 'отчёт об изменениях по умолчанию (DeployReportProcessingDiff=git): без выгрузок обработок через Конфигуратор, сравнивает по GitHub compare и сохраняет gitCommit в deploy.json'
        Run = {
            param($Name)
            $cfg = $deployConfig.Clone()
            $cfg['ExtensionsRepo'] = 'owner/ext'
            $cfg['ExtensionsBranch'] = 'main'
            $cfg['GitHubTokenPassFile'] = 'secrets\github.txt'
            $sb = New-Sandbox $Name -Config $cfg
            New-Item -ItemType Directory -Path (Join-Path $sb 'secrets') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), (ConvertFrom-SecureString (ConvertTo-SecureString 'tok-git' -AsPlainText -Force)))
            New-Item -ItemType Directory -Path (Join-Path $sb 'fake-github') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $sb 'git\ext') -Force | Out-Null

            $gh = Get-FakeGh $sb
            $c1 = New-GhCommit -Gh $gh -Parent '' -Changes @(
                [pscustomobject]@{ Path = 'processings/Печать/Ext/ObjectModule.bsl'; Bytes = $utf8.GetBytes("Процедура Старая()`nКонецПроцедуры") }
            ) -Message 'Печать v1'
            $c2 = New-GhCommit -Gh $gh -Parent $c1 -Changes @(
                [pscustomobject]@{ Path = 'processings/Печать/Ext/ObjectModule.bsl'; Bytes = $utf8.GetBytes("// ** 20261205 Новая метка печати`nПроцедура Новая()`nКонецПроцедуры") }
            ) -Message 'Печать v2'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $c2 -Create

            [System.IO.File]::WriteAllText((Join-Path $sb 'git\ext\state.json'), (ConvertTo-Json @{ commit = $c1 }), $utf8)
            $com1 = New-ComState -TempHash 'h2' -ProdHash 'h1' -TempProcessings @((New-PrintProcessing '2' 'печать v2')) -ProdProcessings @((New-PrintProcessing '1' 'печать v1'))
            $r1 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '2'; oldversion = '1' }) } -Com $com1 -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r1
            Check ($r1.ExitCode -eq 0) ("первое обновление: код {0}, ждали 0" -f $r1.ExitCode)
            $rec1 = Get-DeployRecord $sb
            Check ($null -ne $rec1 -and $rec1.gitCommit -eq $c1) ("в deploy.json первого запуска не записан gitCommit {0}" -f $c1)
            $dumpCalls1 = Get-Calls $r1 @('/DumpExternalDataProcessorOrReportToFiles')
            Check ($dumpCalls1.Count -eq 0) ("режим git не должен выгружать обработки через Конфигуратор: {0}" -f $dumpCalls1.Count)

            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            [System.IO.File]::WriteAllText((Join-Path $sb 'git\ext\state.json'), (ConvertTo-Json @{ commit = $c2 }), $utf8)
            $com2 = New-ComState -TempHash 'h3' -ProdHash 'h2' -TempProcessings @((New-PrintProcessing '3' 'печать v3')) -ProdProcessings @((New-PrintProcessing '2' 'печать v2'))
            $r2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '3'; oldversion = '2' }) } -Com $com2 -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r2
            Check ($r2.ExitCode -eq 0) ("второе обновление: код {0}, ждали 0" -f $r2.ExitCode)
            $dumpCalls2 = Get-Calls $r2 @('/DumpExternalDataProcessorOrReportToFiles')
            Check ($dumpCalls2.Count -eq 0) ("во втором запуске режим git не должен вызывать Конфигуратор для обработок: {0}" -f $dumpCalls2.Count)
            $rec2 = Get-DeployRecord $sb
            Check ($null -ne $rec2 -and $rec2.gitCommit -eq $c2) ("в deploy.json второго запуска не записан gitCommit {0}" -f $c2)
            $html = [System.IO.File]::ReadAllText((Join-Path $rec2.Dir 'article.html'), $utf8)
            Check ($html.Contains("compare/$c1...$c2")) 'в отчёте нет ссылки GitHub compare base...head'
            Check ($html.Contains('История изменений Печать в Git')) 'в отчёте нет ссылки на историю изменений обработки в Git'
            Check ($html.Contains('МодульОбъекта') -or $html.Contains('20261205 Новая метка печати')) 'в отчёте нет деталей diff из Git'
        }
    },
    @{
        Name = 'deploy-perf-report-off'
        Text = 'DeployReportProcessingDiff=off: в отчёте таблица обработок и ссылка на Git без выгрузок Конфигуратора и без GitHub compare'
        Run = {
            param($Name)
            $cfg = $deployConfig.Clone()
            $cfg['DeployReportProcessingDiff'] = 'off'
            $cfg['ExtensionsRepo'] = 'owner/ext'
            $sb = New-Sandbox $Name -Config $cfg
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1' -TempProcessings @((New-PrintProcessing '2' 'печать v2')) -ProdProcessings @((New-PrintProcessing '1' 'печать v1'))
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '2'; oldversion = '1' }) } -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0" -f $r.ExitCode)
            $dumpCalls = Get-Calls $r @('/DumpExternalDataProcessorOrReportToFiles')
            Check ($dumpCalls.Count -eq 0) ("режим off не должен вызывать Конфигуратор для обработок: {0}" -f $dumpCalls.Count)
            $rec = Get-DeployRecord $sb
            $html = [System.IO.File]::ReadAllText((Join-Path $rec.Dir 'article.html'), $utf8)
            Check ($html.Contains('История изменений Печать в Git') -and $html.Contains('/commits/main/processings/')) 'в отчёте off нет ссылки на историю обработки в Git'
        }
    },
    @{
        Name = 'deploy-perf-eventlog-skip-and-cache'
        Text = 'ProcessingEventLogDays=0 пропускает скан ЖР UnloadEventLog, а epf-cache переиспользует уже выгруженный .epf по хешу'
        Run = {
            param($Name)
            $cfg = $deployConfig.Clone()
            $cfg['ProcessingEventLogDays'] = 0
            $sb = New-Sandbox $Name -Config $cfg
            $proc = New-PrintProcessing '2' 'печать v2 cached'
            $proc['fileUpdatedAt'] = ''
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1' -TempProcessings @($proc) -ProdProcessings @((New-PrintProcessing '1' 'печать v1'))
            $com.bases.erp_temp_test['processingEvents'] = @(
                @{ at = '2026-12-01T10:00:00'; ref = '11111111-1111-1111-1111-111111111111'; event = '_$Data$_.Update' }
            )
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '2'; oldversion = '1' }) } -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0" -f $r.ExitCode)
            $outText = $r.Output -join "`n"
            Check (-not ($outText -match '\(файл,\s*ЖР\)')) 'при ProcessingEventLogDays=0 скан ЖР должен пропускаться'
            $cacheDir = Join-Path $sb 'deploy\epf-cache'
            $cachedFiles = @(Get-ChildItem -LiteralPath $cacheDir -Filter '*.bin' -File -ErrorAction SilentlyContinue)
            Check ($cachedFiles.Count -ge 1) 'файл обработки не сохранён в deploy\epf-cache'

            # Повторный запуск с тем же хешем обработки должен взять файл из epf-cache.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $r2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '2'; oldversion = '1' }) } -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check ($r2.ExitCode -eq 0) ("второй запуск: код {0}, ждали 0" -f $r2.ExitCode)
            $cacheHits = @(Get-ChildItem -LiteralPath $cacheDir -Filter '*.bin' -File)
            Check ($cacheHits.Count -eq $cachedFiles.Count) 'epf-cache должен переиспользовать прежний файл без дубликатов'
        }
    },
    @{
        Name = 'deploy-perf-regepfbatch-and-newmeta'
        Text = 'BatchProcessingRegister на рабочей записывает 2+ обработки за один сеанс regepfbatch и передаёт 7-ю колонку new-meta.json для новой обработки'
        Run = {
            param($Name)
            $cfg = $deployConfig.Clone()
            $cfg['BatchProcessingRegister'] = $true
            $sb = New-Sandbox $Name -Config $cfg
            $p1 = New-PrintProcessing '2' 'печать v2'
            $p2 = @{ objName = 'НовОтчёт'; title = 'Новый отчёт'; version = '1.0'; kind = 'Отчёт'; content = 'новый отчёт v1'; schedules = @('Ежедневно') }
            $com = New-ComState -TempHash 'h1' -ProdHash 'h1' -TempProcessings @($p1, $p2) -ProdProcessings @((New-PrintProcessing '1' 'печать v1'))
            $fake = @{
                regepf = @(
                    @{ status = 'done'; isnew = '1'; objversion = '1.0' },
                    @{ status = 'done'; isnew = '0'; objversion = '2'; oldversion = '1' }
                )
            }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить только внешние' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0, 1) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0" -f $r.ExitCode)
            $batchCalls = Get-Calls $r @('regepfbatch', 'manifest=')
            $singleCalls = Get-Calls $r @('regepf;')
            Check ($batchCalls.Count -eq 1) ("ждали 1 вызов regepfbatch, было {0}" -f $batchCalls.Count)
            Check ($singleCalls.Count -eq 0) ("одиночных regepf быть не должно, было {0}" -f $singleCalls.Count)
            $rec = Get-DeployRecord $sb
            $manifestPath = Join-Path $rec.Dir 'epf\batch_1\manifest.tsv'
            Check (Test-Path -LiteralPath $manifestPath) 'нет manifest.tsv для пакета'
            $rows = @([System.IO.File]::ReadAllLines($manifestPath, $utf8))
            Check ($rows.Count -eq 2) ("в manifest.tsv ждали 2 строки, было {0}" -f $rows.Count)
            $newRow = @($rows | Where-Object { $_ -match 'НовОтчёт' } | Select-Object -First 1)
            Check ($newRow.Count -eq 1) 'в manifest.tsv не найдена строка НовОтчёт'
            $colsNew = $newRow[0].Split("`t")
            Check ($colsNew.Count -eq 7) ("в строке manifest.tsv ждали 7 колонок, было {0}" -f $colsNew.Count)
            Check ($colsNew[6] -and (Test-Path -LiteralPath $colsNew[6])) ("7-я колонка manifest.tsv должна указывать на new-meta.json новой обработки: {0}" -f $colsNew[6])
        }
    },
    @{
        Name = 'deploy-perf-deferred-lock-and-fast-mirror'
        Text = 'backup и take выполняются до блокировки входа sessionsDenied=1, а mirror копирует применённое расширение без повторной выгрузки erp_base'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig.Clone()
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0" -f $r.ExitCode)
            $clock = { param([string]$Text) [timespan]::ParseExact($Text, 'hh\:mm\:ss\.fff', [System.Globalization.CultureInfo]::InvariantCulture) }
            $locks = @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' })
            Check ($locks.Count -gt 0) 'блокировка sessionsDenied=1 не ставилась'
            $lockTime = & $clock ($locks[0].Split("`t")[0])
            $backups = @($r.Calls | Where-Object { $_.Line.Contains('/DumpCfg') -and $_.Line.Contains('before\') })
            $takes = @($r.Calls | Where-Object { $_.Line.Contains('/DumpCfg') -and $_.Line.Contains('erp_temp_test_') })
            $loads = @($r.Calls | Where-Object { $_.Line.Contains('/LoadCfg') -and $_.Line.Contains('-Extension Адаптация') })
            Check ($backups.Count -eq 1 -and $takes.Count -eq 1 -and $loads.Count -eq 1) ("вызовов backup=$($backups.Count) take=$($takes.Count) load=$($loads.Count)")
            Check ((& $clock $backups[0].Time) -le $lockTime) 'резервная копия backup шла после блокировки входа'
            Check ((& $clock $takes[0].Time) -le $lockTime) 'выгрузка take из temp шла после блокировки входа'
            Check ($lockTime -le (& $clock $loads[0].Time)) 'загрузка LoadCfg шла до блокировки входа'
            $unlocks = @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=0' })
            $unlockTime = & $clock ($unlocks[-1].Split("`t")[0])
            $prodDumpsAfterUnlock = @($r.Calls | Where-Object { $_.Line.Contains('/DumpConfigToFiles') -and $_.Line.Contains('fake\erp_base') -and (& $clock $_.Time) -ge $unlockTime })
            Check ($prodDumpsAfterUnlock.Count -eq 0) 'mirror после снятия блокировок не должен заново выгружать erp_base через Конфигуратор'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\mirror\erp_base\Адаптация\Configuration.xml')) 'mirror Configuration.xml не сохранён'
            Check (([System.IO.File]::ReadAllText((Join-Path $sb 'deploy\mirror\erp_base\Адаптация\hash.txt')).Trim()) -eq 'h2') 'mirror hash.txt не обновлён до h2'
        }
    },
    @{
        Name = 'deploy-perf-apply-check-ignore'
        Text = 'CheckIgnoreExtensions убирает замечания стороннего расширения (БазаЗнанийERP) из параллельной проверки применимости, оставляя замечания своих расширений'
        Run = {
            param($Name)
            $cfg = $deployConfig.Clone()
            $cfg['CheckIgnoreExtensions'] = @('БазаЗнанийERP')
            $sb = New-Sandbox $Name -Config $cfg
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1'
            $bzLine = 'БазаЗнанийERP (1.1.0.15): Не найден метод "ПолучитьНаименованияСтандартныхРазделовПоиска", указанный в аннотации метода "БЗ_ПолучитьНаименованияСтандартныхРазделовПоиска".'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Fake @{
                designer = @(@{ match = @('/CheckCanApplyConfigurationExtensions', 'erp_base'); exit = 0; log = $bzLine })
            } -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0" -f $r.ExitCode)
            $outText = $r.Output -join "`n"
            Check ($outText -match '\[OK\s*\]\s+Проверка применимости:\s+замечаний нет \(проигнорировано 1\)') ("ждали OK Проверка применимости с проигнорировано 1, вывод:`n" + $outText)
            $runLog = [System.IO.File]::ReadAllText((Join-Path (Get-DeployRecord $sb).Dir 'run.log'), $utf8)
            Check ($runLog.Contains('[CheckIgnore]')) 'проигнорированная строка должна остаться в run.log'
        }
    },
    @{
        Name = 'deploy-perf-eventlog-auto-days'
        Text = 'ProcessingEventLogDays=auto: без истории обновлений берёт 5 дней, при прошлом обновлении 3 дня назад ставит глубину 3 дн.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig.Clone()
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1' -TempProcessings @((New-PrintProcessing '2' 'печать v2')) -ProdProcessings @((New-PrintProcessing '1' 'печать v1'))
            $r1 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '2'; oldversion = '1' }) } -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r1
            Check ($r1.ExitCode -eq 0) ("первый запуск: код {0}, ждали 0" -f $r1.ExitCode)
            $rec1 = Get-DeployRecord $sb
            $log1 = [System.IO.File]::ReadAllText((Join-Path $rec1.Dir 'run.log'), $utf8)
            Check ($log1.Contains('ЖР обработок: глубина 5 дн.')) ("без истории ожидалась глубина 5 дн.; run.log:`n" + $log1)

            Remove-Item -LiteralPath $rec1.Dir -Recurse -Force
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $ago = (Get-Date).AddDays(-3)
            $agoId = $ago.ToString('yyyyMMdd-HHmmss')
            $agoDir = Join-Path $sb ('deploy\' + $agoId)
            New-Item -ItemType Directory -Path $agoDir -Force | Out-Null
            $agoRec = @{
                runId = $agoId; time = $ago.ToString('yyyy-MM-ddTHH:mm:ss'); base = 'erp_base'; tempBase = 'erp_temp_test'
                target = $script:ProdTargetId; mode = '1'; outcome = 'updated'; rollbackOf = ''; user = ''; gate = $null
                riskAccepted = $false; risks = @(); extensions = @(); processings = @(); light = @(); article = ''
            }
            [System.IO.File]::WriteAllText((Join-Path $agoDir 'deploy.json'), ($agoRec | ConvertTo-Json -Depth 4), $utf8)
            $com2 = New-ComState -TempHash 'h3' -ProdHash 'h2' -TempProcessings @((New-PrintProcessing '3' 'печать v3')) -ProdProcessings @((New-PrintProcessing '2' 'печать v2'))
            $r2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake @{ regepf = @(@{ status = 'done'; objversion = '3'; oldversion = '2' }) } -Com $com2 -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r2
            Check ($r2.ExitCode -eq 0) ("второй запуск: код {0}, ждали 0" -f $r2.ExitCode)
            $rec2 = Get-DeployRecord $sb
            $log2 = [System.IO.File]::ReadAllText((Join-Path $rec2.Dir 'run.log'), $utf8)
            Check ($log2.Contains('ЖР обработок: глубина 3 дн.')) ("при давности 3 дн. ожидалась глубина 3 дн.; run.log:`n" + $log2)
        }
    },
    @{
        Name = 'deploy-perf-regepfbatch-timings'
        Text = 'regepfbatch передаёт в deploy-pipeline собственное время elapsedms каждой обработки (а без elapsedms — долю общего времени пакета), не дублируя общее время пакета'
        Run = {
            param($Name)
            $cfg = $deployConfig.Clone()
            $cfg['BatchProcessingRegister'] = $true
            $sb = New-Sandbox $Name -Config $cfg
            $p1 = New-PrintProcessing '2' 'печать v2'
            $p2 = @{ objName = 'НовОтчёт'; title = 'Новый отчёт'; version = '1.0'; kind = 'Отчёт'; content = 'новый отчёт v1'; schedules = @('Ежедневно') }
            $com = New-ComState -TempHash 'h1' -ProdHash 'h1' -TempProcessings @($p1, $p2) -ProdProcessings @((New-PrintProcessing '1' 'печать v1'))
            $fake = @{
                regepf = @(
                    @{ status = 'done'; isnew = '1'; objversion = '1.0'; elapsedms = '3210' },
                    @{ status = 'done'; isnew = '0'; objversion = '2'; oldversion = '1'; elapsedms = '15400' }
                )
            }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить только внешние' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0, 1) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0" -f $r.ExitCode)
            $pipeLines = @($r.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json } | Where-Object { $_.PSObject.Properties['kind'] -and $_.kind -eq 'deployPlan' })
            Check ($pipeLines.Count -gt 0) 'нет событий deployPlan'
            $finalNodes = @($pipeLines[-1].nodes)
            $nNew = @($finalNodes | Where-Object { $_.title -eq 'Записать в справочник НовОтчёт' } | Select-Object -First 1)
            $nOld = @($finalNodes | Where-Object { $_.title -eq 'Записать в справочник Печать' } | Select-Object -First 1)
            Check ($nNew.Count -eq 1 -and $nOld.Count -eq 1) 'не найдены шаги Записать в справочник для пакетных обработок'
            Check ($nNew[0].elapsedSeconds -eq 3 -and $nOld[0].elapsedSeconds -eq 15) ("ждали elapsedSeconds 3 и 15, получили $($nNew[0].elapsedSeconds) и $($nOld[0].elapsedSeconds)")

            $sbFb = New-Sandbox ($Name + '-fb') -Config $cfg
            $fakeFb = @{
                regepf = @(
                    @{ status = 'done'; isnew = '1'; objversion = '1.0' },
                    @{ status = 'done'; isnew = '0'; objversion = '2'; oldversion = '1' }
                )
            }
            $rFb = Invoke-Script -Sandbox $sbFb -Script 'deploy.ps1' -Fake $fakeFb -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить только внешние' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0, 1) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $rFb
            Check ($rFb.ExitCode -eq 0) ("fallback: код {0}, ждали 0" -f $rFb.ExitCode)
        }
    },
    @{
        Name = 'deploy-perf-ibcmd-git-snapshot-root'
        Text = 'Add-GitProcessingSnapshot -> Get-ProcessingDump передаёт в Invoke-IbcmdExportEpf корень гейта $script:Root, а не параметр $Root (папку processings)'
        Run = {
            param($Name)
            $dir = Join-Path $workRoot $Name
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
            $gateRoot = Join-Path $dir 'gate-root'
            $workProc = Join-Path $gateRoot 'git\ext\work\processings'
            $epfDir = Join-Path $dir 'epf'
            $runDir = Join-Path $dir 'run'
            New-Item -ItemType Directory -Path $gateRoot, $epfDir, $runDir -Force | Out-Null
            $epfFile = Join-Path $epfDir 'p1.epf'
            [System.IO.File]::WriteAllBytes($epfFile, [byte[]]@(1, 2, 3))

            $deployAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ciRoot 'deploy.ps1'), [ref]$null, [ref]$null)
            foreach ($fnName in @('Get-ProcessingDump', 'Add-GitProcessingSnapshot')) {
                $fnAst = $deployAst.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $fnName }, $false) | Select-Object -First 1
                Check ($null -ne $fnAst) ("не найдена функция $fnName")
                . ([scriptblock]::Create($fnAst.Extent.Text))
            }

            $script:Root = $gateRoot
            $script:RunDir = $runDir
            $script:UseIbcmdMetaIb = $true
            $script:V8 = 'fake1cv8.exe'
            $script:IbcmdExe = 'fakeibcmd.exe'
            $script:GitBinaryShas = @{}
            $timeoutLoadSec = 60
            $Utf8Bom = $utf8Bom

            $captured = [ordered]@{ IbcmdRoots = @(); DesignerCalls = 0 }
            function Write-RunLog { param([string]$Message) }
            function Write-Line { param([string]$Message) }
            function Test-UiStop {}
            function Add-GitSnapshotFiles { param([hashtable]$Files, [string]$Dir, [string]$Prefix) }
            function Get-GitProcessingManifest { param($Items, $Folders) return '[]' }
            function Get-GitProcessingFolders { param($Items) return @{ 'ref-1' = 'ТестОбработка' } }
            function Export-Processings {
                New-Item -ItemType Directory -Path $epfDir -Force | Out-Null
                [System.IO.File]::WriteAllBytes($epfFile, [byte[]]@(1, 2, 3))
                return [pscustomobject]@{
                    Ok = $true; Extensions = @(); ExtensionsOk = $true; ActionDone = @(); ActionDoneOk = $true
                    Items = @([pscustomobject]@{ Ref = 'ref-1'; ObjName = 'ТестОбработка'; Title = 'Тест'; Hash = 'hash1'; File = $epfFile })
                }
            }
            function Invoke-IbcmdExportEpf {
                param([string]$RootDir, [string]$V8Exe, [string]$IbcmdExe, [string]$File, [string]$OutDir, [string]$LogPath, [int]$TimeoutSec)
                $captured.IbcmdRoots += $RootDir
                New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $OutDir 'ТестОбработка.xml'), '<MetaDataObject/>', $utf8Bom)
                return [pscustomobject]@{ Ok = $true; Seconds = 1; NeedsSync = $false; Reason = '' }
            }
            function Invoke-Designer {
                $captured.DesignerCalls++
                return [pscustomobject]@{ ExitCode = 1; Text = 'unexpected' }
            }

            $files = @{}
            $null = Add-GitProcessingSnapshot -Files $files -BaseName 'erp_temp_test' -Root $workProc -EpfDir $epfDir -Source 'temp'
            Check ($captured.IbcmdRoots.Count -eq 1 -and $captured.IbcmdRoots[0] -eq $gateRoot) ("ждали RootDir=$gateRoot, получили: $($captured.IbcmdRoots -join ', ')")
            Check ($captured.DesignerCalls -eq 0) ("не должно быть отката на Конфигуратор: $($captured.DesignerCalls)")
        }
    },
    @{
        Name = 'deploy-perf-git-processing-cache-incremental'
        Text = 'Add-GitProcessingSnapshot сохраняет processings.cache.json после каждой выгрузки и при повторе пропускает уже выгруженные обработки'
        Run = {
            param($Name)
            $dir = Join-Path $workRoot $Name
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
            $workProc = Join-Path $dir 'work\processings'
            $epfDir = Join-Path $dir 'epf'
            New-Item -ItemType Directory -Path $workProc, $epfDir -Force | Out-Null
            $epf1 = Join-Path $epfDir 'p1.epf'
            $epf2 = Join-Path $epfDir 'p2.epf'
            [System.IO.File]::WriteAllBytes($epf1, [byte[]]@(1))
            [System.IO.File]::WriteAllBytes($epf2, [byte[]]@(2))

            $deployAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ciRoot 'deploy.ps1'), [ref]$null, [ref]$null)
            $fnAst = $deployAst.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Add-GitProcessingSnapshot' }, $false) | Select-Object -First 1
            Check ($null -ne $fnAst) 'не найдена Add-GitProcessingSnapshot'
            . ([scriptblock]::Create($fnAst.Extent.Text))

            $script:V8 = 'fake1cv8.exe'
            $script:GitBinaryShas = @{}
            $Utf8Bom = $utf8Bom
            $state = [ordered]@{ FailSecond = $true; Dumped = @() }

            function Write-RunLog { param([string]$Message) }
            function Write-Line { param([string]$Message) }
            function Test-UiStop {}
            function Add-GitSnapshotFiles { param([hashtable]$Files, [string]$Dir, [string]$Prefix) }
            function Get-GitProcessingManifest { param($Items, $Folders) return '[]' }
            function Get-GitProcessingFolders { param($Items) return @{ 'ref-1' = 'А_Первая'; 'ref-2' = 'Б_Вторая' } }
            function Export-Processings {
                return [pscustomobject]@{
                    Ok = $true; Extensions = @(); ExtensionsOk = $true; ActionDone = @(); ActionDoneOk = $true
                    Items = @(
                        [pscustomobject]@{ Ref = 'ref-1'; ObjName = 'А_Первая'; Title = 'Первая'; Hash = 'h1'; File = $epf1 },
                        [pscustomobject]@{ Ref = 'ref-2'; ObjName = 'Б_Вторая'; Title = 'Вторая'; Hash = 'h2'; File = $epf2 }
                    )
                }
            }
            function Get-ProcessingDump {
                param([string]$File, [string]$Dir, [string]$Title)
                $leaf = Split-Path -Leaf $Dir
                $state.Dumped += $leaf
                if ($leaf -eq 'Б_Вторая' -and $state.FailSecond) { return '' }
                New-Item -ItemType Directory -Path $Dir -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $Dir ($leaf + '.xml')), '<MetaDataObject/>', $utf8Bom)
                return $Dir
            }

            $err = ''
            try { $null = Add-GitProcessingSnapshot -Files @{} -BaseName 'erp_temp_test' -Root $workProc -EpfDir $epfDir -Source 'temp' }
            catch { $err = $_.Exception.Message }
            Check ($err -match 'не выгрузилась') 'ожидался сбой на второй обработке'
            $cacheFile = Join-Path $dir 'work\processings.cache.json'
            Check (Test-Path -LiteralPath $cacheFile) 'processings.cache.json должен сохраниться инкрементально после первой обработки'
            $cacheObj = [System.IO.File]::ReadAllText($cacheFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($cacheObj.'А_Первая' -eq 'h1|fake1cv8.exe') ("в кеше ждали А_Первая=h1|fake1cv8.exe, получили: $($cacheObj.'А_Первая')")

            $state.FailSecond = $false
            $state.Dumped = @()
            $null = Add-GitProcessingSnapshot -Files @{} -BaseName 'erp_temp_test' -Root $workProc -EpfDir $epfDir -Source 'temp'
            Check (($state.Dumped -join ',') -eq 'Б_Вторая') ("повтор должен выгружать только Б_Вторая, а выгружал: $($state.Dumped -join ',')")
        }
    }
)
