#requires -Version 5.1
# Меню и вопросы для run.ps1, deploy.ps1 и settings.ps1. Из ci.exe их рисует ci.exe (канал ниже), без него -
# меню консоли, клавишами. Скрипты подключают файл так: . (Join-Path $PSScriptRoot 'ui.ps1')
#
# Канал интерфейса ci.exe (ключ -UiChannel <папка>). Скрипт запущен из ci.exe, его вывод читает ci.exe.
# Всё, что надо показать особо, скрипт пишет строками «@@ui:{json}»: ход шага (progress, progress-end),
# заголовок в рамке (title), вопрос (one, many, confirm, text, view) с номером id; у вопроса one могут быть
# заголовки групп (sections), свои клавиши пунктов (keys) и пояснения серым (hints), по одному на пункт. Ответ ci.exe кладёт
# в папку канала файлом a-<id>.json: {"cancel":..,"index":..,"indexes":[..],"yes":..,"text":".."}.
# Если вопрос ждёт события (закроют конфигуратор, уйдут сеансы) и оно случилось, скрипт пишет
# {"kind":"cancel","id":..} и идёт дальше. Файл stop в папке канала - просьба остановиться: скрипт
# останавливается через свою обычную обработку ошибки (trap, finally), со снятием блокировок.
# {"kind":"step","title":..,"status":"OK|WARN|FAIL","elapsed":..} - долгая операция кончилась: ci.exe ставит её в
# колонку шагов с итогом и временем, если у действия нет своего плана шагов.
# {"kind":"close","restart":..} - просьба к ci.exe закрыться, когда скрипт кончится без ошибки, а с restart - и
# сразу открыться заново (после обновления гейта: в папке уже новый ci.exe).

