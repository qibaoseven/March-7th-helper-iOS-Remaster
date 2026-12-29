#!/usr/bin/env python3
"""Generate synthetic + realistic 16:9 frames from the 59 screen anchors.

Bootstrap dataset: anchor crops come from March7thAssistant screen templates;
backgrounds are procedural sci-fi UI or real battle frames from upstream test
fixtures. Real battle frames are also added as all-zero hard negatives.
"""
from __future__ import annotations

import json
import os
import random
from pathlib import Path

import cv2
import numpy as np
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
M7A = Path(os.environ.get("M7A_ROOT", ROOT / ".m7a"))
OUT = Path(os.environ.get("AI_DATA_DIR", Path(os.environ.get("AI_RUN_DIR", ROOT / "out")) / "data"))
SCREENS_JSON = M7A / "assets/config/screens.json"
W, H = 1024, 576
SAVE_W, SAVE_H = 512, 288
TRAIN_N = int(os.environ.get("AI_TRAIN_N", "1800"))
VAL_N = int(os.environ.get("AI_VAL_N", "240"))
SEED = 20261228


def load_classes():
    data = json.loads(SCREENS_JSON.read_text(encoding="utf-8"))
    ids, names, variants = [], [], []
    for entry in data:
        ids.append(entry["id"])
        names.append(entry["name"])
        paths = entry["image_path"] if isinstance(entry["image_path"], list) else [entry["image_path"]]
        imgs = []
        for p in paths:
            p = p[2:] if p.startswith("./") else p
            img = cv2.imread(str(M7A / p), cv2.IMREAD_COLOR)
            if img is None:
                raise RuntimeError(f"missing template: {p}")
            imgs.append(img)
        variants.append(imgs)
    return ids, names, variants


def load_real_backgrounds():
    frames = []
    d = ROOT / "real_samples" / "upstream_battle"
    if d.is_dir():
        for p in sorted(d.iterdir()):
            if p.suffix.lower() not in (".png", ".jpg", ".jpeg"):
                continue
            im = cv2.imread(str(p), cv2.IMREAD_COLOR)
            if im is not None and im.shape[1] >= 1000 and im.shape[0] >= 500:
                frames.append(im)
    print(f"real background frames: {len(frames)}")
    return frames


def real_background(rng: random.Random, frames) -> np.ndarray:
    im = rng.choice(frames)
    h, w = im.shape[:2]
    th = int(w * 9 / 16)
    if th <= h:
        y0 = rng.randint(0, h - th)
        crop = im[y0:y0 + th, :]
    else:
        tw = int(h * 16 / 9)
        x0 = rng.randint(0, max(0, w - tw))
        crop = im[:, x0:x0 + tw]
    crop = cv2.resize(crop, (W, H), interpolation=cv2.INTER_AREA)
    # mild exposure/compression randomization
    a = rng.uniform(0.86, 1.14)
    b = rng.uniform(-14, 14)
    crop = np.clip(crop.astype(np.float32) * a + b, 0, 255).astype(np.uint8)
    if rng.random() < 0.25:
        crop = cv2.GaussianBlur(crop, (3, 3), rng.uniform(0.2, 0.6))
    return crop


