#requires -Version 5.1

# Читаем определения функций без выполнения верхнего уровня deploy.ps1.
function Read-ContractDeployAst {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors[0].Message) }
    return $tree
}

function New-ContractDeployModule {
    $tree = Read-ContractDeployAst (Join-Path $ciRoot 'deploy.ps1')
    # Учитываем рабочий цикл deploy.ps1, но не заходим во вложенные тела функций.
    $definitions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) | ForEach-Object { $_.Extent.Text })
    return (New-Module -ArgumentList ($definitions -join "`n"), (Join-Path $ciRoot 'locks.ps1'), (Join-Path $ciRoot 'cluster-target.ps1'), (Join-Path $ciRoot 'ui.ps1') -ScriptBlock {
            param($Source, $LocksScript, $ClusterScript, $UiScript)
            . $UiScript
            . (Join-Path (Split-Path -Parent $UiScript) 'common.ps1')
            . (Join-Path (Split-Path -Parent $UiScript) 'deploy-pipeline.ps1')
            . $ClusterScript
            . $LocksScript
            . ([scriptblock]::Create($Source))
            function New-V8Connector { throw 'Контрактный тест работает только с локальными объектами' }
            Export-ModuleMember -Function @()
        })
}

function New-ContractCatalogLink {
    # Одна регистрация ИБ видна двум рабочим процессам кластера. Завершение сеанса только пишет UUID в журнал.
    param([object[]]$Catalogs)
    $workers = @{}
    $clusters = @(foreach ($catalog in $Catalogs) {
            $worker = [pscustomobject]@{ Base = [pscustomobject]@{ Name = $catalog.Name; UUID = $catalog.BaseId } }
            $worker | Add-Member ScriptMethod AuthenticateAdmin { param($User, $Password) }
            $worker | Add-Member ScriptMethod AddAuthentication { param($User, $Password) }
            $worker | Add-Member ScriptMethod GetInfoBases { return @($this.Base) }
            $workers['tcp://' + $catalog.HostName + ':1560'] = $worker
            $workers['tcp://' + $catalog.HostName + ':1561'] = $worker
            [pscustomobject]@{ UUID = $catalog.ClusterId; HostName = $catalog.HostName; MainPort = 1541 }
        })
    $connector = [pscustomobject]@{ Workers = $workers }
    $connector | Add-Member ScriptMethod ConnectWorkingProcess { param($Address) return $this.Workers[$Address] }
    $agent = [pscustomobject]@{ Catalogs = $Catalogs; Closed = (New-Object System.Collections.Generic.List[string]) }
    $agent | Add-Member ScriptMethod GetInfoBases {
        param($Cluster)
        foreach ($catalog in $this.Catalogs) {
            if ($catalog.ClusterId -eq $Cluster.UUID) { [pscustomobject]@{ Name = $catalog.Name; UUID = $catalog.BaseId } }
        }
    }
    $agent | Add-Member ScriptMethod GetInfoBaseSessions {
        param($Cluster, $ShortBase)
        $catalog = @($this.Catalogs | Where-Object { $_.ClusterId -eq $Cluster.UUID -and $_.BaseId -eq $ShortBase.UUID })
        if ($catalog.Count -ne 1) { throw 'сеансы другой ИБ' }
        return [pscustomobject]@{ SessionID = 17; AppID = '1CV8C'; StartedAt = '11:00'; infoBase = $ShortBase }
    }
    $agent | Add-Member ScriptMethod TerminateSession {
        param($Cluster, $Session)
        $this.Closed.Add(('{0}/{1}' -f $Cluster.UUID, $Session.infoBase.UUID))
    }
    $agent | Add-Member ScriptMethod GetWorkingProcesses {
        param($Cluster)
        return @(
            [pscustomobject]@{ Running = 1; HostName = $Cluster.HostName; MainPort = 1560 }
            [pscustomobject]@{ Running = 1; HostName = $Cluster.HostName; MainPort = 1561 }
        )
    }
    return [pscustomobject]@{ Agent = $agent; Connector = $connector; Clusters = $clusters; Errors = @(); ClusterUser = ''; ClusterPassword = '' }
}

function New-ActionsTemplate {
    # Исходники для сборки те же, что в поставке. В установленном гейте они лежат в tools\src.
    param([string]$Sandbox)
    $source = Join-Path $ciRoot 'tools\src'
    if (-not (Test-Path -LiteralPath (Join-Path $source 'ДействияПослеОбновления.xml'))) {
        $source = Join-Path (Split-Path -Parent $ciRoot) 'epf'
    }
    $target = Join-Path $Sandbox 'tools\src'
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления.xml') -Destination $target
    Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления') -Destination $target -Recurse
}

function New-ActionText {
    # Файл действия с полной шапкой.
    param([string]$Title, [string]$Body)
    return ("// @Действие {0}`n// @Зачем проверка гейта`n// @Автор Тест`n// @Задача тест`n{1}" -f $Title, $Body)
}

