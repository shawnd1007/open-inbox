using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using OpenInbox.Windows.Demo;
using OpenInbox.Windows.Services;
using OpenInbox.Windows.Views;

namespace OpenInbox.Windows;

public partial class MainWindow : Window
{
    private const string UnifiedId = "unified";
    private static readonly NavItem[] Folders =
    [
        new("Inbox", "\uE715", MailFolder.Inbox), new("Starred", "\uE734", MailFolder.Starred),
        new("Drafts", "\uE7C3", MailFolder.Drafts), new("Sent", "\uE724", MailFolder.Sent),
        new("Archive", "\uE7B8", MailFolder.Archive), new("All Mail", "\uE8B7", MailFolder.AllMail),
        new("Spam", "\uE946", MailFolder.Spam), new("Trash", "\uE74D", MailFolder.Trash)
    ];

    private readonly IMailbox sample = new DemoMailbox();
    private readonly GmailAccounts gmail;
    private readonly Preferences preferences;
    private readonly CancellationTokenSource lifetime = new();
    private readonly DispatcherTimer searchDelay = new() { Interval = TimeSpan.FromMilliseconds(380) };
    private readonly DispatcherTimer refreshTimer = new() { Interval = TimeSpan.FromSeconds(45) };
    private readonly ObservableCollection<ThreadRow> rows = [];
    private readonly Dictionary<string, IReadOnlyList<MailLabel>> labels = [];
    private readonly Dictionary<string, string> pageTokens = [];
    private readonly Dictionary<string, List<string>> recentRecipients = [];
    private CancellationTokenSource? listRequest;
    private CancellationTokenSource? readRequest;
    private string accountId;
    private MailFolder folder = MailFolder.Inbox;
    private NavItem? selectedLabel;
    private string search = "";
    private bool changingSelection = true;
    private bool listBusy;
    private bool loadingAccounts;
    private bool changingThread;
    private bool polling;
    private MailConversation? currentConversation;

    public MainWindow()
    {
        string directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenInbox");
        gmail = new GmailAccounts(directory);
        preferences = Preferences.Load(directory);
        accountId = gmail.Mailboxes.Count > 0 ? UnifiedId : sample.Account.Id;
        InitializeComponent();
        ThreadList.ItemsSource = rows;
        FolderList.ItemsSource = Folders;
        FolderList.SelectedIndex = 0;
        CategoryList.ItemsSource = new[] { "All", "Primary", "Social", "Promotions", "Updates", "Forums" };
        CategoryList.SelectedIndex = 0;
        ReadingPane.ReplyRequested += message => Reply(message, ReplyKind.Reply);
        ReadingPane.ReplyAllRequested += message => Reply(message, ReplyKind.ReplyAll);
        ReadingPane.ForwardRequested += message => Reply(message, ReplyKind.Forward);
        searchDelay.Tick += async (_, _) => await ApplySearch();
        refreshTimer.Tick += async (_, _) => await CheckForNewMail();
        PopulateAccounts();
        changingSelection = false;
    }

    private IEnumerable<IMailbox> VisibleMailboxes => accountId switch
    {
        UnifiedId => gmail.Mailboxes,
        _ when accountId == sample.Account.Id => [sample],
        _ => gmail.Mailboxes.Where(mailbox => mailbox.Account.Id == accountId)
    };

    private async void WindowLoaded(object sender, RoutedEventArgs e)
    {
        await Task.WhenAll(RefreshView(refreshLabels: true), CheckForNewMail());
        if (gmail.StorageError is { } error)
            StatusText.Text = error;
        UpdateTray();
        refreshTimer.Start();
    }

    private void WindowClosed(object? sender, EventArgs e)
    {
        lifetime.Cancel();
        searchDelay.Stop();
        refreshTimer.Stop();
        tray?.Dispose();
        trayIcon?.Dispose();
    }

    private void WindowClosing(object? sender, CancelEventArgs e)
    {
        foreach (var window in OwnedWindows.OfType<ComposeWindow>().ToArray())
        {
            window.Close();
            if (window.IsVisible)
            {
                e.Cancel = true;
                return;
            }
        }
    }

