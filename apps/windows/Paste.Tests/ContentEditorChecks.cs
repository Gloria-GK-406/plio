using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Paste.Tests;

internal static partial class Program
{
    private static void EditorCorners(ContentEditor editor)
    {
        editor.UpdateLayout();
        var dpi = VisualTreeHelper.GetDpi(editor).DpiScaleX;
        int w = (int)Math.Round(editor.ActualWidth * dpi), h = (int)Math.Round(editor.ActualHeight * dpi);
        var bitmap = new RenderTargetBitmap(w, h, dpi * 96, dpi * 96, PixelFormats.Pbgra32);
        bitmap.Render(editor);
        var pixels = new byte[w * h * 4];
        bitmap.CopyPixels(pixels, w * 4, 0);
        bool Corners(int padding, bool visible)
        {
            var p = (int)Math.Round(padding * dpi);
            return new[] { p, w - 1 - p }.All(x =>
                new[] { p, h - 1 - p }.All(y => (pixels[(y * w + x) * 4 + 3] > 0) == visible));
        }

        Check(editor.AllowsTransparency && editor.EditorFace.CornerRadius == new CornerRadius(17) &&
              Corners(0, false) && Corners(3, false) && Corners(8, true),
            $"{editor.Title} draws all four rounded corners on a per-pixel transparent window");
    }

    private static void FormattingChecks()
    {
        var external = Encoding.ASCII.GetBytes(@"{\rtf1\ansi {\b Paste} draft}" + "\0");
        var decoded = StyledText.Decode("Paste draft", external);
        Check(decoded.Styles.SequenceEqual([new StyleSpan(0, 5, TextStyle.Bold)]), "RTF import keeps bold");
        Check(Task.Run(() => StyledText.Decode("Paste draft", external)).Result.Matches(decoded),
            "background RTF import agrees with STA");
        Check(StyledText.Decode("wrong plain text", external).Styles.Length == 0 &&
            StyledText.Decode("Paste draft", [0, 55, 19]).Styles.Length == 0, "never replace clipboard text with RTF");
        var source = "A\r\nB\rC\nD\u2029中文 👩‍💻\t{hello}\\e\u0301\r\n";
        var rich = new StyledText(source, [
            new(0, 1, TextStyle.Bold | TextStyle.Italic), new(3, 1, TextStyle.Underline | TextStyle.Strike),
            new(9, 2, TextStyle.Bold), new(12, 5, TextStyle.Italic)]);
        var payload = rich.Payload()!;
        Check(StyledText.Decode(source, payload).Matches(rich), "RTF restores exact original units after folded line endings");
        Check(!Encoding.ASCII.GetString(payload).Contains("colortbl") && new StyledText("abc", []).Payload() == null,
            "portable formatting excludes the current UI foreground and omits empty RTF");
        var paragraph = new Paragraph();
        rich.Render(paragraph.Inlines);
        Check(StyledText.Read(new FlowDocument(paragraph)).Matches(rich), "editable document preserves mixed line endings and styles");
        foreach (var ending in new[] { "\n", "\r\n", "\r" })
        {
            var prefix = new string('文', 768) + ending;
            var content = new StyledText(prefix + "结尾", [new(0, 3, TextStyle.Italic), new(prefix.Length, 2, TextStyle.Bold)]);
            var blocks = PreviewPane.FormattedBlocks(content).Cast<StyledBlock>().ToArray();
            var cell = new TextBlock();
            var tail = blocks[^1];
            content.Render(cell.Inlines, tail.Start, tail.Length);
            var run = cell.Inlines.OfType<Run>().Single();
            Check(blocks.Length == 2 && tail.Start == prefix.Length && run.Text == "结尾" && run.FontWeight == FontWeights.Bold,
                "preview style after a line ending exactly at the soft wrap boundary");
        }
    }

