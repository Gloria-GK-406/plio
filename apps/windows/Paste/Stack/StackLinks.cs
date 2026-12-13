namespace Paste;

internal partial class StackWindow
{
    private readonly Dictionary<long, StackLink> links = [];
    private readonly DispatcherTimer linkUpdates = new() { Interval = TimeSpan.FromMilliseconds(500) };
    private bool refreshingLinks;

    // Update the presentation only. In-flight delivery, duplicates and undo
    // retain their original tokens and the original URL.
    private async void RefreshLinks()
    {
        if (refreshingLinks || !IsVisible) return;
        var revision = host.Engine.MetadataRevision();
        var pending = links.Where(pair => pair.Value.Revision != revision).ToArray();
        if (pending.Length == 0) return;
        var ids = pending.Select(pair => pair.Value.Item.Id).Distinct().ToArray();
        refreshingLinks = true;
        try
        {
            var current = await Task.Run(() =>
            {
                var items = new Dictionary<string, Detail>();
                foreach (var id in ids)
                {
                    try { items[id] = host.Engine.Detail(id); }
                    catch (EngineException) { } // A removed history entry may still be displayed.
                }
                return items;
            });
            if (!IsVisible || host.Engine.MetadataRevision() != revision) return;
            bool resized = false;
            foreach (var (token, row) in pending)
            {
                if (!links.TryGetValue(token, out var active) || active != row) continue;
                row.Revision = revision;
                if (current.TryGetValue(row.Item.Id, out var item))
                    resized |= row.Update(item.Title, item.FaviconBlobHash);
            }
            if (resized) ContentResized();
        }
        catch (ObjectDisposedException) { }
        finally { refreshingLinks = false; }
    }
}

internal sealed class StackLink : StackAttachment
{
    internal Card Item { get; }
    internal long Revision { get; set; } = -1;
    private readonly DesktopHost host;
    private string? favicon;

    internal StackLink(DesktopHost host, Card item) : base(LinkDisplay.Domain(item.Metadata.Domain))
    {
        this.host = host;
        Item = item;
        Headline.Name = "LinkTitle";
        Update(item.Metadata.Title, item.Metadata.FaviconBlobHash);
    }

    public bool Update(string? headline, string? hash)
    {
        var next = LinkDisplay.Headline(headline, Item.Metadata.Domain, Item.PreviewText);
        var changed = Headline.Text != next;
        if (changed) Headline.Text = next;
        if (Icon.Content == null || favicon != hash)
        {
            favicon = hash;
            Icon.Content = LinkDisplay.Icon(host, hash, 26);
        }
        return changed;
    }
}
