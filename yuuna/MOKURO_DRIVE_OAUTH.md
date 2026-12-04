# OAuth setup for Mokuro Google Drive import and reading-position sync

Both features are optional. A build without the OAuth settings below can still import local books and save reading positions on-device. OAuth client IDs are public identifiers; do not include a client secret, access token, or refresh token in the build configuration.

| Action | Drive scope requested |
| --- | --- |
| Connect reading-position sync in Mokuro settings or select **Download and sync** | `https://www.googleapis.com/auth/drive.appdata` (read/write access to the app's private `appDataFolder` only) |
| Open the Google Drive HTML picker | `https://www.googleapis.com/auth/drive.readonly` (read access to Drive files) |

The picker needs `drive.readonly` to browse private folders and download the selected Mokuro HTML and its linked assets for offline reading. `drive.file` alone would not let the app browse arbitrary private files or fetch linked assets that were not individually shared with the app. Import does not modify Drive files or upload manga, and opening or canceling the picker does not enable or disable bookmark sync.

Both features reuse the same signed-in Google account. Each feature checks its own grant; restoring sign-in or syncing bookmarks in the background does not request new Drive consent. If you cancel Google sign-in or consent, any existing connection and sync settings remain intact. Disconnecting from reading-position sync signs out the shared Drive account locally and stops sync; the picker will need to connect again. Disconnecting does not delete local or cloud bookmarks, remove downloaded books, or revoke consent. To revoke Google's grant, use the [Google Account third-party connections page](https://myaccount.google.com/connections).

## Google Cloud project

1. In the [Google Cloud console](https://console.cloud.google.com/), choose or create a project for the builds that should sync together, and enable the **Google Drive API**.
2. Configure branding and audience in **Google Auth Platform**, then add both scopes above under **Data Access**. In an **External** project with publishing status **Testing**, add each Google account you plan to use under **Audience > Test users**. Testing grants for scopes beyond basic identity can expire after seven days.
3. Google classifies [`drive.readonly` as restricted](https://developers.google.com/workspace/drive/api/guides/api-specific-auth#drive-api-scopes). Before public production use, submit the app for Google's [restricted-scope verification](https://support.google.com/cloud/answer/13464321#ss-rs-requirements) and demonstrate why narrower scopes cannot support the picker and linked-asset downloads. Google also requires a security assessment if restricted-scope data is transferred to or stored on servers; this importer downloads directly from Drive to the device.
4. Create the Android and iOS OAuth clients below in the **same Google Cloud project**. Use that project's OAuth clients in every build that should share the same Drive app data. Do not assume that the upstream Android `google-services.json` is provisioned for your signing keys or your Drive project; this feature uses explicit client IDs.

## Android

1. Create an **Android** OAuth client for the installed app's application ID (`app.arianneorpilla.yuuna` in this checkout) and its signing certificate's **SHA-1**. Register each package/SHA-1 combination you actually install: your debug keystore, any separately signed sideloaded release, and the **app signing** certificate from Play Console for builds installed from Google Play. The Play upload certificate is not the installed certificate. Without `android/key.properties`, this project's local release uses the debug key.
2. Get local certificate fingerprints with `(cd android && ./gradlew :app:signingReport)`, or check the final APK with `apksigner verify --print-certs <path-to-apk>` from the Android SDK Build Tools.
3. In the same project, create a **Web application** OAuth client. Pass its **client ID** (not the Android client's ID) to Google Sign-In as the server client ID. No backend or web-client secret is used. From `yuuna/`, for example:

   ```sh
   flutter run --dart-define=MOKURO_DRIVE_ANDROID_SERVER_CLIENT_ID="$ANDROID_WEB_CLIENT_ID"
   flutter build appbundle --dart-define=MOKURO_DRIVE_ANDROID_SERVER_CLIENT_ID="$ANDROID_WEB_CLIENT_ID"
   ```

## iOS

1. Create an **iOS** OAuth client with the Runner target's exact bundle identifier (`app.arianneorpilla.yuuna` in this checkout). Use an OAuth client for the bundle identifier you sign and install; do not use the Android web client here.
2. Copy the iOS client ID and its reversed client ID (the Google callback URL scheme). The reversed form of `12345-abc.apps.googleusercontent.com` is `com.googleusercontent.apps.12345-abc`. Put the callback scheme in `ios/Flutter/MokuroDrive.local.xcconfig` (gitignored). For CI, create this file before building:

   ```sh
   printf 'MOKURO_DRIVE_IOS_CALLBACK_SCHEME = %s\n' "$IOS_REVERSED_CLIENT_ID" \
     > ios/Flutter/MokuroDrive.local.xcconfig
   ```

3. Build and install from Xcode or Flutter. The app derives the Google client ID from the callback registered in `Runner.app/Info.plist`; no Dart define, Firebase plist, or iOS server client ID is required. If sign-in is unavailable, inspect the installed build’s callback with `plutil -extract CFBundleURLTypes xml1 -o - <path-to-Runner.app>/Info.plist` and rebuild after correcting the xcconfig file.

## Checking a build

- Run `flutter pub get` from `yuuna/` before building. For a focused Dart check, run `dart analyze lib/src/utils/misc/mokuro_drive_account.dart`.
- On signed builds, connect through the Mokuro sync settings without opening the picker. Confirm the account and app-data consent, save a reading position, and verify it appears on another configured install using the same Google account and Cloud project.
- Open the Drive picker with sync disabled. Grant read-only access, select a private Mokuro `.html` with linked assets, and choose **Download only**. Confirm it reads offline and sync stays disabled. Then choose **Download and sync** on another import and verify its bookmark appears on another configured device. Cancel read-only consent with sync already enabled and verify bookmarks continue to sync.
- Restart the app and confirm an existing grant can be used without new Drive consent. Android's Credential Manager may show its account sheet on the first restore if auto-select is unavailable; subsequent token requests do not launch sign-in or consent. If a signed build cannot connect, check the project's test users, scopes, API and OAuth IDs, and the installed signing SHA-1 or iOS bundle ID and callback scheme.
- Disconnect, restart, and confirm downloaded books still read locally and sync stays off. Try an unconfigured build without the iOS callback file or Android Dart define and verify no Google sign-in is started.
