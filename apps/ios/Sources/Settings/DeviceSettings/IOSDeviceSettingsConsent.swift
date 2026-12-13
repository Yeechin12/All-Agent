import Foundation
import OpenClawKit
import UIKit

/// Where a consent request originated, named in the prompt so a web dashboard
/// request is never mistaken for one the user just tapped on this device.
enum IOSDeviceSettingsConsentSource: Equatable {
    case thisDevice
    case webDashboard

    var disclosure: String {
        switch self {
        case .thisDevice: String(localized: "Requested on this device.")
        case .webDashboard: String(localized: "Requested from the web dashboard.")
        }
    }
}

enum IOSDeviceSettingsConsent: Equatable {
    case voiceWake
    case camera
    case healthSummary
    case locationAlways
    case notificationEnrollment

    static func required(
        for key: DeviceSettingKey,
        value: DeviceSettingValue,
        locationMode: OpenClawLocationMode) -> Self?
    {
        switch (key, value) {
        case (.wakeEnabled, .boolean(true)): .voiceWake
        case (.cameraEnabled, .boolean(true)): .camera
        case (.healthSummaryEnabled, .boolean(true)): .healthSummary
        case (.locationMode, .string("always")) where locationMode != .always: .locationAlways
        default: nil
        }
    }

    var title: String {
        switch self {
        case .voiceWake: String(localized: "Enable continuous microphone listening?")
        case .camera: String(localized: "Allow OpenClaw to use this device's camera?")
        case .healthSummary: String(localized: "Share Apple Health summaries with OpenClaw?")
        case .locationAlways: String(localized: "Allow location access at any time?")
        case .notificationEnrollment: String(localized: "Enable OpenClaw Hosted Push Relay?")
        }
    }

    var detail: String {
        switch self {
        case .voiceWake:
            String(localized: "Voice Wake will continuously listen for wake phrases through this device's microphone.")
        case .camera:
            String(
                localized: """
                OpenClaw can request photos and video from this device's camera, subject to iOS permission.
                """)
        case .healthSummary:
            String(localized: """
            OpenClaw reads steps, sleep stages, resting heart rate, HRV, blood oxygen, heart rate \
            zones, and workouts from Apple Health only when a summary is requested. A summary can \
            cover up to the last 30 days as day-by-day trends and includes this device's time zone \
            identifier. Your agent can request summaries on its own, including on a schedule, \
            without asking each time. Only these day-by-day aggregates leave this device through \
            OpenClaw to your configured AI provider; raw samples stay on this device and results \
            may remain in chat history.
            """)
        case .locationAlways:
            String(localized: "OpenClaw can request this device's location even when the app isn’t in use.")
        case .notificationEnrollment:
            String(localized: "Enabling this sends delivery data through OpenClaw's hosted push relay.")
        }
    }

    func detail(source: IOSDeviceSettingsConsentSource) -> String {
        self.detail + "\n\n" + source.disclosure
    }

    /// Native Settings footnote for the Health summaries toggle; mirrors the
    /// consent disclosure so the standing text never understates the sharing.
    static var healthSummaryFootnote: String {
        String(localized: """
        Shares steps, sleep stages, resting heart rate, HRV, blood oxygen, heart rate zones and \
        workouts with your agent as day-by-day trends for up to the last 30 days, with this \
        device's time zone identifier. Your agent can request summaries on its own, including on \
        a schedule, without asking each time; only these day-by-day aggregates go to your \
        configured AI provider, raw samples do not leave this device, and results may remain in \
        chat history.
        """)
    }
}

@MainActor
final class IOSDeviceSettingsConsentPresenter {
    private var alert: UIAlertController?
    private var continuation: CheckedContinuation<Bool, Never>?
    /// An alert retired by the watchdog or cancellation before UIKit
    /// confirmed its presentation outcome. It may still surface late;
    /// until it is seen dismissed (or the watch window ends) it blocks new
    /// consent prompts so a second alert never stacks over the orphan, and
    /// the watch dismisses it the moment it appears instead of leaving it
    /// on screen until the user taps a button that no longer resolves.
    private var retiredAlert: UIAlertController?
    private var retiredWatchTask: Task<Void, Never>?

    /// A presenter can only show consent while it is on screen in the active
    /// scene. Presenting from a detached, transitioning, or background
    /// hierarchy fails silently in UIKit, which would strand the caller.
    static func canPresent(from presenter: UIViewController) -> Bool {
        guard !(presenter is UIAlertController),
              let window = presenter.viewIfLoaded?.window,
              window.windowScene?.activationState == .foregroundActive
        else { return false }
        return !presenter.isBeingDismissed && !presenter.isBeingPresented && !presenter.isMovingFromParent
    }

