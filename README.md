# 承象 · iPad 版

和 Windows 版承象同一个协议（`MOONCAST/1`，8796 视频 / 8797 音频），
手机端不用改任何代码。区别是 iPad 屏幕小、没有鼠标键盘，所以：

- 触摸直接划，坐标按画面区域换算（黑边不算）
- 底部一排虚拟键：返回 / 主屏 / 音量 ± / 播放暂停
- App 只在前台收；切到后台 iOS 会冻结它，画面会停

## 一、先编译（你不用买 Mac）

代码推到 GitHub 后，GitHub 的 macOS 机器会自动编译并产出一个未签名的 IPA。

### 1. 建仓库、把代码推上去

在 GitHub 网页新建一个仓库，名字随便（比如 `chengxiang-ios`），
**公开或私有都行**：

- 公开仓库：macOS 编译分钟数免费且不限量
- 私有仓库：免费账号每月约 200 分钟 macOS 时间，编译一次约 4～6 分钟，够用

在本机打开 Git Bash，执行（把 `你的用户名` 和 `chengxiang-ios` 换成实际的）：

```bash
cd "G:/Documents/Workbuddy/ChengXiang-iOS"
git init
git add .
git commit -m "承象 iPad 版首版"
git branch -M main
git remote add origin https://github.com/你的用户名/chengxiang-ios.git
git push -u origin main
```

推送时会弹 GitHub 登录窗口（或要求 Personal Access Token），
按提示登录即可。如果从没在 Git Bash 里登录过 GitHub，
用浏览器登录一次，凭证由 Git Credential Manager 记住。

### 2. 等编译完成

打开仓库网页 → 顶部 **Actions** 标签 → 左边选
`Build ChengXiang iOS (unsigned IPA)` → 点最近一次运行 →
等绿色对勾（约 4～6 分钟）。

点进这次运行，页面底部 **Artifacts** 里有一个
`ChengXiang-unsigned-ipa`，点它下载（得到 zip，解压出 `ChengXiang-unsigned.ipa`）。

如果显示红叉：点进去看日志，把最后 30 行报错发我，我改代码后你再推一次。

## 二、装到 iPad

先确认系统版本：**设置 → 通用 → 关于本机 → iPadOS 版本**。

### 情况 A：iPadOS 16.6.1 或更低

可以走 **TrollStore，永久安装、不掉签**。装一次 TrollStore 的步骤见
`https://ios.cfw.guide/installing-trollstore/`，按你的 iPad 芯片和版本选对应安装器。
装好后打开 TrollStore → 点右下角 `+` → 选 `ChengXiang-unsigned.ipa` → 安装。

> 注意：**iPadOS 16.7 正式版不支持 TrollStore**（只有 16.7 RC / 20H18 支持）。
> 如果你的版本是 16.7.x 正式版，走下面的情况 B。

### 情况 B：iPadOS 16.7.x 正式版 / 更高 / 不想装 TrollStore

用 **Sideloadly**，免费 Apple ID 即可：

1. Windows 上装 https://sideloadly.io （会提示装 iTunes，装上）
2. USB 线连 iPad，iPad 上点「信任此电脑」
3. 打开 Sideloadly，把 `ChengXiang-unsigned.ipa` 拖进左边图标
4. Apple account 填你的 Apple ID，点 **Start**
5. 首次会要求输 Apple ID 密码（或 App 专用密码），用你手机上的那个账号
6. 完成后 iPad 上会出现「承象」，第一次打开前先去
   **设置 → 通用 → VPN 与设备管理 → 你的 Apple ID → 信任**

免费证书 7 天过期，到期后重新用 Sideloadly 点一次 Start 即可（不用重装）。
想省事可以装 AltStore，同一 WiFi 下自动续签。

## 三、连起来用

1. iPad 打开承象，首页会显示一行 `192.168.x.x:8796` 和 4 位密码（密码可改）
2. 手机上素象 → 投屏 → 选「电脑/其他设备」→ 输入上面的地址和密码
3. 连上后 iPad 全屏显示手机画面，点一下画面会弹出/收起控制条

控制条上：喇叭按钮静音，× 断开；底部一排是返回、主屏、音量、播放暂停。

## 四、已知边界

| 限制 | 原因 |
|---|---|
| 切后台画面停 | iOS 冻结后台 App，按你的选择没申请后台模式 |
| 局域网内才能连 | 协议走裸 TCP，没有打洞/中继 |
| 首次可能弹「本地网络」权限 | iPadOS 14+ 要求，点允许 |
| 竖屏时上下黑边大 | 手机投的是横屏画面，iPad 竖屏显示就是 letterbox，横过来最佳 |

## 五、代码结构

```
Sources/
├── Protocol/MoonProtocol.swift   帧格式、握手、触摸/按键 payload
├── Net/Socket.swift              POSIX socket 读写封装
├── Net/ReceiverServer.swift      监听、握手、会话、反向通道
├── Video/H264Decoder.swift       Annex-B → AVCC，SPS/PPS 缓存
├── Audio/AudioSink.swift         PCM16LE 播放，静音/丢帧
├── UI/VideoSurface.swift         画面容器 + 触摸坐标换算
├── UI/ContentView.swift          SwiftUI 界面
└── Model/AppModel.swift          状态机 + iPad 屏幕规格
```

协议、屏幕规格算法都和 `PC端承象/chengxiang/` 里一一对应，
改协议时要两边同步改。
