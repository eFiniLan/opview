#!/usr/bin/env python3
# 車型 3D 辨識（v2.0.13）：把 Google Coral 的 EfficientDet-Lite PTQ 模型改成 opview 用的格式
#
# 來源：https://github.com/google-coral/test_data（Apache-2.0）
#   efficientdet_lite1_384_ptq.tflite → efficientdet_lite1.tflite + anchors_lite1.f32
#   （Lite2：efficientdet_lite2_448_ptq.tflite 也可用同樣方式轉；v2.0.13 已取消內建）
# 做法：移除最後的 TFLite_Detection_PostProcess，輸出改成它的兩個輸入（與 MediaPipe efficientdet_lite0 相同格式）：
#   StatefulPartitionedCall:0 原始框 [1,N,4]（ty,tx,th,tw，反量化後 float）
#   StatefulPartitionedCall:1 分數 [1,N,90]（Sigmoid 後的機率）
# anchors 取自後處理的第 3 個輸入（常數 [N,4]：yc,xc,h,w float32 little-endian）
# 需要：pip install tensorflow（用 tensorflow.lite.tools.flatbuffer_utils）
#
# 用法：python strip_detector_postprocess.py 原檔.tflite 輸出.tflite 輸出anchors.f32
import sys
import numpy as np
from tensorflow.lite.tools import flatbuffer_utils as fu

src, dst, anchors_out = sys.argv[1:4]
m = fu.read_model(src)
sg = m.subgraphs[0]
codes = m.operatorCodes
idx = [i for i, op in enumerate(sg.operators)
       if codes[op.opcodeIndex].customCode and b'PostProcess' in codes[op.opcodeIndex].customCode]
assert len(idx) == 1 and idx[0] == len(sg.operators) - 1, '找不到（唯一、最後的）TFLite_Detection_PostProcess'
pp = sg.operators[idx[0]]
box_t, score_t, anc_t = [int(x) for x in pp.inputs]
a = np.frombuffer(bytes(m.buffers[sg.tensors[anc_t].buffer].data), dtype='<f4')
a.tofile(anchors_out)
del sg.operators[idx[0]]
sg.outputs = np.array([score_t, box_t], dtype=np.int32)
sg.tensors[score_t].name = b'StatefulPartitionedCall:1'
sg.tensors[box_t].name = b'StatefulPartitionedCall:0'
fu.write_model(m, dst)
print(dst, 'anchors', a.size // 4)
