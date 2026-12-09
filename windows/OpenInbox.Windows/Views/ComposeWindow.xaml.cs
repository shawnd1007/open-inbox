using System.ComponentModel;
using System.IO;
using System.Net.Mail;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Microsoft.Win32;

namespace OpenInbox.Windows.Views;

public partial class ComposeWindow : Window
{
    private const long AttachmentLimit = 25_000_000;

    private static readonly string[] SampleRecipients =
    [
        "Avery Cole <avery.cole@example.net>", "Imani Reed <imani@northbank.example.com>",
        "Maya Chen <maya@northbank.example.com>", "Sam Rivera <sam@bayview.example.org>"
    ];

    private readonly IMailbox initialMailbox;
    private readonly bool lockAccount;
    private readonly IReadOnlyDictionary<string, IReadOnlyList<string>> suggestions;
    private readonly Func<MailAccount, Brush>? accountAccent;
    private readonly List<MailAttachment> attachments;
    private MailDraft original;
    private string originalAccountId;
    private bool initialized;
    private bool busy;
    private bool sent;
    private bool acceptingSuggestion;

    public ComposeWindow(IReadOnlyList<IMailbox> mailboxes, IMailbox selected, MailDraft initial, bool lockAccount,
        IReadOnlyDictionary<string, IReadOnlyList<string>>? suggestions = null, Func<MailAccount, Brush>? accountAccent = null)
    {
        initialMailbox = selected;
        this.lockAccount = lockAccount;
        this.suggestions = suggestions ?? new Dictionary<string, IReadOnlyList<string>>();
        this.accountAccent = accountAccent;
        original = initial;
        originalAccountId = selected.Account.Id;
        attachments = initial.Attachments?.ToList() ?? [];

        InitializeComponent();
        SenderBox.ItemsSource = selected.Account.IsSample
            ? new[] { selected }
            : mailboxes.Where(mailbox => !mailbox.Account.IsSample).Prepend(selected)
                .DistinctBy(mailbox => mailbox.Account.Id).ToArray();
        SenderBox.SelectedItem = selected;
        Title = selected.Account.IsSample ? "Sample message" : initial.Id is not null ? "Edit draft"
            : initial.InReplyTo is not null ? "Reply" : "New message";
        ToBox.Text = initial.To;
        CcBox.Text = initial.Cc;
        BccBox.Text = initial.Bcc;
        SubjectBox.Text = initial.Subject;
        BodyBox.Text = initial.Body;
        SetCopyVisibility(initial.Cc.Length > 0 || initial.Bcc.Length > 0);
        initialized = true;
        original = CurrentDraft();
        RefreshSenderAccent();
        RefreshAttachments();
        UpdateControls();
        if (selected.Account.IsSample)
        {
            SendButton.Content = "_Simulate send";
            SendButton.ToolTip = "Simulate send (Ctrl+Enter or Alt+S)";
            SetState("Sample mailbox. Drafts and simulated sends stay on this device for this session.");
        }
    }

    public event Action? MailChanged;
    public string? DraftId => original.Id;
    public string AccountId => SelectedMailbox.Account.Id;

    public void RefreshSenderAccent()
    {
        if (accountAccent is not null)
            SenderAccent.Fill = accountAccent(SelectedMailbox.Account);
    }

    private IMailbox SelectedMailbox => SenderBox.SelectedItem as IMailbox ?? initialMailbox;

