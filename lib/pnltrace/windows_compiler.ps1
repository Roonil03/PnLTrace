# Bootstrap uses only managed framework APIs, before Add-Type can invoke CodeDom.
# The existing ancestry must prevent replacement as well as ACL/owner changes.
$ProgressPreference = 'SilentlyContinue'
function Initialize-PnltraceCompiler {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $installer = ([Security.Principal.NTAccount]::new('NT SERVICE', 'TrustedInstaller')).Translate([Security.Principal.SecurityIdentifier])
    $trusted = @($user.Value, $installer.Value, 'S-1-5-18', 'S-1-5-32-544')
    if (!$env:LOCALAPPDATA) { throw 'missing private compiler root' }
    $parent = [IO.Path]::GetFullPath($env:LOCALAPPDATA)
    $root = [IO.Path]::GetPathRoot($parent)
    if ($root.Length -ne 3 -or $root[1] -ne ':' -or ([IO.DriveInfo]::new($root)).DriveType -ne 'Fixed') {
        throw 'compiler root must be on a local fixed volume'
    }
    $paths = @($root)
    $current = $root
    foreach ($component in $parent.Substring($root.Length).Split([char]'\', [StringSplitOptions]::RemoveEmptyEntries)) {
        $current = [IO.Path]::Combine($current, $component)
        $paths += $current
    }
    foreach ($path in $paths) {
        $attributes = [IO.File]::GetAttributes($path)
        if (($attributes -band 0x410) -ne 0x10) { throw 'compiler ancestry is not an ordinary directory' }
        $security = [IO.Directory]::GetAccessControl($path)
        if ($security.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) {
            throw 'untrusted compiler ancestry owner'
        }
        $raw = [Security.AccessControl.RawSecurityDescriptor]::new($security.GetSecurityDescriptorBinaryForm(), 0)
        if ($null -eq $raw.DiscretionaryAcl) { throw 'missing compiler ancestry DACL' }
        # DELETE, DELETE_CHILD, WRITE_DAC and WRITE_OWNER can replace an existing
        # component. The final parent must also exclude untrusted entry creation.
        $dangerous = 0x000D0040
        if ($path -eq $parent) { $dangerous = $dangerous -bor 0x6 }
        foreach ($rule in $security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -ne 'Allow' -or ($rule.PropagationFlags -band 2) -ne 0 -or
                $rule.IdentityReference.Value -in $trusted -or $rule.IdentityReference.Value -eq 'S-1-3-4') { continue }
            if (([long]$rule.FileSystemRights -band ($dangerous -bor 0x50000000)) -ne 0) {
                throw ('compiler ancestry permits untrusted mutation: ' + $path)
            }
        }
    }
    $directory = [IO.Path]::Combine($parent, 'pnltrace-compiler-' + [Guid]::NewGuid().ToString('N'))
    if ([IO.Directory]::Exists($directory) -or [IO.File]::Exists($directory)) { throw 'compiler stage already exists' }
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner($user)
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    ([IO.DirectoryInfo]::new($directory)).Create($security)
    $compiler = [PSCustomObject]@{ Path = $directory; Temp = $env:TEMP; Tmp = $env:TMP; Parameters = $null }
    try {
        $env:TEMP = $directory
        $env:TMP = $directory
        $parameters = [CodeDom.Compiler.CompilerParameters]::new()
        $parameters.GenerateInMemory = $true
        [void]$parameters.ReferencedAssemblies.Add([ComponentModel.Win32Exception].Assembly.Location)
        [void]$parameters.ReferencedAssemblies.Add([Linq.Enumerable].Assembly.Location)
        $parameters.TempFiles = [CodeDom.Compiler.TempFileCollection]::new($directory, $false)
        $compiler.Parameters = $parameters
        return $compiler
    } catch {
        Close-PnltraceCompiler $compiler
        throw
    }
}

function Close-PnltraceCompiler($compiler) {
    if ($null -eq $compiler) { return }
    $env:TEMP = $compiler.Temp
    $env:TMP = $compiler.Tmp
    if ($null -ne $compiler.Parameters) { $compiler.Parameters.TempFiles.Delete() }
    # Only our new, private scratch directory under verified non-replaceable ancestry.
    [IO.Directory]::Delete($compiler.Path, $true)
}
