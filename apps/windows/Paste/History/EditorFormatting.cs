using System.Windows.Documents;

namespace Paste;

internal partial class ContentEditor
{
    private static readonly (TextStyle Trait, string Icon, string Hint)[] Formats =
    [
        (TextStyle.Bold, "B", "粗体  Ctrl+B"),
        (TextStyle.Italic, "I", "斜体  Ctrl+I"),
        (TextStyle.Underline, "U", "下划线  Ctrl+U"),
        (TextStyle.Strike, "S", "删除线")
    ];

    private void AddFormats()
    {
        foreach (var (style, label, hint) in Formats)
        {
            var icon = new TextBlock
            {
                Text = label, FontSize = 15,
                FontWeight = style == TextStyle.Bold ? FontWeights.ExtraBold : FontWeights.Medium,
                FontStyle = style == TextStyle.Italic ? FontStyles.Italic : FontStyles.Normal,
                TextDecorations = StyledText.Lines(style)
            };
            AddTool(icon, hint, () => Toggle(style));
        }
    }

    private void SelectionChanged(object sender, RoutedEventArgs e) => UpdateFormats();

    private static TextStyle StylesOf(TextRange range) =>
        StyledText.Traits(range.GetPropertyValue(TextElement.FontWeightProperty),
            range.GetPropertyValue(TextElement.FontStyleProperty), range.GetPropertyValue(Inline.TextDecorationsProperty));

    private TextStyle CurrentStyles()
    {
        var selection = TextField.Selection;
        if (selection.IsEmpty) return StylesOf(selection);
        // A mixed selection takes its toolbar state from the first character.
        var end = selection.Start.GetNextInsertionPosition(LogicalDirection.Forward);
        return StylesOf(end == null ? selection : new TextRange(selection.Start, end));
    }

    private void UpdateFormats()
    {
        if (image || link || version == null) return;
        var selected = CurrentStyles();
        for (int i = 0; i < Formats.Length; i++)
        {
            var button = (Button)Tools.Children[i];
            var active = selected.HasFlag(Formats[i].Trait);
            button.SetResourceReference(ForegroundProperty, active ? "Primary" : "Ink");
            if (active) button.SetResourceReference(BackgroundProperty, "PaleBlue");
            else button.ClearValue(BackgroundProperty);
        }
    }

    private void Toggle(TextStyle style)
    {
        if (link || image || Field.IsReadOnly || composing || version == null) return;
        var selection = TextField.Selection;
        var current = CurrentStyles();
        bool enable = !current.HasFlag(style);
        using (TextField.DeclareChangeBlock())
        {
            if (style == TextStyle.Bold)
                selection.ApplyPropertyValue(TextElement.FontWeightProperty, enable ? FontWeights.Bold : FontWeights.Normal);
            else if (style == TextStyle.Italic)
                selection.ApplyPropertyValue(TextElement.FontStyleProperty, enable ? FontStyles.Italic : FontStyles.Normal);
            else if (selection.IsEmpty)
                selection.ApplyPropertyValue(Inline.TextDecorationsProperty, StyledText.Lines(current ^ style));
            else
            {
                // Both line traits share one WPF property. Toggling underline
                // must preserve every existing strike run, and vice versa.
                var runs = new List<(TextRange Range, TextStyle Style)>();
                var cursor = selection.Start;
                while (cursor != null && cursor.CompareTo(selection.End) < 0)
                {
                    if (cursor.GetPointerContext(LogicalDirection.Forward) != TextPointerContext.Text)
                    {
                        cursor = cursor.GetNextContextPosition(LogicalDirection.Forward);
                        continue;
                    }
                    var next = cursor.GetNextContextPosition(LogicalDirection.Forward);
                    if (next == null || next.CompareTo(selection.End) > 0) next = selection.End;
                    var range = new TextRange(cursor, next);
                    var traits = StylesOf(range);
                    runs.Add((range, enable ? traits | style : traits & ~style));
                    cursor = next;
                }
                foreach (var (range, traits) in runs)
                    range.ApplyPropertyValue(Inline.TextDecorationsProperty, StyledText.Lines(traits));
            }
        }
        FocusContent();
        UpdateFormats();
    }
}
