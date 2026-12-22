# Violet 网页端 MKV 播放与房间共享片库

配合 SyncTV 后端使用，默认关闭。兼容的 H.264 视频只重封装，音频按需转成 AAC 双声道。HEVC、VP9、AV1 等其他视频或无法使用快速索引的文件，通过 FFmpeg 按片段转为 H.264。源文件保持不变。

## 范围配置

在 SyncTV 后端设置 `VIOLET_ALIST_MKV_HLS=1` 和 `VIOLET_ALIST_MKV_SERVER`，后者为对应的 AList 绑定 ID。以下三种范围只能设置一种，其他项应从环境中移除，不能保留空值。

- `VIOLET_ALIST_MKV_PATH` 精确匹配单个文件的路径。
- `VIOLET_ALIST_MKV_FOLDER` 匹配指定目录内直接存放的 `.mkv` 文件，扩展名忽略大小写。使用账号下的绝对路径，例如 `/剧集/第一季`，不接受根目录、末尾斜杠或递归匹配。
- `VIOLET_ALIST_MKV_ALL=1` 匹配同一 AList 服务上各账号原本有权播放的 MKV，包括根目录、子目录和已有动态播放列表。保留 `DirectOnly` 设置。

## 房间共享

1. 使用独立的 OpenList 账号，将该账号的根目录限定为允许共享的影视目录。用一个固定的 Violet 账号绑定它。共享范围由 OpenList 账号的根目录决定，调整 MKV 转换范围不会缩小共享范围。
2. 在后端设置 `VIOLET_ALIST_MKV_SERVER`、`VIOLET_ALIST_SHARED_OWNER`（绑定者的内部数字用户 ID）和 `VIOLET_ALIST_SHARED_USERNAME`（OpenList 用户名，默认 `synctv`）。使用普通房间 ID 的部署支持此入口。停用共享时移除共享绑定者变量并重启。
3. 加入房间后，站点管理员、房主和该房间的房管可从“添加影片 → AList 网盘 → 百度网盘 · 影视”选片。任何有权建房的用户都可以成为房主。授权前请核对注册和建房策略。浏览和提交选片均由后端校验，添加影片还受房间媒体管理权限限制。个人账号仍可单独使用。
4. 共享入口可浏览子目录、选择单个或多个媒体文件，搜索依赖 OpenList 索引。目录无法作为动态播放列表加入，普通成员在房间里播放已选条目。共享文件仅通过代理播放，接口不返回共享账号的密码、令牌或直链签名。临时播放链接在有效期内应作为敏感信息保管。

匹配的网页客户端优先使用原片视频与 AAC 双声道，保留原有的房间鉴权和签名检查。播放器“更多”菜单可关闭默认开启的轻度锐化。显示滤镜不改变视频流或存储文件。

## 播放路径

1. Violet 按原方式观察房间资源。后端在原始版本映射生成之后、过滤 direct 模式的 MKV 之前，检查精确目标、允许代理的模式及 Web 客户端实际声明的 HLS + MediaSource + MP4/H.264/AAC 能力。此分支优先于原生 MKV 候选，保留 proxy_direct、房间、原媒体标识和有效期。DirectOnly 不走此分支。当前只处理 AList，其他提供方无变动。
2. 后端给目标源签发独立的 files/violet_mkv/0 资源。转换为客户端消息时格式为 hls，原签名路径前加 /api/violet-mkv/v1/master.m3u8。有现成外挂字幕或明确关闭字幕时使用 external.m3u8，保留原有签名字幕路由，避免双重渲染。派生流不复用原 MKV 的 P2P 字节。
3. 私有服务由同源反向代理转发。每次请求清单、分段、字幕及缓存命中均用原查询串向固定 SyncTV 内部源发起一字节 Range GET。后端原有 AList 鉴权检查房间、版本、用户、资源和期限，之后才回查该版本的 direct 文件，并再次核对开关及精确目标。文件仍走 SliceCache。浏览器的 Cookie 和 Authorization 不转发。服务不接受自选 URL，不跟随重定向，不需要签名密钥、存储挂载或 OpenList 凭据。
4. 快速路径读取文件头、索引和请求片段附近的 Cluster，按解码顺序保留 B 帧及相对时间戳。视频直拷并转为 Annex B，音频优先选默认轨道，输出 48 kHz AAC 双声道，目标 192 kb/s。兼容路径通过带临时凭据的本机回环端口为 ffprobe 和 FFmpeg 提供所需字节范围，使用 libx264 CRF 18 编码，保持源分辨率，奇数尺寸补齐到偶数。两种路径均输出 MPEG-TS 点播分片。鉴权和网络错误不会触发转码。
5. HLS.js 字幕用首个视频 DTS 校正 WebVTT 时间。支持有时长的 UTF-8 文本和简化 ASS/SSA 文本，长字幕通过带 CueDuration 的源索引回溯。优先中文，可选语言或关闭。字幕冷启动可能需要生成第 0 段。拖动、暂停、倍速、重入仍使用原房间时钟和播放器。播放过程中会按播放器预缓冲策略请求前后若干段。

