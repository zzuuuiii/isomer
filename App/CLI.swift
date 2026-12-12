import Cocoa

// Command line for scripts and AI agents: the same converter as the window, without any window.
// Started through the `isomer` script in the app (Contents/Resources/isomer), which passes --cli first.

enum CLI {
    static let usage = """
    Isomer: convert files on the command line. New files are saved next to the originals.

      isomer formats <files>             what each file can become
      isomer convert <format> <files>    e.g. isomer convert mp4 clip.mov
      isomer smaller <files>             make images, videos, audio and PDFs smaller
      isomer merge <files>               images, PDFs and documents into one PDF
      isomer pack <zip|7z|tgz> <files>   into one archive
      isomer unpack <archives>
      isomer pdf <split|rotate-right|rotate-left|text|lock|unlock|pages> <PDFs>
      isomer video <1080|720|480|mute> <videos>
      isomer image <pixels|strip> <images>  longest side at most that many pixels, or without location and camera data

    Options:
      --out <folder>     save the results there instead
      --pages <list>     for "pdf pages", e.g. 1-3,5,8-
      --json             one JSON object: {"outputs": [...], "notes": [...], "error": ...}
                         (for "formats": a list with one entry per file; on wrong use always the object)
      --version          the Isomer version
    Formats are written like file extensions (jpg, jpeg and .JPG are the same).
    Folders work too: their files of the matching kind are converted into a new folder next to them.
    Messages and new file names follow the system language.
      ISOMER_PASSWORD    environment variable with the password for "pdf lock" and "pdf unlock"

    Exit codes: 0 done, 1 failed, 2 wrong use, 3 done with notes (files skipped or only partly saved).
    """

    /// What each kind of file can become with "convert", and the converter action for it
    static func targets(_ kind: FileKind, _ ext: String) -> [String] {
        switch kind {
        case .image: ["jpg", "png", "heic", "webp", "pdf", "avif", "tiff", "gif", "ico"] + (ext == "gif" ? ["mp4"] : [])
        case .video: ["mp4", "mov", "gif", "mkv", "webm"] + Kinds.audioTargets
        case .audio: Kinds.audioTargets
        case .pdf: ["jpg", "png", "docx", "txt", "epub"]
        // Pages only when installed, and only for what Pages opens (as in the window)
        case .document: ["pdf", "docx", "txt", "odt", "rtf", "html", "epub", "mobi", "fb2"]
            + (Converter.IWork.pages.installed != nil && ["docx", "doc", "rtf", "txt", "text"].contains(ext) ? ["pages"] : [])
        case .sheet: ["pdf", "xlsx", "csv", "numbers"]
        case .slides: ["pdf", "pptx", "key", "jpg", "png"]
        case .archive: ["zip", "7z", "tgz", "tar", "txz", "tbz2"]
        default: []
        }
    }

    static func convertAction(_ kind: FileKind, _ ext: String, _ t: String) -> String? {
        guard targets(kind, ext).contains(t), t != ext else { return nil }
        switch kind {
        case .image: return t == "pdf" || t == "mp4" ? "img.\(t)" : "img.custom:fmt=\(t);size="
        case .video: return "vid.\(t)"
        case .audio: return "aud.\(t)"
        case .pdf: return "pdf.\(t)"
        case .document: return "doc.\(t)"
        case .sheet, .slides: return "app.\(t)"
        case .archive: return "arc.\(t)"
        default: return nil
        }
    }

    static func kindName(_ k: FileKind) -> String {
        switch k {
        case .image: "image"; case .video: "video"; case .audio: "audio"; case .pdf: "pdf"; case .document: "document"
        case .sheet: "spreadsheet"; case .slides: "presentation"; case .archive: "archive"; case .folder: "folder"; case .other: "other"
        }
    }

    struct Usage: Error { let text: String }

    /// Set when Ctrl-C or a timeout stopped the run: then no result is reported
    nonisolated(unsafe) static var signalled: Int32?

