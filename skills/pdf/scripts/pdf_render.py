#!/usr/bin/env python3
"""Render PDF pages to PNG so they can be inspected visually.

Windows / macOS / Linux. Picks the first available backend automatically:
    pypdfium2  ->  PyMuPDF (fitz)  ->  pdf2image+poppler

IMPORTANT: this does a real page rasterization (text, tables, vector graphics,
everything). pypdf's `page.images` does NOT - it only extracts embedded raster
images that already exist in the file, and returns nothing for a PDF built by
reportlab / matplotlib / LaTeX. Never use `page.images` as a render method.

Usage:
    python pdf_render.py INPUT.pdf [-o OUTDIR] [--scale 2.0]
                                  [--pages 1,3,5-8] [--format png|jpg]
                                  [--max-width 1600] [--dpi 150]

Exit code: 0 on success, 2 on usage/backend error.
"""
from __future__ import print_function

import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pdf_compat import mkdir_p, expand   # os.path based: pathlib is 3.4+/3.5+ only

if hasattr(sys.stdout, "reconfigure"):          # Python 3.7+; no-op on 3.4
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")


def find_on_path(name):
    """shutil.which replacement (shutil.which is 3.3+, absent on Python 2.7).
    Walks PATH and PATHEXT, which is how Windows resolves executables."""
    pathext = os.environ.get("PATHEXT", ".COM;.EXE;.BAT;.CMD").split(os.pathsep)
    exts = [""] + [e for e in pathext if e]
    for d in os.environ.get("PATH", "").split(os.pathsep):
        if not d:
            continue
        for e in exts:
            cand = os.path.join(d, name + e)
            if os.path.isfile(cand):
                return cand
    return None


def import_pymupdf():
    """Import PyMuPDF under whichever name this version uses, or None.

    PyMuPDF 2.x renamed the module to `pymupdf` and kept `fitz` as a deprecated
    shim that emits a FutureWarning on import. PyMuPDF <= 1.x (including 1.16.6,
    the last build with a Windows XP / Python 3.4 wheel) only has `fitz`. Prefer
    the new name to avoid the warning; fall back to the old one so XP still works.
    """
    try:
        import pymupdf            # PyMuPDF >= 2.0
        return pymupdf
    except ImportError:
        pass
    try:
        import fitz               # PyMuPDF <= 1.x, and the 2.x deprecation shim
        return fitz
    except ImportError:
        return None


class Backend:
    """Uniform page-rasterization backend. Open once, render many pages."""

    def __init__(self, name, path):
        self.name = name
        self.path = str(path)
        self._doc = None
        if name == "pypdfium2":
            import pypdfium2 as pdfium
            self._mod = pdfium
            self._doc = pdfium.PdfDocument(self.path)
        elif name == "fitz":
            fitz = import_pymupdf()
            self._mod = fitz
            # fitz.open() is only an alias for Document and does not exist in
            # PyMuPDF 1.16.6 - the last release with a Windows XP / Python 3.4
            # wheel. Verified: 1.16.6's fitz.py defines class Document but no
            # module-level open().
            opener = getattr(fitz, "open", None)
            if opener is None:
                opener = fitz.Document
            self._doc = opener(self.path)
        elif name == "pdf2image":
            from pdf2image import convert_from_path
            self._fn = convert_from_path

    def page_count(self):
        if self.name == "fitz":
            n = getattr(self._doc, "page_count", None)
            if n is None:
                n = getattr(self._doc, "pageCount", None)   # PyMuPDF < 1.19
                if callable(n):
                    n = n()
            return int(n)
        return len(self._doc)

    def render(self, index0, scale, dpi):
        """Return a PIL.Image for the page (0-based index), or None."""
        if self.name == "pypdfium2":
            page = self._doc[index0]
            # may_draw_forms makes widget annotations (form fields) part of the
            # rasterization; without it a filled form looks empty even though
            # /V is correct. Kwarg name differs by pypdfium2 version, so try both.
            for kw in ({"may_draw_forms": True}, {"draw_forms": True}, {}):
                try:
                    return page.render(scale=scale, **kw).to_pil()
                except TypeError:
                    continue
            return page.render(scale=scale).to_pil()
        if self.name == "fitz":
            from PIL import Image
            doc = self._doc
            if hasattr(doc, "loadPage"):          # PyMuPDF < 1.19
                page = doc.loadPage(index0)
            else:
                page = doc[index0]
            matrix = self._mod.Matrix(scale, scale)
            # PyMuPDF renamed everything in 1.19. Version 1.16.6 is the last
            # build with a Windows XP / Python 3.4 wheel, so both spellings of
            # every call have to be supported.
            if hasattr(page, "get_pixmap"):
                pix = page.get_pixmap(matrix=matrix)
            else:
                pix = page.getPixmap(matrix=matrix)
            alpha = getattr(pix, "alpha", 0)
            n = getattr(pix, "n", 3)
            mode = "RGBA" if (n - alpha) >= 4 or alpha else "RGB"
            if mode == "RGBA" and n - alpha < 4:
                mode = "RGB"
            return Image.frombytes(mode, (pix.width, pix.height), pix.samples)
        # pdf2image renders by 1-based page numbers
        imgs = self._fn(self.path, dpi=dpi, first_page=index0 + 1, last_page=index0 + 1)
        return imgs[0] if imgs else None

    def close(self):
        try:
            if self._doc is not None:
                self._doc.close()
        except Exception:
            pass


