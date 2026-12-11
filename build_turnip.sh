#!/usr/bin/env bash
set -euo pipefail

green='\033[0;32m'
yellow='\033[1;33m'
red='\033[0;31m'
nocolor='\033[0m'

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="$REPO_ROOT/turnip_workdir"
INSTALL_DIR="$WORKDIR/install"

NDKVER="${NDKVER:-android-ndk-r29}"
NDK_CACHE_DIR="${NDK_CACHE_DIR:-$WORKDIR}"
NDK="$NDK_CACHE_DIR/$NDKVER/toolchains/llvm/prebuilt/linux-x86_64/bin"
MIN_API="${MIN_API:-28}"

MESA_REPO="${MESA_REPO:-https://gitlab.freedesktop.org/mesa/mesa.git}"
MESA_REF="${MESA_REF:-main}"
MESA_COMMIT="${MESA_COMMIT:-}"
EXTRA_MESA_MRS="${EXTRA_MESA_MRS:-}"

VERSION_TAG="${VERSION_TAG:-v27.0.0-R3custom}"
AUTHOR_NAME="${AUTHOR_NAME:-tuandoan2812}"
PACKAGE_VERSION="${PACKAGE_VERSION:-R3}"

log()  { echo -e "${green}[INFO] $*${nocolor}"; }
warn() { echo -e "${yellow}[WARN] $*${nocolor}"; }
die()  { echo -e "${red}[ERROR] $*${nocolor}" >&2; exit 1; }

check_deps() {
    local deps="git meson ninja unzip curl flex bison zip glslangValidator python3"
    for dep in $deps; do
        command -v "$dep" >/dev/null 2>&1 || die "Thiếu gói phụ thuộc: $dep"
    done
}

