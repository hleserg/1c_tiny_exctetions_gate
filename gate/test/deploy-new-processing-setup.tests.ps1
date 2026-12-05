#requires -Version 5.1
@{
    Name = 'deploy-new-processing-setup'
    Text = 'При добавлении новой обработки переносятся расписания из temp и включаются сигналы настройки, а при обновлении существующей расписание и настройки рабочей не трогаются.'
    Run = {
        param($Name)

        # 1. Добавление новой обработки: перенос расписания (newmeta=) + заметный сигнал, письмо и задача.
        $config1 = $deployConfig.Clone()
        $config1['NewProcessingNotifyEmail'] = 's.hlebnikov@almazgeobur.ru'
        $config1['NewProcessingNotifyUser'] = 'Хлебников Сергей Юрьевич'
        $sb1 = New-Sandbox "$Name-new" -Config $config1
        $dir1 = Join-Path $sb1 'runs\20261205-030000'
        New-Item -ItemType Directory -Path $dir1 -Force | Out-Null
        $verdict1 = @{
            baseKey='erp_temp_test'; verdict='GREEN'; kit=''; steps=@(); kitDecision=''; gateVersion='test'
            checkedState=@{ base='erp_temp_test'; extensions=@(@{name='Адаптация'; hash='h2'}) }
        }
        [IO.File]::WriteAllText((Join-Path $dir1 'verdict.json'), ($verdict1 | ConvertTo-Json -Depth 6), $utf8)

        $newProc = New-PrintProcessing '20261205.2' $printNew
        $newProc.ref = '50000000-0000-0000-0000-000000000099'
        $newProc.kind = 'Дополнительная обработка'
        $newProc | Add-Member -NotePropertyName schedules -NotePropertyValue @(@{
            guid = '88000000-0000-0000-0000-000000000001'
            commandId = 'ВыгрузитьТелеметрию'
            presentation = 'Выгрузить телеметрию'
            enabled = $true
            scheduleData = '{"#",28193e3e-test}'
            scheduleText = 'каждый день; каждые 3600 секунды'
        }) -Force
        $com1 = New-ComState -ProdHash 'h2' -TempProcessings @($newProc) -ProdProcessings @()
        $answers1 = @(
            @{Kind='one'; Header='Обновление erp_base'; Item='^Обновить все расширения'},
            @{Kind='many'; Header='Какие внешние обработки'; Indexes=@(0)},
            $deployNameAnswer
        )
        $fakeResp1 = @{
            regepf = @(@{
                status='done'; isnew='1'; ref=$newProc.ref; objversion='20261205.2'; oldversion=''
                needssetup='1'; setupreason='регламентных команд: 1, есть форма/настройки (1)'
                schedulesapplied='ВыгрузитьТелеметрию=вкл (каждый день; каждые 3600 секунды)'
                notifymail='ok:s.hlebnikov@almazgeobur.ru'
                notifytask='ok:00000000-0000-0000-0000-000000000777'
            })
        }
        $res1 = Invoke-Script -Sandbox $sb1 -Script 'deploy.ps1' -Com $com1 -Fake $fakeResp1 -Answers $answers1
        Check ($res1.ExitCode -eq 0 -and $res1.Unexpected.Count -eq 0) ("сценарий new: $($res1.Unexpected -join ', ')")
        $newMetaCalls = @(Get-Calls $res1 @('regepf;', 'newmeta='))
        Check ($newMetaCalls.Count -eq 1) "ожидался параметр newmeta= при добавлении новой обработки, получено: $($newMetaCalls.Count)"

        $rec1 = Get-DeployRecord $sb1
        Check ($null -ne $rec1 -and $rec1.outcome -eq 'updated') 'нет deploy.json для новой обработки'
        $metaFile = Join-Path $rec1.Dir 'epf\Печать\new-meta.json'
        Check (Test-Path -LiteralPath $metaFile) "не создан файл $metaFile"
        if (Test-Path -LiteralPath $metaFile) {
            $metaObj = [IO.File]::ReadAllText($metaFile, $utf8) | ConvertFrom-Json
            Check ($metaObj.notifyEmail -eq 's.hlebnikov@almazgeobur.ru') 'не передан notifyEmail в new-meta.json'
            Check ($metaObj.notifyUser -eq 'Хлебников Сергей Юрьевич') 'не передан notifyUser в new-meta.json'
            Check (@($metaObj.schedules).Count -eq 1 -and $metaObj.schedules[0].commandId -eq 'ВыгрузитьТелеметрию' -and [bool]$metaObj.schedules[0].enabled -and $metaObj.schedules[0].scheduleData -eq '{"#",28193e3e-test}') 'расписание из temp не попало в new-meta.json'
        }
        $summaryText = [IO.File]::ReadAllText((Join-Path $rec1.Dir 'summary.txt'), $utf8)
        Check ($summaryText.Contains('[!] Настроить новую обработку Печать')) 'предупреждение о настройке отсутствует в summary.txt'
        $articleText = [IO.File]::ReadAllText((Join-Path $rec1.Dir 'article.html'), $utf8)
        Check ($articleText.Contains('Требуется настройка новой обработки:')) 'блок настройки отсутствует в article.html'
        $outText1 = $res1.Output -join "`n"
        Check ($outText1.Contains('НУЖНА НАСТРОЙКА') -and $outText1.Contains('НОВЫЕ ОБРАБОТКИ ТРЕБУЮТ НАСТРОЙКИ')) 'сигнал настройки отсутствует в выводе гейта'
        Check ($rec1.processings.Count -eq 1 -and [bool]$rec1.processings[0].needsSetup -and $rec1.processings[0].notifyMail -eq 'ok:s.hlebnikov@almazgeobur.ru' -and $rec1.processings[0].notifyTask -like 'ok:*') 'поля needsSetup/notify не записаны в deploy.json'

        # 2. Обновление уже существующей обработки: newmeta= НЕ создается и НЕ передается, расписание/настройки рабочей не трогаются.
        $sb2 = New-Sandbox "$Name-existing" -Config $config1
        $dir2 = Join-Path $sb2 'runs\20261205-030100'
        New-Item -ItemType Directory -Path $dir2 -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir2 'verdict.json'), ($verdict1 | ConvertTo-Json -Depth 6), $utf8)
        $prodOldProc = New-PrintProcessing '20261205.1' $printOld
        $prodOldProc.ref = $newProc.ref
        $prodOldProc.kind = 'Дополнительная обработка'
        $com2 = New-ComState -ProdHash 'h2' -TempProcessings @($newProc) -ProdProcessings @($prodOldProc)
        $fakeResp2 = @{ regepf = @(@{ status='done'; isnew='0'; ref=$newProc.ref; old=$printOld; objversion='20261205.2'; oldversion='20261205.1'; needssetup='0' }) }
        $res2 = Invoke-Script -Sandbox $sb2 -Script 'deploy.ps1' -Com $com2 -Fake $fakeResp2 -Answers $answers1
        Check ($res2.ExitCode -eq 0 -and $res2.Unexpected.Count -eq 0) ("сценарий existing: $($res2.Unexpected -join ', ')")
        $updMetaCalls = @(Get-Calls $res2 @('newmeta='))
        Check ($updMetaCalls.Count -eq 0) "при обновлении существующей обработки newmeta= не должен передаваться, получено: $($updMetaCalls.Count)"
        $rec2 = Get-DeployRecord $sb2
        Check (-not (Test-Path -LiteralPath (Join-Path $rec2.Dir 'epf\Печать\new-meta.json'))) 'при обновлении существующей обработки создался лишний new-meta.json'
        $outText2 = $res2.Output -join "`n"
        Check (-not $outText2.Contains('НУЖНА НАСТРОЙКА')) 'ложное предупреждение настройки при обновлении существующей обработки'
        Check ($rec2.processings.Count -eq 1 -and -not [bool]$rec2.processings[0].needsSetup) 'для существующей обработки needsSetup должен быть false'
    }
}
