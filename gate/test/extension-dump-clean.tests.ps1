#requires -Version 5.1
@{
    Name = 'extension-dump-clean'
    Text = 'Invoke-ExtensionDumps очищает кеш дампа перед полной /DumpConfigToFiles без -update и удаляет папку для пропавшего расширения'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name

        $runAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sb 'run.ps1'), [ref]$null, [ref]$null)
        $astFn = $runAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ExtensionDumps' }, $false)
        if ($null -eq $astFn) { throw 'Не найдена функция Invoke-ExtensionDumps' }
        . ([scriptblock]::Create($astFn.Extent.Text))

        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $baselineDir = Join-Path $sb 'baseline\erp_temp_test'
        $timeoutLoadSec = 60
        $kitItems = @()

        $designerCalls = New-Object System.Collections.Generic.List[object]
        $script:MockDesignerMode = 'normal'
        function Write-RunLog { param([string]$Line) }
        function Invoke-Designer {
            param([string[]]$Command, [string]$LogName, [int]$TimeoutSec, [string]$Title)
            $designerCalls.Add([pscustomobject]@{
                Command = @($Command)
                Line    = ($Command -join ' ')
                LogName = $LogName
                Title   = $Title
            })
            if ($script:MockDesignerMode -eq 'missing') {
                return [pscustomobject]@{ ExitCode = 1; TimedOut = $false; Lines = @('Расширение ПропавшееРасширение не найден') }
            }
            $dumpTarget = [string]$Command[1]
            $dumpTarget = $dumpTarget.Trim('"')
            if (-not (Test-Path -LiteralPath $dumpTarget)) {
                New-Item -ItemType Directory -Path $dumpTarget -Force | Out-Null
            }
            # Имитация /DumpConfigToFiles: записывает актуальные файлы без удаления посторонних старых файлов.
            [System.IO.File]::WriteAllText((Join-Path $dumpTarget 'Configuration.xml'), '<new/>', $utf8)
            [System.IO.File]::WriteAllText((Join-Path $dumpTarget 'ConfigDumpInfo.xml'), '<cdi/>', $utf8)
            return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Lines = @() }
        }

        # 1. Старые файлы от Git-копии (без ConfigDumpInfo.xml) должны быть удалены перед полной выгрузкой.
        $dumpRoot = Join-Path $baselineDir 'dump'
        $extDir = Join-Path $dumpRoot 'ТестовоеРасширение'
        $staleDir = Join-Path $extDir 'CommonModules\ТестМодульСервер\Ext'
        New-Item -ItemType Directory -Path $staleDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $extDir 'Configuration.xml'), '<old/>', $utf8)
        [System.IO.File]::WriteAllText((Join-Path $extDir 'CommonModules\ТестМодульСервер.xml'), '<stale/>', $utf8)
        [System.IO.File]::WriteAllText((Join-Path $staleDir 'Module.bsl'), '// stale', $utf8)
        [System.IO.File]::WriteAllText((Join-Path $extDir 'dump-hash.txt'), 'old-hash', $utf8)

        $knownExtensions = @('ТестовоеРасширение')
        $script:KnownExtensionHashes = @{ 'ТестовоеРасширение' = 'new-hash' }
        $res1 = Invoke-ExtensionDumps

        Check ($designerCalls.Count -eq 1) ('ожидался 1 вызов Invoke-Designer, получено: {0}' -f $designerCalls.Count)
        Check ($designerCalls[0].Command -notcontains '-update') 'при отсутствии ConfigDumpInfo.xml не должен передаваться -update'
        Check (-not (Test-Path -LiteralPath (Join-Path $extDir 'CommonModules\ТестМодульСервер.xml'))) 'устаревший XML должен быть удалён до полной выгрузки'
        Check (-not (Test-Path -LiteralPath (Join-Path $staleDir 'Module.bsl'))) 'устаревший модуль должен быть удалён до полной выгрузки'
        Check (Test-Path -LiteralPath (Join-Path $extDir 'Configuration.xml')) 'актуальный Configuration.xml должен существовать'
        Check (Test-Path -LiteralPath (Join-Path $extDir 'ConfigDumpInfo.xml')) 'актуальный ConfigDumpInfo.xml должен существовать'
        Check (([System.IO.File]::ReadAllText((Join-Path $extDir 'dump-hash.txt'))).Trim() -eq 'new-hash') 'хеш выгрузки должен обновиться'
        Check ($res1.Dirs.Contains('ТестовоеРасширение') -and @($res1.Problems).Count -eq 0) 'ТестовоеРасширение должно попасть в Dirs без ошибок'

        # 2. При наличии ConfigDumpInfo.xml используется -update и папка предварительно не очищается.
        $designerCalls.Clear()
        [System.IO.File]::WriteAllText((Join-Path $extDir 'KeepMarker.txt'), 'keep', $utf8)
        $script:KnownExtensionHashes = @{ 'ТестовоеРасширение' = 'hash-2' }
        $res2 = Invoke-ExtensionDumps

        Check ($designerCalls.Count -eq 1) ('при обновлении дампа ожидался 1 вызов Invoke-Designer, получено: {0}' -f $designerCalls.Count)
        Check ($designerCalls[0].Command -contains '-update') 'при наличии ConfigDumpInfo.xml должен передаваться -update'
        Check (Test-Path -LiteralPath (Join-Path $extDir 'KeepMarker.txt')) 'при инкрементальном -update папка не должна очищаться заранее'
        Check ($res2.Dirs.Contains('ТестовоеРасширение') -and @($res2.Problems).Count -eq 0) 'после -update ТестовоеРасширение должно остаться в Dirs без ошибок'

        # 3. Если расширение пропало из базы («не найден»), папка кэша должна быть удалена, ошибка не фиксируется.
        $designerCalls.Clear()
        $script:MockDesignerMode = 'missing'
        $missingDir = Join-Path $dumpRoot 'ПропавшееРасширение'
        New-Item -ItemType Directory -Path $missingDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $missingDir 'Configuration.xml'), '<old/>', $utf8)
        $knownExtensions = @('ПропавшееРасширение')
        $script:KnownExtensionHashes = @{}
        $res3 = Invoke-ExtensionDumps

        Check (-not (Test-Path -LiteralPath $missingDir)) 'папка отсутствующего в базе расширения должна быть удалена'
        Check (-not $res3.Dirs.Contains('ПропавшееРасширение')) 'отсутствующее расширение не должно попадать в Dirs'
        Check (@($res3.Problems).Count -eq 0) 'отсутствующее расширение не должно добавляться в Problems'
    }
}
