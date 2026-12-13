import Foundation
import Observation
import OpenClawKit
import UIKit
import UserNotifications
import WebKit

enum IOSDeviceSettingsBridgeError: Error {
    /// A web dashboard change arrived while the app was not in the foreground;
    /// consent and OS permission prompts must never start from the background.
    case appNotForeground
    /// The app is in the foreground but no presenter can show the consent
    /// prompt (detached or transitioning hierarchy). Distinct from the user
    /// declining, which is a successful no-change reply.
    case consentPresenterUnavailable
}

@MainActor
final class IOSDeviceSettingsBridge: NSObject, WKScriptMessageHandlerWithReply {
    private typealias RequestIdentity = IOSDeviceSettingsDocument.RequestIdentity
    static let messageHandlerName = "openclawDeviceSettings"

    private let appModel: NodeAppModel
    private let appearanceModel: AppAppearanceModel
    private let gatewayController: GatewayConnectionController
    private let openPanel: (DeviceSettingsPanel) -> Void
    private let onStatusRequest: (() -> Void)?
    private let producer: IOSDeviceSettingsSnapshotProducer
    private let permissions = IOSDeviceSettingsPermissions()
    private let requests = DeviceSettingsRequestQueue()
    private let consent = IOSDeviceSettingsConsentPresenter()
    private weak var webView: WKWebView?
    private var gatewayURL: URL?
    private var connection: GatewayConnectConfig?
    private var document = IOSDeviceSettingsDocument()
    private var observedAuthorityGeneration: UInt64 = 0
    private var notificationStatus: UNAuthorizationStatus?
    private var locationServicesEnabled: Bool?
    private var locationAvailabilityTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var observationID = UUID()
    private var refreshTask: Task<Void, Never>?
    private var healthScopeMigrationTask: Task<Void, Never>?
    private var updateUserScripts: (() -> Void)?

    init(
        appModel: NodeAppModel,
        appearanceModel: AppAppearanceModel,
        gatewayController: GatewayConnectionController,
        openPanel: @escaping (DeviceSettingsPanel) -> Void,
        onStatusRequest: (() -> Void)? = nil)
    {
        self.appModel = appModel
        self.appearanceModel = appearanceModel
        self.gatewayController = gatewayController
        self.openPanel = openPanel
        self.onStatusRequest = onStatusRequest
        self.producer = IOSDeviceSettingsSnapshotProducer(appModel: appModel, appearanceModel: appearanceModel)
    }

