using System.Text;
using System.Windows.Documents;

namespace Paste;

[Flags]
internal enum TextStyle { Plain = 0, Bold = 1, Italic = 2, Underline = 4, Strike = 8 }

internal readonly record struct StyleSpan(int Start, int Length, TextStyle Style)
{
    public int End => Start + Length;
}

// Only a plain string and these four traits cross from the RTF reader into
// a visible control. Never install an imported FlowDocument or its colors.
internal sealed record StyledText(string Text, StyleSpan[] Styles)
{
    private static readonly TextDecorationCollection BothLines = DoubleDecoration();

    private static TextDecorationCollection DoubleDecoration()
    {
        var lines = new TextDecorationCollection(TextDecorations.Underline);
        lines.Add(TextDecorations.Strikethrough[0]);
        lines.Freeze();
        return lines;
    }

    internal static TextDecorationCollection Lines(TextStyle style) =>
        (style & (TextStyle.Underline | TextStyle.Strike)) switch
        {
            TextStyle.Underline => TextDecorations.Underline,
            TextStyle.Strike => TextDecorations.Strikethrough,
            TextStyle.Plain => new TextDecorationCollection(),
            _ => BothLines
        };

    internal static TextStyle Traits(object weight, object fontStyle, object? lines)
    {
        var style = TextStyle.Plain;
        if (weight is FontWeight w && w >= FontWeights.Bold) style |= TextStyle.Bold;
        if (fontStyle is FontStyle s && s != FontStyles.Normal) style |= TextStyle.Italic;
        if (lines is TextDecorationCollection decorations)
            foreach (var item in decorations)
            {
                if (item.Location == TextDecorationLocation.Underline) style |= TextStyle.Underline;
                if (item.Location == TextDecorationLocation.Strikethrough) style |= TextStyle.Strike;
            }
        return style;
    }

    private static void Add(List<StyleSpan> styles, int start, int length, TextStyle style)
    {
        if (length == 0 || style == TextStyle.Plain) return;
        if (styles.Count > 0 && styles[^1] is var last && last.End == start && last.Style == style)
            styles[^1] = last with { Length = last.Length + length };
        else styles.Add(new(start, length, style));
    }

    internal static StyledText Read(FlowDocument document)
    {
        var text = new StringBuilder();
        var styles = new List<StyleSpan>();
        void Collect(InlineCollection inlines, TextStyle inherited)
        {
            foreach (var inline in inlines)
            {
                var style = Traits(inline.FontWeight, inline.FontStyle, inline.TextDecorations) | inherited;
                if (inline is Span span)
                    Collect(span.Inlines, style & (TextStyle.Underline | TextStyle.Strike));
                else if (inline is Run run)
                {
                    Add(styles, text.Length, run.Text.Length, style);
                    text.Append(run.Text);
                }
                else if (inline is LineBreak) text.Append('\n');
                else throw new InvalidDataException();
            }
        }
        foreach (var block in document.Blocks)
        {
            if (block is not Paragraph paragraph) throw new InvalidDataException();
            if (block != document.Blocks.FirstBlock) text.Append("\r\n");
            Collect(paragraph.Inlines, TextStyle.Plain);
        }
        return new(text.ToString(), [.. styles]);
    }

    internal bool Matches(StyledText other) =>
        Text == other.Text && Styles.AsSpan().SequenceEqual(other.Styles);

    internal static StyledText Decode(Detail detail) => Decode(detail.Text ?? "",
        detail.RichFormat == "rtf" ? detail.Rich : null);

    internal static StyledText Decode(string text, byte[]? rtf)
    {
        if (rtf is not { Length: > 0 }) return new(text, []);
        try
        {
            // Windows clipboard RTF usually ends in an extra NUL. Do not
            // construct embedded objects or images while reading text styles.
            var bytes = rtf.AsSpan().TrimEnd((byte)0);
            if (!bytes.StartsWith(@"{\rtf"u8) || bytes.IndexOf(@"\pict"u8) >= 0 || bytes.IndexOf(@"\object"u8) >= 0)
                return new(text, []);
            using var input = new MemoryStream(rtf, 0, bytes.Length, writable: false);
            var document = new FlowDocument();
            new TextRange(document.ContentStart, document.ContentEnd).Load(input, DataFormats.Rtf);
            return Read(document).RestoreEndings(text) ?? new(text, []);
        }
        catch (Exception error) when (error is not OutOfMemoryException)
        {
            // Unsupported or malformed input must never replace the plain text.
            return new(text, []);
        }
    }

