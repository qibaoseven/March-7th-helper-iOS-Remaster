#!/usr/bin/env python3
"""Export AnchorNet to Apple Core AI (.aimodel) using coreai-torch."""
from __future__ import annotations

import json, os, shutil, sys
from pathlib import Path

import torch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from train import AnchorNet, W, H, MODELS, REPORTS


def main():
    ckpt_path = MODELS / "screen_anchor_net_ft_state.pt"
    if not ckpt_path.exists():
        ckpt_path = MODELS / "screen_anchor_net_state.pt"
    print("checkpoint:", ckpt_path, flush=True)
    ckpt = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    ncls = int(ckpt.get("num_classes", 57))
    model = AnchorNet(ncls)
    model.load_state_dict(ckpt["model"])
    model.eval()

    import coreai_torch
    from coreai_torch import TorchConverter
    print("coreai-torch", getattr(coreai_torch, "__version__", "?"), "torch", torch.__version__, flush=True)

    sample = torch.randn(1, 3, H, W, dtype=torch.float32)
    ep = torch.export.export(model, args=(sample,))
    ep = ep.run_decompositions(coreai_torch.get_decomp_table())
    prog = (
        TorchConverter()
        .add_exported_program(ep, input_names=["image"], output_names=["scores"])
        .to_coreai()
    )
    out = MODELS / "screen_anchor_net.aimodel"
    if out.exists():
        shutil.rmtree(out)
    prog.save_asset(out)
    files = sorted((p.relative_to(out).as_posix(), p.stat().st_size) for p in out.rglob("*") if p.is_file())
    print("saved Core AI asset:", out, files, flush=True)
    (REPORTS / "coreai_export.json").write_text(json.dumps({
        "checkpoint": str(ckpt_path),
        "asset": str(out),
        "files": files,
        "input": {"name": "image", "shape": [1, 3, H, W], "dtype": "float32"},
        "output": {"name": "scores", "shape": [1, ncls], "dtype": "float32"},
    }, ensure_ascii=False, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
