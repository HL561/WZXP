#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""read_office.py -- dependency-free Office file reader for Windows (XP ~ Win11)

Standard library only: zipfile + xml.etree.ElementTree. Compatible with Python 2.6 / 2.7 / 3.x.

Usage:
    python read_office.py detect  <file>                  real type (do not trust the extension)
    python read_office.py docx    <file> [--tables] [--json] [--max N]
    python read_office.py xlsx    <file> [--list] [--sheet name-or-1-based-index] [--csv out.csv]
                                       [--all] [--dates] [--json] [--max N]
    python read_office.py pptx    <file> [--notes] [--json] [--max N]
    python read_office.py auto    <file>                  dispatch by extension / real type
    python read_office.py outline <file>                  heading / worksheet / slide overview

Output defaults to UTF-8 on stdout (automatically downgraded with replacement when the Windows console is GBK; never raises).
Files written (--csv) default to utf-8-sig so that Excel shows Chinese correctly on double-click.
"""
from __future__ import print_function

import csv
import os
import re
import sys
import zipfile
import xml.etree.ElementTree as ET

PY2 = sys.version_info[0] == 2
# 3.x spells it BadZipFile, 2.x spells it BadZipfile
_BadZip = getattr(zipfile, "BadZipFile", None) or zipfile.BadZipfile

NS = {
    "w": "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}",
    "m": "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}",
    "a": "{http://schemas.openxmlformats.org/drawingml/2006/main}",
    "p": "{http://schemas.openxmlformats.org/presentationml/2006/main}",
    "r": "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}",
    "pr": "{http://schemas.openxmlformats.org/package/2006/relationships}",
    "ct": "{http://schemas.openxmlformats.org/package/2006/content-types}",
}


# ----------------------------------------------------------------- output ----
def _out_enc():
    for src in (getattr(sys.stdout, "encoding", None),):
        if src:
            try:
                import codecs
                codecs.lookup(src)
                return src
            except Exception:
                pass
    try:
        import ctypes
        cp = ctypes.windll.kernel32.GetConsoleOutputCP()
        if cp:
            return "cp%d" % cp
    except Exception:
        pass
    return "utf-8"


ENC = None


def emit(text=u"", stream=None):
    global ENC
    if PY2 and isinstance(text, str):
        try:
            text = text.decode("utf-8")
        except Exception:
            text = text.decode("mbcs", "replace")
    elif not PY2 and isinstance(text, bytes):
        text = text.decode("utf-8", "replace")
    if ENC is None:
        ENC = _out_enc()
    stream = stream or sys.stdout
    data = (text + u"\n").encode(ENC, "replace")
    try:
        if PY2:
            stream.write(data)
        else:
            (getattr(stream, "buffer", None) or stream).write(data)
    except Exception:
        stream.write(data.decode(ENC, "replace"))
    try:
        stream.flush()
    except Exception:
        pass


def json_dump(obj):
    import json
    txt = json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=True)
    emit(txt)


# ------------------------------------------------------------------ helpers ----
def el_iter(elem, tag=None):
    """Iterate child elements. Python 2.6's Element only has getiterator(); iter() arrived in 2.7."""
    it = getattr(elem, "iter", None)
    if it is None:
        it = elem.getiterator
    return it() if tag is None else it(tag)



def open_zip(path):
    """2.6's ZipFile does not support with; use this instead. The caller is responsible for close."""
    return zipfile.ZipFile(path, "r")


def col_to_idx(ref):
    """'BC12' -> 54 (0-based column index). Returns None when ref is empty."""
    if not ref:
        return None
    letters = "".join(ch for ch in ref if ch.isalpha())
    n = 0
    for ch in letters.upper():
        n = n * 26 + (ord(ch) - 64)
    return n - 1 if n else None


def excel_serial_to_date(value):
    """Excel serial -> 'YYYY-MM-DD' or 'YYYY-MM-DD HH:MM:SS'; returns None when it is not a date."""
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    if f < 1 or f > 2958465:            # 1900-01-01 ~ 9999-12-31
        return None
    import datetime
    days = int(f)
    frac = f - days
    if days == 60:                       # Excel's 1900-02-29 leap-year bug
        return "1900-02-29"
    if days > 60:
        days -= 1
    base = datetime.datetime(1899, 12, 31)
    try:
        dt = base + datetime.timedelta(days=days, seconds=int(round(frac * 86400)))
    except (OverflowError, ValueError):
        return None
    if dt.hour or dt.minute or dt.second:
        return dt.strftime("%Y-%m-%d %H:%M:%S")
    return dt.strftime("%Y-%m-%d")