    // RTF paragraphs are platform-dependent. Compare UTF-16 code units,
    // mapping each newline individually so mixed original endings survive.
    private StyledText? RestoreEndings(string original)
    {
        if (Text == original) return this;
        var spans = new List<StyleSpan>();
        int i = 0, j = 0, index = 0;
        while (i < Text.Length && j < original.Length)
        {
            while (index < Styles.Length && Styles[index].End <= i) index++;
            var style = index < Styles.Length && Styles[index].Start <= i ? Styles[index].Style : TextStyle.Plain;
            int from = j;
            if (Text[i] is '\n' or '\r' or '\u2029' && original[j] is '\n' or '\r' or '\u2029')
            {
                if (Text.AsSpan(i).StartsWith("\r\n")) i++;
                if (original.AsSpan(j).StartsWith("\r\n")) j++;
            }
            else if (Text[i] != original[j]) return null;
            i++;
            j++;
            Add(spans, from, j - from, style);
        }
        return i == Text.Length && j == original.Length ? new(original, [.. spans]) : null;
    }

    private IEnumerable<StyleSpan> Segments(int start, int length)
    {
        int end = start + length;
        // Jump to the first overlapping span when scrolling a long preview.
        int first = 0, last = Styles.Length;
        while (first < last)
        {
            int mid = first + (last - first) / 2;
            if (Styles[mid].End <= start) first = mid + 1;
            else last = mid;
        }
        for (int i = first; i < Styles.Length; i++)
        {
            var span = Styles[i];
            if (span.Start >= end) break;
            if (start < span.Start) yield return new(start, span.Start - start, TextStyle.Plain);
            start = Math.Max(start, span.Start);
            int next = Math.Min(end, span.End);
            yield return new(start, next - start, span.Style);
            start = next;
        }
        if (start < end) yield return new(start, end - start, TextStyle.Plain);
    }

    internal void Render(InlineCollection inlines, int start = 0, int? length = null)
    {
        inlines.Clear();
        foreach (var part in Segments(start, length ?? Text.Length - start))
        {
            var run = new Run(Text.Substring(part.Start, part.Length));
            if (part.Style.HasFlag(TextStyle.Bold)) run.FontWeight = FontWeights.Bold;
            if (part.Style.HasFlag(TextStyle.Italic)) run.FontStyle = FontStyles.Italic;
            if ((part.Style & (TextStyle.Underline | TextStyle.Strike)) != 0)
                run.TextDecorations = Lines(part.Style);
            inlines.Add(run);
        }
    }

    // Write a small, portable RTF subset without exporting the application's
    // font, background or dark-mode foreground. No HTML is interpreted.
    internal byte[]? Payload()
    {
        if (Text.Contains('\0')) throw new InvalidDataException();
        if (Styles.Length == 0) return null;
        var rtf = new StringBuilder(@"{\rtf1\ansi\uc1 ");
        foreach (var part in Segments(0, Text.Length))
        {
            rtf.Append('{');
            if (part.Style.HasFlag(TextStyle.Bold)) rtf.Append(@"\b");
            if (part.Style.HasFlag(TextStyle.Italic)) rtf.Append(@"\i");
            if (part.Style.HasFlag(TextStyle.Underline)) rtf.Append(@"\ul");
            if (part.Style.HasFlag(TextStyle.Strike)) rtf.Append(@"\strike");
            if (part.Style != TextStyle.Plain) rtf.Append(' ');
            for (var i = part.Start; i < part.End; i++)
            {
                var c = Text[i];
                switch (c)
                {
                    case '\\' or '{' or '}': rtf.Append('\\').Append(c); break;
                    case '\t': rtf.Append(@"\tab "); break;
                    case '\n' when i > 0 && Text[i - 1] == '\r': break;
                    case '\r' or '\n' or '\u2029': rtf.Append(@"\line "); break;
                    case >= ' ' and <= '~': rtf.Append(c); break;
                    default: rtf.Append(@"\u").Append(unchecked((short)c)).Append('?'); break;
                }
            }
            rtf.Append('}');
        }
        var bytes = Encoding.ASCII.GetBytes(rtf.Append('}').ToString());
        if (Decode(Text, bytes).Styles.Length == 0) throw new InvalidDataException();
        return bytes;
    }
}

internal sealed record StyledBlock(StyledText Content, int Start, int Length);

// Preview cells are recycled by the virtualizing panel. Clear the previous
// run attributes even if the next cell happens to have the same text.
internal sealed class PreviewTextBlock : TextBlock
{
    public PreviewTextBlock()
    {
        DataContextChanged += (_, e) =>
        {
            if (e.NewValue is StyledBlock block) block.Content.Render(Inlines, block.Start, block.Length);
            else
            {
                if (e.OldValue is StyledBlock) Inlines.Clear();
                Text = e.NewValue as string ?? "";
            }
        };
    }
}
