import AppKit

/// Floating panel with the note list and the desktop editor. It uses the same
/// NoteService, StorageService and Editor as the main window, so its notes are
/// ordinary notes: they sync and show in the main window.
@MainActor
final class QuickNotesPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private let storage: StorageService
    private let noteService: NoteService
    private let userId: String
    private let editor: Editor
    private let listTable = NSTableView()
    private var notes: [DBNote] = []
    private var selectedNoteId: String?
    private var hasEdits = false

    /// Called when the panel hides after a note was edited, so the app can sync.
    var onHideAfterEdits: (@MainActor () -> Void)?

    init(storage: StorageService, noteService: NoteService, userId: String) {
        self.storage = storage
        self.noteService = noteService
        self.userId = userId
        self.editor = Editor(noteService: noteService)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: true
        )
        title = "Quick Notes"
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        delegate = self

        buildContent()
        editor.onNoteUpdated = { [weak self] note in self?.noteEdited(note) }
        editor.onEscapePressed = { [weak self] in self?.hide() }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layout

    private func buildContent() {
        let newButton = NSButton(title: "New Note", target: self, action: #selector(newNote))
        newButton.bezelStyle = .rounded
        newButton.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("notes"))
        column.width = 200
        listTable.addTableColumn(column)
        listTable.headerView = nil
        listTable.rowHeight = 34
        listTable.allowsMultipleSelection = false
        listTable.dataSource = self
        listTable.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = listTable
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let listContainer = NSView()
        listContainer.addSubview(newButton)
        listContainer.addSubview(scroll)
        NSLayoutConstraint.activate([
            newButton.topAnchor.constraint(equalTo: listContainer.topAnchor, constant: 8),
            newButton.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: 8),
            newButton.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: newButton.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor),
        ])

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addSubview(listContainer)
        split.addSubview(editor.view)
        split.frame = contentView?.bounds ?? .zero
        split.autoresizingMask = [.width, .height]
        contentView?.addSubview(split)
    }

    // MARK: - Showing and hiding

    /// Shows the panel under the menu bar item. If it is already visible, it is
    /// only brought to the front, so the list and the cursor stay where they are.
    func present(below anchor: NSStatusBarButton?) {
        if !isVisible {
            reloadNotes(selecting: selectedNoteId)
            hasEdits = false
            if let anchor, let anchorWindow = anchor.window {
                let anchorRect = anchorWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                setFrameTopLeftPoint(NSPoint(x: anchorRect.midX - frame.width / 2, y: anchorRect.minY - 4))
            } else {
                center()
            }
        }
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        editor.focusText()
    }

    func hide() {
        guard isVisible else { return }
        orderOut(nil)
        if hasEdits {
            hasEdits = false
            onHideAfterEdits?()
        }
    }

    override func close() {
        hide()
    }

    // Clicking another app hides the panel, like a menu bar popover.
    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

    // MARK: - Notes

    @objc private func newNote() {
        guard let note = noteService.createNote(title: "", content: "", userId: userId) else { return }
        hasEdits = true
        reloadNotes(selecting: note.id)
        editor.focusText()
    }

    private func reloadNotes(selecting noteId: String?) {
        notes = storage.listActiveNotes(userId: userId)
        listTable.reloadData()

        var row: Int? = nil
        if let noteId {
            row = notes.firstIndex(where: { $0.id == noteId })
        }
        if row == nil, !notes.isEmpty {
            row = 0
        }

        if let row {
            listTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            listTable.scrollRowToVisible(row)
            selectedNoteId = notes[row].id
            editor.loadNote(notes[row])
        } else {
            listTable.deselectAll(nil)
            selectedNoteId = nil
            editor.loadNote(nil)
        }
    }

    /// The editor saves on every change. Only the list row is refreshed here, so
    /// the list does not re-sort while the user is typing.
    private func noteEdited(_ note: DBNote?) {
        guard let note, let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index] = note
        hasEdits = true
        listTable.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integer: 0))
    }

    // MARK: - NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int {
        return notes.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("QuickNoteCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        let note = notes[row]
        cell.textField?.stringValue = note.title.isEmpty ? "New Note" : note.title
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = listTable.selectedRow
        guard notes.indices.contains(row) else { return }
        selectedNoteId = notes[row].id
        editor.loadNote(notes[row])
    }
}
