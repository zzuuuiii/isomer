import AVFoundation
import Cocoa
import PDFKit
import UniformTypeIdentifiers

final class ConvertDialog: NSObject, NSWindowDelegate {
    /// media = videos and audio mixed (everything becomes audio), merge = images and PDFs mixed,
    /// pack = folders with nothing to convert inside (only packing)
    /// photosVideos = photos, videos, audio and PDFs together (made playable everywhere, or smaller),
    /// pack = folders with nothing to convert inside, and selections of different kinds (only packing)
    enum Mode: String { case image, video, audio, media, pdf, document, merge, sheet, slides, archive, pack, photosVideos }

    /// The selection as it came in (folders included)
    let files: [URL]
    /// why only packing is offered, shown under the file name
    private var missing: String?
    /// What gets converted: the selection with folders replaced by the files inside
    private let contents: [URL]
    private let hasFolder: Bool
    let mode: Mode
    private let done: (String?) -> Void
    private var window: NSWindow!
    private var main: NSPopUpButton!
    private var size: NSPopUpButton?
    private var strip: NSButton?
    private var mute: NSButton?
    private var pages: NSTextField?
    private var pagesRow: NSGridRow?
    private var ok: NSButton!
    /// last size step per kind, only while the app runs: a small size shouldn't silently stick for the next photos
    private static var lastSize: [String: String] = [:]
    private var stack: NSStackView!
    private var answered = false
    /// true: lives inside the app window (opened directly), which stays open on Cancel and Convert
    private let adopted: Bool
    private let defaults = UserDefaults.standard
    /// Folder picked on "Convert" when "Ask Where to Save" is on
    private(set) var outputDir: URL?

    /// Why the selection can't be converted: short title, an explanation for alerts and a one-line hint for the app window,
    /// nil if everything fits
    static func problem(_ urls: [URL]) -> (title: String, detail: String, hint: String)? {
        // every selection can at least be packed: files Isomer can't convert, mixed selections,
        // and files that need Pages, Numbers or Keynote when those aren't installed
        nil
    }

    /// Pages, Numbers or Keynote the selection needs and that isn't installed
    static func missingApp(_ urls: [URL]) -> Converter.IWork? {
        let apps = Set(urls.compactMap { u -> Converter.IWork? in
            let a = Converter.IWork.handling(u)
            return a == .pages && Kinds.norm(u) != "pages" ? nil : a
        })
        return apps.first { $0.installed == nil }
    }

    private static func mode(for kinds: Set<FileKind>) -> Mode? {
        if kinds.count > 1 {
            // pages of all kinds become one PDF: pictures, PDFs, Word, spreadsheets, presentations
            if kinds.isSubset(of: [.image, .pdf, .document, .sheet, .slides]) { return .merge }
            if kinds.isSubset(of: [.video, .audio]) { return .media }
            // anything else that can be made smaller: photos with videos, songs or PDFs
            if kinds.isSubset(of: [.image, .video, .audio, .pdf]) { return .photosVideos }
            return nil
        }
        switch kinds.first {
        case .image: return .image
        case .video: return .video
        case .audio: return .audio
        case .pdf: return .pdf
        case .document: return .document
        case .sheet: return .sheet
        case .slides: return .slides
        case .archive: return .archive
        default: return nil
        }
    }

    /// nil if there is nothing to convert for the selection (reason: `problem`)
    init?(files urls: [URL], in host: NSWindow? = nil, done: @escaping (String?) -> Void) {
        guard !urls.isEmpty, Self.problem(urls) == nil else { return nil }
        files = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        hasFolder = files.contains(where: Kinds.isFolder)
        if hasFolder {
            // a folder is only converted when it mainly holds one kind of file (photos, music, scans);
            // anything else (projects, downloads, mixed folders) is packed instead
            let all = Kinds.expand(files)
            let look = Kinds.prefetch(all)
            let kind = { Kinds.kind($0, look: look) }
            let known = all.filter { kind($0) != .other }
            let counts = Dictionary(grouping: known, by: kind).mapValues(\.count)
            var m: Mode?
            var inside: [URL] = []
            if let top = counts.max(by: { $0.value < $1.value }), top.value * 10 >= all.count * 8, let tm = Self.mode(for: [top.key]) {
                m = tm
                inside = known.filter { kind($0) == top.key }
            } else if (counts[.image, default: 0] + counts[.video, default: 0] + counts[.audio, default: 0]) * 10 >= all.count * 8 {
                // camera roll exports: photos and videos, maybe voice memos
                m = .photosVideos
                // PDFs in it are made smaller too, so they count as part of the job
                inside = known.filter { [.image, .video, .audio, .pdf].contains(kind($0)) }
            }
            var m2 = m ?? .pack
            // spreadsheets or presentations without Numbers or Keynote: only packing
            if [.sheet, .slides].contains(m2), inside.contains(where: { Converter.IWork.handling($0)?.installed == nil }) { m2 = .pack }
            // .pages documents without Pages: the same
            if m2 == .document, Self.missingApp(inside) != nil { m2 = .pack }
            mode = m2
            contents = m2 == .pack ? [] : inside
        } else {
            let look = Kinds.prefetch(urls)
            var m = Self.mode(for: Set(urls.map { Kinds.kind($0, look: look) }))
            // without Pages, Numbers or Keynote these can only be packed; the header says what's missing
            if m != nil, let app = Self.missingApp(urls) {
                m = nil
                missing = L("Umwandeln braucht \(app.name), kostenlos im App Store", "Converting needs \(app.name), free on the App Store")
            }
            mode = m ?? .pack
            contents = m == nil ? [] : files
        }
        self.done = done
        adopted = host != nil
        super.init()
        window = host
        build()
    }