$script:UiDeployPipelineActive = $false
$script:UiOperation = Get-Variable -Name GateOperation -ValueOnly -ErrorAction SilentlyContinue # ** Хлебников С.Ю. 20261124
if ($PSVersionTable.PSVersion.Major -lt 6 -and $env:PSModulePath) {
    & {
        $ps7Docs = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Modules'
        $ps7Prog = Join-Path $env:ProgramFiles 'PowerShell\Modules'
        $cleaned = @(
            $env:PSModulePath -split ';' | Where-Object {
                if ([string]::IsNullOrWhiteSpace($_)) { return $false }
                $dir = $_.TrimEnd('\')
                if ($dir -ieq $ps7Docs -or $dir -ieq $ps7Prog) { return $false }
                if ($dir -match '(?i)\\WindowsApps\\Microsoft\.PowerShell_[^\\]+\\Modules$') { return $false }
                if ($dir -match '(?i)\\Program Files(?: \(x86\))?\\PowerShell\\\d+\\Modules$') { return $false }
                $parent = Split-Path -Parent $dir
                if ($parent -and (Test-Path -LiteralPath (Join-Path $parent 'pwsh.exe'))) { return $false }
                return $true
            }
        )
        $winPsModules = Join-Path $PSHOME 'Modules'
        if ($cleaned -notcontains $winPsModules) { $cleaned += $winPsModules }
        $env:PSModulePath = ($cleaned -join ';')
    }
}
$script:UiChannelDir = ''
$script:UiParentStopState = Get-Variable UiStopState -ValueOnly -ErrorAction SilentlyContinue
$script:UiStopState = [pscustomobject]@{
    Path = ''; Boundary = $false; Stopping = $false
    Children = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'
}
$script:UiQuestionId = 0
$script:UiSubPlanSent = ''
$script:UiTelemetryPlan = @()
$script:UiTelemetryPlanOwner = $null
$script:UiTelemetryLast = $null
$script:UiTelemetryLogOwner = $null
$script:UiTelemetryLogCategory = ''
$script:UiProgressSent = $null
$script:UiKeys = @('1', '2', '3', '4', '5', '6', '7', '8', '9') + @([char[]]'abcdefghijklmnopqrstuvwxyz' | ForEach-Object { [string]$_ })

function Set-UiOperation {
    param($Operation)
    $script:UiOperation = $Operation
}

function Initialize-Ui {
    # Channel - папка канала ci.exe: тогда меню и вопросы рисует ci.exe. Без него - меню консоли, клавишами.
    param([string]$Channel = '')
    if ($Channel) {
        $script:UiChannelDir = $Channel
        $UiStopState.Path = Join-Path $Channel 'stop'
        if ($script:UiParentStopState -and $script:UiParentStopState.Path -eq $UiStopState.Path) {
            $UiStopState.Children = $script:UiParentStopState.Children
        }
        $script:UiAnimate = $false
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    }
}

function Send-UiEvent {
    # Одна строка «@@ui:{json}» в вывод скрипта: её читает ci.exe.
    param([hashtable]$Data)
    $json = ConvertTo-Json -InputObject $Data -Compress -Depth 6
    [Console]::Out.WriteLine('@@ui:' + $json)
    [Console]::Out.Flush()
}

# Названия могут содержать имя пользователя, базы, расширения и пути. В события
# попадают только константы из словаря, без подстановок из текста интерфейса.
function Get-UiTelemetryStage {
    param([string]$Title)
    switch -Regex ($Title) {
        '^Обмены: до и после' { return 'Обмены: до и после' }
        '^Время ключевых операций' { return 'Время ключевых операций' }
        '^Зависимости действий' { return 'Зависимости действий' }
        '^История загрузок' { return 'История загрузок' }
        '^Остальные проверки конфигуратором' { return 'Остальные проверки конфигуратором' }
        '^Проверки конфигуратором' { return 'Проверки конфигуратором' }
        '^Сборка обработок гейта' { return 'Сборка обработок гейта' }
        '^Проверить копию ' { return 'Проверка резервной копии' }
        '^Тесты: выгрузить' { return 'Выгрузка тестов' }
        '^Подготовка (рабочей )?базы' { return 'Подготовка базы' }
        '^Проверка базы перед продолжением' { return 'Проверка базы перед продолжением' }
        '^Сохранить текущее|^Резервная копия' { return 'Резервная копия' }
        '^Читаю внешние отчёты и обработки' { return 'Чтение внешних отчётов и обработок' }
        '^Прочитать расширения и обработки' { return 'Чтение расширений и обработок' }
        '^Прочитать расширения ' { return 'Чтение расширений базы' }
        '^Выгрузить типовую' { return 'Выгрузка типовой конфигурации' }
        '^Выгрузить (в файлы|обработки)' { return 'Выгрузка обработок' }
        '^Выгрузить |^Взять ' { return 'Выгрузка расширения' }
        '^Загрузить ' { return 'Загрузка расширения' }
        '^Обновить конфигурацию БД' { return 'Обновление конфигурации БД' }
        '^Обновить конфигурацию ' { return 'Обновление конфигурации' }
        '^Удалить патч ' { return 'Удаление патчей EF_' }
        '^Проверить применимость расширений' { return 'Проверка применимости расширений' }
        '^Подтвердить легальность обновлений' { return 'Подтверждение легальности обновлений' }
        '^Обработчики обновления ИБ' { return 'Обработчики обновления ИБ' }
        '^Проверить версию дерева обработчиков' { return 'Проверка обработчиков обновления ИБ' }
        '^Выполнить отложенные обработчики' { return 'Отложенные обработчики обновления' }
        '^Резервная копия БД' { return 'Резервная копия БД' }
        '^Распаковать дистрибутив 1С' { return 'Распаковка дистрибутива 1С' }
        '^Записать в справочник' { return 'Запись обработки в справочник' }
        '^Собрать ' { return 'Сборка из файлов' }
        '^Тесты: загрузить' { return 'Загрузка тестов' }
        '^Синтаксис-контроль' { return 'Синтаксис-контроль' }
        '^Проверка конфигурации' { return 'Проверка конфигурации' }
        '^Проверка применимости' { return 'Проверка применимости' }
        '^Канареечный вход|^Канарейка входит' { return 'Канареечный вход' }
        '^Смотрю, кто сидит в базе' { return 'Проверка сеансов' }
        '^Самопроверка до загрузки' { return 'Самопроверка до загрузки' }
        '^Самопроверка после загрузки' { return 'Самопроверка после загрузки' }
        '^Самопроверка' { return 'Самопроверка' }
        '^Действия после обновления' { return 'Действия после обновления' }
        '^Правила обмена' { return 'Правила обмена' }
        '^Карта покрытия' { return 'Карта покрытия' }
        '^Модульные тесты' { return 'Модульные тесты' }
        '^Вход без кода разрешения' { return 'Вход без кода разрешения' }
        '^Статья в базу знаний' { return 'Статья в базу знаний' }
        '^Типовая: git fetch' { return 'Получение истории Git' }
        '^Подготовить файлы к коммиту' { return 'Подготовка файлов Git' }
        '^Типовая: git commit' { return 'Создание коммита' }
        '^Упаковать объекты перед отправкой' { return 'Упаковка объектов Git' }
        '^Типовая: git push' { return 'Отправка в Git' }
        default { return 'Операция гейта' }
    }
}

function Get-UiTelemetryTitle {
    param([string]$Title)
    $stage = Get-UiTelemetryStage $Title
    if (-not $script:UiOperation -or -not $script:UiOperation.PSObject.Properties['TelemetryExtensionNames']) { return $stage }
    # Вставлять можно лишь полное имя расширения из настроек. Базу после «из/в»,
    # каталог, пользователя канарейки, имя обработки и остальные подстановки не переносим.
    $identifier = '(?<extension>[\p{L}_][\p{L}\p{Nd}_]{0,127})'
    if ($Title -cmatch ("^(?:Загрузить|Выгрузить|Взять|Сохранить текущее|Обновить конфигурацию БД|Резервная копия|Тесты: загрузить) $identifier(?: (?:из|в) [^\r\n]+)?$") -or
        $Title -cmatch ("^(?:Проверка конфигурации|Синтаксис-контроль) \($identifier\)$")) {
        $name = $Matches.extension
        if ($script:UiOperation.TelemetryExtensionNames -ccontains $name -and
            $name -notmatch '(?i)^(?:gh[pousr]_|github_pat_|AKIA|xox[baprs]_|eyJ)|^[a-f0-9]{24,}$|\d{9,}|(?:ович|евич|овна|евна|ична)$') {
            return ('{0} ({1})' -f $stage, $name)
        }
    }
    return $stage
}

function Write-UiTelemetryLog {
    # Write-RunLog содержит пути, команды, вывод процессов и сообщения 1С. Из строки берем
    # только факт наступления известной стадии, детали остаются в локальном журнале.
    param($Operation, [string]$Text)
    if (-not $Operation -or -not $Text) { return }
    $category, $message = switch -Regex ($Text.TrimStart()) {
        '^Проверяю, не правили ли .+ после прошлой загрузки:' { 'git-compare','Сверка тестовой базы с предыдущей загрузкой из Git'; break }
        '^git: из .+ скачано файлов \d+' { 'git-download','Файлы комплекта получены из Git'; break }
        '^Прогон гейта с .+ из git:' { 'git-handoff','Комплект из Git передан на прогон'; break }
        '^Архив комплекта .+ распакован в ' { 'kit-unpacked','Архив комплекта распакован'; break }
        '^Комплект: расширений \d+, обработок \d+' { 'kit-ready','Состав комплекта определён'; break }
        '^Подготовка базы:' { 'prepare-base','Подготовка тестовой базы'; break }
        '^Выгрузка .+: хеш-сумма .+ не изменилась' { 'reuse-dump','Использована сохранённая выгрузка'; break }
        '^Загрузка .+: частичная не удалась' { 'load-retry','После частичной загрузки начата полная'; break }
        '^Загрузка .+: частичная \(' { 'load-partial','Начата частичная загрузка расширения'; break }
        '^Готовлю обновление .+ \(загрузка в конфигурацию без применения\)' { 'prepare-update','Начата подготовка обновления'; break }
        '^Подготовка записана:' { 'prepare-saved','Состояние подготовленного обновления сохранено'; break }
        '^Откат к состоянию до |^Откатываю изменения выпуска ' { 'rollback','Начат откат изменений выпуска'; break }
        '^ИТОГ: подготовка отменена,' { 'prepare-reverted','Отмена подготовки завершена'; break }
        '^Решение по комплекту после вердикта:' { 'kit-decision','Решение по комплекту зафиксировано'; break }
        default { return }
    }
    if ($script:UiTelemetryLogOwner -eq $Operation -and $script:UiTelemetryLogCategory -eq $category) { return }
    Write-OperationEvent $Operation 'log' @{level='INFO';category=$category;message=$message}
    $script:UiTelemetryLogOwner = $Operation
    $script:UiTelemetryLogCategory = $category
}

function Get-UiTelemetryStep {
    param([string]$Title)
    $fields = @{ title = Get-UiTelemetryTitle $Title }
    if ($script:UiTelemetryPlanOwner -eq $script:UiOperation -and $script:UiTelemetryPlan.Count) {
        $index = [array]::IndexOf($script:UiTelemetryPlan, $Title)
        if ($index -ge 0) {
            $fields.step = $index + 1
            $fields.total = $script:UiTelemetryPlan.Count
        }
    }
    return $fields
}

function Write-UiTelemetryResult {
    param([string]$Title, [string]$Status, [double]$Seconds, [hashtable]$UnitTests, $Diagnostic = $null)
    if (-not $script:UiOperation -or $Status -notin @('OK','WARN','FAIL','SKIP')) { return }
    $fields = Get-UiTelemetryStep $Title
    $fields.elapsedSeconds = [int][Math]::Floor($Seconds)
    # Сохраняем seconds для читателей старого события о завершении шага.
    $fields.seconds = $fields.elapsedSeconds
    $fields.status = $Status.ToUpperInvariant()
    if ($UnitTests) { $fields.unitTests = $UnitTests }
    if ($null -ne $Diagnostic) { $fields.diagnostic = $Diagnostic }
    Write-OperationEvent $script:UiOperation 'step' $fields
    if ($Status -in @('WARN','FAIL')) { Write-OperationEvent $script:UiOperation $Status.ToLowerInvariant() $fields }
}

function Send-UiPlan {
    # План прогона для ci.exe: шаги по порядку. Parallel - шаги, которые идут параллельно остальным (проверка
    # конфигурации в фоне): их итог может прийти раньше их места в плане, и шаги перед ними при этом не пропущены.
    # Operations - план долгих операций действия без вердикта (выгрузка в git, типовая): шаги - заголовки операций,
    # их итог и время приходят событием step (Write-UiOperationResult), узла «Вердикт» нет, сделанное до этого плана
    # остаётся в колонке. Такой план можно прислать ещё раз - когда стало известно, что будет дальше.
    param([string[]]$StepNames, [string[]]$Parallel = @(), [switch]$Operations)
    if ($script:UiOperation) {
        $script:UiTelemetryPlanOwner = $script:UiOperation
        $script:UiTelemetryPlan = @($StepNames)
        $steps = @(foreach ($name in $StepNames) { Get-UiTelemetryTitle $name })
        Write-OperationEvent $script:UiOperation 'step' @{status='planned';total=$steps.Count;steps=$steps}
    }
    if (-not $script:UiChannelDir) { return }
    $plan = @{ kind = 'plan'; steps = @($StepNames); parallel = @($Parallel | Where-Object { $_ }) }
    if ($Operations) { $plan['ops'] = $true }
    Send-UiEvent $plan
}

function Send-UiReset {
    # Экран прогона в ci.exe - с чистого листа: шаги, колонка «Внутри шага», общая полоса и плашка вердикта прошлого
    # действия убираются. Шлёт меню, когда человек выбрал следующее действие: иначе до своего плана новый скрипт
    # (обновление рабочей, сравнение) показывал бы шаги и вердикт прошлого прогона гейта. Без ci.exe ничего не делает.
    if (-not $script:UiChannelDir) { return }
    $script:UiSubPlanSent = ''
    Send-UiEvent @{ kind = 'reset' }
}

function Write-UiOperationResult {
    # Итог долгой операции - строкой под её «... начато в»: готово или нет, за сколько и что за ошибка. В ci.exe она
    # же встаёт в колонку шагов с итогом и временем, если у действия нет своего плана шагов (выгрузка в git, типовая,
    # сравнения): событие step. Status: OK, FAIL или WARN (кончилась не нулём, но вызывающему это можно).
    param([string]$Title, [string]$Status = 'OK', [double]$Seconds = 0, [string]$Problem = '')
    if (-not $Title) { return }
    $whole = [int][Math]::Floor($Seconds)
    Write-UiTelemetryResult -Title $Title -Status $Status -Seconds $whole
    $time = '{0}:{1:00}' -f [int][Math]::Floor($whole / 60), ($whole % 60)
    if ($whole -ge 3600) { $time = '{0}:{1:00}:{2:00}' -f [int][Math]::Floor($whole / 3600), [int][Math]::Floor(($whole % 3600) / 60), ($whole % 60) }
    $detail = ''
    if ($Problem) {
        $detail = [regex]::Replace($Problem, '\s+', ' ').Trim()
        if ($null -ne (Get-Command Get-MaskedLine -ErrorAction SilentlyContinue)) { $detail = Get-MaskedLine $detail }
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) + '...' }
        $detail = ': ' + $detail
    }
    if ($Status -eq 'OK') { Write-Host ('       готово за {0}' -f $time) -ForegroundColor DarkGreen }
    elseif ($Status -eq 'WARN') { Write-Host ('       кончилось за {0}{1}' -f $time, $detail) -ForegroundColor DarkYellow }
    else { Write-Host ('       не вышло за {0}{1}' -f $time, $detail) -ForegroundColor Red }
    if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'step'; title = $Title; status = $Status; elapsed = $whole } }
}

