#include "taskbar_manager.h"

#include "resource.h"

#include <gdiplus.h>

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#ifndef WM_DWMSENDICONICTHUMBNAIL
#define WM_DWMSENDICONICTHUMBNAIL 0x0323
#endif
#ifndef WM_DWMSENDICONICLIVEPREVIEWBITMAP
#define WM_DWMSENDICONICLIVEPREVIEWBITMAP 0x0326
#endif

namespace {

constexpr int kPrevButtonId = 101;
constexpr int kToggleButtonId = 102;
constexpr int kNextButtonId = 103;

constexpr int kIconPrev = 0;
constexpr int kIconToggle = 1;
constexpr int kIconNext = 2;

// 三个字形都在白色上画：任务栏按钮的底色由系统画（深色 / 浅色主题都一样），
// 所以图标本身只用纯白形状，不跟应用配色走
constexpr BYTE kIconAlpha = 255;

/// 诊断用：DWM 预览的收发记到 `%TEMP%\lamp_taskbar.log`（设 `LAMP_TASKBAR_LOG=1` 才开）
void LogTaskbar(const char* format, ...) {
  static const bool enabled = [] {
    wchar_t buf[8] = {};
    return GetEnvironmentVariableW(L"LAMP_TASKBAR_LOG", buf, 8) == 1 &&
           buf[0] == L'1';
  }();
  if (!enabled) return;

  char path[MAX_PATH] = {};
  if (GetTempPathA(MAX_PATH, path) == 0) return;
  strcat_s(path, "lamp_taskbar.log");
  FILE* file = nullptr;
  if (fopen_s(&file, path, "a") != 0 || file == nullptr) return;
  SYSTEMTIME now = {};
  GetLocalTime(&now);
  std::fprintf(file, "[%02d:%02d:%02d.%03d] ", now.wHour, now.wMinute,
               now.wSecond, now.wMilliseconds);
  va_list args;
  va_start(args, format);
  std::vfprintf(file, format, args);
  va_end(args);
  std::fputc('\n', file);
  std::fclose(file);
}

}  // namespace

TaskbarManager& TaskbarManager::GetInstance() {
  static TaskbarManager instance;
  return instance;
}

TaskbarManager::TaskbarManager() {
  Gdiplus::GdiplusStartupInput input;
  gdiplus_started_ = Gdiplus::GdiplusStartup(&gdiplus_token_, &input, nullptr) ==
                     Gdiplus::Status::Ok;
}

TaskbarManager::~TaskbarManager() {
  // 先放掉封面再关 GDI+：Bitmap 的析构要用到 GDI+ 的活句柄
  cover_.reset();
  if (icon_prev_) DestroyIcon(icon_prev_);
  if (icon_play_) DestroyIcon(icon_play_);
  if (icon_pause_) DestroyIcon(icon_pause_);
  if (icon_next_) DestroyIcon(icon_next_);
  if (taskbar_list_) taskbar_list_->Release();
  if (gdiplus_started_) Gdiplus::GdiplusShutdown(gdiplus_token_);
}

void TaskbarManager::Init(HWND hwnd, flutter::BinaryMessenger* messenger) {
  hwnd_ = hwnd;
  // 一开始就打开图标化表示，并且**只在这里**打开、之后不再关：这两个属性
  // 一旦在窗口显示后先设 FALSE 再设 TRUE，DWM 会一直用窗口截图，卡片就成了
  // 窗口比例的宽条（实测：清空封面关掉后再打开，连续悬停都是窗口缩略图）。
  EnableIconicPreview();
  // 任务栏就绪（或 Explorer 重启后）会广播这条注册消息
  wm_taskbar_button_created_ = RegisterWindowMessageW(L"TaskbarButtonCreated");
  CreateIcons();

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "lamp_player/taskbar",
      &flutter::StandardMethodCodec::GetInstance());
  RegisterMethodChannel();

  // 平台线程上可能已经有人初始化过 COM：换个套间模型会返回
  // RPC_E_CHANGED_MODE，那就直接用现有的套间，不必也不能配对 Uninitialize
  CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  HRESULT hr = CoCreateInstance(CLSID_TaskbarList, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&taskbar_list_));
  if (SUCCEEDED(hr) && taskbar_list_ != nullptr) {
    if (FAILED(taskbar_list_->HrInit())) {
      taskbar_list_->Release();
      taskbar_list_ = nullptr;
    }
  }

  // 这里不垫图：DWM 第一次来要之前不知道它给多大，硬推会被尺寸校验拒掉。
  // 它第一次请求时就会拿到方图（没有封面画应用图标），卡片从一开头就是方的。
}

