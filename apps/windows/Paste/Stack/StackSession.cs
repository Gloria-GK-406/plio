namespace Paste;

internal enum StackPhase { Closed, Running, Paused, Completed }
internal record StackEntry(long Token, Card? Card, bool Pending = false);
internal record StackRequest(StackEntry[] Entries, bool Plain, bool Manual)
{
    public string[] Ids => Entries.Select(e => e.Card!.Id).ToArray();
}

// Stack entries identify a copy, not a history row. Two copies of the same row
// must be independently reorderable, removable, sendable and undoable.
internal sealed class StackSession
{
    private sealed record Removed(StackEntry[] Entries, int Index, long? Successor);
    private readonly List<StackEntry> entries = [];
    private readonly Dictionary<string, Card> editsDuringCapture = [];
    private Removed? undo;
    private long serial;
    private StackEntry[] copied = [];
    public StackPhase Phase { get; private set; }
    public bool Running => Phase == StackPhase.Running;
    public bool Open => Phase is StackPhase.Running or StackPhase.Paused;
    public bool Plain { get; private set; }
    public long Reversal { get; private set; }
    public bool CanUndo => undo != null && Request == null;
    public bool Advance => copied.Length > 0 && Running;
    public bool CanCopyHead => Running && entries.FirstOrDefault()?.Card != null;
    public bool CanCopyAll => CanCopyHead && entries.All(e => e.Card != null);
    public bool CanSend => CanCopyHead && !Advance;
    public bool CanSendAll => CanCopyAll && !Advance;
    public int Ready => entries.Count(e => e.Card != null);
    public IReadOnlyList<StackEntry> Entries => entries;
    public StackRequest? Request { get; private set; }
    public StackRequest? Retry { get; private set; }
    public string? Notice { get; private set; }
    public event Action? Changed;

    private void Edit(string? message = null)
    {
        if (!entries.Take(copied.Length).SequenceEqual(copied)) copied = [];
        if (Retry is { } retry && (!Running || !entries.Take(retry.Entries.Length).SequenceEqual(retry.Entries)))
            Retry = null;
        Notice = message;
        Changed?.Invoke();
    }

    public void Toggle()
    {
        if (Running) { Pause(); return; }
        if (!Open) { undo = null; Plain = false; }
        Phase = StackPhase.Running;
        Edit();
    }

    public void Pause(string? message = null)
    {
        if (!Running) return;
        Phase = StackPhase.Paused;
        entries.RemoveAll(e => e.Pending);
        editsDuringCapture.Clear();
        Request = null;
        copied = [];
        Edit(message);
    }

    public void End()
    {
        Phase = StackPhase.Closed;
        entries.Clear();
        editsDuringCapture.Clear();
        Plain = false;
        copied = [];
        undo = null;
        Request = null;
        Edit();
    }

    public void Add(Card[] cards)
    {
        if (cards.Length == 0) return;
        if (!Open)
        {
            undo = null;
            Plain = false;
            Phase = StackPhase.Running;
        }
        entries.AddRange(cards.Select(card => new StackEntry(++serial, card)));
        Edit();
    }

    public long Reserve()
    {
        if (!Running) return 0;
        var token = ++serial;
        entries.Add(new(token, null, true));
        Edit();
        return token;
    }

    public void Resolve(long token, Card? card, string? message = null, bool pause = false)
    {
        int index = entries.FindIndex(e => e.Token == token && e.Pending);
        if (index < 0) return;
        if (pause) { Pause(message); return; }
        if (card == null) entries.RemoveAt(index);
        else entries[index] = new(token, editsDuringCapture.TryGetValue(card.Id, out var saved) && IsNewer(saved, card)
            ? saved : card);
        if (!entries.Any(e => e.Pending)) editsDuringCapture.Clear();
        Edit(message);
    }

    internal static bool IsNewer(Card candidate, Card prior) =>
        (candidate.UpdatedAt, candidate.ContentRevision).CompareTo((prior.UpdatedAt, prior.ContentRevision)) > 0;

