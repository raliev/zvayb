"""Swipe encoder: trajectory -> per-frame letter log-probabilities (CTC).
Dilated 1-D convolutions for local shape, a small bidirectional transformer
for the whole gesture. ~2M parameters."""
from dataclasses import dataclass, asdict
import torch
import torch.nn as nn
import torch.nn.functional as F
from common import CENTERS, KEY_ORDER, OUTPUTS, MAX_FRAMES


@dataclass
class Config:
    channels: int = 192
    conv_layers: int = 6
    attn_layers: int = 2
    heads: int = 4

    def to_dict(self): return asdict(self)


class ConvBlock(nn.Module):
    def __init__(self, ch, dilation):
        super().__init__()
        self.norm = nn.LayerNorm(ch)
        self.conv = nn.Conv1d(ch, ch, 5, padding=2 * dilation, dilation=dilation)
        self.mix = nn.Linear(ch, ch)

    def forward(self, x):                       # [B, T, C]
        h = self.conv(self.norm(x).transpose(1, 2)).transpose(1, 2)
        return x + self.mix(F.gelu(h))


class AttnBlock(nn.Module):
    def __init__(self, ch, heads):
        super().__init__()
        self.ln1 = nn.LayerNorm(ch)
        self.qkv = nn.Linear(ch, 3 * ch)
        self.proj = nn.Linear(ch, ch)
        self.ln2 = nn.LayerNorm(ch)
        self.ff = nn.Sequential(nn.Linear(ch, 4 * ch), nn.GELU(), nn.Linear(4 * ch, ch))
        self.heads = heads

    def forward(self, x):
        B, T, C = x.shape
        q, k, v = self.qkv(self.ln1(x)).split(C, dim=2)
        q, k, v = (t.view(B, T, self.heads, -1).transpose(1, 2) for t in (q, k, v))
        att = ((q @ k.transpose(-2, -1)) * (q.size(-1) ** -0.5)).softmax(-1)   # explicit: converts to Core ML
        y = (att @ v).transpose(1, 2).reshape(B, T, C)
        x = x + self.proj(y)
        return x + self.ff(self.ln2(x))


class SwipeEncoder(nn.Module):
    def __init__(self, c: Config):
        super().__init__()
        self.config = c
        self.register_buffer("keys", torch.tensor([CENTERS[k] for k in KEY_ORDER], dtype=torch.float32))
        in_dim = 4 + len(KEY_ORDER)
        self.inp = nn.Linear(in_dim, c.channels)
        self.pos = nn.Parameter(torch.zeros(MAX_FRAMES, c.channels))
        dil = [1, 2, 4, 1, 2, 4, 8, 1][:c.conv_layers]
        self.convs = nn.ModuleList(ConvBlock(c.channels, d) for d in dil)
        self.attn = nn.ModuleList(AttnBlock(c.channels, c.heads) for _ in range(c.attn_layers))
        self.norm = nn.LayerNorm(c.channels)
        self.out = nn.Linear(c.channels, OUTPUTS)

    def features(self, p):                       # p: [B, T, 2] layout units
        d = torch.cat([torch.zeros_like(p[:, :1]), p[:, 1:] - p[:, :-1]], 1) * 5.0
        dist2 = ((p[:, :, None, :] - self.keys[None, None]) ** 2).sum(-1)
        prox = torch.exp(-dist2 / (2 * 0.5 ** 2))
        pos = torch.stack([p[..., 0] / 11.0, p[..., 1] / 6.0], -1)
        return torch.cat([pos, d, prox], -1)

    def forward(self, points):
        x = self.inp(self.features(points)) + self.pos[: points.size(1)]
        for b in self.convs:
            x = b(x)
        for b in self.attn:
            x = b(x)
        return F.log_softmax(self.out(self.norm(x)).float(), -1)   # [B, T, OUTPUTS]