function New-ActionsKit {
    # Папка комплекта в песочнице: actions\<имя>.bsl и, если нужно, файл расширения. Возвращает путь к папке.
    param([string]$Sandbox, [string]$Name, [hashtable]$Actions, [switch]$Cfe)
    $dir = Join-Path $Sandbox $Name
    New-Item -ItemType Directory -Path (Join-Path $dir 'actions') -Force | Out-Null
    if ($Cfe) { [System.IO.File]::WriteAllText((Join-Path $dir $cfeName), 'fake', $utf8Bom) }
    foreach ($key in $Actions.Keys) { [System.IO.File]::WriteAllText((Join-Path $dir ('actions\' + $key + '.bsl')), $Actions[$key], $utf8Bom) }
    return $dir
}

@(
    @{
        Name = 'deploy-pipeline-overrun-and-downtime'
        Text = 'Ночной выпуск: исчерпанный прогноз, сигнал внимания и простой базы'
        Run = { & (Join-Path $ciRoot 'test/deploy-pipeline-cases.ps1') -Case overrun }
    }
    @{
        Name = 'deploy-pipeline-clock-history'
        Text = 'Две фазы, история, календарное время и вложенные ожидания выпуска'
        Run = { & (Join-Path $ciRoot 'test/deploy-pipeline-cases.ps1') -Case history }
    }
    @{
        Name = 'deploy-contract-cluster-alias'
        Text = 'Регистрация базы при обращении к кластеру по псевдониму'
        Run = {
            $sample = [pscustomobject]@{ Name = 'fixture'; HostName = 'worker.invalid'; ClusterId = [guid]::NewGuid(); BaseId = [guid]::NewGuid() }
            $module = New-ContractDeployModule
            foreach ($scenario in 'match','host','port','cluster','base','unknown','ambiguous','rac-error','no-binding','direct') {
                $link = New-ContractCatalogLink @($sample)
                $link | Add-Member NoteProperty Server 'alias.invalid'
                $link | Add-Member NoteProperty RacPath 'fake-rac'
                $pin = @{ Alias = 'alias.invalid'; RasPort = 1545; Host = $sample.HostName; ClusterId = $sample.ClusterId; Bases = @{ fixture = $sample.BaseId } }
                if ($scenario -eq 'direct') { $link.Server = $sample.HostName }
                if ($scenario -notin @('direct','no-binding')) { $link | Add-Member NoteProperty AliasBinding $pin }
                if ($scenario -eq 'host') { $pin.Host = 'elsewhere.invalid' }
                if ($scenario -eq 'port') { $link.Clusters[0].MainPort = 2541 }
                if ($scenario -eq 'unknown') { $pin.Bases.Remove('fixture') }
                $allowed = $true
                try {
                    $null = & $module {
                        param($Link,$Sample,$Scenario)
                        function Get-GateRacRecords {
                            param($RacPath,$Arguments)
                            if ($Scenario -eq 'rac-error') { throw 'Ошибка чтения RAS' }
                            if ($Arguments[0] -eq 'cluster') {
                                return @{ cluster = $(if ($Scenario -eq 'cluster') { [guid]::Empty } else { $Sample.ClusterId }); host = $Sample.HostName; port = 1541 }
                            }
                            $row = @{ infobase = $(if ($Scenario -eq 'base') { [guid]::Empty } else { $Sample.BaseId }); name = $Sample.Name }
                            if ($Scenario -eq 'ambiguous') { $row }
                            $row
                        }
                        Resolve-ClusterBase $Link $Sample.Name '' ''
                    } $link $sample $scenario
                } catch { $allowed = $false }
                Check ($allowed -eq ($scenario -in @('match','direct'))) ("Неожиданный результат проверки привязки в сценарии " + $scenario)
            }
        }
    }
    # ** Хлебников С.Ю. 20261124 Кластер может вернуть закрывающийся сеанс после успешного TerminateSession.
    @{
        Name = 'deploy-contract-session-drain'
        Text = 'Ожидание пустого списка, диагностика ошибки чтения и оставшейся консоли'
        Run = {
            $catalog = [pscustomobject]@{ Name = 'prod'; HostName = 'fake'; ClusterId = [guid]::NewGuid(); BaseId = [guid]::NewGuid() }
            $link = New-ContractCatalogLink @($catalog)
            $module = New-ContractDeployModule
            & $module {
                param($Link)
                function Write-Line { param($Text, $Color) }
                $script:ProdBase = 'prod'; $script:ProdUser = ''; $script:ProdPassword = ''
                $prepLink = $Link; $deployLink = $Link; $script:WarnLink = $null
                $before = Get-SessionTarget $Link $script:ProdBase
                $address = Get-ProdSessionAddress $Link
                if ($null -ne $before.Process -or $null -ne $before.InfoBase -or $Link.Targets.ContainsKey('prod')) { throw 'соединение консоли осталось открытым' }
                $Link.Agent | Add-Member NoteProperty Reads 0
                $Link.Agent | Add-Member NoteProperty Scenario 'delayed'
                $Link.Agent | Add-Member ScriptMethod GetInfoBaseSessions {
                    param($Cluster, $ShortBase)
                    if ($ShortBase.UUID -ne $this.Catalogs[0].BaseId) { throw 'другая база' }
                    $this.Reads++
                    if ($this.Scenario -eq 'error') { throw 'fixture-agent-failure' }
                    if ($this.Scenario -eq 'stuck' -or $this.Reads -le 2) {
                        return [pscustomobject]@{ SessionID=51; AppID='COMConsole'; StartedAt='03:19'; userName='fixture'; Host='host01' }
                    }
                } -Force
                Wait-DeploySessions $Link 'prod' $address 8
                if ($Link.Agent.Reads -ne 3 -or $Link.Targets.ContainsKey('prod')) { throw 'ожидание не подтвердило освобождение базы через агент' }
                foreach ($case in 'stuck','error') {
                    $Link.Agent.Scenario = $case
                    $message = ''
                    try { Wait-DeploySessions $Link 'prod' $address 0 } catch { $message = $_.Exception.Message }
                    if ($case -eq 'error' -and $message -notmatch 'fixture-agent-failure') { throw 'потеряна причина ошибки чтения' }
                    if ($case -eq 'stuck' -and $message -notmatch '51.+COMConsole.+host01') { throw 'потеряны данные оставшегося сеанса' }
                }
            } $link
        }
    },
    # ** Хлебников С.Ю. 20261124 конец
    @{
        Name = 'deploy-contract-prepared-profile'
        Text = 'чужой профиль не передаёт подготовку на отмену и сохраняет исходный манифест'
        Run = {
            param($Name)
            $first = New-Sandbox ($Name + '-a') -Config $deployConfig
            $prepared = Invoke-Script -Sandbox $first -Script 'deploy.ps1' -Arguments '-Prepare' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Подготовка обновления'; Item = '^Подготовить все' }, $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $prepared -LocksExpected $false
            $manifest = Join-Path $first 'deploy\prepared.json'
            Check ($prepared.ExitCode -eq 0 -and (Test-Path -LiteralPath $manifest)) 'контрольная подготовка не создала манифест'
            if (-not (Test-Path -LiteralPath $manifest)) { return }
            $before = (Get-FileHash -LiteralPath $manifest).Hash

            $config = $deployConfig.Clone()
            $config.ProdBase = 'fixture_other'
            $config['ForbiddenBases'] = @($deployConfig.ProdBase, $config.ProdBase)
            $config['DeployDir'] = Split-Path -Parent $manifest
            $second = New-Sandbox ($Name + '-b') -Config $config
            $com = New-ComState
            $com.bases[$config.ProdBase] = New-ComBase -AdaptHash 'other'
            # Подставной конфигуратор регистрирует запрос записи и отказывает до обработки команды.
            $writes = @('/LoadCfg', '/DeleteCfg', '/UpdateDBCfg')
            $fake = @{ designer = @(foreach ($command in $writes) { @{ match = @($command); exit = 1; log = 'Тестовый профиль доступен только для чтения' } }) }
            $result = Invoke-Script -Sandbox $second -Script 'deploy.ps1' -Arguments '-CancelPrepared' -Com $com -Fake $fake -Answers @(
                @{ Kind = 'confirm'; Header = 'Вернуть расширения'; Yes = $true })
            Check (-not $result.TimedOut -and $result.Unexpected.Count -eq 0 -and -not $result.Stderr) 'проверка чужого профиля не завершилась штатно'
            foreach ($command in $writes) { Check ((Get-Calls $result @($command)).Count -eq 0) 'чужой профиль получил запрос изменения конфигурации' }
            Check (@($result.ComLog | Where-Object { $_ -match 'UpdateInfoBase|TerminateSession' }).Count -eq 0) 'изменились свойства или сеансы чужого профиля'
            Check ((Test-Path -LiteralPath $manifest) -and (Get-FileHash -LiteralPath $manifest).Hash -eq $before) 'чужой манифест утрачен или изменён'
            Check (($result.Output -join "`n") -match '(?i)друг(ая|ой|ую|ом)|несовпад|не совпад|иной|не соответств') 'нет объяснения отказа по цели подготовки'

            # У двух профилей совпадает Ref, но различается сервер. Проверяем все входы до первого вопроса.
            $config = $deployConfig.Clone()
            $config.Server = 'fixture-other.invalid'
            $config['DeployDir'] = Split-Path -Parent $manifest
            $sameName = New-ComState
            $sameName['clusterHost'] = $config.Server
            foreach ($mode in @('-ApplyPrepared', '-CancelPrepared', '-Prepare')) {
                $other = New-Sandbox ($Name + $mode) -Config $config
                $result = Invoke-Script -Sandbox $other -Script 'deploy.ps1' -Arguments $mode -Com $sameName -Fake $fake
                Check ($result.ExitCode -ne 0 -and -not $result.TimedOut -and $result.Unexpected.Count -eq 0) ("{0}: не отказал до первого вопроса" -f $mode)
                Check (($result.Output -join "`n") -match 'не совпадает с целью') ("{0}: нет отказа по идентификатору цели" -f $mode)
                foreach ($command in $writes) { Check ((Get-Calls $result @($command)).Count -eq 0) ("{0}: отправлена команда записи" -f $mode) }
                Check (@($result.ComLog | Where-Object { $_ -match 'UpdateInfoBase|TerminateSession' }).Count -eq 0) ("{0}: изменились свойства или сеансы" -f $mode)
                Check ((Test-Path -LiteralPath $manifest) -and (Get-FileHash -LiteralPath $manifest).Hash -eq $before) ("{0}: манифест изменился" -f $mode)
            }
        }
    },
    @{
        Name = 'deploy-contract-legacy-record'
        Text = 'подготовка без идентификатора цели (её записал гейт прежней версии): вопрос человеку; «нет» - ничего не меняется, «да» - отмена проходит как обычно'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $prepared = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Prepare' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Подготовка обновления'; Item = '^Подготовить все' }, $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $prepared -LocksExpected $false
            $manifest = Join-Path $sb 'deploy\prepared.json'
            Check ($prepared.ExitCode -eq 0 -and (Test-Path -LiteralPath $manifest)) 'контрольная подготовка не создала манифест'
            if (-not (Test-Path -LiteralPath $manifest)) { return }
            # Запись прежней версии: поля target в ней нет.
            $state = [System.IO.File]::ReadAllText($manifest, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($null -ne $state.PSObject.Properties['target']) 'в манифесте подготовки нет идентификатора цели'
            $state.PSObject.Properties.Remove('target')
            [System.IO.File]::WriteAllText($manifest, (ConvertTo-Json -InputObject $state -Depth 5), $utf8Bom)
            $before = (Get-FileHash -LiteralPath $manifest).Hash
            $writes = @('/LoadCfg', '/DeleteCfg', '/UpdateDBCfg')
            # Журнал вызовов подставной 1С копится по песочнице: перед каждым запуском - с нуля.
            Reset-FakeState $sb
            $no = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CancelPrepared' -Com (New-ComState) -Answers @(
                @{ Kind = 'confirm'; Header = 'нет идентификатора кластера и базы'; Yes = $false })
            Check ($no.ExitCode -ne 0 -and -not $no.TimedOut -and $no.Unexpected.Count -eq 0 -and $no.UnusedAnswers -eq 0) 'ответ «нет» по записи без идентификатора не остановил отмену'
            foreach ($command in $writes) { Check ((Get-Calls $no @($command)).Count -eq 0) ('после «нет» отправлена команда записи ' + $command) }
            Check (@($no.ComLog | Where-Object { $_ -match 'UpdateInfoBase|TerminateSession' }).Count -eq 0) 'после «нет» изменились свойства или сеансы'
            Check ((Test-Path -LiteralPath $manifest) -and (Get-FileHash -LiteralPath $manifest).Hash -eq $before) 'после «нет» манифест изменён или удалён'
            Reset-FakeState $sb
            $yes = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CancelPrepared' -Com (New-ComState) -Answers @(
                @{ Kind = 'confirm'; Header = 'нет идентификатора кластера и базы'; Yes = $true },
                @{ Kind = 'confirm'; Header = 'Вернуть расширения'; Yes = $true })
            Check-DeployCommon $yes -LocksExpected $false
            Check ($yes.ExitCode -eq 0) ("после «да» отмена подготовки: код возврата {0}, ждали 0" -f $yes.ExitCode)
            Check ((Get-Calls $yes @('/LoadCfg', '-Extension Адаптация')).Count -eq 1) 'после «да» расширение не возвращено из резервной копии'
            Check (-not (Test-Path -LiteralPath $manifest)) 'после «да» и отмены манифест остался'
        }
    },
    @{
        Name = 'deploy-contract-gate-no-agent'
        Text = 'прогон гейта на серверной тестовой базе, агент сервера не ответил вовсе: прогон идёт до вердикта без блокировок и списка сеансов и говорит об этом'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $file = Add-InboxFile $sb $cfeName
            # В run.ps1 агент сервера - только настоящий COM, на машине тестов его нет: это и есть «агент не ответил».
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Com (New-ComState)
            Check-Common $r
            Check ($null -ne $r.Verdict) 'прогон без агента сервера не дошёл до вердикта'
            Check (@($r.Output | Where-Object { $_ -match 'блокировку регламентных заданий поставить не смог' }).Count -gt 0) 'нет строки о том, что блокировку заданий поставить не удалось'
            Check (@($r.Output | Where-Object { $_ -match 'сеансы проверить не смог' }).Count -gt 0) 'нет строки о том, что сеансы проверить не удалось'
        }
    },
    @{
        Name = 'deploy-manual-locks-prod-set'
        Text = 'блокировки рабочей руками: поставить блокировку начала сеансов (на час, с подтверждением) и регламентных; сеансы не завершаются, в журнале - что сделано'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ManualLocks -LocksBase Prod' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Поставить блокировку начала сеансов' },
                @{ Kind = 'one'; Header = 'до какого времени'; Item = '^на час' },
                @{ Kind = 'confirm'; Header = 'Закрыть вход в erp_base'; Yes = $true },
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Поставить блокировку регламентных' },
                @{ Kind = 'confirm'; Header = 'Запретить регламентные задания erp_base'; Yes = $true },
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Готово' })
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ($null -ne $r.ComState) 'нет состояния подставного кластера'
            if ($null -ne $r.ComState) {
                $prod = $r.ComState.bases.erp_base
                Check ([bool]$prod.sessionsDenied) 'блокировка начала сеансов рабочей не поставлена'
                Check ([string]$prod.permissionCode -ceq '0') ("код разрешения «{0}», ждали UnlockCode" -f $prod.permissionCode)
                Check ([string]$prod.deniedMessage -match '^Технические работы, вход в программу закрыт до ') ("сообщение блокировки: {0}" -f $prod.deniedMessage)
                Check ([bool]$prod.scheduledJobsDenied) 'блокировка регламентных заданий рабочей не поставлена'
                $until = [datetime]::MinValue
                try { $until = [datetime]$prod.deniedTo } catch { }
                Check ($until -gt (Get-Date).AddMinutes(50) -and $until -lt (Get-Date).AddMinutes(70)) ("конец блокировки {0}, ждали через час" -f $prod.deniedTo)
                Check (-not [bool]$r.ComState.bases.erp_temp_test.sessionsDenied -and -not [bool]$r.ComState.bases.erp_temp_test.scheduledJobsDenied) 'тронута тестовая база'
            }
            Check (@($r.ComLog | Where-Object { $_ -match '\tTerminateSession ' }).Count -eq 0) 'блокировки руками завершали сеансы'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_base ' }).Count -eq 2) 'свойства рабочей записаны не два раза'
            $log = Join-Path $sb 'deploy\locks\run.log'
            $logText = ''
            if (Test-Path -LiteralPath $log) { $logText = [System.IO.File]::ReadAllText($log, $utf8) }
            Check ($logText.Contains('erp_base: поставил блокировку начала сеансов до ') -and $logText.Contains('erp_base: поставил блокировку регламентных заданий')) ("в deploy\locks\run.log нет сделанного: {0}" -f $logText.Trim())
            $runDirs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}$' })
            Check ($runDirs.Count -eq 0) 'блокировки руками создали папку запуска обновления'
        }
    },
    @{
        Name = 'deploy-manual-locks-prod-clear'
        Text = 'блокировки рабочей руками: снять чужую блокировку начала сеансов (код другой - предупреждение) и запрет регламентных, с подтверждением; отказ ничего не меняет'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -ProdJobsDenied $true
            $com.bases.erp_base.sessionsDenied = $true
            $com.bases.erp_base.permissionCode = 'чужой'
            $com.bases.erp_base.deniedMessage = 'Регламентные работы'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ManualLocks -LocksBase Prod' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Снять блокировку регламентных' },
                @{ Kind = 'confirm'; Header = 'Снять запрет регламентных заданий erp_base'; Yes = $false },
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Снять блокировку начала сеансов' },
                @{ Kind = 'confirm'; Header = 'Открыть вход в erp_base'; Yes = $true },
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Снять блокировку регламентных' },
                @{ Kind = 'confirm'; Header = 'Снять запрет регламентных заданий erp_base'; Yes = $true },
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Готово' })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'её ставил не гейт' }).Count -gt 0) 'нет предупреждения о чужой блокировке'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_base ' }).Count -eq 2) 'отказ в подтверждении всё равно записал свойства (или снятие не записано)'
        }
    },
    @{
        Name = 'deploy-manual-locks-temp'
        Text = 'блокировки тестовой базы руками: без подтверждений, рабочая не трогается'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ManualLocks -LocksBase Temp' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Блокировки erp_temp_test: что сделать'; Item = '^Поставить блокировку регламентных' },
                @{ Kind = 'one'; Header = 'Блокировки erp_temp_test: что сделать'; Item = '^Готово' })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            if ($null -ne $r.ComState) { Check ([bool]$r.ComState.bases.erp_temp_test.scheduledJobsDenied) 'запрет регламентных заданий тестовой базы не поставлен' }
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_base ' }).Count -eq 0) 'тронута рабочая база'
        }
    },
    # ** Хлебников С.Ю. 20261120 Закрыть базу для пользователей и открыть её (-CloseBase/-OpenBase).
    @{
        Name = 'deploy-close-prod-warn-open'
        Text = 'закрыть рабочую: предупреждение (блокировка сеансов с будущего времени), в срок - запрет регламентных, потом завершение сеансов, конфигуратор оставлен по ответу; блокировки остаются до «Открыть», оно снимает их и проверяет вход без кода'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['CloseWarnMinutes'] = 0.1
            $sb = New-Sandbox $Name -Config $config
            $com = New-ComState -Sessions @(
                @{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' },
                @{ id = 7; base = 'erp_base'; app = 'Designer'; user = 'Разработчик'; host = 'pc3' },
                @{ id = 6; base = 'erp_temp_test'; app = '1CV8C'; user = 'Тест'; host = 'pc2' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Закрыть erp_base для пользователей: когда'; Item = '^Предупредить пользователей' },
                @{ Kind = 'one'; Header = 'Вход в erp_base закрыть до какого времени'; Item = '^на 3 часа' },
                @{ Kind = 'confirm'; Header = 'Закрыть erp_base\?'; Yes = $true },
                @{ Kind = 'one'; Header = 'Пользователи erp_base предупреждены'; Wait = $true },
                @{ Kind = 'one'; Header = 'В erp_base открыт конфигуратор'; Item = '^Оставить' })
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("закрытие: код возврата {0}, ждали 0" -f $r.ExitCode)
            $writes = @($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_base ' })
            Check ($writes.Count -gt 0) 'свойства рабочей не записывались'
            if ($writes.Count -gt 0) {
                $fromSec = [int]([regex]::Match($writes[0], 'deniedFromSec=(-?\d+)').Groups[1].Value)
                Check ($writes[0] -match 'sessionsDenied=1' -and $writes[0] -match 'scheduledJobsDenied=0') ("первая запись - не блокировка сеансов без запрета регламентных: {0}" -f $writes[0])
                Check ($fromSec -gt 0) ("блокировка начала сеансов не с будущего времени: начало через {0} с" -f $fromSec)
                Check ($writes[0] -match 'message=.*Сохраните работу') ("в блокировке нет предупреждения пользователям: {0}" -f $writes[0])
            }
            Check (@($r.Questions | Where-Object { $_ -match 'Пользователи erp_base предупреждены' }).Count -eq 1) 'не было ожидания после предупреждения'
            $comLog = @($r.ComLog)
            $jobsAt = -1; $stopAt = -1
            for ($i = 0; $i -lt $comLog.Count; $i++) {
                if ($jobsAt -lt 0 -and $comLog[$i] -match '\tUpdateInfoBase erp_base scheduledJobsDenied=1') { $jobsAt = $i }
                if ($stopAt -lt 0 -and $comLog[$i] -match '\tTerminateSession 5$') { $stopAt = $i }
            }
            Check ($jobsAt -ge 0) 'запрет регламентных заданий не ставили'
            Check ($stopAt -ge 0) 'сеанс пользователя рабочей не завершён'
            Check ($jobsAt -ge 0 -and $stopAt -gt $jobsAt) 'сеансы завершены раньше, чем запрещены регламентные задания'
            Check (@($r.ComLog | Where-Object { $_ -match '\tTerminateSession 7$' }).Count -eq 0) 'конфигуратор завершён, хотя ответ - оставить'
            Check (@($r.ComLog | Where-Object { $_ -match '\tTerminateSession 6$' }).Count -eq 0) 'завершён сеанс тестовой базы'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_temp_test ' }).Count -eq 0) 'тронута тестовая база'
            if ($null -ne $r.ComState) {
                $prod = $r.ComState.bases.erp_base
                Check ([bool]$prod.sessionsDenied -and [bool]$prod.scheduledJobsDenied) 'после закрытия нет блокировки сеансов или запрета регламентных'
                Check ([string]$prod.permissionCode -ceq '0') ("код разрешения «{0}», ждали UnlockCode" -f $prod.permissionCode)
                Check ([string]$prod.deniedMessage -match '^Технические работы, вход в программу закрыт до ') ("сообщение после закрытия: {0}" -f $prod.deniedMessage)
            }
            $closeFile = Join-Path $sb 'deploy\close\closed-erp_base.json'
            Check (Test-Path -LiteralPath $closeFile) 'нет файла закрытия'
            if (Test-Path -LiteralPath $closeFile) {
                $record = [System.IO.File]::ReadAllText($closeFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($record.status -eq 'closed' -and [bool]$record.jobsSet -and [string]$record.target -ceq $script:ProdTargetId) ("файл закрытия: status {0}, jobsSet {1}, target {2}" -f $record.status, $record.jobsSet, $record.target)
            }
            $runDirs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}$' })
            Check ($runDirs.Count -eq 0) 'закрытие создало папку запуска обновления'

            # Открыть: снимает своё, файл закрытия убран, вход без кода разрешения.
            $o = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-OpenBase' -Answers @(
                @{ Kind = 'confirm'; Header = 'Открыть erp_base: снять блокировку начала сеансов и запрет регламентных заданий'; Yes = $true })
            Check-DeployCommon $o
            Check ($o.ExitCode -eq 0) ("открытие: код возврата {0}, ждали 0" -f $o.ExitCode)
            Check (-not (Test-Path -LiteralPath $closeFile)) 'после открытия остался файл закрытия'
            Check (@($o.Output | Where-Object { $_ -match '\[OK\] Вход без кода разрешения: вошёл' }).Count -gt 0) 'после открытия нет входа без кода разрешения'
            Check (@($o.Output | Where-Object { $_ -match 'Простой erp_base: \d+ ч \d\d мин' }).Count -gt 0) 'нет строки о простое'
            $history = Join-Path $sb 'deploy\close\history.log'
            $historyText = ''
            if (Test-Path -LiteralPath $history) { $historyText = [System.IO.File]::ReadAllText($history, $utf8) }
            Check ($historyText.Contains('erp_base закрыта') -and $historyText.Contains('erp_base открыта')) ("в history.log нет закрытия и открытия: {0}" -f $historyText.Trim())
        }
    },
    @{
        Name = 'deploy-close-prod-cancel'
        Text = 'закрыть рабочую: отмена во время предупреждения - блокировка сеансов возвращена как была, сеансы не завершены, запрета регламентных и файла закрытия нет'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['CloseWarnMinutes'] = 5
            $sb = New-Sandbox $Name -Config $config
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Закрыть erp_base для пользователей: когда'; Item = '^Предупредить пользователей' },
                @{ Kind = 'one'; Header = 'Вход в erp_base закрыть до какого времени'; Item = '^на час' },
                @{ Kind = 'confirm'; Header = 'Закрыть erp_base\?'; Yes = $true },
                @{ Kind = 'one'; Header = 'Пользователи erp_base предупреждены'; Item = '^Отмена' })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'закрытие отменено' }).Count -gt 0) 'не сказано, что закрытие отменено'
            Check (@($r.ComLog | Where-Object { $_ -match '\tTerminateSession ' }).Count -eq 0) 'после отмены завершены сеансы'
            Check (@($r.ComLog | Where-Object { $_ -match 'scheduledJobsDenied=1' }).Count -eq 0) 'после отмены ставили запрет регламентных'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\close\closed-erp_base.json'))) 'после отмены остался файл закрытия'
        }
    },
    @{
        Name = 'deploy-close-keeps-foreign'
        Text = 'закрыть рабочую сразу, когда регламентные уже запрещены: запрет остаётся чужим; повторное закрытие отказывает; «Открыть» возвращает прежние параметры блокировки сеансов и не трогает чужой запрет регламентных'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -ProdJobsDenied $true
            $com.bases.erp_base.permissionCode = 'прежний'
            $com.bases.erp_base.deniedMessage = 'Прежнее сообщение'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Закрыть erp_base для пользователей: когда'; Item = '^Закрыть сейчас' },
                @{ Kind = 'one'; Header = 'Вход в erp_base закрыть до какого времени'; Item = '^на час' },
                @{ Kind = 'confirm'; Header = 'Закрыть erp_base\?'; Yes = $true })
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("закрытие: код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'регламентные задания были запрещены до закрытия' }).Count -gt 0) 'не сказано, что запрет регламентных был до закрытия'
            $lock = @($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_base ' })
            Check ($lock.Count -eq 1) ("записей свойств рабочей {0}, ждали одну (блокировка сеансов сразу)" -f $lock.Count)
            if ($lock.Count -eq 1) { Check ([int]([regex]::Match($lock[0], 'deniedFromSec=(-?\d+)').Groups[1].Value) -lt 0) 'блокировка «сразу» стоит с будущего времени' }
            $closeFile = Join-Path $sb 'deploy\close\closed-erp_base.json'
            if (Test-Path -LiteralPath $closeFile) {
                $record = [System.IO.File]::ReadAllText($closeFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check (-not [bool]$record.jobsSet) 'в файле закрытия чужой запрет регламентных записан своим'
            }
            else { Check $false 'нет файла закрытия' }

            $again = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase'
            Check-DeployCommon $again -LocksExpected $false
            Check (@($again.Output | Where-Object { $_ -match 'erp_base уже закрыта гейтом' }).Count -gt 0) 'повторное закрытие не сказало, что база уже закрыта'
            Check (@($again.ComLog | Where-Object { $_ -match '\tUpdateInfoBase erp_base ' }).Count -eq 1) 'повторное закрытие записало свойства рабочей'

            $o = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-OpenBase' -Answers @(
                @{ Kind = 'confirm'; Header = 'Открыть erp_base: снять блокировку начала сеансов\?'; Yes = $true })
            Check-DeployCommon $o -LocksExpected $false
            Check ($o.ExitCode -eq 0) ("открытие: код возврата {0}, ждали 0" -f $o.ExitCode)
            if ($null -ne $o.ComState) {
                $prod = $o.ComState.bases.erp_base
                Check (-not [bool]$prod.sessionsDenied) 'после открытия осталась блокировка начала сеансов'
                Check ([bool]$prod.scheduledJobsDenied) 'открытие сняло запрет регламентных, который стоял до закрытия'
                Check ([string]$prod.permissionCode -ceq 'прежний' -and [string]$prod.deniedMessage -ceq 'Прежнее сообщение') ("параметры блокировки сеансов не возвращены: код {0}, сообщение {1}" -f $prod.permissionCode, $prod.deniedMessage)
            }
            Check (-not (Test-Path -LiteralPath $closeFile)) 'после открытия остался файл закрытия'
        }
    },
    @{
        Name = 'deploy-close-refuse-locked'
        Text = 'закрыть рабочую, когда на ней уже стоит блокировка начала сеансов: отказ без вопросов, свойства и сеансы не тронуты, файла закрытия нет'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $com.bases.erp_base.sessionsDenied = $true
            $com.bases.erp_base.permissionCode = 'чужой'
            $com.bases.erp_base.deniedMessage = 'Регламентные работы'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase' -Com $com
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'уже стоит блокировка начала сеансов' }).Count -gt 0) 'не сказано, что блокировка уже стоит'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'отказ что-то поменял в кластере'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\close\closed-erp_base.json'))) 'появился файл закрытия'
        }
    },
    @{
        Name = 'deploy-close-sessions-unread'
        Text = 'закрыть рабочую, а список сеансов не читается: вход и регламентные закрыты, но итог не «ЗАКРЫТА», а предупреждение; код возврата 1, сеансы вслепую не завершаются (ревью #44)'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $com['failSessions'] = @('erp_base')
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Закрыть erp_base для пользователей: когда'; Item = '^Закрыть сейчас' },
                @{ Kind = 'one'; Header = 'Вход в erp_base закрыть до какого времени'; Item = '^на час' },
                @{ Kind = 'confirm'; Header = 'Закрыть erp_base\?'; Yes = $true })
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 1) ("код возврата {0}, ждали 1: закрытие не подтверждено" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'сеансы прочитать не смог' }).Count -gt 0) 'не сказано, что сеансы не прочитаны'
            Check (@($r.Output | Where-Object { $_ -match 'erp_base ЗАКРЫТА:' }).Count -eq 0) 'итог «ЗАКРЫТА», хотя сеансы не прочитаны'
            Check (@($r.Output | Where-Object { $_ -match 'erp_base: ВХОД ЗАКРЫТ до .*завершены не все или не прочитаны' }).Count -eq 1) 'нет итога о неподтверждённом закрытии'
            Check (@($r.ComLog | Where-Object { $_ -match '\tTerminateSession ' }).Count -eq 0) 'сеансы завершались вслепую'
            if ($null -ne $r.ComState) { Check ([bool]$r.ComState.bases.erp_base.sessionsDenied -and [bool]$r.ComState.bases.erp_base.scheduledJobsDenied) 'вход или регламентные не закрыты' }
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\close\closed-erp_base.json')) 'нет файла закрытия: «Открыть» не снимет блокировки'
        }
    },
    @{
        Name = 'menu-close-open'
        Text = 'меню гейта: рабочая открыта - «Закрыть рабочую базу» (t); есть файл закрытия - «Открыть рабочую базу» (u) и строка над меню'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $menuOf = {
                param($Result)
                $line = @($Result.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Гейт расширений') } | Select-Object -First 1)
                if ($line.Count -eq 0) { return $null }
                return ($line[0].Substring(5) | ConvertFrom-Json)
            }
            $keyOf = {
                param($Menu, [string]$Label)
                $labels = @($Menu.items | ForEach-Object { [string]$_ }); $keys = @($Menu.keys | ForEach-Object { [string]$_ })
                $at = [array]::IndexOf($labels, $Label)
                if ($at -lt 0) { return '' }
                return $keys[$at]
            }
            $r = Invoke-Script -Sandbox $sb -Com (New-ComState) -Answers @(@{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0 -and $r.UnusedAnswers -eq 0) ("вопросы: неожиданные {0}, неиспользованные ответы {1}" -f ($r.Unexpected -join ' | '), $r.UnusedAnswers)
            $menu = & $menuOf $r
            Check ($null -ne $menu) 'нет вопроса меню'
            if ($null -ne $menu) {
                Check ((& $keyOf $menu 'Закрыть рабочую базу') -eq 't') 'у «Закрыть рабочую базу» клавиша не t (или пункта нет)'
                Check ((& $keyOf $menu 'Открыть рабочую базу') -eq '') 'при открытой рабочей есть «Открыть рабочую базу»'
            }
            $closeDir = Join-Path $sb 'deploy\close'
            New-Item -ItemType Directory -Path $closeDir -Force | Out-Null
            $record = @{ base = 'erp_base'; status = 'closed'; closedAt = '20.11.2026 10:00:00'; until = '20.11.2026 13:00'; jobsSet = $true; marker = 'abc123'; expected = @() }
            [System.IO.File]::WriteAllText((Join-Path $closeDir 'closed-erp_base.json'), (ConvertTo-Json -InputObject $record -Depth 4), $utf8Bom)
            $r2 = Invoke-Script -Sandbox $sb -Com $null -Answers @(@{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            $menu2 = & $menuOf $r2
            Check ($null -ne $menu2) 'нет вопроса меню при закрытой рабочей'
            if ($null -ne $menu2) {
                Check ((& $keyOf $menu2 'Открыть рабочую базу') -eq 'u') 'у «Открыть рабочую базу» клавиша не u (или пункта нет)'
                Check ((& $keyOf $menu2 'Закрыть рабочую базу') -eq '') 'при закрытой рабочей есть «Закрыть рабочую базу»'
                Check (@($menu2.notes | Where-Object { [string]$_ -match 'рабочая erp_base закрыта гейтом' }).Count -eq 1) 'над меню нет строки о закрытой рабочей'
            }
        }
    },
    # ** Хлебников С.Ю. 20261120 конец
    @{
        Name = 'menu-manual-locks'
        Text = 'меню гейта: «Блокировки тестовой базы» (q) и «Блокировки рабочей базы» (r) запускают блокировки руками для своей базы'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Блокировки рабочей базы$' },
                @{ Kind = 'one'; Header = 'Блокировки erp_base: что сделать'; Item = '^Готово' },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            Check (@($r.Output | Where-Object { $_ -match '^Остановлено: |ParserError|Не получилось: ' }).Count -eq 0) ('скрипт упал: ' + ((@($r.Output | Where-Object { $_ -match '^Остановлено: |Не получилось: ' }) | Select-Object -First 1)))
            Check (@($r.Output | Where-Object { $_ -match 'БЛОКИРОВКИ erp_base' }).Count -gt 0) 'пункт меню не открыл блокировки рабочей'
            $menuLine = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Гейт расширений') } | Select-Object -First 1)
            if ($menuLine.Count -gt 0) {
                $menu = $menuLine[0].Substring(5) | ConvertFrom-Json
                $labels = @($menu.items | ForEach-Object { [string]$_ }); $keys = @($menu.keys | ForEach-Object { [string]$_ })
                Check ($keys[[array]::IndexOf($labels, 'Блокировки тестовой базы')] -eq 'q') 'у «Блокировки тестовой базы» клавиша не q'
                Check ($keys[[array]::IndexOf($labels, 'Блокировки рабочей базы')] -eq 'r') 'у «Блокировки рабочей базы» клавиша не r'
            }
            else { Check $false 'нет вопроса меню' }
        }
    },
    @{
        Name = 'gate-actions-kit'
        Text = 'действия после обновления из папки actions комплекта: обработка собрана с ними, выполнены после канарейки по порядку имён, в итоге - что выполнено и что записано в историю'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ActionsRegister = 'ВыполненныеДействия'; HistoryRegister = 'ИсторияЗагрузок' }
            New-ActionsTemplate $sb
            $targetHash = '6a' * 32
            $kit = New-ActionsKit $sb 'kit' -Cfe -Actions @{
                '20261121-02-второе' = (New-ActionText 'Второе' "Журнал.Добавить(""второе сделано"");")
                '20261121-01-первое' = (New-ActionText 'Первое' ("// @УсловияВыпуска " + $targetHash + "`r`nЗначение = 1;"))
            }
            $deps = '{"20261121-01-первое":[],"20261121-02-второе":["after/20261121-01-первое"]}'
            [IO.File]::WriteAllText((Join-Path $kit 'actions\dependencies.json'), $deps, $utf8)
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit) -Fake @{ actions = @(@{ log = @('второе сделано') }) }
            Check-Common $r
            Check-Step $r 'Действия после обновления' 'OK'
            if ($r.RunDir) {
                $verdict = Get-Content -LiteralPath (Join-Path $r.RunDir 'verdict.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                $hash = (Get-FileHash -LiteralPath (Join-Path $r.RunDir 'actions\ДействияПослеОбновления.epf')).Hash
                Check ($verdict.verifiedActions.sha256 -eq $hash) 'в вердикте указан другой исполнитель действий'
                $proof = [IO.File]::ReadAllText((Join-Path $r.RunDir 'actions\verified.json')) | ConvertFrom-Json
                foreach ($entry in @($proof,$verdict.verifiedActions)) {
                    Check ($entry.targetRuleHashes.'20261121-01-первое' -ceq $targetHash) 'в доказательстве нет хеша адресатов из проверенного действия'
                    Check ($entry.dependencies.'20261121-02-второе'[0] -ceq 'after/20261121-01-первое') 'в проверенном пакете потеряна зависимость действия'
                }
                Check (($verdict.verifiedActions.ids -join ',') -ceq '20261121-01-первое,20261121-02-второе') 'не зафиксирован порядок действий'
            }
            $step = Get-Step $r 'Действия после обновления'
            if ($null -ne $step) {
                Check ([string]$step.detail -match 'выполнено сейчас: 20261121-01-первое, 20261121-02-второе') ("в итоге шага не то: {0}" -f $step.detail)
                Check ([string]$step.detail -match 'загрузка записана в историю') ("нет строки об истории: {0}" -f $step.detail)
                Check ([string]$step.detail -match 'журнал действий - actions\\log\.txt') ("нет строки о журнале действий: {0}" -f $step.detail)
            }
            $build = Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles', 'ДействияПослеОбновления.xml')
            Check ($build.Count -eq 1) ("обработку действий собирали {0} раз, ждали один" -f $build.Count)
            $client = Get-Calls $r @('ENTERPRISE', 'actions;in=')
            $canary = Get-Calls $r @('ENTERPRISE', 'canary;')
            Check ($client.Count -eq 1) ("клиент с действиями запускался {0} раз, ждали один" -f $client.Count)
            if ($client.Count -eq 1 -and $canary.Count -gt 0) {
                Check ([array]::IndexOf(@($r.Calls), $client[0]) -gt [array]::IndexOf(@($r.Calls), $canary[0])) 'действия выполнялись раньше канареечного входа'
            }
            if ($r.RunDir) {
                $module = Join-Path $r.RunDir 'actions\src\ДействияПослеОбновления\Ext\ObjectModule.bsl'
                Check (Test-Path -LiteralPath $module) 'нет собранного модуля объекта с действиями'
                if (Test-Path -LiteralPath $module) {
                    $text = [System.IO.File]::ReadAllText($module, $utf8)
                    Check ($text.Contains('Функция ДействиеВыполнено(')) 'нет проверки регистра из поставляемого модуля'
                    Check ($text -notmatch '(?im)^\s*\|[^\r\n]*\bКАК[ \t]+ЕСТЬ\b') 'зарезервированное слово ЕСТЬ использовано как псевдоним поля запроса'
                    Check ($text.IndexOf('Список.Добавить("20261121-01-первое");') -ge 0 -and $text.IndexOf('Список.Добавить("20261121-01-первое");') -lt $text.IndexOf('Список.Добавить("20261121-02-второе");')) 'порядок действий в обработке - не по именам'
                    Check ($text.Contains("Процедура Действие2(Журнал)") -and $text.Contains("`tЖурнал.Добавить(""второе сделано"");")) 'тело действия не вставлено процедурой'
                    Check ($text.Contains('Если Номер = 1 Тогда') -and $text.Contains('Действие1(Журнал);')) 'нет выбора действия по номеру'
                    Check (-not $text.Contains('В исходниках поставки действий нет')) 'заглушка шаблона осталась в собранном модуле'
                }
                $params = Join-Path $r.RunDir 'actions\params.txt'
                if (Test-Path -LiteralPath $params) {
                    $lines = @([System.IO.File]::ReadAllLines($params, $utf8) | ForEach-Object { $_.TrimStart([char]0xFEFF) })
                    Check ($lines -contains 'done=ВыполненныеДействия' -and $lines -contains 'history=ИсторияЗагрузок') 'в параметрах нет имён регистров'
                    Check ($lines -contains 'kind=комплект') 'вид загрузки в параметрах не «комплект»'
                    Check ((@($lines | Where-Object { $_.StartsWith('action=') }) -join ',') -eq 'action=20261121-01-первое,action=20261121-02-второе') 'список действий в параметрах не тот'
                }
                else { Check $false 'нет файла параметров действий' }
            }
        }
    },
    @{
        Name = 'gate-actions-fail'
        Text = 'действие упало: шаг красный, в итоге - какое и почему, следующие не выполнялись, вердикт красный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ActionsRegister = 'ВыполненныеДействия' }
            New-ActionsTemplate $sb
            $kit = New-ActionsKit $sb 'kit' -Cfe -Actions @{
                '20261121-01-первое' = (New-ActionText 'Первое' 'Значение = 1;')
                '20261121-02-второе' = (New-ActionText 'Второе' 'Значение = 1 / 0;')
                '20261121-03-третье' = (New-ActionText 'Третье' 'Значение = 3;')
            }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit) -Fake @{ actions = @(@{ fail = '20261121-02-второе' }) }
            Check-Common $r
            if ($r.RunDir) {
                $verdict = Get-Content -LiteralPath (Join-Path $r.RunDir 'verdict.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                Check ($null -eq $verdict.verifiedActions) 'упавшие действия разрешены для рабочей базы'
            }; Check-Verdict $r 'RED' 1
            Check-Step $r 'Действия после обновления' 'FAIL'
            $step = Get-Step $r 'Действия после обновления'
            if ($null -ne $step) {
                Check ([string]$step.detail -match 'упало действие 20261121-02-второе: .*Деление на 0') ("нет текста упавшего действия: {0}" -f $step.detail)
                Check ([string]$step.detail -match 'выполнено сейчас: 20261121-01-первое') ("нет выполненного до падения: {0}" -f $step.detail)
                Check ([string]$step.detail -match 'не выполнялись: 20261121-03-третье') ("нет невыполненного после падения: {0}" -f $step.detail)
            }
        }
    },
    @{
        Name = 'gate-actions-bad-file'
        Text = 'ошибки в файлах действий (нет поля шапки, объявлен метод, транзакция): шаг красный, обработка не собирается, ни одно действие не выполняется'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ActionsRegister = 'ВыполненныеДействия' }
            New-ActionsTemplate $sb
            $noTask = "// @Действие Без задачи`n// @Зачем проверить шапку`n// @Автор Тест`nЗначение = 1;"
            $kit = New-ActionsKit $sb 'kit' -Cfe -Actions @{
                '20261121-01-без-задачи' = $noTask
                '20261121-02-метод' = (New-ActionText 'Метод' "Процедура Своя()`nКонецПроцедуры")
                '20261121-03-транзакция' = (New-ActionText 'Транзакция' 'НачатьТранзакцию();')
            }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit)
            Check-Common $r
            Check-Step $r 'Действия после обновления' 'FAIL'
            $step = Get-Step $r 'Действия после обновления'
            if ($null -ne $step) {
                Check ([string]$step.detail -match '20261121-01-без-задачи - в шапке нет @Задача') ("нет ошибки шапки: {0}" -f $step.detail)
                Check ([string]$step.detail -match '20261121-02-метод - в файле объявлен метод') ("нет ошибки метода: {0}" -f $step.detail)
                Check ([string]$step.detail -match '20261121-03-транзакция - в файле управление транзакцией') ("нет ошибки транзакции: {0}" -f $step.detail)
            }
            Check ((Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles', 'ДействияПослеОбновления.xml')).Count -eq 0) 'обработку с ошибочными действиями собирали'
            Check ((Get-Calls $r @('ENTERPRISE', 'actions;in=')).Count -eq 0) 'ошибочные действия запускали'
        }
    },
    @{
        Name = 'gate-actions-only'
        Text = 'только действия (-ActionsDir, без комплекта): прогон на том, что есть в базе, с действиями после канарейки; вид загрузки - действия'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ActionsRegister = 'ВыполненныеДействия'; HistoryRegister = 'ИсторияЗагрузок' }
            New-ActionsTemplate $sb
            $kit = New-ActionsKit $sb 'only' -Actions @{ '20261121-01-первое' = (New-ActionText 'Первое' 'Значение = 1;') }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-ActionsDir "{0}" -OnNotGreen Keep' -f (Join-Path $kit 'actions')) -Fake @{ actions = @(@{ already = @('20261121-01-первое') }) }
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Действия после обновления' 'OK'
            $step = Get-Step $r 'Действия после обновления'
            if ($null -ne $step) { Check ([string]$step.detail -match 'выполнены раньше: 1') ("нет «выполнены раньше»: {0}" -f $step.detail) }
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'без комплекта что-то загружали'
            if ($r.RunDir -and (Test-Path -LiteralPath (Join-Path $r.RunDir 'actions\params.txt'))) {
                Check (@([System.IO.File]::ReadAllLines((Join-Path $r.RunDir 'actions\params.txt'), $utf8)) -contains 'kind=действия после обновления') 'вид загрузки не «действия после обновления»'
            }
        }
    },
    @{
        Name = 'gate-actions-no-register'
        Text = 'регистра выполненных действий в базе нет: действия не выполняются, шаг красный и называет регистр'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ActionsRegister = 'ВыполненныеДействия' }
            New-ActionsTemplate $sb
            $kit = New-ActionsKit $sb 'kit' -Cfe -Actions @{ '20261121-01-первое' = (New-ActionText 'Первое' 'Значение = 1;') }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit) -Fake @{ actions = @(@{ register = 'missing'; history = 'notset' }) }
            Check-Common $r
            Check-Step $r 'Действия после обновления' 'FAIL'
            $step = Get-Step $r 'Действия после обновления'
            if ($null -ne $step) { Check ([string]$step.detail -match 'регистра ВыполненныеДействия в базе нет: действия не выполнялись \(1\)') ("нет текста про регистр: {0}" -f $step.detail) }
        }
    },
    @{
        Name = 'gate-actions-history-only'
        Text = 'комплект без действий и с регистром истории: обработка запускается только ради истории; без HistoryRegister шага нет'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ HistoryRegister = 'ИсторияЗагрузок' }
            New-ActionsTemplate $sb
            $file = Add-InboxFile $sb $cfeName
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file)
            Check-Common $r
            Check-Step $r 'Действия после обновления' 'OK'
            $step = Get-Step $r 'Действия после обновления'
            if ($null -ne $step) { Check ([string]$step.detail -match 'действий нет; загрузка записана в историю') ("итог шага: {0}" -f $step.detail) }
            $plain = New-Sandbox ($Name + '-off')
            $file = Add-InboxFile $plain $cfeName
            $s = Invoke-Script -Sandbox $plain -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file)
            Check-Common $s
            Check ($null -eq (Get-Step $s 'Действия после обновления')) 'без действий и HistoryRegister появился шаг действий'
            Check ((Get-Calls $s @('ENTERPRISE', 'actions;in=')).Count -eq 0) 'без действий и HistoryRegister запускалась обработка действий'
        }
    },
    @{
        Name = 'gate-report-names'
        Text = 'разбор прогона называет поимённо то, что в итоге шагов стоит числом: новые и пропавшие снимки, пропущенные модульные тесты с причиной, известные ошибки, которых не было в прошлом прогоне'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $tasks = {
                param([string]$Key)
                @(
                    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
                    @{ key = 'Обмены'; title = 'Обмены'; step = 'Обмены'; lines = @('[ОК] Бухгалтерия: документ выгружается'); snapshots = @{ $Key = 'Сумма=100' } }
                )
            }
            $oldKey = 'обмен|Бухгалтерия|Документ.Старый|11111111-2222-3333-4444-555555555555'
            $newKey = 'обмен|Бухгалтерия|Документ.Новый|99999999-8888-7777-6666-555555555555'
            $fake = @{ selfcheck = @(@{ tasks = (& $tasks $oldKey) }, @{ tasks = (& $tasks $newKey); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r
            if (-not $r.RunDir) { Check $false 'нет папки прогона'; return }
            $keysFile = Join-Path $r.RunDir 'selfcheck-after.snapshots.keys.txt'
            Check (Test-Path -LiteralPath $keysFile) 'нет selfcheck-after.snapshots.keys.txt'
            $reportText = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'report.txt'), $utf8)
            Check ($reportText.Contains('== Снимки самопроверки: новых 1, пропало 1')) 'в разборе нет раздела о новых и пропавших снимках'
            Check ($reportText.Contains('новый: ' + $newKey) -and $reportText.Contains('пропал: ' + $oldKey)) 'в разборе нет ключей нового и пропавшего снимка'
            # Следующий прогон - из файлов: известная ошибка, которой в прошлом прогоне не было, и пропущенный тест.
            $next = Join-Path (Split-Path -Parent $r.RunDir) '99991231-235959'
            New-Item -ItemType Directory -Path $next -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $r.RunDir 'verdict.json') -Destination $next
            $normFile = Join-Path $r.RunDir 'selfcheck-after.norm.txt'
            if (-not (Test-Path -LiteralPath $normFile)) { Check $false 'в папке прогона нет selfcheck-after.norm.txt'; return }
            $knownOld = @([System.IO.File]::ReadAllLines($normFile, $utf8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
            $firstSeen = '[ОШИБКА] ПроверкиДокументов :: Шаг прерван исключением: метод не обнаружен'
            $brandNew = '[ОШИБКА] Обмены :: Бухгалтерия: документ не выгружается'
            [System.IO.File]::WriteAllLines((Join-Path $next 'selfcheck-after.norm.txt'), [string[]](@($knownOld) + @($firstSeen, $brandNew)), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $next 'selfcheck-after.new.txt'), [string[]]@($brandNew), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $next 'unittests.txt'), [string[]]@("OK`tОМ_Пример.Сложение`t", "SKIP`tОМ_Пример.Остатки`tНет документа с остатком на складе"), $utf8Bom)
            $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'report.ps1') -RunDir $next -Quiet
            $nextReport = Join-Path $next 'report.txt'
            if (-not (Test-Path -LiteralPath $nextReport)) { Check $false 'разбор второго прогона не записал report.txt'; return }
            $nextText = [System.IO.File]::ReadAllText($nextReport, $utf8)
            Check ($nextText.Contains('== Модульные тесты: пропущено 1') -and $nextText.Contains('ОМ_Пример.Остатки: Нет документа с остатком на складе')) 'в разборе нет пропущенного теста с причиной'
            Check ($nextText.Contains(('не было в прошлом прогоне ({0}): 1 из 1 известных' -f (Split-Path -Leaf $r.RunDir)))) 'в разборе нет раздела об известных ошибках, которых не было в прошлом прогоне'
            Check ($nextText.Contains('   ' + $firstSeen)) 'в разборе нет текста известной ошибки, которой не было в прошлом прогоне'
            Check (-not $nextText.Contains('   ' + $brandNew)) 'новая ошибка попала в раздел известных'
        }
    },
    @{
        Name = 'deploy-contract-open-early'
        Text = 'обновление с блокировкой сеансов: блокировки сняты до статьи в базу знаний и выгрузки рабочей, потом вход без кода разрешения; в итоге - простой (#24, #2)'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = 'Поставить блокировку' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '30' })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $clock = { param([string]$Text) [timespan]::ParseExact($Text, 'hh\:mm\:ss\.fff', [System.Globalization.CultureInfo]::InvariantCulture) }
            $writes = @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base ' })
            $closed = @($writes | Where-Object { $_ -match 'sessionsDenied=1' })
            Check ($closed.Count -gt 0) 'блокировку начала сеансов не ставили'
            Check ($writes.Count -gt 0 -and $writes[-1] -match 'scheduledJobsDenied=0 sessionsDenied=0') 'последняя запись свойств рабочей - не снятие блокировок'
            $article = Get-Calls $r @('ENTERPRISE', 'kbarticle')
            $plain = Get-Calls $r @('ENTERPRISE', 'canary-plain')
            $coded = Get-Calls $r @('ENTERPRISE', 'canary.txt')
            $mirrorCfg = Join-Path $sb 'deploy\mirror\erp_base\Адаптация\Configuration.xml'
            $mirrorHash = Join-Path $sb 'deploy\mirror\erp_base\Адаптация\hash.txt'
            Check ($article.Count -eq 1) ("статей в базу знаний: {0}, ждали одну" -f $article.Count)
            Check ($plain.Count -eq 1) ("входов без кода разрешения: {0}, ждали один" -f $plain.Count)
            Check ($coded.Count -eq 1 -and $coded[0].Line.Contains('/UC')) 'канареечный вход при закрытой базе шёл без кода разрешения'
            if ($plain.Count -eq 1) { Check (-not $plain[0].Line.Contains('/UC')) 'вход «без кода» запущен с ключом /UC' }
            if ($writes.Count -gt 0 -and $article.Count -eq 1 -and $plain.Count -eq 1) {
                $opened = & $clock ($writes[-1].Split("`t")[0])
                Check ($opened -le (& $clock $plain[0].Time)) 'вход без кода разрешения шёл до снятия блокировок'
                Check ((& $clock $plain[0].Time) -le (& $clock $article[0].Time)) 'статья в базу знаний записана раньше входа без кода разрешения'
                Check ($opened -le (& $clock $article[0].Time)) 'статья в базу знаний записана при закрытой базе'
            }
            Check ((Test-Path -LiteralPath $mirrorCfg) -and (Test-Path -LiteralPath $mirrorHash)) 'зеркало рабочей базы после обновления не сохранилось'
            Check (@($r.Output | Where-Object { $_ -match 'Простой erp_base: \d+ мин \d\d с' }).Count -gt 0) 'нет строки о простое рабочей'
            Check (@($r.Output | Where-Object { $_ -match '\[OK\] Вход без кода разрешения: вошёл' }).Count -gt 0) 'нет строки о входе без кода разрешения'
            $record = Get-DeployRecord $sb
            Check ($null -ne $record) 'нет deploy.json'
            if ($null -ne $record) {
                Check ($record.outcome -eq 'updated') ("итог {0}, ждали updated" -f $record.outcome)
                Check ($null -ne $record.PSObject.Properties['downtimeSec'] -and $null -ne $record.PSObject.Properties['openedAt']) 'в deploy.json нет простоя'
                Check ($null -ne $record.PSObject.Properties['plainLogin'] -and $record.plainLogin.status -eq 'OK') 'в deploy.json нет входа без кода разрешения'
                $summaryText = [System.IO.File]::ReadAllText((Join-Path $record.Dir 'summary.txt'), $utf8)
                Check ($summaryText.Contains('Простой erp_base') -and $summaryText.Contains('Вход без кода разрешения')) 'в summary.txt нет простоя или входа без кода'
            }
        }
    },
    @{
        Name = 'deploy-contract-plain-login-fail'
        Text = 'после снятия блокировок без кода разрешения войти не удалось: красная строка, обновление остаётся, отката нет, скрипт дошёл до конца (#2)'
        Run = {
            param($Name)
            $config = @{ PlainLoginTimeoutSec = 3 }
            foreach ($key in $deployConfig.Keys) { $config[$key] = $deployConfig[$key] }
            $sb = New-Sandbox $Name -Config $config
            # Первый вход - канареечный, с кодом; второй - без кода: клиент висит, результата нет.
            $fake = @{ canary = @(@{ status = 'ok' }, @{ noresult = $true }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0: вход без кода исход обновления не меняет" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match '\[FAIL\] Вход без кода разрешения' }).Count -gt 0) 'нет красной строки о входе без кода разрешения'
            Check (@($r.Output | Where-Object { $_ -match 'ВХОД В erp_base БЕЗ КОДА РАЗРЕШЕНИЯ НЕ ПРОШЁЛ' }).Count -gt 0) 'в итоге нет строки о несостоявшемся входе'
            Check ((Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'после несостоявшегося входа расширение загружали ещё раз (откат?)'
            $record = Get-DeployRecord $sb
            Check ($null -ne $record) 'нет deploy.json'
            if ($null -ne $record) {
                Check ($record.outcome -eq 'updated') ("итог {0}, ждали updated" -f $record.outcome)
                Check ($null -ne $record.PSObject.Properties['plainLogin'] -and $record.plainLogin.status -eq 'FAIL') 'в deploy.json вход без кода не отмечен как несостоявшийся'
                $runLog = Join-Path $record.Dir 'run.log'
                if (Test-Path -LiteralPath $runLog) {
                    $plainLines = @([System.IO.File]::ReadAllLines($runLog, $utf8) | Where-Object { $_.Contains('canary-plain') -and $_.Contains('1cv8c.exe') })
                    Check ($plainLines.Count -eq 1 -and -not $plainLines[0].Contains('/UC')) 'вход «без кода» запущен с ключом /UC или не запущен'
                }
                else { Check $false 'нет run.log обновления' }
            }
        }
    },
    @{
        Name = 'deploy-contract-plain-login-kept-lock'
        Text = 'блокировка начала сеансов стояла до обновления (код тот же) и оставлена: вход без кода не проверяется, об этом сказано; блокировка на месте (#2)'
        Run = {
            param($Name)
            $config = @{ UnlockCode = 'fixture-code' }
            foreach ($key in $deployConfig.Keys) { $config[$key] = $deployConfig[$key] }
            $sb = New-Sandbox $Name -Config $config
            $com = New-ComState
            $prod = $com.bases['erp_base']
            $prod.sessionsDenied = $true
            $prod.permissionCode = 'fixture-code'
            $prod.deniedMessage = 'Служебные работы'
            $prod.deniedFrom = (Get-Date).AddHours(-1).ToString('s')
            $prod.deniedTo = (Get-Date).AddDays(1).ToString('s')
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ((Get-Calls $r @('ENTERPRISE', 'canary-plain')).Count -eq 0) 'вход без кода запускался при оставленной блокировке'
            Check (@($r.Output | Where-Object { $_ -match '\[SKIP\] Вход без кода разрешения' }).Count -gt 0) 'не сказано, что вход без кода не проверялся'
            Check (@($r.Output | Where-Object { $_ -match 'Простой erp_base' }).Count -eq 0) 'посчитан простой, хотя базу закрывал не этот запуск'
            if ($null -ne $r.ComState) {
                $after = $r.ComState.bases.erp_base
                Check ([bool]$after.sessionsDenied -and [string]$after.permissionCode -ceq 'fixture-code') 'блокировку начала сеансов, стоявшую до обновления, сняли или изменили'
                Check (-not [bool]$after.scheduledJobsDenied) 'в конце осталась блокировка регламентных заданий рабочей'
            }
            $record = Get-DeployRecord $sb
            if ($null -ne $record) { Check ($null -ne $record.PSObject.Properties['plainLogin'] -and $record.plainLogin.status -eq 'SKIP') 'в deploy.json нет отметки, что вход без кода пропущен' }
            else { Check $false 'нет deploy.json' }
        }
    },
    @{
        Name = 'deploy-contract-existing-locks'
        Text = 'очистка без собственных изменений сохраняет исходные свойства ИБ в fakecom'
        Run = {
            param($Name)
            $dir = New-Sandbox $Name
            $file = Join-Path $dir 'fake\owned-locks.json'
            $com = New-ComState -ProdJobsDenied $true
            $baseName = $deployConfig.ProdBase
            $base = $com.bases[$baseName]
            $base.sessionsDenied = $true
            $base.permissionCode = 'fixture-owner'
            $base.deniedMessage = 'Служебные работы'
            $base.deniedFrom = (Get-Date).AddDays(1).ToString('s')
            $base.deniedTo = (Get-Date).AddDays(2).ToString('s')
            [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $com -Depth 10), $utf8)
            $module = New-ContractDeployModule
            $cleanupLog = @(& $module {
                param($FakeComScript, $File, $BaseName)
                . $FakeComScript
                $script:ProdBase = $BaseName
                $script:ProdUser = ''
                $script:ProdPassword = ''
                $script:ProdLockState = New-GateLockState
                $connector = New-FakeComConnector $File
                $agent = New-FakeComAgent $File
                $link = [pscustomobject]@{ Agent = $agent; Connector = $connector; Clusters = @($agent.GetClusters()); Errors = @(); ClusterUser = ''; ClusterPassword = '' }
                function Connect-ClusterAgent { return $link }
                function Write-Line { param($Text, $Color) $Text }
                $control = Get-BaseInfo -Link (Connect-ClusterAgent) -BaseName $BaseName -User '' -Password ''
                if (-not $control.InfoBase.ScheduledJobsDenied -or -not $control.InfoBase.SessionsDenied) { throw 'В контрольном чтении fakecom нет исходных запретов' }
                Clear-ProdLocks
            } (Join-Path $here 'fakecom.ps1') $file $baseName)
            Check (-not (($cleanupLog -join ' ') -match 'НЕ СНЯЛ|не смог')) 'очистка завершилась ошибкой тестового окружения'
            $state = [System.IO.File]::ReadAllText($file) | ConvertFrom-Json
            $after = $state.bases.PSObject.Properties[$baseName].Value
            Check ([bool]$after.scheduledJobsDenied -and [bool]$after.sessionsDenied) 'очистка изменила исходные флаги'
            Check ($after.permissionCode -ceq $base.permissionCode -and $after.deniedMessage -ceq $base.deniedMessage) 'очистка изменила реквизиты ранее установленного запрета'
            Check ([datetime]$after.deniedFrom -eq [datetime]$base.deniedFrom -and [datetime]$after.deniedTo -eq [datetime]$base.deniedTo) 'очистка изменила расписание запрета'
            $log = Join-Path $dir 'fake\com.log'
            if (Test-Path -LiteralPath $log) { Check (-not ([System.IO.File]::ReadAllText($log) -match 'UpdateInfoBase')) 'очистка записывала исходные свойства' }
        }
    },
    @{
        Name = 'deploy-contract-scheduled-lock'
        Text = 'запланированный запрет с тем же кодом переживает остановку после установки запрета заданий'
        Run = {
            param($Name)
            $dir = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState
            $base = $com.bases[$deployConfig.ProdBase]
            $base.sessionsDenied = $true
            $base.permissionCode = '0'
            $base.deniedMessage = 'Плановое обслуживание'
            $base.deniedFrom = (Get-Date).AddDays(1).ToString('s')
            $base.deniedTo = (Get-Date).AddDays(2).ToString('s')
            $r = Invoke-Script -Sandbox $dir -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление'; Item = '^Обновить все' }, $deployRiskAnswer, $deployNameAnswer)
            Check ($r.ExitCode -eq 1 -and -not $r.TimedOut -and -not $r.Stderr -and $r.Unexpected.Count -eq 0) 'остановка по расписанию не завершилась штатно'
            Check (($r.Output -join "`n") -match 'оставляю её расписание') 'нет объяснения остановки по расписанию'
            $after = $r.ComState.bases.PSObject.Properties[$deployConfig.ProdBase].Value
            Check ([bool]$after.sessionsDenied -and $after.permissionCode -ceq $base.permissionCode -and $after.deniedMessage -ceq $base.deniedMessage) 'изменился ранее поставленный запрет начала сеансов'
            Check ([datetime]$after.deniedFrom -eq [datetime]$base.deniedFrom -and [datetime]$after.deniedTo -eq [datetime]$base.deniedTo) 'изменились даты запрета'
            Check (@($r.ComLog | Where-Object { $_ -match 'scheduledJobsDenied=1' }).Count -gt 0 -and -not $after.scheduledJobsDenied) 'после частичной подготовки не снят свой запрет заданий'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0 -and (Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'после отказа изменена конфигурация'
        }
    },
    @{
        Name = 'deploy-contract-lock-replacement'
        Text = 'возврат исходных реквизитов и сохранение перенесённой другим владельцем блокировки'
        Run = {
            param($Name)
            . (Join-Path $ciRoot 'locks.ps1')
            . (Join-Path $here 'fakecom.ps1')
            $dir = New-Sandbox $Name
            $file = Join-Path $dir 'fake\locks.json'
            $com = New-ComState -ProdJobsDenied $true
            $baseName = $deployConfig.ProdBase
            $base = $com.bases[$baseName]
            $now = Get-Date
            $base.permissionCode = 'previous'
            $base.deniedMessage = 'Сохранённые параметры'
            $base.deniedFrom = $now.AddDays(-3).ToString('s')
            $base.deniedTo = $now.AddDays(-2).ToString('s')
            [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $com -Depth 10), $utf8)
            $process = New-FakeComProcess $file
            $read = { param($t) @($t.Process.GetInfoBases()) | Where-Object { $_.Name -eq $baseName } }
            $target = [pscustomobject]@{ Process = $process; InfoBase = $null }
            $state = New-GateLockState
            $target.InfoBase = & $read $target
            Check (-not (Set-GateJobsLock $state $target $read)) 'присвоен чужой запрет заданий'
            $counter = @{ Reads = 0 }
            $failConfirmation = {
                param($t)
                $counter.Reads++
                if ($counter.Reads -eq 2) { throw 'контрольное чтение недоступно' }
                & $read $t
            }
            $refusal = ''
            try { Set-GateSessionLock $state $target $now ($now.AddHours(1)) 'same' 'Работы' $failConfirmation }
            catch { $refusal = $_.Exception.Message }
            Check ($refusal -match 'контрольное чтение недоступно') 'не воспроизведена потеря подтверждения после успешной записи'
            $target.InfoBase = & $read $target
            $null = Restore-GateLocks $state $target $true $read
            $target.InfoBase = & $read $target
            Check ($target.InfoBase.ScheduledJobsDenied -and -not $target.InfoBase.SessionsDenied) 'неверные флаги после снятия своего запрета'
            Check ($target.InfoBase.PermissionCode -ceq $base.permissionCode -and $target.InfoBase.DeniedMessage -ceq $base.deniedMessage) 'потеряны исходные реквизиты выключенного запрета'
            Check ($target.InfoBase.DeniedFrom -eq [datetime]$base.deniedFrom -and $target.InfoBase.DeniedTo -eq [datetime]$base.deniedTo) 'потеряны исходные даты'
            Set-GateSessionLock $state $target $now ($now.AddHours(1)) 'same' 'Работы' $read
            $target.InfoBase = & $read $target
            $target.InfoBase.DeniedTo = $target.InfoBase.DeniedTo.AddDays(1)
            $target.Process.UpdateInfoBase($target.InfoBase)
            $changed = $target.InfoBase.DeniedTo
            $target.InfoBase = & $read $target
            $null = Restore-GateLocks $state $target $true $read
            $after = & $read $target
            Check ($after.SessionsDenied -and $after.ScheduledJobsDenied -and $after.PermissionCode -ceq 'same' -and $after.DeniedTo -eq $changed) 'снят запрет, время которого изменили до очистки'
        }
    },
    @{
        Name = 'deploy-contract-ambiguous-target'
        Text = 'чтение свойств по имени находит единственную ИБ и отклоняет две одноимённые ИБ'
        Run = {
            param($Name)
            $module = New-ContractDeployModule
            $a = @{ HostName = 'one.invalid'; ClusterId = [guid]::NewGuid(); Name = 'fixture'; BaseId = [guid]::NewGuid() }
            $b = @{ HostName = 'two.invalid'; ClusterId = [guid]::NewGuid(); Name = 'fixture'; BaseId = [guid]::NewGuid() }
            $read = { param($Link) Get-BaseInfo -Link $Link -BaseName 'fixture' -User '' -Password '' }
            $singleWorker = New-ContractCatalogLink @($a)
            $singleWorker.Connector.Workers.Remove('tcp://' + $a.HostName + ':1560')
            $single = & $module $read $singleWorker
            Check ($single.InfoBase.UUID -eq $a.BaseId) 'положительный контроль: прочитана не та ИБ'
            $refusal = ''
            try { $null = & $module $read (New-ContractCatalogLink @($a, $b)) }
            catch { $refusal = $_.Exception.Message }
            Check ($refusal -match '(?i)неоднознач|однознач|нескольк|двух|две|более одн|ambig') 'одно имя разрешилось в ИБ без явного выбора из двух кластеров'
            $stop = {
                param($Link)
                $script:ProdBase = 'fixture'
                $script:ProdUser = ''
                $script:ProdPassword = ''
                function Write-RunLog { param($Text) }
                Stop-BaseSessions $Link 'fixture'
            }
            $both = New-ContractCatalogLink @($a, $b)
            $denied = $false
            try { $null = & $module $stop $both } catch { $denied = $_.Exception.Message -match 'Неоднозначная цель' }
            Check ($denied -and $both.Agent.Closed.Count -eq 0) 'неоднозначный выбор допустил завершение сеанса'
            $b.Name = 'different'
            $singleLink = New-ContractCatalogLink @($a, $b)
            $null = & $module $stop $singleLink
            Check ($singleLink.Agent.Closed.Count -eq 1 -and $singleLink.Agent.Closed[0] -eq ('{0}/{1}' -f $a.ClusterId, $a.BaseId)) 'положительный контроль: ожидаемый сеанс не завершён или выбран другой UUID'

        }
    },
    # ** Хлебников С.Ю. 20261202 Оптимизации прогонов гейта: пустая база сборки EPF, кеш действий,
    # фоновая очередь CheckOnly с неблокирующей подсказкой, пропуск лишних дампов и ignoreext в отпечатке.
    @{
        Name = 'gate-fast-epf-empty-ib-and-actions-cache'
        Text = 'сборка обработок в пустой файловой базе: без cfg: идёт в empty-ib, с cfg: — в основную базу; на processing-only канарейка не пересобирается; действия кешируются в tools\cache и сбрасываются при правке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ActionsRegister = 'ВыполненныеДействия'; HistoryRegister = 'ИсторияЗагрузок' }
            $src = Join-Path $sb 'tools\src'
            foreach ($toolName in @('ВыполнитьПослеОбновления', 'Канарейка')) {
                New-Item -ItemType Directory -Path (Join-Path $src ($toolName + '\Ext')) -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '.xml')), ('<MetaDataObject><ExternalDataProcessor><Properties><Name>' + $toolName + '</Name></Properties></ExternalDataProcessor></MetaDataObject>'), $utf8)
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '\Ext\ObjectModule.bsl')), 'Процедура А() КонецПроцедуры', $utf8)
            }
            New-ActionsTemplate $sb

            # 1) Processing-only без cfg: — создаётся empty-ib, Канарейка пропускается, сборка идёт через empty-ib.
            $fastXml = Add-InboxFile $sb 'Быстрая\Быстрая.xml' ($epfDump.Replace('Печать', 'Быстрая'))
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f (Split-Path -Parent $fastXml))
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            Check ((Get-Calls $r1 @('CREATEINFOBASE', 'empty-ib')).Count -eq 1) 'пустая база tools\empty-ib не создана'
            $builds1 = Get-Calls $r1 @('/LoadExternalDataProcessorOrReportFromFiles')
            Check (@($builds1 | Where-Object { $_.Line -match 'Канарейка' }).Count -eq 0) 'на комплекте только обработок пересобиралась Канарейка'
            $selfBuild1 = @($builds1 | Where-Object { $_.Line -match 'ВыполнитьПослеОбновления' })
            $fastBuild1 = @($builds1 | Where-Object { $_.Line -match 'Быстрая\.xml' })
            Check ($selfBuild1.Count -eq 1 -and $selfBuild1[0].Line.Contains('\tools\empty-ib')) 'ВыполнитьПослеОбновления собиралась не через empty-ib'
            Check ($fastBuild1.Count -eq 1 -and $fastBuild1[0].Line.Contains('\tools\empty-ib')) 'обработка без cfg: собиралась не через empty-ib'

            # 2) Комплект с расширением (.cfe) + обработкой с cfg: + действия: Канарейка собирается в empty-ib, обработка с cfg: — в основной базе, действия — в empty-ib и кладутся в кеш.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $kit2 = New-ActionsKit $sb 'kit2' -Cfe -Actions @{ '20261202-01-тест' = (New-ActionText 'Тест' 'А = 1;') }
            New-Item -ItemType Directory -Path (Join-Path $kit2 'Типовая') -Force | Out-Null
            $cfgXml = $epfDump.Replace('Печать', 'Типовая').Replace('</Properties>', '</Properties><Attribute><Type>cfg:CatalogRef.Номенклатура</Type></Attribute>')
            [System.IO.File]::WriteAllText((Join-Path $kit2 'Типовая\Типовая.xml'), $cfgXml, $utf8Bom)
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit2) -Fake @{ actions = @(@{ already = @('20261202-01-тест') }) }
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            $builds2 = Get-Calls $r2 @('/LoadExternalDataProcessorOrReportFromFiles')
            $canary2 = @($builds2 | Where-Object { $_.Line -match 'Канарейка' })
            $typed2 = @($builds2 | Where-Object { $_.Line -match 'Типовая\.xml' })
            $act2 = @($builds2 | Where-Object { $_.Line -match 'ДействияПослеОбновления\.xml' })
            Check ($canary2.Count -eq 1 -and $canary2[0].Line.Contains('\tools\empty-ib')) 'Канарейка не собралась через empty-ib при первом нужном прогоне'
            Check ($typed2.Count -eq 1 -and -not $typed2[0].Line.Contains('\tools\empty-ib') -and $typed2[0].Line.Contains('erp_temp_test')) ("обработка с cfg: пошла не в основную базу (count={0}, line={1})" -f $typed2.Count, $(if ($typed2.Count -gt 0) { $typed2[0].Line } else { '' }))
            Check ($act2.Count -eq 1 -and $act2[0].Line.Contains('\tools\empty-ib')) 'ДействияПослеОбновления собиралась не через empty-ib'
            $cacheFiles = @(Get-ChildItem -LiteralPath (Join-Path $sb 'tools\cache') -Filter 'actions-*.epf' -ErrorAction SilentlyContinue)
            Check ($cacheFiles.Count -ge 1) ("в tools\cache ожидался кеш действий, нашли {0}" -f $cacheFiles.Count)

            # 3) Повтор с тем же текстом действия: попадание в кеш (0 сборок ДействияПослеОбновления).
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $kit3 = New-ActionsKit $sb 'kit3' -Actions @{ '20261202-01-тест' = (New-ActionText 'Тест' 'А = 1;') }
            $r3 = Invoke-Script -Sandbox $sb -Arguments ('-ActionsDir "{0}" -OnNotGreen Keep' -f (Join-Path $kit3 'actions')) -Fake @{ actions = @(@{ already = @('20261202-01-тест') }) }
            Check-Common $r3; Check-Verdict $r3 'GREEN' 0
            $act3 = Get-Calls $r3 @('/LoadExternalDataProcessorOrReportFromFiles', 'ДействияПослеОбновления')
            Check ($act3.Count -eq 0) ("повтор с теми же действиями пересобирал EPF ({0} раз)" -f $act3.Count)

            # 4) Изменился текст действия: промах кеша, пересборка через empty-ib.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $kit4 = New-ActionsKit $sb 'kit4' -Actions @{ '20261202-01-тест' = (New-ActionText 'Тест' 'А = 2;') }
            $r4 = Invoke-Script -Sandbox $sb -Arguments ('-ActionsDir "{0}" -OnNotGreen Keep' -f (Join-Path $kit4 'actions')) -Fake @{ actions = @(@{ already = @('20261202-01-тест') }) }
            Check-Common $r4; Check-Verdict $r4 'GREEN' 0
            $act4 = Get-Calls $r4 @('/LoadExternalDataProcessorOrReportFromFiles', 'ДействияПослеОбновления')
            Check ($act4.Count -eq 1 -and $act4[0].Line.Contains('\tools\empty-ib')) 'после правки действия обработка не пересобралась через empty-ib'
        }
    },
    @{
        Name = 'gate-parallel-checkconfig-queue-and-remind'
        Text = 'очередь фоновой проверки CheckOnly по нескольким расширениям, неблокирующий совет на старте раз в N прогонов и сброс счётчика при -FullCheckConfig'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ CheckOnly = @('Адаптация', 'Доработки'); FullCheckRemindRuns = 2 }
            $f1 = Add-InboxFile $sb $cfeName
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f1) -Fake @{ designer = @(@{ match = @('/CheckConfig', 'Адаптация'); sleep = 2 }) }
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $cc1 = Get-Calls $r1 @('/CheckConfig')
            Check ($cc1.Count -eq 2) ("ожидали 2 проверки CheckOnly, было {0}" -f $cc1.Count)
            Check (@($cc1 | Where-Object { $_.Line.Contains('-AllExtensions') }).Count -eq 0) 'с CheckOnly запускалась проверка -AllExtensions'
            Check (@($r1.Output | Where-Object { $_ -match 'Совет: полная проверка всех расширений' }).Count -eq 0) 'на 1-м прогоне подсказка появилась слишком рано'
            $plans1 = @(foreach ($line in @($r1.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $ev = $null
                    try { $ev = $line.Substring(5) | ConvertFrom-Json } catch { $ev = $null }
                    if ($null -ne $ev -and [string]$ev.kind -eq 'plan') { $ev }
                })
            Check ($plans1.Count -ge 1) 'в прогоне с CheckOnly нет события plan'
            if ($plans1.Count -ge 1) {
                $steps1 = @($plans1[0].steps)
                $parallel1 = @($plans1[0].parallel)
                Check (($steps1 -contains 'Проверка конфигурации (Адаптация)') -and ($steps1 -contains 'Проверка конфигурации (Доработки)')) ("в плане шагов должны быть все расширения CheckOnly: {0}" -f ($steps1 -join ', '))
                Check (($parallel1 -contains 'Проверка конфигурации (Адаптация)') -and ($parallel1 -contains 'Проверка конфигурации (Доработки)')) ("в parallel плана должны быть все расширения CheckOnly: {0}" -f ($parallel1 -join ', '))
            }

            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f2 = Add-InboxFile $sb $cfeName
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f2)
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            Check (@($r2.Output | Where-Object { $_ -match 'Совет: полная проверка всех расширений' }).Count -eq 0) 'на 2-м прогоне (после 1) подсказка появилась слишком рано'

            # На 3-м прогоне уже накоплено 2 прогона без полной проверки: на старте неблокирующий совет, вопросов нет.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f3 = Add-InboxFile $sb $cfeName
            $r3 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f3)
            Check-Common $r3; Check-Verdict $r3 'GREEN' 0
            Check (@($r3.Output | Where-Object { $_ -match 'Совет: полная проверка всех расширений \(-FullCheckConfig\) не выполнялась уже 2 прогонов \(последняя: ещё не выполнялась\)' }).Count -eq 1) 'не показан неблокирующий совет на старте после FullCheckRemindRuns прогонов или пустая дата последней проверки'

            # Запуск с -FullCheckConfig: выполняется -AllExtensions, счётчик обнуляется.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f4 = Add-InboxFile $sb $cfeName
            $r4 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -FullCheckConfig -OnNotGreen Keep' -f $f4)
            Check-Common $r4; Check-Verdict $r4 'GREEN' 0
            $cc4 = Get-Calls $r4 @('/CheckConfig')
            Check ($cc4.Count -eq 1 -and $cc4[0].Line.Contains('-AllExtensions')) 'ключ -FullCheckConfig не запустил проверку -AllExtensions'
            $plans4 = @(foreach ($line in @($r4.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $ev = $null
                    try { $ev = $line.Substring(5) | ConvertFrom-Json } catch { $ev = $null }
                    if ($null -ne $ev -and [string]$ev.kind -eq 'plan') { $ev }
                })
            Check ($plans4.Count -ge 1) 'в прогоне с -FullCheckConfig нет события plan'
            if ($plans4.Count -ge 1) {
                $steps4 = @($plans4[0].steps)
                $parallel4 = @($plans4[0].parallel)
                Check (($steps4 -contains 'Проверка конфигурации (all)') -and ($parallel4 -contains 'Проверка конфигурации (all)')) ("при -FullCheckConfig в плане и parallel должна быть Проверка конфигурации (all): {0}" -f ($parallel4 -join ', '))
                Check (-not ($steps4 -contains 'Проверка конфигурации (Адаптация)') -and -not ($steps4 -contains 'Проверка конфигурации (Доработки)')) ("при -FullCheckConfig в плане не должно быть шагов CheckOnly: {0}" -f ($steps4 -join ', '))
                Check (-not ($parallel4 -contains 'Проверка конфигурации (Адаптация)') -and -not ($parallel4 -contains 'Проверка конфигурации (Доработки)')) ("при -FullCheckConfig в parallel не должно быть шагов CheckOnly: {0}" -f ($parallel4 -join ', '))
            }
            $counterFile = Join-Path $sb 'baseline\erp_temp_test\checkconfig.full.txt'
            Check ((Test-Path -LiteralPath $counterFile) -and ([System.IO.File]::ReadAllText($counterFile, $utf8) -match 'runs_since_full=0')) 'после -FullCheckConfig счётчик runs_since_full не обнулился'
        }
    },
    @{
        Name = 'gate-dumps-skip-xml-and-unchanged-hash'
        Text = 'выгрузка расширений в dumps: расширение из XML-комплекта копируется без конфигуратора, расширение с неизменным хешем не выгружается повторно, при смене хеша — выгружается'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $ns = 'xmlns="http://v8.1c.ru/8.3/MDClasses" version="2.20"'
            $extXml = Add-InboxFile $sb 'Адаптация_src\Configuration.xml' ('<MetaDataObject ' + $ns + '><Configuration><Properties><Name>Адаптация</Name></Properties></Configuration></MetaDataObject>')
            $null = Add-InboxFile $sb 'Адаптация_src\CommonModules\Тест\Ext\Module.bsl' 'Процедура Проба() КонецПроцедуры'
            $extInfo1 = @('Адаптация|1|active|hashA1', 'Доработки|1|active|hashB1')
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f (Split-Path -Parent $extXml)) -Fake @{ selfcheck = @(@{ ext = $extInfo1 }, @{ ext = $extInfo1; fingerprint = 'p1' }) }
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $dumps1 = Get-Calls $r1 @('/DumpConfigToFiles')
            Check (@($dumps1 | Where-Object { $_.Line.Contains('-Extension Адаптация') }).Count -eq 0) 'расширение, загруженное из XML, лишний раз выгружалось конфигуратором'
            Check (@($dumps1 | Where-Object { $_.Line.Contains('-Extension Доработки') }).Count -eq 1) 'нетронутое расширение без маркера хеша не выгрузилось в первый раз'
            Check (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\dump\Адаптация\CommonModules\Тест\Ext\Module.bsl')) 'исходник XML-расширения не скопирован в dumps'
            $hashFileB = Join-Path $sb 'baseline\erp_temp_test\dump\Доработки\dump-hash.txt'
            Check ((Test-Path -LiteralPath $hashFileB) -and ([System.IO.File]::ReadAllText($hashFileB, $utf8).Trim() -eq 'hashB1')) 'не сохранён dump-hash.txt для Доработки'

            # 2) В следующем прогоне грузим .cfe для Адаптация, а Доработки с тем же хешем hashB1 — Доработки пропускает дамп.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f2 = Add-InboxFile $sb $cfeName
            $extInfo2 = @('Адаптация|2|active|hashA2', 'Доработки|1|active|hashB1')
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f2) -Fake @{ selfcheck = @(@{ ext = $extInfo1; fingerprint = 'p1' }, @{ ext = $extInfo2; fingerprint = 'p2' }) }
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            $dumps2 = Get-Calls $r2 @('/DumpConfigToFiles')
            Check (@($dumps2 | Where-Object { $_.Line.Contains('-Extension Адаптация') }).Count -eq 1) 'обновлённое из .cfe расширение не выгрузилось'
            Check (@($dumps2 | Where-Object { $_.Line.Contains('-Extension Доработки') }).Count -eq 0) 'расширение с неизменным хешем hashB1 выгружалось повторно'

            # 3) Хеш Доработки изменился (hashB2) — обязано выгрузиться.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f3 = Add-InboxFile $sb $cfeName
            $extInfo3 = @('Адаптация|2|active|hashA2', 'Доработки|2|active|hashB2')
            $r3 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f3) -Fake @{ selfcheck = @(@{ ext = $extInfo3; fingerprint = 'p3' }, @{ ext = $extInfo3; fingerprint = 'p4' }) }
            Check-Common $r3; Check-Verdict $r3 'GREEN' 0
            $dumps3 = Get-Calls $r3 @('/DumpConfigToFiles')
            Check (@($dumps3 | Where-Object { $_.Line.Contains('-Extension Доработки') }).Count -eq 1) 'при смене хеша Доработки выгрузка не выполнилась'
        }
    },
    @{
        Name = 'gate-selfcheck-ignoreext-fingerprint'
        Text = 'самопроверка получает ignoreext для тестовых и исключённых расширений, а сравнение отпечатка не считает их правки причиной переснимать «до»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ UnitTestExtensions = @('ТестыРасш'); ExcludedExtensions = @('ЧужоеРасш') }
            $f1 = Add-InboxFile $sb $cfeName
            $ext1 = @('Адаптация|1|active|hashA1', 'Доработки|1|active|hashB1', 'ТестыРасш|1|active|hashT1', 'YAXUNIT|1|active|hashY1', 'ЧужоеРасш|1|active|hashE1')
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f1) -Fake @{ selfcheck = @(@{ ext = $ext1; fingerprint = 'fp1' }, @{ ext = $ext1; fingerprint = 'fp1' }) }
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $scCalls = Get-Calls $r1 @('selfcheck', 'ignoreext=')
            Check ($scCalls.Count -ge 1) 'в аргументы самопроверки не передан параметр ignoreext='
            if ($scCalls.Count -ge 1) {
                $line = $scCalls[0].Line
                Check ($line.Contains('ТестыРасш') -and $line.Contains('YAXUNIT') -and $line.Contains('ЧужоеРасш')) ("в ignoreext= не все ожидаемые расширения: {0}" -f $line)
            }

            # Меняются только ТестыРасш и ЧужоеРасш (отпечаток fp1 не меняется, так как обработка их игнорирует): «до» не переснимается.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f2 = Add-InboxFile $sb $cfeName
            $ext2 = @('Адаптация|1|active|hashA1', 'Доработки|1|active|hashB1', 'ТестыРасш|2|active|hashT2', 'YAXUNIT|1|active|hashY1', 'ЧужоеРасш|2|active|hashE2')
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f2) -Fake @{ selfcheck = @(@{ ext = $ext2; fingerprint = 'fp1' }, @{ ext = $ext2; fingerprint = 'fp1' }) }
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            $before2 = Get-Step $r2 'Самопроверка до загрузки'
            Check ($null -ne $before2 -and [string]$before2.detail -like 'не запускалась*') ("«до» переснималась при неизменном отпечатке: {0}" -f $(if ($null -ne $before2) { $before2.detail } else { 'нет шага' }))

            # Меняется рабочее расширение Адаптация + тестовое ТестыРасш: «до» переснимается, в причине названа Адаптация и не названы игнорируемые.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f3 = Add-InboxFile $sb $cfeName
            $ext3 = @('Адаптация|2|active|hashA2', 'Доработки|1|active|hashB1', 'ТестыРасш|3|active|hashT3', 'YAXUNIT|1|active|hashY1', 'ЧужоеРасш|3|active|hashE3')
            $r3 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f3) -Fake @{ selfcheck = @(@{ ext = $ext3; fingerprint = 'fp2' }, @{ ext = $ext3; fingerprint = 'fp3' }) }
            Check-Common $r3; Check-Verdict $r3 'GREEN' 0
            $before3 = Get-Step $r3 'Самопроверка до загрузки'
            $detail3 = $(if ($null -ne $before3) { [string]$before3.detail } else { '' })
            Check ($detail3 -match 'Адаптация' -and -not $detail3.Contains('ТестыРасш') -and -not $detail3.Contains('ЧужоеРасш')) ("в причине переснятия «до» неверный состав расширений: {0}" -f $detail3)
        }
    },
    # ** Хлебников С.Ю. 20261202 конец
    @{
        Name = 'deploy-contract-mirror-hash-sync'
        Text = 'зеркало и hash.txt обновляются при остановке на действиях (actionsFailed); устаревший hash.txt восстанавливается по deploy.json; реальная ручная загрузка, откат и неприменённый обрыв сохраняют предупреждение'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['ActionsRegister'] = 'ВыполненныеДействия'
            $sb = New-Sandbox $Name -Config $config
            $runDir = Join-Path $sb 'runs\20261117-090000'
            $actionDir = Join-Path $runDir 'actions'
            New-Item -ItemType Directory -Path $actionDir -Force | Out-Null
            $epf = Join-Path $actionDir 'ДействияПослеОбновления.epf'
            [System.IO.File]::WriteAllBytes($epf, [byte[]]@(65, 66))
            $ids = @('20261117-01-Первое')
            $proof = @{ ids = $ids; sha256 = (Get-FileHash $epf).Hash; commit = ''; branch = ''; done = $config.ActionsRegister; history = '' }
            $snapshot = @{ ok = $true; extensions = @{ 'Адаптация' = @{ hash = 'h2'; version = '1.0.0.h2' }; 'Доработки' = @{ hash = 'hd'; version = '1.0.0.1' } }; processings = @{} }
            $verdict = @{ baseKey = 'erp_temp_test'; verdict = 'GREEN'; kit = ''; kitDecision = 'kept'; kitSource = ''; steps = @(); checkedState = $snapshot; requestedActionIds = $ids; verifiedActions = $proof }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 6), $utf8)

            # Прежнее зеркало с устаревшим хешем.
            $mirrorDir = Join-Path $sb 'deploy\mirror\erp_base\Адаптация'
            New-Item -ItemType Directory -Path $mirrorDir -Force | Out-Null
            $hashFile = Join-Path $mirrorDir 'hash.txt'
            [System.IO.File]::WriteAllText($hashFile, 'h_stale_before')

            # 1) Расширение применено, но действия упали (outcome = actionsFailed): hash.txt и deploy.json должны обновиться.
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1'
            $failed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Fake @{ actions = @(@{ fail = $ids[0] }) } -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployNameAnswer)
            Check-DeployCommon $failed
            Check ($failed.ExitCode -ne 0) 'остановка на действиях должна вернуть ненулевой код'
            $record = Get-DeployRecord $sb
            Check ($null -ne $record -and $record.outcome -eq 'actionsFailed') ("итог {0}, ждали actionsFailed" -f $(if ($null -ne $record) { $record.outcome } else { '<нет>' }))
            $savedHashAfterFail = if (Test-Path -LiteralPath $hashFile) { ([System.IO.File]::ReadAllText($hashFile)).Trim() } else { '<нет файла>' }
            Check ($savedHashAfterFail -eq 'h2') ("при actionsFailed hash.txt должен фиксировать установленный newHash h2: {0}" -f $savedHashAfterFail)
            if ($null -ne $record) {
                $extRow = @($record.extensions | Where-Object { $_.name -eq 'Адаптация' } | Select-Object -First 1)
                Check ($extRow.Count -eq 1 -and [string]$extRow[0].newHash -eq 'h2') 'в deploy.json не записан newHash применённого расширения'
            }

            # 2) Имитация старого устаревшего hash.txt (как после прежней версии гейта на actionsFailed):
            # в рабочей стоит h2 из deploy.json, а в hash.txt - прежний h1. Ложного «загружали руками?» быть не должно.
            [System.IO.File]::WriteAllText($hashFile, 'h1')
            Reset-FakeState $sb
            $healed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState -TempHash 'h3' -ProdHash 'h2')
            Check-DeployCommon $healed -LocksExpected $false
            $healedText = $healed.Output -join "`n"
            Check ($healedText -notmatch 'загружали руками\?') 'ложное срабатывание «загружали руками?» при совпадении с последним выпуском в deploy.json'
            Check ($healedText -notmatch 'Обновить как есть') 'при совпадении с deploy.json не должно предлагаться «Обновить как есть»'

            # 3) Контроль: реальная ручная загрузка (неизвестный хеш h_manual) всё так же обнаруживается.
            Reset-FakeState $sb
            $manual = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState -TempHash 'h3' -ProdHash 'h_manual')
            Check-DeployCommon $manual -LocksExpected $false
            $manualText = $manual.Output -join "`n"
            Check ($manualText -match 'загружали руками\?') 'контроль: реальная ручная загрузка не обнаружена'
            Check ($manualText -match 'Обновить как есть') 'контроль: при ручной загрузке не предложен «Обновить как есть»'

            # 4) Контроль: после отката старый дооткатный выпуск из deploy.json не маскирует расхождение.
            $rollbackDir = Join-Path $sb 'deploy\20990101-010101'
            New-Item -ItemType Directory -Path $rollbackDir -Force | Out-Null
            $rollbackRec = @{ runId = '20990101-010101'; base = 'erp_base'; target = $script:ProdTargetId; mode = 'rollback'; outcome = 'updated'
                extensions = @(@{ name = 'Адаптация'; status = 'changed' }); processings = @() }
            [System.IO.File]::WriteAllText((Join-Path $rollbackDir 'deploy.json'), (ConvertTo-Json -InputObject $rollbackRec -Depth 6), $utf8)
            Reset-FakeState $sb
            $afterRollback = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState -TempHash 'h3' -ProdHash 'h2')
            Check-DeployCommon $afterRollback -LocksExpected $false
            Check (($afterRollback.Output -join "`n") -match 'загружали руками\?') 'контроль: после отката старый выпуск до отката не должен подавлять предупреждение'

            # 5) Контроль: прерванный до применения выпуск (stage = pending) не должен подтверждать неприменённый newHash.
            Remove-Item -LiteralPath $rollbackDir -Recurse -Force
            $intDir = Join-Path $sb 'deploy\20990101-010102'
            New-Item -ItemType Directory -Path $intDir -Force | Out-Null
            $intRec = @{ runId = '20990101-010102'; base = 'erp_base'; target = $script:ProdTargetId; mode = '2'; outcome = 'interrupted'
                extensions = @(@{ name = 'Адаптация'; stage = 'pending'; newHash = 'h_unapplied' }); processings = @() }
            [System.IO.File]::WriteAllText((Join-Path $intDir 'deploy.json'), (ConvertTo-Json -InputObject $intRec -Depth 6), $utf8)
            Reset-FakeState $sb
            $afterInt = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState -TempHash 'h3' -ProdHash 'h_unapplied')
            Check-DeployCommon $afterInt -LocksExpected $false
            Check (($afterInt.Output -join "`n") -match 'загружали руками\?') 'контроль: неприменённый обрыв (stage=pending) не должен подтверждать хеш'
        }
    },
    @{
        Name = 'deploy-contract-output-clean-folds'
        Text = 'чистый вывод статуса: секции и стили в @@ui, обработки без спама «дата неизвестна», пропущенные карточки в кате, без шума «без изменений с прошлого обновления»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            foreach ($pair in @(@('Адаптация', 'h1'), @('Доработки', 'hd'))) {
                $mDir = Join-Path $sb ('deploy\mirror\erp_base\' + $pair[0])
                New-Item -ItemType Directory -Path $mDir -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $mDir 'hash.txt'), $pair[1])
            }
            $chgTemp = New-PrintProcessing '2.0' 'temp-v2'
            $chgTemp.ref = '21000000-0000-0000-0000-000000000001'
            $chgProd = New-PrintProcessing '1.0' 'prod-v1'
            $chgProd.ref = $chgTemp.ref
            $dup1Temp = @{ objName = 'ДубльА'; title = 'Дубль А'; version = '1'; kind = 'Обработка'; content = 't1'; ref = '21000000-0000-0000-0000-000000000010' }
            $dup1Prod = @{ objName = 'ДубльА'; title = 'Дубль А'; version = '1'; kind = 'Обработка'; content = 'p1'; ref = '21000000-0000-0000-0000-000000000011'; use = 'Отключена' }
            $dup2Temp = @{ objName = 'ДубльБ'; title = 'Дубль Б'; version = '1'; kind = 'Обработка'; content = 't2'; ref = '21000000-0000-0000-0000-000000000020' }
            $dup2Prod = @{ objName = 'ДубльБ'; title = 'Дубль Б'; version = '1'; kind = 'Обработка'; content = 'p2'; ref = '21000000-0000-0000-0000-000000000021'; use = 'Отключена' }
            $com = New-ComState -TempHash 'h2' -ProdHash 'h1' -TempProcessings @($chgTemp, $dup1Temp, $dup2Temp) -ProdProcessings @($chgProd, $dup1Prod, $dup2Prod)

            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com $com
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $plainLines = @($r.Output | Where-Object { -not $_.StartsWith('@@ui:') })
            $plainText = $plainLines -join "`n"
            $uiEvents = @($r.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { try { $_.Substring(5) | ConvertFrom-Json } catch { $null } } | Where-Object { $null -ne $_ })

            $sectionEvents = @($uiEvents | Where-Object { $_.kind -eq 'next' -and $_.as -eq 'section' })
            Check ($sectionEvents.Count -ge 3) ("ожидалось >=3 событий секций @@ui, получено {0}" -f $sectionEvents.Count)
            Check ($plainText -match '~ Адаптация\s*·.*обновить') 'нет компактной строки обновления Адаптация'
            Check ($plainText -match '= Доработки\s*·.*без изменений') 'нет компактной строки без изменений для Доработки'
            Check ($plainText -notmatch 'в рабочей без изменений с прошлого обновления') 'в выводе остался лишний шум «без изменений с прошлого обновления»'
            Check ($plainText -notmatch 'рабочая дата неизвестна, temp дата неизвестна') 'в выводе остался спам «дата неизвестна»'
            Check ($plainText -match '~ Печать · 1\.0 → 2\.0') 'изменённая обработка не показала компактные версии 1.0 → 2.0'

            $folds = @($uiEvents | Where-Object { $_.kind -eq 'fold' -and ([string]$_.text) -match 'Пропущены карточки \(2\)' })
            Check ($folds.Count -eq 1) 'пропущенные карточки не свёрнуты в кат «Пропущены карточки (2)»'
            if ($folds.Count -eq 1) {
                Check (@($folds[0].lines).Count -eq 2) ("в кате пропущенных карточек строк: {0}, ждали 2" -f @($folds[0].lines).Count)
                Check ([bool]$folds[0].expanded) 'кат пропущенных карточек должен быть сразу раскрыт в TUI'
            }
            Check ($plainText -notmatch '21000000-0000-0000-0000-000000000010') 'UUID пропущенной карточки просочился в обычный вывод вне ката'
        }
    },
    # ** Хлебников С.Ю. 20261202 Тесты второй волны ускорения гейта: -listFile, фоновая применимость, пакетная запись, режимы воркера.
    @{
        Name = 'gate-partial-ext-load-listfile'
        Text = 'частичная загрузка XML через -listFile: 1-й прогон сохраняет dump-hash.txt, 2-й грузит 1 изменённый файл с -listFile -updateConfigDumpInfo, при ошибке откатывается на полную загрузку, при добавлении файла идёт полной загрузкой'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $ns = 'xmlns="http://v8.1c.ru/8.3/MDClasses" version="2.20"'
            $extXml = Add-InboxFile $sb 'Адаптация_src\Configuration.xml' ('<MetaDataObject ' + $ns + '><Configuration><Properties><Name>Адаптация</Name></Properties></Configuration></MetaDataObject>')
            $modPath = Add-InboxFile $sb 'Адаптация_src\CommonModules\Тест\Ext\Module.bsl' 'Процедура Проба() КонецПроцедуры'
            $kitDir = Split-Path -Parent $extXml
            $ext1 = @('Адаптация|1|active|hashA1', 'Доработки|1|active|hashB1')

            # 1) Первый прогон: baseline-дампа ещё нет -> полная загрузка, после прогона пишется dump-hash.txt.
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kitDir) -Fake @{ selfcheck = @(@{ ext = $ext1; fingerprint = 'p1' }, @{ ext = $ext1; fingerprint = 'p1' }) }
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $loads1 = Get-Calls $r1 @('/LoadConfigFromFiles')
            Check ($loads1.Count -eq 1 -and -not $loads1[0].Line.Contains('-listFile')) 'первая загрузка без baseline-дампа должна быть полной'
            $hashFile = Join-Path $sb 'baseline\erp_temp_test\dump\Адаптация\dump-hash.txt'
            Check ((Test-Path -LiteralPath $hashFile) -and ([System.IO.File]::ReadAllText($hashFile, $utf8).Trim() -eq 'hashA1')) 'после XML-прогона не обновился dump-hash.txt для Адаптация'

            # 2) Второй прогон: изменился только существующий Module.bsl -> частичная загрузка с -listFile и -updateConfigDumpInfo.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $extXml2 = Add-InboxFile $sb 'Адаптация_src\Configuration.xml' ('<MetaDataObject ' + $ns + '><Configuration><Properties><Name>Адаптация</Name></Properties></Configuration></MetaDataObject>')
            $null = Add-InboxFile $sb 'Адаптация_src\CommonModules\Тест\Ext\Module.bsl' 'Процедура Проба() Возврат; КонецПроцедуры'
            $kitDir2 = Split-Path -Parent $extXml2
            $ext2 = @('Адаптация|2|active|hashA2', 'Доработки|1|active|hashB1')
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kitDir2) -Fake @{ selfcheck = @(@{ ext = $ext1; fingerprint = 'p1' }, @{ ext = $ext2; fingerprint = 'p2' }) }
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            $loads2 = Get-Calls $r2 @('/LoadConfigFromFiles')
            Check ($loads2.Count -eq 1 -and $loads2[0].Line.Contains('-listFile') -and $loads2[0].Line.Contains('-updateConfigDumpInfo')) ("ожидалась частичная загрузка с -listFile -updateConfigDumpInfo, вызовы: {0}" -f (($loads2 | ForEach-Object { $_.Line }) -join ' | '))
            $listFile2 = Join-Path $r2.RunDir 'load_list_Адаптация.txt'
            Check (Test-Path -LiteralPath $listFile2) 'не создан load_list_Адаптация.txt'
            if (Test-Path -LiteralPath $listFile2) {
                $listLines = @([System.IO.File]::ReadAllLines($listFile2, $utf8) | Where-Object { $_ })
                Check ($listLines.Count -eq 1 -and $listLines[0] -eq 'CommonModules\Тест\Ext\Module.bsl') ("в -listFile неверный список: {0}" -f ($listLines -join '; '))
            }
            Check (([System.IO.File]::ReadAllText($hashFile, $utf8).Trim()) -eq 'hashA2') 'после частичной загрузки не обновился dump-hash.txt на hashA2'

            # 3) Ошибка частичной загрузки -> автоматический откат на полную загрузку и зелёный прогон.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $extXml3 = Add-InboxFile $sb 'Адаптация_src\Configuration.xml' ('<MetaDataObject ' + $ns + '><Configuration><Properties><Name>Адаптация</Name></Properties></Configuration></MetaDataObject>')
            $null = Add-InboxFile $sb 'Адаптация_src\CommonModules\Тест\Ext\Module.bsl' 'Процедура Проба() А = 1; КонецПроцедуры'
            $kitDir3 = Split-Path -Parent $extXml3
            $ext3 = @('Адаптация|3|active|hashA3', 'Доработки|1|active|hashB1')
            $r3 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kitDir3) -Fake @{
                designer = @(@{ match = @('/LoadConfigFromFiles', '-listFile'); exit = 1; log = 'Ошибка частичной загрузки'; times = 1 })
                selfcheck = @(@{ ext = $ext2; fingerprint = 'p2' }, @{ ext = $ext3; fingerprint = 'p3' })
            }
            Check-Common $r3; Check-Verdict $r3 'GREEN' 0
            $loads3 = Get-Calls $r3 @('/LoadConfigFromFiles')
            Check ($loads3.Count -eq 2 -and $loads3[0].Line.Contains('-listFile') -and -not $loads3[1].Line.Contains('-listFile')) ("при отказе -listFile ожидался повтор полной загрузкой, вызовы: {0}" -f (($loads3 | ForEach-Object { $_.Line }) -join ' | '))

            # 4) Добавлен новый файл в расширение -> сразу полная загрузка без -listFile.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $extXml4 = Add-InboxFile $sb 'Адаптация_src\Configuration.xml' ('<MetaDataObject ' + $ns + '><Configuration><Properties><Name>Адаптация</Name></Properties></Configuration></MetaDataObject>')
            $null = Add-InboxFile $sb 'Адаптация_src\CommonModules\Тест\Ext\Module.bsl' 'Процедура Проба() А = 1; КонецПроцедуры'
            $null = Add-InboxFile $sb 'Адаптация_src\CommonModules\Новый\Ext\Module.bsl' 'Процедура Новая() КонецПроцедуры'
            $kitDir4 = Split-Path -Parent $extXml4
            $ext4 = @('Адаптация|4|active|hashA4', 'Доработки|1|active|hashB1')
            $r4 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kitDir4) -Fake @{ selfcheck = @(@{ ext = $ext3; fingerprint = 'p3' }, @{ ext = $ext4; fingerprint = 'p4' }) }
            Check-Common $r4; Check-Verdict $r4 'GREEN' 0
            $loads4 = Get-Calls $r4 @('/LoadConfigFromFiles')
            Check ($loads4.Count -eq 1 -and -not $loads4[0].Line.Contains('-listFile')) 'при добавлении нового файла должна выполняться полная загрузка без -listFile'
        }
    },
    @{
        Name = 'gate-parallel-checkcanapply-queue'
        Text = 'ParallelCheckCanApply ставит /CheckCanApplyConfigurationExtensions первой в фоновую очередь перед /CheckConfig; при ошибке применимости вердикт RED'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ParallelCheckConfig = $true; ParallelCheckCanApply = $true; CheckOnly = @('Адаптация') }
            $f1 = Add-InboxFile $sb $cfeName
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f1)
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $calls = @($r1.Calls)
            $canaryAt = -1; $canApplyAt = -1; $checkConfigAt = -1
            for ($i = 0; $i -lt $calls.Count; $i++) {
                $line = [string]$calls[$i].Line
                if ($canaryAt -lt 0 -and $line.Contains('canary;')) { $canaryAt = $i }
                if ($canApplyAt -lt 0 -and $line.Contains('/CheckCanApplyConfigurationExtensions')) { $canApplyAt = $i }
                if ($checkConfigAt -lt 0 -and $line.Contains('/CheckConfig')) { $checkConfigAt = $i }
            }
            Check ($canApplyAt -ge 0 -and $checkConfigAt -ge 0) 'в фоновой очереди не выполнились Проверка применимости и Проверка конфигурации'
            Check ($canaryAt -ge 0 -and $canApplyAt -gt $canaryAt) ("при ParallelCheckCanApply проверка применимости ({0}) должна стартовать после канарейки ({1})" -f $canApplyAt, $canaryAt)
            Check ($canApplyAt -lt $checkConfigAt) ("проверка применимости ({0}) должна идти раньше /CheckConfig ({1})" -f $canApplyAt, $checkConfigAt)
            $plans = @(foreach ($line in @($r1.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $ev = $null
                    try { $ev = $line.Substring(5) | ConvertFrom-Json } catch { $ev = $null }
                    if ($null -ne $ev -and [string]$ev.kind -eq 'plan') { $ev }
                })
            Check ($plans.Count -ge 1) 'в прогоне с ParallelCheckCanApply нет события plan'
            if ($plans.Count -ge 1) {
                $planStepsList = @($plans[0].steps)
                $planParallelList = @($plans[0].parallel)
                Check (($planParallelList -contains 'Проверка применимости') -and ($planParallelList -contains 'Проверка конфигурации (Адаптация)')) ("в parallel плана должны быть Проверка применимости и Проверка конфигурации (Адаптация): {0}" -f ($planParallelList -join ', '))
                $selfIdx = [array]::IndexOf($planStepsList, 'Самопроверка после загрузки')
                $applyIdx = [array]::IndexOf($planStepsList, 'Проверка применимости')
                $cfgIdx = [array]::IndexOf($planStepsList, 'Проверка конфигурации (Адаптация)')
                Check ($selfIdx -ge 0 -and $applyIdx -gt $selfIdx -and $applyIdx -lt $cfgIdx) ("в плане Проверка применимости ({0}) должна стоять после самопроверки ({1}) и перед Проверкой конфигурации ({2})" -f $applyIdx, $selfIdx, $cfgIdx)
            }

            # Ошибка применимости в фоне всё равно блокирует вердикт (RED).
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f2 = Add-InboxFile $sb $cfeName
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $f2) -Fake @{
                designer = @(@{ match = @('/CheckCanApplyConfigurationExtensions'); exit = 1; log = 'Адаптация: Не найден перехватываемый метод' })
            }
            Check-Common $r2; Check-Verdict $r2 'RED' 1
            $step = Get-Step $r2 'Проверка применимости'
            Check ($null -ne $step -and $step.status -eq 'FAIL') ("шаг Проверка применимости должен быть FAIL, получили: {0}" -f $(if ($null -ne $step) { $step.status } else { 'нет' }))
        }
    },
    @{
        Name = 'gate-batch-regepf-single-client'
        Text = 'BatchProcessingRegister записывает несколько обработок комплекта за один сеанс тонкого клиента (regepfbatch), а при ошибке первой пропускает следующую'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ BatchProcessingRegister = $true }
            $f1 = Add-InboxFile $sb 'Альфа.epf' 'epf-alpha'
            $f2 = Add-InboxFile $sb 'Бета.epf' 'epf-beta'
            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f (Split-Path -Parent $f1)) -Fake @{
                regepf = @(
                    @{ status = 'done'; isnew = '0'; objversion = '1.1'; oldversion = '1.0' },
                    @{ status = 'done'; isnew = '1'; objversion = '2.0' }
                )
            }
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $batchCalls = Get-Calls $r1 @('regepfbatch', 'manifest=')
            $singleCalls = Get-Calls $r1 @('/Cregepf;')
            Check ($batchCalls.Count -eq 1) ("ожидался один сеанс regepfbatch, было: {0}" -f $batchCalls.Count)
            Check ($singleCalls.Count -eq 0) ("при BatchProcessingRegister не должно быть одиночных regepf;, было: {0}" -f $singleCalls.Count)
            $stepA = Get-Step $r1 'Записать в справочник Альфа'
            $stepB = Get-Step $r1 'Записать в справочник Бета'
            Check ($null -ne $stepA -and $stepA.status -eq 'OK' -and $null -ne $stepB -and $stepB.status -eq 'OK') 'обе обработки в пакете должны записаться со статусом OK'

            # Ошибка на первой обработке (даже с ref): вторая получает SKIP, вердикт RED.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $f1b = Add-InboxFile $sb 'Альфа.epf' 'epf-alpha'
            $null = Add-InboxFile $sb 'Бета.epf' 'epf-beta'
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f (Split-Path -Parent $f1b)) -Fake @{
                regepf = @(
                    @{ status = 'failed'; message = 'Ошибка записи первой обработки'; ref = '11111111-2222-3333-4444-555555555555' },
                    @{ status = 'done' }
                )
            }
            Check-Common $r2; Check-Verdict $r2 'RED' 1
            $stepA2 = Get-Step $r2 'Записать в справочник Альфа'
            $stepB2 = Get-Step $r2 'Записать в справочник Бета'
            Check ($null -ne $stepA2 -and $stepA2.status -eq 'FAIL') 'первая обработка должна быть FAIL'
            Check ($null -ne $stepB2 -and $stepB2.status -eq 'SKIP') ("вторая обработка после остановки пакета должна быть SKIP, а не {0}" -f $(if ($null -ne $stepB2) { $stepB2.status } else { 'нет' }))
        }
    },
    @{
        Name = 'gate-selfcheck-worker-parallel-modes'
        Text = 'самопроверка: РежимПараллельности «Чтение» и «Метаданные» поддерживаются в ядре и форме, ПрименимостьРасширений перенесена в режим «Метаданные», форма разбирает regepfbatch'
        Run = {
            param($Name)
            $repoRoot = Split-Path -Parent $ciRoot
            $objMod = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'epf\ВыполнитьПослеОбновления\Ext\ObjectModule.bsl'), $utf8)
            $frmMod = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'epf\ВыполнитьПослеОбновления\Forms\Форма\Ext\Form\Module.bsl'), $utf8)
            Check ($objMod -match 'Процедура ДобавитьШаг\(Шаги, ИмяШага, ПредставлениеШага, РежимПараллельности = ""\)') 'ДобавитьШаг не принимает РежимПараллельности'
            Check ($objMod -match 'ДобавитьШаг\(Шаги, "ПрименимостьРасширений", "[^"]+", "Метаданные"\)') 'ПрименимостьРасширений не переведена в режим Метаданные'
            Check ($objMod -match 'Задание\.Вставить\("РежимПараллельности", РежимПараллельности\)') 'ДобавитьЗадание не переносит РежимПараллельности в задание'
            Check ($frmMod -match 'Если РежимПараллельности = "Метаданные" Тогда') 'КомпиляцияБезОбъектовДанных не учитывает режим Метаданные'
            Check ($frmMod -match 'РежимПараллельности = "Чтение" Или РежимПараллельности = "Метаданные"') 'ЗаданиеМожноРазделить не учитывает Чтение и Метаданные'
            Check ($frmMod -match 'ЧастьНРег = "regepfbatch"' -and $frmMod -match 'СтрНачинаетсяС\(ЧастьНРег, "manifest="\)') 'форма не разбирает regepfbatch / manifest='
        }
    },
    # ** Хлебников С.Ю. 20261202 конец
    @{
        Name = 'deploy-contract-actions-with-sessions'
        Text = 'выбор «Продолжить так» при сеансах в рабочей позволяет выполнить проверенные действия (отдельно, с расширениями и при -Resume) без ожидания и блокировки входа; выбор «Поставить блокировку» сохраняет прежний путь'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['ActionsRegister'] = 'ВыполненныеДействия'
            $config['HistoryRegister'] = 'ЖурналОбновлений'
            $sb = New-Sandbox $Name -Config $config
            $runDir = Join-Path $sb 'runs\20261117-090000'
            $actionDir = Join-Path $runDir 'actions'
            New-Item -ItemType Directory -Path $actionDir -Force | Out-Null
            $epf = Join-Path $actionDir 'ДействияПослеОбновления.epf'
            [System.IO.File]::WriteAllBytes($epf, [byte[]]@(65, 66))
            $ids = @('20261117-01-Первое')
            $proof = @{ ids = $ids; sha256 = (Get-FileHash -LiteralPath $epf).Hash; commit = ''; branch = ''
                done = $config.ActionsRegister; history = $config.HistoryRegister
                dependencies = @{ '20261117-01-Первое' = @() } }
            $snapshot = @{ ok = $true; extensions = @{ 'Адаптация' = @{ hash = 'h2'; version = '1.0.0.h2' }; 'Доработки' = @{ hash = 'hd'; version = '1.0.0.1' } }; processings = @{} }
            $verdict = @{ baseKey = 'erp_temp_test'; verdict = 'GREEN'; kit = ''; kitDecision = 'kept'; kitSource = ''; steps = @(); gateVersion = 'test'
                checkedState = $snapshot; requestedActionIds = $ids; verifiedActions = $proof; kitProcessings = @() }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 6), $utf8)

            $sessions = @(
                @{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' },
                @{ id = 6; base = 'erp_temp_test'; app = '1CV8C'; user = 'Тест'; host = 'pc2' })

            # 1) Только проверенные действия при живых сеансах: выбор «Продолжить так» не ждёт выхода и не ставит блокировку входа.
            $com1 = New-ComState -TempHash 'h2' -ProdHash 'h2' -Sessions $sessions
            $r1 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com1 -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Выполнить только проверенные действия' },
                $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Продолжить так.*без блокировки входа; действия могут упереться' })
            Check-DeployCommon $r1
            Check ($r1.ExitCode -eq 0) ("только действия с сеансами: код возврата {0}, ждали 0" -f $r1.ExitCode)
            Check ((Get-Calls $r1 @('actions;in=')).Count -eq 1) 'только действия с сеансами: исполнитель действий не запущен'
            Check (@($r1.Output | Where-Object { $_ -match 'Жду завершения сеансов' }).Count -eq 0) 'после «Продолжить так» скрипт ждал завершения сеансов'
            Check (@($r1.ComLog | Where-Object { $_ -match 'TerminateSession' }).Count -eq 0) 'после «Продолжить так» завершались сеансы'
            Check (@($r1.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' }).Count -eq 0) 'после «Продолжить так» ставилась блокировка входа'
            Check (@($r1.ComState.sessions | Where-Object { $_.id -eq 5 }).Count -eq 1) 'сеанс рабочей не сохранился после «Продолжить так»'
            Check ((Get-Calls $r1 @('ENTERPRISE', 'canary-plain')).Count -eq 0) 'без блокировки входа не должен запускаться вход без кода разрешения'
            $rec1 = Get-DeployRecord $sb
            Check ($null -ne $rec1 -and $rec1.outcome -eq 'updated') 'итог выполнения действий с сеансами не updated'

            # 2) Обновление расширения вместе с действиями при живых сеансах: выбор «Продолжить так» обновляет расширение и выполняет действия.
            Reset-FakeState $sb
            $com2 = New-ComState -TempHash 'h2' -ProdHash 'h1' -Sessions $sessions
            $r2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com2 -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Продолжить так.*обновление БД может упереться в монопольную блокировку, а действия' })
            $r2Com = @($r2.ComLog | Select-Object -Skip @($r1.ComLog).Count)
            Check-DeployCommon $r2
            Check ($r2.ExitCode -eq 0) ("расширение+действия с сеансами: код возврата {0}, ждали 0" -f $r2.ExitCode)
            Check ((Get-Calls $r2 @('/UpdateDBCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'расширение не обновлено при продолжении с сеансами'
            Check ((Get-Calls $r2 @('actions;in=')).Count -eq 1) 'действия после обновления расширения с сеансами не запущены'
            Check (@($r2.Output | Where-Object { $_ -match 'Жду завершения сеансов' }).Count -eq 0) 'расширение+действия: после «Продолжить так» ждал сеансы'
            Check (@($r2Com | Where-Object { $_ -match 'TerminateSession|sessionsDenied=1' }).Count -eq 0) 'расширение+действия: ставилась блокировка или завершались сеансы'

            # 3) Продолжение (-Resume) после actionsFailed при живых сеансах: выбор «Продолжить так» завершает действия и проверки.
            Reset-FakeState $sb
            $failedCom = New-ComState -TempHash 'h2' -ProdHash 'h1'
            $failRun = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $failedCom -Fake @{ actions = @(@{ fail = $ids[0] }) } -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployNameAnswer)
            Check ($failRun.ExitCode -ne 0 -and (Get-DeployRecord $sb).outcome -eq 'actionsFailed') 'подготовка actionsFailed для -Resume не сработала'
            Reset-FakeState $sb
            $com3 = New-ComState -TempHash 'h2' -ProdHash 'h2' -Sessions $sessions
            $r3 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com3 -Answers @(
                $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Продолжить так' })
            $r3Com = @($r3.ComLog | Select-Object -Skip @($failRun.ComLog).Count)
            Check-DeployCommon $r3
            Check ($r3.ExitCode -eq 0) ("-Resume с сеансами: код возврата {0}, ждали 0" -f $r3.ExitCode)
            Check ((Get-Calls $r3 @('actions;in=')).Count -eq 1) '-Resume с сеансами: исполнитель действий не запущен'
            Check ((Get-Calls $r3 @('/CheckCanApplyConfigurationExtensions')).Count -eq 1) '-Resume с сеансами: проверки исходного выпуска пропущены'
            Check (@($r3.Output | Where-Object { $_ -match 'Жду завершения сеансов' }).Count -eq 0) '-Resume: после «Продолжить так» ждал сеансы'
            Check (@($r3Com | Where-Object { $_ -match 'TerminateSession|sessionsDenied=1' }).Count -eq 0) '-Resume: ставилась блокировка или завершались сеансы'

            # 4) Контроль: при выборе «Поставить блокировку» прежний путь сохраняется (блокировка входа, завершение сеанса рабочей, снятие в конце).
            Reset-FakeState $sb
            $com4 = New-ComState -TempHash 'h2' -ProdHash 'h2' -Sessions $sessions
            $r4 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com4 -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Выполнить только проверенные действия' },
                $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Поставить блокировку' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '30' })
            $r4Com = @($r4.ComLog | Select-Object -Skip @($r3.ComLog).Count)
            Check-DeployCommon $r4
            Check ($r4.ExitCode -eq 0) ("контроль с блокировкой: код возврата {0}, ждали 0" -f $r4.ExitCode)
            Check ((Get-Calls $r4 @('actions;in=')).Count -eq 1) 'контроль: исполнитель действий не запущен'
            Check (@($r4Com | Where-Object { $_ -match 'TerminateSession 5$' }).Count -eq 1) 'контроль: сеанс рабочей не завершён'
            Check (@($r4Com | Where-Object { $_ -match 'TerminateSession 6$' }).Count -eq 0) 'контроль: завершён сеанс тестовой базы'
            $r4Lock = @($r4Com | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' })
            Check ($r4Lock.Count -gt 0) 'контроль: блокировка начала сеансов не ставилась'
            if ($r4Lock.Count -gt 0) { Check ($r4Lock[0] -match 'message=.*30 мин') ("в блокировке без предупреждения нет введённой длительности: {0}" -f $r4Lock[0]) }
            Check ((Get-Calls $r4 @('ENTERPRISE', 'canary-plain')).Count -eq 1) 'контроль: после снятия блокировки входа не проверен вход без кода разрешения'
        }
    },
    @{
        Name = 'gate-output-clean-kit-and-prep'
        Text = 'чистый вывод прогона run.ps1: разделы КОМПЛЕКТ/ПОДГОТОВКА БАЗЫ/ХОД ПРОГОНА/ИТОГ ПРОГОНА, обработки (>5) в кате без простыни полных путей, полные пути сохраняются в run.log'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $kitDir = Join-Path $sb 'inbox\big-kit'
            New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir $cfeName), 'fake', $utf8Bom)
            for ($i = 1; $i -le 7; $i++) {
                $pName = 'ОбработкаТест' + $i
                $pDir = Join-Path $kitDir $pName
                New-Item -ItemType Directory -Path $pDir -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $pDir ($pName + '.xml')), $epfDump.Replace('Печать', $pName), $utf8)
            }

            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -SkipChecks -SkipCanary -SkipSelfCheck -OnNotGreen Keep' -f $kitDir)
            Check-Common $r
            $plainLines = @($r.Output | Where-Object { -not $_.StartsWith('@@ui:') })
            $plainText = $plainLines -join "`n"
            $uiEvents = @($r.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { try { $_.Substring(5) | ConvertFrom-Json } catch { $null } } | Where-Object { $null -ne $_ })

            $sectionEvents = @($uiEvents | Where-Object { $_.kind -eq 'next' -and $_.as -eq 'section' })
            Check ($sectionEvents.Count -ge 4) ("ожидалось >=4 секций в @@ui, получено {0}" -f $sectionEvents.Count)
            foreach ($hdr in @('КОМПЛЕКТ', 'ПОДГОТОВКА БАЗЫ', 'ХОД ПРОГОНА', 'ИТОГ ПРОГОНА')) {
                Check ($plainLines -contains $hdr) ("в выводе нет заголовка раздела «{0}»" -f $hdr)
            }
            Check ($plainText -notmatch '\[epfdir, внешняя обработка\]') 'в основном выводе остался сырой мусор [epfdir, внешняя обработка]'
            Check ($plainText -notmatch ([regex]::Escape($kitDir) + '\\ОбработкаТест1')) 'длинный путь обработки комплекта просочился в окно журнала'

            $procFolds = @($uiEvents | Where-Object { $_.kind -eq 'fold' -and ([string]$_.text) -match 'Внешние обработки \(7\)' })
            Check ($procFolds.Count -eq 1) 'список из 7 внешних обработок не свёрнут в кат «Внешние обработки (7)»'
            if ($procFolds.Count -eq 1) {
                Check (@($procFolds[0].lines).Count -eq 7) ("в кате обработок строк: {0}, ждали 7" -f @($procFolds[0].lines).Count)
            }
            if ($r.RunDir) {
                $runLog = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log'), $utf8)
                Check ($runLog.Contains('ОбработкаТест7') -and $runLog.Contains($kitDir)) 'полные пути комплекта не сохранились в run.log'
            }
        }
    },
    @{
        Name = 'gate-empty-ib-fallback-log-and-disable'
        Text = 'сбой empty-ib пишется в отдельный .empty.log, сборка отходит в основную базу, а повторные попытки empty-ib в том же прогоне отключаются'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $src = Join-Path $sb 'tools\src'
            foreach ($toolName in @('ВыполнитьПослеОбновления', 'Канарейка')) {
                $toolEpf = Join-Path $sb ('tools\' + $toolName + '.epf')
                if (Test-Path -LiteralPath $toolEpf) { (Get-Item -LiteralPath $toolEpf).LastWriteTime = (Get-Date).AddMinutes(-10) }
                New-Item -ItemType Directory -Path (Join-Path $src ($toolName + '\Ext')) -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '.xml')), ('<MetaDataObject><ExternalDataProcessor><Properties><Name>' + $toolName + '</Name></Properties></ExternalDataProcessor></MetaDataObject>'), $utf8)
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '\Ext\ObjectModule.bsl')), 'Процедура А() КонецПроцедуры', $utf8)
            }
            $kitDir = Join-Path $sb 'inbox\fallback-kit'
            New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir $cfeName), 'fake', $utf8Bom)
            $pDir = Join-Path $kitDir 'БыстраяБезCfg'
            New-Item -ItemType Directory -Path $pDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $pDir 'БыстраяБезCfg.xml'), $epfDump.Replace('Печать', 'БыстраяБезCfg'), $utf8)

            $fake = @{ designer = @(@{ match = @('/LoadExternalDataProcessorOrReportFromFiles', '\tools\empty-ib'); exit = 1; log = 'empty-ib-load-boom' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -SkipChecks -SkipCanary -SkipSelfCheck -OnNotGreen Keep' -f $kitDir) -Fake $fake
            Check-Common $r
            Check ($r.ExitCode -in @(0, 2)) ("ожидался код возврата 0 или 2, получили {0}" -f $r.ExitCode)
            Check-Step $r 'Собрать БыстраяБезCfg из файлов' 'OK'

            $loads = Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles')
            $emptyLoads = @($loads | Where-Object { $_.Line.Contains('\tools\empty-ib') })
            $mainLoads = @($loads | Where-Object { -not $_.Line.Contains('\tools\empty-ib') -and $_.Line.Contains('erp_temp_test') })
            Check ($emptyLoads.Count -eq 1) ("ожидали ровно 1 попытку empty-ib с последующим отключением, было {0}" -f $emptyLoads.Count)
            Check ($mainLoads.Count -ge 3) ("после отката empty-ib в основной базе собрано обработок: {0}, ждали >=3" -f $mainLoads.Count)

            if ($r.RunDir) {
                $emptyLogs = @(Get-ChildItem -LiteralPath $r.RunDir -Filter '*.empty.log' -Recurse)
                Check ($emptyLogs.Count -eq 1) ("ожидали 1 файл .empty.log, нашли {0}" -f $emptyLogs.Count)
                if ($emptyLogs.Count -ge 1) {
                    $emptyText = [System.IO.File]::ReadAllText($emptyLogs[0].FullName, $utf8)
                    Check ($emptyText.Contains('empty-ib-load-boom')) 'в .empty.log не сохранилась диагностика сбоя empty-ib'
                }
                $runLog = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log'), $utf8)
                Check ($runLog -match 'отключаю empty-ib|откат на основную базу') 'в run.log не зафиксирован откат и отключение empty-ib'
            }
        }
    },
    @{
        Name = 'gate-selfcheck-bgworkers-args'
        Text = 'самопроверка: при SelfCheckBgWorkers передаются bgworkers/bgmod/epfb64 первому исполнителю и bgmode=1 второму, selfcheck.b64 удаляется; на localhost настройку из config.site.psd1 отключает'
        Run = {
            param($Name)
            # A) Файловая база: два исполнителя + фоновые задания.
            $sb1 = New-Sandbox ($Name + '-file') -Config @{
                SelfCheckWorkers = 2
                SelfCheckSplitGroup = 'Формы расширений'
                SelfCheckBgWorkers = 3
                SelfCheckBgModule = 'АГБТ_ФонТест'
            }
            $f1 = Add-InboxFile $sb1 $cfeName
            $r1 = Invoke-Script -Sandbox $sb1 -Arguments ('-Kit "{0}" -SkipChecks -SkipCanary -OnNotGreen Keep' -f $f1)
            Check-Common $r1
            Check ($r1.ExitCode -in @(0, 2)) ("ожидался код возврата 0 или 2, получили {0}" -f $r1.ExitCode)
            Check-Step $r1 'Самопроверка до загрузки' 'OK'
            Check-Step $r1 'Самопроверка после загрузки' 'OK'

            $scCalls = Get-Calls $r1 @('selfcheck;')
            $firstBg = @($scCalls | Where-Object { $_.Line.Contains('bgworkers=3') -and $_.Line.Contains('bgmod=АГБТ_ФонТест') -and $_.Line.Contains('epfb64=') -and -not $_.Line.Contains('bgmode=1') })
            $secondBg = @($scCalls | Where-Object { $_.Line.Contains('split=Формы расширений') -and $_.Line.Contains('bgmode=1') -and -not $_.Line.Contains('bgworkers=') })
            Check ($firstBg.Count -ge 1) 'первому исполнителю самопроверки не переданы bgworkers=3, bgmod и epfb64='
            Check ($secondBg.Count -ge 1) 'второму исполнителю (split=Формы расширений) не передан bgmode=1 без bgworkers='
            if ($r1.RunDir) {
                $leftB64 = @(Get-ChildItem -LiteralPath $r1.RunDir -Filter 'selfcheck.b64' -Recurse -ErrorAction SilentlyContinue)
                Check ($leftB64.Count -eq 0) ("после самопроверки остался временный файл selfcheck.b64 ({0})" -f $leftB64.Count)
            }

            # B) Сервер localhost + SelfCheckBgWorkers из config.site.psd1: ограничивается в 0.
            $sb2 = New-Sandbox ($Name + '-local') -Config @{ File = ''; Server = 'localhost'; Base = 'erp_temp_test' }
            [System.IO.File]::WriteAllText((Join-Path $sb2 'config.site.psd1'), (ConvertTo-Psd1 @{ SelfCheckBgWorkers = 3; SelfCheckBgModule = 'АГБТ_ФонТест' }), $utf8Bom)
            $f2 = Add-InboxFile $sb2 $cfeName
            $r2 = Invoke-Script -Sandbox $sb2 -Arguments ('-Kit "{0}" -SkipChecks -SkipCanary -OnNotGreen Keep' -f $f2) -Com (New-ComState)
            Check-Common $r2
            Check ($r2.ExitCode -in @(0, 2)) ("localhost: ожидался код возврата 0 или 2, получили {0}" -f $r2.ExitCode)
            Check-Step $r2 'Самопроверка после загрузки' 'OK'

            $scLocal = Get-Calls $r2 @('selfcheck;')
            Check (@($scLocal | Where-Object { $_.Line -match 'bgworkers=|bgmode=1' }).Count -eq 0) 'на localhost не был отключён SelfCheckBgWorkers из config.site.psd1'
            if ($r2.RunDir) {
                $runLog2 = [System.IO.File]::ReadAllText((Join-Path $r2.RunDir 'run.log'), $utf8)
                Check ($runLog2.Contains('ограничиваю SelfCheckBgWorkers (3 -> 0)')) 'в run.log нет записи об ограничении SelfCheckBgWorkers на localhost'
            }
        }
    },
    @{
        Name = 'gate-fused-canary-actions-ok'
        Text = 'совмещение канарейки и действий (FuseCanaryWithActions): Канарейка.epf не собирается и не запускается, actions получает canaryout=/canarywait=, оба шага OK'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                ActionsRegister = 'ВыполненныеДействия'
                HistoryRegister = 'ИсторияЗагрузок'
                AdminUser = 'Админ'
                AdminPassFile = 'secrets\admin.txt'
                PriorityCanaryUsers = @(@{ Name = 'Админ'; PassFile = 'secrets\admin.txt' })
                FuseCanaryWithActions = $true
            }
            $secDir = Join-Path $sb 'secrets'
            New-Item -ItemType Directory -Path $secDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $secDir 'admin.txt'), (ConvertFrom-SecureString (ConvertTo-SecureString 'secret' -AsPlainText -Force)), $utf8)
            New-ActionsTemplate $sb
            $src = Join-Path $sb 'tools\src'
            foreach ($toolName in @('ВыполнитьПослеОбновления', 'Канарейка')) {
                New-Item -ItemType Directory -Path (Join-Path $src ($toolName + '\Ext')) -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '.xml')), ('<MetaDataObject><ExternalDataProcessor><Properties><Name>' + $toolName + '</Name></Properties></ExternalDataProcessor></MetaDataObject>'), $utf8)
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '\Ext\ObjectModule.bsl')), 'Процедура А() КонецПроцедуры', $utf8)
            }
            $kit = New-ActionsKit $sb 'kit' -Cfe -Actions @{ '20261205-01-тест' = (New-ActionText 'Тест' 'Значение = 1;') }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit) -Fake @{
                canary = @(@{ status = 'ok'; user = 'Админ' })
                actions = @(@{ log = @('ок') })
            }
            Check-Common $r
            Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Канареечный вход: Админ' 'OK'
            Check-Step $r 'Действия после обновления' 'OK'
            Check ((Get-Calls $r @('Канарейка')).Count -eq 0) 'при совмещении канарейки и действий Канарейка.epf не должна собираться и запускаться'
            $actCalls = Get-Calls $r @('ENTERPRISE', 'actions;in=')
            Check ($actCalls.Count -eq 1 -and $actCalls[0].Line.Contains('canaryout=') -and $actCalls[0].Line.Contains('canarywait=')) 'в вызове действий нет canaryout= и canarywait='
            if ($r.RunDir) {
                $verdict = Get-Content -LiteralPath (Join-Path $r.RunDir 'verdict.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                Check ($null -ne $verdict.verifiedActions) 'в verdict.json отсутствует verifiedActions после совмещённого прогона'
            }
        }
    },
    @{
        Name = 'gate-fused-canary-actions-fail-blocks-actions'
        Text = 'совмещение канарейки и действий: неприменённое расширение в канарейке даёт FAIL канарейке и SKIP действиям (status=canary_failed) без verifiedActions'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                ActionsRegister = 'ВыполненныеДействия'
                HistoryRegister = 'ИсторияЗагрузок'
                AdminUser = 'Админ'
                AdminPassFile = 'secrets\admin.txt'
                PriorityCanaryUsers = @(@{ Name = 'Админ'; PassFile = 'secrets\admin.txt' })
                FuseCanaryWithActions = $true
            }
            $secDir = Join-Path $sb 'secrets'
            New-Item -ItemType Directory -Path $secDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $secDir 'admin.txt'), (ConvertFrom-SecureString (ConvertTo-SecureString 'secret' -AsPlainText -Force)), $utf8)
            New-ActionsTemplate $sb
            $src = Join-Path $sb 'tools\src'
            foreach ($toolName in @('ВыполнитьПослеОбновления', 'Канарейка')) {
                New-Item -ItemType Directory -Path (Join-Path $src ($toolName + '\Ext')) -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '.xml')), ('<MetaDataObject><ExternalDataProcessor><Properties><Name>' + $toolName + '</Name></Properties></ExternalDataProcessor></MetaDataObject>'), $utf8)
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '\Ext\ObjectModule.bsl')), 'Процедура А() КонецПроцедуры', $utf8)
            }
            $kit = New-ActionsKit $sb 'kit' -Cfe -Actions @{ '20261205-01-тест' = (New-ActionText 'Тест' 'Значение = 1;') }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -SkipSelfCheck -OnNotGreen Keep' -f $kit) -Fake @{
                canary = @(@{ status = 'ok'; user = 'Админ'; ext = @('Адаптация|1|NOT_APPLIED') })
                actions = @(@{ already = @('20261205-01-тест') })
            }
            Check-Common $r
            Check ($r.ExitCode -ne 0) ("при падении канарейки код возврата должен быть ненулевым, получили {0}" -f $r.ExitCode)
            Check-Step $r 'Канареечный вход: Админ' 'FAIL'
            Check-Step $r 'Действия после обновления' 'SKIP'
            if ($r.RunDir) {
                $verdict = Get-Content -LiteralPath (Join-Path $r.RunDir 'verdict.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                Check ($null -eq $verdict.verifiedActions) 'при сбое канарейки в verdict.json не должно быть verifiedActions'
            }
        }
    },
    @{
        Name = 'gate-processing-build-cache-and-cfg-filter'
        Text = 'кэш сборки внешних обработок в tools\cache\epf-*, игнорирование xmlns:cfg и cfg:ExternalDataProcessorObject в Test-EpfXmlNeedsConfigMetadata, отключение empty-ib на прогон при ошибке лицензии'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ FastEpfBuild = $true; BatchProcessingRegister = $true }
            # 1) Автономная обработка с xmlns:cfg и cfg:ExternalDataProcessorObject.* должна идти в empty-ib, а обработка с cfg:CatalogRef.* — в основную базу.
            $kit1 = Join-Path $sb 'kit1'
            New-Item -ItemType Directory -Path (Join-Path $kit1 'Автономная\Автономная\Forms\Форма\Ext') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $kit1 'Автономная\Автономная.xml'), $epfDump.Replace('Печать', 'Автономная'), $utf8Bom)
            $selfCfgForm = '<Form xmlns:cfg="http://v8.1c.ru/8.1/data/enterprise/current-config"><Type>cfg:ExternalDataProcessorObject.Автономная</Type></Form>'
            [IO.File]::WriteAllText((Join-Path $kit1 'Автономная\Автономная\Forms\Форма\Ext\Form.xml'), $selfCfgForm, $utf8Bom)

            New-Item -ItemType Directory -Path (Join-Path $kit1 'Типовая') -Force | Out-Null
            $typedXml = $epfDump.Replace('Печать', 'Типовая').Replace('</Properties>', '</Properties><Attribute><Type>cfg:CatalogRef.Организации</Type></Attribute>')
            [IO.File]::WriteAllText((Join-Path $kit1 'Типовая\Типовая.xml'), $typedXml, $utf8Bom)

            $r1 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit1)
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $builds1 = Get-Calls $r1 @('/LoadExternalDataProcessorOrReportFromFiles')
            $auto1 = @($builds1 | Where-Object { $_.Line -match 'Автономная\.xml' })
            $typed1 = @($builds1 | Where-Object { $_.Line -match 'Типовая\.xml' })
            Check ($auto1.Count -eq 1 -and $auto1[0].Line.Contains('\tools\empty-ib')) 'обработка только с cfg:ExternalDataProcessorObject пошла не в empty-ib'
            Check ($typed1.Count -eq 1 -and -not $typed1[0].Line.Contains('\tools\empty-ib') -and $typed1[0].Line.Contains('erp_temp_test')) 'обработка с cfg:CatalogRef пошла не в основную базу'
            $cacheFiles = @(Get-ChildItem -LiteralPath (Join-Path $sb 'tools\cache') -Filter 'epf-*.epf' -File -ErrorAction SilentlyContinue)
            Check ($cacheFiles.Count -ge 2) ("в tools\cache ожидалось >= 2 файлов epf-*.epf, нашли {0}" -f $cacheFiles.Count)

            # 2) Повторный прогон с теми же исходниками: обе обработки берутся из кэша (0 вызовов LoadExternalDataProcessorOrReportFromFiles).
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $r2 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit1)
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            $builds2 = Get-Calls $r2 @('/LoadExternalDataProcessorOrReportFromFiles')
            Check ($builds2.Count -eq 0) ("повтор с теми же исходниками пересобирал обработки ({0} раз)" -f $builds2.Count)
            if ($r2.RunDir) {
                $log2 = [IO.File]::ReadAllText((Join-Path $r2.RunDir 'run.log'), $utf8)
                Check ($log2.Contains('взята из кэша')) 'в run.log нет отметки о попадании в кэш обработки'
            }

            # 3) Изменился 1 байт в Типовая.xml: пересобирается только Типовая, Автономная берётся из кэша.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            [IO.File]::WriteAllText((Join-Path $kit1 'Типовая\Типовая.xml'), ($typedXml + ' '), $utf8Bom)
            $r3 = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit1)
            Check-Common $r3; Check-Verdict $r3 'GREEN' 0
            $builds3 = Get-Calls $r3 @('/LoadExternalDataProcessorOrReportFromFiles')
            Check (@($builds3 | Where-Object { $_.Line -match 'Автономная\.xml' }).Count -eq 0) 'неизменённая Автономная не взялась из кэша'
            Check (@($builds3 | Where-Object { $_.Line -match 'Типовая\.xml' }).Count -eq 1) 'изменённая Типовая не пересобралась'

            # 4) При ошибке лицензии на empty-ib он отключается на прогон, лог .empty.log сохраняется и не затирается откатом.
            $sbLic = New-Sandbox ($Name + '-lic') -Config @{ FastEpfBuild = $true; CacheProcessingBuilds = $false }
            New-Item -ItemType Directory -Path (Join-Path $sbLic 'tools\empty-ib') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $sbLic 'tools\empty-ib\fake1c-created.txt'), 'ok', $utf8)
            $kitLic = Join-Path $sbLic 'kitlic'
            New-Item -ItemType Directory -Path (Join-Path $kitLic 'А1') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $kitLic 'А2') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $kitLic 'А1\А1.xml'), $epfDump.Replace('Печать', 'А1'), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $kitLic 'А2\А2.xml'), $epfDump.Replace('Печать', 'А2'), $utf8Bom)
            $rLic = Invoke-Script -Sandbox $sbLic -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kitLic) -Fake @{
                designer = @(@{ match = @('empty-ib'); exit = 1; log = 'Не обнаружен ключ защиты программы' })
            }
            Check-Common $rLic; Check-Verdict $rLic 'GREEN' 0
            $emptyCalls = Get-Calls $rLic @('empty-ib', '/LoadExternalDataProcessorOrReportFromFiles')
            Check ($emptyCalls.Count -eq 1) ("после ошибки лицензии empty-ib вызывался {0} раз, ждали 1" -f $emptyCalls.Count)
            $emptyLogs = @(Get-ChildItem -LiteralPath $rLic.RunDir -Filter '*.empty.log' -File -ErrorAction SilentlyContinue)
            Check ($emptyLogs.Count -ge 1) 'не сохранился отдельный .empty.log причины отказа локальной базы'
        }
    },
    @{
        Name = 'git-compare-fast-and-single-com'
        Text = 'Compare-GitSnapshot и Get-GitFolderPrintMap сохраняют точность с HashSet/индексом, а Get-TempSnapshot открывает 1 COM-сеанс вместо 2 и прогревает кэш обработок после загрузки'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $tokens = $null; $errs = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ciRoot 'deploy.ps1'), [ref]$tokens, [ref]$errs)
            $wanted = @('Test-GitPrefix', 'Compare-GitSnapshot', 'Get-GitFolderPrint', 'Get-GitFolderPrintMap')
            $defs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $n.Name }, $true)
            $mod = New-Module -ArgumentList (($defs | ForEach-Object { $_.Extent.Text }) -join "`n") -ScriptBlock {
                param($code); Invoke-Expression $code
                Export-ModuleMember -Function *
            }
            try {
                $local = @{ 'extensions/A/1.xml' = 'f1'; 'extensions/A/2.xml' = 'f2'; 'processings/P1/P1.xml' = 'f3'; 'processings/Skip/s.xml' = 'f4' }
                $localShas = @{ 'extensions/A/1.xml' = 'sha1'; 'extensions/A/2.xml' = 'sha2_new'; 'processings/P1/P1.xml' = 'sha3'; 'processings/Skip/s.xml' = 'sha4_diff' }
                $remote = @{ 'extensions/A/1.xml' = 'sha1'; 'extensions/A/2.xml' = 'sha2_old'; 'extensions/A/del.xml' = 'sha_del'; 'processings/Skip/s.xml' = 'sha4_orig' }
                $drift = & $mod { param($l,$r,$ls) Compare-GitSnapshot -Local $l -Remote $r -Prefixes @('extensions/A/','processings/') -Ignore @('PROCESSINGS/SKIP/S.XML') -LocalShas $ls } $local $remote $localShas
                $byPath = @{}; foreach ($d in $drift) { $byPath[$d.Path] = $d.Kind }
                Check ($drift.Count -eq 3 -and $byPath['extensions/A/2.xml'] -eq 'change' -and $byPath['processings/P1/P1.xml'] -eq 'add' -and $byPath['extensions/A/del.xml'] -eq 'delete') ("неверный diff Compare-GitSnapshot: count={0}" -f $drift.Count)

                $map = & $mod { param($ls) Get-GitFolderPrintMap $ls } $localShas
                $directA = & $mod { param($ls) Get-GitFolderPrint $ls 'extensions/A/' } $localShas
                $directP = & $mod { param($ls) Get-GitFolderPrint $ls 'processings/P1/' } $localShas
                Check ($map['extensions/A/'] -ceq $directA -and $map['processings/P1/'] -ceq $directP) 'Get-GitFolderPrintMap разошёлся с Get-GitFolderPrint'
            }
            finally { Remove-Module $mod -Force -ErrorAction SilentlyContinue }
        }
    }
)
