import Foundation
import WebKit

/// Serves the open folder to the folder preview's own page (Ariadne 2), at its `ariadne-folder://`
/// address. No network port is opened: WebKit asks this handler for each file.
///
/// - Only the folder's own address is answered, and only while the folder is open. A request for
///   another folder's address (an old one, after switching) or after Close Folder gets an error.
/// - If the folder itself is gone (moved, renamed, deleted), the request gets an error and `lost`
///   tells Ariadne to ask Jason to pick it again.
/// - A request that carries another origin (a website in a frame inside the project's page) gets an
///   error: only the folder's own pages may read it.
/// - Which file: `AriadneFolder.lookup`, then `AriadneFolder.openFile` (no symlinks followed; once
///   open, still inside the folder with no hidden name below it).
/// - Every answer says `Cache-Control: no-store`, so Reload always shows what's on disk now.
@MainActor final class AriadneFolderHandler: NSObject, WKURLSchemeHandler {
    private weak var session: AriadneFolderSession?
    /// Requests WebKit hasn't stopped. A stopped request is never answered (WebKit forbids it).
    private var running: Set<ObjectIdentifier> = []
    /// The folder stopped being readable (moved, renamed or deleted while open).
    var lost: () -> Void = {}
    /// A file the page asked for was refused: its address, and why (pages opened by a file link).
    var blocked: (URL, String) -> Void = { _, _ in }
    /// Files are sent in pieces this size, so a large model never sits in memory twice.
    nonisolated static let chunk = 4 << 20

    init(session: AriadneFolderSession) { self.session = session }

