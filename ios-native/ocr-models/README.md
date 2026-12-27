# OCR 模型（PP-OCRv4 / NCNN，iOS arm64 用）

- `ch_PP-OCRv4_det_infer.ncnn.{bin,param}` / `ch_PP-OCRv4_rec_infer.ncnn.{bin,param}`：来自 March7thAssistant `Android/app/src/main/ocr-models/`。
- `ppocr_keys_v1.txt`：PP-OCRv4 识别字符表（6622 行），与 RapidOCR 的 PP-OCRv4 rec 一致。

配合 `ios-native/python-packages/ncnn.cpython-315-iphoneos.so`（ncnn 静态库 + pybind11 扩展，iOS 17+ arm64，无 Vulkan/OpenMP，纯 CPU FP32）与完整版 `ios-native/python-packages/rapidocr/`（3.8.1，与 March7thAssistant requirements.txt 锁定版本一致；已剔除 ONNX 模型，依赖 omegaconf/antlr4/colorlog/yaml/tqdm + 纯 Python pyclipper/shapely shim）使用。

March7thAssistant 的 `module/ocr/ncnn_engine.py` 需要传入 `ncnn_config`：
```
{
  "det_param": ".../ch_PP-OCRv4_det_infer.ncnn.param",
  "det_bin":   ".../ch_PP-OCRv4_det_infer.ncnn.bin",
  "rec_param": ".../ch_PP-OCRv4_rec_infer.ncnn.param",
  "rec_bin":   ".../ch_PP-OCRv4_rec_infer.ncnn.bin",
  "rec_keys_path": ".../ppocr_keys_v1.txt",
  "num_threads": 4,
}
```
注意：若 App 同时安装了 `ios-webview-host/Python/rapidocr_shim`（Vision OCR 版 `rapidocr`），两者包名冲突；Vision OCR 是默认路径，只有在需要纯 CPU NCNN 离线推理时才用完整版 `rapidocr` 替换。`ncnn` 扩展本身可独立 `import ncnn`。
