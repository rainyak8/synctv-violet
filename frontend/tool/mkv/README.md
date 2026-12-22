# Violet 原 MKV 条目按需播放候选

此目录与配套的 SyncTV 后端补丁一起评审。默认关闭。适用对象为已知单 H.264 视频、唯一六声道 E-AC-3 的一个 AList 文件。没有数据库迁移、写回原件、生成整片副本或新建播放条目的步骤。请先在预发布环境完成下列验收。

## 播放路径

1. Violet 按原方式观察房间资源。后端在原始版本映射生成之后、过滤 direct 模式的 MKV 之前，检查精确目标、允许代理的模式及 Web 客户端实际声明的 HLS + MediaSource + MP4/H.264/AAC 能力。此分支优先于原生 MKV 候选，保留 proxy_direct、房间、原媒体标识和有效期。DirectOnly 不走此分支。当前只处理 AList，其他提供方无变动。
2. 后端给目标源签发独立的 files/violet_mkv/0 资源。转换为客户端消息时格式为 hls，原签名路径前加 /api/violet-mkv/v1/master.m3u8。有现成外挂字幕或明确关闭字幕时使用 external.m3u8，保留原有签名字幕路由，避免双重渲染。派生流不复用原 MKV 的 P2P 字节。
3. 私有服务由同源反向代理转发。每次请求清单、分段、字幕及缓存命中均用原查询串向固定 SyncTV 内部源发起一字节 Range GET。后端原有 AList 鉴权检查房间、版本、用户、资源和期限，之后才回查该版本的 direct 文件，并再次核对开关及精确目标。文件仍走 SliceCache。浏览器的 Cookie 和 Authorization 不转发。服务不接受自选 URL，不跟随重定向，不需要签名密钥、存储挂载或 OpenList 凭据。
4. 服务仅读入头、SeekHead、Info、Tracks、Cues 和请求片段附近的 Cluster。由真实视频索引定界，按解码顺序保留 B 帧及相对时间戳，FFmpeg 仅接收管道数据。视频直拷并转为 Annex B，音频降混为 48 kHz AAC 双声道，目标 192 kb/s。以全片统一的 1024 样本网格裁去预热及尾部多编码的两帧。输出 MPEG-TS 点播分片。HLS.js 在浏览器中重封装供 MediaSource 使用。
5. HLS.js 字幕用首个视频 DTS 校正 WebVTT 时间。支持有时长的 UTF-8 文本和简化 ASS/SSA 文本，长字幕通过带 CueDuration 的源索引回溯。优先中文，可选语言或关闭。字幕冷启动可能需要生成第 0 段。拖动、暂停、倍速、重入仍使用原房间时钟和播放器。播放过程中会按播放器预缓冲策略请求前后若干段。

## 复现隔离测试

在隔离的 Violet 根目录运行。需要 PATH 中已有 Node.js 24、FFmpeg 和 ffprobe。生成样本需要 lavfi、libx264、E-AC-3 编码器和 AAC。运行服务只需 Node、FFmpeg 及其现有动态库，不用 npm 包。脚本仅面向自生成样本。不要指向私人文件。

```sh
set -eu
sh tool/mkv/make_fixture.sh ../s01-fixture
mkdir ../s01-results
MKV_FIXTURE=../s01-fixture/source.mkv node --test tool/mkv/*.test.mjs
node tool/mkv/verify.mjs ../s01-fixture/source.mkv ../s01-results
```

全长核验主动遍历全部片段，比较解码像素散列、关键帧、PTS、音频连续性、每秒脉冲与闪烁，结果写入 av.json。服务按请求工作，正常启动不遍历视频。上游请求量由模拟 Range 端点统计，真实 SliceCache 可能读入更大块。

可选浏览器测试使用已保留的旧版 Violet main.dart.js，必须与 fixture-server.mjs 中的 SHA-256 匹配。默认使用 macOS Chrome，可用 CHROME 指向已有可执行文件。浏览器仅使用临时目录、回环和 CDP 管道。

```sh
sh tool/mkv/test-browser.sh ../s01-fixture ../../checks/violet.dart.js ../s01-browser
```

该探针会在内存中截取旧包启动函数，替换 HLS 引擎选择及缓冲参数，直接驱动旧包的播放器、字幕解析器和同步执行器。它使用模拟签名角色、控制器及房间快照，直接驱动 HLS.js 的字幕 API。无法据此确认新 Dart 代码可编译、菜单可点击、真实身份校验或 WebSocket 房间联调成功。

## 预发布验收

