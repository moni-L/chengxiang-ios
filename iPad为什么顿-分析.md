# iPad 为什么会顿 —— 2026-12-07 分析

> 背景：PC 端承象换成 ffmpeg 解码后已经能跑到 59~60fps，画面顺了；
> 但 iPad 上同一路投屏仍然「顿顿的」。本文只回答一个问题：**iPad 的顿在哪一环。**

---

## 一、今天实测到的数据（小米 2106118C → PC 承象）

```
GlesDistributor: Render loop heartbeat: 60 deliveries in 999~1001 ms     ← 虚拟屏合成 60fps
CastSession:     cast stats: fps=60~61 mbps=1.28 maxGap=17~18ms maxSend=1~2ms
CastSession:     pacer: offered=60~61 sent=60~61 dropped=0 repeat=0 grid=60
```

用 `input -d 7 swipe` 在虚拟屏上连续滑动制造动态，码率从 1.28 涨到 **4.90 Mbps**，
而 `fps=60 / maxGap=18ms / dropped=0` 一个都没变。

PC 端同时采样（4 核 i5-6300HQ）：

| 进程 | CPU（折合单核） |
|---|---|
| 承象.exe | 113.7% |
| ffmpeg.exe | 104.7% |

**结论：发送端和 PC 端都不饱和。** 编码器在 1080×2258 下余量充足，
`CastLink.kt:118` 的 `socket.tcpNoDelay = true` 也确认 Nagle 已关。

---

## 二、一句话结论

> **发送端只能保证「均匀地送」，管不到 iPad「均匀地收」。
> iPad 现在是把「帧到达的时刻」直接当显示时刻，所以网络上任何一点抖动
> 都会 1:1 变成屏幕上的停留不均 —— 帧数一个不少，看着就是顿。**

这也是为什么「收 60 / 丢 0 / 入 60」和「看着顿」可以同时成立。这类问题最难查，
因为所有计数器都是满的。

---

## 三、三条根因，按可能性排序

### 根因 A：PTS 用「到达时刻」= 显示节奏等于网络节奏 ★★★

**位置**：`Sources/Video/H264Decoder.swift:230-237`

```swift
// PTS 必须用真实时钟。用自增计数器会把 1 秒的帧在几毫秒内放完……
let now = CMClockGetTime(CMClockGetHostTimeClock())
var timing = CMSampleTimingInfo(
    duration: CMTime(value: 1, timescale: 60),
    presentationTimeStamp: now,          // ← 这一帧被解码线程取到的时刻
    decodeTimeStamp: .invalid
)
```

`AVSampleBufferDisplayLayer` **严格按 PTS 显示**。PTS 取的是「解码线程拿到这一帧」的时刻，
于是每帧在屏幕上停留的时长 = 相邻两帧的**到达间隔**。

具体怎么变成「顿」的：

1. 到达间隔在 16.7ms 上下抖 ±3~5ms（Wi-Fi 省电、AP 聚合、iPad 线程调度，都躲不掉）；
2. 60Hz 屏幕上，一帧的 PTS 只要晚于某个 vsync **1ms**，就要多等一整拍；
3. 于是这一帧停 33ms、下一帧停 16.7ms、再下一帧又停 33ms —— 帧数没少，节奏乱了；
4. 120Hz 的 ProMotion 更糟：拍长只有 8.3ms，±4ms 抖动就能让某些帧占 1 拍、某些占 3 拍，
   judder 比 60Hz 屏还明显。

**对照：PC 端为什么没这个问题。** `PC端承象/chengxiang/ui.py:10` 写得很清楚：

> 线程边界：解码线程只把「最新一帧」塞进 `_pending`，UI 用 16ms 定时器取。

PC 有一层「**取最新帧 + 固定节拍重绘**」的解耦：掉一拍就重画同一帧，
视觉上是「重复」而不是「跳」；Qt 的 repaint 也不受 vsync 严格约束。
iPad 没有这一层，每一帧都直通屏幕。

**注意**：`VideoPacer.kt` 的注释里其实已经点破了这件事 ——
「接收端拿到达时刻当 PTS，这个空洞就 1:1 出现在屏幕上」。
发送端为此做了 60/30 双网格，但对 60fps 源，发送端能做的已经到头了。

**修法（不动发送端，不加明显延迟）**：把 PTS 换成**锚定到 host clock 的虚拟时钟**。

