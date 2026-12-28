# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [4.5.0] - 2026-12-29

### Changed

- Android SDK bumped to `io.linkrunner:android-sdk:5.5.0` and iOS SDK to `LinkrunnerKit` 5.5.0. `device_data` now carries build facts (debuggable flag, installer, emulator, App Store environment) so Linkrunner can tell a local or test build from a store install. Every value comes from the OS and none identifies the device or user.
- No API changes.

## [4.4.0] - 2026-12-23

### Changed

- Android SDK bumped to `io.linkrunner:android-sdk:5.4.0` and iOS SDK to `LinkrunnerKit` 5.4.0:
  - `init` is sent once per app open. An `init` called while the app is in the background (a push, a background job) waits in memory and is sent when the app is opened. The first `init` after an install is always sent right away. App opens, active users and retention will be lower for apps that receive many pushes, because pushes were counted as app opens before.
  - Every request also sends the project token and install id as headers, `X-LR-Project-Token` and `X-LR-Install-Id`. Request bodies and signatures are unchanged.
  - Android: requests share one connection while it is open, instead of making a new one each time.
  - Android: plain events are also sent by the background job, so they no longer wait for the next app open.
  - Events that are already waiting are sent together, up to 50 in one request, for example after being offline or when an app tracks several at once. An event that is waiting alone is sent right away as before.
  - Events and payments carry the time the app tracked them and the time they are sent, so one that is sent late can be dated correctly once the server reads them.
  - A failed request is tried again after a random wait of up to 30 seconds, doubling up to 5 minutes, instead of every device coming back after 1 second. `Retry-After` from the server is followed.
  - Every event gets an `event_id` when you don't pass one, so an event that is sent twice is counted once.
  - `setUserData` and `setAdditionalData` skip data the server already has. They are sent again when something changed, after `signup` or a deep link, and once 24 hours have passed. In the first 24 hours after install every call is sent.
  - `setPushToken` skips a push token the server already has, or that is already waiting to be sent. It is sent again when the push token, project token or install id changes, and once 7 days have passed since it was last sent.
  - `getAttributionData` returns the answer saved on the device when the app is in the background, and once an answer was received 24 hours or more after install. With nothing saved it asks the server, as before.

### Fixed

- `trackEvent`, `signup`, `setUserData`, `setCustomerUserId`, `setAdditionalData`, `setPushToken`, `capturePayment` and `removePayment` called before `init` are kept in memory and sent after it. Before, they were logged as an error and dropped.
- iOS: `signup`, `setUserData`, `trackEvent`, `capturePayment` and `removePayment` now finish once the request is saved, as on Android, so awaiting them keeps their order. Before, they returned at once. A missing user id, amount or payment id is now reported as an error instead of only being logged. `init` still returns at once on iOS.
- Requests saved for one project are never sent to another. After `init` with a different token they wait on the device until that project is used again, for up to 7 days.

Run `pod install` and a native rebuild after upgrading.

## [4.3.3] - 2026-12-14

### Fixed

- Android SDK bumped to `io.linkrunner:android-sdk:5.3.1`. The Play install referrer is no longer read on the main thread. The SDK called `getInstallReferrer()`, a blocking binder call to the Play Store, inside a callback that Android delivers on the main thread. On devices where the Play Store answered slowly this blocked the UI thread during `init` and caused ANRs ("Input dispatching timed out", "Slow Binder call" in `BaseProxy`). The call now runs on a background thread. No app changes needed.
- iOS is unchanged (`LinkrunnerKit` 5.3.2).

## [4.3.2] - 2026-12-10

### Fixed

- iOS: the bundled `LinkrunnerKit` is now 5.3.2, which fixes the App Store Connect rejection ITMS-91064 ("NSPrivacyTracking must be true if NSPrivacyTrackingDomains isn't empty") seen on builds with 5.3.1. The SDK's privacy manifest now sets `NSPrivacyTracking` to `false` with no tracking domains. Collected data types are unchanged, and the IDFA is still read only after ATT is authorised. Run `pod install` after upgrading. Android is unchanged (`io.linkrunner:android-sdk:5.3.0`).
- iOS: the iOS SDK (5.3.2) is now bundled with the package, so `pod install` no longer needs the `LinkrunnerKit` pod from CocoaPods trunk (read-only since 2 December 2026). No app changes needed. If your Podfile adds `pod 'LinkrunnerKit'` by hand, remove that line.

