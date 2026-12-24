import SwiftUI
import AppKit

/// Centralized alert management for zMD.
/// Wraps NSAlert for app-modal confirmation and error dialogs.
/// Previously also exposed a `@Published currentAlert` + `AlertViewModifier` / `withAlertManager()`
/// pipeline for SwiftUI-native alerts that no code actually consumed — that surface was removed
/// during the audit cleanup. All user-facing alerts now flow through `showNSAlert`.
class AlertManager {
    static let shared = AlertManager()

    /// Every dialog goes through these two, so tests can answer one instead of putting it on screen.
    var runModal: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    /// Hands over the file the user chose, or nil when they cancelled.
    var runSavePanel: (NSSavePanel, @escaping (URL?) -> Void) -> Void = { panel, completion in
        panel.begin { completion($0 == .OK ? panel.url : nil) }
    }

    private init() {}

    // MARK: - Show Alerts

    func showError(_ title: String, message: String) {
        DispatchQueue.main.async {
            self.showNSAlert(title: title, message: message, style: .critical)
        }
    }

    func showInfo(_ title: String, message: String) {
        DispatchQueue.main.async {
            self.showNSAlert(title: title, message: message, style: .informational)
        }
    }

    // MARK: - Confirmation Dialogs

    /// Show a confirmation dialog and return the user's choice
    func showConfirmation(
        title: String,
        message: String,
        confirmButton: String = "OK",
        cancelButton: String = "Cancel",
        isDestructive: Bool = false
    ) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = isDestructive ? .warning : .informational

        alert.addButton(withTitle: confirmButton)
        alert.addButton(withTitle: cancelButton)

        if isDestructive {
            alert.buttons.first?.hasDestructiveAction = true
        }

        let response = runModal(alert)
        return response == .alertFirstButtonReturn
    }

    /// Show a dialog asking to reload a changed file
    /// Show the file-changed-externally dialog. When `hasUnsavedChanges` is true the message
    /// is rewritten to warn the user that "Reload" will destroy their local edits — closing
    /// a real data-loss path where `git pull` while a doc was dirty would silently overwrite
    /// the user's work the moment they hit "Reload" by reflex.
    func showFileChangedDialog(fileName: String, hasUnsavedChanges: Bool = false) -> FileChangedAction {
        let alert = NSAlert()
        alert.messageText = "File Changed Externally"
        if hasUnsavedChanges {
            alert.informativeText = "\"\(fileName)\" has been modified by another application, and you have unsaved local changes. Reloading will permanently discard your edits."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Discard My Changes & Reload")
            alert.addButton(withTitle: "Keep My Changes")
            alert.addButton(withTitle: "Ignore All Future Changes")
            alert.buttons.first?.hasDestructiveAction = true
        } else {
            alert.informativeText = "\"\(fileName)\" has been modified by another application. Do you want to reload it?"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Reload")
            alert.addButton(withTitle: "Ignore")
            alert.addButton(withTitle: "Ignore All")
        }

        let response = runModal(alert)
        switch response {
        case .alertFirstButtonReturn:
            return .reload
        case .alertSecondButtonReturn:
            return .ignore
        default:
            return .ignoreAll
        }
    }

    enum FileChangedAction {
        case reload
        case ignore
        case ignoreAll
    }

    /// Show the "Save changes before closing?" dialog for a dirty document.
    func showDirtyCloseConfirmation(documentName: String) -> DirtyCloseResponse {
        let alert = NSAlert()
        alert.messageText = "Save changes to \(documentName)?"
        alert.informativeText = "If you don't save, your changes will be lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[1].hasDestructiveAction = true

        switch runModal(alert) {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .dontSave
        default: return .cancel
        }
    }

    enum DirtyCloseResponse {
        case save
        case dontSave
        case cancel
    }

    enum RedirectedSaveAction {
        case saveAs
        case replace
        case cancel
    }

    /// Asked before a save when an open document's path no longer leads to the file it was
    /// opened from. Names the file that would be written.
    func showRedirectedSaveDialog(fileName: String, target: String) -> RedirectedSaveAction {
        let alert = NSAlert()
        alert.messageText = "“\(fileName)” now leads to a different file"
        alert.informativeText = "It was moved, or a link took its place. Saving now would write to:\n\n\(target)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save As…")
        alert.addButton(withTitle: "Replace That File")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[1].hasDestructiveAction = true

        switch runModal(alert) {
        case .alertFirstButtonReturn: return .saveAs
        case .alertSecondButtonReturn: return .replace
        default: return .cancel
        }
    }

    // MARK: - Native Alert

    private func showNSAlert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "OK")
        _ = runModal(alert)
    }

    // MARK: - Export-specific errors

    func showExportError(_ format: String, error: Error) {
        showError(
            "Export Failed",
            message: "Failed to export as \(format): \(error.localizedDescription)"
        )
    }

    func showExportError(_ format: String, reason: String) {
        showError(
            "Export Failed",
            message: "Failed to export as \(format): \(reason)"
        )
    }

    func showFileLoadError(url: URL, error: Error) {
        showError(
            "Failed to Open File",
            message: "Could not open \"\(url.lastPathComponent)\": \(error.localizedDescription)"
        )
    }

    func showFileSaveError(url: URL, error: Error) {
        showError(
            "Failed to Save File",
            message: "Could not save to \"\(url.lastPathComponent)\": \(error.localizedDescription)"
        )
    }
}

// (Removed: AlertViewModifier / withAlertManager — never referenced.)