function Send-UiClose {
    # Просьба к ci.exe закрыться, когда этот скрипт кончится без ошибки; Restart - и сразу открыть ci заново: ci.exe
    # запускает тот ci.exe, что лежит в папке гейта, в этом же окне. Шлёт меню после обновления гейта: скрипты и
    # ci.exe на диске уже новые, а работают прежние. ci.exe старше этой правки (20.11.2026) события не знает и остаётся на
    # экране «готово». Без ci.exe ничего не делает.
    param([switch]$Restart)
    if (-not $script:UiChannelDir) { return }
    Send-UiEvent @{ kind = 'close'; restart = [bool]$Restart }
}

function Send-UiSubPlan {
    # Шаги внутри длинного шага (самопроверка): ci.exe рисует их вторым трубопроводом рядом с первым.
    # Blocks - строки «сделано/всего/ОК/ошибок/внимание/пропусков|имя» (заголовок части журнала, @@block).
    # Known - что из ошибок, предупреждений и пропусков шага уже есть в эталоне: «имя шага -> три числа».
    # ci.exe красит шаг только по новому, известное показывает отдельно - как это посчитает вердикт.
    # Шлётся только когда что-то поменялось. Без ci.exe ничего не делает.
    param([string]$Title, [string]$Current, [string]$Task, [string[]]$Blocks, $Known = $null)
    if (-not $script:UiChannelDir) { return }
    $knownText = ''
    if ($null -ne $Known) { $knownText = (@($Known.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, (@($Known[$_]) -join '/') }) -join ';') }
    $signature = $Title + '#' + $Current + '#' + $Task + '#' + ($Blocks -join ';') + '#' + $knownText
    if ($signature -eq $script:UiSubPlanSent) { return }
    $script:UiSubPlanSent = $signature
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in $Blocks) {
        $bar = $line.IndexOf('|')
        if ($bar -lt 0) { continue }
        $numbers = @($line.Substring(0, $bar) -split '/' | ForEach-Object { $value = 0; [void][int]::TryParse($_, [ref]$value); $value })
        while ($numbers.Count -lt 6) { $numbers += 0 }
        $name = $line.Substring($bar + 1)
        $knownNumbers = @(0, 0, 0)
        if ($null -ne $Known -and $Known.ContainsKey($name)) { $knownNumbers = @($Known[$name]) }
        $list.Add(@{ name = $name; done = $numbers[0]; total = $numbers[1]; ok = $numbers[2]; err = $numbers[3]; warn = $numbers[4]; skip = $numbers[5]
                knownErr = [int]$knownNumbers[0]; knownWarn = [int]$knownNumbers[1]; knownSkip = [int]$knownNumbers[2] })
    }
    Send-UiEvent @{ kind = 'subplan'; title = $Title; current = $Current; text = $Task; blocks = @($list.ToArray()) }
}


function Get-UiField {
    # Поле ответа ci.exe; если его нет - значение по умолчанию (StrictMode не даёт читать отсутствующее).
    param($Object, [string]$Name, $Default)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Register-UiProcess {
    # Только процессы, запущенные самим гейтом. Удерживаем дескриптор, в том числе у фоновых исполнителей.
    param([Diagnostics.Process]$Process)
    if (-not $UiStopState.Path) { return }
    for ($i = $UiStopState.Children.Count - 1; $i -ge 0; $i--) {
        if ($UiStopState.Children[$i].HasExited) { $UiStopState.Children.RemoveAt($i) }
    }
    $null = $Process.Handle
    $UiStopState.Children.Add($Process)
    Test-UiStop
}

function Test-UiStop {
    # Файл принадлежит ci.exe и действует до выхода из этого канала, в том числе во вложенном run.ps1.
    if (-not $UiStopState.Path -or $UiStopState.Stopping -or -not [IO.File]::Exists($UiStopState.Path)) { return }
    foreach ($child in $UiStopState.Children) {
        if ($child.HasExited) { continue }
        try {
            # В Windows PowerShell 5.1 Kill() завершает только корень. У Git и запуска платформы бывают дочерние процессы.
            $null = & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $child.Id /T /F 2>&1
        } catch { }
        try {
            if (-not $child.HasExited) { $child.Kill() }
            if (-not $child.WaitForExit(3000)) { Write-Warning ("Процесс {0} не подтвердил завершение." -f $child.Id) }
        } catch { if (-not $child.HasExited) { Write-Warning ("Не удалось завершить процесс {0}: {1}" -f $child.Id, $_.Exception.Message) } }
    }
    if ($UiStopState.Boundary) {
        # Выход из рабочего блока проходит через finally. Обычный catch шага не сможет принять q за сбой и повторить запись.
        $UiStopState.Stopping = $true
        break GateUiWork
    }
    throw [OperationCanceledException]::new('остановлено из интерфейса ci.exe')
}

function Wait-UiDelay {
    param([int]$Seconds)
    if (-not $UiStopState.Path) { Start-Sleep -Seconds $Seconds; return }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Test-UiStop
        $left = $Seconds * 1000 - $timer.ElapsedMilliseconds
        if ($left -le 0) { return }
        Start-Sleep -Milliseconds ([Math]::Min(250, $left))
    } while ($true)
}

function Test-UiCanAsk {
    # Можно ли спросить человека: из ci.exe - всегда, иначе - если есть консоль.
    if ($script:UiChannelDir) { return $true }
    $canAsk = $false
    try { $canAsk = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected } catch { $canAsk = $false }
    return $canAsk
}

# ** Хлебников С.Ю. 20261120 Вопрос оператору и время до ответа - в журнал прогона, если у скрипта он есть (Write-RunLog
# в run.ps1 и deploy.ps1), и в ci.exe, и в консоли: разбор времени (timeline.ps1) отделяет ожидание человека от работы
# гейта. Polled - вопрос снят без ответа (дождались сами, Poll).
function Get-UiTelemetryQuestion {
    param([string]$Header, [string]$Kind, [bool]$Secret)
    if ($Secret) { return 'Введите секретное значение в интерфейсе гейта' }
    switch -Regex ($Header) {
        '^Открыт конфигуратор |^В .+ открыт конфигуратор' { return 'Конфигуратор открыт. Ждать закрытия или завершить сеанс?' }
        '^В .+ есть сеансы|^Обновлению БД .+ мешают' { return 'Есть активные сеансы. Как продолжить?' }
        '^В .+ правки после прошлой загрузки из git' { return 'После загрузки из Git появились правки. Что сделать?' }
        '^Правки .+ сохранены в PR' { return 'Правки сохранены в PR. Продолжить загрузку?' }
        '^Правки .+ из pull request' { return 'Правки из PR ещё не слиты. Продолжить загрузку?' }
        '^Загрузить в .+ прогоном гейта' { return 'Загрузить изменения из Git прогоном гейта?' }
        '^Выгрузить (правки|снимок карточек)' { return 'Выгрузить изменения и открыть PR?' }
        '^Это рабочая база' { return 'Подтвердите цель операции в интерфейсе гейта' }
        '^Принять новое прогона' { return 'Принять новое в эталон?' }
        '^Каким расширениям|^Какие (расширения|обработки|внешние обработки)|^Что грузим' { return 'Какие элементы включить в операцию?' }
        '^Продолжить прогон .+: с какого шага' { return 'С какого шага продолжить прогон?' }
        '^Продолжить прогон' { return 'Продолжить прогон?' }
        '^Проверить базу не с чем|^Проверить базу не получилось' { return 'Подтвердите, что база не менялась после предыдущего прогона' }
        '^Закрыть .+ для пользователей: когда' { return 'Когда закрыть базу для пользователей?' }
        '^Вход в .+ закрыть до какого времени|^Блокировка начала сеансов' { return 'До какого времени закрыть вход?' }
        '^Пользователи .+ предупреждены' { return 'Пользователи предупреждены. Как поступить с открытыми сеансами?' }
        '^Закрыть |^Закрыть вход' { return 'Подтвердить закрытие базы?' }
        '^Открыть ' { return 'Открыть вход в базу?' }
        '^Снять блокировки|^Блокировки ' { return 'Что сделать с блокировками базы?' }
        '^Обновить .+, хотя|^Готовить обновление .+, хотя' { return 'Продолжить с замечаниями гейта?' }
        '^Обновление гейта из |^Доступен гейт |^Поставить ' { return 'Какую версию гейта установить?' }
        '^Обновление |^Подготовка обновления' { return 'Как выполнить обновление?' }
        '^Проверки нашли проблемы' { return 'Проверки нашли проблемы. Оставить обновление?' }
        '^Вернуть расширения|^Откатить' { return 'Откатить изменения?' }
        '^Какие необновлённые|^Необновлённых нет' { return 'Какие расширения загрузить?' }
        '^Комплект в ' { return 'Оставить загруженный комплект или откатить?' }
        '^Результат - выше' { return 'Вы закончили просмотр результата?' }
    }
    switch ($Kind) {
        'confirm' { return 'Подтвердить действие?' }
        'many' { return 'Какие пункты выбрать?' }
        'one' { return 'Какой вариант выбрать?' }
        'view' { return 'Завершить просмотр?' }
        'text' { return 'Введите значение в интерфейсе гейта' }
    }
}

