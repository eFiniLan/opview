# opview comma 端移植指南（新分支要連 opview 需要哪些修改）

> 對應 opview **v2.0.16**（2026-12-01 第二次整理：改成共用模組；前一版 v2.0.14，2026-11-24）。
> 目的：把「讓 opview 可以連上並完整顯示」需要的 comma 端修改，移植到任何 openpilot / sunnypilot / dragonpilot 分支。
> 這份文件是**檢查清單加規格**。每一項都寫出：opview 期待什麼、參考實作在哪、缺少時 opview 會怎樣。
> 可以直接對照的參考實作放在 `docs/comma_reference/`（第 1 節）。

---

## 0. 先讀：共用模組與工作方式

### 0.1 共用模組 `system/opview/`（2026-12-01 起）

opview 的 comma 端邏輯集中在一個資料夾，**dplcc、dp0111pre、Candy0707 test 用的是位元組完全相同的檔案**：

| 檔案 | 內容 |
|---|---|
| `system/opview/common.py` | opview 開關 `opview_enabled()` |
| `system/opview/stream.py` | service 別名 / 不轉送的 service、精簡 modelV2 與欄位表、opviewTracks / opviewEgpu、主通道訊息組裝 `OpviewOutgoing`、專業模式除錯通道（`OpviewDebugLinkBase` 加上 aiortc 版 `OpviewDebugLinkAiortc`、libdatachannel 版 `OpviewDebugLinkLdc`） |
| `system/opview/tests/test_opview_shared.py` | 共用模組測試（不需要 aiortc / libdatachannel） |

- 位置：dragonpilot 系放在 `system/opview/`；Candy0707 test 的 repo 結構多一層，放在 `openpilot/system/opview/`。匯入路徑一律 `openpilot.system.opview.*`。
- **分支差異一律在執行時偵測，不改檔案**：
  - cereal 匯入路徑（頂層 `cereal` 或 `openpilot.cereal`）
  - service 名稱（`SERVICE_LIST` 裡有沒有 `radarTracks` / `liveTracks`、`vehicleParameters` / `liveParameters`、改名的 service）
  - 欄位讀不讀得到（`status` / `present`、`measured`）
  - 參數存不存在（`OpviewEnabled` / `dp_dev_opview`、`UsbGpuPresent` / `ChestnutActive`）
- **要修改就改 opview repo 的 `docs/comma_reference/shared/`，再複製到每個分支**，不要在單一分支各自修改。檔案頭有 `OPVIEW_STREAM_VERSION`，可以用 `md5sum` 確認三個分支一致。

### 0.2 新分支要做的事

1. **複製** `docs/comma_reference/shared/system/opview/` 到分支的 `system/opview/`（Candy 型結構放 `openpilot/system/opview/`）。
2. **webrtcd 接上共用模組**（只剩傳輸層的工作），依 webrtcd 的底層選參考檔：
   - aiortc（dragonpilot 系）：照 `docs/comma_reference/dragonpilot/webrtcd.py`。`CerealOutgoingMessageProxy` 用 `OpviewOutgoing(..., OpviewDebugLinkAiortc)`，壅塞看 `bufferedAmount`。
   - libdatachannel（sunnypilot / upstream 新版）：照 `docs/comma_reference/sunnypilot/webrtcd.py`。另外要做區網開放、請求轉換、不逾時、不綁定路由（第 3 節）；`OpviewOutgoing(..., OpviewDebugLinkLdc)`，壅塞只看 `send()` 回傳值。
3. **:5088 服務**：dp 用 dashy `serverd`；沒有 dashy 的分支用 `opviewd.py`。兩者都只把 HTTP 交給 `common.py`。
4. **manager**：`process_config.py` 用 `opview_common.opview_enabled(params)` 判斷開關（3.4）。
5. **影像**：`loggerd.h` 的 `livestream_width()` / `livestream_height()` 換成 4.1 那一段（三個分支同一段）。
6. 其他非 Python 的部分照各節移植：encoderd 動態位元率（4.2）、`device/video.py` 換鏡頭（4.3）、selfdrived 忽略程序（A8）。
7. 照第 12 節驗證。

**原則**：
- 以目標分支自己的原始碼為準，欄位名稱、service 名稱對照該分支的 `cereal/log.capnp`、`cereal/services.py`、`common/params_keys.h`。共用模組會自動略過不存在的欄位 / service，但新增欄位要確認 opview 讀得到。
- 每一項都有分級：必要、建議、選用（第 2 節）。至少完成「必要」，opview 才連得上。
- 和上游刻意不同的地方，在程式註解寫明原因。

**最小可連線清單（只做這些就能看到影像和 HUD）**：A1–A4、A7（sp 系）、B1、C1、C4、F1、F3。
其他項目決定的是畫面完不完整、穩不穩定。

---

## 1. 參考實作（2026-12-01，三個分支統一後）

| 檔案 | 分支內路徑 | 說明 |
|---|---|---|
| `docs/comma_reference/shared/system/opview/common.py` | `system/opview/common.py`（Candy：`openpilot/system/opview/`） | **三個分支同一份**：開關 |
| `docs/comma_reference/shared/system/opview/stream.py` | `system/opview/stream.py` | **三個分支同一份**：精簡資料、雷達點、eGPU、主通道訊息組裝、專業模式除錯通道（aiortc / libdatachannel 兩種） |
| `docs/comma_reference/shared/system/opview/tests/test_opview_shared.py` | `system/opview/tests/` | 共用模組測試 |
| `docs/comma_reference/dragonpilot/webrtcd.py` | `system/webrtc/webrtcd.py`（dplcc / dp0111pre 同一份） | aiortc 傳輸層：接共用模組、`bufferedAmount` 壅塞判斷、`opviewDebug` 通道分流 |
| `docs/comma_reference/dragonpilot/serverd.py` | `dragonpilot/dashy/serverd.py` | dashy :5088：IPv4 + IPv6 雙協定 |
| `docs/comma_reference/sunnypilot/webrtcd.py` | Candy0707 test `openpilot/system/webrtc/webrtcd.py` | libdatachannel 傳輸層：區網開放、請求轉換、不逾時、不綁定路由、記憶體回收、`send()` 壅塞判斷、`opviewDebug` 通道分流 |
| `docs/comma_reference/sunnypilot/test_opview.py` | `openpilot/system/webrtc/tests/` | 請求轉換、別名、bridge_services_in 403、壅塞與節流 |
| `docs/comma_reference/sunnypilot/opviewd.py` | `openpilot/sunnypilot/opview/opviewd.py` | 沒有 dashy 的分支用的 :5088 服務（車型讀寫；雙協定） |
| `docs/comma_reference/sunnypilot/test_opviewd.py` | `openpilot/sunnypilot/opview/tests/` | opviewd 測試 |
| `docs/comma_reference/{dragonpilot,sunnypilot}/loggerd.h`、`process_config.py` | `system/loggerd/`、`system/manager/` | 720p 那一段（4.1）、`opview_enabled()`（3.4） |

> 2026-12-01 之前的 sunnypilot 參考是 herizon1054 openpilot-test 的 webrtcd（所有邏輯都在 webrtcd 一個檔）。改成共用模組後，sunnypilot 參考換成 Candy0707 test 的版本。

三個實際使用中的分支（不在 repo 內），內容與參考實作相同：
- herizon1054/openpilot `dplcc`
- herizon1054/openpilot `dp0111pre`
- Candy0707/openpilot `test`

各分支目前完成到哪裡，見第 13 節。

---

## 2. 移植項目總表

