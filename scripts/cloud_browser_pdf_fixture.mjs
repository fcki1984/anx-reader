export function makePdf({ twoSpreads = false, colorSamples = false, selectionSamples = false } = {}) {
  const page = (content, extra = '') =>
    `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 480 740] /Contents ${content} 0 R /Resources << /Font << /F1 7 0 R >> >> ${extra} >>`;
  const stream = (text) => `<< /Length ${text.length} >>\nstream\n${text}\nendstream`;
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R /Outlines 8 0 R >>',
    twoSpreads
      ? '<< /Type /Pages /Count 4 /Kids [3 0 R 4 0 R 13 0 R 14 0 R] >>'
      : '<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] >>',
    page(5, '/Annots [11 0 R 12 0 R]'),
    page(6),
    stream((colorSamples ? '0 g 200 330 80 80 re f 1 0 0 rg 200 210 80 80 re f 0 g ' : '') +
      'BT /F1 16 Tf 40 690 Td (Internal destination) Tj 0 -60 Td (External site) Tj ET'),
    stream('BT /F1 16 Tf 40 680 Td (first needle near top) Tj ' +
      (selectionSamples ? '0 -50 Td (Shore breeze. Calm sea.) Tj 0 -18 Td (Still calm.) Tj 0 -532 Td ' : '0 -600 Td ') +
      '(second needle near bottom) Tj ET'),
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Type /Outlines /First 9 0 R /Last 10 0 R /Count 2 >>',
    '<< /Title (First) /Parent 8 0 R /Next 10 0 R /Dest [3 0 R /Fit] >>',
    '<< /Title (Second) /Parent 8 0 R /Prev 9 0 R /Dest [4 0 R /Fit] >>',
    '<< /Type /Annot /Subtype /Link /Rect [35 680 230 710] /Dest [4 0 R /Fit] >>',
    '<< /Type /Annot /Subtype /Link /Rect [35 620 230 650] /A << /Type /Action /S /URI /URI (https://example.invalid/confirm) >> >>',
    ...(twoSpreads ? [page(5), page(6)] : []),
  ];
  let pdf = '%PDF-1.6\n';
  const lines = ['0000000000 65535 f '];
  for (const [i, body] of objects.entries()) {
    lines.push(String(pdf.length).padStart(10, '0') + ' 00000 n ');
    pdf += `${i + 1} 0 obj\n${body}\nendobj\n`;
  }
  return Buffer.from(pdf + `xref\n0 ${lines.length}\n${lines.join('\n')}\ntrailer\n<< /Root 1 0 R /Size ${lines.length} >>\nstartxref\n${pdf.length}\n%%EOF\n`);
}
