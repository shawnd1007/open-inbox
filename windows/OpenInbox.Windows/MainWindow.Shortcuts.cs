using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;

namespace OpenInbox.Windows;

public partial class MainWindow
{
    private const ModifierKeys Ctrl = ModifierKeys.Control;
    private const ModifierKeys Shift = ModifierKeys.Shift;
    private const ModifierKeys Alt = ModifierKeys.Alt;
    private string? selectionAnchor;
    private string? selectionLead;
    private ThreadRow? pressedRow;
    private Point pointerStart;
    private int pointerClicks;
    private ThreadRow? touchedRow;
    private Point touchStart;
    private ThreadRow? swipeRow;

    private async void WindowKeyDown(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        var modifiers = Keyboard.Modifiers;
        var source = Keyboard.FocusedElement as DependencyObject;
        bool typing = HasAncestor<TextBoxBase>(source) || HasAncestor<PasswordBox>(source);
        bool navigatingSidebar = source is not null && !ThreadList.IsKeyboardFocusWithin
            && (AccountList.IsKeyboardFocusWithin || FolderList.IsKeyboardFocusWithin ||
                LabelList.IsKeyboardFocusWithin || CategoryList.IsKeyboardFocusWithin);

        if ((key, modifiers) is (Key.F, Ctrl or (Ctrl | Shift) or (Ctrl | Alt)))
        {
            e.Handled = true;
            SearchBox.Focus();
            SearchBox.SelectAll();
            return;
        }
        if ((key, modifiers) is (Key.F1, ModifierKeys.None) or (Key.Oem2, Ctrl))
        {
            e.Handled = true;
            if (!e.IsRepeat)
                ShowShortcuts();
            return;
        }
        if ((key, modifiers) is (Key.F5, ModifierKeys.None) or (Key.K, (Ctrl | Alt)) or (Key.R, (Ctrl | Alt)))
        {
            e.Handled = true;
            if (!e.IsRepeat)
                await RefreshView(refreshLabels: true);
            return;
        }
        if ((key, modifiers) is (Key.N, Ctrl) or (Key.W, Ctrl) or (Key.OemComma, Ctrl))
        {
            e.Handled = true;
            if (e.IsRepeat)
                return;
            if (key == Key.N)
                ComposeNew();
            else if (key == Key.W)
                Close();
            else
                OpenPreferencesMenu(PreferencesButton, new RoutedEventArgs());
            return;
        }
        if (typing)
            return;

        var select = (key, modifiers) switch
        {
            (Key.Up, ModifierKeys.None or Shift) when !navigatingSidebar => -1,
            (Key.Down, ModifierKeys.None or Shift) when !navigatingSidebar => 1,
            (Key.OemOpenBrackets, Ctrl) => -1,
            (Key.OemCloseBrackets, Ctrl) => 1,
            _ => 0
        };
        if (select != 0)
        {
            e.Handled = true;
            await NavigateThread(select, modifiers == Shift);
            return;
        }
        if ((key, modifiers) is (Key.Escape, ModifierKeys.None))
        {
            e.Handled = swipeRow is not null || SelectedRows().Length > 0;
            if (e.Handled && !e.IsRepeat)
                await SelectThreads([], null);
            return;
        }
        if (e.IsRepeat)
            return;
        switch (key, modifiers)
        {
            case (Key.A, Ctrl):
                e.Handled = true;
                await SelectThreads(rows.ToArray(), selectionLead ?? rows.FirstOrDefault()?.Key);
                return;
            case (Key.M, Ctrl | Shift):
                e.Handled = true;
                OpenMoveMenu(MoveButton, new RoutedEventArgs());
                return;
            case (Key.L, Ctrl):
                e.Handled = true;
                ApplyLabels(ApplyLabelsButton, new RoutedEventArgs());
                return;
            case (Key.N, Ctrl | Shift):
                e.Handled = true;
                CreateLabel(this, new RoutedEventArgs());
                return;
            case (Key.R, Ctrl):
            case (Key.R, Ctrl | Shift):
            case (Key.J, Ctrl):
                e.Handled = true;
                ReplyToLatest(key == Key.J ? ReplyKind.Forward : modifiers == Ctrl ? ReplyKind.Reply : ReplyKind.ReplyAll);
                return;
        }
        var action = (key, modifiers) switch
        {
            (Key.E, Ctrl) => MailAction.Archive,
            (Key.Delete, ModifierKeys.None or Ctrl) => MailAction.Trash,
            (Key.T or Key.Q, Ctrl) => MailAction.MarkRead,
            (Key.T, Ctrl | Shift) or (Key.U, Ctrl) => MailAction.MarkUnread,
            (Key.D5 or Key.NumPad5, Ctrl) => ToggleStarAction(SelectedRows()),
            _ => (MailAction?)null
        };
        if (action is { } requested)
        {
            e.Handled = true;
            await ApplyToSelection(requested);
        }
    }

