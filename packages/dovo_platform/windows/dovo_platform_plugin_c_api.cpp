#include "include/dovo_platform/dovo_platform_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "dovo_platform_plugin.h"

void DovoPlatformPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  dovo_platform::DovoPlatformPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
