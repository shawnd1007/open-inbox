using System.IO;
using System.Net.Mail;
using System.Text;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using Microsoft.Win32;

namespace OpenInbox.Windows.Views;

public sealed record LabelPill(string Title, Brush Background, Brush Foreground);

public partial class MessagePane : UserControl
{
    private static readonly AccountSwatch[] SenderSwatches = [AccountSwatch.Purple, AccountSwatch.Teal,
        AccountSwatch.Orange, AccountSwatch.Green, AccountSwatch.Rose, AccountSwatch.Amber, AccountSwatch.Blue];
    private readonly List<(Border Frame, TextBlock Initials, AccountSwatch? Swatch)> avatars = [];
    private bool darkAppearance;

    public MessagePane() => InitializeComponent();

    public event Action<MailMessage>? ReplyRequested;
    public event Action<MailMessage>? ReplyAllRequested;
    public event Action<MailMessage>? ForwardRequested;

    public static string PlainTextFromHtml(string html) => MailTextDocument.ToPlainText(html);

    public void ShowStatus(string title, string? detail = null)
    {
        MessagesPanel.Children.Clear();
        avatars.Clear();
        ConversationPanel.Visibility = Visibility.Collapsed;
        StatusTitle.Text = title;
        StatusDetail.Text = detail ?? "";
        StatusDetail.Visibility = string.IsNullOrWhiteSpace(detail) ? Visibility.Collapsed : Visibility.Visible;
        StatusPanel.Visibility = Visibility.Visible;
    }

    public void ShowConversation(MailConversation? conversation, IMailbox? mailbox, Brush? accountAccent = null,
        IEnumerable<LabelPill>? labels = null, bool dark = false)
    {
        if (conversation is null)
        {
            ShowStatus("Select a conversation");
            return;
        }

        MessagesPanel.Children.Clear();
        avatars.Clear();
        MessageScroll.ScrollToTop();
        StatusPanel.Visibility = Visibility.Collapsed;
        ConversationPanel.Visibility = Visibility.Visible;
        SubjectText.Text = string.IsNullOrWhiteSpace(conversation.Subject) ? "(No subject)" : conversation.Subject;

        var messages = conversation.Messages ?? [];
        var count = messages.Count == 1 ? "1 message" : $"{messages.Count} messages";
        DetailsText.Text = mailbox is null ? count : $"{mailbox.Account.Address}  ·  {count}";
        SetConversationLabels(labels ?? []);
        SetAppearance(accountAccent, dark);

        if (messages.Count == 0)
        {
            MessagesPanel.Children.Add(Text("No messages in this conversation.", "MutedBrush"));
            return;
        }

        for (var index = 0; index < messages.Count; index++)
            MessagesPanel.Children.Add(CreateMessageCard(messages[index], mailbox, index == messages.Count - 1));
    }