    private void PopulateAccounts()
    {
        List<NavItem> accounts = [];
        if (gmail.Mailboxes.Count != 0)
            accounts.Add(new("Unified Inbox", "\uE8B7", AccountId: UnifiedId));
        accounts.AddRange(gmail.Mailboxes.Select(mailbox => new NavItem(mailbox.Account.Address, "\uE715",
            AccountId: mailbox.Account.Id, Description: mailbox.Account.Address)));
        accounts.Add(new("Sample Mailbox", "\uE715", AccountId: sample.Account.Id));
        if (!accounts.Any(account => account.AccountId == accountId))
            accountId = gmail.Mailboxes.Count > 0 ? UnifiedId : sample.Account.Id;
        bool previous = changingSelection;
        changingSelection = true;
        AccountList.ItemsSource = accounts;
        AccountList.SelectedItem = accounts.Single(account => account.AccountId == accountId);
        changingSelection = previous;
    }

    private async void AccountChanged(object sender, SelectionChangedEventArgs e)
    {
        if (changingSelection || AccountList.SelectedItem is not NavItem { AccountId: { } id })
            return;
        accountId = id;
        changingSelection = true;
        folder = MailFolder.Inbox;
        selectedLabel = null;
        FolderList.SelectedIndex = 0;
        LabelList.SelectedIndex = -1;
        CategoryList.SelectedIndex = 0;
        ResetSearch();
        changingSelection = false;
        await RefreshView(navigation: true, refreshLabels: true);
    }

    private async void FolderChanged(object sender, SelectionChangedEventArgs e)
    {
        if (changingSelection || FolderList.SelectedItem is not NavItem { Folder: { } next })
            return;
        folder = next;
        selectedLabel = null;
        changingSelection = true;
        LabelList.SelectedIndex = -1;
        ResetSearch();
        changingSelection = false;
        await RefreshView(navigation: true);
    }

    private async void LabelChanged(object sender, SelectionChangedEventArgs e)
    {
        if (changingSelection || LabelList.SelectedItem is not NavItem item)
            return;
        selectedLabel = item;
        folder = MailFolder.Label;
        changingSelection = true;
        FolderList.SelectedIndex = -1;
        ResetSearch();
        changingSelection = false;
        await RefreshView(navigation: true);
    }

