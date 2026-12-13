using System.Windows.Automation;
using ShapePath = System.Windows.Shapes.Path;

namespace Paste;

internal partial class StackWindow
{
    private Row MakeRow(StackEntry entry)
    {
        var scale = new ScaleTransform();
        var offset = new TranslateTransform();
        var card = entry.Card;
        var photo = card?.Kind == "image";
        var face = new Border
        {
            CornerRadius = new(13),
            RenderTransformOrigin = new(.5, .5),
            RenderTransform = new TransformGroup { Children = { scale, offset } },
            Padding = photo ? new(6) : new(12, 11, 32, 11),
            MinHeight = 42,
            VerticalAlignment = VerticalAlignment.Top
        };
        // Anchor long rows in the visible portion, not halfway down an offscreen document.
        face.SizeChanged += (_, e) =>
        {
            var h = e.NewSize.Height;
            if (h > 0) face.RenderTransformOrigin = new(.5, Math.Min(h, Viewport.MaxHeight) / (2 * h));
        };
        var text = card?.PreviewText ?? (entry.Pending ? "正在准备…" : "此项已失效");
        AutomationProperties.SetName(face, text);
        face.Child = card?.Kind switch
        {
            "image" => PhotoRow(entry),
            "color" => ColorRow(card),
            "files" => FileRow(card),
            "link" => links[entry.Token] = new StackLink(host, card),
            _ => TextRow(entry, text)
        };
        var row = new Row(entry, face, scale, offset);
        RowInput(row);
        return row;
    }

    private static TextBlock TextRow(StackEntry entry, string text)
    {
        var label = new TextBlock
        {
            Text = text, FontSize = StackText.Font, TextWrapping = TextWrapping.Wrap,
            LineHeight = StackText.Line, VerticalAlignment = VerticalAlignment.Center
        };
        label.SetResourceReference(TextBlock.ForegroundProperty, entry.Card == null ? "Muted" : "Ink");
        return label;
    }

    private static DockPanel ColorRow(Card card) => new()
    {
        VerticalAlignment = VerticalAlignment.Center,
        Children =
        {
            new Border
            {
                Width = 24, Height = 24, Margin = new(0, 0, 10, 0), CornerRadius = new(7),
                Background = new SolidColorBrush(card.Metadata.Color!.Swatch)
            },
            new TextBlock
            {
                Text = card.PreviewText, FontSize = 14, FontFamily = new("Cascadia Mono, Consolas"),
                TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center
            }
        }
    };

    private static StackAttachment FileRow(Card card)
    {
        var name = card.Metadata.FirstName;
        if (string.IsNullOrEmpty(name)) name = card.PreviewText;
        var format = Path.GetExtension(name).TrimStart('.').ToUpperInvariant();
        var detail = card.Metadata.Count > 1 ? $"{card.Metadata.Count} 个文件" : format.Length == 0 ? "文件" : format;
        var row = new StackAttachment(detail);
        row.Headline.Text = name;
        var icon = new ShapePath
        {
            Width = 18, Height = 23,
            Data = Geometry.Parse("M3 0H10V6Q10 8 12 8H18V20Q18 23 15 23H3Q0 23 0 20V3Q0 0 3 0Z M11.5 .4L17.6 6.5H12Q11.5 6.5 11.5 6Z")
        };
        icon.SetResourceReference(ShapePath.FillProperty, "Danger");
        row.Icon.Content = icon;
        return row;
    }

    private Grid PhotoRow(StackEntry entry)
    {
        var card = entry.Card!;
        var width = Width - 2 * Inset - 12;
        var fallback = new StackPanel
        {
            Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Children =
            {
                Appearance.Glyph("pic", 17, "Muted"),
                new TextBlock
                {
                    Text = $"{card.Metadata.Width} × {card.Metadata.Height}", Margin = new(6, 0, 0, 0),
                    FontSize = 14, Foreground = Appearance.Resource("Muted")
                }
            }
        };
        var photo = new Grid
        {
            Height = 99, Clip = new RectangleGeometry(new Rect(0, 0, width, 99), 11, 11),
            Children = { fallback }
        };
        if (card.ThumbnailPath != null) _ = ShowPhotoAsync(photo, card.ThumbnailPath);
        return photo;
    }

