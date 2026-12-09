#requires -Version 5.1
@{
    Name = 'action-no-transaction'
    Text = 'Директива // @БезТранзакции допускает пакетные транзакции внутри действия и генерирует ДействиеБезТранзакции(Номер)'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        . (Join-Path $sb 'common.ps1')
        $toolsSrc = Join-Path $sb 'tools\src'
        $actSrcDir = Join-Path $toolsSrc 'ДействияПослеОбновления\Ext'
        New-Item -ItemType Directory -Path $actSrcDir -Force | Out-Null
        $repoRoot = Split-Path -Parent $ciRoot
        [System.IO.File]::Copy((Join-Path $repoRoot 'epf\ДействияПослеОбновления.xml'), (Join-Path $toolsSrc 'ДействияПослеОбновления.xml'), $true)
        [System.IO.File]::Copy((Join-Path $repoRoot 'epf\ДействияПослеОбновления\Ext\ObjectModule.bsl'), (Join-Path $actSrcDir 'ObjectModule.bsl'), $true)

        $runAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'run.ps1'), [ref]$null, [ref]$null)
        foreach ($fnName in @('Get-GateActions', 'New-GateActionsSource')) {
            $astFn = $runAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $false)
            if ($null -eq $astFn) { throw "Не найдена функция $fnName" }
            . ([scriptblock]::Create($astFn.Extent.Text))
        }
        $script:Root = $sb
        $script:GateVersion = 'test'
        $Utf8Bom = New-Object System.Text.UTF8Encoding($true)

        $actDir = Join-Path $sb 'actions'
        New-Item -ItemType Directory -Path $actDir -Force | Out-Null
        $noTxBody = @(
            '// @Действие Тест без внешней транзакции'
            '// @Зачем Проверка директивы'
            '// @Автор Тестов Т.Т.'
            '// @Задача Тест'
            '// @БезТранзакции'
            'НачатьТранзакцию();'
            'ЗафиксироватьТранзакцию();'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText((Join-Path $actDir '20261209-01-ТестБезТранзакции.bsl'), $noTxBody, $Utf8Bom)

        $badTxBody = @(
            '// @Действие Обычное действие с запрещённой транзакцией'
            '// @Зачем Проверка запрета'
            '// @Автор Тестов Т.Т.'
            '// @Задача Тест'
            'НачатьТранзакцию();'
            'ЗафиксироватьТранзакцию();'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText((Join-Path $actDir '20261209-02-ОбычноеСТранзакцией.bsl'), $badTxBody, $Utf8Bom)

        $normalBody = @(
            '// @Действие Обычное действие'
            '// @Зачем Без ручной транзакции'
            '// @Автор Тестов Т.Т.'
            '// @Задача Тест'
            'Журнал.Добавить("ok");'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText((Join-Path $actDir '20261209-03-Обычное.bsl'), $normalBody, $Utf8Bom)

        $parsed = Get-GateActions $actDir
        Check (@($parsed).Count -eq 3) "ожидалось 3 действия"
        Check ($parsed[0].NoTransaction -and @($parsed[0].Problems).Count -eq 0) ("действие с @БезТранзакции не должно давать ошибку: {0}" -f ($parsed[0].Problems -join '; '))
        Check (-not $parsed[1].NoTransaction -and @($parsed[1].Problems).Count -gt 0) 'обычное действие с ручной транзакцией должно отклоняться'
        Check (-not $parsed[2].NoTransaction -and @($parsed[2].Problems).Count -eq 0) 'обычное действие без транзакции должно приниматься'

        $genDir = Join-Path $sb 'gen'
        $null = New-GateActionsSource -List @($parsed[0], $parsed[2]) -Target $genDir
        $genModule = [System.IO.File]::ReadAllText((Join-Path $genDir 'ДействияПослеОбновления\Ext\ObjectModule.bsl'), [System.Text.Encoding]::UTF8)
        Check ($genModule -match 'Функция ДействиеБезТранзакции\(Номер\)[\s\S]*?Возврат \(Номер = 1\);') 'ожидалась генерация ДействиеБезТранзакции с Номер = 1'
        Check ($genModule.Contains('ВыполнитьДействиеБезТранзакции(')) 'в шаблоне должен вызываться ВыполнитьДействиеБезТранзакции'
    }
}
