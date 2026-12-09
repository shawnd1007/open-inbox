using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using Microsoft.Win32;
using OpenInbox.Windows.Views;

namespace OpenInbox.Windows;

public partial class MainWindow
{
    private bool darkAppearance;
    private ResourceDictionary? appearanceResources;

    private void InitializeAppearance()
    {
        SetAppearanceResources(WindowsUsesDarkAppearance());
        SystemEvents.UserPreferenceChanged += WindowsAppearanceChanged;
    }

    private void StopWatchingAppearance() => SystemEvents.UserPreferenceChanged -= WindowsAppearanceChanged;

    private void WindowsAppearanceChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (lifetime.IsCancellationRequested)
                return;

            bool useDark = WindowsUsesDarkAppearance();
            if (darkAppearance == useDark)
                return;

            SetAppearanceResources(useDark);
            ApplyAppearance();
        });
    }

    private void SetAppearanceResources(bool useDark)
    {
        var resources = Application.Current.Resources;
        var next = (ResourceDictionary)resources[useDark ? "DarkPalette" : "LightPalette"];
        var merged = resources.MergedDictionaries;
        if (appearanceResources is null)
            merged.Add(next);
        else
            merged[merged.IndexOf(appearanceResources)] = next;
        appearanceResources = next;
        darkAppearance = useDark;
    }

    private static bool WindowsUsesDarkAppearance()
    {
        try
        {
            return Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
                "AppsUseLightTheme", 1) is 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            return false;
        }
    }

    private void ApplyAppearance()
    {
        RefreshAppearanceBindings();
        foreach (var composer in OwnedWindows.OfType<ComposeWindow>())
            composer.RefreshSenderAccent();
    }

    private Brush GetAccountAccent(MailAccount account)
    {
        if (account.IsSample)
            return ThemeBrush("AccentBrush");
        return SwatchBrush(AccountColors.Resolve(account.Id, gmail.Mailboxes.Select(mailbox => mailbox.Account.Id),
            preferences.AccountColorChoices));
    }

    private Brush GetLabelAccent(MailAccount account, MailLabel label) =>
        AccountColors.BrushFromHex(label.Color) ?? GetAccountAccent(account);

    private Brush GetFolderAccent(MailFolder folder) => folder switch
    {
        MailFolder.Inbox => ThemeBrush("AccentBrush"),
        MailFolder.Starred => ThemeBrush("StarredBrush"),
        MailFolder.Sent => SwatchBrush(AccountSwatch.Green),
        MailFolder.Spam or MailFolder.Trash => ThemeBrush("TrashBrush"),
        _ => ThemeBrush("MutedBrush")
    };

    private Brush GetCategoryAccent(string category) => category switch
    {
        "Primary" or "CATEGORY_PERSONAL" => SwatchBrush(AccountSwatch.Blue),
        "Social" or "CATEGORY_SOCIAL" => SwatchBrush(AccountSwatch.Teal),
        "Promotions" or "CATEGORY_PROMOTIONS" => SwatchBrush(AccountSwatch.Green),
        "Updates" or "CATEGORY_UPDATES" => SwatchBrush(AccountSwatch.Amber),
        "Forums" or "CATEGORY_FORUMS" => SwatchBrush(AccountSwatch.Purple),
        _ => ThemeBrush("AccentBrush")
    };

    private Brush SwatchBrush(AccountSwatch swatch) => AccountColors.SwatchBrush(swatch, darkAppearance);

    private static Brush ThemeBrush(string key) => (Brush)Application.Current.FindResource(key);

    private void AddAccountColorMenu(ItemsControl preferencesMenu)
    {
        var colors = AddMenu(preferencesMenu, "Account colors");
        if (gmail.Mailboxes.Count == 0)
        {
            AddMenu(colors, "Connect Gmail to choose an account color").IsEnabled = false;
            return;
        }

        foreach (var mailbox in gmail.Mailboxes)
        {
            var account = mailbox.Account;
            var selected = AccountColors.Selected(account.Id, preferences.AccountColorChoices);
            var accountMenu = AddMenu(colors, account.Address);
            accountMenu.Icon = SwatchDot(GetAccountAccent(account));
            AddColorChoice(accountMenu, account, null, selected);
            foreach (var swatch in AccountColors.Swatches)
                AddColorChoice(accountMenu, account, swatch, selected);
        }
    }

    private void AddColorChoice(MenuItem menu, MailAccount account, AccountSwatch? choice, AccountSwatch? selected)
    {
        string name = choice?.ToString() ?? "Automatic";
        var option = AddMenu(menu, name, () =>
        {
            AccountColors.SetChoice(account.Id, choice, preferences.AccountColorChoices);
            SavePreferences();
            ApplyAppearance();
        });
        option.IsCheckable = true;
        option.IsChecked = choice == selected;

        if (choice is { } swatch)
        {
            var header = new StackPanel { Orientation = Orientation.Horizontal };
            var dot = SwatchDot(SwatchBrush(swatch));
            dot.Margin = new Thickness(0, 0, 7, 0);
            header.Children.Add(dot);
            header.Children.Add(new TextBlock { Text = name });
            option.Header = header;
            AutomationProperties.SetName(option, name);
        }
    }

    private static Ellipse SwatchDot(Brush accent) => new()
    {
        Width = 9, Height = 9, Fill = accent, Stroke = Brushes.DimGray, StrokeThickness = 0.75
    };
}