- 在拥有既有构建环境的隔离 CI 中应用两个补丁。后端执行下列检查和现有测试。Violet 执行项目的 Dart 分析、Flutter 测试及 Web 构建，确认生产播放器加载随包的 hls-1.7.4.min.js。
- 使用新的 Flutter Web 产物时，单独运行 `node tool/mkv/fixture-server.mjs ../s01-fixture`。将输出的回环地址作为 `--dart-define=SYNCTV_WEB_MKV_FIXTURE=回环地址` 传给项目的 Chrome 集成测试驱动运行 `integration_test/web_playback_runtime_test.dart`。这个模式不使用旧 JS，只向本地 HTTP 测试端口开放合成媒体。
- 在隔离 AList 和真实 SyncTV 服务中只放合成源，先用无同名外挂字幕的文件测试内封，再添加测试外挂。确认资源观察返回 proxy_direct、格式 hls、URL 带原签名且无原文件 P2P，别名上的原始 GET 必须返回精确 206。核验普通 direct 签名不能替代该别名，过期、撤权、退出房间、关闭开关后已有缓存的请求也要被拒绝。
- 用两个独立登录的测试用户点同一原条目，验证实际广播、暂停、倍速、随机前后拖动、跨 600.600 秒、重连、更换签名、长于签名有效期的播放、外挂与内封开关、切到 MP4 再切回。检查目标时钟和相互偏差、实际有声、菜单状态、资源消耗及限流。在与拟上线相同的 FFmpeg 构建上重跑全长核验，并用高码率合成源压测。上述项目通过前保持开关关闭。

```sh
cargo test --locked --offline -p synctv-core web_mkv_hls
cargo test --locked --offline -p synctv-api-common alist_mkv_hls
```

## 可回滚部署草案

1. 固定上一版前端、后端及反向代理配置。后端先以默认关闭状态发布。私有服务优先使用现有 synctv-app 对应的干净镜像及其 FFmpeg，不进入运行中的容器，不复制其中的数据。如已具备 Node.js 24 可直接运行 `node tool/mkv/service.mjs`。若缺 Node，候选 Containerfile 从官方 Docker Library 的 node:24-trixie-slim 镜像按已核验摘要复制 Node 到同架构的 Debian trixie SyncTV 运行时镜像。参数 NODE_IMAGE 与 SYNCTV_IMAGE 均指定可信、已准备的不可变镜像，构建上下文仅 tool/mkv，验证 libc、libstdc++、运行用户和编解码器。此镜像方案尚未构建。
2. 将 SYNCTV_ORIGIN 设为固定的内部 API 源，例如 http://synctv-app:8080，仅允许访问该地址。进程默认监听 127.0.0.1:8097，容器示例绑定内部网络。禁止外部直连 8097，使用非特权用户、只读根文件系统、无宿主目录或凭据挂载，限制 CPU、内存、进程数、超时和入口频率。不要记录带查询串的 URL，包含网关、上游、错误追踪和 APM。专用入口禁用共享缓存。配置内部健康探针及仅含状态、用时和资源量的指标。
3. 将下列规则置于站点通用 /api/ 代理之前。示例假定 API 位于站点根，保留完整路径和查询串，使用同源部署。

```nginx
location ^~ /api/violet-mkv/v1/ {
    access_log off;
    proxy_cache off;
    proxy_set_header Cookie "";
    proxy_set_header Authorization "";
    proxy_read_timeout 30s;
    proxy_pass http://violet-mkv:8097;
}
```

4. 发布已构建并验收的 Violet。最后仅在后端设置 VIOLET_ALIST_MKV_HLS=1、VIOLET_ALIST_MKV_SERVER 为该 AList 的精确 server_id、VIOLET_ALIST_MKV_PATH 为原文件 locator.path，滚动重启并重新观察原条目。匹配作用于同一服务同一路径的所有授权房间。不要把路径放在浏览器、镜像或仓库。不同后端副本保持一致，否则签发和读取可能落在不同策略上。
5. 回滚时先将 VIOLET_ALIST_MKV_HLS 置 0 并更新所有后端实例，旧别名随即拒绝新的上游读取。让客户端刷新资源，确认恢复原有路由。旧的 HLS 会话需要重开，原来的 MKV 兼容问题可能重现。随后撤下代理规则和私有服务，按需回退前后端镜像。缓存只在进程内，无需清理原件、条目或数据库。

## 已知限制

- 仅针对有限长、带索引和有效时长的单视频单音轨 MKV。要求首视频索引在 250 ms 内、片段跨度不超过 20 秒、每个邻接窗口不超过 48 MiB。无 Cues、超大 GOP、异常时间戳、非标准交错、多音轨、非 AVC 或非六声道 E-AC-3 不保证可用。解析或编码失败返回错误，不自动降质重编码。浏览器仍需支持实际 AVC profile、级别和位深。原环绕音频保留在源文件，网页听到立体声。
- 内封图片字幕、字体、ASS 特效和排版不支持；缺少可用时长或索引的跨多段字幕可能缺失。长字幕额外回读最多 4 个 Cluster、总计 16 MiB。当前有外挂时只列出外挂。
- 只处理 GET，要求原代理严格支持字节范围并在同一签名内保持内容稳定。没有 ETag 或 Last-Modified 时，同大小原位改写无法可靠检测，需更换版本。清单和分段使用同一签名期限。
- 同时最多 24 个请求、2 个处理任务和 10 个排队任务。索引、原始块、输出缓存分别约 32、64、64 MiB，TTL 为 120、45、90 秒。这些是缓存预算，工作内存另计。相同签名同一段合并，签名不同不共享结果。快速拖动取消后已开始的有限任务可能继续到完成或超时。大量用户、低带宽和真实高码率下的开销尚待验证。
