import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { expect, it } from 'vitest';
import { methods } from '../components/SkillChoices';
import { lookupTools, otherTools, proposalTools } from '../components/ToolPermissions';
import { engineNames } from '../reader/pdfOcrEngines';

it('covers every reviewed capability, including separate read and write permissions', () => {
  const catalog = JSON.parse(readFileSync(resolve('../scripts/fixtures/reading_capabilities.json'), 'utf8'));
  const tools = [...lookupTools, ...otherTools, ...proposalTools].map(([id]) => id);
  expect(tools.sort()).toEqual(Object.values(catalog.tools).flat().sort());
  expect(methods.map(([id]) => id).sort()).toEqual(catalog.skills.sort());
  // The client's "local" means RapidOCR. On the server "local" is Tesseract.
  expect([...engineNames].sort()).toEqual([...Object.values(catalog.ocr), ...catalog.additionalWebOcr].sort());
});
