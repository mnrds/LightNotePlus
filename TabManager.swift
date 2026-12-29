//
//  TabManager.swift
//  LightNote+
//
//  Created by mnrds
//

import SwiftUI
import Combine
import UniformTypeIdentifiers

enum TextFileEncoding: String, CaseIterable, Codable, Identifiable {
    case utf8
    case utf16
    case utf16LittleEndian
    case utf16BigEndian
    case isoLatin1
    case windowsCP1252
    case macOSRoman

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf16: return "UTF-16"
        case .utf16LittleEndian: return "UTF-16 LE"
        case .utf16BigEndian: return "UTF-16 BE"
        case .isoLatin1: return "ISO Latin-1"
        case .windowsCP1252: return "Windows-1252"
        case .macOSRoman: return "Mac OS Roman"
        }
    }

    var stringEncoding: String.Encoding {
        switch self {
        case .utf8: return .utf8
        case .utf16: return .utf16LittleEndian
        case .utf16LittleEndian: return .utf16LittleEndian
        case .utf16BigEndian: return .utf16BigEndian
        case .isoLatin1: return .isoLatin1
        case .windowsCP1252: return .windowsCP1252
        case .macOSRoman: return .macOSRoman
        }
    }

    static func detect(in data: Data) -> TextFileEncoding {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return .utf8
        }
        if data.starts(with: [0xFF, 0xFE]) {
            return .utf16LittleEndian
        }
        if data.starts(with: [0xFE, 0xFF]) {
            return .utf16BigEndian
        }

        let bytes = Array(data)
        let evenZeroCount = stride(from: 0, to: bytes.count, by: 2)
            .filter { bytes[$0] == 0 }.count
        let oddZeroCount = stride(from: 1, to: bytes.count, by: 2)
            .filter { bytes[$0] == 0 }.count
        let evenByteCount = (bytes.count + 1) / 2
        let oddByteCount = bytes.count / 2
        let evenZeroRatio = evenByteCount == 0 ? 0 : Double(evenZeroCount) / Double(evenByteCount)
        let oddZeroRatio = oddByteCount == 0 ? 0 : Double(oddZeroCount) / Double(oddByteCount)

        if oddZeroCount > 0 && oddZeroRatio >= 0.3 && oddZeroRatio > evenZeroRatio * 2 {
            return .utf16LittleEndian
        }
        if evenZeroCount > 0 && evenZeroRatio >= 0.3 && evenZeroRatio > oddZeroRatio * 2 {
            return .utf16BigEndian
        }

        if String(data: data, encoding: .utf8) != nil {
            return .utf8
        }

        let hasWindowsSpecificCharacters = bytes.contains {
            [0x80, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A,
             0x8B, 0x8C, 0x8E, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97,
             0x98, 0x99, 0x9A, 0x9B, 0x9C, 0x9E, 0x9F].contains($0)
        }
        if hasWindowsSpecificCharacters,
           String(data: data, encoding: .windowsCP1252) != nil {
            return .windowsCP1252
        }
        return .isoLatin1
    }

    func decode(_ data: Data) -> String? {
        var decoded = String(data: data, encoding: stringEncoding)
        if decoded?.first == "\u{FEFF}" {
            decoded?.removeFirst()
        }
        return decoded
    }

    func hasBOM(in data: Data) -> Bool {
        switch self {
        case .utf8:
            return data.starts(with: [0xEF, 0xBB, 0xBF])
        case .utf16, .utf16LittleEndian:
            return data.starts(with: [0xFF, 0xFE])
        case .utf16BigEndian:
            return data.starts(with: [0xFE, 0xFF])
        case .isoLatin1, .windowsCP1252, .macOSRoman:
            return false
        }
    }

    var bom: [UInt8] {
        switch self {
        case .utf8: return [0xEF, 0xBB, 0xBF]
        case .utf16, .utf16LittleEndian: return [0xFF, 0xFE]
        case .utf16BigEndian: return [0xFE, 0xFF]
        case .isoLatin1, .windowsCP1252, .macOSRoman: return []
        }
    }

    var supportsBOM: Bool {
        !bom.isEmpty
    }
}

extension UTType {
    static let markdownText = UTType(filenameExtension: "md", conformingTo: .text) ?? .text
}

