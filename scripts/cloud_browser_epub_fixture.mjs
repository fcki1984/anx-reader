import { execFileSync } from 'node:child_process';

export function makeEpub(prefix = 'Line',cover = '',title = 'Progress', { lastLines = 600, appendix = false } = {}) {
  return execFileSync('python3', [
    '-c',
    `
import zipfile,io,sys
from xml.sax.saxutils import escape
buf=io.BytesIO()
with zipfile.ZipFile(buf,'w',compression=zipfile.ZIP_DEFLATED) as z:
 z.writestr('mimetype','application/epub+zip')
 z.writestr('META-INF/container.xml','<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
 extra = sys.argv[5] == 'true'
 manifest = '<item id="c" href="c.xhtml" media-type="application/xhtml+xml"/>' if extra else ''
 spine = '<itemref idref="c" linear="no"/>' if extra else ''
 z.writestr('content.opf','<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>'+escape(sys.argv[3])+'</dc:title><dc:identifier id="id">demo</dc:identifier><dc:language>en</dc:language></metadata><manifest><item id="nav" properties="nav" href="toc.xhtml" media-type="application/xhtml+xml"/><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>'+('<item id="color" href="square.svg" media-type="image/svg+xml"/>' if sys.argv[2] else '')+''+manifest+'</manifest><spine><itemref idref="a"/><itemref idref="b"/>'+spine+'</spine></package>')
 start='<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Test</title></head><body>'
 end='</body></html>'
 z.writestr('toc.xhtml',start+'<nav epub:type="toc"><ol><li><a href="a.xhtml">First</a></li><li><a href="b.xhtml">Second</a></li></ol></nav>'+end)
 if sys.argv[2]: z.writestr('square.svg','<svg xmlns="http://www.w3.org/2000/svg" width="240" height="320"><rect width="100%" height="100%" fill="#197051"/></svg>')
 for name in (['a','b','c'] if extra else ['a','b']):
  if name=='a' and sys.argv[2]:
   z.writestr('a.xhtml', start+sys.argv[2]+end)
   continue
  text=" ".join(sys.argv[1]+" %04d. The crossing was quiet, the waves were low."%i for i in range(int(sys.argv[4]) if name=="b" else 600))
  z.writestr(name+'.xhtml',start+'<p>'+name+' '+text+'</p>'+end)
sys.stdout.buffer.write(buf.getvalue())
`,
    prefix, cover, title, String(lastLines), String(appendix),
  ]);
}

export const epub = makeEpub();
