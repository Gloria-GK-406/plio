using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace Paste.Tests;

internal static partial class Program
{
    private static void LinkPresentationChecks(DesktopHost host)
    {
        var engine = host.Engine;
        var cover = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(480, 270) }).Card!;
        var logo = engine.Capture(Sample(engine, "") with { Data = ImageBytes() }).Card!;
        var hash = Path.GetFileName(engine.Detail(logo.Id).Path!);
        var first = engine.Capture(Sample(engine, "https://www.example.com/notes")).Card!;
        var second = engine.Capture(Sample(engine, "https://www.example.com/manual")).Card!;
        Check(File.Exists(engine.BlobPath(hash)) && first.Subtitle == "example.com" &&
              LinkDisplay.Headline("使用手册 - example.com", "www.example.com", "") == "使用手册" &&
              LinkDisplay.Headline("使用手册 | EXAMPLE.COM", "example.com", "") == "使用手册" &&
              LinkDisplay.Headline(null, "example.com", first.PreviewText) == first.PreviewText,
            "the domain is not repeated in the page headline");
        Check(LinkDisplay.OpenTitle("Microsoft Edge") == "在 Edge 中打开" &&
              LinkDisplay.OpenTitle("Google Chrome") == "在 Chrome 中打开" &&
              LinkDisplay.OpenTitle("Firefox") == "在 Firefox 中打开" &&
              LinkDisplay.OpenTitle("") == "在浏览器打开", "browser label and fallback");
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 1190;
        Until(() => panel.VisibleCards.Any(c => c.Card.Id == first.Id), "site cards ready");
        Pump(360);
        var notes = panel.VisibleCards.Single(c => c.Card.Id == first.Id);
        var manual = panel.VisibleCards.Single(c => c.Card.Id == second.Id);
        // Simulate metadata arriving for the same IDs, using real blobs but
        // no internet or fixture-specific mutation of the production database.
        var enriched = first with { Metadata = first.Metadata with { Title = "设计笔记 | example.com", FaviconBlobHash = hash } };
        notes.DataContext = enriched;
        manual.DataContext = second with
        {
            Metadata = second.Metadata with { Title = "使用手册", FaviconBlobHash = hash },
            ThumbnailPath = cover.ThumbnailPath
        };
        Until(() => manual.LinkCover.Source != null && FindVisual<Image>(notes.LinkIcon)?.Source != null,
            "history displays both a cover and a favicon");
        Pump(200);
        Check(manual.LinkCover.IsVisible && manual.LinkCover.Stretch == Stretch.UniformToFill &&
              manual.LinkIcon.Content == null && manual.Photo.Source == null && notes.LinkCover.Source == null &&
              notes.LinkTitle.Text == "设计笔记", "cover takes precedence and favicon stays centered without one");
        Picture(panel, "link-cards");
        manual.DataContext = second;
        Check(manual.LinkCover.Source == null && manual.LinkIcon.Content != null, "recycled link loses prior cover");
        manual.ClearValue(FrameworkElement.DataContextProperty);
        notes.ClearValue(FrameworkElement.DataContextProperty);
        panel.Dismiss();

        host.Stack.Add([first, first]);
        var stack = Application.Current.Windows.OfType<StackWindow>().Single();
        var rows = stack.Rows.Children.Cast<UIElement>().Select(r => FindVisual<StackLink>(r)!).ToArray();
        var original = host.Stack.Entries.ToArray();
        Until(() => rows.Length == 2 && rows.All(r => r.Revision == engine.MetadataRevision()),
            "Stack refresh includes repeated links");
        foreach (var row in rows) row.Update(enriched.Metadata.Title, hash);
        Until(() => rows.All(row => FindVisual<Image>(row)?.Source != null &&
              FindVisual<TextBlock>(row, "LinkTitle")?.Text == "设计笔记"), "live title and icon replacement");
        Check(host.Stack.Entries.SequenceEqual(original) && original[0].Token != original[1].Token,
            "late titles preserve delivery identity and order");
        Picture(stack, "link-stack");
        host.Stack.Remove(original[0].Token);
        rows[1].Update("新标题", null);
        Check(host.Stack.CanUndo && host.Stack.Entries.Single() == original[1], "metadata keeps undo valid");
        host.Stack.Restore();
        Check(host.Stack.Entries.SequenceEqual(original), "undo restores URL and token");
        host.Stack.End();
        Console.WriteLine("PASS  cover, favicon, link titles and Stack refresh with duplicates and undo");
    }
}
