using System.Globalization;
using System.Text;

namespace Paste;

internal sealed partial class PreviewPane
{
    private readonly CancellationTokenSource lifetime = new();
    private Action? pendingContent;

    // Populate the first frame from the already visible card. Detail reads,
    // full-size image decoding and long text never gate the opening animation.
    private bool DisplaySummary()
    {
        var card = selection[0];
        if (selection.Length == 1 && card.Metadata.Color is { } color)
        {
            body.Content = ColorPreview(color);
            return true;
        }
        if (selection.Length == 1 && card.Kind == "link")
        {
            if (host.Settings.LinkPreviews) ShowLinkLoading();
            else ShowLinkSummary();
            return false;
        }
        if (selection.Length == 1 && card.Kind == "image")
        {
            var image = new Image { Stretch = Stretch.Uniform };
            if (layout.ImageSize is { } size)
            {
                image.MaxWidth = size.Width;
                image.MaxHeight = size.Height;
            }
            RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.HighQuality);
            body.Content = image;
            if (card.ThumbnailPath != null) ShowThumbnail(image, card.ThumbnailPath);
            return false;
        }
        var initial = selection.Length == 1 ? card.PreviewText :
            string.Join("\r\n", selection.Take(12).Select(c => c.PreviewText));
        Text(TextBlocks(initial));
        if (selection.Length != 1 || card.Kind != "text" || card.Metadata.RichFormat == "rtf" ||
            card.Metadata.Characters != card.PreviewText.EnumerateRunes().Count()) return false;
        PreviewText = new(card.PreviewText, []);
        return true;
    }

    private DockPanel ColorPreview(ColorInfo color)
    {
        var preview = new DockPanel();
        var values = new WrapPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new(0, 12, 0, 0) };
        foreach (var value in new[] { color.Hex, color.RgbLabel, color.HslLabel })
        {
            var copy = Pill(value, $"复制 {value}", async () =>
            {
                try
                {
                    await host.Delivery.CopyColorAsync(value, lifetime.Token);
                    host.Notice("已复制");
                }
                catch (OperationCanceledException) { }
                catch (Exception error) { host.Notice(DesktopHost.Describe(error)); }
            });
            copy.Margin = new(4, 2, 4, 2);
            copy.FontFamily = new("Consolas");
            copy.FontSize = 11.5;
            values.Children.Add(copy);
        }
        DockPanel.SetDock(values, Dock.Bottom);
        preview.Children.Add(values);
        preview.Children.Add(new Border
        {
            CornerRadius = new(12), Background = new SolidColorBrush(color.Swatch),
            BorderBrush = Appearance.Resource("Line"), BorderThickness = new(.5)
        });
        return preview;
    }

    private async void ShowThumbnail(Image image, string path)
    {
        var thumbnail = await host.Images.LoadAsync(path);
        if (!closing && !retiring && image.Source == null) image.Source = thumbnail;
    }

    private void Text(object[] blocks)
    {
        if (body.Content is ItemsControl current) current.ItemsSource = blocks;
        else body.Content = new ItemsControl { Style = (Style)FindResource("PreviewText"), ItemsSource = blocks };
    }

    internal static string[] TextBlocks(string text, CancellationToken token = default) =>
        TextRanges(text, token).Select(r => text.Substring(r.Start, r.Length)).ToArray();

    internal static object[] FormattedBlocks(StyledText text, CancellationToken token = default) =>
        text.Styles.Length == 0 ? TextBlocks(text.Text, token) :
        TextRanges(text.Text, token).Select(r => new StyledBlock(text, r.Start, r.Length)).ToArray();

    // Virtualize long paragraphs. Keep offsets in the original string so
    // soft wrapping and mixed line endings cannot shift rich text styles.
    private static IEnumerable<(int Start, int Length)> TextRanges(string text, CancellationToken token)
    {
        const int limit = 768;
        if (text.Length <= limit) { yield return (0, text.Length); yield break; }
        var start = 0;
        while (text.Length - start > limit)
        {
            token.ThrowIfCancellationRequested();
            int newline = text.AsSpan(start, limit + 1).LastIndexOfAny('\r', '\n');
            if (newline >= 0)
            {
                var end = start + newline;
                if (text[end] == '\n' && end > start && text[end - 1] == '\r') end--;
                yield return (start, end - start);
                start = end + (text.AsSpan(end).StartsWith("\r\n") ? 2 : 1);
                continue;
            }
            var next = start;
            int boundary = start;
            while (next - start < limit)
            {
                var natural = char.IsWhiteSpace(text[next]) || char.IsPunctuation(text[next]);
                next += StringInfo.GetNextTextElementLength(text.AsSpan(next));
                if (natural) boundary = next;
            }
            if (boundary - start > limit * .75) next = boundary;
            yield return (start, next - start);
            start = next;
            if (start < text.Length && text[start] is '\r' or '\n')
                start += text.AsSpan(start).StartsWith("\r\n") ? 2 : 1;
        }
        if (start < text.Length || text[^1] is '\n' or '\r') yield return (start, text.Length - start);
    }

    private void WhenExpanded(Action apply)
    {
        if (closing) return;
        if (transition != null || retiring) pendingContent = apply;
        else apply();
    }

    private async Task LoadAsync()
    {
        var token = lifetime.Token;
        try
        {
            if (selection.Length == 1 && selection[0].Kind == "link")
            {
                await LoadLinkAsync(token);
            }
            else if (selection.Length == 1 && selection[0].Kind == "files")
            {
                var files = await Task.Run(() => host.Engine.Detail(selection[0].Id).Files, token);
                WhenExpanded(() => body.Content = new ItemsControl
                {
                    Style = (Style)FindResource("PreviewFiles"), ItemsSource = files
                });
            }
            else if (body.Content is Image image)
            {
                var dpi = VisualTreeHelper.GetDpi(body).DpiScaleX;
                var width = (body.ActualWidth > 0 ? body.ActualWidth : window.Width) * dpi;
                var height = (body.ActualHeight > 0 ? body.ActualHeight : window.Height) * dpi;
                var detail = await Task.Run(() => host.Engine.Detail(selection[0].Id), token);
                var target = DecodeWidth(detail.Width, detail.Height, width, height);
                var bitmap = await ImageDraft.LoadAsync(host.Engine, detail, token, target);
                WhenExpanded(() => image.Source = bitmap.Source);
            }
            else if (selection.Length == 1 && selection[0].Kind == "text")
            {
                var (text, blocks) = await Task.Run(() =>
                {
                    var detail = host.Engine.Detail(selection[0].Id, omitRich: selection[0].Metadata.RichFormat != "rtf");
                    var text = StyledText.Decode(detail);
                    return (text, FormattedBlocks(text, token));
                }, token);
                WhenExpanded(() => { PreviewText = text; Text(blocks); });
            }
            else
            {
                var blocks = await Task.Run(() => ReadText(token), token);
                WhenExpanded(() => Text(blocks));
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) { WhenExpanded(() => Text([DesktopHost.Describe(error)])); }
    }

    internal static int DecodeWidth(int width, int height, double availableWidth, double availableHeight)
    {
        var factor = Math.Min(1, Math.Min(availableWidth / width, availableHeight / height));
        return Math.Max(1, (int)Math.Ceiling(width * factor));
    }

    private string[] ReadText(CancellationToken token)
    {
        var merged = new StringBuilder();
        for (int i = 0; i < selection.Length; i++)
        {
            token.ThrowIfCancellationRequested();
            var item = host.Engine.Detail(selection[i].Id, omitRich: true);
            if (i > 0) merged.AppendLine();
            merged.Append(item.Text ?? (item.Files == null ? $"[图片 {item.Width} × {item.Height}]" :
                string.Join("\n", item.Files.Select(f => (f.Exists ? "" : f.Status + " · ") + f.Path))));
        }
        return TextBlocks(merged.ToString(), token);
    }
}