/// Shown the first time bold is used in a file or an untitled tab.
struct MarkdownPrompt {
    let tabID: UUID
    let fileName: String
    /// True when the file is already Markdown, so only Notes is offered.
    let isMarkdownFile: Bool
}

@MainActor
final class TabManager: ObservableObject {
    @Published var tabs: [Tab] = []
    @Published var selectedTabIndex: Int = 0
    @Published var pendingCloseTabIndex: Int?
    @Published var markdownPrompt: MarkdownPrompt?
    /// Shown as an alert, so failed opens and saves are never silent.
    @Published var errorMessage: String?
    @Published private(set) var recentFiles: [URL] = []
    private let maximumRecentFiles = 10
    private var tabsResolvingConflict: Set<UUID> = []
    private var autosaveWorkItems: [UUID: DispatchWorkItem] = [:]
    private let autosaveDelay: TimeInterval = 30
    private let sessionSaveDelay: TimeInterval = 1
    private var hasSessionStateChanged = false
    private let sessionStorageKey = "previousSession"
    private let formattedFilesKey = "textEditor.formattedFiles"
    private let maximumFormattedFiles = 500
    private var sessionSaveWorkItem: DispatchWorkItem?
    private var terminationObserver: NSObjectProtocol?

    init() {
        tabs = [Tab(content: "", fileURL: nil, isEdited: false)]
        recentFiles = Array(
            NSDocumentController.shared.recentDocumentURLs.prefix(maximumRecentFiles)
        )
        restorePreviousSession()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveCurrentSession()
            }
        }
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    private func reportError(_ message: String) {
        errorMessage = errorMessage.map { "\($0)\n\n\(message)" } ?? message
    }

    func newTab() {
        markSessionStateChanged()
        let newTab = Tab(content: "", fileURL: nil, isEdited: false)
        tabs.append(newTab)
        selectedTabIndex = tabs.count - 1
    }

    private func restorePreviousSession() {
        guard let previousSession = loadPreviousSession(),
              !previousSession.tabs.isEmpty else { return }

        tabs = previousSession.tabs.map(restoreTab)
        selectedTabIndex = min(max(previousSession.selectedTabIndex, 0), tabs.count - 1)

        for tab in tabs where tab.isEdited && tab.fileModificationDate != nil {
            scheduleAutosave(for: tab)
        }
    }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        guard !tabs[index].isEdited else {
            pendingCloseTabIndex = index
            return
        }

        removeTab(at: index)
    }

    func discardChangesAndCloseTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        tabs[index].isEdited = false
        removeTab(at: index)
    }

    private func removeTab(at index: Int) {
        pendingCloseTabIndex = nil
        markSessionStateChanged()
        cancelAutosave(for: tabs[index].id)
        stopSecurityScopedAccess(for: tabs[index])

        if tabs.count == 1 {
            tabs[0] = Tab(content: "", fileURL: nil, isEdited: false)
            selectedTabIndex = 0
        } else {
            tabs.remove(at: index)
            if selectedTabIndex >= index {
                selectedTabIndex = max(0, selectedTabIndex - 1)
            }
        }
    }

    func closeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        closeTab(at: index)
    }

    /// Called after bold was added to the current tab. Offers Markdown and
    /// Notes only the first time for the same file or untitled tab.
    func formattingApplied() {
        guard tabs.indices.contains(selectedTabIndex),
              !tabs[selectedTabIndex].usesFormatting else { return }
        tabs[selectedTabIndex].usesFormatting = true
        markSessionStateChanged()

        let tab = tabs[selectedTabIndex]
        if let fileURL = tab.fileURL {
            rememberFormatting(for: fileURL)
        }
        markdownPrompt = MarkdownPrompt(
            tabID: tab.id,
            fileName: tab.displayName,
            isMarkdownFile: tab.isMarkdownFile
        )
    }

    private func hasRememberedFormatting(for url: URL) -> Bool {
        let paths = UserDefaults.standard.stringArray(forKey: formattedFilesKey) ?? []
        return paths.contains(url.standardizedFileURL.path)
    }

    private func rememberFormatting(for url: URL) {
        let path = url.standardizedFileURL.path
        var paths = UserDefaults.standard.stringArray(forKey: formattedFilesKey) ?? []
        guard !paths.contains(path) else { return }
        paths.append(path)
        UserDefaults.standard.set(
            Array(paths.suffix(maximumFormattedFiles)),
            forKey: formattedFilesKey
        )
    }

    /// Saves the tab as a Markdown file and returns its URL. Files that are
    /// already Markdown are saved in place; others go through the save panel.
    func saveTabAsMarkdown(id: UUID, untitledDirectory: URL? = nil) async -> URL? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let didSave = tabs[index].isMarkdownFile
            ? await saveTab(at: index)
            : await saveTabAs(at: index, asMarkdown: true, untitledDirectory: untitledDirectory)
        guard didSave else { return nil }
        return tabs.first(where: { $0.id == id })?.fileURL
    }

    func closeCurrentTab() {
        closeTab(at: selectedTabIndex)
    }

    func selectTab(at index: Int) {
        guard index < tabs.count else { return }
        if selectedTabIndex != index {
            markSessionStateChanged()
        }
        selectedTabIndex = index
    }

    /// Selects the next (+1) or previous (-1) tab, wrapping around.
    func selectAdjacentTab(offset: Int) {
        guard tabs.count > 1 else { return }
        selectTab(at: (selectedTabIndex + offset + tabs.count) % tabs.count)
    }

    /// True when there is nothing to close but one empty untitled tab.
    var hasOnlyEmptyTab: Bool {
        tabs.count == 1 && tabs[0].fileURL == nil && tabs[0].content.isEmpty
    }

    func getCurrentTab() -> Tab? {
        guard selectedTabIndex < tabs.count else { return nil }
        return tabs[selectedTabIndex]
    }

    func saveCurrentTab(with encoding: TextFileEncoding) async -> Bool {
        guard tabs.indices.contains(selectedTabIndex) else { return false }

        tabs[selectedTabIndex].encoding = encoding
        if !encoding.supportsBOM {
            tabs[selectedTabIndex].hasBOM = false
        }
        tabs[selectedTabIndex].isEdited = true
        markSessionStateChanged()
        return await saveTab(at: selectedTabIndex)
    }

    func reopenTab(id tabID: UUID, with encoding: TextFileEncoding) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }),
              let fileURL = tabs[index].fileURL else { return }

        let didStartAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let initialModificationDate = try? modificationDate(for: fileURL)
            let data = try Data(contentsOf: fileURL)
            guard let content = encoding.decode(data) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            let finalModificationDate = try? modificationDate(for: fileURL)
            if let initialModificationDate,
               let finalModificationDate,
               initialModificationDate != finalModificationDate {
                throw AutosaveError.fileChangedOutsideApp
            }
            tabs[index].content = content
            tabs[index].encoding = encoding
            tabs[index].hasBOM = encoding.hasBOM(in: data)
            tabs[index].isEdited = false
            tabs[index].isAutosavePaused = false
            tabs[index].fileModificationDate =
                initialModificationDate == finalModificationDate ? initialModificationDate : nil
            cancelAutosave(for: tabID)
            markSessionStateChanged()
        } catch {
            reportError("Unable to reopen \(tabs[index].displayName) as \(encoding.displayName): \(error.localizedDescription)")
        }
    }

    func saveCurrentTab() async -> Bool {
        await saveTab(at: selectedTabIndex)
    }

    func saveTab(at index: Int) async -> Bool {
        guard tabs.indices.contains(index) else { return false }
        let tab = tabs[index]
        guard tab.fileURL != nil else {
            return await saveTabAs(at: index)
        }
        if hasChangedOnDisk(tab) {
            guard await resolveConflict(for: tab.id) == .replace else { return false }
        }
        return writeTab(id: tab.id)
    }

    @discardableResult
    private func writeTab(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let fileURL = tabs[index].fileURL else { return false }
        do {
            try write(tabs[index], to: fileURL)
            tabs[index].isEdited = false
            tabs[index].isAutosavePaused = false
            updateModificationDate(for: index, at: fileURL)
            cancelAutosave(for: id)
            markSessionStateChanged()
            return true
        } catch {
            reportError("Unable to save \(tabs[index].displayName): \(error.localizedDescription)")
            return false
        }
    }

    private func hasChangedOnDisk(_ tab: Tab) -> Bool {
        guard let fileURL = tab.fileURL,
              let knownDate = tab.fileModificationDate,
              let currentDate = try? modificationDate(for: fileURL) else { return false }
        return currentDate != knownDate
    }

    private enum ConflictChoice {
        case replace
        case reload
        case cancel
    }

    /// Asks what to do when a file was changed by another app. Reloading is
    /// done here; the caller writes the file when the answer is `.replace`.
    private func resolveConflict(for tabID: UUID) async -> ConflictChoice {
        guard tabsResolvingConflict.insert(tabID).inserted else { return .cancel }
        defer { tabsResolvingConflict.remove(tabID) }
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return .cancel }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(tab.displayName) was changed by another app"
        alert.informativeText = "Replace the file with your version, or reload it and lose the unsaved changes in this tab?"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Reload")

        let response: NSApplication.ModalResponse
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }

        switch response {
        case .alertSecondButtonReturn:
            return .replace
        case .alertThirdButtonReturn:
            reopenTab(id: tabID, with: tab.encoding)
            return .reload
        default:
            // Do not ask again on every autosave; saving manually still asks.
            if let index = tabs.firstIndex(where: { $0.id == tabID }) {
                tabs[index].isAutosavePaused = true
            }
            return .cancel
        }
    }

    func saveCurrentTabAs() async -> Bool {
        await saveTabAs(at: selectedTabIndex)
    }

    private func saveTabAs(
        at index: Int,
        asMarkdown: Bool = false,
        untitledDirectory: URL? = nil
    ) async -> Bool {
        guard tabs.indices.contains(index) else { return false }
        let tabID = tabs[index].id
        let tab = tabs[index]

        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = asMarkdown
            ? [.markdownText]
            : [.text, .sourceCode, .markdownText]
        savePanel.title = asMarkdown ? "Save as Markdown" : "Save File"
        if tab.fileURL == nil, let untitledDirectory {
            savePanel.directoryURL = untitledDirectory
        }
        savePanel.nameFieldLabel = "File name:"
        let recognizedExtensions: Set<String> = [
            "html", "htm", "xhtml", "css", "php", "js", "ts", "py",
            "swift", "json", "md", "markdown", "xml"
        ]
        let currentExtension = tab.fileURL?.pathExtension.lowercased()
        // Untitled tabs that use bold default to Markdown.
        let defaultExtension = tab.fileURL == nil && tab.usesFormatting ? "md" : "txt"
        let saveExtension = asMarkdown ? "md" : currentExtension.flatMap {
            recognizedExtensions.contains($0) ? $0 : nil
        } ?? defaultExtension
        let baseName = tab.fileURL?.deletingPathExtension().lastPathComponent ?? "Untitled"
        savePanel.nameFieldStringValue = "\(baseName).\(saveExtension)"

        let response = await savePanel.begin()
        guard response == .OK,
              let url = savePanel.url,
              let current = tabs.firstIndex(where: { $0.id == tabID }) else { return false }
        let currentTab = tabs[current]

        let hasSecurityScopedAccess = url.startAccessingSecurityScopedResource()
        do {
            try write(currentTab, to: url)
            stopSecurityScopedAccess(for: currentTab)
            tabs[current].fileURL = url
            tabs[current].isEdited = false
            tabs[current].isAutosavePaused = false
            noteRecentFile(url)
            tabs[current].hasSecurityScopedAccess = hasSecurityScopedAccess
            if currentTab.usesFormatting {
                rememberFormatting(for: url)
            }
            updateModificationDate(for: current, at: url)
            cancelAutosave(for: tabID)
            markSessionStateChanged()
            return true
        } catch {
            if hasSecurityScopedAccess {
                url.stopAccessingSecurityScopedResource()
            }
            reportError("Unable to save \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    func openFile() async {
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [.text, .sourceCode, .markdownText]
        openPanel.title = "Open File"
        openPanel.allowsMultipleSelection = true

        guard await openPanel.begin() == .OK else { return }
        for url in openPanel.urls {
            await openFile(at: url)
        }
    }

    private func noteRecentFile(_ url: URL) {
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        let otherFiles = recentFiles.filter { $0.standardizedFileURL != url.standardizedFileURL }
        recentFiles = Array(([url] + otherFiles).prefix(maximumRecentFiles))
    }

    func clearRecentFiles() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentFiles = []
    }

    func openFile(at url: URL) async {
        guard url.isFileURL else {
            print("Error opening dropped item: expected a file URL")
            return
        }

        let standardizedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existingIndex = tabs.firstIndex(where: {
            $0.fileURL?.standardizedFileURL.resolvingSymlinksInPath() == standardizedURL
        }) {
            selectTab(at: existingIndex)
            noteRecentFile(url)
            return
        }

        let hasSecurityScopedAccess = url.startAccessingSecurityScopedResource()
        do {
            let initialModificationDate = try? modificationDate(for: url)
            let data = try Data(contentsOf: url)
            let encoding = TextFileEncoding.detect(in: data)
            guard let content = encoding.decode(data) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            let finalModificationDate = try? modificationDate(for: url)
            if let initialModificationDate,
               let finalModificationDate,
               initialModificationDate != finalModificationDate {
                throw AutosaveError.fileChangedOutsideApp
            }
            let fileModificationDate = initialModificationDate == finalModificationDate
                ? initialModificationDate
                : nil
            if fileModificationDate == nil {
                print("Autosave disabled for \(url.lastPathComponent): unable to establish a stable modification date")
            }
            let newTab = Tab(
                content: content,
                fileURL: url,
                isEdited: false,
                hasSecurityScopedAccess: hasSecurityScopedAccess,
                encoding: encoding,
                fileModificationDate: fileModificationDate,
                hasBOM: encoding.hasBOM(in: data),
                usesFormatting: hasRememberedFormatting(for: url)
            )
            markSessionStateChanged()
            noteRecentFile(url)
            let emptyUntitledIndex = tabs.indices.first(where: {
                tabs[$0].fileURL == nil &&
                !tabs[$0].isEdited &&
                tabs[$0].content.isEmpty
            })
            let targetIndex = tabs.indices.contains(selectedTabIndex) &&
                tabs[selectedTabIndex].fileURL == nil &&
                !tabs[selectedTabIndex].isEdited &&
                tabs[selectedTabIndex].content.isEmpty
                ? selectedTabIndex
                : emptyUntitledIndex

            if let targetIndex {
                tabs[targetIndex] = newTab
                selectedTabIndex = targetIndex
            } else {
                tabs.append(newTab)
                selectedTabIndex = tabs.count - 1
            }
        } catch {
            if hasSecurityScopedAccess {
                url.stopAccessingSecurityScopedResource()
            }
            reportError("Unable to open \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Takes the tab's ID, because the selection may already have changed when
    /// the editor delivers its last edit.
    func updateContent(ofTab tabID: UUID, to newContent: String) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }),
              tabs[index].content != newContent else { return }
        tabs[index].content = newContent
        tabs[index].isEdited = true
        markSessionStateChanged()
        scheduleAutosave(for: tabs[index])
    }

    private func scheduleAutosave(for tab: Tab) {
        cancelAutosave(for: tab.id)
        guard tab.fileURL != nil, !tab.isAutosavePaused else { return }

        let workItem = DispatchWorkItem { [weak self] in
            self?.autosave(tabID: tab.id)
        }

        autosaveWorkItems[tab.id] = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + autosaveDelay,
            execute: workItem
        )
    }

    private func autosave(tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }),
              tabs[index].isEdited,
              let fileURL = tabs[index].fileURL else { return }
        guard let expectedModificationDate = tabs[index].fileModificationDate else {
            cancelAutosave(for: tabID)
            print("Autosave skipped for \(tabs[index].displayName): no saved modification date")
            return
        }

        do {
            var coordinationError: NSError?
            var writeError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: fileURL,
                options: .forReplacing,
                error: &coordinationError
            ) { coordinatedURL in
                do {
                    guard try modificationDate(for: coordinatedURL) == expectedModificationDate else {
                        throw AutosaveError.fileChangedOutsideApp
                    }
                    try write(tabs[index], to: coordinatedURL)
                    updateModificationDate(for: index, at: coordinatedURL)
                    tabs[index].isEdited = false
                } catch {
                    writeError = error
                }
            }
            if let coordinationError {
                throw coordinationError
            }
            if let writeError {
                throw writeError
            }
            cancelAutosave(for: tabID)
            markSessionStateChanged()
        } catch AutosaveError.fileChangedOutsideApp {
            cancelAutosave(for: tabID)
            Task {
                if await resolveConflict(for: tabID) == .replace {
                    writeTab(id: tabID)
                }
            }
        } catch {
            cancelAutosave(for: tabID)
            // Report once; autosave resumes after the next successful save.
            tabs[index].isAutosavePaused = true
            reportError("Unable to autosave \(tabs[index].displayName): \(error.localizedDescription)")
        }
    }

    private func cancelAutosave(for tabID: UUID) {
        autosaveWorkItems[tabID]?.cancel()
        autosaveWorkItems[tabID] = nil
    }

    private func stopSecurityScopedAccess(for tab: Tab) {
        guard tab.hasSecurityScopedAccess, let fileURL = tab.fileURL else { return }
        fileURL.stopAccessingSecurityScopedResource()
    }

    private func modificationDate(for url: URL) throws -> Date {
        // URL caches resource values, so a date read right after a write in the
        // same run loop pass would otherwise be the old one.
        var url = url
        url.removeAllCachedResourceValues()
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        guard let date = values.contentModificationDate else {
            throw AutosaveError.modificationDateUnavailable
        }
        return date
    }

    private func updateModificationDate(for index: Int, at url: URL) {
        do {
            tabs[index].fileModificationDate = try modificationDate(for: url)
        } catch {
            tabs[index].fileModificationDate = nil
            print("Unable to track file modification date for \(url.lastPathComponent): \(error)")
        }
    }

    private func write(_ tab: Tab, to url: URL) throws {
        guard let data = tab.content.data(using: tab.encoding.stringEncoding) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        var outputData = data
        if tab.hasBOM, tab.encoding.supportsBOM {
            outputData.insert(contentsOf: tab.encoding.bom, at: 0)
        }
        try outputData.write(to: url, options: .atomic)
    }

    private func loadPreviousSession() -> SessionSnapshot? {
        do {
            let sessionURL = try sessionFileURL()
            if FileManager.default.fileExists(atPath: sessionURL.path) {
                let data = try Data(contentsOf: sessionURL)
                return try JSONDecoder().decode(SessionSnapshot.self, from: data)
            }

            guard let legacyData = UserDefaults.standard.data(forKey: sessionStorageKey) else {
                return nil
            }
            return try JSONDecoder().decode(SessionSnapshot.self, from: legacyData)
        } catch {
            print("Error restoring previous session: \(error)")
            return nil
        }
    }

    private func saveCurrentSession() {
        guard hasSessionStateChanged else { return }

        do {
            let snapshot = SessionSnapshot(
                tabs: tabs.map { tab in
                    return SavedTab(
                        content: tab.content,
                        fileURL: tab.fileURL?.absoluteString,
                        fileBookmark: bookmarkData(for: tab.fileURL),
                        fileModificationDate: tab.fileModificationDate,
                        hasBOM: tab.hasBOM,
                        usesFormatting: tab.usesFormatting,
                        isEdited: tab.isEdited,
                        encoding: tab.encoding
                    )
                },
                selectedTabIndex: selectedTabIndex
            )
            let data = try JSONEncoder().encode(snapshot)
            let sessionURL = try sessionFileURL()
            try FileManager.default.createDirectory(
                at: sessionURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: nil
            )
            try data.write(to: sessionURL, options: .atomic)
            UserDefaults.standard.removeObject(forKey: sessionStorageKey)
            hasSessionStateChanged = false
            sessionSaveWorkItem = nil
        } catch {
            print("Error saving session: \(error)")
        }
    }

    private func bookmarkData(for url: URL?) -> Data? {
        guard let url else { return nil }
        do {
            return try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            print("Error saving security-scoped bookmark for \(url.lastPathComponent): \(error)")
            return nil
        }
    }

    private func sessionFileURL() throws -> URL {
        let applicationSupportURL = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let applicationDirectory = Bundle.main.bundleIdentifier ?? "LightNotePlus"
        return applicationSupportURL
            .appendingPathComponent(applicationDirectory, isDirectory: true)
            .appendingPathComponent("previous-session.json")
    }

    private func restoreTab(_ savedTab: SavedTab) -> Tab {
        var fileURL = savedTab.fileURL.flatMap { URL(string: $0) }
        var hasSecurityScopedAccess = false
        let encoding = savedTab.encoding ?? .utf8

        if let bookmark = savedTab.fileBookmark {
            do {
                var isStale = false
                let bookmarkedURL = try URL(
                    resolvingBookmarkData: bookmark,
                    options: [.withSecurityScope, .withoutUI],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
                fileURL = bookmarkedURL
                hasSecurityScopedAccess = bookmarkedURL.startAccessingSecurityScopedResource()
                if isStale {
                    print("Session bookmark is stale for \(bookmarkedURL.lastPathComponent)")
                }
            } catch {
                print("Error restoring security-scoped file access: \(error)")
            }
        }

        var content = savedTab.content
        var isEdited = savedTab.isEdited
        var modificationDate = savedTab.fileModificationDate
        var isAutosavePaused = false
        var hasBOM: Bool
        if let savedHasBOM = savedTab.hasBOM {
            hasBOM = savedHasBOM
        } else if let fileURL, let data = try? Data(contentsOf: fileURL) {
            hasBOM = encoding.hasBOM(in: data)
        } else {
            hasBOM = false
        }

        // Tabs without unsaved edits show the file as it is now, not as it was
        // when the app quit.
        if !savedTab.isEdited, let fileURL {
            if let data = try? Data(contentsOf: fileURL), let text = encoding.decode(data) {
                content = text
                hasBOM = encoding.hasBOM(in: data)
                modificationDate = try? self.modificationDate(for: fileURL)
            } else if !content.isEmpty {
                // The file is missing or unreadable: this may be the only copy.
                isEdited = true
                isAutosavePaused = true
            }
        }

        return Tab(
            content: content,
            fileURL: fileURL,
            isEdited: isEdited,
            hasSecurityScopedAccess: hasSecurityScopedAccess,
            encoding: encoding,
            fileModificationDate: modificationDate,
            hasBOM: hasBOM,
            isAutosavePaused: isAutosavePaused,
            usesFormatting: savedTab.usesFormatting == true
                || fileURL.map(hasRememberedFormatting(for:)) == true
        )
    }

    private func markSessionStateChanged() {
        hasSessionStateChanged = true
        sessionSaveWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.saveCurrentSession()
        }
        sessionSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + sessionSaveDelay,
            execute: workItem
        )
    }

    private enum AutosaveError: LocalizedError {
        case fileChangedOutsideApp
        case modificationDateUnavailable

        var errorDescription: String? {
            switch self {
            case .fileChangedOutsideApp:
                return "The file changed outside the app; autosave was skipped to avoid overwriting it."
            case .modificationDateUnavailable:
                return "The file modification date is unavailable."
            }
        }
    }

    private struct SessionSnapshot: Codable {
        let tabs: [SavedTab]
        let selectedTabIndex: Int
    }

    private struct SavedTab: Codable {
        let content: String
        let fileURL: String?
        var fileBookmark: Data? = nil
        var fileModificationDate: Date? = nil
        var hasBOM: Bool? = nil
        var usesFormatting: Bool? = nil
        let isEdited: Bool
        let encoding: TextFileEncoding?
    }
}

struct Tab: Identifiable {
    let id = UUID()
    var content: String {
        didSet { revision &+= 1 }
    }
    /// Changes whenever the content does; cheaper to compare than the text.
    private(set) var revision = 0
    var fileURL: URL?
    var isEdited: Bool
    var hasSecurityScopedAccess = false
    var encoding: TextFileEncoding = .utf8
    var fileModificationDate: Date? = nil
    var hasBOM: Bool = false
    /// Set after a failed autosave or a cancelled conflict, until the next save.
    var isAutosavePaused = false
    /// Bold has been used here, so the Markdown prompt was already shown.
    var usesFormatting = false

    var isMarkdownFile: Bool {
        ["md", "markdown"].contains(fileURL?.pathExtension.lowercased() ?? "")
    }

    /// Bold is limited to text files; ** would break source code.
    var supportsBold: Bool {
        guard let fileURL else { return true }
        return fileURL.pathExtension.isEmpty || NoteFileType.isSupported(fileURL)
    }

    var displayName: String {
        if let url = fileURL {
            return url.lastPathComponent
        } else {
            return "Untitled"
        }
    }
}
