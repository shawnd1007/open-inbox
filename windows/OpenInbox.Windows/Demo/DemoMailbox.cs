using System.Globalization;
using System.Text;

namespace OpenInbox.Windows.Demo;

public sealed partial class DemoMailbox : IMailbox
{
    private const int PageSize = 50;
    private const string Address = "jordan@example.com";
    private const string Sender = "Jordan Lee";
    private static readonly string FromAddress = $"{Sender} <{Address}>";

    private readonly object sync = new();
    private readonly Dictionary<string, SampleThread> threads = SampleThreads().ToDictionary(thread => thread.Mail.Id);
    private readonly Dictionary<string, MailLabel> labels = new[]
    {
        new MailLabel("studio", "Studio", "#8e63ce"),
        new MailLabel("community", "Community", "#138a93"),
        new MailLabel("travel", "Travel", "#d77718"),
        new MailLabel("reading-list", "Reading List", "#4278d4")
    }.ToDictionary(label => label.Id);
    private readonly Dictionary<string, MailDraft> drafts = new();

    public MailAccount Account { get; } = new("sample", Address, "Sample Mailbox", IsSample: true);

    public Task<IReadOnlyList<MailLabel>> GetLabelsAsync(CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
            return Task.FromResult<IReadOnlyList<MailLabel>>(labels.Values.OrderBy(label => label.Name).ToArray());
    }

    public Task<MailPage> ListAsync(MailQuery query, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var terms = SearchTerms(query.Search).ToArray();
        var offset = int.TryParse(query.PageToken, NumberStyles.None, CultureInfo.InvariantCulture, out int pageOffset)
            ? pageOffset : 0;
        var includeTrash = terms.Any(term => term.Equals("in:anywhere", StringComparison.OrdinalIgnoreCase)
            || term.Equals("in:trash", StringComparison.OrdinalIgnoreCase)
            || term.Equals("label:trash", StringComparison.OrdinalIgnoreCase));

        lock (sync)
        {
            var entries = threads.Values
                .Where(thread => BelongsToQuery(thread, query, includeTrash) && terms.All(term => Matches(term, thread)))
                .Select(thread => thread.Mail)
                .OrderByDescending(mail => mail.Date)
                .ThenBy(mail => mail.Id, StringComparer.Ordinal)
                .Skip(offset)
                .Take(PageSize + 1)
                .ToArray();
            var rows = entries.Take(PageSize).Select(mail => mail with { Messages = null }).ToArray();
            return Task.FromResult(new MailPage(rows,
                entries.Length > PageSize ? (offset + PageSize).ToString(CultureInfo.InvariantCulture) : null));
        }
    }

    public Task<MailConversation> GetConversationAsync(string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
            return Task.FromResult(FindThread(id).Mail);
    }

