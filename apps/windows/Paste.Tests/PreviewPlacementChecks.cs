using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using ShapePath = System.Windows.Shapes.Path;

namespace Paste.Tests;

internal static partial class Program
{
    private static void GeometryChecks(Card picture, Card text)
    {
        // The visible frame may be on a monitor left of or above the primary.
        foreach (double dpi in new[] { 1, 1.25, 1.5, 1.75, 2 })
        {
            var area = new System.Drawing.Rectangle(-1920, -200, 1920, 1080);
            var top = area.Bottom - 256 * dpi;
            var layout = PreviewGeometry.Create(area, dpi, top, text);
            Check(Math.Abs(layout.Top + layout.Height - PreviewGeometry.Inset.Bottom * dpi - top) < 1 &&
                layout.Top >= area.Top, "short displays shrink the reading area and preserve tip height");
            foreach (double x in new[] { area.Left + 110 * dpi, -960, area.Right - 115 * dpi })
            {
                var (left, arrow) = layout.Horizontal(x);
                var path = layout.Outline(arrow);
                Check(left >= area.Left && left + layout.Width <= area.Right &&
                      Math.Abs(left + (PreviewGeometry.Inset.Left + arrow) * dpi - x) < 1,
                    "bubble fits the screen and the arrow reaches the card");
                Check(path.IsFrozen && path.FillContains(new Point(arrow, layout.BubbleHeight - .5)) &&
                      !path.FillContains(new Point(arrow + 10, layout.BubbleHeight - 2)) &&
                      path.FillContains(new Point(arrow, layout.BubbleHeight - PreviewGeometry.ArrowHeight)),
                    "one continuous rounded tip, unbroken at the body");
            }
            var centered = layout.Horizontal(-959.5);
            var shifted = layout.Horizontal(-958.5);
            Check(centered.Arrow == shifted.Arrow && shifted.Left == centered.Left + 1,
                "half-pixel panning changes only the window position");
            var edge = layout.Horizontal(area.Left - 90);
            Check(edge.Arrow == 36 && layout.Horizontal(area.Right + 90).Arrow == layout.BubbleWidth - 36,
                "pointer remains clear of both corners");
        }
        PreviewGeometry Image(int w, int h) => PreviewGeometry.Create(new(0, 0, 3456, 2160), 2, 1676,
            picture with { Metadata = picture.Metadata with { Width = w, Height = h } });
        var banner = Image(1970, 354);
        var small = Image(616, 116);
        var tall = Image(600, 1400);
        Check(banner.BubbleWidth > small.BubbleWidth + 200 && banner.BubbleWidth > 2 * banner.BubbleHeight &&
              tall.BubbleHeight > tall.BubbleWidth && small.ImageSize!.Value.Width == 416,
            "preview sizing follows native image proportions and limits snippet enlargement");
    }

    private static Point CheckTip(HistoryWindow panel, PreviewWindow preview)
    {
        var card = panel.VisibleCards.Single(c => c.Card.Id == panel.Selection.Focus);
        var expected = card.Outline.PointToScreen(new(card.Outline.ActualWidth / 2, 0));
        var surface = (Grid)preview.Content;
        var local = new Point(surface.RenderTransformOrigin.X * surface.ActualWidth, surface.ActualHeight);
        var actual = surface.PointToScreen(local);
        var face = FindVisual<ShapePath>(preview, "PreviewFace")!;
        Check((actual - expected).Length < 2 && face.Data.FillContains(new Point(local.X, local.Y - 1)),
            $"tip {actual} touches the selected border at {expected}");
        return actual;
    }

    private static void ScrollPreview(HistoryWindow panel, PreviewWindow preview)
    {
        var strip = (ScrollViewer)panel.Deck.Template.FindName("CardScroll", panel.Deck);
        var tip = CheckTip(panel, preview);
        var dpi = VisualTreeHelper.GetDpi(panel).DpiScaleX;
        var region = (Grid)preview.Content;
        var original = region.RenderTransformOrigin;
        strip.ScrollToHorizontalOffset(70);
        Until(() => strip.HorizontalOffset == 70, "deck scrolled with preview open");
        var moved = CheckTip(panel, preview);
        Check(Math.Abs(moved.X - tip.X + 70 * dpi) < 2 && Math.Abs(moved.Y - tip.Y) < 1,
            "scroll follows the exact card delta");
        strip.ScrollToHorizontalOffset(420);
        Until(() => strip.HorizontalOffset == 420, "approach left edge");
        CheckTip(panel, preview);
        // Wide images can already start against the monitor edge.
        var work = System.Windows.Forms.Screen.FromHandle(Native.Handle(panel)).WorkingArea;
        Check(Math.Abs(preview.PointToScreen(new()).X - work.Left) < 1 &&
              region.RenderTransformOrigin.X < original.X && region.CacheMode == null, "clamped bubble slides its arrow without replaying entrance");
        PreviewScene(panel, preview, "preview-left-edge");
        strip.ScrollToHorizontalOffset(720);
        Until(() => !preview.IsVisible, "preview closes after the selected card fully leaves the deck");
        strip.ScrollToHorizontalOffset(0);
        Until(() => strip.HorizontalOffset == 0 && panel.VisibleCards.Any(c => c.Card.Id == panel.Selection.Focus),
            "return to original card");
    }

    // Paint the synthetic WPF trees in their real positions. This never reads
    // the screen, another application or the user's clipboard.
    private static void PreviewScene(Window panel, PreviewWindow popup, string name, ImageSource? page = null,
                                     FrameworkElement? browser = null)
    {
        if (evidence == null) return;
        var dpi = VisualTreeHelper.GetDpi(panel).DpiScaleX;
        Rect Bounds(FrameworkElement view)
        {
            var p = view.PointToScreen(new());
            return new Rect(p.X / dpi, p.Y / dpi, view.ActualWidth, view.ActualHeight);
        }
        var area = Rect.Union(Bounds(panel), Bounds(popup));
        area.Inflate(10, 10);
        var visual = new DrawingVisual();
        using (var draw = visual.RenderOpen())
        {
            draw.PushTransform(new TranslateTransform(-area.Left, -area.Top));
            draw.DrawRectangle(Appearance.Brush(Appearance.Dark ? "#45586C" : "#B9CBE0"), null, area);
            foreach (var window in new[] { panel, popup })
            {
                window.UpdateLayout();
                var layer = new RenderTargetBitmap((int)Math.Ceiling(window.ActualWidth * dpi),
                    (int)Math.Ceiling(window.ActualHeight * dpi), 96 * dpi, 96 * dpi, PixelFormats.Pbgra32);
                layer.Render(window);
                draw.DrawImage(layer, Bounds(window));
            }
            if (page != null && browser != null) draw.DrawImage(page, Bounds(browser));
            draw.Pop();
        }
        var bitmap = new RenderTargetBitmap((int)Math.Ceiling(area.Width), (int)Math.Ceiling(area.Height),
                                             96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        File.WriteAllBytes(Path.Combine(evidence, name + ".png"), Images.Encode(bitmap, new PngBitmapEncoder()));
    }
}
