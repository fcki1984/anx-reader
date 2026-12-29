import React from 'react';
import ReactDOM from 'react-dom/client';
import { App } from './App';
import './index.css';

function Entry() {
  React.useLayoutEffect(() => {
    window.dispatchEvent(new Event('anx:mounted'));
  }, []);
  return <App />;
}

// A failed stylesheet can still be followed by a successful module load.
// In that case keep the independent recovery screen instead of a broken UI.
if (document.documentElement.dataset.boot !== 'failed') {
  ReactDOM.createRoot(document.getElementById('root')!).render(
    <React.StrictMode>
      <Entry />
    </React.StrictMode>,
  );
}
