#requires -Version 5.1
# Журнал операций гейта.

if ($PSVersionTable.PSVersion.Major -lt 6 -and $env:PSModulePath) {
    & {
        $ps7Docs = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Modules'
        $ps7Prog = Join-Path $env:ProgramFiles 'PowerShell\Modules'
        $cleaned = @(
            $env:PSModulePath -split ';' | Where-Object {
                if ([string]::IsNullOrWhiteSpace($_)) { return $false }
                $dir = $_.TrimEnd('\')
                if ($dir -ieq $ps7Docs -or $dir -ieq $ps7Prog) { return $false }
                if ($dir -match '(?i)\\WindowsApps\\Microsoft\.PowerShell_[^\\]+\\Modules$') { return $false }
                if ($dir -match '(?i)\\Program Files(?: \(x86\))?\\PowerShell\\\d+\\Modules$') { return $false }
                $parent = Split-Path -Parent $dir
                if ($parent -and (Test-Path -LiteralPath (Join-Path $parent 'pwsh.exe'))) { return $false }
                return $true
            }
        )
        $winPsModules = Join-Path $PSHOME 'Modules'
        if ($cleaned -notcontains $winPsModules) { $cleaned += $winPsModules }
        $env:PSModulePath = ($cleaned -join ';')
    }
}

$script:GateReportSettingsRoot = $PSScriptRoot
$script:GatePendingReportWorkers = @{}

function Read-PublishConfig {
    # config.psd1 и config.site.psd1 - как в run.ps1: ключа нет в config.psd1 или он там пустой - из config.site.psd1.
    param([string]$Path)
    $read = Import-PowerShellDataFile -LiteralPath $Path
    $sitePath = Join-Path $script:GateReportSettingsRoot 'config.site.psd1'
    if (Test-Path -LiteralPath $sitePath) {
        $site = Import-PowerShellDataFile -LiteralPath $sitePath
        foreach ($siteKey in @($site.Keys)) {
            $ownEmpty = $false
            if ($read.ContainsKey($siteKey)) {
                $own = $read[$siteKey]
                $ownEmpty = ($null -eq $own) -or (($own -is [array]) -and @($own).Count -eq 0) -or (($own -is [string]) -and $own -eq '')
            }
            if (-not $read.ContainsKey($siteKey) -or $ownEmpty) { $read[$siteKey] = $site[$siteKey] }
        }
    }
    return $read
}

function Get-PublishSetting {
    param([hashtable]$Settings, [string]$Key, $Default)
    if ($Settings.ContainsKey($Key) -and $null -ne $Settings[$Key] -and [string]$Settings[$Key] -ne '') { return $Settings[$Key] }
    return $Default
}

function Read-PublishSecretFile {
    # Пароль из файла DPAPI; не читается - пусто (секрет, которого гейт сам не прочтёт, в журнал не попадёт).
    param([string]$PassFile)
    $path = $PassFile
    if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path $script:GateReportSettingsRoot $path }
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $encrypted = [string](Get-Content -LiteralPath $path -Raw)
        if (-not $encrypted.Trim()) { return '' }
        $credential = New-Object System.Management.Automation.PSCredential('secret', (ConvertTo-SecureString -String $encrypted.Trim()))
        return $credential.GetNetworkCredential().Password
    }
    catch { return '' }
}

function Read-GateTokenFile {
    param([string]$Path)
    if (-not [IO.File]::Exists($path)) { throw "Нет файла токена $path. Проверьте GitHubTokenPassFile в разделе «Настройки — Обновление гейта и git»." }
    $token = Read-PublishSecretFile $path
    if (-not $token -or -not $token.Trim()) {
        throw "Не удалось прочитать токен из $path под текущей учётной записью Windows. Откройте «Настройки — Обновление гейта и git» под пользователем, который запускает гейт, и сохраните токен заново."
    }
    return $token.Trim()
}

