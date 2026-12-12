import AppIntents
import Cocoa

// Actions for Shortcuts and Spotlight. They run the same converter as the right-click window;
// new files are saved next to the originals, as everywhere else in Isomer.

enum TargetFormat: String, AppEnum {
    case jpg, png, heic, webp, gif, pdf, mp4, mov, mp3, m4a, wav, docx, txt, epub

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Format"
    static let caseDisplayRepresentations: [TargetFormat: DisplayRepresentation] = [
        .jpg: "JPEG", .png: "PNG", .heic: "HEIC", .webp: "WebP", .gif: "GIF", .pdf: "PDF",
        .mp4: "MP4", .mov: "MOV", .mp3: "MP3", .m4a: "M4A", .wav: "WAV",
        .docx: "Word", .txt: "Text", .epub: "EPUB",
    ]
}

enum ArchiveFormat: String, AppEnum {
    case zip, sevenZip = "7z", tgz

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Archive"
    static let caseDisplayRepresentations: [ArchiveFormat: DisplayRepresentation] = [
        .zip: "ZIP", .sevenZip: "7z", .tgz: "TAR.GZ",
    ]
}

struct ConvertFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Convert Files"
    static let description = IntentDescription("Converts images, videos, audio, PDFs and documents into another format. The new files are saved next to the originals.")

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    @Parameter(title: "Format", default: .jpg)
    var format: TargetFormat

    static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$files) to \(\.$format)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let target = format.rawValue
        let made = try await IntentRunner.run(files) { urls in
            // files already in the format are left out; only these: say so instead of returning nothing
            let todo = urls.filter { Kinds.norm($0) != target }
            if todo.isEmpty {
                throw IntentFailure(L("Die Dateien sind schon \(target.uppercased()).", "The files are already \(target.uppercased())."))
            }
            return try IntentRunner.byKind(todo) { kind, ext in IntentRunner.convert(kind, ext, to: target) }
        }
        return .result(value: made)
    }
}

struct MakeSmallerIntent: AppIntent {
    static let title: LocalizedStringResource = "Make Files Smaller"
    static let description = IntentDescription("Makes images, videos, audio and PDFs smaller while keeping their format.")

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary {
        Summary("Make \(\.$files) smaller")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let made = try await IntentRunner.run(files) { urls in
            try IntentRunner.byKind(urls) { kind, _ in
                switch kind {
                case .image: "img.compress"
                case .video: "vid.compress"
                case .audio: "aud.compress"
                case .pdf: "pdf.compress"
                case .folder: "mix.compress"   // photos, videos, songs and PDFs inside
                default: nil
                }
            }
        }
        return .result(value: made)
    }
}

struct CombinePDFIntent: AppIntent {
    static let title: LocalizedStringResource = "Combine into One PDF"
    static let description = IntentDescription("Puts images, PDFs and documents together into one PDF, in the order of their names.")

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary {
        Summary("Combine \(\.$files) into one PDF")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let made = try await IntentRunner.run(files) { urls in
            let kinds = Set(urls.map { Kinds.kind($0) })
            guard kinds.isSubset(of: [.image, .pdf, .document, .sheet, .slides]) else {
                throw IntentFailure(L("Nur Bilder, PDFs und Dokumente lassen sich zu einer PDF zusammenfügen.",
                                      "Only images, PDFs and documents can be combined into a PDF."))
            }
            let docs = !kinds.isDisjoint(with: [.document, .sheet, .slides])
            return [(docs ? "mix.mergepdf" : "any.merge", urls)]
        }
        return .result(value: made)
    }
}

struct PackFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Pack into Archive"
    static let description = IntentDescription("Packs files and folders into one archive.")

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    @Parameter(title: "Archive", default: .zip)
    var format: ArchiveFormat

    static var parameterSummary: some ParameterSummary {
        Summary("Pack \(\.$files) into \(\.$format)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let fmt = format.rawValue
        let made = try await IntentRunner.run(files) { urls in [("arc.pack:\(fmt)", urls)] }
        return .result(value: made)
    }
}

struct ProtectPDFIntent: AppIntent {
    static let title: LocalizedStringResource = "Protect PDF with Password"
    static let description = IntentDescription("Saves a copy of the PDF that only opens with the password.")

    @Parameter(title: "PDFs", supportedContentTypes: [.pdf])
    var files: [IntentFile]

    @Parameter(title: "Password", inputOptions: String.IntentInputOptions(capitalizationType: .none, autocorrect: false, smartQuotes: false, smartDashes: false))
    var password: String

    static var parameterSummary: some ParameterSummary {
        Summary("Protect \(\.$files) with \(\.$password)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        guard !password.isEmpty else { throw IntentFailure(L("Das Passwort ist leer.", "The password is empty.")) }
        let made = try await IntentRunner.run(files, password: password) { urls in [("pdf.lock", urls)] }
        return .result(value: made)
    }
}

struct RemovePDFPasswordIntent: AppIntent {
    static let title: LocalizedStringResource = "Remove PDF Password"
    static let description = IntentDescription("Saves a copy of the protected PDF that opens without a password.")

    @Parameter(title: "PDFs", supportedContentTypes: [.pdf])
    var files: [IntentFile]

    @Parameter(title: "Password", inputOptions: String.IntentInputOptions(capitalizationType: .none, autocorrect: false, smartQuotes: false, smartDashes: false))
    var password: String

