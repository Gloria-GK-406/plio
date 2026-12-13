using System.Globalization;
using System.Text;
using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Paste;

internal partial class HistoryWindow
{
    private Button? batchDefault;
    private CancellationTokenSource? batchLifetime;

    private static Button BatchButton(string label, Action? action = null)
    {
        var button = Appearance.Tool(label, label, action);
        button.Height = 28;
        button.Margin = new(6, 0, 0, 0);
        button.Background = Appearance.Resource("Hover");
        button.Focusable = true;
        return button;
    }

    private CancellationToken OpenBatch(string title, FrameworkElement content, Button primary, Button cancel,
                                         Button? extra = null, TextBlock? message = null)
    {
        modal = true;
        batchLifetime = new();
        batchDefault = primary;
        primary.Background = Appearance.Resource("Primary");
        primary.Foreground = Appearance.Resource("OnAccent");
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        buttons.Children.Add(cancel);
        if (extra != null) buttons.Children.Add(extra);
        buttons.Children.Add(primary);
        var footer = new DockPanel { Margin = new(0, 12, 0, 0) };
        DockPanel.SetDock(buttons, Dock.Right);
        footer.Children.Add(buttons);
        if (message != null) footer.Children.Add(message);
        BatchDialog.Child = new StackPanel
        {
            Children =
            {
                new TextBlock { Text = title, FontSize = 14, FontWeight = FontWeights.SemiBold, Margin = new(0, 0, 0, 12) },
                content, footer
            }
        };
        BatchOverlay.Visibility = Visibility.Visible;
        BatchOverlay.Focus();
        EnterControl(BatchDialog, .96, 150);
        return batchLifetime.Token;
    }

    private void CloseBatch()
    {
        if (batchLifetime == null) return;
        batchLifetime.Cancel();
        batchLifetime.Dispose();
        batchLifetime = null;
        batchDefault = null;
        BatchOverlay.Visibility = Visibility.Collapsed;
        BatchDialog.Child = null;
        modal = false;
        RestorePanelFocus();
        ResumeRefresh();
    }

    private void ShowConfirmation(string title, string message, string action, Action confirm)
    {
        var ok = BatchButton(action, () =>
        {
            CloseBatch();
            confirm();
        });
        OpenBatch(title, new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, FontSize = 13 },
            ok, BatchButton("取消", CloseBatch));
        ok.Background = Appearance.Resource("Hover");
        ok.Foreground = Appearance.Resource("Danger");
        // Enter by itself must never turn a menu selection into a deletion.
        batchDefault = null;
    }

    private void ConfirmPanelClear() => ShowConfirmation("清空全部剪贴板历史？",
        "清空剪贴板历史后无法撤销。本次 Paste Stack 将同时结束。已固定到分组的内容不会被删除。",
        "清空全部历史", () => _ = Host.ClearAsync(_ => true, keepPanel: true));

    private void ShowBatchBoards(Card[] selected)
    {
        var changes = new Dictionary<string, bool>();
        var done = BatchButton("完成", () =>
        {
            CloseBatch();
            if (!Selection.Ids.SequenceEqual(selected.Select(c => c.Id))) return;
            ChangePins(selected, changes.Where(p => p.Value).Select(p => p.Key).ToArray(),
                changes.Where(p => !p.Value).Select(p => p.Key).ToArray());
        });
        done.IsEnabled = false;
        var rows = new UniformGrid { Columns = 3 };
        foreach (var group in Boards)
        {
            int count = selected.Count(c => c.PinboardIds.Contains(group.Id));
            var mark = new TextBlock { FontFamily = (FontFamily)FindResource("Symbols"), FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
            var button = BatchButton("");
            button.Margin = new(3, 4, 3, 4);
            button.Height = 30;
            button.Padding = new(8, 0, 8, 0);
            button.ToolTip = group.Name;
            AutomationProperties.SetName(button, "分组 " + group.Name);
            var dot = Appearance.Dot(group.Color, 10);
            var name = new TextBlock { Text = group.Name, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new(6, 0, 3, 0) };
            DockPanel.SetDock(mark, Dock.Right);
            button.Content = new DockPanel { Width = 91, Children = { dot, mark, name } };
            void Update()
            {
                var membership = changes.TryGetValue(group.Id, out var include) ? include ? selected.Length : 0 : count;
                bool all = membership == selected.Length;
                mark.Text = all ? "\uE73E" : membership == 0 ? "" : "\uE738";
                AutomationProperties.SetHelpText(button, all ? "全部加入" : membership == 0 ? "未加入" : "部分加入");
                button.Background = Appearance.Resource(all ? "PaleBlue" : "Hover");
                done.IsEnabled = changes.Count > 0;
            }
            button.Click += (_, _) =>
            {
                // A mixed group cycles through all, none and its original state.
                if (!changes.TryGetValue(group.Id, out var include)) changes[group.Id] = count != selected.Length;
                else if (include && count > 0) changes[group.Id] = false;
                else changes.Remove(group.Id);
                Update();
            };
            Update();
            rows.Children.Add(button);
        }
        var groups = new ScrollViewer
        {
            Content = rows, MaxHeight = 114, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        OpenBatch("批量分组", groups, done, BatchButton("取消", CloseBatch));
    }

    private async void ShowMergedPreview(string[] ids)
    {
        void Send(bool copy)
        {
            CloseBatch();
            if (Selection.Ids.SequenceEqual(ids)) Deliver(copy: copy);
        }
        var content = new TextBox
        {
            IsReadOnly = true, Text = "正在读取…", Height = 108, BorderThickness = new(0), Background = Brushes.Transparent,
            Foreground = Appearance.Resource("Ink"), TextWrapping = TextWrapping.Wrap, VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        var copy = BatchButton("复制", () => Send(true));
        var paste = BatchButton("粘贴", () => Send(false));
        copy.IsEnabled = paste.IsEnabled = false;
        var note = new TextBlock { FontSize = 11, Foreground = Appearance.Resource("Muted"), VerticalAlignment = VerticalAlignment.Center };
        var token = OpenBatch("合并预览", content, paste, BatchButton("关闭", CloseBatch), copy, note);
        try
        {
            var preview = await Task.Run(() => ReadMergedPreview(ids, token), token);
            if (token.IsCancellationRequested) return;
            content.Text = preview.Text;
            if (preview.Truncated) note.Text = "仅预览开头，复制和粘贴会保留全文";
            copy.IsEnabled = paste.IsEnabled = true;
        }
        catch (Exception) when (token.IsCancellationRequested) { }
        catch (Exception) { content.Text = "无法读取选中的卡片"; }
    }

    private (string Text, bool Truncated) ReadMergedPreview(string[] ids, CancellationToken token)
    {
        var result = new StringBuilder();
        var remaining = 16_384;
        foreach (var id in ids)
        {
            token.ThrowIfCancellationRequested();
            if (result.Length > 0)
            {
                if (remaining == 0) return (result.ToString(), true);
                result.AppendLine();
                remaining--;
            }
            var text = Host.Engine.Detail(id, omitRich: true).Text ?? throw new InvalidDataException();
            int end = 0;
            while (end < text.Length && remaining > 0)
            {
                end += StringInfo.GetNextTextElementLength(text.AsSpan(end));
                remaining--;
            }
            result.Append(text.AsSpan(0, end));
            if (end < text.Length) return (result.ToString(), true);
        }
        return (result.ToString(), false);
    }
}
