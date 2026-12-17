#!/bin/sh
set -eu

version="latest"
install_dir=""
install_dir_set=0
repo="ericlitman/meatbox"
tmp_dir=""
dest_tmp=""

usage() {
  cat <<'EOF'
Usage: install.sh [--version <tag>] [--install-dir <dir>] [--repo <owner/name>] [--help]

Install a prebuilt meatbox binary after verifying its SHA-256 checksum.

Options:
  --version <tag>       Release tag to install (default: latest)
  --install-dir <dir>   Destination directory (default: $HOME/.local/bin)
  --repo <owner/name>   GitHub repository (default: ericlitman/meatbox)
  --help                Show this help text
EOF
}

die() {
  printf 'install.sh: %s\n' "$1" >&2
  exit 1
}

cleanup() {
  if [ -n "$dest_tmp" ] && [ -e "$dest_tmp" ]; then
    rm -f "$dest_tmp"
  fi
  dest_tmp=""
  if [ -n "$tmp_dir" ] && [ -d "$tmp_dir" ]; then
    rm -rf "$tmp_dir"
  fi
  tmp_dir=""
}

trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ $# -ge 2 ] || die "--version requires a value"
      version=$2
      shift 2
      ;;
    --version=*)
      version=${1#--version=}
      shift
      ;;
    --install-dir)
      [ $# -ge 2 ] || die "--install-dir requires a value"
      install_dir=$2
      install_dir_set=1
      shift 2
      ;;
    --install-dir=*)
      install_dir=${1#--install-dir=}
      install_dir_set=1
      shift
      ;;
    --repo)
      [ $# -ge 2 ] || die "--repo requires a value"
      repo=$2
      shift 2
      ;;
    --repo=*)
      repo=${1#--repo=}
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [ "$install_dir_set" -eq 0 ]; then
  [ -n "${HOME:-}" ] || die "HOME is unset; pass --install-dir"
  install_dir="$HOME/.local/bin"
fi

[ -n "$version" ] || die "--version must not be empty"
[ -n "$install_dir" ] || die "--install-dir must not be empty"

nl='
'
tab=$(printf '\t')
cr=$(printf '\r')

case "$version" in
  */*|*..*|*" "*|*"$tab"*|*"$nl"*|*"$cr"*)
    die "invalid --version: $version"
    ;;
esac

case "$repo" in
  */*/*|*..*|/*|*/|*" "*|*"$tab"*|*"$nl"*|*"$cr"*)
    die "invalid --repo: $repo"
    ;;
  */*)
    ;;
  *)
    die "invalid --repo: $repo"
    ;;
esac

os_raw=$(uname -s)
case "$os_raw" in
  Darwin) os="darwin" ;;
  Linux) os="linux" ;;
  *) die "unsupported operating system: $os_raw" ;;
esac

arch_raw=$(uname -m)
case "$arch_raw" in
  arm64|aarch64) arch="arm64" ;;
  x86_64|amd64) arch="x64" ;;
  *) die "unsupported architecture: $arch_raw" ;;
esac

archive="meatbox-${os}-${arch}.tar.gz"

if [ "$version" = "latest" ]; then
  base_url="https://github.com/${repo}/releases/latest/download"
else
  base_url="https://github.com/${repo}/releases/download/${version}"
fi

tmp_base=${TMPDIR:-/tmp}
tmp_base=${tmp_base%/}
tmp_dir=$(mktemp -d "${tmp_base:-/}/meatbox-install.XXXXXX")

download_https() {
  dir=$1
  command -v curl >/dev/null 2>&1 || return 1
  mkdir -p "$dir"
  curl -fsSL -o "$dir/$archive" "$base_url/$archive" || return 1
  curl -fsSL -o "$dir/SHA256SUMS.txt" "$base_url/SHA256SUMS.txt" || return 1
}

download_gh() {
  dir=$1
  command -v gh >/dev/null 2>&1 || return 1
  mkdir -p "$dir"
  if [ "$version" = "latest" ]; then
    gh release download --repo "$repo" --dir "$dir" --pattern "$archive" --pattern "SHA256SUMS.txt" >/dev/null || return 1
  else
    gh release download "$version" --repo "$repo" --dir "$dir" --pattern "$archive" --pattern "SHA256SUMS.txt" >/dev/null || return 1
  fi
  [ -f "$dir/$archive" ] && [ -f "$dir/SHA256SUMS.txt" ]
}

is_sha256_hex() {
  [ "${#1}" -eq 64 ] || return 1
  case "$1" in
    *[!0123456789abcdefABCDEF]*) return 1 ;;
  esac
  return 0
}

compute_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is installed"
  fi
}

dl_dir="$tmp_dir/https"
if ! download_https "$dl_dir"; then
  dl_dir="$tmp_dir/gh"
  if ! download_gh "$dl_dir"; then
    die "failed to download $archive and SHA256SUMS.txt from $repo ($version)"
  fi
fi

expected_hash=""
match_count=0
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%"$cr"}
  case "$line" in
    *"  $archive")
      expected_hash=${line%"  $archive"}
      match_count=$((match_count + 1))
      ;;
    *" *$archive")
      expected_hash=${line%" *$archive"}
      match_count=$((match_count + 1))
      ;;
    *" $archive")
      die "malformed checksum entry for $archive"
      ;;
  esac
done < "$dl_dir/SHA256SUMS.txt"

if [ "$match_count" -eq 0 ]; then
  die "missing checksum for $archive in SHA256SUMS.txt"
fi
if [ "$match_count" -gt 1 ]; then
  die "duplicate checksum entries for $archive in SHA256SUMS.txt"
fi
if ! is_sha256_hex "$expected_hash"; then
  die "malformed SHA-256 digest for $archive"
fi

expected_hash=$(printf '%s' "$expected_hash" | tr 'ABCDEF' 'abcdef')
actual_hash=$(compute_sha256 "$dl_dir/$archive")
if ! is_sha256_hex "$actual_hash"; then
  die "failed to compute SHA-256 digest for $archive"
fi
actual_hash=$(printf '%s' "$actual_hash" | tr 'ABCDEF' 'abcdef')

if [ "$actual_hash" != "$expected_hash" ]; then
  die "checksum mismatch for $archive (expected $expected_hash, got $actual_hash)"
fi

members=$(tar -tzf "$dl_dir/$archive") || die "failed to inspect $archive"
if [ "$members" != "meatbox" ]; then
  die "unexpected archive contents in $archive"
fi

extract_dir="$tmp_dir/extract"
mkdir -p "$extract_dir"
tar -xzf "$dl_dir/$archive" -C "$extract_dir" meatbox

staged="$extract_dir/meatbox"
if [ -L "$staged" ] || [ ! -f "$staged" ]; then
  die "extracted meatbox is not a regular file"
fi
chmod 0755 "$staged"

version_output=$("$staged" --version) || die "staged meatbox failed --version check"
[ -n "$version_output" ] || die "staged meatbox printed empty --version output"

mkdir -p "$install_dir"
dest_tmp=$(mktemp "$install_dir/.meatbox.XXXXXX")
cp "$staged" "$dest_tmp"
chmod 0755 "$dest_tmp"
mv -f "$dest_tmp" "$install_dir/meatbox"
dest_tmp=""

printf 'Installed %s (%s)\n' "$install_dir/meatbox" "$version_output"
