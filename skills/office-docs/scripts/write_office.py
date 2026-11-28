#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""write_office.py -- dependency-free .docx / .xlsx / .pptx generator (Windows XP ~ Windows 11)

Standard library only (zipfile + hand-written OOXML). Compatible with Python 2.6 / 2.7 / 3.x.
The files it produces open in Word/Excel/PowerPoint 2007+, WPS, LibreOffice and openpyxl.

Usage:
  python write_office.py docx out.docx [--title TEXT] [--heading TEXT] [--para TEXT]
                                      [--table data.csv] [--pagebreak] [--landscape]
      Content arguments are written in the order given and may repeat.

  python write_office.py xlsx out.xlsx [--sheet NAME --csv file.csv]... [--sheet NAME --rows a,b,c]
                                       [--text] [--dates] [--header]
      --csv/--tsv may repeat; --sheet switches the current target sheet (Sheet1/Sheet2... when omitted).

  python write_office.py pptx out.pptx [--16:9] [--slide TITLE] [--bullet TEXT]
                                       [--subbullet TEXT] [--md outline.md] [--notes TEXT]
      --slide starts a new slide; --bullet/--subbullet/--notes apply to the most recent one.

  Adding --dry-run to any subcommand prints what would be written without touching the disk.

CSV encoding is tried automatically as utf-8-sig -> utf-8 -> mbcs(GBK).
"""
from __future__ import print_function

import csv
import datetime
import os
import re
import sys
import zipfile

PY2 = sys.version_info[0] == 2

# ------------------------------------------------------------ output encoding ---
def _out_enc():
    enc = getattr(sys.stdout, "encoding", None)
    if enc:
        return enc
    try:
        import ctypes
        cp = ctypes.windll.kernel32.GetConsoleOutputCP()
        if cp:
            return "cp%d" % cp
    except Exception:
        pass
    return "utf-8"


ENC = None


def emit(text=u""):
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
    data = (text + u"\n").encode(ENC, "replace")
    try:
        if PY2:
            sys.stdout.write(data)
        else:
            (getattr(sys.stdout, "buffer", None) or sys.stdout).write(data)
    except Exception:
        sys.stdout.write(data.decode(ENC, "replace"))
    sys.stdout.flush()


# ----------------------------------------------------------------- common ---
def esc(s):
    """XML escaping. None -> ''"""
    if s is None:
        return ""
    if not isinstance(s, ("" if PY2 else str,)):
        try:
            s = s.decode("utf-8") if PY2 and isinstance(s, str) else s
        except Exception:
            pass
    s = u"%s" % s
    s = s.replace(u"&", u"&amp;").replace(u"<", u"&lt;").replace(u">", u"&gt;")
    s = s.replace(u'"', u"&quot;").replace(u"'", u"&apos;")
    # strip control characters that XML 1.0 forbids (Word refuses to open the file because of them)
    return u"".join(ch for ch in s if ch in u"\t\n\r" or ord(ch) >= 0x20)


XMLDECL = u'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'


def write_package(path, parts):
    """parts: [(path inside the zip, unicode xml)], written to the ZIP in the given order."""
    path = os.path.abspath(path)
    d = os.path.dirname(path)
    if d and not os.path.isdir(d):
        os.makedirs(d)
    z = zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED)
    try:
        for name, content in parts:
            if PY2:
                data = content.encode("utf-8") if isinstance(content, unicode) else content  # noqa: F821
            else:
                data = content.encode("utf-8") if isinstance(content, str) else content
            z.writestr(name, data)
    finally:
        z.close()
    return path


def content_types(defaults, overrides):
    p = [XMLDECL, u'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">']
    for ext, ct in defaults:
        p.append(u'<Default Extension="%s" ContentType="%s"/>' % (ext, ct))
    for name, ct in overrides:
        p.append(u'<Override PartName="/%s" ContentType="%s"/>' % (name, ct))
    p.append(u"</Types>")
    return u"".join(p)


def relationships(items):
    p = [XMLDECL, u'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">']
    for rid, typ, target in items:
        p.append(u'<Relationship Id="%s" Type="%s" Target="%s"/>' % (rid, typ, target))
    p.append(u"</Relationships>")
    return u"".join(p)


RT_DOC = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"


def core_props(title, creator):
    return (XMLDECL +
            u'<cp:coreProperties '
            u'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
            u'xmlns:dc="http://purl.org/dc/elements/1.1/" '
            u'xmlns:dcterms="http://purl.org/dc/terms/" '
            u'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
            u'<dc:title>%s</dc:title><dc:creator>%s</dc:creator>'
            u'<cp:lastModifiedBy>%s</cp:lastModifiedBy>'
            u'<dcterms:created xsi:type="dcterms:W3CDTF">%s</dcterms:created>'
            u'<dcterms:modified xsi:type="dcterms:W3CDTF">%s</dcterms:modified>'
            u'</cp:coreProperties>' % (esc(title), esc(creator), esc(creator),
                                       _now(), _now()))


def _now():
    try:
        dt = datetime.datetime.now(datetime.timezone.utc)
    except AttributeError:                      # Python 2 has no timezone
        dt = datetime.datetime.utcnow()
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


# -------------------------------------------------------------- CSV reading ---
def read_table_file(path, delimiter=None):
    """Read csv/tsv, trying encodings automatically. Returns [[unicode,...],...]"""
    if not os.path.isfile(path):
        raise SystemExit(u"[ERROR] no such data file: %s (relative paths resolve against the current working directory)" % path)
    f = open(path, "rb")
    try:
        raw = f.read()
    finally:
        f.close()
    text = None
    for enc in ("utf-8-sig", "utf-8", "mbcs", "cp936", "latin-1"):
        try:
            text = raw.decode(enc)
            break
        except (UnicodeDecodeError, LookupError):
            continue
    if text is None:
        raise SystemExit(u"[ERROR] cannot decode %s (tried utf-8-sig/utf-8/mbcs/cp936/latin-1)" % path)
    if delimiter is None:
        delimiter = "\t" if path.lower().endswith((".tsv", ".tab", ".txt")) else ","
    if PY2:
        text = text.encode("utf-8")
    rows = []
    for r in csv.reader(text.splitlines(), delimiter=str(delimiter)):
        cells = [c if not PY2 else c.decode("utf-8") for c in r]
        rows.append(cells)
    while rows and all(not c.strip() for c in rows[-1]):
        rows.pop()
    return rows


# ------------------------------------------------------------------- DOCX ---
DOCX_STYLES = XMLDECL + u'''<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
    # NOTE: "宋体" (SimSun) is a real Windows font name embedded in the OOXML template.
    # It is data, not display text - translating it would break CJK font fallback. Keep as is.
<w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="宋体" w:cs="Times New Roman"/><w:sz w:val="21"/><w:szCs w:val="22"/><w:lang w:val="en-US" w:eastAsia="zh-CN"/></w:rPr></w:rPrDefault>
<w:pPrDefault><w:pPr><w:spacing w:after="120" w:line="276" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>
<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>
<w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:qFormat/><w:pPr><w:spacing w:before="240" w:after="240"/><w:jc w:val="center"/></w:pPr><w:rPr><w:b/><w:sz w:val="52"/><w:szCs w:val="52"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="0"/><w:spacing w:before="340" w:after="160"/></w:pPr><w:rPr><w:b/><w:sz w:val="36"/><w:szCs w:val="36"/><w:color w:val="1F3864"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="1"/><w:spacing w:before="260" w:after="120"/></w:pPr><w:rPr><w:b/><w:sz w:val="30"/><w:szCs w:val="30"/><w:color w:val="2E5395"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="Heading3"><w:name w:val="heading 3"/><w:basedOn w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="2"/></w:pPr><w:rPr><w:b/><w:sz w:val="26"/><w:szCs w:val="26"/></w:rPr></w:style>
<w:style w:type="table" w:styleId="TableGrid"><w:name w:val="Table Grid"/><w:tblPr><w:tblBorders><w:top w:val="single" w:sz="4" w:space="0" w:color="808080"/><w:left w:val="single" w:sz="4" w:space="0" w:color="808080"/><w:bottom w:val="single" w:sz="4" w:space="0" w:color="808080"/><w:right w:val="single" w:sz="4" w:space="0" w:color="808080"/><w:insideH w:val="single" w:sz="4" w:space="0" w:color="808080"/><w:insideV w:val="single" w:sz="4" w:space="0" w:color="808080"/></w:tblBorders></w:tblPr></w:style>
</w:styles>'''

HEADING_IDS = {1: "Heading1", 2: "Heading2", 3: "Heading3"}


def docx_para(text, style=None, align=None, bold=False, size=None):
    p = [u'<w:p>']
    if style or align:
        p.append(u"<w:pPr>")
        if style:
            p.append(u'<w:pStyle w:val="%s"/>' % style)
        if align:
            p.append(u'<w:jc w:val="%s"/>' % align)
        p.append(u"</w:pPr>")
    rpr = []
    if bold:
        rpr.append(u"<w:b/>")
    if size:
        rpr.append(u'<w:sz w:val="%d"/><w:szCs w:val="%d"/>' % (size, size))
    if rpr:
        p.append(u"<w:rPr>%s</w:rPr>" % u"".join(rpr))
    # support newlines inside the text
    segs = u"%s" % text
    segs = segs.split(u"\n")
    for i, seg in enumerate(segs):
        p.append(u"<w:r>")
        if rpr:
            p.append(u"<w:rPr>%s</w:rPr>" % u"".join(rpr))
        p.append(u'<w:t xml:space="preserve">%s</w:t></w:r>' % esc(seg))
        if i < len(segs) - 1:
            p.append(u"<w:r><w:br/></w:r>")
    p.append(u"</w:p>")
    return u"".join(p)


def docx_table(rows, widths=None, header=True):
    if not rows:
        return u""
    ncol = max(len(r) for r in rows)
    rows = [list(r) + [u""] * (ncol - len(r)) for r in rows]
    total = 9026                                  # usable A4 width (twips)
    w = widths or [int(total / ncol)] * ncol
    p = [u'<w:tbl><w:tblPr><w:tblStyle w:val="TableGrid"/>'
         u'<w:tblW w:w="%d" w:type="dxa"/>' % sum(w),
         u'<w:tblBorders>'
         u'<w:top w:val="single" w:sz="4" w:space="0" w:color="808080"/>'
         u'<w:left w:val="single" w:sz="4" w:space="0" w:color="808080"/>'
         u'<w:bottom w:val="single" w:sz="4" w:space="0" w:color="808080"/>'
         u'<w:right w:val="single" w:sz="4" w:space="0" w:color="808080"/>'
         u'<w:insideH w:val="single" w:sz="4" w:space="0" w:color="808080"/>'
         u'<w:insideV w:val="single" w:sz="4" w:space="0" w:color="808080"/>'
         u'</w:tblBorders><w:tblLook w:val="04A0"/></w:tblPr><w:tblGrid>']
    for cw in w:
        p.append(u'<w:gridCol w:w="%d"/>' % cw)
    p.append(u"</w:tblGrid>")
    for ri, row in enumerate(rows):
        p.append(u"<w:tr>")
        if ri == 0 and header:
            p.append(u'<w:trPr><w:tblHeader/></w:trPr>')
        for ci, cell in enumerate(row):
            p.append(u'<w:tc><w:tcPr><w:tcW w:w="%d" w:type="dxa"/>' % w[ci])
            if ri == 0 and header:
                p.append(u'<w:shd w:val="clear" w:color="auto" w:fill="D9E2F3"/>')
            p.append(u"<w:vAlign w:val=\"center\"/></w:tcPr>")
            p.append(docx_para(cell, bold=(ri == 0 and header)))
            p.append(u"</w:tc>")
        p.append(u"</w:tr>")
    p.append(u"</w:tbl>")
    # an empty paragraph must follow a table, otherwise Word sometimes reports the file as corrupt
    p.append(u"<w:p/>")
    return u"".join(p)


def build_docx(out_path, ops, landscape=False, dry=False):
    body = []
    for kind, val in ops:
        if kind == "title":
            body.append(docx_para(val, style="Title"))
        elif kind == "heading":
            lvl, txt = val
            body.append(docx_para(txt, style=HEADING_IDS.get(lvl, "Heading3")))
        elif kind == "para":
            body.append(docx_para(val))
        elif kind == "table":
            body.append(docx_table(val[0], val[1], val[2]))
        elif kind == "pagebreak":
            body.append(u'<w:p><w:r><w:br w:type="page"/></w:r></w:p>')

    if landscape:
        sect = (u'<w:sectPr><w:pgSz w:w="16838" w:h="11906" w:orient="landscape"/>'
                u'<w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" '
                u'w:header="851" w:footer="992" w:gutter="0"/></w:sectPr>')
    else:
        sect = (u'<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>'
                u'<w:pgMar w:top="1440" w:right="1800" w:bottom="1440" w:left="1800" '
                u'w:header="851" w:footer="992" w:gutter="0"/></w:sectPr>')

    document = (XMLDECL +
                u'<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
                u'<w:body>' + u"".join(body) + sect + u'</w:body></w:document>')

    ct = content_types(
        [("rels", "application/vnd.openxmlformats-package.relationships+xml"),
         ("xml", "application/xml")],
        [("word/document.xml",
          "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"),
         ("word/styles.xml",
          "application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"),
         ("docProps/core.xml",
          "application/vnd.openxmlformats-package.core-properties+xml"),
         ("docProps/app.xml",
          "application/vnd.openxmlformats-officedocument.extended-properties+xml")])

    title = u""
    for kind, val in ops:
        if kind in ("title", "heading"):
            title = val[1] if kind == "heading" else val
            break

    parts = [
        ("[Content_Types].xml", ct),
        ("_rels/.rels", relationships([
            ("rId1", RT_DOC + "officeDocument", "word/document.xml"),
            ("rId2", "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties",
             "docProps/core.xml"),
            ("rId3", RT_DOC + "extended-properties", "docProps/app.xml")])),
        ("word/document.xml", document),
        ("word/styles.xml", DOCX_STYLES),
        ("word/_rels/document.xml.rels", relationships([
            ("rId1", RT_DOC + "styles", "styles.xml")])),
        ("docProps/core.xml", core_props(title, "WZXP")),
        ("docProps/app.xml", XMLDECL +
         u'<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
         u'<Application>Microsoft Office Word</Application></Properties>'),
    ]
    if dry:
        for name, _c in parts:
            emit(u"  [dry-run] %s" % name)
        return None
    p = write_package(out_path, parts)
    emit(u"[written] %s  (%d bytes, %d parts)" % (p, os.path.getsize(p), len(parts)))
    return p


# ------------------------------------------------------------------- XLSX ---
def _sheet_name(name, used):
    bad = u'[]:*?/\\'
    n = u"".join((u" " if ch in bad else ch) for ch in (name or u""))[:31].strip() or u"Sheet"
    base, i = n, 2
    while n.lower() in used:
        suffix = u"_%d" % i
        n = base[:31 - len(suffix)] + suffix
        i += 1
    used.add(n.lower())
    return n


def col_letter(i):
    """0 -> A, 25 -> Z, 26 -> AA"""
    s = u""
    i += 1
    while i:
        i, r = divmod(i - 1, 26)
        s = chr(65 + r) + s
    return s


DATE_RE = re.compile(r"^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$")
NUM_RE = re.compile(r"^-?\d+(\.\d+)?([eE][-+]?\d+)?$")
EPOCH = datetime.datetime(1899, 12, 31)


def date_to_serial(text):
    m = DATE_RE.match(text.strip())
    if not m:
        return None
    try:
        d = datetime.date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
    except ValueError:
        return None
    dt = datetime.datetime(d.year, d.month, d.day)
    if dt < EPOCH:
        return None
    n = (dt - EPOCH).days
    if n > 60:                    # Excel treats 1900 as a leap year, so +1 after 1900-03-01
        n += 1
    return n


def build_xlsx(out_path, sheets, force_text=False, want_dates=False,
               header_first=True, dry=False):
    """sheets: [(name, rows)]"""
    used = set()
    norm = []
    for i, (name, rows) in enumerate(sheets, 1):
        norm.append((_sheet_name(name or (u"Sheet%d" % i), used), rows))

    sst = []
    sst_idx = {}

    def s_id(text):
        if text in sst_idx:
            return sst_idx[text]
        sst_idx[text] = len(sst)
        sst.append(text)
        return sst_idx[text]

    sheet_xmls = []
    for si, (name, rows) in enumerate(norm, 1):
        maxc = 0
        body = []
        for ri, row in enumerate(rows, 1):
            cells = []
            for ci, val in enumerate(row):
                if val is None:
                    text = u""
                elif PY2:
                    text = val if isinstance(val, unicode) else u"%s" % val   # noqa: F821
                else:
                    text = val if isinstance(val, str) else u"%s" % val
                text = text.strip()
                ref = u"%s%d" % (col_letter(ci), ri)
                style = ""
                if ri == 1 and header_first and rows:
                    style = ' s="1"'
                stored = False
                if not force_text:
                    if want_dates:
                        ser = date_to_serial(text)
                        if ser is not None:
                            cells.append(u'<c r="%s" s="2"><v>%d</v></c>' % (ref, ser))
                            stored = True
                    if not stored and NUM_RE.match(text):
                        # values with leading zeros (order numbers, postal codes) stay text so the zeros are not lost
                        if len(text) > 1 and text[0] == "0" and text[1] != ".":
                            pass
                        else:
                            cells.append(u'<c r="%s"%s><v>%s</v></c>' % (ref, style, text))
                            stored = True
                if not stored:
                    cells.append(u'<c r="%s"%s t="s"><v>%d</v></c>' % (ref, style, s_id(text)))
                maxc = max(maxc, ci + 1)
            body.append(u'<row r="%d">%s</row>' % (ri, u"".join(cells)))
        dim = u"A1:%s%d" % (col_letter(max(maxc, 1) - 1), max(len(rows), 1))
        cols = u""
        if maxc:
            cols = u"<cols>" + u"".join(
                u'<col min="%d" max="%d" width="18" customWidth="1"/>' % (i, i)
                for i in range(1, maxc + 1)) + u"</cols>"
        # frozen top row: <pane> must be a child element of <sheetView>, not an attribute of it
        # (as an attribute openpyxl raises TypeError and Excel reports the file as corrupt)
        freeze = (u'<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>'
                  if (header_first and rows) else u"")
        sheet_xmls.append((si, name, XMLDECL +
                           u'<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                           u'<dimension ref="%s"/>'
                           u'<sheetViews><sheetView workbookViewId="0">%s</sheetView></sheetViews>'
                           u'<sheetFormatPr defaultRowHeight="15"/>%s'
                           u'<sheetData>%s</sheetData></worksheet>'
                           % (dim, freeze, cols, u"".join(body))))

    wb = [XMLDECL,
          u'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
          u'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">',
          u"<sheets>"]
    for i, name, _x in sheet_xmls:
        wb.append(u'<sheet name="%s" sheetId="%d" r:id="rId%d"/>' % (esc(name), i, i))
    wb.append(u"</sheets></workbook>")

    styles = XMLDECL + u'''<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd"/></numFmts>
<fonts count="2"><font><sz val="11"/><color theme="1"/><name val="Calibri"/></font><font><b/><sz val="11"/><color theme="1"/><name val="Calibri"/></font></fonts>
<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FFD9E2F3"/><bgColor indexed="64"/></patternFill></fill></fills>
<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="3">
<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
<xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/>
<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
</cellXfs>
<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>'''

    sst_xml = (XMLDECL +
               u'<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
               u'count="%d" uniqueCount="%d">' % (len(sst), len(sst)) +
               u"".join(u"<si><t xml:space=\"preserve\">%s</t></si>" % esc(s) for s in sst) +
               u"</sst>")

    overrides = [("xl/workbook.xml",
                  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"),
                 ("xl/styles.xml",
                  "application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"),
                 ("xl/sharedStrings.xml",
                  "application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"),
                 ("docProps/core.xml",
                  "application/vnd.openxmlformats-package.core-properties+xml"),
                 ("docProps/app.xml",
                  "application/vnd.openxmlformats-officedocument.extended-properties+xml")]
    for i, _n, _x in sheet_xmls:
        overrides.append(("xl/worksheets/sheet%d.xml" % i,
                          "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"))
    ct = content_types(
        [("rels", "application/vnd.openxmlformats-package.relationships+xml"),
         ("xml", "application/xml")], overrides)

    wb_rels = [(u"rId%d" % i, RT_DOC + "worksheet", "worksheets/sheet%d.xml" % i)
               for i, _n, _x in sheet_xmls]
    nxt = len(wb_rels) + 1
    wb_rels.append((u"rId%d" % nxt, RT_DOC + "styles", "styles.xml"))
    wb_rels.append((u"rId%d" % (nxt + 1), RT_DOC + "sharedStrings", "sharedStrings.xml"))

    parts = [("[Content_Types].xml", ct),
             ("_rels/.rels", relationships([
                 ("rId1", RT_DOC + "officeDocument", "xl/workbook.xml"),
                 ("rId2", "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties",
                  "docProps/core.xml"),
                 ("rId3", RT_DOC + "extended-properties", "docProps/app.xml")])),
             ("xl/workbook.xml", u"".join(wb)),
             ("xl/_rels/workbook.xml.rels", relationships(wb_rels)),
             ("xl/styles.xml", styles),
             ("xl/sharedStrings.xml", sst_xml)]
    for i, _n, xml in sheet_xmls:
        parts.append(("xl/worksheets/sheet%d.xml" % i, xml))
    parts.append(("docProps/core.xml", core_props(norm[0][0], "WZXP")))
    parts.append(("docProps/app.xml", XMLDECL +
                  u'<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
                  u'<Application>Microsoft Excel</Application></Properties>'))

    if dry:
        for name, _c in parts:
            emit(u"  [dry-run] %s" % name)
        return None
    p = write_package(out_path, parts)
    emit(u"[written] %s  (%d bytes, %d sheets, %d shared strings)"
         % (p, os.path.getsize(p), len(sheet_xmls), len(sst)))
    return p


# ------------------------------------------------------------------- PPTX ---
EMU_W43 = (9144000, 6858000)
EMU_W169 = (12192000, 6858000)

P_NS = (u'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
        u'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" '
        u'xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"')

SP_TREE_HEAD = (
    u'<p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>'
    u'<p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/>'
    u'<a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>')

THEME = XMLDECL + u'''<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office">
<a:themeElements><a:clrScheme name="Office">
<a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>
<a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1>
<a:dk2><a:srgbClr val="1F3864"/></a:dk2><a:lt2><a:srgbClr val="EEECE1"/></a:lt2>
<a:accent1><a:srgbClr val="4472C4"/></a:accent1><a:accent2><a:srgbClr val="ED7D31"/></a:accent2>
<a:accent3><a:srgbClr val="A5A5A5"/></a:accent3><a:accent4><a:srgbClr val="FFC000"/></a:accent4>
<a:accent5><a:srgbClr val="5B9BD5"/></a:accent5><a:accent6><a:srgbClr val="70AD47"/></a:accent6>
<a:hlink><a:srgbClr val="0563C1"/></a:hlink><a:folHlink><a:srgbClr val="954F72"/></a:folHlink>
</a:clrScheme>
<a:fontScheme name="Office"><a:majorFont><a:latin typeface="Calibri Light"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont><a:minorFont><a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont></a:fontScheme>
<a:fmtScheme name="Office"><a:fillStyleLst>
<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
<a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:fillStyleLst>
<a:lnStyleLst>
<a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/></a:ln>
<a:ln w="12700"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/></a:ln>
<a:ln w="19050"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/></a:ln></a:lnStyleLst>
<a:effectStyleLst>
<a:effectStyle><a:effectLst/></a:effectStyle>
<a:effectStyle><a:effectLst/></a:effectStyle>
<a:effectStyle><a:effectLst/></a:effectStyle></a:effectStyleLst>
<a:bgFillStyleLst>
<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
<a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:bgFillStyleLst>
</a:fmtScheme></a:themeElements></a:theme>'''

MASTER = XMLDECL + u'''<p:sldMaster ''' + P_NS + u'''>
<p:cSld><p:bg><p:bgPr><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>
''' + SP_TREE_HEAD + u'''</p:spTree></p:cSld>
<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>
<p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst>
<p:txStyles>
<p:titleStyle><a:lvl1pPr algn="l"><a:defRPr sz="4400"><a:solidFill><a:schemeClr val="tx1"/></a:solidFill><a:latin typeface="+mj-lt"/><a:ea typeface="+mj-ea"/></a:defRPr></a:lvl1pPr></p:titleStyle>
<p:bodyStyle><a:lvl1pPr><a:defRPr sz="2400"><a:solidFill><a:schemeClr val="tx1"/></a:solidFill><a:latin typeface="+mn-lt"/><a:ea typeface="+mn-ea"/></a:defRPr></a:lvl1pPr></p:bodyStyle>
<p:otherStyle><a:lvl1pPr><a:defRPr sz="1800"/></a:lvl1pPr></p:otherStyle>
</p:txStyles></p:sldMaster>'''

LAYOUT = XMLDECL + u'<p:sldLayout ' + P_NS + u' type="blank" preserve="1">' \
    u'<p:cSld name="Blank">' + SP_TREE_HEAD + u'</p:spTree></p:cSld>' \
    u'<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>'


def _txbox(shape_id, name, x, y, cx, cy, paragraphs, anchor="t", ph=None):
    """paragraphs: [(text, level, font size, bold, alignment)]; ph is body/title, used for notes-page placeholders."""
    body = [u'<a:bodyPr wrap="square" lIns="91440" tIns="45720" rIns="91440" bIns="45720" '
            u'anchor="%s"><a:normAutofit/></a:bodyPr><a:lstStyle/>' % anchor]
    for text, lvl, size, bold, algn in paragraphs:
        p = [u"<a:p>"]
        p.append(u'<a:pPr marL="%d" indent="%d"%s>'
                 % (lvl * 228600, -228600 if lvl else 0,
                    u' algn="%s"' % algn if algn else u""))
        if lvl:
            p.append(u'<a:buFont typeface="Arial" pitchFamily="34" charset="0"/>'
                     u'<a:buChar char="%s"/>' % (u"\u2022" if lvl == 1 else u"\u2013"))
        else:
            p.append(u"<a:buNone/>")
        p.append(u"</a:pPr>")
        segs = u"%s" % text
        for i, seg in enumerate(segs.split(u"\n")):
            p.append(u"<a:r><a:rPr lang=\"zh-CN\" altLang=\"en-US\" sz=\"%d\"%s dirty=\"0\">"
                     u"<a:solidFill><a:schemeClr val=\"tx1\"/></a:solidFill>"
                     u"<a:latin typeface=\"+mn-lt\"/><a:ea typeface=\"+mn-ea\"/></a:rPr>"
                     u"<a:t>%s</a:t></a:r>" % (size, u' b="1"' if bold else u"", esc(seg)))
            if i < len(segs.split(u"\n")) - 1:
                p.append(u'<a:br><a:rPr lang="zh-CN" sz="%d"/></a:br>' % size)
        p.append(u"</a:p>")
        body.append(u"".join(p))
    if not paragraphs:
        body.append(u"<a:p><a:endParaRPr lang=\"zh-CN\"/></a:p>")

    nvpr = (u'<p:nvPr><p:ph type="%s" idx="1"/></p:nvPr>' % ph) if ph else u"<p:nvPr/>"
    return (u'<p:sp><p:nvSpPr><p:cNvPr id="%d" name="%s"/><p:cNvSpPr>'
            u'<a:spLocks noGrp="1"/></p:cNvSpPr>%s</p:nvSpPr>'
            u'<p:spPr><a:xfrm><a:off x="%d" y="%d"/><a:ext cx="%d" cy="%d"/></a:xfrm>'
            u'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>'
            u'<p:txBody>%s</p:txBody></p:sp>'
            % (shape_id, esc(name), nvpr, x, y, cx, cy, u"".join(body)))


NOTES_MASTER = XMLDECL + u'<p:notesMaster ' + P_NS + u'>' \
    u'<p:cSld>' + SP_TREE_HEAD + \
    u'<p:sp><p:nvSpPr><p:cNvPr id="2" name="Slide Image Placeholder 1"/>' \
    u'<p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="sldImg"/></p:nvPr>' \
    u'</p:nvSpPr><p:spPr/></p:sp>' \
    u'<p:sp><p:nvSpPr><p:cNvPr id="3" name="Notes Placeholder 2"/>' \
    u'<p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr>' \
    u'<p:nvPr><p:ph type="body" idx="1"/></p:nvPr></p:nvSpPr><p:spPr/>' \
    u'<p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:endParaRPr lang="zh-CN"/></a:p></p:txBody></p:sp>' \
    u'</p:spTree></p:cSld>' \
    u'<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" ' \
    u'accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" ' \
    u'hlink="hlink" folHlink="folHlink"/></p:notesMaster>'


def build_pptx(out_path, slides, wide=False, dry=False):
    """slides: [{"title":.., "bullets":[(lvl,text)], "notes":..}]"""
    W, H = EMU_W169 if wide else EMU_W43
    margin = int(W * 0.06)
    title_h = int(H * 0.18)

    slide_parts = []
    for i, s in enumerate(slides, 1):
        shapes = [SP_TREE_HEAD]
        sid = 2
        if s.get("title"):
            shapes.append(_txbox(sid, u"Title %d" % i, margin, int(H * 0.07),
                                 W - 2 * margin, title_h,
                                 [(s["title"], 0, 4000 if not wide else 4000, True, None)]))
            sid += 1
        paras = []
        for lvl, txt in (s.get("bullets") or []):
            paras.append((txt, lvl, 2400 if lvl == 0 else 2000, False, None))
        if paras:
            shapes.append(_txbox(sid, u"Body %d" % i, margin,
                                 int(H * 0.07) + title_h + int(H * 0.03),
                                 W - 2 * margin, H - (int(H * 0.07) + title_h + int(H * 0.06)),
                                 paras))
            sid += 1
        shapes.append(u"</p:spTree>")
        slide_parts.append((i, XMLDECL + u"<p:sld " + P_NS + u"><p:cSld>" +
                            u"".join(shapes) + u"</p:cSld>"
                            u"<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>"))

    notes_parts = []
    for i, s in enumerate(slides, 1):
        if not s.get("notes"):
            continue
        # a notes page needs a slide-image placeholder plus a body placeholder, otherwise PowerPoint asks to repair the file
        notes_parts.append((i, XMLDECL + u"<p:notes " + P_NS + u"><p:cSld>" + SP_TREE_HEAD +
                            u'<p:sp><p:nvSpPr><p:cNvPr id="2" name="Slide Image"/>'
                            u'<p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr>'
                            u'<p:nvPr><p:ph type="sldImg"/></p:nvPr></p:nvSpPr>'
                            u'<p:spPr><a:xfrm><a:off x="685800" y="685800"/>'
                            u'<a:ext cx="5486400" cy="3086100"/></a:xfrm>'
                            u'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:sp>' +
                            _txbox(3, u"Notes %d" % i, 685800, 2209800, 5486400, 3886200,
                                   [(s["notes"], 0, 1200, False, None)], ph="body") +
                            u"</p:spTree></p:cSld>"
                            u"<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>"))

    has_notes = bool(notes_parts)
    rid_notes_master = 2 if has_notes else None
    pres = [XMLDECL, u"<p:presentation " + P_NS + u">",
            u'<p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>']
    if has_notes:
        pres.append(u'<p:notesMasterIdLst>'
                    u'<p:notesMasterId r:id="rId2"/></p:notesMasterIdLst>')
    pres.append(u"<p:sldIdLst>")
    for i in range(1, len(slide_parts) + 1):
        pres.append(u'<p:sldId id="%d" r:id="rId%d"/>' % (255 + i, 100 + i))
    pres.append(u"</p:sldIdLst>")
    pres.append(u'<p:sldSz cx="%d" cy="%d"/><p:notesSz cx="6858000" cy="9144000"/>' % (W, H))
    nxt = 100 + len(slide_parts) + 1
    pres.append(u"</p:presentation>")

    pres_rels = [(u"rId1", RT_DOC + "slideMaster", "slideMasters/slideMaster1.xml")]
    if notes_parts:
        # notesMaster hangs off the presentation rels; rId2 matches notesMasterIdLst
        pres_rels.append((u"rId2", RT_DOC + "notesMaster", "notesMasters/notesMaster1.xml"))
    for i in range(1, len(slide_parts) + 1):
        pres_rels.append((u"rId%d" % (100 + i), RT_DOC + "slide", "slides/slide%d.xml" % i))
    pres_rels.append((u"rId%d" % nxt, RT_DOC + "presProps", "presProps.xml"))
    pres_rels.append((u"rId%d" % (nxt + 1), RT_DOC + "viewProps", "viewProps.xml"))
    pres_rels.append((u"rId%d" % (nxt + 2), RT_DOC + "theme", "theme/theme1.xml"))
    pres_rels.append((u"rId%d" % (nxt + 3), RT_DOC + "tableStyles", "tableStyles.xml"))

    overrides = [("ppt/presentation.xml",
                  "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"),
                 ("ppt/slideMasters/slideMaster1.xml",
                  "application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"),
                 ("ppt/slideLayouts/slideLayout1.xml",
                  "application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"),
                 ("ppt/theme/theme1.xml",
                  "application/vnd.openxmlformats-officedocument.theme+xml"),
                 ("ppt/presProps.xml",
                  "application/vnd.openxmlformats-officedocument.presentationml.presProps+xml"),
                 ("ppt/viewProps.xml",
                  "application/vnd.openxmlformats-officedocument.presentationml.viewProps+xml"),
                 ("ppt/tableStyles.xml",
                  "application/vnd.openxmlformats-officedocument.presentationml.tableStyles+xml"),
                 ("docProps/core.xml",
                  "application/vnd.openxmlformats-package.core-properties+xml"),
                 ("docProps/app.xml",
                  "application/vnd.openxmlformats-officedocument.extended-properties+xml")]
    for i, _x in slide_parts:
        overrides.append(("ppt/slides/slide%d.xml" % i,
                          "application/vnd.openxmlformats-officedocument.presentationml.slide+xml"))
    for i, _x in notes_parts:
        overrides.append(("ppt/notesSlides/notesSlide%d.xml" % i,
                          "application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml"))
    if notes_parts:
        overrides.append(("ppt/notesMasters/notesMaster1.xml",
                          "application/vnd.openxmlformats-officedocument.presentationml.notesMaster+xml"))
        overrides.append(("ppt/theme/theme2.xml",
                          "application/vnd.openxmlformats-officedocument.theme+xml"))

    ct = content_types(
        [("rels", "application/vnd.openxmlformats-package.relationships+xml"),
         ("xml", "application/xml")], overrides)

    parts = [("[Content_Types].xml", ct),
             ("_rels/.rels", relationships([
                 ("rId1", RT_DOC + "officeDocument", "ppt/presentation.xml"),
                 ("rId2", "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties",
                  "docProps/core.xml"),
                 ("rId3", RT_DOC + "extended-properties", "docProps/app.xml")])),
             ("ppt/presentation.xml", u"".join(pres)),
             ("ppt/_rels/presentation.xml.rels", relationships(pres_rels)),
             ("ppt/slideMasters/slideMaster1.xml", MASTER),
             ("ppt/slideMasters/_rels/slideMaster1.xml.rels", relationships([
                 ("rId1", RT_DOC + "slideLayout", "../slideLayouts/slideLayout1.xml"),
                 ("rId2", RT_DOC + "theme", "../theme/theme1.xml")])),
             ("ppt/slideLayouts/slideLayout1.xml", LAYOUT),
             ("ppt/slideLayouts/_rels/slideLayout1.xml.rels", relationships([
                 ("rId1", RT_DOC + "slideMaster", "../slideMasters/slideMaster1.xml")])),
             ("ppt/theme/theme1.xml", THEME),
             ("ppt/presProps.xml", XMLDECL + u"<p:presentationPr " + P_NS + u"/>"),
             ("ppt/viewProps.xml", XMLDECL + u"<p:viewPr " + P_NS + u"/>"),
             ("ppt/tableStyles.xml", XMLDECL +
              u'<a:tblStyleLst xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
              u'def="{5C22544A-7EE6-4342-B048-85BDC9FD1C3A}"/>')]
    for i, xml in slide_parts:
        parts.append(("ppt/slides/slide%d.xml" % i, xml))
        rels = [(u"rId1", RT_DOC + "slideLayout", "../slideLayouts/slideLayout1.xml")]
        for ni, _x in notes_parts:
            if ni == i:
                rels.append((u"rId2", RT_DOC + "notesSlide", "../notesSlides/notesSlide%d.xml" % i))
        parts.append(("ppt/slides/_rels/slide%d.xml.rels" % i, relationships(rels)))
    if notes_parts:
        parts.append(("ppt/notesMasters/notesMaster1.xml", NOTES_MASTER))
        parts.append(("ppt/notesMasters/_rels/notesMaster1.xml.rels", relationships([
            (u"rId1", RT_DOC + "theme", "../theme/theme2.xml")])))
        # the notesMaster theme must be its own theme2.xml; sharing theme1 with slideMaster is rejected by PowerPoint
        parts.append(("ppt/theme/theme2.xml", THEME))
    for i, xml in notes_parts:
        parts.append(("ppt/notesSlides/notesSlide%d.xml" % i, xml))
        parts.append(("ppt/notesSlides/_rels/notesSlide%d.xml.rels" % i, relationships([
            (u"rId1", RT_DOC + "slide", "../slides/slide%d.xml" % i),
            (u"rId2", RT_DOC + "notesMaster", "../notesMasters/notesMaster1.xml")])))
    parts.append(("docProps/core.xml",
                  core_props(slides[0].get("title", "") if slides else "", "WZXP")))
    parts.append(("docProps/app.xml", XMLDECL +
                  u'<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
                  u'<Application>Microsoft Office PowerPoint</Application>'
                  u'<Slides>%d</Slides></Properties>' % len(slide_parts)))

    if dry:
        for name, _c in parts:
            emit(u"  [dry-run] %s" % name)
        return None
    p = write_package(out_path, parts)
    emit(u"[written] %s  (%d bytes, %d slides, %s)"
         % (p, os.path.getsize(p), len(slide_parts), u"16:9" if wide else u"4:3"))
    return p


# ------------------------------------------------------------------- main ---
VALUE_FLAGS = ("--title", "--heading", "--para", "--table", "--sheet", "--csv",
               "--tsv", "--rows", "--slide", "--bullet", "--subbullet", "--md",
               "--notes", "--sep", "--width")


def usage():
    emit(__doc__)


def next_value(argv, i):
    """Take argv[i+1] as the value and return (value, i+1). The caller's loop also does i += 1 at the end, landing exactly on the next item.

    Note: a value that itself starts with -- (a negative number, or text like --xx) is treated as an option,
    in which case pass it as `--para="--xx"` or prefix the value with a space.
    """
    if i + 1 < len(argv) and not argv[i + 1].startswith("--"):
        return argv[i + 1], i + 1
    raise SystemExit(u"[ERROR] %s is missing its value" % argv[i])


def split_equals(args):
    """Split --para=TEXT into ['--para', 'TEXT'], so a value starting with -- can still be passed."""
    out = []
    for a in args:
        if a.startswith("--") and "=" in a:
            k, v = a.split("=", 1)
            out.extend([k, v])
        else:
            out.append(a)
    return out


def main(argv):
    if len(argv) < 3:
        usage()
        return 2
    kind = argv[1].lower()
    out = argv[2]
    rest = split_equals(argv[3:])
    dry = "--dry-run" in rest

    if kind in ("-h", "--help", "help"):
        usage()
        return 0

    if kind == "docx":
        ops = []
        i = 0
        while i < len(rest):
            a = rest[i]
            if a == "--title":
                v, i = next_value(rest, i); ops.append(("title", v))
            elif a.startswith("--heading"):
                lvl = int(a.replace("--heading", "") or 1) if a != "--heading" else 1
                v, i = next_value(rest, i); ops.append(("heading", (min(max(lvl, 1), 3), v)))
            elif a == "--para":
                v, i = next_value(rest, i); ops.append(("para", v))
            elif a == "--table":
                v, i = next_value(rest, i)
                rows = read_table_file(v) if os.path.isfile(v) else [c.split(u",") for c in
                                                                     [v]]
                ops.append(("table", (rows, None, "--no-header" not in rest)))
            elif a in ("--pagebreak", "--landscape", "--no-header", "--dry-run"):
                pass
            else:
                emit(u"[WARN] ignoring unrecognised argument %s" % a)
            i += 1
        if not ops:
            emit(u"[ERROR] nothing to write. Give at least one of --title/--heading/--para/--table")
            return 2
        build_docx(out, ops, landscape=("--landscape" in rest), dry=dry)

    elif kind == "xlsx":
        sheets = []            # [(name, rows)]
        cur_name = None
        cur_rows = []
        i = 0

        def flush():
            if cur_rows:
                sheets.append((cur_name, list(cur_rows)))
                del cur_rows[:]

        while i < len(rest):
            a = rest[i]
            if a == "--sheet":
                flush()
                cur_name, i = next_value(rest, i)
                cur_name = cur_name
            elif a in ("--csv", "--tsv"):
                v, i = next_value(rest, i)
                delim = "\t" if a == "--tsv" else None
                loaded = read_table_file(v, delim)
                cur_rows.extend(loaded)
                emit(u"  read %s (%d rows)" % (v, len(loaded)))
            elif a == "--rows":
                v, i = next_value(rest, i)
                sep = u"\t" if "--tab" in rest else u","
                cur_rows.append([c.strip() for c in v.split(sep)])
            elif a in ("--text", "--dates", "--no-header", "--tab", "--dry-run"):
                pass
            else:
                emit(u"[WARN] ignoring unrecognised argument %s" % a)
            i += 1
        flush()
        if not sheets:
            emit(u"[ERROR] no data. Use --csv file / --rows a,b,c")
            return 2
        build_xlsx(out, sheets, force_text=("--text" in rest),
                   want_dates=("--dates" in rest),
                   header_first=("--no-header" not in rest), dry=dry)

    elif kind == "pptx":
        slides = []
        i = 0
        while i < len(rest):
            a = rest[i]
            if a == "--slide":
                v, i = next_value(rest, i)
                slides.append({"title": v, "bullets": [], "notes": ""})
            elif a == "--bullet":
                v, i = next_value(rest, i)
                if not slides:
                    slides.append({"title": "", "bullets": [], "notes": ""})
                slides[-1]["bullets"].append((0, v))
            elif a == "--subbullet":
                v, i = next_value(rest, i)
                if not slides:
                    slides.append({"title": "", "bullets": [], "notes": ""})
                slides[-1]["bullets"].append((1, v))
            elif a == "--notes":
                v, i = next_value(rest, i)
                if not slides:
                    slides.append({"title": "", "bullets": [], "notes": ""})
                slides[-1]["notes"] = v
            elif a == "--md":
                v, i = next_value(rest, i)
                slides.extend(parse_md_slides(v))
            elif a in ("--16:9", "--4:3", "--dry-run"):
                pass
            else:
                emit(u"[WARN] ignoring unrecognised argument %s" % a)
            i += 1
        if not slides:
            emit(u"[ERROR] no slides. Use --slide TITLE --bullet TEXT, or --md outline.md")
            return 2
        build_pptx(out, slides, wide=("--16:9" in rest), dry=dry)

    else:
        emit(u"[ERROR] unknown document type %s (expected docx / xlsx / pptx)" % kind)
        return 2
    return 0


def parse_md_slides(path):
    """Markdown outline -> slides. Lines starting with # / ## are titles, - / * / N. are bullets, the rest is body text."""
    if not os.path.isfile(path):
        raise SystemExit(u"[ERROR] no such outline file: %s" % path)
    f = open(path, "rb")
    try:
        raw = f.read()
    finally:
        f.close()
    text = None
    for enc in ("utf-8-sig", "utf-8", "mbcs", "cp936", "latin-1"):
        try:
            text = raw.decode(enc)
            break
        except (UnicodeDecodeError, LookupError):
            continue
    if text is None:
        raise SystemExit(u"[ERROR] cannot decode %s" % path)
    slides = []
    for line in text.splitlines():
        line = line.rstrip()
        if not line.strip():
            continue
        m = re.match(r"^(#{1,6})\s+(.*)$", line)
        if m:
            slides.append({"title": m.group(2).strip(), "bullets": [], "notes": ""})
            continue
        m = re.match(r"^\s*[-*+]\s+(.*)$", line)
        if m:
            if not slides:
                slides.append({"title": "", "bullets": [], "notes": ""})
            lvl = min((len(line) - len(line.lstrip())) // 2, 1)
            slides[-1]["bullets"].append((lvl, m.group(1).strip()))
            continue
        m = re.match(r"^\s*\d+[.)]\s+(.*)$", line)
        if m:
            if not slides:
                slides.append({"title": "", "bullets": [], "notes": ""})
            slides[-1]["bullets"].append((0, m.group(1).strip()))
            continue
        if not slides:
            slides.append({"title": line.strip(), "bullets": [], "notes": ""})
        else:
            slides[-1]["bullets"].append((0, line.strip()))
    return slides


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except KeyboardInterrupt:
        sys.exit(130)
