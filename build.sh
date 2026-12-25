#!/bin/bash
# ==============================================================================
# build.sh — one-time setup for uml-veristat
# ==============================================================================
#
# Builds four artifacts from source and installs them to
# ~/.local/share/uml-veristat/:
#
#   linux           — UML kernel binary (bpf-next master, with BPF enabled)
#   veristat        — veristat binary (built from the same bpf-next tree)
#   bpf_test*.ko    — BPF selftest modules (auto-loaded by uml-veristat via UML_MODULES)
#   selftests/      — BPF selftest .bpf.o files (ready inputs for uml-veristat)
#
# Also builds LLVM/Clang (either from source or as a pre-built release
# download) and pahole from source, since they are needed to build the
# kernel and the BPF selftests tools.
#
# Usage:
#   ./build.sh [--update] [--package]
#
#   --update        Re-fetch bpf-next to its latest tip, refresh pinned LLVM, and
#                  rewrite the bpf-next-commit pin file. Commit the pin bump
#                  together with any corpus_manifest.json updates the new tip
#                  requires. Without this flag, builds use the pinned commit
#                  and are reproducible (CI and developers build the same tree).
#
#   --llvm-source   Build LLVM/Clang from source instead of downloading a
#                  pre-built release.  Requires GCC 12+ or a previous clang
#                  install for self-hosting.  Takes ~25-45 min vs ~5 min.
#
#   --package  After building, assemble a self-contained distributable
#              package tarball: uml-veristat-<kernel-commit>-<arch>.tar.gz
#              Contains: uml-veristat wrapper, linux binary, veristat binary,
#              kernel .config, version.txt (full provenance), sha256sums, README.
#
#   SKIP_DEP_INSTALL=1  (env) Skip step 1/7 host package installation; use on
#              already-provisioned hosts or when sudo cannot prompt for a
#              password (e.g. non-interactive re-runs).
#
#   UML_KMEMLEAK_BUILD=1  (env) Build the guest kernel with kmemleak enabled
#              (~2x guest runtime). Pair with UML_KMEMLEAK=1 on uml-test-progs
#              or uml-veristat to scan for leaks after a run.
#
#   UML_GCOV_BUILD=1  (env) Build with gcov coverage for the BPF subsystem
#              dirs only (enables CONFIG_GCOV_KERNEL; the patch 0022 gcov
#              markers are always applied but inert without it). Collect and
#              report with scripts/bpf_coverage.py {run,sweep,report}.
#
# Requirements:
#   ~5 GB free disk space (~35 GB with --llvm-source),
#   8+ CPU cores recommended, sudo for package install unless running as root.
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# Configurable source versions
# ------------------------------------------------------------------------------
LLVM_REPO="${LLVM_REPO:-https://github.com/llvm/llvm-project.git}"

PAHOLE_REPO="${PAHOLE_REPO:-https://github.com/acmel/dwarves.git}"

KERNEL_REPO="${KERNEL_REPO:-https://git.kernel.org/pub/scm/linux/kernel/git/bpf/bpf-next.git}"
KERNEL_BRANCH="${KERNEL_BRANCH:-master}"

# ------------------------------------------------------------------------------
# Directory layout
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="${UML_VERISTAT_WORKDIR:-${SCRIPT_DIR}/.build}"
LLVM_RELEASE_TAG="${LLVM_RELEASE_TAG:-$(cat "${SCRIPT_DIR}/llvm-release")}"
LLVM_BRANCH="${LLVM_BRANCH:-${LLVM_RELEASE_TAG}}"
PAHOLE_TAG="${PAHOLE_TAG:-$(cat "${SCRIPT_DIR}/pahole-commit")}"
# Keep previous source and build trees available when the pin changes.
PAHOLE_SOURCE_ID=$(printf '%s\n%s\n' "${PAHOLE_REPO}" "${PAHOLE_TAG}" | sha256sum | cut -c1-16)

LLVM_SRC="${WORKDIR}/llvm-project"
LLVM_BUILD="${WORKDIR}/llvm-build"
LLVM_INSTALL="${LLVM_INSTALL:-${WORKDIR}/llvm-install-${LLVM_RELEASE_TAG#llvmorg-}}"
PAHOLE_SRC="${WORKDIR}/dwarves-${PAHOLE_SOURCE_ID}"
PAHOLE_BUILD="${WORKDIR}/pahole-build-${PAHOLE_SOURCE_ID}"
PAHOLE_INSTALL="${WORKDIR}/pahole-install"
LINUX_DIR="${WORKDIR}/bpf-next"
SELFTESTS_DIR="${LINUX_DIR}/tools/testing/selftests/bpf"

CLANG="${LLVM_INSTALL}/bin/clang"
LLC="${LLVM_INSTALL}/bin/llc"
PAHOLE_BIN="${PAHOLE_INSTALL}/bin/pahole"

# ------------------------------------------------------------------------------
# Colour helpers
# ------------------------------------------------------------------------------
GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
info() { echo -e "${GREEN}[build]${NC}  $*"; }
step() { echo -e "${CYAN}[build]${NC}  === $* ==="; }
warn() { echo -e "${YELLOW}[build]${NC}  $*"; }

clang_works() {
    [ -x "${CLANG}" ] && "${CLANG}" --version >/dev/null 2>&1
}

clang_version_line() {
    "${CLANG}" --version | head -1
}

print_clang_failure() {
    if [ -e "${CLANG}" ]; then
        "${CLANG}" --version 2>&1 | sed 's/^/  /' | head -5 >&2 || true
    else
        echo "  ${CLANG}: not found" >&2
    fi
}

version_ge() {
    python3 - "$1" "$2" <<'PY'
import sys

def parts(v):
    out = []
    for p in v.split("."):
        if not p.isdigit():
            break
        out.append(int(p))
    return out

print(int(parts(sys.argv[1]) >= parts(sys.argv[2])))
PY
}

# ------------------------------------------------------------------------------
# Parse flags
# ------------------------------------------------------------------------------
DO_UPDATE=0
DO_PACKAGE=0
LLVM_NIGHTLY=1
APPLY_PATCHES=1
SKIP_PATCHES_RAW=""
INSTALL_SUFFIX=""
REBUILD_LLVM=0
REBUILD_PAHOLE=0
REBUILD_KERNEL=0
REBUILD_BPFTOOL=0
REBUILD_SELFTESTS=0
REBUILD_TESTMOD=0
REUSE_LLVM=0

for arg in "$@"; do
    case "${arg}" in
        --update)       DO_UPDATE=1 ;;
        --package)      DO_PACKAGE=1 ;;
        --clean)        APPLY_PATCHES=0 ;;
        --skip-patches=*) SKIP_PATCHES_RAW="${arg#*=}" ;;
        --install-suffix=*) INSTALL_SUFFIX="${arg#*=}" ;;
        --llvm-source)  LLVM_NIGHTLY=0 ;;
        --reuse-llvm)   REUSE_LLVM=1 ;;
        --rebuild-llvm)      REBUILD_LLVM=1 ;;
        --rebuild-pahole)    REBUILD_PAHOLE=1 ;;
        --rebuild-kernel)    REBUILD_KERNEL=1 ;;
        --rebuild-bpftool)   REBUILD_BPFTOOL=1 ;;
        --rebuild-selftests) REBUILD_SELFTESTS=1 ;;
        --rebuild-testmod)   REBUILD_TESTMOD=1 ;;
        -h|--help)
            echo "Usage: ./build.sh [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --update             Advance bpf-next and refresh pinned LLVM."
            echo "  --clean              Build against clean upstream bpf-next with no local patch stack."
            echo "  --skip-patches=LIST  Comma-separated patch prefixes to skip (e.g. 0005,0008)."
            echo "  --install-suffix=SFX Install into ~/.local/share/uml-veristat-SFX."
            echo "  --llvm-source        Build LLVM from source instead of downloading pre-built release."
            echo "  --reuse-llvm         Reuse installed tools matching the selected LLVM release."
            echo "  --package            After building, create a distributable tarball."
            echo ""
            echo "Per-stage rebuild options (skips checking if already built):"
            echo "  --rebuild-llvm       Rebuild LLVM/Clang"
            echo "  --rebuild-pahole     Rebuild pahole"
            echo "  --rebuild-kernel     Rebuild UML kernel"
            echo "  --rebuild-bpftool    Rebuild bpftool"
            echo "  --rebuild-selftests  Rebuild veristat and BPF selftests"
            echo "  --rebuild-testmod    Rebuild BPF selftest modules"
            echo ""
            echo "Environment:"
            echo "  LLVM_RELEASE_TAG    Override the release in llvm-release."
            echo "  LLVM_INSTALL=PATH   Use an existing LLVM install prefix (default: .build/llvm-install-<version>)."
            exit 0 ;;
        *) echo "Unknown argument: ${arg}"; exit 1 ;;
    esac
done
if [ "${REUSE_LLVM}" = "1" ] && [ "${REBUILD_LLVM}" = "1" ]; then
    echo "ERROR: --reuse-llvm and --rebuild-llvm cannot be combined."
    exit 1
fi

BUILD_FLAVOR="patched"
MODE_SUFFIX=""
if [ "${APPLY_PATCHES}" = "0" ]; then
    BUILD_FLAVOR="clean"
    MODE_SUFFIX="-clean"
fi

IFS=',' read -r -a SKIP_PATCHES <<< "${SKIP_PATCHES_RAW}"
if [ "${#SKIP_PATCHES[@]}" -gt 0 ] && [ -n "${SKIP_PATCHES_RAW}" ]; then
    APPLY_PATCHES=1
    BUILD_FLAVOR="patched-minus"
    if [ -z "${MODE_SUFFIX}" ]; then
        MODE_SUFFIX="-skip-$(printf '%s_' "${SKIP_PATCHES[@]}" | sed 's/_$//')"
    fi
fi
if [ -n "${INSTALL_SUFFIX}" ]; then
    MODE_SUFFIX="-${INSTALL_SUFFIX}"
fi

