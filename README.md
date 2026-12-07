# ItalSync 原生 iOS / iPadOS App（苹果离线语言包 + Gemini AI 双引擎）

完全对标 **LecSync** 原版双引擎工作流的原生 SwiftUI 应用（支持 **iPhone & iPadOS 18+**）：
- **本地离线引擎（0.1 秒极速 · 0 元免费）**：调用苹果原生 `SFSpeechRecognizer` 离线意大利语识别 + iOS 18 原生 `Translation` 离线意中翻译包，声音在本地芯片直接完成识别与初译，永不卡顿。
- **Gemini AI 双重精翻与助手**：每句定稿后后台由 Gemini 结合上下文与离线专业词包自动精翻润色（标记「✨ AI 精翻」），并提供一键 **AI 结构化笔记**、**AI 课堂问答** 与 **AI 区分发言人（发言人 1 / 发言人 2，支持点击改名）**。
- **iPad 横屏自动双栏**：左侧实时双语实录，右侧并排显示 AI 笔记 / AI 问答，顶部一键自由切换 `双栏 / 单栏`。

---

## Windows 电脑 0 元拿到 `.ipa` 安装包并装进 iPhone / iPad（3 步搞定）

### 第一步：免费云端 Mac 自动编译 `.ipa`（约 3 分钟）
1. 注册并登录 [GitHub](https://github.com)（免费）。
2. 点右上角 **`+`** → **New repository**，仓库名填 `italsync-ios`，点 **Create repository**。
3. 点页面上的 **uploading an existing file**，把 **`ItalSync-iOS原生版源码`** 文件夹里的所有内容（包括 `.github`、`ItalSync`、`project.yml`）全部拖进去，点底部绿色 **Commit changes**。
4. 点顶部标签栏的 **Actions** → 点 **Build iOS IPA** → 等待约 3 分钟变成绿色对勾 ✅。
5. 点进去往下拉到 **Artifacts**，点 **`ItalSync-iOS-IPA`** 下载压缩包，解压得到 **`ItalSync.ipa`**！

### 第二步：用免费工具装进你的 iPhone 和 iPad（1 分钟）
1. 在 Windows 电脑下载安装免费工具 **[Sideloadly](https://sideloadly.io/)**（需电脑已装苹果官方 iTunes / Apple Devices）。
2. 用数据线把 iPhone 或 iPad 连到电脑，打开 **Sideloadly**。
3. 把刚下载的 **`ItalSync.ipa`** 拖进 Sideloadly 的 IPA 框，填入你的普通 **Apple ID**，点 **Start**（按提示输入 Apple ID 密码和验证码）。
4. 装好后，在 iPhone/iPad 打开 **设置 → 通用 → VPN 与设备管理**，点一下你的 Apple ID → 点 **信任**。

### 第三步：下载苹果离线语言包 & 填入 Gemini Key
1. 打开桌面上的原生 **ItalSync** 图标，首次点「开始实时翻译」时，系统会自动弹窗询问是否下载 **「意大利语」和「简体中文」离线翻译包**，点 **下载**（仅需下载一次，以后永久 0.1 秒本地极速运行！）。
2. 点右上角 **⚙️ 设置**，粘贴你的 **Gemini API Key**，即可开启「AI 自动精翻 + AI 笔记 + AI 问答 + 区分发言人」！

> 提示：普通免费 Apple ID 签名每 7 天需用 Sideloadly 刷新一次（连同一 Wi-Fi 可自动续签）。如果你有 Mac 电脑，直接用 Xcode 打开 `xcodegen generate` 生成的项目点 ▶ 运行即可。
