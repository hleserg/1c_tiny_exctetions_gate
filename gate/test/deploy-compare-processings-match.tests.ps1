#requires -Version 5.1

@(
    @{
        Name = 'deploy-compare-processings-match'
        Text = 'однозначные действующие карточки с разными ссылками сопоставляются, архивные Отключена не мешают, а пропущенные видны полностью'
        Run = {
            param($Name)
            $module = New-ContractDeployModule
            & $module {
                function Write-Line { param($Text, $Color) }
                function Write-RunLog { param($Text) }
                $vendorProcessings = @()
                $retainedVendorProcessings = @{}

                $refA = '10000000-0000-0000-0000-000000000001'
                $refB = '20000000-0000-0000-0000-000000000002'
                $refArchTemp = '10000000-0000-0000-0000-000000000099'
                $refArchProd = '20000000-0000-0000-0000-000000000099'
                $refExtraActive = '20000000-0000-0000-0000-000000000003'

                # 1. 1 действующая в temp (1.10.0, refA) vs 1 действующая в prod (1.9.6, refB), разные хеши.
                $t1 = [pscustomobject]@{ ObjName='Обработка1'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.10.0'; Title='Обработка 1'; File='Обработка1.epf'; Hash='AA-11'; Use='Используется'; Deleted=$false }
                $p1 = [pscustomobject]@{ ObjName='Обработка1'; Ref=$refB; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.9.6'; Title='Обработка 1'; File='Обработка1.epf'; Hash='BB-22'; Use='Используется'; Deleted=$false }
                $skipped1 = New-Object System.Collections.Generic.List[string]
                $res1 = Compare-Processings @{ Items = @($t1) } @{ Items = @($p1) } -Skipped $skipped1
                if ($res1.Count -ne 1) { throw ("кейс 1: ждали 1 элемент на обновление, получили {0}" -f $res1.Count) }
                if ($skipped1.Count -ne 0) { throw ("кейс 1: не ждали пропусков, получили {0}" -f $skipped1.Count) }
                if ($res1[0].RefAtComparison -ne $refB) { throw ("кейс 1: целевой RefAtComparison должен быть {0}, получен {1}" -f $refB, $res1[0].RefAtComparison) }
                if ($res1[0].TempRef -ne $refA) { throw ("кейс 1: TempRef должен быть {0}, получен {1}" -f $refA, $res1[0].TempRef) }
                if ($res1[0].ExpectedTargetHash -ne 'bb22') { throw ("кейс 1: ExpectedTargetHash={0}, ждали bb22" -f $res1[0].ExpectedTargetHash) }
                if ($res1[0].Text -notmatch '1\.9\.6\s*→\s*1\.10\.0' -or $res1[0].Text -notmatch 'разные ссылки') {
                    throw ("кейс 1: неверное описание '{0}'" -f $res1[0].Text)
                }

                # 2. 1 действующая в temp vs 1 действующая в prod с разными ссылками, но одинаковым хешем.
                $t2 = [pscustomobject]@{ ObjName='Обработка1'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.9.6'; Title='Обработка 1'; File='Обработка1.epf'; Hash='BB-22'; Use='Используется'; Deleted=$false }
                $skipped2 = New-Object System.Collections.Generic.List[string]
                $res2 = Compare-Processings @{ Items = @($t2) } @{ Items = @($p1) } -Skipped $skipped2
                if ($res2.Count -ne 0 -or $skipped2.Count -ne 0) {
                    throw ("кейс 2: одинаковый файл не должен обновляться или попадать в пропуски (res={0}, skip={1})" -f $res2.Count, $skipped2.Count)
                }

                # 3. Действующая + дубль Отключена в temp и prod (совпадающий активный Ref), другой хеш.
                $t3a = [pscustomobject]@{ ObjName='Обработка2'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='2.0'; Title='Обработка 2'; File='Обработка2.epf'; Hash='AA-20'; Use='Используется'; Deleted=$false }
                $t3d = [pscustomobject]@{ ObjName='Обработка2'; Ref=$refArchTemp; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.0'; Title='Архив'; File='Обработка2.epf'; Hash='AA-10'; Use='Отключена'; Deleted=$false }
                $p3a = [pscustomobject]@{ ObjName='Обработка2'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.9'; Title='Обработка 2'; File='Обработка2.epf'; Hash='BB-19'; Use='Используется'; Deleted=$false }
                $p3d = [pscustomobject]@{ ObjName='Обработка2'; Ref=$refArchProd; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.0'; Title='Архив'; File='Обработка2.epf'; Hash='CC-10'; Use='Отключена'; Deleted=$false }
                $skipped3 = New-Object System.Collections.Generic.List[string]
                $res3 = Compare-Processings @{ Items = @($t3a, $t3d) } @{ Items = @($p3a, $p3d) } -Skipped $skipped3
                if ($res3.Count -ne 1 -or $skipped3.Count -ne 0 -or $res3[0].RefAtComparison -ne $refA) {
                    throw ("кейс 3: архивные дубли Отключена помешали активной карточке (res={0}, skip={1})" -f $res3.Count, $skipped3.Count)
                }

                # 4. Действующая + Отключена в temp (active refA) vs 1 действующая в prod (refB), другой хеш.
                $t4a = [pscustomobject]@{ ObjName='Обработка3'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='3.1'; Title='Обработка 3'; File='Обработка3.epf'; Hash='AA-31'; Use='Используется'; Deleted=$false }
                $t4d = [pscustomobject]@{ ObjName='Обработка3'; Ref=$refArchTemp; FileUpdatedAt=''; CardUpdatedAt=''; Version='1.0'; Title='Архив'; File='Обработка3.epf'; Hash='AA-10'; Use='Отключена'; Deleted=$false }
                $p4a = [pscustomobject]@{ ObjName='Обработка3'; Ref=$refB; FileUpdatedAt=''; CardUpdatedAt=''; Version='3.0'; Title='Обработка 3'; File='Обработка3.epf'; Hash='BB-30'; Use='Используется'; Deleted=$false }
                $skipped4 = New-Object System.Collections.Generic.List[string]
                $res4 = Compare-Processings @{ Items = @($t4a, $t4d) } @{ Items = @($p4a) } -Skipped $skipped4
                if ($res4.Count -ne 1 -or $skipped4.Count -ne 0 -or $res4[0].RefAtComparison -ne $refB -or $res4[0].TempRef -ne $refA) {
                    throw ("кейс 4: активная temp с архивным дублем не сопоставилась с единственной активной prod (res={0}, skip={1})" -f $res4.Count, $skipped4.Count)
                }

                # 5. 1 действующая в temp (refA) vs 1 Отключена в prod (refB) -> НЕ перезаписывать, оставить в пропущенных с деталями.
                $t5 = [pscustomobject]@{ ObjName='ОбработкаОткл'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='5.1'; Title='Откл тест'; File='ОбработкаОткл.epf'; Hash='AA-51'; Use='Используется'; Deleted=$false }
                $p5 = [pscustomobject]@{ ObjName='ОбработкаОткл'; Ref=$refB; FileUpdatedAt=''; CardUpdatedAt=''; Version='5.0'; Title='Откл тест'; File='ОбработкаОткл.epf'; Hash='BB-50'; Use='Отключена'; Deleted=$false }
                $skipped5 = New-Object System.Collections.Generic.List[string]
                $res5 = Compare-Processings @{ Items = @($t5) } @{ Items = @($p5) } -Skipped $skipped5
                if ($res5.Count -ne 0 -or $skipped5.Count -ne 1) {
                    throw ("кейс 5: карточка Отключена в prod должна оставаться в пропущенных (res={0}, skip={1})" -f $res5.Count, $skipped5.Count)
                }
                if ($skipped5[0] -notmatch 'ОбработкаОткл' -or $skipped5[0] -notmatch '5\.1' -or $skipped5[0] -notmatch '5\.0' -or $skipped5[0] -notmatch $refA -or $skipped5[0] -notmatch $refB) {
                    throw ("кейс 5: в строке пропуска не хватает имени, версий или ссылок: '{0}'" -f $skipped5[0])
                }

                # 6. 2 действующих дубля в prod -> остаётся в пропущенных с деталями.
                $p6a = [pscustomobject]@{ ObjName='ДубльАкт'; Ref=$refB; FileUpdatedAt=''; CardUpdatedAt=''; Version='6.0'; Title='Дубль 1'; File='ДубльАкт.epf'; Hash='BB-60'; Use='Используется'; Deleted=$false }
                $p6b = [pscustomobject]@{ ObjName='ДубльАкт'; Ref=$refExtraActive; FileUpdatedAt=''; CardUpdatedAt=''; Version='6.1'; Title='Дубль 2'; File='ДубльАкт.epf'; Hash='BB-61'; Use='Используется'; Deleted=$false }
                $t6 = [pscustomobject]@{ ObjName='ДубльАкт'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='6.2'; Title='Дубль'; File='ДубльАкт.epf'; Hash='AA-62'; Use='Используется'; Deleted=$false }
                $skipped6 = New-Object System.Collections.Generic.List[string]
                $res6 = Compare-Processings @{ Items = @($t6) } @{ Items = @($p6a, $p6b) } -Skipped $skipped6
                if ($res6.Count -ne 0 -or $skipped6.Count -lt 1) {
                    throw ("кейс 6: 2 действующих карточки в prod должны оставаться в пропущенных (res={0}, skip={1})" -f $res6.Count, $skipped6.Count)
                }
                if ($skipped6[0] -notmatch 'ДубльАкт' -or $skipped6[0] -notmatch '6\.2') {
                    throw ("кейс 6: в строке пропуска не хватает имени или версии: '{0}'" -f $skipped6[0])
                }

                # 6б. Совпадает Ref, но в prod у этой ссылки другое имя объекта, а карточек с именем из temp нет (StrictMode 2.0).
                $t6b = [pscustomobject]@{ ObjName='НовоеИмя'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='7.1'; Title='Новое имя'; File='НовоеИмя.epf'; Hash='AA-71'; Use='Используется'; Deleted=$false }
                $p6b_other = [pscustomobject]@{ ObjName='СтароеИмя'; Ref=$refA; FileUpdatedAt=''; CardUpdatedAt=''; Version='7.0'; Title='Старое имя'; File='СтароеИмя.epf'; Hash='BB-70'; Use='Используется'; Deleted=$false }
                $skipped6b = New-Object System.Collections.Generic.List[string]
                $res6b = Compare-Processings @{ Items = @($t6b) } @{ Items = @($p6b_other) } -Skipped $skipped6b
                if ($res6b.Count -ne 0 -or $skipped6b.Count -ne 1 -or $skipped6b[0] -notmatch 'СтароеИмя' -or $skipped6b[0] -notmatch '7\.1') {
                    throw ("кейс 6б: совпадение Ref с другим именем объекта должно попадать в пропущенные (res={0}, skip={1})" -f $res6b.Count, $skipped6b.Count)
                }
            }

            # 7. Сквозной deploy.ps1 -StatusOnly с пропущенной обработкой: видна и в консоли, и в отчёте операции, и в «ЧТО ДАЛЬШЕ».
            $sb = New-ReportingDeploySandbox ($Name + '-status')
            $tOff = New-PrintProcessing '2.0' $printNew
            $tOff.objName = 'ПропущеннаяФорма'
            $tOff.title = 'Пропущенная форма'
            $tOff.ref = '30000000-0000-0000-0000-000000000001'
            $tOff.use = 'Используется'

            $pOff = New-PrintProcessing '1.5' $printOld
            $pOff.objName = 'ПропущеннаяФорма'
            $pOff.title = 'Пропущенная форма'
            $pOff.ref = '40000000-0000-0000-0000-000000000002'
            $pOff.use = 'Отключена'

            $com = New-ComState -TempProcessings @($tOff) -ProdProcessings @($pOff)
            $r = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments '-StatusOnly' -Com $com
            Check ($r.ExitCode -eq 0 -and -not $r.TimedOut) ("deploy -StatusOnly завершился с кодом {0}" -f $r.ExitCode)
            $outText = $r.Output -join "`n"
            Check ($outText -match 'ПропущеннаяФорма' -and $outText -match '2\.0' -and $outText -match '1\.5') 'в консоли -StatusOnly нет имени или версий пропущенной обработки'
            Check ($outText -match 'НЕ войдут в обновление') 'в разделе ЧТО ДАЛЬШЕ нет предупреждения о пропущенных обработках'
            Check-OperationDispatch $sb 'status' 'completed' @('ПропущеннаяФорма', '2\.0', '1\.5', 'НЕ войдут в обновление')
        }
    }
)