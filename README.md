# Nabd for React Native

Push notifications and delivery receipts for React Native apps (iPhone and Android), from [Nabd](https://trynabd.com).
React Native 0.80+ with the New Architecture. The package carries the Nabd iOS and Android SDKs inside it: one npm
install, nothing else to add.

- Registers the phone and keeps it registered (new token, permission, language, app version, once a day).
- Links the phone to your user with a token your server signs, so nobody else can sign in as them.
- Tags for segments, kept and sent again until Nabd has them, also after a restart or a network outage.
- Notifications with a picture, up to 3 buttons, badge count and «delivered» receipt (iPhone: through a ready
  Notification Service Extension; Android: drawn by Nabd).
- Taps and button presses, with the message link and your data. A tap that launched the app is kept until your
  handler is ready.
- iPhone Live Activities: push-to-start and update tokens reported for you.

The full API, every field and every error code: <https://trynabd.com/docs/api-reference>.

## 1. Install

```bash
npm install @trynabd/react-native
cd ios && pod install
```

**iPhone.** In the app target's *Signing & Capabilities*: add **Push Notifications** and an **App Group** (for example
`group.com.yourcompany.yourapp`). In the app's `Info.plist`, add `NabdAppGroup` with that group name.
In the Nabd dashboard: **App settings → iPhone**, your bundle id and APNs key (.p8 file, Key ID, Team ID), then **Test**.

**Android.** Add your app to a Firebase project and put `google-services.json` in `android/app` (with the Google
services Gradle plugin), or pass the four public client values to `Nabd.start` (step 2). In the Nabd dashboard:
**App settings → Android**, upload the Firebase **service account** file, then **Test**.

## 2. Start Nabd in native code

Nabd starts before React Native does, so a tap that launched the app is not lost.

**iOS**, `ios/<App>/AppDelegate.swift`:

```swift
import NabdReactNative
import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication,
                   didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    Nabd.start(appId: "YOUR-APP-ID")
    return true
  }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    Nabd.setDeviceToken(deviceToken)
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    Nabd.registrationFailed(error)
  }
}
```

and in `SceneDelegate.swift` (React Native 0.89 apps are scene-based), first thing in `scene(_:willConnectTo:options:)`:

```swift
import NabdReactNative
// …
Nabd.handleLaunch(connectionOptions.notificationResponse)
```

If your app already sets a `UNUserNotificationCenter` delegate, set it before `Nabd.start`: Nabd passes on everything
that is not a Nabd push.

**Android**, `android/app/src/main/java/…/MainApplication.kt`, in `onCreate` before `loadReactNative(this)`:

```kotlin
import com.arayya.nabd.android.Nabd
import com.arayya.nabd.android.NabdFirebaseOptions // only when you pass the Firebase values
// …
override fun onCreate() {
  super.onCreate()
  Nabd.start(this, appId = "YOUR-APP-ID")
  // without google-services.json:
  // Nabd.start(this, "YOUR-APP-ID", firebase = NabdFirebaseOptions(projectId, appId, apiKey, senderId))
  loadReactNative(this)
}
```

Small icon: add `<meta-data android:name="com.arayya.nabd.notification_icon" android:resource="@drawable/ic_stat_x" />`
to your manifest, or a drawable named `ic_stat_nabd`; otherwise the app icon is used.

Testing against a Nabd on your own machine: debug builds accept an http endpoint
(`Nabd.start(appId:endpoint:)` / `Nabd.start(this, appId, endpoint = …)`). On iPhone also add
`NSAppTransportSecurity` → `NSAllowsLocalNetworking` = YES to that debug build's `Info.plist`. Release builds need https.

## 3. In your app

```ts
import { Nabd, NabdError } from '@trynabd/react-native'

// taps: the one that launched the app arrives here too
const sub = Nabd.onOpened((opened) => {
  // opened.url, opened.data, opened.actionId: check the link like any outside link before you navigate
})
Nabd.onReceived((received) => { /* a Nabd push arrived while the app is on screen */ })
Nabd.onLoginNeeded(async () => { /* get a fresh identity token from your server and call login again */ })

// ask when it makes sense to the person (not at first launch)
const answer = await Nabd.promptForPermission() // 'granted' | 'provisional' | 'denied' | 'not_asked'
```

