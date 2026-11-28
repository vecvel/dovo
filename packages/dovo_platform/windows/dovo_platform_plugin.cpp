#include "dovo_platform_plugin.h"

#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <ole2.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <windowsx.h>

#include <algorithm>
#include <string>
#include <vector>

namespace dovo_platform {

namespace {

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      out.data(), len);
  return out;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return std::string();
  int len = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                static_cast<int>(wide.size()), nullptr, 0,
                                nullptr, nullptr);
  if (len <= 0) return std::string();
  std::string out(static_cast<size_t>(len), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()),
                      out.data(), len, nullptr, nullptr);
  return out;
}

std::vector<std::wstring> ReadStringList(const flutter::EncodableMap* args,
                                         const char* key) {
  std::vector<std::wstring> out;
  if (!args) return out;
  auto it = args->find(flutter::EncodableValue(key));
  if (it == args->end()) return out;
  const auto* list = std::get_if<flutter::EncodableList>(&it->second);
  if (!list) return out;
  for (const auto& item : *list) {
    if (const auto* s = std::get_if<std::string>(&item)) {
      if (!s->empty()) out.push_back(Utf8ToWide(*s));
    }
  }
  return out;
}

double ScaleFactor(HWND hwnd) {
  UINT dpi = GetDpiForWindow(hwnd);
  return dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
}

}  // namespace

class DovoDropTargetImpl final : public IDropTarget {
 public:
  DovoDropTargetImpl(
      HWND view_hwnd,
      flutter::MethodChannel<flutter::EncodableValue>* channel)
      : view_hwnd_(view_hwnd), channel_(channel) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppv = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }

  ULONG STDMETHODCALLTYPE Release() override {
    LONG count = InterlockedDecrement(&ref_count_);
    if (count == 0) {
      delete this;
    }
    return static_cast<ULONG>(count);
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data_obj, DWORD /*grfKeyState*/,
                                      POINTL pt, DWORD* pdwEffect) override {
    has_files_ = HasHDrop(data_obj);
    *pdwEffect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    if (has_files_ && channel_) {
      auto coords = ToLogicalClient(pt);
      channel_->InvokeMethod(
          "entered",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
              flutter::EncodableValue(coords.first),
              flutter::EncodableValue(coords.second),
          }));
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD /*grfKeyState*/, POINTL pt,
                                     DWORD* pdwEffect) override {
    *pdwEffect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    if (has_files_ && channel_) {
      auto coords = ToLogicalClient(pt);
      channel_->InvokeMethod(
          "updated",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
              flutter::EncodableValue(coords.first),
              flutter::EncodableValue(coords.second),
          }));
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (has_files_ && channel_) {
      channel_->InvokeMethod("exited", nullptr);
    }
    has_files_ = false;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data_obj, DWORD /*grfKeyState*/,
                                 POINTL pt, DWORD* pdwEffect) override {
    auto paths = ExtractPaths(data_obj);
    *pdwEffect = paths.empty() ? DROPEFFECT_NONE : DROPEFFECT_COPY;
    if (!paths.empty() && channel_) {
      auto coords = ToLogicalClient(pt);
      flutter::EncodableList encoded_paths;
      for (const auto& p : paths) {
        encoded_paths.push_back(flutter::EncodableValue(p));
      }
      flutter::EncodableMap payload{
          {flutter::EncodableValue("x"), flutter::EncodableValue(coords.first)},
          {flutter::EncodableValue("y"), flutter::EncodableValue(coords.second)},
          {flutter::EncodableValue("paths"), flutter::EncodableValue(std::move(encoded_paths))},
      };
      channel_->InvokeMethod(
          "dropped",
          std::make_unique<flutter::EncodableValue>(std::move(payload)));
    }
    has_files_ = false;
    return S_OK;
  }

  void ClearChannel() { channel_ = nullptr; }

 private:
  ~DovoDropTargetImpl() = default;

  std::pair<double, double> ToLogicalClient(POINTL pt) const {
    POINT client{pt.x, pt.y};
    ScreenToClient(view_hwnd_, &client);
    double scale = ScaleFactor(view_hwnd_);
    return {static_cast<double>(client.x) / scale,
            static_cast<double>(client.y) / scale};
  }

  static bool HasHDrop(IDataObject* data_obj) {
    if (!data_obj) return false;
    FORMATETC fmt{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    return data_obj->QueryGetData(&fmt) == S_OK;
  }

  static std::vector<std::string> ExtractPaths(IDataObject* data_obj) {
    std::vector<std::string> out;
    if (!data_obj) return out;
    FORMATETC fmt{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM stg{};
    if (FAILED(data_obj->GetData(&fmt, &stg))) return out;
    HDROP hdrop = static_cast<HDROP>(GlobalLock(stg.hGlobal));
    if (hdrop) {
      UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; ++i) {
        UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
        if (len == 0) continue;
        std::wstring path(len + 1, L'\0');
        if (DragQueryFileW(hdrop, i, path.data(), len + 1) > 0) {
          path.resize(len);
          out.push_back(WideToUtf8(path));
        }
      }
      GlobalUnlock(stg.hGlobal);
    }
    ReleaseStgMedium(&stg);
    return out;
  }

  LONG ref_count_ = 1;
  HWND view_hwnd_;
  flutter::MethodChannel<flutter::EncodableValue>* channel_;
  bool has_files_ = false;
};

void DovoPlatformPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  auto plugin = std::make_unique<DovoPlatformPlugin>(registrar);
  registrar->AddPlugin(std::move(plugin));
}

DovoPlatformPlugin::DovoPlatformPlugin(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar) {
  files_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "dovo/platform_files",
          &flutter::StandardMethodCodec::GetInstance());
  files_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleFilesCall(call, std::move(result));
      });

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "dovo/platform_window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleWindowCall(call, std::move(result));
      });

  drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "dovo/platform_drop",
          &flutter::StandardMethodCodec::GetInstance());

  window_proc_id_ = registrar_->RegisterTopLevelWindowProcDelegate(
      [this](HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
        return HandleWindowProc(hwnd, msg, wparam, lparam);
      });

  HWND view = ViewWindow();
  if (view) {
    OleInitialize(nullptr);
    drop_target_ = new DovoDropTargetImpl(view, drop_channel_.get());
    RegisterDragDrop(view, drop_target_);
  }
}

DovoPlatformPlugin::~DovoPlatformPlugin() {
  if (window_proc_id_ != -1) {
    registrar_->UnregisterTopLevelWindowProcDelegate(window_proc_id_);
  }
  HWND view = ViewWindow();
  if (view && drop_target_) {
    RevokeDragDrop(view);
  }
  if (drop_target_) {
    drop_target_->ClearChannel();
    drop_target_->Release();
    drop_target_ = nullptr;
  }
}

HWND DovoPlatformPlugin::ViewWindow() const {
  return registrar_->GetView() ? registrar_->GetView()->GetNativeWindow()
                               : nullptr;
}

HWND DovoPlatformPlugin::TopWindow() const {
  HWND view = ViewWindow();
  return view ? GetAncestor(view, GA_ROOT) : nullptr;
}

void DovoPlatformPlugin::HandleFilesCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  HWND owner = TopWindow();

  if (call.method_name() == "openFiles") {
    bool multiple = true;
    std::wstring label = L"Files";
    if (args) {
      if (auto it = args->find(flutter::EncodableValue("multiple"));
          it != args->end()) {
        if (const auto* b = std::get_if<bool>(&it->second)) multiple = *b;
      }
      if (auto it = args->find(flutter::EncodableValue("label"));
          it != args->end()) {
        if (const auto* s = std::get_if<std::string>(&it->second);
            s && !s->empty()) {
          label = Utf8ToWide(*s);
        }
      }
    }
    auto exts = ReadStringList(args, "extensions");
    flutter::EncodableList paths;

    IFileOpenDialog* dialog = nullptr;
    if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                   CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(&dialog)))) {
      DWORD options = 0;
      dialog->GetOptions(&options);
      options |= FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST;
      if (multiple) options |= FOS_ALLOWMULTISELECT;
      dialog->SetOptions(options);

      if (!exts.empty()) {
        std::wstring spec;
        for (size_t i = 0; i < exts.size(); ++i) {
          if (i > 0) spec += L";";
          spec += L"*." + exts[i];
        }
        COMDLG_FILTERSPEC filters[2] = {
            {label.c_str(), spec.c_str()},
            {L"All files", L"*.*"},
        };
        dialog->SetFileTypes(2, filters);
      }

      if (SUCCEEDED(dialog->Show(owner))) {
        IShellItemArray* items = nullptr;
        if (SUCCEEDED(dialog->GetResults(&items)) && items) {
          DWORD count = 0;
          items->GetCount(&count);
          for (DWORD i = 0; i < count; ++i) {
            IShellItem* item = nullptr;
            if (SUCCEEDED(items->GetItemAt(i, &item)) && item) {
              PWSTR raw = nullptr;
              if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &raw)) &&
                  raw) {
                paths.push_back(flutter::EncodableValue(WideToUtf8(raw)));
                CoTaskMemFree(raw);
              }
              item->Release();
            }
          }
          items->Release();
        }
      }
      dialog->Release();
    }
    result->Success(flutter::EncodableValue(std::move(paths)));
    return;
  }

  if (call.method_name() == "getSaveLocation") {
    IFileSaveDialog* dialog = nullptr;
    std::optional<std::string> chosen;
    if (SUCCEEDED(CoCreateInstance(CLSID_FileSaveDialog, nullptr,
                                   CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(&dialog)))) {
      DWORD options = 0;
      dialog->GetOptions(&options);
      dialog->SetOptions(options | FOS_FORCEFILESYSTEM | FOS_OVERWRITEPROMPT);
      if (args) {
        if (auto it = args->find(flutter::EncodableValue("suggestedName"));
            it != args->end()) {
          if (const auto* s = std::get_if<std::string>(&it->second);
              s && !s->empty()) {
            dialog->SetFileName(Utf8ToWide(*s).c_str());
          }
        }
      }
      if (SUCCEEDED(dialog->Show(owner))) {
        IShellItem* item = nullptr;
        if (SUCCEEDED(dialog->GetResult(&item)) && item) {
          PWSTR raw = nullptr;
          if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &raw)) && raw) {
            chosen = WideToUtf8(raw);
            CoTaskMemFree(raw);
          }
          item->Release();
        }
      }
      dialog->Release();
    }
    if (chosen.has_value()) {
      result->Success(flutter::EncodableValue(*chosen));
    } else {
      result->Success();
    }
    return;
  }

  if (call.method_name() == "getDirectoryPath") {
    IFileOpenDialog* dialog = nullptr;
    std::optional<std::string> chosen;
    if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                   CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(&dialog)))) {
      DWORD options = 0;
      dialog->GetOptions(&options);
      dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM |
                         FOS_PATHMUSTEXIST);
      if (SUCCEEDED(dialog->Show(owner))) {
        IShellItem* item = nullptr;
        if (SUCCEEDED(dialog->GetResult(&item)) && item) {
          PWSTR raw = nullptr;
          if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &raw)) && raw) {
            chosen = WideToUtf8(raw);
            CoTaskMemFree(raw);
          }
          item->Release();
        }
      }
      dialog->Release();
    }
    if (chosen.has_value()) {
      result->Success(flutter::EncodableValue(*chosen));
    } else {
      result->Success();
    }
    return;
  }

  result->NotImplemented();
}

