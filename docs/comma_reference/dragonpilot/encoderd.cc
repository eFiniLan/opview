#include <algorithm>
#include <cassert>

#include "system/loggerd/loggerd.h"
#include "system/loggerd/encoder/jpeg_encoder.h"

#ifdef __TICI__
#include "system/loggerd/encoder/v4l_encoder.h"
#define Encoder V4LEncoder
#else
#include "system/loggerd/encoder/ffmpeg_encoder.h"
#define Encoder FfmpegEncoder
#endif

ExitHandler do_exit;

struct EncoderdState {
  int max_waiting = 0;

  // Sync logic for startup
  std::atomic<int> encoders_ready = 0;
  std::atomic<uint32_t> start_frame_id = 0;
  bool camera_ready[VISION_STREAM_WIDE_ROAD + 1] = {};
  bool camera_synced[VISION_STREAM_WIDE_ROAD + 1] = {};
};

// Handle initial encoder syncing by waiting for all encoders to reach the same frame id
bool sync_encoders(EncoderdState *s, VisionStreamType cam_type, uint32_t frame_id) {
  if (s->camera_synced[cam_type]) return true;

  if (s->max_waiting > 1 && s->encoders_ready != s->max_waiting) {
    // add a small margin to the start frame id in case one of the encoders already dropped the next frame
    update_max_atomic(s->start_frame_id, frame_id + 2);
    if (std::exchange(s->camera_ready[cam_type], true) == false) {
      ++s->encoders_ready;
      LOGD("camera %d encoder ready", cam_type);
    }
    return false;
  } else {
    if (s->max_waiting == 1) update_max_atomic(s->start_frame_id, frame_id);
    bool synced = frame_id >= s->start_frame_id;
    s->camera_synced[cam_type] = synced;
    if (!synced) LOGD("camera %d waiting for frame %d, cur %d", cam_type, (int)s->start_frame_id, frame_id);
    return synced;
  }
}

void apply_bitrate(std::vector<std::unique_ptr<Encoder>> &encoders) {
  static Params params;
  std::string val = params.get("LivestreamEncoderBitrate");
  if (val.empty()) return;
  int bitrate = std::stoi(val);
  for (auto &e : encoders) {
    e->set_bitrate(bitrate);
  }
}

void encoder_thread(EncoderdState *s, const LogCameraInfo &cam_info) {
  util::set_thread_name(cam_info.thread_name);

  std::vector<std::unique_ptr<Encoder>> encoders;

  bool has_adaptive = std::any_of(cam_info.encoder_infos.begin(), cam_info.encoder_infos.end(),
                                  [](const auto &ei) { return ei.adaptive_bitrate; });

  VisionIpcClient vipc_client = VisionIpcClient("camerad", cam_info.stream_type, false);

  std::unique_ptr<JpegEncoder> jpeg_encoder;

  int cur_seg = 0;
  while (!do_exit) {
    if (!vipc_client.connect(false)) {
      util::sleep_for(5);
      continue;
    }

    // init encoders
    if (encoders.empty()) {
      const VisionBuf &buf_info = vipc_client.buffers[0];
      LOGW("encoder %s init %zux%zu", cam_info.thread_name, buf_info.width, buf_info.height);
      assert(buf_info.width > 0 && buf_info.height > 0);

      for (const auto &encoder_info : cam_info.encoder_infos) {
        auto &e = encoders.emplace_back(new Encoder(encoder_info, buf_info.width, buf_info.height));
        e->encoder_open();
      }

      // Only one thumbnail can be generated per camera stream
      if (auto thumbnail_name = cam_info.encoder_infos[0].thumbnail_name) {
        jpeg_encoder = std::make_unique<JpegEncoder>(thumbnail_name, buf_info.width / 4, buf_info.height / 4);
      }
    }

    bool lagging = false;
    while (!do_exit) {
      VisionIpcBufExtra extra;
      VisionBuf* buf = vipc_client.recv(&extra);
      if (buf == nullptr) continue;

      // detect loop around and drop the frames
      if (buf->get_frame_id() != extra.frame_id) {
        if (!lagging) {
          LOGE("encoder %s lag  buffer id: %" PRIu64 " extra id: %d", cam_info.thread_name, buf->get_frame_id(), extra.frame_id);
          lagging = true;
        }
        continue;
      }
      lagging = false;

      if (!sync_encoders(s, cam_info.stream_type, extra.frame_id)) {
        continue;
      }
      if (do_exit) break;

      // do rotation if required
      const int frames_per_seg = SEGMENT_LENGTH * MAIN_FPS;
      if (cur_seg >= 0 && extra.frame_id >= ((cur_seg + 1) * frames_per_seg) + s->start_frame_id) {
        for (auto &e : encoders) {
          e->encoder_close();
          e->encoder_open();
        }
        ++cur_seg;
      }

      if (has_adaptive) apply_bitrate(encoders);

      // encode a frame
      for (int i = 0; i < encoders.size(); ++i) {
        int out_id = encoders[i]->encode_frame(buf, &extra);

        if (out_id == -1) {
          LOGE("Failed to encode frame. frame_id: %d", extra.frame_id);
        }
      }

      if (jpeg_encoder && (extra.frame_id % 1200 == 100)) {
        jpeg_encoder->pushThumbnail(buf, extra);
      }
    }
  }
}