function Get-PublishSecrets {
    # Чего не должно быть в выложенных файлах: токен GitHub, пароли из файлов *PassFile (и у пользователей вроде
    # CanaryUsers - PassFile в таблице), код разрешения входа UnlockCode. Name - имя настройки, значение не выводится.
    param([hashtable]$Settings, [string]$Token)
    $found = New-Object System.Collections.Generic.List[object]
    if ($Token) { $found.Add([pscustomobject]@{ Name = 'GitHubTokenPassFile'; Value = $Token }) }
    foreach ($key in @($Settings.Keys | Sort-Object)) {
        $value = $Settings[$key]
        if ($key -like '*PassFile' -and $value -is [string] -and $value) {
            $found.Add([pscustomobject]@{ Name = $key; Value = (Read-PublishSecretFile $value) })
        }
        foreach ($item in @($value)) {
            if ($item -is [hashtable] -and $item.ContainsKey('PassFile') -and [string]$item['PassFile']) {
                $found.Add([pscustomobject]@{ Name = ('{0}.PassFile' -f $key); Value = (Read-PublishSecretFile ([string]$item['PassFile'])) })
            }
        }
    }
    $unlock = [string](Get-PublishSetting $Settings 'UnlockCode' '')
    if ($unlock) { $found.Add([pscustomobject]@{ Name = 'UnlockCode'; Value = $unlock }) }
    $long = New-Object System.Collections.Generic.List[object]
    # Короткий числовой код (например, «0») закрывается в реквизитах соединения; иначе исчезнут счётчики и версии.
    foreach ($item in @($found | Sort-Object { ([string]$_.Value).Length } -Descending)) {
        if ($item.Value -and -not ($item.Name -eq 'UnlockCode' -and $item.Value -eq '0')) { $long.Add($item) }
    }
    # Запятая - чтобы пустой список или список из одного не развернулся при возврате.
    return , $long
}

function Test-GateReportSecretValue {
    param([string]$Text, $Secret)
    $value = [string]$Secret.Value
    if (-not $value) { return $false }
    # В планах, UUID и версиях те же цифры встречаются как данные. Отдельный код и реквизиты входа защищаем.
    if ($Secret.Name -eq 'UnlockCode' -and $value -cmatch '^[0-9]{1,5}$') { return $Text.Trim() -ceq $value }
    return $Text.Contains($value)
}

function Protect-GateReportText {
    # Командная строка 1С, строка соединения и заголовок HTTP могут содержать и незнакомые гейту значения.
    param([string]$Text, $Secrets = @(), [string[]]$LiteralValues = @())
    $safe = [regex]::Replace($Text, '(?i)(/(?:UC|P)\s*)"[^"\r\n]*"', '$1"***"')
    $safe = [regex]::Replace($safe, '(?i)(\b(?:Pwd|Password|UC|UnlockCode)\s*=\s*)(?:"(?:[^"\r\n]|"")*"|[^;\s]+)', '$1"***"')
    $safe = [regex]::Replace($safe, '(?i)(\bAuthorization\s*:\s*(?:Bearer|Basic)\s+)\S+', '$1***')
    $safe = [regex]::Replace($safe, '(?i)([?&](?:access_token|token|password)=)[^&\s]+', '$1***')
    $safe = [regex]::Replace($safe, '(?i)(/(?:UC|P)\s+)(?![/\-"*])[^\s;]+', '$1***')
    $safe = [regex]::Replace($safe, '(?i)(/UC)(?![\s"*])[^\s;]+', '$1***')
    $safe = [regex]::Replace($safe, '(?i)((?:\b(?:UC|UnlockCode|permission[-_]?code)\s*[:=]\s*|--permission-code\s+|код разрешения(?: входа)?[ \t]*(?:[:=][ \t]*)?)["'']?)[0-9]+\b', '$1***')
    $safe = [regex]::Replace($safe, '(?i)("(?:UC|UnlockCode|permission[-_]?code)"\s*:\s*)(?:"[0-9]+"|[0-9]+(?=\s*[,}]|\s*$))', '$1"***"')
    $safe = [regex]::Replace($safe, '(?i)(<(?:UC|UnlockCode|permission[-_]?code)>\s*)[0-9]+(?=\s*</)', '$1***')
    foreach ($value in $LiteralValues) { if ($value) { $safe = $safe.Replace($value, '***') } }
    foreach ($secret in $Secrets) {
        if (Test-GateReportSecretValue $safe $secret) { $safe = $safe.Replace([string]$secret.Value, '***') }
    }
    return $safe
}

