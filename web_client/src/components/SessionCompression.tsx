import { cloudState } from '../api/cloudState';
import { useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react';
import { createPortal } from 'react-dom';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { Minimize2, X } from 'lucide-react';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import {
  cancelSessionCompression,
  compressionOptions,
  compressionPaused,
  compressionStatus,
  compressionVersion,
  preparedSummary,
  resetSessionCompression,
  watchCompression,
  type CompressionDecision,
  type CompressionModel,
} from '../api/compaction';
import { canCompress, compressionRoute, compressionSize, firstRequestInput } from '../api/compactionView';
import {
  branchSummary,
  clearBranchSummary,
  compressBranch,
  summaryBoundary,
  visibleMessages,
} from '../api/context';
import type { AiChatMessage, AiSession } from '../api/types';
import { CompressionGuide, RecalledTurns } from './CompressionSettings';
import { CompressionFacts, manualCompressionNotice } from './CompressionFacts';

function CompressionReport({
  report,
  messages,
  jump,
}: Pick<ReturnType<typeof compressionStatus>, 'report'> & {
  messages: AiChatMessage[];
  jump?: (id: string) => void;
}) {
  if (!report) return null;
  const { reason, applied } = report;
  const when = reason === 'cold' ? '闲置后续聊时' : reason === 'before' ? '提问前' : '回答结束后';
  return (
    <div aria-live="polite">
      <CompressionFacts report={report} messages={messages} jump={jump} expanded />
      {!report.decisions?.length && (
        <>
          {applied && <p>本轮已使用{applied === 'cold' ? '闲置后续聊时' : '提问前'}生成的摘要。</p>}
          {report.failed ? (
            <p>{when}未能完成压缩，原文和此前的摘要仍保留。</p>
          ) : (
            reason && reason !== applied && report.checkpoint && <p>{when}已生成自动摘要。</p>
          )}
          {report.partial && (report.checkpoint || applied) && (
            <p>本次仅压缩了部分早期对话，其余内容仍保留原文。</p>
          )}
        </>
      )}
    </div>
  );
}

type Props = {
  session: AiSession;
  tip?: number;
  model: CompressionModel;
  disabled: boolean;
  busy: boolean;
  setBusy: (busy: boolean) => void;
  saved: (session: AiSession, notice: string) => void;
  conflict: () => void;
  jump?: (id: string) => void;
};

export function SessionCompression(props: Props) {
  const [open, setOpen] = useState(false);
  const { session, tip, disabled, busy } = props;
  return (
    <>
      <button
        type="button"
        disabled={disabled || busy || session.readOnly}
        onClick={() => setOpen(true)}
        className="flex h-8 items-center justify-self-start gap-1 rounded-xl border px-2.5 text-[12px]"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
        title="查看摘要、暂停自动压缩或重新生成"
      >
        <Minimize2 size={13} />
        压缩上下文
      </button>
      {open &&
        !disabled &&
        createPortal(
          <Panel
            key={JSON.stringify([session.id, tip, session.revision])}
            {...props}
            close={() => setOpen(false)}
          />,
          document.body,
        )}
    </>
  );
}

function Panel({
  session,
  tip,
  model,
  busy,
  setBusy,
  saved,
  conflict,
  close,
  jump,
}: Props & { close: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const working = useRef(false);
  const [error, report] = useState('');
  const [confirmClear, setConfirmClear] = useState(false);
  const client = useQueryClient();
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  useSyncExternalStore(watchCompression, compressionVersion);
  const settings = compressionOptions();
  const enabled = useSceneEnabled('chat');
  const route = compressionRoute(services.data, model, settings);
  const messages = visibleMessages(session.messages, tip ?? session.activeTip);
  const summary = branchSummary(session, messages);
  const boundary = summaryBoundary(messages, summary);
  const covered = messages.slice(0, boundary + 1).filter((m) => m.role === 'user');
  const checkpoint = preparedSummary(session, tip);
  const paused = compressionPaused(session.id);
  const status = compressionStatus(session, tip);
  const previous = firstRequestInput(messages.at(-1)?.usage);
  const goTo =
    jump &&
    ((id: string) => {
      if (busy) return;
      close();
      jump(id);
    });
  const originalSize = compressionSize(messages);
  const currentSize = boundary < 0 ? originalSize : compressionSize(messages, summary);
  const allow =
    !busy &&
    (enabled || !!settings.route || route.followDefault) &&
    !status.automatic &&
    !!route.model &&
    !services.isFetching &&
    !services.isError &&
    services.data?.revision != null;
  useLayoutEffect(() => {
    const element = dialog.current!;
    element.showModal();
    return () => {
      element.close();
      if (working.current) {
        working.current = false;
        cancelSessionCompression(session.id);
        setBusy(false);
      }
    };
  }, [session.id, setBusy]);

  async function run(action: 'clear' | 'compress' | 'rebuild') {
    if (working.current || (action !== 'clear' && !allow)) return;
    if (action !== 'clear' && JSON.stringify(settings) !== JSON.stringify(compressionOptions())) {
      report('压缩设置已在别处更新，请核对后继续。');
      return;
    }
    const scope = libraryStorageKey('chat');
    working.current = true;
    setBusy(true);
    report('');
    try {
      const result:
        | (Awaited<ReturnType<typeof api.upsertAiSession>> & { decision?: CompressionDecision })
        | undefined =
        action === 'clear'
          ? await clearBranchSummary(session, tip)
          : await compressBranch(session, tip, {
              providerId: model.providerId,
              model: model.model,
              configRevision: services.data?.revision,
              followDefault: route.followDefault,
              rebuild: action === 'rebuild',
            });
      if (libraryStorageKey('chat') !== scope) return;
      if (result) {
        client.setQueriesData<{ sessions: AiSession[] }>(
          { queryKey: ['aiSessions'] },
          (old) =>
            old && {
              ...old,
              sessions: old.sessions.map((s) =>
                s.id === session.id && s.revision === session.revision ? result.session : s,
              ),
            },
        );
        void client.invalidateQueries({ queryKey: ['aiSessions'] });
      }
      if (!working.current) return;
      const change = manualCompressionNotice(result?.decision);
      saved(
        result?.session ?? session,
        action === 'clear'
          ? '已清除摘要并丢弃未使用的自动摘要，历史原文已保留。'
          : '已压缩当前分支的对话，历史原文已保留。' + change,
      );
      close();
    } catch (e) {
      if (!working.current) return;
      if (e instanceof ApiError && e.code === 'conversation_changed') {
        void client.invalidateQueries({ queryKey: ['servicesConfig'] });
        void client.invalidateQueries({ queryKey: ['aiSessions'] });
        conflict();
        close();
      } else if (e instanceof DOMException && e.name === 'AbortError') {
        report('已停止压缩，原文和此前的摘要仍保留。');
      } else report(e instanceof Error ? e.message : '压缩未完成，原文已保留。');
    } finally {
      if (working.current) {
        working.current = false;
        setBusy(false);
      }
    }
  }

  return (
    <dialog
      ref={dialog}
      className="anx-panel m-auto max-h-[90dvh] w-[min(94vw,540px)] space-y-3 overflow-auto p-4 text-sm leading-relaxed [overflow-wrap:anywhere] backdrop:bg-black/40"
      aria-label="会话压缩"
      onCancel={(e) => {
        e.preventDefault();
        if (!busy) close();
      }}
    >
      <div className="flex items-center justify-between gap-2">
        <h2 className="text-lg font-semibold">会话压缩</h2>
        <button type="button" aria-label="关闭会话压缩" className="p-2" onClick={close} disabled={busy}>
          <X size={18} />
        </button>
      </div>
      <div>
        <p>
          压缩模型 ·{' '}
          {services.isFetching
            ? '正在核对…'
            : services.isError
              ? '读取失败'
              : (route.model ?? '不可用，请核对模型和地址')}
        </p>
        <p>会话预算 · {route.budget ? route.budget + ' tokens' : '未配置对话模型'}</p>
        {!enabled && (
          <p role="status">
            {sceneOff('chat')} 自动压缩已暂停。{!settings.route && '压缩模型跟随对话，手动压缩也已暂停。'}
          </p>
        )}
        <p>
          当前分支{boundary >= 0 && <>原文约 {originalSize} tokens，采用摘要后</>}文本约 {currentSize} tokens
          {previous ? '，上轮首次请求输入 ' + previous + ' tokens' : ''}
        </p>
        {checkpoint && <p>若采用待用摘要，分支文本约 {compressionSize(messages, checkpoint)} tokens。</p>}
        <p className="text-xs">文本估算不含工具、个人记忆和输出预留，完整请求以实际用量为准。</p>
        <p>
          常规触发占用 {settings.trigger}%，压缩后目标 {settings.release}%。
          {settings.recent ? <>尽量保留最近 {settings.recent} 轮。</> : '可压缩全部已完成的问答。'}
        </p>
      </div>
      <div className="rounded-xl border p-3">
        <p role="status">
          {status.automatic
            ? '后台正在压缩…'
            : paused
              ? '本会话已暂停自动压缩'
              : settings.enabled
                ? '已启用自动压缩'
                : '本书库未开启自动压缩'}
        </p>
        <CompressionReport report={status.report} messages={messages} jump={goTo} />
        {!status.report && (
          <CompressionFacts
            report={messages.at(-1)?.usage?.compaction}
            messages={messages}
            jump={goTo}
            expanded
          />
        )}
        <details className="my-1">
          <summary className="cursor-pointer">何时自动压缩</summary>
          <CompressionGuide settings={settings} />
        </details>
        <label className="my-1 flex items-center gap-2">
          <input
            type="checkbox"
            checked={paused}
            disabled={busy}
            onChange={async (e) => {
              report('');
              try {
                resetSessionCompression(session.id, e.target.checked);
                await cloudState.flush();
              } catch {
                report('未能将暂停状态保存到云库。');
              }
            }}
          />
          暂停本会话自动压缩
        </label>
        <p className="text-xs">暂停对当前云库的此会话生效，丢弃未使用的自动摘要。已保存的摘要仍会使用。</p>
      </div>
      <RecalledTurns sessionId={session.id} messages={messages} jump={goTo} />
      {boundary >= 0 ? (
        <section>
          <h3 className="font-semibold">已保存的摘要 · 覆盖前 {covered.length} 轮</h3>
          <p className="max-h-48 select-text overflow-auto whitespace-pre-wrap">{summary?.text}</p>
          {goTo && covered.length > 0 && (
            <div className="flex flex-wrap gap-3 text-[var(--anx-primary)]">
              <button type="button" className="min-h-9" disabled={busy} onClick={() => goTo(covered[0].id)}>
                查看第一轮原问题
              </button>
              <button
                type="button"
                className="min-h-9"
                disabled={busy}
                onClick={() => goTo(messages[boundary].id)}
              >
                查看摘要覆盖的最后一答
              </button>
            </div>
          )}
        </section>
      ) : (
        <p>
          {session.contextSummary || session.contextSummaries?.length
            ? '已有摘要不适用于当前分支，本次不会使用。'
            : '当前分支尚未保存摘要。'}
        </p>
      )}
      {checkpoint && (
        <section>
          <h3 className="font-semibold">自动摘要 · 待下一问采用</h3>
          <p className="max-h-48 select-text overflow-auto whitespace-pre-wrap">{checkpoint.text}</p>
          {goTo && (
            <button
              type="button"
              className="min-h-9 text-[var(--anx-primary)]"
              disabled={busy}
              onClick={() => goTo(checkpoint.throughId)}
            >
              查看待用摘要覆盖的最后一答
            </button>
          )}
        </section>
      )}
      {(boundary >= 0 || checkpoint || status.automatic || (settings.enabled && !paused)) &&
        (confirmClear ? (
          <div className="space-y-2 rounded-xl border p-3">
            <p>
              清除当前分支使用的摘要，并丢弃云库中此会话未使用的自动摘要。共用这份摘要的分支也会受影响。
              下次将从历史原文重新组装，仍受模型窗口限制。
            </p>
            <button
              type="button"
              disabled={busy}
              className="mr-4 font-semibold"
              onClick={() => void run('clear')}
            >
              确认清除
            </button>
            <button type="button" disabled={busy} onClick={() => setConfirmClear(false)}>
              取消
            </button>
          </div>
        ) : (
          <button
            type="button"
            className="rounded-lg border px-3 py-1.5"
            disabled={busy}
            onClick={() => setConfirmClear(true)}
          >
            {boundary >= 0 || checkpoint ? '清除摘要' : '丢弃待保存结果'}
          </button>
        ))}
      <p>
        手动压缩会调用以上模型，可能产生费用。全部问答仍可查看，重新生成时只用当前分支原文。
        {settings.recent > 0 && '有多轮可压缩时，保留最近一轮。'}
      </p>
      {!canCompress(messages) && <p>没有可压缩的完整问答。</p>}
      {error && <p role="alert">{error}</p>}
      {busy ? (
        <p role="status">
          正在处理…
          {status.manual && (
            <button type="button" className="px-3" onClick={() => cancelSessionCompression(session.id)}>
              停止压缩
            </button>
          )}
        </p>
      ) : (
        <div className="flex flex-wrap justify-end gap-2">
          <button type="button" className="rounded-lg px-3 py-2" onClick={close}>
            关闭
          </button>
          {(boundary >= 0 || checkpoint) && (
            <button
              type="button"
              disabled={!allow || !canCompress(messages)}
              className="rounded-lg border px-3 py-2 disabled:opacity-50"
              onClick={() => void run('rebuild')}
            >
              从原文重新生成
            </button>
          )}
          {canCompress(messages.slice(boundary + 1)) && (
            <button
              type="button"
              disabled={!allow}
              className="rounded-lg bg-[var(--anx-primary)] px-3 py-2 text-[var(--anx-on-primary)] disabled:opacity-50"
              onClick={() => void run('compress')}
            >
              {boundary >= 0 ? '继续压缩' : '立即压缩'}
            </button>
          )}
        </div>
      )}
    </dialog>
  );
}
