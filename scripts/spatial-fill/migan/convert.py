"""Converts the pretrained MI-GAN generator (Picsart AI Research, MIT) to Core ML for Spatial Fill's
"Generated" mode. Run by scripts/spatial-fill/migan/setup.sh, which fetches the code, the weights and the tools.

The Core ML model takes `tiles`, 1 x 4 x R x R: RGB in 0...1 and, as the fourth channel, the mask (1 = picture,
0 = to fill). It returns `filled`, 1 x 3 x R x R, RGB in 0...1. The generator's own input convention
([mask - 0.5, (rgb * 2 - 1) * mask]) is inside the model.

  convert.py <MI-GAN checkout> <weights.pt> <resolution> <out.mlpackage> [tiles per run, default 1]
"""
import sys
import torch
import coremltools as ct

repo, weights, resolution, out = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
batch = int(sys.argv[5]) if len(sys.argv) > 5 else 1
sys.path.insert(0, repo)
from lib.model_zoo.migan_inference import Generator  # noqa: E402


class Tiles(torch.nn.Module):
    def __init__(self, generator):
        super().__init__()
        self.generator = generator

    def forward(self, tiles):
        rgb, mask = tiles[:, :3], tiles[:, 3:4]
        y = self.generator(torch.cat([mask - 0.5, (rgb * 2 - 1) * mask], dim=1))
        return (y * 0.5 + 0.5).clamp(0, 1)


g = Generator(resolution=resolution)
g.load_state_dict(torch.load(weights, map_location="cpu", weights_only=True))
model = Tiles(g).eval()
example = torch.rand(batch, 4, resolution, resolution)
example[:, 3:4] = (example[:, 3:4] > 0.5).float()
with torch.no_grad():
    traced = torch.jit.trace(model, example)
    reference = traced(example).numpy()
ml = ct.convert(traced, inputs=[ct.TensorType(name="tiles", shape=example.shape)],
                outputs=[ct.TensorType(name="filled")], minimum_deployment_target=ct.target.macOS15,
                compute_precision=ct.precision.FLOAT16)
ml.author = "Picsart AI Research (MI-GAN, MIT licence); converted for iGreenLight"
ml.license = "MIT"
ml.short_description = f"MI-GAN {resolution} (Places2) inpainting generator"
ml.save(out)
got = ml.predict({"tiles": example.numpy()})["filled"]
print(f"saved {out}; largest difference from PyTorch {abs(got - reference).max():.4f}")
