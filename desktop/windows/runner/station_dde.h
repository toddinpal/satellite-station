#ifndef RUNNER_STATION_DDE_H_
#define RUNNER_STATION_DDE_H_

#include <windows.h>
#include <ddeml.h>

#include <string>

class StationDde {
 public:
  ~StationDde();
  bool Publish(std::string text);
  void Stop();

 private:
  bool Start();
  static HDDEDATA CALLBACK Callback(UINT type, UINT format, HCONV conversation,
                                    HSZ topic, HSZ item, HDDEDATA data,
                                    ULONG_PTR extra1, ULONG_PTR extra2);

  static StationDde* active_;
  DWORD instance_ = 0;
  HSZ service_ = nullptr;
  HSZ topic_ = nullptr;
  HSZ item_ = nullptr;
  std::string text_;
};

#endif
