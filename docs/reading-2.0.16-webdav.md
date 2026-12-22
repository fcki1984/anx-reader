# 2.0.16 轻量 WebDAV 与实际自动同步对照

## 问题界定

下文的「最终版」指去掉重复目录查询后的性能对照快照。随后增加了并发移除与换主保护，调整了历史列表的刷新，并在并发保护完成后复测了服务双库用例。性能对照关闭可选模块，不含这些调整之后的新计时。见[本版验证记录](reading-2.0.16-verification.md)。

对比 2.0.15（git archive eddd8fab，版本号 2.0.15+6751，保持 Sync v2 和 Manager 桥接的默认开启状态）与修复重复列目录后的 2.0.16 工作区快照。两版各跑两个独立的 Flutter 测试进程，分别建立临时 SQLite 书库、SyncMetaStore、文档目录和模拟偏好。A 和 B 均调用生产的 `Sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.auto)`。网络经单独的本机 Nginx 代理连接同一个 Go WebDAV Compose 实例，不同版本使用独立且等长的随机子目录。不使用模拟 WebDAV 响应。

### 计量方法

- 初始 250 本，合成原件每个 4096 字节，封面每个 1024 字节。使用真实文件长度和 MD5，文件内容为标识符与补零，不涉及 EPUB 解析、打开和阅读体验。各设备设置、AI、正文索引、云端向量和漫画等可选模块保持关闭。
- A 上传、B 同步，再各自完成一次预热同步。只在预热阶段重置协调器。正式各步在上一步 B 完成后再等 20.2 秒，保留会话和文件扫描缓存。开启自动同步，跳过 UI、6 秒防抖等待和冷却计时。每次 A 发起后 B 紧接着发起一次。两个进程各自独立打开本地数据库，逐步断言进度位置与百分比、同书累计秒数、未删除图书总数，以及新增书籍的摘要和封面长度。每次还验证同步报告成功且实际有网络请求。
- 每轮依次执行无本地改动、只更新第一本进度（位置和百分比 +5 个百分点）、再改进度并新增同日 30 秒、加入 1 MiB 新原件与 1 KiB 封面。连续三轮，共 253 本，累计时长分别为 30、60、90 秒。首轮空转前双方均已稳定。第二、三轮空转紧随上轮新书，A 可能还需读取 B 的回传快照，单独统计，不混入稳定空转。
- 字节为客户端与本机代理之间 HTTP/1.1 请求和响应总大小，包括请求行、头部、正文及分块开销，取 Nginx 的 `$request_length` 与 `$bytes_sent`。覆盖认证和目录探测。不计 TCP/IP、TLS、代理到上游的第二跳及额外人工复查 GET。建已有目录时的 MKCOL 405 在客户端按成功处理，计入开销。
- 计时由 Dart Stopwatch 包住各自的 syncData 调用。对端可见的判定是 B 返回后即查询其本地数据库并通过断言。A+B 为两段实际同步耗时之和，表示 B 立即同步的场景。计时不包括生成样本、测试进程协调、检查数据库、冷却和等待后台触发。新书原件按需下载，B 此时已收到目录记录和封面，测试结束后另对远端新增原件和封面逐字节复核。未测实体设备、跨网链路及首次打开。
- 共用机器存在并行测试负载，旧版与早期开发快照曾同时运行，最终版在早期样本完成后单独运行。毫秒数受本机负载、内存及文件系统影响，尤其第二轮存在明显长尾。请求和传输量更适合用来判断变化。测试仅使用临时模拟文件与一次性凭据，服务和代理只监听本机回环随机端口。

测试快照指纹为 SHA-256。下列前 16 位用于标识本次数据，文件内容变化后需复核。

- `lib/providers/sync.dart` → `acf22775afab5226`
- `lib/service/sync/v2/sync_v2_engine.dart` → `63793f321d667a4a`
- `lib/service/sync/webdav_client.dart` → `fc506fd11f26a95f`

### 双端合计

下表采用各指标独立中位数，合计耗时取每轮 A+B 的中位数。稳定空转仅取第 1 轮，第 2、3 轮为空转时尚有新书回传。

