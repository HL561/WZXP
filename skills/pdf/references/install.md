# Installing PDF dependencies (Windows XP ~ Windows 11)

Run `python pdf_env.py` first — it prints the exact command for the machine you
are on. This file explains the reasoning when that is not enough.

> **Stop if the probe reports Windows XP or Python 3.4.** Nothing below applies
> there: `pypdf`, `pypdfium2` and `pdfplumber` are all uninstallable, pip cannot
> reach PyPI (XP's SChannel tops out at TLS 1.0 while PyPI needs TLS 1.2), and the
> version ceilings are frozen. Read `xp-windows.md` instead — it has the pinned
> version table and the offline-wheel procedure. Everything on this page assumes
> Vista / Windows 7 or newer with Python 3.6+.

## The interpreter is `python`, never a hardcoded path

| Command | Notes |
|---|---|
| `python` | The normal name on Windows. `python3` does **not** exist except as a Microsoft Store stub that opens the Store. |
| `py -3` | Works only when the py launcher was installed. **It does not exist on Windows XP at all.** |

**Probe before you invoke**: try `python -V`, then `py -3 -V`, and use whichever
answers. Never write an absolute interpreter path such as `C:\Python39\python.exe`
or `F:\anaconda3\python.exe`. Where Python lives differs on every machine — a
system install, an Anaconda/Miniconda env on any drive, an embedded build — so a
hardcoded path breaks the moment the skill moves to another box. If you must
reference the running interpreter from inside a script, use `sys.executable`.

Always invoke as `<interpreter> -m pip install ...`, never a bare `pip`: a bare
`pip` is frequently bound to a *different* Python than the one running the
script, so the package lands where the script cannot import it.

## Core packages

Needed to do anything:

```bat
python -m pip install "pypdf>=4.0" "reportlab>=4.0" pypdfium2
```

From inside China, direct PyPI access is often slow or times out — add a mirror:

```bat
python -m pip install "pypdf>=4.0" "reportlab>=4.0" pypdfium2 -i https://pypi.tuna.tsinghua.edu.cn/simple
```

Optional upgrades:

| Package | What it buys you | Command |
|---|---|---|
| `pdfplumber` | layout-aware text + real table extraction (`extract_tables`). Also pulls in `pypdfium2`, so it is a two-for-one. Needs Python 3.8+, so it is **unavailable on XP/Win7-with-3.4**. | `python -m pip install "pdfplumber>=0.11"` |
| `PyMuPDF` (`fitz`) | fastest renderer, richer annotation API. AGPL — fine for internal tooling, check licensing before shipping in a closed product. | `python -m pip install PyMuPDF` |
| `pdf2image` + poppler | only worth it if you already need poppler CLI tools. Highest-friction install on Windows (see below). | see below |

`pypdfium2` is the default recommendation because it ships a **prebuilt Windows
wheel** with the pdfium binary bundled — no system package, no compiler, no PATH
editing. The exception is Windows XP: there is no cp34 wheel and the bundled
pdfium calls Vista+ APIs, so on XP use `PyMuPDF==1.16.6` — see `xp-windows.md`.
`pdf_render.py` picks whichever exists automatically and supports both PyMuPDF
module names (`pymupdf` in 2.x, `fitz` in 1.x) plus both method spellings
(`get_pixmap`/`getPixmap`), so no flag changes between versions.

## Render backends: pick the cheapest that works

1. **`pypdfium2`** — pip only, no system deps. Use this unless there is a reason not to (not XP).
2. **`PyMuPDF`** — pip only, faster, but AGPL. The only option on XP.
3. **`pdf2image` + poppler** — needs a system package *and* Python glue.

**poppler on Windows is painful and impossible on XP.** There is no official
Windows poppler package, and no poppler build exists for Windows XP at all. On a
modern Windows you must download a third-party build (e.g. from
github.com/oschwartz10612/poppler-windows), unpack it, and either add its `bin`
directory to PATH or pass `poppler_path=r"C:\poppler\bin"` to every
`convert_from_path()` call. This is the single biggest friction point in PDF
tooling on Windows — which is why it is option 3, not option 1.

## CJK / non-Latin fonts — no install needed, but do not hardcode paths

`reportlab`'s default fonts are Latin-1 only. Chinese/Japanese/Korean, Cyrillic
beyond Latin-1, Arabic, Thai and most accented characters render as **black
boxes or blanks**. That is a *font* problem, not an encoding problem: the bytes
in the PDF are correct, there is simply no glyph.

`scripts/pdf_font.py` solves it by probing, in this order:

1. an outline font shipped by Windows, embedded into the PDF (best: glyphs travel
   with the file, output looks identical everywhere)
2. reportlab's built-in CID font `STSong-Light` (needs no font file at all, but
   the PDF only *references* it — a viewer without the Adobe Asian font pack
   substitutes something local, so appearance is not guaranteed)

