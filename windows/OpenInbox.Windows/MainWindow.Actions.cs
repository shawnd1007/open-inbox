using System.Net.Mail;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using Microsoft.Win32;
using OpenInbox.Windows.Views;
using Forms = System.Windows.Forms;

namespace OpenInbox.Windows;

public partial class MainWindow
{
    private enum ReplyKind { Reply, ReplyAll, Forward }

    private CancellationTokenSource? signInCancellation;
    private Forms.NotifyIcon? tray;
    private System.Drawing.Icon? trayIcon;

    private async void PerformMailAction(object sender, RoutedEventArgs e)
    {
        if (ThreadList.SelectedItem is not ThreadRow row)
            return;
        var conversation = row.Conversation;
        if (conversation.DraftId is { } draftId)
        {
            if (MessageBox.Show(this, "Delete this draft?", "Delete draft", MessageBoxButton.YesNo,
                MessageBoxImage.Question) == MessageBoxResult.Yes)
                await RunMutation(() => row.Mailbox.DeleteDraftAsync(draftId, lifetime.Token));
            return;
        }

        MailAction action = sender switch
        {
            _ when sender == ArchiveButton => conversation.IsInInbox ? MailAction.Archive : MailAction.MoveToInbox,
            _ when sender == UnreadButton => conversation.IsUnread ? MailAction.MarkRead : MailAction.MarkUnread,
            _ when sender == StarButton => conversation.IsStarred ? MailAction.Unstar : MailAction.Star,
            _ => conversation.IsTrashed ? MailAction.Restore : MailAction.Trash
        };
        await RunMutation(() => row.Mailbox.ApplyAsync(conversation, action, lifetime.Token));
    }

    private async Task RunMutation(Func<Task> action, bool refreshLabels = false)
    {
        if (changingThread)
            return;
        changingThread = true;
        UpdateToolbar();
        try
        {
            await action();
            await RefreshView(refreshLabels: refreshLabels);
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error) { StatusText.Text = FriendlyError(error); }
        finally
        {
            changingThread = false;
            UpdateToolbar();
        }
    }

    private async void ApplyLabels(object sender, RoutedEventArgs e)
    {
        if (ThreadList.SelectedItem is not ThreadRow row)
            return;
        var current = row.Conversation.LabelIds.ToHashSet(StringComparer.Ordinal);
        var available = LabelsFor(row.Mailbox).OrderBy(item => item.Name).ToArray();
        if (available.Length == 0)
        {
            StatusText.Text = "Create a label in the sidebar first.";
            return;
        }
        var checks = available.Select(label => (Label: label, Box: new CheckBox
        {
            Content = label.Name, IsChecked = current.Contains(label.Id), Margin = new Thickness(0, 4, 0, 4)
        })).ToArray();
        var content = new StackPanel();
        foreach (var (_, box) in checks)
            content.Children.Add(box);
        if (!ShowDialog("Apply labels", "Apply", content, maxHeight: 420))
            return;
        var add = checks.Where(item => item.Box.IsChecked == true && !current.Contains(item.Label.Id))
            .Select(item => item.Label.Id).ToArray();
        var remove = checks.Where(item => item.Box.IsChecked != true && current.Contains(item.Label.Id))
            .Select(item => item.Label.Id).ToArray();
        if (add.Length + remove.Length > 0)
            await RunMutation(() => row.Mailbox.UpdateLabelsAsync(row.Conversation.Id, add, remove, lifetime.Token));
    }

    private void OpenMoveMenu(object sender, RoutedEventArgs e)
    {
        if (ThreadList.SelectedItem is not ThreadRow row)
            return;
        var menu = MakeMenu(MoveButton);
        AddMenu(menu, "Inbox", async () => await RunMutation(() =>
            row.Mailbox.ApplyAsync(row.Conversation, MailAction.MoveToInbox, lifetime.Token)));
        AddMenu(menu, "Archive", async () => await RunMutation(() =>
            row.Mailbox.ApplyAsync(row.Conversation, MailAction.Archive, lifetime.Token)));
        foreach (var label in LabelsFor(row.Mailbox).Where(label => !label.IsHidden).OrderBy(label => label.Name))
        {
            var remove = row.Conversation.IsInInbox ? new[] { "INBOX" } : Array.Empty<string>();
            AddMenu(menu, label.Name, async () => await RunMutation(() =>
                row.Mailbox.UpdateLabelsAsync(row.Conversation.Id, [label.Id], remove, lifetime.Token)));
        }
        foreach (var item in menu.Items.OfType<MenuItem>())
            item.IsEnabled = !row.Conversation.IsTrashed;
        menu.IsOpen = true;
    }

