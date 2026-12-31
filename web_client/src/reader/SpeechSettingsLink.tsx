import { stopSelectionSpeech } from './speechSession';
import { Link, useInRouterContext, useLocation } from 'react-router-dom';

const to = '/settings?section=narration';

export function SpeechSettingsLink() {
  return useInRouterContext()
    ? <SpeechDestination />
    : <a className="underline" href={to} onClick={stopSelectionSpeech}>朗读设置</a>;
}

function SpeechDestination() {
  const source = useLocation();
  return <Link className="underline" to={to} onClick={stopSelectionSpeech}
    state={{ chatReturn: source.key, settingsChild: true, parentTitle: '阅读' }}>朗读设置</Link>;
}
