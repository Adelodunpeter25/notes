import AppKit
import Carbon

/// Menu bar entry for quick notes. Clicking the icon, or pressing ⌘⌥N from any
/// app, opens the notes panel. The panel reuses the main window's services, so
/// everything it writes is synced like any other note.
@MainActor
public final class QuickNotesController: NSObject {
    private let statusItem: NSStatusItem
    private let panel: QuickNotesPanel
    private var hotKey: GlobalHotKey?

    /// Called after the panel hides with edits, so the app can sync them.
    public init(storage: StorageService, noteService: NoteService, userId: String, onSyncNeeded: @escaping @MainActor () -> Void) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.panel = QuickNotesPanel(storage: storage, noteService: noteService, userId: userId)
        super.init()

        panel.onHideAfterEdits = onSyncNeeded

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "Quick Notes")
            button.target = self
            button.action = #selector(statusItemClicked)
        }

        hotKey = GlobalHotKey(keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
            self?.showPanel()
        }
    }

    /// Removes the menu bar item and the shortcut. Called on sign-out.
    public func tearDown() {
        panel.hide()
        hotKey?.unregister()
        hotKey = nil
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    @objc private func statusItemClicked() {
        if panel.isVisible {
            panel.hide()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        panel.present(below: statusItem.button)
    }
}