INSTALL_DIR="${HOME}/.local/share/uml-veristat${MODE_SUFFIX}"
SELFTESTS_OUTPUT="${WORKDIR}/selftests-output${MODE_SUFFIX}"
BPFTOOL_OUTPUT="${WORKDIR}/bpftool-output${MODE_SUFFIX}"
KERNEL_BUILT_THIS_RUN=0
KERNEL_TREE_CHANGED=0
AUTOLOAD_TEST_KMODS=(
    bpf_testmod
    bpf_test_modorder_x
    bpf_test_modorder_y
)
# struct_ops_no_cfi loads and unloads its own module from the test_progs
# working directory. Keep it out of the veristat autoload and package lists.
TEST_KMODS=("${AUTOLOAD_TEST_KMODS[@]}" bpf_test_no_cfi)
TESTMOD_PACKAGE_SRCS=()

mkdir -p "${WORKDIR}" "${INSTALL_DIR}"
info "Build flavor: ${BUILD_FLAVOR}"
if [ "${#SKIP_PATCHES[@]}" -gt 0 ] && [ -n "${SKIP_PATCHES_RAW}" ]; then
    info "Skipping patches: ${SKIP_PATCHES_RAW}"
fi

write_version_manifest() {
    local testmod_status="${1:-unknown}"
    cat > "${INSTALL_DIR}/version.txt" <<EOF
Built: $(date -u +"%Y-%m-%d %H:%M UTC")
mode: ${BUILD_FLAVOR}
skipped_patches: ${SKIP_PATCHES_RAW}
build_distro: ${PRETTY_NAME:-${OS_ID:-unknown}}
bpf-next: ${KERNEL_COMMIT} (${KERNEL_VERSION})
LLVM: ${LLVM_COMMIT}
LLVM_requested_ref: ${LLVM_REQUESTED_REF}
LLVM_version: ${LLVM_VERSION}
LLVM_archive: ${LLVM_ARCHIVE_URL}
LLVM_archive_sha256: ${LLVM_ARCHIVE_SHA256}
LLVM_build_id: ${LLVM_BUILD_ID}
pahole: ${PAHOLE_TAG}
pahole_source: ${PAHOLE_SOURCE_COMMIT}
pahole_build_id: ${PAHOLE_BUILD_ID}
bpf_test_modules: ${testmod_status}
EOF
}

install_core_artifacts() {
    info "Installing core artifacts to ${INSTALL_DIR}/"
    cp "${UML_BINARY}"       "${INSTALL_DIR}/linux"
    cp "${VERISTAT_BIN}"     "${INSTALL_DIR}/veristat"
    chmod +x "${INSTALL_DIR}/linux" "${INSTALL_DIR}/veristat"
    ln -sfn "${SELFTESTS_OUTPUT}" "${INSTALL_DIR}/selftests"
    write_version_manifest "${1:-pending}"
}

autoload_test_kmod_files() {
    local module
    local files=()

    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        files+=("${module}.ko")
    done
    echo "${files[*]}"
}

all_test_kmods_in_tree() {
    local module

    for module in "${TEST_KMODS[@]}"; do
        [ -f "${SELFTESTS_DIR}/test_kmods/${module}.ko" ] || return 1
    done
    return 0
}

all_test_kmods_installed() {
    local module

    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        [ -f "${INSTALL_DIR}/${module}.ko" ] || return 1
    done
    return 0
}

remove_test_kmods_from_tree() {
    local module

    for module in "${TEST_KMODS[@]}"; do
        rm -f "${SELFTESTS_DIR}/test_kmods/${module}.ko"
    done
}

remove_installed_test_kmods() {
    local module

    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        rm -f "${INSTALL_DIR}/${module}.ko"
    done
}

finalize_testmod_install() {
    local testmod_status
    local module src installed

    if [ "${TESTMOD_AVAILABLE}" = "1" ]; then
        TESTMOD_PACKAGE_SRCS=()
        for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
            src="${SELFTESTS_DIR}/test_kmods/${module}.ko"
            cp "${src}" "${INSTALL_DIR}/${module}.ko"
            TESTMOD_PACKAGE_SRCS+=("${src}")
        done
        testmod_status="available: $(autoload_test_kmod_files)"
    elif [ "${KEEP_INSTALLED_TESTMOD}" = "1" ] && all_test_kmods_installed; then
        TESTMOD_PACKAGE_SRCS=()
        for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
            installed="${INSTALL_DIR}/${module}.ko"
            TESTMOD_PACKAGE_SRCS+=("${installed}")
        done
        testmod_status="reused-installed: $(autoload_test_kmod_files)"
    else
        remove_installed_test_kmods
        TESTMOD_PACKAGE_SRCS=()
        testmod_status="unavailable"
    fi

    write_version_manifest "${testmod_status}"
}

# ------------------------------------------------------------------------------
# Honor an outbound HTTP(S) proxy for every network step
# ------------------------------------------------------------------------------
# All fetches in this script (git clone/fetch, curl, wget, cmake downloads) run
# through the standard proxy environment variables. libcurl ignores the
# uppercase HTTP_PROXY by design and some tools only read the lowercase names,
# so mirror whatever the caller exported (either case) into both cases. This
# lets `HTTP_PROXY=... HTTPS_PROXY=... ./build.sh` just work, e.g. behind
# fwdproxy.
normalize_proxy_var() {
    local lower="$1" upper="$2" val=""
    val="${!lower:-${!upper:-}}"
    [ -n "${val}" ] || return 0
    export "${lower}=${val}" "${upper}=${val}"
}
normalize_proxy_var http_proxy  HTTP_PROXY
normalize_proxy_var https_proxy HTTPS_PROXY
normalize_proxy_var all_proxy   ALL_PROXY
normalize_proxy_var no_proxy    NO_PROXY

# On managed hosts the curl proxy environment (e.g. HTTPS_PROXY=fwdproxy:8082)
# can point at a different port than git's configured proxy (fwdproxy:8080), so
# curl downloads fail with "Proxy CONNECT aborted" even though `git fetch`
# succeeds. git's configured proxy is the authoritative egress path here, so
# adopt it for curl/wget too. Override with FORCE_ENV_PROXY=1 to keep the env.
if [ "${FORCE_ENV_PROXY:-0}" != "1" ]; then
    git_proxy="$(git config --get https.proxy 2>/dev/null || true)"
    [ -n "${git_proxy}" ] || git_proxy="$(git config --get http.proxy 2>/dev/null || true)"
    if [ -n "${git_proxy}" ] && [ "${git_proxy}" != "${https_proxy:-}" ]; then
        info "Aligning curl/wget proxy with git's configured proxy (${git_proxy})."
        export https_proxy="${git_proxy}" HTTPS_PROXY="${git_proxy}"
        export http_proxy="${git_proxy}"  HTTP_PROXY="${git_proxy}"
    fi
fi

if [ -n "${https_proxy:-}" ] || [ -n "${http_proxy:-}" ]; then
    info "Using proxy: https_proxy=${https_proxy:-<unset>} http_proxy=${http_proxy:-<unset>}"
fi

# Run a command under sudo while forwarding the proxy variables. Plain `sudo`
# resets the environment, which would otherwise break first-run package installs
# behind a proxy. Passing the values to `env` works regardless of the sudoers
# env_keep policy.
sudo_env() {
    local -a proxy_env=()

    [ -n "${http_proxy:-}" ] && proxy_env+=(http_proxy="${http_proxy}" HTTP_PROXY="${http_proxy}")
    [ -n "${https_proxy:-}" ] && proxy_env+=(https_proxy="${https_proxy}" HTTPS_PROXY="${https_proxy}")
    [ -n "${all_proxy:-}" ] && proxy_env+=(all_proxy="${all_proxy}" ALL_PROXY="${all_proxy}")
    [ -n "${no_proxy:-}" ] && proxy_env+=(no_proxy="${no_proxy}" NO_PROXY="${no_proxy}")

    if [ "$(id -u)" -eq 0 ]; then
        env "${proxy_env[@]}" "$@"
        return
    fi

    if ! command -v sudo >/dev/null 2>&1; then
        echo "sudo is required to install build dependencies when not running as root." >&2
        exit 1
    fi

    sudo env "${proxy_env[@]}" "$@"
}

# ------------------------------------------------------------------------------
# Detect host OS and install build dependencies
# ------------------------------------------------------------------------------
step "1/7  Installing host build dependencies"

if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_ID_LIKE="${ID_LIKE:-}"
else
    OS_ID="unknown"; OS_ID_LIKE=""
fi

_is_like() { echo "${OS_ID} ${OS_ID_LIKE}" | grep -qwi "$1"; }

if _is_like debian || _is_like ubuntu; then       DISTRO_FAMILY="debian"
elif _is_like fedora || _is_like rhel || _is_like centos ||
     _is_like rocky || _is_like almalinux; then   DISTRO_FAMILY="fedora"
elif _is_like suse || _is_like opensuse; then     DISTRO_FAMILY="suse"
elif _is_like arch || [ "${OS_ID}" = "arch" ] || [ "${OS_ID}" = "manjaro" ]; then
                                                   DISTRO_FAMILY="arch"
else
    warn "Unrecognised distro '${OS_ID}'; trying Debian package names."
    DISTRO_FAMILY="debian"
fi

info "Distro family: ${DISTRO_FAMILY} (ID=${OS_ID})"

# Repeat builds on an already-provisioned host do not need the package
# manager, and sudo cannot prompt for a password in non-interactive runs
# (CI containers run as root and are unaffected). SKIP_DEP_INSTALL=1
# trusts the host to have the dependencies already.
# uml-test-progs uses the host's ip utility to bring up the guest loopback
# interface. Minimal containers can otherwise lack ::1 for lsm_cgroup.
if [ "${SKIP_DEP_INSTALL:-0}" = "1" ]; then
    info "SKIP_DEP_INSTALL=1 — assuming host build dependencies are installed."
    DISTRO_FAMILY="none"
fi