    private async void CategoryChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!changingSelection && folder == MailFolder.Inbox && search.Length == 0)
            await RefreshView(navigation: true);
    }

    private void ResetSearch()
    {
        search = "";
        SearchBox.Clear();
        searchDelay.Stop();
    }

    private void SearchTextChanged(object sender, TextChangedEventArgs e)
    {
        if (SearchPlaceholder is null || ClearSearchButton is null)
            return;
        SearchPlaceholder.Visibility = SearchBox.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        ClearSearchButton.Visibility = SearchBox.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        searchDelay.Stop();
        if (!changingSelection)
            searchDelay.Start();
    }

    private async void SearchKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            await ApplySearch();
        }
        else if (e.Key == Key.Escape)
        {
            SearchBox.Clear();
            e.Handled = true;
        }
    }

    private void ClearSearch(object sender, RoutedEventArgs e)
    {
        SearchBox.Clear();
        SearchBox.Focus();
    }

    private async Task ApplySearch()
    {
        searchDelay.Stop();
        var next = SearchBox.Text.Trim();
        if (search == next)
            return;
        search = next;
        await RefreshView(navigation: true);
    }

    private async void RefreshClicked(object sender, RoutedEventArgs e) => await RefreshView(refreshLabels: true);
    private async void LoadMore(object sender, RoutedEventArgs e) => await RefreshView(more: true);

    private async Task RefreshView(bool navigation = false, bool more = false, bool refreshLabels = false, bool background = false)
    {
        if (more && (listBusy || pageTokens.Count == 0))
            return;
        listRequest?.Cancel();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        listRequest = request;
        var ct = request.Token;
        listBusy = true;
        UpdateHeading();
        var targets = VisibleMailboxes.ToArray();
        if (selectedLabel is { AccountId: { } owner })
            targets = targets.Where(mailbox => mailbox.Account.Id == owner).ToArray();
        var tokens = new Dictionary<string, string>(pageTokens);
        if (navigation)
        {
            readRequest?.Cancel();
            ClearReading();
            changingSelection = true;
            rows.Clear();
            changingSelection = false;
            pageTokens.Clear();
        }
        MoreButton.IsEnabled = false;
        if (!background)
        {
            StatusText.Text = "Loading messages…";
            EmptyThreads.Text = "Loading…";
            EmptyThreads.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        var query = new MailQuery(search.Length > 0 && folder != MailFolder.Label ? MailFolder.Search : folder,
            folder == MailFolder.Inbox && CategoryList.SelectedIndex > 0 ? CategoryList.SelectedItem as string : null,
            selectedLabel?.Label?.Id, search);
        try
        {
            if (refreshLabels)
                await RefreshLabels(VisibleMailboxes.ToArray(), ct);
            var replies = await Task.WhenAll(targets
                .Where(mailbox => !more || tokens.ContainsKey(mailbox.Account.Id))
                .Select(async mailbox =>
                {
                    try
                    {
                        var cursor = more ? tokens.GetValueOrDefault(mailbox.Account.Id) : null;
                        var page = await mailbox.ListAsync(query with { PageToken = cursor }, ct);
                        return (Mailbox: mailbox, Page: page, Error: (string?)null);
                    }
                    catch (Exception error) when (error is not OperationCanceledException || !ct.IsCancellationRequested)
                    {
                        return (Mailbox: mailbox, Page: (MailPage?)null, Error: FriendlyError(error));
                    }
                }));
            ct.ThrowIfCancellationRequested();
            var liveRows = replies.Where(reply => reply.Page is not null).SelectMany(reply =>
                reply.Page!.Conversations.Select(conversation => MakeRow(reply.Mailbox, conversation))).ToArray();
            var errors = replies.Where(reply => reply.Error is not null)
                .Select(reply => $"{reply.Mailbox.Account.Address} · {reply.Error}").ToArray();
            if (more || errors.Length != replies.Length || replies.Length == 0 || navigation)
            {
                // Keep the existing page and selection if all providers fail during refresh.
                var boundaries = replies.Where(reply => reply.Page is not null).ToDictionary(reply => reply.Mailbox.Account.Id,
                    reply => reply.Page!.NextPageToken is null ? DateTimeOffset.MinValue
                        : reply.Page.Conversations.Select(item => item.Date).DefaultIfEmpty().Min());
                IEnumerable<ThreadRow> preserved = more ? rows : rows.Where(row =>
                    !boundaries.TryGetValue(row.Mailbox.Account.Id, out var oldest) || (background && row.Conversation.Date < oldest));
                var merged = liveRows.Concat(preserved).DistinctBy(row => row.Key)
                    .OrderByDescending(row => row.Conversation.Date).ToArray();
                UpdateRows(merged);
            }
            if (!background && !more && errors.Length != replies.Length)
                pageTokens.Clear();
            foreach (var reply in replies.Where(reply => reply.Page is not null))
            {
                var key = reply.Mailbox.Account.Id;
                if (background && pageTokens.ContainsKey(key))
                    continue;
                pageTokens.Remove(key);
                if (reply.Page!.NextPageToken is { Length: > 0 } next)
                    pageTokens[key] = next;
            }

            if (!background || errors.Length > 0)
                StatusText.Text = errors.Length > 0 ? string.Join("  •  ", errors) : StatusSummary();
            EmptyThreads.Text = errors.Length > 0 ? "Couldn’t load messages" : "No conversations";
            EmptyThreads.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            MoreButton.Visibility = pageTokens.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        finally
        {
            if (listRequest == request)
            {
                listBusy = false;
                listRequest = null;
                MoreButton.IsEnabled = true;
            }
        }
    }

    private async Task RefreshLabels(IReadOnlyList<IMailbox> targets, CancellationToken ct)
    {
        var results = await Task.WhenAll(targets.Select(async mailbox =>
        {
            try { return (mailbox, await mailbox.GetLabelsAsync(ct)); }
            catch (Exception) when (!ct.IsCancellationRequested) { return (mailbox, (IReadOnlyList<MailLabel>?)null); }
        }));
        ct.ThrowIfCancellationRequested();
        foreach (var (mailbox, mailLabels) in results)
        {
            if (mailLabels is not null)
                labels[mailbox.Account.Id] = mailLabels;
        }
        var entries = targets.SelectMany(mailbox => LabelsFor(mailbox).Where(label => !label.IsHidden)
            .OrderBy(label => label.Name, StringComparer.CurrentCultureIgnoreCase)
            .Select(label => MakeLabel(mailbox, label, accountId == UnifiedId))).ToArray();
        changingSelection = true;
        LabelList.ItemsSource = entries;
        LabelList.SelectedItem = entries.FirstOrDefault(item =>
            item.AccountId == selectedLabel?.AccountId && item.Label?.Id == selectedLabel?.Label?.Id);
        changingSelection = false;
    }

    private IReadOnlyList<MailLabel> LabelsFor(IMailbox mailbox) => labels.GetValueOrDefault(mailbox.Account.Id) ?? [];

    private void UpdateHeading()
    {
        MailboxTitle.Text = search.Length > 0 ? "Search results" : selectedLabel?.Label?.Name
            ?? Folders.FirstOrDefault(item => item.Folder == folder)?.Title ?? "Inbox";
        MailboxDescription.Text = accountId == sample.Account.Id ? "Sample mailbox · fictional mail"
            : accountId == UnifiedId ? $"{gmail.Mailboxes.Count} connected Gmail {(gmail.Mailboxes.Count == 1 ? "account" : "accounts")}"
            : VisibleMailboxes.FirstOrDefault()?.Account.Address ?? "";
        CategoryList.Visibility = folder == MailFolder.Inbox && search.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private string StatusSummary() => accountId == sample.Account.Id
        ? "Sample mailbox · Changes stay in this session"
        : $"{rows.Count} {(rows.Count == 1 ? "conversation" : "conversations")} loaded";

    private ThreadRow MakeRow(IMailbox mailbox, MailConversation conversation)
    {
        var chips = LabelsFor(mailbox).Where(label => conversation.LabelIds.Contains(label.Id))
            .Select(label => MakeLabel(mailbox, label, false)).ToArray();
        return new(mailbox, conversation, accountId == UnifiedId, chips);
    }

    private static NavItem MakeLabel(IMailbox mailbox, MailLabel label, bool showAccount)
    {
        string display = showAccount ? $"{label.Name} · {mailbox.Account.Address}" : label.Name;
        return new(display, "\uE8EC", AccountId: mailbox.Account.Id, Label: label,
            Description: $"{label.Name} · {mailbox.Account.Address}");
    }

    private void UpdateRows(IReadOnlyList<ThreadRow> next)
    {
        var oldKey = (ThreadList.SelectedItem as ThreadRow)?.Key;
        var oldIndex = ThreadList.SelectedIndex;
        changingSelection = true;
        for (int index = 0; index < next.Count; index++)
        {
            var item = next[index];
            if (index < rows.Count && rows[index].Key == item.Key)
            {
                if (rows[index].Conversation != item.Conversation || !rows[index].Labels.SequenceEqual(item.Labels))
                    rows[index] = item;
                continue;
            }
            int old = rows.ToList().FindIndex(index, row => row.Key == item.Key);
            if (old >= 0)
            {
                rows.Move(old, index);
                rows[index] = item;
            }
            else
                rows.Insert(index, item);
        }
        while (rows.Count > next.Count)
            rows.RemoveAt(rows.Count - 1);
        var selected = rows.FirstOrDefault(row => row.Key == oldKey);
        if (selected is null && rows.Count > 0)
            selected = rows[Math.Clamp(oldIndex, 0, rows.Count - 1)];
        ThreadList.SelectedItem = selected;
        changingSelection = false;
        if (selected?.Key != oldKey || selected is null)
            _ = ReadThread(selected, markRead: false);
        else if (currentConversation is { } open && selected.Conversation.Date > open.Date
            && selected.Conversation.DraftId is null)
            _ = ReadThread(selected, markRead: false);
        else
            UpdateToolbar();
    }

    private async void ThreadChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!changingSelection)
            await ReadThread(ThreadList.SelectedItem as ThreadRow, markRead: true);
    }

    private async Task ReadThread(ThreadRow? row, bool markRead)
    {
        readRequest?.Cancel();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        readRequest = request;
        var ct = request.Token;
        currentConversation = null;
        UpdateToolbar();
        try
        {
            if (row is null)
            {
                ReadingPane.ShowConversation(null, null);
                return;
            }
            if (row.Conversation.DraftId is not null)
            {
                ReadingPane.ShowStatus(row.Subject, "Choose Edit draft to continue writing.");
                return;
            }
            ReadingPane.ShowStatus("Opening conversation…");
            var conversation = await row.Mailbox.GetConversationAsync(row.Conversation.Id, ct);
            ct.ThrowIfCancellationRequested();
            currentConversation = conversation;
            ReadingPane.ShowConversation(conversation, row.Mailbox);
            CollectRecipients(row.Mailbox, conversation);
            if (markRead && conversation.IsUnread)
            {
                // Finish this explicit read even if the user opens another conversation first.
                await row.Mailbox.ApplyAsync(conversation, MailAction.MarkRead, lifetime.Token);
                ReplaceRow(row.Key, item => item with { IsUnread = false });
                if (ThreadList.SelectedItem is ThreadRow current && current.Key == row.Key)
                    currentConversation = conversation with { IsUnread = false };
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!ct.IsCancellationRequested)
            {
                if (currentConversation is null)
                    ReadingPane.ShowStatus("Couldn’t open this conversation", FriendlyError(error));
                else
                    StatusText.Text = FriendlyError(error);
            }
        }
        finally
        {
            if (readRequest == request)
            {
                readRequest = null;
                UpdateToolbar();
            }
        }
    }

    private void ClearReading()
    {
        currentConversation = null;
        ReadingPane.ShowConversation(null, null);
        UpdateToolbar();
    }

    private void ReplaceRow(string key, Func<MailConversation, MailConversation> change)
    {
        int index = rows.ToList().FindIndex(item => item.Key == key);
        if (index < 0)
            return;
        var row = rows[index];
        bool isSelected = ThreadList.SelectedItem is ThreadRow selected && selected.Key == key;
        changingSelection = true;
        rows[index] = MakeRow(row.Mailbox, change(row.Conversation));
        if (isSelected)
            ThreadList.SelectedIndex = index;
        changingSelection = false;
    }

    private void UpdateToolbar()
    {
        var row = ThreadList.SelectedItem as ThreadRow;
        var conversation = row?.Conversation;
        bool isDraft = conversation?.DraftId is not null;
        ReadingToolbar.IsEnabled = row is not null && !changingThread && (isDraft || readRequest is null);
        EditDraftButton.Visibility = isDraft ? Visibility.Visible : Visibility.Collapsed;
        ApplyLabelsButton.Visibility = MoveButton.Visibility = StarButton.Visibility =
            UnreadButton.Visibility = ArchiveButton.Visibility = isDraft ? Visibility.Collapsed : Visibility.Visible;
        ArchiveButton.Content = conversation?.IsInInbox == true ? "Archive" : "Move to Inbox";
        ArchiveButton.IsEnabled = conversation?.IsTrashed != true;
        StarButton.Content = conversation?.IsStarred == true ? "Unstar" : "Star";
        UnreadButton.Content = conversation?.IsUnread == true ? "Mark read" : "Mark unread";
        TrashButton.Content = isDraft ? "Delete draft" : conversation?.IsTrashed == true ? "Restore" : "Trash";
    }

    private static string FriendlyError(Exception error) => error is OperationCanceledException
        ? "The request timed out. Try again."
        : error.Message;

    private sealed record NavItem(string Title, string Glyph, MailFolder? Folder = null,
        string? AccountId = null, MailLabel? Label = null, string? Description = null)
    {
        public Brush IconBrush
        {
            get
            {
                if (Label?.Color is { } color)
                {
                    try { return new SolidColorBrush((Color)ColorConverter.ConvertFromString(color)); }
                    catch (FormatException) { }
                }
                return (Brush)Application.Current.FindResource(Label is null ? "MutedBrush" : "AccentBrush");
            }
        }
    }

    private sealed record ThreadRow(IMailbox Mailbox, MailConversation Conversation, bool ShowAccount, IReadOnlyList<NavItem> Labels)
    {
        public string Key => $"{Mailbox.Account.Id}/{Conversation.DraftId ?? Conversation.Id}";
        public string Sender => string.IsNullOrWhiteSpace(Conversation.Sender) ? "(Unknown sender)" : Conversation.Sender;
        public string Subject => string.IsNullOrWhiteSpace(Conversation.Subject) ? "(No subject)" : Conversation.Subject;
        public string Snippet => Conversation.Snippet.Replace('\r', ' ').Replace('\n', ' ');
        public string AccountName => Mailbox.Account.Address;
        public string Date => Conversation.Date.ToLocalTime().ToString("MMM d");
        public FontWeight SubjectWeight => Conversation.IsUnread ? FontWeights.SemiBold : FontWeights.Normal;
        public Visibility AccountVisibility => ShowAccount ? Visibility.Visible : Visibility.Collapsed;
        public Visibility UnreadVisibility => Conversation.IsUnread ? Visibility.Visible : Visibility.Hidden;
        public Visibility StarVisibility => Conversation.IsStarred ? Visibility.Visible : Visibility.Collapsed;
        public Visibility AttachmentVisibility => Conversation.HasAttachments ? Visibility.Visible : Visibility.Collapsed;
    }
}