| # | 項目 | 分級 | 缺少時 opview 的表現 | 章節 |
|---|---|---|---|---|
| A1 | webrtcd 聽 `0.0.0.0:5001`，區網可連（受開關保護） | **必要** | 找不到 comma / 連線逾時 | 3.1 |
| A2 | `GET /schema?services=carState` 區網可用 | **必要** | 熱點 / 掃描找不到 comma（mDNS 失效時） | 3.2 |
| A3 | `POST /stream` 接受 opview 請求格式（`initCamera`） | **必要** | 500，顯示「comma 端 webrtcd 可能未更新」 | 3.3 |
| A4 | 開關參數 + manager 啟動 webrtcd / stream_encoderd | **必要** | 行車中沒有影像、沒有資料 | 3.4 |
| A5 | opview session 不套用 300 秒逾時 | **必要**（sp 系） | 每 5 分鐘斷線一次 | 3.5 |
| A6 | 新連線踢掉舊連線時送 `connectionReplaced` | 建議 | 兩台手機互搶、一直重連 | 3.5 |
| A7 | 不綁定預設路由介面（ICE） | **必要**（sp 系、comma 有 LTE 時） | comma 有 LTE 時連不上 | 3.5 |
| A8 | selfdrived 忽略 webrtcd / stream_encoderd / opviewd 當掉 | 建議 | 這些程序當掉時無法啟用 openpilot（processNotRunning） | 3.4 |
| B1 | 串流影像縮到 720p | **必要**（comma 3 / 3X） | 手機硬體解碼器跟不上：掉幀、卡頓、發熱 | 4.1 |
| B2 | 動態位元率（丟包自動降 5 M → 1.5 M → 0.5 M） | 建議 | 網路差時延遲越積越多 | 4.2 |
| B3 | 換鏡頭（road ↔ wideRoad）在同一連線 | 建議 | 實驗模式低速不切廣角 | 4.3 |
| B4 | 只為 opview 串流時不編碼車內鏡頭 | 建議 | 多佔一個編碼執行緒與 CPU | 4.4 |
| C1 | 精簡 modelV2（31 KB → 5.6 KB），含 `leadsV3`、`orientationRate` | **必要** | 資料鏈約 5 Mbps，熱點下嚴重延遲；沒有 leadsV3 時近距離警示、專業模式前車目標不動 | 5.1 |
| C2 | 其他 service 只送 opview 讀的欄位 | 建議 | 多耗 comma CPU 與頻寬 | 5.2 |
| C3 | 每個 service 最多約 33 Hz | 建議 | 100 Hz service 白白送 3 倍 | 5.3 |
| C4 | 資料通道壅塞時丟舊資料 | **必要** | 「車停了還顯示 98 km/h」，落後幾秒到幾十秒 | 5.4 |
| D1 | `radarState.opviewTracks` 精簡雷達點 | 建議 | 3D 道路畫面周圍車的距離 / 橫向只靠相機估 | 6.1 |
| D2 | `modelV2.orientationRate.z[0]` | 建議 | 本車轉向改用方向盤推算（較不準） | 5.1 |
| D3 | `deviceState` 的 MEM / CPU / TEMP、`opviewEgpu` | 選用 | 橫向 HUD 裝置狀態顯示「--」 | 6.2 |
| D4 | `selfdriveState.personality` | 選用 | 橫向 HUD 不顯示跟車個性 | 5.2 |
| D6 | `selfdriveState.engageable` | 選用（2026-11-30） | 專業模式 HUD 的實驗模式鈕，沒啟用時永遠半透明 | 5.2 |
| E1 | :5088 `/api/init`、`/api/models`、`/api/models/select` | 建議 | 主畫面不能讀寫車型 | 7 |
| E4 | :5088 同時聽 IPv4 與 IPv6 | 建議（2026-11-28） | 手機熱點拿到 comma 的 IPv6 時，車型 / OP 設定連不上（errno 111） | 7.1 |
| F1 | 舊 service 名稱別名（liveCalibration 等） | **必要**（新版 upstream） | 500 unknown service | 3.3 |
| F3 | 區網禁止 `bridge_services_in` | **必要**（安全） | 區網任何人可往 comma 發 cereal 訊息 | 3.3 |
| G1 | webrtcd 記憶體回收（malloc arena） | 選用（sp 系） | 長時間後 webrtcd RSS 只增不減 | 9.1 |
| G2 | 隱私模式拒絕車內鏡頭 | 選用 | — | 9.2 |
| H1 | 接受 label `opviewDebug` 的第二條 data channel | 選用（專業模式，2026-11-27） | 專業模式除錯區塊顯示「comma 未回應除錯通道」 | 8.1 |
| H2 | 除錯通道各類訊息（點雲、統計、錯誤、程序、加速度、橫向、事件、裝置、ping / pong） | 選用（專業模式） | 對應區塊沒有資料 | 8.2 |
| H3 | 主通道 `opviewDebugHealth`（每 2 秒） | 選用（專業模式，2026-11-28） | 除錯通道斷掉時看不出原因、不會自動重開 | 8.3 |
| H4 | 除錯通道單項失敗不拆整條通道 | 選用（專業模式，2026-11-28） | 某一項出錯，整條除錯通道就停 | 8.4 |

---

## 3. 連線與探索

### 3.1 webrtcd 對區網開放（A1）

- opview 直接連 `http://<comma IP>:5001`。上游 sunnypilot / openpilot 新版 webrtcd 預設只聽 `127.0.0.1`，要改成 `0.0.0.0`。
- **一定要有開關保護**。開關關閉時，非 localhost 的請求一律回 403。sunnylink / athena 從 127.0.0.1 來，行為和上游相同。
  ```python
  # sunnypilot 參考：WebrtcdHandler._dispatch_request
  if not remote_is_local and not opview_enabled(self.server.params):
    result = _json_response({"error": "forbidden", "message": "LAN access requires opview to be enabled"}, status=403)
  ```
- dragonpilot 系的 webrtcd 原本就聽 `0.0.0.0`（dashy 用），而且只有開關打開時 manager 才會啟動它（3.4）。

### 3.2 探索（A2）

opview 找 comma 的順序：
1. 上次連過的 IP（不同網段時略過）。
2. mDNS `_ssh._tcp`（comma 原本就有，不用改）。
3. 3 秒後同時掃描手機各網路介面的 /24 網段，看 port 5001。手機開熱點時 mDNS 常失效，靠的是這一步。

掃到的 IP 會再打 `GET http://<ip>:5001/schema?services=carState` 確認：要回 200，而且 body 含 `carState`。所以 `/schema` 也必須對區網開放（受同一個開關保護）。

**IPv4 / IPv6（2026-11-28）**：
- mDNS 可能解析出 comma 的 IPv6 位址。WebRTC（:5001）照常用。
- 呼叫 :5088 時，opview 優先用最近一次看到的 IPv4。
- 只有 IPv6 時，opview 會多搜尋 20 秒，等區網掃描找到 IPv4。
- comma 端建議讓 :5088 同時聽 IPv4 / IPv6（E4）。

### 3.3 `POST /stream` 請求格式（A3、F1、F3）

opview 送出的 JSON（`lib/system/webrtc/webrtcd_api.dart`）：
```json
{
  "sdp": "<offer SDP>",
  "initCamera": "road",              // 或 "wideRoad"
  "bridge_services_in": [],
  "bridge_services_out": ["carState", "selfdriveState", "controlsState", "modelV2", "liveCalibration",
                          "radarState", "longitudinalPlan", "deviceState", "roadCameraState"]
}
```
- 回應：`{"sdp": "<answer SDP>", "type": "answer"}`。
- 專業模式**不改請求內容**。手機在 offer 裡多建一條 label `opviewDebug` 的 data channel（第 8 節）。

