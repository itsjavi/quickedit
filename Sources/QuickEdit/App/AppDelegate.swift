import AppKit
import Sparkle

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var settings: AppSettings { .shared }
    private var settingsWindow: NSWindow?

    /// Checks the update feed and installs new versions (Sparkle, decision-7). Only release builds with a feed and a
    /// public key have one; it starts a moment after launch so its first-run question never races document windows.
    let updater: SPUStandardUpdaterController? = {
        let info = Bundle.main.infoDictionary ?? [:]
        guard !AppVariant.isBackground, info["SUFeedURL"] != nil, info["SUPublicEDKey"] != nil else { return nil }
        return SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    }()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The first NSDocumentController made becomes the shared one: ours also opens folders.
        _ = DocumentController()
        // Folders before AppKit restores documents, so restored files rejoin their folder's tab group.
        if !AppVariant.isBackground {
            for url in FolderRegistry.rememberedFolders { _ = FolderRegistry.model(for: url) }
        }
        if AppVariant.isBackground { NSApp.setActivationPolicy(.accessory) }
        NSApp.mainMenu = MainMenu.make()
        settings.applyAppearance()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL, DocumentController.isFolder(url) {
                FolderOpener.openFolder(url)
            } else if url.isFileURL {
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                    if let error, Dialogs.shouldPresent(error) { NSApp.presentError(error) }
                }
            } else if url.scheme == AppVariant.urlScheme {
                URLCommandHandler.handle(url)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [updater] in updater?.startUpdater() }
        // Restored folders whose files didn't come back get their placeholder tab.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated {
                for model in FolderRegistry.folders where FolderRegistry.windows(of: model).isEmpty {
                    FolderOpener.showPlaceholder(for: model)
                }
            }
        }
    }

    @objc func quickOpen(_ sender: Any?) {
        QuickOpenController.show(in: NSApp.keyWindow ?? NSApp.mainWindow)
    }

    // MARK: Find in Folder (decision-9)

    /// The folder window in front and its sidebar.
    private var frontFolderSplit: (model: FolderModel, split: FolderSplitViewController)? {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let model = QuickOpenController.folder(of: window),
              let split = window.contentViewController as? FolderSplitViewController else { return nil }
        return (model, split)
    }

    /// ⇧⌘F: Search in the sidebar, seeded with the editor's one-line selection.
    @objc func findInFolder(_ sender: Any?) {
        guard let (_, split) = frontFolderSplit else { return }
        split.revealSidebar()
        split.container.focusSearch(seed: selectedTextForSearch())
    }

    /// ⌥⇧⌘F: the same with the replace field shown.
    @objc func replaceInFolder(_ sender: Any?) {
        guard let (model, split) = frontFolderSplit else { return }
        model.search.showsReplace = true
        model.search.queryDidChange(from: nil)
        split.revealSidebar()
        split.container.focusSearch(seed: selectedTextForSearch())
    }

    /// ⇧⌘E: the file tree.
    @objc func showFolderFiles(_ sender: Any?) {
        guard let (model, split) = frontFolderSplit else { return }
        split.revealSidebar()
        model.sidebarMode = .files
    }

    /// F4 / ⇧F4: the next or previous search result, opened with the keyboard staying where it is.
    @objc func nextFolderSearchResult(_ sender: Any?) { frontFolderSplit?.model.search.step(by: 1) }
    @objc func previousFolderSearchResult(_ sender: Any?) { frontFolderSplit?.model.search.step(by: -1) }

    private func selectedTextForSearch() -> String? {
        guard let textView = (NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder as? NSTextView,
              textView is EditorTextView else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0, range.length <= 200 else { return nil }
        let text = (textView.string as NSString).substring(with: range)
        return text.contains(where: \.isNewline) ? nil : text
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updater?.checkForUpdates(sender)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        !AppVariant.isBackground
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Commands

    /// ⌘T and the tab bar's + button: a new untitled document, which joins the current window as a tab.
    @objc func newWindowForTab(_ sender: Any?) {
        NSDocumentController.shared.newDocument(sender)
    }

    @objc func showFileTypes(_ sender: Any?) {
        SettingsNavigation.shared.tab = .fileTypes
        showSettings(sender)
    }

    @objc func showSettings(_ sender: Any?) {
        let window = settingsWindow ?? SettingsWindow.make()
        settingsWindow = window
        if AppVariant.isBackground {
            window.orderBack(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc func toggleLineNumbers(_ sender: Any?) { settings.showLineNumbers.toggle() }
    @objc func toggleInvisibles(_ sender: Any?) { settings.showInvisibles.toggle() }
    @objc func toggleWrapLines(_ sender: Any?) { settings.wrapLines.toggle() }
    @objc func toggleCurrentLineHighlight(_ sender: Any?) { settings.highlightCurrentLine.toggle() }
    @objc func toggleStatusBar(_ sender: Any?) { settings.showStatusBar.toggle() }

    @objc func setAppearanceMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = AppearanceMode(rawValue: raw) { settings.appearance = mode }
    }

    @objc func makeTextBigger(_ sender: Any?) { settings.fontSize = min(settings.fontSize + 1, AppSettings.fontSizes.upperBound) }
    @objc func makeTextSmaller(_ sender: Any?) { settings.fontSize = max(settings.fontSize - 1, AppSettings.fontSizes.lowerBound) }
    @objc func makeTextActualSize(_ sender: Any?) { settings.fontSize = 13 }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(checkForUpdates(_:)): return updater?.updater.canCheckForUpdates ?? false
        case #selector(quickOpen(_:)), #selector(findInFolder(_:)), #selector(replaceInFolder(_:)), #selector(showFolderFiles(_:)):
            return (NSApp.keyWindow ?? NSApp.mainWindow).flatMap(QuickOpenController.folder(of:)) != nil
        case #selector(nextFolderSearchResult(_:)), #selector(previousFolderSearchResult(_:)):
            return frontFolderSplit.map { !$0.model.search.files.isEmpty } ?? false
        case #selector(toggleLineNumbers(_:)): menuItem.state = settings.showLineNumbers ? .on : .off
        case #selector(toggleInvisibles(_:)): menuItem.state = settings.showInvisibles ? .on : .off
        case #selector(toggleWrapLines(_:)): menuItem.state = settings.wrapLines ? .on : .off
        case #selector(toggleCurrentLineHighlight(_:)): menuItem.state = settings.highlightCurrentLine ? .on : .off
        case #selector(toggleStatusBar(_:)): menuItem.state = settings.showStatusBar ? .on : .off
        case #selector(setAppearanceMode(_:)):
            menuItem.state = (menuItem.representedObject as? String) == settings.appearance.rawValue ? .on : .off
        default: break
        }
        return true
    }
}
