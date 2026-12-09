#requires -Version 5.1
@{
    Name = 'allowed-test-bases-guard'
    Text = 'AllowedTestBases разрешает точную базу без типового суффикса, но никогда не перекрывает ForbiddenBases и ProdBase'
    Run = {
        param($Name)
        # 1) Нетестовая база без AllowedTestBases отклоняется run.ps1 до запуска 1С.
        $sbDeny = New-Sandbox ($Name + '-deny') -Config @{
            File = ''
            Server = 'sample-srv'
            Base = 'sample_stage_db'
            ProdBase = 'sample_prod_db'
            ForbiddenBases = @('sample_prod_db')
            AllowedTestBases = @()
        }
        $runDeny = Invoke-Script -Sandbox $sbDeny -Arguments '-OnNotGreen Keep'
        $denyOut = $runDeny.Output -join [Environment]::NewLine
        Check ($runDeny.ExitCode -ne 0 -and $runDeny.Calls.Count -eq 0 -and $denyOut -match 'не похожа на тестовую') 'база без типового признака и вне AllowedTestBases должна отклоняться до запуска 1С'

        # 2) Явное совпадение в AllowedTestBases (без учёта регистра) допускает тестовую базу в common/meta-ib/run.
        $sbAllow = New-Sandbox ($Name + '-allow')
        . (Join-Path $sbAllow 'common.ps1')
        . (Join-Path $sbAllow 'meta-ib.ps1')
        $fakeBin = Join-Path $sbAllow 'fake-v8\8.3.27.2130\bin'
        New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $fakeBin '1cv8.exe'), [byte[]]@(0x4D, 0x5A))
        [System.IO.File]::WriteAllBytes((Join-Path $fakeBin 'ibcmd.exe'), [byte[]]@(0x4D, 0x5A))

        $cfgAllow = @{
            V8Bin = $fakeBin
            Server = 'sample-srv'
            Base = 'sample_stage_db'
            ProdBase = 'sample_prod_db'
            ForbiddenBases = @('sample_prod_db')
            AllowedTestBases = @('SAMPLE_STAGE_DB')
        }
        Check (Test-GateAllowedTestBaseName -BaseName 'sample_stage_db' -Config $cfgAllow) 'Test-GateAllowedTestBaseName должен разрешать базу из AllowedTestBases'
        Check (Test-GateMetaIbConfigRunnable -Config $cfgAllow -RootDir $sbAllow) 'Test-GateMetaIbConfigRunnable должен допускать базу из AllowedTestBases'

        # Запускаем run.ps1 в песочнице с File-базой без типового суффикса: он проходит защиту и идёт в прогон.
        $stageDir = Join-Path $sbAllow 'sample_stage_db'
        New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
        $sbAllowRun = New-Sandbox ($Name + '-allow-run') -Config @{
            File = $stageDir
            Server = ''
            Base = ''
            ProdBase = 'sample_prod_db'
            ForbiddenBases = @('sample_prod_db')
            AllowedTestBases = @('SAMPLE_STAGE_DB')
        }
        $runAllow = Invoke-Script -Sandbox $sbAllowRun -Arguments '-OnNotGreen Keep'
        Check ($runAllow.ExitCode -eq 0 -and $runAllow.Calls.Count -gt 0) ('AllowedTestBases должен пропускать базу {0} (код {1}): {2}' -f $stageDir, $runAllow.ExitCode, ($runAllow.Output -join ' | '))

        # 3) ForbiddenBases всегда побеждает AllowedTestBases.
        $cfgForbidden = @{
            V8Bin = $fakeBin
            Server = 'sample-srv'
            Base = 'sample_prod_db'
            ProdBase = 'other_prod_db'
            ForbiddenBases = @('sample_prod_db')
            AllowedTestBases = @('sample_prod_db')
        }
        Check (-not (Test-GateAllowedTestBaseName -BaseName 'sample_prod_db' -Config $cfgForbidden)) 'ForbiddenBases обязан запрещать базу даже при наличии в AllowedTestBases'
        Check (-not (Test-GateMetaIbConfigRunnable -Config $cfgForbidden -RootDir $sbAllow)) 'meta-ib обязан отклонять ForbiddenBases даже при наличии в AllowedTestBases'

        $sbForbidRun = New-Sandbox ($Name + '-forbid-run') -Config @{
            File = ''
            Server = 'sample-srv'
            Base = 'sample_prod_db'
            ProdBase = 'other_prod_db'
            ForbiddenBases = @('sample_prod_db')
            AllowedTestBases = @('sample_prod_db')
        }
        $runForbid = Invoke-Script -Sandbox $sbForbidRun -Arguments '-OnNotGreen Keep'
        $forbidOut = $runForbid.Output -join [Environment]::NewLine
        Check ($runForbid.ExitCode -ne 0 -and $runForbid.Calls.Count -eq 0 -and $forbidOut -match 'ForbiddenBases') 'ForbiddenBases обязан блокировать run.ps1 даже при AllowedTestBases'

        # 4) ProdBase всегда побеждает AllowedTestBases.
        $cfgProd = @{
            V8Bin = $fakeBin
            Server = 'sample-srv'
            Base = 'sample_prod_db'
            ProdBase = 'sample_prod_db'
            ForbiddenBases = @()
            AllowedTestBases = @('sample_prod_db')
        }
        Check (-not (Test-GateAllowedTestBaseName -BaseName 'sample_prod_db' -Config $cfgProd)) 'ProdBase обязан блокировать базу даже при наличии в AllowedTestBases'
        Check (-not (Test-GateMetaIbConfigRunnable -Config $cfgProd -RootDir $sbAllow)) 'meta-ib обязан отклонять ProdBase даже при наличии в AllowedTestBases'

        $sbProdRun = New-Sandbox ($Name + '-prod-run') -Config @{
            File = ''
            Server = 'sample-srv'
            Base = 'sample_prod_db'
            ProdBase = 'sample_prod_db'
            ForbiddenBases = @()
            AllowedTestBases = @('sample_prod_db')
        }
        $runProd = Invoke-Script -Sandbox $sbProdRun -Arguments '-OnNotGreen Keep'
        $prodOut = $runProd.Output -join [Environment]::NewLine
        Check ($runProd.ExitCode -ne 0 -and $runProd.Calls.Count -eq 0 -and $prodOut -match 'ProdBase') 'ProdBase обязан блокировать run.ps1 даже при AllowedTestBases'
    }
}
