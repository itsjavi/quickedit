import AppKit

/// The folder sidebar: a Files | Search switcher at the top (like Xcode's navigators and VS Code's activity bar)
/// above the file tree or Find in Folder. The mode belongs to the folder, so every tab shows the same one.
final class FolderSidebarContainerViewController: NSViewController {
    let model: FolderModel
    let files: FolderSidebarViewController
    private(set) var search: FolderSearchViewController?
    private let switcher = NSSegmentedControl()
    private let content = NSView()

    init(model: FolderModel) {
        self.model = model
        files = FolderSidebarViewController(model: model)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 600))
        switcher.segmentCount = 2
        switcher.trackingMode = .selectOne
        switcher.segmentDistribution = .fillEqually
        for (segment, (symbol, label)) in [("folder", "Files"), ("magnifyingglass", "Search")].enumerated() {
            switcher.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: label), forSegment: segment)
            switcher.setToolTip(segment == 0 ? "Files (⇧⌘E)" : "Find in Folder (⇧⌘F)", forSegment: segment)
            switcher.setLabel("", forSegment: segment)
        }
        switcher.setAccessibilityLabel("Sidebar")
        switcher.target = self
        switcher.action = #selector(switchMode(_:))
        switcher.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(switcher)
        root.addSubview(content)
        NSLayoutConstraint.activate([
            switcher.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 4),
            switcher.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            switcher.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            content.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 6),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        NotificationCenter.default.addObserver(self, selector: #selector(modeDidChange(_:)), name: .folderSidebarModeDidChange, object: model)
        showMode()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func switchMode(_ sender: NSSegmentedControl) {
        model.sidebarMode = sender.selectedSegment == 1 ? .search : .files
        if model.sidebarMode == .search { search?.focusField(seed: nil) }
    }

    @objc private func modeDidChange(_ notification: Notification) {
        showMode()
    }

    private func showMode() {
        switcher.selectedSegment = model.sidebarMode == .search ? 1 : 0
        let controller: NSViewController
        switch model.sidebarMode {
        case .files:
            controller = files
        case .search:
            if search == nil { search = FolderSearchViewController(model: model) }
            controller = search!
        }
        guard controller.view.superview !== content else { return }
        for child in children where child !== controller { child.view.removeFromSuperview(); child.removeFromParent() }
        addChild(controller)
        controller.view.frame = content.bounds
        controller.view.autoresizingMask = [.width, .height]
        content.addSubview(controller.view)
        if controller === files { files.reloadIfNeeded() }
    }

    /// Find in Folder: shows Search and focuses its field, seeded with `seed` (the editor's selection).
    func focusSearch(seed: String?) {
        model.sidebarMode = .search
        showMode()
        search?.focusField(seed: seed)
    }
}
