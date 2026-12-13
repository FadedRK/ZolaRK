# ZolaRK

**Zalo iOS 全功能增强插件 · Tiện ích mở rộng toàn diện cho Zalo iOS · All-in-One Enhancement Tweak for Zalo on iOS**

[![Latest Release](https://img.shields.io/github/v/release/FadedRK/ZolaRK?label=Latest%20Release&color=0a84ff)](https://github.com/FadedRK/ZolaRK/releases)
[![Telegram Group](https://img.shields.io/badge/Telegram-@zolark66-26A5E4?logo=telegram)](https://t.me/zolark66)
[![Activation Bot](https://img.shields.io/badge/Activation%20Bot-@zolark__bot-26A5E4?logo=telegram)](https://t.me/zolark_bot)
[![Updates Channel](https://img.shields.io/badge/Updates-@zolark6-26A5E4?logo=telegram)](https://t.me/zolark6)

> **下载最新版本 / Tải phiên bản mới nhất / Download Latest Release:**
> 👉 **[GitHub Releases](https://github.com/FadedRK/ZolaRK/releases)**

---

## 中文介绍

**ZolaRK** 是一款面向 iOS 版 Zalo 的全功能增强插件。采用纯原生 Objective-C Runtime 与系统框架构建，**零 CydiaSubstrate / ElleKit 依赖**，全面兼容 **iOS 17 / 18 / 26+**（支持非越狱自签 IPA、TrollStore、Rootless 与 Rootful 越狱），内置 **中文 / Tiếng Việt / English** 三语界面与深浅色模式自适应。

### 主要功能

#### 1. 聊天与隐私
- **消息防撤回**：拦截单聊与群聊中的文字、图片、贴图、语音及文件撤回，支持防撤回历史记录查看与自动转存至「我的云端」。
- **关键词自动回复**：支持按关键字或正则表达式自动回复私聊与群聊，提供多条随机文案、拟人延迟与冷却保护。
- **消息增强与定时撤回**：文本消息时间精确显示到秒（`HH:mm:ss`）、对方活跃时间显示具体日期与秒、小丑模式（本地编辑消息内容）、长按消息「+1 复读」、定时自动撤回（倒计时 / 指定时间）。
- **本地扩展置顶会话**：突破原生置顶数量限制，自由管理本地置顶会话列表。
- **隐私隐身控制**：隐藏已读回执、隐藏送达回执、隐藏正在输入状态、匿名查看 Story、截屏隐身模式。
- **加密锁定与防窥**：聊天加锁（密码 / Face ID）、隐写加密聊天（StegoChat）、一键防窥打码（隐藏头像/昵称/消息摘要）、多任务后台模糊遮罩。

#### 2. 媒体与实用工具
- **Story 与个人主页动态高清下载**：原画质保存图片与视频，保留 `@昵称_类型_时间[_位置]_Zalo` 命名并写入真实 EXIF / 视频元数据；支持将**图片 Story + 背景音乐**合成标准 MP4 视频。
- **双向语音消息下载**：无论自己发送还是对方发送的语音消息，均可在长按菜单一键导出保存。
- **通话录音备份**：支持通话自动录音与本地回放管理，提供联系人白名单/黑名单策略。
- **语音包与语音增强**：本地语音包发送、自定义语音气泡时长、TTS 文字转语音发送、Live Photo 实况照片转 GIF。
- **虚拟视频（视频通话替换画面）**：使用本地视频无缝循环替换视频通话摄像头画面，默认智能避开扫一扫，支持方向旋转与水平镜像翻转。
- **虚拟定位（Fake GPS）**：基于原生地图选点、地点搜索与坐标收藏，支持静态定点微漂移以及规划真实道路轨迹的**移动路线模拟**（适配实时位置共享）。
- **AI 智能回复**：支持自动回复与长按消息手动触发，兼容 OpenAI / Gemini / FastGPT 等自定义接口。
- **效率小工具**：拨打通话前二次确认、双击消息气泡快速复制文字、前台保持屏幕常亮。

#### 3. 外观与主题美化
- **iOS 26 风格悬浮液态玻璃（Liquid Glass）**：悬浮胶囊底栏、悬浮顶栏与通透输入栏，支持 0%～100% 磨砂透明度自由调节。
- **大圆角卡片与视觉定制**：大曲率连续圆角卡片 UI、强制浅色/深色模式、全局字体大小缩放。
- **个性化装扮**：自定义己方/对方聊天气泡、全局全屏聊天背景壁纸、本地备注好友头像（支持一键全部还原）。

#### 4. 界面精简（隐藏项）
- 屏蔽聊天列表、动态与 Story 广告位，隐藏 Media Box 与 zCloud 推广入口。
- 自定义隐藏底部标签栏（自动居中重排）、隐藏顶部状态栏、自动隐藏底部 Home 条。

#### 5. 全局搜索与便捷体验
- **设置页全局功能搜索**：覆盖全部功能开关与子页面，支持中 / 越 / 英三语、别名及越南语无音调模糊搜索，结果行内可直接切换开关。
- **配置管理与快捷呼出**：支持 JSON 配置一键导出/导入备份，提供三指双击与长按底部「个人」Tab 快捷呼出设置入口。

### 安装方式
前往 **[Releases 页面](https://github.com/FadedRK/ZolaRK/releases)** 下载对应文件：

| 环境 | 下载文件 | 安装说明 |
| :--- | :--- | :--- |
| **非越狱自签 IPA** | `ZolaRK_<版本>.dylib`（或 `.zip`） | 使用 Sideloadly / ESign / Feather / SideStore / AltStore 注入已砸壳 Zalo IPA 并签名安装 |
| **TrollStore 巨魔** | `ZolaRK_<版本>.dylib`（或 `.zip`） | 使用 TrollFools / ESign / Azule 注入 Zalo 后通过 TrollStore 永久安装 |
| **Rootless 越狱**（Dopamine / palera1n） | `ZolaRK_<版本>_rootless.deb`（`iphoneos-arm64`） | 通过 Sileo / Zebra / Filza 安装后注销（Respring）并重启 Zalo |
| **Rootful 越狱** | `ZolaRK_<版本>_rootful.deb`（`iphoneos-arm`） | 通过 Cydia / Sileo / Filza 安装后注销（Respring）并重启 Zalo |

### 免费电报群自动授权
ZolaRK **完全免费**，严禁付费倒卖：
1. 打开 Zalo，在激活弹窗或 `ZolaRK 设置 -> 关于 ZolaRK -> 授权状态` 复制本机授权码 `ZRK-XXXX-XXXX`；
2. 加入官方 Telegram 群：[@zolark66](https://t.me/zolark66)；
3. 私聊 [@zolark_bot](https://t.me/zolark_bot) 发送授权码完成自动绑定，返回 Zalo 点击「刷新验证」即可解锁全部功能（支持 7 天离线缓存）。

---

## Tiếng Việt — Giới thiệu

**ZolaRK** là tiện ích mở rộng toàn diện cho Zalo trên iOS, viết thuần bằng Objective-C Runtime và framework gốc của Apple (**không phụ thuộc CydiaSubstrate / ElleKit**), tương thích **iOS 17 / 18 / 26+** (IPA tự ký không Jailbreak, TrollStore, Rootless & Rootful Jailbreak), hỗ trợ đầy đủ 3 ngôn ngữ **Tiếng Việt / 中文 / English**.

### Tính năng nổi bật
- **Trò chuyện & Quyền riêng tư**: Chống thu hồi tin nhắn (lịch sử & chuyển tiếp vào Cloud của tôi), Tự trả lời theo từ khóa/Regex, Hiện giây cho tin nhắn & thời gian hoạt động chi tiết, Chế độ Chú hề, `+1 Lặp lại`, Hẹn giờ tự động thu hồi, Mở rộng ghim cục bộ, Ẩn đã xem / đã nhận / đang nhập / xem Story ẩn danh / ẩn chụp màn hình, Khóa trò chuyện, StegoChat mã hóa ẩn, Chống nhìn trộm & Làm mờ đa nhiệm.
- **Đa phương tiện & Tiện ích**: Tải HD Story & Nhật ký giữ tên gốc + Metadata (ghép Story ảnh + nhạc nền thành MP4), Tải tin nhắn thoại 2 chiều, Ghi âm cuộc gọi, Gói giọng nói & tùy chỉnh thời lượng thoại, TTS văn bản thành giọng nói, Live Photo sang GIF, Video ảo thay camera gọi video, Fake GPS (chọn điểm cố định & mô phỏng lộ trình di chuyển), Trợ lý AI (OpenAI / Gemini / FastGPT), Xác nhận trước khi gọi, Chạm đúp sao chép & Giữ sáng màn hình.
- **Giao diện & Tinh gọn**: Hiệu ứng Kính lỏng nổi (Liquid Glass) chỉnh độ mờ 0%–100%, Thẻ bo góc lớn, Ép Sáng/Tối, Cỡ chữ toàn cục, Bong bóng & ảnh nền trò chuyện tùy chỉnh, Đổi avatar bạn bè cục bộ, Chặn quảng cáo / Media Box / zCloud, Ẩn tab dưới / thanh trạng thái / Home Bar và **Tìm kiếm toàn cục** (hỗ trợ tiếng Việt không dấu).

### Cài đặt & Kích hoạt miễn phí
- Tải tệp tương ứng tại **[GitHub Releases](https://github.com/FadedRK/ZolaRK/releases)** (`dylib`/`zip` cho Sideload & TrollStore; `_rootless.deb` cho Rootless `iphoneos-arm64`; `_rootful.deb` cho Rootful `iphoneos-arm`).
- Tham gia nhóm Telegram [@zolark66](https://t.me/zolark66) và gửi mã thiết bị `ZRK-XXXX-XXXX` cho bot [@zolark_bot](https://t.me/zolark_bot) để kích hoạt miễn phí tự động.

---

## English — Overview

**ZolaRK** is an all-in-one enhancement tweak for Zalo on iOS built purely with Objective-C Runtime and native Apple frameworks (**zero CydiaSubstrate / ElleKit dependency**), supporting **iOS 17 / 18 / 26+** across non-jailbroken sideloaded IPAs, TrollStore, Rootless, and Rootful jailbreaks with full **English / Tiếng Việt / 中文** localization.

### Feature Highlights
- **Chat & Privacy**: Anti-Recall (with history & My Cloud forwarding), Keyword/Regex Auto-Reply, Message Seconds & Exact Last Active Time, Clown Mode, `+1 Repeat`, Scheduled Auto-Recall, Unlimited Local Pinned Chats, Hide Read/Delivery/Typing/Anonymous Story/Screenshot Stealth, Lock Chat, StegoChat Encryption, Anti-Peek Masking & App Switcher Blur.
- **Media & Tools**: HD Story & Feeds Downloader (custom filename + EXIF/video metadata + Image+Music Story MP4 muxing), Two-Way Voice Note Downloader, Call Recording Backup, Voice Packs & Custom Voice Duration, TTS Voice, Live Photo to GIF, Virtual Video (looping camera replacement for video calls), Fake GPS (static pin & route movement simulation), AI Reply Assistant (OpenAI / Gemini / FastGPT), Confirm Before Call, Double-Tap Copy & Keep Screen Awake.
- **Appearance & Cleanup**: Floating Liquid Glass Chrome (0%–100% custom opacity), Continuous Rounded-Card UI, Force Light/Dark Mode, Font Scale, Custom Bubbles & Global Chat Wallpaper, Local Custom Friend Avatars, Ad / Media Box / zCloud Removal, Custom Hidden Tabs / Status Bar / Home Bar & **Global Settings Search** (with diacritic-insensitive Vietnamese matching).

### Installation & Free Activation
- Download the matching package from **[GitHub Releases](https://github.com/FadedRK/ZolaRK/releases)** (`dylib`/`zip` for Sideload & TrollStore; `_rootless.deb` for Rootless `iphoneos-arm64`; `_rootful.deb` for Rootful `iphoneos-arm`).
- Join [@zolark66](https://t.me/zolark66) and DM your Device Code (`ZRK-XXXX-XXXX`) to [@zolark_bot](https://t.me/zolark_bot) for instant free activation.
