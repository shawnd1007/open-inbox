using System.Diagnostics;
using System.Net;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Documents;
using System.Windows.Media;

namespace OpenInbox.Windows.Views;

internal static partial class MailTextDocument
{
    internal static string ToPlainText(string html)
    {
        var (body, quote) = new HtmlReader().Read(html);
        var text = new TextRange(body.ContentStart, body.ContentEnd).Text.TrimEnd();
        if (quote is null)
            return text;

        var quoted = new TextRange(quote.ContentStart, quote.ContentEnd).Text.TrimEnd();
        return text.Length == 0 ? quoted : $"{text}\n\n{quoted}";
    }

    internal static (FlowDocument Body, FlowDocument? Quote) Create(string? text, string? html)
    {
        if (!string.IsNullOrWhiteSpace(html))
        {
            var formatted = new HtmlReader().Read(html);
            if (formatted.Body.Blocks.Count > 0 || formatted.Quote is not null)
                return formatted;
        }

        var normalized = (text ?? "").ReplaceLineEndings("\n").Trim('\n');
        var quote = QuoteStart().Match(normalized);
        if (quote.Success && !string.IsNullOrWhiteSpace(normalized[..quote.Index]))
            return (PlainDocument(normalized[..quote.Index].TrimEnd()), PlainDocument(normalized[quote.Index..]));

        return (PlainDocument(string.IsNullOrEmpty(normalized) ? "No readable text in this message." : normalized), null);
    }

    private static FlowDocument PlainDocument(string text)
    {
        var document = NewDocument();
        foreach (var block in text.Split("\n\n", StringSplitOptions.None))
        {
            var paragraph = NewParagraph();
            var index = 0;
            foreach (Match match in WebLink().Matches(block))
            {
                var value = match.Value.TrimEnd('.', ',', ';', ':', '!', '?', ')', ']');
                if (UserLink(value) is not { } uri)
                    continue;

                paragraph.Inlines.Add(new Run(block[index..match.Index]));
                paragraph.Inlines.Add(Link(uri, new Run(value)));
                index = match.Index + value.Length;
            }

            paragraph.Inlines.Add(new Run(block[index..]));
            document.Blocks.Add(paragraph);
        }

        return document;
    }

    private static FlowDocument NewDocument() => new() { PagePadding = new Thickness(0) };

    private static Paragraph NewParagraph(int indentation = 0) => new()
    {
        Margin = new Thickness(indentation, 0, 0, 10),
        LineHeight = 20
    };

