using Microsoft.Win32;
using System.Runtime.InteropServices;
using System.Windows.Automation;
using System.Windows.Interop;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;

namespace Paste;

internal static class Appearance
{
    // Paint the selection behind the glyphs, so a solid highlight can use
    // a contrasting text color even over a tinted card header.
    static Appearance() =>
        AppContext.SetSwitch("Switch.System.Windows.Controls.Text.UseAdornerForTextboxSelectionRendering", false);

    public static readonly Dictionary<string, string> BoardColors = new()
    {
        ["red"] = "#FF3B3B",
        ["orange"] = "#F48B24",
        ["yellow"] = "#ECB51C",
        ["green"] = "#34C759",
        ["teal"] = "#19B6AC",
        ["blue"] = "#0988FF",
        ["purple"] = "#9363E5",
        ["pink"] = "#F25488",
        ["gray"] = "#88909C"
    };

    // WPF's URI loader picks the first (16 px) icon even on a scaled display.
    private static readonly Lazy<BitmapSource> logo = new(() =>
    {
        using var stream = Application.GetResourceStream(new Uri("pack://application:,,,/Paste;component/Assets/Paste.ico")).Stream;
        var decoder = new IconBitmapDecoder(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        return decoder.Frames.MaxBy(frame => frame.PixelWidth)!;
    });
    public static BitmapSource Logo => logo.Value;

    public static bool Dark { get; private set; }
    private static WindowPreferences preferences = new();
    public static bool Motion => preferences.Animations && SystemParameters.ClientAreaAnimation && !SystemParameters.HighContrast;
    public static bool SupportsAcrylic => OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22621) &&
        !SystemParameters.HighContrast && Registry.GetValue(
            @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
            "EnableTransparency", 1) is not 0;

    private static bool highContrast;
    private static int acrylicLevel = -1;

    public static void Configure(WindowPreferences value)
    {
        preferences = value;
#pragma warning disable WPF0001 // App.xaml uses WPF's built-in Fluent themes.
        Application.Current.ThemeMode = value.Theme switch
        {
            "light" => ThemeMode.Light,
            "dark" => ThemeMode.Dark,
            _ => ThemeMode.System
        };
#pragma warning restore WPF0001
        Apply();
    }