各系要處理的事：

| 情況 | 處理方式 |
|---|---|
| 上游新版只認 `cameras` + `enabled` | 有 `initCamera`、沒有 `cameras`（或帶 `"client": "opview"`）時視為 opview 請求：`cameras = [initCamera]`、`enabled` 預設 True，丟掉不認得的欄位（sp `parse_stream_request`） |
| dp 系舊格式 | dp 原生用 `initCamera`；另外相容舊工具的 `cameras: ["road"]` |
| service 改名（F1） | 新版 upstream 把 `liveCalibration` 改成 `extrinsicsCalibration`、`roadCameraState` 改成 `narrowRoadCameraState`、`driverCameraState` 改成 `cabinCameraState`（capnp ordinal 與結構相同）。訂閱時換新名稱，送出時 `type` 換回舊名稱，opview 不用改。只在舊名稱不存在、新名稱存在時才轉換（sp `OPVIEW_SERVICE_ALIASES`） |
| 不認得的 service | 回 **500**（opview 依 500 顯示「comma 端 webrtcd 可能未更新」） |
| 區網請求帶 `bridge_services_in`（F3） | 回 **403**。只允許 localhost 帶 `bridge_services_in`，不能讓區網任何人往 comma 發 `testJoystick`、`can` 等訊息 |
| `initCamera` 不是 road / wideRoad / driver | 400 |

### 3.4 開關參數與程序（A4、A8）

各系列原本的開關參數都保留（設定畫面不用改），程式一律呼叫共用模組 `opview_enabled(params)`：任一個參數存在且為 True 就算開啟，分支沒有的參數直接略過。

| 系列 | 參數 | 設定畫面 |
|---|---|---|
| sunnypilot | `OpviewEnabled`（`PERSISTENT \| BACKUP, BOOL, "0"`） | 開發人員設定「Enable opview」；sunnylink settings UI |
| dragonpilot | `dp_dev_opview` | `dragonpilot/settings/min-feat.dev.opview.*` |

新分支建議用 `OpviewEnabled`。用到開關的地方（webrtcd 區網存取、process_config）都不要直接讀參數名稱。

`system/manager/process_config.py`（sp 參考；dp 只有 `opview()`，serverd 是 always_run）：
```python
from openpilot.system.opview import common as opview_common

def opview(started, params, CP):          # 行車中：影像 + cereal 資料
  return started and opview_common.opview_enabled(params)

def opview_enabled(started, params, CP):  # opviewd（:5088）：offroad 也要能讀寫車型
  return opview_common.opview_enabled(params)

NativeProcess("stream_encoderd", "openpilot/system/loggerd", ["./encoderd", "--stream"], or_(livestream, or_(notcar, opview))),
PythonProcess("webrtcd", "openpilot.system.webrtc.webrtcd", or_(livestream, or_(notcar, opview))),
PythonProcess("opviewd", "openpilot.sunnypilot.opview.opviewd", opview_enabled),
```

`selfdrive/selfdrived/selfdrived.py`（A8）：這些程序只提供手機畫面，當掉不應該擋住啟用。
```python
self.ignored_processes = {..., 'webrtcd', 'stream_encoderd', 'opviewd'}
```

### 3.5 連線生命週期（A5、A6、A7）

- **不逾時（A5）**：上游 sp webrtcd 的 session 有 300 秒逾時，是給 sunnylink 臨時看影像用的。opview 是整趟都開著的儀表，所以 opview session 改用 `run_body_session()`（只等斷線）。
- **踢掉舊連線（A6）**：新連線進來時，如果舊 session 是 opview，送 `{"type": "connectionReplaced", "data": "..."}`；其他 client 維持上游的 `disconnect`。opview 收到 `connectionReplaced` 會停止自動重連，避免兩台手機互搶。
- **ICE 綁定（A7）**：上游 sp 用 `_default_route_ip()` 綁定預設路由介面。comma 同時有 LTE 與 Wi-Fi 時，預設路由可能是 LTE，ICE 只產生 LTE 位址，熱點上的手機就連不到。opview session 一律 `bind_address=None`。
- **控制訊息**：opview 會解析主通道上開頭為 `{"type": "connectionReplaced" | "clockSync" | "disconnect" | "opviewDebugHealth"` 的訊息，這些不算 cereal 資料。

---

## 4. 影像

### 4.1 串流解析度：一律最大 720p（B1）

`system/loggerd/loggerd.h`。三個分支用同一段，livestream 編碼器（road / wideRoad / driver 或 cabin）都用 `livestream_width()` / `livestream_height()`：

```cpp
// opview / livestream 串流解析度（opview 的三個分支 dplcc、dp0111pre、Candy0707 test 都用同一段）：一律最大 720p。
//   comma 3（tici）、comma 3X（tizi）：AR0231 / OX03C10 1928x1208 → 1152x720（等比例，1.6:1）
//   comma 4（mici）：OS04C10 1344x760 → 1280x720（與 sunnypilot 上游相同）
//   其他（PC）：-1 = 不指定（原尺寸）
inline int livestream_width() {
  switch (Hardware::get_device_type()) {
    case cereal::InitData::DeviceType::TICI:
    case cereal::InitData::DeviceType::TIZI: return 1152;
    case cereal::InitData::DeviceType::MICI: return 1280;
    default: return -1;
  }
}

inline int livestream_height() {
  switch (Hardware::get_device_type()) {
    case cereal::InitData::DeviceType::TICI:
    case cereal::InitData::DeviceType::TIZI:
    case cereal::InitData::DeviceType::MICI: return 720;
    default: return -1;
  }
}
...
  .frame_width = livestream_width(),
  .frame_height = livestream_height(),
```

| 裝置 | 鏡頭原尺寸 | 串流尺寸 |
|---|---|---|
| comma 3（tici） | 1928×1208 | 1152×720 |
| comma 3X（tizi） | 1928×1208 | 1152×720 |
| comma 4（mici） | 1344×760 | 1280×720 |

- **與上游 sunnypilot 不同（刻意）**：上游只處理 tizi / mici，comma 3（tici）不指定、送原尺寸 1928×1208，多數手機的硬體 H.264 解碼器撐不住。這裡把 tici 也設成 1152×720。
- comma 4 原尺寸只比 720 高一點（760），縮到 1280×720 是上游的值；長寬比 1.768 → 1.778，差約 0.5%，opview 依實際影像尺寸換算，不影響投影。
- Candy0707 test 的 `Hardware::get_device_type()` 已不支援 tici（只認 tizi / mici），多一個 case 不影響，保留是為了三個分支同一段。
- dragonpilot 原本為 tici 加的 `.max_frame_width = 1440`（等比例 1440×902）已從 livestream 編碼器拿掉；`EncoderInfo.max_frame_width` 欄位與 encoder.cc 的處理保留，沒有其他編碼器使用。
- v4l 編碼器縮小不耗 CPU。opview 依 `deviceState.deviceType` + `roadCameraState.sensor` 選相機內參，再依影像實際尺寸換算，comma 端不用送縮放資訊。

### 4.2 動態位元率（B2）

分兩段。

1. **encoderd 依參數改位元率**（`system/loggerd/encoderd.cc`）：live 編碼器每一幀讀 `LivestreamEncoderBitrate`、`LivestreamRequestKeyframe`。
   ```cpp
   void encoder_set_bitrate(std::unique_ptr<Encoder> &e) {
     static Params params;
     std::string val = params.get("LivestreamEncoderBitrate");
     if (val.empty()) return;
     e->set_bitrate(std::stoi(val));
   }
   // encoder_thread 內：if (cam_info.encoder_infos[i].is_live) { encoder_set_bitrate(...); encoder_request_keyframe(...); }
   ```
   - dp 系用 `EncoderInfo.adaptive_bitrate = true` 標記。
   - `params_keys.h`：`{"LivestreamEncoderBitrate", {CLEAR_ON_MANAGER_START | DONT_LOG, INT}}`；`LivestreamRequestKeyframe` 為 BOOL。
