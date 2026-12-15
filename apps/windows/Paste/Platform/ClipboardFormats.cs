using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Media.Imaging;

namespace Paste;

// Read only known Win32 formats. Never deserialize an arbitrary OLE object from another app.
internal static class ClipboardFormats
{
    internal const uint Unicode = 13, FileDrop = 15, Dib = 8, DibV5 = 17;
    internal static readonly uint Png = RegisterClipboardFormatW("PNG");
    internal static readonly uint Gif = RegisterClipboardFormatW("GIF");
    private static readonly uint MimeGif = RegisterClipboardFormatW("image/gif");
    internal static readonly uint Html = RegisterClipboardFormatW("HTML Format");
    internal static readonly uint Rtf = RegisterClipboardFormatW("Rich Text Format");
    internal static readonly uint Url = RegisterClipboardFormatW("UniformResourceLocatorW");
    private const string OriginName = "com.paste.app.self-origin";
    internal static readonly uint Origin = RegisterClipboardFormatW(OriginName);
    internal static readonly uint Exclude = RegisterClipboardFormatW("ExcludeClipboardContentFromMonitorProcessing");
    internal static readonly uint IncludeHistory = RegisterClipboardFormatW("CanIncludeInClipboardHistory");
    internal static readonly uint Transient = RegisterClipboardFormatW("Clipboard Viewer Ignore");
    private static readonly uint Password = RegisterClipboardFormatW("org.nspasteboard.ConcealedType");
    private static readonly uint MimePng = RegisterClipboardFormatW("image/png");

    internal static void MarkOrigin(object sender, DataObjectCopyingEventArgs e) =>
        e.DataObject.SetData(OriginName, new MemoryStream([1, 0, 0, 0]), false);

    [DllImport("user32")] private static extern uint RegisterClipboardFormatW([MarshalAs(UnmanagedType.LPWStr)] string format);
    [DllImport("user32")] private static extern bool OpenClipboard(nint owner);
    [DllImport("user32")] private static extern bool CloseClipboard();
    [DllImport("user32")] private static extern bool EmptyClipboard();
    [DllImport("user32")] private static extern nint GetClipboardData(uint format);
    [DllImport("user32")] private static extern nint SetClipboardData(uint format, nint handle);
    [DllImport("user32")] private static extern bool IsClipboardFormatAvailable(uint format);
    [DllImport("kernel32")] private static extern nint GlobalAlloc(uint flags, nuint size);
    [DllImport("kernel32")] private static extern nuint GlobalSize(nint handle);
    [DllImport("kernel32")] private static extern nint GlobalLock(nint handle);
    [DllImport("kernel32")] private static extern bool GlobalUnlock(nint handle);
    [DllImport("kernel32")] private static extern nint GlobalFree(nint handle);
    [DllImport("shell32", CharSet = CharSet.Unicode)]
    private static extern uint DragQueryFileW(nint drop, uint index, StringBuilder? buffer, uint length);

    // Clipboard handles and delayed-rendering conversions are process-wide.
    // Avoid overlapping GetClipboardData on different workers, and let the
    // dispatcher retry a busy write without blocking on another application.
    private static readonly SemaphoreSlim Access = new(1, 1);

    private static void Open(nint owner)
    {
        if (!Access.Wait(0)) throw new ClipboardBusyException();
        if (OpenClipboard(owner)) return;
        Access.Release();
        throw new ClipboardBusyException();
    }

    private static void Close()
    {
        try { CloseClipboard(); }
        finally { Access.Release(); }
    }

    private static byte[]? Bytes(uint format, long limit, bool optional = false)
    {
        if (!IsClipboardFormatAvailable(format)) return null;
        var handle = GetClipboardData(format);
        if (handle == 0) return null;
        var size = (long)GlobalSize(handle);
        if (size <= 0) return null;
        if (optional && size > limit) return null;
        if (size > limit || size > int.MaxValue) throw new InvalidDataException("单条内容超过体积上限。");
        var memory = GlobalLock(handle);
        if (memory == 0) return null;
        try
        {
            var bytes = new byte[(int)size];
            Marshal.Copy(memory, bytes, 0, bytes.Length);
            return bytes;
        }
        finally { GlobalUnlock(handle); }
    }

