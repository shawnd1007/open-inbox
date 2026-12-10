# Open Inbox

Open Inbox is an open-source Gmail client for macOS. It brings multiple Gmail accounts into one native window while keeping each account’s labels and folders within reach.

**[Download Open Inbox v0.1.1 for Mac](https://github.com/shawnd1007/open-inbox/releases/tag/v0.1.1)**

Download and unzip the app archive, then drag **Open Inbox.app** to **Applications** and open it. This release is unnotarized. If macOS blocks it and you trust the download, use Apple’s approval for this app alone and keep your system-wide security settings in place. [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445)

## Open Inbox for iPhone

The native iPhone build supports a unified inbox for personal Gmail accounts. Connect Gmail to see your mail. Build it in Xcode for the Simulator or install it directly on your iPhone. [iPhone build and Google sign-in setup](docs/iPhone-setup.md)

## Try the sample mailbox on Mac

**Sample Mailbox uses fictional mail and requires no Google account or credentials.** Select **Sample Mailbox** in the sidebar. Open **Compose** to try typing a draft and see fictional recipient suggestions. Connect Gmail to save or send real drafts.

![Sample Mailbox in dark mode with colored category icons, Gmail labels, and sender initials](docs/screenshots/unified-inbox.png)

[See the light-mode screenshot](docs/screenshots/inbox-light.png)

## Build from source

The app targets macOS 13 or later. Building requires full Xcode with Swift 5.10 or later, on a macOS version supported by that Xcode release. [Apple’s Xcode system requirements](https://developer.apple.com/xcode/system-requirements)

```sh
git clone --branch v0.1.1 https://github.com/shawnd1007/open-inbox.git
cd open-inbox
./scripts/run-demo.sh
```

The script builds and opens `.build/Open Inbox.app`. Use `./scripts/run-demo.sh --build-only` to build without opening the app.

Open the built app directly for everyday use. After an ad hoc rebuild, macOS may ask you to allow the rebuilt app to access your saved Gmail sign-ins in Keychain. [Apple’s code-signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

## Connect your Gmail accounts

Use a Google Cloud project and Desktop OAuth client you control. One client can connect multiple accounts you list as test users. Open Inbox talks directly to Google and keeps Gmail credentials in macOS Keychain. [Set up Gmail](docs/Gmail-setup.md)

## Features

- **Inbox and search.** Browse individual accounts, a unified inbox with account-specific label groups, and color-coded Gmail categories. Search from the toolbar with Gmail operators such as `from:` and `has:attachment`.
- **Gmail labels and actions.** Create, nest, rename, color, show, hide, and delete labels. Apply several labels to a conversation or use **Move** to file it. Swipe left on a conversation to reveal Archive, or right to reveal its read/unread action. The toolbar also lets you star, trash, or restore a conversation. The list updates in place after a mailbox action.
- **Reading and composing.** Open formatted HTML and plain-text messages with clickable links, expand quoted text on demand, and download attachments. Write, reply, reply all, and forward in a standalone compose window, and save simple plain-text drafts. Recipient suggestions come from the selected account’s mail history and stay in memory.
- **Account preferences.** Use **Settings → Accounts** to choose the colors shown in the sidebar, unified inbox, reader, and compose window. Set your usual sender under **Settings → Composing → Default From**. You can override it for a new message, and replies use the conversation’s account.
- **Refresh and alerts.** While the app runs, it checks Gmail about every 45 seconds and refreshes the mailbox when new inbox mail arrives. Native alerts are optional and show a count. In **Settings → Notifications**, allow macOS notifications, turn on new inbox mail alerts, choose accounts, and use **Send Test Notification**. [Gmail’s desktop sync guidance](https://developers.google.com/workspace/gmail/api/guides/sync)

![Sample compose window with a colored From marker and a recipient suggestion](docs/screenshots/compose.png)

## Privacy and current limits

External message images stay blocked until you choose **Load Images** for that message. Message scripts stay disabled. Clicking a web link opens it in your browser.

Writing and editing drafts currently use plain text. Use Gmail to edit a draft with rich formatting or attachments.

Live checks covered reading from two Gmail accounts, account labels, an HTML newsletter, and clickable links. macOS accepted a local test alert. Live incoming-mail alerts, sending, mailbox writes, and attachment downloads still need end-to-end verification.

[Keyboard shortcuts](docs/Keyboard-shortcuts.md) · [Changelog](CHANGELOG.md) · [MIT License](LICENSE)