function Get-UiTelemetryOption {
    param([string]$Label, [int]$Index)
    # Возвращаем только константы; к произвольному элементу списка отсылаем по порядковому номеру.
    switch -Regex ($Label) {
        '^Отмена: сначала слить' { return 'Сначала слить PR' }
        '^Отмена$|^Отменить$' { return 'Отмена' }
        '^Выйти$|^Нет, выйти$' { return 'Выйти' }
        '^Выгрузить правки temp в Git' { return 'Выгрузить правки в PR' }
        '^Загрузить .+ всё равно:' { return 'Загрузить поверх правок' }
        '^Завершить без загрузки$' { return 'Завершить без загрузки' }
        '^Продолжить загрузку из Git$' { return 'Продолжить загрузку из Git' }
        '^Закрыть отсюда' { return 'Закрыть конфигуратор' }
        '^Завершить сеансы|^Поставить блокировку начала сеансов' { return 'Завершить сеансы и продолжить' }
        '^Продолжить так$' { return 'Продолжить с открытыми сеансами' }
        '^Повторить' { return 'Повторить' }
        '^Не повторять' { return 'Не повторять' }
        '^Да(,|$)' { return 'Да' }
        '^Нет(,|$)' { return 'Нет' }
        '^Выгрузить$' { return 'Выгрузить' }
        '^Загрузить$' { return 'Загрузить' }
        '^Установить$' { return 'Установить' }
        '^Обновить$' { return 'Обновить' }
        '^Продолжить$' { return 'Продолжить' }
        '^Откатить' { return 'Откатить' }
        '^Оставить$' { return 'Оставить' }
        '^Вернуться в меню$' { return 'Вернуться в меню' }
        default { return ('Пункт {0}' -f ($Index + 1)) }
    }
}

function Start-UiAskLog {
    param([string]$Header, [string]$Kind, [string[]]$Labels = @(), [bool]$Secret = $false)
    if ($script:UiDeployPipelineActive) { Set-DeployPipelineWait -Kind operator -Active $true }
    $question = Get-UiTelemetryQuestion $Header $Kind $Secret
    $state = [pscustomobject]@{ Watch = [System.Diagnostics.Stopwatch]::StartNew(); Logged = $false
        WaitId = [guid]::NewGuid().ToString('N'); Owner = $script:UiOperation; Outcome = 'interrupted'; Selected = @() }
    if ($state.Owner) {
        $options = @(for ($i = 0; $i -lt $Labels.Count; $i++) { Get-UiTelemetryOption $Labels[$i] $i })
        Write-OperationEvent $state.Owner 'step' @{status='waitingForOperator';waitId=$state.WaitId;questionKind=$Kind;question=$question;options=$options}
    }
    if ($null -ne (Get-Command -Name 'Write-RunLog' -CommandType Function -ErrorAction SilentlyContinue)) {
        try { Write-RunLog ('Вопрос оператору: ' + $question); $state.Logged = $true } catch { $state.Logged = $false }
    }
    return $state
}

function Stop-UiAskLog {
    param($State)
    if ($null -eq $State) { return }
    if ($script:UiDeployPipelineActive) { Set-DeployPipelineWait -Kind operator -Active $false }
    $seconds = [int]$State.Watch.Elapsed.TotalSeconds
    if ($State.Owner) {
        Write-OperationEvent $State.Owner 'step' @{status='resumed';waitId=$State.WaitId;answer=$State.Outcome;selected=$State.Selected;elapsedSeconds=$seconds}
    }
    if (-not $State.Logged) { return }
    $askText = 'Ответ оператора через {0} с'
    if ($State.Outcome -ne 'answered') { $askText = 'Вопрос снят без ответа через {0} с' }
    try { Write-RunLog ($askText -f $seconds) } catch { }
}
# ** Хлебников С.Ю. 20261120 конец

function Request-UiAnswer {
    # Вопрос в ci.exe и ожидание ответа. Poll - проверка раз в 3 секунды: вернула непустое - вопрос снимается,
    # ответ - объект с полем polled.
    param([hashtable]$Question, [scriptblock]$Poll = $null, [scriptblock]$OnIdle = $null)
    Test-UiStop
    $script:UiQuestionId++
    $id = $script:UiQuestionId
    $Question['id'] = $id
    $Question['poll'] = ($null -ne $Poll)
    $answerFile = Join-Path $script:UiChannelDir ("a-{0}.json" -f $id)
    if (Test-Path -LiteralPath $answerFile) { Remove-Item -LiteralPath $answerFile -Force }
    $kind = [string]$Question.kind
    $labels = @()
    if ($kind -in @('one','many')) { $labels = @($Question.items) }
    elseif ($kind -eq 'confirm') { $labels = @($Question.yes, $Question.no) }
    $askLog = Start-UiAskLog $Question.header $kind $labels ([bool]$Question['secret'])
    try {
        Send-UiEvent $Question
        $nextPoll = (Get-Date).AddSeconds(3)
        while ($true) {
            Test-UiStop
            if (Test-Path -LiteralPath $answerFile) {
                if ($env:CI_FAST_POLL -ne '1') { Start-Sleep -Milliseconds 50 }
                $text = [System.IO.File]::ReadAllText($answerFile, [System.Text.Encoding]::UTF8)
                Remove-Item -LiteralPath $answerFile -Force -ErrorAction SilentlyContinue
                $answer = $text | ConvertFrom-Json -ErrorAction Stop
                if ([bool](Get-UiField $answer 'cancel' $false)) { $askLog.Outcome = 'cancelled' }
                elseif ($kind -eq 'view') { $askLog.Outcome = 'closed' }
                else {
                    if ($kind -eq 'confirm') {
                        if ([bool](Get-UiField $answer 'yes' $false)) { $askLog.Selected = @(0) } else { $askLog.Selected = @(1) }
                    }
                    elseif ($kind -in @('one','many')) {
                        $key = 'index'
                        if ($kind -eq 'many') { $key = 'indexes' }
                        $indices = foreach ($item in @(Get-UiField $answer $key @())) {
                            $index = -1
                            if ([int]::TryParse([string]$item, [ref]$index) -and $index -ge 0 -and $index -lt $labels.Count) { $index }
                        }
                        $askLog.Selected = @($indices | Where-Object { $null -ne $_ } | Sort-Object -Unique)
                    }
                    $askLog.Outcome = 'answered'
                    if ($kind -in @('one','many') -and -not $askLog.Selected.Count -and -not $Question['allowEmpty']) { $askLog.Outcome = 'cancelled' }
                }
                return $answer
            }
            # Уведомление дополняет открытый вопрос, сохраняя выбор и его номер. Сначала принимаем ввод.
            if ($null -ne $OnIdle -and (& $OnIdle $id)) { $OnIdle = $null }
            if ($null -ne $Poll -and (Get-Date) -ge $nextPoll) {
                $nextPoll = (Get-Date).AddSeconds(3)
                $polled = ''
                try { $polled = [string](& $Poll) } catch { $polled = '' }
                if ($polled) {
                    Send-UiEvent @{ kind = 'cancel'; id = $id }
                    $askLog.Outcome = 'automatic'
                    return [pscustomobject]@{ polled = $polled }
                }
            }
            Start-Sleep -Milliseconds $(if ($env:CI_FAST_POLL -eq '1') { 15 } else { 200 })
        }
    }
    finally { Stop-UiAskLog $askLog }
}

