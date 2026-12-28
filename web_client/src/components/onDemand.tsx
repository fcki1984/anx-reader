import { useEffect, useState, type ComponentType } from 'react';

type LoadExit = { label: string; leave: () => void };

// Keep failures local. React.lazy remembers a rejected import, which would
// otherwise require reloading the page (and losing unsent work) to try again.
export function onDemand<P extends object>(load: () => Promise<ComponentType<P>>, name: string) {
  let ready: ComponentType<P> | undefined;
  let pending: Promise<ComponentType<P>> | undefined;

  function getView() {
    pending ??= load()
      .then((view) => (ready = view))
      .catch((error) => {
        pending = undefined;
        throw error;
      });
    return pending;
  }

  return function OnDemand({ loadExit, ...props }: P & { loadExit?: LoadExit }) {
    const [View, setView] = useState(() => ready);
    const [failed, setFailed] = useState(false);
    useEffect(() => {
      if (View || failed) return;
      let active = true;
      getView().then(
        (component) => {
          if (active) setView(() => component);
        },
        () => {
          if (active) setFailed(true);
        },
      );
      return () => {
        active = false;
      };
    }, [View, failed]);

    if (View) return <View {...(props as P)} />;
    return (
      <div
        className={'anx-surface grid place-content-center gap-3 p-4 text-center ' +
          (loadExit ? 'fixed inset-0 z-50' : 'h-full')}
      >
        <p role={failed ? 'alert' : 'status'}>
          {failed ? name + '加载失败，请检查网络后重试。' : '正在加载' + name + '…'}
        </p>
        {failed && (
          <button
            type="button"
            className="rounded-xl bg-[var(--anx-primary-container)] p-3 text-[var(--anx-on-primary-container)]"
            onClick={() => setFailed(false)}
          >
            重试
          </button>
        )}
        {loadExit && (
          <button type="button" className="rounded-xl p-3 text-[var(--anx-primary)]" onClick={loadExit.leave}>
            {loadExit.label}
          </button>
        )}
      </div>
    );
  };
}
