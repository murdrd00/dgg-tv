#!/bin/zsh
# Builds Vendor/WhisperLib.xcframework: whisper.cpp, OpenAI's Whisper speech
# recognizer in C (MIT licence, see LICENSE), for Apple TV and the Apple TV
# simulator. Captions use it where Apple's own recognizer won't run.
# Needs cmake and ninja (brew install cmake ninja).
#   Vendor/whisper/build.sh
set -e
HERE=${0:A:h}
VERSION=v1.9.6
WORK=${TMPDIR:-/tmp}/whisper-build
mkdir -p $WORK
if [ ! -d $WORK/src ]; then
  git clone -q --depth 1 --branch $VERSION https://github.com/ggml-org/whisper.cpp.git $WORK/src
fi
LIBS=()
for SDK in appletvos appletvsimulator; do
  B=$WORK/b-$SDK
  rm -rf $B
  cmake -S $WORK/src -B $B -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=tvOS -DCMAKE_OSX_SYSROOT=$SDK -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
    -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BLAS_DEFAULT=ON \
    -DCMAKE_C_FLAGS="-Wno-shorten-64-to-32" -DCMAKE_CXX_FLAGS="-Wno-shorten-64-to-32" >/dev/null
  cmake --build $B -j 8 >/dev/null
  OUT=$WORK/out-$SDK
  # In a folder of its own: dav1d's headers already put a module.modulemap at the top.
  rm -rf $OUT; mkdir -p $OUT/Headers/WhisperLib
  libtool -static -o $OUT/libwhisperlib.a $(find $B -name "*.a" ! -name "*parakeet*") 2>/dev/null
  strip -S $OUT/libwhisperlib.a 2>/dev/null
  cp $WORK/src/include/whisper.h $WORK/src/ggml/include/*.h $OUT/Headers/WhisperLib/
  cat > $OUT/Headers/WhisperLib/module.modulemap <<MM
module WhisperLib {
    header "whisper.h"
    link "c++"
    link framework "Accelerate"
    link framework "Metal"
    link framework "Foundation"
    export *
}
MM
  LIBS+=(-library $OUT/libwhisperlib.a -headers $OUT/Headers)
done
rm -rf $HERE/../WhisperLib.xcframework
xcodebuild -create-xcframework $LIBS -output $HERE/../WhisperLib.xcframework >/dev/null
cp $WORK/src/LICENSE $HERE/LICENSE
echo "built Vendor/WhisperLib.xcframework (whisper.cpp $VERSION)"
