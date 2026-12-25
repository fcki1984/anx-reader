import React, { useState } from 'react';
import { BookOpen, Eye, EyeOff, Lock } from 'lucide-react';
import { ApiError, api } from '../api/client';

interface LoginPageProps {
  onLoggedIn: () => void;
}

export function LoginPage({ onLoggedIn }: LoginPageProps) {
  const [password, setPassword] = useState('');
  const [showPwd, setShowPwd] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!password || submitting) return;
    setError(null);
    setSubmitting(true);
    try {
      await api.login(password);
      onLoggedIn();
    } catch (err) {
      if (err instanceof ApiError) {
        if (err.status === 429) {
          setError('尝试次数过多，请稍后再试。');
        } else if (err.status === 503) {
          setError('服务端尚未初始化主密码，请在 VPS 执行 init-auth。');
        } else if (err.status === 401) {
          setError('密码不正确，请检查后重试。');
        } else {
          setError(`登录失败（HTTP ${err.status}）：${err.message}`);
        }
      } else {
        setError('无法连接到云端服务，请检查网络。');
      }
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="anx-surface flex min-h-screen items-center justify-center p-6">
      <form
        onSubmit={handleSubmit}
        className="anx-panel w-full max-w-sm p-7 shadow-sm"
      >
        <div className="mb-6 flex flex-col items-center text-center">
          <div
            className="mb-3 flex h-14 w-14 items-center justify-center rounded-2xl"
            style={{
              backgroundColor: 'var(--anx-primary-container)',
              color: 'var(--anx-primary)',
            }}
          >
            <BookOpen size={28} />
          </div>
          <h1 className="font-semibold text-[22px]">Anx Reader Cloud</h1>
          <p
            className="mt-1 text-[13px]"
            style={{ color: 'var(--anx-on-surface-variant)' }}
          >
            登录个人自托管云端书库，随时跨端续读
          </p>
        </div>

        <label className="mb-1.5 block font-medium text-[13px]">主密码</label>
        <div
          className="flex items-center rounded-xl border px-3"
          style={{
            borderColor: 'var(--anx-outline-variant)',
            backgroundColor: 'var(--anx-surface)',
          }}
        >
          <Lock size={16} style={{ color: 'var(--anx-on-surface-variant)' }} />
          <input
            type={showPwd ? 'text' : 'password'}
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            placeholder="请输入主密码"
            autoFocus
            className="h-11 flex-1 bg-transparent px-2.5 text-[14px] outline-none"
          />
          <button
            type="button"
            onClick={() => setShowPwd((v) => !v)}
            className="p-1 opacity-70 hover:opacity-100"
            aria-label={showPwd ? '隐藏密码' : '显示密码'}
          >
            {showPwd ? <EyeOff size={16} /> : <Eye size={16} />}
          </button>
        </div>

        {error && (
          <div className="mt-3 rounded-xl bg-red-500/10 px-3 py-2 text-[13px] text-red-600 dark:text-red-400">
            {error}
          </div>
        )}

        <button
          type="submit"
          disabled={!password || submitting}
          className="mt-5 h-11 w-full rounded-xl font-medium text-[15px] transition-opacity disabled:opacity-45"
          style={{
            backgroundColor: 'var(--anx-primary)',
            color: 'var(--anx-on-primary)',
          }}
        >
          {submitting ? '正在登录…' : '进入书库'}
        </button>
      </form>
    </div>
  );
}
