#requires -Version 5.1
@{
    Name = 'action-target-contract'
    Text = 'Контракт проверенного исполнителя связывает целевую базу, ссылку группы, профиль и членство. Отметки читаются из выбранной базы.'
    Run = {
        param($Name)
        . (Join-Path (Split-Path -Parent $here) 'post-update.ps1')
        . (Join-Path $here 'fakecom.ps1')
        $stateFile = [IO.Path]::GetTempFileName()
        $ref = '10000000-0000-4000-8000-000000000003'
        $rule = @{
            TargetServer='server'; TargetBase='target'; WhenPending='old'
            Catalog='Groups'; LookupName='Group'; ExpectedRef=$ref
            Link=@{Field='Profile';Catalog='Profiles';LookupName='Profile'}
            Member=@{Table='Users';Field='User';Catalog='Users';LookupName='Person'}
        }
        $json = ConvertTo-Json -InputObject @($rule) -Depth 5 -Compress
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $pin = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($json))).Replace('-','') }
        finally { $sha.Dispose() }
        $rules = @{old=@{RetiredBy='new'}; new=@{ContractJson=$json}}
        $pins = @{new=$pin}
        $testCase = {
            param([string]$Profile, [string[]]$Users, [string[]]$Done, [string]$TargetServer, [string]$Expected)
            $group = @{name='Group';ref=$ref;deleted=$false;folder=$false; links=@{Profile=$Profile}; members=@{Users=@{User=$Users}}}
            $profileCard = @{name='Profile';ref='profile-id';deleted=$false;folder=$false}
            $person = @{name='Person';ref='user-id';deleted=$false;folder=$false}
            $fixture = @{bases=@{target=@{actionTargets=@($group,$profileCard,$person);doneActions=$Done}}}
            [IO.File]::WriteAllText($stateFile,($fixture | ConvertTo-Json -Depth 10))
            $connection = New-FakeComConnection $stateFile target
            $problem = ''
            try { Assert-GateActionTargets $connection Done $rules @('new') $TargetServer 'target' $pins }
            catch { $problem = $_.Exception.Message }
            if ($Expected) { Check ([bool]$problem -and $problem -match $Expected) ("Ожидали «{0}», получили «{1}»." -f $Expected,$problem) }
            else { Check (-not $problem) ("Действительная привязка не принята. " + $problem) }
        }
        try {
            & $testCase 'profile-id' @('user-id') @() 'server' ''
            & $testCase 'wrong' @('user-id') @() 'server' 'Profile'
            & $testCase 'profile-id' @() @() 'server' 'Users'
            & $testCase 'profile-id' @('user-id','user-id') @() 'server' 'Users'
            & $testCase 'profile-id' @('user-id') @() 'other' 'привязка'
            & $testCase 'wrong' @() @('old') 'server' ''
            $rules.old.RetiredBy = 'unrelated'
            & $testCase 'wrong' @() @('old') 'server' 'RetiredBy'
            $rules.old.RetiredBy = 'new'
            $rules.new.ContractJson = $json + ' '
            & $testCase 'profile-id' @('user-id') @() 'server' 'SHA-256'
            $rules.Remove('new')
            & $testCase 'profile-id' @('user-id') @() 'server' 'отсутствует'
            & $testCase 'wrong' @() @('new') 'server' ''
        } finally { Remove-Item -LiteralPath $stateFile -Force }
    }
}
