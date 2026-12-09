using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;

namespace OpenInbox.Windows.Services;

internal sealed class GmailMailbox(GmailAccounts accounts, string email) : IMailbox
{
    private static readonly Uri BaseUri = new("https://gmail.googleapis.com/gmail/v1/users/me/");
    private static readonly string[] ListHeaders = ["From", "To", "Subject", "Date", "Content-Type"];
    private const int PageSize = 24;
    private const int BodySizeLimit = 2 * 1024 * 1024;
    private const int GmailLimit = 100;

    public MailAccount Account { get; } = new(email.ToLowerInvariant(), email, email);

    public async Task<IReadOnlyList<MailLabel>> GetLabelsAsync(CancellationToken ct)
    {
        using var response = await RequestAsync(HttpMethod.Get, "labels", ct).ConfigureAwait(false);
        var listed = GmailEncoding.Array(response.RootElement, "labels")
            .Where(label => GmailEncoding.Value(label, "type") == "user")
            .Select(ParseLabel)
            .OrderBy(label => label.Name, StringComparer.CurrentCultureIgnoreCase)
            .ToArray();
        var labels = new MailLabel?[listed.Length];
        await Parallel.ForEachAsync(Enumerable.Range(0, listed.Length),
            new ParallelOptions { MaxDegreeOfParallelism = 5, CancellationToken = ct },
            async (index, cancellationToken) =>
            {
                var basic = listed[index];
                try
                {
                    // labels.list omits the Gmail color. Keep the listed label if its details are unavailable.
                    using var detail = await RequestAsync(HttpMethod.Get, $"labels/{Id(basic.Id)}", cancellationToken)
                        .ConfigureAwait(false);
                    labels[index] = ParseLabel(detail.RootElement);
                }
                catch (GmailHttpException ex) when (ex.Status is not HttpStatusCode.Unauthorized)
                {
                    labels[index] = ex.Status == HttpStatusCode.NotFound ? null : basic;
                }
            }).ConfigureAwait(false);

        return labels.OfType<MailLabel>().ToArray();
    }

    internal async Task<GmailInboxChange> GetInboxChangesAsync(string? historyId, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(historyId))
            return await GetHistoryBaselineAsync(false, ct).ConfigureAwait(false);

        var messageIds = new HashSet<string>(StringComparer.Ordinal);
        var visited = new HashSet<string>(StringComparer.Ordinal);
        var latest = historyId;
        string? token = null;
        do
        {
            var query = new List<KeyValuePair<string, string>>
            {
                new("startHistoryId", historyId),
                new("historyTypes", "messageAdded"),
                new("labelId", "INBOX"),
                new("maxResults", "500")
            };
            if (token is not null)
            {
                if (!visited.Add(token))
                    throw new InvalidOperationException("Gmail returned an invalid history page.");

                query.Add(new("pageToken", token));
            }

            try
            {
                using var response = await RequestAsync(HttpMethod.Get, "history", ct, query).ConfigureAwait(false);
                foreach (var change in GmailEncoding.Array(response.RootElement, "history"))
                {
                    foreach (var addition in GmailEncoding.Array(change, "messagesAdded"))
                    {
                        var id = GmailEncoding.Value(GmailEncoding.Property(addition, "message"), "id");
                        if (!string.IsNullOrWhiteSpace(id))
                            messageIds.Add(id);
                    }
                }

                latest = ReadHistoryId(response.RootElement);
                token = GmailEncoding.Value(response.RootElement, "nextPageToken");
            }
            catch (GmailHttpException ex) when (ex.Status == HttpStatusCode.NotFound)
            {
                return await GetHistoryBaselineAsync(true, ct).ConfigureAwait(false);
            }
        } while (!string.IsNullOrEmpty(token));