2. **webrtcd 依丟包率調整**（`LivestreamBitrateController`）：
   - 三級 `[500_000, 1_500_000, STREAM_BITRATE(預設 5_000_000)]`，每 0.2 秒取樣一次。
   - 丟包率 ≥ 10% 立刻降一級；≥ 5% 連續 5 次才降。
   - 丟包 0 連續 `up_samples` 次升一級。每降一次，`up_samples` 加倍（指數退避）。
   - 丟包率來源：
     - sp（libdatachannel）：receiver report 的 `fraction_lost / 256`。
     - dp（aiortc）：`getStats()` 的 `remote-inbound-rtp.packetsLost` / `outbound-rtp.packetsSent` 差值。
   - 資料通道訊息 `livestreamSettings {"quality": "high"|"med"|"low"|"auto"}` 可手動固定（opview 目前不送，預設自動）。
   - 連線開始時寫 `LivestreamRequestKeyframe = True`，讓手機馬上拿到關鍵幀；結束時寫回 False。

### 4.3 換鏡頭（B3）

- opview 在實驗模式低速時送 `{"type": "livestreamCameraSwitch", "data": {"camera": "wideRoad"}}`，高速再換回 `road`，同一條連線、不重連。
- webrtcd 要處理這個訊息：只有 1 個 video track 時呼叫 `track.switch_camera()`。
- `device/video.py` 的 `camera_to_sock_mapping` 要有 `road` / `wideRoad`：

| 系列 | road | wideRoad |
|---|---|---|
| sunnypilot 新版 | `livestreamNarrowRoadEncodeData` | `livestreamWideRoadEncodeData` |
| dragonpilot | `livestreamRoadEncodeData` | `livestreamWideRoadEncodeData` |

### 4.4 只為 opview 串流時不編碼車內鏡頭（B4，建議）

上游 `encoderd --stream` 一律編碼三顆鏡頭（road、wideRoad、driver / cabin），但 opview 只看道路 / 廣角。三個分支用同一套規則（`system/loggerd/encoderd.cc`）：

- 啟動時 `opview_enabled_param()`（`OpviewEnabled` / `dp_dev_opview` 任一，`checkKey` 保護）成立且 `IsLiveStreaming` 不成立 → 車內鏡頭的編碼執行緒延後啟動，每 0.5 秒看一次 `IsLiveStreaming`，成立才開始編碼。
- manager 不會重啟已經在跑的 stream_encoderd，所以要在 encoderd 裡自己補開。
- 延後的編碼器用自己的 `EncoderdState`（`max_waiting = 1`），不參與道路 / 廣角已完成的啟動同步。
- opview 沒開（notcar、bodyteleop）時行為與上游相同。

誰會寫 `IsLiveStreaming`：

| 系列 | 寫入者 | 參數定義 |
|---|---|---|
| sunnypilot（Candy0707 test） | sunnylink / athena 開始 livestream | 原生 `{CLEAR_ON_MANAGER_START \| CLEAR_ON_IGNITION_ON, BOOL}` |
| dragonpilot（dplcc、dp0111pre） | webrtcd 收到 `initCamera: "driver"` 或 `livestreamCameraSwitch` 到 driver 時（`request_driver_stream()`） | 2026-12-01 新增到 `common/params_keys.h`，旗標同 sunnypilot |

效益：省一個編碼執行緒（VisionIPC 讀取、硬體編碼器緩衝區、約 5 Mbps 的 msgq 發佈量）。實際省多少 CPU 請用 `opview_cpu_probe.py` 量 stream_encoderd。這是與上游不同的刻意修改。

## 5. 精簡資料鏈

所有精簡**只套用在 opview session**。sunnylink / athena 的資料照上游，整筆 `to_dict()`。

### 5.1 modelV2 精簡（C1、D2）

完整 `to_dict()` 約 31 KB／筆（20 Hz ≈ 5 Mbps）。精簡後約 5.6 KB（≈ 0.9 Mbps），數值四捨五入到小數 3 位：

```python
def compact_model_v2(model) -> dict:
  return {
    "frameId": model.frameId,
    "position": _xyz(model.position),                         # x / y / z
    "laneLines": [_xyz(line) for line in model.laneLines],
    "laneLineProbs": _r3(model.laneLineProbs),
    "roadEdges": [_xyz(e) for e in model.roadEdges],
    "roadEdgeStds": _r3(model.roadEdgeStds),
    "acceleration": {"x": _r3(model.acceleration.x)},
    # 本車轉向角速度，只送 t = 0 那一點（3D 道路畫面：扣掉本車轉向、連續車頭角度）
    "orientationRate": {"z": _r3([model.orientationRate.z[0]] if len(model.orientationRate.z) else [])},
    # 純視覺前車：近距離警示、3D 道路畫面、專業模式的前車目標（lead[0] / lead[1] 標籤）
    "leadsV3": [{"prob": round(lead.prob, 3), "x": _r3(lead.x), "y": _r3(lead.y)} for lead in model.leadsV3],
  }
```
- **opview 之後若要用 modelV2 其他欄位，comma 端要一起加。** 這是最常漏的地方。
- 舊 comma 沒有 `orientationRate` 時，opview 改用方向盤角度推算本車轉向：功能照常，只是較不準。
- 沒有 `leadsV3` 時：
  - 近距離警示不會觸發。開啟警示後，log 會記「comma 端 modelV2 沒有 leadsV3（webrtcd 未更新）」。
  - 專業模式的前車目標不顯示。

### 5.2 其他 service 只送需要的欄位（C2、D4、D6）

opview 讀的欄位（對照 `lib/selfdrive/ui/ui_state.dart` 的 `apply*`）。webrtcd 用表格 `OPVIEW_COMPACT_FIELDS` 加 `compact_fields()` 取欄位，欄位不存在的分支自動略過。

| service（opview 端名稱） | 欄位 | opview 用途 |
|---|---|---|
| carState | `vEgo` `aEgo` `steeringAngleDeg` `leftBlinker` `rightBlinker` `leftBlindspot` `rightBlindspot` `gearShifter` `standstill` `gasPressed` `vEgoCluster` `vCruiseCluster` | 車速、方向燈、盲點、P 檔判斷、起步提醒、專業模式 HUD |
| selfdriveState | `enabled` `engageable` `experimentalMode` `alertText1` `alertText2` `alertSize` `alertStatus` `state` `personality` | 啟用狀態、警示、實驗模式、跟車個性；`engageable` 給專業模式 HUD 的實驗模式鈕（2026-11-30） |
| controlsState | `vCruiseDEPRECATED` | 舊分支的設定速度（沒有 vCruiseCluster 時） |
| radarState | `leadOne`、`leadTwo` 各取 `status` `present` `dRel` `yRel` `vRel` `vLead` `aLeadK` `modelProb` `radar` | 前車框、車距、3D 道路畫面前車、起步提醒、專業模式的原版前車三角 |
| longitudinalPlan | `allowThrottle` | 油門允許狀態 |
| deviceState | `deviceType` `started` `memoryUsagePercent` `cpuUsagePercent` `maxTempC` | 相機內參選擇、橫向 HUD 裝置狀態 |
| liveCalibration | `calStatus` `rpyCalib` `wideFromDeviceEuler` `height` | 投影校正 |
| roadCameraState | `sensor` | 相機內參（ar0231 / ox03c10 / os04c10） |
| modelV2 | 見 5.1 | — |