| 场景 | 版本 | 样本 | 请求 | HTTP 字节 | A 毫秒 | B 毫秒 | 合计毫秒 | 文件目录查询 | 旧整库请求 |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 稳定空转 | 2.0.15 | 1 | 10 | 242,100 | 143.8 | 138.8 | 282.6 | 2 | 2 |
| 稳定空转 | 2.0.16 | 1 | 6 | 8,460 | 278.8 | 268.7 | 547.6 | 0 | 0 |
| 纯进度 | 2.0.15 | 3 | 26 | 1,408,283 | 388.6 | 432.3 | 831.8 | 6 | 4 |
| 纯进度 | 2.0.16 | 3 | 15 | 487,431 | 260.7 | 386.6 | 690.1 | 0 | 0 |
| 进度和时长 | 2.0.15 | 3 | 28 | 1,681,688 | 272.3 | 402.6 | 660 | 6 | 5 |
| 进度和时长 | 2.0.16 | 3 | 16 | 645,442 | 300.7 | 431.4 | 705.3 | 0 | 0 |
| 新书 | 2.0.15 | 3 | 33 | 2,738,761 | 807.7 | 632.2 | 1457 | 6 | 5 |
| 新书 | 2.0.16 | 3 | 25 | 2,157,030 | 588.6 | 429.3 | 1096.5 | 4 | 0 |
| 新书后空转 | 2.0.15 | 2 | 20 | 1,179,713 | 452.5 | 269 | 721.5 | 4 | 4 |
| 新书后空转 | 2.0.16 | 2 | 7 | 166,822.5 | 200.7 | 157.4 | 358.1 | 0 | 0 |

### 原始测量

每格的 A / B 依次对应发送端与接收端。上行、下行为字节。双端合计表示两次同步的请求或响应之和。新书后的空转仍可能收到上次的回传清单。

| 版本 | 轮次 | 场景 | 请求 A/B | 上行 A/B | 下行 A/B | 合计字节 | A 毫秒 | B 毫秒 | 合计毫秒 | B 书数 | B 秒数 |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 2.0.15 | 1 | 稳定空转 | 5/5 | 2388/2388 | 118662/118662 | 242100 | 143.797 | 138.760 | 282.557 | 250 | 0 |
| 2.0.15 | 1 | 纯进度 | 13/13 | 277641/162920 | 345690/617313 | 1403564 | 388.552 | 443.275 | 831.827 | 250 | 0 |
| 2.0.15 | 1 | 进度和时长 | 15/13 | 278327/162915 | 617893/617360 | 1676495 | 257.426 | 402.588 | 660.014 | 250 | 30 |
| 2.0.15 | 1 | 新书 | 19/14 | 1329898/163841 | 619079/620766 | 2733584 | 540.839 | 507.336 | 1048.175 | 251 | 30 |
| 2.0.15 | 2 | 新书后空转 | 13/7 | 163582/3027 | 619282/391987 | 1177878 | 455.897 | 262.679 | 718.576 | 251 | 30 |
| 2.0.15 | 2 | 纯进度 | 13/13 | 278323/163550 | 347049/619361 | 1408283 | 399.797 | 432.290 | 832.087 | 251 | 30 |
| 2.0.15 | 2 | 进度和时长 | 15/13 | 278942/163530 | 619882/619334 | 1681688 | 463.135 | 1861.799 | 2324.934 | 251 | 60 |
| 2.0.15 | 2 | 新书 | 19/14 | 1330513/164456 | 621053/622739 | 2738761 | 1129.885 | 632.195 | 1762.080 | 252 | 60 |
| 2.0.15 | 3 | 新书后空转 | 13/7 | 164197/3027 | 621262/393062 | 1181548 | 449.118 | 275.351 | 724.469 | 252 | 60 |
| 2.0.15 | 3 | 纯进度 | 13/13 | 278923/164150 | 348407/621312 | 1412792 | 302.348 | 341.656 | 644.004 | 252 | 60 |
| 2.0.15 | 3 | 进度和时长 | 15/13 | 279557/164145 | 621840/621307 | 1686849 | 272.307 | 290.449 | 562.756 | 252 | 90 |
| 2.0.15 | 3 | 新书 | 19/14 | 1331128/165071 | 623026/624712 | 2743937 | 807.669 | 649.283 | 1456.952 | 253 | 90 |
| 2.0.16 | 1 | 稳定空转 | 3/3 | 1239/1239 | 2991/2991 | 8460 | 278.830 | 268.747 | 547.577 | 250 | 0 |
| 2.0.16 | 1 | 纯进度 | 7/8 | 159983/160320 | 4007/161103 | 485413 | 130.722 | 367.367 | 498.089 | 250 | 0 |
| 2.0.16 | 1 | 进度和时长 | 8/8 | 160367/160315 | 161103/161150 | 642935 | 300.734 | 431.358 | 732.092 | 250 | 30 |
| 2.0.16 | 1 | 新书 | 14/11 | 1213087/162398 | 387721/389528 | 2152734 | 719.864 | 376.660 | 1096.524 | 251 | 30 |
| 2.0.16 | 2 | 新书后空转 | 4/3 | 1576/1239 | 160705/2991 | 166511 | 211.538 | 129.595 | 341.133 | 251 | 30 |
| 2.0.16 | 2 | 纯进度 | 7/8 | 160673/160958 | 4007/161793 | 487431 | 303.521 | 386.591 | 690.112 | 251 | 30 |
| 2.0.16 | 2 | 进度和时长 | 8/8 | 160990/160938 | 161741/161773 | 645442 | 257.023 | 448.311 | 705.334 | 251 | 60 |
| 2.0.16 | 2 | 新书 | 14/11 | 1213710/163021 | 389243/391056 | 2157030 | 575.769 | 631.497 | 1207.266 | 252 | 60 |
| 2.0.16 | 3 | 新书后空转 | 4/3 | 1576/1239 | 161328/2991 | 167134 | 189.928 | 185.119 | 375.047 | 252 | 60 |
| 2.0.16 | 3 | 纯进度 | 7/8 | 161281/161566 | 4007/162401 | 489255 | 260.733 | 654.282 | 915.015 | 252 | 60 |
| 2.0.16 | 3 | 进度和时长 | 8/8 | 161613/161561 | 162349/162396 | 647919 | 320.348 | 325.948 | 646.296 | 252 | 90 |
| 2.0.16 | 3 | 新书 | 14/11 | 1214333/163644 | 390764/392577 | 2161318 | 588.551 | 429.252 | 1017.803 | 253 | 90 |

