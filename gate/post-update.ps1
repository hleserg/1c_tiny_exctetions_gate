#requires -Version 5.1
# Протокол общей обработки действий в тестовой и рабочей базах.
function Assert-GateActionDependencies {
    param($Dependencies, [string[]]$Ids)
    if ($Dependencies -isnot [pscustomobject]) { throw 'actions/dependencies.json: нужен объект с идентификаторами действий.' }
    $known = @{}
    foreach ($id in $Ids) {
        $row = $Dependencies.PSObject.Properties[$id]
        if ($null -eq $row -or $row.Name -cne $id -or $row.Value -isnot [array]) {
            throw ("actions/dependencies.json: для {0} нужен список зависимостей (пустой для самостоятельного действия)." -f $id)
        }
        foreach ($dep in $row.Value) {
            if ($dep -isnot [string] -or ($dep -cnotmatch '^(extension|processing)/[\p{L}_][\p{L}\p{Nd}_]*$' -and
                ($dep -cnotmatch '^after/(.+)$' -or -not $known.ContainsKey($Matches[1])))) {
                throw ("Действие {0}: неизвестная зависимость «{1}». Укажите расширение, файл или предшествующее действие." -f $id,$dep)
            }
        }
        $known[$id] = $true
    }
    foreach ($row in $Dependencies.PSObject.Properties) {
        if (-not $known.ContainsKey($row.Name)) { throw ("actions/dependencies.json: нет действия {0} в комплекте." -f $row.Name) }
    }
}
# ** Хлебников С.Ю. 20261124 Основная ошибка и её причина. Полный стек остаётся в исходном файле 1С.
function Get-ActionErrorSummary {
    param([string]$Reason, [string[]]$Secrets = @())
    foreach ($secret in $Secrets) { if ($secret) { $Reason = $Reason.Replace($secret, '***') } }
    if ($Reason -match '(?i)/(?:P|UC)\s*"|\b(?:PWD|PASSWORD|TOKEN|UC)\s*=') { return 'Подробности в локальном отчёте действий.' }
    $parts = $Reason -split '(?i)\s+по причине:\s*'
    $lines = foreach ($part in @($parts[0], $parts[-1]) | Select-Object -Unique) {
        $first = (($part -split '\s+\{|[\r\n]', 2)[0]).Trim()
        if ($first) { $first.Substring(0, [Math]::Min(350, $first.Length)) }
    }
    return ($lines -join ' / ')
}
# ** Хлебников С.Ю. 20261124 конец

function Get-ActionRegisterProblem {
    param([string]$Status, [string]$Register)
    $name = $Register
    if (-not $name) { $name = 'из настройки ActionsRegister' }
    switch -CaseSensitive ($Status) {
        'missing' { return ("регистра {0} в базе нет" -f $name) }
        'notset' { return 'не задан ActionsRegister' }
        'nodimension' { return ("в регистре {0} нет измерения Действие" -f $name) }
    }
}

function Assert-ActionResult {
    param([string[]]$Lines, [string[]]$Ids, [string]$Register = '')
    $states = @($Lines | Where-Object { $_ -like 'status=*' })
    if ($states.Count -ne 1 -or $states[0] -cne 'status=ok' -or $Lines -cnotcontains 'done-register=ok') {
        # ** Хлебников С.Ю. 20261124 Показываем оператору действие и причину перед служебными статусами.
        foreach ($line in $Lines) {
            if ($line -cmatch '^action=([^|]+)\|failed\|(.+)$') {
                throw ('действие {0}: {1}. Перед повтором сверь идентификатор в регистре выполненных действий.' -f $Matches[1], (Get-ActionErrorSummary $Matches[2]))
            }
        }
        # ** Хлебников С.Ю. 20261124 конец
        $registerRows = @($Lines | Where-Object { $_ -clike 'done-register=*' })
        if ($registerRows.Count -eq 1) {
            $problem = Get-ActionRegisterProblem $registerRows[0].Substring('done-register='.Length) $Register
            if ($problem) { throw ("Проверка регистра выполненных действий не прошла: {0} ({1}). Задайте в ActionsRegister имя регистра сведений с измерением Действие и сверьте его с установленной конфигурацией." -f $problem, $registerRows[0]) }
        }
        $reason = @($Lines | Where-Object { $_ -match '^(error=|action=.*\|failed\||done-register=|status=)' })
        $detail = 'обработка не записала статус'
        if ($reason.Count) { $detail = Get-ActionErrorSummary ($reason -join '; ') }
        throw ("Действия не подтверждены: {0}. Перед повтором сверь протокол обработки с регистром выполненных действий." -f $detail)
    }
    $rows = @($Lines | Where-Object { $_.StartsWith('action=') })
    if ($rows.Count -ne $Ids.Count) { throw ('Обработка вернула результатов: {0}, ожидалось: {1}. Перед повтором сверь список запрошенных действий с протоколом обработки и регистром выполненных действий.' -f $rows.Count, $Ids.Count) }
    for ($i = 0; $i -lt $Ids.Count; $i++) {
        $parts = $rows[$i].Substring(7).Split([char[]]@('|'), 3)
        if ($parts.Count -lt 2 -or $parts[0] -cne $Ids[$i] -or $parts[1] -cnotin @('done', 'already')) {
            throw ('Нет подтверждения для действия {0} в строке результата {1}. Сверь порядок действий в протоколе и их отметки в регистре выполненных действий.' -f $Ids[$i], ($i + 1))
        }
    }
}

