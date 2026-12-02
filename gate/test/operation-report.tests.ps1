#requires -Version 5.1
# Проверки очереди на подставном GitHub. Отдельно от тестов самих операций в tests.ps1.

@(
    @{
        Name = 'operation-report-files-route'
        Text = 'общие RunsDir и issue: архив получает только исходный репозиторий и ветка; прежний отчёт без назначения доставляется в issue'
        Run = {
            param($Name)
            $settings = @{RunReportRepo='owner/reports'; RunFilesRepo='owner/files'; RunFilesBranch='gate-runs'; GitHubTokenPassFile='token.dat'}
            $sb = New-Sandbox $Name -Config $settings
            . (Join-Path $sb 'operation-report.ps1')
            . (Join-Path $sb 'github.ps1')
            $config = Join-Path $sb 'config.psd1'
            $publisher = Join-Path $sb 'publish.ps1'
            $profile = [IO.File]::ReadAllText($config)
            $otherRepo = Join-Path $sb 'other-repo.psd1'
            $otherBranch = Join-Path $sb 'other-branch.psd1'
            [IO.File]::WriteAllText($otherRepo,$profile.Replace('owner/files','owner/other'),$utf8Bom)
            [IO.File]::WriteAllText($otherBranch,$profile.Replace('gate-runs','Gate-Runs'),$utf8Bom)
            [IO.File]::WriteAllText((Join-Path $sb 'token.dat'), (ConvertTo-SecureString 'fixture-key' -AsPlainText -Force | ConvertFrom-SecureString))
            $oldHttp = $env:CI_FAKE_HTTP
            $oldGit = $env:CI_FAKE_GITHUB
            try {
                $env:CI_FAKE_HTTP = (New-Item -ItemType Directory -Path (Join-Path $sb 'http')).FullName
                $wrongGit = (New-Item -ItemType Directory -Path (Join-Path $sb 'other-git')).FullName
                $rightGit = (New-Item -ItemType Directory -Path (Join-Path $sb 'right-git')).FullName
                $expected = Get-GateRunFilesRoute $settings
                foreach ($n in 1..5) {
                    $dir = (New-Item -ItemType Directory -Force -Path (Join-Path $sb ('runs/20200101-00000{0}' -f $n))).FullName
                    [IO.File]::WriteAllText((Join-Path $dir 'pid.txt'),'0')
                    $launch = New-GateLaunchMetadata 'run'
                    $launch.repo = 'owner/reports'
                    if ($n -in @(1,4)) { $launch.filesRoute = $expected }
                    Save-GateReportJson (Join-Path $dir 'run-launch.json') $launch
                    if ($n -eq 2) { [IO.File]::WriteAllText((Join-Path $dir 'operation-route.txt'),$expected) }
                    if ($n -eq 1 -or $n -eq 5) {
                        # Очередь формируется штатной функцией. Отправитель запускается ниже под каждым профилем.
                        & { function Start-GateReportProcess {} ; Add-GateRunReportRequest $dir crash 'Тест' $config $settings }
                        $request = (Read-GateReportText (Join-Path $dir 'dispatch/end.pending')) | ConvertFrom-Json
                        Check ($request.filesRoute -ceq $expected) 'запрос не сохранил назначение архива'
                    }
                    if ($n -eq 4) { Save-GateReportJson (Join-Path $dir 'publish.json') @{wanted='final';sent='final';filesWanted='final';filesSent=''} }
                }
                $env:CI_FAKE_GITHUB = $wrongGit
                foreach ($wrong in $otherRepo,$otherBranch) {
                    & $publisher -Pending -ReportsOnly -Config $wrong
                    & $publisher -DrainRun -RunDir (Join-Path $sb 'runs/20200101-000005') -Config $wrong
                }
                Check (@(Get-ChildItem -LiteralPath $wrongGit -Force).Count -eq 0) 'отправитель обратился к Git с чужим назначением файлов'
                $events = @(Get-ChildItem $env:CI_FAKE_HTTP -Filter 'dispatch-*.json')
                Check ($events.Count -eq 1 -and ((Read-GateReportText $events[0].FullName) | ConvertFrom-Json).client_payload.run -eq '20200101-000003') 'старый отчёт без назначения не дошёл отдельно в свой issue'
                $env:CI_FAKE_GITHUB = $rightGit
                $gh = New-GhContext -Repo 'owner/files' -Token ''
                $seed = New-GhCommit $gh '' @([pscustomobject]@{Path='README.md';Bytes=$utf8.GetBytes('fixture')}) 'Начальный коммит'
                Set-GhBranch -Gh $gh -Branch 'main' -Sha $seed -Create
                & $publisher -Pending -ReportsOnly -Config $config
                $head = (Get-GhHead $gh 'gate-runs').Sha
                $tree = Get-GhFiles $gh $head
                foreach ($n in 1,2,4,5) { Check ($tree.ContainsKey(('runs/20200101-00000{0}/README.md' -f $n))) ('не доставлен архив прогона ' + $n) }
                Check (-not $tree.ContainsKey('runs/20200101-000003/README.md')) 'опубликован архив без подтверждения назначения'
            } finally { $env:CI_FAKE_HTTP = $oldHttp; $env:CI_FAKE_GITHUB = $oldGit }
        }
    }
    @{
        Name = 'operation-report-state-sharing'
        Text = 'временная блокировка чтения и замена отчёта при открытом снимке'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            . (Join-Path $sb 'operation-report.ps1')
            $path = Join-Path $sb 'publish.json'
            Save-GateReportJson $path @{sent='verdict'}
            $job = Start-Job -ArgumentList $path -ScriptBlock {
                param($Path)
                foreach ($mode in @('None','Read')) {
                    $held = [IO.File]::Open($Path, 'Open', 'Read', $mode)
                    try {
                        [IO.File]::WriteAllText("$Path.$mode.ready", '')
                        $deadline = [datetime]::UtcNow.AddSeconds(15)
                        while (-not [IO.File]::Exists("$Path.$mode.go")) {
                            if ([datetime]::UtcNow -ge $deadline) { throw 'Нет сигнала от читателя отчёта' }
                            Start-Sleep -Milliseconds 10
                        }
                        Start-Sleep -Milliseconds 120
                    } finally { $held.Dispose() }
                }
            }
            try {
                foreach ($mode in @('None','Read')) {
                    $deadline = [datetime]::UtcNow.AddSeconds(15)
                    while (-not [IO.File]::Exists("$path.$mode.ready")) {
                        if ([datetime]::UtcNow -ge $deadline) { throw 'Не дождались блокировки отчёта' }
                        Start-Sleep -Milliseconds 10
                    }
                    [IO.File]::WriteAllText("$path.$mode.go", '')
                    if ($mode -eq 'None') {
                        Check (((Read-GateReportText $path) | ConvertFrom-Json).sent -eq 'verdict') 'читатель потерял состояние во время блокировки'
                    } else { Save-GateReportJson $path @{sent='final'} }
                }
                $null = Wait-Job $job -Timeout 15
                Receive-Job $job -ErrorAction Stop
            } finally { Remove-Job $job -Force }
            $opened = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite,Delete')
            try {
                Save-GateReportJson $path @{sent='next'}
                $reader = [IO.StreamReader]::new($opened)
                try { Check (($reader.ReadToEnd() | ConvertFrom-Json).sent -eq 'final') 'старый открытый снимок изменился' }
                finally { $reader.Dispose() }
            } finally { $opened.Dispose() }
            Check (((Read-GateReportText $path) | ConvertFrom-Json).sent -eq 'next') 'новый читатель не получил последний снимок'
        }
    }
    @{
        Name = 'operation-report-isolate-local-errors'
        Text = 'повреждённый запрос, чужой профиль и занятая папка пропускаются; при общей недоступности GitHub отправляется один запрос'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name -Config @{RunReportRepo='owner/reports'; GitHubTokenPassFile='token.dat'}
            $config = Join-Path $sb 'config.psd1'
            $publisher = Join-Path $sb 'publish.ps1'
            . (Join-Path $sb 'operation-report.ps1')
            $previousHttp = $env:CI_FAKE_HTTP
            $lease = $null
            try {
                $env:CI_FAKE_HTTP = (New-Item -ItemType Directory -Path (Join-Path $sb 'http')).FullName
                [IO.File]::WriteAllText((Join-Path $sb 'token.dat'), (ConvertTo-SecureString 'fixture-key' -AsPlainText -Force | ConvertFrom-SecureString))
                $markers = @()
                foreach ($n in 1..5) {
                    $dir = (New-Item -ItemType Directory -Force -Path (Join-Path $sb ('runs/20200101-00000{0}/dispatch' -f $n))).FullName
                    $marker = Join-Path $dir 'end.pending'
                    $markers += $marker
                    Save-GateReportJson $marker @{kind='crash';reason='Ошибка проверки';repo='owner/reports'}
                }
                $damaged = '{bad-"fixture-sensitive-value"'
                [IO.File]::WriteAllText($markers[0], $damaged)
                Save-GateReportJson $markers[1] @{kind='crash';reason='';repo='owner/another'}
                $lease = [IO.File]::Open((Join-Path (Split-Path -Parent $markers[2]) 'queue.lock'), 'OpenOrCreate','ReadWrite','None')
                $offline = Join-Path $env:CI_FAKE_HTTP 'dispatch-fail.txt'
                [IO.File]::WriteAllText($offline, 'offline')
                $diagnostic = @(& $publisher -Pending -Config $config 3>&1) -join ' '
                $requests = [IO.File]::ReadAllLines((Join-Path $env:CI_FAKE_HTTP 'requests.log'))
                Check ($requests.Count -eq 1) 'при недоступном GitHub очередь должна остановиться после первого POST'
                Check (-not $diagnostic.Contains('fixture-sensitive-value')) 'в диагностике напечатаны байты повреждённого запроса'
                Remove-Item -LiteralPath $offline
                & $publisher -Pending -Config $config
                $arrived = @(Get-ChildItem $env:CI_FAKE_HTTP -Filter 'dispatch-*.json' | Sort-Object Name | ForEach-Object {
                    ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).client_payload.run
                })
                Check (($arrived -join ',') -eq '20200101-000004,20200101-000005') 'ошибка одного прогона помешала доставить исправные отчёты'
                Check ([IO.File]::ReadAllText($markers[0]) -ceq $damaged) 'повреждённый запрос должен остаться на диске без изменений'
                Check ([IO.File]::Exists($markers[1]) -and [IO.File]::Exists($markers[2])) 'чужой или занятый запрос потерян'
                Check (-not [IO.File]::Exists($markers[3]) -and -not [IO.File]::Exists($markers[4])) 'принятые запросы не удалены из очереди'
            } finally {
                if ($lease) { $lease.Dispose() }
                $env:CI_FAKE_HTTP = $previousHttp
            }
        }
    }
    @{
        Name = 'operation-report-background'
        Text = 'фоновая отправка: ошибка вердикта, очередь аварии, досылка по порядку, откат отправителя во время самообновления'
        Run = {
            param($Name)
            $settings = @{RunReportRepo='owner/reports'; RunProgressToGit=$true; RunFilesRepo='owner/files'; GitHubTokenPassFile='token.dat'}
            $sb = New-Sandbox $Name -Config $settings
            $config = Join-Path $sb 'config.psd1'
            $publisher = Join-Path $sb 'publish.ps1'
            . (Join-Path $sb 'operation-report.ps1')
            $previousHttp = $env:CI_FAKE_HTTP
            $previousGit = $env:CI_FAKE_GITHUB
            try {
                $env:CI_FAKE_HTTP = (New-Item -ItemType Directory -Path (Join-Path $sb 'http')).FullName
                $env:CI_FAKE_GITHUB = (New-Item -ItemType Directory -Path (Join-Path $sb 'git')).FullName
                $secret = 'synthetic-report-key'
                [IO.File]::WriteAllText((Join-Path $sb 'token.dat'), (ConvertTo-SecureString $secret -AsPlainText -Force | ConvertFrom-SecureString))
                $dir = (New-Item -ItemType Directory -Path (Join-Path $sb 'runs/20200101-010203') -Force).FullName
                Save-GateReportJson (Join-Path $dir 'run-launch.json') @{operation='run';started=[datetime]::UtcNow.ToString('o');user='';gateVersion='';repo='owner/reports'}
                [IO.File]::WriteAllText((Join-Path $dir 'pid.txt'), ('{0}|{1:o}' -f $PID,(Get-Process -Id $PID).StartTime))
                $bad = Join-Path $env:CI_FAKE_HTTP 'dispatch-fail.txt'
                [IO.File]::WriteAllText($bad, 'offline')
                $outbox = [IO.Directory]::CreateDirectory((Join-Path $dir 'dispatch')).FullName
                $lease = [IO.File]::Open((Join-Path $outbox 'queue.lock'), 'OpenOrCreate','ReadWrite','None')
                try {
                    Add-GateRunReportRequest $dir verdict '' $config $settings
                    Add-GateRunReportRequest $dir crash ('Сбой: /P"' + $secret + '"') $config $settings
                    Check ([IO.File]::Exists((Join-Path $outbox 'verdict.pending')) -and [IO.File]::Exists((Join-Path $outbox 'end.pending'))) 'блокировка отправителя помешала основному процессу сохранить оба события'
                    Check (-not [IO.File]::Exists((Join-Path $env:CI_FAKE_HTTP 'requests.log'))) 'основной процесс попытался отправить отчёт при занятом отправителе'
                } finally { $lease.Dispose() }
                $stateFile = Join-Path $dir 'publish.json'
                $limit = [datetime]::UtcNow.AddSeconds(30)
                do {
                    Start-Sleep -Milliseconds 100
                    $state = (Read-GateReportText $stateFile) | ConvertFrom-Json
                } until (($state -and $state.error) -or [datetime]::UtcNow -ge $limit)
                Check ($state -and $state.wanted -eq 'verdict' -and $state.error) 'сбой не сохранил очередь вердикта'
                $reason = [IO.File]::ReadAllText((Join-Path $dir 'dispatch/end.pending'))
                Check (-not $reason.Contains($secret) -and $reason.Contains('***')) 'причина аварии попала в очередь без маскирования'
                Remove-Item -LiteralPath $bad
                Start-GatePendingReports $config
                $limit = [datetime]::UtcNow.AddSeconds(30)
                do { Start-Sleep -Milliseconds 100 } while ([IO.File]::Exists((Join-Path $dir 'dispatch/end.pending')) -and [datetime]::UtcNow -lt $limit)
                $events = @(Get-ChildItem -LiteralPath $env:CI_FAKE_HTTP -Filter 'dispatch-*.json' | Sort-Object Name | ForEach-Object { ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).client_payload })
                Check ($events.Count -eq 2 -and $events[0].stage -eq 'verdict' -and $events[1].stage -eq 'crash') 'ожидались вердикт и авария по одному разу и в этом порядке'
                $op = Start-GateOperationReport 'update-gate' $config
                # При откате установщик успел заменить publish.ps1 до записи итога.
                [IO.File]::WriteAllText($publisher, "throw 'Старый отправитель не знает OperationDir'", $utf8Bom)
                Complete-GateOperation $op updated 'Обновление завершено'
                $limit = [datetime]::UtcNow.AddSeconds(30)
                $last = Join-Path $env:CI_FAKE_HTTP 'dispatch-03.json'
                $statePath = Join-Path $op.Dir 'publish.json'
                do {
                    Start-Sleep -Milliseconds 100
                    $state = (Read-GateReportText $statePath) | ConvertFrom-Json
                } until (($state -and $state.sent -eq 'final') -or [datetime]::UtcNow -ge $limit)
                $event = ([IO.File]::ReadAllText($last) | ConvertFrom-Json).client_payload
                Check ($event.operation -eq 'update-gate' -and $event.outcome -eq 'updated') 'замена скриптов при откате сорвала отправку'
            } finally { $env:CI_FAKE_HTTP = $previousHttp; $env:CI_FAKE_GITHUB = $previousGit }
        }
    }
    @{
        Name = 'operation-report-pending-parts'
        Text = 'сбой на второй части, досылка оставшихся в свой репозиторий, полный Unicode-текст и маскирование до записи'
        Run = {
            param($Name)
            $profile = @{
                RunReportRepo = 'owner/reports'; GitHubTokenPassFile = 'token.dat'; AdminPassFile = 'admin.dat'
                CanaryUsers = @(@{ Name = ''; PassFile = 'reader.dat' }); UnlockCode = 'u-7'
                ClusterAdminPassFile = 'cluster.dat'
            }
            $sb = New-Sandbox $Name -Config $profile
            foreach ($entry in @(@('token.dat', 'token-marker'), @('admin.dat', 'k!'), @('reader.dat', 'read-marker'), @('cluster.dat', 'подставной'))) {
                $encoded = ConvertTo-SecureString $entry[1] -AsPlainText -Force | ConvertFrom-SecureString
                [IO.File]::WriteAllText((Join-Path $sb $entry[0]), $encoded)
            }
            . (Join-Path $sb 'operation-report.ps1')
            $oldHttp = $env:CI_FAKE_HTTP
            try {
                $http = (New-Item -ItemType Directory -Path (Join-Path $sb 'fake-http')).FullName
                $env:CI_FAKE_HTTP = $http
                $cfg = Join-Path $sb 'config.psd1'
                $op = Start-GateOperationReport -Operation 'compare-extensions' -Config $cfg
                $marker = ('строка "изменено" ' + [char]0x5C + [char]::ConvertFromUtf32(0x1F680) + "`r`n") * 6000 + 'КОНЕЦ РАЗНИЦЫ'
                Add-GateOperationLine $op $marker
                $extras = 'token-marker k! read-marker u-7 /P"unknown-one" UC="unknown-two"; Authorization: Bearer unknown-three'
                Add-GateOperationLine $op $extras
                $fail = Join-Path $http 'dispatch-fail-part.txt'
                [IO.File]::WriteAllText($fail, '2')
                Complete-GateOperation $op 'completed' 'Сравнение закончено.'
                $stateFile = Join-Path $op.Dir 'publish.json'
                $state = [IO.File]::ReadAllText($stateFile) | ConvertFrom-Json
                Check ($state.wanted -eq 'final' -and -not $state.sent -and $state.sentPart -eq 1) 'не запомнилась принятая часть'
                Check ($state.error -match 'сбой отправки части' -and $state.error -match 'следующем запуске|-Pending') 'очередь не сохранила причину и способ досылки'
                Check (-not $state.error.Contains('подставной') -and $state.error.Contains('***')) 'причина от сервера записана без маскирования известного секрета'
                $first = @(Get-ChildItem $http -Filter 'dispatch-*.json')
                Check ($first.Count -eq 1) 'до обрыва должна уйти только первая часть'
                Remove-Item -LiteralPath $fail
                $other = Join-Path $sb 'other.psd1'
                [IO.File]::WriteAllText($other, ([IO.File]::ReadAllText($cfg)).Replace('owner/reports', 'owner/other'), $utf8Bom)
                & (Join-Path $sb 'publish.ps1') -Pending -Config $other
                Check (@(Get-ChildItem $http -Filter 'dispatch-*.json').Count -eq 1) 'другой профиль дослал чужой отчёт'
                & (Join-Path $sb 'publish.ps1') -Pending -Config $cfg
                & (Join-Path $sb 'publish.ps1') -Pending -Config $cfg
                $chunks = @(Get-ChildItem $http -Filter 'dispatch-*.json' | ForEach-Object {
                    Check ($_.Length -le 60000) 'часть превышает предел тела события'
                    ([IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json).client_payload
                } | Sort-Object { [int]$_.part })
                Check ($chunks.Count -gt 1 -and $chunks.Count -eq $chunks[0].parts) 'досланы не все части либо есть повтор'
                $body = ($chunks | ForEach-Object { $_.body }) -join ''
                Check ($body.Contains($marker)) 'разница изменилась на границах частей'
                Check ($chunks[0].operation -eq 'compare-extensions' -and $chunks[0].outcome -eq 'completed') 'не тот вид или исход'
                Check ($chunks[0].launch.user -and $chunks[0].launch.gateVersion -and $chunks[0].launch.started) 'нет сведений запуска'
                $saved = [IO.File]::ReadAllText((Join-Path $op.Dir 'summary.txt')) + [IO.File]::ReadAllText((Join-Path $op.Dir 'dispatch\final.json'))
                foreach ($secret in @('token-marker','k!','read-marker','u-7','unknown-one','unknown-two','unknown-three')) {
                    Check (-not $body.Contains($secret) -and -not $saved.Contains($secret)) 'в итог или журнал попало чувствительное значение'
                }
            } finally { $env:CI_FAKE_HTTP = $oldHttp }
        }
    }
    @{
        Name = 'operation-report-broken'
        Text = 'отличает живой процесс от оборвавшегося, сохраняет его последние строки; при пустой настройке не заводит очередь'
        Run = {
            param($Name)
            $sb = New-Sandbox $Name
            . (Join-Path $sb 'operation-report.ps1')
            $cfg = Join-Path $sb 'config.psd1'
            $empty = Start-GateOperationReport 'compare-processings' $cfg
            Check ($null -eq $empty -and -not (Test-Path (Join-Path $sb 'runs\operations'))) 'выключенная отправка завела очередь'
            $sb2 = New-Sandbox ($Name + '-enabled') -Config @{ RunReportRepo = 'owner/reports'; GitHubTokenPassFile = 'token.dat' }
            . (Join-Path $sb2 'operation-report.ps1')
            $cfg = Join-Path $sb2 'config.psd1'
            $encoded = ConvertTo-SecureString 'report-token' -AsPlainText -Force | ConvertFrom-SecureString
            [IO.File]::WriteAllText((Join-Path $sb2 'token.dat'), $encoded)
            $oldHttp = $env:CI_FAKE_HTTP
            try {
                $env:CI_FAKE_HTTP = (New-Item -ItemType Directory -Path (Join-Path $sb2 'fake-http')).FullName
                $op = Start-GateOperationReport 'compare-processings' $cfg
                Add-GateOperationLine $op 'До остановки сравнили две обработки.'
                & (Join-Path $sb2 'publish.ps1') -Pending -Config $cfg
                Check (@(Get-ChildItem $env:CI_FAKE_HTTP -Filter 'dispatch-*.json').Count -eq 0) 'живой процесс принят за оборвавшийся'
                [IO.File]::WriteAllText((Join-Path $op.Dir 'pid.txt'), '0|2000-01-01')
                & (Join-Path $sb2 'publish.ps1') -Pending -Config $cfg
                $event = ([IO.File]::ReadAllText((Join-Path $env:CI_FAKE_HTTP 'dispatch-01.json')) | ConvertFrom-Json).client_payload
                Check ($event.stage -eq 'broken' -and $event.outcome -eq 'broken' -and $event.body.Contains('две обработки')) 'не восстановлен исход обрыва'
            } finally { $env:CI_FAKE_HTTP = $oldHttp }
        }
    }
)

. (Join-Path $PSScriptRoot 'run-operation-report.tests.ps1')
. (Join-Path $PSScriptRoot 'deploy-operation-report.tests.ps1')