def detect(path):
    """Inspect the file header rather than the extension. Returns a type string."""
    try:
        f = open(path, "rb")
        try:
            head = f.read(8)
        finally:
            f.close()
    except IOError:
        return "unreadable"
    if head.startswith(b"PK\x03\x04") or head.startswith(b"PK\x05\x06"):
        try:
            z = open_zip(path)
            names = z.namelist()
            z.close()
        except Exception:
            return "zip(broken)"
        if "word/document.xml" in names:
            return "docx"
        if "xl/workbook.xml" in names:
            return "xlsx"
        if "ppt/presentation.xml" in names:
            return "pptx"
        if "[Content_Types].xml" in names:
            return "ooxml(unknown-part)"
        return "zip"
    if head.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"):
        return "ole2(legacy .doc/.xls/.ppt)"
    if head.startswith(b"{\\rtf"):
        return "rtf"
    if head.startswith(b"%PDF"):
        return "pdf"
    if head[:1] in (b"\xff", b"\xfe") or head.startswith(b"\xef\xbb\xbf"):
        return "text(bom)"
    return "text-or-csv"


# ------------------------------------------------------------------- docx ---
def _docx_paragraph(root, W):
    """Split paragraphs on <w:p> and concatenate <w:t> within them; <w:br/> and <w:tab/> become newline/tab."""
    out = []
    for p in el_iter(root, W + "p"):
        buf = []
        for node in el_iter(p):
            tag = node.tag
            if tag == W + "t":
                buf.append(node.text or "")
            elif tag == W + "tab":
                buf.append("\t")
            elif tag == W + "br":
                buf.append("\n")
        # record the heading level
        style = None
        pPr = p.find(W + "pPr")
        if pPr is not None:
            ps = pPr.find(W + "pStyle")
            if ps is not None:
                style = ps.get(W + "val")
        out.append({"text": "".join(buf), "style": style})
    return out


def docx_read(path, want_tables=False, as_json=False, limit=None):
    W = NS["w"]
    z = open_zip(path)
    try:
        root = ET.fromstring(z.read("word/document.xml"))
    finally:
        z.close()

    paras = _docx_paragraph(root, W)
    if limit:
        paras = paras[:limit]

    tables = []
    if want_tables:
        for tbl in el_iter(root, W + "tbl"):
            rows = []
            for tr in tbl.findall(W + "tr"):
                cells = []
                for tc in tr.findall(W + "tc"):
                    cells.append("\n".join(
                        "".join(t.text or "" for t in el_iter(p, W + "t"))
                        for p in el_iter(tc, W + "p")))
                rows.append(cells)
            tables.append(rows)

    if as_json:
        json_dump({"paragraphs": paras, "tables": tables})
        return

    for item in paras:
        style = item["style"]
        if style and re.match(r"(?:Heading|heading|\d+)$", style) and item["text"].strip():
            m = re.search(r"(\d+)", style or "")
            prefix = "#" * (int(m.group(1)) if m else 1) + " "
            emit(prefix + item["text"])
        else:
            emit(item["text"])
    for i, rows in enumerate(tables, 1):
        emit(u"")
        emit(u"--- table %d (%d rows) ---" % (i, len(rows)))
        for r in rows:
            emit(u"\t".join(c.replace("\n", " ") for c in r))


