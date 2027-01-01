"""Read one selected FB2 entry. Only validated, visible text crosses stdout."""
import codecs
import json
import re
import sys
import zlib
from xml.parsers import expat


BLOCK = 65536
ALLOWED = set("""section title subtitle p epigraph cite empty-line poem stanza v
                 text-author date table tr td th strong emphasis style a
                 strikethrough sub sup code""".split())
BREAKS = set("p v subtitle text-author date td th empty-line".split())


def chunks(stream, offset, packed, size, method, expected_crc):
    """Bound even one deflate call and check the actual end, length and CRC."""
    stream.seek(offset)
    inflater = zlib.decompressobj(-15) if method == 8 else None
    crc = 0
    while packed:
        raw = stream.read(min(BLOCK, packed))
        if not raw:
            raise ValueError()
        packed -= len(raw)
        while raw:
            if inflater:
                data = inflater.decompress(raw, BLOCK)
                if inflater.unused_data:
                    raise ValueError()
                raw = inflater.unconsumed_tail
            else:
                data, raw = raw, b''
            size -= len(data)
            if size < 0:
                raise ValueError()
            if expected_crc >= 0:
                crc = zlib.crc32(data, crc)
            if data:
                yield data
    if size or (inflater and not inflater.eof) or (expected_crc >= 0 and crc != expected_crc):
        raise ValueError()


def decode(parts):
    # Expat handles UTF-8/16 and single-byte code pages. Its native handler
    # cannot decode multibyte legacy encodings. Decode these incrementally.
    head = bytearray()
    for part in parts:
        head.extend(part)
        if b'?>' in head or len(head) >= BLOCK:
            break
    enc = re.match(br'''^(?:\xef\xbb\xbf)?<\?xml\s+[^?]*?\bencoding\s*=\s*['"]([^'"]+)''', head, re.I)
    decoder = None
    if enc:
        name = codecs.lookup(enc[1].decode('ascii')).name
        if name in ('gbk', 'gb18030', 'gb2312', 'big5', 'euc_kr', 'euc_jp',
                    'shift_jis', 'cp932', 'cp949', 'iso2022_jp'):
            decoder = codecs.getincrementaldecoder(name)()
    yield decoder.decode(head) if decoder else bytes(head)
    for part in parts:
        yield decoder.decode(part) if decoder else part
    if decoder:
        yield decoder.decode(b'', final=True)


class Document:
    def __init__(self, mode):
        self.mode = mode
        self.depth = self.skip = self.count = 0
        self.active = self.seen = self.nonempty = False
        self.titles = ['']
        self.heading = None
        self.emitted_title = None
        self.pending = []
        self.length = 0

    def send(self):
        if self.nonempty and self.pending:
            # A large heading may span many output blocks. Send it on change.
            title = self.titles[-1]
            line = (self.count, title if title != self.emitted_title else None, ''.join(self.pending))
            self.emitted_title = title
            print(json.dumps(line, ensure_ascii=False))
        self.length = 0
        self.pending.clear()

    def finish_section(self):
        self.send()
        if self.nonempty:
            self.count += 1
        self.nonempty = False

    def start(self, tag, attrs):
        self.depth += 1
        if self.depth == 1 and tag != 'FictionBook':
            raise ValueError()
        if self.depth == 2 and tag == 'body' and not self.seen:
            self.seen = True
            self.active = self.mode != 'check' and attrs.get('name', '').lower() not in ('notes', 'comments')
        elif self.active and not self.skip:
            if tag not in ALLOWED:
                self.skip = self.depth
            elif tag == 'section':
                self.finish_section()
                self.titles.append(self.titles[-1])
            elif tag == 'title':
                self.heading = []

    def end(self, tag):
        if self.skip:
            if self.depth == self.skip:
                self.skip = 0
        elif self.active:
            if self.depth == 2:
                self.finish_section()
                self.active = False
            elif tag == 'section':
                self.finish_section()
                self.titles.pop()
            elif tag == 'title':
                title = ' '.join(''.join(self.heading or ()).split())
                if title:
                    self.titles[-1] = title
                self.heading = None
            elif tag in BREAKS:
                self.text('\n')
        self.depth -= 1

    def text(self, value):
        if not self.active or self.skip:
            return
        if self.heading is not None:
            if self.mode == 'emit':
                self.heading.append(value)
            return
        if not self.nonempty:
            value = value.lstrip()
            if not value:
                return
            self.nonempty = True
        if self.mode == 'emit':
            self.pending.append(value)
            self.length += len(value)
            if self.length >= BLOCK:
                self.send()

    def parse(self, parts):
        parser = expat.ParserCreate()
        parser.StartElementHandler = self.start
        parser.EndElementHandler = self.end
        parser.CharacterDataHandler = self.text
        # Never fetch external entities. Internal references and CDATA are
        # expanded by Expat, with its built-in amplification protection.
        parser.ExternalEntityRefHandler = lambda *_: 0
        def missing(*_):
            raise ValueError()
        parser.SkippedEntityHandler = missing
        for part in decode(iter(parts)):
            parser.Parse(part, False)
        parser.Parse(b'', True)
        if not self.seen:
            raise ValueError()
        return self.count


def main():
    mode, path, *bounds = sys.argv[1:]
    args = list(map(int, bounds))
    with open(path, 'rb') as stream:
        if mode == 'check':
            Document('check').parse(chunks(stream, *args))
            return
        # Do not publish even one passage before checking the closing XML
        # and ZIP trailer. The count also fixes every section's denominator.
        count = Document('count').parse(chunks(stream, *args))
        print(count)
        if count and Document('emit').parse(chunks(stream, *args)) != count:
            raise ValueError()


if __name__ == '__main__':
    try:
        main()
    except (ValueError, LookupError, expat.ExpatError, zlib.error):
        sys.exit(3)
    except OSError:
        sys.exit(4)