def random_background(rng: random.Random) -> np.ndarray:
    y = np.linspace(0, 1, H, dtype=np.float32)[:, None]
    x = np.linspace(0, 1, W, dtype=np.float32)[None, :]
    palette = [
        ((12, 18, 42), (55, 38, 95)), ((8, 28, 38), (20, 70, 95)),
        ((25, 22, 28), (80, 55, 70)), ((18, 20, 55), (75, 55, 130)),
        ((10, 35, 30), (40, 85, 80)), ((35, 25, 18), (105, 70, 40)),
        ((62, 66, 78), (16, 18, 24)), ((110, 120, 140), (35, 42, 58)),
    ]
    c0, c1 = rng.choice(palette)
    t = (x * rng.uniform(0.15, 0.85) + y * rng.uniform(0.15, 0.85))
    t = np.clip(t + 0.08 * np.sin(x * rng.uniform(3, 12) + rng.random() * 6), 0, 1)[..., None]
    img = (np.array(c0, np.float32) * (1 - t) + np.array(c1, np.float32) * t).astype(np.float32)
    overlay = Image.fromarray(np.clip(img, 0, 255).astype(np.uint8))
    d = ImageDraw.Draw(overlay, "RGBA")
    for _ in range(rng.randint(4, 12)):
        kind = rng.random()
        col = rng.choice([(255, 255, 255), (20, 20, 35), (90, 140, 220), (180, 120, 240), (220, 180, 90)])
        alpha = rng.randint(18, 85)
        if kind < 0.55:
            x0, y0 = rng.randint(-100, W), rng.randint(-60, H)
            rw, rh = rng.randint(40, 520), rng.randint(12, 220)
            if rng.random() < 0.35:
                d.rounded_rectangle((x0, y0, x0 + rw, y0 + rh), radius=rng.randint(3, 30), fill=col + (alpha,))
            else:
                d.rectangle((x0, y0, x0 + rw, y0 + rh), fill=col + (alpha,))
        elif kind < 0.8:
            cx, cy = rng.randint(0, W), rng.randint(0, H)
            rx, ry = rng.randint(20, 260), rng.randint(20, 200)
            d.ellipse((cx - rx, cy - ry, cx + rx, cy + ry), fill=col + (alpha,))
        else:
            x0, y0 = rng.randint(0, W), rng.randint(0, H)
            d.line((x0, y0, rng.randint(0, W), rng.randint(0, H)), fill=col + (alpha,), width=rng.randint(1, 5))
    img = np.asarray(overlay, dtype=np.float32)
    for _ in range(rng.randint(6, 30)):
        x0, y0 = rng.randint(0, W - 30), rng.randint(0, H - 12)
        rw, rh = rng.randint(12, 150), rng.randint(2, 12)
        col = np.array([rng.randint(100, 250)] * 3, np.float32)
        a = rng.uniform(0.15, 0.55)
        img[y0:y0 + rh, x0:x0 + rw] = img[y0:y0 + rh, x0:x0 + rw] * (1 - a) + col * a
    img += np.random.default_rng(rng.randrange(1 << 30)).normal(0, rng.uniform(2, 9), img.shape).astype(np.float32)
    img = np.clip(img, 0, 255).astype(np.uint8)
    if rng.random() < 0.45:
        img = cv2.GaussianBlur(img, (rng.choice([3, 5]),) * 2, rng.uniform(0.3, 1.2))
    return img


def smooth_mask(h: int, w: int) -> np.ndarray:
    m = np.ones((h, w), np.float32)
    b = max(1, min(4, h // 6, w // 6))
    ramp = np.linspace(0.2, 1.0, b, dtype=np.float32)
    m[:b, :] *= ramp[:, None]
    m[-b:, :] *= ramp[::-1, None]
    m[:, :b] *= ramp[None, :]
    m[:, -b:] *= ramp[None, ::-1]
    return m


def paste_anchor(frame: np.ndarray, tpl: np.ndarray, rng: random.Random):
    fh, fw = frame.shape[:2]
    th, tw = tpl.shape[:2]
    base = fw / 1600.0
    scale = base * rng.uniform(0.88, 1.16)
    nw, nh = max(3, int(round(tw * scale))), max(3, int(round(th * scale)))
    anchor = cv2.resize(tpl, (nw, nh), interpolation=cv2.INTER_AREA if scale < 1 else cv2.INTER_LINEAR)
    a = rng.uniform(0.82, 1.18)
    b = rng.uniform(-18, 18)
    anchor = np.clip(anchor.astype(np.float32) * a + b, 0, 255).astype(np.uint8)
    if rng.random() < 0.35:
        anchor = cv2.GaussianBlur(anchor, (3, 3), rng.uniform(0.2, 0.7))
    margin_x = int(nw * 0.08)
    margin_y = int(nh * 0.08)
    x0 = rng.randint(-margin_x, max(-margin_x, fw - nw + margin_x))
    y0 = rng.randint(-margin_y, max(-margin_y, fh - nh + margin_y))
    fx0, fy0 = max(0, x0), max(0, y0)
    fx1, fy1 = min(fw, x0 + nw), min(fh, y0 + nh)
    if fx1 - fx0 < 2 or fy1 - fy0 < 2:
        return None
    ax0, ay0 = fx0 - x0, fy0 - y0
    ax1, ay1 = ax0 + (fx1 - fx0), ay0 + (fy1 - fy0)
    part = anchor[ay0:ay1, ax0:ax1]
    alpha = smooth_mask(part.shape[0], part.shape[1])
    if rng.random() < 0.25:
        alpha = alpha.copy()
        ow = rng.randint(1, max(2, part.shape[1] // 2))
        ox = rng.randint(0, max(0, part.shape[1] - ow))
        alpha[:, ox:ox + ow] *= rng.uniform(0.05, 0.45)
    alpha = alpha[..., None]
    roi = frame[fy0:fy1, fx0:fx1].astype(np.float32)
    frame[fy0:fy1, fx0:fx1] = np.clip(roi * (1 - alpha) + part.astype(np.float32) * alpha, 0, 255).astype(np.uint8)
    return [int(fx0), int(fy0), int(fx1), int(fy1)]


def make_sample(variants, rng: random.Random, real_frames, *, hard_negative=False):
    if hard_negative and real_frames:
        frame = real_background(rng, real_frames)
        labels = [0] * len(variants)
        boxes = []
        ok, enc = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, rng.randint(55, 88)])
        frame = cv2.imdecode(enc, cv2.IMREAD_COLOR) if ok else frame
        return cv2.resize(frame, (SAVE_W, SAVE_H), interpolation=cv2.INTER_AREA), labels, boxes
    use_real = bool(real_frames) and rng.random() < 0.32
    frame = real_background(rng, real_frames) if use_real else random_background(rng)
    n_anchor = 0 if rng.random() < 0.06 else rng.randint(1, 5)
    chosen = rng.sample(range(len(variants)), n_anchor)
    labels = [0] * len(variants)
    boxes = []
    for ci in chosen:
        tpl = rng.choice(variants[ci])
        box = paste_anchor(frame, tpl, rng)
        if box is not None:
            labels[ci] = 1
            boxes.append({"class": ci, "box": box})
    q = rng.randint(35, 88)
    ok, enc = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, q])
    frame = cv2.imdecode(enc, cv2.IMREAD_COLOR) if ok else frame
    if rng.random() < 0.25:
        frame = cv2.GaussianBlur(frame, (3, 3), rng.uniform(0.2, 0.6))
    small = cv2.resize(frame, (SAVE_W, SAVE_H), interpolation=cv2.INTER_AREA)
    return small, labels, boxes


