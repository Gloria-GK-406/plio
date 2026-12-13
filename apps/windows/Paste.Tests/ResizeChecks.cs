using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace Paste.Tests;

internal static partial class Program
{
    private static void ResizeChecks()
    {
        foreach (var (side, bar, icon, font) in new (int, int, int, double)[]
        {
            (160, 40, 24, 12.5), (207, 40, 24, 12.5), (208, 48, 48, 13), (222, 48, 48, 13), (247, 48, 48, 13),
            (248, 54, 54, 14), (287, 54, 54, 14), (288, 60, 60, 15), (320, 60, 60, 15)
        })
        {
            var layout = new DeckCardLayout(side);
            Check(layout.Header == bar && layout.Icon == icon && layout.Font == font, "card size tier " + side);
        }
        Check(HistoryWindow.ClampHeight(200, 600) == 236 && HistoryWindow.ClampHeight(396, 600) == 360 &&
            HistoryWindow.ClampHeight(410, 1000) == 396 && HistoryWindow.ClampHeight(340.5, 1000) == 341,
            "height obeys both the desktop cap and reference limits");

        using var folder = new Scratch();
        var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using var host = new DesktopHost(engine);
        for (int i = 1; i <= 32; i++) engine.Capture(Sample(engine, "测试内容 " + i));
        engine.Capture(Sample(engine, "") with { Files = [folder.Path] });
        engine.Capture(Sample(engine, "https://example.com/hello"));
        engine.Capture(Sample(engine, "#567EF9"));
        engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(480, 320) });
        var original = engine.Capture(Sample(engine, "周五下午三点，我们一起检查新版的显示效果。")).Card!;
        foreach (var group in new[] { "设计规范", "会议纪要", "工作进度" })
            engine.CreateBoard(group, "blue", [original.Id]);
        host.ShowPanel();
        var panel = host.Panel!;
        Until(() => panel.FocusedCard?.Id == original.Id && panel.VisibleCards.Any(c => c.Photo.Source != null),
            "resize samples displayed");
        Pump(380);
        var dpi = VisualTreeHelper.GetDpi(panel).DpiScaleX;
        var start = panel.RestingFrame;
        var screen = System.Windows.Forms.Screen.FromHandle(Native.Handle(panel));
        var max = HistoryWindow.ClampHeight(10000, screen.Bounds.Height / dpi);
        Check(panel.ResizeGrip.Cursor == Cursors.SizeNS && panel.InputHitTest(new Point(60, 1)) == panel.ResizeGrip &&
              panel.InputHitTest(new Point(60, 9)) == panel.ResizeGrip && panel.InputHitTest(new Point(60, 12)) != panel.ResizeGrip &&
              panel.InputHitTest(new Point(16, 4)) != panel.ResizeGrip, "top ten points resize outside rounded corners");
        Check(panel.CardLayout.Side == 222, "default 298 point panel");
        var noWrite = panel.HeightSave;
        panel.BeginResize(300, false);
        panel.ResizeAt(300, true);
        Check(panel.HeightSave == noWrite, "simple click never persists a height");
        var loaded = panel.VisibleCards.Single(v => v.Card.Kind == "image").Photo.Source;
        var names = panel.VisibleCards.Single(v => v.Card.Id == original.Id).Memberships;
        var firstName = (TextBlock)names.Children[1];
        panel.BeginResize(310, false);
        panel.ResizeAt(310 + 300 * dpi, false);
        Pump(90);
        Check(panel.HeightSave == noWrite && host.Windows.PanelHeight == 298, "no preference I/O during a drag");
        Check(panel.RestingFrame.Bottom == start.Bottom && panel.RestingFrame.X == start.X &&
              panel.RestingFrame.Width == start.Width && Math.Abs(panel.ActualHeight - 236) < 1 &&
              panel.CardLayout.Side == 160 && panel.FocusedCard?.Id == original.Id, "compact dimensions and fixed bottom");
        var photo = panel.VisibleCards.Single(v => v.Card.Kind == "image");
        Check(photo.Photo.Source == loaded && photo.Photo.Stretch == Stretch.UniformToFill &&
              photo.AppBadge.Width == 24 && Math.Abs(photo.ImageBox.ActualHeight - 160) < 2,
            "compact image covers the card without a second decode");
        Check(panel.VisibleCards.Single(v => v.Card.Kind == "color").ColorDetails.Visibility == Visibility.Collapsed,
            "compact color shows only hex value");
        Check(names.Children[1] == firstName && names.Children[^1].IsVisible &&
            panel.VisibleCards.All(c => c.Labels.Orientation == Orientation.Horizontal && c.AppBadge.Width == 24),
            "compact mode retains selected board names and also styles newly materialized cards");
        Picture(panel, "resize-compact");
        panel.ResizeAt(310 - 500 * dpi, false);
        Pump(90);
        Check(panel.RestingFrame.Bottom == start.Bottom && Math.Abs(panel.ActualHeight - max) < 1 &&
              photo.Photo.Stretch == Stretch.Uniform && photo.Photo.Source == loaded,
            "drag can cross both limits without moving bottom or reloading image");
        Check(names.Children[1] == firstName && !names.Children[^1].IsVisible, "reuse labels while revealing more names");
        Picture(panel, "resize-expanded");
        panel.ResizeAt(310 - 500 * dpi, true);
        Until(() => panel.HeightSave.IsCompletedSuccessfully && host.Windows.PanelHeight == max,
            "mouseup commits the clamped height");
        Check(WindowPreferences.Load(folder.Path).PanelHeight == max, "height persisted to appearance preferences");
        panel.Dismiss();
        host.ShowPanel();
        Until(() => panel.FocusedCard != null && Math.Abs(panel.ActualHeight - max) < 1, "reopen restores panel height");
        Pump(370);
        Click((Button)panel.Tabs.Children[0]);
        panel.SearchBox.Text = "测试内容";
        Until(() => panel.Deck.Items.Count == 32 && panel.SearchRow.Opacity == 1, "filtered history available");
        var focus = panel.Selection.Focus;
        panel.BeginResize(100, true);
        Until(() => panel.HeightSave.IsCompletedSuccessfully && panel.CardLayout.Side == 222 &&
            host.Windows.PanelHeight == 298, "double click resets default height");
        Check(panel.RestingFrame == start && panel.SearchBox.Text == "测试内容" && panel.Selection.Focus == focus &&
              panel.SearchRow.Opacity == 1, "double click preserves search query and selection");
        panel.Width = 820;
        Pump(100);
        var scroll = FindVisual<ScrollViewer>(panel.Deck, "CardScroll")!;
        var item = (Card)panel.Deck.Items[12];
        scroll.ScrollToHorizontalOffset(11 * panel.Stride);
        panel.Selection.Single(item.Id);
        Pump(180);
        void Resize(int side)
        {
            double delta = (side - panel.CardLayout.Side) * dpi;
            panel.BeginResize(480, false);
            panel.ResizeAt(480 - delta, false);
            panel.ResizeAt(480 - delta, true);
            Pump(140);
        }
        double Center(string id)
        {
            var face = panel.VisibleCards.First(v => v.Card.Id == id).CardFace;
            Check(Math.Abs(face.ActualWidth - panel.CardLayout.Side) < 1 &&
                  Math.Abs(face.ActualHeight - panel.CardLayout.Side) < 1, "square card face");
            return face.TranslatePoint(new(face.ActualWidth / 2, 0), scroll).X - scroll.ViewportWidth / 2;
        }
        foreach (var side in new[] { 160, 205, 207, 208, 247, 248, 287, 288, 320, 222 })
        {
            Resize(side);
            var dx = Center(item.Id);
            Console.WriteLine($"SIZE  {side}: center {dx:F2}, offset {scroll.HorizontalOffset:F2} of {scroll.ExtentWidth:F2}, expected {(12.5 * panel.Stride - scroll.ViewportWidth / 2):F2} of {32 * panel.Stride:F2}");
            Check(Math.Abs(dx) < 2 && panel.Selection.Focus == item.Id,
                $"visible selection remains centered at side {side} (offset {dx:0.00})");
        }
        panel.Selection.Single(((Card)panel.Deck.Items[0]).Id);
        Resize(288);
        Check(Math.Abs(Center(item.Id)) < 2 && panel.FocusedCard?.Id != item.Id, "browsing anchor wins over an offscreen selection");
        panel.BeginResize(480, false);
        var before = panel.CardLayout.Side;
        var unchanged = panel.HeightSave;
        foreach (var side in new[] { 246, 240, 223, 200, 182, 166, 161, 205, 226, 273, 287, 299, 320, 288 })
        {
            panel.ResizeAt(480 - (side - before) * dpi, false);
            Pump(18);
            Check(panel.HeightSave == unchanged, "continuous resize waits for release");
        }
        panel.ResizeAt(480 - (288 - before) * dpi, true);
        Pump(100);
        Check(Math.Abs(Center(item.Id)) < 2 && panel.HeightSave.IsCompletedSuccessfully &&
              host.Windows.PanelHeight == Math.Min(364, max), "continuous drag keeps the anchor through multiple tier changes");
        panel.BeginResize(300, false);
        panel.ResizeAt(300 + dpi * 20, false);
        panel.Dismiss();
        panel.ResizeAt(50, true);
        host.ShowPanel();
        Until(() => panel.FocusedCard != null && panel.CardLayout.Side == Math.Min(288, max - 76),
            "closing cancels drag without committing an intermediate size");
        panel.Dismiss();
        panel.Close();
        Console.WriteLine("PASS  resize tiers, pinned bottom, search, persistence, visible and offscreen scroll anchors");
    }
}