function Update-UiSessionList {
    param([string[]]$Lines, [string]$Header)
    $signature = $Lines -join "`n"
    if ($script:UiSessionSignature -ceq $signature) { return }
    $script:UiSessionSignature = $signature
    if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'sessions'; id = $script:UiQuestionId; lines = @($Lines); header = $Header } }
    else { foreach ($line in $Lines) { Write-Host ('  ' + $line) } }
}

function Read-UiChoice {
    # Вопрос с вариантами-клавишами. Keys и Labels - параллельные массивы. Poll - как у Request-UiAnswer:
    # вернула непустое - это и есть ответ. Esc в ci.exe - CancelKey.
    # Dock - в ci.exe кнопками внизу экрана, а не окном поверх (журнал над вопросом виден); DefaultKey - на каком
    # варианте стоит выбор сразу. Danger - номера опасных вариантов (откат): в ci.exe щелчок мышью по ним
    # срабатывает только со второго раза.
    param([string]$Header, [string[]]$Keys, [string[]]$Labels, [scriptblock]$Poll = $null, [string]$CancelKey = '', [string[]]$Notes = @(),
        [switch]$Dock, [string]$DefaultKey = '', [int[]]$Danger = @(), [string[]]$SessionLines = @())
    $script:UiSessionSignature = $SessionLines -join "`n"
    if ($script:UiChannelDir) {
        $question = @{ kind = 'one'; header = $Header; items = @($Labels); notes = @($Notes) }
        if ($SessionLines.Count) { $question['lines'] = @($SessionLines) }
        if ($Dock) { $question['style'] = 'dock' }
        if ($Danger.Count -gt 0) { $question['danger'] = @($Danger) }
        if ($DefaultKey) { $question['preselected'] = @([array]::IndexOf($Keys, $DefaultKey)) }
        $answer = Request-UiAnswer -Question $question -Poll $Poll
        $polled = [string](Get-UiField $answer 'polled' '')
        if ($polled) { return $polled }
        if ([bool](Get-UiField $answer 'cancel' $false)) { return $CancelKey }
        $index = [int](Get-UiField $answer 'index' -1)
        if ($index -ge 0 -and $index -lt $Keys.Count) { return $Keys[$index] }
        return $CancelKey
    }
    Write-Host ('  ' + $Header)
    foreach ($note in $Notes) { if ($note) { Write-Host ('  ' + $note) -ForegroundColor DarkGray } }
    for ($i = 0; $i -lt $Keys.Count; $i++) { Write-Host ("  {0} - {1}" -f $Keys[$i], $Labels[$i]) }
    Write-Host -NoNewline ('  Что сделать ({0}): ' -f ($Keys -join ', '))
    $askLog = Start-UiAskLog $Header 'one' $Labels
    try {
        $nextCheck = (Get-Date).AddSeconds(3)
        while ($true) {
            if ([Console]::KeyAvailable) {
                $typed = [string]([Console]::ReadKey($true)).KeyChar
                for ($i = 0; $i -lt $Keys.Count; $i++) {
                    if ($Keys[$i] -eq $typed) {
                        $askLog.Outcome = 'answered'
                        $askLog.Selected = @($i)
                        Write-Host $typed
                        return $typed
                    }
                }
                continue
            }
            if ($null -ne $Poll -and (Get-Date) -ge $nextCheck) {
                $nextCheck = (Get-Date).AddSeconds(3)
                $polled = ''
                try { $polled = [string](& $Poll) } catch { $polled = '' }
                if ($polled) { $askLog.Outcome = 'automatic'; Write-Host ''; return $polled }
            }
            Start-Sleep -Milliseconds $(if ($env:CI_FAST_POLL -eq '1') { 15 } else { 200 })
        }
    }
    finally { Stop-UiAskLog $askLog }
}

function Read-UiText {
    # Строка текста. В ci.exe - поле ввода; Esc - пустая строка ($null с -CancelAsNull).
    # Default - что уже стоит в поле; Secret - ввод пароля, символы не видны.
    param([string]$Prompt, [string]$Default = '', [switch]$Secret, [switch]$CancelAsNull)
    if ($script:UiChannelDir) {
        $answer = Request-UiAnswer -Question @{ kind = 'text'; header = $Prompt; value = $Default; secret = [bool]$Secret }
        if ([bool](Get-UiField $answer 'cancel' $false)) { if ($CancelAsNull) { return $null } else { return '' } }
        return [string](Get-UiField $answer 'text' '')
    }
    $askLog = Start-UiAskLog $Prompt 'text' @() ([bool]$Secret)
    try {
        if ($Secret) {
            $secure = Read-Host ('  ' + $Prompt) -AsSecureString
            $askLog.Outcome = 'answered'
            return (New-Object System.Management.Automation.PSCredential('user', $secure)).GetNetworkCredential().Password
        }
        $shownPrompt = $Prompt
        if ($Default) { $shownPrompt = "{0} [Enter - оставить «{1}», - - очистить]" -f $Prompt, $Default }
        $typed = [string](Read-Host ('  ' + $shownPrompt))
        $askLog.Outcome = 'answered'
        if ($Default -and $typed -eq '') { return $Default }
        if ($Default -and $typed -eq '-') { return '' }
        return $typed
    }
    finally { Stop-UiAskLog $askLog }
}

function Show-UiTitle {
    # Заголовок в рамке. Kind: info, ok, warn, bad.
    param([string]$Text, [string]$Kind = 'info', [string[]]$More = @())
    if ($script:UiChannelDir) { Send-UiEvent @{ kind = 'title'; style = $Kind; text = $Text; more = @($More | Where-Object { $_ }) }; return }
    $hostColors = @{ info = 'Cyan'; ok = 'Green'; warn = 'Yellow'; bad = 'Red' }
    Write-Host ''
    Write-Host $Text -ForegroundColor $hostColors[$Kind]
    foreach ($line in $More) { if ($line) { Write-Host ('  ' + $line) } }
}

function ConvertTo-UiStyleName {
    param([string]$Color = 'Gray')
    switch ($Color) {
        'Green'      { return 'ok' }
        'DarkGreen'  { return 'ok' }
        'Yellow'     { return 'warn' }
        'DarkYellow' { return 'warn' }
        'Red'        { return 'bad' }
        'DarkRed'    { return 'bad' }
        'Cyan'       { return 'accent' }
        'DarkCyan'   { return 'accent' }
        'DarkGray'   { return 'dim' }
        'White'      { return 'bold' }
        default      { return '' }
    }
}

function Get-UiChannelDir {
    # Работает и при вызове из дочернего скрипта (& report.ps1), где свой $script:UiChannelDir не задан.
    $var = Get-Variable -Name 'UiChannelDir' -ErrorAction SilentlyContinue
    if ($null -eq $var -or $null -eq $var.Value) { return '' }
    return [string]$var.Value
}

function Write-UiSection {
    # Заголовок раздела журнала: в ci.exe рисуется с линией «── Заголовок ────», в консоли - цветом.
    # Текст остаётся обычной строкой stdout (совместимо с тестами и перенаправлением).
    param([string]$Title, [string]$Style = 'accent')
    if (-not $Title) { return }
    if (Get-UiChannelDir) {
        Send-UiEvent @{ kind = 'next'; as = 'section'; style = $Style }
        Write-Host $Title
        return
    }
    $hostColor = switch ($Style) {
        'ok'   { 'Green' }
        'warn' { 'Yellow' }
        'bad'  { 'Red' }
        'dim'  { 'DarkGray' }
        default { 'Cyan' }
    }
    Write-Host ''
    Write-Host $Title -ForegroundColor $hostColor
}

function Write-UiStyled {
    # Строка журнала с цветом, сохраняющимся в ci.exe (в Windows PowerShell Write-Host теряет цвета в pipe).
    param([string]$Text, [string]$Color = 'Gray', [string]$Style = '')
    if (Get-UiChannelDir) {
        $resolved = $Style
        if (-not $resolved) { $resolved = ConvertTo-UiStyleName $Color }
        if ($resolved) { Send-UiEvent @{ kind = 'next'; as = 'line'; style = $resolved } }
        Write-Host $Text
        return
    }
    Write-Host $Text -ForegroundColor $Color
}

