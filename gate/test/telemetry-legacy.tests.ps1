#requires -Version 5.1
@{
    Name = 'telemetry-legacy-live-privacy'
    Text = 'Резервный live-журнал сохраняет время и вид операции, закрывает произвольный текст, команды и данные оператора'
    Run = {
        param($Name)
        $sb = New-Sandbox $Name
        . (Join-Path $sb 'publish.ps1') -Config (Join-Path $sb 'unused-config')
        $lines = @(
            '01:02:03 Началась проверка', '01:02:04 Вопрос оператору: открыть файл Секретов И.И.?',
            '01:02:05 Ответ оператора через 14 с', '01:02:06 [WARN] Проверка клиента: имя@example.invalid',
            '01:02:07 > 1cv8.exe /S hidden-host /N operator /Punknown /UpdateDBCfg',
            '01:02:08 Строка подключения Host=unknown; token=unknown', '01:02:09 Вердикт: GREEN'
        )
        $safe = @(foreach ($line in $lines) { ConvertTo-LiveProgressLine $line })
        Check (($safe -join ' ') -notmatch 'Секретов|unknown|example|hidden-host|/N |открыть файл') 'в резервный журнал скопировано свободное поле'
        foreach ($expected in '01:02:03 Началась проверка','01:02:04 Вопрос оператору','01:02:05 Ответ оператора через 14 с','01:02:06 [WARN]','01:02:07 UpdateDBCfg','01:02:09 Вердикт: GREEN') {
            Check ($safe -ccontains $expected) ('не сохранена безопасная строка ' + $expected)
        }
        Check ((Get-GhRetryDelay @{ 'Retry-After' = '64' } 429) -eq 64) 'проигнорирован Retry-After'
        $after = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 71
        $delay = Get-GhRetryDelay @{'X-RateLimit-Remaining'='0'; 'X-RateLimit-Reset'=[string]$after} 403
        Check ($delay -ge 69 -and $delay -le 71) 'не обработано время сброса лимита'
        Check ((Get-GhRetryDelay @{'X-RateLimit-Remaining'='4999'; 'X-RateLimit-Reset'=[string]$after} 403) -eq 0) 'права доступа ошибочно приняты за лимит'
    }
}
