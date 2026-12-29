import { Link, useInRouterContext, useLocation } from 'react-router-dom';
import type { AiItem } from './SettingsDirectory';

type Props = { item: AiItem; children?: React.ReactNode };

// Only the key is needed to keep the current reader mounted. No quote,
// attachment, conversation or temporary permission is put into history.
export function ChatSettingsLink({ item, children = '去设置' }: Props) {
  const to = '/settings?section=ai&item=' + item;
  return useInRouterContext() ? (
    <SettingsDestination to={to}>{children}</SettingsDestination>
  ) : (
    <a className="underline" href={to}>
      {children}
    </a>
  );
}

function SettingsDestination({ to, children }: { to: string; children: React.ReactNode }) {
  const source = useLocation();
  return (
    <Link
      className="underline"
      to={to}
      state={{ chatReturn: source.key, settingsChild: true, parentTitle: '对话' }}
      onClick={(event) => event.currentTarget.closest('details.anx-chat-menu')?.removeAttribute('open')}
    >
      {children}
    </Link>
  );
}
