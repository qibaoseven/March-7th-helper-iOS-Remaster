#!/usr/bin/env python3
"""Export the trained PyTorch AnchorNet to Core ML (legacy neuralNetwork spec).

The PyTorch model is a simple stack of Conv2d(bias=False)+BatchNorm2d+ReLU,
followed by 1x1 conv and global max pool. We fuse BN into conv weights and build
the Core ML spec directly with NeuralNetworkBuilder (works on Linux; no JIT).
"""
from __future__ import annotations

import json, os, sys
from pathlib import Path

import numpy as np
import torch
from coremltools.models import datatypes
from coremltools.models.neural_network import NeuralNetworkBuilder
from coremltools.models import MLModel

ROOT = Path(__file__).resolve().parents[1]
OUT = Path(os.environ.get("AI_RUN_DIR", ROOT / "out"))
MODELS = OUT / "models"
MODELS.mkdir(parents=True, exist_ok=True)
W, H = 384, 216
NCLS = 57



def fuse_conv_bn(conv_w: torch.Tensor, conv_b, bn):
    w = conv_w.detach().float().numpy()
    if conv_b is not None:
        b = conv_b.detach().float().numpy()
    else:
        b = np.zeros(w.shape[0], np.float32)
    gamma = bn.weight.detach().float().numpy()
    beta = bn.bias.detach().float().numpy()
    mean = bn.running_mean.detach().float().numpy()
    var = bn.running_var.detach().float().numpy()
    eps = float(bn.eps)
    scale = gamma / np.sqrt(var + eps)
    fw = w * scale[:, None, None, None]
    fb = (b - mean) * scale + beta
    return fw.astype(np.float32), fb.astype(np.float32)


def main():
    ckpt_path = Path(sys.argv[1]) if len(sys.argv) > 1 else (MODELS / "screen_anchor_net_ft_state.pt")
    if not ckpt_path.exists():
        ckpt_path = MODELS / "screen_anchor_net_state.pt"
    print("checkpoint:", ckpt_path)
    ckpt = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    sd = ckpt["model"]
    # Each features[i] is a cbr Sequential: [0]=Conv2d, [1]=BatchNorm2d, [2]=ReLU
    convs = []
    for ci in range(5):
        conv_w = sd[f"features.{ci}.0.weight"]
        conv_b = sd.get(f"features.{ci}.0.bias")
        bn_g = sd[f"features.{ci}.1.weight"]
        bn_b = sd[f"features.{ci}.1.bias"]
        bn_m = sd[f"features.{ci}.1.running_mean"]
        bn_v = sd[f"features.{ci}.1.running_var"]
        scale = bn_g / torch.sqrt(bn_v + 1e-5)
        fw = conv_w * scale[:, None, None, None]
        fb = (conv_b if conv_b is not None else 0) - bn_m * scale + bn_b
        convs.append((fw.detach().float().numpy().astype(np.float32), fb.detach().float().numpy().astype(np.float32)))
    head_w = sd["head.weight"].detach().float().numpy().astype(np.float32)
    head_b = sd["head.bias"].detach().float().numpy().astype(np.float32)

    input_features = [("image", datatypes.Array(3, H, W))]
    output_features = [("scores", datatypes.Array(NCLS, 1, 1))]
    builder = NeuralNetworkBuilder(input_features, output_features)
    cur = "image"
    # (out_c, in_c, k, stride)
    specs = [(24, 3, 3, 2), (32, 24, 3, 2), (48, 32, 3, 2), (64, 48, 3, 1), (64, 64, 3, 1)]
    for i, ((out_c, in_c, k, stride), (fw, fb)) in enumerate(zip(specs, convs), 1):
        nxt = f"conv{i}"
        # CoreML legacy conv W layout: [kH, kW, C_in, C_out]
        Wcm = np.transpose(fw, (2, 3, 1, 0)).astype(np.float32)
        builder.add_convolution(
            name=nxt, kernel_channels=in_c, output_channels=out_c,
            height=k, width=k, stride_height=stride, stride_width=stride,
            border_mode="same", groups=1, W=Wcm, b=fb, has_bias=True,
            input_name=cur, output_name=nxt,
        )
        cur = nxt
        act = f"relu{i}"
        builder.add_activation(name=act, non_linearity="RELU", input_name=cur, output_name=act)
        cur = act
    # 1x1 head
    Wcm = np.transpose(head_w, (2, 3, 1, 0)).astype(np.float32)  # [1,1,64,57]
    builder.add_convolution(
        name="head", kernel_channels=64, output_channels=NCLS,
        height=1, width=1, stride_height=1, stride_width=1,
        border_mode="valid", groups=1, W=Wcm, b=head_b.astype(np.float32), has_bias=True,
        input_name=cur, output_name="logits_map",
    )
    builder.add_pooling(
        name="global_max", height=1, width=1, stride_height=1, stride_width=1,
        layer_type="MAX", padding_type="VALID", input_name="logits_map", output_name="scores",
        is_global=True,
    )
    model = MLModel(builder.spec)
    mlmodel = MODELS / "screen_anchor_net.mlmodel"
    model.save(str(mlmodel))
    print("saved", mlmodel, mlmodel.stat().st_size)
    try:
        mlpackage = MODELS / "screen_anchor_net.mlpackage"
        model.save(str(mlpackage))
        print("saved", mlpackage)
    except Exception as e:
        print("mlpackage save failed:", type(e).__name__, e)


if __name__ == "__main__":
    main()