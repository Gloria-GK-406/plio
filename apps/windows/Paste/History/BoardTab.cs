using System.Windows.Automation;
using System.Windows.Media.Effects;
using System.Windows.Shapes;

namespace Paste;

// The Button's hit rectangle never changes. Only its inner drawing is moved
// or enlarged, so dragging across a neighbour cannot change the hit target.
internal sealed class BoardTab : Button
{
    private readonly ScaleTransform scale = new(), dotScale = new();
    private readonly Border face = new() { CornerRadius = new(14), BorderThickness = new(1.5) };
    private readonly Ellipse halo = new() { Width = 22, Height = 22, Opacity = 0 };
    private readonly Color tint;
    private readonly Ellipse ring = new() { Width = 18, Height = 18, StrokeThickness = 1.5, Visibility = Visibility.Collapsed };
    private bool nearDrop, dragging, related;
    public TranslateTransform Offset { get; } = new();
    public string? BoardId { get; }
    public Brush Fill => BoardId == null ? Appearance.Resource("SelectedTab") : Tint(Appearance.Dark ? .22 : .15);
    public Brush Stroke => BoardId == null ? Appearance.Resource("Line") : Tint(Appearance.Dark ? .56 : .44);

    public BoardTab(Pinboard? group, bool compact = false)
    {
        BoardId = group?.Id;
        Style = (Style)Application.Current.FindResource("BoardButton");
        Margin = new(compact ? 0 : 3, 0, compact ? 0 : 3, 0);
        if (compact) { Width = MinWidth = 28; Margin = new(8, 0, 0, 0); }
        var name = group?.Name ?? "剪贴板历史";
        AutomationProperties.SetName(this, name);
        ToolTip = group == null ? name : $"{name} · {group.ItemCount} 项";
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center };
        if (group != null)
        {
            var dot = Appearance.Dot(group.Color);
            tint = ((SolidColorBrush)dot.Fill).Color;
            dot.RenderTransform = dotScale;
            dot.RenderTransformOrigin = new(.5, .5);
            halo.Fill = Tint(.2);
            var badge = new Grid { Width = 22, Height = 22, Children = { halo, dot } };
            if (compact)
            {
                ring.Stroke = dot.Fill;
                badge.Children.Add(ring);
                AutomationProperties.SetName(this, "筛选分组 " + name);
            }
            row.Children.Add(badge);
        }
        else row.Children.Add(Appearance.Glyph("history", 16));
        if (!compact)
        {
            row.Children.Add(new TextBlock { Text = name, VerticalAlignment = VerticalAlignment.Center,
                MaxWidth = 140, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new(group == null ? 6 : 1, 0, 0, 0) });
            face.Padding = new(group == null ? 10.5 : 5.5, 0, 10.5, 0);
        }
        face.Child = row;
        face.RenderTransformOrigin = new(.5, .5);
        face.RenderTransform = new TransformGroup { Children = { scale, Offset } };
        Content = face;
        MouseEnter += (_, _) => Paint();
        MouseLeave += (_, _) => Paint();
        IsEnabledChanged += (_, _) => Paint();
    }

    private Brush Tint(double opacity) => new SolidColorBrush(tint) { Opacity = opacity };

    public void Highlight(bool lit, bool hovered)
    {
        Motion.Scale(dotScale, lit && Appearance.Motion ? 14d / 12 : 1, 160, Motion.Smooth);
        Motion.To(halo, OpacityProperty, lit ? 1 : 0, 160, Motion.Smooth);
        if (related != hovered) { related = hovered; Paint(); }
    }

    public void HighlightShortcut(bool selected, bool member)
    {
        ring.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        Highlight(member && !selected, false);
    }

    public void Drag(bool active, bool over)
    {
        if (dragging == active && nearDrop == over) return;
        (dragging, nearDrop) = (active, over);
        Paint();
    }

    private void Paint()
    {
        bool accent = nearDrop || related;
        face.Background = accent ? Tint(.22) : IsMouseOver || dragging ? Appearance.Resource("Hover") : Brushes.Transparent;
        face.BorderBrush = accent ? Tint(.78) : Brushes.Transparent;
        face.Effect = nearDrop || dragging
            ? new DropShadowEffect { ShadowDepth = 0, BlurRadius = 8, Color = tint, Opacity = .34 } : null;
        Motion.Scale(scale, !Appearance.Motion ? 1 : nearDrop ? 1.08 : dragging ? 1.04 : 1,
            nearDrop ? 220 : 160, nearDrop ? Motion.Drop : Motion.Snappy);
    }

    public void Acknowledge()
    {
        Motion.Bounce(scale, 1.1, 70, 240, Motion.Pulse);
        Motion.From(halo, OpacityProperty, 1, (double)halo.GetAnimationBaseValue(OpacityProperty), 330);
    }
}
