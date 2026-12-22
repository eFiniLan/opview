"""opview 共用模組（串流端）：dplcc、dp0111pre、Candy0707 test（以及之後要接 opview 的分支）共用「同一份」檔案。

  dragonpilot 系：system/opview/stream.py
  sunnypilot 系：openpilot/system/opview/stream.py（Candy0707 test 的 repo 結構）
  匯入路徑一律 openpilot.system.opview.stream。

這個檔案只放和傳輸層無關的 opview 邏輯：
  - service 名稱別名
  - 精簡 modelV2 與其他 service 欄位（OPVIEW_COMPACT_FIELDS）
  - 附加欄位：opviewEgpu、opviewTracks / opviewTracksSrc
  - 主通道訊息組裝與節流（OpviewOutgoing）
  - 專業模式除錯通道（OpviewDebugLinkBase + aiortc / libdatachannel 兩種實作）
各分支的 webrtcd.py 只負責 HTTP / WebRTC 傳輸（aiortc 或 libdatachannel）與壅塞判斷，然後呼叫這裡。

分支差異一律在執行時偵測（SERVICE_LIST 有沒有某個 service、欄位讀不讀得到、參數存不存在），
**不要在各分支各自修改這個檔案**：要改就改 opview repo 的 docs/comma_reference/shared/，再複製到每個分支。
"""
import asyncio
import json
import logging
import math
import time
from typing import Any, TYPE_CHECKING

import capnp

from openpilot.common.params import Params

# cereal 匯入路徑：dragonpilot 系是頂層 cereal；sunnypilot / upstream 新版只有 openpilot.cereal。
# 先試頂層 cereal（dp 的 webrtcd 也是這樣匯入，避免同一份 schema 載入兩次）。
try:
  from cereal import messaging
  from cereal.services import SERVICE_LIST
except ImportError:
  from openpilot.cereal import messaging  # type: ignore[no-redef]
  from openpilot.cereal.services import SERVICE_LIST  # type: ignore[no-redef]

if TYPE_CHECKING:
  from aiortc.rtcdatachannel import RTCDataChannel

OPVIEW_STREAM_VERSION = "2026-12-22-dp1.0"


# ===== 請求：鏡頭、service 名稱 =====
OPVIEW_CAMERAS = ("road", "wideRoad", "driver")
# opview 使用的舊 service 名稱 → 這版 sunnypilot（upstream）改名後的名稱。
# capnp ordinal 與欄位都相同（log.capnp：extrinsicsCalibration @19 :ExtrinsicsCalibration、narrowRoadCameraState @2 :FrameData、
# cabinCameraState @70 :FrameData），只是名字不同，所以請求時換成新名稱、送出時 type 換回舊名稱，opview 不需修改。
# 只在舊名稱不存在、新名稱存在時才轉換（其他分支仍用舊名稱時不受影響）。
OPVIEW_SERVICE_ALIASES = {
  "liveCalibration": "extrinsicsCalibration",
  "roadCameraState": "narrowRoadCameraState",
  "driverCameraState": "cabinCameraState",
}


def resolve_opview_services(services: list[str]) -> list[str]:
  out: list[str] = []
  for s in services:
    if s not in SERVICE_LIST and OPVIEW_SERVICE_ALIASES.get(s) in SERVICE_LIST:
      s = OPVIEW_SERVICE_ALIASES[s]
    if s not in out:
      out.append(s)
  return out


def opview_outgoing_names(services: list[str]) -> dict[str, str]:
  """送給 opview 時的 type：新名稱 → opview 認得的舊名稱"""
  reverse = {new: old for old, new in OPVIEW_SERVICE_ALIASES.items() if old not in SERVICE_LIST}
  return {s: reverse[s] for s in services if s in reverse}


def _r3(values) -> list[float]:
  return [round(v, 3) for v in values]


def _xyz(xyzt) -> dict:
  return {"x": _r3(xyzt.x), "y": _r3(xyzt.y), "z": _r3(xyzt.z)}


def compact_model_v2(model) -> dict:
  """opview 用的 modelV2 精簡版（移植自 dp0111pre）：只送畫面用到的欄位，數值四捨五入到小數 3 位。
  完整 to_dict() 約 31 KB / 筆（20 Hz ≈ 5 Mbps），精簡後約 5.6 KB（≈ 0.9 Mbps）。
  opview 讀的欄位：position.x/y/z、laneLines[].x/y/z、laneLineProbs、roadEdges[].x/y/z、roadEdgeStds、acceleration.x、orientationRate.z[0]、
  leadsV3[].prob/x/y（近距離警示）
  （見 opview lib/selfdrive/ui/ui_state.dart applyModelV2）。opview 之後若要用其他欄位，需在這裡一併加上。"""
  return {
    "frameId": model.frameId,
    "position": _xyz(model.position),
    "laneLines": [_xyz(line) for line in model.laneLines],
    "laneLineProbs": _r3(model.laneLineProbs),
    "roadEdges": [_xyz(e) for e in model.roadEdges],
    "roadEdgeStds": _r3(model.roadEdgeStds),
    "acceleration": {"x": _r3(model.acceleration.x)},
    # 本車轉向角速度（opview v2.0.13 車型 3D 辨識：追蹤目標速度扣掉本車轉向、連續車頭角度）：只送 t = 0 那一點
    "orientationRate": {"z": _r3([model.orientationRate.z[0]] if len(model.orientationRate.z) else [])},
    # 純視覺前車（近距離警示用：opview 讀 leadsV3[0] 的 x[0] / y[0] / prob）
    "leadsV3": [{"prob": round(lead.prob, 3), "x": _r3(lead.x), "y": _r3(lead.y)} for lead in model.leadsV3],
  }


# opview 只讀這些欄位（opview lib/selfdrive/ui/ui_state.dart 的 apply* 函式）。其他欄位不送，
# 省下 to_dict() 產生整個巢狀 dict 與 json.dumps 的 CPU / 記憶體（實測 rlog 每筆 JSON：longitudinalPlan 2.0 KB、
# carState 1.6 KB、controlsState 1.6 KB、radarState 1.0 KB、roadCameraState 0.6 KB → 各約 0.05–0.3 KB）。
# key 是 opview 端的 service 名稱（改名前的舊名稱）；欄位不存在的分支就略過該欄位（與 to_dict() 沒有該欄位相同）。
# 表上沒有的 service 照舊整筆 to_dict()。modelV2 另由 compact_model_v2 處理。
# 有沒有前車：dragonpilot 舊 cereal 叫 status，openpilot / sunnypilot 新版改名 present（同 @11）。兩個都列，
# 不存在的那個會略過。只列 status 時新版分支 leadOne 沒有這個欄位，opview 判定「沒有前車」（鎖定框、車距都不見，2026-11-13）。
OPVIEW_LEAD_FIELDS = ("status", "present", "dRel", "yRel", "vRel", "vLead", "aLeadK", "modelProb", "radar")
OPVIEW_COMPACT_FIELDS: dict[str, dict[str, Any]] = {
  "carState": dict.fromkeys(("vEgo", "aEgo", "steeringAngleDeg", "leftBlinker", "rightBlinker", "leftBlindspot",
                             "rightBlindspot", "gearShifter", "standstill", "gasPressed", "vEgoCluster", "vCruiseCluster")),
  # engageable：專業模式 sunnypilot HUD 的實驗模式鈕（不能啟用時圖示半透明，2026-11-30）
  "selfdriveState": dict.fromkeys(("enabled", "engageable", "experimentalMode", "alertText1", "alertText2", "alertSize",
                                   "alertStatus", "state", "personality")),  # personality：opview 橫向 HUD（吉米）
  "controlsState": dict.fromkeys(("vCruiseDEPRECATED",)),
  "radarState": {"leadOne": OPVIEW_LEAD_FIELDS, "leadTwo": OPVIEW_LEAD_FIELDS},
  "longitudinalPlan": dict.fromkeys(("allowThrottle",)),
  # memoryUsagePercent / cpuUsagePercent / maxTempC：opview 橫向 HUD（吉米）的 MEM / CPU / TEMP
  "deviceState": dict.fromkeys(("deviceType", "started", "memoryUsagePercent", "cpuUsagePercent", "maxTempC")),
  "liveCalibration": dict.fromkeys(("calStatus", "rpyCalib", "wideFromDeviceEuler", "height")),
  "roadCameraState": dict.fromkeys(("sensor",)),
}