def docx_outline(path):
    W = NS["w"]
    z = open_zip(path)
    try:
        names = z.namelist()
        root = ET.fromstring(z.read("word/document.xml"))
    finally:
        z.close()
    # heading style names in styles.xml, in both English and Chinese
    style_names = {}
    if "word/styles.xml" in names:
        z2 = open_zip(path)
        try:
            sroot = ET.fromstring(z2.read("word/styles.xml"))
        finally:
            z2.close()
        for st in sroot.findall(W + "style"):
            sid = st.get(W + "styleId")
            nm = st.find(W + "name")
            if sid is not None and nm is not None:
                style_names[sid] = nm.get(W + "val") or sid

    n_paras = n_tables = 0
    heads = []
    for p in el_iter(root, W + "p"):
        n_paras += 1
        pPr = p.find(W + "pPr")
        if pPr is None:
            continue
        ps = pPr.find(W + "pStyle")
        if ps is None:
            continue
        sid = ps.get(W + "val")
        nm = style_names.get(sid, sid) or ""
        # NOTE: "标题" is a functional literal, not display text. Chinese Word names its
        # built-in heading styles 标题 1 / 标题 2, so this substring match is what makes
        # heading detection work on Chinese documents. Do not translate it.
        if "heading" in nm.lower() or "标题" in nm or re.search(r"heading", (sid or "").lower()):
            txt = "".join(t.text or "" for t in el_iter(p, W + "t")).strip()
            if txt:
                m = re.search(r"(\d+)", nm + " " + (sid or ""))
                lvl = int(m.group(1)) if m else 1
                heads.append((lvl, txt))
    n_tables = len(list(el_iter(root, W + "tbl")))

    emit(u"paragraphs: %d    tables: %d    headings: %d" % (n_paras, n_tables, len(heads)))
    for lvl, txt in heads[:80]:
        emit(u"  %s%s" % (u"  " * (lvl - 1), txt))
    if len(heads) > 80:
        emit(u"  ... (%d more)" % (len(heads) - 80))


# ------------------------------------------------------------------- xlsx ---
BUILTIN_DATE_FMT = set(list(range(14, 23)) + list(range(45, 48)) + [27, 30, 36, 50, 57])
DATE_HINT = re.compile(r"(?<!\\)[ymdhs]")


def _xlsx_shared_strings(z, M):
    if "xl/sharedStrings.xml" not in z.namelist():
        return []
    root = ET.fromstring(z.read("xl/sharedStrings.xml"))
    sst = []
    for si in root.findall(M + "si"):
        # an <si> may hold several <t> runs (rich text) -> concatenate them
        sst.append("".join(t.text or "" for t in el_iter(si, M + "t")))
    return sst


def _xlsx_styles(z, M):
    """Returns a predicate mapping xf_id -> whether it is a date format."""
    if "xl/styles.xml" not in z.namelist():
        return lambda i: False
    root = ET.fromstring(z.read("xl/styles.xml"))
    custom = {}
    nf = root.find(M + "numFmts")
    if nf is not None:
        for f in nf.findall(M + "numFmt"):
            fid = f.get("numFmtId")
            code = f.get("formatCode") or ""
            if fid:
                # strip quoted literals first, then look for date placeholders
                cleaned = re.sub(r'"[^"]*"', "", code)
                cleaned = re.sub(r"\[[^\]]*\]", "", cleaned)
                custom[int(fid)] = bool(DATE_HINT.search(cleaned))
    xfs = []
    cx = root.find(M + "cellXfs")
    if cx is not None:
        for x in cx.findall(M + "xf"):
            try:
                nid = int(x.get("numFmtId") or 0)
            except ValueError:
                nid = 0
            if nid in custom:
                xfs.append(custom[nid])
            else:
                xfs.append(nid in BUILTIN_DATE_FMT)

    def is_date(i):
        try:
            return xfs[int(i)]
        except (ValueError, TypeError, IndexError):
            return False
    return is_date


def _xlsx_sheets(z, M, R, PR):
    """Returns [(sheet name, path inside the zip)], ordered as in the workbook."""
    root = ET.fromstring(z.read("xl/workbook.xml"))
    rels = {}
    if "xl/_rels/workbook.xml.rels" in z.namelist():
        rroot = ET.fromstring(z.read("xl/_rels/workbook.xml.rels"))
        for rel in rroot.findall(PR + "Relationship"):
            rid = rel.get("Id")
            target = rel.get("Target") or ""
            if target.startswith("/"):
                target = target.lstrip("/")
            elif not target.startswith("xl/"):
                target = "xl/" + target
            rels[rid] = target
    out = []
    for sh in el_iter(root, M + "sheet"):
        name = sh.get("name")
        rid = sh.get(R + "id") or sh.get("{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id")
        target = rels.get(rid)
        if not target:
            target = "xl/worksheets/sheet%d.xml" % (len(out) + 1)
        out.append((name, target))
    return out


