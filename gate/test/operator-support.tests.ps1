#requires -Version 5.1

@(
    @{
        Name = 'operator-support-update'
        Text = 'Обновление указывает этап и способ исправить ошибку комплекта или файла токена.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ UpdateRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt' }
            $release = New-FakeGateRelease -Sandbox $sb -Name $Name
            $bad = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Arguments '-Tag gate-20000101.000000'
            $message = $bad.Output -join "`n"
            Check ($bad.ExitCode -eq 1 -and $message -match 'SHA-256' -and $message -match 'скачай|скачайте|скачать|скачивание' -and $message -match 'установщик') 'при неверной сумме неясно, началась ли установка и как повторить скачивание'
            $token = Join-Path $sb 'secrets\github.txt'
            [IO.File]::WriteAllText($token, 'broken-secret-marker')
            $bad = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Arguments '-List'
            $message = (@($bad.Output) + @($bad.Stderr)) -join "`n"
            $shownPath = [regex]::Match($message, 'токен из (?<path>[^\r\n]+?) под текущей').Groups['path'].Value
            Check ($bad.ExitCode -eq 1 -and $message -match 'Windows' -and $message -match 'Настройки') 'при нечитаемом токене нет способа записать токен заново'
            Check ([IO.Path]::IsPathRooted($shownPath) -and [IO.File]::Exists($shownPath) -and [IO.File]::ReadAllText($shownPath) -ceq 'broken-secret-marker') 'путь из сообщения не ведёт к файлу токена этой песочницы'
            Check (-not $message.Contains('broken-secret-marker')) 'содержимое файла токена попало на экран'
        }
    }
    @{
        Name = 'operator-support-action-register'
        Text = 'Ответы BSL о регистре выполненных действий объясняются в сообщении рабочей проверки.'
        Run = {
            param($Name)
            . (Join-Path $ciRoot 'post-update.ps1')
            $cases = @{ notset = 'задайте'; missing = 'в базе нет'; nodimension = 'измерения Действие' }
            foreach ($status in $cases.Keys) {
                $protocol = @("done-register=$status", 'action=sample|notrun', 'status=failed')
                $reason = try { Assert-ActionResult -Lines $protocol -Ids @('sample'); '' } catch { $_.Exception.Message }
                Check ($reason -match 'ActionsRegister' -and $reason -match $cases[$status]) ("для done-register={0} нет причины и настройки для исправления" -f $status)
            }
            Assert-ActionResult -Lines @('done-register=ok','action=sample|already','status=ok') -Ids @('sample')
        }
    }
    @{
        Name = 'operator-support-maintenance'
        Text = 'Ошибки расписания, локального журнала и блокировки показывают место проверки и дальнейшее действие.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $night = Invoke-Script -Sandbox $sb -Script nightly.ps1 -Arguments '-Install -At 25:99'
            Check ($night.ExitCode -eq 1 -and ($night.Output -join '|') -match 'NightlyAt|-At\s+ЧЧ:ММ') 'некорректное время расписания: нет указания, где исправить'
            . (Join-Path $sb 'operations.ps1')
            $absent = Join-Path $sb 'missing-dir'
            $record = [pscustomobject]@{Dir=$absent; Name='sample'; Next=0}
            $warning = [string](Write-OperationEvent $record 'finish' 3>&1)
            Check ($warning.Contains($absent) -and $warning -match 'finish' -and $warning -match 'проверьте') 'предупреждение о недоступном журнале не называет папку, событие и действие'
            . (Join-Path $sb 'locks.ps1')
            $reason = try { Set-GateSessionLock (New-GateLockState) $null (Get-Date) (Get-Date) 'sample-code' '' { @{SessionsDenied=$true} }; '' } catch { $_.Exception.Message }
            Check ($reason -match 'уже установлена' -and $reason -match 'консоли кластера' -and $reason -match 'владельц') 'при чужой блокировке нет указания, как проверить её владельца'
            Check (-not $reason.Contains('sample-code')) 'код блокировки попал в предупреждение'
        }
    }
    @{
        Name = 'operator-support-worker'
        Text = 'Исполнитель приёмки различает успешный выход без журнала и ошибку процесса.'
        Run = {
            param($Name)
            . (Join-Path $ciRoot 'delivery-designer.ps1')
            $work = Join-Path $workRoot $Name
            [void][IO.Directory]::CreateDirectory($work)
            $log = Join-Path $work 'dump.log'
            $profile = @{ Designer='fake.exe'; Server='localhost'; Base='worker_test'; User='reader'; Password='worker-password-marker' }
            $fake = [pscustomobject]@{ ExitCode=0; Handle=0 }
            Add-Member -InputObject $fake -MemberType ScriptMethod -Name WaitForExit -Value { return $true }
            Add-Member -InputObject $fake -MemberType ScriptMethod -Name Dispose -Value {}
            function Start-Process { $fake }
            $reason = try { Invoke-WorkerDesigner $profile @('/DumpCfg') $log; '' } catch { $_.Exception.Message }
            Check ($reason.Contains('/DumpCfg') -and $reason.Contains($log) -and $reason -match 'не создал журнал|журнал не создан' -and $reason -match 'запис') 'код 0 без файла журнала выглядит как ошибка Конфигуратора с кодом 0'
            [IO.File]::WriteAllText($log, 'детали')
            $fake.ExitCode = 7
            $reason = try { Invoke-WorkerDesigner $profile @('/DumpCfg') $log; '' } catch { $_.Exception.Message }
            Check ($reason -match 'кодом 7' -and $reason.Contains('/DumpCfg') -and $reason.Contains($log) -and $reason -match 'открой|прочитай') 'при коде ошибки нет операции, действия или пути к журналу'
            Check (-not $reason.Contains($profile.Password)) 'пароль попал в сообщение Конфигуратора'
        }
    }
    @{
        Name = 'operator-support-pwsh-psmodulepath'
        Text = 'Запуск из PowerShell 7 с чужим PSModulePath не ломает Import-PowerShellDataFile в Windows PowerShell 5.1.'
        Run = {
            param($Name)
            $cmdFiles = @(Get-ChildItem -LiteralPath $ciRoot -Filter '*.cmd' -File)
            Check ($cmdFiles.Count -gt 0) 'в папке gate нет .cmd-обёрток'
            foreach ($cmdFile in $cmdFiles) {
                $cmdText = [IO.File]::ReadAllText($cmdFile.FullName)
                Check ($cmdText -match '(?m)^set "PSModulePath="\r?$') ("обёртка {0} не очищает PSModulePath перед запуском powershell.exe" -f $cmdFile.Name)
            }
            $pwshCmd = Get-Command pwsh.exe -CommandType Application -TotalCount 1 -ErrorAction SilentlyContinue
            if ($pwshCmd) {
                $pwshModulePath = (& $pwshCmd.Source -NoProfile -Command '$env:PSModulePath' 2>$null) -join ''
            }
            else {
                $pwshModulePath = 'C:\Program Files\PowerShell\7\Modules;' + $env:PSModulePath
            }
            $savedModulePath = $env:PSModulePath
            try {
                $env:PSModulePath = $pwshModulePath
                $checkOut = & cmd.exe /c ('"{0}"' -f (Join-Path $ciRoot 'check.cmd')) 2>&1
                Check ($LASTEXITCODE -eq 0) ("check.cmd упал с PSModulePath из PowerShell 7 (код {0}): {1}" -f $LASTEXITCODE, (($checkOut | Select-Object -Last 5) -join ' | '))
                $opReport = Join-Path $ciRoot 'operation-report.ps1'
                $exampleCfg = Join-Path $ciRoot 'config.example.psd1'
                $psCmd = ". '$opReport'; `$null = Import-PowerShellDataFile -LiteralPath '$exampleCfg'"
                $directOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $psCmd 2>&1
                Check ($LASTEXITCODE -eq 0) ("Import-PowerShellDataFile упал после подключения operation-report.ps1 (код {0}): {1}" -f $LASTEXITCODE, (($directOut | Select-Object -Last 5) -join ' | '))
            }
            finally {
                $env:PSModulePath = $savedModulePath
            }
        }
    }
    @{
        Name = 'operator-support-menu-exit-closes-ci'
        Text = 'Выбор «Выход» в главном меню отправляет ci.exe событие close для немедленного возврата в терминал.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $r = Invoke-Script -Sandbox $sb -Answers @(@{ Kind = 'one'; Header = '^Гейт расширений:'; Item = '^Выход$' })
            Check ($r.ExitCode -eq 0) ("код выхода {0}, ждали 0" -f $r.ExitCode)
            $closeLine = @($r.Output | Where-Object { $_ -match '^@@ui:\{"kind":"close","restart":false\}$' -or $_ -match '^@@ui:\{"restart":false,"kind":"close"\}$' })
            Check ($closeLine.Count -gt 0) 'при выходе из главного меню не отправлено событие close для ci.exe'
        }
    }
    @{
        Name = 'operator-support-settings-site-migration'
        Text = 'При наличии site-migration\menu.ps1 в «Настройки» доступен переход в настройки баз переноса с -SettingsOnly.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            [IO.File]::WriteAllLines((Join-Path $sb 'config.site.psd1'), [string[]]@('@{', "    MigrationOpeningDate = '2025-01-01'", '}'), $utf8Bom)
            $migDir = Join-Path $sb 'site-migration'
            [void][IO.Directory]::CreateDirectory($migDir)
            $marker = Join-Path $sb 'migration-settings-called.txt'
            [IO.File]::WriteAllLines((Join-Path $migDir 'menu.ps1'), [string[]]@(
                'param([string]$GateRoot, [System.Collections.IDictionary]$GateSettings, [switch]$SettingsOnly)',
                ('[IO.File]::WriteAllText("{0}", ("settingsOnly={{0}}|date={{1}}|root={{2}}" -f [bool]$SettingsOnly, $GateSettings["MigrationOpeningDate"], $GateRoot))' -f ($marker -replace '\\', '\\'))
            ), $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Script 'settings.ps1' -Answers @(
                @{ Kind = 'one'; Header = '^Настройки: '; Item = '^Перенос УТ и бухгалтерии' },
                @{ Kind = 'one'; Header = '^Настройки: '; Item = '^Готово$' }
            )
            Check ($r.ExitCode -eq 0) ("код выхода {0}, ждали 0" -f $r.ExitCode)
            Check (Test-Path -LiteralPath $marker) 'из «Настройки» не вызвался site-migration\menu.ps1'
            if (Test-Path -LiteralPath $marker) {
                $body = [IO.File]::ReadAllText($marker)
                Check ($body -match 'settingsOnly=True' -and $body -match 'date=2025-01-01') ("неверные параметры вызова site-migration\\menu.ps1: {0}" -f $body)
            }
        }
    }
    @{
        Name = 'operator-support-tests-sharding'
        Text = 'Шардинг tests.ps1 покрывает 100% тестов без пропусков и дубликатов и отклоняет неверный индекс шарда.'
        Run = {
            param($Name)
            $testsFile = Join-Path $here 'tests.ps1'
            $all = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $testsFile -ListOnly)
            Check ($LASTEXITCODE -eq 0 -and $all.Count -gt 20) ("tests.ps1 -ListOnly не вернул список тестов (код {0}, строк {1})" -f $LASTEXITCODE, $all.Count)
            $combined = New-Object System.Collections.Generic.List[string]
            for ($s = 1; $s -le 4; $s++) {
                $part = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $testsFile -ListOnly -ShardIndex $s -ShardCount 4)
                Check ($LASTEXITCODE -eq 0 -and $part.Count -gt 0) ("шард {0}/4 не вернул тесты" -f $s)
                foreach ($item in $part) { $combined.Add([string]$item) }
            }
            $unique = @($combined | Select-Object -Unique)
            Check ($combined.Count -eq $all.Count -and $unique.Count -eq $all.Count) ("шарды дали {0} ({1} уник.), ждали {2}" -f $combined.Count, $unique.Count, $all.Count)
            $prevErr = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $testsFile -ListOnly -ShardIndex 5 -ShardCount 4 2>&1
                $badCode = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $prevErr
            }
            Check ($badCode -ne 0) 'tests.ps1 принял ShardIndex больше ShardCount'
        }
    }
)
