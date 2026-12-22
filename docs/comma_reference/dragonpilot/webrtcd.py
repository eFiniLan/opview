#!/usr/bin/env python3

from abc import abstractmethod
import os
import time
import argparse
import asyncio
import contextlib
import json
import uuid
import logging
from dataclasses import dataclass, field
from typing import Any, TYPE_CHECKING

# aiortc and its dependencies have lots of internal warnings :(
import warnings
warnings.filterwarnings("ignore", category=DeprecationWarning)
warnings.filterwarnings("ignore", category=RuntimeWarning) # TODO: remove this when google-crc32c publish a python3.12 wheel

from aiohttp import web
if TYPE_CHECKING:
  from aiortc.rtcdatachannel import RTCDataChannel

from openpilot.system.webrtc.schema import generate_field
from openpilot.common.params import Params
from cereal import messaging, log


class AsyncTaskRunner:
  def __init__(self):
    self.is_running = False
    self.task = None
    self.logger = logging.getLogger("webrtcd")

  def start(self):
    assert self.task is None
    self.task = asyncio.create_task(self.run())

  async def stop(self):
    if self.task is None:
      return
    task = self.task
    self.task = None
    if task.done():
      return
    task.cancel()
    with contextlib.suppress(asyncio.CancelledError):
      await task

  @abstractmethod
  async def run(self):
    pass


# ===== opview：共用模組 =====
# opview 的邏輯（精簡欄位、雷達點、eGPU、專業模式除錯通道、主通道訊息組裝）都在
# openpilot/system/opview/stream.py，dplcc、dp0111pre、Candy0707 test 用同一份檔案；這裡只負責 aiortc 傳輸與壅塞判斷。
# 下面的名稱也從這裡匯出，舊的測試 / 工具 `from openpilot.system.webrtc.webrtcd import compact_model_v2` 照樣可用。
from openpilot.system.opview.stream import (  # noqa: F401
  OPVIEW_COMPACT_FIELDS, OPVIEW_DEBUG_LABEL, OPVIEW_LEAD_FIELDS, OPVIEW_MAX_BUFFERED_BYTES,
  OpviewDebugLinkAiortc, OpviewEgpuReader, OpviewOutgoing, OpviewTracksReader,
  compact_fields, compact_model_v2, opview_to_json, resolve_opview_services,
)


class CerealOutgoingMessageProxy(AsyncTaskRunner):
  """主通道（label "data"）送出迴圈。訊息內容由共用模組 OpviewOutgoing 組裝（dragonpilot 的 webrtcd 只給 opview / dashy 用，
  一律送精簡版）；這裡只負責 aiortc 的壅塞判斷：bufferedAmount 超過 OPVIEW_MAX_BUFFERED_BYTES 時這一輪不送。"""

  def __init__(self, sm: messaging.SubMaster):
    super().__init__()
    self.sm = sm
    self.channels: list[RTCDataChannel] = []
    self.skipped = 0
    self.congested_since: float | None = None
    self.opview = OpviewOutgoing(list(sm.services), OpviewDebugLinkAiortc)
    self.debug = self.opview.debug  # 專業模式除錯通道（StreamSession 接到 "opviewDebug" 通道時 attach）

  def to_json(self, msg_content: Any):
    return opview_to_json(msg_content)

  def add_channel(self, channel: 'RTCDataChannel'):
    self.channels.append(channel)

  def update(self):
    # this is blocking in async context...
    self.sm.update(0)
    now = time.monotonic()
    debug = self.debug
    debug.note_loop(now)
    ready = [ch for ch in self.channels if ch.bufferedAmount <= OPVIEW_MAX_BUFFERED_BYTES]
    n_updated = sum(1 for updated in self.sm.updated.values() if updated)
    if len(ready) < len(self.channels):
      if self.congested_since is None:
        self.congested_since = now
        buffered = max(ch.bufferedAmount for ch in self.channels)
        self.logger.warning("data channel congested (%d bytes queued), dropping stale messages", buffered)
        debug.note_congested()
      self.skipped += n_updated
      debug.note_skipped(n_updated)
    elif self.congested_since is not None:
      self.logger.warning("data channel recovered after %.1fs, dropped %d messages", now - self.congested_since, self.skipped)
      self.congested_since = None
      self.skipped = 0
    if debug.active:
      debug.tick(now, max((ch.bufferedAmount for ch in self.channels), default=0))
    if not ready:
      return
    # 除錯通道狀態走主通道（除錯通道斷掉 / 卡住時手機仍看得到原因）
    health = debug.health(now)
    if health is not None:
      for channel in ready:
        channel.send(health)
    for service, updated in self.sm.updated.items():
      if not updated:
        continue
      enc = self.opview.encode(self.sm, service, now)
      if enc is None:
        continue
      for channel in ready:
        channel.send(enc[1])

  async def run(self):
    from aiortc.exceptions import InvalidStateError

    while True:
      try:
        self.update()
      except InvalidStateError:
        self.logger.warning("Cereal outgoing proxy invalid state (connection closed)")
        break
      except Exception:
        self.logger.exception("Cereal outgoing proxy failure")
      await asyncio.sleep(0.01)