def _plain(value: Any) -> Any:
  """capnp 值 → JSON 可序列化的值（與 to_dict() 相同：enum 用名稱字串、list 轉 list）"""
  if value is None or isinstance(value, (bool, int, float, str)):
    return value
  if isinstance(value, (capnp._DynamicListReader, list, tuple)):
    return [_plain(v) for v in value]
  if isinstance(value, capnp._DynamicStructReader):
    return value.to_dict()
  return str(value)  # _DynamicEnum → 'drive'、'calibrated'…


def compact_fields(reader: Any, fields: dict[str, Any] | tuple[str, ...]) -> dict:
  """只取指定欄位；fields 的值是 tuple 時代表子結構只取那些欄位。不存在的欄位略過。"""
  out: dict[str, Any] = {}
  items = fields.items() if isinstance(fields, dict) else ((f, None) for f in fields)
  for name, sub in items:
    try:
      value = getattr(reader, name)
    except (AttributeError, capnp.KjException):
      continue
    out[name] = compact_fields(value, sub) if sub is not None else _plain(value)
  return out


# opview 橫向 HUD 的 eGPU 狀態：附在 deviceState 訊息的 "opviewEgpu" 欄位送給 opview。Params 每 1 秒最多讀一次。
#   {"present": 偵測到 eGPU, "active": 模型正在 eGPU 上跑, "loading": 大模型載入中, "compiled": 大模型已編譯}
# 兩種 eGPU 實作，啟動時看參數存不存在決定用哪一種（同一份程式碼，不需各分支修改）：
#   dragonpilot 系（dplcc、dp0111pre）：modeld 啟動時寫入 UsbGpuPresent（偵測到 eGPU）、UsbGpuCompiled（大模型已編譯），
#     active = present 且 compiled；沒有「載入中」狀態。
#   sunnypilot 系（chestnut，Candy0707 test 等）：present = USB 偵測到 eGPU（modeld helpers.chestnut_present），
#     loading = ChestnutLoading（大模型載入中），active = ChestnutActive（大模型正在 eGPU 上跑），compiled 固定 True。
# 參數都不存在（沒有 eGPU 的分支）一律回報 False，不會丟例外。
OPVIEW_EGPU_READ_INTERVAL = 1.0


def _params_has_key(params, key: str) -> bool:
  try:
    params.get(key)
    return True
  except Exception:
    return False


class OpviewEgpuReader:
  def __init__(self):
    self.params = Params()
    self.last_read = -OPVIEW_EGPU_READ_INTERVAL
    self.value: dict[str, bool] = {"present": False, "active": False, "loading": False, "compiled": False}
    self.kind = "usbgpu" if _params_has_key(self.params, "UsbGpuPresent") else \
                "chestnut" if _params_has_key(self.params, "ChestnutActive") else ""

  def _get_bool(self, key: str) -> bool:
    try:
      return bool(self.params.get_bool(key))
    except Exception:
      return False

  def get(self) -> dict[str, bool]:
    now = time.monotonic()
    if now - self.last_read >= OPVIEW_EGPU_READ_INTERVAL:
      self.last_read = now
      if self.kind == "usbgpu":
        present = self._get_bool("UsbGpuPresent")
        compiled = self._get_bool("UsbGpuCompiled")
        self.value = {"present": present, "active": present and compiled, "loading": False, "compiled": compiled}
      elif self.kind == "chestnut":
        present = False
        try:
          from openpilot.selfdrive.modeld.helpers import chestnut_present
          present = bool(chestnut_present())
        except Exception:
          present = False
        loading = self._get_bool("ChestnutLoading")
        active = self._get_bool("ChestnutActive")
        self.value = {"present": present or active or loading, "active": active, "loading": loading and not active,
                      "compiled": True}
    return self.value