# ** Хлебников С.Ю. 20261124 Проверяем зависимость действия от существующих карточек до изменений в рабочей.
function Assert-GateActionTargets {
    param($Connection, [string]$Register, [hashtable]$Rules, [string[]]$Ids)
    if ($Register -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw 'Условия действий: неверное имя регистра выполненных действий.' }
    if ([Runtime.InteropServices.Marshal]::IsComObject($Connection)) {
        . (Join-Path $PSScriptRoot 'delivery-designer.ps1')
        $member = ${function:Get-WorkerMember}
    } else {
        $member = {
            param($Object, [string]$Name, [object[]]$Arguments = $null)
            if ($null -ne $Arguments) { return , ($Object.$Name.Invoke($Arguments)) }
            return , ($Object.$Name)
        }
    }
    $metadata = & $member $Connection 'Metadata'
    $registers = & $member $metadata 'InformationRegisters'
    $hasRegister = $null -ne (& $member $registers 'Find' @($Register))
    foreach ($id in $Ids) {
        if (-not $Rules.ContainsKey($id)) { continue }
        if ($hasRegister) {
            $text = "ВЫБРАТЬ ПЕРВЫЕ 1 Выполненные.Действие ИЗ РегистрСведений.$Register КАК Выполненные ГДЕ Выполненные.Действие = &Действие"
            $query = & $member $Connection 'NewObject' @('Query', $text)
            $null = & $member $query 'SetParameter' @('Действие', $id)
            $result = & $member $query 'Execute' @()
            if (-not (& $member $result 'IsEmpty' @())) { continue }
        }
        $targets = @($Rules[$id])
        if (-not $targets.Count) { throw ("Действие {0}: не заданы условия в DeployActionTargets." -f $id) }
        foreach ($rule in $targets) {
            if ($rule -isnot [System.Collections.IDictionary]) { throw ("Действие {0}: условие DeployActionTargets должно быть таблицей." -f $id) }
            if ($rule.Contains('RetiredBy')) {
                throw ("Действие {0} ещё не выполнено в рабочей базе. Продолжение с этим исполнителем запрещено. Нужен проверенный комплект с действием {1}." -f $id,$rule['RetiredBy'])
            }
            $catalog = [string]$rule['Catalog']
            $exact = [string]$rule['NameEquals']
            $contains = [string]$rule['NameContains']
            $lookup = [string]$rule['LookupName']
            if ($catalog -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$' -or @($exact,$contains,$lookup | Where-Object { $_ }).Count -ne 1) {
                throw ("Действие {0}: укажи Catalog и один отбор NameEquals, NameContains или LookupName в DeployActionTargets." -f $id)
            }
            if ($rule.Contains('ExpectedRef') -and -not $lookup) { throw ("Действие {0}: ExpectedRef требует LookupName." -f $id) }
            # ** Хлебников С.Ю. 20261203 НайтиПоНаименованию без родителя может вернуть и помеченный одноимённый элемент.
            if ($lookup) {
                if ($rule['ParentName']) { throw ("Действие {0}: для LookupName не задаётся ParentName." -f $id) }
                $expected = [guid]::Empty
                if ($rule.Contains('ExpectedRef') -and (-not [guid]::TryParseExact([string]$rule['ExpectedRef'],'D',[ref]$expected) -or $expected -eq [guid]::Empty)) {
                    throw ("Действие {0}: для {1} «{2}» нужен подтверждённый UUID в ExpectedRef." -f $id,$catalog,$lookup)
                }
                $catalogs = & $member $metadata 'Catalogs'
                $description = & $member $catalogs 'Find' @($catalog)
                if ($null -eq $description) { throw ("Действие {0}: справочника {1} нет в рабочей базе." -f $id,$catalog) }
                $folder = 'ЛОЖЬ'
                if (& $member $description 'Hierarchical') { $folder = 'Цель.ЭтоГруппа' }
                $text = "ВЫБРАТЬ ПЕРВЫЕ 2 Цель.ПометкаУдаления КАК Удалена, $folder КАК Папка, Цель.Ссылка КАК Карточка ИЗ Справочник.$catalog КАК Цель ГДЕ Цель.Наименование = &Имя"
                $query = & $member $Connection 'NewObject' @('Query', $text)
                $null = & $member $query 'SetParameter' @('Имя', $lookup)
                $result = & $member $query 'Execute' @()
                $rows = & $member $result 'Select' @()
                if (-not (& $member $rows 'Next' @())) { throw ("Действие {0}: в справочнике {1} нет элемента «{2}»." -f $id,$catalog,$lookup) }
                $inactive = (& $member $rows 'Удалена') -or (& $member $rows 'Папка')
                $card = & $member $rows 'Карточка'
                if (& $member $rows 'Next' @()) { throw ("Действие {0}: найдено несколько записей {1} с именем «{2}»." -f $id,$catalog,$lookup) }
                if ($inactive) { throw ("Действие {0}: «{1}» в справочнике {2} помечена на удаление или это папка." -f $id,$lookup,$catalog) }
                if ($expected -ne [guid]::Empty) {
                    $uuid = & $member $card 'UUID' @()
                    $actual = & $member $Connection 'String' @($uuid)
                    if ($actual -ine $expected.ToString()) { throw ("Действие {0}: у «{1}» в справочнике {2} другая ссылка." -f $id,$lookup,$catalog) }
                }
                continue
            }
            # ** Хлебников С.Ю. 20261203 конец
            $filter = 'Цель.Наименование = &Имя'
            $value = $exact
            if ($contains) {
                $filter = 'ВРЕГ(Цель.Наименование) ПОДОБНО ВРЕГ(&Имя) СПЕЦСИМВОЛ "~"'
                $value = '%' + $contains.Replace('~','~~').Replace('%','~%').Replace('_','~_').Replace('[','~[').Replace(']','~]') + '%'
            }
            $text = "ВЫБРАТЬ ПЕРВЫЕ 2 Цель.Ссылка ИЗ Справочник.$catalog КАК Цель ГДЕ НЕ Цель.ЭтоГруппа И НЕ Цель.ПометкаУдаления И $filter"
            if ($rule['ParentName']) { $text += ' И Цель.Родитель.Наименование = &Папка' }
            $query = & $member $Connection 'NewObject' @('Query', $text)
            $null = & $member $query 'SetParameter' @('Имя', $value)
            if ($rule['ParentName']) { $null = & $member $query 'SetParameter' @('Папка', [string]$rule['ParentName']) }
            $result = & $member $query 'Execute' @()
            $rows = & $member $result 'Select' @()
            if (-not (& $member $rows 'Next' @())) { throw ("Действие {0}: в рабочей базе нет подходящих элементов справочника {1} (имя: {2}{3}, папка: {4})." -f $id,$catalog,$exact,$contains,$rule['ParentName']) }
            if ($rule['Unique'] -and (& $member $rows 'Next' @())) { throw ("Действие {0}: в справочнике {1} найдено несколько подходящих элементов вместо одного." -f $id,$catalog) }
        }
    }
}
# ** Хлебников С.Ю. 20261124 конец

function Copy-VerifiedActionEpf {
    param([string]$RunDirectory, [string]$Destination, [string]$Hash)
    $source = Join-Path $RunDirectory 'actions\ДействияПослеОбновления.epf'
    Copy-Item -LiteralPath $source -Destination $Destination -Force -ErrorAction Stop
    if ((Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -ine $Hash) {
        throw ("Контрольная сумма {0} отличается от проверенной в тестовой базе. Сверь файл {1} с комплектом этого прогона и повтори проверку действий в тестовой базе." -f $Destination, $source)
    }
}
