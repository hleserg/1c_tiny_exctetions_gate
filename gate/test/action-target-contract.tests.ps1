#requires -Version 5.1
function Get-TestTargetContractHash {
    param([string]$Json)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Json))).Replace('-','') }
    finally { $sha.Dispose() }
}

@{
    Name = 'action-target-contract'
    Text = 'Контракт проверенного исполнителя связывает целевую базу, ссылку группы, профиль и членство. Отметки читаются из выбранной базы.'
    Run = {
        param($Name)
        . (Join-Path (Split-Path -Parent $here) 'post-update.ps1')
        . (Join-Path $here 'fakecom.ps1')
        $stateFile = [IO.Path]::GetTempFileName()
        $ref = '10000000-0000-4000-8000-000000000003'
        $profileRef = '10000000-0000-4000-8000-000000000004'
        $rule = @{
            TargetServer='server'; TargetBase='target'; WhenPending='old'
            Catalog='Groups'; LookupName='Group'; ExpectedRef=$ref
            Link=@{Field='Profile';Catalog='Profiles';LookupName='Group';ExpectedRef=$profileRef}
            Member=@{Table='Users';Field='User';Catalog='Users';LookupName='Person'}
        }
        $json = ConvertTo-Json -InputObject @($rule) -Depth 5 -Compress
        $pin = Get-TestTargetContractHash $json
        $rules = @{old=@{RetiredBy='new'}; new=@{ContractJson=$json}}
        $pins = @{new=$pin}
        $testCase = {
            param([string]$Profile, [string[]]$Users, [string[]]$Done, [string]$TargetServer, [string]$Expected, [string]$ProfileCardRef=$profileRef)
            $group = @{catalog='Groups';name='Group';ref=$ref;deleted=$false;folder=$false; links=@{Profile=$Profile}; members=@{Users=@{User=$Users}}}
            $profileCard = @{catalog='Profiles';name='Group';ref=$ProfileCardRef;deleted=$false;folder=$false}
            $person = @{catalog='Users';name='Person';ref='user-id';deleted=$false;folder=$false}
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
            & $testCase $profileRef @('user-id') @() 'server' ''
            & $testCase 'wrong' @('user-id') @() 'server' 'Profile'
            $replacementRef = '10000000-0000-4000-8000-000000000009'
            & $testCase $replacementRef @('user-id') @() 'server' 'другая ссылка' $replacementRef
            & $testCase $profileRef @() @() 'server' 'Users'
            & $testCase $profileRef @('user-id','user-id') @() 'server' 'Users'
            & $testCase $profileRef @('user-id') @() 'other' 'привязка'
            & $testCase 'wrong' @() @('old') 'server' ''
            $rules.old.RetiredBy = 'unrelated'
            & $testCase 'wrong' @() @('old') 'server' 'RetiredBy'
            $rules.old.RetiredBy = 'new'
            $rules.new.ContractJson = $json + ' '
            & $testCase $profileRef @('user-id') @() 'server' 'SHA-256'
            $rules.Remove('new')
            & $testCase $profileRef @('user-id') @() 'server' 'отсутствует'
            & $testCase 'wrong' @() @('new') 'server' ''
        } finally { Remove-Item -LiteralPath $stateFile -Force }
    }
}
@{
    Name = 'action-target-absence'
    Text = 'Отсутствие прямого членства по ссылкам и именам, однозначность участника и отсутствие любых одноимённых записей в целевой базе.'
    Run = {
        param($Name)
        . (Join-Path (Split-Path -Parent $here) 'post-update.ps1')
        . (Join-Path $here 'fakecom.ps1')
        $file = [IO.Path]::GetTempFileName()
        $groupRef = '10000000-0000-4000-8000-000000000001'
        $profileRef = '20000000-0000-4000-8000-000000000002'
        $otherGroup = '10000000-0000-4000-8000-000000000003'
        $otherProfile = '20000000-0000-4000-8000-000000000004'
        $person = @{catalog='Users';name='Person';ref='user-id';deleted=$false;folder=$false}
        $source = @{catalog='Groups';name='Source';ref=$groupRef;deleted=$false;folder=$false
            links=@{Profile=$profileRef};members=@{Users=@{User=@('other-user')}}}
        $profile = @{catalog='Profiles';name='Source';ref=$profileRef;deleted=$false;folder=$false}
        $rule = @{Expectation='NoDirectMember';Catalog='Groups';LookupName='Source';ExpectedRef=$groupRef
            Link=@{Field='Profile';Catalog='Profiles';LookupName='Source';ExpectedRef=$profileRef}
            Member=@{Table='Users';Field='User';Catalog='Users';LookupName='Person'}}
        $absent = @{Expectation='Absent';Catalog='Groups';LookupName='New'}
        $testCase = {
            param([hashtable]$Condition,[object[]]$Cards,[string]$Expected,[switch]$QueryError,[switch]$Unpinned)
            $fixture = @{bases=@{target=@{actionTargets=$Cards;actionTargetCatalogs=@('Groups','Profiles','Users');failTargetMembershipQuery=[bool]$QueryError}}}
            [IO.File]::WriteAllText($file,($fixture | ConvertTo-Json -Depth 10))
            $connection = New-FakeComConnection $file 'target'
            $json = ConvertTo-Json -InputObject @($Condition) -Depth 5 -Compress
            $rules = @{new=@{ContractJson=$json}}
            $pins = @{new=(Get-TestTargetContractHash $json)}
            if ($Unpinned) { $rules.new=$Condition; $pins=@{} }
            $problem = ''
            try { Assert-GateActionTargets $connection Done $rules @('new') 'server' 'target' $pins }
            catch { $problem = $_.Exception.Message }
            if ($Expected) { Check ($problem -match $Expected) ("Ожидали «{0}», получили «{1}»." -f $Expected,$problem) }
            else { Check (-not $problem) ("Проверка остановилась: " + $problem) }
        }
        try {
            & $testCase $rule @($person) ''
            & $testCase $rule @($person,$profile,$source) ''
            & $testCase $rule @($person,$person) 'несколько'
            & $testCase $rule @($profile) 'нет элемента'
            $inactive = $person.Clone()
            $inactive.deleted = $true
            & $testCase $rule @($inactive) 'помечена'
            & $testCase $rule @($person) 'Ошибка чтения' -QueryError
            & $testCase $rule @($person) 'SHA-256' -Unpinned

            # Во всех четырёх случаях сохраняется только один признак исходного членства.
            $drift = $source.Clone()
            $drift.members = @{Users=@{User=@('user-id')}}
            $drift.name = 'Renamed'
            $drift.links = @{Profile=$otherProfile}
            & $testCase $rule @($person,$drift) 'прямое членство'
            $drift.ref = $otherGroup
            $drift.name = 'Source'
            $drift.deleted = $true
            & $testCase $rule @($person,$drift,$source) 'прямое членство'
            $drift.name = 'Renamed'
            $drift.links.Profile = $profileRef
            & $testCase $rule @($person,$drift) 'прямое членство'
            $drift.links.Profile = $otherProfile
            $profile.ref = $otherProfile
            & $testCase $rule @($person,$drift,$profile) 'прямое членство'
            & $testCase $rule @($person,$drift) ''

            foreach ($part in @($rule,$rule.Link)) {
                $original = $part.ExpectedRef
                foreach ($bad in @('',[guid]::Empty.ToString(),'broken')) {
                    $part.ExpectedRef = $bad
                    & $testCase $rule @($person) 'UUID'
                }
                $part.Remove('ExpectedRef')
                & $testCase $rule @($person) 'UUID'
                $part.ExpectedRef = $original
            }
            $rule.Member.Table = 'Bad-Table'
            & $testCase $rule @($person) 'имя метаданных'
            $rule.Member.Table = 'Users'
            $rule.Link.Catalog = 'MissingCatalog'
            & $testCase $rule @($person) 'MissingCatalog'
            $rule.Link.Catalog = 'Profiles'
            $invalid = $rule.Clone()
            $invalid.Remove('Member')
            & $testCase $invalid @($person) 'Member'

            $entry = $source.Clone()
            $entry.name = 'New'
            $otherCatalog = $profile.Clone()
            $otherCatalog.name = 'New'
            & $testCase $absent @($otherCatalog) ''
            & $testCase $absent @($entry) 'уже есть запись'
            $entry.deleted = $true
            & $testCase $absent @($entry) 'уже есть запись'
            $entry.deleted = $false
            $entry.folder = $true
            & $testCase $absent @($entry) 'уже есть запись'
            & $testCase $absent @($entry,$entry) 'уже есть запись'
            $invalid = $absent.Clone()
            $invalid.ExpectedRef = $groupRef
            & $testCase $invalid @() 'нельзя'
            $invalid = $absent.Clone()
            $invalid.Expectation = 'absent'
            & $testCase $invalid @() 'неизвестная'
            $absent.Catalog = 'MissingCatalog'
            & $testCase $absent @() 'справочника MissingCatalog нет'
        } finally { Remove-Item -LiteralPath $file -Force }
    }
}
@{
    Name = 'action-target-bsp-value'
    Text = 'Право на значение БСП подтверждается одной рассчитанной строкой для точной группы, вида и значения.'
    Run = {
        param($Name)
        . (Join-Path (Split-Path -Parent $here) 'post-update.ps1')
        . (Join-Path $here 'fakecom.ps1')
        $file = [IO.Path]::GetTempFileName()
        $groupRef = '10000000-0000-4000-8000-000000000001'
        $group = @{catalog='Groups';name='Source';ref=$groupRef;deleted=$false;folder=$false}
        $rule = @{Expectation='BspValueAllowed';Catalog='Groups';LookupName='Source';ExpectedRef=$groupRef;
            Value=@{Enumeration='Kinds';Name='First'};TargetServer='server';TargetBase='target';WhenPending='prior'}
        $basis = @{group=$groupRef;enumeration='Kinds';allowed=$true}
        $exception = @{group=$groupRef;enumeration='Kinds';value='First';allowed=$true}
        $deny = $basis.Clone()
        $deny.allowed = $false
        $exDeny = $exception.Clone()
        $exDeny.allowed = $false
        $fixture = @{actionTargets=@($group);bspRlsEnabled=$true;actionTargetEnums=@{Kinds=@('First','Second');OtherKinds=@('First')};doneActions=@()}
        $testCase = {
            param([array]$Defaults,[array]$Exceptions,[string]$Expected,[switch]$Tamper,[switch]$Unpinned)
            $fixture.actionTargetDefaults = $Defaults
            $fixture.actionTargetExceptions = $Exceptions
            [IO.File]::WriteAllText($file,(@{bases=@{target=$fixture}} | ConvertTo-Json -Depth 10))
            $connection = New-FakeComConnection $file 'target'
            $json = ConvertTo-Json -InputObject @($rule) -Depth 8 -Compress
            $pins = @{current=(Get-TestTargetContractHash $json)}
            if ($Tamper) { $json += ' ' }
            $rules = @{current=@{ContractJson=$json};prior=@{RetiredBy='current'}}
            if ($Unpinned) { $rules.current=$rule; $pins=@{} }
            $problem = ''
            try { Assert-GateActionTargets $connection 'Done' $rules @('current') 'server' 'target' $pins }
            catch { $problem = $_.Exception.Message }
            if ($Expected) { Check ($problem -match $Expected) ("Ожидали «{0}», получили «{1}»." -f $Expected,$problem) }
            else { Check (-not $problem) ("Не принято подтверждённое право: " + $problem) }
        }
        try {
            & $testCase @($basis) @() ''
            & $testCase @($deny) @($exception) ''
            & $testCase @($deny) @() 'значение запрещено'
            & $testCase @($basis) @($exDeny) 'значение запрещено'
            & $testCase @() @() 'отсутствует строка'
            & $testCase @() @($exception) 'отсутствует строка'
            & $testCase @($basis,$basis) @() 'несколько строк'
            & $testCase @($basis) @($exception,$exDeny) 'несколько строк'
            $wrongGroup = $basis.Clone()
            $wrongGroup.group = '10000000-0000-4000-8000-000000000002'
            $wrongKind = $basis.Clone()
            $wrongKind.enumeration = 'OtherKinds'
            & $testCase @($wrongGroup,$wrongKind) @() 'отсутствует строка'
            $other = $exception.Clone()
            $other.value = 'Second'
            $otherKind = $exception.Clone()
            $otherKind.enumeration = 'OtherKinds'
            $otherGroup = $exception.Clone()
            $otherGroup.group = $wrongGroup.group
            & $testCase @($deny) @($other,$otherKind,$otherGroup) 'значение запрещено'
            $bad = $basis.Clone()
            $bad.allowed = 'true'
            & $testCase @($bad) @() 'не булев'
            & $testCase @($bad) @($exception) 'не булев'
            $bad = $exception.Clone()
            $bad.allowed = 1
            & $testCase @($basis) @($bad) 'не булев'
            $fixture.failBspValueQuery = $true
            & $testCase @($basis) @() 'Нет доступа'
            $fixture.bspRlsEnabled = $false
            & $testCase @($basis) @() 'не подтверждено право БСП.*уровне записей выключено'
            $fixture.failBspValueQuery = $false
            $fixture.bspRlsEnabled = 'true'
            & $testCase @($basis) @() 'не булев'
            $fixture.Remove('bspRlsEnabled')
            & $testCase @($basis) @() 'не подтверждено право БСП.*ОграничиватьДоступНаУровнеЗаписей'
            $fixture.bspRlsEnabled = $true
            $fixture.failBspRlsRead = $true
            & $testCase @($basis) @() 'не подтверждено право БСП.*нет права чтения константы'
            $fixture.failBspRlsRead = $false
            & $testCase @($basis) @() 'SHA-256' -Tamper
            & $testCase @($basis) @() 'SHA-256' -Unpinned
            $fixture.doneActions = @('prior')
            & $testCase @() @() ''
            & $testCase @() @() 'SHA-256' -Tamper
            $fixture.doneActions = @('current')
            & $testCase @() @() ''
            $fixture.doneActions = @()
            $group.ref = $wrongGroup.group
            & $testCase @($basis) @() 'другая ссылка'
            $group.ref = $groupRef
            $rule.ExpectedRef = [guid]::Empty.ToString()
            & $testCase @($basis) @() 'UUID'
            $rule.Remove('ExpectedRef')
            & $testCase @($basis) @() 'UUID'
            $rule.ExpectedRef = $groupRef
            $rule.Value.Name = 'Unknown'
            & $testCase @($basis) @() 'нет значения'
            $rule.Value.Enumeration = 'Missing'
            & $testCase @($basis) @() 'нет перечисления'
            $rule.Value = @{Enumeration='Kinds';Name='First';Query='ВЫБРАТЬ 1'}
            & $testCase @($basis) @() 'идентификаторы'
            $rule.Value = @{Enumeration='Kinds';Name='First()'}
            & $testCase @($basis) @() 'идентификаторы'
            $rule.Value = @{Enumeration='Kinds'}
            & $testCase @($basis) @() 'требует Enumeration'
            $rule.Value = @{Enumeration='Kinds';Name='First'}
            $rule.Expectation = 'Absent'
            & $testCase @($basis) @() 'Value допускается только'
            $rule.Expectation = 'BspValueAllowed'
            $rule.Remove('Value')
            & $testCase @($basis) @() 'требует Catalog'
        } finally { Remove-Item -LiteralPath $file -Force }
    }
}
