# MonitorVolume

让 Mac 的键盘音量键和菜单栏面板，控制外接显示器的音量。

<p align="center">
     <img src="docs/demo.gif" width="540" alt="MonitorVolume 演示：用 Mac 音量键控制外接显示器音量">
</p>

<p>
<img src="https://raw.githubusercontent.com/greek-zzf/MonitorVolume/screenshots/panel-18-light.png" width="270" alt="音量 18，画面是安静的深青色">
<img src="https://raw.githubusercontent.com/greek-zzf/MonitorVolume/screenshots/panel-100-light.png" width="270" alt="音量 100，画面变成朱红，点阵在震动">
</p>

面板上的数字由一片点阵组成：越响颜色越烫、波纹越大。拖动下面的圆钮，或者在画面上任意位置左右拖，就能调音量。

用 HDMI 或 DisplayPort 接显示器时，macOS 的音量会变灰、停在最大。这个小软件解决两件事：

- **能调**：直接给显示器发音量指令，效果和你自己按显示器按钮一样。
- **调得细**：有些显示器 1%–5% 就已经很响。“低音量细调”会先在 Mac 里把声音减弱，再送给显示器。

## 需要什么

- Apple 芯片的 Mac（M1 及以后），macOS 14.2 或更新
- 用 HDMI、DisplayPort 或 USB-C 连接、声音从它播放的显示器或电视

## 支持哪些显示器

不限品牌。软件会自己选合适的方式：

| 显示器 | 怎么调 |
|---|---|
| 支持 DDC/CI（近几年的电脑显示器大多支持，要在显示器菜单里打开） | 直接调显示器自己的音量，低音量时 Mac 再帮忙减弱 |
| 不支持 DDC/CI，比如多数电视，或者经过不传信号的扩展坞 | 只在 Mac 里调小声音。显示器自己的音量不变，所以退出软件后会恢复原来的响度 |

软件会自动判断。判断错了可以自己改：面板右上角“…”里的“只在 Mac 里调”，勾上或取消都行。

已经实际测试过的型号：DELL S2725QS。欢迎在 Issues 里反馈你的型号能不能用。

## 安装

### 1. 下载，拖进“应用程序”

到 [Releases](https://github.com/greek-zzf/MonitorVolume/releases/latest) 下载 `.dmg`，打开后把图标拖到“应用程序”文件夹。

### 2. 第一次打开，要手动放行一次

双击软件，系统会弹窗拦下它，并建议移到废纸篓。安装包没有坏，只是这个软件没有经过苹果公证。确认是从上面的 Releases 页面下载的，再按下面的步骤继续：

1. 在弹窗里点“完成”，**不要点“移到废纸篓”**。
2. 打开“系统设置 → 隐私与安全”（有的系统版本叫“隐私与安全性”），往下滚动到“安全性”。
3. 在“已阻止‘MonitorVolume’以保护 Mac”右边，点“仍要打开”。

   <img src="docs/open-anyway.png" width="640" alt="系统设置的隐私与安全页面，“已阻止 MonitorVolume 以保护 Mac”右边有“仍要打开”按钮">

4. 再确认一次，输入开机密码或按指纹。如果软件没有自动打开，就重新双击一次。

每个版本只需要做一次。如果没看到“仍要打开”，先双击一次软件，让系统拦下它，再回到这个页面。

### 3. 跟着设置窗口做完

软件会依次检查显示器，并请你允许两个权限（用途见下方“它会用到哪些权限”）。做完以后，点菜单栏的喇叭图标，或者直接按键盘音量键，就能调音量。

## 它会用到哪些权限

| 权限 | 用来做什么 | 不允许会怎样 |
|---|---|---|
| 辅助功能 | 接收键盘音量键 | 只能用滑块 |
| 系统音频录制 | 把声音调小后再播放。只在内存里处理，不录制、不保存、不上传 | 低音量段可能偏响；不支持 DDC/CI 的显示器会调不了 |

软件不联网。它用到了几个 Apple 没有公开的系统接口，macOS 大更新后可能需要跟着更新，也因此不能上架 Mac App Store。

## 自己编译

```
bash build.sh
```

做好的安装包在 `dist/`。运行程序时加 `--snapshot 文件夹`，可以直接导出浅色和深色的界面截图。名字和版本号在 `config.sh` 里改，签名和公证的方法写在 `build.sh` 开头。

每次推送到 GitHub 都会自动编译。要发布新版本，先改 `config.sh` 里的版本号，再在网页上新建 Release，标签填 `v1.0.0` 这样的版本，几分钟后安装包会自动挂上去。

## 目录

- `Sources/core.h`：DDC/CI 协议、音量换算、声音处理、点阵算法，可以单独测试
- `Sources/ui.h`：界面零件，包括颜色、声音点阵、按钮和开关
- `Sources/main.m`：菜单栏面板、设置窗口、键盘音量键、显示器识别
- `Tests/core_test.c`：核心逻辑的测试，编译时自动运行

## 致谢

DDC 通信参考了 [m1ddc](https://github.com/waydabber/m1ddc)（MIT），系统音频授权参考了 [AudioCap](https://github.com/insidegui/AudioCap)（BSD）。许可全文见 `THIRD_PARTY_NOTICES.txt`。
