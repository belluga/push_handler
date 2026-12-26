## 0.4.2

- Suppress queued package presentation when the host handles a notification tap, while preserving delivery and open receipts.
- Deduplicate legacy presentation by FCM message ID and retain distinct observations during background recovery.

## 0.4.1

- Use the individual receipt protocol for deliveries identified as individual by the server. Topic and older pushes retain their existing action reporting.
- Retain individual arrivals observed in the native background callback when transport configuration is unavailable, and retry with the original observation time when an installation is available.

## 0.4.0

- Record notification arrival and explicit opening as independent observations.
- Preserve the original observation time when retrying an unsent receipt.
- Allow host apps to forward the notification tap while retaining the package's standalone behavior.

## 0.3.0

- Update Firebase Core and Firebase Messaging to their compatible 5.x and 17.x releases.
- Require Flutter 3.44 and Dart 3.12 or newer. Keep the existing FCM token and refresh contract.

## 0.2.0

- Add `continue_after_action` to custom buttons to opt into auto-advance after the action.
- Remove special handling for `noop` custom actions.
- Add `OptionItem.isSelected` to allow preselected inline options.
- Clarify that answer persistence lives in app callbacks (no plugin storage).
- Replace `closeOnLastStepAction` with `closeBehavior` (`after_action`, `close_button`) and add last-step close button support.
- Use relative API paths in the push transport client to honor configured base URLs.
- Guard background storage access in the background entrypoint and fall back to queue/no-op on failures.
- Add `.pubignore` to avoid publishing local env files and generated artifacts.

## 0.2.0

- Add slug-based step schema with per-step buttons, dismissible steps, and closeOnLastStepAction.
- Add gatekeeper/onSubmit/optionsBuilder hooks for dynamic onboarding.
- Emit push events for delivery, steps, buttons, submits, and gate blocks.
- Add debug injection hook for message ID display pipeline tests.
- Render Markdown/HTML step bodies with image support.

## 0.1.3

- Add an optional presentation gate to defer UI until app readiness.
- Ensure background queue flush does not block app init.
- Keep only the latest queued push and clear queue on tap/open.
- De-duplicate concurrent presentations for the same push id.

## 0.1.2

- Add `enableDebugLogs` to `PushTransportConfig` and persist it in secure storage.
- Gate push debug logging across repository init/queue, background entrypoint/reporting, and action reporting.
- Add `test` dev dependency for package tests.

## 0.1.0

- Upgrade SDK and dependencies for current Flutter versions.
- Document package usage and payload format.

## 0.0.1

* TODO: Describe initial release.