    private void SelectLabelMenu(object sender, MouseButtonEventArgs e)
    {
        var item = ItemsControl.ContainerFromElement(LabelList, e.OriginalSource as DependencyObject) as ListBoxItem;
        if (item is null)
        {
            e.Handled = true;
            return;
        }
        item.IsSelected = true;
    }

    private async void CreateLabel(object sender, RoutedEventArgs e)
    {
        var mailbox = MailboxForNewLabel();
        if (mailbox is not null)
            await ChangeLabel(mailbox, null);
    }

    private async void EditLabel(object sender, RoutedEventArgs e)
    {
        if (LabelList.SelectedItem is NavItem { Label: { } label, AccountId: { } owner }
            && FindMailbox(owner) is { } mailbox)
            await ChangeLabel(mailbox, label);
    }

    private async void DeleteLabel(object sender, RoutedEventArgs e)
    {
        if (LabelList.SelectedItem is not NavItem { Label: { } label, AccountId: { } owner }
            || FindMailbox(owner) is not { } mailbox)
            return;
        if (MessageBox.Show(this, $"Remove the label “{label.Name}” from {mailbox.Account.Address}?", "Delete label",
            MessageBoxButton.YesNo, MessageBoxImage.Question) != MessageBoxResult.Yes)
            return;
        await RunMutation(async () =>
        {
            await mailbox.DeleteLabelAsync(label.Id, lifetime.Token);
            if (selectedLabel?.AccountId == owner && selectedLabel.Label?.Id == label.Id)
            {
                selectedLabel = null;
                folder = MailFolder.Inbox;
                changingSelection = true;
                FolderList.SelectedIndex = 0;
                changingSelection = false;
            }
        }, refreshLabels: true);
    }

    private IMailbox? MailboxForNewLabel()
    {
        var candidates = VisibleMailboxes.ToArray();
        if (candidates.Length <= 1)
            return candidates.FirstOrDefault();
        var choices = new ComboBox { ItemsSource = candidates.Select(mailbox => mailbox.Account.Address), SelectedIndex = 0 };
        return ShowDialog("Choose an account for the label", "Continue", choices)
            ? candidates[choices.SelectedIndex] : null;
    }

    private async Task ChangeLabel(IMailbox mailbox, MailLabel? existing)
    {
        var name = new TextBox { Text = existing?.Name ?? "" };
        (string Name, string? Color)[] choices =
        {
            (existing is null ? "Default" : "Keep current color", null),
            ("Blue", "#4986e7"), ("Purple", "#b99aff"), ("Cyan", "#2da2bb"),
            ("Orange", "#ffad46"), ("Red", "#fb4c2f"), ("Green", "#16a765")
        };
        var color = new ComboBox { ItemsSource = choices.Select(choice => choice.Name), SelectedIndex = 0 };
        var hidden = new CheckBox { Content = "Hide in sidebar", IsChecked = existing?.IsHidden == true, Margin = new Thickness(0, 12, 0, 0) };
        var content = new StackPanel();
        AddField(content, "Name (use Parent/Child for nested labels)", name);
        AddField(content, "Color", color);
        content.Children.Add(hidden);
        if (!ShowDialog(existing is null ? "Create label" : "Edit label", "Save", content, focus: name))
            return;
        if (string.IsNullOrWhiteSpace(name.Text))
        {
            StatusText.Text = "Enter a name for the label.";
            return;
        }
        var value = new MailLabel(existing?.Id ?? "", name.Text.Trim(), choices[color.SelectedIndex].Color, hidden.IsChecked == true);
        await RunMutation(async () =>
        {
            var saved = await mailbox.SaveLabelAsync(value, lifetime.Token);
            if (existing is not null && selectedLabel?.AccountId == mailbox.Account.Id && selectedLabel.Label?.Id == existing.Id)
                selectedLabel = MakeLabel(mailbox, saved, accountId == UnifiedId);
        }, refreshLabels: true);
    }

    private void ComposeClicked(object sender, RoutedEventArgs e) => ComposeNew();

    private void ComposeNew()
    {
        if (accountId == sample.Account.Id)
        {
            OpenCompose(sample, new(), lockAccount: true);
            return;
        }
        var selected = FindMailbox(preferences.DefaultFrom) ?? VisibleMailboxes.FirstOrDefault();
        if (selected is not null)
            OpenCompose(selected, new(), lockAccount: false);
    }