# ===== opview 專業除錯模式（2026-11-27）=====
# opview 開啟「專業除錯模式」時，會另外開一條 label = "opviewDebug" 的 data channel
# （手機端建立。2026-11-28 起 opview 建立可靠、有序的通道；之前是 ordered = false、maxRetransmits = 0，
#   dp 的 aiortc 1.14 在不可靠模式會卡住。comma 端照手機給的設定，兩種都能用）。
# 主通道（label "data"，可靠、有序）完全不變：0–45 m 的 opviewTracks 照舊附在 radarState，給相機融合用；
# 除錯通道另外送一份完整 0–120 m 點雲與連線統計，除錯通道是獨立的 SCTP stream，不會拖慢 HUD，也不影響融合結果。
# 沒開除錯模式就沒有這條通道，comma 端不會多送任何東西。
#
# 除錯通道上的訊息（JSON，緊湊格式，無空白）：
#   comma → 手機 opviewDebug（10 Hz）：
#     {"type":"opviewDebug","t":送出時 comma 單調時鐘 ns,"seq":序號,"src":"radarTracks"|"liveTracks"|"",
#      "n":雷達軌跡總點數,"age":最新一筆雷達軌跡距今 ms（-1 = 沒收過）,"cut":超過大小上限沒送的點數,
#      "pts":[[trackId,dRel,yRel,vRel],...] 或 [[trackId,dRel,yRel,vRel,aRel,yvRel,measured],...]}
#     pts 依 dRel 由近到遠、只送 0 < dRel ≤ 120 m；yRel 與 radarTracks 相同為「左正」（opview 自己取負號）。
#     新版 openpilot / opendbc（例如 Candy0707/openpilot test 釘的 opendbc 91e7a70）RadarPoint 只剩 trackId / dRel / yRel / vRel，
#     aRel / yvRel / measured 移進 deprecated 群組、雷達程式不再設定，所有點都是真實點 → 每點只送 4 個值。
#     舊版（dplcc、dp0111pre：Toyota measured = VALID，分數 > 50 保留的點為 False）這一筆只要有任何點讀得到
#     這三個欄位就送 7 個值：aRel / yvRel 不是有限值（Toyota 雷達是 NaN）時為 null；measured：1 / 0。
#     單筆上限 OPVIEW_DEBUG_MAX_BYTES（不超過一個 SCTP 封包，不可靠通道上不拆片），超過的遠處點捨棄並記在 cut。
#   comma → 手機 opviewDebugStats（1 Hz）：
#     {"type":"opviewDebugStats","t":ns,"dt":統計區間秒數,"svc":{service:[訊息數,bytes]},
#      "dbg":[除錯通道訊息數,bytes,丟棄數],"cong":[主通道壅塞次數,略過的訊息數],"loop":送出迴圈最大間隔 ms,
#      "buf":主通道送出佇列 bytes（aiortc 才有；libdatachannel 為 null）,"trk":{"src","n","meas","rx"}}
#     svc 是主通道「實際送出」的每個 service 訊息數與 bytes（JSON 長度），手機端除以 dt 就是每個 service 的頻寬。
#   comma → 手機 opviewDebugErr（有錯誤時）：errorLogMessage（logmessaged：任何程序 cloudlog ERROR 以上，含 Python 程序崩潰時
#     launcher 的 cloudlog.exception("crash")）。dp / sp 都有、格式相同，一筆一則：
#     {"type":"opviewDebugErr","t":ns,"wall":發生時間（unix 秒）,"lvl":"ERROR","d":程序名稱,"src":"檔名:行號",
#      "msg":訊息,"exc":traceback（有例外時；過長保留結尾）,"drop":這一秒因限速沒送的筆數}
#     每秒最多 OPVIEW_DEBUG_ERR_PER_SEC 筆；單筆上限 OPVIEW_DEBUG_ERR_MAX_BYTES（traceback 保留最後的部分）。
#     注意：除錯通道不重傳，錯誤訊息也可能遺失（區網通常很少）；完整紀錄仍以 comma 端 swaglog 為準。
#   comma → 手機 opviewDebugProc（程序狀態改變時）：managerState，例如 C++ 程序 segfault（exitCode -11）沒有 traceback，
#     只有這裡看得到：{"type":"opviewDebugProc","t":ns,"name":"modeld","running":false,"should":true,"exit":-11}
#     剛連上時只送異常的（應該在跑卻沒在跑），之後每次 running / shouldBeRunning / exitCode 改變都送。
#   comma → 手機 opviewDebugAccel（20 Hz）：加速度趨勢圖（同 Candy0707 sunnypilot onroad/trend_ui/trend.py 的三條線）
#     {"type":"opviewDebugAccel","t":ns,"e":carState.aEgo,"c":carControl.actuators.accel,"o":carOutput.actuatorsOutput.accel}
#     （m/s²，小數 3 位；讀不到為 null）。約 70 B × 20 Hz ≈ 11 kbps。
#   comma → 手機 opviewDebugLat（10 Hz）：轉向角、橫向加速度（同 Candy0707 sunnypilot onroad/developer_ui 右側欄位）
#     {"type":"opviewDebugLat","t":ns,"sa":carState.steeringAngleDeg,"sp":steeringPressed(0/1),"la":carControl.latActive(0/1),
#      "mode":"torque"|"angle"|"pid"|"other"（controlsState.lateralControlState.which()）,
#      "dsa":目標轉向角（angle：angleState.steeringAngleDesiredDeg；pid：pidState.steeringAngleDesiredDeg；其他 null）,
#      "lat":實際橫向加速度 = curvature·v² − roll·g,"dlat":目標橫向加速度 = desiredCurvature·v² − roll·g}
#     roll：liveParameters（dp）或 vehicleParameters（新版 sunnypilot），讀不到用 0（同 Candy：sm.valid 不成立時 0）。
#     刻意不同：Candy 的 DesiredSteeringAngleElement 讀 angleState.steeringAngleDeg（那是實際角度），這裡用 steeringAngleDesiredDeg。
#   comma → 手機 opviewDebugEvents（selfdrived 每秒一次或有變化時）：目前的 onroadEvents（新版 sunnypilot 另有 onroadEventsSP）
#     {"type":"opviewDebugEvents","t":ns,"ev":[["steerOverride","o"],...],"sp":[["...","w"],...] 或 null}
#     每個事件 [名稱, 類型旗標]：e=enable n=noEntry w=warning u=userDisable s=softDisable i=immediateDisable
#     p=preEnable P=permanent L=overrideLateral G=overrideLongitudinal（OnroadEvent 的 Bool 欄位，有設的才列）
#   comma → 手機 opviewDebugDev（1 Hz）：裝置狀態（deviceState，dp / sp 欄位相同）
#     {"type":"opviewDebugDev","t":ns,"cpu":max(cpuTempC) °C,"max":maxTempC °C,"mem":memoryUsagePercent %,
#      "fan":fanSpeedPercentDesired %,"free":freeSpacePercent %}（讀不到為 null）
#   comma → 手機 opviewDebugHealth（主通道「data」，每 2 秒；這個 session 開過除錯通道之後才送）：除錯通道本身的狀態，
#     除錯通道斷掉 / 卡住時手機仍看得到原因（2026-11-28）：
#     {"type": "opviewDebugHealth", "attached": bool, "state": 通道狀態, "buf": 送出佇列 bytes（libdatachannel 為 null）,
#      "sent": 已送出筆數, "idle": 距上次成功送出秒數, "err": 最後一個錯誤（例外類型與訊息）}
#   手機 → comma opviewDebugPing（1 Hz）：{"type":"opviewDebugPing","t0":手機時鐘 µs}
#   comma → 手機 opviewDebugPong（收到 ping 立刻回）：{"type":"opviewDebugPong","t0":原值,"tc":comma 單調時鐘 ns}
#     手機用 RTT 最小的那幾次估計兩台時鐘的差，之後每筆主通道訊息的 logMonoTime 都能換成「端到端延遲」。
#     tc 用 time.monotonic_ns()：與 Python 發佈的 logMonoTime（cereal new_message）同一個時鐘；
#     C++ 發佈的 logMonoTime 用 CLOCK_BOOTTIME，comma 行車中不會休眠，兩者相同。
OPVIEW_DEBUG_LABEL = "opviewDebug"
OPVIEW_DEBUG_MAX_D = 120.0
OPVIEW_DEBUG_INTERVAL = 0.1
OPVIEW_DEBUG_STATS_INTERVAL = 1.0
OPVIEW_DEBUG_MAX_BYTES = 1000
OPVIEW_DEBUG_BACKOFF_S = 0.5
OPVIEW_DEBUG_ERR_PER_SEC = 10
OPVIEW_DEBUG_ERR_MAX_BYTES = 4000
OPVIEW_DEBUG_PROC_INTERVAL = 0.25
OPVIEW_DEBUG_ACCEL_INTERVAL = 0.05
OPVIEW_DEBUG_LAT_INTERVAL = 0.1
OPVIEW_DEBUG_HEALTH_INTERVAL = 2.0
OPVIEW_DEBUG_ERR_RELOG_S = 60.0


def _dbg_num(v, nd: int = 1):
  """有限數值 → 四捨五入；NaN / inf / 讀不到 → None（JSON null）。Toyota 雷達的 aRel / yvRel 是 NaN，
  直接 json.dumps 會輸出 NaN，手機 jsonDecode 會整筆失敗。"""
  try:
    f = float(v)
  except Exception:
    return None
  return round(f, nd) if math.isfinite(f) else None


def _dbg_dumps(obj) -> str:
  return json.dumps(obj, separators=(",", ":"), allow_nan=False)


def _dbg_attr(p, name: str):
  try:
    return getattr(p, name)
  except Exception:
    return None


