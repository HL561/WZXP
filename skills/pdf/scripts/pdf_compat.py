#!/usr/bin/env python3
"""Compatibility layer over the PDF libraries, Python 3.4 (Windows XP) through 3.13.

Why this file exists: the PDF ecosystem renamed nearly everything twice, and the
versions that still run on Windows XP are frozen at the *old* names.

Windows XP caps out at Python 3.4.4 (3.5.0 and later are documented by
python.org as "cannot be used on Windows XP or earlier"). On Python 3.4 the
newest installable set is:

    PyPDF2     1.28.6   (pure py3-none-any wheel; no `pypdf` exists for 3.4)
    reportlab  3.5.23   (cp34-win32 / cp34-win_amd64 wheels)
    PyMuPDF    1.16.6   (cp34-win32 / cp34-win_amd64 wheels)  <- only renderer
    Pillow     5.4.1    (cp34-win32)

    pypdfium2  NOT AVAILABLE (no cp34 wheel; bundled pdfium needs Vista+ APIs)
    pdfplumber NOT AVAILABLE (requires Python >= 3.8)
    pdfminer.six NOT AVAILABLE as a py3.4 wheel

So the API surface differs a lot between machines:

| operation            | pypdf 3-7 / PyPDF2 2-3 | PyPDF2 1.28.6        | PyPDF2 1.26      |
|----------------------|------------------------|----------------------|------------------|
| reader class         | PdfReader              | PdfReader            | PdfFileReader    |
| writer class         | PdfWriter              | PdfWriter            | PdfFileWriter    |
| page list            | reader.pages           | reader.pages         | getNumPages()    |
| page box             | page.mediabox          | page.mediaBox        | page.mediaBox    |
| extract text         | page.extract_text()    | extract_text()       | extractText()    |
| merge a whole reader | writer.append(r)       | appendPagesFromReader| appendPagesFrom..|
| add one page         | writer.add_page(p)     | add_page(p)          | addPage(p)       |
| merge onto a page    | page.merge_page(p)     | merge_page(p)        | mergePage(p)     |
| form fields          | reader.get_fields()    | get_fields()         | getFields()      |
| embedded raster      | page.images            | ABSENT               | ABSENT           |

Everything below is resolved with hasattr() at runtime rather than by parsing
version strings: version numbering in this ecosystem has been reset, renamed and
forked often enough that string comparison is the fragile choice.

Only stdlib is used here. Python 3.4-safe: no f-strings, no `mkdir(exist_ok=)`,
no `add_subparsers(required=)`, no `subprocess.run`.
"""
import errno
import io
import os
import sys

if hasattr(sys.stdout, "reconfigure"):        # Python 3.7+
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

# --------------------------------------------------------------------------
# filesystem helpers (Windows XP -> Windows 11, Python 2.7 / 3.4 -> current)
#
# pathlib is deliberately NOT used. `Path.expanduser()` needs Python 3.5,
# `Path.write_text(newline=)` needs 3.10, and pathlib is a third-party package
# on Python 2.7 - all of which break on the interpreters a Windows XP box can
# actually run (2.7 or 3.4.4). Everything below is os.path based and returns
# plain `str` paths, which every library here accepts.
# --------------------------------------------------------------------------


def expand(path):
    """Expand ~ and make the path absolute. The os.path replacement for
    Path(p).expanduser(), which does not exist before Python 3.5."""
    s = os.path.expanduser(str(path))
    return os.path.abspath(s)


def mkdir_p(path):
    """mkdir -p. Returns the directory path as str.
    os.makedirs grew exist_ok only in Python 3.2, so test first instead."""
    d = os.path.abspath(str(path))
    if not os.path.isdir(d):
        try:
            os.makedirs(d)
        except OSError as exc:
            if exc.errno != errno.EEXIST:
                raise
    return d


def parent_of(path):
    """Ensure the parent directory of a file path exists; return the file path as str."""
    f = os.path.abspath(str(path))
    mkdir_p(os.path.dirname(f))
    return f


