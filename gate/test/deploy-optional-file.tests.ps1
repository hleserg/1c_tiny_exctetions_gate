#requires -Version 5.1
function Invoke-DeployOptionalFileGroup {
    param([string]$Name, [string[]]$Scenarios)
    $checkedState = $null
    foreach ($scenario in $Scenarios) {
        $replace = $scenario -in @('replace','linked','legacy','chain','files')
        $config = $deployConfig.Clone()
        $config['ActionsRegister'] = 'ВыполненныеДействия'
        $config['HistoryRegister'] = 'ЖурналОбновлений'
        $sb = New-Sandbox "$Name-$scenario" -Config $config
        $dir = Join-Path $sb 'runs\20261117-090000'
        $actionDir = New-Item -ItemType Directory -Path (Join-Path $dir 'actions') -Force
        $epf = Join-Path $actionDir.FullName 'ДействияПослеОбновления.epf'
        [IO.File]::WriteAllBytes($epf, [byte[]]@(65,66))
        $ids = @('20261117-01-Первое','20261117-02-Печать')
        $current = New-PrintProcessing '17.1' $printNew
        $previous = New-PrintProcessing '16.1' $printOld
        foreach ($item in @($current,$previous)) {
            $item.ref = '50000000-0000-0000-0000-000000000010'
            $item.kind = 'Отчет'
        }
        $com = New-ComState -ProdHash 'h2' -TempProcessings @($current) -ProdProcessings @($previous)
        $com.useRegistrationReceipt = $true
        # Снимок проверенного отчёта одинаков до сценарных правок: снимаем 1 раз на группу вместо повтора в каждом сценарии.
        if ($null -eq $checkedState) {
            $snapFile = Join-Path $sb 'snapshot.json'
            $snap = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Arguments ('-SnapshotTemp "{0}"' -f $snapFile) -Com $com
            Check ($snap.ExitCode -eq 0) 'ошибка снимка проверенного отчёта'
            if (Test-Path -LiteralPath $snapFile) {
                $checkedState = [IO.File]::ReadAllText($snapFile) | ConvertFrom-Json
            }
        }
        $verdict = @{ baseKey='erp_temp_test'; verdict='GREEN'; kit=''; steps=@(); kitDecision=''; gateVersion='test'
            requestedActionIds=$ids; verifiedActions=@{ ids=$ids; sha256=(Get-FileHash $epf).Hash; commit=''; branch=''; done=$config.ActionsRegister; history=$config.HistoryRegister }
            checkedState=$checkedState
            kitProcessings=@(@{objectName='Печать';targetRef=$current.ref;newVersion='17.1';isReport=$true}) }
        $verdict.verifiedActions.dependencies = @{}
        $verdict.verifiedActions.dependencies[$ids[0]] = @('extension/Адаптация')
        $verdict.verifiedActions.dependencies[$ids[1]] = @('processing/Печать')
        if ($scenario -eq 'linked') { $verdict.verifiedActions.dependencies[$ids[1]] += 'extension/Адаптация' }
        if ($scenario -eq 'chain') {
            $verdict.verifiedActions.dependencies[$ids[0]] = @('processing/Печать')
            $verdict.verifiedActions.dependencies[$ids[1]] = @('extension/Адаптация', ('after/' + $ids[0]))
        }
        if ($scenario -eq 'already') {
            $verdict.verifiedActions.dependencies[$ids[0]] = @('processing/Печать','extension/Адаптация')
            $verdict.verifiedActions.dependencies[$ids[1]] = @('after/' + $ids[0])
            $com.bases.erp_base.doneActions = @($ids[0])
        }
        if ($scenario -eq 'legacy') { $verdict.verifiedActions.Remove('dependencies') }
        if ($scenario -eq 'actions') {
            $verdict.verifiedActions.dependencies[$ids[0]] = @()
            $com.bases.erp_base.extensions[0].hash = 'previous'
        }
        if ($scenario -eq 'files') { $com.bases.erp_base.extensions[0].hash = 'previous' }
        [IO.File]::WriteAllText((Join-Path $dir 'verdict.json'), ($verdict | ConvertTo-Json -Depth 8), $utf8)
        $pick = @()
        if ($scenario -eq 'replace') { $pick = @(0) }
        $answers = @(
            @{Kind='one'; Header='Обновление erp_base'; Item='^Обновить все расширения'},
            @{Kind='many'; Header='Какие внешние обработки'; Indexes=$pick}, $deployNameAnswer)
        if ($scenario -eq 'actions') { $answers = @(@{Kind='one';Header='Обновление erp_base';Item='^Выполнить только проверенные действия'},$deployNameAnswer) }
        if ($scenario -eq 'files') {
            $answers = @(@{Kind='one';Header='Обновление erp_base';Item='^Обновить выбранные расширения'},
                @{Kind='many';Header='расширения загрузить';Indexes=@()},@{Kind='many';Header='Какие внешние обработки';Indexes=@(0)},$deployNameAnswer)
        }
        $result = Invoke-Script -Sandbox $sb -Script 'deploy.ps1' -Com $com -Fake @{regepf=@(@{status='done'; old=$printOld; objversion='17.1'})} -Answers $answers
        Check ($result.ExitCode -eq 0 -and $result.Unexpected.Count -eq 0) ("сценарий {0}: {1}" -f $scenario,($result.Unexpected -join ', '))
        Check (((Get-Calls $result @('/UpdateDBCfg','-Extension Адаптация')).Count -gt 0) -eq ($scenario -notin @('actions','files'))) 'установка расширений отличается от выбора оператора'
        $record = Get-DeployRecord $sb
        Check ($null -ne $record -and $record.outcome -eq 'updated') 'нет итога применения расширения'
        if ($null -eq $record) { continue }
        $backup = @(Get-ChildItem (Join-Path $record.Dir 'processings\prod') -Filter 'Печать.erf' -Recurse)
        Check ($backup.Count -eq 1 -and [IO.File]::ReadAllText($backup[0].FullName) -ceq $printOld) 'нет исходного файла отчёта'
        $card = @($result.ComState.bases.erp_base.processings | Where-Object objName -eq 'Печать')
        if ($replace) {
            Check ($card.Count -eq 1 -and $card[0].content -eq $printNew) 'проверенный файл не записан в исходную карточку'
            Check (@($result.Calls | Where-Object { $_.Line -match 'actions;in=' }).Count -eq 1) 'действия после замены не выполнены'
        } else {
            Check ($card.Count -eq 1 -and $card[0].content -eq $printOld) 'снятая галочка изменила рабочий файл'
        }
        $wanted = if ($scenario -eq 'files') { $ids[1] } elseif ($replace -or $scenario -eq 'already') { $ids -join '|' } else { $ids[0] }
        Check (($record.actions.ids -join '|') -ceq $wanted) 'состав выполненных действий не соответствует установленным объектам'
        if (-not $replace -and $scenario -ne 'already') {
            Check ($record.deferredActions.PSObject.Properties.Name -contains $ids[1]) 'отложенное действие потеряно'
            Check (-not (Test-Path (Join-Path $dir 'released.txt'))) 'частичный выпуск отмечен как полный'
        }
    }
}

@(
    @{
        Name = 'deploy-optional-file-core'
        Text = 'Оператор сохраняет рабочий отчёт или заменяет его с резервной копией (skip, replace, linked, legacy).'
        Run = {
            param($Name)
            Invoke-DeployOptionalFileGroup -Name $Name -Scenarios @('skip', 'replace', 'linked', 'legacy')
        }
    },
    @{
        Name = 'deploy-optional-file-modes'
        Text = 'Оператор применяет выборочный выпуск отчёта и цепочки действий (actions, already, chain, files).'
        Run = {
            param($Name)
            Invoke-DeployOptionalFileGroup -Name $Name -Scenarios @('actions', 'already', 'chain', 'files')
        }
    }
)
