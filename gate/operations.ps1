#requires -Version 5.1
# ** Хлебников С.Ю. 20261124 Журнал операций. Основной процесс пишет только на диск, GitHub обслуживает publish.ps1.
function Get-OperationRoot {
    param([hashtable]$Settings)
    $deploy = [string]$Settings['DeployDir']
    if (-not $deploy) { $deploy = 'deploy' }
    if (-not [IO.Path]::IsPathRooted($deploy)) {
        $base = $PSScriptRoot
        $configured = Get-Variable -Name GateReportSettingsRoot -Scope Script -ErrorAction SilentlyContinue
        if ($configured -and $configured.Value) { $base = $configured.Value }
        $deploy = Join-Path $base $deploy
    }
    return (Join-Path $deploy 'operations')
}

function Test-OperationEnabled {
    param([hashtable]$Settings)
    return (($Settings['PublishOperations'] -or $Settings['RunProgressToGit']) -and [bool]$Settings['RunFilesRepo'])
}

function Start-OperationSender {
    param([hashtable]$Settings, [string]$ConfigPath, [string]$InstalledRoot = '')
    if (-not (Test-OperationEnabled $Settings)) { return }
    try {
        $ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
        $scriptFile = Join-Path $PSScriptRoot 'publish.ps1'
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -WatchOperations -Config "{1}"' -f $scriptFile, $ConfigPath
        if ($InstalledRoot) { $arguments += ' -InstalledRoot "{0}"' -f (Resolve-Path -LiteralPath $InstalledRoot).Path }
        Start-Process -FilePath powershell.exe -ArgumentList $arguments -WindowStyle Hidden -ErrorAction Stop
    } catch { Write-Warning ("Не удалось запустить отправку журнала операций с профилем {0}. Проверьте доступность powershell.exe и publish.ps1 и повторите publish.ps1 -Pending с этим профилем." -f $ConfigPath) }
}

function Get-OperationRoute {
    param([hashtable]$Settings)
    $branch = [string]$Settings['RunFilesBranch']
    if (-not $branch) { $branch = 'gate-runs' }
    return ([string]$Settings['RunFilesRepo']).ToLowerInvariant() + '|' + $branch
}

function Get-OperationSenderStem {
    param([string]$Route)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return 'sender-' + [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($Route))).Replace('-','') }
    finally { $hash.Dispose() }
}

function Set-OperationRouteFile {
    param([string]$Path, [string]$Route)
    if ([IO.File]::Exists($Path)) { return }
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp,$Route)
        try { [IO.File]::Move($tmp,$Path) } catch [IO.IOException] { if (-not [IO.File]::Exists($Path)) { throw } }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Set-OperationHistoryRoute {
    param([string]$Directory, [hashtable]$Settings)
    try {
        $route = 'disabled'
        if ($Settings['PublishOperations'] -and $Settings['RunFilesRepo']) { $route = Get-OperationRoute $Settings }
        Set-OperationRouteFile (Join-Path $Directory 'operation-route.txt') $route
    } catch { Write-Warning 'Не удалось записать назначение истории выпуска. Проверьте права на папку выпуска.' }
}

function Test-OperationLegacyRoute {
    # В старых очередях не было назначения. Их может принять только исходный основной профиль.
    # Закрепляем назначение: смена профиля не отправляет исторические записи в другой репозиторий.
    param([string]$Spool, [string]$Route)
    $marker = Join-Path $Spool 'legacy-route.txt'
    if (-not [IO.File]::Exists($marker)) {
        $dir = $PSScriptRoot
        $rootSetting = Get-Variable GateReportSettingsRoot -Scope Script -ErrorAction SilentlyContinue
        if ($rootSetting -and $rootSetting.Value) { $dir = $rootSetting.Value }
        $profile = Join-Path $dir 'config.psd1'
        if (-not [IO.File]::Exists($profile)) { return $false }
        $default = Read-PublishConfig $profile
        if (-not $default['PublishOperations'] -or -not $default['RunFilesRepo'] -or (Get-OperationRoot $default) -ne $Spool) { return $false }
        Set-OperationRouteFile $marker (Get-OperationRoute $default)
    }
    return [IO.File]::ReadAllText($marker) -ceq $Route
}

function ConvertTo-OperationFieldMap {
    # На входе отправителя JSON даёт PSCustomObject, на входе писателя — таблицу.
    param($Value)
    if ($Value -is [Collections.IDictionary]) { return $Value }
    # В PS 5.1 [pscustomobject] совпадает с [PSObject] и ловит строки ConvertTo-Json.
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $fields = @{}
        foreach ($property in $Value.PSObject.Properties) { $fields[$property.Name] = $property.Value }
        return $fields
    }
}

function ConvertTo-OperationPipeline {
    param($Value, $Secrets)
    $fields = ConvertTo-OperationFieldMap $Value
    if ($null -eq $fields -or $fields['phase'] -isnot [string] -or $fields['phase'] -cnotin @('discovery','execution','finished') -or
        $fields['confidence'] -isnot [string] -or $fields['confidence'] -cnotin @('unknown','low','medium','high') -or
        $fields['waitKind'] -isnot [string] -or $fields['waitKind'] -cnotin @('','operator','sessions') -or $fields['nodes'] -isnot [Collections.IList]) { return }

    $plan = [ordered]@{phase=$fields['phase']; confidence=$fields['confidence']; waitKind=$fields['waitKind']}
    foreach ($key in 'done','total','elapsedSeconds','etaSeconds','etaUnknown','operatorWaitSeconds','sessionWaitSeconds','workSeconds','downtimeSeconds') {
        if ($key -in @('workSeconds','downtimeSeconds') -and -not $fields.Contains($key)) { continue }
        if ([string]$fields[$key] -cnotmatch '^[0-9]{1,15}$') { return }
        $plan[$key] = [long][string]$fields[$key]
    }
    if ($fields.Contains('downtimeActive')) {
        if ($fields['downtimeActive'] -isnot [bool]) { return }
        $plan.downtimeActive = $fields['downtimeActive']
    }
    if ($plan.total -ne $fields['nodes'].Count -or $plan.done -gt $plan.total -or $plan.etaUnknown -gt $plan.total) { return }

    # Заголовки локального окна могут содержать имена файлов, баз, пользователей.
    # В удалённом журнале используем собственные подписи и только служебные идентификаторы.
    $labels = @{
        profile='Настройки и окружение'; target='Проверка цели и предыдущих обновлений'; verdict='Проверенный прогон гейта'
        'release-history'='История выпусков'; 'compare-extensions'='Сверка расширений'; 'compare-processings'='Сверка обработок'
        'export-processings-temp'='Выгрузка обработок тестовой базы'; 'export-processings-prod'='Выгрузка обработок рабочей базы'
        selection='Выбор состава выпуска'; preflight='Проверка состава и окна обновления'; sessions='Подготовка базы и проверка сеансов'
        'undo-prepared'='Отмена подготовки'; 'confirm-base'='Подтверждение базы'; 'seal-prepared'='Фиксация комплекта'
        'confirm-cancel'='Подтверждение отмены подготовки'; 'prepared-copies'='Резервные копии из подготовки'
        journal='Журнал выпуска'; recovery='Восстановление после ошибки'; 'recover-preparation'='Восстановление подготовки'
        'verify-before-write'='Сверка перед записью'; 'verify-actions'='Сверка выполненных действий'
        actions='Действия после обновления'; article='Статья в базу знаний'; 'release-record'='Итог выпуска'
        'apply-check'='Проверка применимости'; selfcheck='Самопроверка'; unlock='Снятие блокировки'
        'plain-login'='Проверка входа'; report='Отчёт об изменениях'; mirror='Сохранение состояния расширений'
        load='Загрузка расширения'; apply='Обновление конфигурации базы'; backup='Резервная копия'
        take='Получение расширения'; 'dump-prod'='Выгрузка из целевой базы'; 'dump-temp'='Выгрузка из тестовой базы'
        processing='Запись обработки'; canary='Канареечный вход'
    }
    $nodes = New-Object 'System.Collections.Generic.List[object]'
    $seen = @{}
    foreach ($item in $fields['nodes']) {
        $node = ConvertTo-OperationFieldMap $item
        if ($null -eq $node -or $node['id'] -isnot [string] -or $node['id'] -cnotmatch '^[a-z][a-z0-9_-]{0,95}$' -or
            $node['status'] -isnot [string] -or $node['status'] -cnotin @('pending','active','done','failed','skipped','notrun') -or
            [string]$node['elapsedSeconds'] -cnotmatch '^[0-9]{1,15}$') { return }
        $id = $node['id']
        if ($seen.ContainsKey($id)) { return }
        $seen[$id] = $true
        $key = $id
        if ($id -cmatch '^(load|apply|backup|take|dump-prod|dump-temp|processing|canary)-[a-f0-9]{20}(?:-[1-9][0-9]*)?$') { $key = $Matches[1] }
        elseif ($id -ceq 'canary-admin') { $key = 'canary' }
        $title = $labels[$key]
        foreach ($secret in $Secrets) {
            if (Test-GateReportSecretValue $id $secret) { $title = $null; break }
        }
        if (-not $title) {
            $id = 'stage-' + ($nodes.Count + 1)
            $title = 'Этап ' + ($nodes.Count + 1)
        }
        $public = [ordered]@{id=$id; title=$title; status=$node['status']; elapsedSeconds=[long][string]$node['elapsedSeconds']}
        if ($null -ne $node['expectedSeconds']) {
            if ([string]$node['expectedSeconds'] -cnotmatch '^[0-9]{1,15}$') { return }
            $public.expectedSeconds = [long][string]$node['expectedSeconds']
        }
        if ($node.Contains('overdue')) {
            if ($node['overdue'] -isnot [bool]) { return }
            $public.overdue = $node['overdue']
        }
        $nodes.Add($public)
    }
    $plan.nodes = $nodes.ToArray()
    return $plan
}


