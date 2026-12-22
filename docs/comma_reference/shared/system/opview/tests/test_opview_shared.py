"""opview 共用模組測試：dplcc、dp0111pre、Candy0707 test 同一份（不依賴 aiortc / libdatachannel，也不需要 comma 硬體）。"""
import json
from types import SimpleNamespace

import pytest

from openpilot.system.opview import common, stream


class FakeParams:
  """只認得 known 裡的參數（模擬不同分支有不同的參數表）；其他參數丟例外，同 Params 的 UnknownKeyName。"""
  def __init__(self, known=(), **values):
    self.known = set(known) | set(values)
    self.store = dict(values)

  def _check(self, key):
    if key not in self.known:
      raise KeyError(f"unknown key {key}")

  def get(self, key):
    self._check(key)
    return self.store.get(key)

  def get_bool(self, key):
    self._check(key)
    return bool(self.store.get(key, False))

  def put_bool(self, key, value, block=False):  # 新版 Params（2026-12-09 分支改成 block=True 寫入）
    self._check(key)
    self.store[key] = bool(value)


# ----- common：開關 -----
@pytest.mark.parametrize("params, expected", [
  (FakeParams(OpviewEnabled=True), True),                          # sunnypilot 系
  (FakeParams(dp_dev_opview=True), True),                          # dragonpilot 系
  (FakeParams(OpviewEnabled=False), False),
  (FakeParams(known=("dp_dev_opview",)), False),
  (FakeParams(), False),                                           # 兩個參數都沒有：不丟例外
])
def test_opview_enabled(params, expected):
  assert common.opview_enabled(params) is expected


# ----- stream：eGPU（同一份程式碼，依參數判斷是哪一種 eGPU）-----
def test_egpu_usbgpu(monkeypatch):
  monkeypatch.setattr(stream, "Params", lambda: FakeParams(UsbGpuPresent=True, UsbGpuCompiled=True))
  r = stream.OpviewEgpuReader()
  assert r.kind == "usbgpu"
  assert r.get() == {"present": True, "active": True, "loading": False, "compiled": True}


def test_egpu_chestnut(monkeypatch):
  monkeypatch.setattr(stream, "Params", lambda: FakeParams(ChestnutActive=False, ChestnutLoading=True))
  r = stream.OpviewEgpuReader()
  assert r.kind == "chestnut"
  v = r.get()
  assert v["loading"] is True and v["active"] is False and v["present"] is True


def test_egpu_none(monkeypatch):
  monkeypatch.setattr(stream, "Params", lambda: FakeParams())
  r = stream.OpviewEgpuReader()
  assert r.kind == "" and r.get() == {"present": False, "active": False, "loading": False, "compiled": False}


# ----- stream：精簡欄位 -----
def _xyz(n):
  return SimpleNamespace(x=[0.12345] * n, y=[1.0] * n, z=[-2.0] * n)


def test_compact_model():
  m = SimpleNamespace(frameId=7, position=_xyz(3), laneLines=[_xyz(3)] * 4, laneLineProbs=[0.91234] * 4,
                      roadEdges=[_xyz(3)] * 2, roadEdgeStds=[0.5] * 2, acceleration=SimpleNamespace(x=[0.33333] * 3),
                      orientationRate=SimpleNamespace(z=[0.12345, 0.2]),
                      leadsV3=[SimpleNamespace(prob=0.23456, x=[4.0004] * 6, y=[0.1] * 6)] * 3)
  d = stream.compact_model_v2(m)
  assert d["orientationRate"] == {"z": [0.123]}
  assert d["leadsV3"][0] == {"prob": 0.235, "x": [4.0] * 6, "y": [0.1] * 6}
  json.dumps(d)


def test_compact_fields_has_hud_fields():
  # 三個分支送一樣的欄位：橫向 HUD 的跟車個性、MEM / CPU / TEMP，專業模式 HUD 的 engageable
  assert "personality" in stream.OPVIEW_COMPACT_FIELDS["selfdriveState"]
  assert "engageable" in stream.OPVIEW_COMPACT_FIELDS["selfdriveState"]
  for k in ("memoryUsagePercent", "cpuUsagePercent", "maxTempC"):
    assert k in stream.OPVIEW_COMPACT_FIELDS["deviceState"]
  assert {"status", "present"} <= set(stream.OPVIEW_LEAD_FIELDS)  # dp 舊 cereal 用 status，新版用 present


# ----- stream：主通道訊息組裝 -----
class _NullDebug(stream.OpviewDebugLinkBase):
  def _send(self, text):
    return False


def _outgoing(monkeypatch, services):
  monkeypatch.setattr(stream, "Params", lambda: FakeParams(UsbGpuPresent=False))
  return stream.OpviewOutgoing(services, _NullDebug)


def test_outgoing_encode_and_rate_limit(monkeypatch):
  out = _outgoing(monkeypatch, ["carState", "deviceState"])
  cs = SimpleNamespace(vEgo=10.0)
  sm = {"carState": cs, "deviceState": SimpleNamespace(deviceType="tizi", maxTempC=55.0)}

  class SM(dict):
    logMonoTime = {"carState": 5, "deviceState": 6}
    valid = {"carState": True, "deviceState": True}

  s = SM(sm)
  name, enc = out.encode(s, "carState", 100.0)
  msg = json.loads(enc)
  assert name == "carState" and msg["logMonoTime"] == 5 and msg["valid"] is True
  assert msg["data"]["vEgo"] == 10.0
  assert out.encode(s, "carState", 100.01) is None          # 30 ms 內不重送
  assert out.encode(s, "carState", 100.04) is not None
  dev = json.loads(out.encode(s, "deviceState", 100.0)[1])
  assert dev["data"]["maxTempC"] == 55.0 and "opviewEgpu" in dev["data"]


