"""opview 共用模組（設定 / :5088 端點邏輯）：dplcc、dp0111pre、Candy0707 test 共用「同一份」檔案。

  dragonpilot 系：system/opview/common.py      sunnypilot 系：openpilot/system/opview/common.py
  匯入路徑一律 openpilot.system.opview.common。

放的是不依賴 HTTP 框架的邏輯，給：
  - manager 的 process_config（opview 開關）
  - webrtcd（區網存取要看 opview 開關）
  - :5088 服務：dp 的 dashy serverd（aiohttp）、sp 的 opviewd（ThreadingHTTPServer）
各分支只負責把 HTTP 請求交給這裡、把 (狀態碼, JSON) 回給手機。

**不要在各分支各自修改這個檔案**：要改就改 opview repo 的 docs/comma_reference/shared/，再複製到每個分支。
"""
# ===== opview 開關 =====
# 各系列原本的開關參數都保留（設定畫面不用改）：
#   sunnypilot 系：OpviewEnabled（開發人員設定「Enable opview」、sunnylink）
#   dragonpilot 系：dp_dev_opview（dragonpilot/settings/min-feat.dev.opview.*）
# 程式一律呼叫 opview_enabled()，任一個存在且為 True 就算開啟；分支沒有的參數直接略過（不丟例外）。
OPVIEW_ENABLE_PARAMS = ("OpviewEnabled", "dp_dev_opview")


def opview_enabled(params) -> bool:
  for key in OPVIEW_ENABLE_PARAMS:
    try:
      if params.get_bool(key):
        return True
    except Exception:
      continue  # 這個分支沒有這個參數（UnknownKeyName）
  return False
