import Foundation

/// Which windows are main windows (not dialogs, settings windows or panels).
/// Learned off the main thread, one worker call per app; a window whose app
/// answers slowly simply stays unknown until it does.
extension Shepherd {
    static let kindMissLimit = 3
    /// Finder's Get Info panel is a standard window with no green full-screen button. Only
    /// Finder: other apps' real windows can lack it too (Photoshop documents).
    static let panelsWithoutFullScreenButton: Set<String> = ["com.apple.finder"]
    /// Apps whose main windows' titles always carry the app's name. Chrome's profile picker
    /// ("Who's using Chrome?") is standard, has the green button and is resizable like a browser
    /// window; only its title tells it apart (live, 2026-11-24). Undocked DevTools ("DevTools - …")
    /// count as pop-ups too.
    static let mainWindowTitleMarks: [String: String] = ["com.google.Chrome": "Google Chrome"]

    /// Document apps that aren't built on Apple's document framework, so the file test misses
    /// them: every new main window of theirs is a document (left where the app put it).
    static let documentApps: Set<String> = ["org.videolan.vlc", "com.colliderli.iina", "com.adobe.Photoshop"]

    /// Apps built on the document framework whose new windows still go to their usual spot:
    /// Xcode, an editor like VS Code (Charles, 2026-11-30), and Safari, whose windows can show a
    /// local file but are browser windows (code review, 2026-12-01).
    static let notDocumentApps: Set<String> = ["com.apple.dt.Xcode", "com.apple.Safari", "com.apple.SafariTechnologyPreview"]

    /// How a new main window of this app is told to be a document.
    enum DocumentTest { case never, showsFile, always }

    /// `always` for the built-in list; `showsFile` for document-framework apps (Preview, Pages,
    /// Word); otherwise `never`.
    /// nil = the app's Info.plist hasn't been read yet: the kind worker reads it (file access
    /// stays off the main thread) and `documentFramework` keeps the answer.
    func knownDocumentTest(bundle: String?) -> DocumentTest? {
        guard let bundle, !Self.notDocumentApps.contains(bundle) else { return .never }
        if Self.documentApps.contains(bundle) { return .always }
        return documentFramework[bundle].map { $0 ? .showsFile : .never }
    }

    /// A standard window's kind from its title, for apps in `mainWindowTitleMarks`.
    /// nil = no title yet (a new window): ask again.
    static func kindFromTitle(_ title: String?, mark: String) -> Bool? {
        guard let title, !title.isEmpty else { return nil }
        return title.contains(mark)
    }

    /// Is this a main window? nil = not learned yet.
    public func isMainWindow(_ id: String) -> Bool? { kinds[id] }

    /// Is this a main window showing a document (left where its app opened it)?
    public func isDocumentWindow(_ id: String) -> Bool { documentWindows.contains(id) }

