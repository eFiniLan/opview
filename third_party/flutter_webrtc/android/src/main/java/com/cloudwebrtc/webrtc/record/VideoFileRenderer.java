// Modifications by Signify, Copyright 2025, Signify Holding -  SPDX-License-Identifier: MIT
// opview 修改（v2.0.16，說明見 third_party/flutter_webrtc/OPVIEW_PATCH_zh-TW.md「2. 錄影」）：
//   1. 編碼器初始化移到 render thread 非同步進行：原本在 onFrame（WebRTC 解碼執行緒）裡同步試遍所有設定，
//      會卡住解碼與主執行緒的 VideoTrack.addSink（log：Probable deadlock … nativeAddSink，畫面凍結 3～4 秒）。
//   2. 逐一嘗試手機上所有支援 Surface 輸入的 H.264 編碼器（硬體優先，再軟體），每種最多幾組解析度 / 位元率，
//      失敗時完整釋放 encoder / surface / EGL surface，不會殘留佔住硬體編碼器。
//   3. 用 org.webrtc.Logging 記錄（會經 flutter_webrtc 的 injectable logger 進到 opview log），找得到失敗原因。
//   4. 編碼器還沒好 / 失敗時直接丟掉畫面，不再排隊；render thread 落後超過 3 張也丟，避免記憶體堆積。
//   5. release 時一定釋放 MediaMuxer（原本 muxer 沒啟動就不釋放）；GL drawer 在 EGL 釋放前先釋放。
//   音訊部分（opview 不錄音）未修改。

package com.cloudwebrtc.webrtc.record;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.media.MediaMuxer;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Range;
import android.view.Surface;

import org.webrtc.EglBase;
import org.webrtc.GlRectDrawer;
import org.webrtc.Logging;
import org.webrtc.VideoFrame;
import org.webrtc.VideoFrameDrawer;
import org.webrtc.VideoSink;
import org.webrtc.audio.JavaAudioDeviceModule;
import org.webrtc.audio.JavaAudioDeviceModule.SamplesReadyCallback;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicInteger;

class VideoFileRenderer implements VideoSink, SamplesReadyCallback {
    private static final String TAG = "VideoFileRenderer";
    private final HandlerThread renderThread;
    private final Handler renderThreadHandler;
    private final HandlerThread audioThread;
    private final Handler audioThreadHandler;
    private int outputFileWidth = -1;
    private int outputFileHeight = -1;
    private ByteBuffer[] audioInputBuffers;
    private ByteBuffer[] audioOutputBuffers;
    private EglBase eglBase;
    private final EglBase.Context sharedContext;
    private VideoFrameDrawer frameDrawer;

    private static final String MIME_TYPE = "video/avc";    // H.264 Advanced Video Coding
    private static final int FRAME_RATE = 30;
    private static final int IFRAME_INTERVAL = 5;           // 5 seconds between I-frames

    // 編碼器狀態：0 還沒開始、1 初始化中、2 可以錄、3 失敗（之後的畫面全部丟掉）
    private static final int ENC_IDLE = 0, ENC_INIT = 1, ENC_READY = 2, ENC_FAILED = 3;
    private volatile int encState = ENC_IDLE;
    private final AtomicInteger pendingFrames = new AtomicInteger();
    private static final int MAX_PENDING_FRAMES = 3;
    private boolean drawErrorLogged = false;

    private final MediaMuxer mediaMuxer;
    private MediaCodec encoder;
    private final MediaCodec.BufferInfo bufferInfo;
    private MediaCodec.BufferInfo audioBufferInfo;
    private int trackIndex = -1;
    private int audioTrackIndex;
    private volatile boolean isRunning = true;
    private GlRectDrawer drawer;
    private Surface surface;
    private MediaCodec audioEncoder;
    private volatile boolean muxerStarted = false;
    private long videoFrameStart = 0;
    private long presTime = 0L;