    private async Task NavigateThread(int direction, bool extend)
    {
        if (rows.Count == 0)
            return;
        int current = FindRow(selectionLead);
        if (current < 0)
            current = direction > 0 ? -1 : rows.Count;
        var target = rows[Math.Clamp(current + direction, 0, rows.Count - 1)];
        ThreadList.ScrollIntoView(target);
        if (ThreadList.ItemContainerGenerator.ContainerFromItem(target) is ListBoxItem item)
            item.Focus();
        await SelectThread(target, extend ? Shift : ModifierKeys.None);
    }

    private int FindRow(string? key)
    {
        for (int index = 0; index < rows.Count; index++)
            if (rows[index].Key == key)
                return index;
        return -1;
    }

    private Task SelectThread(ThreadRow row, ModifierKeys modifiers, bool markSampleRead = false)
    {
        if ((modifiers & Shift) != 0 && FindRow(selectionAnchor) is var anchor && anchor >= 0)
        {
            int target = FindRow(row.Key);
            if (target < 0)
                return Task.CompletedTask;
            return SelectThreads(rows.Skip(Math.Min(anchor, target)).Take(Math.Abs(anchor - target) + 1).ToArray(),
                row.Key, keepAnchor: true);
        }
        if ((modifiers & Ctrl) != 0)
        {
            var previous = SelectedRows();
            var selected = previous.Any(item => item.Key == row.Key)
                ? previous.Where(item => item.Key != row.Key).ToArray() : [.. previous, row];
            return SelectThreads(selected, row.Key);
        }
        return SelectThreads([row], row.Key, markRead: markSampleRead && row.Mailbox.Account.IsSample && modifiers == ModifierKeys.None);
    }

    private async Task SelectThreads(IReadOnlyList<ThreadRow> selected, string? lead, bool keepAnchor = false, bool markRead = false)
    {
        ResetSwipe();
        selectionLead = lead;
        if (!keepAnchor)
            selectionAnchor = lead;
        changingSelection = true;
        RestoreSelection(selected);
        changingSelection = false;
        await UpdateReadingSelection(markRead);
    }

    private ThreadRow? RowFromInput(object source) =>
        source is DependencyObject element && ItemsControl.ContainerFromElement(ThreadList, element) is ListBoxItem item
            && !HasAncestor<ButtonBase>(element) ? item.Content as ThreadRow : null;

    private void ThreadPointerDown(object sender, MouseButtonEventArgs e)
    {
        if (e.StylusDevice is not null || RowFromInput(e.OriginalSource) is not { } row)
            return;
        pressedRow = row;
        pointerStart = e.GetPosition(ThreadList);
        pointerClicks = e.ClickCount;
        ThreadList.CaptureMouse();
        e.Handled = true;
    }

    private async void ThreadPointerUp(object sender, MouseButtonEventArgs e)
    {
        if (e.StylusDevice is not null || pressedRow is not { } row)
            return;
        e.Handled = true;
        pressedRow = null;
        int clicks = pointerClicks;
        ThreadList.ReleaseMouseCapture();
        if (!rows.Contains(row))
            return;
        var delta = e.GetPosition(ThreadList) - pointerStart;
        if (IsHorizontalSwipe(delta))
        {
            RevealSwipe(row, delta.X);
            return;
        }
        if (Math.Abs(delta.Y) > SystemParameters.MinimumVerticalDragDistance * 2)
            return;
        if (ThreadList.ItemContainerGenerator.ContainerFromItem(row) is ListBoxItem item)
            item.Focus();
        await SelectThread(row, Keyboard.Modifiers, markSampleRead: true);
        if (clicks == 2 && Keyboard.Modifiers == ModifierKeys.None && SelectedRows() is [var selected] && selected.Key == row.Key)
            await EditDraft();
    }

    private void ThreadTouchDown(object sender, TouchEventArgs e)
    {
        touchedRow = RowFromInput(e.OriginalSource);
        touchStart = e.GetTouchPoint(ThreadList).Position;
    }

    private void ThreadTouchUp(object sender, TouchEventArgs e)
    {
        if (touchedRow is not { } row)
            return;
        touchedRow = null;
        var delta = e.GetTouchPoint(ThreadList).Position - touchStart;
        if (IsHorizontalSwipe(delta) && rows.Contains(row))
        {
            e.Handled = true;
            RevealSwipe(row, delta.X);
        }
    }

