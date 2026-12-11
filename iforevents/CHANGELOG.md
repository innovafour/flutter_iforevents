## 0.2.2

### Breaking

* **`IforeventsHeatmap.maskText` is true by default.** 0.2.1 sent up to 80
  characters of the tapped widget's text, which can be a name or a
  document number shown on screen. Taps are still described by the widget
  type and its key. Pass `maskText: false` to send the text again.

### Fixed

* **Failed batches no longer crash the app.** A batch sent by the batch
  timer that failed (a 502, a timeout, "Failed host lookup") was thrown
  from an unawaited timer callback, so it reached
  `PlatformDispatcher.onError` and crash reporters (Crashlytics, Sentry)
  filed it as a fatal crash. Timer sends now never throw: the error is
  logged and the events stay queued. `throwOnError: true` still throws, but
  only from calls the app awaits (`track`, `identify`, `pageView`,
  `flush`).
* **The batch timer sends what is queued.** It only sent when a full batch
  was waiting, so the documented "20 events or 10 seconds" was only "20
  events"; now every `batchIntervalMs` it sends up to `batchSize` events.
* **`flush()` keeps events tracked during the send.** It cleared the
  whole queue after sending a copy, dropping events added meanwhile, and
  threw on failure even with `throwOnError: false`.
* **`reset()` completes when the last flush fails.** A network error
  stopped the reset, so the next user's events went out under the
  previous user's id. Events still queued at reset keep the previous
  user's `X-User-Id` and `anonymous_id` when they are sent later.
* **Error tracking does not report the SDK's own failures.**
  `IForeventsAPIException` and errors of the SDK's own requests are
  dropped (kept as a warning breadcrumb) instead of becoming issues.
  `ErrorTrackingConfig.ignoreSdkErrors` (default true) turns this off.
* Retrying stored pending events from the background timer can no longer
  leak an error either.

### Added

* **`ErrorTrackingConfig.enabled`** (default true). With false the handlers
  are installed but nothing is sent (no session, no queued errors, no
  native crashes from earlier launches) until `setEnabled(true)`, which
  then starts the session and sends what is pending. `setEnabled(false)`
  also stops sending the offline queue and native crashes. For consent
  laws such as Colombia's Ley 1581.
* **`IforeventsDioBreadcrumbs(sanitizePath: ...)`**. By default every path
  segment that is a number, a UUID or a hex id of 24+ characters becomes
  `:id`.
* **`ErrorTrackingConfig.scrubber`**: rewrites the message, exception
  values, breadcrumbs and extra of every event before `beforeSend`.

No change to the api contracts (`/v1/events/*`).

## 0.2.1

### Added

* **Error tracking (`IforeventsErrors`).** Dart errors from
  `FlutterError.onError`, `PlatformDispatcher.onError`, the root isolate and
  `IforeventsErrors.runGuarded`; native crashes on Android (uncaught JVM
  exceptions) and iOS (signals and uncaught `NSException`s), written to disk
  and sent on the next launch; `captureException` and `captureMessage`;
  breadcrumbs from screens, tracked events, identify and
  `IforeventsDioBreadcrumbs`; a session per launch for crash-free rates;
  sampling, `ignoreErrors`, `beforeSend`, a per-minute budget, back-off on
  429 and an offline queue. Release traces without symbols are sent with
  the snapshot's build id, so the api symbolicates them with the uploaded
  `--split-debug-info` files. The package is now a plugin with Android and
  iOS code: rebuild the app after upgrading.

* **Schema 2 fields on every request:** `message_id` per event and per
  identify, `anonymous_id` (the device's `anon_` id, kept after identify,
  renewed on reset), `sent_at`, and a `context` object with the library,
  device, OS, app and locale. `IForeventsAPIConfig.eventContext` overrides
  the context.

### Changed

* **Batching defaults: 20 events or 10 seconds** (were 10 and 5).
* **Traits are not copied into events.** identify sends the traits and the
  device data once; track events carry only their own properties. Every
  backend keeps the traits on the user's profile.

## 0.2.0

### ✨ Added