void TaskbarManager::RegisterMethodChannel() {
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();
        if (method == "clearCover") {
          ClearCover();
          result->Success();
          return;
        }
        if (method == "setCover") {
          const flutter::EncodableMap* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Error("INVALID_ARGS", "setCover 需要 bytes");
            return;
          }
          auto it = args->find(flutter::EncodableValue("bytes"));
          if (it == args->end()) {
            result->Error("INVALID_ARGS", "setCover 需要 bytes");
            return;
          }
          const std::vector<uint8_t>* bytes =
              std::get_if<std::vector<uint8_t>>(&it->second);
          if (bytes == nullptr) {
            result->Error("INVALID_ARGS", "bytes 类型不对");
            return;
          }
          SetCover(*bytes);
          result->Success();
          return;
        }
        if (method != "setButtons") {
          result->NotImplemented();
          return;
        }
        const flutter::EncodableMap* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        bool playing = false;
        bool visible = true;
        if (args != nullptr) {
          auto it = args->find(flutter::EncodableValue("isPlaying"));
          if (it != args->end()) {
            const bool* value = std::get_if<bool>(&it->second);
            if (value != nullptr) playing = *value;
          }
          it = args->find(flutter::EncodableValue("visible"));
          if (it != args->end()) {
            const bool* value = std::get_if<bool>(&it->second);
            if (value != nullptr) visible = *value;
          }
        }
        is_playing_ = playing;
        visible_ = visible;
        has_request_ = true;
        ApplyButtons();
        result->Success();
      });
}

void TaskbarManager::ApplyButtons() {
  if (taskbar_list_ == nullptr || hwnd_ == nullptr) return;

  THUMBBUTTON buttons[3] = {};
  const THUMBBUTTONFLAGS flags = visible_ ? THBF_ENABLED : THBF_HIDDEN;

  buttons[0].dwMask = THB_ICON | THB_FLAGS | THB_TOOLTIP;
  buttons[0].iId = kPrevButtonId;
  buttons[0].hIcon = icon_prev_;
  buttons[0].dwFlags = flags;
  wcscpy_s(buttons[0].szTip, _countof(buttons[0].szTip), L"上一首");

  buttons[1].dwMask = THB_ICON | THB_FLAGS | THB_TOOLTIP;
  buttons[1].iId = kToggleButtonId;
  buttons[1].hIcon = is_playing_ ? icon_pause_ : icon_play_;
  buttons[1].dwFlags = flags;
  wcscpy_s(buttons[1].szTip, _countof(buttons[1].szTip),
           is_playing_ ? L"暂停" : L"播放");

  buttons[2].dwMask = THB_ICON | THB_FLAGS | THB_TOOLTIP;
  buttons[2].iId = kNextButtonId;
  buttons[2].hIcon = icon_next_;
  buttons[2].dwFlags = flags;
  wcscpy_s(buttons[2].szTip, _countof(buttons[2].szTip), L"下一首");

  if (!buttons_added_) {
    if (SUCCEEDED(taskbar_list_->ThumbBarAddButtons(hwnd_, 3, buttons))) {
      buttons_added_ = true;
    }
    return;
  }
  taskbar_list_->ThumbBarUpdateButtons(hwnd_, 3, buttons);
}

