#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""opview 重播測試檔匯出（v2.0.13）

把 openpilot 行車紀錄（rlog / qlog + 道路鏡頭影像）轉成 opview 的重播測試檔（.opreplay），
手機上「顯示設定 → 開發人員選項（連點「關於」3 下解鎖）→ 重播測試」載入，不必開車就能看車道、轉彎、車型辨識。

■ 在電腦（Windows / Linux / Mac）上跑：
  1. 安裝 Python 3.10 以上（python.org，安裝時勾選 Add python.exe to PATH）
  2. pip install pycapnp zstandard av
  3. 這個檔案和同一層的 cereal 資料夾（紀錄格式定義）放在一起
  4. 整條路線（一分鐘一個資料夾：<路線>--0、<路線>--1 …）：給路線名稱（不含 --數字）或放路線的資料夾，會自動找出全部的段、依序接起來
       python export_opview_replay.py D:\realdata\00000000--9074e5f675 -o D:\test.opreplay
     也可以只給幾段：
       python export_opview_replay.py D:\realdata\00000000--9074e5f675--3 D:\realdata\00000000--9074e5f675--4

■ 在 comma 上跑（SSH）：用 openpilot 自己的 LogReader，不用安裝
       cd /data/openpilot && python3 /data/export_opview_replay.py /data/media/0/realdata/<路線> -o /data/media/0/test.opreplay

選項：
  --start / --end  只取第幾秒到第幾秒（從第一段開頭算）
  --fps            辨識用的影像每秒幾張（預設 10；手機辨識約每秒 5–7 張）
  --camera         f = fcamera.hevc（1928×1208，預設）、q = qcamera.ts（526×330，只有 qlog 時用）
  --quality        JPEG 品質（預設 80）；影像縮成 1280×720（和 opview 收到的串流同大小）
  --no-video       不含影像（只看車道，檔案很小）
  --jobs           同時處理幾段的影像（預設 = CPU 核心數，最多 8）
  --all            給的是某一段的資料夾時，改成整條路線的全部段

■ Windows 最簡單：把路線任何一段的資料夾（例如 00000000--9074e5f675--0）拖到 export_replay.bat 上，
  會自動安裝需要的套件、把整條路線接成一個檔，放在那些資料夾旁邊（00000000--9074e5f675.opreplay）

匯出後用 USB 複製到手機：內部儲存空間/Android/data/org.dragonpilot.opview/files/replay/

檔案格式 OPREPLAY2（opview lib/services/replay_file.dart 讀）：
  b"OPREPLAY2\n" + u32 LE（索引長度）+ 索引（gzip 的 JSON）+ 資料區
  索引：{"source", "sensor", "calib", "duration",
         "chunks": [{"t0", "t1", "o", "n", "calib"}],   ← 畫面資料每 10 秒一塊（gzip 的 JSON 陣列），手機只解開正在播的那幾塊
         "images": [{"t", "o", "n"}]}                   ← JPEG
  o / n = 在資料區的位置與長度；t 是秒（第一筆畫面資料 = 0）
  畫面資料每筆：{"t", "m", "c", "s", "r", "l"}：modelV2（20 Hz）與當時最新的 carState、selfdriveState、radarState，
  校準有變才有 l；欄位和 comma 端 webrtcd 送給 opview 的精簡版相同
