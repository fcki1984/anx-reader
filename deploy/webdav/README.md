# 给 Anx Reader 自托管 WebDAV

适合一个人用手机和电脑同步同一套书库。已有可用的第三方 WebDAV 可以继续用。这里仅提供存储服务，网页阅读端留到 2.1.x。服务只绑定宿主机的 `127.0.0.1`，其他设备经 HTTPS 反代访问 `/dav/`。应用会自行创建 `anx/`。

## 启动

在 Linux 宿主机安装 Docker Engine、Docker Compose v2 或更新版、Python 3。复制本目录，在目录里执行以下命令。首次构建需下载 Go 镜像和固定版本的 WebDAV 库，运行镜像只含服务程序和数据目录。

1. 生成随机密码，立即存入密码管理器。下面的命令只显示一次密码，已有 `.auth` 时会停止。摘要文件供容器内的非特权用户读取。请使用生成的高强度密码，目录仅限管理员访问。

   ```sh
   python3 - <<'PY'
   import hashlib, os, secrets
   password = secrets.token_hex(32)
   with open('.auth', 'x') as auth:
       auth.write(hashlib.sha256(('reader:' + password).encode()).hexdigest())
       os.fchmod(auth.fileno(), 0o644)
   print('用户名 reader，密码', password)
   PY
   ```

2. 启动并检查本机入口。默认端口为 8080。如有占用，在本目录的 `.env` 写入例如 `DAV_PORT=18080`，同时调整下面的检查地址和反代端口。

   ```sh
   docker compose -p anx-reader-dav up -d --build
   docker compose -p anx-reader-dav ps
   curl -i -X OPTIONS -u reader http://127.0.0.1:8080/dav/
   ```

   按提示输入密码，预期返回 200 和 `DAV: 1`。未登录应返回 401。排错用 `docker compose -p anx-reader-dav logs --tail 30 webdav`。更换密码时先备份并移走 `.auth`，重新生成，再执行 `docker compose -p anx-reader-dav up -d --force-recreate`，逐台更新凭据。移除同步设备不会撤销已知密码。

3. 在同一台宿主机的 Nginx 上配置域名及受信任的 HTTPS 证书。将 [nginx.conf.example](nginx.conf.example) 的 location 块放进 HTTPS 的 server 块，排在静态文件正则之前。核对端口，执行 `nginx -t`，通过后按自己的部署方式重载。访问入口可限制在 VPN 或受信网络内。反代要保留原始 Host、Authorization、Destination、Depth 和条件请求头，允许 WebDAV 方法，避免缓存、改写 ETag 或剥掉 `/dav/`。示例单文件上限为 2 GiB，按需调整。将来同域的 `/` 可用于网页阅读端，无需放开跨域。

4. 在 Anx Reader 的 WebDAV 设置里填 `https://reader.example.com/dav/`（换成自己的域名）、用户名 `reader` 和密码。测试连接后再同步。手机上的 127.0.0.1 指向手机自身。Basic 认证和书库内容依赖 HTTPS 保护传输。服务端文件为明文，可能包含用户曾授权同步的服务密钥、笔记和会话。限制服务器、卷和备份的访问权限。

## 备份、迁移和回滚

Docker 命名卷 `anx-reader-dav_books` 持久保存 `/storage/dav/`。重启、更新镜像和普通 `docker compose -p anx-reader-dav down` 都保留该卷。始终用同一项目名，禁止对正式库执行 `down -v`。每个卷只运行一个实例，使用支持纳秒时间戳和原子重命名的本地 Linux 文件系统。不要同时挂载给其他写入进程，也不要放入符号链接。

**先冻结写入。** 让各端把待同步内容传到旧服，确认成功后暂停所有设备及其他写入程序，保留各端本地备份。用 `rclone config` 配置两个 WebDAV 远端，名称分别为 `old` 和 `new`，地址均指向容纳 `anx/` 的父目录，新端选 WebDAV 的 other 类型。旧端尽量使用只读账号。新端必须为空，先用 `rclone lsf new:` 确认。若已有资料，请换空实例，避免合并不同书库。

