#include "station_dde.h"

#include <utility>

StationDde* StationDde::active_ = nullptr;

StationDde::~StationDde() { Stop(); }

bool StationDde::Start() {
  if (instance_) return true;
  if (active_ ||
      DdeInitializeW(&instance_, Callback, CBF_FAIL_POKES | CBF_FAIL_EXECUTES,
                     0) != DMLERR_NO_ERROR) {
    instance_ = 0;
    return false;
  }
  active_ = this;
  service_ = DdeCreateStringHandleW(instance_, L"SatPC32", CP_WINUNICODE);
  topic_ = DdeCreateStringHandleW(instance_, L"SatPcDdeConv", CP_WINUNICODE);
  item_ = DdeCreateStringHandleW(instance_, L"SatPcDdeItem", CP_WINUNICODE);
  if (!service_ || !topic_ || !item_ ||
      !DdeNameService(instance_, service_, nullptr, DNS_REGISTER)) {
    Stop();
    return false;
  }
  return true;
}

void StationDde::Stop() {
  if (!instance_) return;
  if (service_) DdeNameService(instance_, service_, nullptr, DNS_UNREGISTER);
  DdeUninitialize(instance_);
  active_ = nullptr;
  instance_ = 0;
  service_ = topic_ = item_ = nullptr;
  text_.clear();
}

bool StationDde::Publish(std::string text) {
  if (!Start()) return false;
  if (text == text_) return true;
  text_ = std::move(text);
  DdePostAdvise(instance_, topic_, item_);
  return true;
}

HDDEDATA CALLBACK StationDde::Callback(UINT type, UINT format, HCONV, HSZ topic,
                                       HSZ item, HDDEDATA, ULONG_PTR,
                                       ULONG_PTR) {
  auto* server = active_;
  if (!server || DdeCmpStringHandles(topic, server->topic_) != 0) return nullptr;
  if (type == XTYP_CONNECT) {
    return DdeCmpStringHandles(item, server->service_) == 0
        ? reinterpret_cast<HDDEDATA>(static_cast<ULONG_PTR>(TRUE)) : nullptr;
  }
  if (format != CF_TEXT || DdeCmpStringHandles(item, server->item_) != 0) {
    return nullptr;
  }
  if (type == XTYP_ADVSTART) {
    return reinterpret_cast<HDDEDATA>(static_cast<ULONG_PTR>(TRUE));
  }
  if (type == XTYP_REQUEST || type == XTYP_ADVREQ) {
    auto* bytes = reinterpret_cast<BYTE*>(server->text_.data());
    return DdeCreateDataHandle(server->instance_, bytes,
                               static_cast<DWORD>(server->text_.size() + 1),
                               0, server->item_, CF_TEXT, 0);
  }
  return nullptr;
}