class OpviewDebugLinkBase:
  """除錯通道的共用邏輯（aiortc / libdatachannel 各自實作 _send / attach）"""

  def __init__(self, tracks):
    self.tracks = tracks
    self.channel = None
    self.logger = logging.getLogger("webrtcd")
    # errorLogMessage / managerState：除錯通道接上時才訂閱（沒開除錯模式不多開 socket）
    self.err_sock = None
    self.proc_sock = None
    self.accel_socks: dict[str, object] = {}
    self.event_socks: dict[str, object] = {}
    self.dev_sock = None
    self.accel = {"carState": None, "carControl": None, "carOutput": None}
    # 最新一筆（_dyn 讀進來）：carState / carControl / controlsState / 參數（roll）
    self.dyn: dict[str, object] = {}
    # 健康狀態（主通道 opviewDebugHealth 回報）：這個 session 開過除錯通道之後才回報
    self.ever_attached = False
    self.last_error = ""
    self.sent_total = 0
    self.last_ok = 0.0
    self.last_health = 0.0
    self._err_logged: dict[str, float] = {}
    self._pending_socks: list[tuple[str, str, bool]] = []
    self._socks_t0 = 0.0
    self._socks_cost = 0.0
    self._socks_max = 0.0
    self._reset()

  # 訂閱 socket 分批建立（2026-12-01）：原本除錯通道接上時一次建立 8–10 個 sub_sock，都在送出迴圈的執行緒上，
  # 實車 log 看到專業模式剛打開時主通道停約 1 秒。改成 _open_socks() 只排隊，tick() 每一輪最多建立一個，
  # 每建立一個就讓出事件迴圈（約 10 ms 後下一輪），主通道的 HUD 資料照常送。
  # 順序：errorLogMessage / managerState 最先（不 conflate，越早訂閱越不會漏），其次 deviceState、加速度 / 橫向、事件。
  # 還沒建立的項目在各自的步驟裡本來就會略過（sock 是 None / 不在 dict 裡），不需要其他改動。
  def _open_socks(self):
    """把還沒建立的訂閱排進佇列（不在這裡建立，見上方說明）"""
    roll_src = "vehicleParameters" if "vehicleParameters" in SERVICE_LIST else "liveParameters"
    want = [("err", "errorLogMessage", False), ("proc", "managerState", False), ("dev", "deviceState", True)]
    want += [("accel", name, True) for name in ("carState", "carControl", "carOutput", "controlsState", roll_src)]
    want += [("event", name, True) for name in ("onroadEvents", "onroadEventsSP")]
    queued = {(k, n) for k, n, _ in self._pending_socks}
    for kind, name, conflate in want:
      if name not in SERVICE_LIST or (kind, name) in queued or self._sock_ready(kind, name):
        continue
      self._pending_socks.append((kind, name, conflate))
    if self._pending_socks:
      self._socks_t0 = time.monotonic()
      self._socks_cost = 0.0
      self._socks_max = 0.0

  def _sock_ready(self, kind: str, name: str) -> bool:
    if kind == "err":
      return self.err_sock is not None
    if kind == "proc":
      return self.proc_sock is not None
    if kind == "dev":
      return self.dev_sock is not None
    if kind == "accel":
      return name in self.accel_socks
    return name in self.event_socks

  def _open_next_sock(self):
    """tick() 每一輪呼叫：最多建立一個訂閱 socket"""
    if not self._pending_socks:
      return
    kind, name, conflate = self._pending_socks.pop(0)
    t0 = time.monotonic()
    try:
      sock = messaging.sub_sock(name, conflate=conflate)
    except Exception as e:
      self.logger.warning("opview debug: subscribe %s failed: %s", name, e)
      sock = None
    dt = time.monotonic() - t0
    self._socks_cost += dt
    self._socks_max = max(self._socks_max, dt)
    if sock is not None:
      if kind == "err":
        self.err_sock = sock
      elif kind == "proc":
        self.proc_sock = sock
      elif kind == "dev":
        self.dev_sock = sock
      elif kind == "accel":
        self.accel_socks[name] = sock
      else:
        self.event_socks[name] = sock
    if not self._pending_socks:
      # 實車可從這行確認：建立 socket 本身花多久（cost）、單一個最久多久（max）、全部建立完經過多久（span）
      self.logger.warning("opview debug: subscriptions ready (cost %.0f ms, max %.0f ms, span %.0f ms)",
                          self._socks_cost * 1000, self._socks_max * 1000, (time.monotonic() - self._socks_t0) * 1000)

  def _reset(self):
    now = time.monotonic()
    self.seq = 0
    self.last_frame = 0.0
    self.last_stats = now
    self.backoff_until = 0.0
    self.svc: dict[str, list[int]] = {}
    self.dbg_msgs = 0
    self.dbg_bytes = 0
    self.dbg_drop = 0
    self.cong_events = 0
    self.skipped = 0
    self.loop_prev: float | None = None
    self.loop_max = 0.0
    self.err_window = 0.0
    self.err_sent = 0
    self.err_drop = 0
    self.last_proc = 0.0
    self.last_accel = 0.0
    self.last_lat = 0.0
    self.last_events = 0.0
    self.last_dev = 0.0
    self.events_cur: dict[str, list] = {}
    self.procs: dict[str, tuple] | None = None  # name → (running, shouldBeRunning, exitCode)；None = 還沒讀到第一筆

  @property
  def active(self) -> bool:
    return self.channel is not None

  # -- 主通道統計（OpviewOutgoing / webrtcd 呼叫；沒開除錯通道時什麼都不做）--
  def note_loop(self, now: float):
    if self.channel is None:
      self.loop_prev = None
      return
    prev = self.loop_prev
    self.loop_prev = now
    if prev is not None and now - prev > self.loop_max:
      self.loop_max = now - prev

  def count_main(self, name: str, nbytes: int):
    if self.channel is None:
      return
    e = self.svc.get(name)
    if e is None:
      self.svc[name] = [1, nbytes]
    else:
      e[0] += 1
      e[1] += nbytes

  def note_congested(self):
    if self.channel is not None:
      self.cong_events += 1

  def note_skipped(self, n: int):
    if self.channel is not None:
      self.skipped += n

  # -- 手機 → comma --
  def _pong(self, message) -> str | None:
    try:
      if isinstance(message, bytes):
        message = message.decode()
      payload = json.loads(message)
      if isinstance(payload, dict) and payload.get("type") == "opviewDebugPing":
        t0 = payload.get("t0")
        return _dbg_dumps({"type": "opviewDebugPong", "t0": t0 if isinstance(t0, int) else None,
                           "tc": time.monotonic_ns()})
    except Exception:
      pass
    return None

  # -- comma → 手機 --
  def _frame(self, now: float) -> str:
    cache = []
    src = ""
    age = -1
    if self.tracks is not None:
      self.tracks.poll(now)
      cache = self.tracks.cache
      src = self.tracks.name or ""
      if self.tracks.received_at > 0:
        age = int((now - self.tracks.received_at) * 1000)
    rows = sorted((p for p in cache if 0.0 < p[1] <= OPVIEW_DEBUG_MAX_D), key=lambda p: p[1])
    self.seq += 1
    head = {"type": "opviewDebug", "t": time.monotonic_ns(), "seq": self.seq, "src": src, "n": len(cache), "age": age}
    base = _dbg_dumps(head)  # ...}
    # 預留 ,"cut":NN,"pts":[ ... ]} 的長度
    budget = OPVIEW_DEBUG_MAX_BYTES - len(base) - len(',"cut":999,"pts":[]')
    parts: list[str] = []
    used = 0
    # 舊版欄位（aRel / yvRel / measured）這一筆有沒有任何點讀得到；新版 RadarPoint 讀不到 → 每點只送 4 個值
    legacy = any(p[4] is not None or p[5] is not None or p[6] is not None for p in rows)
    for p in rows:
      row = [p[0], _dbg_num(p[1]), _dbg_num(p[2]), _dbg_num(p[3])]
      if legacy:
        m = p[6]
        row += [_dbg_num(p[4]), _dbg_num(p[5]), None if m is None else int(bool(m))]
      s = _dbg_dumps(row)
      if used + len(s) + 1 > budget:
        break
      parts.append(s)
      used += len(s) + 1
    cut = len(rows) - len(parts)
    return f'{base[:-1]},"cut":{cut},"pts":[{",".join(parts)}]}}'

  def _stats(self, now: float, buffered: int | None) -> str:
    trk = None
    if self.tracks is not None:
      cache = self.tracks.cache
      # meas：新版 RadarPoint 沒有 measured（全部是真實點）→ null
      meas = sum(1 for p in cache if p[6]) if any(p[6] is not None for p in cache) else None
      trk = {"src": self.tracks.name or "", "n": len(cache), "meas": meas, "rx": self.tracks.dbg_rx}
      self.tracks.dbg_rx = 0
    out = {"type": "opviewDebugStats", "t": time.monotonic_ns(), "dt": round(now - self.last_stats, 3),
           "svc": self.svc, "dbg": [self.dbg_msgs, self.dbg_bytes, self.dbg_drop],
           "cong": [self.cong_events, self.skipped], "loop": round(self.loop_max * 1000, 1),
           "buf": buffered, "trk": trk}
    self.last_stats = now
    self.svc = {}
    self.dbg_msgs = self.dbg_bytes = self.dbg_drop = 0
    self.cong_events = self.skipped = 0
    self.loop_max = 0.0
    return _dbg_dumps(out)

  def _errors(self, now: float):
    """errorLogMessage：每筆都讀出來（不是只留最新），限速後送出"""
    if self.err_sock is None:
      return
    if now - self.err_window >= 1.0:
      self.err_window = now
      self.err_sent = 0
    for evt in messaging.drain_sock(self.err_sock):
      if self.err_sent >= OPVIEW_DEBUG_ERR_PER_SEC:
        self.err_drop += 1
        continue
      self.err_sent += 1
      self._send(self._err_msg(evt.errorLogMessage))

  def _err_msg(self, text) -> str:
    try:
      rec = json.loads(text)
    except Exception:
      rec = {"msg": str(text)}
    if not isinstance(rec, dict):
      rec = {"msg": str(rec)}
    ctx = rec.get("ctx") if isinstance(rec.get("ctx"), dict) else {}
    msg = rec.get("msg")
    msg = msg if isinstance(msg, str) else json.dumps(msg, ensure_ascii=False, default=str)
    exc = rec.get("exc_info") if isinstance(rec.get("exc_info"), str) else ""
    src = f'{rec.get("filename", "")}:{rec.get("lineno", "")}' if rec.get("filename") else ""
    out = {"type": "opviewDebugErr", "t": time.monotonic_ns(), "wall": rec.get("created"),
           "lvl": rec.get("levelname", ""), "d": ctx.get("daemon") or rec.get("name", ""), "src": src,
           "msg": msg[:600], "exc": "", "drop": self.err_drop}
    self.err_drop = 0
    # traceback 過長：保留結尾（最後幾層呼叫與例外本身最有用）。JSON 跳脫（\n、\"）會變長，以編碼後的長度為準
    def enc() -> str:
      return json.dumps(out, separators=(",", ":"), ensure_ascii=False, default=str)
    text = enc()
    if exc:
      out["exc"] = exc
      text = enc()
      while len(text.encode()) > OPVIEW_DEBUG_ERR_MAX_BYTES and len(exc) > 80:
        over = len(text.encode()) - OPVIEW_DEBUG_ERR_MAX_BYTES
        exc = exc[min(len(exc) - 80, over + 16):]
        out["exc"] = "…" + exc
        text = enc()
      if len(text.encode()) > OPVIEW_DEBUG_ERR_MAX_BYTES:
        out["exc"] = ""
        text = enc()
    return text

  def _procs(self, now: float):
    """managerState：程序狀態改變（含 C++ 程序 segfault，沒有 traceback）"""
    if self.proc_sock is None or now - self.last_proc < OPVIEW_DEBUG_PROC_INTERVAL:
      return
    self.last_proc = now
    for evt in messaging.drain_sock(self.proc_sock):
      cur = {p.name: (bool(p.running), bool(p.shouldBeRunning), int(p.exitCode)) for p in evt.managerState.processes}
      prev = self.procs
      self.procs = cur
      for name, st in cur.items():
        old = None if prev is None else prev.get(name)
        if prev is None:
          if not (st[1] and not st[0]):
            continue  # 剛連上：只送異常的
        elif old == st:
          continue
        self._send(_dbg_dumps({"type": "opviewDebugProc", "t": time.monotonic_ns(), "name": name,
                               "running": st[0], "should": st[1], "exit": st[2]}))

  def _accel(self, now: float):
    """加速度趨勢（20 Hz）：aEgo / 控制命令 / 實際送出"""
    if not self.accel_socks or now - self.last_accel < OPVIEW_DEBUG_ACCEL_INTERVAL:
      return
    self.last_accel = now
    for name, sock in self.accel_socks.items():
      msg = messaging.recv_one_or_none(sock)
      if msg is None:
        continue
      self.dyn[name] = getattr(msg, name)
      if name not in self.accel:
        continue
      try:
        if name == "carState":
          self.accel[name] = getattr(msg, name).aEgo
        elif name == "carControl":
          self.accel[name] = getattr(msg, name).actuators.accel
        else:
          self.accel[name] = getattr(msg, name).actuatorsOutput.accel
      except Exception:
        self.accel[name] = None
    if now - self.last_lat >= OPVIEW_DEBUG_LAT_INTERVAL:
      self.last_lat = now
      try:
        lat = self._lat_msg()
      except Exception:
        lat = None  # 欄位不齊（其他分支）：只略過這一筆，不影響除錯通道
      if lat is not None:
        self._send(lat)
    a = self.accel
    if a["carState"] is None and a["carControl"] is None and a["carOutput"] is None:
      return
    self._send(_dbg_dumps({"type": "opviewDebugAccel", "t": time.monotonic_ns(), "e": _dbg_num(a["carState"], 3),
                           "c": _dbg_num(a["carControl"], 3), "o": _dbg_num(a["carOutput"], 3)}))

  def _lat_msg(self) -> str | None:
    cs, cc, ctl = self.dyn.get("carState"), self.dyn.get("carControl"), self.dyn.get("controlsState")
    if cs is None:
      return None
    params = self.dyn.get("vehicleParameters") or self.dyn.get("liveParameters")
    try:
      roll = float(params.roll) if params is not None else 0.0
    except Exception:
      roll = 0.0
    v = float(cs.vEgo)
    mode, dsa, lat, dlat = "other", None, None, None
    if ctl is not None:
      try:
        lcs = ctl.lateralControlState
        w = lcs.which()
        mode = {"torqueState": "torque", "angleState": "angle", "pidState": "pid"}.get(w, "other")
        if mode == "angle":
          dsa = lcs.angleState.steeringAngleDesiredDeg
        elif mode == "pid":
          dsa = lcs.pidState.steeringAngleDesiredDeg
      except Exception:
        pass
      try:
        lat = ctl.curvature * v ** 2 - roll * 9.81
        dlat = ctl.desiredCurvature * v ** 2 - roll * 9.81
      except Exception:
        pass
    la = None
    if cc is not None:
      try:
        la = int(bool(cc.latActive))
      except Exception:
        la = None
    return _dbg_dumps({"type": "opviewDebugLat", "t": time.monotonic_ns(), "sa": _dbg_num(cs.steeringAngleDeg, 1),
                       "sp": int(bool(cs.steeringPressed)), "la": la, "mode": mode, "dsa": _dbg_num(dsa, 1),
                       "lat": _dbg_num(lat, 2), "dlat": _dbg_num(dlat, 2)})

  _EVENT_FLAGS = (("enable", "e"), ("noEntry", "n"), ("warning", "w"), ("userDisable", "u"), ("softDisable", "s"),
                  ("immediateDisable", "i"), ("preEnable", "p"), ("permanent", "P"), ("overrideLateral", "L"),
                  ("overrideLongitudinal", "G"))

  def _onroad_events(self, now: float):
    """onroadEvents / onroadEventsSP：selfdrived 每秒或有變化時發一次，收到就轉送（不可靠通道，下一秒會再送一次）"""
    if not self.event_socks or now - self.last_events < 0.25:
      return
    self.last_events = now
    got = False
    failed: Exception | None = None
    for name, sock in self.event_socks.items():
      try:
        msg = messaging.recv_one_or_none(sock)
        if msg is None:
          continue
        got = True
        events = getattr(msg, name)
        # onroadEvents 是 List(Event)；sunnypilot 的 onroadEventsSP 是 struct OnroadEventSP { events :List(Event) }
        # （2026-12-01 實車：Candy test 直接迭代 struct → TypeError，連帶 onroadEvents 也送不出去）
        if isinstance(events, capnp._DynamicStructReader):
          events = events.events
        rows = []
        for e in events:
          flags = ""
          for field, code in self._EVENT_FLAGS:
            try:
              if getattr(e, field):
                flags += code
            except Exception:
              pass
          rows.append([str(e.name), flags])
        self.events_cur[name] = rows
      except Exception as e:  # 一個來源壞掉不影響另一個；送完再把原因交給 tick 記錄
        failed = e
    if got:
      self._send(_dbg_dumps({"type": "opviewDebugEvents", "t": time.monotonic_ns(),
                             "ev": self.events_cur.get("onroadEvents", []),
                             "sp": self.events_cur.get("onroadEventsSP") if "onroadEventsSP" in self.event_socks else None}))
    if failed is not None:
      raise failed

  def _device(self, now: float):
    """deviceState（2 Hz）→ 每秒送一次 CPU 溫度、RAM、風扇、磁碟剩餘"""
    if self.dev_sock is None or now - self.last_dev < 1.0:
      return
    self.last_dev = now
    msg = messaging.recv_one_or_none(self.dev_sock)
    if msg is None:
      return
    ds = msg.deviceState

    def get(fn):
      try:
        return fn()
      except Exception:
        return None
    temps = get(lambda: [float(t) for t in ds.cpuTempC]) or []
    self._send(_dbg_dumps({"type": "opviewDebugDev", "t": time.monotonic_ns(),
                           "cpu": _dbg_num(max(temps), 1) if temps else None,
                           "max": _dbg_num(get(lambda: ds.maxTempC), 1),
                           "mem": _dbg_num(get(lambda: ds.memoryUsagePercent), 0),
                           "fan": _dbg_num(get(lambda: ds.fanSpeedPercentDesired), 0),
                           "free": _dbg_num(get(lambda: ds.freeSpacePercent), 1)}))

  def tick(self, now: float, buffered: int | None = None):
    """送出迴圈每輪呼叫（約 100 Hz）：10 Hz 點雲、1 Hz 統計、錯誤與程序狀態隨到隨送"""
    # 2026-11-28：原本任何一項丟例外就整條除錯通道 detach（手機只看到「comma 未回應」，查不到原因）。
    #   改成每一項各自 try：失敗的那一項記錄原因、把 traceback 當成 opviewDebugErr 送到手機，其他項照常送。
    if self.channel is None:
      return
    try:
      self._open_next_sock()
    except Exception as e:
      self._step_failed("subscribe", e)
    steps = (("errorLogMessage", self._errors), ("managerState", self._procs), ("accel / lat", self._accel),
             ("onroadEvents", self._onroad_events), ("deviceState", self._device))
    for name, fn in steps:
      if self.channel is None:
        return
      try:
        fn(now)
      except Exception as e:
        self._step_failed(name, e)
    if self.channel is not None and now - self.last_stats >= OPVIEW_DEBUG_STATS_INTERVAL:
      try:
        self._send(self._stats(now, buffered))
      except Exception as e:
        self.last_stats = now
        self._step_failed("stats", e)
    if self.channel is not None and now - self.last_frame >= OPVIEW_DEBUG_INTERVAL:
      self.last_frame = now
      if now < self.backoff_until:
        self.dbg_drop += 1
      else:
        try:
          self._send(self._frame(now))
        except Exception as e:
          self._step_failed("radar", e)

  def _step_failed(self, name: str, e: Exception):
    """單一項目失敗：記錄（同一項 60 秒內只寫一次 log）、送 traceback 到手機的錯誤列表"""
    self.last_error = f"{name}: {type(e).__name__}: {e}"[:300]
    now = time.monotonic()
    if now - self._err_logged.get(name, -1e9) < OPVIEW_DEBUG_ERR_RELOG_S:
      return
    self._err_logged[name] = now
    self.logger.exception("opview debug %s failed", name)
    try:
      import traceback
      exc = traceback.format_exc()
      self._send(_dbg_dumps({"type": "opviewDebugErr", "t": time.monotonic_ns(), "wall": time.time(), "lvl": "ERROR",
                             "d": "webrtcd", "src": "opview 除錯通道", "msg": f"除錯通道的 {name} 失敗：{type(e).__name__}: {e}"[:600],
                             "exc": exc[-(OPVIEW_DEBUG_ERR_MAX_BYTES - 800):], "drop": 0}))
    except Exception:
      pass

  def _channel_info(self) -> tuple[str | None, int | None]:
    """(通道狀態, 送出佇列 bytes)；子類別實作"""
    return None, None

  def health(self, now: float) -> bytes | None:
    """主通道每 2 秒送一次除錯通道的狀態（開過除錯通道之後才送；舊版 opview 會忽略這個 type）"""
    if not self.ever_attached or now - self.last_health < OPVIEW_DEBUG_HEALTH_INTERVAL:
      return None
    self.last_health = now
    try:
      state, buf = self._channel_info() if self.channel is not None else ("detached", None)
    except Exception as e:
      state, buf = f"? ({type(e).__name__})", None
    out = {"type": "opviewDebugHealth", "attached": self.channel is not None, "state": state, "buf": buf,
           "sent": self.sent_total, "idle": round(now - self.last_ok, 1) if self.last_ok > 0 else None,
           "err": self.last_error}
    return json.dumps(out).encode()

  def _send(self, text: str) -> bool:
    raise NotImplementedError

  def detach(self, channel, reason: str = "通道已關閉"):
    if channel is not None and self.channel is channel:
      self.channel = None
      self.last_error = reason[:300]
      self.logger.warning("opview debug channel closed: %s", reason)