    private static bool IsHorizontalSwipe(Vector delta) => Math.Abs(delta.X) >= 48 &&
        Math.Abs(delta.X) >= Math.Abs(delta.Y) * 1.5;

    private void RevealSwipe(ThreadRow row, double direction)
    {
        ResetSwipe();
        if (changingThread || row.Conversation.DraftId is not null ||
            (direction < 0 && (!row.Conversation.IsInInbox || row.Conversation.IsTrashed)))
            return;
        swipeRow = row;
        row.RevealedAction = direction < 0 ? "Archive" : row.Conversation.IsUnread ? "Mark read" : "Mark unread";
    }

    private void ResetSwipe()
    {
        if (swipeRow is null)
            return;
        swipeRow.RevealedAction = null;
        swipeRow = null;
    }

    private async void SwipeActionClicked(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: ThreadRow row } && row.RevealedAction is { } action)
        {
            ResetSwipe();
            await ApplyToSelection(action == "Archive" ? MailAction.Archive
                : action == "Mark read" ? MailAction.MarkRead : MailAction.MarkUnread, [row]);
        }
    }

    private static bool HasAncestor<T>(DependencyObject? element) where T : DependencyObject
    {
        while (element is not null)
        {
            if (element is T)
                return true;
            element = element is Visual || element is System.Windows.Media.Media3D.Visual3D
                ? VisualTreeHelper.GetParent(element) : LogicalTreeHelper.GetParent(element);
        }
        return false;
    }

    private void ReplyToolbarClicked(object sender, RoutedEventArgs e) => ReplyToLatest(sender == ReplyButton
        ? ReplyKind.Reply : sender == ReplyAllButton ? ReplyKind.ReplyAll : ReplyKind.Forward);

    private void ReplyToLatest(ReplyKind kind)
    {
        if (!changingThread && SelectedRows().Length == 1 && currentConversation?.Messages is { Count: > 0 } messages)
            Reply(messages[^1], kind);
    }

    private void ShortcutsClicked(object sender, RoutedEventArgs e) => ShowShortcuts();

    private void ShowShortcuts()
    {
        var panel = new StackPanel();
        AddShortcutSection(panel, "Selection and navigation",
            ("Select all loaded conversations", "Ctrl+A"), ("Clear selection", "Esc"),
            ("Previous / next conversation", "↑ / ↓ or Ctrl+[ / Ctrl+]"), ("Extend selection", "Shift+↑ / Shift+↓"));
        AddShortcutSection(panel, "Organize mail",
            ("Archive", "Ctrl+E"), ("Move to Trash", "Delete or Ctrl+Delete"),
            ("Mark as read", "Ctrl+Q or Ctrl+T"), ("Mark as unread", "Ctrl+U or Ctrl+Shift+T"),
            ("Move conversation", "Ctrl+Shift+M"), ("Manage labels", "Ctrl+L"),
            ("Star or unstar", "Ctrl+5"), ("New label", "Ctrl+Shift+N"));
        AddShortcutSection(panel, "Compose",
            ("New message", "Ctrl+N"), ("Reply / Reply all", "Ctrl+R / Ctrl+Shift+R"), ("Forward", "Ctrl+J"),
            ("Save draft in Compose", "Ctrl+S"), ("Send in Compose", "Ctrl+Enter or Alt+S"));
        AddShortcutSection(panel, "Search and help",
            ("Search mail", "Ctrl+F / Ctrl+Alt+F / Ctrl+Shift+F"), ("Refresh mailbox", "F5 / Ctrl+Alt+K / Ctrl+Alt+R"),
            ("Settings", "Ctrl+,"), ("Keyboard shortcuts", "F1 or Ctrl+/"), ("Close the window", "Ctrl+W"));
        ShowDialog("Keyboard Shortcuts", "Done", panel, maxHeight: 510, showCancel: false, width: 540);
    }

    private static void AddShortcutSection(Panel panel, string title, params (string Action, string Key)[] commands)
    {
        panel.Children.Add(new TextBlock { Text = title, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 12, 0, 4) });
        foreach (var (action, key) in commands)
        {
            var row = new DockPanel { Margin = new Thickness(0, 3, 8, 3) };
            var binding = new TextBlock { Text = key, Margin = new Thickness(12, 0, 0, 0) };
            binding.SetResourceReference(TextBlock.ForegroundProperty, "MutedBrush");
            DockPanel.SetDock(binding, Dock.Right);
            row.Children.Add(binding);
            row.Children.Add(new TextBlock { Text = action });
            panel.Children.Add(row);
        }
    }
}