case "${DISTRO_FAMILY}" in
  debian)
    sudo_env apt-get update -qq
    sudo_env apt-get install -y \
        build-essential git bc flex bison kmod openssl \
        libelf-dev libssl-dev libdw-dev \
        pkg-config cmake ninja-build python3 \
        libcap-dev curl wget rsync zlib1g-dev \
        iproute2 iptables nftables keyutils fsverity ;;
  fedora)
    PKG_MGR="dnf"; command -v dnf >/dev/null 2>&1 || PKG_MGR="yum"
    if [ "${PKG_MGR}" = "dnf" ] &&
       (_is_like rhel || _is_like centos || _is_like rocky || _is_like almalinux); then
        sudo_env "${PKG_MGR}" install -y dnf-plugins-core || true
        sudo_env "${PKG_MGR}" config-manager --set-enabled crb >/dev/null 2>&1 ||
            sudo_env "${PKG_MGR}" config-manager --set-enabled powertools >/dev/null 2>&1 ||
            true
    fi
    # EL9+ containers preinstall curl-minimal, which conflicts with the full
    # curl package; --allowerasing lets dnf swap it out (yum lacks the flag).
    DNF_FLAGS=""
    [ "${PKG_MGR}" = "dnf" ] && DNF_FLAGS="--allowerasing"
    sudo_env "${PKG_MGR}" install -y ${DNF_FLAGS} \
        gcc gcc-c++ make git bc flex bison diffutils kmod openssl xz \
        elfutils-libelf-devel openssl-devel elfutils-devel \
        pkgconf-pkg-config cmake ninja-build python3 \
        libcap-devel curl wget rsync zlib-devel iproute ;;
  suse)
    sudo_env zypper install -y \
        gcc gcc-c++ make git bc flex bison diffutils kmod openssl xz \
        libelf-devel libopenssl-devel libdw-devel \
        pkg-config cmake ninja python3 \
        libcap-devel curl wget rsync zlib-devel iproute2 ;;
  arch)
    sudo_env pacman -Sy --noconfirm archlinux-keyring || true
    sudo_env pacman -Sy --noconfirm \
        base-devel git bc flex bison kmod \
        libelf openssl elfutils \
        pkgconf cmake ninja python \
        libcap curl wget rsync zlib iproute2 ;;
esac

# ------------------------------------------------------------------------------
# Build or download LLVM/Clang
# ------------------------------------------------------------------------------
if [ "${LLVM_NIGHTLY}" = "1" ]; then
    step "2/7  Installing pinned LLVM release ${LLVM_RELEASE_TAG}"
    REUSE_LLVM="${REUSE_LLVM}" REBUILD_LLVM="${REBUILD_LLVM}" DO_UPDATE="${DO_UPDATE}" \
        bash "${SCRIPT_DIR}/scripts/install_llvm.sh" "${LLVM_RELEASE_TAG}" "${WORKDIR}" "${LLVM_INSTALL}"
else
    step "2/7  Building LLVM/Clang (${LLVM_BRANCH} branch, BPF+X86 only)"
    info "This is the longest step — ~25 min on 8 cores, ~45 min on 4 cores."

    if [ ! -d "${LLVM_SRC}/.git" ]; then
        info "Cloning LLVM (shallow)..."
        git clone --depth=1 --branch "${LLVM_BRANCH}" "${LLVM_REPO}" "${LLVM_SRC}"
    elif [ "${DO_UPDATE}" = "1" ] || [ "${REBUILD_LLVM}" = "1" ] || \
         [ "$(git -C "${LLVM_SRC}" rev-parse HEAD)" != \
           "$(git -C "${LLVM_SRC}" rev-parse --verify "${LLVM_BRANCH}^{commit}" 2>/dev/null || true)" ]; then
        if ! git -C "${LLVM_SRC}" diff --quiet HEAD --; then
            echo "ERROR: LLVM source has local edits; refusing to change its revision." >&2
            exit 1
        fi
        info "Selecting LLVM source ref ${LLVM_BRANCH}..."
        git -C "${LLVM_SRC}" fetch --depth=1 origin "${LLVM_BRANCH}"
        git -C "${LLVM_SRC}" checkout --detach FETCH_HEAD
        REBUILD_LLVM=1
    fi

    LLVM_COMMIT=$(git -C "${LLVM_SRC}" rev-parse HEAD)
    info "LLVM HEAD: ${LLVM_COMMIT}"

    if ! clang_works || [ "${REBUILD_LLVM}" = "1" ] || [ "${DO_UPDATE}" = "1" ]; then
        # Use the previously built clang as the host compiler if available.
        # LLVM main requires GCC 12+; self-hosting avoids that dependency.
        LLVM_HOST_CC=()
        if clang_works; then
            info "Using previously built clang for self-hosted rebuild"
            LLVM_HOST_CC=(
                -DCMAKE_C_COMPILER="${CLANG}"
                -DCMAKE_CXX_COMPILER="${LLVM_INSTALL}/bin/clang++"
            )
            # Wipe build dir if the cached compiler differs (GCC → clang switch)
            if [ -f "${LLVM_BUILD}/CMakeCache.txt" ]; then
                CACHED_CC=$(grep "^CMAKE_C_COMPILER:" "${LLVM_BUILD}/CMakeCache.txt" | cut -d= -f2)
                if [ -n "${CACHED_CC}" ] && [ "${CACHED_CC}" != "${CLANG}" ]; then
                    info "Host compiler changed (${CACHED_CC} -> clang), wiping build dir..."
                    rm -rf "${LLVM_BUILD}"
                fi
            fi
        else
            host_cxx="${CXX:-c++}"
            host_cxx_version="$("${host_cxx}" -dumpfullversion -dumpversion 2>/dev/null | head -1 || true)"
            if "${host_cxx}" --version 2>/dev/null | head -1 | grep -Eq '(^| )g\+\+|GCC' &&
               [ "$(version_ge "${host_cxx_version:-0}" 12)" != "1" ]; then
                echo "ERROR: LLVM source build needs a working clang or GCC 12+." >&2
                echo "  Host C++ compiler: $("${host_cxx}" --version 2>/dev/null | head -1)" >&2
                echo "  Existing LLVM/Clang is not usable:" >&2
                print_clang_failure
                echo "Recovery options:" >&2
                echo "  - install GCC 12+ / newer libstdc++ and rerun with --llvm-source --rebuild-llvm" >&2
                echo "  - make a compatible clang available in ${LLVM_INSTALL}" >&2
                echo "  - pin/download a compatible LLVM prebuilt with LLVM_RELEASE_TAG=llvmorg-<ver> --rebuild-llvm" >&2
                exit 1
            fi
        fi

        if [ "${REBUILD_LLVM}" = "1" ]; then
            rm -rf "${LLVM_BUILD}"
        fi

        mkdir -p "${LLVM_BUILD}"

        cmake -S "${LLVM_SRC}/llvm" -B "${LLVM_BUILD}" \
            -G Ninja \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="${LLVM_INSTALL}" \
            "${LLVM_HOST_CC[@]}" \
            -DLLVM_TARGETS_TO_BUILD="BPF;X86" \
            -DLLVM_ENABLE_PROJECTS="clang;lld" \
            -DLLVM_ENABLE_RUNTIMES="" \
            -DLLVM_INCLUDE_TESTS=OFF \
            -DLLVM_INCLUDE_EXAMPLES=OFF \
            -DLLVM_INCLUDE_BENCHMARKS=OFF \
            -DLLVM_INCLUDE_DOCS=OFF \
            -DCLANG_INCLUDE_TESTS=OFF \
            -DCLANG_INCLUDE_DOCS=OFF \
            -DLLVM_ENABLE_ASSERTIONS=OFF \
            -DLLVM_ENABLE_ZLIB=ON \
            -DLLVM_ENABLE_TERMINFO=OFF \
            -DLLVM_ENABLE_LIBXML2=OFF \
            2>&1 | tail -5
        ninja -C "${LLVM_BUILD}" -j"$(nproc)" clang llc lld llvm-strip llvm-objcopy
        ninja -C "${LLVM_BUILD}" install
        rm -f "${LLVM_INSTALL}/.uml-llvm-release.json"
        info "Clang: $(clang_version_line)"
    else
        info "Clang already built — skipping. (Use --update to rebuild.)"
    fi
fi

# Record the compiler actually used, even when an unrelated source checkout exists.
LLVM_REQUESTED_REF="${LLVM_RELEASE_TAG}"
if [ "${LLVM_NIGHTLY}" != 1 ]; then
    LLVM_REQUESTED_REF="${LLVM_BRANCH}"
fi
LLVM_VERSION=$("${CLANG}" -dumpversion)
LLVM_COMMIT=$(clang_version_line | python3 -c 'import re,sys; s=sys.stdin.read().strip(); m=re.search(r"\b[0-9a-f]{40}\b",s); print(m.group(0) if m else s)')
LLVM_ARCHIVE_URL="unrecorded (existing or source-built compiler)"
LLVM_ARCHIVE_SHA256="unrecorded"
if [ -f "${LLVM_INSTALL}/.uml-llvm-release.json" ]; then
    LLVM_ARCHIVE_URL=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["archive_url"])' "${LLVM_INSTALL}/.uml-llvm-release.json")
    LLVM_ARCHIVE_SHA256=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["archive_sha256"])' "${LLVM_INSTALL}/.uml-llvm-release.json")
fi
LLVM_BUILD_ID=$(
    {
        printf '%s\n' "${LLVM_COMMIT}" "${LLVM_VERSION}" "${LLVM_ARCHIVE_SHA256}"
        sha256sum "${CLANG}" "${LLC}" "${LLVM_INSTALL}/bin/llvm-config" \
            "${LLVM_INSTALL}/bin/llvm-strip" "${LLVM_INSTALL}/bin/llvm-objcopy" | cut -d ' ' -f1
    } | sha256sum | cut -d ' ' -f1
)
info "Clang: $(clang_version_line)"

# ------------------------------------------------------------------------------
# Build pahole from source
# ------------------------------------------------------------------------------
step "3/7  Building pahole ${PAHOLE_TAG}"
PAHOLE_REPO="${PAHOLE_REPO}" PAHOLE_TAG="${PAHOLE_TAG}" REBUILD_PAHOLE="${REBUILD_PAHOLE}" \
    bash "${SCRIPT_DIR}/scripts/build_pahole.sh" "${PAHOLE_SRC}" "${PAHOLE_BUILD}" "${PAHOLE_INSTALL}"
PAHOLE_SOURCE_COMMIT=$(git -C "${PAHOLE_SRC}" rev-parse HEAD)
PAHOLE_BUILD_ID=$(cat "${PAHOLE_INSTALL}/.uml-build-id")

