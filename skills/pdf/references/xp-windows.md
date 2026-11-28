# Windows XP support

This skill works on Windows XP, but XP needs its own dependency set, its own
install procedure, and it has two hard capability limits that cannot be coded
around. Read this whole file before promising PDF work on an XP box.

## The ceiling: Python 3.4.4

python.org marks every release from **3.5.0 onward** as "cannot be used on
Windows XP or earlier" (verified against the python.org/downloads/windows page —
the note appears on 3.5.0, 3.5.1, 3.6.x, 3.7.x, 3.8.x). So:

- **Python 3.4.4 is the last interpreter XP can run.**
- XP x64 / Server 2003 report version (5, 2); client XP reports (5, 1).
- `pdf_env.py` detects this via `sys.getwindowsversion()` and via
  `sys.version_info`, and prints an `xp_route` section with the exact pins.

If the machine has Python 3.5+, it is not XP — use the normal route.

## Pinned versions (verified against PyPI release metadata)

These are the **newest** versions that still ship a `cp34` wheel or a
`py3-none-any` wheel declaring `requires_python >= 3.4`:

| Package | Version | Distribution | Role |
|---|---|---|---|
| PyPDF2 | **1.28.6** | `py3-none-any` | read / merge / split / form `/V` |
| reportlab | **3.5.23** | `cp34-win32`, `cp34-win_amd64` | generate PDFs, stamp form values |
| PyMuPDF | **1.16.6** | `cp34-win32`, `cp34-win_amd64` | **the only renderer** |
| Pillow | **5.4.1** | `cp34-win32` | image handling for the renderer |
| pdfminer.six | **20201018** | `py3-none-any` | text extraction (CJK!) |
| pip | **19.1.1** | `py2.py3-none-any` | 19.2 added `!=3.4.*` |
| setuptools | **43.0.0** | `py2.py3-none-any` | 44.x dropped 3.4 |
| wheel | **0.33.6** | `py2.py3-none-any` | later builds drop 3.4 |

`pdf_env.py --json` emits this table as `xp_route.pinned_versions`.

### Impossible on XP — do not suggest these

| Package | Why |
|---|---|
| `pypdf` | requires Python ≥ 3.6 (current release ≥ 3.10). Never existed for 3.4. |
| `pypdfium2` | no cp34 wheel, and the bundled pdfium binary calls Vista+ APIs |
| `pdfplumber` | requires Python ≥ 3.8 |
| `pdf2image` | installs, but is useless: no poppler build exists for XP |

This is why `pdf_render.py`'s backend order matters: on XP the pypdfium2 and
pdf2image branches are dead ends and **`fitz` is the only one that can work**.

## Installing: offline wheels are mandatory

**Treat PyPI as unreachable from XP and install offline.** Out of the box XP's
SChannel tops out at **TLS 1.0**, while PyPI has required **TLS 1.2 since April
2018**, so a stock XP box fails the handshake outright (`SSLError`,
`unexpected eof`, or a bare connection reset).

There is a partial exception worth knowing, but it does not change the advice:
KB3140245 ("Update to enable TLS 1.1 and TLS 1.2 as secure protocols") can add
TLS 1.2 to Windows Embedded **POSReady 2009**, which shares the XP kernel. On a
genuine XP SP3 it needs a modified/repackaged install plus the
`DefaultSecureProtocols=0xA80` registry key, and even then XP's stale root-CA
store usually fails certificate validation against current PyPI/Fastly certs.
So the practical outcome is the same: **do not rely on `pip install` over the
network on XP.** Download on a modern machine, copy across, install locally.

### 1. On a modern machine — cross-download the wheels

```bat
:: Windows (any modern Python)
python -m pip download --dest xp_offline --only-binary=:all: ^
  --platform win32 --python-version 34 --implementation cp --abi cp34m ^
  --no-deps reportlab==3.5.23 PyMuPDF==1.16.6 Pillow==5.4.1
python -m pip download --dest xp_offline --no-deps PyPDF2==1.28.6 pdfminer.six==20201018
```