# ** Хлебников С.Ю. 20261204 Белый список диагностики модульных тестов, в том числе при повторной отправке.
function ConvertTo-OperationUnitTests {
    param($Value, $Secrets)
    $fields = ConvertTo-OperationFieldMap $Value
    if ($null -eq $fields -or $fields['code'] -isnot [string] -or $fields['code'] -cnotin @(
        'catalog_missing','all_disabled','engine_missing','client_no_start','client_exited','timeout',
        'report_missing','report_invalid','report_empty','report_incomplete','exit_mismatch',
        'new_failure','baseline_difference','known_failure','passed')) { return }
    $safe = [ordered]@{code=$fields['code']}
    foreach ($key in 'reported','expected','passed','failed','skipped','missing','newFailed','knownFailed','gone','changed','disabled','catalogProblems','assertionFailed','runtimeErrors') {
        if ($null -ne $fields[$key] -and [string]$fields[$key] -cmatch '^[0-9]{1,9}$') { $safe[$key] = [long]$fields[$key] }
    }
    if ($null -ne $fields['exitCode'] -and [string]$fields['exitCode'] -cmatch '^-?[0-9]{1,10}$') { $safe.exitCode = [long]$fields['exitCode'] }
    $ids = @(
        foreach ($id in @($fields['testIds'])) {
            if ($id -isnot [string] -or $id.Length -gt 180 -or $id -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*\.[\p{L}_][\p{L}\p{Nd}_]*$') { continue }
            $blocked = $false
            foreach ($secret in $Secrets) {
                if ($secret.Value -and $id.Contains([string]$secret.Value)) { $blocked = $true; break }
            }
            if (-not $blocked) { $id }
        }
    )
    if ($ids.Count) { $safe.testIds = @($ids | Select-Object -Unique -First 20) }
    return $safe
}
# ** Хлебников С.Ю. 20261204 конец

# ** Хлебников С.Ю. 20261209 Белый список диагностики шагов, устойчивые замечания и сжатие running-тиков.
function ConvertTo-OperationStepDiagnostic {
    param($Value, $Secrets)
    $fields = ConvertTo-OperationFieldMap $Value
    if ($null -eq $fields -or $fields['kind'] -isnot [string] -or $fields['kind'] -cnotin @(
        'selfcheck','exchange','coverage','exchange_rules','metrics','config_check','canary','actions','processing','extension','generic')) { return }
    if ($fields['code'] -isnot [string] -or $fields['code'] -cnotin @(
        'passed','no_reference','new_errors','new_warnings','new_skips','snapshot_changed','incomplete','multiple','failed',
        'disabled','not_checked','broken','new_failed','still_broken','new_uncovered','receive_unchecked','problems',
        'no_dumps','r1_errors','slow_operations','insufficient_history','no_baseline','timeout','designer_busy',
        'empty_log_101','exec_failed','not_applied','extensions_unverified','login_failed','no_users','missing_client',
        'missing_epf','warning','hash_mismatch','build_failed','register_failed','ref_mismatch','probe_failed',
        'load_failed','update_failed','conflict','dump_failed')) { return }
    $safe = [ordered]@{ kind = $fields['kind']; code = $fields['code'] }
    if ($null -ne $fields['counts']) {
        $rawCounts = ConvertTo-OperationFieldMap $fields['counts']
        if ($null -ne $rawCounts) {
            $counts = [ordered]@{}
            foreach ($key in @(
                'records','errorsTotal','newErrors','newWarnings','newSkips','knownErrors','fixedErrors','goneOk','problems',
                'snapshotsTotal','snapshotsChanged','snapshotsAdded','snapshotsGone',
                'exchangeTotal','exchangeOk','broken','newFailed','stillBroken','fixed','gone','rulesChanged',
                'total','covered','compiledOnly','uncovered','newUncovered','testHints','receiveUnchecked',
                'r1Errors','r1Excluded','r2Warnings','r2NewWarnings','r3Changes','r4Info','modules','hooks',
                'measured','compared','slow',
                'newLines','newRed','newYellow','known','missing',
                'activeExtensions','notApplied','exitCode')) {
                if (-not $rawCounts.Contains($key) -or $null -eq $rawCounts[$key]) { continue }
                $rawNum = [string]$rawCounts[$key]
                $pattern = if ($key -ceq 'exitCode') { '^-?[0-9]{1,10}$' } else { '^[0-9]{1,9}$' }
                if ($rawNum -cmatch $pattern) { $counts[$key] = [long]$rawNum }
            }
            if ($counts.Count -gt 0) { $safe.counts = $counts }
        }
    }
    if ($null -ne $fields['items']) {
        $items = @(
            foreach ($item in @($fields['items'])) {
                if ($item -isnot [string] -or $item.Length -lt 1 -or $item.Length -gt 180) { continue }
                if ($item -cmatch '^[a-zA-Z]:' -or $item -match '(?i)(?:gh[pousr]_|github_pat_|AKIA|xox[baprs]_|eyJ)') { continue }
                if ($item -cnotmatch '^[\p{L}\p{Nd}_.-]+(?:[\|/:][\p{L}\p{Nd}_.-]+){0,7}$') { continue }
                $blocked = $false
                foreach ($secret in $Secrets) {
                    if (Test-GateReportSecretValue $item $secret) { $blocked = $true; break }
                }
                if (-not $blocked) { $item }
            }
        )
        if ($items.Count -gt 0) { $safe.items = @($items | Select-Object -Unique -First 20) }
    }
    return $safe
}

function Format-OperationStepDiagnosticSummary {
    param($Diagnostic)
    $fields = ConvertTo-OperationFieldMap $Diagnostic
    if ($null -eq $fields) { return '' }
    $codeLabels = @{
        passed = 'пройдено'
        no_reference = 'нет эталона'
        new_errors = 'новые ошибки'
        new_warnings = 'новые предупреждения'
        new_skips = 'новые пропуски'
        snapshot_changed = 'изменились снимки'
        incomplete = 'неполный прогон'
        multiple = 'несколько причин'
        failed = 'ошибка выполнения'
        disabled = 'отключено'
        not_checked = 'обмен не проверен'
        broken = 'сломалась выгрузка обмена'
        new_failed = 'ошибка выгрузки нового объекта'
        still_broken = 'обмен сломан до комплекта'
        new_uncovered = 'новые пробелы покрытия'
        receive_unchecked = 'не проверена загрузка обмена'
        problems = 'проблемы подготовки'
        no_dumps = 'нет выгрузок расширений'
        r1_errors = 'ошибки правил обмена R1'
        slow_operations = 'замедление операций'
        insufficient_history = 'мало истории замеров'
        no_baseline = 'нет эталона проверки'
        timeout = 'таймаут'
        designer_busy = 'конфигуратор занят'
        empty_log_101 = 'код 101 без журнала'
        exec_failed = 'ошибка запуска проверки'
        not_applied = 'расширения не применились'
        extensions_unverified = 'не проверен состав расширений'
        login_failed = 'ошибка входа'
        no_users = 'не заданы пользователи'
        missing_client = 'нет тонкого клиента'
        missing_epf = 'нет обработки'
        warning = 'предупреждение'
        hash_mismatch = 'не совпал SHA-256'
        build_failed = 'ошибка сборки'
        register_failed = 'ошибка записи в справочник'
        ref_mismatch = 'неверная ссылка справочника'
        probe_failed = 'ошибка проверки форм или подключения'
        load_failed = 'ошибка загрузки'
        update_failed = 'ошибка обновления конфигурации БД'
        conflict = 'обнаружены ручные правки'
        dump_failed = 'ошибка выгрузки'
    }
    $code = [string]$fields['code']
    $summary = $codeLabels[$code]
    if (-not $summary) { $summary = $code }
    $countsMap = ConvertTo-OperationFieldMap $fields['counts']
    if ($null -ne $countsMap) {
        $pairs = New-Object System.Collections.Generic.List[string]
        $keys = if ($countsMap -is [Collections.IDictionary]) { @($countsMap.Keys) } else { @($countsMap.PSObject.Properties | ForEach-Object { $_.Name }) }
        foreach ($key in $keys) {
            if ($pairs.Count -ge 6) { break }
            $val = $countsMap[$key]
            if ($null -ne $val -and [long]$val -ne 0) { $pairs.Add(('{0}={1}' -f $key, $val)) }
        }
        if ($pairs.Count -gt 0) { $summary += (' (' + ($pairs -join ', ') + ')') }
    }
    return $summary
}

function ConvertTo-OperationStepIssues {
    param($Value, $Secrets)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($entry in @($Value)) {
        $fields = ConvertTo-OperationFieldMap $entry
        if ($null -eq $fields) { continue }
        if ($fields['status'] -isnot [string] -or $fields['status'] -cnotin @('WARN','FAIL')) { continue }
        if ($null -eq $fields['seq'] -or [string]$fields['seq'] -cnotmatch '^[0-9]{1,15}$') { continue }
        if ($fields['time'] -isnot [string] -or -not $fields['time']) { continue }
        $safeTitle = (Get-OperationPublicFields @{ title = $fields['title'] } $Secrets 'step')['title']
        if (-not $safeTitle) { continue }
        $issue = [ordered]@{ seq = [long]$fields['seq']; time = $fields['time']; status = $fields['status']; title = $safeTitle }
        if ($null -ne $fields['step'] -and [string]$fields['step'] -cmatch '^[0-9]{1,9}$') { $issue.step = [long]$fields['step'] }
        if ($null -ne $fields['seconds'] -and [string]$fields['seconds'] -cmatch '^[0-9]{1,15}$') { $issue.seconds = [long]$fields['seconds'] }
        if ($null -ne $fields['diagnostic']) {
            $diag = ConvertTo-OperationStepDiagnostic $fields['diagnostic'] $Secrets
            if ($null -ne $diag) { $issue.diagnostic = $diag }
        }
        if ($null -ne $fields['unitTests']) {
            $ut = ConvertTo-OperationUnitTests $fields['unitTests'] $Secrets
            if ($null -ne $ut) { $issue.unitTests = $ut }
        }
        $list.Add($issue)
    }
    if ($list.Count -gt 50) { return , @($list.ToArray() | Select-Object -Last 50) }
    return , $list.ToArray()
}
# ** Хлебников С.Ю. 20261209 конец

function Get-OperationPublicFields {
    # Тексты интерфейса передаются как безопасные метки в точке выбора. Свободные
    # ответы, диагностические сообщения, имена пользователей, баз и серверов не копируем.
    param([hashtable]$Fields, $Secrets, [string]$Event)
    if ($Event -ceq 'warn' -and $Fields['stage'] -ceq 'DeployEstimateOverrun') {
        # В этом событии передаётся только время. Имена объектов и результат операции сюда не входят.
        $Fields = @{stage='DeployEstimateOverrun'; level='WARN'; pipeline=$Fields['pipeline']}
    }
    $safe = @{}
    foreach ($key in $Fields.Keys) {
        $value = $Fields[$key]
        switch -Regex ($key) {
            '^diagnostic$' {
                $stepDiag = ConvertTo-OperationStepDiagnostic $value $Secrets
                if ($null -ne $stepDiag) { $safe.diagnostic = $stepDiag }
            }
            '^unitTests$' {
                $diagnostic = ConvertTo-OperationUnitTests $value $Secrets
                if ($null -ne $diagnostic) { $safe.unitTests = $diagnostic }
            }
            '^pipeline$' {
                $plan = ConvertTo-OperationPipeline $value $Secrets
                if ($null -ne $plan) { $safe.pipeline = $plan }
            }
            '^(step|total|done|unitsTotal|seconds|elapsedSeconds|stepEtaSeconds|etaSeconds|etaUnknown|exitCode)$' {
                if ($null -ne $value -and "$value" -match '^-?\d{1,15}$') { $safe[$key] = [long]$value }
            }
            '^run$' { if ("$value" -match '^\d{8}-\d{6}$') { $safe.run = [string]$value } }
            '^parentOperationId$' { if ("$value" -cmatch '^\d{8}-\d{6}-[a-f0-9]{32}$') { $safe[$key] = $value } }
            '^waitId$' { if ("$value" -match '^[a-fA-F0-9]{32}$') { $safe[$key] = $value } }
            '^answer$' { if ($value -in @('answered','cancelled','automatic','closed','interrupted','selected','provided')) { $safe.answer = [string]$value } }
            '^selected$' {
                $safe.selected = @($value | Where-Object { "$_" -match '^\d{1,8}$' } | ForEach-Object { [int]$_ })
            }
            '^(artifacts|pendingArtifacts)$' {
                $safe[$key] = @($value | Where-Object { $_ -cmatch '^(runs/\d{8}-\d{6}/(?:README\.md|verdict\.json|report\.txt)|live/\d{8}-\d{6}\.txt|operations/\d{8}-\d{6}-[a-f0-9]{32}/(?:status\.(?:json|md)|\d{5,}-result\.json))$' })
            }
            '^(stage|status|questionKind|level|outcome|category)$' {
                if ("$value" -match '^[a-z][a-z0-9_-]{0,48}$') { $safe[$key] = [string]$value }
            }
            '^(title|message|question|options|steps)$' {
                $items = @(foreach ($item in @($value)) {
                    $label = ([string]$item).Trim()
                    if ($label.Length -gt 300 -or $label -match '(?i)([\r\n\x00-\x1f]|[:/\\]\/|[a-z]:[\\/]|\\\\|[\w.+-]+@[\w.-]+|\b(?:Srvr|Ref|File|Pwd|Password|Usr|Token|Authorization|UC|UnlockCode)\s*[:=]|(?:^|\s)/(?:S|F|N|P|UC)["\s]|\b(?:github_pat_|gh[pousr]_)\w+)') {
                        '[скрыто]'
                    } else {
                        foreach ($secret in $Secrets) {
                            if ($secret.Value -and $label.Contains([string]$secret.Value)) { $label = '[скрыто]'; break }
                        }
                        $label
                    }
                })
                if ($key -in @('steps','options')) { $safe[$key] = $items } elseif ($items.Count) { $safe[$key] = $items[0] }
            }
        }
    }
    return $safe
}

function Write-OperationEvent {
    param($Operation, [string]$Event, [hashtable]$Fields = @{})
    if ($null -eq $Operation) { return }
    try {
        $Event = $Event.ToLowerInvariant()
        if ($Event -notin @('start','step','result','finish','log','warn','fail','crash')) { return }
        $id = [IO.Path]::GetFileName($Operation.Dir)
        $data = [ordered]@{ schemaVersion = 1; operationId = $id; seq = $Operation.Next; operation = $Operation.Name; event = $Event; time = [DateTimeOffset]::UtcNow.ToString('o') }
        $secrets = @()
        if ($Operation.PSObject.Properties['Secrets']) { $secrets = $Operation.Secrets }
        $safe = Get-OperationPublicFields $Fields $secrets $Event
        foreach ($key in $safe.Keys) { $data[$key] = $safe[$key] }
        if ($Event -in @('warn','fail','crash')) { $data.level = $Event.ToUpperInvariant() }
        $leaf = '{0:D5}-{1}.json' -f $Operation.Next, $Event
        $source = Join-Path $Operation.Dir ([guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::WriteAllText($source, (ConvertTo-Json $data -Depth 8 -Compress), [Text.UTF8Encoding]::new($false))
            [IO.File]::Move($source, (Join-Path $Operation.Dir $leaf))
            $Operation.Next++
        } finally { if ([IO.File]::Exists($source)) { [IO.File]::Delete($source) } }
    } catch { Write-Warning ("Не удалось записать событие {0} в {1}. Проверьте право записи и свободное место в этой папке." -f $Event, $Operation.Dir) }
}

function Start-GateOperation {
    param([hashtable]$Settings, [string]$ConfigPath, [string]$Name, [string]$ParentOperationId = '', [switch]$LocalOnly)
    if (-not (Test-OperationEnabled $Settings)) { return }
    try {
        if ($Name -notmatch '^[a-z][a-z0-9_-]{0,64}$') { $Name = 'gate' }
        if (-not (Get-Command Get-PublishSecrets -CommandType Function -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'operation-report.ps1') }
        $id = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N')
        $dir = Join-Path (Get-OperationRoot $Settings) $id
        $null = [IO.Directory]::CreateDirectory($dir)
        $names = @(foreach ($setting in 'Extensions','CheckOnly','DeployExtensions') {
            foreach ($value in @($Settings[$setting])) { if ($value -is [string] -and $value) { $value } }
        })
        $op = [pscustomobject]@{ Dir = $dir; Name = $Name; Next = 0; LastTitle = ''; FinalStatus = ''; Secrets = (Get-PublishSecrets $Settings ''); TelemetryExtensionNames=$names }
        [IO.File]::WriteAllText((Join-Path $dir 'route.txt'), (Get-OperationRoute $Settings))
        [IO.File]::WriteAllText((Join-Path $dir 'pid.txt'), ('{0}|{1:o}' -f $PID, (Get-Process -Id $PID).StartTime))
        Write-OperationEvent $op 'start' @{parentOperationId=$ParentOperationId}
        if (-not $LocalOnly) { Start-OperationSender $Settings $ConfigPath }
        return $op
    } catch { Write-Warning ("Не удалось открыть локальный журнал операции {0}. Проверьте путь DeployDir в {1} и права на создание папок." -f $Name, $ConfigPath) }
}

# ** Хлебников С.Ю. 20261124 Для старого выпуска тоже читаем результат действий из его собственного каталога.
function Get-OperationActionDetail {
    param($Record, [string]$Directory)
    $detail = [ordered]@{ run = [IO.Path]::GetFileName($Directory); outcome = $Record.outcome; report = 'missing' }
    $result = Join-Path $Directory 'actions\result.txt'
    if ([IO.File]::Exists($result)) {
        $detail.report = 'present'
        $rows = foreach ($line in [IO.File]::ReadLines($result, [Text.Encoding]::UTF8)) {
            if ($line -cmatch '^action=([\p{L}0-9_-]{1,150})\|(done|already|notrun|failed)(?:\|(.*))?$') {
                $id = $Matches[1]; $state = $Matches[2]
                if ($Record.actions.ids -ccontains $id) {
                    [ordered]@{ status = $state }
                }
            }
        }
        $detail.actions = @($rows | Where-Object { $_ })
    }
    return $detail
}
# ** Хлебников С.Ю. 20261124 конец

function Get-OperationHistory {
    # Формируется и для выпуска, который прошёл на предыдущей версии гейта.
    param([string]$Spool,[string]$Route,[bool]$LegacyRoute)
    $root = Split-Path -Parent $Spool
    foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory | Where-Object Name -match '^\d{8}-\d{6}$')) {
        $routing = Join-Path $dir.FullName 'operation-route.txt'
        if ([IO.File]::Exists($routing)) { if ([IO.File]::ReadAllText($routing) -cne $Route) { continue } }
        elseif (-not $LegacyRoute) { continue }
        $source = Join-Path $dir.FullName 'deploy.json'
        $out = Join-Path $Spool ('history-' + $dir.Name)
        $file = Join-Path $out '00000-release.json'
        # ** Хлебников С.Ю. 20261124 Подробности действий досылаются отдельно от неизменяемого итога выпуска.
        $haveRelease = [IO.File]::Exists($file) -or [IO.File]::Exists($file + '.sent')
        $detailFile = Join-Path $out '00001-result.json'
        $needDetail = [IO.Directory]::Exists((Join-Path $dir.FullName 'actions')) -and
            -not ([IO.File]::Exists($detailFile) -or [IO.File]::Exists($detailFile + '.sent'))
        if ($haveRelease -and -not $needDetail) { continue }
        # ** Хлебников С.Ю. 20261124 конец
        try {
            if (-not [IO.File]::Exists($source)) {
                if ($haveRelease) { continue } # ** Хлебников С.Ю. 20261124
                $logPath = Join-Path $dir.FullName 'run.log'
                if (-not [IO.File]::Exists($logPath)) { continue }
                $tail = @(Get-Content -LiteralPath $logPath -Encoding UTF8 -Tail 12 | Where-Object { $_ -match '^\d\d:\d\d:\d\d ИТОГ: подготов' })
                if (-not $tail.Count) { continue }
                $status = if ($tail[-1] -match 'ИТОГ: подготовлено\.') { 'prepared' } else { 'failed' }
                $content = [ordered]@{operation='Prepare';event='release';run=$dir.Name;outcome=$status}
            } else {
                $record = (Read-TextFile $source) | ConvertFrom-Json
                if ($record.outcome -notin @('updated','failed','rolledBack','rollbackFailed','actionsFailed')) { continue }
                # ** Хлебников С.Ю. 20261124 В т.ч. для выпуска, уже отправленного прежней версией.
                if ($needDetail -and $record.PSObject.Properties['actions'] -and $record.actions -and $record.actions.PSObject.Properties['ids']) {
                    $null = [IO.Directory]::CreateDirectory($out)
                    Set-OperationRouteFile (Join-Path $out 'route.txt') $Route
                    $detail = Get-OperationActionDetail $record $dir.FullName
                    $detail.operation = 'deploy'
                    $detail.event = 'result'
                    Save-GateReportJson $detailFile $detail
                }
                if ($haveRelease) { continue }
                # ** Хлебников С.Ю. 20261124 конец
                $content = [ordered]@{ operation='deploy'; event='release'; run=$dir.Name; outcome=$record.outcome; mode=$record.mode; time=$record.time }
                if ($record.PSObject.Properties['gate'] -and $record.gate) {
                    $content.gate = $record.gate | Select-Object run,verdict
                }
                foreach ($key in 'preparedRun','rollbackOf','riskAccepted') {
                    if ($record.PSObject.Properties[$key]) { $content[$key] = $record.$key }
                }
                if ($record.PSObject.Properties['light']) { $content.checks = @($record.light | Select-Object status) }
                foreach ($key in 'extensions','processings') {
                    if ($record.PSObject.Properties[$key]) { $content[$key] = @($record.$key | Select-Object oldVersion,newVersion,status) }
                }
            }
            $null = [IO.Directory]::CreateDirectory($out)
            Set-OperationRouteFile (Join-Path $out 'route.txt') $Route
            $temporary = Join-Path $out ([guid]::NewGuid().ToString('N') + '.tmp')
            [IO.File]::WriteAllText($temporary, (ConvertTo-Json $content -Depth 5), [Text.UTF8Encoding]::new($false))
            [IO.File]::Move($temporary, $file)
        } catch { continue }
    }
}