# Verify pahole works before proceeding — a broken pahole causes silent
# kernel build failures (BTF disabled, PAHOLE_VERSION=0 warnings).
if ! "${PAHOLE_BIN}" --version >/dev/null 2>&1; then
    echo "ERROR: ${PAHOLE_BIN} failed to run. Shared library issue?"
    echo "       Try removing ${PAHOLE_BUILD} and ${PAHOLE_INSTALL} and re-running."
    exit 1
fi

# ------------------------------------------------------------------------------
# Clone / update bpf-next
# ------------------------------------------------------------------------------
step "4/7  Fetching bpf-next kernel (${KERNEL_BRANCH})"

if [ ! -d "${LINUX_DIR}/.git" ]; then
    info "Cloning bpf-next (shallow)..."
    git clone --depth=1 --branch "${KERNEL_BRANCH}" "${KERNEL_REPO}" "${LINUX_DIR}"
elif [ "${DO_UPDATE}" = "1" ]; then
    info "Updating bpf-next to latest ${KERNEL_BRANCH}..."
    git -C "${LINUX_DIR}" fetch --depth=1 origin "${KERNEL_BRANCH}"
    git -C "${LINUX_DIR}" reset --hard "origin/${KERNEL_BRANCH}"
fi

# ------------------------------------------------------------------------------
# bpf-next commit pinning.
#
# The pin file makes builds reproducible: CI and every developer build the
# same upstream commit, and corpus expectations cannot silently drift with
# the nightly bpf-next tip. --update is the explicit refresh verb: it moves
# the checkout to the branch tip and rewrites the pin file, and the pin bump
# is expected to be committed together with any corpus_manifest.json and
# patch-context updates the new tip requires.
# ------------------------------------------------------------------------------
PIN_FILE="${SCRIPT_DIR}/bpf-next-commit"
PINNED_SHA=""

if [ "${DO_UPDATE}" = "1" ] || [ ! -f "${PIN_FILE}" ]; then
    # Pin the upstream branch tip, never the local HEAD: the checkout may
    # already have the patch stack applied on top of the base commit.
    PINNED_SHA=$(git -C "${LINUX_DIR}" rev-parse "origin/${KERNEL_BRANCH}" 2>/dev/null ||
                 git -C "${LINUX_DIR}" rev-parse HEAD)
    printf '%s\n' "${PINNED_SHA}" > "${PIN_FILE}"
    info "Pinned bpf-next to ${PINNED_SHA} (commit ${PIN_FILE} with any manifest updates)"
else
    PINNED_SHA=$(tr -d '[:space:]' < "${PIN_FILE}")
    if ! git -C "${LINUX_DIR}" cat-file -e "${PINNED_SHA}^{commit}" 2>/dev/null; then
        info "Fetching pinned bpf-next commit ${PINNED_SHA}..."
        # kernel.org's git frontends are load-balanced and inconsistent:
        # only some allow fetching by SHA, and deepening a shallow clone
        # ("error processing shallow info") is also unreliable. Retry the
        # SHA fetch to land on a permissive frontend, tolerate every
        # fallback failing, and let the final cat-file gate decide.
        for _attempt in 1 2 3 4 5; do
            if git -C "${LINUX_DIR}" fetch --depth=1 origin "${PINNED_SHA}" 2>/dev/null; then
                break
            fi
            sleep 2
        done
        # The BPF CI's GitHub mirror serves reachable-SHA fetches reliably,
        # unlike the kernel.org frontends; prefer it over expensive deepening.
        git -C "${LINUX_DIR}" cat-file -e "${PINNED_SHA}^{commit}" 2>/dev/null ||
            git -C "${LINUX_DIR}" fetch --depth=1 \
                https://github.com/kernel-patches/bpf.git "${PINNED_SHA}" || true
        git -C "${LINUX_DIR}" cat-file -e "${PINNED_SHA}^{commit}" 2>/dev/null ||
            git -C "${LINUX_DIR}" fetch --depth=2000 origin "${KERNEL_BRANCH}" || true
        git -C "${LINUX_DIR}" cat-file -e "${PINNED_SHA}^{commit}" 2>/dev/null ||
            git -C "${LINUX_DIR}" fetch --unshallow origin "${KERNEL_BRANCH}" || true
        git -C "${LINUX_DIR}" cat-file -e "${PINNED_SHA}^{commit}" 2>/dev/null || {
            echo "ERROR: pinned bpf-next commit ${PINNED_SHA} is not reachable." >&2
            echo "  Refresh the pin with: ./build.sh --update" >&2
            exit 1
        }
    fi
    git -C "${LINUX_DIR}" reset --hard "${PINNED_SHA}" >/dev/null
    info "Using pinned bpf-next commit ${PINNED_SHA}"
fi

KERNEL_COMMIT=$(git -C "${LINUX_DIR}" rev-parse --short HEAD)
KERNEL_VERSION=$(make -C "${LINUX_DIR}" -s kernelversion 2>/dev/null || echo "unknown")
info "bpf-next: ${KERNEL_COMMIT}  (${KERNEL_VERSION})"

# ------------------------------------------------------------------------------
# Apply UML BPF compatibility patches
# ------------------------------------------------------------------------------
# Patches are stored in ordered subdirectories under patches/ next to this
# script, in git format-patch format. They are applied with 'git am' after
# kernel checkout.
#
# We intentionally detect "already applied" by checking whether the patch
# reverses cleanly against the current tree, not by matching commit subjects.
# Patch subjects changed over time as patches were merged/squashed, and subject
# matching causes stale build trees to mis-detect partially updated patch sets.
PATCHES_DIR="${SCRIPT_DIR}/patches"
PATCH_STACK_DIRS=(
    "${PATCHES_DIR}/uml-veristat"
    "${PATCHES_DIR}/bpf-selftests-uml"
    "${PATCHES_DIR}/test-coverage"
)
# The test-coverage dir carries the coverage campaign's upstream-destined
# material: coverage-driven selftests, selftests build-dependency fixes, and
# the gcov instrumentation markers. It is always applied; the gcov markers
# are inert unless CONFIG_GCOV_KERNEL is enabled (UML_GCOV_BUILD=1 flavor).

collect_patch_files() {
    PATCH_FILES=()

    local dir patch
    if [ -d "${PATCHES_DIR}/uml-veristat" ] || [ -d "${PATCHES_DIR}/bpf-selftests-uml" ]; then
        for dir in "${PATCH_STACK_DIRS[@]}"; do
            [ -d "${dir}" ] || continue
            for patch in "${dir}"/*.patch; do
                [ -f "${patch}" ] || continue
                PATCH_FILES+=("${patch}")
            done
        done
    else
        for patch in "${PATCHES_DIR}"/*.patch; do
            [ -f "${patch}" ] || continue
            PATCH_FILES+=("${patch}")
        done
    fi
}

patch_rel_path() {
    local patch="$1"
    local rel="${patch#${PATCHES_DIR}/}"

    if [ "${rel}" = "${patch}" ]; then
        rel="${patch##*/}"
    fi
    printf '%s\n' "${rel}"
}

should_skip_patch() {
    local patch_name="$1"
    local patch_base="${patch_name##*/}"
    local skip
    for skip in "${SKIP_PATCHES[@]}"; do
        [ -n "${skip}" ] || continue
        if [[ "${patch_name}" == "${skip}"* || "${patch_base}" == "${skip}"* ]]; then
            return 0
        fi
    done
    return 1
}
if [ -d "${PATCHES_DIR}" ]; then
    # The pinned commit is the canonical clean base for patch application;
    # fall back to the branch tip only when no pin is in play.
    UPSTREAM_REF="${PINNED_SHA:-origin/${KERNEL_BRANCH}}"
    if ! git -C "${LINUX_DIR}" rev-parse --verify "${UPSTREAM_REF}" >/dev/null 2>&1; then
        UPSTREAM_REF="HEAD"
    fi

    CURRENT_HEAD=$(git -C "${LINUX_DIR}" rev-parse HEAD)
    UPSTREAM_HEAD=$(git -C "${LINUX_DIR}" rev-parse "${UPSTREAM_REF}")
    if [ "${CURRENT_HEAD}" != "${UPSTREAM_HEAD}" ] || \
       [ -n "$(git -C "${LINUX_DIR}" status --porcelain)" ]; then
        info "Resetting kernel tree to clean upstream state before applying patches..."
        git -C "${LINUX_DIR}" am --abort >/dev/null 2>&1 || true
        git -C "${LINUX_DIR}" reset --hard "${UPSTREAM_REF}"
        git -C "${LINUX_DIR}" clean -fd
        KERNEL_TREE_CHANGED=1
        KERNEL_COMMIT=$(git -C "${LINUX_DIR}" rev-parse --short HEAD)
        KERNEL_VERSION=$(make -C "${LINUX_DIR}" -s kernelversion 2>/dev/null || echo "unknown")
        info "Reset kernel tree to ${KERNEL_COMMIT}  (${KERNEL_VERSION})"
    fi

    if [ "${APPLY_PATCHES}" = "1" ]; then
        # Configure a git identity in the kernel tree if not already set
        git -C "${LINUX_DIR}" config user.email "uml-veristat@build" 2>/dev/null || true
        git -C "${LINUX_DIR}" config user.name  "uml-veristat build"  2>/dev/null || true

        collect_patch_files
        if [ "${#PATCH_FILES[@]}" -eq 0 ]; then
            warn "No patch files found in ${PATCHES_DIR}"
        fi

        for patch in "${PATCH_FILES[@]}"; do
            patch_rel="$(patch_rel_path "${patch}")"
            if should_skip_patch "${patch_rel}"; then
                info "Skipping patch by request: ${patch_rel}"
                continue
            fi
            if git -C "${LINUX_DIR}" apply --check --reverse "${patch}" >/dev/null 2>&1; then
                info "Patch already applied — skipping: ${patch_rel}"
            else
                info "Applying patch: ${patch_rel}"
                if ! git -C "${LINUX_DIR}" am --whitespace=nowarn "${patch}"; then
                    warn "Plain git am failed for ${patch_rel}; retrying with --3way"
                    git -C "${LINUX_DIR}" am --abort >/dev/null 2>&1 || true
                    git -C "${LINUX_DIR}" am --3way --whitespace=nowarn "${patch}"
                fi
                KERNEL_TREE_CHANGED=1
            fi
        done
    else
        info "Clean mode: leaving kernel tree at upstream state and skipping local patch stack."
    fi
