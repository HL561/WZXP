# Windows version compatibility matrix & OOXML structural details

This is the L3 reference for the `office-docs` skill. Read it when you hit a
version-specific problem or need to hand-edit XML.

---

## 1. What works on each Windows version

Determine the version from the registry, not from an API:

```
HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion
  CurrentBuild   → 2600=XP  6000/6002=Vista  7600/7601=Win7  9200=Win8
                   9600=Win8.1  10240~19045=Win10  ≥22000=Win11
  ProductName    → the display name (on Win11 it still says "Windows 10 Pro", so only CurrentBuild is reliable)
```

`GetVersionEx` / `sys.getwindowsversion()` misreport as 6.2 from Win8.1 onward when no manifest
declares a supported OS. `probe_windows.py` already overrides the API result with the registry value.

| Version | Python ceiling | PowerShell | cscript | Practically viable paths |
|---|---|---|---|---|
| XP / 2003 | **3.4.4 (32-bit only)**; 2.7 is more common | none (2.0 can be installed separately, and XP is supported only up to 2.0) | **present** | A (via `com_office.vbs`) + C |
| Vista / 2008 | 3.8.x | 2.0 | present | A + B + C |
| 7 / 2008 R2 | 3.8.x | 2.0 (5.1 installable) | present | A + B + C |
| 8 / 2012 | 3.12+ | 4.0 | present | A + B + C |
| 8.1 | 3.12+ | 4.0 | present | A + B + C |
| 10 / 11 | latest | 5.1 / 5.1 | present | A + B + C, everything available |

Key points:

- **XP has no PowerShell** (unless the user installed 2.0 themselves), so any .ps1 approach fails outright on XP. `com_office.vbs` is written in VBScript precisely for this — cscript has shipped since Win98.
- XP supports only **TLS 1.0** while pypi has required TLS 1.2 for a long time, so `pip install` is essentially guaranteed to fail. The old pip's CA certificates have also expired, so even a successful connection yields a certificate error. **Do not try to install libraries on XP** — go straight to path A (when Office is present) or path C.
- Python 3.4.4 is the last release supporting XP, and it has a 32-bit installer only.
- When 32-bit Python runs on 64-bit Windows, COM gets the 32-bit Office (the HKCR registry view is redirected). Reading/writing an xlsx larger than 2 GB will fail; in that case switch to 64-bit Python or handle it through Excel COM.

### Python 2.6 / 2.7 compatibility notes (all handled in the bundled scripts)

| Difference | Handling |
|---|---|
| `print` is a statement | `from __future__ import print_function` |
| `zipfile.BadZipFile` is spelled differently | `getattr(zipfile,"BadZipFile",None) or zipfile.BadZipfile` |
| `open()` takes no `encoding`/`newline` | use `codecs.open(path,"w","utf-8-sig")` |
| no `shutil.which` | walk `PATH` manually to find the executable |
| no `argparse` (2.6) | parse `sys.argv` yourself |
| no `datetime.timezone` | `try: datetime.timezone.utc  except AttributeError: utcnow()` |
| `sys.stdout.reconfigure` does not exist | call `GetConsoleOutputCP()` and manually `encode(enc,"replace")` when writing to `stdout` |
| str/unicode are separate types | `decode` to unicode before output, then `encode(...,"replace")` in the console encoding |

`datetime.datetime.utcnow()` emits a deprecation warning on Python 3.12+ but still works on 3.13.

---

## 2. OOXML package structure (consult when hand-editing XML)

All three file types are XML wrapped in a ZIP. The minimal openable set:

### .docx

```
[Content_Types].xml
_rels/.rels                     → rId1 points at word/document.xml
word/document.xml
word/styles.xml                 ← without it Word may offer to repair the file
word/_rels/document.xml.rels    → points at styles.xml
docProps/core.xml               (optional but recommended)
```

`document.xml` structure: `<w:document><w:body>` + a number of `<w:p>` / `<w:tbl>` + one closing `<w:sectPr>`.

- Inside a paragraph `<w:p>`, text lives in `<w:r><w:t>`; `<w:t>` needs `xml:space="preserve"` to keep leading/trailing spaces
- A line break is `<w:br/>`, a tab is `<w:tab/>`, a page break is `<w:br w:type="page"/>`
- Styling goes through `<w:pPr><w:pStyle w:val="Heading1"/></w:pPr>`, with the style defined in `styles.xml`
- **A `<w:p/>` must follow every table `<w:tbl>`**, otherwise Word reports the file as corrupt
- Chinese text needs `w:eastAsia` set (`<w:rFonts w:ascii="Calibri" w:eastAsia="宋体"/>`) — note that 宋体 is SimSun's actual localized font name and must stay verbatim in the XML. Setting only `w:ascii` makes Chinese fall back to the default font
- XML 1.0 forbids most control characters (everything in `\x00`-`\x1f` except `\t\n\r`); text exported from a database often contains them, and Word refuses to open the file until they are stripped