function Get-OperationSnapshot {
    param($Directory, $Secrets = @())
    $checkpoint = Join-Path $Directory.FullName 'status.checkpoint'
    if ([IO.File]::Exists($checkpoint)) {
        try {
            $saved = [IO.File]::ReadAllText($checkpoint) | ConvertFrom-Json -ErrorAction Stop
            # ConvertFrom-Json может разобрать структуру даже с испорченной строкой времени.
            # Все три значения нужны при следующем heartbeat, завершении и выборе live-зеркала.
            foreach ($field in 'startedAt','heartbeatAt','lastEventAt') {
                if (-not $saved.$field) { throw 'Отсутствует время в снимке.' }
                $null = [DateTimeOffset]$saved.$field
            }
            if ($saved.operationId -eq $Directory.Name -and [long]$saved.lastSeq -ge 0) {
                $state = @{}
                foreach ($p in $saved.PSObject.Properties) { $state[$p.Name] = $p.Value }
                if ($state.ContainsKey('unitTests')) {
                    $state.unitTests = ConvertTo-OperationUnitTests $state.unitTests $Secrets
                    if ($null -eq $state.unitTests) { $state.Remove('unitTests') }
                }
                if ($state.ContainsKey('stepIssues')) {
                    $state.stepIssues = ConvertTo-OperationStepIssues $state.stepIssues $Secrets
                    if (@($state.stepIssues).Count -eq 0) { $state.Remove('stepIssues') }
                }
                if ($state.ContainsKey('pipeline')) {
                    $state.pipeline = ConvertTo-OperationPipeline $state.pipeline $Secrets
                    if ($null -eq $state.pipeline) { throw 'Повреждён план выпуска в снимке.' }
                }
                return $state
            }
        } catch { } # Курсор восстанавливается из неизменяемых .sent.
    }
    return @{ schemaVersion=1; operationId=$Directory.Name; lastSeq=-1; operation='gate'; status='running'
        startedAt=$Directory.CreationTimeUtc.ToString('o'); heartbeatAt=$null; elapsedSeconds=0; tail=@(); wait=$null }
}