def open_write(path):
    """open(path,'wb') after creating parent dirs. Returns (file, path_str)."""
    f = parent_of(path)
    return open(f, "wb"), f


def read_text(path, encoding="utf-8"):
    """Read a text file. io.open exists on Python 2.7 too, unlike open(encoding=)."""
    fp = io.open(str(path), "r", encoding=encoding, newline="")
    try:
        return fp.read()
    finally:
        fp.close()


def write_text(path, text, encoding="utf-8"):
    """Write a text file with LF endings.
    Replaces Path.write_text(text, encoding=..., newline="\n"): the newline
    keyword argument only exists from Python 3.10."""
    f = parent_of(path)
    fp = io.open(f, "w", encoding=encoding, newline="\n")
    try:
        fp.write(text if isinstance(text, type(u"")) else text.decode("utf-8"))
    finally:
        fp.close()
    return f


def walk_files(root, max_depth=None):
    """Yield every file path under root (recursively). Replaces Path.rglob("*"),
    which does not exist before Python 3.5."""
    root = os.path.abspath(str(root))
    base_depth = root.rstrip(os.sep).count(os.sep)
    for dirpath, _dirnames, filenames in os.walk(root):
        if max_depth is not None:
            if dirpath.rstrip(os.sep).count(os.sep) - base_depth >= max_depth:
                continue
        for fn in filenames:
            yield os.path.join(dirpath, fn)


# --------------------------------------------------------------------------
# library discovery
# --------------------------------------------------------------------------

# Import order matters: `pypdf` is the maintained fork and is tried first.
# Override with the env var PDF_SKILL_LIB=PyPDF2 when both are installed and you
# specifically need the legacy API (e.g. reproducing a Windows XP / Python 3.4
# environment, where only PyPDF2 exists).
DEFAULT_ORDER = ("pypdf", "PyPDF2")


