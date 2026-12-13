using System.Diagnostics;
using System.Text;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;

namespace Paste;

// The core owns retries, the FTS index and the clear/settings generations.
// This worker only reads CAS image jobs, never paths from a file card.
internal sealed class ImageTextWorker(Engine engine) : IDisposable
{
    private CancellationTokenSource? active;
    private bool anotherPass;
    public event Action? Updated;
    public event Action<string>? Unavailable;

    public void Wake(MonitorState state)
    {
        if (state.Paused || !state.Settings.ImageTextSearch)
        {
            Dispose();
            return;
        }
        if (active != null) { anotherPass = true; return; }
        active = new();
        Run(active);
    }

    private async void Run(CancellationTokenSource source)
    {
        var token = source.Token;
        try
        {
            do
            {
                anotherPass = false;
                var languages = await Task.Run(Recognizers, token);
                if (languages.Length == 0)
                {
                    Unavailable?.Invoke("未找到 Windows 文字识别语言，请在语言设置中添加中文或英文。");
                    return;
                }
                while (!token.IsCancellationRequested)
                {
                    var job = await Task.Run(engine.NextOcr, token);
                    if (job == null) break;
                    string? text = null;
                    try
                    {
                        text = await Task.Run(() => RecognizeAsync(engine.BlobPath(job.BlobHash), languages, token), token);
                    }
                    catch (Exception ex) when (ex is not OperationCanceledException)
                    {
                        Trace.WriteLine($"Image recognition failed ({ex.GetType().Name})");
                    }
                    token.ThrowIfCancellationRequested();
                    if (await Task.Run(() => engine.FinishOcr(job, text), token)) Updated?.Invoke();
                    if (text == null && !job.Retry) pendingRetry = true;
                }
                // A failed job may be waiting for the engine's five-second retry window.
                if (pendingRetry)
                {
                    pendingRetry = false;
                    await Task.Delay(5100, token);
                    anotherPass = true;
                }
            } while (anotherPass && !token.IsCancellationRequested);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            if (!token.IsCancellationRequested)
            {
                Trace.WriteLine($"OCR unavailable ({ex.GetType().Name})");
                Unavailable?.Invoke("无法启动本机文字识别，请检查 Windows 语言包。");
            }
        }
        finally
        {
            if (active == source) active = null;
            source.Dispose();
        }
    }

    private bool pendingRetry;
    internal static OcrEngine[] Recognizers()
    {
        var available = OcrEngine.AvailableRecognizerLanguages;
        var engines = new List<OcrEngine>();
        foreach (string code in new[] { "zh-Hans", "en" })
        {
            var language = available.FirstOrDefault(l => l.LanguageTag.StartsWith(code, StringComparison.OrdinalIgnoreCase))
                ?? (code == "zh-Hans" ? available.FirstOrDefault(l => l.LanguageTag == "zh-CN") : null);
            if (language != null && OcrEngine.TryCreateFromLanguage(language) is { } reader) engines.Add(reader);
        }
        if (engines.Count == 0 && OcrEngine.TryCreateFromUserProfileLanguages() is { } fallback) engines.Add(fallback);
        return [.. engines];
    }

    internal static async Task<string> RecognizeAsync(string path, OcrEngine[] engines, CancellationToken token)
    {
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        using var stream = file.AsRandomAccessStream();
        var decoder = await BitmapDecoder.CreateAsync(stream).AsTask(token);
        var max = Math.Min(OcrEngine.MaxImageDimension, 4096u);
        var scale = Math.Min(1d, (double)max / Math.Max(decoder.PixelWidth, decoder.PixelHeight));
        var transform = new BitmapTransform
        {
            ScaledWidth = Math.Max(1, (uint)(decoder.PixelWidth * scale)),
            ScaledHeight = Math.Max(1, (uint)(decoder.PixelHeight * scale))
        };
        using var bitmap = await decoder.GetSoftwareBitmapAsync(
            BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, transform,
            ExifOrientationMode.RespectExifOrientation, ColorManagementMode.DoNotColorManage).AsTask(token);
        var result = new StringBuilder();
        foreach (var reader in engines)
        {
            var recognized = await reader.RecognizeAsync(bitmap).AsTask(token);
            foreach (var line in recognized.Lines)
            {
                result.AppendLine(line.Text);
                // Windows inserts spaces between Chinese words. Keep a contiguous
                // form for substring searches, alongside the original line.
                if (line.Text.Any(ch => ch is >= '\u3400' and <= '\u9fff') && line.Text.Contains(' '))
                    result.AppendLine(line.Text.Replace(" ", ""));
            }
        }
        return result.ToString().Trim();
    }

    public void Dispose()
    {
        active?.Cancel();
        active = null;
        pendingRetry = false;
    }
}