function Update-OperationSnapshot {
    param([hashtable]$State, $Record)
    if ($Record.seq -le $State.lastSeq) { return }
    $State.lastSeq = $Record.seq
    $State.operation = $Record.operation
    $State.lastEvent = $Record.event
    $State.lastEventAt = $Record.time
    if ($Record.Contains('pipeline')) { $State.pipeline = $Record.pipeline }
    # ** Хлебников С.Ю. 20261204 Не терять диагноз при переходе к карте покрытия и ожиданию решения.
    if ($Record.Contains('unitTests')) { $State.unitTests = $Record.unitTests }
    if ($Record.event -eq 'start') { $State.startedAt = $Record.time }
    if ($Record['status'] -eq 'planned') {
        foreach ($key in 'step','total','done','unitsTotal','title','stepEtaSeconds','etaSeconds','etaUnknown') { $State.Remove($key) }
    }
    if (($Record.Contains('title') -and $Record.title -ne $State['title']) -or ($Record.Contains('step') -and $Record.step -ne $State['step'])) {
        foreach ($key in 'step','done','unitsTotal','stepEtaSeconds','etaSeconds','etaUnknown') { $State.Remove($key) }
    }
    foreach ($key in 'parentOperationId','run','title','step','total','steps','done','unitsTotal','artifacts','pendingArtifacts') {
        if ($Record.Contains($key)) { $State[$key] = $Record[$key] }
    }
    # У очередного замера на том же шаге оценка может исчезнуть, например при
    # превышении обычного времени. Служебные события между замерами её не меняют.
    $sample = $Record.event -eq 'step' -and $Record['status'] -in @('running','OK','WARN','FAIL','SKIP')
    foreach ($key in 'stepEtaSeconds','etaSeconds','etaUnknown') {
        if ($Record.event -ne 'finish' -and $Record.Contains($key)) { $State[$key] = $Record[$key] }
        elseif ($sample -or $Record.event -eq 'finish') { $State.Remove($key) }
    }
    if ($Record['status'] -eq 'waitingForOperator') {
        $State.status = 'waitingForOperator'
        $State.wait = @{waitId=$Record['waitId']; questionKind=$Record['questionKind']; question=$Record['question']; options=$Record['options']; since=$Record.time}
    } elseif ($Record['status'] -eq 'resumed') {
        $State.status = 'running'
        $labels = @()
        if ($State.wait -and $State.wait.waitId -eq $Record['waitId'] -and $State.wait.options) {
            $labels = @(foreach ($index in $Record['selected']) { if ($index -lt $State.wait.options.Count) { $State.wait.options[$index] } })
        }
        $State.lastClosedWait = @{ waitId=$Record['waitId']; answer=$Record['answer']; selected=$Record['selected']; labels=$labels; time=$Record.time }
        $State.wait = $null
    }
    if ($Record.event -in @('crash','finish') -and $State['pipeline']) {
        # При гибели процесса сам исполнитель не успевает записать заключительный замер.
        # Сохраняем подтверждённые статусы и время последнего события.
        $plan = $State.pipeline
        foreach ($node in $plan.nodes) {
            if ($node.status -in @('pending','active')) { $node.status = 'notrun' }
        }
        $plan.phase = 'finished'
        $plan.waitKind = ''
        $plan.etaSeconds = 0
        $plan.etaUnknown = 0
        $plan.confidence = 'unknown'
    }
    if ($Record.event -eq 'crash' -and $State.wait) {
        $State.lastClosedWait = @{ waitId=$State.wait.waitId; answer='interrupted'; labels=@(); time=$Record.time }
        $State.wait = $null
    }
    if ($Record.event -eq 'finish') {
        if ($State.wait) { $State.lastClosedWait = @{ waitId=$State.wait.waitId; answer='closed'; labels=@(); time=$Record.time } }
        $State.outcome = $Record['status']
        $State.status = switch ($Record['status']) {
            { $_ -in @('warning','crashed','failed','cancelled','interrupted') } { $_; break }
            { $_ -in @('blocked','partial','pending','difference') } { 'warning'; break }
            'updated' {
                # update.ps1 возвращает 10, чтобы ci.exe перезапустил обновлённый гейт.
                if (-not $Record['exitCode'] -or ($Record.operation -eq 'update-gate' -and $Record['exitCode'] -eq 10)) { 'completed' }
                else { 'failed' }
                break
            }
            default { if ($Record['exitCode']) { 'failed' } else { 'completed' } }
        }
        $State.wait = $null
        if ($Record.Contains('exitCode')) { $State.exitCode = $Record.exitCode }
    }
    $details = @($Record['status'], $Record['title'], $Record['message'], $Record['question'], $Record['answer'] | Where-Object { $_ })
    # ** Хлебников С.Ю. 20261209 Сохраняем замечания и ошибки шагов, а также сжимаем повторные running-тики.
    if ($Record.event -eq 'step' -and $Record['status'] -ceq 'running' -and $Record['title'] -and $Record.Contains('done') -and $Record.Contains('unitsTotal') -and [long]$Record['unitsTotal'] -gt 0) {
        $details += ('({0}/{1})' -f $Record['done'], $Record['unitsTotal'])
    }
    if ($Record.Contains('diagnostic') -and ($Record.event -in @('warn','fail') -or $Record['status'] -in @('WARN','FAIL'))) {
        $diagSummary = Format-OperationStepDiagnosticSummary $Record.diagnostic
        if ($diagSummary) { $details += ('— ' + $diagSummary) }
    }
    $isStepIssue = ($Record.event -eq 'step' -and $Record['status'] -in @('WARN','FAIL') -and $Record['title']) -or
        ($Record.event -in @('warn','fail') -and $Record['title'] -and $Record['stage'] -cne 'DeployEstimateOverrun')
    if ($isStepIssue) {
        $issueStatus = if ($Record.event -eq 'fail' -or $Record['status'] -ceq 'FAIL') { 'FAIL' } else { 'WARN' }
        $issueTitle = [string]$Record['title']
        $issueStep = if ($Record.Contains('step')) { $Record['step'] } else { $null }
        $issueList = New-Object System.Collections.Generic.List[object]
        if ($State.ContainsKey('stepIssues') -and $null -ne $State['stepIssues']) {
            foreach ($existingIssue in @($State['stepIssues'])) { $issueList.Add($existingIssue) }
        }
        $mergedIssue = $false
        if ($issueList.Count -gt 0) {
            $lastIssue = $issueList[$issueList.Count - 1]
            $lastMap = ConvertTo-OperationFieldMap $lastIssue
            $lastStep = if ($null -ne $lastMap -and $lastMap.Contains('step')) { $lastMap['step'] } else { $null }
            if ($null -ne $lastMap -and [string]$lastMap['title'] -ceq $issueTitle -and [string]$lastMap['status'] -ceq $issueStatus -and
                [string]$lastStep -ceq [string]$issueStep -and ([long]$Record.seq - [long]$lastMap['seq']) -le 2) {
                if ($Record.Contains('diagnostic') -and -not $lastMap.Contains('diagnostic')) {
                    if ($lastIssue -is [Collections.IDictionary]) { $lastIssue['diagnostic'] = $Record['diagnostic'] }
                    else { $lastIssue | Add-Member -NotePropertyName 'diagnostic' -NotePropertyValue $Record['diagnostic'] -Force }
                }
                if ($Record.Contains('unitTests') -and -not $lastMap.Contains('unitTests')) {
                    if ($lastIssue -is [Collections.IDictionary]) { $lastIssue['unitTests'] = $Record['unitTests'] }
                    else { $lastIssue | Add-Member -NotePropertyName 'unitTests' -NotePropertyValue $Record['unitTests'] -Force }
                }
                $mergedIssue = $true
            }
        }
        if (-not $mergedIssue) {
            $newIssue = [ordered]@{ seq = [long]$Record.seq; time = $Record.time; status = $issueStatus; title = $issueTitle }
            if ($null -ne $issueStep) { $newIssue.step = [long]$issueStep }
            if ($Record.Contains('seconds')) { $newIssue.seconds = [long]$Record['seconds'] }
            if ($Record.Contains('diagnostic')) { $newIssue.diagnostic = $Record['diagnostic'] }
            if ($Record.Contains('unitTests')) { $newIssue.unitTests = $Record['unitTests'] }
            $issueList.Add($newIssue)
        }
        if ($issueList.Count -gt 50) { $State.stepIssues = @($issueList.ToArray() | Select-Object -Last 50) }
        else { $State.stepIssues = @($issueList.ToArray()) }
    }
    if ($Record.event -ceq 'warn' -and $Record['stage'] -ceq 'DeployEstimateOverrun') {
        $details += 'Время этапа значительно превысило оценку по истории.'
    }
    # Частые замеры плана отражены в таблице. В хвосте оставляем сообщения и результаты.
    if ($Record.event -eq 'step' -and $Record.Contains('pipeline') -and -not $details.Count) { return }
    $label = (@($Record.time, $Record.event) + $details) -join '  '
    if ($Record.event -eq 'step' -and $Record['status'] -ceq 'running' -and $Record['title'] -and @($State.tail).Count -gt 0) {
        $tailList = @($State.tail)
        $runningPattern = '^\S+\s+step\s+running\s+' + [regex]::Escape([string]$Record['title']) + '(?:\s+\(\d+/\d+\))?$'
        if ($tailList[$tailList.Count - 1] -cmatch $runningPattern) {
            $tailList[$tailList.Count - 1] = $label
            $State.tail = $tailList
            return
        }
    }
    # ** Хлебников С.Ю. 20261209 конец
    $State.tail = @( (@($State.tail) + $label) | Select-Object -Last 20 )
}

