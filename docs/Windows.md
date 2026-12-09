# Open Inbox for Windows

Open `OpenInbox-Windows-x64.exe` on Windows 10 or 11. The portable build includes the .NET desktop runtime. **Sample Mailbox** opens with fictional mail when there are no connected accounts. Sample drafts, sent messages, and labels reset when the app closes. [Download the Windows preview](https://github.com/shawnd1007/open-inbox/releases/tag/windows-v0.1.1)

## Use the mailbox

- Open **Settings → Account colors** to set an accent for each Gmail account. Open Inbox follows the Windows light or dark app preference.
- Use **Ctrl+A** to select all loaded conversations or **Ctrl-click** and **Shift-click** to build a selection. The toolbar applies supported actions to the selection. Move and Labels require that the selection be in one account.
- Drag a conversation row left to show **Archive** or right to show its read/unread action. Press **F1** or select the **?** button for keyboard help.

[Windows keyboard shortcuts](Windows-keyboard-shortcuts.md) · [Windows changelog](Windows-changelog.md)

## Connect Gmail

1. Use the [Gmail setup guide](Gmail-setup.md#1-enable-the-gmail-api) to enable the Gmail API, add your Google accounts as test users if applicable, and download a Desktop OAuth client JSON. You can reuse the Desktop client from the Mac app.
2. In the Windows app, choose **Gmail accounts → Import Desktop Client JSON**. The sign-in opens in your browser. Use **Enter Client Details** if you need to enter the client ID and secret manually.
3. Repeat for each account. **Unified Inbox** combines their mail. The Gmail accounts menu also lets you reconnect or remove individual accounts.

Open Inbox sends Gmail requests directly to Google. It protects the stored sign-in with Windows DPAPI for your Windows user. The reader displays supported HTML formatting with clickable links and keeps remote content blocked. You can read and download attachments and write, reply, forward, or save plain-text drafts. Open rich-text drafts in Gmail to edit them. **Settings** includes the default sender and optional Windows notifications for new Gmail messages while Open Inbox is running.

## Build from source

Run these commands from PowerShell in the repository root with the .NET 8 SDK installed.

```powershell
.\scripts\package-windows.ps1
.\dist\windows-win-x64\OpenInbox.exe
```

Use `-Runtime win-arm64` to target ARM64. Run `dotnet run --project windows/OpenInbox.Windows` during development.
