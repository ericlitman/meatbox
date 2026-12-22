#!/bin/zsh
set -eu

usage="usage: scripts/swift-tool.sh <swiftformat|swiftlint> [args...]"
tool=${1:?$usage}
shift
if [[ $(uname -s) != Darwin ]]; then
  print -u2 "swift-tool.sh: macOS only; CI runs Linux SwiftFormat and Docker SwiftLint directly"
  exit 64
fi
pins=${0:A:h}/swift-tools.env
source $pins

case $tool in
  swiftformat)
    version=$SWIFTFORMAT_VERSION sha256=$SWIFTFORMAT_MACOS_SHA256
    url=https://github.com/nicklockwood/SwiftFormat/releases/download/$version/swiftformat.zip
    ;;
  swiftlint)
    version=$SWIFTLINT_VERSION sha256=$SWIFTLINT_MACOS_SHA256
    url=https://github.com/realm/SwiftLint/releases/download/$version/portable_swiftlint.zip
    ;;
  *)
    print -u2 $usage
    exit 64
    ;;
esac

dir=${XDG_CACHE_HOME:-$HOME/.cache}/meatbox/swift-tools/$tool-$version-$sha256
if [[ ! -x $dir/$tool ]]; then
  mkdir -p $dir
  tmp=$(mktemp -d $dir.XXXXXX)
  trap 'rm -rf $tmp' EXIT
  curl -fsSL -o $tmp/archive.zip $url
  if ! print -r -- "$sha256  $tmp/archive.zip" | shasum -a 256 -c --status; then
    print -u2 "swift-tool.sh: $url does not match its sha256 in $pins"
    exit 1
  fi
  unzip -q $tmp/archive.zip $tool -d $tmp/bin
  chmod +x $tmp/bin/$tool
  mv -f $tmp/bin/$tool $dir/$tool
  rm -rf $tmp
  trap - EXIT
fi
exec $dir/$tool "$@"