function Write-UiFold {
    # Сворачиваемый блок деталей (кат): в ci.exe по умолчанию свёрнут в одну кликабельную строку «► Заголовок · сводка»,
    # раскрывается кликом мыши или клавишей d. В обычной консоли выводит заголовок и первые ConsoleLimit строк.
    param(
        [string]$Title,
        [string]$Summary = '',
        [string[]]$Lines = @(),
        [string]$Style = 'dim',
        [switch]$Expanded,
        [int]$ConsoleLimit = 5
    )
    $items = @($Lines | Where-Object { $null -ne $_ })
    if ($items.Count -eq 0) { return }
    if (Get-UiChannelDir) {
        Send-UiEvent @{ kind = 'fold'; text = $Title; summary = $Summary; style = $Style; lines = $items; expanded = [bool]$Expanded }
        return
    }
    $head = "  $Title"
    if ($Summary) { $head += " · $Summary" }
    $hostColor = switch ($Style) {
        'ok'     { 'Green' }
        'warn'   { 'Yellow' }
        'bad'    { 'Red' }
        'accent' { 'Cyan' }
        default  { 'DarkGray' }
    }
    Write-Host $head -ForegroundColor $hostColor
    $shown = if ($Expanded -or $ConsoleLimit -le 0) { $items.Count } else { [Math]::Min($ConsoleLimit, $items.Count) }
    for ($i = 0; $i -lt $shown; $i++) {
        Write-Host ('    ' + $items[$i]) -ForegroundColor DarkGray
    }
    if ($items.Count -gt $shown) {
        Write-Host ("    ... и ещё {0}" -f ($items.Count - $shown)) -ForegroundColor DarkGray
    }
}

function Get-UiKeyIndex {
    # Номер пункта по нажатой клавише (1-9, потом a-z); -1 - не клавиша пункта. В русской раскладке
    # буква берётся по самой клавише (ф - это a), как в ci.exe.
    param([System.ConsoleKeyInfo]$KeyInfo)
    $index = [array]::IndexOf($script:UiKeys, ([string]$KeyInfo.KeyChar).ToLowerInvariant())
    if ($index -lt 0) {
        $keyName = ([string]$KeyInfo.Key).ToLowerInvariant()
        if ($keyName.Length -eq 1) { $index = [array]::IndexOf($script:UiKeys, $keyName) }
    }
    return $index
}

function Select-UiOne {
    # Один пункт из списка. Возвращает номер пункта (с нуля) или -1, если выбор отменили (Esc, 0).
    # Danger - номера опасных пунктов (откат рабочей): в ci.exe они в красной рамке с ▲!, в консоли - красные, с «!!!».
    # Sections - заголовки групп, по одному на пункт: непустой - с этого пункта начинается группа (строка-заголовок
    # перед ним, выбрать её нельзя). Keys - своя клавиша у каждого пункта (из 1-9, a-z) вместо порядковой: клавиша
    # пункта не зависит от того, какие пункты показаны сейчас (меню гейта). Hints - пояснение пункта: переменное
    # (какой прогон, какая версия) и подробности серым рядом с подписью, сама подпись при этом не меняется; пустое -
    # нет. Все три действуют, только если их столько же, сколько пунктов.
    param([string]$Header, [string[]]$Items, [string[]]$Notes = @(), [int[]]$Danger = @(), [string[]]$Sections = @(), [string[]]$Keys = @(), [string[]]$Hints = @(),
        [switch]$MainMenu, [scriptblock]$OnIdle = $null)
    if ($Items.Count -eq 0) { return -1 }
    $hasSections = ($Sections.Count -eq $Items.Count)
    $hasKeys = ($Keys.Count -eq $Items.Count)
    $hasHints = ($Hints.Count -eq $Items.Count)
    if ($script:UiChannelDir) {
        $question = @{ kind = 'one'; header = $Header; items = @($Items); notes = @($Notes | Where-Object { $_ }); danger = @($Danger) }
        if ($MainMenu) { $question['style'] = 'main-menu' }
        if ($hasSections) { $question['sections'] = @($Sections) }
        if ($hasKeys) { $question['keys'] = @($Keys) }
        if ($hasHints) { $question['hints'] = @($Hints) }
        $answer = Request-UiAnswer -Question $question -OnIdle $OnIdle
        if ([bool](Get-UiField $answer 'cancel' $false)) { return -1 }
        $index = [int](Get-UiField $answer 'index' -1)
        if ($index -ge 0 -and $index -lt $Items.Count) { return $index }
        return -1
    }
    $shownItems = @(for ($i = 0; $i -lt $Items.Count; $i++) { if ($Danger -contains $i) { '!!! ' + $Items[$i] + ' !!!' } else { $Items[$i] } })
    Write-Host ''
    Write-Host ('  ' + $Header)
    foreach ($note in $Notes) { if ($note) { Write-Host ('  ' + $note) -ForegroundColor DarkGray } }
    $shown = [Math]::Min($Items.Count, $script:UiKeys.Count)
    if ($hasKeys) { $shown = $Items.Count }
    for ($i = 0; $i -lt $shown; $i++) {
        if ($hasSections -and $Sections[$i]) { Write-Host ('  ' + $Sections[$i].ToUpper()) -ForegroundColor Cyan }
        $itemKey = $script:UiKeys[$i]
        if ($hasKeys) { $itemKey = $Keys[$i] }
        $itemHint = ''
        if ($hasHints -and $Hints[$i]) { $itemHint = '  ' + $Hints[$i] }
        if ($Danger -contains $i) { Write-Host -NoNewline ("    {0} - {1}" -f $itemKey, $shownItems[$i]) -ForegroundColor Red }
        else { Write-Host -NoNewline ("    {0} - {1}" -f $itemKey, $shownItems[$i]) }
        Write-Host $itemHint -ForegroundColor DarkGray
    }
    Write-Host '    0 - отмена'
    Write-Host -NoNewline '  Выбор: '
    $askLog = Start-UiAskLog $Header 'one' @($Items | Select-Object -First $shown)
    try {
        while ($true) {
            $keyInfo = [Console]::ReadKey($true)
            if ([string]$keyInfo.KeyChar -eq '0') { $askLog.Outcome = 'cancelled'; Write-Host '0'; return -1 }
            $index = Get-UiKeyIndex $keyInfo
            if ($hasKeys) {
                # Свои клавиши: нажатая клавиша - в её букву (в любой раскладке), буква - в пункт.
                if ($index -lt 0) { continue }
                $index = [array]::IndexOf($Keys, $script:UiKeys[$index])
                if ($index -ge 0) { $askLog.Outcome = 'answered'; $askLog.Selected = @($index); Write-Host $Keys[$index]; return $index }
                continue
            }
            if ($index -ge 0 -and $index -lt $shown) { $askLog.Outcome = 'answered'; $askLog.Selected = @($index); Write-Host $script:UiKeys[$index]; return $index }
        }
    }
    finally { Stop-UiAskLog $askLog }
}

function Select-UiMany {
    # Несколько пунктов. Возвращает номера отмеченных (с нуля); $null - отмена. Пустой выбор не принимается,
    # если нет AllowEmpty; с ним Enter без отметок - ответ «ни одного»: пустой массив (не $null - это отмена).
    # Вызывать без @(): пустой массив возвращается запятой.
    # Groups - на каждый пункт имена расширений через «|»: пункты с общим именем взаимоисключающие, отметка
    # одного снимает отметку с другого (в ci.exe и в консоли).
    param([string]$Header, [string[]]$Items, [int[]]$Preselected = @(), [string[]]$Notes = @(), [string[]]$Groups = @(), [switch]$AllowEmpty)
    if ($Items.Count -eq 0) { return $null }
    if ($script:UiChannelDir) {
        $question = @{ kind = 'many'; header = $Header; items = @($Items); preselected = @($Preselected); notes = @($Notes | Where-Object { $_ }) }
        if ($Groups.Count -eq $Items.Count) { $question['groups'] = @($Groups) }
        if ($AllowEmpty) { $question['allowEmpty'] = $true }
        $answer = Request-UiAnswer -Question $question
        if ([bool](Get-UiField $answer 'cancel' $false)) { return $null }
        $picked = @(@(Get-UiField $answer 'indexes' @()) | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 0 -and $_ -lt $Items.Count } | Sort-Object -Unique)
        if ($picked.Count -eq 0) {
            if ($AllowEmpty) { return , ([int[]]@()) }
            return $null
        }
        return [int[]]$picked
    }
    $shown = [Math]::Min($Items.Count, $script:UiKeys.Count)
    $marks = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($index in $Preselected) { if ($index -ge 0 -and $index -lt $shown) { $null = $marks.Add($index) } }
    $askLog = Start-UiAskLog $Header 'many' @($Items | Select-Object -First $shown)
    try {
        while ($true) {
            Write-Host ''
            Write-Host ('  ' + $Header)
            foreach ($note in $Notes) { if ($note) { Write-Host ('  ' + $note) -ForegroundColor DarkGray } }
            if ($AllowEmpty) { Write-Host '  Клавиша ставит и снимает отметку, Enter - дальше (можно без отметок), 0 - отмена:' }
            else { Write-Host '  Клавиша ставит и снимает отметку, Enter - старт, 0 - отмена:' }
            for ($i = 0; $i -lt $shown; $i++) {
                $box = '[ ]'
                if ($marks.Contains($i)) { $box = '[x]' }
                Write-Host ("    {0} {1} {2}" -f $script:UiKeys[$i], $box, $Items[$i])
            }
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq [ConsoleKey]::Enter) {
                if ($marks.Count -gt 0) {
                    $askLog.Selected = @($marks | Sort-Object)
                    $askLog.Outcome = 'answered'
                    return [int[]]$askLog.Selected
                }
                if ($AllowEmpty) { $askLog.Outcome = 'answered'; return , ([int[]]@()) }
                Write-Host '  Ничего не отмечено.' -ForegroundColor Yellow
                continue
            }
            if ([string]$key.KeyChar -eq '0') { $askLog.Outcome = 'cancelled'; return $null }
            $index = Get-UiKeyIndex $key
            if ($index -lt 0 -or $index -ge $shown) { continue }
            if ($marks.Contains($index)) { $null = $marks.Remove($index); continue }
            if ($Groups.Count -eq $Items.Count -and $Groups[$index]) {
                $mine = @($Groups[$index] -split '\|' | Where-Object { $_ })
                foreach ($other in @($marks)) {
                    $theirs = @($Groups[$other] -split '\|' | Where-Object { $_ })
                    if (@($mine | Where-Object { $theirs -contains $_ }).Count -gt 0) {
                        $null = $marks.Remove($other)
                        Write-Host ("  снято: {0} - у расширения одно обновление" -f $Items[$other]) -ForegroundColor DarkYellow
                    }
                }
            }
            $null = $marks.Add($index)
        }
    }
    finally { Stop-UiAskLog $askLog }
}