    // MARK: Layout

    /// several files to convert (decides "one PDF each" and similar)
    private var multi: Bool { contents.count > 1 }
    private var exts: Set<String> { Set(contents.map(Kinds.norm)) }
    private var single: String? { exts.count == 1 ? exts.first : nil }

    /// Target formats without the format the files already have
    private func targets(_ list: [(String, String)]) -> [(String, String)] {
        list.filter { $0.0 == "-" || $0.0 == "#" || $0.0 != single }
    }

    /// common formats first, rare ones after a line
    static let audioTargets = [("mp3", "MP3"), ("m4a", "M4A"), ("wav", "WAV"), ("-", ""), ("flac", "FLAC"), ("aiff", "AIFF"), ("opus", "Opus"),
                               ("alac", "Apple Lossless"), ("m4r", L("iPhone-Klingelton", "iPhone Ringtone"))]
    static let packTargets = [("pack:zip", "ZIP"), ("pack:7z", "7z"), ("pack:tgz", "TAR.GZ")]

    private func build() {
        let grid = NSGridView()
        grid.rowSpacing = 10
        grid.columnSpacing = 8

        var labels: [NSTextField] = []
        func row(_ label: String, _ view: NSView) -> NSGridRow {
            let l = NSTextField(labelWithString: label)
            l.alignment = .right
            labels.append(l)
            // VoiceOver reads "Format, JPEG" instead of only the value
            view.setAccessibilityLabel(label.trimmingCharacters(in: CharacterSet(charactersIn: ":")))
            return grid.addRow(with: [l, view])
        }
        func check(_ title: String) -> NSButton {
            let b = KeyButton(checkboxWithTitle: title, target: self, action: #selector(changed))
            b.setContentHuggingPriority(.defaultLow, for: .horizontal)
            _ = grid.addRow(with: [NSGridCell.emptyContentView, b])
            return b
        }

        switch mode {
        case .image:
            // SVG can only be read, so there is no "Unchanged"
            let readOnly = !exts.isDisjoint(with: Kinds.readOnly)
            var list = [("jpg", "JPEG"), ("png", "PNG"), ("heic", "HEIC"), ("webp", "WebP"), ("pdf", multi ? L("PDF je Bild", "PDF per Image") : "PDF")]
            if multi { list.append(("merge", L("Eine PDF mit allen", "One PDF with All"))) }
            // animated GIFs are usually wanted as a video
            if exts == ["gif"] { list.append(("mp4", L("Video (MP4)", "Video (MP4)"))) }
            list += [("-", ""), ("avif", "AVIF"), ("tiff", "TIFF"), ("gif", "GIF"), ("ico", L("ICO-Symbol", "ICO Icon"))]
            main = popup(list, fallback: single == "jpg" || readOnly ? "png" : "jpg")
            _ = row("Format:", main)
            let s = popup([], remember: false)
            s.action = #selector(sizeChanged)
            size = s
            _ = row(L("Größe:", "Size:"), s)
            strip = check(L("Ort und Kameradaten entfernen", "Remove location and camera data"))
            strip?.toolTip = L("Entfernt Aufnahmeort, Kamera und Datum aus der Datei", "Removes where, when and with which camera it was taken")

        case .video:
            let list = [("mp4", "MP4"), ("mov", "MOV"), ("gif", "GIF"), ("-", ""), ("mkv", "MKV"), ("webm", "WebM"),
                        ("-", ""), ("#", L("Nur Ton", "Audio only")), ("mp3", "MP3"), ("m4a", "M4A"), ("wav", "WAV")]
            main = popup(list, fallback: single == "mp4" ? "mov" : "mp4")
            _ = row("Format:", main)
            let s = popup([], remember: false)
            s.action = #selector(sizeChanged)
            size = s
            _ = row(L("Größe:", "Size:"), s)
            mute = check(L("Ton entfernen", "Remove sound"))

        case .audio:
            // audio has no size menu: the formats alone
            main = popup(targets(Self.audioTargets), fallback: single == "mp3" ? "m4a" : "mp3")
            _ = row("Format:", main)

        case .media:
            // Videos and audio together: everything becomes audio in the chosen format
            let list = [("compress", L("Verkleinern", "Make smaller")), ("-", ""), ("#", L("Nur Ton", "Audio only"))] + Self.audioTargets
            main = popup(list, fallback: "mp3")
            smallerHint()
            _ = row("Format:", main)

        case .pdf:
            var list: [(String, String)] = [("compress", L("Verkleinern", "Make smaller")), ("compress2", L("Stark verkleinern", "Make much smaller")), ("-", ""),
                                            ("split", L("Seiten einzeln speichern", "Save pages separately")), ("pick", L("Seiten auswählen", "Choose pages"))]
            if multi { list.append(("merge", L("Zusammenfügen", "Merge"))) }
            list += [("-", ""), ("rotateR", L("Nach rechts drehen", "Rotate right")), ("rotateL", L("Nach links drehen", "Rotate left")),
                     ("-", ""), ("jpg", L("In Bilder umwandeln", "Convert to Images")), ("docx", L("In Word umwandeln", "Convert to Word")),
                     ("epub", L("In E-Book umwandeln", "Convert to E-Book")), ("-", "")]
            // protected PDFs can lose their password, the others get one
            let locked = (contents.isEmpty ? files : contents).map { PDFDocument(url: $0)?.isEncrypted == true }
            if locked.contains(false) { list.append(("lock", L("Mit Passwort schützen", "Protect with Password"))) }
            if locked.contains(true) { list.append(("unlock", L("Passwort entfernen", "Remove Password"))) }
            main = popup(list, fallback: locked.contains(false) ? "compress" : "unlock")
            _ = row(L("Aktion:", "Action:"), main)
            let f = NSTextField(string: "")
            f.placeholderString = L("z. B. 1-3, 5, 8-", "e.g. 1-3, 5, 8-")
            f.delegate = self
            pages = f
            pagesRow = row(L("Seiten:", "Pages:"), f)

        case .document:
            var list = targets([("pdf", "PDF"), ("docx", "Word"), ("txt", L("Text", "Plain Text")),
                                ("-", ""), ("odt", "OpenDocument"), ("rtf", "RTF"), ("html", "HTML"), ("epub", L("E-Book (EPUB)", "E-Book (EPUB)")),
                                ("mobi", "Kindle (MOBI)"), ("fb2", "FictionBook (FB2)")])
            // Pages opens Word, RTF and text
            if Converter.IWork.pages.installed != nil, exts.isSubset(of: ["docx", "doc", "rtf", "txt", "text"]) { list.append(("pages", "Pages")) }
            main = popup(list, fallback: "pdf")
            _ = row("Format:", main)

        case .sheet:
            main = popup(targets([("pdf", "PDF"), ("xlsx", "Excel"), ("csv", "CSV"), ("numbers", "Numbers")]), fallback: "pdf")
            _ = row("Format:", main)

        case .slides:
            main = popup(targets([("pdf", "PDF"), ("pptx", "PowerPoint"), ("key", "Keynote"), ("-", ""),
                                  ("jpg", L("Bilder (JPEG)", "Images (JPEG)")), ("png", L("Bilder (PNG)", "Images (PNG)"))]), fallback: "pdf")
            _ = row("Format:", main)

        case .archive:
            main = popup([("unpack", L("Entpacken", "Unpack")), ("-", "")] + targets([("zip", L("In ZIP umwandeln", "Convert to ZIP")),
                          ("7z", L("In 7z umwandeln", "Convert to 7z")), ("tgz", L("In TAR.GZ umwandeln", "Convert to TAR.GZ")), ("-", ""),
                          ("tar", L("In TAR umwandeln", "Convert to TAR")), ("txz", L("In TAR.XZ umwandeln", "Convert to TAR.XZ")),
                          ("tbz2", L("In TAR.BZ2 umwandeln", "Convert to TAR.BZ2"))]), fallback: "unpack")
            _ = row(L("Aktion:", "Action:"), main)

        case .pack:
            main = popup(Self.packTargets, fallback: "pack:zip")
            _ = row("Format:", main)

        case .merge:
            var list = [("merge", L("Zu einer PDF zusammenfügen", "Merge into one PDF")), ("each", L("Je eine PDF", "One PDF Each"))]
            // only pictures and PDFs: those can also each be made smaller
            if contents.allSatisfy({ [.image, .pdf].contains(Kinds.kind($0)) }) { list += [("-", ""), ("compress", L("Verkleinern", "Make smaller"))] }
            main = popup(list, fallback: "merge")
            _ = row(L("Aktion:", "Action:"), main)

        case .photosVideos:
            // "JPEG and MP4" only when a photo or video isn't in a format that opens everywhere already
            let needsCompat = contents.contains { u in
                switch Kinds.kind(u) {
                case .image: !["jpg", "png", "gif"].contains(Kinds.norm(u))
                case .video: Kinds.norm(u) != "mp4"
                default: false
                }
            }
            var list = [("compress", L("Verkleinern", "Make smaller"))]
            if needsCompat { list.insert(("compat", L("JPEG und MP4", "JPEG and MP4")), at: 0) }
            // with songs among them, "JPEG and MP4" would leave most files untouched
            let songs = contents.contains { Kinds.kind($0) == .audio }
            main = popup(list, fallback: needsCompat && !songs ? "compat" : "compress")
            _ = row(L("Aktion:", "Action:"), main)
            smallerHint()
            if needsCompat { main.itemArray.first?.toolTip = L("Fotos werden JPEG, Videos MP4: lässt sich überall öffnen", "Photos become JPEG, videos MP4: opens everywhere") }
        }
        // everything can also be packed as it is (a single archive only converts, packing it again makes no sense)
        if mode != .pack, hasFolder || files.count > 1 || mode != .archive, let menu = main.menu {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem.sectionHeader(title: hasFolder ? L("Ordner packen", "Archive Folder") : L("Packen", "Archive")))
            for (id, title) in Self.packTargets {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = id
                menu.addItem(item)
            }
            if Settings.rememberChoice, let saved = defaults.string(forKey: "letzte.\(mode.rawValue)"), saved.hasPrefix("pack:"),
               let i = main.itemArray.firstIndex(where: { $0.representedObject as? String == saved }) { main.selectItem(at: i) }
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        // popups start where the file name above starts (icon 48 + spacing 12 = label column + column spacing)
        grid.column(at: 0).width = max(52, labels.map { ceil($0.intrinsicContentSize.width) }.max() ?? 0)
        grid.rowAlignment = .firstBaseline

        // Buttons
        let cancel = ActionButton(L("Abbrechen", "Cancel"), self, #selector(cancelPressed))
        cancel.keyEquivalent = "\u{1b}"
        ok = ActionButton(L("Umwandeln", "Convert"), self, #selector(okPressed))
        ok.keyEquivalent = "\r"
        let buttons = NSStackView()
        buttons.addView(cancel, in: .trailing)
        buttons.addView(ok, in: .trailing)
        buttons.spacing = 12
        cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 92).isActive = true
        ok.widthAnchor.constraint(equalTo: cancel.widthAnchor).isActive = true

        stack = NSStackView(views: [header(), grid, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.widthAnchor.constraint(equalToConstant: 400).isActive = true
        grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true

        if !adopted {
            // the same window as the app window: buttons and title in the same place, the page below them
            window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            window.autorecalculatesKeyViewLoop = true
            window.level = Settings.windowLevel
            window.backgroundColor = Settings.windowBackground
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.title = "Isomer"
            let content = NSView()
            stack.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: AppWindow.topInset),
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
            window.contentView = content
            AppWindow.addTitle(to: window)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .documentWindow
            window.delegate = self
            update()
        }
    }

    // MARK: Inside the app window

    /// Options as a page of the app window
    var view: NSView { stack }
    /// The app window refits itself when rows appear or disappear
    var onResize: (() -> Void)?

    func prepare() { update() }

    /// Cursor into the page field when choosing pages, otherwise no focus ring
    func focus() { window.makeFirstResponder(mode == .pdf && id(main) == "pick" ? pages : nil) }

    /// Replaced by other options in the app window: no answer anymore
    func discard() { answered = true }

    /// Window closed while the options were showing
    func dismiss() {
        guard !answered else { return }
        answered = true
        done(nil)
    }

    private func header() -> NSView {
        if hasFolder {
            // folder: what's inside that will be converted, e.g. "Folder · 23 Images · 40 MB", or its whole size when packing
            let folders = files.allSatisfy(Kinds.isFolder)
            let title = files.count == 1 ? files[0].lastPathComponent
                : folders ? L("\(files.count) Ordner", "\(files.count) Folders") : L("\(files.count) Objekte", "\(files.count) Items")
            var parts = [files.count == 1 ? typeName(files[0]) : nil]
            if mode != .pack {
                parts.append(contents.count == 1 ? L("1 Datei", "1 File") : "\(contents.count) \(countNoun)")
                let bytes = contents.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
            } else {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(packFacts.reduce(0) { $0 + $1.1 }), countStyle: .file))
            }
            return FileHeader(files: files, title: title, subtitle: parts.compactMap { $0 }.joined(separator: " · "))
        }
        let bytes = files.reduce(0) { $0 + FileHeader.size(of: $1) }
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        // for multiple files, the contained formats, so it's clear what is selected
        let several = files.count > 1
        let type = several ? formats : typeName(files[0])
        return FileHeader(files: files, title: several ? "\(files.count) \(countNoun)" : files[0].lastPathComponent,
                          subtitle: missing ?? [type, sizeText].compactMap { $0 }.joined(separator: " · "))
    }

    /// "JPEG, PNG" or "MP4, MP3" in selection order
    private var formats: String {
        var seen: [String] = []
        for f in files { let e = Kinds.norm(f) == "jpg" ? "JPEG" : Kinds.norm(f).uppercased(); if !seen.contains(e) { seen.append(e) } }
        return seen.count > 4 ? seen.prefix(3).joined(separator: ", ") + " …" : seen.joined(separator: ", ")
    }

    private var countNoun: String {
        switch mode {
        case .image: L("Bilder", "Images")
        case .video: L("Videos", "Videos")
        case .audio: L("Audiodateien", "Audio Files")
        case .pdf: "PDFs"
        case .document: L("Dokumente", "Documents")
        case .sheet: L("Tabellen", "Spreadsheets")
        case .slides: L("Präsentationen", "Presentations")
        case .archive: L("Archive", "Archives")
        case .media, .merge, .pack, .photosVideos: L("Dateien", "Files")
        }
    }

    private func typeName(_ url: URL) -> String? {
        // formats no installed app describes (MKV without a player app): at least the extension
        (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.localizedDescription
            ?? (url.pathExtension.isEmpty ? nil : url.pathExtension.uppercased())
    }

    private func popup(_ items: [(String, String)], fallback: String? = nil, remember: Bool = true) -> NSPopUpButton {
        let p = KeyPopUp(frame: .zero, pullsDown: false)
        p.menu?.autoenablesItems = false
        for (id, title) in items {
            switch id {
            case "-": p.menu?.addItem(.separator())
            case "#": p.menu?.addItem(NSMenuItem.sectionHeader(title: title))
            default:
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = id
                p.menu?.addItem(item)
            }
        }
        // never preselect the format the files already have: that would only show "Already JPEG."
        let saved = remember && Settings.rememberChoice ? defaults.string(forKey: "letzte.\(mode.rawValue)").flatMap { $0 == single ? nil : $0 } : nil
        for id in [saved, fallback].compactMap({ $0 }) {
            if let i = p.itemArray.firstIndex(where: { $0.representedObject as? String == id }) { p.selectItem(at: i); break }
        }
        if p.selectedItem?.representedObject == nil, let first = p.itemArray.first(where: { $0.representedObject != nil }) { p.select(first) }
        p.target = self
        p.action = #selector(changed)
        return p
    }

    /// "Make smaller" turns lossless audio into M4A: said on the menu item
    private func smallerHint() {
        let lossless = contents.contains { Kinds.kind($0) == .audio && !["mp3", "opus", "ogg", "m4a", "aac", "m4b"].contains(Kinds.norm($0)) }
        guard lossless else { return }
        main.itemArray.first { $0.representedObject as? String == "compress" }?.toolTip =
            L("WAV, FLAC und andere verlustfreie Audiodateien werden dabei M4A", "WAV, FLAC and other lossless audio become M4A")
    }

    // MARK: State

    private func id(_ p: NSPopUpButton?) -> String { p?.selectedItem?.representedObject as? String ?? "" }
    private func on(_ b: NSButton?) -> Bool { b?.isEnabled == true && b?.state == .on }

    @objc private func changed() { update() }

    private func update() {
        let m = id(main)
        // the button says what happens
        ok.title = m.hasPrefix("pack:") ? L("Packen", "Archive") : m == "unpack" ? L("Entpacken", "Unpack") : L("Umwandeln", "Convert")
        if m.hasPrefix("pack:") || mode == .pack {
            for c in [size as NSControl?, strip, mute] { c?.isEnabled = false }
            if pagesRow?.isHidden == false { pagesRow?.isHidden = true; resize() }
            ok.isEnabled = true
            return
        }
        // nothing would change (same format, same size): nothing to convert
        var already = false
        switch mode {
        case .image:
            let fixed = ["pdf", "merge", "mp4", "ico"].contains(m)   // no size choice
            let fixedName = m == "ico" ? "256 × 256" : L("Originalgröße", "Actual Size")
            setSizes(fixed ? [("", titled(fixedName, total { imageBytes($0, m, nil) }))] : imageSizes(m), keepOriginal: m != single || on(strip))
            size?.isEnabled = !fixed
            strip?.isEnabled = !fixed
            already = m == single && id(size).isEmpty && !on(strip)
        case .video:
            if Self.audioOnly.contains(m) {
                setSizes([("", titled(L("Nur Ton", "Audio only"), total { audioBytes($0, m) }))])
            } else if m == "gif" {
                // 15 frames a second, at most 720 wide, as the converter makes it
                setSizes([("", titled(L("Automatisch", "Automatic"), total(gifBytes)))])
            } else {
                setSizes(videoSizes(m), keepOriginal: m != single || on(mute))
            }
            let other = Self.audioOnly.contains(m) || m == "gif"
            size?.isEnabled = !other
            mute?.isEnabled = !other
            already = m == single && id(size).isEmpty && !on(mute)
        case .audio, .media:
            already = m == single
        case .pdf:
            let pick = m == "pick"
            if pagesRow?.isHidden != !pick {
                pagesRow?.isHidden = !pick
                if pick { window.makeFirstResponder(pages) }
                resize()
            }
            ok.isEnabled = !pick || !(pages?.stringValue.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
            return
        case .document, .merge, .sheet, .slides, .archive, .pack, .photosVideos:
            break
        }
        ok.isEnabled = !already
    }

    // MARK: Expected sizes

    private static let audioOnly = Set(Kinds.audioTargets)

    /// What is known about each file, for the sizes in the menus (empty for very many files)
    private struct Facts { var ext = "", bytes = 0.0, w = 0.0, h = 0.0, seconds = 0.0 }
    private lazy var facts: [Facts] = contents.count > 100 ? [] : contents.map { url in
        var f = Facts(ext: Kinds.norm(url), bytes: Double(FileHeader.size(of: url)))
        switch Kinds.kind(url) {
        case .image:
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                f.w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
                f.h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            }
        case .video, .audio:
            (f.seconds, f.w, f.h) = Self.media(url)
        default: break
        }
        return f
    }

    /// Duration and picture size; zero for files AVFoundation can't read (MKV, WebM, ...)
    private static func media(_ url: URL) -> (Double, Double, Double) {
        final class Box: @unchecked Sendable { var v = (0.0, 0.0, 0.0) }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let asset = AVURLAsset(url: url)
        Task.detached {
            defer { done.signal() }
            guard let d = try? await asset.load(.duration), d.seconds.isFinite else { return }
            var w = 0.0, h = 0.0
            if let t = try? await asset.loadTracks(withMediaType: .video).first,
               let v = try? await t.load(.naturalSize, .preferredTransform) {
                let r = CGRect(origin: .zero, size: v.0).applying(v.1)
                w = abs(r.width); h = abs(r.height)
            }
            box.v = (d.seconds, w, h)
        }
        _ = done.wait(timeout: .now() + 2)
        return box.v.0 > 0 ? box.v : probe(url)
    }

    /// MKV, WebM, AVI and others AVFoundation can't open: asked from the bundled ffprobe
    private static func probe(_ url: URL) -> (Double, Double, Double) {
        guard let tool = try? Converter.tool("ffprobe") else { return (0, 0, 0) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height:format=duration", "-of", "csv=p=0", url.path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (0, 0, 0) }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        var w = 0.0, h = 0.0, seconds = 0.0
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ",").compactMap { Double($0) }
            if parts.count == 2 { (w, h) = (parts[0], parts[1]) } else if parts.count == 1 { seconds = parts[0] }
        }
        return (seconds, w, h)
    }

    /// Sum over all files, nil if one can't be estimated
    private func total(_ each: (Facts) -> Double?) -> Double? {
        guard !facts.isEmpty else { return nil }
        var sum = 0.0
        for f in facts { guard let b = each(f) else { return nil }; sum += b }
        return sum
    }

    /// "about 3.7 MB"
    private func about(_ bytes: Double) -> String {
        let s = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return L("ca. \(s)", "about \(s)")
    }

    /// "Medium (about 610 KB)", as Mail shows the image size
    private func titled(_ name: String, _ bytes: Double?) -> String {
        bytes.map { "\(name) (\(about($0)))" } ?? name
    }

    /// Bytes per pixel at full size and when made smaller (smaller steps also save a little harder)
    private static let perPixel: [String: (Double, Double)] = ["jpg": (0.24, 0.18), "heic": (0.18, 0.13), "webp": (0.05, 0.04), "avif": (0.05, 0.04),
                                                                "png": (0.9, 0.9), "tiff": (3, 3), "gif": (0.25, 0.25), "bmp": (3, 3)]
    private static let lossy: Set<String> = ["jpg", "heic", "webp", "avif"]

    private func imageBytes(_ f: Facts, _ fmt: String, _ step: Double?) -> Double? {
        let long = max(f.w, f.h)
        guard long > 0 else { return nil }
        // formats with a fixed result, measured on photos
        switch fmt {
        case "ico": return 32_000
        case "icns": return 160_000 * pow(min(long, 1024) / 1024, 2)
        case "pdf", "merge":
            // the picture goes in as it is, or as JPEG
            return Self.lossy.contains(f.ext) ? f.bytes * 1.1 : min(f.w * f.h * 0.3, f.bytes)
        case "mp4": return f.bytes * 0.3
        default: break
        }
        guard let bpp = Self.perPixel[fmt] else { return nil }
        let k = min(step ?? long, long) / long, smaller = k < 1
        let px = f.w * f.h * k * k
        if fmt == f.ext { return f.bytes * k * k * (smaller && Self.lossy.contains(fmt) ? 0.75 : 1) }
        let rate = smaller ? bpp.1 : bpp.0
        // from a lossy original: relative to how strongly it is already compressed (smooth pictures stay small)
        if let src = Self.perPixel[f.ext], Self.lossy.contains(f.ext) { return min(px * rate, f.bytes * k * k * rate / src.0) }
        // WebP from PNG, GIF or TIFF stays lossless at full size
        if fmt == "webp", !smaller { return min(px * 0.9, f.bytes) * 0.55 }
        if Self.lossy.contains(fmt) { return min(px * rate, f.bytes * k * k) }
        return px * rate
    }

    private func imageSizes(_ fmt: String) -> [(String, String)] {
        let steps: [(String, Double?, String)] = [("", nil, L("Originalgröße", "Actual Size")), ("max1920", 1920, L("Groß", "Large")),
                                                  ("max1280", 1280, L("Mittel", "Medium")), ("max640", 640, L("Klein", "Small"))]
        // only steps that make at least one picture smaller
        let longest = facts.map { max($0.w, $0.h) }.max().flatMap { $0 > 0 ? $0 : nil } ?? .infinity
        return steps.filter { $0.1 == nil || longest > $0.1! }.map { id, step, name in
            // for one picture the pixels say how sharp it stays: "Medium (1280 × 960, about 340 KB)"
            var parts: [String] = []
            if facts.count == 1, let f = facts.first, longest.isFinite {
                let k = min(step ?? longest, longest) / longest
                parts.append("\(Int((f.w * k).rounded())) × \(Int((f.h * k).rounded()))")
            }
            if let b = total({ imageBytes($0, fmt, step) }) { parts.append(about(b)) }
            return (id, parts.isEmpty ? name : "\(name) (\(parts.joined(separator: ", ")))")
        }
    }

    private func videoBytes(_ f: Facts, _ step: Double?) -> Double? {
        let short = min(f.w, f.h)
        guard short > 0, f.seconds > 0 else { return nil }
        guard let step, step < short else { return f.bytes }
        let kbps: Double = (step >= 1080 ? 3000 : step >= 720 ? 1400 : 450) + (on(mute) ? 0 : 128)
        return min(f.bytes * pow(step / short, 2), kbps * 125 * f.seconds)
    }

    private func videoSizes(_ fmt: String) -> [(String, String)] {
        let steps: [(String, Double?, String)] = [("", nil, L("Originalgröße", "Actual Size")), ("1080", 1080, "1080p"), ("720", 720, "720p"), ("480", 480, "480p")]
        let shortest = facts.map { min($0.w, $0.h) }.max().flatMap { $0 > 0 ? $0 : nil } ?? .infinity
        return steps.filter { $0.1 == nil || shortest > $0.1! }.map { id, step, name in
            (id, titled(name, total { videoBytes($0, step) }))
        }
    }

    private func audioBytes(_ f: Facts, _ fmt: String) -> Double? {
        guard f.seconds > 0 else { return nil }
        if fmt == f.ext { return f.bytes }
        // uncompressed size: CD quality unless the original is uncompressed or FLAC
        let pcm = ["wav", "aiff"].contains(f.ext) ? f.bytes : f.ext == "flac" ? f.bytes / 0.55 : 176_400 * f.seconds
        switch fmt {
        case "mp3": return 190 * 125 * f.seconds
        case "m4a": return 256 * 125 * f.seconds
        case "opus": return 160 * 125 * f.seconds
        case "m4r": return 256 * 125 * min(f.seconds, 40)
        case "flac": return pcm * 0.55
        case "alac": return pcm * 0.6
        default: return pcm
        }
    }

    /// 15 frames a second, at most 720 wide, as the converter makes it
    private func gifBytes(_ f: Facts) -> Double? {
        guard f.w > 0, f.seconds > 0 else { return nil }
        let w = min(720, f.w)
        return f.seconds * 15 * w * (f.h * w / f.w) * 0.09
    }

    /// Every file in the selection with its size, for packing (empty for very many files)
    private lazy var packFacts: [(String, Int)] = {
        let all = Kinds.expand(files, limit: 20_000)
        return all.count >= 20_000 ? [] : all.map { (Kinds.norm($0), FileHeader.size(of: $0)) }
    }()

    /// The size the user picked; kept while the format changes, even if a format briefly offers no sizes
    private lazy var chosenSize = Self.lastSize[mode.rawValue] ?? ""

    @objc private func sizeChanged() {
        chosenSize = id(size)
        update()
    }

    /// Fills the size menu. `keepOriginal` false: the format stays, so the actual size would change nothing
    private func setSizes(_ items: [(String, String)], keepOriginal: Bool = true) {
        guard let size else { return }
        size.removeAllItems()
        for (id, title) in items {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = id
            item.isEnabled = keepOriginal || !id.isEmpty || items.count == 1
            size.menu?.addItem(item)
        }
        let usable = size.itemArray.filter(\.isEnabled)
        size.select(usable.first { $0.representedObject as? String == chosenSize } ?? usable.first)
    }

    /// The options plus the strip with the window buttons above them
    private var ownSize: NSSize {
        let s = stack.fittingSize
        return NSSize(width: s.width, height: s.height + AppWindow.topInset)
    }

    private func resize() {
        if adopted { onResize?(); return }
        guard let window, window.isVisible else { return }
        stack.layoutSubtreeIfNeeded()
        var f = window.frame
        let content = window.frameRect(forContentRect: NSRect(origin: .zero, size: ownSize))
        f.origin.y += f.height - content.height
        f.size = content.size
        window.setFrame(f, display: true, animate: true)
    }

    /// The action for the converter
    private func action() -> String {
        let m = id(main)
        if m.hasPrefix("pack:") { return "arc.\(m)" }
        func flags(_ pairs: [(String, Bool)]) -> String { pairs.filter { $0.1 }.map { ";\($0.0)=1" }.joined() }
        switch mode {
        case .image:
            if m == "merge" { return "any.merge" }
            if m == "pdf" { return "img.pdf" }
            if m == "mp4" { return "img.mp4" }
            // a smaller step also saves a little harder (lossy formats only, PNG stays exact)
            let smaller = !id(size).isEmpty && Self.lossy.contains(m)
            return "img.custom:fmt=\(m);size=\(id(size))" + flags([("small", smaller), ("strip", on(strip))])
        case .video:
            return "vid.custom:fmt=\(m);size=\(id(size))" + flags([("small", !id(size).isEmpty), ("mute", on(mute))])
        case .audio, .media:
            return m == "compress" ? "mix.compress" : "aud.custom:fmt=\(m)"
        case .pdf:
            if m == "merge" { return "any.merge" }
            if m == "pick" { return "pdf.pick:" + (pages?.stringValue ?? "") }
            return "pdf.\(m)"
        case .document: return "doc.\(m)"
        case .sheet, .slides: return "app.\(m)"
        case .archive: return "arc.\(m)"
        case .pack: return "arc.\(m)"
        case .merge:
            // Word, spreadsheets and presentations are turned into PDF pages first
            let docs = contents.contains { [.document, .sheet, .slides].contains(Kinds.kind($0)) }
            if m == "each" { return "mix.pdf" }
            if m == "compress" { return "mix.compress" }
            return docs ? "mix.mergepdf" : "any.merge"
        case .photosVideos: return "mix.\(m)"
        }
    }

    // MARK: Showing and replying

    /// `offset`: other open windows, so a new window doesn't sit exactly on top of the old one
    func show(offset: Int = 0) {
        window.layoutIfNeeded()
        window.setContentSize(ownSize)
        // centered on the screen with the mouse pointer, slightly above center like macOS dialogs
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let v = screen?.visibleFrame {
            let f = window.frame
            let step = CGFloat(offset % 8) * 24
            window.setFrameOrigin(NSPoint(x: v.midX - f.width / 2 + step, y: v.minY + v.height * 0.62 - f.height / 2 - step))
        }
        // Appear only once Isomer is the active app: otherwise the window first shows up inactive
        // and switches a moment later, which looks jumpy compared to Apple's windows
        NSApp.activate(ignoringOtherApps: true)
        whenActive { [self] in
            Activation.bring(window)
            // no blue focus ring on open; only the page field gets the cursor right away
            window.makeFirstResponder(mode == .pdf && id(main) == "pick" ? pages : nil)
        }
    }

    private func whenActive(_ action: @escaping () -> Void) {
        if NSApp.isActive { return action() }
        var token: NSObjectProtocol?
        var done = false
        let run = {
            guard !done else { return }
            done = true
            if let token { NotificationCenter.default.removeObserver(token) }
            action()
        }
        token = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in run() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { run() }
    }

    func applyLevel() { if !adopted { window.level = Settings.windowLevel } }

    @objc private func okPressed() {
        guard ok.isEnabled, !answered, window.attachedSheet == nil else { return }
        guard Settings.askWhere else { return commit() }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = files[0].deletingLastPathComponent()
        panel.prompt = L("Hier sichern", "Save Here")
        panel.message = L("Wohin sollen die neuen Dateien?", "Where should the new files go?")
        panel.beginSheetModal(for: window) { [weak self] r in
            guard let self, r == .OK, let dir = panel.url else { return }
            self.outputDir = dir
            self.commit()
        }
    }

    private func commit() {
        guard !answered else { return }
        answered = true
        if Settings.rememberChoice { defaults.set(id(main), forKey: "letzte.\(mode.rawValue)") }
        if size?.isEnabled == true { Self.lastSize[mode.rawValue] = id(size) }
        let a = action()
        if !adopted { fadeOut() }
        done(a)
    }

    @objc private func cancelPressed() {
        if adopted { dismiss() } else { fadeOut() }
    }

    /// Cancel from outside, e.g. ⌘U pressed again
    func cancel() {
        guard !answered, window.attachedSheet == nil else { return }
        cancelPressed()
    }

    /// The window currently in front of the user, to find the dialog ⌘U belongs to
    var isKey: Bool { !adopted && window.isKeyWindow }
    /// Already answered or fading out
    var isClosing: Bool { answered || fading }
    func bringToFront() { Activation.bring(window) }

    /// Quick fade instead of vanishing at once; the window is closed when it's gone
    private var fading = false
    private func fadeOut() {
        guard !fading else { return }
        fading = true
        window.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.16
            c.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: { [self] in
            window.close()
            window.alphaValue = 1
        })
    }

