# Hosted-only acceptance: deliberately refuses local and self-hosted execution.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') {
    throw 'Two-account acceptance may run only on a fresh GitHub-hosted Windows runner.'
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Hosted coordinator must be administrator.' }

function Set-FixtureAcl($path, $owner, $grants) {
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($owner)
    foreach ($grant in $grants) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($grant[0], $grant[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    [IO.Directory]::SetAccessControl($path, $acl)
}
function Quote-Literal($value) { return "'" + $value.Replace("'", "''") + "'" }
function Start-Identity($credential, $script, $label) {
    $parseErrors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($script, [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count) { throw "Invalid generated $label script." }
    # CreateProcessWithLogonW has a 1024-character command-line limit. The
    # administrator-owned public directory grants both identities read/execute
    # only; these fixed scripts contain paths/SIDs, never account credentials.
    $scriptPath = Join-Path $public "$label.ps1"
    [IO.File]::WriteAllText($scriptPath, $script, [Text.UTF8Encoding]::new($false))
    $executable = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"'
    if ($executable.Length + $arguments.Length + 4 -ge 1024) { throw 'Secondary-logon command is too long.' }
    $process = Start-Process -FilePath $executable -Credential $credential -WindowStyle Hidden -PassThru -WorkingDirectory $public -ArgumentList $arguments -RedirectStandardOutput (Join-Path $logs "$label.stdout") -RedirectStandardError (Join-Path $logs "$label.stderr")
    # Windows PowerShell otherwise loses ExitCode for credentialed/redirected
    # processes when their handle was not cached before they exited.
    $null = $process.Handle
    return $process
}
function Wait-Identity($process, $label, $milliseconds) {
    if (!$process.WaitForExit($milliseconds)) { throw "$label exceeded its acceptance deadline." }
    if ($null -eq $process.ExitCode) { throw "$label exit status was unavailable." }
    if ($process.ExitCode -ne 0) {
        Get-Content -LiteralPath (Join-Path $logs "$label.stdout"), (Join-Path $logs "$label.stderr") | Write-Host
        throw "$label failed with exit code $($process.ExitCode)."
    }
}

# Use platform-owned ancestry, independently of runneradmin workspace/temp ACLs.
$fixture = Join-Path ([IO.Path]::GetPathRoot($env:SystemRoot)) ('pnltrace-permissions-' + [Guid]::NewGuid().ToString('N'))
$public = Join-Path $fixture 'public'
$logs = Join-Path $fixture 'logs'
$accounts = @()
$processes = @()
$passwords = @()
$failure = $null
$cleanupFailures = @()
try {
    $credentials = @()
    foreach ($suffix in @('a', 'b')) {
        $name = 'pnlp' + [Guid]::NewGuid().ToString('N').Substring(0, 10) + $suffix
        $random = New-Object byte[] 32
        $generator = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $generator.GetBytes($random) } finally { $generator.Dispose() }
        $plain = [Convert]::ToBase64String($random) + 'aA!9'
        $password = ConvertTo-SecureString -String $plain -AsPlainText -Force
        $plain = $null
        [Array]::Clear($random, 0, $random.Length)
        $passwords += $password
        $user = New-LocalUser -Name $name -Password $password -AccountNeverExpires -UserMayNotChangePassword
        $accounts += $user
        if (@(Get-LocalGroupMember -SID 'S-1-5-32-545' | Where-Object { $_.SID -eq $user.SID }).Count -eq 0) {
            Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $user
        }
        if (@(Get-LocalGroupMember -SID 'S-1-5-32-544' | Where-Object { $_.SID -eq $user.SID }).Count -ne 0) {
            throw 'Acceptance account unexpectedly belongs to Administrators.'
        }
        $credentials += [Management.Automation.PSCredential]::new("$env:COMPUTERNAME\$name", $password)
    }
    $producerSid = $accounts[0].SID
    $observerSid = $accounts[1].SID
    if ($producerSid -eq $observerSid) { throw 'Acceptance identities must be distinct.' }
    $admins = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $everyone = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
    $baseGrants = @(@($admins, 'FullControl'), @($system, 'FullControl'))
    [IO.Directory]::CreateDirectory($fixture) | Out-Null
    Set-FixtureAcl $fixture $admins ($baseGrants + @(@($producerSid, 'ReadAndExecute'), @($observerSid, 'ReadAndExecute')))
    foreach ($name in @('public', 'logs', 'private', 'store', 'shared-temp', 'unsafe-store', 'protocol', 'observer')) {
        [IO.Directory]::CreateDirectory((Join-Path $fixture $name)) | Out-Null
    }
    Set-FixtureAcl (Join-Path $fixture 'private') $admins ($baseGrants + @(@($producerSid, 'FullControl'), @($observerSid, 'ReadAndExecute')))
    Set-FixtureAcl (Join-Path $fixture 'store') $admins ($baseGrants + @(@($producerSid, 'FullControl'), @($observerSid, 'ReadAndExecute')))
    Set-FixtureAcl (Join-Path $fixture 'shared-temp') $admins ($baseGrants + @(@($producerSid, 'FullControl'), @($everyone, 'ReadAndExecute')))
    Set-FixtureAcl (Join-Path $fixture 'unsafe-store') $admins ($baseGrants + @(@($producerSid, 'FullControl'), @($observerSid, 'Modify')))
    Set-FixtureAcl (Join-Path $fixture 'protocol') $admins ($baseGrants + @(@($producerSid, 'FullControl'), @($observerSid, 'ReadAndExecute')))
    Set-FixtureAcl (Join-Path $fixture 'observer') $admins ($baseGrants + (, @($observerSid, 'FullControl')))
    Copy-Item -LiteralPath 'build/Release/pnltrace-kernel.exe' -Destination (Join-Path $public 'kernel.exe')
    Copy-Item -LiteralPath 'examples/trades.tsv' -Destination (Join-Path $public 'input.tsv')
    Copy-Item -LiteralPath 'test/windows_permissions_worker.exs' -Destination $public
    Copy-Item -LiteralPath '_build/dev/lib/pnltrace/ebin' -Destination $public -Recurse
    [IO.File]::WriteAllText((Join-Path $public 'control.txt'), "public permission control`n")
    $elixir = (Get-Command elixir.bat -ErrorAction Stop).Source
    $otpBin = Split-Path (Get-Command erl.exe -ErrorAction Stop).Source
    [IO.File]::WriteAllText((Join-Path $fixture 'shared-temp/control.txt'), "public permission control`n")
    $rootLiteral = Quote-Literal $fixture
    $identityCheck = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$token = [Security.Principal.WindowsPrincipal]::new($identity)
if ($token.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Acceptance process must have a non-administrator token.' }
'@
    $producerScript = $identityCheck + "`n" + @"
`$root = $rootLiteral
if (`$identity.User.Value -ne '$($producerSid.Value)') { throw 'Wrong producer identity.' }
`$env:LOCALAPPDATA = Join-Path `$root 'private'
`$env:TEMP = Join-Path `$root 'shared-temp'
`$env:TMP = `$env:TEMP
`$env:TMPDIR = `$env:TEMP
`$env:PATH = $(Quote-Literal $otpBin) + ';' + `$env:PATH
& $(Quote-Literal $elixir) -pa (Join-Path `$root 'public/ebin') (Join-Path `$root 'public/windows_permissions_worker.exs') `$root
if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
"@
    $producer = Start-Identity $credentials[0] $producerScript 'producer'
    $processes += $producer
    $ready = Join-Path $fixture 'protocol/ready.json'
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while (!(Test-Path -LiteralPath $ready)) {
        if ($producer.HasExited) { Wait-Identity $producer 'producer' 0; throw 'Producer exited without a live stage.' }
        if ($deadline.Elapsed.TotalSeconds -gt 120) { throw 'Producer did not publish its live-stage rendezvous.' }
        Start-Sleep -Milliseconds 100
    }
    $observerScript = $identityCheck + "`n" + @"
`$root = $rootLiteral
if (`$identity.User.Value -ne '$($observerSid.Value)') { throw 'Wrong observer identity.' }
"@ + "`n" + @'
if ([IO.File]::ReadAllText((Join-Path $root 'public/control.txt')) -ne "public permission control`n") { throw 'Public read control failed.' }
if ([IO.File]::ReadAllText((Join-Path $root 'shared-temp/control.txt')) -ne "public permission control`n") { throw 'Shared TEMP read control failed.' }
$stage = ([IO.File]::ReadAllText((Join-Path $root 'protocol/ready.json')) | ConvertFrom-Json).stage
$privateRoot = [IO.Path]::GetFullPath((Join-Path $root 'private')) + '\'
if (![IO.Path]::GetFullPath($stage).StartsWith($privateRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected fixture stage.' }
foreach ($name in @('input.tsv', 'result.json')) {
    $path = Join-Path $stage $name
    foreach ($access in @([IO.FileAccess]::Read, [IO.FileAccess]::Write)) {
        $denied = $false
        try {
            $stream = [IO.File]::Open($path, [IO.FileMode]::Open, $access, [IO.FileShare]::ReadWrite)
            $stream.Dispose()
        } catch {
            if ($_.Exception.GetBaseException() -is [UnauthorizedAccessException]) { $denied = $true }
            else { throw }
        }
        if (!$denied) { throw "Expected access-denied for protected $name ($access)." }
    }
}
[IO.File]::WriteAllText((Join-Path $root 'observer/passed.txt'), 'public-read; ledger-read-denied; ledger-write-denied; output-read-denied; output-write-denied; non-admin')
'@
    $observer = Start-Identity $credentials[1] $observerScript 'observer'
    $processes += $observer
    Wait-Identity $observer 'observer' 30000
    if (!(Test-Path -LiteralPath (Join-Path $fixture 'observer/passed.txt'))) { throw 'Missing observer assertions.' }
    [IO.File]::WriteAllText((Join-Path $fixture 'protocol/release'), 'verified')
    Wait-Identity $producer 'producer' 30000
    if (!(Test-Path -LiteralPath (Join-Path $fixture 'protocol/producer-passed'))) { throw 'Missing producer assertions.' }
    Write-Host 'PASS: two distinct standard-account tokens; public read succeeds; protected live ledger/output reads and write-opens return access denied.'
    Write-Host 'PASS: stock-kernel capture/replay bytes match with read-shared TEMP; write-shared store rejects before staging; protected stages clean up.'
} catch {
    $failure = $_
    foreach ($label in @('producer', 'observer')) {
        foreach ($extension in @('stdout', 'stderr')) {
            $log = Join-Path $logs "$label.$extension"
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log | Write-Host }
        }
    }
} finally {
    # A failed observer should still let a live producer leave its callback and
    # remove its protected stage/compiler scratch before bounded termination.
    try {
        $protocol = Join-Path $fixture 'protocol'
        if (Test-Path -LiteralPath $protocol) {
            [IO.File]::WriteAllText((Join-Path $protocol 'release'), 'cleanup')
        }
    } catch { $cleanupFailures += 'producer release failed' }
    foreach ($process in $processes) {
        try {
            if (!$process.HasExited -and !$process.WaitForExit(10000)) {
                & "$env:SystemRoot\System32\taskkill.exe" /PID $process.Id /T /F | Out-Null
                if (!$process.WaitForExit(10000)) { throw 'Worker did not exit after termination.' }
            }
        } catch { $cleanupFailures += 'process cleanup failed' }
        finally { $process.Dispose() }
    }
    foreach ($account in $accounts) {
        try { Remove-LocalUser -SID $account.SID } catch { $cleanupFailures += 'temporary account cleanup failed' }
    }
    foreach ($password in $passwords) { $password.Dispose() }
    try {
        $resolvedFixture = [IO.Path]::GetFullPath($fixture)
        $expectedParent = [IO.Path]::GetPathRoot($env:SystemRoot)
        if ([IO.Path]::GetDirectoryName($resolvedFixture) -ne $expectedParent -or
            [IO.Path]::GetFileName($resolvedFixture) -notmatch '^pnltrace-permissions-[0-9a-f]{32}$') { throw 'Unsafe cleanup target.' }
        if (Test-Path -LiteralPath $resolvedFixture) {
            # Product stages/snapshots intentionally exclude this administrator
            # from their DACLs. After both workers stop, reclaim only the exact
            # disposable fixture; no existing host directory is changed.
            & "$env:SystemRoot\System32\takeown.exe" /F $resolvedFixture /R /A /D Y | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Fixture ownership cleanup failed.' }
            & "$env:SystemRoot\System32\icacls.exe" $resolvedFixture /grant '*S-1-5-32-544:(OI)(CI)F' /T /Q | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Fixture ACL cleanup failed.' }
            Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
        }
    } catch { $cleanupFailures += ('isolated fixture cleanup failed: ' + $_.Exception.Message) }
}
if ($cleanupFailures.Count) {
    if ($failure) { Write-Host $failure }
    throw ($cleanupFailures -join '; ')
}
if ($failure) { throw $failure }
Write-Host 'PASS: disposable accounts and fixture removed.'