function Wait-UiAcknowledge {
    # Результат действия выведен - ждать, пока человек его посмотрит, и только потом снова меню. Общее правило:
    # после вывода меню не открывается само. В ci.exe - кнопка внизу экрана (журнал над ней листается),
    # в консоли - любая клавиша. Без человека (ночной запуск) - не ждать.
    param([string]$Label = 'Вернуться в меню')
    if (-not (Test-UiCanAsk)) { return }
    if ($script:UiChannelDir) {
        $null = Read-UiChoice -Header 'Результат - выше, журнал листается. Посмотрел?' -Keys @('1') -Labels @($Label) -CancelKey '1' -Dock
        return
    }
    Write-Host ''
    Write-Host ('  -- любая клавиша: {0} --' -f $Label.ToLower()) -ForegroundColor DarkGray
    $askLog = Start-UiAskLog 'Результат - выше' 'view'
    try { $null = [Console]::ReadKey($true); $askLog.Outcome = 'closed' }
    finally { Stop-UiAskLog $askLog }
}

function Confirm-Ui {
    # Да или нет. Возвращает $true, $false или $null (отмена: Esc в ci.exe).
    # DangerYes - «да» опасно (откат): в ci.exe щелчок мышью по нему срабатывает только со второго раза.
    # DefaultNo - Enter в ci.exe выбирает «нет» (выбор, который ничего не меняет).
    param([string]$Question, [string]$Yes = 'Да', [string]$No = 'Нет', [switch]$DangerYes, [switch]$DefaultNo)
    if ($script:UiChannelDir) {
        # Не $question: это тот же параметр $Question (имена переменных без учёта регистра).
        $uiQuestion = @{ kind = 'confirm'; header = $Question; yes = $Yes; no = $No }
        if ($DangerYes) { $uiQuestion['danger'] = @(0) }
        if ($DefaultNo) { $uiQuestion['defaultNo'] = $true }
        $answer = Request-UiAnswer -Question $uiQuestion
        if ([bool](Get-UiField $answer 'cancel' $false)) { return $null }
        return [bool](Get-UiField $answer 'yes' $false)
    }
    Write-Host ''
    Write-Host ('  ' + $Question)
    Write-Host ("    1 - {0}" -f $Yes)
    Write-Host ("    2 - {0}" -f $No)
    Write-Host -NoNewline '  Выбор: '
    $askLog = Start-UiAskLog $Question 'confirm' @($Yes,$No)
    try {
        while ($true) {
            $typed = [string]([Console]::ReadKey($true)).KeyChar
            if ($typed -eq '1') { $askLog.Outcome = 'answered'; $askLog.Selected = @(0); Write-Host '1'; return $true }
            if ($typed -eq '2') { $askLog.Outcome = 'answered'; $askLog.Selected = @(1); Write-Host '2'; return $false }
        }
    }
    finally { Stop-UiAskLog $askLog }
}

function Show-UiPager {
    # Длинный текст: в ci.exe - окно с прокруткой, в консоли - страницами.
    param([string[]]$Lines, [string]$Header = '')
    if ($script:UiChannelDir) { $null = Request-UiAnswer -Question @{ kind = 'view'; header = $Header; lines = @($Lines) }; return }
    $pageSize = 40
    try { $pageSize = [Math]::Max(10, [Console]::WindowHeight - 3) } catch { $pageSize = 40 }
    $askLog = Start-UiAskLog $Header 'view'
    try {
        Write-Host ''
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            $line = $Lines[$i]
            $color = 'Gray'
            if ($line.Contains('[КРАСН]')) { $color = 'Red' }
            elseif ($line.Contains('[ЖЁЛТ]') -or $line.Contains('[ВНИМ]')) { $color = 'Yellow' }
            elseif ($line -eq 'КОРОТКО' -or $line -match '^[А-ЯЁ ,()-]{6,}$') { $color = 'Cyan' }
            Write-Host $line -ForegroundColor $color
            if (($i + 1) % $pageSize -eq 0 -and $i + 1 -lt $Lines.Count) {
                Write-Host ("  -- строки {0} из {1}: любая клавиша - дальше, 0 - хватит --" -f ($i + 1), $Lines.Count) -ForegroundColor DarkGray
                if ([string]([Console]::ReadKey($true)).KeyChar -eq '0') { $askLog.Outcome = 'closed'; return }
            }
        }
        Write-Host '  -- конец, любая клавиша --' -ForegroundColor DarkGray
        $null = [Console]::ReadKey($true)
        $askLog.Outcome = 'closed'
    }
    finally { Stop-UiAskLog $askLog }
}

# ---------------------------------------------------------------------------------------------------------------
# Строка хода длинной операции. Одна строка перерисовывается на месте (возврат каретки), раз в 250 мс:
#  - известно, сколько сделано (задания самопроверки) - настоящая полоса и процент;
#  - известно, сколько шаг шёл в прошлых прогонах - полоса по времени, со знаком «~»;
#  - ничего не известно или шаг идёт дольше обычного - бегающий блок туда-обратно.
# По полосе всё время бегает блик: даже когда процент не меняется, видно, что скрипт жив.
# Символы - блоки ░▒▓█: они есть в Consolas и в шрифтах консоли по умолчанию.
# Если вывод перенаправлен в файл, анимации нет: строка раз в минуту.

$script:UiTick = 0
$script:UiLastMinuteLine = -1
$script:UiAnimate = $true
try { $script:UiAnimate = -not [Console]::IsOutputRedirected } catch { $script:UiAnimate = $false }

function Format-UiDuration {
    param([double]$Seconds)
    $span = [TimeSpan]::FromSeconds([Math]::Max(0, [Math]::Round($Seconds)))
    if ($span.TotalHours -ge 1) { return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($span.TotalHours), $span.Minutes, $span.Seconds) }
    return ('{0}:{1:00}' -f $span.Minutes, $span.Seconds)
}

function Get-UiRunRemaining {
    # Сколько осталось всего прогона, секунд (-1 - неизвестно), и сколько оставшихся шагов без статистики.
    # Считает скрипт, который подключил ui.ps1, своей функцией Get-RunRemainingSeconds; её нет - неизвестно.
    param([string]$Title, [double]$Elapsed, [double]$Expected)
    $unknownResult = [pscustomobject]@{ Seconds = -1; Unknown = 0 }
    if (-not (Get-Command -Name 'Get-RunRemainingSeconds' -CommandType Function -ErrorAction SilentlyContinue)) { return $unknownResult }
    try { return (Get-RunRemainingSeconds -Title $Title -Elapsed $Elapsed -Expected $Expected) } catch { return $unknownResult }
}