function Format-OperationPipeline {
    param($Plan, [bool]$Terminal)
    $phases = @{discovery='уточнение состава'; execution='выполнение'; finished='завершён'}
    $statuses = @{pending='в очереди'; active='выполняется'; done='выполнен'; failed='ошибка'; skipped='пропущен'; notrun='не выполнялся'}
    $levels = @{unknown='не определена'; low='низкая'; medium='средняя'; high='высокая'}
    ''
    "План выпуска — $($phases[$Plan.phase]). Пройдено $($Plan.done) из $($Plan.total)."
    if (-not $Terminal -and $Plan.phase -ne 'finished') {
        if ($Plan.phase -eq 'discovery') { 'До выбора состава оцениваются только показанные подготовительные этапы.' }
        if ($Plan.waitKind -eq 'operator') { 'Ожидается ответ оператора.' }
        if ($Plan.waitKind -eq 'sessions') { 'Ожидается завершение сеансов.' }
        if ($Plan.etaUnknown -gt 0) {
            if ($Plan.etaSeconds -gt 0) { "Осталось $($Plan.etaSeconds) с по известным этапам. Этапов без оценки — $($Plan.etaUnknown)." }
            else { "Время до завершения пока неизвестно. Этапов без оценки — $($Plan.etaUnknown)." }
        } else { "Осталось работы по оценке — $($Plan.etaSeconds) с." }
        "Достоверность оценки — $($levels[$Plan.confidence])."
    }
    "Время плана — $($Plan.elapsedSeconds) с. Ожидание оператора — $($Plan.operatorWaitSeconds) с, сеансов — $($Plan.sessionWaitSeconds) с."
    if ($Plan.Contains('workSeconds')) { "Время работы — $($Plan.workSeconds) с." }
    if ($Plan.Contains('downtimeSeconds')) { "Простой базы — $($Plan.downtimeSeconds) с. Он может совпадать с работой и ожиданием." }
    if ($Plan['downtimeActive']) {
        if ($Terminal -or $Plan.phase -eq 'finished') { 'На последнем замере простой продолжался.' }
        else { 'Простой продолжается.' }
    }
    ''
    $position = 0
    foreach ($node in $Plan.nodes) {
        $position++
        $timing = "$($node.elapsedSeconds) с"
        if ($node.Contains('expectedSeconds')) { $timing += " при оценке $($node.expectedSeconds) с" }
        if ($node['overdue']) { $timing += ', значительно дольше оценки по истории' }
        "$position. $($node.title) — $($statuses[$node.status]), $timing"
    }
}

