//  LightNote+/
//  This is the text editor app inside LightNote+
//  Original main program file.
//
// Created by mnrds
//

import SwiftUI
import Combine
import UniformTypeIdentifiers
import AppKit

extension EnvironmentValues {
    /// False for the pane ContentView keeps alive but hidden (opacity 0).
    /// AppKit-backed editors use it to hide their NSView, because a view that
    /// is only transparent still shows its I-beam cursor and can take clicks.
    @Entry var isPaneActive = true
}

struct ContentView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var tabManager: TabManager
    @EnvironmentObject private var notesWorkspace: NotesWorkspaceModel
    @State private var isTargeted = false
    @AppStorage("showsNotesView") private var showsNotesView = AppOpeningView.startsInNotes

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView(showsNotesView: $showsNotesView)
                .environmentObject(themeManager)
                .environmentObject(tabManager)

            ZStack {
                NoteView(model: notesWorkspace)
                    .environmentObject(themeManager)
                    .environment(\.isPaneActive, showsNotesView)
                    .opacity(showsNotesView ? 1 : 0)
                    .allowsHitTesting(showsNotesView)
                    .accessibilityHidden(!showsNotesView)
                    .zIndex(showsNotesView ? 1 : 0)

                VStack(spacing: 0) {
                    TabBarView()
                        .environmentObject(themeManager)
                        .environmentObject(tabManager)

                    EditorView()
                        .environmentObject(themeManager)
                        .environmentObject(tabManager)
                }
                .environment(\.isPaneActive, !showsNotesView)
                .opacity(showsNotesView ? 0 : 1)
                .allowsHitTesting(!showsNotesView)
                .accessibilityHidden(showsNotesView)
                .zIndex(showsNotesView ? 0 : 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 400, minHeight: 300)
        .background(themeManager.colors.background)
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(
                        themeManager.colors.tabSelected,
                        style: StrokeStyle(lineWidth: 3, dash: [8])
                    )
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(
            of: [UTType.fileURL],
            isTargeted: $isTargeted,
            perform: handleFileDrop
        )
        // Runs once per app session, not every time a window or this view appears.
        .onAppear(perform: notesWorkspace.loadWorkspaceIfNeeded)
        .onChange(of: showsNotesView) { _, isShowingNotes in
            if !isShowingNotes {
                notesWorkspace.saveCurrentNote()
            }
            if let window = NSApp.keyWindow {
                window.endEditing(for: nil)
                window.makeFirstResponder(nil)
            }
        }
        .alert(
            "Save changes before closing?",
            isPresented: Binding(
                get: { tabManager.pendingCloseTabIndex != nil },
                set: { isPresented in
                    if !isPresented {
                        tabManager.pendingCloseTabIndex = nil
                    }
                }
            )
        ) {
            if let index = tabManager.pendingCloseTabIndex,
               tabManager.tabs.indices.contains(index) {
                let tabID = tabManager.tabs[index].id
                Button("Save") {
                    Task {
                        // Tabs may move while a save panel is open.
                        if await tabManager.saveTab(at: index) {
                            tabManager.closeTab(id: tabID)
                        }
                    }
                }
                Button("Don't Save", role: .destructive) {
                    tabManager.discardChangesAndCloseTab(at: index)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let index = tabManager.pendingCloseTabIndex,
               tabManager.tabs.indices.contains(index) {
                Text("Do you want to save changes to \(tabManager.tabs[index].displayName) before closing?")
            }
        }
        .alert(
            "Text Editor",
            isPresented: Binding(
                get: { tabManager.errorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        tabManager.errorMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(tabManager.errorMessage ?? "")
        }
        // Files opened from Finder go to the existing window.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL(perform: openInTextEditor)
        .alert(
            tabManager.markdownPrompt?.isMarkdownFile == true
                ? "Continue in Notes?"
                : "Save as Markdown?",
            isPresented: Binding(
                get: { tabManager.markdownPrompt != nil },
                set: { isPresented in
                    if !isPresented {
                        tabManager.markdownPrompt = nil
                    }
                }
            ),
            presenting: tabManager.markdownPrompt
        ) { prompt in
            if prompt.isMarkdownFile {
                Button("Save and Open in Notes") { openInNotes(prompt) }
                Button("Stay in Text Editor", role: .cancel) {}
            } else {
                Button("Save as .md") {
                    Task { _ = await tabManager.saveTabAsMarkdown(id: prompt.tabID) }
                }
                Button("Save as .md and Open in Notes") { openInNotes(prompt) }
                Button("Not Now", role: .cancel) {}
            }
        } message: { prompt in
            if prompt.isMarkdownFile {
                Text("Notes has a preview and more formatting tools for \(prompt.fileName).")
            } else {
                Text("Bold text is stored as Markdown (**text**). Save \(prompt.fileName) as an .md file, and continue in Notes if you want a preview and more formatting tools.")
            }
        }
    }

    /// Moves the tab's file to Notes. The text editor tab closes, so the same
    /// file is not edited in two places.
    private func openInNotes(_ prompt: MarkdownPrompt) {
        Task {
            guard let url = await tabManager.saveTabAsMarkdown(
                id: prompt.tabID,
                untitledDirectory: notesWorkspace.rootURL
            ), notesWorkspace.openFile(at: url) else { return }
            tabManager.closeTab(id: prompt.tabID)
            showsNotesView = true
        }
    }

    private func openInTextEditor(_ url: URL) {
        showsNotesView = false
        Task { await tabManager.openFile(at: url) }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileURLType = UTType.fileURL.identifier
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(fileURLType)
        }
        guard !fileProviders.isEmpty else { return false }

        for provider in fileProviders {
            provider.loadItem(forTypeIdentifier: fileURLType, options: nil) { item, error in
                if let error {
                    print("Error loading dropped file: \(error)")
                    return
                }

                let url = (item as? URL) ?? (item as? Data).flatMap {
                    URL(dataRepresentation: $0, relativeTo: nil)
                }
                guard let url else {
                    print("Error loading dropped file: invalid file URL")
                    return
                }

                Task { @MainActor in
                    openInTextEditor(url)
                }
            }
        }

        return true
    }
}

struct ToolbarView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var tabManager: TabManager
    @Binding var showsNotesView: Bool

    var body: some View {
        HStack {
            if !showsNotesView {
                Button(action: { Task { await tabManager.openFile() } }) {
                    Image(systemName: "folder")
                        .foregroundColor(themeManager.colors.text)
                }
                .buttonStyle(.plain)
                .help("Open")
                .accessibilityLabel("Open File")

                Button(action: { Task { await tabManager.saveCurrentTab() } }) {
                    Image(systemName: "square.and.arrow.down")
                        .foregroundColor(themeManager.colors.text)
                }
                .buttonStyle(.plain)
                .help("Save")
                .accessibilityLabel("Save")

                Button(action: { Task { await tabManager.saveCurrentTabAs() } }) {
                    Image(systemName: "square.and.pencil")
                        .foregroundColor(themeManager.colors.text)
                }
                .buttonStyle(.plain)
                .help("Save As")
                .accessibilityLabel("Save As")

                Button(action: { tabManager.newTab() }) {
                    Image(systemName: "plus")
                        .foregroundColor(themeManager.colors.text)
                }
                .buttonStyle(.plain)
                .help("New Tab")
                .accessibilityLabel("New Tab")

                Button(action: { tabManager.closeCurrentTab() }) {
                    Image(systemName: "xmark")
                        .foregroundColor(themeManager.colors.text)
                }
                .buttonStyle(.plain)
                .help("Close Tab")
                .accessibilityLabel("Close Tab")
            }

            Spacer()

            Button {
                showsNotesView.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.left.arrow.right")
                    Text(showsNotesView ? "Switch to Text Editor" : "Switch to Notes")
                }
                .foregroundColor(themeManager.colors.text)
            }
            .buttonStyle(.plain)
            .help(showsNotesView ? "Switch to Text Editor" : "Switch to Notes")
            .accessibilityLabel(showsNotesView ? "Switch to Text Editor" : "Switch to Notes")

            Button(action: { themeManager.toggleTheme() }) {
                Image(systemName: themeManager.currentTheme == .light ? "moon.fill" : "sun.max.fill")
                    .foregroundColor(themeManager.colors.text)
            }
            .buttonStyle(.plain)
            .help("Toggle Theme")
            .accessibilityLabel("Toggle Theme")

            SettingsLink {
                Image(systemName: "gearshape")
                    .foregroundColor(themeManager.colors.text)
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
        }
        .padding(8)
        .background(themeManager.colors.tabBackground)
    }
}

struct TabBarView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var tabManager: TabManager

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(tabManager.tabs) { tab in
                        TabItem(
                            name: tab.displayName,
                            isSelected: tab.id == tabManager.getCurrentTab()?.id,
                            isEdited: tab.isEdited,
                            themeColors: themeManager.colors,
                            onSelect: {
                                guard let index = tabManager.tabs.firstIndex(where: { $0.id == tab.id }) else {
                                    return
                                }
                                tabManager.selectTab(at: index)
                            },
                            onClose: {
                                guard let index = tabManager.tabs.firstIndex(where: { $0.id == tab.id }) else {
                                    return
                                }
                                tabManager.closeTab(at: index)
                            }
                        )
                        .id(tab.id)
                        .contextMenu {
                            Button("Close") {
                                guard let index = tabManager.tabs.firstIndex(where: { $0.id == tab.id }) else {
                                    return
                                }
                                tabManager.closeTab(at: index)
                            }
                        }
                    }
                }
            }
            .onAppear {
                scrollToSelectedTab(using: proxy)
            }
            // Not onReceive: @Published sends before the value changes, and the
            // animation would then redraw the editor with the old tab.
            .onChange(of: tabManager.getCurrentTab()?.id) {
                scrollToSelectedTab(using: proxy)
            }
            .onChange(of: tabManager.tabs.count) {
                scrollToSelectedTab(using: proxy)
            }
        }
        .frame(height: 30)
        .background(themeManager.colors.tabBackground)
    }

    private func scrollToSelectedTab(using proxy: ScrollViewProxy) {
        guard tabManager.tabs.indices.contains(tabManager.selectedTabIndex) else { return }
        withAnimation {
            proxy.scrollTo(tabManager.tabs[tabManager.selectedTabIndex].id, anchor: .center)
        }
    }
}