# opview 吉米三線道模型（v2.0.9）：雷達點雲精簡版，附在 radarState 訊息的 "opviewTracks" 欄位送給 opview。
# 用途：讓手機的相機車種辨識目標對到雷達點，40 m 內的位置改用雷達量到的距離 / 橫向。
# 只送 measured（雷達程式不設 measured 時全部）、前方 0–45 m 的點（opview 只要求 40 m 內準確，多 5 m 給配對容錯），每點 [trackId, dRel, yRel, vRel]
# 小數 1 位，10 Hz（radarState 20 Hz，隔一筆附一次）。實測 TSS2 rlog 每筆約 7 點、≤ 0.25 KB → ≤ 20 kbps，
# 約影像串流（5 Mbps）的 0.4%。舊版 opview 會忽略這個欄位；沒有 radarTracks / liveTracks 的分支不附。
# 2026-11-27：移植自 opview docs/comma_reference/sunnypilot/webrtcd.py（過濾規則、opviewTracksSrc 診斷相同），
#   改成 poll() 讀進 cache，主通道 get()（0–45 m）與專業除錯模式（OpviewDebugLink，0–120 m）共用同一個 conflate socket。
OPVIEW_TRACKS_MAX_D = 45.0
OPVIEW_TRACKS_INTERVAL = 0.1
OPVIEW_TRACKS_STALE = 0.5