* **Typed API errors.** `IForeventsQuotaExceededException` (429
  `quota_exceeded`, with `limit`, `used` and `organizationUuid`),
  `IForeventsAuthException` (401/403, refused project key) and
  `IForeventsRateLimitedException` (429 rate limit, with `retryAfter`) replace
  the bare `IForeventsAPIException` for those answers. All extend
  `IForeventsAPIException`, which now carries `statusCode`, `details` and the
  API's stable `code`.
* **`IForeventsAPIConfig.onQuotaExceeded`** is called once when the API starts
  refusing events for an exhausted monthly quota, so the app can show an
  upgrade prompt. `IForeventsAPIIntegration.isQuotaExceeded` reports the
  current state; it clears on the next accepted request.
* **`Retry-After` is honored.** A plain 429 rate limit is retried after the
  server's suggested wait instead of the fixed backoff.

### 🔧 Changed

* **Every request names the user in `X-User-Id`** (replaces `X-Custom-UUID`;
  requires an api that accepts it). On first launch the integration
  generates an anonymous id (`anon_...`), persists it and sends it with every
  event, so users behind one carrier, NAT or proxy no longer collapse into a
  single address-derived profile; `identify` switches the id to `customID`,
  `reset` starts a fresh anonymous one. `identify` no longer has to succeed
  before events are attributed: the api creates the profile on first sight.
  Renames: `userUUID` → `userId`, `getStoredUserUUID` → `getStoredUserId`,
  `clearStoredUserUUID` → `clearStoredUserId`,
  `IForeventsQueueStatus.userUUID` → `userId` (`user_id` in `toJson`).
* **Quota and credential failures no longer re-queue events.** An exhausted
  quota or a refused key fails the same way on every retry, so the affected
  events are dropped (and logged) instead of piling up in the queue and
  draining the battery. Transient failures (network, 5xx, rate limits) still
  re-queue when `requeueFailedEvents` is true.
* `identify` failures now surface the typed exceptions as well.

### 📦 Release

* The key-only credential model of 0.1.0 is unchanged: the SDK sends
  `X-Project-Key` only and has no place for a project secret. Every
  integration package is released as 0.2.0 and pins `iforevents: ^0.2.0`.

## 0.1.0

### 💥 Breaking

* **`IForeventsAPIConfig.projectSecret` is gone.** The SDK no longer sends
  `X-Project-Secret`. A credential compiled into a mobile binary can be
  extracted with `strings`, so it was never actually secret; the API treats the
  project key as a public write-only credential. Reading analytics requires a
  dashboard session.

  Migration: delete the `projectSecret:` argument from your
  `IForeventsAPIConfig`. Rotate any project secret that shipped inside a
  released build.

* **The public IP lookup is opt in.** Every session used to call `api.ipify.org`,
  disclosing the user's address to a third party. Set `collectPublicIP: true` to
  restore it. The API records the request's source IP server-side either way.

### 🐛 Fixes

* **Events from identified users are no longer recorded as anonymous.** The SDK
  sent the user id in `X-User-UUID`; the API reads `X-Custom-UUID`. Nothing
  errored — every event was simply filed without a user. On web it was worse:
  `X-User-UUID` is not on the API's CORS allowlist, so the preflight failed and
  ingestion stopped entirely.

* **`identify` now keeps the uuid the server returns.** The response uuid was
  written to local storage but never assigned to the in-memory field, so user
  attribution only began working after the next app launch.

* **Single-event tracking sends `event_type`.** With `batchSize: 1` the type was
  omitted and the server defaulted every event to `track`, making page views
  indistinguishable from ordinary events. The batch path already sent it.

* **`identify` no longer propagates plugin failures to the host app.** Device
  probing goes through platform plugins; a missing one threw straight into the
  caller's login flow. `track`, `reset` and `pageViewed` already swallowed.

### 🧹 Housekeeping

* The repository is a pub workspace, so the integration packages compile against
  the core in this repo rather than the last release on pub.dev. CI analyzes,
  formats and dry-run-publishes all eight packages.
* Tests cover the retry backoff, the pending-event queue round trip, the
  configuration object, and the bytes the API integration puts on the wire.

## 0.0.5

**Amplitude Integration** 📊

### ✨ New Features

* **Amplitude Analytics**: Added official Amplitude analytics integration support
* **New Package**: Introduced `iforevents_amplitude` package for Amplitude integration
* **Unified API**: Consistent event tracking interface across all analytics platforms

