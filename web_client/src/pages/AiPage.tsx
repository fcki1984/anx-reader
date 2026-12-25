import React from 'react';
import { Sparkles } from 'lucide-react';

export function AiPage() {
  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="px-5 pb-3 pt-4">
        <h1 className="font-semibold text-[24px]">AI 伴读</h1>
      </header>
      <div className="flex flex-1 items-center justify-center p-6">
        <div className="anx-panel max-w-md p-8 text-center">
          <div
            className="mx-auto mb-3 flex h-12 w-12 items-center justify-center rounded-2xl"
            style={{
              backgroundColor: 'var(--anx-primary-container)',
              color: 'var(--anx-primary)',
            }}
          >
            <Sparkles size={24} />
          </div>
          <h2 className="font-semibold text-[18px]">云端 AI 伴读工作台（M4 里程碑）</h2>
          <p
            className="mt-2 text-[13.5px] leading-relaxed"
            style={{ color: 'var(--anx-on-surface-variant)' }}
          >
            云端主库已建好 <code>ai_sessions</code> 与 <code>reading_data_items</code> 表，导入工具也会完整保留你现有设备的历史对话与书籍记忆。完整流式问书、已读范围检索、可点击引文回跳与服务端密钥代理将在 M4 接入。
          </p>
        </div>
      </div>
    </div>
  );
}
