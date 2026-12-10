# Open Inbox for iPhone

Open **OpenInbox-iOS.xcodeproj** in Xcode and run the **OpenInboxMobile** scheme. The app supports iOS 17 and later. On the first launch, use **Connect Gmail** to open your inbox.

## Connect personal Gmail accounts

1. Choose a bundle identifier for your build. The project defaults to `org.openinbox.ios`. Start from [Google’s Personal mode onboarding](https://console.cloud.google.com/auth/overview/personal) while signed in to the Gmail address you want to connect. Choose or create a Personal mode project and register an **iOS** OAuth client with the same bundle identifier. Personal mode authorizes the Google account that created the project. [Google’s Personal mode setup](https://support.google.com/cloud/answer/15544987)
2. Enable **Gmail API** in that Google Cloud project. Add `https://www.googleapis.com/auth/gmail.modify` under **Data Access** so the app can read mail, update labels, and save and send messages. [Google’s iOS API setup](https://developers.google.com/identity/sign-in/ios/api-access) · [Gmail permissions](https://developers.google.com/workspace/gmail/api/auth/scopes)
3. Create `.secrets/OpenInbox-iOS.xcconfig` at the repository root. Copy the client ID and **iOS URL scheme** from the OAuth client settings. The scheme is the reversed client ID. Use these lines with your values:

   ```xcconfig
   PRODUCT_BUNDLE_IDENTIFIER = org.openinbox.ios
   GOOGLE_OAUTH_CLIENT_ID = YOUR_CLIENT_ID.apps.googleusercontent.com
   GOOGLE_OAUTH_URL_SCHEME = com.googleusercontent.apps.YOUR_CLIENT_ID
   GOOGLE_OAUTH_ACCOUNT_HINT = your-address@example.com
   ```

4. For a second Gmail address, repeat the Google Cloud steps while signed in as that address. Register the same bundle identifier and add the second iOS client's values to the same local configuration file:

   ```xcconfig
   GOOGLE_OAUTH_SECONDARY_CLIENT_ID = SECOND_CLIENT_ID.apps.googleusercontent.com
   GOOGLE_OAUTH_SECONDARY_URL_SCHEME = com.googleusercontent.apps.SECOND_CLIENT_ID
   GOOGLE_OAUTH_SECONDARY_ACCOUNT_HINT = second-address@example.com
   ```

5. In Xcode, select the **OpenInboxMobile** target and choose your team in **Signing & Capabilities**. Choose your iPhone as the run destination and press **Run**. Follow Xcode’s pairing and Developer Mode prompts on the phone if needed. Xcode can install the app directly. [Apple’s device installation guide](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
6. In the app, tap **Connect Gmail** and select an address. Approve access in Google using that address. To connect the second address, open the account button and select it. **Mailboxes** lets you switch between the Unified Inbox and each account.

Gmail refreshes when you open the app. You can also pull down in the inbox to refresh. Keep Gmail’s iPhone notifications enabled to receive new-mail alerts on the Lock Screen. Open Inbox stores the sign-in in the iPhone Keychain and loads remote images only when you choose **Load Images** for a message.

The inbox preview shows the newest sent or received message in a conversation. Opening a conversation takes you to that message, with earlier messages above it. In Drafts, the preview and reader open at the most recent draft in that conversation.

**Compose** opens above the mailbox. Replies, forwards, and draft edits open inside the conversation above the message you selected. You can scroll to read the original while keeping your draft open.

When composing, tap the plus button next to **To**, **Cc**, or **Bcc** to choose an email address in the iPhone Contacts picker. Open Inbox receives the address you select.