### 🔧 Technical Improvements

* Enhanced integration factory to support Amplitude
* Added comprehensive Amplitude documentation and examples
* Improved modular architecture for third-party integrations

### 📦 New Packages

* `iforevents_amplitude`: Official Amplitude analytics integration

---

## 0.0.3

**Multi-Platform Support** 🌐

### ✨ New Features

* **Complete Platform Coverage**: Added support for Web, macOS, and Linux platforms
* **Enhanced Device Detection**: Improved device information collection across all platforms
* **Universal Device ID**: Added UUID fallback for platforms without native device IDs
* **Cross-Platform Compatibility**: Package now works on all Flutter-supported platforms

### 🔧 Technical Improvements

* Added `uuid` dependency for universal device ID generation
* Enhanced `deviceData` method with platform-specific information collection
* Added explicit platform declarations in `pubspec.yaml`
* Improved error handling for unsupported platform scenarios

### 📱 Platform Support

* **Web**: Browser detection and web-specific device information
* **macOS**: System GUID and macOS device details
* **Linux**: Machine ID and Linux distribution information
* **Android/iOS/Windows**: Enhanced existing platform support

### 🛠 Breaking Changes

None - maintains full backward compatibility.

---

## 0.0.1

**Initial Release** 🎉

This is the first release of IForEvents, a comprehensive Flutter package for event tracking and analytics integration.

### ✨ Core Features

* **Multi-platform Analytics Support**: Unified interface for multiple analytics platforms
* **Cross-platform Compatibility**: Works seamlessly on Android, iOS, and Windows
* **Automatic Device Information Collection**: Comprehensive device data collection including device ID, brand, model, OS version, and app version
* **Automatic IP Detection**: Both public and device IP address detection
* **User Identification**: Link events to specific users with custom properties
* **Event Tracking**: Track custom events with flexible properties
* **Route/Screen Tracking**: Monitor user navigation patterns
* **Modular Architecture**: Add only the integrations you need

### 🔌 Official Integrations

* **IForEvents API Integration**: Native backend integration with offline queuing, batching, and automatic retries
* **Firebase Analytics**: Google Firebase Analytics support
* **Mixpanel**: Mixpanel analytics integration
* **Algolia**: Search analytics integration
* **Meta (Facebook Pixel)**: Facebook marketing analytics
* **CleverTap**: Customer engagement and analytics platform

### 🚀 Advanced Capabilities

* **Offline Event Queue**: Robust event storage and retry mechanism for failed requests
* **Background Processing**: Automatic background event processing with configurable intervals
* **Batch Operations**: Efficient event batching to reduce network overhead
* **Configurable Retry Logic**: Customizable retry intervals and strategies
* **High Performance**: HTTP/2 support with Dio for optimal network performance
* **Comprehensive Logging**: Detailed logging for debugging and monitoring

### 🛠 Developer Experience

* **Navigator Observer**: Automatic route tracking with `IforeventsRouteObserver`
* **Custom Integration Support**: Easy-to-extend architecture for adding new analytics platforms
* **Type-safe API**: Strongly typed events and configurations
* **Error Handling**: Graceful error handling that doesn't crash your app
* **Privacy Focused**: Configurable data collection with privacy considerations

### 📱 Platform Support

* **Android**: Full support with Android ID collection and device information
* **iOS**: Complete iOS integration with Identifier for Vendor
* **Windows**: Native Windows support with device identification

### 🎯 Key Components

* **Event Types**: Support for track, identify, and page view events
* **Device Detection**: Automatic device information collection across platforms
* **Storage Service**: Local event storage with SQLite backend
* **Configuration Management**: Flexible configuration options with presets
* **Integration Factory**: Centralized integration management system

### 📦 Dependencies

* Flutter SDK 3.8.1+
* Dart 3.0+
* Core dependencies: `equatable`, `device_info_plus`, `package_info_plus`, `dio`, `get_storage`

### 🔧 Example Usage

The package includes a comprehensive example application demonstrating:
* Multi-integration setup
* User identification workflows
* Event tracking examples
* Navigation tracking implementation
* IForEvents API integration usage

This initial release provides a solid foundation for analytics tracking in Flutter applications with support for multiple platforms and analytics providers.
