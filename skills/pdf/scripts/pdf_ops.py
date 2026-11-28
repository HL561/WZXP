#!/usr/bin/env python3
"""Common PDF operations, identical on Win / macOS / Linux and Python 3.4 -> 3.13.

Subcommands:
    text    INPUT.pdf                     extract text (pdfminer/pdfplumber if present, else the PDF lib)
    tables  INPUT.pdf                     dump tables as TSV (needs pdfplumber)
    info    INPUT.pdf                     page count, size, encryption, metadata
    merge   A.pdf B.pdf ... -o OUT.pdf
    split   INPUT.pdf -o OUTDIR [--pages 1,3,5-8]
    fields  FORM.pdf                      list AcroForm field names/types/values
    fill    FORM.pdf -o OUT.pdf --set name=value [--set k2=v2]
    images  INPUT.pdf -o OUTDIR           extract embedded raster images ONLY
                                          (this is NOT a page render - use pdf_render.py)

All library access goes through pdf_compat.py, which hides the pypdf / PyPDF2
API rename and supports the frozen versions that still run on Windows XP
(PyPDF2 1.28.6, Python 3.4). All paths go through os.path helpers in pdf_compat, so separators and
non-ASCII names are handled by the OS layer - never concatenate with '/'.
"""
from __future__ import print_function

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pdf_compat import (mkdir_p, parent_of, open_write, lib, field_rects,
                        expand, write_text)

if hasattr(sys.stdout, "reconfigure"):          # Python 3.7+; no-op on 3.4
    # Without this, the Windows console (GBK/CP437) raises UnicodeEncodeError on
    # Chinese text or on any non-BMP character pulled out of a PDF.
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")


def _console_enc(stream):
    """The encoding this stream will actually be written with."""
    enc = getattr(stream, "encoding", None)
    if not enc:
        if os.name == "nt":
            try:
                import ctypes
                enc = "cp%d" % ctypes.windll.kernel32.GetConsoleOutputCP()
            except Exception:
                enc = "mbcs"
        else:
            enc = "utf-8"
    return enc


def safe_print(text, stream=None):
    """print() that never raises on a legacy code page.

    Python 3.4 (the ceiling on Windows XP) has no sys.stdout.reconfigure, so a
    plain print() of a bullet or of Chinese text dies with
    UnicodeEncodeError: 'gbk' codec can't encode character '\\u2022'.
    Encode with the console's own code page and errors='replace' instead - the
    characters that cannot be shown become '?', which is recoverable, whereas a
    traceback loses the whole extraction.
    """
    stream = stream or sys.stdout
    text = u"%s" % (text,)
    try:
        stream.write(text + u"\n")
    except (UnicodeEncodeError, UnicodeError):
        data = text.encode(_console_enc(stream), "replace")
        try:
            stream.write(data.decode(_console_enc(stream), "replace") + u"\n")
        except Exception:
            stream.write(data + b"\n")
    except Exception:
        pass


def _have(mod):
    """Is this module importable? Works on Python 2.7 as well as 3.x.

    `import importlib.util` is Python 3.4+ and raises ImportError on the 2.7
    that XP machines usually carry, so it must stay inside the try block and be
    backed by progressively older fallbacks.
    """
    try:
        import importlib.util
        return importlib.util.find_spec(mod) is not None
    except (ImportError, ValueError, AttributeError):
        pass
    try:
        import importlib
        loader = getattr(importlib, "find_loader", None)
        if loader is not None:
            return loader(mod) is not None
    except (ImportError, AttributeError):
        pass
    try:
        __import__(mod)
        return True
    except Exception:
        return False


def parse_pages(spec, total):
    """'1,3,5-8' (1-based, inclusive) -> sorted 0-based list. Empty -> all."""
    if not spec:
        return list(range(total))
    out = set()
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            out.update(range(int(a) - 1, int(b)))
        else:
            out.add(int(part) - 1)
    bad = [i + 1 for i in out if not (0 <= i < total)]
    if bad:
        raise SystemExit("ERROR: page(s) out of range (doc has %d): %s"
                         % (total, bad))
    return sorted(out)


# --------------------------------------------------------------------------
# text extraction: three tiers, best first
# --------------------------------------------------------------------------

def _text_pdfplumber(src, sel):
    import pdfplumber
    with pdfplumber.open(src) as pdf:
        return "\n\n".join((pdf.pages[i].extract_text() or "") for i in sel)


