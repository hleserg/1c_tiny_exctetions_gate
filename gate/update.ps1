#requires -Version 5.1
<#
Обновление гейта из релизов GitHub: комплекты собирает CI репозитория площадки после зелёных тестов и выкладывает
релизом (тег <UpdateTagPrefix><версия>, файл ci-gate_<версия>.zip). Git на машине гейта не нужен: только HTTPS
до api.github.com и токен (файл GitHubTokenPassFile, зашифрован DPAPI под учёткой Windows). Версия 00000000.000000.

  .\update.ps1              список релизов, выбрать и поставить (новее, тот же или старее - откат)
  .\update.ps1 -Latest      без вопросов: последний релиз, если он новее установленного
  .\update.ps1 -Tag <тег>   поставить этот релиз
  .\update.ps1 -List        только показать релизы
Ставит install.ps1 из скачанного комплекта (без вопросов): свои данные (config.psd1, runs, baseline, secrets ...)
не трогаются. Работающий ci.exe переименовывается в ci.exe.old - после обновления ci нужно перезапустить (из меню
гейта - кнопкой «Перезапустить ci»).
#>
[CmdletBinding()]
param(
    [string]$Tag = '',
    [switch]$Latest,
    [switch]$Startup,
    [switch]$ProbeOnly,
    $MenuOffer = $null,
    [switch]$List,
    [string]$Config = '',
    [string]$UiChannel = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if ($UiChannel) {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $ProgressPreference = 'SilentlyContinue'
}
$Root = $PSScriptRoot
. (Join-Path $Root 'common.ps1')
. (Join-Path $Root 'ui.ps1')
. (Join-Path $Root 'github.ps1')
. (Join-Path $Root 'operations.ps1')
. (Join-Path $Root 'operation-report.ps1')
Initialize-Ui -Channel $UiChannel
:GateUiWork do {
$UiStopState.Boundary = $true
Test-UiStop

#region Настройки и токен

function Read-UpdateConfig {
    # config.psd1 и config.site.psd1 - как в run.ps1: ключа нет в config.psd1 или он там пустой - из config.site.psd1.
    param([string]$Path)
    $read = Import-PowerShellDataFile -LiteralPath $Path
    $sitePath = Join-Path $Root 'config.site.psd1'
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

function Get-UpdateSetting {
    param([hashtable]$Settings, [string]$Key, $Default)
    if ($Settings.ContainsKey($Key) -and $null -ne $Settings[$Key] -and [string]$Settings[$Key] -ne '') { return $Settings[$Key] }
    return $Default
}

function Get-UpdateToken {
    # Токен GitHub из файла DPAPI (как пароли гейта) или gh-keyring. В вывод и журналы не попадает.
    param([string]$PassFile)
    if ($PassFile -eq 'gh-keyring') { return (Get-GhKeyringToken) }
    if (-not $PassFile) { return '' }
    $path = $PassFile
    if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path $Root $path }
    return (Read-GateTokenFile $path)
}

#endregion

#region HTTP

function Invoke-UpdateHttp {
    # GET: строка ответа или файл (OutFile). Переадресации - вручную: токен уходит только на исходный адрес
    # (скачивание файла релиза переадресует на хранилище GitHub, туда токен не нужен и не передаётся).
    # Подставной GitHub для тестов: переменная CI_FAKE_HTTP - папка, ответ на адрес - файл с именем адреса
    # (не буквы и цифры - «_»), «REDIRECT <адрес>» в файле - переадресация; запросы пишутся в requests.log.
    param([string]$Url, [string]$Accept = 'application/vnd.github+json', [string]$Token = '', [string]$OutFile = '')
    $current = $Url
    $sendToken = [bool]$Token
    for ($hop = 0; $hop -lt 6; $hop++) {
        if ($env:CI_FAKE_HTTP) {
            $name = [regex]::Replace($current, '[^A-Za-z0-9.\-]', '_')
            $file = Join-Path $env:CI_FAKE_HTTP $name
            $auth = 'нет'
            if ($sendToken) { $auth = 'да' }
            [System.IO.File]::AppendAllText((Join-Path $env:CI_FAKE_HTTP 'requests.log'), ("GET {0} токен={1} accept={2}`r`n" -f $current, $auth, $Accept), (New-Object System.Text.UTF8Encoding($false)))
            if (-not (Test-Path -LiteralPath $file)) { throw ("GitHub ответил 404 на {0}" -f $current) }
            $bytes = [System.IO.File]::ReadAllBytes($file)
            $head = [System.Text.Encoding]::UTF8.GetString($bytes, 0, [Math]::Min(9, $bytes.Length))
            if ($head -eq 'REDIRECT ') {
                $current = ([System.Text.Encoding]::UTF8.GetString($bytes)).Substring(9).Trim()
                $sendToken = $false
                continue
            }
            if ($OutFile) { [System.IO.File]::WriteAllBytes($OutFile, $bytes); return $OutFile }
            return [System.Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
        }
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
        $request = [System.Net.HttpWebRequest]::Create($current)
        $request.AllowAutoRedirect = $false
        $request.UserAgent = 'ci-gate'
        $request.Accept = $Accept
        if ($Startup -and -not $OutFile) {
            $request.Timeout = 4000
            $request.ReadWriteTimeout = 4000
        } else {
            $request.Timeout = 60000
            $request.ReadWriteTimeout = 300000
        }
        if ($null -ne $request.Proxy) { $request.Proxy.Credentials = [System.Net.CredentialCache]::DefaultCredentials }
        if ($sendToken) {
            $request.Headers['Authorization'] = 'Bearer ' + $Token
            $request.Headers['X-GitHub-Api-Version'] = '2022-11-28'
        }
        $response = $null
        Test-UiStop
        try { $response = Wait-GhIO ($request.GetResponseAsync()) $request $request.Timeout ([bool]$UiChannel) }
        catch {
            $exception = $_.Exception
            while ($null -ne $exception -and -not ($exception -is [System.Net.WebException])) { $exception = $exception.InnerException }
            if ($null -eq $exception -or $null -eq $exception.Response) { throw ("нет связи с {0}: {1}" -f ([uri]$current).Host, $_.Exception.Message) }
            $response = $exception.Response
        }
        try {
            $code = [int]$response.StatusCode
            if ($code -ge 300 -and $code -lt 400) {
                $next = $response.Headers['Location']
                if (-not $next) { throw ("GitHub ответил {0} без адреса переадресации" -f $code) }
                if (([uri]$next).Host -ne ([uri]$current).Host) { $sendToken = $false }
                $current = $next
                continue
            }
            if ($code -ge 400) {
                $body = Read-GhResponse $response $request ([bool]$UiChannel)
                $message = $body
                try { $message = [string](ConvertFrom-Json $body).message } catch { $message = $body }
                $hint = ''
                if ($code -eq 401) { $hint = ': токен не подходит или истёк' }
                elseif ($code -eq 404) { $hint = ': нет такого репозитория или у токена нет к нему доступа' }
                throw ("GitHub ответил {0}{1} ({2})" -f $code, $hint, $message)
            }
            return (Read-GhResponse $response $request ([bool]$UiChannel) $OutFile)
        }
        finally { $response.Close() }
    }
    throw ("Превышен предел переадресаций при скачивании с {0}. Проверьте адрес релиза и настройки прокси." -f ([uri]$Url).Host)
}

#endregion

#region Релизы

function Get-InstalledVersion {
    # Версия установленного гейта - из заголовка run.ps1 («Версия ГГГГММДД.ЧЧММСС.»).
    $runScript = Join-Path $Root 'run.ps1'
    if (-not (Test-Path -LiteralPath $runScript)) { return '' }
    $head = @(Get-Content -LiteralPath $runScript -Encoding UTF8 -TotalCount 80) -join "`n"
    $found = [regex]::Match($head, 'Версия (\d{8}\.\d{6})\.')
    if ($found.Success) { return $found.Groups[1].Value }
    return ''
}

function Get-GateReleases {
    param([string]$Api, [string]$Repo, [string]$Prefix, [string]$Token)
    $baseUrl = '{0}/repos/{1}/releases?per_page=30' -f $Api.TrimEnd('/'), $Repo
    $tagPattern = '^' + [regex]::Escape($Prefix) + '[0-9]{8}\.[0-9]{6}\z'
    $byVersion = @{}
    $warning = ''
    for ($page = 1; $page -le 10; $page++) {
        $url = $baseUrl
        if ($page -gt 1) { $url += '&page=' + $page }
        Test-UiStop
        try {
            $text = Invoke-UpdateHttp -Url $url -Token $Token
            if (-not $text.TrimStart().StartsWith('[')) { throw 'GitHub вернул некорректный список релизов.' }
            # В Windows PowerShell 5.1 ConvertFrom-Json возвращает массив одним объектом.
            $parsed = ConvertFrom-Json $text
        }
        catch {
            if (-not $byVersion.Count) { throw }
            $warning = 'История неполна: не удалось получить страницу {0} релизов.' -f $page
            break
        }
        if ($null -eq $parsed) { break }
        foreach ($release in @($parsed)) {
            if ($release.draft -or ($release.PSObject.Properties['prerelease'] -and $release.prerelease)) { continue }
            $tagName = [string]$release.tag_name
            if ($tagName -cnotmatch $tagPattern) { continue }
            $version = $tagName.Substring($Prefix.Length)
            if ($byVersion.ContainsKey($version)) { continue }
            $asset = $null
            foreach ($candidate in @($release.assets)) { if ($candidate -and [string]$candidate.name -like 'ci-gate_*.zip') { $asset = $candidate; break } }
            if ($null -eq $asset) { continue }
            $digest = ''
            if ($asset.PSObject.Properties['digest']) { $digest = [string]$asset.digest }
            $notes = ''
            if ($release.PSObject.Properties['body']) { $notes = [string]$release.body }
            $byVersion[$version] = [pscustomobject]@{
                Tag = $tagName; Version = $version; Date = [string]$release.published_at; Notes = Limit-ReleaseNotes $notes 16384
                AssetUrl = [string]$asset.url; AssetName = [string]$asset.name; Digest = $digest; Size = [long]$asset.size
            }
        }
        if (@($parsed).Count -lt 30) { break }
        if (($Startup -or $Latest) -and $byVersion.Count) { break }
        if ($page -eq 10) { $warning = 'История неполна: просмотрено 10 страниц релизов.' }
    }
    return @{ Releases = @($byVersion.Values | Sort-Object Version -Descending); Warning = $warning }
}

function Limit-ReleaseNotes {
    param([string]$Notes, [int]$Limit)
    if ($Notes.Length -le $Limit) { return $Notes }
    $marker = "`n[Описание сокращено]"
    $length = $Limit - $marker.Length
    if ([char]::IsHighSurrogate($Notes[$length - 1])) { $length-- }
    return ($Notes.Substring(0, $length) + $marker)
}

function Show-GateReleaseNotes {
    param($Catalog, $Candidate, [string]$Installed)
    $range = @($Candidate)
    $warning = ''
    if ($Installed -and $Candidate.Version -gt $Installed) {
        $range = @($Catalog.Releases | Where-Object { $_.Version -gt $Installed -and $_.Version -le $Candidate.Version } | Sort-Object Version)
        $warning = $Catalog.Warning
        if (-not $warning -and $Catalog.Releases[-1].Version -gt $Installed -and
            $range[0].Notes -notmatch ('(?m)^Что нового после ' + [regex]::Escape($Installed) + ':\s*$')) {
            $warning = 'История может быть неполна: установленная версия старше доступных релизов.'
        }
    }
    $header = 'Что в {0}' -f $Candidate.Version
    if ($range.Count -gt 1) { $header = 'Что нового: {0} → {1}' -f $Installed, $Candidate.Version }
    $lines = New-Object System.Collections.Generic.List[string]
    if ($warning) { $lines.Add($warning); $lines.Add('') }
    $seen = @{}
    $previous = $Installed
    # Делим объём между версиями: даже одно длинное описание не скроет следующие заголовки.
    $limit = [Math]::Min(16384, [Math]::Floor(65536 / $range.Count))
    foreach ($release in $range) {
        $lines.Add(('{0}, опубликован {1}' -f $release.Tag, $release.Date))
        $lines.Add('')
        $body = $release.Notes.Replace("`r", '')
        $since = [regex]::Match($body, '(?m)^Что нового после ([0-9]{8}\.[0-9]{6}):[ \t]*$')
        if ($since.Success -and $previous -and $since.Groups[1].Value -gt $previous -and $since.Groups[1].Value -lt $release.Version) {
            $lines.Add(('История неполна: отсутствует описание релиза {0}.' -f $since.Groups[1].Value))
        }
        if ($range.Count -gt 1) {
            # В новом формате две служебные строки с SHA, потом разделы ядра и площадки.
            # Старые выпуски в том числе описывали изменения в самих строках с SHA.
            $sections = [regex]::Match($body, '(?m)^Что нового(?: после [0-9]{8}\.[0-9]{6})?:\s*\n(?=(?:Ядро гейта|Площадка):\s*$)')
            if ($sections.Success) { $body = $body.Substring($sections.Index + $sections.Length) }
        }
        $section = ''
        $pendingSection = ''
        if ([string]::IsNullOrWhiteSpace($body)) { $body = 'Описание релиза отсутствует.' }
        $contentStart = $lines.Count
        foreach ($line in (Limit-ReleaseNotes $body $limit).Split("`n")) {
            if ($range.Count -gt 1) {
                if ($line -in @('Ядро гейта:', 'Площадка:')) { $section = $line; $pendingSection = $line; continue }
                if ($line -match '^\s*[-*]\s+(.+)') {
                    $key = $section + "`n" + $Matches[1].Trim()
                    if ($seen.ContainsKey($key)) { continue }
                    $seen[$key] = $true
                }
                if ($pendingSection -and $line.Trim()) { $lines.Add($pendingSection); $pendingSection = '' }
            }
            if ($range.Count -eq 1 -or $line.Trim() -or $lines.Count -gt $contentStart) { $lines.Add($line) }
        }
        if ($lines.Count -eq $contentStart) { $lines.Add('Изменения перечислены выше.') }
        $previous = $release.Version
        if ($release.Version -ne $Candidate.Version) { $lines.Add('') }
    }
    Show-UiPager -Lines $lines.ToArray() -Header $header
}

function Get-FileSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try { $hash = $sha.ComputeHash($stream) } finally { $stream.Dispose(); $sha.Dispose() }
    return (-join @($hash | ForEach-Object { $_.ToString('x2') }))
}

# Порядок в журнале включает поиск релизов. Полоса установки начинается после согласия оператора.
function Write-UpdateInstallStep {
    param([string]$Title, [int]$Completed, [Diagnostics.Stopwatch]$Watch)
    if ($UiChannel) {
        Send-UiEvent @{ kind='progress'; title='Обновление гейта'; detail=$Title;
            done=$Completed; total=4; elapsed=[int]$Watch.Elapsed.TotalSeconds }
    }
    Write-OperationEvent $updateOperation 'step' @{title=$Title;step=($Completed + 2);total=5}
}

function Install-GateRelease {
    # Скачать комплект релиза, проверить, распаковать в updates\<тег> и поставить его install.ps1 в эту папку.
    param($Release, [string]$Token)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Write-UpdateInstallStep 'Скачивание комплекта' 0 $watch
    $updates = Join-Path $Root 'updates'
    $dir = Join-Path $updates $Release.Tag
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $zip = Join-Path $dir $Release.AssetName
    Write-UiStyled -Text ("Скачиваю {0} ({1:N1} МБ)..." -f $Release.AssetName, ($Release.Size / 1MB)) -Color 'DarkGray'
    try { $null = Invoke-UpdateHttp -Url $Release.AssetUrl -Accept 'application/octet-stream' -Token $Token -OutFile $zip }
    catch { throw ("Скачивание {0} прервано. Проверьте доступ к файлу релиза и право записи в {1}, затем повторите обновление. {2}" -f $Release.AssetName, $dir, $_.Exception.Message) }
    Write-UpdateInstallStep 'Проверка комплекта' 1 $watch
    if ($Release.Digest -match '^sha256:([0-9a-fA-F]{64})$') {
        $expected = $Matches[1].ToLowerInvariant()
        $actual = Get-FileSha256 $zip
        if ($actual -ne $expected) { throw ("Контрольная сумма SHA-256 файла {0} не совпала. Получено {1}, в релизе {2}. Установщик не запускался. Скачайте комплект повторно через обновление гейта. Если суммы снова различаются, передайте их автору релиза." -f $Release.AssetName, $actual, $expected) }
        Write-UiStyled -Text 'Контрольная сумма совпала.' -Color 'Green'
    }
    Write-UpdateInstallStep 'Распаковка комплекта' 2 $watch
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $unpacked = Join-Path $dir 'kit'
    try { [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $unpacked, [System.Text.Encoding]::UTF8) }
    catch { throw ("Не удалось распаковать {0} в {1}. Проверьте целостность архива, свободное место и право записи в эту папку. {2}" -f $zip, $unpacked, $_.Exception.Message) }
    $installer = Join-Path $unpacked 'install.ps1'
    if (-not (Test-Path -LiteralPath $installer) -or -not (Test-Path -LiteralPath (Join-Path $unpacked 'ci\run.ps1'))) {
        throw ("В {0} отсутствует install.ps1 или ci\run.ps1. Выберите релиз с полным комплектом гейта." -f $Release.AssetName)
    }
    # Во время скачивания или распаковки оператор мог нажать «Стоп». Файлы установленной версии пока целы.
    Test-UiStop
    # Работающий ci.exe заменить нельзя, а переименовать - можно: новый ляжет рядом, старый уйдёт при следующем обновлении.
    Write-UpdateInstallStep 'Установка комплекта' 3 $watch
    $exe = Join-Path $Root 'ci.exe'
    if (Test-Path -LiteralPath $exe) {
        $old = Join-Path $Root 'ci.exe.old'
        if (Test-Path -LiteralPath $old) {
            try { Remove-Item -LiteralPath $old -Force } catch { $old = Join-Path $Root ('ci.exe.old-{0:yyyyMMddHHmmss}' -f (Get-Date)) }
        }
        try { Move-Item -LiteralPath $exe -Destination $old -Force }
        catch { throw ("Не удалось переименовать {0} в {1} перед установкой. Проверьте право изменения файлов в папке гейта и повторите обновление. {2}" -f $exe, $old, $_.Exception.Message) }
    }
    # Установщик - в этом же процессе: вывод идёт в ci.exe той же кодировкой (дочерний powershell писал бы в OEM).
    Write-UiStyled -Text ("Ставлю {0} в {1}..." -f $Release.Tag, $Root) -Color 'DarkGray'
    $installArgs = @{Target=$Root;Unattended=$true}
    if ($updateOperation -and (Get-Command -Name $installer).Parameters.ContainsKey('OperationContext')) {
        $installArgs['OperationContext'] = $updateOperation
    }
    try { & $installer @installArgs }
    catch { throw ("Установщик {0} прервал обновление в {1}. Проверьте причину ниже и повторите установку из того же комплекта. {2}" -f $installer, $Root, $_.Exception.Message) }
    $record = "{0}`t{1:yyyy-MM-dd HH:mm:ss}`t{2}`r`n" -f $Release.Tag, (Get-Date), $env:USERNAME
    [System.IO.File]::AppendAllText((Join-Path $updates 'installed.txt'), $record, (New-Object System.Text.UTF8Encoding($true)))
}

#endregion

$configPath = $Config
if (-not $configPath) { $configPath = Join-Path $Root 'config.psd1' }
elseif (-not [IO.Path]::IsPathRooted($configPath)) { $configPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($configPath) }
$exitCode = 0
$updateReport = $null
$updateOperation = $null
$startupLaunch = $null
$chosen = $null
$updateOutcome = 'cancelled'
$updateResult = 'Установка отменена.'
$installedText = 'неизвестно'
$targetVersion = $Tag
$token = ''
# Просмотр релизов и проверка при старте, если обновления нет, - без отдельного итога.
if ($Startup) { $startupLaunch = New-GateLaunchMetadata -Operation 'update-gate' }
try {
    if (-not (Test-Path -LiteralPath $configPath)) { throw "Нет файла настроек $configPath. Откройте «Настройки» для создания config.psd1 или укажите существующий файл через -Config." }
    $cfg = Read-UpdateConfig -Path $configPath
    $updateOperation = Start-GateOperation $cfg $configPath 'update-gate'
    $script:UiOperation = $updateOperation
    Write-OperationEvent $updateOperation 'step' @{title='Поиск релизов гейта';step=1;total=5}
    if (-not ($Startup -or $ProbeOnly -or $List)) { $updateReport = Start-GateOperationReport -Operation 'update-gate' -Config $configPath }
    $installed = Get-InstalledVersion
    if ($installed) { $installedText = $installed }
    $repo = [string](Get-UpdateSetting $cfg 'UpdateRepo' '')
    if (-not $repo) { throw 'не задан UpdateRepo (владелец/репозиторий с релизами гейта): «Настройки - Обновление гейта и git»' }
    $api = [string](Get-UpdateSetting $cfg 'UpdateApi' 'https://api.github.com')
    $prefix = [string](Get-UpdateSetting $cfg 'UpdateTagPrefix' 'gate-')
    $token = Get-UpdateToken ([string](Get-UpdateSetting $cfg 'GitHubTokenPassFile' ''))
    if ($MenuOffer) {
        # Предложение принадлежит этому профилю и установке. Загружать можно только Release Asset того же API.
        # GitHub возвращает канонический регистр owner/repo, даже если в настройках он другой.
        $assetPattern = '\A{0}/repos/(?i:{1})/releases/assets/[0-9]+\z' -f [regex]::Escape($api.TrimEnd('/')), [regex]::Escape($repo)
        $release = $MenuOffer.Release
        if ($MenuOffer.Installed -cne $installed -or -not [string]::Equals($MenuOffer.Repo, $repo, [StringComparison]::OrdinalIgnoreCase) -or $MenuOffer.Api -cne $api -or
            $release.Version -cnotmatch '^\d{8}\.\d{6}\z' -or $release.Version -le $installed -or
            $release.Tag -cne ($prefix + $release.Version) -or $release.Tag -cne [IO.Path]::GetFileName($release.Tag) -or
            $release.AssetName -cnotmatch '^ci-gate_[\w.-]+\.zip\z' -or -not [regex]::IsMatch([string]$release.AssetUrl, $assetPattern, [Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
            throw 'Предложение обновления устарело или не соответствует профилю. Откройте список релизов заново.'
        }
        $targetVersion = $release.Version
        $decision = Read-UiChoice -Header ('Доступен гейт {0}. Обновить сейчас?' -f $release.Version) -Keys @('1','2','3') -Labels @(
            ('Обновить до {0}' -f $release.Version), 'Посмотреть изменения и выбрать релиз', 'Позже') -DefaultKey '3' -CancelKey '3'
        if ($decision -eq '3') { exit 0 }
        if ($decision -eq '1') { $catalog = @{ Releases = @($release); Warning = '' } }
        else { $MenuOffer = $null }
    }
    if (-not $MenuOffer) {
        try { $catalog = Get-GateReleases -Api $api -Repo $repo -Prefix $prefix -Token $token }
        catch { throw ("Не удалось получить список релизов {0}. Проверьте доступ к API GitHub и значения UpdateRepo и UpdateApi. Причина: {1}" -f $repo, $_.Exception.Message) }
    }
    $releases = $catalog.Releases
    if ($catalog.Warning) { Write-UiStyled -Text $catalog.Warning -Color 'Yellow' }
    if ($releases.Count -eq 0) { throw ("В {0} нет подходящего релиза с тегом {1}* и файлом ci-gate_*.zip. Сверьте UpdateRepo и UpdateTagPrefix с опубликованным комплектом." -f $repo, $prefix) }
    $newest = $releases[0]
    if ($ProbeOnly) {
        $offer = $null
        $updateOutcome = 'unchanged'
        if ($installed -and $newest.Version -gt $installed) {
            $offer = @{ Installed = $installed; Repo = $repo; Api = $api; Release = $newest }
            $updateOutcome = 'available'
        }
        return [pscustomobject]@{ Offer = $offer }
    }
    if (-not $Startup) { Write-UiSection 'ОБНОВЛЕНИЕ ГЕЙТА' }
    Write-UiStyled -Text ("Гейт: установлен {0}, последний в {1} - {2}" -f $installedText, $repo, $newest.Version) -Color $(if ($installed -and $newest.Version -gt $installed) { 'Yellow' } else { 'Green' })

    if ($MenuOffer) { $chosen = $newest }
    elseif ($Startup) {
        if ($installed -and $newest.Version -gt $installed) {
            $updateReport = Start-GateOperationReport -Operation 'update-gate' -Config $configPath -Launch $startupLaunch
            $targetVersion = $newest.Version
            if (Confirm-Ui -Question ("Доступен гейт {0}, установлен {1}. Обновить сейчас?" -f $newest.Version, $installed) -Yes 'Обновить' -No 'Продолжить' -DefaultNo) { $chosen = $newest }
        } else { $updateOutcome = 'unchanged' }
    }
    elseif ($List) {
        $updateOutcome = 'completed'
        foreach ($release in $releases) {
            $mark = ''
            $relColor = 'Gray'
            if ($release.Version -eq $installed) { $mark = ' [установлен]'; $relColor = 'Green' }
            Write-UiStyled -Text ('  {0}  {1}{2}' -f $release.Version, $release.Date, $mark) -Color $relColor
        }
    }
    elseif ($Tag) {
        $chosen = @($releases | Where-Object { $_.Tag -eq $Tag -or $_.Version -eq $Tag }) | Select-Object -First 1
        if ($null -eq $chosen) { throw ("Релиза {0} нет среди последних в {1}. Запустите update.ps1 -List и выберите тег из списка." -f $Tag, $repo) }
    }
    elseif ($Latest) {
        if ($installed -and $newest.Version -le $installed) {
            $updateOutcome = 'unchanged'
            $updateResult = 'Обновлять нечего: стоит {0}, последний релиз {1}.' -f $installed, $newest.Version
            Write-UiStyled -Text $updateResult -Color 'Green'
        }
        else { $chosen = $newest }
    }
    else {
        $shown = @($releases | Select-Object -First 12)
        $labels = @($shown | ForEach-Object {
                $mark = ''
                if ($_.Version -eq $installed) { $mark = ' - установлен' }
                elseif ($installed -and $_.Version -gt $installed) { $mark = ' - новее' }
                elseif ($installed) { $mark = ' - старее (откат)' }
                $date = $_.Date
                if ($date.Length -ge 16) { $date = $date.Substring(0, 16).Replace('T', ' ') }
                '{0} ({1}){2}' -f $_.Version, $date, $mark
            }) + @('Отмена')
        $notes = @(('Установлен: {0}. Ставится установщиком комплекта без вопросов, свои данные остаются.' -f $installedText))
        $index = Select-UiOne -Header ('Обновление гейта из {0}' -f $repo) -Items $labels -Notes $notes
        if ($index -ge 0 -and $index -lt $shown.Count) {
            $candidate = $shown[$index]
            $targetVersion = $candidate.Version
            Show-GateReleaseNotes -Catalog $catalog -Candidate $candidate -Installed $installed
            $question = 'Поставить {0}?' -f $candidate.Version
            if ($installed -and $candidate.Version -lt $installed) { $question = 'Поставить более старый {0} вместо {1} (откат)?' -f $candidate.Version, $installed }
            if (Confirm-Ui -Question $question -Yes 'Установить' -No 'Отмена' -DefaultNo) { $chosen = $candidate }
        }
    }
    if ($null -ne $chosen) {
        $targetVersion = $chosen.Version
        Add-GateOperationLine -Context $updateReport -Text ('Установка гейта: {0} → {1}.' -f $installedText, $targetVersion)
        Test-UiStop
        try { Install-GateRelease -Release $chosen -Token $token }
        finally { if ($UiChannel) { Send-UiEvent @{ kind='progress-end' } } }
        $updateOutcome = 'updated'
        $updateResult = 'Гейт обновлён до {0}. Работает ещё прежний: новый - после перезапуска ci.' -f $chosen.Version
        Write-UiSection 'Обновление гейта' 'ok'
        Write-UiStyled -Text $updateResult -Color 'Green'
        $exitCode = 10
    }
}
catch {
    $reason = Protect-GateReportText -Text $_.Exception.Message -LiteralValues @($token)
    if ($Startup -and $null -eq $updateReport) { $updateReport = Start-GateOperationReport -Operation 'update-gate' -Config $configPath -Launch $startupLaunch }
    if ($reason -ne 'остановлено из интерфейса ci.exe') { $updateOutcome = 'failed' }
    $updateResult = 'Обновление гейта прервано. {0}' -f $reason
    $exitCode = 1
    if ($ProbeOnly) { throw $updateResult }
    Write-UiStyled -Text $updateResult -Color 'Red'
}
finally {
    if ($UiStopState.Stopping) { $updateOutcome = 'cancelled' }
    if ($updateOutcome -eq 'failed') { Write-OperationEvent $updateOperation 'fail' @{status='failed';exitCode=$exitCode} }
    Write-OperationEvent $updateOperation 'finish' @{status=$updateOutcome;exitCode=$exitCode}
    if ($null -ne $updateReport) {
        if ($null -eq $chosen) {
            $versions = 'До обновления: {0}.' -f $installedText
            if ($targetVersion) { $versions += ' Релиз для установки: {0}.' -f $targetVersion }
            $updateResult = $versions + [Environment]::NewLine + $updateResult
        }
        Complete-GateOperation -Context $updateReport -Outcome $updateOutcome -Text $updateResult
    }
}
exit $exitCode
} while ($false)
if ($UiStopState.Stopping) { throw [OperationCanceledException]::new('остановлено из интерфейса ci.exe') }
