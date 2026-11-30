import AppKit
import ClamshellKeeperCore
import CoreGraphics
import Darwin
import Foundation
import IOKit.ps
import ServiceManagement
@preconcurrency import UserNotifications

private enum Constants {
    static let appName = "ClamshellKeeper"
    static let sudoersPath = "/private/etc/sudoers.d/clamshellkeeper"
    static let pmset = "/usr/bin/pmset"
    static let sudo = "/usr/bin/sudo"
    static let osascript = "/usr/bin/osascript"
    static let ps = "/bin/ps"
    static let visudo = "/usr/sbin/visudo"
    static let batteryFloor = 20
    static let aiAutoOffGrace: TimeInterval = 5 * 60
    static let refreshInterval: TimeInterval = 30
    static let aiPollInterval: TimeInterval = 60
    static let privilegeHelperStatusTTL: TimeInterval = 5 * 60
    static let displayIdleResleepDelay: TimeInterval = 60
    static let displayActivityTimestampTolerance: TimeInterval = 1
    static let heartbeatInterval: TimeInterval = 60
    static let offRetryDelays: [TimeInterval] = [5, 15, 30, 60, 5 * 60]
    static let recoveryCommand = "sudo /usr/bin/pmset -a disablesleep 0"
}

private enum DefaultsKey {
    static let selectedTimer = "selectedTimer"
    static let batterySafetyEnabled = "batterySafetyEnabled"
    static let aiAutoOffEnabled = "aiAutoOffEnabled"
    static let sleepDisplaysOnStart = "sleepDisplaysOnStart"
}

private enum PrivilegeHelperStatus {
    case unknown
    case installed
    case missing

    var isInstalled: Bool {
        self == .installed
    }

    var menuTitle: String {
        switch self {
        case .unknown:
            return "Power Access: Checking..."
        case .installed:
            return "Power Access: Ready"
        case .missing:
            return "Install Limited Power Access..."
        }
    }
}

private struct RefreshSnapshot: Sendable {
    let powerState: PowerState?
    let powerGeneration: UInt64
    let aiProcessCount: Int?
    let aiProcessCheckFailed: Bool
}

private enum AIAutoOffAction {
    case none
    case turnOff(String)
}

private enum PowerError: LocalizedError {
    case stateDidNotApply(expected: Bool)
    case noninteractiveAccessRequired
    case activationRequiresConfirmedOff
    case processIdentityUnavailable
    case invalidUsername

    var errorDescription: String? {
        switch self {
        case .stateDidNotApply(let expected):
            return "SleepDisabled did not change to \(expected ? "On" : "Off")."
        case .noninteractiveAccessRequired:
            return "The limited power rule is unavailable. Reinstall Power Access before starting a managed session."
        case .activationRequiresConfirmedOff:
            return "A managed session can start only after SleepDisabled is confirmed Off. An external or unknown setting was left untouched."
        case .processIdentityUnavailable:
            return "The app process identity could not be verified, so a crash-safe session was not started."
        case .invalidUsername:
            return "The macOS account name cannot be represented safely in the limited sudoers rule."
        }
    }
}

