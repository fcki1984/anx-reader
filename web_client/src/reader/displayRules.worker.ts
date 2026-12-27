import { replaceNodes } from './replaceNodes';
self.onmessage = ({ data }) => {
  try {
    self.postMessage(replaceNodes(data.input, data.rules));
  } catch {
    self.postMessage(null);
  }
};
