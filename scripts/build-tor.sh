#!/bin/zsh
# Builds Tor (Arti, from tor/) for the iPhone, the iPhone simulator and the Mac the tests run on, into
# tor/build/PulshadeTor.xcframework. The iPhone app and the tests link it.
# The first build takes a few minutes; later ones only redo what changed.
set -euo pipefail
cd "$(dirname "$0")/../tor"

targets=(aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim)
installed=$(rustup target list --installed)

# The changed copies in vendor/ keep bridges off the disk. Cargo only warns when a copy's version no longer matches and then
# builds the original, so this stops instead: after moving to another Arti, carry the changes over ("Pulshade:" in vendor/).
for crate in tor-dirmgr tor-guardmgr sysinfo; do
    if [[ $(grep -c "^name = \"$crate\"\$" Cargo.lock) != 1 ]] || grep -A2 "^name = \"$crate\"\$" Cargo.lock | grep -q '^source'; then
        echo "Cargo.lock doesn't use vendor/$crate: carry its changes over to the version Arti wants first."; exit 1
    fi
done
for target in $targets; do
    [[ $installed == *$target* ]] || rustup target add $target
done

export MACOSX_DEPLOYMENT_TARGET=26.0 IPHONEOS_DEPLOYMENT_TARGET=26.0
# Rust keeps source paths in the library for its error messages; without this they'd carry the home folder's name.
export RUSTFLAGS="--remap-path-prefix=$HOME=~ --remap-path-prefix=$PWD=tor"
# --locked: built from exactly what tor/Cargo.lock pins. If the lock no longer matches Cargo.toml the build stops
# rather than quietly picking other versions; update the lock on purpose (cargo update) and commit it.
for target in $targets; do
    cargo build --release -q --locked --target $target
done

# The pluggable transports for bridges (pt/, Tor Project's lyrebird, in Go), built for each target and joined
# to Tor's library, since iOS won't let the app run them as programs of their own.
command -v go >/dev/null || { echo "Bridges need Go: brew install go"; exit 1; }
mkdir -p build/pt
for target in $targets; do
    case $target in
        aarch64-apple-darwin) goos=darwin sdk=macosx flags="-mmacosx-version-min=26.0" ;;
        aarch64-apple-ios) goos=ios sdk=iphoneos flags="-miphoneos-version-min=26.0" ;;
        aarch64-apple-ios-sim) goos=ios sdk=iphonesimulator flags="-target arm64-apple-ios26.0-simulator" ;;
    esac
    sysroot=$(xcrun --sdk $sdk --show-sdk-path)
    (cd pt && GOOS=$goos GOARCH=arm64 CGO_ENABLED=1 CC="$(xcrun --sdk $sdk -f clang)" \
        CGO_CFLAGS="-isysroot $sysroot -arch arm64 $flags" CGO_LDFLAGS="-isysroot $sysroot -arch arm64 $flags" \
        go build -buildmode=c-archive -trimpath -ldflags=-s -o ../build/pt/$target.a .)
    libtool -static -o build/pt/$target-joined.a target/$target/release/libpulshade_tor.a build/pt/$target.a 2>/dev/null
done

out=build/PulshadeTor.xcframework
rm -rf $out
xcodebuild -create-xcframework \
    $(for target in $targets; do echo -library build/pt/$target-joined.a -headers include; done) \
    -output $out >/dev/null
echo "Built tor/$out"
