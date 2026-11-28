---
name: pdf
description: Read, create, review, merge, split and fill PDF files with Python on Windows only (XP SP3 through Windows 11). Read / create / merge / split / fill forms / render to images / extract tables. Runs on Python 2.7 and 3.4+ as well as current 3.x, so Windows XP boxes work too. Use when the user wants to read a PDF, generate a new PDF, fill out a PDF form, merge/split PDFs, extract text or tables, render pages to images, or do any PDF-related task. Triggers - "PDF", "read PDF", "create PDF", "generate PDF", "merge PDFs", "split PDF", "fill PDF form", "extract text from PDF", "PDF 转图片", "填 PDF 表单", "合并 PDF", "拆分 PDF", "PDF 提取表格", "中文 PDF 乱码".
emoji: 📄
os: windows
---

# PDF Skill (Windows: XP ~ Win11)

Read, create, edit, merge, split, fill and inspect PDF files on **Windows only**,
from XP SP3 through Windows 11. The real logic lives in `scripts/`, and every
script is written for **Python 2.7 / 3.4+ dual compatibility** so the oldest
Windows still in the field can run it — no `pathlib`, no `subprocess.run`, no
f-strings, no `open(encoding=)`.

Trigger phrases: "PDF", "read PDF", "create PDF", "generate PDF", "merge PDFs",
"split PDF", "fill PDF form", "extract text from PDF", "PDF 转图片", "填 PDF 表单",
"中文 PDF 乱码".

## Environment assumptions (read first)

| Item | How to determine it |
|---|---|
| Interpreter name | On Windows it is **`python`** (or `py -3` if the launcher is installed). `python3` does not exist except as a Microsoft Store stub that opens the Store. **Probe with `python -V` then `py -3 -V`; never hardcode a path like `C:\Python27\python.exe` or `F:\anaconda3\python.exe`** — where Python lives differs on every machine. |
| Windows version | `ver`, or the registry `CurrentBuild` under `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` (≥22000 = Win11, ≥10240 = Win10, 2600 = XP). Do **not** trust `GetVersionEx` — it reports 6.2 on Win10 unless a manifest says otherwise. `pdf_env.py` already reads it correctly. |
| Python ceiling | XP runs **3.4.4 at most** (and usually 2.7); Vista/Win7 top out at **3.8.10**; Win8+ take the latest. This is why the scripts avoid newer APIs. |
| Installed PDF libs | Run `pdf_env.py` — see Step 0. |
| Console code page | Usually GBK/936 on zh-CN Windows; every script degrades unencodable characters instead of raising. |

## Layout

```
pdf/
├── skill.md                 <- this file
├── scripts/
│   ├── pdf_compat.py        <- compatibility layer: pypdf/PyPDF2 + Python 2.7->current, os.path file helpers
│   ├── pdf_env.py           <- probe this machine: libs, renderers, fonts, Windows XP route
│   ├── pdf_render.py        <- render pages to PNG (real rasterization)
│   ├── pdf_ops.py           <- text / tables / info / merge / split / fields / fill / images
│   └── pdf_font.py          <- register a font that can show CJK & non-Latin text
└── references/
    ├── install.md           <- Windows install commands, restricted environments
    ├── pitfalls.md          <- verified traps + their fixes
    └── xp-windows.md        <- Windows XP / Python 3.4 route: pinned versions, offline install
```

## Python 2.7 → current, via pdf_compat.py