// opview（stream_encoderd 只為 opview 而跑時）：opview 只看道路 / 廣角鏡頭（實驗模式低速切廣角），
// 不編碼車內鏡頭，省一個編碼執行緒（影像讀取、硬體編碼器緩衝區、約 5 Mbps 的發佈量）。
// 有人要看車內鏡頭時（webrtcd 收到 driver 鏡頭的請求會寫 IsLiveStreaming）才補開車內鏡頭編碼器
// （manager 不會重啟已在跑的 stream_encoderd，所以由這裡自己補）。與 Candy0707 test（sunnypilot）同一套規則。
// 與上游不同（刻意）：上游 --stream 一律編碼三顆鏡頭。opview 沒開（notcar / bodyteleop）時行為與上游相同。
static bool opview_enabled_param(Params &params) {
  for (const char *key : {"OpviewEnabled", "dp_dev_opview"}) {  // 同 system/opview/common.py 的 opview_enabled()
    if (params.checkKey(key) && params.getBool(key)) return true;
  }
  return false;
}

static bool stream_for_opview_only() {
  Params params;
  return opview_enabled_param(params) && !params.getBool("IsLiveStreaming");
}

// 延後啟動的車內鏡頭編碼器：等到 IsLiveStreaming 才開始。用自己的 EncoderdState（只有自己一個），
// 不參與道路 / 廣角已完成的啟動同步。
void deferred_driver_encoder_thread(LogCameraInfo cam_info) {
  Params params;
  while (!do_exit && !params.getBool("IsLiveStreaming")) {
    util::sleep_for(500);
  }
  if (do_exit) return;
  LOGW("driver camera requested: enabling %s", cam_info.thread_name);
  EncoderdState s;
  s.max_waiting = 1;
  encoder_thread(&s, cam_info);
}

template <size_t N>
void encoderd_thread(const LogCameraInfo (&cameras)[N], bool defer_driver = false) {
  EncoderdState s;

  std::set<VisionStreamType> streams;
  while (!do_exit) {
    streams = VisionIpcClient::getAvailableStreams("camerad", false);
    if (!streams.empty()) {
      break;
    }
    util::sleep_for(100);
  }

  if (!streams.empty()) {
    std::vector<std::thread> encoder_threads;
    for (auto stream : streams) {
      auto it = std::find_if(std::begin(cameras), std::end(cameras),
                             [stream](auto &cam) { return cam.stream_type == stream; });
      assert(it != std::end(cameras));
      if (defer_driver && stream == VISION_STREAM_DRIVER) {
        encoder_threads.push_back(std::thread(deferred_driver_encoder_thread, *it));
        continue;
      }
      ++s.max_waiting;
      encoder_threads.push_back(std::thread(encoder_thread, &s, *it));
    }

    for (auto &t : encoder_threads) t.join();
  }
}

int main(int argc, char* argv[]) {
  if (!Hardware::PC()) {
    int ret;
    ret = util::set_realtime_priority(52);
    assert(ret == 0);
    ret = util::set_core_affinity({3});
    assert(ret == 0);
  }
  if (argc > 1) {
    std::string arg1(argv[1]);
    if (arg1 == "--stream") {
      const bool opview_only = stream_for_opview_only();
      LOGW("stream encoderd: %s", opview_only ? "opview only (road + wide road, driver deferred until requested)" : "all cameras");
      encoderd_thread(stream_cameras_logged, opview_only);
    } else {
      LOGE("Argument '%s' is not supported", arg1.c_str());
    }
  } else {
    encoderd_thread(cameras_logged);
  }
  return 0;
}
