using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    private const string ImageWindowTitle = "Paste isolated image recipient";
    private const int ArmFocusDelay = 0x8011, ReadImage = 0x8012;
    [DllImport("user32")] private static extern nint SetFocus(nint window);

    // Temporarily remove keyboard focus from a real window on the private station.
    private static int RunImageRecipient()
    {
        var editor = new Window { Title = ImageWindowTitle, Width = 360, Height = 220 };
        int result = 1;
        nint Receive(nint hwnd, int message, nint w, nint l, ref bool handled)
        {
            if (message == ArmFocusDelay)
            {
                handled = true;
                SetFocus(0);
                var restore = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(Math.Clamp((int)w, 1, 1000)) };
                restore.Tick += (_, _) => { restore.Stop(); SetFocus(hwnd); };
                restore.Start();
            }
            if (message == ReadImage)
            {
                handled = true;
                editor.Dispatcher.BeginInvoke(() =>
                {
                    if (Clipboard.GetImage() is { PixelWidth: 3840, PixelHeight: 2160 } &&
                        Clipboard.ContainsData("PNG") && Clipboard.ContainsData("com.paste.app.self-origin")) result = 0;
                    editor.Close();
                });
            }
            return 0;
        }
        editor.SourceInitialized += (_, _) => HwndSource.FromHwnd(Native.Handle(editor))!.AddHook(Receive);
        editor.Closed += (_, _) => Dispatcher.CurrentDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
        editor.Show();
        editor.Activate();
        Dispatcher.Run();
        return result;
    }

    private static async Task ImageRecipientChecks()
    {
        using var child = PrivateDesktop.Start(Environment.ProcessPath!, "--image-recipient", PrivateDesktop.Desktop);
        nint window = 0;
        Until(() =>
        {
            EnumThreadWindows(child.ThreadId, (handle, _) =>
            {
                var title = new StringBuilder(64);
                GetWindowTextW(handle, title, title.Capacity);
                if (title.ToString() == ImageWindowTitle) window = handle;
                return window == 0;
            }, 0);
            return window != 0;
        }, "image recipient starts");
        Until(() => Native.Focus(child.ThreadId) == window, "editor starts focused");
        var tid = Native.GetWindowThreadProcessId(window, out var pid);
        var target = new PasteTarget(window, pid, window);
        var written = Native.GetClipboardSequenceNumber();
        SendMessageW(window, ArmFocusDelay, 280, 0);
        var timer = Stopwatch.StartNew();
        Check(Native.Focus(child.ThreadId) == 0, "recipient has temporarily lost focus");
        // The station cannot own the system foreground. Supply the expected
        // foreground HWND and sample its actual cross-process keyboard focus.
        PasteFocus ReadFocus() => target.Compare(target with { Focus = Native.Focus(tid) });
        var restored = await Delivery.WaitForFocusAsync(ReadFocus, () => Native.GetClipboardSequenceNumber() == written);
        Check(restored == PasteFocus.Ready && Native.Focus(tid) == window, "delayed editor focus restored");
        Console.WriteLine($"FOCUS restored to original editor in {timer.ElapsedMilliseconds} ms");
        var immediate = Delivery.WaitForFocusAsync(ReadFocus, () => true);
        Check(immediate.IsCompletedSuccessfully && immediate.Result == PasteFocus.Ready, "no delay when already focused");
        Check(target.Compare(target with { Window = window + 1 }) == PasteFocus.Changed &&
            target.Compare(target with { Pid = pid + 1 }) == PasteFocus.Changed &&
            target.Compare(target with { Focus = window + 1 }) == PasteFocus.Changed, "reject a different window, process or control");
        int probes = 0;
        var cancelled = await Delivery.WaitForFocusAsync(() => { probes++; return PasteFocus.Restoring; }, () => probes == 0);
        Check(cancelled == PasteFocus.Changed && probes == 1, "cancel stale request during focus restoration");
        var timeout = await Delivery.WaitForFocusAsync(() => PasteFocus.Switching, () => true);
        Check(timeout == PasteFocus.Switching, "no input without a foreground target");
        Check(PostMessageW(window, ReadImage, 0, 0), "notify private image recipient");
        Until(() => child.HasExited, "separate image recipient exit", 10000);
        Check(child.ExitCode == 0, "separate editor reads original image dimensions, PNG and self marker");
    }
}