注意事項：
- **前車有沒有**：dragonpilot 舊 cereal 叫 `status`，openpilot / sunnypilot 新版改名 `present`（同 @11）。兩個都要列。只列 `status` 時，新版分支 opview 會判定「沒有前車」，鎖定框與車距都不見（2026-11-13 踩過）。
- enum 一律送名稱字串（`'drive'`、`'calibrated'`），與 `to_dict()` 相同。
- 實測 JSON 大小：
  - longitudinalPlan：2.0 KB → 約 0.05 KB
  - carState：1.6 KB → 約 0.3 KB
  - controlsState：1.6 KB → 約 0.05 KB
  - radarState：1.0 KB → 約 0.3 KB

### 5.3 每個 service 最多約 33 Hz（C3）

opview 只在 modelV2（20 Hz）到達時重畫，carState、controlsState 這類 100 Hz 的 service 多送也看不到。每個 service 送出間隔至少 30 ms（共用模組 `OPVIEW_MIN_SEND_INTERVAL = 0.03`，在 `OpviewOutgoing.encode()` 裡）。20 Hz 以下的 service 不受影響。

### 5.4 資料通道壅塞處理（C4）

data channel 是可靠、有序的，送出佇列沒有上限。網路（例如 iPhone 熱點）或 comma CPU 跟不上時，舊訊息會越積越多、照順序晚到。處理方式：壅塞時這一輪不送。SubMaster 只留最新值，恢復後送出的就是最新資料。

| 系列 | 判斷方式 |
|---|---|
| dragonpilot（aiortc） | `ch.bufferedAmount > OPVIEW_MAX_BUFFERED_BYTES`（256 KB）時這一輪不送 |
| sunnypilot（libdatachannel） | **只能看 `send()` 的回傳值**：False = 進了緩衝佇列，之後暫停 0.2 秒（`OPVIEW_BACKOFF_S`） |

> ⚠️ **libdatachannel 版絕對不要呼叫 `buffered_amount()`**。實車 rlog 顯示呼叫後 webrtcd 事件迴圈卡死（連線後 CPU 不再增加、資料 0 筆、影像只有 1 張），約 12 秒後 SIGSEGV（exitCode -11）。上游 webrtcd / teleoprtc 也只用 `is_open()` 與 `send()`。

壅塞開始與恢復各記一行 warning（恢復時寫出丟了幾筆），方便從 log 判斷網路問題。

---

## 6. 附加欄位（comma 端自己組，不是 cereal 原有）

舊版 opview 會忽略不認得的欄位。comma 端沒附時，opview 有各自的退路（見第 2 節總表）。

### 6.1 `radarState.opviewTracks`：精簡雷達點（D1）

- **用途**：讓手機的相機目標對到雷達點，40 m 內的位置改用雷達量到的距離 / 橫向。
- **格式**：`"opviewTracks": [[trackId, dRel, yRel, vRel], ...]`
  - 小數 1 位；`yRel` 左正（opview 自己取負號）。
  - 只送前方 `0 < dRel ≤ 45 m` 的點（opview 要求 40 m 內準確，多 5 m 給配對容錯）。
- **頻率**：10 Hz。radarState 20 Hz，隔一筆附一次；沒附的那筆，opview 保留上一次的點。超過 0.5 秒沒收到新軌跡就送空陣列。
- **來源 service**：`radarTracks`（openpilot 新版）或 `liveTracks`（dragonpilot 舊 cereal），哪個在 `SERVICE_LIST` 就用哪個，`conflate=True`。兩個都沒有的分支不附。
- **measured 過濾的坑**：
  - 只送 `measured` 的點，**但整筆沒有任何 measured 時不要過濾**。
  - 原因：Candy0707/opendbc 的 Toyota 雷達程式不設 measured；新版 opendbc 還把 measured 移進 deprecated 群組，直接讀會 AttributeError。這些點本身已經用 VALID / 分數 > 50 篩過。
  - 只用 measured 過濾的話，一個點都送不出去（v2.0.10 修正）。
  - 共用模組 `OpviewTracksReader` 已有這個退路，三個分支行為相同（2026-12-01 起 dp 也一樣）。
- **診斷**：每秒附一次 `"opviewTracksSrc": {"src", "rx", "raw", "meas", "age", "err"?}`。opview log 每 60 秒列出「雷達點（60 秒）：收到 N 次，平均 x 點…｜comma 端：來源 radarTracks、每秒收到 n 筆…」，看得出 comma 端有沒有收到軌跡。
- **頻寬**：實測 TSS2 每筆約 7 點、≤ 0.25 KB，≤ 20 kbps（影像的 0.4%）。
- 專業模式另外在除錯通道送 0–120 m 的完整點雲（8.2），主通道的 0–45 m 不變。

### 6.2 `deviceState.opviewEgpu`（D3）

- **格式**：`{"present", "active", "loading", "compiled"}`，全部是 bool；Params 每 1 秒最多讀一次。
- 共用模組 `OpviewEgpuReader` 啟動時看參數存不存在，決定是哪一種 eGPU：

| 有這個參數 | 類型 | 讀法 |
|---|---|---|
| `UsbGpuPresent` | dragonpilot（dplcc、dp0111pre） | `present` = UsbGpuPresent、`compiled` = UsbGpuCompiled、`active` = 兩者都成立、`loading` 固定 False |
| `ChestnutActive` | sunnypilot chestnut（Candy0707 test 等） | `present` = `chestnut_present()` 或 active / loading、`loading` = ChestnutLoading、`active` = ChestnutActive、`compiled` 固定 True |
| 都沒有 | 沒有 eGPU | 全部 False，不丟例外 |

- 新的 eGPU 實作要接，在 `OpviewEgpuReader` 加一種類型（改共用來源，再複製到各分支）。
- `memoryUsagePercent` / `cpuUsagePercent` / `maxTempC` 是 deviceState 原有欄位，已在 5.2 的欄位表。

---

## 7. :5088 設定服務（E1、E4）

opview 的車型讀寫走 `http://<comma>:5088`。
- dp：dashy `serverd`，原生就有車型端點（參考檔 `dragonpilot/serverd.py`）。
- sp：沒有 dashy，用 `opviewd.py`。manager 在 `OpviewEnabled` 時啟動，offroad 也跑。

| 方法 | 路徑 | 請求 | 回應 |
|---|---|---|---|
| GET | `/api/init` | — | sp：`{"branch": "sp", "opview": true, "isOffroad": bool}`；dp：dashy 原生（含 `dp_dev_dashy` 等） |
| GET | `/api/models` | — | `{"model_list": {品牌: [車型, …]}, "selected_model": "<車型>" \| "", "apply_hint"?: "..."}` |
| POST | `/api/models/select` | `{"selected_model": "<車型>" \| "[AUTO]" \| ""}` | 200；`[AUTO]` 或空字串 = 清除（自動偵測） |

- **分支判斷**：opview 以 `/api/init` 的 `branch == "sp"` 判斷是 sunnypilot，「OP 設定」按鈕就改開 sunnylink 網頁，而不是 :5088 網頁。所以 sp 的 `/api/init` **刻意不帶** `dp_dev_dashy`。
- **sp 車型寫入**：寫 `CarPlatformBundle`（`{**car_list[name], "name": name}`），與設定 → 車輛 → 車型選擇相同，下次發動生效。
- **錯誤訊息**：回應的 `error` 字串 opview 會直接顯示給使用者，請寫中文。

### 7.1 IPv4 + IPv6 雙協定（E4，2026-11-28）