void DovoPlatformPlugin::HandleWindowCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  HWND hwnd = TopWindow();
  if (!hwnd) {
    if (call.method_name() == "isMaximized") {
      result->Success(flutter::EncodableValue(false));
    } else {
      result->Success();
    }
    return;
  }

  if (call.method_name() == "ensureInitialized") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    double width = 1120.0;
    double height = 700.0;
    double min_w = 480.0;
    double min_h = 320.0;
    bool center = true;
    bool hidden_bar = true;
    std::wstring title = L"Dovo";
    if (args) {
      auto get_num = [&](const char* k, double& target) {
        if (auto it = args->find(flutter::EncodableValue(k)); it != args->end()) {
          if (const auto* d = std::get_if<double>(&it->second)) target = *d;
          else if (const auto* i = std::get_if<int32_t>(&it->second)) target = *i;
        }
      };
      get_num("width", width);
      get_num("height", height);
      get_num("minWidth", min_w);
      get_num("minHeight", min_h);
      if (auto it = args->find(flutter::EncodableValue("center"));
          it != args->end()) {
        if (const auto* b = std::get_if<bool>(&it->second)) center = *b;
      }
      if (auto it = args->find(flutter::EncodableValue("hiddenTitleBar"));
          it != args->end()) {
        if (const auto* b = std::get_if<bool>(&it->second)) hidden_bar = *b;
      }
      if (auto it = args->find(flutter::EncodableValue("title"));
          it != args->end()) {
        if (const auto* s = std::get_if<std::string>(&it->second);
            s && !s->empty()) {
          title = Utf8ToWide(*s);
        }
      }
    }

    min_width_ = static_cast<int>(min_w);
    min_height_ = static_cast<int>(min_h);
    hidden_title_bar_ = hidden_bar;
    SetWindowTextW(hwnd, title.c_str());

    if (hidden_bar) {
      MARGINS margins = {0, 0, 1, 0};
      DwmExtendFrameIntoClientArea(hwnd, &margins);
    }

    double scale = ScaleFactor(hwnd);
    int w = static_cast<int>(width * scale);
    int h = static_cast<int>(height * scale);
    int x = 0;
    int y = 0;
    UINT flags = SWP_FRAMECHANGED | SWP_NOZORDER | (center ? 0 : SWP_NOMOVE);
    if (center) {
      MONITORINFO mi{};
      mi.cbSize = sizeof(mi);
      if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
        x = mi.rcWork.left + (mi.rcWork.right - mi.rcWork.left - w) / 2;
        y = mi.rcWork.top + (mi.rcWork.bottom - mi.rcWork.top - h) / 2;
      }
    }
    SetWindowPos(hwnd, nullptr, x, y, w, h, flags);
    result->Success();
    return;
  }

  if (call.method_name() == "showAndFocus") {
    ShowWindow(hwnd, SW_SHOW);
    SetForegroundWindow(hwnd);
    result->Success();
    return;
  }

  if (call.method_name() == "setFullScreen") {
    const auto* fs = std::get_if<bool>(call.arguments());
    SetFullscreen(fs ? *fs : false);
    result->Success();
    return;
  }

  if (call.method_name() == "setAlwaysOnTop") {
    const auto* pinned = std::get_if<bool>(call.arguments());
    SetWindowPos(hwnd, (pinned && *pinned) ? HWND_TOPMOST : HWND_NOTOPMOST,
                 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    result->Success();
    return;
  }

  if (call.method_name() == "startDragging") {
    ReleaseCapture();
    SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
    result->Success();
    return;
  }

  if (call.method_name() == "minimize") {
    ShowWindow(hwnd, SW_MINIMIZE);
    result->Success();
    return;
  }

  if (call.method_name() == "isMaximized") {
    result->Success(flutter::EncodableValue(IsZoomed(hwnd) != FALSE));
    return;
  }

  if (call.method_name() == "maximize") {
    ShowWindow(hwnd, SW_MAXIMIZE);
    result->Success();
    return;
  }

  if (call.method_name() == "unmaximize") {
    ShowWindow(hwnd, SW_RESTORE);
    result->Success();
    return;
  }

  if (call.method_name() == "close") {
    PostMessageW(hwnd, WM_CLOSE, 0, 0);
    result->Success();
    return;
  }

  result->NotImplemented();
}

