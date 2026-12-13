using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Paste.Tests;

internal static partial class Program
{
    private static void EditorRoundTripChecks()
    {
        // Same red cover / green first frame / blue second frame as RotationColorTests on macOS.
        var apng = Convert.FromBase64String("""
            iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAYAAAB/qH1jAAAACGFjVEwAAAACAAAAAPONk3AAAAASSURB
            VHicY/nPwABECMDEgAYAP40CBeIXWzMAAAAaZmNUTAAAAAAAAAAEAAAAAgAAAAAAAAAAAAEAHgAAbqfc
            vwAAABZmZEFUAAAAAXicY2H4D4RIgIkBDQAAPo4CBRg+Z9sAAAAaZmNUTAAAAAIAAAAEAAAAAgAAAAAA
            AAAAAAEAHgAAgzEPVgAAABdmZEFUAAAAA3icY2Fg+P+fAQkwMaABAD2PAgVF1JpUAAAAAElFTkSuQmCC
            """);
        static uint Pixel(BitmapSource bitmap, int x = 0, int y = 0)
        {
            var value = new uint[1];
            new FormatConvertedBitmap(bitmap, PixelFormats.Bgra32, null, 0)
                .CopyPixels(new Int32Rect(x, y, 1, 1), value, 4, 0);
            return value[0];
        }
        using var folder = new Scratch();
        var original = "Paste 示例\r\n第一行\r第二行\n第三行\u2029👩‍💻 " + string.Concat(Enumerable.Repeat("长文本 ", 1200)) + "uniquetail";
        var next = original + " finished";
        string id, rotatedId;
        var sequence = Native.GetClipboardSequenceNumber();
        var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using (var host = new DesktopHost(engine))
        {
            var pixels = new uint[720 * 360];
            pixels[0] = 0xFFFF0000;
            pixels[719] = 0xFF00FF00;
            pixels[^1] = 0x80FFFF00;
            var png = Images.Encode(BitmapSource.Create(720, 360, 96, 96, PixelFormats.Bgra32, null, pixels, 720 * 4),
                new PngBitmapEncoder());
            rotatedId = engine.Capture(Sample(engine, "") with { Data = png }).Card!.Id;
            var animated = engine.Capture(Sample(engine, "") with { Data = apng }).Card!;
            var item = engine.Capture(Sample(engine, original)).Card!;
            id = item.Id;
            engine.Rename(id, "手动标题");
            var link = engine.Capture(Sample(engine, "https://example.org/?key=value#fragment")).Card!;
            for (int i = 0; i < 14; i++) engine.Capture(Sample(engine, "前面的卡片 " + i));
            host.ShowPanel();
            var panel = host.Panel!;
            panel.Width = 960;
            Until(() => panel.Deck.Items.Count == 18 && panel.VisibleCards.Count != 0, "long history available");
            Pump(350);
            var scroll = FindVisual<ScrollViewer>(panel.Deck, "CardScroll")!;
            scroll.ScrollToRightEnd();
            Until(() => panel.VisibleCards.Any(c => c.Card.Id == rotatedId), "last card visible");
            Pump(200);
            var offset = scroll.HorizontalOffset;
            ContentEditor FromPreview(string target)
            {
                panel.Selection.Single(target);
                KeyPress(panel, Key.Space);
                var popup = panel.OwnedWindows.OfType<PreviewWindow>().Single();
                Until(() => popup.Pane is { } pane && (pane.PreviewText != null || pane.PreviewBitmap != null),
                    "popup rendered current selection");
                Pump(280);
                var frame = popup.Pane!.BubbleFrame;
                WithModifier(panel, Key.LeftCtrl, Key.E);
                Until(() => panel.Draft is { } d && (d.LinkField.IsVisible ? !d.LinkField.IsReadOnly :
                    ((Button)d.Tools.Children[0]).IsEnabled), "Ctrl+E activates draft from preview");
                var editor = panel.Draft!;
                EditorCorners(editor);
                var dpi = VisualTreeHelper.GetDpi(editor).DpiScaleX;
                Check(!popup.IsVisible && (frame.TopLeft - editor.PointToScreen(new())).Length < 2 &&
                    Math.Abs(frame.Width - editor.ActualWidth * dpi) < 1.1 && Math.Abs(frame.Height - editor.ActualHeight * dpi) < 1.1,
                    "editing replaces the same bubble in a scrolled deck");
                return editor;
            }
            void Commit(ContentEditor draft, string target)
            {
                Click(draft.SaveButton);
                Until(() => panel.Draft == null || draft.Message.Text.Length > 0, "commit answered");
                Check(panel.Draft == null, "commit succeeded: " + draft.Message.Text);
                Until(() => panel.PageLoad.IsCompletedSuccessfully, "commit page reloaded");
                Pump(120);
                Check(panel.Selection.Focus == target && Math.Abs(scroll.HorizontalOffset - offset) < 1 &&
                    panel.OwnedWindows.OfType<PreviewWindow>().All(p => !p.IsVisible), "save preserves selection and scroll position");
            }
            var draft = FromPreview(id);
            var field = draft.TextField;
            Check(StyledText.Read(field.Document).Text == original, "editor loads beyond 512 characters");
            field.ScrollToEnd();
            Pump();
            Check(field.VerticalOffset > 0, "long text remains scrollable");
            field.CaretPosition = field.Document.ContentEnd.GetInsertionPosition(LogicalDirection.Backward);
            field.Selection.Text = " finished";
            field.ScrollToHome();
            var start = field.Document.ContentStart.GetInsertionPosition(LogicalDirection.Forward);
            field.Selection.Select(start, start.GetPositionAtOffset(5)!);
            WithModifier(draft, Key.LeftCtrl, Key.B);
            Check(field.Selection.Text == "Paste", "formatting preserves partial selection");
            var snapshot = StyledText.Read(field.Document);
            Check(snapshot.Text == next && snapshot.Styles.SequenceEqual([new StyleSpan(0, 5, TextStyle.Bold)]),
                "format only first five UTF-16 units in original long mixed paragraphs");
            var appearance = host.SaveWindowsAsync(host.Windows with { Theme = "light" });
            Until(() => appearance.IsCompletedSuccessfully && !Appearance.Dark, "light theme with draft open");
            Pump();
            EditorCorners(draft);
            Check(StyledText.Read(field.Document).Matches(snapshot) && field.Foreground == Appearance.Resource("Ink"),
                "adaptive editor ink is independent of stored formatting");
            Picture(draft, "edit-long-light");
            Commit(draft, id);
            var hit = engine.Query(new(Searching: true, Query: "finished")).Items.Single();
            Check(hit.Id == id && hit.CustomTitle == "手动标题" && hit.CreatedAt == item.CreatedAt && hit.UpdatedAt == item.UpdatedAt &&
                hit.SourceAppId == item.SourceAppId, "tail indexed, original timestamps, source and name retained");
            draft = FromPreview(id);
            Check(StyledText.Read(draft.TextField.Document).Matches(snapshot), "rendered RTF survives reopening");
            draft.TextField.SelectAll();
            WithModifier(draft, Key.LeftCtrl, Key.U);
            Commit(draft, id);
            draft = FromPreview(link.Id);
            draft.LinkField.Text = "https://example.net/a?site=new#section";
            Commit(draft, link.Id);
            Check(engine.Query(new(Searching: true, Query: "fragment")).Items.Length == 0 &&
                engine.Query(new(Searching: true, Query: "section")).Items.Single().Id == link.Id, "URL search metadata replaced");
            draft = FromPreview(animated.Id);
            Check(draft.FrameNotice.IsVisible && Pixel((BitmapSource)draft.Raster.Source) == 0xFF00FF00,
                "APNG editor shows first animation frame rather than cover and explains conversion");
            Click((Button)draft.Tools.Children[0]);
            Commit(draft, animated.Id);
            var still = engine.Detail(animated.Id);
            Check(still.Width == 2 && still.Height == 4 && Pixel(Images.Decode(File.ReadAllBytes(still.Path!))) == 0xFF00FF00,
                "saved APNG matches the displayed frame");
            draft = FromPreview(rotatedId);
            for (int i = 0; i < 4; i++) Click((Button)draft.Tools.Children[1]);
            Check(!draft.SaveButton.IsEnabled && !draft.FrameNotice.IsVisible, "full turn returns to unmodified PNG");
            Click((Button)draft.Tools.Children[1]);
            Commit(draft, rotatedId);
            var editedImage = engine.Detail(rotatedId);
            var bytes = File.ReadAllBytes(editedImage.Path!);
            var result = Images.Decode(bytes);
            Check(result.PixelWidth == 360 && result.PixelHeight == 720 && Pixel(result, 359, 0) == 0xFFFF0000 &&
                Pixel(result, 0, 719) == 0x80FFFF00 && Pixel(result, 1, 1) == 0, "clockwise rotation preserves alpha and corners");
            using var drag = ClipboardPayload.Prepare([editedImage], false, true);
            var copy = drag.Paths.Single();
            Check(!copy.StartsWith(folder.Path, StringComparison.OrdinalIgnoreCase) && Path.GetExtension(copy) == ".png" &&
                File.ReadAllBytes(copy).SequenceEqual(bytes), "external drag gets independent rotated PNG outside store");
            Check(Native.GetClipboardSequenceNumber() == sequence, "editor round trips never overwrite clipboard");
            panel.Dismiss();
            panel.Close();
        }
        using var restarted = new Engine(folder.Path);
        var stored = StyledText.Decode(restarted.Detail(id));
        Check(stored.Text == next && stored.Styles[0].Style == (TextStyle.Bold | TextStyle.Underline) &&
            stored.Styles[^1].Style == TextStyle.Underline, "after restart mixed endings and layered formatting survive");
        Check(restarted.Detail(rotatedId) is { Width: 360, Height: 720 }, "image saved across restarts");
        Console.WriteLine("PASS  scrolled preview editing, mixed line endings, persistence, APNG, alpha and drag export");
    }
}
