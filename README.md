# ZolaRK

**Zalo iOS 增强插件 · Tiện ích mở rộng Zalo cho iOS · Feature-Rich Enhancement Tweak for Zalo on iOS**

[![Latest Release](https://img.shields.io/github/v/release/FadedRK/ZolaRK?label=Latest%20Release&color=0a84ff)](https://github.com/FadedRK/ZolaRK/releases)
[![Telegram Group](https://img.shields.io/badge/Telegram-@zolark66-26A5E4?logo=telegram)](https://t.me/zolark66)
[![Activation Bot](https://img.shields.io/badge/Activation%20Bot-@zolark__bot-26A5E4?logo=telegram)](https://t.me/zolark_bot)
[![Updates Channel](https://img.shields.io/badge/Updates-@zolark6-26A5E4?logo=telegram)](https://t.me/zolark6)

> **下载最新版本 / Tải phiên bản mới nhất / Download Latest Release:**
> 👉 **[GitHub Releases](https://github.com/FadedRK/ZolaRK/releases)**

---

## 中文简介与安装指引

**ZolaRK** 是一款面向 iOS 版 Zalo 的轻量增强插件，纯原生 Objective-C Runtime 实现，**零 CydiaSubstrate / ElleKit 强依赖**，兼容 **iOS 17 / 18 / 26+**（支持非越狱自签 IPA、TrollStore、Rootless 与 Rootful 越狱），完整支持 **中文 / Tiếng Việt / English** 三语与浅色/深色模式。

### 核心功能一览
- **聊天与隐私**：消息防撤回（含历史记录与云端转存）、关键词自动回复、定时撤回、详细活跃时间（精确到秒）、本地扩展置顶会话、防已读/防送达/防正在输入/匿名看 Story、聊天加锁、隐写加密聊天（StegoChat）、一键防窥打码与多任务后台模糊。
- **媒体与实用工具**：Story & 动态高清下载（原名 + EXIF/视频元数据 + 图片配乐合成 MP4）、语音消息双向下载、通话录音备份、语音包与自定义语音时长、TTS 文字转语音、Live Photo 转 GIF、虚拟视频（视频通话替换画面）、虚拟定位（Fake GPS 静态定点 & 移动路线模拟）与 AI 回复助手。
- **外观与界面精简**：iOS 26 风格悬浮液态玻璃（自定义透明度）、大圆角卡片设置页与**全局功能搜索**、自定义气泡与全局聊天背景、本地备注好友头像、广告/Media Box/zCloud 屏蔽与底部标签栏精简。

### 安装方式
前往 **[Releases 页面](https://github.com/FadedRK/ZolaRK/releases)** 下载对应架构的构建产物：

| 环境 | 下载文件 | 安装方法 |
| :--- | :--- | :--- |
| **非越狱自签 IPA** | `ZolaRK_<版本>.dylib`（或解压 `.zip`） | 使用 Sideloadly / ESign / Feather / SideStore / AltStore 等工具将 `ZolaRK.dylib` 注入已砸壳的 Zalo IPA 并签名安装 |
| **TrollStore 巨魔** | `ZolaRK_<版本>.dylib`（或解压 `.zip`） | 注入 `ZolaRK.dylib` 到 Zalo IPA（例如使用 Azule / ESign / TrollFools）后通过 TrollStore 永久安装 |
| **Rootless 越狱**（Dopamine / palera1n） | `ZolaRK_<版本>_rootless.deb`（`iphoneos-arm64`） | 使用 Sileo / Zebra / Filza 安装 `.deb` 后注销（Respring）并重启 Zalo |
| **Rootful 越狱** | `ZolaRK_<版本>_rootful.deb`（`iphoneos-arm`） | 使用 Cydia / Sileo / Filza 安装 `.deb` 后注销（Respring）并重启 Zalo |

### 免费电报群自动授权说明
ZolaRK **100% 免费**，严禁任何形式的付费倒卖（自动授权仅用于防倒卖与同步更新通知）：
1. 安装后打开 Zalo，在弹出的激活卡片（或 `ZolaRK 设置 -> 关于 ZolaRK -> 授权状态`）中复制本机授权码 `ZRK-XXXX-XXXX`；
2. 加入官方 Telegram 交流群：[@zolark66](https://t.me/zolark66)；
3. 私聊自动授权机器人 [@zolark_bot](https://t.me/zolark_bot) 发送你的本机授权码，秒级完成绑定；
4. 返回 Zalo 点击「刷新验证」即可解锁全部功能（支持 7 天离线凭证缓存，断网不踢出）。

---

## Tiếng Việt — Giới thiệu & Hướng dẫn cài đặt

**ZolaRK** là tiện ích mở rộng cho Zalo trên iOS viết thuần bằng Objective-C Runtime, **không phụ thuộc CydiaSubstrate / ElleKit**, tương thích **iOS 17 / 18 / 26+** (IPA tự ký không Jailbreak, TrollStore, Rootless & Rootful Jailbreak), hỗ trợ đầy đủ 3 ngôn ngữ **Tiếng Việt / 中文 / English** và chế độ Sáng/Tối.

### Hướng dẫn cài đặt
Tải bản phát hành mới nhất tại **[GitHub Releases](https://github.com/FadedRK/ZolaRK/releases)**:
- **Không Jailbreak (Sideload IPA)**: Tải `ZolaRK_<phiên bản>.dylib` (hoặc giải nén `.zip`), nhúng vào file Zalo IPA đã giải mã bằng Sideloadly / ESign / Feather / SideStore rồi ký cài đặt.
- **TrollStore**: Nhúng `ZolaRK.dylib` vào Zalo IPA (qua TrollFools / ESign / Azule) và cài trực tiếp bằng TrollStore.
- **Rootless Jailbreak (`iphoneos-arm64`)**: Cài đặt `ZolaRK_<phiên bản>_rootless.deb` qua Sileo / Zebra / Filza, sau đó Respring và mở lại Zalo.
- **Rootful Jailbreak (`iphoneos-arm`)**: Cài đặt `ZolaRK_<phiên bản>_rootful.deb` qua Cydia / Sileo / Filza, sau đó Respring và mở lại Zalo.

### Kích hoạt miễn phí qua Telegram
ZolaRK **hoàn toàn miễn phí** (nghiêm cấm mua bán lại):
1. Sao chép mã thiết bị `ZRK-XXXX-XXXX` từ bảng kích hoạt hoặc mục `Cài đặt ZolaRK -> Giới thiệu ZolaRK -> Trạng thái kích hoạt`.
2. Tham gia nhóm Telegram chính thức: [@zolark66](https://t.me/zolark66).
3. Nhắn tin gửi mã thiết bị cho bot [@zolark_bot](https://t.me/zolark_bot) để kích hoạt tự động trong vài giây.
4. Quay lại Zalo nhấn **Làm mới xác minh** (hỗ trợ lưu phiên offline 7 ngày).

---

## English — Overview & Installation

**ZolaRK** is an enhancement tweak for Zalo on iOS built purely with Objective-C Runtime and native Apple frameworks (**zero CydiaSubstrate / ElleKit dependency**), supporting **iOS 17 / 18 / 26+** across non-jailbroken sideloaded IPAs, TrollStore, Rootless, and Rootful jailbreaks with full **English / Tiếng Việt / 中文** localization.

### Installation
Download prebuilt binaries from **[GitHub Releases](https://github.com/FadedRK/ZolaRK/releases)**:
- **Non-Jailbroken Sideload**: Download `ZolaRK_<version>.dylib` (or unzip `.zip`) and inject it into a decrypted Zalo IPA using Sideloadly, ESign, Feather, SideStore, or AltStore.
- **TrollStore**: Inject `ZolaRK.dylib` into Zalo (via TrollFools / ESign / Azule) and install permanently with TrollStore.
- **Rootless Jailbreak (`iphoneos-arm64`)**: Install `ZolaRK_<version>_rootless.deb` via Sileo / Zebra / Filza, then respring and relaunch Zalo.
- **Rootful Jailbreak (`iphoneos-arm`)**: Install `ZolaRK_<version>_rootful.deb` via Cydia / Sileo / Filza, then respring and relaunch Zalo.

### Free Telegram Auto-Activation
ZolaRK is **100% free** (commercial resale is strictly prohibited):
1. Copy your Device Code (`ZRK-XXXX-XXXX`) from the activation card or `ZolaRK Settings -> About ZolaRK -> Authorization`.
2. Join the official Telegram group: [@zolark66](https://t.me/zolark66).
3. Direct-message your Device Code to [@zolark_bot](https://t.me/zolark_bot) to authorize instantly.
4. Return to Zalo and tap **Refresh Verification** (includes a 7-day signed offline cache).

---

## Community & Links
- **Releases**: https://github.com/FadedRK/ZolaRK/releases
- **Telegram Group**: https://t.me/zolark66 (`@zolark66`)
- **Activation Bot**: https://t.me/zolark_bot (`@zolark_bot`)
- **Updates Channel**: https://t.me/zolark6 (`@zolark6`)