function Read-GateReportText {
    # Читаем один снимок. Windows должна разрешить замену имени файла, пока старый
    # дескриптор открыт. Ошибка совместного доступа при самой замене кратковременна.
    param([string]$Path)
    for ($attempt = 0; ; $attempt++) {
        try {
            $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete')
            try {
                $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $true)
                try { return $reader.ReadToEnd().TrimStart([char]0xFEFF) } finally { $reader.Dispose() }
            } finally { $stream.Dispose() }
        } catch [IO.FileNotFoundException] { return '' }
        catch [IO.DirectoryNotFoundException] { return '' }
        catch [IO.IOException] {
            # ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION; EAGAIN на Unix.
            $code = $_.Exception.GetBaseException().HResult -band 65535
            if ($code -notin @(32,33,11) -or $attempt -ge 6) { throw }
            Start-Sleep -Milliseconds (10 -shl $attempt)
        }
    }
}

function Save-GateReportJson {
    # Состояние меняется целиком: при обрыве остаётся предыдущая либо следующая версия.
    param([string]$Path, $Value)
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Value -Depth 8 -Compress), [Text.UTF8Encoding]::new($true))
        for ($attempt = 0; ; $attempt++) {
            try {
                if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [System.Management.Automation.Language.NullString]::Value) }
                else { [IO.File]::Move($tmp, $Path) }
                return
            } catch [IO.IOException] {
                # Внешний читатель может открыть без FileShare.Delete; другой писатель
                # мог создать файл между Exists и Move. Подготовленные байты остаются теми же.
                $code = $_.Exception.GetBaseException().HResult -band 65535
                if ($code -notin @(32,33,11,80,183,17,2) -or $attempt -ge 6 -or -not [IO.File]::Exists($tmp)) { throw }
                Start-Sleep -Milliseconds (10 -shl $attempt)
            }
        }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function New-GateLaunchMetadata {
    param([string]$Operation)
    $version = ('Версия 00000000.000000.' -split ' ')[1].TrimEnd('.')
    return [ordered]@{ operation = $Operation; started = [datetime]::UtcNow.ToString('o'); user = [Environment]::UserName; gateVersion = $version }
}

function Get-GateReportRoot {
    param([hashtable]$Settings)
    $path = [string](Get-PublishSetting $Settings 'RunsDir' 'runs')
    if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $script:GateReportSettingsRoot $path }
    return $path
}

function Test-GateBackgroundReport {
    param([hashtable]$Settings)
    return (($Settings['PublishOperations'] -or $Settings['RunProgressToGit']) -and [bool]$Settings['RunFilesRepo'])
}

function Start-GateReportProcess {
    # В командной строке только режим, пути скрипта, профиля и очереди. Причина аварии остаётся в очереди.
    param([string]$Config, [ValidateSet('Pending','DrainRun','OperationDir')][string]$Mode, [string]$Directory, $Sources, [switch]$PassThru)
    $scriptFile = Join-Path $PSScriptRoot 'publish.ps1'
    $arguments = '-{0}' -f $Mode
    if ($Mode -eq 'Pending') { $arguments += ' -ReportsOnly' }
    elseif ($Mode -eq 'DrainRun') { $arguments += ' -RunDir "' + $Directory + '"' }
    else { $arguments += ' "' + $Directory + '"' }
    if ($Sources) {
        # После отката установленный publish.ps1 может ещё не знать -OperationDir.
        # Копия содержит только код прежнего отправителя. Дочерний процесс уберёт её после загрузки.
        $copy = Join-Path ([IO.Path]::GetTempPath()) ('gate-report-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($copy)
        foreach ($file in $Sources.Keys) { [IO.File]::WriteAllBytes((Join-Path $copy $file), $Sources[$file]) }
        $scriptFile = Join-Path $copy 'publish.ps1'
        $arguments += ' -InstalledRoot "' + $PSScriptRoot + '"'
    }
    $configFile = (Resolve-Path -LiteralPath $Config).ProviderPath
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Config "{1}" {2}' -f $scriptFile, $configFile, $arguments
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Unix) {
        # Start-Process требует разные назначения двух потоков. Оба устройства отбрасывают вывод.
        Start-Process -FilePath (Join-Path $PSHOME 'pwsh') -ArgumentList $arguments -RedirectStandardOutput '/dev/null' -RedirectStandardError '/dev/zero' -PassThru:$PassThru -ErrorAction Stop
    } else {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden -PassThru:$PassThru -ErrorAction Stop
    }
}

