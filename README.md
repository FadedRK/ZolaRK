# ZolaRK

[中文](./README.md) | [Tiếng Việt](./README_VI.md)

适用于 iOS 端 Zalo（`vn.com.vng.zingalo`）的轻量级全功能增强插件。全程采用纯 Objective-C Runtime 实现，**零 Substrate / ElleKit 依赖**，支持 `arm64` / `arm64e` 通用架构，完美适配 TrollStore（TrollFools）非越狱注入及无根越狱环境。

> 当前版本：**`v1.0.0`**（初版正式发布）

## 核心功能

- **消息防撤回（文字 + 全媒体）**
  - 拦截单聊与群聊中的文字、贴图、语音、文件、图片与视频撤回，可独立控制是否保留自己撤回的消息。
  - 文字消息保留原文并附带撤回标记；贴图/语音/文件/图片等媒体消息保持原气泡正常播放与查看，叠加无侵入「已撤回」角标，退出重进或重启仍保留。
- **原生语音包发送 & 自定义语音时长**
  - 聊天输入栏 `+` 扩展面板内置「语音包」入口，支持 `mp3 / m4a / wav / caf / aac / aif / aiff` 单文件导入及 `.zip` 批量解压导入，支持列表试听与左滑删除。
  - 基于 `AVAudioSinkNode` 底层实时 PCM 注入与高速灌帧，直走 Zalo 原生 AAC 编码与流式分片上传链路，一键发出完整音频并在发送完毕后自动恢复真实麦克风（若自动触发受限，短按 1 秒录音按钮松手即可兜底瞬发）。
  - 支持自由设置发出的语音显示时长，开启后同时对原生麦克风录音与语音包生效。
- **🤡 小丑模式（本地修改消息内容）**
  - 长按自己或对方的纯文本消息气泡，点击原生菜单中的 **🤡 小丑** 即可多行修改本地显示内容，当场重算气泡高度并无闪烁刷新，杀掉后台重启后依旧保留。
  - 自动保存修改前真实原文，支持单条免重启一键「恢复原文」，亦可在设置页一键清空所有记录。
- **AI 自动回复（OpenAI 兼容接口）**
  - 支持配置多个 OpenAI 兼容模型厂商（自动兼容有无 `/v1/chat/completions` 后缀），API 密钥独立加密存于系统 **Keychain**（编辑页绝不回填明文）。
  - 支持按列表顺序失败自动切换；遇到 HTTP `401/403` 鉴权失败自动暂停该厂商请求，直至更新密钥或「问答测试」通过后恢复。
  - 内置冷启动/离线历史过滤、60 秒时间窗、消息去重与防抖合并，默认采用安全的**好友白名单模式**（白名单为空时不回复任何好友），支持搜索勾选好友、群聊独立开关（含仅 `@我` 触发）、关联近期上下文与后台静默发送。
- **深度中文汉化、多语言与主题美化**
  - 深度覆盖 Zalo 本地化接口、富文本控件与动态相对时间，内置近 1.9 万条人工校准的简体中文词库，支持中文 / 越南语 / 英语一键切换。
  - 原生 iOS 极简 4 分组 **ZolaRK** 设置面板（自适应浅/深色状态栏），内置聊天气泡、背景与导航栏样式定制。

## 安装方式

前往本仓库 [Releases](https://github.com/FadedRK/ZolaRK/releases) 页面，按设备环境选择对应产物：

### 方式一：TrollStore / TrollFools（巨魔用户，下载 `.dylib`）
1. 在设备上安装 App Store 正版 Zalo。
2. 下载 `ZolaRK.dylib`，打开 **TrollFools** 并在应用列表中选择 **Zalo**。
3. 点击注入（Inject）选择 `ZolaRK.dylib`，划掉后台重新打开 Zalo 即可生效。
4. 非巨魔自签设备可使用 Sideloadly / ESign / Feather 将 `ZolaRK.dylib` 注入已砸壳的 Zalo `.ipa` 后签名安装。

### 方式二：越狱设备（下载 `.deb` 安装包）
- **Rootless 无根越狱**（Dopamine / palera1n Rootless，iOS 15+）：下载 `ZolaRK_v1.0.0_rootless.deb`（`iphoneos-arm64`），使用 Sileo / Zebra 安装后注销生效。
- **Rootful 有根越狱**（palera1n Rootful / checkra1n / unc0ver 等）：下载 `ZolaRK_v1.0.0_rootful.deb`（`iphoneos-arm`），使用 Sileo / Zebra / Cydia 安装后注销生效。

## 使用说明

- **插件设置**：在 Zalo 设置页右上角点击 **ZolaRK** 进入极简设置面板，集中管理消息防撤回、语音增强、AI 自动回复、小丑模式、主题及界面语言。
- **导入与发送语音包**：
  1. 在任意聊天界面点击右下角 **`+`** -> 选择 **语音包**（或在插件设置中预先导入）。
  2. 点击右上角导入本地音频文件或 `.zip` 压缩包（存储于沙盒 `Application Support/ZolaCN/VoicePacks/`）。
  3. 选中目标音频点击 **发送语音** 即可自动发送。
- **本地修改消息（小丑模式）**：长按任意纯文字消息气泡 -> 点击 **🤡 小丑**（若菜单项超过 12 个，左滑至第 2 页）-> 编辑并保存即可实时刷新。
- **配置 AI 自动回复**：进入 **ZolaRK -> AI 自动回复** -> 添加模型厂商并通过「问答测试」 -> 勾选「白名单好友」后开启总开关即可生效。

## 本地编译

需预先配置 [Theos](https://theos.dev/) 与 iOS 15+ SDK 环境：

```bash
python3 dylib/build_embed.py
cd dylib
make FINALPACKAGE=1
```

编译产物位于 `dylib/.theos/obj/ZolaRK.dylib`。

## 免责声明

本项目仅供 iOS 逆向技术研究与个人学习交流使用，与 VNG Corporation 及 Zalo 官方无任何关联。请遵守当地法律法规与平台使用条款，因使用本项目产生的任何后果由使用者自行承担。

## 交流与反馈

- **Telegram 频道**：[https://t.me/zolark6](https://t.me/zolark6)
- **Telegram 交流群组**：[https://t.me/zolark66](https://t.me/zolark66)

## 开源协议

本项目基于 [GNU General Public License v3.0 (GPL-3.0)](./LICENSE) 开源协议发布。你可以自由使用、修改与分发本项目代码，但任何衍生作品亦须遵循 GPL-3.0 协议并开源完整源代码。