class CerealIncomingMessageProxy:
  def __init__(self, pm: messaging.PubMaster):
    self.pm = pm

  def send(self, message: bytes):
    msg_json = json.loads(message)
    msg_type, msg_data = msg_json["type"], msg_json["data"]
    size = None
    if not isinstance(msg_data, dict):
      size = len(msg_data)

    msg = messaging.new_message(msg_type, size=size)
    setattr(msg, msg_type, msg_data)
    self.pm.send(msg_type, msg)


class DynamicPubMaster(messaging.PubMaster):
  def __init__(self, *args, **kwargs):
    super().__init__(*args, **kwargs)
    self.lock = asyncio.Lock()

  async def add_services_if_needed(self, services):
    async with self.lock:
      for service in services:
        if service not in self.sock:
          self.sock[service] = messaging.pub_sock(service)


class LivestreamBitrateController(AsyncTaskRunner):
  bitrates = [500_000, 1_500_000, int(os.environ.get("STREAM_BITRATE", 5_000_000))]
  label_to_bitrate = { "high": bitrates[2], "med": bitrates[1], "low": bitrates[0]}
  sample_interval = 0.2
  high_level = 0.1 # drop immediately
  med_level = 0.05 # drop after # of samples
  low_level = 0 # raise after # of samples
  down_samples = 5 # 1s
  param_name = "LivestreamEncoderBitrate"

  def __init__(self, peer_connection: Any):
    super().__init__()
    self.pc = peer_connection
    self.params = Params()

    self.level = 0
    self.prev_lost, self.prev_sent = None, None
    self.counter = 0
    self.up_samples = 5 # 1s
    self._auto = True

  async def run(self):
    while True:
      await asyncio.sleep(self.sample_interval)
      if not self._auto:
        continue

      loss_rate = await self._sample()
      if loss_rate is None:
        continue
      if loss_rate >= self.med_level and self.level > 0:
        self.counter += 1
        if self.counter >= self.down_samples or loss_rate >= self.high_level:
          self.level -= 1
          self.up_samples *= 2 # exponential backoff before raising again
          self.counter = 0
          self._publish(self.bitrates[self.level])
      elif loss_rate <= self.low_level and self.level < len(self.bitrates) - 1:
        self.counter -= 1
        if -self.counter >= self.up_samples:
          self.level += 1
          self.counter = 0
          self._publish(self.bitrates[self.level])

  async def _sample(self) -> float | None:
    report = await self.pc.getStats()
    packets_lost = packets_sent = 0
    for s in report.values():
      if s.type == "remote-inbound-rtp":
        packets_lost += s.packetsLost
      elif s.type == "outbound-rtp":
        packets_sent += s.packetsSent

    if self.prev_lost is None:
      self.prev_lost, self.prev_sent = packets_lost, packets_sent
      return None
    lost_delta = max(0, packets_lost - self.prev_lost)
    sent_delta = max(0, packets_sent - self.prev_sent)
    self.prev_lost, self.prev_sent = packets_lost, packets_sent
    return lost_delta / sent_delta if sent_delta else 0.0

  def _publish(self, bitrate: float):
    self.params.put(self.param_name, bitrate)

  def set_quality(self, quality):
    if quality in self.label_to_bitrate:
      self._publish(self.label_to_bitrate[quality])
      self._auto = False
    elif quality == "auto":
      self._auto = True


def request_driver_stream(camera: str) -> None:
  """有人要看車內鏡頭：寫 IsLiveStreaming，讓 stream_encoderd 補開延後的車內鏡頭編碼器（見 system/loggerd/encoderd.cc）。
  opview 只看 road / wideRoad，不會觸發；bodyteleop 等要 driver 鏡頭的 client 才會。"""
  if camera != "driver":
    return
  try:
    Params().put_bool("IsLiveStreaming", True)
  except Exception:
    logging.getLogger("webrtcd").exception("set IsLiveStreaming failed")


