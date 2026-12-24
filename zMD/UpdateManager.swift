import SwiftUI
import AppKit
import Security

/// Update wizard stage. Drives the single update sheet end-to-end so the user sees one
/// dialog whose contents change as the install progresses, instead of a stack of separate
/// confirmation/error/relaunch alerts (each of which the user previously had to click through,
/// and could double-click into multiple installs).
enum UpdateStage: Equatable {
    case idle               // showing release notes + "Update Now" / "Later"
    case downloading        // progress spinner; button hidden
    case installing         // verifying signature, mounting DMG, copying to /Applications
    case ready              // installed; "Relaunch" / "Later"
    case failed(String)     // error message; "Close" only
}

class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    @Published var isChecking = false
    @Published var showingUpdateAlert = false
    @Published var latestVersion: String = ""
    @Published var releaseNotes: String = ""
    @Published var downloadURL: URL?
    @Published var stage: UpdateStage = .idle

    private let lastCheckKey = DefaultsKeys.lastUpdateCheckDate
    private let checkIntervalHours: Double = Timing.updateCheckIntervalHours
    private let defaults: UserDefaults
    private let fetcher: BoundedFetcher
    private let releaseURL: URL

    /// The arguments exist for the tests, which use their own preferences and an in-process server.
    init(defaults: UserDefaults = .standard,
         fetcher: BoundedFetcher = BoundedFetcher(maxBytes: ReleaseInfo.maxResponseBytes, timeout: 30),
         releaseURL: URL = URL(string: "https://api.github.com/repos/umzcio/zMD/releases/latest")!) {
        self.defaults = defaults
        self.fetcher = fetcher
        self.releaseURL = releaseURL
    }

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// Auto-check on launch (silent, once per 24h). The time is recorded once the server has
    /// answered; a network failure leaves it alone, so the next launch tries again.
    func checkOnLaunchIfNeeded() {
        let lastCheck = defaults.double(forKey: lastCheckKey)
        let now = Date().timeIntervalSince1970
        let hoursSinceLastCheck = (now - lastCheck) / 3600

        if lastCheck == 0 || hoursSinceLastCheck >= checkIntervalHours {
            checkForUpdates(silent: true)
        }
    }

    func checkForUpdates(silent: Bool = false) {
        guard !isChecking else { return }
        isChecking = true

        var request = URLRequest(url: releaseURL)
        request.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        nonisolated(unsafe) let defaults = self.defaults   // documented as thread-safe
        fetcher.fetch(request) { [weak self, lastCheckKey] result in
            // On a background queue, so reading the response never holds up the UI. An answer
            // counts as the day's check before any work is done on it: one that is slow or
            // impossible to read costs one launch, not every launch.
            let recordCheck = { defaults.set(Date().timeIntervalSince1970, forKey: lastCheckKey) }
            let outcome: CheckOutcome
            switch result {
            case .success(let response) where response.status == 200:
                recordCheck()
                outcome = ReleaseInfo(response: response.data).map(CheckOutcome.release) ?? .unreadable
            case .failure(BoundedFetcher.Failure.tooLarge):
                recordCheck()
                outcome = .unreadable
            case .success:
                outcome = .unreadable
            case .failure(let error):
                outcome = .failed(error.localizedDescription)
            }
            DispatchQueue.main.async { self?.finishCheck(outcome, silent: silent) }
        }
    }

    nonisolated private enum CheckOutcome: Sendable {
        case release(ReleaseInfo)
        case unreadable
        case failed(String)
    }

    private func finishCheck(_ outcome: CheckOutcome, silent: Bool) {
        isChecking = false
        switch outcome {
        case .release(let release):
            if isNewerVersion(remote: release.version, current: currentVersion) {
                latestVersion = release.version
                releaseNotes = release.notes
                downloadURL = release.downloadURL
                showingUpdateAlert = true
            } else if !silent {
                AlertManager.shared.showInfo("You're Up to Date", message: "zMD \(currentVersion) is the latest version.")
            }
        case .unreadable:
            if !silent {
                AlertManager.shared.showError("Update Check Failed", message: "Could not parse release information.")
            }
        case .failed(let message):
            if !silent {
                AlertManager.shared.showError("Update Check Failed", message: message)
            }
        }
    }

    func downloadAndInstall() {
        // Re-entrancy guard: ignore extra clicks once we're past idle. Previously rapid clicks
        // on the "Update Now" button queued multiple downloads + installs in parallel.
        guard stage == .idle else { return }

        guard let url = downloadURL else {
            stage = .failed("No DMG download URL available. Download manually from GitHub.")
            return
        }

        // Downgrade guard: refuse to install unless the downloaded release is actually newer
        // than what's running. `isNewerVersion` is normally only consulted before *showing* the
        // update prompt — this re-checks right before the install itself, so a stale/tampered
        // `downloadURL` (e.g. a compromised release feed pointing at an old, legitimately-signed
        // DMG) can't be installed just because `downloadAndInstall()` got invoked somehow.
        guard isNewerVersion(remote: latestVersion, current: currentVersion) else {
            stage = .failed("This update is not newer than the installed version. Refusing to install.")
            return
        }

        // S5: defense-in-depth — refuse a non-HTTPS artifact URL before downloading. GitHub
        // release assets are always HTTPS and ATS already blocks cleartext, but an explicit guard
        // ensures the downloaded bundle can never arrive over an untrusted transport.
        guard Self.isTrustedDownloadURL(url, initial: true) else {
            stage = .failed("Update download URL is not a zMD GitHub release asset. Download manually from GitHub.")
            return
        }
        let advertisedVersion = latestVersion
        let currentVersion = self.currentVersion

        stage = .downloading

        // Use a default-queue session so the completion fires off main; we hop to main only
        // for the small amount of UI state-flipping. The big work (mount/copy/detach) runs on
        // a background queue inside `install` to keep the main thread responsive — the
        // previous code blocked main for several seconds, freezing the UI and risking watchdog kills.
        let session = URLSession(configuration: .default)
        let task = session.downloadTask(with: url) { [weak self] tempURL, response, error in
            guard let self = self else { return }

            if let error = error {
                DispatchQueue.main.async {
                    self.stage = .failed(error.localizedDescription)
                }
                return
            }
            guard let tempURL = tempURL else {
                DispatchQueue.main.async {
                    self.stage = .failed("No file was downloaded.")
                }
                return
            }
            // Redirects are followed automatically; make sure they ended on GitHub's asset host.
            if let finalURL = response?.url, !Self.isTrustedDownloadURL(finalURL, initial: false) {
                DispatchQueue.main.async {
                    self.stage = .failed("Update download was redirected off GitHub. Download manually from GitHub.")
                }
                return
            }

            // Copy off URLSession's temp area before that gets cleaned up. A new name each time:
            // the installer finds what it attached by the path of the image.
            let image = FileManager.default.temporaryDirectory.appendingPathComponent("zMD-update-\(UUID().uuidString).dmg")
            do {
                try FileManager.default.copyItem(at: tempURL, to: image)
            } catch {
                DispatchQueue.main.async {
                    self.stage = .failed("Could not prepare DMG: \(error.localizedDescription)")
                }
                return
            }

            // Transition to installing; hdiutil + /Applications copy on background queue.
            DispatchQueue.main.async { self.stage = .installing }
            DispatchQueue.global(qos: .userInitiated).async {
                self.install(image, with: UpdateInstaller { app in
                    let signature = Self.verifySignature(at: app)
                    guard signature == .ok else { return signature }
                    return Self.verifyBundleIdentity(at: app, advertisedVersion: advertisedVersion, currentVersion: currentVersion)
                })
            }
        }
        task.resume()
    }

    /// Installs the downloaded image and deletes it. MUST be called off main: attaching, checking
    /// and copying together can take several seconds. The installer bounds every step, so the sheet
    /// always gets from its spinner to a stage with a button that works.
    nonisolated func install(_ image: URL, with installer: UpdateInstaller) {
        let failure: String?
        do {
            try installer.install(from: image)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        try? FileManager.default.removeItem(at: image)
        // Transition to ready stage — the wizard sheet renders the "Relaunch" button
        // automatically and the user clicks it to invoke `relaunchAfterUpdate()`. Replaces a
        // separate AlertManager confirmation that appeared on top of the wizard sheet.
        DispatchQueue.main.async { self.stage = failure.map(UpdateStage.failed) ?? .ready }
    }

    /// Public entry point invoked by the wizard sheet's "Relaunch" button.
    func relaunchAfterUpdate() {
        relaunch()
    }

    // MARK: - Code-signing verification

    /// The code requirement a downloaded update must satisfy before anything in /Applications
    /// is touched: Apple's root, a Developer ID Application leaf from zMD's own team, zMD's
    /// bundle identifier, and a notarization ticket.
    ///
    /// The old check compared `kSecCodeInfoTeamIdentifier` against the running app with no
    /// requirement. That string is copied from whatever certificate signed the bundle, so a
    /// self-generated certificate whose OU claimed the public Team ID passed (security finding,
    /// 2026-11). Team and identifier are fixed strings — never read from the download.
    nonisolated static let teamID = "5JJ6G6A84S"
    nonisolated static let bundleIdentifier = "com.zmd.app"
    nonisolated static let updateRequirement =
        "anchor apple generic"
        + " and identifier \"\(bundleIdentifier)\""
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"      // Developer ID CA
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"  // Developer ID Application
        + " and certificate leaf[subject.OU] = \"\(teamID)\""
        + " and notarized"

    nonisolated enum VerifyResult: Equatable {
        case ok
        case invalid(String)
    }

    /// Strict, nested-code, all-architecture validation against `updateRequirement`.
    nonisolated static func verifySignature(at url: URL) -> VerifyResult {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return .invalid("Cannot create static code reference")
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(updateRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            return .invalid("Cannot build the update code requirement")
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode
                               | kSecCSCheckAllArchitectures | kSecCSRestrictSymlinks)
        let validity = SecStaticCodeCheckValidity(code, flags, requirement)
        guard validity == errSecSuccess else {
            return .invalid("not a notarized zMD release signed by the zMD team (\(validity))")
        }
        return .ok
    }

    /// After the signature check (which seals Info.plist): the bundle must BE zMD and must be
    /// the version the release advertised, and that version must be newer than the running
    /// one. The feed's `tag_name` alone proves nothing — a high tag could carry an old build or
    /// another app from the same team.
    nonisolated static func verifyBundleIdentity(at url: URL, advertisedVersion: String, currentVersion: String) -> VerifyResult {
        guard let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String,
              let version = info["CFBundleShortVersionString"] as? String else {
            return .invalid("Cannot read the downloaded app's Info.plist")
        }
        guard identifier == bundleIdentifier else {
            return .invalid("the downloaded app is \(identifier), not zMD")
        }
        guard isNewerVersion(remote: version, current: currentVersion) else {
            return .invalid("the downloaded app is version \(version), not newer than \(currentVersion)")
        }
        guard !isNewerVersion(remote: version, current: advertisedVersion),
              !isNewerVersion(remote: advertisedVersion, current: version) else {
            return .invalid("the downloaded app is version \(version) but the release says \(advertisedVersion)")
        }
        return .ok
    }

    /// A directory that is not itself a symbolic link.
    nonisolated static func isRealDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) else { return false }
        return values.isSymbolicLink == false && values.isDirectory == true
    }

    /// Release assets are served from github.com and redirected to GitHub's asset CDN. Anything
    /// else is refused before (initial URL) and after (final URL) the download.
    nonisolated static func isTrustedDownloadURL(_ url: URL, initial: Bool) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        if initial {
            return host == "github.com" && url.path.lowercased().hasPrefix("/umzcio/zmd/releases/download/")
        }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    private func relaunch() {
        // Detached background trampoline: a backgrounded subshell that polls `kill -0 <pid>` until
        // our process exits, THEN opens the newly-installed app. The ( ... ) & disown construct
        // is critical: without it, the trampoline shell was a direct child of zMD and got reaped
        // alongside zMD on terminate, so `open` never ran. Now: outer sh exits immediately,
        // backgrounded subshell is orphaned to launchd, survives zMD's termination, then opens
        // the new app once the old PID is gone. Output redirected to a log for postmortem
        // debugging if relaunch ever fails again.
        let appPath = "/Applications/zMD.app"
        let myPid = ProcessInfo.processInfo.processIdentifier
        // S4: log to the per-user temporary directory (/var/folders/.../T), not world-writable /tmp.
        // The previous fixed /tmp/zmd-relaunch.log path let a local attacker pre-create it as a
        // symlink and redirect these appends to a victim-writable file (CWE-377). The path is also
        // single-quoted in the redirects below as defense in depth.
        let logPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-relaunch.log").path
        let script = """
        ( echo "[$(date)] trampoline waiting for PID \(myPid)" >> '\(logPath)'; \
          while kill -0 \(myPid) 2>/dev/null; do sleep 0.1; done; \
          sleep 0.5; \
          echo "[$(date)] PID gone, opening \(appPath)" >> '\(logPath)'; \
          open -n '\(appPath)' >> '\(logPath)' 2>&1; \
          echo "[$(date)] open exit=$?" >> '\(logPath)' ) &
        disown
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        // Detach standard streams so the shell doesn't keep an inheritable file descriptor
        // pointing at zMD's stdio.
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            AlertManager.shared.showError("Relaunch Failed", message: error.localizedDescription)
            return
        }
        // Wait briefly for the outer sh to fork+disown the background subshell before we
        // terminate. Without this small gap there's a race where zMD exits before the subshell
        // has been backgrounded.
        task.waitUntilExit()

        // Force-exit instead of NSApplication.terminate(nil). v2.5.11 left the trampoline
        // spinning forever because terminate(nil) goes through applicationShouldTerminate, which
        // SwiftUI returns .terminateCancel for when a modal sheet (the update wizard itself) is
        // up — confirmed via /tmp/zmd-relaunch.log showing the same PID polled for 30+ seconds
        // across repeated Relaunch clicks. exit(0) bypasses the AppKit terminate handshake.
        DispatchQueue.main.async {
            // Dismiss the sheet first so SwiftUI gets a chance to tear down its modal state.
            self.showingUpdateAlert = false
            // Hop another runloop tick, then hard-exit.
            DispatchQueue.main.async {
                exit(0)
            }
        }
    }

    // Not private: exercised directly from InlineMarkdownTests via `@testable import zMD`,
    // matching the pattern used for ExportManager.safeDOCXHyperlinkURL / exportHTML.
    func isNewerVersion(remote: String, current: String) -> Bool {
        Self.isNewerVersion(remote: remote, current: current)
    }

    nonisolated static func isNewerVersion(remote: String, current: String) -> Bool {
        // Strip semver pre-release/build metadata (everything after the first '-' or '+') so
        // `2.5.3-rc1` parses as `[2,5,3]` instead of `[2,5]` (L9). The current shipped version
        // never has metadata, so this only affects how we compare against tagged pre-releases.
        let cleanRemote = remote.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? remote
        let cleanCurrent = current.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? current
        let remoteParts = cleanRemote.split(separator: ".").compactMap { Int($0) }
        let currentParts = cleanCurrent.split(separator: ".").compactMap { Int($0) }

        let maxLen = max(remoteParts.count, currentParts.count)
        for i in 0..<maxLen {
            let r = i < remoteParts.count ? remoteParts[i] : 0
            let c = i < currentParts.count ? currentParts[i] : 0
            if r > c { return true }
            if r < c { return false }
        }
        return false
    }
}
