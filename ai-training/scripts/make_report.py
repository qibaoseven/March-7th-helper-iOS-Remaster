#!/usr/bin/env python3
"""Assemble a concise training/evaluation report from CI artifacts."""
from __future__ import annotations

import json, os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = Path(os.environ.get("AI_RUN_DIR", ROOT / "out"))
REPORTS = OUT / "reports"
MODELS = OUT / "models"

metrics = json.loads((REPORTS / "metrics.json").read_text(encoding="utf-8"))
real_eval = json.loads((REPORTS / "real_eval.json").read_text(encoding="utf-8"))
coreai = json.loads((REPORTS / "coreai_export.json").read_text(encoding="utf-8"))

ft_ckpt = MODELS / "screen_anchor_net_ft_state.pt"
import torch
ft = torch.load(ft_ckpt, map_location="cpu", weights_only=False) if ft_ckpt.exists() else {}
final = metrics.get("final", {})
lines = [
    "# 崩铁界面识别模型训练报告（CI）",
    "",
    "## 数据与模型",
    "",
    "- 类别：59 张界面模板裁片 / 57 个界面 ID（`activity`、`divergent_mode_select_cycle` 各 2 张变体）。",
    "- 训练数据：由 59 张模板 + 程序化背景 / 上游真实战斗帧背景合成；真实战斗帧另作全 0 硬负样本，缓解误报。",
    "- 输入：`[1, 3, 216, 384]` RGB，`(rgb/255-0.5)/0.5`；输出：57 类 sigmoid 概率。",
    "- 结构：`AnchorNet`（5 段 Conv2d+BN+ReLU，stride 8，1×1 分类头 + 全局最大池化，约 9 万参数）。",
    "",
    "## 合成验证集",
    "",
    f"- mAP：{final.get('mAP', 0):.4f}",
    f"- F1@0.5：{final.get('f1@0.5', 0):.4f}；Precision：{final.get('precision@0.5', 0):.4f}；Recall：{final.get('recall@0.5', 0):.4f}",
    f"- Top1 正类命中率：{final.get('top1_positive_recall', 0):.4f}",
    "",
    "## 真实帧微调（单张云游戏标题帧，in-sample）",
    "",
    f"- `click_enter` 概率：{ft.get('real_click_score', 0):.4f}；排序：{ft.get('real_click_rank', '?')}/57",
    f"- 上游真实战斗帧平均最高概率：{ft.get('real_neg_max', 0):.4f}（越低越不容易误报）",
    "",
    "## 网上收集的崩铁图片测试",
    "",
    "> 说明：这些图片来自公开攻略/媒体页面，UI 为英文/日文且非云游戏 1600×900 画面；模型训练素材是中文云游戏界面模板，因此结果用于暴露域差异，不代表真机云游戏表现。",
    "",
]

def table(rows):
    out = ["| 图片 | Top1 | 概率 | ≥0.65 | Top3 |", "|---|---|---:|:---:|---|"]
    for r in rows:
        top3 = ", ".join(f"{t['id']} {t['score']:.3f}" for t in r["topk"][:3])
        out.append(f"| {r['file']} | {r['top1']['id']} | {r['top1']['score']:.4f} | {'是' if r['matched'] else '否'} | {top3} |")
    return out

for gname, title in [("cloud_title", "云游戏标题帧"), ("upstream_battle", "上游真实战斗帧"), ("web_screenshots", "网络游玩截图")]:
    rows = real_eval.get("groups", {}).get(gname, [])
    if not rows:
        continue
    lines += [f"### {title}", ""] + table(rows) + [""]

lines += [
    "## 产物",
    "",
    f"- Core AI：`{coreai.get('asset', '')}`（{sum(s for _, s in coreai.get('files', []))} 字节）",
    "- Core ML：`screen_anchor_net.mlmodel`",
    "- 类别表：`model_config.json`",
    "",
    "## 结论",
    "",
    "- 合成验证与云游戏标题帧表现正常，说明链路（训练 → Core ML/Core AI 导出）已打通。",
    "- 网络英文/日文攻略图与中文云游戏界面存在明显域差异（域外图片会出现高置信误报）；App 中 AI 仅作为候选优先，必须再通过原生 OpenCV 模板复核才会采用，否则回退全量 OpenCV 扫描。",
]
(REPORTS / "training_report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
print("wrote", REPORTS / "training_report.md")