手機開熱點時，comma 常同時有 IPv6 全域位址。舊版 :5088 只聽 `0.0.0.0`，手機拿 IPv6 連就被拒（errno 111）。

| 系列 | 做法 |
|---|---|
| dp serverd（aiohttp） | `web.run_app` 改成 `AppRunner`，每個位址一個 `TCPSite`，預設 `("0.0.0.0", "::")`。asyncio 會對 IPv6 socket 設 `IPV6_V6ONLY`，兩個不互搶。某個位址綁不上只記 warning，至少一個成功就繼續。自己掛 SIGINT / SIGTERM，收到時照樣執行 `on_cleanup`（與 `run_app` 相同）。`--host` 可重複指定 |
| sp opviewd（ThreadingHTTPServer） | 預設 `--host ::`；IPv6 socket 設 `IPV6_V6ONLY = 0`，同一個 socket 收 IPv4；系統沒有 IPv6 時自動改聽 `0.0.0.0` |

opview 端：
- IPv4 優先。
- URL 一律用 `Uri(host: …)` 組，IPv6 自動加中括號。
- IPv6 被拒或連不到時，自動改試已知的 IPv4（`lib/services/comma_host.dart`）。

---

## 8. 專業模式除錯通道（H1–H4，選用）

opview 開發者選項的「專業模式」會在同一條 WebRTC 連線上多開一條 data channel，送除錯用的資料。沒開專業模式就沒有這條通道，comma 端不會多送任何東西。參考實作見兩份 `webrtcd.py` 的「opview 專業除錯模式」區塊。

### 8.1 接受第二條通道（H1）

- 手機建立 label **`opviewDebug`** 的 data channel。2026-11-28 起是可靠、有序的通道；之前是 `ordered=false, maxRetransmits=0`。comma 端照手機給的設定接受，兩種都要能用。
- 除錯通道的實作都在共用模組：`OpviewDebugLinkAiortc`（aiortc）、`OpviewDebugLinkLdc`（libdatachannel），webrtcd 只要把 label `opviewDebug` 的通道交給它。
- **teleoprtc 只接受 label `data`**，所以要另外攔：
  - aiortc（dp）：另外註冊 `peer_connection.on("datachannel")`，label 是 `opviewDebug` 的交給除錯模組，其他照原本流程。
  - libdatachannel（sp）：包住 `on_data_channel`，呼叫原本的 `_on_incoming_datachannel` 之前先分流。callback 來自 native 執行緒，交給 asyncio 時要用 `loop.call_soon_threadsafe`；**一樣不能呼叫 `buffered_amount()`**。
- 通道關閉或 `send()` 丟例外時只停用除錯模組，**絕不能讓例外傳到主通道的送出迴圈**。

### 8.2 訊息（H2）

全部是 JSON，緊湊格式、不含空白。時間 `t` 用 `time.monotonic_ns()`，與 Python 發佈的 logMonoTime 同一個時鐘。

| type | 方向 / 頻率 | 內容 | 資料來源 |
|---|---|---|---|
| `opviewDebug` | comma → 手機，10 Hz | 0–120 m 雷達點雲：`seq` `src` `n` `age` `cut` `pts`。新版 RadarPoint 每點 4 個值 `[id,dRel,yRel,vRel]`；舊版有 measured 時 7 個值 `[...,aRel,yvRel,measured]`。單筆 ≤ 1000 B，遠處超出的點捨棄並記在 `cut` | radarTracks / liveTracks |
| `opviewDebugStats` | 1 Hz | 主通道每個 service 的訊息數與 bytes、除錯通道統計、壅塞次數、送出迴圈最大間隔、主通道佇列、雷達來源 | webrtcd 自己統計 |
| `opviewDebugErr` | 有錯誤時，每秒最多 10 筆 | `wall` `lvl` `d`（程序） `src`（檔名:行號） `msg` `exc`（traceback，過長保留結尾） `drop`；單筆 ≤ 4000 B | errorLogMessage |
| `opviewDebugProc` | 程序狀態改變時 | `name` `running` `should` `exit`；剛連上時只送異常的 | managerState |
| `opviewDebugAccel` | 20 Hz | `e` = aEgo、`c` = carControl.actuators.accel、`o` = carOutput.actuatorsOutput.accel | carState、carControl、carOutput |
| `opviewDebugLat` | 10 Hz | `sa` `sp` `la` `mode`（torque / angle / pid / other） `dsa` `lat` `dlat` | carState、carControl、controlsState、liveParameters 或 vehicleParameters |
| `opviewDebugEvents` | selfdrived 每秒或有變化時 | `ev`：onroadEvents `[名稱, 旗標]`；`sp`：onroadEventsSP（sp 才有，dp 為 null） | onroadEvents、onroadEventsSP |
| `opviewDebugDev` | 1 Hz | `cpu` `max` `mem` `fan` `free` | deviceState |
| `opviewDebugPing` | 手機 → comma，1 Hz | `t0`：手機時鐘 µs | — |
| `opviewDebugPong` | 收到 ping 立刻回 | `t0`（原值）、`tc`：comma 單調時鐘 ns。手機用 RTT 最小的幾次估時鐘差，算主通道端到端延遲 | — |

移植時要核對的 schema 欄位，見第 13 節的核對表。dp 與 sp 欄位名稱的差異如下：
- roll 在 dp 是 `liveParameters`，新版 sp 是 `vehicleParameters`。
- 雷達點新版沒有 measured。
- dp 沒有 onroadEventsSP。

這些參考實作都已處理，讀不到的欄位一律送 null。

### 8.2.1 訂閱分批建立（2026-12-01）

除錯通道接上時要訂閱 8–10 個 service（errorLogMessage、managerState、deviceState、carState、carControl、carOutput、controlsState、roll 來源、onroadEvents(SP)）。原本一次建立，都在送出迴圈的執行緒上，實車 log 看到專業模式剛打開時主通道停約 1 秒。

共用模組改成：`_open_socks()` 只排隊，`tick()` 每一輪最多建立一個（約 10 ms 一輪），中間讓出事件迴圈，主通道照常送。順序是 errorLogMessage、managerState 最先（不 conflate，越早訂閱越不會漏錯誤），其次 deviceState、加速度 / 橫向、事件。全部建好時 comma 端 log 會記：

```
opview debug: subscriptions ready (cost N ms, max N ms, span N ms)
```

`cost` 是建立 socket 本身的總時間、`max` 是單一個最久、`span` 是從排隊到全部完成。實車看這行就能確認原本 1 秒的停頓是不是這裡造成的。

### 8.3 主通道回報除錯通道狀態（H3，2026-11-28）

開過除錯通道之後，comma 每 2 秒在**主通道**送一筆：
```json
{"type": "opviewDebugHealth", "attached": true, "state": "open", "buf": 640, "sent": 1234, "idle": 0.1, "err": ""}
```
- `buf`：除錯通道送出佇列，單位 bytes（libdatachannel 為 null）。
- `idle`：距上次成功送出的秒數。
- `err`：最後一個錯誤，例如 `send 失敗：InvalidStateError: …`、`deviceState: KeyError: …`。

opview 端的處理：
- 除錯區塊標題顯示「comma 端除錯通道已中斷：原因」或「卡住（佇列 N B）」。
- comma 說已中斷時，自動重開除錯通道：每 15 秒最多一次，每段連線最多 5 次。
- 舊版 opview 會把這筆當成未知訊息忽略。

### 8.4 單項失敗不拆整條通道（H4，2026-11-28）

