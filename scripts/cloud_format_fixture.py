"""Small original, unprotected documents for exercising the actual import paths."""
import pathlib
import struct
import sys
import zipfile
import zlib

root = pathlib.Path(sys.argv[1])


def archive(name, entries):
    with zipfile.ZipFile(root / name, 'w', compression=zipfile.ZIP_DEFLATED) as z:
        for path, data in entries:
            z.writestr(path, data)


def png(color):
    def chunk(tag, data):
        return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))
    header = struct.pack('>IIBBBBB', 128, 160, 8, 2, 0, 0, 0)
    data = zlib.compress((b'\0' + bytes(color) * 128) * 160)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IDAT', data) + chunk(b'IEND', b'')


def fb2(text, encoding='utf-8'):
    return (f'<?xml version="1.0" encoding="{encoding}"?>'
            '<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">'
            '<description><title-info><book-title>Small Boats</book-title>'
            '<lang>en</lang></title-info></description>'
            f'<body><section><title><p>First</p></title><p>{text}</p></section></body>'
            '</FictionBook>').encode(encoding)


def value(n):
    raw = bytes([128 | (n & 127)])
    while n > 127:
        n >>= 7
        raw = bytes([n & 127]) + raw
    return raw


def index(entries, strings=False):
    """One INDX directory record, one INDX data record, each with its IDXT."""
    def header(kind, offset, count):
        buf = bytearray(192)
        struct.pack_into('>4sII', buf, 0, b'INDX', len(buf), kind)
        struct.pack_into('>IIIIII', buf, 16, 1, offset, count, 65001, 0, len(entries))
        if strings and kind == 2:
            struct.pack_into('>I', buf, 52, 1)
        return buf

    def aligned(raw):
        return raw + bytes(-len(raw) % 4)

    tags = entries[0][1]
    table = b''.join(bytes([key, len(values), 1 << i, 0]) for i, (key, values) in enumerate(tags))
    table += bytes([0, 0, 0, 1])
    tagx = struct.pack('>4sII', b'TAGX', 12 + len(table), 1) + table
    payload, offsets = b'', b''
    for name, fields in entries:
        offsets += struct.pack('>H', 192 + len(payload))
        label = bytes([len(name)]) + name
        payload += label + bytes([(1 << len(tags)) - 1])
        payload += b''.join(value(n) for _, values in fields for n in values)
    directory = aligned(tagx + label + struct.pack('>H', len(entries)))
    return [
        header(2, 192 + len(directory), 1) + directory + aligned(b'IDXT' + struct.pack('>H', 192 + len(tagx))),
        header(0, 192 + len(aligned(payload)), len(entries)) + aligned(payload) + aligned(b'IDXT' + offsets),
    ]


def indexed_text(marker, missing_file_number):
    """Two sections with interleaved skeleton text and two fragments apiece."""
    body, selectors = b'', b''
    skeletons, fragments = [], []
    for chapter in range(2):
        prefix = (f'<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Sail</title>'
                  '<link rel="stylesheet" type="text/css" href="kindle:flow:0001?mime=text/css"/>'
                  f'</head><body><h1>Coast {chapter + 1}</h1>').encode()
        between = b'<p>Middle current</p>'
        skeleton = prefix + between + b'<p>End current</p></body></html>'
        start = len(body)
        skeletons.append((f'SKEL{chapter:010}'.encode(), [(1, [2]), (6, [start, len(skeleton)])]))
        body += skeleton
        offset = 0
        for seq, position in enumerate((len(prefix), len(prefix) + len(between))):
            idx = len(fragments)
            part = f'<p aid="{idx}">{marker} {chapter + 1} {seq + 1}</p>'.encode()
            fields = [(2, [len(selectors)])]
            if not missing_file_number:
                fields.append((3, [chapter]))  # KF8 fragment's owning file
            fields += [(4, [idx]), (6, [offset, len(part)])]
            fragments.append((f'{start + position + offset:010}'.encode(), fields))
            selector = f'aid="{idx}"'.encode()
            selectors += value(len(selector)) + selector
            offset += len(part)
            body += part
    text = body + b'body{color:inherit}/* ExcludedFlow */'
    fdst = struct.pack('>4sIIIIII', b'FDST', 12, 2, 0, len(body), len(body), len(text))
    return text, [*index(skeletons), *index(fragments, strings=True), selectors, fdst]