Any modern Windows with Python 3.5+ can run those two commands; `pip download`
only needs to resolve and fetch wheels, not run them, so the downloading machine
does not have to be an XP box (and almost never is — that is the whole point).

Use `--platform win32` even for XP x64: XP x64 is 64-bit but the 32-bit wheels
run on it, and cp34-win32 is what actually exists for every package here. Add
`--platform win_amd64` separately only if you confirmed a 64-bit Python 3.4.

The five libraries total about **13 MB**; with the pip/setuptools/wheel
bootstrappers the full bundle is about **16 MB**. Either way it fits on a CD or a
USB stick.

Verified filenames — this is exactly what the two `pip download` commands above
produce (cross-checked against a real run on a modern Windows with Python 3.x):

```
PyPDF2-1.28.6-py3-none-any.whl                 85 KB
reportlab-3.5.23-cp34-cp34m-win32.whl        2138 KB
PyMuPDF-1.16.6-cp34-none-win32.whl           4182 KB
Pillow-5.4.1-cp34-cp34m-win32.whl            1551 KB
pdfminer.six-20201018-py3-none-any.whl       5460 KB
```

If the XP box also needs its toolchain bootstrapped, download these three the
same way (all are `py2.py3-none-any`, so a plain `pip download --no-deps` works):

```
pip-19.1.1-py2.py3-none-any.whl              1329 KB
setuptools-43.0.0-py2.py3-none-any.whl        569 KB
wheel-0.33.6-py2.py3-none-any.whl              21 KB
```

### 2. On the XP machine — install from the folder

```bat
:: copy the folder over first (USB / share), then:
python -m pip install --no-index --find-links C:\xp_offline ^
  PyPDF2==1.28.6 reportlab==3.5.23 PyMuPDF==1.16.6 Pillow==5.4.1 pdfminer.six==20201018
```

If pip itself needs bootstrapping, also carry `pip-19.1.1-py2.py3-none-any.whl`
and install it the same way, or use `python -m ensurepip` from the 3.4.4
installer and then downgrade pip from the offline folder.

`--no-index` matters: without it pip still tries the network first and hangs for
a long time before failing on XP.

### 3. Verify

```bat
python "<SKILL_DIR>\scripts\pdf_env.py"
```

Expect `Can render pages to PNG : True (fitz)` and `Can generate PDFs : True`.

## Capability limits you must tell the user about

These are inherent, not bugs. State them up front so nobody plans work that
cannot be done.

### 1. Rendering goes through PyMuPDF 1.16.6's OLD API

`pdf_render.py` handles both spellings automatically:

| New (PyMuPDF ≥ 1.19) | Old (1.16.6 on XP) |
|---|---|
| `fitz.open(path)` | `fitz.Document(path)` — **1.16.6 has no module-level `open`** (verified in its `fitz.py`) |
| `doc[i]` | `doc.loadPage(i)` |
| `doc.page_count` | `doc.pageCount` |
| `page.get_pixmap(matrix=...)` | `page.getPixmap(matrix=...)` |
| `pix.tobytes("png")` | `pix.getPNGData()` |

So rendering works on XP, just through a 2019-era MuPDF. It is slower than
pypdfium2 and has fewer annotation features.

### 2. PyPDF2 1.x cannot extract CJK — use pdfminer.six

Verified on a real PDF containing `季度采购汇总`:

| Backend | Result |
|---|---|
| PyPDF2 1.28.6 | `'\x01\x02\x03\x04\x05\x06\n\n\x07\x08...'` — **0 CJK characters**, control chars instead |
| pdfminer.six 20201018 | `'季度采购汇总  项目  服务器  显示器  合计 ...'` — **20 CJK characters, correct** |

`pdf_ops.py text` therefore prefers pdfminer.six over PyPDF2 whenever both are
present, and prints a stderr warning when it is forced onto PyPDF2 1.x.
`pdfplumber` (the best table extractor) is unavailable on XP because it needs
Python 3.8, so **`tables` does not work on XP at all** — the command says so and
points at `text` instead.