function Format-OperationSnapshot {
    param([hashtable]$State)
    $lines = @(
        "# $($State.operation)"
        "Операция: $($State.operationId)"
        "Состояние: $($State.status)"
        "Начало: $($State.startedAt)"
        "Последняя проверка процесса: $($State.heartbeatAt) (прошло $($State.elapsedSeconds) с)"
        if ($State.Contains('step') -and $null -ne $State['step'] -and '' -ne [string]$State['step']) {
            if ($State.Contains('total') -and $null -ne $State['total'] -and '' -ne [string]$State['total']) { "Шаг $($State['step'])/$($State['total']): $($State['title'])" }
            else { "Шаг $($State['step']): $($State['title'])" }
        }
        elseif ($State['title']) { "Этап: $($State['title'])" }
        if ($State.Contains('done')) { "Внутри шага: $($State.done)/$($State['unitsTotal'])" }
        if ($State.Contains('etaSeconds') -and -not $State['pipeline']) { "Оценка до конца операции: $($State.etaSeconds) с (этапов без оценки: $($State['etaUnknown']))" }
        if ($State.Contains('stepEtaSeconds')) { "Оценка до конца шага: $($State.stepEtaSeconds) с" }
        if ($State.wait) {
            "Вопрос: $($State.wait.question)"
            $index = 0
            foreach ($option in @($State.wait.options)) { "$index. $option"; $index++ }
        }
        if ($State['lastClosedWait']) {
            $selection = ''
            $chosen = $State.lastClosedWait.labels
            if ($chosen) { $selection = ' — ' + ($chosen -join ', ') }
            "Последний ответ: $($State.lastClosedWait.answer)$selection"
        }
        if ($State.Contains('outcome')) { "Итог: $($State.outcome)" }
        if ($State.ContainsKey('stepIssues') -and @($State['stepIssues']).Count -gt 0) {
            $issues = @($State['stepIssues'])
            ''
            "Замечания и ошибки шагов ($($issues.Count)):"
            foreach ($issue in $issues) {
                $imap = ConvertTo-OperationFieldMap $issue
                if ($null -eq $imap) { continue }
                $stepPrefix = if ($imap.Contains('step') -and $null -ne $imap['step']) { "Шаг $($imap['step']): " } else { '' }
                $secSuffix = if ($imap.Contains('seconds') -and $null -ne $imap['seconds']) { " ($($imap['seconds']) с)" } else { '' }
                $line = "- [$($imap['status'])] $stepPrefix$($imap['title'])$secSuffix"
                $summaryText = ''
                if ($imap.Contains('diagnostic')) { $summaryText = Format-OperationStepDiagnosticSummary $imap['diagnostic'] }
                elseif ($imap.Contains('unitTests')) {
                    $utMap = ConvertTo-OperationFieldMap $imap['unitTests']
                    if ($null -ne $utMap -and $utMap['code']) { $summaryText = [string]$utMap['code'] }
                }
                if ($summaryText) { $line += " — $summaryText" }
                $line
                if ($imap.Contains('diagnostic')) {
                    $dMap = ConvertTo-OperationFieldMap $imap['diagnostic']
                    if ($null -ne $dMap -and $null -ne $dMap['items']) {
                        foreach ($item in @($dMap['items'])) { if ($item) { "  Ключ: $item" } }
                    }
                }
                elseif ($imap.Contains('unitTests')) {
                    $utMap = ConvertTo-OperationFieldMap $imap['unitTests']
                    if ($null -ne $utMap -and $null -ne $utMap['testIds']) {
                        foreach ($id in @($utMap['testIds'])) { if ($id) { "  Тест: $id" } }
                    }
                }
            }
        }
        if ($State['unitTests']) {
            $ut = $State.unitTests
            "Модульные тесты: $($ut.code)"
            foreach ($field in 'expected','reported','passed','failed','assertionFailed','runtimeErrors','skipped','missing','newFailed','knownFailed','gone','changed','disabled','catalogProblems','exitCode') {
                if ($ut.Contains($field)) { "  ${field}: $($ut[$field])" }
            }
            foreach ($id in @($ut['testIds'])) { if ($id) { "  Тест: $id" } }
        }
        foreach ($artifact in @($State['pendingArtifacts'])) { if ($artifact) { "Ожидается публикация: $artifact" } }
        foreach ($artifact in @($State['artifacts'])) { if ($artifact) { "Артефакт: [$artifact](../../$artifact)" } }
        if ($State['pipeline']) { Format-OperationPipeline $State.pipeline ($State.lastEvent -eq 'finish') }
        ''
        $State.tail
    )
    return ($lines -join "  `n") + "`n"
}

function Get-OperationWireRecord {
    # Старые очереди читаются после обновления. В них встречаются свободные title,
    # summary, reason, имена баз, пользователь и реквизиты соединения.
    param($File, $Directory, $Secrets)
    $json = [IO.File]::ReadAllText($File.FullName)
    $fields = @{}
    try {
        $row = $json | ConvertFrom-Json -ErrorAction Stop
        foreach ($p in $row.PSObject.Properties) { $fields[$p.Name] = $p.Value }
    } catch {
        # Повреждённая старая запись не должна останавливать остальные операции.
        $fields = @{ status='unreadable' }
    }
    $name = [string]$fields['operation']
    if ($name -notmatch '^[a-z][a-z0-9_-]{0,64}$') { $name = 'gate' }
    $time = $File.LastWriteTimeUtc
    if ($fields['time']) {
        try { $time = ([DateTimeOffset]$fields.time).UtcDateTime } catch {}
    }
    $prefix, $kind = ($File.Name -replace '\.json(?:\.sent)?$','') -split '-',2
    $record = [ordered]@{schemaVersion=1; operationId=$Directory.Name; seq=[long]$prefix; operation=$name; event=$kind; time=$time.ToString('o')}
    if (-not $fields['schemaVersion']) {
        foreach ($key in 'title','question','options','message','steps','pipeline','diagnostic','unitTests') { $fields.Remove($key) }
    }
    $safe = Get-OperationPublicFields $fields $Secrets $kind
    foreach ($key in $safe.Keys) { $record[$key] = $safe[$key] }
    if ($Directory.Name.StartsWith('history-')) {
        # В выпусках прежних версий поля были шире: восстанавливаем только типизированные результаты.
        foreach ($key in 'mode','riskAccepted','preparedRun','rollbackOf') {
            if ($fields.ContainsKey($key) -and "$($fields[$key])" -match '^[a-z0-9_-]{1,48}$') { $record[$key] = $fields[$key] }
        }
        if ($fields['gate']) {
            $gate = @{}
            foreach ($p in $fields.gate.PSObject.Properties) {
                if ($p.Name -eq 'run' -and $p.Value -match '^\d{8}-\d{6}$') { $gate.run = $p.Value }
                if ($p.Name -eq 'verdict' -and $p.Value -in @('RED','YELLOW','GREEN','WARN','FAIL','OK')) { $gate.verdict = $p.Value }
            }
            $record.gate = $gate
        }
        foreach ($key in 'extensions','processings','actions','checks') {
            if ($fields.ContainsKey($key)) {
                $record[$key] = @(foreach ($item in $fields[$key]) {
                    $part = @{}
                    foreach ($p in $item.PSObject.Properties) {
                        if ($p.Name -in @('oldVersion','newVersion') -and $p.Value -match '^\d[0-9.]{0,47}$') { $part[$p.Name] = $p.Value }
                        if ($p.Name -eq 'status' -and $p.Value -match '^[a-z][a-z_-]{0,31}$') { $part.status = $p.Value }
                    }
                    $part
                })
            }
        }
        if ($fields['report'] -in @('present','missing')) { $record.report = $fields.report }
    }
    return $record
}

function New-OperationChange {
    param([string]$Path, [string]$Text)
    return [pscustomobject]@{Path=$Path; Bytes=[Text.UTF8Encoding]::new($false).GetBytes($Text)}
}

