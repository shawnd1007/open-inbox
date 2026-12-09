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
    private static readonly string[] Categories = ["All", "Primary", "Social", "Promotions", "Updates", "Forums"];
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
    private string? readingKey;
    private int mailViewVersion;

    public MainWindow()
    {
        string directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenInbox");
        gmail = new GmailAccounts(directory);
        preferences = Preferences.Load(directory);
        accountId = gmail.Mailboxes.Count > 0 ? UnifiedId : sample.Account.Id;
        InitializeAppearance();
        InitializeComponent();
        ThreadList.ItemsSource = rows;
        FolderList.ItemsSource = FolderItems();
        FolderList.SelectedIndex = 0;
        CategoryList.ItemsSource = CategoryItems();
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
        StopWatchingAppearance();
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
            AccountId: mailbox.Account.Id, Description: mailbox.Account.Address, Accent: GetAccountAccent(mailbox.Account))));
        accounts.Add(new("Sample Mailbox", "\uE715", AccountId: sample.Account.Id, Accent: GetAccountAccent(sample.Account)));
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
            mailViewVersion++;
            readRequest?.Cancel();
            changingSelection = true;
            rows.Clear();
            changingSelection = false;
            selectionAnchor = selectionLead = null;
            ResetSwipe();
            ClearReading();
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
            folder == MailFolder.Inbox && CategoryList.SelectedIndex > 0 ? (CategoryList.SelectedItem as NavItem)?.Title : null,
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
        BindLabels(targets);
    }

    private void BindLabels(IEnumerable<IMailbox> targets)
    {
        var entries = targets.SelectMany(mailbox => LabelsFor(mailbox).Where(label => !label.IsHidden)
            .OrderBy(label => label.Name, StringComparer.CurrentCultureIgnoreCase)
            .Select(label => MakeLabel(mailbox, label, accountId == UnifiedId))).ToArray();
        bool previous = changingSelection;
        changingSelection = true;
        LabelList.ItemsSource = entries;
        LabelList.SelectedItem = entries.FirstOrDefault(item =>
            item.AccountId == selectedLabel?.AccountId && item.Label?.Id == selectedLabel?.Label?.Id);
        changingSelection = previous;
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
        return new(mailbox, conversation, accountId == UnifiedId, chips, GetAccountAccent(mailbox.Account));
    }

    private NavItem MakeLabel(IMailbox mailbox, MailLabel label, bool showAccount)
    {
        string display = showAccount ? $"{label.Name} · {mailbox.Account.Address}" : label.Name;
        return new(display, "\uE8EC", AccountId: mailbox.Account.Id, Label: label,
            Description: $"{label.Name} · {mailbox.Account.Address}", Accent: GetLabelAccent(mailbox.Account, label));
    }

    private void UpdateRows(IReadOnlyList<ThreadRow> next)
    {
        var oldRows = rows.ToArray();
        var oldKeys = SelectedRows().Select(item => item.Key).ToHashSet();
        var oldIndex = Array.FindIndex(oldRows, item => item.Key == selectionLead);
        if (oldIndex < 0)
            oldIndex = ThreadList.SelectedIndex;
        ResetSwipe();
        changingSelection = true;
        var nextKeys = next.Select(row => row.Key).ToHashSet();
        for (int index = rows.Count - 1; index >= 0; index--)
            if (!nextKeys.Contains(rows[index].Key))
                rows.RemoveAt(index);
        for (int index = 0; index < next.Count; index++)
        {
            var item = next[index];
            if (index >= rows.Count || rows[index].Key != item.Key)
            {
                int previousIndex = FindRow(item.Key);
                if (previousIndex >= 0)
                    rows.Move(previousIndex, index);
                else
                    rows.Insert(index, item);
            }
            if (!SameRow(rows[index], item))
                rows[index] = item;
        }
        var retained = rows.Where(row => oldKeys.Contains(row.Key)).ToArray();
        if (retained.Length == 0 && rows.Count > 0 && (oldKeys.Count > 0 || oldRows.Length == 0))
        {
            var now = rows.ToDictionary(row => row.Key);
            var neighbor = oldRows.Skip(oldIndex + 1).Concat(oldRows.Take(Math.Max(0, oldIndex)).Reverse())
                .Select(row => now.GetValueOrDefault(row.Key)).FirstOrDefault(row => row is not null);
            retained = [neighbor ?? rows[Math.Clamp(oldIndex, 0, rows.Count - 1)]];
        }
        RestoreSelection(retained);
        changingSelection = false;
        _ = UpdateReadingSelection(markRead: false);
    }

    private static bool SameRow(ThreadRow left, ThreadRow right)
    {
        if (ReferenceEquals(left, right))
            return true;
        var old = left.Conversation;
        var next = right.Conversation;
        return old with { LabelIds = next.LabelIds, FullyAppliedLabelIds = next.FullyAppliedLabelIds } == next
            && old.LabelIds.SequenceEqual(next.LabelIds)
            && (old.FullyAppliedLabelIds ?? []).SequenceEqual(next.FullyAppliedLabelIds ?? [])
            && left.ShowAccount == right.ShowAccount && SameBrush(left.AccountAccent, right.AccountAccent)
            && left.Labels.Count == right.Labels.Count && left.Labels.Zip(right.Labels).All(pair =>
                pair.First.Label == pair.Second.Label && SameBrush(pair.First.IconBrush, pair.Second.IconBrush));
    }

    private static bool SameBrush(Brush first, Brush second) => ReferenceEquals(first, second)
        || (first is SolidColorBrush left && second is SolidColorBrush right && left.Color == right.Color);

    private async void ThreadChanged(object sender, SelectionChangedEventArgs e)
    {
        if (changingSelection)
            return;
        ResetSwipe();
        var selected = SelectedRows();
        if (!selected.Any(row => row.Key == selectionLead))
            selectionLead = (e.AddedItems.OfType<ThreadRow>().LastOrDefault() ?? selected.LastOrDefault())?.Key;
        if (selectionAnchor is null || selected.Length < 2)
            selectionAnchor = selectionLead;
        await UpdateReadingSelection(markRead: false);
    }

    private void RestoreSelection(IReadOnlyList<ThreadRow> selected)
    {
        var keys = selected.Select(row => row.Key).ToHashSet();
        if (!keys.Contains(selectionLead ?? ""))
            selectionLead = selected.FirstOrDefault()?.Key;
        if (!keys.Contains(selectionAnchor ?? ""))
            selectionAnchor = selectionLead;
        if (SelectedRows().Select(row => row.Key).ToHashSet().SetEquals(keys))
            return;
        foreach (var item in ThreadList.SelectedItems.OfType<ThreadRow>().ToArray())
            if (!selected.Contains(item))
                ThreadList.SelectedItems.Remove(item);
        foreach (var item in selected)
            if (!ThreadList.SelectedItems.Contains(item))
                ThreadList.SelectedItems.Add(item);
    }

    private async Task UpdateReadingSelection(bool markRead)
    {
        var selected = SelectedRows();
        if (selected.Length != 1)
        {
            readRequest?.Cancel();
            if (selected.Length > 1)
            {
                currentConversation = null;
                readingKey = null;
                ReadingPane.ShowStatus($"{selected.Length} conversations selected");
            }
            else
                ClearReading();
            UpdateToolbar();
            return;
        }

        var row = selected[0];
        if (row.Key != readingKey || (currentConversation is { } open &&
            (row.Conversation.Date > open.Date || (markRead && row.Conversation.IsUnread))))
        {
            await ReadThread(row, markRead);
            return;
        }
        if (currentConversation is not null)
            ReadingPane.SetConversationLabels(row.Labels.Select(label => label.Pill));
        UpdateToolbar();
    }

    private async Task ReadThread(ThreadRow? row, bool markRead)
    {
        readRequest?.Cancel();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        readRequest = request;
        var ct = request.Token;
        currentConversation = null;
        readingKey = row?.Key;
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
            ReadingPane.ShowConversation(conversation, row.Mailbox, row.AccountAccent,
                row.Labels.Select(label => label.Pill), darkAppearance);
            CollectRecipients(row.Mailbox, conversation);
            if (markRead && conversation.IsUnread)
            {
                // Finish this explicit read even if the user opens another conversation first.
                await row.Mailbox.ApplyAsync(conversation, MailAction.MarkRead, lifetime.Token);
                if (rows.Any(item => item.Key == row.Key))
                    ApplyConfirmedRows(new HashSet<string> { row.Key }, item => WithAction(item, MailAction.MarkRead));
                if (readingKey == row.Key && currentConversation is not null)
                    currentConversation = WithAction(conversation, MailAction.MarkRead);
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!ct.IsCancellationRequested)
            {
                if (currentConversation is null)
                {
                    readingKey = null;
                    ReadingPane.ShowStatus("Couldn’t open this conversation", FriendlyError(error));
                }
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
        readingKey = null;
        currentConversation = null;
        ReadingPane.ShowConversation(null, null);
        UpdateToolbar();
    }

    private void UpdateToolbar()
    {
        var selected = SelectedRows();
        var regular = selected.Where(row => row.Conversation.DraftId is null).ToArray();
        bool isDraft = selected.Length != 0 && regular.Length == 0;
        bool willArchive = regular.Any(row => row.Conversation.IsInInbox);
        bool inTrash = regular.Length > 0 && regular.All(row => row.Conversation.IsTrashed);
        bool sameAccount = regular.Select(row => row.Mailbox.Account.Id).Distinct().Count() == 1;
        ReadingToolbar.IsEnabled = selected.Length != 0 && !changingThread;
        EditDraftButton.Visibility = isDraft && selected.Length == 1 ? Visibility.Visible : Visibility.Collapsed;
        ApplyLabelsButton.Visibility = MoveButton.Visibility = StarButton.Visibility =
            UnreadButton.Visibility = ArchiveButton.Visibility = isDraft ? Visibility.Collapsed : Visibility.Visible;
        ArchiveButton.Content = willArchive ? "Archive" : "Move to Inbox";
        ArchiveButton.IsEnabled = regular.Any(row => !row.Conversation.IsTrashed);
        StarButton.Content = regular.Length > 0 && regular.All(row => row.Conversation.IsStarred) ? "Unstar" : "Star";
        UnreadButton.Content = regular.Any(row => row.Conversation.IsUnread) ? "Mark read" : "Mark unread";
        TrashButton.Content = isDraft ? "Delete draft" : inTrash ? "Restore" : "Trash";
        TrashButton.IsEnabled = !isDraft || selected.Length == 1;
        ApplyLabelsButton.IsEnabled = sameAccount;
        MoveButton.IsEnabled = sameAccount && regular.All(row => !row.Conversation.IsTrashed);
        bool canReply = selected.Length == 1 && currentConversation?.Messages is { Count: > 0 } && !isDraft;
        ReplyButton.IsEnabled = ReplyAllButton.IsEnabled = ForwardButton.IsEnabled = canReply;
        ReplyButton.Visibility = ReplyAllButton.Visibility = ForwardButton.Visibility = isDraft ? Visibility.Collapsed : Visibility.Visible;
    }

    private static string FriendlyError(Exception error) => error is OperationCanceledException
        ? "The request timed out. Try again."
        : error.Message;

    private IEnumerable<NavItem> FolderItems() => Folders.Select(item => item with { Accent = GetFolderAccent(item.Folder!.Value) }).ToArray();

    private IEnumerable<NavItem> CategoryItems()
    {
        string[] glyphs = ["\uE8FD", "\uE715", "\uE716", "\uE8EC", "\uEA8F", "\uE8BD"];
        return Categories.Select((category, index) => new NavItem(category, glyphs[index], Accent: GetCategoryAccent(category))).ToArray();
    }

    private void RefreshAppearanceBindings()
    {
        bool previous = changingSelection;
        changingSelection = true;
        int category = CategoryList.SelectedIndex;
        int selectedFolder = FolderList.SelectedIndex;
        PopulateAccounts();
        FolderList.ItemsSource = FolderItems();
        FolderList.SelectedIndex = selectedFolder;
        CategoryList.ItemsSource = CategoryItems();
        CategoryList.SelectedIndex = category;
        BindLabels(VisibleMailboxes);
        changingSelection = previous;
        UpdateRows(rows.Select(row => MakeRow(row.Mailbox, row.Conversation)).ToArray());
        if (SelectedRows() is [var row])
            ReadingPane.SetAppearance(row.AccountAccent, darkAppearance);
    }

    private sealed record NavItem(string Title, string Glyph, MailFolder? Folder = null,
        string? AccountId = null, MailLabel? Label = null, string? Description = null, Brush? Accent = null)
    {
        public Brush IconBrush => Accent ?? (Brush)Application.Current.FindResource("MutedBrush");
        public Brush ChipBackground => AccountColors.BadgeBackground(IconBrush, solid: Label?.Color is not null);
        public Brush ChipForeground => AccountColors.BadgeForeground(ChipBackground, Label?.TextColor);
        public LabelPill Pill => new(Title, ChipBackground, ChipForeground);
    }

    private sealed class ThreadRow(IMailbox mailbox, MailConversation conversation, bool showAccount,
        IReadOnlyList<NavItem> labels, Brush accountAccent) : INotifyPropertyChanged
    {
        private string? revealedAction;
        public event PropertyChangedEventHandler? PropertyChanged;
        public IMailbox Mailbox { get; } = mailbox;
        public MailConversation Conversation { get; } = conversation;
        public bool ShowAccount { get; } = showAccount;
        public IReadOnlyList<NavItem> Labels { get; } = labels;
        public Brush AccountAccent { get; } = accountAccent;

        public string? RevealedAction
        {
            get => revealedAction;
            set
            {
                if (revealedAction == value)
                    return;
                revealedAction = value;
                PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(RevealedAction)));
            }
        }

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
