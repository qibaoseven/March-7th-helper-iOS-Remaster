#!/usr/bin/env python3
"""Evaluate the trained model on real cloud title frame, upstream battle frames and web screenshots."""
from __future__ import annotations

import json, os, sys
from pathlib import Path
import cv2, numpy as np, torch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from train import AnchorNet, W, H, MODELS, REPORTS, ROOT

THRESHOLD = 0.65


def predict(model, path, ids, names):
    im = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if im is None:
        return None
    im = cv2.cvtColor(im, cv2.COLOR_BGR2RGB)
    im = cv2.resize(im, (W, H), interpolation=cv2.INTER_AREA)
    x = torch.from_numpy(im).permute(2, 0, 1).float() / 255.0
    x = ((x - 0.5) / 0.5)[None]
    with torch.no_grad():
        probs = torch.sigmoid(model(x))[0].numpy()
    order = np.argsort(-probs)
    top = [{"id": ids[i], "name": names[i], "score": round(float(probs[i]), 4)} for i in order[:8]]
    return {"file": path.name, "width": int(im.shape[1]), "height": int(im.shape[0]), "top1": top[0], "topk": top}


def main():
    ckpt_path = MODELS / "screen_anchor_net_ft_state.pt"
    if not ckpt_path.exists():
        ckpt_path = MODELS / "screen_anchor_net_state.pt"
    ckpt = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    ids = ckpt.get("ids") or json.loads((MODELS.parent / "data" / "meta.json").read_text(encoding="utf-8"))["ids"]
    names = ckpt.get("names") or json.loads((MODELS.parent / "data" / "meta.json").read_text(encoding="utf-8"))["names"]
    model = AnchorNet(int(ckpt.get("num_classes", len(ids))))
    model.load_state_dict(ckpt["model"]); model.eval()
    groups = {
        "cloud_title": [ROOT / "real_samples" / "cloud" / "click_enter_title.jpg"],
        "upstream_battle": sorted((ROOT / "real_samples" / "upstream_battle").glob("*.png")),
        "web_screenshots": sorted((ROOT / "real_samples" / "web").glob("*.jpg")),
    }
    report = {"checkpoint": str(ckpt_path), "threshold": THRESHOLD, "groups": {}}
    lines = ["# 真实图片测试", "", f"阈值：{THRESHOLD}；模型：`{ckpt_path.name}`", ""]
    for gname, paths in groups.items():
        rows = []
        for p in paths:
            r = predict(model, p, ids, names)
            if r is None:
                continue
            r["matched"] = r["top1"]["score"] >= THRESHOLD
            rows.append(r)
        report["groups"][gname] = rows
        lines.append(f"## {gname}")
        lines.append("")
        lines.append("| 图片 | Top1 | 概率 | ≥阈值 | Top3 |")
        lines.append("|---|---|---:|:---:|---|")
        for r in rows:
            top3 = ", ".join(f"{t['id']} {t['score']:.3f}" for t in r["topk"][:3])
            lines.append(f"| {r['file']} | {r['top1']['id']} | {r['top1']['score']:.4f} | {'是' if r['matched'] else '否'} | {top3} |")
        lines.append("")
    REPORTS.mkdir(parents=True, exist_ok=True)
    (REPORTS / "real_eval.json").write_text(json.dumps(report, ensure_ascii=False, indent=1), encoding="utf-8")
    (REPORTS / "real_eval.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