struct TabItem: View {
    let name: String
    let isSelected: Bool
    let isEdited: Bool
    let themeColors: ThemeColors
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 4) {
                    Text(name)
                        .font(.system(size: 12))
                        .foregroundColor(isSelected ? themeColors.tabSelected : themeColors.tabText)

                    if isEdited {
                        Circle()
                            .fill(Color.gray)
                            .frame(width: 8, height: 8)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(name)\(isEdited ? ", edited" : "")")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(themeColors.tabText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(name)")
            .help("Close \(name)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected ? themeColors.tabSelected.opacity(0.2) : Color.clear)
        )
    }
}

// Counts words and characters in the background once typing pauses.
@MainActor
final class TextStatisticsModel: ObservableObject {
    @Published private(set) var words = 0
    @Published private(set) var characters = 0
    private var updateTask: Task<Void, Never>?

    func update(for text: String, immediately: Bool) {
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            if !immediately {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    return
                }
            }
            let counts = await Task.detached(priority: .utility) {
                (words: text.split(whereSeparator: \.isWhitespace).count, characters: text.count)
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.words != counts.words { self.words = counts.words }
            if self.characters != counts.characters { self.characters = counts.characters }
        }
    }
}

private struct TextStatisticsLabel: View {
    @ObservedObject var statistics: TextStatisticsModel