除錯模組每一輪依序處理：錯誤訊息、程序、加速度 / 橫向、onroadEvents、裝置狀態、統計、點雲。**每一項各自 try**：
- 失敗的那項記錄原因（同一項 60 秒內只寫一次 log）。
- 把 traceback 當成 `opviewDebugErr` 送到手機，`d` 為 `webrtcd`、`src` 為「opview 除錯通道」。
- 其他項照常送。

舊版是任何一項丟例外就整條 detach，手機只看到「comma 未回應」，查不出原因。

---

## 9. 其他

### 9.1 webrtcd 記憶體回收（G1，sp 系選用）

webrtcd 有多條執行緒（HTTP、asyncio、libdatachannel），glibc 預設最多開「CPU 核心數 × 8」個 malloc arena，RSS 只增不減。mici 空閒記憶體常態約 20 MB 時，曾因此引起 commIssue。做法：
1. `main()` 最前面（建立其他執行緒之前）呼叫 `mallopt(M_ARENA_MAX, 2)`。
2. 沒有任何 session 後 1 秒，執行 `gc.collect()` + `malloc_trim(0)`，並記錄前後的 RSS。

非 glibc 時兩者都不做事。

### 9.2 隱私模式（G2，sp 系選用）

`PrivacyMode` 開啟時，webrtcd 拒絕 `driver` 鏡頭（403）。opview 只看道路鏡頭，不受影響。

### 9.3 不要做的事

- 不要改模型推論、radard、MPC、控制、CAN 來配合 opview。opview 只讀資料；寫入只有 :5088 的三組端點。
- 不要讓 opview 相容層影響 sunnylink / athena 的 livestream（localhost 來的請求一律走上游路徑）。
- 不要用 `to_dict()` 整筆送 modelV2 給 opview。
- 不要在單一分支修改 `system/opview/` 的檔案（改共用來源，再複製到每個分支）。
- libdatachannel 版不要呼叫 `buffered_amount()`（5.4、8.1）。

---

## 10. opview 端各功能需要的 comma 端項目（反查）

| opview 功能 | 需要 |
|---|---|
| 連線、影像、基本 HUD | A1–A4、A7（sp）、B1、C1、C4、F1、F3 |
| 不會每 5 分鐘斷線 | A5（sp） |
| 實驗模式低速切廣角 | B3 |
| 3D 道路畫面（相機目標 + 雷達） | C1（orientationRate、leadsV3）、D1 |
| 近距離警示 | C1（leadsV3） |
| 起步提醒（前車起步 / 綠燈） | 5.2 的 carState、radarState、modelV2 |
| 橫向 HUD 裝置狀態、跟車個性、eGPU | D3、D4 |
| 主畫面車型讀寫 | E1 |
| 專業模式道路畫面（sp HUD、原版前車三角、方向燈 / 盲點） | 5.2（含 engageable）、C1（leadsV3） |
| 專業模式除錯區塊、雷達點雲、加速度趨勢、裝置狀態、onroadEvents、錯誤列表 | H1–H4 |

---

## 11. 兩系差異速查

共用模組（`system/opview/`）已經吸收的差異（執行時偵測，不用改程式）：

| 項目 | dragonpilot | sunnypilot / upstream 新版 | 共用模組怎麼處理 |
|---|---|---|---|
| cereal 匯入 | 頂層 `cereal` | `openpilot.cereal` | 先試頂層，失敗再用 `openpilot.cereal` |
| 開關參數 | `dp_dev_opview` | `OpviewEnabled` | `opview_enabled()` 兩個都看 |
| service 名稱 | 舊名稱（liveCalibration…） | 可能已改名 | `resolve_opview_services()` / `opview_outgoing_names()` |
| 前車欄位 | `status` | `present` | 欄位表兩個都列，讀不到就略過 |
| 雷達軌跡 service | `liveTracks` 或 `radarTracks` | `radarTracks` | 看 `SERVICE_LIST` |
| RadarPoint measured | 有（Toyota 設定） | 新版 opendbc 沒有 | 整筆沒有 measured 就不過濾 |
| roll 來源（專業模式橫向） | `liveParameters` | `vehicleParameters` | 看 `SERVICE_LIST` |
| onroadEventsSP | 沒有 | 有 | 有才訂閱，沒有送 null |
| eGPU | `UsbGpuPresent` / `UsbGpuCompiled` | `ChestnutActive` / `ChestnutLoading` | 看參數存不存在（6.2） |

各分支自己的檔案仍然不同的地方（傳輸層，無法共用）：

| 項目 | dragonpilot（dplcc / dp0111pre） | sunnypilot / upstream 新版（Candy test 等） |
|---|---|---|
| webrtcd 底層 | aiortc + aiohttp | libdatachannel + ThreadingHTTPServer |
| 監聽 | 原生 `0.0.0.0:5001` | 上游 `127.0.0.1` → 改 `0.0.0.0` + `opview_enabled()` 擋區網 |
| 請求格式 | 原生 `initCamera` | 上游 `cameras` + `enabled` → 轉換層 |
| 區網帶 `bridge_services_in`（F3） | 允許（dp 的 bodyteleop 網頁需要；webrtcd 只在 opview / notcar 時啟動） | 403 |
| session 逾時 | 無 | 上游 300 秒 → opview 不逾時 |
| :5088 | dashy `serverd`（always_run） | `opviewd`（opview 開啟時） |
| 道路鏡頭 encode service | `livestreamRoadEncodeData` | `livestreamNarrowRoadEncodeData` |
| 壅塞判斷 | `bufferedAmount > OPVIEW_MAX_BUFFERED_BYTES` | `send()` 回傳值（禁止 `buffered_amount()`） |
| 丟包率 | `getStats()` | receiver report `fraction_lost` |
| 除錯通道接法 | `peer_connection.on("datachannel")` → `OpviewDebugLinkAiortc` | 包住 `on_data_channel` + `call_soon_threadsafe` → `OpviewDebugLinkLdc` |
| aiortc 版本注意 | 1.14 的不可靠模式通道有已知問題，opview 已改用可靠通道 | — |
| 串流尺寸 | 全部最大 720p（4.1，同一段程式） | 同左 |

---

## 12. 驗證清單

comma 端（SSH）：
```bash
# 1. 開關
cat /data/params/d/OpviewEnabled        # 或 dp_dev_opview，要是 1
# 2. 程序（行車中 / 或 notcar）
ps aux | grep -E "webrtcd|encoderd --stream|opviewd|serverd" | grep -v grep
# 3. 區網探索（從手機同網段的電腦）
curl -s "http://<comma IP>:5001/schema?services=carState" | head -c 200     # 200，含 carState
# 4. 開關關閉時區網要被擋
curl -s -o /dev/null -w "%{http_code}\n" "http://<comma IP>:5001/schema?services=carState"   # 403
# 5. :5088（含 IPv6）
ss -ltnp | grep 5088          # dp：0.0.0.0:5088 與 [::]:5088；sp：[::]:5088
curl -s http://<comma IP>:5088/api/init
# 6. 語法與測試
python -m py_compile system/webrtc/webrtcd.py
pytest openpilot/system/webrtc/tests/test_opview.py openpilot/sunnypilot/opview/tests/test_opviewd.py   # sp
```

opview 端（App → 分享 log；專業模式另有分享報告）：