    #if SILKWIRE_TEST_HARNESS
    /// Every request and its answer, for the WebKit suites: the address, the answer, and the file
    /// opened (as the kernel names it), if any.
    struct Record { let url: String; let answer: String; let opened: String? }
    static var records: [Record] = []
    /// Every request's Range header, if it had one. Ariadne doesn't answer ranges: each answer is
    /// the whole file. For the media report in the folder WebKit suite.
    static var ranges: [(url: String, range: String?)] = []
    private func note(_ url: URL?, _ answer: String, opened: String? = nil) { Self.records.append(Record(url: url?.absoluteString ?? "", answer: answer, opened: opened)) }
    #else
    private func note(_ url: URL?, _ answer: String, opened: String? = nil) {}
    #endif

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        running.insert(ObjectIdentifier(task))
        let url = task.request.url
        #if SILKWIRE_TEST_HARNESS
        Self.ranges.append((url?.absoluteString ?? "", task.request.value(forHTTPHeaderField: "Range")))
        #endif
        guard let url, let session, !session.closed, session.owns(url) else {
            refuse(task, url, "That folder isn't open in Ariadne.")
            return
        }
        if let origin = task.request.value(forHTTPHeaderField: "Origin"), origin.lowercased() != session.origin {
            refuse(task, url, "Only the folder's own pages can read it.")
            return
        }
        // The folder moved, was renamed or deleted while open: nothing more is served, and Jason is
        // asked to pick it again (never a wider folder).
        guard AriadneFolder.realPath(session.root) == session.root else {
            refuse(task, url, AriadneFolder.refusedUnreadable)
            lost()
            return
        }
        if session.stillShared?() == false {
            refuse(task, url, ProjectFileLink.noLongerShared)
            return
        }
        if let current = session.projectLibrary {
            do {
                let library = try current()
                guard let decoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath.removingPercentEncoding,
                      decoded.utf8.first == 47 else { throw nativeFailure(AriadneFolder.refusedUnreadable) }
                var path = String(decoding: decoded.utf8.dropFirst(), as: UTF8.self)
                if path.isEmpty || path.utf8.last == 47 { path += "index.html" }
                let snapshot = try library.read(path)
                answer(task, url, status: 200, type: AriadneFolder.mimeType(forExtension: (path as NSString).pathExtension),
                       body: snapshot.bytes, note: "project file")
            } catch { refuse(task, url, error.localizedDescription) }
            return
        }
        switch AriadneFolder.lookup(url, root: session.root) {
        case .refused(let why):
            refuse(task, url, why)
        case .notFound:
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? "/"
            answer(task, url, status: 404, type: AriadneFolder.mimeType(forExtension: "html"), body: AriadneFolder.notFoundPage(path: path), note: "404")
        case .missingIndex:
            answer(task, url, status: 404, type: AriadneFolder.mimeType(forExtension: "html"), body: AriadneFolder.missingIndexPage(folderName: session.name), note: "no index.html")
        case .addSlash(let path):
            answer(task, url, status: 200, type: AriadneFolder.mimeType(forExtension: "html"), body: AriadneFolder.addSlashPage(path), note: "add slash")
        case .file(let real):
            if session.isLinkedFile, ProjectFileLink.isProtected(real, below: session.root) { refuse(task, url, ProjectFileLink.protectedFile); return }
            serve(task, url, real: real, root: session.root, asDocument: session.isLinkedFile && task.request.mainDocumentURL == url)
        }
    }

    /// A yes/no written on the main thread and read by the reading thread after a semaphore.
    private final class Flag: @unchecked Sendable { var value = false }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        running.remove(ObjectIdentifier(task))
    }

    private func headers(type: String, length: Int) -> [String: String] {
        ["Content-Type": type, "Content-Length": String(length),
         // Reload always shows the file as it is on disk now.
         "Cache-Control": "no-store",
         // Only this folder's own pages may use what it serves, even as an image or a script.
         "Cross-Origin-Resource-Policy": "same-origin",
         "X-Content-Type-Options": "nosniff"]
    }

    private func answer(_ task: WKURLSchemeTask, _ url: URL, status: Int, type: String, body: Data, note label: String) {
        guard running.remove(ObjectIdentifier(task)) != nil else { return }
        note(url, label)
        task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers(type: type, length: body.count))!)
        task.didReceive(body)
        task.didFinish()
    }

    private func refuse(_ task: WKURLSchemeTask, _ url: URL?, _ why: String) {
        guard running.remove(ObjectIdentifier(task)) != nil else { return }
        note(url, "refused: " + why)
        var info: [String: Any] = [NSLocalizedDescriptionKey: why]
        if let url { info[NSURLErrorFailingURLErrorKey] = url; blocked(url, why) }
        task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile, userInfo: info))
    }

    /// Reads the file off the main thread and sends it in pieces, checking before each piece that
    /// WebKit still wants it.
    private func serve(_ task: WKURLSchemeTask, _ url: URL, real: String, root: String, asDocument: Bool) {
        let id = ObjectIdentifier(task)
        nonisolated(unsafe) let task = task
        DispatchQueue.global(qos: .userInitiated).async {
            guard let fd = AriadneFolder.openFile(real, root: root) else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.refuse(task, url, AriadneFolder.refusedOutside) } }
                return
            }
            defer { close(fd) }
            let type = asDocument ? ProjectFileLink.documentType(real, fd: fd) : AriadneFolder.mimeType(forExtension: (real as NSString).pathExtension)
            var info = stat()
            fstat(fd, &info)
            var opened = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            _ = fcntl(fd, F_GETPATH, &opened)
            let openedPath = String(cString: opened)
            let length = Int(info.st_size)
            let started = DispatchSemaphore(value: 0)
            let wanted = Flag()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if self.running.contains(id) {
                        wanted.value = true
                        self.note(url, "200 " + type, opened: openedPath)
                        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: self.headers(type: type, length: length))!)
                    }
                }
                started.signal()
            }
            started.wait()
            guard wanted.value else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            while true {
                let piece = (try? handle.read(upToCount: Self.chunk)) ?? nil
                let done = piece == nil || piece!.isEmpty
                let sent = DispatchSemaphore(value: 0)
                let stillWanted = Flag()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if self.running.contains(id) {
                            stillWanted.value = true
                            if let piece, !piece.isEmpty { task.didReceive(piece) }
                            if done { self.running.remove(id); task.didFinish() }
                        }
                    }
                    sent.signal()
                }
                sent.wait()
                if done || !stillWanted.value { return }
            }
        }
    }
}