    public void ApplyEdit(Card saved)
    {
        if (entries.Any(e => e.Pending) && (!editsDuringCapture.TryGetValue(saved.Id, out var early) || IsNewer(saved, early)))
            editsDuringCapture[saved.Id] = saved;
        bool updated = false;
        void Replace(IList<StackEntry> rows)
        {
            for (int i = 0; i < rows.Count; i++)
            {
                if (rows[i].Card is not { } card || card.Id != saved.Id || !IsNewer(saved, card)) continue;
                rows[i] = rows[i] with { Card = saved };
                updated = true;
            }
        }
        Replace(entries);
        if (undo != null) Replace(undo.Entries);
        if (!updated) return;
        if (Request?.Entries.Any(e => e.Card?.Id == saved.Id) == true) Request = null;
        Edit(copied.Any(e => e.Card?.Id == saved.Id) ? null : Notice);
    }

    public void TogglePlain()
    {
        if (Request != null) return;
        Plain = !Plain;
        copied = [];
        Retry = null;
        Edit();
    }

    public void Reverse()
    {
        if (Request != null || entries.Count < 2) return;
        entries.Reverse();
        Reversal++;
        Edit();
    }

    public void Move(long token, int destination)
    {
        int from = entries.FindIndex(e => e.Token == token);
        if (Request != null || from < 0 || destination == from || destination < 0 || destination >= entries.Count) return;
        var entry = entries[from];
        entries.RemoveAt(from);
        entries.Insert(destination, entry);
        Edit();
    }

    public void Remove(long token)
    {
        var index = entries.FindIndex(e => e.Token == token);
        if (index >= 0 && Request == null) Take(index, 1, false);
    }

    private void Take(int index, int count, bool sent)
    {
        var removed = entries.GetRange(index, count).ToArray();
        entries.RemoveRange(index, count);
        undo = removed[0].Card == null ? null : new(removed, index, entries.ElementAtOrDefault(index)?.Token);
        if (sent && entries.Count == 0) Phase = StackPhase.Completed;
        Edit();
    }

    public void Restore()
    {
        if (!CanUndo || undo == null) return;
        var index = entries.FindIndex(e => e.Token == undo.Successor);
        entries.InsertRange(index < 0 ? Math.Min(undo.Index, entries.Count) : index, undo.Entries);
        undo = null;
        if (Phase == StackPhase.Completed) Phase = StackPhase.Running;
        Edit();
    }

    public StackRequest? Begin(bool all, bool manual, bool retry = false)
    {
        if (Request != null || !CanCopyHead || (!manual && Advance) ||
            (retry ? Retry == null : all && !CanCopyAll)) return null;
        // A failed batch keeps its exact prefix. Copies appended while fixing
        // a missing file should wait for the next paste.
        var batch = retry ? Retry!.Entries : all ? entries.ToArray() : [entries[0]];
        Request = new(batch, Plain, manual);
        Retry = null;
        Edit();
        return Request;
    }

    public void Complete(StackRequest request, DeliveryResult? result, string? error = null)
    {
        if (Request != request) return;
        Request = null;
        if (result == DeliveryResult.Sent) Take(0, request.Entries.Length, true);
        else
        {
            if (result != null) copied = request.Entries;
            else if (!request.Manual) Retry = request;
            Edit(error);
        }
    }

    public void Confirm()
    {
        if (Advance && Request == null) Take(0, copied.Length, true);
    }

    public StackEntry[] References() => entries.Concat(undo?.Entries ?? []).Where(e => e.Card != null).ToArray();

    // The engine can reuse a soft-deleted row ID. Re-copying that content
    // must not revive older queue entries or their undo record.
    public void InvalidatePreviousCopies(string id)
    {
        var previous = References().Where(entry => entry.Card!.Id == id).ToArray();
        if (previous.Length > 0) Reconcile(previous, []);
    }

    public void Reconcile(StackEntry[] snapshot, HashSet<string> live)
    {
        var removed = snapshot.Where(e => !live.Contains(e.Card!.Id)).Select(e => e.Token).ToHashSet();
        if (removed.Count == 0) return;
        if (undo?.Entries.Any(e => removed.Contains(e.Token)) == true) undo = null;
        if (Request?.Entries.Any(e => removed.Contains(e.Token)) == true) Request = null;
        for (var i = 0; i < entries.Count; i++)
            if (removed.Contains(entries[i].Token)) entries[i] = new(entries[i].Token, null);
        Edit();
    }
}
