namespace OpenInbox.Windows;

public partial class MainWindow
{
    private ThreadRow[] SelectedRows() => ThreadList.SelectedItems.OfType<ThreadRow>().ToArray();

    private ThreadRow[] OneAccountSelection()
    {
        var selected = SelectedRows();
        if (selected.Length > 0 && selected.All(row => row.Conversation.DraftId is null &&
            row.Mailbox.Account.Id == selected[0].Mailbox.Account.Id))
            return selected;
        return [];
    }

    private static MailAction ToggleStarAction(IReadOnlyList<ThreadRow> selected) =>
        selected.All(row => row.Conversation.IsStarred) ? MailAction.Unstar : MailAction.Star;

    private async Task ApplyToSelection(MailAction action, IReadOnlyList<ThreadRow>? targets = null)
    {
        var eligible = (targets ?? SelectedRows()).Where(row => row.Conversation.DraftId is null && action switch
        {
            MailAction.Archive => row.Conversation.IsInInbox && !row.Conversation.IsTrashed,
            MailAction.MoveToInbox => !row.Conversation.IsInInbox && !row.Conversation.IsTrashed,
            MailAction.Trash => !row.Conversation.IsTrashed,
            MailAction.Restore => row.Conversation.IsTrashed,
            MailAction.MarkRead => row.Conversation.IsUnread,
            MailAction.MarkUnread => !row.Conversation.IsUnread,
            MailAction.Star => !row.Conversation.IsStarred,
            MailAction.Unstar => row.Conversation.IsStarred,
            _ => false
        }).ToArray();
        await ApplyBulk(eligible, (mailbox, conversations) => mailbox.ApplyBulkAsync(conversations, action, lifetime.Token),
            conversation => WithAction(conversation, action));
    }

    private Task ApplyLabelsToSelection(IReadOnlyList<ThreadRow> selected, IReadOnlyCollection<string> add,
        IReadOnlyCollection<string> remove) => ApplyBulk(selected,
        (mailbox, conversations) => mailbox.UpdateLabelsBulkAsync(conversations, add, remove, lifetime.Token),
        conversation => WithLabels(conversation, add, remove));

    private async Task ApplyBulk(IReadOnlyList<ThreadRow> targets,
        Func<IMailbox, IReadOnlyList<MailConversation>, Task<MailBulkResult>> change,
        Func<MailConversation, MailConversation> update)
    {
        if (changingThread || targets.Count == 0)
            return;
        int view = mailViewVersion;
        ResetSwipe();
        changingThread = true;
        UpdateToolbar();
        StatusText.Text = targets.Count == 1 ? "Updating conversation…" : $"Updating {targets.Count} conversations…";
        var successes = new HashSet<string>();
        var failures = new List<MailBulkFailure>();
        try
        {
            foreach (var group in targets.GroupBy(row => row.Mailbox.Account.Id))
            {
                var result = await change(group.First().Mailbox, group.Select(row => row.Conversation).ToArray());
                var completed = result.Succeeded.ToHashSet(StringComparer.Ordinal);
                successes.UnionWith(group.Where(row => completed.Contains(row.Conversation.Id)).Select(row => row.Key));
                failures.AddRange(result.Failed);
            }
            if (view == mailViewVersion && successes.Count > 0)
            {
                listRequest?.Cancel();
                ApplyConfirmedRows(successes, update);
                if (search.Length > 0)
                    await RefreshView(background: true);
            }
            else if (successes.Count > 0 && !listBusy && targets.Any(row =>
                VisibleMailboxes.Any(mailbox => mailbox.Account.Id == row.Mailbox.Account.Id)))
                await RefreshView(background: true);
            if (view == mailViewVersion)
                StatusText.Text = failures.Count > 0
                    ? $"Updated {successes.Count} of {targets.Count}. {failures[0].Subject} · {failures[0].Message}"
                    : targets.Count == 1 ? "Conversation updated" : $"Updated {successes.Count} conversations";
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (view == mailViewVersion)
            {
                ApplyConfirmedRows(successes, update);
                StatusText.Text = FriendlyError(error);
            }
        }
        finally
        {
            changingThread = false;
            UpdateToolbar();
        }
    }

    private void ApplyConfirmedRows(HashSet<string> keys, Func<MailConversation, MailConversation> update)
    {
        if (keys.Count == 0)
            return;
        var revised = rows.Select(row => keys.Contains(row.Key) ? MakeRow(row.Mailbox, update(row.Conversation)) : row)
            .Where(row => !keys.Contains(row.Key) || RemainsInView(row.Conversation)).ToArray();
        UpdateRows(revised);
        EmptyThreads.Text = "No conversations";
        EmptyThreads.Visibility = rows.Count == 0 ? System.Windows.Visibility.Visible : System.Windows.Visibility.Collapsed;
    }

    private bool RemainsInView(MailConversation conversation)
    {
        if (folder == MailFolder.Label && !conversation.LabelIds.Contains(selectedLabel?.Label?.Id ?? ""))
            return false;
        if (search.Length != 0)
            return true;
        bool spam = conversation.LabelIds.Contains("SPAM");
        return folder switch
        {
            MailFolder.Inbox => conversation.IsInInbox && !conversation.IsTrashed,
            MailFolder.Starred => conversation.IsStarred && !conversation.IsTrashed,
            MailFolder.Archive => !conversation.IsInInbox && !conversation.IsTrashed && !spam,
            MailFolder.Spam => spam && !conversation.IsTrashed,
            MailFolder.Trash => conversation.IsTrashed,
            _ => !conversation.IsTrashed
        };
    }

    private static MailConversation WithAction(MailConversation conversation, MailAction action) => action switch
    {
        MailAction.MarkRead => WithLabels(conversation, [], ["UNREAD"]),
        MailAction.MarkUnread => WithLabels(conversation, ["UNREAD"], []),
        MailAction.Star => WithLabels(conversation, ["STARRED"], []),
        MailAction.Unstar => WithLabels(conversation, [], ["STARRED"]),
        MailAction.Archive => WithLabels(conversation, [], ["INBOX"]),
        MailAction.MoveToInbox => WithLabels(conversation, ["INBOX"], ["SPAM"]),
        MailAction.Trash => WithLabels(conversation, ["TRASH"], ["INBOX"]),
        MailAction.Restore => WithLabels(conversation, [], ["TRASH"]),
        _ => conversation
    };

    private static MailConversation WithLabels(MailConversation conversation, IReadOnlyCollection<string> add,
        IReadOnlyCollection<string> remove) => conversation with
    {
        LabelIds = conversation.LabelIds.Union(add).Except(remove).ToArray(),
        FullyAppliedLabelIds = (conversation.FullyAppliedLabelIds ?? conversation.LabelIds).Union(add).Except(remove).ToArray(),
        IsInInbox = !remove.Contains("INBOX") && (add.Contains("INBOX") || conversation.IsInInbox),
        IsUnread = !remove.Contains("UNREAD") && (add.Contains("UNREAD") || conversation.IsUnread),
        IsStarred = !remove.Contains("STARRED") && (add.Contains("STARRED") || conversation.IsStarred),
        IsTrashed = !remove.Contains("TRASH") && (add.Contains("TRASH") || conversation.IsTrashed)
    };
}
