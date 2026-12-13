using System.Runtime.InteropServices;
using System.Text;

namespace Paste;

internal static class LinkDisplay
{
    public static string Domain(string? host) => host?.StartsWith("www.", StringComparison.OrdinalIgnoreCase) == true
        ? host[4..] : host ?? "";

    public static string Headline(string? title, string? host, string fallback)
    {
        if (string.IsNullOrWhiteSpace(title)) return fallback;
        var domain = Domain(host);
        if (domain.Length == 0) return title;
        foreach (var separator in new[] { " - ", " | " })
        {
            var suffix = separator + domain;
            if (title.Length > suffix.Length && title.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
                return title[..^suffix.Length];
        }
        return title;
    }

    // A new presenter for each binding keeps async icon results local to their
    // row. Neither the deck nor Stack initiates a separate network request.
    public static Grid Icon(DesktopHost host, string? hash, double size)
    {
        var icon = new Grid { Width = size, Height = size };
        icon.Children.Add(Appearance.Glyph("globe", size * .65, "Primary"));
        if (hash != null) _ = LoadIconAsync(host, hash, icon);
        return icon;
    }

    private static async Task LoadIconAsync(DesktopHost host, string hash, Grid icon)
    {
        try
        {
            var bitmap = await host.Images.LoadAsync(host.Engine.BlobPath(hash));
            if (bitmap == null) return;
            var image = new Image { Source = bitmap, Stretch = Stretch.Uniform };
            RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.HighQuality);
            icon.Children.Clear();
            icon.Children.Add(image);
        }
        catch (EngineException) { } // Invalid or unavailable metadata keeps the globe.
    }

    [DllImport("shlwapi", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int AssocQueryStringW(uint flags, uint kind, string association, string extra,
                                              StringBuilder result, ref uint length);

    // The registered handler may differ between HTTP and HTTPS. Query the
    // friendly name on a worker; ShellExecute still chooses the handler.
    public static string BrowserTitle(string scheme)
    {
        const uint isProtocol = 0x1000, friendlyAppName = 4;
        var result = new StringBuilder(256);
        uint length = (uint)result.Capacity;
        var name = AssocQueryStringW(isProtocol, friendlyAppName, scheme, "open", result, ref length) == 0
            ? result.ToString().Trim() : "";
        return OpenTitle(name);
    }

    internal static string OpenTitle(string name) => name switch
    {
        "" => "在浏览器打开",
        "Google Chrome" => "在 Chrome 中打开",
        "Microsoft Edge" => "在 Edge 中打开",
        _ => $"在 {name} 中打开"
    };
}
