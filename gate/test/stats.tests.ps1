#requires -Version 5.1
@(
    @{
        Name = 'stats-kind-and-legacy-csv'
        Text = 'разделение шагов в Get-StatKind (вкл. Модульные тесты, выборка, действия, произвольные other) и переклассификация старого durations.csv'
        Run = {
            param($Name)
            $dir = Join-Path $workRoot $Name
            [void][IO.Directory]::CreateDirectory($dir)
            $scriptPath = Join-Path $dir 'case.ps1'
            $statsFile = Join-Path $ciRoot 'stats.ps1'
            $statsDir = Join-Path $dir 'stats'
            $caseCode = @'
param([string]$StatsScript, [string]$StatsDir)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. $StatsScript

function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if (-not $Cond) { throw $Msg }
}

$expected = @(
    @{ Title = 'Модульные тесты'; Kind = 'unittests' },
    @{ Title = 'Модульные тесты (повтор)'; Kind = 'unittests' },
    @{ Title = 'Модульные тесты (выборка)'; Kind = 'unittests-part' },
    @{ Title = 'Модульный тест Модуль1.Тест1'; Kind = 'unittest-one' },
    @{ Title = 'Действия после обновления'; Kind = 'actions' },
    @{ Title = 'Канареечный вход и действия'; Kind = 'canary-actions' },
    @{ Title = 'Канареечный вход: Пользователь1'; Kind = 'canary' },
    @{ Title = 'Тесты: загрузить Тесты1'; Kind = 'load-tests'; Ext = 'Тесты1' },
    @{ Title = 'Загрузить Тесты1 из файлов'; Kind = 'load-files'; Ext = 'Тесты1' },
    @{ Title = 'Выгрузить Расширение1 в файлы'; Kind = 'dump-files'; Ext = 'Расширение1' },
    @{ Title = 'Выгрузить в файлы Обработка1 из temp (124 из 139)'; Kind = 'dumpepf-files'; Ext = '' },
    @{ Title = 'Записать обработки в справочник (3 шт.)'; Kind = 'regepf-batch' }
)
foreach ($case in $expected) {
    $got = Get-StatKind $case.Title
    Assert-True ($got.Kind -eq $case.Kind) ("для «{0}» ожидали kind={1}, получили {2}" -f $case.Title, $case.Kind, $got.Kind)
    if ($case.ContainsKey('Ext')) {
        Assert-True ($got.Ext -eq $case.Ext) ("для «{0}» ожидали ext={1}, получили {2}" -f $case.Title, $case.Ext, $got.Ext)
    }
}

$otherA = Get-StatKind 'Новый шаг А'
$otherB = Get-StatKind 'Новый шаг Б'
Assert-True ($otherA.Kind -eq 'other' -and $otherB.Kind -eq 'other') 'неизвестные шаги должны иметь kind=other'
Assert-True ($otherA.Ext -ne '' -and $otherA.Ext -ne $otherB.Ext) ("разные неизвестные шаги не должны попадать в один ext: «{0}» и «{1}»" -f $otherA.Ext, $otherB.Ext)

[void][IO.Directory]::CreateDirectory($StatsDir)
$csv = Join-Path $StatsDir 'durations.csv'
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('time;source;base;run;kind;ext;title;plan;fact;status;size;hour;platform')
$t0 = (Get-Date).AddDays(-5)
$n = 0
for ($i = 0; $i -lt 4; $i++) {
    $n++
    $ts = $t0.AddHours($n).ToString('yyyy-MM-dd HH:mm:ss')
    $fact = 600 + $i * 100
    $lines.Add("$ts;gate;testbase;r$n;other;;Модульные тесты;20;$fact;OK;0;3;8.3.27.2130")
}
for ($i = 0; $i -lt 6; $i++) {
    $n++
    $ts = $t0.AddHours($n).ToString('yyyy-MM-dd HH:mm:ss')
    $lines.Add("$ts;gate;testbase;r$n;other;;Собрать обработку действий после обновления;20;15;OK;0;3;8.3.27.2130")
    $n++
    $ts2 = $t0.AddHours($n).ToString('yyyy-MM-dd HH:mm:ss')
    $factAct = 40 + ($i % 3) * 5
    $lines.Add("$ts2;gate;testbase;r$n;other;;Действия после обновления;20;$factAct;OK;0;3;8.3.27.2130")
}
[IO.File]::WriteAllLines($csv, $lines.ToArray(), (New-Object System.Text.UTF8Encoding($true)))

Initialize-Stats -Dir $StatsDir -Source 'gate' -Base 'testbase' -Run 'now' -Days 120 -Platform '8.3.27.2130'
$planUt = Get-StatPlan 'Модульные тесты'
$planAct = Get-StatPlan 'Действия после обновления'
Assert-True ($planUt -ge 600 -and $planUt -le 950) ("прогноз Модульные тесты по старому CSV искажён другими шагами: {0} с" -f $planUt)
Assert-True ($planAct -ge 35 -and $planAct -le 55) ("прогноз Действия после обновления по старому CSV неверен: {0} с" -f $planAct)
'@
            [IO.File]::WriteAllText($scriptPath, $caseCode, $utf8Bom)
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -StatsScript $statsFile -StatsDir $statsDir 2>&1
            if ($LASTEXITCODE -ne 0) { throw (($out | Out-String).Trim()) }
        }
    },
    @{
        Name = 'stats-forecast-adaptation-and-outliers'
        Text = 'адаптация прогноза при сдвиге >1.5x/<0.7x, защита от выброса, без двойного учёта дня/ночи, смешанные размеры, обновление кэша и фильтр PART'
        Run = {
            param($Name)
            $dir = Join-Path $workRoot $Name
            [void][IO.Directory]::CreateDirectory($dir)
            $scriptPath = Join-Path $dir 'case.ps1'
            $statsFile = Join-Path $ciRoot 'stats.ps1'
            $caseCode = @'
param([string]$StatsScript, [string]$BaseDir)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. $StatsScript

function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if (-not $Cond) { throw $Msg }
}

function Write-TestCsv {
    param([string]$Path, [object[]]$Rows)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('time;source;base;run;kind;ext;title;plan;fact;status;size;hour;platform')
    foreach ($r in $Rows) {
        $lines.Add(("{0};gate;testbase;{1};{2};{3};{4};0;{5};{6};{7};{8};8.3.27.2130" -f `
            $r.Time.ToString('yyyy-MM-dd HH:mm:ss'), $r.Run, $r.Kind, $r.Ext, $r.Title, $r.Fact, $r.Status, $r.Size, $r.Hour))
    }
    [IO.File]::WriteAllLines($Path, $lines.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
}

# 1. Сдвиг вверх >1.5x (15 записей по 180 с -> 4 по 900 с)
$d1 = Join-Path $BaseDir 'up'
[void][IO.Directory]::CreateDirectory($d1)
$t0 = (Get-Date).AddDays(-20)
$rows1 = @()
for ($i = 0; $i -lt 15; $i++) { $rows1 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=180; Status='OK'; Size=0; Hour=12 } }
for ($i = 15; $i -lt 19; $i++) { $rows1 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=900; Status='OK'; Size=0; Hour=12 } }
Write-TestCsv (Join-Path $d1 'durations.csv') $rows1
Initialize-Stats -Dir $d1 -Source 'gate' -Base 'testbase' -Run 'cur' -Days 120 -Platform '8.3.27.2130'
$fUp = Get-StatForecast -Kind 'checkcanapply' -Ext '' -Hour 12
Assert-True ($fUp.Seconds -ge 800) ("при сдвиге вверх >1.5x прогноз застрял: {0} с ({1})" -f $fUp.Seconds, $fUp.Text)

# 2. Сдвиг вниз <0.7x (15 записей по 300 с -> 4 по 100 с)
$d2 = Join-Path $BaseDir 'down'
[void][IO.Directory]::CreateDirectory($d2)
$rows2 = @()
for ($i = 0; $i -lt 15; $i++) { $rows2 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=300; Status='OK'; Size=0; Hour=12 } }
for ($i = 15; $i -lt 19; $i++) { $rows2 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=100; Status='OK'; Size=0; Hour=12 } }
Write-TestCsv (Join-Path $d2 'durations.csv') $rows2
Initialize-Stats -Dir $d2 -Source 'gate' -Base 'testbase' -Run 'cur' -Days 120 -Platform '8.3.27.2130'
$fDown = Get-StatForecast -Kind 'checkcanapply' -Ext '' -Hour 12
Assert-True ($fDown.Seconds -le 120) ("при сдвиге вниз <0.7x прогноз застрял: {0} с ({1})" -f $fDown.Seconds, $fDown.Text)

# 3. Защита от одиночного выброса (15 записей по 100 с + 1 выброс 900 с)
$d3 = Join-Path $BaseDir 'outlier'
[void][IO.Directory]::CreateDirectory($d3)
$rows3 = @()
for ($i = 0; $i -lt 15; $i++) { $rows3 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=100; Status='OK'; Size=0; Hour=12 } }
$rows3 += [pscustomobject]@{ Time=$t0.AddHours(15); Run='r15'; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=900; Status='OK'; Size=0; Hour=12 }
Write-TestCsv (Join-Path $d3 'durations.csv') $rows3
Initialize-Stats -Dir $d3 -Source 'gate' -Base 'testbase' -Run 'cur' -Days 120 -Platform '8.3.27.2130'
$fOut = Get-StatForecast -Kind 'checkcanapply' -Ext '' -Hour 12
Assert-True ($fOut.Seconds -le 120) ("одиночный выброс сломал прогноз: {0} с ({1})" -f $fOut.Seconds, $fOut.Text)

# 4. Отсутствие двойного учёта день/ночь + калибровка (5 дневных по 100 + 5 ночных по 140 в конце)
$d4 = Join-Path $BaseDir 'daynight'
[void][IO.Directory]::CreateDirectory($d4)
$rows4 = @()
for ($i = 0; $i -lt 5; $i++) { $rows4 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=100; Status='OK'; Size=0; Hour=12 } }
for ($i = 5; $i -lt 10; $i++) { $rows4 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='checkcanapply'; Ext=''; Title='Проверка применимости'; Fact=140; Status='OK'; Size=0; Hour=2 } }
Write-TestCsv (Join-Path $d4 'durations.csv') $rows4
Initialize-Stats -Dir $d4 -Source 'gate' -Base 'testbase' -Run 'cur' -Days 120 -Platform '8.3.27.2130'
$fNight = Get-StatForecast -Kind 'checkcanapply' -Ext '' -Hour 2
Assert-True ($fNight.Seconds -ge 125 -and $fNight.Seconds -le 155) ("ночной прогноз дважды учёл сдвиг: {0} с ({1})" -f $fNight.Seconds, $fNight.Text)

# 5. Смешанные размеры (2 старые с size=100, fact=20; затем 6 свежих с size=0, fact=80)
$d5 = Join-Path $BaseDir 'mixed'
[void][IO.Directory]::CreateDirectory($d5)
$rows5 = @(
    [pscustomobject]@{ Time=$t0.AddHours(1); Run='r1'; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=20; Status='OK'; Size=100; Hour=2 },
    [pscustomobject]@{ Time=$t0.AddHours(2); Run='r2'; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=20; Status='OK'; Size=100; Hour=2 }
)
for ($i = 3; $i -lt 9; $i++) { $rows5 += [pscustomobject]@{ Time=$t0.AddHours($i); Run="r$i"; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=80; Status='OK'; Size=0; Hour=2 } }
Write-TestCsv (Join-Path $d5 'durations.csv') $rows5
Initialize-Stats -Dir $d5 -Source 'gate' -Base 'testbase' -Run 'cur' -Days 120 -Platform '8.3.27.2130'
$fMix = Get-StatForecast -Kind 'unittests' -Ext '' -Hour 2
Assert-True ($fMix.Seconds -ge 70) ("старые записи с size сломали прогноз свежих без size: {0} с ({1})" -f $fMix.Seconds, $fMix.Text)

# 6. Обновление кэша плана при появлении Size > 0 и фильтр PART в Get-StatRunLines
$d6 = Join-Path $BaseDir 'cache'
[void][IO.Directory]::CreateDirectory($d6)
$rows6 = @(
    [pscustomobject]@{ Time=$t0.AddHours(1); Run='r1'; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=800; Status='OK'; Size=400; Hour=2 },
    [pscustomobject]@{ Time=$t0.AddHours(2); Run='r2'; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=800; Status='OK'; Size=400; Hour=2 },
    [pscustomobject]@{ Time=$t0.AddHours(3); Run='r3'; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=200; Status='OK'; Size=100; Hour=2 },
    [pscustomobject]@{ Time=$t0.AddHours(4); Run='r4'; Kind='unittests'; Ext=''; Title='Модульные тесты'; Fact=200; Status='OK'; Size=100; Hour=2 }
)
Write-TestCsv (Join-Path $d6 'durations.csv') $rows6
Initialize-Stats -Dir $d6 -Source 'gate' -Base 'testbase' -Run 'cur' -Days 120 -Platform '8.3.27.2130'
$pNoSize = Get-StatPlan -Title 'Модульные тесты'
$pWithSize = Get-StatPlan -Title 'Модульные тесты' -Size 400
Assert-True ($pNoSize -le 250 -and $pWithSize -ge 700) ("кэш плана не обновился при передаче Size: без={0}, с Size=400={1}" -f $pNoSize, $pWithSize)

Add-StatFact -Title 'Самопроверка' -Seconds 120 -Status 'PART'
Add-StatFact -Title 'Самопроверка' -Seconds 600 -Status 'OK' -Size 50
$runLines = @(Get-StatRunLines)
Assert-True ($runLines.Count -eq 1 -and $runLines[0].Contains('10:00')) ("PART попал в Get-StatRunLines: {0}" -f ($runLines -join ' | '))
$csvAll = @(Import-Csv -LiteralPath (Join-Path $d6 'durations.csv') -Delimiter ';' -Encoding UTF8)
Assert-True ((@($csvAll | Where-Object { $_.run -eq 'cur' }).Count) -eq 2) 'в durations.csv должны сохраняться и PART, и OK'
'@
            [IO.File]::WriteAllText($scriptPath, $caseCode, $utf8Bom)
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -StatsScript $statsFile -BaseDir $dir 2>&1
            if ($LASTEXITCODE -ne 0) { throw (($out | Out-String).Trim()) }
        }
    },
    @{
        Name = 'stats-deploy-pipeline-adaptation'
        Text = 'оценка этапов deploy-pipeline реагирует на сдвиг последних 5 и игнорирует одиночный выброс'
        Run = {
            param($Name)
            $dir = Join-Path $workRoot $Name
            [void][IO.Directory]::CreateDirectory($dir)
            $scriptPath = Join-Path $dir 'case.ps1'
            $caseCode = @'
param([string]$GateRoot, [string]$BaseDir)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. (Join-Path $GateRoot 'stats.ps1')
. (Join-Path $GateRoot 'ui.ps1')
. (Join-Path $GateRoot 'deploy-pipeline.ps1')

function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if (-not $Cond) { throw $Msg }
}

$dShift = Join-Path $BaseDir 'shift'
Initialize-Stats -Dir $dShift -Source 'deploy' -Base 'fixture' -Run 'old'
for ($i = 0; $i -lt 12; $i++) { Add-StatFact -Title 'deploy-stage/apply' -Seconds 100 -PipelineStage }
for ($i = 0; $i -lt 4; $i++) { Add-StatFact -Title 'deploy-stage/apply' -Seconds 300 -PipelineStage }
Set-StatRun 'cur'
Initialize-DeployPipeline
$estShift = Get-DeployPipelineEstimate -Id 'apply' -HistoryTitle 'Обновление'
Assert-True ($null -ne $estShift -and $estShift.seconds -ge 280 -and $estShift.confidence -ne 'high') `
    ("deploy-pipeline не адаптировался к сдвигу (12x100 -> 4x300): seconds=$($estShift.seconds) confidence=$($estShift.confidence)")

$dOut = Join-Path $BaseDir 'outlier'
Initialize-Stats -Dir $dOut -Source 'deploy' -Base 'fixture' -Run 'old'
for ($i = 0; $i -lt 12; $i++) { Add-StatFact -Title 'deploy-stage/apply' -Seconds 100 -PipelineStage }
Add-StatFact -Title 'deploy-stage/apply' -Seconds 600 -PipelineStage
Set-StatRun 'cur'
Initialize-DeployPipeline
$estOut = Get-DeployPipelineEstimate -Id 'apply' -HistoryTitle 'Обновление'
Assert-True ($null -ne $estOut -and $estOut.seconds -eq 100) `
    ("deploy-pipeline сломался от одиночного выброса: seconds=$($estOut.seconds)")
'@
            [IO.File]::WriteAllText($scriptPath, $caseCode, $utf8Bom)
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -GateRoot $ciRoot -BaseDir $dir 2>&1
            if ($LASTEXITCODE -ne 0) { throw (($out | Out-String).Trim()) }
        }
    },
    @{
        Name = 'stats-run-parallel-selfcheck-and-ut-filter'
        Text = 'двухпоточная самопроверка пишет итоговый OK с size>0 в durations.csv, а выборка модульных тестов для обработки не портит прогноз полного прогона'
        Run = {
            param($Name)
            # 1) Двухпоточная самопроверка пишет OK + size>0 и ровно по 1 строке в «Длительность шагов»
            $sb1 = New-Sandbox ($Name + '-lanes') -Config $laneConfig
            $file = Add-InboxFile $sb1 $cfeName
            $fake1 = @{ selfcheck = @(@{ tasks = $laneTasks }, @{ tasks = $laneTasks; fingerprint = 'после' }) }
            $r1 = Invoke-Script -Sandbox $sb1 -Arguments ('-Kit "{0}"' -f $file) -Fake $fake1
            Check-Common $r1; Check-Verdict $r1 'GREEN' 0
            $csv1Path = Join-Path $sb1 'stats\durations.csv'
            Check (Test-Path -LiteralPath $csv1Path) 'не создан stats\durations.csv при двухпоточной самопроверке'
            $csv1 = @(Import-Csv -LiteralPath $csv1Path -Delimiter ';' -Encoding UTF8)
            $scBeforeOk = @($csv1 | Where-Object { $_.title -eq 'Самопроверка до загрузки' -and $_.status -eq 'OK' -and [int]$_.size -gt 0 })
            $scAfterOk = @($csv1 | Where-Object { $_.title -eq 'Самопроверка после загрузки' -and $_.status -eq 'OK' -and [int]$_.size -gt 0 })
            Check ($scBeforeOk.Count -eq 1 -and $scAfterOk.Count -eq 1) ("нет итоговой OK-записи с size>0 для двухпоточной самопроверки: до=$($scBeforeOk.Count), после=$($scAfterOk.Count)")
            $runLog1 = [IO.File]::ReadAllText((Join-Path $r1.RunDir 'run.log'), $utf8)
            $statIdx = $runLog1.IndexOf('Длительность шагов, факт и план:')
            Check ($statIdx -ge 0) 'в run.log нет раздела «Длительность шагов, факт и план:»'
            $statBlock = $runLog1.Substring($statIdx)
            $scPlanLines = @([regex]::Matches($statBlock, 'Самопроверка после загрузки:'))
            Check ($scPlanLines.Count -eq 1) ("в отчёте длительностей для Самопроверка после загрузки ожидалась 1 строка (без PART), получили $($scPlanLines.Count)")

            # 2) Выборка тестов для обработки пишет kind=unittests-part и не портит прогноз полного прогона
            $sb2 = New-Sandbox ($Name + '-ut') -Config $unitConfig
            $statsDir2 = Join-Path $sb2 'stats'
            [void][IO.Directory]::CreateDirectory($statsDir2)
            $tOld = (Get-Date).AddDays(-2).ToString('yyyy-MM-dd HH:mm:ss')
            [IO.File]::WriteAllLines((Join-Path $statsDir2 'durations.csv'), [string[]]@(
                'time;source;base;run;kind;ext;title;plan;fact;status;size;hour;platform',
                "$tOld;gate;;prev1;unittests;;Модульные тесты;0;900;OK;20;12;",
                "$tOld;gate;;prev2;unittests;;Модульные тесты;0;900;OK;20;12;"
            ), $utf8Bom)
            $source = Add-UnitTestSource -Dir (Join-Path $sb2 'tests')
            $modFile = Join-Path $source 'CommonModules\ОМ_Пример\Ext\Module.bsl'
            $modText = [IO.File]::ReadAllText($modFile, $utf8)
            $modText = $modText.Replace('// @Проверяет CommonModule.Пример.Сложить', '// @Проверяет ExternalDataProcessor.Печать1')
            $modText = $modText.Replace('// @Проверяет CommonModule.Пример.Вычесть', '// @Проверяет Document.ЗаказКлиента')
            [IO.File]::WriteAllText($modFile, $modText, $utf8Bom)

            $printEpf = Add-InboxFile $sb2 'Печать1.epf' 'stub'
            $onlyAddOk = @{ exit = 0; cases = @($unitAllOk.cases[0]) }
            $r2 = Invoke-Script -Sandbox $sb2 -Arguments ('-Kit "{0}" -OnNotGreen Keep' -f $printEpf) -Fake @{ absent = @('Тесты'); unittests = @($onlyAddOk) }
            Check-Common $r2; Check-Verdict $r2 'GREEN' 0
            $csv2 = @(Import-Csv -LiteralPath (Join-Path $statsDir2 'durations.csv') -Delimiter ';' -Encoding UTF8)
            $partRows = @($csv2 | Where-Object { $_.title -eq 'Модульные тесты (выборка)' -and $_.kind -eq 'unittests-part' -and [int]$_.size -eq 1 })
            Check ($partRows.Count -eq 1) ("выборка тестов не записалась в unittests-part с size=1: " + (($csv2 | Where-Object { $_.title -like 'Модуль*' } | ConvertTo-Json -Compress)))

            $probeScript = Join-Path $sb2 'probe-plan.ps1'
            [IO.File]::WriteAllText($probeScript, "Set-StrictMode -Version 2.0`r`n. '$ciRoot\stats.ps1'`r`nInitialize-Stats -Dir '$statsDir2' -Source 'gate' -Base '' -Run 'next' -Days 120`r`nWrite-Output (Get-StatPlan 'Модульные тесты')", $utf8Bom)
            $fullPlan = [double](& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $probeScript)
            Check ($fullPlan -ge 800) ("выборка тестов испортила прогноз полного прогона: {0} с" -f $fullPlan)
        }
    }
)
