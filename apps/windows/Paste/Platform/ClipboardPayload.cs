using System.Windows.Media.Imaging;

namespace Paste;

internal sealed class MissingFileException() : IOException("找不到文件，请重试或移除。");

// The external file list can contain original file references and disposable
// image exports. It must never contain a path to an internal image blob.
internal sealed class ClipboardPayload : IDisposable
{
    internal static readonly string ExportFolder = Path.Combine(Path.GetTempPath(), "Paste", "Exports");
    private readonly List<string> exports = [];
    private readonly List<string> paths = [];
    private string? text;
    private BitmapSource? bitmap;
    private byte[]? png, rich;
    private ClipboardFormats.PreparedWrite? prepared;
    private string? richFormat;
    private bool link;

    internal IReadOnlyList<string> Paths => paths;
    internal string? Text => text;

    public static ClipboardPayload Prepare(IReadOnlyList<Detail> items, bool plain, bool drag)
    {
        if (items.Count == 0) throw new InvalidOperationException("请选择卡片。");
        var payload = new ClipboardPayload();
        try
        {
            var lines = new List<string>();
            foreach (var item in items)
            {
                if (item.Files is { } files)
                {
                    if (files.Length == 0 || files.Any(f => !f.Exists)) throw new MissingFileException();
                    if (plain) lines.AddRange(files.Select(f => f.Path));
                    else payload.paths.AddRange(files.Select(f => f.Path));
                }
                else if (item.Kind == "image")
                {
                    if (drag || items.Count > 1) payload.ExportImage(item);
                    if (items.Count == 1)
                    {
                        var bytes = File.ReadAllBytes(item.Path!);
                        payload.bitmap = Images.Decode(bytes);
                        payload.png = item.Format == "png" ? bytes : Images.Encode(payload.bitmap, new PngBitmapEncoder());
                    }
                }
                else if (item.Text is { } value)
                {
                    lines.Add(value);
                    if (!plain && items.Count == 1)
                    {
                        payload.rich = item.Rich;
                        payload.richFormat = item.RichFormat;
                        payload.link = item.Kind == "link";
                    }
                }
            }
            if (lines.Count > 0) payload.text = string.Join("\r\n", lines);
            if (!drag)
            {
                payload.prepared = new(payload.Formats(), payload.bitmap);
                payload.bitmap = null;
            }
            return payload;
        }
        catch
        {
            payload.Dispose();
            throw;
        }
    }

    private void ExportImage(Detail image)
    {
        var ext = image.Format switch
        {
            "png" or "jpg" or "jpeg" or "gif" or "bmp" or "tiff" or "tif" or "webp" or "ico" => image.Format,
            _ => throw new InvalidDataException("不支持此图片格式。")
        };
        Directory.CreateDirectory(ExportFolder);
        var path = Path.Combine(ExportFolder, $"{Guid.NewGuid():N}.{ext}");
        File.Copy(image.Path!, path, overwrite: false);
        exports.Add(path);
        paths.Add(path);
    }

    public Dictionary<uint, byte[]> Formats()
    {
        var values = new Dictionary<uint, byte[]> { [ClipboardFormats.Origin] = [1, 0, 0, 0] };
        if (rich != null) values[richFormat == "rtf" ? ClipboardFormats.Rtf : ClipboardFormats.Html] = rich;
        if (link) values[ClipboardFormats.Url] = ClipboardFormats.Text(text!);
        if (png != null) values[ClipboardFormats.Png] = png;
        if (paths.Count != 0) values[ClipboardFormats.FileDrop] = ClipboardFormats.DropList([.. paths]);
        if (text != null) values[ClipboardFormats.Unicode] = ClipboardFormats.Text(text);
        if (values.Count < 2) throw new InvalidOperationException("此项已失效。");
        return values;
    }

    internal Task<uint> WriteAsync(nint owner, uint version, Action validate) =>
        (prepared ?? throw new InvalidOperationException("拖放内容不能直接写入剪贴板。")).WriteAsync(owner, version, validate);

    public DataObject ForDrag()
    {
        var data = new DataObject();
        if (text != null) data.SetText(text, TextDataFormat.UnicodeText);
        if (rich != null) data.SetData(richFormat == "rtf" ? DataFormats.Rtf : DataFormats.Html,
            new MemoryStream(rich, writable: false), false);
        if (link) data.SetData("UniformResourceLocatorW", new MemoryStream(ClipboardFormats.Text(text!)), false);
        if (paths.Count > 0) data.SetData(DataFormats.FileDrop, paths.ToArray());
        if (bitmap != null) data.SetImage(bitmap);
        if (png != null) data.SetData("PNG", new MemoryStream(png, writable: false), false);
        return data;
    }

    // Retain files accepted by another app until the next expiry sweep.
    public void HandedOff() => exports.Clear();
    public void Dispose()
    {
        prepared?.Dispose();
        foreach (var file in exports) Delete(file);
        exports.Clear();
    }

    public static void RemoveExpired()
    {
        if (!Directory.Exists(ExportFolder)) return;
        var cutoff = DateTime.UtcNow.AddDays(-7);
        foreach (var file in new DirectoryInfo(ExportFolder).EnumerateFiles())
        {
            if (!file.Attributes.HasFlag(FileAttributes.ReparsePoint) && file.CreationTimeUtc < cutoff &&
                Guid.TryParseExact(Path.GetFileNameWithoutExtension(file.Name), "N", out _))
                Delete(file.FullName);
        }
    }

    private static void Delete(string path)
    {
        try { File.Delete(path); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }
}