### .xlsx

```
[Content_Types].xml
_rels/.rels                     → xl/workbook.xml
xl/workbook.xml                 ← <sheets><sheet name=".." sheetId="1" r:id="rId1"/>
xl/_rels/workbook.xml.rels      → worksheets/sheet1.xml, styles.xml, sharedStrings.xml
xl/worksheets/sheet1.xml
xl/styles.xml
xl/sharedStrings.xml
```

`sheet1.xml` structure: the child elements under `<worksheet>` have a **strict order** — get it
wrong and Excel reports a repair: `dimension` → `sheetViews` → `sheetFormatPr` → `cols` → `sheetData`.

- **Frozen panes are a child element, not an attribute**:
  `<sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView>`
  Writing `<sheetView xSplit="0" ySplit="1" .../>` makes openpyxl raise `TypeError` immediately.
- Cell type `t`: `s` = shared-string index, `inlineStr` = inline, `str` = formula string result, `e` = error, `b` = boolean; omitting `t` means numeric.
- Deduplicating shared strings greatly reduces size; an `<si>` may contain several `<t>` runs (rich text), which must be concatenated when reading.
- There is no dedicated date type — dates are stored as a **serial number + style**. The serial is the number of days since 1899-12-31, and Excel has the 1900-02-29 leap-year bug (for serials > 60 the real date is one day earlier, so add a day when writing).
- To tell whether a cell is a date: the N in `<c s="N">` indexes the Nth `<xf>` under `<cellXfs>` in `styles.xml`; take its `numFmtId`. 14–22, 27, 30, 36, 45–47, 50 and 57 are built-in date formats; for custom ones check `<numFmts>` for `y m d h s` placeholders in the `formatCode` (strip the literals inside `"..."` and anything in `[...]` first, otherwise something like `[Red]` gives a false positive).
- Text with leading zeros (order number `007`, a postal code) must not be written as a number, or the zeros are lost.

### .pptx

```
[Content_Types].xml
_rels/.rels                     → ppt/presentation.xml
ppt/presentation.xml            ← sldMasterIdLst, sldIdLst, sldSz, notesMasterIdLst
ppt/_rels/presentation.xml.rels
ppt/slideMasters/slideMaster1.xml + _rels/
ppt/slideLayouts/slideLayout1.xml + _rels/
ppt/theme/theme1.xml
ppt/slides/slideN.xml + _rels/
ppt/presProps.xml               ← the root element is <p:presentationPr>, not presentationPrs
ppt/viewProps.xml
ppt/tableStyles.xml
```

With notes pages you additionally need:

```
ppt/notesMasters/notesMaster1.xml + _rels/ → theme2.xml
ppt/theme/theme2.xml                       ← must be separate! Sharing theme1 with slideMaster gets rejected by PowerPoint
ppt/notesSlides/notesSlideN.xml + _rels/   → pointing at slides/slideN.xml and notesMasters/notesMaster1.xml
```

- **Slide order is defined by `<p:sldIdLst>` in `presentation.xml` plus `ppt/_rels/presentation.xml.rels`** — do not sort by file name `slide1.xml, slide2.xml` (numbering goes wrong after inserting slides by hand).
- A `notesSlide` needs two placeholders: `<p:ph type="sldImg"/>` and a text box carrying `<p:ph type="body" idx="1"/>`; without them python-pptx's `notes_text_frame` is `None`.
- The size unit is EMU (914400 EMU = 1 inch). 4:3 = 9144000×6858000, 16:9 = 12192000×6858000.
- Bullets: `<a:buChar char="•"/>` together with `<a:buFont typeface="Arial"/>`; use `<a:buNone/>` for no bullet.
- `theme1.xml` must contain a complete `clrScheme` + `fontScheme` + `fmtScheme` (with at least 3 entries each in `fillStyleLst` / `lnStyleLst` / `effectStyleLst` / `bgFillStyleLst`); missing entries cause shapes referencing theme colours not to render.

---

## 3. COM constants quick reference

### Word `SaveAs2(FileFormat=)`

| Value | Format |
|---|---|
| 0 | wdFormatDocument97 (.doc) |
| 12 | wdFormatXMLDocument (.docx) |
| 17 | wdFormatPDF |
| 2 | wdFormatText (**ANSI/GBK encoding**) |
| 7 | wdFormatEncodedText (with `TextEncoding=65001` for UTF-8) |
| 8 | wdFormatHTML |
| 6 | wdFormatRTF |

### Excel `SaveAs(FileFormat=)`