prepare_workdir() {
    mkdir -p "$WORKDIR" "$NDK_CACHE_DIR"

    if [ ! -d "$NDK_CACHE_DIR/$NDKVER" ]; then
        log "Đang tải Android NDK ($NDKVER)..."
        curl -fL --retry 3 --retry-delay 5 \
            "https://dl.google.com/android/repository/${NDKVER}-linux.zip" \
            -o "$NDK_CACHE_DIR/${NDKVER}-linux.zip"
        unzip -q "$NDK_CACHE_DIR/${NDKVER}-linux.zip" -d "$NDK_CACHE_DIR"
        rm -f "$NDK_CACHE_DIR/${NDKVER}-linux.zip"
    else
        log "Đã tìm thấy Android NDK trong cache: $NDK_CACHE_DIR/$NDKVER"
    fi

    rm -rf "$WORKDIR/mesa"
    mkdir -p "$WORKDIR/mesa"
    git -C "$WORKDIR/mesa" init -q
    git -C "$WORKDIR/mesa" remote add origin "$MESA_REPO"

    local target="${MESA_COMMIT#"${MESA_COMMIT%%[![:space:]]*}"}"
    target="${target%"${target##*[![:space:]]}"}"

    if [ -n "$target" ]; then
        # Cho phép nhập dạng !47305 hoặc mr/47305 để test trực tiếp Merge Request từ GitLab Mesa
        if [[ "$target" =~ ^!([0-9]+)$ ]]; then
            target="refs/merge-requests/${BASH_REMATCH[1]}/head"
        elif [[ "$target" =~ ^mr/([0-9]+)$ ]]; then
            target="refs/merge-requests/${BASH_REMATCH[1]}/head"
        fi

        log "Đang kéo mã nguồn Mesa theo mục tiêu chỉ định: $target..."
        if git -C "$WORKDIR/mesa" fetch -q --depth=1 origin "$target" 2>/dev/null; then
            git -C "$WORKDIR/mesa" checkout -q --detach FETCH_HEAD
        else
            warn "Không thể fetch nông trực tiếp '$target' (có thể là mã commit rút gọn), đang tải lịch sử gần đây..."
            git -C "$WORKDIR/mesa" fetch -q --depth=500 origin "refs/heads/${MESA_REF}"
            git -C "$WORKDIR/mesa" checkout -q --detach "$target"
        fi
    else
        log "Đang kéo mã nguồn Mesa mới nhất từ nhánh '${MESA_REF}'..."
        git -C "$WORKDIR/mesa" fetch -q --depth=1 origin "refs/heads/${MESA_REF}"
        git -C "$WORKDIR/mesa" checkout -q --detach FETCH_HEAD
    fi
}

apply_patch() {
    local rel_path="$1"
    local patch_file="$REPO_ROOT/patches/$rel_path"
    [ -f "$patch_file" ] || die "Không tìm thấy file patch: $patch_file"

    log "Đang áp dụng patch: $rel_path..."
    if git apply --check "$patch_file" 2>/dev/null; then
        git apply "$patch_file"
    elif git apply --check --ignore-whitespace "$patch_file" 2>/dev/null; then
        warn "Áp dụng với --ignore-whitespace: $rel_path"
        git apply --ignore-whitespace "$patch_file"
    elif git apply --check --3way "$patch_file" 2>/dev/null; then
        warn "Áp dụng với --3way merge: $rel_path"
        git apply --3way "$patch_file"
    elif command -v patch >/dev/null 2>&1 && patch -p1 --dry-run --fuzz=2 -f < "$patch_file" >/dev/null 2>&1; then
        warn "Patch lệch dòng nhẹ, đang áp dụng với fuzz=2: $rel_path"
        patch -p1 --fuzz=2 -f --no-backup-if-mismatch < "$patch_file"
    else
        warn "Chi tiết vị trí xung đột của $rel_path:"
        git apply --check -v "$patch_file" || true
        die "Patch '$rel_path' bị xung đột với Mesa hiện tại. Hãy kiểm tra log ở trên để cập nhật lại patch."
    fi
}

apply_extra_mrs() {
    [ -n "${EXTRA_MESA_MRS// /}" ] || return 0

    local raw_list="${EXTRA_MESA_MRS//,/ }"
    local item mr_id mr_url mr_patch
    mkdir -p "$WORKDIR/mr_patches"

    for item in $raw_list; do
        mr_id="${item#!}"
        [[ "$mr_id" =~ ^[0-9]+$ ]] || die "Mã Merge Request không hợp lệ: '$item' (chỉ nhập số, ví dụ: 47305)"
        mr_url="https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/${mr_id}.diff"
        mr_patch="$WORKDIR/mr_patches/mr_${mr_id}.patch"

        log "Đang tải & áp dụng thêm GitLab Mesa MR !${mr_id}..."
        curl -fsSL "$mr_url" -o "$mr_patch" || die "Không tải được bản vá từ $mr_url"
        if git apply --check "$mr_patch" 2>/dev/null; then
            git apply "$mr_patch"
        elif git apply --check --3way "$mr_patch" 2>/dev/null; then
            git apply --3way "$mr_patch"
        else
            git apply --check -v "$mr_patch" || true
            die "Không thể áp dụng GitLab MR !${mr_id} lên phiên bản Mesa này."
        fi
    done
}

apply_custom_dir_patches() {
    local custom_dir="$REPO_ROOT/patches/custom"
    [ -d "$custom_dir" ] || return 0

    shopt -s nullglob
    local custom_files=("$custom_dir"/*.patch)
    shopt -u nullglob

    if [ "${#custom_files[@]}" -gt 0 ]; then
        local f
        for f in "${custom_files[@]}"; do
            apply_patch "custom/$(basename "$f")"
        done
    fi
}

apply_unified_patches() {
    local script patch_file

    apply_patch a8xx/0001-device-compatibility.patch
    for script in a8xx/apply_a8xx_gpus.py a8xx/a8xx_gpu_ids.py \
                  a7xx/apply_a7xx_gen1_quirks.py \
                  android/fix_gralloc_flushall.py android/add_aimapper_gralloc.py \
                  android/add_ubwc_swapchain_usage.py; do
        python3 -B "$REPO_ROOT/patches/$script"
    done

    for patch_file in "$REPO_ROOT"/patches/a8xx/mesh-and-compute/*.patch; do
        apply_patch "a8xx/mesh-and-compute/$(basename "$patch_file")"
    done
    apply_patch a8xx/0002-scope-pipeline-and-mesh-to-a8xx.patch
    apply_patch a7xx/0001-oneui-ubwc-hint.patch
    # Bản vá D32S8 A6XX đã được thay bằng giải pháp upstream trên Mesa main (MR !46926)
    # apply_patch a6xx/0001-tu-a6xx-disable-d32s8-lrz-fast-clear.patch
    apply_patch a6xx/0002-kgsl-context-recovery.patch
    apply_patch common/tu-vauzi-mutable-ubwc.patch
    python3 -B "$REPO_ROOT/patches/a8xx/restore_gen8_profiles.py"

    for script in a8xx/apply_a8xx_cat4_rpt.py a8xx/a8xx_resolve_cr_cntl.py \
                  a8xx/a8xx_lrz_color_mask.py; do
        python3 -B "$REPO_ROOT/patches/$script"
    done

    apply_extra_mrs
    apply_custom_dir_patches

    grep -Fq 'U_GRALLOC_TYPE_AIMAPPER' src/util/u_gralloc/u_gralloc.h
    grep -Fq 'name="Adreno (TM) 825"' src/freedreno/common/freedreno_devices.py
    grep -Fq '0x44041430' src/freedreno/common/freedreno_devices.py
    grep -Fq '0x44051431' src/freedreno/common/freedreno_devices.py
    grep -Fq 'vk_memory_budget_used(physical_device->memory_budget, 0)' src/freedreno/vulkan/tu_device.cc
    python3 -m py_compile src/freedreno/common/freedreno_devices.py
}

apply_android_ndk_fixes() {
    log "Đang áp dụng các tinh chỉnh tương thích Android NDK ($NDKVER)..."
    sed -i 's/typedef const native_handle_t\* buffer_handle_t;/typedef void* buffer_handle_t;/g' include/android_stub/cutils/native_handle.h || true
    sed -i 's/, hnd->handle/, (void *)hnd->handle/g' src/util/u_gralloc/u_gralloc_fallback.c || true
    sed -i -E 's/([a-z_]+)->handle->/((const native_handle_t *)\1->handle)->/g' src/vulkan/runtime/vk_android.c || true
    sed -i 's/anb->handle->/((const native_handle_t *)anb->handle)->/g' src/vulkan/runtime/vk_android.c || true
    sed -i "/-Werror=gnu-empty-initializer/d" meson.build || true
}

build_android() {
    local cver=36
    [ -f "$NDK/aarch64-linux-android${cver}-clang" ] || cver=35
    [ -f "$NDK/aarch64-linux-android${cver}-clang" ] || cver=34
    [ -f "$NDK/aarch64-linux-android${cver}-clang" ] || die "Không tìm thấy trình biên dịch Clang Android aarch64 tại: $NDK"

    mkdir -p "$WORKDIR/bin"
    ln -sf "$NDK/clang" "$WORKDIR/bin/cc"
    ln -sf "$NDK/clang++" "$WORKDIR/bin/c++"

    export PATH="$WORKDIR/bin:$NDK:$PATH"
    export CC=clang
    export CXX=clang++
    export AR=llvm-ar
    export RANLIB=llvm-ranlib
    export STRIP=llvm-strip
    export OBJDUMP=llvm-objdump
    export OBJCOPY=llvm-objcopy
    export LDFLAGS="-fuse-ld=lld"
    export CFLAGS="-D__ANDROID__ -Wno-error -Wno-error=gnu-empty-initializer -Wno-gnu-empty-initializer -Wno-deprecated-declarations -Wno-incompatible-pointer-types-discards-qualifiers -Wno-incompatible-pointer-types"
    export CXXFLAGS="-D__ANDROID__ -Wno-error -Wno-error=gnu-empty-initializer -Wno-gnu-empty-initializer -Wno-deprecated-declarations -Wno-incompatible-pointer-types-discards-qualifiers -Wno-incompatible-pointer-types"

    cat > android-aarch64.txt <<EOF
[binaries]
ar = '$NDK/llvm-ar'
c = ['$NDK/aarch64-linux-android${cver}-clang']
cpp = ['$NDK/aarch64-linux-android${cver}-clang++', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$NDK/ld.lld'
cpp_ld = '$NDK/ld.lld'
strip = '$NDK/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$NDK/pkg-config', '/usr/bin/pkg-config']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

    cat > native.txt <<EOF
[build_machine]
c = ['clang']
cpp = ['clang++']
ar = 'llvm-ar'
strip = 'llvm-strip'
c_ld = 'ld.lld'
cpp_ld = 'ld.lld'
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF

    local build_dir="build-android-aarch64"
    rm -rf "$build_dir" "$INSTALL_DIR"

    meson setup "$build_dir" \
        --cross-file android-aarch64.txt \
        --native-file native.txt \
        --prefix "$INSTALL_DIR" \
        --libdir lib \
        -Dbuildtype=release \
        -Dstrip=true \
        -Dplatforms=android \
        -Dvideo-codecs= \
        -Dplatform-sdk-version=36 \
        -Dandroid-stub=true \
        -Dgallium-drivers= \
        -Dvulkan-drivers=freedreno \
        -Dvulkan-beta=true \
        -Dfreedreno-kmds=kgsl \
        -Degl=disabled \
        -Dandroid-libbacktrace=disabled

    ninja -C "$build_dir" install

    [ -f "$INSTALL_DIR/lib/libvulkan_freedreno.so" ] || die "Không tạo được file libvulkan_freedreno.so"
}

package_driver() {
    local mesa_sha mesa_short mesa_ver build_date header_version safe_tag output_dir zip_name archive
    mesa_sha="$(git rev-parse HEAD)"
    mesa_short="$(git rev-parse --short=8 HEAD)"
    mesa_ver="$(tr -d '[:space:]' < VERSION 2>/dev/null || echo '27.0.0-devel')"
    build_date="$(date -u +%Y%m%d)"
    header_version="$(awk '$2 == "VK_HEADER_VERSION" {print $3}' include/vulkan/vulkan_core.h)"
    [[ "$header_version" =~ ^[0-9]+$ ]] || die "VK_HEADER_VERSION không hợp lệ"

    safe_tag="$(echo "$VERSION_TAG" | tr -cd 'A-Za-z0-9._-')"
    [ -n "$safe_tag" ] || safe_tag="v27.0.0-R3custom"

    output_dir="$INSTALL_DIR/lib"
    zip_name="Turnip_${safe_tag}_${build_date}_${mesa_short}.zip"
    archive="$WORKDIR/$zip_name"

    python3 - "$mesa_sha" "$mesa_short" "$mesa_ver" "$build_date" "$header_version" "$MIN_API" "$VERSION_TAG" "$AUTHOR_NAME" "$PACKAGE_VERSION" "$output_dir/meta.json" <<'PYMETA'
import json
import sys
from pathlib import Path

(
    commit,
    short_sha,
    mesa_ver,
    build_date,
    header_version,
    min_api,
    version_tag,
    author_name,
    package_ver,
    output,
) = sys.argv[1:]

meta = {
    "schemaVersion": 1,
    "name": f"Turnip {version_tag} ({short_sha})",
    "description": f"Mesa {mesa_ver} @ {short_sha} ({build_date}) | Full SHA: {commit}",
    "author": author_name,
    "packageVersion": package_ver,
    "vendor": "Mesa",
    "driverVersion": f"Vulkan 1.4.{header_version}",
    "minApi": int(min_api),
    "libraryName": "libvulkan_freedreno.so",
}
Path(output).write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
PYMETA

    rm -f "$archive" "$WORKDIR/Turnip_latest.zip"
    (cd "$output_dir" && zip -9 -q "$archive" libvulkan_freedreno.so meta.json)
    cp -f "$archive" "$WORKDIR/Turnip_latest.zip"
    unzip -tq "$archive"

    cat > "$WORKDIR/build_info.env" <<EOF
MESA_SHA=$mesa_sha
MESA_SHORT=$mesa_short
MESA_VER=$mesa_ver
VK_VERSION=1.4.$header_version
BUILD_DATE=$build_date
ZIP_NAME=$zip_name
ZIP_PATH=turnip_workdir/$zip_name
EOF

    log "Đóng gói hoàn tất: $archive (Vulkan 1.4.$header_version | Mesa $mesa_short)"
}

main() {
    check_deps
    prepare_workdir
    cd "$WORKDIR/mesa"

    log "Mesa HEAD: $(git rev-parse HEAD) — $(git log -1 --pretty='%s')"
    apply_unified_patches
    apply_android_ndk_fixes
    build_android
    package_driver
}

main "$@"