def _xlsx_rows(z, part, sst, is_date, want_dates=True, max_rows=None):
    """Stream one sheet: yield (row_index, [values...]) per row, so large files do not blow up memory.

    The end event of <c> fires before that of <row>, so values accumulate in cur and are emitted on row.
    """
    M = NS["m"]
    ROW, CELL = M + "row", M + "c"
    try:
        f = z.open(part)
    except KeyError:
        return
    count = 0
    cur = []
    for ev, el in ET.iterparse(f, events=("start", "end")):
        if ev == "start":
            if el.tag == ROW:
                cur = []
            continue
        if el.tag == CELL:
            cur.append(_cell_value(el, sst, is_date, want_dates, M))
        elif el.tag == ROW:
            yield el.get("r"), cur
            cur = []
            count += 1
            el.clear()
            if max_rows and count >= max_rows:
                break
    if cur:                              # tail: the last row was never closed
        yield None, cur
    try:
        f.close()
    except Exception:
        pass


def _cell_value(c, sst, is_date, want_dates, M):
    t = c.get("t")
    v = c.findtext(M + "v")
    if t == "s":
        try:
            return sst[int(v)]
        except (TypeError, ValueError, IndexError):
            return ""
    if t == "inlineStr":
        return "".join(x.text or "" for x in el_iter(c, M + "t"))
    if t == "str":
        return v if v is not None else ""
    if t == "e":
        return "#ERR:%s" % (v or "")
    if v is None:
        return ""
    if want_dates and t in (None, "n") and is_date(c.get("s")):
        d = excel_serial_to_date(v)
        if d:
            return d
    return v


def xlsx_read(path, list_only=False, sheet=None, csv_out=None, all_sheets=False,
              want_dates=True, as_json=False, limit=None):
    M, R, PR = NS["m"], NS["r"], NS["pr"]
    z = open_zip(path)
    try:
        sheets = _xlsx_sheets(z, M, R, PR)
        if list_only:
            emit(u"Worksheets (%d):" % len(sheets))
            for i, (name, part) in enumerate(sheets, 1):
                emit(u"  %d. %s    [%s]" % (i, name, part))
            return

        if all_sheets:
            targets = sheets
        elif sheet is None:
            targets = sheets[:1]
        else:
            if re.match(r"^\d+$", sheet):
                i = int(sheet) - 1
                targets = [sheets[i]] if 0 <= i < len(sheets) else []
            else:
                targets = [s for s in sheets if s[0] == sheet]
                if not targets:
                    targets = [s for s in sheets if s[0].lower() == sheet.lower()]
            if not targets:
                emit(u"[ERROR] no such worksheet %r. Available: %s"
                     % (sheet, ", ".join(s[0] for s in sheets)))
                return

        sst = _xlsx_shared_strings(z, M)
        is_date = _xlsx_styles(z, M)

        out_f = None
        writer = None
        if csv_out:
            # utf-8-sig: Excel then shows Chinese correctly on double-click.
            # Py2 open() takes no newline/encoding keyword, so codecs.open is required
            if PY2:
                import codecs
                out_f = codecs.open(csv_out, "w", "utf-8-sig")
            else:
                out_f = open(csv_out, "w", newline="", encoding="utf-8-sig")
            writer = csv.writer(out_f)

        collected = {}
        for name, part in targets:
            emit(u"== %s ==" % name)
            rows_out = []
            for ridx, cells in _xlsx_rows(z, part, sst, is_date, want_dates, limit):
                if writer is not None:
                    writer.writerow([c for c in cells])
                else:
                    line = u"\t".join(cells)
                    if not as_json:
                        emit(line)
                rows_out.append(cells)
            collected[name] = rows_out
            if not writer:
                emit(u"-- %d rows in total%s" % (len(rows_out), u" (truncated by --max)" if limit else u""))
        if writer is not None:
            out_f.close()
            emit(u"[written] %s  (%d bytes)" % (os.path.abspath(csv_out), os.path.getsize(csv_out)))
        if as_json:
            json_dump(collected)
    finally:
        z.close()


def xlsx_outline(path):
    M, R, PR = NS["m"], NS["r"], NS["pr"]
    z = open_zip(path)
    try:
        sheets = _xlsx_sheets(z, M, R, PR)
        sst = _xlsx_shared_strings(z, M)
        is_date = _xlsx_styles(z, M)
        emit(u"%d worksheets:" % len(sheets))
        for name, part in sheets:
            first = None
            n = 0
            for ridx, cells in _xlsx_rows(z, part, sst, is_date, False, None):
                if n == 0:
                    first = cells
                n += 1
            emit(u"  %-24s %d rows   first row: %s"
                 % (name, n, u" | ".join((first or [])[:6])))
    finally:
        z.close()