## [4.3.1] - 2026-11-24

### Added

- iOS: the bundled `LinkrunnerKit` is now 5.3.1, which ships a privacy manifest (`PrivacyInfo.xcprivacy`). Xcode's privacy report for your app now lists Linkrunner's collected data types and its `UserDefaults` use, so you no longer need to declare them by hand. Run `pod install` after upgrading. Android is unchanged (`io.linkrunner:android-sdk:5.3.0`).

## [4.3.0] - 2026-11-17

### Changed

- Android: SDK calls from JavaScript now run on a background thread instead of the main thread, and promises are settled from that thread. A burst of `trackEvent` calls no longer queues work on the UI thread.
- Bundles native Android SDK `io.linkrunner:android-sdk:5.3.0` and iOS SDK `LinkrunnerKit 5.3.0`. Requests are saved to an on-device queue and sent in order while the app runs, so they survive the app being killed or going offline. On Android this replaces one WorkManager job per call, which could start the app in the background and cause ANRs. Run a native rebuild after upgrading.

### Fixed

- Android: a tracked event or payment keeps the user id from when it was tracked, so events still waiting to be sent are no longer sent under a user who signed in later.
- Android: sending no longer slows to about 1 request every 2 seconds while the app's main thread is busy.
- Release builds no longer write the project token or user details (name, email, phone) to logcat or the console. The native SDKs log only when `debug` is on, and mask those values even then.

## [4.2.0] - 2026-11-14

### Added

- The SDK now reads the Meta (Facebook) SDK's anonymous ID when your app bundles the Meta SDK (for example through `react-native-fbsdk-next`), and sends it with `init`, `signup`, `trackEvent` and `capturePayment`. The backend forwards it to Meta as `anon_id`, so Meta can match the events Linkrunner sends to the device its own SDK already knows. No app code changes and no new dependency: apps without the Meta SDK send exactly what they sent before.
- The lookup is read only, works in any start-up order, and is skipped while `privacyMode` is on.
- Opt out at build time: `<meta-data android:name="io.linkrunner.sdk.MetaAnonymousIdCollectionEnabled" android:value="false" />` in `AndroidManifest.xml`, and a `LinkrunnerMetaAnonymousIdCollectionEnabled` Boolean set to `NO` in `Info.plist`.

### Changed

- Bundles native Android SDK `io.linkrunner:android-sdk:5.2.0` and iOS SDK `LinkrunnerKit 5.2.0`. Run a native rebuild after upgrading.

## [4.1.0] - 2026-11-13

### Added

- `privacyMode` as the last parameter of `init(token, secretKey?, keyId?, disableIdfa?, debug = false, privacyMode?)`. When `true`, the SDK stops collecting every device-level identifier and only the SDK-generated install instance ID identifies the install. Use it for apps directed at children (COPPA, Apple Kids Category, Google Play Families).
  - Android: no GAID, no App Set ID, no Android ID, no local IP, no carrier name and no Meta install referrer.
  - iOS: no IDFA, the ATT prompt is never shown, no IDFV, the device name is replaced by the generic model, no Google ODM and no SKAdNetwork conversion value updates.
  - Still sent: install instance ID, device metadata (brand, model, OS version, locale, connectivity), the Google Play install referrer (Android) and the Apple AdServices token (iOS). Data your app passes itself (`signup`, `setUserData`, `setPushToken`, `setAdditionalData`) is still sent.
  - The native SDK stores the value. `true` stays on across launches until you call `init` with `false`. Leaving it out keeps the stored value. Default off.
  - Trade-off: Google iOS match rate drops because IDFV is Google's fallback ID. Server-side IP matching still works.

### Changed

- Requires the native Android SDK 5.1.0 (`io.linkrunner:android-sdk:5.1.0`) and iOS SDK 5.1.0 (`LinkrunnerKit 5.1.0`).

## [4.0.0] - 2026-11-08

### Changed