function Get-OperationMirrorTime {
    param([string]$Spool, [string]$Run, [string]$Route, [bool]$LegacyRoute, $Secrets, [ref]$CheckHead)
    $path = Join-Path $Spool ('mirror-' + $Run + '.txt')
    if (-not [IO.File]::Exists($path)) { return [DateTimeOffset]::MinValue }
    $stamp = [IO.File]::ReadAllText($path)
    $time = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParseExact($stamp,'o',[Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None,[ref]$time)) { return $time }
    # После обрыва более поздний run-resume может быть уже закрыт. Учитываем и
    # завершённые каталоги, чтобы старый прогон не затёр его опубликованный live.
    $latest = $null
    foreach ($dir in @(Get-ChildItem -LiteralPath $Spool -Directory | Where-Object Name -match '^\d{8}-\d{6}-[0-9a-f]{32}$')) {
        $routing = Join-Path $dir.FullName 'route.txt'
        if ([IO.File]::Exists($routing)) { if ([IO.File]::ReadAllText($routing) -cne $Route) { continue } }
        elseif (-not $LegacyRoute) { continue }
        $start = Join-Path $dir.FullName '00000-start.json.sent'
        if (-not [IO.File]::Exists($start)) { continue }
        $initial = Get-OperationWireRecord (Get-Item -LiteralPath $start) $dir $Secrets
        if ($initial.operation -notin @('run','run-resume')) { continue }
        $started = [DateTimeOffset]$initial.time
        if ($latest -and $started -le $latest) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $dir.FullName -File -Filter '*.json.sent' | Where-Object Name -match '^\d{5,}-[a-z]+\.json\.sent$')) {
            $record = Get-OperationWireRecord $file $dir $Secrets
            if ($record['run'] -eq $Run) { $latest = $started; break }
        }
    }
    if ($null -eq $latest) {
        # Локальный архив может быть очищен. Прежде чем записать первое зеркало,
        # отправитель сверит фактического владельца в голове ветки.
        $CheckHead.Value = $true
        return [DateTimeOffset]::MinValue
    }
    return $latest
}

function Read-OperationQueue {
    # Один обход, максимум 100 записей на коммит. Курсор и текущее состояние
    # подтверждаются на диске лишь после обновления ссылки ветки.
    param([string]$Spool, [string]$Route, $Secrets, [bool]$WithHistory, [bool]$LegacyRoute = $false, [bool]$MirrorRuns = $true)
    $changes = @{}
    $files = New-Object System.Collections.Generic.List[object]
    $checkpoints = @{}
    $mirrors = @{}
    $ownerTimes = @{}
    $checkMirrorHead = @{}
    $active = $false
    $now = [DateTimeOffset]::UtcNow
    $dirs = @(Get-ChildItem -LiteralPath $Spool -Directory | Where-Object {
        if ($_.Name -notmatch '^(?:\d{8}-\d{6}-[0-9a-f]{32}|history-\d{8}-\d{6})$') { return $false }
        if ($_.Name.StartsWith('history-') -and -not $WithHistory) { return $false }
        if ([IO.File]::Exists((Join-Path $_.FullName 'finished.sent'))) { return $false }
        $routing = Join-Path $_.FullName 'route.txt'
        if ([IO.File]::Exists($routing)) {
            try { return [IO.File]::ReadAllText($routing) -ceq $Route } catch { return $false }
        }
        return $LegacyRoute
    } | Sort-Object @{Expression={$_.Name.StartsWith('history-')}}, @{Expression={$_.Name}; Descending=$true})
    $contenders = @($dirs | Where-Object { -not $_.Name.StartsWith('history-') })
    $quota = [Math]::Max(1,[int][Math]::Floor(100.0 / [Math]::Max(1,$contenders.Count)))
    foreach ($dir in $dirs) {
        $before = $files.Count
        $pendingChanges = @{}
        try {
            $history = $dir.Name.StartsWith('history-')
            $state = $null
            $alive = $false
            if (-not $history) {
                $state = Get-OperationSnapshot $dir $Secrets
                $finished = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*-finish.json*').Count -gt 0
                if ($state.lastSeq -eq -1) {
                    # Состояния прежних выпусков восстанавливаются из уже доставленных событий только при продолжении/обрыве.
                    if ($finished -and -not @(Get-ChildItem $dir.FullName -Filter '*.json').Count) {
                        [IO.File]::WriteAllText((Join-Path $dir.FullName 'finished.sent'), '')
                        continue
                    }
                    foreach ($oldFile in @(Get-ChildItem -LiteralPath $dir.FullName -File -Filter '*.json.sent' | Where-Object Name -match '^\d{5,}-[a-z]+\.json\.sent$' | Sort-Object { [long]($_.Name.Split('-')[0]) })) {
                        Update-OperationSnapshot $state (Get-OperationWireRecord $oldFile $dir $Secrets)
                    }
                }
                if (-not $finished -and [IO.File]::Exists((Join-Path $dir.FullName 'pid.txt'))) {
                    $alive = Test-RunAlive $dir.FullName
                    if ($alive) { $active = $true }
                    elseif (-not @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*-finish.json*').Count) {
                        $start = Get-ChildItem -LiteralPath $dir.FullName -Filter '*-start.json*' | Select-Object -First 1
                        if ($start) {
                            $last = Get-ChildItem -LiteralPath $dir.FullName -File | Where-Object Name -match '^\d{5,}-[a-z]+\.json(?:\.sent)?$' |
                                Sort-Object { [long]($_.Name.Split('-')[0]) } -Descending | Select-Object -First 1
                            $initial = Get-OperationWireRecord $start $dir $Secrets
                            $op = [pscustomobject]@{Dir=$dir.FullName; Name=$initial.operation; Next=1+[long]($last.Name.Split('-')[0])}
                            if ($last.Name -notmatch '-crash\.json') { Write-OperationEvent $op 'crash' @{status='interrupted'} }
                            Write-OperationEvent $op 'finish' @{status='interrupted'}
                        }
                    }
                }
            }
            foreach ($file in @(Get-ChildItem -LiteralPath $dir.FullName -File -Filter '*.json' | Where-Object Name -match '^\d{5,}-(start|step|log|warn|fail|crash|result|finish|release)\.json$' | Sort-Object { [long]($_.Name.Split('-')[0]) })) {
                $record = Get-OperationWireRecord $file $dir $Secrets
                $value = ConvertTo-Json -InputObject $record -Depth 8 -Compress
                foreach ($secret in $Secrets) {
                    if (Test-GateReportSecretValue $value $secret) {
                        $record = [ordered]@{schemaVersion=1; operationId=$dir.Name; seq=$record.seq; operation='gate'; event=$record.event; time=$record.time; redacted=$true}
                        $value = ConvertTo-Json $record -Compress
                        break
                    }
                }
                $path = 'operations/' + $dir.Name + '/' + $file.Name
                $pendingChanges[$path] = New-OperationChange $path $value
                $files.Add($file.FullName)
                if ($state) { Update-OperationSnapshot $state $record }
                if ($files.Count -ge 100 -or (-not $history -and ($files.Count - $before) -ge $quota)) { break }
            }
            if ($state -and $state.lastSeq -ge 0 -and ($files.Count -gt $before -or ($alive -and
                    ($null -eq $state.heartbeatAt -or ($now - [DateTimeOffset]$state.heartbeatAt).TotalSeconds -ge 60)))) {
                $observed = $now
                if ($state.lastEvent -eq 'finish') { $observed = [DateTimeOffset]$state.lastEventAt }
                $state.heartbeatAt = $observed.UtcDateTime.ToString('o')
                $state.elapsedSeconds = [Math]::Max(0,[long]($observed - [DateTimeOffset]$state.startedAt).TotalSeconds)
                $prefix = 'operations/' + $dir.Name + '/'
                if (-not [IO.File]::Exists((Join-Path $dir.FullName 'status.checkpoint'))) {
                    $day = ([DateTimeOffset]$state.startedAt).UtcDateTime.ToString('yyyy-MM-dd')
                    $index = 'operations/by-date/' + $day + '/' + $dir.Name + '.json'
                    $entry = @{schemaVersion=1; operationId=$dir.Name; operation=$state.operation; startedAt=$state.startedAt; statusPath=($prefix+'status.json')}
                    $pendingChanges[$index] = New-OperationChange $index (ConvertTo-Json $entry -Compress)
                }
                $human = Format-OperationSnapshot $state
                $pendingChanges[$prefix+'status.json'] = New-OperationChange ($prefix+'status.json') (ConvertTo-Json $state -Depth 8 -Compress)
                $pendingChanges[$prefix+'status.md'] = New-OperationChange ($prefix+'status.md') $human
                if ($MirrorRuns -and $state.operation -in @('run','run-resume') -and $state['run']) {
                    $live = 'live/' + $state.run + '.txt'
                    if (-not $mirrors.ContainsKey($live) -or [DateTimeOffset]$state.startedAt -gt [DateTimeOffset]$mirrors[$live]) {
                        if (-not $ownerTimes.ContainsKey($live)) {
                            $checkHead = $false
                            try { $ownerTimes[$live] = Get-OperationMirrorTime $Spool $state.run $Route $LegacyRoute $Secrets ([ref]$checkHead) }
                            catch { $ownerTimes[$live] = $null }
                            if ($checkHead) { $checkMirrorHead[$live] = $true }
                        }
                        $ownerTime = $ownerTimes[$live]
                        # Если владельца не удалось доказать, доставляем статус операции без подмены live.
                        if ($null -ne $ownerTime) {
                            if ([DateTimeOffset]$state.startedAt -ge $ownerTime) {
                                $pendingChanges[$live] = New-OperationChange $live ($human.Replace('(../../','(../'))
                                $mirrors[$live] = $state.startedAt
                            } else { $mirrors[$live] = $ownerTime }
                        }
                    }
                }
                $checkpoints[$dir.FullName] = $state
            }
            foreach ($path in $pendingChanges.Keys) { $changes[$path] = $pendingChanges[$path] }
        } catch {
            # Пакет этой операции целиком остаётся на диске. Сеть используется только
            # после обхода; отказ GitHub по-прежнему оставляет в очереди весь общий пакет.
            $files.RemoveRange($before, $files.Count - $before)
            Write-Warning ("Не удалось прочитать очередь операции {0}. Проверьте файлы и повторите publish.ps1 -Pending." -f $dir.Name)
        }
        if ($files.Count -ge 100) { break }
    }
    return [pscustomobject]@{ Changes=@($changes.Values); Files=$files.ToArray(); Checkpoints=$checkpoints; Mirrors=$mirrors; CheckMirrorHead=$checkMirrorHead; Spool=$Spool; Active=$active }
}

