using System.Windows.Automation;
using System.Windows.Documents;
using System.Windows.Media.Animation;

namespace Paste;

// WPF recycles the ListBox containers while scrolling, but discards them
// when a query is reset or the panel closes. Keep only empty visuals per panel.
internal sealed class CardPresenter : Decorator
{
    private HistoryWindow? owner;

    public CardPresenter()
    {
        Unloaded += (_, _) =>
        {
            if (Child is not CardView view) return;
            Child = null;
            owner?.ReturnCard(view);
            owner = null;
        };
    }

    protected override Size MeasureOverride(Size constraint)
    {
        if (Child == null && Window.GetWindow(this) is HistoryWindow panel)
        {
            owner = panel;
            Child = panel.RentCard();
        }
        if (owner != null && Child is CardView card) card.ResizeCard(owner.CardLayout);
        return base.MeasureOverride(constraint);
    }
}

internal partial class HistoryWindow
{
    private readonly Stack<CardView> unusedCards = [];
    internal CardView RentCard() => unusedCards.TryPop(out var view) ? view : new CardView();
    internal void ReturnCard(CardView view)
    {
        view.ClearContent();
        if (unusedCards.Count < 16) unusedCards.Push(view);
    }
}

internal partial class CardView : UserControl
{
    private HistoryWindow? window;
    private int missingFiles, fileProbe;
    private bool styled;
    private DeckCardLayout layout;
    private Brush? headerBand;
    private static readonly Brush ImageHeader = new LinearGradientBrush(Color.FromArgb(153, 0, 0, 0),
        Color.FromArgb(0, 0, 0, 0), 90);
    public Card Card => (Card)DataContext;