def main():
    rng = random.Random(SEED)
    np.random.seed(SEED)
    ids, names, variants = load_classes()
    real_frames = load_real_backgrounds()
    meta = {
        "ids": ids, "names": names, "num_classes": len(ids),
        "template_shapes": [[[int(v.shape[1]), int(v.shape[0])] for v in vs] for vs in variants],
        "train_n": TRAIN_N, "val_n": VAL_N, "save_size": [SAVE_W, SAVE_H],
        "generation_size": [W, H], "seed": SEED, "real_background_frames": len(real_frames),
    }
    for split, n in (("train", TRAIN_N), ("val", VAL_N)):
        d = OUT / split
        (d / "images").mkdir(parents=True, exist_ok=True)
        labels = []
        previews = []
        hard_n = min(30 if split == "train" else 20, n // 5)
        for i in range(n):
            img, lab, boxes = make_sample(variants, rng, real_frames, hard_negative=(i < hard_n))
            fn = f"{split}_{i:05d}.jpg"
            cv2.imwrite(str(d / "images" / fn), img, [cv2.IMWRITE_JPEG_QUALITY, 92])
            labels.append({"file": fn, "labels": lab, "boxes": boxes, "hard_negative": i < hard_n})
            if i < 8:
                previews.append((img, boxes))
        (d / "labels.json").write_text(json.dumps(labels, ensure_ascii=False), encoding="utf-8")
        if previews:
            tiles = []
            for img, boxes in previews:
                vis = cv2.resize(img, (512, 288)).copy()
                for b in boxes:
                    x0, y0, x1, y1 = [int(v * 0.5) for v in b["box"]]
                    cv2.rectangle(vis, (x0, y0), (x1, y1), (0, 255, 80), 2)
                    cv2.putText(vis, ids[b["class"]], (x0, max(12, y0 - 4)), cv2.FONT_HERSHEY_SIMPLEX, 0.42, (0, 255, 80), 1, cv2.LINE_AA)
                tiles.append(vis)
            rows = [np.hstack(tiles[r * 2:(r + 1) * 2]) for r in range(4)]
            cv2.imwrite(str(OUT / f"preview_{split}.jpg"), np.vstack(rows), [cv2.IMWRITE_JPEG_QUALITY, 88])
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "meta.json").write_text(json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")
    print(f"generated train={TRAIN_N} val={VAL_N} classes={len(ids)} -> {OUT}")


if __name__ == "__main__":
    main()