def kindle(name, marker, kf8=False, compressed=False, exth=False, hybrid=False,
           huff=False, missing_file_number=False):
    if kf8:
        text, indexes = indexed_text(marker, missing_file_number)
    else:
        text = (f'<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Sail</title></head>'
                f'<body><p id="a">{marker}</p></body></html>').encode()
    title = b'Sail'
    data = bytearray(280 if kf8 else 248)
    struct.pack_into('>HHIHHHH', data, 0, 2 if compressed else 1, 0, len(text), 1, 4096, 0, 0)
    struct.pack_into('>4sIIIII', data, 16, b'MOBI', len(data) - 16, 2, 65001, 123, 8 if kf8 else 6)
    for i in [40, 44, 48, 52, 56, 60, 64, 68, 72, 76, 108, 112, 244]:
        struct.pack_into('>I', data, i, 0xffffffff)
    struct.pack_into('>II', data, 84, len(data), len(title))
    # Literal PalmDOC runs, including bytes outside the single-byte ASCII set.
    raw = b''.join(bytes([len(text[i:i + 8])]) + text[i:i + 8] for i in range(0, len(text), 8)) if compressed else text
    records = [data, raw]
    if huff:
        # Fixed 8-bit codes. The first phrase expands to the entire section.
        struct.pack_into('>H', data, 0, 17480)
        struct.pack_into('>II', data, 112, 2, 2)
        header = struct.pack('>4sIIIII', b'HUFF', 24, 24, 1048, 1304, 2328)
        u32 = [0xff88] * 256 + [0, 255] * 32
        table = header + struct.pack('>320I', *u32) + struct.pack('<320I', *u32)
        phrases = [text] + [bytes([i]) for i in range(1, 256)]
        offsets = bytearray()
        values = bytearray()
        for phrase in phrases:
            offsets += struct.pack('>H', 512 + len(values))
            values += struct.pack('>H', 0x8000 | len(phrase)) + phrase
        dictionary = struct.pack('>4sIII', b'CDIC', 16, 256, 8) + offsets + values
        records = [data, b'\xff', table, dictionary]
    if kf8:
        struct.pack_into('>I', data, 80, 2)
        struct.pack_into('>I', data, 104, 8)
        struct.pack_into('>II', data, 192, 7, 2)
        struct.pack_into('>IIII', data, 248, 4, 2, 0xffffffff, 0xffffffff)
        records.extend(indexes)
    if exth:
        struct.pack_into('>I', data, 128, 0x40)
        data += b'EXTH' + struct.pack('>II', 12, 0)
        struct.pack_into('>I', data, 84, len(data))
    data += title
    if hybrid:
        # EXTH field 121 selects record 3 as the KF8 header. Distinct content
        # distinguishes using it from a silent fallback to the MOBI6 text.
        legacy = b'<html><body><p>Old fallback</p></body></html>'
        first = bytearray(data[:248])
        struct.pack_into('>I', first, 4, len(legacy))
        struct.pack_into('>I', first, 20, 232)
        struct.pack_into('>I', first, 36, 6)
        struct.pack_into('>I', first, 84, 272)
        struct.pack_into('>I', first, 104, 6)
        struct.pack_into('>I', first, 128, 0x40)
        first += struct.pack('>4sIIIII', b'EXTH', 24, 1, 121, 12, 3) + title
        records = [first, legacy, b'BOUNDARY'] + records
    head = bytearray(80 + 8 * len(records))
    head[:4] = title
    head[60:68] = b'BOOKMOBI'
    struct.pack_into('>H', head, 76, len(records))
    off = len(head)
    for i, entry in enumerate(records):
        struct.pack_into('>II', head, 78 + 8 * i, off, i)
        off += len(entry)
    (root / name).write_bytes(head + b''.join(records))


kindle('Incomplete.azw3', 'CoveIndexed', kf8=True, missing_file_number=True)
kindle('Palm.MOBI', 'CovePalm')
kindle('Compressed.mobi', 'CoveCompressed', compressed=True)
kindle('Dictionary.mobi', 'CoveDictionary', huff=True)
kindle('Hybrid.Mobi', 'CoveHybrid', kf8=True, hybrid=True)
kindle('Indexed.AzW3', 'CoveIndexed', kf8=True)
kindle('Extended.azw3', 'CoveExtended', kf8=True, exth=True)
(root / 'Book.FB2').write_bytes(fb2('CoveSingle'))
(root / 'Cyrillic.fb2').write_bytes(fb2('Голубая бухта', 'windows-1251'))
archive('Packed.fb2.zip', [('folder/book.fb2', fb2('CovePacked'))])
archive('Legacy.Fb2.zIp', [('old.xml', fb2('CoveLegacy'))])
archive('Mixed.FB2.ZIP', [('other.txt', 'metadata'), ('folder/BOOK.FB2', fb2('CoveMixed'))])
archive('Strips.CbZ', [('001.png', png([22, 130, 130])), ('002.png', png([205, 156, 80]))])
(root / 'Poem.TXT').write_text('第一章 海面\nCovePoem 青色海湾。\n', encoding='utf-8')
(root / 'Legacy.txt').write_bytes('第一章 海面\n海湾渔船。\n'.encode('gbk'))
for ext in ('mobi', 'pdf', 'cbz', 'epub'):
    (root / f'Broken.{ext}').write_text('not a book')
(root / 'Broken.fb2').write_text('<html><body>test</body></html>')
archive('Broken.fb2.zip', [('img.png', png([11, 12, 13]))])
