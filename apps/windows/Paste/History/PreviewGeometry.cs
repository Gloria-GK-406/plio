using ScreenRect = System.Drawing.Rectangle;

namespace Paste;

// Window coordinates are physical screen pixels. The bubble, arrow and
// content measurements use the same logical units as PreviewPopoverGeometry.
internal readonly record struct PreviewGeometry(ScreenRect Area, double Dpi, int Width, int Height, int Top, Size? ImageSize)
{
    internal const double Radius = 16, ArrowWidth = 28, ArrowHeight = 13;
    internal const double Header = 38, Footer = 34, ImagePadding = 10;
    private const double Chrome = Header + Footer + 2;
    private const double Margin = 16, Bottom = 12;
    internal static readonly Thickness Inset = new(Margin, Margin, Margin, Bottom);
    internal double BubbleWidth => Width / Dpi - 2 * Margin;
    internal double BubbleHeight => Height / Dpi - Margin - Bottom;

    internal static PreviewGeometry Create(ScreenRect area, double dpi, double tipY, Card? card)
    {
        var maxWidth = Math.Max(1, area.Width / dpi - 2 * Margin);
        var maxHeight = Math.Max(Chrome + 1, (tipY - area.Top) / dpi - Margin - ArrowHeight);
        var (width, height) = card?.Kind switch
        {
            "files" => (560d, 360d),
            "color" => (440d, 320d),
            "link" => (Math.Clamp(Math.Round(area.Width / dpi * .62), 640, 920),
                       Math.Clamp(Math.Round(maxHeight * .86), 440, 600)),
            "image" => (560d, 380d),
            _ => (580d, 440d)
        };
        Size? image = null;
        if (card is { Kind: "image", Metadata: { Width: > 0, Height: > 0 } } picture)
        {
            double naturalWidth = picture.Metadata.Width / dpi, naturalHeight = picture.Metadata.Height / dpi;
            var maxW = Math.Min(maxWidth, Math.Max(640, Math.Round(area.Width / dpi * .74)));
            var maxH = Math.Min(maxHeight - Chrome, Math.Round(area.Height / dpi * .56));
            var factor = Math.Min(1.35, Math.Min(Math.Max(120, maxW - 2 * ImagePadding) / naturalWidth,
                                                Math.Max(100, maxH - 2 * ImagePadding) / naturalHeight));
            image = new Size(Math.Max(24, Math.Round(naturalWidth * factor)), Math.Max(24, Math.Round(naturalHeight * factor)));
            width = Math.Min(maxW, Math.Max(340, image.Value.Width + 2 * ImagePadding));
            height = Chrome + Math.Min(maxH, Math.Max(148, image.Value.Height + 2 * ImagePadding));
        }
        int w = Math.Min(area.Width, (int)Math.Round((Math.Min(width, maxWidth) + 2 * Margin) * dpi));
        int h = Math.Min(area.Height, (int)Math.Round((Math.Min(height, maxHeight) + ArrowHeight + Margin + Bottom) * dpi));
        int y = Math.Clamp((int)Math.Round(tipY + Bottom * dpi) - h, area.Top, area.Bottom - h);
        return new(area, dpi, w, h, y, image);
    }

    internal (int Left, double Arrow) Horizontal(double center)
    {
        // A half-pixel card center must not alternate the arrow geometry on
        // every scroll tick. While centered, only the window's X changes.
        double desired = center - Width / 2d;
        int left = Math.Clamp((int)Math.Floor(desired + .5), Area.Left, Area.Right - Width);
        if (desired >= Area.Left && desired <= Area.Right - Width) return (left, BubbleWidth / 2);
        var limit = Math.Min(BubbleWidth / 2, Radius + ArrowWidth / 2 + 6);
        var arrow = Math.Clamp((center - left) / Dpi - Margin, limit, BubbleWidth - limit);
        return (left, arrow);
    }

    // The fill, border and shadow all share one outline. Three quadratic
    // curves turn the bottom edge into the rounded tip without a seam.
    internal StreamGeometry Outline(double x)
    {
        var w = BubbleWidth;
        var bottom = BubbleHeight - ArrowHeight;
        var r = Math.Min(Radius, Math.Min(w, bottom) / 2);
        var geometry = new StreamGeometry();
        using (var path = geometry.Open())
        {
            void Line(double a, double b) => path.LineTo(new(a, b), true, true);
            void Corner(double a, double b) =>
                path.ArcTo(new(a, b), new(r, r), 0, false, SweepDirection.Clockwise, true, true);
            path.BeginFigure(new(r, 0), true, true);
            Line(w - r, 0);
            Corner(w, r);
            Line(w, bottom - r);
            Corner(w - r, bottom);
            var right = x + ArrowWidth / 2;
            var left = x - ArrowWidth / 2;
            Line(right, bottom);
            path.QuadraticBezierTo(new(right - 4.5, bottom), new(x + 2.5, BubbleHeight - 1.5), true, true);
            path.QuadraticBezierTo(new(x, BubbleHeight + 1.5), new(x - 2.5, BubbleHeight - 1.5), true, true);
            path.QuadraticBezierTo(new(left + 4.5, bottom), new(left, bottom), true, true);
            Line(r, bottom);
            Corner(0, bottom - r);
            Line(0, r);
            Corner(r, 0);
        }
        geometry.Freeze();
        return geometry;
    }
}