void TaskbarManager::CreateIcons() {
  icon_prev_ = MakeIcon(kIconPrev, false);
  icon_play_ = MakeIcon(kIconToggle, false);
  icon_pause_ = MakeIcon(kIconToggle, true);
  icon_next_ = MakeIcon(kIconNext, false);
}

HICON TaskbarManager::MakeIcon(int kind, bool paused) {
  int size = GetSystemMetrics(SM_CXSMICON);
  if (size <= 0) size = 20;

  Gdiplus::Bitmap bitmap(size, size, PixelFormat32bppARGB);
  Gdiplus::Graphics graphics(&bitmap);
  graphics.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
  graphics.Clear(Gdiplus::Color(0, 0, 0, 0));

  Gdiplus::SolidBrush brush(Gdiplus::Color(kIconAlpha, 255, 255, 255));
  const Gdiplus::REAL w = static_cast<Gdiplus::REAL>(size);
  const Gdiplus::REAL h = static_cast<Gdiplus::REAL>(size);

  if (kind == kIconPrev) {
    const Gdiplus::PointF left[3] = {
        Gdiplus::PointF(w * 0.46f, h * 0.22f),
        Gdiplus::PointF(w * 0.10f, h * 0.50f),
        Gdiplus::PointF(w * 0.46f, h * 0.78f)};
    graphics.FillPolygon(&brush, left, 3);
    const Gdiplus::PointF right[3] = {
        Gdiplus::PointF(w * 0.86f, h * 0.22f),
        Gdiplus::PointF(w * 0.50f, h * 0.50f),
        Gdiplus::PointF(w * 0.86f, h * 0.78f)};
    graphics.FillPolygon(&brush, right, 3);
  } else if (kind == kIconToggle) {
    if (paused) {
      graphics.FillRectangle(&brush, w * 0.24f, h * 0.20f, w * 0.20f, h * 0.60f);
      graphics.FillRectangle(&brush, w * 0.56f, h * 0.20f, w * 0.20f, h * 0.60f);
    } else {
      const Gdiplus::PointF triangle[3] = {
          Gdiplus::PointF(w * 0.26f, h * 0.18f),
          Gdiplus::PointF(w * 0.84f, h * 0.50f),
          Gdiplus::PointF(w * 0.26f, h * 0.82f)};
      graphics.FillPolygon(&brush, triangle, 3);
    }
  } else {
    const Gdiplus::PointF left[3] = {
        Gdiplus::PointF(w * 0.14f, h * 0.22f),
        Gdiplus::PointF(w * 0.50f, h * 0.50f),
        Gdiplus::PointF(w * 0.14f, h * 0.78f)};
    graphics.FillPolygon(&brush, left, 3);
    const Gdiplus::PointF right[3] = {
        Gdiplus::PointF(w * 0.54f, h * 0.22f),
        Gdiplus::PointF(w * 0.90f, h * 0.50f),
        Gdiplus::PointF(w * 0.54f, h * 0.78f)};
    graphics.FillPolygon(&brush, right, 3);
  }

  HICON icon = nullptr;
  if (bitmap.GetHICON(&icon) != Gdiplus::Status::Ok) return nullptr;
  return icon;
}

void TaskbarManager::SetCover(const std::vector<uint8_t>& bytes) {
  if (bytes.empty() || hwnd_ == nullptr) return;

  // 走内存流解码而不是 `Bitmap::FromFile`：后者会把封面文件一直锁住，
  // 用户改封面 / 删文件时就被我们挡着了
  HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes.size());
  if (memory == nullptr) return;
  void* buffer = GlobalLock(memory);
  if (buffer == nullptr) {
    GlobalFree(memory);
    return;
  }
  memcpy(buffer, bytes.data(), bytes.size());
  GlobalUnlock(memory);

  IStream* stream = nullptr;
  if (CreateStreamOnHGlobal(memory, TRUE, &stream) != S_OK) {
    GlobalFree(memory);
    return;
  }
  std::unique_ptr<Gdiplus::Bitmap> decoded(
      new Gdiplus::Bitmap(stream, FALSE));
  stream->Release();
  if (decoded->GetLastStatus() != Gdiplus::Status::Ok) return;

  cover_ = std::move(decoded);
  // 换了图必须让 DWM 丢掉手上那张：它不会自己发现封面变了，卡片会一直停在
  // 上一张（启动时就是图标占位图）。
  PushBitmaps();
  LogTaskbar("setCover bytes=%zu size=%dx%d", bytes.size(),
             cover_ ? static_cast<int>(cover_->GetWidth()) : 0,
             cover_ ? static_cast<int>(cover_->GetHeight()) : 0);
}

