using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Interop;

namespace Paste;

internal partial class ContentEditor : Window
{
    private readonly HistoryWindow panel;
    private readonly Card card;
    private readonly CancellationTokenSource lifetime = new();
    private readonly bool link, image;
    private ContentVersion? version;
    private StyledText? original;
    private bool saving, composing, dismissing;
    private int quarters;
    private TextBoxBase Field => link ? LinkField : TextField;

    internal ContentEditor(HistoryWindow panel, Card card, PreviewPane? preview)
    {
        this.panel = panel;
        this.card = card;
        link = card.Kind == "link";
        image = card.Kind == "image";
        InitializeComponent();
        Owner = panel;
        Title = image ? "编辑图片" : link ? "编辑链接" : "编辑文本";
        if (image)
        {
            Width = 560;
            Height = 380;
            Picture.Visibility = Visibility.Visible;
            Body.SetResourceReference(Border.BackgroundProperty, "Checkerboard");
            Raster.Source = preview?.PreviewBitmap;
            AddTool(Appearance.Glyph("rotateLeft", 17, null), "向左旋转 90°", () => Rotate(3));
            AddTool(Appearance.Glyph("rotateRight", 17, null), "向右旋转 90°", () => Rotate(1));
        }
        else
        {
            if (link) Height = 170;
            else
            {
                AddFormats();
                // WPF also has built-in list commands. These introduce
                // non-paragraph blocks which the four-trait editor cannot save.
                CommandManager.AddPreviewExecutedHandler(TextField, (_, e) =>
                {
                    if (e.Command == EditingCommands.ToggleBullets || e.Command == EditingCommands.ToggleNumbering)
                        e.Handled = true;
                });
            }
            Field.Visibility = Visibility.Visible;
            if (preview != null) Display(preview.PreviewText ?? new StyledText(card.PreviewText, []));
            DataObject.AddPastingHandler(Field, (_, e) =>
            {
                if (!e.DataObject.GetDataPresent(DataFormats.UnicodeText)) e.CancelCommand();
                else e.FormatToApply = DataFormats.UnicodeText;
            });
            DataObject.AddCopyingHandler(Field, MarkCopy);
            TextCompositionManager.AddPreviewTextInputStartHandler(Field, (_, _) => composing = true);
            TextCompositionManager.AddPreviewTextInputHandler(Field, (_, _) => composing = false);
            Field.LostKeyboardFocus += (_, _) => composing = false;
        }
        SourceInitialized += (_, _) =>
        {
            Native.ConfigureOverlay(this, false);
            RefreshAppearance();
            HwndSource.FromHwnd(Native.Handle(this))?.AddHook(ObserveComposition);
        };
        Closing += (_, e) => e.Cancel = saving && !dismissing;
        Closed += (_, _) =>
        {
            lifetime.Cancel();
            lifetime.Dispose();
        };
    }

    private void MarkCopy(object sender, DataObjectCopyingEventArgs e)
    {
        ClipboardFormats.MarkOrigin(sender, e);
        if (link) return;
        // WPF's SelectAll includes the document's implicit final paragraph
        // separator. Exclude only that marker, preserving real trailing lines.
        var end = TextField.Document.ContentEnd.GetInsertionPosition(LogicalDirection.Backward);
        var selection = TextField.Selection;
        if (selection.End.CompareTo(end) <= 0) return;
        var text = new TextRange(selection.Start, end).Text;
        e.DataObject.SetData(DataFormats.UnicodeText, text);
        e.DataObject.SetData(DataFormats.Text, text);
    }

    private void AddTool(UIElement icon, string title, Action clicked)
    {
        var tool = Appearance.Tool("", title, clicked);
        tool.Content = icon;
        tool.Padding = new(0);
        tool.MinWidth = tool.Width = 33;
        tool.Height = 27;
        tool.Margin = new(3, 0, 3, 0);
        tool.IsEnabled = false;
        Tools.Children.Add(tool);
    }

