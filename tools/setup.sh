#!/usr/bin/env bash
set -euo pipefail

readonly MIN_RUST_MINOR=88
readonly LIBRARIES=(
  libyabridge-clap.so
  libyabridge-vst2.so
  libyabridge-vst3.so
  libyabridge-chainloader-clap.so
  libyabridge-chainloader-vst2.so
  libyabridge-chainloader-vst3.so
)
readonly HOST_FILES=(yabridge-host.exe yabridge-host.exe.so)
readonly HOST_32_FILES=(yabridge-host-32.exe yabridge-host-32.exe.so)
readonly REVISION_FILE=setup-revision

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
build_dir=$repo_dir/build-setup

assume_yes=false
dry_run=false
clean=false
install_deps=true
run_sync=true
uninstall=false
with_32bit=false
jobs=

usage() {
  cat <<EOF
Build this yabridge fork and set it up for the current user.

Usage: tools/setup.sh [options]

  -y, --yes          Do not ask for confirmation
  -n, --dry-run      Print the commands without running them
  -j, --jobs <n>     Number of parallel build jobs
      --with-32bit   Also build the bridge for 32-bit Windows plugins
      --clean        Rebuild from scratch, use this after upgrading Wine
      --no-deps      Do not install missing packages
      --no-sync      Do not register plugin directories or run yabridgectl sync
      --uninstall    Remove the files installed by this script
  -h, --help         Show this help
EOF
}

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
  exit 1
}

run() {
  if $dry_run; then
    printf '  '
    printf '%q ' "$@"
    printf '\n'
  else
    "$@"
  fi
}

as_root() {
  if [[ $EUID -eq 0 ]]; then
    run "$@"
  else
    $dry_run || command -v sudo >/dev/null || die "sudo is needed to install packages. Install them yourself and use --no-deps."
    run sudo "$@"
  fi
}

confirm() {
  if $assume_yes || $dry_run; then
    return 0
  fi
  [[ -t 0 ]] || die "Cannot ask for confirmation without a terminal, use --yes to continue."

  local answer
  read -r -p "$1 [y/N] " answer
  [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      -y | --yes) assume_yes=true ;;
      -n | --dry-run) dry_run=true ;;
      -j | --jobs)
        [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die "$1 needs a positive number."
        jobs=$2
        shift
        ;;
      --with-32bit) with_32bit=true ;;
      --clean) clean=true ;;
      --no-deps) install_deps=false ;;
      --no-sync) run_sync=false ;;
      --uninstall) uninstall=true ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "Unknown option '$1', see --help." ;;
    esac
    shift
  done
}