void TaskbarManager::ClearCover() {
  cover_.reset();
  LogTaskbar("clearCover");
  if (hwnd_ == nullptr) return;
  // 只换图、不关图标化表示：关了就再也开不回来（见 Init 的注释）
  PushBitmaps();
}

/// 换 / 撤封面后让 DWM 丢掉手上的旧图，并立刻补一张新的。
///
/// 不失效的话，卡片会一直停在换曲前那张（启动时就是图标占位图），直到用户
/// 移开鼠标再悬停一次。失效之后 DWM 还会再发真实请求，那条会按当时的封面
/// 重画一遍，两条路画出来的东西一样。
void TaskbarManager::PushBitmaps() {
  if (hwnd_ == nullptr) return;

  DwmInvalidateIconicBitmaps(hwnd_);
  LogTaskbar("invalidate iconic");

  // 预览（AeroPeek）不在消息外推：作废之后 DWM 会自己来要，那条处理里交的是
  // 窗口正中的方封面。
  //
  // 缩略图得推，而且尺寸必须按上次请求给的上限来 —— 超过就会被 E_INVALIDARG
  // 拒掉（200×200 对 179 高的框就是这样被拒的）。还没收到过请求时不知道上限，
  // 就等 DWM 自己来要。
  if (thumb_max_width_ <= 0 || thumb_max_height_ <= 0) return;

  const int side = (std::min)(thumb_max_width_, thumb_max_height_);
  HBITMAP thumb = RenderCanvas(side, side);
  if (thumb == nullptr) return;
  const HRESULT hr = DwmSetIconicThumbnail(hwnd_, thumb, 0);
  DeleteObject(thumb);
  LogTaskbar("push thumbnail side=%d cover=%d hr=%08lX", side,
             cover_ != nullptr ? 1 : 0, hr);

  // 收下就直接生效。万一某些系统版本只认「处理请求期间」的调用，就自己发一条
  // 请求补上：lparam 按真实消息的打包顺序还原（LOWORD = 高，HIWORD = 宽）
  if (FAILED(hr)) {
    PostMessage(hwnd_, WM_DWMSENDICONICTHUMBNAIL, 0,
                MAKELPARAM(thumb_max_height_, thumb_max_width_));
    LogTaskbar("push thumbnail refused, fall back to self post");
  }
}

void TaskbarManager::EnableIconicPreview() {
  if (hwnd_ == nullptr) return;
  const BOOL value = TRUE;
  DwmSetWindowAttribute(hwnd_, DWMWA_FORCE_ICONIC_REPRESENTATION, &value,
                        sizeof(value));
  DwmSetWindowAttribute(hwnd_, DWMWA_HAS_ICONIC_BITMAP, &value,
                        sizeof(value));
}

namespace {

/// 把封面（没有封面时用应用图标）等比铺满 [box].
///
/// 没有封面也必须画点什么：一旦把「图标化表示」关掉，DWM 就退回窗口截图，
/// 悬停卡片会变成窗口那么宽（见 [TaskbarManager::EnableIconicPreview]）。
void DrawArt(Gdiplus::Graphics& graphics, Gdiplus::Image* cover, HWND hwnd,
             const Gdiplus::RectF& box) {
  if (box.Width < 1.0f || box.Height < 1.0f) {
    return;
  }
  graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);