The PDF ecosystem renamed almost everything twice (`PyPDF2`→`pypdf`, camelCase→
snake_case, then PyMuPDF's `fitz`→`pymupdf`), so this skill never imports those
libraries directly. Every operation goes through `scripts/pdf_compat.py`, which
resolves names with `hasattr()` at runtime and works from PyPDF2 1.26 through
pypdf 7. Probe capabilities with `pdf_compat.lib().capabilities()` — never parse
version strings; this ecosystem has been renamed and forked too often for that.

If you write your own PDF code inside this skill, import the facade:

```python
import sys, os
sys.path.insert(0, os.path.join("<SKILL_DIR>", "scripts"))
from pdf_compat import lib, mkdir_p, expand, write_text
L = lib()                       # pypdf, or PyPDF2 on an XP box
reader = L.read("doc.pdf")
for page in L.pages(reader):
    print(L.extract_text(page))
```

Use the **os.path-based** helpers from `pdf_compat` instead of `pathlib`:
`expand()` (≈ `Path.expanduser()`), `mkdir_p()`, `parent_of()`, `open_write()`,
`read_text()` / `write_text()` (≈ `Path.read_text`/`write_text`), `walk_files()`
(≈ `Path.rglob`). They return plain `str` paths and work on Python 2.7, whereas
`Path.expanduser()` needs 3.5, `Path.write_text(newline=)` needs 3.10, and
`pathlib` is a third-party package on 2.7. The full old↔new method tables (both
PyPDF2 and PyMuPDF) are in `references/pitfalls.md` §10.

## Windows XP (Python 3.4.4) — a different dependency set, not different flags

XP is supported, but it needs its own pinned packages and has two hard capability
limits. `pdf_env.py` detects XP (`sys.getwindowsversion() <= (5, 2)`, or
`sys.version_info <= (3, 4)`) and prints an `xp_route` section with the exact
pins and install procedure.

**When the probe reports XP, read `references/xp-windows.md` before doing
anything else.** It carries the version table, the offline-wheel download and
install commands, the PyMuPDF old-API mapping, and the verification evidence.
The points that change what you can promise the user:

- the renderer can only be **PyMuPDF 1.16.6** — `pypdfium2` has no cp34 wheel;
- CJK text extraction needs **pdfminer.six**, because PyPDF2 1.x returns control
  characters instead of glyphs;
- **`tables` does not work at all** (pdfplumber requires Python 3.8+);
- packages must come from **offline wheels** — XP's SChannel stops at TLS 1.0 and cannot reach PyPI;
- the default CJK font is **SimHei/SimSun**, not Microsoft YaHei (a Vista font).

Every other command in this file is identical on XP.

## Step 0 — Probe before you assume (every session, once)

Nothing is "generally available". Detect what this machine actually has:

```bat
python "<SKILL_DIR>\scripts\pdf_env.py"
```

Required pip packages: `pypdf>=4.0`, `reportlab>=4.0`, `pypdfium2>=4.0`
(optional: `pdfplumber>=0.11` for tables, `PyMuPDF` as an alternative renderer).
`pdf_env.py` tells you which are missing and prints the exact install command —
there is no `requires:` shortcut for pip packages, so always probe.

Add `--json` when you need to branch programmatically. It reports: the Windows
version, **the interpreter name to use on this machine**, which of
pypdf/reportlab/pdfplumber/pypdfium2/fitz/pdf2image are importable, which
poppler/qpdf/gs binaries are on PATH, the first usable render backend, and a
`next_actions` list of exact install commands.

**Interpreter name — the most common Windows failure:**

| Use | Never |
|---|---|
| `python` | `python3` does not exist on Windows; it is a Microsoft Store stub that opens the Store |
| `py -3` (only if the launcher is installed) | a hardcoded path like `C:\Python39\python.exe` or `F:\anaconda3\python.exe` — it breaks on any other machine |

`pdf_env.py` also reports the Windows version. If it says **Windows XP**, stop
and read `references/xp-windows.md` first — XP caps at Python 3.4.4, needs a
different pinned dependency set, can only render through PyMuPDF 1.16.6, and
cannot reach PyPI at all.

Always `<interpreter> -m pip install ...`, never a bare `pip` — a bare `pip` is
often bound to a different Python and installs where your script cannot import.

Replace `<SKILL_DIR>` with the real path of this skill's directory. Quote it: it
commonly contains spaces or non-ASCII characters.

If a dependency is missing, read `references/install.md` for the Windows command
(including PEP 668 externally-managed systems, venv layout, poppler, air-gapped
installs, and CJK font notes).

## Reading PDFs

### Preferred: rasterize to PNG, then look at it

Text extraction cannot see layout. Clipped text, overlapping elements, broken
tables and black-box font failures are visible **only** in a rendered image.

```bat
python "<SKILL_DIR>\scripts\pdf_render.py" report.pdf -o out_png --scale 2
```

Useful flags: `--pages 1,3,5-8` (1-based), `--format jpg`, `--max-width 1600`
(keeps huge pages cheap to inspect), `--backend pypdfium2|fitz|pdf2image`.

Backend preference is `pypdfium2` → `PyMuPDF` → `pdf2image`+poppler, chosen
automatically. `pypdfium2` is the default because it ships a prebuilt Windows
wheel with the binary bundled — no system package, no PATH editing. poppler is
last because **Windows has no official poppler package**, and on Windows XP there
is no poppler build at all.

`pdf_render.py` handles two PyMuPDF renamings for you, so the same command works
on every version: the module was renamed `fitz` → `pymupdf` in 2.x (importing
`fitz` there emits a FutureWarning), and 1.19 renamed the methods
(`Document`→`open`, `pageCount`→`page_count`, `getPixmap`→`get_pixmap`). Both
spellings are supported because **PyMuPDF 1.16.6 is the only renderer that runs
on Windows XP / Python 3.4**.

Open and read every returned image. If anything looks off, fix the source and
re-render before continuing.

> **Never use `pypdf`'s `page.images` as a render method.** It enumerates
> embedded raster image XObjects (photos, scans) — it does not rasterize. A PDF
> built by reportlab, matplotlib, LaTeX or a browser print contains none, so it
> returns an empty list and any quality gate built on it silently passes a broken
> document. Use `pdf_ops.py images` only for the legitimate job of pulling photos
> *out* of a PDF; it says so in its own output.

### Text and tables

```bat
python "<SKILL_DIR>\scripts\pdf_ops.py" text report.pdf --pages 1-5
python "<SKILL_DIR>\scripts\pdf_ops.py" text report.pdf -o report.txt
python "<SKILL_DIR>\scripts\pdf_ops.py" tables report.pdf
python "<SKILL_DIR>\scripts\pdf_ops.py" info report.pdf
```

`text` uses pdfplumber when installed (better layout), pypdf otherwise, and
prints which backend it used to stderr. `tables` needs pdfplumber
(`python -m pip install pdfplumber`) and dumps TSV; **on XP/Python 3.4 `tables`
is unavailable** because pdfplumber needs 3.8+.

`info` returns JSON: page count, size in pt and mm, encryption, metadata, and
`embedded_raster_images` with a `render_advice` line telling you whether a raster
extractor would ever have returned anything.

Never rely on text extraction alone when the PDF contains figures, diagrams or
multi-column layout — say so to the user, and render instead.

## Creating PDFs

reportlab is the generator. **Register a font before writing any non-Latin text**
— the base-14 fonts are Latin-1 only, and everything else becomes a black box:

```python
import sys
sys.path.insert(0, r"<SKILL_DIR>\scripts")   # use the real probed path, not a hardcoded one
from pdf_font import register_cjk_font

FONT = register_cjk_font()   # probes Windows fonts, embeds one, falls back to CID

from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import getSampleStyleSheet, ParagraphStyle
from reportlab.lib.units import cm
from reportlab.platypus import SimpleDocTemplate, Paragraph, Spacer

def create_pdf(output_path, title, body_text):
    styles = getSampleStyleSheet()
    body = ParagraphStyle("body", parent=styles["BodyText"], fontName=FONT)
    head = ParagraphStyle("head", parent=styles["Title"], fontName=FONT)
    doc = SimpleDocTemplate(str(output_path), pagesize=A4,
                            leftMargin=2.5*cm, rightMargin=2.5*cm,
                            topMargin=2.5*cm, bottomMargin=2.5*cm)
    doc.build([Paragraph(title, head), Spacer(1, 0.5*cm),
               Paragraph(body_text, body)])
```

`register_cjk_font()` embeds a real outline font when Windows has one (Microsoft
YaHei from Vista up, or SimHei/SimSun which exist since XP), so glyphs travel
inside the PDF and output looks identical everywhere. Otherwise it registers
reportlab's built-in `STSong-Light`, which needs no font file but only
*references* the font — treat that as a fallback, not the goal. **Never hardcode
a font path**: `pdf_font.py` builds every candidate from `%SystemRoot%\Fonts`, so
a Windows installed on D: or E: works the same.

Probe what is available: `python pdf_font.py` (add `--lang ja` or `--lang ko`).

### Inspect after every meaningful change

After each content addition, layout change or style update, render and look:

```bat
python "<SKILL_DIR>\scripts\pdf_render.py" out.pdf --max-width 1400
```

For CJK output, also confirm the glyphs are real rather than `.notdef`: the
extracted text must contain your string.

```python
import pypdf
print(repr(pypdf.PdfReader("out.pdf").pages[0].extract_text()[:80]))
# good:  '中文渲染测试：...'    bad:  '■■■■...' or ''
# (the CJK literal above is a fixture: extraction must return these exact characters)
```

## Merge / Split / Images

```bat
python "<SKILL_DIR>\scripts\pdf_ops.py" merge a.pdf b.pdf -o joined.pdf
python "<SKILL_DIR>\scripts\pdf_ops.py" split big.pdf -o pages --pages 1-10
python "<SKILL_DIR>\scripts\pdf_ops.py" images scan.pdf -o photos
```

Output directories are created automatically. Paths go through the `os.path`
helpers in `pdf_compat` (`expand` / `parent_of` / `mkdir_p`), so separators and
non-ASCII names are handled correctly — do not build paths with string
concatenation and `/`, and do not reintroduce `pathlib` (it breaks on Python 2.7).

## Filling forms

List the fields first, then fill, then **verify by rendering**:

```bat
python "<SKILL_DIR>\scripts\pdf_ops.py" fields form.pdf
:: the CJK values below are deliberate fixtures: they prove non-Latin form filling works
python "<SKILL_DIR>\scripts\pdf_ops.py" fill form.pdf -o filled.pdf --set name=张三 --set city=上海
python "<SKILL_DIR>\scripts\pdf_render.py" filled.pdf --pages 1
```

`--set NAME=VALUE` may be repeated; `--fontsize N` sets the stamped size
(default 11).

**Form filling fails silently, in four different ways.** `pdf_ops.py fill` works
around all of them: it writes `/V` for the data layer *and* stamps the value into
the page content stream with an embedded font for the visual layer, because form
appearance streams are not portable across renderers. Verified results:

| Naive approach | `/V` | Rendered |
|---|---|---|
| `auto_regenerate=False` | correct | blank |
| `auto_regenerate=True` | correct | `??` for any non-Latin-1 value |
| `/DA` → CID font | correct | blank in pdfium |
| **stamp overlay (this skill)** | correct | **correct** |

Confirmed working for Latin-1, Chinese, accented Latin and Cyrillic; the stamped
text stays extractable and searchable, and Latin-only fills do not embed a font
(4.5 KB vs 22 KB).

Always render after filling — the failure mode is a PDF that looks empty while
its data is correct.

## Windows console note

Every script here reconfigures stdout to UTF-8 **when the interpreter supports
it**, guarded so it degrades cleanly on Python 2.7 / 3.4:

```python
if hasattr(sys.stdout, "reconfigure"):      # Python 3.7+; a no-op on 2.7/3.4
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
```

Without this, printing a font path, extracted Chinese text or an emoji raises
`UnicodeEncodeError: 'gbk' codec can't encode ...` on a zh-CN console (code page
936). On older interpreters that lack `reconfigure`, print through a `safe_print`
that encodes in the console's own code page with `errors="replace"` instead — do
not call `reconfigure` unguarded.

## Quality Expectations

- Consistent typography, spacing, margins and color palette across all pages.
- No clipped text, overlapping elements, black squares, or broken tables. Black
  squares mean a missing glyph — see the font section, not an encoding fix.
- Charts, tables and images sharp, aligned and labeled.
- ASCII hyphens only — never U+2011 or other Unicode dashes.
- No placeholder text, tool-internal tokens, or malformed URLs.

## Final Checks

Do not deliver until a **rendered image** (not extracted text, not `page.images`)
shows zero formatting defects. Verify page numbering, headers/footers, section
transitions. Fix any typo, spacing or alignment issue and re-render for a final
pass. For non-Latin documents, additionally confirm extraction returns the real
characters. For filled forms, confirm the values are visible in the render.

## Debugging

When something behaves oddly, read `references/pitfalls.md` — traps with root
cause and portable fix, all reproduced experimentally (fake rendering, CJK black
boxes, four ways form filling fails, `python3` missing on Windows, venv layout,
poppler on Windows, GBK console, non-ASCII paths, path building, pypdf API name
drift such as `set_need_appearances_writer`).