- `trackEvent(eventName, eventData?, eventId?)` keeps its signature and now also sends payments. When `eventData` has `amount`, `paymentId` and `currency`, the event is sent as a payment named `eventName`. Put `userId` (required; `''` uses the user saved by `signup` or `setUserData`) and an optional `status` in `eventData` too. Every other key stays as event data.
- `status` defaults to `PAYMENT_COMPLETED`. Refund a payment by sending the same `paymentId` with `PaymentStatus.PAYMENT_CANCELLED`.
- The native SDK checks the payment and rejects the call before anything is sent when `paymentId` comes without `amount` or `currency`, `amount` is not a number of 0 or more, `paymentId` is blank, `currency` is not 3 letters, `userId` is missing or `status` is not valid. On iOS the error is logged instead.
- `amount` or `currency` without `paymentId` is a normal custom event, exactly as before.
- `PaymentStatus` is exported as a runtime object (`import { PaymentStatus } from 'rn-linkrunner'`). Plain strings such as `'PAYMENT_COMPLETED'` work too.
- Requires the native Android SDK 5.0.0 (`io.linkrunner:android-sdk:5.0.0`) and iOS SDK 5.0.0 (`LinkrunnerKit 5.0.0`).

### Deprecated

- `capturePayment` and `removePayment`. They still work as before on the old endpoint and are marked `@deprecated`, so editors show a warning. They will be removed in a future major version. Use `trackEvent` instead: the event name is the payment type, so pass the old `type` value (for example `FIRST_PAYMENT`) as the event name. Instead of `removePayment`, send the same `paymentId` with `PaymentStatus.PAYMENT_CANCELLED` through `trackEvent`.

### Migration

Before:

```ts
await linkrunner.capturePayment({
  userId: 'user_123',
  paymentId: 'order_456',
  amount: 499,
  type: 'FIRST_PAYMENT',
  status: 'PAYMENT_COMPLETED',
  eventData: { plan: 'pro' },
});
```

After:

```ts
await linkrunner.trackEvent('FIRST_PAYMENT', {
  userId: 'user_123',
  paymentId: 'order_456',
  amount: 499,
  currency: 'INR',
  status: PaymentStatus.PAYMENT_COMPLETED,
  plan: 'pro',
});
```

Rename `capturePayment` to `trackEvent`, pass the old `type` as the first argument with the exact same spelling, and move the fields into `eventData`. `currency` is new and required.

### Payment names and dashboard mappings

The event name you pass becomes the payment type in reports and in your dashboard event mappings, and it is stored exactly as you send it. If you used one of the old payment types, pass it in uppercase exactly as before (for example `FIRST_PAYMENT` or `DEFAULT`), so your existing mappings, reports and partner templates keep working with no change. A different spelling such as `first_payment` is a new payment type. If you pick a new name such as `purchase`, add a mapping for it in the dashboard before you release, or those payments are not sent to ad networks. `capturePayment` without a type was stored as `DEFAULT`.
## [3.4.2] - 2026-11-02

### Fixed

- Bumped the native iOS SDK to `LinkrunnerKit 4.3.2`. Fixes SKAdNetwork postbacks arriving with no conversion value on iOS 17.4 and above. LinkrunnerKit 4.1.0 to 4.3.1 called only `AdAttributionKit.Postback.updateConversionValue` on those versions, and Apple mirrors SKAdNetwork updates into AdAttributionKit but not the other way round, so installs from SKAdNetwork-signed networks such as Meta and Google got postbacks with no conversion value. 4.3.2 calls both `Postback.updateConversionValue` and `SKAdNetwork.updatePostbackConversionValue`. No API changes. Android is unchanged (`io.linkrunner:android-sdk:4.4.0`).

## [3.4.1] - 2026-10-25

### Fixed

- Bumped the native iOS SDK to `LinkrunnerKit 4.3.1`. Fixes an `EXC_BAD_ACCESS (KERN_INVALID_ADDRESS)` crash at app launch on iOS, in frames like `DeviceData`, `getAttributionToken`, `setUserData` and `makeRequestWithRetry`, that could happen when `init`, `setUserData`, `trackEvent` and other calls ran at the same time. LinkrunnerKit 4.1.0 to 4.3.0 shared the cached AdServices token between those calls without a lock, and every piece of shared state is now locked. No API changes. Android is unchanged (`io.linkrunner:android-sdk:4.4.0`).

## [3.4.0] - 2026-10-23

### Added

- Bumped the native Android SDK to `4.4.0`. Android device data now includes `device_model` (`Build.MODEL`, for example `SM-M315F`), so Device Model is filled for Android users on the dashboard and in ad network postbacks. `device_name` is unchanged. No API changes. iOS is unchanged (`LinkrunnerKit 4.3.0`).

## [3.3.2] - 2026-10-21

### Fixed