    private static void ContentEditorChecks()
    {
        FormattingChecks();
        EditorRoundTripChecks();
        using var folder = new Scratch();
        var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using var host = new DesktopHost(engine);
        var document = engine.Capture(Sample(engine, "file") with { Files = [folder.Path] }).Card!;
        var swatch = engine.Capture(Sample(engine, "#6982ED")).Card!;
        var image = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(340, 197) }).Card!;
        var link = engine.Capture(Sample(engine, "https://example.org/original")).Card!;
        var text = engine.Capture(Sample(engine, "文字草稿\r\n保留换行、标点和表情 👩‍💻")).Card!;
        var pin = engine.CreateBoard("原顺序", "blue", [link.Id, text.Id]);
        var newer = engine.Capture(Sample(engine, "另一个草稿")).Card!;
        var initialOrder = engine.Query(new()).Items.Select(c => c.Id).ToArray();
        var boardOrder = engine.Query(new(pin.Id)).Items.Select(c => c.Id).ToArray();
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 1320;
        Until(() => panel.VisibleCards.Any(c => c.Card.Id == image.Id), "editor sample cards ready");
        Pump(380);
        var clipboard = Native.GetClipboardSequenceNumber();

        ContentEditor Edit(Card target)
        {
            panel.Selection.Single(target.Id);
            panel.BeginContentEdit();
            Until(() => panel.Draft is { } d && (target.Kind == "link" ? !d.LinkField.IsReadOnly :
                target.Kind == "text" ? !d.TextField.IsReadOnly : ((Button)d.Tools.Children[0]).IsEnabled), "versioned draft loaded");
            return panel.Draft!;
        }
        void Save(ContentEditor editor)
        {
            Check(editor.SaveButton.IsEnabled, "changed draft allows save");
            editor.HandleShortcut(Key.S, ModifierKeys.Control);
            Until(() => panel.Draft == null || editor.Message.Text.Length != 0, "save answered");
            Check(panel.Draft == null, "editor closes on save: " + editor.Message.Text);
            Until(() => panel.PageLoad.IsCompletedSuccessfully, "edited page refreshed");
            Pump(60);
        }

        foreach (var item in new[] { document, swatch })
        {
            panel.Selection.Single(item.Id);
            panel.BeginContentEdit();
            Check(panel.Draft == null, "unsupported card cannot edit");
        }
        panel.Selection.All(panel.Deck.Items.OfType<Card>().ToArray());
        panel.BeginContentEdit();
        Check(panel.Draft == null, "multi-selection cannot edit");
        var editor = Edit(text);
        EditorCorners(editor);
        Console.WriteLine($"HUD   {editor.Title} {editor.ActualWidth}x{editor.ActualHeight} at {VisualTreeHelper.GetDpi(editor).DpiScaleX}, draft length={StyledText.Read(editor.TextField.Document).Text.Length}, expected length={text.PreviewText.Length}");
        Check(editor.Title == "编辑文本" && Math.Abs(editor.ActualWidth - 390) < 1 && Math.Abs(editor.ActualHeight - 283) < 1 &&
              editor.Tools.Children.Count == 4 && !editor.SaveButton.IsEnabled &&
              StyledText.Read(editor.TextField.Document).Text == text.PreviewText, "plain editor original state and HUD dimensions");
        Check(editor.TextField.CaretPosition.GetOffsetToPosition(
            editor.TextField.Document.ContentStart.GetInsertionPosition(LogicalDirection.Forward)) == 0,
            "text caret starts at first character");
        Click(panel.More);
        Check(panel.ActiveMenu == null, "clicking deck controls protects the draft");
        host.ShowPanel();
        Check(panel.Draft == editor && editor.IsVisible, "history shortcut protects draft");
        editor.TextField.SelectAll();
        editor.TextField.Selection.Text = "   ";
        Check(!editor.SaveButton.IsEnabled && editor.Message.Text == "内容不能为空", "empty text validation");
        editor.TextField.Undo();
        Check(!editor.SaveButton.IsEnabled, "undo to original disables save");
        editor.TextField.SelectAll();
        editor.HandleShortcut(Key.B, ModifierKeys.Control);
        Check(editor.SaveButton.IsEnabled, "format-only change enables save");
        editor.HandleShortcut(Key.I, ModifierKeys.Control);
        editor.HandleShortcut(Key.U, ModifierKeys.Control);
        Click((Button)editor.Tools.Children[3]);
        Check(StyledText.Read(editor.TextField.Document).Styles.First().Style ==
              (TextStyle.Bold | TextStyle.Italic | TextStyle.Underline | TextStyle.Strike), "four traits coexist");
        editor.HandleShortcut(Key.U, ModifierKeys.Control);
        Check(StyledText.Read(editor.TextField.Document).Styles.First().Style.HasFlag(TextStyle.Strike),
            "underline toggle preserves strike");
        Click((Button)editor.Tools.Children[3]);
        editor.HandleShortcut(Key.I, ModifierKeys.Control);
        Pump();
        Picture(editor, "edit-text");
        Save(editor);
        var saved = engine.Editable(text.Id);
        Check(saved.Version.Revision > 0 && saved.Detail.Text == text.PreviewText &&
              StyledText.Decode(saved.Detail).Styles.First().Style == TextStyle.Bold,
              "format-only save persisted and did not alter content");
        Until(() => panel.VisibleCards.Any(c => c.Card.Id == text.Id &&
            c.BodyText.Inlines.OfType<Run>().Any(r => r.FontWeight == FontWeights.Bold)), "card displays edited RTF");

        panel.Selection.Single(text.Id);
        KeyPress(panel, Key.Space);
        var preview = panel.OwnedWindows.OfType<PreviewWindow>().Single();
        Until(() => preview.Pane?.PreviewText?.Styles.Length > 0, "preview imports rich text");
        Pump(270);
        var frame = preview.Pane!.BubbleFrame;
        Click(FindVisual<Button>(preview, "EditContent")!);
        Until(() => panel.Draft?.TextField.IsReadOnly == false && !preview.IsVisible, "edit button replaces preview");
        editor = panel.Draft!;
        var dpi = VisualTreeHelper.GetDpi(editor).DpiScaleX;
        Check((frame.TopLeft - editor.PointToScreen(new())).Length <= 2 && Math.Abs(frame.Width - editor.ActualWidth * dpi) <= 1 &&
              Math.Abs(frame.Height - editor.ActualHeight * dpi) <= 1, "preview editor excludes pointer and shadow");
        Check(StyledText.Read(editor.TextField.Document).Styles[0].Style == TextStyle.Bold && !editor.SaveButton.IsEnabled,
            "reopening retains styles");
        Picture(editor, "edit-in-place");
        editor.TextField.SelectAll();
        editor.TextField.Selection.Text = "本周任务";
        Save(editor);
        Check(engine.Detail(text.Id).Text == "本周任务" && panel.FocusedCard?.Id == text.Id,
            "edited card keeps focus and updates full detail");

        editor = Edit(link);
        EditorCorners(editor);
        Picture(editor, "edit-link");
        Check(editor.Tools.Children.Count == 0 && editor.LinkField.CaretIndex == link.PreviewText.Length &&
              Math.Abs(editor.ActualHeight - 170) < 1, "link field starts at end without formatting controls");
        foreach (var value in new[] { "foo", "file:///tmp", "http:///empty", "https://example.org:65536/",
            "http://bad host/", "https://example.org/a\tb" })
        {
            editor.LinkField.Text = value;
            Check(!editor.SaveButton.IsEnabled && editor.Message.Text.Contains("http"), "invalid link: " + value);
        }
        Picture(editor, "edit-invalid-link");
        editor.LinkField.Text = " " + link.PreviewText + " ";
        Check(!editor.SaveButton.IsEnabled && editor.Message.Text == "", "unchanged trimmed link");
        editor.LinkField.Text = "  https://example.net/新页面?q=1  ";
        Save(editor);
        Check(engine.Detail(link.Id).Text == "https://example.net/新页面?q=1", "link persists only trimmed URL");
        editor = Edit(image);
        EditorCorners(editor);
        Check(editor.Tools.Children.Count == 2 && Math.Abs(editor.ActualWidth - 560) < 1 && Math.Abs(editor.ActualHeight - 380) < 1,
            "image toolbar and size");
        Click((Button)editor.Tools.Children[0]);
        Check(editor.SaveButton.IsEnabled && editor.Raster.LayoutTransform is RotateTransform { Angle: 270 },
            "left rotation stages a counterclockwise quarter");
        Click((Button)editor.Tools.Children[1]);
        Check(!editor.SaveButton.IsEnabled, "opposite rotations disable save");
        Click((Button)editor.Tools.Children[1]);
        Pump();
        Picture(editor, "edit-image");
        Save(editor);
        var rotated = engine.Detail(image.Id);
        Check(rotated.Width == 197 && rotated.Height == 340 && rotated.Path != null &&
              engine.Query(new()).Items.Single(c => c.Id == image.Id).ThumbnailPath != image.ThumbnailPath,
            "rotating a PNG updates dimensions and regenerates its thumbnail");
        Check(engine.Query(new()).Items.Select(c => c.Id).SequenceEqual(initialOrder) &&
              engine.Query(new(pin.Id)).Items.Select(c => c.Id).SequenceEqual(boardOrder),
            "all three edit types preserve history and pinboard order");
        Check(Native.GetClipboardSequenceNumber() == clipboard, "editing never writes to the system clipboard");

        using (var normal = ClipboardPayload.Prepare([saved.Detail], plain: false, drag: false))
        using (var plain = ClipboardPayload.Prepare([saved.Detail], plain: true, drag: false))
        {
            var formats = normal.Formats();
            Check(formats.ContainsKey(ClipboardFormats.Rtf) && !plain.Formats().ContainsKey(ClipboardFormats.Rtf) &&
                plain.Text == normal.Text, "edited text keeps regular RTF and separate plain representation");
            ClipboardFormats.Write(Native.Handle(panel), Native.GetClipboardSequenceNumber(), formats);
            AssertExternalPaste(text.PreviewText);
            var recipient = new RichTextBox();
            recipient.Paste();
            var received = StyledText.Read(recipient.Document);
            Check(received.Styles.First().Style == TextStyle.Bold && received.Text.Contains("文字草稿"),
                "ordinary Windows rich text control receives saved formatting");
        }
        editor = Edit(newer);
        WithModifier(editor, Key.LeftCtrl, Key.B);
        Check(!editor.SaveButton.IsEnabled && ((Button)editor.Tools.Children[0]).Foreground == Appearance.Resource("Primary"),
            "caret formatting affects typing only");
        WithModifier(editor, Key.LeftCtrl, Key.B);
        var mix = new DataObject();
        mix.SetData(DataFormats.UnicodeText, "粘贴纯文字");
        mix.SetData(DataFormats.Rtf, @"{\rtf1\ansi {\b RTF}}");
        Clipboard.SetDataObject(mix, true);
        editor.TextField.SelectAll();
        editor.TextField.Paste();
        var pasted = StyledText.Read(editor.TextField.Document);
        Check(pasted.Text == "粘贴纯文字" && pasted.Styles.Length == 0, "editor imports only plain representation");
        editor.TextField.SelectAll();
        editor.TextField.Copy();
        Check(Clipboard.ContainsData("com.paste.app.self-origin") && Clipboard.GetText() == pasted.Text,
            $"copy from editor skips recapture without losing text, origin {Clipboard.ContainsData("com.paste.app.self-origin")}, clipboard length {Clipboard.GetText().Length} vs {pasted.Text.Length}");
        SendMessageW(Native.Handle(editor), 0x010D, 0, 0);
        WithModifier(editor, Key.LeftCtrl, Key.S);
        KeyPress(editor, Key.Escape);
        Check(panel.Draft == editor && engine.Detail(newer.Id).Text == newer.PreviewText, "IME prevents save and cancel");
        SendMessageW(Native.Handle(editor), 0x010E, 0, 0);
        KeyPress(editor, Key.Escape);
        Check(panel.Draft == null, "escape after composition cancels");

        editor = Edit(text);
        editor.TextField.SelectAll();
        editor.TextField.Selection.Text = "保留草稿";
        engine.Edit(engine.Editable(text.Id).Version, "外部更改");
        Click(editor.SaveButton);
        Until(() => editor.Message.Text.Contains("已更改"), "edit conflict shown without dismissing draft");
        Check(editor.SaveButton.IsEnabled && StyledText.Read(editor.TextField.Document).Text == "保留草稿" &&
              engine.Detail(text.Id).Text == "外部更改",
            "stale save leaves both values intact");
        KeyPress(editor, Key.Escape);
        Check(panel.Draft == null && panel.IsPresented && !preview.IsVisible, "cancel returns directly to deck");
        editor = Edit(newer);
        editor.TextField.SelectAll();
        editor.TextField.Selection.Text = "外部更改";
        Click(editor.SaveButton);
        Until(() => editor.Message.Text.Contains("相同内容"), "duplicate keeps draft");
        Check(editor.SaveButton.IsEnabled, "failed save permits retry");
        Click(editor.CancelButton);
        var stack = new StackSession();
        stack.Add([text, image, text]);
        var tokens = stack.Entries.Select(e => e.Token).ToArray();
        stack.Remove(tokens[2]);
        var waiting = stack.Reserve();
        var pending = stack.Begin(false, false)!;
        stack.ApplyEdit(engine.Query(new()).Items.Single(c => c.Id == image.Id));
        Check(stack.Request == pending, "unrelated pending delivery survives edit");
        var updated = engine.Query(new()).Items.Single(c => c.Id == text.Id);
        stack.ApplyEdit(updated);
        stack.Complete(pending, DeliveryResult.Sent);
        Check(stack.Request == null && stack.Entries.Count == 3, "late delivery cannot remove a revised item");
        stack.Resolve(waiting, text);
        stack.Restore();
        Check(stack.Entries.Select(e => e.Token).SequenceEqual(tokens.Append(waiting)) &&
            stack.Entries.Count(e => e.Card == updated) == 3, "duplicate, undone and late-arriving entries get the saved contents");
        var copied = stack.Begin(true, true)!;
        stack.Complete(copied, DeliveryResult.Copied, "已复制");
        stack.ApplyEdit(updated with { ContentRevision = updated.ContentRevision + 1 });
        Check(!stack.Advance && stack.Notice == null, "edited batch cannot advance from an outdated clipboard copy");

        panel.Selection.Single(newer.Id);
        WithModifier(panel, Key.LeftCtrl, Key.E);
        Until(() => panel.Draft?.TextField.IsReadOnly == false, "Ctrl+E opens direct editor");
        editor = panel.Draft!;
        editor.TextField.SelectAll();
        editor.TextField.Selection.Text = "保留新截图的位置";
        var capture = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(130, 80) }).Card!;
        panel.Refresh(arrival: capture.Id);
        Until(() => panel.FocusedCard?.Id == capture.Id, "new screenshot takes selection while editing without closing draft");
        Save(editor);
        Check(panel.FocusedCard?.Id == capture.Id && engine.Detail(newer.Id).Text == "保留新截图的位置",
            "save targets original ID but does not steal the new capture's focus");
        editor = Edit(text);
        editor.TextField.SelectAll();
        editor.TextField.Selection.Text = "清空前的草稿";
        var clear = host.ClearAsync(_ => true);
        Until(() => clear.IsCompletedSuccessfully && panel.Deck.Items.Count == 0, "clear history while draft open");
        Check(panel.Draft == editor && panel.IsPresented, "clear leaves an unsaved draft accessible");
        Click(editor.SaveButton);
        Until(() => editor.Message.Text.Contains("更改或删除"), "clear invalidates a pinned card's previous revision");
        Check(engine.Detail(text.Id).Text == "外部更改", "conflict does not overwrite retained pin");
        Click(editor.CancelButton);
        panel.Dismiss();
        panel.Close();
        Console.WriteLine("PASS  text/RTF, links, rotation, in-place preview editor, conflicts and history ordering");
    }
}