        return new GmailInboxChange(latest, messageIds.Count);
    }

    public async Task<MailPage> ListAsync(MailQuery query, CancellationToken ct)
    {
        var drafts = query.Folder == MailFolder.Drafts;
        var search = query.Search.Trim();
        var folderLabel = query.Folder switch
        {
            MailFolder.Inbox => "INBOX",
            MailFolder.Starred => "STARRED",
            MailFolder.Sent => "SENT",
            MailFolder.Spam => "SPAM",
            MailFolder.Trash => "TRASH",
            MailFolder.Label => query.LabelId ?? throw new ArgumentException("Choose a Gmail label."),
            _ => null
        };

        if (query.Folder == MailFolder.Archive)
            search = $"-in:inbox -in:sent -in:drafts {search}".TrimEnd();

        var parameters = new List<KeyValuePair<string, string>> { new("maxResults", PageSize.ToString(CultureInfo.InvariantCulture)) };
        if (query.PageToken is { Length: > 0 } token)
            parameters.Add(new("pageToken", token));
        if (search.Length > 0)
            parameters.Add(new("q", search));
        if (folderLabel is not null)
            parameters.Add(new("labelIds", folderLabel));
        if (folderLabel is "SPAM" or "TRASH")
            parameters.Add(new("includeSpamTrash", "true"));

        if (query.Folder == MailFolder.Inbox && CategoryLabel(query.Category) is { } category)
            parameters.Add(new("labelIds", category));

        var resource = drafts ? "drafts" : "threads";
        using var page = await RequestAsync(HttpMethod.Get, resource, ct, parameters).ConfigureAwait(false);
        var items = GmailEncoding.Array(page.RootElement, resource)
            .Select(item => (Id: GmailEncoding.Value(item, "id"), Snippet: GmailEncoding.Value(item, "snippet"),
                ThreadId: GmailEncoding.Value(GmailEncoding.Property(item, "message"), "threadId")))
            .Where(item => !string.IsNullOrWhiteSpace(item.Id))
            .ToArray();
        var parsed = new MailConversation?[items.Length];
        await Parallel.ForEachAsync(Enumerable.Range(0, items.Length),
            new ParallelOptions { MaxDegreeOfParallelism = 5, CancellationToken = ct },
            async (index, cancellationToken) =>
            {
                var (id, snippet, threadId) = items[index];
                try
                {
                    parsed[index] = drafts
                        ? await GetDraftSummaryAsync(id!, threadId, cancellationToken).ConfigureAwait(false)
                        : await GetThreadAsync(id!, false, snippet, cancellationToken).ConfigureAwait(false);
                }
                catch (GmailHttpException ex) when (ex.Status == HttpStatusCode.NotFound)
                {
                    // Gmail can delete a draft or thread between listing it and opening it.
                }
            }).ConfigureAwait(false);

        return new MailPage(parsed.OfType<MailConversation>().OrderByDescending(item => item.Date).ToArray(),
            GmailEncoding.Value(page.RootElement, "nextPageToken"));
    }

    public Task<MailConversation> GetConversationAsync(string id, CancellationToken ct) =>
        GetThreadAsync(id, true, null, ct);

    public Task ApplyAsync(MailConversation conversation, MailAction action, CancellationToken ct) =>
        action switch
        {
            MailAction.MarkRead => UpdateLabelsAsync(conversation.Id, [], ["UNREAD"], ct),
            MailAction.MarkUnread => UpdateLabelsAsync(conversation.Id, ["UNREAD"], [], ct),
            MailAction.Star => UpdateLabelsAsync(conversation.Id, ["STARRED"], [], ct),
            MailAction.Unstar => UpdateLabelsAsync(conversation.Id, [], ["STARRED"], ct),
            MailAction.Archive => UpdateLabelsAsync(conversation.Id, [], ["INBOX"], ct),
            MailAction.MoveToInbox => UpdateLabelsAsync(conversation.Id, ["INBOX"], ["SPAM"], ct),
            MailAction.Trash => RequestWithoutResultAsync(HttpMethod.Post, $"{ThreadPath(conversation.Id)}/trash", ct),
            MailAction.Restore => RequestWithoutResultAsync(HttpMethod.Post, $"{ThreadPath(conversation.Id)}/untrash", ct),
            _ => throw new ArgumentOutOfRangeException(nameof(action))
        };

    public Task<MailBulkResult> ApplyBulkAsync(IReadOnlyList<MailConversation> conversations, MailAction action,
        CancellationToken ct) =>
        MailBulk.ApplyAsync(conversations, (conversation, token) => ApplyAsync(conversation, action, token), ct);

    public async Task UpdateLabelsAsync(string id, IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove,
        CancellationToken ct)
    {
        var additions = add.Distinct(StringComparer.Ordinal).ToArray();
        var removals = remove.Distinct(StringComparer.Ordinal).ToArray();
        if (additions.Length > GmailLimit || removals.Length > GmailLimit || additions.Intersect(removals).Any())
            throw new InvalidOperationException("Gmail can add or remove up to 100 labels per update. Each label can be changed once.");
        if (additions.Length == 0 && removals.Length == 0)
            return;

        await RequestWithoutResultAsync(HttpMethod.Post, $"{ThreadPath(id)}/modify", ct,
            new { addLabelIds = additions, removeLabelIds = removals }).ConfigureAwait(false);
    }

    public Task<MailBulkResult> UpdateLabelsBulkAsync(IReadOnlyList<MailConversation> conversations,
        IReadOnlyCollection<string> add, IReadOnlyCollection<string> remove, CancellationToken ct) =>
        MailBulk.ApplyAsync(conversations, (conversation, token) => UpdateLabelsAsync(conversation.Id, add, remove, token), ct);

    public async Task<MailLabel> SaveLabelAsync(MailLabel label, CancellationToken ct)
    {
        var name = label.Name.Trim();
        if (name.Length == 0)
            throw new InvalidOperationException("Enter a name for the Gmail label.");

        var payload = new Dictionary<string, object>
        {
            ["name"] = name,
            ["labelListVisibility"] = label.IsHidden ? "labelHide" : "labelShow"
        };
        if (!string.IsNullOrWhiteSpace(label.Color))
        {
            var background = label.Color.ToLowerInvariant();
            if (background.Length != 7 || background[0] != '#' ||
                !int.TryParse(background.AsSpan(1), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var rgb))
            {
                throw new InvalidOperationException("Choose a supported Gmail label color.");
            }

            var luminance = 0.2126 * LinearChannel(rgb >> 16) +
                0.7152 * LinearChannel((rgb >> 8) & 255) + 0.0722 * LinearChannel(rgb & 255);
            var textColor = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? "#000000" : "#ffffff";
            payload["color"] = new { backgroundColor = background, textColor };
        }

        var create = string.IsNullOrWhiteSpace(label.Id);
        var path = create ? "labels" : $"labels/{Id(label.Id)}";
        try
        {
            using var response = await RequestAsync(create ? HttpMethod.Post : HttpMethod.Patch,
                path, ct, payload: payload).ConfigureAwait(false);
            return ParseLabel(response.RootElement);
        }
        catch (GmailHttpException ex) when (ex.Status == HttpStatusCode.Conflict)
        {
            throw new InvalidOperationException("A Gmail label with that name already exists.");
        }
        catch (GmailHttpException ex) when (ex.Status == HttpStatusCode.BadRequest)
        {
            throw new InvalidOperationException("Gmail rejected the label name or color. Choose a different name or a Gmail palette color.");
        }
    }

    public Task DeleteLabelAsync(string id, CancellationToken ct) =>
        RequestWithoutResultAsync(HttpMethod.Delete, $"labels/{Id(id)}", ct);

    public async Task<MailDraft> GetDraftAsync(string id, CancellationToken ct)
    {
        using var response = await RequestAsync(HttpMethod.Get, $"drafts/{Id(id)}", ct,
            [new("format", "full")]).ConfigureAwait(false);
        if (!response.RootElement.TryGetProperty("message", out var element))
            throw new InvalidOperationException("Gmail could not open this draft.");

        var message = await ReadMessageAsync(element, true, ct).ConfigureAwait(false);
        if (message.HasHtml)
            throw new InvalidOperationException("Open this formatted draft in Gmail to preserve its formatting.");

        return new MailDraft(id, message.To, message.Cc, message.Bcc, message.Subject, message.Text,
            message.InReplyTo is null ? null : GmailEncoding.Value(element, "threadId"),
            message.InReplyTo, message.References, message.Attachments);
    }

    public async Task<string> SaveDraftAsync(MailDraft draft, CancellationToken ct)
    {
        var message = await BuildMessageAsync(draft, false, ct).ConfigureAwait(false);
        return await WriteDraftAsync(draft.Id, message, ct).ConfigureAwait(false);
    }

    public Task DeleteDraftAsync(string id, CancellationToken ct) =>
        RequestWithoutResultAsync(HttpMethod.Delete, $"drafts/{Id(id)}", ct);

    public async Task SendAsync(MailDraft draft, CancellationToken ct)
    {
        var message = await BuildMessageAsync(draft, true, ct).ConfigureAwait(false);
        if (string.IsNullOrEmpty(draft.Id))
        {
            await RequestWithoutResultAsync(HttpMethod.Post, "messages/send", ct, message).ConfigureAwait(false);
            return;
        }

        var draftId = await WriteDraftAsync(draft.Id, message, ct).ConfigureAwait(false);
        await RequestWithoutResultAsync(HttpMethod.Post, "drafts/send", ct,
            new { id = draftId }).ConfigureAwait(false);
    }

    public async Task<byte[]> GetAttachmentAsync(MailAttachment attachment, CancellationToken ct)
    {
        if (attachment.Data is { } inline)
            return inline;

        if (string.IsNullOrWhiteSpace(attachment.MessageId) || string.IsNullOrWhiteSpace(attachment.Id))
            throw new InvalidOperationException("This attachment is unavailable.");

        return await GetAttachmentDataAsync(attachment.MessageId, attachment.Id, ct).ConfigureAwait(false)
            ?? throw new InvalidOperationException("This attachment is unavailable.");
    }

    private async Task<byte[]?> GetAttachmentDataAsync(string messageId, string attachmentId, CancellationToken ct,
        int? sizeLimit = null)
    {
        using var response = await RequestAsync(HttpMethod.Get,
            $"messages/{Id(messageId)}/attachments/{Id(attachmentId)}", ct).ConfigureAwait(false);
        var data = GmailEncoding.Value(response.RootElement, "data");
        if (sizeLimit is { } limit && data?.Length > (limit + 2L) / 3 * 4)
            return null;

        var decoded = GmailEncoding.DecodeBase64Url(data);
        return decoded?.Length > sizeLimit ? null : decoded;
    }

    private async Task<MailConversation> GetThreadAsync(string id, bool full, string? snippet, CancellationToken ct)
    {
        var parameters = new List<KeyValuePair<string, string>> { new("format", full ? "full" : "metadata") };
        if (!full)
            parameters.AddRange(ListHeaders.Select(header => new KeyValuePair<string, string>("metadataHeaders", header)));

        using var thread = await RequestAsync(HttpMethod.Get, ThreadPath(id), ct, parameters).ConfigureAwait(false);
        var items = GmailEncoding.Array(thread.RootElement, "messages");
        var messages = new List<GmailMessage>();
        foreach (var item in items)
            messages.Add(await ReadMessageAsync(item, full, ct).ConfigureAwait(false));

        return Conversation(id, messages, full, snippet ?? GmailEncoding.Value(thread.RootElement, "snippet"));
    }

    private async Task<MailConversation> GetDraftSummaryAsync(string id, string? threadId, CancellationToken ct)
    {
        using var response = await RequestAsync(HttpMethod.Get, $"drafts/{Id(id)}", ct,
            [new("format", "metadata")]).ConfigureAwait(false);
        if (!response.RootElement.TryGetProperty("message", out var element))
            throw new InvalidOperationException("Gmail could not open this draft.");

        var message = await ReadMessageAsync(element, false, ct).ConfigureAwait(false);
        var conversationId = threadId ?? GmailEncoding.Value(element, "threadId") ?? message.Id;
        return Conversation(conversationId, [message], false, message.Snippet) with
        {
            Sender = string.IsNullOrWhiteSpace(message.To) ? Account.Address : message.To,
            DraftId = id
        };
    }

    private async Task<GmailMessage> ReadMessageAsync(JsonElement message, bool full, CancellationToken ct)
    {
        var id = GmailEncoding.Value(message, "id") ?? throw new InvalidOperationException("Gmail returned a message without an identifier.");
        var snippet = WebUtility.HtmlDecode(GmailEncoding.Value(message, "snippet") ?? "");
        var labels = GmailEncoding.Array(message, "labelIds").Where(item => item.ValueKind == JsonValueKind.String)
            .Select(item => item.GetString()!).ToArray();
        message.TryGetProperty("payload", out var payload);
        var headers = GmailEncoding.Headers(payload);
        var date = GmailEncoding.MessageDate(GmailEncoding.Value(message, "internalDate"), headers.GetValueOrDefault("Date"));
        var plain = default(string);
        var html = default(string);
        var hasHtml = false;
        var attachments = new List<MailAttachment>();
        if (full)
            await ReadPartAsync(payload, "0").ConfigureAwait(false);

        var type = headers.GetValueOrDefault("Content-Type") ?? "";
        var hintedAttachment = type.StartsWith("multipart/mixed", StringComparison.OrdinalIgnoreCase);
        return new GmailMessage(id, labels, date,
            GmailEncoding.DecodeHeader(headers.GetValueOrDefault("From")),
            GmailEncoding.DecodeHeader(headers.GetValueOrDefault("To")),
            GmailEncoding.DecodeHeader(headers.GetValueOrDefault("Cc")),
            GmailEncoding.DecodeHeader(headers.GetValueOrDefault("Bcc")),
            GmailEncoding.DecodeHeader(headers.GetValueOrDefault("Subject")),
            snippet,
            string.IsNullOrEmpty(plain) ? GmailEncoding.HtmlToText(html) ?? snippet : plain,
            html, hasHtml, attachments.Count > 0 || hintedAttachment, attachments,
            headers.GetValueOrDefault("Message-ID"),
            headers.GetValueOrDefault("In-Reply-To"),
            headers.GetValueOrDefault("References"),
            GmailEncoding.DecodeHeader(headers.GetValueOrDefault("Reply-To")));

        async Task ReadPartAsync(JsonElement part, string partIndex)
        {
            var partHeaders = GmailEncoding.Headers(part);
            var mediaType = GmailEncoding.Value(part, "mimeType") ??
                partHeaders.GetValueOrDefault("Content-Type")?.Split(';')[0].Trim() ?? "application/octet-stream";
            var name = GmailEncoding.DecodeHeader(GmailEncoding.Value(part, "filename"));
            var disposition = partHeaders.GetValueOrDefault("Content-Disposition");
            var explicitAttachment = disposition?.Split(';')[0].Trim().Equals("attachment", StringComparison.OrdinalIgnoreCase) == true;
            var inlineImage = mediaType.StartsWith("image/", StringComparison.OrdinalIgnoreCase) &&
                partHeaders.ContainsKey("Content-ID");
            var data = GmailEncoding.Property(part, "body");
            var serverId = GmailEncoding.Value(data, "attachmentId");
            var encoded = GmailEncoding.Value(data, "data");
            var size = GmailEncoding.Int64(data, "size") ?? 0;
            if (name.Length > 0 || explicitAttachment || inlineImage)
            {
                var inline = serverId is null ? GmailEncoding.DecodeBase64Url(encoded) : null;
                if (serverId is not null || inline is not null)
                {
                    var filename = name.Length > 0 ? name : GmailEncoding.DefaultName(mediaType);
                    attachments.Add(new MailAttachment(id, serverId ?? $"part-{partIndex}", filename, mediaType,
                        size > 0 ? size : inline?.Length ?? 0, inline));
                }
                return;
            }

            var isHtml = mediaType.Equals("text/html", StringComparison.OrdinalIgnoreCase);
            var isPlain = mediaType.Equals("text/plain", StringComparison.OrdinalIgnoreCase);
            hasHtml |= isHtml;
            if ((isHtml && html is null || isPlain && plain is null) && size <= BodySizeLimit)
            {
                byte[]? bytes = null;
                if (encoded is not null && encoded.Length <= (BodySizeLimit + 2L) / 3 * 4)
                    bytes = GmailEncoding.DecodeBase64Url(encoded);
                else if (serverId is not null)
                {
                    try
                    {
                        bytes = await GetAttachmentDataAsync(id, serverId, ct, BodySizeLimit).ConfigureAwait(false);
                    }
                    catch (GmailHttpException ex) when (ex.Status == HttpStatusCode.NotFound)
                    {
                        // The snippet or another MIME part can still be shown.
                    }
                }

                if (bytes is { Length: <= BodySizeLimit })
                {
                    var text = GmailEncoding.DecodeText(bytes, partHeaders.GetValueOrDefault("Content-Type"));
                    if (isHtml)
                        html = text;
                    else
                        plain = text;
                }
            }

            var index = 0;
            foreach (var child in GmailEncoding.Array(part, "parts"))
                await ReadPartAsync(child, $"{partIndex}.{index++}").ConfigureAwait(false);
        }
    }

    private static MailConversation Conversation(string id, IReadOnlyList<GmailMessage> messages, bool full, string? snippet)
    {
        var ordered = messages.OrderBy(message => message.Date).ToArray();
        var latest = ordered.LastOrDefault();
        var sender = ordered.LastOrDefault(message => !message.Labels.Contains("SENT") && !message.Labels.Contains("DRAFT")) ?? latest;
        var labels = ordered.SelectMany(message => message.Labels).ToHashSet(StringComparer.Ordinal);
        var fullyApplied = ordered.FirstOrDefault()?.Labels.ToHashSet(StringComparer.Ordinal) ?? [];
        foreach (var message in ordered.Skip(1))
            fullyApplied.IntersectWith(message.Labels);

        var preview = latest?.Snippet is { Length: > 0 } latestSnippet ? latestSnippet : WebUtility.HtmlDecode(snippet ?? "");
        return new MailConversation(id, latest?.Subject ?? "", sender?.From ?? "", preview,
            latest?.Date ?? DateTimeOffset.MinValue, labels.ToArray(), labels.Contains("UNREAD"), labels.Contains("STARRED"),
            labels.Contains("INBOX"), labels.Contains("TRASH"), ordered.Any(message => message.HasAttachments),
            full ? ordered.Select(message => message.AsMailMessage()).ToArray() : null,
            FullyAppliedLabelIds: fullyApplied.ToArray());
    }

    private async Task<object> BuildMessageAsync(MailDraft draft, bool sending, CancellationToken ct)
    {
        var attachments = new List<(MailAttachment File, byte[] Content)>();
        foreach (var attachment in draft.Attachments ?? [])
        {
            ct.ThrowIfCancellationRequested();
            attachments.Add((attachment, await GetAttachmentAsync(attachment, ct).ConfigureAwait(false)));
        }

        var raw = GmailEncoding.EncodeDraft(Account.Address, draft, sending, attachments);
        return string.IsNullOrWhiteSpace(draft.ThreadId) || string.IsNullOrWhiteSpace(draft.InReplyTo)
            ? new { raw }
            : new { raw, threadId = Id(draft.ThreadId) };
    }

    private async Task<string> WriteDraftAsync(string? id, object message, CancellationToken ct)
    {
        var create = string.IsNullOrEmpty(id);
        using var response = await RequestAsync(create ? HttpMethod.Post : HttpMethod.Put,
            create ? "drafts" : $"drafts/{Id(id!)}", ct, payload: new { message }).ConfigureAwait(false);
        return GmailEncoding.Value(response.RootElement, "id")
            ?? throw new InvalidOperationException("Gmail did not return the saved draft’s identifier.");
    }

    private async Task<GmailInboxChange> GetHistoryBaselineAsync(bool requiresRefresh, CancellationToken ct)
    {
        using var response = await RequestAsync(HttpMethod.Get, "profile", ct).ConfigureAwait(false);
        return new GmailInboxChange(ReadHistoryId(response.RootElement), 0, requiresRefresh);
    }

    private static string ReadHistoryId(JsonElement response) =>
        GmailEncoding.Value(response, "historyId") is { Length: > 0 } id
            ? id
            : throw new InvalidOperationException("Gmail did not return its mailbox history position.");

    private async Task<JsonDocument> RequestAsync(HttpMethod method, string path, CancellationToken ct,
        IEnumerable<KeyValuePair<string, string>>? query = null, object? payload = null)
    {
        using var response = await SendWithRefreshAsync(method, path, ct, query, payload).ConfigureAwait(false);
        return await GmailAccounts.ReadJsonAsync(response, ct).ConfigureAwait(false);
    }

    private async Task RequestWithoutResultAsync(HttpMethod method, string path, CancellationToken ct, object? payload = null)
    {
        using var response = await SendWithRefreshAsync(method, path, ct, null, payload).ConfigureAwait(false);
    }

    private async Task<HttpResponseMessage> SendWithRefreshAsync(HttpMethod method, string path, CancellationToken ct,
        IEnumerable<KeyValuePair<string, string>>? query, object? payload)
    {
        var endpoint = new UriBuilder(new Uri(BaseUri, path));
        if (query is not null)
            endpoint.Query = GmailEncoding.Query(query);

        var token = await accounts.GetAccessTokenAsync(Account.Id, null, ct).ConfigureAwait(false);
        var response = await SendAsync(token).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.Unauthorized)
        {
            response.Dispose();
            token = await accounts.GetAccessTokenAsync(Account.Id, token, ct).ConfigureAwait(false);
            response = await SendAsync(token).ConfigureAwait(false);
        }

        if (response.IsSuccessStatusCode)
            return response;

        var status = response.StatusCode;
        response.Dispose();
        throw new GmailHttpException(status);

        async Task<HttpResponseMessage> SendAsync(string accessToken)
        {
            using var request = new HttpRequestMessage(method, endpoint.Uri);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            if (payload is not null)
                request.Content = JsonContent.Create(payload);

            return await accounts.SendAsync(request, ct).ConfigureAwait(false);
        }
    }

    private static MailLabel ParseLabel(JsonElement label) =>
        new(GmailEncoding.Value(label, "id") ?? throw new InvalidOperationException("Gmail returned a label without an identifier."),
            GmailEncoding.Value(label, "name") ?? "",
            GmailEncoding.Value(GmailEncoding.Property(label, "color"), "backgroundColor"),
            GmailEncoding.Value(label, "labelListVisibility") == "labelHide",
            GmailEncoding.Value(GmailEncoding.Property(label, "color"), "textColor"));

    private static double LinearChannel(int value)
    {
        var normalized = value / 255d;
        return normalized <= 0.04045 ? normalized / 12.92 : Math.Pow((normalized + 0.055) / 1.055, 2.4);
    }

    private static string? CategoryLabel(string? category) => category switch
    {
        "Primary" => "CATEGORY_PERSONAL",
        "Social" => "CATEGORY_SOCIAL",
        "Promotions" => "CATEGORY_PROMOTIONS",
        "Updates" => "CATEGORY_UPDATES",
        "Forums" => "CATEGORY_FORUMS",
        _ => null
    };

    private static string ThreadPath(string id) => $"threads/{Id(id)}";

    private static string Id(string id)
    {
        if (id.Length is 0 or > 4096 || id.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('-' or '_')))
            throw new InvalidOperationException("Gmail returned an invalid identifier.");

        return id;
    }

    private sealed record GmailMessage(string Id, IReadOnlyList<string> Labels, DateTimeOffset Date, string From,
        string To, string Cc, string Bcc, string Subject, string Snippet, string Text, string? Html, bool HasHtml,
        bool HasAttachments, IReadOnlyList<MailAttachment> Attachments, string? MessageId, string? InReplyTo,
        string? References, string? ReplyTo)
    {
        public MailMessage AsMailMessage() => new(Id, From, To, Cc, Date, Text, Html, Attachments, MessageId, References, ReplyTo);
    }

    private sealed class GmailHttpException(HttpStatusCode status) : Exception(status switch
    {
        HttpStatusCode.Unauthorized => "Google needs you to sign in again. Reconnect the Gmail account.",
        HttpStatusCode.Forbidden => "Google denied Gmail access. Check that the Gmail API is enabled and access was granted.",
        HttpStatusCode.NotFound => "Gmail no longer has this item. Refresh the mailbox and try again.",
        HttpStatusCode.TooManyRequests => "Gmail is limiting requests. Try again in a moment.",
        _ => $"Gmail returned an error (HTTP {(int)status})."
    })
    {
        public HttpStatusCode Status { get; } = status;
    }
}
