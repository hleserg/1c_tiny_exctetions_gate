#requires -Version 5.1
@(
@{
    Name = 'unit-failure-report'
    Text = 'разбор падений по каталогу, jUnit и сохранённой разнице, в том числе без дополнительных файлов'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        $dir = Join-Path $sb 'runs\20260101-010101'
        $unitDir = (New-Item -ItemType Directory -Path (Join-Path $dir 'unittests') -Force).FullName
        $verdictFile = Join-Path $dir 'verdict.json'
        $verdict = @{ verdict = 'RED'; steps = @(@{ name = 'Модульные тесты'; status = 'FAIL'; detail = "Проверено тестов: 3.`r`n       Проверка ожидала ошибку «таймаут»." }) }
        [IO.File]::WriteAllText($verdictFile, ($verdict | ConvertTo-Json -Depth 4), $utf8Bom)
        $key = 'ОМ_Проверки.Склад [Сервер]'
        $second = 'ОМ_Проверки.Цена [Клиент] #2'
        $newFile = Join-Path $dir 'unittests.new.txt'
        [IO.File]::WriteAllText($newFile, ("ERROR`t{0}`tОшибка при вызове метода контекста (Записать)" -f $key), $utf8Bom)
        [IO.File]::WriteAllText((Join-Path $dir 'unittests.changed.txt'), ("FAIL`t{0}`tбыло: FAIL Цена равна нулю`tстало: FAIL Цена ниже минимальной" -f $second), $utf8Bom)
        $catalogFile = Join-Path $dir 'unittests-Тесты.catalog.json'
        [IO.File]::WriteAllText($catalogFile, '{"tests":[{"key":"ОМ_Проверки.Склад","presentation":"Склад указан при записи заказа"}]}', $utf8Bom)
        $junitFile = Join-Path $unitDir 'junit.xml'
        $xml = @'
<testsuites><testsuite classname="ОМ_Проверки">
  <testcase classname="ОМ_Проверки.Склад" context="Сервер" name="Проверка склада"><error message="Ошибка при вызове метода контекста (Записать)&#10;по причине:&#10;Склад не заполнен."/></testcase>
  <testcase classname="ОМ_Проверки.Цена" context="Клиент" name="Цена первого товара"/>
  <testcase classname="ОМ_Проверки.Цена" context="Клиент" name="Цена второго товара"><failure message="Цена ниже минимальной"/></testcase>
</testsuite></testsuites>
'@
        [IO.File]::WriteAllText($junitFile, $xml, $utf8Bom)
        & (Join-Path $sb 'report.ps1') -RunDir $dir -Quiet
        $path = Join-Path $dir 'report.txt'
        $text = [IO.File]::ReadAllText($path, $utf8)
        Check ($text.Contains('Проверено тестов: 3') -and -not $text.Contains('Шаг не уложился')) 'чужой разбор таймаута заменил итог модульных тестов'
        Check ($text.Contains('Склад указан при записи заказа') -and -not $text.Contains('Проверка склада')) 'в отчёте ожидалось описание из каталога'
        Check ($text -match '(?m)^\s*Причина: Склад не заполнен\.') 'оператор не видит предметной причины отдельно от служебного вызова'
        Check ($text.Contains($key) -and $text.Contains('Ошибка при вызове метода контекста (Записать)')) 'в разборе потерялся ключ теста или исходная ошибка'
        Check ($text.Contains('Цена второго товара') -and -not $text.Contains('Цена первого товара')) 'повтор теста не сопоставлен с jUnit по полному ключу'
        Check ($text.Contains('Цена равна нулю') -and $text.Contains('Цена ниже минимальной')) 'для известного падения не видно прежнюю и новую причины'

        # Архив прогона с одними TSV и с повреждёнными необязательными файлами.
        foreach ($broken in @($false, $true)) {
            if ($broken) {
                [IO.File]::WriteAllText($catalogFile, '{', $utf8Bom)
                [IO.File]::WriteAllText($junitFile, '<testsuite', $utf8Bom)
            } else {
                Remove-Item -LiteralPath $catalogFile, $junitFile
            }
            & (Join-Path $sb 'report.ps1') -RunDir $dir -Quiet
            $text = [IO.File]::ReadAllText($path, $utf8)
            Check ($text.Contains($key) -and $text.Contains('Цена ниже минимальной') -and -not $text.Contains('Склад указан при записи заказа')) 'старый прогон должен читаться по TSV'
        }
        Remove-Item -LiteralPath $newFile, (Join-Path $dir 'unittests.changed.txt')
        [IO.File]::WriteAllText((Join-Path $dir 'unittests.txt'), "FAIL`tОМ_Проверки.Цена [Клиент]`tЦена равна нулю", $utf8Bom)
        $verdict.steps[0].status = 'OK'
        $verdict.verdict = 'GREEN'
        [IO.File]::WriteAllText($verdictFile, ($verdict | ConvertTo-Json -Depth 4), $utf8Bom)
        & (Join-Path $sb 'report.ps1') -RunDir $dir -Quiet
        $text = [IO.File]::ReadAllText($path, $utf8)
        Check ($text.Contains('известное падение') -and $text.Contains('Цена равна нулю') -and -not $text.Contains('новое падение')) 'в зелёном прогоне пропало известное падение'
    }
}
@{
    Name = 'unit-failure-report-nested-yaxunit-log'
    Text = 'разбор находит лог шага в подпапке прогона (unittests\yaxunit.log) и показывает последние строки при сбое'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        $dir = Join-Path $sb 'runs\20260102-020202'
        $unitDir = (New-Item -ItemType Directory -Path (Join-Path $dir 'unittests') -Force).FullName
        $verdictFile = Join-Path $dir 'verdict.json'
        $verdict = @{
            verdict = 'RED'
            steps = @(
                @{
                    name = 'Модульные тесты'
                    status = 'FAIL'
                    detail = 'Клиент закрылся без итога YAxUnit (код 0).'
                    log = 'C:\other-host\runs\20260102-020202\unittests\yaxunit.log'
                }
            )
        }
        [IO.File]::WriteAllText($verdictFile, ($verdict | ConvertTo-Json -Depth 5), $utf8Bom)
        [IO.File]::WriteAllLines((Join-Path $unitDir 'yaxunit.log'), @(
            '14:40:00.100 [Клиент][INF]: Старт тестов',
            '14:44:20.000 [Сервер][INF]: Запуск теста `ТестПередВылетом`'
        ), $utf8Bom)
        & (Join-Path $sb 'report.ps1') -RunDir $dir -Quiet
        $text = [IO.File]::ReadAllText((Join-Path $dir 'report.txt'), $utf8)
        Check ($text.Contains('Последние строки журнала:') -and $text.Contains('ТестПередВылетом')) 'в report.txt не попал хвост вложенного unittests\yaxunit.log'
    }
}
@{
    Name = 'report-slow-step-history'
    Text = 'разбор сравнивает длительность с последними 10 завершёнными прогонами той же базы и сопоставимого числа тестов'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        $runsRoot = Join-Path $sb 'runs'
        $writeVerdict = {
            param([string]$RunId, [string]$BaseKey, [string]$Verdict, [array]$Steps)
            $runDir = (New-Item -ItemType Directory -Path (Join-Path $runsRoot $RunId) -Force).FullName
            $payload = @{ runId = $RunId; baseKey = $BaseKey; verdict = $Verdict; steps = $Steps }
            [IO.File]::WriteAllText((Join-Path $runDir 'verdict.json'), ($payload | ConvertTo-Json -Depth 5), $utf8Bom)
            return $runDir
        }

        for ($i = 1; $i -le 6; $i++) {
            $id = '202601{0:D2}-010000' -f $i
            $null = & $writeVerdict $id 'unit' 'GREEN' @(
                @{ name = 'Модульные тесты'; status = 'OK'; detail = 'Прошло 20 из 20. Время 55 с.'; seconds = 55 },
                @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 100 }
            )
        }
        for ($i = 7; $i -le 12; $i++) {
            $id = '202601{0:D2}-010000' -f $i
            $null = & $writeVerdict $id 'unit' 'GREEN' @(
                @{ name = 'Модульные тесты'; status = 'OK'; detail = 'Прошло 20 из 20. Время 55 с.'; seconds = 55 },
                @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 400 }
            )
        }
        for ($i = 13; $i -le 14; $i++) {
            $id = '202601{0:D2}-010000' -f $i
            $null = & $writeVerdict $id 'other' 'GREEN' @(
                @{ name = 'Модульные тесты'; status = 'OK'; detail = 'Прошло 350 из 350. Время 40 с.'; seconds = 40 },
                @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 30 }
            )
        }
        $null = & $writeVerdict '20260115-010000' 'unit' 'YELLOW' @(
            @{ name = 'Модульные тесты'; status = 'WARN'; detail = 'в unit нет расширения YAXUNIT: тесты не прогнаны'; seconds = 12 },
            @{ name = 'Самопроверка после загрузки'; status = 'WARN'; detail = 'отключена в настройках'; seconds = 5 }
        )
        for ($i = 2; $i -le 7; $i++) {
            $id = '20260115-{0:D2}0000' -f $i
            $null = & $writeVerdict $id 'unit' 'YELLOW' @(
                @{ name = 'Самопроверка после загрузки'; status = 'WARN'; detail = 'новых ошибок: 0; записей 120, ошибок всего 0; 1 мин; журнал selfcheck-after.journal.txt. Прогон неполный: сеанс оборвался'; seconds = 35 }
            )
        }
        $utWarns = @(
            @{ id = '20260116-010000'; sec = 650; scStatus = 'WARN'; scDetail = 'новых ошибок: 0; снимков 10, изменились 1' },
            @{ id = '20260117-010000'; sec = 700; scStatus = 'WARN'; scDetail = 'новых ошибок: 0; снимков 10, изменились 1' },
            @{ id = '20260118-010000'; sec = 750; scStatus = 'WARN'; scDetail = 'новых ошибок: 0; снимков 10, изменились 1' }
        )
        foreach ($w in $utWarns) {
            $null = & $writeVerdict $w.id 'unit' 'YELLOW' @(
                @{ name = 'Модульные тесты'; status = 'WARN'; detail = ('Прошло 340 из 340. Тестов из эталона, которых больше нет в каталоге: 10. Время {0} с.' -f $w.sec); seconds = $w.sec },
                @{ name = 'Самопроверка после загрузки'; status = $w.scStatus; detail = $w.scDetail; seconds = 400 }
            )
        }
        $null = & $writeVerdict '20260119-010000' 'unit' 'GREEN' @(
            @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 400 }
        )

        $dir = & $writeVerdict '20260120-120000' 'unit' 'YELLOW' @(
            @{ name = 'Модульные тесты'; status = 'WARN'; detail = 'Прошло 369 из 369. Тестов из эталона, которых больше нет в каталоге: 10. Время 830 с.'; seconds = 830 },
            @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 500 }
        )
        $reportScript = Join-Path $sb 'report.ps1'
        $reportFile = Join-Path $dir 'report.txt'
        & $reportScript -RunDir $dir -Quiet
        $text = [IO.File]::ReadAllText($reportFile, $utf8)
        Check (-not $text.Contains('Дольше обычного') -and -not $text.Contains('Шаги шли заметно дольше обычного')) 'ложное срабатывание «Дольше обычного» на сопоставимом полном наборе тестов'

        $null = & $writeVerdict '20260120-120000' 'unit' 'YELLOW' @(
            @{ name = 'Модульные тесты'; status = 'WARN'; detail = 'Прошло 369 из 369. Тестов из эталона, которых больше нет в каталоге: 10. Время 1500 с.'; seconds = 1500 },
            @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 500 }
        )
        & $reportScript -RunDir $dir -Quiet
        $text = [IO.File]::ReadAllText($reportFile, $utf8)
        Check ($text.Contains('Дольше обычного: Модульные тесты') -and $text.Contains('Модульные тесты: 1500 с, обычно 700 с (по 3 прогонам)')) 'реальное замедление модульных тестов не определилось по 3 полным прогонам'
        Check (-not $text.Contains('Самопроверка после загрузки:')) 'шаг без замедления попал в список медленных'

        $null = & $writeVerdict '20260120-120000' 'unit' 'YELLOW' @(
            @{ name = 'Модульные тесты'; status = 'WARN'; detail = 'Прошло 369 из 369. Тестов из эталона, которых больше нет в каталоге: 10. Время 830 с.'; seconds = 830 },
            @{ name = 'Самопроверка после загрузки'; status = 'OK'; detail = 'новых ошибок: 0'; seconds = 900 }
        )
        & $reportScript -RunDir $dir -Quiet
        $text = [IO.File]::ReadAllText($reportFile, $utf8)
        Check ($text.Contains('Дольше обычного: Самопроверка после загрузки') -and $text.Contains('Самопроверка после загрузки: 900 с, обычно 400 с (по 10 прогонам)')) 'для обычных шагов не сработало скользящее окно из последних 10 прогонов'
    }
}
)
