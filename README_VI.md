# ZolaRK

[中文](./README.md) | [Tiếng Việt](./README_VI.md)

Tweak mở rộng tính năng toàn diện dành cho Zalo trên iOS (`vn.com.vng.zingalo`). Được viết hoàn toàn bằng Objective-C Runtime thuần, **không phụ thuộc Substrate / ElleKit**, hỗ trợ kiến trúc `arm64` / `arm64e`, tương thích hoàn hảo với môi trường không Jailbreak (TrollStore / TrollFools) và Jailbreak Rootless.

> Phiên bản hiện tại: **`v1.0.0`** (Phát hành chính thức đầu tiên)

## Tính năng chính

- **Chống thu hồi tin nhắn (Văn bản & Đa phương tiện)**
  - Ngăn chặn thu hồi tin nhắn văn bản, nhãn dán (sticker), tin nhắn thoại, tệp tin, hình ảnh và video trong cả chat cá nhân lẫn nhóm; tùy chọn bật/tắt hiển thị tin nhắn do chính mình thu hồi.
  - Tin nhắn văn bản giữ nguyên nội dung gốc kèm thẻ thông báo thu hồi; sticker/thoại/tệp/ảnh vẫn hiển thị và phát bình thường kèm huy hiệu **Đã thu hồi** gọn gàng, lưu giữ ngay cả sau khi khởi động lại.
- **Gửi gói giọng nói (Voice Pack) nguyên bản & Tùy chỉnh thời lượng**
  - Tích hợp lối vào **Voice Pack** trong menu **`+`** của khung chat, hỗ trợ nhập tệp âm thanh đơn (`mp3 / m4a / wav / caf / aac / aif / aiff`) và giải nén hàng loạt từ `.zip`, hỗ trợ nghe thử và vuốt xóa.
  - Chèn luồng PCM thời gian thực qua `AVAudioSinkNode` kết hợp đẩy khung hình tốc độ cao đi qua bộ mã hóa AAC và luồng tải lên gốc của Zalo, gửi trọn vẹn độ dài tệp và tự động khôi phục micro thật sau khi gửi.
  - Hỗ trợ tùy chỉnh thời lượng hiển thị của tin nhắn thoại (áp dụng đồng nhất cho cả ghi âm micro thường và Voice Pack khi bật).
- **🤡 Chế độ Chú hề (Chỉnh sửa nội dung tin nhắn cục bộ)**
  - Nhấn giữ bất kỳ bong bóng tin nhắn văn bản nào của mình hoặc đối phương, chọn **🤡 Chú hề** để sửa nội dung hiển thị cục bộ nhiều dòng, tự động tính lại chiều cao bong bóng ngay lập tức và giữ nguyên sau khi khởi động lại.
  - Tự động lưu bản gốc để khôi phục tức thì không cần khởi động lại, kèm nút xóa nhanh toàn bộ bản sửa trong phần cài đặt.
- **Trả lời tự động bằng AI (Chuẩn OpenAI)**
  - Hỗ trợ quản lý nhiều nhà cung cấp tương thích OpenAI (tự động xử lý hậu tố `/v1/chat/completions`), mã hóa lưu trữ API Key trong **iOS Keychain** (không bao giờ hiển thị lại khóa dạng văn bản thuần).
  - Tự động chuyển sang nhà cung cấp dự phòng khi gặp lỗi; tự động tạm dừng nhà cung cấp bị lỗi xác thực HTTP `401/403` cho đến khi cập nhật khóa hoặc kiểm tra hỏi đáp thành công.
  - Chống kích hoạt nhầm khi khởi động lạnh / đồng bộ tin nhắn ngoại tuyến, mặc định chế độ **Danh sách trắng an toàn** (không trả lời ai khi danh sách trống), hỗ trợ tìm kiếm chọn bạn bè, công tắc nhóm độc lập (bao gồm chỉ trả lời khi `@tôi`), đọc ngữ cảnh gần đây và gửi ngầm ở nền.
