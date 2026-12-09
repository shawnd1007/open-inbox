namespace OpenInbox.Windows;

public record MailAccount(string Id, string Address, string Name, bool IsSample = false);

public enum MailFolder { Inbox, Starred, Drafts, Sent, Archive, AllMail, Spam, Trash, Label, Search }

public enum MailAction { MarkRead, MarkUnread, Star, Unstar, Archive, MoveToInbox, Trash, Restore }

public record MailQuery(MailFolder Folder, string? Category = null, string? LabelId = null,
    string Search = "", string? PageToken = null);

public record MailLabel(string Id, string Name, string? Color = null, bool IsHidden = false,
    string? TextColor = null);

public record MailPage(IReadOnlyList<MailConversation> Conversations, string? NextPageToken = null);

public sealed record MailBulkFailure(string Id, string Subject, string Message);

public sealed record MailBulkResult(IReadOnlyList<string> Succeeded, IReadOnlyList<MailBulkFailure> Failed);

public record MailConversation(string Id, string Subject, string Sender, string Snippet, DateTimeOffset Date,
    IReadOnlyList<string> LabelIds, bool IsUnread, bool IsStarred, bool IsInInbox, bool IsTrashed,
    bool HasAttachments, IReadOnlyList<MailMessage>? Messages = null, string? DraftId = null,
    IReadOnlyList<string>? FullyAppliedLabelIds = null);

public record MailMessage(string Id, string From, string To, string Cc, DateTimeOffset Date, string Text,
    string? Html, IReadOnlyList<MailAttachment> Attachments, string? MessageId = null,
    string? References = null, string? ReplyTo = null);

public record MailAttachment(string MessageId, string Id, string Name, string MediaType, long Size,
    byte[]? Data = null);

public record MailDraft(string? Id = null, string To = "", string Cc = "", string Bcc = "",
    string Subject = "", string Body = "", string? ThreadId = null, string? InReplyTo = null,
    string? References = null, IReadOnlyList<MailAttachment>? Attachments = null);

public interface IMailbox
{
    MailAccount Account { get; }
    Task<IReadOnlyList<MailLabel>> GetLabelsAsync(CancellationToken ct);
    Task<MailPage> ListAsync(MailQuery query, CancellationToken ct);
    Task<MailConversation> GetConversationAsync(string id, CancellationToken ct);
    Task ApplyAsync(MailConversation conversation, MailAction action, CancellationToken ct);
    Task<MailBulkResult> ApplyBulkAsync(IReadOnlyList<MailConversation> conversations, MailAction action,
        CancellationToken ct);
    Task UpdateLabelsAsync(string id, IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove,
        CancellationToken ct);
    Task<MailBulkResult> UpdateLabelsBulkAsync(IReadOnlyList<MailConversation> conversations,
        IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove, CancellationToken ct);
    Task<MailLabel> SaveLabelAsync(MailLabel label, CancellationToken ct);
    Task DeleteLabelAsync(string id, CancellationToken ct);
    Task<MailDraft> GetDraftAsync(string id, CancellationToken ct);
    Task<string> SaveDraftAsync(MailDraft draft, CancellationToken ct);
    Task DeleteDraftAsync(string id, CancellationToken ct);
    Task SendAsync(MailDraft draft, CancellationToken ct);
    Task<byte[]> GetAttachmentAsync(MailAttachment attachment, CancellationToken ct);
}

internal static class MailBulk
{
    public static async Task<MailBulkResult> ApplyAsync(IReadOnlyList<MailConversation> conversations,
        Func<MailConversation, CancellationToken, Task> apply, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var selected = conversations.DistinctBy(conversation => conversation.Id, StringComparer.Ordinal).ToArray();
        var failures = new MailBulkFailure?[selected.Length];
        await Parallel.ForEachAsync(Enumerable.Range(0, selected.Length),
            new ParallelOptions { MaxDegreeOfParallelism = 4, CancellationToken = ct },
            async (index, cancellationToken) =>
            {
                var conversation = selected[index];
                try
                {
                    await apply(conversation, cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception error)
                {
                    failures[index] = new MailBulkFailure(conversation.Id, conversation.Subject, error.Message);
                }
            }).ConfigureAwait(false);

        var succeeded = selected.Where((_, index) => failures[index] is null).Select(item => item.Id).ToArray();
        return new MailBulkResult(succeeded, failures.OfType<MailBulkFailure>().ToArray());
    }
}