    static func main(_ raw: [String]) -> Int32 {
        var args = raw
        var json = false, out: URL?, pages: String?
        func take(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag) else { return nil }
            guard i + 1 < args.count else { args.remove(at: i); return "" }
            let v = args[i + 1]
            args.removeSubrange(i...(i + 1))
            return v
        }
        if let i = args.firstIndex(of: "--json") { json = true; args.remove(at: i) }
        if args.contains("--version") {
            print("Isomer \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
            return 0
        }
        if let o = take("--out") {
            guard !o.isEmpty else { report(json: json, error: "--out needs a folder"); return 2 }
            out = URL(fileURLWithPath: (o as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        pages = take("--pages")
        // "--" ends the options: everything after it is a file, even if it starts with "-"
        var rest: [String] = []
        if let i = args.firstIndex(of: "--") { rest = Array(args[(i + 1)...]); args.removeSubrange(i...) }
        if let bad = args.dropFirst().first(where: { $0.hasPrefix("-") && $0.count > 1 }) {
            report(json: json, error: "Unknown option \(bad). See: isomer --help"); return 2
        }
        args += rest
        guard let verb = args.first, !["-h", "--help", "help"].contains(verb) else { print(usage); return args.isEmpty ? 2 : 0 }
        args.removeFirst()

        do {
            if verb == "formats" { return try formats(files(args), json: json) }
            let (jobs, skipped) = try plan(verb, &args, pages: pages)
            if let out {
                var dir: ObjCBool = false
                if FileManager.default.fileExists(atPath: out.path, isDirectory: &dir), !dir.boolValue { throw Usage(text: "--out must be a folder") }
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
            return run(jobs, out: out, json: json, skipped: skipped)
        } catch let u as Usage {
            report(json: json, error: u.text)
            return 2
        } catch {
            report(json: json, error: error.localizedDescription)
            return 1
        }
    }

    static func files(_ paths: [String]) throws -> [URL] {
        if paths.isEmpty { throw Usage(text: "No files given. See: isomer --help") }
        return try paths.map {
            // an empty argument (e.g. an unset variable) would otherwise mean the current folder
            guard !$0.trimmingCharacters(in: .whitespaces).isEmpty else { throw Usage(text: "Empty file name given.") }
            let u = URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL
            guard FileManager.default.fileExists(atPath: u.path) else { throw Usage(text: "Not found: \($0)") }
            return u
        }
    }

    /// (action, files) pairs for the converter, and notes on files left out
    static func plan(_ verb: String, _ args: inout [String], pages: String?) throws -> ([(String, [URL])], [String]) {
        func word(_ allowed: [String]) throws -> String {
            guard let w = args.first?.lowercased(), allowed.contains(w) else {
                throw Usage(text: "\(verb): expected one of \(allowed.joined(separator: ", ")). See: isomer --help")
            }
            args.removeFirst()
            return w
        }
        func grouped(_ urls: [URL], _ action: (FileKind, String) -> String?, format: String? = nil) throws -> [(String, [URL])] {
            var groups: [(String, [URL])] = []
            for u in urls {
                // a folder: the converter takes the files inside that fit; here the kind most of them have decides
                let kind = Kinds.kind(u) == .folder ? folderKind(u) { action($0, "") != nil } : Kinds.kind(u)
                guard let a = action(kind, Kinds.norm(u)) else {
                    let possible = targets(kind, Kinds.norm(u)).filter { $0 != Kinds.norm(u) }
                    if let format, !possible.isEmpty {
                        throw Usage(text: "\(u.lastPathComponent) (\(kindName(kind))) can’t become \(format). Possible: \(possible.joined(separator: ", "))")
                    }
                    throw Usage(text: "\(u.lastPathComponent) (\(kindName(kind))) can’t do that. See what it can: isomer formats \"\(u.lastPathComponent)\"")
                }
                if let i = groups.firstIndex(where: { $0.0 == a }) { groups[i].1.append(u) } else { groups.append((a, [u])) }
            }
            return groups
        }
        switch verb {
        case "convert":
            guard let given = args.first?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { throw Usage(text: "convert: format missing, e.g. isomer convert mp4 clip.mov") }
            // jpeg, tif, heif, htm, aif: the same names as for the files
            let t = Kinds.norm(URL(fileURLWithPath: "x.\(given)"))
            args.removeFirst()
            let urls = try files(args)
            // already in the format: left out, as in Shortcuts
            let todo = urls.filter { Kinds.norm($0) != t }
            let skipped = urls.filter { Kinds.norm($0) == t }.map { "\($0.lastPathComponent) is already \(t.uppercased())." }
            return (try grouped(todo, { k, e in convertAction(k, e, t) }, format: given), skipped)
        case "smaller":
            let urls = try files(args)
            // folders: photos, videos, songs and PDFs inside, each made smaller its own way
            let folders = urls.filter(Kinds.isFolder)
            var jobs = try grouped(urls.filter { !Kinds.isFolder($0) }) { k, _ in
                switch k { case .image: "img.compress"; case .video: "vid.compress"; case .audio: "aud.compress"; case .pdf: "pdf.compress"; default: nil }
            }
            if !folders.isEmpty { jobs.append(("mix.compress", folders)) }
            return (jobs, [])
        case "merge":
            let urls = try files(args)
            let kinds = Set(urls.map { Kinds.kind($0) })
            // a folder: everything in it that can become PDF pages
            if kinds.contains(.folder) { return ([("mix.mergepdf", urls)], []) }
            guard kinds.isSubset(of: [.image, .pdf, .document, .sheet, .slides]) else { throw Usage(text: "merge: only images, PDFs and documents") }
            return ([(kinds.isDisjoint(with: [.document, .sheet, .slides]) ? "any.merge" : "mix.mergepdf", urls)], [])
        case "pack":
            let fmt = try word(["zip", "7z", "tgz"])
            let urls = try files(args)
            return ([("arc.pack:\(fmt)", urls)], [])
        case "unpack":
            let urls = try files(args)
            return (try grouped(urls) { k, _ in k == .archive ? "arc.unpack" : nil }, [])
        case "pdf":
            let op = try word(["split", "rotate-right", "rotate-left", "text", "lock", "unlock", "pages"])
            let urls = try files(args)
            let action: String
            switch op {
            case "rotate-right": action = "pdf.rotateR"
            case "rotate-left": action = "pdf.rotateL"
            case "text": action = "pdf.txt"
            case "pages":
                guard let pages, !pages.isEmpty else { throw Usage(text: "pdf pages: add --pages, e.g. --pages 1-3,5") }
                action = "pdf.pick:\(pages)"
            default: action = "pdf.\(op)"
            }
            if ["lock", "unlock"].contains(op), ProcessInfo.processInfo.environment["ISOMER_PASSWORD", default: ""].isEmpty {
                throw Usage(text: "pdf \(op): set the password in ISOMER_PASSWORD")
            }
            return (try grouped(urls) { k, _ in k == .pdf ? action : nil }, [])
        case "video":
            let op = try word(["1080", "720", "480", "mute"])
            let urls = try files(args)
            return (try grouped(urls) { k, _ in k == .video ? "vid.\(op)" : nil }, [])
        case "image":
            guard let w = args.first?.lowercased(), w == "strip" || (Int(w) ?? 0) > 0 else {
                throw Usage(text: "image: expected a pixel size like 1920, or strip. See: isomer --help")
            }
            args.removeFirst()
            let urls = try files(args)
            let action = w == "strip" ? "img.custom:fmt=same;size=;strip=1" : "img.custom:fmt=same;size=max\(w)"
            return (try grouped(urls) { k, e in k == .image && !Kinds.readOnly.contains(e) ? action : nil }, [])
        default:
            throw Usage(text: "Unknown command “\(verb)”. See: isomer --help")
        }
    }

    /// The kind most files in the folder have among those `fits` accepts; .other if none
    static func folderKind(_ folder: URL, _ fits: (FileKind) -> Bool) -> FileKind {
        let all = Kinds.expand([folder])
        let look = Kinds.prefetch(all)
        let kinds = all.map { Kinds.kind($0, look: look) }.filter(fits)
        return Dictionary(grouping: kinds) { $0 }.max { $0.value.count < $1.value.count }?.key ?? .other
    }

    static func formats(_ urls: [URL], json: Bool) throws -> Int32 {
        Kinds.prefetch(urls)
        var list: [[String: Any]] = []
        for u in urls {
            let k = Kinds.kind(u), e = Kinds.norm(u)
            var actions: [String] = []
            if [.image, .video, .audio, .pdf].contains(k), !Kinds.readOnly.contains(e) { actions.append("smaller") }
            if [.image, .pdf, .document, .sheet, .slides].contains(k) { actions.append("merge") }
            if k == .pdf { actions += ["pdf split", "pdf rotate-right", "pdf rotate-left", "pdf text", "pdf pages", "pdf lock", "pdf unlock"] }
            if k == .video { actions += ["video 1080", "video 720", "video 480", "video mute"] }
            if k == .image, !Kinds.readOnly.contains(e) { actions += ["image 1920", "image 1280", "image 640", "image strip"] }
            if k == .archive { actions.append("unpack") }
            actions.append("pack")
            list.append(["file": u.path, "kind": kindName(k), "convert": targets(k, e).filter { $0 != e }, "actions": actions])
        }
        if json {
            print(String(decoding: try JSONSerialization.data(withJSONObject: list, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        } else {
            for i in list {
                print("\((i["file"] as! String as NSString).lastPathComponent) (\(i["kind"]!))")
                let c = i["convert"] as! [String]
                if !c.isEmpty { print("  convert: \(c.joined(separator: ", "))") }
                print("  also: \((i["actions"] as! [String]).joined(separator: ", "))")
            }
        }
        return 0
    }

    static func run(_ jobs: [(String, [URL])], out: URL?, json: Bool, skipped: [String]) -> Int32 {
        let converter = Converter()
        // stopped by a script or an agent (Ctrl-C, timeout): stop the helper program and leave no hidden work folders
        let stop = { (sig: Int32) in
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { signalled = sig; converter.shutdown(); exit(128 + sig) }
            s.resume()
            return s
        }
        let sources = [SIGINT, SIGTERM, SIGHUP].map(stop)
        defer { sources.forEach { $0.cancel() } }
        let password = ProcessInfo.processInfo.environment["ISOMER_PASSWORD"]
        converter.askPassword = { _, _ in password }
        var outputs: [URL] = [], notes = skipped, errors: [String] = []
        var locked = false
        for (action, group) in jobs {
            do {
                try converter.perform(action, group, to: out)
            } catch let n as Note {
                notes.append(n.text)
            } catch {
                errors.append(error.localizedDescription)
            }
            outputs += converter.outputs.filter { FileManager.default.fileExists(atPath: $0.path) }
            if converter.needsPassword { locked = true; break }
        }
        if let sig = signalled { exit(128 + sig) }
        // a protected PDF without ISOMER_PASSWORD stops the job like Cancel in the password dialog
        if locked { errors.append("A PDF is protected: set ISOMER_PASSWORD. Files after it were not converted.") }
        let error = errors.isEmpty ? nil : errors.joined(separator: "\n")
        if json {
            var o: [String: Any] = ["outputs": outputs.map(\.path), "notes": notes]
            o["error"] = error ?? NSNull()
            if let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) { print(String(decoding: d, as: UTF8.self)) }
        } else {
            outputs.forEach { print($0.path) }
            notes.forEach { FileHandle.standardError.write(Data("note: \($0)\n".utf8)) }
            if let error { FileHandle.standardError.write(Data("error: \(error)\n".utf8)) }
        }
        if outputs.isEmpty { return error == nil && !notes.isEmpty ? 3 : 1 }
        return error == nil && notes.isEmpty ? 0 : 3
    }

    static func report(json: Bool, error: String) {
        if json {
            let o: [String: Any] = ["outputs": [String](), "notes": [String](), "error": error]
            if let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) { print(String(decoding: d, as: UTF8.self)) }
        } else {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        }
    }
}