def _opview_measured(p) -> bool | None:
  """雷達點的 measured；新版 opendbc 把 measured 移進 deprecated 群組（直接讀會 AttributeError）→ None（不提供）"""
  try:
    return bool(p.measured)
  except Exception:
    return None


class OpviewTracksReader:
  def __init__(self):
    self.name: str | None = None
    self.sock = None
    try:
      for name in ("radarTracks", "liveTracks"):  # openpilot 新版改名為 radarTracks；dragonpilot 舊 cereal 為 liveTracks
        if name in SERVICE_LIST:
          self.name = name
          break
      if self.name is not None:
        self.sock = messaging.sub_sock(self.name, conflate=True)
    except Exception:
      self.sock = None
    self.last_attach = 0.0
    self.received_at = 0.0
    self.points: list[list[float]] = []
    # 最新一筆雷達軌跡的全部點：(trackId, dRel, yRel, vRel, aRel, yvRel, measured)
    self.cache: list[tuple] = []
    # 診斷（2026-11-20）：每秒附一次 opviewTracksSrc，opview log 可看出 comma 端有沒有收到雷達軌跡、過濾前後各幾點
    self.last_info = 0.0
    self.rx = 0     # 這一秒收到幾筆雷達軌跡訊息（opviewTracksSrc）
    self.dbg_rx = 0  # 同上，給專業除錯模式的統計（各自歸零）
    self.raw = 0    # 最近一筆過濾前的點數
    self.meas = 0   # 最近一筆 measured 的點數
    self.err = ""

  def info(self) -> dict | None:
    """每秒一次的診斷資訊；其他時候 None"""
    now = time.monotonic()
    if now - self.last_info < 1.0:
      return None
    self.last_info = now
    out = {"src": self.name or "", "rx": self.rx, "raw": self.raw, "meas": self.meas,
           "age": round(now - self.received_at, 1) if self.received_at > 0 else -1}
    if self.err:
      out["err"] = self.err[:80]
    self.rx = 0
    return out

  def poll(self, now: float):
    """讀最新一筆雷達軌跡進 cache（conflate：只留最新）；超過 OPVIEW_TRACKS_STALE 沒有新資料就清空"""
    if self.sock is None:
      return
    try:
      msg = messaging.recv_one_or_none(self.sock)
      if msg is not None:
        pts = getattr(msg, self.name).points
        self.cache = [(int(p.trackId), float(p.dRel), float(p.yRel), float(p.vRel),
                       _dbg_attr(p, "aRel"), _dbg_attr(p, "yvRel"), _opview_measured(p)) for p in pts]
        self.rx += 1
        self.dbg_rx += 1
        self.raw = len(self.cache)
        self.meas = sum(1 for p in self.cache if p[6])
        self.received_at = now
        self.err = ""
    except Exception as e:
      self.err = repr(e)
      self.cache = []
    if now - self.received_at > OPVIEW_TRACKS_STALE:
      self.cache = []

  def get(self) -> list[list[float]] | None:
    """None = 這次不附（10 Hz 節流或沒有雷達點資料來源）"""
    if self.sock is None:
      return None
    now = time.monotonic()
    if now - self.last_attach < OPVIEW_TRACKS_INTERVAL:
      return None
    self.last_attach = now
    self.poll(now)
    # 有些 opendbc 不提供 measured（Candy0707/opendbc：measured 移進 deprecated 群組、Toyota 雷達程式也不設；
    # 點本身已用 VALID / 分數 > 50 篩過），整筆沒有任何 measured 時不用 measured 過濾，否則一個點都送不出去
    use_meas = any(p[6] for p in self.cache)
    self.points = [[p[0], round(p[1], 1), round(p[2], 1), round(p[3], 1)]
                   for p in self.cache if (p[6] or not use_meas) and 0.0 < p[1] <= OPVIEW_TRACKS_MAX_D]
    return self.points


