# 练琴工具（macOS）

两个为自己练琴做的小工具，原生 Swift 编写，**不需要 Xcode 工程、不需要开发者账号**，
用系统自带的 `swiftc` 就能编译成 `.app`。

| 工具 | 用途 | 截图 |
|---|---|---|
| [谱（曲谱阅读器）](sheet-reader/) | 看 PDF / 图片曲谱，护眼底色、放大缩小、自动滚屏 | ![谱](docs/sheet-reader.png) |
| [MiniPlayer](mini-player/) | 极简音频播放器，变调 / 变速 / 声道切换 | ![MiniPlayer](docs/mini-player.png) |

## 编译

```bash
cd sheet-reader && ./build.sh     # 生成 谱.app
cd mini-player && ./build.sh      # 生成 MiniPlayer.app
```

然后把 `.app` 拖进「应用程序」文件夹即可。首次打开如提示“无法验证开发者”，
右键 → 打开 即可（本地自签名）。

## 系统要求

- macOS 14 或更高（在 macOS 27 上开发测试）
- 安装命令行工具：`xcode-select --install`（提供 swiftc 与 macOS SDK）

## 许可

个人使用随意，欢迎自行修改。