function Start-GatePendingReports {
    param([string]$Config, [hashtable]$Settings)
    try {
        if (-not $Config) { $Config = Join-Path $PSScriptRoot 'config.psd1' }
        if ($null -eq $Settings) { $Settings = Read-PublishConfig $Config }
        if (-not $Settings['RunReportRepo']) { return }
        # У текущей операции уже есть отправитель ветки. Здесь досылаем только прежние issue.
        if (Test-GateBackgroundReport $Settings) {
            $path = (Resolve-Path -LiteralPath $Config).ProviderPath
            $worker = $script:GatePendingReportWorkers[$path]
            if ($worker -and -not $worker.HasExited) { return }
            if ($worker) { $script:GatePendingReportWorkers.Remove($path); $worker.Dispose() }
            $script:GatePendingReportWorkers[$path] = Start-GateReportProcess $path Pending -PassThru
        }
        else { & (Join-Path $PSScriptRoot 'publish.ps1') -Pending -Config $Config }
    } catch { Write-Warning 'Не удалось запустить досылку отчётов. Повторите publish.ps1 -Pending с профилем операции.' }
}

function Get-GateRunFilesRoute {
    param([hashtable]$Settings)
    $repo = [string]$Settings['RunFilesRepo']
    if (-not $repo) { return 'disabled' }
    $branch = [string](Get-PublishSetting $Settings 'RunFilesBranch' 'gate-runs')
    return $repo.ToLowerInvariant() + '|' + $branch
}

function Add-GateRunReportRequest {
    param([string]$Directory, [ValidateSet('verdict','final','crash')][string]$Stage, [string]$Reason, [string]$Config, [hashtable]$Settings)
    $outbox = Join-Path $Directory 'dispatch'
    [void][IO.Directory]::CreateDirectory($outbox)
    $file = 'end.pending'
    if ($Stage -eq 'verdict') { $file = 'verdict.pending' }
    $safe = ''
    if ($Reason) { $safe = Protect-GateReportText $Reason (Get-PublishSecrets -Settings $Settings -Token '') }
    Save-GateReportJson (Join-Path $outbox $file) @{kind=$Stage; reason=$safe; repo=$Settings['RunReportRepo']; filesRoute=(Get-GateRunFilesRoute $Settings)}
    Start-GateReportProcess $Config DrainRun $Directory
}

function Start-GateOperationReport {
    param([string]$Operation, [string]$Config = '', $Launch = $null)
    try {
        if (-not $Config) { $Config = Join-Path $PSScriptRoot 'config.psd1' }
        elseif (-not [IO.Path]::IsPathRooted($Config)) { $Config = Join-Path $PSScriptRoot $Config }
        if (-not [IO.File]::Exists($Config)) { return }
        $settings = Read-PublishConfig $Config
        $repo = [string](Get-PublishSetting $settings 'RunReportRepo' '')
        if (-not $repo) { return }
        # Досылаем из того же профиля. Ошибка старого отчёта не мешает завести новый.
        Start-GatePendingReports $Config $settings
        if ($null -eq $Launch) { $Launch = New-GateLaunchMetadata $Operation }
        $id = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N')
        $dir = Join-Path (Join-Path (Get-GateReportRoot $settings) 'operations') $id
        [void][IO.Directory]::CreateDirectory($dir)
        $pidStamp = '{0}|{1}' -f $PID, (Get-Process -Id $PID).StartTime.ToString('o')
        [IO.File]::WriteAllText((Join-Path $dir 'pid.txt'), $pidStamp)
        $secrets = Get-PublishSecrets -Settings $settings -Token ''
        $Launch['repo'] = $repo
        $Launch['filesRoute'] = Get-GateRunFilesRoute $settings
        Save-GateReportJson (Join-Path $dir 'operation.json') $Launch
        $publisher = $null
        $sources = $null
        $background = Test-GateBackgroundReport $settings
        if ($Operation -eq 'update-gate') {
            # Установщик может заменить publish.ps1 более ранней версией до записи итога.
            if ($background) {
                $sources = @{}
                foreach ($file in 'publish.ps1','operation-report.ps1','github.ps1','common.ps1') {
                    $filePath = Join-Path $PSScriptRoot $file
                    if ([IO.File]::Exists($filePath)) { $sources[$file] = [IO.File]::ReadAllBytes($filePath) }
                }
            } else { $publisher = (Get-Command (Join-Path $PSScriptRoot 'publish.ps1')).ScriptBlock }
        }
        return [pscustomobject]@{ Publisher = $publisher; Background = $background; Sources = $sources; Dir = $dir; Config = $Config; Launch = $Launch; Secrets = $secrets; Done = $false }
    } catch { Write-Warning ("Не удалось открыть журнал операции {0} для GitHub ({1}). Проверьте файл настроек {2} и право записи в папку RunsDir." -f $Operation, $_.Exception.GetBaseException().GetType().Name, $Config) }
}