function Send-OperationBatch {
    param($Gh, [string]$Branch, $Batch)
    $head = Get-GhHead -Gh $Gh -Branch $Branch
    if ($head.Empty) { throw 'В репозитории журнала ещё нет коммитов. Создайте начальный коммит в основной ветке и повторите отправку.' }
    $skip = @{}
    foreach ($live in $Batch.CheckMirrorHead.Keys) {
        if (-not $head.Sha) { continue }
        $current = Get-GhFileAtRevision $Gh $head.Sha $live
        if (-not $current) { continue }
        $body = [Text.Encoding]::UTF8.GetString((Get-GhBlob $Gh $current))
        $remote = $null
        if ($body -match '(?m)^Операция: (\d{8}-\d{6}-[0-9a-f]{32})\s*$') {
            $snapshot = Get-GhFileAtRevision $Gh $head.Sha ('operations/' + $Matches[1] + '/status.json')
            if ($snapshot) {
                $json = [Text.Encoding]::UTF8.GetString((Get-GhBlob $Gh $snapshot))
                try { $remote = [DateTimeOffset](($json | ConvertFrom-Json -ErrorAction Stop).startedAt) } catch { }
            }
        }
        if (-not $remote -or $remote -gt [DateTimeOffset]$Batch.Mirrors[$live]) {
            $skip[$live] = $true
            if ($remote) { $Batch.Mirrors[$live] = $remote } else { $Batch.Mirrors.Remove($live) }
        }
    }
    $commit = New-GhCommit -Gh $Gh -Parent $head.Sha -Changes @($Batch.Changes | Where-Object { -not $skip.ContainsKey($_.Path) }) -Message 'Журнал заводских операций'
    if ($head.Sha) { Set-GhBranch -Gh $Gh -Branch $Branch -Sha $commit }
    else { Set-GhBranch -Gh $Gh -Branch $Branch -Sha $commit -Create }
    foreach ($live in $Batch.Mirrors.Keys) {
        $file = Join-Path $Batch.Spool ('mirror-' + [IO.Path]::GetFileNameWithoutExtension($live) + '.txt')
        $stamp = ([DateTimeOffset]$Batch.Mirrors[$live]).UtcDateTime.ToString('o')
        $temp = $file + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [IO.File]::WriteAllText($temp,$stamp)
            if ([IO.File]::Exists($file)) { [IO.File]::Replace($temp,$file,[System.Management.Automation.Language.NullString]::Value) }
            else { [IO.File]::Move($temp,$file) }
        } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    }
    foreach ($directory in $Batch.Checkpoints.Keys) {
        Save-GateReportJson (Join-Path $directory 'status.checkpoint') $Batch.Checkpoints[$directory]
    }
    foreach ($file in $Batch.Files) { [IO.File]::Move($file, $file + '.sent') }
    foreach ($directory in $Batch.Checkpoints.Keys) {
        if ($Batch.Checkpoints[$directory].lastEvent -eq 'finish') {
            [IO.File]::WriteAllText((Join-Path $directory 'finished.sent'), '')
        }
    }
}

function Test-OperationQueueActive {
    param([string]$SpoolPath,[string]$Route)
    $running = @(Get-ChildItem -LiteralPath $SpoolPath -Directory | Where-Object {
        $target = Join-Path $_.FullName 'route.txt'
        [IO.File]::Exists($target) -and [IO.File]::ReadAllText($target) -ceq $Route -and
            -not @(Get-ChildItem -LiteralPath $_.FullName -Filter '*-finish.json*').Count -and (Test-RunAlive $_.FullName)
    } | Select-Object -First 1)
    return $running.Count -gt 0
}

function Watch-GateOperations {
    param([hashtable]$Settings)
    $repo = [string]$Settings['RunFilesRepo']
    $branch = [string](Get-PublishSetting $Settings 'RunFilesBranch' 'gate-runs')
    if (-not (Test-OperationEnabled $Settings) -or -not $branch -or $branch -in @('main','master','prod')) { return }
    $spoolPath = Get-OperationRoot $Settings
    $null = [IO.Directory]::CreateDirectory($spoolPath)
    $route = Get-OperationRoute $Settings
    $legacyRoute = $false
    if ($Settings['PublishOperations']) { $legacyRoute = Test-OperationLegacyRoute $spoolPath $route }
    $stem = Get-OperationSenderStem $route
    $lockPath = Join-Path $spoolPath ($stem + '.lock')
    # Если предыдущий отправитель уже завершает пустой обход, он проверит wake
    # после освобождения блокировки. Это исключает потерю запуска на границе двух процессов.
    $wake = Join-Path $spoolPath ($stem + '.wake')
    $signal = [IO.File]::Open($wake,'OpenOrCreate','Write','ReadWrite,Delete')
    $signal.Dispose()
    do {
        try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate','ReadWrite','None') } catch [IO.IOException] { return }
        try {
            $gh = $null
            $delay = 2
            $failures = 0
            $historyDue = [DateTime]::MinValue
            do {
                try {
                    [IO.File]::Delete($wake)
                    if (-not $gh) {
                        try { $token = Get-PublishToken ([string]$Settings['GitHubTokenPassFile']) }
                        catch {
                            if (-not (Test-OperationQueueActive $spoolPath $route)) {
                                Write-Warning 'Не удалось прочитать токен отправки. Очередь сохранена. После настройки токена запустите publish.ps1 -Pending.'
                                break
                            }
                            throw
                        }
                        $context = New-GhContext -Repo $repo -Token $token
                        if (-not $context.FakeDir) {
                            $info = (Invoke-GhApi -Gh $context -Method GET -Path ('/repos/' + $repo)).Text | ConvertFrom-Json
                            if (-not $info.private -or $info.default_branch -eq $branch) { throw 'Для журнала нужна отдельная ветка закрытого репозитория.' }
                        }
                        $secrets = Get-PublishSecrets -Settings $Settings -Token $token
                        $gh = $context
                    }
                    $batch = Read-OperationQueue $spoolPath $route $secrets ([bool]$Settings['PublishOperations']) $legacyRoute ([bool]$Settings['RunProgressToGit'])
                    if ($batch.Changes.Count) { Send-OperationBatch $gh $branch $batch }
                    $failures = 0
                    $delay = 2
                    # deploy.json и итог подготовки появляются перед finish, иногда сразу после планового обхода.
                    # Досылаем историю до выхода отправителя даже при коротком запуске.
                    if ($Settings['PublishOperations'] -and ([DateTime]::UtcNow -ge $historyDue -or ($batch.Files -like '*-finish.json'))) {
                        Get-OperationHistory $spoolPath $route $legacyRoute
                        $historyDue = [DateTime]::UtcNow.AddSeconds(60)
                        continue
                    }
                    if (-not $batch.Active -and -not $batch.Changes.Count) { break }
                    if ($batch.Active -or $batch.Files.Count -ge 100) { Start-Sleep -Seconds 10 }
                } catch {
                    # Сеть, ограничение GitHub и конкурирующая запись ветки оставляют весь пакет в очереди.
                    # Длительную паузу хранит только фоновый отправитель. После его остановки очередь подберёт -Pending.
                    $failures++
                    $gh = $null
                    $pause = $delay
                    $errorPart = $_.Exception
                    while ($errorPart) {
                        if ($errorPart.Data.Contains('RetryAfterSeconds')) { $pause = [Math]::Max($pause,[int]$errorPart.Data['RetryAfterSeconds']); break }
                        $errorPart = $errorPart.InnerException
                    }
                    if ($failures -eq 1) { Write-Warning 'Отправка телеметрии отложена. События остаются на диске. Для досылки запустите publish.ps1 -Pending с профилем операции.' }
                    if ($failures -ge 6) {
                        # При живой операции продолжаем проверять связь даже после длительного отключения.
                        if (-not (Test-OperationQueueActive $spoolPath $route)) { break }
                    }
                    Start-Sleep -Seconds $pause
                    $delay = [Math]::Min(120,2*$delay)
                }
            } while ($true)
        } finally { $lock.Dispose() }
    } while ([IO.File]::Exists($wake))
}
# ** Хлебников С.Ю. 20261124 конец