  if (cover != nullptr) {
    const Gdiplus::REAL source_w = static_cast<Gdiplus::REAL>(cover->GetWidth());
    const Gdiplus::REAL source_h =
        static_cast<Gdiplus::REAL>(cover->GetHeight());
    if (source_w < 1.0f || source_h < 1.0f) {
      return;
    }
    // 铺满盒子：按盒子的比例从封面中心裁一块（非方图不会变扁，也不会留边）
    const Gdiplus::REAL target_ratio = box.Width / box.Height;
    Gdiplus::REAL src_w = source_w;
    Gdiplus::REAL src_h = source_h;
    if (source_w / source_h > target_ratio) {
      src_w = source_h * target_ratio;
    } else {
      src_h = source_w / target_ratio;
    }
    graphics.DrawImage(cover, box, (source_w - src_w) / 2.0f,
                       (source_h - src_h) / 2.0f, src_w, src_h,
                       Gdiplus::UnitPixel);
    return;
  }

  // 占位：应用图标画在盒子中央，占短边的九成
  const int icon_side = (std::max)(
      16, static_cast<int>((std::min)(box.Width, box.Height) * 0.9f));
  HICON icon = static_cast<HICON>(LoadImageW(
      GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      icon_side, icon_side, LR_SHARED));
  if (icon == nullptr && hwnd != nullptr) {
    icon = reinterpret_cast<HICON>(SendMessageW(hwnd, WM_GETICON, ICON_BIG, 0));
  }
  if (icon == nullptr) {
    return;
  }
  Gdiplus::Bitmap icon_bitmap(icon);
  if (icon_bitmap.GetLastStatus() != Gdiplus::Status::Ok) {
    return;
  }
  graphics.DrawImage(&icon_bitmap,
                     Gdiplus::RectF(box.X + (box.Width - icon_side) / 2.0f,
                                    box.Y + (box.Height - icon_side) / 2.0f,
                                    static_cast<Gdiplus::REAL>(icon_side),
                                    static_cast<Gdiplus::REAL>(icon_side)));
}

}  // namespace

HBITMAP TaskbarManager::RenderCanvas(int width, int height) {
  if (width <= 0 || height <= 0) return nullptr;

  BITMAPINFO info = {};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = width;
  info.bmiHeader.biHeight = -height;  // 负高度 = 自顶向下
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;

  void* bits = nullptr;
  HBITMAP bitmap_handle =
      CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (bitmap_handle == nullptr || bits == nullptr) {
    if (bitmap_handle != nullptr) DeleteObject(bitmap_handle);
    return nullptr;
  }

  {
    Gdiplus::Bitmap canvas(width, height, width * 4, PixelFormat32bppARGB,
                           static_cast<BYTE*>(bits));
    Gdiplus::Graphics graphics(&canvas);
    graphics.Clear(Gdiplus::Color(255, 26, 24, 22));
    DrawArt(graphics, cover_.get(), hwnd_,
            Gdiplus::RectF(0.0f, 0.0f, static_cast<Gdiplus::REAL>(width),
                           static_cast<Gdiplus::REAL>(height)));
  }

  GdiFlush();
  return bitmap_handle;
}

