#!/bin/zsh
# Builds Vendor/Dav1dKit.xcframework: VideoLAN's dav1d AV1 decoder (BSD
# licence, see COPYING) plus the small C glue in glue/, for Apple TV and the
# Apple TV simulator. Needs meson and ninja (brew install meson ninja).
#   Vendor/dav1d/build.sh
set -e
HERE=${0:A:h}
VERSION=1.5.1
WORK=${TMPDIR:-/tmp}/dav1d-build
mkdir -p $WORK
if [ ! -d $WORK/src ]; then
  git clone -q --depth 1 --branch $VERSION https://code.videolan.org/videolan/dav1d.git $WORK/src
fi
LIBS=()
for SDK in appletvos appletvsimulator; do
  SYSROOT=$(xcrun --sdk $SDK --show-sdk-path)
  CC=$(xcrun --sdk $SDK -f clang)
  if [ $SDK = appletvos ]; then TGT=arm64-apple-tvos17.0; else TGT=arm64-apple-tvos17.0-simulator; fi
  cat > $WORK/cross-$SDK.txt <<CF
[binaries]
c = ['$CC', '-target', '$TGT', '-isysroot', '$SYSROOT']
ar = '$(xcrun -f ar)'
strip = '$(xcrun -f strip)'
[host_machine]
system = 'darwin'
subsystem = 'tvos'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
CF
  B=$WORK/b-$SDK; I=$WORK/i-$SDK
  rm -rf $B $I
  meson setup $B $WORK/src --cross-file $WORK/cross-$SDK.txt --default-library=static \
    --buildtype=release -Denable_tools=false -Denable_tests=false -Denable_examples=false \
    -Dbitdepths='["8","16"]' --prefix=$I >/dev/null
  ninja -C $B install >/dev/null
  $CC -target $TGT -isysroot $SYSROOT -O3 -I$I/include -c $HERE/glue/dav1d_glue.c -o $B/dav1d_glue.o
  mkdir -p $WORK/out-$SDK/Headers
  libtool -static -o $WORK/out-$SDK/libdav1dkit.a $I/lib/libdav1d.a $B/dav1d_glue.o 2>/dev/null
  cp -R $I/include/dav1d $WORK/out-$SDK/Headers/
  cp $HERE/glue/dav1d_glue.h $HERE/glue/module.modulemap $WORK/out-$SDK/Headers/
  LIBS+=(-library $WORK/out-$SDK/libdav1dkit.a -headers $WORK/out-$SDK/Headers)
done
rm -rf $HERE/../Dav1dKit.xcframework
xcodebuild -create-xcframework $LIBS -output $HERE/../Dav1dKit.xcframework >/dev/null
cp $WORK/src/COPYING $HERE/COPYING
echo "built Vendor/Dav1dKit.xcframework (dav1d $VERSION)"