def _text_pdfminer(src, sel=None):
    """pdfminer.six: the only tier that extracts CJK on Python 3.4 / XP.

    PyPDF2 1.28.6 (the newest build XP can run) returns control characters for
    Chinese text instead of glyphs - verified. pdfminer.six 20201018 is a pure
    py3-none-any wheel declaring requires_python >=3.4, ships the CMap data
    needed for CJK, and extracts it correctly.
    """
    from pdfminer.high_level import extract_text
    return extract_text(src)


def _text_pdflib(src, sel):
    L = lib()
    reader = L.read(src)
    pages = L.pages(reader)
    return "\n\n".join(L.extract_text(pages[i]) for i in sel)


def cmd_text(a):
    src = expand(a.input)
    if not os.path.isfile(src):
        raise SystemExit("ERROR: no such file: %s" % src)

    L = lib()
    total = L.page_count(L.read(src))
    sel = parse_pages(a.pages, total) if a.pages else list(range(total))

    text, backend = None, None
    if _have("pdfplumber"):
        try:
            text, backend = _text_pdfplumber(src, sel), "pdfplumber"
        except Exception as exc:
            print("pdfplumber failed (%s), falling back" % exc, file=sys.stderr)
    if text is None and _have("pdfminer"):
        try:
            text, backend = _text_pdfminer(src, sel), "pdfminer.six"
        except Exception as exc:
            print("pdfminer failed (%s), falling back" % exc, file=sys.stderr)
    if text is None:
        text = _text_pdflib(src, sel)
        backend = "%s %s" % (L.name, L.version or "?")

    # Warn when the chosen backend is known to mangle CJK, so the caller does not
    # silently ship garbage.
    if backend.startswith("PyPDF2") and any(ord(c) > 255 for c in text):
        pass
    if backend.startswith("PyPDF2"):
        print("NOTE: %s cannot decode CJK text properly (it returns control "
              "characters). Install pdfminer.six for Chinese/Japanese/Korean:\n"
              "      python -m pip install pdfminer.six==20201018" % backend,
              file=sys.stderr)
    print("# backend=%s" % backend, file=sys.stderr)

    if a.output:
        dst = parent_of(a.output)
        write_text(dst, text, encoding="utf-8")
        print("wrote %d chars -> %s" % (len(text), dst))
    else:
        # never a bare print(): see safe_print's docstring (GBK console, 3.4)
        safe_print(text)


def cmd_tables(a):
    if not _have("pdfplumber"):
        raise SystemExit(
            "ERROR: tables need pdfplumber (Python 3.8+).\n"
            "  On Python 3.8+:  python -m pip install pdfplumber\n"
            "  On Windows XP / Python 3.4 pdfplumber cannot be installed; use\n"
            "    'text' (pdfminer.six) and reconstruct the table from the "
            "coordinates with\n"
            "    'python -m pdfminer.high_level' style layout output instead.")
    import pdfplumber
    with pdfplumber.open(str(expand(a.input))) as pdf:
        n = 0
        for pi, page in enumerate(pdf.pages, 1):
            for ti, t in enumerate(page.extract_tables() or [], 1):
                n += 1
                print("### page %d table %d" % (pi, ti))
                for row in t:
                    print("\t".join((c or "").replace("\n", " ").replace("\t", " ")
                                    for c in row))
                print()
        if not n:
            print("no tables detected", file=sys.stderr)