### 3. Form `/V` alone is invisible AND unextractable on XP

Verified: after writing `/V = 张三` with PyPDF2 1.28.6, pdfminer.six reads the
page back as `'Name:  City:'` — the value does not appear, because `/V` is form
data, not page content, and PyPDF2 1.x cannot regenerate the appearance stream
correctly for non-Latin text either.

After `pdf_ops.py fill` stamps the value into the content stream, the same read
returns `'Name:  张三  City:  上海'`. **The stamp overlay is not an optimisation
on XP — it is the only thing that makes filled values visible and extractable.**

### 4. Fonts: no Microsoft YaHei on XP

**Microsoft YaHei (`msyh.ttc`) shipped with Vista, not XP.** Neither did DengXian
(Windows 10). XP has SimSun (`simsun.ttc`) and SimHei (`simhei.ttf`) by default.

`pdf_font.py` already lists SimHei/SimSun in its Windows candidates, so it
picks `SimHei` automatically when YaHei is absent (verified by simulation). If
the target file must look identical to the modern-machine output, copy a font
across — e.g. `msyh.ttc` from a Vista+ box into `C:\Windows\Fonts` — and it will
then be preferred. Embedding is the default behaviour, so the produced PDF stays
correct even on machines with no CJK font at all.

`reportlab 3.5.23` still ships the built-in CID fonts (`STSong-Light`,
`MSung-Light`, `HeiseiMin-W3`, `HYSMyeongJo-Medium`, `MHei-Medium`,
`HYGothic-Medium`, `HeiseiKakuGo-W5`, `STSongStd-Light`) with
`UniGB/UniCNS/UniJIS/UniKS-UCS2-H` encodings, so the no-font-file fallback also
works on XP — with the usual caveat that CID fonts are referenced, not embedded.

## What was actually tested

Because no XP machine was available, XP support was verified like this:

| Verified how | What |
|---|---|
| **Executed for real** | PyPDF2 1.28.6 and pdfminer.six 20201018 (pure Python) — read, page count, page box, metadata, merge, split, `get_fields`, `set_field_value`, `/V` round-trip, CJK extraction, and the full `cmd_fill` stamp path |
| **AST-parsed at `feature_version=(3,4)`** | all 17 PyPDF2 modules, all 27 pdfminer modules, all 153 reportlab modules, PyMuPDF's `fitz.py`, and all five skill scripts — zero syntax errors |
| **Source-level API audit** | which of the new/old method names exist in PyPDF2 1.28.6, PyMuPDF 1.16.6 and reportlab 3.5.23; the old spellings were then added to the scripts |
| **PyPI metadata** | every pinned version and the `requires_python` of pip/setuptools/wheel |
| **Font simulation** | hiding `msyh.ttc`/`Deng.ttf` confirms `pdf_font.py` falls back to SimHei |
| **Not executed** | reportlab 3.5.23 and PyMuPDF 1.16.6 native `.pyd` files — they are cp34 binaries and cannot load on a 3.13 interpreter. Generation and rendering on XP are therefore verified by API audit only, not by running. |

Re-run the simulation yourself: `python xp_simulate.py` in the work directory
prints every one of these checks and their results.

## Quick reference

```bat
:: on XP, everything works exactly like elsewhere except the renderer
python "<SKILL_DIR>\scripts\pdf_env.py"                      :: probe (shows xp_route)
python "<SKILL_DIR>\scripts\pdf_render.py" doc.pdf -o png    :: via fitz 1.16.6
python "<SKILL_DIR>\scripts\pdf_ops.py" text doc.pdf         :: via pdfminer.six
python "<SKILL_DIR>\scripts\pdf_ops.py" tables doc.pdf       :: NOT available on XP
python "<SKILL_DIR>\scripts\pdf_ops.py" fill form.pdf -o out.pdf --set name=张三
```