    func windowWillClose(_ notification: Notification) {
        guard !answered else { return }
        answered = true
        done(nil)
    }
}

extension ConvertDialog: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { update() }
}

/// File preview with name and a gray line below, as at the top of the "Convert" window
final class FileHeader: NSStackView {
    /// Bytes of a file, or of everything inside a folder
    static func size(of url: URL) -> Int {
        if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
            // apps and other bundles: everything inside them
            var total = 0
            let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
            while let f = e?.nextObject() as? URL { total += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
            return total
        }
        guard Kinds.isFolder(url) else { return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        return Kinds.expand([url]).reduce(0) { $0 + size(of: $1) }
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    var title: String { get { titleLabel.stringValue } set { titleLabel.stringValue = newValue } }
    var subtitle: String { get { subtitleLabel.stringValue } set { subtitleLabel.stringValue = newValue } }

    /// Finished files that can be dragged from here into Finder or another app
    var dragFiles: [URL] = [] { didSet { toolTip = dragFiles.isEmpty ? nil : L("Zum Weitergeben in eine andere App ziehen", "Drag into another app") } }
    private var dragStart: NSPoint?

    override func mouseDown(with event: NSEvent) {
        if dragFiles.isEmpty { return super.mouseDown(with: event) }
        dragStart = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return super.mouseDragged(with: event) }
        let now = event.locationInWindow
        guard hypot(now.x - start.x, now.y - start.y) > 3 else { return }
        dragStart = nil
        let p = convert(now, from: nil)
        let items = dragFiles.prefix(50).enumerated().map { i, url -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let o = CGFloat(min(i, 3)) * 4
            item.setDraggingFrame(NSRect(x: p.x - 16 + o, y: p.y - 16 - o, width: 32, height: 32), contents: NSWorkspace.shared.icon(forFile: url.path))
            return item
        }
        beginDraggingSession(with: Array(items), event: event, source: self)
    }

    init(files: [URL], title: String, subtitle: String) {
        super.init(frame: .zero)
        let icon: NSView = files.count > 1 ? StackIcon(files: files) : {
            let v = NSImageView(image: NSWorkspace.shared.icon(forFile: files[0].path))
            Thumbnail.load(files[0], size: 44) { v.image = $0 }
            v.imageScaling = .scaleProportionallyUpOrDown
            return v
        }()
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true

        titleLabel.stringValue = title
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 300).isActive = true

        subtitleLabel.stringValue = subtitle
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 300).isActive = true

