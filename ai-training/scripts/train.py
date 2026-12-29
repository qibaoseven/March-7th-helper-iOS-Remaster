#!/usr/bin/env python3
"""Train a compact multi-label screen-anchor detector on synthetic frames.

Output: 57 logits per 16:9 frame (one per screen id in assets/config/screens.json).
Model is fully convolutional + global max pool; no pretrained weights.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import random
import time
from pathlib import Path

import cv2
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from torch.utils.data import Dataset, DataLoader

ROOT = Path(__file__).resolve().parents[1]
OUT = Path(os.environ.get("AI_RUN_DIR", ROOT / "out"))
DATA = OUT / "data"
MODELS = OUT / "models"
REPORTS = OUT / "reports"
MODELS.mkdir(parents=True, exist_ok=True)
REPORTS.mkdir(parents=True, exist_ok=True)
W, H = 384, 216
STRIDE = 8
GH, GW = H // STRIDE, W // STRIDE


class AnchorNet(nn.Module):
    def __init__(self, num_classes: int = 57):
        super().__init__()
        def cbr(i, o, k=3, s=1, p=1):
            return nn.Sequential(nn.Conv2d(i, o, k, s, p, bias=False), nn.BatchNorm2d(o), nn.ReLU(inplace=True))
        self.features = nn.Sequential(
            cbr(3, 24, 3, 2, 1),   # stride 2: 108x192
            cbr(24, 32, 3, 2, 1),  # stride 4: 54x96
            cbr(32, 48, 3, 2, 1),  # stride 8: 27x48
            cbr(48, 64),
            cbr(64, 64),
        )
        self.head = nn.Conv2d(64, num_classes, 1)

    def forward(self, x):
        m = self.head(self.features(x))          # [B, C, 27, 48]
        return m.amax(dim=(2, 3))                # [B, C]

    def forward_map(self, x):
        return self.head(self.features(x))


class FrameDataset(Dataset):
    def __init__(self, split: str, train: bool):
        self.dir = DATA / split
        self.train = train
        self.items = json.loads((self.dir / "labels.json").read_text(encoding="utf-8"))
        self.imgs = []
        for it in self.items:
            im = cv2.imread(str(self.dir / "images" / it["file"]), cv2.IMREAD_COLOR)
            if im is None:
                raise RuntimeError(it["file"])
            im = cv2.resize(im, (W, H), interpolation=cv2.INTER_AREA)
            self.imgs.append(cv2.cvtColor(im, cv2.COLOR_BGR2RGB))
        self.labels = np.array([it["labels"] for it in self.items], dtype=np.float32)
        self.targets = np.full((len(self.items), self.labels.shape[1]), -1, dtype=np.int64)
        for i, it in enumerate(self.items):
            for b in it.get("boxes", []):
                ci = int(b["class"])
                if self.targets[i, ci] >= 0:
                    continue
                x0, y0, x1, y1 = b["box"]
                sx, sy = W / 1024.0, H / 576.0
                cx = (x0 + x1) * 0.5 * sx
                cy = (y0 + y1) * 0.5 * sy
                gx = int(np.clip(cx / STRIDE, 0, GW - 1))
                gy = int(np.clip(cy / STRIDE, 0, GH - 1))
                self.targets[i, ci] = gy * GW + gx

    def __len__(self):
        return len(self.items)

    def __getitem__(self, idx):
        im = self.imgs[idx].copy()
        if self.train:
            # light photometric jitter only; anchors/text must not be flipped
            if random.random() < 0.6:
                a = random.uniform(0.88, 1.12)
                b = random.uniform(-10, 10)
                im = np.clip(im.astype(np.float32) * a + b, 0, 255).astype(np.uint8)
            if random.random() < 0.3:
                im = cv2.GaussianBlur(im, (3, 3), random.uniform(0.2, 0.6))
            if random.random() < 0.35:
                noise = np.random.default_rng(random.randrange(1 << 30)).normal(0, random.uniform(2, 7), im.shape).astype(np.float32)
                im = np.clip(im.astype(np.float32) + noise, 0, 255).astype(np.uint8)
        x = torch.from_numpy(im).permute(2, 0, 1).float() / 255.0
        x = (x - 0.5) / 0.5
        y = torch.from_numpy(self.labels[idx])
        t = torch.from_numpy(self.targets[idx])
        return x, y, t


def average_precision(scores, labels):
    # scores/labels: [N] for one class
    if labels.sum() <= 0:
        return None
    order = np.argsort(-scores)
    y = labels[order]
    tp = np.cumsum(y)
    precision = tp / np.arange(1, len(y) + 1)
    return float((precision * y).sum() / y.sum())


@torch.no_grad()
def evaluate(model, loader, pos_weight=None):
    model.eval()
    all_logits, all_y = [], []
    for x, y, _t in loader:
        logits = model(x)
        all_logits.append(logits.numpy())
        all_y.append(y.numpy())
    logits = np.concatenate(all_logits)
    y = np.concatenate(all_y)
    probs = 1 / (1 + np.exp(-logits))
    pred = (probs >= 0.5).astype(np.float32)
    tp = (pred * y).sum()
    fp = (pred * (1 - y)).sum()
    fn = ((1 - pred) * y).sum()
    prec = float(tp / max(1e-9, tp + fp))
    rec = float(tp / max(1e-9, tp + fn))
    f1 = float(2 * prec * rec / max(1e-9, prec + rec))
    exact = float((pred == y).all(axis=1).mean())
    # top-1: does the highest-prob class belong to the positive set (images with >=1 positive)?
    has_pos = y.sum(axis=1) > 0
    top1 = float(y[np.where(has_pos)[0], probs[has_pos].argmax(axis=1)].mean()) if has_pos.any() else 0.0
    aps = []
    for c in range(y.shape[1]):
        ap = average_precision(probs[:, c], y[:, c])
        if ap is not None:
            aps.append(ap)
    return {
        "precision@0.5": prec, "recall@0.5": rec, "f1@0.5": f1,
        "exact_match": exact, "top1_positive_recall": top1,
        "mAP": float(np.mean(aps)) if aps else 0.0,
        "mean_pos_prob": float(probs[y == 1].mean()) if (y == 1).any() else 0.0,
        "mean_neg_prob": float(probs[y == 0].mean()) if (y == 0).any() else 0.0,
    }, probs, y


def predict_real(model, meta, img_path, out_json=None):
    model.eval()
    im = cv2.imread(str(img_path), cv2.IMREAD_COLOR)
    im = cv2.cvtColor(im, cv2.COLOR_BGR2RGB)
    im = cv2.resize(im, (W, H), interpolation=cv2.INTER_AREA)
    x = torch.from_numpy(im).permute(2, 0, 1).float() / 255.0
    x = ((x - 0.5) / 0.5)[None]
    with torch.no_grad():
        probs = torch.sigmoid(model(x))[0].numpy()
    order = np.argsort(-probs)
    out = [{"id": meta["ids"][i], "name": meta["names"][i], "score": float(probs[i])} for i in order]
    print("REAL FRAME TOP-12:")
    for r in out[:12]:
        print(f"  {r['score']:.4f}  {r['id']:32s} {r['name']}")
    for target in ("click_enter", "main", "enter_cloud_game", "start_game"):
        if target in meta["ids"]:
            i = meta["ids"].index(target)
            rank = int(np.where(order == i)[0][0]) + 1
            print(f"  target {target}: score={probs[i]:.4f} rank={rank}/{len(order)}")
    if out_json:
        Path(out_json).write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--epochs", type=int, default=int(os.environ.get("AI_EPOCHS", "10")))
    ap.add_argument("--batch", type=int, default=16)
    ap.add_argument("--lr", type=float, default=2e-3)
    ap.add_argument("--bench", action="store_true")
    args = ap.parse_args()

    torch.set_num_threads(int(os.environ.get("AI_THREADS", "4")))
    random.seed(123); np.random.seed(123); torch.manual_seed(123)
    meta = json.loads((DATA / "meta.json").read_text(encoding="utf-8"))
    ncls = meta["num_classes"]
    train_ds = FrameDataset("train", True)
    val_ds = FrameDataset("val", False)
    train_ld = DataLoader(train_ds, batch_size=args.batch, shuffle=True, num_workers=0, drop_last=True)
    val_ld = DataLoader(val_ds, batch_size=args.batch, shuffle=False, num_workers=0)
    model = AnchorNet(ncls)

    if args.bench:
        x, y, t = next(iter(train_ld))
        opt = torch.optim.AdamW(model.parameters(), lr=args.lr)
        for i in range(3):
            t0 = time.time(); opt.zero_grad(); loss = F.binary_cross_entropy_with_logits(model(x), y); loss.backward(); opt.step()
            print(f"bench batch {i}: {time.time()-t0:.2f}s loss={loss.item():.3f}")
        return

    pos_weight = torch.tensor(4.0)
    opt = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-4)
    steps = len(train_ld) * args.epochs
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=1e-5)

    log_path = REPORTS / "training.log"
    best_f1 = -1.0
    history = []
    for ep in range(1, args.epochs + 1):
        model.train()
        t0 = time.time(); total_loss = 0.0; nb = 0
        for x, y, targets in train_ld:
            opt.zero_grad(set_to_none=True)
            logits_map = model.forward_map(x)
            logits = logits_map.amax(dim=(2, 3))
            loss_global = F.binary_cross_entropy_with_logits(logits, y, pos_weight=pos_weight)
            ce_terms = []
            for b in range(x.shape[0]):
                pos_cls = torch.nonzero(y[b] > 0, as_tuple=False).flatten()
                for c in pos_cls:
                    tgt = targets[b, c]
                    if tgt >= 0:
                        ce_terms.append(F.cross_entropy(logits_map[b, c].reshape(1, -1), tgt.reshape(1)))
            loss = loss_global + 0.5 * (torch.stack(ce_terms).mean() if ce_terms else 0.0)
            loss.backward()
            opt.step(); sched.step()
            total_loss += float(loss.detach()); nb += 1
        metrics, _, _ = evaluate(model, val_ld)
        metrics["epoch"] = ep; metrics["loss"] = total_loss / max(1, nb); metrics["sec"] = round(time.time() - t0, 1)
        history.append(metrics)
        line = (f"epoch {ep:02d} loss={metrics['loss']:.4f} f1={metrics['f1@0.5']:.4f} "
                f"mAP={metrics['mAP']:.4f} top1={metrics['top1_positive_recall']:.3f} "
                f"pos={metrics['mean_pos_prob']:.3f} neg={metrics['mean_neg_prob']:.3f} sec={metrics['sec']}")
        print(line, flush=True)
        with log_path.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
        if metrics["f1@0.5"] > best_f1:
            best_f1 = metrics["f1@0.5"]
            torch.save({"model": model.state_dict(), "num_classes": ncls,
                        "ids": meta["ids"], "names": meta["names"], "metrics": metrics},
                       MODELS / "screen_anchor_net_state.pt")
    metrics, probs, y = evaluate(model, val_ld)
    (REPORTS / "metrics.json").write_text(json.dumps({"final": metrics, "history": history}, ensure_ascii=False, indent=1), encoding="utf-8")



if __name__ == "__main__":
    main()