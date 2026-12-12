<p align="right"><a href="../README.md">English</a> | Deutsch</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="../images/icon-dark.png">
    <img src="../images/icon-light.png" width="128" alt="Isomer-Symbol">
  </picture>
</p>

<h1 align="center">Isomer</h1>

<p align="center">
  Dateien auf dem Mac per Rechtsklick umwandeln.<br>
  Über 100 Formate, kostenlos, ohne Limits, und nichts wird hochgeladen.
</p>

<p align="center">
  <a href="https://github.com/zzuuuiii/Isomer/releases/latest/download/Isomer.dmg"><b>Isomer laden</b></a> (DMG, macOS 15 oder neuer, Apple-Chip)
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="../images/de/window-dark.png">
    <img src="../images/de/window-light.png" width="464" alt="Das Fenster „Umwandeln“ mit Format, Größe und Optionen">
  </picture>
</p>

Die meisten Konverter kosten Geld, erlauben gratis nur ein paar Dateien am Tag, setzen ein Wasserzeichen oder laden die Dateien auf einen Server. Isomer läuft komplett auf dem Mac und ersetzt Bild-, Video-, Audio-, PDF- und E-Book-Konverter und Packprogramm in einer kostenlosen App.

## So geht es

- **Finder:** Rechtsklick auf Dateien und **Umwandeln** wählen, oder <kbd>⌘</kbd><kbd>U</kbd> drücken.
- **App:** Dateien ins Fenster ziehen, ein Bild aus dem Browser hineinziehen oder mit <kbd>⌘</kbd><kbd>V</kbd> einsetzen.
- **Kurzbefehle und Spotlight:** Dateien umwandeln, Dateien verkleinern, Zu einer PDF zusammenfügen, In Archiv packen, PDF mit Passwort schützen, PDF-Passwort entfernen.
- **Terminal:** der Befehl `isomer`, für Skripte und KI-Agenten (siehe unten).

Die neue Datei liegt neben dem Original. Es wird nie etwas überschrieben.

## Was es umwandelt

| | Von | Nach |
| --- | --- | --- |
| **Bilder** | JPEG, PNG, HEIC, WebP, AVIF, TIFF, GIF, RAW, PSD, SVG, EPS und weitere | JPEG, PNG, HEIC, WebP, AVIF, TIFF, GIF, ICO, PDF |
| **Videos** | MOV, MP4, MKV, AVI, WebM und weitere | MP4, MOV, MKV, WebM, GIF oder nur der Ton |
| **Audio** | MP3, M4A, WAV, FLAC, AIFF, OGG und weitere | MP3, M4A, WAV, FLAC, AIFF, Opus, Apple Lossless, iPhone-Klingelton |
| **PDF** | | kleiner, einzelne Seiten, ausgewählte Seiten, gedreht, zusammengefügt, mit oder ohne Passwort, Bilder, Word, E-Book |
| **Dokumente** | Word, Pages, ODT, RTF, HTML, Text, Markdown | PDF, Word, ODT, RTF, Text, HTML, EPUB, MOBI, FB2 |
| **E-Books** | EPUB, MOBI, AZW3, FB2 | PDF, Word, Text, EPUB, MOBI, FB2 |
| **Tabellen, Präsentationen** | Excel, Numbers, CSV, PowerPoint, Keynote | PDF, Excel, CSV, Numbers, PowerPoint, Keynote, Bilder |
| **Archive** | ZIP, RAR, 7z, TAR, ISO und weitere | entpackt, ZIP, 7z, TAR, TAR.GZ, TAR.XZ, TAR.BZ2 |

- Bilder, Videos, Audio und PDFs lassen sich verkleinern, auch alle auf einmal.
- Bei Fotos lassen sich Ort und Kameradaten entfernen, bei Videos der Ton.
- Verschiedene Dateien passen zusammen, wo es Sinn ergibt, etwa Bilder, PDFs und Dokumente zu einer PDF.
- Gescannte PDFs werden mit Texterkennung gelesen. Tabellen und Präsentationen brauchen Numbers oder Keynote (kostenlos im App Store).

## Installieren

1. `Isomer.dmg` laden und Isomer in den Ordner „Programme“ ziehen.
2. Isomer öffnen. Weil Isomer nicht von Apple beglaubigt ist, blockiert macOS den ersten Start. Dann unter Systemeinstellungen > Datenschutz & Sicherheit auf „Dennoch öffnen“ klicken.
3. **Umwandeln** steht jetzt im Rechtsklick-Menü des Finders, unter Schnellaktionen oder Dienste.

Fehlt es, unter Systemeinstellungen > Tastatur > Tastaturkurzbefehle > Dienste > Dateien und Ordner einschalten oder einmal ab- und wieder anmelden.

Isomer gibt es auf Deutsch und Englisch, die Sprache folgt dem System. Es aktualisiert sich einmal am Tag über GitHub; abschalten lässt sich das im Isomer-Menü.

## Terminal

```sh
sudo mkdir -p /usr/local/bin && sudo ln -sf /Applications/Isomer.app/Contents/Resources/isomer /usr/local/bin/isomer
isomer formats clip.mov     # was aus der Datei werden kann
isomer convert mp4 clip.mov
```

## Datenschutz

Isomer wandelt alles auf dem Mac um, geht auch offline und hat kein Konto. Online geht es nur für die Update-Prüfung bei GitHub oder um ein Bild zu laden, das du aus dem Browser hineinziehst.

## Lizenz

GPL-3.0. Isomer enthält [FFmpeg](https://ffmpeg.org) (GPL), [Ghostscript](https://ghostscript.com) (AGPL), [pngquant](https://pngquant.org) (GPL) und [libwebp](https://chromium.googlesource.com/webm/libwebp) (BSD). Deren Lizenztexte liegen in der App unter `Contents/Resources/Licenses`, ihr Quellcode hängt als `Isomer-Source.zip` an jeder Version.

Selbst bauen: `./build.sh` (braucht Xcode und Homebrew mit `ffmpeg`, `ghostscript`, `pngquant` und `webp`).