check_system() {
  [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die "Only x86_64 Linux is supported."
  [[ -z ${SUDO_USER:-} ]] || die "Run this as your normal user, it will use sudo where needed."
  [[ -n ${HOME:-} ]] || die "HOME is not set."
}

check_conflicts() {
  local found resolved
  while IFS= read -r found; do
    resolved=$(readlink -m "$found")
    if [[ $resolved != "$(readlink -m "$install_dir")"/* ]]; then
      die "Another copy of yabridge at '$found' would take precedence. Remove it, or its distro package, first."
    fi
  done < <(type -ap yabridge-host.exe yabridge-host-32.exe || true)
}

detect_package_manager() {
  local manager
  for manager in apt-get dnf zypper pacman; do
    if command -v "$manager" >/dev/null; then
      echo "$manager"
      return
    fi
  done
}

rust_is_recent() {
  local version
  version=$("$@" --version 2>/dev/null) || return 1
  [[ $version =~ ([0-9]+)\.([0-9]+) ]] || return 1
  ((BASH_REMATCH[1] > 1 || BASH_REMATCH[2] >= MIN_RUST_MINOR))
}

find_cargo() {
  local rustup
  cargo=()
  if rust_is_recent cargo; then
    cargo=(cargo)
  elif [[ -x $HOME/.cargo/bin/cargo ]] && rust_is_recent "$HOME/.cargo/bin/cargo"; then
    cargo=("$HOME/.cargo/bin/cargo")
  elif rustup=$(command -v rustup) && rust_is_recent "$rustup" run stable cargo; then
    cargo=("$rustup" run stable cargo)
  else
    return 1
  fi
}

missing_tools() {
  local tool library
  for tool in git g++ meson ninja pkg-config wine wineg++; do
    command -v "$tool" >/dev/null || echo "$tool"
  done
  if command -v pkg-config >/dev/null; then
    for library in xcb dbus-1; do
      pkg-config --exists "$library" || echo "$library"
    done
  fi
}

can_build_32bit() {
  local directory result=0
  directory=$(mktemp -d)
  echo '#include <string>
#include <windows.h>
extern "C" void* xcb_connect(const char*, int*);
int main() { return xcb_connect(nullptr, nullptr) == nullptr; }' >"$directory/test.cpp"
  wineg++ -m32 -DNOMINMAX "$directory/test.cpp" -o "$directory/test.exe" -lxcb >/dev/null 2>&1 || result=1
  rm -rf "$directory"
  return $result
}

apt_wine_packages() {
  local branch
  for branch in stable staging devel; do
    if [[ $(dpkg-query -W -f='${Status}' "wine-$branch" 2>/dev/null) == *"ok installed" ]]; then
      echo "wine-$branch-dev"
      return
    fi
  done
  echo wine wine64 wine64-tools libwine-dev
}

install_packages() {
  local manager packages=()
  manager=$(detect_package_manager)

  case $manager in
    apt-get)
      read -r -a packages <<<"$(apt_wine_packages)"
      packages+=(build-essential git meson ninja-build pkg-config libxcb1-dev libdbus-1-dev)
      if ! find_cargo && ! command -v cargo >/dev/null && ! command -v rustup >/dev/null; then
        packages+=(rustup)
      fi
      if $with_32bit; then
        packages+=(g++-multilib libxcb1-dev:i386)
        if [[ " ${packages[*]} " == *" libwine-dev "* ]]; then
          packages+=(wine32:i386 libwine-dev:i386)
        fi
      fi
      ;;
    dnf)
      packages=(gcc-c++ git meson ninja-build pkgconf-pkg-config wine-core wine-devel libxcb-devel dbus-devel)
      find_cargo || packages+=(cargo)
      if $with_32bit; then
        packages+=(glibc-devel.i686 libstdc++-devel.i686 libxcb-devel.i686 wine-core.i686 wine-devel.i686)
      fi
      ;;
    zypper)
      packages=(gcc-c++ git meson ninja pkgconf-pkg-config wine wine-devel libxcb-devel dbus-1-devel)
      find_cargo || packages+=(cargo)
      if $with_32bit; then
        packages+=(gcc-c++-32bit glibc-devel-32bit libxcb-devel-32bit wine-32bit wine-devel-32bit)
      fi
      ;;
    pacman)
      packages=(base-devel git meson ninja pkgconf libxcb dbus)
      command -v wineg++ >/dev/null || packages+=(wine)
      find_cargo || command -v rustup >/dev/null || packages+=(rust)
      if $with_32bit; then
        packages+=(lib32-gcc-libs lib32-glibc lib32-libxcb)
      fi
      ;;
    *) die "No supported package manager found. Install the dependencies from the readme's building section and use --no-deps." ;;
  esac

  info "These packages will be installed with $manager if they are missing:"
  printf '    %s\n' "${packages[*]}"
  confirm "Install them?" || die "Cancelled."

  case $manager in
    apt-get)
      if $with_32bit; then
        as_root dpkg --add-architecture i386
      fi
      as_root apt-get update
      as_root apt-get install -y "${packages[@]}"
      ;;
    dnf) as_root dnf install -y "${packages[@]}" ;;
    zypper) as_root zypper --non-interactive install "${packages[@]}" ;;
    pacman) as_root pacman -S --needed --noconfirm "${packages[@]}" ;;
  esac
}

prepare_dependencies() {
  local missing
  missing=$(missing_tools)
  if [[ -n $missing ]] || ! { find_cargo || command -v rustup >/dev/null; } ||
    { $with_32bit && ! can_build_32bit; }; then
    if $install_deps; then
      install_packages
      hash -r
    fi
  fi

  if $dry_run; then
    find_cargo || cargo=(cargo)
    return
  fi

  missing=$(missing_tools)
  [[ -z $missing ]] || die "Missing build dependencies: ${missing//$'\n'/, }"

  if ! find_cargo && command -v rustup >/dev/null; then
    info "Installing the stable Rust toolchain"
    rustup toolchain install stable --profile minimal
  fi
  find_cargo || die "Rust 1.$MIN_RUST_MINOR or newer is needed to build yabridgectl. Install it from https://rustup.rs and rerun this script."

  if $with_32bit && ! can_build_32bit; then
    die "Your Wine installation cannot build 32-bit programs. Rerun this without --with-32bit."
  fi
}

default_jobs() {
  local memory_gib by_memory by_cpu
  memory_gib=$(awk '/^MemAvailable:/ { print int($2 / 1048576) }' /proc/meminfo)
  by_memory=$((memory_gib / 2))
  by_cpu=$(nproc)
  ((by_memory >= 1)) || by_memory=1
  echo $((by_memory < by_cpu ? by_memory : by_cpu))
}

build() {
  local options=(--buildtype=release --unity=on --unity-size=1000 "-Dbitbridge=$with_32bit")

  if $clean; then
    run rm -rf "$build_dir"
  fi

  info "Building yabridge"
  if [[ -f $build_dir/meson-private/coredata.dat ]] && ! $clean; then
    run meson setup --reconfigure "$build_dir" "$repo_dir" "${options[@]}"
  else
    run meson setup "$build_dir" "$repo_dir" "--cross-file=$repo_dir/cross-wine.conf" "${options[@]}"
  fi
  run ninja -C "$build_dir" -j "${jobs:-$(default_jobs)}"

  info "Building yabridgectl"
  run "${cargo[@]}" build --release --locked --manifest-path "$repo_dir/Cargo.toml" --target-dir "$build_dir/cargo"
}

prepare_install_dir() {
  local backup
  if [[ -e $install_dir/yabridge-host.exe && ! -e $install_dir/$REVISION_FILE ]]; then
    backup=$install_dir.backup-$(date +%Y%m%d-%H%M%S)
    confirm "Replace the existing yabridge installation in '$install_dir'? It will be moved to '$backup'." || die "Cancelled."
    run mv "$install_dir" "$backup"
  fi
  run mkdir -p "$install_dir" "$bin_dir"
}

install_files() {
  local file files=("${LIBRARIES[@]}" "${HOST_FILES[@]}")
  if $with_32bit; then
    files+=("${HOST_32_FILES[@]}")
  else
    if [[ -e $install_dir/yabridge-host-32.exe ]]; then
      warn "Removing the old 32-bit bridge, use --with-32bit to keep it."
    fi
    for file in "${HOST_32_FILES[@]}"; do
      run rm -f "$install_dir/$file"
    done
  fi

  info "Installing to $install_dir"
  for file in "${files[@]}"; do
    run install -m755 "$build_dir/$file" "$install_dir/$file"
  done
  run install -m755 "$build_dir/cargo/release/yabridgectl" "$install_dir/yabridgectl"
  if ! $dry_run; then
    git -C "$repo_dir" describe --always --dirty >"$install_dir/$REVISION_FILE" 2>/dev/null ||
      echo unknown >"$install_dir/$REVISION_FILE"
  fi

  if [[ -e $bin_dir/yabridgectl && ! -L $bin_dir/yabridgectl ]]; then
    warn "'$bin_dir/yabridgectl' already exists and was left alone, it may be a different version."
  else
    run ln -sfn "$install_dir/yabridgectl" "$bin_dir/yabridgectl"
  fi
}

sync_plugins() {
  local prefix=${WINEPREFIX:-$HOME/.wine} directory
  run "$install_dir/yabridgectl" set "--path=$install_dir"

  for directory in \
    "Program Files/Steinberg/VstPlugins" \
    "Program Files/Common Files/VST3" \
    "Program Files/Common Files/CLAP"; do
    if [[ -d $prefix/drive_c/$directory ]]; then
      run "$install_dir/yabridgectl" add "$prefix/drive_c/$directory"
    fi
  done

  info "Setting up plugins"
  run "$install_dir/yabridgectl" sync
}

print_hints() {
  local memlock realtime prefix=${WINEPREFIX:-$HOME/.wine}
  memlock=$(ulimit -H -l)
  realtime=$(ulimit -H -r)
  if [[ $EUID -ne 0 && ($realtime == 0 || ($memlock != unlimited && $memlock -lt 262144)) ]]; then
    warn "Your user has no realtime privileges or a low memory locking limit. See the readme's performance tuning section."
  fi
  if [[ :$PATH: != *":$bin_dir:"* ]]; then
    warn "'$bin_dir' is not in your PATH, run yabridgectl as '$install_dir/yabridgectl' or add it."
  fi

  if $with_32bit && [[ -d $prefix/drive_c/windows && -z $(ls -A "$prefix/drive_c/windows/syswow64" 2>/dev/null) ]]; then
    warn "The Wine prefix in '$prefix' was created without 32-bit support, so 32-bit plugins in it will not load. Install them to a new Wine prefix instead."
  fi

  info "Done. After installing new plugins, run: yabridgectl sync"
  info "For plugins in other locations, first run: yabridgectl add <directory>"
}

remove_files() {
  local file
  [[ -e $install_dir/$REVISION_FILE ]] || die "No installation made by this script was found in '$install_dir'."
  confirm "Remove yabridge from '$install_dir'?" || die "Cancelled."

  if [[ $(readlink "$bin_dir/yabridgectl" || true) == "$install_dir/yabridgectl" ]]; then
    run rm -f "$bin_dir/yabridgectl"
  fi
  if [[ -x $install_dir/yabridgectl ]]; then
    run "$install_dir/yabridgectl" set --path-auto
  fi
  for file in "${LIBRARIES[@]}" "${HOST_FILES[@]}" "${HOST_32_FILES[@]}" yabridgectl "$REVISION_FILE"; do
    run rm -f "$install_dir/$file"
  done
  run rmdir --ignore-fail-on-non-empty "$install_dir"

  info "Removed. Bridged plugins in ~/.vst/yabridge, ~/.vst3/yabridge and ~/.clap/yabridge were left in place."
}

main() {
  parse_args "$@"
  check_system

  install_dir=${XDG_DATA_HOME:-$HOME/.local/share}/yabridge
  bin_dir=$HOME/.local/bin

  if $uninstall; then
    remove_files
    return
  fi

  check_conflicts
  prepare_dependencies
  build
  prepare_install_dir
  install_files
  if $run_sync; then
    sync_plugins
  fi
  print_hints
}

main "$@"