# libdatachannel 的 DataChannel 包裝物件在關閉時銷毀可能卡死（teleoprtc stream.py 註解），
# 與 teleoprtc 相同：除錯通道物件留著不釋放（每次連線一個，很小）。
_OPVIEW_DEBUG_RETAINED: list = []


class OpviewDebugLinkLdc(OpviewDebugLinkBase):
  """libdatachannel 版（sunnypilot / upstream 新版 webrtcd）：
  通道的回呼在 libdatachannel 的執行緒上，一律轉到 asyncio 迴圈處理。
  壅塞只看 send() 的回傳值（False = 進了緩衝佇列），刻意不呼叫 buffered_amount()（見 OpviewOutgoing 註解）。"""

  def attach(self, channel, loop: asyncio.AbstractEventLoop):
    """由 libdatachannel 執行緒呼叫（on_data_channel）"""
    _OPVIEW_DEBUG_RETAINED.append(channel)

    def on_message(message):
      loop.call_soon_threadsafe(self._on_message, channel, message)

    def on_closed():
      loop.call_soon_threadsafe(self.detach, channel, "手機或連線關閉了除錯通道（on_closed）")

    channel.on_message(on_message)
    channel.on_closed(on_closed)
    loop.call_soon_threadsafe(self._set_channel, channel)

  def _set_channel(self, channel):
    self._reset()
    self._open_socks()
    self.channel = channel
    self.ever_attached = True
    self.last_error = ""
    self.logger.warning("opview debug channel attached")

  def _channel_info(self):
    # 刻意不呼叫 buffered_amount()（見 OpviewOutgoing 註解）
    ch = self.channel
    return ("open" if ch.is_open() else "closed"), None

  def _on_message(self, channel, message):
    if channel is not self.channel:
      return
    reply = self._pong(message)
    if reply is not None:
      self._send(reply)

  def _send(self, text: str) -> bool:
    ch = self.channel
    if ch is None:
      return False
    try:
      if not ch.is_open():
        return False
      queued = ch.send(text) is False
    except Exception as e:
      self.detach(ch, f"send 失敗：{type(e).__name__}: {e}")
      return False
    self.dbg_msgs += 1
    self.dbg_bytes += len(text)
    self.sent_total += 1
    self.last_ok = time.monotonic()
    if queued:
      # 已進入緩衝佇列（仍會送出）：暫停點雲 OPVIEW_DEBUG_BACKOFF_S，避免佇列越積越多
      self.backoff_until = time.monotonic() + OPVIEW_DEBUG_BACKOFF_S
    return True


