namespace Paste;

// Focus is the keyboard target. Order is the order in which content is delivered.
internal sealed class Selection
{
    private string? anchor;
    private string[] ordered = [];
    private HashSet<string> members = [];
    public string? Focus { get; private set; }
    public bool Multiple => ordered.Length > 1;
    public int Count => ordered.Length;
    public bool Contains(string id) => members.Contains(id);
    public string[] Ids => [.. ordered];

    private void Set(string[] ids, string? start, string? focus)
    {
        ordered = ids;
        members = [.. ids];
        anchor = start;
        Focus = focus;
    }

    public void Single(string? id) => Set(id == null ? [] : [id], id, id);

    public void All(IReadOnlyList<Card> cards)
    {
        if (cards.Count > 0) Set(cards.Select(c => c.Id).ToArray(), cards[0].Id, cards[^1].Id);
    }

    public void Toggle(string id)
    {
        if (members.Contains(id) && ordered.Length == 1) return;
        string[] ids = members.Contains(id) ? ordered.Where(i => i != id).ToArray() : [.. ordered, id];
        Set(ids, ids[^1], ids[^1]);
    }

    public void Extend(string id, IReadOnlyList<Card> cards)
    {
        var order = cards.Select(c => c.Id).ToArray();
        int start = Array.IndexOf(order, anchor), end = Array.IndexOf(order, id);
        if (start < 0 || end < 0) { Single(id); return; }
        Set(order[Math.Min(start, end)..(Math.Max(start, end) + 1)], anchor, id);
    }

    public void Reconcile(IReadOnlyList<Card> cards, int fallback, bool reset, string? arrival)
    {
        if (cards.Count == 0) { Single(null); return; }
        if (reset || (!Multiple && arrival != null && cards[0].Id == arrival))
        {
            Single(cards[0].Id);
            return;
        }
        var next = cards.Select(c => c.Id).ToHashSet();
        var kept = ordered.Where(next.Contains).ToArray();
        if (kept.Length == 0) { Single(cards[Math.Clamp(fallback, 0, cards.Count - 1)].Id); return; }
        var focus = Focus != null && next.Contains(Focus) ? Focus : kept[^1];
        Set(kept, anchor != null && next.Contains(anchor) ? anchor : focus, focus);
    }
}

internal record FilterToken(string Category, string Id, string Name)
{
    public string Label => Category switch { "kind" => "类型", "app" => "应用", _ => "分组" };

    private static readonly Dictionary<string, string[]> aliases = new()
    {
        ["text"] = ["text", "txt", "文本", "文字"],
        ["image"] = ["image", "img", "photo", "picture", "图片", "图像", "截图"],
        ["link"] = ["link", "url", "链接", "网址"],
        ["files"] = ["file", "files", "文件"],
        ["color"] = ["color", "colour", "颜色"]
    };

    // A match through a localized alias or executable has no visible range.
    public int? Match(string term)
    {
        const StringComparison comparison = StringComparison.OrdinalIgnoreCase;
        if (Name.StartsWith(term, comparison)) return 0;
        if (Category == "kind") return aliases[Id].Any(a => a.StartsWith(term, comparison)) ? -1 : null;
        if (Category == "board")
        {
            int index = Name.IndexOf(term, comparison);
            return index >= 0 ? index : null;
        }
        for (int i = 1; i <= Name.Length - term.Length; ++i)
            if ((char.IsWhiteSpace(Name[i - 1]) || Name[i - 1] is '-' or '_' or '(' or '.') &&
                Name.AsSpan(i).StartsWith(term, comparison)) return i;
        return Path.GetFileNameWithoutExtension(Id).StartsWith(term, comparison) ? -1 : null;
    }
}

internal sealed class Filters
{
    private readonly List<FilterToken> tokens = [];
    public IReadOnlyList<FilterToken> Tokens => tokens;
    public string? Board => tokens.Find(t => t.Category == "board")?.Id;
    public bool Contains(FilterToken token) => tokens.Exists(t => t.Category == token.Category && t.Id == token.Id);

    public void Toggle(FilterToken token)
    {
        if (tokens.RemoveAll(t => t.Category == token.Category && t.Id == token.Id) > 0) return;
        if (token.Category == "board") tokens.RemoveAll(t => t.Category == "board");
        tokens.Add(token);
    }

    public void Clear() => tokens.Clear();
    public void Pop() { if (tokens.Count != 0) tokens.RemoveAt(tokens.Count - 1); }
    public SearchFilter Search(string query) => new(Board, true, query.Trim(),
        tokens.Where(t => t.Category == "kind").Select(t => t.Id).ToArray(),
        tokens.Where(t => t.Category == "app").Select(t => t.Id).ToArray());

    public static IEnumerable<FilterToken> Kinds =>
        new[] { "text", "image", "link", "files", "color" }.Select(id => new FilterToken("kind", id, Card.Kinds[id]));
    public static IEnumerable<FilterToken> Apps(IEnumerable<SourceApp> apps) =>
        apps.Where(a => !string.IsNullOrWhiteSpace(a.Id) && !string.IsNullOrWhiteSpace(a.Name))
            .Select(a => new FilterToken("app", a.Id, a.Name));
    public static IEnumerable<FilterToken> Groups(IEnumerable<Pinboard> boards) =>
        boards.Select(b => new FilterToken("board", b.Id, b.Name));

    public FilterToken[] Suggestions(string text, IEnumerable<Pinboard> boards, IEnumerable<SourceApp> apps)
    {
        var term = text.Trim();
        if (term.Length == 0) return [];
        // Prefer a direct name match over a word inside another executable name.
        var matchingApps = Apps(apps).Where(t => t.Match(term) != null)
            .OrderByDescending(t => t.Name.StartsWith(term, StringComparison.OrdinalIgnoreCase));
        return Groups(boards).Concat(Kinds).Where(t => t.Match(term) != null)
            .Concat(matchingApps).Where(t => !Contains(t)).Take(8).ToArray();
    }
}