    var body: some View {
        Text("Words: \(statistics.words)  |  Characters: \(statistics.characters)")
    }
}

struct EditorView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var tabManager: TabManager
    @EnvironmentObject var findState: FindState
    @EnvironmentObject var zoomState: ZoomState
    @StateObject private var statistics = TextStatisticsModel()
    @State private var pendingReopen: ReopenEncodingRequest?
    @State private var lineNumberText = ""

    private var currentContent: String {
        tabManager.getCurrentTab()?.content ?? ""
    }

    private var currentLanguage: String? {
        let tab = tabManager.getCurrentTab()
        if let language = SyntaxHighlighter.detectLanguage(from: tab?.fileURL) {
            return language
        }
        // Show bold in untitled and .txt tabs once it has been used there.
        return tab?.usesFormatting == true && tab?.supportsBold == true ? "markdown" : nil
    }

    private struct ContentVersion: Equatable {
        let tabID: UUID?
        let revision: Int?
    }

    private var contentVersion: ContentVersion {
        let tab = tabManager.getCurrentTab()
        return ContentVersion(tabID: tab?.id, revision: tab?.revision)
    }

    private var currentEncoding: TextFileEncoding {
        tabManager.getCurrentTab()?.encoding ?? .utf8
    }

    @ViewBuilder
    private var textEditor: some View {
        if let tab = tabManager.getCurrentTab() {
            SyntaxTextEditor(
                tabID: tab.id,
                openTabIDs: Set(tabManager.tabs.map(\.id)),
                text: tab.content,
                theme: themeManager.currentTheme,
                themeColors: themeManager.colors,
                fontSize: zoomState.fontSize,
                language: currentLanguage,
                supportsBold: tab.supportsBold,
                onTextChange: { tabManager.updateContent(ofTab: $0, to: $1) },
                onBoldAdded: { tabManager.formattingApplied() }
            )
        }
    }

    private func goToLine() {
        guard let number = Int(lineNumberText.trimmingCharacters(in: .whitespaces)) else { return }
        // After the alert has closed, so it does not take the focus back.
        DispatchQueue.main.async {
            SyntaxTextView.current?.goToLine(number)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            textEditor
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack {
                Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")")
                    .font(.system(size: 11))
                    .foregroundColor(themeManager.colors.tabText)

                Spacer()
                Menu {
                    Section("Reopen from Disk") {
                        ForEach(TextFileEncoding.allCases) { encoding in
                            Button(encoding.displayName) {
                                guard let tab = tabManager.getCurrentTab(),
                                      tab.fileURL != nil else { return }
                                if tab.isEdited {
                                    pendingReopen = ReopenEncodingRequest(
                                        tabID: tab.id,
                                        encoding: encoding
                                    )
                                } else {
                                    tabManager.reopenTab(id: tab.id, with: encoding)
                                }
                            }
                            .disabled(tabManager.getCurrentTab()?.fileURL == nil)
                        }
                    }

                    Section("Save to Disk") {
                        ForEach(TextFileEncoding.allCases) { encoding in
                            Button {
                                Task {
                                    await tabManager.saveCurrentTab(with: encoding)
                                }
                            } label: {
                                if currentEncoding == encoding {
                                    Label(encoding.displayName, systemImage: "checkmark")
                                } else {
                                    Text(encoding.displayName)
                                }
                            }
                        }
                    }
                } label: {
                    Text(currentEncoding.displayName)
                        .font(.system(size: 11))
                        .foregroundColor(themeManager.colors.tabText)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Reopen or save with a text encoding")

                TextStatisticsLabel(statistics: statistics)
                    .font(.system(size: 11))
                    .foregroundColor(themeManager.colors.tabText)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(themeManager.colors.tabBackground)
        }
        .background(themeManager.colors.editorBackground)
        .onChange(of: contentVersion, initial: true) { oldVersion, newVersion in
            statistics.update(
                for: currentContent,
                immediately: oldVersion.tabID != newVersion.tabID || oldVersion == newVersion
            )
        }
        .onChange(of: findState.isGoToLinePresented) { _, isPresented in
            if isPresented {
                lineNumberText = ""
            }
        }
        .alert("Go to Line", isPresented: $findState.isGoToLinePresented) {
            TextField("Line number", text: $lineNumberText)
            Button("Go", action: goToLine)
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Reopen with another encoding?",
            isPresented: Binding(
                get: { pendingReopen != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingReopen = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Reopen and Discard Changes", role: .destructive) {
                guard let request = pendingReopen else { return }
                tabManager.reopenTab(id: request.tabID, with: request.encoding)
                pendingReopen = nil
            }
            Button("Cancel", role: .cancel) {
                pendingReopen = nil
            }
        } message: {
            Text("This tab has unsaved changes. Reopening replaces them with the file contents.")
        }
    }

    private struct ReopenEncodingRequest {
        let tabID: UUID
        let encoding: TextFileEncoding
    }
}
