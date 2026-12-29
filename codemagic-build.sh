#!/usr/bin/env bash
# Codemagic wrapper around the upstream v1.1.0 macos-lab workflow.
# Only the CI orchestration differs. All build inputs are pinned.
set -euo pipefail
umask 077
: "${CM_BUILD_DIR:?Missing Codemagic workspace}"
: "${UNIXNU_LAB_PASSWORD:?Configure secret UNIXNU_LAB_PASSWORD}"
: "${UNIXNU_UNIQUE_CHIP_ID:?Configure secret UNIXNU_UNIQUE_CHIP_ID}"
[[ "$UNIXNU_UNIQUE_CHIP_ID" =~ ^[0-9a-fA-F]{8}$ ]] || { echo 'Invalid chip ID format'; exit 1; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo 'ARM64 macOS required'; exit 1; }
sudo -n true
export HOMEBREW_NO_AUTO_UPDATE=1
export UNIXNU_IPSW_JOBS=16
export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
if [[ ! -d "$DEVELOPER_DIR" ]]; then
  export DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer
fi
[[ -d "$DEVELOPER_DIR" ]] || { echo 'Exact Xcode 26.6 unavailable'; exit 1; }
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
cd "$CM_BUILD_DIR"
df -h .
free_kb="$(df -Pk . | awk 'NR==2 {print $4}')"
[[ "$free_kb" -ge 104857600 ]] || { echo 'Less than 100 GiB free; stopping before large downloads'; exit 1; }
workspace="$CM_BUILD_DIR/codemagic-work"
mkdir "$workspace"
cd "$workspace"
checkout() {
  local repo="$1" sha="$2" dest="$3" recursive="$4"
  git init -q "$dest"
  git -C "$dest" remote add origin "https://github.com/$repo.git"
  git -C "$dest" fetch --depth=1 origin "$sha"
  git -C "$dest" checkout --detach FETCH_HEAD
  [[ "$(git -C "$dest" rev-parse HEAD)" == "$sha" ]]
  if [[ "$recursive" == yes ]]; then
    git -C "$dest" submodule update --init --recursive --depth=1
  fi
}
checkout UniXNU/UniXNU-sheng f9d82c2b3be6e389939aa3fb9094ac328827cbf7 device yes
checkout UniXNU/UniXNU 45d3308c932cc32ee3b604900ed4e347a4ba59d1 UniXNU yes
checkout UniXNU/NativeMetal 19d7e705ad716b3659908a7bc2eb7536de0b65e0 NativeMetal no
checkout UniXNU/uefi-sheng f8cd5789f33614fabee0901fbb512b050efbaa58 uefi-sheng no

# Match upstream toolchain; keep Homebrew LLVM off PATH for XNU compilation.
brew install --formula python@3.14 dtc llvm lld cmake mtools ninja bison pkgconf unifdef openssl@3 zstd glslang
# The exact ARM64 extras asset used by blacktop/tap/Formula/ipsw.rb (v3.1.764).
# Install it directly to avoid Codemagic's older Homebrew parsing the tap's cask.
ipsw_archive="$workspace/ipsw_3.1.764_macOS_arm64_extras.tar.gz"
curl --fail --location --retry 3 --output "$ipsw_archive" 'https://github.com/blacktop/ipsw/releases/download/v3.1.764/ipsw_3.1.764_macOS_arm64_extras.tar.gz'
printf '%s  %s\n' 'c0aaf4364e184c980cfaa31a0048fa5828aca10f0ef7933a900c3b3e05f277e3' "$ipsw_archive" | shasum -a 256 -c -
ipsw_dir="$workspace/ipsw-tool"
mkdir "$ipsw_dir"
tar -xzf "$ipsw_archive" -C "$ipsw_dir" ipsw
install -m 0755 "$ipsw_dir/ipsw" "$(brew --prefix)/bin/ipsw"
ipsw version
# Codemagic's Python shims can otherwise select the preinstalled 3.12.
brew install --formula rustup
PYTHON314="$(brew --prefix python@3.14)/bin/python3.14"
if [[ ! -x "$PYTHON314" ]]; then
  PYTHON314="$(brew --prefix)/bin/python3.14"