```swift
// H264Decoder 成员
private var vclock = CMTime.invalid
private var lastHost = CMTime.invalid
private let tick = CMTime(value: 1, timescale: 60)

private func nextPTS() -> CMTime {
    let host = CMClockGetTime(CMClockGetHostTimeClock())
    guard vclock.isValid, lastHost.isValid else {
        vclock = host; lastHost = host
        return vclock
    }
    let hostGap = CMTimeSubtract(host, lastHost)
    // 源是 30fps 级时按两拍走，否则按一拍 —— 两种节奏各自都均匀
    let step = hostGap > CMTimeMultiply(tick, multiplier: 3) / 2
        ? CMTimeMultiply(tick, multiplier: 2) : tick

    vclock = CMTimeAdd(vclock, step)
    // 领先真实时间太多：说明源在爆发。压到 1 拍以内，等于 1 帧的抖动缓冲。
    let maxLead = tick                      // 想更顺可以放到 2*tick（多 16.7ms 延迟）
    if CMTimeSubtract(vclock, host) > maxLead {
        vclock = CMTimeAdd(host, maxLead)
    }
    // 落后真实时间：有空档，贴回真实时间，别攒着「补课」
    if CMTimeSubtract(host, vclock) > tick {
        vclock = CMTimeSubtract(host, tick)
    }
    lastHost = host
    return vclock
}
```

`makeSampleBuffer` 里改成 `presentationTimeStamp: nextPTS()`，`duration: step` 同值。

**为什么以前「自增计数器」不行**：当时 PTS 从 0 起算，整段都落在 host clock 的过去，
layer 认为全都过期 → 立刻连放 → 「闪一下就定格」。锚定到 host clock 之后不会。

**代价**：≤ 1 拍（16.7ms）的额外延迟。这是唯一的办法 —— 想把不均匀的到达变均匀，
必然要有一点缓冲；区别只是 1 拍还是 3 拍。

---

### 根因 B：忙时丢 P 帧 → 断参考链 → flush → 硬跳一格 ★★

**位置**：`Sources/Video/H264Decoder.swift:127-136`

```swift
if !displayLayer.isReadyForMoreMediaData {
    if !isKey {
        dropped += 1; statDrop += 1
        return                       // ← 丢掉这一帧 P
    }
    displayLayer.flush()             // ← 关键帧就清空整个队列
    sentFirstFrame = false
    statFlush += 1
}
```

这条链是「周期性顿一下 + 偶尔花屏」的典型：

1. layer 的队列一满，当前 P 帧被丢；
2. 后面所有帧都缺一块参考，解出来是错的 → layer 进 `failed`；
3. 下一次 `decode` 开头检测到 failed → `flush()` → 队列清空 → `sentFirstFrame = false`；
4. 下一帧带 `DisplayImmediately` 插队 → **画面硬跳一格**。

**修法**：
- 忙的时候不要丢当前帧，让它排队（layer 自己会消化）；
- `flush()` 只在 `status == .failed` 时做，**不要**因为 `isReadyForMoreMediaData == false` 就 flush；
- 真丢也要丢最旧的，但 `AVSampleBufferDisplayLayer` 没有出队 API，所以更现实的是
  把每帧入队的开销降下来（见 C），让它根本不忙。

---

### 根因 C：每帧两次内存拷贝 + 私有队列默认 QoS ★

**位置**：`H264Decoder.swift:206-228` 和 `:31`

```swift
CMBlockBufferCreateWithMemoryBlock(memoryBlock: nil, ...)   // 一次分配
CMBlockBufferReplaceDataBytes(...)                          // 再拷一次
```

`avcc` 本来就已经是独立的一份 Data，可以直接拿它的指针当 `memoryBlock` 传进去，
省掉每帧一次分配 + 一次全量拷贝。

另外 `private let queue = DispatchQueue(label: "cx.decode")` 用的是默认 QoS（unspecified），
系统有压力时会被降级 —— 解码线程被降级，帧就会成串地晚到，正好放大根因 A。
建议 `.userInteractive`。

这两条不一定是主因，但都是白送的开销，改起来没有风险。

---

## 四、60 秒就能分清是 A / B / C / 还是内容本身

把 `AppModel.swift:58` 那段注释里说的 `decoder.onStats` 接回来（`H264Decoder` 那边一直在统计），
看每秒那行 `收 / 丢 / 入 / flush / 间隔`：

| 现象 | 结论 |
|---|---|
| 收 60、丢 0、入 60，但 `maxGap` 经常 > 25ms | **A** —— 到达抖动被 PTS 直通到屏幕 |
| 收 60、丢 > 0、flush 在涨 | **B** —— 忙时丢帧 + 自愈，一定伴随硬跳 |
| 收 30 上下，或发送端日志出现 `repeat>0 / grid=30` | **内容本身 30 帧**，不是 bug |
| 收 60、丢 0、maxGap ≈ 17ms，肉眼还是顿 | **C**，或者屏是 120Hz 的量化问题（A 的变种） |

判断「内容是不是 30 帧」最快的办法还是老规矩：看发送端的
`Render loop heartbeat: 60 deliveries in N ms`，`N≈2000` 就是 30 帧片源。

---

## 五、不建议做的事

- **不要在 iPad 端加几百毫秒的缓冲**。1 拍（16.7ms）是必要成本，
  再往上就是拿延迟换平滑，点一下要等一下，得不偿失。