"""
import argparse
import bz2
import glob
import gzip
import json
import os
import re
import shutil
import struct
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from fractions import Fraction
from typing import Any

MAGIC = b"OPREPLAY2\n"
CHUNK_S = 10.0
HERE = os.path.dirname(os.path.abspath(__file__))

# ── 和 comma 端 webrtcd.py 的 opview 精簡版相同（opview ui_state.dart apply* 讀的欄位）──


def _r3(values) -> list:
  return [round(v, 3) for v in values]


def _xyz(xyzt) -> dict:
  return {"x": _r3(xyzt.x), "y": _r3(xyzt.y), "z": _r3(xyzt.z)}


def compact_model_v2(model) -> dict:
  out = {
    "frameId": model.frameId,
    "position": _xyz(model.position),
    "laneLines": [_xyz(line) for line in model.laneLines],
    "laneLineProbs": _r3(model.laneLineProbs),
    "roadEdges": [_xyz(e) for e in model.roadEdges],
    "roadEdgeStds": _r3(model.roadEdgeStds),
    "acceleration": {"x": _r3(model.acceleration.x)},
    "leadsV3": [{"prob": round(lead.prob, 3), "x": _r3(lead.x), "y": _r3(lead.y)} for lead in model.leadsV3],
  }
  try:
    z = model.orientationRate.z
    out["orientationRate"] = {"z": _r3([z[0]] if len(z) else [])}
  except Exception:
    pass
  return out


LEAD_FIELDS = ("status", "present", "dRel", "yRel", "vRel", "vLead", "aLeadK", "modelProb", "radar")
COMPACT_FIELDS: dict[str, Any] = {
  "carState": dict.fromkeys(("vEgo", "aEgo", "steeringAngleDeg", "leftBlinker", "rightBlinker", "leftBlindspot",
                             "rightBlindspot", "gearShifter", "standstill", "gasPressed", "vEgoCluster", "vCruiseCluster")) |
              {"cruiseState": ("enabled",)},
  "selfdriveState": dict.fromkeys(("enabled", "experimentalMode", "alertText1", "alertText2", "alertSize",
                                   "alertStatus", "state")),
  "radarState": {"leadOne": LEAD_FIELDS, "leadTwo": LEAD_FIELDS},
  "liveCalibration": dict.fromkeys(("calStatus", "rpyCalib", "wideFromDeviceEuler", "height")),
}


def _plain(value: Any) -> Any:
  if value is None or isinstance(value, (bool, int, float, str)):
    return value
  if isinstance(value, (list, tuple)):
    return [_plain(v) for v in value]
  name = type(value).__name__
  if "List" in name:
    return [_plain(v) for v in value]
  if hasattr(value, "to_dict"):
    return value.to_dict()
  return str(value)  # enum → 名稱


def compact_fields(reader: Any, fields) -> dict:
  out: dict[str, Any] = {}
  items = fields.items() if isinstance(fields, dict) else ((f, None) for f in fields)
  for name, sub in items:
    try:
      value = getattr(reader, name)
    except Exception:
      continue
    out[name] = compact_fields(value, sub) if sub is not None else _plain(value)
  return out


def radar_points(msg) -> list | None:
  """radarTracks（新版）/ liveTracks（舊版）→ opviewTracks：[[trackId, dRel, yRel, vRel]]，measured、0 < dRel ≤ 45 m"""
  which = msg.which()
  try:
    pts = msg.radarTracks.points if which == "radarTracks" else msg.liveTracks
    if which == "liveTracks" and hasattr(pts, "points"):
      pts = pts.points
  except Exception:
    return None
  out = []
  for p in pts:
    try:
      if not getattr(p, "measured", True) or not (0 < p.dRel <= 45):
        continue
      out.append([int(p.trackId), round(p.dRel, 1), round(p.yRel, 1), round(p.vRel, 1)])
    except Exception:
      continue
  return out


# ── 讀紀錄 ──


def _builtin_logreader():
  """電腦上：pycapnp + 同一層 cereal 資料夾的格式定義"""
  try:
    import capnp  # type: ignore
  except Exception as e:  # noqa: BLE001
    sys.exit(f"沒有 pycapnp（{e}）：請先執行 pip install pycapnp zstandard av")
  cereal = os.path.join(HERE, "cereal")
  if not os.path.exists(os.path.join(cereal, "log.capnp")):
    sys.exit(f"找不到 {cereal}\\log.capnp：cereal 資料夾要和這個檔案放在一起")
  capnp.remove_import_hook()
  log = capnp.load(os.path.join(cereal, "log.capnp"), imports=[cereal])

  def read(path: str):
    with open(path, "rb") as f:
      data = f.read()
    if path.endswith(".zst"):
      try:
        import zstandard  # type: ignore
      except Exception as e:  # noqa: BLE001
        sys.exit(f"沒有 zstandard（{e}）：請先執行 pip install zstandard")
      data = zstandard.ZstdDecompressor().decompressobj().decompress(data)
    elif path.endswith(".bz2"):
      data = bz2.decompress(data)
    return log.Event.read_multiple_bytes(data, traversal_limit_in_words=2**63 - 1)
  return read


def _import_logreader():
  """comma 上（或有 openpilot 環境）用 openpilot 的 LogReader，否則用內建的"""
  for p in ("/data", "/data/openpilot"):
    if os.path.isdir(p) and p not in sys.path:
      sys.path.insert(0, p)
  try:
    from openpilot.tools.lib.logreader import LogReader  # type: ignore
    return LogReader
  except Exception:
    return _builtin_logreader()


def expand_segments(args: list[str], whole_route: bool = False) -> list[str]:
  """段的資料夾；給路線名稱（不含 --數字）或路線所在的資料夾時，找出全部的段、依段號排序。
  [whole_route]：給的是某一段的資料夾時，改成那條路線的全部段（Windows 拖曳用）"""
  seg_re = re.compile(r"--(\d+)$")
  out: list[str] = []
  for a in args:
    a = a.rstrip("/\\")
    if whole_route and seg_re.search(a):
      a = seg_re.sub("", a)
    if os.path.isdir(a) and any(os.path.exists(os.path.join(a, n)) for n in LOG_NAMES):
      out.append(a)
      continue
    cands = [d for d in glob.glob(glob.escape(a) + "--*") if os.path.isdir(d) and seg_re.search(d)]
    if not cands and os.path.isdir(a):  # 放段的上層資料夾
      cands = [d for d in glob.glob(os.path.join(glob.escape(a), "*--*")) if os.path.isdir(d) and seg_re.search(d)]
      routes = {seg_re.sub("", os.path.basename(d)) for d in cands}
      if len(routes) > 1:
        sys.exit(f"{a} 裡有不只一條路線：{', '.join(sorted(routes))}，請指定路線名稱")
    if not cands:
      sys.exit(f"找不到 {a}（要給段的資料夾，或路線名稱 <路線>，會找 <路線>--0、--1 …）")
    out += sorted(cands, key=lambda d: int(seg_re.search(d).group(1)))
  return out


LOG_NAMES = ("rlog.zst", "rlog", "rlog.bz2", "qlog.zst", "qlog", "qlog.bz2")


def find_log(seg: str) -> str:
  for name in LOG_NAMES:
    p = os.path.join(seg, name)
    if os.path.exists(p):
      return p
  sys.exit(f"{seg} 找不到 rlog / qlog")


def find_video(seg: str, camera: str) -> tuple[str | None, str]:
  names = ("fcamera.hevc",) if camera == "f" else ("qcamera.ts",)
  for n in names:
    p = os.path.join(seg, n)
    if os.path.exists(p):
      return p, ("roadEncodeIdx" if camera == "f" else "qRoadEncodeIdx")
  return None, ""


def read_segment(LogReader, seg: str, idx_name: str, st: dict) -> tuple[list, list]:
  """回傳 (frames, frame_times)：frames 是每筆 modelV2 的資料（t 是 logMonoTime ns），frame_times 是影像第 k 張的時間（ns）"""
  frames, enc = [], {}
  cam_times = []
  it = iter(LogReader(find_log(seg)))
  while True:
    # 紀錄尾端沒寫完（熄火、拔電）：讀到壞掉的地方為止，前面的照用
    try:
      m = next(it)
    except StopIteration:
      break
    except Exception as e:  # noqa: BLE001
      print(f"[警告] {os.path.basename(seg)} 紀錄在 {len(frames)} 筆畫面資料之後壞掉（{str(e).splitlines()[0]}），前面的照用",
            file=sys.stderr)
      break
    w = m.which()
    t = m.logMonoTime
    if w == "carState":
      st["c"] = compact_fields(m.carState, COMPACT_FIELDS["carState"])
    elif w == "selfdriveState":
      st["s"] = compact_fields(m.selfdriveState, COMPACT_FIELDS["selfdriveState"])
    elif w == "controlsState" and "s" not in st:
      # 舊版沒有 selfdriveState：用 controlsState 的 enabled / experimentalMode
      st["s0"] = compact_fields(m.controlsState, ("enabled", "experimentalMode", "alertText1", "alertText2", "alertSize",
                                                 "alertStatus", "state"))
    elif w == "radarState":
      st["r"] = compact_fields(m.radarState, COMPACT_FIELDS["radarState"])
      if st.get("tracks") is not None:
        st["r"]["opviewTracks"] = st["tracks"]
    elif w in ("radarTracks", "liveTracks"):
      st["tracks"] = radar_points(m)
    elif w in ("liveCalibration", "extrinsicsCalibration"):
      cal = compact_fields(getattr(m, w), COMPACT_FIELDS["liveCalibration"])
      if cal != st.get("calib"):
        st["calib"] = cal
        st["calib_new"] = True
    elif w in ("roadCameraState", "narrowRoadCameraState"):
      cs = getattr(m, w)
      if "sensor" not in st:
        st["sensor"] = _plain(cs.sensor)
      cam_times.append(t)
    elif w == idx_name:
      e = getattr(m, w)
      enc[int(e.segmentId)] = int(e.timestampSof) if e.timestampSof else t
    elif w == "modelV2":
      f = {"t": t, "m": compact_model_v2(m.modelV2)}
      if "c" in st:
        f["c"] = st["c"]
      s = st.get("s") or st.get("s0")
      if s is not None:
        f["s"] = s
      if "r" in st:
        f["r"] = st["r"]
      if st.pop("calib_new", False):
        f["l"] = st["calib"]
      frames.append(f)
  if enc:
    n = max(enc) + 1
    times = []
    for k in range(n):  # 少數缺號：用前一張 + 50 ms
      times.append(enc.get(k, times[-1] + 50_000_000 if times else cam_times[0] if cam_times else 0))
  else:
    times = cam_times  # 沒有 encodeIdx：假設第 k 張影像 = 第 k 筆 roadCameraState
  return frames, times


# ── 影像 ──


def _encode_segment(job):
  """（子行程）解一段影像，[want] 裡的第 k 張縮放、轉 JPEG，寫到暫存檔；回傳 [(k, 長度)]"""
  video, want, width, height, quality, tmp = job
  import av  # type: ignore
  fmt = "hevc" if video.endswith(".hevc") else None
  container = av.open(video, format=fmt)
  enc = av.CodecContext.create("mjpeg", "w")
  enc.width, enc.height = width, height
  enc.pix_fmt = "yuvj420p"
  q = max(2, min(31, round(2 + (100 - quality) / 100 * 29 * .6)))  # qscale：2 最好 … 31 最差；品質 80 ≈ 4
  enc.options = {"qmin": str(q), "qmax": str(q)}
  enc.time_base = Fraction(1, 20)
  out = []
  k, n = -1, 0
  last = max(want)
  want = set(want)
  with open(tmp, "wb") as fo:
    try:
      for frame in container.decode(video=0):
        k += 1
        if k > last:
          break
        if k not in want:
          continue
        img = frame.reformat(width=width, height=height, format="yuvj420p")
        img.pts, img.time_base = n, Fraction(1, 20)  # 編碼器要求 pts 連續遞增
        n += 1
        data = b"".join(bytes(p) for p in enc.encode(img))
        if data:
          fo.write(data)
          out.append((k, len(data)))
    except Exception as e:  # noqa: BLE001 影像檔尾端壞掉（例如熄火時沒寫完）：前面的照用
      print(f"[警告] {video} 第 {k} 張之後讀不到（{e}），前面的照用", file=sys.stderr)
  container.close()
  return out


def main():
  ap = argparse.ArgumentParser(description="openpilot 紀錄 → opview 重播測試檔（.opreplay）")
  ap.add_argument("segments", nargs="+", help="路線名稱（<路線>，自動找 --0、--1 …）、路線所在的資料夾，或段的資料夾")
  ap.add_argument("-o", "--out", default=None, help="輸出檔（預設：路線名稱.opreplay）")
  ap.add_argument("--start", type=float, default=0.0, help="從第幾秒開始（從第一段開頭算）")
  ap.add_argument("--end", type=float, default=None, help="到第幾秒")
  ap.add_argument("--fps", type=float, default=10.0, help="辨識用影像每秒幾張（預設 10）")
  ap.add_argument("--camera", choices=("f", "q"), default="f", help="f = fcamera.hevc（預設）、q = qcamera.ts")
  ap.add_argument("--width", type=int, default=1280)
  ap.add_argument("--height", type=int, default=720)
  ap.add_argument("--quality", type=int, default=80)
  ap.add_argument("--no-video", action="store_true", help="不含影像（只看車道）")
  ap.add_argument("--all", action="store_true", help="給的是某一段的資料夾時，改成整條路線的全部段")
  ap.add_argument("--jobs", type=int, default=min(8, os.cpu_count() or 1), help="同時處理幾段的影像")
  a = ap.parse_args()

  segments = expand_segments(a.segments, a.all)
  # 輸出：沒給 → 放在段的資料夾旁邊；給資料夾 → 放在那個資料夾裡；檔名 = 路線名稱
  name = re.sub(r"--\d+$", "", os.path.basename(segments[0])) + ".opreplay"
  out_path = a.out or os.path.join(os.path.dirname(os.path.abspath(segments[0])), name)
  if os.path.isdir(out_path) or out_path.endswith(("/", "\\")):
    out_path = os.path.join(out_path, name)
  out_path = os.path.abspath(out_path)
  if not os.path.isdir(os.path.dirname(out_path)) or (os.name == "nt" and ":" in os.path.splitdrive(out_path)[1]):
    sys.exit(f"輸出位置 {out_path} 的資料夾不存在（-o 要給完整路徑，例如 C:\\Users\\User\\Desktop\\test.opreplay，"
             f"或給一個已經存在的資料夾）")
  print(f"輸出：{out_path}")
  print(f"共 {len(segments)} 段：{os.path.basename(segments[0])} … {os.path.basename(segments[-1])}")

  LogReader = _import_logreader()
  st: dict = {}
  frames: list = []
  segs = []  # (段, 影像檔, 影像時間)
  for seg in segments:
    video, idx_name = (None, "") if a.no_video else find_video(seg, a.camera)
    if not a.no_video and video is None:
      print(f"[警告] {seg} 找不到 {'fcamera.hevc' if a.camera == 'f' else 'qcamera.ts'}，這段沒有影像", file=sys.stderr)
    try:
      fr, times = read_segment(LogReader, seg, idx_name or "roadEncodeIdx", st)
    except Exception as e:  # noqa: BLE001 紀錄尾端壞掉：這段讀到哪算哪
      print(f"[警告] {seg} 紀錄讀取失敗（{e}），略過", file=sys.stderr)
      continue
    print(f"  {os.path.basename(seg)}：畫面資料 {len(fr)} 筆、影像 {len(times)} 張")
    frames += fr
    segs.append((seg, video, times))
  if not frames:
    sys.exit("沒有 modelV2")
  frames.sort(key=lambda f: f["t"])

  t0 = frames[0]["t"]
  start_ns, end_ns = t0 + int(a.start * 1e9), (t0 + int(a.end * 1e9)) if a.end is not None else None
  calib = None  # 目前的校準（開始之前最後一次）
  out_frames = []
  for f in frames:
    if f["t"] < start_ns:
      calib = f.get("l", calib)
      continue
    if end_ns is not None and f["t"] > end_ns:
      break
    out_frames.append(f)
  if not out_frames:
    sys.exit("指定的時間範圍沒有資料")
  calib = calib or out_frames[0].get("l") or st.get("calib")
  base = out_frames[0]["t"]
  for f in out_frames:
    f["t"] = round((f["t"] - base) / 1e9, 3)
  duration = out_frames[-1]["t"]
  head_calib = calib

  out_dir = os.path.dirname(os.path.abspath(out_path))
  with tempfile.TemporaryDirectory(dir=out_dir) as tmp:
    data_path = os.path.join(tmp, "data.bin")
    offset = 0
    chunks = []
    with open(data_path, "wb") as fd:
      # 畫面資料：每 10 秒一塊
      i = 0
      while i < len(out_frames):
        c0 = out_frames[i]["t"]
        j = i
        while j < len(out_frames) and out_frames[j]["t"] < c0 + CHUNK_S:
          j += 1
        blob = gzip.compress(json.dumps(out_frames[i:j], ensure_ascii=False, separators=(",", ":")).encode())
        chunks.append({"t0": c0, "t1": out_frames[j - 1]["t"], "o": offset, "n": len(blob), "calib": calib})
        for f in out_frames[i:j]:
          calib = f.get("l", calib)
        fd.write(blob)
        offset += len(blob)
        i = j

      # 影像：每段在子行程裡解碼、轉 JPEG
      images = []
      step_ns = int(1e9 / a.fps) if a.fps > 0 else 0
      jobs = []
      last = None
      for n, (seg, video, times) in enumerate(segs):
        if video is None or not times or step_ns == 0:
          continue
        want = []
        for k, t in enumerate(times):
          if t < base or (end_ns is not None and t > end_ns):
            continue
          if last is None or t - last >= step_ns * .95:
            want.append(k)
            last = t
        if want:
          jobs.append((n, (video, want, a.width, a.height, a.quality, os.path.join(tmp, f"img{n}.bin"))))
      if jobs:
        print(f"影像轉檔中（{len(jobs)} 段，同時 {max(1, a.jobs)} 段）…")
        with ProcessPoolExecutor(max_workers=max(1, a.jobs)) as ex:
          results = list(ex.map(_encode_segment, [j for _, j in jobs]))
        for (n, job), res in zip(jobs, results):
          times = segs[n][2]
          with open(job[5], "rb") as fi:
            for k, length in res:
              images.append({"t": round((times[k] - base) / 1e9, 3), "o": offset, "n": length})
              fd.write(fi.read(length))
              offset += length
          os.remove(job[5])
          print(f"  {os.path.basename(segs[n][0])}：{len(res)} 張")

    index = {
      "source": f"opview 重播測試：{os.path.basename(segments[0])} … {os.path.basename(segments[-1])}"
                f"（{a.start:g}–{a.start + duration:g} 秒，{'fcamera' if a.camera == 'f' else 'qcamera'}）",
      "sensor": st.get("sensor"),
      "calib": head_calib,
      "duration": duration,
      "chunks": chunks,
      "images": images,
    }
    z = gzip.compress(json.dumps(index, ensure_ascii=False, separators=(",", ":")).encode())
    with open(out_path, "wb") as fo:
      fo.write(MAGIC)
      fo.write(struct.pack("<I", len(z)))
      fo.write(z)
      with open(data_path, "rb") as fi:
        shutil.copyfileobj(fi, fo, 1 << 20)
  size = os.path.getsize(out_path)
  print(f"完成：{out_path}（{size / 1e6:.1f} MB，{duration / 60:.1f} 分鐘，畫面資料 {len(out_frames)} 筆、"
        f"{len(chunks)} 塊，影像 {len(images)} 張）")


if __name__ == "__main__":
  main()
