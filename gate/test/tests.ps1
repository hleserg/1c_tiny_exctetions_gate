#requires -Version 5.1
<#
Тесты гейта без 1С. Версия 00000000.000000.

Каждый тест - отдельная песочница в %TEMP%\ci-tests\<время>\<тест>: копия скриптов гейта, свой config.psd1,
свой inbox. Вместо 1cv8.exe и 1cv8c.exe - подставная 1С (fake1c.exe): она отвечает так, как велит сценарий
теста, и записывает каждый вызов. Тест запускает run.ps1 так же, как ci.exe (ключ -UiChannel), и сам
отвечает на вопросы скрипта. Потом сверяет код возврата, verdict.json, шаги, файлы и вызовы 1С.

Запуск:  powershell -ExecutionPolicy Bypass -File test\tests.ps1
         ... -Only epf      только тесты, в имени которых есть «epf»
         ... -Keep          не удалять песочницы (для разбора)
         ... -Extra <файл>  добавить тесты площадки (приватный репозиторий)
         ... -ShardIndex 1 -ShardCount 8  запустить один шард (для параллельного CI)
         ... -Workers 3                   запустить тесты параллельно в 3 независимых процессах
         ... -ListOnly                    только вывести имена выбранных тестов
Итог - в консоли и в test\last-run.txt: его и присылать.
#>
param(
    [string]$Only = '',
    [switch]$Keep,
    [int]$TimeoutSec = 300,
    # Тесты площадки из приватного репозитория: файл, который возвращает массив тестов в том же виде.
    [string]$Extra = '',
    [int]$ShardIndex = 0,
    [int]$ShardCount = 1,
    [int]$Workers = 1,
    [string]$ReportPath = '',
    [string]$NamesFile = '',
    [switch]$ListOnly
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($Workers -lt 1) { throw ("Workers должен быть не меньше 1 (получено {0})." -f $Workers) }
if ($ShardCount -lt 1) { throw ("ShardCount должен быть не меньше 1 (получено {0})." -f $ShardCount) }
if ($ShardCount -gt 1) {
    if ($ShardIndex -lt 1 -or $ShardIndex -gt $ShardCount) {
        throw ("ShardIndex должен быть от 1 до {0} (получено {1})." -f $ShardCount, $ShardIndex)
    }
}
elseif ($ShardIndex -ne 0 -and $ShardIndex -ne 1) {
    throw ("При ShardCount=1 допустим ShardIndex 0 или 1 (получено {0})." -f $ShardIndex)
}

$here = $PSScriptRoot
$ciRoot = Split-Path -Parent $here
$fakeExe = Join-Path $here 'fake1c.exe'
if (-not $ListOnly -and -not (Test-Path -LiteralPath $fakeExe)) { throw "Нет подставной 1С: $fakeExe" }
$workRoot = Join-Path $env:TEMP ('ci-tests\{0}-{1}' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), $PID)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$utf8 = New-Object System.Text.UTF8Encoding($false)
$report = New-Object System.Collections.Generic.List[string]

#region Песочница

function ConvertTo-Psd1 {
    # Значение для config.psd1: строки, числа, логические, массивы и таблицы.
    param($Value)
    if ($null -eq $Value) { return '$null' }
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) { return [string]$Value }
    if ($Value -is [hashtable]) {
        # ** Хлебников С.Ю. 20261124 Идентификаторы действий в ключах PSD1 начинаются с даты и содержат дефисы.
        $parts = @($Value.Keys | ForEach-Object {
            $key = [string]$_
            if ($key -notmatch '^[\p{L}_][\p{L}\p{Nd}_]*$') { $key = "'" + $key.Replace("'","''") + "'" }
            '{0} = {1}' -f $key, (ConvertTo-Psd1 $Value[$_])
        })
        # ** Хлебников С.Ю. 20261124 конец
        return '@{ ' + ($parts -join '; ') + ' }'
    }
    if ($Value -is [array]) { return '@(' + (@($Value | ForEach-Object { ConvertTo-Psd1 $_ }) -join ', ') + ')' }
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Copy-ReadOnlyBinary {
    param([string]$Source, [string]$Destination)
    try {
        $null = New-Item -ItemType HardLink -Path $Destination -Value $Source -Force -ErrorAction Stop
    }
    catch {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
    }
}

function New-Sandbox {
    # Папка теста: скрипты гейта, подставная 1С в bin, пустые обработки в tools, inbox, config.psd1.
    param([string]$Name, [hashtable]$Config = @{})
    $dir = Join-Path $workRoot $Name
    foreach ($sub in @('bin', 'tools', 'inbox', 'fake')) { New-Item -ItemType Directory -Path (Join-Path $dir $sub) -Force | Out-Null }
    # ** Хлебников С.Ю. 20261123 Песочница содержит полный комплект удалённой приёмки.
    foreach ($script in @('common.ps1', 'meta-ib.ps1', 'run.ps1', 'ui.ps1', 'deploy-pipeline.ps1', 'stats.ps1', 'report.ps1', 'deploy.ps1', 'settings.ps1', 'nightly.ps1', 'unittests.ps1', 'unittests-cli.ps1', 'update.ps1', 'publish.ps1', 'operation-report.ps1', 'github.ps1', 'operations.ps1', 'delivery.ps1', 'delivery-parcel.ps1', 'delivery-designer.ps1', 'delivery-git.ps1', 'delivery-worker.ps1', 'erp-update.ps1', 'cluster-target.ps1', 'canary-users.ps1', 'locks.ps1', 'post-update.ps1', 'timeline.ps1', 'selfcheck-compare.ps1')) {
        [System.IO.File]::Copy((Join-Path $ciRoot $script), (Join-Path $dir $script), $true)
    }
    # Объединение поставок (раздел 5.26): merge1c.exe рядом с fake1c.exe (собирает CI).
    foreach ($mergeExe in @((Join-Path $here 'merge1c.exe'), (Join-Path $ciRoot 'merge1c.exe'))) {
        if (Test-Path -LiteralPath $mergeExe) { Copy-ReadOnlyBinary -Source $mergeExe -Destination (Join-Path $dir 'merge1c.exe'); break }
    }
    # Подставной COM для deploy.ps1: скрипт берёт его из test\ рядом с собой, когда задан CI_FAKE_COM.
    $testSubDir = Join-Path $dir 'test'
    [void][System.IO.Directory]::CreateDirectory($testSubDir)
    [System.IO.File]::Copy((Join-Path $here 'fakecom.ps1'), (Join-Path $testSubDir 'fakecom.ps1'), $true)
    Copy-ReadOnlyBinary -Source $fakeExe -Destination (Join-Path $dir 'bin\1cv8.exe')
    Copy-ReadOnlyBinary -Source $fakeExe -Destination (Join-Path $dir 'bin\1cv8c.exe')
    # Гейт проверяет только, что файлы обработок есть: открывает их подставная 1С, ей всё равно.
    [System.IO.File]::WriteAllText((Join-Path $dir 'tools\ВыполнитьПослеОбновления.epf'), 'fake', $utf8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'tools\Канарейка.epf'), 'fake', $utf8)

    $settings = [ordered]@{
        File = (Join-Path $dir 'erp_temp_test')
        V8Bin = (Join-Path $dir 'bin')
        Extensions = @('Адаптация', 'Доработки')
        ForbiddenBases = @('erp_base')
        CanaryUsers = @(@{ Name = '' })
        CanaryWaitSec = 0
        CanaryTimeoutSec = 30
        SelfCheckStartTimeoutSec = 30
        SelfCheckStallMin = 1
        SelfCheckTimeoutMin = 3
        ProcessingTimeoutSec = 30
        TimeoutLoadMin = 2
        TimeoutUpdateMin = 2
        TimeoutCheckMin = 2
    }
    foreach ($key in $Config.Keys) { $settings[$key] = $Config[$key] }
    $lines = @('@{') + @($settings.Keys | ForEach-Object { '    {0} = {1}' -f $_, (ConvertTo-Psd1 $settings[$_]) }) + @('}')
    [System.IO.File]::WriteAllLines((Join-Path $dir 'config.psd1'), [string[]]$lines, $utf8Bom)
    New-Item -ItemType Directory -Path (Join-Path $dir 'erp_temp_test') -Force | Out-Null
    return $dir
}

function Add-InboxFile {
    # Файл обновления в inbox песочницы. Содержимое гейту не важно: грузит его подставная 1С.
    param([string]$Sandbox, [string]$Name, [string]$Text = 'fake')
    $path = Join-Path (Join-Path $Sandbox 'inbox') $Name
    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    [System.IO.File]::WriteAllText($path, $Text, $utf8Bom)
    return $path
}

function Reset-FakeState {
    # Между прогонами одной песочницы: счётчики сценария подставной 1С и журнал её вызовов - с нуля.
    param([string]$Sandbox)
    foreach ($name in @('fake1c-state.json', 'calls.log')) {
        $path = Join-Path (Join-Path $Sandbox 'fake') $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
}

#endregion

#region Запуск скрипта и ответы на вопросы

function Find-Answer {
    # Ответ на вопрос скрипта: первое неиспользованное правило с тем же видом и подходящим заголовком.
    # Правило: Kind, Header (регулярное выражение), и одно из Item (номер первого пункта, подходящего
    # под выражение), Index, Indexes, Yes, Text, Cancel. Wait - не отвечать: вопрос с проверкой (Poll)
    # снимет сам скрипт.
    param($Question, $Rules, $Used)
    for ($i = 0; $i -lt $Rules.Count; $i++) {
        if ($Used.Contains($i)) { continue }
        $rule = $Rules[$i]
        if ($rule.Kind -ne $Question.kind) { continue }
        if ($rule.ContainsKey('Header') -and ([string]$Question.header) -notmatch $rule.Header) { continue }
        [void]$Used.Add($i)
        if ($rule.ContainsKey('BeforeAnswer')) { & $rule.BeforeAnswer }
        $answer = @{}
        if ($rule.ContainsKey('Wait')) { return @{ wait = $true } }
        if ($rule.ContainsKey('Cancel')) { $answer['cancel'] = $true }
        if ($rule.ContainsKey('Item')) {
            $items = @($Question.items)
            $answer['index'] = -1
            for ($k = 0; $k -lt $items.Count; $k++) { if ([string]$items[$k] -match $rule.Item) { $answer['index'] = $k; break } }
        }
        if ($rule.ContainsKey('Index')) { $answer['index'] = $rule.Index }
        if ($rule.ContainsKey('Indexes')) { $answer['indexes'] = @($rule.Indexes) }
        if ($rule.ContainsKey('Yes')) { $answer['yes'] = [bool]$rule.Yes }
        if ($rule.ContainsKey('Text')) { $answer['text'] = [string]$rule.Text }
        return $answer
    }
    return $null
}

function Invoke-Script {
    # Запускает скрипт гейта в песочнице, как ci.exe: вывод читается построчно, на вопросы @@ui отвечают правила.
    # Com - состояние подставного COM (test\fakecom.ps1) для deploy.ps1; $null - без него. Состояние после
    # прогона и строки com.log - в ответе (ComState, ComLog); повторный запуск с $null продолжает то же состояние.
    param([string]$Sandbox, [string]$Script = 'run.ps1', [string]$Arguments = '', [hashtable]$Fake = @{}, $Answers = @(), $Com = $null, [string]$StopAtProgress = '', [string]$StopAfterFile = '', [switch]$WaitForMenuNote)
    $channel = Join-Path $Sandbox 'chan'
    New-Item -ItemType Directory -Path $channel -Force | Out-Null
    $scenarioFile = Join-Path $Sandbox 'fake\scenario.json'
    [System.IO.File]::WriteAllText($scenarioFile, (ConvertTo-Json -InputObject $Fake -Depth 10), $utf8)
    $callsFile = Join-Path $Sandbox 'fake\calls.log'
    $comFile = Join-Path $Sandbox 'fake\com.json'
    if ($null -ne $Com) { [System.IO.File]::WriteAllText($comFile, (ConvertTo-Json -InputObject $Com -Depth 10), $utf8) }

    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = 'powershell.exe'
    $info.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1} -UiChannel "{2}"' -f (Join-Path $Sandbox $Script), $Arguments, $channel)
    $info.WorkingDirectory = $Sandbox
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $utf8
    $info.StandardErrorEncoding = $utf8
    $info.EnvironmentVariables['CI_FAKE_SCENARIO'] = $scenarioFile
    $info.EnvironmentVariables['CI_FAKE_LOG'] = $callsFile
    $info.EnvironmentVariables['CI_FAST_POLL'] = '1'
    if (Test-Path -LiteralPath $comFile) { $info.EnvironmentVariables['CI_FAKE_COM'] = $comFile }
    # Подставной GitHub для update.ps1: папка fake-http песочницы (ответы - файлами по адресам).
    $httpDir = Join-Path $Sandbox 'fake-http'
    if (Test-Path -LiteralPath $httpDir) { $info.EnvironmentVariables['CI_FAKE_HTTP'] = $httpDir }
    # Подставной GitHub для репозитория расширений (github.ps1): папка fake-github песочницы.
    $githubDir = Join-Path $Sandbox 'fake-github'
    if (Test-Path -LiteralPath $githubDir) { $info.EnvironmentVariables['CI_FAKE_GITHUB'] = $githubDir }
    $process = [System.Diagnostics.Process]::Start($info)
    $errorTask = $process.StandardError.ReadToEndAsync()

    $lines = New-Object System.Collections.Generic.List[string]
    $questions = New-Object System.Collections.Generic.List[string]
    $unexpected = New-Object System.Collections.Generic.List[string]
    $used = New-Object System.Collections.Generic.HashSet[int]
    $rules = @($Answers)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $stopWatch = $null
    $timedOut = $false
    $pendingMenu = $null
    while ($true) {
        $read = $process.StandardOutput.ReadLineAsync()
        while (-not $read.Wait(50)) {
            if ($watch.Elapsed.TotalSeconds -gt $TimeoutSec) { $timedOut = $true; break }
        }
        if ($timedOut) { break }
        $line = $read.Result
        if ($null -eq $line) { break }
        $lines.Add($line)
        if (-not $line.StartsWith('@@ui:')) { continue }
        $message = $null
        try { $message = $line.Substring(5) | ConvertFrom-Json } catch { continue }
        if ($StopAtProgress -and -not $stopWatch -and $message.kind -eq 'progress' -and ($message.title + ' ' + $message.detail) -match $StopAtProgress -and
            (-not $StopAfterFile -or [IO.File]::Exists((Join-Path $Sandbox $StopAfterFile)))) {
            $stopWatch = [Diagnostics.Stopwatch]::StartNew()
            [IO.File]::WriteAllText((Join-Path $channel 'stop'), 'stop')
        }
        if ($WaitForMenuNote -and $message.kind -eq 'one' -and $message.header -like 'Гейт расширений:*') {
            # Имитируем оператора, который остался в первом меню и хочет воспользоваться предложением.
            $WaitForMenuNote = $false
            $pendingMenu = $message
            [IO.File]::WriteAllText((Join-Path $channel 'menu-visible'), '1')
            continue
        }
        if ($message.kind -eq 'menu-note' -and $null -ne $pendingMenu -and $pendingMenu.id -eq $message.id) {
            $message = $pendingMenu
            $pendingMenu = $null
        }
        if (@('one', 'many', 'confirm', 'text', 'view') -notcontains [string]$message.kind) { continue }
        $questions.Add(('{0}: {1}' -f $message.kind, $message.header))
        $answer = $null
        if ($message.kind -eq 'view') { $answer = @{} }
        else { $answer = Find-Answer -Question $message -Rules $rules -Used $used }
        if ($null -eq $answer) {
            $unexpected.Add(('{0}: {1}' -f $message.kind, $message.header))
            $answer = @{ cancel = $true }
        }
        if ($answer.ContainsKey('wait')) { continue }
        $answerFile = Join-Path $channel ('a-{0}.json' -f $message.id)
        [System.IO.File]::WriteAllText($answerFile + '.tmp', (ConvertTo-Json -InputObject $answer -Compress), $utf8)
        Move-Item -LiteralPath ($answerFile + '.tmp') -Destination $answerFile -Force
    }
    if ($timedOut) {
        try { $process.Kill() } catch { }
        # Подставная 1С могла остаться висеть.
        Get-Process -Name '1cv8', '1cv8c' -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($Sandbox) } | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    $process.WaitForExit(30000) | Out-Null
    $stderr = ''
    if ($errorTask.Wait(5000)) { $stderr = $errorTask.Result }
    [System.IO.File]::WriteAllLines((Join-Path $Sandbox 'output.txt'), $lines.ToArray(), $utf8Bom)

    $calls = @()
    if (Test-Path -LiteralPath $callsFile) {
        $calls = @([System.IO.File]::ReadAllLines($callsFile, $utf8) | ForEach-Object {
                $parts = $_.Split("`t")
                # Time - когда вызов закончился (подставная 1С пишет строку перед выходом), ЧЧ:мм:сс.мс.
                [pscustomobject]@{ Time = $parts[0]; Mode = $parts[1]; Code = [int]$parts[2]; Line = $parts[3] }
            })
    }
    $runDir = ''
    $verdict = $null
    $runs = Join-Path $Sandbox 'runs'
    if (Test-Path -LiteralPath $runs) {
        $last = @(Get-ChildItem -LiteralPath $runs -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name | Select-Object -Last 1)
        if ($last.Count -gt 0) {
            $runDir = $last[0].FullName
            $verdictFile = Join-Path $runDir 'verdict.json'
            if (Test-Path -LiteralPath $verdictFile) { $verdict = [System.IO.File]::ReadAllText($verdictFile, $utf8) | ConvertFrom-Json }
        }
    }
    $exitCode = $null
    if ($process.HasExited) { $exitCode = $process.ExitCode }
    $comState = $null
    $comLog = @()
    if (Test-Path -LiteralPath $comFile) { $comState = [System.IO.File]::ReadAllText($comFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json }
    $comLogFile = Join-Path $Sandbox 'fake\com.log'
    if (Test-Path -LiteralPath $comLogFile) { $comLog = @([System.IO.File]::ReadAllLines($comLogFile, $utf8)) }
    return [pscustomobject]@{
        Sandbox = $Sandbox; ExitCode = $exitCode; TimedOut = $timedOut; Output = $lines.ToArray(); Stderr = $stderr
        Questions = $questions.ToArray(); Unexpected = $unexpected.ToArray(); UnusedAnswers = ($rules.Count - $used.Count)
        Calls = $calls; RunDir = $runDir; Verdict = $verdict; Seconds = [int]$watch.Elapsed.TotalSeconds
        ComState = $comState; ComLog = $comLog; StopWatch = $stopWatch
    }
}

#endregion

#region Проверки

$script:Failures = New-Object System.Collections.Generic.List[string]

function Check {
    param([bool]$Condition, [string]$Text)
    if (-not $Condition) { $script:Failures.Add($Text) }
}

function Get-Step {
    # Шаг из verdict.json по началу имени.
    param($Result, [string]$Name)
    if ($null -eq $Result.Verdict) { return $null }
    return @($Result.Verdict.steps | Where-Object { ([string]$_.name).StartsWith($Name) } | Select-Object -First 1)[0]
}

function Check-Step {
    param($Result, [string]$Name, [string]$Status)
    $step = Get-Step $Result $Name
    if ($null -eq $step) { Check $false ("нет шага «{0}»" -f $Name); return }
    Check ($step.status -eq $Status) ("шаг «{0}»: {1}, ждали {2} ({3})" -f $Name, $step.status, $Status, $step.detail)
}

function Get-Calls {
    # Вызовы подставной 1С, в строке которых есть все слова.
    param($Result, [string[]]$Words)
    # Запятая: иначе PowerShell развернёт массив из одного вызова в сам вызов, и .Count под StrictMode упадёт.
    return , @($Result.Calls | Where-Object { $call = $_; @($Words | Where-Object { -not $call.Line.Contains($_) }).Count -eq 0 })
}

function Check-Common {
    # То, что верно для любого прогона: дошёл до конца, не упал, не задал вопросов, которых тест не ждал,
    # разбор прогона получился, удаление расширений - только по одному имени.
    param($Result)
    Check (-not $Result.TimedOut) ("не уложился в {0} с" -f $TimeoutSec)
    Check ($Result.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($Result.Unexpected -join ' | '))
    Check ($Result.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $Result.UnusedAnswers)
    # Авария скрипта: run.ps1 и deploy.ps1 пишут «Остановлено: <текст>» из trap; разбор прогона - свою строку.
    $crash = @($Result.Output | Where-Object { $_ -match '^Остановлено: |Разбор прогона не получился|ParserError' })
    Check ($crash.Count -eq 0) ("в выводе ошибка скрипта: " + (($crash | Select-Object -First 3) -join ' | '))
    Check ([string]::IsNullOrWhiteSpace($Result.Stderr)) ("stderr: " + ([string]$Result.Stderr).Trim())
    $deleteAll = @($Result.Calls | Where-Object { $_.Line.Contains('/DeleteCfg') -and $_.Line.Contains('-AllExtensions') })
    Check ($deleteAll.Count -eq 0) 'удаление всех расширений (-AllExtensions) - так нельзя никогда'
    $prod = @($Result.Calls | Where-Object { $_.Line -match 'erp_base(?!_)' })
    Check ($prod.Count -eq 0) 'гейт обратился к рабочей базе erp_base'
    if ($Result.RunDir) { Check (Test-Path -LiteralPath (Join-Path $Result.RunDir 'report.txt')) 'нет report.txt' }
}

function Check-DeployCommon {
    # То, что верно для любого запуска deploy.ps1: дошёл до конца, не упал, вопросы - только ожидаемые,
    # удаление расширений - только по имени, блокировки рабочей в конце сняты (если их ставил скрипт).
    param($Result, [bool]$LocksExpected = $true)
    Check (-not $Result.TimedOut) ("не уложился в {0} с" -f $TimeoutSec)
    Check ($Result.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($Result.Unexpected -join ' | '))
    Check ($Result.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $Result.UnusedAnswers)
    $crash = @($Result.Output | Where-Object { $_ -match '^Остановлено: |ParserError' })
    Check ($crash.Count -eq 0) ("в выводе ошибка скрипта: " + (($crash | Select-Object -First 3) -join ' | '))
    Check ([string]::IsNullOrWhiteSpace($Result.Stderr)) ("stderr: " + ([string]$Result.Stderr).Trim())
    $deleteAll = @($Result.Calls | Where-Object { $_.Line.Contains('/DeleteCfg') -and $_.Line.Contains('-AllExtensions') })
    Check ($deleteAll.Count -eq 0) 'удаление всех расширений (-AllExtensions) - так нельзя никогда'
    # Подставной COM отвечает всегда: «не прочитал» и «не выгрузил» - ошибка в самом скрипте или в подставном COM.
    $comErrors = @($Result.Output | Where-Object { $_ -match ': не прочитал - |: не выгрузил - ' })
    Check ($comErrors.Count -eq 0) ("внешнее соединение не сработало: " + (($comErrors | Select-Object -First 2) -join ' | '))
    if ($LocksExpected -and $null -ne $Result.ComState) {
        $prod = $Result.ComState.bases.erp_base
        Check (-not [bool]$prod.scheduledJobsDenied) 'в конце осталась блокировка регламентных заданий рабочей'
        Check (-not [bool]$prod.sessionsDenied) 'в конце осталась блокировка начала сеансов рабочей'
    }
}

function Check-DeployPipelineView {
    param($Result, [hashtable]$Expected, [string[]]$Absent = @(), [string]$Confirmation = 'Это рабочая база', [switch]$DiscoveryOnly, [switch]$SessionWait)
    $events = @($Result.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
    $plans = @($events | Where-Object kind -eq 'deployPlan')
    Check ($plans.Count -gt 0) 'ci.exe не получил план выпуска'
    if (-not $plans.Count) { return }
    if ($SessionWait) { Check (@($plans | Where-Object waitKind -eq 'sessions').Count -gt 0) 'ожидание завершения сеансов не появилось в плане' }
    $last = $plans[-1]
    Check ($plans[0].phase -eq 'discovery' -and $last.phase -eq 'finished') 'план не начался с разведки или не завершён'
    Check (@($plans | Where-Object phase -eq 'finished').Count -eq 1) 'у попытки не один итоговый план'
    Check (@($last.nodes | Where-Object { $_.status -in @('pending','active') }).Count -eq 0) 'в завершённом плане остались активные или ожидающие шаги'
    $execution = @($plans | Where-Object phase -eq 'execution' | Select-Object -First 1)
    if ($DiscoveryOnly) {
        Check ($execution.Count -eq 0) 'при остановке на разведке был показан план записи'
    } else {
        $question = @($events | Where-Object { $_.kind -in @('text','confirm') -and $_.header -match $Confirmation } | Select-Object -First 1)
        Check ($execution.Count -eq 1 -and $question.Count -eq 1 -and
            [array]::IndexOf($events, $execution[0]) -lt [array]::IndexOf($events, $question[0])) 'точный план не появился до вопроса о записи в рабочую базу'
    }
    foreach ($pattern in $Expected.Keys) {
        $nodes = @($last.nodes | Where-Object id -like $pattern)
        Check ($nodes.Count -gt 0 -and @($nodes | Where-Object status -ne $Expected[$pattern]).Count -eq 0) ("этап {0}: ждали {1}, получили {2}" -f $pattern, $Expected[$pattern], (@($nodes | ForEach-Object status) -join ','))
        if ($Expected[$pattern] -in @('done','failed')) {
            $active = @($plans | Where-Object { @($_.nodes | Where-Object { $_.id -like $pattern -and $_.status -eq 'active' }).Count })
            Check ($active.Count -gt 0) ("этап {0} ни разу не был активен" -f $pattern)
        }
    }
    foreach ($pattern in $Absent) { Check (@($last.nodes | Where-Object id -like $pattern).Count -eq 0) ("лишний этап в плане: " + $pattern) }
}

function Check-DeployDowntime {
    param($Result, $Record, [switch]$Own)
    $frames = @($Result.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('"deployPlan"') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
    if (-not $frames.Count -or $null -eq $Record) { Check $false 'нет плана или журнала для сверки простоя'; return }
    $closed = @($frames | Where-Object downtimeActive -eq $true)
    if (-not $Own) {
        Check (-not $closed.Count -and @($frames | Where-Object downtimeSeconds -ne 0).Count -eq 0 -and
            -not $Record.PSObject.Properties['downtimeSec']) 'простой приписан запуску, который не закрывал вход'
        return
    }
    Check ($closed.Count -gt 0 -and [bool]$Record.PSObject.Properties['downtimeSec']) 'в плане или журнале отсутствует собственная блокировка входа'
    if (-not $closed.Count -or -not $Record.PSObject.Properties['downtimeSec']) { return }
    $after = @($frames | Select-Object -Skip (1 + [array]::IndexOf($frames, $closed[-1])))
    Check ($after.Count -gt 0 -and $after[-1].phase -eq 'finished') 'после открытия базы не получен итоговый план'
    if ($after.Count) {
        Check ([Math]::Abs($after[0].downtimeSeconds - $Record.downtimeSec) -le 1) 'показанный простой отличается от интервала закрытия в deploy.json'
        Check (@($after | Where-Object downtimeSeconds -ne $after[0].downtimeSeconds).Count -eq 0) 'простой продолжает расти при открытой базе'
    }
}

function New-ReportingDeploySandbox {
    param([string]$Name)
    $config = $deployConfig.Clone()
    $config['RunReportRepo'] = 'owner/reports'
    $config['GitHubTokenPassFile'] = 'secrets\github.txt'
    $config['UnlockCode'] = 'test-report-unlock'
    $sb = New-Sandbox $Name -Config $config
    foreach ($dir in @('secrets', 'fake-http')) {
        New-Item -ItemType Directory -Path (Join-Path $sb $dir) -Force | Out-Null
    }
    $token = ConvertTo-SecureString 'test-report-token' -AsPlainText -Force
    [System.IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), (ConvertFrom-SecureString $token))
    return $sb
}

function Check-OperationDispatch {
    param([string]$Sandbox, [string]$Operation, [string]$Outcome, [string[]]$Details)
    $deadline = (Get-Date).AddSeconds(30)
    do {
        $events = @(foreach ($file in Get-ChildItem -LiteralPath (Join-Path $Sandbox 'fake-http') -Filter 'dispatch-*.json') {
            $raw = [System.IO.File]::ReadAllText($file.FullName, $utf8)
            $message = $raw | ConvertFrom-Json
            Check (-not ($raw.Contains('test-report-token') -or $raw.Contains('test-report-unlock'))) 'в опубликованном итоге есть секрет'
            if ($message.client_payload.operation -eq $Operation -and $message.client_payload.outcome -eq $Outcome) {
                Check ($message.event_type -eq 'gate-run') 'неверный тип события'
                $message.client_payload
            }
        })
        if ($events.Count -and $events.Count -ge [int]$events[0].parts) { break }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)
    Check ($events.Count -gt 0) ("нет итога операции {0} со статусом {1}" -f $Operation, $Outcome)
    if (-not $events.Count) { return }
    $sorted = @($events | Sort-Object { [int]$_.part })
    Check ($sorted.Count -eq [int]$sorted[0].parts) 'в итог операции попали не все части либо есть дубли'
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        Check ([int]$sorted[$i].part -eq $i + 1 -and $sorted[$i].run -eq $sorted[0].run) 'нарушена нумерация частей одного запуска'
    }
    $body = ($sorted | ForEach-Object { $_.body }) -join ''
    foreach ($detail in $Details) {
        Check ([bool]($body -match $detail)) ("в итоге операции нет ожидаемых сведений: {0}" -f $detail)
    }
}

function Get-DeployRecord {
    # deploy.json последнего запуска deploy.ps1 в песочнице.
    param([string]$Sandbox)
    $root = Join-Path $Sandbox 'deploy'
    if (-not (Test-Path -LiteralPath $root)) { return $null }
    foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.Name -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending)) {
        $file = Join-Path $dir.FullName 'deploy.json'
        if (Test-Path -LiteralPath $file) {
            $record = [System.IO.File]::ReadAllText($file, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $record | Add-Member -NotePropertyName Dir -NotePropertyValue $dir.FullName -Force
            return $record
        }
    }
    return $null
}

function Check-Verdict {
    param($Result, [string]$Verdict, [int]$ExitCode)
    if ($null -eq $Result.Verdict) { Check $false 'нет verdict.json'; return }
    Check ($Result.Verdict.verdict -eq $Verdict) ("вердикт {0}, ждали {1}" -f $Result.Verdict.verdict, $Verdict)
    Check ($Result.ExitCode -eq $ExitCode) ("код возврата {0}, ждали {1}" -f $Result.ExitCode, $ExitCode)
}

#endregion

#region Сценарии

$cfeName = 'erp_temp_Адаптация_20261117.cfe'
$errorTasks = @(
    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
    @{ key = 'КомпиляцияМодулей/ОбщийМодуль|Адаптация_ОбщийСервер'; title = 'ОбщийМодуль.Адаптация_ОбщийСервер'; step = 'КомпиляцияМодулей'; lines = @('[ОШИБКА] ОбщийМодуль.Адаптация_ОбщийСервер: не компилируется: тест') }
)
# ** Хлебников С.Ю. 20261120 Два исполнителя: группа «Формы расширений» из четырёх форм между двумя другими шагами.
$laneGroup = 'Формы расширений'
$laneTasks = @(
    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
    @{ key = 'Форма/Документ.А.Форма.ФормаДокумента'; title = 'Документ.А.Форма.ФормаДокумента'; step = $laneGroup; lines = @('[ОК] Документ.А.Форма.ФормаДокумента: создаётся (15 мс)') },
    @{ key = 'Форма/Документ.Б.Форма.ФормаДокумента'; title = 'Документ.Б.Форма.ФормаДокумента'; step = $laneGroup; lines = @('[ОК] Документ.Б.Форма.ФормаДокумента: создаётся (20 мс)') },
    @{ key = 'Форма/Документ.В.Форма.ФормаСписка'; title = 'Документ.В.Форма.ФормаСписка'; step = $laneGroup; lines = @('[ВНИМАНИЕ] Документ.В.Форма.ФормаСписка: вспомогательная форма без параметров не создалась (7 мс)') },
    @{ key = 'Форма/Справочник.Г.Форма.ФормаЭлемента'; title = 'Справочник.Г.Форма.ФормаЭлемента'; step = $laneGroup; lines = @('[ОК] Справочник.Г.Форма.ФормаЭлемента: создаётся (11 мс)') },
    @{ key = 'ПерепроведениеДокументов/Документ.А'; title = 'Документ.А'; step = 'Перепроведение документов'; lines = @('[ОК] Документ.А: перепроводится') }
)
$laneConfig = @{ SelfCheckWorkers = 2; SelfCheckSplitGroup = $laneGroup }
# ** Хлебников С.Ю. 20261120 конец
$epfDump = '<?xml version="1.0" encoding="UTF-8"?><MetaDataObject><ExternalDataProcessor uuid="1"><Properties><Name>Печать</Name></Properties></ExternalDataProcessor></MetaDataObject>'

# Сообщение обмена для снимка: заголовок с полями, которые меняются при каждой выгрузке, и тело.
function New-ExchangeMessage {
    param([string]$Created, [int]$Number, [string]$Sum)
    return ('<Message xmlns:msg="http://www.1c.ru/SSL/Exchange/Message"><msg:Header><msg:Format>EnterpriseData/1.8</msg:Format>' +
        '<msg:CreationDate>{0}</msg:CreationDate><msg:MessageNo>{1}</msg:MessageNo><msg:ReceivedNo>{2}</msg:ReceivedNo></msg:Header>' +
        '<Body xmlns="EnterpriseData/1.8"><Документ.РеализацияТоваровУслуг><Сумма>{3}</Сумма><Номер>АА-1</Номер></Документ.РеализацияТоваровУслуг></Body></Message>') -f $Created, $Number, ($Number - 1), $Sum
}
function New-ExchangeTasks {
    param([string]$Message)
    return @(
        @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
        @{ key = 'Обмены'; title = 'Обмены'; step = 'Обмены'; lines = @('[ОК] Бухгалтерия: Документ.РеализацияТоваровУслуг выгружается');
            snapshots = @{ 'обмен|Бухгалтерия|Документ.РеализацияТоваровУслуг|11111111-2222-3333-4444-555555555555' = $Message } }
    )
}

# Карта покрытия: выгрузка Адаптация (заимствованные документы с перехватами) и самопроверка, задевающая ЗаказКлиента.
function New-AdoptedDocument {
    param([string]$Name)
    return ('<MetaDataObject><Document><Properties><ObjectBelonging>Adopted</ObjectBelonging><Name>{0}</Name></Properties></Document></MetaDataObject>' -f $Name)
}
$coverageTasks = @(
    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
    @{ key = 'ОперацииСДокументами|Документ.ЗаказКлиента'; title = 'Операции: ЗаказКлиента'; step = 'ОперацииСДокументами'; lines = @('[ОК] Документ.ЗаказКлиента: новый, проверка заполнения, запись копии') }
)
$coverageDumpFirst = @{
    'Documents/ЗаказКлиента.xml' = (New-AdoptedDocument 'ЗаказКлиента')
    'Documents/ЗаказКлиента/Ext/ObjectModule.bsl' = "&После(`"ОбработкаПроведения`")`nПроцедура Адаптация_ОбработкаПроведения(Отказ, РежимПроведения)`nКонецПроцедуры"
}
$coverageDumpSecond = @{
    'Documents/ЗаказКлиента.xml' = (New-AdoptedDocument 'ЗаказКлиента')
    'Documents/ЗаказКлиента/Ext/ObjectModule.bsl' = "&После(`"ОбработкаПроведения`")`nПроцедура Адаптация_ОбработкаПроведения(Отказ, РежимПроведения)`nКонецПроцедуры"
    'Documents/РеализацияТоваровУслуг.xml' = (New-AdoptedDocument 'РеализацияТоваровУслуг')
    'Documents/РеализацияТоваровУслуг/Ext/ObjectModule.bsl' = "&Вместо(`"ПередЗаписью`")`nПроцедура Адаптация_ПередЗаписью(Отказ, РежимЗаписи, РежимПроведения)`nКонецПроцедуры"
    'ScheduledJobs/Адаптация_Чистка.xml' = '<MetaDataObject><ScheduledJob><Properties><Name>Адаптация_Чистка</Name><MethodName>CommonModule.Адаптация_Сервер.Чистка</MethodName></Properties></ScheduledJob></MetaDataObject>'
}

# Модульные тесты YAxUnit: выгрузка тестового расширения «Тесты» в файлах (папка tests\Тесты песочницы или любая).
$unitModuleClean = @(
    '#Область СлужебныйПрограммныйИнтерфейс', '',
    'Процедура ИсполняемыеСценарии() Экспорт', '',
    '	ЮТТесты',
    '		.ДобавитьТест("Сложение", "Сложение двух чисел", "быстрый")',
    '		.ДобавитьТест("Вычитание", "Вычитание");', '',
    'КонецПроцедуры', '',
    '#КонецОбласти', '',
    '#Область Тесты', '',
    '// @Тест Сложение двух чисел',
    '// @Проверяет CommonModule.Пример.Сложить',
    '// @Как складываем 2 и 2,',
    '//   сравниваем с 4',
    '// @Зачем арифметика должна работать',
    '// @Автор Тестов А.Б. 20261118',
    '// @Теги быстрый',
    'Процедура Сложение() Экспорт',
    '	ЮТест.ОжидаетЧто(2 + 2).Равно(4); // «//» в строке "http://x" - не комментарий',
    'КонецПроцедуры', '',
    '// @Тест Вычитание',
    '// @Проверяет CommonModule.Пример.Вычесть',
    '// @Как вычитаем',
    '// @Зачем чтобы было',
    '// @Автор Тестов А.Б. 20261118',
    'Процедура Вычитание() Экспорт',
    '	ЮТест.ОжидаетЧто(4 - 2).Равно(2);',
    'КонецПроцедуры', '',
    '#КонецОбласти') -join "`r`n"

function Add-UnitTestSource {
    # Выгрузка расширения «Тесты» в файлах: подсистема Тесты_Общие, модуль ОМ_Пример. Dir - корень (tests песочницы).
    param([string]$Dir, [string]$Module = $unitModuleClean)
    $root = Join-Path $Dir 'Тесты'
    $ns = 'xmlns="http://v8.1c.ru/8.3/MDClasses" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:xr="http://v8.1c.ru/8.3/xcf/readable" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" version="2.20"'
    $files = @{
        'Configuration.xml' = ('<?xml version="1.0" encoding="UTF-8"?>' + "`r`n" + '<MetaDataObject ' + $ns + '>' + "`r`n" + '	<Configuration uuid="00000000-0000-0000-0000-000000000001">' + "`r`n" +
            '		<Properties>' + "`r`n" + '			<Name>Тесты</Name>' + "`r`n" + '		</Properties>' + "`r`n" + '		<ChildObjects>' + "`r`n" + '			<Language>Русский</Language>' + "`r`n" +
            '			<Subsystem>Тесты_Общие</Subsystem>' + "`r`n" + '			<CommonModule>ОМ_Пример</CommonModule>' + "`r`n" + '		</ChildObjects>' + "`r`n" + '	</Configuration>' + "`r`n" + '</MetaDataObject>')
        'Subsystems\Тесты_Общие.xml' = ('<?xml version="1.0" encoding="UTF-8"?>' + "`r`n" + '<MetaDataObject ' + $ns + '>' + "`r`n" + '	<Subsystem uuid="00000000-0000-0000-0000-000000000002">' + "`r`n" +
            '		<Properties>' + "`r`n" + '			<Name>Тесты_Общие</Name>' + "`r`n" + '			<Synonym><v8:item><v8:lang>ru</v8:lang><v8:content>Общие</v8:content></v8:item></Synonym>' + "`r`n" +
            '			<Content>' + "`r`n" + '				<xr:Item xsi:type="xr:MDObjectRef">CommonModule.ОМ_Пример</xr:Item>' + "`r`n" + '			</Content>' + "`r`n" +
            '		</Properties>' + "`r`n" + '		<ChildObjects/>' + "`r`n" + '	</Subsystem>' + "`r`n" + '</MetaDataObject>')
        'CommonModules\ОМ_Пример.xml' = ('<?xml version="1.0" encoding="UTF-8"?>' + "`r`n" + '<MetaDataObject ' + $ns + '><CommonModule uuid="00000000-0000-0000-0000-000000000003"><Properties><Name>ОМ_Пример</Name><Server>true</Server></Properties></CommonModule></MetaDataObject>')
        'CommonModules\ОМ_Пример\Ext\Module.bsl' = $Module
    }
    foreach ($relative in $files.Keys) {
        $path = Join-Path $root $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [System.IO.File]::WriteAllText($path, $files[$relative], $utf8Bom)
    }
    return $root
}

# Ответы YAxUnit подставной 1С: оба теста модуля ОМ_Пример прошли / Вычитание упало.
$unitAllOk = @{ cases = @(@{ module = 'ОМ_Пример'; method = 'Сложение'; name = 'Сложение двух чисел'; status = 'ok' }, @{ module = 'ОМ_Пример'; method = 'Вычитание'; name = 'Вычитание'; status = 'ok' }) }
$unitMinusFails = @{ cases = @(@{ module = 'ОМ_Пример'; method = 'Сложение'; name = 'Сложение двух чисел'; status = 'ok' }, @{ module = 'ОМ_Пример'; method = 'Вычитание'; name = 'Вычитание'; status = 'fail'; message = 'ожидали 2, а было 3' }) }
$unitConfig = @{ UnitTestExtensions = @('Тесты') }

# deploy.ps1: базы кластера (подставной COM), рабочая - erp_base, запретных часов нет.
$deployConfig = @{ File = ''; Server = 'fake'; Base = 'erp_temp_test'; ProdBase = 'erp_base'; DeployDeniedFrom = 0; DeployDeniedTo = 0; ComTimeoutSec = 60 }
$printOld = "Процедура Печать()`nКонецПроцедуры"
$printNew = "Процедура Печать()`nКонецПроцедуры`n`nПроцедура НоваяПроцедура()`nКонецПроцедуры"

function New-ComBase {
    # База «кластера» подставного COM: расширения Адаптация (хеш задаётся) и Доработки, обработки.
    param([string]$AdaptHash, $Processings = @(), [bool]$JobsDenied = $false)
    return @{
        scheduledJobsDenied = $JobsDenied; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
        extensions = @(@{ name = 'Адаптация'; version = '1.0.0.' + $AdaptHash; hash = $AdaptHash }, @{ name = 'Доработки'; version = '1.0.0.1'; hash = 'hd' })
        processings = @($Processings)
    }
}

function New-ComState {
    # Temp и рабочая: по умолчанию Адаптация изменена в temp, Доработки одинаковые, обработок нет.
    param([string]$TempHash = 'h2', [string]$ProdHash = 'h1', $TempProcessings = @(), $ProdProcessings = @(), $Sessions = @(), [bool]$ProdJobsDenied = $false)
    return @{
        bases = @{
            erp_temp_test = (New-ComBase -AdaptHash $TempHash -Processings $TempProcessings)
            erp_base = (New-ComBase -AdaptHash $ProdHash -Processings $ProdProcessings -JobsDenied $ProdJobsDenied)
        }
        sessions = @($Sessions)
    }
}

# Идентификатор цели erp_base подставного кластера (кластер, имя, ИБ, СУБД) - как его пишет deploy в deploy.json.
$script:ProdTargetId = '[["fake",1541,""],"erp_base","","[\"MSSQLServer\",\"fixture-db\",\"erp_base\"]"]'

function New-InterruptedLockCom {
    # Рабочая после обрыва deploy: стоит блокировка начала сеансов с кодом по умолчанию и запрет регламентных.
    param([string]$Message)
    $com = New-ComState -ProdJobsDenied $true
    $prod = $com.bases.erp_base
    $prod.sessionsDenied = $true; $prod.permissionCode = '0'; $prod.deniedMessage = $Message
    $prod.deniedFrom = '2026-11-17T22:30:00'; $prod.deniedTo = '2026-11-18T01:00:00'
    return $com
}

function Write-InterruptedLockFile {
    # locks.json запуска 20261117-230000, чей процесс уже не живёт: до него запрета не было.
    param([string]$Sandbox, [string]$Marker, [bool]$JobsSet, [string]$Target = $script:ProdTargetId)
    $dir = Join-Path $Sandbox 'deploy\20261117-230000'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $record = @{ base = 'erp_base'; target = $Target; pid = 999999; processStart = '2026-11-17T23:00:00'; marker = $Marker; jobsSet = $JobsSet
        before = @{ SessionsDenied = $false; PermissionCode = ''; DeniedMessage = ''; DeniedFrom = $null; DeniedTo = $null }
        expected = @(@{ SessionsDenied = $true; PermissionCode = '0'; DeniedMessage = ('Обновление [{0}]' -f $Marker); DeniedFrom = '2026-11-17T22:30:00.0000000'; DeniedTo = '2026-11-18T01:00:00.0000000' }) }
    [System.IO.File]::WriteAllText((Join-Path $dir 'locks.json'), (ConvertTo-Json -InputObject $record -Depth 6), $utf8)
}

function New-PrintProcessing {
    param([string]$Version, [string]$Content)
    return @{ objName = 'Печать'; title = 'Печать актов'; version = $Version; kind = 'Печатная форма'; content = $Content }
}

# Репозиторий расширений (раздел 5.23): подставной GitHub - папка fake-github песочницы, читается и
# заполняется теми же функциями github.ps1.
. (Join-Path $ciRoot 'github.ps1')

function New-GitSandbox {
    param([string]$Name, [hashtable]$Extra = @{}, [switch]$Empty)
    $config = $deployConfig.Clone()
    $config['ExtensionsRepo'] = 'owner/ext'
    foreach ($key in @($Extra.Keys)) { $config[$key] = $Extra[$key] }
    $config['GitHubTokenPassFile'] = 'secrets\github.txt'
    $sb = New-Sandbox $Name -Config $config
    New-Item -ItemType Directory -Path (Join-Path $sb 'secrets') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), (ConvertFrom-SecureString -SecureString (ConvertTo-SecureString 'tok-git' -AsPlainText -Force)))
    New-Item -ItemType Directory -Path (Join-Path $sb 'fake-github') -Force | Out-Null
    if (-not $Empty) {
        $gh = Get-FakeGh $sb
        $file = [pscustomobject]@{ Path = 'README.md'; Bytes = $utf8.GetBytes('Начальный коммит владельца') }
        $seed = New-GhCommit -Gh $gh -Parent '' -Changes @($file) -Message 'Репозиторий для теста'
        Set-GhBranch -Gh $gh -Branch 'main' -Sha $seed -Create
    }
    return $sb
}

function Get-FakeGh {
    param([string]$Sandbox)
    $env:CI_FAKE_GITHUB = Join-Path $Sandbox 'fake-github'
    try { return New-GhContext -Repo 'owner/ext' -Token '' } finally { Remove-Item -Path 'env:CI_FAKE_GITHUB' }
}

function Read-GitStateFile {
    param([string]$Sandbox)
    return ([System.IO.File]::ReadAllText((Join-Path $Sandbox 'git\ext\state.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json)
}

function New-GitDumps {
    # Выгрузки подставной 1С: модуль Адаптации и модуль Доработок.
    param([string]$Adapt = 'Процедура Старая() КонецПроцедуры', [string]$Extra = 'Процедура Д() КонецПроцедуры')
    return @{ 'Адаптация' = @{ 'CommonModules/АГБ_Общий/Ext/Module.bsl' = $Adapt }; 'Доработки' = @{ 'CommonModules/Д/Ext/Module.bsl' = $Extra } }
}

$gitBootstrapAnswers = @(
    @{ Kind = 'many'; Header = 'Первая выгрузка в owner/ext'; Indexes = @(0, 1) },
    @{ Kind = 'confirm'; Header = 'Вести в git и внешние обработки'; Yes = $true },
    @{ Kind = 'confirm'; Header = 'веткой temp/'; Yes = $true })

# Заглушка run.ps1 для «Загрузить из git»: записывает, с каким комплектом её позвали, и итог прогона - всё загрузилось.
$gitRunStub = @'
param([string]$Kit = '', [string]$GitCardWatchFile = '', [string]$KitSource = '', [string]$KitBranch = '', [string]$ActionsDir = '', [string]$Config = '', [string]$UiChannel = '', [string]$OnNotGreen = '', [string]$OnSessions = '', [switch]$FullCheckConfig)
$dir = Join-Path $PSScriptRoot ('runs\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$lines = @(('Kit=' + $Kit), ('KitSource=' + $KitSource), ('KitBranch=' + $KitBranch), ('ActionsFrom=' + $ActionsDir), ('OnNotGreen=' + $OnNotGreen), ('OnSessions=' + $OnSessions), ('FullCheckConfig=' + $FullCheckConfig))
$items = @()
if ($Kit) {
    foreach ($sub in @(Get-ChildItem -LiteralPath $Kit -Directory | Sort-Object Name)) { $lines += ('dir=' + $sub.Name) }
    foreach ($file in @(Get-ChildItem -LiteralPath $Kit -Recurse -File)) { $lines += ('file=' + $file.FullName.Substring($Kit.TrimEnd('\').Length + 1).Replace('\', '/')) }
    $items = @(Get-ChildItem -LiteralPath $Kit -Directory | Where-Object { $_.Name -ne 'actions' } | ForEach-Object { @{ name = $_.Name; loadTried = $true; touched = $true; loaded = $true } })
}
# Действия после обновления: как обработка гейта - каждое выполнено, кроме тех, где в тексте «УПАДИ».
$actions = $ActionsDir
if (-not $actions -and $Kit -and (Test-Path -LiteralPath (Join-Path $Kit 'actions'))) { $actions = Join-Path $Kit 'actions' }
if ($actions) {
    $result = @('actions=00000000.000000', 'done-register=ok')
    $status = 'ok'
    foreach ($file in @(Get-ChildItem -LiteralPath $actions -Filter '*.bsl' -File | Sort-Object Name)) {
        $id = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
        $lines += ('actionfile=' + $id)
        if ($status -ne 'ok') { $result += ('action=' + $id + '|notrun'); continue }
        if ([System.IO.File]::ReadAllText($file.FullName) -match 'УПАДИ') { $result += ('action=' + $id + '|failed|Деление на 0'); $status = 'failed' }
        else { $result += ('action=' + $id + '|done|5') }
    }
    $result += ('status=' + $status)
    [System.IO.File]::WriteAllLines((Join-Path $dir 'actions.txt'), [string[]]$result, (New-Object System.Text.UTF8Encoding($true)))
    if ($status -eq 'ok' -and (Test-Path (Join-Path $actions 'dependencies.json'))) {
        $out = New-Item -ItemType Directory -Path (Join-Path $dir 'actions') -Force
        $proof = @{ dependencies = ([IO.File]::ReadAllText((Join-Path $actions 'dependencies.json')) | ConvertFrom-Json) }
        [IO.File]::WriteAllText((Join-Path $out.FullName 'verified.json'), ($proof | ConvertTo-Json -Depth 5))
    }
}
[System.IO.File]::WriteAllLines((Join-Path $dir 'stub.txt'), [string[]]$lines, (New-Object System.Text.UTF8Encoding($true)))
$verdict = @{ baseKey = 'erp_temp_test'; verdict = 'GREEN'; runId = (Split-Path -Leaf $dir); kitDecision = ''; kitItems = $items; kitProcessings = @() }
[System.IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 4), (New-Object System.Text.UTF8Encoding($true)))
Write-Host 'заглушка гейта: прогон записан'
exit 0
'@

# Ответы обычного обновления: гейта нет (переспрос «хотя прогонов гейта нет»), имя рабочей базы.
$deployRiskAnswer = @{ Kind = 'confirm'; Header = 'хотя прогонов гейта нет'; Yes = $true }
$deployNameAnswer = @{ Kind = 'text'; Header = 'Это рабочая база'; Text = 'erp_base' }

# Обмены, итоги выгрузки: один объект узла «Бухгалтерия», выгрузился (ok) или упал (fail) - как пишет обработка.
$exchangeUid = 'aaaaaaaa-1111-2222-3333-444444444444'
function New-ExchangeResultTasks {
    param([string]$State)
    $presentation = 'Обмены, Бухгалтерия: Документ.СписаниеДС «Списание ДС 00-000001 от 01.11.2026 12:00:00»'
    $line = '[ОК] {0}: сообщение обмена сформировано без ошибок' -f $presentation
    $value = 'ok'
    if ($State -ne 'ok') {
        $error1 = 'Поле объекта не обнаружено (ГосКонтракт) (Событие: Отправка. Объект: Списание ДС 00-000001 от 01.11.2026 12:00:00)'
        $line = '[ОШИБКА] {0}: выгрузка упала: {1}' -f $presentation, $error1
        $value = "fail`n" + $error1
    }
    return @(
        @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
        @{ key = 'Обмены'; title = 'Обмены'; step = 'Обмены'; lines = @($line); snapshots = @{ ('выгрузка|Бухгалтерия|Документ.СписаниеДС|' + $exchangeUid) = $value } }
    )
}

# Правила обмена: модуль менеджера обмена из выгрузки расширения подрядчика (имена выдуманные).
# Правило со структурой (ОбъектДанных = Неопределено) и ПКС со свойством конфигурации во #Вставка - R1;
# такая же вставка в правило с объектом - без замечания; ПКС в #Удаление - без замечания;
# &После правила «...ИзСтруктуры» с ПКС - R1 по имени; у этого перехвата пометка автора - без R4.
$rulesControlLines = @(
    '&ИзменениеИКонтроль("ДобавитьПКО_Справочник_Склады_ИзСтруктуры")',
    'Процедура Доработки_ДобавитьПКО_Справочник_Склады_ИзСтруктуры(ПравилаКонвертации)',
    '	ПравилоКонвертации = ПравилаКонвертации.Добавить();',
    '	ПравилоКонвертации.ИмяПКО = "Справочник_Склады_ИзСтруктуры";',
    '	ПравилоКонвертации.ОбъектДанных      = Неопределено; // источник - структура',
    '	СвойстваШапки = ПравилоКонвертации.Свойства;',
    '	ДобавитьПКС(СвойстваШапки, "", "Наименование");',
    '	#Вставка',
    '	ДобавитьПКС(СвойстваШапки, "Ответственный", "ОтветственныйЛицо", 1,',
    '		"Справочник_Сотрудники");',
    '	#КонецВставки',
    '	#Удаление',
    '	ДобавитьПКС(СвойстваШапки, "Старое", "Старое");',
    '	#КонецУдаления',
    'КонецПроцедуры',
    '',
    '&ИзменениеИКонтроль("ДобавитьПКО_Справочник_Склады")',
    'Процедура Доработки_ДобавитьПКО_Справочник_Склады(ПравилаКонвертации)',
    '	ПравилоКонвертации = ПравилаКонвертации.Добавить();',
    '	ПравилоКонвертации.ИмяПКО = "Справочник_Склады";',
    '	ПравилоКонвертации.ОбъектДанных = Метаданные.Справочники.Склады;',
    '	СвойстваШапки = ПравилоКонвертации.Свойства;',
    '	#Вставка',
    '	ДобавитьПКС(СвойстваШапки, "Ответственный", "ОтветственныйЛицо", 1, "Справочник_Сотрудники");',
    '	#КонецВставки',
    'КонецПроцедуры')
$rulesInsertLine = 9
$rulesAfterLines = @(
    '',
    '// ** Тестов А.Б. 20261117 валюта кассы в обмене',
    '&После("ДобавитьПКО_Справочник_Кассы_ИзСтруктуры")',
    'Процедура Доработки_ДобавитьПКО_Справочник_Кассы_ИзСтруктуры(ПравилаКонвертации)',
    '	ПравилоКонвертации = ПравилаКонвертации[ПравилаКонвертации.Количество() - 1];',
    '	ДобавитьПКС(ПравилоКонвертации.Свойства, "Валюта", "Валюта"); // в «http://» комментарий не мешает',
    'КонецПроцедуры')
$rulesModuleControlOnly = $rulesControlLines -join "`n"
$rulesModule = (@($rulesControlLines) + @($rulesAfterLines)) -join "`n"

function New-FakeGateRelease {
    # Подставной GitHub с релизами гейта для update.ps1 в песочнице: токен файлом DPAPI, прежний ci.exe, комплект-заглушка
    # (install.ps1 пишет, куда и как её позвали, и ci\run.ps1), ответы на адреса - в fake-http: релиз 20991231.000000 с
    # верной суммой, 20000101.000000 - с неверной, чужой тег. Возвращает токен и папку ответов.
    param([string]$Sandbox, [string]$Name)
    New-Item -ItemType Directory -Path (Join-Path $Sandbox 'secrets') -Force | Out-Null
    $secret = 'tok-секрет-123'
    [System.IO.File]::WriteAllText((Join-Path $Sandbox 'secrets\github.txt'), (ConvertFrom-SecureString -SecureString (ConvertTo-SecureString $secret -AsPlainText -Force)))
    [System.IO.File]::WriteAllText((Join-Path $Sandbox 'ci.exe'), 'старый ci.exe')
    # Комплект: install.ps1-заглушка (пишет, куда и как её позвали) и ci\run.ps1.
    $kit = Join-Path $workRoot ($Name + '-kit')
    New-Item -ItemType Directory -Path (Join-Path $kit 'ci') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $kit 'install.ps1'), ('param([string]$Target, [switch]$Unattended)' + "`r`n" + '[System.IO.File]::WriteAllText((Join-Path $Target "installed-marker.txt"), ("target=" + $Target + " unattended=" + [bool]$Unattended))'), $utf8Bom)
    [System.IO.File]::WriteAllText((Join-Path $kit 'ci\run.ps1'), '# Версия 20991231.000000.', $utf8Bom)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = Join-Path $workRoot ($Name + '.zip')
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($kit, $zip)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $digest = -join @($sha.ComputeHash([System.IO.File]::ReadAllBytes($zip)) | ForEach-Object { $_.ToString('x2') })
    $http = Join-Path $Sandbox 'fake-http'
    New-Item -ItemType Directory -Path $http -Force | Out-Null
    $put = {
        param([string]$Url, $Content)
        $file = Join-Path $http ([regex]::Replace($Url, '[^A-Za-z0-9.\-]', '_'))
        if ($Content -is [byte[]]) { [System.IO.File]::WriteAllBytes($file, $Content) } else { [System.IO.File]::WriteAllText($file, [string]$Content, $utf8) }
    }
    $releases = @(
        @{ tag_name = 'gate-20991231.000000'; draft = $false; published_at = '2099-12-31T10:00:00Z'; body = "- модульные тесты`n- обновление из GitHub"
            assets = @(@{ name = 'ci-gate_20991231.000000.zip'; url = 'https://api.github.com/repos/owner/repo/releases/assets/1'; size = 1000; digest = ('sha256:' + $digest) }) },
        @{ tag_name = 'gate-20000101.000000'; draft = $false; published_at = '2000-01-01T10:00:00Z'; body = 'старый'
            assets = @(@{ name = 'ci-gate_20000101.000000.zip'; url = 'https://api.github.com/repos/owner/repo/releases/assets/2'; size = 1000; digest = ('sha256:' + ('0' * 64)) }) },
        @{ tag_name = 'other-1'; draft = $false; published_at = '2099-01-01T10:00:00Z'; body = ''; assets = @() })
    & $put 'https://api.github.com/repos/owner/repo/releases?per_page=30' (ConvertTo-Json -InputObject $releases -Depth 6)
    & $put 'https://api.github.com/repos/owner/repo/releases/assets/1' 'REDIRECT https://objects.example.com/new.zip'
    & $put 'https://api.github.com/repos/owner/repo/releases/assets/2' 'REDIRECT https://objects.example.com/old.zip'
    & $put 'https://objects.example.com/new.zip' ([System.IO.File]::ReadAllBytes($zip))
    & $put 'https://objects.example.com/old.zip' ([System.IO.File]::ReadAllBytes($zip))
    return [pscustomobject]@{ Secret = $secret; Http = $http }
}

$tests = @(
    @{
        Name = 'post-update-timeout'
        Text = 'При тайм-ауте действий гейт завершает клиент и сообщает ошибку без снимка окна'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name @{ ActionsRegister = 'ВыполненныеДействия'; ActionsTimeoutSec = 2 }
            $source = Join-Path (Split-Path -Parent $ciRoot) 'epf'
            $toolsSrc = New-Item -ItemType Directory -Path (Join-Path $sb 'tools\src')
            Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления.xml'), (Join-Path $source 'ДействияПослеОбновления') -Destination $toolsSrc.FullName -Recurse
            $actions = New-Item -ItemType Directory -Path (Join-Path $sb 'test-actions')
            [IO.File]::WriteAllLines((Join-Path $actions.FullName '20000101-01-Тест.bsl'), [string[]]@('// @Действие Тест', '// @Зачем Проверка тайм-аута', '// @Автор Тест', '// @Задача Тест', 'Журнал.Добавить("Тест");'), $utf8Bom)

            $sandboxRun = Join-Path $sb 'run.ps1'
            $code = [IO.File]::ReadAllText($sandboxRun)
            $code = $code.Replace('function Save-ProcessWindows {', @'
function Save-ProcessWindows { throw 'Гейт запросил снимок неотвечающего клиента' }
function Original-Save-ProcessWindows {
'@)
            [IO.File]::WriteAllText($sandboxRun, $code, $utf8Bom)

            $r = Invoke-Script -Sandbox $sb -Arguments '-ActionsDir test-actions -OnNotGreen Keep' -Fake @{ actions = @(@{ noresult = $true }) }
            $step = Get-Step $r 'Действия после обновления'
            Check ($null -ne $step -and $step.Status -eq 'FAIL') ('нет ошибки шага после тайм-аута: ' + ($r.Output -join ' '))
            if ($null -eq $step) { return }
            Check ($step.Detail -match 'actions\.txt') 'не указано, что обработка открылась и не записала итог'
        }
    },
    @{
        Name = 'operator-history-and-ci'
        Text = 'Чтение истории без вердикта и ожидание CI без ложного процента'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $run = Join-Path $sb 'runs/20000101-010101'
            New-Item -ItemType Directory -Path $run -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $run 'run.log'), '13:05:16 Остановлено: прервана связь с тестовой базой', $utf8)
            $history = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = '^Гейт расширений'; Item = 'Результаты последних прогонов' },
                @{ Kind = 'one'; Header = 'Последние прогоны'; Index = 0 },
                @{ Kind = 'one'; Header = 'Что сделать'; Item = 'Назад к списку' },
                @{ Kind = 'one'; Header = 'Последние прогоны'; Cancel = $true },
                @{ Kind = 'one'; Header = '^Гейт расширений'; Item = '^Выход$' })
            $shown = $history.Output -join ' '
            Check ($shown.Contains('Вердикт недоступен') -and $shown.Contains('run.log') -and $shown.Contains('прервана связь с тестовой базой')) 'у недоступного вердикта нет ссылки на журнал'
            Check (-not $shown.Contains('остановился до вердикта')) 'из отсутствия вердикта сделан вывод о причине'
            . (Join-Path $sb 'delivery.ps1')
            function Get-GhPull { return @{ Mergeable = $true; Merge = ''; Head = 'abc' } }
            function Write-UiProgress {
                param($Title, $Elapsed, $Expected, $Detail)
                Check (-not $Expected -and $Title.Contains('#7') -and $Detail.Contains('30 мин')) 'лимит ожидания CI выведен как прогноз готовности'
                throw 'конец проверки подписи'
            }
            try { Wait-DeliveryCi -D @{ CiWaitSec = 1800 } -State @{} -Setup @{ Gh = @{} } -Number 7 }
            catch { Check ($_.Exception.Message -eq 'конец проверки подписи') $_.Exception.Message }
        }
    },
    @{
        Name = 'gate-asis-green'
        Text = 'прогон на том, что есть в базе: всё зелёное'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Самопроверка' 'OK'
            Check-Step $r 'Канареечный вход' 'OK'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'без комплекта гейт что-то загружал'
        }
    },
    @{
        Name = 'gate-tools-build'
        Text = 'обработки гейта из поставки (tools\src): собраны не из неё - прогон сам собирает самопроверку и канарейку конфигуратором до первого шага, прежние - в .old, отпечаток - в .source.txt; второй прогон не собирает; поменялись исходники самопроверки - собирается только она'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $src = Join-Path $sb 'tools\src'
            foreach ($toolName in @('ВыполнитьПослеОбновления', 'Канарейка')) {
                New-Item -ItemType Directory -Path (Join-Path $src ($toolName + '\Ext')) -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '.xml')), ('<MetaDataObject><ExternalDataProcessor><Properties><Name>' + $toolName + '</Name></Properties></ExternalDataProcessor></MetaDataObject>'), $utf8)
                [System.IO.File]::WriteAllText((Join-Path $src ($toolName + '\Ext\ObjectModule.bsl')), 'Процедура А() КонецПроцедуры', $utf8)
            }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check ((Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles')).Count -eq 2) ("сборок обработок гейта {0}, ждали 2" -f (Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles')).Count)
            foreach ($toolName in @('ВыполнитьПослеОбновления', 'Канарейка')) {
                $epf = Join-Path $sb ('tools\' + $toolName + '.epf')
                Check ((Test-Path -LiteralPath $epf) -and ([System.IO.File]::ReadAllText($epf) -match '^FAKEEPF')) ("{0}.epf не собрана из поставки" -f $toolName)
                Check ((Test-Path -LiteralPath ($epf + '.old')) -and ([System.IO.File]::ReadAllText($epf + '.old', $utf8) -eq 'fake')) ("прежняя {0}.epf не сохранена в .old" -f $toolName)
                Check (Test-Path -LiteralPath ($epf + '.source.txt')) ("нет отпечатка исходников {0}" -f $toolName)
            }
            Reset-FakeState $sb
            $again = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $again; Check-Verdict $again 'GREEN' 0
            Check ((Get-Calls $again @('/LoadExternalDataProcessorOrReportFromFiles')).Count -eq 0) 'второй прогон снова собирал обработки гейта'
            [System.IO.File]::WriteAllText((Join-Path $src 'ВыполнитьПослеОбновления\Ext\ObjectModule.bsl'), 'Процедура Б() КонецПроцедуры', $utf8)
            Reset-FakeState $sb
            $changed = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $changed; Check-Verdict $changed 'GREEN' 0
            # Без @(): Get-Calls отдаёт массив запятой, @() завернул бы его ещё раз.
            $builds = Get-Calls $changed @('/LoadExternalDataProcessorOrReportFromFiles')
            Check ($builds.Count -eq 1 -and $builds[0].Line -match 'ВыполнитьПослеОбновления') ("после правки исходников самопроверки собиралось: " + (@($builds | ForEach-Object { $_.Line }) -join ' | '))
        }
    },
    @{
        Name = 'gate-menu-kit-green'
        Text = 'меню: прогон с обновлением из inbox, отметить .cfe, зелёный; обновление уходит из inbox в папку прогона'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $r = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = 'Прогон с обновлением' },
                @{ Kind = 'many'; Header = 'Что грузим'; Indexes = @(0) })
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Загрузить Адаптация' 'OK'
            Check-Step $r 'Обновить конфигурацию БД Адаптация' 'OK'
            Check ((Get-Calls $r @('/LoadCfg', $cfeName, '-Extension Адаптация')).Count -eq 1) 'нет загрузки .cfe с -Extension Адаптация'
            Check ((Get-Calls $r @('/DumpCfg', '-Extension Адаптация')).Count -eq 1) 'нет сохранения прежней версии'
            Check (-not (Test-Path -LiteralPath $file)) 'обновление осталось в inbox'
            if ($r.RunDir) { Check (Test-Path -LiteralPath (Join-Path $r.RunDir ('inbox\' + $cfeName))) 'обновления нет в папке прогона' }
        }
    },
    @{
        Name = 'review-report-filter-and-missing-ok'
        Text = 'замечание из сырого лога исключено фильтром; известные ошибки и пропавший ОК видны по ключам'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $dir = Join-Path $sb 'runs/20260101-101010'
            $ref = Join-Path $dir 'reference'
            $null = New-Item -ItemType Directory -Path $ref -Force
            $step = @{name='Самопроверка'; status='OK'; detail='новых ошибок: 0, новых предупреждений: 0, новых пропусков: 0; известных ошибок: 1'}
            $meta = @{runId='20260101-101010'; baseKey='unit'; verdict='GREEN'; steps=@($step)}
            [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), ($meta | ConvertTo-Json -Depth 5), $utf8Bom)
            $filtered = '{Тесты.Модуль()}: прежнее замечание :: <<?>>Тест()'
            $absent = 'УдаленноеЗамечание'
            $known = '[ОШИБКА] Печать :: Не найдено поле'
            $lost = '[ОК] Проверка/Документ :: сформирован'
            [IO.File]::WriteAllLines((Join-Path $ref 'checkconfig.norm.txt'), [string[]]@($filtered, $absent), $utf8Bom)
            [IO.File]::WriteAllLines((Join-Path $dir 'checkconfig.log'), [string[]]@('{Тесты.Модуль(12, 3)}: прежнее замечание', '<<?>>Тест()'), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $dir 'checkconfig.norm.txt'), '', $utf8Bom)
            [IO.File]::WriteAllLines((Join-Path $ref 'selfcheck.norm.txt'), [string[]]@($known, $lost), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $dir 'selfcheck-after.norm.txt'), $known, $utf8Bom)
            $scriptPath = Join-Path $sb 'report.ps1'
            foreach ($archived in @($false, $true)) {
                if ($archived) {
                    Remove-Item -LiteralPath $ref -Recurse -Force
                    [IO.File]::WriteAllLines((Join-Path $dir 'checkconfig.missing.txt'), [string[]]@($filtered, $absent), $utf8Bom)
                    [IO.File]::WriteAllText((Join-Path $dir 'selfcheck-after.gone-ok.txt'), $lost, $utf8Bom)
                }
                & $scriptPath -RunDir $dir -Quiet
                $result = [IO.File]::ReadAllText((Join-Path $dir 'report.txt'))
                Check ($result.Contains('больше нет в журнале 1, исключено фильтром 1')) 'смешаны отфильтрованное и исчезнувшее'
                Check ($result.Contains('Исключено фильтром: ' + $filtered)) 'потеряна исходная двухстрочная запись'
                Check ($result.Contains('новых ошибок 0, известных 1') -and $result.Contains('Известная: Печать ::')) 'в коротком итоге нет известной ошибки'
                Check ($result.Contains($lost)) 'не виден ключ пропавшей записи ОК'
            }
            $step.detail = 'новых ошибок: 0, новых предупреждений: 0, новых пропусков: 0; известных ошибок: 0'
            [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), ($meta | ConvertTo-Json -Depth 5), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $dir 'selfcheck-after.norm.txt'), '', $utf8Bom)
            & $scriptPath -RunDir $dir -Quiet
            Check ([IO.File]::ReadAllText((Join-Path $dir 'report.txt')).Contains($lost)) 'пропал ОК при пустом результате завершённой проверки'
            $later = Join-Path $sb 'baseline/unit'
            $null = New-Item -ItemType Directory -Path $later -Force
            [IO.File]::WriteAllText((Join-Path $later 'checkconfig.norm.txt'), $filtered, $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $later 'selfcheck.norm.txt'), $lost, $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $dir 'checkconfig.missing.txt'), '', $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $dir 'selfcheck-after.gone-ok.txt'), '', $utf8Bom)
            & $scriptPath -RunDir $dir -Quiet
            $result = [IO.File]::ReadAllText((Join-Path $dir 'report.txt'))
            Check (-not $result.Contains($lost) -and -not $result.Contains('Исключено фильтром: ')) 'поздний эталон изменил пустую разницу архива'
            [IO.File]::WriteAllText((Join-Path $dir 'checkconfig.missing.txt'), $filtered, $utf8Bom)
            Remove-Item -LiteralPath (Join-Path $dir 'checkconfig.norm.txt')
            & $scriptPath -RunDir $dir -Quiet
            Check (-not [IO.File]::ReadAllText((Join-Path $dir 'report.txt')).Contains('Исключено фильтром: ')) 'сравнили незавершённую проверку'
        }
    },
    @{
        Name = 'review-report-junit'
        Text = 'JUnit всего прогона: ошибки, пропуски и эталон по шагам, XML-символы, повтор и отдельный отчёт YAxUnit'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $dir = Join-Path $sb 'runs/20260101-101010'
            $units = Join-Path $dir 'unittests'
            $null = New-Item -ItemType Directory -Path $units -Force
            [IO.File]::WriteAllText((Join-Path $units 'junit.xml'), 'original', $utf8Bom)
            $steps = @(
                @{name='Самопроверка'; status='FAIL'; detail='новых ошибок'; seconds=2},
                @{name='Проверка конфигурации'; status='FAIL'; detail='новых замечаний'; log='C:\gate\checkconfig.log'; seconds=3},
                @{name='Правила обмена'; status='WARN'; detail='новое правило'; seconds=1},
                @{name='Загрузка'; status='SKIP'; detail='отменено'; seconds=0},
                @{name='Соединение'; status='FAIL'; detail=('обрыв' + [char]3); seconds=1}
            )
            $meta = @{runId='20260101-101010'; baseKey='unit'; verdict='RED'; steps=$steps}
            [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), ($meta | ConvertTo-Json -Depth 5), $utf8Bom)
            $newError = '[ОШИБКА] Документ :: Ошибка <данные> & "строка"'
            $known = '[ОШИБКА] Печать :: Известное'
            $skip = '[ПРОПУСК] Обмен :: Без данных'
            [IO.File]::WriteAllLines((Join-Path $dir 'selfcheck-after.norm.txt'), [string[]]@($newError, $known, $skip), $utf8Bom)
            [IO.File]::WriteAllLines((Join-Path $dir 'selfcheck-after.new.txt'), [string[]]@($newError, $skip), $utf8Bom)
            $fatal = '{Модуль()}: ошибка'
            $handler = 'Документ: Отсутствует обработчик события'
            [IO.File]::WriteAllLines((Join-Path $dir 'checkconfig.norm.txt'), [string[]]@($fatal, $handler, 'Уже принято'), $utf8Bom)
            [IO.File]::WriteAllLines((Join-Path $dir 'checkconfig.new.txt'), [string[]]@($fatal, $handler), $utf8Bom)
            $warning = '[ВНИМАНИЕ] сообщение'
            [IO.File]::WriteAllLines((Join-Path $dir 'exchange-rules.txt'), [string[]]@($warning, '[ИНФО] правило R3'), $utf8Bom)
            [IO.File]::WriteAllLines((Join-Path $dir 'exchange-rules.new.txt'), [string[]]@($warning), $utf8Bom)
            $report = Join-Path $sb 'report.ps1'
            & $report -RunDir $dir -Quiet
            $out = Join-Path $dir 'junit.xml'
            [xml]$xml = [IO.File]::ReadAllText($out)
            Check ($xml.testsuites.tests -eq '10' -and $xml.testsuites.failures -eq '3' -and $xml.testsuites.skipped -eq '4') 'не совпали итоговые счётчики JUnit'
            Check ($xml.testsuites.time -eq '7' -and $xml.SelectNodes('//testsuite').Count -eq 5) 'потеряли шаг или длительность'
            Check (@($xml.SelectNodes('//testcase[failure]') | Where-Object { $_.name -ceq $newError }).Count -eq 1) 'испортился текст новой ошибки'
            Check (@($xml.SelectNodes('//testcase[system-out]') | Where-Object { $_.name -ceq $known }).Count -eq 1) 'известная ошибка не отмечена эталоном'
            Check (@($xml.SelectNodes('//testcase[skipped]') | Where-Object { $_.name -ceq $handler }).Count -eq 1) 'жёлтая запись стала красной вместе с соседней'
            Check ($xml.SelectSingleNode('//testcase[@name="Соединение"]/failure').InnerText -ceq ('обрыв' + [char]0xFFFD)) 'потеряна причина сбоя без записей'
            $empty = @{runId='20260101-101010'; baseKey='unit'; verdict='GREEN'; steps=@(@{name='Вход';status='OK';detail='ok';seconds=1})}
            [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), ($empty | ConvertTo-Json -Depth 5), $utf8Bom)
            & $report -RunDir $dir -Quiet
            [xml]$updated = [IO.File]::ReadAllText($out)
            Check ($updated.testsuites.tests -eq '1' -and $updated.testsuites.failures -eq '0') 'повтор не заменил старый итог'
            Check ([IO.File]::ReadAllText((Join-Path $units 'junit.xml')) -ceq 'original') 'затронут вложенный JUnit YAxUnit'
        }
    },
    @{
        Name = 'gate-kit-requires-backups'
        Text = 'в комплекте два расширения, для второго ошибка DumpCfg или код 0 без файла: гейт не грузит ни одно'
        Run = {
            param($Name)
            foreach ($noDump in @($false, $true)) {
                $sb = New-Sandbox ("{0}-{1}" -f $Name, $noDump)
                $kit = Join-Path $sb 'inbox'
                $null = Add-InboxFile $sb $cfeName
                $null = Add-InboxFile $sb 'Доработки.cfe'
                $rule = @{ match = @('/DumpCfg', '-Extension Доработки'); noDump = $noDump }
                if (-not $noDump) { $rule.exit = 1; $rule.log = 'Ошибка записи копии' }
                $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit) -Fake @{ designer = @($rule) }
                Check-Common $r
                Check-Verdict $r 'RED' 1
                Check-Step $r 'Сохранить текущее Доработки' 'FAIL'
                Check ((Get-Calls $r @('/DumpCfg', '-Extension Доработки')).Count -eq 1) 'не проверена выгрузка второго расширения'
                foreach ($command in @('/LoadCfg', '/LoadConfigFromFiles', '/UpdateDBCfg')) {
                    Check ((Get-Calls $r @($command)).Count -eq 0) ("без копии вызвана команда {0}" -f $command)
                }
                if ($r.RunDir) {
                    $state = Get-Content -LiteralPath (Join-Path $r.RunDir 'resume.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                    Check ($state.phases.backup.state -eq 'failed') 'этап резервирования можно взять готовым при продолжении'
                }
            }
        }
    },
    @{
        Name = 'gate-update-fail-rollback'
        Text = 'обновление конфигурации БД падает: красный, откат прежней версией, обновление остаётся в inbox'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ designer = @(@{ match = @('/UpdateDBCfg', 'Адаптация'); exit = 1; log = 'Ошибка обновления: тест'; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Rollback' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Обновить конфигурацию БД Адаптация' 'FAIL'
            Check ($null -ne $r.Verdict -and $r.Verdict.kitDecision -eq 'rolledBack') 'откат не выполнен'
            Check ((Get-Calls $r @('/LoadCfg', '\before\', '-Extension Адаптация')).Count -eq 1) 'откат не загружал прежнюю версию из before'
            Check (Test-Path -LiteralPath $file) 'откаченное обновление ушло из inbox'
        }
    },
    @{
        Name = 'gate-new-extension-delete'
        Text = 'расширения в базе не было: при откате оно удаляется, и только по имени'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{
                designer = @(
                    @{ match = @('/DumpCfg', 'Адаптация'); exit = 1; log = 'Расширение не найдено' },
                    @{ match = @('/UpdateDBCfg', 'Адаптация'); exit = 1; log = 'Ошибка обновления: тест'; times = 1 })
                selfcheck = @(@{ ext = @('Доработки|1|active|hashB') })
            }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Rollback' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check ((Get-Calls $r @('/DeleteCfg', '-Extension Адаптация')).Count -eq 1) 'новое расширение не удалено при откате'
        }
    },
    @{
        Name = 'gate-designer-busy-retry'
        Text = 'конфигуратор temp занят посреди прогона («Ошибка блокировки ... для конфигурирования»): вопрос, «закрыть отсюда» - команда повторяется, прогон идёт дальше'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $busy = 'Ошибка блокировки информационной базы для конфигурирования. Возможно, информационная база уже открыта Конфигуратором. С этой информационной базой уже работает конфигуратор: компьютер: pc1, сеанс: 5'
            $fake = @{ designer = @(@{ match = @('/LoadCfg', 'Адаптация'); exit = 1; log = $busy; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'Открыт конфигуратор'; Item = '^Закрыть отсюда' })
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check ((Get-Calls $r @('/LoadCfg', 'Адаптация')).Count -eq 2) 'загрузка не повторилась после закрытия конфигуратора'
        }
    },
    @{
        Name = 'gate-checkconfig-busy-retry'
        Text = 'параллельная проверка конфигурации стартует после проверки применимости; упала на «конфигуратор занят» - повторяется перед вердиктом, без «исправлено» в разборе'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $busy = 'Ошибка блокировки информационной базы для конфигурирования. Возможно, информационная база уже открыта Конфигуратором. С этой информационной базой уже работает конфигуратор: компьютер: pc1, сеанс: 1'
            $fake = @{ designer = @(@{ match = @('/CheckConfig'); exit = 1; log = $busy; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Проверка конфигурации' 'OK'
            Check ((Get-Calls $r @('/CheckConfig')).Count -eq 2) 'проверка конфигурации не повторилась после «конфигуратор занят»'
            $lines = @($r.Calls | ForEach-Object { $_.Line })
            $canApplyAt = -1
            $checkAt = -1
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($canApplyAt -lt 0 -and $lines[$i].Contains('/CheckCanApplyConfigurationExtensions')) { $canApplyAt = $i }
                if ($checkAt -lt 0 -and $lines[$i].Contains('/CheckConfig ')) { $checkAt = $i }
            }
            Check ($canApplyAt -ge 0 -and $checkAt -gt $canApplyAt) ("проверка конфигурации запущена не после проверки применимости ({0}, {1})" -f $canApplyAt, $checkAt)
            if ($r.RunDir) {
                $report = Join-Path $r.RunDir 'report.txt'
                if (Test-Path -LiteralPath $report) { Check (-not ([System.IO.File]::ReadAllText($report, $utf8) -match 'Проверка конфигурации \(all\): новых \d+ \(блокирующих \d+\), исправлено')) 'в разборе «исправлено» по проверке конфигурации' }
            }
        }
    },
    @{
        Name = 'gate-designer-busy-cancel'
        Text = 'конфигуратор temp занят, на вопрос - «Отмена»: прогон завершается, в run.log - «отменено пользователем»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $busy = 'Ошибка блокировки информационной базы для конфигурирования. С этой информационной базой уже работает конфигуратор: компьютер: pc1, сеанс: 5'
            $fake = @{ designer = @(@{ match = @('/LoadCfg', 'Адаптация'); exit = 1; log = $busy; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'Открыт конфигуратор'; Item = '^Отмена' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.ExitCode -ne 0) 'прогон не завершился после отмены'
            Check (@($r.Output | Where-Object { $_ -match 'отменено пользователем' }).Count -gt 0) 'нет «отменено пользователем» в выводе'
            if ($r.RunDir) { Check ([System.IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log'), $utf8) -match 'Отменено пользователем: открыт конфигуратор') 'нет записи об отмене в run.log' }
            Check ((Get-Calls $r @('/LoadCfg', 'Адаптация')).Count -eq 1) 'после отмены загрузка повторялась'
        }
    },
    @{
        Name = 'gate-selfcheck-new-error-keep'
        Text = 'самопроверка после загрузки нашла новую ошибку: красный; на вопрос «оставить?» - оставить'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ }, @{ tasks = $errorTasks; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'оставить или откатить'; Item = '^Оставить$' })
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Самопроверка после загрузки' 'FAIL'
            Check ($null -ne $r.Verdict -and $r.Verdict.kitDecision -eq 'kept') 'комплект не оставлен, хотя ответили «Оставить»'
        }
    },
    @{
        Name = 'gate-kit-keep-accept'
        Text = 'после вердикта кнопка «Оставить и принять новое в эталон»: комплект оставлен, новое в эталоне, прогон отмечен'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ }, @{ tasks = $errorTasks; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'оставить или откатить'; Item = '^Оставить и принять новое в эталон' })
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check ($null -ne $r.Verdict -and $r.Verdict.kitDecision -eq 'kept') 'комплект не оставлен'
            if ($r.RunDir) { Check (Test-Path -LiteralPath (Join-Path $r.RunDir 'accepted.txt')) 'прогон не отмечен принятым' }
            $norm = Join-Path $sb 'baseline\erp_temp_test\selfcheck.norm.txt'
            Check ((Test-Path -LiteralPath $norm) -and ([System.IO.File]::ReadAllText($norm, $utf8) -match 'не компилируется')) 'новая ошибка не попала в эталон'
            $question = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('оставить или откатить') })
            Check ($question.Count -eq 1 -and $question[0].Contains('"dock"')) 'вопрос после вердикта не помечен для показа внизу экрана'
            Check ($question.Count -eq 1 -and $question[0].Contains('Esc оставит комплект в базе')) 'до решения по комплекту не видно действия Esc'
        }
    },
    @{
        Name = 'gate-checked-state'
        Text = 'прогон с настроенной рабочей: снимок temp (хеш-суммы расширений) в verdict.json до вопроса про комплект; без ProdBase снимка нет'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $file = Add-InboxFile $sb $cfeName
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Com (New-ComState)
            Check-Common $r
            if ($null -eq $r.Verdict) { Check $false 'нет verdict.json'; return }
            $checked = $r.Verdict.checkedState
            Check ($null -ne $checked -and [bool]$checked.ok) ("снимок temp не снялся: {0}" -f $(if ($null -ne $checked) { $checked.error } else { 'нет checkedState' }))
            if ($null -ne $checked -and [bool]$checked.ok) { Check ([string]$checked.extensions.'Адаптация'.hash -eq 'h2') ("хеш Адаптация в снимке: {0}" -f $checked.extensions.'Адаптация'.hash) }
            $plain = New-Sandbox ($Name + '-noprod')
            $file2 = Add-InboxFile $plain $cfeName
            $r2 = Invoke-Script -Sandbox $plain -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file2)
            if ($r2.RunDir) { Check (-not (Test-Path -LiteralPath (Join-Path $r2.RunDir 'checked-state.json'))) 'снимок temp без настроенной рабочей' }
        }
    },
    @{
        Name = 'gate-selfcheck-known-tiles'
        Text = 'экран хода самопроверки: предупреждение, которое уже есть в эталоне, уходит в «известные» своего шага (сверка по тексту), новая ошибка - нет; параллельная проверка конфигурации названа в плане; сеансам «до» и «после» переданы свои заголовок и пояснение экрана'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            # Задания идут с паузой: гейт смотрит части журнала раз в три секунды и должен успеть их разобрать.
            $tasks = {
                param([string[]]$RightsLines)
                return @(
                    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
                    @{ key = 'Права'; title = 'Метаданные и права'; step = 'Метаданные и права'; lines = $RightsLines },
                    @{ key = 'Узлы'; title = 'Узлы обмена'; step = 'Узлы обмена'; lines = @('[ОК] Узлы опознаны') },
                    @{ key = 'Настройки'; title = 'Регистр настроек'; step = 'Регистр настроек'; lines = @('[ОК] Настройки читаются') },
                    @{ key = 'Конец'; title = 'Блокировки'; step = 'Блокировки'; lines = @('[ОК] Блокировки проверены') }
                )
            }
            $knownLine = '[ВНИМАНИЕ] Роль подрядчика без права чтения: 3 объекта'
            $fake = @{ selfcheck = @(
                    @{ tasks = (& $tasks @('[ОК] Права проверены', $knownLine)); sleep = 3 },
                    @{ tasks = (& $tasks @('[ОК] Права проверены', '[ВНИМАНИЕ] Роль подрядчика без права чтения: 4 объекта', '[ОШИБКА] Роль без права записи нового регистра')); sleep = 3; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check (-not $r.TimedOut) ("не уложился в {0} с" -f $TimeoutSec)
            Check (@($r.Output | Where-Object { $_ -match '^Остановлено: |Разбор прогона не получился|ParserError' }).Count -eq 0) 'скрипт упал'
            $events = @(foreach ($line in @($r.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $uiEvent = $null
                    try { $uiEvent = $line.Substring(5) | ConvertFrom-Json } catch { $uiEvent = $null }
                    if ($null -ne $uiEvent) { $uiEvent }
                })
            $plans = @($events | Where-Object { [string]$_.kind -eq 'plan' })
            Check ($plans.Count -ge 1) 'нет события plan'
            if ($plans.Count -ge 1) { Check (@($plans[0].parallel) -contains 'Проверка конфигурации (all)') ("параллельная проверка конфигурации не названа в плане: {0}" -f (@($plans[0].parallel) -join ', ')) }
            # «После»: предупреждение из эталона («до» записало его; число в тексте другое - приведение то же) - известное,
            # ошибки в эталоне нет - она новая.
            $after = @($events | Where-Object { [string]$_.kind -eq 'subplan' -and ([string]$_.title).StartsWith('Самопроверка после загрузки') })
            Check ($after.Count -gt 0) 'нет событий subplan самопроверки после загрузки'
            $seen = @(foreach ($item in $after) { foreach ($block in @($item.blocks)) { if ([string]$block.name -eq 'Метаданные и права' -and [int]$block.knownWarn -gt 0) { $block } } })
            Check ($seen.Count -gt 0) 'известное предупреждение шага «Метаданные и права» до экрана не дошло'
            if ($seen.Count -gt 0) {
                $last = $seen[$seen.Count - 1]
                Check ([int]$last.knownWarn -eq 1 -and [int]$last.knownErr -eq 0) ("известных у шага: предупреждений {0}, ошибок {1}; ждали 1 и 0" -f $last.knownWarn, $last.knownErr)
            }
            $other = @(foreach ($item in $after) { foreach ($block in @($item.blocks)) { if ([string]$block.name -ne 'Метаданные и права' -and ([int]$block.knownWarn + [int]$block.knownErr + [int]$block.knownSkip) -gt 0) { $block } } })
            Check ($other.Count -eq 0) 'известное приписано чужому шагу'
            # Обработке - то же файлом known.txt в папке сеанса «после»; читать его просит часть tiles=1 параметра запуска.
            $tilesCalls = Get-Calls $r @('ENTERPRISE', 'selfcheck', 'tiles=1')
            Check ($tilesCalls.Count -ge 1) 'обработку не попросили читать known.txt (tiles=1)'
            # Шапка экрана в окне 1С: гейт называет сеанс и зачем он (caption=, why=) - «до» и «после» по-разному.
            $captionBefore = Get-Calls $r @('ENTERPRISE', 'selfcheck', 'caption=Самопроверка до загрузки комплекта;why=Комплект ещё не загружен')
            Check ($captionBefore.Count -ge 1) 'сеансу «до» не переданы заголовок и пояснение экрана (caption=, why=)'
            $captionAfter = Get-Calls $r @('ENTERPRISE', 'selfcheck', 'caption=Самопроверка после загрузки комплекта;why=Комплект загружен')
            Check ($captionAfter.Count -ge 1) 'сеансу «после» не переданы заголовок и пояснение экрана (caption=, why=)'
            $knownFiles = @(Get-ChildItem -LiteralPath $r.RunDir -Recurse -Filter 'known.txt' -File | Where-Object { ([System.IO.File]::ReadAllText($_.FullName, $utf8)).Contains('0/1/0|Метаданные и права') })
            Check ($knownFiles.Count -ge 1) 'в known.txt нет строки «0/1/0|Метаданные и права»'
        }
    },
    @{
        Name = 'gate-exchange-snapshot-lastupdate'
        Text = 'обмены: в сообщениях сдвинулись только даты LastUpdate (в разобранном XML и в обрезанном) - зелёный, разницы снимков нет'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $tasks = {
                param([string]$Date)
                $whole = '<Message xmlns:msg="http://www.1c.ru/SSL/Exchange/Message"><msg:Header><msg:Format>EnterpriseData/1.8</msg:Format>' +
                    '<msg:Info><msg:Item><msg:Name>А</msg:Name><msg:LastUpdate>' + $Date + ':41</msg:LastUpdate></msg:Item>' +
                    '<msg:Item><msg:Name>Б</msg:Name><msg:LastUpdate>' + $Date + ':43</msg:LastUpdate></msg:Item></msg:Info></msg:Header>' +
                    '<Body xmlns="EnterpriseData/1.8"><Сумма>100</Сумма></Body></Message>'
                # Обрезанное сообщение как XML не разбирается: сравнивается строками, дату закрывает маска по умолчанию.
                $cut = '<Message xmlns:msg="http://www.1c.ru/SSL/Exchange/Message"><msg:Header>' + "`n`t`t<msg:LastUpdate>" + $Date + ":41</msg:LastUpdate>`n`t`t<msg:LastUpdate>" + $Date + ":43</msg:LastUpdate>`n<Body><Сумма>100"
                return @(
                    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
                    @{ key = 'Обмены'; title = 'Обмены'; step = 'Обмены'; lines = @('[ОК] Бухгалтерия: Документ.РеализацияТоваровУслуг выгружается')
                        snapshots = @{ 'обмен|Бухгалтерия|Документ.РеализацияТоваровУслуг|11111111-2222-3333-4444-555555555555' = $whole
                            'обмен|ЗУП|Справочник.Организации|22222222-3333-4444-5555-666666666666' = $cut } }
                )
            }
            $fake = @{ selfcheck = @(
                    @{ tasks = (& $tasks '2026-11-18T17:42') },
                    @{ tasks = (& $tasks '2026-11-19T09:05'); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Самопроверка после загрузки' 'OK'
            $step = Get-Step $r 'Самопроверка после загрузки'
            if ($null -ne $step) { Check ([string]$step.detail -match 'снимков 2, изменились 0') ("в итоге шага нет сведений о снимках: {0}" -f $step.detail) }
            if ($r.RunDir) { Check (-not (Test-Path -LiteralPath (Join-Path $r.RunDir 'selfcheck-after.snapshots.diff.txt'))) 'файл разницы есть, хотя сдвинулись только даты LastUpdate' }
        }
    },
    @{
        Name = 'gate-snapshot-masks'
        Text = 'снимки отличаются только тем, что закрыто SnapshotMasks (идентификатор, дата в обрезанном XML): зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ SnapshotMasks = @('(?<=<(?:\w+:)?CreationDate>)[^<]*', '(?<=Идентификатор=)[0-9a-f-]{36}') }
            $file = Add-InboxFile $sb $cfeName
            $before = "Регистр | Период=1; Идентификатор=11111111-2222-3333-4444-555555555555`n<msg:CreationDate>2026-11-17T10:00:00</msg:CreationDate>"
            $after = "Регистр | Период=1; Идентификатор=99999999-8888-7777-6666-555555555555`n<msg:CreationDate>2026-11-17T11:30:00</msg:CreationDate>"
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeTasks $before) }, @{ tasks = (New-ExchangeTasks $after); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            if ($r.RunDir) { Check (-not (Test-Path -LiteralPath (Join-Path $r.RunDir 'selfcheck-after.snapshots.diff.txt'))) 'есть разница снимков, хотя менялось только закрытое масками' }
        }
    },
    @{
        Name = 'gate-checkconfig-new-record'
        Text = 'проверка конфигурации нашла новое замечание: красный, обновление в базе остаётся по ответу'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ designer = @(@{ match = @('/CheckConfig'); exit = 101; log = '{CommonModule.Адаптация_ОбщийСервер.Module(12,5)}: Переменная не определена (Тест)' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Проверка конфигурации' 'FAIL'
            Check ($null -ne $r.Verdict -and $r.Verdict.kitDecision -eq 'kept') 'комплект не оставлен при -OnNotGreen Keep'
        }
    },
    @{
        Name = 'gate-checkconfig-101-without-diagnostics'
        Text = 'CheckConfig вернул 101 с пустым журналом или без /Out: красный с эталоном и без него'
        Run = {
            param($Name)
            foreach ($withBaseline in @($false, $true)) {
                foreach ($noLog in @($false, $true)) {
                    $sb = New-Sandbox ("{0}-{1}-{2}" -f $Name, $withBaseline, $noLog) -Config @{ ParallelCheckConfig = $withBaseline }
                    $baseline = Join-Path $sb 'baseline\erp_temp_test\checkconfig_all.norm.txt'
                    if ($withBaseline) {
                        New-Item -ItemType Directory -Path (Split-Path -Parent $baseline) -Force | Out-Null
                        [System.IO.File]::WriteAllText($baseline, 'Известное замечание', $utf8Bom)
                    }
                    $fake = @{ designer = @(@{ match = @('/CheckConfig'); exit = 101; noLog = $noLog }) }
                    $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
                    Check-Common $r
                    Check-Verdict $r 'RED' 1
                    Check-Step $r 'Проверка конфигурации' 'FAIL'
                    Check ((Get-Calls $r @('/CheckConfig')).Count -eq 1) 'CheckConfig должен выполниться один раз'
                    if ($r.RunDir) {
                        Check ((Test-Path -LiteralPath (Join-Path $r.RunDir 'checkconfig_all.log')) -eq (-not $noLog)) 'подставная 1С создала другой вариант журнала'
                        Check (-not (Test-Path -LiteralPath (Join-Path $r.RunDir 'checkconfig_all.norm.txt'))) 'неполный результат опубликован для сравнения'
                        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'run.ps1') -AcceptBaseline $r.RunDir | Out-Null
                        Check ($LASTEXITCODE -eq 0) 'не выполнена команда принятия эталона'
                    }
                    if ($withBaseline) {
                        Check (([System.IO.File]::ReadAllText($baseline, $utf8)) -eq 'Известное замечание') 'принятие неполного прогона изменило эталон'
                    } else { Check (-not (Test-Path -LiteralPath $baseline)) 'из неполного прогона создан эталон' }
                }
            }
        }
    },
    @{
        Name = 'gate-epf-new-green'
        Text = 'внешняя обработка, новая: запись в справочник, комплект из одних обработок - без проверок конфигуратором'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb 'Печать.epf'
            $fake = @{ regepf = @(@{ status = 'done'; isnew = '1'; objversion = '1.0' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Записать в справочник Печать' 'OK'
            Check-Step $r 'Проверки конфигуратором, канарейка, самопроверка' 'OK'
            Check ((Get-Calls $r @('/Cregepf', 'name=Печать.epf')).Count -eq 1) 'нет вызова regepf с именем файла'
            Check ((Get-Calls $r @('DESIGNER')).Count -eq 0) 'для одних обработок запускался конфигуратор'
            Check ($null -ne $r.Verdict -and @($r.Verdict.kitProcessings).Count -eq 1 -and $r.Verdict.kitProcessings[0].isNew -eq 'yes') 'в verdict.json нет обработки или она не новая'
        }
    },
    @{
        Name = 'gate-epf-action-sessions'
        Text = 'При записи обработки с действиями оператор может закрыть тестовую базу и завершить её сеансы. Для одной обработки вопрос пропускается.'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config.ActionsRegister = 'ВыполненныеДействия'
            $sb = New-Sandbox $Name $config
            $file = Add-InboxFile $sb 'Печать.epf'
            $runScript = Join-Path $sb 'run.ps1'
            $code = [IO.File]::ReadAllText($runScript).Replace('function Connect-TestBaseAgent {',
                ('. "$PSScriptRoot\test\fakecom.ps1"' + [Environment]::NewLine + 'function Connect-TestBaseAgent {'))
            $code = $code.Replace('$link.Connector = New-Object -ComObject V83.COMConnector',
                '$link.Connector = New-FakeComConnector $env:CI_FAKE_COM')
            [IO.File]::WriteAllText($runScript, $code, $utf8Bom)
            $com = New-ComState -Sessions @(
                @{ id = 4; base = 'erp_temp_test'; app = '1CV8C'; user = 'Тест'; host = 'pc1' },
                @{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Тест'; host = 'pc2' })
            $argsKit = '-Kit "{0}" -OnNotGreen Keep' -f $file
            $plain = Invoke-Script -Sandbox $sb -Arguments $argsKit -Com $com
            Check-Common $plain
            Check (@($plain.Output | Where-Object { $_ -match 'комплекту из одних обработок они не мешают' }).Count -gt 0) 'гейт не увидел сеанс тестовой базы'
            Check (@($plain.ComState.sessions).Count -eq 2) 'обычная обработка завершила сеансы'
            $null = Add-InboxFile $sb 'Печать.epf'
            $actions = New-Item -ItemType Directory -Path (Join-Path $sb 'actions')
            [IO.File]::WriteAllLines((Join-Path $actions.FullName '20000101-01-Тест.bsl'), [string[]]@('// @Действие Тест', '// @Зачем Проверка сеансов', '// @Автор Тест', '// @Задача Тест', 'Журнал.Добавить("Тест");'), $utf8Bom)
            $source = Join-Path (Split-Path -Parent $ciRoot) 'epf'
            $template = New-Item -ItemType Directory -Path (Join-Path $sb 'tools\src')
            Copy-Item -LiteralPath (Join-Path $source 'ДействияПослеОбновления.xml'), (Join-Path $source 'ДействияПослеОбновления') -Destination $template.FullName -Recurse
            $mixed = Invoke-Script -Sandbox $sb -Arguments ($argsKit + ' -ActionsDir actions') -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'есть сеансы'; Item = '^Поставить блокировку' })
            Check-Common $mixed
            Check (@($mixed.ComState.sessions).Count -eq 1 -and $mixed.ComState.sessions[0].id -eq 5) 'после выбора должны остаться только сеансы другой базы'
            Check (@($mixed.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_temp_test .*sessionsDenied=1' }).Count -gt 0) 'запрет входа не установлен'
            Check (-not $mixed.ComState.bases.erp_temp_test.sessionsDenied) 'свой запрет входа не снят'
            Check-Step $mixed 'Действия после обновления' 'OK'
        }
    },
    @{
        Name = 'gate-epf-form-error-unregister'
        Text = 'новая обработка, форма не создаётся: красный, откат снимает её из справочника по имени и ссылке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb 'Печать.epf'
            $fake = @{ regepf = @(@{ status = 'done'; isnew = '1'; ref = '11111111-2222-3333-4444-555555555555'; formerror = @('ВнешняяОбработка.Печать.Форма.Форма: тест') }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Rollback' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Записать в справочник Печать' 'FAIL'
            Check ((Get-Calls $r @('/Cunregepf', 'name=Печать', 'ref=11111111-2222-3333-4444-555555555555')).Count -eq 1) 'новая обработка не снята по имени и ссылке'
            Check ($null -ne $r.Verdict -and $r.Verdict.kitDecision -eq 'rolledBack') 'откат не выполнен'
        }
    },
    @{
        Name = 'gate-epf-update-restore'
        Text = 'обработка обновлена и сломалась: откат записывает прежнюю версию из old.b64'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb 'Печать.epf'
            $fake = @{ regepf = @(
                    @{ status = 'done'; isnew = '0'; old = 'ПРЕЖНЯЯ'; oldversion = '1.0'; objversion = '1.1'; check = 'error'; checkerror = 'не подключилась: тест' },
                    @{ status = 'done'; isnew = '0' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Rollback' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check ((Get-Calls $r @('/Cregepf')).Count -eq 2) 'нет второго regepf - отката прежней версией'
            if ($r.RunDir) {
                $restored = Join-Path $r.RunDir 'epf\Печать\rollback\new.b64'
                $text = ''
                if (Test-Path -LiteralPath $restored) { $text = $utf8.GetString([Convert]::FromBase64String([System.IO.File]::ReadAllText($restored).Trim())) }
                Check ($text -eq 'ПРЕЖНЯЯ') ("при откате записана не прежняя версия: «{0}»" -f $text)
                Check (Test-Path -LiteralPath (Join-Path $r.RunDir 'epf\Печать\прежняя_Печать.epf')) 'прежняя версия не сохранена файлом'
            }
        }
    },
    @{
        Name = 'gate-epfdir-build'
        Text = 'выгрузка обработки в файлы: конфигуратор собирает .epf, потом запись в справочник'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $xml = Add-InboxFile $sb 'Печать_выгрузка\Печать.xml' $epfDump
            $kitSub = Split-Path -Parent $xml
            [IO.File]::WriteAllText(($kitSub + '.gate.json'), '{"ref":"","folder":"Печать","sha256":""}', $utf8)
            $savedCard = @{objectName='Печать'; title='Печать актов'; version='2'; kind='Печатная форма'; use='Используется'; deleted=$false; safeMode=$true; targets=@('Документ.Акт')}
            $fake = @{regepf=@(@{status='done'; cardjson=(ConvertTo-Json -InputObject $savedCard -Compress)})}
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $kitSub) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Собрать Печать из файлов' 'OK'
            Check-Step $r 'Записать в справочник Печать' 'OK'
            Check ((Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles', 'Печать.xml', 'Печать.epf')).Count -eq 1) 'нет сборки обработки конфигуратором'
            $vp = $r.Verdict.kitProcessings[0]
            $expectedSha = (Get-FileHash -LiteralPath $vp.file -Algorithm SHA256).Hash.ToLowerInvariant()
            Check ($vp.folder -eq 'Печать' -and $vp.loadedSha256 -eq $expectedSha) 'в verdict.json не сохранились folder и loadedSha256 собранной обработки'
            $resume = Get-Content -Raw -Encoding UTF8 (Join-Path $r.RunDir 'resume.json') | ConvertFrom-Json
            $rp = $resume.kit.processings[0]
            Check ($rp.folder -eq 'Печать' -and $rp.loadedSha256 -eq $expectedSha) 'в resume.json не сохранились folder и loadedSha256 собранной обработки'
            $card = ConvertFrom-Json -InputObject $vp.registeredCard
            Check ($rp.registeredCard -ceq $vp.registeredCard -and $card.ref -eq $vp.ref -and $card.fileHash -ceq ('sha256:' + $expectedSha) -and
                ($card.targets -join ',') -ceq 'Документ.Акт') 'сохранённое назначение, ссылка или фактический SHA регистрации потерялись'
        }
    },
    @{
        Name = 'gate-processing-pipeline'
        Text = 'следующая сборка завершается во время первой регистрации; сбой сборки не запускает запись второй карточки'
        Run = {
            param($Name)
            foreach ($broken in @($false, $true)) {
                $sb = New-Sandbox ("{0}-{1}" -f $Name, $broken)
                $kit = Join-Path $sb 'inbox'
                $null = Add-InboxFile $sb 'Альфа\Альфа.xml' ($epfDump.Replace('Печать', 'Альфа'))
                $null = Add-InboxFile $sb 'Бета\Бета.xml' ($epfDump.Replace('Печать', 'Бета'))
                $fake = @{
                    regepf = @(@{ status = 'done'; waitBuild = 'Бета' }, @{ status = 'done' })
                    designer = @(@{ match = @('Бета.xml'); waitRegistration = 'Альфа' })
                }
                if ($broken) {
                    $fake.regepf = @(@{ status = 'done' })
                    $fake.designer = @(@{ match = @('/LoadExternalDataProcessorOrReportFromFiles', 'Бета.xml'); exit = 1; log = 'Ошибка сборки' })
                }
                $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $kit) -Fake $fake
                Check-Common $r
                Check-Step $r 'Записать в справочник Альфа' 'OK'
                Check ((Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles', 'Бета.xml')).Count -eq 1) 'второй файл должен собраться один раз'
                if ($broken) {
                    Check-Verdict $r 'RED' 1
                    Check-Step $r 'Собрать Бета из файлов' 'FAIL'
                    Check ((Get-Calls $r @('/Cregepf', 'name=Бета')).Count -eq 0) 'запущена запись после ошибки сборки'
                }
                else {
                    Check-Verdict $r 'GREEN' 0
                    Check-Step $r 'Записать в справочник Бета' 'OK'
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'timeline.ps1') $r.RunDir -Quiet | Out-Null
                    $text = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'timeline.txt'), $utf8)
                    Check ($text.Contains('Фоновая сборка обработок: файлов 1')) 'в разборе нет отдельного времени фоновой сборки'
                }
            }
        }
    },
    @{
        Name = 'gate-processing-first-card'
        Text = 'Первое создание по UUID проходит мимо чтения резервной копии отсутствующей карточки'
        Run = {
            param($Name)
            $module = 'ВыполнитьПослеОбновления\Forms\Форма\Ext\Form\Module.bsl'
            $form = Join-Path $ciRoot ('tools\src\' + $module)
            if (-not (Test-Path -LiteralPath $form)) { $form = Join-Path (Split-Path -Parent $ciRoot) ('epf\' + $module) }
            $source = [IO.File]::ReadAllText($form, $utf8)
            $body = [regex]::Match($source, '(?ms)^Процедура ПослеЧтенияФайлаОбработки\([^\r\n]*\).*?^КонецПроцедуры').Value
            $read = $body.IndexOf('ТекущаяОбработкаНаСервере(')
            Check ($read -gt 0) 'нет чтения прежнего файла для обновления'
            $create = 'Если\s+Автозапуск\.ОжидаемыйХешФайла\s*=\s*"absent"\s+Тогда\s+ЗарегистрироватьОбработкуАвтозапуском\(\);\s+Возврат;\s+КонецЕсли;'
            Check ($body.Substring(0, $read) -match $create) 'первая загрузка дошла до чтения отсутствующей карточки'
        }
    },
    # ** Хлебников С.Ю. 20261124 Повтор после подтверждённой записи сохраняет исходный откат.
    @{
        Name = 'gate-processing-resume-hash'
        Text = 'Повтор адресной загрузки сверяет ранее записанные байты под блокировкой'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb 'Печать.epf'
            $ref = '11111111-2222-3333-4444-555555555555'
            $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            $proof = @{ ref=$ref; sha256=$hash; expectedTargetHash='absent' } | ConvertTo-Json
            [IO.File]::WriteAllText($file + '.gate.json', $proof, $utf8)
            $fake = @{ regepf = @(@{ status='done'; isnew='1'; formerror=@('форма не открылась') }) }
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $first
            Check-Verdict $first 'RED' 1
            Check ((Get-Calls $first @('regepf','casfile=absent||', ('ref=' + $ref))).Count -eq 1) 'новая карточка не защищена'
            # ** Хлебников С.Ю. 20261124 Старый отчёт может хранить другое написание того же пути из inbox.
            $saved = @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Recurse -Filter 'resume.json')
            Check ($saved.Count -eq 1) 'нет единственного состояния первого прогона'
            $state = [IO.File]::ReadAllText($saved[0].FullName) | ConvertFrom-Json
            $state.kit.processings[0].path = Join-Path (Split-Path -Parent $file) ('.\' + (Split-Path -Leaf $file))
            [IO.File]::WriteAllText($saved[0].FullName, ($state | ConvertTo-Json -Depth 12), $utf8Bom)
            # ** Хлебников С.Ю. 20261124 конец
            Start-Sleep -Seconds 1
            $second = Invoke-Script -Sandbox $sb -Arguments '-Resume last -FromStep load -OnNotGreen Keep' -Fake @{ regepf=@(@{status='done'}) }
            Check-Common $second
            Check-Verdict $second 'GREEN' 0
            Check ((Get-Calls $second @('regepf', ('casfile=' + $hash + '||'), ('ref=' + $ref))).Count -eq 1) 'повтор без проверки записанного хеша'
        }
    },
    # ** Хлебников С.Ю. 20261124 конец
    @{
        Name = 'gate-processing-target-rollback'
        Text = 'откат обновления карточки по ref возвращает файл именно в выбранную карточку'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb 'Печать.epf'
            $ref = '11111111-2222-3333-4444-555555555555'
            [IO.File]::WriteAllText(($file + '.gate.json'), ('{"ref":"' + $ref + '"}'), $utf8)
            $fake = @{ regepf = @(@{ status = 'done'; old = 'прежний файл'; formerror = @('отказ формы') }, @{ status = 'done' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Rollback' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check ((Get-Calls $r @('/Cregepf', ('ref=' + $ref))).Count -eq 2) 'при откате пропала ссылка на исходную карточку'
        }
    },
    @{
        Name = 'gate-processing-form-scope'
        Text = 'ошибку отдельной именованной формы проверяет диагностический режим'
        Run = {
            param($Name)
            foreach ($strict in @($false, $true)) {
                $sb = New-Sandbox ("{0}-{1}" -f $Name, $strict) -Config @{ ProcessingAllForms = $strict }
                $file = Add-InboxFile $sb 'Печать.epf'
                $fake = @{ regepf = @(@{ status = 'done'; namedFormErrors = @('Форма.Служебная: не передано основание') }) }
                $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
                Check-Common $r
                if ($strict) { Check-Verdict $r 'RED' 1 } else { Check-Verdict $r 'GREEN' 0 }
            }
        }
    },
    @{
        Name = 'gate-mixed-kit'
        Text = 'расширение и обработка вместе: расширение грузится, обработка записывается после него, проверки идут'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            Add-InboxFile $sb ('20261117\' + $cfeName) | Out-Null
            Add-InboxFile $sb '20261117\Печать.epf' | Out-Null
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f (Join-Path $sb 'inbox\20261117'))
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Загрузить Адаптация' 'OK'
            Check-Step $r 'Записать в справочник Печать' 'OK'
            Check-Step $r 'Проверка конфигурации' 'OK'
            # Порядок вызовов - по номерам строк журнала подставной 1С.
            $loadAt = -1
            $regAt = -1
            for ($i = 0; $i -lt $r.Calls.Count; $i++) {
                if ($loadAt -lt 0 -and $r.Calls[$i].Line.Contains('/LoadCfg')) { $loadAt = $i }
                if ($regAt -lt 0 -and $r.Calls[$i].Line.Contains('/Cregepf')) { $regAt = $i }
            }
            Check ($loadAt -ge 0 -and $regAt -gt $loadAt) ("обработка записана не после загрузки расширения (загрузка - вызов {0}, запись - {1})" -f $loadAt, $regAt)
        }
    },
    @{
        Name = 'gate-exchange-snapshot-changed'
        Text = 'обмены: тот же документ выгрузился в сообщение по-другому - жёлтый, разница в файле, эталон снимков не сдвигается'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(
                    @{ tasks = (New-ExchangeTasks (New-ExchangeMessage '2026-11-17T10:00:00' 5 '100')) },
                    @{ tasks = (New-ExchangeTasks (New-ExchangeMessage '2026-11-17T11:30:00' 6 '120')); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'YELLOW' 2
            Check-Step $r 'Самопроверка после загрузки' 'WARN'
            if ($r.RunDir) {
                $diffFile = Join-Path $r.RunDir 'selfcheck-after.snapshots.diff.txt'
                Check (Test-Path -LiteralPath $diffFile) 'нет файла разницы снимков'
                if (Test-Path -LiteralPath $diffFile) {
                    $diff = [System.IO.File]::ReadAllText($diffFile, $utf8)
                    # Строки разницы - с отступами разложенного XML: «-       <Сумма>100</Сумма>».
                    Check ($diff -match '(?m)^- +<Сумма>100</Сумма>' -and $diff -match '(?m)^\+ +<Сумма>120</Сумма>') ("в разнице нет изменённой суммы: {0}" -f $diff)
                    Check (-not $diff.Contains('CreationDate') -and -not $diff.Contains('MessageNo')) 'в разнице поля заголовка, которые меняются сами по себе'
                }
                $reference = @(Get-ChildItem -LiteralPath (Join-Path $sb 'baseline') -Recurse -Filter 'selfcheck.snapshots.txt' -File)
                Check ($reference.Count -eq 1) 'нет эталонных снимков'
                if ($reference.Count -eq 1) { Check ([System.IO.File]::ReadAllText($reference[0].FullName, $utf8).Contains('<Сумма>100</Сумма>')) 'эталон снимков сдвинулся на изменённый' }
            }
        }
    },
    @{
        Name = 'gate-exchange-snapshot-same'
        Text = 'обмены: сообщения отличаются только датой и номерами в заголовке - зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(
                    @{ tasks = (New-ExchangeTasks (New-ExchangeMessage '2026-11-17T10:00:00' 5 '100')) },
                    @{ tasks = (New-ExchangeTasks (New-ExchangeMessage '2026-11-17T11:30:00' 6 '100')); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Самопроверка после загрузки' 'OK'
            $step = Get-Step $r 'Самопроверка после загрузки'
            if ($null -ne $step) { Check ([string]$step.detail -match 'снимков 1, изменились 0') ("в итоге шага нет сведений о снимках: {0}" -f $step.detail) }
            if ($r.RunDir) { Check (-not (Test-Path -LiteralPath (Join-Path $r.RunDir 'selfcheck-after.snapshots.diff.txt'))) 'файл разницы есть, хотя менялся только заголовок' }
        }
    },
    @{
        # ** Хлебников С.Ю. 20261120
        Name = 'gate-before-reason'
        Text = 'самопроверка «до загрузки»: код обработки тот же - берётся из эталона; код обработки изменился - снимается заново, в итоге шага и в run.log сказано, что изменилось'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $srcA = 'a' * 64
            $srcB = 'b' * 64
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ src = $srcA; build = '20261120.065748' }, @{ fingerprint = 'после'; src = $srcA; build = '20261120.065748' }) }
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $first; Check-Verdict $first 'GREEN' 0
            $last = Join-Path $sb 'baseline\erp_temp_test\selfcheck.last.txt'
            Check ((Test-Path -LiteralPath $last) -and ([System.IO.File]::ReadAllText($last, $utf8).Contains('part:selfchecksrc=' + $srcA))) 'в selfcheck.last.txt нет состава отпечатка'
            # Сборка другая, код тот же: обработка отвечает «то же» (отпечаток из кода), «до» не снимается.
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ fingerprint = 'после'; src = $srcA; build = '20261120.130631' }, @{ fingerprint = 'после'; src = $srcA; build = '20261120.130631' }) }
            $same = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $same; Check-Verdict $same 'GREEN' 0
            $step = Get-Step $same 'Самопроверка до загрузки'
            Check ($null -ne $step -and [string]$step.detail -like 'не запускалась*') ("«до» снималась, хотя код обработки тот же: {0}" -f $(if ($null -ne $step) { $step.detail } else { 'нет шага' }))
            # Код обработки изменился: повтор обязателен, причина - в итоге шага.
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ fingerprint = 'новый код'; src = $srcB; build = '20261120.165501' }, @{ fingerprint = 'после3'; src = $srcB; build = '20261120.165501' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r
            $step = Get-Step $r 'Самопроверка до загрузки'
            Check ($null -ne $step -and [string]$step.detail -match 'снималось заново, потому что изменился код обработки самопроверки \(сборка 20261120\.130631 -> 20261120\.165501\)') ("нет причины полного прохода в итоге шага: {0}" -f $(if ($null -ne $step) { $step.detail } else { 'нет шага' }))
            if ($r.RunDir) { Check ([System.IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log'), $utf8).Contains('Самопроверка до загрузки выполнялась полностью: изменился код обработки самопроверки')) 'нет причины полного прохода в run.log' }
        }
    },
    @{
        # ** Хлебников С.Ю. 20261120
        Name = 'gate-timeline'
        Text = 'разбор времени прогона (timeline.ps1): по папке прогона - путь до вердикта без оценок, шаги, группы самопроверки'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ }, @{ tasks = $errorTasks; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            if (-not $r.RunDir) { Check $false 'нет папки прогона'; return }
            $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'timeline.ps1') $r.RunDir -Quiet 2>&1
            Check ($LASTEXITCODE -eq 0) ("timeline.ps1 упал: {0}" -f (@($output) -join ' | '))
            $timeline = Join-Path $r.RunDir 'timeline.txt'
            if (-not (Test-Path -LiteralPath $timeline)) { Check $false 'нет timeline.txt'; return }
            $text = [System.IO.File]::ReadAllText($timeline, $utf8)
            Check ($text.Contains('Путь от старта до вердикта')) 'в timeline.txt нет пути до вердикта'
            Check ($text -match 'вердикт \d\d\.\d\d \d\d:\d\d:\d\d RED') ("вердикт не найден по run.log или оценён: {0}" -f ($text -split "`n" | Select-Object -First 2))
            Check ($text.Contains('самопроверка')) 'в пути до вердикта нет самопроверки'
            Check (Test-Path -LiteralPath (Join-Path $r.RunDir 'selfcheck-groups.txt')) 'нет selfcheck-groups.txt'
        }
    },
    @{
        # ** Хлебников С.Ю. 20261120
        Name = 'gate-selfcheck-group-lanes'
        Text = 'замер одной группы самопроверки: одним исполнителем и двумя - только задания группы, второй исполнитель взял половину, сверка заданий без пропусков, selfcheck-compare: результаты совпали; эталон не тронут'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $fake = @{ selfcheck = @(@{ tasks = $laneTasks; sleep = 0.2 }) }
            $one = Invoke-Script -Sandbox $sb -Arguments ('-SelfCheckGroup "{0}" -SelfCheckWorkers 1' -f $laneGroup) -Fake $fake
            Check-Common $one
            Check ((Get-Calls $one @('selfcheck', ('only=' + $laneGroup))).Count -eq 1) 'обработке не передана группа (only=)'
            Check ((Get-Calls $one @('selfcheck', 'worker=2')).Count -eq 0) 'один исполнитель, а запускался второй'
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            $two = Invoke-Script -Sandbox $sb -Arguments ('-SelfCheckGroup "{0}" -SelfCheckWorkers 2' -f $laneGroup) -Fake $fake
            Check-Common $two
            Check ((Get-Calls $two @('selfcheck', 'worker=2', ('split=' + $laneGroup))).Count -eq 1) 'второй исполнитель не запускался'
            $runs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'selfcheck-runs') -Directory | Sort-Object Name)
            if ($runs.Count -ne 2) { Check $false ("замеров {0}, ждали 2" -f $runs.Count); return }
            $info = [System.IO.File]::ReadAllText((Join-Path $runs[1].FullName 'group-run.txt'), $utf8)
            Check ($info.Contains('workers=2') -and $info.Contains('state=done') -and -not $info.Contains('problem=')) ("итог замера двумя: {0}" -f $info)
            $norm = [System.IO.File]::ReadAllText((Join-Path $runs[1].FullName 'selfcheck-group.norm.txt'), $utf8)
            Check (-not $norm.Contains('Окружение') -and -not $norm.Contains('Перепроведение')) 'в замер попали задания не из группы'
            $lanes = @([System.IO.File]::ReadAllLines((Join-Path $runs[1].FullName 'selfcheck-group.lanes.txt'), $utf8) | Where-Object { $_ })
            Check ($lanes.Count -eq 4 -and @($lanes | Where-Object { $_ -match "^2`t" }).Count -eq 2) ("сверка заданий: {0}" -f ($lanes -join ' | '))
            Check (@($lanes | Where-Object { $_ -notmatch "`t1`t1$" }).Count -eq 0) ("задание выполнено не ровно один раз: {0}" -f ($lanes -join ' | '))
            $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'selfcheck-compare.ps1') $runs[0].FullName $runs[1].FullName 2>&1
            Check ($LASTEXITCODE -eq 0) ("selfcheck-compare: результаты не совпали или сбой ({0}): {1}" -f $LASTEXITCODE, ((@($output) | Select-Object -Last 6) -join ' | '))
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\selfcheck.norm.txt'))) 'замер группы записал эталон самопроверки'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\selfcheck.last.txt'))) 'замер группы записал отпечаток самопроверки'
        }
    },
    @{
        # ** Хлебников С.Ю. 20261120
        Name = 'gate-selfcheck-lanes-run'
        Text = 'прогон с комплектом, SelfCheckWorkers = 2: «до» и «после» двумя исполнителями, второй начинает по сигналу и берёт половину группы, сверка без пропусков, зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $laneConfig
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = $laneTasks }, @{ tasks = $laneTasks; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check ((Get-Calls $r @('selfcheck', 'worker=2')).Count -eq 2) ("второй исполнитель запускался {0} раз, ждали 2 (до и после)" -f (Get-Calls $r @('selfcheck', 'worker=2')).Count)
            Check-Step $r 'Самопроверка после загрузки' 'OK'
            if ($r.RunDir) {
                foreach ($label in @('before', 'after')) {
                    $lanesFile = Join-Path $r.RunDir ("selfcheck-{0}.lanes.txt" -f $label)
                    if (-not (Test-Path -LiteralPath $lanesFile)) { Check $false ("нет сверки заданий {0}" -f $label); continue }
                    $lanes = @([System.IO.File]::ReadAllLines($lanesFile, $utf8) | Where-Object { $_ })
                    Check ($lanes.Count -eq 6 -and @($lanes | Where-Object { $_ -notmatch "`t1`t1$" }).Count -eq 0) ("сверка {0}: {1}" -f $label, ($lanes -join ' | '))
                }
                $journal = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'selfcheck-after.journal.txt'), $utf8)
                Check ($journal.Contains('##### исполнитель 2')) 'в журнале нет части второго исполнителя'
            }
        }
    },
    @{
        # ** Хлебников С.Ю. 20261123 Первый и второй начинают с чтений, смешанная группа ждёт.
        Name = 'gate-selfcheck-lanes-early'
        Text = 'ранние чтения: два плана совпали, смешанная группа и проведение выполняются первым после чтений'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{SelfCheckWorkers=2; SelfCheckSplitGroup=$laneGroup; SelfCheckEarlyReads=$true}
            $file = Add-InboxFile $sb $cfeName
            $tasks = @($laneTasks[0],
                @{key='КомпиляцияМодулей/Первый'; title='Первый'; step='Модули'; lines=@('[ОК] Первый')},
                @{key='КомпиляцияМодулей/Второй'; title='Второй'; step='Модули'; lines=@('[ОК] Второй')},
                @{key='Форма/Смешанная'; title='Смешанная'; step='Смешанная группа'; lines=@('[ОК] Смешанная')},
                @{key='Сценарии/Запись'; title='Запись'; step='Смешанная группа'; lines=@('[ОК] Запись')}) + @($laneTasks[1..5])
            $fake = @{selfcheck=@(@{tasks=$tasks},@{tasks=$tasks;fingerprint='после'})}
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check ((Get-Calls $r @('selfcheck','worker=2','earlyreads=1')).Count -eq 2) 'второму не передан режим ранних чтений'
            $first = @(Get-Content -Encoding UTF8 -LiteralPath (Join-Path $r.RunDir 'selfcheck-after\w1-try1\plan.txt'))
            $second = @(Get-Content -Encoding UTF8 -LiteralPath (Join-Path $r.RunDir 'selfcheck-after\w2-try1\plan.txt'))
            Check (($first -join '|') -ceq ($second -join '|') -and $first.Count -eq 10) 'планы исполнителей различаются'
            $sep = [char]9
            Check ($first[1].Split($sep)[1] -eq '2' -and $first[1].EndsWith('КомпиляцияМодулей/Второй')) 'второму не назначена ранняя компиляция'
            Check (@($first[6..9] | Where-Object { $_.Split($sep)[1] -ne '1' }).Count -eq 0) 'смешанная группа ушла второму'
            Check ($first[7].EndsWith('Форма/Смешанная') -and $first[9].Contains('ПерепроведениеДокументов/')) 'нарушен порядок последовательных заданий'
        }
    },
    @{
        Name = 'gate-selfcheck-lanes-compile'
        Text = 'Второй исполнитель завершает чтение данных до операций первого и проверяет модули параллельно с ними.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{SelfCheckWorkers=2; SelfCheckSplitGroup=$laneGroup; SelfCheckEarlyReads=$true}
            $file = Add-InboxFile $sb $cfeName
            $tasks = @(foreach ($i in 1..12) {
                @{key=("КомпиляцияМодулей/Менеджер|Документы.Док{0}" -f $i); title=("Менеджер {0}" -f $i); step='Модули'; lines=@('[ОК] Менеджер')}
            }) + @($laneTasks[1..5])
            $fake = @{selfcheck=@(@{tasks=$tasks; sleep=0.8}, @{tasks=$tasks; sleep=0.8; fingerprint='после'})}
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r
            Check-Verdict $r 'GREEN' 0
            foreach ($label in 'before','after') {
                $dir = Join-Path $r.RunDir ('selfcheck-' + $label)
                $first = @(Get-ChildItem -LiteralPath (Join-Path $dir 'w1-try1') -Filter 'p*.txt' | Where-Object Name -match '^p\d+')
                $second = @(Get-ChildItem -LiteralPath (Join-Path $dir 'w2-try1') -Filter 'p*.txt' | Where-Object Name -match '^p\d+')
                $write = @($first | Where-Object { Select-String -LiteralPath $_.FullName -Pattern '^@@key=ПерепроведениеДокументов/' -Quiet })
                $compile = @($second | Where-Object { Select-String -LiteralPath $_.FullName -Pattern '^@@key=КомпиляцияМодулей/Менеджер\|' -Quiet } | Sort-Object Name)
                $forms = @($second | Where-Object { Select-String -LiteralPath $_.FullName -Pattern '^@@key=Форма/' -Quiet } | Sort-Object Name)
                Check ($compile.Count -eq 12 -and $write.Count -eq 1 -and $forms.Count -eq 2) 'План не выделил 12 проверок менеджеров второму исполнителю'
                if ($compile.Count -eq 12 -and $write.Count -eq 1 -and $forms.Count -eq 2) {
                    Check ($forms[-1].LastWriteTimeUtc -le $compile[0].LastWriteTimeUtc) 'Компиляция началась до окончания чтений второго'
                    Check ($write[0].LastWriteTimeUtc -ge $compile[0].LastWriteTimeUtc -and $write[0].LastWriteTimeUtc -lt $compile[-1].LastWriteTimeUtc) 'Первый должен начать операции во время компиляции у второго'
                }
            }
        }
    },
    @{
        # ** Хлебников С.Ю. 20261120
        Name = 'gate-selfcheck-lanes-crash'
        Text = 'два исполнителя, второй оборвался после первого задания: задание, на котором он оборвался, - ошибка, его невыполненное задание названо в итоге шага, первый дождался и закончил, вердикт не зелёный'
        Run = {
            param($Name)
            $config = @{ SelfCheckWorkers = 2; SelfCheckSplitGroup = $laneGroup; SelfCheckRestarts = 0 }
            $sb = New-Sandbox $Name -Config $config
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = $laneTasks }, @{ tasks = $laneTasks; fingerprint = 'после'; exitAfterW2 = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r
            Check ($null -ne $r.Verdict -and $r.Verdict.verdict -ne 'GREEN') 'второй исполнитель оборвался, а вердикт зелёный'
            $step = Get-Step $r 'Самопроверка после загрузки'
            Check ($null -ne $step -and [string]$step.detail -match 'не выполнены задания из списка \(1\): Форма/Справочник\.Г\.Форма\.ФормаЭлемента \(исполнитель 2\)') ("невыполненное задание не названо: {0}" -f $(if ($null -ne $step) { $step.detail } else { 'нет шага' }))
            Check ($null -ne $step -and [string]$step.detail -match 'исполнитель 2, сеанс 1: клиент 1С закрылся без итога') ("обрыв второго исполнителя не назван: {0}" -f $(if ($null -ne $step) { $step.detail } else { 'нет шага' }))
            if ($r.RunDir) {
                $norm = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'selfcheck-after.norm.txt'), $utf8)
                Check ($norm.Contains('[ОК] Перепроведение') -or $norm.Contains('ПерепроведениеДокументов/Документ.А')) 'первый исполнитель не дошёл до шагов после группы'
            }
        }
    },
    @{
        # ** Хлебников С.Ю. 20261120
        Name = 'gate-selfcheck-lanes-old-processing'
        Text = 'SelfCheckWorkers = 2, а обработка деления не знает (нет plan.txt): второй исполнитель не запускается, самопроверка идёт одним, зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $laneConfig
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = $laneTasks; noPlan = $true }, @{ tasks = $laneTasks; fingerprint = 'после'; noPlan = $true }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check ((Get-Calls $r @('selfcheck', 'worker=2')).Count -eq 0) 'обработка без деления, а второй исполнитель запускался: две самопроверки разом'
            if ($r.RunDir) { Check ([System.IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log'), $utf8).Contains('шла одним исполнителем')) 'в run.log не сказано, что самопроверка шла одним исполнителем' }
        }
    },
    @{
        Name = 'gate-coverage-new-uncovered'
        Text = 'карта покрытия: первый прогон - эталон, во втором новый перехват без проверки и регламентное задание - жёлтый'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = $coverageTasks }, @{ tasks = $coverageTasks; fingerprint = 'после' }); dumps = @{ 'Адаптация' = $coverageDumpFirst } }
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $first; Check-Verdict $first 'GREEN' 0
            Check-Step $first 'Карта покрытия' 'OK'
            if ($first.RunDir) {
                $map = [System.IO.File]::ReadAllText((Join-Path $first.RunDir 'coverage.txt'), $utf8)
                Check ($map.Contains("covered`tперехват|Адаптация|Документ.ЗаказКлиента|модуль объекта|ОбработкаПроведения")) ("перехват ЗаказКлиента не покрыт: {0}" -f $map)
            }
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            # Комплект после зелёного прогона ушёл из inbox: кладём его снова.
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = $coverageTasks; fingerprint = 'после' }, @{ tasks = $coverageTasks; fingerprint = 'после2' }); dumps = @{ 'Адаптация' = $coverageDumpSecond } }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'YELLOW' 2
            Check-Step $r 'Карта покрытия' 'WARN'
            Check ((Get-Step $r 'Карта покрытия').detail.Contains('Новых пробелов в покрытии по сравнению с эталоном: 2')) 'по итогу карты не видно, почему изменился статус'
            if ($r.RunDir) {
                $new = @([System.IO.File]::ReadAllLines((Join-Path $r.RunDir 'coverage.new.txt'), $utf8) | Where-Object { $_ })
                Check ($new.Count -eq 2) ("нового непокрытого {0}, ждали 2: {1}" -f $new.Count, ($new -join ' | '))
                Check (@($new | Where-Object { $_ -match 'РеализацияТоваровУслуг' -and $_ -match 'ПередЗаписью' }).Count -eq 1) 'новый перехват РеализацияТоваровУслуг не в новом непокрытом'
                Check (@($new | Where-Object { $_ -match 'регламентное\|Адаптация\|Адаптация_Чистка' }).Count -eq 1) 'регламентное задание не в новом непокрытом'
                Check (@($new | Where-Object { $_ -match 'ЗаказКлиента' }).Count -eq 0) 'покрытый перехват попал в новое непокрытое'
            }
        }
    },
    @{
        Name = 'gate-coverage-sources'
        Text = 'карта покрытия: компиляция в настоящем формате ключей (КомпиляцияМодулей/ОбщийМодуль|Имя, .../Менеджер|Документы.Имя) - compiled; свой общий модуль - в карте (вызван шагом - covered, только компилируется - compiled, ничем - none); перехват правил обмена на отправку - covered выгрузкой, на загрузку - нет, но covered указанием «покрывает:»; подписка на все документы и подписка без источников - covered; изменён перехват на загрузку без проверки - жёлтый'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $adopted = { param([string]$Kind, [string]$ObjectName) ('<MetaDataObject><{0}><Properties><ObjectBelonging>Adopted</ObjectBelonging><Name>{1}</Name></Properties></{0}></MetaDataObject>' -f $Kind, $ObjectName) }
            $own = { param([string]$ObjectName) ('<MetaDataObject><CommonModule><Properties><Name>{0}</Name></Properties></CommonModule></MetaDataObject>' -f $ObjectName) }
            $exchangeModule = "&После(`"ПКО_Документ_РеализацияТоваровУслуг_Отправка_ПриКонвертацииДанныхXDTO`")`nПроцедура А1()`nКонецПроцедуры`n" +
                "&После(`"ПКО_Документ_ПоступлениеТоваров_Получение_ПриКонвертацииДанныхXDTO`")`nПроцедура А2()`nКонецПроцедуры`n" +
                "&После(`"ПОД_Справочник_Номенклатура_Получение_ПриОбработке`")`nПроцедура А3()`nКонецПроцедуры"
            $dump = @{
                'CommonModules/Адаптация_Свой.xml' = (& $own 'Адаптация_Свой'); 'CommonModules/Адаптация_Свой/Ext/Module.bsl' = 'Процедура А() Экспорт КонецПроцедуры'
                'CommonModules/Адаптация_Вызываемый.xml' = (& $own 'Адаптация_Вызываемый'); 'CommonModules/Адаптация_Вызываемый/Ext/Module.bsl' = 'Функция ЗначениеНастройки() Экспорт КонецФункции'
                'CommonModules/Адаптация_Ничей.xml' = (& $own 'Адаптация_Ничей'); 'CommonModules/Адаптация_Ничей/Ext/Module.bsl' = 'Процедура Б() Экспорт КонецПроцедуры'
                'CommonModules/ОбщегоНазначенияСервер.xml' = (& $adopted 'CommonModule' 'ОбщегоНазначенияСервер')
                'CommonModules/ОбщегоНазначенияСервер/Ext/Module.bsl' = "&После(`"ЗаписатьНастройку`")`nПроцедура Адаптация_ЗаписатьНастройку()`nКонецПроцедуры"
                'Documents/ЗаказКлиента.xml' = (& $adopted 'Document' 'ЗаказКлиента')
                'Documents/ЗаказКлиента/Ext/ManagerModule.bsl' = "&Перед(`"ПриОпределенииНастроек`")`nПроцедура Адаптация_ПриОпределенииНастроек()`nКонецПроцедуры"
                'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат.xml' = (& $adopted 'CommonModule' 'МенеджерОбменаЧерезУниверсальныйФормат')
                'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = $exchangeModule
                'EventSubscriptions/Адаптация_ВсеДокументы.xml' = '<MetaDataObject><EventSubscription><Properties><Name>Адаптация_ВсеДокументы</Name><Source><v8:Type>cfg:DocumentObject</v8:Type></Source><Handler>CommonModule.Адаптация_Свой.ПередЗаписью</Handler></Properties></EventSubscription></MetaDataObject>'
                'EventSubscriptions/Адаптация_БезИсточников.xml' = '<MetaDataObject><EventSubscription><Properties><Name>Адаптация_БезИсточников</Name><Source/><Handler>CommonModule.Адаптация_Свой.ПриЗаписи</Handler></Properties></EventSubscription></MetaDataObject>'
            }
            $tasks = @(
                @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
                @{ key = 'КомпиляцияМодулей/ОбщийМодуль|Адаптация_Свой'; title = 'ОбщийМодуль.Адаптация_Свой'; step = 'КомпиляцияМодулей'; lines = @('[ОК] ОбщийМодуль.Адаптация_Свой: компилируется') },
                @{ key = 'КомпиляцияМодулей/ОбщийМодуль|ОбщегоНазначенияСервер'; title = 'ОбщийМодуль.ОбщегоНазначенияСервер'; step = 'КомпиляцияМодулей'; lines = @('[ОК] ОбщийМодуль.ОбщегоНазначенияСервер: компилируется') },
                @{ key = 'КомпиляцияМодулей/Менеджер|Документы.ЗаказКлиента'; title = 'Документы.ЗаказКлиента, модуль менеджера'; step = 'КомпиляцияМодулей'; lines = @('[ОК] Документы.ЗаказКлиента, модуль менеджера: компилируется') },
                @{ key = 'ОперацииСДокументами|Документ.РеализацияТоваровУслуг'; title = 'Операции: РеализацияТоваровУслуг'; step = 'ОперацииСДокументами'; lines = @('[ОК] Документ.РеализацияТоваровУслуг: новый, проверка заполнения, запись копии') },
                @{ key = 'Настройки'; title = 'Настройки'; step = 'Настройки'; lines = @('[ОК] Адаптация_Вызываемый.ЗначениеНастройки: настройка читается') },
                @{ key = 'ЗащитаЗагрузки'; title = 'Защита загрузки'; step = 'ЗащитаЗагрузки'; lines = @('[ОК] Загрузка от узла прочитана без записи; покрывает: ОбщийМодуль.МенеджерОбменаЧерезУниверсальныйФормат.ПОД_Справочник_Номенклатура_Получение_ПриОбработке') },
                @{ key = 'Обмены'; title = 'Обмены'; step = 'Обмены'; lines = @('[ОК] Обмены, Бухгалтерия: Документ.СписаниеДС: сообщение обмена сформировано без ошибок'); snapshots = @{ ('выгрузка|Бухгалтерия|Документ.СписаниеДС|' + $exchangeUid) = 'ok' } })
            $first = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ selfcheck = @(@{ tasks = $tasks }); dumps = @{ 'Адаптация' = $dump } }
            Check-Common $first
            if (-not $first.RunDir) { return }
            $map = @{}
            foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $first.RunDir 'coverage.txt'), $utf8)) { $parts = $line.TrimStart([char]0xFEFF).Split("`t"); if ($parts.Count -ge 2) { $map[$parts[1]] = $parts[0] } }
            $expect = [ordered]@{
                'модуль|Адаптация|ОбщийМодуль.Адаптация_Свой' = 'compiled'
                'модуль|Адаптация|ОбщийМодуль.Адаптация_Вызываемый' = 'covered'
                'модуль|Адаптация|ОбщийМодуль.Адаптация_Ничей' = 'none'
                'перехват|Адаптация|ОбщийМодуль.ОбщегоНазначенияСервер|модуль|ЗаписатьНастройку' = 'compiled'
                'перехват|Адаптация|Документ.ЗаказКлиента|модуль менеджера|ПриОпределенииНастроек' = 'compiled'
                'перехват|Адаптация|ОбщийМодуль.МенеджерОбменаЧерезУниверсальныйФормат|модуль|ПКО_Документ_РеализацияТоваровУслуг_Отправка_ПриКонвертацииДанныхXDTO' = 'covered'
                'перехват|Адаптация|ОбщийМодуль.МенеджерОбменаЧерезУниверсальныйФормат|модуль|ПКО_Документ_ПоступлениеТоваров_Получение_ПриКонвертацииДанныхXDTO' = 'none'
                'перехват|Адаптация|ОбщийМодуль.МенеджерОбменаЧерезУниверсальныйФормат|модуль|ПОД_Справочник_Номенклатура_Получение_ПриОбработке' = 'covered'
                'подписка|Адаптация|Адаптация_ВсеДокументы' = 'covered'
                'подписка|Адаптация|Адаптация_БезИсточников' = 'covered'
            }
            foreach ($key in @($expect.Keys)) {
                $got = '(нет в карте)'
                if ($map.ContainsKey($key)) { $got = $map[$key] }
                Check ($got -eq $expect[$key]) ("{0}: {1}, ждали {2}" -f $key, $got, $expect[$key])
            }
            # Эталон перехватов правил обмена - этот прогон; во втором меняется перехват на загрузку, а загрузку никто не проверяет.
            $baseline = Join-Path $sb 'baseline\erp_temp_test'
            New-Item -ItemType Directory -Path $baseline -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $first.RunDir 'exchange-rules.state.txt') -Destination (Join-Path $baseline 'exchange-rules.state.txt') -Force
            Copy-Item -LiteralPath (Join-Path $first.RunDir 'exchange-rules.findings.txt') -Destination (Join-Path $baseline 'exchange-rules.findings.txt') -Force
            Copy-Item -LiteralPath (Join-Path $first.RunDir 'coverage.txt') -Destination (Join-Path $baseline 'coverage.txt') -Force
            $dump['CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl'] = $exchangeModule.Replace("Процедура А2()`nКонецПроцедуры", "Процедура А2()`n	Сообщить(1);`nКонецПроцедуры")
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $second = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ selfcheck = @(@{ tasks = $tasks; fingerprint = 'второй' }); dumps = @{ 'Адаптация' = $dump } }
            Check-Common $second
            $step = Get-Step $second 'Карта покрытия'
            Check ($null -ne $step -and $step.status -eq 'WARN' -and [string]$step.detail -match 'перехват правил обмена на загрузку, а загрузку ничто не проверяло.*ПоступлениеТоваров_Получение') ("карта покрытия: изменённый перехват на загрузку без проверки не жёлтый: " + $(if ($null -ne $step) { [string]$step.detail } else { 'шага нет' }))
        }
    },
    @{
        Name = 'gate-exchange-kit-broke'
        Text = 'обмены: до загрузки выгрузка проходила, после упала - красный; «после» выгружает набор «до» (exch=), строка в начале разбора'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'ok') }, @{ tasks = (New-ExchangeResultTasks 'fail'); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Обмены: до и после' 'FAIL'
            Check-Step $r 'Самопроверка после загрузки' 'FAIL'
            Check ((Get-Calls $r @('selfcheck', 'exch=')).Count -eq 1) 'набор объектов «до» (exch=) не передан в самопроверку «после» ровно один раз'
            if ($r.RunDir) {
                $setFile = Join-Path $r.RunDir 'exchange-set.txt'
                Check (Test-Path -LiteralPath $setFile) 'нет файла набора объектов exchange-set.txt'
                if (Test-Path -LiteralPath $setFile) {
                    Check ([System.IO.File]::ReadAllText($setFile, $utf8).Contains(("Бухгалтерия`tДокумент.СписаниеДС`t{0}" -f $exchangeUid))) 'в наборе нет объекта прогона «до»'
                }
                $reportText = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'report.txt'), $utf8)
                $top = $reportText.Substring(0, [Math]::Max(0, $reportText.IndexOf('КОРОТКО')))
                Check ($top.Contains('ОБМЕН СЛОМАН КОМПЛЕКТОМ')) ("в начале разбора нет строки о сломанном обмене: {0}" -f $top)
            }
        }
    },
    @{
        Name = 'gate-exchange-set-snapshot-flag'
        Text = 'обмены: exchange-set.txt помечает четвёртой колонкой «снимок» только объекты, чьи XML-снимки «обмен|...» есть в эталоне «до»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $pkgUid = '11111111-2222-3333-4444-555555555555'
            $queueUid = '66666666-7777-8888-9999-000000000000'
            $snaps = @{
                ('выгрузка|Бухгалтерия|Документ.РеализацияТоваровУслуг|' + $pkgUid) = 'ok'
                ('обмен|Бухгалтерия|Документ.РеализацияТоваровУслуг|' + $pkgUid) = '<Message><Body>ok</Body></Message>'
                ('выгрузка|Бухгалтерия|Документ.СписаниеДС|' + $queueUid) = 'ok'
            }
            $tasks = @(@{
                key = 'Обмены'; title = 'Обмены'; step = 'Обмены'
                lines = @(
                    '[ОК] Обмены, Бухгалтерия: Документ.РеализацияТоваровУслуг: сообщение обмена сформировано без ошибок',
                    '[ОК] Обмены, Бухгалтерия: Документ.СписаниеДС: сообщение обмена сформировано без ошибок'
                )
                snapshots = $snaps
            })
            $fake = @{ selfcheck = @(@{ tasks = $tasks }, @{ tasks = $tasks; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Самопроверка после загрузки' 'OK'
            if ($r.RunDir) {
                $setFile = Join-Path $r.RunDir 'exchange-set.txt'
                Check (Test-Path -LiteralPath $setFile) 'нет файла exchange-set.txt'
                if (Test-Path -LiteralPath $setFile) {
                    $rows = @([System.IO.File]::ReadAllLines($setFile, $utf8) | ForEach-Object { $_.TrimStart([char]0xFEFF) } | Where-Object { $_ })
                    $pkgRow = "Бухгалтерия`tДокумент.РеализацияТоваровУслуг`t{0}`tснимок" -f $pkgUid
                    $queueRow = "Бухгалтерия`tДокумент.СписаниеДС`t{0}" -f $queueUid
                    Check ($rows -contains $pkgRow) ("в exchange-set.txt нет пометки «снимок» для объекта пакета: {0}" -f ($rows -join ' | '))
                    Check ($rows -contains $queueRow) ("в exchange-set.txt объект очереди не должен иметь пометку «снимок»: {0}" -f ($rows -join ' | '))
                }
            }
        }
    },
    @{
        Name = 'gate-exchange-asis-broken'
        Text = 'обмены: прогон «как есть» (комплекта нет), выгрузка упала - красный, но в начале разбора не «сломан комплектом», а «не выгружается, сломано не им»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'fail') }) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r
            Check-Step $r 'Обмены: до и после' 'FAIL'
            if ($r.RunDir) {
                $reportText = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'report.txt'), $utf8)
                $top = $reportText.Substring(0, [Math]::Max(0, $reportText.IndexOf('КОРОТКО')))
                Check ($top.Contains('ОБМЕН НЕ ВЫГРУЖАЕТСЯ (комплекта не было')) ("в начале разбора нет строки «не выгружается, сломано не им»: {0}" -f $top)
                Check (-not $top.Contains('СЛОМАН КОМПЛЕКТОМ')) 'без комплекта написано «сломан комплектом»'
            }
        }
    },
    @{
        Name = 'gate-canapply-engine-ignored'
        Text = 'проверка применимости: замечание движка тестов (UnitTestEngine, «YAXUNIT: Не найден метод ...») не в счёт - его нет в рабочей; замечание своего расширения - в счёт'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $engineLine = 'YAXUNIT: Не найден метод "ErrorDisplayProcessing", указанный в аннотации метода "ЮТErrorDisplayProcessing".'
            $fake = @{ designer = @(@{ match = @('/CheckCanApplyConfigurationExtensions'); exit = 0; log = $engineLine }) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Проверка применимости' 'OK'
            $own = @{ designer = @(@{ match = @('/CheckCanApplyConfigurationExtensions'); exit = 0; log = ($engineLine + "`r`n" + 'Адаптация: Не найден метод "ПриЗаписи", указанный в аннотации метода "АГБ_ПриЗаписи".') }) }
            Reset-FakeState $sb
            $r2 = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $own
            Check-Common $r2
            Check-Step $r2 'Проверка применимости' 'FAIL'
        }
    },
    @{
        Name = 'gate-exchange-kit-still-broken'
        Text = 'обмены: выгрузка падает и до, и после загрузки - жёлтый «обмен сломан ещё до загрузки комплекта», в эталоне не прячется'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'fail') }, @{ tasks = (New-ExchangeResultTasks 'fail'); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'YELLOW' 2
            Check-Step $r 'Обмены: до и после' 'WARN'
            Check-Step $r 'Самопроверка после загрузки' 'OK'
            $step = Get-Step $r 'Обмены: до и после'
            if ($null -ne $step) { Check ([string]$step.detail -match 'обмен сломан ещё до загрузки комплекта' -and [string]$step.detail -match 'ГосКонтракт') ("в шаге нет текста о сломанном до комплекта обмене: {0}" -f $step.detail) }
            if ($r.RunDir) {
                $reportText = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'report.txt'), $utf8)
                $top = $reportText.Substring(0, [Math]::Max(0, $reportText.IndexOf('КОРОТКО')))
                Check ($top.Contains('обмен сломан ещё до загрузки комплекта')) ("в начале разбора нет строки о сломанном обмене: {0}" -f $top)
            }
        }
    },
    @{
        Name = 'gate-exchange-kit-fixed'
        Text = 'обмены: до загрузки выгрузка падала, после проходит - зелёный, «выгрузка починилась»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'fail') }, @{ tasks = (New-ExchangeResultTasks 'ok'); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Обмены: до и после' 'OK'
            $step = Get-Step $r 'Обмены: до и после'
            if ($null -ne $step) { Check ([string]$step.detail -match 'выгрузка починилась') ("в шаге нет «выгрузка починилась»: {0}" -f $step.detail) }
        }
    },
    @{
        Name = 'gate-exchange-rules-r1'
        Text = 'правила обмена: ПКС со свойством конфигурации в правиле со структурой - красный (ИзменениеИКонтроль и &После по имени), правило с объектом и #Удаление - без замечаний, R4 по подрядчику'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ContractorExtensions = @('Доработки') }
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'ok') }); dumps = @{ 'Доработки' = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = $rulesModule } } }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Правила обмена' 'FAIL'
            if ($r.RunDir) {
                $lines = @([System.IO.File]::ReadAllLines((Join-Path $r.RunDir 'exchange-rules.txt'), $utf8) | Where-Object { $_ })
                $r1 = @($lines | Where-Object { $_.StartsWith('[ОШИБКА] R1 ') })
                Check ($r1.Count -eq 2) ("ошибок R1 {0}, ждали 2: {1}" -f $r1.Count, ($lines -join ' | '))
                $control = @($r1 | Where-Object { $_ -match 'Склады_ИзСтруктуры' -and $_ -match ('строка {0}:' -f $rulesInsertLine) -and $_ -match '«Ответственный»' })
                Check ($control.Count -eq 1) ("нет R1 на строке {0} в правиле со структурой: {1}" -f $rulesInsertLine, ($r1 -join ' | '))
                Check (@($r1 | Where-Object { $_ -match 'Кассы_ИзСтруктуры' -and $_ -match 'определено по имени' }).Count -eq 1) 'нет R1 для &После по имени правила'
                Check (@($lines | Where-Object { $_ -match 'R1 ' -and $_ -match 'Доработки_ДобавитьПКО_Справочник_Склады \(' }).Count -eq 0) 'замечание на правило с объектом-источником'
                Check (@($lines | Where-Object { $_ -match '«Старое»' }).Count -eq 0) 'замечание на ПКС из #Удаление'
                $r4 = @($lines | Where-Object { $_.StartsWith('[ИНФО] R4 ') })
                Check ($r4.Count -gt 0) 'нет записей ИНФО R4 по расширению подрядчика'
                Check (@($r4 | Where-Object { $_ -match 'в чужой код гейт не пишет' }).Count -eq 0) 'в R4 осталась лишняя приписка про чужой код'
                Check (@($r4 | Where-Object { $_ -match 'Доработки_ДобавитьПКО_Справочник_Кассы_ИзСтруктуры' -and $_ -match 'перехват' }).Count -eq 0) 'R4 на перехват с пометкой автора'
                $step = Get-Step $r 'Правила обмена'
                Check ($null -ne $step -and [string]$step.detail -match 'R1: ошибок 2, снято исключением 0;') ("R4 исказил счётчик снятых исключением R1: {0}" -f $step.detail)
            }
        }
    },
    @{
        Name = 'gate-exchange-rules-r4-info'
        Text = 'R4 по расширению подрядчика пишется как ИНФО без приписки про чужой код и не желтит гейт даже при новой непомеченной вставке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ContractorExtensions = @('Доработки') }
            $docModule = "&ИзменениеИКонтроль(`"СформироватьДанные`")`nПроцедура Доработки_СформироватьДанные()`n`t#Вставка`n`tА = 1;`n`t#КонецВставки`nКонецПроцедуры"
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'ok') }); dumps = @{ 'Доработки' = @{ 'Documents/Реализация/Ext/ManagerModule.bsl' = $docModule } } }
            $first = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $first; Check-Verdict $first 'GREEN' 0
            Check-Step $first 'Правила обмена' 'OK'
            $step = Get-Step $first 'Правила обмена'
            Check ($null -ne $step -and [string]$step.detail -match 'R1: ошибок 0, снято исключением 0;') ("неверный счётчик R1 в шаге: {0}" -f $step.detail)
            Check ($null -ne $step -and [string]$step.detail -match 'R2 и R1 по выражению: замечаний 0, новых 0;') ("R4 попал в предупреждения R2/R1: {0}" -f $step.detail)
            if ($first.RunDir) {
                $lines = @([System.IO.File]::ReadAllLines((Join-Path $first.RunDir 'exchange-rules.txt'), $utf8) | Where-Object { $_ })
                $r4 = @($lines | Where-Object { $_.StartsWith('[ИНФО] R4 ') })
                Check ($r4.Count -eq 2) ("записей ИНФО R4 {0}, ждали 2 (перехват и #Вставка): {1}" -f $r4.Count, ($lines -join ' | '))
                Check (@($r4 | Where-Object { $_ -match 'в чужой код гейт не пишет' }).Count -eq 0) 'в тексте R4 осталась приписка про чужой код'
                $newLines = @([System.IO.File]::ReadAllLines((Join-Path $first.RunDir 'exchange-rules.new.txt'), $utf8) | Where-Object { $_ })
                Check ($newLines.Count -eq 0) ("R4 попал в exchange-rules.new.txt: {0}" -f ($newLines -join ' | '))
                $findingKeys = @([System.IO.File]::ReadAllLines((Join-Path $first.RunDir 'exchange-rules.findings.txt'), $utf8) | Where-Object { $_ })
                Check (@($findingKeys | Where-Object { $_.StartsWith('R4|') }).Count -eq 0) ("R4 попал в эталон предупреждений: {0}" -f ($findingKeys -join ' | '))
            }
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            # Добавляем ещё одну непомеченную #Вставка — шаг и вердикт остаются зелёными.
            $docModule2 = $docModule.Replace('КонецПроцедуры', "`t#Вставка`n`tБ = 2;`n`t#КонецВставки`nКонецПроцедуры")
            $fake.dumps['Доработки'] = @{ 'Documents/Реализация/Ext/ManagerModule.bsl' = $docModule2 }
            $second = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $second; Check-Verdict $second 'GREEN' 0
            Check-Step $second 'Правила обмена' 'OK'
            if ($second.RunDir) {
                $lines2 = @([System.IO.File]::ReadAllLines((Join-Path $second.RunDir 'exchange-rules.txt'), $utf8) | Where-Object { $_ })
                $r4Second = @($lines2 | Where-Object { $_.StartsWith('[ИНФО] R4 ') })
                Check ($r4Second.Count -eq 3) ("после второй вставки записей ИНФО R4 {0}, ждали 3: {1}" -f $r4Second.Count, ($lines2 -join ' | '))
            }
        }
    },
    @{
        Name = 'gate-exchange-rules-exception'
        Text = 'правила обмена: исключение площадки с живым перехватом-гарантией снимает R1 (ИНФО); перехват пропал - снова красный'
        Run = {
            param($Name)
            $exception = @{ Rule = 'Справочник_Склады_ИзСтруктуры'; Property = 'Ответственный'; Reason = 'ключ дописывает перехват'; GuardExtension = 'Адаптация'; GuardMethod = 'СтруктураКлючейСклада' }
            $sb = New-Sandbox $Name -Config @{ ExchangeRuleExceptions = @($exception) }
            $guard = "&Вместо(`"СтруктураКлючейСклада`")`nФункция Адаптация_СтруктураКлючейСклада()`n`tВозврат ПродолжитьВызов();`nКонецФункции"
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'ok') }); dumps = @{
                    'Доработки' = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = $rulesModuleControlOnly }
                    'Адаптация' = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = $guard } } }
            $first = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $first; Check-Verdict $first 'GREEN' 0
            Check-Step $first 'Правила обмена' 'OK'
            if ($first.RunDir) {
                $lines = @([System.IO.File]::ReadAllLines((Join-Path $first.RunDir 'exchange-rules.txt'), $utf8) | Where-Object { $_ })
                Check (@($lines | Where-Object { $_.StartsWith('[ИНФО] R1 ') -and $_ -match 'снято исключением' }).Count -eq 1) ("нет ИНФО «снято исключением»: {0}" -f ($lines -join ' | '))
            }
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            $fake.dumps['Адаптация'] = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = "Функция Адаптация_СтруктураКлючейСклада()`n`tВозврат Новый Структура;`nКонецФункции" }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            Check-Step $r 'Правила обмена' 'FAIL'
            $step = Get-Step $r 'Правила обмена'
            if ($r.RunDir) {
                $lines = @([System.IO.File]::ReadAllLines((Join-Path $r.RunDir 'exchange-rules.txt'), $utf8) | Where-Object { $_ })
                Check (@($lines | Where-Object { $_.StartsWith('[ОШИБКА] R1 ') -and $_ -match 'оно не действует' }).Count -eq 1) ("нет R1 «исключение не действует»: {0}" -f ($lines -join ' | '))
            }
        }
    },
    @{
        Name = 'gate-exchange-rules-changed-skip'
        Text = 'правила обмена изменены (R3), а шаг «Обмены» ничего не выгрузил (пропуск) - не зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $skipTasks = @(
                @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
                @{ key = 'Обмены'; title = 'Обмены'; step = 'Обмены'; lines = @('[ПРОПУСК] Обмены: пакет сценариев не назвал узлы обмена для снимков.') })
            $module = "&ИзменениеИКонтроль(`"ДобавитьПКО_Справочник_Склады`")`nПроцедура Доработки_ДобавитьПКО_Справочник_Склады(ПравилаКонвертации)`n`tПравилоКонвертации.ОбъектДанных = Метаданные.Справочники.Склады;`nКонецПроцедуры"
            $fake = @{ selfcheck = @(@{ tasks = $skipTasks }); dumps = @{ 'Доработки' = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = $module } } }
            $first = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $first; Check-Verdict $first 'GREEN' 0
            Check-Step $first 'Правила обмена' 'OK'
            Check ($null -eq (Get-Step $first 'Обмены: до и после')) 'шаг «Обмены: до и после» в первом прогоне, хотя правила не менялись и выгрузок нет'
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            $fake.dumps['Доработки'] = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = ($module.Replace('КонецПроцедуры', "`tПравилоКонвертации.ИспользоватьКэш = Ложь;`nКонецПроцедуры")) }
            $fake.selfcheck = @(@{ tasks = $skipTasks; fingerprint = 'второй' })
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r; Check-Verdict $r 'YELLOW' 2
            Check-Step $r 'Обмены: до и после' 'WARN'
            $step = Get-Step $r 'Обмены: до и после'
            if ($null -ne $step) { Check ([string]$step.detail -match 'правила обмена изменены, а обмен не проверен') ("нет текста «обмен не проверен»: {0}" -f $step.detail) }
            if ($r.RunDir) {
                $changes = @([System.IO.File]::ReadAllLines((Join-Path $r.RunDir 'exchange-rules.changes.txt'), $utf8) | Where-Object { $_ })
                Check ($changes.Count -eq 1 -and $changes[0] -match '^изменён перехват: ') ("изменения перехватов: {0}" -f ($changes -join ' | '))
            }
        }
    },
    @{
        Name = 'gate-parallel-checkconfig'
        Text = 'проверка конфигурации стартует после выгрузки расширений в файлы (ей нужен конфигуратор) и идёт параллельно с самопроверкой, итог - перед вердиктом; сообщения «конфигуратор занят» нет; ci.exe получает оценку, сколько осталось'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ designer = @(@{ match = @('/CheckConfig'); sleep = 6 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Проверка конфигурации' 'OK'
            if ($null -ne $r.Verdict) {
                $names = @($r.Verdict.steps | ForEach-Object { [string]$_.name })
                $checkAt = [array]::IndexOf($names, 'Проверка конфигурации (all)')
                $selfAt = [array]::IndexOf($names, 'Самопроверка после загрузки')
                Check ($checkAt -gt $selfAt -and $selfAt -ge 0) ("итог проверки конфигурации не после самопроверки: {0}" -f ($names -join ' | '))
            }
            $checkCall = -1
            $selfCall = -1
            for ($i = 0; $i -lt $r.Calls.Count; $i++) {
                if ($checkCall -lt 0 -and $r.Calls[$i].Line.Contains('/CheckConfig')) { $checkCall = $i }
                if ($r.Calls[$i].Line.Contains('selfcheck')) { $selfCall = $i }
            }
            # Журнал подставной 1С пишется по завершении вызова: самопроверка «после» кончилась раньше проверки.
            Check ($selfCall -ge 0 -and $checkCall -gt $selfCall) ("проверка конфигурации кончилась не после самопроверки (вызовы {0} и {1})" -f $checkCall, $selfCall)
            # Старт - по строкам «начато»: после последней выгрузки расширения в файлы (конфигуратор у базы один,
            # раньше выгрузка упиралась в «конфигуратор занят» и ждала всю проверку) и до самопроверки «после».
            $outLines = @($r.Output | ForEach-Object { [string]$_ })
            $startAt = -1
            $lastDumpAt = -1
            $selfStartAt = -1
            for ($i = 0; $i -lt $outLines.Count; $i++) {
                if ($outLines[$i] -match 'Проверка конфигурации \(all\): начато .*идёт параллельно') { $startAt = $i }
                if ($outLines[$i] -match 'Выгрузить .+ в файлы: начато') { $lastDumpAt = $i }
                if ($selfStartAt -lt 0 -and $outLines[$i] -match 'Самопроверка после загрузки: начато') { $selfStartAt = $i }
            }
            Check ($lastDumpAt -ge 0) 'в прогоне не было выгрузки расширений в файлы: порядок старта проверки не проверен'
            Check ($startAt -gt $lastDumpAt -and $selfStartAt -gt $startAt) ("параллельная проверка конфигурации стартовала не между выгрузкой расширений в файлы и самопроверкой (строки {0}, {1}, {2})" -f $lastDumpAt, $startAt, $selfStartAt)
            Check (@($outLines | Where-Object { $_ -match 'конфигуратор занят' }).Count -eq 0) 'в обычном прогоне есть сообщение «конфигуратор занят»'
            $eta = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('"progress"') -and $_ -match '"remaining":\d+' })
            Check ($eta.Count -gt 0) 'в событиях хода нет оценки, сколько осталось (remaining)'
        }
    },
    @{
        Name = 'gate-accept-menu'
        Text = 'красный прогон, комплект оставлен: в меню пункт «Принять новое последнего прогона в эталон», после подтверждения новое в эталоне и пункт пропадает'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ }, @{ tasks = $errorTasks; fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'RED' 1
            $runDir = $r.RunDir
            Check (@($r.Output | Where-Object { $_ -match 'пункт «Принять новое последнего прогона в эталон»' }).Count -eq 1) 'в конце прогона нет подсказки про пункт меню'
            $m = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Принять новое последнего прогона в эталон' },
                @{ Kind = 'confirm'; Header = 'Принять новое прогона'; Yes = $true },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check-Common $m
            Check (Test-Path -LiteralPath (Join-Path $runDir 'accepted.txt')) 'прогон не отмечен принятым (accepted.txt)'
            $norm = Join-Path $sb 'baseline\erp_temp_test\selfcheck.norm.txt'
            Check ((Test-Path -LiteralPath $norm) -and ([System.IO.File]::ReadAllText($norm, $utf8) -match 'не компилируется')) 'новая ошибка не попала в эталон самопроверки'
            $menus = @($m.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Гейт расширений') })
            Check ($menus.Count -eq 2) ("меню показано {0} раз, ждали 2" -f $menus.Count)
            if ($menus.Count -eq 2) {
                Check ($menus[0].Contains('Принять новое последнего прогона')) 'в первом меню нет пункта принятия'
                Check (-not $menus[1].Contains('Принять новое последнего прогона')) 'после принятия пункт остался в меню'
            }
        }
    },
    @{
        Name = 'gate-site-config'
        Text = 'настройки площадки из config.site.psd1: ключа нет в config.psd1 - берётся из поставки (R4 по подрядчику)'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            [System.IO.File]::WriteAllLines((Join-Path $sb 'config.site.psd1'), [string[]]@('@{', "    ContractorExtensions = @('Доработки')", '}'), $utf8Bom)
            $fake = @{ selfcheck = @(@{ tasks = (New-ExchangeResultTasks 'ok') }); dumps = @{ 'Доработки' = @{ 'CommonModules/МенеджерОбменаЧерезУниверсальныйФормат/Ext/Module.bsl' = $rulesModule } } }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r
            if ($r.RunDir) {
                $lines = @([System.IO.File]::ReadAllLines((Join-Path $r.RunDir 'exchange-rules.txt'), $utf8))
                Check (@($lines | Where-Object { $_.StartsWith('[ИНФО] R4 ') }).Count -gt 0) 'R4 не сработал: ContractorExtensions из config.site.psd1 не подхватился'
                Check ([System.IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log'), $utf8) -match 'config\.site\.psd1: ContractorExtensions') 'в run.log нет строки о настройках площадки'
            }
        }
    },
    @{
        Name = 'gate-metrics-slow'
        Text = 'время ключевых операций: проведение стало в 9 раз дольше истории - жёлтый; замер не попадает в снимки'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $statsDir = Join-Path $sb 'stats'
            New-Item -ItemType Directory -Path $statsDir -Force | Out-Null
            $metricKey = 'проведение|Документ.РеализацияТоваровУслуг|11111111-0000-0000-0000-000000000001'
            $history = @(
                ("2026-11-10 10:00:00`terp_temp_test`t20261110-100000`tafter`t{0}`t110" -f $metricKey),
                ("2026-11-11 10:00:00`terp_temp_test`t20261111-100000`tafter`t{0}`t95" -f $metricKey),
                ("2026-11-11 10:00:00`terp_temp_test`t20261111-100000`tafter`tпроведение|Документ.Другой|x`t5000" -f $metricKey))
            [System.IO.File]::WriteAllLines((Join-Path $statsDir 'metrics.csv'), [string[]]$history, $utf8Bom)
            $tasksWith = {
                param([string]$Ms)
                return @(
                    @{ key = 'Окружение'; title = 'Окружение и расширения'; step = 'Окружение'; lines = @('[ОК] Обработка запущена под полными правами') },
                    @{ key = 'ПерепроведениеДокументов|Документ|РеализацияТоваровУслуг'; title = 'Перепроведение'; step = 'ПерепроведениеДокументов'
                        lines = @('[ОК] Реализация 1: перепроведён, движений 4, как и было'); snapshots = @{ ('время|' + $metricKey) = $Ms } }
                )
            }
            $fake = @{ selfcheck = @(@{ tasks = (& $tasksWith '100') }, @{ tasks = (& $tasksWith '900'); fingerprint = 'после' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'YELLOW' 2
            Check-Step $r 'Время ключевых операций' 'WARN'
            $step = Get-Step $r 'Время ключевых операций'
            if ($null -ne $step) { Check ([string]$step.detail -match '900 мс, обычно 100 мс') ("в шаге нет замера: {0}" -f $step.detail) }
            if ($r.RunDir) {
                Check (-not (Test-Path -LiteralPath (Join-Path $r.RunDir 'selfcheck-after.snapshots.txt'))) 'замер попал в снимки'
                $metricsFile = Join-Path $r.RunDir 'selfcheck-after.metrics.txt'
                Check ((Test-Path -LiteralPath $metricsFile) -and [System.IO.File]::ReadAllText($metricsFile, $utf8).Contains("900`t" + $metricKey)) 'нет файла замеров после'
            }
            $after = @([System.IO.File]::ReadAllLines((Join-Path $statsDir 'metrics.csv'), $utf8) | Where-Object { $_ -match [regex]::Escape($metricKey) })
            Check ($after.Count -eq 4) ("в истории {0} замеров ключа, ждали 4 (2 было, до и после)" -f $after.Count)
        }
    },
    @{
        Name = 'gate-metrics-print-document'
        Text = 'время печати: новый образец не сравнивается с чужим или старым общим ключом; замедление того же документа остаётся жёлтым'
        Run = {
            param($Name)
            # Контракт производителя: УИД берётся из той же ссылки, которая передаётся БСП для печати.
            $module = 'ВыполнитьПослеОбновления\Ext\ObjectModule.bsl'
            $sourcePath = Join-Path $ciRoot ('tools\src\' + $module)
            if (-not (Test-Path -LiteralPath $sourcePath)) { $sourcePath = Join-Path (Split-Path -Parent $ciRoot) ('epf\' + $module) }
            $source = [System.IO.File]::ReadAllText($sourcePath, $utf8)
            $printBody = [regex]::Match($source, '(?s)Процедура ПроверитьПечатнуюФорму\(.*?КонецПроцедуры').Value
            Check ($printBody -match 'ОбъектыПечати\.Добавить\(Ссылка\)') 'ссылка образца не передаётся печати'
            Check ($printBody -match 'ЗаписатьЗамер\("печать\|"[^;]*Строка\(Ссылка\.УникальныйИдентификатор\(\)\)') 'в ключе замера печати нет УИД напечатанного документа'
            $commandKey = 'печать|Документ.РеализацияТоваровУслуг|РасходнаяНакладная'
            $firstKey = $commandKey + '|11111111-0000-0000-0000-000000000001'
            $secondKey = $commandKey + '|22222222-0000-0000-0000-000000000002'
            foreach ($sameDocument in @($false, $true)) {
                $case = 'changed'
                $nowKey = $secondKey
                $expectedStatus = 'OK'
                $expectedCompared = 0
                if ($sameDocument) { $case = 'same'; $nowKey = $firstKey; $expectedStatus = 'WARN'; $expectedCompared = 1 }
                $sb = New-Sandbox ($Name + '-' + $case)
                $statsDir = Join-Path $sb 'stats'
                New-Item -ItemType Directory -Path $statsDir -Force | Out-Null
                $history = @($commandKey, $firstKey | ForEach-Object {
                    $key = $_
                    1..3 | ForEach-Object { "2026-11-10 10:00:00`terp_temp_test`thistory-$_`tafter`t$key`t100" }
                })
                [System.IO.File]::WriteAllLines((Join-Path $statsDir 'metrics.csv'), [string[]]$history, $utf8Bom)
                $tasks = @(@{ key = 'ПечатныеФормы/Документ|РеализацияТоваровУслуг'; title = 'Печать'; step = 'ПечатныеФормы'
                    lines = @('[ОК] Печатная форма сформирована'); snapshots = @{ ('время|' + $nowKey) = '900' } })
                $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ selfcheck = @(@{ tasks = $tasks }) }
                Check-Common $r
                Check-Step $r 'Время ключевых операций' $expectedStatus
                $step = Get-Step $r 'Время ключевых операций'
                if ($null -ne $step) {
                    Check ([string]$step.detail -match ('сравнено с историей ' + $expectedCompared + ',')) ('неверное число сравнений: ' + $step.detail)
                    if ($sameDocument) { Check ([string]$step.detail -match '900 мс, обычно 100 мс') 'замедление того же документа не показано' }
                }
                if ($r.RunDir) {
                    $actual = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'selfcheck-after.metrics.txt'), $utf8)
                    Check ($actual.Contains("900`t" + $nowKey)) 'в файле замеров потерян УИД образца'
                }
                $saved = @([System.IO.File]::ReadAllLines((Join-Path $statsDir 'metrics.csv'), $utf8) | Where-Object { $_ -match [regex]::Escape("`t$nowKey`t") })
                Check ($saved.Count -eq (1 + 3 * [int]$sameDocument)) 'история другого документа приписана текущему'
            }
        }
    },
    @{
        Name = 'nightly-asis-and-menu'
        Text = 'ночной прогон: run.ps1 «как есть» без вопросов, итог в nightly\last.json, утром он в меню гейта'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ NightlyDeniedFrom = 0; NightlyDeniedTo = 0 }
            $r = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check (-not $r.TimedOut) 'ночной прогон не уложился'
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r.Stderr)) ("stderr: " + ([string]$r.Stderr).Trim())
            $lastFile = Join-Path $sb 'nightly\last.json'
            if (Test-Path -LiteralPath $lastFile) {
                $last = [System.IO.File]::ReadAllText($lastFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($last.mode -eq 'Текущее состояние базы') 'не указан фактический режим ночной проверки'
                Check ($last.verdict -eq 'GREEN') ("вердикт ночного прогона {0}, ждали GREEN" -f $last.verdict)
                Check ($last.runId -match '^\d{8}-\d{6}$' -and (Test-Path -LiteralPath (Join-Path $sb ('runs\' + $last.runId + '\verdict.json')))) ("нет прогона {0}" -f $last.runId)
                Check (Test-Path -LiteralPath ([string]$last.log)) 'нет файла вывода ночного прогона'
            }
            else { Check $false 'нет nightly\last.json' }
            $menu = Invoke-Script -Sandbox $sb -Answers @(@{ Kind = 'one'; Header = '^Гейт расширений'; Item = '^Выход$' })
            Check ($menu.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($menu.Unexpected -join ' | '))
            Check (@($menu.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('ночной прогон') -and $_.Contains('ЗЕЛЁНЫЙ') }).Count -gt 0) 'в меню гейта нет итога ночного прогона'
        }
    },
    @{
        Name = 'review-nightly-runtime-denied'
        Text = 'ночной запуск в запрещённые часы пишет NONE и не обращается к 1С, даже если задание стартовало с опозданием'
        Run = {
            param($Name)
            $hour = (Get-Date).Hour
            $sb = New-Sandbox $Name -Config @{ NightlyDeniedFrom = (($hour + 23) % 24); NightlyDeniedTo = (($hour + 2) % 24) }
            $r = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r.ExitCode -eq 0 -and -not $r.TimedOut) 'планировщик должен получить успешный пропуск'
            $last = Get-Content -LiteralPath (Join-Path $sb 'nightly/last.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Check ($last.verdict -ceq 'NONE' -and -not $last.runId -and $last.note -match 'запретные часы') 'нет объяснения пропуска'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'runs'))) 'в запрещённые часы создан прогон'
        }
    },
    @{
        Name = 'nightly-install-denied-window'
        Text = 'ночной прогон: время из окна 22:00-02:00 не принимается, задание не создаётся'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $r = Invoke-Script -Sandbox $sb -Script 'nightly.ps1' -Arguments '-Install -At 23:15'
            Check ($r.ExitCode -eq 1) ("код возврата {0}, ждали 1" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'часы 22:00-02:00' }).Count -gt 0) 'нет объяснения про часы 22:00-02:00'
        }
    },
    @{
        Name = 'nightly-install-denied-custom'
        Text = 'ночной прогон: запретные часы из настроек (NightlyDeniedFrom/To), 03:00 при запрете 02-05 не принимается'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ NightlyDeniedFrom = 2; NightlyDeniedTo = 5 }
            $r = Invoke-Script -Sandbox $sb -Script 'nightly.ps1' -Arguments '-Install -At 03:00'
            Check ($r.ExitCode -eq 1) ("код возврата {0}, ждали 1" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'часы 02:00-05:00' }).Count -gt 0) 'нет объяснения про часы 02:00-05:00'
        }
    },
    @{
        Name = 'nightly-skip-when-active-run'
        Text = 'ночной прогон отменяется на эту ночь, если локально уже идёт ручной прогон или активная операция (active-run.pid / deploy\operations), но не блокируется мёртвым маркером или update-gate и передаёт -FullCheckConfig'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ NightlyDeniedFrom = 0; NightlyDeniedTo = 0 }
            $startedFlag = Join-Path $sb 'fake-started.txt'
            $stub = @'
param([string]$OnNotGreen = '', [string]$OnSessions = '', [switch]$FullUnitTests, [switch]$FullCheckConfig, [string]$ParentOperationId = '')
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'fake-started.txt'), ('FullUnitTests={0};FullCheckConfig={1}' -f $FullUnitTests, $FullCheckConfig))
exit 0
'@
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $stub, $utf8Bom)
            $selfStart = (Get-Process -Id $PID).StartTime.ToString('o')

            # 1) Живой локальный маркер active-run.<PID>.pid -> ночной отменён на эту ночь.
            $runsDir = Join-Path $sb 'runs'
            New-Item -ItemType Directory -Path $runsDir -Force | Out-Null
            $markerPath = Join-Path $runsDir ('active-run.{0}.pid' -f $PID)
            [System.IO.File]::WriteAllText($markerPath, ('run|20261211-050000|{0}|{1}' -f $PID, $selfStart), $utf8Bom)
            $r1 = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r1.ExitCode -eq 0 -and -not $r1.TimedOut) ("код возврата {0}, ждали 0" -f $r1.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r1.Stderr)) ("stderr: " + ([string]$r1.Stderr).Trim())
            Check (-not (Test-Path -LiteralPath $startedFlag)) 'при активном локальном маркере запустился run.ps1'
            $last1 = Get-Content -LiteralPath (Join-Path $sb 'nightly\last.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Check ($last1.verdict -ceq 'NONE' -and -not $last1.runId -and $last1.mode -match 'Отменён' -and $last1.note -match '20261211-050000') ("неверный last.json при локальном маркере: " + ($last1 | ConvertTo-Json -Compress))

            # 2) Живая локальная операция GitImport в deploy\active-run.<PID>.pid (без PublishOperations) -> ночной отменён.
            Remove-Item -LiteralPath $markerPath -Force
            $deployDir = Join-Path $sb 'deploy'
            New-Item -ItemType Directory -Path $deployDir -Force | Out-Null
            $deployMarkerPath = Join-Path $deployDir ('active-run.{0}.pid' -f $PID)
            [System.IO.File]::WriteAllText($deployMarkerPath, ('GitImport|20261211-050400|{0}|{1}' -f $PID, $selfStart), $utf8Bom)
            $r2a = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r2a.ExitCode -eq 0 -and -not $r2a.TimedOut) ("код возврата {0}, ждали 0" -f $r2a.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r2a.Stderr)) ("stderr: " + ([string]$r2a.Stderr).Trim())
            Check (-not (Test-Path -LiteralPath $startedFlag)) 'при локальном маркере deploy\active-run.pid запустился run.ps1'
            $last2a = Get-Content -LiteralPath (Join-Path $sb 'nightly\last.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Check ($last2a.verdict -ceq 'NONE' -and -not $last2a.runId -and $last2a.note -match 'GitImport') ("неверный last.json при deploy-маркере: " + ($last2a | ConvertTo-Json -Compress))

            # 2б) Живая локальная операция GitImport в deploy\operations без finish -> ночной отменён.
            Remove-Item -LiteralPath $deployMarkerPath -Force
            $opDir = Join-Path $sb 'deploy\operations\20261211-050500-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
            New-Item -ItemType Directory -Path $opDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $opDir '00000-start.json'), '{"operation":"GitImport","event":"start"}', (New-Object System.Text.UTF8Encoding($false)))
            [System.IO.File]::WriteAllText((Join-Path $opDir 'pid.txt'), ('{0}|{1}' -f $PID, $selfStart), (New-Object System.Text.UTF8Encoding($false)))
            $r2 = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r2.ExitCode -eq 0 -and -not $r2.TimedOut) ("код возврата {0}, ждали 0" -f $r2.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r2.Stderr)) ("stderr: " + ([string]$r2.Stderr).Trim())
            Check (-not (Test-Path -LiteralPath $startedFlag)) 'при активной локальной операции GitImport запустился run.ps1'
            $last2 = Get-Content -LiteralPath (Join-Path $sb 'nightly\last.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Check ($last2.verdict -ceq 'NONE' -and -not $last2.runId -and $last2.note -match 'GitImport') ("неверный last.json при GitImport: " + ($last2 | ConvertTo-Json -Compress))

            # 3) Мёртвый маркер и неблокирующая операция update-gate не мешают ночному прогону; передаётся -FullCheckConfig.
            Remove-Item -LiteralPath $opDir -Recurse -Force
            [System.IO.File]::WriteAllText((Join-Path $runsDir 'active-run.999999.pid'), 'run|20261210-010000|999999|2000-01-01T00:00:00.0000000+03:00', $utf8Bom)
            $updDir = Join-Path $sb 'deploy\operations\20261211-050600-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
            New-Item -ItemType Directory -Path $updDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $updDir '00000-start.json'), '{"operation":"update-gate","event":"start"}', (New-Object System.Text.UTF8Encoding($false)))
            [System.IO.File]::WriteAllText((Join-Path $updDir 'pid.txt'), ('{0}|{1}' -f $PID, $selfStart), (New-Object System.Text.UTF8Encoding($false)))
            $r3 = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r3.ExitCode -eq 0 -and -not $r3.TimedOut) ("код возврата {0}, ждали 0" -f $r3.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r3.Stderr)) ("stderr: " + ([string]$r3.Stderr).Trim())
            Check (Test-Path -LiteralPath $startedFlag) 'мёртвый маркер или update-gate заблокировали ночной прогон'
            if (Test-Path -LiteralPath $startedFlag) {
                $argsText = [System.IO.File]::ReadAllText($startedFlag, $utf8)
                Check ($argsText -match 'FullUnitTests=True' -and $argsText -match 'FullCheckConfig=True') ("nightly.ps1 не передал флаги полного прогона: " + $argsText)
            }
        }
    },
    @{
        Name = 'nightly-skip-when-remote-active-run'
        Text = 'ночной прогон отменяется на эту ночь при свежей активной операции в ветке gate-runs (запуск с другого ПК), а устаревшую запись игнорирует'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                PublishOperations = $true
                RunFilesRepo      = 'owner/private'
                RunFilesBranch    = 'gate-runs'
                NightlyDeniedFrom = 0
                NightlyDeniedTo   = 0
            }
            $startedFlag = Join-Path $sb 'fake-started.txt'
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), "[IO.File]::WriteAllText((Join-Path `$PSScriptRoot 'fake-started.txt'), 'ok'); exit 0", $utf8Bom)
            $fakeGhDir = Join-Path $sb 'fake-github'
            New-Item -ItemType Directory -Path $fakeGhDir -Force | Out-Null
            $todayUtc = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-dd')
            $opId = '20261211-054132-abcdef0123456789abcdef0123456789'
            $freshHb = [DateTimeOffset]::UtcNow.AddMinutes(-2).ToString('o')
            $freshStatus = ('{"operation":"run","status":"running","run":"20261211-054133","title":"Самопроверка после загрузки","heartbeatAt":"' + $freshHb + '"}')
            $env:CI_FAKE_GITHUB = $fakeGhDir
            try {
                $gh = New-GhContext -Repo 'owner/private' -Token ''
                $seedChanges = New-Object System.Collections.Generic.List[object]
                $seedChanges.Add([pscustomobject]@{ Path = ('operations/by-date/{0}/{1}.json' -f $todayUtc, $opId); Bytes = $utf8.GetBytes(('{"operationId":"' + $opId + '"}')) })
                $seedChanges.Add([pscustomobject]@{ Path = ('operations/{0}/status.json' -f $opId); Bytes = $utf8.GetBytes($freshStatus) })
                # Добавляем 12 более новых неблокирующих операций update-gate поверх активного прогона: поиск не должен их отсечь.
                for ($n = 1; $n -le 12; $n++) {
                    $newerId = ('20261211-0550{0:D2}-{1}' -f $n, ('1' * 32))
                    $seedChanges.Add([pscustomobject]@{ Path = ('operations/by-date/{0}/{1}.json' -f $todayUtc, $newerId); Bytes = $utf8.GetBytes(('{"operationId":"' + $newerId + '"}')) })
                    $seedChanges.Add([pscustomobject]@{ Path = ('operations/{0}/status.json' -f $newerId); Bytes = $utf8.GetBytes(('{"operation":"update-gate","status":"completed","heartbeatAt":"' + $freshHb + '"}')) })
                }
                $c1 = New-GhCommit -Gh $gh -Parent '' -Changes $seedChanges.ToArray() -Message 'active remote run'
                Set-GhBranch -Gh $gh -Branch 'gate-runs' -Sha $c1 -Create
            } finally { Remove-Item -Path 'env:CI_FAKE_GITHUB' -ErrorAction SilentlyContinue }

            $r1 = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r1.ExitCode -eq 0 -and -not $r1.TimedOut) ("код возврата {0}, ждали 0" -f $r1.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r1.Stderr)) ("stderr: " + ([string]$r1.Stderr).Trim())
            Check (-not (Test-Path -LiteralPath $startedFlag)) 'при свежей активной операции в gate-runs запустился run.ps1'
            $last1 = Get-Content -LiteralPath (Join-Path $sb 'nightly\last.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Check ($last1.verdict -ceq 'NONE' -and -not $last1.runId -and $last1.note -match '20261211-054133' -and $last1.note -match 'run') ("неверный last.json при удалённом прогоне: " + ($last1 | ConvertTo-Json -Compress))

            # Устаревший heartbeat (-45 мин) не блокирует ночной прогон.
            $staleHb = [DateTimeOffset]::UtcNow.AddMinutes(-45).ToString('o')
            $staleStatus = ('{"operation":"run","status":"running","run":"20261211-054133","title":"Самопроверка после загрузки","heartbeatAt":"' + $staleHb + '"}')
            $env:CI_FAKE_GITHUB = $fakeGhDir
            try {
                $gh = New-GhContext -Repo 'owner/private' -Token ''
                $head = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
                $c2 = New-GhCommit -Gh $gh -Parent $head -Changes @(
                    [pscustomobject]@{ Path = ('operations/{0}/status.json' -f $opId); Bytes = $utf8.GetBytes($staleStatus) }
                ) -Message 'stale remote run'
                Set-GhBranch -Gh $gh -Branch 'gate-runs' -Sha $c2
            } finally { Remove-Item -Path 'env:CI_FAKE_GITHUB' -ErrorAction SilentlyContinue }

            $r2 = Invoke-Script -Sandbox $sb -Script 'nightly.ps1'
            Check ($r2.ExitCode -eq 0 -and -not $r2.TimedOut) ("код возврата {0}, ждали 0" -f $r2.ExitCode)
            Check ([string]::IsNullOrWhiteSpace($r2.Stderr)) ("stderr: " + ([string]$r2.Stderr).Trim())
            Check (Test-Path -LiteralPath $startedFlag) 'устаревшая запись в gate-runs заблокировала ночной прогон'
        }
    },
    @{
        Name = 'deploy-all-menu-processings'
        Text = 'первый пункт упоминает выбранные обработки, только когда после него доступен их выбор'
        Run = {
            param($Name)
            $old = New-PrintProcessing '1' $printOld
            $new = New-PrintProcessing '2' $printNew
            $label = 'Обновить все расширения из erp_temp_test в erp_base (Адаптация)'
            foreach ($case in @(
                @{ Name = 'same'; Temp = $old; Expected = $label }
                @{ Name = 'changed'; Temp = $new; Expected = "$label и выбранные обработки" }
            )) {
                $sb = New-Sandbox ($Name + '-' + $case.Name) -Config $deployConfig
                $com = New-ComState -TempProcessings @($case.Temp) -ProdProcessings @($old)
                $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                    @{ Kind = 'one'; Header = 'Обновление erp_base'; Cancel = $true })
                Check-DeployCommon $r
                $menu = @($r.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json } | Where-Object { $_.kind -eq 'one' -and $_.header -eq 'Обновление erp_base' })
                Check ($menu.Count -eq 1 -and $menu[0].items[0] -eq $case.Expected) ("ожидался первый пункт «{0}»" -f $case.Expected)
            }
        }
    },
    @{
        Name = 'deploy-all-green'
        Text = 'обновление рабочей «все»: изменённое расширение и обработка, блокировки поставлены и сняты, отчёт с разницей по обработке'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $cfgRaw = [System.IO.File]::ReadAllText((Join-Path $sb 'config.psd1'), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $sb 'config.psd1'), ([regex]::Replace($cfgRaw, '\}\s*$', "`r`n    DeployReportProcessingDiff = 'designer'`r`n}`r`n")), $utf8Bom)
            $com = New-ComState -TempProcessings @((New-PrintProcessing '2' $printNew)) -ProdProcessings @((New-PrintProcessing '1' $printOld))
            $fake = @{ regepf = @(@{ status = 'done'; old = 'прежняя печать'; objversion = '2'; oldversion = '1' }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check-DeployPipelineView $r @{ 'compare-extensions'='done'; 'compare-processings'='done'; 'load-*'='done'; 'apply-*'='done'; 'processing-*'='done'; 'canary-admin'='done'; 'release-record'='done' } -Absent @('recovery','seal-prepared')
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $record = Get-DeployRecord $sb
            Check ($null -ne $record) 'нет deploy.json'
            if ($null -ne $record) {
                Check ($record.outcome -eq 'updated') ("итог {0}, ждали updated" -f $record.outcome)
                Check ((@($record.extensions | ForEach-Object { $_.name }) -join ',') -eq 'Адаптация') ("обновлены расширения: {0}" -f (@($record.extensions | ForEach-Object { $_.name }) -join ','))
                $proc = @($record.processings)
                Check ($proc.Count -eq 1 -and $proc[0].name -eq 'Печать') 'в deploy.json нет обработки Печать'
                if ($proc.Count -eq 1) {
                    Check ($proc[0].backup -and (Test-Path -LiteralPath (Join-Path $record.Dir $proc[0].backup))) ("нет резервной копии обработки: {0}" -f $proc[0].backup)
                    Check ($proc[0].oldVersion -eq '1' -and $proc[0].newVersion -eq '2') ("версии обработки {0} -> {1}" -f $proc[0].oldVersion, $proc[0].newVersion)
                }
                $article = Join-Path $record.Dir 'article.html'
                if (Test-Path -LiteralPath $article) { Check ([System.IO.File]::ReadAllText($article, $utf8).Contains('+ НоваяПроцедура')) 'в отчёте нет новой процедуры обработки' }
                else { Check $false 'нет article.html' }
            }
            Check ((Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'Адаптация не загружена в рабочую ровно один раз'
            Check ((Get-Calls $r @('/LoadCfg', 'Доработки')).Count -eq 0) 'загружено неизменённое расширение Доработки'
            Check ((Get-Calls $r @('ENTERPRISE', 'regepf', 'name=Печать.epf')).Count -eq 1) 'обработка не записана в рабочую'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base scheduledJobsDenied=1' }).Count -gt 0) 'блокировку регламентных заданий не ставили'
            Check-OperationDispatch $sb 'deploy' 'updated' @('Адаптация', 'Печать', 'провер', 'блокиров')
        }
    },
    @{
        Name = 'emergency-stop-before-start'
        Text = 'уже переданный q не даёт начать новый шаг с тем же каналом'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $channel = [IO.Directory]::CreateDirectory((Join-Path $sb 'chan'))
            [IO.File]::WriteAllText((Join-Path $channel.FullName 'stop'), 'stop')
            $file = Add-InboxFile $sb $cfeName
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file)
            Check ($r.ExitCode -ne 0 -and ($r.Output -join ' ') -match 'остановлено из интерфейса') 'скрипт не учёл ранее полученный q'
            Check ($r.Calls.Count -eq 0 -and -not $r.Verdict) 'после q начался следующий шаг'
            Check ([IO.File]::Exists((Join-Path $channel.FullName 'stop'))) 'вложенный скрипт поглотил остановку'
        }
    },
    @{
        Name = 'emergency-stop-selfcheck'
        Text = 'q при двух активных исполнителях завершает обоих и не загружает комплект'
        Run = {
            param($Name)
            $config = $laneConfig.Clone()
            $config['RunReportRepo'] = 'owner/reports'
            $sb = New-Sandbox $Name -Config $config
            $file = Add-InboxFile $sb $cfeName
            $fake = @{ selfcheck = @(@{ tasks = $laneTasks; sleep = 4 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake -StopAtProgress 'исп[.] 1:.*исп[.] 2:'
            Check ($r.StopWatch -and $r.StopWatch.Elapsed.TotalSeconds -lt 10) 'остановка не прервала двух исполнителей'
            Check ($r.ExitCode -ne 0 -and ($r.Output -join ' ') -match 'остановлено из интерфейса') 'прогон не отметил остановку'
            Check (@(Get-Process -Name '1cv8c' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq (Join-Path $sb 'bin\1cv8c.exe') }).Count -eq 0) 'остался исполнитель самопроверки'
            Check ([IO.File]::Exists((Join-Path $r.RunDir 'end.pending'))) 'нет итога для досылки в GitHub'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0 -and -not $r.Verdict) 'после q началась загрузка или сформирован вердикт'
        }
    },
    @{
        Name = 'emergency-stop-com'
        Text = 'q при зависшем чтении расширений через COM завершает процесс и не переходит к чтению обработок'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $com = New-ComState
            $com['extensionsReadDelayMs'] = 30000
            $snapshot = Join-Path $sb 'snapshot.json'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-SnapshotTemp "{0}"' -f $snapshot) -Com $com `
                -StopAtProgress 'Прочитать расширения' -StopAfterFile 'fake/com.json.reading'
            Check ($r.StopWatch -and $r.StopWatch.Elapsed.TotalSeconds -lt 10) 'отмена ждала ответа зависшего COM'
            Check ($r.ExitCode -ne 0 -and ($r.Output -join ' ') -match 'остановлено из интерфейса') 'нет итога остановки'
            $readerId = [int][IO.File]::ReadAllText((Join-Path $sb 'fake/com.json.reading'))
            Check ($null -eq (Get-Process -Id $readerId -ErrorAction SilentlyContinue)) 'соединение COM осталось после остановки'
            Check (-not [IO.File]::Exists($snapshot)) 'после остановки записан снимок'
        }
    },
    @{
        Name = 'emergency-stop-deploy'
        Text = 'q во время записи завершает Конфигуратор и останавливает выпуск со снятием своих блокировок'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Тест'; host = 'fixture' })
            $com.bases.erp_temp_test.scheduledJobsDenied = $true
            $fake = @{ designer = @(@{ match = @('/LoadCfg'); sleep = 30 }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Fake $fake -StopAtProgress 'Загрузить Адаптация' -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = 'Поставить блокировку' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '30' })
            Check ($r.StopWatch -and $r.StopWatch.Elapsed.TotalSeconds -lt 10) 'остановка ждала окончания записи'
            Check ($r.ExitCode -ne 0 -and ($r.Output -join ' ') -match 'остановлено из интерфейса') 'нет итога остановки'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'прерванная запись успела завершиться'
            Check ((Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'начался следующий шаг'
            Check (@(Get-Process -Name '1cv8' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq (Join-Path $sb 'bin\1cv8.exe') }).Count -eq 0) 'Конфигуратор пережил остановку'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' }).Count -gt 0) 'сценарий не поставил блокировку'
            Check (-not $r.ComState.bases.erp_base.sessionsDenied -and -not $r.ComState.bases.erp_base.scheduledJobsDenied) 'остались блокировки выпуска'
            Check $r.ComState.bases.erp_temp_test.scheduledJobsDenied 'снята чужая блокировка'
            $result = @(Get-ChildItem (Join-Path $sb 'runs/operations') -Filter 'result.json' -Recurse)
            Check ($result.Count -eq 1 -and ((Get-Content $result[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json).outcome -eq 'cancelled')) 'нет сохранённого итога отмены выпуска'
        }
    },
    @{
        Name = 'deploy-downtime-foreign'
        Text = 'Вход уже закрыт до выпуска: даже при обновлении расширения чужая блокировка остаётся, собственный простой равен нулю.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState
            $com.bases.erp_base.sessionsDenied = $true
            $com.bases.erp_base.permissionCode = '0'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind='one'; Header='Обновление erp_base'; Item='^Обновить все' }, $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0 -and $r.ComState.bases.erp_base.sessionsDenied) 'подтверждённая ранее блокировка не сохранена'
            Check-DeployDowntime $r (Get-DeployRecord $sb)
        }
    },
    @{
        Name = 'deploy-sessions-lock'
        Text = 'обновление выбранных: в рабочей сеанс - запрос длительности, блокировка начала сеансов с плановой длительностью, сеанс завершён, в конце блокировки сняты'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' }, @{ id = 6; base = 'erp_temp_test'; app = '1CV8C'; user = 'Тест'; host = 'pc2' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = 'Поставить блокировку' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '0' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '20' })
            Check-DeployCommon $r
            Check-DeployDowntime $r (Get-DeployRecord $sb) -Own
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 5$' }).Count -eq 1) 'сеанс рабочей не завершён'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 6$' }).Count -eq 0) 'завершён сеанс тестовой базы'
            $lock = @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' })
            Check ($lock.Count -gt 0) 'блокировку начала сеансов не ставили'
            if ($lock.Count -gt 0) {
                Check ($lock[0] -match 'message=.*20 мин') ("в блокировке отсутствует введённая длительность: {0}" -f $lock[0])
                $toSec = [int]([regex]::Match($lock[0], 'deniedToSec=(-?\d+)').Groups[1].Value)
                Check ($toSec -ge 7000 -and $toSec -le 7400) ("страховочный срок блокировки {0} с, ждали ~7200 с" -f $toSec)
            }
            Check ((Get-Calls $r @('/UpdateDBCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'конфигурация БД рабочей не обновлена'
        }
    },
    @{
        Name = 'deploy-sessions-lock-duration-cancel'
        Text = 'отмена при вводе длительности в варианте «без предупреждения» оставляет сеансы и рабочую базу нетронутыми'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = 'Поставить блокировку' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Cancel = $true })
            Check ($r.ExitCode -eq 1 -and $r.Unexpected.Count -eq 0) 'выпуск не остановился при отмене ввода минут'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1|TerminateSession 5$' }).Count -eq 0) 'после отмены поставили блокировку или завершили сеанс'
            Check ((Get-Calls $r @('/LoadCfg', 'fake\erp_base')).Count -eq 0) 'после отмены началась загрузка'
        }
    },
    @{
        Name = 'deploy-sessions-warn'
        Text = 'обновление: в рабочей сеанс, «предупредить» - блокировка сеансов с будущего времени и сообщением, выгрузки до закрытия, потом сеанс завершён и загрузка'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['DeployWarnMinutes'] = 0.1
            $config['SessionLockHours'] = 3
            $sb = New-Sandbox $Name -Config $config
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' }, @{ id = 6; base = 'erp_temp_test'; app = '1CV8C'; user = 'Тест'; host = 'pc2' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Предупредить пользователей' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '0' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '15' },
                @{ Kind = 'one'; Header = 'Пользователи erp_base предупреждены'; Wait = $true })
            Check-DeployCommon $r
            Check-DeployDowntime $r (Get-DeployRecord $sb) -Own
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $lock = @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' } | Select-Object -First 1)
            Check ($lock.Count -eq 1) 'блокировку начала сеансов не ставили'
            if ($lock.Count -eq 1) {
                $fromSec = [int]([regex]::Match($lock[0], 'deniedFromSec=(-?\d+)').Groups[1].Value)
                Check ($fromSec -gt 0) ("блокировка начала сеансов не с будущего времени: начало через {0} с" -f $fromSec)
                Check ($lock[0] -match 'message=.*15 мин') 'в предупреждении отсутствует введённая длительность'
                Check ($lock[0] -match 'message=.*Сохраните работу') ("в блокировке нет предупреждения пользователям: {0}" -f $lock[0])
            }
            $period = [regex]::Match(($r.Output -join "`n"), 'поставил блокировку начала сеансов с (\d{2}:\d{2}) до (\d{2}:\d{2})')
            Check $period.Success 'в журнале нет начала и конца блокировки'
            if ($period.Success) {
                $startTime = [timespan]::Parse($period.Groups[1].Value)
                $endTime = [timespan]::Parse($period.Groups[2].Value)
                Check ((($endTime - $startTime).TotalMinutes + 1440) % 1440 -eq 180) 'оценка 15 минут изменила технический срок блокировки'
            }
            Check (@($r.Questions | Where-Object { $_ -match 'Пользователи erp_base предупреждены' }).Count -eq 1) 'не было ожидания закрытия базы'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 5$' }).Count -eq 1) 'сеанс рабочей не завершён после предупреждения'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 6$' }).Count -eq 0) 'завершён сеанс тестовой базы'
            Check ((Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'Адаптация не загружена в рабочую'
            Check ((Get-Calls $r @('/UpdateDBCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'конфигурация БД рабочей не обновлена'
            # Выгрузки и резервная копия - до завершения сеанса (пока пользователи сохраняются), загрузка - после.
            $text = @($r.Output) -join "`n"
            $backupAt = $text.IndexOf('[OK]   Резервная копия Адаптация')
            $closedAt = $text.IndexOf('Закрытие рабочей базы:')
            $loadAt = $text.IndexOf('[OK]   Загрузить Адаптация в erp_base')
            Check ($backupAt -ge 0 -and $closedAt -gt $backupAt) 'резервная копия не до закрытия базы'
            Check ($closedAt -ge 0 -and $loadAt -gt $closedAt) 'загрузка в рабочую не после закрытия базы'
            if ($null -ne $r.ComState) { Check (-not [bool]$r.ComState.bases.erp_base.sessionsDenied) 'блокировка начала сеансов осталась' }
        }
    },
    @{
        Name = 'deploy-sessions-warn-cancel'
        Text = 'обновление: отмена во время предупреждения пользователей - в рабочую ничего не загружено, блокировки сняты'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['DeployWarnMinutes'] = 5
            $sb = New-Sandbox $Name -Config $config
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Предупредить пользователей' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '120' },
                @{ Kind = 'one'; Header = 'Пользователи erp_base предупреждены'; Item = '^Отмена' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.ExitCode -eq 1) ("код возврата {0}, ждали 1" -f $r.ExitCode)
            Check ((Get-Calls $r @('/LoadCfg', 'fake\erp_base')).Count -eq 0) 'после отмены что-то загружено в рабочую'
            Check ((Get-Calls $r @('/UpdateDBCfg', 'fake\erp_base')).Count -eq 0) 'после отмены обновляли конфигурацию БД рабочей'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 5$' }).Count -eq 0) 'после отмены завершён сеанс пользователя'
            if ($null -ne $r.ComState) {
                Check (-not [bool]$r.ComState.bases.erp_base.sessionsDenied) 'после отмены осталась блокировка начала сеансов'
                Check (-not [bool]$r.ComState.bases.erp_base.scheduledJobsDenied) 'после отмены осталась блокировка регламентных заданий'
            }
        }
    },
    @{
        Name = 'deploy-sessions-warn-duration-cancel'
        Text = 'отмена при вводе длительности оставляет сеансы пользователей открытыми'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = '^Предупредить пользователей' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Cancel = $true })
            Check ($r.ExitCode -eq 1 -and $r.Unexpected.Count -eq 0) 'выпуск не остановился при отмене'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1|TerminateSession 5$' }).Count -eq 0) 'пользователей предупредили или отключили после отмены'
            Check ((Get-Calls $r @('/LoadCfg', 'fake\erp_base')).Count -eq 0) 'после отмены началась загрузка'
        }
    },
    @{
        Name = 'deploy-temp-designer-closed'
        Text = 'обновление: открыт конфигуратор temp - вопрос до начала, ответ «закрыть» завершает только его сеанс, обновление идёт'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -Sessions @(@{ id = 7; base = 'erp_temp_test'; app = 'Designer'; user = 'Разработчик'; host = 'pc3' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'Открыт конфигуратор erp_temp_test'; Item = '^Закрыть отсюда' })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 7$' }).Count -eq 1) 'конфигуратор temp не закрыт'
            Check ((Get-Calls $r @('/UpdateDBCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'конфигурация БД рабочей не обновлена'
            # Кавычки ключа /UC"0" подставная 1С получает уже разобранными: /UC0.
            Check ((Get-Calls $r @('/UC0')).Count -gt 0) 'конфигуратор запускался без кода разрешения 0 (UnlockCode по умолчанию)'
        }
    },
    @{
        Name = 'deploy-red-gate-cancel'
        Text = 'гейт красный, на переспрос «нет»: в рабочую ничего не грузится, блокировки не ставятся'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $runDir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            $verdict = @{ verdict = 'RED'; kit = 'inbox\тест'; kitDecision = 'kept'; steps = @(@{ name = 'Самопроверка после загрузки'; status = 'FAIL'; detail = 'новые ошибки: 1' }) }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 5), $utf8)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'confirm'; Header = 'красный'; Yes = $false })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'после «нет» что-то загружено'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase' }).Count -eq 0) 'после «нет» трогали свойства рабочей'
            Check-OperationDispatch $sb 'deploy' 'cancelled' @('выход')
        }
    },
    @{
        Name = 'deploy-red-gate-reason'
        Text = 'гейт красный, выпуск с причиной: причина в deploy.json и отчёте, released.txt в прогоне, эталон не принят, прогон остаётся RED'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $runDir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            $verdict = @{ verdict = 'RED'; kit = 'inbox\тест'; kitDecision = 'kept'; steps = @(@{ name = 'Модульные тесты'; status = 'FAIL'; detail = 'новых падений 2' }) }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 5), $utf8)
            [System.IO.File]::WriteAllLines((Join-Path $runDir 'unittests.txt'), [string[]]@("FAIL`tМодуль.Тест`tТаблица не найдена"), $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'confirm'; Header = 'красный'; Yes = $true },
                @{ Kind = 'text'; Header = 'Причина выпуска'; Text = '' },
                @{ Kind = 'text'; Header = 'Причина выпуска'; Text = 'тест упал в подготовке данных' },
                $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $record = Get-DeployRecord $sb
            Check ($null -ne $record) 'нет deploy.json'
            if ($null -ne $record) {
                Check ($record.outcome -eq 'updated') ("итог {0}, ждали updated" -f $record.outcome)
                Check ([bool]$record.riskAccepted) 'riskAccepted не записан'
                Check ([string]$record.riskReason -eq 'тест упал в подготовке данных') ("причина в deploy.json: «{0}»" -f $record.riskReason)
                $article = Join-Path $record.Dir 'article.html'
                if (Test-Path -LiteralPath $article) { Check ([System.IO.File]::ReadAllText($article, $utf8).Contains('Причина выпуска: тест упал в подготовке данных')) 'в отчёте нет причины выпуска' }
            }
            $released = Join-Path $runDir 'released.txt'
            Check (Test-Path -LiteralPath $released) 'в прогоне нет released.txt'
            if (Test-Path -LiteralPath $released) {
                $text = [System.IO.File]::ReadAllText($released, $utf8)
                Check ($text -match 'riskAccepted=1' -and $text -match 'reason=тест упал в подготовке данных') ("released.txt: {0}" -f $text.Trim())
            }
            Check (-not (Test-Path -LiteralPath (Join-Path $runDir 'accepted.txt'))) 'красный прогон принят в эталон после выпуска'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'baseline'))) 'после выпуска с красным гейтом появился эталон'
            $after = [System.IO.File]::ReadAllText((Join-Path $runDir 'verdict.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($after.verdict -eq 'RED') ("вердикт прогона после выпуска: {0}" -f $after.verdict)
            Check (@($r.Output | Where-Object { $_ -match 'Эталон не тронут' }).Count -gt 0) 'нет строки «эталон не тронут»'
            $runReport = Join-Path $runDir 'report.txt'
            Check ((Test-Path -LiteralPath $runReport) -and [System.IO.File]::ReadAllText($runReport, $utf8).Contains('с отклонением, причина: тест упал в подготовке данных')) 'в report.txt прогона нет строки выпуска с причиной'
        }
    },
    @{
        Name = 'deploy-red-gate-no-reason'
        Text = 'гейт красный, выпуск подтверждён, но причины нет (Esc): в рабочую ничего не грузится'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $runDir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            $verdict = @{ verdict = 'RED'; kit = 'inbox\тест'; kitDecision = 'kept'; steps = @() }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 5), $utf8)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'confirm'; Header = 'красный'; Yes = $true },
                @{ Kind = 'text'; Header = 'Причина выпуска'; Cancel = $true })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'без причины что-то загружено'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase' }).Count -eq 0) 'без причины трогали свойства рабочей'
            Check (-not (Test-Path -LiteralPath (Join-Path $runDir 'released.txt'))) 'без выпуска появился released.txt'
        }
    },
    @{
        Name = 'deploy-yellow-ask-accept'
        Text = '«Обновить все» с жёлтым прогоном: после обновления вопрос про эталон, «не принимать» - эталон не тронут, released.txt без риска'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $runDir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            $verdict = @{ verdict = 'YELLOW'; kit = 'inbox\тест'; kitDecision = 'kept'; steps = @(@{ name = 'Самопроверка после загрузки'; status = 'WARN'; detail = 'новое: 1' }) }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 5), $utf8)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployNameAnswer,
                @{ Kind = 'confirm'; Header = 'Принять новое прогона 20261117-090000'; Yes = $false })
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (-not (Test-Path -LiteralPath (Join-Path $runDir 'accepted.txt'))) 'жёлтый принят в эталон, хотя ответили «не принимать»'
            # Вопрос про эталон - после снятия блокировок рабочей, и Enter в нём - «не принимать».
            $text = @($r.Output) -join "`n"
            $locksAt = $text.IndexOf('Снял с erp_base')
            if ($locksAt -lt 0) { $locksAt = $text.IndexOf('Блокировок на erp_base нет') }
            $questionLine = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Принять новое прогона 20261117-090000') } | Select-Object -First 1)
            Check ($questionLine.Count -eq 1 -and $locksAt -ge 0 -and $text.IndexOf($questionLine[0]) -gt $locksAt) 'вопрос про эталон задан до снятия блокировок рабочей'
            if ($questionLine.Count -eq 1) { Check ($questionLine[0].Contains('"defaultNo":true')) 'в вопросе про эталон Enter не «не принимать»' }
            $released = Join-Path $runDir 'released.txt'
            Check (Test-Path -LiteralPath $released) 'в прогоне нет released.txt'
            if (Test-Path -LiteralPath $released) { Check ([System.IO.File]::ReadAllText($released, $utf8) -match 'riskAccepted=0') 'released.txt: выпуск жёлтого записан как риск' }
        }
    },
    @{
        Name = 'deploy-pipeline-decline'
        Text = 'ci.exe показывает разведку и полный план до ввода имени. Отмена оставляет запись и блокировки незапущенными.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $stats = Join-Path $sb 'stats'
            $null = [IO.Directory]::CreateDirectory($stats)
            $date = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd HH:mm:ss')
            [IO.File]::WriteAllLines((Join-Path $stats 'durations.csv'), [string[]]@(
                'time;source;base;run;kind;ext;title;plan;fact;status;size;hour;platform'
                "$date;deploy;erp_base;early;other;;Выгрузить обработки erp_temp_test;0;28;OK;0;0;"
                "$date;deploy;erp_base;early;other;;Выгрузить обработки erp_base;0;467;OK;0;0;"
            ), $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{Kind='one'; Header='Обновление erp_base'; Item='^Обновить все'},
                $deployRiskAnswer, @{Kind='text'; Header='Это рабочая база'; Cancel=$true})
            Check-DeployCommon $r -LocksExpected $false
            Check-DeployPipelineView $r @{ preflight='done'; 'load-*'='notrun'; sessions='notrun' }
            $frames = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('"deployPlan"') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
            $export = @($frames | Where-Object { @($_.nodes | Where-Object { $_.id -eq 'export-processings-prod' -and $_.status -eq 'active' }).Count } | Select-Object -First 1)
            Check ($export.Count -eq 1) 'нет отдельного этапа выгрузки справочника рабочей'
            if ($export.Count) {
                $nodes = @($export[0].nodes)
                $temp = $nodes | Where-Object id -eq 'export-processings-temp'
                $prod = $nodes | Where-Object id -eq 'export-processings-prod'
                $compare = $nodes | Where-Object id -eq 'compare-processings'
                Check ($temp.status -eq 'done' -and $temp.expectedSeconds -eq 28 -and $prod.expectedSeconds -eq 467) 'прежние замеры выгрузок не привязаны к своим базам'
                Check ($compare.status -eq 'pending' -and -not $compare.PSObject.Properties['expectedSeconds'] -and
                    @($nodes | Where-Object status -eq 'active').Count -eq 1) 'выгрузка рабочей включена также во время сравнения'
            }
            Check ($r.ExitCode -eq 0 -and (Get-Calls $r @('/LoadCfg')).Count -eq 0 -and
                @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase|TerminateSession' }).Count -eq 0) 'отказ в вопросе имени запустил запись или блокировки'
            $view = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState)
            Check-DeployCommon $view -LocksExpected $false
            Check (@($view.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('"deployPlan"') }).Count -eq 0) 'просмотр состояния показал план исполнения выпуска'
        }
    },
    @{
        Name = 'deploy-denied-hours'
        Text = 'обновление рабочей в запретные часы: остановка до записи, в тексте - окно из настроек'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $hourNow = (Get-Date).Hour
            $config['DeployDeniedFrom'] = $hourNow
            $config['DeployDeniedTo'] = ($hourNow + 2) % 24
            $sb = New-Sandbox $Name -Config $config
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer)
            Check ($r.ExitCode -ne 0) 'в запретные часы deploy не остановился'
            Check-DeployPipelineView $r @{ preflight='failed' } -Absent @('load-*','confirm-base') -DiscoveryOnly
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'в запретные часы что-то загружено'
            $window = 'с {0:00}:00 до {1:00}:00' -f (($hourNow + 2) % 24), $hourNow
            Check (@($r.Output | Where-Object { $_.Contains('обновляем только ' + $window) }).Count -gt 0) ("нет объяснения с окном {0}" -f $window)
        }
    },
    @{
        Name = 'deploy-snapshot-temp'
        Text = 'снимок temp для прогона (deploy -SnapshotTemp): хеш-суммы расширений и обработок в файл, рабочую не трогает'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $file = Join-Path $sb 'snap.json'
            $deleted = New-PrintProcessing '1' $printOld
            $deleted.objName = 'СтараяПечать'
            $deleted.deleted = $true
            $com = New-ComState -TempProcessings @((New-PrintProcessing '2' $printNew), $deleted)
            $com['singleQueryTextWrite'] = $true
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-SnapshotTemp "{0}"' -f $file) -Com $com
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            if (-not (Test-Path -LiteralPath $file)) { Check $false 'нет файла снимка'; return }
            $snap = [System.IO.File]::ReadAllText($file, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ([bool]$snap.ok) ("снимок не снялся: {0}" -f $snap.error)
            Check ([string]$snap.extensions.'Адаптация'.hash -eq 'h2') ("хеш Адаптация в снимке: {0}" -f $snap.extensions.'Адаптация'.hash)
            Check ($null -ne $snap.processings.'Печать' -and [string]$snap.processings.'Печать'.hash) 'в снимке нет обработки Печать'
            Check ($null -eq $snap.processings.PSObject.Properties['СтараяПечать']) 'в снимок попала карточка с пометкой удаления'
            Check (@($r.ComLog | Where-Object { $_ -match 'erp_base' }).Count -eq 0) 'снимок temp обращался к рабочей'
        }
    },
    @{
        Name = 'deploy-actions'
        Text = 'Проверенный на temp исполнитель работает под блокировкой без переустановки расширений; сбой второй транзакции сохраняет частичный итог, повтор пропускает завершённое.'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['ActionsRegister'] = 'ВыполненныеДействия'
            $config['HistoryRegister'] = 'ЖурналОбновлений'
            # ** Хлебников С.Ю. 20261124 Частичный выпуск возвращает ошибку также через обёртку журнала.
            $config['DeployActionTargets'] = @{
                '20261117-01-Первое' = @{Catalog='Профили';NameContains='Продажи'}
                '20261117-02-Второе' = @(
                    @{Catalog='Профили';NameEquals='Кладовщик';ParentName='2026';Unique=$true}
                    @{Catalog='Группы';LookupName='Склад';ExpectedRef='10000000-0000-0000-0000-000000000003'}
                )
            }
            $config['PublishOperations'] = $true
            $config['RunFilesRepo'] = 'owner/ext'
            # ** Хлебников С.Ю. 20261124 конец
            $sb = New-Sandbox $Name -Config $config
            $runDir = Join-Path $sb 'runs\20261117-090000'
            $actionDir = Join-Path $runDir 'actions'
            New-Item -ItemType Directory -Path $actionDir -Force | Out-Null
            $epf = Join-Path $actionDir 'ДействияПослеОбновления.epf'
            [IO.File]::WriteAllBytes($epf, [byte[]]@(65,66))
            $ids = @('20261117-01-Первое','20261117-02-Второе')
            $proof = @{ ids = $ids; sha256 = (Get-FileHash -LiteralPath $epf).Hash; commit = ''; branch = ''
                done = $config.ActionsRegister; history = $config.HistoryRegister }
            $checked = @{ ok = $true; extensions = @{ 'Адаптация' = @{ hash = 'h2' }; 'Доработки' = @{ hash = 'hd' } }; processings = @{} }
            $verdict = @{ baseKey = 'erp_temp_test'; verdict = 'GREEN'; kit = ''; steps = @(); kitDecision = ''; gateVersion = 'test'
                checkedState = $checked; requestedActionIds = $ids; verifiedActions = $proof; kitProcessings = @() }
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 6), $utf8)
            $answers = @(@{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Выполнить только проверенные действия' }, $deployNameAnswer)
            $com = New-ComState -ProdHash 'h2'
            $sales = @{ name='Опт ПРОДАЖИ'; parent=''; deleted=$false; folder=$false }
            $keeper = @{ name='Кладовщик'; parent='2026'; deleted=$false; folder=$false }
            $source = @{name='Склад';parent='';deleted=$false;folder=$false;ref='10000000-0000-0000-0000-000000000003'}
            $com.bases.erp_temp_test.doneActions = $ids
            [IO.File]::WriteAllLines((Join-Path $runDir 'actions.txt'),@("action=$($ids[0])|already","action=$($ids[1])|already",'status=ok'),$utf8)
            $com.bases.erp_base.actionTargets = @($sales,$keeper,$source) # ** Хлебников С.Ю. 20261124
            $withSession = $com.Clone()
            $withSession.sessions = @(@{ id=17; base='erp_base'; app='1CV8C'; user='Пользователь'; host='pc' })
            $withSessionAnswers = $answers + @(
                @{ Kind='one'; Header='есть сеансы'; Item='^Поставить блокировку' },
                @{ Kind='text'; Header='На сколько минут'; Text='30' })
            $failedRun = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $withSession -Answers $withSessionAnswers -Fake @{ actions = @(@{ fail = $ids[1] }) }
            Check-DeployCommon $failedRun
            Check-DeployPipelineView $failedRun @{ sessions='done'; actions='failed'; unlock='done' } -Absent @('load-*','apply-*','processing-*') -SessionWait
            Check ($failedRun.ExitCode -ne 0) 'частичное выполнение вернуло успех'
            # ** Хлебников С.Ю. 20261124 Проверяем окончательный статус и явную подсказку без повторной загрузки.
            $ends = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy\operations') -Recurse -Filter '*-finish.json*' |
                ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json })
            Check (@($ends | Where-Object { $_.status -eq 'failed' -and $_.exitCode -ne 0 }).Count -eq 1) 'ошибка действий отмечена как успешное завершение'
            Check (($failedRun.Output -join ' ') -match 'После исправления выбери') 'нет подсказки о повторе только действий'
            # ** Хлебников С.Ю. 20261124 конец
            $record = Get-DeployRecord $sb
            Check ($null -ne $record -and $record.outcome -eq 'actionsFailed') 'не сохранён исход действий'
            Check (-not (Test-Path -LiteralPath (Join-Path $runDir 'released.txt'))) 'частичное выполнение принято как выпуск'
            Reset-FakeState $sb
            $retry = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ already = @($ids[0]) }) }
            Check-DeployCommon $retry
            Check-DeployPipelineView $retry @{ sessions='done'; actions='done'; unlock='done' } -Absent @('load-*','apply-*','processing-*')
            Check ($retry.ExitCode -eq 0) 'повтор действий вернул ошибку'
            $record = Get-DeployRecord $sb
            if ($null -ne $record) {
                $result = [IO.File]::ReadAllText((Join-Path $record.Dir 'actions\result.txt'))
                Check ($result.Contains(($ids[0] + '|already')) -and $result.Contains(($ids[1] + '|done'))) 'итог повтора не совпал'
            }
            # ** Хлебников С.Ю. 20261124 Данные расходятся: остановка раньше подтверждения, блокировок и записи.
            $com.bases.erp_base.actionTargets = @(@{ name='Продажи'; parent=''; deleted=$true; folder=$false })
            Reset-FakeState $sb
            $absent = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($absent.ExitCode -ne 0 -and ($absent.Output -join ' ') -match 'нет подходящих элементов') 'пустая выборка прошла проверку'
            Check (@($absent.Calls | Where-Object { $_.Line -match 'actions;in=|/UpdateDBCfg|/LoadCfg' }).Count -eq 0) 'при отсутствии карточки началось применение'
            Check ((@($absent.ComLog | Select-Object -Skip @($retry.ComLog).Count) -join ' ') -notmatch 'UpdateInfoBase|TerminateSession') 'до проверки завершались сеансы'
            $com.bases.erp_base.actionTargets = @($sales,$keeper,$keeper)
            $many = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($many.ExitCode -ne 0 -and ($many.Output -join ' ') -match 'вместо одного') 'неоднозначный точный отбор прошёл'
            # Данные temp уже обработаны. До записи в рабочую обязательны обе карточки из второго условия.
            $com.bases.erp_base.actionTargets = @($sales,$keeper)
            Reset-FakeState $sb
            $missingSecond = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($missingSecond.ExitCode -ne 0 -and ($missingSecond.Output -join ' ') -match 'Склад') 'пропущена вторая зависимость после already в temp'
            Check (@($missingSecond.Calls | Where-Object { $_.Line -match 'actions;in=|/UpdateDBCfg|/LoadCfg' }).Count -eq 0) 'после отсутствующей второй зависимости запущена запись'
            Check ((@($missingSecond.ComLog | Select-Object -Skip @($many.ComLog).Count) -join ' ') -notmatch 'UpdateInfoBase|TerminateSession') 'до проверки менялись блокировки или сеансы'
            $deletedSource = @{name='Склад';parent='';deleted=$true;folder=$false}
            $com.bases.erp_base.actionTargets = @($sales,$keeper,$source,$deletedSource)
            $collision = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($collision.ExitCode -ne 0 -and ($collision.Output -join ' ') -match 'несколько.*Склад') 'помеченный одноимённый элемент прошёл точный поиск'
            $replacement = $source.Clone()
            $replacement.ref = '10000000-0000-0000-0000-000000000004'
            $com.bases.erp_base.actionTargets = @($sales,$keeper,$replacement)
            $wrongRef = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($wrongRef.ExitCode -ne 0 -and ($wrongRef.Output -join ' ') -match 'другая ссылка') 'подмена UUID при прежнем имени прошла'
            $proof['targetRuleHashes'] = @{$ids[0] = ('ab' * 32)}
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 8), $utf8)
            $missingPolicy = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($missingPolicy.ExitCode -ne 0 -and ($missingPolicy.Output -join ' ') -match 'отсутствует контракт адресатов') 'подготовка без закреплённой карты адресатов разрешена'
            $proof.Remove('targetRuleHashes')
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 8), $utf8)
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'),(ConvertTo-Psd1 @{DeployActionTargets=@{
                '20261117-01-Первое'=@{RetiredBy='20261117-01-ПервоеВ2'}
            }}),$utf8Bom)
            $retired = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($retired.ExitCode -ne 0 -and ($retired.Output -join ' ') -match 'комплект с действием 20261117-01-ПервоеВ2') ("старый локальный профиль скрыл замену действия: " + (($retired.Output | Select-Object -Last 12) -join " | "))
            $com.bases.erp_base.doneActions = $ids
            $com.bases.erp_base.actionTargets = @()
            $skipped = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{ actions = @(@{ already = $ids }) }
            Check ($skipped.ExitCode -eq 0) ("условие ранее выполненного действия помешало выпуску: " + (($skipped.Output | Select-Object -Last 12) -join " | "))
            # ** Хлебников С.Ю. 20261124 конец
            [IO.File]::WriteAllBytes($epf, [byte[]]@(67))
            Reset-FakeState $sb
            $changed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($answers[0])
            Check ($changed.ExitCode -ne 0 -and ($changed.Output -join ' ') -match 'отличается от проверенной') ("подмена EPF прошла до подтверждения рабочей: " + (($changed.Output | Select-Object -Last 12) -join " | "))
            Check (@($changed.Calls | Where-Object { $_.Line -match 'actions;in=' }).Count -eq 0) 'запущен другой исполнитель'

        }
    },
    @{
        Name = 'deploy-target-absence'
        Text = 'Выполнить только проверенные действия: целевые условия перед записью даже после already в тестовой, пропуск по собственной квитанции рабочей базы.'
        Run = {
            param($Name)
            $id = '20261201-02-Замена'
            $old = '20261201-01-Исходное'
            $groupRef = '10000000-0000-4000-8000-000000000001'
            $profileRef = '20000000-0000-4000-8000-000000000002'
            $basisRef = '10000000-0000-4000-8000-000000000005'
            $rules = @(
                @{Expectation='NoDirectMember';Catalog='Groups';LookupName='Source';ExpectedRef=$groupRef
                    Link=@{Field='Profile';Catalog='Profiles';LookupName='Source';ExpectedRef=$profileRef}
                    Member=@{Table='Users';Field='User';Catalog='Users';LookupName='Person'}}
                @{Expectation='Absent';Catalog='Groups';LookupName='New'}
                @{Expectation='BspValueAllowed';Catalog='Groups';LookupName='Existing';ExpectedRef=$basisRef
                    Value=@{Enumeration='Kinds';Name='First'}}
            )
            foreach ($rule in $rules) { $rule.WhenPending=$old; $rule.TargetServer=$deployConfig.Server; $rule.TargetBase=$deployConfig.ProdBase }
            $json = ConvertTo-Json -InputObject $rules -Depth 5 -Compress
            $config = $deployConfig.Clone()
            $config.ActionsRegister = 'ВыполненныеДействия'
            $config.DeployActionTargets = @{$id=@{ContractJson=$json};$old=@{RetiredBy=$id}}
            $sb = New-Sandbox $Name -Config $config
            $runDir = Join-Path $sb 'runs\20261201-090000'
            $actions = New-Item -ItemType Directory -Path (Join-Path $runDir 'actions') -Force
            $epf = Join-Path $actions.FullName 'ДействияПослеОбновления.epf'
            [IO.File]::WriteAllBytes($epf,[byte[]]@(65,66))
            $proof = @{ ids=@($id);sha256=(Get-FileHash -LiteralPath $epf).Hash;commit='';branch=''
                done=$config.ActionsRegister;history='';targetRuleHashes=@{$id=(Get-TestTargetContractHash $json)} }
            $checked = @{ok=$true;extensions=@{'Адаптация'=@{hash='h2'};'Доработки'=@{hash='hd'}};processings=@{}}
            $verdict = @{baseKey='erp_temp_test';verdict='GREEN';kit='';steps=@();kitDecision='';gateVersion='test'
                checkedState=$checked;requestedActionIds=@($id);verifiedActions=$proof;kitProcessings=@()}
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'),($verdict | ConvertTo-Json -Depth 8),$utf8)
            [IO.File]::WriteAllLines((Join-Path $runDir 'actions.txt'),@("action=$id|already",'status=ok'),$utf8)
            $choice = @{Kind='one';Header='Обновление erp_base';Item='^Выполнить только проверенные действия'}
            $com = New-ComState -ProdHash 'h2'
            $com.bases.erp_temp_test.doneActions = @($old,$id)
            $target = $com.bases.erp_base
            $target.actionTargetCatalogs = @('Groups','Profiles','Users')
            $person = @{catalog='Users';name='Person';ref='member-id';deleted=$false;folder=$false}
            $renamed = @{catalog='Groups';name='Renamed';ref=$groupRef;deleted=$false;folder=$false
                links=@{Profile=$profileRef};members=@{Users=@{User=@('member-id')}}}
            $collision = @{catalog='Groups';name='New';ref='other-group';deleted=$true;folder=$false}
            $basisCard = @{catalog='Groups';name='Existing';ref=$basisRef;deleted=$false;folder=$false}
            $basis = @{group=$basisRef;enumeration='Kinds';allowed=$false}
            $basisAllowed = $basis.Clone()
            $basisAllowed.allowed = $true
            $exception = @{group=$basisRef;enumeration='Kinds';value='First';allowed=$true}
            $target.actionTargetEnums = @{Kinds=@('First')}
            foreach ($case in @(
                @{Cards=@($renamed);Defaults=@();Error='прямое членство'}
                @{Cards=@($collision);Defaults=@();Error='уже есть запись'}
                @{Cards=@();Defaults=@();Error='не подтверждено право БСП.*отсутствует строка'}
                @{Cards=@();Defaults=@($basis);Error='не подтверждено право БСП.*запрещено'}
                @{Cards=@();Defaults=@($basis,$basis);Error='не подтверждено право БСП.*несколько строк'}
                @{Cards=@();Defaults=@($basis);QueryError=$true;Error='Нет доступа к регистрам БСП'}
                @{Cards=@();Defaults=@($basisAllowed);RlsOff=$true;Error='не подтверждено право БСП.*уровне записей выключено'}
            )) {
                $target.actionTargets = @($person,$basisCard) + $case.Cards
                $target.actionTargetDefaults = $case.Defaults
                $target.failBspValueQuery = $case.ContainsKey('QueryError')
                $target.bspRlsEnabled = -not $case.ContainsKey('RlsOff')
                $blocked = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($choice)
                Check ($blocked.ExitCode -ne 0 -and ($blocked.Output -join ' ') -match $case.Error) ("Пропущено условие целевой базы: " + ($blocked.Output | Select-Object -Last 6))
                Check (@($blocked.Calls | Where-Object { $_.Line -match 'actions;in=|/LoadCfg|/UpdateDBCfg' }).Count -eq 0) 'началась запись после провала условия'
                Check (($blocked.ComLog -join ' ') -notmatch 'UpdateInfoBase|TerminateSession') 'до проверки менялись блокировки или сеансы'
            }
            $target.actionTargets = @($person,$basisCard)
            $target.actionTargetDefaults = @($basis)
            $target.failBspValueQuery = $false
            $target.bspRlsEnabled = $true
            $target.actionTargetExceptions = @($exception)
            $allowed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($choice,$deployNameAnswer)
            Check-DeployCommon $allowed
            Check ($allowed.ExitCode -eq 0 -and @($allowed.Calls | Where-Object { $_.Line -match 'actions;in=' }).Count -gt 0) ("Не выполнены проверенные действия: " + ($allowed.Output | Select-Object -Last 6))
            $target.actionTargets = @($person,$renamed,$collision)
            $target.doneActions = @($old)
            Reset-FakeState $sb
            $prior = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @($choice,$deployNameAnswer)
            Check-DeployCommon $prior
            Check ($prior.ExitCode -eq 0) ("Пропущена квитанция предшественника в целевой базе: " + ($prior.Output | Select-Object -Last 6))
        }
    },
    @{
        Name = 'deploy-resume'
        Text = 'Продолжение выпуска из журнала прежней версии: тот же прогон, только оставшиеся действия и проверки, без повторной загрузки.'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['ActionsRegister'] = 'ВыполненныеДействия'
            $sb = New-Sandbox $Name -Config $config
            $release = '20261117-090000'
            $original = '20261117-110000'
            $runDir = Join-Path $sb ('runs\' + $release)
            $actionDir = Join-Path $runDir 'actions'
            $journalDir = Join-Path $sb ('deploy\' + $original)
            New-Item -ItemType Directory $actionDir,$journalDir -Force | Out-Null
            $epf = Join-Path $actionDir 'ДействияПослеОбновления.epf'
            [IO.File]::WriteAllBytes($epf, [byte[]]@(65,66))
            $ids = @('20261117-01-Первое','20261117-02-Второе')
            $proof = @{ids=$ids;sha256=(Get-FileHash $epf).Hash;commit='';branch='';done=$config.ActionsRegister;history=''}
            $snapshot = @{ok=$true;extensions=@{'Адаптация'=@{hash='h2'};'Доработки'=@{hash='hd'}};processings=@{}}
            $verdict = @{baseKey='erp_temp_test';verdict='GREEN';kit='';kitDecision='';kitSource='';steps=@();gateVersion='test'
                checkedState=$snapshot;requestedActionIds=$ids;verifiedActions=$proof;kitProcessings=@()}
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 6),$utf8)
            $newer = Join-Path $sb 'runs\20261117-120000'
            New-Item -ItemType Directory $newer | Out-Null
            [IO.File]::WriteAllText((Join-Path $newer 'verdict.json'),'{"baseKey":"erp_temp_test","verdict":"GREEN","kit":"","steps":[]}')
            $print = New-PrintProcessing '2' $printNew
            $com = New-ComState -ProdHash 'h2' -TempProcessings @($print) -ProdProcessings @($print)
            $snapFile = Join-Path $sb 'resume-snapshot.json'
            $snapResult = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-SnapshotTemp "{0}"' -f $snapFile) -Com $com
            Check ($snapResult.ExitCode -eq 0) 'не получен снимок карточек'
            $snap = [IO.File]::ReadAllText($snapFile) | ConvertFrom-Json
            $card = $snap.processingCards.PSObject.Properties | Where-Object { $_.Value.name -eq 'Печать' } | Select-Object -First 1
            $otherRef = '13000000-0000-0000-0000-000000000043'
            $snapshot['processingCards'] = @{}
            $snapshot.processingCards[$card.Name] = $card.Value
            $snapshot.processingCards[$otherRef] = @{name='Печать';hash='другой файл';version='1'}
            $snapshot.processings['Печать'] = $snapshot.processingCards[$otherRef]
            $verdict.kitProcessings = @(@{objectName='Печать';targetRef=$card.Name;newVersion='2'})
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 8),$utf8)
            $record = @{runId=$original;outcome='actionsFailed';base='erp_base';tempBase='erp_temp_test';mode='prepared'
                target=$script:ProdTargetId;gate=@{run=$release;verdict='GREEN';kitSource='';installed=@(@{name='Адаптация';hash='h2'})}
                actions=@{ids=$ids;sha256=$proof.sha256;gateRun=$release};extensions=@(@{name='Адаптация';status='changed'});processings=@()}
            $journal = Join-Path $journalDir 'deploy.json'
            $record.processings = @(@{name='Печать';ref=$card.Name;action='register';status='OK'})
            $fixId = '20261117-113000'
            $fixDir = Join-Path $sb ('deploy\' + $fixId)
            New-Item -ItemType Directory $fixDir | Out-Null
            $repair = @{runId=$fixId;outcome='updated';mode='epf';target=$script:ProdTargetId;base='erp_base';tempBase='erp_temp_test';extensions=@();processings=$record.processings}
            [IO.File]::WriteAllText((Join-Path $fixDir 'deploy.json'),($repair | ConvertTo-Json -Depth 6),$utf8)
            foreach ($field in 'target','outcome','sha256','cardRef') {
                $saved = $record.Clone()
                if ($field -eq 'target') { $saved.target = 'другая регистрация' }
                if ($field -eq 'outcome') { $saved.outcome = 'interrupted'; $saved.step = 'applying' }
                if ($field -eq 'cardRef') { $saved.processings = @(@{name='Печать';ref=$card.Name;cardRef=$otherRef;action='register';status='OK'}) }
                if ($field -eq 'sha256') { $saved.actions = $record.actions.Clone(); $saved.actions.sha256 = 'f' * 64 }
                [IO.File]::WriteAllText($journal, ($saved | ConvertTo-Json -Depth 6),$utf8)
                $blocked = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com
                Check ($blocked.ExitCode -ne 0 -and ($blocked.Output -join ' ') -match 'Продолжение') ("проверка {0} пропущена" -f $field)
                Check (@($blocked.Calls | Where-Object { $_.Line -match 'actions;in=|/UpdateDBCfg|/LoadCfg' }).Count -eq 0) ("при отказе {0} была запись" -f $field)
            }
            [IO.File]::WriteAllText($journal, ($record | ConvertTo-Json -Depth 6),$utf8)
            $com.bases.erp_base.doneActions = @($ids[0])
            $retry = Invoke-Script -Sandbox $sb -Com $com -Answers @(
                @{Kind='one';Header='Гейт расширений';Item='^Продолжить обновление с проваленного шага'},$deployNameAnswer
            ) -Fake @{actions=@(@{already=@($ids[0])})}
            Check-DeployCommon $retry
            Check ($retry.ExitCode -eq 0) 'продолжение не завершилось'
            $result = Get-DeployRecord $sb
            Check ($result.runId -ne $original -and $result.outcome -eq 'updated' -and $result.gate.run -eq $release) 'продолжение выбрало другой прогон'
            Check (@($retry.Calls | Where-Object { $_.Line -match '/UpdateDBCfg|/LoadCfg|/DeleteCfg|/LoadConfigFromFiles|regepf;' }).Count -eq 0) 'выполненная запись повторилась'
            Check (@($retry.Calls | Where-Object { $_.Line -match 'actions;in=' }).Count -eq 1) 'исполнитель не вызван один раз'
            Check (@($retry.Calls | Where-Object { $_.Line -match '/CheckCanApplyConfigurationExtensions' }).Count -eq 1) 'проверки исходного выпуска пропущены'
            Check ((Get-Content -LiteralPath (Join-Path $result.Dir 'actions\result.txt') -Raw -Encoding UTF8).Contains(($ids[0] + '|already'))) 'повторно выполнено подтверждённое действие'
            Check (-not (Test-Path -LiteralPath (Join-Path $newer 'released.txt'))) 'более новый прогон помечен выпущенным'
            Reset-FakeState $sb
            $again = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com
            Check (@($again.Calls | Where-Object { $_.Line -match 'actions;in=' }).Count -eq 0 -and $again.Unexpected.Count -eq 0) 'старую ошибку повторили после успешного выпуска'
            # Этап действий уже завершается отдельно от последующей самопроверки.
            $againRecord = Get-DeployRecord $sb
            $lastFile = Join-Path $againRecord.Dir 'deploy.json'
            $againRecord.outcome = 'checksFailed'
            [IO.File]::WriteAllText($lastFile,($againRecord | ConvertTo-Json -Depth 6),$utf8)
            $missing = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com
            Check ($missing.ExitCode -ne 0 -and ($missing.Output -join ' ') -match 'в регистре рабочей базы его нет') 'исчезновение записи о выполненном действии пропущено'
            $com.bases.erp_base.doneActions = $ids
            Reset-FakeState $sb
            $checks = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com -Answers @($deployNameAnswer)
            Check-DeployCommon $checks
            Check ($checks.ExitCode -eq 0) 'заключительные проверки не прошли'
            Check ((Get-Calls $checks @('actions;in=')).Count -eq 0) 'на этапе проверок ещё раз вызван исполнитель действий'
            Check ((Get-Calls $checks @('/CheckCanApplyConfigurationExtensions')).Count -eq 1) 'проваленный этап проверки пропущен'
        }
    },
    @{
        Name = 'deploy-resume-partial'
        Text = 'Частичный выпуск: применённое расширение и записанная карточка пропускаются, квитанция отката транзакции допускает повтор. Последующий повтор проверок читает обе попытки.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $release = '20261117-070000'
            $source = '20261117-080000'
            $dir = Join-Path $sb ('runs\' + $release)
            $dep = Join-Path $sb ('deploy\' + $source)
            New-Item -ItemType Directory $dir,$dep -Force | Out-Null
            $names = @('Готовая','Повтор','Осталась')
            $refs = @('13000000-0000-0000-0000-000000000011','13000000-0000-0000-0000-000000000012','13000000-0000-0000-0000-000000000013')
            $new = @(for ($i=0;$i -lt 3;$i++) {
                $row = New-PrintProcessing '2' $printNew
                $row.objName=$names[$i];$row.ref=$refs[$i];$row.use='Используется';$row
            })
            $old = @(foreach ($row in $new) { $copy=$row.Clone();if ($copy.objName -ne $names[0]) { $copy.content=$printOld;$copy.version='1' };$copy })
            $disabled = $old[1].Clone()
            $disabled.ref = '13000000-0000-0000-0000-000000000029'
            $disabled.use = 'Отключена'
            $com = New-ComState -ProdHash 'h2' -TempProcessings $new -ProdProcessings ($old + @($disabled))
            $snapshotFile = Join-Path $sb 'state-test.json'
            $null = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-SnapshotTemp "{0}"' -f $snapshotFile) -Com $com
            $snapshot = [IO.File]::ReadAllText($snapshotFile) | ConvertFrom-Json
            $verdictFile = Join-Path $dir 'verdict.json'
            $verdict = @{baseKey='erp_temp_test';verdict='GREEN';kit='';kitDecision='';kitSource='';steps=@();checkedState=$snapshot}
            [IO.File]::WriteAllText($verdictFile,($verdict | ConvertTo-Json -Depth 8),$utf8)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $oldHash = [BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($printOld))).Replace('-','') } finally { $sha.Dispose() }
            $procRows = @(for ($i=0;$i -lt 3;$i++) {
                $name = $names[$i];$ref=$refs[$i]
                @{name=$name;fileName=($name+'.epf');action='register';cardRef=$ref;ref=$(if ($i -eq 0) {$ref} else {''})
                    oldHash=$oldHash;newHash=$snapshot.processingCards.$ref.hash;stage=@('written','writing','pending')[$i];newVersion='2';oldVersion='1'}
            })
            $ck = @{runId=$source;base='erp_base';tempBase='erp_temp_test';target=$script:ProdTargetId;mode='2';outcome='inProgress';step='writing';actionsRequired=$false
                extensions=@(@{name='Адаптация';newHash='h2';oldHash='h1';stage='applied';status='changed'});processings=$procRows
                gate=@{run=$release;verdict='GREEN';kitSource='';verdictHash=(Get-FileHash $verdictFile).Hash}}
            $ck.mode = 'prepared'
            $ck.preparedRun = '20261117-073000'
            $preparedFile = Join-Path $sb 'deploy\prepared.json'
            $prepared = @{runId=$ck.preparedRun;base=$ck.base;tempBase=$ck.tempBase;target=$ck.target;partial=$false;gate=$release
                extensions=@(@{name='Адаптация';tempHash='h2';prodHash='h2'});timeText='17.11.2026 07:30'}
            [IO.File]::WriteAllText($preparedFile,($prepared | ConvertTo-Json -Depth 6),$utf8)
            $failed = $ck.Clone();$failed.outcome='failed';$failed.checkpoint=$ck
            [IO.File]::WriteAllText((Join-Path $dep 'deploy.json'),($failed | ConvertTo-Json -Depth 8),$utf8)
            foreach ($name in $names[0..1]) { New-Item -ItemType Directory (Join-Path $dep ('epf\'+$name)) -Force | Out-Null }
            [IO.File]::WriteAllLines((Join-Path $dep 'epf\Готовая\result.txt'),[string[]]@('status=done',('ref='+$refs[0]),'check=ok'),$utf8)
            $blocked = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com
            Check ($blocked.ExitCode -ne 0 -and (Get-Calls $blocked @('regepf;')).Count -eq 0) 'неопределённая запись повторилась'
            [IO.File]::WriteAllLines((Join-Path $dep 'epf\Повтор\result.txt'),[string[]]@('status=failed','objname=Повтор','ref=','check='),$utf8)
            Reset-FakeState $sb
            $retry = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com -Answers @($deployNameAnswer) -Fake @{canary=@(@{status='error'})}
            Check-DeployCommon $retry
            $latest = Get-DeployRecord $sb
            $retryBatch = Get-Calls $retry @('regepfbatch', 'manifest=')
            $retrySingle = Get-Calls $retry @('regepf;')
            $batchManifestRows = if ($retryBatch.Count -eq 1 -and $null -ne $latest -and (Test-Path -LiteralPath (Join-Path $latest.Dir 'epf\batch_1\manifest.tsv'))) {
                @([System.IO.File]::ReadAllLines((Join-Path $latest.Dir 'epf\batch_1\manifest.tsv'), $utf8))
            } else { @() }
            $onlyIncomplete = ($retryBatch.Count -eq 1 -and $retrySingle.Count -eq 0 -and $batchManifestRows.Count -eq 2 -and
                (@($batchManifestRows | Where-Object { $_ -match 'Готовая' }).Count -eq 0) -and
                (@($batchManifestRows | Where-Object { $_ -match 'Повтор' }).Count -eq 1) -and
                (@($batchManifestRows | Where-Object { $_ -match 'Осталась' }).Count -eq 1))
            Check $onlyIncomplete 'должны записаться только незавершённые карточки'
            Check ((Get-Calls $retry @('/LoadCfg')).Count -eq 0 -and (Get-Calls $retry @('/UpdateDBCfg')).Count -eq 0) 'применённое расширение установлено второй раз'
            Check ($latest.runId -ne $source -and $latest.outcome -eq 'checksFailed' -and $latest.resumeOf -eq $source) 'утрачена связь продолжения и исходной попытки'
            Check (-not (Test-Path -LiteralPath $preparedFile)) 'завершённая подготовка не снята после применения карточек'
            Reset-FakeState $sb
            $verified = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com (New-ComState -ProdHash 'h2' -TempProcessings $new -ProdProcessings ($new + @($disabled))) -Answers @($deployNameAnswer)
            Check-DeployCommon $verified
            Check ($verified.ExitCode -eq 0 -and (Get-Calls $verified @('/CheckCanApplyConfigurationExtensions')).Count -eq 1) 'продолжение не дошло до оставшихся проверок'
            Check ((Get-Calls $verified @('regepf;')).Count -eq 0) 'повторные проверки переписали рабочие карточки'
            $undo = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Rollback' -Com $com -Answers @(@{Kind='one';Header='Откат erp_base';Cancel=$true})
            $menu = @($undo.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('последние обновления') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
            Check (@($menu[0].items | Where-Object { $_ -match 'расширений 1, обработок 1.*ПРИМЕНЕНО ЧАСТИЧНО' }).Count -eq 1) 'в исходном откате должны быть только применённое расширение и одна записанная им карточка'
            Check (@($menu[0].items | Where-Object { $_ -match 'расширений 0, обработок 2' }).Count -eq 1) 'отдельный откат двух записей продолжения отсутствует'
        }
    },
    @{
        Name = 'deploy-resume-kept-checks'
        Text = 'Оставленное после отказа канарейки обновление продолжает только проверки исходного выпуска.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $dir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $verdict = @{baseKey='erp_temp_test';verdict='GREEN';kit='';kitDecision='';kitSource='';steps=@()
                checkedState=@{ok=$true;extensions=@{'Адаптация'=@{hash='h2'};'Доработки'=@{hash='hd'}};processings=@{}}}
            [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'),($verdict | ConvertTo-Json -Depth 6),$utf8)
            $run = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Fake @{canary=@(@{status='error'})} -Answers @(
                @{Kind='one';Header='Обновление erp_base';Item='^Обновить выбранные'},@{Kind='many';Header='необновлённые расширения';Indexes=@(0)},
                $deployNameAnswer,@{Kind='one';Header='Оставить обновление';Item='^Оставить$'})
            Check-DeployCommon $run
            $record = Get-DeployRecord $sb
            Check ($record.outcome -eq 'updated' -and $record.pendingStep -eq 'checks') 'оператор оставил применённую установку, но её проваленный шаг потерян'
            Reset-FakeState $sb
            $resumed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com (New-ComState -ProdHash 'h2') -Answers @($deployNameAnswer)
            Check-DeployCommon $resumed
            Check-DeployPipelineView $resumed @{ 'apply-check'='done'; 'selfcheck'='done'; 'release-record'='done' } -Absent @('load-*','apply-????????????????????','processing-*','actions')
            Check ($resumed.ExitCode -eq 0 -and (Get-Calls $resumed @('canary;')).Count -gt 0) 'канарейка оставленного выпуска не проверена повторно'
            Check (@($resumed.Calls | Where-Object { $_.Line -match '/LoadCfg|/UpdateDBCfg|regepf;|actions;in=' }).Count -eq 0) 'повтор проверки записал данные'
        }
    },
    @{
        Name = 'deploy-resume-before-write'
        Text = 'Ошибка резервной копии сохраняет стадию до записи. Продолжение проверяет обе базы и применяет ровно выбранное расширение.'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $dir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $snapshot = @{ok=$true;extensions=@{'Адаптация'=@{hash='h2';version='1.0.0.h2'};'Доработки'=@{hash='hd';version='1.0.0.1'}};processings=@{}}
            $verdict = @{baseKey='erp_temp_test';verdict='GREEN';kit='';kitDecision='';kitSource='';steps=@();checkedState=$snapshot}
            [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'),($verdict | ConvertTo-Json -Depth 6),$utf8)
            $com = New-ComState
            $answers = @(@{Kind='one';Header='Обновление erp_base';Item='^Обновить выбранные'},
                @{Kind='many';Header='необновлённые расширения';Indexes=@(0)},$deployNameAnswer)
            $failed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers $answers -Fake @{
                designer=@(@{match=@('fake\erp_base','/DumpCfg','-Extension Адаптация');exit=1;log='Нет места для резервной копии'})}
            $record = Get-DeployRecord $sb
            Check ($failed.ExitCode -ne 0 -and $record.outcome -eq 'failed' -and $record.checkpoint.step -eq 'start') 'стадия до первой записи утрачена'
            Check ((Get-Calls $failed @('/LoadCfg')).Count -eq 0) 'была запись при неполной копии'
            Reset-FakeState $sb
            $changed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com (New-ComState -TempHash 'changed')
            Check ($changed.ExitCode -ne 0 -and ($changed.Output -join ' ') -match 'не совпадают с журналом') 'продолжение приняло подмену источника'
            Check ((Get-Calls $changed @('/LoadCfg')).Count -eq 0) 'непроверенный файл загружен'
            Reset-FakeState $sb
            $replayed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com $com -Answers @($deployNameAnswer)
            Check-DeployCommon $replayed
            Check ($replayed.ExitCode -eq 0) 'восстановленный выбор не применился'
            Check ((Get-Calls $replayed @('/LoadCfg','-Extension Адаптация')).Count -eq 1) 'выбранное расширение не загружено один раз'
            Check ((Get-Calls $replayed @('/LoadCfg','-Extension Доработки')).Count -eq 0) 'загрузили невыбранное расширение'
            # Обрыв после всех записей. У выпуска без действий осталась только проверка рабочей.
            $complete = Get-DeployRecord $sb
            $checkpoint = $record.checkpoint
            $checkpoint.outcome = 'interrupted'
            $checkpoint.step = 'applied'
            $checkpoint.extensions[0].stage = 'applied'
            $checkpoint.runId = $complete.runId
            [IO.File]::WriteAllText((Join-Path $complete.Dir 'deploy.json'),($checkpoint | ConvertTo-Json -Depth 6),$utf8)
            Reset-FakeState $sb
            $verified = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Resume' -Com (New-ComState -ProdHash 'h2') -Answers @($deployNameAnswer)
            Check-DeployCommon $verified
            Check ($verified.ExitCode -eq 0) 'после подтверждённого применения не выполнены заключительные проверки'
            Check ((Get-Calls $verified @('/CheckCanApplyConfigurationExtensions')).Count -eq 1) 'проверка применимости не запущена'
            Check (@($verified.Calls | Where-Object { $_.Line -match '/LoadCfg|/UpdateDBCfg|actions;in=' }).Count -eq 0) 'подтверждённое применение повторилось'
        }
    },
    @{
        Name = 'deploy-checked-state'
        Text = 'зелёный прогон со снимком: совпало - обновление без вопроса про гейт; temp изменён после прогона - вопрос «состав расходится», «нет» - ничего не загружено'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $runDir = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            $checked = @{ ok = $true; extensions = @{ 'Адаптация' = @{ version = '1.0.0.h2'; hash = 'h2' }; 'Доработки' = @{ version = '1.0.0.1'; hash = 'hd' } }; processings = @{} }
            $verdict = @{ verdict = 'GREEN'; kit = 'inbox\тест'; kitDecision = 'kept'; kitSource = 'git owner/ext@0123456789abcdef0123456789abcdef01234567'; steps = @(); checkedState = $checked }
            [System.IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 6), $utf8)
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployNameAnswer)
            Check-DeployCommon $same
            Check ($same.ExitCode -eq 0) ("совпало: код возврата {0}, ждали 0" -f $same.ExitCode)
            Check (@($same.Output | Where-Object { $_ -match 'состав совпадает с проверенным прогоном 20261117-090000' }).Count -gt 0) 'нет строки о совпадении с проверенным'
            $record = Get-DeployRecord $sb
            if ($null -ne $record) {
                Check ([string]$record.gate.kitSource -eq 'git owner/ext@0123456789abcdef0123456789abcdef01234567') ("kitSource в deploy.json: {0}" -f $record.gate.kitSource)
                Check (@($record.gate.installed | Where-Object { $_.name -eq 'Адаптация' -and $_.hash -eq 'h2' }).Count -eq 1) 'в deploy.json нет выпущенного хеша Адаптация'
            }
            else { Check $false 'нет deploy.json' }
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $other = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState -TempHash 'h3') -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                @{ Kind = 'confirm'; Header = 'состав расходится с проверенным прогоном 20261117-090000: Адаптация: в temp не то'; Yes = $false })
            Check ($other.ExitCode -eq 0) ("расходится: код возврата {0}, ждали 0" -f $other.ExitCode)
            Check ($other.Unexpected.Count -eq 0 -and $other.UnusedAnswers -eq 0) ("temp изменён после прогона, а вопроса не было: " + ($other.Unexpected -join ' | '))
            Check ((Get-Calls $other @('/LoadCfg')).Count -eq 0) 'после «нет» что-то загружено'
        }
    },
    @{
        Name = 'deploy-prepared-uses-prepared-run'
        Text = 'подготовили с красным прогоном A, потом прошёл зелёный B: «подготовленным» показывает и спрашивает по A'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $runA = Join-Path $sb 'runs\20261117-090000'
            New-Item -ItemType Directory -Path $runA -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $runA 'verdict.json'), (ConvertTo-Json -InputObject @{ verdict = 'RED'; kit = 'A'; kitDecision = 'kept'; steps = @() } -Depth 5), $utf8)
            $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Prepare' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Подготовка обновления erp_base'; Item = '^Подготовить все' },
                @{ Kind = 'confirm'; Header = 'гейт 20261117-090000 красный'; Yes = $true },
                @{ Kind = 'text'; Header = 'Причина выпуска'; Text = 'дефект в неиспользуемом отчёте' },
                $deployNameAnswer)
            Check ($first.ExitCode -eq 0) ("подготовка: код возврата {0}, ждали 0" -f $first.ExitCode)
            $runB = Join-Path $sb 'runs\20261117-100000'
            New-Item -ItemType Directory -Path $runB -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $runB 'verdict.json'), (ConvertTo-Json -InputObject @{ verdict = 'GREEN'; kit = 'B'; kitDecision = 'kept'; steps = @() } -Depth 5), $utf8)
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ApplyPrepared' -Answers @(
                @{ Kind = 'confirm'; Header = 'гейт 20261117-090000 красный'; Yes = $false })
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ($r.Unexpected.Count -eq 0 -and $r.UnusedAnswers -eq 0) ("«подготовленным» не спросил про красный A: " + ($r.Unexpected -join ' | '))
            Check ((Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'после «нет» конфигурация БД обновлена'
        }
    },
    @{
        Name = 'deploy-journal-interrupted'
        Text = 'обновление оборвалось (журнал inProgress, процесса нет): deploy разбирает - что успело, сверка рабочей, «прервано»; откат видит его в списке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $dir = Join-Path $sb 'deploy\20261117-230000'
            New-Item -ItemType Directory -Path (Join-Path $dir 'before') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'before\erp_base_Адаптация_1.cfe'), 'старая', $utf8)
            $journal = @{ runId = '20261117-230000'; time = '2026-11-17T23:00:00'; base = 'erp_base'; tempBase = 'erp_temp_test'; user = 'u'; mode = '2'; outcome = 'inProgress'
                step = 'loading'; rollbackOf = ''; pid = 999999; processStart = '2026-11-17T23:00:00'; gate = $null; riskAccepted = $false; risks = @(); riskReason = ''
                extensions = @(@{ name = 'Адаптация'; status = 'changed'; backup = 'before\erp_base_Адаптация_1.cfe'; oldVersion = '1.0.0.h1'; newVersion = '1.0.0.h2'; stage = 'loading'; oldHash = 'h1'; newHash = 'h2' })
                processings = @(@{ name = 'Печать'; fileName = 'Печать.epf'; action = 'register'; ref = ''; isNew = ''; backup = ''; file = ''; oldVersion = '1'; newVersion = '2'; stage = 'writing' }); light = @(); article = '' }
            [System.IO.File]::WriteAllText((Join-Path $dir 'deploy.json'), (ConvertTo-Json -InputObject $journal -Depth 6), $utf8)
            # Сеанс записи обработки успел сохранить прежнюю версию (old.b64) и оборвался.
            New-Item -ItemType Directory -Path (Join-Path $dir 'epf\Печать') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'epf\Печать\old.b64'), 'c3RhcmF5YQ==', $utf8)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState -ProdHash 'h2')
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ((Get-Calls $r @('fake\erp_base', '/LoadCfg')).Count -eq 0) 'при разборе прерванного что-то загружено в рабочую'
            $text = @($r.Output) -join "`n"
            Check ($text.Contains('прервано') -and $text.Contains('Адаптация: шла загрузка; в конфигурации рабочей новая версия')) 'разбор прерванного не показал, что успело'
            $after = [System.IO.File]::ReadAllText((Join-Path $dir 'deploy.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($after.outcome -eq 'interrupted') ("outcome после разбора: {0}" -f $after.outcome)
            $proc = @($after.processings)[0]
            Check ([string]$proc.backup -and (Test-Path -LiteralPath (Join-Path $dir ([string]$proc.backup)))) ("копия обработки из old.b64 не подхвачена: «{0}»" -f $proc.backup)
            Reset-FakeState $sb
            $rb = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Rollback' -Answers @(
                @{ Kind = 'one'; Header = 'Откат erp_base'; Cancel = $true })
            Check (@($rb.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Откат erp_base') -and $_.Contains('ПРЕРВАНО') }).Count -ge 1) ("в списке отката нет прерванного: " + ($rb.Questions -join ' | '))
            Check ((Get-Calls $rb @('/LoadCfg')).Count -eq 0) 'отменённый откат что-то загрузил'
        }
    },
    @{
        Name = 'deploy-interrupted-locks-own'
        Text = 'оборвавшийся deploy оставил свою блокировку сеансов и запрет регламентных (locks.json): следующий запуск спрашивает и возвращает как было до него'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-InterruptedLockCom -Message 'Обновление [abc123]'
            Write-InterruptedLockFile $sb -Marker 'abc123' -JobsSet $true
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'оставленные прерванным обновлением'; Yes = $true })
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            $prod = $r.ComState.bases.erp_base
            Check (-not [bool]$prod.sessionsDenied) 'своя блокировка начала сеансов осталась'
            Check (-not [bool]$prod.scheduledJobsDenied) 'свой запрет регламентных остался'
            Check ([string]$prod.deniedMessage -eq '') ("сообщение не вернулось к прежнему: «{0}»" -f $prod.deniedMessage)
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\20261117-230000\locks.json'))) 'locks.json не убран после снятия'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'после разбора блокировок что-то загружено'
        }
    },
    @{
        Name = 'deploy-interrupted-locks-foreign'
        Text = 'после обрыва блокировку сеансов поменяли (не та метка): deploy её не трогает, запрет регламентных - только по «да»; ответ «нет» оставляет всё'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-InterruptedLockCom -Message 'Чужие работы [zzz999]'
            Write-InterruptedLockFile $sb -Marker 'abc123' -JobsSet $true
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'оставленные прерванным обновлением'; Yes = $false })
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            $prod = $r.ComState.bases.erp_base
            Check ([bool]$prod.sessionsDenied -and ([string]$prod.deniedMessage).Contains('zzz999')) 'чужая блокировка сеансов снята или изменена'
            Check ([bool]$prod.scheduledJobsDenied) 'запрет регламентных снят без согласия'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\20261117-230000\locks.json')) 'locks.json убран, хотя блокировки оставлены'
            $text = @($r.Output) -join "`n"
            Check ($text.Contains('не та, что ставил прерванный запуск')) 'не сказано, что блокировка сеансов чужая'
        }
    },
    @{
        Name = 'deploy-interrupted-locks-other-target'
        Text = 'locks.json записан для другого кластера с тем же именем базы: не сверяет и не снимает, файл остаётся'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-InterruptedLockCom -Message 'Обновление [abc123]'
            Write-InterruptedLockFile $sb -Marker 'abc123' -JobsSet $true -Target 'другой-кластер|erp_base'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Cancel = $true })
            Check (@($r.Questions | Where-Object { $_.Contains('прерванным обновлением') }).Count -eq 0) 'спросил про блокировки чужой цели'
            $prod = $r.ComState.bases.erp_base
            Check ([bool]$prod.sessionsDenied -and [bool]$prod.scheduledJobsDenied) 'блокировки сняты по записи другой цели'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\20261117-230000\locks.json')) 'locks.json другой цели убран'
        }
    },
    @{
        Name = 'deploy-interrupted-locks-status-only'
        Text = '-StatusOnly при оставшихся своих блокировках: показывает, но не спрашивает и не снимает'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-InterruptedLockCom -Message 'Обновление [abc123]'
            Write-InterruptedLockFile $sb -Marker 'abc123' -JobsSet $true
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com $com
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            $prod = $r.ComState.bases.erp_base
            Check ([bool]$prod.sessionsDenied -and [bool]$prod.scheduledJobsDenied) 'просмотр снял блокировки'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\20261117-230000\locks.json')) 'просмотр убрал locks.json'
            Check ((@($r.Output) -join "`n").Contains('только просмотр: не снимаю')) 'просмотр не показал оставшиеся блокировки'
        }
    },
    @{
        Name = 'deploy-interrupted-locks-none'
        Text = 'locks.json от оборвавшегося запуска, а блокировок на рабочей уже нет: без вопросов убирает файл и идёт обычным путём'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            Write-InterruptedLockFile $sb -Marker 'abc123' -JobsSet $true
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\20261117-230000\locks.json'))) 'locks.json без блокировок не убран'
            Check (@($r.Questions | Where-Object { $_.Contains('прерванным обновлением') }).Count -eq 0) 'спросил про блокировки, которых нет'
        }
    },
    @{
        Name = 'deploy-journal-written'
        Text = 'обычное обновление: журнал deploy.json по ходу, в конце - updated без следов inProgress и .tmp'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить выбранные' },
                @{ Kind = 'many'; Header = 'необновлённые расширения'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            $record = Get-DeployRecord $sb
            if ($null -eq $record) { Check $false 'нет deploy.json'; return }
            Check ($record.outcome -eq 'updated') ("итог {0}" -f $record.outcome)
            Check (-not (Test-Path -LiteralPath (Join-Path $record.Dir 'deploy.json.tmp'))) 'остался deploy.json.tmp'
            Check (-not (Test-Path -LiteralPath (Join-Path $record.Dir 'locks.json'))) 'после снятия блокировок остался locks.json'
            $comLog = Join-Path $sb 'fake\com.log'
            if (Test-Path -LiteralPath $comLog) { Check ([System.IO.File]::ReadAllText($comLog, $utf8).Contains('sessionsDenied=1')) 'обновление шло без блокировки сеансов - locks.json не проверен' }
            $log = Join-Path $record.Dir 'run.log'
            if (Test-Path -LiteralPath $log) { Check (-not ([System.IO.File]::ReadAllText($log, $utf8).Contains('Журнал обновления не записался'))) 'журнал обновления не записался' }
        }
    },
    @{
        Name = 'deploy-update-fail-rollback'
        Text = 'обновление БД рабочей не прошло: откат к резервной копии, итог rolledBack, блокировки сняты'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $fault = Join-Path $sb 'fake-http\dispatch-fail.txt'
            [System.IO.File]::WriteAllText($fault, 'offline')
            $fake = @{ designer = @(@{ match = @('/UpdateDBCfg', 'erp_base'); exit = 1; log = 'Ошибка обновления: тест'; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'confirm'; Header = 'Откатить\?'; Yes = $true })
            Check-DeployCommon $r
            Check-DeployPipelineView $r @{ 'apply-????????????????????'='failed'; recovery='done'; 'selfcheck'='notrun' }
            Check ($r.ExitCode -eq 1) ("код возврата {0}, ждали 1" -f $r.ExitCode)
            $record = Get-DeployRecord $sb
            if ($null -ne $record) { Check ($record.outcome -eq 'rolledBack') ("итог {0}, ждали rolledBack" -f $record.outcome) } else { Check $false 'нет deploy.json' }
            $loads = (Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base'))
            Check ($loads.Count -eq 2) ("загрузок Адаптация в рабочую {0}, ждали 2 (новая и резервная копия)" -f $loads.Count)
            if ($loads.Count -eq 2) { Check ($loads[1].Line.Replace('/', '\').Contains('\before\erp_base_Адаптация_')) 'откат грузил не резервную копию' }
            Check (@(Get-ChildItem -LiteralPath (Join-Path $sb 'fake-http') -Filter 'dispatch-*.json').Count -eq 0) 'подставной сбой не остановил отправку'
            Remove-Item -LiteralPath $fault
            $retry = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ComCheck' -Com (New-ComState)
            Check-DeployCommon $retry -LocksExpected $false
            Check ($retry.ExitCode -eq 0) 'проверка соединения с досылкой завершилась ошибкой'
            Check-OperationDispatch $sb 'deploy' 'rolled-back' @('откат', 'блокиров')
        }
    },
    @{
        Name = 'deploy-compare-failed-backup'
        Text = 'сравнить через COM с рабочей не удалось: есть ли расширение в рабочей - по её выгрузке, резервная копия делается, откат грузит её'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState
            $com['failConnect'] = @('erp_base')
            $fake = @{ designer = @(@{ match = @('/UpdateDBCfg', 'erp_base'); exit = 1; log = 'Ошибка обновления: тест'; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'confirm'; Header = 'Откатить\?'; Yes = $true })
            Check (-not $r.TimedOut) 'не уложился во время'
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check (@($r.Output | Where-Object { $_ -match '^Остановлено: |ParserError' }).Count -eq 0) 'скрипт упал'
            $backups = (Get-Calls $r @('/DumpCfg', 'fake\erp_base', '\before\erp_base_Адаптация_'))
            Check ($backups.Count -eq 1) ("резервных копий Адаптация из рабочей {0}, ждали 1" -f $backups.Count)
            $loads = (Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base'))
            Check ($loads.Count -eq 2) ("загрузок Адаптация в рабочую {0}, ждали 2 (новая и резервная копия)" -f $loads.Count)
            if ($loads.Count -eq 2) { Check ($loads[1].Line.Contains('\before\erp_base_Адаптация_')) 'откат грузил не резервную копию' }
        }
    },
    @{
        Name = 'deploy-canapply-code0-remarks'
        Text = 'проверка применимости вернула 0, но в журнале замечания: лёгкий прогон не пишет «замечаний нет»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $fake = @{ designer = @(@{ match = @('/CheckCanApplyConfigurationExtensions', 'erp_base'); exit = 0; log = 'БазаЗнаний (1.0): Не найден метод "Тест", указанный в аннотации метода "БЗ_Тест".' }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check (@($r.Output | Where-Object { $_ -match 'Проверка применимости' -and $_ -match 'замечаний 1 \(код 0\)' }).Count -gt 0) 'замечание проверки применимости при коде 0 не показано'
        }
    },
    @{
        Name = 'deploy-light-fail-keep-question'
        Text = 'проверки после обновления нашли проблему: сводка, вопрос кнопками внизу (оставить или откатить); «оставить» - обновлено, блокировки сняты'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $fake = @{ canary = @(@{ status = 'error' }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'Оставить обновление в erp_base'; Item = '^Оставить$' })
            Check-DeployCommon $r
            Check (@($r.Output | Where-Object { $_ -match 'ИТОГ ПРОВЕРОК ПОСЛЕ ОБНОВЛЕНИЯ' }).Count -eq 1) 'нет сводки проверок перед вопросом'
            $question = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Оставить обновление в erp_base') })
            Check ($question.Count -eq 1 -and $question[0].Contains('"dock"') -and $question[0].Contains('DeployKeepTimeoutMin')) 'вопрос не внизу экрана или без срока ожидания'
            $record = Get-DeployRecord $sb
            if ($null -ne $record) { Check ($record.outcome -eq 'updated') ("итог {0}, ждали updated" -f $record.outcome) } else { Check $false 'нет deploy.json' }
            Check-OperationDispatch $sb 'deploy' 'kept-after-failed-checks' @('канаре', 'блокиров')
        }
    },
    @{
        Name = 'deploy-light-fail-no-wait'
        Text = 'DeployKeepTimeoutMin = 0: после проблемных проверок не спрашивает, обновление оставлено, блокировки сняты'
        Run = {
            param($Name)
            $config = @{}
            foreach ($key in $deployConfig.Keys) { $config[$key] = $deployConfig[$key] }
            $config['DeployKeepTimeoutMin'] = 0
            $sb = New-Sandbox $Name -Config $config
            $fake = @{ canary = @(@{ status = 'error' }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check (@($r.Output | Where-Object { $_ -match 'не спрашиваю, обновление оставлено' }).Count -eq 1) 'нет строки об оставленном обновлении'
            $record = Get-DeployRecord $sb
            if ($null -ne $record) { Check ($record.outcome -eq 'updated') ("итог {0}, ждали updated" -f $record.outcome) } else { Check $false 'нет deploy.json' }
        }
    },
    @{
        Name = 'deploy-base-state'
        Text = '«Показать состояние баз»: блокировка сеансов (код тот же), сообщение, регламентные, конфигуратор; в базе ничего не меняется'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -ProdJobsDenied $true -Sessions @(@{ id = 9; base = 'erp_base'; app = 'Designer'; user = 'Разработчик'; host = 'pc9' })
            $com.bases.erp_base.sessionsDenied = $true
            $com.bases.erp_base.permissionCode = '0'
            $com.bases.erp_base.deniedMessage = 'Идёт обновление'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-BaseState' -Com $com
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $text = $r.Output -join "`n"
            Check ($text -match 'Блокировка начала сеансов: ВКЛЮЧЕНА') 'нет блокировки сеансов рабочей'
            Check ($text -match 'код разрешения: тот же, что UnlockCode') 'нет строки о коде разрешения'
            Check ($text -match 'сообщение: Идёт обновление') 'нет сообщения блокировки'
            Check ($text -match 'Блокировка регламентных заданий: ВКЛЮЧЕНА') 'нет блокировки регламентных'
            Check ($text -match 'из них конфигураторов: 1') 'нет конфигуратора в сеансах'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'состояние баз что-то поменяло'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\state\deploy.json'))) 'появился deploy.json'
            $runDirs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}$' })
            Check ($runDirs.Count -eq 0) 'показ состояния создал папку запуска обновления'
        }
    },
    @{
        Name = 'deploy-com-check'
        Text = '«Проверка внешнего соединения»: по шагам, чем читаются расширения temp, и итог обычного чтения; только temp, конфигуратор не запускается, блокировки не трогаются'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ComCheck' -Com (New-ComState)
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -cmatch 'ПРОВЕРКА ВНЕШНЕГО СОЕДИНЕНИЯ С erp_temp_test' }).Count -eq 1) 'нет заголовка проверки'
            Check (@($r.Output | Where-Object { $_ -match '\[есть\] менеджер, PowerShell: соединение\.ConfigurationExtensions' }).Count -eq 1) 'нет строки о менеджере расширений'
            Check (@($r.Output | Where-Object { $_ -match '\[есть\] хеш-сумма, PowerShell' }).Count -eq 1) 'нет строки о хеш-сумме'
            Check (@($r.Output | Where-Object { $_ -match 'Адаптация: версия 1\.0\.0\.h2, хеш-сумма есть' }).Count -eq 1) 'обычное чтение не показало расширение с версией'
            Check (@($r.Output | Where-Object { $_ -match 'ИТОГ: расширения erp_temp_test через внешнее соединение читаются: 2' }).Count -eq 1) 'нет итога проверки'
            Check (@($r.Calls).Count -eq 0) ("проверка запускала 1С: {0}" -f (@($r.Calls | ForEach-Object { $_.Line } | Select-Object -First 2) -join ' | '))
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'проверка меняла блокировки или сеансы'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\comcheck\run.log')) 'нет журнала deploy\comcheck\run.log'
        }
    },
    @{
        Name = 'deploy-prod-precheck'
        Text = '«Проверка рабочей перед обновлением»: обработка самопроверки пересобрана из поставки конфигуратором temp, клиент рабочей в режиме precheck, журнал на экране и в файле, счёт ошибок и предупреждений; в рабочей ничего не меняется; второй раз обработка не пересобирается'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $src = Join-Path $sb 'tools\src'
            New-Item -ItemType Directory -Path (Join-Path $src 'ВыполнитьПослеОбновления\Ext') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $src 'ВыполнитьПослеОбновления.xml'), '<MetaDataObject><ExternalDataProcessor><Properties><Name>ВыполнитьПослеОбновления</Name></Properties></ExternalDataProcessor></MetaDataObject>', $utf8)
            [System.IO.File]::WriteAllText((Join-Path $src 'ВыполнитьПослеОбновления\Ext\ObjectModule.bsl'), 'Процедура А() КонецПроцедуры', $utf8)
            $journal = @(
                'Проверка перед обновлением (только чтение), сборка обработки 20261117.999999, 19.11.2026 18:00:00',
                '=== Перед обновлением: что изменит загрузка комплекта (только чтение) ===',
                '18:00:02 [ИНФО]     Кнопка «Создать настройки»: настройка будет создана',
                '18:00:02 [ВНИМАНИЕ] В регистре есть значения, которые очистит новый тип поля:',
                ((' ' * 20) + 'Документ.Пример: записей 3'),
                '18:00:03 [ОШИБКА]   Регистр: проверку выполнить не удалось')
            $fake = @{ precheck = @(@{ lines = $journal }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ProdPreCheck' -Fake $fake -Com (New-ComState)
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $text = $r.Output -join "`n"
            Check ($text -match 'ПРОВЕРКА erp_base ПЕРЕД ОБНОВЛЕНИЕМ') 'нет заголовка проверки'
            Check ($text -match 'настройка будет создана') 'журнала проверки нет на экране'
            Check ($text -match 'Документ\.Пример: записей 3') 'нет строки продолжения журнала'
            Check ($text -match 'ошибок 1, предупреждений 1, пропусков 0') 'нет итога «ошибок 1, предупреждений 1, пропусков 0»'
            # Обработку собирает конфигуратор temp; конфигуратор рабочей не открывается вообще.
            $builds = Get-Calls $r @('/LoadExternalDataProcessorOrReportFromFiles')
            Check ($builds.Count -eq 1 -and $builds[0].Line.Contains('fake\erp_temp_test')) ("сборок обработки самопроверки {0}, ждали одну конфигуратором temp" -f $builds.Count)
            Check (@($r.Calls | Where-Object { $_.Line.Contains('DESIGNER') -and $_.Line.Contains('fake\erp_base') }).Count -eq 0) 'проверка открывала конфигуратор рабочей'
            $epf = Join-Path $sb 'tools\ВыполнитьПослеОбновления.epf'
            Check (([System.IO.File]::ReadAllText($epf) -match '^FAKEEPF') -and (Test-Path -LiteralPath ($epf + '.source.txt'))) 'обработка самопроверки не собрана из поставки'
            Check ((Get-Calls $r @('ENTERPRISE', 'precheck', 'fake\erp_base')).Count -eq 1) 'клиент рабочей в режиме precheck не запускался'
            Check ((Get-Calls $r @('ENTERPRISE', 'selfcheck')).Count -eq 0) 'запускалась полная самопроверка'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0 -and (Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'проверка что-то загружала'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'проверка меняла блокировки или сеансы'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\precheck\precheck.txt')) 'нет журнала deploy\precheck\precheck.txt'
            $runDirs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}-\d{6}$' })
            Check ($runDirs.Count -eq 0) 'проверка создала папку запуска обновления'
            Check-OperationDispatch $sb 'prod-precheck' 'failed' @('ошибок 1', 'предупреждений 1', 'проверку выполнить не удалось')
            Reset-FakeState $sb
            $again = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ProdPreCheck' -Fake $fake -Com (New-ComState)
            Check-DeployCommon $again -LocksExpected $false
            Check ((Get-Calls $again @('/LoadExternalDataProcessorOrReportFromFiles')).Count -eq 0) 'вторая проверка снова собирала обработку'
            Check ((Get-Calls $again @('ENTERPRISE', 'precheck', 'fake\erp_base')).Count -eq 1) 'вторая проверка не запустила клиент рабочей'
            # Отпечаток исходников считают оба скрипта через единую функцию в common.ps1 (без дублей в run.ps1/deploy.ps1).
            $hashPattern = '(?s)function Get-ToolSourceHash \{.*?\n\}'
            $inCommon = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $sb 'common.ps1'), $utf8), $hashPattern).Value
            $runText = [System.IO.File]::ReadAllText((Join-Path $sb 'run.ps1'), $utf8)
            $deployText = [System.IO.File]::ReadAllText((Join-Path $sb 'deploy.ps1'), $utf8)
            Check ([bool]$inCommon -and $runText -match "common\.ps1" -and $deployText -match "common\.ps1" -and -not ($runText -match $hashPattern) -and -not ($deployText -match $hashPattern)) 'Get-ToolSourceHash должна жить в common.ps1 без копипаста в run.ps1/deploy.ps1'
        }
    },
    @{
        Name = 'deploy-prod-precheck-old-epf'
        Text = '«Проверка рабочей перед обновлением»: обработка режима не знает (отметки запуска нет) - до конца не ждёт, клиент снят, причина названа; в рабочей ничего не меняется'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['CanaryTimeoutSec'] = 5
            $sb = New-Sandbox $Name -Config $config
            $fake = @{ precheck = @(@{ nostart = $true }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ProdPreCheck' -Fake $fake -Com (New-ComState)
            Check (-not $r.TimedOut) ("не уложился в {0} с" -f $TimeoutSec)
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.ExitCode -eq 1) ("код возврата {0}, ждали 1" -f $r.ExitCode)
            $text = $r.Output -join "`n"
            Check ($text -match 'не начала проверку за 5 с') 'нет причины «не начала проверку»'
            Check ($text -match 'пересоберёт её из поставки') 'нет подсказки про сборку обработки'
            Check ($r.Seconds -lt 90) ("ждал зависший клиент: {0} с" -f $r.Seconds)
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'проверка меняла блокировки или сеансы'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\precheck\precheck.txt'))) 'журнал проверки появился, хотя проверки не было'
        }
    },
    @{
        Name = 'menu-prod-precheck'
        Text = 'меню гейта: «Проверка рабочей перед обновлением» запускает проверку рабочей и возвращается в меню по кнопке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Проверка рабочей перед обновлением' },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            # -cmatch: без учёта регистра под выражение подходит и итоговая строка «Проверка ... перед обновлением: ошибок ...».
            Check (@($r.Output | Where-Object { $_ -cmatch 'ПРОВЕРКА erp_base ПЕРЕД ОБНОВЛЕНИЕМ' }).Count -eq 1) 'проверка из меню не запустилась'
            Check (@($r.Output | Where-Object { $_ -match 'В базе ничего не изменено' }).Count -eq 1) 'нет итога проверки'
            Check ((Get-Calls $r @('ENTERPRISE', 'precheck', 'fake\erp_base')).Count -eq 1) 'клиент рабочей в режиме precheck не запускался'
        }
    },
    @{
        Name = 'deploy-prepare-apply'
        Text = 'обновление в два приёма: подготовка - копии и загрузка без блокировок, сеансов и обновления БД; «подготовленным» - без загрузки, БД обновлена, блокировки сняты, подготовки больше нет'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{PublishOperations=$true;RunFilesRepo='owner/ext';RunReportRepo='owner/reports'} # ** Хлебников С.Ю. 20261124
            New-Item -ItemType Directory -Path (Join-Path $sb 'fake-http') -Force | Out-Null
            $com = New-ComState -Sessions @(@{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'Пользователь'; host = 'pc1' })
            $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Prepare' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Подготовка обновления erp_base'; Item = '^Подготовить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $first -LocksExpected $false
            Check-DeployPipelineView $first @{ 'load-*'='done'; 'seal-prepared'='done' } -Absent @('sessions','apply-*','actions','article')
            Check ($first.ExitCode -eq 0) ("подготовка: код возврата {0}, ждали 0" -f $first.ExitCode)
            $preparedFile = Join-Path $sb 'deploy\prepared.json'
            Check (Test-Path -LiteralPath $preparedFile) 'подготовка не записала deploy\prepared.json'
            Check ((Get-Calls $first @('/DumpCfg', 'fake\erp_base', ([IO.Path]::Combine('before', 'erp_base_Адаптация_')))).Count -eq 1) 'подготовка не сняла резервную копию Адаптация'
            Check ((Get-Calls $first @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'подготовка не загрузила Адаптация в рабочую ровно один раз'
            Check ((Get-Calls $first @('/UpdateDBCfg')).Count -eq 0) 'подготовка обновила конфигурацию БД'
            Check (@($first.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'подготовка меняла блокировки или завершала сеансы'
            Check ($null -eq (Get-DeployRecord $sb)) 'подготовка записала deploy.json: в истории обновлений её быть не должно'
            if (-not (Test-Path -LiteralPath $preparedFile)) { return }
            $state = [System.IO.File]::ReadAllText($preparedFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check (-not [bool]$state.partial) 'подготовка записана как незаконченная'
            $item = @($state.extensions)[0]
            Check ($item.name -eq 'Адаптация' -and $item.backup -and (Test-Path -LiteralPath $item.backup)) ("в prepared.json нет резервной копии Адаптация: {0}" -f $item.backup)
            Check ($item.tempHash -eq 'h2' -and $item.prodHash -eq 'h1') ("хеш-суммы подготовки {0} / {1}, ждали h2 / h1" -f $item.tempHash, $item.prodHash)

            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ApplyPrepared' -Answers @(
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'В erp_base есть сеансы'; Item = 'Поставить блокировку' },
                @{ Kind = 'text'; Header = 'На сколько минут'; Text = '30' })
            Check-DeployCommon $r
            Check-DeployPipelineView $r @{ 'prepared-copies'='done'; 'apply-check'='done'; 'apply-????????????????????'='done' } -Absent @('load-*','take-*','seal-prepared')
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) '«подготовленным» что-то загружало'
            Check ((Get-Calls $r @('/DumpCfg', 'fake\erp_base')).Count -eq 0) '«подготовленным» снимало резервную копию: она сняла бы загруженную версию'
            Check ((Get-Calls $r @('/UpdateDBCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'конфигурация БД рабочей не обновлена'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 5$' }).Count -eq 1) 'сеанс рабочей не завершён'
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_base .*sessionsDenied=1' }).Count -gt 0) 'блокировку начала сеансов не ставили'
            Check (-not (Test-Path -LiteralPath $preparedFile)) 'после обновления подготовленным prepared.json остался'
            $record = Get-DeployRecord $sb
            if ($null -eq $record) { Check $false 'нет deploy.json'; return }
            Check ($record.mode -eq 'prepared' -and $record.outcome -eq 'updated') ("режим {0}, итог {1}, ждали prepared, updated" -f $record.mode, $record.outcome)
            Check ($record.preparedRun -eq $state.runId) ("подготовка в deploy.json {0}, ждали {1}" -f $record.preparedRun, $state.runId)
            # ** Хлебников С.Ю. 20261124 На GitHub должны различаться подготовка и фактическое применение.
            $gh = Get-FakeGh $sb
            $limit = (Get-Date).AddSeconds(35)
            $historyPath = 'operations/history-' + $record.runId + '/00000-release.json'
            do {
                Start-Sleep -Milliseconds 400
                $head = (Get-GhHead $gh 'gate-runs').Sha
                if ($head) { $tree = Get-GhFiles $gh $head; if ($tree.ContainsKey($historyPath)) { break } }
            } while ((Get-Date) -lt $limit)
            Check ($head -and $tree.ContainsKey($historyPath)) 'не опубликовано фактическое применение'
            if ($head -and $tree.ContainsKey($historyPath)) {
                $applied = $utf8.GetString((Get-GhBlob $gh $tree[$historyPath])) | ConvertFrom-Json
                Check ($applied.mode -eq 'prepared' -and $applied.outcome -eq 'updated') 'итог применения подменён подготовкой'
            }
            # ** Хлебников С.Ю. 20261124 конец
            $ext = @($record.extensions)
            Check ($ext.Count -eq 1 -and $ext[0].name -eq 'Адаптация') 'в deploy.json нет Адаптация'
            if ($ext.Count -eq 1) { Check ($ext[0].backup -and (Test-Path -LiteralPath (Join-Path $record.Dir $ext[0].backup))) ("резервной копии нет в папке запуска (откату нечем): {0}" -f $ext[0].backup) }
            Check-OperationDispatch $sb 'prepare' 'prepared' @('подготов', 'Адаптация')
            Check-OperationDispatch $sb 'apply-prepared' 'updated' @('блокиров', 'Адаптация')
        }
    },
    @{
        Name = 'deploy-prepared-processings-none'
        Text = '«обновить подготовленным», а обработки temp и рабочей различаются: в вопросе ничего не отмечено и пустой выбор разрешён; Enter без отметок - расширение обновлено, ни одна обработка не записана'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{PublishOperations=$true; RunFilesRepo='owner/ext'} # ** Хлебников С.Ю. 20261124
            $pass = Join-Path $sb 'secrets\github.txt'
            [IO.File]::Move($pass, $pass + '.offline') # проверяем локальные события до отправки
            $com = New-ComState -TempProcessings @((New-PrintProcessing '2' $printNew)) -ProdProcessings @((New-PrintProcessing '1' $printOld))
            $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Prepare' -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Подготовка обновления erp_base'; Item = '^Подготовить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $first -LocksExpected $false
            Check ($first.ExitCode -eq 0) ("подготовка: код возврата {0}, ждали 0" -f $first.ExitCode)
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\prepared.json')) 'подготовка не записала deploy\prepared.json'
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            # ** Хлебников С.Ю. 20261124 Сверяем возврат к выбору обработок и ошибку подтверждения на том же комплекте.
            $spool = Join-Path $sb 'deploy\operations'
            $emptyPick = @{ Kind='many'; Header='Какие внешние обработки записать'; Indexes=@() }
            foreach ($attempt in @(
                @{ answer=@{ Kind='text'; Header='Это рабочая база'; Cancel=$true }; status='cancelled'; code=0 },
                @{ answer=@{ Kind='text'; Header='Это рабочая база'; Text='другая база' }; status='failed'; code=1 }
            )) {
                $beforeOps = @(Get-ChildItem -LiteralPath $spool -Directory | ForEach-Object Name)
                $stopped = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ApplyPrepared' -Com $com -Answers @($emptyPick, $deployRiskAnswer, $attempt.answer)
                Check ($stopped.ExitCode -eq $attempt.code) ('неверный код при ' + $attempt.status)
                Check ((Get-Calls $stopped @('/UpdateDBCfg')).Count -eq 0) 'до подтверждения обновили БД'
                Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\prepared.json')) 'при выходе утрачена подготовка'
                $newOp = @(Get-ChildItem -LiteralPath $spool -Directory | Where-Object { $_.Name -notlike 'history-*' -and $_.Name -notin $beforeOps })
                Check ($newOp.Count -eq 1) 'нет отдельного журнала попытки'
                if ($newOp.Count -eq 1) {
                    $end = Get-ChildItem -LiteralPath $newOp[0].FullName -Filter '*-finish.json' | Select-Object -First 1
                    $finish = [IO.File]::ReadAllText($end.FullName) | ConvertFrom-Json
                    Check ($finish.status -eq $attempt.status -and $finish.exitCode -eq $attempt.code) ('статус в GitHub и код запуска разошлись: ' + $attempt.status)
                }
                Reset-FakeState $sb
            }
            # ** Хлебников С.Ю. 20261124 конец
            # Пустой выбор обработок: Enter без отметок.
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ApplyPrepared' -Com $com -Answers @(
                @{ Kind = 'many'; Header = 'Какие внешние обработки записать'; Indexes = @() },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0: {1}" -f $r.ExitCode, (($r.Output | Select-Object -Last 3) -join ' | '))
            $asked = @(foreach ($line in @($r.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $uiEvent = $null
                    try { $uiEvent = $line.Substring(5) | ConvertFrom-Json } catch { $uiEvent = $null }
                    if ($null -ne $uiEvent -and [string]$uiEvent.kind -eq 'many' -and ([string]$uiEvent.header).StartsWith('Какие внешние обработки записать')) { $uiEvent }
                })
            Check ($asked.Count -eq 1) ("вопрос об обработках задан {0} раз, ждали 1" -f $asked.Count)
            if ($asked.Count -eq 1) {
                Check (@($asked[0].preselected).Count -eq 0) 'в режиме «подготовленным» обработки отмечены заранее: подготовка их не касалась'
                Check ($null -ne $asked[0].PSObject.Properties['allowEmpty'] -and [bool]$asked[0].allowEmpty) 'вопрос об обработках не разрешает пустой выбор (allowEmpty)'
            }
            Check ((Get-Calls $r @('/UpdateDBCfg', '-Extension Адаптация', 'fake\erp_base')).Count -eq 1) 'конфигурация БД рабочей не обновлена'
            Check ((Get-Calls $r @('regepf')).Count -eq 0) 'при пустом выборе обработка записывалась в рабочую'
            Check (@($r.Output | Where-Object { $_ -match 'не отмечено ни одной - не трогаю' }).Count -eq 1) 'не сказано, что обработки не тронуты'
            $record = Get-DeployRecord $sb
            if ($null -eq $record) { Check $false 'нет deploy.json'; return }
            Check ($record.mode -eq 'prepared' -and $record.outcome -eq 'updated') ("режим {0}, итог {1}, ждали prepared, updated" -f $record.mode, $record.outcome)
            Check (@($record.extensions).Count -eq 1 -and @($record.extensions)[0].name -eq 'Адаптация') 'в deploy.json нет Адаптация'
            Check (@($record.processings).Count -eq 0) ("в deploy.json записаны обработки: {0}" -f (@($record.processings | ForEach-Object { $_.name }) -join ', '))
        }
    },
    @{
        Name = 'deploy-prepare-guard-cancel'
        Text = 'пока есть подготовка, одним проходом не обновляем; temp изменили - «подготовленным» переспрашивает; отмена подготовки грузит резервную копию без обновления БД и блокировок'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Prepare' -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Подготовка обновления erp_base'; Item = '^Подготовить все' },
                $deployRiskAnswer, $deployNameAnswer)
            Check ($first.ExitCode -eq 0) ("подготовка: код возврата {0}, ждали 0" -f $first.ExitCode)
            $preparedFile = Join-Path $sb 'deploy\prepared.json'
            if (-not (Test-Path -LiteralPath $preparedFile)) { Check $false 'подготовка не записала deploy\prepared.json'; return }

            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $single = Invoke-Script -Sandbox $sb -Script 'deploy.ps1'
            Check ($single.ExitCode -eq 1) ("один проход при подготовке: код возврата {0}, ждали 1" -f $single.ExitCode)
            Check (@($single.Output | Where-Object { $_ -match '^Остановлено: Обновление одним проходом сейчас нельзя' }).Count -eq 1) 'один проход не объяснил, что мешает подготовка'
            Check ($single.Unexpected.Count -eq 0) ("один проход задал вопросы: " + ($single.Unexpected -join ' | '))
            Check ((Get-Calls $single @('fake\erp_base', '/DumpCfg')).Count -eq 0 -and (Get-Calls $single @('fake\erp_base', '/LoadCfg')).Count -eq 0) 'один проход при подготовке трогал рабочую'

            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $changed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ApplyPrepared' -Com (New-ComState -TempHash 'h3') -Answers @(
                @{ Kind = 'confirm'; Header = 'после подготовки изменено'; Yes = $false })
            Check ($changed.ExitCode -eq 0) ("отказ обновлять подготовленным: код возврата {0}, ждали 0" -f $changed.ExitCode)
            Check ($changed.Unexpected.Count -eq 0 -and $changed.UnusedAnswers -eq 0) 'temp изменён после подготовки, а вопроса не было'
            Check ((Get-Calls $changed @('/UpdateDBCfg')).Count -eq 0) 'после отказа конфигурация БД обновлена'
            Check (Test-Path -LiteralPath $preparedFile) 'после отказа подготовка пропала'

            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CancelPrepared' -Answers @(
                @{ Kind = 'confirm'; Header = 'Вернуть расширения erp_base к применённым версиям'; Yes = $true })
            Check-DeployCommon $r -LocksExpected $false
            Check-DeployPipelineView $r @{ 'confirm-cancel'='done'; 'undo-prepared'='done' } -Absent @('load-*','apply-*','sessions') -Confirmation 'Вернуть расширения'
            Check ($r.ExitCode -eq 0) ("отмена подготовки: код возврата {0}, ждали 0" -f $r.ExitCode)
            $loads = (Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base'))
            Check ($loads.Count -eq 1) ("отмена: загрузок Адаптация в рабочую {0}, ждали 1 (резервная копия)" -f $loads.Count)
            if ($loads.Count -eq 1) { Check ($loads[0].Line.Contains([IO.Path]::Combine('before', 'erp_base_Адаптация_'))) 'отмена грузила не резервную копию' }
            Check ((Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'отмена подготовки обновила конфигурацию БД'
            Check ((Get-Calls $r @('/DeleteCfg')).Count -eq 0) 'отмена подготовки удаляла расширение'
            Check (@($r.ComLog | Where-Object { $_ -match '\tUpdateInfoBase |\tTerminateSession ' }).Count -eq 0) 'подготовка или её отмена меняли блокировки или завершали сеансы'
            Check (-not (Test-Path -LiteralPath $preparedFile)) 'после отмены prepared.json остался'
        }
    },
    @{
        Name = 'menu-prod-prepare'
        Text = 'меню гейта: перед выбранным действием - событие reset для ci.exe (шаги и вердикт прошлого прогона убираются); «Подготовить обновление рабочей» ведёт подготовку и возвращается в меню; там появляются «Обновить рабочую подготовленным» и «Отменить подготовку»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Подготовить обновление рабочей' },
                @{ Kind = 'one'; Header = 'Подготовка обновления erp_base'; Item = '^Подготовить все' },
                $deployRiskAnswer, $deployNameAnswer,
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Отменить подготовку рабочей' },
                @{ Kind = 'confirm'; Header = 'Вернуть расширения erp_base к применённым версиям'; Yes = $true },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            Check (@($r.Output | Where-Object { $_ -match '^Остановлено: |ParserError' }).Count -eq 0) 'скрипт упал'
            # Пункты меню - в вопросах «@@ui:»: после подготовки второе меню предлагает обновить подготовленным.
            $menus = @(foreach ($line in @($r.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $uiEvent = $null
                    try { $uiEvent = $line.Substring(5) | ConvertFrom-Json } catch { $uiEvent = $null }
                    if ($null -ne $uiEvent -and [string]$uiEvent.kind -eq 'one' -and ([string]$uiEvent.header).StartsWith('Гейт расширений')) { , @($uiEvent.items | ForEach-Object { [string]$_ }) }
                })
            Check ($menus.Count -eq 3) ("меню гейта показано {0} раз, ждали 3" -f $menus.Count)
            $menuHints = @(foreach ($line in @($r.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $uiEvent = $null
                    try { $uiEvent = $line.Substring(5) | ConvertFrom-Json } catch { $uiEvent = $null }
                    if ($null -ne $uiEvent -and [string]$uiEvent.kind -eq 'one' -and ([string]$uiEvent.header).StartsWith('Гейт расширений')) {
                        if (@($uiEvent.PSObject.Properties | ForEach-Object { $_.Name }) -contains 'hints') { , @($uiEvent.hints | ForEach-Object { [string]$_ }) } else { , @() }
                    }
                })
            Check ($menuHints.Count -eq 3) ("пояснений к меню {0}, ждали 3" -f $menuHints.Count)
            # Перед каждым выбранным действием меню просит ci.exe убрать шаги и вердикт прошлого (событие reset);
            # «Выход» - без него. Здесь действий два: подготовка и её отмена.
            $resets = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_ -match '"kind"\s*:\s*"reset"' })
            Check ($resets.Count -eq 2) ("событий reset для ci.exe {0}, ждали 2 (по одному на выбранное действие меню)" -f $resets.Count)
            if ($menus.Count -eq 3) {
                Check (@($menus[0] | Where-Object { $_.StartsWith('Обновить рабочую подготовленным') }).Count -eq 0) 'до подготовки меню предлагает обновить подготовленным'
                Check (@($menus[1] | Where-Object { $_ -eq 'Обновить рабочую подготовленным' }).Count -eq 1) 'после подготовки в меню нет «Обновить рабочую подготовленным»'
                # Подписи пунктов не меняются: что подготовлено и что подготовка будет заново - в пояснениях (hints).
                Check (@($menus[1] | Where-Object { $_ -eq 'Подготовить обновление рабочей' }).Count -eq 1) 'после подготовки в меню нет «Подготовить обновление рабочей»'
                Check (@($menuHints[1] | Where-Object { $_.StartsWith('Адаптация') -and $_.Contains('подготовлено') }).Count -eq 1) ('после подготовки в пояснениях нет состава и времени подготовки: ' + (@($menuHints[1] | Where-Object { $_ }) -join ' | '))
                Check (@($menuHints[1] | Where-Object { $_.StartsWith('заново') }).Count -eq 1) 'после подготовки у «Подготовить обновление рабочей» нет пояснения «заново»'
                Check (@($menuHints[0] | Where-Object { $_.StartsWith('заново') }).Count -eq 0) 'до подготовки у «Подготовить обновление рабочей» пояснение «заново»'
                Check (@($menus[2] | Where-Object { $_.StartsWith('Обновить рабочую подготовленным') }).Count -eq 0) 'после отмены подготовки меню предлагает обновить подготовленным'
            }
            Check ((Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'подготовка и отмена из меню обновили конфигурацию БД'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\prepared.json'))) 'после отмены из меню prepared.json остался'
        }
    },
    @{
        Name = 'deploy-compare-extensions'
        Text = '«Сравнить расширения»: одинаковые - по COM без выгрузки, отличающиеся - выгрузка обеих баз и разница по процедурам; в базах ничего не меняется'
        Run = {
            param($Name)
            $sb = New-ReportingDeploySandbox $Name
            $oldModule = "Процедура Старая() Экспорт`r`nКонецПроцедуры"
            $newModule = $oldModule + "`r`n`r`nПроцедура НоваяПроцедура() Экспорт`r`nКонецПроцедуры"
            $fake = @{ dumps = @{
                    'Адаптация@erp_temp_test' = @{ 'CommonModules/Тест/Ext/Module.bsl' = $newModule }
                    'Адаптация@erp_base' = @{ 'CommonModules/Тест/Ext/Module.bsl' = $oldModule } } }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CompareExtensions' -Fake $fake -Com (New-ComState)
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $text = $r.Output -join "`n"
            Check ($text -match 'Доработки: одинаковые') 'одинаковые Доработки не показаны одинаковыми'
            Check ($text -match '\+ НоваяПроцедура') 'нет новой процедуры в разнице Адаптация'
            Check ((Get-Calls $r @('/DumpConfigToFiles', '-Extension Доработки')).Count -eq 0) 'одинаковые Доработки выгружались'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0 -and (Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'сравнение что-то загружало'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\compare-ext\compare.html')) 'нет compare.html'
            Check-OperationDispatch $sb 'compare-extensions' 'completed' @('НоваяПроцедура', 'Адаптация')
        }
    },
    # ** Хлебников С.Ю. 20261124 Дата замены привязана к хешу, время правки карточки служит подсказкой.
    @{
        Name = 'deploy-pull-processing-dates'
        Text = 'Рабочая → inbox: исходный файл, ссылка, SHA-256 и даты из журнала'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $ref = '11111111-2222-3333-4444-555555555555'
            $prod = New-PrintProcessing '1' 'prod'
            $temp = New-PrintProcessing '99' 'temp'
            $prod.ref = $ref; $temp.ref = $ref
            $state = New-ComState -TempProcessings @($temp) -ProdProcessings @($prod)
            $hasher = [Security.Cryptography.SHA256]::Create()
            $oldHash = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes('temp'))).Replace('-','').ToLowerInvariant()
            $newHash = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes('prod'))).Replace('-','').ToLowerInvariant()
            $hasher.Dispose()
            $state.bases.erp_base.processingEvents = @(@{ref=$ref; at='2026-11-23T15:00:00'; event='Gate.ProcessingFileChanged'; comment=$newHash})
            $state.bases.erp_temp_test.processingEvents = @(@{ref=$ref; at='2026-11-22T10:00:00'; event='Gate.ProcessingFileChanged'; comment=$oldHash})
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-PullProcessings' -Com $state -Answers @(
                @{ Kind='many'; Header='Какие обработки'; Indexes=@(0) })
            Check ($r.ExitCode -eq 0) ('перенос в inbox: ' + ($r.Output -join ' '))
            $question = @($r.Output | Where-Object { $_ -like '@@ui:*Какие обработки*' } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })[0]
            Check (@($question.preselected).Count -eq 1 -and $question.preselected[0] -eq 0) 'свежий файл рабочей не предложен'
            Check ($question.items[0] -match '2026-11-23 15:00:00.*2026-11-22 10:00:00') 'нет обеих подтверждённых дат'
            $proof = @(Get-ChildItem -LiteralPath (Join-Path $sb 'inbox') -Filter '*.gate.json' -Recurse)
            Check ($proof.Count -eq 1) 'нет адресной поставки'
            $json = [IO.File]::ReadAllText($proof[0].FullName) | ConvertFrom-Json
            Check ($json.ref -eq $ref -and $json.sha256 -eq $newHash -and $json.expectedTargetHash -eq $oldHash) 'утеряна привязка к файлам и карточке'
            Check ((Get-Calls $r @('ENTERPRISE','regepf')).Count -eq 0) 'сравнение меняло базу'
            $state.bases.erp_base.processingEvents += @{ref=$ref; at='2026-11-24T12:00:00'; event='_$Data$_.Update'; comment=''}
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-PullProcessings' -Com $state -Answers @(
                @{ Kind='many'; Header='Какие обработки'; Indexes=@() })
            $q = @($r.Output | Where-Object { $_ -like '@@ui:*Какие обработки*' } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })[0]
            Check (@($q.preselected).Count -eq 0 -and $q.items[0] -match '2026-11-24 12:00:00 \(карточка, ЖР\)') 'правка карточки ошибочно стала датой файла'
        }
    },
    # ** Хлебников С.Ю. 20261124 конец
    @{
        Name = 'deploy-compare-processings'
        Text = '«Сравнить внешние обработки»: отличающаяся обработка - версии и разница по модулю; в базах ничего не меняется'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -TempProcessings @((New-PrintProcessing '2' $printNew)) -ProdProcessings @((New-PrintProcessing '1' $printOld))
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CompareProcessings' -Com $com
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $text = $r.Output -join "`n"
            Check ($text -match 'Печать \[.+?\] \(Печать актов\): отличается, temp дата неизвестна, рабочая дата неизвестна') 'нет строки об отличающейся обработке'
            Check ($text -match '\+ НоваяПроцедура') 'нет новой процедуры в разнице обработки'
            Check ((Get-Calls $r @('ENTERPRISE', 'regepf')).Count -eq 0) 'сравнение записывало обработку'
        }
    },
    @{
        Name = 'menu-result-wait'
        Text = 'меню гейта: после «Показать состояние баз» меню не открывается само - сначала кнопка «Вернуться в меню»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $r = Invoke-Script -Sandbox $sb -Com (New-ComState) -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Показать состояние баз' },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            $order = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and ($_.Contains('Гейт расширений') -or $_.Contains('Посмотрел')) } | ForEach-Object { if ($_.Contains('Посмотрел')) { 'ждать' } else { 'меню' } })
            Check (($order -join ',') -eq 'меню,ждать,меню') ("порядок: {0}, ждали меню,ждать,меню" -f ($order -join ','))
            $stateLine = [array]::IndexOf(@($r.Output), @($r.Output | Where-Object { $_ -match 'СОСТОЯНИЕ БАЗ' } | Select-Object -First 1)[0])
            $waitLine = [array]::IndexOf(@($r.Output), @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Посмотрел') } | Select-Object -First 1)[0])
            Check ($stateLine -ge 0 -and $waitLine -gt $stateLine) 'кнопка «Вернуться в меню» не после вывода состояния'
        }
    },
    @{
        Name = 'menu-groups'
        Text = 'меню гейта: пункты по группам (заголовок - у первого пункта группы), у пункта своя клавиша, и она не меняется, когда появляется условный пункт («Прогон с обновлением из inbox»); подписи постоянные, переменное - в пояснениях (hints)'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            # Вопрос меню из вывода скрипта: пункты, заголовки групп и клавиши.
            $getMenu = {
                param($Result)
                foreach ($line in @($Result.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                    $uiEvent = $null
                    try { $uiEvent = $line.Substring(5) | ConvertFrom-Json } catch { $uiEvent = $null }
                    if ($null -ne $uiEvent -and [string]$uiEvent.kind -eq 'one' -and ([string]$uiEvent.header).StartsWith('Гейт расширений')) { return $uiEvent }
                }
                return $null
            }
            $keyOf = {
                param($Menu, [string]$Pattern)
                $labels = @($Menu.items | ForEach-Object { [string]$_ })
                $keys = @($Menu.keys | ForEach-Object { [string]$_ })
                for ($i = 0; $i -lt $labels.Count; $i++) { if ($labels[$i] -match $Pattern) { return $keys[$i] } }
                return ''
            }
            $r = Invoke-Script -Sandbox $sb -Answers @(@{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            Check (@($r.Output | Where-Object { $_ -match '^Остановлено: |ParserError' }).Count -eq 0) ('скрипт упал: ' + ((@($r.Output | Where-Object { $_ -match '^Остановлено: ' }) | Select-Object -First 1) -join ''))
            $menu = & $getMenu $r
            Check ($null -ne $menu) 'вопроса меню гейта нет'
            if ($null -ne $menu) {
                $labels = @($menu.items | ForEach-Object { [string]$_ })
                $names = @($menu.PSObject.Properties | ForEach-Object { $_.Name })
                Check (($names -contains 'sections') -and ($names -contains 'keys')) 'в вопросе меню нет заголовков групп или клавиш'
                if (($names -contains 'sections') -and ($names -contains 'keys')) {
                    $sections = @($menu.sections | ForEach-Object { [string]$_ })
                    $keys = @($menu.keys | ForEach-Object { [string]$_ })
                    Check ($sections.Count -eq $labels.Count -and $keys.Count -eq $labels.Count) ("пунктов {0}, заголовков {1}, клавиш {2} - должно быть поровну" -f $labels.Count, $sections.Count, $keys.Count)
                    Check ((@($sections | Where-Object { $_ }) -join ' | ') -eq 'Тестовая база | Рабочая база | Сравнить и забрать | Гейт') ("группы: {0}" -f (@($sections | Where-Object { $_ }) -join ' | '))
                    Check ($sections.Count -gt 0 -and [bool]$sections[0]) 'у первого пункта меню нет заголовка группы'
                    Check (@($keys | Sort-Object -Unique).Count -eq $keys.Count) ("клавиши повторяются: {0}" -f ($keys -join ''))
                    Check (@($keys | Where-Object { $_ -notmatch '^[1-9a-z]$' }).Count -eq 0) ("клавиши не из 1-9, a-z: {0}" -f ($keys -join ' '))
                    Check ($labels[$labels.Count - 1] -eq 'Выход') ("последний пункт - «{0}», ждали «Выход»" -f $labels[$labels.Count - 1])
                    Check ((& $keyOf $menu '^Прогон на том, что есть в базе$') -eq '2') ("«Прогон на том, что есть в базе»: клавиша «{0}», ждали «2»" -f (& $keyOf $menu '^Прогон на том, что есть в базе$'))
                    Check ((& $keyOf $menu '^Обновить рабочую базу$') -eq 'd') ("«Обновить рабочую базу»: клавиша «{0}», ждали «d»" -f (& $keyOf $menu '^Обновить рабочую базу$'))
                    Check ((& $keyOf $menu '^Откатить изменения выпуска$') -eq 'e') ("«Откатить изменения выпуска»: клавиша «{0}», ждали «e»" -f (& $keyOf $menu '^Откатить изменения выпуска$'))
                    Check ((& $keyOf $menu '^Настройки гейта$') -eq 'l') ("«Настройки гейта»: клавиша «{0}», ждали «l»" -f (& $keyOf $menu '^Настройки гейта$'))
                    Check ((& $keyOf $menu '^Прогон с обновлением из inbox') -eq '') 'в пустом inbox есть пункт «Прогон с обновлением из inbox»'
                    # Подписи постоянные: без чисел, имён баз и версий; переменное и подробности - в пояснениях.
                    Check (@($labels | Where-Object { $_ -match '\d|\(|:' -and $_ -ne 'Проверка внешнего соединения (COM)' }).Count -eq 0) ("в подписях пунктов есть переменное или пояснение: {0}" -f (@($labels | Where-Object { $_ -match '\d|\(|:' -and $_ -ne 'Проверка внешнего соединения (COM)' }) -join ' | '))
                    Check ($names -contains 'hints') 'в вопросе меню нет пояснений (hints)'
                    if ($names -contains 'hints') {
                        $hints = @($menu.hints | ForEach-Object { [string]$_ })
                        Check ($hints.Count -eq $labels.Count) ("пунктов {0}, пояснений {1} - должно быть поровну" -f $labels.Count, $hints.Count)
                        if ($hints.Count -eq $labels.Count) {
                            Check ($hints[[array]::IndexOf($labels, 'Показать состояние баз')] -eq 'блокировки и сеансы') 'у «Показать состояние баз» не то пояснение'
                            Check ($hints[[array]::IndexOf($labels, 'Выход')] -eq '') 'у «Выход» есть пояснение'
                        }
                    }
                    # Группа «Рабочая база» идёт раньше «Сравнить и забрать»: проверка перед обновлением - выше сравнения.
                    $precheckAt = [array]::IndexOf($labels, @($labels | Where-Object { $_ -match '^Проверка рабочей перед обновлением' } | Select-Object -First 1)[0])
                    $compareAt = [array]::IndexOf($labels, @($labels | Where-Object { $_ -match '^Сравнить расширения' } | Select-Object -First 1)[0])
                    Check ($precheckAt -ge 0 -and $compareAt -gt $precheckAt) ("порядок: проверка рабочей {0}, сравнение {1}" -f $precheckAt, $compareAt)
                    if ($precheckAt -ge 0 -and $compareAt -ge 0) {
                        Check ($sections[$precheckAt] -eq 'Рабочая база') 'группа «Рабочая база» начинается не с проверки перед обновлением'
                        Check ($sections[$compareAt] -eq 'Сравнить и забрать') 'группа «Сравнить и забрать» начинается не со сравнения расширений'
                    }
                }
            }
            Check ((& $keyOf $menu '^Продолжить обновление') -eq '') 'меню предлагает продолжить при отсутствии выпуска'
            # В inbox появилось обновление: новый пункт - первым, со своей клавишей «1», остальные клавиши те же.
            $null = Add-InboxFile $sb $cfeName
            $k = Invoke-Script -Sandbox $sb -Answers @(@{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($k.Unexpected.Count -eq 0) ("с обновлением в inbox: неожиданные вопросы: " + ($k.Unexpected -join ' | '))
            $menuKit = & $getMenu $k
            Check ($null -ne $menuKit) 'с обновлением в inbox: вопроса меню гейта нет'
            $kitNames = @()
            if ($null -ne $menuKit) { $kitNames = @($menuKit.PSObject.Properties | ForEach-Object { $_.Name }) }
            Check (($kitNames -contains 'keys') -and ($kitNames -contains 'hints')) 'с обновлением в inbox: в вопросе меню нет клавиш или пояснений'
            if (($kitNames -contains 'keys') -and ($kitNames -contains 'hints')) {
                Check ((& $keyOf $menuKit '^Прогон с обновлением из inbox') -eq '1') ("«Прогон с обновлением из inbox»: клавиша «{0}», ждали «1»" -f (& $keyOf $menuKit '^Прогон с обновлением из inbox'))
                Check ([string]@($menuKit.items)[0] -eq 'Прогон с обновлением из inbox') ("первый пункт - «{0}»" -f [string]@($menuKit.items)[0])
                Check ([string]@($menuKit.hints)[0] -eq 'обновлений в inbox: 1') ("пояснение первого пункта - «{0}», ждали «обновлений в inbox: 1»" -f [string]@($menuKit.hints)[0])
                Check ([string]@($menuKit.sections)[0] -eq 'Тестовая база') 'заголовок группы не у первого показанного пункта'
                Check ((& $keyOf $menuKit '^Прогон на том, что есть в базе$') -eq '2') 'клавиша «Прогон на том, что есть в базе» сдвинулась, когда появился пункт inbox'
                Check ((& $keyOf $menuKit '^Обновить рабочую базу$') -eq 'd') 'клавиша «Обновить рабочую базу» сдвинулась, когда появился пункт inbox'
            }
        }
    },
    @{
        Name = 'deploy-designer-busy-retry'
        Text = 'deploy: конфигуратор рабочей занят на выгрузке - вопрос, «закрыть отсюда» завершает только конфигуратор рабочей, выгрузка повторяется'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $busy = 'Ошибка блокировки информационной базы для конфигурирования. С этой информационной базой уже работает конфигуратор: компьютер: pc9, сеанс: 9'
            $fake = @{ designer = @(@{ match = @('/DumpConfigToFiles', 'erp_base'); exit = 1; log = $busy; times = 1 }) }
            $com = New-ComState -Sessions @(@{ id = 9; base = 'erp_base'; app = 'Designer'; user = 'Разработчик'; host = 'pc9' }, @{ id = 10; base = 'erp_temp_test'; app = 'Designer'; user = 'Тест'; host = 'pc2' })
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CompareExtensions' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Открыт конфигуратор erp_base'; Item = '^Закрыть отсюда' })
            Check-DeployCommon $r -LocksExpected $false
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 9$' }).Count -eq 1) 'конфигуратор рабочей не закрыт'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 10$' }).Count -eq 0) 'закрыт конфигуратор temp, хотя занята рабочая'
            Check ((Get-Calls $r @('/DumpConfigToFiles', 'erp_base', '-Extension Адаптация')).Count -eq 2) 'выгрузка рабочей не повторилась'
            Check (@($r.Output | Where-Object { $_ -match 'НЕ СРАВНИЛИСЬ' }).Count -eq 0) 'после закрытия конфигуратора сравнение всё равно не прошло'
        }
    },
    # ** Хлебников С.Ю. 20261124 Более свежая рабочая версия, неоднозначная карточка и окно площадки.
    @{
        Name = 'deploy-vendor-processing'
        Text = 'файл поставщика обновляется по числовой версии, сохраняется более новая версия и учитывается окно площадки'
        Run = {
            param($Name)
            $module = New-ContractDeployModule
            $sb = New-Sandbox $Name -Config @{ DeployDeniedFrom = 2; DeployDeniedTo = 22 }
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), '@{DeployDeniedFrom=6; DeployDeniedTo=22; DeployWindowFromSite=$true}', $utf8Bom)
            & $module {
                param($Root)
                function Write-Line { param($Text, $Color) }
                $vendorProcessings = @('Образец')
                $retainedVendorProcessings = @{}
                $candidate = [pscustomobject]@{ ObjName='Образец'; Ref='00000000-0000-0000-0000-000000000001'; FileUpdatedAt=''; CardUpdatedAt=''; Version='4.9.1'; Title='Образец'; File='Образец.epf'; Hash='a' }
                $live = [pscustomobject]@{ ObjName='Образец'; Ref='00000000-0000-0000-0000-000000000001'; FileUpdatedAt=''; CardUpdatedAt=''; Version='4.10'; Title='Образец'; File='Образец.epf'; Hash='b' }
                $temp = @{Items=@($candidate)}
                $prod = @{Items=@($live)}
                if ((Compare-Processings $temp $prod).Count -ne 0) { throw 'план понижает рабочую версию' }
                $live.Version = '4.9.1.0'
                if ((Compare-Processings $temp $prod).Count -ne 1) { throw 'пропущен другой файл той же версии' }
                $live.Version = '4.8'
                if ((Compare-Processings $temp $prod)[0].TempHash -ne 'a') { throw 'утерян хеш оригинала' }
                $live.Version = 'версия неизвестна'
                $reason = ''
                try { $null = Compare-Processings $temp $prod } catch { $reason = $_.Exception.Message }
                if ($reason -notlike '*не удалось сравнить*') { throw 'неизвестная версия разрешена' }
                $prod.Items = @($live,$live)
                $reason = ''
                try { $null = Compare-Processings $temp $prod } catch { $reason = $_.Exception.Message }
                if ($reason -notlike '*несколько карточек*') { throw 'неоднозначная карточка разрешена' }
                # Проверяем пакет для настоящего клиента. Старая обработка не увидит обычного file=.
                function Get-BaseInfo { }
                function Get-Setting($Map,$Key,$Default) { if ($Map.ContainsKey($Key)) { return $Map[$Key] }; return $Default }
                function Invoke-ProdClient { param($Epf,$Parameter,$DoneFile,$TimeoutSec,$Title)
                    if ($Parameter -notmatch ';guardfile=4\.8\|([^;]+)' -or $Parameter -match ';file=') { throw 'регистрация без защиты' }
                    if ([IO.File]::ReadAllText($Matches[1]) -cne 'AQID') { throw 'исходные байты изменились' }
                    return @{Done=$true;Seconds=1}
                }
                $file = Join-Path $Root 'Образец.epf'
                [IO.File]::WriteAllBytes($file,[byte[]](1,2,3))
                $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
                $out = Join-Path $Root 'guarded'
                $null = Invoke-ProdProcessing -Mode regepf -OutDir $out -File $file -Name 'Образец.epf' -GuardVersion '4.8' -ExpectedHash $hash
                $reason = ''
                try { $null = Invoke-ProdProcessing -Mode regepf -OutDir $out -File $file -Name 'Образец.epf' -GuardVersion '4.8' -ExpectedHash ('0'*64) } catch { $reason = $_.Exception.Message }
                if ($reason -notlike '*файл изменился*') { throw 'подмена файла поставщика разрешена' }
                $configPath = Join-Path $Root 'config.psd1'
                $profile = Read-DeployConfig
                $deniedFrom = $profile.DeployDeniedFrom
                $deniedTo = $profile.DeployDeniedTo
                if ((Test-DeployHourDenied ([datetime]'2026-11-24 05:59')) -or
                    -not (Test-DeployHourDenied ([datetime]'2026-11-24 06:00')) -or
                    -not (Test-DeployHourDenied ([datetime]'2026-11-24 21:59')) -or
                    (Test-DeployHourDenied ([datetime]'2026-11-24 22:00'))) { throw 'ошибка границ окна' }
                [IO.File]::WriteAllText((Join-Path $Root 'config.site.psd1'), '@{DeployDeniedFrom=0; DeployDeniedTo=0; DeployWindowFromSite=$true}')
                $profile = Read-DeployConfig
                $deniedFrom = $profile.DeployDeniedFrom
                $deniedTo = $profile.DeployDeniedTo
                foreach ($hour in 0..23) {
                    if (Test-DeployHourDenied ([datetime]::Today.AddHours($hour))) { throw 'установленный профиль запрещает выпуск по часам' }
                }
            } $sb
        }
    },
    # ** Хлебников С.Ю. 20261124 конец
    @{
        Name = 'deploy-epf-only'
        Text = 'только внешние обработки: новая обработка записана, блокировок нет, чужая блокировка регламентных заданий не снята'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -TempHash 'h1' -TempProcessings @((New-PrintProcessing '1' $printNew)) -ProdJobsDenied $true
            $fake = @{ regepf = @(@{ status = 'done'; isnew = '1'; ref = '11111111-0000-0000-0000-000000000009'; objversion = '1' }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = 'только внешние обработки' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r -LocksExpected $false
            Check-DeployDowntime $r (Get-DeployRecord $sb)
            Check-DeployPipelineView $r @{ 'processing-*'='done'; 'release-record'='done' } -Absent @('sessions','load-*','apply-*','canary-*','mirror')
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            Check (@($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase|TerminateSession' }).Count -eq 0) 'при «только обработки» трогали свойства или сеансы рабочей'
            if ($null -ne $r.ComState) { Check ([bool]$r.ComState.bases.erp_base.scheduledJobsDenied) 'снята чужая блокировка регламентных заданий' }
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'при «только обработки» грузились расширения'
            Check ((Get-Calls $r @('/UpdateDBCfg')).Count -eq 0) 'при «только обработки» обновлялась конфигурация БД'
            $record = Get-DeployRecord $sb
            if ($null -ne $record) {
                Check ($record.mode -eq 'epf') ("режим {0}, ждали epf" -f $record.mode)
                $proc = @($record.processings)
                Check ($proc.Count -eq 1 -and $proc[0].isNew -eq 'yes' -and $proc[0].ref) 'в deploy.json нет новой обработки со ссылкой'
            }
            else { Check $false 'нет deploy.json' }
        }
    },
    @{
        Name = 'deploy-rollback-last'
        Text = 'откат последних изменений: резервная копия расширения и прежняя версия обработки обратно, в temp не тянем'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $deployConfig
            $com = New-ComState -TempProcessings @((New-PrintProcessing '2' $printNew)) -ProdProcessings @((New-PrintProcessing '1' $printOld))
            $empty = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Rollback' -Com $com -Answers @(@{ Kind = 'one'; Header = '^Откат '; Cancel = $true })
            $pick = @($empty.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('последние обновления') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
            Check ($pick.Count -eq 1 -and ($pick[0].items -join '') -eq 'Назад' -and @($pick[0].danger).Count -eq 0) 'при пустой истории предлагается откат'
            $fake = @{ regepf = @(@{ status = 'done'; old = 'прежняя печать'; objversion = '2'; oldversion = '1' }) }
            $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Fake $fake -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'Обновление erp_base'; Item = '^Обновить все' },
                @{ Kind = 'many'; Header = 'внешние обработки'; Indexes = @(0) },
                $deployRiskAnswer, $deployNameAnswer)
            Check ($first.ExitCode -eq 0) ("первое обновление: код {0}" -f $first.ExitCode)
            $firstRecord = Get-DeployRecord $sb
            if ($null -eq $firstRecord) { Check $false 'первое обновление не записало deploy.json'; return }
            Start-Sleep -Seconds 2
            Remove-Item -LiteralPath (Join-Path $sb 'fake\calls.log') -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path $sb 'fake\fake1c-state.json') -Force -ErrorAction SilentlyContinue
            $fake = @{ regepf = @(@{ status = 'done'; old = 'новая печать'; objversion = '1'; oldversion = '2' }) }
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-Rollback' -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'Откат erp_base'; Index = 0 },
                @{ Kind = 'confirm'; Header = 'Точно откатить'; Yes = $true },
                $deployNameAnswer,
                @{ Kind = 'confirm'; Header = 'подтянуть изменения в темп'; Yes = $false })
            Check-DeployCommon $r
            Check-DeployPipelineView $r @{ 'release-history'='done'; 'load-*'='done'; 'processing-*'='done'; 'release-record'='done' } -Absent @('verdict','take-*')
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $confirm = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Точно откатить') })
            Check ($confirm.Count -eq 1 -and $confirm[0].Contains($firstRecord.runId) -and $confirm[0].Contains('erp_base') -and $confirm[0].Contains('Восстановить') -and $confirm[0].Contains('Адаптация')) 'перед откатом не видны выпуск, база и состав возврата'
            $record = Get-DeployRecord $sb
            if ($null -ne $record) {
                Check ($record.mode -eq 'rollback' -and $record.rollbackOf -eq $firstRecord.runId) ("режим {0}, откат к {1}, ждали rollback к {2}" -f $record.mode, $record.rollbackOf, $firstRecord.runId)
                Check (@($record.processings).Count -eq 1) 'откат не вернул обработку'
            }
            else { Check $false 'нет deploy.json отката' }
            $loads = (Get-Calls $r @('/LoadCfg', '-Extension Адаптация', 'fake\erp_base'))
            Check ($loads.Count -eq 1 -and $loads[0].Line.Contains([IO.Path]::Combine($firstRecord.runId, 'before', 'erp_base_Адаптация_'))) 'откат грузил не резервную копию первого обновления'
            $reg = (Get-Calls $r @('ENTERPRISE', 'regepf', 'name=Печать.epf'))
            Check ($reg.Count -eq 1) 'прежняя версия обработки не записана обратно'
            if ($reg.Count -eq 1) {
                # regepf откату передаёт копию base64 из резервной копии первого обновления.
                $newB64 = [regex]::Match($reg[0].Line, 'file=([^;"]+)').Groups[1].Value
                $backupB64 = Join-Path $firstRecord.Dir (@($firstRecord.processings)[0].backup)
                if ($newB64 -and (Test-Path -LiteralPath $newB64) -and (Test-Path -LiteralPath $backupB64)) {
                    Check ([System.IO.File]::ReadAllText($newB64) -eq [System.IO.File]::ReadAllText($backupB64)) 'в справочник записана не прежняя версия'
                }
                else { Check $false ("нет файла записи {0} или резервной копии {1}" -f $newB64, $backupB64) }
            }
        }
    },
    @{
        Name = 'deploy-no-prodbase'
        Text = 'рабочая база не задана: скрипт спрашивает имя и пишет его в config.psd1 (-StatusOnly)'
        Run = {
            param($Name)
            $config = @{}
            foreach ($key in $deployConfig.Keys) { $config[$key] = $deployConfig[$key] }
            $config['ProdBase'] = ''
            $sb = New-Sandbox $Name -Config $config
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState) -Answers @(
                @{ Kind = 'text'; Header = 'Имя рабочей базы'; Text = 'erp_base' })
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $text = [System.IO.File]::ReadAllText((Join-Path $sb 'config.psd1'), $utf8)
            Check ($text -match "ProdBase\s*=\s*'erp_base'") 'ProdBase не записан в config.psd1'
            Check (@($r.Output | Where-Object { $_ -match 'РАСШИРЕНИЯ: erp_temp_test ПРОТИВ erp_base' }).Count -eq 1) 'после записи ProdBase сравнения не было'
        }
    },
    @{
        Name = 'deploy-prod-locked-other-code'
        Text = 'в рабочей блокировка начала сеансов с другим кодом: deploy сразу останавливается с понятной причиной, обработки не выгружает'
        Run = {
            param($Name)
            $marker = 'ci-synthetic-unlock-marker'
            $settings = $deployConfig.Clone()
            $settings['UnlockCode'] = $marker
            $sb = New-Sandbox $Name -Config $settings
            $com = New-ComState
            $com['lockedConnect'] = @('erp_base')
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com $com
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -ne 0) 'deploy не остановился, хотя рабочая закрыта'
            Check (@($r.Output | Where-Object { $_ -match 'блокировка начала сеансов, и код разрешения у неё не тот' }).Count -gt 0) 'нет понятной причины остановки'
            Check (-not (($r.Output -join "`n").Contains($marker))) 'код разрешения попал в консоль'
            $logs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'deploy') -Recurse -File -Filter run.log)
            Check ($logs.Count -gt 0) 'журнал deploy не найден'
            foreach ($log in $logs) {
                $text = [System.IO.File]::ReadAllText($log.FullName, $utf8)
                Check (-not $text.Contains($marker)) 'код разрешения попал в журнал deploy'
            }
            Check (@($r.Output | Where-Object { $_ -match 'ВНЕШНИЕ ОБРАБОТКИ' }).Count -eq 0) 'после закрытой рабочей deploy пошёл выгружать обработки'
        }
    },
    @{
        Name = 'deploy-unlockcode-hidden'
        Text = 'значение UnlockCode не попадает ни в вывод, ни в журналы: рабочая закрыта чужой блокировкой - сообщение называет настройку, а не её значение; обычный просмотр состояния - код в ключе /UC закрыт звёздочками'
        Run = {
            param($Name)
            $secretCode = 'Kod-Razblokirovki-9731'
            $config = @{} + $deployConfig
            $config['UnlockCode'] = $secretCode
            $sb = New-Sandbox $Name -Config $config
            # Всё, что скрипт записал в свою папку: настройки и файлы подставных 1С и COM - не в счёт.
            $findLeaks = {
                param([string]$Dir)
                $found = @(Get-ChildItem -LiteralPath $Dir -Recurse -File | Where-Object { $_.Name -ne 'config.psd1' -and $_.FullName -notmatch '\\(fake|chan|bin|test)\\' -and $_.Length -lt 5MB } | Where-Object { [System.IO.File]::ReadAllText($_.FullName, $utf8).Contains($secretCode) } | ForEach-Object { $_.FullName.Substring($Dir.Length) })
                return , $found
            }
            $com = New-ComState
            $com['lockedConnect'] = @('erp_base')
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com $com
            Check-DeployCommon $r -LocksExpected $false
            Check (@($r.Output | Where-Object { $_ -match 'код разрешения у неё не тот, что в UnlockCode' }).Count -gt 0) 'нет сообщения о чужой блокировке с именем настройки'
            $shown = @($r.Output | Where-Object { $_.Contains($secretCode) })
            Check ($shown.Count -eq 0) ('значение UnlockCode в выводе: ' + (($shown | Select-Object -First 2) -join ' | ').Replace($secretCode, '<код>'))
            $leaks = & $findLeaks $sb
            Check ($leaks.Count -eq 0) ('значение UnlockCode в файлах: ' + ($leaks -join ', '))
            # Рабочая открыта: «Показать состояние баз» идёт до конца, кода по-прежнему нигде нет.
            $s = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-BaseState' -Com (New-ComState)
            Check-DeployCommon $s -LocksExpected $false
            $shown = @($s.Output | Where-Object { $_.Contains($secretCode) })
            Check ($shown.Count -eq 0) ('состояние баз: значение UnlockCode в выводе: ' + (($shown | Select-Object -First 2) -join ' | ').Replace($secretCode, '<код>'))
            $leaks = & $findLeaks $sb
            Check ($leaks.Count -eq 0) ('состояние баз: значение UnlockCode в файлах: ' + ($leaks -join ', '))
        }
    },
    @{
        Name = 'settings-value-password'
        Text = 'настройки: значение сохраняется, пароль - файлом DPAPI, не целое число не сохраняется, умолчания дописаны'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $screen = Invoke-Script -Sandbox $sb -Script 'settings.ps1' -Answers @(@{ Kind = 'one'; Header = '^Настройки: '; Item = '^Готово$' })
            Check (($screen.Output -join ' ') -match 'Демонстрация экрана проверки входа' -and ($screen.Output -join ' ') -match 'демонстрационный') 'при выборе канарейки не видно режима демонстрации'
            $r = Invoke-Script -Sandbox $sb -Script 'settings.ps1' -Answers @(
                @{ Kind = 'one'; Header = '^Настройки: '; Item = '^Базы$' },
                @{ Kind = 'one'; Header = '^Настройки, Базы: '; Item = '^UnlockCode ' },
                @{ Kind = 'text'; Header = '^UnlockCode: '; Text = '777' },
                @{ Kind = 'one'; Header = '^Настройки, Базы: '; Item = '^Назад$' },
                @{ Kind = 'one'; Header = '^Настройки: '; Item = '^Пользователи и пароли$' },
                @{ Kind = 'one'; Header = '^Настройки, Пользователи и пароли: '; Item = '^AdminPassFile ' },
                @{ Kind = 'one'; Header = '^AdminPassFile: '; Item = '^Ввести пароль$' },
                @{ Kind = 'text'; Header = '^Пароль для AdminPassFile'; Text = 'тест-пароль' },
                @{ Kind = 'text'; Header = '^Ещё раз'; Text = 'тест-пароль' },
                @{ Kind = 'one'; Header = '^Настройки, Пользователи и пароли: '; Item = '^Назад$' },
                @{ Kind = 'one'; Header = '^Настройки: '; Item = '^Подготовка базы$' },
                @{ Kind = 'one'; Header = '^Настройки, Подготовка базы: '; Item = '^SessionLockHours ' },
                @{ Kind = 'text'; Header = '^SessionLockHours: '; Text = 'два' },
                @{ Kind = 'one'; Header = '^Настройки, Подготовка базы: '; Item = '^Назад$' },
                @{ Kind = 'one'; Header = '^Настройки: '; Item = '^Готово$' })
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код возврата {0}, ждали 0" -f $r.ExitCode)
            $config = Import-PowerShellDataFile -LiteralPath (Join-Path $sb 'config.psd1')
            Check ([string]$config['UnlockCode'] -eq '777') ("UnlockCode = {0}, ждали 777" -f $config['UnlockCode'])
            Check ([int]$config['SessionLockHours'] -eq 2) ("SessionLockHours = {0}: «два» не должно было сохраниться" -f $config['SessionLockHours'])
            Check ($config.ContainsKey('ReleaseJobsLock')) 'умолчания не дописаны в config.psd1'
            Check (Test-Path -LiteralPath (Join-Path $sb 'config.psd1.bak')) 'нет копии config.psd1.bak'
            $passFile = [string]$config['AdminPassFile']
            Check ($passFile -eq 'secrets\admin.txt') ("AdminPassFile = {0}" -f $passFile)
            $passPath = Join-Path $sb $passFile
            if (Test-Path -LiteralPath $passPath) {
                $stored = ([System.IO.File]::ReadAllText($passPath)).Trim()
                Check (-not $stored.Contains('тест-пароль')) 'пароль лежит в файле открытым текстом'
                $secure = ConvertTo-SecureString -String $stored
                $plain = (New-Object System.Management.Automation.PSCredential('user', $secure)).GetNetworkCredential().Password
                Check ($plain -eq 'тест-пароль') 'из файла DPAPI читается не тот пароль'
            }
            else { Check $false ("нет файла пароля {0}" -f $passPath) }
            Check (-not ([System.IO.File]::ReadAllText((Join-Path $sb 'config.psd1'), $utf8).Contains('тест-пароль'))) 'пароль попал в config.psd1'
        }
    },
    @{
        Name = 'unit-catalog'
        Text = 'модульные тесты без 1С: каталог и замечания к шапкам, jUnit, сравнение с эталоном, заготовки, выключение, хеш папки'
        Run = {
            param($Name)
            . (Join-Path $ciRoot 'unittests.ps1')
            $dir = Join-Path $workRoot $Name
            $bad = $unitModuleClean.Replace('// @Зачем чтобы было' + "`r`n", '').Replace('"Вычитание");', '"Вычитать");') + "`r`n`r`n// @Тест Без регистрации`r`nПроцедура БезРегистрации() Экспорт`r`nКонецПроцедуры`r`n"
            $root = Add-UnitTestSource -Dir $dir -Module $bad
            $catalog = Get-UtCatalog -Dir $root
            Check ($catalog.Extension -eq 'Тесты') ("имя расширения {0}" -f $catalog.Extension)
            Check (@($catalog.Tests).Count -eq 3) ("тестов {0}, ждали 3" -f @($catalog.Tests).Count)
            $plus = @($catalog.Tests | Where-Object { $_.Method -eq 'Сложение' })[0]
            Check ($plus.Subsystem -eq 'Тесты_Общие' -and $plus.SubsystemName -eq 'Общие') ("подсистема {0} / {1}" -f $plus.Subsystem, $plus.SubsystemName)
            Check ($plus.How -eq "складываем 2 и 2,`nсравниваем с 4") ("@Как с продолжением: «{0}»" -f $plus.How)
            Check (@($plus.Tags) -contains 'быстрый' -and @($plus.Problems).Count -eq 0) ("Сложение: теги {0}, замечания {1}" -f (@($plus.Tags) -join ','), (@($plus.Problems) -join ' | '))
            $kinds = @($catalog.Problems | ForEach-Object { '{0}:{1}' -f $_.Method, $_.Kind })
            foreach ($expected in @('Вычитание:field', 'Вычитание:presentation', 'БезРегистрации:notregistered', 'БезРегистрации:field')) {
                Check ($kinds -contains $expected) ("нет замечания {0}: {1}" -f $expected, ($kinds -join ', '))
            }
            Check ($kinds -notcontains 'Сложение:field') 'замечание к полной шапке'
            # Хеш: те же тексты с LF вместо CRLF и без BOM - тот же хеш; другой текст - другой.
            $hash = Get-UtDirHash $root
            $copy = Join-Path $dir 'копия'
            Copy-Item -LiteralPath $root -Destination $copy -Recurse
            $moduleCopy = Join-Path $copy 'CommonModules\ОМ_Пример\Ext\Module.bsl'
            [System.IO.File]::WriteAllText($moduleCopy, ([System.IO.File]::ReadAllText($moduleCopy, $utf8).TrimStart([char]0xFEFF).Replace("`r`n", "`n")), $utf8)
            Check ((Get-UtDirHash $copy) -eq $hash) 'хеш зависит от BOM и переводов строк'
            [System.IO.File]::AppendAllText($moduleCopy, "`n// правка", $utf8)
            Check ((Get-UtDirHash $copy) -ne $hash) 'хеш не заметил правку'
            # Заготовки: новый модуль и новый тест - без замечаний; выключить и включить.
            $null = New-UtModule -Dir $root -Name 'ОМ_Новый' -Subsystem 'Тесты_Общие' -Method 'Первый' -Presentation 'Первый тест' -Checks 'CommonModule.Новый.Метод' -How 'вызываем' -Why 'надо' -Author 'Тестов А.Б. 20261118'
            $null = Add-UtTest -Dir $root -Module 'ОМ_Новый' -Method 'Второй' -Presentation 'Второй тест' -Checks 'CommonModule.Новый.Другой' -How 'так' -Why 'потому' -Author 'Тестов А.Б. 20261118' -Tags 'медленный'
            $after = Get-UtCatalog -Dir $root
            $newTests = @($after.Tests | Where-Object { $_.Module -eq 'ОМ_Новый' })
            Check ($newTests.Count -eq 2) ("в новом модуле тестов {0}, ждали 2" -f $newTests.Count)
            Check (@($after.Problems | Where-Object { $_.Module -eq 'ОМ_Новый' }).Count -eq 0) ("замечания к заготовкам: " + (@($after.Problems | Where-Object { $_.Module -eq 'ОМ_Новый' } | ForEach-Object { Format-UtProblem $_ }) -join ' | '))
            Check (@($newTests | Where-Object { $_.Subsystem -eq 'Тесты_Общие' }).Count -eq 2) 'новый модуль не попал в подсистему'
            $null = Set-UtDisabled -Dir $root -Module 'ОМ_Новый' -Method 'Первый' -Reason 'ломается на пустой базе'
            $off = @((Get-UtCatalog -Dir $root).Tests | Where-Object { $_.Key -eq 'ОМ_Новый.Первый' })[0]
            Check ($off.Disabled -eq 'ломается на пустой базе') ("выключение: «{0}»" -f $off.Disabled)
            $null = Set-UtDisabled -Dir $root -Module 'ОМ_Новый' -Method 'Первый' -Reason ''
            $on = @((Get-UtCatalog -Dir $root).Tests | Where-Object { $_.Key -eq 'ОМ_Новый.Первый' })[0]
            Check (-not $on.Disabled -and @($on.Problems).Count -eq 0) ("включение: «{0}», замечания {1}" -f $on.Disabled, (@($on.Problems) -join ' | '))
            # jUnit YAxUnit и сравнение с эталоном.
            $junit = Join-Path $dir 'junit.xml'
            [System.IO.File]::WriteAllText($junit, ('<?xml version="1.0" encoding="UTF-8"?><testsuites><testsuite classname="ОМ_Пример" context="Сервер" name="ОМ_Пример [Сервер]">' +
                    '<testcase name="Сложение двух чисел" classname="ОМ_Пример.Сложение" context="Сервер" time="0.5"/>' +
                    '<testcase name="Вычитание" classname="ОМ_Пример.Вычитание" context="Сервер" time="0.1"><failure message="ожидали 2, а было 3"/></testcase>' +
                    '<testcase name="Вычитание" classname="ОМ_Пример.Вычитание" context="Сервер" time="0.1"/>' +
                    '</testsuite><testsuite classname="ОМ_Сломан" context="Сервер" name="ОМ_Сломан [Сервер]"><error message="модуль не компилируется"/></testsuite></testsuites>'), $utf8)
            $results = Read-UtJUnit $junit
            $keys = @($results | ForEach-Object { '{0}={1}' -f $_.Key, $_.Status })
            foreach ($expected in @('ОМ_Пример.Сложение [Сервер]=OK', 'ОМ_Пример.Вычитание [Сервер]=FAIL', 'ОМ_Пример.Вычитание [Сервер] #2=OK', 'ОМ_Сломан [Сервер] набор=ERROR')) {
                Check ($keys -contains $expected) ("в разборе jUnit нет {0}: {1}" -f $expected, ($keys -join ', '))
            }
            Check ((Get-UtDisplayTitle -Key 'Модуль.Метод [Сервер]' -Name 'Из JUnit' -Presentations @{}) -eq 'Из JUnit') 'утеряно имя из JUnit без каталога'
            Check ((Get-UtDisplayTitle -Key 'Модуль.Метод [Сервер]' -Name '' -Presentations @{}) -eq 'Модуль.Метод [Сервер]') 'утерян ключ теста без описания'
            Check ((Get-UtDisplayMessage -Message "Причина 1`nПричина 2`nСтек вызовов:`nстрока" -Status 'ERROR') -eq 'Причина 1 Причина 2') 'текст ошибки или стек отформатирован неверно'
            $bodyJunit = Join-Path $dir 'junit-body.xml'
            [IO.File]::WriteAllText($bodyJunit, '<testsuites><testsuite classname="Модуль"><testcase classname="Модуль.Метод"><error>Не удалось открыть документ</error></testcase></testsuite></testsuites>', $utf8)
            $bodyResult = Read-UtJUnit $bodyJunit
            Check ($bodyResult[0].Message -eq 'Не удалось открыть документ' -and $bodyResult[0].Status -eq 'ERROR') 'пропущена причина ошибки из текста элемента JUnit'
            $baselineFile = Join-Path $dir 'baseline.txt'
            [System.IO.File]::WriteAllLines($baselineFile, [string[]]@("OK`tОМ_Пример.Сложение [Сервер]`t", "FAIL`tОМ_Сломан [Сервер] набор`tстарое", "OK`tОМ_Пропал.Тест [Сервер]`t"), $utf8Bom)
            $comparison = Compare-UtResults -Current $results -BaselineFile $baselineFile
            $newKeys = (@($comparison.NewFailed | ForEach-Object { $_.Key }) -join ',')
            Check ($newKeys -eq 'ОМ_Пример.Вычитание [Сервер]') ("новые падения: " + $newKeys)
            Check (@($comparison.KnownFailed).Count -eq 1 -and @($comparison.Gone) -contains 'ОМ_Пропал.Тест [Сервер]') 'известное падение или пропавший тест не опознаны'
            # Причина падения известного теста: ERROR «модуль не компилируется» против эталонного FAIL «старое» - по-другому.
            Check (@($comparison.ReasonChanged).Count -eq 1) ("известных, что падают по-другому: {0}, ждали 1" -f @($comparison.ReasonChanged).Count)
            # Номер строки, GUID, длительность - не меняют причину; код ошибки меняет.
            Check ((ConvertTo-UtReasonKey 'FAIL' '{ОбщийМодуль.А.Модуль(12,3)}: строка 5: HTTP 403 за 2 с') -eq (ConvertTo-UtReasonKey 'FAIL' '{ОбщийМодуль.А.Модуль(80,1)}: строка 9: HTTP 403 за 15 с')) 'смена номера строки или длительности поменяла причину'
            Check ((ConvertTo-UtReasonKey 'FAIL' 'HTTP 403') -ne (ConvertTo-UtReasonKey 'FAIL' 'HTTP 503')) 'смена кода ошибки не поменяла причину'
            Check ((ConvertTo-UtReasonKey 'FAIL' '{ОбщийМодуль.ПроверкаДоступа.Модуль(12)}: Доступ запрещен') -ne (ConvertTo-UtReasonKey 'FAIL' '{ОбщийМодуль.ОбменДанными.Модуль(80)}: Доступ запрещен')) 'другой модуль с тем же текстом - одна причина'
            Check ((ConvertTo-UtReasonKey 'FAIL' 'нет таблицы') -ne (ConvertTo-UtReasonKey 'ERROR' 'нет таблицы')) 'FAIL и ERROR с одним текстом - одна причина'
            Check ((Get-UtStatusTitle 'ERROR') -eq 'ERROR - ошибка выполнения' -and (Get-UtStatusTitle 'FAIL') -eq 'FAIL - не прошло утверждение') 'подписи ERROR/FAIL не те'
            # Эталон без полного принятия: OK из прогона, у падений и пропавших - прежние записи, новое падение не заносится.
            $merged = @(Merge-UtBaseline -Current $results -BaselineFile $baselineFile)
            Check (@($merged | Where-Object { $_ -match '^OK\tОМ_Пример\.Сложение' }).Count -eq 1) 'прошедший тест не в эталоне'
            Check (@($merged | Where-Object { $_ -match '^FAIL\tОМ_Сломан \[Сервер\] набор\tстарое$' }).Count -eq 1) 'известное падение не сохранило прежнюю запись'
            Check (@($merged | Where-Object { $_ -match 'ОМ_Пропал\.Тест' }).Count -eq 1) 'пропавший тест выпал из эталона'
            Check (@($merged | Where-Object { $_ -match '^FAIL\tОМ_Пример\.Вычитание \[Сервер\]\t' }).Count -eq 0) 'новое падение попало в эталон'
            # Пропуск тестов нетронутых внешних обработок: только чистые ExternalDataProcessor/ExternalReport.
            $scopeTests = @(
                [pscustomobject]@{ Key = 'ОМ_А.ЧистыйЕПФ'; Registered = $true; Disabled = $false; Checks = 'ExternalDataProcessor.Печать.Сформировать' },
                [pscustomobject]@{ Key = 'ОМ_А.ДвеЕПФ'; Registered = $true; Disabled = $false; Checks = 'ВнешняяОбработка.Печать, ExternalReport.Отчет1' },
                [pscustomobject]@{ Key = 'ОМ_А.Смешанный'; Registered = $true; Disabled = $false; Checks = 'ExternalDataProcessor.Печать, CommonForm.Расширения' },
                [pscustomobject]@{ Key = 'ОМ_А.Расширение'; Registered = $true; Disabled = $false; Checks = 'CommonModule.ПродажиСервер' },
                [pscustomobject]@{ Key = 'ОМ_А.Выключен'; Registered = $true; Disabled = $true; Checks = 'ExternalDataProcessor.Печать' }
            )
            $skipNone = Get-UtPureExternalProcessingSkipTests -Tests $scopeTests -IncludedProcessings @()
            Check ((@($skipNone) -join ',') -eq 'ОМ_А.ДвеЕПФ,ОМ_А.ЧистыйЕПФ') ("ожидали пропуск двух чистых EPF-тестов, получили: $(@($skipNone) -join ',')")
            $skipWithPrint = Get-UtPureExternalProcessingSkipTests -Tests $scopeTests -IncludedProcessings @('Печать')
            Check (@($skipWithPrint).Count -eq 0) ("при наличии Печать в комплекте пропускать нечего, получили: $(@($skipWithPrint) -join ',')")
            # Параллельное шардирование модулей (Read-UtTimings, Split-UtShards, Merge-UtJUnitFiles).
            $timingsFile = Join-Path $dir 'unittests.timings.txt'
            [System.IO.File]::WriteAllLines($timingsFile, [string[]]@(
                "ms`tstatus`tkey",
                "10000`tOK`tОМ_Альфа.Тест1 [Сервер]",
                "5000`tOK`tОМ_АльфаКлиент.Тест2 [Клиент]",
                "12000`tOK`tОМ_Бета.Тест3 [Сервер]",
                "2000`tOK`tДок_Заказ_А.Тест4 [Сервер]",
                "2000`tOK`tДок_Заказ_Б.Тест5 [Сервер]"
            ), $utf8Bom)
            $weights = Read-UtTimings $timingsFile
            Check ([double]$weights['ОМ_Альфа'] -eq 10000 -and [double]$weights['ОМ_Бета'] -eq 12000) 'Read-UtTimings неверно прочитал веса модулей'
            $keysToShard = @('ОМ_Альфа.Тест1', 'ОМ_АльфаКлиент.Тест2', 'ОМ_Бета.Тест3', 'Док_Заказ_А.Тест4', 'Док_Заказ_Б.Тест5')
            $shards = Split-UtShards -TestKeys $keysToShard -Workers 2 -ModuleWeights $weights -AffinityPatterns @('Док_Заказ_*')
            Check ($shards.Count -eq 2) ("ожидали 2 шарда, получили $($shards.Count)")
            $s0 = @($shards[0]); $s1 = @($shards[1])
            Check (($s0.Count + $s1.Count) -eq 5) 'Split-UtShards потерял или продублировал тесты'
            $alphaSame = (($s0 -contains 'ОМ_Альфа.Тест1') -eq ($s0 -contains 'ОМ_АльфаКлиент.Тест2'))
            Check $alphaSame 'пара ОМ_Альфа и ОМ_АльфаКлиент должна попадать в один шард'
            $orderSame = (($s0 -contains 'Док_Заказ_А.Тест4') -eq ($s0 -contains 'Док_Заказ_Б.Тест5'))
            Check $orderSame 'модули по шаблону Док_Заказ_* должны попадать в один шард'
            $singleShard = Split-UtShards -TestKeys @('ОМ_Альфа.Тест1', 'ОМ_АльфаКлиент.Тест2') -Workers 2 -ModuleWeights $weights
            Check ($singleShard.Count -eq 1) 'единственная связанная группа не должна делиться на 2 шарда'
            $j1 = Join-Path $dir 'w1.junit.xml'
            $j2 = Join-Path $dir 'w2.junit.xml'
            $jMerged = Join-Path $dir 'merged.junit.xml'
            [System.IO.File]::WriteAllText($j1, '<?xml version="1.0" encoding="UTF-8"?><testsuites><testsuite id="0" classname="ОМ_Альфа" context="Сервер" name="ОМ_Альфа [Сервер]"><testcase name="Т1" classname="ОМ_Альфа.Тест1" context="Сервер" time="0.2"/></testsuite></testsuites>', $utf8)
            [System.IO.File]::WriteAllText($j2, '<?xml version="1.0" encoding="UTF-8"?><testsuites><testsuite id="0" classname="ОМ_Бета" context="Сервер" name="ОМ_Бета [Сервер]"><testcase name="Т3" classname="ОМ_Бета.Тест3" context="Сервер" time="0.3"><failure message="сломано"/></testcase></testsuite></testsuites>', $utf8)
            $null = Merge-UtJUnitFiles -Paths @($j1, $j2) -OutPath $jMerged
            $mergedRes = Read-UtJUnit $jMerged
            Check ($mergedRes.Count -eq 2 -and (@($mergedRes | Where-Object { $_.Status -eq 'OK' }).Count -eq 1) -and (@($mergedRes | Where-Object { $_.Status -eq 'FAIL' }).Count -eq 1)) 'Merge-UtJUnitFiles неверно объединил отчёты'
        }
    },
    @{
        Name = 'gate-unittests-first-load'
        Text = 'модульные тесты: тестовое расширение из файлов грузится в temp (его там не было), YAxUnit прогоняет, эталон записан; второй прогон не грузит заново; замечания проверки конфигурации по модулям тестов не в счёт'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $checkLog = '{ОбщийМодуль.ОМ_Пример.Модуль(5,2)}: Переменная не определена (ЮТТесты)'
            $fake = @{ absent = @('Тесты'); unittests = @($unitAllOk); designer = @(@{ match = @('/CheckConfig'); exit = 101; log = $checkLog }) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Тесты: загрузить Тесты' 'OK'
            Check-Step $r 'Модульные тесты' 'OK'
            Check-Step $r 'Проверка конфигурации' 'OK'
            Check ((Get-Calls $r @('/LoadConfigFromFiles', '-Extension Тесты')).Count -eq 1) 'тесты не загружены из файлов'
            Check ((Get-Calls $r @('/UpdateDBCfg', '-Extension Тесты')).Count -eq 1) 'конфигурация БД тестового расширения не обновлена'
            Check ((Get-Calls $r @('RunUnitTests=')).Count -eq 1) 'YAxUnit не запускался'
            Check (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\unittests.txt')) 'эталон модульных тестов не записан'
            Check (Test-Path -LiteralPath (Join-Path $sb 'state\unittests\Тесты.state.txt')) 'нет состояния тестового расширения'
            if ($r.RunDir) {
                Check (Test-Path -LiteralPath (Join-Path $r.RunDir 'unittests-Тесты.catalog.txt')) 'нет каталога тестов в папке прогона'
                $json = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'unittests\yaxunit.json'), $utf8) | ConvertFrom-Json
                Check (@($json.filter.extensions) -contains 'Тесты' -and $json.closeAfterTests -eq $true -and $json.reportFormat -eq 'jUnit') 'настройки YAxUnit не те'
            }
            $second = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $second; Check-Verdict $second 'GREEN' 0
            Check ((Get-Calls $second @('/LoadConfigFromFiles', '-Extension Тесты')).Count -eq 1) 'файлы не менялись, а тесты загружены второй раз'
            Check ($null -eq (Get-Step $second 'Тесты: загрузить')) 'шаг загрузки тестов во втором прогоне'
        }
    },
    @{
        Name = 'unittests-processing-only-targeted'
        Text = 'комплект только из внешних обработок: если есть тест с @Проверяет ExternalDataProcessor.<Имя>, запускается только он (GREEN на OK, RED на FAIL, эталон не портится); без совпадений YAxUnit не запускается'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $source = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $modFile = Join-Path $source 'CommonModules\ОМ_Пример\Ext\Module.bsl'
            $modText = [System.IO.File]::ReadAllText($modFile, $utf8)
            $modText = $modText.Replace('// @Проверяет CommonModule.Пример.Сложить', '// @Проверяет ExternalDataProcessor.Печать')
            $modText = $modText.Replace('// @Проверяет CommonModule.Пример.Вычесть', '// @Проверяет Document.ЗаказКлиента')
            [System.IO.File]::WriteAllText($modFile, $modText, $utf8Bom)

            $baseline = Join-Path $sb 'baseline\erp_temp_test\unittests.txt'
            New-Item -ItemType Directory -Path (Split-Path -Parent $baseline) -Force | Out-Null
            [System.IO.File]::WriteAllLines($baseline, [string[]]@("OK`tОМ_Пример.Сложение [Сервер]`tпрежний", "OK`tОМ_Пример.Вычитание [Сервер]`tпрежний"), $utf8Bom)
            $baseHash = (Get-FileHash -LiteralPath $baseline).Hash

            # 1) Другая обработка без @Проверяет: YAxUnit не запускается.
            $otherEpf = Add-InboxFile $sb 'Другая.epf' 'stub'
            $rSkip = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $otherEpf) -Fake @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            Check-Common $rSkip; Check-Verdict $rSkip 'GREEN' 0
            Check ((Get-Calls $rSkip @('RunUnitTests=')).Count -eq 0) 'для обработки без @Проверяет YAxUnit не должен запускаться'

            # 2) Обработка Печать: запускается только ОМ_Пример.Сложение, эталон не меняется.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $printEpf = Add-InboxFile $sb 'Печать.epf' 'stub'
            $onlyAddOk = @{
                exit = 0
                cases = @($unitAllOk.cases[0])
            }
            $rHit = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $printEpf) -Fake @{ absent = @('Тесты'); unittests = @($onlyAddOk) }
            Check-Common $rHit; Check-Verdict $rHit 'GREEN' 0
            Check-Step $rHit 'Модульные тесты' 'OK'
            Check ((Get-Calls $rHit @('RunUnitTests=')).Count -eq 1) 'адресный YAxUnit для Печать.epf не запускался'
            if ($rHit.RunDir) {
                $yJson = [System.IO.File]::ReadAllText((Join-Path $rHit.RunDir 'unittests\yaxunit.json'), $utf8) | ConvertFrom-Json
                Check ((@($yJson.filter.tests) -join ',') -eq 'ОМ_Пример.Сложение') ("ожидался фильтр ОМ_Пример.Сложение, получили: $(@($yJson.filter.tests) -join ',')")
            }
            Check ((Get-FileHash -LiteralPath $baseline).Hash -eq $baseHash) 'адресный прогон обработки не должен перезаписывать общий эталон'

            # 3) Новое падение в адресном тесте делает вердикт RED.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $printEpf = Add-InboxFile $sb 'Печать.epf' 'stub'
            $onlyAddFail = @{
                exit = 1
                cases = @(@{ suite = 'ОМ_Пример'; name = 'Сложение'; status = 'FAIL'; msg = 'ошибка печати' })
            }
            $rFail = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $printEpf) -Fake @{ unittests = @($onlyAddFail) }
            Check-Common $rFail; Check-Verdict $rFail 'RED' 1
            Check-Step $rFail 'Модульные тесты' 'FAIL'
        }
    },
    @{
        Name = 'unittests-scoped-skip-untouched-processings'
        Text = 'UnitTestSkipUntouchedProcessings: в обычном прогоне пропускаются чистые EPF-тесты без потери эталона и покрытия; с обработкой в комплекте и с -FullUnitTests идут все'
        Run = {
            param($Name)
            $scopedCfg = $unitConfig.Clone()
            $scopedCfg['UnitTestSkipUntouchedProcessings'] = $true
            $sb = New-Sandbox $Name -Config $scopedCfg
            $source = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $modFile = Join-Path $source 'CommonModules\ОМ_Пример\Ext\Module.bsl'
            $modText = [System.IO.File]::ReadAllText($modFile, $utf8)
            $modText = $modText.Replace('// @Проверяет CommonModule.Пример.Сложить', '// @Проверяет ExternalDataProcessor.Печать')
            $modText = $modText.Replace('// @Проверяет CommonModule.Пример.Вычесть', '// @Проверяет Document.ЗаказКлиента')
            [System.IO.File]::WriteAllText($modFile, $modText, $utf8Bom)

            $baseline = Join-Path $sb 'baseline\erp_temp_test\unittests.txt'
            New-Item -ItemType Directory -Path (Split-Path -Parent $baseline) -Force | Out-Null
            [System.IO.File]::WriteAllLines($baseline, [string[]]@("OK`tОМ_Пример.Сложение [Сервер]`tпрежний", "OK`tОМ_Пример.Вычитание [Сервер]`tпрежний"), $utf8Bom)

            # 1) Прогон «как есть» без Печать.epf: запускается только Вычитание; Сложение пропущено без Gone и сохранено в эталоне.
            $onlySubOk = @{ exit = 0; cases = @($unitAllOk.cases[1]) }
            $rScoped = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @($onlySubOk) }
            Check-Common $rScoped; Check-Verdict $rScoped 'GREEN' 0
            $utStep = Get-Step $rScoped 'Модульные тесты'
            Check ($null -ne $utStep -and $utStep.status -eq 'OK') 'шаг Модульные тесты должен быть OK'
            Check ([string]$utStep.detail -match 'Пропущено тестов нетронутых внешних обработок: 1') ("ожидали пометку о пропуске EPF-теста: {0}" -f $utStep.detail)
            Check ([string]$utStep.detail -notmatch 'больше нет в каталоге') ("пропущенный EPF-тест попал в Gone: {0}" -f $utStep.detail)
            if ($rScoped.RunDir) {
                $yJson = [System.IO.File]::ReadAllText((Join-Path $rScoped.RunDir 'unittests\yaxunit.json'), $utf8) | ConvertFrom-Json
                Check ((@($yJson.filter.tests) -join ',') -eq 'ОМ_Пример.Вычитание') ("ожидали запуск только ОМ_Пример.Вычитание, получили: $(@($yJson.filter.tests) -join ',')")
            }
            $baseAfter = [System.IO.File]::ReadAllText($baseline, $utf8)
            Check ($baseAfter -match 'ОМ_Пример\.Сложение \[Сервер\]' -and $baseAfter -match 'ОМ_Пример\.Вычитание \[Сервер\]') 'эталон потерял пропущенный EPF-тест'

            # 2) Прогон с -FullUnitTests: запускаются оба теста (без фильтрации по внешним обработкам).
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $rFull = Invoke-Script -Sandbox $sb -Arguments '-FullUnitTests -OnNotGreen Keep' -Fake @{ unittests = @($unitAllOk) }
            Check-Common $rFull; Check-Verdict $rFull 'GREEN' 0
            Check-Step $rFull 'Модульные тесты' 'OK'
            if ($rFull.RunDir) {
                $yJsonFull = [System.IO.File]::ReadAllText((Join-Path $rFull.RunDir 'unittests\yaxunit.json'), $utf8) | ConvertFrom-Json
                Check (-not $yJsonFull.filter.PSObject.Properties['tests'] -or @($yJsonFull.filter.tests).Count -eq 0) 'с -FullUnitTests не должно быть ограничения списка тестов'
            }
        }
    },
    @{
        Name = 'unittests-parallel-workers'
        Text = 'UnitTestWorkers = 2: делит модули на 2 исполнителя, держит пару Клиент вместе, сливает jUnit и эталон; -UnitTestWorkers 1 идёт в один сеанс'
        Run = {
            param($Name)
            . (Join-Path $ciRoot 'unittests.ps1')
            $parCfg = $unitConfig.Clone()
            $parCfg['UnitTestWorkers'] = 2
            $sb = New-Sandbox $Name -Config $parCfg
            $source = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $null = New-UtModule -Dir $source -Name 'ОМ_ПримерКлиент' -Subsystem 'Тесты_Общие' -Method 'Форма' -Presentation 'Форма' -Checks 'CommonForm.Пример' -How 'форма' -Why 'надо' -Author 'Тестов А.Б. 20261211' -Client $true
            $null = New-UtModule -Dir $source -Name 'ОМ_Второй' -Subsystem 'Тесты_Общие' -Method 'Расчет' -Presentation 'Расчёт' -Checks 'CommonModule.Второй.Расчет' -How 'вызов' -Why 'надо' -Author 'Тестов А.Б. 20261211'
            $allCases = @{
                matchFilter = $true
                cases = @(
                    @{ module = 'ОМ_Пример'; method = 'Сложение'; name = 'Сложение двух чисел'; status = 'ok' },
                    @{ module = 'ОМ_Пример'; method = 'Вычитание'; name = 'Вычитание'; status = 'ok' },
                    @{ module = 'ОМ_ПримерКлиент'; method = 'Форма'; name = 'Форма'; status = 'ok'; context = 'КлиентУправляемоеПриложение' },
                    @{ module = 'ОМ_Второй'; method = 'Расчет'; name = 'Расчёт'; status = 'ok' }
                )
            }
            $rPar = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @($allCases) }
            Check-Common $rPar; Check-Verdict $rPar 'GREEN' 0
            $utStep = Get-Step $rPar 'Модульные тесты'
            Check ($null -ne $utStep -and $utStep.status -eq 'OK') 'шаг Модульные тесты должен быть OK'
            Check ([string]$utStep.detail -match 'Исполнителей: 2') ("ожидали пометку о 2 исполнителях: {0}" -f $utStep.detail)
            Check ((Get-Calls $rPar @('RunUnitTests=')).Count -eq 2) ("ожидали 2 запуска RunUnitTests=, получили: " + (Get-Calls $rPar @('RunUnitTests=')).Count)
            if ($rPar.RunDir) {
                $w1Json = [System.IO.File]::ReadAllText((Join-Path $rPar.RunDir 'unittests\w1\yaxunit.json'), $utf8) | ConvertFrom-Json
                $w2Json = [System.IO.File]::ReadAllText((Join-Path $rPar.RunDir 'unittests\w2\yaxunit.json'), $utf8) | ConvertFrom-Json
                $w1 = @($w1Json.filter.tests); $w2 = @($w2Json.filter.tests)
                Check (($w1.Count + $w2.Count) -eq 4) ("сумма тестов w1+w2 должна быть 4, получили $($w1.Count)+$($w2.Count)")
                $pairTogether = (($w1 -contains 'ОМ_Пример.Сложение') -eq ($w1 -contains 'ОМ_ПримерКлиент.Форма'))
                Check $pairTogether 'ОМ_Пример и ОМ_ПримерКлиент должны быть в одном исполнителе'
                $mergedResults = Read-UtJUnit (Join-Path $rPar.RunDir 'unittests\junit.xml')
                Check ($mergedResults.Count -eq 4) ("в объединённом jUnit ожидали 4 теста, получили $($mergedResults.Count)")
                Check (Test-Path -LiteralPath (Join-Path $rPar.RunDir 'unittests.timings.txt')) 'нет unittests.timings.txt'
            }
            Check (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\unittests.txt')) 'эталон не записан'
            Check (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\unittests.timings.txt')) 'эталон таймингов не записан'

            # Ключ -UnitTestWorkers 1 возвращает запуск в один сеанс.
            Start-Sleep -Seconds 2
            Reset-FakeState $sb
            $rOne = Invoke-Script -Sandbox $sb -Arguments '-UnitTestWorkers 1 -OnNotGreen Keep' -Fake @{ unittests = @($allCases) }
            Check-Common $rOne; Check-Verdict $rOne 'GREEN' 0
            Check ((Get-Calls $rOne @('RunUnitTests=')).Count -eq 1) ("с -UnitTestWorkers 1 ожидали 1 запуск RunUnitTests=, получили: " + (Get-Calls $rOne @('RunUnitTests=')).Count)
        }
    },
    @{
        Name = 'gate-unittests-no-exitcode'
        Text = 'модульные тесты: YAxUnit записал отчёт jUnit, но не код возврата и висит - итог по отчёту, клиент снят, шаг не красный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $hung = $unitAllOk.Clone()
            $hung['noexitcode'] = $true
            $hung['hang'] = 300
            $fake = @{ absent = @('Тесты'); unittests = @($hung) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Модульные тесты' 'OK'
            $step = Get-Step $r 'Модульные тесты'
            $events = @(foreach ($line in $r.Output) {
                if ($line.StartsWith('@@ui:')) {
                    $ev = $line.Substring(5) | ConvertFrom-Json
                    if ($ev.kind -eq 'test-log') { $ev }
                }
            })
            $logText = $events | ConvertTo-Json -Depth 4
            Check ($logText -match 'вывод клиента' -and $logText -match '\[INF\]' -and $logText -notmatch 'тестовый-пароль') 'в ходе теста в F3 ожидается вывод клиента со скрытым паролем'
            Check ($logText -match 'yaxunit\.log' -and $logText -match '\[Информация\]') 'после закрытия клиента в F3 ожидается журнал из файла'
            if ($null -ne $step) { Check ([string]$step.detail -match 'кода возврата YAxUnit нет') ("в шаге нет пометки об итоге по отчёту: {0}" -f $step.detail) }
            Check ($r.Seconds -lt 250) ("гейт ждал зависший клиент: {0} с" -f $r.Seconds)
        }
    },
    @{
        Name = 'gate-unittests-incomplete-report'
        Text = 'пустой, потерянный или частичный jUnit и противоречивый код YAxUnit дают красный и сохраняют прежний эталон побайтно'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $baseline = Join-Path $sb 'baseline\erp_temp_test\unittests.txt'
            New-Item -ItemType Directory -Path (Split-Path -Parent $baseline) -Force | Out-Null
            [System.IO.File]::WriteAllLines($baseline, [string[]]@("OK`tОМ_Пример.Сложение [Сервер]`tпрежний прогон", "OK`tОМ_Пример.Вычитание [Сервер]`t"), $utf8Bom)
            $hash = (Get-FileHash -LiteralPath $baseline).Hash
            $variants = [ordered]@{
                'пустой отчёт' = @{ cases = @() }
                'частичный отчёт' = @{ cases = @($unitAllOk.cases[0]) }
                'код 1 при успехе' = @{ cases = $unitAllOk.cases; code = '1' }
                'код 0 при падении' = @{ cases = $unitMinusFails.cases; code = '0' }
                'нет отчёта' = @{ cases = $unitAllOk.cases; noReport = $true }
            }
            foreach ($variant in $variants.Keys) {
                $fake = @{ absent = @('Тесты'); unittests = @($variants[$variant]) }
                $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
                Check-Common $r
                Check-Verdict $r 'RED' 1
                Check-Step $r 'Модульные тесты' 'FAIL'
                Check ((Get-FileHash -LiteralPath $baseline).Hash -eq $hash) ("{0}: эталон модульных тестов изменился" -f $variant)
                if ($r.RunDir) {
                    Check (-not (Test-Path -LiteralPath (Join-Path $r.RunDir 'unittests.txt'))) ("{0}: результат можно принять в эталон через меню" -f $variant)
                }
            }
        }
    },
    @{
        Name = 'gate-unittests-readable-causes'
        Text = 'Общая причина двух падений и названия проверок в итоге, исходные ключи в результатах'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $reason = 'Не хватает тестовых данных. Не найден документ-пример № 123.'
            $cases = @(
                @{ module = 'ОМ_Пример'; method = 'Сложение'; name = 'Сложение'; status = 'fail'; message = $reason },
                @{ module = 'ОМ_Пример'; method = 'Вычитание'; name = 'Вычитание'; status = 'fail'; message = $reason })
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @(@{ cases = $cases }) }
            Check-Verdict $r 'RED' 1
            $detail = [string](Get-Step $r 'Модульные тесты').detail
            Check ([regex]::Matches($detail, [regex]::Escape($reason)).Count -eq 1) 'одинаковая причина должна отображаться один раз'
            Check ($detail.Contains('Сложение двух чисел') -and $detail.Contains('Вычитание') -and -not $detail.Contains('ОМ_Пример.')) 'вместо названий оператора показаны технические ключи'
            Check ($detail.Contains('Прошло 0 из 2') -and $detail.Contains('Новых падений 2') -and -not $detail.Contains('ERROR -')) 'счётчик не объясняет исход'
            $raw = Get-Content -LiteralPath (Join-Path $r.RunDir 'unittests.new.txt') -Encoding UTF8
            Check ($raw.Count -eq 2 -and ($raw -join ' ').Contains('ОМ_Пример.Сложение [Сервер]')) 'нарушен формат идентификаторов для эталона'
        }
    },
    @{
        Name = 'gate-unittests-new-failure-accept'
        Text = 'модульные тесты: новое падение - красный, unittests.new.txt; принять в эталон - то же падение потом известное, зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            Check-Verdict $r 'GREEN' 0
            $red = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @($unitMinusFails) }
            Check-Common $red; Check-Verdict $red 'RED' 1
            Check-Step $red 'Модульные тесты' 'FAIL'
            if ($red.RunDir) {
                $new = Join-Path $red.RunDir 'unittests.new.txt'
                Check ((Test-Path -LiteralPath $new) -and ([System.IO.File]::ReadAllText($new, $utf8) -match 'ОМ_Пример\.Вычитание \[Сервер\]')) 'новое падение не в unittests.new.txt'
            }
            $accept = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Принять новое последнего прогона в эталон' },
                @{ Kind = 'confirm'; Header = 'Принять новое прогона'; Yes = $true },
                @{ Kind = 'confirm'; Header = 'падают модульные тесты'; Yes = $true },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check-Common $accept
            Check (@($accept.Output | Where-Object { $_ -match 'Принято как известное: результаты модульных тестов' }).Count -eq 1) 'результаты модульных тестов не приняты в эталон'
            $known = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @($unitMinusFails) }
            Check-Common $known; Check-Verdict $known 'GREEN' 0
            $step = Get-Step $known 'Модульные тесты'
            Check ($null -ne $step -and [string]$step.detail -match 'Падений, уже принятых в эталон: 1') ("после принятия: {0}" -f $(if ($null -ne $step) { $step.detail } else { 'шага нет' }))
        }
    },
    @{
        Name = 'gate-unittests-accept-keep-failures'
        Text = 'модульные тесты: принять в эталон «кроме падений» - падение остаётся новым (красный), accepted.txt scope=partial'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            Check-Verdict $r 'GREEN' 0
            $red = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @($unitMinusFails) }
            Check-Verdict $red 'RED' 1
            $accept = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Принять новое последнего прогона в эталон' },
                @{ Kind = 'confirm'; Header = 'Принять новое прогона'; Yes = $true },
                @{ Kind = 'confirm'; Header = 'падают модульные тесты'; Yes = $false },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться в меню' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check-Common $accept
            Check (@($accept.Output | Where-Object { $_ -match 'падения \(1\) не приняты' }).Count -eq 1) 'нет строки о непринятых падениях'
            if ($red.RunDir) {
                $acceptedFile = Join-Path $red.RunDir 'accepted.txt'
                Check ((Test-Path -LiteralPath $acceptedFile) -and [System.IO.File]::ReadAllText($acceptedFile, $utf8).Contains('scope=partial')) 'accepted.txt без scope=partial'
                $runReport = Join-Path $red.RunDir 'report.txt'
                if (Test-Path -LiteralPath $runReport) { Check ([System.IO.File]::ReadAllText($runReport, $utf8).Contains('FAIL - не прошло утверждение')) 'в report.txt нет подписи вида падения' }
            }
            $again = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @($unitMinusFails) }
            Check-Common $again; Check-Verdict $again 'RED' 1
            Check-Step $again 'Модульные тесты' 'FAIL'
        }
    },
    @{
        Name = 'gate-unittests-keep-accept-failures'
        Text = 'модульные тесты: после вердикта «Оставить и принять» - тот же вопрос про падения, «нет» - падение остаётся новым, scope=partial'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            Check-Verdict $r 'GREEN' 0
            $file = Add-InboxFile $sb $cfeName
            $red = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Ask' -f $file) -Fake @{ unittests = @($unitMinusFails) } -Answers @(
                @{ Kind = 'one'; Header = 'оставить или откатить'; Item = '^Оставить и принять новое в эталон' },
                @{ Kind = 'confirm'; Header = 'падают модульные тесты'; Yes = $false })
            Check-Common $red; Check-Verdict $red 'RED' 1
            if ($red.RunDir) {
                $acceptedFile = Join-Path $red.RunDir 'accepted.txt'
                Check ((Test-Path -LiteralPath $acceptedFile) -and [System.IO.File]::ReadAllText($acceptedFile, $utf8).Contains('scope=partial')) 'после «Оставить и принять» без падений нет scope=partial'
            }
            $again = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @($unitMinusFails) }
            Check-Common $again; Check-Verdict $again 'RED' 1
        }
    },
    @{
        Name = 'gate-unittests-gone-empty'
        Text = 'модульные тесты: тест пропал из отчёта и пустой отчёт - красный (сверка с запланированными), эталон тестов не теряет записи'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            Check-Verdict $r 'GREEN' 0
            $baselineFile = Join-Path $sb 'baseline\erp_temp_test\unittests.txt'
            $onlyOne = @{ cases = @(@{ module = 'ОМ_Пример'; method = 'Сложение'; name = 'Сложение двух чисел'; status = 'ok' }) }
            $gone = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @($onlyOne) }
            Check-Common $gone
            Check-Step $gone 'Модульные тесты' 'FAIL'
            Check ([System.IO.File]::ReadAllText($baselineFile, $utf8).Contains('ОМ_Пример.Вычитание')) 'пропавший из отчёта тест выпал из эталона'
            $empty = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{ unittests = @(@{ cases = @() }) }
            Check-Common $empty
            Check-Step $empty 'Модульные тесты' 'FAIL'
            Check ([System.IO.File]::ReadAllText($baselineFile, $utf8).Contains('ОМ_Пример.Сложение')) 'после пустого отчёта эталон тестов потерял записи'
        }
    },
    @{
        Name = 'gate-unittests-edited-in-temp'
        Text = 'модульные тесты: в temp правили в конфигураторе, а файлы новые - вопрос; «Забрать из temp» кладёт правку в файлы и архив, загрузки нет; дальше без вопросов'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $source = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $fake = @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Verdict $r 'GREEN' 0
            # Правка в «конфигураторе temp» - в базе подставной 1С; и новые файлы тестов (новый комплект).
            $stored = Join-Path $sb 'fake\ext\Тесты\CommonModules\ОМ_Пример\Ext\Module.bsl'
            [System.IO.File]::AppendAllText($stored, "`r`n// правка в конфигураторе", $utf8)
            [System.IO.File]::AppendAllText((Join-Path $source 'CommonModules\ОМ_Пример\Ext\Module.bsl'), "`r`n// правка в файлах", $utf8)
            $q = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'правили в конфигураторе'; Item = '^Забрать тесты' })
            Check-Common $q; Check-Verdict $q 'GREEN' 0
            Check ((Get-Calls $q @('/LoadConfigFromFiles', '-Extension Тесты')).Count -eq 1) 'после «Забрать» тесты всё равно загружены из файлов'
            $text = [System.IO.File]::ReadAllText((Join-Path $source 'CommonModules\ОМ_Пример\Ext\Module.bsl'), $utf8)
            Check ($text.Contains('правка в конфигураторе') -and -not $text.Contains('правка в файлах')) 'в файлах тестов не то, что в temp'
            Check (@(Get-ChildItem -LiteralPath (Join-Path $sb 'out') -Filter 'Тесты_*.zip' -ErrorAction SilentlyContinue).Count -eq 1) 'нет архива для отправки в out'
            Check (@(Get-ChildItem -LiteralPath (Join-Path $sb 'tests\.old') -Directory -ErrorAction SilentlyContinue).Count -eq 1) 'прежние файлы тестов не сохранены в tests\.old'
            if ($q.RunDir) { Check (Test-Path -LiteralPath (Join-Path $q.RunDir 'unittests\Тесты-temp-before')) 'нет копии тестов temp в папке прогона' }
            $third = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $third; Check-Verdict $third 'GREEN' 0
            Check ($null -eq (Get-Step $third 'Тесты: загрузить')) 'после «Забрать» снова шаг загрузки тестов'
        }
    },
    @{
        Name = 'menu-unittests-new-take-run'
        Text = 'меню «Тесты»: новый тест по шаблону в файлах, проверка описаний, прогон одного теста из карточки, забрать из temp'
        Run = {
            param($Name)
            $config = @{ UnitTestExtensions = @('Тесты'); UnitTestAuthor = 'Тестов А.Б.' }
            $sb = New-Sandbox $Name -Config $config
            $source = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $fake = @{ absent = @('Тесты'); unittests = @($unitAllOk) }
            $r = Invoke-Script -Sandbox $sb -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Модульные тесты' },
                @{ Kind = 'one'; Header = 'Модульные тесты \(YAxUnit\)'; Item = '^Новый тест' },
                @{ Kind = 'one'; Header = 'в какой модуль'; Item = '^ОМ_Пример' },
                @{ Kind = 'text'; Header = 'Имя процедуры теста'; Text = 'Умножение' },
                @{ Kind = 'text'; Header = '^@Тест'; Text = 'Умножение двух чисел' },
                @{ Kind = 'text'; Header = '^@Проверяет'; Text = 'CommonModule.Пример.Умножить' },
                @{ Kind = 'text'; Header = '^@Как'; Text = 'умножаем 2 на 3' },
                @{ Kind = 'text'; Header = '^@Зачем'; Text = 'проверка меню' },
                @{ Kind = 'text'; Header = '^@Теги'; Text = '' },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться к тестам' },
                @{ Kind = 'one'; Header = 'Модульные тесты \(YAxUnit\)'; Item = '^Проверить описания' },
                @{ Kind = 'one'; Header = 'Модульные тесты \(YAxUnit\)'; Item = '^Список тестов' },
                @{ Kind = 'one'; Header = '^Тесты \('; Item = 'ОМ_Пример\.Сложение' },
                @{ Kind = 'one'; Header = 'Сложение двух чисел'; Item = '^Прогнать только этот' },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться к тестам' },
                @{ Kind = 'one'; Header = '^Тесты \('; Cancel = $true },
                @{ Kind = 'one'; Header = 'Модульные тесты \(YAxUnit\)'; Item = '^Забрать тесты' },
                @{ Kind = 'one'; Header = 'Посмотрел'; Item = '^Вернуться к тестам' },
                @{ Kind = 'one'; Header = 'Модульные тесты \(YAxUnit\)'; Item = '^Назад' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            $crash = @($r.Output | Where-Object { $_ -match '^Остановлено: |ParserError|Не получилось' })
            Check ($crash.Count -eq 0) ("ошибка: " + (($crash | Select-Object -First 3) -join ' | '))
            # Прогон одного теста: фильтр YAxUnit - только он; загрузились файлы с новым тестом (его в temp не было).
            $runs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'tests-runs') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*-run' })
            Check ($runs.Count -eq 1) ("служебных прогонов тестов {0}, ждали 1" -f $runs.Count)
            if ($runs.Count -eq 1) {
                $json = [System.IO.File]::ReadAllText((Join-Path $runs[0].FullName 'unittests\yaxunit.json'), $utf8) | ConvertFrom-Json
                Check ((@($json.filter.tests) -join ',') -eq 'ОМ_Пример.Сложение') ("фильтр одного теста: {0}" -f (@($json.filter.tests) -join ','))
                Check ($json.filter.tests -is [array] -and $json.filter.extensions -is [array]) 'filter.tests и filter.extensions в настройках YAxUnit - не массивы JSON'
            }
            Check ((Get-Calls $r @('/LoadConfigFromFiles', '-Extension Тесты')).Count -eq 1) 'новые файлы тестов не загружены перед прогоном'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'baseline\erp_temp_test\unittests.txt'))) 'прогон одного теста записал эталон'
            # Забрали из temp: в файлах - то, что загружено (с новым тестом), в out - архив.
            $text = [System.IO.File]::ReadAllText((Join-Path $source 'CommonModules\ОМ_Пример\Ext\Module.bsl'), $utf8)
            Check ($text.Contains('// @Тест Умножение двух чисел') -and $text.Contains('.ДобавитьТест("Умножение", "Умножение двух чисел");')) 'новый тест не в файлах'
            Check ($text -match '// @Автор Тестов А\.Б\. \d{8}') 'автор нового теста без даты'
            Check (@(Get-ChildItem -LiteralPath (Join-Path $sb 'out') -Filter 'Тесты_*.zip' -ErrorAction SilentlyContinue).Count -eq 1) 'нет архива «Забрать тесты»'
        }
    },
    @{
        Name = 'deploy-unittest-extension-guard'
        Text = 'deploy: тестовое расширение в DeployExtensions - отказ, в рабочую тесты не уходят'
        Run = {
            param($Name)
            $config = @{}
            foreach ($key in $deployConfig.Keys) { $config[$key] = $deployConfig[$key] }
            $config['DeployExtensions'] = @('Адаптация', 'Тесты')
            $sb = New-Sandbox $Name -Config $config
            [System.IO.File]::WriteAllLines((Join-Path $sb 'config.site.psd1'), [string[]]@('@{', "    UnitTestExtensions = @('Тесты')", '}'), $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com (New-ComState)
            Check ($r.ExitCode -ne 0) 'deploy с тестовым расширением в DeployExtensions не остановился'
            Check (@($r.Output | Where-Object { $_ -match 'тестовое расширение' }).Count -gt 0) 'нет объяснения про тестовое расширение'
            Check (@($r.Calls | Where-Object { $_.Line.Contains('/LoadCfg') }).Count -eq 0) 'deploy что-то загружал'
        }
    },
    @{
        Name = 'settings-site-not-shadowed'
        Text = 'настройки: пустое значение в config.psd1 не закрывает config.site.psd1 (убирается), умолчание для ключа площадки не дописывается; гейт берёт значение площадки'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ ContractorExtensions = @() }
            [System.IO.File]::WriteAllLines((Join-Path $sb 'config.site.psd1'), [string[]]@('@{', "    ContractorExtensions = @('Доработки')", "    UnitTestAuthor = 'Тестов А.Б.'", '}'), $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Script 'settings.ps1' -Answers @(@{ Kind = 'one'; Header = '^Настройки: '; Item = '^Готово$' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            $config = Import-PowerShellDataFile -LiteralPath (Join-Path $sb 'config.psd1')
            Check (-not $config.ContainsKey('ContractorExtensions')) 'пустой ContractorExtensions остался в config.psd1 и закрывает настройку площадки'
            Check (-not $config.ContainsKey('UnitTestAuthor')) 'умолчание UnitTestAuthor дописано поверх настройки площадки'
            Check ($config.ContainsKey('ReleaseJobsLock')) 'обычные умолчания не дописаны'
        }
    },
    @{
        Name = 'gate-publish-run-report'
        Text = 'итог прогона в GitHub (RunReportRepo): зелёный - событие gate-run «final» с итогом, токен только в заголовке; нет связи - прогон не портится, итог уходит при следующем запуске'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ RunReportRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt' }
            New-Item -ItemType Directory -Path (Join-Path $sb 'secrets') -Force | Out-Null
            $secret = 'tok-секрет-456'
            [System.IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), (ConvertFrom-SecureString -SecureString (ConvertTo-SecureString $secret -AsPlainText -Force)))
            $http = Join-Path $sb 'fake-http'
            New-Item -ItemType Directory -Path $http -Force | Out-Null
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            $sent = @(Get-ChildItem -LiteralPath $http -Filter 'dispatch-*.json' | Sort-Object Name)
            Check ($sent.Count -eq 1) ("событий {0}, ждали 1" -f $sent.Count)
            if ($sent.Count -ge 1) {
                $raw = [System.IO.File]::ReadAllText($sent[0].FullName, $utf8)
                $dispatchEvent = $raw | ConvertFrom-Json
                Check ($dispatchEvent.event_type -eq 'gate-run') ("событие {0}, ждали gate-run" -f $dispatchEvent.event_type)
                Check ($dispatchEvent.client_payload.stage -eq 'final' -and $dispatchEvent.client_payload.verdict -eq 'GREEN') ("этап {0}, вердикт {1}" -f $dispatchEvent.client_payload.stage, $dispatchEvent.client_payload.verdict)
                if ($r.RunDir) { Check ($dispatchEvent.client_payload.run -eq (Split-Path -Leaf $r.RunDir)) 'в событии не тот прогон' }
                Check (([string]$dispatchEvent.client_payload.body) -match 'ЗЕЛЁНЫЙ' -and ([string]$dispatchEvent.client_payload.body) -match 'summary\.txt' -and ([string]$dispatchEvent.client_payload.body) -match 'Самопроверка') 'в тексте нет вердикта или итога'
                Check (-not $raw.Contains($secret)) 'токен в теле события'
            }
            $requests = [System.IO.File]::ReadAllText((Join-Path $http 'requests.log'), $utf8)
            Check ($requests -match 'POST https://api\.github\.com/repos/owner/repo/dispatches токен=да') 'событие ушло не туда или без токена'
            Check (@($r.Output | Where-Object { $_ -match [regex]::Escape($secret) }).Count -eq 0) 'токен в выводе'
            if ($r.RunDir) {
                $state = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'publish.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($state.sent -eq 'final') 'publish.json: не отмечено, что итог ушёл'
            }
            # Нет связи: прогон тот же зелёный, итог не ушёл - и уходит при следующем запуске.
            [System.IO.File]::WriteAllText((Join-Path $http 'dispatch-fail.txt'), 'x')
            Reset-FakeState $sb
            $offline = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $offline; Check-Verdict $offline 'GREEN' 0
            Check (@($offline.Output | Where-Object { $_ -match 'в GitHub не ушёл' }).Count -gt 0) 'не сказано, что итог не ушёл'
            Remove-Item -LiteralPath (Join-Path $http 'dispatch-fail.txt') -Force
            Reset-FakeState $sb
            $next = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $next
            $runsSent = @(Get-ChildItem -LiteralPath $http -Filter 'dispatch-*.json' | ForEach-Object { [string](([System.IO.File]::ReadAllText($_.FullName, $utf8) | ConvertFrom-Json).client_payload.run) })
            if ($offline.RunDir) { Check ($runsSent -contains (Split-Path -Leaf $offline.RunDir)) 'итог прогона без связи не ушёл при следующем запуске' }
            if ($next.RunDir) { Check ($runsSent -contains (Split-Path -Leaf $next.RunDir)) 'итог следующего прогона не ушёл' }
        }
    },
    @{
        Name = 'gate-publish-crash-broken'
        Text = 'итог в GitHub при любом исходе: прогон остановлен (отмена на вопросе) - событие «crash» с причиной и шагами; прогон оборвался (процесса нет, итог не ушёл) - при следующем запуске событие «broken»'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ RunReportRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt' }
            New-Item -ItemType Directory -Path (Join-Path $sb 'secrets') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), (ConvertFrom-SecureString -SecureString (ConvertTo-SecureString 'tok-789' -AsPlainText -Force)))
            $http = Join-Path $sb 'fake-http'
            New-Item -ItemType Directory -Path $http -Force | Out-Null
            # Прогон, который оборвался после вердикта: процесса с таким номером и временем старта нет.
            $broken = Join-Path $sb 'runs\20000101-000000'
            New-Item -ItemType Directory -Path $broken -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $broken 'pid.txt'), '999999|2000-01-01T00:00:00.0000000+03:00')
            [System.IO.File]::WriteAllText((Join-Path $broken 'publish.json'), '{"wanted":"verdict","sent":"verdict","message":""}')
            [System.IO.File]::WriteAllText((Join-Path $broken 'run.log'), "00:00:01 загрузка`r`n", $utf8Bom)
            # Прогон без pid.txt (до включения отправки) - его не трогаем.
            New-Item -ItemType Directory -Path (Join-Path $sb 'runs\19990101-000000') -Force | Out-Null
            $file = Add-InboxFile $sb $cfeName
            $busy = 'Ошибка блокировки информационной базы для конфигурирования. С этой информационной базой уже работает конфигуратор: компьютер: pc1, сеанс: 5'
            $fake = @{ designer = @(@{ match = @('/LoadCfg', 'Адаптация'); exit = 1; log = $busy; times = 1 }) }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}"' -f $file) -Fake $fake -Answers @(
                @{ Kind = 'one'; Header = 'Открыт конфигуратор'; Item = '^Отмена' })
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.ExitCode -ne 0) 'прогон не завершился после отмены'
            $events = @(Get-ChildItem -LiteralPath $http -Filter 'dispatch-*.json' | Sort-Object Name | ForEach-Object { ([System.IO.File]::ReadAllText($_.FullName, $utf8) | ConvertFrom-Json).client_payload })
            $brokenEvents = @($events | Where-Object { [string]$_.run -eq '20000101-000000' })
            Check ($brokenEvents.Count -eq 1 -and [string]$brokenEvents[0].stage -eq 'broken' -and ([string]$brokenEvents[0].body) -match 'ОБОРВАЛСЯ') 'оборвавшийся прогон не ушёл как «broken»'
            Check (@($events | Where-Object { [string]$_.run -eq '19990101-000000' }).Count -eq 0) 'ушёл прогон без pid.txt (до включения отправки)'
            $crashEvents = @($events | Where-Object { [string]$_.stage -eq 'crash' })
            Check ($crashEvents.Count -eq 1) ("событий crash {0}, ждали 1" -f $crashEvents.Count)
            if ($crashEvents.Count -eq 1) {
                $body = [string]$crashEvents[0].body
                Check ($body -match 'ОСТАНОВЛЕН' -and $body -match 'Причина:.*отменено пользователем') 'в событии нет причины остановки'
                Check ($body -match 'run\.log') 'в событии нет конца run.log'
                if ($r.RunDir) { Check ([string]$crashEvents[0].run -eq (Split-Path -Leaf $r.RunDir)) 'crash не того прогона' }
            }
        }
    },
    # ** Хлебников С.Ю. 20261124 Полный путь от двух вызовов deploy.ps1 до закрытой ветки и досылки.
    @{
        Name = 'gate-operation-live'
        Text = 'начало подготовки видно в GitHub до завершения процесса, итог публикуется автоматически'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{PublishOperations=$true;RunFilesRepo='owner/ext'}
            $gh = Get-FakeGh $sb
            . (Join-Path $sb 'operations.ps1')
            $config = Join-Path $sb 'config.psd1'
            $env:CI_FAKE_GITHUB = Join-Path $sb 'fake-github'
            try {
                $operation = Start-GateOperation (Import-PowerShellDataFile $config) $config 'Prepare'
                $id = Split-Path -Leaf $operation.Dir
                $remotePath = 'operations/' + $id
                $deadline = (Get-Date).AddSeconds(30)
                do {
                    Start-Sleep -Milliseconds 250
                    $head = (Get-GhHead $gh 'gate-runs').Sha
                    if ($head) { $tree = Get-GhFiles $gh $head; if ($tree.ContainsKey($remotePath + '/00000-start.json')) { break } }
                } while ((Get-Date) -lt $deadline)
                Check ([bool]$head -and $tree.ContainsKey($remotePath + '/00000-start.json')) 'начало не пришло при живом процессе'
            } finally {
                if ($operation) { Write-OperationEvent $operation 'finish' @{status='completed';exitCode=0} }
                Remove-Item -LiteralPath env:CI_FAKE_GITHUB -ErrorAction SilentlyContinue
            }
            $deadline = (Get-Date).AddSeconds(30)
            do {
                Start-Sleep -Milliseconds 250
                $tree = Get-GhFiles $gh (Get-GhHead $gh 'gate-runs').Sha
                if ($tree.ContainsKey($remotePath + '/00001-finish.json')) { break }
            } while ((Get-Date) -lt $deadline)
            Check ($tree.ContainsKey($remotePath + '/00001-finish.json')) 'итог не пришёл после завершения'
            & {
                . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused-config')
                $RunFilesMaxCount = 1
                $dir = Join-Path $sb 'many-files'
                $null = [IO.Directory]::CreateDirectory($dir)
                [IO.File]::WriteAllText((Join-Path $dir 'aaa.log'), 'первый по алфавиту')
                [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), '{}')
                $list = Get-RunFileList -Dir $dir -Id '20010101-000000' -Secrets @()
                Check ($list.Files.Count -eq 1 -and $list.Files[0].Path -like '*/verdict.json') 'вердикт потерялся при лимите публикации'
            }
        }
    }
    @{
        Name = 'gate-operation-journal'
        Text = 'операции из deploy.ps1: отправка успешного чтения и отказа, обрыв, повтор, старый результат применения и защита пароля'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{PublishOperations=$true; RunFilesRepo='owner/ext'; UnlockCode='night"gate-password'}
            $gh = Get-FakeGh $sb
            $main = (Get-GhHead $gh 'main').Sha
            $pass = Join-Path $sb 'secrets\github.txt'
            [IO.File]::Move($pass, $pass + '.offline')
            $ok = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-BaseState'
            Check ($ok.ExitCode -eq 0) ('чтение состояния: ' + $ok.Output)
            $menu = Invoke-Script -Sandbox $sb -Answers @(
                @{Kind='one';Header='Гейт расширений';Item='Настройки гейта'},
                @{Kind='one';Header='^Настройки: ';Item='^Готово$'})
            Check ($menu.ExitCode -eq 0 -and $menu.Unexpected.Count -eq 0) 'из главного меню не отработали настройки'
            $bad = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-CloseBase -OpenBase'
            Check ($bad.ExitCode -ne 0) 'операция с противоречащими ключами стала успешной'
            $dep = Join-Path $sb 'deploy\20010101-120000'
            $null = [IO.Directory]::CreateDirectory($dep)
            [IO.File]::WriteAllText((Join-Path $dep 'deploy.json'), '{"runId":"20010101-120000","base":"erp_base","time":"2001-01-01T12:00:00","mode":"prepared","outcome":"updated","riskReason":"private-text","gate":{"run":"20010101-100000","verdict":"GREEN","kitSource":"git test"},"extensions":[{"name":"Demo","newVersion":"20261124.030000"}]}')
            # ** Хлебников С.Ю. 20261124 У прежней версии итог уже отправлен, подробности остаются на диске завода.
            $prior = Join-Path $sb 'deploy\20010101-125900'
            $previous = Join-Path $sb 'deploy\operations\history-20010101-125900'
            $null = [IO.Directory]::CreateDirectory((Join-Path $prior 'actions'))
            $null = [IO.Directory]::CreateDirectory($previous)
            [IO.File]::WriteAllText((Join-Path $previous '00000-release.json.sent'), '{}')
            $oldFailure = @{ outcome='actionsFailed'; base='erp_base'; mode='prepared'; time='2001-01-01T12:59:00'
                actions=@{ids=@('20010101-01-Тест');result='..\secrets\github.txt'}
                riskReason='private-text' }
            [IO.File]::WriteAllText((Join-Path $prior 'deploy.json'), ($oldFailure | ConvertTo-Json -Depth 4),$utf8)
            [IO.File]::WriteAllLines((Join-Path $prior 'actions\result.txt'), [string[]]@(
                'user=Пользователь теста','log=private-text','action=20010101-01-Тест|failed|Профиль не найден (tok-git) {Модуль(15)}:private-text',
                'action=20010101-02-Чужое|notrun','status=failed'),$utf8)
            # ** Хлебников С.Ю. 20261124 конец
            $orphan = Join-Path $sb ('deploy\operations\20010101-100000-' + ('a' * 32))
            $null = [IO.Directory]::CreateDirectory($orphan)
            [IO.File]::WriteAllText((Join-Path $orphan 'pid.txt'), '2147483646|unknown')
            [IO.File]::WriteAllText((Join-Path $orphan '00000-start.json'), '{"operation":"Prepare","event":"start"}')
            [IO.File]::WriteAllText((Join-Path $orphan '00001-step.json'), '{"title":"tok-git"}')
            [IO.File]::WriteAllText((Join-Path $orphan '00002-step.json'), (ConvertTo-Json @{title='night"gate-password'} -Compress))
            [IO.File]::Move($pass + '.offline', $pass)
            $env:CI_FAKE_GITHUB = Join-Path $sb 'fake-github'
            try {
                # ** Хлебников С.Ю. 20261124 Фоновый отправитель может уже владеть блокировкой после восстановления доступа.
                $deadline = [Diagnostics.Stopwatch]::StartNew()
                $delivered = Join-Path $sb 'deploy\operations\history-20010101-120000\00000-release.json.sent'
                do {
                    & (Join-Path $sb 'publish.ps1') -WatchOperations
                    if ([IO.File]::Exists($delivered)) { break }
                    Start-Sleep -Milliseconds 150
                } while ($deadline.Elapsed.TotalSeconds -lt 30)
                Check ([IO.File]::Exists($delivered)) 'отправитель не подтвердил публикацию истории'
                # ** Хлебников С.Ю. 20261124 конец
                $head = (Get-GhHead $gh 'gate-runs').Sha
                Check ([bool]$head) 'ветка журнала не создана'
                $files = Get-GhFiles -Gh $gh -Commit $head
                $events = @(foreach ($path in $files.Keys) {
                    Check ($path.StartsWith('operations/')) 'журнал изменил файл другой операции гейта'
                    $body = $utf8.GetString((Get-GhBlob $gh $files[$path]))
                    Check (-not ($body.Contains('tok-git') -or $body.Contains('gate-password') -or $body.Contains('private-text'))) 'в Git попал секрет или причина выпуска'
                    if ($path -match '/\d+-(start|step|result|finish|release|warn|fail|crash|log)\.json$') { $body | ConvertFrom-Json }
                })
                $finish = @($events | Where-Object { $_.PSObject.Properties['event'] -and $_.event -eq 'finish' })
                Check (@($finish | Where-Object { $_.operation -eq 'BaseState' -and $_.status -eq 'completed' }).Count -eq 1) 'нет результата чтения'
                Check (@($finish | Where-Object { $_.operation -eq 'CloseBase' -and $_.status -eq 'failed' }).Count -eq 1) 'нет результата ошибки'
                Check (@($finish | Where-Object status -eq 'interrupted').Count -eq 1) 'нет состояния оборвавшейся операции'
                $waiting = @($events | Where-Object { $_.event -eq 'step' -and $_.operation -eq 'settings' -and $_.PSObject.Properties['status'] -and $_.status -eq 'waitingForOperator' })
                Check ($waiting.Count -gt 0) 'дочерние настройки не показали ожидание оператора'
                # ** Хлебников С.Ю. 20261124 Публикуется результат действий из старого выпуска без служебного стека.
                $actionDetail = @($events | Where-Object { $_.event -eq 'result' -and $_.PSObject.Properties['actions'] })
                Check ($actionDetail.Count -eq 1) 'не досланы подробности уже отправленного выпуска'
                Check (-not $actionDetail[0].PSObject.Properties['user'] -and -not $actionDetail[0].PSObject.Properties['reason']) 'опубликованы имя пользователя или свободный текст диагностики'
                Check (@($actionDetail[0].actions).Count -eq 1 -and $actionDetail[0].actions[0].status -eq 'failed') 'подмешан результат незаявленного действия'
                # ** Хлебников С.Ю. 20261124 конец
                $history = @($events | Where-Object event -eq 'release')
                Check ($history.Count -eq 1 -and $history[0].outcome -eq 'updated' -and $history[0].gate.verdict -eq 'GREEN' -and $history[0].extensions[0].newVersion -eq '20261124.030000') 'старый выпуск не восстановлен из deploy.json'
                & (Join-Path $sb 'publish.ps1') -WatchOperations
                Check ((Get-GhHead $gh 'gate-runs').Sha -eq $head) 'досылка продублировала события'
                Check ((Get-GhHead $gh 'main').Sha -eq $main) 'изменился main'
            } finally { Remove-Item -LiteralPath env:CI_FAKE_GITHUB -ErrorAction SilentlyContinue }
        }
    }
    @{
        Name = 'gate-publish-run-files'
        Text = 'файлы прогона в git (RunFilesRepo): текстовые файлы папки прогона - в ветку-сироту gate-runs, папка runs/<прогон>, README.md и latest.txt, ссылка в итоге, main не тронут; файлы не ушли - досылаются следующим запуском; двоичные и файл с токеном не выкладываются, README.md говорит почему'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ RunReportRepo = 'owner/repo'; RunFilesRepo = 'owner/ext'; GitHubTokenPassFile = 'secrets\github.txt'; UnlockCode = '307' }
            . (Join-Path $sb 'operation-report.ps1')
            New-Item -ItemType Directory -Path (Join-Path $sb 'secrets') -Force | Out-Null
            $secret = 'tok-файлы-прогона-321'
            [System.IO.File]::WriteAllText((Join-Path $sb 'secrets\github.txt'), (ConvertFrom-SecureString -SecureString (ConvertTo-SecureString $secret -AsPlainText -Force)))
            $http = Join-Path $sb 'fake-http'
            New-Item -ItemType Directory -Path $http -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $sb 'fake-github') -Force | Out-Null
            $gh = Get-FakeGh $sb
            $seedFile = [pscustomobject]@{ Path = 'README.md'; Bytes = $utf8.GetBytes('Репозиторий расширений') }
            $seed = New-GhCommit -Gh $gh -Parent '' -Changes @($seedFile) -Message 'Начальный коммит'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $seed -Create

            # Ещё нет вердикта. Проверяем отправку в отдельную ветку и отсев строки с паролем.
            $liveId = '20200101-010203'
            $liveDir = Join-Path $sb ('runs\' + $liveId)
            New-Item -ItemType Directory -Path $liveDir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $liveDir 'operation-route.txt'), 'owner/ext|gate-runs', $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $liveDir 'pid.txt'), ('{0}|{1}' -f $PID, (Get-Process -Id $PID).StartTime.ToString('o')), $utf8Bom)
            [IO.File]::WriteAllLines((Join-Path $liveDir 'run.log'), @('12:00:00 Началась проверка', "12:00:01 значение $secret"), $utf8Bom)
            $worker = Start-Job -ArgumentList $sb, $liveDir -ScriptBlock {
                param($sandbox, $dir)
                $env:CI_FAKE_GITHUB = Join-Path $sandbox 'fake-github'
                & (Join-Path $sandbox 'publish.ps1') -WatchProgress -RunDir $dir
            }
            try {
                $deadline = (Get-Date).AddSeconds(20)
                do {
                    Start-Sleep -Milliseconds 200
                    $liveHead = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
                } while (-not $liveHead -and (Get-Date) -lt $deadline -and $worker.State -eq 'Running')
                Check ([bool]$liveHead) 'промежуточный файл не появился до вердикта'
                if ($liveHead) {
                    $liveFiles = (Read-GhFakeCommit $gh $liveHead).Files
                    $blob = $liveFiles['live/' + $liveId + '.txt']
                    $body = $utf8.GetString((Get-GhBlob $gh $blob))
                    Check ($body.Contains('Началась проверка') -and -not $body.Contains($secret)) 'нарушена фильтрация промежуточного журнала'
                    Check (-not $liveFiles.ContainsKey('runs/latest.txt')) 'промежуточный отчёт обновил указатель итогов'
                }
            } finally { Remove-Job $worker -Force }
            $profileDir = New-Item -ItemType Directory -Path (Join-Path $sb 'profiles') -Force
            $profileText = [IO.File]::ReadAllText((Join-Path $sb 'config.psd1'), $utf8)
            $profileText = $profileText.Insert($profileText.IndexOf('@{') + 2, [Environment]::NewLine + '    RunProgressToGit = $true' + [Environment]::NewLine)
            [IO.File]::WriteAllText((Join-Path $profileDir.FullName 'live.psd1'), $profileText, $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Arguments '-Config profiles\live.psd1 -OnNotGreen Keep'
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            $id = ''
            if ($r.RunDir) { $id = Split-Path -Leaf $r.RunDir }
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $seed) 'файлы прогона тронули main'
            $deadline = (Get-Date).AddSeconds(40)
            do {
                $head = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
                if ($head -and $r.RunDir) {
                    $sentState = Join-Path $r.RunDir 'publish.json'
                    $tree = (Read-GhFakeCommit $gh $head).Files
                    if ($tree.ContainsKey(('live/{0}.txt' -f $id)) -and [IO.File]::Exists($sentState)) {
                        $published = (Read-GateReportText $sentState) | ConvertFrom-Json
                        if ($published.sent -eq 'final' -and $published.filesSent -eq 'final') { break }
                    }
                }
                Start-Sleep -Milliseconds 200
            } while ((Get-Date) -lt $deadline)
            Check ([bool]$head) 'нет ветки gate-runs'
            if ($head -and $id) {
                Check (-not (Get-GhFakeAncestors $gh $head).ContainsKey($seed)) 'ветка gate-runs ответвлена от main, а должна быть сиротой'
                $files = (Read-GhFakeCommit $gh $head).Files
                Check ($files.ContainsKey(('live/{0}.txt' -f $id))) 'прогон с относительным профилем не выложил промежуточный журнал'
                foreach ($path in @('report.txt', 'summary.txt', 'run.log', 'verdict.json', 'timeline.txt', 'selfcheck-groups.txt', 'README.md')) {
                    Check ($files.ContainsKey(('runs/{0}/{1}' -f $id, $path))) ('в ветке нет runs/{0}/{1}' -f $id, $path)
                }
                $latest = ''
                if ($files.ContainsKey('runs/latest.txt')) { $latest = ([System.Text.Encoding]::UTF8.GetString((Get-GhBlob $gh $files['runs/latest.txt']))).Trim() }
                Check ($latest -eq $id) ("runs/latest.txt: «{0}», ждали {1}" -f $latest, $id)
                Check (-not $files.ContainsKey('README.md')) 'в ветку gate-runs попали файлы main'
                foreach ($blob in @($files.Values)) {
                    Check (-not ([System.Text.Encoding]::UTF8.GetString((Get-GhBlob $gh $blob))).Contains($secret)) 'токен в выложенном файле'
                }
            }
            $sent = @(Get-ChildItem -LiteralPath $http -Filter 'dispatch-*.json' | Sort-Object Name)
            Check ($sent.Count -ge 1) 'итог прогона не ушёл'
            if ($sent.Count -ge 1 -and $id) {
                $body = [string](([System.IO.File]::ReadAllText($sent[$sent.Count - 1].FullName, $utf8) | ConvertFrom-Json).client_payload.body)
                Check ($body.Contains(('https://github.com/owner/ext/tree/gate-runs/runs/{0}' -f $id))) 'в итоге нет ссылки на файлы прогона'
            }
            if ($r.RunDir) {
                $statePath = Join-Path $r.RunDir 'publish.json'
                $state = [System.IO.File]::ReadAllText($statePath, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($state.filesSent -eq 'final') 'publish.json: не отмечено, что файлы ушли'
                # Итог ушёл, а файлы - нет (как без связи с git); в папке - новый текстовый файл, файл с токеном и двоичные.
                [System.IO.File]::WriteAllText($statePath, '{"wanted":"final","sent":"final","message":"","filesWanted":"final","filesSent":"","filesError":"нет связи"}', $utf8Bom)
                [System.IO.File]::WriteAllText((Join-Path $r.RunDir 'extra.txt'), 'дослано следующим запуском', $utf8Bom)
                [System.IO.File]::WriteAllText((Join-Path $r.RunDir 'leak.txt'), ('токен ' + $secret), $utf8Bom)
                $ansi = [System.Text.Encoding]::GetEncoding(1251)
                [System.IO.File]::WriteAllText((Join-Path $r.RunDir 'designer.log'), ('пароль ' + $secret), $ansi)
                [System.IO.File]::WriteAllText((Join-Path $r.RunDir 'clean.log'), 'обычный журнал', $ansi)
            $plan = "307`t2`tФорма/Документ.Пример`r`n308`t1`tКомпиляцияМодулей/Менеджер|Документы.Пример"
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'plan.txt'), $plan, $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'p000307.txt'), "@@piece=307`r`n@@journal`r`nАртикул 5030711, версия 1.307.0", $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'catalog.json'), '{"version":"2026307","count":307}', $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'connection.log'), '1cv8c.exe /UC"307"', $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'settings.json'), '{"UnlockCode":307}', $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'lock.log'), 'код разрешения входа: 307', $ansi)
            [IO.File]::WriteAllText((Join-Path $r.RunDir 'bare.txt'), '307', $utf8Bom)
                New-Item -ItemType Directory -Path (Join-Path $r.RunDir 'epf') -Force | Out-Null
                [System.IO.File]::WriteAllBytes((Join-Path $r.RunDir 'epf\old.txt'), [byte[]]@(65, 66))
                [System.IO.File]::WriteAllBytes((Join-Path $r.RunDir 'saved.cfe'), [byte[]]@(0, 1, 2, 3))
            }
            Reset-FakeState $sb
            $next = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Common $next
            Check (@($next.Output | Where-Object { $_ -match [regex]::Escape($secret) }).Count -eq 0) 'токен в выводе'
            Check (@($next.Output | Where-Object { $_ -match 'нашёлся секрет' }).Count -gt 0) 'не сказано, что в файле прогона нашёлся секрет'
            $head = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
            if ($head -and $id) {
                $files = (Read-GhFakeCommit $gh $head).Files
                Check ($files.ContainsKey(('runs/{0}/extra.txt' -f $id))) 'файлы прогона, не ушедшие в прошлый раз, не досланы'
                Check (-not $files.ContainsKey(('runs/{0}/leak.txt' -f $id))) 'выложен файл с токеном'
                Check (-not $files.ContainsKey(('runs/{0}/designer.log' -f $id))) 'выложен журнал Windows-1251 с секретом'
                Check ($files.ContainsKey(('runs/{0}/clean.log' -f $id))) 'чистый журнал Windows-1251 пропущен'
                foreach ($ordinary in @('plan.txt', 'p000307.txt', 'catalog.json')) {
                    $path = 'runs/{0}/{1}' -f $id, $ordinary
                    Check ($files.ContainsKey($path)) ("Короткий код в числовых данных помешал выгрузить {0}" -f $ordinary)
                    if ($files.ContainsKey($path)) {
                        Check ([Convert]::ToBase64String((Get-GhBlob $gh $files[$path])) -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $r.RunDir $ordinary)))) ("Изменились данные {0}" -f $ordinary)
                    }
                }
                foreach ($sensitive in @('connection.log', 'settings.json', 'lock.log', 'bare.txt')) {
                    Check (-not $files.ContainsKey(('runs/{0}/{1}' -f $id, $sensitive))) ("Опубликован файл с кодом входа {0}" -f $sensitive)
                }
                Check (-not $files.ContainsKey(('runs/{0}/saved.cfe' -f $id)) -and -not $files.ContainsKey(('runs/{0}/epf/old.txt' -f $id))) 'выложены двоичные файлы или папка epf'
                $readmeKey = 'runs/{0}/README.md' -f $id
                $readme = ''
                if ($files.ContainsKey($readmeKey)) { $readme = [System.Text.Encoding]::UTF8.GetString((Get-GhBlob $gh $files[$readmeKey])) }
                Check ($readme.Contains('leak.txt') -and $readme.Contains('секрет')) 'в README.md нет, что leak.txt не выложен из-за секрета'
                Check (-not $readme.Contains($secret)) 'токен в README.md'
                $state = [System.IO.File]::ReadAllText((Join-Path $r.RunDir 'publish.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($state.filesSent -eq 'final') 'publish.json: дослав файлы, не отмечено, что они ушли'
                if ($next.RunDir) {
                    $nextId = Split-Path -Leaf $next.RunDir
                    Check ($files.ContainsKey(('runs/{0}/summary.txt' -f $nextId))) 'файлы следующего прогона не ушли'
                    $latest = ''
                    if ($files.ContainsKey('runs/latest.txt')) { $latest = ([System.Text.Encoding]::UTF8.GetString((Get-GhBlob $gh $files['runs/latest.txt']))).Trim() }
                    Check ($latest -eq $nextId) ("runs/latest.txt после второго прогона: «{0}», ждали {1}" -f $latest, $nextId)
                }
            }
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $seed) 'второй прогон тронул main'
        }
    },
    @{
        Name = 'git-export'
        Text = '«Выгрузить temp в git»: первый снимок и следующая правка в отдельных PR, основная ветка сохраняет исходный коммит. Состав снимка, state.json и повтор без изменений.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $seed = (Get-GhHead -Gh $gh -Branch 'main').Sha
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $r -LocksExpected $false
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0: {1}" -f $r.ExitCode, (($r.Output | Select-Object -Last 3) -join ' | '))
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            Check ($head -eq $seed) 'первая выгрузка двинула main'
            $first = Read-GitStateFile $sb
            Check ($first.pendingNumber -eq 1 -and $first.pendingBranch -like 'temp/*') 'у первого снимка нет PR'
            Check ($first.commit -eq $first.pendingCommit -and $first.commit -ne $seed) 'коммит первого снимка не отмечен как pending'
            Check ((Get-GhHead -Gh $gh -Branch $first.pendingBranch).Sha -eq $first.commit) 'в PR первого снимка другой коммит'
            if ($first.commit) {
                $files = Get-GhFiles -Gh $gh -Commit $first.commit
                foreach ($path in @('README.md', '.gitattributes', 'extensions/Адаптация/Configuration.xml', 'extensions/Адаптация/CommonModules/АГБ_Общий/Ext/Module.bsl',
                        'extensions/Доработки/Configuration.xml', 'processings/Печать/Печать.xml', 'processings/Печать/Печать/Ext/ObjectModule.bsl', 'processings/manifest.json')) {
                    Check ($files.ContainsKey($path)) ("в первом снимке нет {0}" -f $path)
                }
                Check (@($files.Keys | Where-Object { $_ -match 'ConfigDumpInfo' }).Count -eq 0) 'ConfigDumpInfo.xml попал в git'
                Check ($files['README.md'] -eq (Get-GhFiles -Gh $gh -Commit $seed)['README.md']) 'гейт заменил README владельца'
            }
            # Владелец принял первый PR после CI. Следующая выгрузка идёт от принятого снимка.
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $first.commit
            $head = $first.commit
            Reset-FakeState $sb
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com
            Check-DeployCommon $same -LocksExpected $false
            Check (@($same.Output | Where-Object { $_ -match 'выгружать нечего' }).Count -eq 1) 'без правок не сказано «выгружать нечего»'
            Reset-FakeState $sb
            $pr = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps -Adapt 'Процедура Новая() КонецПроцедуры') } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'веткой temp/'; Yes = $true })
            Check-DeployCommon $pr -LocksExpected $false
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $head) 'выгрузка правок двинула main'
            $pulls = Join-Path $sb 'fake-github\pulls.txt'
            Check ((Test-Path -LiteralPath $pulls) -and ([System.IO.File]::ReadAllText($pulls, $utf8) -match "2`ttemp/\d{8}-\d{6}(-\d+)?`tmain`t")) 'нет pull request из temp/<время> в main'
            $state = Read-GitStateFile $sb
            Check ([int]$state.pendingNumber -eq 2 -and $state.commit -and $state.commit -ne $head) 'state.json: нет неслитого pull request с правками temp'
            if ($state.commit -and $head) {
                $path = 'extensions/Адаптация/CommonModules/АГБ_Общий/Ext/Module.bsl'
                Check ((Get-GhFiles -Gh $gh -Commit $state.commit)[$path] -ne (Get-GhFiles -Gh $gh -Commit $head)[$path]) 'в ветке temp правки нет'
            }
        }
    },
    @{
        Name = 'git-export-busy-designer'
        Text = 'До первого снимка temp можно отменить выгрузку или закрыть конфигуратор выбранной базы.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $com = New-ComState -Sessions @(
                @{ id = 7; base = 'erp_temp_test'; app = 'Designer'; user = 'Тест'; host = 'pc1' },
                @{ id = 8; base = 'erp_base'; app = 'Designer'; user = 'Тест'; host = 'pc2' },
                @{ id = 9; base = 'erp_temp_test'; app = '1CV8C'; user = 'Тест'; host = 'pc3' })
            $pick = @{ Kind = 'many'; Header = 'Первая выгрузка'; Indexes = @(0) }
            $busy = 'Открыт конфигуратор erp_temp_test'
            $cancel = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Com $com -Answers @(
                $pick, @{ Kind = 'one'; Header = $busy; Item = '^Отмена' })
            Check ($cancel.ExitCode -ne 0 -and $cancel.Unexpected.Count -eq 0 -and $cancel.UnusedAnswers -eq 0) 'выгрузка не отреагировала на отмену до первого снимка'
            Check ((Get-Calls $cancel @('/DumpConfigToFiles')).Count -eq 0) 'выгрузка началась до согласия'
            Check (@($cancel.ComLog | Where-Object { $_ -match 'TerminateSession' }).Count -eq 0) 'при отмене завершился сеанс'
            $save = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers @(
                $pick, @{ Kind = 'one'; Header = $busy; Item = '^Закрыть отсюда' },
                @{ Kind = 'confirm'; Header = 'веткой temp/'; Yes = $true })
            Check-DeployCommon $save -LocksExpected $false
            Check ($save.ExitCode -eq 0 -and (Get-Calls $save @('/DumpConfigToFiles')).Count -gt 0) 'после закрытия конфигуратора снимок не сделан'
            $stopped = @($save.ComLog | Where-Object { $_ -match 'TerminateSession' })
            Check ($stopped.Count -eq 1 -and $stopped[0] -match 'TerminateSession 7$') 'завершены посторонние сеансы'
        }
    },
    @{
        Name = 'git-export-guards'
        Text = 'Выгрузка в пустой репозиторий и ошибка создания PR останавливаются без записи в main и без принятого состояния.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Empty
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com
            Check ($r.ExitCode -ne 0 -and $r.Unexpected.Count -eq 0) 'пустой репозиторий не отклонён до выгрузки'
            Check (@($r.Output | Where-Object { $_ -match 'начальным коммитом' }).Count -eq 1) 'нет инструкции по созданию основной ветки'
            Check ((Get-GhHead -Gh $gh -Branch 'main').Empty) 'пустой репозиторий изменился'

            $file = [pscustomobject]@{ Path = 'README.md'; Bytes = $utf8.GetBytes('Начальный коммит владельца') }
            $seed = New-GhCommit -Gh $gh -Parent '' -Changes @($file) -Message 'Основная ветка'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $seed -Create
            # Файл журнала PR подставного GitHub недоступен для записи.
            New-Item -ItemType Directory -Path (Join-Path $sb 'fake-github\pulls.txt') | Out-Null
            Reset-FakeState $sb
            $fail = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check ($fail.ExitCode -ne 0 -and $fail.Unexpected.Count -eq 0) 'ошибка создания PR не остановила выгрузку'
            Check (@($fail.Output | Where-Object { $_ -match 'Снимок [a-f0-9]{40} в ветке temp/.+не подтверждено' }).Count -ge 1) 'нет ветки и SHA для восстановления PR'
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $seed) 'ошибка создания PR изменила main'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'git\ext\state.json'))) 'ошибка создания PR отмечена как успешная выгрузка'
        }
    },
    @{
        Name = 'git-import-menu-once'
        Text = 'Отказ в прямом CLI оставляет комплект незапущенным. Тот же план из главного меню запускает настоящий прогон сразу после выбора пункта.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $fake = @{ dumps = (New-GitDumps) }
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake $fake -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            Set-GhBranch $gh 'main' $base
            $path = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'
            $change = [pscustomobject]@{ Path = $path; Bytes = $utf8.GetBytes('Процедура ИзGit() КонецПроцедуры') }
            $head = New-GhCommit -Gh $gh -Parent $base -Changes @($change) -Message 'Правка одного модуля'
            Set-GhBranch $gh 'main' $head

            Reset-FakeState $sb
            $declined = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake $fake -Com $com -Answers @(
                @{ Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$false })
            Check-DeployCommon $declined -LocksExpected $false
            Check ($declined.ExitCode -eq 0 -and -not $declined.RunDir -and (Read-GitStateFile $sb).commit -eq $base) 'прямой вызов после отказа начал прогон или принял новый коммит'
            Check (@(Get-ChildItem -LiteralPath (Join-Path $sb 'git/ext') -Directory -Filter 'kit-*').Count -eq 0) 'при отказе от плана уже подготовлен комплект'
            Check ((Get-Calls $declined @('/LoadConfigFromFiles')).Count -eq 0) 'после отказа началась загрузка расширения'

            Reset-FakeState $sb
            $menu = Invoke-Script -Sandbox $sb -Fake $fake -Com $com -Answers @(
                @{ Kind='one'; Header='Гейт расширений'; Item='^Загрузить из git' },
                @{ Kind='one'; Header='Посмотрел'; Item='Вернуться в меню' },
                @{ Kind='one'; Header='Гейт расширений'; Item='^Выход' })
            Check-Common $menu
            Check-Verdict $menu 'GREEN' 0
            Check (@($menu.Output | Where-Object { $_ -match 'Загрузка изменит в erp_temp_test' }).Count -eq 1 -and
                @($menu.Output | Where-Object { $_.Contains('~ ' + $path) }).Count -eq 1) 'перед автоматической загрузкой в меню не показан план и изменённый модуль'
            Check ((Get-Calls $menu @('/LoadConfigFromFiles', '-Extension Доработки')).Count -eq 1) 'пункт меню не загрузил изменённое расширение ровно один раз'
            Check ($null -ne $menu.Verdict -and $menu.Verdict.kitSource -eq ('git owner/ext@' + $head) -and
                (Read-GitStateFile $sb).commit -eq $head) 'пункт меню не проверил и не принял выбранный коммит'
        }
    },
    @{
        Name = 'git-import-menu-target'
        Text = 'Подмена назначения после показа меню, передача выбора сторонним скриптом и смена базы перед дочерним прогоном отвергаются до обращения к 1С.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ ExtensionsBranch = 'main' }
            $com = New-ComState
            $switchBranch = {
                $path = Join-Path $sb 'config.psd1'
                $cfgText = [IO.File]::ReadAllText($path, $utf8)
                [IO.File]::WriteAllText($path, $cfgText.Replace("ExtensionsBranch = 'main'", "ExtensionsBranch = 'other'"), $utf8Bom)
            }
            $changed = Invoke-Script -Sandbox $sb -Com $com -Answers @(
                @{ Kind='one'; Header='Гейт расширений'; Item='^Загрузить из git'; BeforeAnswer=$switchBranch },
                @{ Kind='one'; Header='Посмотрел'; Item='Вернуться в меню' },
                @{ Kind='one'; Header='Гейт расширений'; Item='^Выход' })
            Check ($changed.Unexpected.Count -eq 0 -and $changed.UnusedAnswers -eq 0 -and -not $changed.TimedOut) 'после смены ветки неожиданное состояние меню'
            Check (($changed.Output -join ' ') -match 'После выбора в меню изменилось назначение загрузки') 'пункт меню не заметил смену ветки после показа'
            Check ($changed.Calls.Count -eq 0 -and -not $changed.RunDir) 'после смены ветки началось обращение к базе'

            $direct = @'
param([string]$UiChannel)
& (Join-Path $PSScriptRoot 'deploy.ps1') -GitImport -GitImportMenuTarget @{Server='fake';Base='erp_temp_test';Repo='owner/ext';Branch='other'} -UiChannel $UiChannel
exit $LASTEXITCODE
'@
            [IO.File]::WriteAllText((Join-Path $sb 'direct.ps1'), $direct, $utf8Bom)
            $outside = Invoke-Script -Sandbox $sb -Script 'direct.ps1' -Com $com
            Check ($outside.ExitCode -ne 0 -and (($outside.Output -join ' ') + $outside.Stderr) -match 'только интерактивное главное меню') 'сторонний вызывающий скрипт смог передать подтверждение меню'
            Check ($outside.Calls.Count -eq 0 -and -not $outside.RunDir -and $outside.Questions.Count -eq 0) 'переданный напрямую выбор дошёл до базы или вопроса'

            $child = Invoke-Script -Sandbox $sb -Arguments '-ActionsDir inbox -GitMenuServer fake -GitMenuBase другая' -Com $com
            Check ($child.ExitCode -ne 0 -and (($child.Output -join ' ') + $child.Stderr) -match 'Назначение прогона не совпадает') 'дочерний прогон принял профиль другой базы'
            Check ($child.Calls.Count -eq 0 -and $child.ComLog.Count -eq 0 -and -not $child.RunDir) 'дочерний прогон обратился к 1С до сверки базы'
        }
    },
    @{
        Name = 'git-import'
        Text = '«Загрузить из git»: temp правили после загрузки - вопрос и файлы правок на экране, «Отмена» ничего не трогает; правок нет - так и сказано, названо, что изменит загрузка, прогон гейта только с тем, что изменилось в main (-KitSource с коммитом), после прогона state.json - на main'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            # Владелец принял первый снимок.
            Set-GhBranch -Gh $gh -Branch 'main' -Sha (Read-GitStateFile $sb).pendingCommit
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            Check ([bool]$head) 'в тестовом репозитории отсутствует принятый снимок'
            if (-not $head) { return }
            # В main слили правку Доработок (как после pull request агента).
            $change = [pscustomobject]@{ Path = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'; Bytes = $utf8.GetBytes('Процедура Д2() КонецПроцедуры') }
            $merged = New-GhCommit -Gh $gh -Parent $head -Changes @($change) -Message 'слитый pull request'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $merged
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            Reset-FakeState $sb
            $drift = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps -Adapt 'Процедура ПравкаВTemp() КонецПроцедуры') } -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'правки после прошлой загрузки'; Item = '^Отмена' })
            Check-DeployCommon $drift -LocksExpected $false
            $snapshotUi = @($drift.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
            $counter = @($snapshotUi | Where-Object { $_.kind -eq 'snapshot-extensions' })
            Check (@($counter | Where-Object { $_.total -gt 0 -and $_.done -eq $_.total }).Count -eq 1) 'нет итога выгрузки расширений перед чтением справочника'
            Check (@($snapshotUi | Where-Object { $_.kind -eq 'progress' -and $_.title -eq 'Читаю внешние отчёты и обработки из erp_temp_test для сверки с Git' }).Count -gt 0) 'нет подписи этапа чтения внешних обработок'
            Check (@($drift.Output | Where-Object { $_ -match 'есть правки, которых нет в git' }).Count -eq 1) 'правки temp не замечены'
            Check (@($drift.Output | Where-Object { $_.Contains('~ extensions/Адаптация/CommonModules/АГБ_Общий/Ext/Module.bsl') }).Count -eq 1) 'не назван файл, который правили в temp'
            Check (@($drift.Output | Where-Object { $_ -match 'правок нет' }).Count -eq 0) 'при правках в temp сказано «правок нет»'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'runs'))) 'после «Отмена» гейт запускался'
            Check ((Read-GitStateFile $sb).commit -eq $head) 'после «Отмена» state.json поменялся'
            Reset-FakeState $sb
            $load = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'Загрузить в erp_temp_test из main'; Yes = $true })
            Check-DeployCommon $load -LocksExpected $false
            Check ($load.ExitCode -eq 0) ("код {0}, ждали 0: {1}" -f $load.ExitCode, (($load.Output | Select-Object -Last 3) -join ' | '))
            # Итог сверки и то, что изменит загрузка, - на экране: вопрос после ответа с экрана уходит.
            Check (@($load.Output | Where-Object { $_ -match 'правок нет: erp_temp_test совпадает с коммитом' }).Count -eq 1) 'не сказано, что правок в temp нет'
            Check (@($load.Output | Where-Object { $_ -match 'Загрузка изменит в erp_temp_test' }).Count -eq 1) 'не сказано, что изменит загрузка'
            Check (@($load.Output | Where-Object { $_.Contains('~ extensions/Доработки/CommonModules/Д/Ext/Module.bsl') }).Count -eq 1) 'не назван файл, который изменит загрузка'
            Check (@($load.Output | Where-Object { $_ -match '^\s*[~+-] extensions/Адаптация' }).Count -eq 0) 'в том, что изменит загрузка, названо расширение, которое не менялось'
            $stubFile = @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Recurse -Filter 'stub.txt' -ErrorAction SilentlyContinue)
            Check ($stubFile.Count -eq 1) 'гейт не запускался'
            if ($stubFile.Count -eq 1) {
                $stub = [System.IO.File]::ReadAllText($stubFile[0].FullName, $utf8)
                Check ($stub -match ('KitSource=git owner/ext@' + $merged.Substring(0, 7))) 'в -KitSource нет коммита main'
                Check ($stub -match 'dir=Доработки' -and $stub -notmatch 'dir=Адаптация' -and $stub -notmatch 'dir=Печать') ("в комплекте не только изменившееся: " + $stub)
                Check ($stub -match 'file=Доработки/Configuration\.xml' -and $stub -match 'file=Доработки/CommonModules/Д/Ext/Module\.bsl') 'в комплекте нет выгрузки Доработок целиком'
            }
            Check ((Read-GitStateFile $sb).commit -eq $merged) 'после прогона state.json не на main'
            Check (@($load.Output | Where-Object { $_ -match 'теперь на main' }).Count -eq 1) 'не сказано, что temp на main'
        }
    },
    @{
        Name = 'git-pending-snapshot'
        Text = 'Старый снимок карточек не мешает загрузке. Незавершённая ветка с правкой исходника, действием или удалением остаётся на проверке.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $dumps = New-GitDumps
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $state = Read-GitStateFile $sb
            $file = Join-Path $sb 'git/ext/state.json'
            $manifest = 'processings/manifest.json'
            $base = $state.pendingCommit
            $files = Get-GhFiles -Gh $gh -Commit $base
            $json = $utf8.GetString((Get-GhBlob $gh $files[$manifest]))
            $row = @(ConvertFrom-Json $json)[0]
            foreach ($field in @('fileUpdatedAt','fileDateSource','cardUpdatedAt','cardDateSource')) { $row.PSObject.Properties.Remove($field) }
            $oldJson = ConvertTo-Json -InputObject @($row) -Compress
            $base = New-GhCommit -Gh $gh -Parent $base -Changes @([pscustomobject]@{Path=$manifest; Bytes=$utf8.GetBytes($oldJson)}) -Message 'Прежний формат снимка'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $base
            $state.commit = $base
            $state.pendingCommit = ''
            [IO.File]::WriteAllText($file, (ConvertTo-Json $state), $utf8Bom)
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'выгружать нечего')) 'пустые даты или форматирование JSON вызвали новый PR'
            $com.bases.erp_temp_test.processings[0].version = '2'
            $versionOnly = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='confirm'; Header='снимок карточек'; Yes=$true})
            $versionHead = (Read-GitStateFile $sb).pendingCommit
            $versionFiles = Get-GhFiles $gh $versionHead
            $versionRows = $utf8.GetString((Get-GhBlob $gh $versionFiles[$manifest])) | ConvertFrom-Json
            Check ($versionOnly.ExitCode -eq 0 -and $versionHead -ne $base -and $versionRows[0].version -ceq '2') 'версия карточки без подтверждения записи гейтом исчезла из PR'
            $com.bases.erp_temp_test.processings[0].title = 'Другое название'
            $save = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='confirm'; Header='снимок карточек'; Yes=$true})
            $state = Read-GitStateFile $sb
            $cards = $state.commit
            Check ($save.ExitCode -eq 0 -and $cards -ne $base) 'явная выгрузка пропустила переименование карточки'
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'ещё не в main')) 'импорт не дождался решения по переименованию карточки'
            $com.bases.erp_temp_test.processings[0].title = $row.title
            $com.bases.erp_temp_test.processings[0].version = $row.version
            $module = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'
            $changes = @(
                [pscustomobject]@{Path=$module; Bytes=$utf8.GetBytes('Изменённый модуль')},
                [pscustomobject]@{Path='actions/test.bsl'; Bytes=$utf8.GetBytes('Действие')},
                [pscustomobject]@{Path=$module; Bytes=$null})
            foreach ($change in $changes) {
                # Карточки выгрузили вторым коммитом, первая правка в этой же ветке всё ещё ждёт проверки.
                $first = New-GhCommit -Gh $gh -Parent $base -Changes @($change) -Message 'Содержательная правка'
                $state.pendingCommit = New-GhCommit -Gh $gh -Parent $first -Changes @([pscustomobject]@{Path=$manifest; Bytes=$utf8.GetBytes($json)}) -Message 'Снимок карточек'
                $state.pendingBranch = 'temp/' + $first
                Set-GhBranch -Gh $gh -Branch $state.pendingBranch -Sha $state.pendingCommit -Create
                # Текущее содержимое temp уже как в main; блокировать должен именно неразобранный PR.
                $state.commit = $base
                [IO.File]::WriteAllText($file, (ConvertTo-Json $state), $utf8Bom)
                $pending = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
                Check ($pending.ExitCode -eq 0 -and ($pending.Output -match 'ещё не в main')) ("содержимое открытой ветки не защитило " + $change.Path)
            }
        }
    },
    @{
        Name = 'git-processing-intermediate'
        Text = 'Обработка из промежуточного коммита допускает загрузку новой версии. Старый снимок мог пропустить файл, уже совпадавший с main. Смесь версий сохраняется в PR.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $argsGit = @{Sandbox=$sb; Script='deploy.ps1'; Fake=@{dumps=(New-GitDumps)}; Com=(New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld)))}
            $boot = Invoke-Script @argsGit -Arguments '-GitExport' -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $state = Read-GitStateFile $sb
            $base = $state.commit
            $prefix = 'processings/Печать/'
            $code = $prefix + 'Печать/Ext/ObjectModule.bsl'
            $form = $prefix + 'Печать.xml'
            $one = [pscustomobject]@{Path=$code; Bytes=$utf8.GetBytes('Версия 2')}
            $two = [pscustomobject]@{Path=$form; Bytes=$utf8.GetBytes('<Print>2</Print>')}
            $middle = New-GhCommit $gh $base @($one,$two) 'Принятая версия обработки'
            $head = New-GhCommit $gh $middle @([pscustomobject]@{Path=$code; Bytes=$utf8.GetBytes('Версия 3')}) 'Следующая версия'
            Set-GhBranch $gh main $head
            $work = Join-Path $sb 'git/ext/work'
            $oldForm = [IO.File]::ReadAllBytes((Join-Path $work $form))
            [IO.File]::WriteAllBytes((Join-Path $work $code), $one.Bytes)
            [IO.File]::WriteAllBytes((Join-Path $work $form), $two.Bytes)
            $load = @{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true}
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $r = Invoke-Script @argsGit -Arguments '-GitImport' -Answers @($load)
            Check-DeployCommon $r -LocksExpected $false
            Check ((Read-GitStateFile $sb).commit -eq $head) 'полная опубликованная версия обработки вызвала PR'
            # Обновлённая форма совпадала с main и потому в старой ветке остался начальный файл.
            $partial = New-GhCommit $gh $base @($one) 'Снимок по старым правилам'
            Set-GhBranch $gh 'temp/old' $partial -Create
            $state.commit = $partial
            $state.pendingBranch = 'temp/old'
            $state.pendingCommit = $partial
            $stateFile = Join-Path $sb 'git/ext/state.json'
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            $r = Invoke-Script @argsGit -Arguments '-GitImport' -Answers @($load)
            Check-DeployCommon $r -LocksExpected $false
            Check ((Read-GitStateFile $sb).commit -eq $head) 'подтверждённые файлы старого PR остановили импорт'
            # Существующие по отдельности модуль и форма никогда не были опубликованы вместе.
            $state.commit = $base
            $state.pendingCommit = ''
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            [IO.File]::WriteAllBytes((Join-Path $work $form), $oldForm)
            $r = Invoke-Script @argsGit -Arguments '-GitImport -GitUnattended'
            $state = Read-GitStateFile $sb
            Check ($r.ExitCode -eq 0 -and $state.pendingCommit -and (Get-GhFiles $gh $state.pendingCommit)[$code] -eq (Get-GitBlobSha $one.Bytes)) 'пропущена новая комбинация файлов обработки'
        }
    },
    @{
        Name = 'git-role-dump-pair'
        Text = 'Проверенная выгрузка роли совпадает с загруженным исходником, включая старый PR. Другая правка той же роли сохраняется.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $dumps = New-GitDumps
            $xmlPath = 'Roles/Admin/Ext/Rights.xml'
            $path = 'extensions/Адаптация/' + $xmlPath
            $put = { param($xml) [pscustomobject]@{Path=$path; Bytes=$utf8.GetBytes(([string][char]0xfeff) + $xml)} }
            $allow = & $put '<Rights><View>true</View></Rights>'
            $dump = & $put '<Rights/>'
            $dumps['Адаптация'][$xmlPath] = '<Rights><View>false</View></Rights>'
            $argsGit = @{Sandbox=$sb; Script='deploy.ps1'; Fake=@{dumps=$dumps}; Com=(New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld)))}
            $boot = Invoke-Script @argsGit -Arguments '-GitExport' -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $state = Read-GitStateFile $sb
            $base = $state.commit
            Set-GhBranch $gh main $base
            $head = New-GhCommit $gh $base @($allow) 'Разрешить просмотр'
            Set-GhBranch $gh main $head
            $dumps['Адаптация'][$xmlPath] = '<Rights/>'
            $old = Invoke-Script @argsGit -Arguments '-GitImport -GitUnattended'
            $state = Read-GitStateFile $sb
            Check ($state.pendingCommit -ne $base -and $state.pendingCommit) 'расхождение без подтверждения не сохранилось в PR'
            $rule = @{Repo='owner/ext'; Path=$path; SourceBlob=(Get-GitBlobSha $allow.Bytes); DumpBlob=(Get-GitBlobSha $dump.Bytes)}
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), (ConvertTo-Psd1 @{GitRoleDumpPairs=@($rule)}), $utf8Bom)
            $same = Invoke-Script @argsGit -Arguments '-GitImport -GitUnattended'
            Check-DeployCommon $same -LocksExpected $false
            Check ([bool]($same.Output -match 'загружать нечего') -and (Read-GitStateFile $sb).commit -eq $head) 'старый PR или подтверждённая пара потребовали перезагрузки роли'
            $dumps['Адаптация'][$xmlPath] = '<Rights><View>false</View></Rights>'
            $changed = Invoke-Script @argsGit -Arguments '-GitImport -GitUnattended'
            $state = Read-GitStateFile $sb
            $files = Get-GhFiles $gh $state.pendingCommit
            Check ($changed.ExitCode -eq 0 -and $files[$path] -eq (Get-GhFiles $gh $base)[$path]) 'изменённое право пропущено'
        }
    },
    @{
        Name = 'git-snapshot-intermediate'
        Text = 'Версия расширения из промежуточного коммита допускает загрузку main. Свой вариант сохраняется в PR, из того же меню можно продолжить загрузку.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $xml = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Configuration><Properties><Name>Адаптация</Name><Version>1</Version></Properties></Configuration></MetaDataObject>'
            $dumps['Адаптация']['Configuration.xml'] = $xml
            $argsGit = @{Sandbox=$sb; Script='deploy.ps1'; Fake=@{dumps=$dumps}; Com=$com}
            $boot = Invoke-Script @argsGit -Arguments '-GitExport' -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            Set-GhBranch $gh 'main' $base
            $path = 'extensions/Адаптация/Configuration.xml'
            $change = { param($v) [pscustomobject]@{Path=$path; Bytes=$utf8.GetBytes(([string][char]0xfeff) + $xml.Replace('>1<', ('>' + $v + '<')))} }
            $middle = New-GhCommit $gh $base @((& $change 2)) 'Версия 2'
            $head = New-GhCommit $gh $middle @((& $change 3)) 'Версия 3'
            Set-GhBranch $gh 'main' $head
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $dumps['Адаптация']['Configuration.xml'] = $xml.Replace('>1<','>2<')
            $import = Invoke-Script @argsGit -Arguments '-GitImport' -Answers @(@{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $import -LocksExpected $false
            Check ((Read-GitStateFile $sb).commit -eq $head) 'промежуточный Configuration.xml заблокировал новую версию из main'
            $dumps['Адаптация']['Configuration.xml'] = $xml.Replace('>1<','>local<')
            $save = Invoke-Script @argsGit -Arguments '-GitImport' -Answers @(
                @{Kind='one'; Header='правки после прошлой загрузки'; Item='^Выгрузить правки'},
                @{Kind='one'; Header='сохранены в PR'; Item='Продолжить загрузку из Git'})
            Check-DeployCommon $save -LocksExpected $false
            Check ($save.Unexpected.Count -eq 0 -and $save.UnusedAnswers -eq 0) ("после «Продолжить загрузку из Git» возникли лишние вопросы: " + ($save.Unexpected -join ' | '))
            $state = Read-GitStateFile $sb
            Check ($state.commit -eq $head -and -not $state.pendingCommit) 'продолжение после выгрузки не завершило загрузку main'
            $last = Get-Content -Raw -Encoding UTF8 (Join-Path $sb 'git/ext/last-import.json') | ConvertFrom-Json
            Check ($last.ran -and $last.commit -eq $head -and $last.outcome -eq 'loaded') 'после публикации не прошёл обычный прогон из выбранного коммита'
            $pull = Get-GhPull $gh 2
            $saved = Get-GhFiles $gh $pull.Head
            Check ($utf8.GetString((Get-GhBlob $gh $saved[$path])).Contains('>local<')) 'в PR нет собственных изменений версии'
            Check ((Get-GhHead $gh 'main').Sha -eq $head -and $pull.State -eq 'open') 'продолжение изменило main или закрыло PR'
        }
    },
    @{
        Name = 'git-import-xml-roundtrip'
        Text = 'Повторная выгрузка XML проходит без PR. Изменённые типы и реквизиты сохраняются, принудительная загрузка снимает ожидание PR.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $files = $dumps['Адаптация']
            $form = 'Catalogs/Items/Forms/List/Ext/Form.xml'
            $criterion = 'FilterCriteria/Links.xml'
            $single = 'FilterCriteria/Single.xml'
            $document = 'Documents/Order.xml'
            $files[$form] = '<Form xmlns="http://v8.1c.ru/8.3/xcf/logform"><AutoCommandBar/><BaseForm><AutoCommandBar/></BaseForm></Form>'
            $files[$criterion] = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses" xmlns:v8="http://v8.1c.ru/8.1/data/core"><FilterCriterion><Properties><Type><v8:Type>A</v8:Type><v8:Type>B</v8:Type></Type></Properties></FilterCriterion></MetaDataObject>'
            $files[$document] = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses" xmlns:r="http://v8.1c.ru/8.3/xcf/readable"><Document><InternalInfo><r:GeneratedType/></InternalInfo><Properties><ObjectBelonging>Adopted</ObjectBelonging></Properties></Document></MetaDataObject>'
            $files['Documents/Order/Ext/ObjectModule.bsl'] = 'Процедура Обработчик() КонецПроцедуры'
            $links = 'Documents/Links.xml'
            $files[$links] = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Document><ChildObjects><Form>First</Form><Form>Second</Form><Attribute uuid="a"/></ChildObjects></Document></MetaDataObject>'
            $eventA = '<Event name="Open">First</Event>'
            $eventB = '<Event name="Close">Second</Event>'
            $eventAfter = '<Event name="Open" callType="After">Third</Event>'
            $stringType = '<v8:Type>xs:string</v8:Type>'
            $stringDefault = '<v8:StringQualifiers><v8:Length>0</v8:Length><v8:AllowedLength>Variable</v8:AllowedLength></v8:StringQualifiers>'
            $details = 'Documents/Order/Forms/Details/Ext/Form.xml'
            $files[$details] = '<?xml version="1.0"?><Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:xs="http://www.w3.org/2001/XMLSchema"><Events>' + $eventA + $eventB + $eventAfter + '</Events><Attributes><Attribute name="Memo"><Type>' + $stringType + '</Type></Attribute></Attributes></Form>' + [Environment]::NewLine
            $files[$single] = $files[$criterion].Replace('<v8:Type>B</v8:Type>','').Replace('<Type>', "<Type>`n")
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $head = (Read-GitStateFile $sb).pendingCommit
            # Подставной конфигуратор пишет CRLF. В git этот XML хранится с LF.
            $lfSource = [pscustomobject]@{Path=('extensions/Адаптация/' + $single); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $files[$single])}
            $epfForm = 'processings/Печать/Печать/Forms/Details/Ext/Form.xml'
            $appearance = '<ConditionalAppearance><Rule>Active</Rule></ConditionalAppearance>'
            $memo = '<Attribute name="Memo"><Type>' + $stringType + '</Type></Attribute>'
            $secondAttribute = '<Attribute name="Code"><Type>' + $stringType + '</Type></Attribute>'
            $epfText = $files[$details].Replace($memo, $secondAttribute + $appearance + $memo)
            $epfSource = [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($epfText)}
            $epfModule = 'processings/Печать/Печать/Ext/ObjectModule.bsl'
            $epfModuleText = "Procedure Print()" + "`nEndProcedure`n"
            $epfModuleSource = [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($epfModuleText)}
            $epfTemplate = 'processings/Печать/Печать/Templates/Schema/Ext/Template.xml'
            $epfSchema = '<DataCompositionSchema xmlns="http://v8.1c.ru/8.1/data-composition-system/schema" xmlns:dcsset="http://v8.1c.ru/8.1/data-composition-system/settings"><settingsVariant><dcsset:settings><dcsset:item>Text</dcsset:item></dcsset:settings></settingsVariant></DataCompositionSchema>'
            $epfSchemaSource = [pscustomobject]@{Path=$epfTemplate; Bytes=$utf8.GetBytes($epfSchema)}
            $previousForm = [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($epfText.Replace('name="Code"','name="OldCode"'))}
            $previous = New-GhCommit -Gh $gh -Parent $head -Changes @($lfSource, $previousForm, $epfModuleSource, $epfSchemaSource) -Message 'Прежняя версия формы'
            $head = New-GhCommit -Gh $gh -Parent $previous -Changes @($epfSource) -Message 'XML критерия с LF и форма обработки'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $files[$links] = $files[$links].Replace('<Attribute uuid="a"/>','').Replace('<ChildObjects>','<ChildObjects><Attribute uuid="a"/>')
            $files[$details] = $files[$details].TrimEnd().Replace('1.0"?>','1.0" encoding="UTF-8"?>').Replace($eventA + $eventB, $eventB + $eventA).Replace($stringType, $stringType + $stringDefault)
            # Выгрузка того же файла обработки берётся из кэша конфигуратора.
            $cacheForm = Join-Path (Join-Path $sb 'git/ext/work') $epfForm
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheForm))
            $expanded = $memo.Replace($stringType, "`n    " + $stringType + "`n    " + $stringDefault + "`n")
            $epfDump = $epfText.Replace($appearance + $memo, $expanded + $appearance).Replace('><Events>', ">`n`t<Events>")
            $epfSchemaDump = $epfSchema.Replace('<dcsset:settings>', '<dcsset:settings xmlns:style="http://v8.1c.ru/8.1/data/ui/style">').Replace('><', ">`n`t<")
            $cacheModule = Join-Path (Join-Path $sb 'git/ext/work') $epfModule
            $cacheSchema = Join-Path (Join-Path $sb 'git/ext/work') $epfTemplate
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheSchema))
            [IO.File]::WriteAllText($cacheModule, $epfModuleText.Replace("`n","`r`n"), $utf8)
            [IO.File]::WriteAllText($cacheSchema, $epfSchemaDump, $utf8Bom)
            [IO.File]::WriteAllText($cacheForm, $epfDump, $utf8Bom)
            $files[$form] = $files[$form].Replace('<AutoCommandBar/>','<AutoCommandBar/><Attributes/>')
            $files[$criterion] = $files[$criterion].Replace('>A<','>TEMP<').Replace('>B<','>A<').Replace('>TEMP<','>B<')
            $files[$document] = $files[$document].Replace('</InternalInfo>','<r:PropertyState><r:Property>ObjectModule</r:Property><r:State>Extended</r:State></r:PropertyState></InternalInfo>')
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'служебный XML вызвал PR или повторную загрузку'
            $export = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($export.ExitCode -eq 0 -and ($export.Output -match 'выгружать нечего')) 'ручная выгрузка предложила PR для служебного XML'
            $pendingFiles = @(
                [pscustomobject]@{Path=$epfForm; Bytes=[IO.File]::ReadAllBytes($cacheForm)},
                [pscustomobject]@{Path=$epfModule; Bytes=[IO.File]::ReadAllBytes($cacheModule)},
                [pscustomobject]@{Path=$epfTemplate; Bytes=[IO.File]::ReadAllBytes($cacheSchema)})
            $state = Read-GitStateFile $sb
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state.commit = $previous
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            $export = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($export.ExitCode -eq 0 -and ($export.Output -match 'выгружать нечего')) 'ручная выгрузка посчитала правкой форму, уже опубликованную в main'
            $state.commit = $head
            $state.pendingBranch = 'temp/old-snapshot'
            $state.pendingCommit = New-GhCommit -Gh $gh -Parent $previous -Changes $pendingFiles -Message 'Снимок с правкой формы, которая уже в main'
            Set-GhBranch -Gh $gh -Branch $state.pendingBranch -Sha $state.pendingCommit -Create
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'старый снимок с той же правкой формы остановил импорт'
            $files[$links] = $files[$links].Replace('<Form>First</Form><Form>Second</Form>','<Form>Second</Form><Form>First</Form>')
            $files[$details] = $files[$details].Replace($eventA + $eventAfter, $eventAfter + $eventA)
            [IO.File]::WriteAllText($cacheForm, $epfDump.Replace('>0<','>12<'), $utf8Bom)
            [IO.File]::WriteAllText($cacheModule, ($epfModuleText -creplace 'Print','Preview'), $utf8)
            [IO.File]::WriteAllText($cacheSchema, $epfSchemaDump.Replace('>Text<','>Other text<'), $utf8Bom)
            $unchanged = $files[$criterion]
            $files[$criterion] = $unchanged.Replace('>B<','>C<')
            $files[$single] = $files[$single].Replace('>A<','>C<')
            $files[$form] = $files[$form].Replace('<Attributes/>','<Attributes><Attribute name="Item"/></Attributes>')
            $offer = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='confirm'; Header='веткой temp/'; Yes=$false})
            Check ($offer.ExitCode -eq 0 -and ($offer.Output -match 'изменено 5, новых 0, удалено 0') -and ($offer.Output -match 'processings/Печать: изменено 3')) 'выгрузка должна предложить пять правок расширения и три правки обработки'
            $changed = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            $pending = (Read-GitStateFile $sb).pendingCommit
            Check ($changed.ExitCode -eq 0 -and $pending -and $pending -ne $head) 'реальные изменения не попали в PR'
            Check (($changed.Output -match [regex]::Escape($form)) -and ($changed.Output -match [regex]::Escape($criterion))) 'правки реквизита и типа не указаны вместе'
            Check ([bool]($changed.Output -match [regex]::Escape($single))) 'замена единственного типа не попала в PR'
            Check (-not ($changed.Output -match [regex]::Escape('~ extensions/Адаптация/' + $document))) 'с реальными правками в PR вернулся служебный маркер'
            $cancel = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='one'; Header='ещё не в main'; Item='Отмена'})
            Check ($cancel.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -eq $pending) 'отмена сняла ожидание PR'
            $load = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='one'; Header='ещё не в main'; Item='Загрузить main всё равно'})
            $state = Read-GitStateFile $sb
            Check ($load.ExitCode -eq 0 -and $load.Unexpected.Count -eq 0 -and $load.UnusedAnswers -eq 0 -and $state.commit -eq $head -and -not $state.pendingCommit) 'после загрузки main гейт продолжает ждать PR или спросил лишнее подтверждение'
        }
    },
    @{
        Name = 'git-drift-xml-and-intermediate'
        Text = 'Атрибут formatted="false" у заголовка формы, алиас префикса пространства имён v8:Type в СКД и промежуточная обработка с переформатированным XML не создают ложный PR. Реальные изменения тех же узлов сохраняются в PR.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            $epfModule = 'processings/Печать/Печать/Ext/ObjectModule.bsl'
            $epfFormDesc = 'processings/Печать/Печать/Forms/Форма.xml'
            $epfForm = 'processings/Печать/Печать/Forms/Форма/Ext/Form.xml'
            $epfTemplate = 'processings/Печать/Печать/Templates/Схема/Ext/Template.xml'
            $formDescV2 = "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`r`n<MetaDataObject xmlns=`"http://v8.1c.ru/8.3/MDClasses`"><Form><Properties><Name>Форма</Name></Properties></Form></MetaDataObject>`r`n"
            $formV2 = '<?xml version="1.0" encoding="UTF-8"?><Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core"><ChildItems><LabelDecoration name="Итог" id="1"><Title><v8:item><v8:lang>ru</v8:lang><v8:content>Изменений: 0</v8:content></v8:item></Title></LabelDecoration><CheckBoxField name="Флаг" id="2"><DataPath>Флаг</DataPath><ContextMenu name="ФлагМеню" id="3"/><ExtendedTooltip name="ФлагПодсказка" id="4"/></CheckBoxField></ChildItems></Form>'
            $formV3 = $formV2.Replace('Изменений: 0', 'Изменений: 1')
            $schemaV2 = '<?xml version="1.0" encoding="UTF-8"?><DataCompositionSchema xmlns="http://v8.1c.ru/8.1/data-composition-system/schema" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:dcsset="http://v8.1c.ru/8.1/data-composition-system/settings"><parameter><name>Ответственный</name><valueType><v8:Type xmlns:cfg="http://v8.1c.ru/8.1/data/enterprise/current-config">cfg:CatalogRef.Пользователи</v8:Type></valueType></parameter></DataCompositionSchema>'
            $modV2 = "Процедура Печать()`n// v2`nКонецПроцедуры`n"
            $modV3 = "Процедура Печать()`n// v3`nКонецПроцедуры`n"
            $middle = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($modV2)},
                [pscustomobject]@{Path=$epfFormDesc; Bytes=$utf8.GetBytes($formDescV2)},
                [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($formV2)},
                [pscustomobject]@{Path=$epfTemplate; Bytes=$utf8.GetBytes($schemaV2)}) -Message 'Версия 2 обработки'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $middle
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $work = Join-Path $sb 'git/ext/work'
            $cacheMod = Join-Path $work $epfModule
            $cacheFormDesc = Join-Path $work $epfFormDesc
            $cacheForm = Join-Path $work $epfForm
            $cacheSchema = Join-Path $work $epfTemplate
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheForm))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheSchema))
            # Имитируем выгрузку Конфигуратора для версии 2: без перевода строки в конце Форма.xml, formatted="false", CheckBoxType=Auto и d4p1:.
            $formDumpV2 = $formV2.Replace('<Title>', "<Title formatted=`"false`">`r`n`t").Replace('</Title>', "`r`n</Title>").Replace('<ContextMenu name="ФлагМеню"', "<CheckBoxType>Auto</CheckBoxType>`r`n`t<ContextMenu name=`"ФлагМеню`"")
            $schemaDumpV2 = $schemaV2.Replace('xmlns:cfg="http://v8.1c.ru/8.1/data/enterprise/current-config">cfg:CatalogRef.Пользователи', 'xmlns:d4p1="http://v8.1c.ru/8.1/data/enterprise/current-config">d4p1:CatalogRef.Пользователи')
            [IO.File]::WriteAllText($cacheMod, $modV2.Replace("`n", "`r`n"), $utf8)
            [IO.File]::WriteAllText($cacheFormDesc, $formDescV2.TrimEnd("`r", "`n"), $utf8Bom)
            [IO.File]::WriteAllText($cacheForm, $formDumpV2, $utf8Bom)
            [IO.File]::WriteAllText($cacheSchema, $schemaDumpV2, $utf8Bom)
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state = Read-GitStateFile $sb
            $state.commit = $middle
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            # 1. На текущем коммите formatted="false" и d4p1: не создают PR и не требуют перезагрузки.
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'formatted="false" или префикс d4p1 в СКД вызвали PR или перезагрузку'
            $exp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($exp.ExitCode -eq 0 -and ($exp.Output -match 'выгружать нечего')) 'ручная выгрузка посчитала formatted="false" или d4p1 правкой'
            # 2. Контроль на реальные изменения на том же коммите middle: formatted="true" и CheckBoxType=Tumbler обязаны попасть в PR.
            [IO.File]::WriteAllText($cacheForm, $formV2.Replace('<Title>', '<Title formatted="true">'), $utf8Bom)
            $realFmt = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realFmt.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realFmt.Output -match 'Form\.xml')) 'изменение formatted="true" было пропущено'
            $state = Read-GitStateFile $sb
            $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText($cacheForm, $formDumpV2.Replace('<CheckBoxType>Auto</CheckBoxType>', '<CheckBoxType>Tumbler</CheckBoxType>'), $utf8Bom)
            $realCb = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realCb.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realCb.Output -match 'Form\.xml')) 'изменение CheckBoxType=Tumbler было пропущено'
            # 3. Контроль: смена типа в СКД обязана попасть в PR.
            [IO.File]::WriteAllText($cacheForm, $formDumpV2, $utf8Bom)
            $state = Read-GitStateFile $sb
            $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText($cacheSchema, $schemaDumpV2.Replace('CatalogRef.Пользователи', 'CatalogRef.Партнеры'), $utf8Bom)
            $realType = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realType.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realType.Output -match 'Template\.xml')) 'смена типа v8:Type в СКД была пропущена'
            # 4. Контроль: смена URI пространства имён в СКД обязана попасть в PR.
            $state = Read-GitStateFile $sb
            $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText($cacheSchema, $schemaDumpV2.Replace('current-config', 'other-config'), $utf8Bom)
            $realUri = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realUri.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realUri.Output -match 'Template\.xml')) 'смена URI пространства имён в СКД была пропущена'
            # 5. База отстала (state.commit = base), main ушёл на v3, в temp лежит v2 с переформатированным Form.xml и СКД.
            [IO.File]::WriteAllText($cacheSchema, $schemaDumpV2, $utf8Bom)
            $head = New-GhCommit -Gh $gh -Parent $middle -Changes @(
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($modV3)},
                [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($formV3)}) -Message 'Версия 3 обработки'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $state = Read-GitStateFile $sb
            $state.commit = $base; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $load = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $load -LocksExpected $false
            Check ((Read-GitStateFile $sb).commit -eq $head -and -not (Read-GitStateFile $sb).pendingCommit) 'промежуточная обработка с переформатированным XML остановила загрузку новой версии'
            # 6. Контроль: ручная правка модуля поверх промежуточного коммита обязана попасть в PR.
            [IO.File]::WriteAllText($cacheMod, ($modV2 + "// ручная правка`r`n"), $utf8)
            $state = Read-GitStateFile $sb
            $state.commit = $base; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $realMod = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realMod.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realMod.Output -match 'ObjectModule\.bsl')) 'ручная правка поверх промежуточного коммита была пропущена'
        }
    },
    @{
        Name = 'git-drift-skd-filter-roundtrip'
        Text = 'СКД в 8.3.27: сброс viewMode=QuickAccess (при userSettingID) и разворачивание простого непустого ValueListType в повторяющиеся dcsset:right не создают ложный PR, а изменения значения, Normal или v8:presentation сохраняются в PR'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit

            $epfTemplate = 'processings/Печать/Печать/Templates/Схема/Ext/Template.xml'
            $schemaSrc = @'
<?xml version="1.0" encoding="UTF-8"?>
<DataCompositionSchema xmlns="http://v8.1c.ru/8.1/data-composition-system/schema" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:dcsset="http://v8.1c.ru/8.1/data-composition-system/settings" xmlns:dcscor="http://v8.1c.ru/8.1/data-composition-system/core" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
	<settingsVariant>
		<dcsset:settings>
			<dcsset:filter>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Статус</dcsset:left>
					<dcsset:comparisonType>InList</dcsset:comparisonType>
					<dcsset:right xsi:type="v8:ValueListType">
						<v8:valueType/>
						<v8:lastId xsi:type="xs:decimal">1</v8:lastId>
						<v8:item>
							<v8:value xsi:type="dcscor:DesignTimeValue">Перечисление.Статусы.Начат</v8:value>
						</v8:item>
						<v8:item>
							<v8:value xsi:type="dcscor:DesignTimeValue">Перечисление.Статусы.Завершен</v8:value>
						</v8:item>
					</dcsset:right>
					<dcsset:viewMode>QuickAccess</dcsset:viewMode>
					<dcsset:userSettingID>6c1e2a90-3f4b-4d71-9a05-8e2c4b71a101</dcsset:userSettingID>
				</dcsset:item>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Цех</dcsset:left>
					<dcsset:comparisonType>InList</dcsset:comparisonType>
					<dcsset:right xsi:type="v8:ValueListType">
						<v8:valueType/>
						<v8:lastId xsi:type="xs:decimal">-1</v8:lastId>
					</dcsset:right>
					<dcsset:viewMode>QuickAccess</dcsset:viewMode>
					<dcsset:userSettingID>0a5c6e34-7b8f-41b5-be49-2c6a8f15e105</dcsset:userSettingID>
				</dcsset:item>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Режим</dcsset:left>
					<dcsset:comparisonType>Equal</dcsset:comparisonType>
					<dcsset:right xsi:type="xs:string">Обычный</dcsset:right>
					<dcsset:viewMode>Normal</dcsset:viewMode>
					<dcsset:userSettingID>1b6d7f45-8c9a-42c6-cf5a-3d7b9a26f106</dcsset:userSettingID>
				</dcsset:item>
			</dcsset:filter>
		</dcsset:settings>
	</settingsVariant>
</DataCompositionSchema>
'@
            $schemaDump = @'
<?xml version="1.0" encoding="UTF-8"?>
<DataCompositionSchema xmlns="http://v8.1c.ru/8.1/data-composition-system/schema" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:dcsset="http://v8.1c.ru/8.1/data-composition-system/settings" xmlns:dcscor="http://v8.1c.ru/8.1/data-composition-system/core" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
	<settingsVariant>
		<dcsset:settings>
			<dcsset:filter>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Статус</dcsset:left>
					<dcsset:comparisonType>InList</dcsset:comparisonType>
					<dcsset:right xsi:type="dcscor:DesignTimeValue">Перечисление.Статусы.Начат</dcsset:right>
					<dcsset:right xsi:type="dcscor:DesignTimeValue">Перечисление.Статусы.Завершен</dcsset:right>
					<dcsset:userSettingID>6c1e2a90-3f4b-4d71-9a05-8e2c4b71a101</dcsset:userSettingID>
				</dcsset:item>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Цех</dcsset:left>
					<dcsset:comparisonType>InList</dcsset:comparisonType>
					<dcsset:right xsi:type="v8:ValueListType">
						<v8:valueType/>
						<v8:lastId xsi:type="xs:decimal">-1</v8:lastId>
					</dcsset:right>
					<dcsset:userSettingID>0a5c6e34-7b8f-41b5-be49-2c6a8f15e105</dcsset:userSettingID>
				</dcsset:item>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Режим</dcsset:left>
					<dcsset:comparisonType>Equal</dcsset:comparisonType>
					<dcsset:right xsi:type="xs:string">Обычный</dcsset:right>
					<dcsset:viewMode>Normal</dcsset:viewMode>
					<dcsset:userSettingID>1b6d7f45-8c9a-42c6-cf5a-3d7b9a26f106</dcsset:userSettingID>
				</dcsset:item>
			</dcsset:filter>
		</dcsset:settings>
	</settingsVariant>
</DataCompositionSchema>
'@
            $head = New-GhCommit -Gh $gh -Parent $base -Changes @([pscustomobject]@{Path=$epfTemplate; Bytes=$utf8.GetBytes($schemaSrc)}) -Message 'СКД исходник'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state = Read-GitStateFile $sb
            $state.commit = $head
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $cacheSchema = Join-Path (Join-Path $sb 'git/ext/work') $epfTemplate
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheSchema))
            [IO.File]::WriteAllText($cacheSchema, $schemaDump, $utf8Bom)

            # 1. Шум выгрузки 8.3.27 не создаёт PR ни на -GitImport, ни на -GitExport.
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'шум СКД (ValueListType + QuickAccess) вызвал ложный PR при GitImport'
            $exp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($exp.ExitCode -eq 0 -and ($exp.Output -match 'выгружать нечего')) 'шум СКД вызвал ложный PR при GitExport'

            # 2. Реальное изменение значения отбора попадает в PR.
            [IO.File]::WriteAllText($cacheSchema, $schemaDump.Replace('Перечисление.Статусы.Завершен', 'Перечисление.Статусы.Отменен'), $utf8Bom)
            $realVal = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realVal.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realVal.Output -match 'Template\.xml')) 'смена значения отбора СКД была пропущена'

            # 3. Смена Normal -> Inaccessible попадает в PR.
            $state = Read-GitStateFile $sb; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText($cacheSchema, $schemaDump.Replace('<dcsset:viewMode>Normal</dcsset:viewMode>', '<dcsset:viewMode>Inaccessible</dcsset:viewMode>'), $utf8Bom)
            $realVm = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realVm.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realVm.Output -match 'Template\.xml')) 'смена viewMode Normal -> Inaccessible была пропущена'

            # 4. Появление <v8:presentation> внутри ValueListType не теряется.
            $state = Read-GitStateFile $sb; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $withPres = $schemaSrc.Replace('<v8:value xsi:type="dcscor:DesignTimeValue">Перечисление.Статусы.Начат</v8:value>', '<v8:value xsi:type="dcscor:DesignTimeValue">Перечисление.Статусы.Начат</v8:value><v8:presentation>Начат</v8:presentation>')
            [IO.File]::WriteAllText($cacheSchema, $withPres, $utf8Bom)
            $realPres = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realPres.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realPres.Output -match 'Template\.xml')) 'добавление v8:presentation внутри ValueListType было пропущено'
        }
    },
    @{
        Name = 'git-drift-readme-command-and-confirm'
        Text = 'Не-1С файлы (README.md, tests/*) внутри processings/<папка>/ не вызывают дрифт и не удаляются; перестановка свойств <Command>/<Attribute> в Form.xml и промежуточная обработка с обновлёнными version/fileHash не создают ложный PR (но реальные правки и version на том же коммите ловятся); после «Загрузить main всё равно» повторный вопрос «Загрузить» не показывается, кроме случаев с предупреждением.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            $epfReadme = 'processings/Печать/README.md'
            $epfTest = 'processings/Печать/tests/check.py'
            $epfModule = 'processings/Печать/Печать/Ext/ObjectModule.bsl'
            $epfFormDesc = 'processings/Печать/Печать/Forms/Форма.xml'
            $epfForm = 'processings/Печать/Печать/Forms/Форма/Ext/Form.xml'
            $formDesc = "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`r`n<MetaDataObject xmlns=`"http://v8.1c.ru/8.3/MDClasses`"><Form><Properties><Name>Форма</Name></Properties></Form></MetaDataObject>`r`n"
            $formV2Main = '<?xml version="1.0" encoding="UTF-8"?><Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core"><Attributes><Attribute name="Адрес" id="1"><Type><v8:Type>xs:string</v8:Type></Type></Attribute></Attributes><Commands><Command name="Догрузить" id="2"><Action>Догрузить</Action><Title><v8:item><v8:lang>ru</v8:lang><v8:content>Догрузить</v8:content></v8:item></Title></Command></Commands></Form>'
            $formV2Dump = '<?xml version="1.0" encoding="UTF-8"?><Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core"><Attributes><Attribute name="Адрес" id="1"><Type><v8:Type>xs:string</v8:Type></Type></Attribute></Attributes><Commands><Command name="Догрузить" id="2"><Title><v8:item><v8:lang>ru</v8:lang><v8:content>Догрузить</v8:content></v8:item></Title><Action>Догрузить</Action></Command></Commands></Form>'
            $withDocs = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=$epfReadme; Bytes=$utf8.GetBytes("# Описание`n")},
                [pscustomobject]@{Path=$epfTest; Bytes=$utf8.GetBytes("assert True`n")},
                [pscustomobject]@{Path=$epfFormDesc; Bytes=$utf8.GetBytes($formDesc)},
                [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($formV2Main)}) -Message 'Документация и форма'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $withDocs
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $work = Join-Path $sb 'git/ext/work'
            $cacheMod = Join-Path $work $epfModule
            $cacheFormDesc = Join-Path $work $epfFormDesc
            $cacheForm = Join-Path $work $epfForm
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheFormDesc))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheForm))
            [IO.File]::WriteAllText($cacheFormDesc, $formDesc, $utf8Bom)
            [IO.File]::WriteAllText($cacheForm, $formV2Dump, $utf8Bom)
            $state = Read-GitStateFile $sb
            $state.commit = $withDocs; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            # 1. README.md и tests/* в Git при совпадении 1С-дампа (с переставленными тегами <Command>) не вызывают дрифт и перезагрузку.
            $sameImp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($sameImp.ExitCode -eq 0 -and ($sameImp.Output -match 'загружать нечего')) 'README.md или порядок тегов <Command> вызвали ложную загрузку или PR'
            $sameExp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($sameExp.ExitCode -eq 0 -and ($sameExp.Output -match 'выгружать нечего')) 'README.md или порядок тегов <Command> вызвали ложный PR при выгрузке'
            # Изменение только README.md в main не требует пересборки/перезагрузки обработки.
            $readmeOnly = New-GhCommit -Gh $gh -Parent $withDocs -Changes @(
                [pscustomobject]@{Path=$epfReadme; Bytes=$utf8.GetBytes("# Обновлённое описание`n")}) -Message 'Правка README'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $readmeOnly
            $onlyReadmeImp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($onlyReadmeImp.ExitCode -eq 0 -and ($onlyReadmeImp.Output -match 'загружать нечего')) 'изменение только README.md вызвало перезагрузку обработки'
            # При реальной правке модуля в temp в PR попадает только ObjectModule.bsl, без удаления README.md и tests/*.
            $modV2 = "Процедура Печать()`n// v2`nКонецПроцедуры`n"
            $com.bases.erp_temp_test.processings[0].content = $modV2
            $realEdit = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            $editPrSha = (Read-GitStateFile $sb).pendingCommit
            Check ($realEdit.ExitCode -eq 0 -and $editPrSha -and ($realEdit.Output -match 'ObjectModule\.bsl') -and -not ($realEdit.Output -match 'README\.md|check\.py')) 'в PR с правкой модуля попало удаление README.md или tests/*'
            $editPrFiles = Get-GhFiles $gh $editPrSha
            Check ($editPrFiles.ContainsKey($epfReadme) -and $editPrFiles.ContainsKey($epfTest)) 'PR удалил README.md или tests/* из дерева'
            # 2. Точный репро PR #293: промежуточная версия с README.md, переставленным <Command>, и новыми version/fileHash без loadedProcessings.
            $modV2Ver = $modV2 + "Процедура СведенияОВнешнейОбработке()`n`tПараметрыРегистрации.Версия = `"02.12.2026.1`";`nКонецПроцедуры`n"
            $middle = New-GhCommit -Gh $gh -Parent $readmeOnly -Changes @(
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($modV2Ver)}) -Message 'Промежуточная v2'
            $modV3 = "Процедура Печать()`n// v3`nКонецПроцедуры`n"
            $head = New-GhCommit -Gh $gh -Parent $middle -Changes @(
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($modV3)}) -Message 'Новая v3'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $com.bases.erp_temp_test.processings[0].content = $modV2Ver
            $com.bases.erp_temp_test.processings[0].version = '02.12.2026'
            $sha256 = [Security.Cryptography.SHA256]::Create()
            try { $newDash = [BitConverter]::ToString($sha256.ComputeHash($utf8.GetBytes($modV2Ver))) } finally { $sha256.Dispose() }
            $cacheFile = Join-Path $sb 'git/ext/work/processings.cache.json'
            $cacheObj = [IO.File]::ReadAllText($cacheFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $cacheObj.'Печать' = $cacheObj.'Печать' -replace '^[^|]+', $newDash
            [IO.File]::WriteAllText($cacheFile, (ConvertTo-Json $cacheObj), $utf8Bom)
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheFormDesc))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheForm))
            [IO.File]::WriteAllText($cacheMod, $modV2Ver.Replace("`n", "`r`n"), $utf8)
            [IO.File]::WriteAllText($cacheFormDesc, $formDesc, $utf8Bom)
            [IO.File]::WriteAllText($cacheForm, $formV2Dump, $utf8Bom)
            $state = Read-GitStateFile $sb
            $state.commit = $readmeOnly; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            $state.loadedProcessings = @{}
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            Reset-FakeState $sb
            $repro = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $repro -LocksExpected $false
            Check ((Read-GitStateFile $sb).commit -eq $head -and -not (Read-GitStateFile $sb).pendingCommit) 'промежуточная обработка с README.md, <Command> и обновлённой карточкой создала ложный PR'
            # Контроль: изменение значения <Action> в <Command> на том же коммите обязано попасть в PR.
            [IO.File]::WriteAllText($cacheForm, $formV2Dump.Replace('<Action>Догрузить</Action>', '<Action>ДругаяКоманда</Action>'), $utf8Bom)
            $state = Read-GitStateFile $sb
            $state.commit = $middle; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $realCmd = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realCmd.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realCmd.Output -match 'Form\.xml')) 'реальное изменение <Action> в <Command> было пропущено'
            # Контроль: изменение title карточки при промежуточной версии кода обязано попасть в PR (manifest.json).
            [IO.File]::WriteAllText($cacheForm, $formV2Dump, $utf8Bom)
            $com.bases.erp_temp_test.processings[0].title = 'Изменённый заголовок'
            $state = Read-GitStateFile $sb
            $state.commit = $readmeOnly; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $realCard = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realCard.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realCard.Output -match 'manifest\.json')) 'реальное изменение title карточки при промежуточной версии обработки было пропущено'
            # Контроль: ручная правка version карточки при промежуточных исходниках (отсутствующая в manifest.json и коде) обязана попасть в PR.
            $com.bases.erp_temp_test.processings[0].title = 'Печать актов'
            $com.bases.erp_temp_test.processings[0].version = '9.99'
            $state = Read-GitStateFile $sb
            $state.commit = $readmeOnly; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $realVer = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            $verPrSha = (Read-GitStateFile $sb).pendingCommit
            Check ($realVer.ExitCode -eq 0 -and $verPrSha -and ($realVer.Output -match 'manifest\.json')) 'ручная правка version при промежуточных исходниках была пропущена'
            $verRows = @($utf8.GetString((Get-GhBlob $gh (Get-GhFiles $gh $verPrSha)['processings/manifest.json'])) | ConvertFrom-Json)
            Check (@($verRows | Where-Object { $_.folder -eq 'Печать' -and $_.version -ceq '9.99' }).Count -eq 1) 'ручная версия 9.99 не сохранилась в manifest.json PR'
            $com.bases.erp_temp_test.processings[0].version = '02.12.2026'
            # 3. После «Загрузить main всё равно» повторный Confirm-Ui «Загрузить» не показывается (кроме предупреждений).
            $com.bases.erp_temp_test.processings[0].title = 'Печать актов'
            $com.bases.erp_temp_test.processings[0].content = '// ручная правка без main'
            $state = Read-GitStateFile $sb
            $state.commit = $readmeOnly; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            Reset-FakeState $sb
            $noRepeat = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='one'; Header='правки после прошлой загрузки'; Item='^Загрузить main всё равно'})
            Check-DeployCommon $noRepeat -LocksExpected $false
            Check ($noRepeat.Unexpected.Count -eq 0 -and $noRepeat.UnusedAnswers -eq 0 -and (Read-GitStateFile $sb).commit -eq $head) ("после «Загрузить main всё равно» показан лишний вопрос: " + ($noRepeat.Unexpected -join ' | '))
            # Контроль: при наличии предупреждения (в main удалено расширение, которое было в known) Confirm-Ui всё же показывается.
            $headFilesNow = Get-GhFiles $gh $head
            $delExt = @($headFilesNow.Keys | Where-Object { $_.StartsWith('extensions/Доработки/') } | ForEach-Object { [pscustomobject]@{Path=$_; Bytes=$null} })
            $headNoExt = New-GhCommit -Gh $gh -Parent $head -Changes $delExt -Message 'Убрать Доработки из main'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $headNoExt
            $state = Read-GitStateFile $sb
            $state.commit = $readmeOnly; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            Reset-FakeState $sb
            $warnAsk = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='one'; Header='правки после прошлой загрузки'; Item='^Загрузить main всё равно'},
                @{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $warnAsk -LocksExpected $false
            Check ($warnAsk.Unexpected.Count -eq 0 -and $warnAsk.UnusedAnswers -eq 0 -and (Read-GitStateFile $sb).commit -eq $headNoExt) 'при предупреждении о пропавшем расширении не запрошено подтверждение «Загрузить»'
        }
    },
    @{
        Name = 'git-drift-rights-order'
        Text = 'Перестановка блоков object/right/restrictionTemplate, отступов и перевода строки в Rights.xml при повторной выгрузке Конфигуратором не создаёт ложный PR и снимает старый pending PR. Реальные изменения прав и RLS сохраняются в PR.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $xmlRel = 'Roles/ПросмотрОстатков/Ext/Rights.xml'
            $path = 'extensions/Адаптация/' + $xmlRel
            $rightsBase = @"
<?xml version="1.0" encoding="UTF-8"?>
<Rights xmlns="http://v8.1c.ru/8.2/roles" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="Rights" version="2.20">
	<setForNewObjects>false</setForNewObjects>
	<setForAttributesByDefault>true</setForAttributesByDefault>
	<independentRightsOfChildObjects>false</independentRightsOfChildObjects>
	<object>
		<name>DataProcessor.ОбеспечениеЗаказа</name>
		<right>
			<name>Use</name>
			<value>true</value>
		</right>
		<right>
			<name>View</name>
			<value>true</value>
		</right>
	</object>
</Rights>
"@
            $rightsMain = @"
<?xml version="1.0" encoding="utf-8"?>
<Rights xmlns="http://v8.1c.ru/8.2/roles" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="Rights" version="2.20">
	<setForNewObjects>false</setForNewObjects>
	<setForAttributesByDefault>true</setForAttributesByDefault>
	<independentRightsOfChildObjects>false</independentRightsOfChildObjects>
	<object>
		<name>DataProcessor.ОбеспечениеЗаказа</name>
		<right>
			<name>View</name>
			<value>true</value>
		</right>
		<right>
			<name>Use</name>
			<value>true</value>
		</right>
	</object>
	<object>
		<name>InformationRegister.ОстаткиПоставщиков</name>
		<right>
			<name>Read</name>
			<value>true</value>
			<restrictionByCondition>
				<condition>ГДЕ Разрешено = ИСТИНА</condition>
			</restrictionByCondition>
		</right>
	</object>
	<restrictionTemplate>
		<name>ШаблонБ</name>
		<condition>#Параметр(1)</condition>
	</restrictionTemplate>
	<restrictionTemplate>
		<name>ШаблонА</name>
		<condition>#Параметр(2)</condition>
	</restrictionTemplate>
</Rights>
"@ + "`r`n"
            $rightsDump = @"
<?xml version="1.0" encoding="UTF-8"?>
<Rights xmlns="http://v8.1c.ru/8.2/roles" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="Rights" version="2.20">
	<setForNewObjects>false</setForNewObjects>
	<setForAttributesByDefault>true</setForAttributesByDefault>
	<independentRightsOfChildObjects>false</independentRightsOfChildObjects>
	<object>
		<name>InformationRegister.ОстаткиПоставщиков</name>
		<right>
			<name>Read</name>
			<value>true</value>
			<restrictionByCondition>
				<condition>ГДЕ Разрешено = ИСТИНА</condition>
			</restrictionByCondition>
		</right>
	</object>
	<object>
		<name>DataProcessor.ОбеспечениеЗаказа</name>
		<right>
			<name>Use</name>
			<value>true</value>
		</right>
		<right>
			<name>View</name>
			<value>true</value>
		</right>
	</object>
	<restrictionTemplate>
		<name>ШаблонА</name>
		<condition>#Параметр(2)</condition>
	</restrictionTemplate>
	<restrictionTemplate>
		<name>ШаблонБ</name>
		<condition>#Параметр(1)</condition>
	</restrictionTemplate>
</Rights>
"@
            $dumps['Адаптация'][$xmlRel] = $rightsBase.Replace("`r`n", "`n")
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $base
            $head = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=$path; Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $rightsMain)}) -Message 'Добавить право чтения регистра'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $clearPending = {
                param([string]$Commit)
                $st = Read-GitStateFile $sb
                $st.commit = $Commit; $st.pendingBranch = ''; $st.pendingCommit = ''; $st.pendingUrl = ''; $st.pendingNumber = 0
                [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $st -Depth 6), $utf8Bom)
            }
            # 1. Выгрузка с переставленными object/right/restrictionTemplate совпадает с main (импорт и ручная выгрузка).
            $dumps['Адаптация'][$xmlRel] = $rightsDump.Replace("`r`n", "`n")
            & $clearPending $head
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check-DeployCommon $same -LocksExpected $false
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего') -and -not (Read-GitStateFile $sb).pendingCommit) 'перестановка object/right/restrictionTemplate в Rights.xml создала ложный PR'
            $exp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check-DeployCommon $exp -LocksExpected $false
            Check ($exp.ExitCode -eq 0 -and ($exp.Output -match 'выгружать нечего')) 'ручная выгрузка посчитала перестановку в Rights.xml правкой'
            # 2. Старый открытый PR с переставленным Rights.xml поверх прежней основы (как после старого гейта) не блокирует загрузку main.
            $staleSha = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=$path; Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $rightsDump)}) -Message 'Правки temp со старым гейтом'
            Set-GhBranch -Gh $gh -Branch 'temp/stale-rights' -Sha $staleSha -Create
            $st = Read-GitStateFile $sb
            $st.commit = $staleSha; $st.pendingBranch = 'temp/stale-rights'; $st.pendingCommit = $staleSha; $st.pendingNumber = 99; $st.pendingUrl = 'https://example.invalid/pr/99'
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $st -Depth 6), $utf8Bom)
            $unblocked = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check-DeployCommon $unblocked -LocksExpected $false
            Check ($unblocked.ExitCode -eq 0 -and ($unblocked.Output -match 'загружать нечего') -and (Read-GitStateFile $sb).commit -eq $head) 'старый pending PR с переставленным Rights.xml заблокировал загрузку main'
            # 3. Контроль реальных изменений Rights.xml: все обязаны создавать PR.
            $cases = @(
                @{ Label = 'смена значения права true->false'; Xml = $rightsDump.Replace('<value>true</value>', '<value>false</value>') },
                @{ Label = 'удаление блока object'; Xml = $rightsBase },
                @{ Label = 'добавление права'; Xml = $rightsDump.Replace("<name>Read</name>`r`n`t`t`t<value>true</value>", "<name>Read</name>`r`n`t`t`t<value>true</value>`r`n`t`t</right>`r`n`t`t<right>`r`n`t`t`t<name>View</name>`r`n`t`t`t<value>true</value>") },
                @{ Label = 'правка текста условия RLS'; Xml = $rightsDump.Replace('Разрешено = ИСТИНА', 'Разрешено = ЛОЖЬ') },
                @{ Label = 'правка setForNewObjects'; Xml = $rightsDump.Replace('<setForNewObjects>false</setForNewObjects>', '<setForNewObjects>true</setForNewObjects>') },
                @{ Label = 'дубликат имени object'; Xml = $rightsDump.Replace('</Rights>', "`t<object>`r`n`t`t<name>DataProcessor.ОбеспечениеЗаказа</name>`r`n`t</object>`r`n</Rights>") }
            )
            foreach ($tc in $cases) {
                & $clearPending $head
                $dumps['Адаптация'][$xmlRel] = $tc.Xml.Replace("`r`n", "`n")
                $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
                Check-DeployCommon $res -LocksExpected $false
                $afterSt = Read-GitStateFile $sb
                Check ($res.ExitCode -eq 0 -and $afterSt.pendingCommit -and ($res.Output -match 'Rights\.xml')) ("реальная правка Rights.xml была пропущена: " + $tc.Label)
            }
        }
    },
    @{
        Name = 'git-loaded-extension-hash'
        Text = 'Гейт запоминает пару HashSum (БД) и dumpSha256 (контрольный дамп редактируемой конфигурации) загруженного расширения. Пока оба совпадают, любой XML-шум Конфигуратора не создаёт ложный PR и не мешает загрузке main; правка по Ctrl+S без F7 и правка с F7 ловятся, откат состояние не перезаписывает.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempHash 'HashExtV1==' -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $catRel = 'Catalogs/Товары.xml'
            $catPath = 'extensions/Адаптация/' + $catRel
            $catV1 = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Catalog><Properties><Name>Товары</Name></Properties></Catalog></MetaDataObject>'
            $catV2 = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Catalog><Properties><Name>Товары</Name><CodeLength>11</CodeLength></Properties></Catalog></MetaDataObject>'
            $catV3 = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Catalog><Properties><Name>Товары</Name><CodeLength>15</CodeLength></Properties></Catalog></MetaDataObject>'
            $catV4 = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Catalog><Properties><Name>Товары</Name><CodeLength>20</CodeLength></Properties></Catalog></MetaDataObject>'
            $dumpV2 = $catV2.Replace('</Properties>', '<UnknownConfiguratorTag>2</UnknownConfiguratorTag></Properties>')
            $dumpV3 = $catV3.Replace('</Properties>', '<UnknownConfiguratorTag>3</UnknownConfiguratorTag></Properties>')
            $dumpV4 = $catV4.Replace('</Properties>', '<UnknownConfiguratorTag>4</UnknownConfiguratorTag></Properties>')
            $dumps['Адаптация'][$catRel] = $catV1
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $base
            $v2Commit = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=$catPath; Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $catV2)}) -Message 'Обновить справочник v2'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $v2Commit
            $makeStub = {
                param([string]$ExtHash, [string]$PostDumpXml, [string]$Decision = '', [switch]$AbortWithCheckedFile)
                @'
param([string]$Kit = '', [string]$GitCardWatchFile = '', [string]$KitSource = '', [string]$KitBranch = '', [string]$ActionsDir = '', [string]$Config = '', [string]$UiChannel = '', [string]$OnNotGreen = '', [string]$OnSessions = '')
$dir = Join-Path $PSScriptRoot ('runs\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$items = @()
if ($Kit) {
    $items = @(Get-ChildItem -LiteralPath $Kit -Directory | Where-Object { $_.Name -ne 'actions' } | ForEach-Object { @{ name = $_.Name; loadTried = $true; touched = $true; loaded = $true } })
}
if ('__DECISION__' -ne 'rolledBack' -and $env:CI_FAKE_SCENARIO -and (Test-Path -LiteralPath $env:CI_FAKE_SCENARIO)) {
    $sc = [IO.File]::ReadAllText($env:CI_FAKE_SCENARIO, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
    $sc.dumps.'Адаптация'.'Catalogs/Товары.xml' = '__POSTDUMP__'
    [IO.File]::WriteAllText($env:CI_FAKE_SCENARIO, (ConvertTo-Json -InputObject $sc -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
}
$checked = @{ ok = $true; extensions = @{ 'Адаптация' = @{ version = '2'; hash = '__HASH__' } }; processings = @{} }
if ('__ABORT__' -eq '1') {
    $resume = @{ version = 1; runId = (Split-Path -Leaf $dir); baseKey = 'erp_temp_test'; kit = @{ items = $items; processings = @() } }
    [IO.File]::WriteAllText((Join-Path $dir 'resume.json'), (ConvertTo-Json -InputObject $resume -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
    [IO.File]::WriteAllText((Join-Path $dir 'checked-state.json'), (ConvertTo-Json -InputObject $checked -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
    exit 1
}
$verdict = @{ baseKey = 'erp_temp_test'; verdict = 'GREEN'; runId = (Split-Path -Leaf $dir); kitDecision = '__DECISION__'; kitItems = $items; kitProcessings = @(); checkedState = $checked }
[IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
exit 0
'@.Replace('__HASH__', $ExtHash).Replace('__POSTDUMP__', $PostDumpXml).Replace('__DECISION__', $Decision).Replace('__ABORT__', $(if ($AbortWithCheckedFile) { '1' } else { '0' }))
            }
            # 1. Полная загрузка v2 сохраняет HashSum и dumpSha256 расширения в loadedExtensions после Set-GitLoaded.
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), (& $makeStub 'HashExtV2==' $dumpV2), $utf8Bom)
            $loadV2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check-DeployCommon $loadV2 -LocksExpected $false
            $stV2 = Read-GitStateFile $sb
            $recV2 = if ($stV2.PSObject.Properties['loadedExtensions'] -and $stV2.loadedExtensions.PSObject.Properties['Адаптация']) { $stV2.loadedExtensions.'Адаптация' } else { $null }
            Check ($stV2.commit -eq $v2Commit -and $null -ne $recV2 -and ([string]$recV2.hash) -ceq 'HashExtV2==' -and ([string]$recV2.dumpSha256) -match '^[0-9a-f]{64}$') 'после полной загрузки HashSum и dumpSha256 расширения не сохранились в loadedExtensions'
            # 2. Конфигуратор выгружает неизвестный XML-шум, но HashSum и dumpSha256 совпадают: ни PR, ни перезагрузки.
            $comV2 = New-ComState -TempHash 'HashExtV2==' -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps['Адаптация'][$catRel] = $dumpV2
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV2
            Check-DeployCommon $same -LocksExpected $false
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего') -and -not (Read-GitStateFile $sb).pendingCommit) 'при совпадении HashSum и dumpSha256 XML-шум Конфигуратора вызвал ложный PR или перезагрузку'
            $expSame = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $comV2
            Check-DeployCommon $expSame -LocksExpected $false
            Check ($expSame.ExitCode -eq 0 -and ($expSame.Output -match 'выгружать нечего')) 'ручная выгрузка при совпадении HashSum и dumpSha256 посчитала XML-шум правкой'
            # 3. В main вышла версия v3, в temp всё ещё v2 с XML-шумом и совпавшими HashSum+dumpSha256: загрузка v3 идёт без ложного PR.
            $v3Commit = New-GhCommit -Gh $gh -Parent $v2Commit -Changes @(
                [pscustomobject]@{Path=$catPath; Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $catV3)}) -Message 'Обновить справочник v3'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $v3Commit
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), (& $makeStub 'HashExtV3==' $dumpV3), $utf8Bom)
            $loadV3 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV2
            Check-DeployCommon $loadV3 -LocksExpected $false
            $stV3 = Read-GitStateFile $sb
            $recV3 = if ($stV3.PSObject.Properties['loadedExtensions'] -and $stV3.loadedExtensions.PSObject.Properties['Адаптация']) { $stV3.loadedExtensions.'Адаптация' } else { $null }
            Check ($stV3.commit -eq $v3Commit -and -not $stV3.pendingCommit -and $null -ne $recV3 -and ([string]$recV3.hash) -ceq 'HashExtV3==' -and ([string]$recV3.dumpSha256) -cne ([string]$recV2.dumpSha256)) 'при совпадении HashSum и dumpSha256 расширение не обновилось до v3 без ложного PR'
            # 4. Откат прогона v4 не перезаписывает сохранённые HashExtV3== и dumpSha256.
            $v4Commit = New-GhCommit -Gh $gh -Parent $v3Commit -Changes @(
                [pscustomobject]@{Path=$catPath; Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $catV4)}) -Message 'Обновить справочник v4'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $v4Commit
            $comV3 = New-ComState -TempHash 'HashExtV3==' -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps['Адаптация'][$catRel] = $dumpV3
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), (& $makeStub 'HashExtV4==' $dumpV4 -Decision 'rolledBack'), $utf8Bom)
            $rb = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV3
            Check-DeployCommon $rb -LocksExpected $false
            $stRb = Read-GitStateFile $sb
            $recRb = if ($stRb.PSObject.Properties['loadedExtensions'] -and $stRb.loadedExtensions.PSObject.Properties['Адаптация']) { $stRb.loadedExtensions.'Адаптация' } else { $null }
            Check ($null -ne $recRb -and ([string]$recRb.hash) -ceq 'HashExtV3==' -and ([string]$recRb.dumpSha256) -ceq ([string]$recV3.dumpSha256)) 'откат прогона перезаписал состояние расширения в loadedExtensions'
            # 5. Обрыв прогона без verdict.json, но с checked-state.json сохраняет HashExtV4== и dumpSha256 и не даёт ложный PR.
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), (& $makeStub 'HashExtV4==' $dumpV4 -AbortWithCheckedFile), $utf8Bom)
            $ab = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV3
            Check ($ab.ExitCode -eq 1) 'оборванный прогон v4 должен вернуть код 1'
            $stAb = Read-GitStateFile $sb
            $recAb = if ($stAb.PSObject.Properties['loadedExtensions'] -and $stAb.loadedExtensions.PSObject.Properties['Адаптация']) { $stAb.loadedExtensions.'Адаптация' } else { $null }
            Check ($null -ne $recAb -and ([string]$recAb.hash) -ceq 'HashExtV4==' -and ([string]$recAb.dumpSha256) -match '^[0-9a-f]{64}$') 'при обрыве с checked-state.json HashSum и dumpSha256 расширения не сохранились'
            $comV4 = New-ComState -TempHash 'HashExtV4==' -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps['Адаптация'][$catRel] = $dumpV4
            $afterAb = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV4
            Check-DeployCommon $afterAb -LocksExpected $false
            Check ($afterAb.ExitCode -eq 0 -and ($afterAb.Output -match 'загружать нечего') -and (Read-GitStateFile $sb).commit -eq $v4Commit) 'после обрыва с checked-state.json повторный импорт создал ложный PR'
            $stateV4Saved = [IO.File]::ReadAllText((Join-Path $sb 'git/ext/state.json'), [Text.Encoding]::UTF8)
            # 6a. Контроль (Ctrl+S без F7): HashSum в БД прежний (HashExtV4==), но редактируемый дамп изменён -> правка ОБЯЗАНА попасть в PR!
            $dumps['Адаптация'][$catRel] = $catV4.Replace('20', '98')
            $ctrlS = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV4
            Check-DeployCommon $ctrlS -LocksExpected $false
            $stCtrlS = Read-GitStateFile $sb
            $stillLoadedCtrlS = ($null -ne $stCtrlS.PSObject.Properties['loadedExtensions']) -and ($null -ne $stCtrlS.loadedExtensions.PSObject.Properties['Адаптация'])
            Check ($ctrlS.ExitCode -eq 0 -and $stCtrlS.pendingCommit -and ($ctrlS.Output -match 'Товары\.xml') -and -not $stillLoadedCtrlS) 'правка редактируемой конфигурации без обновления БД (Ctrl+S без F7) была пропущена'
            # 6b. Контроль (правка с F7): сменился и HashSum -> правка попадает в PR, запись loadedExtensions сбрасывается.
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), $stateV4Saved, $utf8Bom)
            $comManual = New-ComState -TempHash 'HashExtManual==' -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps['Адаптация'][$catRel] = $catV4.Replace('20', '99')
            $manual = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comManual
            Check-DeployCommon $manual -LocksExpected $false
            $stManual = Read-GitStateFile $sb
            $stillLoaded = ($null -ne $stManual.PSObject.Properties['loadedExtensions']) -and ($null -ne $stManual.loadedExtensions.PSObject.Properties['Адаптация'])
            Check ($manual.ExitCode -eq 0 -and $stManual.pendingCommit -and ($manual.Output -match 'Товары\.xml') -and -not $stillLoaded) 'ручная правка расширения при смене HashSum была пропущена или не сбросила loadedExtensions'
        }
    },
    @{
        Name = 'git-loaded-state-after-abort'
        Text = 'После обрыва прогона без verdict.json загруженные гейтом объекты запоминаются пообъектно (для обработок по SHA-256 файла). Повторный импорт не создаёт мусорный PR, обновляет новое и ловит реальную правку в базе; откат состояние не записывает.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $procV1 = New-PrintProcessing '1' $printOld
            $procV2 = New-PrintProcessing '2' $printNew
            $procV2Manual = New-PrintProcessing '2' ($printNew + "`n// ручная правка в temp")
            $com = New-ComState -TempProcessings @($procV1)
            $dumps = New-GitDumps
            $extMod = 'CommonModules/Модуль/Ext/Module.bsl'
            $dumps['Адаптация'][$extMod] = 'Процедура Старая() КонецПроцедуры'
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            $epfModule = 'processings/Печать/Печать/Ext/ObjectModule.bsl'
            $epfForm = 'processings/Печать/Печать/Forms/Форма/Ext/Form.xml'
            $formGit = '<Form xmlns="http://v8.1c.ru/8.3/xcf/logform"><Title>Форма v2</Title></Form>'
            $middle = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=('extensions/Адаптация/' + $extMod); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + 'Процедура Средняя() КонецПроцедуры')},
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($printNew)},
                [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($formGit)}) -Message 'Средний коммит (расширение и обработка v2)'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $middle
            # Вычислим SHA-256 бинарника procV2 (Export-Processings пишет UTF-8 без BOM в fake COM).
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            $v2Hash = -join @($sha256.ComputeHash($utf8.GetBytes($procV2.content)) | ForEach-Object { $_.ToString('x2') })
            $sha256.Dispose()
            # Определяем ref карточки из manifest.json базового коммита.
            $manifestArr = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString((Get-GhBlob -Gh $gh -Sha (Get-GhFiles -Gh $gh -Commit $base)['processings/manifest.json'])).TrimStart([char]0xFEFF))
            $procRef = [string]$manifestArr[0].ref
            # Заглушка run.ps1: фаза load прошла (resume.json записан), но прогон оборвался на действиях без verdict.json.
            $abortStub = @'
param([string]$Kit = '', [string]$KitSource = '', [string]$KitBranch = '', [string]$ActionsDir = '', [string]$Config = '', [string]$UiChannel = '', [string]$OnNotGreen = '', [string]$OnSessions = '')
$dir = Join-Path $PSScriptRoot ('runs\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$resume = @{
    version = 1; runId = (Split-Path -Leaf $dir); baseKey = 'erp_temp_test'
    phases = @{ load = @{ state = 'done'; from = (Split-Path -Leaf $dir) } }
    kit = @{
        items = @(@{ name = 'Адаптация'; loaded = $true; touched = $true })
        processings = @(@{ name = 'Печать'; folder = 'Печать'; ref = '__REF__'; newVersion = '2'; loaded = $true; touched = $true; loadedSha256 = '__SHA__' })
    }
}
[IO.File]::WriteAllText((Join-Path $dir 'resume.json'), (ConvertTo-Json -InputObject $resume -Depth 8), (New-Object System.Text.UTF8Encoding($true)))
Write-Host 'заглушка: загрузка прошла, затем тайм-аут действий (без verdict.json)'
exit 1
'@.Replace('__REF__', $procRef).Replace('__SHA__', $v2Hash)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $abortStub, $utf8Bom)
            $aborted = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($aborted.ExitCode -eq 1) 'оборванный прогон должен вернуть код 1'
            $stateAfterAbort = [IO.File]::ReadAllText((Join-Path $sb 'git/ext/state.json'), [Text.Encoding]::UTF8)
            # Теперь в temp реально стоят v2 расширения и обработки, причём Конфигуратор выгрузил неизвестный служебный XML-узел.
            $dumps['Адаптация'][$extMod] = 'Процедура Средняя() КонецПроцедуры'
            $comV2 = New-ComState -TempProcessings @($procV2)
            $work = Join-Path $sb 'git/ext/work'
            $cacheMod = Join-Path $work $epfModule
            $cacheForm = Join-Path $work $epfForm
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheForm))
            [IO.File]::WriteAllText($cacheMod, $printNew, $utf8)
            [IO.File]::WriteAllText($cacheForm, $formGit.Replace('</Form>', '<UnknownConfiguratorNoise>1</UnknownConfiguratorNoise></Form>'), $utf8Bom)
            # Обновим кэш дампов под новый Hash, чтобы fake1c не затёр cacheForm.
            $sha256b = [System.Security.Cryptography.SHA256]::Create()
            $v2BitHash = [System.BitConverter]::ToString($sha256b.ComputeHash($utf8.GetBytes($procV2.content)))
            $sha256b.Dispose()
            $cacheJson = Join-Path $sb 'git/ext/work/processings.cache.json'
            $v8Path = (Join-Path (Join-Path $sb 'bin') '1cv8.exe')
            [IO.File]::WriteAllText($cacheJson, (ConvertTo-Json @{ 'Печать' = ($v2BitHash + '|' + $v8Path) }), $utf8Bom)
            # 1. На том же коммите middle: ни PR, ни повторной загрузки (даже при неизвестном XML-шуме в Form.xml, т.к. SHA-256 бинарника совпал!).
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comV2
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'после обрыва прогона загруженная обработка или расширение вызвали PR или перезагрузку'
            # 1б. Если после обрыва вручную поправить расширение и выгрузить в PR,
            # loadedExtensions для него сбрасывается: повторная выгрузка не плодит коммиты, а возврат к прежней версии обнаруживается.
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), $stateAfterAbort, $utf8Bom)
            $dumps['Адаптация'][$extMod] = 'Процедура РучнаяПравка() КонецПроцедуры'
            $expExt = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $comV2 -Answers @(
                @{Kind='confirm'; Header='веткой temp/'; Yes=$true})
            Check-DeployCommon $expExt -LocksExpected $false
            $stAfterExp = Read-GitStateFile $sb
            $stillLoadedExt = ($null -ne $stAfterExp.PSObject.Properties['loadedExtensions']) -and ($null -ne $stAfterExp.loadedExtensions.PSObject.Properties['Адаптация'])
            Check (-not $stillLoadedExt) 'после выгрузки правок расширения в PR запись loadedExtensions не сброшена'
            $expRepeat = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $comV2
            Check ($expRepeat.ExitCode -eq 0 -and ($expRepeat.Output -match 'выгружать нечего')) 'повторная выгрузка после PR расширения заново нашла правки из-за старого loadedExtensions'
            # Когда main ушёл дальше от middle, возврат расширения обратно к загруженной версии middle обязан обнаружиться против PR.
            $head = New-GhCommit -Gh $gh -Parent $middle -Changes @(
                [pscustomobject]@{Path=('extensions/Адаптация/' + $extMod); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + 'Процедура Новая() КонецПроцедуры')},
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($printNew + "`n// v3")}) -Message 'Обработка и расширение v3'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $dumps['Адаптация'][$extMod] = 'Процедура Средняя() КонецПроцедуры'
            $expRevert = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $comV2 -Answers @(
                @{Kind='confirm'; Header='веткой temp/'; Yes=$false})
            Check ($expRevert.ExitCode -eq 0 -and ($expRevert.Output -match 'extensions/Адаптация: изменено 1')) 'возврат расширения к загруженной версии не обнаружился после выгрузки PR'
            # Восстановим состояние сразу после обрыва (state.json) для следующих проверок.
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), $stateAfterAbort, $utf8Bom)
            # 2. В main уже вышел коммит head (v3), в temp всё ещё v2 (после обрыва).
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $state = Read-GitStateFile $sb
            $state.commit = $base
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $upd = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $comV2 -Answers @(
                @{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $upd -LocksExpected $false
            Check ((Read-GitStateFile $sb).commit -eq $head -and -not (Read-GitStateFile $sb).pendingCommit) 'после обрыва обновление до v3 остановилось на ложном PR'
            # 3. Контроль: если в temp реально поправили обработку (другой SHA-256 бинарника), она обязана уйти в PR.
            $comManual = New-ComState -TempProcessings @($procV2Manual)
            $sha256m = [System.Security.Cryptography.SHA256]::Create()
            $manBitHash = [System.BitConverter]::ToString($sha256m.ComputeHash($utf8.GetBytes($procV2Manual.content)))
            $sha256m.Dispose()
            [IO.File]::WriteAllText($cacheJson, (ConvertTo-Json @{ 'Печать' = ($manBitHash + '|' + $v8Path) }), $utf8Bom)
            [IO.File]::WriteAllText($cacheMod, $procV2Manual.content, $utf8)
            $drift = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $comManual
            Check ($drift.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($drift.Output -match 'ObjectModule\.bsl')) 'реальная ручная правка обработки с другим SHA-256 была пропущена'
            # 4. Контроль: при откате (kitDecision=rolledBack) пообъектное состояние загруженного не записывается.
            $sb2 = New-GitSandbox ($Name + '-rb')
            $gh2 = Get-FakeGh $sb2
            $boot2 = Invoke-Script -Sandbox $sb2 -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=(New-GitDumps)} -Com (New-ComState -TempProcessings @($procV1)) -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot2 -LocksExpected $false
            $base2 = (Read-GitStateFile $sb2).pendingCommit
            $next2 = New-GhCommit -Gh $gh2 -Parent $base2 -Changes @([pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($printNew)}) -Message 'v2 для отката'
            Set-GhBranch -Gh $gh2 -Branch 'main' -Sha $next2
            $rbStub = @'
param([string]$Kit = '', [string]$KitSource = '', [string]$KitBranch = '', [string]$ActionsDir = '', [string]$Config = '', [string]$UiChannel = '', [string]$OnNotGreen = '', [string]$OnSessions = '')
$dir = Join-Path $PSScriptRoot ('runs\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$resume = @{ version = 1; runId = (Split-Path -Leaf $dir); phases = @{ load = @{ state = 'done' } }; kit = @{ items = @(); processings = @(@{ name = 'Печать'; folder = 'Печать'; ref = '__REF__'; loaded = $true; loadedSha256 = '__SHA__' }) } }
[IO.File]::WriteAllText((Join-Path $dir 'resume.json'), (ConvertTo-Json -InputObject $resume -Depth 8), (New-Object System.Text.UTF8Encoding($true)))
$verdict = @{ verdict = 'RED'; runId = (Split-Path -Leaf $dir); kitDecision = 'rolledBack'; kitItems = @(); kitProcessings = @(@{ name = 'Печать'; folder = 'Печать'; ref = '__REF__'; loaded = $true; loadedSha256 = '__SHA__' }) }
[IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
exit 1
'@.Replace('__REF__', $procRef).Replace('__SHA__', $v2Hash)
            [IO.File]::WriteAllText((Join-Path $sb2 'run.ps1'), $rbStub, $utf8Bom)
            $rbRes = Invoke-Script -Sandbox $sb2 -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=(New-GitDumps)} -Com (New-ComState -TempProcessings @($procV1))
            $st2 = Read-GitStateFile $sb2
            $hasLoadedProc = ($null -ne $st2.PSObject.Properties['loadedProcessings']) -and ($null -ne $st2.loadedProcessings.PSObject.Properties['Печать'])
            Check ($rbRes.ExitCode -eq 1 -and -not $hasLoadedProc) 'после отката комплекта в state.json записалась откаченная обработка'
        }
    },
    # ** Хлебников С.Ю. 20261124 Совпавший оригинальный EPF не пересобирается даже при отличающихся файлах форм.
    @{
        Name = 'git-import-site-exclusions'
        Text = 'исключённое расширение и обработка из старого снимка не попадают в импорт'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $fake = @{dumps=(New-GitDumps)}
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake $fake -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $snapshot = (Read-GitStateFile $sb).pendingCommit
            $form = [pscustomobject]@{Path='processings/Печать/Печать/Forms/Проверочная/Ext/Form.bin'; Bytes=[byte[]](1,2,3)}
            $module = [pscustomobject]@{Path='extensions/Адаптация/CommonModules/Образец/Ext/Module.bsl'; Bytes=$utf8.GetBytes('// новый файл')}
            $head = New-GhCommit -Gh $gh -Parent $snapshot -Changes @($form,$module) -Message 'два исключённых объекта'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), "@{ExcludedExtensions=@('Адаптация'); ExcludedProcessings=@('Печать')}", $utf8Bom)
            $load = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake $fake -Com $com
            Check ($load.ExitCode -eq 0 -and ($load.Output -match 'загружать нечего')) 'исключённый объект предложен к загрузке или отмечен как правка temp'
        }
    },
    @{
        Name = 'git-import-vendor-processing'
        Text = 'загрузка из git оставляет исходный файл поставщика по SHA и останавливается без оригинала'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{VendorProcessings=@('Печать')}
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '4.71.1' $printOld))
            $fake = @{dumps=(New-GitDumps)}
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake $fake -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $snapshot = (Read-GitStateFile $sb).pendingCommit
            $form = [pscustomobject]@{Path='processings/Печать/Печать/Forms/Проверочная/Ext/Form.bin'; Bytes=[byte[]](1,2,3)}
            $files = Get-GhFiles -Gh $gh -Commit $snapshot
            $rows = @($utf8.GetString((Get-GhBlob -Gh $gh -Sha $files['processings/manifest.json'])) | ConvertFrom-Json | ForEach-Object { $_ })
            $archiveRef = '10000000-0000-4000-8000-000000000002'
            $archivedFolder = 'Печать~' + $archiveRef
            $rows += @{folder=$archivedFolder;objectName='Печать';ref=$archiveRef;deleted=$true;fileHash=('sha256:' + ('f'*64))}
            $manifestText = ConvertTo-Json -InputObject @($rows) -Depth 8
            $cards = [pscustomobject]@{Path='processings/manifest.json';Bytes=$utf8.GetBytes($manifestText)}
            $archived = [pscustomobject]@{Path=("processings/{0}/Печать.xml" -f $archivedFolder);Bytes=$utf8.GetBytes('<archive/>')}
            $head = New-GhCommit -Gh $gh -Parent $snapshot -Changes @($form,$cards,$archived) -Message 'иной вывод формы и архивная карточка'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $load = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake $fake -Com $com
            Check ($load.ExitCode -eq 0 -and ($load.Output -match 'загружать нечего')) 'совпадающий EPF был предложен к пересборке'
            $files = Get-GhFiles -Gh $gh -Commit $head
            $old = $utf8.GetString((Get-GhBlob -Gh $gh -Sha $files['processings/manifest.json']))
            $other = $old -replace 'sha256:[0-9a-fA-F]{64}', ('sha256:' + ('0' * 64))
            Check ($other -ne $old) 'в исходном манифесте нет SHA-256'
            $manifest = [pscustomobject]@{Path='processings/manifest.json'; Bytes=$utf8.GetBytes($other)}
            $next = New-GhCommit -Gh $gh -Parent $head -Changes @($manifest) -Message 'другой оригинал'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $next
            $bad = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake $fake -Com $com -Answers @(
                @{Kind='one'; Header='правки после прошлой загрузки'; Item='Загрузить main всё равно'})
            Check (($bad.Output -match 'Нужен оригинал в binaries') -and $bad.ExitCode -ne 0) 'без оригинального файла началась сборка'
        }
    },
    # ** Хлебников С.Ю. 20261124 конец
    @{
        Name = 'git-import-actions'
        Text = '«Загрузить из git» и действия после обновления (actions/*.bsl в main): только новые действия - прогон без комплекта с -ActionsDir и -KitBranch, выполненные - в state.json, повтор - «загружать нечего»; с правкой расширения - действия папкой actions в комплекте, все; упавшее не записано выполненным и запускается следующей загрузкой'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            Set-GhBranch -Gh $gh -Branch 'main' -Sha (Read-GitStateFile $sb).pendingCommit
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            if (-not $head) { Check $false 'в тестовом репозитории отсутствует принятый снимок'; return }
            $action = { param([string]$Title, [string]$Body) $utf8.GetBytes(("// @Действие {0}`r`n// @Зачем для теста`r`n// @Автор Тест`r`n// @Задача 1`r`n{1}`r`n" -f $Title, $Body)) }
            $first = '20261120-01-Первое'
            $second = '20261120-02-Второе'
            $third = '20261121-01-Падает'
            $dependencies = @{}
            $dependencies[$first] = @()
            $dependencies[$second] = @("after/$first")
            $withActions = New-GhCommit -Gh $gh -Parent $head -Changes @(
                [pscustomobject]@{ Path = 'actions/dependencies.json'; Bytes = $utf8.GetBytes(($dependencies | ConvertTo-Json)) },
                [pscustomobject]@{ Path = ('actions/{0}.bsl' -f $first); Bytes = (& $action 'Первое' 'Журнал.Добавить("1");') },
                [pscustomobject]@{ Path = ('actions/{0}.bsl' -f $second); Bytes = (& $action 'Второе' 'Журнал.Добавить("2");') },
                [pscustomobject]@{ Path = 'actions/README.md'; Bytes = $utf8.GetBytes('Действия после обновления') }) -Message 'действия'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $withActions
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $stubs = { @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Recurse -Filter 'stub.txt' -ErrorAction SilentlyContinue | Sort-Object { $_.Directory.Name }) }

            # Только действия: расширения temp на main, прогон без комплекта.
            Reset-FakeState $sb
            $only = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'Загрузить в erp_temp_test из main'; Yes = $true })
            Check-DeployCommon $only -LocksExpected $false
            Check ($only.ExitCode -eq 0) ("код {0}, ждали 0: {1}" -f $only.ExitCode, (($only.Output | Select-Object -Last 3) -join ' | '))
            Check (@($only.Questions | Where-Object { $_ -match 'действия после обновления \(2\)' }).Count -eq 1) ('в вопросе не сказано, что загрузятся два новых действия: ' + ($only.Questions -join ' | '))
            Check (@($only.Output | Where-Object { $_.Contains(('+ actions/{0}.bsl' -f $first)) }).Count -eq 1) 'новое действие не названо в том, что изменит загрузка'
            $found = @(& $stubs)
            Check ($found.Count -eq 1) ("прогонов {0}, ждали один" -f $found.Count)
            if ($found.Count -ge 1) {
                $stub = [System.IO.File]::ReadAllText($found[0].FullName, $utf8)
                Check ($stub -match '(?m)^Kit=\s*$' -and $stub -match '(?m)^ActionsFrom=.*actions-') ("прогон только действий не без комплекта: " + $stub)
                Check ($stub -match '(?m)^KitBranch=main\s*$' -and $stub -match ('KitSource=git owner/ext@' + $withActions.Substring(0, 7))) ("в прогон не переданы ветка и коммит: " + $stub)
                Check ($stub -match ('actionfile=' + $first) -and $stub -match ('actionfile=' + $second)) ("в папке действий не оба действия: " + $stub)
            }
            $state = Read-GitStateFile $sb
            Check ((@($state.actionsDone) -contains $first) -and (@($state.actionsDone) -contains $second)) ('state.json: выполненные действия не записаны: ' + (@($state.actionsDone) -join ', '))
            Check ($state.commit -eq $withActions) 'после прогона действий state.json не на main'
            Check ([bool]$state.actionDependenciesBlob) 'в состоянии отсутствует версия проверенных зависимостей'
            $copied = @(Get-ChildItem (Join-Path $sb 'git') -Recurse -Filter dependencies.json)
            Check (@($copied | Where-Object { ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).$second -contains "after/$first" }).Count -gt 0) 'зависимости из Git не переданы в прогон'
            Check (@($only.Output | Where-Object { $_ -match 'действия после обновления выполнены' }).Count -eq 1) 'не сказано, что действия выполнены'

            # Повтор: всё выполнено - прогона нет.
            Reset-FakeState $sb
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps) } -Com $com
            Check-DeployCommon $same -LocksExpected $false
            Check ($same.Unexpected.Count -eq 0) ("при повторе вопросы: " + ($same.Unexpected -join ' | '))
            Check (@($same.Output | Where-Object { $_ -match 'загружать нечего' }).Count -eq 1) 'при выполненных действиях не сказано «загружать нечего»'
            Check (@(& $stubs).Count -eq 1) 'выполненные действия запускались снова'

            # Правка расширения и новое действие, которое падает: комплект с папкой actions, в ней все действия.
            # Модуль - байт в байт как его выгрузит подставная 1С (BOM): после загрузки temp на этом коммите.
            $moduleBytes = [byte[]](@([byte]0xEF, [byte]0xBB, [byte]0xBF) + @($utf8.GetBytes('Процедура Д3() КонецПроцедуры')))
            $mixed = New-GhCommit -Gh $gh -Parent $withActions -Changes @(
                [pscustomobject]@{ Path = 'actions/dependencies.json'; Bytes = $utf8.GetBytes((@{$first=@();$second=@("after/$first");$third=@()} | ConvertTo-Json)) },
                [pscustomobject]@{ Path = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'; Bytes = $moduleBytes },
                [pscustomobject]@{ Path = ('actions/{0}.bsl' -f $third); Bytes = (& $action 'Падает' 'ВызватьИсключение "УПАДИ";') }) -Message 'расширение и действие'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $mixed
            Reset-FakeState $sb
            $kit = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'Загрузить в erp_temp_test из main'; Yes = $true })
            Check-DeployCommon $kit -LocksExpected $false
            $found = @(& $stubs)
            Check ($found.Count -eq 2) ("прогонов {0}, ждали два" -f $found.Count)
            if ($found.Count -ge 2) {
                $stub = [System.IO.File]::ReadAllText($found[1].FullName, $utf8)
                Check ($stub -match '(?m)^Kit=.*kit-' -and $stub -match '(?m)^ActionsFrom=\s*$') ("с правкой расширения не комплект: " + $stub)
                Check ($stub -match 'dir=Доработки' -and $stub -match 'dir=actions' -and $stub -notmatch 'dir=Адаптация') ("в комплекте не то: " + $stub)
                Check ($stub -match ('actionfile=' + $first) -and $stub -match ('actionfile=' + $third) -and $stub -notmatch 'actionfile=README') ("в комплекте не все действия или лишнее: " + $stub)
                Check ($stub -match '(?m)^KitBranch=main\s*$') 'в прогон с комплектом не передана ветка'
            }
            $state = Read-GitStateFile $sb
            Check (-not (@($state.actionsDone) -contains $third)) 'упавшее действие записано выполненным'
            Check ($state.commit -eq $mixed) 'после зелёного прогона комплекта state.json не на main'
            Check (@($kit.Output | Where-Object { $_ -match ('не выполнены: ' + $third) }).Count -eq 1) 'не сказано, что упавшее действие не выполнено'

            # Следующая загрузка запускает упавшее снова - прогоном только действий.
            Reset-FakeState $sb
            $again = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps -Extra 'Процедура Д3() КонецПроцедуры') } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'Загрузить в erp_temp_test из main'; Yes = $true })
            Check-DeployCommon $again -LocksExpected $false
            $found = @(& $stubs)
            Check ($found.Count -eq 3) ("после упавшего действия прогонов {0}, ждали три" -f $found.Count)
            if ($found.Count -ge 3) {
                $stub = [System.IO.File]::ReadAllText($found[2].FullName, $utf8)
                Check ($stub -match '(?m)^Kit=\s*$' -and $stub -match ('actionfile=' + $third)) ("упавшее действие не запущено снова без комплекта: " + $stub)
            }
        }
    },
    @{
        Name = 'git-import-registered-version-history'
        Text = 'Версия в старом verdict и SHA в состоянии загрузки. Повторный импорт и экспорт без PR. Ручная версия и название сохраняются.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $proc = New-PrintProcessing '1' $printOld
            $proc.ref = '10000000-1111-2222-3333-000000000001'
            $com = New-ComState -TempProcessings @($proc)
            $git = @{Sandbox=$sb;Script='deploy.ps1';Fake=@{dumps=(New-GitDumps)};Com=$com}
            $boot = Invoke-Script @git -Arguments '-GitExport' -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $state = Read-GitStateFile $sb
            $base = $state.commit
            $files = Get-GhFiles $gh $base
            $path = 'processings/manifest.json'
            $bytes = Get-GhBlob $gh $files[$path]
            $oldRows = $utf8.GetString($bytes) | ConvertFrom-Json
            $row = @($oldRows)[0].PSObject.Copy()
            # При первой поставке соседняя карточка ещё без ссылки, у другой в истории две строки.
            $neighbour = [pscustomobject]@{folder='Архив';ref='20000000-1111-2222-3333-000000000002'}
            $history = @(@{folder='Новая';ref=''},$neighbour,$row,$neighbour)
            $source = New-GhCommit $gh $base @([pscustomobject]@{Path=$path;Bytes=$utf8.GetBytes((ConvertTo-Json -InputObject $history -Depth 6))}) 'Манифест при регистрации'
            $base = New-GhCommit $gh $source @([pscustomobject]@{Path=$path;Bytes=$bytes}) 'Актуальные карточки'
            Set-GhBranch $gh main $base
            $row.version = '2'
            $pending = New-GhCommit $gh $base @([pscustomobject]@{Path=$path;Bytes=$utf8.GetBytes((ConvertTo-Json -InputObject @($row) -Depth 6))}) 'Снимок версии на прежних байтах Git'
            $branch = 'temp/history-version'
            Set-GhBranch $gh $branch $pending -Create
            $pr = New-GhPull $gh $branch main 'Версия' ''
            $state.commit=$pending; $state.pendingCommit=$pending; $state.pendingBranch=$branch; $state.pendingNumber=$pr.Number
            $state.reviewCardBlob = (Get-GhFiles $gh $pending)[$path]
            $proc.version='2'; $proc.content=$printNew
            $hash = [Security.Cryptography.SHA256]::Create()
            try { $sha=([BitConverter]::ToString($hash.ComputeHash($utf8.GetBytes($printNew)))).Replace('-','').ToLowerInvariant() } finally { $hash.Dispose() }
            $print = (@($files.Keys | Where-Object { $_ -like 'processings/Печать/*' } | Sort-Object | ForEach-Object { '{0}={1}' -f $_,$files[$_] }) -join "`n")
            $state.loadedProcessings = [pscustomobject]@{'Печать'=@{commit=$source;ref=$proc.ref;sha256=$sha;sourcePrint=$print}}
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'),(ConvertTo-Json $state -Depth 7),$utf8Bom)
            $id = '20261001-010000'
            $dir = New-Item -ItemType Directory -Path (Join-Path $sb ('runs/' + $id)) -Force
            $item = @{folder='Печать';ref=$proc.ref;loaded=$true;loadedSha256=$sha;newVersion='2'}
            $verdict = @{runId=$id;baseKey='erp_temp_test';kitSource=('git owner/ext@' + $source);verdict='GREEN';kitDecision='rolledBack';kitProcessings=@($item)}
            $file = Join-Path $dir.FullName 'verdict.json'
            [IO.File]::WriteAllText($file,(ConvertTo-Json $verdict -Depth 5),$utf8Bom)
            $blocked = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            Check ($blocked.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -eq $pending) 'снимок подтверждён откатившимся прогоном'
            $verdict.kitDecision = ''
            # У искомой ссылки в другом коммите две строки. Даже при верной квитанции версия остаётся на проверке.
            $duplicate = [pscustomobject]@{ref=$proc.ref;folder='Вторая папка';version='1'}
            $ambiguousRows = @($oldRows) + @($duplicate)
            $ambiguous = New-GhCommit $gh $source @([pscustomobject]@{Path=$path;Bytes=$utf8.GetBytes((ConvertTo-Json -InputObject $ambiguousRows -Depth 6))}) 'Повторная ссылка'
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state.loadedProcessings.Печать.commit = $ambiguous
            $verdict.kitSource = 'git owner/ext@' + $ambiguous
            [IO.File]::WriteAllText($stateFile,(ConvertTo-Json $state -Depth 7),$utf8Bom)
            [IO.File]::WriteAllText($file,(ConvertTo-Json $verdict -Depth 5),$utf8Bom)
            $unproven = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            $unprovenState = Read-GitStateFile $sb
            Check ($unproven.ExitCode -eq 0 -and $unprovenState.pendingCommit -eq $pending -and -not $unprovenState.loadedProcessings.Печать.PSObject.Properties['version']) 'неоднозначная ссылка подтвердила версию или остановила импорт'

            $state.loadedProcessings.Печать.commit = $source
            $verdict.kitSource = 'git owner/ext@' + $source
            [IO.File]::WriteAllText($stateFile,(ConvertTo-Json $state -Depth 7),$utf8Bom)
            [IO.File]::WriteAllText($file,(ConvertTo-Json $verdict -Depth 5),$utf8Bom)
            $menuAnswers = @(
                @{Kind='one'; Header='Гейт расширений'; Item='^Загрузить из git'},
                @{Kind='one'; Header='Посмотрел'; Item='Вернуться в меню'},
                @{Kind='one'; Header='Гейт расширений'; Item='^Выход'})
            $pullsFile = Join-Path $gh.FakeDir 'pulls.txt'
            $pulls = [IO.File]::ReadAllText($pullsFile)
            foreach ($attempt in 1,2) {
                $menu = Invoke-Script -Sandbox $sb -Fake $git.Fake -Com $com -Answers $menuAnswers
                Check-DeployCommon $menu -LocksExpected $false
                Check ($menu.ExitCode -eq 0 -and $menu.Output -match 'загружать нечего' -and -not (Read-GitStateFile $sb).pendingCommit) ("пункт меню остановился на служебной версии, попытка " + $attempt)
            }
            Check ([IO.File]::ReadAllText($pullsFile) -ceq $pulls) 'повторный пункт меню опубликовал PR'
            foreach ($mode in @('-GitImport -GitUnattended','-GitExport','-GitImport -GitUnattended')) {
                $repeat = Invoke-Script @git -Arguments $mode
                Check ($repeat.ExitCode -eq 0 -and -not (Read-GitStateFile $sb).pendingCommit) ('версия из прошлого прогона вызывает конфликт при ' + $mode)
            }
            Check ((Read-GitStateFile $sb).loadedProcessings.Печать.version -ceq '2' -and (Get-GhPull $gh $pr.Number).State -eq 'open') 'не сохранено подтверждение или закрыт PR'
            $proc.version='3'; $proc.title='Ручное название'
            $manual = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            $saved = (Read-GitStateFile $sb).pendingCommit
            Check ($manual.ExitCode -eq 0 -and $saved -and $saved -ne $pending) 'ручная версия/название потерялись'
            if ($saved) {
                $rows = $utf8.GetString((Get-GhBlob $gh (Get-GhFiles $gh $saved)[$path])) | ConvertFrom-Json
                Check (($rows[0].PSObject.Properties.Name -join ',') -ceq ($row.PSObject.Properties.Name -join ',')) 'при замене поля изменился порядок остальных полей'
                Check ($rows[0].version -ceq '3' -and $rows[0].title -ceq $proc.title) 'сохранена неполная ручная правка'
            }
        }
    },
    @{
        Name = 'git-import-retired-processing'
        Text = 'Действие архивирует удалённую из Git обработку. Повтор загрузки и выгрузка пусты, ручные изменения сохраняются.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $card = New-PrintProcessing '1' $printOld
            $card.ref = 'aabbaabb-0000-0000-0000-000000000001'
            $card.use = 'Используется'
            $card.deleted = $false
            $other = New-PrintProcessing '2' 'Другой модуль'
            $other.objName = 'Сверка'
            $other.ref = 'ddccddcc-0000-0000-0000-000000000002'
            $com = New-ComState -TempProcessings @($card,$other)
            $git = @{ Sandbox=$sb; Script='deploy.ps1'; Fake=@{dumps=(New-GitDumps)} }
            $boot = Invoke-Script @git -Arguments '-GitExport' -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).commit
            Set-GhBranch $gh main $base
            $files = Get-GhFiles $gh $base
            $manifest = 'processings/manifest.json'
            $rows = $utf8.GetString((Get-GhBlob $gh $files[$manifest])) | ConvertFrom-Json
            $remaining = @($rows | Where-Object { $_.ref -ne $card.ref })
            $changes = @($files.Keys | Where-Object { $_ -like 'processings/Печать/*' } | ForEach-Object { [pscustomobject]@{Path=$_; Bytes=$null} })
            $changes += [pscustomobject]@{Path=$manifest; Bytes=$utf8.GetBytes((ConvertTo-Json -InputObject $remaining -Depth 5))}
            $changes += [pscustomobject]@{Path='actions/01-Архив.bsl'; Bytes=$utf8.GetBytes('// @Действие Архивировать карточку')}
            $head = New-GhCommit $gh $base $changes 'Снять обработку и архивировать её карточку'
            Set-GhBranch $gh main $head
            $archive = @'
$com = [IO.File]::ReadAllText($env:CI_FAKE_COM) | ConvertFrom-Json
$card = $com.bases.erp_temp_test.processings[0]
if ([IO.File]::ReadAllLines($GitCardWatchFile) -contains $card.ref) {
    [IO.File]::AppendAllText((Join-Path $dir 'actions.txt'), ('archived=01-Архив|' + $card.ref + '|' + $card.use + [Environment]::NewLine), (New-Object Text.UTF8Encoding($false)))
}
$card.deleted = $true
$card.use = 'Отключена'
[IO.File]::WriteAllText($env:CI_FAKE_COM, (ConvertTo-Json $com -Depth 10), (New-Object Text.UTF8Encoding($false)))
'@
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub.Replace('exit 0', ($archive + [Environment]::NewLine + 'exit 0')), $utf8Bom)
            $load = Invoke-Script @git -Arguments '-GitImport' -Answers @(@{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $load -LocksExpected $false
            Check ((Read-GitStateFile $sb).actionsDone -contains '01-Архив') 'импорт не выполнил действие'
            foreach ($mode in '-GitImport -GitUnattended','-GitExport','-GitImport -GitUnattended') {
                $same = Invoke-Script @git -Arguments $mode
                Check ($same.ExitCode -eq 0 -and ($same.Output -match '(загружать|выгружать) нечего') -and -not (Read-GitStateFile $sb).pendingCommit) ("архивная карточка повторно попала в PR при " + $mode)
            }
            Copy-Item -LiteralPath (Join-Path $ciRoot 'run.ps1') -Destination (Join-Path $sb 'run.ps1') -Force
            $menu = Invoke-Script -Sandbox $sb -Fake $git.Fake -Answers @(
                @{Kind='one'; Header='Гейт расширений'; Item='^Загрузить из git'},
                @{Kind='one'; Header='Посмотрел'; Item='Вернуться в меню'},
                @{Kind='one'; Header='Гейт расширений'; Item='^Выход'})
            Check-DeployCommon $menu -LocksExpected $false
            Check ($menu.ExitCode -eq 0 -and ($menu.Output -match 'загружать нечего') -and -not (Read-GitStateFile $sb).pendingCommit) 'пункт главного меню создал повторный снимок'
            # Старая установка могла уже записать в state.json открытый PR со всей выгрузкой архива.
            $work = Join-Path $sb 'git/ext/work'
            $archiveFolder = 'processings/Печать~aabbaabb/'
            $legacyFiles = @(foreach ($relative in 'Печать.xml','Печать/Ext/ObjectModule.bsl') {
                $path = $archiveFolder + $relative
                [pscustomobject]@{Path=$path; Bytes=[IO.File]::ReadAllBytes((Join-Path $work $path))}
            })
            $legacyFiles += [pscustomobject]@{Path=$manifest;Bytes=[IO.File]::ReadAllBytes((Join-Path $work $manifest))}
            $snapshotCommit = New-GhCommit $gh $head $legacyFiles 'Полный снимок прежнего гейта'
            Set-GhBranch $gh 'temp/open-archive' $snapshotCommit -Create
            $openPr = New-GhPull $gh 'temp/open-archive' main 'Снимок' ''
            $state = Read-GitStateFile $sb
            $state.commit = $snapshotCommit; $state.pendingCommit = $snapshotCommit; $state.pendingBranch = 'temp/open-archive'; $state.pendingNumber = $openPr.Number
            $stateFile = Join-Path $sb 'git/ext/state.json'
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 7), $utf8Bom)
            $open = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            Check ($open.ExitCode -eq 0 -and (Read-GitStateFile $sb).commit -eq $head -and -not (Read-GitStateFile $sb).pendingCommit) 'доказанный старый снимок заблокировал загрузку'
            Check ((Get-GhPull $gh $openPr.Number).State -eq 'open') 'гейт закрыл открытый PR'
            # Дополнительная ручная правка внутри той же ветки: даже при той же карточке ветка остаётся на проверке.
            $mixed = New-GhCommit $gh $snapshotCommit @([pscustomobject]@{Path='actions/manual.bsl'; Bytes=$utf8.GetBytes('// ручное действие')}) 'Ручное действие'
            Set-GhBranch $gh 'temp/open-archive' $mixed
            $state.commit=$mixed; $state.pendingCommit=$mixed
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 7), $utf8Bom)
            $blocked = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            Check ($blocked.ExitCode -eq 0 -and ($blocked.Output -match 'ещё не в main') -and (Read-GitStateFile $sb).pendingCommit -eq $mixed) 'смешанный открытый PR потерял защиту'
            # На старой установке в state.json мог остаться уже закрытый ложный PR с деревом архива.
            $legacy = New-GhCommit $gh $head @([pscustomobject]@{Path='processings/Печать~aabbaabb/Печать.xml';Bytes=$utf8.GetBytes('<archive/>')}) 'Снимок до обновления'
            Set-GhBranch $gh 'temp/legacy' $legacy -Create
            $oldPr = New-GhPull -Gh $gh -Head 'temp/legacy' -Base main -Title 'Снимок' -Body ''
            New-Item -ItemType File -Path (Join-Path $gh.FakeDir ('pulls/{0}.closed' -f $oldPr.Number)) | Out-Null
            $state = Read-GitStateFile $sb
            $state.commit = $legacy
            $state.pendingCommit = $legacy
            $state.pendingBranch = 'temp/legacy'
            $state.pendingNumber = $oldPr.Number
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $same = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            Check ($same.ExitCode -eq 0 -and (Read-GitStateFile $sb).commit -eq $head -and -not (Read-GitStateFile $sb).pendingCommit) 'старый закрытый PR снова стал основой снимка'
            # Подтверждение отключённой карточки через GitProcessingCardProofs работает и после переноса действия в actions/archive/.
            $proofState = Read-GitStateFile $sb
            $retiredFp = [string]$proofState.retiredCards.($card.ref)
            Check ([bool]$retiredFp) 'в state.json отсутствует отпечаток отключённой карточки'
            $actionBlob = (Get-GhFiles $gh $head)['actions/01-Архив.bsl']
            $archivedActionCommit = New-GhCommit $gh $head @(
                [pscustomobject]@{Path='actions/01-Архив.bsl'; Bytes=$null},
                [pscustomobject]@{Path='actions/archive/01-Архив.bsl'; Bytes=(Get-GhBlob $gh $actionBlob)}) 'Перенести выполненное действие в архив'
            Set-GhBranch $gh main $archivedActionCommit
            $proofState.commit = $archivedActionCommit
            $proofState.retiredCards = @{}
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $proofState -Depth 6), $utf8Bom)
            $proofRule = @{ Repo='owner/ext'; Ref=$card.ref; Fingerprint=$retiredFp; Action='01-Архив'; ActionBlob=$actionBlob }
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), (ConvertTo-Psd1 @{GitProcessingCardProofs=@($proofRule)}), $utf8Bom)
            foreach ($mode in '-GitImport -GitUnattended','-GitExport') {
                $archSame = Invoke-Script @git -Arguments $mode
                Check ($archSame.ExitCode -eq 0 -and ($archSame.Output -match '(загружать|выгружать) нечего') -and -not (Read-GitStateFile $sb).pendingCommit) ("архивное действие в actions/archive/ не подтвердило отключённую карточку при " + $mode)
            }
            # Контроль: при изменении содержимого файла в actions/archive/ proof перестаёт действовать.
            $tamperedArchive = New-GhCommit $gh $archivedActionCommit @(
                [pscustomobject]@{Path='actions/archive/01-Архив.bsl'; Bytes=$utf8.GetBytes('// другое содержимое')}) 'Изменить архивное действие'
            Set-GhBranch $gh main $tamperedArchive
            $tamperedImp = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            Check ($tamperedImp.ExitCode -eq 0 -and [bool](Read-GitStateFile $sb).pendingCommit) 'изменённое архивное действие всё равно скрыло отключённую карточку'
            $restoredArchiveCommit = New-GhCommit $gh $tamperedArchive @(
                [pscustomobject]@{Path='actions/archive/01-Архив.bsl'; Bytes=(Get-GhBlob $gh $actionBlob)}) 'Вернуть архивное действие'
            Set-GhBranch $gh main $restoredArchiveCommit
            $proofState = Read-GitStateFile $sb
            $proofState.commit = $restoredArchiveCommit; $proofState.pendingBranch = ''; $proofState.pendingCommit = ''; $proofState.pendingUrl = ''; $proofState.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $proofState -Depth 6), $utf8Bom)
            $card.deleted = $true
            $card.use = 'Отключена'
            $other.title = 'Ручная настройка'
            $manual = Invoke-Script @git -Arguments '-GitImport -GitUnattended' -Com $com
            $pending = (Read-GitStateFile $sb).pendingCommit
            Check ($manual.ExitCode -eq 0 -and $pending) 'ручное название карточки не сохранено'
            if ($pending) {
                $saved = Get-GhFiles $gh $pending
                $json = $utf8.GetString((Get-GhBlob $gh $saved[$manifest]))
                Check ($json.Contains('Ручная настройка') -and -not $json.Contains($card.ref) -and -not @($saved.Keys -like 'processings/Печать*').Count) 'мусор попал в PR с настоящей правкой'
            }
            $card.content = $printNew
            $changed = Invoke-Script @git -Arguments '-GitImport -GitUnattended' -Com $com
            $saved = Get-GhFiles $gh (Read-GitStateFile $sb).pendingCommit
            Check ($changed.ExitCode -eq 0 -and @($saved.Keys -like 'processings/Печать~aabbaabb/*').Count -gt 0) 'ручная замена файла архивной карточки потерялась'
        }
    },
    @{
        Name = 'git-processings-all'
        Text = 'обработки в git - все элементы справочника: два элемента с одним именем объекта - основной в <имя>/, помеченный на удаление в <имя>~<ссылка>/, элемент без файла - только в manifest.json (вид, публикация, безопасный режим, пометка, ссылка, хеш, назначение); повторная выгрузка - без конфигуратора; загрузка: правка в <имя>~<ссылка> не грузится, ручная правка карточки требует решения'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $procs = @(
                @{ objName = 'Печать'; title = 'Печать актов'; version = '2'; kind = 'Печатная форма'; content = $printOld; ref = 'bbbbbbbb-0000-0000-0000-000000000002'; targets = @('Документ.Акт', 'Документ.Акт') },
                @{ objName = 'Печать'; title = 'Печать актов (старая)'; version = '1'; kind = 'Печатная форма'; content = 'Процедура Старая() КонецПроцедуры'; deleted = $true; use = 'Отключена'; ref = 'aaaaaaaa-0000-0000-0000-000000000001' },
                @{ objName = 'Отчет'; title = 'Отчёт по складу'; version = '1'; kind = 'Дополнительный отчет'; content = 'Процедура О() КонецПроцедуры'; use = 'Отключена'; safeMode = $false; ref = 'cccccccc-0000-0000-0000-000000000003' },
                @{ objName = 'Пустая'; title = 'Без файла'; version = '1'; kind = 'Дополнительная обработка'; ref = 'dddddddd-0000-0000-0000-000000000004' })
            $com = New-ComState -TempProcessings $procs
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            # Владелец принял первый снимок.
            Set-GhBranch -Gh $gh -Branch 'main' -Sha (Read-GitStateFile $sb).pendingCommit
            Check ($boot.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($boot.Unexpected -join ' | '))
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            if (-not $head) { Check $false 'в тестовом репозитории отсутствует принятый снимок'; return }
            $files = Get-GhFiles -Gh $gh -Commit $head
            foreach ($path in @('processings/Печать/Печать.xml', 'processings/Печать/Печать/Ext/ObjectModule.bsl', 'processings/Печать~aaaaaaaa/Печать.xml', 'processings/Отчет/Отчет.xml', 'processings/manifest.json')) {
                Check ($files.ContainsKey($path)) ("в main нет {0}" -f $path)
            }
            Check (@($files.Keys | Where-Object { $_ -like 'processings/Пустая*' }).Count -eq 0) 'у элемента без файла появилась папка'
            if ($files.ContainsKey('processings/manifest.json')) {
                # ConvertFrom-Json в PowerShell 5.1 отдаёт массив JSON одним объектом: @() вокруг конвейера завернул бы его ещё раз.
                $parsed = [System.IO.File]::ReadAllText((Join-Path $sb ('fake-github\blobs\' + $files['processings/manifest.json'])), $utf8) | ConvertFrom-Json
                $manifest = @($parsed | ForEach-Object { $_ })
                $byRef = @{}
                foreach ($entry in $manifest) { $byRef[[string]$entry.ref] = $entry }
                Check ($manifest.Count -eq 4) ("в manifest.json элементов {0}, ждали 4" -f $manifest.Count)
                $main = $byRef['bbbbbbbb-0000-0000-0000-000000000002']
                Check ($null -ne $main -and $main.folder -eq 'Печать' -and -not $main.deleted -and $main.use -eq 'Используется' -and $main.kind -eq 'Печатная форма' -and $main.fileHash -match '^sha256:[0-9a-f]{64}$' -and (@($main.targets) -join ',') -eq 'Документ.Акт') 'manifest.json: основной элемент Печать описан не так'
                $old = $byRef['aaaaaaaa-0000-0000-0000-000000000001']
                Check ($null -ne $old -and $old.folder -eq 'Печать~aaaaaaaa' -and $old.deleted -and $old.use -eq 'Отключена') 'manifest.json: помеченный на удаление элемент описан не так'
                $report = $byRef['cccccccc-0000-0000-0000-000000000003']
                Check ($null -ne $report -and $report.folder -eq 'Отчет' -and $report.file -eq 'Отчет.erf' -and $report.safeMode -eq $false) 'manifest.json: отчёт описан не так'
                $empty = $byRef['dddddddd-0000-0000-0000-000000000004']
                Check ($null -ne $empty -and $null -eq $empty.folder -and $null -eq $empty.file) 'manifest.json: элемент без файла описан не так'
            }
            # Повторная выгрузка без правок: файлы те же - конфигуратор обработки не выгружает.
            Reset-FakeState $sb
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com
            Check-DeployCommon $same -LocksExpected $false
            Check (@($same.Output | Where-Object { $_ -match 'выгружать нечего' }).Count -eq 1) 'без правок не сказано «выгружать нечего»'
            $calls = Join-Path $sb 'fake\calls.log'
            $dumpCalls = 0
            if (Test-Path -LiteralPath $calls) { $dumpCalls = @([System.IO.File]::ReadAllLines($calls, $utf8) | Where-Object { $_ -match 'DumpExternalDataProcessorOrReportToFiles' }).Count }
            Check ($dumpCalls -eq 0) ("повторная выгрузка без правок звала конфигуратор для обработок {0} раз" -f $dumpCalls)
            # В main правят и основную Печать, и помеченную на удаление; в temp поменялось только наименование (manifest).
            $changed = New-GhCommit -Gh $gh -Parent $head -Changes @(
                [pscustomobject]@{ Path = 'processings/Печать/Печать/Ext/ObjectModule.bsl'; Bytes = $utf8.GetBytes('Процедура Печать2() КонецПроцедуры') },
                [pscustomobject]@{ Path = 'processings/Печать~aaaaaaaa/Печать/Ext/ObjectModule.bsl'; Bytes = $utf8.GetBytes('Процедура СтараяПравка() КонецПроцедуры') }) -Message 'pull request агента'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $changed
            $procs[0]['title'] = 'Печать актов, новое наименование'
            $com2 = New-ComState -TempProcessings $procs
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            Reset-FakeState $sb
            $imp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = (New-GitDumps) } -Com $com2 -Answers @(
                @{ Kind = 'one'; Header = 'правки после прошлой загрузки'; Item = 'Загрузить main всё равно' })
            Check-DeployCommon $imp -LocksExpected $false
            Check ($imp.Unexpected.Count -eq 0 -and $imp.UnusedAnswers -eq 0) ("при загрузке неожиданные или неиспользованные вопросы: " + ($imp.Unexpected -join ' | '))
            Check (@($imp.Output | Where-Object { $_ -match 'Печать~aaaaaaaa.*не основной элемент' }).Count -eq 1) 'не сказано, что правка не основного элемента не грузится'
            $stubs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Recurse -Filter 'stub.txt' -ErrorAction SilentlyContinue)
            Check ($stubs.Count -eq 1) 'загрузки не было'
            if ($stubs.Count -eq 1) {
                $text = [System.IO.File]::ReadAllText($stubs[0].FullName, $utf8)
                Check ($text -match '(?m)^dir=Печать\s*$' -and $text -notmatch 'dir=[^\r\n]*~' -and $text -notmatch 'dir=Отчет') ("в комплекте не только основная Печать: " + $text)
            }
        }
    },
    @{
        Name = 'git-prod-processings'
        Text = '«Снимок внешних обработок рабочей в git» (deploy.ps1 -GitProd): первый раз - ветка prod от main без расширений, обработки рабочей (только чтение: блокировок и сеансов не трогает), PROD.md, main не тронут; без изменений - «записывать нечего» без вопросов; обработку в рабочей поменяли - новый коммит в prod поверх прежнего'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $prodProcs = @(
                @{ objName = 'Печать'; title = 'Печать актов'; version = '2'; kind = 'Печатная форма'; content = $printNew; ref = 'eeeeeeee-0000-0000-0000-000000000005' },
                @{ objName = 'ТолькоВРабочей'; title = 'Обработка рабочей'; version = '1'; kind = 'Дополнительная обработка'; content = 'Процедура Р() КонецПроцедуры'; ref = 'ffffffff-0000-0000-0000-000000000006' })
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld)) -ProdProcessings $prodProcs
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            # Владелец принял первый снимок.
            Set-GhBranch -Gh $gh -Branch 'main' -Sha (Read-GitStateFile $sb).pendingCommit
            $main = (Get-GhHead -Gh $gh -Branch 'main').Sha
            if (-not $main) { Check $false 'в тестовом репозитории отсутствует принятый снимок'; return }
            Reset-FakeState $sb
            $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitProd' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'Записать снимок обработок erp_base'; Yes = $true })
            Check-DeployCommon $first -LocksExpected $false
            Check ($first.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($first.Unexpected -join ' | '))
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $main) 'снимок рабочей тронул main'
            $prod = (Get-GhHead -Gh $gh -Branch 'prod').Sha
            Check ([bool]$prod) 'нет ветки prod'
            if ($prod) {
                $files = Get-GhFiles -Gh $gh -Commit $prod
                foreach ($path in @('PROD.md', 'README.md', 'processings/manifest.json', 'processings/Печать/Печать/Ext/ObjectModule.bsl', 'processings/ТолькоВРабочей/ТолькоВРабочей.xml')) {
                    Check ($files.ContainsKey($path)) ("в prod нет {0}" -f $path)
                }
                Check (@($files.Keys | Where-Object { $_ -like 'extensions/*' }).Count -eq 0) 'в prod попали расширения из main'
                # Подставная 1С выгружает модуль с BOM и CRLF.
                $expected = [byte[]](@([byte]0xEF, [byte]0xBB, [byte]0xBF) + @($utf8.GetBytes($printNew.Replace("`n", "`r`n"))))
                Check ($files['processings/Печать/Печать/Ext/ObjectModule.bsl'] -eq (Get-GitBlobSha $expected)) 'в prod не та Печать, что в рабочей'
                Check ((Read-GhFakeCommit -Gh $gh -Sha $prod).Parents -contains $main) 'первый снимок prod не от main'
            }
            $comLog = Join-Path $sb 'fake\com.log'
            if (Test-Path -LiteralPath $comLog) {
                $changesInCluster = @([System.IO.File]::ReadAllLines($comLog, $utf8) | Where-Object { $_ -match 'UpdateInfoBase|TerminateSession' })
                Check ($changesInCluster.Count -eq 0) ("снимок рабочей менял кластер: " + ($changesInCluster -join ' | '))
            }
            Reset-FakeState $sb
            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitProd' -Fake @{ dumps = (New-GitDumps) } -Com $com
            Check-DeployCommon $same -LocksExpected $false
            Check (@($same.Output | Where-Object { $_ -match 'записывать нечего' }).Count -eq 1) 'без изменений в рабочей не сказано «записывать нечего»'
            Check ($same.Unexpected.Count -eq 0) ("без изменений были вопросы: " + ($same.Unexpected -join ' | '))
            $prodProcs[0]['content'] = 'Процедура НоваяВРабочей() КонецПроцедуры'
            $com2 = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld)) -ProdProcessings $prodProcs
            Reset-FakeState $sb
            $next = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitProd' -Fake @{ dumps = (New-GitDumps) } -Com $com2 -Answers @(
                @{ Kind = 'confirm'; Header = 'Записать снимок обработок erp_base'; Yes = $true })
            Check-DeployCommon $next -LocksExpected $false
            $prod2 = (Get-GhHead -Gh $gh -Branch 'prod').Sha
            Check ($prod2 -and $prod2 -ne $prod -and (Read-GhFakeCommit -Gh $gh -Sha $prod2).Parents -contains $prod) 'второй снимок не лёг коммитом поверх прежнего prod'
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $main) 'второй снимок рабочей тронул main'
        }
    },
    @{
        Name = 'git-typical'
        Text = 'типовая в git (TypicalRepo, портативный git; в тесте - git из PATH и bare-репозиторий вместо GitHub): в конце «Выгрузить temp в git» - вопрос, выгрузка основной конфигурации без -Extension, коммит с README.md без ConfigDumpInfo.xml, push; та же версия - «уже в», без вопросов; новая версия - вопрос «обновилась», выгрузка с -update, коммит поверх прежнего'
        Run = {
            param($Name)
            $gitCommand = Get-Command git -ErrorAction SilentlyContinue
            if ($null -eq $gitCommand) { Write-Host '       пропущен: нет git в PATH'; return }
            $gitExe = $gitCommand.Source
            $sb = New-GitSandbox $Name -Extra @{ TypicalRepo = 'owner/typical'; TypicalKeepDump = $true; TypicalMinFreeGB = 1 }
            $bare = Join-Path $sb 'typical-remote.git'
            $null = & $gitExe init --bare --quiet $bare 2>&1
            $env:CI_FAKE_GIT_EXE = $gitExe
            $env:CI_FAKE_GIT_REMOTE = $bare
            try {
                $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
                $com.bases.erp_temp_test['config'] = @{ name = 'ERP'; synonym = 'ERP завода'; version = '2.5.22.149' }
                $dumps = New-GitDumps
                $dumps['@config'] = @{ 'Catalogs/Items.xml' = '<Items/>'; 'CommonModules/Common/Ext/Module.bsl' = 'Процедура А() КонецПроцедуры' }
                $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers ($gitBootstrapAnswers + @(@{ Kind = 'confirm'; Header = 'Выгрузить и типовую'; Yes = $true }))
                Check-DeployCommon $first -LocksExpected $false
                Check ($first.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($first.Unexpected -join ' | '))
                # Итог каждой долгой операции - строкой под её «начато» и событием step для колонки шагов ci.exe.
                Check (@($first.Output | Where-Object { $_ -match '^\s+готово за \d+:\d\d$' }).Count -gt 0) 'у долгих операций нет строки итога «готово за ...»'
                $stepEvents = @($first.Output | Where-Object { $_.StartsWith('@@ui:') -and $_ -match '"kind"\s*:\s*"step"' })
                Check (@($stepEvents | Where-Object { $_ -match 'git add' -and $_ -match '"status"\s*:\s*"OK"' }).Count -eq 1) ('события step с итогом git add для колонки шагов: ' + @($stepEvents | Where-Object { $_ -match 'git add' }).Count)
                # Будущие шаги видны заранее: план операций (ops) - выгрузки расширений, потом весь путь типовой.
                $opsPlans = @($first.Output | Where-Object { $_.StartsWith('@@ui:') -and $_ -match '"kind"\s*:\s*"plan"' -and $_ -match '"ops"\s*:\s*true' })
                Check (@($opsPlans | Where-Object { $_ -match 'Типовая: git push' -and $_ -match 'Подготовить файлы к коммиту' -and $_ -match 'Упаковать объекты перед отправкой' -and $_ -match 'Выгрузить типовую' }).Count -eq 1) ('планов операций типовой для колонки шагов: ' + @($opsPlans | Where-Object { $_ -match 'git push' }).Count)
                Check (@($opsPlans | Where-Object { $_ -match 'Выгрузить .+ из erp_temp_test' -and $_ -notmatch 'git push' }).Count -eq 1) ('планов выгрузки расширений для колонки шагов: ' + @($opsPlans | Where-Object { $_ -notmatch 'git push' }).Count)
                $tree = @(& $gitExe --git-dir=$bare ls-tree -r --name-only main 2>&1 | ForEach-Object { [string]$_ })
                foreach ($path in @('README.md', 'Configuration.xml', 'Catalogs/Items.xml', 'CommonModules/Common/Ext/Module.bsl')) { Check ($tree -contains $path) ("в репозитории типовой нет {0}: {1}" -f $path, ($tree -join ' ')) }
                Check ($tree -notcontains 'ConfigDumpInfo.xml') 'ConfigDumpInfo.xml попал в репозиторий типовой'
                $firstSha = [string](& $gitExe --git-dir=$bare rev-parse main 2>&1)
                # Объекты - в одном pack: отдельных объектов (файл на объект) после выгрузки не остаётся.
                $objectStats = @(& $gitExe ("--git-dir=" + (Join-Path $sb 'git\typical\repo.git')) count-objects -v 2>&1 | ForEach-Object { [string]$_ })
                Check (($objectStats -contains 'count: 0') -and ($objectStats -contains 'packs: 1')) ("объекты типовой не в одном pack: " + ($objectStats -join '; '))
                # Get-Calls отдаёт массив запятой: сначала в переменную, потом в конвейер (иначе в Where-Object придёт весь массив разом).
                $firstDumps = Get-Calls $first @('/DumpConfigToFiles')
                $dumpCalls = @($firstDumps | Where-Object { -not $_.Line.Contains('-Extension') })
                Check ($dumpCalls.Count -eq 1 -and -not $dumpCalls[0].Line.Contains('-update')) ("выгрузка типовой: " + (@($dumpCalls | ForEach-Object { $_.Line }) -join ' | '))
                $stateFile = Join-Path $sb 'git\typical\typical.json'
                Check ((Test-Path -LiteralPath $stateFile) -and (([System.IO.File]::ReadAllText($stateFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json).version -eq '2.5.22.149')) 'typical.json без версии типовой'
                Reset-FakeState $sb
                $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com
                Check-DeployCommon $same -LocksExpected $false
                Check ($same.Unexpected.Count -eq 0) ("та же версия типовой - а вопросы: " + ($same.Unexpected -join ' | '))
                Check (@($same.Output | Where-Object { $_ -match 'типовая .*уже в owner/typical' }).Count -eq 1) 'та же версия типовой: не сказано «уже в»'
                $sameDumps = Get-Calls $same @('/DumpConfigToFiles')
                Check (@($sameDumps | Where-Object { -not $_.Line.Contains('-Extension') }).Count -eq 0) 'та же версия типовой: выгружалась заново'
                $com.bases.erp_temp_test['config']['version'] = '2.5.23.10'
                $dumps['@config']['CommonModules/Common/Ext/Module.bsl'] = 'Процедура Б() КонецПроцедуры'
                Reset-FakeState $sb
                $next = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers @(@{ Kind = 'confirm'; Header = 'обновилась: 2\.5\.22\.149 -> 2\.5\.23\.10'; Yes = $true })
                Check-DeployCommon $next -LocksExpected $false
                Check ($next.Unexpected.Count -eq 0) ("новая версия типовой - неожиданные вопросы: " + ($next.Unexpected -join ' | '))
                $nextSha = [string](& $gitExe --git-dir=$bare rev-parse main 2>&1)
                $parent = [string](& $gitExe --git-dir=$bare rev-parse 'main~1' 2>&1)
                Check ($nextSha -ne $firstSha -and $parent -eq $firstSha) ("новая версия типовой не легла коммитом поверх прежнего: {0} -> {1}, родитель {2}" -f $firstSha, $nextSha, $parent)
                $nextDumps = Get-Calls $next @('/DumpConfigToFiles', '-update')
                $updateCalls = @($nextDumps | Where-Object { -not $_.Line.Contains('-Extension') })
                Check ($updateCalls.Count -eq 1) 'новая версия типовой выгружалась не с -update'
                $com.bases.erp_temp_test['config']['version'] = '2.5.23.11'
                $dumps['@config']['Catalogs/Items.xml'] = '<Items>'
                Reset-FakeState $sb
                $broken = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitTypical' -Fake @{ dumps = $dumps } -Com $com -Answers @(@{ Kind = 'confirm'; Header = 'обновилась'; Yes = $true })
                Check ($broken.ExitCode -ne 0) 'повреждённый XML не остановил выгрузку'
                Check (($broken.Output -join "`n") -match 'XML выгрузки типовой .*Items.xml') 'в ошибке нет пути повреждённого XML'
                $after = [string](& $gitExe --git-dir=$bare rev-parse main 2>&1)
                Check ($after -eq $nextSha) 'выгрузка с повреждённым XML попала в репозиторий'
                $saved = [System.IO.File]::ReadAllText($stateFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($saved.version -eq '2.5.23.10') 'сохранена версия повреждённой выгрузки'
                Check (-not (Test-Path -LiteralPath (Join-Path $sb 'git\typical\dump\ConfigDumpInfo.xml'))) 'повреждённая выгрузка отмечена для инкрементального повтора'
            }
            finally {
                Remove-Item -Path 'env:CI_FAKE_GIT_EXE' -ErrorAction SilentlyContinue
                Remove-Item -Path 'env:CI_FAKE_GIT_REMOTE' -ErrorAction SilentlyContinue
            }
        }
    },
    @{
        Name = 'git-typical-resume'
        Text = 'типовая в git: отправка не прошла уже после коммита - повтор не коммитит заново (было бы «nothing to commit»), а отправляет готовый коммит'
        Run = {
            param($Name)
            $gitCommand = Get-Command git -ErrorAction SilentlyContinue
            if ($null -eq $gitCommand) { Write-Host '       пропущен: нет git в PATH'; return }
            $gitExe = $gitCommand.Source
            $sb = New-GitSandbox $Name -Extra @{ TypicalRepo = 'owner/typical'; TypicalKeepDump = $true; TypicalMinFreeGB = 1 }
            $bare = Join-Path $sb 'typical-remote.git'
            $null = & $gitExe init --bare --quiet $bare 2>&1
            # Ветку в хранилище не записать (чужой файл блокировки ссылки): отправка отклоняется - как обрыв после коммита.
            $refLock = Join-Path $bare 'refs\heads\main.lock'
            New-Item -ItemType Directory -Path (Split-Path -Parent $refLock) -Force | Out-Null
            [System.IO.File]::WriteAllText($refLock, '')
            $env:CI_FAKE_GIT_EXE = $gitExe
            $env:CI_FAKE_GIT_REMOTE = $bare
            try {
                $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
                $com.bases.erp_temp_test['config'] = @{ name = 'ERP'; synonym = 'ERP завода'; version = '2.5.22.149' }
                $dumps = New-GitDumps
                $dumps['@config'] = @{ 'Catalogs/Items.xml' = '<Items/>' }
                $typicalAnswer = @{ Kind = 'confirm'; Header = 'Выгрузить и типовую'; Yes = $true }
                $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers ($gitBootstrapAnswers + @($typicalAnswer))
                Check (@($first.Output | Where-Object { $_ -match '^Остановлено: git push' }).Count -eq 1) ("первая отправка должна была не пройти: " + (@($first.Output | Select-Object -Last 3) -join ' | '))
                Check ($first.ExitCode -eq 1) ("первый запуск: код возврата {0}, ждали 1" -f $first.ExitCode)
                Remove-Item -LiteralPath $refLock -Force
                Reset-FakeState $sb
                $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers @($typicalAnswer)
                Check-DeployCommon $r -LocksExpected $false
                Check (@($r.Output | Where-Object { $_ -match 'коммит уже сделан прошлым запуском' }).Count -eq 1) 'повтор не сказал, что коммит уже есть'
                $tree = @(& $gitExe --git-dir=$bare ls-tree -r --name-only main 2>&1 | ForEach-Object { [string]$_ })
                Check ($tree -contains 'Catalogs/Items.xml') ("после повтора типовой в хранилище нет: {0}" -f ($tree -join ', '))
                $commits = ([string](& $gitExe --git-dir=$bare rev-list --count main 2>&1)).Trim()
                Check ($commits -eq '1') ("коммитов в хранилище {0}, ждали 1" -f $commits)
                $stateFile = Join-Path $sb 'git\typical\typical.json'
                Check (Test-Path -LiteralPath $stateFile) 'после повтора нет typical.json'
            }
            finally {
                Remove-Item -Path 'env:CI_FAKE_GIT_EXE' -ErrorAction SilentlyContinue
                Remove-Item -Path 'env:CI_FAKE_GIT_REMOTE' -ErrorAction SilentlyContinue
            }
        }
    },
    @{
        Name = 'git-typical-noversion'
        Text = 'типовая в git: в typical.json коммит без версии (до 20.11.2026 версия читалась пустой - свойства COM 1С) - версия коммита из его Configuration.xml; та же, что в temp, - дописывается, без вопроса и без выгрузки; другая - вопрос и выгрузка'
        Run = {
            param($Name)
            $gitCommand = Get-Command git -ErrorAction SilentlyContinue
            if ($null -eq $gitCommand) { Write-Host '       пропущен: нет git в PATH'; return }
            $gitExe = $gitCommand.Source
            $sb = New-GitSandbox $Name -Extra @{ TypicalRepo = 'owner/typical'; TypicalMinFreeGB = 1 }
            $bare = Join-Path $sb 'typical-remote.git'
            $null = & $gitExe init --bare --quiet $bare 2>&1
            $env:CI_FAKE_GIT_EXE = $gitExe
            $env:CI_FAKE_GIT_REMOTE = $bare
            try {
                $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
                $com.bases.erp_temp_test['config'] = @{ name = 'ERP'; synonym = 'ERP завода'; version = '2.5.22.149' }
                $dumps = New-GitDumps
                $dumps['@config'] = @{ 'Configuration.xml' = '<MetaDataObject><Configuration><Properties><Name>ERP</Name><Version>2.5.22.149</Version></Properties></Configuration></MetaDataObject>'; 'Catalogs/Items.xml' = '<Items/>' }
                $first = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers ($gitBootstrapAnswers + @(@{ Kind = 'confirm'; Header = 'Выгрузить и типовую'; Yes = $true }))
                Check-DeployCommon $first -LocksExpected $false
                $sha = ([string](& $gitExe --git-dir=$bare rev-parse main 2>&1)).Trim()
                $stateFile = Join-Path $sb 'git\typical\typical.json'
                $blank = { [System.IO.File]::WriteAllText($stateFile, (ConvertTo-Json -InputObject ([ordered]@{ repo = 'owner/typical'; name = ''; version = ''; commit = $sha; time = '2026-11-20 02:10:00' })), $utf8) }
                # Та же версия в temp: дописать, не выгружать.
                & $blank
                Reset-FakeState $sb
                $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com
                Check-DeployCommon $same -LocksExpected $false
                Check ($same.Unexpected.Count -eq 0) ("коммит без версии, та же версия - а вопросы: " + ($same.Unexpected -join ' | '))
                Check (@($same.Output | Where-Object { $_ -match 'без версии, в нём та же версия - дописал' }).Count -eq 1) 'не сказано, что версия дописана'
                $sameDumps = Get-Calls $same @('/DumpConfigToFiles')
                Check (@($sameDumps | Where-Object { -not $_.Line.Contains('-Extension') }).Count -eq 0) 'коммит без версии, та же версия: типовая выгружалась заново'
                $state = [System.IO.File]::ReadAllText($stateFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($state.version -eq '2.5.22.149' -and $state.name -eq 'ERP' -and $state.commit -eq $sha) ("typical.json после дописывания: версия «{0}», имя «{1}», коммит «{2}»" -f $state.version, $state.name, $state.commit)
                # temp обновили после того запуска: версию не приписывать, а выгрузить.
                & $blank
                $com.bases.erp_temp_test['config']['version'] = '2.5.23.10'
                $dumps['@config']['Configuration.xml'] = '<MetaDataObject><Configuration><Properties><Name>ERP</Name><Version>2.5.23.10</Version></Properties></Configuration></MetaDataObject>'
                Reset-FakeState $sb
                $next = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers @(@{ Kind = 'confirm'; Header = 'Выгрузить и типовую'; Yes = $true })
                Check-DeployCommon $next -LocksExpected $false
                Check ($next.Unexpected.Count -eq 0) ("коммит без версии, другая версия - неожиданные вопросы: " + ($next.Unexpected -join ' | '))
                Check (@($next.Output | Where-Object { $_ -match 'без версии; версия в нём - 2\.5\.22\.149, .* - 2\.5\.23\.10: выгружаю как новую' }).Count -eq 1) 'не сказано, что версия в коммите другая'
                $nextDumps = Get-Calls $next @('/DumpConfigToFiles')
                Check (@($nextDumps | Where-Object { -not $_.Line.Contains('-Extension') }).Count -eq 1) 'коммит без версии, другая версия: типовая не выгружалась'
                $state = [System.IO.File]::ReadAllText($stateFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($state.version -eq '2.5.23.10' -and $state.commit -ne $sha) ("typical.json после выгрузки новой: версия «{0}», коммит «{1}»" -f $state.version, $state.commit)
            }
            finally {
                Remove-Item -Path 'env:CI_FAKE_GIT_EXE' -ErrorAction SilentlyContinue
                Remove-Item -Path 'env:CI_FAKE_GIT_REMOTE' -ErrorAction SilentlyContinue
            }
        }
    },
    @{
        Name = 'git-portable-download'
        Text = 'портативный git: нет tools\git - последний MinGit 64 бита (не busybox) из релизов git-for-windows, сверка sha256 с digest релиза, распаковка в tools\git; второй раз не скачивает; не та сумма - отказ, tools\git не появляется'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $http = Join-Path $sb 'http'
            New-Item -ItemType Directory -Path $http -Force | Out-Null
            $put = { param([string]$Url, $Content) $file = Join-Path $http ([regex]::Replace($Url, '[^A-Za-z0-9.\-]', '_')); if ($Content -is [byte[]]) { [System.IO.File]::WriteAllBytes($file, $Content) } else { [System.IO.File]::WriteAllText($file, [string]$Content, $utf8) } }
            $source = Join-Path $sb 'mingit-src'
            New-Item -ItemType Directory -Path (Join-Path $source 'cmd') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $source 'cmd\git.exe'), 'MZ fake git', $utf8)
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = Join-Path $sb 'mingit.zip'
            [System.IO.Compression.ZipFile]::CreateFromDirectory($source, $zip)
            $zipBytes = [System.IO.File]::ReadAllBytes($zip)
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $digest = -join @($sha.ComputeHash($zipBytes) | ForEach-Object { $_.ToString('x2') })
            $release = @{ tag_name = 'v2.47.1.windows.1'; assets = @(
                    @{ name = 'MinGit-2.47.1-busybox-64-bit.zip'; url = 'https://api.github.com/repos/git-for-windows/git/releases/assets/9'; digest = ('sha256:' + ('0' * 64)) },
                    @{ name = 'MinGit-2.47.1-64-bit.zip'; url = 'https://api.github.com/repos/git-for-windows/git/releases/assets/10'; digest = ('sha256:' + $digest) }) }
            & $put 'https://api.github.com/repos/git-for-windows/git/releases/latest' (ConvertTo-Json -InputObject $release -Depth 5)
            & $put 'https://api.github.com/repos/git-for-windows/git/releases/assets/10' 'REDIRECT https://objects.example.com/mingit.zip'
            & $put 'https://objects.example.com/mingit.zip' $zipBytes
            $env:CI_FAKE_HTTP = $http
            Remove-Item -Path 'env:CI_FAKE_GIT_EXE' -ErrorAction SilentlyContinue
            try {
                $tools = Join-Path $sb 'tools-git'
                $exe = Get-PortableGit -ToolsDir $tools
                Check ($exe -eq (Join-Path $tools 'git\cmd\git.exe') -and (Test-Path -LiteralPath $exe)) ("git не распакован в tools\git: {0}" -f $exe)
                $log = [System.IO.File]::ReadAllText((Join-Path $http 'requests.log'), $utf8)
                Check ($log -match 'assets/10' -and $log -notmatch 'assets/9') 'скачан не тот файл релиза (нужен MinGit 64 бита, не busybox)'
                $before = @([System.IO.File]::ReadAllLines((Join-Path $http 'requests.log'))).Count
                $again = Get-PortableGit -ToolsDir $tools
                Check ($again -eq $exe -and @([System.IO.File]::ReadAllLines((Join-Path $http 'requests.log'))).Count -eq $before) 'второй раз git скачивался снова'
                $release.assets[1].digest = 'sha256:' + ('1' * 64)
                & $put 'https://api.github.com/repos/git-for-windows/git/releases/latest' (ConvertTo-Json -InputObject $release -Depth 5)
                $badTools = Join-Path $sb 'tools-bad'
                $failed = $false
                try { $null = Get-PortableGit -ToolsDir $badTools } catch { $failed = $_.Exception.Message -match 'контрольная сумма' }
                Check $failed 'не та контрольная сумма - а git поставлен'
                Check (-not (Test-Path -LiteralPath (Join-Path $badTools 'git'))) 'не та контрольная сумма - а tools\git появился'
            }
            finally { Remove-Item -Path 'env:CI_FAKE_HTTP' -ErrorAction SilentlyContinue }
        }
    },
    @{
        Name = 'git-import-review'
        Text = 'Ручной импорт при расхождении открывает PR и возвращается. Ночной импорт ждёт открытый PR. После ручного слияния загружается только изменившееся в main.'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            # Владелец принял первый снимок.
            Set-GhBranch -Gh $gh -Branch 'main' -Sha (Read-GitStateFile $sb).pendingCommit
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            if (-not $head) { Check $false 'в тестовом репозитории отсутствует принятый снимок'; return }
            $adaptPath = 'extensions/Адаптация/CommonModules/АГБ_Общий/Ext/Module.bsl'
            $extraPath = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'
            $merged = New-GhCommit -Gh $gh -Parent $head -Changes @([pscustomobject]@{ Path = $extraPath; Bytes = $utf8.GetBytes('Процедура Д2() КонецПроцедуры') }) -Message 'pull request агента'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $merged
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            Reset-FakeState $sb
            $dumps = New-GitDumps -Adapt 'Процедура ПравкаВTemp() КонецПроцедуры'
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = $dumps } -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'правки после прошлой загрузки'; Item = '^Выгрузить правки' },
                @{ Kind = 'one'; Header = 'сохранены в PR'; Item = 'Завершить без загрузки' })
            Check-DeployCommon $r -LocksExpected $false
            $state = Read-GitStateFile $sb
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $merged) 'ручной импорт с правками двинул main'
            Check ($state.pendingNumber -eq 2 -and $state.pendingCommit -eq $state.commit) 'нет ожидающего проверки PR'
            Check ((Get-GhHead -Gh $gh -Branch $state.pendingBranch).Sha -eq $state.commit) 'ветка снимка указывает на другой коммит'
            $files = Get-GhFiles -Gh $gh -Commit $state.commit
            $dumpPath = Join-Path (Join-Path $sb 'git\ext\work') $adaptPath
            $dumpBytes = [System.IO.File]::ReadAllBytes($dumpPath)
            $expectedText = $dumps['Адаптация']['CommonModules/АГБ_Общий/Ext/Module.bsl']
            Check ([System.IO.File]::ReadAllText($dumpPath, $utf8) -ceq $expectedText) 'выгружен другой текст модуля temp'
            Check ($files[$adaptPath] -eq (Get-GitBlobSha $dumpBytes)) 'байты модуля в PR отличаются от выгрузки temp'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'runs'))) 'гейт начал загрузку до слияния'
            Reset-FakeState $sb
            $wait = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            Check-DeployCommon $wait -LocksExpected $false
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'runs'))) 'ночной импорт не дождался слияния'
            Check ((Read-GitStateFile $sb).pendingCommit -eq $state.commit) 'ночной импорт потерял ожидающий PR'

            # Владелец слил две правки после CI. Родители коммита соответствуют двум веткам.
            $acceptedFiles = Get-GhFiles -Gh $gh -Commit $merged
            $acceptedFiles[$adaptPath] = $files[$adaptPath]
            $accepted = New-GhFakeCommit -Gh $gh -Parent ($merged + ' ' + $state.commit) -Files $acceptedFiles -Message 'Принят проверенный PR'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $accepted
            Reset-FakeState $sb
            $load = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{ dumps = $dumps } -Com $com -Answers @(
                @{ Kind = 'confirm'; Header = 'Загрузить в erp_temp_test из main'; Yes = $true })
            Check-DeployCommon $load -LocksExpected $false
            $stub = @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Recurse -Filter 'stub.txt' -ErrorAction SilentlyContinue)
            Check ($stub.Count -eq 1) 'после слияния ожидалась одна загрузка'
            if ($stub.Count -eq 1) {
                $text = [System.IO.File]::ReadAllText($stub[0].FullName, $utf8)
                Check ($text -match 'dir=Доработки' -and $text -notmatch 'dir=Адаптация') ('неверный состав комплекта: ' + $text)
            }
            $loaded = Read-GitStateFile $sb
            Check ($loaded.commit -eq $accepted -and -not $loaded.pendingCommit) 'после загрузки state.json не на принятом коммите'
        }
    },
    @{
        Name = 'git-nightly'
        Text = 'ночной прогон с ExtensionsRepo: сначала «Загрузить из git» без человека - main ушёл вперёд, правок temp нет - прогон гейта с ним без вопросов (-OnNotGreen Keep), он и есть ночной (второго «как есть» нет), итог в nightly\last.json; следующей ночью temp правили - ветка и pull request «выгружено ночью», main не тронут и не грузится, прогон «как есть»'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ NightlyDeniedFrom = 0; NightlyDeniedTo = 0 }
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            # Владелец принял первый снимок.
            Set-GhBranch -Gh $gh -Branch 'main' -Sha (Read-GitStateFile $sb).pendingCommit
            $head = (Get-GhHead -Gh $gh -Branch 'main').Sha
            if (-not $head) { Check $false 'в тестовом репозитории отсутствует принятый снимок'; return }
            $merged = New-GhCommit -Gh $gh -Parent $head -Changes @([pscustomobject]@{ Path = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'; Bytes = $utf8.GetBytes('Процедура Д2() КонецПроцедуры') }) -Message 'pull request агента'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $merged
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            Reset-FakeState $sb
            $r = Invoke-Script -Sandbox $sb -Script 'nightly.ps1' -Fake @{ dumps = (New-GitDumps) } -Com $com
            Check (-not $r.TimedOut) 'ночной прогон не уложился'
            Check ($r.Unexpected.Count -eq 0) ("ночью были вопросы: " + ($r.Unexpected -join ' | '))
            $runs = @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Directory -ErrorAction SilentlyContinue)
            Check ($runs.Count -eq 1) ("прогонов {0}, ждали один (из git, без второго «как есть»)" -f $runs.Count)
            if ($runs.Count -ge 1) {
                $stub = [System.IO.File]::ReadAllText((Join-Path $runs[0].FullName 'stub.txt'), $utf8)
                Check ($stub -match 'dir=Доработки' -and $stub -match ('KitSource=git owner/ext@' + $merged.Substring(0, 7))) ("ночью гейт загружал не то: " + $stub)
                Check ($stub -match 'OnNotGreen=Keep' -and $stub -match 'OnSessions=Continue') ("ночной прогон из git не без вопросов: " + $stub)
                Check ($stub -match 'FullCheckConfig=True') ("ночной прогон из git не передал -FullCheckConfig: " + $stub)
            }
            $lastFile = Join-Path $sb 'nightly\last.json'
            Check (Test-Path -LiteralPath $lastFile) 'нет nightly\last.json'
            if ((Test-Path -LiteralPath $lastFile) -and $runs.Count -ge 1) {
                $last = [System.IO.File]::ReadAllText($lastFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ($last.mode -like '*Git*' -and $last.commit -eq $merged) 'ночной результат не называет режим Git и фактический коммит'
                Check (($r.Output -join ' ') -match $merged.Substring(0, 7)) 'короткий итог ночной загрузки без коммита'
                Check ($last.runId -eq $runs[0].Name -and $last.verdict -eq 'GREEN') ("ночной итог: прогон {0}, вердикт {1}" -f $last.runId, $last.verdict)
            }
            Check ((Read-GitStateFile $sb).commit -eq $merged) 'после ночного прогона state.json не на main'
            # Следующая ночь: temp правили руками - правки веткой и pull request, main не трогается и не грузится, прогон «как есть».
            Start-Sleep -Seconds 1
            Reset-FakeState $sb
            $n2 = Invoke-Script -Sandbox $sb -Script 'nightly.ps1' -Fake @{ dumps = (New-GitDumps -Adapt 'Процедура НочнаяПравка() КонецПроцедуры' -Extra 'Процедура Д2() КонецПроцедуры') } -Com $com
            Check (-not $n2.TimedOut) 'вторая ночь не уложилась'
            Check ($n2.Unexpected.Count -eq 0) ("второй ночью были вопросы: " + ($n2.Unexpected -join ' | '))
            Check ((Get-GhHead -Gh $gh -Branch 'main').Sha -eq $merged) 'ночью main тронут'
            $pullsFile = Join-Path $sb 'fake-github\pulls.txt'
            Check ((Test-Path -LiteralPath $pullsFile) -and ([System.IO.File]::ReadAllText($pullsFile, $utf8) -match 'выгружено ночью')) 'ночные правки temp не ушли pull request'
            $runs2 = @(Get-ChildItem -LiteralPath (Join-Path $sb 'runs') -Directory | Sort-Object Name)
            Check ($runs2.Count -eq 2) ("прогонов после второй ночи {0}, ждали два" -f $runs2.Count)
            if ($runs2.Count -eq 2) {
                $stub2 = [System.IO.File]::ReadAllText((Join-Path $runs2[1].FullName 'stub.txt'), $utf8)
                $lastAsIs = Get-Content -LiteralPath $lastFile -Raw -Encoding UTF8 | ConvertFrom-Json
                Check ($lastAsIs.mode -eq 'Текущее состояние базы' -and -not $lastAsIs.commit) 'прежний коммит показан для прогона текущего состояния'
                Check ($stub2 -match '(?m)^Kit=\s*$' -and $stub2 -notmatch 'dir=') ("второй ночью грузился комплект, ждали «как есть»: " + $stub2)
                Check ($stub2 -match 'FullCheckConfig=True') ("второй ночной прогон «как есть» не передал -FullCheckConfig: " + $stub2)
            }
            $importFile = Join-Path $sb 'git\ext\last-import.json'
            if (Test-Path -LiteralPath $importFile) {
                $import = [System.IO.File]::ReadAllText($importFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                Check ((-not $import.ran) -and [string]$import.note -match 'pull request') ("last-import.json второй ночи: " + [string]$import.note)
            }
            else { Check $false 'нет git\ext\last-import.json' }
            $nightState = Read-GitStateFile $sb
            Check ($nightState.commit -ne $merged -and $nightState.commit -eq $nightState.pendingCommit -and $nightState.pendingNumber) 'после ночной выгрузки state.json не на ветке с правками temp (pending)'
        }
    },
    @{
        Name = 'git-skip-empty-temp-pr'
        Text = 'устаревшая запись loadedExtensions при state.commit == head.Sha не создаёт пустой pull request Правки temp ни в GitImport, ни в GitExport; New-GitVerifiedCommit отклоняет пустой коммит с нулевой разницей от родителя'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps) } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $base
            $adaptNew = 'Процедура Новая() КонецПроцедуры'
            $adaptBytes = $utf8Bom.GetPreamble() + $utf8.GetBytes($adaptNew)
            $adaptPath = 'extensions/Адаптация/CommonModules/АГБ_Общий/Ext/Module.bsl'
            $v1 = New-GhCommit -Gh $gh -Parent $base -Changes @([pscustomobject]@{ Path = $adaptPath; Bytes = $adaptBytes }) -Message 'Обновление Адаптации'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $v1

            $statePath = Join-Path $sb 'git\ext\state.json'
            $st = Read-GitStateFile $sb
            $st.commit = $v1
            $st.pendingBranch = ''
            $st.pendingNumber = 0
            $st.pendingUrl = ''
            $st.pendingCommit = ''
            $st.loadedExtensions = [pscustomobject]@{ 'Адаптация' = [pscustomobject]@{ commit = $base; hash = ''; dumpSha256 = '' } }
            [System.IO.File]::WriteAllText($statePath, ($st | ConvertTo-Json -Depth 6), $utf8)

            $pullsFile = Join-Path $sb 'fake-github\pulls.txt'
            $pullsBefore = if (Test-Path -LiteralPath $pullsFile) { [System.IO.File]::ReadAllText($pullsFile, $utf8) } else { '' }
            Reset-FakeState $sb
            [System.IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $imp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = (New-GitDumps -Adapt $adaptNew) } -Com $com
            Check-DeployCommon $imp -LocksExpected $false
            Check ($imp.ExitCode -eq 0) ("GitImport код {0}, ждали 0" -f $imp.ExitCode)
            $pullsAfterImp = if (Test-Path -LiteralPath $pullsFile) { [System.IO.File]::ReadAllText($pullsFile, $utf8) } else { '' }
            Check ($pullsAfterImp -eq $pullsBefore) ("GitImport не должен создавать пустой PR при устаревшем loadedExtensions: " + $pullsAfterImp)

            Reset-FakeState $sb
            $exp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = (New-GitDumps -Adapt $adaptNew) } -Com $com
            Check-DeployCommon $exp -LocksExpected $false
            Check ($exp.ExitCode -eq 0) ("GitExport код {0}, ждали 0" -f $exp.ExitCode)
            $pullsAfterExp = if (Test-Path -LiteralPath $pullsFile) { [System.IO.File]::ReadAllText($pullsFile, $utf8) } else { '' }
            Check ($pullsAfterExp -eq $pullsBefore) ("GitExport не должен создавать пустой PR при устаревшем loadedExtensions: " + $pullsAfterExp)

            $deployAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'deploy.ps1'), [ref]$null, [ref]$null)
            foreach ($fnName in @('Get-GitShort', 'New-GitVerifiedCommit')) {
                $fnAst = $deployAst.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $fnName }, $false) | Select-Object -First 1
                Check ($null -ne $fnAst) ("не найдена функция $fnName")
                . ([scriptblock]::Create($fnAst.Extent.Text))
            }
            function Write-RunLog { param([string]$m) }
            $tmpFile = Join-Path $sb 'same.bsl'
            [System.IO.File]::WriteAllBytes($tmpFile, $adaptBytes)
            $noDiffErr = ''
            try { $null = New-GitVerifiedCommit -Setup ([pscustomobject]@{ Gh = $gh }) -Parent $v1 -Changes @([pscustomobject]@{ Kind = 'set'; Path = $adaptPath; File = $tmpFile; Sha = (Get-GitBlobSha ([System.IO.File]::ReadAllBytes($tmpFile))) }) -Message 'empty' }
            catch { $noDiffErr = $_.Exception.Message }
            Check ($noDiffErr -match 'пустой коммит не создаю') ("New-GitVerifiedCommit должен отклонять коммит без отличий, получили: " + $noDiffErr)
        }
    },
    @{
        Name = 'git-drift-card-same-source-and-form-defaults'
        Text = 'Совпадающие с Git исходники не создают PR по fileHash, version из СведенияОВнешнейОбработке (включая локальную переменную Версия) и новой основной карточке существующей в main обработки; Form.xml игнорирует WeakSeparation и пустой RowFilter xsi:nil="true", но ручные правки и новая отсутствующая в main обработка попадают в PR с полями карточек'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $mod1 = "Функция СведенияОВнешнейОбработке() Экспорт`n`tПараметрыРегистрации = Новый Структура;`n`tПараметрыРегистрации.Версия = `"07.12.2026`";`n`tВозврат ПараметрыРегистрации;`nКонецФункции`n"
            $mod2 = "Функция СведенияОВнешнейОбработке() Экспорт`n`tВерсия = `"1.10`";`n`tР = Новый Структура;`n`tР.Вставить(`"Версия`", Версия);`n`tВозврат Р;`nКонецФункции`n"
            $mod3 = "Функция СведенияОВнешнейОбработке() Экспорт`n`tПараметрыРегистрации = Новый Структура;`n`tПараметрыРегистрации.Версия = `"20261205.2`";`n`tВозврат ПараметрыРегистрации;`nКонецФункции`n"
            $p1 = New-PrintProcessing '07.12.2026' $mod1
            $p2 = @{ objName = 'Остатки'; title = 'Выгрузка остатков'; version = '1.10'; kind = 'Дополнительная обработка'; content = $mod2 }
            $com = New-ComState -TempProcessings @($p1, $p2)
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit
            $baseFiles = Get-GhFiles $gh $base
            $manifestPath = 'processings/manifest.json'
            $rows = @($utf8.GetString((Get-GhBlob $gh $baseFiles[$manifestPath])) | ConvertFrom-Json | ForEach-Object { $_ })
            foreach ($r in $rows) {
                if ($r.folder -eq 'Печать') {
                    $r.version = '02.12.2026'
                    $r.fileHash = 'sha256:' + ('1' * 64)
                }
                elseif ($r.folder -eq 'Остатки') {
                    $r.version = '1.9'
                    $r.fileHash = 'sha256:' + ('2' * 64)
                }
            }
            $formDescPath = 'processings/Печать/Печать/Forms/Форма.xml'
            $formXmlPath = 'processings/Печать/Печать/Forms/Форма/Ext/Form.xml'
            $formDesc = "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`r`n<MetaDataObject xmlns=`"http://v8.1c.ru/8.3/MDClasses`"><Form><Properties><Name>Форма</Name></Properties></Form></MetaDataObject>`r`n"
            $formGit = '<?xml version="1.0" encoding="UTF-8"?><Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><ChildItems><UsualGroup name="ГруппаПараметры" id="5"><Group>Vertical</Group><Representation>WeakSeparation</Representation></UsualGroup><Table name="ТаблицаРезультатов" id="35"><DataPath>Таблица</DataPath></Table></ChildItems></Form>'
            $formDump = '<?xml version="1.0" encoding="UTF-8"?><Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><ChildItems><UsualGroup name="ГруппаПараметры" id="5"><Group>Vertical</Group></UsualGroup><Table name="ТаблицаРезультатов" id="35"><DataPath>Таблица</DataPath><RowFilter xsi:nil="true"/></Table></ChildItems></Form>'
            $p3Xml = '<?xml version="1.0" encoding="UTF-8"?><MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><ExternalDataProcessor><Properties><Name>НоваяВГит</Name></Properties></ExternalDataProcessor></MetaDataObject>'
            $head = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{ Path = $manifestPath; Bytes = $utf8.GetBytes((ConvertTo-Json -InputObject @($rows) -Depth 6)) },
                [pscustomobject]@{ Path = $formDescPath; Bytes = $utf8.GetBytes($formDesc) },
                [pscustomobject]@{ Path = $formXmlPath; Bytes = $utf8.GetBytes($formGit) },
                [pscustomobject]@{ Path = 'processings/НоваяВГит/НоваяВГит.xml'; Bytes = $utf8.GetBytes($p3Xml) },
                [pscustomobject]@{ Path = 'processings/НоваяВГит/НоваяВГит/Ext/ObjectModule.bsl'; Bytes = $utf8.GetBytes($mod3) }
            ) -Message 'Устаревший манифест, форма с умолчаниями и новая обработка без строки в манифесте'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head

            $p3 = @{ objName = 'НоваяВГит'; title = 'Новая в Git'; version = '20261205.2'; kind = 'Дополнительная обработка'; content = $mod3; use = 'Используется'; deleted = $false }
            $com.bases.erp_temp_test.processings = @($p1, $p2, $p3)
            $work = Join-Path $sb 'git\ext\work'
            $cacheFile = Join-Path $work 'processings.cache.json'
            $cacheObj = [IO.File]::ReadAllText($cacheFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            $sha256 = [Security.Cryptography.SHA256]::Create()
            try {
                $h3 = [BitConverter]::ToString($sha256.ComputeHash($utf8.GetBytes($mod3)))
            } finally { $sha256.Dispose() }
            $v8Ver = ($cacheObj.PSObject.Properties | Select-Object -First 1).Value.Split('|')[1]
            $cacheObj | Add-Member -NotePropertyName 'НоваяВГит' -NotePropertyValue ($h3 + '|' + $v8Ver) -Force
            [IO.File]::WriteAllText($cacheFile, (ConvertTo-Json $cacheObj), $utf8Bom)
            $workFormDesc = Join-Path $work $formDescPath
            $workFormXml = Join-Path $work $formXmlPath
            $workP3Xml = Join-Path $work 'processings\НоваяВГит\НоваяВГит.xml'
            $workP3Mod = Join-Path $work 'processings\НоваяВГит\НоваяВГит\Ext\ObjectModule.bsl'
            foreach ($p in @($workFormDesc, $workFormXml, $workP3Xml, $workP3Mod)) {
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($p))
            }
            [IO.File]::WriteAllText($workFormDesc, $formDesc, $utf8Bom)
            [IO.File]::WriteAllText($workFormXml, $formDump, $utf8Bom)
            [IO.File]::WriteAllText($workP3Xml, $p3Xml, $utf8Bom)
            [IO.File]::WriteAllText($workP3Mod, $mod3.Replace("`n", "`r`n"), $utf8)

            $stateFile = Join-Path $sb 'git\ext\state.json'
            $state = Read-GitStateFile $sb
            $state.commit = $head; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            $state.loadedProcessings = @{}
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)

            $pullsFile = Join-Path $sb 'fake-github\pulls.txt'
            $pullsBefore = [IO.File]::ReadAllText($pullsFile, $utf8)
            Reset-FakeState $sb
            $impSame = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            Check-DeployCommon $impSame -LocksExpected $false
            Check ($impSame.ExitCode -eq 0 -and ($impSame.Output -match 'загружать нечего')) 'совпадающие исходники, умолчания Form.xml или новая карточка вызвали ложный дрифт в GitImport'
            Check ([IO.File]::ReadAllText($pullsFile, $utf8) -ceq $pullsBefore) 'GitImport создал мусорный PR при совпадающих исходниках'

            Reset-FakeState $sb
            $expSame = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com
            Check-DeployCommon $expSame -LocksExpected $false
            Check ($expSame.ExitCode -eq 0 -and ($expSame.Output -match 'выгружать нечего')) 'совпадающие исходники, умолчания Form.xml или новая карточка вызвали ложный дрифт в GitExport'
            Check ([IO.File]::ReadAllText($pullsFile, $utf8) -ceq $pullsBefore) 'GitExport создал мусорный PR при совпадающих исходниках'

            # Контроль 1: ручная правка version и title карточки обязана попасть в PR с выводом полей карточки.
            $p1.version = '9.99'
            $p1.title = 'Ручное название'
            Reset-FakeState $sb
            $manualCard = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            Check ($manualCard.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit) 'ручная правка version/title не создала PR'
            Check ((($manualCard.Output -join "`n") -match 'карточки:.*Печать:')) 'в выводе GitImport не показаны изменённые поля карточки'
            $p1.version = '07.12.2026'
            $p1.title = 'Печать актов'
            $state = Read-GitStateFile $sb; $state.commit = $head; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)

            # Контроль 2: значимое изменение Representation в Form.xml не должно игнорироваться.
            [IO.File]::WriteAllText($workFormXml, $formGit.Replace('WeakSeparation', 'StrongSeparation'), $utf8Bom)
            Reset-FakeState $sb
            $realRep = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            Check ($realRep.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realRep.Output -match 'Form\.xml')) 'замена WeakSeparation на StrongSeparation в Form.xml была пропущена'
            $state = Read-GitStateFile $sb; $state.commit = $head; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)

            # Контроль 3: непустой RowFilter в Form.xml не должен игнорироваться.
            [IO.File]::WriteAllText($workFormXml, $formDump.Replace('<RowFilter xsi:nil="true"/>', '<RowFilter><v8:item/></RowFilter>'), $utf8Bom)
            Reset-FakeState $sb
            $realRf = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            Check ($realRf.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realRf.Output -match 'Form\.xml')) 'непустой RowFilter в Form.xml был пропущен'
            [IO.File]::WriteAllText($workFormXml, $formDump, $utf8Bom)
            $state = Read-GitStateFile $sb; $state.commit = $head; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)

            # Контроль 4: действительно новая обработка в базе, отсутствующая в main, обязана попасть в PR.
            $p4 = @{ objName = 'СовсемНовая'; title = 'Совсем новая'; version = '1.0'; kind = 'Дополнительная обработка'; content = '// new'; use = 'Используется'; deleted = $false }
            $com.bases.erp_temp_test.processings = @($p1, $p2, $p3, $p4)
            Reset-FakeState $sb
            $newProc = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            $newProcSha = (Read-GitStateFile $sb).pendingCommit
            Check ($newProc.ExitCode -eq 0 -and $newProcSha) 'реально новая обработка не попала в PR'
            if ($newProcSha) {
                $prFiles = Get-GhFiles $gh $newProcSha
                Check ($prFiles.ContainsKey('processings/СовсемНовая/СовсемНовая.xml')) 'в PR отсутствует файл реально новой обработки'
            }

            # Контроль 5: AST-нагрузка Select-GitCardChanges без инициализации верхнего уровня ($vendorProcessings, ui.ps1).
            $astDelta = & {
                Set-StrictMode -Version 2.0
                . (Join-Path $sb 'common.ps1')
                $dAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'deploy.ps1'), [ref]$null, [ref]$null)
                $fnWhitelist = @('Read-GitCardRows','Get-GitCardFingerprint','Format-GitCardRows','Get-GitCardProof','Get-GitCardComparison','Get-GitCardValue','Select-GitCardChanges','Get-GitFolderPrint','Get-Setting')
                foreach ($node in $dAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $fnWhitelist -contains $n.Name }, $false)) {
                    . ([scriptblock]::Create($node.Extent.Text))
                }
                $cfg = @{ ExtensionsRepo = 'owner/ext' }
                $astFiles = Get-GhFiles $gh $head
                $localManifest = Join-Path $sb 'ast-manifest.json'
                [IO.File]::WriteAllBytes($localManifest, (Get-GhBlob $gh $astFiles[$manifestPath]))
                $astSnap = @{
                    Files = @{
                        $manifestPath = $localManifest
                        'processings/Печать/Печать.xml' = $localManifest
                        'processings/НоваяВГит/НоваяВГит.xml' = $localManifest
                    }
                }
                $astCards = Get-GitCardComparison @{ Repo = 'owner/ext'; Gh = $gh; Branch = 'main' } @{ retiredCards = @{}; actionsDone = @(); loadedProcessings = @{} } $astSnap $astFiles $astFiles
                $cleanDelta = Select-GitCardChanges $astCards @() $astSnap
                $astRows = Read-GitCardRows ([IO.File]::ReadAllBytes($localManifest))
                $firstKey = @($astRows.Keys | Where-Object { $astRows[$_].folder -eq 'Печать' } | Select-Object -First 1)[0]
                $astRows[$firstKey].version = '77.7'
                $newRow = $astRows[$firstKey].PSObject.Copy()
                $newRow.ref = '11111111-1111-1111-1111-111111111111'
                $newRow.folder = 'НоваяВГит'
                $newRow.objectName = 'НоваяВГит'
                $newRow.version = '2.0'
                $newRow.deleted = $false
                $newRow.use = 'Используется'
                $newRow.targets = @()
                $astRows[$newRow.ref] = $newRow
                [IO.File]::WriteAllText($localManifest, (Format-GitCardRows $astRows), $utf8)
                $astMutCards = Get-GitCardComparison @{ Repo = 'owner/ext'; Gh = $gh; Branch = 'main' } @{ retiredCards = @{}; actionsDone = @(); loadedProcessings = @{} } $astSnap $astFiles $astFiles
                $mutDelta = Select-GitCardChanges $astMutCards @() $astSnap
                [pscustomobject]@{ Clean = $cleanDelta; Mutated = $mutDelta }
            }
            $astNotesJoined = if ($null -ne $astDelta -and @($astDelta.Mutated).Count -eq 1) { (@($astDelta.Mutated[0].CardNotes) -join '; ') } else { '' }
            Check ($null -ne $astDelta -and @($astDelta.Clean).Count -eq 0 -and @($astDelta.Mutated).Count -eq 1 -and ($astNotesJoined -match 'Печать:.*version') -and ($astNotesJoined -match 'НоваяВГит: новая карточка')) 'автономный вызов Select-GitCardChanges по AST без Get-GitPublishedProcessingVersions/$vendorProcessings упал или дал неверный результат'
        }
    },
    @{
        Name = 'git-drift-retired-action-from-live-register'
        Text = 'При пустом локальном state.json (actionsDone и retiredCards пусты) архивная карточка из GitProcessingCardProofs подтверждается по живому регистру ActionsRegister (включая действия в actions/archive/) и не создаёт PR; подмена файла архивного действия по-прежнему ловится'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ ActionsRegister = 'ВыполненныеДействия' }
            $gh = Get-FakeGh $sb
            $card = New-PrintProcessing '1' $printOld
            $card.ref = 'aabbaabb-0000-0000-0000-000000000001'
            $card.use = 'Используется'
            $card.deleted = $false
            $other = New-PrintProcessing '2' 'Другой модуль'
            $other.objName = 'Сверка'
            $other.ref = 'ddccddcc-0000-0000-0000-000000000002'
            $com = New-ComState -TempProcessings @($card, $other)
            $git = @{ Sandbox = $sb; Script = 'deploy.ps1'; Fake = @{ dumps = (New-GitDumps) } }
            $boot = Invoke-Script @git -Arguments '-GitExport' -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).commit
            Set-GhBranch $gh main $base
            $files = Get-GhFiles $gh $base
            $manifest = 'processings/manifest.json'
            $rows = $utf8.GetString((Get-GhBlob $gh $files[$manifest])) | ConvertFrom-Json
            $remaining = @($rows | Where-Object { $_.ref -ne $card.ref })
            $changes = @($files.Keys | Where-Object { $_ -like 'processings/Печать/*' } | ForEach-Object { [pscustomobject]@{ Path = $_; Bytes = $null } })
            $changes += [pscustomobject]@{ Path = $manifest; Bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $remaining -Depth 5)) }
            $changes += [pscustomobject]@{ Path = 'actions/01-Архив.bsl'; Bytes = $utf8.GetBytes('// @Действие Архивировать карточку') }
            $head = New-GhCommit $gh $base $changes 'Снять обработку и архивировать её карточку'
            Set-GhBranch $gh main $head
            $archive = @'
$com = [IO.File]::ReadAllText($env:CI_FAKE_COM) | ConvertFrom-Json
$card = $com.bases.erp_temp_test.processings[0]
if ([IO.File]::ReadAllLines($GitCardWatchFile) -contains $card.ref) {
    [IO.File]::AppendAllText((Join-Path $dir 'actions.txt'), ('archived=01-Архив|' + $card.ref + '|' + $card.use + [Environment]::NewLine), (New-Object Text.UTF8Encoding($false)))
}
$card.deleted = $true
$card.use = 'Отключена'
[IO.File]::WriteAllText($env:CI_FAKE_COM, (ConvertTo-Json $com -Depth 10), (New-Object Text.UTF8Encoding($false)))
'@
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub.Replace('exit 0', ($archive + [Environment]::NewLine + 'exit 0')), $utf8Bom)
            $load = Invoke-Script @git -Arguments '-GitImport' -Answers @(@{ Kind = 'confirm'; Header = 'Загрузить в erp_temp_test из main'; Yes = $true })
            Check-DeployCommon $load -LocksExpected $false
            $stateFile = Join-Path $sb 'git\ext\state.json'
            $retiredFp = [string](Read-GitStateFile $sb).retiredCards.($card.ref)
            Check ([bool]$retiredFp) 'не зафиксирован отпечаток архивной карточки'

            $actionBlob = (Get-GhFiles $gh $head)['actions/01-Архив.bsl']
            $archivedActionCommit = New-GhCommit $gh $head @(
                [pscustomobject]@{ Path = 'actions/01-Архив.bsl'; Bytes = $null },
                [pscustomobject]@{ Path = 'actions/archive/01-Архив.bsl'; Bytes = (Get-GhBlob $gh $actionBlob) }
            ) 'Перенести действие в архив'
            Set-GhBranch $gh main $archivedActionCommit

            $proofRule = @{ Repo = 'owner/ext'; Ref = $card.ref; Fingerprint = $retiredFp; Action = '01-Архив'; ActionBlob = $actionBlob }
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), (ConvertTo-Psd1 @{ GitProcessingCardProofs = @($proofRule) }), $utf8Bom)

            # Полностью очищаем локальный state.json от actionsDone и retiredCards; выполненное действие берётся из живого регистра COM.
            $cleanState = Read-GitStateFile $sb
            $cleanState.commit = $archivedActionCommit
            $cleanState.actionsDone = @()
            $cleanState.retiredCards = @{}
            $cleanState.pendingBranch = ''; $cleanState.pendingCommit = ''; $cleanState.pendingUrl = ''; $cleanState.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $cleanState -Depth 6), $utf8Bom)

            $comNow = [IO.File]::ReadAllText((Join-Path $sb 'fake\com.json'), $utf8) | ConvertFrom-Json
            $comNow.bases.erp_temp_test | Add-Member -NotePropertyName doneActions -NotePropertyValue @('01-Архив') -Force
            [IO.File]::WriteAllText((Join-Path $sb 'fake\com.json'), (ConvertTo-Json $comNow -Depth 10), (New-Object Text.UTF8Encoding($false)))

            foreach ($mode in @('-GitImport -GitUnattended', '-GitExport')) {
                Reset-FakeState $sb
                $res = Invoke-Script @git -Arguments $mode
                Check ($res.ExitCode -eq 0 -and ($res.Output -match '(загружать|выгружать) нечего') -and -not (Read-GitStateFile $sb).pendingCommit) ("архивная карточка при живом регистре и пустом state.json вызвала ложный PR при " + $mode)
            }

            # Контроль: при изменении файла действия в actions/archive/ подтверждение снимается.
            $tampered = New-GhCommit $gh $archivedActionCommit @(
                [pscustomobject]@{ Path = 'actions/archive/01-Архив.bsl'; Bytes = $utf8.GetBytes('// подменено') }
            ) 'Подмена архивного действия'
            Set-GhBranch $gh main $tampered
            $stNow = Read-GitStateFile $sb
            $stNow.commit = $tampered; $stNow.actionsDone = @(); $stNow.retiredCards = @{}
            $stNow.pendingBranch = ''; $stNow.pendingCommit = ''; $stNow.pendingUrl = ''; $stNow.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $stNow -Depth 6), $utf8Bom)
            Reset-FakeState $sb
            $tamperedRes = Invoke-Script @git -Arguments '-GitImport -GitUnattended'
            Check ($tamperedRes.ExitCode -eq 0 -and [bool](Read-GitStateFile $sb).pendingCommit) 'подмена файла в actions/archive/ должна отменять подтверждение архивной карточки'
        }
    },
    @{
        Name = 'git-state-sync-multi-machine'
        Text = 'Общая синхронизация state.json через git-state/<база>.json в RunFilesBranch передаёт квитанции между машинами, не делает лишних коммитов при неизменном состоянии и уважает SyncGitState=$false'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name -Extra @{ GitDir = 'git-a'; RunFilesRepo = 'owner/ext'; RunFilesBranch = 'gate-runs' }
            $gh = Get-FakeGh $sb
            $seedMain = (Get-GhHead -Gh $gh -Branch 'main').Sha
            Set-GhBranch -Gh $gh -Branch 'gate-runs' -Sha $seedMain -Create
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps } -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $stateAFile = Join-Path $sb 'git-a\ext\state.json'
            $stateA = [IO.File]::ReadAllText($stateAFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $stateA.pendingCommit

            $sha256Sync = [Security.Cryptography.SHA256]::Create()
            $syncHash8 = (-join ($sha256Sync.ComputeHash($utf8.GetBytes('erp_temp_test')) | ForEach-Object { $_.ToString('x2') })).Substring(0, 8)
            $sha256Sync.Dispose()
            $syncPath = ('git-state/erp_temp_test-' + $syncHash8 + '.json')
            $gateRunsHead1 = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
            Check ([bool](Get-GhFileAtRevision $gh $gateRunsHead1 $syncPath)) ("Save-GitState не записал {0} в gate-runs" -f $syncPath)

            # Разные кириллические BaseKey после санитайзинга не слипаются в один файл синхронизации.
            $syncPaths = & {
                $syncTokens = $null; $syncErrors = $null
                $commonAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'common.ps1'), [ref]$syncTokens, [ref]$syncErrors)
                $fnSetting = $commonAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-Setting' }, $false)
                Invoke-Expression $fnSetting.Extent.Text
                $deployAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'deploy.ps1'), [ref]$syncTokens, [ref]$syncErrors)
                foreach ($fnName in @('Get-GitTextSha256', 'Get-GitStateSyncTarget')) {
                    $fnNode = $deployAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $false)
                    Invoke-Expression $fnNode.Extent.Text
                }
                $cfg = @{ SyncGitState = $true; RunFilesRepo = 'owner/ext'; RunFilesBranch = 'gate-runs' }
                @(
                    (Get-GitStateSyncTarget ([pscustomobject]@{ Repo = 'owner/ext'; BaseKey = 'тест_temp' })).Path,
                    (Get-GitStateSyncTarget ([pscustomobject]@{ Repo = 'owner/ext'; BaseKey = 'база_temp' })).Path
                )
            }
            Check ($syncPaths[0] -cne $syncPaths[1] -and $syncPaths[0] -match '^git-state/.+-[0-9a-f]{8}\.json$' -and $syncPaths[1] -match '^git-state/.+-[0-9a-f]{8}\.json$') 'разные кириллические BaseKey дали одинаковый путь git-state'

            # Машина A загружает обновление из main (расширение + новая версия обработки без строки версии в коде).
            $mainHead = (Get-GhHead -Gh $gh -Branch 'main').Sha
            $mainFiles = Get-GhFiles $gh $mainHead
            $mRows = @($utf8.GetString((Get-GhBlob $gh $mainFiles['processings/manifest.json'])) | ConvertFrom-Json | ForEach-Object { $_ })
            $mRows[0].version = '2'
            $workModA = Join-Path $sb 'git-a\ext\work\processings\Печать\Печать\Ext\ObjectModule.bsl'
            $modBytesV2 = [IO.File]::ReadAllBytes($workModA)
            $hasBomV2 = ($modBytesV2.Length -ge 3 -and $modBytesV2[0] -eq 0xEF -and $modBytesV2[1] -eq 0xBB -and $modBytesV2[2] -eq 0xBF)
            $modTextV2 = $printNew.Replace("`n", "`r`n")
            $modBytesV2Full = if ($hasBomV2) { $utf8Bom.GetPreamble() + $utf8.GetBytes($modTextV2) } else { $utf8.GetBytes($modTextV2) }
            $v2 = New-GhCommit $gh $mainHead @(
                [pscustomobject]@{ Path = 'extensions/Доработки/CommonModules/Д/Ext/Module.bsl'; Bytes = ($utf8Bom.GetPreamble() + $utf8.GetBytes('Процедура Д2() КонецПроцедуры')) },
                [pscustomobject]@{ Path = 'processings/Печать/Печать/Ext/ObjectModule.bsl'; Bytes = $modBytesV2Full },
                [pscustomobject]@{ Path = 'processings/manifest.json'; Bytes = $utf8.GetBytes((ConvertTo-Json -InputObject @($mRows) -Depth 6)) }
            ) 'Обновление с машины A'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $v2
            $syncRunStub = $gitRunStub.Replace('exit 0', @'
$comNow = [IO.File]::ReadAllText($env:CI_FAKE_COM) | ConvertFrom-Json
$p = $comNow.bases.erp_temp_test.processings[0]
$p.version = '2'
$p.content = "__PRINT_NEW__"
[IO.File]::WriteAllText($env:CI_FAKE_COM, (ConvertTo-Json $comNow -Depth 10), (New-Object Text.UTF8Encoding($false)))
$shaAlg = [Security.Cryptography.SHA256]::Create()
$shaHex = -join ($shaAlg.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$p.content)) | ForEach-Object { $_.ToString('x2') })
$verdict.kitProcessings = @(@{ name = 'Печать'; folder = 'Печать'; ref = [string]$p.ref; loaded = $true; loadedSha256 = $shaHex; newVersion = '2' })
[System.IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 5), (New-Object System.Text.UTF8Encoding($true)))
exit 0
'@).Replace('"__PRINT_NEW__"', ("'{0}'" -f $printNew.Replace("'", "''")))
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $syncRunStub, $utf8Bom)
            Reset-FakeState $sb
            $impA = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{ dumps = $dumps } -Com $com
            Check-DeployCommon $impA -LocksExpected $false
            Check ($impA.ExitCode -eq 0) ("Импорт на машине A завершился с кодом {0}" -f $impA.ExitCode)
            $stateA = [IO.File]::ReadAllText($stateAFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($stateA.commit -eq $v2) 'машина A не обновила state.json на v2'
            Check ([bool]$stateA.loadedProcessings.PSObject.Properties['Печать']) 'машина A не записала loadedProcessings[Печать] в state.json'

            # Машина B с совершенно пустым локальным каталогом git-b проверяет базу — должна подтянуть состояние из gate-runs и не создать PR.
            $cfgB = Import-PowerShellDataFile -LiteralPath (Join-Path $sb 'config.psd1')
            $cfgB['GitDir'] = 'git-b'
            $cfgBPath = Join-Path $sb 'config-b.psd1'
            [IO.File]::WriteAllText($cfgBPath, (ConvertTo-Psd1 $cfgB), $utf8Bom)
            $pullsFile = Join-Path $sb 'fake-github\pulls.txt'
            $pullsBefore = [IO.File]::ReadAllText($pullsFile, $utf8)
            $gateRunsBeforeB = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
            $dumps2 = New-GitDumps -Extra 'Процедура Д2() КонецПроцедуры'

            Reset-FakeState $sb
            $impB = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-Config "{0}" -GitImport -GitUnattended' -f $cfgBPath) -Fake @{ dumps = $dumps2 }
            Check-DeployCommon $impB -LocksExpected $false
            Check ($impB.ExitCode -eq 0 -and ($impB.Output -match 'загружать нечего')) 'машина B не подтянула состояние из gate-runs'
            Check ([IO.File]::ReadAllText($pullsFile, $utf8) -ceq $pullsBefore) 'машина B создала лишний PR'
            $stateBFile = Join-Path $sb 'git-b\ext\state.json'
            Check (Test-Path -LiteralPath $stateBFile) 'у машины B не сохранился локальный state.json'
            $stateB = [IO.File]::ReadAllText($stateBFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($stateB.commit -eq $v2 -and $stateB.pendingNumber -eq 0 -and [bool]$stateB.loadedProcessings.PSObject.Properties['Печать']) 'state.json машины B не синхронизирован с машиной A'
            $gateRunsAfterB = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
            Check ($gateRunsAfterB -eq $gateRunsBeforeB) 'повторное сохранение неизменного логического состояния создало лишний коммит в gate-runs'

            Reset-FakeState $sb
            $expB = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-Config "{0}" -GitExport' -f $cfgBPath) -Fake @{ dumps = $dumps2 }
            Check-DeployCommon $expB -LocksExpected $false
            Check ($expB.ExitCode -eq 0 -and ($expB.Output -match 'выгружать нечего')) 'GitExport на машине B создал лишний PR'

            # Контроль: при SyncGitState = $false машина C не ходит в gate-runs (квитанция loadedProcessings не подтягивается).
            $cfgC = $cfgB.Clone()
            $cfgC['GitDir'] = 'git-c'
            $cfgC['SyncGitState'] = $false
            $cfgCPath = Join-Path $sb 'config-c.psd1'
            [IO.File]::WriteAllText($cfgCPath, (ConvertTo-Psd1 $cfgC), $utf8Bom)
            Reset-FakeState $sb
            $impC = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-Config "{0}" -GitImport -GitUnattended' -f $cfgCPath) -Fake @{ dumps = $dumps2 }
            Check-DeployCommon $impC -LocksExpected $false
            Check ($impC.ExitCode -eq 0 -and ($impC.Output -match 'загружать нечего')) 'при SyncGitState=$false локальный режим сломался'
            $stateC = [IO.File]::ReadAllText((Join-Path $sb 'git-c\ext\state.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check ($stateC.pendingNumber -eq 0 -and -not $stateC.loadedProcessings.PSObject.Properties['Печать']) 'при SyncGitState=$false всё равно подтянулось удалённое состояние из gate-runs'

            # Ручная правка Печать на машине A снимает квитанцию в stateA и в gate-runs; слияние не воскрешает её.
            Check ([bool]$stateA.loadedProcessings.PSObject.Properties['Печать']) 'перед проверкой удаления нет квитанции Печать'
            $comAfter3 = [IO.File]::ReadAllText((Join-Path $sb 'fake\com.json'), $utf8) | ConvertFrom-Json
            $comAfter3.bases.erp_temp_test.processings[0].version = '3'
            $comAfter3.bases.erp_temp_test.processings[0].content = ($printNew + "`n`nПроцедура ПравкаМашиныA()`nКонецПроцедуры")
            [IO.File]::WriteAllText((Join-Path $sb 'fake\com.json'), (ConvertTo-Json $comAfter3 -Depth 10), $utf8)
            Reset-FakeState $sb
            $expA3 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{ dumps = $dumps2 } -Answers @(@{ Kind = 'confirm'; Header = 'Выгрузить правки'; Yes = $true })
            Check-DeployCommon $expA3 -LocksExpected $false
            Check ($expA3.ExitCode -eq 0) ("Экспорт ручной правки на машине A завершился с кодом {0}" -f $expA3.ExitCode)
            $stateA2 = [IO.File]::ReadAllText($stateAFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check (-not $stateA2.loadedProcessings.PSObject.Properties['Печать']) 'Merge-GitState воскресил удалённую квитанцию Печать в state.json машины A'
            Check ([bool]$stateA2.loadedCleared.PSObject.Properties['proc:Печать']) 'в state.json машины A не сохранена отметка удаления proc:Печать'
            $grHeadAfterClear = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
            $grBlobAfterClear = Get-GhFileAtRevision $gh $grHeadAfterClear $syncPath
            $grStateAfterClear = $utf8.GetString((Get-GhBlob $gh $grBlobAfterClear)) | ConvertFrom-Json
            Check (-not $grStateAfterClear.loadedProcessings.PSObject.Properties['Печать'] -and [bool]$grStateAfterClear.loadedCleared.PSObject.Properties['proc:Печать']) 'gate-runs сохранил старую квитанцию Печать вместо удаления'

            # Машина B со старым локальным state.json при чтении из gate-runs тоже очищает удалённую квитанцию Печать.
            Reset-FakeState $sb
            $expB2 = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-Config "{0}" -GitImport -GitUnattended' -f $cfgBPath) -Fake @{ dumps = $dumps2 }
            Check-DeployCommon $expB2 -LocksExpected $false
            $stateB2 = [IO.File]::ReadAllText($stateBFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
            Check (-not $stateB2.loadedProcessings.PSObject.Properties['Печать']) 'машина B не удалила устаревшую локальную квитанцию Печать после слияния с gate-runs'
        }
    },
    @{
        Name = 'git-state-cardjson-ps51-wrap'
        Text = 'ConvertTo-GitStateMap и ConvertTo-OperationFieldMap не превращают строки ConvertTo-Json в @{Length=...} в PowerShell 5.1; ConvertFrom-GitStateJson, Merge-GitState и Select-GitCardChanges безопасно очищают и чинят битые cardJson/gitCardJson'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $res = & {
                Set-StrictMode -Version 2.0
                . (Join-Path $sb 'common.ps1')
                $dAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'deploy.ps1'), [ref]$null, [ref]$null)
                $oAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'operations.ps1'), [ref]$null, [ref]$null)
                $dFns = @('Get-Setting','Get-GitUtcTime','Get-GitStateTimestamp','ConvertTo-GitCanonicalObject','ConvertTo-GitStateMap','Merge-GitLoadedReceiptMap','Merge-GitState','ConvertFrom-GitStateJson','Get-GitCardValue','Select-GitCardChanges','Get-GitFolderPrint','Format-GitCardRows','Get-GitBlobSha')
                foreach ($node in $dAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $dFns -contains $n.Name }, $false)) {
                    . ([scriptblock]::Create($node.Extent.Text))
                }
                foreach ($node in $oAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-OperationFieldMap' }, $false)) {
                    . ([scriptblock]::Create($node.Extent.Text))
                }
                $cfg = @{ ExtensionsRepo = 'owner/ext' }

                # 1. ConvertTo-Json в PS 5.1 оборачивает строку в PSObject (-is [pscustomobject] = $true).
                $rowObj = [pscustomobject]@{
                    folder = 'Печать'
                    objectName = 'Печать'
                    title = 'Печать'
                    kind = 'Дополнительная обработка'
                    use = 'Используется'
                    safeMode = $false
                    deleted = $false
                    ref = '11111111-1111-1111-1111-111111111111'
                    file = 'Печать.epf'
                    fileHash = ('sha256:' + ('a' * 64))
                    version = '2.0'
                    targets = @()
                }
                $gitRowObj = $rowObj.PSObject.Copy()
                $gitRowObj.version = '1.0'
                $gitRowObj.fileHash = ('sha256:' + ('b' * 64))

                $rawCardJson = ConvertTo-Json -InputObject $rowObj -Compress -Depth 5
                $rawGitCardJson = ConvertTo-Json -InputObject $gitRowObj -Compress -Depth 5
                $mapped = ConvertTo-GitStateMap ([ordered]@{
                    loadedProcessings = [ordered]@{
                        'Печать' = [ordered]@{
                            commit = 'c1'
                            ref = $rowObj.ref
                            sha256 = ('a' * 64)
                            version = '2.0'
                            gitVersion = '1.0'
                            cardJson = $rawCardJson
                            gitCardJson = $rawGitCardJson
                            updatedUtc = '2026-12-08T00:00:00.0000000Z'
                        }
                    }
                })
                $recMapped = $mapped['loadedProcessings']['Печать']
                $mappedOk = ($recMapped['cardJson'] -is [string]) -and ($recMapped['cardJson'] -ceq $rawCardJson) -and
                            ($recMapped['gitCardJson'] -is [string]) -and ($recMapped['gitCardJson'] -ceq $rawGitCardJson)

                # 2. Битые квитанции {"Length":"475"} в локальном и/или удалённом JSON очищаются, а исправная сторона делает backfill.
                $badJsonObj = [ordered]@{
                    repo = 'owner/ext'
                    baseKey = 'erp_temp_test'
                    commit = 'c1'
                    updatedUtc = '2026-12-08T00:00:00.0000000Z'
                    loadedProcessings = [ordered]@{
                        'Печать' = [ordered]@{
                            commit = 'c1'
                            ref = $rowObj.ref
                            sha256 = ('a' * 64)
                            version = '2.0'
                            gitVersion = '1.0'
                            cardJson = [ordered]@{ Length = '475' }
                            gitCardJson = [ordered]@{ Length = '561' }
                            updatedUtc = '2026-12-08T00:00:00.0000000Z'
                        }
                    }
                }
                $badState = ConvertFrom-GitStateJson -Text (ConvertTo-Json -InputObject $badJsonObj -Depth 8) -ExpectedRepo 'owner/ext' -ExpectedBaseKey 'erp_temp_test'
                $badCleaned = ($badState['loadedProcessings']['Печать']['cardJson'] -ceq '') -and ($badState['loadedProcessings']['Печать']['gitCardJson'] -ceq '')

                $goodState = ConvertFrom-GitStateJson -Text (ConvertTo-Json -InputObject ([ordered]@{
                    repo = 'owner/ext'
                    baseKey = 'erp_temp_test'
                    commit = 'c1'
                    updatedUtc = '2026-12-07T23:00:00.0000000Z'
                    loadedProcessings = $mapped['loadedProcessings']
                }) -Depth 8) -ExpectedRepo 'owner/ext' -ExpectedBaseKey 'erp_temp_test'
                $stateForMerge = ConvertFrom-GitStateJson -Text (ConvertTo-Json -InputObject $badJsonObj -Depth 8) -ExpectedRepo 'owner/ext' -ExpectedBaseKey 'erp_temp_test'
                $null = Merge-GitState -Local $stateForMerge -Remote $goodState
                $backfilledRec = $stateForMerge['loadedProcessings']['Печать']
                $mergeBackfillOk = ($backfilledRec['cardJson'] -is [string]) -and ($backfilledRec['cardJson'] -ceq $rawCardJson) -and
                                   ($backfilledRec['gitCardJson'] -is [string]) -and ($backfilledRec['gitCardJson'] -ceq $rawGitCardJson)

                # 3. Вызов Select-GitCardChanges с очищенными/битыми и валидными квитанциями не падает.
                $actualRow = $rowObj.PSObject.Copy()
                $cardsBothBad = @{
                    Before = @{ $rowObj.ref = $gitRowObj }
                    Head = @{ $rowObj.ref = $gitRowObj }
                    Actual = @{ $rowObj.ref = $actualRow }
                    Loaded = @{ 'Печать' = $badState['loadedProcessings']['Печать'] }
                    LegacyVersions = @{}
                    Proven = @{}
                    Excluded = @()
                    HasManifest = $true
                    HeadFolders = @{ 'Печать' = $true }
                }
                $dummyManifest = Join-Path $sb 'dummy-manifest.json'
                $selBad = Select-GitCardChanges $cardsBothBad @() @{ Files = @{ 'processings/manifest.json' = $dummyManifest } }
                $cardsRestored = @{
                    Before = @{ $rowObj.ref = $gitRowObj }
                    Head = @{ $rowObj.ref = $gitRowObj }
                    Actual = @{ $rowObj.ref = $actualRow }
                    Loaded = @{ 'Печать' = $backfilledRec }
                    LegacyVersions = @{}
                    Proven = @{}
                    Excluded = @()
                    HasManifest = $true
                    HeadFolders = @{ 'Печать' = $true }
                }
                $selGood = Select-GitCardChanges $cardsRestored @() @{ Files = @{ 'processings/manifest.json' = $dummyManifest } }

                # 4. ConvertTo-OperationFieldMap не должен принимать строку ConvertTo-Json за объект.
                $opStr = ConvertTo-OperationFieldMap (ConvertTo-Json -InputObject @{ a = 1 } -Compress)
                $opObj = ConvertTo-OperationFieldMap (ConvertFrom-Json '{"a":1}')
                $opOk = ($null -eq $opStr) -and ($opObj -is [hashtable]) -and ($opObj['a'] -eq 1)

                [pscustomobject]@{
                    MappedOk = $mappedOk
                    BadCleaned = $badCleaned
                    MergeBackfillOk = $mergeBackfillOk
                    SelBadNoChange = (@($selBad).Count -eq 0)
                    SelGoodNoChange = (@($selGood).Count -eq 0)
                    OpOk = $opOk
                }
            }
            Check $res.MappedOk 'ConvertTo-GitStateMap испортил строку ConvertTo-Json (превратил в @{Length=...})'
            Check $res.BadCleaned 'ConvertFrom-GitStateJson не очистил битые не-строковые cardJson/gitCardJson'
            Check $res.MergeBackfillOk 'Merge-GitState не восстановил строковые cardJson/gitCardJson из исправной стороны'
            Check $res.SelBadNoChange 'Select-GitCardChanges упал или дал лишнее изменение при пустых/очищенных квитанциях'
            Check $res.SelGoodNoChange 'Select-GitCardChanges не учёл валидные квитанции после Merge-GitState'
            Check $res.OpOk 'ConvertTo-OperationFieldMap неверно обработал строку ConvertTo-Json или объект ConvertFrom-Json'
        }
    },
    @{
        Name = 'update-from-release'
        Text = 'обновление гейта из релиза GitHub: выбор новее, скачивание по переадресации (токен только в API), сумма, установщик комплекта без вопросов, ci.exe -> ci.exe.old, код 10; не та сумма - отказ'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ UpdateRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt' }
            $release = New-FakeGateRelease -Sandbox $sb -Name $Name
            $secret = $release.Secret
            $http = $release.Http
            $r = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Answers @(
                @{ Kind = 'one'; Header = 'Обновление гейта из owner/repo'; Item = '^20991231\.000000 .*новее' },
                @{ Kind = 'confirm'; Header = 'Поставить 20991231\.000000\?'; Yes = $true })
            Check ($r.ExitCode -eq 10) ("код {0}, ждали 10 (поставлен): {1}" -f $r.ExitCode, (($r.Output | Select-Object -Last 5) -join ' | '))
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            $installQuestion = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Поставить 20991231.000000?') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
            Check ($installQuestion.Count -eq 1 -and $installQuestion[0].yes -eq 'Установить' -and $installQuestion[0].no -eq 'Отмена' -and $installQuestion[0].defaultNo) 'кнопки установки и действие по Enter'
            $marker = Join-Path $sb 'installed-marker.txt'
            Check ((Test-Path -LiteralPath $marker) -and ([System.IO.File]::ReadAllText($marker) -match 'unattended=True')) 'установщик комплекта не запускался без вопросов'
            Check ((Test-Path -LiteralPath (Join-Path $sb 'ci.exe.old')) -and -not (Test-Path -LiteralPath (Join-Path $sb 'ci.exe'))) 'ci.exe не переименован в ci.exe.old'
            $requests = [System.IO.File]::ReadAllText((Join-Path $http 'requests.log'), $utf8)
            Check ($requests -match 'releases\?per_page=30 токен=да') 'список релизов без токена'
            Check ($requests -match 'assets/1 токен=да accept=application/octet-stream') 'файл релиза запрошен не так'
            Check ($requests -match 'objects\.example\.com/new\.zip токен=нет') 'токен ушёл на адрес переадресации'
            Check (@($r.Output | Where-Object { $_ -match [regex]::Escape($secret) }).Count -eq 0) 'токен в выводе'
            Check ([System.IO.File]::ReadAllText((Join-Path $sb 'updates\installed.txt'), $utf8) -match 'gate-20991231\.000000') 'нет записи в updates\installed.txt'
            Check (@($r.Output | Where-Object { $_ -match 'Контрольная сумма совпала' }).Count -eq 1) 'сумма не проверялась'
            # Старый релиз с неверной суммой - отказ, установщик не зовётся.
            Remove-Item -LiteralPath $marker -Force
            $bad = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Arguments '-Tag gate-20000101.000000'
            Check ($bad.ExitCode -eq 1) ("не та сумма: код {0}, ждали 1" -f $bad.ExitCode)
            Check (@($bad.Output | Where-Object { $_ -match 'контрольная сумма' }).Count -gt 0) 'нет объяснения про контрольную сумму'
            Check (-not (Test-Path -LiteralPath $marker)) 'установщик запущен при неверной сумме'
        }
    },
    @{
        Name = 'menu-update-release-range'
        Text = 'меню обновления показывает изменения между установленной и выбранной версиями, включая вторую страницу GitHub'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ UpdateRepo = 'owner/repo' }
            $http = (New-Item -ItemType Directory -Path (Join-Path $sb 'fake-http')).FullName
            $first = Join-Path $http 'https___api.github.com_repos_owner_repo_releases_per_page_30'
            $second = $first + '_page_2'
            $makeRelease = {
                param($Version, $Notes)
                @{ tag_name = 'gate-' + $Version; body = $Notes; draft = $false; prerelease = $false; published_at = '2099-01-01'
                    assets = @(@{ name = 'ci-gate_test.zip'; size = 1; url = 'https://api.github.com/unused' }) }
            }
            $old = & $makeRelease '20000101.000000' 'УЖЕ УСТАНОВЛЕНО'
            $early = & $makeRelease '20000102.000000' "Старое описание`n- Первая правка"
            $middle = & $makeRelease '20000103.000000' "Что нового после 20000102.000000:`nЯдро гейта:`n- Общая запись`n- Вторая правка"
            $target = & $makeRelease '20000104.000000' ("Что нового после 20000103.000000:`nЯдро гейта:`n- Общая запись`n- Последняя правка`n" + ('я' * 70000))
            $above = & $makeRelease '20000105.000000' 'ВЫШЕ ЦЕЛИ'
            $pre = & $makeRelease '20000102.111111' 'ПРЕДРЕЛИЗ'
            $pre.prerelease = $true
            $wrong = & $makeRelease '20000102.000001-test' 'ЧУЖОЙ ТЕГ'
            $draft = & $makeRelease '20000102.222222' 'ЧЕРНОВИК'
            $draft.draft = $true
            $empty = & $makeRelease '20000102.333333' 'БЕЗ КОМПЛЕКТА'
            $empty.assets = @()
            $page = @($above, $target, $middle, $pre, $wrong, $draft, $empty) + (@($wrong) * 23)
            [IO.File]::WriteAllText($first, (ConvertTo-Json -InputObject $page -Depth 5), $utf8)
            [IO.File]::WriteAllText($second, (ConvertTo-Json -InputObject @($middle,$old,$early) -Depth 5), $utf8)
            $run = Join-Path $sb 'run.ps1'
            $versionLine = [regex]'Версия [0-9]{8}\.[0-9]{6}\.'
            [IO.File]::WriteAllText($run, $versionLine.Replace([IO.File]::ReadAllText($run), 'Версия 20000101.000000.', 1), $utf8Bom)
            $result = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Обновить гейт из GitHub' },
                @{ Kind = 'one'; Header = 'Обновление гейта из'; Item = '^20000104' },
                @{ Kind = 'confirm'; Header = 'Поставить 20000104'; Yes = $false },
                @{ Kind = 'one'; Header = 'Результат - выше'; Index = 0 },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$' })
            Check ($result.ExitCode -eq 0 -and $result.Unexpected.Count -eq 0 -and $result.UnusedAnswers -eq 0) ('путь через меню: ' + ($result.Questions -join ' | '))
            $readView = {
                param($Result)
                $views = @($Result.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json } | Where-Object { $_.kind -eq 'view' })
                Check ($views.Count -eq 1) 'ждали один экран изменений'
                if ($views.Count) { $views[0] }
            }
            $view = & $readView $result
            $text = $view.lines -join "`n"
            Check ($text -match '(?s)gate-20000102.*Старое описание.*Первая правка.*gate-20000103.*Вторая правка.*gate-20000104.*Последняя правка') 'потеряны изменения или порядок версий'
            Check ([regex]::Matches($text, 'Общая запись').Count -eq 1 -and [regex]::Matches($text, 'gate-20000103').Count -eq 1) 'повтор изменения или релиза на стыке страниц'
            Check ($text -notmatch 'ВЫШЕ ЦЕЛИ|УЖЕ УСТАНОВЛЕНО|ПРЕДРЕЛИЗ|ЧУЖОЙ ТЕГ|ЧЕРНОВИК|БЕЗ КОМПЛЕКТА') 'в сводке посторонний релиз'
            Check ($text.Length -lt 65536 -and $text -match 'сокращено') 'длинное описание без ограничения или предупреждения'
            $preview = {
                param($Version, $Question)
                $r = Invoke-Script -Sandbox $sb -Script 'update.ps1' -Answers @(
                    @{ Kind = 'one'; Header = 'Обновление гейта из'; Item = ('^' + $Version) },
                    @{ Kind = 'confirm'; Header = $Question; Yes = $false })
                Check ($r.ExitCode -eq 0 -and $r.Unexpected.Count -eq 0 -and $r.UnusedAnswers -eq 0) ('выбор версии: ' + ($r.Questions -join ' | '))
                & $readView $r
            }
            $adjacent = & $preview '20000102' 'Поставить 20000102'
            Check ($adjacent.header -eq 'Что в 20000102.000000' -and $adjacent.lines.Count -eq 4 -and $adjacent.lines[-1] -eq '- Первая правка') 'изменилось обычное описание соседней версии'
            [IO.File]::WriteAllText($second, (ConvertTo-Json -InputObject @($old) -Depth 5), $utf8)
            $gap = & $preview '20000104' 'Поставить 20000104'
            Check (($gap.lines -join ' ') -match '20000102.000000' -and ($gap.lines -join ' ') -match 'неполна') 'потеря промежуточного релиза прошла незаметно'
            Remove-Item -LiteralPath $second
            $partial = & $preview '20000104' 'Поставить 20000104'
            Check (($partial.lines -join ' ') -match 'страниц' -and ($partial.lines -join ' ') -match 'Последняя правка') 'сбой второй страницы скрыл доступные изменения'
            [IO.File]::WriteAllText($run, ([IO.File]::ReadAllText($run).Replace('Версия 20000101.000000.', 'Версия 20000105.000000.')), $utf8Bom)
            $rollback = & $preview '20000103' 'более старый'
            Check ($rollback.header -eq 'Что в 20000103.000000' -and ($rollback.lines -join ' ') -notmatch 'Последняя правка') 'при откате показан диапазон'
            $above.body = ''
            [IO.File]::WriteAllText($first, (ConvertTo-Json -InputObject @($above) -Depth 5), $utf8)
            $same = & $preview '20000105' 'Поставить 20000105'
            Check ($same.header -eq 'Что в 20000105.000000' -and ($same.lines -join ' ') -match 'Описание релиза отсутствует') 'переустановка без описания'
            Remove-Item -LiteralPath $first
            $offline = Invoke-Script -Sandbox $sb -Script 'update.ps1'
            Check ($offline.ExitCode -eq 1 -and $offline.Questions.Count -eq 0 -and ($offline.Output -join ' ') -match 'Не удалось получить список') 'ошибка первой страницы не остановила выбор'
            Check (-not ([IO.File]::ReadAllText((Join-Path $http 'requests.log')) -match '/unused')) 'предпросмотр скачал комплект'
        }
    },
    @{
        Name = 'menu-startup-update'
        Text = 'главное меню доступно до ответа GitHub; обновление предлагается без перехвата ввода и устанавливается только после согласия'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ UpdateRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt'; RunFilesRepo = 'owner/private'; PublishOperations = $true }
            Disable-TestOperationSender $sb
            $null = New-FakeGateRelease -Sandbox $sb -Name $Name
            # Сервер отвечает только после первого меню. Синхронный запуск здесь воспроизводимо проигрывает.
            $updatePath = Join-Path $sb 'update.ps1'
            $original = [IO.File]::ReadAllText($updatePath)
            $barrier = @'
if ($env:CI_FAKE_HTTP) {
            [IO.File]::WriteAllText((Join-Path $Root 'chan\query-started'), '1')
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while (-not [IO.File]::Exists((Join-Path $Root 'chan\menu-visible'))) {
                if ($watch.Elapsed.TotalSeconds -ge 10) {
                    [IO.File]::WriteAllText((Join-Path $Root 'chan\query-expired'), '1')
                    throw 'Гейт ждёт ответ GitHub до первого меню.'
                }
                Start-Sleep -Milliseconds 20
            }
'@
            [IO.File]::WriteAllText($updatePath, $original.Replace('if ($env:CI_FAKE_HTTP) {', $barrier), $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$'; BeforeAnswer = {
                    $watch = [Diagnostics.Stopwatch]::StartNew()
                    while (-not [IO.File]::Exists((Join-Path $sb 'chan\query-started')) -and $watch.Elapsed.TotalSeconds -lt 8) { Start-Sleep -Milliseconds 20 }
                } })
            Check ($r.ExitCode -eq 0 -and $r.Questions.Count -eq 1 -and [IO.File]::Exists((Join-Path $sb 'chan\query-started')) -and
                -not [IO.File]::Exists((Join-Path $sb 'chan\query-expired'))) 'выход в первом меню дождался сети или прервался'
            $menuUpdate = @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Обновить гейт из GitHub' }
            $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -WaitForMenuNote -Answers @(
                $menuUpdate, @{ Kind = 'one'; Header = 'Доступен гейт'; Item = '^Позже' },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$' })
            Check ($r.ExitCode -eq 0 -and $r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0) ('неверный порядок вопросов: ' + ($r.Unexpected -join ' | '))
            Check (@($r.Output | Where-Object { $_ -match '"menu-note"' -and $_ -match '20991231\.000000' }).Count -eq 1) 'уведомление не пришло в открытое меню'
            $events = @(Read-TestEntryEvents $sb 'update-gate')
            Check (@($events | Where-Object { $_.event -eq 'finish' -and $_.status -eq 'available' }).Count -eq 1) 'у фоновой проверки нет итога available'
            Check (@($events | Where-Object { $_.event -eq 'finish' -and $_.status -eq 'cancelled' }).Count -ge 1) 'отказ от предложения не попал в журнал'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'installed-marker.txt'))) 'комплект установлен после отказа'
            $req = Join-Path $sb 'fake-http\requests.log'
            if ([IO.File]::Exists($req)) { [IO.File]::Delete($req) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -WaitForMenuNote -Answers @(
                $menuUpdate, @{ Kind = 'one'; Header = 'Доступен гейт'; Item = '^Обновить до 20991231' },
                @{ Kind = 'one'; Header = 'Гейт обновлён'; Item = '^Закрыть ci' })
            Check ($r.ExitCode -eq 0 -and $r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0) 'не пройден путь подтверждения и перезапуска'
            Check (Test-Path -LiteralPath (Join-Path $sb 'installed-marker.txt')) 'явное согласие не установило предложенную версию'
            if ([IO.File]::Exists($req)) { Check (@([IO.File]::ReadAllLines($req) -match 'releases\?per_page').Count -eq 1) 'предложенный релиз запросили повторно' }

            # Между обнаружением версии и нажатием m оператор сменил профиль в отдельном сеансе.
            [IO.File]::Delete((Join-Path $sb 'installed-marker.txt'))
            $cfgPath = Join-Path $sb 'config.psd1'
            $cfgOriginal = [IO.File]::ReadAllText($cfgPath)
            $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -WaitForMenuNote -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Обновить гейт'; BeforeAnswer = {
                    [IO.File]::WriteAllText($cfgPath, $cfgOriginal.Replace('owner/repo', 'owner/changed'), $utf8Bom)
                } },
                @{ Kind = 'one'; Header = 'Результат - выше'; Index = 0 },
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$' })
            Check ($r.ExitCode -eq 0 -and $r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0 -and ($r.Output -join ' ') -match 'Предложение обновления устарело') 'смена профиля не остановила ранее найденный релиз'
            Check (-not [IO.File]::Exists((Join-Path $sb 'installed-marker.txt'))) 'после смены профиля установлен прежний комплект'
            $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -WaitForMenuNote -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$' })
            Check ($r.ExitCode -eq 0 -and $r.Questions.Count -eq 1 -and @($r.Output | Where-Object { $_ -match '"menu-note"' -and $_ -match 'Не удалось проверить' }).Count -eq 1) 'ошибка сети прервала меню или не была показана'
            $off = New-Sandbox ($Name + '-off') -Config @{ CheckUpdatesOnStartup = $false; UpdateRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt' }
            $release = New-FakeGateRelease -Sandbox $off -Name ($Name + '-off')
            $r = Invoke-Script -Sandbox $off -Arguments '-CheckUpdate' -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$' })
            Check ($r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0) 'при выключенной настройке ожидалось только меню'
            Check (-not (Test-Path -LiteralPath (Join-Path $release.Http 'requests.log'))) 'при выключенной настройке был сетевой запрос'
        }
    },
    @{
        Name = 'menu-startup-update-repo-case'
        Text = 'разный регистр владельца и репозитория в ответе GitHub; комплект разрешён только с доверенного пути и числовым ID'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name @{ UpdateRepo = 'OwNeR/RePo'; GitHubTokenPassFile = 'secrets\github.txt' }
            $fake = New-FakeGateRelease $sb $Name
            $update = @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Обновить гейт из GitHub' }
            $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -WaitForMenuNote -Answers @(
                $update, @{ Kind = 'one'; Header = 'Доступен гейт'; Item = '^Обновить до 20991231' },
                @{ Kind = 'one'; Header = 'Гейт обновлён'; Item = '^Закрыть ci' })
            $marker = Join-Path $sb 'installed-marker.txt'
            Check ($r.ExitCode -eq 0 -and $r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0 -and [IO.File]::Exists($marker)) 'каноническое имя owner/repo не принято для профиля OwNeR/RePo'
            [IO.File]::Delete($marker)

            $catalogFile = Join-Path $fake.Http 'https___api.github.com_repos_owner_repo_releases_per_page_30'
            $catalog = [IO.File]::ReadAllText($catalogFile)
            $asset = 'https://api.github.com/repos/owner/repo/releases/assets/1'
            foreach ($badUrl in @('https://outside.example/repos/owner/repo/releases/assets/1',
                'https://api.github.com/repos/owner/other/releases/assets/1',
                'https://api.github.com/repos/owner/repo/releases/assets/abc')) {
                [IO.File]::WriteAllText($catalogFile, $catalog.Replace($asset, $badUrl), $utf8)
                $requests = Join-Path $fake.Http 'requests.log'
                [IO.File]::Delete($requests)
                $r = Invoke-Script -Sandbox $sb -Arguments '-CheckUpdate' -WaitForMenuNote -Answers @(
                    $update, @{ Kind = 'one'; Header = 'Результат - выше'; Index = 0 },
                    @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход$' })
                Check ($r.UnusedAnswers -eq 0 -and $r.Unexpected.Count -eq 0 -and ($r.Output -join ' ') -match 'Предложение обновления устарело') "допущена ссылка $badUrl"
                Check ([IO.File]::ReadAllLines($requests).Count -eq 1 -and -not [IO.File]::Exists($marker)) "запрошен посторонний комплект $badUrl"
            }
        }
    },
    @{
        Name = 'menu-update-restart'
        Text = 'меню гейта: после «Обновить гейт из GitHub» - не «Вернуться в меню», а «Перезапустить ci» или «Закрыть ci»; ci.exe получает событие close (restart - по выбору), меню второй раз не открывается'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ UpdateRepo = 'owner/repo'; GitHubTokenPassFile = 'secrets\github.txt' }
            $null = New-FakeGateRelease -Sandbox $sb -Name $Name
            # События close для ci.exe из вывода скрипта.
            $getCloses = {
                param($Result)
                $found = @(foreach ($line in @($Result.Output | Where-Object { $_.StartsWith('@@ui:') })) {
                        $uiEvent = $null
                        try { $uiEvent = $line.Substring(5) | ConvertFrom-Json } catch { $uiEvent = $null }
                        if ($null -ne $uiEvent -and [string]$uiEvent.kind -eq 'close') { $uiEvent }
                    })
                return , $found
            }
            $r = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Обновить гейт из GitHub' },
                @{ Kind = 'one'; Header = 'Обновление гейта из owner/repo'; Item = '^20991231\.000000 ' },
                @{ Kind = 'confirm'; Header = 'Поставить 20991231\.000000\?'; Yes = $true },
                @{ Kind = 'one'; Header = 'Гейт обновлён'; Item = '^Перезапустить ci' })
            Check ($r.ExitCode -eq 0) ("код {0}, ждали 0: {1}" -f $r.ExitCode, (($r.Output | Select-Object -Last 5) -join ' | '))
            Check ($r.Unexpected.Count -eq 0) ("неожиданные вопросы: " + ($r.Unexpected -join ' | '))
            Check ($r.UnusedAnswers -eq 0) ("тест ждал вопросов, а их не было: {0}" -f $r.UnusedAnswers)
            Check (@($r.Output | Where-Object { $_ -match '^Остановлено: |ParserError' }).Count -eq 0) 'скрипт упал'
            $events = @($r.Output | Where-Object { $_.StartsWith('@@ui:') } | ForEach-Object { $_.Substring(5) | ConvertFrom-Json })
            $firstMenu = @($events | Where-Object { $_.kind -eq 'one' } | Select-Object -First 1)
            Check ($firstMenu.Count -eq 1 -and $firstMenu[0].style -eq 'main-menu') 'ci.exe должен отличать главное меню от выполняющегося прогона'
            Check (@($events | Where-Object { $_.kind -eq 'plan' -and -not $_.PSObject.Properties['ops'] }).Count -eq 0) 'обновление гейта запустило отсчёт игрового комбо для прогона'
            $installSteps = @($events | Where-Object { $_.kind -eq 'progress' -and $_.title -eq 'Обновление гейта' })
            Check ((@($installSteps | ForEach-Object { $_.done }) -join ',') -eq '0,1,2,3') 'на экране должны смениться четыре этапа установки'
            Check (@($installSteps | Where-Object { $_.total -ne 4 -or -not $_.detail }).Count -eq 0) 'у каждого этапа есть название и общее количество'
            $lastStep = [array]::IndexOf($events, ($installSteps | Select-Object -Last 1))
            Check ($lastStep -ge 0 -and @($events | Select-Object -Skip ($lastStep + 1) | Where-Object { $_.kind -eq 'progress-end' }).Count -gt 0) 'после установки индикатор должен исчезнуть'
            Check (Test-Path -LiteralPath (Join-Path $sb 'installed-marker.txt')) 'установщик комплекта не запускался'
            $closes = & $getCloses $r
            Check ($closes.Count -eq 1) ("событий close для ci.exe {0}, ждали 1" -f $closes.Count)
            if ($closes.Count -eq 1) { Check ([bool]$closes[0].restart) '«Перезапустить ci»: событие close без restart' }
            $menus = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Гейт расширений') })
            Check ($menus.Count -eq 1) ("меню гейта показано {0} раз, ждали 1: после обновления оно не открывается" -f $menus.Count)
            Check (@($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Вернуться в меню') }).Count -eq 0) 'после обновления предложено «Вернуться в меню»'
            # Ещё раз тот же релиз, ответ «Закрыть ci»: событие close без restart.
            $c = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Обновить гейт из GitHub' },
                @{ Kind = 'one'; Header = 'Обновление гейта из owner/repo'; Item = '^20991231\.000000 ' },
                @{ Kind = 'confirm'; Header = 'Поставить 20991231\.000000\?'; Yes = $true },
                @{ Kind = 'one'; Header = 'Гейт обновлён'; Item = '^Закрыть ci' })
            Check ($c.ExitCode -eq 0) ("«Закрыть ci»: код {0}, ждали 0: {1}" -f $c.ExitCode, (($c.Output | Select-Object -Last 5) -join ' | '))
            Check ($c.Unexpected.Count -eq 0) ("«Закрыть ci»: неожиданные вопросы: " + ($c.Unexpected -join ' | '))
            Check ($c.UnusedAnswers -eq 0) ("«Закрыть ci»: тест ждал вопросов, а их не было: {0}" -f $c.UnusedAnswers)
            $closes = & $getCloses $c
            Check ($closes.Count -eq 1) ("«Закрыть ci»: событий close {0}, ждали 1" -f $closes.Count)
            if ($closes.Count -eq 1) { Check (-not [bool]$closes[0].restart) '«Закрыть ci»: событие close с restart' }
        }
    },
    @{
        Name = 'gate-resume-selfcheck'
        Text = 'продолжение с упавшего шага: самопроверка после загрузки упала, -Resume last - сеанс проверки базы (та же), загрузка, проверки и канарейка взяты готовыми, самопроверка заново - зелёный'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake @{ selfcheck = @(@{ }, @{ tasks = $errorTasks; fingerprint = 'после' }) }
            Check-Common $first; Check-Verdict $first 'RED' 1
            Check (@($first.Output | Where-Object { $_ -match 'Продолжить с упавшего шага' }).Count -eq 1) 'в конце красного прогона нет подсказки про продолжение'
            $firstName = Split-Path -Leaf $first.RunDir
            Reset-FakeState $sb
            $r = Invoke-Script -Sandbox $sb -Arguments '-Resume last' -Fake @{ selfcheck = @(@{ fingerprint = 'проверка' }, @{ fingerprint = 'после2' }) }
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            Check ($r.RunDir -and $r.RunDir -ne $first.RunDir) 'продолжение не завело свою папку прогона'
            Check ($null -ne $r.Verdict -and $null -ne $r.Verdict.resume -and $r.Verdict.resume.from -eq $firstName -and $r.Verdict.resume.start -eq 'selfcheck') 'в verdict.json нет resume (из какого прогона, с какого этапа)'
            Check-Step $r 'Проверка базы перед продолжением' 'OK'
            foreach ($stepName in @('Самопроверка до загрузки', 'Загрузить Адаптация', 'Проверка конфигурации', 'Канареечный вход')) {
                $step = Get-Step $r $stepName
                Check ($null -ne $step -and $step.from -eq $firstName) ("шаг «{0}» не взят готовым из прогона {1}" -f $stepName, $firstName)
            }
            $after = Get-Step $r 'Самопроверка после загрузки'
            Check ($null -ne $after -and $after.status -eq 'OK' -and -not $after.from) 'самопроверка после загрузки не выполнена заново'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'продолжение загружало комплект заново'
            Check ((Get-Calls $r @('/DumpCfg')).Count -eq 0) 'продолжение снимало резервную копию заново'
            Check ((Get-Calls $r @('/CheckConfig')).Count -eq 0) 'продолжение повторяло проверку конфигурации'
            Check ((Get-Calls $r @('canary;')).Count -eq 0) 'продолжение повторяло канареечный вход'
            Check ((Get-Calls $r @('selfcheck;', 'start=999999')).Count -eq 1) 'нет сеанса проверки базы (самопроверка без заданий)'
            if ($r.RunDir) {
                Check (Test-Path -LiteralPath (Join-Path $r.RunDir 'checkconfig_all.norm.txt')) 'файлы проверки конфигурации не скопированы в папку продолжения'
                $summaryFile = Join-Path $r.RunDir 'summary.txt'
                Check ((Test-Path -LiteralPath $summaryFile) -and ([System.IO.File]::ReadAllText($summaryFile, $utf8) -match ('Загрузить Адаптация \(из прогона {0}\)' -f $firstName))) 'в summary.txt нет пометки «из прогона»'
            }
        }
    },
    @{
        Name = 'gate-resume-base-changed'
        Text = 'продолжение: после прогона расширение в temp изменилось (другая хеш-сумма) - вопрос, «продолжить с проверок»: загрузка взята готовой, проверки, канарейка и самопроверка заново'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake @{ selfcheck = @(@{ }, @{ tasks = $errorTasks; fingerprint = 'после' }) }
            Check-Verdict $first 'RED' 1
            $firstName = Split-Path -Leaf $first.RunDir
            Reset-FakeState $sb
            $changed = @('Адаптация|1|active|hashПравка', 'Доработки|1|active|hashB')
            $r = Invoke-Script -Sandbox $sb -Arguments '-Resume last' -Fake @{ selfcheck = @(@{ ext = $changed }, @{ ext = $changed; fingerprint = 'после2' }) } -Answers @(
                @{ Kind = 'one'; Header = 'База изменилась после прогона'; Item = '^Продолжить с «Проверки конфигуратором»' })
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            $check = Get-Step $r 'Проверка базы перед продолжением'
            $checkText = 'шага нет'
            if ($null -ne $check) { $checkText = [string]$check.detail }
            Check ($null -ne $check -and $check.status -eq 'OK' -and $checkText -match 'Адаптация: изменено') ('проверка базы не показала, что изменилось: ' + $checkText)
            Check ($null -ne $r.Verdict -and $r.Verdict.resume.start -eq 'checks') 'начало не перенесено на проверки'
            $load = Get-Step $r 'Загрузить Адаптация'
            Check ($null -ne $load -and $load.from -eq $firstName) 'загрузка не взята готовой'
            Check ((Get-Calls $r @('/LoadCfg')).Count -eq 0) 'продолжение загружало комплект поверх правки в temp'
            Check ((Get-Calls $r @('/CheckConfig')).Count -eq 1) 'проверка конфигурации не выполнена заново'
            Check ((Get-Calls $r @('canary;')).Count -eq 1) 'канареечный вход не выполнен заново'
        }
    },
    @{
        Name = 'gate-resume-new-file-menu'
        Text = 'продолжение из меню: обновление БД упало, комплект оставлен; в inbox исправленный файл - «Продолжить прогон», начать с «до» нельзя, грузится новый файл без новой резервной копии, «до» и прежние версии - из первого прогона'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake @{ designer = @(@{ match = @('/UpdateDBCfg', 'Адаптация'); exit = 1; log = 'Ошибка обновления: тест'; times = 1 }) }
            Check-Common $first; Check-Verdict $first 'RED' 1
            Check ($null -ne $first.Verdict -and $first.Verdict.kitDecision -eq 'kept') 'комплект первого прогона не оставлен'
            $firstName = Split-Path -Leaf $first.RunDir
            Reset-FakeState $sb
            $fixedName = 'erp_temp_Адаптация_20261118_исправлено.cfe'
            $fixed = Add-InboxFile $sb $fixedName 'fake-исправлено'
            $r = Invoke-Script -Sandbox $sb -Answers @(
                @{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Продолжить прогон' },
                @{ Kind = 'one'; Header = 'с какого шага'; Item = '^Загрузка комплекта' },
                @{ Kind = 'confirm'; Header = '^Продолжить прогон\?'; Yes = $true })
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            $menu = @($r.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('с какого шага') })
            Check ($menu.Count -eq 1 -and $menu[0].Contains('нельзя: в базе стоит комплект')) 'в меню продолжения начать с «до» не запрещено'
            Check ((Get-Calls $r @('/LoadCfg', $fixedName)).Count -eq 1) 'не загружен исправленный файл из inbox'
            Check ((Get-Calls $r @('/DumpCfg')).Count -eq 0) 'резервная копия снята заново, хотя в базе уже комплект'
            $before = Get-Step $r 'Самопроверка до загрузки'
            Check ($null -ne $before -and $before.from -eq $firstName) 'самопроверка до загрузки не взята из первого прогона'
            Check (-not (Test-Path -LiteralPath $fixed)) 'исправленный файл остался в inbox'
            if ($r.RunDir) {
                Check (Test-Path -LiteralPath (Join-Path $r.RunDir ('inbox\' + $fixedName))) 'исправленного файла нет в папке продолжения'
                $stateFile = Join-Path $r.RunDir 'resume.json'
                $backup = 'нет resume.json'
                if (Test-Path -LiteralPath $stateFile) {
                    $state = [System.IO.File]::ReadAllText($stateFile, $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
                    $backup = [string]@($state.kit.items)[0].backup
                }
                Check ($backup -like ('*\' + $firstName + '\before\*')) ('прежняя версия - не из первого прогона: ' + $backup)
            }
        }
    },
    @{
        Name = 'gate-resume-canary-unverified'
        Text = 'продолжение после упавшей канарейки: самопроверки «после» не было - проверить базу не с чем, вопрос «не меняли?», проверки взяты готовыми, канарейка и самопроверка заново; шаг проверки базы жёлтый'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $file = Add-InboxFile $sb $cfeName
            $first = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake @{ canary = @(@{ status = 'fail' }) }
            Check-Common $first; Check-Verdict $first 'RED' 1
            Check-Step $first 'Канареечный вход' 'FAIL'
            Reset-FakeState $sb
            $r = Invoke-Script -Sandbox $sb -Arguments '-Resume last -OnNotGreen Keep' -Answers @(
                @{ Kind = 'confirm'; Header = 'Проверить базу не с чем'; Yes = $true })
            Check-Common $r; Check-Verdict $r 'YELLOW' 2
            Check-Step $r 'Проверка базы перед продолжением' 'WARN'
            Check-Step $r 'Канареечный вход' 'OK'
            Check-Step $r 'Самопроверка после загрузки' 'OK'
            Check ($null -ne $r.Verdict -and $r.Verdict.resume.start -eq 'canary') 'продолжение не с канарейки'
            Check ((Get-Calls $r @('/CheckConfig')).Count -eq 0) 'проверка конфигурации повторялась'
            Check ((Get-Calls $r @('start=999999')).Count -eq 0) 'был сеанс проверки базы, хотя сравнивать не с чем'
        }
    },
    @{
        Name = 'review-gate-priority-canary-order'
        Text = 'именованные входы площадки идут раньше локальных; пароль и доменный токен выбираются по профилю'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ CanaryUsers = @(@{ Name = '' }, @{ Name = 'Основной' }, @{ Name = 'Дополнительный' }) }
            $users = @(
                @{ Name = 'Читатель'; PassFile = 'reader.txt'; WindowsAccount = [Security.Principal.WindowsIdentity]::GetCurrent().Name; Optional = $true },
                @{ Name = 'Основной'; WindowsAccount = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
            )
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), (ConvertTo-Psd1 @{ PriorityCanaryUsers = $users }), $utf8Bom)
            $secret = 'test"CanarySecretMarker93\'
            ConvertTo-SecureString $secret -AsPlainText -Force | ConvertFrom-SecureString | Set-Content -LiteralPath (Join-Path $sb 'reader.txt')
            $fake = @{ canary = @(@{ status = 'ok'; user = 'Читатель' }, @{ status = 'ok'; user = 'Основной' }, @{ status = 'ok' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r
            $calls = Get-Calls $r @('canary;')
            Check ($calls.Count -eq 3) 'лишний или пропущенный вход'
            if ($calls.Count -eq 3) {
                Check ($calls[0].Line.Contains('/WA-') -and $calls[0].Line.Contains('/NЧитатель') -and $calls[0].Line.Contains('/P' + $secret)) 'первый вход с паролем ИБ'
                Check ($calls[1].Line.Contains('/WA+') -and -not $calls[1].Line.Contains('/P')) 'второй вход под закреплённой доменной учёткой'
                Check ($calls[2].Line.Contains('/NДополнительный')) 'дополнительный профиль должен идти последним'
            }
            Check-Step $r 'Канареечный вход: Читатель' 'OK'
            Check-Step $r 'Канареечный вход: Основной' 'OK'
            Check (-not [IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log')).Contains('CanarySecretMarker93')) 'часть пароля попала в журнал'
        }
    },
    @{
        Name = 'review-gate-priority-canary-identity'
        Text = 'необязательный без пароля пропущен, отсутствующее и чужое имя ИБ не подтверждают вход'
        Run = {
            param($Name)
            $windows = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            $sb = New-Sandbox $Name -Config @{ PriorityCanaryUsers = @(
                @{ Name = 'Без пароля'; Optional = $true; PassFile = 'missing.txt' },
                @{ Name = 'Первый'; WindowsAccount = $windows },
                @{ Name = 'Второй'; WindowsAccount = $windows },
                @{ Name = 'Нет доступа'; PassFile = 'missing.txt' }) }
            $fake = @{ canary = @(@{ status = 'ok'; user = 'Чужой' }, @{ status = 'ok'; user = '' }) }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake $fake
            Check-Common $r
            Check-Step $r 'Канареечный вход: Первый' 'FAIL'
            Check-Step $r 'Канареечный вход: Второй' 'FAIL'
            Check-Step $r 'Канареечный вход: Нет доступа' 'FAIL'
            Check ((Get-Calls $r @('canary;')).Count -eq 2) 'при отсутствии доступа запущен лишний клиент'
            Check ((Get-Step $r 'Канареечный вход: Первый').detail.Contains('Чужой')) 'нет фактического пользователя'
            Check ([IO.File]::ReadAllText((Join-Path $r.RunDir 'run.log')).Contains('Без пароля пропущен')) 'нет причины пропуска'
        }
    },
    @{
        Name = 'review-deploy-priority-canary'
        Text = 'лёгкий прогон сверяет имя ИБ; после открытия базы проверяет обязательный профиль без кода'
        Run = {
            param($Name)
            $config = $deployConfig.Clone()
            $config['PriorityCanaryUsers'] = @(@{ Name = 'Читатель'; Optional = $true; PassFile = 'missing.txt' },
                @{ Name = 'Основной'; WindowsAccount = [Security.Principal.WindowsIdentity]::GetCurrent().Name })
            $sb = New-Sandbox $Name -Config $config
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com (New-ComState) -Fake @{ canary = @(
                @{ status = 'ok'; user = 'Основной' }, @{ status = 'ok'; user = 'Чужой' }) } -Answers @(
                @{ Kind = 'one'; Header = 'Обновление'; Item = '^Обновить все' }, $deployRiskAnswer, $deployNameAnswer)
            Check-DeployCommon $r
            $record = Get-DeployRecord $sb
            Check (@($record.light | Where-Object { $_.name -eq 'Канареечный вход: Основной' -and $_.status -eq 'OK' }).Count -eq 1) 'вход обязательного профиля не подтверждён'
            Check ($record.plainLogin.status -eq 'FAIL' -and $record.plainLogin.text.Contains('Чужой')) 'чужой сеанс принят после открытия'
            Check ((Get-Calls $r @('canary_2.txt', '/WA+', '/UC')).Count -eq 1) 'нет именного входа во время блокировки'
            $plain = Get-Calls $r @('canary-plain', '/WA+')
            Check ($plain.Count -eq 1 -and -not $plain[0].Line.Contains('/UC')) 'проверка открытой базы подменена'
        }
    },
    @{
        Name = 'gate-resume-refused-green'
        Text = 'после зелёного прогона продолжать нечего: -Resume last отказывается до начала прогона, новой папки нет; пункта «Продолжить прогон» в меню нет'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $first = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Verdict $first 'GREEN' 0
            $r = Invoke-Script -Sandbox $sb -Arguments '-Resume last'
            Check ($r.ExitCode -eq 1) ("код {0}, ждали 1" -f $r.ExitCode)
            Check (@($r.Output | Where-Object { $_ -match 'продолжать нечего' }).Count -gt 0) 'нет объяснения, почему продолжать нельзя'
            Check ($r.RunDir -eq $first.RunDir) 'отказ завёл новую папку прогона'
            $m = Invoke-Script -Sandbox $sb -Answers @(@{ Kind = 'one'; Header = 'Гейт расширений'; Item = '^Выход' })
            $menus = @($m.Output | Where-Object { $_.StartsWith('@@ui:') -and $_.Contains('Гейт расширений') })
            Check ($menus.Count -eq 1 -and -not $menus[0].Contains('Продолжить прогон')) 'в меню после зелёного прогона есть «Продолжить прогон»'
        }
    },
    # ** Хлебников С.Ю. 20261202 Регрессионные тесты чистки эталона: checked-state.log, фильтр исключённых/сторонних и CheckConfigFlagsFromSite.
    @{
        Name = 'gate-accept-baseline-skips-checked-state'
        Text = '-AcceptBaseline принимает только логи проверок конфигуратора и не копирует checked-state.log в эталон'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                designer = @(@{ match = @('/CheckConfig'); exit = 101; log = "Адаптация Документ.Заказ.МодульОбъекта Ошибка проверки`r`n" })
            }
            Check ($null -ne $r.RunDir) 'папка прогона не создана'
            [IO.File]::WriteAllLines((Join-Path $r.RunDir 'checked-state.log'), @('Выгрузить обработки: идёт 0:00'), $utf8Bom)
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'run.ps1') -AcceptBaseline $r.RunDir | Out-Null
            Check ($LASTEXITCODE -eq 0) ("код -AcceptBaseline {0}, ждали 0" -f $LASTEXITCODE)
            $baseDir = Join-Path (Join-Path $sb 'baseline') 'erp_temp_test'
            Check (Test-Path -LiteralPath (Join-Path $baseDir 'checkconfig_all.norm.txt')) 'checkconfig_all.norm.txt не записан в эталон'
            Check (-not (Test-Path -LiteralPath (Join-Path $baseDir 'checked-state.norm.txt'))) 'checked-state.norm.txt попал в эталон'
        }
    },
    @{
        Name = 'gate-check-ignores-excluded-and-unresolved-context'
        Text = 'Add-CheckStep отсекает ExcludedExtensions и CheckIgnoreExtensions, включая строки Неразрешимые ссылки без префикса'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                ExcludedExtensions = @('ЧужоеИскл')
                CheckIgnoreExtensions = @('СтороннееРасш')
            }
            $ccLog = @(
                'ЧужоеИскл Справочник.Тест.Форма.Форма.Форма Возможно ошибочное свойство: "Х"',
                'Справочник.Тест.Форма.Форма.Форма Неразрешимые ссылки на объекты метаданных (1)',
                'СтороннееРасш Документ.Чужой.МодульОбъекта Возможно ошибочное свойство: "Y"',
                'Документ.Чужой.Форма.ФормаДокумента.Форма Неразрешимые ссылки на объекты метаданных (2)',
                'Адаптация Документ.Наш.МодульОбъекта Ошибка проверки',
                'Документ.Наш.Форма.ФормаДокумента.Форма Неразрешимые ссылки на объекты метаданных (3)'
            ) -join "`r`n"
            $caLog = @(
                'СтороннееРасш (1.0): Не найден метод "СтарыйМетод".',
                'Адаптация (1.0): Не найден метод "НашМетод".'
            ) -join "`r`n"
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                designer = @(
                    @{ match = @('/CheckConfig'); exit = 101; log = $ccLog },
                    @{ match = @('/CheckCanApplyConfigurationExtensions'); exit = 101; log = $caLog }
                )
            }
            $ccNorm = @(Get-Content -LiteralPath (Join-Path $r.RunDir 'checkconfig_all.norm.txt') -Encoding UTF8)
            Check ($ccNorm.Count -eq 2) ("ждали 2 записи в checkconfig_all.norm.txt, получили {0}: {1}" -f $ccNorm.Count, ($ccNorm -join ' | '))
            Check (@($ccNorm | Where-Object { $_ -like '*ЧужоеИскл*' -or $_ -like '*СтороннееРасш*' -or $_ -like '*Документ.Чужой*' -or $_ -like '*Справочник.Тест*' }).Count -eq 0) 'исключённые/сторонние попали в norm'
            Check (@($ccNorm | Where-Object { $_ -like '*Документ.Наш.Форма.ФормаДокумента*' }).Count -eq 1) 'неразрешимая ссылка рабочего расширения потерялась'
            $caNorm = @(Get-Content -LiteralPath (Join-Path $r.RunDir 'checkcanapply.norm.txt') -Encoding UTF8)
            Check ($caNorm.Count -eq 1 -and $caNorm[0] -like 'Адаптация:*') ("ждали 1 запись Адаптация в checkcanapply.norm.txt, получили: {0}" -f ($caNorm -join ' | '))
        }
    },
    @{
        Name = 'gate-checkconfig-flags-from-site'
        Text = 'CheckConfigFlagsFromSite в config.site.psd1 перекрывает старый CheckConfigFlags из config.psd1'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                CheckConfigFlags = '-ConfigLogIntegrity -IncorrectReferences -ThinClient -Server -ExternalConnection -ExtendedModulesCheck'
            }
            [IO.File]::WriteAllText((Join-Path $sb 'config.site.psd1'), "@{`r`n    CheckConfigFlagsFromSite = `$true`r`n    CheckConfigFlags = '-ConfigLogIntegrity -IncorrectReferences -ThinClient -Server -ExternalConnection'`r`n}`r`n", $utf8Bom)
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep'
            Check-Verdict $r 'GREEN' 0
            $calls = Get-Calls $r @('/CheckConfig')
            Check ($calls.Count -eq 1) ("ждали 1 вызов /CheckConfig, получили {0}" -f $calls.Count)
            Check (-not $calls[0].Line.Contains('-ExtendedModulesCheck')) ("флаг -ExtendedModulesCheck остался в вызове: {0}" -f $calls[0].Line)
        }
    },
    @{
        Name = 'gate-checkconfig-no-errors-message'
        Text = 'CheckConfig с кодом 0 и строкой Ошибок не обнаружено даёт OK без эталона, а код 101 без замечаний остаётся FAIL'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ CheckOnly = @('РасшЧистое') }
            $r = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                designer = @(@{ match = @('/CheckConfig'); exit = 0; log = "Ошибок не обнаружено`r`n" })
            }
            Check-Common $r
            Check-Verdict $r 'GREEN' 0
            Check-Step $r 'Проверка конфигурации (РасшЧистое)' 'OK'
            $normPath = Join-Path $r.RunDir 'checkconfig_РасшЧистое.norm.txt'
            Check (Test-Path -LiteralPath $normPath) 'checkconfig_РасшЧистое.norm.txt не создан'
            $normLines = @([System.IO.File]::ReadAllLines($normPath, $utf8) | ForEach-Object { ([string]$_).Trim().TrimStart([char]0xFEFF) } | Where-Object { $_ -ne '' })
            Check ($normLines.Count -eq 0) ("ждали 0 записей в norm при чистом логе, получили {0}: {1}" -f $normLines.Count, ($normLines -join ' | '))

            # -AcceptBaseline не переносит «Ошибок не обнаружено» из старого norm.txt в эталон.
            [System.IO.File]::WriteAllLines($normPath, @('Ошибок не обнаружено'), $utf8Bom)
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'run.ps1') -AcceptBaseline $r.RunDir | Out-Null
            Check ($LASTEXITCODE -eq 0) ("код -AcceptBaseline {0}, ждали 0" -f $LASTEXITCODE)
            $baseNorm = Join-Path $sb 'baseline\erp_temp_test\checkconfig_РасшЧистое.norm.txt'
            Check (Test-Path -LiteralPath $baseNorm) 'эталон checkconfig_РасшЧистое.norm.txt не создан'
            $baseLines = @([System.IO.File]::ReadAllLines($baseNorm, $utf8) | ForEach-Object { ([string]$_).Trim().TrimStart([char]0xFEFF) } | Where-Object { $_ -ne '' })
            Check ($baseLines.Count -eq 0) ("в эталон попала служебная строка: {0}" -f ($baseLines -join ' | '))

            # Повтор с пустым эталоном и английской локалью также зелёный.
            $rEn = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                designer = @(@{ match = @('/CheckConfig'); exit = 0; log = "No errors found.`r`n" })
            }
            Check-Common $rEn
            Check-Verdict $rEn 'GREEN' 0
            Check-Step $rEn 'Проверка конфигурации (РасшЧистое)' 'OK'

            # Контроль: код 101 с одной строкой «Ошибок не обнаружено» не маскируется и остаётся FAIL.
            $r101 = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                designer = @(@{ match = @('/CheckConfig'); exit = 101; log = "Ошибок не обнаружено`r`n" })
            }
            Check-Common $r101
            Check-Verdict $r101 'RED' 1
            Check-Step $r101 'Проверка конфигурации (РасшЧистое)' 'FAIL'
        }
    },
    # ** Хлебников С.Ю. 20261202 конец
    @{
        Name = 'gate-publish-run-files-concurrent-422'
        Text = 'Publish-RunFiles переживает конкурентные сдвиги ветки gate-runs (422 fast-forward) и не затирает чужие коммиты'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ RunFilesRepo = 'owner/ext'; RunFilesBranch = 'gate-runs' }
            . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'config.psd1')
            $null = New-Item -ItemType Directory -Path (Join-Path $sb 'fake-github') -Force
            $env:CI_FAKE_GITHUB = Join-Path $sb 'fake-github'
            try {
                $gh = New-GhContext -Repo 'owner/ext' -Token ''
                $seedSha = New-GhCommit -Gh $gh -Parent '' -Changes @([pscustomobject]@{ Path = 'README.md'; Bytes = $utf8.GetBytes('main') }) -Message 'seed'
                Set-GhBranch -Gh $gh -Branch 'main' -Sha $seedSha -Create
                $op0 = New-GhCommit -Gh $gh -Parent '' -Changes @([pscustomobject]@{ Path = 'operations/op-0.json'; Bytes = $utf8.GetBytes('{}') }) -Message 'op-0'
                Set-GhBranch -Gh $gh -Branch 'gate-runs' -Sha $op0 -Create

                $runDir = Join-Path $sb 'runs\20261204-163522'
                New-Item -ItemType Directory -Path (Join-Path $runDir 'unittests') -Force | Out-Null
                [IO.File]::WriteAllText((Join-Path $runDir 'summary.txt'), 'Итог прогона', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'unittests\yaxunit.log'), '14:44:20 [INF]: Тест', $utf8Bom)

                $script:RealSetGhBranch = (Get-Command Set-GhBranch -CommandType Function).ScriptBlock
                $script:RaceCount = 0
                function Set-GhBranch {
                    param($Gh, [string]$Branch, [string]$Sha, [switch]$Create, [switch]$Force)
                    if ($Branch -eq 'gate-runs' -and -not $Create -and $script:RaceCount -lt 3) {
                        $script:RaceCount++
                        $cur = (Get-GhHead -Gh $Gh -Branch 'gate-runs').Sha
                        $raceCommit = New-GhCommit -Gh $Gh -Parent $cur -Changes @([pscustomobject]@{ Path = ('operations/op-{0}.json' -f $script:RaceCount); Bytes = $utf8.GetBytes('{}') }) -Message 'Журнал заводских операций'
                        & $script:RealSetGhBranch -Gh $Gh -Branch 'gate-runs' -Sha $raceCommit
                        throw 'GitHub ответил 422 на PATCH /repos/owner/ext/git/refs/heads/gate-runs (Update is not a fast forward)'
                    }
                    & $script:RealSetGhBranch -Gh $Gh -Branch $Branch -Sha $Sha -Create:$Create -Force:$Force
                }
                $res = Publish-RunFiles -Dir $runDir -Kind 'verdict' -Repo 'owner/ext' -Branch 'gate-runs' -Token '' -Settings @{}
                Check ($script:RaceCount -eq 3 -and $res.Changed -ge 3) ("ожидались 3 гонки и загрузка файлов, было гонок={0}, changed={1}" -f $script:RaceCount, $res.Changed)
                $head = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
                $files = (Read-GhFakeCommit $gh $head).Files
                Check ($files.ContainsKey('runs/20261204-163522/unittests/yaxunit.log')) 'в ветке gate-runs нет unittests/yaxunit.log'
                Check ($files.ContainsKey('operations/op-3.json')) 'конкурентный коммит op-3 затёрт'
            } finally { Remove-Item -Path 'env:CI_FAKE_GITHUB' -ErrorAction SilentlyContinue }
        }
    },
    @{
        Name = 'gate-publish-run-files-large-branch-and-skip-chunks'
        Text = 'Get-RunFileList пропускает промежуточные файлы прогресса selfcheck-*/p*.txt, а Publish-RunFiles читает только runs/ и поддерево прогона без рекурсивного обхода всей ветки'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ RunFilesRepo = 'owner/ext'; RunFilesBranch = 'gate-runs' }
            . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'config.psd1')
            $null = New-Item -ItemType Directory -Path (Join-Path $sb 'fake-github') -Force
            $env:CI_FAKE_GITHUB = Join-Path $sb 'fake-github'
            try {
                # 1) Фильтр Get-RunFileList: исключает pNNNNNN.txt внутри selfcheck-before/after, но сохраняет сводки, info.txt, before-selfcheck и корневой p000307.txt.
                $runDir = Join-Path $sb 'runs\20261210-120000'
                foreach ($sub in @('before-selfcheck', 'selfcheck-before\w1-try1', 'selfcheck-after\w1-try1', 'selfcheck-after\w2-try1')) {
                    New-Item -ItemType Directory -Path (Join-Path $runDir $sub) -Force | Out-Null
                }
                [IO.File]::WriteAllText((Join-Path $runDir 'summary.txt'), 'Итог прогона', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'selfcheck-after.journal.txt'), 'Сводный журнал', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'before-selfcheck\selfcheck.snapshots.txt'), 'Снимок до', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'selfcheck-before\w1-try1\p000001.txt'), '@@piece=1', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'selfcheck-after\w2-try1\p000452.txt'), '@@piece=452', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'selfcheck-after\w1-try1\info.txt'), 'Сведения попытки', $utf8Bom)
                [IO.File]::WriteAllText((Join-Path $runDir 'p000307.txt'), 'Корневой файл для теста', $utf8Bom)

                $listed = Get-RunFileList -Dir $runDir -Id '20261210-120000' -Secrets @()
                $listedPaths = @($listed.Files | ForEach-Object { [string]$_.Path })
                Check ($listedPaths -notcontains 'runs/20261210-120000/selfcheck-before/w1-try1/p000001.txt') 'Get-RunFileList не должен брать selfcheck-before/w1-try1/p000001.txt'
                Check ($listedPaths -notcontains 'runs/20261210-120000/selfcheck-after/w2-try1/p000452.txt') 'Get-RunFileList не должен брать selfcheck-after/w2-try1/p000452.txt'
                foreach ($mustKeep in @(
                    'runs/20261210-120000/summary.txt',
                    'runs/20261210-120000/selfcheck-after.journal.txt',
                    'runs/20261210-120000/before-selfcheck/selfcheck.snapshots.txt',
                    'runs/20261210-120000/selfcheck-after/w1-try1/info.txt',
                    'runs/20261210-120000/p000307.txt'
                )) {
                    Check ($listedPaths -contains $mustKeep) ("Get-RunFileList потерял нужный файл: {0}" -f $mustKeep)
                }

                # 2) Publish-RunFiles на большой ветке: запрещаем рекурсивный Get-GhFiles по корневому коммиту (имитация truncated=true).
                $gh = New-GhContext -Repo 'owner/ext' -Token ''
                $seedSha = New-GhCommit -Gh $gh -Parent '' -Changes @([pscustomobject]@{ Path = 'README.md'; Bytes = $utf8.GetBytes('main') }) -Message 'seed'
                Set-GhBranch -Gh $gh -Branch 'main' -Sha $seedSha -Create
                $opSha = New-GhCommit -Gh $gh -Parent '' -Changes @(
                    [pscustomobject]@{ Path = 'operations/op-1/00000-start.json'; Bytes = $utf8.GetBytes('{}') },
                    [pscustomobject]@{ Path = 'runs/20261201-010000/summary.txt'; Bytes = $utf8.GetBytes('Старый прогон') },
                    [pscustomobject]@{ Path = 'runs/latest.txt'; Bytes = $utf8.GetBytes("20261201-010000`n") }
                ) -Message 'seed gate-runs'
                Set-GhBranch -Gh $gh -Branch 'gate-runs' -Sha $opSha -Create

                $script:RealGetGhFilesLarge = (Get-Command Get-GhFiles -CommandType Function).ScriptBlock
                function Get-GhFiles {
                    param($Gh, [string]$Commit)
                    if ($Commit -notlike '*:*') {
                        throw 'GitHub вернул неполное дерево файлов. Сверьте размер и структуру репозитория и передайте разработчику номер коммита для проверки выгрузки.'
                    }
                    & $script:RealGetGhFilesLarge -Gh $Gh -Commit $Commit
                }

                # Новый прогон 20261210-120000 -> должен загрузиться без полного recursive=1 и обновить runs/latest.txt.
                $res1 = Publish-RunFiles -Dir $runDir -Kind 'final' -Repo 'owner/ext' -Branch 'gate-runs' -Token '' -Settings @{}
                Check ($res1.Changed -ge 6) ("ожидалась загрузка файлов прогона, получено Changed={0}" -f $res1.Changed)
                $head1 = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
                $files1 = (Read-GhFakeCommit $gh $head1).Files
                Check ($files1.ContainsKey('runs/20261210-120000/summary.txt')) 'нет summary.txt нового прогона'
                Check ($files1.ContainsKey('runs/20261210-120000/selfcheck-after/w1-try1/info.txt')) 'нет info.txt нового прогона'
                Check (-not $files1.ContainsKey('runs/20261210-120000/selfcheck-before/w1-try1/p000001.txt')) 'в git попал p000001.txt'
                Check (-not $files1.ContainsKey('runs/20261210-120000/selfcheck-after/w2-try1/p000452.txt')) 'в git попал p000452.txt'
                $latest1 = ($utf8.GetString((Get-GhBlob $gh $files1['runs/latest.txt']))).Trim()
                Check ($latest1 -eq '20261210-120000') ("runs/latest.txt: «{0}», ждали 20261210-120000" -f $latest1)

                # Повторная отправка того же прогона без изменений -> Changed = 0 (сравнение по поддереву работает).
                $res2 = Publish-RunFiles -Dir $runDir -Kind 'final' -Repo 'owner/ext' -Branch 'gate-runs' -Token '' -Settings @{}
                Check ($res2.Changed -eq 0) ("повтор без изменений создал коммит: Changed={0}" -f $res2.Changed)

                # Досылка более старого прогона 20261125-090000 -> файлы добавляются, но runs/latest.txt остаётся 20261210-120000.
                $oldDir = Join-Path $sb 'runs\20261125-090000'
                New-Item -ItemType Directory -Path $oldDir -Force | Out-Null
                [IO.File]::WriteAllText((Join-Path $oldDir 'summary.txt'), 'Досылка старого прогона', $utf8Bom)
                $res3 = Publish-RunFiles -Dir $oldDir -Kind 'final' -Repo 'owner/ext' -Branch 'gate-runs' -Token '' -Settings @{}
                Check ($res3.Changed -ge 2) ("старый прогон не выгрузился: Changed={0}" -f $res3.Changed)
                $head3 = (Get-GhHead -Gh $gh -Branch 'gate-runs').Sha
                $files3 = (Read-GhFakeCommit $gh $head3).Files
                Check ($files3.ContainsKey('runs/20261125-090000/summary.txt')) 'нет summary.txt старого прогона'
                $latest3 = ($utf8.GetString((Get-GhBlob $gh $files3['runs/latest.txt']))).Trim()
                Check ($latest3 -eq '20261210-120000') ("досылка старого прогона перетёрла runs/latest.txt на «{0}»" -f $latest3)
            } finally { Remove-Item -Path 'env:CI_FAKE_GITHUB' -ErrorAction SilentlyContinue }
        }
    },
    @{
        Name = 'gate-unittests-exited-retry'
        Text = 'при неожиданном выходе клиента YAxUnit (exited) шаг повторяет запуск один раз; при повторном обрыве сохраняет диагностику yaxunit.log'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config $unitConfig
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            # 1) Первая попытка exited, вторая OK -> прогон GREEN, есть yaxunit.try1.log и два вызова RunUnitTests.
            $rOk = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                absent = @('Тесты')
                unittests = @(@{ exited = $true }, $unitAllOk)
            }
            Check-Common $rOk
            Check-Verdict $rOk 'GREEN' 0
            Check-Step $rOk 'Модульные тесты' 'OK'
            Check ((Get-Calls $rOk @('RunUnitTests=')).Count -eq 2) 'YAxUnit должен быть перезапущен после exited'
            Check (Test-Path -LiteralPath (Join-Path $rOk.RunDir 'unittests\yaxunit.try1.log')) 'не сохранён лог первой попытки yaxunit.try1.log'
            $okStep = Get-Step $rOk 'Модульные тесты'
            Check ($null -ne $okStep -and [string]$okStep.detail -match 'со второй попытки') ("нет пометки о повторе в шаге: {0}" -f $okStep.detail)

            # 2) Обе попытки exited -> FAIL, но report.txt содержит хвост yaxunit.log и диагностику.
            Reset-FakeState $sb
            $rFail = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                unittests = @(@{ exited = $true }, @{ exited = $true })
            }
            Check-Common $rFail
            Check-Verdict $rFail 'RED' 1
            Check-Step $rFail 'Модульные тесты' 'FAIL'
            Check ((Get-Calls $rFail @('RunUnitTests=')).Count -eq 2) 'при повторном exited ожидались 2 попытки'
            $failStep = Get-Step $rFail 'Модульные тесты'
            $reportText = [IO.File]::ReadAllText((Join-Path $rFail.RunDir 'report.txt'), $utf8)
            Check ([string]$failStep.detail -match 'yaxunit\.log') ("в детализации шага нет диагностики yaxunit.log: {0}" -f $failStep.detail)
            Check ($reportText.Contains('Последние строки журнала:') -and $reportText.Contains('Инициализация')) 'в report.txt не попал хвост yaxunit.log'
        }
    },
    @{
        Name = 'gate-timings-unittests-and-selfcheck'
        Text = 'тайминги каждого теста (unittests.timings.txt) и каждого пункта самопроверки до/после (selfcheck-before.timings.txt, selfcheck-after.timings.txt, @@elapsed и timeline.ps1)'
        Run = {
            param($Name)
            # 1) Write-UtTimings из junit.xml с разными длительностями и статусами.
            . (Join-Path $ciRoot 'unittests.ps1')
            $dir = Join-Path $workRoot $Name
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $junit = Join-Path $dir 'junit.xml'
            [System.IO.File]::WriteAllText($junit, ('<?xml version="1.0" encoding="UTF-8"?><testsuites><testsuite classname="ОМ_Пример" context="Сервер" name="ОМ_Пример [Сервер]">' +
                    '<testcase name="Быстрый" classname="ОМ_Пример.Быстрый" context="Сервер" time="0.05"/>' +
                    '<testcase name="Долгий" classname="ОМ_Пример.Долгий" context="Сервер" time="12.345"><failure message="ошибка"/></testcase>' +
                    '<testcase name="Пропущен" classname="ОМ_Пример.Пропущен" context="Сервер" time="1.2"><skipped/></testcase>' +
                    '</testsuite></testsuites>'), $utf8)
            $parsedUt = Read-UtJUnit $junit
            $utTimings = Join-Path $dir 'unittests.timings.txt'
            Write-UtTimings -Results $parsedUt -Path $utTimings
            $utLines = @([System.IO.File]::ReadAllLines($utTimings, $utf8) | Where-Object { $_ })
            Check ($utLines.Count -eq 4) ("строк в unittests.timings.txt: {0}, ждали 4" -f $utLines.Count)
            Check ($utLines[0].TrimStart([char]0xFEFF) -eq "ms`tstatus`tkey") ("неверный заголовок unittests.timings.txt: {0}" -f $utLines[0])
            Check ($utLines[1] -eq "12345`tFAIL`tОМ_Пример.Долгий [Сервер]") ("первый не самый долгий тест: {0}" -f $utLines[1])
            Check ($utLines[2] -eq "1200`tSKIP`tОМ_Пример.Пропущен [Сервер]") ("второй не 1200 мс: {0}" -f $utLines[2])
            Check ($utLines[3] -eq "50`tOK`tОМ_Пример.Быстрый [Сервер]") ("третий не 50 мс: {0}" -f $utLines[3])

            # 2) Полный прогон гейта: самопроверка до и после + модульные тесты.
            $sb = New-Sandbox $Name -Config $unitConfig
            $file = Add-InboxFile $sb $cfeName
            $null = Add-UnitTestSource -Dir (Join-Path $sb 'tests')
            $beforeTasks = @(
                @{ key = 'Окружение/База'; title = 'Проверка окружения'; step = 'Окружение' },
                @{ key = 'Проверка/Документ'; title = 'Проверка документа'; step = 'Проверки документов' }
            )
            $afterTasks = @(
                @{ key = 'Окружение/База'; title = 'Проверка окружения'; step = 'Окружение' },
                @{ key = 'Форма/Расширение'; title = 'Открытие формы'; step = 'Формы расширений' },
                @{ key = 'Обмен/Узел'; title = 'Проверка обмена'; step = 'Обмены' }
            )
            $fake = @{
                absent    = @('Тесты')
                selfcheck = @(@{ tasks = $beforeTasks }, @{ tasks = $afterTasks; fingerprint = 'после' })
                unittests = @($unitAllOk)
            }
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Fake $fake
            Check-Common $r; Check-Verdict $r 'GREEN' 0
            if (-not $r.RunDir) { Check $false 'нет папки прогона'; return }

            $utTxt = Join-Path $r.RunDir 'unittests.txt'
            $utRunTimings = Join-Path $r.RunDir 'unittests.timings.txt'
            Check (Test-Path -LiteralPath $utTxt) 'нет unittests.txt'
            Check (Test-Path -LiteralPath $utRunTimings) 'нет unittests.timings.txt в прогоне'
            $utTxtLines = @([System.IO.File]::ReadAllLines($utTxt, $utf8) | Where-Object { $_ })
            Check ($utTxtLines.Count -eq 2 -and $utTxtLines[0] -match '^OK\t') ("формат эталона unittests.txt изменился: {0}" -f $utTxtLines[0])
            $utRunLines = @([System.IO.File]::ReadAllLines($utRunTimings, $utf8) | Where-Object { $_ })
            Check ($utRunLines.Count -eq 3 -and $utRunLines[1] -match '^\d+\tOK\t') ("в unittests.timings.txt прогона нет всех тестов: {0}" -f ($utRunLines -join ' | '))

            foreach ($pair in @(@{ Label = 'before'; Expected = 2 }, @{ Label = 'after'; Expected = 3 })) {
                $scFile = Join-Path $r.RunDir ("selfcheck-{0}.timings.txt" -f $pair.Label)
                Check (Test-Path -LiteralPath $scFile) ("нет selfcheck-{0}.timings.txt" -f $pair.Label)
                if (Test-Path -LiteralPath $scFile) {
                    $scLines = @([System.IO.File]::ReadAllLines($scFile, $utf8) | Where-Object { $_ })
                    Check ($scLines.Count -eq ($pair.Expected + 1)) ("в selfcheck-{0}.timings.txt строк {1}, ждали {2}" -f $pair.Label, $scLines.Count, ($pair.Expected + 1))
                    Check ($scLines[0].TrimStart([char]0xFEFF) -eq "ms`tworker`tgroup`tkey`ttitle") ("заголовок selfcheck-{0}.timings.txt не тот: {1}" -f $pair.Label, $scLines[0])
                    Check ($scLines[1] -match '^-?\d+\tw\d+\t.+\t.+\t.+$') ("формат строки selfcheck-{0}.timings.txt не тот: {1}" -f $pair.Label, $scLines[1])
                }
            }

            # 3) Частичный junit.xml: шаг красный, но unittests.timings.txt по выполненным тестам всё равно записан.
            Reset-FakeState $sb
            Remove-Item -LiteralPath (Join-Path $sb 'baseline') -Recurse -Force -ErrorAction SilentlyContinue
            $rPartial = Invoke-Script -Sandbox $sb -Arguments '-OnNotGreen Keep' -Fake @{
                unittests = @(@{ cases = @($unitAllOk.cases[0]) })
            }
            Check-Common $rPartial; Check-Verdict $rPartial 'RED' 1
            if ($rPartial.RunDir) {
                $partialTimings = Join-Path $rPartial.RunDir 'unittests.timings.txt'
                Check (Test-Path -LiteralPath $partialTimings) 'при частичном jUnit unittests.timings.txt не записан'
                if (Test-Path -LiteralPath $partialTimings) {
                    $pLines = @([System.IO.File]::ReadAllLines($partialTimings, $utf8) | Where-Object { $_ })
                    Check ($pLines.Count -eq 2 -and $pLines[1] -match '^\d+\tOK\tОМ_Пример\.Сложение') ("содержимое частичного unittests.timings.txt: {0}" -f ($pLines -join ' | '))
                }
            }

            # 4) timeline.ps1: поддержка @@elapsed (точные мс), фоллбэка по @@time и топа модульных тестов.
            $tlRun = Join-Path $sb 'runs\20261205-120000'
            $tlBeforeTry = Join-Path $tlRun 'selfcheck-before\try1'
            $tlAfterW2 = Join-Path $tlRun 'selfcheck-after\w2-try1'
            New-Item -ItemType Directory -Path $tlBeforeTry, $tlAfterW2 -Force | Out-Null
            [System.IO.File]::WriteAllLines((Join-Path $tlRun 'run.log'), [string[]]@(
                    '12:00:00 Старт прогона',
                    '12:01:00 Вердикт: GREEN (60 с)'
                ), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $tlBeforeTry 'p000001.txt'), [string[]]@(
                    '@@piece=1', '@@time=2026-12-05 12:00:01', '@@n=0', '@@key=До/Быстрый', '@@title=Быстрый до', '@@step=ГруппаДо', '@@journal'
                ), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $tlBeforeTry 'p000002.txt'), [string[]]@(
                    '@@piece=2', '@@time=2026-12-05 12:00:02', '@@elapsed=250', '@@n=1', '@@key=До/Фоллбэк', '@@title=Фоллбэк до', '@@step=ГруппаДо', '@@journal'
                ), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $tlBeforeTry 'p000003.txt'), [string[]]@(
                    '@@piece=3', '@@time=2026-12-05 12:00:07', '@@done=1', '@@journal'
                ), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $tlAfterW2 'p000001.txt'), [string[]]@(
                    '@@piece=1', '@@time=2026-12-05 12:00:10', '@@n=0', '@@key=После/Точный', '@@title=Точный после', '@@step=ГруппаПосле', '@@journal'
                ), $utf8Bom)
            [System.IO.File]::WriteAllLines((Join-Path $tlAfterW2 'p000002.txt'), [string[]]@(
                    '@@piece=2', '@@time=2026-12-05 12:00:11', '@@elapsed=3400', '@@done=1', '@@journal'
                ), $utf8Bom)
            Copy-Item -LiteralPath $utTimings -Destination (Join-Path $tlRun 'unittests.timings.txt') -Force

            $tlOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sb 'timeline.ps1') $tlRun -Quiet 2>&1
            Check ($LASTEXITCODE -eq 0) ("timeline.ps1 упал: {0}" -f (@($tlOut) -join ' | '))

            $beforeTl = @([System.IO.File]::ReadAllLines((Join-Path $tlRun 'selfcheck-before.timings.txt'), $utf8) | Where-Object { $_ })
            Check ($beforeTl.Count -eq 3) ("строк в selfcheck-before.timings.txt из timeline: {0}" -f $beforeTl.Count)
            Check ($beforeTl[1] -eq "5000`tw1`tГруппаДо`tДо/Фоллбэк`tФоллбэк до") ("не сработал фоллбэк по @@time: {0}" -f $beforeTl[1])
            Check ($beforeTl[2] -eq "250`tw1`tГруппаДо`tДо/Быстрый`tБыстрый до") ("не применился @@elapsed=250: {0}" -f $beforeTl[2])

            $afterTl = @([System.IO.File]::ReadAllLines((Join-Path $tlRun 'selfcheck-after.timings.txt'), $utf8) | Where-Object { $_ })
            Check ($afterTl.Count -eq 2 -and $afterTl[1] -eq "3400`tw2`tГруппаПосле`tПосле/Точный`tТочный после") ("не применился @@elapsed=3400 для w2: {0}" -f ($afterTl -join ' | '))

            $timelineText = [System.IO.File]::ReadAllText((Join-Path $tlRun 'timeline.txt'), $utf8)
            Check ($timelineText.Contains('Модульные тесты: самые долгие (unittests.timings.txt):') -and $timelineText.Contains('[FAIL] ОМ_Пример.Долгий [Сервер]') -and $timelineText.Contains('(12345 мс)')) 'в timeline.txt не попал топ модульных тестов'
        }
    },
    @{
        Name = 'gate-meta-ib-epf-and-fallback'
        Text = 'meta-ib.ps1: Test-EpfXmlHasUnresolvedRefs, Sync-GateMetaIb (create/up-to-date/update/busy), export/import с фоллбэком и install.ps1 -Unattended без ibcmd'
        Run = {
            param($Name)
            . (Join-Path $ciRoot 'common.ps1')
            . (Join-Path $ciRoot 'meta-ib.ps1')

            $dir = Join-Path $workRoot $Name
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
            New-Item -ItemType Directory -Path $dir -Force | Out-Null

            # 1) Test-EpfXmlHasUnresolvedRefs: TypeId, DataPath с GUID и чистый XML.
            $xmlRoot = Join-Path $dir 'xml-checks'
            New-Item -ItemType Directory -Path (Join-Path $xmlRoot 'bad-typeid\Ext'), (Join-Path $xmlRoot 'bad-dp\Forms\Ф1\Ext'), (Join-Path $xmlRoot 'clean\Forms\Ф1\Ext') -Force | Out-Null
            $badTypeXml = Join-Path $xmlRoot 'bad-typeid.xml'
            [System.IO.File]::WriteAllText($badTypeXml, '<MetaDataObject><DataProcessor><Attributes><Attribute><Type><v8:TypeId>11111111-2222-3333-4444-555566667777</v8:TypeId></Type></Attribute></Attributes></DataProcessor></MetaDataObject>', $utf8Bom)
            [System.IO.File]::WriteAllText((Join-Path $xmlRoot 'bad-typeid\Ext\ObjectModule.bsl'), '// stub', $utf8Bom)
            Check (Test-EpfXmlHasUnresolvedRefs -Path $badTypeXml) 'не обнаружен <v8:TypeId> в корневом XML'
            Check (Test-EpfXmlHasUnresolvedRefs -Path $xmlRoot) 'не обнаружен <v8:TypeId> в каталоге выгрузки'

            $badDpRoot = Join-Path $xmlRoot 'bad-dp'
            [System.IO.File]::WriteAllText((Join-Path $badDpRoot 'Forms\Ф1\Ext\Form.xml'), '<Form><Attributes><Attribute><Type><v8:Type>cfg:CatalogRef.Номенклатура</v8:Type></Type></Attribute></Attributes><Items><InputField><DataPath>0/1:12345678-1234-1234-1234-1234567890ab</DataPath></InputField></Items></Form>', $utf8Bom)
            Check (Test-EpfXmlHasUnresolvedRefs -Path $badDpRoot) 'не обнаружен <DataPath> с UUID во вложенной форме'

            $cleanRoot = Join-Path $xmlRoot 'clean'
            [System.IO.File]::WriteAllText((Join-Path $cleanRoot 'Clean.xml'), '<MetaDataObject><DataProcessor/></MetaDataObject>', $utf8Bom)
            [System.IO.File]::WriteAllText((Join-Path $cleanRoot 'Forms\Ф1\Ext\Form.xml'), '<Form><Attributes><Attribute><Type><v8:Type>cfg:CatalogRef.Номенклатура</v8:Type></Type></Attribute></Attributes><Items><InputField><DataPath>Объект.Номенклатура</DataPath></InputField></Items></Form>', $utf8Bom)
            Check (-not (Test-EpfXmlHasUnresolvedRefs -Path $cleanRoot)) 'ложное срабатывание Test-EpfXmlHasUnresolvedRefs на чистом XML'

            # 2) Sync-GateMetaIb (created -> up-to-date -> updated по версии и по needsRefresh -> busy) и Invoke-IbcmdExportEpf/ImportEpf с моками.
            $root = Join-Path $dir 'gate-root'
            $binDir = Join-Path $root 'bin'
            New-Item -ItemType Directory -Path $root, $binDir -Force | Out-Null
            $fakeV8 = Join-Path $binDir '1cv8.exe'
            $fakeIbcmd = Join-Path $binDir 'ibcmd.exe'
            [System.IO.File]::WriteAllBytes($fakeV8, [byte[]]@(0x4D, 0x5A))
            [System.IO.File]::WriteAllBytes($fakeIbcmd, [byte[]]@(0x4D, 0x5A))

            $origDumpFn = ${function:Invoke-GateDumpMainCf}
            $origIbcmdFn = ${function:Invoke-GateIbcmd}
            try {
                $script:MockMetaState = [pscustomobject]@{
                    DumpCalls  = 0
                    IbcmdCalls = New-Object System.Collections.Generic.List[string]
                    ExportMode = 'clean'
                    ImportMode = 'ok'
                }
                function Invoke-GateDumpMainCf {
                    param([string]$V8Exe, [string[]]$ConnectionArgs, [string]$OutCfPath, [string]$LogPath, [int]$TimeoutSec = 600)
                    $script:MockMetaState.DumpCalls++
                    New-Item -ItemType Directory -Path (Split-Path -Parent $OutCfPath) -Force | Out-Null
                    New-Item -ItemType Directory -Path (Split-Path -Parent $LogPath) -Force | Out-Null
                    [System.IO.File]::WriteAllBytes($OutCfPath, [byte[]]@(1, 2, 3, 4))
                    [System.IO.File]::WriteAllText($LogPath, 'DumpCfg ok', $utf8Bom)
                    return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = 1 }
                }
                function Invoke-GateIbcmd {
                    param([string]$IbcmdExe, [string[]]$Arguments, [int]$TimeoutSec = 300, [string]$LogPath = '')
                    $argsList = @($Arguments)
                    $cmdKey = ($argsList | Select-Object -First 2) -join ' '
                    $script:MockMetaState.IbcmdCalls.Add($cmdKey)
                    if ($cmdKey -eq 'infobase create') {
                        $dbArg = @($argsList | Where-Object { $_ -like '--database-path=*' } | Select-Object -First 1)
                        $dataArg = @($argsList | Where-Object { $_ -like '--data=*' } | Select-Object -First 1)
                        if ($dbArg) {
                            $dbPath = $dbArg.Substring('--database-path='.Length)
                            New-Item -ItemType Directory -Path $dbPath -Force | Out-Null
                            [System.IO.File]::WriteAllBytes((Join-Path $dbPath '1Cv8.1CD'), [byte[]]@(1, 2, 3))
                        }
                        if ($dataArg) {
                            $dPath = $dataArg.Substring('--data='.Length)
                            New-Item -ItemType Directory -Path $dPath -Force | Out-Null
                        }
                        return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = 1; Log = $LogPath; Lines = @('ok'); Text = 'ok' }
                    }
                    if ($cmdKey -eq 'config load') {
                        return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = 1; Log = $LogPath; Lines = @('ok'); Text = 'ok' }
                    }
                    if ($cmdKey -eq 'config export') {
                        $outDir = $argsList[-1]
                        New-Item -ItemType Directory -Path (Join-Path $outDir 'Ext') -Force | Out-Null
                        if ($script:MockMetaState.ExportMode -eq 'unresolved') {
                            [System.IO.File]::WriteAllText((Join-Path $outDir 'FS-0010.xml'), '<MetaDataObject><DataProcessor><Attributes><Attribute><Type><v8:TypeId>aaaa-bbbb</v8:TypeId></Type></Attribute></Attributes></DataProcessor></MetaDataObject>', $utf8Bom)
                        }
                        else {
                            [System.IO.File]::WriteAllText((Join-Path $outDir 'FS-0010.xml'), '<MetaDataObject><DataProcessor><Attributes><Attribute><Type><v8:Type>cfg:CatalogRef.Номенклатура</v8:Type></Type></Attribute></Attributes></DataProcessor></MetaDataObject>', $utf8Bom)
                        }
                        return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = 1; Log = $LogPath; Lines = @('ok'); Text = 'ok' }
                    }
                    if ($cmdKey -eq 'config import') {
                        $outArg = @($argsList | Where-Object { $_ -like '--out=*' } | Select-Object -First 1)
                        $outFile = if ($outArg) { $outArg.Substring('--out='.Length) } else { '' }
                        if ($script:MockMetaState.ImportMode -eq 'unknown') {
                            $err = 'Ошибка при загрузке из XML: Неизвестное имя типа - DocumentRef.АГБ_ЦеныПоставщиков'
                            return [pscustomobject]@{ ExitCode = 1; TimedOut = $false; Seconds = 1; Log = $LogPath; Lines = @($err); Text = $err }
                        }
                        if ($outFile) {
                            New-Item -ItemType Directory -Path (Split-Path -Parent $outFile) -Force | Out-Null
                            [System.IO.File]::WriteAllBytes($outFile, [byte[]]@(0x50, 0x4B, 0x03, 0x04))
                        }
                        return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Seconds = 1; Log = $LogPath; Lines = @('ok'); Text = 'ok' }
                    }
                    throw "unexpected ibcmd call: $cmdKey"
                }

                $s1 = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.10'
                Check ($s1.Ready -and $s1.Action -eq 'created') ("ожидался created, получено: {0}/{1}" -f $s1.Ready, $s1.Action)
                Check ($script:MockMetaState.DumpCalls -eq 1) 'ожидался 1 DumpCfg при создании'
                $st1 = Read-GateMetaIbState $root
                Check ($st1.configVersion -eq '2.5.17.10' -and -not $st1.needsRefresh) 'состояние после create неверное'

                $s2 = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.10'
                Check ($s2.Ready -and $s2.Action -eq 'up-to-date') ("ожидался up-to-date, получено: {0}/{1}" -f $s2.Ready, $s2.Action)
                Check ($script:MockMetaState.DumpCalls -eq 1) 'повторный вызов той же версии не должен пересобирать базу'

                $s3 = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.11'
                Check ($s3.Ready -and $s3.Action -eq 'updated') ("ожидался updated по смене версии, получено: {0}" -f $s3.Action)
                Check ($script:MockMetaState.DumpCalls -eq 2) 'при смене версии должен обновиться DumpCfg'

                Set-GateMetaIbNeedsRefresh -RootDir $root -Reason 'test'
                Check ((Read-GateMetaIbState $root).needsRefresh) 'не выставился needsRefresh'
                $s4 = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.11'
                Check ($s4.Ready -and $s4.Action -eq 'updated') ("ожидался updated по needsRefresh, получено: {0}" -f $s4.Action)
                Check (-not (Read-GateMetaIbState $root).needsRefresh) 'после updated флаг needsRefresh должен сброситься'

                # Export clean + unresolved fallback
                $epfStub = Join-Path $dir 'sample.epf'
                [System.IO.File]::WriteAllBytes($epfStub, [byte[]]@(1, 2, 3))
                $expDir1 = Join-Path $dir 'exp-clean'
                $ex1 = Invoke-IbcmdExportEpf -RootDir $root -V8Exe $fakeV8 -File $epfStub -OutDir $expDir1 -LogPath (Join-Path $dir 'exp1.log')
                Check ($ex1.Ok -and -not $ex1.NeedsFallback -and -not $ex1.UnresolvedRefs) 'чистая выгрузка через ibcmd должна проходить'

                $script:MockMetaState.ExportMode = 'unresolved'
                $expDir2 = Join-Path $dir 'exp-bad'
                $ex2 = Invoke-IbcmdExportEpf -RootDir $root -V8Exe $fakeV8 -File $epfStub -OutDir $expDir2 -LogPath (Join-Path $dir 'exp2.log')
                Check (-not $ex2.Ok -and $ex2.NeedsFallback -and $ex2.UnresolvedRefs -and $ex2.NeedsSync) 'unresolved-refs в export не переключил на фоллбэк'
                Check ((Read-GateMetaIbState $root).needsRefresh) 'unresolved-refs должен взводить needsRefresh'
                Check (@(Get-ChildItem -LiteralPath $expDir2 -Force -ErrorAction SilentlyContinue).Count -eq 0) 'после unresolved-refs каталог выгрузки должен очищаться'

                # Сбрасываем needsRefresh (+ очистка осиротевших .stage-*/.old-db-*) и проверяем Import: ok -> unknown -> busy.
                $orphanBase = (Get-GateMetaIbPaths $root).BaseDir
                $orphanStage = Join-Path $orphanBase '.stage-deadbeef'
                $orphanOld = Join-Path $orphanBase '.old-db-12345678'
                New-Item -ItemType Directory -Path $orphanStage, $orphanOld -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $orphanStage 'leftover.txt'), 'stale', $utf8Bom)
                $sOrphan = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.11' -Force
                Check ($sOrphan.Ready -and $sOrphan.Action -eq 'updated') ("при -Force со stage ожидался updated: {0}" -f $sOrphan.Action)
                Check (-not (Test-Path -LiteralPath $orphanStage) -and -not (Test-Path -LiteralPath $orphanOld)) 'Sync-GateMetaIb не очистил осиротевшие каталоги .stage-*/.old-db-*'
                Check (Test-Path -LiteralPath ((Get-GateMetaIbPaths $root).DbFile)) 'после очистки сирот пропал актуальный 1Cv8.1CD'
                $srcXml = Join-Path $cleanRoot 'Clean.xml'
                $outEpfOk = Join-Path $dir 'built-ok.epf'
                $im1 = Invoke-IbcmdImportEpf -RootDir $root -V8Exe $fakeV8 -XmlPath $srcXml -OutFile $outEpfOk -LogPath (Join-Path $dir 'imp1.log')
                Check ($im1.Ok -and -not $im1.NeedsFallback -and (Test-Path -LiteralPath $outEpfOk)) 'чистая сборка через ibcmd должна создавать epf'

                $script:MockMetaState.ImportMode = 'unknown'
                $outEpfBad = Join-Path $dir 'built-bad.epf'
                $im2 = Invoke-IbcmdImportEpf -RootDir $root -V8Exe $fakeV8 -XmlPath $srcXml -OutFile $outEpfBad -LogPath (Join-Path $dir 'imp2.log')
                Check (-not $im2.Ok -and $im2.NeedsFallback -and $im2.UnknownType -and $im2.NeedsSync -and -not (Test-Path -LiteralPath $outEpfBad)) 'UnknownType при сборке не отдал фоллбэк'
                Check ((Read-GateMetaIbState $root).needsRefresh) 'UnknownType должен взводить needsRefresh'

                # Сбросим needsRefresh и проверим блокировку lock-файла (busy).
                $null = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.11' -Force
                $mPaths = Get-GateMetaIbPaths $root
                $lockStream = [System.IO.File]::Open($mPaths.LockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                try {
                    $sBusy = Sync-GateMetaIb -RootDir $root -V8Exe $fakeV8 -ConnectionArgs @('/F"stub"') -ConfigVersion '2.5.17.11' -Force
                    Check (-not $sBusy.Ready -and $sBusy.Action -eq 'busy') ("ожидался busy под lock, получено: {0}" -f $sBusy.Action)
                    $script:MockMetaState.ImportMode = 'ok'
                    $imBusy = Invoke-IbcmdImportEpf -RootDir $root -V8Exe $fakeV8 -XmlPath $srcXml -OutFile (Join-Path $dir 'built-busy.epf') -LogPath (Join-Path $dir 'imp3.log')
                    Check (-not $imBusy.Ok -and $imBusy.Reason -eq 'busy' -and $imBusy.NeedsFallback -and -not $imBusy.NeedsSync) ("ожидался busy фоллбэк при сборке, получено: {0}" -f $imBusy.Reason)
                }
                finally {
                    $lockStream.Dispose()
                }
            }
            finally {
                Set-Item -Path 'function:Invoke-GateDumpMainCf' -Value $origDumpFn
                Set-Item -Path 'function:Invoke-GateIbcmd' -Value $origIbcmdFn
            }

            # 3) install.ps1 -Unattended без ibcmd.exe завершается чисто.
            $repoRoot = Split-Path -Parent $ciRoot
            $srcInstall = Join-Path $repoRoot 'install.ps1'
            if (Test-Path -LiteralPath $srcInstall -PathType Leaf) {
                $bundle = Join-Path $dir 'bundle'
                $bundleCi = Join-Path $bundle 'ci'
                $instTarget = Join-Path $dir 'installed'
                New-Item -ItemType Directory -Path $bundleCi -Force | Out-Null
                [System.IO.File]::Copy($srcInstall, (Join-Path $bundle 'install.ps1'), $true)
                foreach ($f in @('common.ps1', 'meta-ib.ps1', 'run.ps1', 'deploy.ps1', 'check.ps1', 'config.example.psd1')) {
                    if (Test-Path -LiteralPath (Join-Path $ciRoot $f) -PathType Leaf) {
                        [System.IO.File]::Copy((Join-Path $ciRoot $f), (Join-Path $bundleCi $f), $true)
                    }
                }
                $origUserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
                try {
                    $keepIbDir = Join-Path $instTarget '1c-ibcmd\bin'
                    New-Item -ItemType Directory -Path $keepIbDir -Force | Out-Null
                    $keepIbExe = Join-Path $keepIbDir 'ibcmd.exe'
                    [System.IO.File]::WriteAllBytes($keepIbExe, [byte[]]@(0x4D, 0x5A))
                    $instOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $bundle 'install.ps1') -Target $instTarget -Unattended 2>&1
                    Check ($LASTEXITCODE -eq 0) ("install.ps1 -Unattended без ibcmd упал (код {0}): {1}" -f $LASTEXITCODE, (@($instOut) -join ' | '))
                    Check (Test-Path -LiteralPath (Join-Path $instTarget 'meta-ib.ps1') -PathType Leaf) 'install.ps1 не скопировал meta-ib.ps1'
                    Check (Test-Path -LiteralPath $keepIbExe -PathType Leaf) 'install.ps1 затёр пользовательский 1c-ibcmd\bin\ibcmd.exe'
                }
                finally {
                    try { [Environment]::SetEnvironmentVariable('Path', $origUserPath, 'User') } catch { }
                }
            }

            # 4) Get-GateIbcmdPath: явный путь, поиск в соседних версиях того же major.minor (сортировка как [version]).
            $searchRoot = Join-Path $dir '1cv8'
            $bin2130 = Join-Path $searchRoot '8.3.27.2130\bin'
            $bin999  = Join-Path $searchRoot '8.3.27.999\bin'
            $bin2140 = Join-Path $searchRoot '8.3.27.2140\bin'
            $binOther = Join-Path $searchRoot '8.3.26.9999\bin'
            New-Item -ItemType Directory -Path $bin2130, $bin999, $bin2140, $binOther -Force | Out-Null
            $v8NoIb = Join-Path $bin2130 '1cv8.exe'
            [System.IO.File]::WriteAllBytes($v8NoIb, [byte[]]@(0x4D, 0x5A))
            foreach ($b in @($bin999, $bin2140, $binOther)) {
                [System.IO.File]::WriteAllBytes((Join-Path $b 'ibcmd.exe'), [byte[]]@(0x4D, 0x5A))
            }
            $foundBest = Get-GateIbcmdPath -V8Exe $v8NoIb -ExplicitPath '1c-ibcmd\bin\ibcmd.exe' -RootDir $dir
            Check ($foundBest -and (Test-Path -LiteralPath $foundBest -PathType Leaf) -and $foundBest.EndsWith('\gate-meta-ib-epf-and-fallback\1cv8\8.3.27.2140\bin\ibcmd.exe', [StringComparison]::OrdinalIgnoreCase)) ("ожидался ibcmd из 8.3.27.2140, получено: {0}" -f $foundBest)
            $explicitExe = Join-Path $dir 'custom-ibcmd.exe'
            [System.IO.File]::WriteAllBytes($explicitExe, [byte[]]@(0x4D, 0x5A))
            $foundExp = Get-GateIbcmdPath -V8Exe $v8NoIb -ExplicitPath $explicitExe
            Check ($foundExp -eq $explicitExe) ("ExplicitPath не сработал: {0}" -f $foundExp)

            # 5) Портативный ci\1c-ibcmd\bin\ibcmd.exe внутри RootDir (по умолчанию и с пустым ExplicitPath).
            $portableRoot = Join-Path $dir 'portable-ci'
            $portableBin = Join-Path $portableRoot '1c-ibcmd\bin'
            New-Item -ItemType Directory -Path $portableBin -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $portableBin 'ibcmd.exe'), [byte[]]@(0x4D, 0x5A))
            $foundRel = Get-GateIbcmdPath -V8Exe $v8NoIb -ExplicitPath '1c-ibcmd\bin\ibcmd.exe' -RootDir $portableRoot
            Check ($foundRel -and (Test-Path -LiteralPath $foundRel -PathType Leaf) -and $foundRel.EndsWith('\portable-ci\1c-ibcmd\bin\ibcmd.exe', [StringComparison]::OrdinalIgnoreCase)) ("относительный 1c-ibcmd\bin\ibcmd.exe не найден: {0}" -f $foundRel)
            $foundRoot = Get-GateIbcmdPath -V8Exe $v8NoIb -RootDir $portableRoot
            Check ($foundRoot -and (Test-Path -LiteralPath $foundRoot -PathType Leaf) -and $foundRoot.EndsWith('\portable-ci\1c-ibcmd\bin\ibcmd.exe', [StringComparison]::OrdinalIgnoreCase)) ("автопоиск 1c-ibcmd\bin\ibcmd.exe в RootDir не сработал: {0}" -f $foundRoot)
        }
    },
    @{
        Name = 'git-dump-comparison-bsl-bom-and-help'
        Text = 'UTF-8 BOM и CRLF в .bsl, а также форматирование тегов/BOM/CRLF в Ext/Help/*.html не создают ложный PR, а отличия содержимого ловятся'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit

            $extMod = 'CommonModules/Помощник/Ext/Module.bsl'
            $extHelp = 'DataProcessors/Панель/Ext/Help/ru.html'
            $epfHelp = 'processings/Печать/Печать/Ext/Help/ru.html'
            $bslSrc = "Процедура Привет()`n`tВозврат 1;`nКонецПроцедуры`n"
            $htmlSrc = "<!DOCTYPE html><html><head></head><body>`r`n<h2>Заголовок</h2>`r`n<p><b>Первое</b> <b>второе</b></p>`r`n<pre><b>a</b>`r`n<b>b</b></pre>`r`n<ul>`r`n  <li>Пункт 1</li>`r`n  <li>Пункт 2</li>`r`n</ul>`r`n</body></html>`r`n"
            $head = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=('extensions/Адаптация/' + $extMod); Bytes=$utf8.GetBytes($bslSrc)},
                [pscustomobject]@{Path=('extensions/Адаптация/' + $extHelp); Bytes=$utf8.GetBytes($htmlSrc)},
                [pscustomobject]@{Path=$epfHelp; Bytes=$utf8.GetBytes($htmlSrc)}) -Message 'Модуль без BOM и справка ru.html'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state = Read-GitStateFile $sb
            $state.commit = $head
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)

            # Конфигуратор 1С при выгрузке добавляет BOM и CRLF (fake1c сам пишет BOM и заменяет LF->CRLF) и склеивает блочные теги в ru.html.
            $dumps['Адаптация'][$extMod] = $bslSrc
            $htmlDump = $htmlSrc.Replace("`r`n", "`n").Replace("<ul>`n  <li>", '<ul><li>').Replace("</ul>`n</body>", '</ul></body>').Replace("</h2>`n<p>", '</h2><p>')
            $dumps['Адаптация'][$extHelp] = $htmlDump
            $work = Join-Path $sb 'git/ext/work'
            $cacheHelp = Join-Path $work $epfHelp
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheHelp))
            [IO.File]::WriteAllText($cacheHelp, $htmlDump, $utf8Bom)

            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'BOM в .bsl или переформатированный ru.html вызвали ложный PR или перезагрузку'
            $exp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com
            Check ($exp.ExitCode -eq 0 -and ($exp.Output -match 'выгружать нечего')) 'ручная выгрузка посчитала BOM в .bsl или ru.html правкой'

            # Контроль: реальная правка .bsl, текста ru.html, пробела между строчными тегами и перевода строки внутри <pre> обязаны попасть в PR.
            $dumps['Адаптация'][$extMod] = $bslSrc.Replace('Возврат 1;', 'Возврат 2;')
            $realBsl = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realBsl.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realBsl.Output -match 'Помощник/Ext/Module\.bsl')) 'правка текста .bsl с BOM была пропущена'

            $dumps['Адаптация'][$extMod] = $bslSrc
            $state = Read-GitStateFile $sb; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $dumps['Адаптация'][$extHelp] = $htmlDump.Replace('Пункт 2', 'Пункт 3')
            $realHtml = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realHtml.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realHtml.Output -match 'ru\.html')) 'правка текста внутри ru.html была пропущена'

            $state = Read-GitStateFile $sb; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $dumps['Адаптация'][$extHelp] = $htmlDump.Replace('<b>Первое</b> <b>второе</b>', '<b>Первое</b><b>второе</b>')
            $inlineSpace = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($inlineSpace.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($inlineSpace.Output -match 'ru\.html')) 'удаление пробела между строчными HTML-тегами было пропущено'

            $state = Read-GitStateFile $sb; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            $dumps['Адаптация'][$extHelp] = $htmlDump.Replace("<pre><b>a</b>`n<b>b</b></pre>", '<pre><b>a</b><b>b</b></pre>')
            $preNewline = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($preNewline.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($preNewline.Output -match 'ru\.html')) 'удаление перевода строки внутри <pre> было пропущено'
        }
    },
    @{
        Name = 'git-dump-comparison-schema-and-form-noise'
        Text = 'СКД (QuickAccess у SettingsParameterValue, порядок totalField/calculatedField и filter/dataParameters) и пустые ExtendedTooltip в Form.xml не создают ложный PR, а значимые правки ловятся'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit

            $epfForm = 'processings/Печать/Печать/Forms/Форма/Ext/Form.xml'
            $epfTemplate = 'processings/Печать/Печать/Templates/Схема/Ext/Template.xml'
            $formSrc = @'
<?xml version="1.0" encoding="UTF-8"?>
<Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core">
	<ChildItems>
		<CommandBar name="ПанельКампании" id="83">
			<ChildItems>
				<Button name="КнопкаСтарт" id="84"/>
			</ChildItems>
		</CommandBar>
	</ChildItems>
</Form>
'@
            $formDump = @'
<?xml version="1.0" encoding="UTF-8"?>
<Form xmlns="http://v8.1c.ru/8.3/xcf/logform" xmlns:v8="http://v8.1c.ru/8.1/data/core">
	<ChildItems>
		<CommandBar name="ПанельКампании" id="83">
			<ExtendedTooltip name="ПанельКампанииРасширеннаяПодсказка" id="154"/>
			<ChildItems>
				<Button name="КнопкаСтарт" id="84"/>
			</ChildItems>
		</CommandBar>
	</ChildItems>
</Form>
'@
            $schemaSrc = @'
<?xml version="1.0" encoding="UTF-8"?>
<DataCompositionSchema xmlns="http://v8.1c.ru/8.1/data-composition-system/schema" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:dcsset="http://v8.1c.ru/8.1/data-composition-system/settings" xmlns:dcscor="http://v8.1c.ru/8.1/data-composition-system/core" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
	<totalField>
		<dataPath>Итог1</dataPath>
		<expression>Сумма(Количество)</expression>
	</totalField>
	<calculatedField>
		<dataPath>Итог1</dataPath>
		<expression>Количество</expression>
	</calculatedField>
	<settingsVariant>
		<dcsset:settings>
			<dcsset:dataParameters>
				<dcscor:item xsi:type="dcsset:SettingsParameterValue">
					<dcscor:parameter>Период</dcscor:parameter>
					<dcscor:value xsi:type="xs:decimal">7</dcscor:value>
					<dcsset:viewMode>QuickAccess</dcsset:viewMode>
					<dcsset:userSettingID>a33e847b-5286-49f0-9eff-9b9a13ccbbcf</dcsset:userSettingID>
				</dcscor:item>
			</dcsset:dataParameters>
			<dcsset:filter>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Активен</dcsset:left>
					<dcsset:comparisonType>Equal</dcsset:comparisonType>
					<dcsset:right xsi:type="xs:boolean">true</dcsset:right>
					<dcsset:viewMode>QuickAccess</dcsset:viewMode>
					<dcsset:userSettingID>05df73bb-d787-46ba-a13e-46f6584bad2a</dcsset:userSettingID>
				</dcsset:item>
			</dcsset:filter>
		</dcsset:settings>
	</settingsVariant>
</DataCompositionSchema>
'@
            $schemaDump = @'
<?xml version="1.0" encoding="UTF-8"?>
<DataCompositionSchema xmlns="http://v8.1c.ru/8.1/data-composition-system/schema" xmlns:v8="http://v8.1c.ru/8.1/data/core" xmlns:dcsset="http://v8.1c.ru/8.1/data-composition-system/settings" xmlns:dcscor="http://v8.1c.ru/8.1/data-composition-system/core" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
	<calculatedField>
		<dataPath>Итог1</dataPath>
		<expression>Количество</expression>
	</calculatedField>
	<totalField>
		<dataPath>Итог1</dataPath>
		<expression>Сумма(Количество)</expression>
	</totalField>
	<settingsVariant>
		<dcsset:settings>
			<dcsset:filter>
				<dcsset:item xsi:type="dcsset:FilterItemComparison">
					<dcsset:left xsi:type="dcscor:Field">Активен</dcsset:left>
					<dcsset:comparisonType>Equal</dcsset:comparisonType>
					<dcsset:right xsi:type="xs:boolean">true</dcsset:right>
					<dcsset:userSettingID>05df73bb-d787-46ba-a13e-46f6584bad2a</dcsset:userSettingID>
				</dcsset:item>
			</dcsset:filter>
			<dcsset:dataParameters>
				<dcscor:item xsi:type="dcsset:SettingsParameterValue">
					<dcscor:parameter>Период</dcscor:parameter>
					<dcscor:value xsi:type="xs:decimal">7</dcscor:value>
					<dcsset:userSettingID>a33e847b-5286-49f0-9eff-9b9a13ccbbcf</dcsset:userSettingID>
				</dcscor:item>
			</dcsset:dataParameters>
		</dcsset:settings>
	</settingsVariant>
</DataCompositionSchema>
'@
            $head = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=$epfForm; Bytes=$utf8.GetBytes($formSrc)},
                [pscustomobject]@{Path=$epfTemplate; Bytes=$utf8.GetBytes($schemaSrc)}) -Message 'Форма и СКД исходник'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state = Read-GitStateFile $sb
            $state.commit = $head
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $work = Join-Path $sb 'git/ext/work'
            $cacheForm = Join-Path $work $epfForm
            $cacheSchema = Join-Path $work $epfTemplate
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheForm))
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheSchema))
            [IO.File]::WriteAllText($cacheForm, $formDump, $utf8Bom)
            [IO.File]::WriteAllText($cacheSchema, $schemaDump, $utf8Bom)

            $same = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($same.ExitCode -eq 0 -and ($same.Output -match 'загружать нечего')) 'шум СКД/ExtendedTooltip вызвал ложный PR или перезагрузку'

            # Контроль: непустой ExtendedTooltip (с <Title>) и правка параметра СКД обязаны попасть в PR.
            [IO.File]::WriteAllText($cacheForm, $formDump.Replace('<ExtendedTooltip name="ПанельКампанииРасширеннаяПодсказка" id="154"/>', '<ExtendedTooltip name="ПанельКампанииРасширеннаяПодсказка" id="154"><Title><v8:item><v8:lang>ru</v8:lang><v8:content>Подсказка</v8:content></v8:item></Title></ExtendedTooltip>'), $utf8Bom)
            $realTooltip = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realTooltip.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realTooltip.Output -match 'Form\.xml')) 'непустой ExtendedTooltip был пропущен'

            [IO.File]::WriteAllText($cacheForm, $formDump, $utf8Bom)
            $state = Read-GitStateFile $sb; $state.pendingBranch = ''; $state.pendingCommit = ''; $state.pendingUrl = ''; $state.pendingNumber = 0
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state -Depth 6), $utf8Bom)
            [IO.File]::WriteAllText($cacheSchema, $schemaDump.Replace('<dcscor:value xsi:type="xs:decimal">7</dcscor:value>', '<dcscor:value xsi:type="xs:decimal">14</dcscor:value>'), $utf8Bom)
            $realParam = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realParam.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realParam.Output -match 'Template\.xml')) 'правка значения параметра СКД была пропущена'
        }
    },
    @{
        Name = 'git-sync-loaded-from-runs-and-stop'
        Text = 'Гейт восстанавливает квитанции loadedExtensions/loadedProcessings из verdict.json незакрытого прогона (вкл. fileHash из registeredCard) и сохраняет квитанции до остановки по Test-UiStop, но игнорирует откаченные прогоны и ловит ручную правку'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $procV1 = New-PrintProcessing '1' $printOld
            $procV2 = New-PrintProcessing '2' $printNew
            $com = New-ComState -TempHash 'HashExtV1==' -TempProcessings @($procV1)
            $dumps = New-GitDumps
            $extMod = 'CommonModules/АГБ_Общий/Ext/Module.bsl'
            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit

            $epfModule = 'processings/Печать/Печать/Ext/ObjectModule.bsl'
            $epfHelp = 'processings/Печать/Печать/Ext/Help/ru.html'
            $v2Commit = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=('extensions/Адаптация/' + $extMod); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + 'Процедура V2() КонецПроцедуры')},
                [pscustomobject]@{Path=$epfModule; Bytes=$utf8.GetBytes($printNew)},
                [pscustomobject]@{Path=$epfHelp; Bytes=$utf8.GetBytes("<html><body><p>Справка</p></body></html>")}) -Message 'v2 в main'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $v2Commit

            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            $v2Hash = -join @($sha256.ComputeHash($utf8.GetBytes($procV2.content)) | ForEach-Object { $_.ToString('x2') })
            $sha256.Dispose()
            $manifestArr = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString((Get-GhBlob -Gh $gh -Sha (Get-GhFiles -Gh $gh -Commit $base)['processings/manifest.json'])).TrimStart([char]0xFEFF))
            $procRef = [string]$manifestArr[0].ref

            # Сценарий 1: прогон в runs/ оборвался на вопросе оператору (kitDecision='', loadedSha256='', есть registeredCard и checkedState.extensions.hash).
            $runId = '20261209-044444'
            $runDir = Join-Path $sb ('runs\' + $runId)
            New-Item -ItemType Directory -Path $runDir -Force | Out-Null
            $regCard = @{ objectName = 'Печать'; title = 'Печать актов'; kind = 'Печатная форма'; use = 'Используется'; safeMode = $false; deleted = $false; version = '2'; targets = @(); fileHash = ('sha256:' + $v2Hash); folder = 'Печать'; ref = $procRef } | ConvertTo-Json -Compress
            $verdictObj = @{
                runId = $runId; baseKey = 'erp_temp_test'; verdict = 'YELLOW'; kitSource = ('git owner/ext@' + $v2Commit); kitDecision = ''
                kitItems = @(@{ name = 'Адаптация'; loaded = $true; touched = $true })
                kitProcessings = @(@{ name = 'Печать'; folder = 'Печать'; ref = $procRef; newVersion = '2'; loaded = $true; touched = $true; loadedSha256 = ''; registeredCard = $regCard })
                checkedState = @{ ok = $true; extensions = @{ 'Адаптация' = @{ version = '2'; hash = 'HashExtV2==' } } }
            }
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), (ConvertTo-Json -InputObject $verdictObj -Depth 8), $utf8Bom)

            # В temp стоят именно эти загруженные объекты: для расширения с нормализуемым отличием (без поддельного dumpSha256), для обработки с неизвестным шумом (по sha256 из registeredCard), а state.json застрял на base.
            $comV2 = New-ComState -TempHash 'HashExtV2==' -TempProcessings @($procV2)
            $dumpsV2 = New-GitDumps -Adapt 'Процедура V2() КонецПроцедуры'
            $work = Join-Path $sb 'git/ext/work'
            $cacheMod = Join-Path $work $epfModule
            $cacheHelp = Join-Path $work $epfHelp
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cacheHelp))
            [IO.File]::WriteAllText($cacheMod, $printNew + "`n// шум", $utf8)
            [IO.File]::WriteAllText($cacheHelp, '<html><body><p>Шум</p></body></html>', $utf8Bom)
            $sha256b = [System.Security.Cryptography.SHA256]::Create()
            $v2BitHash = [System.BitConverter]::ToString($sha256b.ComputeHash($utf8.GetBytes($procV2.content)))
            $sha256b.Dispose()
            [IO.File]::WriteAllText((Join-Path $work 'processings.cache.json'), (ConvertTo-Json @{ 'Печать' = ($v2BitHash + '|' + (Join-Path (Join-Path $sb 'bin') '1cv8.exe')) }), $utf8Bom)

            $st = Read-GitStateFile $sb
            $st.commit = $base; $st.pendingBranch = ''; $st.pendingCommit = ''; $st.pendingUrl = ''; $st.pendingNumber = 0
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), (ConvertTo-Json $st -Depth 6), $utf8Bom)

            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $imp = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumpsV2} -Com $comV2
            Check-DeployCommon $imp -LocksExpected $false
            $stAfter = Read-GitStateFile $sb
            Check ($imp.ExitCode -eq 0 -and ($imp.Output -match 'загружать нечего') -and -not $stAfter.pendingCommit -and $stAfter.commit -eq $v2Commit) 'квитанции из runs/*/verdict.json не восстановились и возник ложный PR'

            # Контроль: правка по Ctrl+S без F7 (HashSum прежний HashExtV2==, но dumpSha256 не подставлялся) и при смене HashSum обязаны попасть в PR.
            $dumpsCtrlS = New-GitDumps -Adapt 'Процедура ПравкаCtrlS() КонецПроцедуры'
            $driftCtrlS = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumpsCtrlS} -Com $comV2
            Check ($driftCtrlS.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($driftCtrlS.Output -match 'АГБ_Общий')) 'восстановленная квитанция скрыла правку Ctrl+S без F7 при прежнем HashSum'

            $stBeforeManual = Read-GitStateFile $sb; $stBeforeManual.pendingBranch = ''; $stBeforeManual.pendingCommit = ''; $stBeforeManual.pendingUrl = ''; $stBeforeManual.pendingNumber = 0
            [IO.File]::WriteAllText((Join-Path $sb 'git/ext/state.json'), (ConvertTo-Json $stBeforeManual -Depth 6), $utf8Bom)
            $comManual = New-ComState -TempHash 'HashExtManual==' -TempProcessings @($procV2)
            $dumpsManual = New-GitDumps -Adapt 'Процедура РучнаяПравка() КонецПроцедуры'
            $drift = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumpsManual} -Com $comManual
            Check ($drift.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($drift.Output -match 'АГБ_Общий')) 'при смене HashSum квитанция скрыла реальную правку'

            # Сценарий 2: откаченный прогон (rollback_*.log) не должен восстанавливать квитанции.
            $sbRb = New-GitSandbox ($Name + '-rb')
            $ghRb = Get-FakeGh $sbRb
            $bootRb = Invoke-Script -Sandbox $sbRb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $bootRb -LocksExpected $false
            $baseRb = (Read-GitStateFile $sbRb).pendingCommit
            $v2Rb = New-GhCommit -Gh $ghRb -Parent $baseRb -Changes @([pscustomobject]@{Path=('extensions/Адаптация/' + $extMod); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + 'Процедура V2() КонецПроцедуры')}) -Message 'v2'
            Set-GhBranch -Gh $ghRb -Branch 'main' -Sha $v2Rb
            $rbDir = Join-Path $sbRb 'runs\20261209-050000'
            New-Item -ItemType Directory -Path $rbDir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $rbDir 'rollback_1.log'), 'rollback', $utf8Bom)
            $verdictRb = @{ runId = '20261209-050000'; baseKey = 'erp_temp_test'; verdict = 'RED'; kitSource = ('git owner/ext@' + $v2Rb); kitDecision = ''; kitItems = @(@{ name = 'Адаптация'; loaded = $true; touched = $true }); kitProcessings = @(); checkedState = @{ ok = $true; extensions = @{ 'Адаптация' = @{ hash = 'HashExtV2==' } } } }
            [IO.File]::WriteAllText((Join-Path $rbDir 'verdict.json'), (ConvertTo-Json -InputObject $verdictRb -Depth 8), $utf8Bom)
            $stRb = Read-GitStateFile $sbRb; $stRb.commit = $baseRb; $stRb.pendingBranch = ''; $stRb.pendingCommit = ''; $stRb.pendingUrl = ''; $stRb.pendingNumber = 0
            [IO.File]::WriteAllText((Join-Path $sbRb 'git/ext/state.json'), (ConvertTo-Json $stRb -Depth 6), $utf8Bom)
            $driftRb = Invoke-Script -Sandbox $sbRb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumpsV2} -Com $comV2
            Check ($driftRb.ExitCode -eq 0 -and (Read-GitStateFile $sbRb).pendingCommit) 'откаченный прогон с rollback_1.log ошибочно восстановил квитанцию'

            # Сценарий 3: если оператор нажал «Стоп» пока дочерний run.ps1 уже завершил загрузку без отката, квитанции успевают сохраниться до Test-UiStop.
            $sbStop = New-GitSandbox ($Name + '-stop')
            $ghStop = Get-FakeGh $sbStop
            $bootStop = Invoke-Script -Sandbox $sbStop -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $bootStop -LocksExpected $false
            $baseStop = (Read-GitStateFile $sbStop).pendingCommit
            $v2Stop = New-GhCommit -Gh $ghStop -Parent $baseStop -Changes @([pscustomobject]@{Path=('extensions/Адаптация/' + $extMod); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + 'Процедура V2() КонецПроцедуры')}) -Message 'v2-stop'
            Set-GhBranch -Gh $ghStop -Branch 'main' -Sha $v2Stop
            $stStopInit = Read-GitStateFile $sbStop
            $stStopInit.commit = $baseStop; $stStopInit.pendingBranch = ''; $stStopInit.pendingCommit = ''; $stStopInit.pendingUrl = ''; $stStopInit.pendingNumber = 0
            [IO.File]::WriteAllText((Join-Path $sbStop 'git/ext/state.json'), (ConvertTo-Json $stStopInit -Depth 6), $utf8Bom)
            $stopRunStub = @'
param([string]$Kit = '', [string]$GitCardWatchFile = '', [string]$KitSource = '', [string]$KitBranch = '', [string]$ActionsDir = '', [string]$Config = '', [string]$UiChannel = '', [string]$OnNotGreen = '', [string]$OnSessions = '')
$dir = Join-Path $PSScriptRoot ('runs\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$items = @(@{ name = 'Адаптация'; loadTried = $true; touched = $true; loaded = $true })
$checked = @{ ok = $true; extensions = @{ 'Адаптация' = @{ version = '2'; hash = 'HashExtV2==' } }; processings = @{} }
$verdict = @{ baseKey = 'erp_temp_test'; verdict = 'GREEN'; runId = (Split-Path -Leaf $dir); kitDecision = ''; kitItems = $items; kitProcessings = @(); checkedState = $checked }
[IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), (ConvertTo-Json -InputObject $verdict -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
if ($UiChannel) {
    $stopFile = Join-Path $UiChannel 'stop'
    if (-not (Test-Path -LiteralPath $stopFile)) { [IO.File]::WriteAllText($stopFile, 'stop', (New-Object System.Text.UTF8Encoding($false))) }
}
exit 0
'@
            [IO.File]::WriteAllText((Join-Path $sbStop 'run.ps1'), $stopRunStub, $utf8Bom)
            $stopRes = Invoke-Script -Sandbox $sbStop -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($stopRes.ExitCode -ne 0 -and ($stopRes.Output -match 'Загружаю в erp_temp_test')) 'остановка по stop должна прервать deploy.ps1 после запуска прогона'
            $stStop = Read-GitStateFile $sbStop
            $recStop = if ($stStop.PSObject.Properties['loadedExtensions'] -and $stStop.loadedExtensions.PSObject.Properties['Адаптация']) { $stStop.loadedExtensions.'Адаптация' } else { $null }
            Check ($null -ne $recStop -and ([string]$recStop.hash) -ceq 'HashExtV2==' -and ([string]$stStop.commit) -ceq $v2Stop) 'при остановке оператора после завершения дочернего run.ps1 квитанция loadedExtensions не сохранилась до Test-UiStop'
        }
    },
    @{
        Name = 'git-published-extension-history'
        Text = 'Сверка всей папки расширения с промежуточным коммитом (Test-GitPublishedExtension) снимает ложный дрифт, когда main ушёл вперёд, а реальные правки поверх промежуточного коммита ловит'
        Run = {
            param($Name)
            $sb = New-GitSandbox $Name
            $gh = Get-FakeGh $sb
            $com = New-ComState -TempProcessings @((New-PrintProcessing '1' $printOld))
            $dumps = New-GitDumps
            $cfgXmlRel = 'Configuration.xml'
            $mod1Rel = 'CommonModules/Модуль1/Ext/Module.bsl'
            $mod2Rel = 'CommonModules/Модуль2/Ext/Module.bsl'
            $cfgV1 = '<MetaDataObject xmlns="http://v8.1c.ru/8.3/MDClasses"><Configuration><Properties><Name>Адаптация</Name><Version>1</Version></Properties></Configuration></MetaDataObject>'
            $cfgV2 = $cfgV1.Replace('<Version>1</Version>', '<Version>2</Version>')
            $cfgV3 = $cfgV1.Replace('<Version>1</Version>', '<Version>3</Version>')
            $dumps['Адаптация'][$cfgXmlRel] = $cfgV1
            $dumps['Адаптация'][$mod1Rel] = 'Процедура М1_V1() КонецПроцедуры'
            $dumps['Адаптация'][$mod2Rel] = 'Процедура М2_V1() КонецПроцедуры'

            $boot = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitExport' -Fake @{dumps=$dumps} -Com $com -Answers $gitBootstrapAnswers
            Check-DeployCommon $boot -LocksExpected $false
            $base = (Read-GitStateFile $sb).pendingCommit

            $middle = New-GhCommit -Gh $gh -Parent $base -Changes @(
                [pscustomobject]@{Path=('extensions/Адаптация/' + $cfgXmlRel); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $cfgV2)},
                [pscustomobject]@{Path=('extensions/Адаптация/' + $mod1Rel); Bytes=$utf8.GetBytes('Процедура М1_V2() КонецПроцедуры')},
                [pscustomobject]@{Path=('extensions/Адаптация/' + $mod2Rel); Bytes=$utf8.GetBytes('Процедура М2_V2() КонецПроцедуры')}) -Message 'Расширение v2'
            $head = New-GhCommit -Gh $gh -Parent $middle -Changes @(
                [pscustomobject]@{Path=('extensions/Адаптация/' + $cfgXmlRel); Bytes=$utf8.GetBytes(([string][char]0xFEFF) + $cfgV3)},
                [pscustomobject]@{Path=('extensions/Адаптация/' + $mod2Rel); Bytes=$utf8.GetBytes('Процедура М2_V3() КонецПроцедуры')}) -Message 'Расширение v3'
            Set-GhBranch -Gh $gh -Branch 'main' -Sha $head

            # В temp стоит расширение из промежуточного коммита middle (v2), а state.json остался на base.
            $dumps['Адаптация'][$cfgXmlRel] = $cfgV2
            $dumps['Адаптация'][$mod1Rel] = 'Процедура М1_V2() КонецПроцедуры'
            $dumps['Адаптация'][$mod2Rel] = 'Процедура М2_V2() КонецПроцедуры'
            [IO.File]::WriteAllText((Join-Path $sb 'run.ps1'), $gitRunStub, $utf8Bom)
            $stateFile = Join-Path $sb 'git/ext/state.json'
            $state = Read-GitStateFile $sb; $state.commit = $base
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)

            $upd = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport' -Fake @{dumps=$dumps} -Com $com -Answers @(
                @{Kind='confirm'; Header='Загрузить в erp_temp_test из main'; Yes=$true})
            Check-DeployCommon $upd -LocksExpected $false
            $stAfter = Read-GitStateFile $sb
            Check ($upd.ExitCode -eq 0 -and -not $stAfter.pendingCommit -and $stAfter.commit -eq $head) 'промежуточная версия расширения из истории вызвала ложный PR вместо обновления до v3'

            # Контроль: ручная правка поверх промежуточного коммита обязана попасть в PR.
            $dumps['Адаптация'][$mod1Rel] = 'Процедура М1_РучнаяПравка() КонецПроцедуры'
            $state = Read-GitStateFile $sb; $state.commit = $base
            [IO.File]::WriteAllText($stateFile, (ConvertTo-Json $state), $utf8Bom)
            $realEdit = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-GitImport -GitUnattended' -Fake @{dumps=$dumps} -Com $com
            Check ($realEdit.ExitCode -eq 0 -and (Read-GitStateFile $sb).pendingCommit -and ($realEdit.Output -match 'Модуль1')) 'реальная правка модуля поверх промежуточного коммита была пропущена'
        }
    },
    @{
        Name = 'git-processing-ibcmd-canonical-match'
        Text = 'Test-GitProcessingIbcmdMatch через ibcmd снимает ложный дрифт обработки, кэширует каноническую выгрузку, ловит реальные правки и безопасно деградирует при ошибке ibcmd'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            $tokens = $null; $errs = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ciRoot 'deploy.ps1'), [ref]$tokens, [ref]$errs)
            $wanted = @('Get-GitTextSha256', 'Get-GitFolderPrint', 'Get-GitDumpComparisonKind', 'Get-GitDumpComparisonText', 'Test-GitDumpComparisonMatch', 'Test-GitProcessingIbcmdMatch')
            $defs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $n.Name }, $true) | ForEach-Object { $_.Extent.Text })
            Check ($defs.Count -eq $wanted.Count) ("в deploy.ps1 не найдены все функции ({0} из {1})" -f $defs.Count, $wanted.Count)
            $mod = New-Module -ArgumentList ($defs -join "`n"), (Join-Path $ciRoot 'github.ps1'), (Join-Path $ciRoot 'meta-ib.ps1'), (Join-Path $ciRoot 'ui.ps1') -ScriptBlock {
                param($code, $ghScript, $metaIbScript, $uiScript)
                . $ghScript
                . $uiScript
                . $metaIbScript
                Invoke-Expression $code
                function Write-RunLog { param([string]$Message) }
                function Write-Line { param([string]$Text, [string]$Color = '') }
                Export-ModuleMember -Function *
            }
            try {
                $workDir = Join-Path $sb 'git-work'
                $localDir = Join-Path $sb 'local-proc'
                New-Item -ItemType Directory -Path (Join-Path $localDir 'Ext') -Force | Out-Null
                $localXmlPath = Join-Path $localDir 'Печать.xml'
                $localModPath = Join-Path $localDir 'Ext\ObjectModule.bsl'
                [IO.File]::WriteAllText($localXmlPath, '<MetaDataObject><ExternalDataProcessor><Properties><Name>Печать</Name><Canonical>1</Canonical></Properties></ExternalDataProcessor></MetaDataObject>', $utf8Bom)
                [IO.File]::WriteAllText($localModPath, 'Процедура А() КонецПроцедуры', $utf8Bom)

                $shaObj = [System.Security.Cryptography.SHA1]::Create()
                $local = @{
                    'processings/Печать/Печать.xml' = $localXmlPath
                    'processings/Печать/Печать/Ext/ObjectModule.bsl' = $localModPath
                }
                $localShas = @{}
                foreach ($k in $local.Keys) {
                    $b = [IO.File]::ReadAllBytes($local[$k])
                    $hdr = [Text.Encoding]::ASCII.GetBytes("blob $($b.Length)`0")
                    $buf = New-Object byte[] ($hdr.Length + $b.Length)
                    [Buffer]::BlockCopy($hdr, 0, $buf, 0, $hdr.Length)
                    [Buffer]::BlockCopy($b, 0, $buf, $hdr.Length, $b.Length)
                    $localShas[$k] = -join @($shaObj.ComputeHash($buf) | ForEach-Object { $_.ToString('x2') })
                }
                $shaObj.Dispose()

                $remoteBlobs = @{
                    'blob_src_xml' = $utf8.GetBytes('<MetaDataObject><ExternalDataProcessor><Properties><Name>Печать</Name></Properties></ExternalDataProcessor></MetaDataObject>')
                    'blob_src_mod' = $utf8.GetBytes('Процедура А() КонецПроцедуры')
                }
                $commitFiles = @{
                    'processings/Печать/Печать.xml' = 'blob_src_xml'
                    'processings/Печать/Печать/Ext/ObjectModule.bsl' = 'blob_src_mod'
                }
                $setup = [pscustomobject]@{ Gh = [pscustomobject]@{ FakeDir = ''; Blobs = $remoteBlobs }; Work = $workDir }
                $res = & $mod {
                    param($Setup, $CommitFiles, $Local, $LocalShas, $Utf8Bom)
                    $script:Root = (Split-Path -Parent $Setup.Work)
                    $script:V8 = 'C:\fake\1cv8.exe'
                    $script:IbcmdExe = 'custom\ibcmd.exe'
                    $script:SeenExplicitPath = ''
                    $script:SeenImportTitle = ''
                    $script:SeenExportTitle = ''
                    $script:IbcmdCalls = 0
                    $script:IbcmdFail = $false
                    function Get-GhBlob { param($Gh, [string]$Sha) return $Gh.Blobs[$Sha] }
                    function Get-GateIbcmdPath {
                        param($V8Exe, $ExplicitPath, $RootDir)
                        $script:SeenExplicitPath = [string]$ExplicitPath
                        return 'C:\fake\ibcmd.exe'
                    }
                    function Get-GateMetaIbState { }
                    function Test-EpfXmlNeedsConfigMetadata { param([string]$Path) return $false }
                    function Invoke-IbcmdImportEpf {
                        param($RootDir, $V8Exe, $XmlPath, $OutFile, $LogPath, [int]$TimeoutSec = 180, [switch]$UseEmptyIb, [string]$IbcmdExe = '', [string]$Title = '')
                        $script:IbcmdCalls++
                        $script:SeenImportTitle = [string]$Title
                        if ($script:IbcmdFail) { return [pscustomobject]@{ Ok = $false; Reason = 'ibcmd-failed' } }
                        [IO.File]::WriteAllBytes($OutFile, [byte[]]@(1, 2, 3))
                        return [pscustomobject]@{ Ok = $true; OutFile = $OutFile }
                    }
                    function Invoke-IbcmdExportEpf {
                        param($RootDir, $V8Exe, $File, $OutDir, $LogPath, [int]$TimeoutSec = 180, [switch]$UseEmptyIb, [string]$IbcmdExe = '', [string]$Title = '')
                        $script:SeenExportTitle = [string]$Title
                        New-Item -ItemType Directory -Path (Join-Path $OutDir 'Ext') -Force | Out-Null
                        [IO.File]::WriteAllText((Join-Path $OutDir 'Печать.xml'), '<MetaDataObject><ExternalDataProcessor><Properties><Name>Печать</Name><Canonical>1</Canonical></Properties></ExternalDataProcessor></MetaDataObject>', $Utf8Bom)
                        [IO.File]::WriteAllText((Join-Path $OutDir 'Ext\ObjectModule.bsl'), 'Процедура А() КонецПроцедуры', $Utf8Bom)
                        return [pscustomobject]@{ Ok = $true; Dir = $OutDir }
                    }
                    $ok1 = Test-GitProcessingIbcmdMatch -Setup $Setup -Folder 'processings/Печать' -CommitFiles $CommitFiles -Local $Local -LocalShas $LocalShas
                    $ok2 = Test-GitProcessingIbcmdMatch -Setup $Setup -Folder 'processings/Печать' -CommitFiles $CommitFiles -Local $Local -LocalShas $LocalShas
                    [IO.File]::WriteAllText($Local['processings/Печать/Печать/Ext/ObjectModule.bsl'], 'Процедура Правка() КонецПроцедуры', $Utf8Bom)
                    $LocalShas['processings/Печать/Печать/Ext/ObjectModule.bsl'] = '0000000000000000000000000000000000000000'
                    $diff = Test-GitProcessingIbcmdMatch -Setup $Setup -Folder 'processings/Печать' -CommitFiles $CommitFiles -Local $Local -LocalShas $LocalShas
                    $callsBeforeFail = $script:IbcmdCalls
                    $script:IbcmdFail = $true
                    $Setup.Gh.Blobs['blob_other'] = $utf8.GetBytes('Процедура Другая() КонецПроцедуры')
                    $CommitFiles['processings/Печать/Печать/Ext/ObjectModule.bsl'] = 'blob_other'
                    $failSafe = Test-GitProcessingIbcmdMatch -Setup $Setup -Folder 'processings/Печать' -CommitFiles $CommitFiles -Local $Local -LocalShas $LocalShas

                    # Проверяем, что реальный Invoke-GateIbcmd при передаче -Title использует Wait-UiProcess/Write-UiProgress и удаляет процесс из UiStopState.Children до Dispose().
                    $script:UiProgressTitle = ''
                    $script:UiWaitTitle = ''
                    $script:UiCompleted = $false
                    function Write-UiProgress { param([string]$Title, [double]$Elapsed = 0, [double]$Expected = 0) $script:UiProgressTitle = $Title }
                    function Complete-UiProgress { $script:UiCompleted = $true }
                    function Wait-UiProcess {
                        param($Process, $Watch, [int]$TimeoutSec, [string]$Title, [double]$Expected = 0)
                        $script:UiWaitTitle = $Title
                        return $Process.WaitForExit($TimeoutSec * 1000)
                    }
                    $uiChanDir = Join-Path (Split-Path -Parent $Setup.Work) 'ui-chan'
                    [void][IO.Directory]::CreateDirectory($uiChanDir)
                    Initialize-Ui -Channel $uiChanDir
                    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
                    $ibRun = Invoke-GateIbcmd -IbcmdExe $cmdExe -Arguments @('/c', 'exit', '0') -TimeoutSec 15 -Title 'Проверка прогресса ibcmd'
                    $ibRun2 = Invoke-GateIbcmd -IbcmdExe $cmdExe -Arguments @('/c', 'exit', '0') -TimeoutSec 15 -Title 'Проверка прогресса ibcmd 2'
                    Test-UiStop
                    $childrenCount = if ($null -ne $UiStopState -and $null -ne $UiStopState.Children) { $UiStopState.Children.Count } else { -1 }
                    return [pscustomobject]@{
                        Ok1 = $ok1; Ok2 = $ok2; Calls = $callsBeforeFail; Diff = $diff; FailSafe = $failSafe
                        ExplicitPath = $script:SeenExplicitPath; ImportTitle = $script:SeenImportTitle; ExportTitle = $script:SeenExportTitle
                        UiProgressTitle = $script:UiProgressTitle; UiWaitTitle = $script:UiWaitTitle; UiCompleted = $script:UiCompleted
                        IbExit = $ibRun.ExitCode; IbExit2 = $ibRun2.ExitCode; ChildrenLeft = $childrenCount
                    }
                } $setup $commitFiles $local $localShas $utf8Bom
                Check ($res.Ok1 -and $res.Ok2) 'каноническая сверка ibcmd не подтвердила совпадающую обработку'
                Check ($res.Calls -eq 1) ("кэш канонической выгрузки не сработал: вызовов {0}, ждали 1" -f $res.Calls)
                Check (-not $res.Diff) 'при реальном изменении модуля каноническая сверка вернула true'
                Check (-not $res.FailSafe) 'при сбое ibcmd каноническая сверка не вернула false безопасно'
                Check ($res.ExplicitPath -ceq 'custom\ibcmd.exe') ("в Get-GateIbcmdPath передан неверный путь IbcmdExe: '{0}'" -f $res.ExplicitPath)
                Check ($res.ImportTitle -match 'Печать' -and $res.ExportTitle -match 'Печать') 'при канонической сверке в ibcmd не передано название операции с именем обработки'
                Check ($res.IbExit -eq 0 -and $res.IbExit2 -eq 0 -and $res.ChildrenLeft -eq 0 -and $res.UiProgressTitle -ceq 'Проверка прогресса ibcmd 2' -and $res.UiWaitTitle -ceq 'Проверка прогресса ibcmd 2' -and $res.UiCompleted) 'Invoke-GateIbcmd некорректно обработал Wait-UiProcess или очистку UiStopState.Children'
            }
            finally { Remove-Module $mod -Force -ErrorAction SilentlyContinue }
        }
    },
    @{
        Name = 'gate-temp-sessions-lock-1h'
        Text = 'блокировка тестовой базы по умолчанию ставится на 1 час даже при SessionLockHours = 2, сеанс temp завершается, блокировка снимается в конце'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ File = ''; Server = 'fake'; Base = 'erp_temp_test'; SessionLockHours = 2; UnlockCode = '123' }
            $file = Add-InboxFile $sb 'erp_temp_Адаптация_20261210.cfe'
            $runScript = Join-Path $sb 'run.ps1'
            $code = [IO.File]::ReadAllText($runScript).Replace('function Connect-TestBaseAgent {',
                ('. "$PSScriptRoot\test\fakecom.ps1"' + [Environment]::NewLine + 'function Connect-TestBaseAgent {'))
            $code = $code.Replace('$link.Connector = New-Object -ComObject V83.COMConnector',
                '$link.Connector = New-FakeComConnector $env:CI_FAKE_COM')
            [IO.File]::WriteAllText($runScript, $code, $utf8Bom)
            $com = New-ComState -Sessions @(
                @{ id = 4; base = 'erp_temp_test'; app = '1CV8C'; user = 'OtherUser'; host = 'pc1' },
                @{ id = 5; base = 'erp_base'; app = '1CV8C'; user = 'ProdUser'; host = 'pc2' })
            $r = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Com $com -Answers @(
                @{ Kind = 'one'; Header = 'есть сеансы'; Item = '^Поставить блокировку начала сеансов на 1 ч' })
            Check-Common $r
            Check-Verdict $r 'GREEN' 0
            $lock = @($r.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_temp_test .*sessionsDenied=1' })
            Check ($lock.Count -gt 0) 'блокировка начала сеансов temp не поставлена'
            if ($lock.Count -gt 0) {
                $toSec = [int]([regex]::Match($lock[0], 'deniedToSec=(-?\d+)').Groups[1].Value)
                Check ($toSec -ge 3500 -and $toSec -le 3700) ("блокировка temp поставлена на {0} с, ждали ~3600 с (1 ч)" -f $toSec)
            }
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 4$' }).Count -eq 1) 'сеанс temp не завершён'
            Check (@($r.ComLog | Where-Object { $_ -match 'TerminateSession 5$' }).Count -eq 0) 'завершён сеанс другой базы'
            Check (-not [bool]$r.ComState.bases.erp_temp_test.sessionsDenied) 'блокировка начала сеансов temp осталась после прогона'
        }
    },
    @{
        Name = 'gate-temp-sessions-auto-terminate'
        Text = 'разрешённые сеансы в temp (AutoTerminateTempUsers) завершаются автоматически с блокировкой на 1 ч и снятием в конце; посторонние и Конфигуратор требуют вопроса'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{ File = ''; Server = 'fake'; Base = 'erp_temp_test'; SessionLockHours = 2; UnlockCode = '123'; AutoTerminateTempUsers = @('BotUser', 'Owner*') }
            $file = Add-InboxFile $sb 'erp_temp_Адаптация_20261210.cfe'
            $runScript = Join-Path $sb 'run.ps1'
            $code = [IO.File]::ReadAllText($runScript).Replace('function Connect-TestBaseAgent {',
                ('. "$PSScriptRoot\test\fakecom.ps1"' + [Environment]::NewLine + 'function Connect-TestBaseAgent {'))
            $code = $code.Replace('$link.Connector = New-Object -ComObject V83.COMConnector',
                '$link.Connector = New-FakeComConnector $env:CI_FAKE_COM')
            [IO.File]::WriteAllText($runScript, $code, $utf8Bom)

            # 1) Только разрешённые сеансы: автозавершение без вопроса, блокировка на 1 ч и автоснятие после прогона.
            $comAuto = New-ComState -Sessions @(
                @{ id = 11; base = 'erp_temp_test'; app = 'COMConsole'; user = 'BotUser'; host = 'pc1' },
                @{ id = 12; base = 'erp_temp_test'; app = '1CV8C'; user = 'Owner FullName'; host = 'pc2' },
                @{ id = 13; base = 'erp_base'; app = '1CV8C'; user = 'ProdUser'; host = 'pc3' })
            $rAuto = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Com $comAuto
            Check-Common $rAuto
            Check-Verdict $rAuto 'GREEN' 0
            Check ($rAuto.Questions.Count -eq 0) ("при автозавершении заданы вопросы: {0}" -f ($rAuto.Questions -join '; '))
            $lock = @($rAuto.ComLog | Where-Object { $_ -match 'UpdateInfoBase erp_temp_test .*sessionsDenied=1' })
            Check ($lock.Count -gt 0) 'при автозавершении не поставлена блокировка temp'
            if ($lock.Count -gt 0) {
                $toSec = [int]([regex]::Match($lock[0], 'deniedToSec=(-?\d+)').Groups[1].Value)
                Check ($toSec -ge 3500 -and $toSec -le 3700) ("блокировка temp поставлена на {0} с, ждали ~3600 с (1 ч)" -f $toSec)
            }
            Check (@($rAuto.ComLog | Where-Object { $_ -match 'TerminateSession 11$' }).Count -eq 1 -and @($rAuto.ComLog | Where-Object { $_ -match 'TerminateSession 12$' }).Count -eq 1) 'разрешённые сеансы temp не завершены автоматически'
            Check (@($rAuto.ComLog | Where-Object { $_ -match 'TerminateSession 13$' }).Count -eq 0) 'завершён сеанс другой базы'
            Check (@($rAuto.ComState.sessions).Count -eq 1 -and $rAuto.ComState.sessions[0].id -eq 13) 'в состоянии остались завершённые сеансы temp'
            Check (-not [bool]$rAuto.ComState.bases.erp_temp_test.sessionsDenied) 'блокировка начала сеансов temp не снята после обновления'

            # 2) Смешанные сеансы (есть посторонний пользователь): без автозавершения, задаётся вопрос.
            Reset-FakeState $sb
            $file = Add-InboxFile $sb 'erp_temp_Адаптация_20261210.cfe'
            $comMixed = New-ComState -Sessions @(
                @{ id = 21; base = 'erp_temp_test'; app = '1CV8C'; user = 'BotUser'; host = 'pc1' },
                @{ id = 22; base = 'erp_temp_test'; app = '1CV8C'; user = 'OtherUser'; host = 'pc2' })
            $rMixed = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Com $comMixed -Answers @(
                @{ Kind = 'one'; Header = 'есть сеансы'; Item = '^Выйти' })
            Check ($rMixed.ExitCode -eq 1 -and $rMixed.Unexpected.Count -eq 0 -and @($rMixed.Questions | Where-Object { $_ -match 'есть сеансы' }).Count -eq 1) 'при постороннем пользователе не спросили про сеансы'
            Check (@($rMixed.ComLog | Select-Object -Skip @($rAuto.ComLog).Count | Where-Object { $_ -match 'TerminateSession|sessionsDenied=1' }).Count -eq 0) 'при постороннем пользователе сработало автозавершение'

            # 3) Конфигуратор разрешённого пользователя: автозавершение не трогает Конфигуратор.
            Reset-FakeState $sb
            $comDesigner = New-ComState -Sessions @(
                @{ id = 31; base = 'erp_temp_test'; app = 'Designer'; user = 'Owner FullName'; host = 'pc1' })
            $rDesigner = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $file) -Com $comDesigner -Answers @(
                @{ Kind = 'one'; Header = 'Открыт конфигуратор'; Item = '^Отмена' })
            Check ($rDesigner.ExitCode -eq 1 -and $rDesigner.Unexpected.Count -eq 0 -and @($rDesigner.Questions | Where-Object { $_ -match 'Открыт конфигуратор' }).Count -eq 1) 'открытый Конфигуратор разрешённого пользователя не вызвал вопрос'
            Check (@($rDesigner.ComLog | Select-Object -Skip @($rMixed.ComLog).Count | Where-Object { $_ -match 'TerminateSession|sessionsDenied=1' }).Count -eq 0) 'Конфигуратор был завершён автоматически'

            # 4) Явный -OnSessions Continue отключает автозавершение.
            Reset-FakeState $sb
            $comCont = New-ComState -Sessions @(
                @{ id = 41; base = 'erp_temp_test'; app = '1CV8C'; user = 'BotUser'; host = 'pc1' })
            $rCont = Invoke-Script -Sandbox $sb -Arguments ('-Kit "{0}" -OnNotGreen Keep -OnSessions Continue' -f $file) -Com $comCont
            Check-Common $rCont
            Check (@($rCont.ComLog | Select-Object -Skip @($rDesigner.ComLog).Count | Where-Object { $_ -match 'TerminateSession|sessionsDenied=1' }).Count -eq 0) 'явный -OnSessions Continue не отменил автозавершение'
        }
    }
)

#endregion

#region Прогон тестов

# Тесты площадки (приватный репозиторий): файл подключается точкой и возвращает массив тестов; ему доступны
# песочница, запуск скрипта и проверки отсюда.
$tests = @($tests) + @(. (Join-Path $here 'deploy-contract.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'action-file-preflight.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'action-target-contract.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'action-archive.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'deploy-optional-file.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'deploy-new-processing-setup.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'deploy-perf.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'deploy-compare-processings-match.tests.ps1'))
# Приёмка поставок подрядчика (раздел 5.26).
$tests = @($tests) + @(. (Join-Path $here 'delivery.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'operation-report.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'unit-failure-report.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'run-error-guidance.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'operator-support.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'stats.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'allowed-test-bases.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'action-no-transaction.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'extension-dump-clean.tests.ps1'))
$tests = @($tests) + @(. (Join-Path $here 'erp-update.tests.ps1'))
foreach ($suite in 'telemetry-legacy','telemetry-sender','telemetry-ui','telemetry-entry','telemetry-other') {
    $tests = @($tests) + @(. (Join-Path $here ($suite + '.tests.ps1')))
}
if ($Extra) { $tests = @($tests) + @(. $Extra) }

function Split-TestsBalanced {
    param([object[]]$Items, [int]$BucketCount)
    # Примерные веса самых долгих тестов (сек из профиля CI) для LPT-балансировки шардов и воркеров.
    # Неизвестные тесты получают вес 10; распределение детерминировано и сохраняет 100% покрытие.
    $weights = @{
        'deploy-actions' = 97
        'git-import-retired-processing' = 80
        'gate-partial-ext-load-listfile' = 77
        'gate-actions-history-only' = 71
        'deploy-target-absence' = 71
        'git-drift-xml-and-intermediate' = 64
        'gate-parallel-checkconfig-queue-and-remind' = 63
        'gate-dumps-skip-xml-and-unchanged-hash' = 61
        'gate-selfcheck-ignoreext-fingerprint' = 58
        'git-drift-rights-order' = 57
        'deploy-contract-actions-with-sessions' = 54
        'git-loaded-extension-hash' = 53
        'git-import-menu-once' = 52
        'gate-unittests-incomplete-report' = 52
        'gate-before-reason' = 52
        'gate-unittests-gone-empty' = 51
        'gate-fast-epf-empty-ib-and-actions-cache' = 51
        'gate-meta-ib-epf-and-fallback' = 25
        'deploy-optional-file-core' = 50
        'deploy-optional-file-modes' = 50
        'git-pending-snapshot' = 50
        'git-import-xml-roundtrip' = 50
        'git-import-registered-version-history' = 49
        'gate-selfcheck-known-tiles' = 49
        'deploy-action-file-preflight' = 48
        'delivery-remote' = 48
        'delivery-drift-during-ci' = 46
    }
    $buckets = @()
    $loads = @()
    for ($b = 0; $b -lt $BucketCount; $b++) {
        $buckets += , (New-Object System.Collections.Generic.List[object])
        $loads += 0
    }
    $indexed = for ($idx = 0; $idx -lt $Items.Count; $idx++) {
        $w = 10
        if ($weights.ContainsKey($Items[$idx].Name)) { $w = $weights[$Items[$idx].Name] }
        [pscustomobject]@{ Index = $idx; Weight = $w; Item = $Items[$idx] }
    }
    $ordered = @($indexed | Sort-Object @{ Expression = 'Weight'; Descending = $true }, @{ Expression = 'Index'; Descending = $false })
    foreach ($entry in $ordered) {
        $best = 0
        for ($b = 1; $b -lt $BucketCount; $b++) {
            if ($loads[$b] -lt $loads[$best]) { $best = $b }
        }
        $buckets[$best].Add($entry.Item)
        $loads[$best] += $entry.Weight
    }
    return , $buckets
}

$reportFile = if ($ReportPath) { $ReportPath } else { Join-Path $here 'last-run.txt' }

if ($NamesFile) {
    $wantedNames = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::Ordinal)
    foreach ($rawLine in [System.IO.File]::ReadAllLines($NamesFile, $utf8)) {
        $trimmed = $rawLine.Trim()
        if ($trimmed) { [void]$wantedNames.Add($trimmed) }
    }
    $selected = @($tests | Where-Object { $wantedNames.Contains([string]$_.Name) })
    $totalSelected = $selected.Count
}
else {
    $selected = @($tests | Where-Object { -not $Only -or $_.Name -like "*$Only*" })
    $totalSelected = $selected.Count
    if ($ShardCount -gt 1) {
        $buckets = Split-TestsBalanced -Items $selected -BucketCount $ShardCount
        $selected = $buckets[$ShardIndex - 1].ToArray()
    }
}
if ($ListOnly) {
    foreach ($item in $selected) { Write-Output $item.Name }
    exit 0
}
$shardNote = ''
if ($ShardCount -gt 1) { $shardNote = (', шард {0}/{1} из {2}' -f $ShardIndex, $ShardCount, $totalSelected) }
if ($Workers -gt 1 -and $selected.Count -gt 1) {
    $workerCount = [Math]::Min($Workers, $selected.Count)
    $workerBuckets = Split-TestsBalanced -Items $selected -BucketCount $workerCount
    $workerDir = Join-Path $workRoot 'workers'
    [void][System.IO.Directory]::CreateDirectory($workerDir)
    $scriptFile = Join-Path $here 'tests.ps1'
    $workerNote = ('{0}, потоков {1}' -f $shardNote, $workerCount)
    $report.Add(('Тесты гейта без 1С, {0}, тестов {1}{2}' -f (Get-Date -Format 'dd.MM.yyyy HH:mm'), $selected.Count, $workerNote))
    $report.Add(('Песочницы: {0}' -f $workRoot))
    $report.Add('')
    Write-Host ('Параллельный запуск: тестов {0}{1}' -f $selected.Count, $workerNote) -ForegroundColor Cyan

    $procs = @()
    $overallWatch = [System.Diagnostics.Stopwatch]::StartNew()
    for ($w = 0; $w -lt $workerCount; $w++) {
        $wItems = $workerBuckets[$w].ToArray()
        if ($wItems.Count -eq 0) { continue }
        $wNum = $w + 1
        $wNamesFile = Join-Path $workerDir ('w{0}-names.txt' -f $wNum)
        $wReportFile = Join-Path $workerDir ('w{0}-report.txt' -f $wNum)
        [System.IO.File]::WriteAllLines($wNamesFile, [string[]]@($wItems | ForEach-Object { $_.Name }), $utf8)

        $argList = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', ('"{0}"' -f $scriptFile),
            '-Workers', '1',
            '-TimeoutSec', [string]$TimeoutSec,
            '-NamesFile', ('"{0}"' -f $wNamesFile),
            '-ReportPath', ('"{0}"' -f $wReportFile)
        )
        if ($Keep) { $argList += '-Keep' }
        if ($Extra) { $argList += @('-Extra', ('"{0}"' -f $Extra)) }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ($argList -join ' ')
        $psi.WorkingDirectory = $ciRoot
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $utf8
        $psi.StandardErrorEncoding = $utf8
        $proc = [System.Diagnostics.Process]::Start($psi)
        $procs += [pscustomobject]@{
            Num = $wNum
            Expected = $wItems.Count
            Process = $proc
            OutTask = $proc.StandardOutput.ReadToEndAsync()
            ErrTask = $proc.StandardError.ReadToEndAsync()
            ReportFile = $wReportFile
            Done = $false
        }
    }

    $passed = 0
    $failed = 0
    $workerErrors = 0
    while (@($procs | Where-Object { -not $_.Done }).Count -gt 0) {
        foreach ($entry in $procs) {
            if ($entry.Done) { continue }
            if (-not $entry.Process.WaitForExit(150)) { continue }
            $entry.Process.WaitForExit()
            $entry.Done = $true
            $stdout = if ($entry.OutTask.Wait(15000)) { $entry.OutTask.Result } else { '' }
            $stderr = if ($entry.ErrTask.Wait(15000)) { $entry.ErrTask.Result } else { '' }
            $rc = $entry.Process.ExitCode
            $entry.Process.Dispose()

            Write-Host ('--- поток {0}/{1} завершён (код={2}, тестов={3}) ---' -f $entry.Num, $procs.Count, $rc, $entry.Expected) -ForegroundColor $(if ($rc -eq 0) { 'Green' } else { 'Red' })
            if (Test-Path -LiteralPath $entry.ReportFile) {
                $wLines = [System.IO.File]::ReadAllLines($entry.ReportFile, $utf8)
                $inBody = $false
                foreach ($line in $wLines) {
                    if ($line.StartsWith('[OK  ] ')) { $inBody = $true; $passed++; Write-Host ('  ' + $line) -ForegroundColor Green; $report.Add($line); continue }
                    if ($line.StartsWith('[FAIL] ')) { $inBody = $true; $failed++; Write-Host ('  ' + $line) -ForegroundColor Red; $report.Add($line); continue }
                    if ($line.StartsWith('Итог: ')) { $inBody = $false; continue }
                    if ($inBody -and $line.StartsWith('       ')) { Write-Host ('  ' + $line) -ForegroundColor Red; $report.Add($line) }
                }
            }
            else {
                $workerErrors++
                $msg = ('[FAIL] worker-{0}: процесс не создал отчёт (код={1})' -f $entry.Num, $rc)
                Write-Host $msg -ForegroundColor Red
                $report.Add($msg)
                if ($stderr) { Write-Host $stderr -ForegroundColor Red; $report.Add('       stderr: ' + $stderr.Trim()) }
                if ($stdout) { Write-Host $stdout -ForegroundColor Yellow }
            }
            if ($rc -ne 0) {
                $workerErrors++
                if ($stderr) { Write-Host ('  stderr: ' + $stderr.Trim()) -ForegroundColor Red }
            }
        }
    }
    $overallWatch.Stop()
    $report.Add('')
    $report.Add(('Итог: прошло {0} из {1} (за {2} с)' -f $passed, $selected.Count, [int]$overallWatch.Elapsed.TotalSeconds))
    [System.IO.File]::WriteAllLines($reportFile, $report.ToArray(), $utf8Bom)
    Write-Host ''
    Write-Host ('Итог: прошло {0} из {1} за {2} с. Отчёт: {3}' -f $passed, $selected.Count, [int]$overallWatch.Elapsed.TotalSeconds, $reportFile)
    if (-not $Keep -and $passed -eq $selected.Count -and $failed -eq 0 -and $workerErrors -eq 0) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($passed -ne $selected.Count -or $failed -gt 0 -or $workerErrors -gt 0) { exit 1 }
    exit 0
}
$report.Add(('Тесты гейта без 1С, {0}, тестов {1}{2}' -f (Get-Date -Format 'dd.MM.yyyy HH:mm'), $selected.Count, $shardNote))
$report.Add(('Песочницы: {0}' -f $workRoot))
$report.Add('')
$passed = 0
foreach ($test in $selected) {
    $script:Failures = New-Object System.Collections.Generic.List[string]
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host ('{0} ... ' -f $test.Name) -NoNewline
    try { & $test.Run $test.Name }
    catch { $script:Failures.Add(('тест упал: {0} (строка {1})' -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)) }
    $seconds = [int]$watch.Elapsed.TotalSeconds
    if ($script:Failures.Count -eq 0) {
        $passed++
        Write-Host ('OK ({0} с)' -f $seconds) -ForegroundColor Green
        $report.Add(('[OK  ] {0} ({1} с) - {2}' -f $test.Name, $seconds, $test.Text))
    }
    else {
        Write-Host ('FAIL ({0} с)' -f $seconds) -ForegroundColor Red
        $report.Add(('[FAIL] {0} ({1} с) - {2}' -f $test.Name, $seconds, $test.Text))
        foreach ($failure in $script:Failures) {
            Write-Host ('       ' + $failure) -ForegroundColor Red
            $report.Add(('       ' + $failure))
        }
        # Хвост вывода скрипта - чтобы разобрать без песочницы.
        $output = Join-Path (Join-Path $workRoot $test.Name) 'output.txt'
        if (Test-Path -LiteralPath $output) {
            $report.Add('       --- последние строки вывода:')
            foreach ($line in @([System.IO.File]::ReadAllLines($output, $utf8) | Where-Object { -not $_.StartsWith('@@ui:{"kind":"progress') } | Select-Object -Last 25)) {
                $report.Add(('       | ' + $line))
            }
        }
    }
}
$report.Add('')
$report.Add(('Итог: прошло {0} из {1}' -f $passed, $selected.Count))
[System.IO.File]::WriteAllLines($reportFile, $report.ToArray(), $utf8Bom)
Write-Host ''
Write-Host ('Итог: прошло {0} из {1}. Отчёт: {2}' -f $passed, $selected.Count, $reportFile)
if (-not $Keep -and $passed -eq $selected.Count) { Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue }
if ($passed -ne $selected.Count) { exit 1 }
exit 0

#endregion