- **Việt/Trung/Anh đa ngôn ngữ, Giao diện iOS tối giản & Tùy biến chủ đề**
  - Việt hóa / Trung hóa sâu các thành phần giao diện, văn bản định dạng và thời gian tương đối động; chuyển đổi nhanh Tiếng Trung / Tiếng Việt / Tiếng Anh.
  - Bảng cài đặt **ZolaRK** tối giản chuẩn iOS 4 phân nhóm (biểu tượng SF Symbol đồng nhất, tự động thích ứng thanh trạng thái Sáng/Tối) cùng bộ tùy biến bong bóng và nền trò chuyện.

## Hướng dẫn cài đặt

Truy cập mục [Releases](https://github.com/FadedRK/ZolaRK/releases) và tải tệp phù hợp với thiết bị của bạn:

### Cách 1: TrollStore / TrollFools (Không cần Jailbreak, tải `.dylib`)
1. Cài đặt Zalo bản chính thức từ App Store.
2. Tải `ZolaRK.dylib`, mở **TrollFools** và chọn **Zalo** trong danh sách ứng dụng.
3. Chọn **Inject**, chọn tệp `ZolaRK.dylib`, sau đó đóng hoàn toàn Zalo chạy ngầm và mở lại.
4. Thiết bị không có TrollStore có thể dùng Sideloadly / ESign / Feather để chèn `ZolaRK.dylib` vào tệp `.ipa` Zalo đã giải mã rồi ký và cài đặt.

### Cách 2: Thiết bị đã Jailbreak (Tải gói `.deb`)
- **Jailbreak Rootless** (Dopamine / palera1n Rootless, iOS 15+): Tải `ZolaRK_v1.0.0_rootless.deb` (`iphoneos-arm64`), cài đặt qua Sileo / Zebra và Respring.
- **Jailbreak Rootful** (palera1n Rootful / checkra1n / unc0ver...): Tải `ZolaRK_v1.0.0_rootful.deb` (`iphoneos-arm`), cài đặt qua Sileo / Zebra / Cydia và Respring.

## Hướng dẫn sử dụng

- **Cài đặt Tweak**: Mở Cài đặt của Zalo, nhấn **ZolaRK** ở góc trên bên phải để quản lý chống thu hồi, tăng cường giọng nói, AI tự trả lời, Chế độ Chú hề, chủ đề và ngôn ngữ.
- **Nhập và gửi Voice Pack**: Nhấn **`+`** trong khung chat -> chọn **Voice Pack** -> nhập tệp âm thanh hoặc `.zip` (lưu tại `Application Support/ZolaCN/VoicePacks/`) -> chọn tệp và gửi.
- **Chế độ Chú hề**: Nhấn giữ tin nhắn văn bản -> chọn **🤡 Chú hề** (nếu menu quá 12 mục, vuốt sang trang 2) -> nhập nội dung mới và lưu.
- **Trả lời tự động AI**: Vào **ZolaRK -> Trả lời tự động AI** -> thêm nhà cung cấp và chạy **Kiểm tra hỏi đáp** -> chọn bạn bè trong **Danh sách trắng** rồi bật công tắc chính.

## Biên dịch thủ công

Yêu cầu cài đặt sẵn [Theos](https://theos.dev/) và iOS 15+ SDK:

```bash
python3 dylib/build_embed.py
cd dylib
make FINALPACKAGE=1
```

Tệp xuất ra nằm tại `dylib/.theos/obj/ZolaRK.dylib`.

## Tuyên bố miễn trừ trách nhiệm

Dự án này chỉ phục vụ mục đích nghiên cứu kỹ thuật dịch ngược iOS và học tập cá nhân, không có bất kỳ mối liên hệ nào với VNG Corporation hay Zalo. Vui lòng tuân thủ pháp luật địa phương và điều khoản sử dụng của nền tảng; mọi hậu quả phát sinh từ việc sử dụng dự án do người dùng tự chịu trách nhiệm.

## Cộng đồng & Kênh thông báo

- **Kênh Telegram**: [https://t.me/zolark6](https://t.me/zolark6)
- **Nhóm trao đổi Telegram**: [https://t.me/zolark66](https://t.me/zolark66)

## Giấy phép mã nguồn mở

Dự án được phát hành theo giấy phép [GNU General Public License v3.0 (GPL-3.0)](./LICENSE).
