# Divisio Textus

A macOS app for scanned books. A scan often puts two book pages on each PDF
page, tilted, with scanner background around them. Divisio Textus turns that
PDF into one with one book page per PDF page, cropped, straightened, in reading
order, and searchable.

**Public beta (0.9).** Download the app from
[Releases](https://github.com/johnhboyer-sys/divisio-textus/releases). If
something goes wrong (a crash, a crop that cuts text, a page split in the wrong
place), [open an issue](https://github.com/johnhboyer-sys/divisio-textus/issues).
Say which Mac and macOS version you use and, if you can, which book or scan.

## Requirements

- macOS 14 or later, on Apple Silicon or Intel. I have tested it only on
  macOS 27. Reports from macOS 14, 15 and 26 are welcome.
- To build it: a Swift 6 toolchain. Command Line Tools is enough.

## Open the app

Download the zip from Releases, unzip it, drag **Divisio Textus** to
Applications, and open it.

If you got an unsigned test copy, macOS blocks it the first time. Open
**System Settings > Privacy & Security**, scroll down, and click **Open
Anyway** beside the Divisio Textus message.

## What it does

- Opens a PDF and finds each page's type: spread, single page, or skip.
- Finds the split between the two pages of a spread, and the crop of each page.
- **Crop to** Whole page (the default) keeps the sheet with its margins and
  leaves out the scanner background. Text block crops close around the print.
  Whole page gives the book one page size; you can type the real size.
- Straightens each page, or each side of a spread, on its own.
- Lets you fix any of this by hand: drag the split and the crop boxes, set the
  angle, trim the scan to the book, and use **Erase** to blank a stamp or mark.
- Shows the book in three views: **Page** (⌘1), **Stack** (⌘2) and **Grid**
  (⌘3, under the **Go** menu). Stack lays all left-hand pages on top of each
  other, then right-hand and single pages, and flags crops that differ in
  size. Grid shows every page with its split and crops.
- Saves your edits and restores them when you reopen the same PDF. The
  export options persist between launches.
- Exports a PDF from the **Export** view (⌘E; ⌘. cancels). Options:
  - **Color**: Color, Grayscale, or Black and white.
  - **Remove shadows**: cleans the paper up to the fold.
  - **Flatten pages**: straightens lines of print that curve into the binding.
  - **Searchable text (OCR)**, with a reading order of left-to-right or
    right-to-left.
  - Each page keeps its scan's resolution (150 to 600 DPI), or you set one.
- Black and white pages are stored as lossless JBIG2 or Group 4. The app never
  uses JBIG2 symbol matching, which can swap letters.
- Reads text with Apple Vision. For languages Vision can't read, such as Greek,
  choose the optional Tesseract reader. The app bundles Tesseract with English
  and Greek. Other language packs download when you tick them.
- Replaces any text the PDF already had, since each page is a new image.

Everything runs on your Mac. The app sends no documents or usage data. Its only
network use is downloading a Tesseract language pack from GitHub when you tick
one that you don't have.

## Build

```sh
swift run
```

The first build takes about 45 seconds. If the project sits in an iCloud
folder, macOS may offload build files and stall the build. Add
`--scratch-path ~/Library/Caches/divisio-textus-build` to build elsewhere. Use
**Open PDF** with `sample-book.pdf` (a synthetic scan: one cover and five
spreads) to try it.

`swift run` has no bundled Tesseract. The app uses one from Homebrew if
installed. `Tools/make_app.sh` builds the universal `.app`, with Tesseract
(built by `Tools/build_tesseract.sh`, which needs cmake). It signs the app with
a Developer ID if the keychain has one, and `NOTARIZE=1` also notarizes it.

## Test

```sh
swift test -c release -Xswiftc -enable-testing
```

Use a release build: the image analysis is pixel loops, which a debug build runs
many times slower. Test PDFs are generated on the fly, and saved edits go to a
temporary folder.

## Project layout

| Path | Role |
|------|------|
| `Sources/PDFCropper/Models/` | Page, crop and document state (`AppModel`, `BookPage`, `PageStack`) |
| `Sources/PDFCropper/Services/` | Page analysis, straightening, shadow removal, flattening, rendering, OCR (Vision and Tesseract), export, JBIG2 and Group 4 |
| `Sources/PDFCropper/Views/` | Thumbnail rail, Page, Stack, Grid and Export views, inspector |
| `Tools/` | App packaging, Tesseract build, sample generator |
| `Tests/PDFCropperTests/` | Test suite (Swift Testing) |
