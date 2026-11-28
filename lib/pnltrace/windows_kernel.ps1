$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$status = 1
try {
  Add-Type -TypeDefinition @'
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
  static volatile bool cancelled;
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
  public static int Run(string kernel, string input, string output, int timeout) {
    // Do not launch after the caller has abandoned a slow bridge startup.
    Console.WriteLine("pnltrace-ready");
    if (Console.ReadLine() != "start") return 1;
    Thread cancellation = new Thread(delegate() { Console.ReadLine(); cancelled = true; });
    cancellation.IsBackground = true; cancellation.Start();
    IntPtr job = IntPtr.Zero, stdout = IntPtr.Zero, stdin = IntPtr.Zero, stderr = IntPtr.Zero;
    ProcessInfo process = new ProcessInfo(); bool assigned = false;
    try {
      job = CreateJobObject(IntPtr.Zero, null); Check(job != IntPtr.Zero);
      ExtendedLimits limits = new ExtendedLimits(); limits.Basic.Flags = 0x2000;
      Check(SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits))));
      // Native file handles preserve every byte and require no pipe-draining task.
      stdout = FileHandle(output, 0x40000000, 7, 1);
      stdin = FileHandle("NUL", 0x80000000, 3, 3);
      if (!DuplicateHandle(GetCurrentProcess(), GetStdHandle(-12), GetCurrentProcess(), out stderr, 0, true, 2))
        stderr = IntPtr.Zero;
      Startup startup = new Startup(); startup.Size = Marshal.SizeOf(typeof(Startup));
      startup.Flags = 0x100; startup.Input = stdin; startup.Output = stdout;
      startup.Error = stderr == IntPtr.Zero ? stdin : stderr;
      Stopwatch timer = Stopwatch.StartNew();
      if (cancelled) return 1;
      Check(CreateProcess(kernel, new StringBuilder(Quote(kernel) + " " + Quote(input)), IntPtr.Zero,
        IntPtr.Zero, true, 0x08000004, IntPtr.Zero, null, ref startup, out process));
      // Suspension closes the race in which a wrapper exits before its children join the job.
      Check(AssignProcessToJobObject(job, process.Process)); assigned = true;
      Check(ResumeThread(process.Thread) != UInt32.MaxValue);
      while (true) {
        if (cancelled || timer.ElapsedMilliseconds >= timeout) {
          if (!cancelled) File.WriteAllText(output + ".timeout", "timeout");
          Check(TerminateJobObject(job, 124));
          Stopwatch shutdown = Stopwatch.StartNew();
          while (Active(job) != 0 && shutdown.ElapsedMilliseconds < 1000) Thread.Sleep(10);
          return 124;
        }
        if (Active(job) == 0) {
          uint status; Check(GetExitCodeProcess(process.Process, out status)); return unchecked((int)status);
        }
        Thread.Sleep((int)Math.Min(10, Math.Max(1, timeout - timer.ElapsedMilliseconds)));
      }
    } finally {
      if (process.Process != IntPtr.Zero && !assigned) TerminateProcess(process.Process, 1);
      // Closing the job also kills descendants when an exception interrupts supervision.
      if (job != IntPtr.Zero) CloseHandle(job);
      if (process.Thread != IntPtr.Zero) CloseHandle(process.Thread);
      if (process.Process != IntPtr.Zero) CloseHandle(process.Process);
      if (stdout != IntPtr.Zero) CloseHandle(stdout);
      if (stdin != IntPtr.Zero) CloseHandle(stdin);
      if (stderr != IntPtr.Zero) CloseHandle(stderr);
    }
  }
}
'@
  $kernel = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_KERNEL_PATH_BASE64))
  $inputPath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_KERNEL_INPUT_BASE64))
  $stdoutPath = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PNLTRACE_KERNEL_STDOUT_BASE64))
  $status = [PnltraceKernelBridge]::Run($kernel, $inputPath, $stdoutPath, [int]$env:PNLTRACE_KERNEL_TIMEOUT)
} catch {
  [Console]::Error.WriteLine('pnltrace kernel transport: ' + $_.Exception.Message)
}
exit $status
