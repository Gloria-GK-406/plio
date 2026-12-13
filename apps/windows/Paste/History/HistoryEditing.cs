namespace Paste;

internal partial class HistoryWindow
{
    internal ContentEditor? Draft { get; private set; }

    internal bool FocusDraft()
    {
        if (Draft == null) return false;
        Draft.Activate();
        Draft.FocusContent();
        return true;
    }

    internal void DismissForMenu()
    {
        if (Draft == null) Dismiss();
    }

    internal void BeginContentEdit()
    {
        if (FocusDraft() || !IsPresented || !ready || Editing || modal || dragging || composing ||
            Host.Clearing || Host.Delivery.Busy || Selection.Multiple || FocusedCard is not { CanEdit: true } card) return;
        HideSearchOverlays();
        slide.Finish();
        scrollMotion.Stop();
        wheelTarget = null;
        var preview = ActivePreview;
        var editor = new ContentEditor(this, card, preview);
        Draft = editor;
        editor.Closed += (_, _) =>
        {
            if (Draft != editor) return;
            Draft = null;
            if (!IsPresented) return;
            Activate();
            RestorePanelFocus();
        };
        // Present the replacement above the original surface before detaching
        // its native web view. Never reverse the outgoing preview on save.
        editor.Present(preview?.BubbleFrame);
        previewWindow?.Pane?.CloseNow();
        ResumeRefresh();
    }

    internal void CompleteEdit(ContentEditor editor, Card saved)
    {
        if (Draft == editor)
        {
            // The keyboard and the next preview can use the new content
            // immediately. The query reconciles filters and newer captures.
            var existing = cards.FirstOrDefault(c => c.Id == saved.Id);
            if (existing != null && StackSession.IsNewer(saved, existing)) cards[cards.IndexOf(existing)] = saved;
            editor.Dismiss();
        }
        Host.ContentSaved(saved);
    }
}
