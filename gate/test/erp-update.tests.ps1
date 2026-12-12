#requires -Version 5.1
@(
    @{
        Name = 'erp-update-kit-and-backup-helpers'
        Text = 'Выбор .cfu/.cf по UpdInfo.txt и update.json, а также проверка свежести резервных копий *.bak'
        Run  = {
            param($Name)
            $sb = New-Sandbox $Name
            $Root = $sb
            $cfg = @{ ErpUpdatesDir = 'erp-updates' }
            $deployRoot = Join-Path $sb 'deploy'
            . (Join-Path $sb 'common.ps1')
            function Get-JsonValue {
                param($Object, [string]$Key, $Default)
                if ($null -eq $Object) { return $Default }
                $p = $Object.PSObject.Properties[$Key]
                if ($null -eq $p -or $null -eq $p.Value) { return $Default }
                return $p.Value
            }
            . (Join-Path $sb 'erp-update.ps1')

            $kitsDir = Join-Path $sb 'erp-updates'
            $k1 = Join-Path $kitsDir '2.5.22.186'
            New-Item -ItemType Directory -Path (Join-Path $k1 'ext') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $k1 '1cv8.cfu'), 'cfu', $utf8)
            [System.IO.File]::WriteAllText((Join-Path $k1 '1cv8.cf'), 'cf', $utf8)
            [System.IO.File]::WriteAllText((Join-Path $k1 'UpdInfo.txt'), "Version=2.5.22.186`r`nFromVersions=2.5.22.178;2.5.22.184`r`n", $utf8)
            [System.IO.File]::WriteAllText((Join-Path $k1 'ext\Адаптация.cfe'), 'cfe', $utf8)

            $found = @(Get-ErpUpdateKits -RootDir $kitsDir)
            Check ($found.Count -eq 1) ('ожидался 1 комплект, найдено: ' + $found.Count)
            Check ($found[0].TargetVersion -eq '2.5.22.186') 'неверная целевая версия из UpdInfo.txt'
            Check (@($found[0].ExtItems).Count -eq 1 -and $found[0].ExtItems[0].Name -eq 'Адаптация') 'не найдено расширение в ext\'

            $selFrom184 = Select-ErpUpdateKitFile -Kit $found[0] -CurrentVersion '2.5.22.184'
            Check ($selFrom184.Kind -eq 'cfu') 'для поддерживаемой версии должен выбираться .cfu'

            $selFrom149 = Select-ErpUpdateKitFile -Kit $found[0] -CurrentVersion '2.5.22.149'
            Check ($selFrom149.Kind -eq 'cf') 'для неподдерживаемой .cfu версии должен выбираться полный .cf'

            $bakDir = Join-Path $sb 'backups'
            New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
            $stEmpty = Get-ErpBackupStatus -BackupDir $bakDir -MaxAgeHours 4
            Check ($stEmpty.Status -eq 'missing') 'пустая папка бэкапов должна давать status=missing'

            $freshBak = Join-Path $bakDir 'sample_fresh.bak'
            [System.IO.File]::WriteAllText($freshBak, 'backup-data', $utf8)
            $stFresh = Get-ErpBackupStatus -BackupDir $bakDir -MaxAgeHours 4
            Check ($stFresh.Status -eq 'fresh') ('свежий .bak должен давать fresh, получено: ' + $stFresh.Status)

            [System.IO.File]::SetLastWriteTime($freshBak, (Get-Date).AddHours(-10))
            $stStale = Get-ErpBackupStatus -BackupDir $bakDir -MaxAgeHours 4
            Check ($stStale.Status -eq 'stale') ('устаревший .bak должен давать stale, получено: ' + $stStale.Status)
        }
    }
    @{
        Name = 'erp-update-temp-happy-path'
        Text = 'Обновление тестовой базы: порядок шагов, поимённое удаление EF_*, обработчики, снятие блокировок и запись маркера'
        Run  = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                File                        = ''
                Server                      = 'sample-srv'
                Base                        = 'sample_temp_test'
                ProdBase                    = 'sample_prod_db'
                ForbiddenBases              = @('sample_prod_db')
                DeployDeniedFrom            = 0
                DeployDeniedTo              = 0
                ReleaseJobsLock             = $true
                ErpUpdatesDir               = 'erp-updates'
                ErpUpdateHandlersTimeoutMin = 2
                ErpUpdateDeferredTimeoutMin = 2
            }
            $kitDir = Join-Path $sb 'erp-updates\2.5.22.186'
            New-Item -ItemType Directory -Path (Join-Path $kitDir 'ext') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir '1cv8.cf'), 'cf-payload', $utf8)
            [System.IO.File]::WriteAllText((Join-Path $kitDir 'ext\Адаптация.cfe'), 'cfe-payload', $utf8)

            $com = @{
                clusterHost = 'sample-srv'
                bases       = @{
                    sample_temp_test = @{
                        scheduledJobsDenied = $false
                        sessionsDenied      = $false
                        permissionCode      = ''
                        deniedMessage       = ''
                        config              = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions          = @(
                            @{ name = 'Адаптация'; version = '1.0.0.1'; hash = 'h1' }
                            @{ name = 'EF_00_00123456'; version = '1.0.0.1'; hash = 'hef' }
                        )
                        processings         = @()
                    }
                    sample_prod_db   = @{
                        scheduledJobsDenied = $false
                        sessionsDenied      = $false
                        permissionCode      = ''
                        deniedMessage       = ''
                        config              = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions          = @(@{ name = 'Адаптация'; version = '1.0.0.1'; hash = 'h1' })
                        processings         = @()
                    }
                }
                sessions = @()
            }

            $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ErpUpdateTemp -ErpUpdateKit 2.5.22.186 -ErpUpdateUnattended' -Com $com
            $outText = $res.Output -join [Environment]::NewLine
            Check ($res.ExitCode -eq 0) ("ожидался код 0, получен $($res.ExitCode): $outText")

            $calls = @($res.Calls)
            Check (@($calls | Where-Object { $_ -match '/UpdateCfg\s+' }).Count -eq 1) 'должен быть вызван /UpdateCfg'
            Check (@($calls | Where-Object { $_ -match '/UpdateDBCfg\s+' -and $_ -notmatch '-Extension' }).Count -ge 1) 'должен быть вызван /UpdateDBCfg основной конфигурации'
            Check (@($calls | Where-Object { $_ -match '/DeleteCfg\s+-Extension\s+EF_00_00123456' }).Count -eq 1) 'патч EF_* должен удаляться поимённо'
            Check (@($calls | Where-Object { $_ -match '/DeleteCfg.*-AllExtensions' }).Count -eq 0) 'НИКОГДА нельзя вызывать /DeleteCfg с -AllExtensions'
            Check (@($calls | Where-Object { $_ -match '/LoadCfg\s+.*Адаптация\.cfe.*-Extension\s+Адаптация' }).Count -eq 1) 'должно загрузиться расширение комплекта'
            Check (@($calls | Where-Object { $_ -match '/CheckCanApplyConfigurationExtensions' }).Count -eq 1) 'должна выполняться проверка применимости расширений'
            Check (@($calls | Where-Object { $_ -match 'erpupdate;action=confirmlegality' }).Count -eq 1) 'должно выполняться подтверждение легальности обновлений'
            Check (@($calls | Where-Object { $_ -match 'ЗапуститьОбновлениеИнформационнойБазы' -and $_ -notmatch 'ЗавершитьРаботуСистемы' }).Count -eq 1) 'монопольные обработчики должны запускаться без ЗавершитьРаботуСистемы'
            Check (@($calls | Where-Object { $_ -match 'erpupdate;action=deferred' }).Count -eq 1) 'должны запускаться отложенные обработчики'
            Check (@($calls | Where-Object { $_ -match 'canary;out=' }).Count -eq 1) 'должен выполняться канареечный вход'

            $markerFile = Join-Path $sb 'deploy\erp-update\temp-2.5.22.186.json'
            Check (Test-Path -LiteralPath $markerFile -PathType Leaf) 'после успешного обновления тестовой должен создаваться маркер temp-2.5.22.186.json'
            Check ($res.ComState.bases.sample_temp_test.sessionsDenied -eq $false) 'блокировка сеансов тестовой базы должна быть снята в finally'
            Check ($res.ComState.bases.sample_temp_test.scheduledJobsDenied -eq $false) 'при ReleaseJobsLock=$true запрет регламентных должен быть снят'
        }
    }
    @{
        Name = 'erp-update-temp-blocks-on-check-apply-fail'
        Text = 'Сбой /CheckCanApplyConfigurationExtensions останавливает обновление тестовой, снимает блокировки и не пишет маркер'
        Run  = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                File             = ''
                Server           = 'sample-srv'
                Base             = 'sample_temp_test'
                ProdBase         = 'sample_prod_db'
                ForbiddenBases   = @('sample_prod_db')
                DeployDeniedFrom = 0
                DeployDeniedTo   = 0
                ErpUpdatesDir    = 'erp-updates'
            }
            $kitDir = Join-Path $sb 'erp-updates\2.5.22.186'
            New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir '1cv8.cfu'), 'cfu-payload', $utf8)

            $com = @{
                clusterHost = 'sample-srv'
                bases       = @{
                    sample_temp_test = @{
                        scheduledJobsDenied = $false; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
                        config = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions = @(@{ name = 'Адаптация'; version = '1.0.0.1'; hash = 'h1' })
                        processings = @()
                    }
                    sample_prod_db   = @{
                        scheduledJobsDenied = $false; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
                        config = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions = @(); processings = @()
                    }
                }
                sessions = @()
            }
            $fake = @{
                designer = @(
                    @{ match = @('/CheckCanApplyConfigurationExtensions'); exit = 1; log = 'Несовместимый метод в расширении Адаптация' }
                )
            }
            $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ErpUpdateTemp -ErpUpdateKit 2.5.22.186 -ErpUpdateUnattended' -Fake $fake -Com $com
            Check ($res.ExitCode -ne 0) 'при падении CheckCanApplyConfigurationExtensions скрипт обязан завершиться с ошибкой'
            Check (@($res.Calls | Where-Object { $_ -match 'ЗапуститьОбновлениеИнформационнойБазы' }).Count -eq 0) 'после падения проверки применимости обработчики не должны запускаться'
            Check (-not (Test-Path -LiteralPath (Join-Path $sb 'deploy\erp-update\temp-2.5.22.186.json'))) 'маркер готовности не должен создаваться при ошибке'
            Check ($res.ComState.bases.sample_temp_test.sessionsDenied -eq $false) 'блокировка сеансов должна быть снята даже при аварии'
        }
    }
    @{
        Name = 'erp-update-temp-rejects-forbidden-base'
        Text = 'Обновление тестовой отказывается работать с базой из ForbiddenBases до любых вызовов 1С'
        Run  = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                File           = ''
                Server         = 'sample-srv'
                Base           = 'sample_prod_db'
                ProdBase       = 'sample_prod_db'
                ForbiddenBases = @('sample_prod_db')
                ErpUpdatesDir  = 'erp-updates'
            }
            $kitDir = Join-Path $sb 'erp-updates\2.5.22.186'
            New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir '1cv8.cfu'), 'cfu', $utf8)

            $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ErpUpdateTemp -ErpUpdateKit 2.5.22.186 -ErpUpdateUnattended'
            Check ($res.ExitCode -ne 0) 'обновление тестовой на базе из ForbiddenBases должно завершиться ошибкой'
            Check ($res.Calls.Count -eq 0) 'при нарушении ForbiddenBases не должно быть ни одного вызова 1С'
        }
    }
    @{
        Name = 'erp-update-prod-requires-temp-marker'
        Text = 'Обновление рабочей базы блокируется, если нет маркера успешного обновления тестовой базы'
        Run  = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{
                File             = ''
                Server           = 'sample-srv'
                Base             = 'sample_temp_test'
                ProdBase         = 'sample_prod_db'
                ForbiddenBases   = @('sample_prod_db')
                DeployDeniedFrom = 0
                DeployDeniedTo   = 0
                ErpUpdatesDir    = 'erp-updates'
            }
            $kitDir = Join-Path $sb 'erp-updates\2.5.22.186'
            New-Item -ItemType Directory -Path $kitDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir '1cv8.cfu'), 'cfu', $utf8)

            $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ErpUpdateProd -ErpUpdateKit 2.5.22.186 -ErpUpdateUnattended'
            $outText = $res.Output -join [Environment]::NewLine
            Check ($res.ExitCode -ne 0 -and $outText -match 'тестовой базы') ("без маркера тестовой обновление рабочей должно блокироваться: $outText")
            Check ($res.Calls.Count -eq 0) 'без маркера тестовой не должно быть вызовов 1С'
        }
    }
    @{
        Name = 'erp-update-prod-happy-path-backup-and-unlock'
        Text = 'Обновление рабочей базы при наличии маркера и свежего бэкапа: блокировки, обновление, канарейка, снятие блокировок и вход без /UC'
        Run  = {
            param($Name)
            $bakDir = Join-Path $workRoot ($Name + '_bak')
            New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $bakDir 'sample_prod.bak'), 'fresh-backup', $utf8)

            $sb = New-Sandbox $Name -Config @{
                File                        = ''
                Server                      = 'sample-srv'
                Base                        = 'sample_temp_test'
                ProdBase                    = 'sample_prod_db'
                ForbiddenBases              = @('sample_prod_db')
                DeployDeniedFrom            = 0
                DeployDeniedTo              = 0
                DeployWarnMinutes           = 0
                ErpUpdatesDir               = 'erp-updates'
                ErpUpdateBackupDir          = $bakDir
                ErpUpdateBackupMaxAgeHours  = 4
                ErpUpdatePostGitSync        = $false
                ErpUpdateHandlersTimeoutMin = 2
                ErpUpdateDeferredTimeoutMin = 2
            }
            $kitDir = Join-Path $sb 'erp-updates\2.5.22.186'
            New-Item -ItemType Directory -Path (Join-Path $kitDir 'ext') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir '1cv8.cf'), 'cf-payload', $utf8)
            [System.IO.File]::WriteAllText((Join-Path $kitDir 'ext\Адаптация.cfe'), 'cfe-payload', $utf8)

            # Предварительно создаём маркер успешного обновления тестовой
            $markerDir = Join-Path $sb 'deploy\erp-update'
            New-Item -ItemType Directory -Path $markerDir -Force | Out-Null
            $markerObj = @{ targetVersion = '2.5.22.186'; fromVersion = '2.5.22.149'; tempBase = 'sample_temp_test'; verifiedAt = '2026-12-12T01:00:00'; user = 'tester' }
            [System.IO.File]::WriteAllText((Join-Path $markerDir 'temp-2.5.22.186.json'), (ConvertTo-Json $markerObj), $utf8Bom)

            $com = @{
                clusterHost = 'sample-srv'
                bases       = @{
                    sample_temp_test = @{
                        scheduledJobsDenied = $false; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
                        config = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.186' }
                        extensions = @(@{ name = 'Адаптация'; version = '1.0.0.2'; hash = 'h2' })
                        processings = @()
                    }
                    sample_prod_db   = @{
                        scheduledJobsDenied = $false; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
                        config = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions = @(
                            @{ name = 'Адаптация'; version = '1.0.0.1'; hash = 'h1' }
                            @{ name = 'EF_99_000001'; version = '1.0.0.1'; hash = 'hef' }
                        )
                        processings = @()
                    }
                }
                sessions = @()
            }

            $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ErpUpdateProd -ErpUpdateKit 2.5.22.186 -ErpUpdateUnattended' -Com $com
            $outText = $res.Output -join [Environment]::NewLine
            Check ($res.ExitCode -eq 0) ("ожидался код 0, получен $($res.ExitCode): $outText")

            $calls = @($res.Calls)
            Check (@($calls | Where-Object { $_ -match '/UpdateCfg\s+' }).Count -eq 1) 'должен быть вызван /UpdateCfg на рабочей'
            Check (@($calls | Where-Object { $_ -match '/DeleteCfg\s+-Extension\s+EF_99_000001' }).Count -eq 1) 'патч EF_* на рабочей должен удаляться поимённо'
            Check (@($calls | Where-Object { $_ -match '/CheckCanApplyConfigurationExtensions' }).Count -eq 1) 'должна выполняться проверка применимости на рабочей'
            Check (@($calls | Where-Object { $_ -match 'canary;out=' }).Count -ge 2) 'должна пройти канарейка с /UC и контрольный вход без /UC'
            Check ($res.ComState.bases.sample_prod_db.sessionsDenied -eq $false) 'блокировка сеансов рабочей должна быть снята'
            Check ($res.ComState.bases.sample_prod_db.scheduledJobsDenied -eq $false) 'запрет регламентных заданий рабочей должен быть снят'
        }
    }
    @{
        Name = 'erp-update-menu-slots-unique'
        Text = 'В меню run.ps1 присутствуют слоты x (erpupdatetemp) и y (erpupdateprod), все клавиши уникальны'
        Run  = {
            param($Name)
            $runText = [System.IO.File]::ReadAllText((Join-Path $ciRoot 'run.ps1'), [System.Text.Encoding]::UTF8)
            $m = [regex]::Match($runText, '\$menuSlots\s*=\s*@\(([\s\S]*?)\)\s*\r?\n\s*try\s*\{')
            Check $m.Success 'не найден блок $menuSlots в run.ps1'
            $slots = [regex]::Matches($m.Groups[1].Value, "@\(\s*'([^']+)'\s*,\s*'([^']+)'\s*,\s*'([^']+)'\s*\)")
            $keys = @{}
            $ids = @{}
            foreach ($s in $slots) {
                $id = $s.Groups[1].Value
                $key = $s.Groups[3].Value
                Check (-not $keys.ContainsKey($key)) ("повтор клавиши меню: $key")
                Check (-not $ids.ContainsKey($id)) ("повтор слота меню: $id")
                $keys[$key] = $id
                $ids[$id] = $key
            }
            Check ($ids['erpupdatetemp'] -eq 'x') 'слот erpupdatetemp должен иметь клавишу x'
            Check ($ids['erpupdateprod'] -eq 'y') 'слот erpupdateprod должен иметь клавишу y'
        }
    }
    @{
        Name = 'erp-update-efd-and-zip-extract'
        Text = 'Потоковая распаковка 1cv8.efd из .zip и напрямую, пропуск 1cv8.dt, кэш .extracted и умный выбор updsetup vs setup1c'
        Run  = {
            param($Name)
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem

            $newEfdBytes = {
                param([object[]]$Files)
                $raw = New-Object System.IO.MemoryStream
                $bw = New-Object System.IO.BinaryWriter($raw)
                $bw.Write([uint32]1) # version
                $bw.Write([uint32]1) # langCount
                # 1 localized block: blockLen = 4 + 4 + 4 = 12
                $bw.Write([uint32]12)
                $bw.Write([uint32]2)
                $bw.Write([System.Text.Encoding]::Unicode.GetBytes('ru'))
                $bw.Write([uint32]$Files.Count)
                [uint32]$curOff = 0
                foreach ($f in $Files) {
                    $pBytes = [System.Text.Encoding]::Unicode.GetBytes([string]$f.RelPath)
                    $eLen = [uint32](4 + 4 + $pBytes.Length + 8 + 4 + 4)
                    $bw.Write($eLen)
                    $bw.Write([uint32]([string]$f.RelPath).Length)
                    $bw.Write($pBytes)
                    $bw.Write([uint64]0) # filetime
                    $bw.Write($curOff)
                    $bw.Write([uint32]$f.Bytes.Length)
                    $curOff += [uint32]$f.Bytes.Length
                }
                foreach ($f in $Files) { $bw.Write([byte[]]$f.Bytes) }
                $bw.Flush()
                $rawBytes = $raw.ToArray()
                $bw.Dispose(); $raw.Dispose()

                $comp = New-Object System.IO.MemoryStream
                $ds = New-Object System.IO.Compression.DeflateStream($comp, [System.IO.Compression.CompressionMode]::Compress, $true)
                $ds.Write($rawBytes, 0, $rawBytes.Length)
                $ds.Dispose()
                $out = $comp.ToArray()
                $comp.Dispose()
                return , $out
            }

            $newZipWithEfd = {
                param([string]$ZipPath, [byte[]]$EfdBytes)
                if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
                $zip = [System.IO.Compression.ZipFile]::Open($ZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
                try {
                    $e = $zip.CreateEntry('1cv8.efd')
                    $s = $e.Open()
                    $s.Write($EfdBytes, 0, $EfdBytes.Length)
                    $s.Dispose()
                    $e2 = $zip.CreateEntry('setup.exe')
                    $s2 = $e2.Open()
                    $s2.Write([byte[]]@(0x4D, 0x5A), 0, 2)
                    $s2.Dispose()
                }
                finally { $zip.Dispose() }
            }

            $sb = New-Sandbox $Name
            $Root = $sb
            $cfg = @{ ErpUpdatesDir = 'erp-updates' }
            $deployRoot = Join-Path $sb 'deploy'
            . (Join-Path $sb 'common.ps1')
            function Get-JsonValue {
                param($Object, [string]$Key, $Default)
                if ($null -eq $Object) { return $Default }
                $p = $Object.PSObject.Properties[$Key]
                if ($null -eq $p -or $null -eq $p.Value) { return $Default }
                return $p.Value
            }
            . (Join-Path $sb 'erp-update.ps1')

            $cfuBytes = [System.Text.Encoding]::UTF8.GetBytes('SYNTHETIC-CFU-PAYLOAD-2522186')
            $cfBytes = [System.Text.Encoding]::UTF8.GetBytes('SYNTHETIC-CF-PAYLOAD-2522186')
            $dtBytes = [System.Text.Encoding]::UTF8.GetBytes('LARGE-DEMO-DT-MUST-BE-SKIPPED')
            $updTxtBytes = [System.Text.Encoding]::UTF8.GetBytes("Version=2.5.22.186`r`nFromVersions=2.5.22.178;2.5.22.184`r`n")

            $efdUpd = & $newEfdBytes @(
                @{ RelPath = '1c\SampleCfg\2_5_22_186\1cv8.cfu'; Bytes = $cfuBytes }
                @{ RelPath = '1c\SampleCfg\2_5_22_186\UpdInfo.txt'; Bytes = $updTxtBytes }
            )
            $efdFull = & $newEfdBytes @(
                @{ RelPath = '1c\SampleCfg\2_5_22_186\1cv8.cf'; Bytes = $cfBytes }
                @{ RelPath = '1c\SampleCfg\2_5_22_186\1cv8.dt'; Bytes = $dtBytes }
            )

            # 1) Папка с обоими ZIP (updsetup + setup1c): для 2.5.22.184 берёт .cfu и НЕ распаковывает setup1c;
            # для 2.5.22.149 автоматически распаковывает setup1c и возвращает .cf, пропуская 1cv8.dt.
            $kitsDir = Join-Path $sb 'erp-updates'
            $kBoth = Join-Path $kitsDir '2.5.22.186'
            New-Item -ItemType Directory -Path $kBoth -Force | Out-Null
            & $newZipWithEfd (Join-Path $kBoth 'SampleCfg_2_5_22_186_updsetup.zip') $efdUpd
            & $newZipWithEfd (Join-Path $kBoth 'SampleCfg_2_5_22_186_setup1c.zip') $efdFull

            $found = @(Get-ErpUpdateKits -RootDir $kitsDir)
            Check ($found.Count -eq 1) ('ожидался 1 комплект, найдено: ' + $found.Count)
            Check ($found[0].TargetVersion -eq '2.5.22.186') 'версия комплекта должна определяться из 1cv8.efd'
            Check (@($found[0].DistSources).Count -eq 2) 'должны найтись оба .zip источника'

            $kit184 = Expand-ErpUpdateKitSources -Kit $found[0] -CurrentVersion '2.5.22.184'
            $sel184 = Select-ErpUpdateKitFile -Kit $kit184 -CurrentVersion '2.5.22.184'
            Check ($sel184.Kind -eq 'cfu') 'для 2.5.22.184 должен выбраться .cfu'
            Check ([System.IO.File]::ReadAllText($sel184.Path) -ceq 'SYNTHETIC-CFU-PAYLOAD-2522186') 'содержимое 1cv8.cfu должно совпасть побайтово'
            Check (-not (Test-Path -LiteralPath (Join-Path $kBoth '.extracted\1cv8.cf'))) 'при подходящем .cfu полный setup1c.zip не должен распаковываться'

            # Повторный вызов попадает в кэш (mtime файла не меняется).
            $cfuTimeBefore = (Get-Item -LiteralPath $sel184.Path).LastWriteTimeUtc
            Start-Sleep -Milliseconds 50
            $null = Expand-ErpUpdateKitSources -Kit $kit184 -CurrentVersion '2.5.22.184'
            Check ((Get-Item -LiteralPath $sel184.Path).LastWriteTimeUtc -eq $cfuTimeBefore) 'повторный вызов должен использовать кэш .extracted'

            # Для 2.5.22.149 (нет в UpdInfo.txt) гейт сам распаковывает setup1c.zip и берёт 1cv8.cf, пропуская 1cv8.dt.
            $kit149 = Expand-ErpUpdateKitSources -Kit $kit184 -CurrentVersion '2.5.22.149'
            $sel149 = Select-ErpUpdateKitFile -Kit $kit149 -CurrentVersion '2.5.22.149'
            Check ($sel149.Kind -eq 'cf') 'для 2.5.22.149 должен выбраться .cf'
            Check ([System.IO.File]::ReadAllText($sel149.Path) -ceq 'SYNTHETIC-CF-PAYLOAD-2522186') 'содержимое 1cv8.cf должно совпасть побайтово'
            Check (-not (Test-Path -LiteralPath (Join-Path $kBoth '.extracted\1cv8.dt'))) 'демо-база 1cv8.dt не должна извлекаться'

            # 2) Прямой файл 1cv8.efd во вложенной папке (распакованное содержимое архива 1С).
            $kRaw = Join-Path $kitsDir 'raw-efd\unpacked_dist'
            New-Item -ItemType Directory -Path $kRaw -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $kRaw '1cv8.efd'), $efdFull)
            $found2 = @(Get-ErpUpdateKits -RootDir $kitsDir | Where-Object { $_.Name -eq 'raw-efd' })
            Check ($found2.Count -eq 1) 'комплект с 1cv8.efd во вложенной папке должен находиться'
            $kitRaw = Expand-ErpUpdateKitSources -Kit $found2[0] -CurrentVersion '2.5.22.149'
            $selRaw = Select-ErpUpdateKitFile -Kit $kitRaw -CurrentVersion '2.5.22.149'
            Check ($selRaw.Kind -eq 'cf' -and [System.IO.File]::ReadAllText($selRaw.Path) -ceq 'SYNTHETIC-CF-PAYLOAD-2522186') 'распаковка прямого 1cv8.efd должна дать точный 1cv8.cf'
        }
    }
    @{
        Name = 'erp-update-temp-from-dist-zip'
        Text = 'Сквозное обновление тестовой базы, когда в папке комплекта лежит только .zip дистрибутив 1С (с 1cv8.efd внутри)'
        Run  = {
            param($Name)
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem

            $sb = New-Sandbox $Name -Config @{
                File                        = ''
                Server                      = 'sample-srv'
                Base                        = 'sample_temp_test'
                ProdBase                    = 'sample_prod_db'
                ForbiddenBases              = @('sample_prod_db')
                DeployDeniedFrom            = 0
                DeployDeniedTo              = 0
                ReleaseJobsLock             = $true
                ErpUpdatesDir               = 'erp-updates'
                ErpUpdateHandlersTimeoutMin = 2
                ErpUpdateDeferredTimeoutMin = 2
            }
            $kitDir = Join-Path $sb 'erp-updates\2.5.22.186'
            New-Item -ItemType Directory -Path (Join-Path $kitDir 'ext') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $kitDir 'ext\Адаптация.cfe'), 'cfe-payload', $utf8)

            # Собираем реальный 1cv8.efd внутри setup1c.zip
            $cfBytes = [System.Text.Encoding]::UTF8.GetBytes('FAKE-CF-FROM-DIST-ZIP')
            $raw = New-Object System.IO.MemoryStream
            $bw = New-Object System.IO.BinaryWriter($raw)
            $bw.Write([uint32]1); $bw.Write([uint32]0); $bw.Write([uint32]1)
            $rel = '1c\SampleCfg\2_5_22_186\1cv8.cf'
            $pBytes = [System.Text.Encoding]::Unicode.GetBytes($rel)
            $bw.Write([uint32](4 + 4 + $pBytes.Length + 8 + 4 + 4))
            $bw.Write([uint32]$rel.Length); $bw.Write($pBytes)
            $bw.Write([uint64]0); $bw.Write([uint32]0); $bw.Write([uint32]$cfBytes.Length)
            $bw.Write($cfBytes); $bw.Flush()
            $rawArr = $raw.ToArray(); $bw.Dispose(); $raw.Dispose()
            $comp = New-Object System.IO.MemoryStream
            $ds = New-Object System.IO.Compression.DeflateStream($comp, [System.IO.Compression.CompressionMode]::Compress, $true)
            $ds.Write($rawArr, 0, $rawArr.Length); $ds.Dispose()
            $efdArr = $comp.ToArray(); $comp.Dispose()

            $zipPath = Join-Path $kitDir 'SampleCfg_2_5_22_186_setup1c.zip'
            $zip = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $zip.CreateEntry('1cv8.efd'); $s = $e.Open(); $s.Write($efdArr, 0, $efdArr.Length); $s.Dispose()
            }
            finally { $zip.Dispose() }

            $com = @{
                clusterHost = 'sample-srv'
                bases       = @{
                    sample_temp_test = @{
                        scheduledJobsDenied = $false; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
                        config = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions = @(@{ name = 'Адаптация'; version = '1.0.0.1'; hash = 'h1' })
                        processings = @()
                    }
                    sample_prod_db   = @{
                        scheduledJobsDenied = $false; sessionsDenied = $false; permissionCode = ''; deniedMessage = ''
                        config = @{ name = 'ERP'; synonym = 'ERP'; version = '2.5.22.149' }
                        extensions = @(@{ name = 'Адаптация'; version = '1.0.0.1'; hash = 'h1' })
                        processings = @()
                    }
                }
                sessions = @()
            }

            $res = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-ErpUpdateTemp -ErpUpdateKit 2.5.22.186 -ErpUpdateUnattended' -Com $com
            $outText = $res.Output -join [Environment]::NewLine
            Check ($res.ExitCode -eq 0) ("ожидался код 0, получен $($res.ExitCode): $outText")
            Check (@($res.Calls | Where-Object { $_ -match '/UpdateCfg\s+.*\.extracted\\1cv8\.cf' }).Count -eq 1) '/UpdateCfg должен получить извлечённый .extracted\1cv8.cf'
            Check (Test-Path -LiteralPath (Join-Path $sb 'deploy\erp-update\temp-2.5.22.186.json')) 'должен записаться маркер temp-2.5.22.186.json'
        }
    }
)
