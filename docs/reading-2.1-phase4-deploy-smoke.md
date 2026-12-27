# 云库网页端 15 项回环检查

## 问题界定

[旧版计划的浏览器验收](reading-2.1-plan.md#automated-tests)要求接入 Dart 服务端、导入样本、打开网页并检查真实读写。[原验收入口](../deploy/cloud/e2e_smoke.py)启动前会执行 AOT 编译并要求已经存在网页产物。现在将开发回归与产物复验分开，两个模式复用同一套浏览器断言。脚本本身不编译、不安装依赖。

## 运行

在仓库根目录运行。需要 Python 3、Node、可用的 Playwright Core 和 Chromium。开发模式还需要已准备依赖的 Dart 服务端、Vite 和仓库的 Foliate 源码。沿用网页专项的 `PLAYWRIGHT` 和 `CHROME`，可用 `E2E_SCREENSHOT_DIR` 指定截图目录。

```sh
export PLAYWRIGHT=/path/to/node_modules/playwright-core/index.mjs
export CHROME=/path/to/chromium
export E2E_SCREENSHOT_DIR=/tmp/cloud-smoke
python3 -u deploy/cloud/e2e_smoke.py --dev
```

默认使用随机回环端口，可追加 `--origin http://127.0.0.1:39582` 指定空闲端口。脚本另起临时书库，忽略外部 `ANX_*` 配置。浏览器只允许访问本次站点。指定的地址已被占用时直接退出。每轮生成随机密码、三本样书及回环模型、翻译和静音朗读服务，结束时关闭服务并清理临时库。

编译获准并取得产物后，用同一套检查复验。此时由已有的服务端直接托管网页和 Foliate，缺少文件就退出。

```sh
python3 -u deploy/cloud/e2e_smoke.py --binary /path/to/anx_cloud_server \
  --web-dir /path/to/web --foliate-dir /path/to/foliate-js
```

## 对照与范围

| 阶段 | 旧假设与现役检查 |
| --- | --- |
| 1–2 | 原设备请求只携带令牌。现在随登录返回的书库和代次发送，另用网页登录。检查 390 和 1280 像素下五项导航的方向、三本样书和漫画封面。 |
| 3–6 | 在 Foliate 中核对真实正文、翻页保存及刷新后的完整 CFI。切换章节和纸色后以保存的章节锚点和实际正文为准，面板改变可见范围时其末端可能变化。检查模拟手机推送到提示不超过一秒，跳转、撤销、冲突版本选择和服务端回读，再查靛蓝色值、设备和热备份。 |
| 7–8 | PDF 检查带 Content-Range 的 206、文字层、跨端页码、刷新、手画区域及持久化。漫画在本册设置显式选从右到左，再验裁分、双页、长条、单页与刷新位置，记录分图请求，整册下载必须为零。 |
| 9–11 | 时长已改为分秒输入及计时格式。核对统计周期、热力图、刷新后的 45 分钟和区域筛选，再读回 Markdown、JSON 和含 BOM 的 CSV。离开 PDF 时先回第一页，经笔记预览继续读，验证跳到第二页对应区域。 |
| 12–15 | 密钥不再透露首尾片段。检查脱敏接口、网页与输入值。全库检索和引文先预览再继续读。核对双语译文、在线朗读的当前句与高亮锚点、书内和全局 AI 的两次 SSE 响应、两个已保存会话、出处与第二章正文。 |

划词、回复和跨端暂停恢复另见 [EPUB 专项](../scripts/cloud_browser_epub.mjs)、[楼中楼与暂存专项](../scripts/cloud_browser_handoff.mjs)、[多次进度推送计时](../scripts/cloud_browser_progress_sse.mjs)。本脚本不会顺带运行这些专项。开发模式结果仅覆盖合成数据和回环服务，不能据此认定正式产物、容器、反向代理、真实实例或终端真机已经验收。
