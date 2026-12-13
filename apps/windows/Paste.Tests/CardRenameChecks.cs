using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Paste.Tests;

internal static partial class Program
{
    private static void CardRenameChecks()
    {
        using var folder = new Scratch();
        var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using var host = new DesktopHost(engine);
        for (int i = 0; i < 20; i++) engine.Capture(Sample(engine, $"项目 {i}"));
        var text = engine.Capture(Sample(engine, "周五下午三点，一起检查新版的显示效果。")).Card!;
        var image = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(600, 400) }).Card!;
        engine.Rename(image.Id, "测试");
        var order = engine.Query(new()).Items.Select(i => i.Id).ToArray();
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 830;
        CardView? View(string id) => panel.VisibleCards.FirstOrDefault(v => v.DataContext is Card c && c.Id == id);
        Until(() => View(image.Id)?.Photo.Source != null && View(text.Id) != null, "rename samples loaded");
        Pump(380);
        var clipboard = Native.GetClipboardSequenceNumber();
        TextBox Editor(string id)
        {
            Until(() => panel.Editing && View(id)?.Labels.Children.OfType<TextBox>().SingleOrDefault() is
                { IsKeyboardFocused: true }, "title field in the selected card");
            var view = View(id)!;
            var box = view.Labels.Children.OfType<TextBox>().Single();
            Check(!panel.Editor.IsVisible && !view.CardTitle.IsVisible && panel.Draft == null &&
                box.Text == view.Card.Title && box.SelectedText == box.Text &&
                box.FontSize == view.CardTitle.FontSize && box.FontWeight == view.CardTitle.FontWeight,
                "the visible title is selected in place with the same typography");
            return box;
        }
        var previous = View(image.Id)!;
        Point Position(FrameworkElement child) => child.TranslatePoint(new(), previous.CardFace);
        var title = Position(previous.CardTitle);
        var timestamp = Position(previous.TimeText);
        var badge = Position(previous.AppBadge);
        var photo = previous.Photo.Source;
        Picture(panel, "rename-before");
        MousePress(previous.BodyArea, MouseButton.Right);
        Until(() => panel.ActiveMenu?.IsOpen == true, "right click the image");
        var rename = Command(panel.ActiveMenu!, "重命名…");
        Check(rename.InputGestureText == "F2", "rename shortcut");
        MenuKey(rename, Key.Enter);
        var field = Editor(image.Id);
        Picture(panel, "rename-image");
        if (!SystemParameters.HighContrast)
        {
            var bitmap = new RenderTargetBitmap((int)Math.Ceiling(field.ActualWidth * 1.5),
                (int)Math.Ceiling(field.ActualHeight * 1.5), 144, 144, PixelFormats.Pbgra32);
            bitmap.Render(field);
            var pixels = new uint[bitmap.PixelWidth * bitmap.PixelHeight];
            bitmap.CopyPixels(pixels, bitmap.PixelWidth * 4, 0);
            Check(pixels.Contains(0xFF3B6194u) && pixels.Contains(0xFFFFFFFFu),
                "the blue selection paints behind the white glyphs");
        }
        var caret = field.TranslatePoint(field.GetRectFromCharacterIndex(0).TopLeft, previous.CardFace);
        Check((title - caret).Length <= 1.5 && timestamp == Position(previous.TimeText) && badge == Position(previous.AppBadge)
            && previous.Photo.Source == photo && panel.TabScroll.IsVisible, "title, timestamp, icon and image stay in place");
        MousePress(field);
        Check(panel.Editing, "press inside the inline title does not finish the edit");
        field.Text = "临时草稿";
        SendMessageW(Native.Handle(panel), 0x010D, 0, 0);
        KeyPress(panel, Key.Enter);
        KeyPress(panel, Key.Escape);
        Check(panel.Editing, "candidate keys stay with IME");
        SendMessageW(Native.Handle(panel), 0x010E, 0, 0);
        KeyPress(panel, Key.Escape);
        Check(!panel.Editing && previous.CardTitle.IsVisible && previous.CardTitle.Text == "测试" &&
            engine.Query(new()).Items[0].CustomTitle == "测试", "Escape restores original title");
        RaiseKey(panel, Key.F2);
        Check(Keyboard.FocusedElement is TextBox { SelectedText: "测试" } ready && ready.Parent == previous.Labels,
            "visible card accepts input immediately after F2");
        field = Editor(image.Id);
        field.Text = "  图片新标题  ";
        KeyPress(panel, Key.Enter);
        Until(() => !panel.Editing && View(image.Id)?.Card.CustomTitle == "图片新标题", "Return saves trimmed title");
        Check(panel.IsPresented && panel.FocusedCard?.Id == image.Id && engine.Query(new()).Items.Select(c => c.Id).SequenceEqual(order),
            "rename keeps focus and order without pasting");
        KeyPress(panel, Key.F2);
        field = Editor(image.Id);
        field.Clear();
        MousePress(View(image.Id)!.BodyArea);
        Until(() => !panel.Editing && View(image.Id)?.CardTitle.Text == "图片", "blank restores kind on click away");
        MousePress(View(text.Id)!);
        KeyPress(panel, Key.F2);
        field = Editor(text.Id);
        Check(field.SelectedText == "文本", "default label can be replaced directly");
        KeyPress(panel, Key.Enter);
        Until(() => !panel.Editing && panel.PageLoad.IsCompletedSuccessfully, "unchanged default returned");
        Check(View(text.Id)!.Card.CustomTitle == null, "accepting an untouched default leaves it automatic");
        WithModifier(panel, Key.LeftCtrl, Key.F);
        panel.SearchBox.Text = "周五";
        Until(() => panel.Deck.Items.Count == 1 && View(text.Id) != null, "rename in search");
        MousePress(View(text.Id)!);
        KeyPress(panel, Key.F2);
        field = Editor(text.Id);
        field.Text = "会议 记录";
        KeyPress(panel, Key.Space);
        Check(panel.SearchBox.Text == "周五" && panel.SearchRow.Opacity == 1 && !panel.OwnedWindows.OfType<PreviewWindow>().Any(p => p.IsVisible),
            "inline edit keeps search visible and takes precedence over preview");
        panel.Refresh();
        Check(panel.Editing && field.Text == "会议 记录", "refresh defers during rename");
        MousePress(panel.PanelBody);
        Until(() => !panel.Editing && View(text.Id)?.Card.CustomTitle == "会议 记录", "click on empty space saves");
        Check(panel.PanelBody.IsKeyboardFocused && panel.SearchBox.Text == "周五" &&
            engine.Detail(text.Id).Text == text.PreviewText, "editing a title preserves the query, focus and body");
        KeyPress(panel, Key.Escape);
        Until(() => panel.TabScroll.IsVisible && panel.Deck.Items.Count == order.Length, "back to the full list");
        var scroll = FindVisual<ScrollViewer>(panel.Deck, "CardScroll")!;
        panel.Selection.Single(image.Id);
        scroll.ScrollToRightEnd();
        Until(() => View(image.Id) == null, "selected card is virtualized");
        KeyPress(panel, Key.F2);
        field = Editor(image.Id);
        Check(scroll.HorizontalOffset < 2, "F2 reveals an offscreen selection");
        KeyPress(panel, Key.Escape);
        panel.BeginResize(200, false);
        panel.ResizeAt(800, false);
        panel.ResizeAt(800, true);
        Until(() => panel.CardLayout.Compact && panel.HeightSave.IsCompletedSuccessfully, "compact header");
        Pump();
        previous = View(image.Id)!;
        timestamp = Position(previous.TimeText);
        KeyPress(panel, Key.F2);
        field = Editor(image.Id);
        field.Text = new string('长', 120);
        field.CaretIndex = field.Text.Length;
        Pump();
        Picture(panel, "rename-compact");
        Check(timestamp == Position(previous.TimeText) && field.HorizontalOffset > 0,
            "long titles scroll inside the compact header without displacing the time");
        panel.Dismiss();
        host.ShowPanel();
        panel.Width = 830;
        Until(() => View(image.Id)?.CardTitle.IsVisible == true, "reopening restores the title");
        Check(!panel.Editing && View(image.Id)!.Card.CustomTitle == null && Native.GetClipboardSequenceNumber() == clipboard,
            "dismissal discards the pending rename without touching clipboard");
        KeyPress(panel, Key.F2);
        field = Editor(image.Id);
        field.Copy();
        Check(Clipboard.ContainsData("com.paste.app.self-origin") && Clipboard.GetText() == "图片",
            "copying the title skips recapture");
        field.Text = "第二次编辑";
        KeyPress(panel, Key.Tab);
        Until(() => !panel.Editing && View(image.Id)?.Card.CustomTitle == "第二次编辑", "Tab accepts a title");
        KeyPress(panel, Key.F2);
        field = Editor(image.Id);
        field.Text = "不要移到别的卡片";
        panel.PanelBody.Focus();
        scroll.ScrollToRightEnd();
        Until(() => !panel.Editing && View(image.Id) == null, "recycling the edited card ends the draft");
        Check(panel.VisibleCards.All(v => v.CardTitle.IsVisible && !v.Labels.Children.OfType<TextBox>().Any()) &&
            engine.Query(new()).Items[0].CustomTitle == "第二次编辑", "recycled cards cannot inherit a title field");
        panel.Dismiss();
        panel.Close();
        Console.WriteLine("PASS  direct title rename, IME, default labels, filtered and virtualized cards");
    }
}
