$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$status = 1
$compiler = $null
try {
  $compiler = Initialize-PnltraceCompiler
  Add-Type -CompilerParameters $compiler.Parameters -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class PnltraceKernelBridge {
  [StructLayout(LayoutKind.Sequential)] struct Security {
    public int Length; public IntPtr Descriptor; public int Inherit;
  }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Startup {
    public int Size; public string Reserved, Desktop, Title;
    public uint X, Y, XSize, YSize, XCount, YCount, Fill, Flags;
    public ushort Show, ReservedSize; public IntPtr ReservedData, Input, Output, Error;
  }
  [StructLayout(LayoutKind.Sequential)] struct ProcessInfo {
    public IntPtr Process, Thread; public uint ProcessId, ThreadId;
  }
  [StructLayout(LayoutKind.Sequential)] struct Limits {
    public long ProcessTime, JobTime; public uint Flags;
    public UIntPtr MinWorkingSet, MaxWorkingSet; public uint ActiveLimit;
    public UIntPtr Affinity; public uint Priority, Scheduling;
  }
  [StructLayout(LayoutKind.Sequential)] struct Counters {
    public ulong ReadCount, WriteCount, OtherCount, ReadBytes, WriteBytes, OtherBytes;
  }
  [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits {
    public Limits Basic; public Counters Io;
    public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
  }
  [StructLayout(LayoutKind.Sequential)] struct Accounting {
    public long UserTime, KernelTime, PeriodUserTime, PeriodKernelTime;
    public uint PageFaults, TotalProcesses, ActiveProcesses, TerminatedProcesses;
  }
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern IntPtr CreateJobObject(IntPtr attributes, string name);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits info, uint size);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool QueryInformationJobObject(IntPtr job, int kind, out Accounting info, uint size, IntPtr returned);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool TerminateJobObject(IntPtr job, uint code);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CreateProcess(string application, StringBuilder command, IntPtr processAttributes,
    IntPtr threadAttributes, bool inherit, uint flags, IntPtr environment, string directory,
    ref Startup startup, out ProcessInfo process);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern IntPtr CreateFile(string path, uint access, uint share, ref Security attributes,
    uint creation, uint flags, IntPtr template);
  [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint code);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int kind);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool DuplicateHandle(IntPtr sourceProcess,
    IntPtr source, IntPtr targetProcess, out IntPtr target, uint access, bool inherit, uint options);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool CreatePipe(out IntPtr read, out IntPtr write, ref Security attributes, uint size);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool PeekNamedPipe(IntPtr pipe, IntPtr buffer, uint size, IntPtr read, out uint available, IntPtr remaining);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool ReadFile(IntPtr handle, byte[] buffer, uint size, out uint read, IntPtr overlapped);
  static volatile bool cancelled;
  static readonly AutoResetEvent acknowledged = new AutoResetEvent(false);
  static void Check(bool success) { if (!success) throw new Win32Exception(Marshal.GetLastWin32Error()); }
  static IntPtr FileHandle(string path, uint access, uint share, uint creation) {
    Security attributes = new Security();
    attributes.Length = Marshal.SizeOf(typeof(Security)); attributes.Inherit = 1;
    IntPtr handle = CreateFile(path, access, share, ref attributes, creation, 0x80, IntPtr.Zero);
    Check(handle != new IntPtr(-1)); return handle;
  }
  static uint Active(IntPtr job) {
    Accounting info;
    Check(QueryInformationJobObject(job, 1, out info, (uint)Marshal.SizeOf(typeof(Accounting)), IntPtr.Zero));
    return info.ActiveProcesses;
  }
  static string Quote(string value) {
    StringBuilder result = new StringBuilder("\""); int slashes = 0;
    foreach (char character in value) {
      if (character == '\\') { slashes++; continue; }
      result.Append('\\', character == '"' ? slashes * 2 + 1 : slashes);
      result.Append(character); slashes = 0;
    }
    return result.Append('\\', slashes * 2).Append('"').ToString();
  }
  static bool Send(string frame) {
    if (cancelled) return false;
    Console.WriteLine(frame); Console.Out.Flush();
    // Acknowledge each frame so OTP cannot drop pending pipe reads at exit.
    return acknowledged.WaitOne(15000) && !cancelled;
  }
  static bool ReadOutput(IntPtr pipe, byte[] buffer, MemoryStream output, int maximum, out bool overflow) {
    overflow = false; uint available;
    if (!PeekNamedPipe(pipe, IntPtr.Zero, 0, IntPtr.Zero, out available, IntPtr.Zero)) {
      if (Marshal.GetLastWin32Error() == 109) return false;
      Check(false);
    }
    if (available == 0) return false;
    uint count; Check(ReadFile(pipe, buffer, (uint)Math.Min(buffer.Length, available), out count, IntPtr.Zero));
    if (output.Length + count > maximum) { overflow = true; return true; }
    output.Write(buffer, 0, (int)count); return count != 0;
  }
  static void Stop(IntPtr job) {
    Check(TerminateJobObject(job, 124));
    Stopwatch shutdown = Stopwatch.StartNew();
    while (Active(job) != 0 && shutdown.ElapsedMilliseconds < 1000) Thread.Sleep(10);
  }
  public static int Run(string kernel, string input, int timeout, int maximum) {
    if (timeout < 1 || maximum < 1) throw new ArgumentOutOfRangeException();
    Console.WriteLine("pnltrace-ready"); Console.Out.Flush();
    if (Console.ReadLine() != "start") return 1;
    Thread cancellation = new Thread(delegate() {
      string command;
      while ((command = Console.ReadLine()) == "ack") acknowledged.Set();
      cancelled = true; acknowledged.Set();
    });
    cancellation.IsBackground = true; cancellation.Start();
    IntPtr job = IntPtr.Zero, stdout = IntPtr.Zero, read = IntPtr.Zero;
    IntPtr stdin = IntPtr.Zero, stderr = IntPtr.Zero;
    ProcessInfo process = new ProcessInfo(); bool assigned = false;
    MemoryStream output = new MemoryStream();
    try {
      job = CreateJobObject(IntPtr.Zero, null); Check(job != IntPtr.Zero);
      ExtendedLimits limits = new ExtendedLimits(); limits.Basic.Flags = 0x2000;
      Check(SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits))));
      Security attributes = new Security();
      attributes.Length = Marshal.SizeOf(typeof(Security)); attributes.Inherit = 1;
      Check(CreatePipe(out read, out stdout, ref attributes, 8192));
      Check(SetHandleInformation(read, 1, 0));
      stdin = FileHandle("NUL", 0x80000000, 3, 3);
      if (!DuplicateHandle(GetCurrentProcess(), GetStdHandle(-12), GetCurrentProcess(), out stderr, 0, true, 2)) stderr = IntPtr.Zero;
      Startup startup = new Startup(); startup.Size = Marshal.SizeOf(typeof(Startup));
      startup.Flags = 0x100; startup.Input = stdin; startup.Output = stdout;
      startup.Error = stderr == IntPtr.Zero ? stdin : stderr;
      Stopwatch timer = Stopwatch.StartNew();
      if (cancelled) return 1;
      Check(CreateProcess(kernel, new StringBuilder(Quote(kernel) + " " + Quote(input)), IntPtr.Zero,
        IntPtr.Zero, true, 0x08000004, IntPtr.Zero, null, ref startup, out process));
      // Assign the suspended process before it can create descendants.
      Check(AssignProcessToJobObject(job, process.Process)); assigned = true;
      CloseHandle(stdout); stdout = IntPtr.Zero;
      Check(ResumeThread(process.Thread) != UInt32.MaxValue);
      byte[] buffer = new byte[8192];
      while (true) {
        if (cancelled || timer.ElapsedMilliseconds >= timeout) {
          Stop(job); if (!cancelled) Send("timeout"); return 0;
        }
        // Check completion before draining: with no active writers, a final
        // empty read cannot miss a trailing block that arrived during exit.
        bool complete = Active(job) == 0, overflow;
        bool received = ReadOutput(read, buffer, output, maximum, out overflow);
        if (overflow) { Stop(job); Send("limit"); return 0; }
        if (complete && !received) break;
        if (!received) Thread.Sleep(1);
      }
      uint status; Check(GetExitCodeProcess(process.Process, out status));
      if (status == 0) {
        output.Position = 0; int count;
        while ((count = output.Read(buffer, 0, buffer.Length)) != 0)
          if (!Send("data:" + Convert.ToBase64String(buffer, 0, count))) return 1;
      }
      return Send("exit:" + unchecked((int)status)) ? 0 : 1;
    } finally {
      if (process.Process != IntPtr.Zero && !assigned) TerminateProcess(process.Process, 1);
      if (job != IntPtr.Zero) CloseHandle(job);
      if (process.Thread != IntPtr.Zero) CloseHandle(process.Thread);
      if (process.Process != IntPtr.Zero) CloseHandle(process.Process);
      if (stdout != IntPtr.Zero) CloseHandle(stdout);
      if (read != IntPtr.Zero) CloseHandle(read);
      if (stdin != IntPtr.Zero) CloseHandle(stdin);
      if (stderr != IntPtr.Zero) CloseHandle(stderr);
      output.Dispose();
    }
  }
}
'@
  $kernel = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_KERNEL_PATH_BASE64))
  $inputPath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_KERNEL_INPUT_BASE64))
  $status = [PnltraceKernelBridge]::Run($kernel, $inputPath, [int]$env:PNLTRACE_KERNEL_TIMEOUT,
    [int]$env:PNLTRACE_KERNEL_MAX_OUTPUT_BYTES)
} catch {
  [Console]::Error.WriteLine('pnltrace kernel transport: ' + $_.Exception.Message)
} finally {
  Close-PnltraceCompiler $compiler
}
exit $status