std::optional<LRESULT> TaskbarManager::HandleWindowMessage(HWND hwnd, UINT message,
                                                           WPARAM wparam,
                                                           LPARAM lparam) {
  if (wm_taskbar_button_created_ != 0 &&
      message == wm_taskbar_button_created_) {
    // 任务栏刚建好（或 Explorer 重启）：旧按钮已经跟着一起没了，重新 Add
    buttons_added_ = false;
    if (has_request_) ApplyButtons();
    return 0;
  }

  if (message == WM_COMMAND && HIWORD(wparam) == THBN_CLICKED) {
    const int id = LOWORD(wparam);
    const char* action = nullptr;
    if (id == kPrevButtonId) {
      action = "prev";
    } else if (id == kToggleButtonId) {
      action = "toggle";
    } else if (id == kNextButtonId) {
      action = "next";
    }
    if (action != nullptr && channel_) {
      channel_->InvokeMethod(
          "onButtonClick",
          std::make_unique<flutter::EncodableValue>(std::string(action)));
      return 0;
    }
  }

  // 系统要缩略图：交一张方图
  if (message == WM_DWMSENDICONICTHUMBNAIL) {
    // DWM 给的框是窗口比例（实测 lo=179 / hi=300），但卡片是照交上去这张图的
    // 比例排版的，只交方图卡片就是方的。尺寸不能超过这两个上限，超了
    // `DwmSetIconicThumbnail` 直接 E_INVALIDARG —— 之前推 200×200 对 179 高的
    // 框就是这样被拒的。顺手把上限记下来：换曲时在消息外主动推也得按它出图。
    //
    // 两个字的打包顺序：文档写 HIWORD 宽 / LOWORD 高，实际拿到 lo=179 /
    // hi=300，所以两个值都取到，不依赖顺序。
    int max_width = HIWORD(lparam);
    int max_height = LOWORD(lparam);
    if (max_width <= 0) max_width = 200;
    if (max_height <= 0) max_height = 200;
    thumb_max_width_ = max_width;
    thumb_max_height_ = max_height;

    const int side = (std::min)(max_width, max_height);
    HBITMAP bitmap = RenderCanvas(side, side);
    if (bitmap != nullptr) {
      const HRESULT hr = DwmSetIconicThumbnail(hwnd, bitmap, 0);
      DeleteObject(bitmap);
      LogTaskbar("thumb req lo=%d hi=%d side=%d cover=%d hr=%08lX",
                 LOWORD(lparam), HIWORD(lparam), side,
                 cover_ != nullptr ? 1 : 0, hr);
      return 0;
    }
    LogTaskbar("thumb req lo=%d hi=%d render failed (cover=%d)",
               LOWORD(lparam), HIWORD(lparam), cover_ != nullptr ? 1 : 0);
  }

  if (message == WM_DWMSENDICONICLIVEPREVIEWBITMAP) {
    // 悬停卡片 / AeroPeek：**永远**交一块方封面，不去抓窗口。
    //
    // 抓窗口那张是窗口比例（宽），而卡片是按交上去这张图的比例排版的 ——
    // 窗口可见时悬停就会看到一张窗口那么宽的长条。日志里能直接看出来：
    // 抓屏那次 `livepreview capture hr=0` 之后卡片就变宽了。
    RECT area = {};
    WINDOWPLACEMENT placement = {};
    placement.length = sizeof(WINDOWPLACEMENT);
    if (GetWindowPlacement(hwnd, &placement)) {
      area = placement.rcNormalPosition;
    } else if (!GetWindowRect(hwnd, &area)) {
      return std::nullopt;
    }
    const int window_width = area.right - area.left;
    const int window_height = area.bottom - area.top;
    if (window_width <= 0 || window_height <= 0) {
      return std::nullopt;
    }
    // 正方形封面摆在窗口正中。
    //
    // 位图按窗口尺寸的那套给：DWM 按窗口解释这张图，小方图 + 居中偏移正好
    // 落在窗口中间；直接把窗口尺寸交上去，卡片会被撑成窗口那么宽。
    const int side = (std::min)(window_width, window_height);
    HBITMAP bitmap = RenderCanvas(side, side);
    if (bitmap != nullptr) {
      POINT offset = {(window_width - side) / 2, (window_height - side) / 2};
      const HRESULT hr =
          DwmSetIconicLivePreviewBitmap(hwnd, bitmap, &offset, 0);
      DeleteObject(bitmap);
      LogTaskbar("livepreview cover window=%dx%d side=%d cover=%d hr=%08lX",
                 window_width, window_height, side,
                 cover_ != nullptr ? 1 : 0, hr);
      return 0;
    }
    LogTaskbar("livepreview %dx%d render failed", window_width, window_height);
  }

  // 任务栏会在窗口销毁时把按钮一起收走，其它消息不需要这里管
  if (message == WM_DESTROY && buttons_added_) {
    buttons_added_ = false;
  }
  return std::nullopt;
}