**复制并验收。** 在容量充足的加密磁盘上用 Bash 执行。复制完整的 `anx/`，包括旧数据库、`data/`、`sync_v2/`、隐藏文件和空目录。已在云端的向量缓存及设置文件也在其中，请先确认目标存储可信。此操作不扫描设备本地索引，也不执行数据库升级。以下命令只读取旧端，任一步失败都先停止切换，保留备份并核对错误。

```bash
set -euo pipefail
umask 077
backup=$(mktemp -d ./anx-backup.XXXXXXXX)
rclone copy old:anx "$backup/anx" --create-empty-src-dirs
rclone check old:anx "$backup/anx" --download
rclone copy "$backup/anx" new:anx --create-empty-src-dirs
rclone check "$backup/anx" new:anx --download
rclone lsf old:anx -R --dirs-only | LC_ALL=C sort > "$backup/old.dirs"
rclone lsf new:anx -R --dirs-only | LC_ALL=C sort > "$backup/new.dirs"
diff -u "$backup/old.dirs" "$backup/new.dirs"
```

两次 check 均应为 0 差异，目录对比无输出。不要用 `sync`、`move` 或删除源端。首次只切换一台设备，核对书籍、封面、阅读进度、时长、笔记和设备目录，再接入另一台，验证进度往返。地址变化可能按新账号处理，请逐台检查主设备、同步范围和敏感信息授权。保留旧端和切换前备份。日常备份可将上面前两条 rclone 命令中的 `old` 换为当前服务，每次使用新的备份目录。另行保管部署文件和凭据。

**回滚。** 暂停所有设备。若切换后没有新写入，改回旧地址与凭据，逐台核对后恢复同步。若新端已有写入，先把新端也备份到独立目录，并保存各端本地数据。恢复时将选定的完整备份按上述流程复制到空实例、下载核对并试读。分别保留两份快照，核实并补回切换后新增的记录，再决定统一使用哪一端。直接覆盖旧目录可能丢失另一端的进度。

## 验证与边界

在本目录运行 `python3 smoke.py`，需要 Python 3.10+、本机 Docker Compose 和 rclone。脚本自行创建随机项目名、回环端口、临时凭据和卷，不读取当前目录的正式凭据。它会检查认证、中文路径、PROPFIND、GET、HEAD、同秒同长度覆盖、过期版本、上传中断、MOVE 重试、三轮 12 路竞争创建与覆盖、重启和容器重建，再用合成文件检查整库迁移与备份。结束时只删除测试项目的容器、网络、卷和镜像。如因断电中断，根据脚本打印的随机项目名核对测试资源后清理，切勿套用正式项目名。

在完整源码目录且 Flutter 测试依赖已就绪的情况下，从仓库根目录运行 `python3 deploy/webdav/smoke.py --flutter`。服务检查通过后，脚本清空测试卷里的样例目录，只向测试子进程传递本次随机地址和账号，运行 `216 isolated DAV` 双库用例。它不接受外部服务地址。通过标准为两份独立本地书库完成进度往返、指定和解除设置主设备，Flutter 报告 `All tests passed!`。若 Flutter 编译失败，先修复测试环境或源码，再运行同一条命令，服务侧通过不能替代客户端验收。

服务面向 Anx 的 OPTIONS、GET、HEAD、PROPFIND、MKCOL、PUT、MOVE、DELETE，未提供 LOCK、COPY、PROPPATCH 或多用户隔离。目录和属性交由 Go 的 `golang.org/x/net/webdav` 处理。PUT 先在卷内接收临时文件，在同一把写锁内校验版本再原子替换。条件写支持单个强 ETag 的 `If-Match` 及 `If-None-Match: *`，竞争失败返回 412。普通无条件上传仍可覆盖已有文件。升级 Go WebDAV 库或更换底层文件系统后重新运行回归，检查各响应的 ETag 一致，确保并发写入只成功一次。反代、客户端双库同步及实体设备体验应分别验收。