class PdfLib(object):
    """Uniform facade over pypdf / PyPDF2 (any generation)."""

    def __init__(self, prefer=None):
        self.mod = None
        self.name = None
        self.version = None
        self.generic = None
        self.Reader = None
        self.Writer = None
        self.Merger = None
        self._caps = {}
        self.prefer = prefer or os.environ.get("PDF_SKILL_LIB")
        self._load()

    # -- import ---------------------------------------------------------
    def _candidates(self):
        order = list(DEFAULT_ORDER)
        if self.prefer:
            order = ([self.prefer] if self.prefer in order else [self.prefer]) + \
                    [m for m in order if m != self.prefer]
        return order

    def _load(self):
        errors = []
        for modname in self._candidates():
            try:
                mod = __import__(modname, fromlist=["__version__"])
            except ImportError as exc:
                errors.append("%s: %s" % (modname, exc))
                continue
            self.mod = mod
            self.name = modname
            self.version = getattr(mod, "__version__", None)
            try:
                self.generic = __import__(modname + ".generic", fromlist=["*"])
            except ImportError:
                self.generic = mod

            self.Reader = getattr(mod, "PdfReader", None) or \
                getattr(mod, "PdfFileReader", None)
            self.Writer = getattr(mod, "PdfWriter", None) or \
                getattr(mod, "PdfFileWriter", None)
            self.Merger = getattr(mod, "PdfMerger", None) or \
                getattr(mod, "PdfFileMerger", None)
            if self.Reader is None or self.Writer is None:
                errors.append("%s: no Reader/Writer class found" % modname)
                self.mod = None
                continue
            self._probe_capabilities()
            return
        raise ImportError(
            "no PDF library available (tried pypdf, PyPDF2).\n  " +
            "\n  ".join(errors) +
            "\nInstall: python -m pip install pypdf   (Python 3.6+)"
            "\n     or: python -m pip install PyPDF2==1.28.6   (Python 3.4 / XP)")

    def _probe_capabilities(self):
        """Detect feature presence once, on a throwaway object."""
        w = self.Writer()
        r_methods = [m for m in dir(w)]
        self._caps = {
            "writer.append": "append" in r_methods,
            "writer.appendPagesFromReader": "appendPagesFromReader" in r_methods,
            "writer.add_page": "add_page" in r_methods,
            "writer.addPage": "addPage" in r_methods,
            "writer.update_page_form_field_values":
                "update_page_form_field_values" in r_methods,
            "writer.updatePageFormFieldValues":
                "updatePageFormFieldValues" in r_methods,
            "writer.set_need_appearances_writer":
                "set_need_appearances_writer" in r_methods,
            "writer._root_object": hasattr(w, "_root_object"),
            "writer._add_object": hasattr(w, "_add_object"),
        }
        # page-level features need a real page; probe lazily via has_page_images
        self._caps["generic.NameObject"] = hasattr(self.generic, "NameObject")

    def capability(self, key):
        return self._caps.get(key, False)

    def capabilities(self):
        return dict(self._caps)

    # -- reader ---------------------------------------------------------
    def read(self, path, password=""):
        r = self.Reader(str(path))
        enc = getattr(r, "is_encrypted", None)
        if enc is None:
            enc = getattr(r, "isEncrypted", False)
        if callable(enc):
            enc = enc()
        if enc:
            dec = getattr(r, "decrypt", None)
            if dec is None:
                raise RuntimeError("%s is encrypted and this PyPDF2 build "
                                   "cannot decrypt it" % path)
            try:
                dec(password or "")
            except Exception as exc:
                raise RuntimeError("%s is password-protected: %s" % (path, exc))
        return r

    def read_stream(self, stream):
        """Open a PDF from a BytesIO / file object (used for reportlab overlays).

        Both pypdf and PyPDF2 1.x accept a file-like object here.
        """
        return self.Reader(stream)

    def pages(self, reader):
        """Return a sequence of page objects, on any generation."""
        p = getattr(reader, "pages", None)
        if p is not None:
            try:
                return list(p)
            except TypeError:
                pass
        n = self.page_count(reader)
        get = getattr(reader, "getPage", None)
        return [get(i) for i in range(n)]

    def page_count(self, reader):
        p = getattr(reader, "pages", None)
        if p is not None:
            try:
                return len(p)
            except TypeError:
                pass
        for name in ("page_count", "getNumPages", "get_num_pages"):
            f = getattr(reader, name, None)
            if callable(f):
                return int(f())
            if isinstance(f, int):
                return f
        raise RuntimeError("cannot determine page count with %s %s"
                           % (self.name, self.version))

    def page_box(self, page):
        """(width_pt, height_pt) of a page, on any generation."""
        box = None
        for attr in ("mediabox", "mediaBox", "MediaBox"):
            box = getattr(page, attr, None)
            if box is not None:
                break
        if box is None:
            raise RuntimeError("page has no mediabox/mediaBox attribute")
        # modern: box.width/box.height ; old: box[2]-box[0]
        w = getattr(box, "width", None)
        h = getattr(box, "height", None)
        if w is not None and h is not None:
            return float(w), float(h)
        vals = [float(v) for v in box]
        return vals[2] - vals[0], vals[3] - vals[1]

    def page_size(self, page):
        """(x0, y0, x1, y1) in PDF user space (y up from page bottom)."""
        box = None
        for attr in ("mediabox", "mediaBox", "MediaBox"):
            box = getattr(page, attr, None)
            if box is not None:
                break
        vals = [float(v) for v in box]
        return vals[0], vals[1], vals[2], vals[3]

    def extract_text(self, page):
        for name in ("extract_text", "extractText"):
            f = getattr(page, name, None)
            if callable(f):
                try:
                    return f() or ""
                except Exception:
                    return ""
        return ""

    def page_has_images_api(self, page):
        return hasattr(page, "images")

    def embedded_images(self, page):
        """List of (name, bytes). Empty if this build has no images API."""
        imgs = getattr(page, "images", None)
        if imgs is None:
            return []
        out = []
        for im in imgs:
            try:
                out.append((getattr(im, "name", "image"), im.data))
            except Exception:
                continue
        return out

    def _resolve(self, ref):
        """Dereference an indirect object on any PyPDF2 / pypdf version.

        PyPDF2 <= 1.28 spells it getObject(); pypdf and PyPDF2 2.x spell it
        get_object(). Calling only one of them raises AttributeError on the
        other, and swallowing that exception is what made annots() return an
        empty list on PyPDF2 1.26 (so form filling claimed "no fields").
        A plain dict has neither method and is already resolved - return it.
        """
        for name in ("get_object", "getObject"):
            fn = getattr(ref, name, None)
            if callable(fn):
                return fn()
        return ref

    def annots(self, page):
        a = page.get("/Annots")
        if not a:
            return []
        out = []
        for ref in a:
            try:
                obj = self._resolve(ref)
            except Exception:
                continue
            if obj is not None:
                out.append(obj)
        return out

    def get_fields(self, reader):
        for name in ("get_fields", "getFields"):
            f = getattr(reader, name, None)
            if callable(f):
                try:
                    return f() or {}
                except Exception:
                    return {}
        return {}

    def metadata(self, reader):
        md = getattr(reader, "metadata", None)
        if md is None:
            f = getattr(reader, "getDocumentInfo", None)
            md = f() if callable(f) else None
        try:
            return dict((str(k), str(v)) for k, v in (md or {}).items())
        except Exception:
            return {}

    # -- writer ---------------------------------------------------------
    def writer(self):
        return self.Writer()

    def w_append_reader(self, writer, reader):
        if hasattr(writer, "append"):
            writer.append(reader)
        elif hasattr(writer, "appendPagesFromReader"):
            writer.appendPagesFromReader(reader)
        elif hasattr(writer, "append_pages_from_reader"):
            writer.append_pages_from_reader(reader)
        else:
            # last resort: page by page
            for p in self.pages(reader):
                self.w_add_page(writer, p)

    # Keys that must NOT be inlined when rebuilding a form dictionary.
    # /P is the widget's back-pointer to its page and /Parent points up the field
    # tree; copying either makes the copy recurse (page -> /Annots -> widget ->
    # /P -> page ...) and produced a 124 KB file of duplicated page trees whose
    # fields pypdf could no longer resolve. The page keeps its own /Annots, so the
    # widgets stay reachable without these.
    _SKIP_FORM_KEYS = ('/P', '/Parent')

    _SKIP_FORM_KEYS = ('/P', '/Parent')

    def _add_indirect(self, writer, obj):
        """Register obj in the writer so it gets a real indirect reference.

        pypdf's get_fields() reads .indirect_reference on each field and raises
        AttributeError on an inline dict (measured on 7.1.1), so passing plain
        dictionaries is not enough - they must become indirect objects.
        """
        for attr in ('_add_object', 'add_object', '_addObject'):
            fn = getattr(writer, attr, None)
            if callable(fn):
                return fn(obj)
        return obj

    def _clone_into_writer(self, writer, obj, depth=0):
        """Rebuild a PDF object inside the writer, keeping the indirect-ness."""
        if depth > 8:
            return obj
        generic = self.generic
        try:
            if hasattr(obj, 'get_object'):
                obj = obj.get_object()
            elif hasattr(obj, 'getObject'):
                obj = obj.getObject()
        except Exception:
            pass

        if isinstance(obj, dict):
            out = generic.DictionaryObject()
            for k, v in obj.items():
                key = str(k)
                if key in self._SKIP_FORM_KEYS:
                    continue
                try:
                    out[generic.NameObject(key)] = self._clone_into_writer(
                        writer, v, depth + 1)
                except Exception:
                    continue
            # depth 0 is the /AcroForm dict itself; everything below it that is a
            # dictionary becomes an indirect object, which is what viewers expect
            if depth >= 0:
                try:
                    return self._add_indirect(writer, out)
                except Exception:
                    return out
            return out
        if isinstance(obj, (list, tuple)) or type(obj).__name__ == 'ArrayObject':
            arr = generic.ArrayObject()
            for v in obj:
                arr.append(self._clone_into_writer(writer, v, depth + 1))
            return arr
        return obj

    def w_preserve_acroform(self, writer, reader):
        """Rebuild /AcroForm around the writer's own widget objects.

        Two independent failures made this necessary:

        * PyPDF2 1.x appendPagesFromReader() copies pages (hence /Annots) but not
          the catalog-level /AcroForm, so the output kept every widget and stopped
          being a form. Verified on PyPDF2 1.26.0.
        * pypdf 7.x keeps the /AcroForm key but the reference is unusable, and a
          naive clone creates a SECOND copy of every field: the copy is what
          /Fields lists, it carries the source /V (empty), while the values that
          set_field_value wrote live on the page's /Annots widgets. Verified on
          pypdf 7.1.1 - `fields` listed the names with value='' right after a
          successful `fill`.

        So the containers are new but the field objects are the writer's own,
        reused by reference. Exactly one copy of each field exists, and it is the
        one holding the values. /P and /Parent are dropped from the rebuilt
        container because the page already points at its widgets.
        """
        generic = self.generic
        src_root = None
        try:
            src_root = reader.trailer["/Root"]
        except Exception:
            for attr in ("root_object", "_root_object"):
                src_root = getattr(reader, attr, None)
                if src_root is not None:
                    break
        if src_root is None:
            return False
        try:
            acro = src_root.get("/AcroForm")
            if hasattr(acro, "get_object"):
                acro = acro.get_object()
        except Exception:
            return False
        if not acro:
            return False

        root = self.root_object(writer)
        if root is None:
            return False

        # collect the widgets the writer owns, keyed by their /T
        own = {}
        try:
            for page in self.w_pages(writer):
                for annot in self.annots(page):
                    t = annot.get("/T")
                    if t is not None:
                        own[str(t)] = annot
        except Exception:
            own = {}
        if not own:
            return False

        # rebuild the container, reusing the writer's widget objects
        new_acro = generic.DictionaryObject()
        for key in ("/DA", "/DR", "/NeedAppearances"):
            try:
                if key in acro:
                    new_acro[generic.NameObject(key)] = acro[key]
            except Exception:
                continue
        fields = generic.ArrayObject()
        try:
            listed = acro.get("/Fields") or []
        except Exception:
            listed = []
        seen = set()
        for ref in listed:
            obj = ref
            for attempt in ("get_object", "getObject"):
                if hasattr(obj, attempt):
                    try:
                        obj = getattr(obj, attempt)()
                        break
                    except Exception:
                        break
            t = obj.get("/T") if isinstance(obj, dict) else None
            if t is None:
                continue
            key = str(t)
            if key in seen or key not in own:
                continue
            seen.add(key)
            fields.append(self._as_indirect(writer, own[key]))

        if not fields:
            return False
        new_acro[generic.NameObject("/Fields")] = fields
        try:
            root[generic.NameObject("/AcroForm")] = self._as_indirect(writer, new_acro)
        except Exception:
            return False
        return True

    def _as_indirect(self, writer, obj):
        """Return an IndirectObject for `obj`, creating a reference if needed.

        pypdf only lists a field when the entry in /Fields is an indirect object;
        an inline dictionary makes get_fields() fail with a swallowed
        AttributeError ('DictionaryObject' object has no attribute
        'indirect_reference'), which surfaces as "not a fillable form".

        writer._add_object() returns the bare dict for an object it has already
        written (the page's own /Annots widgets are in that state), so fall back
        to reading the ID off the object, and only then to registering it.
        """
        ref = getattr(obj, 'indirect_reference', None)
        if ref is not None:
            return ref
        for attr in ('_add_object', 'add_object', '_addObject'):
            fn = getattr(writer, attr, None)
            if not callable(fn):
                continue
            try:
                got = fn(obj)
            except Exception:
                continue
            if getattr(got, 'indirect_reference', None) is not None:
                return got.indirect_reference
            # _add_object mutated obj in place: re-read its reference
            ref = getattr(obj, 'indirect_reference', None)
            if ref is not None:
                return ref
        # last resort: find the id the writer already assigned to this object
        try:
            for num, existing in writer._objects.items():
                if existing is obj:
                    return self.generic.IndirectObject(num, 0, writer)
        except Exception:
            pass
        return obj

    def w_add_page(self, writer, page):
        for name in ("add_page", "addPage"):
            f = getattr(writer, name, None)
            if callable(f):
                return f(page)
        raise RuntimeError("writer has no add_page/addPage")

    def w_pages(self, writer):
        p = getattr(writer, "pages", None)
        if p is not None:
            try:
                return list(p)
            except TypeError:
                pass
        n = getattr(writer, "getNumPages", None)
        total = int(n()) if callable(n) else 0
        get = getattr(writer, "getPage", None)
        return [get(i) for i in range(total)]

    def w_write(self, writer, path):
        f, p = open_write(path)
        try:
            writer.write(f)
        finally:
            f.close()
        return p

    def p_merge_page(self, page, other):
        for name in ("merge_page", "mergePage"):
            f = getattr(page, name, None)
            if callable(f):
                return f(other)
        raise RuntimeError("page has no merge_page/mergePage")

    def set_field_value(self, page, name, value):
        """Write /V (and /DA when given a font) directly on a widget.

        Direct object manipulation instead of the high-level helper, because
        `update_page_form_field_values` does not exist before PyPDF2 2.x and its
        `auto_regenerate` kwarg only appeared later still.
        """
        NameObject = self.generic.NameObject
        TextStringObject = self.generic.TextStringObject
        for annot in self.annots(page):
            t = annot.get("/T")
            if t is None or str(t) != name:
                continue
            annot[NameObject("/V")] = TextStringObject(value)
            return True
        return False

    def set_field_da(self, page, name, da_string):
        NameObject = self.generic.NameObject
        TextStringObject = self.generic.TextStringObject
        for annot in self.annots(page):
            t = annot.get("/T")
            if t is None or str(t) != name:
                continue
            annot[NameObject("/DA")] = TextStringObject(da_string)
            return True
        return False

    def set_need_appearances(self, writer):
        """Set /AcroForm /NeedAppearances. Best effort, never silent."""
        f = getattr(writer, "set_need_appearances_writer", None)
        if callable(f):
            try:
                f()
                return True
            except Exception:
                pass
        # manual path for old builds
        try:
            NameObject = self.generic.NameObject
            BooleanObject = getattr(self.generic, "BooleanObject", None)
            root = getattr(writer, "_root_object", None)
            if root is not None and "/AcroForm" in root and BooleanObject:
                root["/AcroForm"][NameObject("/NeedAppearances")] = BooleanObject(True)
                return True
        except Exception:
            pass
        return False

    def root_object(self, writer):
        for attr in ("_root_object", "root_object", "_root"):
            o = getattr(writer, attr, None)
            if o is not None:
                return o
        return None

    def add_object(self, writer, obj):
        for attr in ("_add_object", "add_object", "_addObject"):
            f = getattr(writer, attr, None)
            if callable(f):
                return f(obj)
        return None


def field_rects(page):
    """{field_name: (x0, y0, x1, y1)} for every text widget on a page.

    /Rect is stored as [x0, y0, x1, y1] with y measured up from the page
    bottom, identically across pypdf and PyPDF2 generations.
    """
    L = lib()
    out = {}
    for annot in L.annots(page):
        name = annot.get("/T")
        if name is None:
            continue
        name = str(name)
        if annot.get("/FT") != "/Tx":
            continue
        try:
            rect = annot["/Rect"]
            out[name] = tuple(float(v) for v in rect)
        except Exception:
            continue
    return out


LIB = None


def lib(prefer=None):
    """Singleton accessor so every script shares one probe.

    Pass prefer="PyPDF2" (or set PDF_SKILL_LIB) to force the legacy library.
    """
    global LIB
    if LIB is None or (prefer and LIB.name != prefer):
        LIB = PdfLib(prefer=prefer)
    return LIB


def describe():
    L = lib()
    return {"library": L.name, "version": L.version,
            "python": sys.version.split()[0],
            "capabilities": L.capabilities()}