### 复验

部署与备份说明见[轻量 WebDAV 部署](../deploy/webdav/README.md)。在 Flutter 依赖、生成代码、本地 Docker 和 rclone 均就绪的独立副本中执行以下命令。服务层回归与自动同步测量分开进行。

```sh
python3 deploy/webdav/smoke.py --flutter
```

计量过程中使用工作区和历史版源码副本，历史版用 `git archive eddd8fab` 导出，两个版本复用本地 Dart 包与生成文件缓存，各自运行本地化生成。每个副本仅在临时 test/service 目录放两个测量入口，复用该版本同步测试的 SQLite 建表、插书、临时目录配置与清理逻辑。两端通过标志文件串行轮转，每版命令如下。

```sh
flutter test --no-pub --concurrency=2 test/service/dav_bench_A_test.dart test/service/dav_bench_B_test.dart -r expanded
```

两端使用一次性 Basic 认证。Nginx 禁用缓存、gzip 和请求缓冲，日志只记录方法、路径、状态、请求字节与响应字节。每次同步前记录日志行数，返回后等待 40 毫秒确保日志落盘，两端按标志文件交替发起请求。汇总区间内所有行并验证相邻区间连续，日志不记录 Authorization。确认无其他客户端访问这套临时目录后才可采用计数。

### 结果解读

- 两版本均完成 3 轮。接收端在各步读取到了预期位置和进度、时长、图书与封面。每版 3 个新增原件及 3 个封面再次 GET，和模拟源文件逐字节相同。
- 纯进度新版双端没有查询原件或封面目录，也没有探测或传输旧数据库。纯进度 HTTP 字节中位数下降约 65%，双端合计耗时中位数下降约 17%。每端仍有整份设备状态的上传或下载，书库增长时仍有成本。
- 进度与时长一起变动时少传约 62%，合计耗时中位数反而增加约 45 毫秒。稳定空转传输减少约 97%，唯一一轮耗时更长。样本量和机器负载不足以判断这些时延变化可否稳定复现，不能概括为所有场景加速。
- 首次测量发现新版新增书籍时会先检查原件和封面目录，再各列一次。修正后，双端合计目录查询从中间版本的 8 次降到 4 次，每端每个目录一次，新增书籍正常补传。旧版双端共查 6 次。新增 1 MiB 的原件时，体积仍主要由原件与设备状态构成。


