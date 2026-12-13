using System.Globalization;
using System.Text;
using System.Windows.Media.TextFormatting;

namespace Paste;

// The entire queue has one scroller. Keep the real height of very long
// entries but only put a few screens of glyphs in WPF's visual tree.
internal sealed class StackText : Canvas
{
    internal const int Line = 21;
    internal const int Font = 14;
    private readonly string text;
    private readonly int[] starts;
    private readonly TextBlock visible = new()
    {
        FontSize = Font, LineHeight = Line, LineStackingStrategy = LineStackingStrategy.BlockLineHeight
    };
    private int first = -1, end;

    internal StackText(string text, int[] starts)
    {
        this.text = text;
        this.starts = starts;
        Height = (double)starts.Length * Line;
        ClipToBounds = true;
        visible.SetResourceReference(TextBlock.ForegroundProperty, "Ink");
        Children.Add(visible);
        Show(0, 353);
    }

    internal void Show(double offset, double viewport)
    {
        if (offset >= Height || offset + viewport < 0) return;
        var top = Math.Max(0, (int)(offset / Line));
        var bottom = Math.Min(starts.Length, (int)Math.Ceiling((offset + viewport) / Line));
        if (first >= 0 && first <= top && bottom <= end) return;
        const int buffer = 10;
        first = Math.Max(0, top - buffer);
        end = Math.Min(starts.Length, bottom + buffer);
        var lines = new StringBuilder();
        for (int i = first; i < end; i++)
        {
            int next = i + 1 == starts.Length ? text.Length : starts[i + 1];
            if (i > first) lines.Append('\n');
            lines.Append(text.AsSpan(starts[i], next - starts[i]).TrimEnd("\r\n\u2028\u2029"));
        }
        SetTop(visible, first * Line);
        visible.Text = lines.ToString();
    }

    // WPF's formatter handles wrapping, CJK punctuation, surrogate pairs,
    // and hard breaks. Keep only the offsets, never cross-thread visuals.
    internal static int[] BreakLines(string text, string family, double width, CancellationToken token)
    {
        using var formatter = TextFormatter.Create(TextFormattingMode.Ideal);
        var run = new FontRun(family);
        var paragraph = new Paragraph(run);
        var source = new Source(text, run);
        var starts = new List<int>();
        int at = 0;
        while (at < text.Length)
        {
            token.ThrowIfCancellationRequested();
            starts.Add(at);
            using var line = formatter.FormatLine(source, at, width, paragraph, null);
            at += line.Length;
        }
        if (text.EndsWith('\n') || text.EndsWith('\r')) starts.Add(text.Length);
        return [.. starts];
    }

    private sealed class Source(string body, FontRun font) : TextSource
    {
        public override TextRun GetTextRun(int index) => index < body.Length
            ? new TextCharacters(body, index, body.Length - index, font) : new TextEndOfParagraph(1);
        public override TextSpan<CultureSpecificCharacterBufferRange> GetPrecedingText(int index) =>
            new(index, new(font.CultureInfo, new CharacterBufferRange(body, 0, index)));
        public override int GetTextEffectCharacterIndexFromTextSourceCharacterIndex(int index) => index;
    }

    private sealed class Paragraph(FontRun run) : TextParagraphProperties
    {
        public override TextRunProperties DefaultTextRunProperties => run;
        public override FlowDirection FlowDirection => FlowDirection.LeftToRight;
        public override TextAlignment TextAlignment => TextAlignment.Left;
        public override TextWrapping TextWrapping => TextWrapping.Wrap;
        public override double LineHeight => Line;
        public override bool FirstLineInParagraph => false;
        public override TextMarkerProperties? TextMarkerProperties => null;
        public override double Indent => 0;
    }

    private sealed class FontRun(string family) : TextRunProperties
    {
        public override Typeface Typeface { get; } = new(family);
        public override double FontRenderingEmSize => Font;
        public override double FontHintingEmSize => Font;
        public override TextDecorationCollection? TextDecorations => null;
        public override Brush ForegroundBrush => Brushes.Black;
        public override Brush? BackgroundBrush => null;
        public override CultureInfo CultureInfo => CultureInfo.CurrentCulture;
        public override TextEffectCollection? TextEffects => null;
    }
}