## 慢速网络

- 网页端 MKV 使用 HLS.js 的预缓冲机制，前向目标为 60–90 秒，后退保留 24 秒。48 MiB 是缓冲字节目标，不能当作硬上限。缓冲中暂缓自动追赶播放进度，保留手动跳转、切源和暂停。
- 网关按 128 KiB 边界切块，最多并行读取 4 个数据块。片段和字幕共用成功的块，网盘暂时不可用时只重试失败的块。拒绝授权、频率限制和带 Retry-After 的响应不会立即重试。每个新的播放器请求都会再次检查原签名。
- 返回视频后，空闲时最多预读下一个片段新增的 8 MiB 数据，预读串行执行，不预先转码。其他请求占用读取槽位时，预读在当前块完成后停止。支持 gzip 的浏览器会收到压缩后的长清单。
- 预缓冲可以吸收短时抖动。若网盘或客户端链路持续低于影片平均码率，原画仍可能停顿。小块会增加请求数量，适合慢速、频繁超时的代理。通过 `createHandler` 的 `rangeBytes` 参数调整块大小时，应同时核对上游缓存配置。

## 复现隔离测试

在 `frontend` 目录运行。需要 PATH 中已有 Node.js 24、FFmpeg 和 ffprobe。测试需要 lavfi、libx264、libx265、VP9、AV1 及多种音频编解码器。运行时无需 npm 包。脚本仅面向自生成样本。

```sh
set -eu
sh tool/mkv/make_fixture.sh ../s01-fixture
mkdir ../s01-results
MKV_FIXTURE=../s01-fixture/source.mkv node --test --test-concurrency=1 tool/mkv/*.test.mjs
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
cargo test --locked --offline -p synctv-core -p synctv-api-common --lib shared_alist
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
    proxy_read_timeout 165s;
    proxy_pass http://violet-mkv:8097;
}
```

4. 按“范围配置”和“房间共享”配置后端。慢速上游可将 `SYNCTV_PROXY_SLICE_CACHE_SLICE_SIZE_BYTES` 设为 `131072`，与 MKV 服务的读取块对齐，并将 `SYNCTV_PROXY_SLICE_CACHE_SEGMENT_TTL_SECONDS` 设为 `900`。默认使用内存缓存。使用持久缓存时，改变块大小必须同时切换到新的空缓存目录，避免读到旧分片。不同后端副本应保持一致。重启后刷新网页，重新观察原条目。初始化失败时可用“重新加载播放源”获取新的播放地址。
5. 回滚时先将 VIOLET_ALIST_MKV_HLS 置 0 并更新所有后端实例，旧别名随即拒绝新的上游读取。让客户端刷新资源，确认恢复原有路由。旧的 HLS 会话需要重开，原来的 MKV 兼容问题可能重现。随后撤下代理规则和私有服务，按需回退前后端镜像。缓存只在进程内，无需清理原件、条目或数据库。

## 已知限制

- 快速路径要求首视频索引在 250 ms 内、片段跨度不超过 20 秒、每个邻接窗口不超过 48 MiB。兼容路径要求 FFmpeg 能解码、时长有效且不超过 24 小时。转码有损且更占用 CPU，高码率、4K 和无索引文件可能缓冲较久。损坏的片段、异常时间戳和不受支持的编码仍可能失败。无音轨的原片会静音播放。
- 快速路径最多列出 32 条文字字幕，兼容转码路径不提取内封字幕。音频只提供一个选定轨道，原始环绕声仍保存在源文件。
- 内封图片字幕、字体、ASS 特效和排版不支持；缺少可用时长或索引的跨多段字幕可能缺失。长字幕额外回读最多 4 个 Cluster、总计 16 MiB。当前有外挂时只列出外挂。
- 只处理 GET，要求原代理严格支持字节范围并在同一签名内保持内容稳定。没有 ETag 或 Last-Modified 时，同大小原位改写无法可靠检测，需更换版本。清单和分段使用同一签名期限。
- 同时最多 24 个请求、2 个索引任务、2 个重封装任务及 1 个视频转码任务，每组最多排队 10 项。索引、原始块、输出缓存分别约 32、64、96 MiB，TTL 为 600、300、300 秒。工作内存另计。相同签名同一段合并，签名不同不共享结果。快速拖动取消后，已开始的任务可能继续到完成或超时。