    public CardView()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            window = (HistoryWindow)Window.GetWindow(this);
            window.VisibleCards.Add(this);
            LoadCard();
        };
        Unloaded += (_, _) =>
        {
            window?.VisibleCards.Remove(this);
            window = null;
            ResetMotion();
            AppIcon.Source = Photo.Source = LinkCover.Source = null;
            LinkIcon.Content = null;
        };
        DataContextChanged += (_, _) =>
        {
            if (DataContext is not Paste.Card) ResetMotion();
            else if (window != null) LoadCard();
        };
        MouseEnter += (_, _) => { if (DataContext is Card card) window?.Hover(card); };
        MouseLeave += (_, _) => window?.Hover(null);
    }

    // Create one field for the active rename instead of a TextBox for every card.
    internal TextBox BeginRename()
    {
        var field = new TextBox
        {
            Template = (ControlTemplate)FindResource("InlineField"),
            Background = Brushes.Transparent, BorderThickness = new(0), Padding = new(0),
            FontFamily = CardTitle.FontFamily, FontWeight = CardTitle.FontWeight, FontSize = CardTitle.FontSize,
            Foreground = CardTitle.Foreground, CaretBrush = CardTitle.Foreground, FocusVisualStyle = null,
            SelectionBrush = SystemParameters.HighContrast ? SystemColors.HighlightBrush : Appearance.Brush("#3B6194"),
            SelectionTextBrush = SystemParameters.HighContrast ? SystemColors.HighlightTextBrush : Brushes.White,
            SelectionOpacity = 1,
            // The text presenter reserves two DIPs on each side for the caret.
            Margin = new(-2, 0, -2, 0), Width = CardTitle.ActualWidth + 4, Height = CardTitle.ActualHeight,
            MinWidth = 0, MinHeight = 0, MaxLength = 120, AllowDrop = false
        };
        AutomationProperties.SetName(field, "卡片标题");
        DataObject.AddCopyingHandler(field, ClipboardFormats.MarkOrigin);
        CardTitle.Visibility = Visibility.Collapsed;
        Labels.Children.Insert(0, field);
        return field;
    }

    internal void EndRename(TextBox field)
    {
        Labels.Children.Remove(field);
        CardTitle.Visibility = Visibility.Visible;
    }

    internal void ClearContent()
    {
        if (styled) { BodyText.Inlines.Clear(); styled = false; }
        fileProbe++;
        ClearValue(DataContextProperty);
        ResetMotion();
        AutomationProperties.SetName(this, "");
        Header.ToolTip = Caption.ToolTip = AppBadge.ToolTip = null;
        CardTitle.Text = TimeText.Text = Caption.Text = BodyText.Text = LinkTitle.Text = FileName.Text = OtherFiles.Text = "";
        Hex.Text = Rgb.Text = Hsl.Text = ShortcutLabel.Text = "";
        Swatch.Background = null;
        Swatch.ClearValue(TextElement.ForegroundProperty);
        LinkIcon.Content = null;
        AppIcon.Source = Photo.Source = LinkCover.Source = null;
    }

    private static (string Top, string Bottom, string Symbol) Palette(string kind) => kind switch
    {
        "image" => ("#7B76B0", "#5F5898", "pic"),
        "files" => ("#C78D3F", "#AE7128", "file"),
        "link" => ("#4189C9", "#3072B1", "link"),
        "color" => ("#9D617F", "#854F69", "palette"),
        _ => ("#858B98", "#747B87", "doc")
    };

    private void ImageResized(object sender, SizeChangedEventArgs args)
    {
        var radius = layout.Compact ? 16 : 10;
        ImageBox.Clip = new RectangleGeometry(new Rect(args.NewSize), radius, radius);
    }

    // Resizing never rebinds a card or restarts its file, icon or image reads.
    internal void ResizeCard(DeckCardLayout next)
    {
        if (next == layout) return;
        var tierChanged = layout.Side == 0 || next.Header != layout.Header;
        layout = next;
        var side = layout.Side;
        Width = side + 14;
        Height = side + 34;
        CardFace.Width = CardFace.Height = side;
        Sheen.Clip = new RectangleGeometry(new Rect(0, 0, side, side), 16, 16);
        SheenBand.Width = side * .45;
        SheenBand.Height = side * 1.5;
        SheenBand.Margin = new(0, -side * .25, 0, -side * .25);
        if (layout.Compact)
        {
            CardTitle.MaxWidth = Math.Max(50, side - 111);
            TimeText.MaxWidth = 56;
        }
        else CardTitle.MaxWidth = TimeText.MaxWidth = double.PositiveInfinity;
        if (LinkIcon.Content is Grid icon)
        {
            icon.Height = icon.Width = layout.LinkIcon;
            if (icon.Children[0] is Viewbox globe) globe.Height = globe.Width = layout.LinkIcon * .65;
        }
        if (tierChanged)
        {
            var small = layout.Compact;
            HeaderRow.Height = new(layout.Header);
            FooterRow.Height = new(small ? 23 : 34);
            Footer.Margin = new(12, 0, 12, small ? 1 : 4);
            AppBadge.Width = AppBadge.Height = layout.Icon;
            KindSymbol.Width = KindSymbol.Height = small ? 13 : 17;
            BadgeOffset.Y = small ? 0 : 4;
            Labels.Orientation = small ? Orientation.Horizontal : Orientation.Vertical;
            TimeText.Margin = small ? new(6, 0, 0, 0) : new(0, 2, 0, 0);
            CardTitle.FontSize = layout.Font + 1;
            BodyText.FontSize = layout.Font;
            BodyText.LineHeight = Math.Ceiling(layout.Font * 1.25) + 3;
            BodyText.Margin = small ? new(13, 0, 13, 0) : new(14, 12, 14, 4);
            ImageBox.Margin = small ? new(0) : new(11, 12, 11, 4);
            Photo.Stretch = small ? Stretch.UniformToFill : Stretch.Uniform;
            PhotoLine.CornerRadius = new(small ? 16 : 10);
            Swatch.Margin = small ? new(9, 0, 9, 0) : new(9, 7, 9, 7);
            Hex.FontSize = layout.Font + 3;
            Hex.HorizontalAlignment = small ? HorizontalAlignment.Center : HorizontalAlignment.Left;
            Hex.VerticalAlignment = small ? VerticalAlignment.Center : VerticalAlignment.Top;
            ColorDetails.Visibility = small ? Visibility.Collapsed : Visibility.Visible;
            Hsl.FontSize = Rgb.FontSize = OtherFiles.FontSize = layout.Font - 2.5;
            LinkTitle.FontSize = layout.Font + .5;
            LinkTitle.Margin = new(12, small ? 5 : 10, 12, 0);
            FilesBody.Margin = small ? new(13, 0, 13, 0) : new(13, 12, 13, 4);
            FileName.FontSize = layout.Font - .5;
            FileName.MaxHeight = 3 * layout.Font;
        }
        if (window == null || DataContext is not Card card) return;
        if (tierChanged)
        {
            ApplyHeader(card);
            UpdateFooter(card, false);
        }
        if (membership.Length > 0) FitMemberships(reservedWidth);
    }

    private void ApplyHeader(Card card)
    {
        var overlay = layout.Compact && card.Kind == "image";
        var inline = layout.Compact && !overlay;
        Grid.SetRow(BodyArea, overlay ? 0 : 1);
        Grid.SetRowSpan(BodyArea, overlay ? 3 : 1);
        Header.Background = overlay ? ImageHeader : inline ? Brushes.Transparent : headerBand;
        CardTitle.Foreground = TimeText.Foreground = KindIcon.Stroke = inline ? Appearance.Resource("CardInk") : Brushes.White;
        TimeText.Opacity = inline ? .62 : .86;
        KindBadge.Background = inline ? Appearance.Resource("Hover") : Appearance.Brush("#33FFFFFF");
    }

    internal async void ProbeFiles(Card card)
    {
        if (window == null) return;
        int probe = ++fileProbe;
        var engine = window.Host.Engine;
        try
        {
            var files = await Task.Run(() => engine.Detail(card.Id).Files);
            if (probe != fileProbe || !ReferenceEquals(DataContext, card) || window == null) return;
            missingFiles = files?.Count(f => !f.Available) ?? 0;
            UpdateState();
        }
        catch (Exception ex) when (ex is EngineException or ObjectDisposedException) { }
    }

    private async void LoadCard()
    {
        if (window == null || DataContext is not Card card) return;
        if (renderedId != card.Id)
        {
            ResetMotion();
            Photo.Source = null;
            Motion.To(Photo, OpacityProperty, 1, 0);
        }
        if (renderedThumbnail != card.ThumbnailPath) Photo.Source = null;
        renderedThumbnail = card.ThumbnailPath;
        renderedId = card.Id;
        var host = window.Host;
        if (styled) { BodyText.Inlines.Clear(); styled = false; }
        var (top, bottom, icon) = Palette(card.Kind);
        headerBand = new LinearGradientBrush(Appearance.Brush(top).Color, Appearance.Brush(bottom).Color, 90);
        ApplyHeader(card);
        AppIcon.Source = LinkCover.Source = null;
        LinkIcon.Content = null;
        KindIcon.Data = (Geometry)FindResource("Glyph." + icon);
        KindBadge.Visibility = Visibility.Visible;
        AppBadge.ToolTip = card.SourceAppName;
        CardTitle.Text = card.Title;
        TimeText.Text = card.RelativeTime;
        missingFiles = 0;
        Header.ToolTip = $"{card.SourceAppName}  ·  {DateTimeOffset.FromUnixTimeMilliseconds(card.UpdatedAt).LocalDateTime:g}";
        AutomationProperties.SetName(this, $"{card.Title}，{card.SourceAppName}，{card.PreviewText}");
        BodyText.Visibility = ImageBox.Visibility = LinkBody.Visibility = FilesBody.Visibility = Swatch.Visibility = Visibility.Collapsed;
        var meta = card.Metadata;
        switch (card.Kind)
        {
            case "color":
                Swatch.Visibility = Visibility.Visible;
                var color = meta.Color!;
                Swatch.Background = new SolidColorBrush(color.Swatch);
                TextElement.SetForeground(Swatch, color.Ink);
                Hex.Text = color.Hex;
                Rgb.Text = color.RgbLabel;
                Hsl.Text = color.HslLabel;
                break;
            case "link":
                LinkBody.Visibility = Visibility.Visible;
                LinkTitle.Text = LinkDisplay.Headline(meta.Title, meta.Domain, card.PreviewText);
                LinkIcon.Content = LinkDisplay.Icon(host, meta.FaviconBlobHash, layout.LinkIcon);
                break;
            case "files":
                FilesBody.Visibility = Visibility.Visible;
                FileName.Text = meta.FirstName;
                OtherFiles.Text = meta.Count > 1 ? $"+{meta.Count - 1} 个文件" : "";
                OtherFiles.Visibility = meta.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
                break;
            case "image": ImageBox.Visibility = Visibility.Visible; break;
            default:
                BodyText.Visibility = Visibility.Visible;
                BodyText.Text = card.PreviewText;
                break;
        }
        UpdateState();
        try
        {
            if (card.Kind == "files") ProbeFiles(card);
            if (card.Kind == "text" && meta.RichFormat == "rtf")
            {
                var content = await Task.Run(() => StyledText.Decode(host.Engine.Detail(card.Id)));
                if (!ReferenceEquals(DataContext, card) || window == null) return;
                if (content.Styles.Length != 0 && content.Text.StartsWith(card.PreviewText, StringComparison.Ordinal))
                {
                    content.Render(BodyText.Inlines, 0, card.PreviewText.Length);
                    styled = true;
                }
            }
            var target = card.Kind == "link" ? LinkCover : Photo;
            if (card.ThumbnailPath != null && target.Source == null)
            {
                var loading = host.Images.LoadAsync(card.ThumbnailPath);
                bool cached = loading.IsCompletedSuccessfully;
                var photo = await loading;
                if (!ReferenceEquals(DataContext, card) || window == null) return;
                target.Source = photo;
                if (photo != null && card.Kind == "link") LinkIcon.Content = null;
                if (photo != null && !cached) Motion.From(target, OpacityProperty, 0, 1, 150);
                else Motion.To(target, OpacityProperty, 1, 0);
            }
            var app = await host.Images.LoadAsync(host.Images.Icon(card.SourceAppId));
            if (!ReferenceEquals(DataContext, card) || window == null || app == null) return;
            AppIcon.Source = app;
            KindBadge.Visibility = Visibility.Hidden;
        }
        catch (Exception ex) when (ex is EngineException or ObjectDisposedException or System.Runtime.InteropServices.COMException) { }
    }

    private Pinboard[] membership = [];
    private bool initialized, wasSelected;
    private int reservedWidth;
    private string? renderedId, renderedThumbnail;

    private void ResetMotion()
    {
        if (renderedId == null) return;
        initialized = false;
        renderedId = null;
        if (window != null && ItemsControl.ContainerFromElement(window.Deck, this) is ListBoxItem item)
            item.BeginAnimation(Panel.ZIndexProperty, null);
        membership = [];
        Dots.Children.Clear();
        Memberships.Children.Clear();
        Motion.To(CardFace, OpacityProperty, 1, 0);
        Motion.To(Displacement, TranslateTransform.XProperty, 0, 0);
        Motion.To(Displacement, TranslateTransform.YProperty, 0, 0);
        Motion.To(Sheen, OpacityProperty, 0, 0);
        Motion.To(Sweep, TranslateTransform.XProperty, 0, 0);
        Motion.Scale(PulseScale, 1, 0, Motion.Snappy);
        IndicateDrop(null);
    }

    public void UpdateState()
    {
        if (window == null || DataContext is not Card card) return;
        var selected = window.Selection.Contains(card.Id);
        window.ApplyDragPreview(this, card.Id);
        var dragging = window.IsDragging(card);
        var dim = window.HoverBoard is { } boardId && !card.PinboardIds.Contains(boardId);
        var elevated = IsMouseOver && !dragging;
        bool animate = initialized && Appearance.Motion;
        int liftMs = !animate ? 0 : selected != wasSelected ? 220 : 140;
        var lift = Appearance.Motion ? selected ? -4 : elevated ? -2 : 0 : 0;
        Motion.To(Lift, TranslateTransform.YProperty, lift, liftMs, selected != wasSelected ? Motion.Lift : Motion.Snappy);
        Motion.To(Outline, OpacityProperty, selected ? 1 : 0, animate ? 120 : 0);
        Motion.To(Glow, OpacityProperty, selected ? 1 : elevated ? .45 : 0, liftMs);
        Shadow.Color = selected ? ((SolidColorBrush)Appearance.Resource("Ring")).Color : Colors.Black;
        Motion.Scale(DragScale, dragging && Appearance.Motion ? .94 : 1, animate ? 220 : 0, Motion.Lift);
        Motion.To(this, OpacityProperty, dragging ? .34 : dim ? .52 : 1, animate ? 140 : 0);
        UpdateFooter(card, animate);
        wasSelected = selected;
        initialized = true;
        window.ApplyTransition(this, card.Id);
    }

    private void UpdateFooter(Card card, bool animate)
    {
        var owner = window!;
        var (plain, number) = owner.Badge(card);
        bool merged = plain && number != null;
        int badge = merged ? 44 : plain || number != null ? 26 : 0;
        if (badge > 0)
        {
            var selected = owner.Selection.Contains(card.Id);
            var ink = Appearance.Resource(selected ? "OnAccent" : "CardInk");
            Slot.Background = Appearance.Resource(selected ? "Ring" : "SelectedTab");
            Slot.Padding = new(merged ? 7 : 0, 0, merged ? 7 : 0, 0);
            PlainIcon.Stroke = ShortcutLabel.Foreground = ink;
            PlainIcon.Visibility = plain ? Visibility.Visible : Visibility.Collapsed;
            PlainIcon.Margin = new(0, 0, merged ? 4 : 0, 0);
            ShortcutLabel.Text = number?.ToString() ?? "";
            ShortcutLabel.Visibility = number != null ? Visibility.Visible : Visibility.Collapsed;
        }
        // Keep the old content mounted for the 120 ms exit fade.
        Motion.To(Slot, OpacityProperty, badge > 0 ? 1 : 0, animate ? 120 : 0);
        var groups = card.PinboardIds.Length == 0 ? Array.Empty<Pinboard>() :
            owner.Boards.Where(b => b.Id != owner.ScopeBoard && card.PinboardIds.Contains(b.Id)).ToArray();
        if (!initialized || badge != reservedWidth || !membership.SequenceEqual(groups))
        {
            membership = groups;
            reservedWidth = badge;
            RenderMemberships(badge);
        }

        var expanded = groups.Length > 0 && missingFiles == 0 && owner.MembershipCard == card.Id;
        Caption.Text = missingFiles > 0 ? "文件已失效" :
            card.Kind == "files" && plain ? "纯文本路径" :
            layout.Compact && card.Kind != "link" ? "" :
            card.Kind == "color" ? (string.IsNullOrEmpty(card.SourceAppName) ? "颜色" : card.SourceAppName) : card.Subtitle;
        Caption.Foreground = Appearance.Resource(missingFiles > 0 ? "Warning" : "CardMuted");
        Motion.To(Summary, OpacityProperty, expanded ? 0 : 1, animate ? 180 : 0, Motion.Snappy);
        Motion.To(Memberships, OpacityProperty, expanded ? 1 : 0, animate ? 180 : 0, Motion.Snappy);
    }

    private void RenderMemberships(int badge)
    {
        Dots.Children.Clear();
        Memberships.Children.Clear();
        foreach (var board in membership.Take(3))
        {
            var dot = Appearance.Dot(board.Color, 11);
            dot.Stroke = Appearance.Resource("CardSurface");
            dot.StrokeThickness = 1.3;
            dot.Margin = new(0, 0, -3, 0);
            Dots.Children.Add(dot);
        }
        if (membership.Length > 3)
            Dots.Children.Add(new TextBlock { Text = $"+{membership.Length - 3}", FontSize = 10, Margin = new(5, 0, 0, 0) });
        var inset = Math.Max(badge, membership.Length switch { 0 => 0, > 3 => 48, var n => 9 + n * 7 });
        Caption.Margin = new(inset, 0, inset, 0);
        Memberships.Margin = new(0, 0, badge, 0);
        Caption.ToolTip = membership.Length > 0 ? string.Join("、", membership.Select(b => b.Name)) :
            $"{Card.SourceAppName} · {Appearance.Size(Card.ByteSize)}";
        if (membership.Length == 0) return;

        for (int i = 0; i < Math.Min(membership.Length, 3); i++)
        {
            var entry = membership[i];
            var label = new TextBlock { Text = entry.Name, FontSize = 12.5, FontWeight = FontWeights.Medium,
                TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
            label.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            label.Tag = label.DesiredSize.Width;
            var dot = Appearance.Dot(entry.Color, 10);
            dot.Margin = new(i == 0 ? 0 : 8, 0, 4, 0);
            Memberships.Children.Add(dot);
            Memberships.Children.Add(label);
        }
        Memberships.Children.Add(new TextBlock { FontSize = 11, Margin = new(5, 0, 0, 0),
            Foreground = Appearance.Resource("CardMuted"), VerticalAlignment = VerticalAlignment.Center });
        FitMemberships(badge);
    }

    // Preserve the same visuals throughout a drag. Reuse each measured
    // natural width, only permitting truncation of the first group.
    private void FitMemberships(int badge)
    {
        double available = layout.Side - 26 - badge;
        int shown = 0;
        var children = Memberships.Children;
        for (int i = 0; i < children.Count / 2; i++)
        {
            var label = (TextBlock)children[i * 2 + 1];
            double natural = (double)label.Tag;
            int padding = i == 0 ? 14 : 22;
            double width = available - padding - (membership.Length > i + 1 ? 30 : 0);
            bool fits = i == 0 || shown == i && natural <= width;
            var visibility = fits ? Visibility.Visible : Visibility.Collapsed;
            if (label.Visibility != visibility) children[i * 2].Visibility = label.Visibility = visibility;
            if (!fits) continue;
            if (i == 0) label.MaxWidth = natural > width ? Math.Max(1, width) : double.PositiveInfinity;
            available -= padding + natural;
            shown++;
        }
        var more = (TextBlock)children[^1];
        int overflow = membership.Length - shown;
        if (overflow > 0) more.Text = $"+{overflow}";
        more.Visibility = overflow > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    internal void Reveal(int index)
    {
        int delay = Math.Min(index, 10) * 18;
        Motion.From(Displacement, TranslateTransform.YProperty, 24, 0, 280, Motion.Lift, delay);
        Motion.From(CardFace, OpacityProperty, 0, 1, 280, Motion.Snappy, delay);
    }

    internal void Reflow(double delta, bool arrival)
    {
        Motion.From(Displacement, TranslateTransform.XProperty, delta, 0, arrival ? 340 : 260, Motion.Lift);
    }

    internal void Arrive(bool bumped)
    {
        // A returning card crosses its neighbours. Raise the virtualized item
        // container, not just the face inside it, for the life of the sheen.
        if (window != null && ItemsControl.ContainerFromElement(window.Deck, this) is ListBoxItem item)
        {
            var order = Math.Max(1, window.Deck.Items.Count - window.Deck.Items.IndexOf(Card));
            item.BeginAnimation(Panel.ZIndexProperty, new Int32Animation(order, order, TimeSpan.FromMilliseconds(510))
                { FillBehavior = FillBehavior.Stop });
        }
        if (bumped) Motion.Bounce(PulseScale, .96, 55, 300, Motion.Snappy);
        else
        {
            Motion.From(PulseScale, ScaleTransform.ScaleXProperty, .9, 1, 340, Motion.Lift);
            Motion.From(PulseScale, ScaleTransform.ScaleYProperty, .9, 1, 340, Motion.Lift);
            Motion.From(Displacement, TranslateTransform.YProperty, 10, 0, 340, Motion.Lift);
            Motion.From(CardFace, OpacityProperty, 0, 1, 300, Motion.Snappy);
        }
        Motion.From(Sheen, OpacityProperty, Appearance.Dark ? .65 : 1, 0, 510, new LinearEase());
        Motion.From(Sweep, TranslateTransform.XProperty, -layout.Side, layout.Side, 510, new LinearEase());
    }

    private sealed class LinearEase : IEasingFunction
    {
        public double Ease(double normalizedTime) => normalizedTime;
    }

    public void IndicateDrop(bool? after)
    {
        InsertLine.Visibility = after == null ? Visibility.Collapsed : Visibility.Visible;
        InsertLine.HorizontalAlignment = after == true ? HorizontalAlignment.Right : HorizontalAlignment.Left;
    }
}