| log 內容 | 代表 |
|---|---|
| `camera switch → wideRoad (same connection)` | B3 正常 |
| `前車資料（60 秒）：radarState N 筆，有 leadOne …，欄位 present/status` | 欄位顯示「無（看不出有沒有前車）」= 5.2 前車欄位漏了 |
| `雷達點（60 秒）：沒收到（comma 端 webrtcd 未更新）` | 6.1 沒做 |
| `雷達點（60 秒）：…來源 無（找不到 radarTracks / liveTracks）` | 分支沒有雷達軌跡 service |
| `雷達點 … measured 0`、平均 0 點 | measured 退路沒做（6.1） |
| `近距離警示：comma 端 modelV2 沒有 leadsV3` | 5.1 沒加 leadsV3 |
| `data lag …ms` 一直出現 | 5.4 壅塞處理或 5.1 精簡沒做，或網路太差 |
| 「comma 端 webrtcd 可能未更新」 | 3.3 請求格式 / service 名稱不認得 |
| 橫向 HUD MEM / CPU / TEMP 顯示「--」 | 6.2 沒做 |
| `:5088 用 <IPv6> 連不到 … 改試 <IPv4>` | E4 沒做（opview 已自動退回 IPv4） |
| `debug 10s: … pong 0/N …`、除錯區塊「comma 未回應除錯通道（webrtcd 未更新？）」 | H1 沒做，或 comma 端 webrtcd 是舊版 |
| 除錯區塊「comma 端除錯通道已中斷：…」/「卡住：…」 | H3 有回報；看冒號後面的原因 |

實車：
- 熱點下開 10 分鐘以上，影像不卡、車速不落後。
- 停車時 opview 車速歸零的延遲要在 1 秒內。
- 實驗模式低速切廣角正常。
- 專業模式開 5 分鐘以上，中間斷線重連一次，pong 持續增加、裝置狀態有資料。

---

## 13. 各分支完成狀態（2026-12-01 統一後）

三個分支的 `system/opview/`（`common.py`、`stream.py`、tests）位元組完全相同，所以 C、D、H 各項行為一致。
✓ = 已做，n/a = 該系列不需要。

| 項目 | dplcc | dp0111pre | Candy0707 test |
|---|---|---|---|
| 共用模組 `system/opview/` | ✓ | ✓ | ✓ |
| A1–A4、F1 | ✓ | ✓ | ✓ |
| F3 區網禁止 `bridge_services_in` | 刻意不做（bodyteleop） | 刻意不做（bodyteleop） | ✓ |
| A5、A7（不逾時、不綁定路由） | n/a | n/a | ✓ |
| A6 connectionReplaced | ✓ | ✓ | ✓ |
| B1 串流最大 720p（含 comma 3） | ✓ | ✓ | ✓ |
| B4 只為 opview 時不編碼車內鏡頭 | ✓（2026-12-01） | ✓（2026-12-01） | ✓ |
| C1 精簡 modelV2、C3 33 Hz、C4 壅塞 | ✓ | ✓ | ✓ |
| D1 opviewTracks（含沒有 measured 的退路） | ✓ | ✓ | ✓ |
| D3 MEM / CPU / TEMP、opviewEgpu | ✓（UsbGpu） | ✓（UsbGpu） | ✓（chestnut） |
| D4 personality、D6 engageable | ✓ | ✓ | ✓ |
| E1 車型 | ✓（dashy 原生） | ✓（dashy 原生） | ✓（opviewd） |
| E4 :5088 雙協定 | ✓ | ✓ | ✓ |
| H1–H4 專業模式除錯通道 | ✓ | ✓ | ✓ |
| G1 記憶體回收 | n/a | n/a | ✓ |

2026-12-01 統一時的行為變化：
- **dplcc / dp0111pre**：主通道 radarState 多附每秒一次的 `opviewTracksSrc` 診斷；雷達點改用「整筆沒有 measured 就不過濾」的退路（Toyota 雷達有設 measured，實際輸出不變）；service 別名轉換（舊名稱仍存在，不會轉換）；comma 3 串流從 1440×902 改成 1152×720。
- **Candy0707 test**：補上 eGPU、personality、MEM / CPU / TEMP。

驗證方式：
- 共用模組測試在兩種匯入結構（頂層 `cereal` / 只有 `openpilot.cereal`）下都通過（17 項）。
- Candy 的 `test_opview.py`（21 項）、`test_opviewd.py`（11 項，IPv6 那項因沙箱沒有 IPv6 略過）用 stub 環境跑過。原本 2 項測試的預期值與現行精簡欄位不符（carState 假資料、cruiseState），已一併更正。
- dp webrtcd 的送出、壅塞與兩種除錯通道（aiortc / libdatachannel）用假通道測過。
- **還沒在實車驗證**；dp 的 `test_stream_session.py` 需要 aiortc，沙箱沒有。

---

## 14. 頻寬與負載參考（實測 / 估算）

| 項目 | 數值 |
|---|---|
| 影像 | 動態 0.5 / 1.5 / 5 Mbps（720p H.264） |
| modelV2 | 31 KB → 5.6 KB／筆，20 Hz：5 → 0.9 Mbps |
| 雷達點（主通道） | ≤ 0.25 KB／筆，10 Hz：≤ 20 kbps |
| 其他 service 精簡後 | 合計約 0.1 Mbps 以下 |
| 專業模式除錯通道 | 約 30–50 kbps（120 m 點雲 10 Hz 為主；加速度約 11 kbps） |
| 主通道 opviewDebugHealth | 約 0.1 KB／2 秒 |
| comma 端額外 CPU | 精簡後主要是 json.dumps；縮放由 v4l 硬體做 |

---

## 15. 版本紀錄

- **v2.0.16（2026-12-01，第二次）**：
  - dplcc、dp0111pre 加上「只為 opview 時不編碼車內鏡頭」（4.4），三個分支的 encoderd 用同一個 `opview_enabled_param()`。
  - 專業模式除錯通道的訂閱改成每一輪 tick 建立一個（8.2.1）
  - onroadEventsSP 在 sunnypilot 是 struct（`OnroadEventSP { events :List(Event) }`），改成取 `.events`；一個事件來源壞掉不影響另一個（`OPVIEW_STREAM_VERSION = "2026-12-01c"`）。，`OPVIEW_STREAM_VERSION = "2026-12-01b"`。
  - dplcc、dp0111pre、Candy0707 test 改成共用模組 `system/opview/`（`common.py`、`stream.py`，三個分支同一份）；webrtcd、serverd、opviewd 只留傳輸層與 HTTP。
  - 開關統一用 `opview_enabled()`（`OpviewEnabled` / `dp_dev_opview` 任一）。
  - 串流一律最大 720p，comma 3（tici）也是 1152×720，三個分支 `loggerd.h` 同一段。
  - eGPU 讀法依參數自動判斷（UsbGpu / chestnut）。
  - `docs/comma_reference/` 改成 shared / dragonpilot / sunnypilot 三個資料夾，sunnypilot 參考改用 Candy0707 test。
- **v2.0.16（2026-12-01）**：
  - Candy0707 test 補上 eGPU、personality、MEM / CPU / TEMP；第 4.1 節釐清 720p 範圍。
  - 新增：selfdriveState `engageable`（D6）、:5088 雙協定（E4）、專業模式除錯通道（H1–H4）。
  - 更新：第 10 節功能反查、第 13 節各分支完成狀態。
  - `docs/comma_reference/` 更新為 dplcc / dp0111pre、openpilot-test 目前版本，並加入 dp `serverd.py` 與兩份測試。
- **v2.0.14（2026-11-24）**：首版，內容整理自：
  - opview v2.0.9–v2.0.13 期間的 comma 端修改：openpilot-test、openpilot-sptest、openpilot-dp0111pre 的 webrtcd；openpilot-test 的 encoderd、loggerd.h、process_config、selfdrived、opviewd。
  - opview 端的讀取程式（`ui_state.dart` 的 `apply*`、`webrtcd_api.dart`、`connection_manager.dart`）。
- opview 之後若新增 comma 端需要的欄位或端點，**請同步更新本文件第 2、5、6、7、8、10、13 節與 `docs/comma_reference/`**。