    private static string[] Files(long limit)
    {
        if (!IsClipboardFormatAvailable(FileDrop)) return [];
        var drop = GetClipboardData(FileDrop);
        if (drop == 0) return [];
        var count = DragQueryFileW(drop, uint.MaxValue, null, 0);
        if (count > 100_000) throw new InvalidDataException("文件数量过多。");
        var paths = new string[count];
        for (uint i = 0; i < count; i++)
        {
            var length = DragQueryFileW(drop, i, null, 0);
            if (length == 0 || length > 32767 || (limit -= length) < 0) throw new InvalidDataException("无法读取文件路径。");
            var path = new StringBuilder((int)length + 1);
            if (DragQueryFileW(drop, i, path, length + 1) != length) throw new InvalidDataException("文件路径不完整。");
            paths[i] = path.ToString();
        }
        return paths;
    }

    internal static string? DecodeText(byte[]? bytes)
    {
        if (bytes is null) return null;
        int length = 0;
        while (length + 1 < bytes.Length && (bytes[length] != 0 || bytes[length + 1] != 0)) length += 2;
        return Encoding.Unicode.GetString(bytes, 0, length);
    }

    public static Snapshot? Read(uint version, MonitorState state, Source source)
    {
        var settings = state.Settings;
        var limit = settings.MaxItemBytes;
        Open(0);
        byte[]? data = null;
        string? text = null, rich = null;
        bool concealed, transient, dib = false;
        string[] files;
        try
        {
            if (Native.GetClipboardSequenceNumber() != version || IsClipboardFormatAvailable(Origin)) return null;
            concealed = IsClipboardFormatAvailable(Exclude) || IsClipboardFormatAvailable(Password) ||
                (IsClipboardFormatAvailable(IncludeHistory) &&
                 (Bytes(IncludeHistory, 64) is not { Length: >= 4 } flag || BitConverter.ToUInt32(flag) == 0));
            transient = IsClipboardFormatAvailable(Transient);
            if ((concealed && settings.IgnoreConcealed) || (transient && settings.IgnoreTransient))
                throw new PrivateCopyException();

            files = Files(limit);
            // A file list and the bitmap are separate clipboard formats. Only
            // a single image path can be paired with the shared bitmap.
            var ext = files.Length == 1 ? Path.GetExtension(files[0]).ToLowerInvariant() : null;
            var paired = ext is ".png" or ".jpg" or ".jpeg" or ".gif" or ".bmp" or ".webp" or ".tif" or ".tiff" or ".ico";
            if (paired) limit -= Encoding.UTF8.GetByteCount(files[0]);
            if (files.Length == 0 || (paired && limit > 0))
            {
                if (ext == ".gif") data = Bytes(Gif, limit, true) ?? Bytes(MimeGif, limit, true);
                data ??= Bytes(Png, limit, paired) ?? Bytes(MimePng, limit, paired);
                if (data is null)
                {
                    // A raw screenshot can be much larger than its encoded PNG.
                    data = Bytes(DibV5, Images.MaxBytes, paired) ?? Bytes(Dib, Images.MaxBytes, paired);
                    dib = data != null;
                }
            }
            if (files.Length == 0 && data is null)
            {
                text = DecodeText(Bytes(Unicode, limit * 2 + 2) ?? Bytes(Url, limit * 2 + 2));
                if (string.IsNullOrEmpty(text)) return null;
                if ((data = Bytes(Rtf, limit)) != null) rich = "rtf";
                else if ((data = Bytes(Html, limit)) != null) rich = "html";
                if (data != null)
                {
                    // GlobalSize includes allocator padding. Retain one terminator.
                    var n = data.Length;
                    while (n > 1 && data[n - 1] == 0 && data[n - 2] == 0) n--;
                    if (n < data.Length) Array.Resize(ref data, n);
                }
            }
        }
        finally { Close(); }
        if (dib)
        {
            try
            {
                data = Images.PngFromDib(data!);
                if (files.Length != 0 && data.LongLength > limit) data = null;
            }
            catch (Exception ex) when (files.Length != 0 && ex is InvalidDataException or IOException
                or FormatException or NotSupportedException or ArgumentException or COMException)
            {
                // An unusable optional bitmap must not discard a valid file list.
                data = null;
            }
        }
        return new(state.ClearGeneration, source.Id, source.Name, text, rich, files, concealed, transient, data);
    }

