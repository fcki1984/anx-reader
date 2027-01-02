import { useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { CircleHelp, X } from 'lucide-react';
import { api } from '../api/client';

const topics = [
  [
    '在其他设备接着读',
    '用 Android 或 Windows 初次打开时，书籍保存在本机。在同步设置登录并切换到同一云库后，可在网页接着读。本机库保持独立，想带入云库的书需要主动复制。',
  ],
  [
    '找书和查看出处',
    '在书架输入书名或作者可立即筛选。点「在全库查找」、带词回车或按 Ctrl / ⌘ + K 可继续查正文、笔记和对话。点出处可先预览，选择继续阅读才会改变位置。书籍显示缺少原件时，重新导入内容相同的文件可补齐。',
  ],
  [
    '大文件、暂停和继续上传',
    '使用 HTTPS 或本机地址时，1 MB 起的书籍和漫画会先核对内容，再并发分块上传。关闭浏览器后传输停止。换浏览器登录同一云库，可核对 24 小时内已收的分块，重新选择原文件后只上传缺少的部分。书架的更多菜单可查云端导入结果。整库备份保留已入库的书和原件。恢复备份后，未完成的上传需要重新开始。',
  ],
  [
    '让 AI 整理书柜',
    '在书架外打开「AI 会话」，启用「查看书架」和「整理书架」。例如，可以说“建一个备考书柜，在里面建申论和行测两个文件夹，把申论教材放进申论文件夹”。先核对修改明细，再确认应用。柜内归类不影响普通文件夹和其他书柜。书内会话可以整理正在读的这本书。',
  ],
  [
    '翻页与连续朗读',
    '电脑默认点击页面左右边缘翻页，在正文上可选字和复制。使用 OpenAI 兼容朗读时，网页会在播放期间提前请求下一句。若不希望提前请求，可将朗读缓存设为 0。',
  ],
  [
    '断网后怎样继续',
    '网页需要连接云书库。断网时会暂停阅读、计时和编辑。请保留当前页面，重新连接后读取云端最新内容，再核对并补记断线前的阅读时长和进度。若别处也翻过页，可在同步详情中选择位置。其他未确认的修改请逐项核对。',
  ],
  [
    '授权与隐私',
    '书库只对登录的设备开放。共享电脑请退出登录，也可在「设置 → 同步 → 管理同步设备」撤销访问。已保存的文字草稿可在其他浏览器继续编辑。尚未发送的临时选图只在当前页。服务密钥在服务器加密保存。',
  ],
  [
    '数据何时离开书库',
    '本机查找和打开书不会调用 AI。启用远程翻译、朗读、OCR 或 AI 后，处理所需的文字或图片会发给所选服务。网页搜索会将所选文字发给指定搜索引擎。',
  ],
  ['备份与恢复', '「设置 → 存储」里的备份只包含数据库。迁移服务器前请备份完整云库和服务密钥，并在新位置验证恢复。'],
] as const;

export function ReaderHelp({ logo = false }: { logo?: boolean }) {
  const ref = useRef<HTMLDialogElement>(null);
  const [open, setOpen] = useState(false);
  const health = useQuery({
    queryKey: ['server', 'health'],
    queryFn: api.health,
    enabled: open,
    retry: false,
  });
  return (
    <>
      <button
        type="button"
        className={logo ? 'anx-logo cursor-pointer' : 'inline-flex items-center justify-center'}
        aria-label="帮助与关于"
        title="帮助与关于"
        onClick={() => {
          ref.current?.showModal();
          setOpen(true);
        }}
      >
        {!logo && <CircleHelp className="text-[var(--anx-on-surface-variant)]" size={19} />}
      </button>
      <dialog
        ref={ref}
        aria-label="帮助与关于"
        onClose={() => setOpen(false)}
        className="anx-panel m-auto max-h-[85dvh] w-[calc(100%-24px)] max-w-lg overflow-auto p-0 text-[var(--anx-on-surface)] shadow-lg backdrop:bg-black/40"
      >
        {open && (
          <>
            <div className="sticky top-0 z-10 flex items-center justify-between bg-[var(--anx-surface-container)] p-4">
              <div>
                <h2 className="text-xl font-semibold">Anx Reader</h2>
                <p className="mt-1 text-sm text-[var(--anx-on-surface-variant)]">
                  网页版
                  {health.data
                    ? ' · 云库 ' + health.data.version
                    : health.isError
                      ? ' · 暂时无法确认云端版本'
                      : ''}
                </p>
              </div>
              <button
                type="button"
                className="flex h-12 w-12 items-center justify-center"
                aria-label="关闭帮助"
                onClick={() => ref.current?.close()}
              >
                <X size={20} />
              </button>
            </div>
            <div className="px-4 pb-4">
              {topics.map(([title, text], i) => (
                <details key={title} open={i === 0} className="border-t border-[var(--anx-outline-variant)]">
                  <summary className="cursor-pointer py-3.5 text-[15px] font-medium">{title}</summary>
                  <p className="mb-4 text-[15px] leading-7 text-[var(--anx-on-surface-variant)]">{text}</p>
                </details>
              ))}
            </div>
          </>
        )}
      </dialog>
    </>
  );
}
