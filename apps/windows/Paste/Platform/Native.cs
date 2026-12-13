using System.Runtime.InteropServices;
using System.Windows.Interop;

namespace Paste;

internal static class Native
{
    [DllImport("user32")] internal static extern bool AddClipboardFormatListener(nint hwnd);
    [DllImport("user32")] internal static extern bool RemoveClipboardFormatListener(nint hwnd);
    [DllImport("user32")] internal static extern uint GetClipboardSequenceNumber();
    [DllImport("user32")] internal static extern nint GetClipboardOwner();
    [DllImport("user32")] internal static extern bool RegisterHotKey(nint hwnd, int id, uint modifiers, uint key);
    [DllImport("user32")] internal static extern bool UnregisterHotKey(nint hwnd, int id);
    [DllImport("user32")] internal static extern nint GetForegroundWindow();
    [DllImport("user32")] internal static extern bool SetForegroundWindow(nint hwnd);
    [DllImport("user32")] internal static extern uint GetWindowThreadProcessId(nint hwnd, out uint processId);
    [DllImport("user32")] internal static extern bool IsWindow(nint hwnd);
    [DllImport("user32")] internal static extern bool IsWindowVisible(nint hwnd);
    [DllImport("user32")] internal static extern bool SetWindowDisplayAffinity(nint hwnd, uint affinity);
    [DllImport("user32")] internal static extern nint GetWindowLongPtrW(nint hwnd, int index);
    [DllImport("user32")] internal static extern nint SetWindowLongPtrW(nint hwnd, int index, nint style);
    [DllImport("user32")] private static extern bool GetGUIThreadInfo(uint thread, ref GuiThreadInfo info);
    [DllImport("user32")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32")] internal static extern bool SetWindowPos(nint hwnd, nint after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32")] private static extern nint BeginDeferWindowPos(int count);
    [DllImport("user32")] private static extern nint DeferWindowPos(nint batch, nint hwnd, nint after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32")] private static extern bool EndDeferWindowPos(nint batch);
    [DllImport("gdi32")] private static extern nint CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);
    [DllImport("gdi32")] private static extern nint CreateRectRgn(int left, int top, int right, int bottom);
    [DllImport("user32")] private static extern int SetWindowRgn(nint window, nint region, bool redraw);
    [DllImport("gdi32")] private static extern bool DeleteObject(nint handle);
    [DllImport("user32")] internal static extern uint GetDpiForWindow(nint hwnd);
    [DllImport("user32")] internal static extern nint MonitorFromPoint(System.Drawing.Point point, uint flags);
    [DllImport("shcore")] private static extern int GetDpiForMonitor(nint monitor, int type, out uint x, out uint y);

    [StructLayout(LayoutKind.Sequential)]
    private struct GuiThreadInfo
    {
        public int Size, Flags;
        public nint Active, Focus, Capture, Menu, Move, Caret;
        public int Left, Top, Right, Bottom;
    }

    internal static nint Focus(uint thread, nint window = 0)
    {
        if (thread == 0) return 0;
        var info = new GuiThreadInfo { Size = Marshal.SizeOf<GuiThreadInfo>() };
        if (GetGUIThreadInfo(thread, ref info) && info.Focus != 0) return info.Focus;
        // A foreground window may be changing activation. Only use the
        // foreground input queue if it still identifies this exact window.
        return window != 0 && GetGUIThreadInfo(0, ref info) && info.Active == window &&
            GetForegroundWindow() == window ? info.Focus : 0;
    }

    public static bool Down(int vk) => GetAsyncKeyState(vk) < 0;

    internal static double Scale(System.Drawing.Point point)
    {
        var monitor = MonitorFromPoint(point, 2);
        return GetDpiForMonitor(monitor, 0, out var dpi, out _) == 0 ? dpi / 96d : 1;
    }

    public static nint Handle(Window window) => new WindowInteropHelper(window).EnsureHandle();

    public static bool SetEmptyRegion(Window window, bool empty)
    {
        var hwnd = Handle(window);
        if (!empty) return SetWindowRgn(hwnd, 0, true) != 0;
        var region = CreateRectRgn(0, 0, 0, 0);
        if (region == 0) return false;
        if (SetWindowRgn(hwnd, region, false) != 0) return true;
        DeleteObject(region);
        return false;
    }

    public static void RoundWindow(Window window, double radius)
    {
        if (PresentationSource.FromVisual(window) is not HwndSource source || source.IsDisposed) return;
        var dpi = VisualTreeHelper.GetDpi(window).DpiScaleX;
        var w = (int)Math.Round(window.ActualWidth * dpi);
        var h = (int)Math.Round(window.ActualHeight * dpi);
        var d = (int)Math.Round(radius * 2 * dpi);
        if (w < 1 || h < 1) return;
        // The system takes ownership of the region only on success.
        var region = CreateRoundRectRgn(0, 0, w + 1, h + 1, d, d);
        if (region != 0 && SetWindowRgn(source.Handle, region, true) == 0) DeleteObject(region);
    }

    public static void ConfigureOverlay(Window window, bool noActivate)
    {
        const int exStyle = -20, toolWindow = 0x80, noActivation = 0x08000000;
        var hwnd = Handle(window);
        SetWindowLongPtrW(hwnd, exStyle, GetWindowLongPtrW(hwnd, exStyle) | toolWindow | (noActivate ? noActivation : 0));
        if (noActivate)
        {
            HwndSource.FromHwnd(hwnd)?.AddHook(RejectActivation);
        }
    }

    private static nint RejectActivation(nint window, int msg, nint w, nint l, ref bool handled)
    {
        if (msg != 0x21) return 0; // WM_MOUSEACTIVATE
        handled = true;
        return 3; // MA_NOACTIVATE, still deliver the mouse event
    }

    // The WPF bubble and its native web content are separate top-level
    // windows. Submit both positions together to avoid a frame of drift.
    public static void MovePreview(Window popup, int x, int y, Window? page, int dx)
    {
        const uint moveOnly = 0x0001 | 0x0004 | 0x0010 | 0x0200; // NOSIZE, NOZORDER, NOACTIVATE, NOOWNERZORDER
        var frame = Handle(popup);
        if (page is { IsVisible: true })
        {
            var web = Handle(page);
            var point = page.PointToScreen(new());
            var webX = (int)Math.Round(point.X) + dx;
            var webY = (int)Math.Round(point.Y);
            var batch = BeginDeferWindowPos(2);
            if (batch != 0) batch = DeferWindowPos(batch, frame, 0, x, y, 0, 0, moveOnly);
            if (batch != 0) batch = DeferWindowPos(batch, web, 0, webX, webY, 0, 0, moveOnly);
            if (batch != 0 && EndDeferWindowPos(batch)) return;
            SetWindowPos(web, 0, webX, webY, 0, 0, moveOnly);
        }
        SetWindowPos(frame, 0, x, y, 0, 0, moveOnly);
    }

    public static System.Drawing.Rectangle Position(Window window, System.Drawing.Rectangle workArea, double scale,
                                double width, double height, double? top = null, double? left = null)
    {
        var w = (int)Math.Min(workArea.Width, Math.Round(width * scale));
        var h = (int)Math.Min(workArea.Height, Math.Round(height * scale));
        var x = (int)(left ?? workArea.Left + (workArea.Width - w) / 2);
        var y = (int)(top ?? workArea.Bottom - h - 10 * scale);
        var hwnd = Handle(window);
        window.Width = w / scale;
        window.Height = h / scale;
        var frame = new System.Drawing.Rectangle(Math.Clamp(x, workArea.Left, workArea.Right - w),
            Math.Clamp(y, workArea.Top, workArea.Bottom - h), w, h);
        SetWindowPos(hwnd, -1, frame.X, frame.Y, w, h, 0x0010);
        return frame;
    }
}