    public void SetConversationLabels(IEnumerable<LabelPill> labels)
    {
        var pills = labels.ToArray();
        ReaderLabels.ItemsSource = pills;
        ReaderLabels.Visibility = pills.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    public void SetAppearance(Brush? accountAccent, bool dark)
    {
        darkAppearance = dark;
        AccountMarker.Fill = accountAccent;
        AccountMarker.Visibility = accountAccent is null ? Visibility.Collapsed : Visibility.Visible;
        foreach (var (frame, initials, swatch) in avatars)
            ColorAvatar(frame, initials, swatch);
    }

    private Border CreateMessageCard(MailMessage message, IMailbox? mailbox, bool expanded)
    {
        var sender = SenderName(message.From);
        var date = message.Date == default ? "" : message.Date.ToLocalTime().ToString("g");
        var header = new DockPanel { Margin = new Thickness(0, 0, 9, 0), LastChildFill = true };
        var initials = new TextBlock
        {
            Text = Initials(sender), FontSize = 11, FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center
        };
        var avatar = new Border
        {
            Width = 34, Height = 34, CornerRadius = new CornerRadius(17),
            Margin = new Thickness(0, 0, 10, 0), VerticalAlignment = VerticalAlignment.Center,
            BorderThickness = new Thickness(1), Child = initials
        };
        var swatch = SenderSwatch(message.From, mailbox?.Account.Address);
        avatars.Add((avatar, initials, swatch));
        ColorAvatar(avatar, initials, swatch);
        DockPanel.SetDock(avatar, Dock.Left);
        header.Children.Add(avatar);

        var dateText = Text(date, "MutedBrush", 11);
        dateText.Margin = new Thickness(12, 4, 0, 0);
        DockPanel.SetDock(dateText, Dock.Right);
        header.Children.Add(dateText);

        var identity = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var name = Text(sender, "TextBrush", 13);
        name.FontWeight = FontWeights.SemiBold;
        identity.Children.Add(name);
        var description = Text("", "MutedBrush", 12);
        description.MaxWidth = 380;
        description.TextTrimming = TextTrimming.CharacterEllipsis;
        description.TextWrapping = TextWrapping.NoWrap;
        identity.Children.Add(description);
        header.Children.Add(identity);

        var expander = new Expander { Header = header, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        expander.SetResourceReference(ForegroundProperty, "TextBrush");
        AutomationProperties.SetName(expander, $"Message from {sender}");

        var preview = string.Join(' ', message.Text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Take(30));
        if (preview.Length == 0 && message.Attachments.Count > 0)
            preview = message.Attachments.Count == 1 ? "1 attachment" : $"{message.Attachments.Count} attachments";

        void UpdateDescription(bool isExpanded)
        {
            description.Text = isExpanded && message.To.Length > 0 ? $"To {message.To}" : preview;
            description.Visibility = description.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }

        expander.Expanded += (_, args) =>
        {
            if (!ReferenceEquals(args.OriginalSource, expander))
                return;
            expander.Content ??= CreateMessageBody(message, mailbox);
            UpdateDescription(true);
        };
        expander.Collapsed += (_, args) =>
        {
            if (ReferenceEquals(args.OriginalSource, expander))
                UpdateDescription(false);
        };
        expander.IsExpanded = expanded;
        UpdateDescription(expanded);

        var card = new Border
        {
            Child = expander, Margin = new Thickness(0, 6, 0, 5), Padding = new Thickness(11, 9, 11, 9),
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(7)
        };
        card.SetResourceReference(Border.BorderBrushProperty, "BorderBrush");
        return card;
    }

    private void ColorAvatar(Border frame, TextBlock initials, AccountSwatch? swatch)
    {
        var accent = swatch is { } value ? AccountColors.SwatchBrush(value, darkAppearance) : (Brush)FindResource("AccentBrush");
        frame.BorderBrush = accent;
        frame.Background = AccountColors.BadgeBackground(accent, solid: false);
        initials.Foreground = AccountColors.BadgeForeground(frame.Background);
    }

    private static AccountSwatch? SenderSwatch(string from, string? account)
    {
        string address = MailAddress.TryCreate(from, out var parsed) ? parsed.Address : from;
        if (address.Equals(account, StringComparison.OrdinalIgnoreCase))
            return null;
        uint hash = 0;
        foreach (byte value in Encoding.UTF8.GetBytes(address.ToLowerInvariant()))
            hash = unchecked(hash * 31 + value);
        return SenderSwatches[hash % SenderSwatches.Length];
    }

    private StackPanel CreateMessageBody(MailMessage message, IMailbox? mailbox)
    {
        var panel = new StackPanel { Margin = new Thickness(27, 13, 7, 3) };
        var details = new StackPanel { Margin = new Thickness(16, 6, 0, 7) };
        AddHeader(details, "From", message.From);
        AddHeader(details, "To", message.To);
        AddHeader(details, "Cc", message.Cc);
        AddHeader(details, "Reply to", message.ReplyTo);
        var headers = new Expander { Header = "Message details", Content = details, Margin = new Thickness(0, 0, 0, 9) };
        headers.SetResourceReference(ForegroundProperty, "MutedBrush");
        panel.Children.Add(headers);

        var (body, quote) = MailTextDocument.Create(message.Text, message.Html);
        panel.Children.Add(ViewDocument(body, "Message body"));
        if (quote is not null)
        {
            var quotedText = new Expander
            {
                Header = "Quoted text", Content = ViewDocument(quote, "Quoted message text"),
                Margin = new Thickness(0, 1, 0, 9)
            };
            quotedText.SetResourceReference(ForegroundProperty, "MutedBrush");
            panel.Children.Add(quotedText);
        }

        if (mailbox is null)
            return panel;

        if (message.Attachments.Count > 0)
        {
            var files = new WrapPanel { Margin = new Thickness(0, 3, 0, 9) };
            AutomationProperties.SetName(files, "Attachments");
            foreach (var attachment in message.Attachments)
            {
                var download = ActionButton(attachment.Name, $"Save {attachment.Name}");
                download.MaxWidth = 290;
                download.Click += async (_, _) => await SaveAttachmentAsync(mailbox, attachment, download);
                files.Children.Add(download);
            }
            panel.Children.Add(files);
        }

        var actions = new WrapPanel { Margin = new Thickness(0, 3, 0, 0) };
        AddAction(actions, "Reply", () => ReplyRequested?.Invoke(message));
        AddAction(actions, "Reply all", () => ReplyAllRequested?.Invoke(message));
        AddAction(actions, "Forward", () => ForwardRequested?.Invoke(message));
        panel.Children.Add(actions);
        return panel;
    }

    private static void AddHeader(Panel panel, string label, string? value)
    {
        if (!string.IsNullOrWhiteSpace(value))
            panel.Children.Add(Text($"{label}: {value}", "MutedBrush", 12));
    }

    private static RichTextBox ViewDocument(FlowDocument document, string accessibleName)
    {
        var box = new RichTextBox(document)
        {
            IsReadOnly = true, IsDocumentEnabled = true, BorderThickness = new Thickness(0),
            Padding = new Thickness(0), FontSize = 14, Background = Brushes.Transparent,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        box.SetResourceReference(ForegroundProperty, "TextBrush");
        AutomationProperties.SetName(box, accessibleName);
        return box;
    }

    private static TextBlock Text(string value, string brush, double size = 13)
    {
        var text = new TextBlock { Text = value, FontSize = size, TextWrapping = TextWrapping.Wrap };
        text.SetResourceReference(TextBlock.ForegroundProperty, brush);
        return text;
    }

    private static Button ActionButton(string label, string? tooltip = null)
    {
        var content = new TextBlock { Text = label, TextTrimming = TextTrimming.CharacterEllipsis };
        var button = new Button { Content = content, ToolTip = tooltip ?? label, Margin = new Thickness(0, 0, 7, 4) };
        button.SetResourceReference(StyleProperty, "QuietButton");
        AutomationProperties.SetName(button, tooltip ?? label);
        return button;
    }

    private static void AddAction(Panel panel, string label, Action invoke)
    {
        var button = ActionButton(label);
        button.Click += (_, _) => invoke();
        panel.Children.Add(button);
    }

    private static string SenderName(string address)
    {
        var end = address.IndexOf('<');
        var name = (end > 0 ? address[..end] : address).Trim(' ', '"');
        return name.Length > 0 ? name : "Unknown sender";
    }

    private static string Initials(string sender)
    {
        var initials = string.Concat(sender.Split([' ', '.', '@', ','], StringSplitOptions.RemoveEmptyEntries)
            .Select(word => word.FirstOrDefault(char.IsLetter)).Where(letter => letter != default).Take(2));
        return initials.Length > 0 ? initials.ToUpperInvariant() : "?";
    }

    private async Task SaveAttachmentAsync(IMailbox mailbox, MailAttachment attachment, Button button)
    {
        var name = Path.GetFileName(attachment.Name);
        var invalid = Path.GetInvalidFileNameChars();
        name = string.Concat(name.Select(character => invalid.Contains(character) ? '_' : character));
        name = name.Trim(' ', '.');
        var dialog = new SaveFileDialog { FileName = name.Length > 0 ? name : "Attachment", Title = "Save attachment" };
        var owner = Window.GetWindow(this);
        if ((owner is null ? dialog.ShowDialog() : dialog.ShowDialog(owner)) != true)
            return;

        button.IsEnabled = false;
        string? tempPath = null;
        try
        {
            var data = await mailbox.GetAttachmentAsync(attachment, CancellationToken.None);
            tempPath = Path.Combine(Path.GetDirectoryName(dialog.FileName)!, $".openinbox-{Guid.NewGuid():N}.tmp");
            await File.WriteAllBytesAsync(tempPath, data);
            File.Move(tempPath, dialog.FileName, overwrite: true);
        }
        catch (Exception error)
        {
            var message = $"Couldn't save the attachment. {error.Message}";
            if (owner is null)
                MessageBox.Show(message, "Open Inbox", MessageBoxButton.OK, MessageBoxImage.Warning);
            else
                MessageBox.Show(owner, message, "Open Inbox", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
        finally
        {
            button.IsEnabled = true;
            if (tempPath is not null && File.Exists(tempPath))
            {
                try { File.Delete(tempPath); }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }
    }
}
