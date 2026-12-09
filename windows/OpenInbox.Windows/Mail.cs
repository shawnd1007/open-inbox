namespace OpenInbox.Windows;

public record MailAccount(string Id, string Address, string Name, bool IsSample = false);

public enum MailFolder { Inbox, Starred, Drafts, Sent, Archive, AllMail, Spam, Trash, Label, Search }

public enum MailAction { MarkRead, MarkUnread, Star, Unstar, Archive, MoveToInbox, Trash, Restore }

public record MailQuery(MailFolder Folder, string? Category = null, string? LabelId = null,
    string Search = "", string? PageToken = null);

public record MailLabel(string Id, string Name, string? Color = null, bool IsHidden = false);

public record MailPage(IReadOnlyList<MailConversation> Conversations, string? NextPageToken = null);

public record MailConversation(string Id, string Subject, string Sender, string Snippet, DateTimeOffset Date,
    IReadOnlyList<string> LabelIds, bool IsUnread, bool IsStarred, bool IsInInbox, bool IsTrashed,
    bool HasAttachments, IReadOnlyList<MailMessage>? Messages = null, string? DraftId = null);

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
    Task UpdateLabelsAsync(string id, IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove,
        CancellationToken ct);
    Task<MailLabel> SaveLabelAsync(MailLabel label, CancellationToken ct);
    Task DeleteLabelAsync(string id, CancellationToken ct);
    Task<MailDraft> GetDraftAsync(string id, CancellationToken ct);
    Task<string> SaveDraftAsync(MailDraft draft, CancellationToken ct);
    Task DeleteDraftAsync(string id, CancellationToken ct);
    Task SendAsync(MailDraft draft, CancellationToken ct);
    Task<byte[]> GetAttachmentAsync(MailAttachment attachment, CancellationToken ct);
}
