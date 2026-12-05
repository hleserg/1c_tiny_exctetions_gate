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

# ** Хлебников С.Ю. 20261203 Однозначная действующая карточка. Возвращаем типизированную ссылку для проверки связей.
function Get-GateExpectedUuid {
    param($Rule,[string]$Id)
    $expected = [guid]::Empty
    if (-not [guid]::TryParseExact([string]$Rule['ExpectedRef'],'D',[ref]$expected) -or $expected -eq [guid]::Empty) {
        throw ("Действие {0}: для {1} «{2}» нужен подтверждённый UUID в ExpectedRef." -f $Id,$Rule['Catalog'],$Rule['LookupName'])
    }
    return $expected
}

function Get-GateTargetCard {
    param($Connection,$Member,$Metadata,$Rule,[string]$Id)
    $catalog = [string]$rule['Catalog']
    $lookup = [string]$rule['LookupName']
    if ($catalog -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$' -or [string]::IsNullOrWhiteSpace($lookup)) {
        throw ("Действие {0}: нужен справочник и точное имя карточки." -f $Id)
    }
    if ($rule['ParentName']) { throw ("Действие {0}: для LookupName не задаётся ParentName." -f $id) }
    $expected = [guid]::Empty
    if ($rule.Contains('ExpectedRef')) { $expected = Get-GateExpectedUuid $rule $Id }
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
    $found = & $member $rows 'Next' @()
    if ($Rule['Expectation'] -ceq 'Absent') {
        if ($found) { throw ("Действие {0}: в справочнике {1} уже есть запись с именем «{2}»." -f $Id,$catalog,$lookup) }
        return
    }
    if (-not $found) { throw ("Действие {0}: в справочнике {1} нет элемента «{2}»." -f $id,$catalog,$lookup) }
    $inactive = (& $member $rows 'Удалена') -or (& $member $rows 'Папка')
    $card = & $member $rows 'Карточка'
    if ($null -eq $card) { throw ("Действие {0}: справочник {1} не вернул ссылку для найденной карточки." -f $Id,$catalog) }
    if (& $member $rows 'Next' @()) { throw ("Действие {0}: найдено несколько записей {1} с именем «{2}»." -f $id,$catalog,$lookup) }
    if ($inactive) { throw ("Действие {0}: «{1}» в справочнике {2} помечена на удаление или это папка." -f $id,$lookup,$catalog) }
    if ($expected -ne [guid]::Empty) {
        $uuid = & $member $card 'UUID' @()
        $actual = & $member $Connection 'String' @($uuid)
        if ($actual -ine $expected.ToString()) { throw ("Действие {0}: у «{1}» в справочнике {2} другая ссылка." -f $id,$lookup,$catalog) }
    }
    return ,$card
}

function Assert-GateTargetRelation {
    param($Connection,$Member,$Metadata,$Rule,$Card,[string]$Id,[string]$Kind)
    $relation = $Rule[$Kind]
    if ($relation -isnot [System.Collections.IDictionary] -or [string]$relation['Field'] -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') {
        throw ("Действие {0}: неверное условие {1}." -f $Id,$Kind)
    }
    $field = [string]$relation['Field']
    $catalog = [string]$Rule['Catalog']
    $expected = Get-GateTargetCard $Connection $Member $Metadata $relation $Id
    $source = "Справочник.$catalog"
    if ($Kind -eq 'Member') {
        $table = [string]$relation['Table']
        if ($table -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw ("Действие {0}: неверное имя табличной части." -f $Id) }
        $source += ".$table"
    }
    $text = "ВЫБРАТЬ ПЕРВЫЕ 2 Связи.Ссылка ИЗ $source КАК Связи ГДЕ Связи.Ссылка = &Карточка И Связи.$field = &Значение"
    $query = & $member $Connection 'NewObject' @('Query',$text)
    $null = & $member $query 'SetParameter' @('Карточка',$Card)
    $null = & $member $query 'SetParameter' @('Значение',$expected)
    $result = & $member $query 'Execute' @()
    $rows = & $member $result 'Select' @()
    if (-not (& $member $rows 'Next' @()) -or (& $member $rows 'Next' @())) {
        throw ("Действие {0}: у «{1}» ожидалась одна связь {2}.{3} с «{4}»." -f $Id,$Rule['LookupName'],$source,$field,$relation['LookupName'])
    }
}
# ** Хлебников С.Ю. 20261203 конец

