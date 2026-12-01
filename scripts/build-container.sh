#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
[[ $(dpkg --print-architecture) == amd64 ]]
[[ ${BUILD_JOBS:-2} =~ ^[1-9][0-9]*$ ]]
apt-get update -qq
apt-get install --no-install-recommends -y \
  autoconf automake bison build-essential ca-certificates cmake curl flex git \
  libaio-dev libiberty-dev libssl-dev libtool ninja-build patchelf pkg-config \
  python3 python3-dev python3-setuptools unzip zip zstd
export CARGO_HOME=/scratch/cargo RUSTUP_HOME=/scratch/rustup
export CARGO_BUILD_JOBS="${BUILD_JOBS:-2}"
export PATH="$CARGO_HOME/bin:$PATH"
if ! command -v rustc >/dev/null; then
  curl --fail --show-error --silent --location https://sh.rustup.rs -o /tmp/rustup.sh
  sh /tmp/rustup.sh -y --profile minimal
fi

src=/scratch/source
rm -rf "$src"
if [[ -d /source ]]; then
  cp -a --no-preserve=ownership /source "$src"
else
  git clone --depth 1 --branch "$WATCHMAN_TAG" https://github.com/meta/watchman.git "$src"
fi
cd "$src"
[[ $(git describe --tags --exact-match HEAD) == "$WATCHMAN_TAG" ]]
commit=$(git rev-parse HEAD)

package=/scratch/package
rm -rf "$package"
dependency_paths=/scratch/dependency-paths.txt
manifest=build/fbcode_builder/manifests/watchman
if [[ -f $manifest ]] && grep -Eq '^builder[[:space:]]*=[[:space:]]*cmake[[:space:]]*$' "$manifest"; then
  # Older releases build through getdeps. Disable EdenFS while keeping inotify.
  apt-get install --no-install-recommends -y libunwind-dev
  cat >> "$manifest" <<'CMAKE'

[cmake.defines]
ENABLE_EDEN_SUPPORT=OFF
CMAKE
  # Edencommon exports references to these CMake targets even with EdenFS disabled.
  cat >> CMakeLists.txt <<'CMAKE'

find_package(fizz CONFIG REQUIRED)
find_package(wangle CONFIG REQUIRED)
find_package(FBThrift CONFIG REQUIRED)
find_package(fb303 CONFIG REQUIRED)
CMAKE
  export WATCHMAN_VERSION_OVERRIDE="${WATCHMAN_TAG#v}"
  getdeps=(python3 build/fbcode_builder/getdeps.py --allow-system-packages)
  args=(--scratch-path=/scratch/getdeps --no-tests --src-dir=. --project-install-prefix=watchman:/usr/local)
  "${getdeps[@]}" build "${args[@]}" --num-jobs="${BUILD_JOBS:-2}" --free-up-disk watchman
  "${getdeps[@]}" fixup-dyn-deps "${args[@]}" \
    --final-install-prefix=/usr/local --strip watchman "$package"
  "${getdeps[@]}" query-paths "${args[@]}" --recursive watchman > "$dependency_paths"
else
  # New releases use CMake to fetch dependencies and prefer static linking.
  # Skip the optional libunwind: trixie's static archive is incompatible with PIE.
  system_deps=(libevent-dev libgflags-dev libpcre2-dev libsodium-dev libssl-dev
    libxxhash-dev libzstd-dev zlib1g-dev)
  apt-get install --no-install-recommends -y "${system_deps[@]}"
  build=/scratch/cmake/$WATCHMAN_TAG
  cmake -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_SKIP_RPATH=ON \
    -DCMAKE_PROJECT_INCLUDE="$src/watchman/build/package/prefer-static.cmake" \
    -DATOMIC_LIBRARY="$(g++ -print-file-name=libatomic.a)" \
    -DFB_FETCH_AS_OF="$(git log -1 --format=%cI)" \
    -DENABLE_EDEN_SUPPORT=OFF -DWATCHMAN_VERSION_OVERRIDE="${WATCHMAN_TAG#v}"
  cmake --build "$build" --parallel "${BUILD_JOBS:-2}" --target watchman watchmanctl.cargo
  install -D -s -t "$package/bin" "$build/bin/watchman" "$build/watchman/cli/release/watchmanctl"
  mkdir -p "$package/lib"
  : > "$dependency_paths"
  for dependency in "$build"/_deps/*-src; do
    [[ -d $dependency ]] || continue
    name=${dependency##*/}
    printf '%s_SOURCE=%s\n' "${name%-src}" "$dependency" >> "$dependency_paths"
  done
  notices=$package/share/doc/watchman/third-party-licenses/debian
  mkdir -p "$notices"
  for dependency in "${system_deps[@]}"; do
    cp "/usr/share/doc/$dependency/copyright" "$notices/$dependency"
  done
fi

if [[ ! -x $package/bin/watchman ]]; then
  echo "Packaging failed: $package/bin/watchman is missing or not executable" >&2
  exit 1
fi
mkdir -p "$package/share/doc/watchman"
cp LICENSE "$package/share/doc/watchman/LICENSE"
python3 /workspace/scripts/collect-licenses.py "$dependency_paths" "$package"
cat > "$package/share/doc/watchman/build-info.txt" <<EOF
Upstream: https://github.com/meta/watchman
Tag: $WATCHMAN_TAG
Commit: $commit
Platform: Debian trixie, linux/amd64
Prefix: /usr/local
EdenFS: disabled
EOF
archive="watchman-${WATCHMAN_TAG}-debian-trixie-amd64.tar.gz"
tar -C "$package" -czf "/output/$archive" .
cd /output
sha256sum "$archive" > "$archive.sha256"
echo "Built /output/$archive"