    public Task ApplyAsync(MailConversation conversation, MailAction action, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            var thread = FindThread(conversation.Id);
            var mail = thread.Mail;
            var updated = action switch
            {
                MailAction.MarkRead => mail with { IsUnread = false },
                MailAction.MarkUnread => mail with { IsUnread = true },
                MailAction.Star => mail with { IsStarred = true },
                MailAction.Unstar => mail with { IsStarred = false },
                MailAction.Archive when !mail.IsTrashed => mail with { IsInInbox = false },
                MailAction.MoveToInbox when !mail.IsTrashed => mail with { IsInInbox = true },
                MailAction.Trash => mail with { IsTrashed = true, IsInInbox = false },
                MailAction.Restore when mail.IsTrashed => mail with { IsTrashed = false, IsInInbox = thread.WasInInbox },
                _ => mail
            };
            threads[mail.Id] = thread with
            {
                Mail = updated,
                WasInInbox = action == MailAction.Trash && !mail.IsTrashed ? mail.IsInInbox : thread.WasInInbox
            };
            return Task.CompletedTask;
        }
    }

    public Task<MailBulkResult> ApplyBulkAsync(IReadOnlyList<MailConversation> conversations, MailAction action,
        CancellationToken ct) =>
        MailBulk.ApplyAsync(conversations, (conversation, token) => ApplyAsync(conversation, action, token), ct);

    public Task UpdateLabelsAsync(string id, IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove,
        CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            var thread = FindThread(id);
            var applied = thread.Mail.LabelIds.Union(add.Where(labels.ContainsKey)).Except(remove).ToArray();
            var mail = thread.Mail with { LabelIds = Array.AsReadOnly(applied) };
            if (!mail.IsTrashed && remove.Contains("INBOX"))
            {
                mail = mail with { IsInInbox = false };
                thread = thread with { WasInInbox = false };
            }
            else if (!mail.IsTrashed && add.Contains("INBOX"))
            {
                mail = mail with { IsInInbox = true };
            }

            threads[id] = thread with { Mail = mail };
            return Task.CompletedTask;
        }
    }

    public Task<MailBulkResult> UpdateLabelsBulkAsync(IReadOnlyList<MailConversation> conversations,
        IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove, CancellationToken ct) =>
        MailBulk.ApplyAsync(conversations, (conversation, token) => UpdateLabelsAsync(conversation.Id, add, remove, token), ct);

    public Task<MailLabel> SaveLabelAsync(MailLabel label, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        string name = label.Name.Trim();
        if (name.Length == 0)
            throw new InvalidOperationException("Enter a label name.");

        lock (sync)
        {
            if (labels.Values.Any(other => other.Id != label.Id &&
                other.Name.Equals(name, StringComparison.OrdinalIgnoreCase)))
                throw new InvalidOperationException($"The label “{name}” already exists.");

            var updated = label with { Id = string.IsNullOrEmpty(label.Id) ? NewId() : label.Id, Name = name };
            labels[updated.Id] = updated;
            return Task.FromResult(updated);
        }
    }

    public Task DeleteLabelAsync(string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (!labels.Remove(id))
                return Task.CompletedTask;

            foreach (var thread in threads.Values.Where(thread => thread.Mail.LabelIds.Contains(id)).ToArray())
            {
                var mail = thread.Mail;
                var remaining = mail.LabelIds.Where(labelId => labelId != id).ToArray();
                threads[mail.Id] = thread with { Mail = mail with { LabelIds = Array.AsReadOnly(remaining) } };
            }
            return Task.CompletedTask;
        }
    }

    public Task<MailDraft> GetDraftAsync(string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (!drafts.TryGetValue(id, out var draft))
                throw new InvalidOperationException("That sample draft is no longer available.");

            return Task.FromResult(draft with { Attachments = CopyAttachments(draft.Attachments) });
        }
    }

    public Task<string> SaveDraftAsync(MailDraft draft, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            string id = draft.Id ?? $"draft-{NewId()}";
            var stored = draft with { Id = id, Attachments = CopyAttachments(draft.Attachments) };
            var message = CreateOutgoingMessage(stored, id);
            var previous = threads.GetValueOrDefault(id)?.Mail;
            var mail = new MailConversation(id, DisplaySubject(draft.Subject), Sender, Snippet(draft.Body),
                message.Date, previous?.LabelIds ?? [], IsUnread: false, IsStarred: previous?.IsStarred ?? false,
                IsInInbox: false, IsTrashed: previous?.IsTrashed ?? false,
                HasAttachments: message.Attachments.Count > 0, Messages: Array.AsReadOnly(new[] { message }), DraftId: id);
            threads[id] = new SampleThread(mail);
            drafts[id] = stored;
            return Task.FromResult(id);
        }
    }

    public Task DeleteDraftAsync(string id, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            DeleteDraft(id);
            return Task.CompletedTask;
        }
    }

    public Task SendAsync(MailDraft draft, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(draft.To) && string.IsNullOrWhiteSpace(draft.Cc) && string.IsNullOrWhiteSpace(draft.Bcc))
            throw new InvalidOperationException("Add a recipient before sending this sample message.");

        lock (sync)
        {
            var message = CreateOutgoingMessage(draft, NewId());
            if (draft.ThreadId is { } threadId && threads.TryGetValue(threadId, out var thread) && thread.Mail.DraftId == null)
            {
                var mail = thread.Mail;
                var messages = (mail.Messages ?? []).Append(message).ToArray();
                threads[threadId] = thread with
                {
                    Mail = mail with
                    {
                        Date = message.Date,
                        Snippet = Snippet(message.Text),
                        HasAttachments = mail.HasAttachments || message.Attachments.Count > 0,
                        Messages = Array.AsReadOnly(messages)
                    },
                    IsSent = true
                };
            }
            else
            {
                string id = NewId();
                var mail = new MailConversation(id, DisplaySubject(draft.Subject), Sender, Snippet(message.Text),
                    message.Date, [], IsUnread: false, IsStarred: false, IsInInbox: false, IsTrashed: false,
                    HasAttachments: message.Attachments.Count > 0, Messages: Array.AsReadOnly(new[] { message }));
                threads[id] = new SampleThread(mail, IsSent: true);
            }

            if (draft.Id is { } draftId)
                DeleteDraft(draftId);

            return Task.CompletedTask;
        }
    }

    public Task<byte[]> GetAttachmentAsync(MailAttachment attachment, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (sync)
        {
            var message = threads.Values.SelectMany(thread => thread.Mail.Messages ?? [])
                .FirstOrDefault(message => message.Id == attachment.MessageId);
            var owned = message?.Attachments.FirstOrDefault(candidate => candidate.Id == attachment.Id);
            return owned?.Data is { } bytes
                ? Task.FromResult(bytes.ToArray())
                : throw new InvalidOperationException("That sample attachment is no longer available.");
        }
    }

    private static bool BelongsToQuery(SampleThread thread, MailQuery query, bool includeTrash)
    {
        if (query.Folder == MailFolder.Inbox && !string.IsNullOrWhiteSpace(query.Category) &&
            !string.Equals(thread.Category, CategoryId(query.Category), StringComparison.OrdinalIgnoreCase))
            return false;

        if (query.Folder == MailFolder.Label)
            return !thread.Mail.IsTrashed && thread.Mail.LabelIds.Contains(query.LabelId);
        if (query.Folder == MailFolder.Search)
            return includeTrash || !thread.Mail.IsTrashed;

        return BelongsToFolder(thread, query.Folder);
    }

    private static bool BelongsToFolder(SampleThread thread, MailFolder folder)
    {
        var mail = thread.Mail;
        if (mail.IsTrashed || folder == MailFolder.Trash)
            return mail.IsTrashed && folder == MailFolder.Trash;

        return folder switch
        {
            MailFolder.Inbox => mail.IsInInbox,
            MailFolder.Starred => mail.IsStarred,
            MailFolder.Drafts => mail.DraftId is not null,
            MailFolder.Sent => thread.IsSent,
            MailFolder.Archive => !mail.IsInInbox && thread.Category is not null,
            MailFolder.AllMail => mail.DraftId is null,
            _ => false
        };
    }

    private bool Matches(string term, SampleThread thread)
    {
        bool exclude = term.Length > 1 && term[0] == '-';
        if (exclude)
            term = term[1..];

        var mail = thread.Mail;
        var messages = mail.Messages ?? [];
        int separator = term.IndexOf(':');
        string field = separator > 0 && separator < term.Length - 1 ? term[..separator].ToLowerInvariant() : "";
        string value = field.Length > 0 ? term[(separator + 1)..] : term;
        var matched = field switch
        {
            "from" => messages.Any(message => Contains(message.From, value)),
            "to" => messages.Any(message => Contains(message.To, value)),
            "cc" => messages.Any(message => Contains(message.Cc, value)),
            "subject" => Contains(mail.Subject, value),
            "in" or "label" => MatchesLabel(value, thread),
            "category" => string.Equals(thread.Category, CategoryId(value), StringComparison.OrdinalIgnoreCase),
            "is" => value.ToLowerInvariant() switch
            {
                "unread" => mail.IsUnread,
                "read" => !mail.IsUnread,
                "starred" => mail.IsStarred,
                _ => false
            },
            "has" => value.Equals("attachment", StringComparison.OrdinalIgnoreCase) && mail.HasAttachments,
            "filename" => messages.Any(message => message.Attachments.Any(attachment => Contains(attachment.Name, value))),
            _ => Contains(mail.Subject, term) || messages.Any(message =>
                Contains(message.From, term) || Contains(message.To, term) || Contains(message.Cc, term) || Contains(message.Text, term))
        };
        return exclude ? !matched : matched;
    }

    private bool MatchesLabel(string value, SampleThread thread)
    {
        if (value.Equals("unread", StringComparison.OrdinalIgnoreCase))
            return thread.Mail.IsUnread;
        if (value.Equals("anywhere", StringComparison.OrdinalIgnoreCase))
            return true;
        if (Enum.TryParse<MailFolder>(value.Replace(" ", ""), ignoreCase: true, out var folder))
            return BelongsToFolder(thread, folder);

        return thread.Mail.LabelIds.Any(id => id.Equals(value, StringComparison.OrdinalIgnoreCase) ||
            labels[id].Name.Equals(value, StringComparison.OrdinalIgnoreCase));
    }

    private static IEnumerable<string> SearchTerms(string search)
    {
        var term = new StringBuilder();
        bool quoted = false;
        foreach (char current in search)
        {
            if (current == '"')
                quoted = !quoted;
            else if (char.IsWhiteSpace(current) && !quoted)
            {
                if (term.Length > 0)
                    yield return term.ToString();
                term.Clear();
            }
            else
                term.Append(current);
        }

        if (term.Length > 0)
            yield return term.ToString();
    }

    private static string CategoryId(string category) => category.ToLowerInvariant() switch
    {
        "primary" or "personal" => "CATEGORY_PERSONAL",
        "social" => "CATEGORY_SOCIAL",
        "promotions" => "CATEGORY_PROMOTIONS",
        "updates" => "CATEGORY_UPDATES",
        "forums" => "CATEGORY_FORUMS",
        _ => category
    };

    private static bool Contains(string text, string value) =>
        CultureInfo.CurrentCulture.CompareInfo.IndexOf(text, value, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0;

    private SampleThread FindThread(string id) => threads.GetValueOrDefault(id)
        ?? throw new InvalidOperationException("That sample conversation is no longer available.");

    private void DeleteDraft(string id)
    {
        if (drafts.Remove(id))
            threads.Remove(id);
    }

    private static MailMessage CreateOutgoingMessage(MailDraft draft, string messageId) =>
        new(messageId, FromAddress, draft.To, draft.Cc, DateTimeOffset.Now, draft.Body, null,
            CopyAttachments(draft.Attachments, messageId), $"<{messageId}@example.com>", draft.References);

    private static IReadOnlyList<MailAttachment> CopyAttachments(IReadOnlyList<MailAttachment>? attachments,
        string? messageId = null) => Array.AsReadOnly((attachments ?? []).Select((attachment, index) => attachment with
        {
            MessageId = messageId ?? attachment.MessageId,
            Id = messageId is not null ? index.ToString(CultureInfo.InvariantCulture) : attachment.Id,
            Data = attachment.Data?.ToArray()
        }).ToArray());

    private static string DisplaySubject(string subject) => string.IsNullOrWhiteSpace(subject) ? "(No subject)" : subject;
    private static string Snippet(string body) => string.Join(' ', body.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    private static string NewId() => Guid.NewGuid().ToString("N");

    private sealed record SampleThread(MailConversation Mail, string? Category = null, bool IsSent = false,
        bool WasInInbox = false);
}
