<p align="right">English | <a href="docs/README.de.md">Deutsch</a></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/icon-dark.png">
    <img src="images/icon-light.png" width="128" alt="Isomer icon">
  </picture>
</p>

<h1 align="center">Isomer</h1>

<p align="center">
  Convert files on your Mac with a right-click.<br>
  Over 100 formats, free, without limits, and nothing is uploaded.
</p>

<p align="center">
  <a href="https://github.com/zzuuuiii/Isomer/releases/latest/download/Isomer.dmg"><b>Download Isomer</b></a> (DMG, macOS 15 or later, Apple silicon)
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/window-dark.png">
    <img src="images/window-light.png" width="464" alt="The Convert window with format, size and options">
  </picture>
</p>

Most converters cost money, cap the free version at a few files a day, add a watermark or upload your files to a server. Isomer runs entirely on your Mac and replaces an image, video, audio, PDF and e-book converter and an archiver in one free app.

## How to use it

- **Finder:** right-click files and choose **Convert**, or press <kbd>⌘</kbd><kbd>U</kbd>.
- **App:** drop files into the window, drag a picture out of the browser, or paste with <kbd>⌘</kbd><kbd>V</kbd>.
- **Shortcuts and Spotlight:** Convert Files, Make Files Smaller, Combine into One PDF, Pack into Archive, Protect PDF with Password, Remove PDF Password.
- **Terminal:** the `isomer` command, for scripts and AI agents (see below).

The new file is saved next to the original. Nothing is ever overwritten.

## What it converts

| | From | To |
| --- | --- | --- |
| **Images** | JPEG, PNG, HEIC, WebP, AVIF, TIFF, GIF, RAW, PSD, SVG, EPS and more | JPEG, PNG, HEIC, WebP, AVIF, TIFF, GIF, ICO, PDF |
| **Videos** | MOV, MP4, MKV, AVI, WebM and more | MP4, MOV, MKV, WebM, GIF, or just the audio |
| **Audio** | MP3, M4A, WAV, FLAC, AIFF, OGG and more | MP3, M4A, WAV, FLAC, AIFF, Opus, Apple Lossless, iPhone ringtone |
| **PDF** | | smaller, single pages, chosen pages, rotated, merged, with or without a password, images, Word, e-book |
| **Documents** | Word, Pages, ODT, RTF, HTML, text, Markdown | PDF, Word, ODT, RTF, text, HTML, EPUB, MOBI, FB2 |
| **E-books** | EPUB, MOBI, AZW3, FB2 | PDF, Word, text, EPUB, MOBI, FB2 |
| **Spreadsheets, presentations** | Excel, Numbers, CSV, PowerPoint, Keynote | PDF, Excel, CSV, Numbers, PowerPoint, Keynote, images |
| **Archives** | ZIP, RAR, 7z, TAR, ISO and more | unpacked, ZIP, 7z, TAR, TAR.GZ, TAR.XZ, TAR.BZ2 |

- Images, videos, audio and PDFs can be made smaller, also all at once.
- Photos can lose their location and camera data, videos their sound.
- Mixed files fit together where it makes sense, for example images, PDFs and documents into one PDF.
- Scanned PDFs are read with text recognition. Spreadsheets and presentations need Numbers or Keynote (free on the App Store).

## Installing

1. Download `Isomer.dmg` and drag Isomer into the Applications folder.
2. Open Isomer. Because it is not notarized by Apple, macOS blocks the first launch. Then click “Open Anyway” under System Settings > Privacy & Security.
3. **Convert** now appears in Finder’s right-click menu, under Quick Actions or Services.

If it is missing, turn it on under System Settings > Keyboard > Keyboard Shortcuts > Services > Files and Folders, or log out and back in.

Isomer speaks English and German and follows the system language. It updates itself once a day from GitHub; turn that off in the Isomer menu.

## Terminal

```sh
sudo mkdir -p /usr/local/bin && sudo ln -sf /Applications/Isomer.app/Contents/Resources/isomer /usr/local/bin/isomer
isomer formats clip.mov     # what the file can become
isomer convert mp4 clip.mov
```

## Privacy

Isomer converts everything on your Mac, works offline and has no account. It only goes online to check GitHub for updates, or to fetch a picture you drag out of the browser.

## License

GPL-3.0. Isomer bundles [FFmpeg](https://ffmpeg.org) (GPL), [Ghostscript](https://ghostscript.com) (AGPL), [pngquant](https://pngquant.org) (GPL) and [libwebp](https://chromium.googlesource.com/webm/libwebp) (BSD). Their license texts are in the app under `Contents/Resources/Licenses`, their source code is attached to every release as `Isomer-Source.zip`.

To build it yourself, run `./build.sh` (needs Xcode and Homebrew with `ffmpeg`, `ghostscript`, `pngquant` and `webp`).