    /// Whether `confirm` could actually show a prompt right now. Callers that
    /// must distinguish "user declined" from "prompt could not be shown"
    /// (the web bridge) check this first and surface an explicit error.
    func canConfirm(from anchor: UIView?) -> Bool {
        guard self.alert == nil, self.retiredAlert == nil,
              var presenter = anchor?.window?.rootViewController
        else {
            return false
        }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        return Self.canPresent(from: presenter)
    }

    func confirm(
        _ consent: IOSDeviceSettingsConsent,
        source: IOSDeviceSettingsConsentSource = .thisDevice,
        from anchor: UIView?) async -> Bool
    {
        guard !Task.isCancelled, self.alert == nil, self.retiredAlert == nil,
              var presenter = anchor?.window?.rootViewController
        else { return false }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        guard Self.canPresent(from: presenter) else { return false }
        // UIAlertController owns system typography and keyboard-default behavior for native consent.
        let alert = UIAlertController(
            title: consent.title,
            message: consent.detail(source: source),
            preferredStyle: .alert)
        let cancel = UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self, weak alert] _ in
            // An alert retired by the watchdog may still surface; its buttons
            // must at least dismiss it instead of doing nothing.
            guard let self, self.alert === alert else {
                alert?.dismiss(animated: false)
                return
            }
            self.complete(false)
        }
        alert.addAction(cancel)
        alert.addAction(UIAlertAction(title: String(localized: "Allow"), style: .default) { [weak self, weak alert] _ in
            guard let self, self.alert === alert else {
                alert?.dismiss(animated: false)
                return
            }
            self.complete(true)
        })
        alert.preferredAction = cancel
        self.alert = alert
        // Cancellation must resolve as a denial: a stranded continuation would
        // block the serialized device-settings queue behind this prompt.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                presenter.present(alert, animated: true) { [weak self, weak alert] in
                    guard let alert else { return }
                    guard let self, self.alert === alert else {
                        // Cancelled or retired by the watchdog while
                        // presentation was queued; do not leave an orphaned
                        // prompt whose actions no longer resolve.
                        alert.dismiss(animated: false)
                        self?.noteRetiredAlertDismissed(alert)
                        return
                    }
                    // Presentation finished without attaching: fail closed
                    // instead of waiting for a tap that can never arrive.
                    if alert.presentingViewController == nil {
                        self.retire(alert)
                        self.complete(false)
                    }
                }
                // UIKit can also fail presentation silently without ever
                // calling the completion handler, which would strand the
                // caller (and the serialized settings queue) forever. If the
                // alert still has no presenter after the transition window,
                // fail closed for the caller but keep tracking the alert:
                // it may surface late, and `retire` dismisses it then
                // instead of leaving an orphan over whatever came next.
                Task { @MainActor [weak self, weak alert] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, let alert, self.alert === alert,
                          alert.presentingViewController == nil
                    else { return }
                    self.retire(alert)
                    self.complete(false)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        if let alert = self.alert {
            // Presentation may still be queued; retiring keeps the alert
            // tracked so a late surfacing is dismissed, not orphaned.
            self.retire(alert)
            alert.dismiss(animated: false)
        }
        self.complete(false)
    }

    /// Tracks a retired alert until it is seen on screen and dismissed, or
    /// the watch window ends. While tracked, `canConfirm`/`confirm` refuse
    /// new prompts, so consent state stays consistent: at most one consent
    /// alert exists, and a retired one never outlives its dismissal.
    private func retire(_ alert: UIAlertController) {
        self.retiredAlert = alert
        self.retiredWatchTask?.cancel()
        self.retiredWatchTask = Task { @MainActor [weak self, weak alert] in
            // Poll briefly: a queued presentation surfaces within a scene
            // transition or not at all. Dismiss on sight; once an alert
            // that was seen on screen is gone, unblock immediately instead
            // of holding new prompts for the whole window. An alert never
            // seen presenting is watched for the full window, since that
            // is exactly the late-surfacing case.
            var wasSeenPresenting = false
            for _ in 0..<12 {
                guard let self, let alert, self.retiredAlert === alert else { return }
                if alert.presentingViewController != nil {
                    wasSeenPresenting = true
                    alert.dismiss(animated: false)
                } else if wasSeenPresenting, alert.viewIfLoaded?.window == nil {
                    self.retiredAlert = nil
                    self.retiredWatchTask = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
            }
            guard let self, let alert, self.retiredAlert === alert else { return }
            alert.dismiss(animated: false)
            self.retiredAlert = nil
            self.retiredWatchTask = nil
        }
    }

    private func noteRetiredAlertDismissed(_ alert: UIAlertController) {
        guard self.retiredAlert === alert else { return }
        self.retiredWatchTask?.cancel()
        self.retiredWatchTask = nil
        self.retiredAlert = nil
    }

    private func complete(_ allowed: Bool) {
        let continuation = self.continuation
        self.continuation = nil
        self.alert = nil
        continuation?.resume(returning: allowed)
    }
}