fi

# ------------------------------------------------------------------------------
# Configure the UML kernel
# ------------------------------------------------------------------------------
step "5/7  Configuring UML kernel"

cd "${LINUX_DIR}"

if [ ! -f .config ]; then
    make ARCH=um defconfig
fi

CONFIG_ARGS=(
    --enable  BPF
    --enable  BPF_SYSCALL
    --enable  BPF_JIT
    # test_bpffs expects built-in map and program iterators.
    --enable  BPF_PRELOAD
    --enable  BPF_PRELOAD_UMD
    # libbpf_probe_prog_types and link_create_log probe LIRC_MODE2.
    --enable  RC_CORE
    --enable  LIRC
    --enable  BPF_LIRC_MODE2
    # bpf_mod_race and tramp_prog_detach coordinate via userfaultfd.
    --enable  USERFAULTFD
    # verifier_btf_array_access needs struct vring_used in kernel BTF.
    --enable  VIRTIO_UML
    --disable BPF_JIT_ALWAYS_ON
    --enable  CGROUPS
    --enable  CGROUP_BPF
    --enable  CGROUP_NET_CLASSID
    --enable  CGROUP_NET_PRIO
    # namespace selftests: current_pid_tgid needs PID_NS, token and the
    # userns-based tests need USER_NS (NET/UTS/IPC_NS are already on)
    --enable  PID_NS
    --enable  USER_NS
    # select_reuseport writes net.ipv4.tcp_syncookies/tcp_fastopen
    --enable  SYN_COOKIES
    --enable  NET
    --enable  INET
    --enable  IPV6
    # tc_tunnel creates a SIT device without a guest module loader.
    --enable  IPV6_SIT
    --enable  NETFILTER
    --enable  NETFILTER_INGRESS
    --enable  NET_FOU
    --enable  NF_CONNTRACK
    --enable  NF_TABLES
    --enable  NF_FLOW_TABLE
    # bpf_nf and xdp_flowtable shell out to iptables-legacy/nft, which come
    # from hostfs — on hosts that have them (CI runners) the tests really
    # run, so the guest kernel needs the whole legacy-xtables + nft-family
    # set from tools/testing/selftests/bpf/config; without it they fail
    # with "iptables or kernel needs to be upgraded" / EINVAL on add table.
    --enable  NETFILTER_XTABLES
    --enable  NETFILTER_XTABLES_LEGACY
    --enable  NETFILTER_XT_CONNMARK
    --enable  NETFILTER_XT_MATCH_STATE
    --enable  NETFILTER_XT_TARGET_CT
    --enable  IP_NF_IPTABLES
    --enable  IP_NF_IPTABLES_LEGACY
    --enable  IP_NF_FILTER
    --enable  IP_NF_RAW
    --enable  IP_NF_TARGET_SYNPROXY
    --enable  IP6_NF_IPTABLES
    --enable  IP6_NF_IPTABLES_LEGACY
    --enable  IP6_NF_FILTER
    --enable  NF_CONNTRACK_ZONES
    --enable  NF_TABLES_INET
    --enable  NF_TABLES_NETDEV
    --enable  NF_TABLES_IPV4
    --enable  NF_TABLES_IPV6
    --enable  NF_FLOW_TABLE_INET
    # xdp_flowtable's "nft add rule ... flow add @f" is the nft flow-offload
    # expression, a separate symbol from the NF_FLOW_TABLE core.
    --enable  NFT_FLOW_OFFLOAD
    --enable  DEBUG_INFO
    --enable  DEBUG_INFO_BTF
    --enable  PAHOLE_HAS_SPLIT_BTF
    --enable  DEBUG_FS
    --enable  SECURITY
    # BPF LSM socket hooks, audit_rule_known and tmpfs security/user xattrs.
    --enable  SECURITY_NETWORK
    --enable  AUDIT
    --enable  TMPFS_XATTR
    --enable  SECURITYFS
    --enable  KEYS
    --enable  ASYMMETRIC_KEY_TYPE
    --enable  ASYMMETRIC_PUBLIC_KEY_SUBTYPE
    --enable  X509_CERTIFICATE_PARSER
    --enable  PKCS7_MESSAGE_PARSER
    --enable  SYSTEM_TRUSTED_KEYRING
    # SYSTEM_DATA_VERIFICATION is def_bool n with no prompt — enabling it
    # directly is a silent no-op under olddefconfig; it must be selected.
    # MODULE_SIG (from the official selftests config) selects it via
    # MODULE_SIG_FORMAT, and the kernel-side pkcs7 verification it brings
    # is what signed light skeletons (fentry_test/fexit_test/fentry_fexit
    # lskels, signed_loader, verify_pkcs7_sig) need at prog-load time.
    --enable  MODULE_SIG
    --enable  SYSTEM_DATA_VERIFICATION
    --set-str SYSTEM_TRUSTED_KEYS ""
    --enable  CRYPTO
    --enable  CRYPTO_RSA
    # test_progs registers an asymmetric session key at startup; verifying
    # the key's X.509 signature instantiates pkcs1(rsa,sha256), which needs
    # the sha256 shash in addition to RSA and the crypto manager.
    --enable  CRYPTO_SHA256
    # XFRM_INTERFACE alone was silently dropped by olddefconfig for lack of
    # its XFRM_USER dependency; enable the chain explicitly so the xfrm BPF
    # kfunc types (bpf_xfrm_state etc.) actually land in the kernel BTF.
    --enable  XFRM
    --enable  XFRM_ALGO
    --enable  XFRM_USER
    --enable  XFRM_INTERFACE
    # Selftest families that only compile when their subsystem types exist
    # in vmlinux.h: mptcp_sock/mptcp_subflow, lwt_misc/test_lwt_ip_encap,
    # test_bpf_nf (nf_conn.mark), and test_tunnel_kern (tunnel drivers).
    --enable  MPTCP
    --enable  MPTCP_IPV6
    --enable  LWTUNNEL
    --enable  LWTUNNEL_BPF
    --enable  NF_CONNTRACK_MARK
    --enable  NF_CONNTRACK_EVENTS
    --enable  NF_NAT
    --enable  NET_IPIP
    --enable  NET_IPGRE
    --enable  NET_IPGRE_DEMUX
    --enable  VXLAN
    --enable  GENEVE
    --enable  IPV6_GRE
    --enable  IPV6_TUNNEL
    --enable  FS_VERITY
    --enable  MEMCG
    --enable  NET_SCHED
    --enable  NET_SCH_INGRESS
    --enable  NET_SCH_BPF
    --enable  NET_CLS
    --enable  NET_CLS_ACT
    --enable  NET_CLS_BPF
    --enable  NET_ACT_BPF
    --enable  NET_ACT_MIRRED
    --enable  DUMMY
    --enable  TUN
    --enable  VETH
    --enable  TCP_CONG_ADVANCED
    --enable  TCP_CONG_CUBIC
    --enable  TCP_CONG_DCTCP
    # Network-env selftest family (task #5): every option below maps onto
    # failing test clusters and comes from the official selftests config
    # (tools/testing/selftests/bpf/config): netkit driver (tc_netkit_*),
    # stream parser + TLS + vsock (sockmap_*), policy routing + VRF (lwt
    # and vrf setups), VLAN offload (xdp_vlan_*), bonding (xdp_bonding),
    # tc classifiers/actions (tc_*), seg6/ioam6/FOU lwtunnels (lwt_*,
    # tc_tunnel), MPLS, ESP+crypto for xfrm/tunnel, BBR+MD5SIG
    # (setget_sockopt, bpf_tcp_ca), XSK diag, netdevsim.
    --enable  NETKIT
    --enable  BPF_STREAM_PARSER
    --enable  TLS
    --enable  VSOCKETS
    --enable  VSOCKETS_LOOPBACK
    --enable  IP_ADVANCED_ROUTER
    --enable  IP_MULTIPLE_TABLES
    --enable  IP_ROUTE_MULTIPATH
    --enable  IPV6_MULTIPLE_TABLES
    --enable  NET_L3_MASTER_DEV
    --enable  NET_VRF
    --enable  VLAN_8021Q
    --enable  BONDING
    --enable  NET_CLS_FLOWER
    --enable  NET_CLS_MATCHALL
    --enable  NET_CLS_CGROUP
    --enable  NET_ACT_GACT
    --enable  NET_ACT_SKBMOD
    --enable  NET_EMATCH
    --enable  NET_TC_SKB_EXT
    --enable  NET_SCH_FQ
    --enable  NET_SCH_FQ_CODEL
    --enable  NET_SCH_HTB
    --enable  IPV6_SEG6_LWTUNNEL
    --enable  IPV6_SEG6_BPF
    --enable  IPV6_IOAM6_LWTUNNEL
    --enable  NET_FOU_IP_TUNNELS
    --enable  IPV6_FOU_TUNNEL
    --enable  NET_IPGRE_BROADCAST
    --enable  IPV6_ROUTER_PREF
    --enable  IPV6_ROUTE_INFO
    --enable  IPV6_SUBTREES
    --enable  IPV6_MIP6
    --enable  MPLS
    --enable  MPLS_ROUTING
    --enable  MPLS_IPTUNNEL
    --enable  NET_MPLS_GSO
    --enable  INET_ESP
    --enable  XFRM_SUB_POLICY
    --enable  CRYPTO_AES
    --enable  CRYPTO_HMAC
    # tunnel installs an XFRM state using hmac(sha1).
    --enable  CRYPTO_SHA1
    --enable  CRYPTO_SEQIV
    --enable  CRYPTO_USER_API_HASH
    --enable  CRYPTO_USER_API_SKCIPHER
    --enable  TCP_CONG_BBR
    --enable  TCP_MD5SIG
    --enable  XDP_SOCKETS_DIAG
    --enable  NETDEVSIM
    --enable  NETFILTER_XT_MATCH_BPF
    --enable  NETFILTER_XT_MATCH_STATISTIC
    --enable  SMP
    --set-val NR_CPUS 8
    --enable  KALLSYMS_ALL
    --enable  XDP_SOCKETS
    # Software perf events (patch 0018) + the relaxed BPF_EVENTS (patch
    # 0019) give UML real tracepoint/raw_tp BPF support; FTRACE_SYSCALLS
    # provides the syscall tracepoints many selftests attach to, and
    # BPF_LSM becomes available once BPF_EVENTS exists.
    --enable  PERF_EVENTS
    --enable  FTRACE_SYSCALLS
    --enable  BPF_LSM
    # Patch 0020 brings DYNAMIC_FTRACE with direct calls to UML — the
    # foundation for fentry/fexit/fmod_ret/LSM BPF trampoline attach.
    # Graph/stack tracers and the profiler are untested on UML; keep
    # them off until they earn their way in.
    --enable  FUNCTION_TRACER
    --enable  DYNAMIC_FTRACE
    --disable FUNCTION_GRAPH_TRACER
    --disable STACK_TRACER
    --disable FUNCTION_PROFILER
)

