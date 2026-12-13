using System.Runtime.InteropServices;
using System.Text;

namespace Paste;

// Only inspect the window receiving the press. No foreground titles or
// clipboard contents are needed to distinguish a snip from an outside click.
internal static class WindowSurface
{
    [DllImport("user32")] private static extern nint WindowFromPoint(System.Drawing.Point point);
    [DllImport("user32")] private static extern nint GetAncestor(nint hwnd, uint flags);
    [DllImport("user32", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(nint hwnd, [Out] StringBuilder name, int length);
    [DllImport("user32")] private static extern bool GetWindowRect(nint hwnd, out Rect rect);

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    internal static nint UnderPointer() => GetAncestor(WindowFromPoint(Forms.Cursor.Position), 2); // GA_ROOT

    private static bool Visible(nint window) => (Native.GetWindowLongPtrW(window, -16) & 0x10000000) != 0; // WS_VISIBLE

    internal static bool IsContent(nint window, nint foreground)
    {
        if (window == 0 || !Visible(window) || Source.ProcessId(window) == Environment.ProcessId)
            return false;
        var name = new StringBuilder(96);
        GetClassNameW(window, name, name.Capacity);
        // The notification icon handles its own click on mouse-up.
        var className = name.ToString();
        if (className is "Shell_TrayWnd" or "Shell_SecondaryTrayWnd" or "NotifyIconOverflowWindow" or
            "TopLevelWindowForOverflowXamlIsland" or "#32768") return false;
        // Transparent screen selectors may let WindowFromPoint see the
        // underlying application even while the selector owns the gesture.
        if (foreground != 0 && foreground != window && IsOverlay(foreground)) return false;
        return className is "Progman" or "WorkerW" || !IsOverlay(window);
    }

    private static bool IsOverlay(nint window)
    {
        if (window == 0 || !Visible(window) || Source.ProcessId(window) == Environment.ProcessId)
            return false;
        const long topmost = 0x8, tool = 0x80, layered = 0x80000, noActivate = 0x08000000;
        var extended = Native.GetWindowLongPtrW(window, -20).ToInt64();
        if ((extended & noActivate) != 0) return true;
        const long caption = 0x00C00000;
        var style = Native.GetWindowLongPtrW(window, -16).ToInt64();
        // A full-monitor selector can retain WS_CAPTION even with custom chrome.
        if ((extended & (topmost | tool | layered)) != 0)
        {
            var screen = Forms.Screen.FromHandle(window).Bounds;
            if (GetWindowRect(window, out var r) && r.Left <= screen.Left && r.Top <= screen.Top &&
                r.Right >= screen.Right && r.Bottom >= screen.Bottom) return true;
        }
        if ((style & caption) == caption) return false;
        if ((extended & (tool | layered)) != 0 && (extended & topmost) != 0) return true;
        // Some versions split the capture surface into several small windows.
        return Source.Resolve(Source.ProcessId(window))?.Id is
            "screenclippinghost.exe" or "snippingtool.exe" or "screensketch.exe" or "snipaste.exe" or "pixpin.exe";
    }
}
