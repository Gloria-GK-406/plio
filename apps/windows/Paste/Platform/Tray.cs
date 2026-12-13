using System.Drawing;
using System.Media;
using System.Windows.Controls.Primitives;
using Microsoft.Win32;

namespace Paste;

internal sealed class Tray : IDisposable
{
    private readonly Forms.NotifyIcon item;
    private ContextMenu? activeMenu;
    private readonly DesktopHost host;
    private readonly Icon icon;
    private readonly Icon pausedIcon;
    private readonly SoundPlayer copy, paste;

    public Tray(DesktopHost host)
    {
        this.host = host;
        var resource = Application.GetResourceStream(new Uri("pack://application:,,,/Paste;component/Assets/Paste.ico"));
        icon = new Icon(resource.Stream, 32, 32);
        pausedIcon = PauseIcon();
        item = new Forms.NotifyIcon { Icon = icon, Visible = true };
        item.MouseClick += (_, e) =>
        {
            if (e.Button == Forms.MouseButtons.Left) host.TogglePanel();
            else if (e.Button == Forms.MouseButtons.Right) OpenMenu(Forms.Cursor.Position);
        };
        var assembly = typeof(Tray).Assembly;
        copy = new(assembly.GetManifestResourceStream("Paste.Assets.Copy.wav")!);
        paste = new(assembly.GetManifestResourceStream("Paste.Assets.Paste.wav")!);
        Update();
    }

    [System.Runtime.InteropServices.DllImport("user32")]
    private static extern bool DestroyIcon(nint icon);
    private static Icon PauseIcon()
    {
        using var bitmap = new Bitmap(32, 32);
        using var graphics = Graphics.FromImage(bitmap);
        graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        graphics.FillEllipse(System.Drawing.Brushes.SlateGray, 1, 1, 30, 30);
        graphics.FillRectangle(System.Drawing.Brushes.White, 10, 8, 4, 16);
        graphics.FillRectangle(System.Drawing.Brushes.White, 18, 8, 4, 16);
        var handle = bitmap.GetHicon();
        try { return (Icon)Icon.FromHandle(handle).Clone(); }
        finally { DestroyIcon(handle); }
    }

    public void Play(bool sent = false)
    {
        if (!host.Settings.SoundEnabled) return;
        try { (sent ? paste : copy).Play(); }
        catch (Exception ex) when (ex is InvalidOperationException or IOException) { }
    }

    public void Update()
    {
        var paused = host.State.Paused;
        item.Icon = paused ? pausedIcon : icon;
        item.Text = paused ? "Paste · 已暂停记录" : $"Paste · {host.HistoryKeys} 打开剪贴板历史";
        if (activeMenu != null) activeMenu.IsOpen = false;
    }

    internal ContextMenu OpenMenu(System.Drawing.Point cursor)
    {
        if (activeMenu != null) activeMenu.IsOpen = false;
        host.Panel?.DismissForMenu();
        var target = PasteTarget.Current();
        Appearance.Apply();

        // A tray-only app may have no visible WPF window. Give the menu a focus
        // owner on the clicked monitor so arrows, Escape and click-away work.
        var area = Forms.Screen.FromPoint(cursor).WorkingArea;
        var owner = new Window
        {
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize,
            Width = 1, Height = 1, AllowsTransparency = true, Opacity = 0,
            ShowInTaskbar = false, Topmost = true
        };
        Native.ConfigureOverlay(owner, false);
        Native.Position(owner, area, Native.Scale(cursor), 1, 1, cursor.Y, cursor.X);
        owner.Show();
        Native.SetForegroundWindow(Native.Handle(owner));

        var menu = new ContextMenu
        {
            PlacementTarget = owner,
            Placement = cursor.Y >= area.Top + area.Height / 2 ? PlacementMode.Top : PlacementMode.Bottom
        };
        void Add(string glyph, MenuItem command)
        {
            command.Icon = Appearance.Glyph(glyph, 16, null);
            menu.Items.Add(command);
        }
        Add("history", Appearance.ActionItem("打开剪贴板历史", () => host.ShowPanel(target), host.HistoryKeys));
        Add("stack", Appearance.ActionItem(host.Stack.Running ? "暂停 Paste Stack" : host.Stack.Open ? "继续 Paste Stack" : "启动 Paste Stack",
            host.ToggleStack, host.StackKeys));
        menu.Items.Add(new Separator());
        Add(host.State.Paused ? "resume" : "pause", Menus.Recording(host));
        Add("trash", Appearance.ActionItem("清空全部历史…", host.ConfirmClear));
        Add("settings", Appearance.ActionItem("打开设置…", host.ShowSettings));
        menu.Items.Add(new Separator());
        Add("exit", Appearance.ActionItem("退出 Paste", () => Application.Current.Shutdown()));

        activeMenu = menu;
        owner.Deactivated += (_, _) => menu.IsOpen = false;
        menu.Closed += (_, _) =>
        {
            if (activeMenu == menu) activeMenu = null;
            if (owner.IsVisible) owner.Close();
        };
        Menus.Open(menu, host.Settings.ShowDuringScreenSharing);
        return menu;
    }

    public void Dispose()
    {
        item.Visible = false;
        item.Dispose();
        if (activeMenu != null) activeMenu.IsOpen = false;
        icon.Dispose();
        pausedIcon.Dispose();
        copy.Dispose();
        paste.Dispose();
    }
}

internal static class LoginItem
{
    private const string Path = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string Name = "Paste";
    public static string? Current()
    {
        using var key = Registry.CurrentUser.OpenSubKey(Path);
        return key?.GetValue(Name) as string;
    }

    public static void Set(string? value)
    {
        using var key = Registry.CurrentUser.CreateSubKey(Path);
        if (value == null) key.DeleteValue(Name, false);
        else key.SetValue(Name, value);
    }
}