- Bumped the native Android SDK to `4.3.2`. Fixes a launch crash (`NoSuchMethodException: androidx.work.impl.WorkDatabase_Impl.<init>`) in Android release builds shrunk by R8 on Android Gradle Plugin 9, for example Expo 58 release builds where shrinking is on by default. With only that crash patched, `init`, `signup`, `trackEvent`, `capturePayment` and the other queued calls were never sent. The native SDK's consumer ProGuard rules now keep the constructors WorkManager creates by reflection, so apps need no rule of their own. No API changes. iOS is unchanged (`LinkrunnerKit 4.3.0`).

## [3.3.1] - 2026-10-19

### Fixed

- On Android, `init`, `signup`, `setUserData` and `setCustomerUserId` no longer run Keystore encryption or blocking disk writes on the main thread, which could freeze the app and cause ANRs on slow devices. A normal app launch now does no Keystore write, and the WebView user agent is cached so it is not rebuilt on every cold start. No API changes.
- Requires native Android SDK `4.3.1`. iOS is unchanged (`LinkrunnerKit 4.3.0`).

## [3.3.0] - 2026-10-12

### Changed

- `setUserData` no longer needs a customer user id, so it can be called right after `init`. `UserData.id` is now optional: pass only the analytics ids you have (for example `mixpanel_distinct_id`, `amplitude_device_id`, `posthog_distinct_id`) and add `id` later, once your app knows the user. Linkrunner sets its attribution properties (`lr_campaign`, `lr_ad_network`) on the profiles of the analytics tools you identified, when that integration is configured for your project. `signup` still requires `id`.
- On Android, a `setUserData` call without `id` no longer clears the stored customer user id (the bridge used to send `""`), so custom events keep their `user_id`.
- Requires native SDKs Android `4.3.0` and iOS `LinkrunnerKit 4.3.0`.

### Added

- `UserData.moengage_user_id`, so MoEngage profiles receive Linkrunner attribution.

## [3.2.1] - 2026-10-10

### Fixed

- `getAttributionData()` now returns `gaid` and `idfa` on Android. In 3.2.0 the Android bridge built its response without them, so both were `undefined` even when Linkrunner had the GAID. Both keys are now always present on Android and iOS, and are `null` when the identifier is unavailable.

## [3.2.0] - 2026-10-08

### Added

- `getAttributionData()` now returns `gaid` and `idfa`, the advertising identifiers Linkrunner recorded the install with. Use them to join Linkrunner attribution with your own data instead of reading the identifier again on the device. `gaid` is set on Android and `idfa` on iOS; each is absent when unavailable (limit ad tracking, App Tracking Transparency not authorized, or the other platform).

### Changed

- Requires the native Android SDK 4.2.0 (`io.linkrunner:android-sdk:4.2.0`) and iOS SDK 4.2.0 (`LinkrunnerKit 4.2.0`).

## [3.1.1] - 2026-10-04

### Fixed

- `enablePIIHashing(true)` now hashes `name`, `email` and `phone` on Android. Before, the native Android SDK stored the flag but never applied it, so `signup` and `setUserData` sent those fields in plain text while iOS sent SHA-256 hashes. Android now sends the same lowercase SHA-256 hex as iOS, so the same input gives the same hash on both platforms. Nothing changes when hashing is off.
- Calling `enablePIIHashing()` before `init()` no longer fails on Android. The native SDK used to throw `Context not set`, which the bridge only logged, and `init()` then reset the flag to off.

### Changed

- Bumped native Android SDK to `io.linkrunner:android-sdk:4.1.1`.

## [3.1.0] - 2026-07-29

### Added

- Support for Google Integrated Conversion Measurement (ICM). On iOS the native SDK fetches Google's On-Device Measurement value automatically during initialization and forwards it to Linkrunner; no JavaScript API change is required to adopt it.
- `setConsent(consent)` for Google Ads consent. Takes `isEEA`, `hasConsentForDataUsage` and `hasConsentForAdsPersonalization`, each `'granted' | 'denied' | 'unknown'`. Call it before `init` and again whenever your CMP state changes. Omitted signals default to `'unknown'` and are dropped from the payload rather than sent as a denial, so a signal you never set is never reported as granted. Supported on iOS and Android.
- `enableTCFConsentCollection(enabled)` to derive consent from an IAB TCF v2.2/v2.3 Consent Management Platform instead. Anything set explicitly with `setConsent` still wins, per signal. iOS only.
- Exported `LinkrunnerConsent` and `ConsentStatus` types.