class StreamSession:
  shared_pub_master = DynamicPubMaster([])

  def __init__(self, sdp: str, init_camera: str, incoming_services: list[str], outgoing_services: list[str], debug_mode: bool = False):
    from aiortc.mediastreams import VideoStreamTrack
    from openpilot.system.webrtc.device.video import LiveStreamVideoStreamTrack
    from teleoprtc import WebRTCAnswerBuilder

    builder = WebRTCAnswerBuilder(sdp)
    request_driver_stream(init_camera)

    self.video_track = LiveStreamVideoStreamTrack(init_camera) if not debug_mode else VideoStreamTrack()
    builder.add_video_stream(init_camera, self.video_track)

    self.stream = builder.stream()
    self.identifier = str(uuid.uuid4())

    self.incoming_bridge: CerealIncomingMessageProxy | None = None
    self.incoming_bridge_services = incoming_services
    self.outgoing_bridge: CerealOutgoingMessageProxy | None = None
    self.bitrate_controller: LivestreamBitrateController | None = None
    if len(incoming_services) > 0:
      self.incoming_bridge = CerealIncomingMessageProxy(self.shared_pub_master)
    if len(outgoing_services) > 0:
      self.outgoing_bridge = CerealOutgoingMessageProxy(messaging.SubMaster(outgoing_services))
    self.bitrate_controller = LivestreamBitrateController(self.stream.peer_connection)
    # opview 專業除錯模式：手機另外開的 "opviewDebug" 通道（teleoprtc 只接 label "data"，其他通道會被忽略，
    # 所以在這裡另外監聽；pyee 允許多個監聽者，teleoprtc 原本的處理不受影響）
    self.stream.peer_connection.on("datachannel", self._on_opview_datachannel)

    self.run_task: asyncio.Task | None = None
    self._cleanup_lock = asyncio.Lock()
    self._cleanup_done = False
    self.logger = logging.getLogger("webrtcd")
    self.logger.info(
      "New stream session (%s), init camera %s, incoming services %s, outgoing services %s",
      self.identifier, init_camera, incoming_services, outgoing_services,
    )

  def _on_opview_datachannel(self, channel: 'RTCDataChannel'):
    if channel.label != OPVIEW_DEBUG_LABEL:
      return
    if self.outgoing_bridge is None:
      self.logger.warning("opview debug channel ignored: no outgoing services")
      return
    self.outgoing_bridge.debug.attach(channel)

  def start(self):
    self.run_task = asyncio.create_task(self.run())

  async def stop(self):
    if self.run_task is not None and not self.run_task.done() and self.run_task is not asyncio.current_task():
      self.run_task.cancel()
      with contextlib.suppress(asyncio.CancelledError):
        await self.run_task
    self.run_task = None
    await self.post_run_cleanup()

  async def get_answer(self):
    return await self.stream.start()

  def message_handler(self, message: bytes):
    try:
      payload = json.loads(message) if isinstance(message, (bytes, str)) else None
      if isinstance(payload, dict):
        msg_type = payload.get("type")

        match msg_type:
          case "livestreamCameraSwitch":
            request_driver_stream(payload["data"]["camera"])
            self.video_track.switch_camera(payload["data"]["camera"])
          case "livestreamSettings":
            self.bitrate_controller.set_quality(payload["data"]["quality"])
          case "clockSync":
            pong = json.dumps({"type": "clockSync", "data": {
              "action": "pong", "browserSendTime": payload["data"]["browserSendTime"], "deviceTime": time.time() * 1000, # noqa: TID251
            }})
            self.stream.get_messaging_channel().send(pong)
          case "enableTimingSei":
            if hasattr(self.video_track, 'timing_sei_enabled'):
              self.video_track.timing_sei_enabled = bool(payload["data"]["enabled"])
          case _:
            if payload.get("type") not in self.incoming_bridge_services:
              return
            if self.incoming_bridge is not None:
              self.incoming_bridge.send(message)
    except Exception:
      self.logger.exception("Cereal incoming proxy failure")

  async def run(self):
    try:
      self.stream.set_message_handler(self.message_handler)
      await self.stream.wait_for_connection()
      if self.stream.has_messaging_channel():
        if self.incoming_bridge is not None:
          await self.shared_pub_master.add_services_if_needed(self.incoming_bridge_services)
        if self.outgoing_bridge is not None:
          channel = self.stream.get_messaging_channel()
          self.outgoing_bridge.add_channel(channel)
          self.outgoing_bridge.start()
      self.bitrate_controller.start()

      self.logger.info("Stream session (%s) connected", self.identifier)

      await self.stream.wait_for_disconnection()

      self.logger.info("Stream session (%s) ended", self.identifier)
    except Exception:
      self.logger.exception("Stream session failure")
    finally:
      await self.post_run_cleanup()

  async def post_run_cleanup(self):
    async with self._cleanup_lock:
      if self._cleanup_done:
        return
      self._cleanup_done = True
      if self.bitrate_controller is not None:
        await self.bitrate_controller.stop()
      if self.outgoing_bridge is not None:
        await self.outgoing_bridge.stop()
      await self.stream.stop()


