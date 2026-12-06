"""The edge model: the photo and the platform's rough subject matte in, the matte refined out.

A small encoder-decoder. The encoder brings the picture down to 1/32 of its size in stages of
inverted residual blocks (a pointwise widening, a depthwise 3x3, a pointwise narrowing); the
decoder brings it back up a stage at a time, joining each stage of the encoder at its size, and a
last stage at the picture's full size looks again at the photo and the rough matte there, so fine
strands keep their width. Only convolutions, batch norm, ReLU, bilinear scaling and
concatenation, so it runs on the Neural Engine.

Takes RGB 0..1 (N, 3, H, W) and the rough matte 0..1 (N, 1, H, W), H and W multiples of 32;
gives the matte 0..1 (N, 1, H, W).
"""

import torch
import torch.nn as nn
import torch.nn.functional as F


def conv(inputs, outputs, kernel=3, stride=1, groups=1):
    return nn.Sequential(
        nn.Conv2d(inputs, outputs, kernel, stride, kernel // 2, groups=groups, bias=False),
        nn.BatchNorm2d(outputs),
        nn.ReLU(inplace=True),
    )


class Block(nn.Module):
    def __init__(self, inputs, outputs, stride=1, widen=4):
        super().__init__()
        wide = inputs * widen
        self.body = nn.Sequential(
            conv(inputs, wide, 1),
            conv(wide, wide, 3, stride, wide),
            nn.Conv2d(wide, outputs, 1, bias=False),
            nn.BatchNorm2d(outputs),
        )
        self.add = stride == 1 and inputs == outputs

    def forward(self, x):
        y = self.body(x)
        return x + y if self.add else y


def stage(inputs, outputs, blocks):
    return nn.Sequential(Block(inputs, outputs, 2), *[Block(outputs, outputs) for _ in range(blocks - 1)])


class EdgeModel(nn.Module):
    WIDTHS = (16, 24, 32, 64, 96)

    def __init__(self):
        super().__init__()
        w = self.WIDTHS
        self.stem = conv(4, w[0], 3, 2)
        self.down = nn.ModuleList([stage(w[0], w[1], 2), stage(w[1], w[2], 3), stage(w[2], w[3], 3), stage(w[3], w[4], 3)])
        self.up = nn.ModuleList([conv(w[4] + w[3], w[3]), conv(w[3] + w[2], w[2]), conv(w[2] + w[1], w[1]), conv(w[1] + w[0], w[0])])
        self.full = nn.Sequential(conv(4 + w[0], 16), conv(16, 16))
        self.out = nn.Conv2d(16, 1, 1)

    def forward(self, rgb, rough):
        x = torch.cat([rgb - 0.5, rough - 0.5], 1)
        skips = [self.stem(x)]
        for down in self.down:
            skips.append(down(skips[-1]))
        y = skips.pop()
        for up in self.up:
            skip = skips.pop()
            y = up(torch.cat([F.interpolate(y, size=skip.shape[2:], mode="bilinear", align_corners=False), skip], 1))
        y = F.interpolate(y, size=x.shape[2:], mode="bilinear", align_corners=False)
        y = self.full(torch.cat([y, x], 1))
        return torch.sigmoid(self.out(y))


if __name__ == "__main__":
    m = EdgeModel()
    print(sum(p.numel() for p in m.parameters()), "parameters")
    print(m(torch.rand(1, 3, 512, 384), torch.rand(1, 1, 512, 384)).shape)