    VideoFileRenderer(String outputFile, final EglBase.Context sharedContext, boolean withAudio) throws IOException {
        renderThread = new HandlerThread(TAG + "RenderThread");
        renderThread.start();
        renderThreadHandler = new Handler(renderThread.getLooper());
        if (withAudio) {
            audioThread = new HandlerThread(TAG + "AudioThread");
            audioThread.start();
            audioThreadHandler = new Handler(audioThread.getLooper());
        } else {
            audioThread = null;
            audioThreadHandler = null;
        }
        bufferInfo = new MediaCodec.BufferInfo();
        this.sharedContext = sharedContext;

        // MediaMuxer：要等編碼器送出輸出格式後才能 addTrack / start
        mediaMuxer = new MediaMuxer(outputFile, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4);

        audioTrackIndex = withAudio ? -1 : 0;
    }

    // ---------------- 編碼器選擇 ----------------

    private static boolean isSoftwareCodec(MediaCodecInfo info) {
        if (Build.VERSION.SDK_INT >= 29) return info.isSoftwareOnly();
        String n = info.getName().toLowerCase();
        return n.startsWith("omx.google.") || n.startsWith("c2.android.") || !n.startsWith("omx.") && !n.startsWith("c2.");
    }

    /** 手機上所有可用 Surface 輸入的 H.264 編碼器：硬體在前、軟體在後 */
    private static List<MediaCodecInfo> avcSurfaceEncoders() {
        List<MediaCodecInfo> hw = new ArrayList<>(), sw = new ArrayList<>();
        try {
            for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (!info.isEncoder()) continue;
                boolean avc = false;
                for (String t : info.getSupportedTypes()) if (MIME_TYPE.equalsIgnoreCase(t)) avc = true;
                if (!avc) continue;
                boolean surfaceOk = false;
                try {
                    for (int c : info.getCapabilitiesForType(MIME_TYPE).colorFormats)
                        if (c == MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface) surfaceOk = true;
                } catch (Exception ignored) {
                }
                if (!surfaceOk) {
                    Logging.w(TAG, "recording encoder " + info.getName() + " has no surface input, skipped");
                    continue;
                }
                (isSoftwareCodec(info) ? sw : hw).add(info);
            }
        } catch (Exception e) {
            Logging.e(TAG, "recording encoder list failed: " + e);
        }
        List<MediaCodecInfo> all = new ArrayList<>(hw);
        all.addAll(sw);
        return all;
    }

    /** 某個編碼器要嘗試的設定（解析度由大到小；每個解析度先試完整設定，再試最精簡設定） */
    private static List<EncoderConfig> configsFor(MediaCodecInfo info, int frameW, int frameH) {
        List<EncoderConfig> out = new ArrayList<>();
        MediaCodecInfo.VideoCapabilities vc;
        try {
            vc = info.getCapabilitiesForType(MIME_TYPE).getVideoCapabilities();
        } catch (Exception e) {
            return out;
        }
        boolean sw = isSoftwareCodec(info);
        List<int[]> res = new ArrayList<>();
        // 軟體編碼器太慢：最大 1280x720
        if (!sw || frameW * frameH <= 1280 * 720) res.add(new int[]{frameW, frameH});
        for (int[] r : new int[][]{{1280, 720}, {848, 480}, {640, 360}}) {
            if (r[0] <= frameW && r[1] <= frameH && !(r[0] == frameW && r[1] == frameH)) res.add(r);
        }
        Range<Integer> br = vc.getBitrateRange();
        for (int[] r : res) {
            int w = r[0] & ~1, h = r[1] & ~1; // 偶數
            if (!vc.isSizeSupported(w, h)) {
                Logging.w(TAG, "recording encoder " + info.getName() + " does not support " + w + "x" + h);
                continue;
            }
            int target = w * h >= 1280 * 720 ? (sw ? 2_000_000 : 6_000_000) : (sw ? 1_000_000 : 3_000_000);
            int bitrate = br.clamp(target);
            out.add(new EncoderConfig(w, h, bitrate, MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline));
            out.add(new EncoderConfig(w, h, bitrate, 0)); // profile 0 = 精簡設定（不指定 profile 等選項）
        }
        return out;
    }

    private void cleanupEncoderTry() {
        if (eglBase != null) {
            try {
                eglBase.releaseSurface();
            } catch (Exception ignored) {
            }
        }
        if (surface != null) {
            try {
                surface.release();
            } catch (Exception ignored) {
            }
            surface = null;
        }
        if (encoder != null) {
            try {
                encoder.stop();
            } catch (Exception ignored) {
            }
            try {
                encoder.release();
            } catch (Exception ignored) {
            }
            encoder = null;
        }
    }

    /** 在 render thread 執行：建立編碼器 + EGL 錄影 surface */
    private void initVideoEncoderOnRenderThread(int frameW, int frameH) {
        long t0 = System.currentTimeMillis();
        try {
            eglBase = EglBase.create(sharedContext, EglBase.CONFIG_RECORDABLE);
        } catch (Exception e) {
            Logging.e(TAG, "recording failed: EGL context (recordable) " + e);
            eglBase = null;
            encState = ENC_FAILED;
            return;
        }
        List<MediaCodecInfo> codecs = avcSurfaceEncoders();
        if (codecs.isEmpty()) {
            Logging.e(TAG, "recording failed: no H.264 surface encoder on this device");
            encState = ENC_FAILED;
            return;
        }
        int tries = 0;
        for (MediaCodecInfo info : codecs) {
            for (EncoderConfig cfg : configsFor(info, frameW, frameH)) {
                tries++;
                String step = "create";
                try {
                    MediaFormat format = MediaFormat.createVideoFormat(MIME_TYPE, cfg.width, cfg.height);
                    format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
                    format.setInteger(MediaFormat.KEY_BIT_RATE, cfg.bitrate);
                    format.setInteger(MediaFormat.KEY_FRAME_RATE, FRAME_RATE);
                    format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, IFRAME_INTERVAL);
                    if (cfg.profile != 0) {
                        format.setInteger(MediaFormat.KEY_PRIORITY, 0);
                        if (!"OMX.hisi.video.encoder.avc".equals(info.getName())) {
                            format.setInteger(MediaFormat.KEY_PROFILE, cfg.profile);
                        }
                    }
                    encoder = MediaCodec.createByCodecName(info.getName());
                    step = "configure";
                    encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                    step = "input surface";
                    surface = encoder.createInputSurface();
                    step = "start";
                    encoder.start();
                    step = "EGL surface";
                    eglBase.createSurface(surface);
                    eglBase.makeCurrent();
                    drawer = new GlRectDrawer();
                    outputFileWidth = cfg.width;
                    outputFileHeight = cfg.height;
                    encState = ENC_READY;
                    Logging.w(TAG, "recording encoder ready: " + info.getName() + " " + cfg.width + "x" + cfg.height
                            + " " + (cfg.bitrate / 1000) + " kbps" + (cfg.profile == 0 ? " (minimal format)" : "")
                            + ", " + tries + " tries, " + (System.currentTimeMillis() - t0) + " ms");
                    return;
                } catch (Exception e) {
                    Logging.w(TAG, "recording encoder " + info.getName() + " " + cfg + " failed at " + step + ": " + e);
                    cleanupEncoderTry();
                }
            }
        }
        Logging.e(TAG, "recording failed: no encoder config worked (" + tries + " tries, "
                + (System.currentTimeMillis() - t0) + " ms)");
        encState = ENC_FAILED;
    }

    // ---------------- 畫面 ----------------

    @Override
    public void onFrame(VideoFrame frame) {
        if (!isRunning) return;
        int s = encState;
        if (s == ENC_IDLE) {
            encState = ENC_INIT;
            final int w = frame.getRotatedWidth(), h = frame.getRotatedHeight();
            renderThreadHandler.post(() -> initVideoEncoderOnRenderThread(w, h));
            return; // 這張不錄（編碼器還沒好）
        }
        if (s != ENC_READY) return;
        if (pendingFrames.get() >= MAX_PENDING_FRAMES) return; // render thread 落後：丟掉
        frame.retain();
        pendingFrames.incrementAndGet();
        renderThreadHandler.post(() -> {
            try {
                renderFrameOnRenderThread(frame);
            } finally {
                frame.release();
                pendingFrames.decrementAndGet();
            }
        });
    }

    private void renderFrameOnRenderThread(VideoFrame frame) {
        if (encState != ENC_READY || drawer == null || encoder == null || !isRunning) return;
        try {
            if (frameDrawer == null) frameDrawer = new VideoFrameDrawer();
            frameDrawer.drawFrame(frame, drawer, null, 0, 0, outputFileWidth, outputFileHeight);
            eglBase.swapBuffers();
            drainEncoder();
        } catch (Exception e) {
            if (!drawErrorLogged) {
                drawErrorLogged = true;
                Logging.e(TAG, "recording frame render failed: " + e);
            }
        }
    }

    /**
     * Release all resources. All already posted frames will be rendered first.
     */
    void release() {
        isRunning = false;
        CountDownLatch latch = new CountDownLatch(audioThreadHandler != null ? 2 : 1);
        if (audioThreadHandler != null) {
            audioThreadHandler.post(() -> {
                try {
                    if (audioEncoder != null) {
                        audioEncoder.stop();
                        audioEncoder.release();
                    }
                    audioThread.quit();
                } finally {
                    latch.countDown();
                }
            });
        }

        renderThreadHandler.post(() -> {
            try {
                if (encoder != null) {
                    try {
                        drainEncoder(); // 收最後的輸出
                    } catch (Exception ignored) {
                    }
                }
                // GL 物件要在 EGL context 還在時釋放（render thread 上，context 是 current）
                if (frameDrawer != null) {
                    try {
                        frameDrawer.release();
                    } catch (Exception ignored) {
                    }
                    frameDrawer = null;
                }
                if (drawer != null) {
                    try {
                        drawer.release();
                    } catch (Exception ignored) {
                    }
                    drawer = null;
                }
                cleanupEncoderTry();
                if (eglBase != null) {
                    try {
                        eglBase.release();
                    } catch (Exception ignored) {
                    }
                    eglBase = null;
                }
                if (muxerStarted) {
                    try {
                        mediaMuxer.stop();
                    } catch (Exception e) {
                        Logging.e(TAG, "recording muxer stop failed: " + e);
                    }
                    muxerStarted = false;
                }
                try {
                    mediaMuxer.release();
                } catch (Exception ignored) {
                }
                if (encState != ENC_READY) {
                    Logging.w(TAG, "recording released without a working encoder (state " + encState + ")");
                }
                renderThread.quit();
            } finally {
                latch.countDown();
            }
        });

        try {
            latch.await();
        } catch (InterruptedException e) {
            Logging.e(TAG, "Release interrupted " + e);
            Thread.currentThread().interrupt();
        }
    }

    private void drainEncoder() {
        while (true) {
            int encoderStatus = encoder.dequeueOutputBuffer(bufferInfo, 10000);
            if (encoderStatus == MediaCodec.INFO_TRY_AGAIN_LATER) {
                break;
            } else if (encoderStatus == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                // getOutputBuffer(index) 不需要處理
            } else if (encoderStatus == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                MediaFormat newFormat = encoder.getOutputFormat();
                trackIndex = mediaMuxer.addTrack(newFormat);
                if (trackIndex != -1 && audioTrackIndex != -1 && !muxerStarted) {
                    mediaMuxer.start();
                    muxerStarted = true;
                    Logging.w(TAG, "recording muxer started");
                }
                if (!muxerStarted)
                    break;
            } else if (encoderStatus < 0) {
                Logging.e(TAG, "unexpected result from encoder.dequeueOutputBuffer: " + encoderStatus);
                break;
            } else { // encoderStatus >= 0
                try {
                    ByteBuffer encodedData = encoder.getOutputBuffer(encoderStatus);
                    if (encodedData == null) {
                        Logging.e(TAG, "encoderOutputBuffer " + encoderStatus + " was null");
                        break;
                    }
                    encodedData.position(bufferInfo.offset);
                    encodedData.limit(bufferInfo.offset + bufferInfo.size);
                    if (videoFrameStart == 0 && bufferInfo.presentationTimeUs != 0) {
                        videoFrameStart = bufferInfo.presentationTimeUs;
                    }
                    bufferInfo.presentationTimeUs -= videoFrameStart;
                    if (muxerStarted && bufferInfo.size > 0
                            && (bufferInfo.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0)
                        mediaMuxer.writeSampleData(trackIndex, encodedData, bufferInfo);
                    encoder.releaseOutputBuffer(encoderStatus, false);
                    if ((bufferInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        break;
                    }
                } catch (Exception e) {
                    Logging.e(TAG, "recording write sample failed: " + e);
                    break;
                }
            }
        }
    }

    // ---------------- 音訊（未修改；opview 不錄音） ----------------

    private void drainAudio() {
        if (audioBufferInfo == null)
            audioBufferInfo = new MediaCodec.BufferInfo();

        while (true) {
            int encoderStatus = audioEncoder.dequeueOutputBuffer(audioBufferInfo, 1000);

            if (encoderStatus == MediaCodec.INFO_TRY_AGAIN_LATER) {
                break;
            } else if (encoderStatus == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                audioOutputBuffers = audioEncoder.getOutputBuffers();
            } else if (encoderStatus == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                MediaFormat newFormat = audioEncoder.getOutputFormat();
                audioTrackIndex = mediaMuxer.addTrack(newFormat);
                if (trackIndex != -1 && audioTrackIndex != -1 && !muxerStarted) {
                    mediaMuxer.start();
                    muxerStarted = true;
                }
                if (!muxerStarted)
                    break;
            } else if (encoderStatus < 0) {
                Logging.e(TAG, "unexpected result from encoder.dequeueOutputBuffer: " + encoderStatus);
            } else { // encoderStatus >= 0
                try {
                    ByteBuffer encodedData = audioOutputBuffers[encoderStatus];
                    if (encodedData == null) {
                        Logging.e(TAG, "encoderOutputBuffer " + encoderStatus + " was null");
                        break;
                    }
                    encodedData.position(audioBufferInfo.offset);
                    encodedData.limit(audioBufferInfo.offset + audioBufferInfo.size);

                    if (muxerStarted)
                        mediaMuxer.writeSampleData(audioTrackIndex, encodedData, audioBufferInfo);

                    isRunning = isRunning && (audioBufferInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) == 0;
                    audioEncoder.releaseOutputBuffer(encoderStatus, false);

                    if ((audioBufferInfo.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        break;
                    }
                } catch (Exception e) {
                    Logging.e(TAG, "audio write failed: " + e);
                    break;
                }
            }
        }
    }

    @Override
    public void onWebRtcAudioRecordSamplesReady(JavaAudioDeviceModule.AudioSamples audioSamples) {
        if (!isRunning)
            return;
        audioThreadHandler.post(() -> {
            if (audioEncoder == null) try {
                audioEncoder = MediaCodec.createEncoderByType("audio/mp4a-latm");
                MediaFormat format = new MediaFormat();
                format.setString(MediaFormat.KEY_MIME, "audio/mp4a-latm");
                format.setInteger(MediaFormat.KEY_CHANNEL_COUNT, audioSamples.getChannelCount());
                format.setInteger(MediaFormat.KEY_SAMPLE_RATE, audioSamples.getSampleRate());
                format.setInteger(MediaFormat.KEY_BIT_RATE, 64 * 1024);
                format.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC);
                audioEncoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                audioEncoder.start();
                audioInputBuffers = audioEncoder.getInputBuffers();
                audioOutputBuffers = audioEncoder.getOutputBuffers();
            } catch (IOException exception) {
                Logging.e(TAG, "audio encoder failed: " + exception);
            }

            int bufferIndex = audioEncoder.dequeueInputBuffer(0);
            if (bufferIndex >= 0) {
                ByteBuffer buffer = audioInputBuffers[bufferIndex];
                buffer.clear();
                byte[] data = audioSamples.getData();
                buffer.put(data);
                audioEncoder.queueInputBuffer(bufferIndex, 0, data.length, presTime, 0);
                presTime += data.length * 125 / 12; // 1000000 microseconds / 48000hz / 2 bytes
            }
            drainAudio();
        });
    }

}