def available_backends():
    """Names in preference order that can actually be imported/used here."""
    ok = []
    try:
        import pypdfium2  # noqa: F401
        ok.append("pypdfium2")
    except ImportError:
        pass
    if import_pymupdf() is not None:
        ok.append("fitz")
    try:
        from pdf2image import convert_from_path  # noqa: F401
        # pdf2image is only a wrapper: poppler's pdftoppm must be reachable.
        # shutil.which is 3.3+ and absent on Python 2.7, so search PATH by hand.
        if find_on_path("pdftoppm") is not None:
            ok.append("pdf2image")
        else:
            print("note: pdf2image is installed but poppler (pdftoppm) is not on "
                  "PATH - skipping it.", file=sys.stderr)
    except ImportError:
        pass
    return ok


def open_backend(path, prefer=None):
    """Try each backend; return the first that opens this file."""
    order = available_backends()
    if prefer:
        if prefer not in order:
            print("note: requested backend '%s' is not usable here (not "
                  "installed%s); falling back to %s."
                  % (prefer,
                     ", or poppler missing" if prefer == "pdf2image" else "",
                     order[0] if order else "none"), file=sys.stderr)
        order = ([p for p in order if p == prefer] +
                 [p for p in order if p != prefer])
    errors = []
    for name in order:
        try:
            return Backend(name, path)
        except Exception as exc:
            errors.append("%s: %s" % (name, exc))
    if errors:
        print("backend attempts failed:\n  " + "\n  ".join(errors), file=sys.stderr)
    return None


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
    bad = [i + 1 for i in out if i < 0 or i >= total]
    if bad:
        raise ValueError("page(s) out of range (doc has %d): %s" % (total, bad))
    return sorted(out)


def main():
    ap = argparse.ArgumentParser(description="Render PDF pages to images.")
    ap.add_argument("input")
    ap.add_argument("-o", "--outdir", default=None,
                    help="output directory (default: <input>_pages next to the PDF)")
    ap.add_argument("--scale", type=float, default=2.0,
                    help="zoom factor; 2.0 ~= 144 dpi. Default 2.0")
    ap.add_argument("--dpi", type=int, default=150,
                    help="dpi hint, used only by the pdf2image backend")
    ap.add_argument("--pages", default=None, help="e.g. 1,3,5-8 (1-based)")
    ap.add_argument("--format", default="png", choices=["png", "jpg", "jpeg"])
    ap.add_argument("--backend", default=None,
                    choices=["pypdfium2", "fitz", "pdf2image"],
                    help="force a backend (default: first available)")
    ap.add_argument("--max-width", type=int, default=None,
                    help="downscale so width <= N px (keeps file size sane for "
                         "large pages; quality checks still work)")
    args = ap.parse_args()

    src = expand(args.input)
    if not os.path.isfile(src):
        print("ERROR: no such file: %s" % src, file=sys.stderr)
        return 2

    backend = open_backend(src, prefer=args.backend)
    if backend is None:
        print("ERROR: no working PDF render backend. Install one of:", file=sys.stderr)
        print("  pypdfium2 : python -m pip install pypdfium2   <- best default: "
              "pure wheel, no system deps, same on Win/mac/Linux", file=sys.stderr)
        print("  PyMuPDF   : python -m pip install PyMuPDF", file=sys.stderr)
        print("  pdf2image : needs poppler too - there is no official poppler build "
              "for Windows (and none at all for Windows XP), so download a Windows "
              "poppler package and add its bin dir to PATH", file=sys.stderr)
        print("Run pdf_env.py for the exact command for this machine.", file=sys.stderr)
        return 2

    try:
        total = backend.page_count()
        pages = parse_pages(args.pages, total)
    except SystemExit:
        raise
    except Exception as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return 2

    stem = os.path.splitext(os.path.basename(src))[0]
    outdir = mkdir_p(expand(args.outdir) if args.outdir
                     else os.path.join(os.path.dirname(src), stem + "_pages"))

    ext = "jpg" if args.format in ("jpg", "jpeg") else "png"
    print("backend=%s  file=%s  pages=%d  rendering=%s"
          % (backend.name, os.path.basename(src), total, [p + 1 for p in pages]))
    written = []
    for i in pages:
        img = backend.render(i, args.scale, args.dpi)
        if img is None:
            print("  page %d: FAILED to rasterize" % (i + 1), file=sys.stderr)
            continue
        if args.max_width and img.width > args.max_width:
            ratio = args.max_width / float(img.width)
            img = img.resize((args.max_width, max(1, int(img.height * ratio))))
        name = "%s_p%03d.%s" % (stem, i + 1, ext)
        dst = os.path.join(outdir, name)
        if ext == "jpg" and img.mode in ("RGBA", "P"):
            img = img.convert("RGB")
        try:
            img.save(dst)
        except Exception as exc:
            # Pillow can fail on very long or unusual paths; encode in memory
            # and write bytes ourselves (also the fix for non-ASCII paths when
            # a third-party lib uses a narrow-char API internally).
            import io
            buf = io.BytesIO()
            img.save(buf, format="JPEG" if ext == "jpg" else "PNG")
            with open(dst, "wb") as fh:
                fh.write(buf.getvalue())
            print("  (note: direct save failed [%s], used in-memory fallback)" % exc)
        written.append(dst)
        print("  page %3d -> %s  (%dx%d)" % (i + 1, dst, img.width, img.height))

    backend.close()
    print("\nWrote %d image(s) to %s" % (len(written), outdir))
    print("Inspect every image before delivering the PDF. Text extraction "
          "misses layout, clipping, overlap and black-box font failures; "
          "only the rendered image shows them.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