# ------------------------------------------------------------------- pptx ---
def _pptx_slide_parts(z, R, PR):
    """Presentation order comes from presentation.xml + rels; sorting by file name alone is wrong."""
    parts = []
    try:
        root = ET.fromstring(z.read("ppt/presentation.xml"))
        rels = {}
        if "ppt/_rels/presentation.xml.rels" in z.namelist():
            rroot = ET.fromstring(z.read("ppt/_rels/presentation.xml.rels"))
            for rel in rroot.findall(PR + "Relationship"):
                t = rel.get("Target") or ""
                if t.startswith("/"):
                    t = t.lstrip("/")
                elif not t.startswith("ppt/"):
                    t = "ppt/" + t
                rels[rel.get("Id")] = t
        for sld in el_iter(root, NS["p"] + "sldId"):
            rid = sld.get(R + "id")
            if rid in rels:
                parts.append(rels[rid])
    except Exception:
        parts = []
    if not parts:                       # fall back to numeric file-name order
        parts = sorted(
            (n for n in z.namelist() if re.match(r"^ppt/slides/slide\d+\.xml$", n)),
            key=lambda n: int(re.search(r"(\d+)", n).group(1)))
    return parts


def _a_texts(root, A, per_para=True):
    """Extract text from DrawingML. <a:p> is a paragraph, <a:t> is a text run."""
    out = []
    for p in el_iter(root, A + "p"):
        txt = "".join(t.text or "" for t in el_iter(p, A + "t"))
        if per_para:
            out.append(txt)
        elif txt.strip():
            out.append(txt)
    return [x for x in out] if per_para else [x for x in out if x.strip()]


def pptx_read(path, want_notes=False, as_json=False, limit=None):
    A = NS["a"]
    z = open_zip(path)
    try:
        parts = _pptx_slide_parts(z, NS["r"], NS["pr"])
        if limit:
            parts = parts[:limit]
        result = []
        for i, part in enumerate(parts, 1):
            try:
                root = ET.fromstring(z.read(part))
            except KeyError:
                continue
            texts = _a_texts(root, A)
            entry = {"index": i, "part": part, "texts": [t for t in texts if t.strip()]}
            if want_notes:
                np = "ppt/notesSlides/notesSlide%d.xml" % i
                rels_p = part.replace("ppt/slides/", "ppt/slides/_rels/") + ".rels"
                if rels_p in z.namelist():
                    rroot = ET.fromstring(z.read(rels_p))
                    for rel in rroot.findall(NS["pr"] + "Relationship"):
                        if "notesSlide" in (rel.get("Type") or ""):
                            t = rel.get("Target") or ""
                            t = t.replace("../", "ppt/")
                            if not t.startswith("ppt/"):
                                t = "ppt/" + t.lstrip("/")
                            np = t
                            break
                if np in z.namelist():
                    nroot = ET.fromstring(z.read(np))
                    entry["notes"] = [t for t in _a_texts(nroot, A) if t.strip()]
            result.append(entry)
        if as_json:
            json_dump(result)
            return
        for e in result:
            emit(u"")
            emit(u"--- slide %d [%s] ---" % (e["index"], os.path.basename(e["part"])))
            for t in e["texts"]:
                emit(u"  " + t)
            for t in e.get("notes", []):
                emit(u"  [notes] " + t)
    finally:
        z.close()


def pptx_outline(path):
    A = NS["a"]
    z = open_zip(path)
    try:
        parts = _pptx_slide_parts(z, NS["r"], NS["pr"])
        emit(u"%d slides:" % len(parts))
        for i, part in enumerate(parts, 1):
            try:
                root = ET.fromstring(z.read(part))
            except KeyError:
                continue
            title = ""
            for sp in el_iter(root, NS["p"] + "sp"):
                ph = None
                for el in el_iter(sp, NS["p"] + "ph"):
                    ph = el
                    break
                txt = "".join(t.text or "" for t in el_iter(sp, A + "t")).strip()
                if not txt:
                    continue
                if ph is not None and ph.get("type") in ("title", "ctrTitle"):
                    title = txt
                    break
                if not title:
                    title = txt
            emit(u"  %2d. %s" % (i, title[:90] or u"(untitled)"))
    finally:
        z.close()


# ------------------------------------------------------------------- main ---
def usage():
    emit(__doc__)