    private void OpenCompose(IMailbox mailbox, MailDraft draft, bool lockAccount)
    {
        var candidates = mailbox.Account.IsSample ? new[] { sample } : gmail.Mailboxes;
        var suggestions = recentRecipients.ToDictionary(pair => pair.Key,
            pair => (IReadOnlyList<string>)pair.Value.ToArray());
        var compose = new ComposeWindow(candidates, mailbox, draft, lockAccount, suggestions) { Owner = this };
        compose.MailChanged += async () => await RefreshView();
        compose.Show();
    }

    private async void EditDraftClicked(object sender, RoutedEventArgs e) => await EditDraft();
    private async void ThreadOpened(object sender, MouseButtonEventArgs e) => await EditDraft();

    private async void ThreadKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && ThreadList.SelectedItem is ThreadRow { Conversation.DraftId: not null })
        {
            e.Handled = true;
            await EditDraft();
        }
    }

    private async Task EditDraft()
    {
        if (changingThread || ThreadList.SelectedItem is not ThreadRow { Conversation.DraftId: { } id } row)
            return;
        var existing = OwnedWindows.OfType<ComposeWindow>().FirstOrDefault(window =>
            window.DraftId == id && window.AccountId == row.Mailbox.Account.Id);
        if (existing is not null)
        {
            if (existing.WindowState == WindowState.Minimized)
                existing.WindowState = WindowState.Normal;
            existing.Activate();
            return;
        }
        changingThread = true;
        UpdateToolbar();
        try
        {
            var draft = await row.Mailbox.GetDraftAsync(id, lifetime.Token);
            OpenCompose(row.Mailbox, draft, lockAccount: true);
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error) { StatusText.Text = FriendlyError(error); }
        finally
        {
            changingThread = false;
            UpdateToolbar();
        }
    }

    private async void Reply(MailMessage message, ReplyKind kind)
    {
        if (ThreadList.SelectedItem is not ThreadRow row || currentConversation is not { } conversation)
            return;
        var me = row.Mailbox.Account.Address;
        var from = ParseAddresses(message.ReplyTo ?? message.From).ToArray();
        var to = ParseAddresses(message.To).ToArray();
        var cc = ParseAddresses(message.Cc).ToArray();
        bool outgoing = ParseAddresses(message.From).Any(address => SameAddress(address.Address, me));
        var primary = (outgoing ? to : from).Where(address => !SameAddress(address.Address, me));
        if (kind == ReplyKind.ReplyAll)
            primary = primary.Concat(to.Where(address => !SameAddress(address.Address, me)));
        var recipients = primary.DistinctBy(item => item.Address, StringComparer.OrdinalIgnoreCase).ToArray();
        var copies = cc.Where(address => !SameAddress(address.Address, me)
            && !recipients.Any(item => SameAddress(item.Address, address.Address)))
            .DistinctBy(address => address.Address, StringComparer.OrdinalIgnoreCase);
        var prefix = kind == ReplyKind.Forward ? "Fwd:" : "Re:";
        var subject = conversation.Subject.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
            ? conversation.Subject : $"{prefix} {conversation.Subject}";
        var original = message.Text;
        if (string.IsNullOrWhiteSpace(original) && message.Html is not null)
            original = MessagePane.PlainTextFromHtml(message.Html);
        if (kind == ReplyKind.Forward)
        {
            try
            {
                if (message.Attachments.Count > 0)
                    StatusText.Text = "Preparing forwarded attachments…";
                var forwarded = await Task.WhenAll(message.Attachments.Select(async attachment => attachment with
                {
                    Data = attachment.Data ?? await row.Mailbox.GetAttachmentAsync(attachment, lifetime.Token)
                }));
                var headers = $"From: {message.From}\nDate: {message.Date.ToLocalTime():f}\nSubject: {conversation.Subject}\nTo: {message.To}";
                if (!string.IsNullOrWhiteSpace(message.Cc))
                    headers += $"\nCc: {message.Cc}";
                OpenCompose(row.Mailbox, new(Subject: subject,
                    Body: $"\n\n---------- Forwarded message ----------\n{headers}\n\n{original}", Attachments: forwarded), lockAccount: true);
                StatusText.Text = StatusSummary();
            }
            catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
            catch (Exception error) { StatusText.Text = $"Couldn’t prepare the forwarded message. {FriendlyError(error)}"; }
            return;
        }
        var references = string.Join(" ", new[] { message.References, message.MessageId }
            .Where(value => !string.IsNullOrWhiteSpace(value)));
        var quoted = string.Join("\n", original.Replace("\r\n", "\n").Split('\n').Select(line => $"> {line}"));
        OpenCompose(row.Mailbox, new(To: string.Join(", ", recipients.AsEnumerable()),
            Cc: kind == ReplyKind.ReplyAll ? string.Join(", ", copies) : "", Subject: subject,
            Body: $"\n\nOn {message.Date.ToLocalTime():f}, {message.From} wrote:\n{quoted}",
            ThreadId: conversation.Id, InReplyTo: message.MessageId, References: references), lockAccount: true);
    }

    private static bool SameAddress(string first, string second) => first.Equals(second, StringComparison.OrdinalIgnoreCase);

    private static IEnumerable<MailAddress> ParseAddresses(string input)
    {
        if (string.IsNullOrWhiteSpace(input))
            return [];
        try
        {
            var addresses = new MailAddressCollection { input };
            return addresses;
        }
        catch (FormatException) { return []; }
    }

    private void CollectRecipients(IMailbox mailbox, MailConversation conversation)
    {
        string key = mailbox.Account.Id;
        if (!recentRecipients.TryGetValue(key, out var recent))
            recentRecipients[key] = recent = [];
        var contacts = (conversation.Messages ?? []).SelectMany(message =>
            ParseAddresses(message.From).Concat(ParseAddresses(message.To)).Concat(ParseAddresses(message.Cc)));
        foreach (var contact in contacts.Where(contact => !SameAddress(contact.Address, mailbox.Account.Address)))
        {
            string formatted = contact.ToString();
            recent.RemoveAll(item => SameAddress(item, formatted));
            recent.Insert(0, formatted);
        }
        if (recent.Count > 160)
            recent.RemoveRange(160, recent.Count - 160);
    }

    private async void WindowKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.F5)
        {
            e.Handled = true;
            await RefreshView(refreshLabels: true);
        }
        else if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.F)
        {
            e.Handled = true;
            SearchBox.Focus();
            SearchBox.SelectAll();
        }
        else if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.N)
        {
            e.Handled = true;
            ComposeNew();
        }
    }

    private static ContextMenu MakeMenu(UIElement target) => new()
    {
        PlacementTarget = target, Placement = PlacementMode.Bottom,
        Background = (System.Windows.Media.Brush)Application.Current.FindResource("RaisedBrush"),
        Foreground = (System.Windows.Media.Brush)Application.Current.FindResource("TextBrush")
    };

    private static MenuItem AddMenu(ItemsControl parent, string label, Action? click = null)
    {
        var item = new MenuItem { Header = label };
        if (click is not null)
            item.Click += (_, _) => click();
        parent.Items.Add(item);
        return item;
    }

    private bool ShowDialog(string title, string accept, FrameworkElement content, double maxHeight = 360, Control? focus = null)
    {
        var dialog = new Window
        {
            Owner = this, Title = title, Width = 410, SizeToContent = SizeToContent.Height,
            ResizeMode = ResizeMode.NoResize, WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ShowInTaskbar = false, FontFamily = FontFamily, FontSize = FontSize,
            Background = Background, Foreground = Foreground
        };
        var body = new DockPanel { Margin = new Thickness(18) };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 16, 0, 0) };
        DockPanel.SetDock(buttons, Dock.Bottom);
        body.Children.Add(buttons);
        var cancel = new Button { Content = "Cancel", IsCancel = true, MinWidth = 65, Margin = new Thickness(0, 0, 8, 0) };
        var ok = new Button { Content = accept, IsDefault = true, Style = (Style)FindResource("PrimaryButton"), MinWidth = 65 };
        ok.Click += (_, _) => dialog.DialogResult = true;
        buttons.Children.Add(cancel);
        buttons.Children.Add(ok);
        body.Children.Add(new ScrollViewer { Content = content, MaxHeight = maxHeight, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        dialog.Content = body;
        dialog.Loaded += (_, _) => (focus ?? ok).Focus();
        return dialog.ShowDialog() == true;
    }

    private static void AddField(Panel panel, string label, Control field)
    {
        var caption = new Label { Content = label, Target = field, Foreground = (System.Windows.Media.Brush)Application.Current.FindResource("MutedBrush"),
            Padding = new Thickness(0, 5, 0, 4) };
        panel.Children.Add(caption);
        panel.Children.Add(field);
    }
}
