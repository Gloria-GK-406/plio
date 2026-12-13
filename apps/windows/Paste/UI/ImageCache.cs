using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Windows.Media.Imaging;
using System.Windows.Interop;

namespace Paste;

// The UI owns the small in-memory cache. BitmapCacheOption.OnLoad detaches all
// file handles immediately so Windows GC can unlink old CAS entries.
internal sealed class ImageCache(Engine engine)
{
    private readonly Dictionary<string, BitmapSource> images = [];
    private readonly Dictionary<string, Task<BitmapSource?>> loading = [];
    private long bytes;
    private int epoch;
    private readonly string icons = Path.Combine(engine.DirectoryPath, "icons");

    public void Clear()
    {
        images.Clear();
        loading.Clear();
        bytes = 0;
        epoch++;
    }

    public Task<BitmapSource?> LoadAsync(string path)
    {
        if (images.TryGetValue(path, out var image)) return Task.FromResult<BitmapSource?>(image);
        if (loading.TryGetValue(path, out var task)) return task;
        return loading[path] = LoadAsync(path, epoch);
    }

    private async Task<BitmapSource?> LoadAsync(string path, int version)
    {
        try
        {
            var image = await Task.Run(() => Images.Decode(File.ReadAllBytes(path)));
            if (epoch != version) return null;
            while (images.Count > 0 && bytes > 16 * 1024 * 1024)
            {
                var oldest = images.First();
                images.Remove(oldest.Key);
                bytes -= oldest.Value.PixelWidth * oldest.Value.PixelHeight * 4L;
            }
            images[path] = image;
            bytes += image.PixelWidth * image.PixelHeight * 4L;
            return image;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or NotSupportedException or
            ArgumentException or FormatException or System.Runtime.InteropServices.COMException)
        {
            return null;
        }
        finally { if (version == epoch) loading.Remove(path); }
    }

    public string Icon(string app) => Path.Combine(icons, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(app))) + ".png");

    public void Remember(Source source)
    {
        if (source.Executable is not { } exe || !Path.IsPathFullyQualified(exe) || exe.StartsWith(@"\\")) return;
        var path = Icon(source.Id);
        _ = Task.Run(() =>
        {
            try
            {
                if (File.Exists(path)) return;
                using var icon = System.Drawing.Icon.ExtractAssociatedIcon(exe);
                if (icon == null) return;
                var bitmap = Imaging.CreateBitmapSourceFromHIcon(icon.Handle, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
                Directory.CreateDirectory(icons);
                File.WriteAllBytes(path, Images.Encode(bitmap, new PngBitmapEncoder()));
            }
            catch (Exception ex) { Trace.WriteLine($"Could not cache app icon ({ex.GetType().Name})"); }
        });
    }
}