    private static Uri? UserLink(string value)
    {
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri))
            return null;

        return uri.Scheme switch
        {
            "http" or "https" when uri.Host.Length > 0 && uri.UserInfo.Length == 0 => uri,
            "mailto" when uri.UserInfo.Length > 0 && uri.Host.Length > 0 => uri,
            _ => null
        };
    }

    private static Hyperlink Link(Uri uri, Run content)
    {
        var link = new Hyperlink(content) { NavigateUri = uri, ToolTip = uri.AbsoluteUri };
        link.SetResourceReference(TextElement.ForegroundProperty, "AccentBrush");
        link.RequestNavigate += (sender, args) =>
        {
            args.Handled = true;
            try
            {
                Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
            }
            catch (System.ComponentModel.Win32Exception)
            {
                MessageBox.Show("Windows couldn't open this link.", "Open Inbox", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        };
        return link;
    }

    private static string? Attribute(string attributes, string name)
    {
        foreach (Match match in HtmlAttribute().Matches(attributes))
        {
            if (!match.Groups[1].Value.Equals(name, StringComparison.OrdinalIgnoreCase))
                continue;

            var value = match.Groups.Cast<Group>().Skip(2).FirstOrDefault(group => group.Success)?.Value ?? "";
            return WebUtility.HtmlDecode(value);
        }

        return null;
    }

    // Only the text and typography needed by the mail reader become WPF objects.
    // No HTML, CSS, or message-supplied content is given to a browser or XAML parser.
    private sealed class HtmlReader
    {
        private static readonly HashSet<string> Ignored = new(StringComparer.Ordinal)
        {
            "head", "title", "script", "style", "noscript", "template", "svg", "math", "iframe", "object", "audio", "video"
        };

        private static readonly HashSet<string> Blocks = new(StringComparer.Ordinal)
        {
            "address", "article", "aside", "blockquote", "dd", "div", "dl", "dt", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
            "header", "li", "main", "ol", "p", "pre", "section", "table", "tr", "ul"
        };

        private static readonly HashSet<string> Inline = new(StringComparer.Ordinal)
        {
            "a", "b", "code", "em", "i", "s", "strike", "strong", "td", "th", "u"
        };

        private static readonly HashSet<string> Void = new(StringComparer.Ordinal)
        {
            "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"
        };

        private readonly FlowDocument body = NewDocument();
        private readonly FlowDocument quote = NewDocument();
        private readonly List<HtmlFrame> frames = [];
        private Paragraph? paragraph;
        private bool followsWhitespace = true;
        private string? ignoredTag;
        private int quoteDepth;

        internal (FlowDocument Body, FlowDocument? Quote) Read(string html)
        {
            var index = 0;
            foreach (Match match in HtmlToken().Matches(html))
            {
                if (ignoredTag is null)
                    AddText(html[index..match.Index]);

                index = match.Index + match.Length;
                var name = match.Groups[2].Value.ToLowerInvariant();
                var closing = match.Groups[1].Length > 0;
                if (ignoredTag is not null)
                {
                    if (closing && name == ignoredTag)
                        ignoredTag = null;
                    continue;
                }

                if (name.Length == 0)
                    continue;

                if (closing)
                    Close(name);
                else
                    Open(name, match.Groups[3].Value, match.Value.EndsWith("/>", StringComparison.Ordinal));
            }

            if (ignoredTag is null)
                AddText(html[index..]);

            return (body, quote.Blocks.Count == 0 ? null : quote);
        }

        private void Open(string name, string attributes, bool selfClosing)
        {
            if (Ignored.Contains(name) || Attribute(attributes, "hidden") is not null ||
                HiddenStyle().IsMatch(Attribute(attributes, "style") ?? ""))
            {
                if (!selfClosing && !Void.Contains(name))
                    ignoredTag = name;
                return;
            }

            var classes = (Attribute(attributes, "class") ?? "").Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            var isQuote = (body.Blocks.Count > 0 || quoteDepth > 0) &&
                (name == "blockquote" && string.Equals(Attribute(attributes, "type"), "cite", StringComparison.OrdinalIgnoreCase) ||
                 classes.Any(value => value.Equals("gmail_quote", StringComparison.OrdinalIgnoreCase) ||
                     value.Equals("AppleMailQuote", StringComparison.OrdinalIgnoreCase) ||
                     value.Equals("yahoo_quoted", StringComparison.OrdinalIgnoreCase)));

            if (name is "br" or "hr")
            {
                CurrentParagraph().Inlines.Add(new LineBreak());
                followsWhitespace = true;
                return;
            }

            if (Blocks.Contains(name) || isQuote)
                EndParagraph();

            var uri = name == "a" ? UserLink(Attribute(attributes, "href") ?? "") : null;
            if (!selfClosing && (Blocks.Contains(name) || Inline.Contains(name) || isQuote))
            {
                frames.Add(new HtmlFrame(name, isQuote, uri));
                if (isQuote)
                    quoteDepth++;
            }

            if (name == "li")
            {
                var list = frames.FindLast(frame => frame.Name is "ol" or "ul");
                var marker = list?.Name == "ol" ? $"{++list.ItemNumber}. " : "\u2022 ";
                CurrentParagraph().Inlines.Add(new Run(marker));
            }

            if (name == "img" && Attribute(attributes, "alt") is { Length: > 0 } alternate)
                AddText(alternate);
        }

        private void Close(string name)
        {
            var index = frames.FindLastIndex(frame => frame.Name == name);
            if (index < 0)
                return;

            if (Blocks.Contains(name) || frames[index].IsQuote)
                EndParagraph();

            if (name is "td" or "th" && paragraph is not null)
                paragraph.Inlines.Add(new Run("   "));

            for (var current = frames.Count - 1; current >= index; current--)
            {
                if (frames[current].IsQuote)
                    quoteDepth--;
            }

            frames.RemoveRange(index, frames.Count - index);
        }

        private void AddText(string source)
        {
            if (source.Length == 0)
                return;

            var text = WebUtility.HtmlDecode(source);
            var fixedWidth = frames.Any(frame => frame.Name is "code" or "pre");
            if (!fixedWidth)
            {
                text = HtmlWhitespace().Replace(text, " ");
                if (followsWhitespace)
                    text = text.TrimStart(' ');
            }

            if (text.Length == 0)
                return;

            followsWhitespace = char.IsWhiteSpace(text[^1]);
            var run = new Run(text);
            var heading = frames.FindLast(frame => frame.Name is "h1" or "h2" or "h3" or "h4" or "h5" or "h6");
            if (heading is not null || frames.Any(frame => frame.Name is "b" or "strong" or "th"))
                run.FontWeight = FontWeights.SemiBold;
            if (heading is not null)
                run.FontSize = heading.Name is "h1" or "h2" ? 20 : 16;
            if (frames.Any(frame => frame.Name is "em" or "i"))
                run.FontStyle = FontStyles.Italic;
            if (frames.Any(frame => frame.Name == "u"))
                run.TextDecorations = TextDecorations.Underline;
            if (frames.Any(frame => frame.Name is "s" or "strike"))
                run.TextDecorations = TextDecorations.Strikethrough;
            if (fixedWidth)
                run.FontFamily = new FontFamily("Consolas");

            var inlines = CurrentParagraph().Inlines;
            var activeLink = frames.FindLast(frame => frame.Name == "a");
            if (activeLink?.Link is not { } uri)
                inlines.Add(run);
            else if (inlines.LastInline is Hyperlink previous && previous.NavigateUri == uri)
                previous.Inlines.Add(run);
            else
                inlines.Add(Link(uri, run));
        }

        private Paragraph CurrentParagraph()
        {
            if (paragraph is null)
            {
                var indentation = Math.Min(frames.Count(frame => frame.Name is "ul" or "ol" ||
                    frame.Name == "blockquote" && !frame.IsQuote) * 18, 90);
                paragraph = NewParagraph(indentation);
                (quoteDepth > 0 ? quote : body).Blocks.Add(paragraph);
            }

            return paragraph;
        }

        private void EndParagraph()
        {
            paragraph = null;
            followsWhitespace = true;
        }

        private sealed record HtmlFrame(string Name, bool IsQuote, Uri? Link)
        {
            internal int ItemNumber { get; set; }
        }
    }

    [GeneratedRegex("(?i)\\b(?:https?://|mailto:)[^\\s<>\"']+")]
    private static partial Regex WebLink();

    [GeneratedRegex("(?im)^(?:On [^\\n]*(?:\\n[^\\n]+){0,2} wrote:[ \\t]*\\n(?=[ \\t]*>)|-----Original Message-----[ \\t]*$|---------- Forwarded message ---------[ \\t]*$|Begin forwarded message:[ \\t]*$)")]
    private static partial Regex QuoteStart();

    [GeneratedRegex("<!--[\\s\\S]*?(?:-->|\\z)|<![^>]*>|<(/?)([A-Za-z][A-Za-z0-9:_-]*)((?:[^<>'\"]|'[^']*'|\"[^\"]*\")*)>")]
    private static partial Regex HtmlToken();

    [GeneratedRegex("([^\\s=/'\"<>]+)(?:\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+)))?")]
    private static partial Regex HtmlAttribute();

    [GeneratedRegex("[\\t\\r\\n\\f ]+")]
    private static partial Regex HtmlWhitespace();

    [GeneratedRegex("(?i)(?:^|;)\\s*(?:display\\s*:\\s*none|visibility\\s*:\\s*hidden)\\s*(?:!important\\s*)?(?:;|$)")]
    private static partial Regex HiddenStyle();
}