### 服务回归与清理

- 最终版独立副本的 `python3 deploy/webdav/smoke.py --flutter` 通过。Go WebDAV 认证、中文路径、PROPFIND、强 ETag、同秒同长度覆盖、过期版本、PUT 中断、MOVE 重试、三轮 12 个并发创建与更新、重启及强制重建通过。rclone 完整复制 5 份模拟文件及空目录，下载核对 0 差异，复查源端未变。
- `216 isolated DAV two libraries` 报告 `+1: All tests passed!`。其验证进度往返、指定和解除设置主设备。上面的性能用例为另一次双端调用生产同步流程的独立测量。服务回归后再次对比工作区同步源码指纹，一致。
- 已逐个复查本次对照实例和两个服务回归项目的容器、网络、卷及本地项目镜像，均已清理。临时 Nginx、恢复出来的 Go 基础镜像标签、源码副本、模拟书库、临时日志、测试凭据均已移除。未清理共享构建缓存，未操作既有服务、真实账号和个人书库。未构建或发布应用。

### 计量驱动附录

以下是本次临时测量驱动的脱敏整理版。用同一组测试逻辑，将环境准备、按版本执行和清理合到一个脚本，整理后做过语法检查，并用实测数据再次跑过其逐字节复核和计量汇总逻辑。首次对照还包含修复前的中间版本，该版本未列入最终表。复验脚本只顺序运行基线和当前版本。

依赖 Linux、Python 3.10+、Nginx、Git、tar、Docker Compose、仓库已就绪的 Flutter 与本地包缓存。先运行上面的 smoke 回归，在仓库根目录执行下列脚本。应使用有足够空间的本地临时目录设置 TMPDIR。若本机没有指定基线、依赖版本或 `sync_v2_and_font_fix_test.dart` 的辅助函数已调整，先恢复对应环境或更新测试辅助函数引用。脚本新建独立临时项目，退出时清理，不接收现有 WebDAV 地址。输出字段中的字节为原始整数，计时为四舍五入的毫秒。