# Optional kmemleak build flavor (UML_KMEMLEAK_BUILD=1): ~2x guest runtime,
# used by the kmemleak CI job and UML_KMEMLEAK=1 wrapper runs — see
# docs/kmemleak-feasibility.md. The explicit --disable in the default branch
# matters: .config persists across runs, so a previous kmemleak build would
# otherwise silently keep its 2x overhead.
if [ "${UML_KMEMLEAK_BUILD:-0}" = "1" ]; then
    CONFIG_ARGS+=(
        --enable  DEBUG_KMEMLEAK
        --disable DEBUG_KMEMLEAK_DEFAULT_OFF
        --set-val DEBUG_KMEMLEAK_MEM_POOL_SIZE 40000
        --disable DEBUG_KMEMLEAK_AUTO_SCAN
    )
else
    CONFIG_ARGS+=( --disable DEBUG_KMEMLEAK )
fi

# Optional BPF-coverage flavor (UML_GCOV_BUILD=1): patch 0022 marks the BPF
# subsystem dirs for gcov, so only they are instrumented. Collect and report
# with scripts/bpf_coverage.py. Same persistent-.config hygiene as kmemleak.
if [ "${UML_GCOV_BUILD:-0}" = "1" ]; then
    CONFIG_ARGS+=( --enable GCOV_KERNEL --disable GCOV_PROFILE_ALL )
else
    CONFIG_ARGS+=( --disable GCOV_KERNEL )
fi
scripts/config "${CONFIG_ARGS[@]}"

# Re-run olddefconfig to resolve any new dependencies introduced above.
make ARCH=um PAHOLE="${PAHOLE_BIN}" olddefconfig
info "Kernel configured: $(grep "^CONFIG_BPF_SYSCALL=y" .config && echo BPF_SYSCALL enabled)"

# ------------------------------------------------------------------------------
# Optional compiler caching (UML_BUILD_CCACHE=1, used by the CI gate)
# ------------------------------------------------------------------------------
# gcc/cc are intercepted with PATH masquerade symlinks. clang is invoked by
# absolute path everywhere (so masquerade cannot catch it) and is checked
# with [ -x ] and $(shell ...) probes (so a multi-word "ccache clang" value
# would break) — a one-line wrapper script keeps it a single executable.
if [ "${UML_BUILD_CCACHE:-0}" = "1" ]; then
    if command -v ccache >/dev/null 2>&1; then
        CCACHE_MASQ="${WORKDIR}/ccache-bin"
        mkdir -p "${CCACHE_MASQ}"
        for tool in gcc cc g++ c++; do
            ln -sf "$(command -v ccache)" "${CCACHE_MASQ}/${tool}"
        done
        printf '#!/bin/sh\nexec ccache %q "$@"\n' "${CLANG}" \
            > "${CCACHE_MASQ}/clang-cached"
        chmod +x "${CCACHE_MASQ}/clang-cached"
        CLANG="${CCACHE_MASQ}/clang-cached"
        export PATH="${CCACHE_MASQ}:${PATH}"
        info "ccache enabled: $(ccache --version | head -1) (dir: ${CCACHE_DIR:-default})"
    else
        warn "UML_BUILD_CCACHE=1 but ccache is not installed; building without it."
    fi
fi

# ------------------------------------------------------------------------------
# Build the UML kernel
# ------------------------------------------------------------------------------
step "6/7  Building UML kernel"

# A config-only upgrade leaves the patched tree unchanged. Compare the
# resolved config with the last successful build before reusing its binaries.
KERNEL_CONFIG_STAMP="${WORKDIR}/kernel-config-id"
KERNEL_CONFIG_ID=$(sha256sum .config | cut -d ' ' -f1)
if [ ! -f "${KERNEL_CONFIG_STAMP}" ] || [ "$(cat "${KERNEL_CONFIG_STAMP}")" != "${KERNEL_CONFIG_ID}" ]; then
    info "Kernel configuration changed — rebuilding UML, selftests and modules."
    REBUILD_KERNEL=1
    REBUILD_SELFTESTS=1
fi

# Kbuild does not depend on the contents of the pahole executable. Relink
# vmlinux and the test modules when its source/patch identity changes. Keep
# this stamp pending until modules are built too, so interrupted runs retry.
KERNEL_PAHOLE_STAMP="${WORKDIR}/kernel-pahole-build-id"
if [ "${REBUILD_PAHOLE}" = "1" ] || [ ! -f "${KERNEL_PAHOLE_STAMP}" ] || \
   [ "$(cat "${KERNEL_PAHOLE_STAMP}")" != "${PAHOLE_BUILD_ID}" ]; then
    info "pahole identity changed — regenerating kernel and test-module BTF."
    rm -f "${LINUX_DIR}/vmlinux.unstripped"
    REBUILD_KERNEL=1
    REBUILD_TESTMOD=1
    REBUILD_SELFTESTS=1
fi

# Check if UML binary already exists, unless rebuilding or updating
UML_BINARY=""
for candidate in linux vmlinux; do
    if [ -x "${LINUX_DIR}/${candidate}" ]; then
        UML_BINARY="${LINUX_DIR}/${candidate}"
        break
    fi
done

if [ -z "${UML_BINARY}" ] || [ "${REBUILD_KERNEL}" = "1" ] || [ "${DO_UPDATE}" = "1" ] || [ "${KERNEL_TREE_CHANGED}" = "1" ]; then
    info "Building UML kernel..."
    make ARCH=um PAHOLE="${PAHOLE_BIN}" -j"$(nproc)"
    KERNEL_BUILT_THIS_RUN=1
    
    # Re-detect UML binary after build
    UML_BINARY=""
    for candidate in linux vmlinux; do
        if [ -x "${LINUX_DIR}/${candidate}" ]; then
            UML_BINARY="${LINUX_DIR}/${candidate}"
            break
        fi
    done
else
    info "UML kernel already built — skipping. (Use --rebuild-kernel to rebuild.)"
fi

[ -n "${UML_BINARY}" ] || { echo "UML kernel binary not found after build"; exit 1; }
info "UML kernel: ${UML_BINARY} ($(ls -lh "${UML_BINARY}" | awk '{print $5}'))"

# ------------------------------------------------------------------------------
# Build veristat and BPF selftests from the bpf-next tree.
#
# The selftests Makefile requires three things we must provide explicitly:
#   CLANG       — our freshly built clang (for compiling .bpf.o files)
#   BPFTOOL     — bpftool binary (used to generate vmlinux.h and skeletons)
#   VMLINUX_BTF — the UML kernel binary (contains BTF, used by bpftool)
#
# bpftool is built first from tools/bpf/bpftool/ in the same tree.
# ARCH=x86_64 is required because selftests are host userspace binaries,
# not UML guest code.
# ------------------------------------------------------------------------------
step "7/7  Building bpftool, veristat and BPF selftests"

mkdir -p "${SELFTESTS_OUTPUT}"

# Relocation guard: %.test.d dependency files record absolute paths. If the
# repo (or the output dir) moves, every recorded target/prerequisite edge
# silently detaches and make keeps linking stale test objects with no error
# (three-week ENOKEY debugging epic, 2026-07). Purge any dependency file
# whose recorded target no longer lives under the current output dir, along
# with its object, and force a selftests rebuild to regenerate them.
STALE_TEST_DEPS=0
while IFS= read -r -d '' dep; do
    if ! head -n1 "${dep}" | grep -qF "${SELFTESTS_OUTPUT}"; then
        rm -f "${dep}" "${dep%.d}.o"
        STALE_TEST_DEPS=$((STALE_TEST_DEPS + 1))
    fi
done < <(find "${SELFTESTS_OUTPUT}" -name '*.test.d' -print0 2>/dev/null)
if [ "${STALE_TEST_DEPS}" -gt 0 ]; then
    warn "Purged ${STALE_TEST_DEPS} relocated *.test.d/*.test.o pairs; forcing selftests rebuild."
    REBUILD_SELFTESTS=1
fi

# Export CLANG, LLC, and LLVM_CONFIG so that all sub-makes (including the
# feature-detection sub-make invoked by Makefile.feature) inherit them.
# Passing them only on the top-level make command line is not sufficient
# because Makefile.feature spawns a separate $(MAKE) subprocess for each
# feature test, and command-line overrides are not propagated to sub-makes
# unless they are also in the environment.
export CLANG="${CLANG}"
export LLC="${LLC}"
export LLVM_CONFIG="${LLVM_INSTALL}/bin/llvm-config"
export LLVM_STRIP="${LLVM_INSTALL}/bin/llvm-strip"

# Prebuilt LLVM releases dynamically link ld.lld against host libraries
# (e.g. libxml2.so.2) that newer distros no longer ship, even when clang
# itself runs fine. Fall back to a system linker when the prebuilt ld.lld
# cannot execute on this host.
BUILD_LD="${LLVM_INSTALL}/bin/ld.lld"
if ! "${BUILD_LD}" --version >/dev/null 2>&1; then
    if command -v ld.lld >/dev/null 2>&1 && ld.lld --version >/dev/null 2>&1; then
        BUILD_LD="$(command -v ld.lld)"
    else
        BUILD_LD="$(command -v ld)"
    fi
    warn "Prebuilt ld.lld cannot run on this host; using system linker: ${BUILD_LD}"