| Value | Format |
|---|---|
| 51 | xlOpenXMLWorkbook (.xlsx) |
| 56 | xlExcel8 (.xls) |
| 6 | xlCSV (**exports only the active sheet**) |
| -4158 | xlTextWindows (tab separated) |

For PDF use `Workbook.ExportAsFixedFormat(0, path)` — the first argument 0 = xlTypePDF.

### PowerPoint `SaveAs(ppSaveAsFileType=)`

| Value | Format |
|---|---|
| 24 | ppSaveAsOpenXMLPresentation (.pptx) |
| 1 | ppSaveAsPresentation (.ppt) |
| 32 | ppSaveAsPDF |

### ProgIDs (including WPS-compatible interfaces)

| Application | Microsoft | WPS |
|---|---|---|
| Word | `Word.Application` | `KWPS.Application`, `wps.Application` |
| Excel | `Excel.Application` | `KET.Application`, `et.Application` |
| PowerPoint | `PowerPoint.Application` | `KWPP.Application` |

To see which are registered on the machine you are running on:

```bat
reg query "HKLM\SOFTWARE\Classes\Word.Application\CurVer"
reg query "HKLM\SOFTWARE\Classes\Excel.Application\CurVer"
reg query "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\WINWORD.EXE"
```

32-bit Office on a 64-bit system registers under `HKLM\SOFTWARE\Wow6432Node\Classes`, but `HKCR`
redirects automatically, so querying `HKCR` is the least effort.

### COM calling essentials

- **Paths must be absolute**, and do not use 8.3 short names (`C:\PROGRA~1\...`)
- Word: `app.Visible = False`, `app.DisplayAlerts = 0` (a number, not False)
- Excel: `app.Visible = False`, `app.DisplayAlerts = False` (a boolean)
- PowerPoint: there is **no** `Visible = False`; older versions throw when it is set. Use `Presentations.Open(path, ReadOnly=True, Untitled=False, WithWindow=False)`
- Pass `ReadOnly=True` when opening, so a file already in use does not fail outright
- Pair every `Open` with `Close(False)` / `Quit()`, including on the error path (`On Error Resume Next` + a fallback Quit)
- For PDF conversion: Office 2007 needs SP2 or the separate SaveAsPDF add-in; it is built in from 2010 onward

### Cleaning up zombie Office processes

A COM error exit often leaves background processes behind:

```bat
tasklist | findstr /i "winword excel powerpnt wps"
taskkill /f /im winword.exe
taskkill /f /im excel.exe
```

---

## 4. CSV / encoding

| Scenario | Encoding |
|---|---|
| A CSV meant to be double-clicked open in Excel | `utf-8-sig` (with BOM). Without a BOM all Chinese turns to mojibake |
| A CSV meant to be read by a program | plain `utf-8` |
| Word's `wdFormatText` export | **ANSI/GBK**, not UTF-8 |
| Reading a CSV of unknown origin | try `utf-8-sig` → `utf-8` → `mbcs`/`cp936` → `latin-1` in order |

When the console code page is 936 (GBK), Python's `sys.stdout.encoding` is `gbk`, and printing an
emoji or certain Chinese characters raises `UnicodeEncodeError`. The bundled scripts call
`GetConsoleOutputCP()` and then `encode(enc, "replace")` to write the byte stream directly, which
never throws.

Running `type` on a UTF-8 file in cmd shows mojibake (a GBK console decoding UTF-8) — **the file
itself is correct**; do not be misled into "fixing" it. To view the contents use the `read_file`
tool or `python -c "print(open(p,encoding='utf-8').read())"`.

---

## 5. Long paths (>260 characters)

The traditional Windows MAX_PATH is 260. Win10 1607+ has `LongPathsEnabled`
(`HKLM\SYSTEM\CurrentControlSet\Control\FileSystem`), but **Office itself does not support long
paths**, so COM still fails on long-path files even with the system switch on.

- Python reads/writes: prefixing the path with `\\?\` (`"\\\\?\\" + abspath`) bypasses the limit
- Office COM: the only option is to move the file to a short path, process it, and move it back
- `probe_windows.py` reports the state of this switch

---

## 6. What the library-free fallback can and cannot do

`write_office.py` generates OOXML with the pure standard library. Its boundaries:

**Can do**: heading levels, paragraphs, bullets, tables (with borders / header shading), page breaks, landscape and portrait pages, multiple worksheets, real numeric values, real dates, a frozen top row, automatic column widths, slide title + body + notes, 4:3/16:9.

**Cannot do**: images, charts, headers and footers, a table of contents, footnotes, merged cells, custom cell borders, animations, master placeholder reuse, custom theme colours.

If you need those, install a library, or use COM to let the local Office generate them (highest
fidelity, but Office/WPS must be installed). **Do not** try to assemble these complex structures
by splicing XML fragments — the result looks fine in a hex view while Word still says it needs
repairing.
