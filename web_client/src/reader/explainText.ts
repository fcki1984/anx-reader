import { api } from '../api/client';

// A temporary selection never creates history or enters the translation cache.
export async function explainText(text: string, bookKey: string, context?: string): Promise<string> {
  const result = await api.explainSelection(text, bookKey, context);
  return result.explanation;
}