    private async Task ShowPhotoAsync(Grid photo, string path)
    {
        var bitmap = await host.Images.LoadAsync(path);
        if (bitmap == null) return;
        // A stretched Image can arrange outside the row and be clipped at its
        // origin. A brush crops around the centre of the fixed 284 × 99 tile.
        var image = new ImageBrush(bitmap)
        {
            Stretch = Stretch.UniformToFill, AlignmentX = AlignmentX.Center, AlignmentY = AlignmentY.Center
        };
        image.Freeze();
        RenderOptions.SetBitmapScalingMode(photo, BitmapScalingMode.HighQuality);
        photo.Children.Clear();
        photo.Background = image;
    }

    private static readonly SemaphoreSlim textLayoutSlots = new(2, 2);

    private async Task LoadFullTextAsync(Row row)
    {
        using var reading = row.Reading = new CancellationTokenSource();
        var token = reading.Token;
        var family = FontFamily.Source;
        var width = Width - 2 * Inset - row.Face.Padding.Left - row.Face.Padding.Right -
            (SystemParameters.HighContrast ? 4 : 0);
        try
        {
            await textLayoutSlots.WaitAsync(token);
            string? text;
            int[]? starts = null;
            try
            {
                text = await Task.Run(() => host.Engine.Detail(row.Entry.Card!.Id, omitRich: true).Text, token);
                if (text is { Length: > 1536 })
                    starts = await Task.Run(() => StackText.BreakLines(text, family, width, token), token);
            }
            finally { textLayoutSlots.Release(); }
            if (token.IsCancellationRequested || text == null || !rows.TryGetValue(row.Entry.Token, out var current) ||
                current != row || closing) return;
            if (starts == null) ((TextBlock)row.Face.Child).Text = text;
            else row.Face.Child = new StackText(text, starts);
            ContentResized();
        }
        catch (Exception ex) when (ex is EngineException or ObjectDisposedException or OperationCanceledException) { }
        finally { row.Reading = null; }
    }

    private void UpdateTextViewport()
    {
        foreach (var row in rows.Values)
        {
            if (row.Face.Child is StackText text)
                text.Show(Scroll.VerticalOffset - VisualTreeHelper.GetOffset(row.Face).Y - row.Face.Padding.Top,
                    Scroll.ViewportHeight);
        }
    }

    // Text and page titles may arrive after the first frame. Keep the same row
    // instance and the user's reading position while the document grows.
    private bool measuring;
    private void ContentResized()
    {
        if (measuring || !IsVisible || closing) return;
        measuring = true;
        var before = Scroll.VerticalOffset;
        var following = followTail.Running || before > 0 && before >= Scroll.ScrollableHeight - 1;
        var version = layoutRequest;
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            measuring = false;
            if (!IsVisible || closing) return;
            Resize();
            if (following && version == layoutRequest)
            {
                UpdateLayout();
                FollowTail(before, true);
            }
            RefreshPointer();
        });
    }
}

internal class StackAttachment : DockPanel
{
    internal readonly ContentPresenter Icon = new()
    {
        Width = 26, Margin = new(0, 0, 10, 0), VerticalAlignment = VerticalAlignment.Center
    };
    internal readonly TextBlock Headline = new()
    {
        FontSize = 14, FontWeight = FontWeights.Medium, TextWrapping = TextWrapping.Wrap
    };

    internal StackAttachment(string subtitle)
    {
        VerticalAlignment = VerticalAlignment.Center;
        var detail = new TextBlock
        {
            Text = subtitle, FontSize = 11.5, Margin = new(0, 2, 0, 0), TextWrapping = TextWrapping.Wrap
        };
        detail.SetResourceReference(TextBlock.ForegroundProperty, "Muted");
        Children.Add(Icon);
        Children.Add(new StackPanel { Children = { Headline, detail } });
    }
}