- **不要回退成「自增计数器」**。之前那次失败是没锚定 host clock，不是思路错。
- **不要指望发送端再优化**。今天的数据已经把发送端排除干净了
  （60fps / maxGap 17~18ms / dropped=0 / tcpNoDelay=true / 滑动时码率 4.9Mbps 仍稳）。

---

## 六、和「只改素象不改承象」的关系

之前的约定是只动素象（发送端）。但上面三条根因**全都在 iPad 接收端**，
发送端已经没有可优化的空间了。所以要让 iPad 真的顺，
至少得接受在 `H264Decoder.swift` 上改 A（约 30 行）—— 这是绕不过去的。

---

## 七、已实施的改动（2026-12-07 下午）

### 7.1 和 12-05 那次回退的区别（重要，别再踩）

12-05 试过一版抖动缓冲（`c943e97`，当天回退 `294913c`），失败在三点：

| 当时的问题 | 原因 | 这一版怎么避开 |
|---|---|---|
| 花屏 | 忙时把帧留在本地数组里，用 4ms 定时器重塞，打乱了 P 帧顺序 | **永远「来一帧、入队一帧」**，顺序由串行队列保证，不存在乱序 |
| 音画不同步 | 视频侧加 80ms 固定延迟，音频链路没加 | 延迟压到 **12ms**，且是收敛目标不是硬延迟 |
| 点击延迟持续累积 | 重试循环让 backlog 无上界 | PTS 锚在 host clock 上，layer 会按 PTS 丢掉过期帧，**延迟有上界** |

一句话：上一版是「自己攒帧再重排」，这一版是「不改顺序，只改时间戳」。

### 7.2 实际改动

**`Sources/Video/H264Decoder.swift`**

- PTS 换成锚定 host clock 的虚拟时钟：每帧固定推进 `stepTicks` 拍
  （按到达间隔的 EMA 估源帧率，60fps→1 拍、30fps→2 拍），
  整体朝 `host + 12ms` 缓慢收敛（每帧最多修 2ms），领先/落后各夹 1 拍。
- 忙时**不再丢帧**，只记 `busy` 计数。
- `flush` / `reset` / 换参数集时 `reanchor()`，避免暂停恢复后一次性补播。
- 解码队列 QoS 提到 `.userInteractive`。
- `avcc` 预留容量，少几次扩容。
- 新增 `DecoderMetrics` 快照（累计收/入队/丢/忙/flush、fps、decode 耗时、
  虚拟时钟偏移、stepTicks、面板刷新率），用锁保护，不走 `@Published`。

**`Sources/Diag/DiagLog.swift`（新增）** —— 环形缓冲 + 每 10 秒回传 + 落盘
`Documents/cx-diag.log`。**不是「结束时才发」**：手机端断开、Wi-Fi 掉、App 崩溃
这三种情况下 socket 早没了，只有增量推送才拿得到数据。

**`Sources/Diag/DiagOverlay.swift`（新增）** —— 屏上一行诊断条。
故意用 `UILabel` 挂 keyWindow 而不是 SwiftUI，避开每秒一次的 `body` 重算。

**`Sources/Protocol/MoonProtocol.swift`** —— 新增 `typeLog = 9`。
老版本素象的读循环是没有 `else` 的 `when`，未知类型整条读掉再静默丢弃，不会断连。

**`Sources/Net/ReceiverServer.swift`** —— `sendLog(_:)`。

**`Sources/Model/AppModel.swift`** —— 每秒合成一行 `[diag] ...`，含到达间隔
P50/P99/max，推给 DiagLog 和 DiagOverlay。

**素象侧（本地 `MoonClicker/`，不是 git 仓库）** —— `ReceiverProtocol.TYPE_LOG = 9`
加 `CastSession.handleDiagLog()`，把每行打 `Timber.tag("CXLOG")`。
抓法：`adb logcat -s CXLOG -v time`。**这份改动不在 git 里，要单独编一次素象才生效**；
不编也不影响投屏，只是日志发出去没人收。

### 7.3 日志怎么读

```
[diag] fps=60 recv=3600 enq=3600 drop=0 busy=0 flush=0 dec=2.1ms
       gap50=17 gap99=24 gapmax=31 off=+12.3ms step=1 hz=60 size=2048x1536
```

| 现象 | 结论 |
|---|---|
| `gap99` 改前 >25ms、改后画面顺 | 就是 A，PTS 直通造成的 |
| `gap99` 改前就贴着 17ms，还是顿 | A 不是主因，往 B / 120Hz 量化找 |
| `drop` 不再是 0 或 `flush` 在涨 | B 没修干净 |
| `off` 稳定在 +12ms 附近 | 虚拟时钟收敛正常 |
| `off` 贴着 +16.7ms | 抖动比预期大，收敛被夹住了 |
| `step=2` | 源是 30fps 内容，不是故障 |
| `busy` 一直涨 | layer 确实忙，但已不丢帧，看 `dec` 是否偏高 |

