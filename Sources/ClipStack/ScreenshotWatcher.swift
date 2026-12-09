import AppKit
import ImageIO
import Vision

/// Watches for new screenshots via Spotlight (kMDItemIsScreenCapture), optionally organizes them
/// into dated folders, runs OCR, and feeds them into the clip history.
final class ScreenshotWatcher {
    private let store: ClipStore
    private let query = NSMetadataQuery()
    private var observers: [NSObjectProtocol] = []
    private var seen = Set<String>()
    private var started = false
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var knownFiles = Set<String>()
    private var tmpSource: DispatchSourceFileSystemObject?
    private var tmpFD: Int32 = -1
    private var tmpSeen = Set<String>()
    /// Screenshots grabbed early from the floating-thumbnail temp folder, keyed by filename, waiting for the final file.
    private var pendingFinal: [String: ClipItem] = [:]
    private let ocrQueue = DispatchQueue(label: "ClipStack.ocr", qos: .utility)

    /// Called on the main thread right after a screenshot is added to history (used to auto-copy it).
    var onAdded: ((ClipItem) -> Void)?

    init(store: ClipStore) {
        self.store = store
        query.predicate = NSPredicate(format: "kMDItemIsScreenCapture == 1")
        query.searchScopes = [NSMetadataQueryUserHomeScope]
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSCreationDateKey, ascending: false)]

        observers.append(NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
            self?.initialGather()
        })
        observers.append(NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidUpdate, object: query, queue: .main) { [weak self] n in
            self?.didUpdate(n)
        })
        observers.append(NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] _ in
            self?.applyEnabled()
        })
        applyEnabled()
    }

    private func applyEnabled() {
        if Settings.screenshotsEnabled, !started {
            started = query.start()
            watchFolder()
            watchThumbnailTemp()
        } else if !Settings.screenshotsEnabled, started {
            query.stop(); started = false
            stopWatchingFolder()
            tmpSource?.cancel(); tmpSource = nil; tmpFD = -1
        }
    }

    // MARK: Folder watcher (primary — Spotlight indexing can lag or never fire)

    /// Where macOS saves screenshots: `defaults read com.apple.screencapture location`, else ~/Desktop.
    static var captureFolder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let p = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !p.isEmpty {
            let expanded = (p as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue { return URL(fileURLWithPath: expanded) }
        }
        return home.appendingPathComponent("Desktop")
    }

    private func watchFolder() {
        stopWatchingFolder()
        let folder = Self.captureFolder
        knownFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        dirFD = open(folder.path, O_EVTONLY)
        guard dirFD >= 0 else { NSLog("ClipStack: cannot watch \(folder.path)"); return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD, eventMask: [.write, .rename], queue: .main)
        src.setEventHandler { [weak self] in self?.folderChanged(folder) }
        src.setCancelHandler { [fd = dirFD] in close(fd) }
        src.resume()
        dirSource = src
        NSLog("ClipStack: watching screenshots in \(folder.path)")
    }

    // MARK: Floating-thumbnail fast path
    //
    // With "Show Floating Thumbnail" on, macOS holds the screenshot back from the Desktop for ~5 s, but it has
    // already written the PNG to the per-user temp dir under TemporaryItems/NSIRD_screencaptureui_*/.
    // Watching that folder gets the shot the instant it's taken; when the final file lands on the Desktop
    // the history item is re-pointed at it instead of being added a second time.

    private static var temporaryItemsDir: URL? {
        var buf = [Int8](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        guard n > 0 else { return nil }
        let t = URL(fileURLWithPath: String(cString: buf)).appendingPathComponent("TemporaryItems")
        try? FileManager.default.createDirectory(at: t, withIntermediateDirectories: true)
        return t
    }

    private func watchThumbnailTemp() {
        tmpSource?.cancel(); tmpSource = nil
        guard let dir = Self.temporaryItemsDir else { return }
        tmpSeen = Set(Self.thumbnailTempFiles(in: dir).map { $0.path })
        tmpFD = open(dir.path, O_EVTONLY)
        guard tmpFD >= 0 else { NSLog("ClipStack: cannot watch \(dir.path)"); return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: tmpFD, eventMask: [.write, .rename, .link], queue: .main)
        src.setEventHandler { [weak self] in self?.thumbnailTempChanged(dir) }
        src.setCancelHandler { [fd = tmpFD] in close(fd) }
        src.resume()
        tmpSource = src
        NSLog("ClipStack: watching floating-thumbnail temp in \(dir.path)")
    }

    private static func thumbnailTempFiles(in dir: URL) -> [URL] {
        let fm = FileManager.default
        guard let subs = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [URL] = []
        for s in subs where s.hasPrefix("NSIRD_screencaptureui_") {
            let d = dir.appendingPathComponent(s)
            for f in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where !f.hasPrefix(".") {
                let ext = (f as NSString).pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "heic", "tiff"].contains(ext) { out.append(d.appendingPathComponent(f)) }
            }
        }
        return out
    }

    private func thumbnailTempChanged(_ dir: URL) {
        // The subfolder appears first and the file a moment later; look twice.
        for delay in [0.0, 0.25, 0.8] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                for url in Self.thumbnailTempFiles(in: dir) where !self.tmpSeen.contains(url.path) {
                    self.tmpSeen.insert(url.path)
                    self.ingestEarly(url)
                }
            }
        }
    }

    /// Copy the temp PNG into our images dir (the temp file moves away when the thumbnail closes) and add it now.
    private func ingestEarly(_ tmp: URL) {
        let name = tmp.lastPathComponent
        guard pendingFinal[name] == nil, !knownFiles.contains(name) else { return }
        let app = frontmostAppName()
        let ocr = Settings.screenshotOCR
        let thumbDir = store.imagesDir
        workQueue.async { [weak self] in
            guard let self, Self.waitUntilStable(tmp, timeout: 2) else { return }
            let copy = thumbDir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: copy)
            guard (try? FileManager.default.copyItem(at: tmp, to: copy)) != nil,
                  let thumbPath = Self.makeThumbnail(of: copy, maxPixel: 1000, into: thumbDir) else { return }
            DispatchQueue.main.async {
                let item = self.store.addScreenshot(source: copy, thumbPath: thumbPath, appName: app)
                self.pendingFinal[name] = item
                self.onAdded?(item)
                if ocr { self.runOCR(for: item, url: copy) }
                // If the final file never shows up (thumbnail deleted or dragged elsewhere), keep our copy and forget the link.
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self.pendingFinal[name] = nil }
            }
        }
    }

    private func stopWatchingFolder() {
        dirSource?.cancel(); dirSource = nil; dirFD = -1
    }

    private func folderChanged(_ folder: URL) {
        guard let now = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        let added = Set(now).subtracting(knownFiles)
        knownFiles = Set(now)
        for name in added where !name.hasPrefix(".") {
            let ext = (name as NSString).pathExtension.lowercased()
            guard ["png", "jpg", "jpeg", "heic", "tiff", "gif", "pdf"].contains(ext) else { continue }
            let url = folder.appendingPathComponent(name)
            // Only files created in the last few seconds — ignore things being moved in from elsewhere.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let created = attrs[.creationDate] as? Date, Date().timeIntervalSince(created) > 10 { continue }
            guard !seen.contains(url.path) else { continue }
            seen.insert(url.path)
            if let early = pendingFinal.removeValue(forKey: name) {
                // Already in history from the temp folder: point it at the real file once it's fully written.
                workQueue.async { [weak self] in
                    guard let self, Self.waitUntilStable(url) else { return }
                    DispatchQueue.main.async {
                        if let old = early.sourceURL, old.path != url.path, old.path.hasPrefix(self.store.imagesDir.path) { try? FileManager.default.removeItem(at: old) }
                        self.store.setSource(url, for: early)
                    }
                }
                continue
            }
            ingest(url)
        }
    }

    /// Existing screenshots are remembered so only *new* ones get captured.
    private func initialGather() {
        query.disableUpdates()
        for i in 0..<query.resultCount {
            if let item = query.result(at: i) as? NSMetadataItem,
               let p = item.value(forAttribute: NSMetadataItemPathKey) as? String { seen.insert(p) }
        }
        query.enableUpdates()
    }

    private func didUpdate(_ n: Notification) {
        guard let added = n.userInfo?[NSMetadataQueryUpdateAddedItemsKey] as? [NSMetadataItem] else { return }
        for item in added {
            guard let p = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                  !seen.contains(p),
                  !(p as NSString).lastPathComponent.hasPrefix(".") else { continue }
            seen.insert(p)
            if pendingFinal[(p as NSString).lastPathComponent] != nil { continue }   // folder watcher handles the re-point
            // Spotlight can fire while the file is still being finalized.
            ingest(URL(fileURLWithPath: p))
        }
    }

    // MARK: Ingest

    private let workQueue = DispatchQueue(label: "ClipStack.screenshots", qos: .userInitiated)

    private func ingest(_ original: URL) {
        let app = frontmostAppName()          // read on main, while the capturing app is still frontmost
        let organize = Settings.screenshotOrganize
        let ocr = Settings.screenshotOCR
        let thumbDir = store.imagesDir
        workQueue.async { [weak self] in
            guard let self, Self.waitUntilStable(original) else { return }
            var url = original
            if organize, let moved = self.organize(url, appName: app) { url = moved }
            guard let thumbPath = Self.makeThumbnail(of: url, maxPixel: 1000, into: thumbDir) else { return }
            DispatchQueue.main.async {
                if url != original { self.seen.insert(url.path) }
                let item = self.store.addScreenshot(source: url, thumbPath: thumbPath, appName: app)
                self.onAdded?(item)
                if ocr { self.runOCR(for: item, url: url) }
            }
        }
    }

    /// The screenshot file appears before it's fully written; poll until its size stops changing.
    private static func waitUntilStable(_ url: URL, timeout: TimeInterval = 3) -> Bool {
        let fm = FileManager.default
        var last: UInt64 = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard fm.fileExists(atPath: url.path) else { usleep(50_000); continue }
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            if size > 0 && size == last { return true }
            last = size
            usleep(80_000)
        }
        return fm.fileExists(atPath: url.path)
    }

    /// Fast downscale with ImageIO (no full decode on the main thread). Returns the written PNG path.
    private static func makeThumbnail(of url: URL, maxPixel: Int, into dir: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = dir.appendingPathComponent(UUID().uuidString + ".png")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? out.path : nil
    }

    func frontmostAppName() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        return app.localizedName
    }

    /// Moves into <folder>/YYYY-MM/"YYYY-MM-DD HH.MM.SS – App.ext". Returns the new URL, or nil if left in place.
    private func organize(_ url: URL, appName: String?) -> URL? {
        let fm = FileManager.default
        let base = Settings.screenshotFolder
        let now = Date()
        let month = DateFormatter(); month.dateFormat = "yyyy-MM"
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dir = base.appendingPathComponent(month.string(from: now), isDirectory: true)
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }

        var name = stamp.string(from: now)
        if let appName, !appName.isEmpty { name += " – " + appName.replacingOccurrences(of: "/", with: "-") }
        var dest = dir.appendingPathComponent(name).appendingPathExtension(url.pathExtension)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(name) \(n)").appendingPathExtension(url.pathExtension); n += 1
        }
        do { try fm.moveItem(at: url, to: dest); return dest } catch {
            NSLog("ClipStack: could not organize screenshot: \(error)"); return nil
        }
    }

    // MARK: OCR

    private func runOCR(for item: ClipItem, url: URL) {
        ocrQueue.async { [weak self] in
            guard let img = NSImage(contentsOf: url),
                  let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            guard (try? handler.perform([req])) != nil else { return }
            let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let text = lines.joined(separator: "\n")
            guard !text.isEmpty else { return }
            DispatchQueue.main.async { self?.store.setOCRText(text, for: item) }
        }
    }

    // MARK: Direct capture support

    /// Where ClipStack's own capture should write, honoring the organize setting.
    func plannedDestination(appName: String?) -> URL {
        let now = Date()
        if Settings.screenshotOrganize {
            let month = DateFormatter(); month.dateFormat = "yyyy-MM"
            let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let dir = Settings.screenshotFolder.appendingPathComponent(month.string(from: now), isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var name = stamp.string(from: now)
            if let appName, !appName.isEmpty { name += " – " + appName.replacingOccurrences(of: "/", with: "-") }
            return dir.appendingPathComponent(name).appendingPathExtension("png")
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' h.mm.ss a"
        return Self.captureFolder.appendingPathComponent("Screenshot \(f.string(from: now)).png")
    }

    /// Mark a path as ours so the folder/Spotlight watchers don't ingest it a second time.
    func reserve(_ url: URL) { seen.insert(url.path); knownFiles.insert(url.lastPathComponent) }

    /// Ingest a file we wrote ourselves (already in its final place).
    func ingestNow(_ url: URL, appName: String?) {
        let ocr = Settings.screenshotOCR
        let thumbDir = store.imagesDir
        workQueue.async { [weak self] in
            guard let self, let thumbPath = Self.makeThumbnail(of: url, maxPixel: 1000, into: thumbDir) else { return }
            DispatchQueue.main.async {
                let item = self.store.addScreenshot(source: url, thumbPath: thumbPath, appName: appName)
                self.onAdded?(item)
                if ocr { self.runOCR(for: item, url: url) }
            }
        }
    }

    /// One-off OCR for an existing item (e.g. imported before OCR was enabled).
    func ocrNow(_ item: ClipItem) {
        guard let p = item.sourcePath ?? item.imagePath else { return }
        runOCR(for: item, url: URL(fileURLWithPath: p))
    }
}