    func attach(to webView: WKWebView, updateUserScripts: @escaping () -> Void) {
        self.detach()
        self.webView = webView
        self.connection = self.appModel.activeGatewayConnectConfig
        self.observedAuthorityGeneration = self.appModel.operatorAuthorityGeneration
        self.gatewayURL = AuthenticatedControlUI.pageURL(config: self.connection, path: "", queryItems: [])
        self.updateUserScripts = updateUserScripts
        let center = NotificationCenter.default
        for name in [
            UIApplication.didBecomeActiveNotification,
            UIScene.didActivateNotification,
            UserDefaults.didChangeNotification,
        ] {
            self.observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    if name != UserDefaults.didChangeNotification {
                        self?.refreshLocationAvailability()
                        // Foregrounding with the health switch on is the
                        // moment to ask about read types added since the
                        // user enabled sharing, instead of waiting for a
                        // manual re-enable that may never come.
                        self?.attemptHealthScopeMigration()
                    }
                    self?.refresh()
                }
            })
        }
        self.observeOwners()
        self.refreshLocationAvailability()
        self.attemptHealthScopeMigration()
    }

    func detach() {
        self.retireDocument()
        self.healthScopeMigrationTask?.cancel()
        self.healthScopeMigrationTask = nil
        self.observationID = UUID()
        self.locationAvailabilityTask?.cancel()
        self.locationAvailabilityTask = nil
        self.locationServicesEnabled = nil
        for observer in self.observers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.observers.removeAll()
        self.webView = nil
        self.connection = nil
        self.gatewayURL = nil
        self.updateUserScripts = nil
    }

    func detach(from webView: WKWebView) {
        guard self.webView === webView else { return }
        self.detach()
    }

    func retireDocument(in webView: WKWebView) {
        guard self.webView === webView else { return }
        self.retireDocument()
    }

    func retireDocument() {
        self.document.retire()
        self.cancelRequests()
    }

    func willNavigate(in webView: WKWebView) {
        guard self.webView === webView else { return }
        self.document.startNavigation()
        self.cancelRequests()
    }

    func didFailProvisionalNavigation(in webView: WKWebView) {
        guard self.webView === webView else { return }
        self.document.failProvisionalNavigation()
        self.cancelRequests()
        self.refresh()
    }

    private func cancelRequests() {
        self.requests.cancel()
        self.consent.cancel()
        self.refreshTask?.cancel()
        self.refreshTask = nil
    }

    func didCommitDocument(in webView: WKWebView) {
        guard self.webView === webView else { return }
        self.document.commitNavigation()
        self.refresh()
    }

    func seedScript(for url: URL) -> String? {
        guard self.appModel.isOperatorGatewayConnected, self.appModel.hasOperatorAdminScope,
              !self.appModel.isAppleReviewDemoModeEnabled, !self.appModel.isScreenshotFixtureModeEnabled,
              self.webView == nil || self.hasCurrentOperator(),
              let script = try? self.producer.snapshot(
                  notificationStatus: self.notificationStatus,
                  locationServicesEnabled: self.locationServicesEnabled).javaScript()
        else {
            return nil
        }
        return Self.originGatedScript(script, url: url)
    }

    static func originGatedScript(_ script: String, url: URL) -> String? {
        guard let authority = GatewayTLSAuthority(url: url),
              let data = try? JSONEncoder().encode(authority.serialized),
              let origin = String(data: data, encoding: .utf8)
        else { return nil }
        return "(() => { if (location.origin !== \(origin)) return; \(script) })();"
    }

    static func isTrustedSource(
        _ sourceURL: URL?,
        webViewURL: URL?,
        gatewayURL: URL?,
        isMainFrame: Bool,
        isHostingWebView: Bool) -> Bool
    {
        guard isMainFrame, isHostingWebView, let sourceURL, let webViewURL, let gatewayURL,
              let authority = GatewayTLSAuthority(url: gatewayURL),
              GatewayTLSAuthority(url: sourceURL) == authority,
              GatewayTLSAuthority(url: webViewURL) == authority
        else { return false }
        let basePath = gatewayURL.path(percentEncoded: true).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !basePath.isEmpty else { return true }
        let prefix = "/" + basePath
        return [sourceURL, webViewURL].allSatisfy {
            $0.path(percentEncoded: true) == prefix || $0.path(percentEncoded: true).hasPrefix(prefix + "/")
        }
    }

    func userContentController(
        _: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor (Any?, String?) -> Void)
    {
        guard message.name == Self.messageHandlerName,
              Self.isTrustedSource(
                  message.frameInfo.request.url,
                  webViewURL: self.webView?.url,
                  gatewayURL: self.gatewayURL,
                  isMainFrame: message.frameInfo.isMainFrame,
                  isHostingWebView: message.webView === self.webView),
              let request = DeviceSettingsRequest(body: message.body)
        else {
            replyHandler(nil, "Invalid device settings request.")
            return
        }
        self.synchronizeRequestAuthority()
        let sourceID = self.document.requestIdentity(authorityGeneration: self.appModel.operatorAuthorityGeneration)
        let reply = IOSDeviceSettingsReply(replyHandler)
        guard self.isCurrent(sourceID) else {
            reply.retire()
            return
        }
        if request == .status { self.onStatusRequest?() }
        self.requests.enqueue { [weak self] in
            guard let self, self.isCurrent(sourceID) else {
                reply.retire()
                return
            }
            do {
                let registrationChanged = try await self.apply(request, sourceID: sourceID)
                defer {
                    // Committed settings belong to the device; permission results retain their document's authority.
                    // Reply first because registration can reconnect the operator.
                    var needsRegistrationRefresh = registrationChanged
                    if case .requestPermission = request {
                        needsRegistrationRefresh = needsRegistrationRefresh && self.isCurrent(sourceID)
                    }
                    if needsRegistrationRefresh {
                        self.gatewayController.refreshActiveGatewayRegistrationFromSettings()
                    }
                }
                guard let snapshot = await self.readSnapshot(sourceID: sourceID) else {
                    reply.retire()
                    return
                }
                await self.publish(snapshot, sourceID: sourceID)
                guard self.isCurrent(sourceID) else {
                    reply.retire()
                    return
                }
                if case .set = request {
                    try reply.finish(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)))
                } else {
                    reply.finish(NSNull())
                }
            } catch {
                guard self.isCurrent(sourceID) else {
                    reply.retire()
                    return
                }
                self.refresh()
                if let bridgeError = error as? IOSDeviceSettingsBridgeError {
                    switch bridgeError {
                    case .appNotForeground:
                        reply.finish(
                            error: "Device settings can only be changed while OpenClaw is in the foreground "
                                + "on this device.")
                    case .consentPresenterUnavailable:
                        reply.finish(
                            error: "OpenClaw could not show the consent prompt on this device. "
                                + "Open the OpenClaw app and try again.")
                    }
                } else {
                    reply.finish(error: "Device settings could not be updated. Try again.")
                }
            }
        } onCancel: {
            reply.retire()
        }
    }

    private func isCurrent(_ sourceID: RequestIdentity) -> Bool {
        guard !Task.isCancelled,
              self.document.accepts(sourceID, authorityGeneration: self.appModel.operatorAuthorityGeneration),
              self.hasCurrentOperator(), let webView
        else { return false }
        return Self.isTrustedSource(
            webView.url,
            webViewURL: webView.url,
            gatewayURL: self.gatewayURL,
            isMainFrame: true,
            isHostingWebView: true)
    }

    private func hasCurrentOperator() -> Bool {
        guard self.appModel.isOperatorGatewayConnected, self.appModel.hasOperatorAdminScope,
              !self.appModel.isAppleReviewDemoModeEnabled, !self.appModel.isScreenshotFixtureModeEnabled,
              let connection, let current = self.appModel.activeGatewayConnectConfig
        else { return false }
        return connection.hasSameControlUIInputs(as: current)
    }

    /// Requests that can start a consent or OS permission prompt, or otherwise
    /// enable a capability. Checked when the queued request is applied, not
    /// when it arrived, so a request queued in the foreground cannot pop a
    /// prompt after the app backgrounds.
    ///
    /// Revocations are exempt: turning a capability off (or location to off)
    /// starts no prompt and must stay possible from the background, so a web
    /// dashboard can always withdraw access. Non-capability values such as
    /// appearance also need no prompt and stay allowed.
    static func requiresForeground(_ request: DeviceSettingsRequest) -> Bool {
        switch request {
        case .requestPermission:
            return true
        case let .set(key, value):
            if key == .locationMode {
                // Turning location off is a revocation; any other mode can prompt.
                return value != .string("off")
            }
            if case .boolean(let enabled) = value {
                return enabled
            }
            return false
        default:
            return false
        }
    }

    private func apply(_ request: DeviceSettingsRequest, sourceID: RequestIdentity) async throws -> Bool {
        let requiresForeground = Self.requiresForeground(request)
        if requiresForeground, UIApplication.shared.applicationState != .active {
            throw IOSDeviceSettingsBridgeError.appNotForeground
        }
        // A consent-gated change in the foreground whose prompt cannot be
        // shown must fail loudly instead of looking like the user declined.
        if case let .set(key, value) = request,
           IOSDeviceSettingsConsent.required(
               for: key,
               value: value,
               locationMode: Self.locationMode) != nil,
           !self.consent.canConfirm(from: self.webView)
        {
            throw IOSDeviceSettingsBridgeError.consentPresenterUnavailable
        }
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in self?.isCurrent(sourceID) == true }
        // Revocations allowed in the background must also pass the actions'
        // prompt-initiation gate, which they never actually prompt through.
        let canInitiate: @MainActor @Sendable () -> Bool = {
            !requiresForeground || UIApplication.shared.applicationState == .active
        }
        switch request {
        case .status:
            self.refreshLocationAvailability()
        case .checkForUpdates, .chromeExtensionSetup, .chromeExtensionStatus, .installChromeExtension,
             .resolvePermission:
            break
        case let .set(key, value):
            return try await IOSDeviceSettingsActions.set(
                key,
                value: value,
                appModel: self.appModel,
                appearanceModel: self.appearanceModel,
                confirm: self.confirm,
                isCurrent: isCurrent,
                canInitiate: canInitiate)
        case let .requestPermission(permission):
            return try await IOSDeviceSettingsActions.requestPermission(
                permission,
                appModel: self.appModel,
                permissions: self.permissions,
                confirm: self.confirm,
                isCurrent: isCurrent,
                canInitiate: canInitiate)
        case .openSystemSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
        case let .open(panel):
            switch panel {
            case .connection, .gateways, .watch, .diagnostics, .licenses, .about: self.openPanel(panel)
            default: break
            }
        }
        return false
    }

    /// Mirrors the actions' location mode read, for consent pre-checks.
    private static var locationMode: OpenClawLocationMode {
        UserDefaults.standard.string(forKey: "location.enabledMode")
            .flatMap(OpenClawLocationMode.init(rawValue:)) ?? .off
    }

    private func confirm(_ request: IOSDeviceSettingsConsent) async -> Bool {
        await self.consent.confirm(request, source: .webDashboard, from: self.webView)
    }

    /// Automatic health scope migration (see
    /// `HealthAuthorization.migrateScopeIfNeeded`): only in the foreground,
    /// only when the switch is on under an older scope, and only when the
    /// consent disclosure can actually be shown — otherwise the attempt is
    /// deferred to the next foregrounding instead of being recorded as a
    /// decline. The consent is presented as this-device because the user is
    /// looking at this device; no web request initiated it.
    private func attemptHealthScopeMigration() {
        guard self.webView != nil, self.healthScopeMigrationTask == nil,
              UIApplication.shared.applicationState == .active,
              !self.appModel.isAppleReviewDemoModeEnabled,
              !self.appModel.isScreenshotFixtureModeEnabled,
              HealthAuthorization.needsScopeMigration,
              self.consent.canConfirm(from: self.webView)
        else { return }
        self.healthScopeMigrationTask = Task { @MainActor [weak self] in
            await HealthAuthorization.migrateScopeIfNeeded { [weak self] in
                guard let self else { return false }
                return await self.consent.confirm(.healthSummary, source: .thisDevice, from: self.webView)
            }
            guard let self else { return }
            self.healthScopeMigrationTask = nil
            self.refresh()
        }
    }

    private func readSnapshot(sourceID: RequestIdentity) async -> DeviceSettingsSnapshot? {
        guard self.isCurrent(sourceID) else { return nil }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard self.isCurrent(sourceID) else { return nil }
        self.notificationStatus = settings.authorizationStatus
        return self.producer.snapshot(
            notificationStatus: self.notificationStatus,
            locationServicesEnabled: self.locationServicesEnabled)
    }

    private func publish(_ snapshot: DeviceSettingsSnapshot, sourceID: RequestIdentity) async {
        guard self.isCurrent(sourceID), let script = try? snapshot.javaScript(), let webView else { return }
        self.updateUserScripts?()
        _ = try? await webView.evaluateJavaScript(script)
    }

    private func synchronizeRequestAuthority() {
        let generation = self.appModel.operatorAuthorityGeneration
        guard generation != self.observedAuthorityGeneration else { return }
        self.observedAuthorityGeneration = generation
        self.document.invalidateRequests()
        self.cancelRequests()
    }

    private func refreshLocationAvailability() {
        guard self.webView != nil, self.locationAvailabilityTask == nil else { return }
        let observationID = self.observationID
        // Slow system facts must not hold document creation or serialized request replies.
        self.locationAvailabilityTask = Task { [weak self] in
            let enabled = await LocationService.servicesEnabled()
            guard let self, !Task.isCancelled, self.observationID == observationID else { return }
            self.locationAvailabilityTask = nil
            self.locationServicesEnabled = enabled
            self.refresh()
        }
    }

    private func refresh() {
        self.synchronizeRequestAuthority()
        guard self.hasCurrentOperator() else {
            self.updateUserScripts?()
            return
        }
        self.refreshTask?.cancel()
        let sourceID = self.document.requestIdentity(authorityGeneration: self.appModel.operatorAuthorityGeneration)
        self.refreshTask = Task { [weak self] in
            guard let self, let snapshot = await self.readSnapshot(sourceID: sourceID) else { return }
            await self.publish(snapshot, sourceID: sourceID)
        }
    }

    private func observeOwners() {
        let observationID = self.observationID
        let locationAuthorization = self.appModel.locationAuthorizationSnapshot
        withObservationTracking {
            _ = self.appearanceModel.preference
            _ = self.appModel.locationAuthorizationSnapshot
            _ = self.appModel.voiceWake.isEnabled
            _ = self.appModel.talkMode.isEnabled
            _ = self.appModel.talkMode.talkReplyChimeAvailable
            _ = self.appModel.isOperatorGatewayConnected
            _ = self.appModel.hasOperatorAdminScope
            _ = self.appModel.activeGatewayConnectConfig
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationID == observationID, self.webView != nil else { return }
                if self.appModel.locationAuthorizationSnapshot != locationAuthorization {
                    self.refreshLocationAvailability()
                }
                self.refresh()
                self.observeOwners()
            }
        }
    }

    isolated deinit { self.detach() }
}
