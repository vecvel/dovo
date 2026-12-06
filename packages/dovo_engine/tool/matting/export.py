"""Turns trained edge model weights into a Core ML model for the app.

Inputs: "image", the picture (RGB), and "rough", the platform's subject matte (8-bit gray), both
SIZE x SIZE: the app lays the picture, scaled to fit, on the top left and fills the rest from the
picture's edge. Output: "matte", 8-bit gray, the same size. Weights in 16 bits.

Usage: python export.py <weights.pt> <out.mlpackage>
"""

import sys

import coremltools as ct
import torch

from model import EdgeModel

SIZE = 1024


class ForCoreML(torch.nn.Module):
    """Takes and gives 0..255, as Core ML's image inputs and outputs are."""

    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, image, rough):
        return self.model(image / 255, rough / 255) * 255


def main():
    model = EdgeModel().eval()
    model.load_state_dict(torch.load(sys.argv[1], map_location="cpu"))
    example = (torch.rand(1, 3, SIZE, SIZE) * 255, torch.rand(1, 1, SIZE, SIZE) * 255)
    traced = torch.jit.trace(ForCoreML(model).eval(), example)
    converted = ct.convert(
        traced,
        inputs=[
            ct.ImageType(name="image", shape=(1, 3, SIZE, SIZE), color_layout=ct.colorlayout.RGB),
            ct.ImageType(name="rough", shape=(1, 1, SIZE, SIZE), color_layout=ct.colorlayout.GRAYSCALE),
        ],
        outputs=[ct.ImageType(name="matte", color_layout=ct.colorlayout.GRAYSCALE)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    converted.short_description = "Refines a picture's subject matte at its edge."
    converted.save(sys.argv[2])


if __name__ == "__main__":
    main()
