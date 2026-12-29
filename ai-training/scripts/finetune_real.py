#!/usr/bin/env python3
"""Domain-adaptation: mix the real cloud title frame and real battle hard negatives.

The title frame is an in-sample sanity anchor, not a held-out benchmark.
Upstream battle fixtures are all-zero negatives because none of the 59 Chinese
cloud-game anchors are expected to be present in them.
"""
from __future__ import annotations

import json, os, random, sys
from pathlib import Path
import cv2, numpy as np, torch
import torch.nn.functional as F
from torch.utils.data import Dataset, ConcatDataset, DataLoader

sys.path.insert(0, str(Path(__file__).resolve().parent))
from train import AnchorNet, FrameDataset, evaluate, W, H, MODELS, DATA, REPORTS, ROOT

torch.set_num_threads(int(os.environ.get("AI_THREADS", "4")))
random.seed(7); np.random.seed(7); torch.manual_seed(7)
meta = json.loads((DATA / "meta.json").read_text(encoding="utf-8"))
ids, ncls = meta["ids"], meta["num_classes"]
click_idx = ids.index("click_enter")
real_path = ROOT / "real_samples" / "cloud" / "click_enter_title.jpg"
real = cv2.cvtColor(cv2.imread(str(real_path)), cv2.COLOR_BGR2RGB)
real = cv2.resize(real, (W, H), interpolation=cv2.INTER_AREA)
realt = np.zeros(ncls, np.float32); realt[click_idx] = 1.0
GW = W // 8
target_cell = 25 * GW + 24

neg_paths = sorted((ROOT / "real_samples" / "upstream_battle").glob("*.png"))
neg_imgs = []
for p in neg_paths:
    im = cv2.imread(str(p), cv2.IMREAD_COLOR)
    if im is not None and im.shape[1] >= 1000 and im.shape[0] >= 500:
        neg_imgs.append(cv2.cvtColor(im, cv2.COLOR_BGR2RGB))
print("negative real frames:", len(neg_imgs))


def aug_frame(im, rng):
    im = im.copy()
    h, w = im.shape[:2]
    if rng.random() < 0.7:
        dx, dy = rng.randint(-8, 8), rng.randint(-6, 6)
        M = np.float32([[1, 0, dx], [0, 1, dy]])
        im = cv2.warpAffine(im, M, (w, h), borderMode=cv2.BORDER_REFLECT)
    a = rng.uniform(0.82, 1.18); b = rng.uniform(-16, 16)
    im = np.clip(im.astype(np.float32) * a + b, 0, 255).astype(np.uint8)
    if rng.random() < 0.7:
        ok, enc = cv2.imencode(".jpg", cv2.cvtColor(im, cv2.COLOR_RGB2BGR), [cv2.IMWRITE_JPEG_QUALITY, rng.randint(35, 92)])
        im = cv2.cvtColor(cv2.imdecode(enc, cv2.IMREAD_COLOR), cv2.COLOR_BGR2RGB)
    if rng.random() < 0.45:
        im = cv2.GaussianBlur(im, (3, 3), rng.uniform(0.2, 0.6))
    noise = np.random.default_rng(rng.randrange(1 << 30)).normal(0, rng.uniform(1, 6), im.shape).astype(np.float32)
    im = np.clip(im.astype(np.float32) + noise, 0, 255).astype(np.uint8)
    x = torch.from_numpy(im).permute(2, 0, 1).float() / 255.0
    return (x - 0.5) / 0.5


class RealAug(Dataset):
    def __len__(self): return 160
    def __getitem__(self, i):
        rng = random.Random(1000 + i)
        x = aug_frame(real, rng)
        tv = torch.full((ncls,), -1, dtype=torch.long); tv[click_idx] = target_cell
        return x, torch.from_numpy(realt.copy()), tv