function Add-GateOperationLine {
    param($Context, [string]$Text)
    if ($null -eq $Context -or $Context.Done -or -not $Text) { return }
    try {
        $safe = Protect-GateReportText $Text $Context.Secrets
        [IO.File]::AppendAllText((Join-Path $Context.Dir 'summary.txt'), $safe + [Environment]::NewLine, [Text.UTF8Encoding]::new($true))
    } catch { Write-Warning ("Не удалось дополнить {0}\summary.txt. Проверьте место и права записи в папку операции. {1}" -f $Context.Dir, (Protect-GateReportText $_.Exception.GetBaseException().Message $Context.Secrets)) }
}

function Move-GateOperationToRun {
    # Продолжение стало обычным прогоном. При обрыве между записями -Pending проверит обе стороны ссылки.
    param($Context, [string]$RunDir)
    if ($null -eq $Context) { return }
    try {
        $id = Split-Path -Leaf $RunDir
        if ($id -notmatch '^\d{8}-\d{6}$') { throw 'не тот идентификатор прогона' }
        $Context.Launch['origin'] = Split-Path -Leaf $Context.Dir
        Save-GateReportJson (Join-Path $Context.Dir 'forward.json') @{ run = $id }
        Save-GateReportJson (Join-Path $RunDir 'run-launch.json') $Context.Launch
        $Context.Done = $true
    } catch { Write-Warning ("Не удалось связать отчёт {0} с прогоном {1}. Проверьте имя папки прогона и права записи в обе папки. {2}" -f $Context.Dir, $RunDir, (Protect-GateReportText $_.Exception.GetBaseException().Message $Context.Secrets)) }
}

function Complete-GateOperation {
    param($Context, [string]$Outcome, [string]$Text = '')
    if ($null -eq $Context -or $Context.Done) { return }
    try {
        Add-GateOperationLine $Context $Text
        Save-GateReportJson (Join-Path $Context.Dir 'result.json') @{ outcome = $Outcome; ended = [datetime]::UtcNow.ToString('o') }
        $Context.Done = $true
        if ($Context.Background) { Start-GateReportProcess $Context.Config OperationDir $Context.Dir $Context.Sources; return }
        if ((Get-Variable UiStopState -ErrorAction SilentlyContinue) -and $UiStopState.Stopping) { return } # result.json отправит -Pending
        if ($null -ne $Context.Publisher) { & $Context.Publisher -OperationDir $Context.Dir -Config $Context.Config -OperationHelpersLoaded }
        else { & (Join-Path $PSScriptRoot 'publish.ps1') -OperationDir $Context.Dir -Config $Context.Config }
    } catch { Write-Warning ("Не удалось завершить отчёт в {0}. Проверьте result.json в этой папке и повторите публикацию через publish.ps1 -Pending с тем же профилем. {1}" -f $Context.Dir, (Protect-GateReportText $_.Exception.GetBaseException().Message $Context.Secrets)) }
}