    private void ClipBody(object sender, SizeChangedEventArgs e) =>
        ((Border)sender).Clip = new RectangleGeometry(new Rect(e.NewSize), 9, 9);

    private void MoveWindow(object sender, MouseButtonEventArgs e)
    {
        if (e.LeftButton == MouseButtonState.Pressed) DragMove();
    }

    internal void RefreshAppearance()
    {
        // Desktop Acrylic paints outside our 17-DIP outline even with a
        // matching HWND region. Like the preview, let the rounded surface
        // own every pixel, including the transparent corners.
        EditorFace.SetResourceReference(Border.BackgroundProperty,
            Appearance.SupportsAcrylic && panel.Host.Windows.Acrylic > 0 ? "Popover" : "Base");
        Appearance.Protect(this, panel.Host.Settings.ShowDuringScreenSharing);
    }

    internal void Present(Rect? frame)
    {
        var screen = Forms.Screen.FromHandle(Native.Handle(panel)).WorkingArea;
        var dpi = VisualTreeHelper.GetDpi(panel).DpiScaleX;
        if (frame is { } bubble)
        {
            Native.Position(this, screen, dpi, bubble.Width / dpi, bubble.Height / dpi,
                Math.Round(bubble.Y), Math.Round(bubble.X));
        }
        else
        {
            var center = panel.PointToScreen(new(panel.ActualWidth / 2, 0));
            var inset = (int)Math.Round(12 * dpi);
            var area = System.Drawing.Rectangle.Inflate(screen, -inset, -inset);
            Native.Position(this, area, dpi, Width, Height,
                Math.Round(center.Y - Height * dpi - inset), Math.Round(center.X - Width * dpi / 2));
        }
        Show();
        Activate();
        FocusContent();
        LoadContent(lifetime.Token);
    }

    internal void FocusContent()
    {
        if (!image) Field.Focus();
    }

    internal void Dismiss()
    {
        dismissing = true;
        Close();
    }

    private async void LoadContent(CancellationToken token)
    {
        try
        {
            var engine = panel.Host.Engine;
            var draft = await Task.Run(() => engine.Editable(card.Id), token);
            token.ThrowIfCancellationRequested();
            if (image)
            {
                var bitmap = await ImageDraft.LoadAsync(engine, draft.Detail, token);
                token.ThrowIfCancellationRequested();
                Raster.Source = bitmap.Source;
                FrameNotice.Visibility = bitmap.Multiple ? Visibility.Visible : Visibility.Collapsed;
            }
            else
            {
                var text = await Task.Run(() => StyledText.Decode(draft.Detail), token);
                token.ThrowIfCancellationRequested();
                if (original == null || !original.Matches(text)) Display(text);
                Field.IsUndoEnabled = true;
                if (link) LinkField.CaretIndex = LinkField.Text.Length;
                else TextField.CaretPosition = TextField.Document.ContentStart.GetInsertionPosition(LogicalDirection.Forward);
            }
            version = draft.Version;
            SetSaving(false);
            if (IsActive) FocusContent();
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (token.IsCancellationRequested) return;
            if (error.Message == "item not found") panel.Refresh();
            ShowMessage("无法读取该条记录，请取消后重试");
        }
    }

    private void Display(StyledText text)
    {
        original = text;
        if (link) LinkField.Text = text.Text;
        else
        {
            var paragraph = new Paragraph { Margin = new(0) };
            text.Render(paragraph.Inlines);
            TextField.Document = new FlowDocument(paragraph) { PagePadding = new(0) };
        }
    }

    private nint ObserveComposition(nint hwnd, int msg, nint w, nint l, ref bool handled)
    {
        if (msg == 0x010D) composing = true;
        if (msg == 0x010E) composing = false;
        return 0;
    }