class RealNegAug(Dataset):
    def __len__(self): return 160
    def __getitem__(self, i):
        rng = random.Random(2000 + i)
        if not neg_imgs:
            im = np.zeros((H, W, 3), np.uint8)
        else:
            src = cv2.resize(neg_imgs[i % len(neg_imgs)], (W, H), interpolation=cv2.INTER_AREA)
            im = src
        x = aug_frame(im, rng)
        return x, torch.zeros(ncls, dtype=torch.float32), torch.full((ncls,), -1, dtype=torch.long)


def real_score(model):
    model.eval()
    im = real.copy()
    x = torch.from_numpy(im).permute(2, 0, 1).float() / 255.0
    x = ((x - 0.5) / 0.5)[None]
    with torch.no_grad():
        p = torch.sigmoid(model(x))[0].numpy()
    order = np.argsort(-p)
    return float(p[click_idx]), int(np.where(order == click_idx)[0][0]) + 1, [(ids[i], float(p[i])) for i in order[:5]]


def neg_score(model):
    if not neg_imgs:
        return 0.0
    model.eval()
    vals = []
    with torch.no_grad():
        for im in neg_imgs:
            im2 = cv2.resize(im, (W, H), interpolation=cv2.INTER_AREA)
            x = torch.from_numpy(im2).permute(2, 0, 1).float() / 255.0
            x = ((x - 0.5) / 0.5)[None]
            vals.append(float(torch.sigmoid(model(x))[0].max()))
    return float(np.mean(vals))


def main():
    ckpt = torch.load(MODELS / "screen_anchor_net_state.pt", map_location="cpu", weights_only=False)
    model = AnchorNet(ncls); model.load_state_dict(ckpt["model"])
    base_val = FrameDataset("val", False)
    base_train = FrameDataset("train", True)
    ds = ConcatDataset([base_train, RealAug(), RealNegAug()])
    ld = DataLoader(ds, batch_size=16, shuffle=True, drop_last=True)
    vld = DataLoader(base_val, batch_size=16, shuffle=False)
    print("before real:", real_score(model), "neg_max:", neg_score(model), flush=True)
    opt = torch.optim.AdamW(model.parameters(), lr=6e-4, weight_decay=1e-4)
    best = None
    for ep in range(1, int(os.environ.get("AI_FT_EPOCHS", "4")) + 1):
        model.train(); tot = 0; n = 0
        for x, y, t in ld:
            opt.zero_grad(set_to_none=True)
            lm = model.forward_map(x); lg = lm.amax(dim=(2, 3))
            loss = F.binary_cross_entropy_with_logits(lg, y, pos_weight=torch.tensor(4.0))
            terms = []
            for b in range(x.shape[0]):
                for c in torch.nonzero(y[b] > 0, as_tuple=False).flatten():
                    v = t[b, c]
                    if v >= 0:
                        terms.append(F.cross_entropy(lm[b, c].reshape(1, -1), v.reshape(1)))
            if terms:
                loss = loss + 0.5 * torch.stack(terms).mean()
            loss.backward(); opt.step(); tot += float(loss.detach()); n += 1
        met, _, _ = evaluate(model, vld)
        rs = real_score(model); ns = neg_score(model)
        score = met["mAP"] + 0.25 * rs[0] - 0.15 * ns
        print(f"ep{ep} loss={tot/n:.4f} val_mAP={met['mAP']:.4f} val_f1={met['f1@0.5']:.4f} real_click={rs[0]:.4f} rank={rs[1]} neg_max={ns:.3f} score={score:.4f}", flush=True)
        if best is None or score > best[0]:
            best = (score, met, rs, ns, {k: v.cpu() for k, v in model.state_dict().items()})
    if best:
        torch.save({"model": best[4], "num_classes": ncls, "ids": ids, "names": meta["names"],
                    "metrics": best[1], "real_click_score": best[2][0], "real_click_rank": best[2][1],
                    "real_neg_max": best[3]},
                   MODELS / "screen_anchor_net_ft_state.pt")
        print("saved finetuned checkpoint. best val_mAP", best[1]["mAP"], "real_click", best[2][0], "neg_max", best[3])


if __name__ == "__main__":
    main()