    internal static byte[] Text(string value)
    {
        // Reserve the trailing NUL in the result, without copying the whole
        // string to append a terminator first.
        var bytes = new byte[checked((value.Length + 1) * sizeof(char))];
        Encoding.Unicode.GetBytes(value, bytes);
        return bytes;
    }
    internal static byte[] DropList(string[] paths)
    {
        // DROPFILES with a double-NUL terminated UTF-16 path list.
        var names = Text(string.Join('\0', paths) + "\0");
        var bytes = new byte[20 + names.Length];
        bytes[0] = 20;
        bytes[16] = 1;
        names.CopyTo(bytes, 20);
        return bytes;
    }

    private static nint Allocate(int size, Action<nint> fill)
    {
        var block = GlobalAlloc(0x0042, (nuint)size);
        if (block == 0) throw new OutOfMemoryException();
        try
        {
            var memory = GlobalLock(block);
            if (memory == 0) throw new OutOfMemoryException();
            try { fill(memory); }
            finally { GlobalUnlock(block); }
            return block;
        }
        catch { GlobalFree(block); throw; }
    }

    private static nint AllocateDib(BitmapSource bitmap)
    {
        // CF_DIB is a BITMAPINFOHEADER followed by aligned bottom-up rows.
        // Write pixels directly to the block Windows will own, without an
        // encoded BMP, a MemoryStream copy or a second managed pixel array.
        const int header = 40;
        var width = bitmap.PixelWidth;
        var height = bitmap.PixelHeight;
        var stride = checked(width * 4);
        var size = checked(height * stride);
        if (size > Images.MaxBytes) throw new InvalidDataException("位图尺寸过大。");
        if (bitmap.Format != PixelFormats.Bgra32 && bitmap.Format != PixelFormats.Bgr32)
            bitmap = new FormatConvertedBitmap(bitmap, PixelFormats.Bgra32, null, 0);
        var flipped = new TransformedBitmap(bitmap, new ScaleTransform(1, -1));
        return Allocate(header + size, memory =>
        {
            Marshal.WriteInt32(memory, 0, header);
            Marshal.WriteInt32(memory, 4, width);
            Marshal.WriteInt32(memory, 8, height);
            Marshal.WriteInt16(memory, 12, 1);
            Marshal.WriteInt16(memory, 14, 32);
            Marshal.WriteInt32(memory, 20, size);
            flipped.CopyPixels(Int32Rect.Empty, memory + header, size, stride);
        });
    }

    // Prepare movable blocks off the UI thread. A busy clipboard can be
    // retried without copying the entire image again. A successful transfer
    // removes the block from this owner's disposal list.
    internal sealed class PreparedWrite : IDisposable
    {
        private readonly Dictionary<uint, nint> blocks = [];

        internal PreparedWrite(IReadOnlyDictionary<uint, byte[]> formats, BitmapSource? bitmap = null)
        {
            if (bitmap != null && formats.ContainsKey(Dib)) throw new ArgumentException("重复的位图格式。", nameof(formats));
            blocks.EnsureCapacity(formats.Count + (bitmap == null ? 0 : 1));
            try
            {
                foreach (var (format, value) in formats)
                    blocks.Add(format, Allocate(value.Length, p => Marshal.Copy(value, 0, p, value.Length)));
                if (bitmap != null) blocks.Add(Dib, AllocateDib(bitmap));
            }
            catch { Dispose(); throw; }
        }

