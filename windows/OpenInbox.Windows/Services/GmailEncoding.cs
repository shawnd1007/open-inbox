using System.Globalization;
using System.Net;
using System.Net.Mail;
using System.Text;
using System.Text.RegularExpressions;
using System.Text.Json;

namespace OpenInbox.Windows.Services;

internal static class GmailEncoding
{
    private const string CrLf = "\r\n";
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);
    private static readonly TimeSpan RegexTimeout = TimeSpan.FromMilliseconds(300);
    private static readonly Regex Charset = new("""\bcharset\s*=\s*["']?([-\w.]+)""", RegexOptions.IgnoreCase, RegexTimeout);
    private static readonly Regex EncodedWord = new(@"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?=", RegexOptions.NonBacktracking, RegexTimeout);
    private static readonly Regex MessageIdentifier = new(@"<([^<>@\s]+@[^<>@\s]+)>", RegexOptions.NonBacktracking, RegexTimeout);

    static GmailEncoding() => Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);

    public static string Base64Url(byte[] data) =>
        Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[]? DecodeBase64Url(string? text)
    {
        if (text is null)
            return null;

        var standard = text.Replace('-', '+').Replace('_', '/').TrimEnd('=');
        var padding = (4 - standard.Length % 4) % 4;
        try
        {
            return Convert.FromBase64String(standard + new string('=', padding));
        }
        catch (FormatException)
        {
            return null;
        }
    }

    public static string Query(IEnumerable<KeyValuePair<string, string>> values) =>
        string.Join("&", values.Select(item => $"{Uri.EscapeDataString(item.Key)}={Uri.EscapeDataString(item.Value)}"));

    public static JsonElement Property(JsonElement value, string name) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(name, out var property) ? property : default;

    public static string? Value(JsonElement element, string name)
    {
        var property = Property(element, name);
        return property.ValueKind == JsonValueKind.String ? property.GetString() : null;
    }

    public static long? Int64(JsonElement element, string name)
    {
        var property = Property(element, name);
        return property.ValueKind == JsonValueKind.Number && property.TryGetInt64(out var value) ? value : null;
    }

    public static IEnumerable<JsonElement> Array(JsonElement element, string name)
    {
        var property = Property(element, name);
        return property.ValueKind == JsonValueKind.Array ? property.EnumerateArray() : [];
    }

    public static Dictionary<string, string> Headers(JsonElement part)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var header in Array(part, "headers"))
        {
            var name = Value(header, "name");
            var value = Value(header, "value");
            if (name is not null && value is not null)
                result.TryAdd(name, Unfold(value));
        }

        return result;
    }

    public static string DecodeHeader(string? input)
    {
        if (string.IsNullOrEmpty(input))
            return "";

        var result = new StringBuilder();
        var previousEnd = 0;
        var previousEncoded = false;
        foreach (Match match in EncodedWord.Matches(input))
        {
            var data = match.Groups[2].Value.Equals("B", StringComparison.OrdinalIgnoreCase)
                ? DecodeBase64Url(match.Groups[3].Value)
                : DecodeQuotedHeader(match.Groups[3].Value);
            var gap = input[previousEnd..match.Index];
            if (!(previousEncoded && data is not null && string.IsNullOrWhiteSpace(gap)))
                result.Append(gap);

            result.Append(data is null ? match.Value : DecodeText(data, $"charset={match.Groups[1].Value}"));
            previousEncoded = data is not null;
            previousEnd = match.Index + match.Length;
        }

        return result.Append(input.AsSpan(previousEnd)).ToString();
    }

    private static byte[]? DecodeQuotedHeader(string value)
    {
        var bytes = new List<byte>();
        for (var i = 0; i < value.Length; i++)
        {
            var letter = value[i];
            if (letter == '_')
                bytes.Add((byte)' ');
            else if (letter == '=')
            {
                if (i + 2 >= value.Length || !byte.TryParse(value.AsSpan(i + 1, 2),
                    NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var code))
                    return null;

                bytes.Add(code);
                i += 2;
            }
            else if (char.IsAscii(letter))
                bytes.Add((byte)letter);
            else
                return null;
        }

        return bytes.ToArray();
    }

    public static string DecodeText(byte[] data, string? contentType)
    {
        if (contentType is not null)
        {
            var match = Charset.Match(contentType);
            if (match.Success)
            {
                try
                {
                    return Encoding.GetEncoding(match.Groups[1].Value).GetString(data).TrimStart('\uFEFF');
                }
                catch (ArgumentException)
                {
                    // Use the UTF-8 and Windows fallback for an unknown encoding label.
                }
                catch (NotSupportedException)
                {
                    // Use the UTF-8 and Windows fallback for an unavailable encoding.
                }
            }
        }

        try
        {
            return StrictUtf8.GetString(data).TrimStart('\uFEFF');
        }
        catch (DecoderFallbackException)
        {
            return Encoding.GetEncoding(1252).GetString(data);
        }
    }

    public static DateTimeOffset MessageDate(string? internalDate, string? header)
    {
        if (long.TryParse(internalDate, CultureInfo.InvariantCulture, out var timestamp) &&
            timestamp is >= -62135596800000 and <= 253402300799999)
        {
            return DateTimeOffset.FromUnixTimeMilliseconds(timestamp);
        }

        var date = header is null ? null : Regex.Replace(header, @"\([^()]*\)", "", RegexOptions.NonBacktracking, RegexTimeout);
        return DateTimeOffset.TryParse(date, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var parsed)
            ? parsed
            : DateTimeOffset.MinValue;
    }

    public static string? HtmlToText(string? html)
    {
        if (string.IsNullOrWhiteSpace(html))
            return null;

        try
        {
            var clean = Regex.Replace(html, @"<!--.*?-->|<(head|script|style|template)\b[^>]*>.*?</\1\s*>",
                "", RegexOptions.IgnoreCase | RegexOptions.Singleline, RegexTimeout);
            clean = Regex.Replace(clean, @"<br\b[^>]*>|</(?:div|p|li|tr|h[1-6]|blockquote|section)\s*>",
                "\n", RegexOptions.IgnoreCase | RegexOptions.NonBacktracking, RegexTimeout);
            clean = WebUtility.HtmlDecode(Regex.Replace(clean, @"<[^>]*>", "", RegexOptions.NonBacktracking, RegexTimeout));
            clean = Regex.Replace(clean, @"[^\S\n]+", " ", RegexOptions.NonBacktracking, RegexTimeout);
            clean = Regex.Replace(clean, @" *\n *", "\n", RegexOptions.NonBacktracking, RegexTimeout);
            clean = Regex.Replace(clean, @"\n{3,}", "\n\n", RegexOptions.NonBacktracking, RegexTimeout).Trim();
            return clean.Length > 0 ? clean : null;
        }
        catch (RegexMatchTimeoutException)
        {
            return null;
        }
    }

    public static string DefaultName(string mediaType) => mediaType.ToLowerInvariant() switch
    {
        "image/jpeg" => "image.jpg",
        "image/png" => "image.png",
        "image/gif" => "image.gif",
        "image/webp" => "image.webp",
        "application/pdf" => "attachment.pdf",
        "text/plain" => "attachment.txt",
        _ => "attachment"
    };

    public static string EncodeDraft(string from, MailDraft draft, bool sending,
        IReadOnlyList<(MailAttachment File, byte[] Content)> attachments)
    {
        var to = Mailboxes(draft.To, "To");
        var cc = Mailboxes(draft.Cc, "Cc");
        var bcc = Mailboxes(draft.Bcc, "Bcc");
        if (sending && to.Count + cc.Count + bcc.Count == 0)
            throw new InvalidOperationException("Add a recipient before sending.");

        ValidateHeader(draft.Subject, "Subject");
        if (attachments.Sum(attachment => (long)attachment.Content.Length) > 25L * 1024 * 1024)
            throw new InvalidOperationException("Gmail supports up to 25 MB of attachments in one message.");

        var message = new StringBuilder();
        AddHeader("From", RenderMailbox(new MailAddress(from)));
        AddHeader("Date", DateTimeOffset.UtcNow.ToString("ddd, dd MMM yyyy HH:mm:ss '+0000'", CultureInfo.InvariantCulture));
        AddHeader("Subject", EncodeWords(draft.Subject));
        AddHeader("MIME-Version", "1.0");
        if (to.Count > 0)
            AddHeader("To", string.Join("," + CrLf + " ", to));
        if (cc.Count > 0)
            AddHeader("Cc", string.Join("," + CrLf + " ", cc));
        if (bcc.Count > 0)
            AddHeader("Bcc", string.Join("," + CrLf + " ", bcc));

        if (!string.IsNullOrWhiteSpace(draft.InReplyTo))
        {
            var parent = NormalizeMessageId(draft.InReplyTo);
            var references = MessageIdentifier.Matches(draft.References ?? "")
                .Select(match => NormalizeMessageId(match.Value))
                .Where(id => id != parent)
                .Distinct(StringComparer.Ordinal)
                .TakeLast(30)
                .Append(parent);
            AddHeader("In-Reply-To", parent);
            AddHeader("References", string.Join(CrLf + " ", references));
        }

        if (attachments.Count == 0)
            AppendPlainText();
        else
        {
            var boundary = "OpenInbox_" + Guid.NewGuid().ToString("N");
            AddHeader("Content-Type", $"multipart/mixed; boundary=\"{boundary}\"");
            message.Append(CrLf).Append("--").Append(boundary).Append(CrLf);
            AppendPlainText();
            foreach (var (file, content) in attachments)
            {
                var mediaType = Regex.IsMatch(file.MediaType, @"\A[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+\z",
                    RegexOptions.NonBacktracking, RegexTimeout) ? file.MediaType : "application/octet-stream";
                message.Append("--").Append(boundary).Append(CrLf);
                AddHeader("Content-Type", mediaType);
                AddHeader("Content-Transfer-Encoding", "base64");
                AddHeader("Content-Disposition", FilenameParameter(file.Name));
                message.Append(CrLf).Append(Convert.ToBase64String(content, Base64FormattingOptions.InsertLineBreaks)).Append(CrLf);
            }

            message.Append("--").Append(boundary).Append("--").Append(CrLf);
        }

        return Base64Url(Encoding.UTF8.GetBytes(message.ToString()));

        void AddHeader(string name, string value) => message.Append(name).Append(": ").Append(value).Append(CrLf);

        void AppendPlainText()
        {
            AddHeader("Content-Type", "text/plain; charset=UTF-8");
            AddHeader("Content-Transfer-Encoding", "base64");
            var body = Encoding.UTF8.GetBytes(draft.Body.ReplaceLineEndings(CrLf));
            message.Append(CrLf).Append(Convert.ToBase64String(body, Base64FormattingOptions.InsertLineBreaks)).Append(CrLf);
        }
    }

    private static IReadOnlyList<string> Mailboxes(string values, string name)
    {
        if (string.IsNullOrWhiteSpace(values))
            return [];

        ValidateHeader(values, name);
        try
        {
            var addresses = new MailAddressCollection();
            addresses.Add(values);
            return addresses.Select(RenderMailbox).ToArray();
        }
        catch (Exception ex) when (ex is FormatException or ArgumentException)
        {
            throw new InvalidOperationException($"Enter valid email addresses in {name}.");
        }
    }

    private static string RenderMailbox(MailAddress mailbox)
    {
        var domain = new IdnMapping().GetAscii(mailbox.Host);
        if (mailbox.User.Any(c => !char.IsAscii(c) || char.IsControl(c)) || mailbox.User.Length > 64 ||
            mailbox.User.Length + domain.Length + 1 > 254 || !domain.Contains('.'))
        {
            throw new FormatException();
        }

        var address = $"{mailbox.User}@{domain}";
        return string.IsNullOrWhiteSpace(mailbox.DisplayName)
            ? address
            : $"{EncodeWords(mailbox.DisplayName)} <{address}>";
    }

    private static string NormalizeMessageId(string value)
    {
        var trimmed = value.Trim().Trim('<', '>');
        if (trimmed.Length > 850 || !trimmed.Contains('@') ||
            trimmed.Any(c => c is < (char)33 or > (char)126 or '<' or '>'))
        {
            throw new InvalidOperationException("This message does not have a usable reply identifier.");
        }

        return $"<{trimmed}>";
    }

    private static string EncodeWords(string value)
    {
        if (value.Length == 0)
            return "";

        var result = new List<string>();
        var chunk = new StringBuilder();
        var byteCount = 0;
        foreach (var rune in value.EnumerateRunes())
        {
            if (byteCount + rune.Utf8SequenceLength > 42)
            {
                result.Add(EncodeChunk());
                chunk.Clear();
                byteCount = 0;
            }

            chunk.Append(rune.ToString());
            byteCount += rune.Utf8SequenceLength;
        }

        result.Add(EncodeChunk());
        return string.Join(CrLf + " ", result);

        string EncodeChunk() => $"=?UTF-8?B?{Convert.ToBase64String(Encoding.UTF8.GetBytes(chunk.ToString()))}?=";
    }

    private static string FilenameParameter(string filename)
    {
        var safe = new string(filename.Where(c => !char.IsControl(c) && c is not ('\\' or '/')).ToArray());
        if (string.IsNullOrWhiteSpace(safe))
            safe = "attachment";

        var fallback = new string(safe.Select(c => char.IsAscii(c) && c != '"' ? c : '_').Take(60).ToArray());
        if (fallback == safe)
            return $"attachment; filename=\"{fallback}\"";

        var result = new StringBuilder($"attachment; filename=\"{fallback}\"");
        var sections = Encoding.UTF8.GetBytes(safe).Chunk(14);
        var index = 0;
        foreach (var section in sections)
        {
            result.Append(';').Append(CrLf).Append(" filename*").Append(index).Append("*=");
            if (index == 0)
                result.Append("utf-8''");

            foreach (var value in section)
                result.Append('%').Append(value.ToString("X2", CultureInfo.InvariantCulture));

            index++;
        }

        return result.ToString();
    }

    private static string Unfold(string value) =>
        Regex.Replace(value, @"\r?\n[ \t]+", " ", RegexOptions.NonBacktracking, RegexTimeout);

    private static void ValidateHeader(string value, string name)
    {
        if (value.Any(char.IsControl))
            throw new InvalidOperationException($"Remove line breaks or control characters from {name}.");
    }
}