**Never hardcode a font path, and never hardcode the drive.** `pdf_font.py` builds
every candidate from `%SystemRoot%\Fonts`, because Windows is not always installed
on `C:`. The Windows version also decides which fonts exist:

| Windows | Typical CJK font | File (under `%SystemRoot%\Fonts`) |
|---|---|---|
| Vista ~ Win11 | Microsoft YaHei | `msyh.ttc` / `msyh.ttf` |
| Win10+ | DengXian | `Deng.ttf` |
| **XP ~ Win11** | SimHei / SimSun | `simhei.ttf`, `simsun.ttc`, `simsun.ttf` |

Because YaHei shipped with Vista and DengXian with Windows 10, an XP box has
neither — the candidate list includes SimHei/SimSun precisely so XP falls back to
them automatically. `reportlab` also ships built-in CID fonts (`STSong-Light` and
friends) that need no font file, so even a stripped-down Windows with no CJK font
still produces a valid (if viewer-dependent) PDF.

Note `.ttc` (TrueType Collection) files register fine with
`reportlab.pdfbase.ttfonts.TTFont` — subfont index 0 is used automatically.

## Restricted environments

**Corporate machines / no admin rights** — install into a per-user venv rather
than the system tree:

```bat
python -m venv %USERPROFILE%\venvs\pdf
%USERPROFILE%\venvs\pdf\Scripts\python.exe -m pip install pypdf reportlab pypdfium2
```

Note it is `Scripts\` on Windows, not `bin/` as in guides copied from Unix.
Python 2.7 (the usual XP interpreter) has no `venv` module — use `virtualenv`
there, or skip the venv and use the offline-wheel route in `xp-windows.md`.

`--user` also works when a venv is inconvenient:

```bat
python -m pip install --user pypdf reportlab pypdfium2
```

**No network / air-gapped** — check for offline wheels first, then fall back:

```bat
python -m pip install --no-index --find-links %USERPROFILE%\wheels pypdf
```

If nothing is available, `pypdf` alone still covers merge / split / text
extraction / form reading. Generation and rendering then require installing
packages, which cannot be worked around in pure stdlib. This is the normal
situation on an air-gapped XP box — see `xp-windows.md` for cross-downloading the
wheels on a modern machine and copying them over.

**conda / Anaconda** — prefer pip inside the env; it works and is simpler. Invoke
it through the env's interpreter rather than a hardcoded path: use `sys.executable
-m pip install ...` from a script, or activate the env first and run
`python -m pip install ...`. Do not mix `conda install` and pip for the same
package.

## Dependency-resolver warnings are usually harmless

Installing `reportlab` or `pdfplumber` can drag Pillow to a newer major version
and make pip complain about an unrelated package:

```
streamlit 1.51.0 has requirement pillow<13,>=7.1.0, but you have pillow 13.0.0.
```

That warning is about *another* project's pin, not about the PDF tooling. Tell
the user it happened, and offer the downgrade (`pip install "pillow<13"`) if they
depend on that other package — do not silently downgrade, it can break the PDF
scripts.