void DovoPlatformPlugin::SetFullscreen(bool fullscreen) {
  HWND hwnd = TopWindow();
  if (!hwnd || is_fullscreen_ == fullscreen) return;

  if (fullscreen) {
    saved_placement_.length = sizeof(WINDOWPLACEMENT);
    GetWindowPlacement(hwnd, &saved_placement_);
    saved_style_ = GetWindowLongPtrW(hwnd, GWL_STYLE);
    saved_ex_style_ = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);

    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
      SetWindowLongPtrW(hwnd, GWL_STYLE, saved_style_ & ~WS_OVERLAPPEDWINDOW);
      SetWindowPos(
          hwnd, HWND_TOP, mi.rcMonitor.left, mi.rcMonitor.top,
          mi.rcMonitor.right - mi.rcMonitor.left,
          mi.rcMonitor.bottom - mi.rcMonitor.top,
          SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
      is_fullscreen_ = true;
    }
  } else {
    SetWindowLongPtrW(hwnd, GWL_STYLE, saved_style_);
    SetWindowLongPtrW(hwnd, GWL_EXSTYLE, saved_ex_style_);
    SetWindowPlacement(hwnd, &saved_placement_);
    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER |
                     SWP_FRAMECHANGED);
    is_fullscreen_ = false;
  }

  if (window_channel_) {
    window_channel_->InvokeMethod(
        "onFullscreenChanged",
        std::make_unique<flutter::EncodableValue>(is_fullscreen_));
  }
}

std::optional<LRESULT> DovoPlatformPlugin::HandleWindowProc(
    HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  switch (message) {
    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      double scale = ScaleFactor(hwnd);
      mmi->ptMinTrackSize.x = static_cast<LONG>(min_width_ * scale);
      mmi->ptMinTrackSize.y = static_cast<LONG>(min_height_ * scale);
      return 0;
    }
    case WM_NCCALCSIZE: {
      if (hidden_title_bar_ && !is_fullscreen_ && wparam == TRUE) {
        auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
        if (IsZoomed(hwnd)) {
          HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          MONITORINFO mi{};
          mi.cbSize = sizeof(mi);
          if (GetMonitorInfoW(monitor, &mi)) {
            params->rgrc[0] = mi.rcWork;
          }
        }
        return 0;
      }
      break;
    }
    case WM_NCHITTEST: {
      if (hidden_title_bar_ && !is_fullscreen_ && !IsZoomed(hwnd)) {
        POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        RECT rc{};
        GetWindowRect(hwnd, &rc);
        int border = static_cast<int>(6 * ScaleFactor(hwnd));
        bool left = pt.x < rc.left + border;
        bool right = pt.x >= rc.right - border;
        bool top = pt.y < rc.top + border;
        bool bottom = pt.y >= rc.bottom - border;
        if (top && left) return HTTOPLEFT;
        if (top && right) return HTTOPRIGHT;
        if (bottom && left) return HTBOTTOMLEFT;
        if (bottom && right) return HTBOTTOMRIGHT;
        if (left) return HTLEFT;
        if (right) return HTRIGHT;
        if (top) return HTTOP;
        if (bottom) return HTBOTTOM;
      }
      break;
    }
    default:
      break;
  }
  return std::nullopt;
}

}  // namespace dovo_platform