    /// Ask for the kind of every visible window we don't know yet (and look again at a document
    /// app's window that showed no file yet).
    func requestKinds(_ windows: [CGWindow]) {
        var wanted: [pid_t: [UInt32]] = [:]
        for w in windows where (kinds[String(w.id)] == nil || documentUnconfirmed.contains(String(w.id)))
            && !kindsInFlight.contains(w.pid) {
            wanted[w.pid, default: []].append(w.id)
        }
        for (pid, ids) in wanted {
            kindsInFlight.insert(pid)
            let system = self.system
            let worker = kindWorker
            let bundle = system.bundleID(pid: pid)
            let checkButton = bundle.map(Self.panelsWithoutFullScreenButton.contains) == true
            let titleMark = bundle.flatMap { Self.mainWindowTitleMarks[$0] }
            let knownTest = knownDocumentTest(bundle: bundle)
            Task { @MainActor [weak self] in
                let answers: (kinds: [UInt32: Bool?], docs: Set<UInt32>, noFile: Set<UInt32>, framework: Bool?, complete: Bool)? = await worker.run {
                    // A failed or timed-out list says nothing about the windows: record nothing.
                    guard let list = try? system.appWindows(pid: pid) else { return nil }
                    let framework = knownTest == nil ? system.usesDocuments(pid: pid) : nil
                    let docTest = knownTest ?? (framework == true ? .showsFile : .never)
                    var out: [UInt32: Bool?] = [:]
                    var docs = Set<UInt32>()
                    var noFile = Set<UInt32>()   // a document app's main window with no file (yet)
                    var complete = true   // every listed window's id was read
                    for h in list {
                        guard let id = h.windowID else { complete = false; continue }
                        guard ids.contains(id) else { continue }
                        let standard = h.isStandard
                        if standard == true, let titleMark {
                            out[id] = Self.kindFromTitle(h.title, mark: titleMark)
                        } else {
                            out[id] = standard == true && checkButton ? h.hasFullScreenButton : standard
                        }
                        // A main window showing a document: asked only of document apps' windows.
                        if out[id] == true {
                            switch docTest {
                            case .never: break
                            case .always: docs.insert(id)
                            case .showsFile:
                                if h.document?.hasPrefix("file://") == true { docs.insert(id) } else { noFile.insert(id) }
                            }
                        }
                    }
                    return (out, docs, noFile, framework, complete)
                }
                guard let self else { return }
                self.kindsInFlight.remove(pid)
                guard let answers else { return }
                if let bundle, knownTest == nil {
                    if let framework = answers.framework {
                        self.documentFramework[bundle] = framework
                    } else {   // unreadable: tried again for the next window, a few times
                        let misses = (self.documentFrameworkMisses[bundle] ?? 0) + 1
                        self.documentFrameworkMisses[bundle] = misses
                        if misses >= Self.kindMissLimit { self.documentFramework[bundle] = false }
                    }
                }
                for id in ids {
                    let key = String(id)
                    if let known = answers.kinds[id], let isStandard = known {
                        let firstLook = self.kinds[key] == nil
                        self.kinds[key] = isStandard
                        if answers.docs.contains(id) {
                            self.documentWindows.insert(key)
                            self.documentUnconfirmed.remove(key)
                        } else if answers.noFile.contains(id) && firstLook {
                            self.documentUnconfirmed.insert(key)   // looked at once more before placing
                        } else {
                            self.documentUnconfirmed.remove(key)   // still no file: an untitled document
                        }
                    } else if answers.kinds[id] == nil && answers.complete {
                        // Not in the app's own list: a sheet, or a new window the list hasn't caught up with.
                        let absent = (self.kindAbsences[key] ?? 0) + 1
                        self.kindAbsences[key] = absent
                        if absent >= Self.kindMissLimit { self.kinds[key] = false }
                    } else {
                        // Unreadable: ask again on a later tick, then count it as a main window.
                        let misses = (self.kindMisses[key] ?? 0) + 1
                        self.kindMisses[key] = misses
                        if misses >= Self.kindMissLimit {
                            self.kinds[key] = true
                            // An app too busy to answer is likely opening a big file: a document
                            // app's window is left where the app puts it.
                            if let test = self.knownDocumentTest(bundle: bundle), test != .never {
                                self.documentWindows.insert(key)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Drop what we learned about windows that no longer exist.
    func forgetKinds(existing ids: Set<UInt32>) {
        guard !ids.isEmpty else { return }   // the window list couldn't be read
        let existing = Set(ids.map { String($0) })
        kinds = kinds.filter { existing.contains($0.key) }
        kindMisses = kindMisses.filter { existing.contains($0.key) }
        kindAbsences = kindAbsences.filter { existing.contains($0.key) }
        documentWindows = documentWindows.filter { existing.contains($0) }
        documentUnconfirmed = documentUnconfirmed.filter { existing.contains($0) }
        axTitles = axTitles.filter { ids.contains($0.key) }
    }
}
