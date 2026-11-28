---
name: office-docs
description: Windows only (XP / Vista / 7 / 8 / 8.1 / 10 / 11) — read, write and convert Microsoft Office files: Word .doc .docx, Excel .xls .xlsx, PowerPoint .ppt .pptx. Extract text and tables, export CSV/PDF, generate new documents, convert between legacy binary formats, and drive the COM interfaces of the locally installed Office or WPS. Triggers: read this Word file, extract the Excel table, convert to CSV, build a spreadsheet, summarize this PPT, docx to pdf, doc to docx, generate report material, Office will not open it, 读一下这个 Word、把 Excel 表格提取出来、转成 CSV、做个表格、总结这份 PPT、docx 转 pdf、doc 转 docx、生成汇报材料、Office 打不开.
emoji: 📄
os: windows
---

# Office Documents (Windows: XP ~ Win11)

Read, extract, generate and convert `.docx` / `.xlsx` / `.pptx` on Windows, plus the
legacy binary `.doc` / `.xls` / `.ppt`. Every command and script here was actually
executed and verified against real Microsoft Office, not copied from documentation.
Nothing is pinned to one machine: the scripts probe the Windows version, the Python
version, the installed libraries and the registered Office/WPS COM components at
runtime, so the same skill works from Windows XP (Python 2.7 / 3.4.4, COM via
`com_office.vbs`) up to Windows 11.

Three paths, strongest dependency first:

| Path | Requires | What it can do |
|---|---|---|
| **A · COM** | Office or WPS installed locally | legacy format conversion, PDF export, highest fidelity |
| **B · third-party libs** | openpyxl / python-docx / python-pptx | read/write the new formats with styling |
| **C · standard library only** | just Python | read any OOXML, generate openable new files, convert to CSV |

**Path C always works**, and the bundled `scripts/write_office.py` produces files
verified to open in real Word / Excel / PowerPoint — so "cannot install libraries"
does not mean "cannot produce Office files".

Not applicable to PDF (see the `pdf` skill).

## Environment assumptions (read before you act)

| Item | How to determine it |
|---|---|
| Windows version | **Do not use `GetVersionEx`**: it is affected by the process manifest and lies on Win10, reporting 6.2. Read `CurrentBuild` from the registry key `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` (≥22000 is Win11, ≥10240 is Win10). `scripts/probe_windows.py` already does this |
| Python | Called `python` on Windows, not `python3`; fall back to `py -3`. XP can run at most **Python 3.4.4 (32-bit)**; 2.7 is more common there |
| shell tool | It is `cmd.exe /c`: chain with `&`, redirect with `>`, pipe with `\|`. Bash's `$()` and single quotes are not supported |
| Relative paths | Based on the session working directory. **Paths passed to COM must be absolute**, otherwise Office writes the result to its own default folder and it looks like "nothing was generated" |
| Path style | Do not hardcode the absolute path of the skill directory (like `C:\Users\...\skills\...`) — it breaks on another machine. The skill directory differs per machine; use the path echoed by `use_skill` in the session |

## Step 0 — Probe, do not guess

```bat
python "<SKILL_DIR>\scripts\probe_windows.py"
python "<SKILL_DIR>\scripts\probe_windows.py" --json
```

One run reports the Windows version / Python version / installed libraries /
the Office and WPS COM components registered in the registry / the LibreOffice
path, and ends with a recommendation of which path to take. It is read-only and
starts no Office process.

Choose a path from the recommendation:

- **`Path A available`** → conversion tasks (legacy formats, PDF) go through COM; reading/writing can use A or B
- **Only B/C** → reading and writing are fine, but **legacy .doc/.xls/.ppt cannot be converted** — tell the user plainly
- **XP + Python 2.7** → only A (via `com_office.vbs`, since cscript is built in) and C. `pip install` will most likely fail to reach pypi (XP supports only TLS 1.0, and the old pip's certificates have expired)

### Installing libraries (only if needed and the OS is new enough)

```bat
python -m pip install python-docx openpyxl python-pptx
python -m pip install python-docx openpyxl python-pptx -i https://pypi.tuna.tsinghua.edu.cn/simple
```

Direct pypi access is slow or times out on machines in China; use the Tsinghua mirror.
**Mind the version ceilings**: Python 2.6 → `openpyxl==2.4.1`;
2.7 / 3.4 → `openpyxl==2.6.4`, `python-docx==0.8.11`, `python-pptx==0.6.21`.
Current releases of these libraries dropped Python 2, so a failed install is a
version problem, not a network problem.

Install `pywin32` (the Python side of path A) per Python version: 3.5+ uses
`pip install pywin32`; for 2.7 you need the matching `.exe` installer.
**COM works without pywin32** — call `com_office.vbs` directly.

## Reading — one command (path C, zero dependencies)

```bat
python "<SKILL_DIR>\scripts\read_office.py" detect  report.docx
python "<SKILL_DIR>\scripts\read_office.py" auto    report.docx
python "<SKILL_DIR>\scripts\read_office.py" docx    report.docx --tables
python "<SKILL_DIR>\scripts\read_office.py" xlsx    ledger.xlsx --list
python "<SKILL_DIR>\scripts\read_office.py" xlsx    ledger.xlsx --sheet "Feb" --csv out.csv
python "<SKILL_DIR>\scripts\read_office.py" xlsx    ledger.xlsx --all --json
python "<SKILL_DIR>\scripts\read_office.py" pptx    briefing.pptx --notes
python "<SKILL_DIR>\scripts\read_office.py" outline report.docx
```

- `detect` inspects the file header instead of trusting the extension — plenty of `.docx` files are really legacy `.doc`, and vice versa
- `auto` dispatches on the real type; on OLE2 it tells you directly "do not unzip, go convert it"
- `outline` produces a summary (heading levels / row counts per table / title per page). **Use it first on large files** rather than pouring the content into the conversation
- Files written by `--csv` carry a BOM (`utf-8-sig`), so Excel opens Chinese correctly on double-click. Viewing them with `type` in the console shows mojibake — that is a GBK console decoding UTF-8, the file itself is correct
- `--json` gives structured data for downstream processing
- xlsx is read **in a streaming fashion** (`iterparse` + `clear()`): a 50k-row / 1.3 MB sheet takes a couple of seconds on a modest machine without blowing up memory

Dates are restored to `YYYY-MM-DD` automatically (by reading `numFmtId` from
`styles.xml`, including custom formats); pass `--no-dates` to disable this.
Shared strings, rich text with multiple `<t>` runs, and `inlineStr` are all handled.

## Generating new documents — path C (no libraries needed)

```bat
:: Word: content arguments are written in the order given and may repeat
python "<SKILL_DIR>\scripts\write_office.py" docx report.docx ^
  --title "Quarterly report" --heading1 "1. Overall results" ^
  --para "Revenue 1,234,567 CNY, up 18% year on year." ^
  --table data.csv --heading2 "Notes" --para="text containing & < >"

:: Excel: --sheet switches the target sheet, --csv may repeat (reading the same sheet multiple times)
python "<SKILL_DIR>\scripts\write_office.py" xlsx ledger.xlsx ^
  --sheet "Sales" --csv data.csv ^
  --sheet "Manual" --rows "Name,Score" --rows "Alice,95" --dates

:: PowerPoint: --md turns a Markdown outline straight into slides
python "<SKILL_DIR>\scripts\write_office.py" pptx briefing.pptx --16:9 --md outline.md
python "<SKILL_DIR>\scripts\write_office.py" pptx briefing.pptx --slide "Title" --bullet "Point" ^
  --subbullet "Sub-item" --notes "Note"
```

`--dry-run` lists the parts that would be written without touching the disk — use it
to confirm the arguments first. When a value starts with `--`, pass it as `--para="--xx"`.

The output has been triple-verified: **opened in real Microsoft Office and
successfully exported to PDF**, plus openpyxl and python-pptx. Numbers and dates are stored as
real numeric/date values (so Excel can compute on them), leading-zero text (`007`)
stays text, and non-ASCII sheet names, `&`/`<`/`>` escaping and frozen top rows are
all handled.

**Use the libraries when you can** (`python-docx` / `openpyxl` / `python-pptx`) —
styling, merged cells and charts are only done well by them. Path C is the fallback
for when libraries cannot be installed: it guarantees structure and text only, not
complex layout.

## Legacy formats and conversion — path A (COM)

`.doc` / `.xls` / `.ppt` are OLE2 compound documents — **not ZIP, do not unzip them**.
With Office or WPS present:

```bat
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" info
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" convert old.doc new.docx
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" convert new.docx old.doc
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" pdf     report.docx
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" pdf     ledger.xlsx outputdir
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" text    old.doc
cscript //nologo "<SKILL_DIR>\scripts\com_office.vbs" csv     old.xls
```

`info` lists the actually available Word/Excel/PowerPoint and their versions (it also
handles WPS' `KWPS` / `KET` / `KWPP` interfaces). Supports doc↔docx, xls↔xlsx,
ppt↔pptx, all three → pdf, and doc→txt/html/rtf.

Use `cscript //nologo` rather than `wscript`, otherwise there is no console output.
This script is **UTF-16 LE + BOM + CRLF** (291 lines, 290 CRLF, 0 bare LF — verified by
decoding and counting line endings on the *string*, never by counting `\r\n` on the raw
UTF-16 *bytes*, which cannot match). Keep all three properties after editing: cscript
requires that encoding for non-ASCII text, and a naive `split("\n")` / `"\n".join()`
round-trip silently converts CRLF to LF. Normalise with
`s.replace("\r\n", "\n").replace("\n", "\r\n")` before writing back.

Python side (more flexible with pywin32 — you can walk cells and change styles):

```python
import win32com.client as w
app = w.Dispatch("Word.Application")     # or "KWPS.Application"
app.Visible = False
app.DisplayAlerts = 0
doc = app.Documents.Open(r"C:\abs\path\in.docx")   # must be an absolute path
doc.SaveAs2(r"C:\abs\path\out.pdf", 17)            # 17 = wdFormatPDF
doc.Close(False)
app.Quit()
```

Excel uses `Workbooks.Open` + `SaveAs(path, 51)` (51 = xlOpenXMLWorkbook), and
`ExportAsFixedFormat(0, path)` for PDF; PowerPoint uses
`Presentations.Open(path, True, False, False)` + `SaveAs(path, 32)`.

**Always `Quit()` when done**, otherwise you leave a pile of WINWORD.EXE / EXCEL.EXE
processes eating memory. When a COM call fails, first check for zombie processes with
`tasklist | findstr /i winword` and clear them with `taskkill /f /im winword.exe`.

LibreOffice works too if installed:
`soffice --headless --convert-to pdf --outdir dir file`. It is about 500 MB —
**do not install it just to convert one format**; ask the user first.

## Common pitfalls (all hit for real, not hypothetical)

| Symptom | Cause | Fix |
|---|---|---|
| `Presentations.Open` fails and `Err.Description` is empty | the pptx structure is not spec-conformant, and PowerPoint gives no detail | compare part by part against a file that does open. `notesMaster` must have **its own separate** `theme2.xml`; sharing `theme1` with `slideMaster` gets rejected |
| openpyxl reading a self-generated xlsx raises `SheetView.__init__() got an unexpected keyword argument 'xSplit'` | frozen panes were written as attributes of `<sheetView>` | `<pane ySplit="1" topLeftCell="A2" state="frozen"/>` must be a **child element** of `<sheetView>` |
| Word says the generated file needs repair | missing XML parts, or a table followed directly by `</w:body>` | you need at least `[Content_Types].xml`, `_rels/.rels`, `word/_rels/document.xml.rels`, `word/styles.xml`; put a `<w:p/>` after `<w:tbl>` |
| Notes text cannot be read from the generated pptx | `notesSlide` lacks placeholders | you need an `sldImg` placeholder plus a text box carrying `<p:ph type="body" idx="1"/>`, and `presentation.xml` must contain `notesMasterIdLst` |
| COM conversion "succeeded but produced no file" | the target was given as a relative path | always `os.path.abspath` / `GetAbsolutePathName`. Note the target file does not exist yet, so **you cannot check `FileExists` first to decide whether to make it absolute** |
| Setting `Visible=False` on PowerPoint COM errors out | PowerPoint does not support that property (unlike Word/Excel) | use `Presentations.Open(path, True, False, False)` — the last argument is `WithWindow=False` |
| `[ERROR] cannot open xxx: file in use` | the file is currently open in Excel/Word/WPS (Windows exclusive lock) | have the user close that window, or `copy /y src dst` first and work on the copy |
| The .txt exported by Word is mojibake | Word's `wdFormatText` writes **ANSI/GBK**, not UTF-8 | for UTF-8 use `wdFormatEncodedText`(=7) and set `TextEncoding=65001`; or extract the text yourself with `read_office.py` |
| `--csv` exported only one sheet | Excel's CSV export covers the active worksheet only | use `read_office.py xlsx --all` for every sheet, or export sheet by sheet with `--sheet` |
| Mojibake / `UnicodeEncodeError: 'gbk' codec` | the console is GBK (code page 936) and Python's stdout follows it | the bundled scripts already downgrade per code page without crashing; in your own scripts add `sys.stdout.reconfigure(encoding="utf-8", errors="replace")` (3.7+) or run `chcp 65001` first |
| `BadZipfile` / `BadZipFile` name error | Py2 spells it `BadZipfile`, Py3 spells it `BadZipFile` | `getattr(zipfile,"BadZipFile",None) or zipfile.BadZipfile` |
| `data_only=True` returns all `None` | the file has never been opened in Excel, so there are no cached computed values | read it via the standard-library path instead, or have Excel open and save it once first |
| Reading/writing fails past 260 characters | the Windows MAX_PATH limit (`LongPathsEnabled` only exists from Win10 1607, and Office ignores it anyway) | prefix the path with `\\?\`, or move the file to a short path to process it |

### Localized strings the code depends on — do not translate

Two comparisons in `read_office.py` match against **Chinese-localized strings produced
by Office and by Windows itself**. They are data, not display text; translating them
silently breaks functionality:

- `"标题" in nm` — the built-in heading style in Chinese Word is literally named 标题 1 / 标题 2. Removing this loses heading detection in Chinese documents
- `"另一个程序" in str(e)` — the file-in-use error message from a Chinese Windows. Removing it means the script can no longer recognise an exclusive lock there

Keep both as they are (an English comment beside each explains the intent).

## Reporting results

- Say which path you used. When using C, tell the user that formatting (bold, colours, merged cells) is lost and only text and numbers survive
- Give the **absolute path** and size of the output file
- For large documents give a summary only (worksheet names, row counts, slide titles) — do not dump the content into the conversation
- When a COM conversion fails, paste `Err.Description` verbatim; do not invent a cause

## Bundled scripts

```
office-docs/
├── skill.md                    ← this file
├── scripts/
│   ├── probe_windows.py        ← environment probe (Step 0), supports --json
│   ├── read_office.py          ← read docx/xlsx/pptx, streaming, zero dependencies
│   ├── write_office.py         ← generate docx/xlsx/pptx, zero dependencies
│   └── com_office.vbs          ← COM conversion (legacy formats / PDF), works from XP up
└── references/
    └── windows_matrix.md       ← per-version availability XP~Win11 + OOXML structural details + more pitfalls
```

All four scripts use only the standard library and are compatible with Python
2.6 / 2.7 / 3.x (XP has 3.4.4 at most). `com_office.vbs` depends only on cscript,
which ships with every Windows from XP to Win11. For version-specific trouble,
read `references/windows_matrix.md` first.
