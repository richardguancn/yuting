# 鱼听

鱼听由 Mac 书库服务和 iPhone 阅读 App 组成。Mac 可以导入电子书、生成有声书，并通过局域网把正文、插图和音频传到手机。

## 安装和传书

1. 在 Mac 上打开 [发布页](https://github.com/richardguancn/yuting/releases/latest)，下载并解压 `YuTing-macOS.zip`，再把鱼听服务移到「应用程序」。支持 macOS 14 或更新版本。
2. 打开鱼听服务，复制窗口显示的书库地址。导入和合成需要 `uv` 和 `ffmpeg`，可通过 Homebrew 安装。模型合成需要配备 Apple 芯片的 Mac。发布说明会标明该版本是否经过 Apple 公证。
3. 让手机和 Mac 连接同一网络。在 iPhone 的鱼听书架中打开「更多」→「Mac 局域网传书」，填写书库地址，连接后下载对应书籍。这个页面也有「下载 Mac 版」入口。

新安装的 Mac 书库默认位于 `~/Library/Application Support/YuTingServer/Audiobooks`。可以在鱼听服务的设置里选用已有书库目录。

## 源码

在 Xcode 中分别打开 `mac_app/YuTingServer.xcodeproj` 和 `ios_app/YuTing.xcodeproj`。Mac 版附带的导入和合成代码在 `audiobook_pipeline/`。书库、生成的有声书和模型缓存存放在本地。

## 发布

推送形如 `v1.0.0` 的版本标签会运行「Build and release YuTing」。流程会在 GitHub Releases 发布 Mac 安装包和 SHA-256 校验文件，并构建 iOS App。也可以在 Actions 页面手动选择标签运行。选择分支手动运行时，可以检查构建产物。

iOS 发布目标是 TestFlight。先在 App Store Connect 建立包名为 `com.gdy.yuting` 的 App，再在仓库的 **Settings → Secrets and variables → Actions** 配置以下 Secrets。缺少签名资料时，Actions 只保留未签名的 iOS 构建产物，供开发检查。

| Secret | 内容 |
| --- | --- |
| `IOS_CERTIFICATE_P12` | Apple Distribution 证书及私钥导出的 p12，经 Base64 编码 |
| `IOS_CERTIFICATE_PASSWORD` | p12 密码 |
| `IOS_PROVISIONING_PROFILE` | 匹配该 App 的 App Store 描述文件，经 Base64 编码 |
| `ASC_KEY_ID` | App Store Connect 团队 API 密钥 ID |
| `ASC_ISSUER_ID` | App Store Connect 颁发者 ID |
| `ASC_PRIVATE_KEY` | App Store Connect p8 密钥原文 |
| `MACOS_CERTIFICATE_P12` | 用于 Mac 发布的 Developer ID Application 证书及私钥，经 Base64 编码 |
| `MACOS_CERTIFICATE_PASSWORD` | Mac p12 密码 |

配置 Mac 证书和 App Store Connect 密钥后，发布流程会自动签名并申请 Apple 公证。未配置 Mac 证书时，发布页会明确标明该版尚未公证。
