# Shared implementation for the bin/patch/ubuntu* scripts.
#
# Callers must set DIST (e.g. ubuntu24), ARCH (x64|arm64) and TOOLSET_FILE
# (e.g. toolset-2404-arm64.json) before sourcing this file, then call
# `patch_ubuntu "$RELEASE_DIR"`. Windows patch scripts are standalone.
#
# yq note: "keep last version" edits on toolcache entries use the
# parenthesized-path form with a length guard. The older
# `eval(... | select(...) | ...)` form writes an EMPTY file when the select
# matches nothing (e.g. toolset-2604 ships empty Python/PyPy version arrays),
# silently destroying the toolset JSON.

gnu_sed() {
  $(which gsed || which sed) "$@"
}

patch_ubuntu() {
  local release_dir="$1"

  if [ -z "$release_dir" ]; then
    echo "Usage: $0 <RELEASE_DIR>"
    exit 1
  fi
  if [ -z "$DIST" ] || [ -z "$ARCH" ] || [ -z "$TOOLSET_FILE" ]; then
    echo "DIST, ARCH and TOOLSET_FILE must be set before calling patch_ubuntu" >&2
    exit 1
  fi

  local repo_root build_dir custom_dir custom_file toolsets_dir tests_dir
  local goarch dist_dir rolaunch_bin
  repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
  build_dir="$release_dir/images/ubuntu/scripts/build"
  custom_dir="$release_dir/images/ubuntu/custom"
  toolsets_dir="$release_dir/images/ubuntu/toolsets"
  tests_dir="$release_dir/images/ubuntu/scripts/tests"
  TOOLSET_PATH="$toolsets_dir/$TOOLSET_FILE"
  goarch=$([ "$ARCH" = "arm64" ] && echo arm64 || echo amd64)
  dist_dir="$repo_root/dist"
  rolaunch_bin="$dist_dir/rolaunch-linux-$goarch"

  ## Script overrides
  # add gpu install script
  cp patches/ubuntu/build/install-gpu.sh "$build_dir/"
  # install apt common packages in one transaction to avoid repeated apt service checks
  cp patches/ubuntu/build/install-apt-common.sh "$build_dir/"
  # restore runner install script
  cp patches/ubuntu/build/install-runner-package.sh "$build_dir/"
  # add runs-on/action@v2 to action archive cache
  cp patches/ubuntu/build/install-actions-cache.sh "$build_dir/"
  # add otel-cli for the runner's local OpenTelemetry collector
  cp patches/ubuntu/build/install-otel-cli.sh "$build_dir/"
  cp patches/ubuntu/tests/OtelCli.Tests.ps1 "$tests_dir/"

  # Preserve apt failures instead of letting the lock-retry wrapper hide them.
  cp patches/ubuntu/build/configure-apt-mock.sh "$build_dir/"
  # Run dpkg under eatmydata when apt installs packages.
  cp patches/ubuntu/build/configure-dpkg-eatmydata.sh "$build_dir/"
  # Download gzip package indexes, which decompress faster than xz.
  cp patches/ubuntu/build/configure-apt-gzip-indexes.sh "$build_dir/"
  # Wait for the dpkg lock instead of failing when something else holds it.
  cp patches/ubuntu/build/configure-apt-lock-timeout.sh "$build_dir/"
  # Skip the translations and command-not-found indexes on apt-get update.
  cp patches/ubuntu/build/configure-apt-skip-indexes.sh "$build_dir/"

  # AWS uses direct Ubuntu sources, without Azure's mirror-list file.
  gnu_sed -i "/^echo 'APT mirrors'$/d; /^cat \/etc\/apt\/apt-mirrors.txt$/d" "$build_dir/configure-apt.sh"

  # This script runs before configure-apt.sh enables Assume-Yes.
  gnu_sed -i 's/^apt-get install /apt-get install -y /; s/^apt-get dist-upgrade$/apt-get dist-upgrade -y/' "$build_dir/install-ms-repos.sh"

  # Upstream disables HTTP pipelining for Azure's proxies. Without it, every
  # package waits a full round trip to archive.ubuntu.com, which rotates
  # between sites up to 100 ms away from an AWS region.
  gnu_sed -i '/^# Fix bad proxy and http headers settings$/,/^EOF$/d' "$build_dir/configure-apt.sh"

  # Direct sources need retries, without upstream's mirror-failover tuning.
  gnu_sed -i 's/apt_retries=[0-9]*/apt_retries=5/; s/apt_timeout=[0-9]*/apt_timeout=20/' "$build_dir/configure-apt.sh"

  # Validate the AWS APT configuration instead of Azure mirror-list behavior.
  cp patches/ubuntu/tests/Apt.Tests.ps1 "$tests_dir/"

  ## Custom files
  mkdir -p $custom_dir
  cp -r patches/ubuntu/files $custom_dir/
  if [ "$ARCH" = "arm64" ]; then
    for custom_file in "$custom_dir"/files/*.sh; do
      case "${custom_file##*/}" in
        configure-full-rolaunch.sh|prepare-direct-uefi.sh)
          ;;
        *)
          gnu_sed -i 's|amd64|arm64|g' "$custom_file"
          ;;
      esac
    done
  fi

  case "${IMAGE_ID:-}" in
    "${DIST}-minimal-${ARCH}")
      build_rolaunch "$custom_dir/files/rolaunch"
      ;;
    ubuntu26-full-x64|ubuntu26-full-arm64)
      build_rolaunch "$build_dir/rolaunch"
      ;;
  esac

  ## arm64: rewrite arch references in upstream build scripts and toolsets
  if [ "$ARCH" = "arm64" ]; then
    # Ubuntu 24 needs the native Jammy ICU package, with its published checksum.
    gnu_sed -i \
      -e 's|https://archive.ubuntu.com/ubuntu/pool/main/i/icu/|https://ports.ubuntu.com/ubuntu-ports/pool/main/i/icu/|g' \
      -e 's|libicu70_70.1-2_amd64.deb|libicu70_70.1-2_arm64.deb|g' \
      -e 's|a6315482d93606e375c272718d2458870b95e4ed4b672ea8640cf7bc2d2c2f41aea13b798b1e417e1ffc472a90c6aad150d3d293aa9bddec48e39106e4042807|14ebf6ca091cdbda96aa15821eb02a72dc2156d5bcfa820e7cb9dad5e528f31452d9bdbd806c0cbd49b4d3a4d8dedc28ae52053727810e0ad74fd31bcf9b623c|' \
      "$build_dir/configure-dpkg.sh"
    gnu_sed -i 's|awscli-exe-linux-x86_64.zip|awscli-exe-linux-aarch64.zip|g' $build_dir/*.sh
    gnu_sed -i 's|aws-sam-cli-linux-x86_64.zip|aws-sam-cli-linux-arm64.zip|g' $build_dir/*.sh
    # typo on purpose, matches Linux and linux
    gnu_sed -i 's|inux-x86_64|inux-aarch64|g' $build_dir/*.sh $toolsets_dir/*.json
    gnu_sed -i 's|linux-amd64|linux-arm64|g' $build_dir/*.sh $toolsets_dir/*.json
    gnu_sed -i 's|linux_amd64|linux_arm64|g' $build_dir/*.sh
    gnu_sed -i 's|jdk-amd64|jdk-arm64|g' $build_dir/install-java-tools.sh
    gnu_sed -i 's|X64|ARM64|g' $build_dir/install-java-tools.sh
    gnu_sed -i 's|x64|arm64|g' $build_dir/install-java-tools.sh
    # Restore the architecture guard after the broad x64 -> arm64 rewrite above.
    perl -0pi -e 's/if is_\w+; then\n  java_arch="amd64"\nelif is_\w+; then\n  java_arch="arm64"/if is_x64; then\n  java_arch="amd64"\nelif is_arm64; then\n  java_arch="arm64"/' $build_dir/install-java-tools.sh
    gnu_sed -i 's|_X64|_ARM64|g' $tests_dir/Java.Tests.ps1
    gnu_sed -i 's|linux-x64|linux-arm64|g' $build_dir/*.sh
    gnu_sed -i 's|ubuntu_64bit|ubuntu_arm64|g' $build_dir/*.sh
    gnu_sed -i 's|arch=amd64 |arch=amd64,arm64 |g' $build_dir/*.sh
    gnu_sed -i 's|contains(\\"amd64\\")|contains(\\"arm64\\")|g' $build_dir/*.sh
    gnu_sed -i 's|x86_64-linux|aarch64-linux|g' $build_dir/*.sh
    gnu_sed -i 's|arch=="amd64"|arch=="arm64"|g' $build_dir/*.sh
  fi

  ## Toolset edits
  # Save ~3.2GB by removing default docker images
  yq -oj -i '.docker.images = []' $TOOLSET_PATH

  # Use official runners for CodeQL
  yq -oj -i 'del(.toolcache[] | select(.name == "CodeQL"))' $TOOLSET_PATH
  # only keep last python version
  yq -oj -i '(.toolcache[] | select(.name == "Python") | select(.versions | length > 0) | .versions) |= [.[-1]]' $TOOLSET_PATH
  # only keep last node version in toolcache
  yq -oj -i '(.toolcache[] | select(.name == "node") | select(.versions | length > 0) | .versions) |= [.[-1]]' $TOOLSET_PATH
  if [ "$ARCH" = "arm64" ]; then
    # PyPy has no arm64 versions upstream, so there is nothing useful to cache.
    yq -oj -i 'del(.toolcache[] | select(.name == "PyPy"))' $TOOLSET_PATH
  else
    # only keep one last pypy version
    yq -oj -i '(.toolcache[] | select(.name == "PyPy") | select(.versions | length > 0) | .versions) |= [.[-1]]' $TOOLSET_PATH
  fi
  # only keep one last go version
  yq -oj -i '(.toolcache[] | select(.name == "go") | select(.versions | length > 0) | .versions) |= [.[-1]]' $TOOLSET_PATH
  yq -oj -i '(.toolcache[] | select(.name == "go") | select(.versions | length > 0)) |= (.default = .versions[-1])' $TOOLSET_PATH
  # only keep one last clang version
  yq -oj -i 'eval(.clang | .versions |= [.[-1]])' $TOOLSET_PATH
  yq -oj -i 'eval(.clang | .default_version |= (parent | .versions[-1]))' $TOOLSET_PATH
  # only keep latest dotnet version
  yq -oj -i 'eval(.dotnet | .versions |= [.[-1]])' $TOOLSET_PATH
  # Install only the SDK bands Microsoft still patches: the ones its latest
  # release ships. Upstream installs the newest SDK of every band ever
  # released, and retired bands (10.0.2xx, 10.0.3xx) bring runtimes that stay
  # vulnerable.
  perl -0pi -e 's/\Q.releases[].sdk.version | select(\E/.releases[0].sdk.version | select(/; s/\Q.releases[].sdks[]?.version | select(\E/.releases[0].sdks[]?.version | select(/' "$build_dir/install-dotnetcore-sdk.sh"
  if grep -q '\.releases\[\]' "$build_dir/install-dotnetcore-sdk.sh"; then
    echo "install-dotnetcore-sdk.sh changed upstream: review the .NET SDK band patch" >&2
    exit 1
  fi
  # remove PSScriptAnalyzer
  yq -oj -i 'eval(del(.powershellModules[] | select(.name == "PSScriptAnalyzer")))' $TOOLSET_PATH
  # only keep the default java version (use action to install additional, adds 5s)
  yq -oj -i 'eval(.java | .versions |= [(parent | .default)])' $TOOLSET_PATH
  if [ "$ARCH" = "x64" ]; then
    # only keep the default android ndk version
    yq -oj -i 'eval(.android.ndk | .versions |= [(parent | .default)])' $TOOLSET_PATH
  fi
  # only keep latest gfortran version
  yq -oj -i 'eval(.gfortran | .versions |= [.[-1]])' $TOOLSET_PATH
  # only keep one last gcc version
  yq -oj -i 'eval(.gcc | .versions |= [.[-1]])' $TOOLSET_PATH
  # remove sphinxsearch
  yq -oj -i 'del(.apt.cmd_packages[] | select(. == "sphinxsearch"))' $TOOLSET_PATH

  # only keep yarn
  yq -oj -i 'del(.node_modules[] | (select(.name != "yarn" and .name != "typescript")))' $TOOLSET_PATH

  yq -oj -i 'del(.azureModules[])' $TOOLSET_PATH

  ## Upstream build script tweaks
  # Remove chromium since chrome already installed. 500MB saved
  # https://github.com/actions/runner-images/issues/2388
  # might need to add symlinks if causing issues, but let's see
  gnu_sed -i 's/apt-get install "\$chrome_deb_path" -f/\/usr\/bin\/apt-get -qq install "\$chrome_deb_path" -f/' $build_dir/install-google-chrome.sh
  gnu_sed -i 's|# Download and unpack Chromium|invoke_tests "Browsers" "Chrome" \&\& exit 0|' $build_dir/install-google-chrome.sh
  # Google ships Chrome and Chrome for Testing chromedriver for Linux arm64; upstream
  # still hardcodes amd64 and skips the Chrome tests on arm64.
  # https://github.com/runs-on/runner-images-for-aws/issues/89
  if [ "$ARCH" = "arm64" ]; then
    gnu_sed -i \
      -e 's|google-chrome-stable_current_amd64.deb|google-chrome-stable_current_arm64.deb|' \
      -e 's|CHROME_PLATFORM="linux64"|CHROME_PLATFORM="linux-arm64"|' \
      -e 's|chromedriver-linux64|chromedriver-linux-arm64|' \
      $build_dir/install-google-chrome.sh
    gnu_sed -i 's|Describe "Chrome" -Skip:(Test-IsArm64) {|Describe "Chrome" {|' $tests_dir/Browsers.Tests.ps1
  fi

  gnu_sed -i 's/unzip "$aws_sam_cli_archive_path" -d \/tmp/unzip -qq "$aws_sam_cli_archive_path" -d \/tmp/' $build_dir/install-aws-tools.sh

  gnu_sed -i 's/apt-get install --no-install-recommends/\/usr\/bin\/apt-get -qq install --no-install-recommends/g' $build_dir/install-php.sh

  # Kotlin 2.5.0 ships a second compiler zip that upstream's asset filter also
  # matches, and it needs JDK 17 while Ubuntu 22 defaults to Java 11. This is
  # https://github.com/actions/runner-images/pull/15451: once the upstream lock
  # includes it, the toolset has a kotlin version and the rewrite is a no-op.
  if [ -z "$(yq -r '.kotlin.version // ""' "$TOOLSET_PATH")" ]; then
    local kotlin_version=latest
    [ "$DIST" = "ubuntu22" ] && kotlin_version=2.4.21
    yq -oj -i ".kotlin.version = \"$kotlin_version\"" "$TOOLSET_PATH"
  fi
  local kotlin_download
  kotlin_download=$(cat <<'EOF'
download_url=$(resolve_github_release_asset_url "JetBrains/kotlin" "test(\"/kotlin-compiler-[0-9][0-9.]*zip$\")" "$(get_toolset_value '.kotlin.version')")
EOF
)
  KOTLIN_DOWNLOAD="$kotlin_download" perl -pi -e 's{^download_url=\$\(resolve_github_release_asset_url "JetBrains/kotlin" .*}{$ENV{KOTLIN_DOWNLOAD}}' "$build_dir/install-kotlin.sh"
  if ! grep -qxF "$kotlin_download" "$build_dir/install-kotlin.sh"; then
    echo "install-kotlin.sh changed upstream: review the Kotlin patch" >&2
    exit 1
  fi

  gnu_sed -i 's|mkdir $AGENT_TOOLSDIRECTORY|mkdir -p $AGENT_TOOLSDIRECTORY|' $build_dir/configure-environment.sh
  # Ubuntu 22's kernel aborts EBS filesystems with discard and data=writeback.
  # Keep its default mount settings instead of upstream's new ext4 tuning.
  if [ "$DIST" = "ubuntu22" ]; then
    gnu_sed -i '/^# Relax root filesystem durability/,/^update-grub$/d' "$build_dir/configure-environment.sh"
    gnu_sed -i '/^Describe "Root filesystem performance options" {/,/^}/d' "$tests_dir/System.Tests.ps1"
    cat patches/ubuntu/tests/RootFilesystem.Tests.ps1 >> "$tests_dir/System.Tests.ps1"
  fi
}

build_rolaunch() {
  local destination="$1"

  mkdir -p "$dist_dir"
  rm -f "$rolaunch_bin"
  (cd tools/rolaunch && mise exec go@1.26.1 -- env CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -trimpath -ldflags='-s -w' -o "$rolaunch_bin" .)
  # UPX decompression adds ~35 ms to rolaunch startup on every boot; on 30 GiB
  # full images the ~5 MB savings is not worth the launch latency.
  case "${IMAGE_ID:-}" in
    ubuntu26-full-*)
      ;;
    *)
      if ! command -v upx >/dev/null; then
        echo "upx is required to compress rolaunch for packer upload" >&2
        exit 1
      fi
      upx -f -1 "$rolaunch_bin"
      ;;
  esac
  cp "$rolaunch_bin" "$destination"
}