function Write-UiProgress {
    # Title - что идёт; Elapsed - секунд с начала; Expected - сколько шло обычно (0 - неизвестно);
    # Done и Total - сделано и всего (Total 0 - неизвестно); Detail - что именно сейчас.
    param([string]$Title, [double]$Elapsed, [double]$Expected = 0, [int]$Done = -1, [int]$Total = 0, [string]$Detail = '')
    if ($script:UiDeployPipelineActive) { Publish-DeployPipeline -Heartbeat }
    if ($script:UiOperation) {
        # Частота локальных записей также ограничена: Write-UiProgress вызывается каждые 250 мс.
        $now = [DateTime]::UtcNow
        if ($null -eq $script:UiTelemetryLast -or $script:UiTelemetryLast.Owner -ne $script:UiOperation -or
            $script:UiTelemetryLast.Title -ne $Title -or ($now - $script:UiTelemetryLast.Time).TotalSeconds -ge 15) {
            $fields = Get-UiTelemetryStep $Title
            $fields.status = 'running'
            $fields.elapsedSeconds = [int][Math]::Floor($Elapsed)
            if ($Done -ge 0 -and $Total -gt 0) { $fields.done = $Done; $fields.unitsTotal = $Total }
            $remaining = Get-UiRunRemaining -Title $Title -Elapsed $Elapsed -Expected $Expected
            if ($remaining.Seconds -ge 0 -and ($remaining.Seconds -gt 0 -or $remaining.Unknown -eq 0)) {
                $fields.etaSeconds = [int]$remaining.Seconds
                $fields.etaUnknown = [int]$remaining.Unknown
            }
            if ($Expected -gt $Elapsed) { $fields.stepEtaSeconds = [int][Math]::Ceiling($Expected - $Elapsed) }
            Write-OperationEvent $script:UiOperation 'step' $fields
            $script:UiTelemetryLast = @{ Owner=$script:UiOperation; Title=$Title; Time=$now }
        }
    }
    if ($script:UiChannelDir) {
        Test-UiStop
        # ci.exe рисует сам; строка - не чаще раза в секунду или когда поменялись шаг, задание, пояснение.
        $now = Get-Date
        $key = '{0}|{1}|{2}' -f $Title, $Done, $Detail
        if ($null -eq $script:UiProgressSent -or $script:UiProgressSent.Key -ne $key -or ($now - $script:UiProgressSent.Time).TotalSeconds -ge 1) {
            # Сколько осталось всего прогона - считает скрипт, если умеет (run.ps1: Get-RunRemainingSeconds).
            $uiRemaining = Get-UiRunRemaining -Title $Title -Elapsed $Elapsed -Expected $Expected
            Send-UiEvent @{ kind = 'progress'; title = $Title; elapsed = [int]$Elapsed; expected = [int]$Expected; done = $Done; total = $Total; detail = $Detail
                remaining = [int]$uiRemaining.Seconds; remainingUnknown = [int]$uiRemaining.Unknown }
            $script:UiProgressSent = @{ Key = $key; Time = $now }
        }
        return
    }
    if (-not $script:UiAnimate) {
        $minute = [int][Math]::Floor($Elapsed / 60)
        if ($minute -gt $script:UiLastMinuteLine) {
            $script:UiLastMinuteLine = $minute
            $text = '       {0}: идёт {1}' -f $Title, (Format-UiDuration $Elapsed)
            if ($Total -gt 0 -and $Done -ge 0) { $text += (', {0} из {1}' -f $Done, $Total) }
            if ($Detail) { $text += (', ' + $Detail) }
            $uiRemaining = Get-UiRunRemaining -Title $Title -Elapsed $Elapsed -Expected $Expected
            if ($uiRemaining.Seconds -ge 0) {
                if ($uiRemaining.Unknown -gt 0) {
                    $text += ('. По известным шагам осталось ~{0}. Без оценки: {1}' -f (Format-UiDuration $uiRemaining.Seconds), $uiRemaining.Unknown)
                } else { $text += ('. До конца прогона ~{0}' -f (Format-UiDuration $uiRemaining.Seconds)) }
            }
            Write-Host $text
        }
        return
    }
    $script:UiTick++
    $width = 24
    $cells = New-Object char[] $width
    $color = 'Cyan'
    $percent = '    '
    $timeText = Format-UiDuration $Elapsed
    $caption = $Detail

    if ($Total -gt 0 -and $Done -ge 0) {
        $fraction = [Math]::Min(1.0, [double]$Done / $Total)
        $filled = [int][Math]::Floor($fraction * $width)
        for ($i = 0; $i -lt $width; $i++) { if ($i -lt $filled) { $cells[$i] = [char]0x2588 } else { $cells[$i] = [char]0x2591 } }
        $percent = ('{0} из {1} ({2}%)' -f $Done, $Total, [int][Math]::Floor($fraction * 100))
        $color = 'Green'
        if ($Expected -gt 0) { $timeText += (' / ~' + (Format-UiDuration $Expected)) }
    }
    elseif ($Expected -gt 0 -and $Elapsed -lt $Expected) {
        $fraction = [Math]::Min(0.99, $Elapsed / $Expected)
        $filled = [int][Math]::Floor($fraction * $width)
        for ($i = 0; $i -lt $width; $i++) { if ($i -lt $filled) { $cells[$i] = [char]0x2588 } else { $cells[$i] = [char]0x2591 } }
        $percent = ('~{0,2}% по времени' -f [int][Math]::Floor($fraction * 100))
        $timeText += (' / ~' + (Format-UiDuration $Expected))
    }
    else {
        # Бегающий блок: ▒▓█▓▒ ходит по дорожке туда и обратно.
        for ($i = 0; $i -lt $width; $i++) { $cells[$i] = [char]0x2591 }
        $span = $width + 1
        $step = $script:UiTick % (2 * $span)
        $center = $step
        if ($step -gt $span) { $center = 2 * $span - $step }
        $center = $center - 1
        $shape = @([char]0x2592, [char]0x2593, [char]0x2588, [char]0x2593, [char]0x2592)
        for ($k = 0; $k -lt 5; $k++) {
            $position = $center - 2 + $k
            if ($position -ge 0 -and $position -lt $width) { $cells[$position] = $shape[$k] }
        }
        if ($Expected -gt 0) {
            $timeText += (', обычно ~' + (Format-UiDuration $Expected))
            $color = 'Yellow'
        }
        if (-not $caption -and $Expected -le 0) { $caption = 'Длительность пока неизвестна' }
    }

    # Блик по заполненной части полосы: видно движение, даже когда процент стоит.
    $filledCount = 0
    for ($i = 0; $i -lt $width; $i++) { if ($cells[$i] -eq [char]0x2588) { $filledCount++ } }
    if ($filledCount -gt 0 -and $filledCount -lt $width -or ($Total -gt 0 -and $filledCount -gt 0)) {
        $glint = $script:UiTick % ($filledCount + 6)
        if ($glint -lt $filledCount) { $cells[$glint] = [char]0x2593 }
    }

    $line = '  [{0}] {1} {2}  {3}' -f (New-Object string($cells, 0, $width)), $percent, $Title, $timeText
    if ($caption) { $line += ('  ' + $caption) }
    $max = 119
    try { $max = [Math]::Max(40, [Console]::WindowWidth - 1) } catch { $max = 119 }
    if ($line.Length -gt $max) { $line = $line.Substring(0, $max) }
    Write-Host ("`r" + $line.PadRight($max)) -NoNewline -ForegroundColor $color
}

function Complete-UiProgress {
    # Убирает строку хода: дальше скрипт печатает итог шага.
    $script:UiTelemetryLast = $null
    if ($script:UiChannelDir) {
        if ($null -ne $script:UiProgressSent) { Send-UiEvent @{ kind = 'progress-end' } }
        $script:UiProgressSent = $null
        return
    }
    if (-not $script:UiAnimate) { $script:UiLastMinuteLine = -1; return }
    $max = 119
    try { $max = [Math]::Max(40, [Console]::WindowWidth - 1) } catch { $max = 119 }
    Write-Host ("`r" + (' ' * $max) + "`r") -NoNewline
    $script:UiLastMinuteLine = -1
}

function Wait-UiProcess {
    # Ждёт процесс до $TimeoutSec, рисуя строку хода. Возвращает $true, если процесс завершился сам.
    param($Process, [System.Diagnostics.Stopwatch]$Watch = [Diagnostics.Stopwatch]::StartNew(), [int]$TimeoutSec, [string]$Title, [double]$Expected = 0)
    while ($true) {
        Test-UiStop
        if ($Process.WaitForExit(250)) { Test-UiStop; Complete-UiProgress; return $true }
        if ($Watch.Elapsed.TotalSeconds -ge $TimeoutSec) { Complete-UiProgress; return $false }
        if ($Title) { Write-UiProgress -Title $Title -Elapsed $Watch.Elapsed.TotalSeconds -Expected $Expected }
    }
}
