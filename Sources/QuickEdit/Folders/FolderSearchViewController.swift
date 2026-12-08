import AppKit
import QuickEditCore

/// Find in Folder in the folder sidebar (decision-9): the search and replace fields with VS Code's options, an
/// optional include/exclude row, a status line and the results, which stream in and only ever append. Every tab of the
/// folder has one, all showing the folder's `FolderSearchModel`; tabs in the background catch up when shown.
final class FolderSearchViewController: NSViewController, NSSearchFieldDelegate, NSTextFieldDelegate, NSTableViewDataSource,
    NSTableViewDelegate, NSMenuDelegate
{
    let folder: FolderModel
    var model: FolderSearchModel { folder.search }

    let searchField = NSSearchField()
    let replaceField = NSTextField()
    private let includeField = NSTextField()
    private let excludeField = NSTextField()
    private let replaceToggle = NSButton()
    private let replaceAllButton = NSButton()
    private let caseButton = FolderSearchViewController.optionButton("Aa", "Match Case")
    private let wordButton = FolderSearchViewController.optionButton("ab", "Match Whole Word")
    private let regexButton = FolderSearchViewController.optionButton(".*", "Use Regular Expression")
    private let filtersButton = OptionToggle(title: "", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let collapseButton = NSButton()
    private let undoButton = NSButton(title: "Undo", target: nil, action: nil)
    private var replaceRow: NSView!
    private var filtersRow: NSView!
    let table = SearchResultsTableView()

    enum Row: Equatable {
        case file(Int)
        case match(Int, Int)
    }

    private(set) var rows: [Row] = []
    private var isSyncingSelection = false
    private var needsSync = false

    init(model: FolderModel) {
        folder = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Views

    private static func optionButton(_ title: String, _ tip: String) -> NSButton {
        let button = OptionToggle(title: title, target: nil, action: nil)
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        return button
    }

    private static func iconButton(_ button: NSButton, _ symbol: String, _ tip: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.imagePosition = .imageOnly
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.controlSize = .small
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
    }

    private static func field(_ field: NSTextField, _ placeholder: String) {
        field.placeholderString = placeholder
        field.bezelStyle = .roundedBezel
        field.controlSize = .regular
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .regular))
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
    }

    override func loadView() {
        searchField.placeholderString = "Search"
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self
        searchField.setAccessibilityLabel("Find in Folder")
        Self.field(replaceField, "Replace")
        replaceField.delegate = self
        Self.field(includeField, "Files to include (*.ts, src/**)")
        Self.field(excludeField, "Files to exclude")
        includeField.delegate = self
        excludeField.delegate = self

        replaceToggle.bezelStyle = .disclosure
        replaceToggle.setButtonType(.pushOnPushOff)
        replaceToggle.title = ""
        replaceToggle.toolTip = "Toggle Replace (⌥⇧⌘F)"
        replaceToggle.setAccessibilityLabel("Toggle Replace")
        replaceToggle.target = self
        replaceToggle.action = #selector(toggleReplace(_:))

        Self.iconButton(replaceAllButton, "arrow.2.squarepath", "Replace All")
        replaceAllButton.target = self
        replaceAllButton.action = #selector(replaceAll(_:))

        for button in [caseButton, wordButton, regexButton] {
            button.target = self
            button.action = #selector(optionChanged(_:))
        }
        filtersButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "Toggle Search Details")
        filtersButton.imagePosition = .imageOnly
        filtersButton.toolTip = "Toggle Search Details"
        filtersButton.target = self
        filtersButton.action = #selector(toggleFilters(_:))

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 3
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        Self.iconButton(collapseButton, "rectangle.compress.vertical", "Collapse All")
        collapseButton.target = self
        collapseButton.action = #selector(toggleCollapseAll(_:))

        // Rows
        let searchRow = NSStackView(views: [replaceToggle, searchField])
        searchRow.spacing = 2
        replaceToggle.setContentHuggingPriority(.required, for: .horizontal)
        let replaceStack = NSStackView(views: [replaceField, replaceAllButton])
        replaceStack.spacing = 4
        replaceStack.edgeInsets = NSEdgeInsets(top: 0, left: 15, bottom: 0, right: 0)
        replaceAllButton.setContentHuggingPriority(.required, for: .horizontal)
        replaceRow = replaceStack
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let optionsRow = NSStackView(views: [caseButton, wordButton, regexButton, spacer, filtersButton])
        optionsRow.spacing = 3
        optionsRow.edgeInsets = NSEdgeInsets(top: 0, left: 15, bottom: 0, right: 0)
        let filters = NSStackView(views: [includeField, excludeField])
        filters.orientation = .vertical
        filters.spacing = 6
        filters.edgeInsets = NSEdgeInsets(top: 0, left: 15, bottom: 0, right: 0)
        filtersRow = filters
        undoButton.bezelStyle = .accessoryBarAction
        undoButton.controlSize = .small
        undoButton.font = .systemFont(ofSize: 11, weight: .medium)
        undoButton.toolTip = "Undo Replace: put back the files the last replace changed"
        undoButton.target = self
        undoButton.action = #selector(undoReplace(_:))
        let statusRow = NSStackView(views: [spinner, statusLabel, undoButton, collapseButton])
        statusRow.spacing = 4
        statusRow.alignment = .firstBaseline
        statusRow.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        for view in [collapseButton, spinner, undoButton] { view.setContentHuggingPriority(.required, for: .horizontal) }

        let top = NSStackView(views: [searchRow, replaceRow, optionsRow, filtersRow, statusRow])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 6
        top.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 6, right: 10)
        top.translatesAutoresizingMaskIntoConstraints = false
        for row in top.arrangedSubviews { row.widthAnchor.constraint(equalTo: top.widthAnchor, constant: -18).isActive = true }

        // Results
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .custom
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked(_:))
        table.doubleAction = #selector(doubleClicked(_:))
        table.controller = self
        table.setAccessibilityLabel("Search Results")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 600))
        root.addSubview(top)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor),
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(modelDidChange(_:)), name: .folderSearchDidChange, object: model)
        center.addObserver(self, selector: #selector(occlusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        center.addObserver(self, selector: #selector(settingsChanged(_:)), name: .editorSettingsDidChange, object: nil)
        syncAll()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        table.sizeLastColumnToFit()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if needsSync { syncAll() }
    }

    // MARK: Model → views

    /// On screen: tabs in the background skip updates and catch up when shown (like the file tree).
    private var isShown: Bool {
        guard let window = view.window else { return false }
        return window.occlusionState.contains(.visible) || AppVariant.isBackground && window.isVisible
    }

    @objc private func occlusionChanged(_ notification: Notification) {
        guard notification.object as? NSWindow === view.window, needsSync, isShown else { return }
        syncAll()
    }

    @objc private func settingsChanged(_ notification: Notification) {
        table.reloadData()
        selectRowForModel(scroll: false)
    }

    @objc private func modelDidChange(_ notification: Notification) {
        guard isShown else {
            needsSync = true
            return
        }
        guard !needsSync, let change = notification.userInfo?[FolderSearchModel.changeKey] as? FolderSearchModel.Change else {
            syncAll()
            return
        }
        switch change {
        case .appended(let start):
            appendRows(fromFile: start)
            updateStatus()
        case .reset:
            rebuildRows()
            table.reloadData()
            selectRowForModel(scroll: true)
            updateStatus()
        case .status:
            updateStatus()
        case .query:
            if notification.userInfo?["source"] as AnyObject? !== self { updateFields() }
            table.reloadData()
            selectRowForModel(scroll: false)
        case .selection:
            selectRowForModel(scroll: true)
        }
    }

    private func syncAll() {
        needsSync = false
        updateFields()
        rebuildRows()
        table.reloadData()
        selectRowForModel(scroll: true)
        updateStatus()
    }

    private func updateFields() {
        if searchField.stringValue != model.pattern { searchField.stringValue = model.pattern }
        if replaceField.stringValue != model.replacement { replaceField.stringValue = model.replacement }
        if includeField.stringValue != model.include { includeField.stringValue = model.include }
        if excludeField.stringValue != model.exclude { excludeField.stringValue = model.exclude }
        caseButton.state = model.matchCase ? .on : .off
        wordButton.state = model.wholeWord ? .on : .off
        regexButton.state = model.isRegex ? .on : .off
        replaceToggle.state = model.showsReplace ? .on : .off
        filtersButton.state = model.showsFilters || !model.include.isEmpty || !model.exclude.isEmpty ? .on : .off
        replaceRow.isHidden = !model.showsReplace
        filtersRow.isHidden = filtersButton.state == .off
        replaceAllButton.isEnabled = model.showsReplace
    }

    private func updateStatus() {
        statusLabel.stringValue = model.statusText
        statusLabel.textColor = if case .invalid = model.status { .systemRed } else { .secondaryLabelColor }
        statusLabel.toolTip = model.skippedText
        if model.status == .searching { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let hasResults = !model.files.isEmpty
        undoButton.isHidden = model.lastReplace == nil
        collapseButton.isHidden = !hasResults
        let collapsed = model.allCollapsed
        collapseButton.image = NSImage(systemSymbolName: collapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical", accessibilityDescription: nil)
        collapseButton.toolTip = collapsed ? "Expand All" : "Collapse All"
        replaceAllButton.isEnabled = model.showsReplace && hasResults && model.status != .searching
    }

    private func rowsForFile(_ index: Int) -> [Row] {
        let file = model.files[index]
        var rows: [Row] = [.file(index)]
        if !file.isCollapsed { rows.append(contentsOf: file.matches.indices.map { .match(index, $0) }) }
        return rows
    }

    private func rebuildRows() {
        rows = model.files.indices.flatMap(rowsForFile)
    }

    /// Results only ever append while a search runs: the rows on screen stay where they are.
    private func appendRows(fromFile start: Int) {
        guard start <= model.files.count else { return rebuildRows() }
        let before = rows.count
        rows.append(contentsOf: (start..<model.files.count).flatMap(rowsForFile))
        if before == 0 {
            table.reloadData()
        } else {
            table.noteNumberOfRowsChanged()
        }
    }

    func row(for selection: (file: Int, match: Int?)) -> Int? {
        let target: Row = selection.match.map { .match(selection.file, $0) } ?? .file(selection.file)
        return rows.firstIndex(of: target)
    }

    func selectRowForModel(scroll: Bool) {
        isSyncingSelection = true
        defer { isSyncingSelection = false }
        guard let selection = model.selection, let row = row(for: selection) else {
            table.deselectAll(nil)
            return
        }
        if table.selectedRow != row { table.selectRowIndexes([row], byExtendingSelection: false) }
        if scroll { table.scrollRowToVisible(row) }
    }

    // MARK: Views → model

    /// ⇧⌘F: focuses the field, seeded with the editor's selection, its text selected for typing over.
    func focusField(seed: String?) {
        if let seed, !seed.isEmpty, seed != model.pattern {
            model.pattern = seed
            searchField.stringValue = seed
            model.queryDidChange(from: self)
            model.searchNow()
        }
        guard let window = view.window, !AppVariant.isBackground || window.isVisible else { return }
        window.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        switch field {
        case searchField:
            model.pattern = searchField.stringValue
            model.scheduleSearch()
        case replaceField:
            model.replacement = replaceField.stringValue
            table.reloadData()
            selectRowForModel(scroll: false)
        case includeField:
            model.include = includeField.stringValue
            model.scheduleSearch()
        case excludeField:
            model.exclude = excludeField.stringValue
            model.scheduleSearch()
        default:
            return
        }
        model.queryDidChange(from: self)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if control === replaceField, NSEvent.modifierFlags.contains(.command) { replaceAll(nil); return true }
            model.searchNow()
            return true
        case #selector(NSResponder.moveDown(_:)) where control === searchField || control === replaceField:
            // Down from the field moves into the results, like VS Code.
            guard !rows.isEmpty else { return false }
            view.window?.makeFirstResponder(table)
            if table.selectedRow < 0 { table.selectRowIndexes([rows.count > 1 ? 1 : 0], byExtendingSelection: false) }
            return true
        default:
            return false
        }
    }

    @objc private func optionChanged(_ sender: NSButton) {
        model.matchCase = caseButton.state == .on
        model.wholeWord = wordButton.state == .on
        model.isRegex = regexButton.state == .on
        model.queryDidChange(from: self)
        model.searchNow()
    }

    @objc private func toggleReplace(_ sender: Any?) {
        model.showsReplace = replaceToggle.state == .on
        updateFields()
        table.reloadData()
        selectRowForModel(scroll: false)
        model.queryDidChange(from: self)
        if model.showsReplace { view.window?.makeFirstResponder(replaceField) }
    }

    @objc private func toggleFilters(_ sender: Any?) {
        model.showsFilters = filtersButton.state == .on
        updateFields()
        model.queryDidChange(from: self)
        if model.showsFilters { view.window?.makeFirstResponder(includeField) }
    }

    @objc private func toggleCollapseAll(_ sender: Any?) {
        model.setAllCollapsed(!model.allCollapsed)
    }

    @objc private func undoReplace(_ sender: Any?) {
        model.undoReplace()
    }

    @objc func replaceAll(_ sender: Any?) {
        model.replaceAll(window: view.window)
    }

    // MARK: Results table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .file = rows[row] { return 24 }
        return 21
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .file(let index):
            let cell = tableView.makeView(withIdentifier: SearchFileCell.identifier, owner: self) as? SearchFileCell ?? SearchFileCell()
            let file = model.files[index]
            cell.configure(file, url: folder.root.appendingPathComponent(file.path), appearance: tableView.effectiveAppearance)
            return cell
        case .match(let fileIndex, let matchIndex):
            let cell = tableView.makeView(withIdentifier: SearchMatchCell.identifier, owner: self) as? SearchMatchCell ?? SearchMatchCell()
            let file = model.files[fileIndex]
            let match = file.matches[matchIndex]
            cell.configure(match, replacement: replacementPreview(for: match))
            cell.toolTip = "Line \(match.line), column \(match.column)"
            return cell
        }
    }

    /// The replacement for a match while the replace field is shown, for the preview.
    private func replacementPreview(for match: SearchMatch) -> String? {
        guard model.showsReplace else { return nil }
        return SearchReplacement.expand(model.replacement, match: match.text, groups: match.groups, isRegex: model.resultsQuery?.query.isRegex ?? model.isRegex)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection, table.selectedRow >= 0, table.selectedRow < rows.count else { return }
        switch rows[table.selectedRow] {
        case .file(let file): model.select(file: file, match: nil)
        case .match(let file, let match): model.select(file: file, match: match)
        }
    }

    @objc private func clicked(_ sender: Any?) {
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        activate(row: row, focusEditor: true)
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow
        guard row >= 0, row < rows.count, case .file(let file) = rows[row] else { return }
        model.open(file: file, match: nil)
    }

    /// A click or Return: a file row folds or unfolds; a match opens.
    func activate(row: Int, focusEditor: Bool) {
        switch rows[row] {
        case .file(let file):
            model.setCollapsed(!model.files[file].isCollapsed, file: file)
        case .match(let file, let match):
            model.open(file: file, match: match, focusEditor: focusEditor)
        }
    }

    func dismiss(row: Int) {
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .file(let file): model.dismiss(file: file, match: nil)
        case .match(let file, let match): model.dismiss(file: file, match: match)
        }
    }

    /// ← and → on a file row fold and unfold it; ← on a match goes to its file.
    func setExpanded(_ expanded: Bool, row: Int) {
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .file(let file):
            model.setCollapsed(!expanded, file: file)
        case .match(let file, _):
            if !expanded { model.select(file: file, match: nil) }
        }
    }

    func focusSearchField() {
        view.window?.makeFirstResponder(searchField)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, row < rows.count else { return }
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = row
        }
        let isMatch = if case .match = rows[row] { true } else { false }
        add(isMatch ? "Open" : "Open File", #selector(openFromMenu(_:)))
        if model.showsReplace {
            menu.addItem(.separator())
            if isMatch { add("Replace", #selector(replaceFromMenu(_:))) }
            add("Replace All in File", #selector(replaceFileFromMenu(_:)))
        }
        menu.addItem(.separator())
        add("Dismiss", #selector(dismissFromMenu(_:)))
        menu.addItem(.separator())
        if isMatch { add("Copy Line", #selector(copyFromMenu(_:))) }
        add("Copy Path", #selector(copyPathFromMenu(_:)))
        add("Reveal in Sidebar", #selector(revealInSidebarFromMenu(_:)))
        add("Reveal in Finder", #selector(revealInFinderFromMenu(_:)))
    }

    private func file(ofRow row: Int) -> Int {
        switch rows[row] {
        case .file(let file), .match(let file, _): file
        }
    }

    @objc private func openFromMenu(_ sender: NSMenuItem) {
        switch rows[sender.tag] {
        case .file(let file): model.open(file: file, match: nil)
        case .match(let file, let match): model.open(file: file, match: match)
        }
    }

    @objc private func replaceFromMenu(_ sender: NSMenuItem) {
        guard case .match(let file, let match) = rows[sender.tag] else { return }
        model.replace(file: file, match: match, window: view.window)
    }

    @objc private func replaceFileFromMenu(_ sender: NSMenuItem) {
        model.replace(file: file(ofRow: sender.tag), match: nil, window: view.window)
    }

    @objc private func dismissFromMenu(_ sender: NSMenuItem) {
        dismiss(row: sender.tag)
    }

    @objc private func copyFromMenu(_ sender: NSMenuItem) {
        guard case .match(let file, let match) = rows[sender.tag] else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.files[file].matches[match].preview, forType: .string)
    }

    @objc private func copyPathFromMenu(_ sender: NSMenuItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(folder.root.appendingPathComponent(model.files[file(ofRow: sender.tag)].path).path, forType: .string)
    }

    @objc private func revealInSidebarFromMenu(_ sender: NSMenuItem) {
        let url = folder.root.appendingPathComponent(model.files[file(ofRow: sender.tag)].path)
        folder.sidebarMode = .files
        (parent as? FolderSidebarContainerViewController)?.files.reveal(url, select: true)
    }

    @objc private func revealInFinderFromMenu(_ sender: NSMenuItem) {
        NSWorkspace.shared.activateFileViewerSelecting([folder.root.appendingPathComponent(model.files[file(ofRow: sender.tag)].path)])
    }

    // MARK: Test build

    /// Rows as text (debug/folder-search): "▾ name  folder  (count)" and "    preview" with the match in [brackets].
    var rowDescriptions: [String] {
        rows.map { row in
            switch row {
            case .file(let index):
                let file = model.files[index]
                return "\(file.isCollapsed ? "▸" : "▾") \(file.path) (\(file.matches.count))"
            case .match(let fileIndex, let matchIndex):
                let match = model.files[fileIndex].matches[matchIndex]
                let preview = match.preview as NSString
                return "    \(match.line): " + preview.replacingCharacters(in: match.previewRange, with: "[" + preview.substring(with: match.previewRange) + "]")
            }
        }
    }
}

/// An option toggle (Aa, ab, .*, …): filled with the accent colour when on, so the state reads at a glance.
final class OptionToggle: NSButton {
    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: NSRect(x: 0, y: 0, width: 28, height: 20))
        self.title = title
        self.target = target
        self.action = action
        setButtonType(.pushOnPushOff)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 5
        font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
        refresh()
    }

    override var state: NSControl.StateValue {
        didSet { refresh() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        refresh()
    }

    private func refresh() {
        let on = state == .on
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (on ? NSColor.controlAccentColor : NSColor.quaternaryLabelColor.withAlphaComponent(0.12)).cgColor
        }
        let color: NSColor = on ? .white : .secondaryLabelColor
        contentTintColor = color
        if !title.isEmpty {
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: font ?? .systemFont(ofSize: 11), .foregroundColor: color,
            ])
        }
    }
}

/// The results list: Return opens, Space opens without leaving the list, Delete dismisses, ← → fold, Escape goes
/// back to the search field.
final class SearchResultsTableView: NSTableView {
    weak var controller: FolderSearchViewController?

    override func keyDown(with event: NSEvent) {
        guard let controller, selectedRow >= 0 else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 36, 76: controller.activate(row: selectedRow, focusEditor: true)  // Return, Enter
        case 49: controller.activate(row: selectedRow, focusEditor: false)  // Space
        case 51, 117: controller.dismiss(row: selectedRow)  // Delete, Forward Delete
        case 123: controller.setExpanded(false, row: selectedRow)  // ←
        case 124: controller.setExpanded(true, row: selectedRow)  // →
        case 53: controller.focusSearchField()  // Escape
        default: super.keyDown(with: event)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        reloadData()
        controller?.selectRowForModel(scroll: false)
    }
}

/// A file row: disclosure chevron, file icon, name, folder (dimmed) and the number of matches.
final class SearchFileCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("searchFile")
    private let chevron = NSImageView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private let badgeBackground = NSView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        identifier = Self.identifier
        chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        chevron.contentTintColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        badge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        badge.textColor = .secondaryLabelColor
        badge.alignment = .center
        badgeBackground.wantsLayer = true
        badgeBackground.layer?.cornerRadius = 7
        for view in [chevron, icon, label, badgeBackground, badge] { addSubview(view) }
        // Not the cell's textField: source lists restyle that one, dropping the attributed title.
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { label.cell?.backgroundStyle = backgroundStyle; badge.cell?.backgroundStyle = backgroundStyle }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(_ file: FolderSearchFile, url: URL, appearance: NSAppearance) {
        chevron.image = NSImage(systemSymbolName: file.isCollapsed ? "chevron.right" : "chevron.down", accessibilityDescription: file.isCollapsed ? "Collapsed" : "Expanded")
        icon.image = FileIcons.file(url, appearance: appearance)
        let title = NSMutableAttributedString(string: file.name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        if !file.folder.isEmpty {
            title.append(NSAttributedString(string: "  " + file.folder, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        title.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: title.length))
        label.attributedStringValue = title
        toolTip = file.path
        badge.stringValue = "\(file.matches.count)"
        appearance.performAsCurrentDrawingAppearance {
            badgeBackground.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }
        setAccessibilityLabel("\(file.path), \(file.matches.count) \(file.matches.count == 1 ? "result" : "results")")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        chevron.frame = NSRect(x: 4, y: (height - 12) / 2, width: 12, height: 12)
        icon.frame = NSRect(x: 18, y: (height - 16) / 2, width: 16, height: 16)
        let badgeWidth = max(20, badge.intrinsicContentSize.width + 10)
        badgeBackground.frame = NSRect(x: bounds.width - badgeWidth - 6, y: (height - 15) / 2, width: badgeWidth, height: 15)
        badge.frame = badgeBackground.frame.insetBy(dx: 0, dy: 0.5)
        label.frame = NSRect(x: 39, y: (height - 16) / 2, width: max(0, badgeBackground.frame.minX - 43), height: 16)
    }
}

/// A match row: the line, trimmed, with the match highlighted like the editor's find highlight, and while replacing,
/// the match struck through followed by its replacement. When the text before the match would push it out of a
/// narrow sidebar, the start of the line gives way ("…") so the match stays in view, like VS Code.
final class SearchMatchCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("searchMatch")
    private let label = NSTextField(labelWithString: "")
    private var prefix = "", matched = "", suffix = ""
    private var replacement: String?
    private var laidOutWidth: CGFloat = -1
    private static let font = NSFont.systemFont(ofSize: 12)
    private static let matchFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 21))
        identifier = Self.identifier
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        // Not the cell's textField: source lists restyle that one, dropping the match highlight.
        addSubview(label)
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { label.cell?.backgroundStyle = backgroundStyle }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(_ match: SearchMatch, replacement: String?) {
        let preview = match.preview as NSString
        prefix = preview.substring(to: match.previewRange.location)
        matched = preview.substring(with: match.previewRange)
        suffix = preview.substring(from: NSMaxRange(match.previewRange))
        self.replacement = replacement?.replacingOccurrences(of: "\n", with: "↵")
        laidOutWidth = -1
        setAccessibilityLabel("Line \(match.line): \(match.preview)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 40)
        label.frame = NSRect(x: 34, y: (bounds.height - 16) / 2, width: width, height: 16)
        guard width != laidOutWidth else { return }
        laidOutWidth = width
        label.attributedStringValue = text(prefix: Self.fitted(prefix, within: width * 0.3))
    }

    /// The end of `prefix` that fits in `width`, after an ellipsis.
    static func fitted(_ prefix: String, within width: CGFloat) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        guard (prefix as NSString).size(withAttributes: attributes).width > width else { return prefix }
        let characters = Array(prefix)
        var low = 0, high = characters.count
        while low < high {
            let middle = (low + high) / 2
            let candidate = "…" + String(characters[middle...])
            if (candidate as NSString).size(withAttributes: attributes).width <= width { high = middle } else { low = middle + 1 }
        }
        return "…" + String(characters[low...]).drop { $0 == " " }
    }

    private func text(prefix: String) -> NSAttributedString {
        let text = NSMutableAttributedString(string: prefix, attributes: [.font: Self.font])
        if let replacement {
            text.append(NSAttributedString(string: matched, attributes: [
                .font: Self.font, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .backgroundColor: NSColor.systemRed.withAlphaComponent(0.22),
            ]))
            text.append(NSAttributedString(string: replacement, attributes: [
                .font: Self.font, .backgroundColor: NSColor.systemGreen.withAlphaComponent(0.25),
            ]))
        } else {
            text.append(NSAttributedString(string: matched, attributes: [
                .font: Self.matchFont, .backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.55),
            ]))
        }
        text.append(NSAttributedString(string: suffix, attributes: [.font: Self.font]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }
}