    private void EditorKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.ImeProcessed || composing) return;
        e.Handled = HandleShortcut(e.Key, Keyboard.Modifiers);
    }

    internal bool HandleShortcut(Key key, ModifierKeys modifiers)
    {
        if (composing) return false;
        if (key == Key.Escape) { Cancel(); return true; }
        if (!image && modifiers == (ModifierKeys.Control | ModifierKeys.Shift) && key == Key.Z)
        {
            if (Field.CanRedo && !Field.IsReadOnly) Field.Redo();
            return true;
        }
        if (modifiers != ModifierKeys.Control) return false;
        if (key == Key.S) { Save(); return true; }
        if (image) return false;
        switch (key)
        {
            case Key.E: FocusContent(); break;
            case Key.B: Toggle(TextStyle.Bold); break;
            case Key.I: Toggle(TextStyle.Italic); break;
            case Key.U: Toggle(TextStyle.Underline); break;
            default: return false;
        }
        return true;
    }

    private void Rotate(int delta)
    {
        if (version == null || saving) return;
        quarters = (quarters + delta) % 4;
        Raster.LayoutTransform = new RotateTransform(90 * quarters);
        ShowMessage("");
        SaveButton.IsEnabled = quarters != 0;
    }

    private void ShowMessage(string value)
    {
        Message.Text = value;
        Message.Visibility = value.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    internal static bool ValidLink(string text)
    {
        int scheme = text.IndexOf("://", StringComparison.Ordinal);
        return scheme > 0 && text.Length > scheme + 3 && text[scheme + 3] is not ('/' or '\\') &&
            !text.Any(c => char.IsWhiteSpace(c) || char.IsControl(c)) &&
            Uri.TryCreate(text, UriKind.Absolute, out var url) && url.Scheme is "http" or "https" &&
            url.Host.Length > 0 && url.Port is >= 0 and <= 65535;
    }

    private void TextChanged(object sender, TextChangedEventArgs e)
    {
        if (saving || version == null || original == null) return;
        var content = link ? new StyledText(LinkField.Text, []) : StyledText.Read(TextField.Document);
        var text = content.Text.Trim();
        var error = text.Length == 0 ? "内容不能为空" :
            link && !ValidLink(text) ? "请输入完整的 http 或 https 网址" : "";
        ShowMessage(error);
        SaveButton.IsEnabled = error.Length == 0 &&
            (link ? text != original.Text.Trim() : !content.Matches(original));
        UpdateFormats();
    }

    private void SetSaving(bool value)
    {
        saving = value;
        CancelButton.IsEnabled = !value;
        SaveButton.IsEnabled = false;
        Field.IsReadOnly = value;
        foreach (Button button in Tools.Children) button.IsEnabled = !value;
        UpdateFormats();
    }

    private void CancelClicked(object sender, RoutedEventArgs e) => Cancel();
    private void SaveClicked(object sender, RoutedEventArgs e) => Save();
    private void Cancel()
    {
        if (!saving) Dismiss();
    }

    private async void Save()
    {
        if (!SaveButton.IsEnabled || composing || version is not { } revision) return;
        SetSaving(true);
        var engine = panel.Host.Engine;
        var token = lifetime.Token;
        try
        {
            var content = link ? new StyledText(LinkField.Text, []) :
                image ? null : StyledText.Read(TextField.Document);
            var saved = await Task.Run(() => content == null ? engine.Rotate(revision, quarters) :
                engine.Edit(revision, content.Text, content.Payload()));
            if (!token.IsCancellationRequested) panel.CompleteEdit(this, saved);
        }
        catch (Exception error)
        {
            if (token.IsCancellationRequested) return;
            if (error.Message is "content changed or removed" or "item not found") panel.Refresh();
            SetSaving(false);
            SaveButton.IsEnabled = true;
            ShowMessage(error switch
            {
                InvalidDataException => "含有无法无损保存的字符，请检查正文",
                { Message: "content changed or removed" or "item not found" } => "卡片已更改或删除，请重新打开",
                { Message: "content already exists" } => "已有相同内容的卡片",
                { Message: "content exceeds item size limit" } => "内容超出单条记录大小限制",
                _ when error.Message.StartsWith("invalid input", StringComparison.Ordinal) => "请检查内容或网址",
                _ => "未能保存更改，请重试"
            });
            FocusContent();
        }
    }
}
