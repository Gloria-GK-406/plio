using System.Buffers.Binary;
using System.Windows.Media.Imaging;

namespace Paste;

internal sealed record ImageDraft(BitmapSource Source, bool Multiple)
{
    private static readonly SemaphoreSlim decoder = new(1, 1);

    // WIC cannot interrupt a decode. Bound concurrent work across fast
    // changes of preview and editor, and keep full-resolution saves in Rust.
    internal static async Task<ImageDraft> LoadAsync(Engine engine, Detail detail, CancellationToken token,
        int? width = null)
    {
        await decoder.WaitAsync(token);
        try
        {
            return await Task.Run(() => Load(engine, detail, width, token), token);
        }
        finally { decoder.Release(); }
    }

    private static ImageDraft Load(Engine engine, Detail detail, int? width, CancellationToken token)
    {
        var longest = Math.Max(detail.Width, detail.Height);
        var aspect = (double)longest / Math.Min(detail.Width, detail.Height);
        var max = Math.Min(16384, 4096 * Math.Sqrt(aspect));
        int target = width ?? Math.Max(1, (int)(detail.Width * Math.Min(1, max / longest)));
        using var stream = File.Open(detail.Path!, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        var (flatten, multiple) = Inspect(stream);
        stream.Position = 0;
        token.ThrowIfCancellationRequested();
        if (!flatten) return new(Images.Decode(stream, target), multiple);
        // APNG may start with a separate cover. Match the oriented first
        // frame used by the core for thumbnails and the subsequent rotation.
        var bytes = new byte[stream.Length];
        stream.ReadExactly(bytes);
        token.ThrowIfCancellationRequested();
        var png = engine.FirstFrame(bytes);
        token.ThrowIfCancellationRequested();
        return new(Images.Decode(png, target), multiple);
    }

    private static (bool Flatten, bool Multiple) Inspect(Stream source)
    {
        Span<byte> header = stackalloc byte[22];
        if (source.Length < header.Length) return (true, false);
        source.ReadExactly(header);
        if (header[1..4].SequenceEqual("PNG"u8))
        {
            bool transform = false;
            source.Position = 8;
            while (source.Length - source.Position >= 12)
            {
                source.ReadExactly(header[..8]);
                var length = BinaryPrimitives.ReadUInt32BigEndian(header);
                var type = header[4..8];
                if (type.SequenceEqual("acTL"u8)) return (true, true);
                if (type.SequenceEqual("eXIf"u8)) transform = true;
                if (type.SequenceEqual("IDAT"u8)) break;
                source.Seek(length + 4L, SeekOrigin.Current);
            }
            return (transform, false);
        }
        if (header[..2].SequenceEqual("BM"u8)) return (false, false);
        if (header[8..12].SequenceEqual("WEBP"u8))
            return (true, header[12..16].SequenceEqual("VP8X"u8) && (header[20] & 2) != 0);
        source.Position = 0;
        var bitmap = BitmapDecoder.Create(source, BitmapCreateOptions.DelayCreation, BitmapCacheOption.None);
        if (bitmap is JpegBitmapDecoder)
        {
            var metadata = bitmap.Frames[0].Metadata as BitmapMetadata;
            return (metadata?.GetQuery("/app1/ifd/{ushort=274}") is ushort orientation && orientation > 1, false);
        }
        return (true, bitmap.Frames.Count > 1);
    }
}
