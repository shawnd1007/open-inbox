# Connect Gmail to Open Inbox

Open Inbox uses a Desktop OAuth client that you create in your own Google Cloud project. You can use the same project and client for every Gmail account you want to connect. The [sample mailbox](../README.md#try-the-sample-mailbox) works without this setup.

## 1. Enable the Gmail API

Open Google Cloud Console and create or select a project you control. With that project selected, open **APIs & Services → Library**, find **Gmail API**, and click **Enable**. Keep this project selected for the remaining steps. [Google’s Gmail API setup](https://developers.google.com/workspace/gmail/api/quickstart/python#enable_the_api)

## 2. Configure the consent screen for multiple accounts

1. Open **Google Auth Platform → Branding**. If prompted, click **Get started**. Set an app name such as `Open Inbox Personal`, a support email, and a contact email.
2. Set **Audience** to **External**. Leave publishing status at **Testing**. Under **Test users → Add users**, enter every Gmail or Google Workspace account you intend to connect, including your own account if you will use it in Open Inbox.
3. Open **Google Auth Platform → Data Access → Add or Remove Scopes**. Add and save `https://www.googleapis.com/auth/gmail.modify`. Google classifies it as restricted. Open Inbox uses this permission to read mail and perform actions such as labeling, saving drafts, and sending mail. [Consent screen setup](https://developers.google.com/workspace/guides/configure-oauth-consent) · [Gmail API scopes](https://developers.google.com/workspace/gmail/api/auth/scopes)

Google also offers a **Personal** audience for a project used only with the account that created it. Personal mode is exempt from the seven-day Testing token expiry and cannot be converted to External. Use **External** for the single-client, multiple-account setup in this guide. [Google’s audience options](https://support.google.com/cloud/answer/15549945)

## 3. Create a Desktop app OAuth client

Open **Google Auth Platform → Clients → Create client**. Choose **Desktop app**, give the client a name, and click **Create**. Download the client JSON from the creation dialog and store it outside the repository. Open Inbox uses a local loopback callback as part of the desktop flow. [Create Desktop OAuth credentials](https://developers.google.com/workspace/guides/create-credentials#desktop-app) · [Google’s native-app OAuth flow](https://developers.google.com/identity/protocols/oauth2/native-app)

## 4. Add each account in Open Inbox

1. Choose **Add Gmail → Import Desktop Client JSON…** and open the downloaded file. To enter credentials manually, choose **Add Gmail → Enter Client Details…**, enter the Desktop client ID and secret, then click **Continue in Browser**.
2. In the browser, choose a Google account listed under **Test users**. Confirm that the consent screen displays the app name you set under **Branding**, review the requested Gmail access, and authorize it. Return to Open Inbox when Google finishes.
3. Repeat **Add Gmail** with the same Desktop client for each additional account. Select an account in the sidebar for its mail, or **Unified Inbox** to see mail from your connected accounts together.

![Open Inbox’s Gmail setup sheet with empty Desktop OAuth client fields](screenshots/gmail-setup.png)

Google may show an unverified-app warning for External projects in Testing. [Google’s Testing status rules](https://support.google.com/cloud/answer/15549945)

## Keep accounts connected

| If you see | What to check |
| --- | --- |
| Google blocks access during sign-in | Confirm that the browser is using a listed test account and that the Gmail API and `gmail.modify` scope are set in the same project as the Desktop client. |
| Open Inbox asks you to reconnect | For External apps in Testing, Google expires Gmail refresh tokens seven days after consent. Control-click the account in Open Inbox and choose **Reconnect…**, then choose that same account in the browser. [Google’s refresh token expiry rules](https://developers.google.com/identity/protocols/oauth2#expiration) |
| A work or school account is blocked | Your Google Workspace administrator may restrict apps that request Gmail access. Ask the administrator about the relevant OAuth app policy. [Google Workspace app access controls](https://support.google.com/a/answer/7281227) |
| macOS asks to unlock Keychain after a rebuild | Confirm the prompt names Open Inbox and use your Mac login password if you choose to allow the rebuilt app to access its existing Gmail sign-ins. [Apple’s code-signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/) |

## Preferences and mail privacy

- **Default From** is under **Open Inbox → Settings → Composing**. Choose an account or **Automatic**, which uses the current account when possible. New messages can override the default. Replies stay with the conversation’s account.
- **Notifications** are under **Open Inbox → Settings → Notifications**. Allow notifications in macOS, enable **Notify me about new inbox mail**, then choose accounts. **Send Test Notification** checks local alert delivery. Keep the app running for Gmail checks. [Apple’s notification settings](https://support.apple.com/en-lk/guide/mac-help/mchl205da693/mac)
- Gmail requests go directly from your Mac to Google. Open Inbox stores authorization details in macOS Keychain. Remote message images load when you choose **Load Images**, which can contact the sender’s image host. Downloaded attachments are saved to the destination you select.

To disconnect, control-click an account in the sidebar and choose **Remove Account…**. That removes the saved sign-in on your Mac. To revoke access at Google as well, remove the OAuth project from your Google Account’s connections. [Manage Google Account connections](https://support.google.com/accounts/answer/13533235)

A public distribution that embeds a shared production OAuth client has separate Google verification requirements for restricted Gmail access. The source release uses a user-owned client. [Google’s restricted-scope requirements](https://developers.google.com/workspace/gmail/api/auth/scopes#restricted_scopes)
