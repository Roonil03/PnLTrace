$ErrorActionPreference = 'Stop'
# A lifetime guardian: no financial bytes are written until ACL validation and
# no-delete handles protect every ancestor. No security settings are changed on
# existing directories. A denied/unknown filesystem configuration fails closed.
$compiler = $null
$guardian = $null
try {
$compiler = Initialize-PnltraceCompiler
Add-Type -CompilerParameters $compiler.Parameters -TypeDefinition @"
using System;
using System.IO;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
public sealed class PnltraceStage : IDisposable {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
    [StructLayout(LayoutKind.Sequential)] struct Info {
        public uint Attributes; public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    readonly List<SafeFileHandle> handles = new List<SafeFileHandle>();
    string createdStage;
    readonly SecurityIdentifier user = WindowsIdentity.GetCurrent().User;
    readonly SecurityIdentifier installer = (SecurityIdentifier)new NTAccount("NT SERVICE", "TrustedInstaller").Translate(typeof(SecurityIdentifier));
    bool Trusted(SecurityIdentifier sid) {
        return sid == user || sid == installer || sid.IsWellKnown(WellKnownSidType.LocalSystemSid)
            || sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid);
    }
    bool Check(string path, bool parent) {
        DirectorySecurity security = Directory.GetAccessControl(path);
        if (!Trusted((SecurityIdentifier)security.GetOwner(typeof(SecurityIdentifier))))
            throw new IOException("untrusted directory owner: " + path);
        // Null DACLs grant everyone access; checking zero ACEs alone is insufficient.
        RawSecurityDescriptor raw = new RawSecurityDescriptor(security.GetSecurityDescriptorBinaryForm(), 0);
        if (raw.DiscretionaryAcl == null) throw new IOException("missing DACL");
        const FileSystemRights control = FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership;
        const FileSystemRights entries = FileSystemRights.WriteData | FileSystemRights.AppendData
            | FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.Delete;
        foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier))) {
            if (rule.AccessControlType != AccessControlType.Allow
                || (rule.PropagationFlags & PropagationFlags.InheritOnly) != 0
                || Trusted((SecurityIdentifier)rule.IdentityReference)
                // OWNER RIGHTS grants only the already-verified trusted owner.
                || rule.IdentityReference.Value == "S-1-3-4") continue;
            if ((rule.FileSystemRights & (parent ? control | entries : control)) != 0
                || (((uint)rule.FileSystemRights) & 0x50000000) != 0)
                throw new IOException("directory permits untrusted mutation: " + path);
        }
        return security.AreAccessRulesProtected;
    }
    void ValidateChain(List<string> paths) {
        for (int i=paths.Count-1; i>=0; --i)
            if (Check(paths[i], i == paths.Count-1)) break;
    }
    void Pin(string path) {
        // OPEN_REPARSE_POINT inspects the entry itself. Sharing excludes DELETE;
        // even a writable ancestor cannot redirect a pinned descendant pathname.
        SafeFileHandle handle = CreateFile(path, 0x20080, 3, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (handle.IsInvalid) { handle.Dispose(); throw new Win32Exception(Marshal.GetLastWin32Error()); }
        handles.Add(handle);
        Info info;
        if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if ((info.Attributes & 0x410) != 0x10) throw new IOException("directory or reparse point rejected");
    }
    DirectorySecurity PrivateSecurity() {
        DirectorySecurity security = new DirectorySecurity();
        security.SetAccessRuleProtection(true, false);
        security.SetOwner(user);
        security.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None, AccessControlType.Allow));
        return security;
    }
    public void Prepare(string parent, string name, bool privateStage) {
        parent = Path.GetFullPath(parent);
        string root = Path.GetPathRoot(parent);
        if (root.Length != 3 || root[1] != ':' || new DriveInfo(root).DriveType != DriveType.Fixed)
            throw new IOException("only local fixed volumes support protected staging");
        Pin(root);
        // Root can contain shared creation rights; only ACL/ownership changes are
        // dangerous while handles prevent ancestor replacement.
        List<string> paths = new List<string>();
        paths.Add(root);
        string current = root;
        string[] components = parent.Substring(root.Length).Split(new char[] {'\\'}, StringSplitOptions.RemoveEmptyEntries);
        foreach (string component in components) {
            string next = Path.Combine(current, component);
            if (!Directory.Exists(next)) {
                ValidateChain(paths);
                new DirectoryInfo(next).Create(PrivateSecurity());
            }
            Pin(next);
            paths.Add(next);
            current = next;
        }
        ValidateChain(paths);
        string stage = Path.Combine(parent, name);
        if (Directory.Exists(stage) || File.Exists(stage)) throw new IOException("stage already exists");
        // All stages need a protected DACL from birth. Inherit-only file ACEs
        // on an otherwise safe parent must never reach captured financial files.
        new DirectoryInfo(stage).Create(PrivateSecurity());
        createdStage = stage;
        Check(stage, true);
        // The protected parent prevents stage replacement. Do not pin stage itself:
        // publication must be able to rename that directory while ancestors stay pinned.
    }
    public void CleanupEmpty() {
        // Only our newly created, empty directory under the still-pinned parent.
        if (createdStage != null) Directory.Delete(createdStage, false);
    }
    public void Dispose() { for (int i=handles.Count-1; i>=0; --i) handles[i].Dispose(); }
}
"@
$guardian = New-Object PnltraceStage
    $parent = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_STAGE_PARENT))
    $name = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_STAGE_NAME))
    $guardian.Prepare($parent.Replace('/', '\'), $name, $env:PNLTRACE_STAGE_PRIVATE -eq 'true')
    [Console]::Out.WriteLine('pnltrace-stage-ready')
    [Console]::Out.Flush()
    [void][Console]::In.ReadLine()
} catch {
    if ($null -ne $guardian) { try { $guardian.CleanupEmpty() } catch { } }
    [Console]::Error.WriteLine('unsafe staging directory: ' + $_.Exception.Message)
    exit 1
} finally {
    if ($null -ne $guardian) { $guardian.Dispose() }
    Close-PnltraceCompiler $compiler
}
