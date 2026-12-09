using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;
using Forms = System.Windows.Forms;

namespace OpenInbox.Windows;

public partial class MainWindow
{
    private void OpenAccountMenu(object sender, RoutedEventArgs e)
    {
        var menu = MakeMenu(AccountsButton);
        if (loadingAccounts)
        {
            AddMenu(menu, "Cancel Gmail sign-in", () => signInCancellation?.Cancel());
        }
        else
        {
            AddMenu(menu, "Import Desktop Client JSON…", ImportClient);
            AddMenu(menu, "Enter Client Details…", EnterClientDetails);
            if (gmail.Mailboxes.Count > 0)
                menu.Items.Add(new Separator());
            foreach (var mailbox in gmail.Mailboxes)
            {
                var account = AddMenu(menu, mailbox.Account.Address);
                AddMenu(account, "Reconnect…", async () => await ChangeAccounts(
                    ct => gmail.ReconnectAsync(mailbox.Account.Id, ct)));
                AddMenu(account, "Remove account…", async () => await RemoveAccount(mailbox));
            }
        }
        menu.IsOpen = true;
    }

    private async void ImportClient()
    {
        var picker = new OpenFileDialog { Title = "Import Google Desktop OAuth client", Filter = "JSON files (*.json)|*.json" };
        if (picker.ShowDialog(this) == true)
            await ChangeAccounts(ct => gmail.ConnectAsync(picker.FileName, ct));
    }

    private async void EnterClientDetails()
    {
        var content = new StackPanel();
        content.Children.Add(new TextBlock { Text = "Use a Desktop OAuth client from a Google Cloud project you control.", TextWrapping = TextWrapping.Wrap });
        var clientId = new TextBox();
        var secret = new PasswordBox { Padding = new Thickness(8, 5, 8, 5) };
        AddField(content, "Desktop client ID", clientId);
        AddField(content, "Desktop client secret", secret);
        if (ShowDialog("Gmail Desktop OAuth client", "Continue in browser", content, focus: clientId))
            await ChangeAccounts(ct => gmail.ConnectAsync(clientId.Text, secret.Password, ct));
        secret.Clear();
    }

    private async Task ChangeAccounts(Func<CancellationToken, Task<IMailbox>> connect)
    {
        if (loadingAccounts)
            return;
        loadingAccounts = true;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        signInCancellation = request;
        StatusText.Text = "Finish signing in to Gmail in your browser.";
        try
        {
            var mailbox = await connect(request.Token);
            ResetToInbox(mailbox.Account.Id);
            await RefreshView(navigation: true, refreshLabels: true);
            ApplyAppearance();
            _ = CheckForNewMail();
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested)
        {
            if (!lifetime.IsCancellationRequested)
                StatusText.Text = "Gmail sign-in canceled.";
        }
        catch (Exception error) { StatusText.Text = $"Couldn’t connect Gmail. {FriendlyError(error)}"; }
        finally
        {
            signInCancellation = null;
            loadingAccounts = false;
        }
    }

    private async Task RemoveAccount(IMailbox mailbox)
    {
        if (MessageBox.Show(this, $"Remove the saved Gmail sign-in for {mailbox.Account.Address} from this computer?",
            "Remove Gmail account", MessageBoxButton.YesNo, MessageBoxImage.Question) != MessageBoxResult.Yes)
            return;
        var id = mailbox.Account.Id;
        try
        {
            gmail.Remove(id);
            labels.Remove(id);
            historyCursors.Remove(id);
            recentRecipients.Remove(id);
            if (preferences.DefaultFrom == id)
                preferences.DefaultFrom = null;
            preferences.MutedAccounts.Remove(id);
            var nextAccount = accountId == id ? gmail.Mailboxes.Count > 0 ? UnifiedId : sample.Account.Id : accountId;
            ResetToInbox(nextAccount);
            await RefreshView(navigation: true, refreshLabels: true);
            ApplyAppearance();
            SavePreferences();
        }
        catch (Exception error) { StatusText.Text = FriendlyError(error); }
    }

    private void ResetToInbox(string nextAccount)
    {
        changingSelection = true;
        accountId = nextAccount;
        folder = MailFolder.Inbox;
        selectedLabel = null;
        FolderList.SelectedIndex = 0;
        CategoryList.SelectedIndex = 0;
        LabelList.SelectedIndex = -1;
        ResetSearch();
        PopulateAccounts();
        changingSelection = false;
    }

    private IMailbox? FindMailbox(string? id) => id == sample.Account.Id ? sample
        : gmail.Mailboxes.FirstOrDefault(mailbox => mailbox.Account.Id == id);