    private void WindowLoaded(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(ToBox.Text))
            ToBox.Focus();
        else
        {
            BodyBox.Focus();
            BodyBox.CaretIndex = 0;
        }
    }

    private MailDraft CurrentDraft() => original with
    {
        To = NormalizeAddresses(ToBox.Text),
        Cc = NormalizeAddresses(CcBox.Text),
        Bcc = NormalizeAddresses(BccBox.Text),
        Subject = SubjectBox.Text,
        Body = BodyBox.Text,
        Attachments = attachments.ToArray()
    };

    private void ShowCopies(object sender, RoutedEventArgs e)
    {
        SetCopyVisibility(true);
        CcBox.Focus();
    }

    private void SetCopyVisibility(bool visible)
    {
        CcLabel.Visibility = CcBox.Visibility = BccLabel.Visibility = BccBox.Visibility =
            visible ? Visibility.Visible : Visibility.Collapsed;
        CopyButton.Visibility = visible ? Visibility.Collapsed : Visibility.Visible;
        Grid.SetColumnSpan(ToBox, visible ? 2 : 1);
    }

    private async void ComposeKeyDown(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        var modifiers = Keyboard.Modifiers;
        if (modifiers == ModifierKeys.Control && key == Key.W)
        {
            e.Handled = true;
            if (!e.IsRepeat)
                Close();
            return;
        }
        var save = modifiers == ModifierKeys.Control && key == Key.S;
        var send = (modifiers == ModifierKeys.Control && key == Key.Enter) ||
                   (modifiers == ModifierKeys.Alt && key == Key.S);
        if (!save && !send)
            return;

        e.Handled = true;
        if (!e.IsRepeat && (send ? SendButton.IsEnabled : SaveButton.IsEnabled))
            await SubmitAsync(send);
    }

    private void WindowClosing(object? sender, CancelEventArgs e)
    {
        if (busy)
        {
            e.Cancel = true;
            return;
        }

        var current = CurrentDraft();
        var changed = SelectedMailbox.Account.Id != originalAccountId || current.To != original.To ||
            current.Cc != original.Cc || current.Bcc != original.Bcc || current.Subject != original.Subject ||
            current.Body != original.Body || !current.Attachments!.SequenceEqual(original.Attachments!);
        if (!sent && changed)
        {
            var result = MessageBox.Show(this, "Discard your unsaved changes?", "Open Inbox", MessageBoxButton.YesNo,
                MessageBoxImage.Warning, MessageBoxResult.No);
            e.Cancel = result != MessageBoxResult.Yes;
        }
    }

    private async void SaveClicked(object sender, RoutedEventArgs e) => await SubmitAsync(send: false);

    private async void SendClicked(object sender, RoutedEventArgs e) => await SubmitAsync(send: true);

    private async Task SubmitAsync(bool send)
    {
        if (busy)
            return;

        var draft = CurrentDraft();
        if (!ValidateAddresses(draft, send))
            return;

        var mailbox = SelectedMailbox;
        busy = true;
        UpdateControls();
        SetState(send ? "Sending…" : "Saving draft…");
        try
        {
            if (send)
            {
                await mailbox.SendAsync(draft, CancellationToken.None);
                sent = true;
            }
            else
            {
                var id = await mailbox.SaveDraftAsync(draft, CancellationToken.None);
                original = draft with { Id = id };
                originalAccountId = mailbox.Account.Id;
                Title = "Edit draft";
                SetState(mailbox.Account.IsSample ? "Draft saved in the sample mailbox." : "Draft saved in Gmail.");
            }
        }
        catch (Exception error)
        {
            SetState(send ? $"Couldn't send the message. {error.Message}" : $"Couldn't save the draft. {error.Message}");
            return;
        }
        finally
        {
            busy = false;
            UpdateControls();
        }

        if (sent)
            Close();
        MailChanged?.Invoke();
    }

    private bool ValidateAddresses(MailDraft draft, bool send)
    {
        if (send && draft.To.Length == 0 && draft.Cc.Length == 0 && draft.Bcc.Length == 0)
        {
            SetState("Add at least one recipient to send this message.");
            ToBox.Focus();
            return false;
        }

        foreach (var (value, label, box) in new[] { (draft.To, "To", ToBox), (draft.Cc, "Cc", CcBox), (draft.Bcc, "Bcc", BccBox) })
        {
            if (value.Length == 0)
                continue;

            try
            {
                new MailAddressCollection().Add(value);
            }
            catch (FormatException)
            {
                SetState($"Check the email addresses in {label}.");
                box.Focus();
                return false;
            }
        }

        return true;
    }

    private async void AttachClicked(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog { Multiselect = true, Title = "Attach files", CheckFileExists = true };
        if (dialog.ShowDialog(this) != true)
            return;

        busy = true;
        UpdateControls();
        SetState("Adding attachments…");
        try
        {
            var files = new List<MailAttachment>();
            var total = attachments.Sum(attachment => attachment.Size);
            foreach (var path in dialog.FileNames)
            {
                await using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 4096, useAsync: true);
                var length = file.Length;
                total += length;
                if (total > AttachmentLimit)
                    throw new InvalidOperationException("Gmail allows up to 25 MB of attachments per message.");

                var data = new byte[(int)length];
                await file.ReadExactlyAsync(data);
                files.Add(new MailAttachment("", Guid.NewGuid().ToString("N"), Path.GetFileName(path), MediaType(path), length, data));
            }
            attachments.AddRange(files);
            RefreshAttachments();
            SetState(null);
        }
        catch (Exception error)
        {
            SetState($"Couldn't attach the selected files. {error.Message}");
        }
        finally
        {
            busy = false;
            UpdateControls();
        }
    }

    private static string MediaType(string path) => Path.GetExtension(path).ToLowerInvariant() switch
    {
        ".png" => "image/png",
        ".jpg" or ".jpeg" => "image/jpeg",
        ".gif" => "image/gif",
        ".webp" => "image/webp",
        ".pdf" => "application/pdf",
        ".csv" => "text/csv",
        ".txt" => "text/plain",
        ".zip" => "application/zip",
        ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        _ => "application/octet-stream"
    };

    private void RefreshAttachments()
    {
        AttachmentPanel.Children.Clear();
        AttachmentScroll.Visibility = attachments.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var attachment in attachments)
        {
            var label = new TextBlock
            {
                Text = $"{attachment.Name}  ×", MaxWidth = 245,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            var button = new Button { Content = label, ToolTip = $"Remove {attachment.Name}", Margin = new Thickness(0, 0, 7, 5) };
            button.SetResourceReference(StyleProperty, "QuietButton");
            AutomationProperties.SetName(button, $"Remove {attachment.Name}");
            button.Click += (_, _) =>
            {
                attachments.Remove(attachment);
                RefreshAttachments();
            };
            AttachmentPanel.Children.Add(button);
        }
    }

    private void UpdateControls()
    {
        var mailbox = SelectedMailbox;
        var canSubmit = !busy;
        AddressGrid.IsEnabled = BodyBox.IsEnabled = AttachmentPanel.IsEnabled = !busy;
        SenderBox.IsEnabled = !busy && !lockAccount && original.Id is null && !mailbox.Account.IsSample;
        AttachButton.IsEnabled = !busy;
        SaveButton.IsEnabled = canSubmit;
        SendButton.IsEnabled = canSubmit && new[] { ToBox.Text, CcBox.Text, BccBox.Text }
            .Any(value => NormalizeAddresses(value).Length > 0);
        if (busy)
            SuggestionPopup.IsOpen = false;
    }

    private void SetState(string? message)
    {
        StateText.Text = message ?? "";
        StateText.Visibility = message is null ? Visibility.Collapsed : Visibility.Visible;
    }

    private void SenderChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!initialized)
            return;

        RefreshSenderAccent();
        SuggestionPopup.IsOpen = false;
        UpdateControls();
    }

    private void AddressChanged(object sender, TextChangedEventArgs e)
    {
        if (!initialized)
            return;

        UpdateControls();
        UpdateSuggestions((TextBox)sender);
    }

    private void AddressSelectionChanged(object sender, RoutedEventArgs e) => UpdateSuggestions((TextBox)sender);

    private void AddressFocused(object sender, KeyboardFocusChangedEventArgs e) => UpdateSuggestions((TextBox)sender);

    private void AddressUnfocused(object sender, KeyboardFocusChangedEventArgs e) => SuggestionPopup.IsOpen = false;

    private void UpdateSuggestions(TextBox field)
    {
        if (!initialized || busy || acceptingSuggestion || !field.IsKeyboardFocused || field.SelectionLength > 0)
            return;

        var (start, end) = CurrentRecipient(field);
        var query = field.Text[start..end].Trim();
        if (query.Length is 0 or > 80 || query.Contains('<'))
        {
            SuggestionPopup.IsOpen = false;
            return;
        }

        var account = SelectedMailbox.Account;
        var candidates = account.IsSample ? SampleRecipients : suggestions.GetValueOrDefault(account.Id) ?? [];
        var matches = candidates.Where(value => value.Contains(query, StringComparison.OrdinalIgnoreCase) &&
            !value.Equals(query, StringComparison.OrdinalIgnoreCase)).Distinct(StringComparer.OrdinalIgnoreCase).Take(6).ToArray();
        SuggestionList.ItemsSource = matches;
        SuggestionList.SelectedIndex = 0;
        SuggestionPopup.PlacementTarget = field;
        SuggestionPopup.IsOpen = matches.Length > 0;
    }

    private void AddressKeyDown(object sender, KeyEventArgs e)
    {
        if (!SuggestionPopup.IsOpen || Keyboard.Modifiers != ModifierKeys.None)
            return;

        switch (e.Key)
        {
            case Key.Down:
            case Key.Up:
                var direction = e.Key == Key.Down ? 1 : -1;
                SuggestionList.SelectedIndex = Math.Clamp(SuggestionList.SelectedIndex + direction, 0, SuggestionList.Items.Count - 1);
                SuggestionList.ScrollIntoView(SuggestionList.SelectedItem);
                break;
            case Key.Enter:
            case Key.Tab:
                if (SuggestionList.SelectedItem is not string value)
                    return;
                UseSuggestion((TextBox)sender, value);
                break;
            case Key.Escape:
                SuggestionPopup.IsOpen = false;
                break;
            default:
                return;
        }

        e.Handled = true;
    }

    private void SuggestionMouseUp(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is DependencyObject element &&
            ItemsControl.ContainerFromElement(SuggestionList, element) is ListBoxItem { Content: string value } &&
            SuggestionPopup.PlacementTarget is TextBox field)
        {
            UseSuggestion(field, value);
            e.Handled = true;
        }
    }

    private void UseSuggestion(TextBox field, string value)
    {
        var (start, end) = CurrentRecipient(field);
        var join = start > 0 && !char.IsWhiteSpace(field.Text[start - 1]) ? " " : "";
        var atEnd = end == field.Text.Length;
        var suffix = atEnd ? ", " : field.Text[end..];
        acceptingSuggestion = true;
        try
        {
            field.Text = field.Text[..start] + join + value + suffix;
            field.CaretIndex = start + join.Length + value.Length + (atEnd ? suffix.Length : 0);
            SuggestionPopup.IsOpen = false;
            field.Focus();
        }
        finally
        {
            acceptingSuggestion = false;
        }
    }

    private static (int Start, int End) CurrentRecipient(TextBox field) =>
        RecipientTokens(field.Text).First(token => token.End >= field.CaretIndex);

    private static string NormalizeAddresses(string value) => string.Join(", ", RecipientTokens(value)
        .Select(token => value[token.Start..token.End].ReplaceLineEndings(" ").Trim())
        .Where(token => token.Length > 0));

    private static IEnumerable<(int Start, int End)> RecipientTokens(string input)
    {
        var start = 0;
        var quoted = false;
        var angled = false;
        var escaped = false;
        for (var index = 0; index < input.Length; index++)
        {
            var character = input[index];
            if (escaped)
            {
                escaped = false;
                continue;
            }

            if (character == '\\' && quoted)
                escaped = true;
            else if (character == '"')
                quoted = !quoted;
            else if (!quoted && character is '<' or '>')
                angled = character == '<';
            else if (!quoted && !angled && character is ',' or ';' or '\r' or '\n')
            {
                yield return (start, index);
                start = index + 1;
            }
        }

        yield return (start, input.Length);
    }
}
