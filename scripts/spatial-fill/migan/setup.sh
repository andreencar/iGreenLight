#!/bin/sh
# Makes Models/MIGAN256.mlmodelc, the network of Spatial Fill's "Generated bars" mode (docs/SPATIAL_FILL.md), and
# build/migan/MIGAN512.mlmodelc, which only the harness compares. Neither is in the repository.
#
# Downloads, all into build/migan/: the MI-GAN code (github.com/Picsart-AI-Research/MI-GAN, MIT), the pretrained
# weights from the Google Drive folder its README links (MIT, 25 MB and 30 MB), and torch, coremltools, numpy and
# gdown from PyPI into a virtual environment. Needs Python 3.11 (coremltools has no wheels for newer ones yet).
set -e
root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$root/build/migan"
python="${PYTHON:-python3.11}"
mkdir -p "$work/weights" "$root/Models"
cd "$work"
[ -d MI-GAN ] || git clone --depth 1 https://github.com/Picsart-AI-Research/MI-GAN.git
[ -d venv ] || "$python" -m venv venv
./venv/bin/pip install -q torch coremltools numpy gdown
./venv/bin/python - <<'PY'
import os, gdown
for f in gdown.download_folder(id="1xNtvN2lto0p5yFKOEEg9RioMjGrYM74w", output="weights", skip_download=True, quiet=True):
    name = os.path.basename(f.path)
    if name in ("migan_256_places2.pt", "migan_512_places2.pt") and not os.path.exists(os.path.join("weights", name)):
        gdown.download(id=f.id, output=os.path.join("weights", name), quiet=True)
PY
# The files this was written against.
shasum -a 256 -c <<'SUMS'
8b82b2e82fc8e5a2e1f06827594aac1a5d66a9ca41e24199ddd969847788097f  weights/migan_256_places2.pt
1d6087eee0aac8923ad2606be5d8caeb4824d3e4de331995e420c74e124a466a  weights/migan_512_places2.pt
SUMS
for r in 256 512; do
    ./venv/bin/python "$root/scripts/spatial-fill/migan/convert.py" MI-GAN "weights/migan_${r}_places2.pt" "$r" "MIGAN$r.mlpackage" 2>/dev/null | tail -1
done
xcrun coremlcompiler compile MIGAN256.mlpackage "$root/Models" >/dev/null
xcrun coremlcompiler compile MIGAN512.mlpackage "$work" >/dev/null
cp -R "$work/MIGAN512.mlmodelc" "$root/Models/"   # the app's "finer" mode
echo "Models/MIGAN256.mlmodelc is ready: build the app (xcodegen generate first if Models/ is new)."