Android has no On-Device Measurement SDK, so it gains no benefit from `enableTCFConsentCollection`, but `setConsent` still matters there: Android's ICM benefit comes through Google's App Conversion API on the backend, which needs the same consent, EEA and country signals to be truthful. The Android native SDK reports them once `setConsent` is called.

### Changed

- Bumped native iOS SDK to `LinkrunnerKit 4.1.0` and native Android SDK to `io.linkrunner:android-sdk:4.1.0`.
- To use ICM, add `pod 'GoogleAdsOnDeviceConversion'` to your app's Podfile. rn-linkrunner does not bundle it, so apps that skip ICM carry none of its weight. CocoaPods adds the required linker flags automatically, so no build settings are needed.

### Fixed

- `capturePayment` failed to compile against LinkrunnerKit 4.x, which has required a non-optional `paymentId` since 4.0.0. The call now returns early with a clear message when `paymentId` is missing, matching the native SDK's behaviour.

## [3.0.2] - 2026-07-23

### Fixed

- Bumped the native Android SDK to `io.linkrunner:android-sdk:4.0.2` to prevent signup from sending an empty install instance ID when it runs concurrently with initialization.

## [3.0.1] - 2026-07-09

### Added

- Exposed ad-network attribution fields in attribution data: `adNetworkCampaignId`, `adSetId`, `adSetName`, `adCreativeId`, `adCreativeName`.

### Changed

- Bumped native Android SDK to `io.linkrunner:android-sdk:4.0.1`
- Bumped native iOS SDK to `LinkrunnerKit 4.0.1`

## [3.0.0] - 2026-06-30

### Changed

- **Breaking:** `paymentId` is now required in `capturePayment`; the call throws before dispatch when it is missing
- Bumped native Android SDK to `io.linkrunner:android-sdk:4.0.0`
- Bumped native iOS SDK to `LinkrunnerKit 4.0.0`

## [2.10.1] - 2026-05-07

### Changed

- Bumped native Android SDK to `io.linkrunner:android-sdk:3.8.1` — token, signature key id, and signature secret key are now encrypted at rest in SharedPreferences using AES-256-GCM with a hardware-backed AndroidKeyStore key (StrongBox when available); legacy plaintext keys from prior versions are wiped atomically on the first `init()` after upgrade

## [2.10.0] - 2026-04-03

### Added

- **Deeplink Handling**: Added `handleDeeplink` method to process deeplinks

## [2.9.1] - 2026-04-02

### Changed

- Upgraded native iOS SDK (LinkrunnerKit) to 3.9.0

## [2.9.0] - 2026-03-21

### Added

- **Netcore Integration**: Added `netcore_device_guid` field to user data for Netcore device tracking integration

### Changed

- Upgraded native Android SDK to 3.7.0
- Upgraded native iOS SDK to 3.9.0

## [2.8.0] - 2026-03-12

### Added

- **Uninstall Tracking (iOS)**: Implemented `setPushToken` on the iOS native bridge to forward push tokens to the Linkrunner backend via LinkrunnerKit, enabling uninstall tracking for iOS

### Fixed

- Fixed iOS `setPushToken` being a no-op stub that never called the native SDK
- Added missing `setPushToken` export in the Objective-C bridge (`LinkrunnerSDK.m`)

## [2.7.1] - 2026-03-05

### Fixed

- Fixed iOS attribution data response to use camelCase keys for consistency with JavaScript naming conventions

## [2.7.0] - 2026-03-05

### Added

- Added optional event data parameter to payment capture functionality, allowing additional event information to be included with transactions.

## [2.6.3] - 2026-01-29

### Added

- **Google Analytics Session ID**: Added support for `ga_session_id` field in user data collection

## [2.6.2] - 2026-01-02

- Added support for Meta view through attribution

## [2.6.1] - 2025-12-30

- Removed trailing commas to fix syntax errors when building with older versions of Swift

## [2.6.0] - 2025-12-16

- Upgraded the Native iOS version to support apple search ads attribution

## [2.5.2] - 2025-12-11

- Removed jcenter() from Gradle repositories configuration as it is no longer supported in recent Gradle and Android Gradle Plugin versions.

## [2.5.0] - 2025-11-10

### Added

- **Third-Party Integration Fields**: Added Braze device ID and Google Analytics app instance ID fields to user data collection

## [2.4.3] - 2025-10-01

### Added

- **Android Backup Configuration**: Added backup exclusion config files for LinkRunner SharedPreferences on Android versions 6-11 and 12+
