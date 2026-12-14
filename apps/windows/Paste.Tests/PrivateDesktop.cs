using System.ComponentModel;
using System.IO;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Text;

namespace Paste.Tests;

// A desktop alone shares WinSta0's clipboard. Start a child on a non-interactive
// station, then verify both objects before any code can touch the clipboard.
internal static class PrivateDesktop
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Startup
    {
        internal int Size;
        internal string? Reserved, Desktop, Title;
        internal int X, Y, Width, Height, Cols, Rows, Fill, Flags;
        internal short Show, Extra;
        internal nint Bytes, Input, Output, Error;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInfo { internal nint Process, Thread; internal uint Pid, Tid; }
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CreateProcessW(string path, StringBuilder arguments, nint process, nint thread,
        bool inherit, uint flags, nint environment, string? cwd, ref Startup startup, out ProcessInfo info);
    [DllImport("kernel32", SetLastError = true)] private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint ms);
    [DllImport("kernel32", SetLastError = true)] private static extern bool GetExitCodeProcess(SafeProcessHandle handle, out int code);
    [DllImport("kernel32", SetLastError = true)] private static extern bool TerminateProcess(SafeProcessHandle handle, uint code);
    [DllImport("kernel32")] private static extern bool CloseHandle(nint handle);
    [DllImport("kernel32")] private static extern uint GetCurrentThreadId();
    [DllImport("user32")] private static extern nint GetThreadDesktop(uint tid);
    [DllImport("user32")] private static extern nint GetProcessWindowStation();
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern nint CreateWindowStationW(string? name, uint flags, uint access, nint security);
    [DllImport("user32", SetLastError = true)] private static extern bool SetProcessWindowStation(nint station);
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern nint CreateDesktopW(string name, nint device, nint mode, uint flags, uint access, nint security);
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool GetUserObjectInformationW(nint handle, int index, StringBuilder data, int size, out int needed);
    [DllImport("user32")] private static extern int CountClipboardFormats();
    [DllImport("user32")] private static extern bool OpenClipboard(nint owner);
    [DllImport("user32")] private static extern bool EmptyClipboard();
    [DllImport("user32")] private static extern bool CloseClipboard();

    private static string Name(nint handle)
    {
        var name = new StringBuilder(512);
        if (!GetUserObjectInformationW(handle, 2, name, name.Capacity * 2, out _))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return name.ToString();
    }

    public static void Verify(string expected, bool empty = true)
    {
        var station = Name(GetProcessWindowStation());
        var desktop = Name(GetThreadDesktop(GetCurrentThreadId()));
        if (station.Equals("WinSta0", StringComparison.OrdinalIgnoreCase) || station.Length == 0 ||
            desktop != expected || !desktop.StartsWith("PasteTests-"))
            throw new InvalidOperationException("Clipboard isolation failed.");
        if (empty && CountClipboardFormats() != 0) throw new InvalidOperationException("Nonempty isolated clipboard");
    }

    public static void Clear()
    {
        if (!OpenClipboard(0)) throw new Exception("Unable to clear isolated clipboard");
        try { EmptyClipboard(); }
        finally { CloseClipboard(); }
    }

    public static string Desktop => Name(GetThreadDesktop(GetCurrentThreadId()));

    internal sealed class Child(nint process, uint threadId) : IDisposable
    {
        private readonly SafeProcessHandle handle = new(process, ownsHandle: true);
        internal uint ThreadId { get; } = threadId;
        public bool HasExited => WaitForSingleObject(handle, 0) switch
        {
            0 => true,
            258 => false,
            _ => throw new Win32Exception(Marshal.GetLastWin32Error())
        };
        public int ExitCode => GetExitCodeProcess(handle, out var code) ? code : throw new Win32Exception(Marshal.GetLastWin32Error());
        public void Kill()
        {
            if (!TerminateProcess(handle, 1) && !HasExited) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        public void WaitForExit(uint timeout = 15000)
        {
            if (WaitForSingleObject(handle, timeout) != 0) throw new TimeoutException("Test child did not exit");
        }
        public void Dispose()
        {
            if (!HasExited) Kill();
            handle.Dispose();
        }
    }

    public static Child Start(string exe, params string[] args)
    {
        Verify(Desktop, empty: false);
        return StartOn(Name(GetProcessWindowStation()) + "\\" + Desktop, exe, args);
    }

    internal static bool HostedRunner =>
        Environment.GetEnvironmentVariable("GITHUB_ACTIONS") == "true" &&
        Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") == "github-hosted";

    // Only the paused, pre-seeded browser fixture can launch on the disposable VM's desktop.
    internal static Child StartHostedPreview(string exe, string data)
    {
        if (!HostedRunner) throw new InvalidOperationException("Hosted runner required for browser fixture");
        using (var engine = new Engine(data))
            if (!engine.State().Paused) throw new InvalidOperationException("Browser fixture must not capture clipboard changes");
        return StartOn(null, exe, "--show", "--data-dir", data);
    }

    private static Child StartOn(string? desktop, string exe, params string[] args)
    {
        var startup = new Startup { Size = Marshal.SizeOf<Startup>(), Desktop = desktop };
        var command = new StringBuilder($"\"{exe}\"");
        foreach (var arg in args) command.Append($" \"{arg.Replace("\"", "")}\"");
        if (!CreateProcessW(exe, command, 0, 0, false, 0x08000000, 0, null, ref startup, out var child))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        CloseHandle(child.Thread);
        return new Child(child.Process, child.Tid);
    }

    public static int Launch(string[] args)
    {
        using var exclusive = new Mutex(false, @"Local\Paste.Tests.Desktop");
        try
        {
            if (!exclusive.WaitOne(0)) throw new InvalidOperationException("Another Paste test session is running.");
        }
        catch (AbandonedMutexException) { }
        const uint all = 0x10000000;
        var instance = $"PasteTests-{Guid.NewGuid():N}";
        var station = CreateWindowStationW(instance, 1, all, 0);
        if (station == 0) station = CreateWindowStationW(null, 0, all, 0);
        if (station == 0 || Name(station).Equals("WinSta0", StringComparison.OrdinalIgnoreCase) ||
            !SetProcessWindowStation(station)) throw new Win32Exception(Marshal.GetLastWin32Error());
        var desktop = CreateDesktopW(instance, 0, 0, 0, all, 0);
        if (desktop == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
        var startup = new Startup { Size = Marshal.SizeOf<Startup>(), Desktop = Name(station) + "\\" + instance };
        var log = Path.GetTempFileName();
        var exe = Environment.ProcessPath!;
        var command = new StringBuilder($"\"{exe}\" --isolated {instance} \"{log}\"");
        foreach (var arg in args) command.Append($" \"{arg.Replace("\"", "")}\"");
        if (!CreateProcessW(exe, command, 0, 0, false, 0x08000000, 0, null, ref startup, out var child))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        CloseHandle(child.Thread);
        using var test = new Child(child.Process, child.Tid);
        try { test.WaitForExit(180000); }
        finally
        {
            Console.Write(File.ReadAllText(log));
            File.Delete(log);
        }
        // The OS releases the station and desktop with this short-lived launcher.
        if (test.ExitCode != 0) Console.Error.WriteLine($"Test process exit code 0x{test.ExitCode:X8}");
        exclusive.ReleaseMutex();
        return test.ExitCode;
    }
}
