#!/bin/bash
# Install the build tools for an Intel Mac under build/host, in the layout of a Homebrew prefix.
# Homebrew no longer provides current LLVM binaries for Intel Macs. Nothing is written outside this folder.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
PREFIX="$1"
stamp=$(shasum -a 256 "$0" | cut -d' ' -f1)
if [[ "$(cat "$PREFIX/.ready" 2>/dev/null)" == "$stamp" ]]; then exit 0; fi
case "$PREFIX" in *[\ ,]*) echo "Use a checkout path without spaces or commas." >&2; exit 1;; esac
# Braces: the bash of macOS takes the first byte of "…" as part of the name.
echo "Installing the build tools for Intel Macs in ${PREFIX}…"
mkdir -p "$PREFIX/bin" "$PREFIX/opt" "$PREFIX/downloads"
cd "$PREFIX"

fetch() { curl -q -fSL --proto '=https' --proto-redir '=https' --retry 2 -o "downloads/$1" "$2"; }
fetch micromamba https://github.com/mamba-org/micromamba-releases/releases/download/2.9.0-0/micromamba-osx-64
[[ "$(shasum -a 256 downloads/micromamba | cut -d' ' -f1)" == 1e71054bb3ac9a076e21f7ec48acfef536f9b3f1408f371a942784bf5ef83d8a ]] ||
    { echo "Unexpected micromamba download" >&2; exit 1; }
install -m 755 downloads/micromamba bin/micromamba
export MAMBA_ROOT_PREFIX="$PREFIX/mamba"
rm -rf "$PREFIX/env"
bin/micromamba create -y -q -p "$PREFIX/env" --no-rc --override-channels -c conda-forge \
    python=3.13 pip zstd clangxx=23.1.7 lld=23.1.7 llvm-tools=23.1.7 llvmdev=23.1.7 dtc meson ninja cmake make

# The last Arm GNU toolchain with binaries for Intel Macs.
arm=arm-gnu-toolchain-14.2.rel1-darwin-x86_64-aarch64-none-elf.tar.xz
fetch "$arm" "https://developer.arm.com/-/media/Files/downloads/gnu/14.2.rel1/binrel/$arm"
fetch "$arm.sha256" "https://developer.arm.com/-/media/Files/downloads/gnu/14.2.rel1/binrel/$arm.sha256asc"
(cd downloads && [[ "$(shasum -a 256 "$arm" | cut -d' ' -f1)" == "$(cut -d' ' -f1 "$arm.sha256")" ]]) ||
    { echo "Unexpected Arm toolchain archive" >&2; exit 1; }
rm -rf arm; mkdir arm
tar -xJf "downloads/$arm" -C arm --strip-components 1
# These binaries expect libraries from Homebrew. Use the ones in env.
find arm/bin arm/libexec arm/aarch64-none-elf/bin -type f -perm +111 | while read -r file; do
    libraries=$(otool -L "$file" 2>/dev/null | awk '$1 ~ "^/usr/local/" {print $1}' | sort -u)
    [[ -n "$libraries" ]] || continue
    for library in $libraries; do
        [[ ! -f "env/lib/${library##*/}" ]] || install_name_tool -change "$library" "$PREFIX/env/lib/${library##*/}" "$file" 2>/dev/null
    done
    codesign -f -s - "$file" 2>/dev/null
done

version=3.1.763
ipsw=ipsw_${version}_macOS_x86_64.tar.gz
release=https://github.com/blacktop/ipsw/releases/download/v$version
fetch "$ipsw" "$release/$ipsw"
fetch ipsw.checksums "$release/checksums.txt"
[[ -n "$(awk -v f="$ipsw" -v h="$(shasum -a 256 "downloads/$ipsw" | cut -d' ' -f1)" '$1 == h && $2 == f' downloads/ipsw.checksums)" ]] ||
    { echo "Unexpected ipsw archive" >&2; exit 1; }
tar -xzf "downloads/$ipsw" -C bin ipsw

# Keep clang out of bin, as Homebrew does. Swift and Xcode must find Apple's compiler first.
for tool in python3 meson ninja dtc cmake; do ln -sf "../env/bin/$tool" "bin/$tool"; done
ln -sf ../env/bin/make bin/gmake
for name in llvm lld; do ln -sfn ../env "opt/$name"; done
for tool in arm/bin/aarch64-none-elf-*; do
    name=${tool##*/}
    ln -sf "../$tool" "bin/${name/none-elf/elf}"
done
for tool in bin/{python3,gmake,meson,ninja,dtc,cmake,ipsw,aarch64-elf-gcc,aarch64-elf-objcopy} \
    opt/llvm/bin/{clang,llvm-config,llvm-tblgen,llvm-ar,llvm-nm} opt/lld/bin/{ld64.lld,ld.lld}; do
    [[ -x "$tool" ]] || { echo "Missing $tool" >&2; exit 1; }
done
echo 'int f(int x) { return x + 1; }' | bin/aarch64-elf-gcc -mcpu=cortex-a76 -O2 -x c -c - -o downloads/test.o ||
    { echo "The Arm compiler does not run on this Mac" >&2; exit 1; }
rm -rf downloads mamba/pkgs
echo "$stamp" > .ready
