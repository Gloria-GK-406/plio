using System.Runtime.InteropServices;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Paste.Tests;

internal static partial class Program
{
    [DllImport("user32")] private static extern bool OpenClipboard(nint owner);
    [DllImport("user32")] private static extern bool CloseClipboard();
    [DllImport("user32")] private static extern nint GetClipboardData(uint format);
    [DllImport("kernel32")] private static extern nint GlobalLock(nint block);
    [DllImport("kernel32")] private static extern bool GlobalUnlock(nint block);
    [DllImport("kernel32")] private static extern nuint GlobalSize(nint block);

    private static byte[] ClipboardBytes(uint format, int length)
    {
        PrivateDesktop.Verify(PrivateDesktop.Desktop, empty: false);
        if (!OpenClipboard(0)) throw new Exception("isolated clipboard unavailable");
        try
        {
            var block = GetClipboardData(format);
            Check(block != 0 && GlobalSize(block) >= (nuint)length, "expected clipboard block size");
            var start = GlobalLock(block);
            Check(start != 0, "read clipboard image bytes");
            try
            {
                var result = new byte[length];
                Marshal.Copy(start, result, 0, length);
                return result;
            }
            finally { GlobalUnlock(block); }
        }
        finally { CloseClipboard(); }
    }

    private static void ClipboardBitmapChecks()
    {
        using var keys = new Hotkeys();
        byte[] pixels = [
            0, 0, 255, 255, 0, 255, 0, 128, 255, 0, 0, 255,
            0, 0, 0, 0, 40, 80, 120, 255, 100, 150, 50, 255
        ];
        var image = BitmapSource.Create(3, 2, 96, 96, PixelFormats.Bgra32, null, pixels, 12);
        var png = Images.Encode(image, new PngBitmapEncoder());
        var formats = new Dictionary<uint, byte[]> { [ClipboardFormats.Png] = png, [ClipboardFormats.Origin] = [1, 0, 0, 0] };
        var version = Native.GetClipboardSequenceNumber();
        using var prepared = new ClipboardFormats.PreparedWrite(formats, Images.Decode(png));

        // A competing owner holds the isolated clipboard open on a worker.
        using var acquired = new ManualResetEventSlim();
        using var release = new ManualResetEventSlim();
        var lockTask = Task.Run(() =>
        {
            if (!OpenClipboard(0)) throw new Exception("test thread could not hold clipboard");
            try { acquired.Set(); release.Wait(TimeSpan.FromSeconds(3)); }
            finally { CloseClipboard(); }
        });
        Check(acquired.Wait(2000), "simulated clipboard contention");
        int attempts = 0;
        var pending = prepared.WriteAsync(keys.Handle, version, () => attempts++);
        release.Set();
        lockTask.GetAwaiter().GetResult();
        Until(() => pending.IsCompleted, "retry image write after clipboard released");
        Check(pending.GetAwaiter().GetResult() == Native.GetClipboardSequenceNumber() && attempts >= 2,
            "revalidate and reuse the prepared blocks on retry");
        Check(ClipboardBytes(ClipboardFormats.Png, png.Length).SequenceEqual(png), "PNG bytes and alpha preserved");
        var dib = ClipboardBytes(ClipboardFormats.Dib, 40 + pixels.Length);
        Check(BitConverter.ToInt32(dib) == 40 && BitConverter.ToInt32(dib, 4) == 3 &&
            BitConverter.ToInt32(dib, 8) == 2 && BitConverter.ToInt16(dib, 14) == 32, "32-bit DIB dimensions");
        Check(dib.AsSpan(40, 12).SequenceEqual(pixels.AsSpan(12)) && dib.AsSpan(52).SequenceEqual(pixels.AsSpan(0, 12)),
            "DIB bottom-up rows, channels and transparency");

        var rgb = BitmapSource.Create(1, 2, 96, 96, PixelFormats.Bgr24, null,
            new byte[] { 5, 10, 15, 25, 30, 35 }, 3);
        using var stale = new ClipboardFormats.PreparedWrite(formats, image);
        var latest = ClipboardFormats.Write(keys.Handle, pending.Result, new Dictionary<uint, byte[]>(), rgb);
        var old = stale.WriteAsync(keys.Handle, pending.Result, () => { });
        Check(old.IsFaulted && old.Exception?.InnerException is InvalidOperationException &&
            latest == Native.GetClipboardSequenceNumber(), "stale image cannot replace a newer clipboard");
        var converted = ClipboardBytes(ClipboardFormats.Dib, 48);
        Check(converted[40..].SequenceEqual(new byte[] { 25, 30, 35, 255, 5, 10, 15, 255 }), "24-bit input row alignment");
        Console.WriteLine("PASS  PNG, DIB pixels, alpha, row order, stale images and busy clipboard retry");
    }
}
