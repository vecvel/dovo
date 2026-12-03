#ifndef FLUTTER_PLUGIN_DOVO_PLATFORM_PLUGIN_H_
#define FLUTTER_PLUGIN_DOVO_PLATFORM_PLUGIN_H_

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <windows.h>

#include <memory>
#include <optional>
#include <string>

namespace dovo_platform {

class DovoDropTargetImpl;

class DovoPlatformPlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit DovoPlatformPlugin(flutter::PluginRegistrarWindows* registrar);
  ~DovoPlatformPlugin() override;

  DovoPlatformPlugin(const DovoPlatformPlugin&) = delete;
  DovoPlatformPlugin& operator=(const DovoPlatformPlugin&) = delete;

 private:
  void HandleFilesCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void HandleWindowCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  std::optional<LRESULT> HandleWindowProc(HWND hwnd, UINT message,
                                          WPARAM wparam, LPARAM lparam);

  HWND TopWindow() const;
  HWND ViewWindow() const;
  void SetFullscreen(bool fullscreen);

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> files_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> drop_channel_;
  DovoDropTargetImpl* drop_target_ = nullptr;
  int window_proc_id_ = -1;

  int min_width_ = 480;
  int min_height_ = 320;
  bool hidden_title_bar_ = false;
  bool is_fullscreen_ = false;
  WINDOWPLACEMENT saved_placement_{};
  LONG_PTR saved_style_ = 0;
  LONG_PTR saved_ex_style_ = 0;
};

}  // namespace dovo_platform

#endif  // FLUTTER_PLUGIN_DOVO_PLATFORM_PLUGIN_H_
