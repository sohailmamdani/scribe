#!/bin/bash
# Rebuild the bundled offline Whisper engine. Requires Emscripten SDK 7.0.3
# (https://emscripten.org/docs/getting_started/downloads.html), CMake and git.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
command -v emcmake >/dev/null || { echo 'Activate Emscripten SDK 7.0.3 first.' >&2; exit 1; }
emcc --version | head -1 | rg -q '7\.0\.3' || { echo 'Expected Emscripten 7.0.3.' >&2; exit 1; }
work="$(mktemp -d "${TMPDIR:-/tmp}/scribe-whisper-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
revision=197887742188b0ca0368e350b6815e57a80e1375
git clone --no-checkout https://github.com/ggml-org/whisper.cpp.git "$work/whisper"
git -C "$work/whisper" checkout --detach "$revision"
cp "$root/scripts/whisper-web/bindings.cpp" "$work/whisper/examples/whisper.wasm/emscripten.cpp"
python3 - "$work/whisper" <<'PY'
from pathlib import Path
import sys
root=Path(sys.argv[1])
p=root/'CMakeLists.txt'
s=p.read_text()
for flag in ['set(CMAKE_C_FLAGS   "${CMAKE_C_FLAGS}   -pthread")', 'set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -pthread")']:
    assert flag in s
    s=s.replace(flag, '')
p.write_text(s)
p=root/'examples/whisper.wasm/CMakeLists.txt'
s=p.read_text().replace('-s USE_PTHREADS=1', '-s USE_PTHREADS=0').replace('-s PTHREAD_POOL_SIZE_STRICT=0', '').replace('INITIAL_MEMORY=512MB', 'INITIAL_MEMORY=128MB').replace("'HEAPU8'", "'HEAPU8', 'FS'")
p.write_text(s)
PY
emcmake cmake -S "$work/whisper" -B "$work/build" -DCMAKE_BUILD_TYPE=Release -DWHISPER_BUILD_TESTS=OFF -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF
cmake --build "$work/build" --target libmain -j 8
cp "$work/build/bin/libmain.js" "$root/ScribeKeyboard/WhisperWeb/whisper.js"
echo 'Updated ScribeKeyboard/WhisperWeb/whisper.js'
