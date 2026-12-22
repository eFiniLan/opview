# comma 端參考實作（v2.0.16，2026-12-01 統一後）

移植說明見 repo 根目錄 `OPVIEW_PORTING_zh-TW.md`（第 0 節：共用模組與新分支要做的事）。

## shared/ — 三個分支同一份，直接複製

| 檔案 | 放到分支的 |
|---|---|
| `shared/system/opview/__init__.py`、`common.py`、`stream.py` | dragonpilot 系 `system/opview/`；Candy0707 test 結構 `openpilot/system/opview/` |
| `shared/system/opview/tests/` | 同上 `tests/` |

要修改就改這裡，再複製到每個分支；不要在單一分支各自修改。

## dragonpilot/ — herizon1054/openpilot dplcc、dp0111pre（兩個分支同一份）

| 檔案 | 分支內路徑 |
|---|---|
| `webrtcd.py` | `system/webrtc/webrtcd.py`（aiortc 傳輸層） |
| `serverd.py` | `dragonpilot/dashy/serverd.py`（:5088） |
| `loggerd.h` | `system/loggerd/loggerd.h`（720p 那一段） |
| `encoderd.cc` | `system/loggerd/encoderd.cc`（只為 opview 時延後車內鏡頭；`common/params_keys.h` 要加 `IsLiveStreaming`） |
| `process_config.py` | `system/manager/process_config.py`（`opview_enabled()`） |

## sunnypilot/ — Candy0707/openpilot test（libdatachannel 系的參考）

| 檔案 | 分支內路徑 |
|---|---|
| `webrtcd.py` | `openpilot/system/webrtc/webrtcd.py`（libdatachannel 傳輸層、請求轉換、區網開放） |
| `test_opview.py` | `openpilot/system/webrtc/tests/` |
| `opviewd.py`、`test_opviewd.py` | `openpilot/sunnypilot/opview/`（沒有 dashy 的分支用的 :5088） |
| `loggerd.h` | `openpilot/system/loggerd/loggerd.h` |
| `encoderd.cc` | `openpilot/system/loggerd/encoderd.cc`（延後 cabin 鏡頭） |
| `process_config.py` | `openpilot/system/manager/process_config.py` |

2026-12-01 之前的 sunnypilot 參考是 herizon1054 openpilot-test 的 webrtcd（所有邏輯在一個檔），已換成 Candy0707 test 的共用模組版本。