fi
export LD="${BUILD_LD}"

# Make does not reliably track compiler changes, including libarena objects
# emitted inside the source tree. Preserve the old comparison artifacts and
# start compiler-dependent outputs afresh when the actual tool identity changes.
LLVM_ARTIFACT_STAMP="${WORKDIR}/llvm-artifact-id${MODE_SUFFIX}"
if [ "${REBUILD_LLVM}" = "1" ] || [ ! -f "${LLVM_ARTIFACT_STAMP}" ] || \
   [ "$(cat "${LLVM_ARTIFACT_STAMP}")" != "${LLVM_BUILD_ID}" ]; then
    LLVM_ARTIFACT_ARCHIVE=$(mktemp -d "${WORKDIR}/previous-llvm-artifacts${MODE_SUFFIX}.XXXXXX")
    for output in "${BPFTOOL_OUTPUT}" "${SELFTESTS_OUTPUT}"; do
        if [ -d "${output}" ]; then
            mv "${output}" "${LLVM_ARTIFACT_ARCHIVE}/$(basename "${output}")"
        fi
        mkdir -p "${output}"
    done
    LIBARENA_DIR="${SELFTESTS_DIR}/libarena"
    if [ -d "${LIBARENA_DIR}" ]; then
        mkdir -p "${LLVM_ARTIFACT_ARCHIVE}/libarena"
        for output in "${LIBARENA_DIR}"/*.bpf.o "${LIBARENA_DIR}"/*.bpf.d \
                      "${LIBARENA_DIR}"/*.skel.h "${LIBARENA_DIR}"/*.linked*.o; do
            [ ! -f "${output}" ] || mv "${output}" "${LLVM_ARTIFACT_ARCHIVE}/libarena/"
        done
    fi
    rm -f "${LLVM_ARTIFACT_STAMP}"
    REBUILD_BPFTOOL=1
    REBUILD_SELFTESTS=1
    info "Compiler identity changed; previous artifacts retained at ${LLVM_ARTIFACT_ARCHIVE}"
fi

# --- 7a: build bpftool from the same tree ---
BPFTOOL_BIN="${BPFTOOL_OUTPUT}/bpftool"
mkdir -p "${BPFTOOL_OUTPUT}"

if [ ! -x "${BPFTOOL_BIN}" ] || [ "${DO_UPDATE}" = "1" ] || [ "${REBUILD_BPFTOOL}" = "1" ]; then
    info "Building bpftool from ${LINUX_DIR}/tools/bpf/bpftool/..."
    # The bpftool Makefile's default target is 'all', which produces
    # $(OUTPUT)bpftool.  We pass:
    #   OUTPUT      — directory where the binary (and intermediate objects) land
    #   CLANG       — our freshly built clang (for clang-bpf-co-re feature test)
    #   LLVM_CONFIG — our freshly built llvm-config (enables LLVM JIT disasm)
    make -C "${LINUX_DIR}/tools/bpf/bpftool" \
        OUTPUT="${BPFTOOL_OUTPUT}/" \
        CLANG="${CLANG}" \
        LLVM_CONFIG="${LLVM_INSTALL}/bin/llvm-config" \
        LLVM_STRIP="${LLVM_INSTALL}/bin/llvm-strip" \
        -j"$(nproc)" \
        all
else
    info "bpftool already built — skipping. (Use --update to rebuild.)"
fi

[ -x "${BPFTOOL_BIN}" ] || { echo "bpftool build failed"; exit 1; }
info "bpftool: ${BPFTOOL_BIN}"

# The selftests host helper rules use LLD for clang -fuse-ld independently
# of LD. Pass the validated linker to both so the fallback also covers them.

# --- 7b: build everything in the selftests directory ---
# Running plain 'make' (no explicit target) builds all test binaries,
# all BPF programs under progs/ (.bpf.o files), and all skeletons.
# We pass:
#   BPFTOOL      — our freshly built bpftool (for vmlinux.h + skeleton gen)
#   VMLINUX_BTF  — the UML kernel binary (contains BTF for vmlinux.h)
#   CLANG / LLC  — our freshly built clang/llc
#   TEST_KMODS=   — keep the host-arch selftests build from trying to build
#                  kernel modules; bpf_testmod.ko is built separately for UML.
#   SKIP_LLVM=1   — skip optional test_progs JIT disassembly support. Some
#                  nightly/source LLVM installs have usable clang/llc but
#                  incomplete llvm-config/libLLVM metadata, which otherwise
#                  breaks the final test_progs link.
VERISTAT_BIN="${SELFTESTS_OUTPUT}/veristat"
TEST_PROGS_BIN="${SELFTESTS_OUTPUT}/test_progs"

# KERNEL_TREE_CHANGED also forces this step: newly applied stack patches can
# touch selftests sources, and skipping the (incremental) make here would run
# tests against binaries built from the pre-patch tree.
if [ ! -x "${VERISTAT_BIN}" ] || [ ! -x "${TEST_PROGS_BIN}" ] || \
   [ "${DO_UPDATE}" = "1" ] || [ "${REBUILD_SELFTESTS}" = "1" ] || \
   [ "${KERNEL_TREE_CHANGED}" = "1" ]; then
    info "Building all BPF selftests (veristat, test_progs, .bpf.o progs)..."
    # -k plus BPF_STRICT_BUILD=0: keep going on errors so that
    # UML-incompatible or upstream-drifting selftests do not abort the whole
    # build. BPF_STRICT_BUILD=0 also lets the selftests Makefile skip failed BPF
    # objects/tests and link a partial test_progs binary for runtime triage.
    SELFTESTS_MAKE_STATUS=0
    make -C "${SELFTESTS_DIR}" \
        OUTPUT="${SELFTESTS_OUTPUT}/" \
        CLANG="${CLANG}" \
        LLC="${LLC}" \
        LD="${BUILD_LD}" \
        LLD="${BUILD_LD}" \
        BPFTOOL="${BPFTOOL_BIN}" \
        VMLINUX_BTF="${UML_BINARY}" \
        ARCH=x86_64 \
        TEST_KMODS= \
        SKIP_LLVM=1 \
        EXTRA_BPF_CFLAGS=-D__UML_PT_REGS__ \
        BPF_STRICT_BUILD=0 \
        -j"$(nproc)" \
        -k 2>&1 || SELFTESTS_MAKE_STATUS=$?
    if [ "${SELFTESTS_MAKE_STATUS}" -ne 0 ]; then
        warn "Selftests build completed with partial failures; continuing with the successfully built corpus."
        warn "Use scripts/report_coverage.py to validate the installed standalone corpus."
    fi
else
    info "Selftests already built — skipping. (Use --update to rebuild.)"
fi

[ -x "${VERISTAT_BIN}" ] || { echo "veristat build failed"; exit 1; }
info "veristat: ${VERISTAT_BIN}"
if [ -x "${TEST_PROGS_BIN}" ]; then
    info "test_progs: ${TEST_PROGS_BIN}"
else
    warn "test_progs was not linked; inspect the selftests build log for hard failures."
fi

BPF_OBJ_COUNT=$(find "${SELFTESTS_OUTPUT}" -name "*.bpf.o" 2>/dev/null | wc -l)
info "BPF object files built: ${BPF_OBJ_COUNT} files in ${SELFTESTS_OUTPUT}/"

# --- 7c: build BPF selftest modules for the UML kernel ---
# bpf_testmod.ko provides struct_ops types and kfuncs that many BPF selftest
# programs depend on. bpf_test_modorder_x/y.ko provide module-kfunc BTF for
# kfunc_module_order.bpf.o. These are built as external modules against the UML
# kernel tree (ARCH=um) so they run inside the UML guest.
# bpf_test_no_cfi.ko is used only at runtime by struct_ops_no_cfi.
TESTMOD_AVAILABLE=0
KEEP_INSTALLED_TESTMOD=0
TESTMOD_BUILD_FAILED=0

install_core_artifacts "pending"

TESTMOD_BUILD_NEEDED=0
if [ "${REBUILD_TESTMOD}" = "1" ] || \
   [ "${REBUILD_KERNEL}" = "1" ] || \
   [ "${DO_UPDATE}" = "1" ] || \
   [ "${KERNEL_BUILT_THIS_RUN}" = "1" ]; then
    TESTMOD_BUILD_NEEDED=1
elif ! all_test_kmods_in_tree; then
    if all_test_kmods_installed && [ -f "${SELFTESTS_OUTPUT}/bpf_test_no_cfi.ko" ]; then
        KEEP_INSTALLED_TESTMOD=1
        info "BPF selftest modules are missing from the build tree; keeping the installed copies."
    else
        TESTMOD_BUILD_NEEDED=1
    fi
fi

if [ "${TESTMOD_BUILD_NEEDED}" = "1" ]; then
    info "Building BPF selftest modules for UML: ${TEST_KMODS[*]}"
    remove_test_kmods_from_tree
    rm -f "${SELFTESTS_OUTPUT}/bpf_test_no_cfi.ko"
    # Ensure Module.symvers is up to date before building the module.
    # A quick incremental 'make ARCH=um' (no sources changed) regenerates
    # Module.symvers in ~30 seconds without recompiling anything.
    make -C "${LINUX_DIR}" ARCH=um PAHOLE="${PAHOLE_BIN}" -j"$(nproc)"
    TESTMOD_BUILD_STATUS=0
    TESTMOD_TARGETS=()
    for module in "${TEST_KMODS[@]}"; do
        TESTMOD_TARGETS+=("${module}.ko")
    done
    make -C "${LINUX_DIR}" ARCH=um PAHOLE="${PAHOLE_BIN}" \
        M="${SELFTESTS_DIR}/test_kmods" "${TESTMOD_TARGETS[@]}" 2>&1 || TESTMOD_BUILD_STATUS=$?
    if [ "${TESTMOD_BUILD_STATUS}" -ne 0 ]; then
        TESTMOD_BUILD_FAILED=1
        remove_test_kmods_from_tree
        if [ "${APPLY_PATCHES}" = "0" ]; then
            warn "BPF selftest modules did not build in clean mode; continuing without module-backed selftests."
        elif [ "${REBUILD_TESTMOD}" = "0" ] && [ "${KERNEL_BUILT_THIS_RUN}" = "0" ] && all_test_kmods_installed; then
            KEEP_INSTALLED_TESTMOD=1
            warn "BPF selftest module rebuild failed, but the UML kernel was not rebuilt; keeping installed modules."
        else
            warn "BPF selftest module build failed after core artifacts were installed."
        fi
    fi
else
    info "BPF selftest modules already available — skipping rebuild. (Use --rebuild-testmod to rebuild.)"
fi

if all_test_kmods_in_tree; then
    TESTMOD_AVAILABLE=1
    KEEP_INSTALLED_TESTMOD=0
    install -m 0644 "${SELFTESTS_DIR}/test_kmods/bpf_test_no_cfi.ko" "${SELFTESTS_OUTPUT}/"
    for module in "${TEST_KMODS[@]}"; do
        module_path="${SELFTESTS_DIR}/test_kmods/${module}.ko"
        info "${module}.ko: ${module_path} ($(ls -lh "${module_path}" | awk '{print $5}'))"
    done
elif [ "${KEEP_INSTALLED_TESTMOD}" = "1" ] && all_test_kmods_installed; then
    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        info "${module}.ko: reusing installed copy at ${INSTALL_DIR}/${module}.ko"
    done
else
    warn "BPF selftest modules are not available for the ${BUILD_FLAVOR} build."
fi

# ------------------------------------------------------------------------------
# Install artifacts
# ------------------------------------------------------------------------------
finalize_testmod_install

if [ "${TESTMOD_BUILD_FAILED}" = "1" ] && [ "${APPLY_PATCHES}" = "1" ] && [ "${KEEP_INSTALLED_TESTMOD}" = "0" ]; then
    echo "BPF selftest module build failed"
    exit 1
fi

if [ "${TESTMOD_BUILD_FAILED}" = "0" ]; then
    printf '%s\n' "${PAHOLE_BUILD_ID}" > "${KERNEL_PAHOLE_STAMP}"
    printf '%s\n' "${KERNEL_CONFIG_ID}" > "${KERNEL_CONFIG_STAMP}"
fi
if [ -x "${TEST_PROGS_BIN}" ]; then
    printf '%s\n' "${LLVM_BUILD_ID}" > "${LLVM_ARTIFACT_STAMP}"
fi

echo ""
info "Build complete!"
info ""
info "  UML kernel     : ${INSTALL_DIR}/linux"
info "  veristat       : ${INSTALL_DIR}/veristat"
if [ "${TESTMOD_AVAILABLE}" = "1" ]; then
    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        info "  ${module}.ko : ${INSTALL_DIR}/${module}.ko"
    done
elif [ "${KEEP_INSTALLED_TESTMOD}" = "1" ] && all_test_kmods_installed; then
    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        info "  ${module}.ko : ${INSTALL_DIR}/${module}.ko (reused)"
    done
else
    info "  BPF modules    : not available in ${BUILD_FLAVOR} build"
fi
info "  Selftests      : ${INSTALL_DIR}/selftests/ (${BPF_OBJ_COUNT} .bpf.o files)"
info "  Versions       : ${INSTALL_DIR}/version.txt"
info ""
# Pick a representative .bpf.o to show in the example
EXAMPLE_BPF=$(find "${SELFTESTS_OUTPUT}" -maxdepth 1 -name "verifier_*.bpf.o" 2>/dev/null | head -1 || true)
if [ -z "${EXAMPLE_BPF}" ]; then
    EXAMPLE_BPF=$(find "${SELFTESTS_OUTPUT}" -maxdepth 1 -name "*.bpf.o" 2>/dev/null | head -1 || true)
fi
if [ -z "${EXAMPLE_BPF}" ]; then
    EXAMPLE_BPF="${SELFTESTS_OUTPUT}/<prog>.bpf.o"
fi

info "Run uml-veristat to verify BPF programs:"
info "  # Verify a single selftest program:"
info "  uml-veristat ${EXAMPLE_BPF}"
info ""
info "  # Verify all selftest .bpf.o files at once:"
info "  uml-veristat ${SELFTESTS_OUTPUT}/*.bpf.o"
info ""
info "  # Show verifier log on failure (log level 1 or 2):"
info "  uml-veristat -l 1 ${EXAMPLE_BPF}"
info ""
info "  # Compare two versions of a program:"
info "  uml-veristat -C old.bpf.o new.bpf.o"
info ""
info "  # Load BPF selftest modules before veristat (auto-detected from install dir):"
info "  uml-veristat ${SELFTESTS_OUTPUT}/*.bpf.o"
info ""
info "  # Override module paths explicitly:"
info "  UML_MODULES=\"/path/to/bpf_testmod.ko /path/to/bpf_test_modorder_x.ko /path/to/bpf_test_modorder_y.ko\" uml-veristat ${SELFTESTS_OUTPUT}/*.bpf.o"
info ""
info "  # Disable module loading:"
info "  UML_MODULES=\"\" uml-veristat ${SELFTESTS_OUTPUT}/*.bpf.o"

# ------------------------------------------------------------------------------
# Optional: assemble distributable package (--package)
# ------------------------------------------------------------------------------
if [ "${DO_PACKAGE}" = "1" ]; then
    step "Packaging uml-veristat"

    HOST_ARCH="$(uname -m)"
    PKG_NAME="uml-veristat${MODE_SUFFIX}-${KERNEL_COMMIT}-${HOST_ARCH}"
    PKG_DIR="${WORKDIR}/${PKG_NAME}"
    PKG_TARBALL="${SCRIPT_DIR}/${PKG_NAME}.tar.gz"

    info "Assembling package: ${PKG_NAME}"
    rm -rf "${PKG_DIR}"
    mkdir -p "${PKG_DIR}"

    # --- Core binaries ---
    cp "${UML_BINARY}"         "${PKG_DIR}/linux"
    cp "${VERISTAT_BIN}"       "${PKG_DIR}/veristat"
    chmod +x "${PKG_DIR}/linux" "${PKG_DIR}/veristat"
    for module_src in "${TESTMOD_PACKAGE_SRCS[@]}"; do
        [ -f "${module_src}" ] && cp "${module_src}" "${PKG_DIR}/"
    done

    # --- Wrapper script ---
    cp "${SCRIPT_DIR}/uml-veristat" "${PKG_DIR}/uml-veristat"
    chmod +x "${PKG_DIR}/uml-veristat"

    # --- Kernel config used for this build ---
    cp "${LINUX_DIR}/.config" "${PKG_DIR}/kernel.config"

    # --- Full provenance record ---
    KERNEL_COMMIT_FULL=$(git -C "${LINUX_DIR}" rev-parse HEAD)
    LLVM_COMMIT_FULL="${LLVM_COMMIT}"
    cat > "${PKG_DIR}/version.txt" <<VEOF
Built:        $(date -u +"%Y-%m-%d %H:%M UTC")
Mode:         ${BUILD_FLAVOR}
Skipped:      ${SKIP_PATCHES_RAW}
Host arch:    ${HOST_ARCH}
Build distro: ${PRETTY_NAME:-${OS_ID:-unknown}}
bpf-next:     ${KERNEL_COMMIT_FULL}
bpf-next tag: ${KERNEL_VERSION}
LLVM:         ${LLVM_COMMIT_FULL}
LLVM requested ref: ${LLVM_REQUESTED_REF}
LLVM version: ${LLVM_VERSION}
LLVM archive: ${LLVM_ARCHIVE_URL}
LLVM archive sha256: ${LLVM_ARCHIVE_SHA256}
LLVM build id: ${LLVM_BUILD_ID}
pahole:       ${PAHOLE_TAG}
pahole source: ${PAHOLE_SOURCE_COMMIT}
pahole build id: ${PAHOLE_BUILD_ID}
bpf_test_modules: $(if [ "${#TESTMOD_PACKAGE_SRCS[@]}" -gt 0 ]; then autoload_test_kmod_files; else echo unavailable; fi)
VEOF

    # --- Package README ---
    cat > "${PKG_DIR}/README" <<'REOF'
uml-veristat — portable BPF verifier tool
==========================================

This package contains a self-contained uml-veristat installation.
It runs the BPF verifier from a specific bpf-next kernel commit
inside User-Mode Linux (UML), with no host kernel dependency.

Contents
--------
  uml-veristat    Wrapper script — the only file you need to run
  linux           UML kernel binary (bpf-next, BPF enabled)
  veristat        veristat binary (built from the same bpf-next tree)
  bpf_test*.ko    Optional BPF selftest modules (included when they build)
  kernel.config   Exact kernel config used for this build
  version.txt     Full provenance: git hashes, build date, host arch
  sha256sums      Integrity manifest for all included files

Usage
-----
  # Verify a BPF object file:
  ./uml-veristat prog.bpf.o

  # Pass any veristat flags verbatim:
  ./uml-veristat -l 2 prog.bpf.o
  ./uml-veristat -C old.bpf.o new.bpf.o

  # Use a custom kernel or veristat binary:
  UML_KERNEL=/path/to/linux ./uml-veristat prog.bpf.o
  VERISTAT=/path/to/veristat ./uml-veristat prog.bpf.o

The wrapper script looks for linux and veristat in the same directory
as itself first, then falls back to ~/.local/share/uml-veristat/.

See version.txt for the exact bpf-next commit this was built from.
To rebuild from source: https://github.com/mykola-lysenko/uml-veristat
REOF

    # --- SHA-256 integrity manifest ---
    SHA256_INPUTS=(linux veristat uml-veristat kernel.config)
    for module in "${AUTOLOAD_TEST_KMODS[@]}"; do
        if [ -f "${PKG_DIR}/${module}.ko" ]; then
            SHA256_INPUTS+=("${module}.ko")
        fi
    done
    (cd "${PKG_DIR}" && sha256sum "${SHA256_INPUTS[@]}" > sha256sums)

    # --- Create tarball ---
    tar -czf "${PKG_TARBALL}" -C "${WORKDIR}" "${PKG_NAME}"
    PKG_SIZE=$(ls -lh "${PKG_TARBALL}" | awk '{print $5}')

    info ""
    info "Package created: ${PKG_TARBALL} (${PKG_SIZE})"
    info "Contents:"
    tar -tzf "${PKG_TARBALL}" | sed 's/^/  /'
fi