class OpviewDebugLinkAiortc(OpviewDebugLinkBase):
  """aiortc 版（dragonpilot 系）：事件都在 asyncio 迴圈上，直接處理"""
  MAX_BUFFERED = 64 * 1024  # 除錯通道送出佇列超過就丟這一筆（不可靠通道，丟了不影響任何功能）

  def attach(self, channel: 'RTCDataChannel'):
    self._reset()
    self._open_socks()
    self.channel = channel
    self.ever_attached = True
    self.last_error = ""
    self.logger.warning("opview debug channel attached (ordered=%s, maxRetransmits=%s)",
                        getattr(channel, "ordered", None), getattr(channel, "maxRetransmits", None))

    def on_message(message):
      reply = self._pong(message)
      if reply is not None:
        self._send(reply)

    channel.on("message", on_message)
    channel.on("close", lambda: self.detach(channel, "手機或連線關閉了除錯通道（close 事件）"))

  def _channel_info(self):
    ch = self.channel
    return getattr(ch, "readyState", None), getattr(ch, "bufferedAmount", None)

  def _send(self, text: str) -> bool:
    ch = self.channel
    if ch is None:
      return False
    try:
      if ch.readyState != "open":
        return False
      if ch.bufferedAmount > self.MAX_BUFFERED:
        self.dbg_drop += 1
        self.backoff_until = time.monotonic() + OPVIEW_DEBUG_BACKOFF_S
        return False
      ch.send(text)
    except Exception as e:
      # 除錯通道已關閉（InvalidStateError 等）：只停用除錯通道，絕不讓例外傳到主通道的送出迴圈
      self.detach(ch, f"send 失敗：{type(e).__name__}: {e}")
      return False
    self.dbg_msgs += 1
    self.dbg_bytes += len(text)
    self.sent_total += 1
    self.last_ok = time.monotonic()
    return True


# ===== 主通道（label "data"）訊息組裝 =====
# 每個 service 最多約 33 Hz：opview 只在 modelV2（20 Hz）到達時重畫，carState、controlsState 這類 100 Hz 的 service
# 多送也看不到。20 Hz 以下的 service（含 modelV2）不受影響。
OPVIEW_MIN_SEND_INTERVAL = 0.03
# 壅塞：data channel 是可靠、有序的，送出佇列沒有上限。網路（例如 iPhone 熱點）或 comma CPU 跟不上時，
# 舊訊息會越積越多、照順序晚到（手機上「車停了還顯示 98 km/h」）。壅塞時這一輪不送：SubMaster 只留最新值，
# 恢復後送出的就是最新資料。判斷方式依傳輸層不同，由各 webrtcd 自己做：
#   aiortc（dragonpilot 系）：bufferedAmount 超過 OPVIEW_MAX_BUFFERED_BYTES 這一輪不送。
#   libdatachannel（sunnypilot 系）：只看 send() 的回傳值，False（進了緩衝佇列）之後暫停 OPVIEW_BACKOFF_S。
#     **絕對不要呼叫 buffered_amount()**：實車 rlog 顯示呼叫後 webrtcd 事件迴圈卡死（連線後 CPU 不再增加、
#     資料 0 筆、影像只有 1 張），約 12 秒後 SIGSEGV（exitCode -11）。上游 webrtcd / teleoprtc 也只用 is_open() 與 send()。
OPVIEW_MAX_BUFFERED_BYTES = 256 * 1024
OPVIEW_BACKOFF_S = 0.2


def opview_to_json(msg_content: Any):
  """沒有精簡表的 service：與上游 webrtcd 的 to_json 相同（整筆 to_dict）"""
  if isinstance(msg_content, capnp._DynamicStructReader):
    return msg_content.to_dict()
  if isinstance(msg_content, capnp._DynamicListReader):
    return [opview_to_json(msg) for msg in msg_content]
  if isinstance(msg_content, bytes):
    return msg_content.decode()
  return msg_content


class OpviewOutgoing:
  """主通道送給 opview 的訊息（與傳輸層無關）：節流、精簡欄位、附加欄位、service 名稱換回 opview 認得的舊名稱。

  webrtcd 的送出迴圈每一輪（約 100 Hz）：
    now = time.monotonic()
    outgoing.debug.note_loop(now); outgoing.debug.tick(now, 主通道佇列 bytes 或 None)   # 專業模式除錯通道
    health = outgoing.debug.health(now)        # 不是 None 就在主通道送出
    for service, updated in sm.updated.items():
      if updated and (enc := outgoing.encode(sm, service, now)) is not None:
        送出 enc[1]
  壅塞判斷與送出由 webrtcd 負責（見上方 OPVIEW_MAX_BUFFERED_BYTES / OPVIEW_BACKOFF_S 說明）。
  """

  def __init__(self, services: list[str], debug_link_cls: type[OpviewDebugLinkBase]):
    self.out_names = opview_outgoing_names(list(services))
    self.last_sent: dict[str, float] = {}
    self.egpu = OpviewEgpuReader()
    self.tracks = OpviewTracksReader()
    self.debug = debug_link_cls(self.tracks)  # 專業模式除錯通道（opview 開了除錯通道才有作用）

  def out_name(self, service: str) -> str:
    return self.out_names.get(service, service)

  def build(self, service: str, msg: Any) -> Any:
    """一筆 cereal 訊息 → opview 用的 data（service 是訂閱名稱，可能是新名稱）"""
    out_name = self.out_name(service)
    if out_name == "modelV2":
      return compact_model_v2(msg)
    if out_name not in OPVIEW_COMPACT_FIELDS:
      return opview_to_json(msg)
    msg_dict = compact_fields(msg, OPVIEW_COMPACT_FIELDS[out_name])
    if out_name == "deviceState":
      msg_dict["opviewEgpu"] = self.egpu.get()
    elif out_name == "radarState":
      tracks = self.tracks.get()
      if tracks is not None:
        msg_dict["opviewTracks"] = tracks
      info = self.tracks.info()
      if info is not None:
        msg_dict["opviewTracksSrc"] = info
    return msg_dict

  def encode(self, sm, service: str, now: float) -> tuple[str, bytes] | None:
    """節流後組好要送的 bytes；這一輪不該送（間隔未到）回傳 None"""
    if now - self.last_sent.get(service, 0.0) < OPVIEW_MIN_SEND_INTERVAL:
      return None
    self.last_sent[service] = now
    out_name = self.out_name(service)
    outgoing_msg = {"type": out_name, "logMonoTime": sm.logMonoTime[service], "valid": sm.valid[service],
                    "data": self.build(service, sm[service])}
    encoded = json.dumps(outgoing_msg).encode()
    self.debug.count_main(out_name, len(encoded))
    return out_name, encoded