@dataclass
class StreamRequestBody:
  sdp: str
  initCamera: str
  bridge_services_in: list[str] = field(default_factory=list)
  bridge_services_out: list[str] = field(default_factory=list)


async def get_stream(request: 'web.Request'):
  stream_dict, debug_mode = request.app['streams'], request.app['debug']
  raw_body = await request.json()
  # dp - 相容舊版請求（opview 舊版、其他舊工具）：舊格式送 "cameras": ["road"]，新格式為 "initCamera": "road"
  if "initCamera" not in raw_body and "cameras" in raw_body:
    cameras = raw_body.pop("cameras") or ["road"]
    raw_body["initCamera"] = cameras[0]
  # dp - 忽略不認得的欄位，避免 StreamRequestBody(**raw_body) 拋 TypeError（回 500）
  known = StreamRequestBody.__dataclass_fields__.keys()
  raw_body = {k: v for k, v in raw_body.items() if k in known}
  try:
    body = StreamRequestBody(**raw_body)
  except TypeError as e:
    raise web.HTTPBadRequest(text=json.dumps({"error": "invalid_request", "message": str(e)}),
                             content_type="application/json") from e
  body.bridge_services_out = resolve_opview_services(body.bridge_services_out)

  async with request.app['stream_lock']:
    # Fully disconnect any other active stream before starting the replacement.
    for sid, s in list(stream_dict.items()):
      if s.run_task and not s.run_task.done():
        try:
          ch = s.stream.get_messaging_channel()
          ch.send(json.dumps({"type": "connectionReplaced", "data": "Another device has connected, closing this session."}))
        except Exception:
          pass
      await s.stop()
      del stream_dict[sid]

    session = StreamSession(body.sdp, body.initCamera, body.bridge_services_in, body.bridge_services_out, debug_mode)
    try:
      answer = await session.get_answer()
    except ValueError as e:
      await session.stop()
      raise web.HTTPBadRequest(
        text=json.dumps({"error": "invalid_sdp", "message": str(e)}),
        content_type="application/json",
      ) from e
    except Exception:
      await session.stop()
      raise
    session.start()

    stream_dict[session.identifier] = session

  return web.json_response({"sdp": answer.sdp, "type": answer.type})


async def get_schema(request: 'web.Request'):
  services = request.query["services"].split(",")
  services = [s for s in services if s]
  assert all(s in log.Event.schema.fields and not s.endswith("DEPRECATED") for s in services), "Invalid service name"
  schema_dict = {s: generate_field(log.Event.schema.fields[s]) for s in services}
  return web.json_response(schema_dict)


async def post_notify(request: 'web.Request'):
  try:
    payload = await request.json()
  except Exception as e:
    raise web.HTTPBadRequest(text="Invalid JSON") from e

  for session in list(request.app.get('streams', {}).values()):
    try:
      ch = session.stream.get_messaging_channel()
      ch.send(json.dumps(payload))
    except Exception:
      continue

  return web.Response(status=200, text="OK")


async def on_shutdown(app: 'web.Application'):
  for session in app['streams'].values():
    await session.stop()
  del app['streams']


def webrtcd_thread(host: str, port: int, debug: bool):
  logging.basicConfig(level=logging.CRITICAL, handlers=[logging.StreamHandler()])
  logging_level = logging.DEBUG if debug else logging.INFO
  logging.getLogger("WebRTCStream").setLevel(logging_level)
  logging.getLogger("webrtcd").setLevel(logging_level)

  app = web.Application()

  app['streams'] = dict()
  app['stream_lock'] = asyncio.Lock()
  app['debug'] = debug
  app.on_shutdown.append(on_shutdown)
  app.router.add_post("/stream", get_stream)
  app.router.add_post("/notify", post_notify)
  app.router.add_get("/schema", get_schema)

  web.run_app(app, host=host, port=port)


def main():
  parser = argparse.ArgumentParser(description="WebRTC daemon")
  parser.add_argument("--host", type=str, default="0.0.0.0", help="Host to listen on")
  parser.add_argument("--port", type=int, default=5001, help="Port to listen on")
  parser.add_argument("--debug", action="store_true", help="Enable debug mode")
  args = parser.parse_args()

  webrtcd_thread(args.host, args.port, args.debug)


if __name__=="__main__":
  main()