fi
[[ -x "$PYTHON314" ]] || { echo 'Homebrew Python 3.14 executable missing'; brew list --versions python@3.14; exit 1; }
hostbin="$workspace/host-tools-bin"
mkdir "$hostbin"
ln -s "$PYTHON314" "$hostbin/python3"
ln -s "$PYTHON314" "$hostbin/python"
export PATH="$hostbin:$(brew --prefix python@3.14)/libexec/bin:$(brew --prefix rustup)/bin:$HOME/.cargo/bin:$(brew --prefix bison)/bin:$PATH"
unset -f python3 python 2>/dev/null || true
hash -r
"$hostbin/python3" --version
python3 -c 'import sys; print(sys.executable, sys.version); assert sys.version_info[:2] == (3, 14)'
rustup --version
LLVM_PREFIX="$(brew --prefix llvm)"
LLD_PREFIX="$(brew --prefix lld)"
TOOLCHAIN_DIR="$workspace/uefi-toolchain"
mkdir "$TOOLCHAIN_DIR"
for name in clang llvm-lib llvm-rc llvm-nm llvm-objcopy; do
  ln -sf "$LLVM_PREFIX/bin/$name" "$TOOLCHAIN_DIR/$name"
done
ln -sf "$LLD_PREFIX/bin/lld-link" "$TOOLCHAIN_DIR/lld-link"
export CLANG_BIN="$TOOLCHAIN_DIR/"
export NATIVE_METAL_DIR="$workspace/NativeMetal"
export UNIXNU_NATIVEMETAL_DIR="$workspace/NativeMetal"
RUST_CHANNEL="$(python3 - <<'PY'
import tomllib
from pathlib import Path
p=Path('NativeMetal/rust-toolchain.toml')
print(tomllib.loads(p.read_text()).get('toolchain',{}).get('channel','stable') if p.is_file() else 'stable')
PY
)"
rustup toolchain install "$RUST_CHANNEL" --profile minimal --component rust-src
rustup default "$RUST_CHANNEL"

cd "$workspace/UniXNU"
export UNIXNU_ROOT="$workspace/UniXNU"
./unixnu defconfig sheng_macos_defconfig -D ../device --os macos-27
./unixnu fetch --os macos-27
python3 ../device/scripts/prepare-macos-install.py
cd "$workspace/device"
scripts/package.sh --os macos-27 --page-size 16k --ram 12gb --gpu-backend native --unixnu ../UniXNU --uefi ../uefi-sheng
cd "$workspace/UniXNU"
python3 - <<'PY'
import subprocess, sys
sys.path.insert(0, 'scripts')
from unixnu.cli import parser
from unixnu.config import Context
ctx = Context(parser().parse_args(['build', 'userdata', '-D', '../device', '--os', 'macos-27']))
objects = []
for window in ctx.board['userdata']['windows']:
    name = window['name']
    objects += ['--object', f'{name}.vroot={ctx.tree}/build/verified-root-{name}/hashes.bin']
subprocess.run(['./unixnu', 'build', 'userdata', '--os', 'macos-27', *objects], check=True)
PY

# Export only the matching images from this run, not build inputs.
work="$workspace/UniXNU/out/sheng/macos-27.3-26C5035r/sheng_macos"
stage="$CM_BUILD_DIR/artifacts"
mkdir -p "$stage"
cd "$work"
for file in boot/boot-12gb.img payload/payload.img kernel/kernel.macho package.manifest.json runtime/data.dbr userdata/userdata-root.json userdata/userdata-root.img; do
  [[ -s "$file" ]] || { echo "Missing artifact: $file"; exit 1; }
done
# Each zip is individually downloadable in Codemagic. No public release.
zip -0 -j "$stage/sheng-macos-27-16k-12gb.zip" boot/boot-12gb.img payload/payload.img kernel/kernel.macho package.manifest.json runtime/data.dbr userdata/userdata-root.json
# Stream the upstream zstd compressed image into 512 MiB parts; each is
# wrapped in a store-only zip. No second raw image is created.
partdir="$workspace/rootparts"
mkdir "$partdir"
zstd -T0 -3 --sparse -c userdata/userdata-root.img | split -a 3 -b 512m - "$partdir/userdata-root.img.zst.part-"
(
  cd "$partdir"
  shasum -a 256 userdata-root.img.zst.part-* > SHA256SUMS.txt
  zip -0 "$stage/userdata-root-parts-checksums.zip" SHA256SUMS.txt
  for part in userdata-root.img.zst.part-*; do
    zip -0 "$stage/$part.zip" "$part"
  done
)
echo 'Matching boot and root image parts successfully staged.'
df -h "$CM_BUILD_DIR"
