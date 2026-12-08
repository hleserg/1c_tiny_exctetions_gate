#requires -Version 5.1
<#
.SYNOPSIS
    Разбор прогона гейта: где и какая ошибка, почему и что делать. Только по файлам папки прогона, без 1С.

.DESCRIPTION
    .\report.cmd runs\20261117-021500
        Разобрать прогон и записать report.txt и junit.xml в его папку. Гейт вызывает разбор сам после вердикта.

    Что разбирается:
    - шаги, которые не прошли: загрузка, обновление БД, вход, самопроверка - причина по тексту лога;
    - новые записи проверок конфигуратором: группы по модулю и виду ошибки, номера строк, режимы проверки,
      сверка с самопроверкой (подтверждена ли ошибка в настоящем сеансе), встречалась ли запись раньше;
    - новые записи самопроверки: группы по месту ошибки и причине;
    - что исправлено относительно эталона;
    - какие расширения изменились в базе между самопроверками до и после загрузки;
    - шаги, которые шли заметно дольше, чем в прежних прогонах.

.NOTES
    Версия 00000000.000000.
#>
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$RunDir,

    [switch]$Quiet
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
# При сбое показать место: строку, её текст и стек (и отдельным запуском report.cmd, и из гейта).
trap {
    Write-Host ("Сбой разбора: {0}" -f $_.Exception.Message) -ForegroundColor Red
    if ($null -ne $_.InvocationInfo) { Write-Host ("  строка {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, ([string]$_.InvocationInfo.Line).Trim()) -ForegroundColor Red }
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    break
}

. (Join-Path $PSScriptRoot 'operation-report.ps1')
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
if (-not [System.IO.Path]::IsPathRooted($RunDir)) { $RunDir = Join-Path $PSScriptRoot $RunDir }
$RunDir = $RunDir.TrimEnd('\', '/')
if (-not (Test-Path -LiteralPath (Join-Path $RunDir 'verdict.json'))) { throw "В папке $RunDir нет verdict.json. Проверь, что выбрана папка нужного прогона. Если он прервался до вердикта, открой run.log и steps.jsonl этой папки." }

# Клиентские методы платформы: в режимах «Сервер» и «Внешнее соединение» их нет.
$ClientOnly = @('ОткрытьФорму', 'ОткрытьФормуМодально', 'ПолучитьФорму', 'ПоказатьОповещениеПользователя', 'ПоказатьПредупреждение',
    'Предупреждение', 'ПоказатьВопрос', 'Вопрос', 'ПоказатьЗначение', 'ОткрытьЗначение', 'ПоказатьВводЗначения',
    'ПоказатьВводСтроки', 'ПоказатьВводЧисла', 'ПоказатьВводДаты', 'Состояние', 'ПодключитьОбработчикОжидания',
    'ОтключитьОбработчикОжидания', 'ОповеститьОбИзменении', 'Оповестить', 'НачатьПомещениеФайла', 'ЗапуститьПриложение',
    'ОткрытьСправку', 'ПерейтиПоНавигационнойСсылке', 'ПолучитьОкна', 'АктивноеОкно')

#region Чтение файлов

function Read-TextLines {
    # Лог 1С бывает и в UTF-8, и в cp1251.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -eq 0) { return @() }
    $text = $null
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $text = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    else {
        try {
            $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
            $text = $strictUtf8.GetString($bytes)
        }
        catch {
            $text = [System.Text.Encoding]::GetEncoding(1251).GetString($bytes)
        }
    }
    return @($text -split "`r?`n")
}

function Read-RecordSet {
    param([string]$Path)
    return @(Read-TextLines $Path | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_.Trim().Length -gt 0 })
}

function Read-InfoValues {
    # Файл «ключ=значение», ключ может повторяться (ext=). Возвращает значения одного ключа.
    param([string]$Path, [string]$Key)
    $values = New-Object System.Collections.Generic.List[string]
    foreach ($line in @(Read-TextLines $Path)) {
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith($Key + '=', [System.StringComparison]::Ordinal)) { $values.Add($clean.Substring($Key.Length + 1)) }
    }
    return $values.ToArray()
}

function Get-JsonProperty {
    param($Object, [string]$Name, $Default = '')
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Format-SelfCheckText {
    # То же, что в run.ps1: убирает то, что меняется от прогона к прогону само по себе.
    param([string]$Text)
    $result = [regex]::Replace($Text, '\(\d+(\s*,\s*\d+)?\)\}', '()}')
    $result = [regex]::Replace($result, '\d+ мс', 'N мс')
    $result = [regex]::Replace($result, '\d{8}\.\d{6}', '<сборка>')
    $result = [regex]::Replace($result, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>')
    $result = [regex]::Replace($result, '\d{1,2}\.\d{1,2}\.\d{4}(\s+\d{1,2}:\d{2}(:\d{2})?)?', '<дата>')
    $result = [regex]::Replace($result, '\d{1,2}:\d{2}:\d{2}', '<время>')
    $result = [regex]::Replace($result, '\b\d+\b', 'N')
    return $result
}

function Get-CheckRecordLines {
    # Записи лога проверки (как в run.ps1) и номера строк модуля по каждой записи.
    param([string[]]$Lines)
    $where = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    $count = 0
    if ($null -ne $Lines) { $count = $Lines.Length }
    $index = 0
    while ($index -lt $count) {
        $line = $Lines[$index]
        $index++
        if ($null -eq $line) { continue }
        $record = $line.Trim().Trim([char]0xFEFF)
        if ($record.Length -eq 0) { continue }
        $position = ''
        if ($record.StartsWith('{')) {
            $found = [regex]::Match($record, '\((\d+)\s*,\s*\d+\)\}')
            if ($found.Success) { $position = $found.Groups[1].Value }
            $record = $record -replace '\(\d+\s*,\s*\d+\)\}', '()}'
            if ($index -lt $count -and $null -ne $Lines[$index] -and $Lines[$index].Contains('<<?>>')) {
                $record = $record + ' :: ' + $Lines[$index].Trim()
                $index++
            }
        }
        else {
            $record = $record -replace '^(\S+) \([^)]*\): ', '$1: '
        }
        if (-not $where.ContainsKey($record)) { $where[$record] = New-Object System.Collections.Generic.List[int] }
        if ($position -and -not $where[$record].Contains([int]$position)) { $where[$record].Add([int]$position) }
    }
    return ,$where
}

#endregion

#region Разбор записей

$KindTitle = @{
    var = 'Переменная не определена'; method = 'Метод не найден'; client = 'Клиентский метод в серверном режиме'
    type = 'Тип не определён'; syntax = 'Синтаксическая ошибка'; compile = 'Ошибка компиляции'
    maybe = 'Возможно ошибочное обращение'; refs = 'Неразрешимые ссылки'; annot = 'Перехват метода, которого нет'; other = 'Прочее'
}
$CheckWhy = @{
    var     = 'Имя «{0}» компилятор не нашёл. Обычно это реквизит или объект, который модуль использует, а расширение не заимствовало; реже опечатка или реквизит, удалённый из комплекта.'
    method  = 'Метода «{0}» нет там, откуда его вызывают: удалён, переименован, не помечен Экспорт или живёт в другом расширении, которого при проверке нет.'
    client  = '«{0}» - клиентский метод, а модуль проверялся в режиме «{1}». У общего модуля стоят лишние флажки («Внешнее соединение», «Сервер») или вызов стоит вне &НаКлиенте.'
    type    = 'Тип «{0}» не найден: объект не заимствован, удалён или назван иначе.'
    syntax  = 'Синтаксическая ошибка: модуль не скомпилируется ни в каком режиме.'
    compile = 'Ошибка компиляции.'
    maybe   = 'Имени нет среди метаданных, которые видит расширение. Если объект есть в типовой, а расширение его просто не заимствовало, в сеансе всё работает (ложная тревога). Если объекта нет вовсе - в сеансе будет ошибка.'
    refs    = 'В форме есть ссылки на {0}, которых нет в базе: объект удалён, не заимствован или форма скопирована из другой конфигурации.'
    annot   = 'Перехват в «{2}» ссылается на метод «{0}», которого нет в расширяемом модуле: после обновления типовой его переименовали или удалили, либо расширение написано под другую версию. Перехват не сработает, расширение может не примениться.'
    other   = 'Запись незнакомого вида: разбор её не классифицирует.'
}
$CheckTodo = @{
    var     = 'Найти «{0}» в модуле: если это реквизит типового объекта - заимствовать его в расширение; если свой - проверить, что он есть в комплекте; если опечатка - исправить.'
    method  = 'Найти, где объявлен «{0}». Если в типовой - сверить с её версией; если в своём модуле - проверить Экспорт и имя.'
    client  = 'В свойствах общего модуля оставить только «Клиент (управляемое приложение)», либо вынести вызов в клиентскую процедуру.'
    type    = 'Проверить имя типа и состав расширения.'
    syntax  = 'Исправить код по строке из лога.'
    compile = 'Открыть модуль на указанной строке.'
    maybe   = 'Проверить, есть ли имя в базе. Есть - можно принять в эталон. Нет - исправить имя или добавить объект.'
    refs    = 'Открыть форму в конфигураторе: такие реквизиты и элементы подсвечены. Убрать или поправить ссылки.'
    annot   = 'Найти «{0}» в типовой текущей версии; если переименован - поправить аннотацию, если удалён - переписать перехват.'
    other   = 'Посмотреть строку в логе шага.'
}

function ConvertFrom-CheckRecord {
    param([string]$Record)
    $result = [ordered]@{ Ext = ''; Place = ''; Kind = 'other'; Name = ''; Mode = ''; Red = $true }
    $found = [regex]::Match($Record, '^\{(\S+) (.+?)\(\)\}: (.*?)(?: :: (.*))?$')
    if ($found.Success) {
        $message = $found.Groups[3].Value
        $code = $found.Groups[4].Value
        $result.Ext = $found.Groups[1].Value
        $result.Place = $found.Groups[2].Value
        $modeMatch = [regex]::Match($code, '\(Проверка: ([^)]+)\)\s*$')
        if ($modeMatch.Success) { $result.Mode = $modeMatch.Groups[1].Value }
        $nameMatch = [regex]::Match($message, '\(([^()]+)\)\s*$')
        if ($nameMatch.Success) { $result.Name = $nameMatch.Groups[1].Value }
        if ($message.StartsWith('Переменная не определена')) { $result.Kind = 'var' }
        elseif ($message.StartsWith('Процедура или функция с указанным именем не определена')) {
            if (($ClientOnly -contains $result.Name) -and ($result.Mode -eq 'Сервер' -or $result.Mode -eq 'Внешнее соединение')) { $result.Kind = 'client' }
            else { $result.Kind = 'method' }
        }
        elseif ($message.StartsWith('Тип не определен')) { $result.Kind = 'type' }
        elseif ($message.StartsWith('Ожидается') -or $message.Contains('Синтаксическая')) { $result.Kind = 'syntax' }
        else { $result.Kind = 'compile' }
        return [pscustomobject]$result
    }
    $found = [regex]::Match($Record, '^(\S+)(?: (\S+))? Возможно ошибочн(?:ое|ый|ая) (свойство|параметр|метод): "?([^"]*)"?$')
    if ($found.Success) {
        if ($found.Groups[2].Success) { $result.Ext = $found.Groups[1].Value; $result.Place = $found.Groups[2].Value }
        else { $result.Place = $found.Groups[1].Value }
        $result.Kind = 'maybe'; $result.Name = $found.Groups[4].Value; $result.Mode = $found.Groups[3].Value; $result.Red = $false
        return [pscustomobject]$result
    }
    $found = [regex]::Match($Record, '^(\S+) Неразрешимые ссылки на (.+?) \((\d+)\)$')
    if ($found.Success) {
        $result.Place = $found.Groups[1].Value; $result.Kind = 'refs'; $result.Name = $found.Groups[2].Value; $result.Mode = $found.Groups[3].Value
        return [pscustomobject]$result
    }
    $found = [regex]::Match($Record, '^(\S+): Не найден метод "([^"]+)", указанный в аннотации метода "([^"]+)"')
    if ($found.Success) {
        $result.Ext = $found.Groups[1].Value; $result.Place = $found.Groups[3].Value; $result.Kind = 'annot'; $result.Name = $found.Groups[2].Value
        return [pscustomobject]$result
    }
    $found = [regex]::Match($Record, '^(\S+): (.*)$')
    if ($found.Success) { $result.Ext = $found.Groups[1].Value }
    return [pscustomobject]$result
}

function Get-CompileKey {
    # Модуль из лога проверки -> ключ задания компиляции в самопроверке.
    param([string]$Place)
    $parts = $Place.Split('.')
    if ($parts.Length -ge 2 -and $parts[0] -eq 'ОбщийМодуль') { return 'ОбщийМодуль|' + $parts[1] }
    if ($parts.Length -ge 2) { return 'Объект|' + $parts[0] + '.' + $parts[1] }
    return ''
}

$SelfCheckCauses = @(
    @{ Pattern = 'задание не завершилось'; Cause = 'hang' },
    @{ Pattern = 'Конфликт блокировок|максимальное время ожидания'; Cause = 'lock' },
    @{ Pattern = 'Поле объекта не обнаружено \(([^)]+)\)'; Cause = 'field' },
    @{ Pattern = 'Переменная не определена \(([^)]+)\)'; Cause = 'var' },
    @{ Pattern = 'Таблица не найдена "([^"]+)"'; Cause = 'table' },
    @{ Pattern = 'Синтаксическая ошибка'; Cause = 'query' },
    @{ Pattern = 'Недостаточно прав|Нарушение прав доступа'; Cause = 'rights' },
    @{ Pattern = 'Значение не является значением объектного типа \(([^)]+)\)'; Cause = 'undef' },
    @{ Pattern = 'Метод объекта не обнаружен \(([^)]+)\)'; Cause = 'objmethod' },
    @{ Pattern = 'не определен[аоы]? \(([^)]+)\)'; Cause = 'method' }
)
$SelfCheckWhy = @{
    hang      = 'Клиент 1С завис или закрылся на этом задании.'
    lock      = 'Конфликт блокировок: документ держал другой сеанс. Это не дефект комплекта, а помеха.'
    field     = 'У объекта нет реквизита «{0}»: код обращается к реквизиту, которого нет в базе или который не заимствован.'
    var       = 'Модуль не компилируется в настоящем сеансе: имя «{0}» не определено.'
    table     = 'Запрос обращается к таблице «{0}», которой нет в базе.'
    query     = 'Синтаксическая ошибка в тексте запроса (часто - значение перечисления или поле, которого нет).'
    rights    = 'Не хватает прав.'
    undef     = 'Обращение к «{0}» у значения Неопределено: не заполнена ссылка или не найден объект.'
    objmethod = 'У объекта нет метода «{0}».'
    method    = 'Не найден метод или переменная «{0}».'
    other     = ''
}
$SelfCheckTodo = @{
    hang      = 'Снимки окон клиента - в selfcheck-after\tryN\ (client_windows.txt, png). Окно с ошибкой - настоящая находка; долгое проведение - поднять SelfCheckStallMin или добавить вид документа в SelfCheckSkipDocs.'
    lock      = 'Проверить, что в erp_temp никто не работал и не висят старые сеансы, и повторить прогон.'
    field     = 'Проверить реквизит «{0}» в комплекте и в базе.'
    var       = 'Исправить модуль: это не ложная тревога.'
    table     = 'Исправить текст запроса.'
    query     = 'Исправить текст запроса.'
    rights    = 'Проверить роли на новые объекты (регламент: Чтение и ДобавлениеИзменение).'
    undef     = 'Проверить заполнение перед обращением.'
    objmethod = 'Проверить модуль объекта и экспорт метода.'
    method    = 'Проверить модуль по месту ошибки.'
    other     = 'Подробности - в журнале selfcheck-after.journal.txt.'
}

function ConvertFrom-SelfCheckRecord {
    param([string]$Record)
    $found = [regex]::Match($Record, '^\[(\S+)\] (.*?) :: (.*)$')
    if (-not $found.Success) { return $null }
    $key = $found.Groups[2].Value
    $text = $found.Groups[3].Value
    $location = ''
    $locationMatch = [regex]::Match($text, '\{([^}]*)\}')
    if ($locationMatch.Success -and $locationMatch.Groups[1].Value.Trim('(', ')').Length -gt 0) {
        $location = $locationMatch.Groups[1].Value -replace '\(\)$', ''
    }
    $cause = 'other'
    $name = ''
    foreach ($rule in $SelfCheckCauses) {
        $match = [regex]::Match($text, $rule.Pattern)
        if ($match.Success) {
            $cause = $rule.Cause
            if ($match.Groups.Count -gt 1) { $name = $match.Groups[1].Value }
            break
        }
    }
    $step = $key
    $object = ''
    $slash = $key.IndexOf('/')
    if ($slash -ge 0) { $step = $key.Substring(0, $slash); $object = $key.Substring($slash + 1) }
    return [pscustomobject]@{ Kind = $found.Groups[1].Value; Key = $key; Step = $step; Object = $object; Text = $text; Location = $location; Cause = $cause; Name = $name }
}

function Get-EarlierRuns {
    # Папки прогонов раньше этого, по имени.
    $me = Split-Path -Leaf $RunDir
    $parent = Split-Path -Parent $RunDir
    return @(Get-ChildItem -LiteralPath $parent -Directory | Where-Object { [string]::CompareOrdinal($_.Name, $me) -lt 0 } | Sort-Object Name)
}

function Get-SeenBefore {
    # В каких прежних прогонах запись уже была новой.
    param([string]$Record, [string]$FileName)
    $hits = New-Object System.Collections.Generic.List[string]
    foreach ($dir in $script:EarlierRuns) {
        $path = Join-Path $dir.FullName $FileName
        if (-not (Test-Path -LiteralPath $path)) { continue }
        if (@(Read-RecordSet $path) -contains $Record) { $hits.Add($dir.Name) }
    }
    return $hits.ToArray()
}

function Format-Short {
    param([string]$Text, [int]$Max = 220)
    $Text = Protect-GateReportText $Text
    if ($Text.Length -gt $Max) { return $Text.Substring(0, $Max) + '...' }
    return $Text
}

#endregion

#region Разбор

function ConvertTo-JUnitText {
    # Управляющие символы из консольного лога недопустимы в XML 1.0.
    param([string]$Value)
    return ((Protect-GateReportText $Value) -replace '[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]', [string][char]0xFFFD)
}

function Get-JUnitCases {
    param($Step, [string]$Directory)
    $name = [string](Get-JsonProperty $Step 'name' '')
    $status = [string](Get-JsonProperty $Step 'status' '')
    $logLeaf = ([string](Get-JsonProperty $Step 'log' '') -split '[\\/]')[-1]
    $kind = ''
    $current = ''
    $changes = ''
    if ($name -eq 'Правила обмена') {
        $kind = 'exchange'; $current = 'exchange-rules.txt'; $changes = 'exchange-rules.new.txt'
    } elseif ($name -eq 'Самопроверка' -or $name.StartsWith('Самопроверка после')) {
        $kind = 'self'; $current = 'selfcheck-after.norm.txt'; $changes = 'selfcheck-after.new.txt'
    } elseif ($name.StartsWith('Самопроверка до загрузки') -or $name.StartsWith('Самопроверка группы')) {
        if ($logLeaf -match '^(selfcheck-[^.]*)\.journal\.txt$') {
            $kind = 'capture'; $current = $Matches[1] + '.norm.txt'
        }
    } elseif ($logLeaf -match '^(check(?:config|modules|canapply)[^.]*)\.log$') {
        $kind = 'check'; $current = $Matches[1] + '.norm.txt'; $changes = $Matches[1] + '.new.txt'
    }
    $rows = New-Object System.Collections.Generic.List[object]
    if ($current) {
        $dir = $Directory
        $from = [string](Get-JsonProperty $Step 'from' '')
        if ($from -match '^\d{8}-\d{6}$' -and -not (Test-Path -LiteralPath (Join-Path $dir $current))) {
            $dir = Join-Path (Split-Path -Parent $Directory) $from
        }
        $new = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        if ($changes) { foreach ($record in @(Read-RecordSet (Join-Path $dir $changes))) { [void]$new.Add($record) } }
        $detail = [string](Get-JsonProperty $Step 'detail' '')
        $noReference = $kind -eq 'check' -and $detail.Contains('эталона нет')
        foreach ($record in @(Read-RecordSet (Join-Path $dir $current))) {
            $result = 'OK'; $note = ''
            if ($kind -eq 'capture') {
                $note = 'Запись самопроверки без сравнения с эталоном'
            } elseif ($noReference) {
                $result = $status; $note = 'Эталона нет'
            } elseif ($new.Contains($record)) {
                if ($kind -eq 'check') {
                    # Ключи тяжести из Get-RecordKind (run.ps1) шире шаблонов пояснений в report.txt.
                    $blocking = $record.StartsWith('{') -or $record.Contains('Неразрешимые ссылки') -or
                        (-not $record.Contains('Возможно ошибочн') -and -not $record.Contains('Отсутствует обработчик'))
                    $result = 'WARN'
                    if ($blocking -and $status -eq 'FAIL') { $result = 'FAIL' }
                } elseif ($status -eq 'FAIL' -and $record.StartsWith('[ОШИБКА]')) {
                    $result = 'FAIL'
                } else {
                    $result = 'WARN'
                }
                $note = 'Новая запись'
            } elseif ($record.StartsWith('[ОШИБКА]') -or $record.StartsWith('[ВНИМАНИЕ]') -or
                      $record.StartsWith('[ПРОПУСК]') -or $kind -eq 'check') {
                $note = 'Учтено в эталоне'
            }
            # При первом снятии эталона gate допускает отдельные записи: шаг бывает OK или WARN.
            if ($status -eq 'OK' -and $result -ne 'OK') { $result = 'OK' }
            $rows.Add([pscustomobject]@{ Name = $record; Status = $result; Note = $note })
        }
    }
    # Например, шаг мог упасть при запуске конфигуратора или получить предупреждение о смене снимка.
    $represented = @($rows | Where-Object { $_.Status -eq $status -or ($status -eq 'SKIP' -and $_.Status -eq 'WARN') }).Count -gt 0
    if ($rows.Count -eq 0 -or ($status -ne 'OK' -and -not $represented)) {
        $rows.Add([pscustomobject]@{ Name = $name; Status = $status; Note = [string](Get-JsonProperty $Step 'detail' '') })
    }
    return $rows.ToArray()
}

function Write-GateJUnit {
    param([string]$Directory, [string]$Run, [object[]]$Checks)
    $doc = New-Object System.Xml.XmlDocument
    $top = $doc.CreateElement('testsuites')
    [void]$doc.AppendChild($top)
    $top.SetAttribute('name', (ConvertTo-JUnitText $Run))
    $total = 0; $failures = 0; $skipped = 0; $seconds = 0
    foreach ($step in $Checks) {
        $title = ConvertTo-JUnitText ([string](Get-JsonProperty $step 'name' ''))
        $duration = [int](Get-JsonProperty $step 'seconds' 0)
        $suite = $doc.CreateElement('testsuite')
        [void]$top.AppendChild($suite)
        $suite.SetAttribute('name', $title)
        $suite.SetAttribute('time', [string]$duration)
        $cases = @(Get-JUnitCases $step $Directory)
        $bad = 0; $missed = 0
        foreach ($item in $cases) {
            $test = $doc.CreateElement('testcase')
            [void]$suite.AppendChild($test)
            $test.SetAttribute('classname', $title)
            $test.SetAttribute('name', (ConvertTo-JUnitText $item.Name))
            $tag = ''
            if ($item.Status -eq 'FAIL') { $tag = 'failure'; $bad++ }
            elseif ($item.Status -in @('WARN', 'SKIP')) { $tag = 'skipped'; $missed++ }
            elseif ($item.Note) { $tag = 'system-out' }
            if ($tag) {
                $entry = $doc.CreateElement($tag)
                $entry.InnerText = ConvertTo-JUnitText $item.Note
                [void]$test.AppendChild($entry)
            }
        }
        $suite.SetAttribute('tests', [string]$cases.Count)
        $suite.SetAttribute('failures', [string]$bad)
        $suite.SetAttribute('skipped', [string]$missed)
        $total += $cases.Count; $failures += $bad; $skipped += $missed; $seconds += $duration
    }
    $top.SetAttribute('tests', [string]$total)
    $top.SetAttribute('failures', [string]$failures)
    $top.SetAttribute('skipped', [string]$skipped)
    $top.SetAttribute('time', [string]$seconds)
    $path = Join-Path $Directory 'junit.xml'
    $temp = $path + '.' + [guid]::NewGuid() + '.tmp'
    try {
        $doc.Save($temp)
        Move-Item -LiteralPath $temp -Destination $path -Force
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
}

$verdictFile = Join-Path $RunDir 'verdict.json'
try { $meta = Get-Content -LiteralPath $verdictFile -Raw -Encoding UTF8 | ConvertFrom-Json }
catch { throw ("Не удалось прочитать вердикт из {0}. Для архивного прогона проверь, что файл скопирован целиком. Причина: {1}" -f $verdictFile, $_.Exception.Message) }
$runId = [string](Get-JsonProperty $meta 'runId' (Split-Path -Leaf $RunDir))
$baseKey = [string](Get-JsonProperty $meta 'baseKey' '')
$kitText = [string](Get-JsonProperty $meta 'kit' '')
$steps = @(Get-JsonProperty $meta 'steps' @())
$kitItems = @(Get-JsonProperty $meta 'kitItems' @())
$kitDecision = [string](Get-JsonProperty $meta 'kitDecision' '')
# Продолжение прогона с упавшего шага: шаги раньше взяты готовыми из прежних прогонов (у шага - from).
$resumeMeta = Get-JsonProperty $meta 'resume' $null
$script:EarlierRuns = @(Get-EarlierRuns)

$referenceDir = Join-Path $RunDir 'reference'
$referenceNote = ''
if (-not (Test-Path -LiteralPath $referenceDir)) {
    $baselineName = $baseKey
    if (-not $baselineName) { $baselineName = '_' }
    $referenceDir = Join-Path (Join-Path (Split-Path -Parent (Split-Path -Parent $RunDir)) 'baseline') $baselineName
    $referenceNote = 'В папке нет копии эталона. Отчёт использует сохранённые разницы прогона. Если разница не сохранена, для сравнения берётся доступный локальный эталон базы.'
}

$summary = New-Object System.Collections.Generic.List[string]
$body = New-Object System.Collections.Generic.List[string]
$afterRecords = @(Read-RecordSet (Join-Path $RunDir 'selfcheck-after.norm.txt'))
$newSelfCheck = @(Read-RecordSet (Join-Path $RunDir 'selfcheck-after.new.txt'))
$selfCheckErrorText = (@($newSelfCheck | Where-Object { $_.StartsWith('[ОШИБКА]') }) -join "`n")
$checkNames = New-Object System.Collections.Generic.List[string]

# Сначала разницы, затем остальные результаты: одному ключу соответствует одна запись разбора.
$unitResults = @(Read-RecordSet (Join-Path $RunDir 'unittests.txt'))
$unitFailures = [ordered]@{}
foreach ($source in @('new', 'changed', 'current')) {
    $rows = $unitResults
    if ($source -ne 'current') { $rows = @(Read-RecordSet (Join-Path $RunDir ("unittests.{0}.txt" -f $source))) }
    foreach ($row in $rows) {
        $parts = $row.Split("`t")
        if ($parts.Length -lt 2 -or $parts[0] -notin @('FAIL', 'ERROR') -or $unitFailures.Contains($parts[1])) { continue }
        if ($source -eq 'changed' -and $parts.Length -lt 4) { continue }
        $unitFailures[$parts[1]] = [pscustomobject]@{ Source = $source; Parts = $parts }
    }
}
$unitPassed = $false

function Resolve-StepLogPath {
    param([string]$RunDir, [string]$LogPath)
    if (-not $LogPath) { return '' }
    $runFull = [System.IO.Path]::GetFullPath($RunDir).TrimEnd('\', '/')
    $runName = Split-Path -Leaf $runFull
    $norm = $LogPath.Replace('/', '\')
    $candidates = New-Object System.Collections.Generic.List[string]
    $marker = '\' + $runName + '\'
    $idx = $norm.LastIndexOf($marker, [System.StringComparison]::OrdinalIgnoreCase)
    if ($idx -ge 0) {
        $rel = $norm.Substring($idx + $marker.Length).TrimStart('\')
        if ($rel -and -not ($rel -match '(^|\\)\.\.(\\|$)')) {
            $candidates.Add((Join-Path $runFull $rel))
        }
    }
    if (-not [System.IO.Path]::IsPathRooted($norm) -and -not ($norm -match '(^|\\)\.\.(\\|$)')) {
        $candidates.Add((Join-Path $runFull $norm))
    }
    $candidates.Add((Join-Path $runFull (Split-Path -Leaf $norm)))
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $candidates[0]
}

# Шаги, которые не прошли и не разбираются ниже по своим записям.
foreach ($step in $steps) {
    $status = [string](Get-JsonProperty $step 'status' '')
    $name = [string](Get-JsonProperty $step 'name' '')
    $detail = [string](Get-JsonProperty $step 'detail' '')
    if ($name -eq 'Модульные тесты' -and $unitFailures.Count) {
        $unitPassed = $status -eq 'OK'
        if ($status -in @('FAIL', 'WARN')) {
            $mark = 'ЖЁЛТ'
            if ($status -eq 'FAIL') { $mark = 'КРАСН' }
            # В detail за счётчиками следует пример ошибки. Все причины с именами перечислены ниже.
            $counts = ($detail -split '\r?\n|\. Новые падения в unittests\.new\.txt:', 2)[0]
            $summary.Add(('[{0}] {1}: {2}' -f $mark, $name, $counts))
            continue
        }
    }
    if ($status -eq 'OK' -or $status -eq '') { continue }
    $isCompared = ($name.StartsWith('Проверка') -or $name.StartsWith('Синтаксический') -or $name.StartsWith('Самопроверка после') -or $name -eq 'Самопроверка')
    if ($isCompared -and ($detail.Contains('новых') -or $detail.Contains('эталона нет'))) { continue }
    if ($status -eq 'SKIP') {
        $summary.Add(("[ПРОП] {0}: {1}" -f $name, $detail))
        continue
    }

    $logTail = ''
    $logPath = [string](Get-JsonProperty $step 'log' '')
    if ($logPath) {
        $localLog = Resolve-StepLogPath -RunDir $RunDir -LogPath $logPath
        $tailLines = @(Read-TextLines $localLog | Where-Object { $_.Trim().Length -gt 0 } | ForEach-Object { $_.Trim().TrimStart([char]0xFEFF) })
        $tailLimit = if ($name -eq 'Модульные тесты') { 5 } else { 3 }
        if ($tailLines.Count -gt 0) { $logTail = (@($tailLines | Select-Object -Last $tailLimit) -join ' | ') }
    }
    $why = $detail
    $todo = ''
    $lock = [regex]::Match($logTail, 'компьютер: ([^,]+), сеанс ?: ?(\d+), начат: ([^,]+), приложение: (.+)$')
    if ($name -like '*Обновить конфигурацию БД*' -and ($detail + $logTail).Contains('исключительной блокировки')) {
        $why = 'Для обновления конфигурации БД нужен монопольный доступ к базе, а в ней были другие сеансы.'
        if ($lock.Success) {
            $why += (" Мешал сеанс {0} ({1}, компьютер {2}, начат {3})." -f $lock.Groups[2].Value, $lock.Groups[4].Value.Trim(), $lock.Groups[1].Value, $lock.Groups[3].Value.Trim())
            if ($lock.Groups[4].Value.Contains('Фонов')) {
                $why += ' Проверь, какое фоновое задание занимало базу в это время.'
            }
        }
        $todo = 'Сверь текущую версию расширения и список сеансов тестовой базы. Повтори обновление, когда освободится монопольный доступ.'
        $blockersAt = $detail.IndexOf('. Мешали: ')
        if ($blockersAt -ge 0) { $why += (' Опрос сеансов после отказа: ' + $detail.Substring($blockersAt + 10) + '.') }
    }
    elseif (($detail + $logTail) -match 'Начало сеанса .*запрещено|сеансов .*заблокирован|Установлена блокировка') {
        $why = '1С сообщила о блокировке начала сеансов.'
        $todo = 'Сверь выбранную тестовую базу, период блокировки и настройку UnlockCode. Повтори вход с согласованным кодом или после окончания блокировки.'
    }
    elseif ($detail.Contains('открыт в другом сеансе') -or $logTail.Contains('уже открыта Конфигуратором')) {
        $why = 'Тестовая база была открыта в другом конфигураторе.'
        $todo = 'Сверь компьютер и сеанс в журнале шага. После закрытия конфигуратора повтори прогон.'
    }
    elseif ($detail -like 'таймаут, процесс снят*') {
        # Старые прогоны сохраняли только эту короткую причину.
        $todo = 'Сверь последнюю запись журнала и длительность предыдущих прогонов перед изменением таймаута.'
    }
    elseif ($name.StartsWith('Канареечный вход') -and ($detail + $logTail).Contains('NOT_APPLIED')) {
        $why = 'Проверка входа обнаружила расширение, которое не применилось в сеансе.'
        $todo = 'Открой шаг «Проверка применимости» и найди ошибку расширения в журнале регистрации за время входа.'
    }
    elseif ($name.StartsWith('Загрузить ') -and $logTail -match 'не является.*расширени|[Нн]еверный формат.*(?:расширени|файла)') {
        $why = 'Файл комплекта не читается как расширение: битый файл или выгрузка конфигурации вместо расширения.'
        $todo = 'Попросить выгрузку заново (Конфигурация - Расширения конфигурации - Сохранить в файл).'
    }
    elseif ($name.StartsWith('Самопроверка')) {
        $todo = 'Подробности - в selfcheck-*\tryN\ (started.txt, result.txt, снимки окон).'
    }

    $mark = 'ЖЁЛТ'
    if ($status -eq 'FAIL') { $mark = 'КРАСН' }
    $summary.Add(("[{0}] {1}: {2}" -f $mark, $name, ((Protect-GateReportText $why).Split('.')[0])))
    $body.Add(("== {0} ({1})" -f $name, $status))
    $body.Add(('   Почему: ' + $why))
    if ($why -ne $detail -and $detail) { $body.Add(('   Сообщение шага: ' + $detail)) }
    if ($todo) { $body.Add(('   Что делать: ' + $todo)) }
    if ($logPath) { $body.Add(('   Файл шага: ' + $logPath)) }
    if ($logTail -and -not $detail.Contains($logTail)) { $body.Add(('   Последние строки журнала: ' + $logTail)) }
    $body.Add('')
}

# Проверки конфигуратором.
$comparedSomething = $false
foreach ($logFile in @(Get-ChildItem -LiteralPath $RunDir -Filter 'check*.log' -File | Sort-Object Name)) {
    $fileKey = $logFile.BaseName
    $newRecords = @(Read-RecordSet (Join-Path $RunDir ($fileKey + '.new.txt')))
    $currentRecords = @(Read-RecordSet (Join-Path $RunDir ($fileKey + '.norm.txt')))
    $referenceRecords = @(Read-RecordSet (Join-Path $referenceDir ($fileKey + '.norm.txt')))
    $currentPath = Join-Path $RunDir ($fileKey + '.norm.txt')
    if (-not (Test-Path -LiteralPath $currentPath -PathType Leaf)) { continue }
    $missingPath = Join-Path $RunDir ($fileKey + '.missing.txt')
    $missing = @(Read-RecordSet $missingPath)
    if (-not (Test-Path -LiteralPath $missingPath) -and $referenceRecords.Count -gt 0) {
        $currentSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($record in $currentRecords) { [void]$currentSet.Add($record) }
        $missing = @($referenceRecords | Where-Object { -not $currentSet.Contains($_) })
    }
    if ($newRecords.Count -eq 0 -and $missing.Count -eq 0) { continue }
    $comparedSomething = $true

    $stepTitle = $fileKey
    if ($fileKey.StartsWith('checkconfig')) { $stepTitle = 'Проверка конфигурации' }
    elseif ($fileKey.StartsWith('checkcanapply')) { $stepTitle = 'Проверка применимости' }
    elseif ($fileKey.StartsWith('checkmodules')) { $stepTitle = 'Синтаксический контроль' }
    $underscore = $fileKey.IndexOf('_')
    if ($underscore -gt 0 -and -not $fileKey.StartsWith('checkcanapply')) { $stepTitle += (' ({0})' -f $fileKey.Substring($underscore + 1)) }

    $where = Get-CheckRecordLines @(Read-TextLines $logFile.FullName)
    $filtered = @($missing | Where-Object { $where.ContainsKey($_) })
    $gone = @($missing | Where-Object { -not $where.ContainsKey($_) })
    $parsed = @($newRecords | ForEach-Object { [pscustomobject]@{ Record = $_; Info = (ConvertFrom-CheckRecord $_) } })
    $redCount = @($parsed | Where-Object { $_.Info.Red }).Count
    $body.Add(("== {0}: новых {1} (блокирующих {2}), больше нет в журнале {3}, исключено фильтром {4}" -f $stepTitle, $newRecords.Count, $redCount, $gone.Count, $filtered.Count))
    if ($filtered.Count -gt 0) {
        $summary.Add(("[ИНФО] {0}: фильтр исключил {1} замечаний эталона. Они остались в {2}." -f $stepTitle, $filtered.Count, $logFile.Name))
        foreach ($record in $filtered) { $body.Add(('     Исключено фильтром: ' + $record)) }
    }
    if ($newRecords.Count -gt 0) {
        $mark = 'ЖЁЛТ'
        if ($redCount -gt 0) { $mark = 'КРАСН' }
        $summary.Add(("[{0}] {1}: новых замечаний {2}, блокирующих {3}" -f $mark, $stepTitle, $newRecords.Count, $redCount))
    }

    # Группы: расширение + модуль + вид + имя. «Возможно ошибочное» сводится по имени.
    $groups = [ordered]@{}
    $maybe = @{}
    foreach ($item in @($parsed | Sort-Object { -not $_.Info.Red }, { $_.Info.Ext }, { $_.Info.Place }, { $_.Info.Kind }, { $_.Info.Name })) {
        $info = $item.Info
        $place = ("{0} {1}" -f $info.Ext, $info.Place).Trim()
        if ($info.Kind -eq 'maybe') {
            if (-not $maybe.ContainsKey($info.Name)) { $maybe[$info.Name] = New-Object System.Collections.Generic.List[string] }
            if (-not $maybe[$info.Name].Contains($place)) { $maybe[$info.Name].Add($place) }
            continue
        }
        $groupKey = "{0}`t{1}`t{2}" -f $place, $info.Kind, $info.Name
        if (-not $groups.Contains($groupKey)) { $groups[$groupKey] = New-Object System.Collections.Generic.List[object] }
        $groups[$groupKey].Add($item)
    }

    $number = 0
    foreach ($groupKey in @($groups.Keys)) {
        # Не @($groups[$groupKey]): в PowerShell 5.1 @() над значением [ordered]-словаря (List[object]) падает
        # с «Argument types do not match» (ошибка привязки PSToObjectArrayBinder). Через конвейер - можно.
        $items = @($groups[$groupKey] | ForEach-Object { $_ })
        $info = $items[0].Info
        $number++
        $place = ("{0} {1}" -f $info.Ext, $info.Place).Trim()
        if (-not $place) { $place = '(без модуля)' }
        $headline = "  {0}. {1} - {2}" -f $number, $place, $KindTitle[$info.Kind]
        if ($info.Name) { $headline += (': ' + $info.Name) }
        $body.Add($headline)

        $lineNumbers = New-Object 'System.Collections.Generic.SortedSet[int]'
        $modes = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($item in $items) {
            if ($where.ContainsKey($item.Record)) { foreach ($position in $where[$item.Record]) { [void]$lineNumbers.Add($position) } }
            if ($item.Info.Mode) { [void]$modes.Add($item.Info.Mode) }
        }
        $facts = New-Object System.Collections.Generic.List[string]
        if ($lineNumbers.Count -gt 0) { $facts.Add(('строки ' + (@($lineNumbers) -join ', '))) }
        if ($modes.Count -gt 0 -and $info.Kind -ne 'refs') { $facts.Add(('режимы проверки: ' + (@($modes) -join ', '))) }
        if ($items.Count -gt 1) { $facts.Add(("записей {0}" -f $items.Count)) }
        if ($facts.Count -gt 0) { $body.Add(('     Где: ' + ($facts -join '; '))) }

        $modeText = (@($modes) -join ', ')
        if (-not $modeText) { $modeText = $info.Mode }
        $body.Add(('     Почему: ' + ($CheckWhy[$info.Kind] -f $info.Name, $modeText, $info.Place)))
        if ($info.Name) { $checkNames.Add($info.Name) }

        # Сверка с самопроверкой: подтвердилась ли ошибка в настоящем сеансе.
        if (@('var', 'method', 'type') -contains $info.Kind -and $afterRecords.Count -gt 0) {
            $compileKey = Get-CompileKey $info.Place
            if ($info.Name -and $selfCheckErrorText.Contains(('({0})' -f $info.Name))) {
                $body.Add('     Самопроверка: та же ошибка в настоящем сеансе - это не ложная тревога.')
            }
            elseif ($compileKey -and @($afterRecords | Where-Object { $_.StartsWith('[ОК] КомпиляцияМодулей/' + $compileKey + ' ') }).Count -gt 0) {
                $body.Add('     Самопроверка: в настоящем сеансе модуль компилируется - похоже на незаимствованный реквизит, в работе не мешает. Если так - принять в эталон.')
            }
            elseif ($compileKey -and @($afterRecords | Where-Object { $_.StartsWith('[ОШИБКА] КомпиляцияМодулей/' + $compileKey + ' ') }).Count -gt 0) {
                $body.Add('     Самопроверка: модуль не компилируется и в настоящем сеансе.')
            }
        }
        $body.Add(('     Что делать: ' + ($CheckTodo[$info.Kind] -f $info.Name)))
        $seen = @(Get-SeenBefore -Record $items[0].Record -FileName ($fileKey + '.new.txt'))
        if ($seen.Count -gt 0) { $body.Add(("     Уже было новым в прогонах: {0} - {1} ({2})" -f $seen[0], $seen[$seen.Count - 1], $seen.Count)) }
    }

    if ($maybe.Count -gt 0) {
        $number++
        $body.Add(("  {0}. Возможно ошибочные обращения (жёлтое), по именам:" -f $number))
        foreach ($name in @($maybe.Keys | Sort-Object)) {
            $places = @($maybe[$name] | Sort-Object)
            $placeText = (@($places | Select-Object -First 4) -join ', ')
            if ($places.Count -gt 4) { $placeText += (" и ещё {0}" -f ($places.Count - 4)) }
            $confirmed = ''
            if ($selfCheckErrorText.Contains(('({0})' -f $name))) { $confirmed = ' - в самопроверке ошибка с этим именем, проверить обязательно' }
            $body.Add(("     «{0}»: {1}{2}" -f $name, $placeText, $confirmed))
            $checkNames.Add($name)
        }
        $body.Add(('     Почему: ' + $CheckWhy['maybe']))
        $body.Add(('     Что делать: ' + $CheckTodo['maybe']))
    }

    if ($gone.Count -gt 0) {
        $body.Add(("  Было в эталоне, больше нет в журнале: {0}" -f $gone.Count))
        $goneGroups = [ordered]@{}
        foreach ($record in $gone) {
            $info = ConvertFrom-CheckRecord $record
            $groupKey = "{0} - {1}" -f ("{0} {1}" -f $info.Ext, $info.Place).Trim(), $KindTitle[$info.Kind]
            if (-not $goneGroups.Contains($groupKey)) { $goneGroups[$groupKey] = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal) }
            if ($info.Name) { [void]$goneGroups[$groupKey].Add($info.Name) }
        }
        $shown = 0
        foreach ($groupKey in @($goneGroups.Keys | Sort-Object)) {
            $shown++
            if ($shown -gt 10) { break }
            $names = @($goneGroups[$groupKey] | ForEach-Object { $_ })   # не @(значение словаря), см. выше
            $line = '     ' + $groupKey
            if ($names.Count -gt 0) { $line += (': ' + ($names -join ', ')) }
            $body.Add($line)
        }
        if ($goneGroups.Count -gt 10) { $body.Add(("     и ещё групп: {0}" -f ($goneGroups.Count - 10))) }
    }
    $body.Add('')
}

# Самопроверка.
$knownErrorsNow = @()
$goneOkPath = Join-Path $RunDir 'selfcheck-after.gone-ok.txt'
$hasSelfCheckRecords = Test-Path -LiteralPath (Join-Path $RunDir 'selfcheck-after.norm.txt') -PathType Leaf
$comparisonRecorded = @($steps | Where-Object { (Get-JsonProperty $_ 'detail' '') -match '^новых ошибок: [0-9]+, новых предупреждений:' }).Count -gt 0
if ($afterRecords.Count -gt 0 -or $newSelfCheck.Count -gt 0 -or ($hasSelfCheckRecords -and $comparisonRecorded)) {
    $referenceSelfCheck = @(Read-RecordSet (Join-Path $referenceDir 'selfcheck.norm.txt'))
    $goneOk = @(Read-RecordSet $goneOkPath)
    $fixed = @()
    if ($referenceSelfCheck.Count -gt 0 -and $hasSelfCheckRecords -and ($afterRecords.Count -gt 0 -or $comparisonRecorded)) {
        $currentSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($record in $afterRecords) { [void]$currentSet.Add((Format-SelfCheckText $record)) }
        if (-not (Test-Path -LiteralPath $goneOkPath)) {
            $goneOk = @($referenceSelfCheck | ForEach-Object { Format-SelfCheckText $_ } | Where-Object { $_.StartsWith('[ОК]') -and -not $currentSet.Contains($_) } | Sort-Object -Unique)
        }
        $fixed = @($referenceSelfCheck | ForEach-Object { Format-SelfCheckText $_ } | Where-Object { $_.StartsWith('[ОШИБКА]') -and -not $currentSet.Contains($_) } | Sort-Object -Unique)
    }
    $errors = @($newSelfCheck | Where-Object { $_.StartsWith('[ОШИБКА]') })
    $others = @($newSelfCheck | Where-Object { -not $_.StartsWith('[ОШИБКА]') })
    if ($hasSelfCheckRecords -and ($referenceSelfCheck.Count -gt 0 -or $comparisonRecorded)) {
        $newErrorSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($record in $errors) { [void]$newErrorSet.Add($record) }
        $knownErrorsNow = @($afterRecords | Where-Object { $_.StartsWith('[ОШИБКА]') -and -not $newErrorSet.Contains($_) })
        $summary.Add(('Самопроверка: новых ошибок {0}, известных {1}. Журнал: selfcheck-after.journal.txt' -f $errors.Count, $knownErrorsNow.Count))
        foreach ($record in $knownErrorsNow) {
            $summary.Add(('  Известная: ' + (Format-Short ($record.Substring('[ОШИБКА] '.Length)) 220)))
        }
    }
    if ($goneOk.Count -gt 0) {
        $sampleKeys = @($goneOk | ForEach-Object { ($_ -split ' :: ', 2)[0] -replace '^\[ОК\] ', '' } | Select-Object -Unique -First 3)
        $summary.Add(('Самопроверка: записей «ОК» из эталона, которых больше нет: {0}. Ключи: {1}. Полный перечень ниже.' -f $goneOk.Count, ($sampleKeys -join ', ')))
        $body.Add('== Самопроверка: пропавшие записи «ОК» (ключ и прежний результат)')
        foreach ($record in $goneOk) { $body.Add(('  ' + $record)) }
        $body.Add('')
    }
    if ($newSelfCheck.Count -gt 0 -or $fixed.Count -gt 0) {
        $comparedSomething = $true
        $body.Add(("== Самопроверка: новых ошибок {0}, новых предупреждений и пропусков {1}, ошибок эталона, которых больше нет в результатах: {2}" -f $errors.Count, $others.Count, $fixed.Count))
        if ($newSelfCheck.Count -gt 0) {
            $mark = 'ЖЁЛТ'
            if ($errors.Count -gt 0) { $mark = 'КРАСН' }
            $summary.Add(("[{0}] Самопроверка: новых ошибок {1}, предупреждений и пропусков {2}" -f $mark, $errors.Count, $others.Count))
        }
        $groups = [ordered]@{}
        foreach ($record in $errors) {
            $info = ConvertFrom-SelfCheckRecord $record
            if ($null -eq $info) { continue }
            $location = $info.Location
            if ($info.Cause -eq 'lock' -or $info.Cause -eq 'hang') { $location = '' }
            if (-not $location -and $info.Cause -eq 'other') { $location = $info.Key }
            $groupKey = "{0}`t{1}`t{2}`t{3}" -f [int]($info.Cause -eq 'lock'), $info.Cause, $location, $info.Name
            if (-not $groups.Contains($groupKey)) { $groups[$groupKey] = New-Object System.Collections.Generic.List[object] }
            $groups[$groupKey].Add($info)
        }
        $number = 0
        foreach ($groupKey in @($groups.Keys | Sort-Object)) {
            # Не @($groups[$groupKey]): в PowerShell 5.1 @() над значением [ordered]-словаря (List[object]) падает
        # с «Argument types do not match» (ошибка привязки PSToObjectArrayBinder). Через конвейер - можно.
        $items = @($groups[$groupKey] | ForEach-Object { $_ })
            $info = $items[0]
            $number++
            $head = $info.Location
            if ($info.Cause -eq 'hang') { $head = 'Задание зависло' }
            elseif ($info.Cause -eq 'lock') { $head = 'Конфликт блокировок' }
            elseif (-not $head) { $head = $info.Key }
            $body.Add(("  {0}. {1}" -f $number, $head))
            $objects = @($items | ForEach-Object { if ($_.Object) { $_.Object } else { $_.Key } } | Sort-Object -Unique)
            $objectText = (@($objects | Select-Object -First 5) -join ', ')
            if ($objects.Count -gt 5) { $objectText += (" и ещё {0}" -f ($objects.Count - 5)) }
            $body.Add(('     Где: ' + $objectText))
            $documents = @($items | Where-Object { $_.Step -eq 'Проведение' }).Count
            if ($documents -gt 0) { $body.Add(("     Документов с ошибкой: {0}" -f $documents)) }
            $why = $SelfCheckWhy[$info.Cause] -f $info.Name
            if (-not $why) { $why = 'Текст: ' + (Format-Short $info.Text 300) }
            $body.Add(('     Почему: ' + $why))
            if ($info.Name -and $checkNames.Contains($info.Name)) { $body.Add('     Проверка конфигурации нашла то же имя - смотреть вместе с её разбором выше.') }
            $body.Add(('     Что делать: ' + ($SelfCheckTodo[$info.Cause] -f $info.Name)))
        }
        if ($others.Count -gt 0) {
            $body.Add('  Предупреждения и пропуски:')
            foreach ($record in @($others | Select-Object -First 10)) { $body.Add(('     ' + (Format-Short $record))) }
            if ($others.Count -gt 10) { $body.Add(("     и ещё {0} - в selfcheck-after.new.txt" -f ($others.Count - 10))) }
        }
        if ($fixed.Count -gt 0) {
            $body.Add('  Ошибки эталона, которые не встретились в этом прогоне:')
            foreach ($record in @($fixed | Select-Object -First 10)) {
                $info = ConvertFrom-SelfCheckRecord $record
                if ($null -eq $info) { $body.Add(('     ' + (Format-Short $record 200))) } else { $body.Add(('     ' + $info.Key)) }
            }
        }
        $body.Add('')
    }
}

# Снимки самопроверки (сообщения обмена): изменившиеся по сравнению с эталоном.
$snapshotDiffFile = Join-Path $RunDir 'selfcheck-after.snapshots.diff.txt'
if (Test-Path -LiteralPath $snapshotDiffFile) {
    $snapshotDiffs = [ordered]@{}
    $snapshotKey = $null
    foreach ($line in [System.IO.File]::ReadAllLines($snapshotDiffFile, [System.Text.Encoding]::UTF8)) {
        $clean = $line.TrimStart([char]0xFEFF)
        if ($clean.StartsWith('### ')) { $snapshotKey = $clean.Substring(4); $snapshotDiffs[$snapshotKey] = New-Object System.Collections.Generic.List[string]; continue }
        if ($null -ne $snapshotKey -and $clean.Length -gt 0) { $snapshotDiffs[$snapshotKey].Add($clean) }
    }
    if ($snapshotDiffs.Count -gt 0) {
        $comparedSomething = $true
        $body.Add(("== Снимки самопроверки: изменились {0}" -f $snapshotDiffs.Count))
        $summary.Add(("[ЖЁЛТ] Снимки самопроверки: изменились {0} (сообщения обмена и т.п.)" -f $snapshotDiffs.Count))
        $number = 0
        foreach ($snapshotKey in @($snapshotDiffs.Keys)) {
            $number++
            # Через конвейер, не @(): значение [ordered]-словаря - List[string] (см. выше про PSToObjectArrayBinder).
            $lines = @($snapshotDiffs[$snapshotKey] | ForEach-Object { $_ })
            $body.Add(("  {0}. {1}" -f $number, $snapshotKey))
            foreach ($line in @($lines | Select-Object -First 8)) { $body.Add(('     ' + (Format-Short $line 200))) }
            if ($lines.Count -gt 8) { $body.Add(("     и ещё строк: {0}" -f ($lines.Count - 8))) }
        }
        $body.Add('  Что делать: посмотреть разницу. Изменение по делу (поменяли правила обмена или реквизиты) - принять в эталон ключом -AcceptBaseline; не по делу - разбираться с доработкой, которая попала в выгрузку. Полностью - в selfcheck-after.snapshots.diff.txt.')
        $body.Add('')
    }
}

# Обмены: итоги пробной выгрузки «после» против «до» или эталона. Строки идут ещё и в самое начало разбора:
# сломанный обмен останавливает весь обмен узла, и это не прячется в эталоне.
$exchangeTop = New-Object System.Collections.Generic.List[string]
# Комплекта не было (прогон «как есть») - сломал не он: так и написать, а не «сломан комплектом».
$exchangeHeadline = 'ОБМЕН СЛОМАН КОМПЛЕКТОМ: '
if (@($kitItems).Count + @(Get-JsonProperty $meta 'kitProcessings' @()).Count -eq 0) { $exchangeHeadline = 'ОБМЕН НЕ ВЫГРУЖАЕТСЯ (комплекта не было - сломано не им, скорее всего так и в рабочей): ' }
$exchangeCompareFile = Join-Path $RunDir 'exchange-compare.txt'
if (Test-Path -LiteralPath $exchangeCompareFile) {
    $exchangeLines = @([System.IO.File]::ReadAllLines($exchangeCompareFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
    if ($exchangeLines.Count -gt 0) {
        $comparedSomething = $true
        $body.Add('== Обмены: до и после')
        foreach ($line in $exchangeLines) {
            $parts = $line.Split("`t")
            $kind = $parts[0]
            $text = $line
            if ($parts.Count -ge 2) { $text = $parts[1] }
            $body.Add(("  [{0}] {1}" -f $kind, (Format-Short $text 600)))
            if ($kind -eq 'ОШИБКА') { $summary.Add(('[КРАСН] Обмены: ' + (Format-Short $text 220))); $exchangeTop.Add(($exchangeHeadline + (Format-Short $text 300))) }
            elseif ($kind -eq 'ВНИМАНИЕ') { $summary.Add(('[ЖЁЛТ] Обмены: ' + (Format-Short $text 220))); $exchangeTop.Add(('ОБМЕН: ' + (Format-Short $text 300))) }
            else { $summary.Add(('[ИНФО] Обмены: ' + (Format-Short $text 220))) }
        }
        $body.Add('  Что делать: выгрузка упала - одна такая ошибка обрывает всё сообщение узла, встаёт весь обмен. Текст ошибки и объект - в selfcheck-after.journal.txt (запись «выгрузка упала» и ИНФО с подробностями). Сломано ещё до комплекта - чинить отдельно, гейт будет напоминать каждый прогон.')
        $body.Add('')
    }
}

# Правила обмена по выгрузке расширений (R1-R4) и изменения перехватов правил обмена (R3).
$exchangeRulesNewFile = Join-Path $RunDir 'exchange-rules.new.txt'
if (Test-Path -LiteralPath $exchangeRulesNewFile) {
    $rulesNew = @([System.IO.File]::ReadAllLines($exchangeRulesNewFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
    if ($rulesNew.Count -gt 0) {
        $comparedSomething = $true
        $rulesErrors = @($rulesNew | Where-Object { $_.StartsWith('[ОШИБКА]') }).Count
        $body.Add(("== Правила обмена: ошибок {0}, новых замечаний {1}" -f $rulesErrors, ($rulesNew.Count - $rulesErrors)))
        if ($rulesErrors -gt 0) { $summary.Add(("[КРАСН] Правила обмена: ошибок {0} - правило со структурой читает свойство, которого в структуре нет" -f $rulesErrors)) }
        if ($rulesNew.Count - $rulesErrors -gt 0) { $summary.Add(("[ЖЁЛТ] Правила обмена: новых замечаний {0}" -f ($rulesNew.Count - $rulesErrors))) }
        $number = 0
        foreach ($line in @($rulesNew | Select-Object -First 20)) {
            $number++
            $body.Add(("  {0}. {1}" -f $number, (Format-Short $line 700)))
        }
        $body.Add('  Что делать: R1 - поправить правило в расширении (пустое свойство конфигурации, значение - ключом структуры) или, если ключ в структуре гарантирует наш перехват, завести исключение площадки (ExchangeRuleExceptions) со ссылкой на этот перехват. R2 - посмотреть; принять как известное - ключом -AcceptBaseline. Всё - в exchange-rules.txt.')
        $body.Add('')
    }
}
$exchangeRulesChangesFile = Join-Path $RunDir 'exchange-rules.changes.txt'
if (Test-Path -LiteralPath $exchangeRulesChangesFile) {
    $rulesChanges = @([System.IO.File]::ReadAllLines($exchangeRulesChangesFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
    if ($rulesChanges.Count -gt 0) {
        $comparedSomething = $true
        $body.Add(("== Изменения правил обмена: {0}" -f $rulesChanges.Count))
        $summary.Add(("[ИНФО] Изменения правил обмена: {0} - шаг «Обмены» в этом прогоне обязателен" -f $rulesChanges.Count))
        foreach ($line in @($rulesChanges | Select-Object -First 30)) { $body.Add(('  - ' + (Format-Short $line 300))) }
        $body.Add('')
    }
}

# Время ключевых операций: заметно медленнее истории.
$metricsSlowFile = Join-Path $RunDir 'metrics-slow.txt'
if (Test-Path -LiteralPath $metricsSlowFile) {
    $metricsSlow = @([System.IO.File]::ReadAllLines($metricsSlowFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
    if ($metricsSlow.Count -gt 0) {
        $comparedSomething = $true
        $body.Add(("== Время ключевых операций: заметно медленнее {0}" -f $metricsSlow.Count))
        $summary.Add(("[ЖЁЛТ] Время ключевых операций: заметно медленнее {0}" -f $metricsSlow.Count))
        $number = 0
        foreach ($line in @($metricsSlow | Select-Object -First 20)) {
            $number++
            $body.Add(("  {0}. {1}" -f $number, (Format-Short $line 220)))
        }
        $body.Add('  Что делать: посмотреть, что из комплекта трогает эти операции (перехваты проведения, подписки, запросы в модулях). Один медленный прогон бывает от нагрузки на сервер: если в следующем прогоне время вернулось - не беда. История - stats\metrics.csv.')
        $body.Add('')
    }
}

# Карта покрытия: новое непокрытое - доработки, которых самопроверка не задевает.
$coverageNewFile = Join-Path $RunDir 'coverage.new.txt'
if (Test-Path -LiteralPath $coverageNewFile) {
    $coverageNew = @([System.IO.File]::ReadAllLines($coverageNewFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
    if ($coverageNew.Count -gt 0) {
        $comparedSomething = $true
        $body.Add(("== Карта покрытия: нового непокрытого {0}" -f $coverageNew.Count))
        $summary.Add(("[ЖЁЛТ] Карта покрытия: нового непокрытого {0} - доработки, которых самопроверка не задевает" -f $coverageNew.Count))
        $number = 0
        foreach ($line in $coverageNew) {
            $number++
            $parts = $line.Split("`t")
            $levelText = 'не покрыто'
            if ($parts[0] -eq 'compiled') { $levelText = 'только компиляция' }
            $text = $line
            if ($parts.Count -ge 3) { $text = $parts[2] }
            $body.Add(("  {0}. [{1}] {2}" -f $number, $levelText, (Format-Short $text 220)))
        }
        $body.Add('  Что делать: проверить эти доработки руками на temp или добавить их объекты в проверки пакета (документы для операций и перепроведения). Принять как известное - ключом -AcceptBaseline. Вся карта - coverage.txt.')
        $body.Add('')
    }
}

# Расширения между самопроверками до и после загрузки.
$extBefore = @(Read-InfoValues (Join-Path $RunDir 'selfcheck-before\try1\info.txt') 'ext')
$extAfter = @(Read-InfoValues (Join-Path $RunDir 'selfcheck-after\try1\info.txt') 'ext')
if ($extBefore.Count -gt 0 -and $extAfter.Count -gt 0) {
    $before = @{}
    $after = @{}
    foreach ($row in $extBefore) { $parts = @($row.Split('|') + @('', '', '', '')); $before[$parts[0]] = $parts }
    foreach ($row in $extAfter) { $parts = @($row.Split('|') + @('', '', '', '')); $after[$parts[0]] = $parts }
    $kitNames = @($kitItems | ForEach-Object { [string](Get-JsonProperty $_ 'name' '') })
    $changes = New-Object System.Collections.Generic.List[object]
    foreach ($name in @(@($before.Keys) + @($after.Keys) | Sort-Object -Unique)) {
        if (-not $before.ContainsKey($name)) { $changes.Add(@($name, ("появилось (версия {0})" -f $after[$name][1]))); continue }
        if (-not $after.ContainsKey($name)) { $changes.Add(@($name, 'исчезло')); continue }
        $b = $before[$name]
        $a = $after[$name]
        if ($b[1] -ne $a[1]) { $changes.Add(@($name, ("версия {0} -> {1}" -f $b[1], $a[1]))) }
        elseif ($b[3] -and $a[3] -and $b[3] -ne $a[3]) { $changes.Add(@($name, 'перезагружено без смены версии')) }
        if ($b[2] -ne $a[2]) { $changes.Add(@($name, ("{0} -> {1}" -f $b[2], $a[2]))) }
    }
    if ($changes.Count -gt 0) {
        $body.Add('== Расширения: что изменилось в базе между самопроверками')
        foreach ($change in $changes) {
            $line = "   {0}: {1}" -f $change[0], $change[1]
            if ($kitNames.Count -gt 0 -and $kitNames -notcontains $change[0]) {
                $line += '   <- не из комплекта!'
                $summary.Add(("[ВНИМ] Расширение {0} изменилось, хотя в комплекте его нет" -f $change[0]))
            }
            $body.Add($line)
        }
        $body.Add('')
    }
}

# Пакет сценариев самопроверки: какие проверки шли. Пакет сменился между «до» и «после» - сравнение ненадёжно.
$packBefore = @(Read-InfoValues (Join-Path $RunDir 'selfcheck-before\try1\info.txt') 'packname')
$packAfter = @(Read-InfoValues (Join-Path $RunDir 'selfcheck-after\try1\info.txt') 'packname')
$packReason = @(Read-InfoValues (Join-Path $RunDir 'selfcheck-after\try1\info.txt') 'packreason')
if ($packAfter.Count -gt 0) {
    $packLine = '== Пакет сценариев самопроверки: ' + $packAfter[0]
    if ($packReason.Count -gt 0 -and $packReason[0]) { $packLine += (' (' + $packReason[0] + ')') }
    $body.Add($packLine)
    if ($packBefore.Count -gt 0 -and $packBefore[0] -ne $packAfter[0]) {
        $body.Add(("   до загрузки был другой пакет: {0}. Записи шагов пакета сравнивать не с чем" -f $packBefore[0]))
        $summary.Add(("[ВНИМ] Пакет сценариев самопроверки сменился: {0} -> {1}" -f $packBefore[0], $packAfter[0]))
    }
    $body.Add('')
}

# Внешние обработки комплекта: что стало в справочнике «Дополнительные отчёты и обработки».
$kitProcessings = @(Get-JsonProperty $meta 'kitProcessings' @())
if ($kitProcessings.Count -gt 0) {
    $body.Add('== Внешние обработки: справочник «Дополнительные отчёты и обработки»')
    foreach ($proc in $kitProcessings) {
        $name = [string](Get-JsonProperty $proc 'name' '')
        $state = 'в справочник не записана'
        if ([bool](Get-JsonProperty $proc 'touched' $false)) {
            if ([string](Get-JsonProperty $proc 'isNew' '') -eq 'yes') { $state = 'добавлена новым элементом' } else { $state = 'обновлена' }
            $oldVersion = [string](Get-JsonProperty $proc 'oldVersion' '')
            $newVersion = [string](Get-JsonProperty $proc 'newVersion' '')
            if ($oldVersion -or $newVersion) { $state += (", версия {0} -> {1}" -f $(if ($oldVersion) { $oldVersion } else { '-' }), $(if ($newVersion) { $newVersion } else { '-' })) }
            $oldFile = [string](Get-JsonProperty $proc 'oldFile' '')
            if ($oldFile) { $state += ("; прежняя версия: {0}" -f $oldFile) }
        }
        $body.Add(("   {0} ({1}): {2}" -f $name, [string](Get-JsonProperty $proc 'fileName' ''), $state))
    }
    $body.Add('')
}

# Шаги, которые шли заметно дольше прежних прогонов.
# ** Хлебников С.Ю. 20261120 Самопроверка «до загрузки», взятая из эталона (не запускалась, секунды), и полная
# (десятки минут) - разные замеры: в одной медиане полная выглядела бы «дольше обычного» из-за нагрузки на сервер.
function Get-ReportStepTimeKey {
    param($Step)
    $name = [string](Get-JsonProperty $Step 'name' '')
    if ([string](Get-JsonProperty $Step 'detail' '') -like 'не запускалась*') { return ($name + ' (из эталона)') }
    return $name
}

function Get-ReportUnitTestCount {
    param($Step)
    $detail = [string](Get-JsonProperty $Step 'detail' '')
    if ($detail -match 'Прошло\s+\d+\s+из\s+(\d+)') { return [int]$Matches[1] }
    if ($detail -match 'Проверено тестов:\s*(\d+)') { return [int]$Matches[1] }
    return 0
}

function Test-ReportStepDurationSample {
    param($Step)
    # Шаг, взятый готовым из прежнего прогона, - не новый замер длительности.
    if ([string](Get-JsonProperty $Step 'from' '')) { return $false }
    $seconds = [int](Get-JsonProperty $Step 'seconds' 0)
    if ($seconds -le 0) { return $false }
    $status = [string](Get-JsonProperty $Step 'status' '')
    if ($status -eq 'OK') { return $true }
    if ($status -ne 'WARN') { return $false }
    $name = [string](Get-JsonProperty $Step 'name' '')
    if ($name -match '^Модульн(ые тесты|ый тест\b)') { return ((Get-ReportUnitTestCount $Step) -gt 0) }
    $detail = ([string](Get-JsonProperty $Step 'detail' '')).Trim()
    if ($detail -match '^(не\s|отключен|пропущ|проверка входа пропущена|нет\s)') { return $false }
    if ($detail -match 'прогон неполный|состояние до загрузки не снято|конфигурация бд не обновилась') { return $false }
    return $true
}
# ** Хлебников С.Ю. 20261120 конец
$history = @{}
foreach ($dir in $script:EarlierRuns) {
    $verdictPath = Join-Path $dir.FullName 'verdict.json'
    if (-not (Test-Path -LiteralPath $verdictPath)) { continue }
    try { $earlier = Get-Content -LiteralPath $verdictPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
    $earlierBase = [string](Get-JsonProperty $earlier 'baseKey' '')
    if ($baseKey -and $earlierBase -and $earlierBase -ne $baseKey) { continue }
    foreach ($step in @(Get-JsonProperty $earlier 'steps' @())) {
        if (-not (Test-ReportStepDurationSample $step)) { continue }
        $seconds = [int](Get-JsonProperty $step 'seconds' 0)
        $name = Get-ReportStepTimeKey $step # ** Хлебников С.Ю. 20261120
        if (-not $history.ContainsKey($name)) { $history[$name] = New-Object 'System.Collections.Generic.List[object]' }
        $history[$name].Add([pscustomobject]@{ Seconds = $seconds; TestCount = (Get-ReportUnitTestCount $step) })
    }
}
$slow = New-Object System.Collections.Generic.List[string]
foreach ($step in $steps) {
    $name = Get-ReportStepTimeKey $step # ** Хлебников С.Ю. 20261120
    $seconds = [int](Get-JsonProperty $step 'seconds' 0)
    if ([string](Get-JsonProperty $step 'from' '')) { continue }
    if (-not $history.ContainsKey($name) -or $seconds -le 120) { continue }
    $samples = @($history[$name].ToArray())
    if ($name -match '^Модульн(ые тесты|ый тест\b)') {
        $currentCount = Get-ReportUnitTestCount $step
        if ($currentCount -gt 0) {
            $samples = @($samples | Where-Object {
                $_.TestCount -gt 0 -and [Math]::Max($_.TestCount, $currentCount) -le (2 * [Math]::Min($_.TestCount, $currentCount))
            })
        }
    }
    if ($samples.Count -gt 10) { $samples = @($samples | Select-Object -Last 10) }
    if ($samples.Count -lt 2) { continue }
    $values = @($samples | ForEach-Object { $_.Seconds } | Sort-Object)
    $middle = [int][Math]::Floor($values.Count / 2)
    $median = $values[$middle]
    if ($values.Count % 2 -eq 0) { $median = [int](($values[$middle - 1] + $values[$middle]) / 2) }
    if ($seconds -gt 2 * $median) { $slow.Add(("{0}: {1} с, обычно {2} с (по {3} прогонам)" -f $name, $seconds, $median, $values.Count)) }
}
if ($slow.Count -gt 0) {
    $body.Add('== Шаги шли заметно дольше обычного')
    foreach ($line in $slow) { $body.Add(('   ' + $line)) }
    $body.Add('   Если ошибок в этих шагах нет, причина обычно в нагрузке на сервер: бэкап, техокно, чужие сеансы, регламентные задания.')
    $body.Add('')
    $summary.Add(('[ВНИМ] Дольше обычного: ' + (@($slow | ForEach-Object { $_.Split(':')[0] }) -join '; ')))
}

#endregion

#region Вывод

$report = New-Object System.Collections.Generic.List[string]
$report.Add(("РАЗБОР ПРОГОНА {0}, база {1}" -f $runId, $baseKey))
if ($kitText) { $report.Add(('Комплект: ' + $kitText)) } else { $report.Add('Комплект: не задан, проверялась база как есть') }
$report.Add(('Вердикт: ' + [string](Get-JsonProperty $meta 'verdict' '')))
if ($null -ne $resumeMeta) {
    $report.Add(("Продолжение прогона {0} с «{1}»: шаги раньше взяты готовыми из прежних прогонов (в summary.txt - «из прогона»)" -f (Get-JsonProperty $resumeMeta 'from' ''), (Get-JsonProperty $resumeMeta 'startTitle' '')))
}
$decisionText = @{ kept = 'оставлен в базе'; rolledBack = 'откачен'; rollbackFailed = 'откат прошёл не полностью' }
if ($kitDecision) {
    $text = $kitDecision
    if ($decisionText.ContainsKey($kitDecision)) { $text = $decisionText[$kitDecision] }
    $report.Add(('Комплект после вердикта: ' + $text))
}
if ($referenceNote -and $comparedSomething) { $report.Add($referenceNote) }
# ** Хлебников С.Ю. 20261120 Выпуск в рабочую (released.txt пишет deploy): отдельно от вердикта - вердикт не меняется.
$releasedPath = Join-Path $RunDir 'released.txt'
if (Test-Path -LiteralPath $releasedPath) {
    foreach ($releasedRow in @([System.IO.File]::ReadAllLines($releasedPath, [System.Text.Encoding]::UTF8) | Where-Object { $_ })) {
        $releasedFields = @{}
        foreach ($releasedPart in ([string]$releasedRow).TrimStart([char]0xFEFF).Split("`t")) {
            $eq = $releasedPart.IndexOf('=')
            if ($eq -gt 0) { $releasedFields[$releasedPart.Substring(0, $eq)] = $releasedPart.Substring($eq + 1) }
        }
        $releasedText = 'Выпуск в рабочую: {0}, обновление {1}' -f [string]$releasedFields['time'], [string]$releasedFields['deploy']
        if ([string]$releasedFields['riskAccepted'] -eq '1') {
            $releasedReason = [string]$releasedFields['reason']
            if (-not $releasedReason) { $releasedReason = 'не записана' }
            $releasedText += (', с отклонением, причина: {0}' -f $releasedReason)
        }
        $report.Add($releasedText)
    }
}
# ** Хлебников С.Ю. 20261120 конец
$report.Add('')
# Сломанный обмен - первой строкой, до «КОРОТКО».
foreach ($line in $exchangeTop) { $report.Add($line) }
if ($exchangeTop.Count -gt 0) { $report.Add('') }
$report.Add('КОРОТКО')
# ** Хлебников С.Ю. 20261120 Постоянные строки сверху: итог шагов и решения - отдельно от вердикта проверки.
$stepCounts = @{ FAIL = 0; WARN = 0; SKIP = 0 }
foreach ($step in $steps) {
    $stepStatus = [string](Get-JsonProperty $step 'status' '')
    if ($stepCounts.ContainsKey($stepStatus)) { $stepCounts[$stepStatus]++ }
}
$report.Add(('  Шаги: упало {0}, жёлтых {1}, пропущено {2}' -f $stepCounts['FAIL'], $stepCounts['WARN'], $stepCounts['SKIP']))
$decisionParts = New-Object System.Collections.Generic.List[string]
if ($kitDecision -and $decisionText.ContainsKey($kitDecision)) { $decisionParts.Add(('комплект ' + $decisionText[$kitDecision])) }
$acceptedPath = Join-Path $RunDir 'accepted.txt'
if (Test-Path -LiteralPath $acceptedPath) {
    $acceptedText = [System.IO.File]::ReadAllText($acceptedPath, [System.Text.Encoding]::UTF8)
    if ($acceptedText -match 'scope=partial') { $decisionParts.Add('принят в эталон, кроме падений модульных тестов') } else { $decisionParts.Add('принят в эталон') }
}
else { $decisionParts.Add('в эталон не принят') }
if (Test-Path -LiteralPath (Join-Path $RunDir 'released.txt')) {
    $releasedAll = [System.IO.File]::ReadAllText((Join-Path $RunDir 'released.txt'), [System.Text.Encoding]::UTF8)
    if ($releasedAll -match 'riskAccepted=1') { $decisionParts.Add('выпущен в рабочую с отклонением') } else { $decisionParts.Add('выпущен в рабочую') }
}
else { $decisionParts.Add('решение о выпуске не принято') }
$report.Add(('  Решение: ' + ($decisionParts -join '; ')))
# ** Хлебников С.Ю. 20261120 конец
if ($summary.Count -eq 0) { $report.Add('  Нового ничего нет.') }
foreach ($line in $summary) { $report.Add(('  ' + $line)) }
$report.Add('')
foreach ($line in $body) { $report.Add($line) }
# ** Хлебников С.Ю. 20261120 Модульные тесты: вид падения буквально (ERROR - ошибка выполнения, FAIL - не прошло
# утверждение), без догадок о стадии; известные, что падают по-другому, - отдельно.
if ($unitFailures.Count) {
    . (Join-Path $PSScriptRoot 'unittests.ps1')
    # Состав падений задаёт сохранённая разница с эталоном. Каталог и jUnit только поясняют эти строки.
    $presentations = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $RunDir -Filter 'unittests-*.catalog.json' -File)) {
        try { $catalog = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { continue }
        foreach ($test in @(Get-JsonProperty $catalog 'tests' @())) {
            $key = [string](Get-JsonProperty $test 'key')
            $presentation = [string](Get-JsonProperty $test 'presentation')
            if ($key -and $presentation) { $presentations[$key] = $presentation }
        }
    }
    $unitCases = @{}
    $unitJUnit = Join-Path $RunDir 'unittests\junit.xml'
    if (Test-Path -LiteralPath $unitJUnit -PathType Leaf) {
        try { foreach ($case in (Read-UtJUnit $unitJUnit)) { $unitCases[$case.Key] = $case } }
        catch { } # Архив может содержать неполный jUnit. Причины остались в TSV.
    }

    $report.Add('== Модульные тесты: падения')
    foreach ($failure in $unitFailures.Values) {
        $unitParts = $failure.Parts
        $status, $key = $unitParts[0], $unitParts[1]
        $change = 'падение'
        if ($failure.Source -eq 'new') { $change = 'новое падение' }
        elseif ($unitPassed) { $change = 'известное падение' }
        $raw = ''
        if ($unitParts.Length -ge 3) { $raw = $unitParts[2] }
        $before = ''
        if ($failure.Source -eq 'changed') {
            $change = 'известный тест, падение изменилось'
            $before = $unitParts[2] -replace '^было:\s*', ''
            $raw = $unitParts[3] -replace '^стало:\s*(ERROR|FAIL)\s*', ''
        }
        $case = $unitCases[$key]
        $title = Get-UtDisplayTitle -Key $key -Name ([string](Get-JsonProperty $case 'Name')) -Presentations $presentations
        if ($null -ne $case -and $case.Status -eq $status -and $case.Message) { $raw = $case.Message }
        $reason = Get-UtDisplayMessage -Message $raw -Status $status
        $report.Add(('   {0} — {1} ({2})' -f $title, $change, (Get-UtStatusTitle $status)))
        $report.Add(('     Причина: ' + $reason))
        if ($before) { $report.Add(('     В эталоне: ' + $before)) }
        if ($title -ne $key) { $report.Add(('     Тест: ' + $key)) }
        $raw = ($raw -replace '\s+', ' ').Trim()
        if ($raw -and $raw -ne $reason) { $report.Add(('     Сообщение YAxUnit: ' + $raw)) }
    }
    $report.Add('')
}
# ** Хлебников С.Ю. 20261120 конец
# ** Хлебников С.Ю. 20261120 Поимённо то, что в итоге шагов стоит числом: разбор читают и там, где папки прогона нет
# (итог прогона в GitHub). Всё ниже - сведения, на вердикт и на «КОРОТКО» не влияет.
# 1. Пропущенные модульные тесты с причиной: по ним видно, каких данных в базе нет.
$unitSkipped = @($unitResults | Where-Object { $_.StartsWith("SKIP`t") })
if ($unitSkipped.Count -gt 0) {
    $report.Add(('== Модульные тесты: пропущено {0}' -f $unitSkipped.Count))
    foreach ($unitLine in $unitSkipped) {
        $unitParts = $unitLine.Split("`t")
        $unitReason = ''
        if ($unitParts.Length -ge 3) { $unitReason = $unitParts[2] }
        if (-not $unitReason) { $unitReason = 'причина не записана' }
        $report.Add(('   {0}: {1}' -f $unitParts[1], $unitReason))
    }
    $report.Add('')
}
# 2. Известные ошибки самопроверки, которых не было в прошлом прогоне: эталон «до» мог сняться уже новым пакетом,
# и первые запуски новых проверок сразу стали известными - что в них упало, по числу не узнать.
$previousRun = @($script:EarlierRuns | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'selfcheck-after.norm.txt') } | Select-Object -Last 1)
if ($knownErrorsNow.Count -gt 0 -and $previousRun.Count -gt 0) {
    $previousRecords = @(Read-RecordSet (Join-Path $previousRun[0].FullName 'selfcheck-after.norm.txt'))
    $knownFirst = @($knownErrorsNow | Where-Object { $previousRecords -notcontains $_ })
    if ($knownFirst.Count -gt 0) {
        $report.Add(('== Самопроверка: известные ошибки, которых не было в прошлом прогоне ({0}): {1} из {2} известных' -f $previousRun[0].Name, $knownFirst.Count, $knownErrorsNow.Count))
        foreach ($knownLine in $knownFirst) { $report.Add(('   ' + $knownLine)) }
        $report.Add('')
    }
}
# 3. Новые и пропавшие снимки самопроверки - ключами (объект для снимка база выбирает заново, он может смениться сам).
$snapshotKeyLines = @(Read-RecordSet (Join-Path $RunDir 'selfcheck-after.snapshots.keys.txt'))
if ($snapshotKeyLines.Count -gt 0) {
    $snapshotAdded = @($snapshotKeyLines | Where-Object { $_.StartsWith("+`t") } | ForEach-Object { $_.Substring(2) })
    $snapshotGone = @($snapshotKeyLines | Where-Object { $_.StartsWith("-`t") } | ForEach-Object { $_.Substring(2) })
    $report.Add(('== Снимки самопроверки: новых {0}, пропало {1}' -f $snapshotAdded.Count, $snapshotGone.Count))
    foreach ($snapshotName in $snapshotAdded) { $report.Add(('   новый: ' + $snapshotName)) }
    foreach ($snapshotName in $snapshotGone) { $report.Add(('   пропал: ' + $snapshotName)) }
    $report.Add('')
}
# ** Хлебников С.Ю. 20261120 конец
$report.Add('Подробности: summary.txt, *.new.txt, selfcheck-after.journal.txt в папке прогона. Разбор строится только по файлам прогона, без 1С.')

$reportPath = Join-Path $RunDir 'report.txt'
# Реквизиты могут прийти из разных файлов, в том числе из архивного jUnit или TSV. Для сравнения их читали в исходном виде.
$reportText = ($report -join [Environment]::NewLine) + [Environment]::NewLine
[System.IO.File]::WriteAllText($reportPath, (Protect-GateReportText $reportText), $Utf8Bom)
Write-GateJUnit -Directory $RunDir -Run $runId -Checks $steps

if (-not $Quiet) {
    $hasUiHelpers = ($null -ne (Get-Command -Name 'Write-UiSection' -CommandType Function -ErrorAction SilentlyContinue))
    if ($hasUiHelpers) { Write-UiSection 'РАЗБОР ПРОГОНА' }
    else { Write-Host ''; Write-Host 'РАЗБОР ПРОГОНА' -ForegroundColor Cyan }
    if ($summary.Count -eq 0) {
        if ($hasUiHelpers) { Write-UiStyled -Text '  √ Нового ничего нет.' -Color 'Green' }
        else { Write-Host '  Нового ничего нет.' -ForegroundColor Green }
    }
    $protectedSummary = @($summary | ForEach-Object { Protect-GateReportText $_ })
    $inlineLimit = if ($hasUiHelpers -and $protectedSummary.Count -gt 8) { 6 } else { $protectedSummary.Count }
    for ($si = 0; $si -lt $inlineLimit; $si++) {
        $line = $protectedSummary[$si]
        $color = 'Gray'
        if ($line.StartsWith('[КРАСН]')) { $color = 'Red' }
        elseif ($line.StartsWith('[ЖЁЛТ]') -or $line.StartsWith('[ВНИМ]')) { $color = 'Yellow' }
        if ($hasUiHelpers) { Write-UiStyled -Text ('  ' + $line) -Color $color }
        else { Write-Host ('  ' + $line) -ForegroundColor $color }
    }
    if ($protectedSummary.Count -gt $inlineLimit) {
        $restSummary = @($protectedSummary[$inlineLimit..($protectedSummary.Count - 1)])
        Write-UiFold -Title ("Остальные замечания разбора ({0})" -f $restSummary.Count) -Summary 'полный список' -Lines $restSummary -Style 'warn'
    }
    if ($hasUiHelpers) { Write-UiStyled -Text ("Разбор целиком: {0}" -f $reportPath) -Color 'DarkGray' }
    else { Write-Host ("Разбор целиком: {0}" -f $reportPath) }
}

#endregion