```python
from pathlib import Path
import os, subprocess, secrets, socket, time, base64, http.client, sys
import hashlib, tempfile, shutil, json

def measure(version,name):
    number, rounds = '250','3'
    work=t/name
    work.mkdir(mode=0o700)
    login=(t/'auth').read_text()
    user,password=login.split(':')
    service=subprocess.check_output(['docker','compose','-p',project,'port','webdav','8080'],cwd=t/'new/deploy/webdav',text=True).strip()
    assert service.startswith('127.0.0.1:')
    namespace=secrets.token_hex(5)
    c=http.client.HTTPConnection(service)
    c.request('MKCOL','/dav/'+namespace,headers={'Authorization':'Basic '+base64.b64encode(login.encode()).decode()})
    assert c.getresponse().status==201
    c.close()
    with socket.socket() as test:
     test.bind(('127.0.0.1',0))
     port=test.getsockname()[1]
    (work/'nginx.conf').write_text(f'''
    daemon off;
    master_process off;
    pid nginx.pid;
    error_log stderr;
    events {{}}
    http {{
     log_format count '$request_method $uri $status $request_length $bytes_sent $body_bytes_sent $http_content_length $request_time';
     access_log count.log count;
     client_body_temp_path client;
     proxy_temp_path proxy;
     uwsgi_temp_path uwsgi;
     scgi_temp_path scgi;
     fastcgi_temp_path fastcgi;
     server {{
      listen 127.0.0.1:{port};
      location /dav/ {{
        client_max_body_size 32m;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header Connection "";
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_cache off;
        gzip off;
        proxy_pass http://{service};
      }}
     }}
    }}
    ''')
    with (work/'test.log').open('w') as log, subprocess.Popen(['nginx','-p',str(work)+'/', '-c','nginx.conf','-e','stderr'],stdout=log,stderr=log) as proc:
     try:
      time.sleep(0.2)
      assert proc.poll() is None
      env=dict(os.environ,BENCH_ROOT=str(work),BENCH_N=number,BENCH_ROUNDS=rounds,BENCH_URL=f'http://127.0.0.1:{port}/dav/{namespace}',BENCH_USER=user,BENCH_PASS=password,TMPDIR=str(t/'tmp'),NO_PROXY='127.0.0.1,localhost',no_proxy='127.0.0.1,localhost',HTTP_PROXY='http://127.0.0.1:1',HTTPS_PROXY='http://127.0.0.1:1',FLUTTER_SUPPRESS_ANALYTICS='true')
      result=subprocess.run(['flutter','test','--no-pub','--concurrency=2','test/service/dav_bench_A_test.dart','test/service/dav_bench_B_test.dart','-r','expanded'],cwd=t/version,env=env,stdout=log,stderr=log)
      result.check_returncode()
     finally:
      proc.terminate()

fixture = r"""    test('bench216 SIDE', () async {
      const me = 'SIDE';
      const sender = me == 'A';
      final env = Platform.environment;
      final root = env['BENCH_ROOT']!;
      final n = int.parse(env['BENCH_N']!);
      final rounds = int.parse(env['BENCH_ROUNDS']!);
      final url = env['BENCH_URL']!;
      expect(Uri.parse(url).host, '127.0.0.1');
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final prefs=Prefs();
      prefs.setSyncInfo(SyncProtocol.webdav,{'url':url,'username':env['BENCH_USER']!,'password':env['BENCH_PASS']!});
      prefs.saveWebdavStatus(true);
      prefs.autoSync=true;
      prefs.syncCompletedToast=false;
      prefs.onlySyncWhenWifi=false;
      SyncClientFactory.initializeCurrentClient();
      await initBasePath();
      final db=await DBHelper().initDB();
      final notifier=container.read(syncProvider.notifier);
      notifier.resetSyncCoordinationForTesting();
      final tracker=SyncDirtyTracker.instance;
      final log=File('$root/count.log');
      String name(int i)=>'b${i.toString().padLeft(5,'0')}';
      List<int> content(int i)=> (Uint8List(i <= n ? 4096 : 1048576)..setAll(0,utf8.encode(name(i))));
      Future<int> add(int i) async {
        final data=content(i);
        final epub='file/${name(i)}.epub';
        final cover='cover/${name(i)}.png';
        File(getBasePath(epub)).writeAsBytesSync(data);
        File(getBasePath(cover)).writeAsBytesSync(Uint8List(1024)..setAll(0,utf8.encode(name(i))));
        return _insertBookRow(db,title:'样例书 ${name(i)}',filePath:epub,coverPath:cover,md5:md5.convert(data).toString(),position:'seed');
      }
      var nextBook=n;
      var pos='seed';
      var pct=0.0;
      var seconds=0;
      if(sender){
        for(int i=1;i<=n;i++){await add(i);}
        tracker.markCoreDirty();
      }
      Future<void> wait(String step) async {
        final f=File('$root/$step');
        while(!f.existsSync()){
          if(File('$root/failure').existsSync()){throw StateError('peer failed');}
          await Future<void>.delayed(const Duration(milliseconds:10));
        }
      }
      void signal(String step)=>File('$root/$step').writeAsStringSync('ok');
      String previousStep='';
      Future<void> run(String step) async {
        if(sender){
          if(previousStep!='') await wait('B-$previousStep');
          if(step=='warm' || step=='settle'){
            notifier.resetSyncCoordinationForTesting();
          } else {
            // Wait from previous B completion, keeping all session caches intact.
            await Future<void>.delayed(const Duration(milliseconds:20200));
          }
        } else {
          await wait('A-$step');
          if(step=='warm' || step=='settle')notifier.resetSyncCoordinationForTesting();
        }
        if(step.startsWith('progress') || step.startsWith('time')){
          pos='cfi-$step';
          pct+=0.05;
          if(step.startsWith('time'))seconds+=30;
          if(sender){
            await db.update('tb_books',{'last_read_position':pos,'reading_percentage':pct,'update_time':DateTime.now().toIso8601String()},where:'id=1');
            if(step.startsWith('time')){
              await db.insert('tb_reading_time',{'book_id':1,'date':'2026-12-01','reading_time':30});
            }
            tracker.markCoreDirty(bookId:1);
          }
        } else if(step.startsWith('book')){
          nextBook++;
          if(sender)tracker.markCoreDirty(bookId:await add(nextBook));
        }
        final before=log.readAsLinesSync().length;
        final timer=Stopwatch()..start();
        await notifier.syncData(SyncDirection.both,null,trigger:SyncTrigger.auto);
        timer.stop();
        final result=notifier.lastSyncV2Result;
        final report=await container.read(syncV2ReportProvider.future);
        print('BENCH $me $step: ${timer.elapsedMilliseconds} ms, ${report?.modules} ${notifier.lastSyncError}');
        expect(result?.success,isTrue,reason:notifier.lastSyncError);
        expect(report?.success,isTrue,reason:report?.errors.toString());
        final check=Stopwatch()..start();
        final rows=await db.query('tb_books',where:'file_path=?',whereArgs:['file/b00001.epub']);
        expect(rows.single['last_read_position'],pos);
        expect(rows.single['reading_percentage'],closeTo(pct,0.0001));
        final total=(await db.rawQuery('SELECT COALESCE(SUM(reading_time),0) AS s FROM tb_reading_time WHERE book_id=?',[rows.single['id']])).single['s'];
        expect(total,seconds);
        expect((await db.rawQuery('SELECT COUNT(*) AS n FROM tb_books WHERE is_deleted=0')).single['n'],nextBook);
        if(step.startsWith('book')){
          final added=await db.query('tb_books',where:'file_path=?',whereArgs:['file/${name(nextBook)}.epub']);
          expect(added.single['file_md5'],md5.convert(content(nextBook)).toString());
          expect(File(getBasePath('cover/${name(nextBook)}.png')).lengthSync(),1024);
        }
        final queryUs=check.elapsedMicroseconds;
        await Future<void>.delayed(const Duration(milliseconds:40));
        final count=log.readAsLinesSync().length-before;
        expect(count,greaterThan(0));
        File('$root/results').writeAsStringSync('${jsonEncode({'who':me,'step':step,'us':timer.elapsedMicroseconds,'queryUs':queryUs,'before':before,'count':count,'rows':nextBook,'position':pos,'time':total})}\n',mode:FileMode.append,flush:true);
        signal('$me-$step');
        previousStep=step;
      }
      try {
        await run('warm');
        await run('settle');
        for (var k=1;k<=rounds;k++){
          for(final kind in ['idle','progress','time','book']){await run('$kind$k');}
        }
        if(sender)await wait('B-$previousStep');
      } catch(e) {signal('failure'); rethrow;}
    }, timeout:const Timeout(Duration(minutes:15)));
"""

def setup():
    with (t/'source.tar').open('wb') as archive:
        subprocess.run(['git','archive','eddd8fab'],stdout=archive,check=True)
    for version in ('old','new'):
        dst = t/version
        dst.mkdir()
        subprocess.run(['tar','-xf',str(t/'source.tar'),'-C',str(dst)],check=True)
        for folder in ('lib','test','third_party/webdav_client','deploy/webdav'):
            if version=='new':
                if (dst/folder).exists():
                    shutil.rmtree(dst/folder)
                shutil.copytree(folder,dst/folder,ignore=shutil.ignore_patterns('.auth','.env','anx-backup.*'))
        if version=='old':
            for pattern in ('*.g.dart','*.freezed.dart'):
                for src in Path('lib').rglob(pattern):
                    (dst/src).parent.mkdir(parents=True,exist_ok=True)
                    if not (dst/src).exists():
                        shutil.copyfile(src,dst/src)
        else:
            shutil.copyfile('pubspec.yaml',dst/'pubspec.yaml')
        (dst/'.dart_tool').mkdir(exist_ok=True)
        for src in (Path('.dart_tool/package_config.json'),Path('.dart_tool/package_graph.json')):
            shutil.copyfile(src,dst/src)
        cached=Path('.dart_tool/hooks_runner/shared/pdfium_dart/build/chromium_8125/linux-x64')
        if cached.exists():
            shutil.copytree(cached,dst/cached)
        subprocess.run(['flutter','gen-l10n'],cwd=dst,check=True)
    for version in ('old','new'):
     folder=t/version/'test/service'
     source=(folder/'sync_v2_and_font_fix_test.dart').read_text()
     imports=source[:source.index("part '")]
     helper=source[source.index('typedef _FakeSync'):source.index('Future<({int statusCode')]
     group=source[source.index("  group(\n      'WebDAV Sync v2"):source.index('        await tempRoot.delete(recursive: true);',source.index("  group(\n      'WebDAV Sync v2"))]
     for who in ['A','B']:
      result=imports+helper+'void main(){TestWidgetsFlutterBinding.ensureInitialized();\n'+group+'        await tempRoot.delete(recursive: true);\n      }\n    });\n'+fixture.replace('SIDE',who)+'\n});}\n'
      (folder/f'dav_bench_{who}_test.dart').write_text(result)

def check():
    service=subprocess.check_output(['docker','compose','-p',project,'port','webdav','8080'],cwd=t/'new/deploy/webdav',text=True).strip()
    assert service.startswith('127.0.0.1:')
    token='Basic '+base64.b64encode((t/'auth').read_bytes()).decode()
    for v in ('baseline','current'):
     root=t/v
     namespace=(root/'count.log').read_text().splitlines()[0].split()[1].split('/')[2]
     assert 'All tests passed!' in (root/'test.log').read_text()
     for i in [251,252,253]:
      for folder,ext,size in [('file','epub',1048576),('cover','png',1024)]:
       name=f'b{i:05d}'
       body=name.encode().ljust(size,b'\0')
       c=http.client.HTTPConnection(service)
       c.request('GET',f'/dav/{namespace}/anx/data/{folder}/{name}.{ext}',headers={'Authorization':token})
       response=c.getresponse()
       assert response.status==200 and response.read()==body
       c.close()
     print(v,'PASS all 3 x 1MiB new files + 3 covers GET, exact byte comparison')

    print('version | step | req A | req B | A sent | A received | B sent | B received | bytes | A ms | B ms | total ms | directory probes | legacy DB | 4xx')
    rows={}
    def read(v):
     root=t/v
     result={}
     log=(root/'count.log').read_text().splitlines()
     previous=0
     for line in (root/'results').read_text().splitlines():
      r=json.loads(line)
      assert r['before']==previous
      previous+=r['count']
      batch=[s.split() for s in log[r['before']:previous]]
      r['up']=sum(int(row[3]) for row in batch)
      r['down']=sum(int(row[4]) for row in batch)
      r['body_in']=sum(int(row[6]) for row in batch if row[6]!='-')
      r['body_out']=sum(int(row[5]) for row in batch)
      r['bytes']=r['up']+r['down']
      r['ms']=r['us']/1000
      r['scan']=sum(row[0]=='PROPFIND' and '/anx/data/' in row[1] for row in batch)
      r['old']=sum('database7.db' in row[1] for row in batch)
      r['bad']=[row[2] for row in batch if int(row[2])>=400]
      r['put']=sum(row[0]=='PUT' for row in batch)
      result.setdefault(r['step'],{})[r['who']]=r
     return result
    for v in ('baseline','current'):
     rows[v]=read(v)
     for step,r in rows[v].items():
      if step in ('warm','settle') or len(r)<2:continue
      a,b=r['A'],r['B']
      vals=[v,step,a['count'],b['count'],a['up'],a['down'],b['up'],b['down'],a['bytes']+b['bytes'],round(a['ms']),round(b['ms']),round(a['ms']+b['ms']),a['scan']+b['scan'],a['old']+b['old'],a['bad']+b['bad']]
      print(' | '.join(str(x) for x in vals))

if not __debug__:
    raise SystemExit('Remove -O')
if not subprocess.check_output(['docker','context','inspect','--format','{{.Endpoints.docker.Host}}'],text=True).startswith('unix://') or os.getenv('DOCKER_HOST'):
    raise SystemExit('Use the local Docker socket')
project='anx-dav-bench-'+secrets.token_hex(8)
with tempfile.TemporaryDirectory(prefix=project+'-') as folder:
    t=Path(folder).resolve()
    (t/'tmp').mkdir()
    os.environ.update(DAV_PORT='0',TMPDIR=str(t/'tmp'),FLUTTER_SUPPRESS_ANALYTICS='true')
    setup()
    login=(secrets.token_hex(8)+':'+secrets.token_hex(24)).encode()
    (t/'auth').write_bytes(login)
    service=t/'new/deploy/webdav'
    (service/'.auth').write_text(hashlib.sha256(login).hexdigest())
    (service/'.auth').chmod(0o644)
    def compose(*args):
        subprocess.run(['docker','compose','-p',project,'-f','compose.yaml',*args],cwd=service,check=True)
    try:
        compose('up','--build','-d')
        time.sleep(1)
        measure('old','baseline')
        measure('new','current')
        check()
    finally:
        compose('down','--volumes','--rmi','local')
```
