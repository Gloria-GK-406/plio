using System.Windows.Controls.Primitives;

namespace Paste;

internal sealed partial class PreviewPane
{
    private Button? linkAction;
    private readonly TextBlock metadata = new() { TextTrimming = TextTrimming.CharacterEllipsis };

    private void BuildChrome(Action close, Action<Card> open, Action edit)
    {
        var item = selection.Length == 1 ? selection[0] : null;
        var header = new DockPanel { Height = PreviewGeometry.Header, Margin = new(10, 0, 14, 0) };
        var dismiss = Appearance.Tool("", "关闭预览", close);
        dismiss.Height = dismiss.Width = dismiss.MinWidth = 24;
        dismiss.Padding = new(0);
        dismiss.Margin = new(0, 0, 4, 0);
        dismiss.Content = new Border
        {
            Width = 16, Height = 16, CornerRadius = new(8), Background = Appearance.Resource("Muted"), Opacity = .82,
            Child = new TextBlock
            {
                FontFamily = (FontFamily)FindResource("Symbols"), Text = "\uE711", FontSize = 9,
                FontWeight = FontWeights.SemiBold, Foreground = Appearance.Resource("Surface"),
                VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center
            }
        };
        header.Children.Add(dismiss);
        if (item?.Kind is "link" or "files")
        {
            var caption = item.Kind == "link" ? LinkDisplay.OpenTitle("") : "在资源管理器中显示";
            var action = Pill(caption, caption, () => open(item));
            action.Name = "OpenExternal";
            if (item.Kind == "link") linkAction = action;
            DockPanel.SetDock(action, Dock.Right);
            header.Children.Add(action);
        }
        if (item?.CanEdit == true)
        {
            var editButton = Pill("编辑", "编辑 (Ctrl+E)", edit);
            editButton.Name = "EditContent";
            if (linkAction != null) editButton.Margin = new(0, 0, 6, 0);
            DockPanel.SetDock(editButton, Dock.Right);
            header.Children.Add(editButton);
        }
        header.Children.Add(new TextBlock
        {
            Text = window.Title, VerticalAlignment = VerticalAlignment.Center, FontSize = 13.5,
            FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis
        });
        DockPanel.SetDock(header, Dock.Top);
        root.Children.Add(header);

        var footer = new DockPanel
        {
            Height = PreviewGeometry.Footer, Margin = new(14, 0, 14, 0)
        };
        TextBlock.SetForeground(footer, Appearance.Resource("Muted"));
        if (!string.IsNullOrEmpty(item?.SourceAppName))
        {
            var source = new TextBlock
            {
                Text = item.SourceAppName, FontSize = 11.5, MaxWidth = 135, Margin = new(12, 0, 0, 0),
                TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center
            };
            DockPanel.SetDock(source, Dock.Right);
            footer.Children.Add(source);
        }
        metadata.VerticalAlignment = VerticalAlignment.Center;
        metadata.FontSize = 12;
        metadata.Text = item?.Kind switch
        {
            "text" => $"{item.Subtitle} · {Math.Max(1, item.Metadata.Lines):N0} 行",
            "link" => item.PreviewText,
            "image" => $"{item.Metadata.Width} × {item.Metadata.Height} · {Appearance.Size(item.ByteSize)} · {item.Metadata.Format?.ToUpperInvariant()}",
            "files" => $"共 {item.Metadata.Count} 个文件",
            "color" => item.Metadata.Color?.Hex,
            _ => selection.All(c => c.IsText) ? "按选择顺序合并，以换行分隔" : $"已选择 {selection.Length} 项"
        };
        footer.Children.Add(metadata);
        DockPanel.SetDock(footer, Dock.Bottom);
        root.Children.Add(footer);

        var framed = item?.Kind is not ("color" or "files");
        var viewport = new Border
        {
            Child = body, Margin = new(framed ? 8 : 0, 0, framed ? 8 : 0, 0),
            Padding = item?.Kind switch
            {
                "link" => new(6), "image" => new(PreviewGeometry.ImagePadding), "files" or "color" => new(16), _ => new(14)
            },
            CornerRadius = new(framed ? 8 : 0),
            Background = item?.Kind == "image" ? (Brush)FindResource("Checkerboard") :
                framed ? Appearance.Resource("Surface") : Brushes.Transparent,
            BorderBrush = Appearance.Resource("Line"),
            BorderThickness = framed ? new(1) : new(0, 1, 0, 1),
            ClipToBounds = true
        };
        root.Children.Add(viewport);

        Point? pressed = null;
        PreviewMouseLeftButtonDown += (_, e) =>
        {
            pressed = null;
            for (var node = e.OriginalSource as Visual; node != null; node = VisualTreeHelper.GetParent(node) as Visual)
                if (node is ButtonBase or ScrollBar or Thumb) return;
            // The pane scales during entry. Use the fixed window to measure
            // actual pointer movement between the press and release.
            pressed = e.GetPosition(window);
        };
        PreviewMouseLeftButtonUp += (_, e) =>
        {
            var origin = pressed;
            pressed = null;
            if (Active && origin.HasValue && (origin.Value - e.GetPosition(window)).Length <= 5) close();
        };
    }

    private static Button Pill(string label, string hint, Action action)
    {
        var button = Appearance.Tool(label, hint, action);
        button.Height = 25;
        button.FontSize = 12;
        button.Padding = new(10, 0, 10, 0);
        button.Background = Appearance.Resource("Hover");
        return button;
    }
}