    private void OpenPreferencesMenu(object sender, RoutedEventArgs e)
    {
        var menu = MakeMenu(PreferencesButton);
        AddAccountColorMenu(menu);
        var defaultFrom = AddMenu(menu, "Default From");
        var preferred = AddMenu(defaultFrom, "Automatic", () => SetDefaultFrom(null));
        preferred.IsCheckable = true;
        preferred.IsChecked = preferences.DefaultFrom is null;
        foreach (var mailbox in gmail.Mailboxes)
        {
            var item = AddMenu(defaultFrom, mailbox.Account.Address, () => SetDefaultFrom(mailbox.Account.Id));
            item.IsCheckable = true;
            item.IsChecked = preferences.DefaultFrom == mailbox.Account.Id;
        }
        var alerts = AddMenu(menu, "New inbox mail notifications", () =>
        {
            preferences.Notifications = !preferences.Notifications;
            SavePreferences();
            UpdateTray();
        });
        alerts.IsCheckable = true;
        alerts.IsChecked = preferences.Notifications;

        var notificationAccounts = AddMenu(menu, "Notification accounts");
        notificationAccounts.IsEnabled = gmail.Mailboxes.Count > 0;
        foreach (var mailbox in gmail.Mailboxes)
        {
            var id = mailbox.Account.Id;
            var item = AddMenu(notificationAccounts, mailbox.Account.Address, () =>
            {
                if (!preferences.MutedAccounts.Add(id))
                    preferences.MutedAccounts.Remove(id);
                SavePreferences();
            });
            item.IsCheckable = true;
            item.IsChecked = !preferences.MutedAccounts.Contains(id);
        }
        AddMenu(menu, "Send test notification", () => ShowNotification("Windows notifications are working."));
        var hidden = AddMenu(menu, "Hidden labels");
        foreach (var mailbox in VisibleMailboxes)
        foreach (var label in LabelsFor(mailbox).Where(label => label.IsHidden).OrderBy(label => label.Name))
        {
            var title = accountId == UnifiedId ? $"{label.Name} · {mailbox.Account.Address}" : label.Name;
            AddMenu(hidden, title, async () => await ChangeLabel(mailbox, label));
        }
        hidden.IsEnabled = hidden.HasItems;
        menu.IsOpen = true;
    }

    private void SetDefaultFrom(string? account)
    {
        preferences.DefaultFrom = account;
        SavePreferences();
    }

    private void SavePreferences()
    {
        try { preferences.Save(); }
        catch (Exception error) { StatusText.Text = $"Couldn’t save settings. {FriendlyError(error)}"; }
    }

    private readonly Dictionary<string, string> historyCursors = [];
    private readonly HashSet<string> pendingInboxRefresh = [];

    private async Task CheckForNewMail()
    {
        if (polling || gmail.Mailboxes.Count == 0 || lifetime.IsCancellationRequested)
            return;
        polling = true;
        try
        {
            var checks = await Task.WhenAll(gmail.Mailboxes.Select(async mailbox =>
            {
                string id = mailbox.Account.Id;
                try
                {
                    var change = await gmail.GetInboxChangesAsync(id, historyCursors.GetValueOrDefault(id), lifetime.Token);
                    if (FindMailbox(id) is not null)
                    {
                        historyCursors[id] = change.HistoryId;
                        if (change.Count > 0 || change.RequiresRefresh)
                            pendingInboxRefresh.Add(id);
                    }
                    return (Id: id, change.Count);
                }
                catch (Exception error) when (error is not OperationCanceledException || !lifetime.IsCancellationRequested)
                {
                    // Explicit refresh surfaces authorization or network errors to the user.
                    return (Id: id, Count: 0);
                }
            }));
            if (lifetime.IsCancellationRequested)
                return;
            int alerts = checks.Where(check => !preferences.MutedAccounts.Contains(check.Id)).Sum(check => check.Count);
            if (alerts > 0 && preferences.Notifications)
                ShowNotification(alerts == 1 ? "1 new inbox message" : $"{alerts} new inbox messages");
            var refresh = VisibleMailboxes.Select(mailbox => mailbox.Account.Id).Where(pendingInboxRefresh.Contains).ToArray();
            if (!listBusy && !changingThread && search.Length == 0 && folder == MailFolder.Inbox && refresh.Length > 0)
            {
                pendingInboxRefresh.ExceptWith(refresh);
                await RefreshView(background: true);
            }
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        finally { polling = false; }
    }

    private void UpdateTray()
    {
        if (tray is not null)
            tray.Visible = preferences.Notifications;
        else if (preferences.Notifications)
            MakeTray().Visible = true;
    }

    private Forms.NotifyIcon MakeTray()
    {
        if (tray is not null)
            return tray;
        using var source = Application.GetResourceStream(new Uri("OpenInboxIcon.ico", UriKind.Relative)).Stream;
        trayIcon = new System.Drawing.Icon(source, 32, 32);
        tray = new Forms.NotifyIcon { Icon = trayIcon, Text = "Open Inbox" };
        tray.BalloonTipClicked += (_, _) => Activate();
        tray.DoubleClick += (_, _) => Activate();
        tray.BalloonTipClosed += (_, _) => UpdateTray();
        return tray;
    }

    private void ShowNotification(string message)
    {
        var icon = MakeTray();
        icon.Visible = true;
        icon.ShowBalloonTip(5000, "Open Inbox", message, Forms.ToolTipIcon.None);
        if (!preferences.Notifications)
        {
            var timer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(8) };
            timer.Tick += (_, _) => { timer.Stop(); if (!lifetime.IsCancellationRequested) UpdateTray(); };
            timer.Start();
        }
    }

    private sealed class Preferences
    {
        private string path = "";

        public string? DefaultFrom { get; set; }
        public bool Notifications { get; set; }
        public HashSet<string> MutedAccounts { get; set; } = [];
        public Dictionary<string, string> AccountColorChoices { get; set; } = [];

        public static Preferences Load(string directory)
        {
            string path = Path.Combine(directory, "settings.json");
            Preferences settings = new();
            try
            {
                if (File.Exists(path))
                    settings = JsonSerializer.Deserialize<Preferences>(File.ReadAllText(path)) ?? settings;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { }
            settings.AccountColorChoices ??= [];
            settings.path = path;
            return settings;
        }

        public void Save()
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var temporary = $"{path}.{Guid.NewGuid():N}.tmp";
            try
            {
                File.WriteAllText(temporary, JsonSerializer.Serialize(this));
                File.Move(temporary, path, overwrite: true);
            }
            finally { File.Delete(temporary); }
        }
    }
}
