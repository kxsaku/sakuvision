# DAT 1.1.1 API used by SakuVision, with where each symbol is declared

The app was written without a Mac, so every Meta Wearables Device Access Toolkit call is
checked against the shipped Swift interfaces of tag `1.1.1`
(`https://github.com/meta/meta-wearables-dat-ios`, commit 09602d1, 2026-12-09).
Line numbers refer to `<Module>.xcframework/ios-arm64/<Module>.framework/Modules/<Module>.swiftmodule/arm64-apple-ios.swiftinterface`.

Interfaces were produced by Swift 6.4 (`-target arm64-apple-ios17.2 -language-mode 6`), so the
app needs iOS 17.2+ and an Xcode whose Swift is at least as new (CI picks the newest Xcode).

## MWDATCore

| Symbol (as used) | Line | Used in |
|---|---|---|
| `Wearables.configure() throws(WearablesError)` | 655 | SakuVisionApp.init |
| `Wearables.shared: any WearablesInterface` | 656 | GlassesManager |
| `WearablesInterface.registrationState` | 634 | GlassesManager.init |
| `registrationStateStream() -> AsyncStream<RegistrationState>` | 636 | GlassesManager.start |
| `startRegistration() async throws(RegistrationError)` | 637 | register() |
| `handleUrl(_:) async throws(WearablesHandleURLError) -> Bool` | 638 | handle(url:) |
| `startUnregistration() async throws(UnregistrationError)` | 640 | unregister() |
| `openFirmwareUpdate() async throws(NavigationError)` | 641 | openGlassesUpdate() |
| `deviceForIdentifier(_:) -> Device?` | 646 | watchDevice |
| `checkPermissionStatus(_:) async throws(PermissionError) -> PermissionStatus` | 647 | refreshCameraPermission |
| `requestPermission(_:) async throws(PermissionError) -> PermissionStatus` | 648 | requestCameraPermission |
| `createSession(deviceSelector:) throws(DeviceSessionError) -> DeviceSession` | 649 | startSession |
| `RegistrationState` (unavailable/available/registering/registered, `description`) | 181-194 | UI + logic |
| `RegistrationError.alreadyRegistered` | 195-196 | register() treats it as success |
| `Permission.camera`, `PermissionStatus.granted/.denied` | 136, 149 | camera gate |
| `AutoDeviceSelector(wearables:)`, `activeDeviceStream() -> AnyAsyncSequence<DeviceIdentifier?>` | 347, 352, 351 | device presence |
| `AnyAsyncSequence.AnyAsyncIterator.next() async -> Element?` (non-throwing) | 671 | `for await` |
| `DeviceSession.start() throws`, `.resume()`, `.stop()`, `.state` | 370-373, 363 | session lifecycle |
| `DeviceSession.statePublisher` / `.errorPublisher` | 357, 360 | observers |
| `DeviceSessionState` (+ `description`) | 402-417 | UI + logic |
| `DeviceSessionError` incl. `.notRegistered`, `.datAppOnTheGlassesUpdateRequired`, `.insufficientSDKVersion` | 377-393 | error handling |
| `Announcer.listen(_:) -> any AnyListenerToken` | 116 | all observers |
| `ListenerTokenBag()`, `.clear()`, `AnyListenerToken.store(in:)` | 98-112 | token lifetime |
| `Device.nameOrId()`, `.batteryLevel`, `.donState`, `.thermalLevel`, `.compatibility()`, `.addDeviceStateListener` | 307-330 | telemetry |
| `DeviceState` (`batteryLevel`, `thermalLevel`, `donState`, `compatibility`) | 418-428 | telemetry |
| `DonState`, `ThermalLevel`, `Compatibility.deviceUpdateRequired` | 429, 576, 281-284 | telemetry |

## MWDATCamera

| Symbol | Line | Used in |
|---|---|---|
| `DeviceSession.addCamera(config:) throws(DeviceSessionError) -> Camera?` | 39 | warmCamera |
| `Camera.stream`, `Camera.stop()` | 16, 24 | warmCamera / stopCamera |
| `Stream.start()`, `.statePublisher`, `.videoFramePublisher`, `.errorPublisher` | 444, 428-440 | stream |
| `StreamConfiguration(videoCodec:resolution:frameRate:)` (`frameRate: UInt`) | 455 | `.hvc1`, `.medium`, 7 fps |
| `VideoCodec.hvc1` | 509-511 | keeps streaming when backgrounded |
| `StreamingResolution.medium` | 492-495 | 504x896 |
| `StreamState` | 479-485 | UI + teardown |
| `VideoFrame.sampleBuffer: CMSampleBuffer` | 523-524 | FrameDecoder |

Valid frame rates 2/7/15/24/30 and the resolution sizes come from AGENTS.md ("Resolution options",
"Frame rate options"). `.raw` would allow `VideoFrame.makeUIImage()` (line 526) but pauses when
the app is in the background, so `.hvc1` + our own VideoToolbox decoder is used.

## MWDATInputs (experimental)

| Symbol | Line | Used in |
|---|---|---|
| `DeviceSession.addInputs(configuration:) throws(DeviceSessionError) -> Inputs?` | 12 | addInputs |
| `DeviceSession.removeInputs() throws(DeviceSessionError)` | 13 | reattachInputs (after doff/don) |
| `Inputs.events: AsyncStream<InputEvent>`, `.statePublisher`, `.errorPublisher` | 37, 31, 34 | push-to-talk |
| `InputsConfiguration()` (defaults: captouch, neuralBand, captureButton, actionButton, neuralBandDrag) | 44-53 | addInputs |
| `InputEvent.select(source:timestampMs:)` | 17 | double tap = `.select(.captouch)` (issue #312) |
| `InputEvent.capture(_:source:timestampMs:)`, `CapturePressType` | 20, 122 | capture button |
| `InputEvent.button(_:source:timestampMs:)`, `ButtonType.action` | 19, 114 | action button |
| `InputsState.active` | 76-79 | UI |
| `InputSource.captouch` | 90-91 | filter |

## Info.plist decisions

- `MWDAT.MetaAppID = 0` via build setting `META_APP_ID`: Developer Mode, the SDK skips attestation
  (AGENTS.md, "Step 2": empty, `0` or an unexpanded placeholder all mean "no app ID").
- Bluetooth Classic camera path: `external-accessory` background mode +
  `UISupportedExternalAccessoryProtocols = [com.meta.ar.wearable]` (Meta staff, issue #276:
  "Testing with a free Personal Team: use Bluetooth Classic instead... that path doesn't need any
  paid capabilities"). No `NSBonjourServices`/Hotspot entitlement, so the SDK has no Wi-Fi path to try.
- No entitlements file. The free personal team cannot sign Hotspot / Wi-Fi Info / Associated Domains,
  and the app's default keychain access group (its application identifier) covers the SDK's keychain
  use once the app is properly signed. Issue #197 (keychain failures) is about running a build with
  signing disabled; the CI build is re-signed by the server before it is installed.

## Not verifiable without hardware / a compiler

- Whether Inputs events arrive in Developer Mode without "capability approval" (AGENTS.md says
  approval in Wearables Developer Center; Meta staff in #316 said Developer Mode works).
- Whether Inputs and the stream work with the phone locked (`.hvc1` is documented to; Inputs is not).
- Stream start latency over Bluetooth Classic, and battery drain.
- The app has not been compiled yet; CI is the first compile.
