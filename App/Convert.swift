import Cocoa
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

struct Fail: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

/// Notice instead of an error (e.g. "is already well compressed")
struct Note: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

final class Converter {
    var progress: (Double?) -> Void = { _ in }
    var askPages: (_ file: URL, _ pageCount: Int) -> String? = { _, _ in nil }
    /// `new`: a password to protect with (asked twice), otherwise the one that opens the file
    var askPassword: (_ file: URL, _ new: Bool) -> String? = { _, _ in nil }
    /// Password given during this `perform`, tried first on the next file
    private var password: String?
    private var process: Process?
    private let lock = NSLock()
    private(set) var cancelled = false
    /// The job stopped because a PDF needed a password nobody gave (Shortcuts and the command line say so)
    private(set) var needsPassword = false
    /// Files created by the last `perform`
    private(set) var outputs: [URL] = []
    /// Originals that produced at least one result in the last `perform`
    private(set) var converted: [URL] = []
    /// Damaged media files of which only a part could be read, as notes for the end
    private var salvaged: [String] = []

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let p = process, p.isRunning { p.terminate() }
    }

    /// Hidden folders of running conversions, so quitting the app can clean them up
    private var workFolders: Set<URL> = []

    /// App is quitting: stop the helper program (it would otherwise keep running on its own) and remove unfinished files
    func shutdown() {
        lock.lock()
        cancelled = true
        let p = process
        let folders = workFolders
        lock.unlock()
        if let p, p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(2)
            while p.isRunning && Date() < deadline { usleep(20_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        for f in folders { try? fm.removeItem(at: f) }
    }

    // MARK: Entry point

    func perform(_ action: String, _ input: [URL], to dir: URL? = nil) throws {
        cancelled = false
        needsPassword = false
        outputs = []
        converted = []
        password = nil
        outputDir = dir
        madeFolders = []
        let sorted = input.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let parts = action.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw Fail(L("Unbekannte Aktion \(action)", "Unknown action \(action)")) }
        let (group, op) = (parts[0], parts[1])

        // packing works on the selection itself, folders included
        if group == "arc", op.hasPrefix("pack:") {
            try pack(sorted, String(op.dropFirst(5)))
            if !outputs.isEmpty { converted = sorted }
            return
        }

        // folders: the files inside that fit the action; results go into a new folder next to it, with the same subfolders
        let wanted: Set<FileKind> = switch group {
        case "img": [.image]
        case "vid": [.video]
        case "aud": [.video, .audio]
        case "pdf": [.pdf]
        case "doc": [.document]
        case "app": [.sheet, .slides]
        case "arc": [.archive]
        case "mix": op == "compress" ? [.image, .video, .audio, .pdf] : [.image, .video, .pdf, .document, .sheet, .slides]
        default: [.image, .pdf]
        }
        var files: [(file: URL, folder: URL?)] = []
        for u in sorted {
            if Kinds.isFolder(u) {
                let all = Kinds.expand([u])
                let look = Kinds.prefetch(all)
                let inside = all.filter { wanted.contains(Kinds.kind($0, look: look)) }
                    .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                files += inside.map { ($0, u) }
            } else {
                files.append((u, nil))
            }
        }
        if files.isEmpty { throw Note(L("Im Ordner ist nichts zum Umwandeln.", "There is nothing to convert in the folder.")) }
        let userDir = dir
        var resultRoots: [URL: URL] = [:]
        func resultRoot(_ folder: URL) throws -> URL {
            if let r = resultRoots[folder] { return r }
            outputDir = userDir
            let r = try self.folder(folder, L("umgewandelt", "converted"))
            resultRoots[folder] = r
            return r
        }
        defer { for r in resultRoots.values { dropIfEmpty(r) } }

        if action == "any.merge" {
            let all = files.map(\.file)
            if sorted.count == 1, let folder = files.first?.folder {
                try mergePDF(all, dir: userDir ?? folder.deletingLastPathComponent(), name: folder.lastPathComponent)
            } else {
                try mergePDF(all)
            }
            if !outputs.isEmpty { converted = all }
            return
        }

        if action == "mix.mergepdf" {
            // a folder may hold videos or songs too: only what becomes PDF pages
            let pages = files.map(\.file).filter { [.image, .pdf, .document, .sheet, .slides].contains(Kinds.kind($0, look: false)) }
            if pages.isEmpty { throw Note(L("Im Ordner ist nichts zum Umwandeln.", "There is nothing to convert in the folder.")) }
            if sorted.count == 1, let folder = files.first?.folder {
                try mergeMixed(pages, dir: userDir ?? folder.deletingLastPathComponent(), name: folder.lastPathComponent)
            } else {
                try mergeMixed(pages, dir: userDir)
            }
            return
        }

        var problems: [(file: String, reason: String)] = []
        var notes: [String] = []
        var small: [String] = []   // "already well compressed", one line for many
        for (i, (file, folder)) in files.enumerated() {
            if cancelled { return }
            let base = Double(i) / Double(files.count)
            let share = 1 / Double(files.count)
            let outer = progress
            progress = { p in outer(p.map { base + $0 * share }) }
            defer { progress = outer }
            outer(files.count > 1 ? base : nil)
            let before = outputs.count
            defer { if outputs.count > before { converted.append(file) } }
            salvaged = []
            do {
                if let folder {
                    // same subfolder inside the result folder
                    let root = try resultRoot(folder)
                    // both resolved: /tmp and /var are links to /private/..., the listing gives the resolved path
                    let sub = file.deletingLastPathComponent().resolvingSymlinksInPath().path
                        .dropFirst(folder.resolvingSymlinksInPath().path.count).drop { $0 == "/" }
                    let target = sub.isEmpty ? root : root.appendingPathComponent(String(sub), isDirectory: true)
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    madeFolders.insert(target.standardizedFileURL)
                    outputDir = target
                } else {
                    outputDir = userDir
                }
                switch group {
                case "img": try image(op, file)
                case "vid": try video(op, file)
                case "aud": try audio(op, file)
                case "pdf": try pdf(op, file)
                case "doc": try document(op, file)
                case "app": try office(op, file)
                case "arc": try archive(op, file)
                case "mix": try mixed(op, file)
                default: throw Fail(L("Unbekannte Aktion \(action)", "Unknown action \(action)"))
                }
                notes += salvaged
            } catch let n as Note {
                if n.text.hasPrefix(alreadySmall(file)) { small.append(n.text) } else { notes.append(n.text) }
            } catch {
                if cancelled { return }
                problems.append((file.lastPathComponent, Self.readable(error)))
            }
        }
        notes += small.count > 3 ? [L("\(small.count) Dateien sind schon gut komprimiert.", "\(small.count) files are already well compressed.")] : small
        // the same note for every GIF only once
        var seen = Set<String>()
        notes = notes.filter { seen.insert($0).inserted }
        if !problems.isEmpty { throw Fail((Self.grouped(problems) + notes).joined(separator: "\n")) }
        if !notes.isEmpty { throw Note(notes.joined(separator: "\n")) }
    }

    /// System errors in plain words; the ones that name Isomer's hidden work folder would only confuse
    static func readable(_ error: Error) -> String {
        if error is Fail || error is Note { return error.localizedDescription }
        let e = error as NSError
        let posix = (e.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
        if e.code == NSFileWriteNoPermissionError || [EACCES, EPERM, EROFS].contains(posix ?? 0) {
            return L("Isomer darf in diesem Ordner nichts speichern. Im Menü „Speicherort jedes Mal fragen“ einschalten und einen anderen Ordner wählen.",
                     "Isomer can’t save in this folder. Turn on “Ask Where to Save” in the menu and pick another folder.")
        }
        if e.code == NSFileWriteOutOfSpaceError || posix == ENOSPC {
            return L("Auf dem Laufwerk ist nicht genug Platz.", "There isn’t enough space on the disk.")
        }
        if e.code == NSFileReadNoSuchFileError || e.code == NSFileNoSuchFileError || posix == ENOENT {
            return L("Die Datei ist nicht mehr da.", "The file is gone.")
        }
        return e.localizedDescription
    }

    /// One line per reason, so twenty damaged files don't give twenty identical lines
    static func grouped(_ problems: [(file: String, reason: String)]) -> [String] {
        var order: [String] = []
        var files: [String: [String]] = [:]
        for p in problems {
            if files[p.reason] == nil { order.append(p.reason) }
            files[p.reason, default: []].append(p.file)
        }
        return order.map { reason in
            let names = files[reason]!
            let shown = names.count > 3 ? names.prefix(2).joined(separator: ", ") + L(" und \(names.count - 2) weitere", " and \(names.count - 2) more")
                                        : names.joined(separator: ", ")
            return "\(shown): \(reason)"
        }
    }

    /// Alert title after a job, the same in the window and after a right-click
    static func outcomeTitle(_ action: String, isError: Bool, someDone: Bool) -> String {
        if someDone {
            return isError ? L("Nicht alles hat geklappt", "Not everything worked") : L("Nicht alles wurde umgewandelt", "Not everything was converted")
        }
        if !isError { return L("Nichts zu tun", "Nothing to do") }
        if action.hasPrefix("arc.pack") { return L("Packen hat nicht geklappt", "Couldn’t archive") }
        if action == "arc.unpack" { return L("Entpacken hat nicht geklappt", "Couldn’t unpack") }
        return L("Umwandeln hat nicht geklappt", "Couldn’t convert")
    }

    /// "custom:fmt=jpg;size=max1920;small=1" -> ["fmt": "jpg", "size": "max1920", "small": "1"]
    func options(_ op: String) -> [String: String] {
        var o: [String: String] = [:]
        for part in op.dropFirst("custom:".count).split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { o[kv[0]] = kv[1] }
        }
        return o
    }

    // MARK: Output

    private let fm = FileManager.default
    /// Folder picked by the user; nil = next to the original
    private var outputDir: URL?
    /// Result folders created by `folder`, their contents stay in them
    private var madeFolders: Set<URL> = []

    /// Free name in the folder: "Name.ext", otherwise "Name 2.ext" …
    func freeURL(_ dir: URL, _ name: String, _ ext: String) -> URL {
        var n = 1
        while true {
            let candidate = dir.appendingPathComponent(n == 1 ? name : "\(name) \(n)").appendingPathExtension(ext)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    func baseName(_ url: URL, _ suffix: String? = nil) -> String {
        // a folder "Fotos.2024" keeps its whole name
        let b = Kinds.isFolder(url) ? url.lastPathComponent : Kinds.stem(url)
        return suffix.map { "\(b) (\($0))" } ?? b
    }

    /// Writes to a hidden file in the same folder first and renames on success,
    /// so partial files never show up in Finder.
    @discardableResult
    func produce(_ dir: URL, _ name: String, _ ext: String, _ body: (URL) throws -> Void) throws -> URL {
        let dir = madeFolders.contains(dir.standardizedFileURL) ? dir : (outputDir ?? dir)
        // own hidden folder, so leftovers from helper tools are reliably removed too
        let work = dir.appendingPathComponent(".umwandeln-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        lock.lock(); workFolders.insert(work); lock.unlock()
        defer {
            try? fm.removeItem(at: work)
            lock.lock(); workFolders.remove(work); lock.unlock()
        }
        let tmp = work.appendingPathComponent("ausgabe").appendingPathExtension(ext)
        try body(tmp)
        if cancelled { throw Fail(L("Abgebrochen", "Cancelled")) }
        guard fm.fileExists(atPath: tmp.path) else { throw Fail(Self.cantConvert) }
        let final = freeURL(dir, name, ext)
        try fm.moveItem(at: tmp, to: final)
        outputs.append(final)
        return final
    }

    func alreadySmall(_ file: URL) -> String {
        L("\(file.lastPathComponent) ist schon gut komprimiert.", "\(file.lastPathComponent) is already well compressed.")
    }

    /// Keep the result only if it is noticeably smaller than the original
    func requireSmaller(_ out: URL, than src: URL, _ note: String) throws {
        if size(out) >= Int(Double(size(src)) * 0.95) { throw Note(note) }
    }

    func size(_ url: URL) -> Int { (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }

    /// Remove our own, still empty result folder again after cancelling
    func dropIfEmpty(_ dir: URL) {
        if (try? fm.contentsOfDirectory(atPath: dir.path).isEmpty) == true { try? fm.removeItem(at: dir) }
    }

    func folder(_ src: URL, _ suffix: String) throws -> URL {
        let parent = outputDir ?? src.deletingLastPathComponent()
        let name = baseName(src, suffix)
        var n = 1
        var dir = parent.appendingPathComponent(name, isDirectory: true)
        while fm.fileExists(atPath: dir.path) {
            n += 1
            dir = parent.appendingPathComponent("\(name) \(n)", isDirectory: true)
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        madeFolders.insert(dir.standardizedFileURL)
        return dir
    }

    // MARK: Helper tools

    static let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")

    static func tool(_ name: String) throws -> String {
        if name.hasPrefix("/") { return name }
        // bundled tools in the app first, then Homebrew
        for dir in [helpers.appendingPathComponent("bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        throw Fail(L("Isomer ist unvollständig installiert (\(name) fehlt). Bitte Isomer neu laden und installieren.", "Isomer is incompletely installed (\(name) is missing). Please download and install Isomer again."))
    }

    /// Runs a program; stdout lines go to onLine, error text is returned.
    @discardableResult
    func run(_ tool: String, _ args: [String], okCodes: Set<Int32> = [0], in cwd: URL? = nil, onLine: ((String) -> Void)? = nil) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: try Converter.tool(tool))
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        if tool == "gs", p.executableURL!.path.hasPrefix(Converter.helpers.path) {
            let share = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ghostscript").path
            var env = ProcessInfo.processInfo.environment
            env["GS_LIB"] = ["Resource/Init", "lib", "Resource/Font", "fonts", "iccprofiles"].map { "\(share)/\($0)" }.joined(separator: ":")
            p.environment = env
        }
        if tool == "/usr/bin/tar" {
            // names with umlauts need a UTF-8 locale, apps started from Finder have none
            var env = ProcessInfo.processInfo.environment
            env["LC_ALL"] = "en_US.UTF-8"
            env["COPYFILE_DISABLE"] = "1"
            p.environment = env
        }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        var errData = Data()
        let errQueue = DispatchQueue(label: "err")
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            errQueue.sync { errData.append(d) }
        }
        try p.run()
        lock.lock(); process = p; let stop = cancelled; lock.unlock()
        if stop { p.terminate() }
        if let onLine {
            var buffer = Data()
            while true {
                let d = out.fileHandleForReading.availableData
                if d.isEmpty { break }
                buffer.append(d)
                while let nl = buffer.firstIndex(of: 10) {
                    onLine(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
        } else {
            _ = out.fileHandleForReading.readDataToEndOfFile()
        }
        p.waitUntilExit()
        err.fileHandleForReading.readabilityHandler = nil
        lock.lock(); process = nil; lock.unlock()
        if cancelled { throw Fail(L("Abgebrochen", "Cancelled")) }
        if !okCodes.contains(p.terminationStatus) {
            let msg = errQueue.sync { String(decoding: errData, as: UTF8.self) }
                .split(separator: "\n").suffix(3).joined(separator: "\n")
            // Technical message only in the log, a readable sentence in the window
            FileHandle.standardError.write(Data("\(tool) (\(p.terminationStatus)): \(msg)\n".utf8))
            if msg.contains("No space left") { throw Fail(L("Auf dem Laufwerk ist nicht genug Platz.", "There isn’t enough space on the disk.")) }
            throw Fail(Self.cantConvert)
        }
        return p.terminationStatus
    }

    func capture(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        guard let path = try? Converter.tool(tool) else { return "" }
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Images

    private let imageTypes: [String: String] = [
        "jpg": "public.jpeg", "png": "public.png", "heic": "public.heic", "avif": "public.avif",
        "tiff": "public.tiff", "gif": "com.compuserve.gif", "bmp": "com.microsoft.bmp", "ico": "com.microsoft.ico",
        "icns": "com.apple.icns",
    ]
    private let lossyQuality: [String: Double] = ["jpg": 0.9, "heic": 0.82, "avif": 0.8]

    func source(_ url: URL) throws -> CGImageSource {
        if Kinds.norm(url) == "svg" { return try svgSource(url) }
        if ["eps", "ai"].contains(Kinds.norm(url)) { return try postScriptSource(url) }
        guard let s = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(s) > 0 else { throw Fail(Self.cantRead) }
        return s
    }

    /// SVG drawn as a PNG in memory: twice its size, at least 1024 px on the long side
    func svgSource(_ url: URL) throws -> CGImageSource {
        let fail = Fail(Self.cantRead)
        let data: Data = try onMain {
            guard let img = NSImage(contentsOf: url), img.size.width > 0, img.size.height > 0 else { throw fail }
            let long = max(img.size.width, img.size.height)
            let scale = min(max(2, 1024 / long), 8192 / long)
            let w = Int((img.size.width * scale).rounded()), h = Int((img.size.height * scale).rounded())
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw fail }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            img.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            guard let cg = ctx.makeImage() else { throw fail }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { throw fail }
            CGImageDestinationAddImage(dest, cg, nil)
            guard CGImageDestinationFinalize(dest) else { throw fail }
            return out as Data
        }
        guard let s = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(s) > 0 else { throw fail }
        return s
    }

    /// EPS and Illustrator files drawn by Ghostscript (Preview can no longer open EPS): first page, 300 dpi, transparent
    func postScriptSource(_ url: URL) throws -> CGImageSource {
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? fm.removeItem(at: tmp) }
        try run("gs", ["-sDEVICE=pngalpha", "-r300", "-dEPSCrop", "-dTextAlphaBits=4", "-dGraphicsAlphaBits=4",
                       "-dFirstPage=1", "-dLastPage=1", "-dNOPAUSE", "-dBATCH", "-dQUIET", "-dSAFER",
                       "-sOutputFile=" + tmp.path.replacingOccurrences(of: "%", with: "%%"), url.path])
        guard let data = try? Data(contentsOf: tmp), let s = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(s) > 0
        else { throw Fail(Self.cantRead) }
        return s
    }

    /// ICO holds at most 256 × 256: scaled down if needed and centered on a transparent square
    func iconImage(_ img: CGImage) -> CGImage {
        let side = min(256, max(img.width, img.height))
        let k = Double(side) / Double(max(img.width, img.height))
        let w = Double(img.width) * k, h = Double(img.height) * k
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (Double(side) - w) / 2, y: (Double(side) - h) / 2, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    /// Mac icon: square, in all the sizes macOS uses (16 to 1024 pixels)
    func writeICNS(_ img: CGImage, to url: URL) throws {
        let long = max(img.width, img.height)
        let sizes = [16, 32, 64, 128, 256, 512, 1024].filter { $0 <= max(long, 16) }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "com.apple.icns" as CFString, sizes.count, nil) else { throw Fail(Self.cantConvert) }
        for side in sizes {
            guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            let k = Double(side) / Double(long)
            let w = Double(img.width) * k, h = Double(img.height) * k
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: (Double(side) - w) / 2, y: (Double(side) - h) / 2, width: w, height: h))
            if let i = ctx.makeImage() { CGImageDestinationAddImage(dest, i, nil) }
        }
        guard CGImageDestinationFinalize(dest) else { throw Fail(Self.cantConvert) }
    }

    func pixelSize(_ s: CGImageSource) -> (Int, Int) {
        let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] ?? [:]
        var w = p[kCGImagePropertyPixelWidth] as? Int ?? 0
        var h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let o = p[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
        return (w, h)
    }

    /// Image with rotation applied, optionally scaled down
    func oriented(_ s: CGImageSource, maxPixel: Int? = nil) throws -> CGImage {
        let (w, h) = pixelSize(s)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel ?? max(w, h, 1),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(s, 0, opts as CFDictionary) else { throw Fail(Self.cantRead) }
        return img
    }

    func hasAlpha(_ img: CGImage) -> Bool {
        switch img.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    func flattened(_ img: CGImage) -> CGImage {
        guard hasAlpha(img) else { return img }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage() ?? img
    }

    /// Source metadata without rotation and pixel dimensions (they're wrong after redrawing)
    func carriedProperties(_ s: CGImageSource) -> [CFString: Any] {
        var p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] ?? [:]
        for k in [kCGImagePropertyOrientation, kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
            p.removeValue(forKey: k)
        }
        if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation)
            p[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension)
            exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension)
            p[kCGImagePropertyExifDictionary] = exif
        }
        return p
    }

    func write(_ img: CGImage, to url: URL, ext: String, quality: Double?, props: [CFString: Any] = [:]) throws {
        if ext == "webp" { return try writeWebP(img, to: url, quality: quality) }
        if ext == "icns" { return try writeICNS(img, to: url) }
        guard let type = imageTypes[ext],
              let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else { throw Fail(L("Dieser Mac kann \(ext.uppercased()) nicht speichern.", "This Mac can’t save \(ext.uppercased()).")) }
        var p = props
        if let q = quality ?? lossyQuality[ext] { p[kCGImageDestinationLossyCompressionQuality] = q }
        if ext == "tiff" { p[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5] } // LZW
        CGImageDestinationAddImage(dest, ext == "jpg" ? flattened(img) : ext == "ico" ? iconImage(img) : img, p as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Fail(Self.cantConvert) }
    }

    /// WebP via cwebp; lossless if quality is nil and the image has transparency or comes from PNG
    func writeWebP(_ img: CGImage, to url: URL, quality: Double?, lossless: Bool = false) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
        defer { try? fm.removeItem(at: tmp) }
        try write(img, to: tmp, ext: "png", quality: nil)
        var args = ["-quiet", "-mt", "-metadata", "icc"]
        args += lossless ? ["-lossless", "-z", "9"] : ["-q", String(Int((quality ?? 0.85) * 100)), "-sharp_yuv"]
        try run("cwebp", args + [tmp.path, "-o", url.path])
    }

    func image(_ op: String, _ file: URL) throws {
        if op.hasPrefix("custom:") { return try imageCustom(options(op), file) }
        if op == "mp4" { return try gifVideo(file) }
        let s = try source(file)
        let dir = file.deletingLastPathComponent()
        let ext = Kinds.norm(file)
        let writable = Set(imageTypes.keys).union(["webp"])

        // animated GIFs: Image I/O would keep only the first frame
        if ext == "gif", CGImageSourceGetCount(s) > 1 {
            if op.hasPrefix("max") || op.hasPrefix("scale") { return try animatedGIF(op, file, s) }
            if op == "strip" { throw Note(L("\(file.lastPathComponent): GIFs enthalten keine Orts- oder Kameradaten.", "\(file.lastPathComponent): GIFs hold no location or camera data.")) }
            if op == "webp", !salvaged.contains(where: { $0.contains(file.lastPathComponent) }) { salvaged.append(L("„\(file.lastPathComponent)“ ist animiert, WebP bekommt nur das erste Bild. Für Bewegung: in MP4 umwandeln.", "“\(file.lastPathComponent)” is animated, the WebP only gets the first frame. To keep the motion: convert to MP4.")) }
        }

        switch op {
        case "jpg", "png", "heic", "avif", "tiff", "webp", "gif", "bmp", "ico", "icns":
            try produce(dir, baseName(file), op) { out in
                if op == "icns" {
                    try writeICNS(try oriented(s), to: out)
                } else if op == "ico" {
                    try write(try oriented(s), to: out, ext: "ico", quality: nil)
                } else if op == "webp" {
                    let img = try oriented(s)
                    try writeWebP(img, to: out, quality: nil, lossless: ["png", "gif", "bmp", "tiff"].contains(ext))
                } else if try op == "avif" || op == "jpg" && hasAlpha(oriented(s, maxPixel: 64)) {
                    // AVIF: Image I/O drops the rotation of the source, so the pixels are turned instead
                    try write(try oriented(s), to: out, ext: op, quality: nil, props: carriedProperties(s))
                } else {
                    // Straight from the source: rotation and metadata are preserved
                    guard let dest = CGImageDestinationCreateWithURL(out as CFURL, imageTypes[op]! as CFString, 1, nil) else { throw Fail(Self.cantConvert) }
                    var p: [CFString: Any] = [:]
                    if let q = lossyQuality[op] { p[kCGImageDestinationLossyCompressionQuality] = q }
                    if op == "tiff" { p[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5] }
                    CGImageDestinationAddImageFromSource(dest, s, 0, p as CFDictionary)
                    guard CGImageDestinationFinalize(dest) else { throw Fail(Self.cantConvert) }
                }
            }

        case "pdf" where ["eps", "ai"].contains(ext):
            // stays vector
            try produce(dir, baseName(file), "pdf") { out in
                try run("gs", ["-sDEVICE=pdfwrite", "-dEPSCrop", "-dNOPAUSE", "-dBATCH", "-dQUIET", "-dSAFER",
                               "-sOutputFile=" + out.path.replacingOccurrences(of: "%", with: "%%"), file.path])
            }

        case "pdf":
            try produce(dir, baseName(file), "pdf") { out in
                let doc = PDFDocument()
                doc.insert(try pdfPage(file), at: 0)
                guard doc.write(to: out) else { throw Fail(Self.cantConvert) }
            }

        case "compress":
            let name = baseName(file, L("komprimiert", "compressed"))
            let tooSmall = Note(alreadySmall(file))
            if ext == "gif" { throw Note(L("GIFs lassen sich nicht weiter verkleinern. Tipp: in MP4 umwandeln, das ist viel kleiner.", "GIFs can’t be made smaller. Tip: convert to MP4, it’s much smaller.")) }
            let alpha = try hasAlpha(oriented(s, maxPixel: 64))
            // Transparency is only preserved as PNG (JPEG would get black areas)
            if ext == "png" || (alpha && !["heic", "avif", "webp"].contains(ext)) {
                let input = ext == "png" ? file : nil
                try produce(dir, name, "png") { out in
                    var src = input
                    let tmp = out.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
                    defer { try? fm.removeItem(at: tmp) }
                    if src == nil { try write(try oriented(s), to: tmp, ext: "png", quality: nil); src = tmp }
                    // 98/99 = quality not reachable / not smaller
                    let code = try run("pngquant", ["--quality=65-92", "--speed", "1", "--skip-if-larger", "--strip", "--force", "--output", out.path, "--", src!.path], okCodes: [0, 98, 99])
                    if code != 0 { throw tooSmall }
                    try requireSmaller(out, than: file, tooSmall.text)
                }
                return
            }
            let target = ["jpg", "heic", "avif", "webp"].contains(ext) ? ext : "jpg"
            let q: Double = ["jpg": 0.72, "heic": 0.6, "avif": 0.6, "webp": 0.75][target]!
            try produce(dir, name, target) { out in
                if target == "webp" {
                    try writeWebP(try oriented(s), to: out, quality: q)
                } else {
                    guard let dest = CGImageDestinationCreateWithURL(out as CFURL, imageTypes[target]! as CFString, 1, nil) else { throw Fail(Self.cantConvert) }
                    CGImageDestinationAddImageFromSource(dest, s, 0, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
                    guard CGImageDestinationFinalize(dest) else { throw Fail(Self.cantConvert) }
                }
                try requireSmaller(out, than: file, tooSmall.text)
            }

        case let o where o.hasPrefix("max") || o.hasPrefix("scale"):
            let (w, h) = pixelSize(s)
            let long = max(w, h)
            let target: Int
            let label: String
            if o.hasPrefix("max") {
                target = Int(o.dropFirst(3))!
                label = "\(target) px"
                if long <= target { throw Note(L("\(file.lastPathComponent) ist schon kleiner als \(target) px.", "\(file.lastPathComponent) is already smaller than \(target) px.")) }
            } else {
                let pct = Int(o.dropFirst(5))!
                target = max(1, long * pct / 100)
                label = "\(pct) %"
            }
            let outExt = writable.contains(ext) ? ext : "jpg"
            try produce(dir, baseName(file, label), outExt) { out in
                let img = try oriented(s, maxPixel: target)
                try write(img, to: out, ext: outExt, quality: outExt == "webp" ? 0.85 : nil, props: carriedProperties(s))
            }

        case "strip":
            let outExt = imageTypes[ext] != nil ? ext : (ext == "webp" ? "webp" : "jpg")
            try produce(dir, baseName(file, L("ohne Metadaten", "no metadata")), outExt) { out in
                if outExt == "webp" { return try writeWebP(try oriented(s), to: out, quality: 0.9) }
                if outExt == ext, let dest = CGImageDestinationCreateWithURL(out as CFURL, imageTypes[ext]! as CFString, 1, nil) {
                    // lossless: only the metadata is replaced, rotation stays
                    let orientation = (CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? Int ?? 1
                    let meta = CGImageMetadataCreateMutable()
                    if orientation != 1 {
                        CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, orientation as CFNumber)
                    }
                    let opts: [CFString: Any] = [
                        kCGImageDestinationMetadata: meta,
                        kCGImageDestinationMergeMetadata: false,
                        kCGImageMetadataShouldExcludeGPS: true,
                        kCGImageMetadataShouldExcludeXMP: true,
                    ]
                    var err: Unmanaged<CFError>?
                    if CGImageDestinationCopyImageSource(dest, s, opts as CFDictionary, &err) { return }
                }
                try? fm.removeItem(at: out)
                try write(try oriented(s), to: out, ext: outExt, quality: outExt == "jpg" ? 0.92 : nil)   // re-encoded, without metadata
            }

        default:
            throw Fail(L("Unbekannte Bildaktion \(op)", "Unknown image action \(op)"))
        }
    }

    /// Smaller animated GIF with every frame, through ffmpeg (palette per GIF, so colors stay right)
    func animatedGIF(_ op: String, _ file: URL, _ s: CGImageSource) throws {
        let long = max(pixelSize(s).0, pixelSize(s).1)
        let target: Int, label: String
        if op.hasPrefix("max") {
            target = Int(op.dropFirst(3))!
            label = "\(target) px"
            if long <= target { throw Note(L("\(file.lastPathComponent) ist schon kleiner als \(target) px.", "\(file.lastPathComponent) is already smaller than \(target) px.")) }
        } else {
            let pct = Int(op.dropFirst(5))!
            target = max(1, long * pct / 100)
            label = "\(pct) %"
        }
        let filter = "scale='if(gt(iw,ih),\(target),-1)':'if(gt(iw,ih),-1,\(target))':flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=sierra2_4a"
        try produce(file.deletingLastPathComponent(), baseName(file, label), "gif") {
            try ffmpeg(file, ["-vf", filter, "-loop", "0"], out: $0, duration: 0)
        }
    }

    /// Format, size, compression and metadata in one pass
    func imageCustom(_ o: [String: String], _ file: URL) throws {
        let ext = Kinds.norm(file)
        let fmt = o["fmt"].flatMap { $0 == "same" ? nil : $0 } ?? ext
        if fmt == "mp4" { return try gifVideo(file) }
        if fmt == "ico" || fmt == "icns" { return try image(fmt, file) }   // always at most 256 px, nothing to resize or compress
        let size = o["size"] ?? ""
        let small = o["small"] == "1", strip = o["strip"] == "1"
        let changes = fmt != ext
        // animated GIFs: the paths that keep every frame
        if ext == "gif", let s = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(s) > 1 {
            if fmt == "gif" { return try image(!size.isEmpty ? size : small ? "compress" : "strip", file) }
            if fmt == "webp" { salvaged.append(L("„\(file.lastPathComponent)“ ist animiert, WebP bekommt nur das erste Bild. Für Bewegung: in MP4 umwandeln.", "“\(file.lastPathComponent)” is animated, the WebP only gets the first frame. To keep the motion: convert to MP4.")) }
        }
        switch [changes, !size.isEmpty, small, strip].filter({ $0 }).count {
        case 0: throw Note(L("\(file.lastPathComponent): Es gibt nichts zu ändern.", "\(file.lastPathComponent): nothing to change."))
        case 1:
            // single change: proven path (lossless where possible)
            if changes { return try image(fmt, file) }
            if !size.isEmpty { return try image(size, file) }
            return try image(small ? "compress" : "strip", file)
        default: break
        }
        let s = try source(file)
        let writable = Set(imageTypes.keys).union(["webp"])
        let target = writable.contains(fmt) ? fmt : "jpg"
        var labels: [String] = []
        var maxPixel: Int?
        if !size.isEmpty {
            let (w, h) = pixelSize(s)
            let long = max(w, h)
            if size.hasPrefix("max"), let t = Int(size.dropFirst(3)) {
                if long > t { maxPixel = t; labels.append("\(t) px") }   // never enlarge
            } else if size.hasPrefix("scale"), let pct = Int(size.dropFirst(5)) {
                maxPixel = max(1, long * pct / 100); labels.append("\(pct) %")
            }
        }
        // a smaller size step also compresses a bit; the size already says it in the name
        if small && maxPixel == nil { labels.append(L("komprimiert", "compressed")) }
        if strip { labels.append(L("ohne Metadaten", "no metadata")) }
        let name = labels.isEmpty ? baseName(file) : baseName(file, labels.joined(separator: ", "))
        try produce(file.deletingLastPathComponent(), name, target) { out in
            let img = try oriented(s, maxPixel: maxPixel)
            let props = strip ? [:] : carriedProperties(s)
            switch target {
            case "webp":
                try writeWebP(img, to: out, quality: small ? 0.75 : nil, lossless: !small && ["png", "gif", "bmp", "tiff"].contains(ext))
            case "png" where small:
                let tmp = out.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
                defer { try? fm.removeItem(at: tmp) }
                try write(img, to: tmp, ext: "png", quality: nil, props: props)
                let code = try run("pngquant", ["--quality=65-92", "--speed", "1", "--skip-if-larger", "--force"] + (strip ? ["--strip"] : [])
                                   + ["--output", out.path, "--", tmp.path], okCodes: [0, 98, 99])
                if code != 0 { try fm.copyItem(at: tmp, to: out) }
            default:
                let q: Double? = small ? ["jpg": 0.72, "heic": 0.6, "avif": 0.6][target] : nil
                try write(img, to: out, ext: target, quality: q, props: props)
            }
        }
    }

    /// Animated GIF as an MP4 video (H.264 needs even sides)
    func gifVideo(_ file: URL) throws {
        let p = probe(file)
        let args = ["-movflags", "+faststart", "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2:flags=lanczos"] + h264(20) + ["-an"]
        try produce(file.deletingLastPathComponent(), baseName(file), "mp4") { try ffmpeg(file, args, out: $0, duration: p.duration) }
    }

    // MARK: PDF

    /// Image as a PDF page: long side as large as A4, full resolution is preserved
    func pdfPage(_ file: URL) throws -> PDFPage {
        let s = try source(file)
        let img = try oriented(s)
        let w = Double(img.width), h = Double(img.height)
        let scale = 842 / max(w, h)
        let ns = NSImage(cgImage: img, size: NSSize(width: w * scale, height: h * scale))
        let box = NSRect(x: 0, y: 0, width: w * scale, height: h * scale)
        guard let page = PDFPage(image: ns, options: [.mediaBox: NSValue(rect: box), .compressionQuality: 0.9]) else { throw Fail(Self.cantConvert) }
        return page
    }

    func openPDF(_ file: URL) throws -> PDFDocument {
        guard let doc = PDFDocument(url: file) else { throw Fail(Self.cantRead) }
        if doc.isLocked {
            if let password, doc.unlock(withPassword: password) { return doc }
            guard let given = askPassword(file, false) else {
                // Cancel in the password dialog stops the whole job, without an error and without asking again for the next file
                lock.lock(); cancelled = true; needsPassword = true; lock.unlock()
                throw Fail(L("Abgebrochen", "Cancelled"))
            }
            guard doc.unlock(withPassword: given) else { throw Fail(L("Falsches Passwort.", "Wrong password.")) }
            password = given
        }
        return doc
    }

    func save(_ pages: [PDFPage], to url: URL) throws {
        let doc = PDFDocument()
        for (i, p) in pages.enumerated() { doc.insert(p.copy() as! PDFPage, at: i) }
        guard doc.write(to: url) else { throw Fail(Self.cantConvert) }
    }

    /// Files of different kinds, each by its own kind:
    /// compat = photos to JPEG and videos to MP4, pdf = everything to PDF, compress = each made smaller its own way
    func mixed(_ op: String, _ file: URL) throws {
        let ext = Kinds.norm(file)
        switch (op, Kinds.kind(file)) {
        case ("compat", .image):
            // JPEG, PNG and GIF open everywhere already
            if ["jpg", "png", "gif"].contains(ext) { return }
            try image("jpg", file)
        case ("compat", .video):
            if ext == "mp4" { return }
            try video("mp4", file)
        case ("pdf", .image): try image("pdf", file)
        case ("pdf", .document): try document("pdf", file)
        case ("pdf", .sheet), ("pdf", .slides): try office("pdf", file)
        case ("pdf", .pdf): return
        case ("compress", .image): try image("compress", file)
        case ("compress", .video): try video("compress", file)
        case ("compress", .audio): try audio("compress", file)
        case ("compress", .pdf): try pdf("compress", file)
        default: return   // e.g. a PDF in a folder of photos: stays as it is
        }
    }

    /// Pictures, PDFs, Word files, spreadsheets and presentations as one PDF, in the order of the selection
    func mergeMixed(_ files: [URL], dir: URL?, name: String? = nil) throws {
        let work = fm.temporaryDirectory.appendingPathComponent("isomer-merge-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let outer = progress
        var parts: [URL] = []
        for (i, f) in files.enumerated() {
            if cancelled { return }
            outer(Double(i) / Double(files.count) * 0.8)
            switch Kinds.kind(f) {
            case .pdf, .image:
                parts.append(f)
            default:
                // converted into the work folder, then taken out of the results again
                outputDir = work
                progress = { _ in }
                defer { progress = outer }
                let before = outputs.count
                if Kinds.kind(f) == .document { try document("pdf", f) } else { try office("pdf", f) }
                guard outputs.count > before, let pdf = outputs.last else { throw Fail(L("\(f.lastPathComponent) ließ sich nicht in PDF umwandeln.", "Couldn’t turn \(f.lastPathComponent) into a PDF.")) }
                outputs.removeLast(outputs.count - before)
                parts.append(pdf)
            }
        }
        outputDir = dir
        try mergePDF(parts, dir: dir ?? files[0].deletingLastPathComponent(), name: name)
        if !outputs.isEmpty { converted = files }
    }

    func mergePDF(_ files: [URL], dir: URL? = nil, name: String? = nil) throws {
        let dir = dir ?? files[0].deletingLastPathComponent()
        try produce(dir, name ?? L("Zusammengefügt", "Merged"), "pdf") { out in
            var pages: [PDFPage] = []
            var sources: [PDFDocument] = []   // keep the documents alive that the pages belong to
            for (i, f) in files.enumerated() {
                if cancelled { return }
                progress(Double(i) / Double(files.count))
                if Kinds.kind(f) == .pdf {
                    let d = try openPDF(f)
                    sources.append(d)
                    for n in 0..<d.pageCount { if let p = d.page(at: n) { pages.append(p) } }
                } else {
                    // image page written to a file right away, so decoded images don't pile up in memory
                    let part = out.deletingLastPathComponent().appendingPathComponent("seite-\(i).pdf")
                    try autoreleasepool {
                        let single = PDFDocument()
                        single.insert(try pdfPage(f), at: 0)
                        guard single.write(to: part) else { throw Fail(Self.cantConvert) }
                    }
                    guard let d = PDFDocument(url: part), let p = d.page(at: 0) else { throw Fail(Self.cantConvert) }
                    sources.append(d)
                    pages.append(p)
                }
            }
            try save(pages, to: out)
        }
    }

    func pdf(_ action: String, _ file: URL) throws {
        let dir = file.deletingLastPathComponent()
        let parts = action.split(separator: ":", maxSplits: 1).map(String.init)
        let op = parts[0]
        let given = parts.count > 1 ? parts[1] : nil
        switch op {
        case "jpg", "png":
            let doc = try openPDF(file)
            let n = doc.pageCount
            let target = n == 1 ? dir : try folder(file, L("Bilder", "Images"))
            let digits = String(n).count
            for i in 0..<n {
                if cancelled { if target != dir { dropIfEmpty(target) }; return }
                progress(Double(i) / Double(n))
                guard let page = doc.page(at: i) else { continue }
                let name = n == 1 ? baseName(file) : L("Seite ", "Page ") + String(repeating: "0", count: max(0, digits - String(i + 1).count)) + "\(i + 1)"
                try produce(target, name, op) { out in
                    try write(try render(page, dpi: 200), to: out, ext: op, quality: op == "jpg" ? 0.9 : nil)
                }
            }

        case "txt":
            let doc = try openPDF(file)
            var text = doc.string ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = try recognizedText(doc) }   // scanned
            if cancelled { return }
            try produce(dir, baseName(file), "txt") { out in try text.write(to: out, atomically: false, encoding: .utf8) }

        case "docx", "epub":
            let doc = try openPDF(file)
            let all = NSMutableAttributedString()
            for i in 0..<doc.pageCount {
                if let a = doc.page(at: i)?.attributedString {
                    if all.length > 0 { all.append(NSAttributedString(string: op == "epub" ? "\n" : "\n\u{0C}")) }
                    all.append(a)
                }
            }
            if all.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // scanned: recognized text as plain paragraphs
                all.setAttributedString(NSAttributedString(string: try recognizedText(doc), attributes: [
                    .font: NSFont(name: "Helvetica Neue", size: 11) ?? NSFont.systemFont(ofSize: 11),
                ]))
                if cancelled { return }
            }
            try produce(dir, baseName(file), op) { out in
                if op == "epub" { return try writeEPUB(reflow(all), title: baseName(file), to: out) }
                let data = try all.data(from: NSRange(location: 0, length: all.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
                try data.write(to: out)
            }

        case "split":
            let doc = try openPDF(file)
            let n = doc.pageCount
            if n < 2 { throw Note(L("\(file.lastPathComponent) hat nur eine Seite.", "\(file.lastPathComponent) has only one page.")) }
            let target = try folder(file, L("Seiten", "Pages"))
            let digits = String(n).count
            for i in 0..<n {
                if cancelled { dropIfEmpty(target); return }
                progress(Double(i) / Double(n))
                let num = String(repeating: "0", count: max(0, digits - String(i + 1).count)) + "\(i + 1)"
                try produce(target, "\(baseName(file)) – " + L("Seite", "Page") + " \(num)", "pdf") { out in try save([doc.page(at: i)!], to: out) }
            }

        case "halves":
            let doc = try openPDF(file)
            let n = doc.pageCount
            if n < 2 { throw Note(L("\(file.lastPathComponent) hat nur eine Seite.", "\(file.lastPathComponent) has only one page.")) }
            let mid = (n + 1) / 2
            let pages = (0..<n).compactMap { doc.page(at: $0) }
            try produce(dir, baseName(file, L("Teil 1", "Part 1")), "pdf") { try save(Array(pages[0..<mid]), to: $0) }
            try produce(dir, baseName(file, L("Teil 2", "Part 2")), "pdf") { try save(Array(pages[mid...]), to: $0) }

        case "pick":
            let doc = try openPDF(file)
            guard let input = given ?? askPages(file, doc.pageCount) else { return }
            let indices = try parsePages(input, count: doc.pageCount)
            let label = input.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ",", with: ", ")
                .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            try produce(dir, baseName(file, (indices.count == 1 ? L("Seite ", "Page ") : L("Seiten ", "Pages ")) + label), "pdf") { out in
                try save(indices.compactMap { doc.page(at: $0) }, to: out)
            }

        case "lock":
            if PDFDocument(url: file)?.isEncrypted == true {
                throw Note(L("\(file.lastPathComponent) hat schon ein Passwort.", "\(file.lastPathComponent) already has a password."))
            }
            let doc = try openPDF(file)
            // the same password for every file of this run
            if password == nil {
                guard let new = askPassword(file, true), !new.isEmpty else { lock.lock(); cancelled = true; needsPassword = true; lock.unlock(); return }
                password = new
            }
            try produce(dir, baseName(file, L("geschützt", "protected")), "pdf") { out in
                guard doc.write(to: out, withOptions: [.userPasswordOption: password!, .ownerPasswordOption: password!]) else {
                    throw Fail(Self.cantConvert)
                }
            }

        case "unlock":
            guard let probe = PDFDocument(url: file) else { throw Fail(Self.cantRead) }
            if !probe.isEncrypted { throw Note(L("\(file.lastPathComponent) hat kein Passwort.", "\(file.lastPathComponent) has no password.")) }
            let doc = try openPDF(file)
            try produce(dir, baseName(file, L("ohne Passwort", "unlocked")), "pdf") { out in
                // a copy of the pages: writing the opened file again would keep the encryption
                let plain = PDFDocument()
                for i in 0..<doc.pageCount { if let p = doc.page(at: i)?.copy() as? PDFPage { plain.insert(p, at: plain.pageCount) } }
                if let attrs = doc.documentAttributes { plain.documentAttributes = attrs }
                guard plain.write(to: out) else { throw Fail(Self.cantConvert) }
            }
            if PDFDocument(url: outputs.last!)?.isEncrypted == true {
                try? fm.removeItem(at: outputs.removeLast())
                throw Fail(L("Das Passwort ließ sich nicht entfernen.", "The password couldn’t be removed."))
            }

        case "rotateR", "rotateL":
            let doc = try openPDF(file)
            for i in 0..<doc.pageCount {
                if let p = doc.page(at: i) { p.rotation = (p.rotation + (op == "rotateR" ? 90 : 270)) % 360 }
            }
            try produce(dir, baseName(file, L("gedreht", "rotated")), "pdf") { out in
                guard doc.write(to: out) else { throw Fail(Self.cantConvert) }
            }

        case "compress", "compress2":
            // Ghostscript can't read the password; the result would lose its protection anyway
            if PDFDocument(url: file)?.isEncrypted == true {
                throw Note(L("\(file.lastPathComponent) ist geschützt. Erst das Passwort entfernen, dann verkleinern.",
                             "\(file.lastPathComponent) is protected. Remove the password first, then make it smaller."))
            }
            let strong = op == "compress2"
            let res = strong ? "100" : "150"
            try produce(dir, baseName(file, L("komprimiert", "compressed")), "pdf") { out in
                progress(nil)
                try run("gs", [
                    "-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.6", "-dNOPAUSE", "-dBATCH", "-dQUIET", "-dSAFER",
                    "-dPDFSETTINGS=" + (strong ? "/screen" : "/ebook"),
                    "-dDetectDuplicateImages=true", "-dCompressFonts=true", "-dSubsetFonts=true",
                    "-dDownsampleColorImages=true", "-dColorImageResolution=\(res)", "-dColorImageDownsampleThreshold=1.3",
                    "-dDownsampleGrayImages=true", "-dGrayImageResolution=\(res)", "-dGrayImageDownsampleThreshold=1.3",
                    "-dDownsampleMonoImages=true", "-dMonoImageResolution=300",
                    "-sOutputFile=" + out.path.replacingOccurrences(of: "%", with: "%%"), file.path,   // gs reads % in the output name as a page-number format
                ])
                try requireSmaller(out, than: file, strong ? alreadySmall(file) : L("\(file.lastPathComponent) ist schon gut komprimiert. „Stark verkleinern“ holt vielleicht noch mehr heraus.", "\(file.lastPathComponent) is already well compressed. “Make much smaller” may still help."))
            }

        default:
            throw Fail(L("Unbekannte PDF-Aktion \(op)", "Unknown PDF action \(op)"))
        }
    }

    /// Text of a scanned PDF, read page by page with the system's text recognition
    func recognizedText(_ doc: PDFDocument) throws -> String {
        var pages: [String] = []
        let n = doc.pageCount
        for i in 0..<n {
            if cancelled { return "" }
            progress(Double(i) / Double(max(n, 1)))
            guard let page = doc.page(at: i) else { continue }
            let text: String = try autoreleasepool {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true
                try VNImageRequestHandler(cgImage: try render(page, dpi: 200)).perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }
            if !text.isEmpty { pages.append(text) }
        }
        if pages.isEmpty { throw Fail(L("Im PDF wurde kein Text gefunden.", "No text was found in the PDF.")) }
        return pages.joined(separator: "\n\n")
    }

    func render(_ page: PDFPage, dpi: Double) throws -> CGImage {
        let box = page.bounds(for: .mediaBox)
        let rotated = page.rotation % 180 != 0
        let pw = rotated ? box.height : box.width, ph = rotated ? box.width : box.height
        let scale = dpi / 72
        let w = Int((pw * scale).rounded()), h = Int((ph * scale).rounded())
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Fail(Self.cantConvert) }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        guard let img = ctx.makeImage() else { throw Fail(Self.cantConvert) }
        return img
    }

    /// "1-3, 5, 8-" → zero-based page indices in order
    func parsePages(_ text: String, count: Int) throws -> [Int] {
        var result: [Int] = []
        // treat "1 - 3" and "1–3" like "1-3"
        let cleaned = text.replacingOccurrences(of: "\\s*[-–—]\\s*", with: "-", options: .regularExpression)
        for raw in cleaned.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " }) {
            let part = String(raw)
            if part.isEmpty { continue }
            if part.contains("-") {
                let ends = part.split(separator: "-", omittingEmptySubsequences: false)
                guard ends.count == 2 else { throw Fail(L("„\(part)“ ist keine Seitenangabe. Beispiel: 1-3, 5, 8-", "“\(part)” isn’t a page range. Example: 1-3, 5, 8-")) }
                let a: Int? = ends[0].isEmpty ? 1 : Int(ends[0])
                let b = ends.count > 1 && !ends[1].isEmpty ? Int(ends[1]) : count
                guard let a, let b, a >= 1, b <= count, a <= b else { throw Fail(L("Seite „\(part)“ gibt es nicht, das PDF hat \(count == 1 ? "nur eine Seite" : "\(count) Seiten").", "There is no page “\(part)”, the PDF has \(count == 1 ? "only one page" : "\(count) pages").")) }
                result += (a...b).map { $0 - 1 }
            } else {
                guard let n = Int(part), n >= 1, n <= count else { throw Fail(L("Seite „\(part)“ gibt es nicht, das PDF hat \(count == 1 ? "nur eine Seite" : "\(count) Seiten").", "There is no page “\(part)”, the PDF has \(count == 1 ? "only one page" : "\(count) pages").")) }
                result.append(n - 1)
            }
        }
        if result.isEmpty { throw Fail(L("Keine Seiten angegeben.", "No pages given.")) }
        return result
    }

    // MARK: Video and audio

    struct Probe {
        var v = "", a = "", pix = "", bits = 0, duration = 0.0
        /// a cover picture next to the sound (songs, podcasts)
        var cover = false
        /// neither picture nor sound found: unreadable, e.g. a recording that was cut off
        var empty: Bool { v.isEmpty && a.isEmpty }
        /// H.264/HEVC that Apple devices play: copied as it is; 4:4:4 or 10-bit H.264 is re-encoded instead
        var playable: Bool {
            switch v {
            case "h264": ["yuv420p", "yuvj420p"].contains(pix)
            case "hevc": ["yuv420p", "yuvj420p", "yuv420p10le"].contains(pix)
            default: true
            }
        }
    }

    /// The two sentences for everything that goes wrong inside a file; the details are only in the log
    static let cantRead = L("Die Datei lässt sich nicht lesen. Vielleicht ist sie beschädigt.",
                            "The file can’t be read. It may be damaged.")
    static let cantConvert = L("Die Datei ließ sich nicht umwandeln. Vielleicht ist sie beschädigt oder ungewöhnlich aufgebaut.",
                               "The file couldn’t be converted. It may be damaged or unusually built.")

    static let unreadable = L("Die Datei ist beschädigt oder unvollständig (etwa eine abgebrochene Aufnahme) und lässt sich nicht lesen.",
                              "The file is damaged or incomplete (a recording that was cut off, for example) and can’t be read.")

    /// Fills gaps that damaged files leave in the sound with silence, so picture and sound stay together
    let fill = ["-af", "aresample=async=1"]

    /// One ffprobe call for video codec, audio codec, bit depth and duration
    func probe(_ file: URL) -> Probe {
        var r = Probe()
        let out = capture("ffprobe", ["-v", "error", "-show_entries",
                                      "stream=codec_type,codec_name,pix_fmt,bits_per_raw_sample:stream_disposition=attached_pic:format=duration",
                                      "-of", "json", file.path])
        guard let json = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] else { return r }
        let streams = json["streams"] as? [[String: Any]] ?? []
        // cover art (in songs, podcasts, audiobooks) doesn't count as picture
        let cover = { (s: [String: Any]) in (s["disposition"] as? [String: Any])?["attached_pic"] as? Int == 1 }
        if let v = streams.first(where: { $0["codec_type"] as? String == "video" && !cover($0) }) {
            r.v = v["codec_name"] as? String ?? ""
            r.pix = v["pix_fmt"] as? String ?? ""
        }
        r.cover = streams.contains { $0["codec_type"] as? String == "video" && cover($0) }
        if let a = streams.first(where: { $0["codec_type"] as? String == "audio" }) {
            r.a = a["codec_name"] as? String ?? ""
            r.bits = Int(a["bits_per_raw_sample"] as? String ?? "") ?? 0
        }
        r.duration = Double((json["format"] as? [String: Any])?["duration"] as? String ?? "") ?? 0
        return r
    }

    /// `retry`: other arguments to try if the first ones fail, e.g. re-encoding when copying a damaged file doesn't work
    func ffmpeg(_ input: URL, _ args: [String], out: URL, duration: Double, retry: [String]? = nil) throws {
        progress(duration > 0 ? 0 : nil)
        // genpts: make up missing timestamps (old AVI files, damaged recordings) instead of failing
        let full = ["-hide_banner", "-nostdin", "-y", "-fflags", "+genpts", "-i", input.path] + args
            + ["-max_muxing_queue_size", "4096", "-progress", "pipe:1", "-nostats", "-loglevel", "error", out.path]
        do {
            try run("ffmpeg", full) { line in
                if duration > 0, line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) {
                    self.progress(min(1, us / 1_000_000 / duration))
                }
            }
        } catch {
            guard let retry, !cancelled else { throw error }
            try? fm.removeItem(at: out)
            return try ffmpeg(input, retry, out: out, duration: duration)
        }
        // damaged files: ffmpeg keeps what it can read; say so if a good part is missing (not when cut on purpose)
        guard duration > 2, !args.contains("-t") else { return }
        let got = Double(capture("ffprobe", ["-v", "quiet", "-show_entries", "format=duration", "-of", "csv=p=0", out.path])) ?? 0
        // measured against the input streams that were written (a song shorter than its video isn't damage)
        let written = Set(lengths(out).keys)
        let wanted = lengths(input).filter { written.contains($0.key) }.values.max() ?? duration
        if got > 0, got < min(duration, wanted) * 0.9 {
            let t = { (s: Double) in String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
            salvaged.append(L("„\(input.lastPathComponent)“ ist beschädigt: Nur \(t(got)) von \(t(duration)) ließen sich retten.",
                              "“\(input.lastPathComponent)” is damaged: only \(t(got)) of \(t(duration)) could be saved."))
        }
    }

    /// Length of the first picture and the first sound stream ("video"/"audio"), cover pictures left out
    func lengths(_ url: URL) -> [String: Double] {
        let out = capture("ffprobe", ["-v", "quiet", "-show_entries", "stream=codec_type,duration:stream_tags=DURATION:stream_disposition=attached_pic",
                                      "-of", "json", url.path])
        let streams = ((try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any])?["streams"] as? [[String: Any]] ?? []
        var r: [String: Double] = [:]
        for st in streams {
            guard let type = st["codec_type"] as? String, ["video", "audio"].contains(type), r[type] == nil,
                  (st["disposition"] as? [String: Any])?["attached_pic"] as? Int != 1 else { continue }
            // MKV keeps the length as a tag "00:01:23.456"
            let tag = ((st["tags"] as? [String: Any])?["DURATION"] as? String).map { t in
                t.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            }
            if let d = Double(st["duration"] as? String ?? "") ?? tag, d > 0 { r[type] = d }
        }
        return r
    }

    func h264(_ crf: Int) -> [String] {
        ["-c:v", "libx264", "-crf", String(crf), "-preset", "medium", "-pix_fmt", "yuv420p"]
    }

    func hevc(_ crf: Int, tenBit: Bool) -> [String] {
        ["-c:v", "libx265", "-crf", String(crf), "-preset", "fast", "-tag:v", "hvc1",
         "-pix_fmt", tenBit ? "yuv420p10le" : "yuv420p", "-x265-params", "log-level=error"]
    }

    func video(_ op: String, _ file: URL) throws {
        if op.hasPrefix("custom:") { return try videoCustom(options(op), file) }
        let dir = file.deletingLastPathComponent()
        let p = probe(file)
        if p.empty { throw Fail(fm.fileExists(atPath: file.path) ? Self.unreadable : L("Die Datei ist nicht mehr da.", "The file is gone.")) }
        if p.v.isEmpty { return try soundOnly(op, file, p) }
        let ext = Kinds.norm(file)
        let tenBit = p.pix.contains("10") || p.pix.contains("12")
        let maps = ["-map", "0:v:0", "-map", "0:a:0?", "-map_metadata", "0"]
        let aacArgs = ["-c:a", "aac_at", "-b:a", "192k"] + fill
        let reencode = maps + (tenBit ? hevc(22, tenBit: true) : h264(20)) + aacArgs

        switch op {
        case "mp4", "mov":
            let okV: Set<String> = op == "mp4" ? ["h264", "hevc"] : ["h264", "hevc", "prores", "mjpeg"]
            let okA: Set<String> = op == "mp4" ? ["", "aac", "mp3", "alac", "ac3", "eac3"] : ["", "aac", "alac", "mp3", "pcm_s16le", "pcm_s24le"]
            var args = maps
            if okV.contains(p.v) && p.playable && okA.contains(p.a) {
                args += ["-c", "copy"] + (p.v == "hevc" ? ["-tag:v", "hvc1"] : [])   // remux losslessly
            } else if okV.contains(p.v) && p.playable {
                args += ["-c:v", "copy"] + (p.v == "hevc" ? ["-tag:v", "hvc1"] : []) + aacArgs
            } else {
                args = reencode
            }
            let fast = ["-movflags", "+faststart"]
            try produce(dir, baseName(file), op) {
                try ffmpeg(file, args + fast, out: $0, duration: p.duration, retry: args == reencode ? nil : reencode + fast)
            }

        case "mkv":
            // MKV holds almost any codec: just repack
            let args = ["-map", "0:v:0", "-map", "0:a:0?", "-map_metadata", "0", "-c", "copy"]
            try produce(dir, baseName(file), "mkv") { try ffmpeg(file, args, out: $0, duration: p.duration, retry: reencode) }

        case "webm":
            let maps = ["-map", "0:v:0", "-map", "0:a:0?"]
            let vp9 = maps + ["-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-row-mt", "1", "-deadline", "good", "-cpu-used", "4",
                              "-pix_fmt", "yuv420p", "-c:a", "libopus", "-b:a", "128k"] + fill
            if ["vp8", "vp9", "av1"].contains(p.v) && ["", "opus", "vorbis"].contains(p.a) {
                try produce(dir, baseName(file), "webm") { try ffmpeg(file, maps + ["-c", "copy"], out: $0, duration: p.duration, retry: vp9) }
            } else {
                try produce(dir, baseName(file), "webm") { try ffmpeg(file, vp9, out: $0, duration: p.duration) }
            }

        case "gif":
            let filter = "fps=15,scale='min(720,iw)':-1:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=sierra2_4a"
            try produce(dir, baseName(file), "gif") { try ffmpeg(file, ["-vf", filter, "-loop", "0"], out: $0, duration: p.duration) }

        case _ where Kinds.audioTargets.contains(op):
            if p.a.isEmpty { throw Fail(L("Die Datei hat keinen Ton.", "The file has no sound.")) }
            try soundTrack(op, file, p)

        case "compress":
            let outExt = ext == "mov" ? "mov" : "mp4"
            let args = maps + hevc(26, tenBit: tenBit) + ["-c:a", "aac_at", "-b:a", "128k"] + fill + ["-movflags", "+faststart"]
            try produce(dir, baseName(file, L("komprimiert", "compressed")), outExt) { out in
                try ffmpeg(file, args, out: out, duration: p.duration)
                try requireSmaller(out, than: file, alreadySmall(file))
            }

        case "1080", "720", "480":
            let n = op
            let scale = scaleFilter(n)
            let outExt = ext == "mov" ? "mov" : "mp4"
            let args = maps + ["-vf", scale] + (tenBit ? hevc(23, tenBit: true) : h264(21)) + aacArgs + ["-movflags", "+faststart"]
            try produce(dir, baseName(file, "\(n)p"), outExt) { try ffmpeg(file, args, out: $0, duration: p.duration) }

        case "mute":
            // containers ffmpeg knows by extension; anything else (e.g. .divx) goes into MKV, which holds any codec
            let known: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "mpg", "mpeg", "3gp", "flv", "ogv", "wmv", "asf", "mts", "m2ts", "mxf", "vob", "f4v"]
            let muteExt = known.contains(file.pathExtension.lowercased()) ? file.pathExtension.lowercased() : "mkv"
            try produce(dir, baseName(file, L("ohne Ton", "no sound")), muteExt) {
                try ffmpeg(file, ["-map", "0:v", "-c", "copy", "-an", "-map_metadata", "0"], out: $0, duration: p.duration,
                           retry: ["-map", "0:v:0", "-an", "-map_metadata", "0"] + (tenBit ? hevc(22, tenBit: true) : h264(20)))
            }

        default:
            throw Fail(L("Unbekannte Videoaktion \(op)", "Unknown video action \(op)"))
        }
    }

    /// A video file that only holds sound (a song or podcast saved as .mp4): sound formats as usual,
    /// video formats get just the sound, things that need a picture say so
    func soundOnly(_ op: String, _ file: URL, _ p: Probe) throws {
        switch op {
        case _ where Kinds.audioTargets.contains(op):
            try soundTrack(op, file, p)
        case "compress":
            try audio("compress", file)
        case "mp4", "mov", "mkv", "webm":
            let copy = ["-c:a", "copy"]
            let again = op == "webm" ? ["-c:a", "libopus", "-b:a", "128k"] + fill : ["-c:a", "aac_at", "-b:a", "192k"] + fill
            let fits: Set<String> = switch op {
            case "webm": ["opus", "vorbis"]
            case "mkv": [p.a]
            default: ["aac", "alac", "mp3"]
            }
            let codec = fits.contains(p.a) ? copy : again
            let base = ["-map", "0:a:0", "-vn", "-map_metadata", "0"]
            let fast = ["mp4", "mov"].contains(op) ? ["-movflags", "+faststart"] : []
            try produce(file.deletingLastPathComponent(), baseName(file), op) {
                try ffmpeg(file, base + codec + fast, out: $0, duration: p.duration, retry: codec == copy ? base + again + fast : nil)
            }
        default:
            throw Fail(L("Die Datei enthält nur Ton, kein Bild.", "The file only holds sound, no picture."))
        }
    }

    /// The sound of a file in an audio format; copied when the codec already fits, re-encoded if copying fails
    func soundTrack(_ op: String, _ file: URL, _ p: Probe) throws {
        // the cover picture goes along where the format can hold one
        let withCover = p.cover && p.v.isEmpty && ["mp3", "m4a", "alac", "flac"].contains(op)
        let base = withCover ? ["-map", "0:a:0", "-map", "0:v:0", "-c:v", "copy", "-disposition:v:0", "attached_pic", "-map_metadata", "0"]
                             : ["-map", "0:a:0", "-vn", "-map_metadata", "0"]
        let codec = audioCodec(op, p)
        try produce(file.deletingLastPathComponent(), baseName(file), audioExt(op)) {
            // the retry leaves the cover out: an unusual cover format is the likelier trouble
            let plain = ["-map", "0:a:0", "-vn", "-map_metadata", "0"]
            try ffmpeg(file, base + codec, out: $0, duration: p.duration,
                       retry: codec.contains("copy") || withCover ? plain + audioCodec(op, p, copy: false) : nil)
        }
    }

    func scaleFilter(_ n: String) -> String {
        "scale='if(gt(iw,ih),-2,min(\(n),iw))':'if(gt(iw,ih),min(\(n),ih),-2)':flags=lanczos"
    }

    /// Format, size, compression and audio in one pass
    func videoCustom(_ o: [String: String], _ file: URL) throws {
        let ext = Kinds.norm(file)
        let fmt = o["fmt"] ?? "same"
        if Kinds.audioTargets.contains(fmt) || fmt == "gif" { return try video(fmt, file) }
        let container = fmt == "same" ? (["mp4", "mov", "mkv", "webm"].contains(ext) ? ext : "mp4") : fmt
        let size = o["size"] ?? ""
        let small = o["small"] == "1", mute = o["mute"] == "1"
        let changes = container != ext
        switch [changes, !size.isEmpty, small, mute].filter({ $0 }).count {
        case 0: throw Note(L("\(file.lastPathComponent): Es gibt nichts zu ändern.", "\(file.lastPathComponent): nothing to change."))
        case 1 where !(small && container == "webm"):
            if changes { return try video(container, file) }
            if !size.isEmpty { return try video(size, file) }
            return try video(small ? "compress" : "mute", file)
        default: break
        }
        let p = probe(file)
        if p.empty { throw Fail(fm.fileExists(atPath: file.path) ? Self.unreadable : L("Die Datei ist nicht mehr da.", "The file is gone.")) }
        if p.v.isEmpty { return try soundOnly(mute ? "mute" : small ? "compress" : container, file, p) }
        let tenBit = p.pix.contains("10") || p.pix.contains("12")
        var args = ["-map", "0:v:0"] + (mute ? [] : ["-map", "0:a:0?"]) + ["-map_metadata", "0"]
        if !size.isEmpty { args += ["-vf", scaleFilter(size)] }
        if container == "webm" {
            args += ["-c:v", "libvpx-vp9", "-crf", small ? "38" : "32", "-b:v", "0", "-row-mt", "1", "-deadline", "good", "-cpu-used", "4", "-pix_fmt", "yuv420p"]
            args += mute ? ["-an"] : ["-c:a", "libopus", "-b:a", small ? "96k" : "128k"] + fill
        } else {
            if !small && size.isEmpty && ["h264", "hevc"].contains(p.v) && p.playable {
                args += ["-c:v", "copy"] + (p.v == "hevc" ? ["-tag:v", "hvc1"] : [])
            } else {
                args += small ? hevc(26, tenBit: tenBit) : (tenBit ? hevc(23, tenBit: true) : h264(21))
            }
            args += mute ? ["-an"] : ["-c:a", "aac_at", "-b:a", small ? "128k" : "192k"] + fill
            if container != "mkv" { args += ["-movflags", "+faststart"] }
        }
        var labels: [String] = []
        if !size.isEmpty { labels.append("\(size)p") }
        if small && size.isEmpty { labels.append(L("komprimiert", "compressed")) }
        if mute { labels.append(L("ohne Ton", "no sound")) }
        let name = labels.isEmpty ? baseName(file) : baseName(file, labels.joined(separator: ", "))
        try produce(file.deletingLastPathComponent(), name, container) { out in
            try ffmpeg(file, args, out: out, duration: p.duration)
            if small && size.isEmpty { try requireSmaller(out, than: file, alreadySmall(file)) }
        }
    }

    func audioExt(_ target: String) -> String { target == "alac" ? "m4a" : target }

    func audioCodec(_ target: String, _ p: Probe, copy: Bool = true) -> [String] {
        // same codec already: copy without re-encoding (no quality loss, much faster)
        let same: [String: Set<String>] = ["mp3": ["mp3"], "m4a": ["aac"], "flac": ["flac"], "opus": ["opus"], "alac": ["alac"]]
        if copy, same[target]?.contains(p.a) == true { return ["-c:a", "copy"] }
        if target == "m4r" {
            // iPhone ringtone: at most 40 seconds, fades out at the end
            let cut = min(40, p.duration > 0 ? p.duration : 40)
            let fade = min(2, cut / 4)   // short sounds keep most of their volume
            return ["-t", "40", "-af", "aresample=async=1,afade=t=out:st=\(max(0, cut - fade)):d=\(fade)", "-c:a", "aac_at", "-b:a", "256k", "-f", "ipod"]
        }
        let codec = encoder(target, p)
        return codec.isEmpty ? [] : codec + fill
    }

    private func encoder(_ target: String, _ p: Probe) -> [String] {
        let hi = p.bits > 16
        switch target {
        // Apple Lossless keeps the full quality in an .m4a file
        case "alac": return ["-c:a", "alac"]
        case "mp3": return ["-c:a", "libmp3lame", "-q:a", "2"]
        case "m4a": return ["-c:a", "aac_at", "-b:a", "256k"]
        case "wav": return ["-c:a", hi ? "pcm_s24le" : "pcm_s16le"]
        case "aiff": return ["-c:a", hi ? "pcm_s24be" : "pcm_s16be"]
        case "flac": return ["-c:a", "flac", "-compression_level", "8"]
        case "opus": return ["-c:a", "libopus", "-b:a", "160k"]
        default: return []
        }
    }

    func audio(_ op: String, _ file: URL) throws {
        if op.hasPrefix("custom:") {
            let o = options(op)
            let ext = Kinds.norm(file)
            let fmt = o["fmt"].flatMap { $0 == "same" ? nil : $0 } ?? ext
            // lossless targets can't be shrunk; if the format stays, compress as with "Reduce"
            let small = o["small"] == "1" && (fmt == ext || !["wav", "flac", "aiff", "alac", "m4r"].contains(fmt))
            if !small {
                if fmt == ext { throw Note(L("\(file.lastPathComponent): Es gibt nichts zu ändern.", "\(file.lastPathComponent): nothing to change.")) }
                return try audio(fmt, file)
            }
            if fmt == ext { return try audio("compress", file) }
            let p = probe(file)
            if p.empty { throw Fail(fm.fileExists(atPath: file.path) ? Self.unreadable : L("Die Datei ist nicht mehr da.", "The file is gone.")) }
            if p.a.isEmpty { throw Fail(L("Die Datei hat keinen Ton.", "The file has no sound.")) }
            let codec: [String] = switch fmt {
            case "mp3": ["-c:a", "libmp3lame", "-q:a", "5"]
            case "opus": ["-c:a", "libopus", "-b:a", "96k"]
            default: ["-c:a", "aac_at", "-b:a", "128k"]
            }
            try produce(file.deletingLastPathComponent(), baseName(file, L("komprimiert", "compressed")), fmt) {
                try ffmpeg(file, ["-map", "0:a:0", "-vn", "-map_metadata", "0"] + codec + fill, out: $0, duration: p.duration)
            }
            return
        }
        let dir = file.deletingLastPathComponent()
        let p = probe(file)
        if p.empty { throw Fail(fm.fileExists(atPath: file.path) ? Self.unreadable : L("Die Datei ist nicht mehr da.", "The file is gone.")) }
        if p.a.isEmpty { throw Fail(L("Die Datei hat keinen Ton.", "The file has no sound.")) }
        let base = ["-map", "0:a:0", "-vn", "-map_metadata", "0"]
        switch op {
        case _ where Kinds.audioTargets.contains(op):
            try soundTrack(op, file, p)
        case "compress":
            let ext = Kinds.norm(file)
            let (outExt, codec): (String, [String]) = switch ext {
            case "mp3": ("mp3", ["-c:a", "libmp3lame", "-q:a", "5"])
            case "opus", "ogg": ("opus", ["-c:a", "libopus", "-b:a", "96k"])
            case "m4a", "aac", "m4b": ("m4a", ["-c:a", "aac_at", "-b:a", "128k"])
            default: ("m4a", ["-c:a", "aac_at", "-b:a", "160k"])
            }
            try produce(dir, baseName(file, L("komprimiert", "compressed")), outExt) { out in
                try ffmpeg(file, base + codec + fill, out: out, duration: p.duration)
                try requireSmaller(out, than: file, alreadySmall(file))
            }
        default:
            throw Fail(L("Unbekannte Audioaktion \(op)", "Unknown audio action \(op)"))
        }
    }

    // MARK: Archives (with the archive tools built into macOS)

    static let tar = "/usr/bin/tar"
    static let ditto = "/usr/bin/ditto"

    /// Packs files and folders: one item keeps its name, several go into "Archive"
    func pack(_ items: [URL], _ fmt: String) throws {
        guard let first = items.first else { return }
        let parent = first.deletingLastPathComponent()
        // the archive keeps the names relative to one folder; Finder selections always share one
        if items.contains(where: { $0.deletingLastPathComponent().standardizedFileURL != parent.standardizedFileURL }) {
            throw Fail(L("Nur Dateien aus demselben Ordner lassen sich zusammen packen.", "Only files from the same folder can be packed together."))
        }
        let name = items.count == 1 ? (Kinds.isFolder(first) ? first.lastPathComponent : Kinds.stem(first)) : L("Archiv", "Archive")
        try produce(parent, name, archiveExt(fmt)) { out in
            try writeArchive(items.map(\.lastPathComponent), from: parent, fmt: fmt, to: out)
        }
    }

    func archiveExt(_ fmt: String) -> String { ["tgz": "tar.gz", "txz": "tar.xz", "tbz2": "tar.bz2"][fmt] ?? fmt }

    /// Names are relative to `base`
    func writeArchive(_ names: [String], from base: URL, fmt: String, to out: URL) throws {
        progress(nil)
        if fmt == "zip", names.count == 1 {
            // like Finder's "Compress": readable everywhere, keeps Mac file details separately
            try run(Self.ditto, ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", "--keepParent", base.appendingPathComponent(names[0]).path, out.path])
            return
        }
        var args = ["-c", "--no-mac-metadata", "--exclude", ".DS_Store", "-f", out.path]
        switch fmt {
        case "zip": args += ["--format", "zip"]
        case "7z": args += ["--format", "7zip", "--options", "7zip:compression=lzma2"]
        case "tar": args += ["--format", "pax"]
        case "txz": args += ["--format", "pax", "-J"]
        case "tbz2": args += ["--format", "pax", "-j"]
        default: args += ["--format", "pax", "-z"]   // tgz
        }
        // names come from a list file: thousands of them don't fit on a command line
        let list = fm.temporaryDirectory.appendingPathComponent("Isomer-\(UUID().uuidString).list")
        try Data(names.map { $0 + "\0" }.joined().utf8).write(to: list)
        defer { try? fm.removeItem(at: list) }
        try run(Self.tar, args + ["-C", base.path, "--null", "-T", list.path])
    }

    /// Unpacks into an empty folder
    func unpack(_ file: URL, into dir: URL) throws {
        do {
            if Kinds.norm(file) == "zip" {
                try run(Self.ditto, ["-x", "-k", file.path, dir.path])
            } else {
                try run(Self.tar, ["-x", "--no-same-owner", "-f", file.path, "-C", dir.path])
            }
        } catch {
            if cancelled { throw error }
            throw Fail(L("Das Archiv ließ sich nicht entpacken. Vielleicht ist es beschädigt oder mit einem Passwort geschützt.", "The archive couldn’t be unpacked. It may be damaged or protected with a password."))
        }
        // Mac details from zips made elsewhere, not real files
        try? fm.removeItem(at: dir.appendingPathComponent("__MACOSX"))
        try? fm.removeItem(at: dir.appendingPathComponent(".DS_Store"))
    }

    func archive(_ op: String, _ file: URL) throws {
        let dir = outputDir ?? file.deletingLastPathComponent()
        let work = dir.appendingPathComponent(".umwandeln-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        lock.lock(); workFolders.insert(work); lock.unlock()
        defer {
            try? fm.removeItem(at: work)
            lock.lock(); workFolders.remove(work); lock.unlock()
        }
        try unpack(file, into: work)
        let top = ((try? fm.contentsOfDirectory(atPath: work.path)) ?? []).sorted()
        if top.isEmpty { throw Note(L("\(file.lastPathComponent) ist leer.", "\(file.lastPathComponent) is empty.")) }

        if op == "unpack" {
            // like Archive Utility: a single folder inside comes out as it is, otherwise a folder named like the archive
            if top.count == 1, Kinds.isFolder(work.appendingPathComponent(top[0])) {
                var target = dir.appendingPathComponent(top[0], isDirectory: true)
                var n = 1
                while fm.fileExists(atPath: target.path) { n += 1; target = dir.appendingPathComponent("\(top[0]) \(n)", isDirectory: true) }
                try fm.moveItem(at: work.appendingPathComponent(top[0]), to: target)
                outputs.append(target)
            } else {
                var target = dir.appendingPathComponent(Kinds.stem(file), isDirectory: true)
                var n = 1
                while fm.fileExists(atPath: target.path) { n += 1; target = dir.appendingPathComponent("\(Kinds.stem(file)) \(n)", isDirectory: true) }
                try fm.moveItem(at: work, to: target)
                outputs.append(target)
            }
            return
        }
        if Kinds.norm(file) == op { throw Note(L("\(file.lastPathComponent) ist schon in diesem Format.", "\(file.lastPathComponent) is already in this format.")) }
        try produce(dir, Kinds.stem(file), archiveExt(op)) { try writeArchive(top, from: work, fmt: op, to: $0) }
    }

    // MARK: Pages, Numbers and Keynote (and Office files through them)

    enum IWork: String {
        case pages, numbers, keynote
        var ids: [String] {
            switch self {
            case .pages: ["com.apple.iWork.Pages", "com.apple.Pages"]
            case .numbers: ["com.apple.iWork.Numbers", "com.apple.Numbers"]
            case .keynote: ["com.apple.iWork.Keynote", "com.apple.Keynote"]
            }
        }
        var name: String { rawValue.capitalized }
        /// bundle ID of the installed app, nil if it isn't installed
        var installed: String? { ids.first { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil } }

        static func handling(_ url: URL) -> IWork? {
            let e = Kinds.norm(url)
            if e == "pages" { return .pages }
            if Kinds.sheet.contains(e) { return .numbers }
            if Kinds.slides.contains(e) { return .keynote }
            return nil
        }
    }

    /// Spreadsheets and presentations
    func office(_ op: String, _ file: URL) throws {
        guard let app = IWork.handling(file) else { throw Fail(Self.cantConvert) }
        if Kinds.norm(file) == op { throw Note(L("\(file.lastPathComponent) ist schon in diesem Format.", "\(file.lastPathComponent) is already in this format.")) }
        let dir = file.deletingLastPathComponent()
        if op == "jpg" || op == "png" {
            // one image per slide, in a folder
            let target = try folder(file, L("Folien", "Slides"))
            let work = target.appendingPathComponent(".umwandeln-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: work, withIntermediateDirectories: false)
            lock.lock(); workFolders.insert(work); lock.unlock()
            defer {
                try? fm.removeItem(at: work)
                lock.lock(); workFolders.remove(work); lock.unlock()
            }
            do {
                let out = work.appendingPathComponent("folien", isDirectory: true)
                try iwork(app, file, op, to: out)
                let made = ((try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
                guard !made.isEmpty else { throw Fail(Self.cantConvert) }
                for f in made { try fm.moveItem(at: f, to: target.appendingPathComponent(f.lastPathComponent)) }
                outputs.append(target)
            } catch {
                try? fm.removeItem(at: work)
                dropIfEmpty(target)
                throw error
            }
            return
        }
        try produce(dir, baseName(file), op) { out in try iwork(app, file, op, to: out) }
    }

    /// Opens the file in Pages, Numbers or Keynote, exports it and closes it again
    func iwork(_ app: IWork, _ file: URL, _ target: String, to out: URL) throws {
        guard let id = app.installed else {
            throw Fail(L("Dafür muss \(app.name) installiert sein (kostenlos im App Store).", "This needs \(app.name), free on the App Store."))
        }
        let how: String = switch (app, target) {
        case (_, "pdf"): "export d to POSIX file dst as PDF"
        case (.pages, "docx"): "export d to POSIX file dst as Microsoft Word"
        case (.pages, "epub"): "export d to POSIX file dst as EPUB"
        case (.pages, "rtf"): "export d to POSIX file dst as formatted text"
        case (.pages, "txt"): "export d to POSIX file dst as unformatted text"
        case (.numbers, "xlsx"): "export d to POSIX file dst as Microsoft Excel"
        case (.numbers, "csv"): "export d to POSIX file dst as CSV"
        case (.keynote, "pptx"): "export d to POSIX file dst as Microsoft PowerPoint"
        case (.keynote, "jpg"): "export d to POSIX file dst as slide images with properties {image format:JPEG}"
        case (.keynote, "png"): "export d to POSIX file dst as slide images with properties {image format:PNG}"
        case (_, "pages"), (_, "numbers"), (_, "key"): "save d in POSIX file dst"
        default: ""
        }
        guard !how.isEmpty else { throw Fail(Self.cantConvert) }
        let script = """
        on run argv
            set src to item 1 of argv
            set dst to item 2 of argv
            set wasRunning to application id "\(id)" is running
            set d to missing value
            set f to (POSIX file src) as alias
            tell application id "\(id)"
                try
                    with timeout of 900 seconds
                        set d to open f
                        if d is missing value then error "not opened" number -43
                        \(how)
                    end timeout
                    close d saving no
                on error e number n
                    if d is not missing value then close d saving no
                    if not wasRunning then quit saving no
                    error e number n
                end try
                if not wasRunning then quit saving no
            end tell
        end run
        """
        progress(nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, file.path, out.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        lock.lock(); process = p; let stop = cancelled; lock.unlock()
        if stop { p.terminate() }
        let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        lock.lock(); process = nil; lock.unlock()
        if cancelled { throw Fail(L("Abgebrochen", "Cancelled")) }
        guard p.terminationStatus == 0 else {
            FileHandle.standardError.write(Data("osascript: \(msg)\n".utf8))
            if msg.contains("-1743") || msg.contains("-10004") {
                throw Fail(L("Isomer darf \(app.name) nicht steuern. Erlauben unter Systemeinstellungen → Datenschutz & Sicherheit → Automation.", "Isomer isn’t allowed to control \(app.name). Allow it in System Settings → Privacy & Security → Automation."))
            }
            if msg.contains("(-43)") {
                throw Fail(L("\(app.name) konnte die Datei nicht öffnen.", "\(app.name) couldn’t open the file."))
            }
            throw Fail(L("\(app.name) konnte die Datei nicht umwandeln.", "\(app.name) couldn’t convert the file."))
        }
    }

    // MARK: Documents (Word, RTF, ODT, HTML, text)

    func readDocument(_ file: URL) throws -> NSAttributedString {
        let types: [String: NSAttributedString.DocumentType] = [
            "docx": .officeOpenXML, "doc": .docFormat, "rtf": .rtf, "rtfd": .rtfd, "odt": .openDocument,
            "html": .html, "webarchive": .webArchive,
        ]
        let ext = Kinds.norm(file)
        if Kinds.book.contains(ext) { return try readBook(file).chapters.reduce(into: NSMutableAttributedString()) { all, chapter in
            if all.length > 0 { all.append(NSAttributedString(string: "\n")) }
            all.append(chapter)
        } }
        if ext == "md" || ext == "markdown" {
            let data = try Data(contentsOf: file)
            return markdown(String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
        }
        if let t = types[ext] {
            var opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: t]
            if t == .html { opts[.characterEncoding] = String.Encoding.utf8.rawValue }
            return try onMain { try NSAttributedString(url: file, options: opts, documentAttributes: nil) }
        }
        // Text and Markdown: as flowing text in a readable font
        let data = try Data(contentsOf: file)
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        return NSAttributedString(string: text, attributes: [
            .font: NSFont(name: "Helvetica Neue", size: 11) ?? NSFont.systemFont(ofSize: 11),
            .paragraphStyle: style,
        ])
    }

    func document(_ op: String, _ input: URL) throws {
        if Kinds.norm(input) == op { throw Note(L("\(input.lastPathComponent) ist schon in diesem Format.", "\(input.lastPathComponent) is already in this format.")) }
        let dir = input.deletingLastPathComponent()
        defer { cleanUpBooks() }
        // Pages: exported by Pages itself; for the other formats it goes through Word first
        if op == "pages" || (Kinds.norm(input) == "pages" && ["pdf", "docx", "epub", "rtf", "txt"].contains(op)) {
            try produce(dir, baseName(input), op) { try iwork(.pages, input, op, to: $0) }
            return
        }
        var file = input
        if Kinds.norm(input) == "pages" {
            let tmp = fm.temporaryDirectory.appendingPathComponent("Isomer-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmp) }
            file = tmp.appendingPathComponent(baseName(input)).appendingPathExtension("docx")
            try iwork(.pages, input, "docx", to: file)
            return try documentFrom(file, op, named: baseName(input), in: dir)
        }
        try documentFrom(file, op, named: baseName(input), in: dir)
    }

    private func documentFrom(_ file: URL, _ op: String, named name: String, in dir: URL) throws {
        // E-book to PDF: each chapter starts on a new page
        if op == "pdf", Kinds.book.contains(Kinds.norm(file)) {
            let (chapters, cover) = try readBook(file)
            try produce(dir, name, op) { out in
                var pages: [PDFPage] = []
                var sources: [PDFDocument] = []   // pages need their document alive, or they come out blank
                if let cover, let page = try? pdfPage(cover) { pages.append(page) }
                for (i, chapter) in chapters.enumerated() {
                    if cancelled { return }
                    progress(Double(i) / Double(chapters.count))
                    let part = out.deletingLastPathComponent().appendingPathComponent("kapitel-\(i).pdf")
                    try onMain { try printPDF(chapter, to: part) }
                    guard let d = PDFDocument(url: part) else { continue }
                    sources.append(d)
                    // without the empty page that trailing line breaks can leave at the end of a chapter
                    var count = d.pageCount
                    if count > 1, let last = d.page(at: count - 1), (last.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !chapter.containsAttachments(in: NSRange(location: 0, length: chapter.length)) { count -= 1 }
                    for n in 0..<count { if let p = d.page(at: n) { pages.append(p) } }
                }
                try save(pages, to: out)
            }
            return
        }
        let doc = try readDocument(file)
        let range = NSRange(location: 0, length: doc.length)
        try produce(dir, name, op) { out in
            switch op {
            case "pdf": try onMain { try printPDF(doc, to: out) }
            case "epub": try writeEPUB(doc, title: name, to: out)
            case "mobi": try writeMOBI(try chapters(file, doc), title: name, to: out)
            case "fb2": try writeFB2(try chapters(file, doc), title: name, to: out)
            case "txt": try doc.string.replacingOccurrences(of: "\u{FFFC}", with: "").write(to: out, atomically: false, encoding: .utf8)
            case "docx", "odt", "rtf", "html":
                let t: NSAttributedString.DocumentType = ["docx": .officeOpenXML, "odt": .openDocument, "rtf": .rtf, "html": .html][op]!
                let data = try onMain { try doc.data(from: range, documentAttributes: [.documentType: t]) }
                try data.write(to: out)
            default: throw Fail(L("Unbekannte Dokumentaktion \(op)", "Unknown document action \(op)"))
            }
        }
    }

    /// Page-by-page A4 PDF via the print system (no print dialog)
    func printPDF(_ text: NSAttributedString, to url: URL) throws {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        let m: CGFloat = 62
        info.topMargin = m; info.bottomMargin = m; info.leftMargin = m; info.rightMargin = m
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url

        let width = info.paperSize.width - 2 * m
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        tv.appearance = NSAppearance(named: .aqua)
        tv.backgroundColor = .white
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.textContainer?.widthTracksTextView = true
        // Set text without its own color to black (otherwise white in dark mode)
        let s = NSMutableAttributedString(attributedString: text)
        fitImages(s, width: width)
        s.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: s.length)) { v, r, _ in
            if v == nil { s.addAttribute(.foregroundColor, value: NSColor.black, range: r) }
        }
        tv.textStorage?.setAttributedString(s)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        tv.sizeToFit()

        let op = NSPrintOperation(view: tv, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        guard op.run() else { throw Fail(Self.cantConvert) }
    }

    /// Images wider than the page are scaled down to the page width
    func fitImages(_ s: NSMutableAttributedString, width: CGFloat) {
        s.enumerateAttribute(.attachment, in: NSRange(location: 0, length: s.length)) { v, _, _ in
            guard let a = v as? NSTextAttachment else { return }
            let img = a.image ?? a.fileWrapper?.regularFileContents.flatMap(NSImage.init(data:))
            guard let size = img?.size, size.width > width, size.width > 0 else { return }
            a.bounds = CGRect(x: 0, y: 0, width: width, height: size.height * width / size.width)
        }
    }

    // MARK: E-books (EPUB)

    /// Unpacked e-books, removed once the conversion is done
    var bookFolders: [URL] = []

    func cleanUpBooks() {
        for f in bookFolders { try? fm.removeItem(at: f) }
        bookFolders = []
    }

    /// Chapters of an EPUB in reading order and its cover image (DRM-free books only)
    func readEPUB(_ file: URL) throws -> (chapters: [NSAttributedString], cover: URL?) {
        let fail = Fail(Self.cantRead)
        let tmp = fm.temporaryDirectory.appendingPathComponent("isomer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        bookFolders.append(tmp)
        try run("ditto", ["-x", "-k", file.path, tmp.path])
        // encryption.xml with anything other than font obfuscation means DRM
        let fontOnly: Set<String> = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]
        if let enc = try? XMLDocument(contentsOf: tmp.appendingPathComponent("META-INF/encryption.xml"), options: []),
           let algs = try? enc.nodes(forXPath: "//*[local-name()='EncryptionMethod']/@Algorithm"),
           algs.contains(where: { !fontOnly.contains($0.stringValue ?? "") }) {
            throw Fail(L("Das E-Book ist kopiergeschützt (DRM) und lässt sich nicht umwandeln.", "The e-book is copy protected (DRM) and can’t be converted."))
        }
        func values(_ doc: XMLDocument, _ path: String) -> [String] {
            ((try? doc.nodes(forXPath: path)) ?? []).compactMap { $0.stringValue }
        }
        guard let container = try? XMLDocument(contentsOf: tmp.appendingPathComponent("META-INF/container.xml"), options: []),
              let opfPath = values(container, "//*[local-name()='rootfile']/@full-path").first,
              let opf = try? XMLDocument(contentsOf: tmp.appendingPathComponent(opfPath), options: []) else { throw fail }
        let base = tmp.appendingPathComponent(opfPath).deletingLastPathComponent()
        var hrefs: [String: String] = [:]
        var cover: URL?
        // EPUB 2 names the cover in <meta name="cover" content="id">
        let coverID = values(opf, "//*[local-name()='meta'][@name='cover']/@content").first
        for item in (try? opf.nodes(forXPath: "//*[local-name()='manifest']/*[local-name()='item']")) ?? [] {
            guard let e = item as? XMLElement, let id = e.attribute(forName: "id")?.stringValue,
                  let href = e.attribute(forName: "href")?.stringValue else { continue }
            let type = e.attribute(forName: "media-type")?.stringValue ?? ""
            if type.hasPrefix("image/"), id == coverID || (e.attribute(forName: "properties")?.stringValue ?? "").contains("cover-image"),
               let path = href.removingPercentEncoding {
                cover = base.appendingPathComponent(path)
            }
            if type.contains("html") { hrefs[id] = href }
        }
        let order = values(opf, "//*[local-name()='spine']/*[local-name()='itemref']/@idref")
        var chapters: [NSAttributedString] = []
        for id in order {
            guard let href = hrefs[id], let path = href.components(separatedBy: "#").first?.removingPercentEncoding else { continue }
            let url = base.appendingPathComponent(path)
            guard fm.fileExists(atPath: url.path) else { continue }
            let read = try onMain {
                try NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.html,
                                                           .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil)
            }
            // without line breaks at the end, which would otherwise start an empty page
            let text = NSMutableAttributedString(attributedString: read)
            while let last = text.string.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
                text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
            }
            if !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.containsAttachments(in: NSRange(location: 0, length: text.length)) {
                chapters.append(text)
            }
        }
        if chapters.isEmpty { throw fail }
        if let c = cover, !fm.fileExists(atPath: c.path) { cover = nil }
        return (chapters, cover)
    }

    /// Simple EPUB 3 with the whole text as one chapter (images are not carried over)
    func writeEPUB(_ doc: NSAttributedString, title: String, to out: URL) throws {
        let fail = Fail(Self.cantConvert)
        let html = try onMain {
            try doc.data(from: NSRange(location: 0, length: doc.length),
                         documentAttributes: [.documentType: NSAttributedString.DocumentType.html, .title: title])
        }
        // Tidy HTML into XHTML, which EPUB requires
        guard let x = try? XMLDocument(data: html, options: [.documentTidyHTML]), let root = x.rootElement() else { throw fail }
        root.namespaces = [XMLNode.namespace(withName: "", stringValue: "http://www.w3.org/1999/xhtml") as! XMLNode]
        x.documentContentKind = .xhtml
        x.characterEncoding = "UTF-8"
        var body = x.xmlString(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
            .replacingOccurrences(of: #"<!DOCTYPE[^>]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<meta name="(Generator|CocoaVersion)"[^>]*>"#, with: "", options: .regularExpression)
        // fixed fonts and pixel sizes would override the reader's font and text size settings
        let sizes = try NSRegularExpression(pattern: #"font: (?:bold |italic )*([\d.]+)px (?:'[^']*'|[^;}]+)"#)
        for m in sizes.matches(in: body, range: NSRange(body.startIndex..., in: body)).reversed() {
            guard let r = Range(m.range, in: body), let v = Range(m.range(at: 1), in: body), let px = Double(body[v]) else { continue }
            body.replaceSubrange(r, with: String(format: "font-size: %.2fem", px / 11))
        }
        let esc = title.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        let modified = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)

        let work = out.deletingLastPathComponent().appendingPathComponent("epub", isDirectory: true)
        try fm.createDirectory(at: work.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try fm.createDirectory(at: work.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        func write(_ path: String, _ text: String) throws {
            try text.write(to: work.appendingPathComponent(path), atomically: false, encoding: .utf8)
        }
        try write("mimetype", "application/epub+zip")
        try write("META-INF/container.xml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """)
        try write("OEBPS/content.opf", """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="id">urn:uuid:\(UUID().uuidString)</dc:identifier>
                <dc:title>\(esc)</dc:title>
                <dc:language>\(lang)</dc:language>
                <meta property="dcterms:modified">\(modified)</meta>
              </metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="text" href="text.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="text"/></spine>
            </package>
            """)
        try write("OEBPS/nav.xhtml", """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <head><title>\(esc)</title></head>
            <body><nav epub:type="toc"><ol><li><a href="text.xhtml">\(esc)</a></li></ol></nav></body>
            </html>
            """)
        try write("OEBPS/text.xhtml", body.hasPrefix("<?xml") ? body : "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" + body)
        // mimetype first and uncompressed, as the format requires
        try run("zip", ["-X0q", out.path, "mimetype"], in: work)
        try run("zip", ["-Xr9Dq", out.path, "META-INF", "OEBPS"], in: work)
    }

    // MARK: Markdown

    /// Markdown with headings, lists, emphasis, code and quotes, laid out like a document
    func markdown(_ text: String) -> NSAttributedString {
        let size: CGFloat = 11
        let regular = NSFont(name: "Helvetica Neue", size: size) ?? .systemFont(ofSize: size)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let md = try? AttributedString(markdown: text, options: options) else {
            return NSAttributedString(string: text, attributes: [.font: regular])
        }
        let fm = NSFontManager.shared
        let out = NSMutableAttributedString()
        var lastBlock: Int?
        var lastItem: Int?
        for run in md.runs {
            let comps = run.presentationIntent?.components ?? []
            var piece = String(md[run.range].characters)
            if let block = comps.first?.identity, block != lastBlock {
                if lastBlock != nil {
                    let cell = comps.contains { if case .tableCell(let c) = $0.kind { return c > 0 }; return false }
                    out.append(NSAttributedString(string: cell ? "\t" : "\n"))
                }
                lastBlock = block
                // list marker once per item: "•" or "1."
                if let i = comps.firstIndex(where: { if case .listItem = $0.kind { return true }; return false }), comps[i].identity != lastItem {
                    lastItem = comps[i].identity
                    let depth = comps.filter { if case .listItem = $0.kind { return true }; return false }.count
                    let ordered = comps.dropFirst(i + 1).first.map { if case .orderedList = $0.kind { return true }; return false } ?? false
                    var number = 1
                    if case .listItem(let o) = comps[i].kind { number = o }
                    piece = String(repeating: "\t", count: depth - 1) + (ordered ? "\(number).\t" : "•\t") + piece
                }
            }
            var font = regular
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2
            style.paragraphSpacing = 6
            var color: NSColor?
            for c in comps {
                switch c.kind {
                case .header(let level):
                    font = fm.convert(regular, toSize: [22, 17, 14, 12, 11, 11][min(max(level, 1), 6) - 1])
                    font = fm.convert(font, toHaveTrait: .boldFontMask)
                    style.paragraphSpacingBefore = level <= 2 ? 10 : 6
                case .codeBlock:
                    font = .monospacedSystemFont(ofSize: size - 1, weight: .regular)
                case .blockQuote:
                    style.firstLineHeadIndent = 16; style.headIndent = 16
                    color = .darkGray
                case .listItem:
                    let depth = CGFloat(comps.filter { if case .listItem = $0.kind { return true }; return false }.count)
                    style.headIndent = 18 * depth
                    style.tabStops = (1...6).map { NSTextTab(textAlignment: .left, location: 18 * CGFloat($0)) }
                    style.paragraphSpacing = 2
                case .tableHeaderRow:
                    font = fm.convert(font, toHaveTrait: .boldFontMask)
                case .table(let columns):
                    style.tabStops = (1..<max(columns.count, 2)).map { NSTextTab(textAlignment: .left, location: 120 * CGFloat($0)) }
                default: break
                }
            }
            if let inline = run.inlinePresentationIntent {
                if inline.contains(.stronglyEmphasized) { font = fm.convert(font, toHaveTrait: .boldFontMask) }
                if inline.contains(.emphasized) { font = fm.convert(font, toHaveTrait: .italicFontMask) }
                if inline.contains(.code) { font = .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular) }
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
            if let color { attrs[.foregroundColor] = color }
            if let link = run.link { attrs[.link] = link }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if comps.contains(where: { if case .thematicBreak = $0.kind { return true }; return false }) { piece = "⸻" }
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }
        return out
    }

    func onMain<T>(_ work: () throws -> T) throws -> T {
        if Thread.isMainThread { return try work() }
        var result: Result<T, Error>!
        DispatchQueue.main.sync { result = Result { try work() } }
        return try result.get()
    }
}