    public static bool Apply()
    {
        var dark = preferences.Theme == "dark" || preferences.Theme == "system" &&
            Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
                "AppsUseLightTheme", 1) is 0;
        var res = Application.Current.Resources;
        if (res.Contains("Ink") && Dark == dark && highContrast == SystemParameters.HighContrast &&
            acrylicLevel == preferences.Acrylic) return false;
        acrylicLevel = preferences.Acrylic;
        Dark = dark;
        highContrast = SystemParameters.HighContrast;
        void Put(string key, string day, string night) => res[key] = Brush(dark ? night : day);
        Put("Ink", "#22252B", "#F3F5F8");
        Put("Muted", "#68707B", "#B3B7C2");
        Put("Base", "#F1F4F8", "#21242A");
        // The system already tints Desktop Acrylic. A second mostly opaque
        // coat would hide both the backdrop and the contrast around the cards.
        var alpha = (byte)Math.Round(255 * (100 - acrylicLevel) / 100d);
        Put("Glass", $"#{alpha:X2}F9F9FB", $"#{alpha:X2}242428");
        Put("StackHead", "#1B000000", "#1BFFFFFF");
        Put("StackRow", "#0B000000", "#0BFFFFFF");
        Put("CardSurface", "#FFFFFF", "#29292B");
        Put("CardInk", "#252527", "#F9F9FA");
        Put("CardMuted", "#717176", "#B9B9BF");
        Put("Ring", "#007AFF", "#339AFF");
        Put("SearchRing", "#80007AFF", "#96339AFF");
        Put("Popover", "#FBFAFAFC", "#FB303136");
        Put("OnAccent", "#FFFFFF", "#FFFFFF");
        Put("Edge", "#8CFFFFFF", "#2EFFFFFF");
        Put("CheckTile", "#0E000000", "#10FFFFFF");
        Put("CheckBase", "#FFFFFF", "#353537");
        Put("Surface", "#FFFFFF", "#303339");
        Put("Line", "#200F1930", "#26FFFFFF");
        Put("Hover", "#150F1930", "#1EFFFFFF");
        Put("SelectedTab", "#190D1929", "#27FFFFFF");
        Put("Primary", "#0879EE", "#55ADFF");
        Put("PaleBlue", "#221A83FF", "#3458AAFF");
        Put("Danger", "#BC2531", "#FF818A");
        Put("Warning", "#895206", "#FFCC79");
        if (highContrast)
        {
            foreach (var name in new[] { "Base", "Surface", "CardSurface", "CheckBase" })
                res[name] = SystemColors.WindowBrush;
            foreach (var name in new[] { "Line", "Ink", "Muted", "CardInk", "CardMuted", "Edge" })
                res[name] = SystemColors.WindowTextBrush;
            res["StackHead"] = res["StackRow"] = SystemColors.WindowBrush;
            res["Danger"] = SystemColors.WindowTextBrush;
            res["Primary"] = res["Ring"] = res["SearchRing"] = SystemColors.HighlightBrush;
            res["Popover"] = SystemColors.WindowBrush;
            res["OnAccent"] = SystemColors.HighlightTextBrush;
        }
        res["MenuHighlight"] = highContrast ? SystemColors.HighlightBrush : res["PaleBlue"];
        res["MenuHighlightText"] = highContrast ? SystemColors.HighlightTextBrush : res["Ink"];
        return true;
    }

    [DllImport("dwmapi")] private static extern int DwmSetWindowAttribute(nint hwnd, int id, ref int value, int size);
    [DllImport("dwmapi")] private static extern int DwmExtendFrameIntoClientArea(nint hwnd, ref Margins margins);
    [StructLayout(LayoutKind.Sequential)] private struct Margins { public int Left, Right, Top, Bottom; }

    public static void Overlay(Window window, bool passive = false)
    {
        Native.ConfigureOverlay(window, passive);
        Apply();
        Backdrop(window);
    }

    public static void Backdrop(Window window)
    {
        var hwnd = Native.Handle(window);
        void Set(int id, int value) => DwmSetWindowAttribute(hwnd, id, ref value, 4);
        Set(20, Dark ? 1 : 0); // DWMWA_USE_IMMERSIVE_DARK_MODE
        Set(33, 2); // rounded corners
        var margins = new Margins { Left = -1 };
        int acrylic = 3;
        var supported = OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22621);
        if (preferences.Acrylic > 0 && SupportsAcrylic &&
            DwmExtendFrameIntoClientArea(hwnd, ref margins) == 0 &&
            DwmSetWindowAttribute(hwnd, 38, ref acrylic, 4) == 0)
        {
            HwndSource.FromHwnd(hwnd)!.CompositionTarget.BackgroundColor = Colors.Transparent;
            window.SetResourceReference(Control.BackgroundProperty, "Glass");
        }
        else
        {
            if (supported) Set(38, 1); // DWMSBT_NONE
            window.SetResourceReference(Control.BackgroundProperty, "Base");
        }
    }

    public static void Protect(Window window, bool share) =>
        Native.SetWindowDisplayAffinity(Native.Handle(window), share ? 0u : 0x11);

    public static SolidColorBrush Brush(string hex)
    {
        var brush = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex));
        brush.Freeze();
        return brush;
    }

    public static Brush Resource(string key) => (Brush)Application.Current.FindResource(key);

    public static Ellipse Dot(string color, double size = 12, bool lit = false)
    {
        var ink = Brush(BoardColors[color]);
        var dot = new Ellipse { Width = size, Height = size, Fill = ink, VerticalAlignment = VerticalAlignment.Center };
        if (lit) dot.Effect = new DropShadowEffect { Color = ink.Color, BlurRadius = 12, ShadowDepth = 0, Opacity = .85 };
        return dot;
    }

    public static Viewbox Glyph(string key, double size, string? ink = "Ink")
    {
        var path = new System.Windows.Shapes.Path
        {
            Data = (Geometry)Application.Current.FindResource("Glyph." + key),
            StrokeThickness = key == "more" ? 4 : 2,
            StrokeLineJoin = PenLineJoin.Round, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round
        };
        if (ink == null)
            path.SetBinding(Shape.StrokeProperty, new System.Windows.Data.Binding
            {
                Source = path, Path = new PropertyPath(System.Windows.Documents.TextElement.ForegroundProperty)
            });
        else path.SetResourceReference(Shape.StrokeProperty, ink);
        return new Viewbox { Width = size, Height = size, Child = new Canvas { Width = 24, Height = 24, Children = { path } } };
    }

    public static Button Tool(string label, string hint, Action? clicked = null, bool icon = false)
    {
        var button = new Button
        {
            Style = (Style)Application.Current.FindResource(icon ? "IconButton" : "ToolButton"),
            Content = label,
            ToolTip = hint
        };
        AutomationProperties.SetName(button, hint);
        if (clicked != null) button.Click += (_, _) => clicked();
        return button;
    }

    public static MenuItem ActionItem(string title, Action action, string? keys = null)
    {
        var item = new MenuItem { Header = title, InputGestureText = keys ?? "" };
        item.Click += (_, _) => action();
        return item;
    }

    public static string Size(long bytes) => bytes switch
    {
        >= 1073741824 => $"{bytes / 1073741824d:0.##} GB",
        >= 1048576 => $"{bytes / 1048576d:0.#} MB",
        >= 1024 => $"{bytes / 1024d:0.#} KB",
        _ => $"{bytes} 字节"
    };
}