        internal uint Write(nint owner, uint expected)
        {
            if (blocks.Count == 0) throw new InvalidOperationException("没有可写入的剪贴板内容。");
            Open(owner);
            try
            {
                if (Native.GetClipboardSequenceNumber() != expected)
                    throw new InvalidOperationException("剪贴板已更改，请重试。");
                if (!EmptyClipboard()) throw new IOException("无法写入剪贴板。");
                foreach (var (format, block) in blocks)
                {
                    if (SetClipboardData(format, block) == 0) throw new IOException("无法写入剪贴板格式。");
                    blocks.Remove(format);
                }
            }
            finally { Close(); }
            // Closing can synthesize additional formats and advance the sequence.
            var version = Native.GetClipboardSequenceNumber();
            if (Native.GetClipboardOwner() != owner)
                throw new InvalidOperationException("剪贴板已更改，请重试。");
            return version;
        }

        internal async Task<uint> WriteAsync(nint owner, uint version, Action validate)
        {
            for (int attempt = 0; ; attempt++)
            {
                validate();
                try { return Write(owner, version); }
                catch (ClipboardBusyException) when (attempt < 8) { await Task.Delay(15 + 5 * attempt); }
            }
        }

        public void Dispose()
        {
            foreach (var block in blocks.Values) GlobalFree(block);
            blocks.Clear();
        }
    }

    internal static uint Write(nint owner, uint expected, IReadOnlyDictionary<uint, byte[]> formats, BitmapSource? bitmap = null)
    {
        using var prepared = new PreparedWrite(formats, bitmap);
        return prepared.Write(owner, expected);
    }
}

internal sealed class ClipboardBusyException() : IOException("剪贴板正被其他应用使用，请重试。");
internal sealed class PrivateCopyException : Exception;

internal static class Images
{
    internal const int MaxBytes = 128 * 1024 * 1024;

    public static BitmapSource Decode(byte[] bytes, int decodeWidth = 0)
    {
        using var stream = new MemoryStream(bytes, false);
        return Decode(stream, decodeWidth);
    }

    public static BitmapSource Decode(Stream stream, int decodeWidth)
    {
        var bitmap = new BitmapImage();
        bitmap.BeginInit();
        bitmap.CacheOption = BitmapCacheOption.OnLoad;
        bitmap.DecodePixelWidth = decodeWidth;
        bitmap.StreamSource = stream;
        bitmap.EndInit();
        bitmap.Freeze();
        return bitmap;
    }

    public static byte[] Encode(BitmapSource bitmap, BitmapEncoder encoder)
    {
        using var stream = new MemoryStream();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        encoder.Save(stream);
        return stream.ToArray();
    }

    public static byte[] PngFromDib(byte[] dib)
    {
        if (dib.Length < 40) throw new InvalidDataException("无效的位图。");
        var size = BitConverter.ToUInt32(dib);
        var width = BitConverter.ToInt32(dib, 4);
        var height = Math.Abs((long)BitConverter.ToInt32(dib, 8));
        var bits = BitConverter.ToUInt16(dib, 14);
        var compression = BitConverter.ToUInt32(dib, 16);
        var colors = BitConverter.ToUInt32(dib, 32);
        if (size is < 40 or > 124 || width is < 1 or > 16384 || height is < 1 or > 16384 ||
            width * height * 4 > MaxBytes || bits is not (1 or 4 or 8 or 16 or 24 or 32))
            throw new InvalidDataException("位图尺寸或格式不受支持。");
        if (colors == 0 && bits <= 8) colors = 1u << bits;
        long offset = size + 4L * colors;
        if (size == 40) offset += compression switch { 3 => 12, 6 => 16, _ => 0 };
        if (offset >= dib.Length) throw new InvalidDataException("位图数据不完整。");
        var bmp = new byte[dib.Length + 14];
        bmp[0] = (byte)'B';
        bmp[1] = (byte)'M';
        BinaryPrimitives.WriteInt32LittleEndian(bmp.AsSpan(2), bmp.Length);
        BinaryPrimitives.WriteInt32LittleEndian(bmp.AsSpan(10), (int)offset + 14);
        dib.CopyTo(bmp, 14);
        return Encode(Decode(bmp), new PngBitmapEncoder());
    }
}