Your server signs who is signed in with the app's identity secret (dashboard → App settings):

```
token = "<exp>.<base64url( HMAC_SHA256(identity_secret, "<app_id>|<external_id>|<exp>") )>"
```

Then, after sign-in and on each app start while signed in:

```ts
try {
  await Nabd.login(user.id, tokenFromYourServer)
} catch (e) {
  if (e instanceof NabdError) console.log(e.code, e.status) // identity_*, not_registered, not_sent, …
}
await Nabd.setTags({ plan: 'pro', city: null }) // null removes a tag; numbers and true/false become text
await Nabd.setLanguage('ar')                     // 'ar' or 'en'; default: the phone's language
await Nabd.logout()                              // on sign-out
```

`login` refuses with a `NabdError`: `identity_*` when the token is refused, `not_registered` when the phone has no push
token yet (call again later), `not_sent` when Nabd could not be reached (it is retried while the token is valid),
`not_started` when `Nabd.start` was not called in native code.

## 4. iPhone: Notification Service Extension (pictures, buttons, badge, «delivered»)

1. Xcode → File → New → Target → **Notification Service Extension** (for example `NotificationService`).
2. Give it the same **App Group**, and add `NabdAppGroup` to the extension's `Info.plist` too.
3. In `ios/Podfile`, after the app target:

```ruby
target 'NotificationService' do
  pod 'NabdNotificationService', :path => '../node_modules/@trynabd/react-native/NabdNotificationService'
end
```

4. Replace the extension's code with:

```swift
import NabdNotificationService

class NotificationService: NabdNotificationService {}
```

5. `pod install`.

## 5. More

| | |
|---|---|
| `Nabd.deviceId()` | this phone's Nabd id, for support and «Add as test device» |
| `Nabd.reachable(externalId)` | true when Nabd can reach this phone now, linked to that user |
| `Nabd.tagsSynced()` | true when every tag change was accepted |
| `Nabd.linkedExternalId()` | the user this phone is linked to, or null |
| `Nabd.setPushEnabled(false)` | the person's own switch in your app's settings |
| `Nabd.clearBadge()` | resets Nabd's badge count |
| `Nabd.permission()` | the current answer, without asking |
| `Nabd.stopLiveActivities()` / `clearLiveActivities()` / `resumeLiveActivities()` | iPhone Live Activities (false / nothing on Android) |

Live Activities: register your `ActivityAttributes` type in Swift with `NabdLiveActivities.setup(…)` (see the
[nabd-ios README](https://github.com/arayyamedia/nabd-ios)); the tokens are reported for you.

An app with its own `FirebaseMessagingService`: see the
[nabd-android README](https://github.com/arayyamedia/nabd-android) («Your own Firebase messaging service»).

## 6. What it stores

| Where | What |
|---|---|
| iOS Keychain (this device only) / Android no-backup file | the device secret |
| iOS Application Support file marked «not backed up» | Nabd device id, last sent fields, tags and logout waiting to be sent |
| iOS App Group and the app's own UserDefaults | app id and endpoint |
| iOS App Group | badge count, recent button sets (for the extension) |
| Android no-backup JSON file | Nabd device id, last sent fields, tags and logout waiting to be sent; the FCM token; app id, endpoint and the Firebase values you passed; whether the permission was asked; the badge count; one-time open codes of recent notifications |

A backup restored on another phone never carries this phone's identity.

## 7. Tests

```bash
npm test                        # the JS layer against a fake native module
cd example && npm install       # an app that uses this package:
cd android && ./gradlew assembleDebug
cd ../ios && pod install && xcodebuild -workspace NabdExample.xcworkspace -scheme NabdExample -sdk iphonesimulator build
```

The native code is the nabd-ios and nabd-android SDKs, with their own tests (and end-to-end tests against a real
Nabd server).

## License

MIT. Security reports: see [SECURITY.md](SECURITY.md).