private extension String {
    var appleScriptQuoted: String {
        "\"" + replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    var singleQuotedShell: String {
        "'" + replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

private final class PowerController: @unchecked Sendable {
    func readSleepDisabled() -> PowerState {
        if let ioreg = try? CommandRunner.runChecked(
            "/usr/sbin/ioreg",
            ["-r", "-k", "SleepDisabled", "-d", "1"],
            timeout: 5
        ).stdout {
            if let parsed = SleepDisabledParser.parse(ioreg) {
                return parsed ? .on : .off
            }
        }

        if let pmset = try? CommandRunner.runChecked(Constants.pmset, ["-g"], timeout: 5).stdout {
            if let parsed = SleepDisabledParser.parse(pmset) {
                return parsed ? .on : .off
            }
        }

        return .unknown
    }

    func setSleepDisabled(_ enabled: Bool) throws {
        do {
            _ = try CommandRunner.runChecked(
                Constants.sudo,
                ["-n", Constants.pmset, "-a", "disablesleep", enabled ? "1" : "0"],
                timeout: 5
            )
        } catch {
            throw PowerError.noninteractiveAccessRequired
        }

        try waitForSleepDisabled(enabled)
    }

    func installSudoersRule() throws {
        let username = NSUserName()
        guard username.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw PowerError.invalidUsername
        }
        let sudoers = "\(username) ALL=(root) NOPASSWD: \(Constants.pmset) -a disablesleep 1, \(Constants.pmset) -a disablesleep 0\n"

        let script = """
        set -eu
        PATH=/usr/bin:/bin:/usr/sbin:/sbin
        /usr/bin/install -d -o root -g wheel -m 0755 /private/etc/sudoers.d
        tmp=$(/usr/bin/mktemp /private/etc/sudoers.d/.clamshellkeeper.XXXXXX)
        trap '/bin/rm -f "$tmp"' EXIT
        /usr/bin/printf '%s' \(sudoers.singleQuotedShell) > "$tmp"
        /usr/sbin/chown root:wheel "$tmp"
        /bin/chmod 0440 "$tmp"
        \(Constants.visudo) -cf "$tmp"
        /bin/mv -f "$tmp" \(Constants.sudoersPath.singleQuotedShell)
        \(Constants.visudo) -c
        trap - EXIT
        """

        try runWithAdministratorPrivileges(script)
    }

    func sudoersRuleInstalled() -> Bool {
        let result = try? CommandRunner.run(
            Constants.sudo,
            ["-n", "-l"],
            timeout: 5
        )
        guard let result, result.status == 0 else { return false }
        return SudoersRuleVerifier.hasExactManagedPowerRule(in: result.output, pmsetPath: Constants.pmset)
    }

    private func waitForSleepDisabled(_ expected: Bool) throws {
        for _ in 0..<20 {
            if readSleepDisabled() == (expected ? .on : .off) {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        throw PowerError.stateDidNotApply(expected: expected)
    }

    private func runWithAdministratorPrivileges(_ shellScript: String) throws {
        let appleScript = "do shell script \(shellScript.appleScriptQuoted) with administrator privileges"
        _ = try CommandRunner.runChecked(Constants.osascript, ["-e", appleScript], timeout: nil)
    }
}

private enum PowerSource {
    case ac
    case battery
    case unknown
}

private struct BatteryState {
    let percentage: Int?
    let source: PowerSource

    var isOnBattery: Bool { source == .battery }

    var label: String {
        switch (source, percentage) {
        case (.battery, .some(let percentage)):
            return "Battery: \(percentage)%"
        case (.ac, .some(let percentage)):
            return "Power: AC (\(percentage)%)"
        case (.ac, .none):
            return "Power: AC"
        default:
            return "Power: Unknown"
        }
    }
}

private final class BatteryReader {
    func current() -> BatteryState {
        guard
            let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else {
            return BatteryState(percentage: nil, source: .unknown)
        }

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }

            let type = description[kIOPSTypeKey] as? String
            guard type == kIOPSInternalBatteryType else {
                continue
            }

            let current = description[kIOPSCurrentCapacityKey] as? Int
            let max = description[kIOPSMaxCapacityKey] as? Int
            let percentage = current.flatMap { currentValue in
                max.flatMap { maxValue in
                    maxValue > 0 ? Int(round((Double(currentValue) / Double(maxValue)) * 100)) : nil
                }
            }

            let powerState = description[kIOPSPowerSourceStateKey] as? String
            return BatteryState(
                percentage: percentage,
                source: powerState == kIOPSBatteryPowerValue ? .battery : .ac
            )
        }

        return BatteryState(percentage: nil, source: .unknown)
    }
}

private final class DisplayController: @unchecked Sendable {
    func sleepDisplays() {
        _ = try? CommandRunner.runChecked(Constants.pmset, ["displaysleepnow"], timeout: 5)
    }
}

private struct UserInputSnapshot {
    let idleTime: TimeInterval
    let lastActivityUptime: TimeInterval
}

private struct UserInputMonitor {
    func snapshot() -> UserInputSnapshot? {
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .null)
        guard idle.isFinite, idle >= 0 else {
            return nil
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        let boundedIdle = min(idle, uptime)
        return UserInputSnapshot(
            idleTime: boundedIdle,
            lastActivityUptime: max(0, uptime - boundedIdle)
        )
    }
}

private final class AIProcessReader: @unchecked Sendable {
    func runningAIProcesses() throws -> [AIProcess] {
        let result = try CommandRunner.runChecked(
            Constants.ps,
            ["-U", String(getuid()), "-o", "pid=,command="],
            timeout: 5
        )
        return AIProcessDetector.processes(in: result.stdout)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let power = PowerController()
    private let batteryReader = BatteryReader()
    private let displayController = DisplayController()
    private let userInputMonitor = UserInputMonitor()
    private let aiProcessReader = AIProcessReader()
    private let leaseStore = ManagedSessionStore(leaseURL: ManagedSessionStore.defaultLeaseURL)
    private let refreshQueue = DispatchQueue(label: "dev.blocks.ClamshellKeeper.refresh")
    private lazy var timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()
    private var busy = false
    private var powerTransitionInFlight = false
    private var observedSleepDisabled = PowerState.unknown
    private var activeLease: ManagedSessionLease?
    private var sessionWatchdog: SessionWatchdog?
    private var batterySafetyEnabled = true
    private var aiAutoOffEnabled = true
    private var sleepDisplaysOnStart = true
    private var selectedTimer = TimerChoice.threeHours
    private var autoOffTimer: Timer?
    private var autoOffDeadline: Date?
    private var refreshTimer: Timer?
    private var heartbeatTimer: Timer?
    private var offRetryTimer: Timer?
    private var offRetryAttempt = 0
    private var journalCleanupTimer: Timer?
    private var journalCleanupLeaseID: UUID?
    private var refreshInFlight = false
    private var queuedPowerRefresh = false
    private var queuedAIRefresh = false
    private var powerGeneration: UInt64 = 0
    private var privilegeHelperRefreshInFlight = false
    private var powerAccessInstallInFlight = false
    private var privilegeHelperStatus = PrivilegeHelperStatus.unknown
    private var privilegeHelperStatusCheckedAt: Date?
    private var lastAICheckAt: Date?
    private var aiHasSeenJob = false
    private var aiMissingSince: Date?
    private var aiLastProcessCount = 0
    private var aiProcessCheckFailed = false
    private var displaySleepNotBeforeUptime: TimeInterval?
    private var lastDisplaySleepActivityUptime: TimeInterval?
    private var displaySleepWorkItem: DispatchWorkItem?
    private var pendingTurnOffReason: String?
    private var desiredOffReason: String?
    private var terminationPending = false
    private var foreignManagedSession = false
    private var watchdogRestartCount = 0
    private var lastEventMessage: String?

    private let statusMenuItem = NSMenuItem(title: "Status: Checking...", action: nil, keyEquivalent: "")
    private let batteryMenuItem = NSMenuItem(title: "Battery: Checking...", action: nil, keyEquivalent: "")
    private let lastEventMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "Turn On", action: #selector(toggle), keyEquivalent: "")
    private let timerMenuItem = NSMenuItem(title: "Timer", action: nil, keyEquivalent: "")
    private let aiAutoOffMenuItem = NSMenuItem(title: "AI Auto-Off: On", action: #selector(toggleAIAutoOff), keyEquivalent: "")
    private let aiStatusMenuItem = NSMenuItem(title: "AI: Waiting", action: nil, keyEquivalent: "")
    private let sleepDisplaysMenuItem = NSMenuItem(title: "Sleep Display While On: On", action: #selector(toggleSleepDisplaysOnStart), keyEquivalent: "")
    private let setupMenuItem = NSMenuItem(title: "Install Limited Power Access...", action: #selector(installPrivileges), keyEquivalent: "")
    private let batterySafetyMenuItem = NSMenuItem(title: "Battery Safety: On", action: #selector(toggleBatterySafety), keyEquivalent: "")
    private let copyRecoveryCommandMenuItem = NSMenuItem(title: "Copy Recovery Command", action: #selector(copyRecoveryCommand), keyEquivalent: "")
    private let launchAtLoginMenuItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
    private let versionMenuItem = NSMenuItem(title: "Version", action: nil, keyEquivalent: "")

    private var isKeepAwakeOn: Bool {
        observedSleepDisabled == .on
    }

    private var ownsActiveSession: Bool {
        activeLease != nil && observedSleepDisabled == .on
    }

    private var hasManagedSession: Bool {
        activeLease != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        loadPreferences()
        configureStatusItem()
        buildMenu()
        recoverManagedSessionIfNeeded()
        refreshFromSystem(forcePower: true, forceAI: false)
        refreshPrivilegeHelperStatus(force: true)
        startRefreshTimer()
        startHeartbeatTimer()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hasManagedSession || powerTransitionInFlight else {
            return .terminateNow
        }

        guard !terminationPending else {
            return .terminateLater
        }

        terminationPending = true
        setActive(false, reason: "Quitting ClamshellKeeper. Managed keep-awake is off.")
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        heartbeatTimer?.invalidate()
        offRetryTimer?.invalidate()
        journalCleanupTimer?.invalidate()
        displaySleepWorkItem?.cancel()
    }

    private func configureStatusItem() {
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.setAccessibilityLabel(Constants.appName)
        statusItem.button?.setAccessibilityHelp("Shows and controls the managed clamshell keep-awake session.")
        statusItem.menu = menu
    }

    private func buildMenu() {
        menu.delegate = self
        statusMenuItem.isEnabled = false
        batteryMenuItem.isEnabled = false
        lastEventMenuItem.isEnabled = false
        aiStatusMenuItem.isEnabled = false
        versionMenuItem.isEnabled = false

        toggleMenuItem.target = self
        aiAutoOffMenuItem.target = self
        sleepDisplaysMenuItem.target = self
        setupMenuItem.target = self
        batterySafetyMenuItem.target = self
        copyRecoveryCommandMenuItem.target = self
        launchAtLoginMenuItem.target = self

        menu.addItem(statusMenuItem)
        menu.addItem(batteryMenuItem)
        menu.addItem(lastEventMenuItem)
        menu.addItem(.separator())
        menu.addItem(toggleMenuItem)

        let timerMenu = NSMenu()
        for choice in TimerChoice.allCases {
            let item = NSMenuItem(title: choice.title, action: #selector(selectTimer(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.storageValue
            timerMenu.addItem(item)
        }
        timerMenuItem.submenu = timerMenu
        menu.addItem(timerMenuItem)

        menu.addItem(aiAutoOffMenuItem)
        menu.addItem(aiStatusMenuItem)
        menu.addItem(sleepDisplaysMenuItem)
        menu.addItem(batterySafetyMenuItem)
        menu.addItem(.separator())
        menu.addItem(setupMenuItem)
        menu.addItem(copyRecoveryCommandMenuItem)
        menu.addItem(launchAtLoginMenuItem)
        menu.addItem(versionMenuItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))

        updateMenu()
    }

    @objc private func statusItemClicked() {
        refreshFromSystem(forcePower: true, forceAI: true)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshFromSystem(forcePower: true, forceAI: true)
        refreshPrivilegeHelperStatus(force: false)
    }

    @objc private func toggle() {
        guard !foreignManagedSession else { return }
        if hasManagedSession || isKeepAwakeOn {
            setActive(false, reason: nil)
        } else {
            beginActivation()
        }
    }

    @objc private func installPrivileges() {
        installPowerAccess(activateAfterInstall: false)
    }

    private func installPowerAccess(activateAfterInstall: Bool) {
        guard !powerAccessInstallInFlight else { return }
        powerAccessInstallInFlight = true
        updateMenu()
        let power = power
        runAsync {
            try power.installSudoersRule()
        } completion: { result in
            self.powerAccessInstallInFlight = false
            switch result {
            case .success:
                self.privilegeHelperStatus = .installed
                self.privilegeHelperStatusCheckedAt = Date()
                self.lastEventMessage = "Limited Power Access installed."
                if activateAfterInstall {
                    self.beginActivation()
                    return
                }
            case .failure(let error):
                self.refreshPrivilegeHelperStatus(force: true)
                self.showAlert(title: "Power Access setup failed", message: error.localizedDescription)
            }
            self.refreshFromSystem(forcePower: true, forceAI: false)
            self.updateMenu()
        }
    }

    private func beginActivation() {
        guard !busy, !hasManagedSession, !powerAccessInstallInFlight else { return }

        guard observedSleepDisabled == .off else {
            refreshFromSystem(forcePower: true, forceAI: false)
            showAlert(
                title: "Could not start a managed session",
                message: PowerError.activationRequiresConfirmedOff.localizedDescription
            )
            return
        }

        if let reason = activationSafetyBlockReason() {
            showAlert(title: "Could not start a managed session", message: reason)
            return
        }

        if privilegeHelperStatus == .unknown {
            busy = true
            updateMenu()
            let power = power
            runAsync {
                guard power.sudoersRuleInstalled() else {
                    throw PowerError.noninteractiveAccessRequired
                }
            } completion: { result in
                self.busy = false
                if case .success = result {
                    self.privilegeHelperStatus = .installed
                } else {
                    self.privilegeHelperStatus = .missing
                }
                self.privilegeHelperStatusCheckedAt = Date()
                self.beginActivation()
            }
            return
        }

        guard privilegeHelperStatus.isInstalled else {
            let alert = NSAlert()
            alert.messageText = "Install Limited Power Access?"
            alert.informativeText = "Managed sessions need noninteractive access to exactly two pmset commands so the timer, battery protection, and crash watchdog can always turn keep-awake off while you are away."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Install & Turn On")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                installPowerAccess(activateAfterInstall: true)
            }
            return
        }

        busy = true
        updateMenu()
        let power = power
        runAsync {
            guard power.sudoersRuleInstalled() else {
                throw PowerError.noninteractiveAccessRequired
            }
            guard power.readSleepDisabled() == .off else {
                throw PowerError.activationRequiresConfirmedOff
            }
        } completion: { result in
            self.busy = false
            switch result {
            case .success:
                if self.terminationPending {
                    self.setActive(false, reason: self.pendingTurnOffReason ?? "Quit requested before activation.")
                    return
                }
                self.setActive(true, reason: nil)
            case .failure(let error):
                if case PowerError.noninteractiveAccessRequired = error {
                    self.privilegeHelperStatus = .missing
                    self.privilegeHelperStatusCheckedAt = Date()
                    self.beginActivation()
                } else {
                    self.lastEventMessage = "Activation was cancelled before changing power state."
                    self.refreshFromSystem(forcePower: true, forceAI: false)
                    self.showAlert(title: "Could not start a managed session", message: error.localizedDescription)
                    self.updateMenu()
                }
            }
        }
    }

    @objc private func toggleBatterySafety() {
        batterySafetyEnabled.toggle()
        savePreferences()
        updateMenu()
        enforceBatterySafetyIfNeeded()
    }

    @objc private func toggleAIAutoOff() {
        aiAutoOffEnabled.toggle()
        resetAIAutoOffState()
        savePreferences()
        if aiAutoOffEnabled {
            refreshFromSystem(forcePower: false, forceAI: true)
        }
        updateMenu()
    }

    @objc private func toggleSleepDisplaysOnStart() {
        sleepDisplaysOnStart.toggle()
        savePreferences()
        if sleepDisplaysOnStart, ownsActiveSession {
            displaySleepNotBeforeUptime = ProcessInfo.processInfo.systemUptime + Constants.displayIdleResleepDelay
            lastDisplaySleepActivityUptime = nil
            sleepDisplaysAfterIdleInputIfNeeded()
        } else if !sleepDisplaysOnStart {
            displaySleepNotBeforeUptime = nil
            lastDisplaySleepActivityUptime = nil
            displaySleepWorkItem?.cancel()
            displaySleepWorkItem = nil
        }
        updateMenu()
    }

    @objc private func selectTimer(_ sender: NSMenuItem) {
        guard
            let represented = sender.representedObject as? String,
            let choice = TimerChoice.stored(represented)
        else {
            return
        }

        let previous = selectedTimer
        selectedTimer = choice
        do {
            try updateManagedSessionDeadlineIfNeeded()
            savePreferences()
            resetAutoOffTimer(preservingDeadline: true)
        } catch {
            selectedTimer = previous
            showAlert(title: "Could not update timer", message: error.localizedDescription)
        }
        updateMenu()
    }

    @objc private func copyRecoveryCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Constants.recoveryCommand, forType: .string)
        lastEventMessage = "Recovery command copied."
        updateMenu()
    }

    @objc private func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else {
            showAlert(title: "Launch at Login unavailable", message: "This feature requires macOS 13 or later.")
            return
        }

        runAsync {
            let service = SMAppService.mainApp
            switch service.status {
            case .enabled:
                try service.unregister()
            case .notRegistered:
                try service.register()
            case .requiresApproval:
                throw NSError(
                    domain: "ClamshellKeeper",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Launch at Login needs approval in System Settings."]
                )
            case .notFound:
                throw NSError(
                    domain: "ClamshellKeeper",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "The app must be launched from a stable installed location before Launch at Login can be enabled."]
                )
            @unknown default:
                throw NSError(
                    domain: "ClamshellKeeper",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Unknown Launch at Login status."]
                )
            }
        } completion: { result in
            if case .failure(let error) = result {
                self.showAlert(title: "Launch at Login failed", message: error.localizedDescription)
                if #available(macOS 13.0, *) {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
            self.updateMenu()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func setActive(_ enabled: Bool, reason: String?) {
        guard !busy else {
            if !enabled {
                pendingTurnOffReason = reason ?? pendingTurnOffReason ?? "Queued turn-off. Clamshell keep-awake will turn off when the current action finishes."
                desiredOffReason = pendingTurnOffReason
                updateMenu()
            }
            return
        }

        if enabled {
            do {
                try armManagedSession()
            } catch {
                showAlert(title: "Could not prepare managed session", message: error.localizedDescription)
                refreshPrivilegeHelperStatus(force: true)
                return
            }
        } else {
            desiredOffReason = reason ?? desiredOffReason ?? "Clamshell keep-awake is off."
            guard terminateRecordedActivationBeforeOff() else {
                updateMenu()
                return
            }
            markLeaseReleasing()
        }

        powerGeneration &+= 1
        busy = true
        powerTransitionInFlight = true
        updateMenu()

        let power = power
        let watchdog = sessionWatchdog
        runAsync {
            if enabled {
                guard let watchdog else {
                    throw SessionWatchdogError.didNotBecomeReady
                }
                try watchdog.activate()
            } else {
                try power.setSleepDisabled(false)
            }
        } completion: { result in
            self.busy = false
            self.powerTransitionInFlight = false
            switch result {
            case .success:
                if enabled {
                    self.observedSleepDisabled = .on
                    do {
                        try self.markLeaseActive()
                    } catch {
                        self.lastEventMessage = "Session journal failed; shutting down for safety."
                        self.setActive(false, reason: self.lastEventMessage)
                        return
                    }
                    self.resetAIAutoOffState()
                    self.resetAutoOffTimer(preservingDeadline: true)
                    if let batteryReason = self.batterySafetyTurnOffReason() {
                        self.setActive(false, reason: batteryReason)
                        return
                    }
                    self.refreshFromSystem(forcePower: false, forceAI: true)
                } else {
                    self.observedSleepDisabled = .off
                    guard self.clearOwnedSessionState() else {
                        self.updateMenu()
                        return
                    }
                    self.desiredOffReason = nil
                    self.offRetryAttempt = 0
                    self.offRetryTimer?.invalidate()
                    self.offRetryTimer = nil
                }

                if enabled, let pendingReason = self.pendingTurnOffReason {
                    self.pendingTurnOffReason = nil
                    self.setActive(false, reason: pendingReason)
                    return
                }
                if !enabled {
                    self.pendingTurnOffReason = nil
                }

                let body = reason ?? (enabled ? "Clamshell keep-awake is on." : "Clamshell keep-awake is off.")
                self.lastEventMessage = body
                self.showNotification(title: Constants.appName, body: body)
                self.updateMenu()
                self.scheduleStateSync()
                if enabled {
                    self.displaySleepNotBeforeUptime = ProcessInfo.processInfo.systemUptime + Constants.displayIdleResleepDelay
                    self.lastDisplaySleepActivityUptime = nil
                    self.sleepDisplaysAfterIdleInputIfNeeded()
                }

                if !enabled, self.terminationPending {
                    self.terminationPending = false
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            case .failure(let error):
                if enabled {
                    if case SessionWatchdogError.activationBaselineNotOff = error {
                        self.abandonArmedSessionPreservingPower()
                        self.lastEventMessage = "Activation cancelled because SleepDisabled was no longer Off."
                        self.refreshFromSystem(forcePower: true, forceAI: false)
                        self.showAlert(title: "External power state preserved", message: error.localizedDescription)
                        self.updateMenu()
                        return
                    }

                    self.refreshPrivilegeHelperStatus(force: true)
                    self.lastEventMessage = "Activation failed; recovery is retrying Off."
                    self.desiredOffReason = self.lastEventMessage
                    self.markLeaseReleasing()
                    self.setActive(false, reason: self.lastEventMessage)
                    self.showAlert(title: "Could not turn on", message: error.localizedDescription)
                } else {
                    self.refreshPrivilegeHelperStatus(force: true)
                    self.lastEventMessage = "Automatic Off failed; retrying safely."
                    if self.hasManagedSession {
                        self.scheduleOffRetry()
                    }

                    if reason == nil || self.terminationPending {
                        self.showAlert(
                            title: "Could not turn off",
                            message: "\(error.localizedDescription)\n\nClamshellKeeper will keep retrying. Recovery command:\n\(Constants.recoveryCommand)"
                        )
                    }

                    if self.terminationPending {
                        self.terminationPending = false
                        NSApp.reply(toApplicationShouldTerminate: false)
                    }
                }
                self.refreshFromSystem(forcePower: true, forceAI: false)
                self.updateMenu()
            }
        }
    }

    private func activationSafetyBlockReason() -> String? {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return "The Mac is already under serious thermal pressure. Let it cool down before disabling clamshell sleep."
        case .nominal, .fair:
            break
        @unknown default:
            break
        }

        guard batterySafetyEnabled else { return nil }
        let battery = batteryReader.current()
        switch battery.source {
        case .unknown:
            return "The power source could not be verified. Connect power or turn Battery Safety off explicitly before starting."
        case .battery:
            guard let percentage = battery.percentage else {
                return "The battery level could not be verified."
            }
            if percentage <= Constants.batteryFloor {
                return "Battery is at \(percentage)%. Charge above \(Constants.batteryFloor)% before starting."
            }
        case .ac:
            break
        }
        return nil
    }

    private func armManagedSession() throws {
        guard power.readSleepDisabled() == .off else {
            throw PowerError.activationRequiresConfirmedOff
        }

        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        guard let ownerProcessStartToken = ProcessIdentity.startToken(pid: getpid()) else {
            throw PowerError.processIdentityUnavailable
        }
        let deadline = SessionTimer.deadline(for: selectedTimer, now: now)
        let deadlineUptime = selectedTimer.interval.map { uptime + $0 }
        let lease = ManagedSessionLease(
            ownerPID: getpid(),
            ownerProcessStartToken: ownerProcessStartToken,
            bootSessionID: SystemBootIdentifier.current(),
            phase: .arming,
            createdAt: now,
            createdAtUptime: uptime,
            phaseChangedAtUptime: uptime,
            baselineWasConfirmedOff: true,
            deadline: deadline,
            deadlineUptime: deadlineUptime,
            heartbeatUptime: uptime
        )

        try leaseStore.create(lease)
        do {
            let watchdog = try makeSessionWatchdog(for: lease)
            activeLease = lease
            autoOffDeadline = deadline
            sessionWatchdog = watchdog
            watchdogRestartCount = 0
        } catch {
            try? leaseStore.remove(matching: lease.id)
            throw error
        }
    }

    private func markLeaseActive() throws {
        guard
            let expected = activeLease,
            let lease = try leaseStore.load(),
            lease.id == expected.id,
            lease.phase == .active
        else {
            throw LeaseStoreError.leaseChanged
        }
        activeLease = lease
        autoOffDeadline = lease.deadline
    }

    private func markLeaseReleasing() {
        guard let expected = activeLease else { return }
        do {
            activeLease = try leaseStore.mutateIfCurrent(matching: expected) { lease in
                let uptime = ProcessInfo.processInfo.systemUptime
                if lease.phase != .releasing, lease.phase != .released {
                    lease.transition(to: .releasing, atUptime: uptime)
                }
                lease.heartbeatUptime = uptime
            }
        } catch {
            lastEventMessage = "Session journal update failed; Off recovery remains armed."
        }
    }

    private func terminateRecordedActivationBeforeOff() -> Bool {
        guard let expected = activeLease else { return true }
        do {
            guard let persisted = try leaseStore.load(), persisted.id == expected.id else {
                observedSleepDisabled = .off
                _ = clearOwnedSessionState()
                return false
            }
            if persisted.phase == .released {
                activeLease = persisted
                observedSleepDisabled = .off
                _ = clearOwnedSessionState()
                return false
            }
            activeLease = persisted

            guard let processGroupID = persisted.activationProcessGroupID else {
                return true
            }

            let terminated: Bool
            if persisted.bootSessionID == SystemBootIdentifier.current() {
                terminated = ProcessGroupCommandRunner.terminateAndWait(
                    processGroupID: processGroupID,
                    expectedStartToken: persisted.activationProcessStartToken
                )
            } else {
                terminated = true
            }
            guard terminated else {
                lastEventMessage = "Activation process group is still stopping; Off will retry."
                scheduleOffRetry()
                return false
            }

            activeLease = try leaseStore.mutateIfCurrent(
                matching: persisted,
                allowActivationProcessGroupChange: true
            ) { lease in
                lease.activationProcessGroupID = nil
                lease.activationProcessStartToken = nil
            }
            return true
        } catch {
            lastEventMessage = "Activation process cleanup could not be journaled; Off recovery remains armed."
            scheduleOffRetry()
            return false
        }
    }

    private func updateManagedSessionDeadlineIfNeeded() throws {
        guard let expected = activeLease else { return }
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        activeLease = try leaseStore.mutateIfCurrent(matching: expected) { lease in
            lease.deadline = SessionTimer.deadline(for: selectedTimer, now: now)
            lease.deadlineUptime = selectedTimer.interval.map { uptime + $0 }
            lease.heartbeatUptime = uptime
        }
        autoOffDeadline = activeLease?.deadline
    }

    private func recoverManagedSessionIfNeeded() {
        do {
            guard let lease = try leaseStore.load() else { return }
            if lease.phase == .released {
                try leaseStore.remove(matching: lease.id)
                return
            }

            let currentBoot = SystemBootIdentifier.current()
            let ownerIsAnotherLiveProcess = lease.ownerPID != getpid()
                && lease.bootSessionID == currentBoot
                && ProcessIdentity.isAlive(
                    pid: lease.ownerPID,
                    expectedStartToken: lease.ownerProcessStartToken
                )

            if ownerIsAnotherLiveProcess {
                foreignManagedSession = true
                lastEventMessage = "Another ClamshellKeeper instance owns the managed session."
                return
            }

            // Preserve the stale owner's immutable identity. A second guardian
            // validates the same lease before READY, so the old guardian is
            // never invalidated during recovery handoff.
            activeLease = lease
            autoOffDeadline = lease.deadline
            do {
                sessionWatchdog = try makeSessionWatchdog(for: lease)
                lastEventMessage = "Recovered an interrupted session; turning it off."
            } catch {
                lastEventMessage = "Recovery guardian could not start; direct Off recovery is running."
            }
            setActive(false, reason: lastEventMessage)
        } catch {
            showAlert(
                title: "Managed session recovery needs attention",
                message: "\(error.localizedDescription)\n\nDo not start a new session until this is resolved. Recovery command:\n\(Constants.recoveryCommand)"
            )
        }
    }

    private func makeSessionWatchdog(for lease: ManagedSessionLease) throws -> SessionWatchdog {
        let leaseID = lease.id
        return try SessionWatchdog(
            lease: lease,
            leaseURL: leaseStore.leaseURL
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.watchdogExitedUnexpectedly(for: leaseID)
            }
        }
    }

    private func watchdogExitedUnexpectedly(for leaseID: UUID) {
        guard let lease = activeLease, lease.id == leaseID else { return }
        sessionWatchdog = nil

        do {
            guard let persisted = try leaseStore.load() else {
                observedSleepDisabled = .off
                _ = clearOwnedSessionState()
                lastEventMessage = "Watchdog completed an emergency Off."
                updateMenu()
                return
            }
            guard persisted.id == leaseID else {
                observedSleepDisabled = .unknown
                _ = clearOwnedSessionState()
                lastEventMessage = "Managed session ownership changed; controls are rechecking power state."
                refreshFromSystem(forcePower: true, forceAI: false)
                updateMenu()
                return
            }
            if persisted.phase == .released {
                observedSleepDisabled = .off
                _ = clearOwnedSessionState()
                lastEventMessage = "Watchdog completed an emergency Off."
                updateMenu()
                return
            }
            activeLease = persisted
        } catch {
            setActive(false, reason: "Watchdog state became unreadable. Shutting down for safety.")
            return
        }

        if busy {
            setActive(false, reason: "Watchdog exited during a power transition. Shutting down for safety.")
            return
        }

        watchdogRestartCount += 1
        guard watchdogRestartCount <= 1 else {
            setActive(false, reason: "Watchdog could not remain active. Shutting down for safety.")
            return
        }

        do {
            guard let restartLease = activeLease else { return }
            sessionWatchdog = try makeSessionWatchdog(for: restartLease)
            lastEventMessage = "Watchdog restarted after an unexpected exit."
            updateMenu()
        } catch {
            setActive(false, reason: "Watchdog restart failed. Shutting down for safety.")
        }
    }

    private func scheduleOffRetry() {
        guard hasManagedSession, offRetryTimer == nil else { return }
        let delay = Constants.offRetryDelays[min(offRetryAttempt, Constants.offRetryDelays.count - 1)]
        offRetryAttempt += 1
        let timer = Timer(
            timeInterval: delay,
            target: self,
            selector: #selector(offRetryTimerFired),
            userInfo: nil,
            repeats: false
        )
        RunLoop.main.add(timer, forMode: .common)
        offRetryTimer = timer
    }

    @objc private func offRetryTimerFired() {
        offRetryTimer?.invalidate()
        offRetryTimer = nil

        guard let localLease = activeLease else { return }
        do {
            guard
                let current = try leaseStore.load(),
                current.id == localLease.id,
                current.phase != .released
            else {
                observedSleepDisabled = .off
                _ = clearOwnedSessionState()
                updateMenu()
                return
            }
        } catch {
            // The owned lease may still be active. Off remains the safe
            // action when its journal cannot be inspected.
        }
        setActive(false, reason: desiredOffReason ?? "Retrying automatic Off.")
    }

    private func startRefreshTimer() {
        let timer = Timer(
            timeInterval: Constants.refreshInterval,
            target: self,
            selector: #selector(refreshTimerFired),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    @objc private func refreshTimerFired() {
        refreshForeignManagedSessionStatus()
        enforceBatterySafetyIfNeeded()
        refreshFromSystem(forcePower: false, forceAI: false)
        sleepDisplaysAfterIdleInputIfNeeded()
    }

    private func refreshForeignManagedSessionStatus() {
        guard foreignManagedSession else { return }
        do {
            let lease = try leaseStore.load()
            if lease?.phase == .released {
                try leaseStore.remove(matching: lease!.id)
            }
            if lease == nil || lease?.phase == .released {
                foreignManagedSession = false
                lastEventMessage = "The other managed session ended."
            }
        } catch {
            // Keep controls disabled until the journal can be read safely.
        }
    }

    private func startHeartbeatTimer() {
        let timer = Timer(
            timeInterval: Constants.heartbeatInterval,
            target: self,
            selector: #selector(heartbeatTimerFired),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    @objc private func heartbeatTimerFired() {
        guard let lease = activeLease, lease.phase != .releasing, lease.phase != .released else { return }
        guard sessionWatchdog?.isRunning == true else {
            watchdogExitedUnexpectedly(for: lease.id)
            return
        }

        watchdogRestartCount = 0
        do {
            activeLease = try leaseStore.mutateIfCurrent(matching: lease) { current in
                guard current.phase != .releasing, current.phase != .released else {
                    throw LeaseStoreError.leaseChanged
                }
                current.heartbeatUptime = ProcessInfo.processInfo.systemUptime
            }
        } catch {
            setActive(false, reason: "Session heartbeat could not be saved. Shutting down for safety.")
        }
    }

    private func scheduleStateSync() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.refreshFromSystem(forcePower: true, forceAI: false)
        }
    }

    private func refreshFromSystem(forcePower: Bool, forceAI: Bool) {
        if busy {
            queuedPowerRefresh = queuedPowerRefresh || forcePower
            queuedAIRefresh = queuedAIRefresh || forceAI
            return
        }

        guard !refreshInFlight else {
            queuedPowerRefresh = queuedPowerRefresh || forcePower
            queuedAIRefresh = queuedAIRefresh || forceAI
            return
        }

        // Always observe the cheap power state so external changes do not leave
        // the menu bar stale indefinitely.
        let shouldReadPower = true
        let shouldReadAI = shouldCheckAI(force: forceAI)
        let generation = powerGeneration
        let power = power
        let aiProcessReader = aiProcessReader
        let completion: @MainActor @Sendable (RefreshSnapshot) -> Void = { [weak self] snapshot in
            guard let self else { return }
            self.refreshInFlight = false
            self.applyRefreshSnapshot(snapshot)

            let pendingPower = self.queuedPowerRefresh
            let pendingAI = self.queuedAIRefresh
            self.queuedPowerRefresh = false
            self.queuedAIRefresh = false
            if pendingPower || pendingAI {
                self.refreshFromSystem(forcePower: pendingPower, forceAI: pendingAI)
            }
        }

        refreshInFlight = true
        refreshQueue.async { [power, aiProcessReader, completion] in
            let powerState = shouldReadPower ? power.readSleepDisabled() : nil
            var aiProcessCount: Int?
            var aiProcessCheckFailed = false
            if shouldReadAI {
                do {
                    aiProcessCount = try aiProcessReader.runningAIProcesses().count
                } catch {
                    aiProcessCheckFailed = true
                }
            }

            let snapshot = RefreshSnapshot(
                powerState: powerState,
                powerGeneration: generation,
                aiProcessCount: aiProcessCount,
                aiProcessCheckFailed: aiProcessCheckFailed
            )

            DispatchQueue.main.async {
                completion(snapshot)
            }
        }
    }

    private func shouldCheckAI(force: Bool) -> Bool {
        guard ownsActiveSession, aiAutoOffEnabled, !busy else {
            return false
        }

        let now = Date()
        if force || lastAICheckAt == nil {
            lastAICheckAt = now
            return true
        }

        guard let lastAICheckAt else {
            return true
        }

        if now.timeIntervalSince(lastAICheckAt) >= Constants.aiPollInterval {
            self.lastAICheckAt = now
            return true
        }

        return false
    }

    private func applyRefreshSnapshot(_ snapshot: RefreshSnapshot) {
        if let powerState = snapshot.powerState, snapshot.powerGeneration == powerGeneration {
            applyObservedPowerState(powerState)
        }

        let aiAction: AIAutoOffAction
        if snapshot.powerGeneration == powerGeneration {
            aiAction = evaluateAIAutoOff(
                processCount: snapshot.aiProcessCount,
                checkFailed: snapshot.aiProcessCheckFailed
            )
        } else {
            aiAction = .none
        }

        switch aiAction {
        case .none:
            enforceBatterySafetyIfNeeded()
            updateMenu()
        case .turnOff(let reason):
            setActive(false, reason: reason)
        }
    }

    private func applyObservedPowerState(_ state: PowerState) {
        observedSleepDisabled = state

        switch state {
        case .on:
            if hasManagedSession {
                resetAutoOffTimerIfNeeded()
            } else {
                invalidateAutoOffTimer()
                resetAIAutoOffState()
            }
        case .off:
            _ = clearOwnedSessionState()
        case .unknown:
            break
        }
    }

    private func resetAutoOffTimer(preservingDeadline: Bool) {
        autoOffTimer?.invalidate()
        autoOffTimer = nil

        guard ownsActiveSession else {
            if !hasManagedSession {
                autoOffDeadline = nil
            }
            return
        }

        if !preservingDeadline {
            try? updateManagedSessionDeadlineIfNeeded()
        }

        guard let deadline = activeLease?.deadline else {
            autoOffDeadline = nil
            return
        }

        autoOffDeadline = deadline
        let remaining = SessionTimer.remaining(until: deadline, now: Date())
        let timer = Timer(
            timeInterval: max(0.1, remaining),
            target: self,
            selector: #selector(autoOffTimerFired),
            userInfo: nil,
            repeats: false
        )
        RunLoop.main.add(timer, forMode: .common)
        autoOffTimer = timer
    }

    @objc private func autoOffTimerFired() {
        autoOffTimer?.invalidate()
        autoOffTimer = nil
        setActive(false, reason: "Timer ended. Clamshell keep-awake is off.")
    }

    private func resetAutoOffTimerIfNeeded() {
        guard autoOffTimer == nil else {
            return
        }

        resetAutoOffTimer(preservingDeadline: true)
    }

    private func invalidateAutoOffTimer() {
        autoOffTimer?.invalidate()
        autoOffTimer = nil
        autoOffDeadline = nil
    }

    @discardableResult
    private func clearOwnedSessionState() -> Bool {
        let watchdog = sessionWatchdog
        watchdog?.prepareForExpectedExit()
        var tombstonePersisted = true
        let leaseID = activeLease?.id

        if let lease = activeLease {
            do {
                _ = try leaseStore.mutateIfCurrent(matching: lease) { current in
                    guard current.activationProcessGroupID == nil else {
                        throw LeaseStoreError.leaseChanged
                    }
                    current.transition(to: .released, atUptime: ProcessInfo.processInfo.systemUptime)
                    current.heartbeatUptime = ProcessInfo.processInfo.systemUptime
                }
            } catch {
                tombstonePersisted = false
                lastEventMessage = "Keep-awake is Off, but the released session marker could not be saved yet."
                scheduleJournalCleanup(for: lease.id)
            }
        }

        teardownPowerRuntime()

        guard tombstonePersisted else {
            return false
        }

        let watchdogExited = watchdog?.cancelAndWait() ?? true
        if watchdogExited {
            sessionWatchdog = nil
        } else if let leaseID {
            scheduleJournalCleanup(for: leaseID)
        }

        if watchdogExited, let leaseID {
            do {
                try leaseStore.remove(matching: leaseID)
            } catch {
                lastEventMessage = "Keep-awake is Off, but the released session journal still needs cleanup."
                scheduleJournalCleanup(for: leaseID)
            }
        }

        activeLease = nil
        watchdogRestartCount = 0
        return true
    }

    private func teardownPowerRuntime() {
        offRetryTimer?.invalidate()
        offRetryTimer = nil
        offRetryAttempt = 0
        invalidateAutoOffTimer()
        resetAIAutoOffState()
        displaySleepNotBeforeUptime = nil
        lastDisplaySleepActivityUptime = nil
        displaySleepWorkItem?.cancel()
        displaySleepWorkItem = nil
    }

    private func abandonArmedSessionPreservingPower() {
        // This path is used only when the watchdog rejected activation before
        // issuing On. A tombstone/cancel must never turn an external On off.
        _ = clearOwnedSessionState()
        desiredOffReason = nil
        pendingTurnOffReason = nil

        if terminationPending {
            terminationPending = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    private func scheduleJournalCleanup(for leaseID: UUID) {
        journalCleanupLeaseID = leaseID
        guard journalCleanupTimer == nil else { return }

        let timer = Timer(
            timeInterval: 5,
            target: self,
            selector: #selector(journalCleanupTimerFired),
            userInfo: nil,
            repeats: false
        )
        RunLoop.main.add(timer, forMode: .common)
        journalCleanupTimer = timer
    }

    @objc private func journalCleanupTimerFired() {
        journalCleanupTimer?.invalidate()
        journalCleanupTimer = nil
        guard let leaseID = journalCleanupLeaseID else { return }

        do {
            if activeLease?.id == leaseID, !terminateRecordedActivationBeforeOff() {
                scheduleJournalCleanup(for: leaseID)
                return
            }
            if let lease = try leaseStore.load(), lease.id == leaseID {
                _ = try leaseStore.mutateIfCurrent(matching: lease) { current in
                    guard current.activationProcessGroupID == nil else {
                        throw LeaseStoreError.leaseChanged
                    }
                    current.transition(to: .released, atUptime: ProcessInfo.processInfo.systemUptime)
                    current.heartbeatUptime = ProcessInfo.processInfo.systemUptime
                }
            }

            sessionWatchdog?.prepareForExpectedExit()
            guard sessionWatchdog?.cancelAndWait() ?? true else {
                scheduleJournalCleanup(for: leaseID)
                return
            }
            sessionWatchdog = nil
            try leaseStore.remove(matching: leaseID)
            if activeLease?.id == leaseID {
                activeLease = nil
            }
            journalCleanupLeaseID = nil
            watchdogRestartCount = 0

            if terminationPending {
                terminationPending = false
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        } catch {
            scheduleJournalCleanup(for: leaseID)
        }
    }

    private func sleepDisplaysAfterIdleInputIfNeeded() {
        guard ownsActiveSession, sleepDisplaysOnStart, !busy else {
            return
        }

        let currentUptime = ProcessInfo.processInfo.systemUptime
        if let notBefore = displaySleepNotBeforeUptime, currentUptime < notBefore {
            return
        }

        guard let input = userInputMonitor.snapshot() else {
            return
        }

        if input.idleTime < Constants.displayIdleResleepDelay {
            return
        }

        if
            let previous = lastDisplaySleepActivityUptime,
            abs(previous - input.lastActivityUptime) < Constants.displayActivityTimestampTolerance
        {
            return
        }

        sleepDisplaysNow(lastActivityUptime: input.lastActivityUptime)
    }

    private func sleepDisplaysNow(lastActivityUptime: TimeInterval? = nil) {
        lastDisplaySleepActivityUptime = lastActivityUptime ?? userInputMonitor.snapshot()?.lastActivityUptime

        displaySleepWorkItem?.cancel()
        let displayController = displayController
        let workItem = DispatchWorkItem {
            displayController.sleepDisplays()
        }
        displaySleepWorkItem = workItem
        DispatchQueue.global(qos: .utility).async(execute: workItem)
    }

    private func enforceBatterySafetyIfNeeded() {
        guard let reason = batterySafetyTurnOffReason() else { return }
        setActive(false, reason: reason)
    }

    private func batterySafetyTurnOffReason() -> String? {
        guard ownsActiveSession else { return nil }

        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return "Thermal pressure is high. Clamshell keep-awake is off."
        case .nominal, .fair:
            break
        @unknown default:
            break
        }

        guard batterySafetyEnabled else { return nil }
        let battery = batteryReader.current()
        switch battery.source {
        case .unknown:
            return "Power source could not be verified. Clamshell keep-awake is off."
        case .ac:
            return nil
        case .battery:
            guard let percentage = battery.percentage else {
                return "Battery level could not be verified. Clamshell keep-awake is off."
            }
            guard percentage <= Constants.batteryFloor else { return nil }
            return "Battery reached \(percentage)%. Clamshell keep-awake is off."
        }
    }

    private func evaluateAIAutoOff(processCount: Int?, checkFailed: Bool) -> AIAutoOffAction {
        guard ownsActiveSession, aiAutoOffEnabled, !busy else {
            return .none
        }

        if checkFailed {
            aiProcessCheckFailed = true
            aiMissingSince = nil
            return .none
        }

        guard let processCount else {
            return .none
        }

        aiProcessCheckFailed = false
        aiLastProcessCount = processCount

        if processCount > 0 {
            aiHasSeenJob = true
            aiMissingSince = nil
            return .none
        }

        guard aiHasSeenJob else {
            aiMissingSince = nil
            return .none
        }

        let now = Date()
        if aiMissingSince == nil {
            aiMissingSince = now
            return .none
        }

        guard let missingSince = aiMissingSince else {
            return .none
        }

        if now.timeIntervalSince(missingSince) >= Constants.aiAutoOffGrace {
            return .turnOff("AI jobs finished. Clamshell keep-awake is off.")
        }

        return .none
    }

    private func resetAIAutoOffState() {
        aiHasSeenJob = false
        aiMissingSince = nil
        aiLastProcessCount = 0
        aiProcessCheckFailed = false
        lastAICheckAt = nil
    }

    private func aiStatusTitle() -> String {
        guard aiAutoOffEnabled else {
            return "AI: Auto-Off Disabled"
        }

        guard ownsActiveSession else {
            if observedSleepDisabled == .on {
                return "AI: External Session"
            }
            return "AI: Waiting for On"
        }

        if aiProcessCheckFailed {
            return "AI: Check Failed"
        }

        if aiLastProcessCount > 0 {
            return "AI: Running (\(aiLastProcessCount))"
        }

        if aiHasSeenJob, let missingSince = aiMissingSince {
            let remaining = max(0, Constants.aiAutoOffGrace - Date().timeIntervalSince(missingSince))
            let minutes = max(1, Int(ceil(remaining / 60)))
            return "AI: Finishing in \(minutes)m"
        }

        return "AI: Waiting"
    }

    private func autoOffTimeTitle() -> String? {
        guard ownsActiveSession, let autoOffDeadline else {
            return nil
        }

        return timeFormatter.string(from: autoOffDeadline)
    }

    private func statusTitle() -> String {
        switch observedSleepDisabled {
        case .on:
            if hasManagedSession, let offTime = autoOffTimeTitle() {
                return "Status: On - Off at \(offTime)"
            }
            return hasManagedSession ? "Status: On" : "Status: On (External)"
        case .off:
            return "Status: Off"
        case .unknown:
            return "Status: Checking..."
        }
    }

    /// The icon carries the on/off state; text is only added for the auto-off time.
    private func buttonTitle() -> String {
        if observedSleepDisabled == .on, hasManagedSession, let offTime = autoOffTimeTitle() {
            return offTime
        }
        return ""
    }

    private func statusToolTip() -> String {
        switch observedSleepDisabled {
        case .on:
            if hasManagedSession, let offTime = autoOffTimeTitle() {
                return "Clamshell keep-awake is on until \(offTime)"
            }
            return hasManagedSession ? "Clamshell keep-awake is on" : "SleepDisabled is on outside ClamshellKeeper"
        case .off:
            return "Clamshell keep-awake is off"
        case .unknown:
            return "Checking clamshell keep-awake state"
        }
    }

    private func updateMenu() {
        let battery = batteryReader.current()
        statusItem.button?.image = isKeepAwakeOn ? MenuBarIcon.on : MenuBarIcon.off
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.title = buttonTitle()
        statusItem.button?.appearsDisabled = observedSleepDisabled == .unknown
        statusItem.button?.toolTip = statusToolTip()
        statusItem.button?.setAccessibilityValue(statusTitle())

        statusMenuItem.title = statusTitle()
        batteryMenuItem.title = battery.label
        lastEventMenuItem.title = lastEventMessage.map { "Last: \($0)" } ?? ""
        lastEventMenuItem.isHidden = lastEventMessage == nil
        toggleMenuItem.title = busy ? "Working..." : ((hasManagedSession || isKeepAwakeOn) ? "Turn Off" : "Turn On")
        let powerStateAllowsToggle = observedSleepDisabled != .unknown || hasManagedSession
        toggleMenuItem.isEnabled = !busy
            && !foreignManagedSession
            && !powerAccessInstallInFlight
            && powerStateAllowsToggle
        toggleMenuItem.state = isKeepAwakeOn ? .on : .off

        setupMenuItem.title = privilegeHelperStatus.menuTitle
        setupMenuItem.isEnabled = !privilegeHelperStatus.isInstalled
            && !privilegeHelperRefreshInFlight
            && !powerAccessInstallInFlight

        timerMenuItem.title = "Timer: \(selectedTimer.title)"
        timerMenuItem.isEnabled = !busy
        if let offTime = autoOffTimeTitle() {
            timerMenuItem.title += " (Off at \(offTime))"
        }
        aiAutoOffMenuItem.title = "AI Auto-Off: \(aiAutoOffEnabled ? "On" : "Off")"
        aiAutoOffMenuItem.state = aiAutoOffEnabled ? .on : .off
        aiStatusMenuItem.title = aiStatusTitle()
        sleepDisplaysMenuItem.title = "Sleep Display While On: \(sleepDisplaysOnStart ? "On" : "Off")"
        sleepDisplaysMenuItem.state = sleepDisplaysOnStart ? .on : .off
        batterySafetyMenuItem.title = "Battery Safety: \(batterySafetyEnabled ? "On" : "Off")"
        batterySafetyMenuItem.state = batterySafetyEnabled ? .on : .off

        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            launchAtLoginMenuItem.state = status == .enabled ? .on : .off
            switch status {
            case .requiresApproval:
                launchAtLoginMenuItem.title = "Launch at Login: Needs Approval..."
            case .notFound:
                launchAtLoginMenuItem.title = "Launch at Login: Unavailable"
                launchAtLoginMenuItem.isEnabled = false
            default:
                launchAtLoginMenuItem.title = "Launch at Login"
                launchAtLoginMenuItem.isEnabled = true
            }
        } else {
            launchAtLoginMenuItem.isEnabled = false
        }

        if let timerMenu = timerMenuItem.submenu {
            for item in timerMenu.items {
                item.state = item.representedObject as? String == selectedTimer.storageValue ? .on : .off
            }
        }

        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "Development"
        let build = info?["CFBundleVersion"] as? String
        let commit = info?["ClamshellKeeperGitCommit"] as? String
        versionMenuItem.title = [
            "Version \(version)",
            build.map { "(\($0))" },
            commit
        ].compactMap { $0 }.joined(separator: " ")
    }

    private func refreshPrivilegeHelperStatus(force: Bool) {
        if privilegeHelperRefreshInFlight {
            return
        }

        if !force, let checkedAt = privilegeHelperStatusCheckedAt {
            let isFresh = Date().timeIntervalSince(checkedAt) < Constants.privilegeHelperStatusTTL
            if isFresh {
                return
            }
        }

        privilegeHelperRefreshInFlight = true
        updateMenu()

        let power = power
        let completion: @MainActor @Sendable (Bool) -> Void = { [weak self] installed in
            guard let self else { return }
            self.privilegeHelperRefreshInFlight = false
            self.privilegeHelperStatus = installed ? .installed : .missing
            self.privilegeHelperStatusCheckedAt = Date()
            self.updateMenu()
        }
        DispatchQueue.global(qos: .utility).async { [power, completion] in
            let installed = power.sudoersRuleInstalled()

            DispatchQueue.main.async {
                completion(installed)
            }
        }
    }

    private func loadPreferences() {
        let defaults = UserDefaults.standard
        // Ownership is now proven by the durable lease, never by the legacy
        // Boolean that could outlive a process or be mistaken after a crash.
        defaults.removeObject(forKey: "sessionOwned")
        if let storedTimer = defaults.string(forKey: DefaultsKey.selectedTimer), let timer = TimerChoice.stored(storedTimer) {
            selectedTimer = timer
        }

        if defaults.object(forKey: DefaultsKey.batterySafetyEnabled) != nil {
            batterySafetyEnabled = defaults.bool(forKey: DefaultsKey.batterySafetyEnabled)
        }

        if defaults.object(forKey: DefaultsKey.aiAutoOffEnabled) != nil {
            aiAutoOffEnabled = defaults.bool(forKey: DefaultsKey.aiAutoOffEnabled)
        }

        if defaults.object(forKey: DefaultsKey.sleepDisplaysOnStart) != nil {
            sleepDisplaysOnStart = defaults.bool(forKey: DefaultsKey.sleepDisplaysOnStart)
        }

    }

    private func savePreferences() {
        let defaults = UserDefaults.standard
        defaults.set(selectedTimer.storageValue, forKey: DefaultsKey.selectedTimer)
        defaults.set(batterySafetyEnabled, forKey: DefaultsKey.batterySafetyEnabled)
        defaults.set(aiAutoOffEnabled, forKey: DefaultsKey.aiAutoOffEnabled)
        defaults.set(sleepDisplaysOnStart, forKey: DefaultsKey.sleepDisplaysOnStart)
    }

    private func runAsync(
        _ work: @escaping @Sendable () throws -> Void,
        completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<Void, Error>
            do {
                try work()
                result = .success(())
            } catch {
                result = .failure(error)
            }

            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private func showNotification(title: String, body: String) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                Self.deliverNotification(title: title, body: body)
            case .notDetermined:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted {
                        Self.deliverNotification(title: title, body: body)
                    }
                }
            case .denied:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated private static func deliverNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
