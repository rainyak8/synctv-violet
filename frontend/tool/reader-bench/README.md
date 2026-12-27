# 网页播放器的本机对照测试

## 冻结后恢复

已有 Flutter Web 工具和本机依赖时，从仓库根目录运行以下命令。测试使用独立的 Web 入口和输出目录，不启动应用或连接房间。

```sh
cd frontend
flutter build web --no-pub --release --no-web-resources-cdn --target tool/reader-bench/frozen_main.dart --output build/reader-freeze
node tool/reader-bench/freeze.mjs
```

Chrome 在本机自制 MP4 上执行真实冻结和标签切换。用例检查常规切换、主动暂停、解冻后在后台播放和仍有定位请求时的恢复。若浏览器没有产生可信的冻结与解冻事件，测试会失败。正常切换和暂停不应触发补偿定位。

## 片源与读取器对照

在仓库根目录运行。需要 Node.js 22.4 以上版本、Chrome、支持 libx264 和 AAC 的 FFmpeg。测试 WebM 时还需要 libvpx-vp9 和 libopus。无需安装 npm 包。可用环境变量 `CHROME_EXECUTABLE` 和 `FFMPEG` 指定可执行文件。Windows 默认从标准安装目录启动 Chrome，其他系统默认使用 `google-chrome`。

```sh
node frontend/tool/reader-bench/bench.mjs --files=front,tail --strict=on
node frontend/tool/reader-bench/bench.mjs --origin=same --files=front --rate=288 --shared=288 --latency=180 --seconds=2
node frontend/tool/reader-bench/bench.mjs --files=front --rate=170 --latency=170 --jitter=800 --seconds=3.5
node frontend/tool/reader-bench/bench.mjs --files=front,webm --rate=0 --latency=0 --cors=on,off --strict=on
node frontend/tool/reader-bench/bench.mjs --hd=on --origin=same --mode=reader --files=tail --rate=410 --speed=1.5 --sustain=18 --timeout=36000 --strict=on
node frontend/tool/reader-bench/bench.mjs --hd=on --origin=same --mode=reader --files=tail --rate=0 --shared=410 --speed=1.5 --sustain=18 --timeout=36000 --strict=on
```

每次运行创建空白的 Chrome 临时配置、两台只监听 127.0.0.1 的 HTTP 服务和约六分钟的合成视频。正常退出会删除临时配置与视频。完整测试约需 300 MB 临时空间。结果输出到系统临时目录中的 JSON 文件，可用 `--output=新文件名.json` 指定其他位置。程序拒绝覆盖已有报告。

## 测试方法

- `--files=front,tail,webm,mkv` 依次测试索引在文件头及文件尾的 MP4、VP9/Opus WebM 和 H.264/AAC MKV。两种 MP4 与 MKV 复用相同的音视频数据，关键帧间隔约 4 秒。
- `--hd=on` 生成 720p、24 fps 测试图样，H.264 的目标视频码率为 3 Mbps，适合区分单请求限速和共享瓶颈。请预留至少 600 MB 临时空间。
- 默认用 `--mode=native,reader` 比较原生 HTML video 与网页读取器。双方均等待 Service Worker 就绪，再开始计时。每个样本使用独立页面和 URL，避免前一个失败样本的冷却时间影响下一个样本。可用 `--repeat=3` 重复整组。
- 默认使用独立端口模拟跨域媒体。测试服务器仅在内存中为读取器放行该次运行的固定回环地址、端口及合成视频路径。磁盘中的网页脚本保持原样。`--origin=same` 使用未经替换的读取器和同源模拟房间地址，查询字段为虚构测试值，不连接真实服务。
- `--cors=on,off` 各运行一轮。独立探针请求 29 字节并校验 206 状态、Content-Range、Content-Length、ETag 和内容。跨域策略关闭时，探针应被浏览器拦截，播放器仍可回到原生视频路径。同源媒体不受跨域策略限制。
- 默认给每次请求增加 `--latency=135` 毫秒首包等待。每个请求单独限速 `--rate=512` KiB/s，默认总速率不限。用 `--shared=288` 将同一文件所有请求的总带宽也限制到 288 KiB/s。调度器按数据块分配发送时隙，取消时最多残留一个已排队的块。设为 0 表示关闭对应的限速。
- `--jitter=800` 让首个超过 256 KiB 的请求在该位置额外停顿 800 毫秒，每次播放只触发一次。分块都很短时可能不触发，可在报告中检查 `pauseMs`。
- `--speed=1.5` 设置播放倍速。加上 `--sustain=18` 后，只在起播出画后按挂钟观察 18 秒，省略两次拖动。超时应大于观察窗口。报告里的 actualSpeed 是媒体时间增量除以实际观察时长，窗口末尾仍在等待的部分也计入卡顿。
- `--strict=on` 要求允许读取的测试源实际建立读取器会话。关闭跨域策略时会检查是否回退。播放失败、超时、没有视频帧或音频解码、GET 未返回 206 以及策略检查失败都会使程序以非零状态退出。

## 怎样看结果

默认从 `--start=80.3` 秒起播，冷拖到 `--jump=275.5` 秒，再回到 `--back=80.6` 秒。每次定位后继续播放 `--seconds=0.8` 秒。可把 `--start` 设为 0，或把回拖位置改到未播放过的区域。每步默认超时 `--timeout=18000` 毫秒。

- `frames-ms` 依次记录起播、冷拖、回拖到目标画面送去显示的耗时，使用 `requestVideoFrameCallback` 验证目标位置。起播计时包含建立读取器会话的时间。
- `stalls-ms` 统计各段首次显示之后，从 waiting 到 playing 的额外等待。主动跳转的等待单独计入前面的定位耗时。测试时静音，Chrome 的音频解码字节数用于确认音轨已解码。
- `GET` 和 `KiB` 包含提前取消的媒体请求，不含独立探针。字节数是服务器交给套接字的数据，可能大于浏览器最终使用的数量。JSON 还保留每次请求的 Range、首包时间、实际发送量、视频事件和读取器统计。

比较时保持视频位置、时长和带宽模型一致。关键帧位置会显著影响拖动耗时。独立限速下的并发收益不能直接外推到总带宽受限的网络。测试不覆盖真实网盘、房间权限服务或多人同步。

## 自动档分片回归

在仓库根目录执行 `node frontend/tool/reader-bench/adaptive.mjs`。本机 PATH 需包含 FFmpeg 和 ffprobe。测试使用仓库内的 HLS.js、真实媒体网关与两个 720p 合成文件，检查起播和前拖后的两次 480p 到 720p 升档是否都接着下载下一片，并检查回拖是否复用已缓存的首片。输出包括起播、前拖、回拖耗时、请求片号及实际完成的转码。按内存充足的桌面设备设置 210 秒回看窗口。若机器负载导致前三秒内未发生升档，测试将提示未观察到升档，需在空闲时复测。

用 `node frontend/tool/reader-bench/adaptive.mjs --shaped` 检查自动档在限速下的表现。网关完成转码后，回环代理对每次请求增加 135 毫秒，限速 720 KiB/s。播放器以 1.5 倍速运行，起播和前拖后各观测 8 秒。`startStats` 与 `jumpStats` 分别报告实际倍速、等待次数和累计等待毫秒数。限速只作用于网关到浏览器这一段。合成文件在本机内存中提供，此测试不衡量外部网盘的读速。