def cmd_info(a):
    src = expand(a.input)
    if not os.path.isfile(src):
        raise SystemExit("ERROR: no such file: %s" % src)
    L = lib()
    reader = L.read(src)
    pages = L.pages(reader)
    first = pages[0]
    w_pt, h_pt = L.page_box(first)

    enc = getattr(reader, "is_encrypted", None)
    if enc is None:
        enc = getattr(reader, "isEncrypted", False)
    if callable(enc):
        enc = enc()

    d = {
        "file": src,
        "bytes": os.path.getsize(src),
        "pages": len(pages),
        "encrypted": bool(enc),
        "page1_size_pt": [round(w_pt, 3), round(h_pt, 3)],
        "page1_size_mm": [round(w_pt * 25.4 / 72, 1), round(h_pt * 25.4 / 72, 1)],
        "metadata": L.metadata(reader),
        "pdf_library": "%s %s" % (L.name, L.version or "?"),
    }
    # Does the doc contain real raster images? This tells you whether a raster
    # extractor could ever return anything - and why text-only PDFs render to
    # nothing under page.images.
    raster = 0
    supported = True
    for p in pages:
        if not L.page_has_images_api(p):
            supported = False
            break
        raster += len(L.embedded_images(p))
    if supported:
        d["embedded_raster_images"] = raster
        d["render_advice"] = (
            "use pdf_render.py (real rasterization)" if raster == 0 else
            "%d embedded raster image(s) present; pdf_render.py is still the "
            "right way to check layout" % raster)
    else:
        d["embedded_raster_images"] = None
        d["render_advice"] = (
            "%s %s has no page.images API - use pdf_render.py to see pages, and "
            "note that raster extraction is unavailable on this build"
            % (L.name, L.version or "?"))
    d["has_acroform"] = bool(L.get_fields(reader))
    d["field_count"] = len(L.get_fields(reader) or {})
    print(json.dumps(d, indent=2, ensure_ascii=False))


def cmd_merge(a):
    L = lib()
    w = L.writer()
    total = 0
    for p in a.inputs:
        src = expand(p)
        if not os.path.isfile(src):
            raise SystemExit("ERROR: missing input %s" % src)
        reader = L.read(src)
        L.w_append_reader(w, reader)
        total += L.page_count(reader)
    dst = L.w_write(w, a.output)
    print("merged %d file(s) / %d page(s) -> %s (%d bytes)"
          % (len(a.inputs), total, dst, os.path.getsize(dst)))


def cmd_split(a):
    L = lib()
    src = expand(a.input)
    if not os.path.isfile(src):
        raise SystemExit("ERROR: no such file: %s" % src)
    reader = L.read(src)
    pages = L.pages(reader)
    outdir = mkdir_p(expand(a.outdir))
    sel = parse_pages(a.pages, len(pages)) if a.pages else range(len(pages))
    for i in sel:
        w = L.writer()
        L.w_add_page(w, pages[i])
        stem = os.path.splitext(os.path.basename(src))[0]
        dst = L.w_write(w, os.path.join(outdir, "%s_p%03d.pdf" % (stem, i + 1)))
        print("page %3d -> %s" % (i + 1, dst))


def cmd_fields(a):
    L = lib()
    src = expand(a.input)
    reader = L.read(src)
    fields = L.get_fields(reader) or {}
    if not fields:
        print("no AcroForm fields (this PDF is not a fillable form)")
        return
    for name in sorted(fields):
        f = fields[name]
        try:
            ft = f.get("/FT")
            val = f.get("/V")
        except AttributeError:
            ft, val = getattr(f, "field_type", None), getattr(f, "value", None)
        print("%-32s type=%-8s value=%r" % (name, ft, val))