        let texts = NSStackView(views: [titleLabel, subtitleLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        setViews([icon, texts], in: .leading)
        spacing = 12
        alignment = .centerY
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Multiple files: a small fanned stack of up to three previews, like a stack of photos; the count stands in the title
final class StackIcon: NSView {
    private let side: CGFloat = 38
    private var images: [NSImage]
    private let picture = NSImageView()

    init(files: [URL]) {
        let shown = Array(files.prefix(3))
        images = shown.map { NSWorkspace.shared.icon(forFile: $0.path) }
        super.init(frame: NSRect(x: 0, y: 0, width: 48, height: 48))
        picture.frame = bounds
        picture.imageScaling = .scaleNone
        addSubview(picture)
        for (i, url) in shown.enumerated() {
            Thumbnail.load(url, size: side) { [weak self] img in
                self?.images[i] = img
                self?.redraw()
            }
        }
        redraw()
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L("\(files.count) Dateien", "\(files.count) files"))
    }

    /// Back previews first, turned a little to each side around a common point below; the front one is straight
    private func redraw() {
        let angles: [CGFloat] = images.count == 2 ? [0, -8] : [0, 8, -8]
        picture.image = NSImage(size: bounds.size, flipped: false) { [images, side] rect in
            for i in images.indices.reversed() {
                let img = images[i]
                var size = img.size
                let scale = side / max(size.width, size.height, 1)
                size = NSSize(width: size.width * scale, height: size.height * scale)
                NSGraphicsContext.saveGraphicsState()
                let t = NSAffineTransform()
                t.translateX(by: rect.midX, yBy: rect.minY + 2)
                t.rotate(byDegrees: angles[i])
                t.concat()
                img.draw(in: NSRect(x: -size.width / 2, y: (rect.height - 4 - size.height) / 2, width: size.width, height: size.height))
                NSGraphicsContext.restoreGraphicsState()
            }
            return true
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}

extension FileHeader: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

// Reachable with Tab even when "Keyboard navigation" is off in System Settings, so the windows work without a mouse
final class KeyPopUp: NSPopUpButton {
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override var acceptsFirstResponder: Bool { isEnabled }
}

final class KeyButton: NSButton {
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override var acceptsFirstResponder: Bool { isEnabled }
}