# ** Хлебников С.Ю. 20261203 Отсутствие исходного членства проверяется также после переименования группы или профиля.
function Assert-GateNoDirectMember {
    param($Connection,$Member,$Metadata,$Rule,[string]$Id)
    $link = $Rule['Link']
    $person = $Rule['Member']
    $catalog = [string]$Rule['Catalog']
    $table = [string]$person['Table']
    $field = [string]$person['Field']
    $linkedField = [string]$link['Field']
    foreach ($name in @($catalog,$link['Catalog'],$table,$field,$linkedField)) {
        if ($name -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { throw ("Действие {0}: неверное имя метаданных в NoDirectMember." -f $Id) }
    }
    if ([string]::IsNullOrWhiteSpace($Rule['LookupName']) -or [string]::IsNullOrWhiteSpace($link['LookupName'])) {
        throw ("Действие {0}: в NoDirectMember нужны точные имена исходной и связанной карточек." -f $Id)
    }
    $personRef = Get-GateTargetCard $Connection $Member $Metadata $person $Id
    $catalogs = & $Member $Connection 'Catalogs'
    $text = "ВЫБРАТЬ ПЕРВЫЕ 1 Состав.Ссылка ИЗ Справочник.$catalog.$table КАК Состав
        ГДЕ Состав.$field = &Участник
        И (Состав.Ссылка = &ИсходнаяКарточка ИЛИ Состав.Ссылка.Наименование = &ИмяКарточки
        ИЛИ Состав.Ссылка.$linkedField = &СвязаннаяКарточка ИЛИ Состав.Ссылка.$linkedField.Наименование = &ИмяСвязи)"
    $query = & $Member $Connection 'NewObject' @('Query',$text)
    foreach ($entry in @(@{Parameter='ИсходнаяКарточка';Item=$Rule},@{Parameter='СвязаннаяКарточка';Item=$link})) {
        $manager = & $Member $catalogs $entry.Item['Catalog']
        $uuid = & $Member $Connection 'NewObject' @('UUID',(Get-GateExpectedUuid $entry.Item $Id).ToString())
        $reference = & $Member $manager 'GetRef' @($uuid)
        if ($null -eq $reference) { throw ("Действие {0}: справочник {1} не вернул ссылку по UUID." -f $Id,$entry.Item['Catalog']) }
        $null = & $Member $query 'SetParameter' @($entry.Parameter,$reference)
    }
    $null = & $Member $query 'SetParameter' @('Участник',$personRef)
    $null = & $Member $query 'SetParameter' @('ИмяКарточки',$Rule['LookupName'])
    $null = & $Member $query 'SetParameter' @('ИмяСвязи',$link['LookupName'])
    $result = & $Member $query 'Execute' @()
    if (-not (& $Member $result 'IsEmpty' @())) {
        throw ("Действие {0}: найдено прямое членство для исходной карточки «{1}» или её профиля «{2}». Проверьте сопоставление." -f $Id,$Rule['LookupName'],$link['LookupName'])
    }
}
# ** Хлебников С.Ю. 20261203 конец

# ** Хлебников С.Ю. 20261203 Сверяем рассчитанное БСП право по тем же регистрам, которые читает действие.
function Assert-GateBspValueAllowed {
    param($Connection,$Member,$Metadata,$Rule,$Card,[string]$Id)
    $enumName = $Rule.Value.Enumeration
    $valueName = $Rule.Value.Name
    $reason = "Действие {0}: не подтверждено право БСП для «{1}» на {2}.{3}" -f $Id,$Rule.LookupName,$enumName,$valueName
    try {
        $constants = & $Member $Connection 'Constants'
        $rls = & $Member $constants 'ОграничиватьДоступНаУровнеЗаписей'
        $enabled = & $Member $rls 'Get' @()
    } catch {
        throw ("{0}: не прочитана константа ОграничиватьДоступНаУровнеЗаписей: {1}" -f $reason,$_.Exception.Message)
    }
    if ($enabled -isnot [bool]) { throw ("{0}: значение константы ОграничиватьДоступНаУровнеЗаписей не булево." -f $reason) }
    if (-not $enabled) { throw ("{0}: ограничение доступа на уровне записей выключено." -f $reason) }
    $enumerations = & $Member $Metadata 'Enums'
    $description = & $Member $enumerations 'Find' @($enumName)
    if ($null -eq $description) { throw ("Действие {0}: в целевой базе нет перечисления {1}." -f $Id,$enumName) }
    $values = & $Member $description 'EnumValues'
    if ($null -eq (& $Member $values 'Find' @($valueName))) {
        throw ("Действие {0}: в перечислении {1} нет значения {2}." -f $Id,$enumName,$valueName)
    }
    $managers = & $Member $Connection 'Enums'
    $manager = & $Member $managers $enumName
    $kind = & $Member $manager 'EmptyRef' @()
    $value = & $Member $manager $valueName
    if ($null -eq $kind -or $null -eq $value) { throw ("Действие {0}: не получены ссылки перечисления {1}." -f $Id,$enumName) }
    $text = 'ВЫБРАТЬ ПЕРВЫЕ 2 Умолчания.ВсеРазрешены КАК ВсеРазрешены,
        ЕСТЬNULL(Особые.ЗначениеРазрешено, Умолчания.ВсеРазрешены) КАК Разрешено
        ИЗ РегистрСведений.ЗначенияГруппДоступаПоУмолчанию КАК Умолчания
        ЛЕВОЕ СОЕДИНЕНИЕ РегистрСведений.ЗначенияГруппДоступа КАК Особые
        ПО Особые.ГруппаДоступа = Умолчания.ГруппаДоступа И Особые.ЗначениеДоступа = &Значение
        ГДЕ Умолчания.ГруппаДоступа = &Группа И Умолчания.ТипЗначенийДоступа = &Вид'
    $query = & $Member $Connection 'NewObject' @('Query',$text)
    $null = & $Member $query 'SetParameter' @('Группа',$Card)
    $null = & $Member $query 'SetParameter' @('Вид',$kind)
    $null = & $Member $query 'SetParameter' @('Значение',$value)
    $result = & $Member $query 'Execute' @()
    $rows = & $Member $result 'Select' @()
    if (-not (& $Member $rows 'Next' @())) { throw ("{0}: отсутствует строка расчёта." -f $reason) }
    $byDefault = & $Member $rows 'ВсеРазрешены'
    $allowed = & $Member $rows 'Разрешено'
    if (& $Member $rows 'Next' @()) { throw ("{0}: найдено несколько строк расчёта." -f $reason) }
    if ($byDefault -isnot [bool] -or $allowed -isnot [bool]) { throw ("{0}: результат расчёта не булев." -f $reason) }
    if (-not $allowed) { throw ("{0}: значение запрещено." -f $reason) }
}
# ** Хлебников С.Ю. 20261203 конец

function Get-GatePinnedTargets {
    param([string]$Id,[string]$Hash,[string]$Json)
    if (-not $Json) { throw ("Действие {0}: в профиле отсутствует контракт адресатов проверенного действия." -f $Id) }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $actual = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Json))).Replace('-','') }
    finally { $sha.Dispose() }
    if ($Hash -ine $actual) { throw ("Действие {0}: SHA-256 контракта адресатов отличается от проверенного в тестовой базе." -f $Id) }
    if (-not $Json.TrimStart().StartsWith('[')) { throw ("Действие {0}: нужен массив условий." -f $Id) }
    $items = @($Json | ConvertFrom-Json | ForEach-Object { $_ })
    if (-not $items.Count) { throw ("Действие {0}: список подтверждённых адресатов пуст." -f $Id) }
    foreach ($item in $items) {
        if ($item -isnot [pscustomobject]) { throw ("Действие {0}: неверная структура адресата." -f $Id) }
        $rule = @{}
        foreach ($prop in $item.PSObject.Properties) {
            if ($prop.Name -ceq 'Value') {
                if ($prop.Value -isnot [pscustomobject]) { throw ("Действие {0}: Value должен быть объектом." -f $Id) }
                $value = @{}
                foreach ($field in $prop.Value.PSObject.Properties) {
                    if ($field.Name -cnotin @('Enumeration','Name') -or $field.Value -isnot [string] -or
                        $field.Value -cnotmatch '\A[\p{L}_][\p{L}\p{Nd}_]*\z') {
                        throw ("Действие {0}: Value требует идентификаторы Enumeration и Name." -f $Id)
                    }
                    $value[$field.Name] = $field.Value
                }
                if ($value.Count -ne 2) { throw ("Действие {0}: Value требует Enumeration и Name." -f $Id) }
                $rule.Value = $value
            } elseif ($prop.Name -in @('Link','Member')) {
                if ($prop.Value -isnot [pscustomobject]) { throw ("Действие {0}: неверная структура связи {1}." -f $Id,$prop.Name) }
                $fields = @('Catalog','LookupName','ExpectedRef','Field')
                if ($prop.Name -eq 'Member') { $fields += 'Table' }
                $related = @{}
                foreach ($field in $prop.Value.PSObject.Properties) {
                    if ($field.Name -notin $fields -or $field.Value -isnot [string]) { throw ("Действие {0}: неверное поле связи {1}." -f $Id,$field.Name) }
                    $related[$field.Name] = $field.Value
                }
                $rule[$prop.Name] = $related
            } else {
                if ($prop.Name -notin @('Catalog','LookupName','ExpectedRef','TargetServer','TargetBase','WhenPending','Expectation') -or $prop.Value -isnot [string]) {
                    throw ("Действие {0}: неверное поле контракта адресатов {1}." -f $Id,$prop.Name)
                }
                $rule[$prop.Name] = $prop.Value
            }
        }
        if (-not $rule['Catalog'] -or -not $rule['LookupName']) { throw ("Действие {0}: контракту нужны Catalog и LookupName." -f $Id) }
        if ($rule.Contains('Value') -and $rule['Expectation'] -cne 'BspValueAllowed') {
            throw ("Действие {0}: Value допускается только в BspValueAllowed." -f $Id)
        }
        if ($rule.Contains('Expectation')) {
            switch -CaseSensitive ($rule.Expectation) {
                'BspValueAllowed' {
                    if (-not $rule.Contains('Value') -or $rule.Contains('Link') -or $rule.Contains('Member') -or
                        $rule.Catalog -cnotmatch '\A[\p{L}_][\p{L}\p{Nd}_]*\z' -or [string]::IsNullOrWhiteSpace($rule.LookupName)) {
                        throw ("Действие {0}: BspValueAllowed требует Catalog, LookupName, ExpectedRef и Value." -f $Id)
                    }
                    $null = Get-GateExpectedUuid $rule $Id
                }
                'NoDirectMember' {
                    if (-not $rule.Contains('Link') -or -not $rule.Contains('Member')) {
                        throw ("Действие {0}: NoDirectMember требует Link и Member." -f $Id)
                    }
                    $null = Get-GateExpectedUuid $rule $Id
                    $null = Get-GateExpectedUuid $rule.Link $Id
                }
                'Absent' {
                    if ($rule.Contains('ExpectedRef') -or $rule.Contains('Link') -or $rule.Contains('Member')) {
                        throw ("Действие {0}: Absent проверяет все записи по имени, для него нельзя задавать ExpectedRef, Link или Member." -f $Id)
                    }
                }
                default { throw ("Действие {0}: неизвестная проверка Expectation «{1}»." -f $Id,$rule.Expectation) }
            }
        }
        $rule
    }
}