def cmd_fill(a):
    """Fill an AcroForm text field on any platform, viewer and Python version.

    Why this does not just call pypdf's fill helper:

    1. `update_page_form_field_values(..., auto_regenerate=False)` writes only
       /V, so any viewer showing the cached appearance stream displays nothing.
    2. `auto_regenerate=True` rebuilds /N but encodes through the field's /DA
       font (normally /Helv = Latin-1). Every non-Latin-1 character becomes a
       literal "(??)" / "<3f3f>" - correct in /V, invisible on the page. Verified.
    3. Pointing /DA at a CID font (STSong-Light + UniGB-UCS2-H) still fails: the
       PDF only *references* that font, so viewers without the Adobe Asian font
       pack - pdfium (the Chrome engine), many mobile readers - render it blank.
       Verified: a hand-written /N with the correct `<5F204E09> Tj` rendered as
       an empty box under pdfium.
    4. Even pure-ASCII values in a pypdf-generated /N stream can render blank
       under pdfium although the stream is structurally valid (`(John) Tj` with
       /Helv properly defined). Form appearance streams are simply not portable.

    So: write /V for the data layer AND stamp the text into the page content
    stream with reportlab. Stamped text is ordinary page content, so it renders
    identically under pdfium, MuPDF, Ghostscript, Preview and Acrobat, on Python
    3.4 through current.

    Note that /V alone is not enough for extraction either: PyPDF2 1.28.6 does
    not surface /V through extract_text, which is exactly why stamping matters on
    XP - without it a filled form is both invisible and unextractable there.
    """
    import io
    L = lib()
    generic = L.generic

    src_path = expand(a.input)
    if not os.path.isfile(src_path):
        raise SystemExit("ERROR: no such file: %s" % src_path)
    reader = L.read(src_path)

    updates = {}
    for kv in (a.set or []):
        if "=" not in kv:
            raise SystemExit("ERROR: --set expects NAME=VALUE, got %r" % kv)
        k, v = kv.split("=", 1)
        updates[k] = v

    # 1) locate every text-field rectangle: page index + rect in PDF user space
    rects = {}
    existing = []
    src_pages = L.pages(reader)
    for pno, page in enumerate(src_pages):
        for annot in L.annots(page):
            name = annot.get("/T")
            if name is None:
                continue
            name = str(name)
            existing.append(name)
        for name, (x0, y0, x1, y1) in field_rects(page).items():
            rects[name] = (pno, x0, y0, x1, y1)

    if not existing:
        raise SystemExit("ERROR: %s has no form fields (not a fillable AcroForm)"
                         % src_path)
    unknown = [k for k in updates if k not in existing]
    if unknown:
        print("WARNING: field name(s) not in this form: %s" % unknown,
              file=sys.stderr)
        print("         available: %s" % sorted(set(existing)), file=sys.stderr)

    non_latin1 = dict((k, v) for k, v in updates.items()
                      if k in rects and any(ord(ch) > 255 for ch in str(v)))
    font_name = None
    if non_latin1:
        try:
            font_name = _cjk_font_name()
        except RuntimeError as exc:
            print("WARNING: %s" % exc, file=sys.stderr)
            print("         non-Latin values go into /V but may render as ?? "
                  "in some viewers.", file=sys.stderr)

    # 2) build a copy of the document to write /V into
    writer = L.writer()
    L.w_append_reader(writer, reader)
    # Pages carry /Annots, but PyPDF2 1.x does not carry the catalog-level
    # /AcroForm with them - without it the output is not a form any more.
    if existing and not L.w_preserve_acroform(writer, reader):
        print("WARNING: could not copy /AcroForm into the output; the values "
              "are stamped on the page but the result may no longer be a "
              "fillable form.", file=sys.stderr)

    w_pages = L.w_pages(writer)
    for pno, name in ((v[0], k) for k, v in rects.items()):
        if name in updates and pno < len(w_pages):
            L.set_field_value(w_pages[pno], name, str(updates[name]))
            if font_name:
                L.set_field_da(w_pages[pno], name, "/%s 12 Tf 0 g" % font_name)

    # 3) visual layer: stamp values into the page content stream.
    #    The overlay canvas gets the form's own page count so overlay page N
    #    always lands on form page N - emitting only used pages would shift
    #    everything after the first gap.
    stamped = dict((k, v) for k, v in updates.items() if k in rects)
    if stamped:
        try:
            from reportlab.pdfgen import canvas
        except ImportError as exc:
            raise SystemExit("ERROR: filling needs reportlab: %s\n"
                             "  Python 3.6+: python -m pip install reportlab\n"
                             "  XP/3.4:      python -m pip install "
                             "reportlab==3.5.23" % exc)
        per_page = {}
        for name, val in stamped.items():
            pno, x0, y0, x1, y1 = rects[name]
            per_page.setdefault(pno, []).append((x0, y0, x1, y1, str(val)))
        pw, ph = L.page_box(src_pages[0])
        buf = io.BytesIO()
        c = canvas.Canvas(buf, pagesize=(pw, ph))
        size = a.fontsize
        total_pages = len(w_pages)
        for pno in range(total_pages):
            for (x0, y0, x1, y1, val) in per_page.get(pno, []):
                needs_embed = any(ord(ch) > 255 for ch in val)
                c.setFont(font_name if (needs_embed and font_name)
                          else "Helvetica", size)
                c.setFillColorRGB(0, 0, 0)
                # baseline: vertically centred inside the field rect
                c.drawString(x0 + 2, y0 + max(1.0, (y1 - y0 - size) / 2.0), val)
            if pno < total_pages - 1:
                c.showPage()
        c.save()
        buf.seek(0)
        overlay = L.read_stream(buf)
        ov_pages = L.pages(overlay)
        for pno in sorted(per_page):
            if pno < len(ov_pages) and pno < len(w_pages):
                L.p_merge_page(w_pages[pno], ov_pages[pno])

    dst = L.w_write(writer, a.output)
    print("filled %d field(s) -> %s (%d bytes)"
          % (len(stamped), dst, os.path.getsize(dst)))
    if non_latin1 and font_name:
        print("  embedded font '%s' for non-Latin values: %s"
              % (font_name, sorted(non_latin1)))
    if non_latin1 and not font_name:
        print("  WARNING: no CJK font found - non-Latin values may render wrong",
              file=sys.stderr)
    print("VERIFY visually - form filling fails silently:")
    print('  python "%s" "%s"'
          % (os.path.join(os.path.dirname(os.path.abspath(__file__)), "pdf_render.py"),
             dst))


