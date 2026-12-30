# 崩铁界面识别模型训练报告（CI / Apple Silicon）

## 数据与模型

- 类别：59 张界面模板裁片 / 57 个界面 ID（`activity`、`divergent_mode_select_cycle` 各 2 张变体）。
- 训练数据：由 59 张模板 + 程序化背景 / 上游真实战斗帧背景合成；真实战斗帧另作全 0 硬负样本，缓解误报。
- 输入：`[1, 3, 216, 384]` RGB，`(rgb/255-0.5)/0.5`；输出：57 类 sigmoid 概率。
- 结构：`AnchorNet`（5 段 Conv2d+BN+ReLU，stride 8，1×1 分类头 + 全局最大池化，约 9 万参数）。

## 合成验证集

- mAP：0.6458
- F1@0.5：0.6104；Precision：0.5396；Recall：0.7025
- Top1 正类命中率：0.8057

## 真实帧微调（单张云游戏标题帧，in-sample）

- `click_enter` 概率：0.9361；排序：1/57
- 上游真实战斗帧平均最高概率：0.0512（越低越不容易误报）

## 网上收集的崩铁图片测试

> 说明：这些图片来自公开攻略/媒体页面，UI 为英文/日文且非云游戏 1600×900 画面；模型训练素材是中文云游戏界面模板，因此结果用于暴露域差异，不代表真机云游戏表现。

### 云游戏标题帧

| 图片 | Top1 | 概率 | ≥0.65 | Top3 |
|---|---|---:|:---:|---|
| click_enter_title.jpg | click_enter | 0.9361 | 是 | click_enter 0.936, reward_guide 0.062, map 0.057 |

### 上游真实战斗帧

| 图片 | Top1 | 概率 | ≥0.65 | Top3 |
|---|---|---:|:---:|---|
| auto-animation.png | apocalyptic_exit_confirm | 0.0173 | 否 | apocalyptic_exit_confirm 0.017, click_enter 0.009, guide5 0.009 |
| auto.png | guide5 | 0.0545 | 否 | guide5 0.054, monthly_card 0.010, universe_report 0.008 |
| controls-branches.png | leave_temporarily | 0.1628 | 否 | leave_temporarily 0.163, enter_cloud_game 0.057, character_warp 0.050 |
| controls-yellow.png | leave_temporarily | 0.3273 | 否 | leave_temporarily 0.327, camera 0.166, character_warp 0.152 |
| manual-special-pulse.png | floating_grease_chronicles | 0.0933 | 否 | floating_grease_chronicles 0.093, menu 0.030, currency_wars_mode_select_normal 0.030 |
| manual-special.png | menu | 0.0231 | 否 | menu 0.023, guide5 0.003, currency_wars_mode_select_normal 0.003 |
| manual-support.png | currency_wars_mode_select | 0.0082 | 否 | currency_wars_mode_select 0.008, leave_temporarily 0.008, apocalyptic_exit_confirm 0.007 |
| manual.png | guide5 | 0.0032 | 否 | guide5 0.003, currency_wars_mode_select_normal 0.003, currency_wars_mode_select 0.003 |
| off-action.png | guide5 | 0.1589 | 否 | guide5 0.159, click_enter 0.009, apocalyptic_exit_confirm 0.008 |
| speed-disabled.png | currency_wars_homepage | 0.0042 | 否 | currency_wars_homepage 0.004, enter_cloud_game 0.001, camera 0.001 |
| speed-enabled.png | camera | 0.3079 | 否 | camera 0.308, activity 0.152, dispatch 0.055 |

### 网络游玩截图

| 图片 | Top1 | 概率 | ≥0.65 | Top3 |
|---|---|---:|:---:|---|
| battle_1.jpg | monthly_card | 0.9723 | 是 | monthly_card 0.972, menu 0.429, start_game 0.420 |
| battle_2.jpg | monthly_card | 0.9992 | 是 | monthly_card 0.999, purefiction 0.785, start_srpass 0.749 |
| phone_menu_1.jpg | interplanar_jump | 0.8774 | 是 | interplanar_jump 0.877, character 0.846, map3d 0.774 |
| phone_menu_2.jpg | monthly_card | 0.8813 | 是 | monthly_card 0.881, camera 0.791, character_warp 0.783 |
| sim_universe_result.jpg | start_game | 0.9997 | 是 | start_game 1.000, universe_report 0.999, redemption 0.958 |
| sim_universe_world7.jpg | monthly_card | 0.9674 | 是 | monthly_card 0.967, apocalyptic 0.956, universe_report 0.912 |
| sim_universe_world9.jpg | monthly_card | 0.9830 | 是 | monthly_card 0.983, purefiction 0.895, dispatch 0.782 |

## 产物

- Core AI：`/Users/runner/work/March-7th-helper-iOS-Remaster/March-7th-helper-iOS-Remaster/ai-training/out/models/screen_anchor_net.aimodel`（367475 字节）
- Core ML：`screen_anchor_net.mlmodel`
- 类别表：`model_config.json`

## 结论

- 合成验证与云游戏标题帧表现正常，说明链路（训练 → Core ML/Core AI 导出）已打通。
- 网络英文/日文攻略图与中文云游戏界面存在明显域差异；App 中 AI 置信度不足时会自动回退原生 OpenCV 模板匹配，避免误识别。