# ** Хлебников С.Ю. 20261124 Проверяем зависимость действия от существующих карточек до изменений в рабочей.
function Assert-GateActionTargets {
    param($Connection, [string]$Register, [hashtable]$Rules, [string[]]$Ids, [string]$Server = '', [string]$Base = '', [hashtable]$Pins = @{})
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
    $receipts = @{}
    $completed = {
        param([string]$Action)
        if (-not $hasRegister) { return $false }
        if (-not $receipts.ContainsKey($Action)) {
            $text = "ВЫБРАТЬ ПЕРВЫЕ 1 Выполненные.Действие ИЗ РегистрСведений.$Register КАК Выполненные ГДЕ Выполненные.Действие = &Действие"
            $query = & $member $Connection 'NewObject' @('Query', $text)
            $null = & $member $query 'SetParameter' @('Действие', $Action)
            $result = & $member $query 'Execute' @()
            $receipts[$Action] = -not (& $member $result 'IsEmpty' @())
        }
        return $receipts[$Action]
    }
    foreach ($id in $Ids) {
        if ((-not $Rules.ContainsKey($id) -and -not $Pins.ContainsKey($id)) -or (& $completed $id)) { continue }
        $targets = @($Rules[$id] | Where-Object { $null -ne $_ })
        foreach ($localRule in $targets) {
            if ($localRule -is [System.Collections.IDictionary] -and ($localRule.Contains('Expectation') -or $localRule.Contains('Value'))) {
                throw ("Действие {0}: Expectation допускается только в закреплённом по SHA-256 ContractJson." -f $id)
            }
        }
        $contracts = @($targets | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.Contains('ContractJson') })
        if ($contracts.Count -or $Pins.ContainsKey($id)) {
            if (-not $Pins.ContainsKey($id)) { throw ("Действие {0}: проверенный исполнитель не закрепил SHA-256 адресатов." -f $id) }
            $json = $null
            foreach ($contract in $contracts) {
                if ($contract.Count -ne 1 -or ($null -ne $json -and $json -cne $contract.ContractJson)) { throw ("Действие {0}: конфликт контрактов адресатов." -f $id) }
                $json = [string]$contract.ContractJson
            }
            $targets = @($targets | Where-Object { $_ -isnot [System.Collections.IDictionary] -or -not $_.Contains('ContractJson') }) +
                @(Get-GatePinnedTargets $id $Pins[$id] $json)
        }
        if (-not $targets.Count) { throw ("Действие {0}: не заданы условия в DeployActionTargets." -f $id) }
        foreach ($rule in $targets) {
            if ($rule -isnot [System.Collections.IDictionary]) { throw ("Действие {0}: условие DeployActionTargets должно быть таблицей." -f $id) }
            if ($rule.Contains('RetiredBy')) {
                throw ("Действие {0} ещё не выполнено в рабочей базе. Продолжение с этим исполнителем запрещено. Нужен проверенный комплект с действием {1}." -f $id,$rule['RetiredBy'])
            }
            if ($rule.Contains('WhenPending')) {
                $prior = [string]$rule['WhenPending']
                $paired = @($Rules[$prior] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['RetiredBy'] -ceq $id })
                if (-not $prior -or -not $paired.Count) { throw ("Действие {0}: замена {1} не подтверждена встречным RetiredBy." -f $id,$prior) }
                if (& $completed $prior) { continue }
            }
            if ($rule.Contains('TargetServer') -or $rule.Contains('TargetBase')) {
                if (-not $Server -or -not $Base -or $rule['TargetServer'] -ine $Server -or $rule['TargetBase'] -ine $Base) {
                    throw ("Действие {0}: привязка адресатов не относится к выбранному серверу и базе." -f $id)
                }
            }
            $catalog = [string]$rule['Catalog']
            $exact = [string]$rule['NameEquals']
            $contains = [string]$rule['NameContains']
            $lookup = [string]$rule['LookupName']
            if ($catalog -cnotmatch '^[\p{L}_][\p{L}\p{Nd}_]*$' -or @($exact,$contains,$lookup | Where-Object { $_ }).Count -ne 1) {
                throw ("Действие {0}: укажи Catalog и один отбор NameEquals, NameContains или LookupName в DeployActionTargets." -f $id)
            }
            if (($rule.Contains('ExpectedRef') -or $rule.Contains('Link') -or $rule.Contains('Member')) -and -not $lookup) { throw ("Действие {0}: ExpectedRef, Link и Member требуют LookupName." -f $id) }
            # ** Хлебников С.Ю. 20261203 НайтиПоНаименованию без родителя может вернуть и помеченный одноимённый элемент.
            if ($lookup) {
                if ($rule['Expectation'] -ceq 'NoDirectMember') {
                    Assert-GateNoDirectMember $Connection $member $metadata $rule $id
                    continue
                }
                $card = Get-GateTargetCard $Connection $member $metadata $rule $id
                if ($rule['Expectation'] -ceq 'BspValueAllowed') {
                    Assert-GateBspValueAllowed $Connection $member $metadata $rule $card $id
                    continue
                }
                foreach ($kind in @('Link','Member')) {
                    if ($rule.Contains($kind)) { Assert-GateTargetRelation $Connection $member $metadata $rule $card $id $kind }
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

function ConvertTo-ActionJsonString {
    param([string]$Text)
    if ($null -eq $Text) { return 'null' }
    $escaped = $Text.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
    if ($escaped -match '[\x00-\x1f]') {
        $escaped = [regex]::Replace($escaped, '[\x00-\x1f]', { param($found) '\u{0:x4}' -f [int][char]$found.Value })
    }
    return '"' + $escaped + '"'
}

function Format-ActionDependenciesJson {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Dependencies)
    if ($Dependencies.Count -eq 0) { return "{}`n" }
    $entries = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Dependencies.Keys) {
        $keyJson = ConvertTo-ActionJsonString ([string]$key)
        $deps = @($Dependencies[$key] | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
        if ($deps.Count -eq 0) {
            $entries.Add(('  {0}: []' -f $keyJson))
        }
        else {
            $items = @($deps | ForEach-Object { '    ' + (ConvertTo-ActionJsonString $_) }) -join ",`n"
            $entries.Add(("  {0}: [`n{1}`n  ]" -f $keyJson, $items))
        }
    }
    return ("{`n" + ($entries -join ",`n") + "`n}`n")
}

function ConvertTo-ArchivedActionDependencies {
    param(
        [Parameter(Mandatory)][string]$JsonText,
        [AllowEmptyCollection()][string[]]$ActiveIds = @(),
        [Parameter(Mandatory)][hashtable]$ArchivedSet
    )
    $raw = $JsonText | ConvertFrom-Json
    Assert-GateActionDependencies $raw $ActiveIds
    $remainingIds = @($ActiveIds | Where-Object { -not $ArchivedSet.ContainsKey($_) })
    $next = [ordered]@{}
    $validationObj = [pscustomobject]@{}
    foreach ($id in $remainingIds) {
        $filtered = New-Object System.Collections.Generic.List[string]
        foreach ($dep in @($raw.$id)) {
            $depText = [string]$dep
            if ($depText -cmatch '^after/(.+)$' -and $ArchivedSet.ContainsKey($Matches[1])) { continue }
            $filtered.Add($depText)
        }
        $arr = [string[]]$filtered.ToArray()
        $next[$id] = $arr
        Add-Member -InputObject $validationObj -MemberType NoteProperty -Name $id -Value $arr
    }
    Assert-GateActionDependencies $validationObj $remainingIds
    return [pscustomobject]@{
        Dependencies = $next
        RemainingIds = $remainingIds
        Json         = (Format-ActionDependenciesJson $next)
    }
}

function Invoke-ArchiveCompletedActions {
    param(
        [Parameter(Mandatory)]$Setup,
        [hashtable]$CompletedIds,
        [string]$ProdBase = '',
        [string]$DeployRunId = '',
        [int]$MaxAttempts = 4
    )
    if ($null -eq $CompletedIds -or $CompletedIds.Count -eq 0) {
        return [pscustomobject]@{ Archived = @(); Commit = ''; Remaining = @(); Skipped = $true }
    }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $head = Get-GhHead -Gh $Setup.Gh -Branch $Setup.Branch
        if (-not $head.Sha) {
            return [pscustomobject]@{ Archived = @(); Commit = ''; Remaining = @(); Skipped = $true }
        }
        $headFiles = Get-GhFiles -Gh $Setup.Gh -Commit $head.Sha
        $actionPaths = @(@($headFiles.Keys) | ForEach-Object { [string]$_ } | Where-Object { $_ -cmatch '^actions/[^/]+\.bsl$' } | Sort-Object)
        if ($actionPaths.Count -eq 0) {
            return [pscustomobject]@{ Archived = @(); Commit = ''; Remaining = @(); Skipped = $true }
        }
        $activeIds = @($actionPaths | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) })
        $toArchive = @($activeIds | Where-Object { $CompletedIds.ContainsKey($_) })
        if ($toArchive.Count -eq 0) {
            return [pscustomobject]@{ Archived = @(); Commit = ''; Remaining = $activeIds; Skipped = $true }
        }
        $archivedSet = @{}
        $changes = New-Object System.Collections.Generic.List[object]
        foreach ($id in $toArchive) {
            $archivedSet[$id] = $true
            $srcPath = 'actions/' + $id + '.bsl'
            $dstPath = 'actions/archive/' + $id + '.bsl'
            $bytes = Get-GhBlob -Gh $Setup.Gh -Sha ([string]$headFiles[$srcPath])
            $changes.Add([pscustomobject]@{ Path = $dstPath; Bytes = $bytes })
            $changes.Add([pscustomobject]@{ Path = $srcPath; Bytes = $null })
        }
        if ($headFiles.ContainsKey('actions/dependencies.json')) {
            $depsBytes = Get-GhBlob -Gh $Setup.Gh -Sha ([string]$headFiles['actions/dependencies.json'])
            $depsText = [Text.Encoding]::UTF8.GetString($depsBytes).TrimStart([char]0xFEFF)
            $updated = ConvertTo-ArchivedActionDependencies -JsonText $depsText -ActiveIds $activeIds -ArchivedSet $archivedSet
            $remaining = $updated.RemainingIds
            $newDepsBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($updated.Json)
            $changes.Add([pscustomobject]@{ Path = 'actions/dependencies.json'; Bytes = $newDepsBytes })
        }
        else {
            $remaining = @($activeIds | Where-Object { -not $archivedSet.ContainsKey($_) })
        }
        $preview = ($toArchive | Select-Object -First 3) -join ', '
        if ($toArchive.Count -gt 3) { $preview += ', ...' }
        $msgLines = New-Object System.Collections.Generic.List[string]
        $baseLabel = if ($ProdBase) { $ProdBase } else { 'рабочей базе' }
        $msgLines.Add(("Архивировать выполненные в {0} действия ({1}): {2}" -f $baseLabel, $toArchive.Count, $preview))
        $msgLines.Add('')
        foreach ($id in $toArchive) { $msgLines.Add('- ' + $id) }
        if ($DeployRunId) {
            $msgLines.Add('')
            $msgLines.Add('Выпуск: ' + $DeployRunId)
        }
        $newSha = New-GhCommit -Gh $Setup.Gh -Parent $head.Sha -Changes $changes.ToArray() -Message ($msgLines -join "`n")
        try {
            Set-GhBranch -Gh $Setup.Gh -Branch $Setup.Branch -Sha $newSha
            return [pscustomobject]@{ Archived = $toArchive; Commit = $newSha; Remaining = $remaining; Skipped = $false }
        }
        catch {
            if ($attempt -lt $MaxAttempts -and $_.Exception.Message -match '(?i)422|fast forward|not a fast forward|не перематывается вперёд') {
                Start-Sleep -Milliseconds (300 * $attempt)
                continue
            }
            throw
        }
    }
}