def _cjk_font_name():
    """Register (and return the name of) a font that can render non-Latin text.

    Imports pdf_font.py from this same directory, so the skill stays relocatable -
    never hardcode an absolute path here.
    """
    here = os.path.dirname(os.path.abspath(__file__))
    if here not in sys.path:
        sys.path.insert(0, here)
    from pdf_font import register_cjk_font
    return register_cjk_font()


def cmd_images(a):
    L = lib()
    src = expand(a.input)
    if not os.path.isfile(src):
        raise SystemExit("ERROR: no such file: %s" % src)
    reader = L.read(src)
    outdir = mkdir_p(expand(a.outdir))
    n = 0
    unsupported = False
    for pi, page in enumerate(L.pages(reader), 1):
        if not L.page_has_images_api(page):
            unsupported = True
            break
        for ii, (name, data) in enumerate(L.embedded_images(page), 1):
            safe = str(name).replace("/", "_").replace("\\", "_")
            dst = os.path.join(outdir, "p%03d_i%02d_%s" % (pi, ii, safe))
            with open(dst, "wb") as f:
                f.write(data)
            n += 1
            print("page %d img %d -> %s (%d bytes)" % (pi, ii, dst, len(data)))
    if unsupported:
        print("%s %s has no page.images API, so embedded images cannot be "
              "listed on this build.\nTo see the pages, render them: "
              "python pdf_render.py %s" % (L.name, L.version or "?", src))
        return
    if not n:
        print("no embedded raster images. NOTE: this does not mean the page is "
              "blank - text, tables and vector art are not raster objects.\n"
              "To see the page, use: python pdf_render.py %s" % src)


def main():
    ap = argparse.ArgumentParser(
        description="Cross-platform PDF operations (Python 3.4 - current).",
        formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    sub = ap.add_subparsers(dest="cmd")
    sub.required = True          # add_subparsers(required=True) is Python 3.7+

    p = sub.add_parser("text", help="extract text")
    p.add_argument("input")
    p.add_argument("--pages")
    p.add_argument("-o", "--output")
    p.set_defaults(fn=cmd_text)

    p = sub.add_parser("tables", help="dump tables as TSV (pdfplumber)")
    p.add_argument("input")
    p.set_defaults(fn=cmd_tables)

    p = sub.add_parser("info", help="document info as JSON")
    p.add_argument("input")
    p.set_defaults(fn=cmd_info)

    p = sub.add_parser("merge", help="merge several PDFs")
    p.add_argument("inputs", nargs="+")
    p.add_argument("-o", "--output", required=True)
    p.set_defaults(fn=cmd_merge)

    p = sub.add_parser("split", help="split into single-page PDFs")
    p.add_argument("input")
    p.add_argument("-o", "--outdir", required=True)
    p.add_argument("--pages")
    p.set_defaults(fn=cmd_split)

    p = sub.add_parser("fields", help="list form fields")
    p.add_argument("input")
    p.set_defaults(fn=cmd_fields)

    p = sub.add_parser("fill", help="fill an AcroForm")
    p.add_argument("input")
    p.add_argument("-o", "--output", required=True)
    p.add_argument("--set", action="append", required=True, metavar="NAME=VALUE")
    p.add_argument("--fontsize", type=float, default=11.0,
                   help="font size used to stamp values (default 11)")
    p.set_defaults(fn=cmd_fill)

    p = sub.add_parser("images", help="extract embedded raster images (NOT a render)")
    p.add_argument("input")
    p.add_argument("-o", "--outdir", required=True)
    p.set_defaults(fn=cmd_images)

    a = ap.parse_args()
    a.fn(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
