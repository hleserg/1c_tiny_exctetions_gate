#requires -Version 5.1
# Общие вспомогательные функции ядра гейта (подключается точкой из run.ps1, deploy.ps1, publish.ps1, update.ps1).
# Только функции без объявления $script:-переменных на верхнем уровне.

function Resolve-RootPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    # Явно корень скрипта: имена переменных PowerShell без учёта регистра, и локальная $root вызывающей функции
    # подменяла бы корень (было: токен для типовой искался в git\<репозиторий>\secrets).
    return (Join-Path $script:Root $Path)
}

function Get-Setting {
    param([hashtable]$Table, [string]$Key, $Default)
    if ($Table.ContainsKey($Key) -and $null -ne $Table[$Key]) { return $Table[$Key] }
    return $Default
}

function Get-MaskedLine {
    # Чувствительное - звёздочками, одной обработкой на консоль, run.log и всё, что из них собирается (отчёты, итог
    # в GitHub): пароль и код разрешения входа в ключах запуска 1С (/P, /UC) и в строке соединения (Pwd=, UC=) и
    # само значение UnlockCode, где бы оно ни встретилось, - если в нём шесть знаков и больше (короткий код вроде
    # «0» совпал бы с обычными цифрами текста; он закрыт в ключах и строке соединения).
    param([string]$Line)
    return (Protect-GateReportText -Text $Line -LiteralValues $script:MaskValues)
}

function Write-RunLog {
    param([string]$Text)
    if ($script:GateOperation -and (Get-Command Write-UiTelemetryLog -CommandType Function -ErrorAction SilentlyContinue)) {
        Write-UiTelemetryLog -Operation $script:GateOperation -Text $Text
    }
    $stamp = Get-Date -Format 'HH:mm:ss'
    [System.IO.File]::AppendAllText($script:RunLogPath, ("{0} {1}`r`n" -f $stamp, (Get-MaskedLine $Text)), $Utf8Bom)
}

function Get-GhKeyringToken {
    $gh = Get-Command gh.exe -CommandType Application -ErrorAction Stop
    $token = & $gh.Source auth token --hostname github.com 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $token) { throw 'Для гейта нужен вход GitHub CLI в профиле Windows.' }
    return ([string]$token).Trim()
}

function Get-PlainPassword {
    param([string]$PassFile)
    if ($PassFile -eq 'gh-keyring') { return (Get-GhKeyringToken) }
    if ([string]::IsNullOrWhiteSpace($PassFile)) { return '' }
    $path = Resolve-RootPath $PassFile
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Нет файла пароля: $path. Создай его: .\run.ps1 -SavePassword `"$PassFile`""
    }
    try {
        $encrypted = (Get-Content -LiteralPath $path -Raw).Trim()
        $secure = ConvertTo-SecureString -String $encrypted
    }
    catch {
        throw ("Не удалось прочитать сохранённый пароль из {0}. Проверь доступ к файлу и учётную запись Windows, под которой его сохранили. При смене пользователя или компьютера сохрани пароль заново через -SavePassword. Причина: {1}" -f $path, $_.Exception.Message)
    }
    $credential = New-Object System.Management.Automation.PSCredential('user', $secure)
    return $credential.GetNetworkCredential().Password
}

function Get-GateAdminPassword {
    param([hashtable]$Config, [string]$Server, [string]$Base, [string]$User, [string]$PassFile)
    if ([bool](Get-Setting $Config 'UseLocalCredentialManager' $false)) {
        if (-not (Get-Command Get-LocalGatePassword -CommandType Function -ErrorAction SilentlyContinue)) {
            . (Join-Path $script:Root 'local-credential.ps1')
        }
        return (Get-LocalGatePassword -Server $Server -Base $Base -User $User)
    }
    return (Get-PlainPassword $PassFile)
}

function Get-ToolSourceHash {
    # Отпечаток выгрузки обработки в файлы: <Имя>.xml и папка <Имя>, путь и хеш каждого файла.
    # Единая реализация для run.ps1 и deploy.ps1.
    param([string]$Xml)
    $sourceRoot = Split-Path -Parent $Xml
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $files = @(Get-Item -LiteralPath $Xml)
    $dir = Join-Path $sourceRoot ([System.IO.Path]::GetFileNameWithoutExtension($Xml))
    if (Test-Path -LiteralPath $dir) { $files += @(Get-ChildItem -LiteralPath $dir -Recurse -File) }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($file in @($files | Sort-Object FullName)) {
        $relative = $file.FullName.Substring($sourceRoot.Length + 1).Replace('\', '/')
        $lines.Add(('{0}={1}' -f $relative, [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($file.FullName))).Replace('-', '')))
    }
    return [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))).Replace('-', '')
}

function Test-GateAllowedTestBaseName {
    # Проверяет, что имя базы допустимо для операций с тестовой базой:
    # не входит в ForbiddenBases и ProdBase, и либо совпадает с $Pattern, либо указано в AllowedTestBases.
    param(
        [string]$BaseName,
        [hashtable]$Config,
        [string]$Pattern = 'temp|test|copy|tmp|dev|sandbox|stand|тест|копи|стенд|песочниц'
    )
    if ([string]::IsNullOrWhiteSpace($BaseName)) { return $false }
    $normalized = $BaseName.Trim()
    foreach ($item in @(Get-Setting $Config 'ForbiddenBases' @() | Where-Object { $_ })) {
        if ($normalized -ieq ([string]$item).Trim()) { return $false }
    }
    $prod = ([string](Get-Setting $Config 'ProdBase' '')).Trim()
    if ($prod -and ($normalized -ieq $prod)) { return $false }
    if ($normalized -match $Pattern) { return $true }
    foreach ($allowed in @(Get-Setting $Config 'AllowedTestBases' @() | Where-Object { $_ })) {
        if ($normalized -ieq ([string]$allowed).Trim()) { return $true }
    }
    return $false
}

function Get-SessionAppName {
    param([string]$App)
    switch ($App) {
        'BackgroundJob' { return 'фоновое задание' }
        '1CV8C' { return 'тонкий клиент' }
        '1CV8' { return 'толстый клиент' }
        'Designer' { return 'конфигуратор' }
        'WebClient' { return 'веб-клиент' }
        'COMConnection' { return 'COM-соединение' }
        'WSConnection' { return 'веб-сервис' }
        'HTTPServiceConnection' { return 'HTTP-сервис' }
        'SrvrConsole' { return 'консоль кластера' }
        default { return $App }
    }
}

function Format-ClusterSession {
    param($Session)
    $text = "сеанс {0}: {1}, с {2}" -f $Session.SessionID, (Get-SessionAppName ([string]$Session.AppID)), $Session.StartedAt
    $user = ''
    $computer = ''
    try { $user = [string]$Session.userName } catch { $user = '' }
    try { $computer = [string]$Session.Host } catch { $computer = '' }
    if ($user) { $text += (", пользователь {0}" -f $user) }
    if ($computer) { $text += (", компьютер {0}" -f $computer) }
    return $text
}