def test_outgoing_alias_names(monkeypatch):
  # 新版 upstream 改名的 service：送出時換回 opview 認得的舊名稱（舊名稱仍存在的分支不換）
  monkeypatch.setattr(stream, "SERVICE_LIST", {"extrinsicsCalibration": 1, "carState": 1})
  out = _outgoing(monkeypatch, ["extrinsicsCalibration", "carState"])
  assert out.out_name("extrinsicsCalibration") == "liveCalibration"
  assert stream.resolve_opview_services(["liveCalibration", "carState", "carState"]) == ["extrinsicsCalibration", "carState"]


# ----- stream：雷達點（主通道 0–45 m；沒有 measured 時不過濾）-----
def _tracks_reader(cache):
  r = stream.OpviewTracksReader.__new__(stream.OpviewTracksReader)
  r.sock, r.name, r.cache, r.received_at, r.last_attach = object(), "radarTracks", cache, 1e18, -1.0
  return r


def test_tracks_measured_filter():
  r = _tracks_reader([(1, 10.0, 0.5, -1.0, None, None, True), (2, 12.0, 0.0, 0.0, None, None, False),
                      (3, 50.0, 0.0, 0.0, None, None, True)])
  r.poll = lambda now: None
  assert r.get() == [[1, 10.0, 0.5, -1.0]]


def test_tracks_without_measured():
  r = _tracks_reader([(1, 10.0, 0.5, -1.0, None, None, None), (2, 12.0, 0.0, 0.0, None, None, None)])
  r.poll = lambda now: None
  assert [p[0] for p in r.get()] == [1, 2]


# ----- stream：除錯通道的訂閱分批建立（每一輪 tick 最多一個，不卡主通道）-----
def test_debug_socks_opened_one_per_tick(monkeypatch):
  opened = []
  monkeypatch.setattr(stream.messaging, "sub_sock", lambda name, conflate=False, **k: opened.append(name) or object())
  monkeypatch.setattr(stream.messaging, "recv_one_or_none", lambda sock: None)
  monkeypatch.setattr(stream.messaging, "drain_sock", lambda sock, wait_for_one=False: [])
  monkeypatch.setattr(stream, "SERVICE_LIST", {s: 1 for s in ("errorLogMessage", "managerState", "deviceState", "carState",
                                                             "carControl", "carOutput", "controlsState", "liveParameters",
                                                             "onroadEvents")})
  d = _NullDebug(SimpleNamespace(cache=[], name="", dbg_rx=0, poll=lambda now: None))
  d._reset()
  d._open_socks()
  d.channel = object()
  assert opened == []                        # 接上時不建立
  n = len(d._pending_socks)
  assert n == 9
  for i in range(n):
    d.tick(1000.0 + i)
    assert len(opened) == i + 1              # 每一輪最多一個
  assert opened[:2] == ["errorLogMessage", "managerState"]
  assert d.err_sock is not None and d.dev_sock is not None and len(d.accel_socks) == 5 and "onroadEvents" in d.event_socks
  d._open_socks()                            # 重開除錯通道：已建立的不再排隊
  assert d._pending_socks == []


# ----- stream：onroadEventsSP 是 struct（sunnypilot：OnroadEventSP { events :List(Event) }）-----
def test_onroad_events_sp_struct(monkeypatch):
  class FakeStruct:
    def __init__(self, events):
      self.events = events

  monkeypatch.setattr(stream.capnp, "_DynamicStructReader", FakeStruct)
  ev = SimpleNamespace(name="wrongGear", noEntry=True, softDisable=False)
  msgs = {"onroadEvents": SimpleNamespace(onroadEvents=[ev]),
          "onroadEventsSP": SimpleNamespace(onroadEventsSP=FakeStruct([SimpleNamespace(name="laneTurnLeft", warning=True)]))}
  monkeypatch.setattr(stream.messaging, "recv_one_or_none", lambda sock: msgs[sock])
  sent = []

  class D(stream.OpviewDebugLinkBase):
    def _send(self, text):
      sent.append(json.loads(text))
      return True

  d = D(SimpleNamespace(cache=[], name="", dbg_rx=0, poll=lambda now: None))
  d._reset()
  d.event_socks = {"onroadEvents": "onroadEvents", "onroadEventsSP": "onroadEventsSP"}
  d._onroad_events(100.0)
  assert sent[-1]["type"] == "opviewDebugEvents"
  assert sent[-1]["ev"][0][0] == "wrongGear" and sent[-1]["sp"][0][0] == "laneTurnLeft"


def test_onroad_events_one_source_broken_still_sends(monkeypatch):
  ev = SimpleNamespace(name="wrongGear")
  msgs = {"onroadEvents": SimpleNamespace(onroadEvents=[ev]), "onroadEventsSP": SimpleNamespace(onroadEventsSP=5)}
  monkeypatch.setattr(stream.messaging, "recv_one_or_none", lambda sock: msgs[sock])
  sent = []

  class D(stream.OpviewDebugLinkBase):
    def _send(self, text):
      sent.append(json.loads(text))
      return True

  d = D(SimpleNamespace(cache=[], name="", dbg_rx=0, poll=lambda now: None))
  d._reset()
  d.event_socks = {"onroadEvents": "onroadEvents", "onroadEventsSP": "onroadEventsSP"}
  with pytest.raises(TypeError):
    d._onroad_events(100.0)
  assert sent and sent[-1]["ev"][0][0] == "wrongGear"   # onroadEvents 照樣送出