def getarg(argv, name, default=None):
    """Minimal argument parsing: --name value or --name (boolean). No argparse (absent in 2.6)."""
    if name in argv:
        i = argv.index(name)
        if i + 1 < len(argv) and not argv[i + 1].startswith("--"):
            return argv[i + 1]
        return True
    return default


def main(argv):
    if len(argv) < 2:
        usage()
        return 2
    cmd = argv[1].lower()
    if cmd in ("-h", "--help", "help"):
        usage()
        return 0
    rest = [a for a in argv[2:] if not a.startswith("--")]
    # do not treat the value of a value-taking option as a file
    for key in ("--sheet", "--csv", "--max"):
        if key in argv[2:]:
            i = argv[2:].index(key) + 2
            if i < len(argv) and not argv[i].startswith("--") and argv[i] in rest:
                rest.remove(argv[i])
    if not rest:
        emit(u"[ERROR] missing file path")
        return 2
    path = rest[0]
    if not os.path.isfile(path):
        emit(u"[ERROR] no such file: %s" % path)
        return 2

    limit = getarg(argv[2:], "--max")
    limit = int(limit) if limit and limit is not True else None
    as_json = "--json" in argv
    real = detect(path)

    if cmd == "detect":
        emit(u"%s\n  real type: %s\n  size: %d bytes" % (os.path.abspath(path), real, os.path.getsize(path)))
        return 0

    if cmd == "auto":
        cmd = real if real in ("docx", "xlsx", "pptx") else None
        if cmd is None:
            emit(u"[NOTE] %s is not OOXML (detected: %s)." % (path, real))
            if real.startswith("ole2"):
                emit(u"  This is a legacy binary format (.doc/.xls/.ppt) -> see the \"Legacy formats\" section of SKILL.md;"
                     u" convert it with com_office.vbs and do not unzip it with zipfile.")
            return 1

    if real == "unreadable":
        emit(u"[ERROR] cannot open %s: the file is in use, or there is no read permission." % path)
        emit(u"  -> close the Office/WPS window holding it open and retry, or copy it first and read the copy.")
        return 1

    if cmd == "docx":
        if real != "docx":
            emit(u"[WARN] the real type is %s; still attempting to read it as docx" % real)
        if "--outline" in argv:
            docx_outline(path)
        else:
            docx_read(path, want_tables=("--tables" in argv), as_json=as_json, limit=limit)
    elif cmd == "xlsx":
        xlsx_read(path, list_only=("--list" in argv), sheet=getarg(argv[2:], "--sheet"),
                  csv_out=getarg(argv[2:], "--csv"), all_sheets=("--all" in argv),
                  want_dates=("--no-dates" not in argv), as_json=as_json, limit=limit)
    elif cmd == "pptx":
        pptx_read(path, want_notes=("--notes" in argv), as_json=as_json, limit=limit)
    elif cmd == "outline":
        if real == "docx":
            docx_outline(path)
        elif real == "xlsx":
            xlsx_outline(path)
        elif real == "pptx":
            pptx_outline(path)
        else:
            emit(u"[NOTE] %s is not OOXML (%s)" % (path, real))
            return 1
    else:
        emit(u"[ERROR] unknown subcommand: %s" % argv[1])
        usage()
        return 2
    return 0


_PERM = (IOError, OSError)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except _BadZip:
        emit(u"[ERROR] not a valid OOXML ZIP (possibly corrupt, or actually a legacy .doc/.xls/.ppt)")
        sys.exit(1)
    except _PERM as e:
        # Most common on Windows: the file is open in Excel/Word/WPS, or its directory is not readable.
        # errno 13 = EACCES (access denied), 32 = sharing violation (another program is using this file).
        code = getattr(e, "errno", None)
        # NOTE: "另一个程序" is a functional literal, not display text. It is the wording of
        # the file-in-use error raised by a Chinese-localized Windows, so this match is what
        # lets the script recognise an exclusive lock there. Do not translate it.
        if code in (13, 32) or "另一个程序" in str(e) or "being used" in str(e):
            emit(u"[ERROR] the file is in use or not readable: %s" % e)
            emit(u"  -> close the Office/WPS window holding it open and retry;")
            emit(u"  -> or copy it to a temp directory first: copy /y src dst")
        else:
            emit(u"[ERROR] read failed: %s" % e)
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(130)