internal enum PasteFocus { Ready, Switching, Restoring, Changed, Unavailable }

// A send is only allowed to the exact original window, process and focused control.
// Keep no contents of the focused control.
internal readonly record struct PasteTarget(nint Window, uint Pid, nint Focus)
{
    public static PasteTarget Current()
    {
        var hwnd = Native.GetForegroundWindow();
        var tid = Native.GetWindowThreadProcessId(hwnd, out var pid);
        return hwnd != 0 && pid != 0 && pid != Environment.ProcessId
            ? new(hwnd, pid, Native.Focus(tid, hwnd)) : default;
    }

    public bool IsValid
    {
        get
        {
            if (Window == 0 || !Native.IsWindow(Window) || !Native.IsWindowVisible(Window)) return false;
            Native.GetWindowThreadProcessId(Window, out var pid);
            return pid == Pid;
        }
    }

    public PasteFocus Inspect()
    {
        if (Focus == 0 || !Native.IsWindow(Focus) || !IsValid) return PasteFocus.Unavailable;
        return Compare(Current());
    }

    internal PasteFocus Compare(PasteTarget current)
    {
        if (Focus == 0 || Window == 0) return PasteFocus.Unavailable;
        if (current.Window == 0) return PasteFocus.Switching;
        if (current.Window != Window || current.Pid != Pid) return PasteFocus.Changed;
        if (current.Focus == Focus) return PasteFocus.Ready;
        // During activation the top-level window can briefly hold focus
        // before passing it to its original child control.
        return current.Focus == 0 || current.Focus == Window ? PasteFocus.Restoring : PasteFocus.Changed;
    }

    public bool StillFocused => Inspect() == PasteFocus.Ready;
}