    static var parameterSummary: some ParameterSummary {
        Summary("Remove the password \(\.$password) from \(\.$files)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        guard !password.isEmpty else { throw IntentFailure(L("Das Passwort ist leer.", "The password is empty.")) }
        let made = try await IntentRunner.run(files, password: password) { urls in [("pdf.unlock", urls)] }
        return .result(value: made)
    }
}

struct IsomerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConvertFilesIntent(), phrases: ["Convert files with \(.applicationName)"],
                    shortTitle: "Convert Files", systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(intent: MakeSmallerIntent(), phrases: ["Make files smaller with \(.applicationName)"],
                    shortTitle: "Make Smaller", systemImageName: "arrow.down.right.and.arrow.up.left")
        AppShortcut(intent: CombinePDFIntent(), phrases: ["Combine into a PDF with \(.applicationName)"],
                    shortTitle: "Combine into PDF", systemImageName: "doc.on.doc")
        AppShortcut(intent: PackFilesIntent(), phrases: ["Pack files with \(.applicationName)"],
                    shortTitle: "Pack into Archive", systemImageName: "archivebox")
        AppShortcut(intent: ProtectPDFIntent(), phrases: ["Protect a PDF with \(.applicationName)"],
                    shortTitle: "Protect PDF", systemImageName: "lock.doc")
    }
}

/// Error text that Shortcuts shows as it is
struct IntentFailure: Error, CustomLocalizedStringResourceConvertible {
    let text: String
    init(_ text: String) { self.text = text }
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: text) }
}

enum IntentRunner {
    /// Actions running right now; the app stays open for them and quits afterwards when nothing else is open
    nonisolated(unsafe) static var active = 0
    /// An action has come in since launch, so the empty window isn't opened as a fallback
    nonisolated(unsafe) static var used = false

    /// Converts the files and returns the new ones. `plan` turns the files into (action, files) pairs for the converter.
    static func run(_ files: [IntentFile], password: String? = nil,
                    plan: @escaping ([URL]) throws -> [(String, [URL])]) async throws -> [IntentFile] {
        await MainActor.run { active += 1; used = true }
        defer { Task { @MainActor in active -= 1; (NSApp.delegate as? AppDelegate)?.intentFinished() } }
        guard !files.isEmpty else { throw IntentFailure(L("Keine Dateien bekommen.", "No files were given.")) }

        // files handed over as data only (e.g. photos from another action) are written to a temporary folder first,
        // all into the same one so they can be packed or merged together; equal names get a number.
        // The folder stays: Shortcuts reads the results from there after the action. The system clears it later.
        var temp: URL?
        var urls: [URL] = []
        var scoped: [URL] = []
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        for f in files {
            if let u = f.fileURL, FileManager.default.fileExists(atPath: u.path) {
                if u.startAccessingSecurityScopedResource() { scoped.append(u) }
                urls.append(u)
            } else {
                if temp == nil {
                    temp = FileManager.default.temporaryDirectory.appendingPathComponent("Isomer-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: temp!, withIntermediateDirectories: true)
                }
                let given = (f.filename as NSString).lastPathComponent
                let name = given.isEmpty || given == ".." ? "File" : given
                let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                var u = temp!.appendingPathComponent(name)
                var n = 2
                while FileManager.default.fileExists(atPath: u.path) {
                    u = temp!.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
                    n += 1
                }
                try f.data.write(to: u)
                urls.append(u)
            }
        }
        let jobs = try plan(urls)

        let made: [URL] = try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                let converter = Converter()
                converter.askPassword = { _, _ in password }
                var outputs: [URL] = []
                var problems: [String] = []
                var locked = false
                // every group runs; what worked is handed back even if some files failed
                for (action, group) in jobs {
                    do {
                        try converter.perform(action, group)
                    } catch {
                        problems.append(error.localizedDescription)
                    }
                    outputs += converter.outputs
                    if converter.needsPassword { locked = true; break }
                }
                // results that are folders (slides as images, split pages): the files inside
                let files = outputs.flatMap { u -> [URL] in
                    guard Kinds.isFolder(u) else { return [u] }
                    return Kinds.expand([u]).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                }
                if locked {
                    problems.append(L("Eine PDF ist mit einem Passwort geschützt. Die Dateien danach wurden nicht umgewandelt.",
                                      "A PDF is protected with a password. The files after it were not converted."))
                }
                if files.isEmpty, !problems.isEmpty {
                    c.resume(throwing: IntentFailure(problems.joined(separator: "\n")))
                } else {
                    c.resume(returning: files)
                }
            }
        }
        return made.map { IntentFile(fileURL: $0, filename: $0.lastPathComponent) }
    }

    /// Groups the files by the action each one needs; a file nothing fits stops the whole run with a clear message
    static func byKind(_ urls: [URL], _ action: (FileKind, String) -> String?) throws -> [(String, [URL])] {
        var groups: [(String, [URL])] = []
        for u in urls {
            guard let a = action(Kinds.kind(u), Kinds.norm(u)) else {
                throw IntentFailure(L("„\(u.lastPathComponent)“ lässt sich so nicht umwandeln.", "“\(u.lastPathComponent)” can’t be converted this way."))
            }
            if let i = groups.firstIndex(where: { $0.0 == a }) { groups[i].1.append(u) } else { groups.append((a, [u])) }
        }
        return groups
    }

    /// The converter action that turns a file of this kind into the target format, nil if there is none
    /// (one table for Shortcuts and the command line)
    static func convert(_ kind: FileKind, _ ext: String, to t: String) -> String? { CLI.convertAction(kind, ext, t) }
}
