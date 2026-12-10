require "minitest/autorun"
require "yaml"

class UbuntuTemplateTest < Minitest::Test
  BUILD_WORKFLOW = File.expand_path("../.github/workflows/build.yml", __dir__)
  BUILD_TEST_RELEASE_WORKFLOW = File.expand_path("../.github/workflows/build-test-release.yml", __dir__)
  BUILD_SCRIPT = File.expand_path("../bin/build", __dir__)
  CONFIG = YAML.load_file(File.expand_path("../config.yml", __dir__))
  TEMPLATE_DIR = File.expand_path("../patches/ubuntu/templates", __dir__)
  FULL_X64_TEMPLATE = File.join(TEMPLATE_DIR, "ubuntu-full-x64.pkr.hcl")
  FULL_ARM64_TEMPLATE = File.join(TEMPLATE_DIR, "ubuntu-full-arm64.pkr.hcl")
  GPU_X64_TEMPLATE = File.join(TEMPLATE_DIR, "ubuntu-gpu-x64.pkr.hcl")
  STEPSECURITY_X64_TEMPLATE = File.join(TEMPLATE_DIR, "ubuntu-stepsecurity-x64.pkr.hcl")
  STEPSECURITY_ARM64_TEMPLATE = File.join(TEMPLATE_DIR, "ubuntu-stepsecurity-arm64.pkr.hcl")
  DESCENDANT_TEMPLATES = [GPU_X64_TEMPLATE, STEPSECURITY_X64_TEMPLATE, STEPSECURITY_ARM64_TEMPLATE].freeze
  FULL_ROLAUNCH_SCRIPT = File.expand_path("../patches/ubuntu/files/configure-full-rolaunch.sh", __dir__)
  SYN_REROLL_SCRIPT = File.expand_path("../patches/ubuntu/files/configure-syn-reroll.sh", __dir__)
  ENVIRONMENT_FINALIZER = File.expand_path("../patches/ubuntu/files/finalize-runner-environment.sh", __dir__)
  DESCENDANT_ROLAUNCH_SCRIPT = File.expand_path("../patches/ubuntu/files/finalize-rolaunch-descendant.sh", __dir__)
  GPU_INSTALL_SCRIPT = File.expand_path("../patches/ubuntu/build/install-gpu.sh", __dir__)
  MINIMAL_BASE_SCRIPT = File.expand_path("../patches/ubuntu/files/bootstrap-minimal-base.sh", __dir__)
  MINIMAL_FINALIZE_SCRIPT = File.expand_path("../patches/ubuntu/files/finalize-minimal-rootfs.sh", __dir__)
  RUNNER_FINALIZE_UNITS_SCRIPT = File.expand_path("../patches/ubuntu/files/runner-finalize-units.sh", __dir__)
  PATCH_LIB = File.expand_path("../bin/patch/lib.sh", __dir__)
  PRE_SCRIPT = File.expand_path("../patches/ubuntu/files/pre.sh", __dir__)
  RUNNER_USER_SCRIPT = File.expand_path("../patches/ubuntu/files/runner-user.sh", __dir__)
  AFTER_REBOOT_SCRIPT = File.expand_path("../patches/ubuntu/files/after-reboot.sh", __dir__)
  TEST_WORKFLOW = File.expand_path("../.github/workflows/test.yml", __dir__)
  GPU_MATRIX_WORKFLOW = File.expand_path("../.github/workflows/matrix-gpu.yml", __dir__)
  LINUX_MATRIX_WORKFLOW = File.expand_path("../.github/workflows/matrix-linux.yml", __dir__)
  STEPSECURITY_MATRIX_WORKFLOW = File.expand_path("../.github/workflows/matrix-stepsecurity.yml", __dir__)
  README = File.expand_path("../README.md", __dir__)
  REPRODUCTIONS_WORKFLOW = File.expand_path("../.github/workflows/reproductions.yml", __dir__)

  def test_builds_and_amis_require_imdsv2
    templates = CONFIG.fetch("images").map do |image|
      dist = image["id"].split("-").first.sub(/\d+$/, "")
      File.expand_path("../patches/#{dist}/templates/#{image.fetch("template", image["id"])}.pkr.hcl", __dir__)
    end.uniq

    offenders = templates.reject do |template|
      source = File.read(template)[/^source "amazon-[a-z]+" "build_ebs" \{.*?^\}/m]
      source&.match?(/^\s*imds_support\s*=\s*"v2\.0"$/) &&
        source.match?(/^\s*metadata_options \{[^}]*http_tokens\s*=\s*"required"/m)
    end

    assert_operator templates.length, :>=, 10
    assert_empty offenders.map { |template| File.basename(template) }
  end

  def test_configure_image_data_gets_helper_scripts_env
    offenders = Dir[File.join(TEMPLATE_DIR, "*.pkr.hcl")].filter_map do |template|
      content = File.read(template)
      blocks = content.scan(/provisioner "shell" \{.*?^\s*\}/m)
      bad_blocks = blocks.select do |block|
        block.include?("configure-image-data.sh") && !block.include?("HELPER_SCRIPTS=${var.helper_script_folder}")
      end

      File.basename(template) unless bad_blocks.empty?
    end

    assert_empty offenders
  end

  def test_templates_do_not_run_azure_apt_sources_rewrite
    # configure-apt-sources.sh is Azure-specific upstream behavior. In AWS
    # copied AMIs it freezes the build-region apt mirror into cloud-init's
    # runtime template instead of letting apt_configure choose the EC2 region.
    offenders = Dir[File.join(TEMPLATE_DIR, "*.pkr.hcl")].filter_map do |template|
      File.basename(template) if File.read(template).include?("configure-apt-sources.sh")
    end

    assert_empty offenders
  end

  def test_full_images_keep_initrdless_boot
    runner_user = File.read(RUNNER_USER_SCRIPT)
    after_reboot = File.read(AFTER_REBOOT_SCRIPT)

    refute_match(/systemctl disable [^\n]*grub-initrd-fallback\.service/, runner_user)
    refute_match(/systemctl disable [^\n]*grub-common\.service/, runner_user)
    assert_includes after_reboot, "for unit in grub-common.service grub-initrd-fallback.service; do"
    assert_includes after_reboot, "for variable in initrdfail initrdless_boot_fallback_triggered recordfail prev_entry; do"
    assert_includes after_reboot, 'grub-editenv /boot/grub/grubenv unset "${variable}"'
  end

  def test_full_images_skip_the_dhcpcd_start_delay
    assert_includes File.read(AFTER_REBOOT_SCRIPT), "echo nodelay >> /etc/dhcpcd.conf"
  end

  def test_full_images_use_a_volatile_journal
    runner_user = File.read(RUNNER_USER_SCRIPT)

    assert_includes runner_user, %(echo "Storage=volatile" >> /etc/systemd/journald.conf)
    refute_includes runner_user, "Storage=Volatile"
    assert_includes File.read(AFTER_REBOOT_SCRIPT), "find /var/log/journal -mindepth 1 -delete"
  end

  def test_runner_can_read_the_volatile_journal
    assert_includes File.read(RUNNER_USER_SCRIPT), "usermod -aG adm,systemd-journal runner"
    assert_includes File.read(File.expand_path("../patches/ubuntu/files/runner-finalize-common.sh", __dir__)),
      "usermod -aG adm,systemd-journal runner"
  end

  def test_full_images_lift_apparmor_restrictions
    # apparmor.service stays disabled, so no runc, bwrap or unprivileged_userns
    # profile is loaded: without these sysctls Ubuntu 26 stacks every
    # container's profile as docker-default//&unconfined and signals inside
    # containers are denied (issue 116), and no unprivileged process can create
    # a user namespace (bwrap, Codex's sandbox).
    runner_user = File.read(RUNNER_USER_SCRIPT)
    assert_includes runner_user, "systemctl disable apport.service"
    assert_match(/apparmor\.service/, runner_user)
    assert_includes runner_user, "cat > /etc/sysctl.d/20-apparmor.conf <<'EOF'"
    assert_includes runner_user, "-kernel.apparmor_restrict_unprivileged_unconfined = 0\n"
    assert_includes runner_user, "-kernel.apparmor_restrict_unprivileged_userns = 0\n"

    reproductions = File.read(REPRODUCTIONS_WORKFLOW)
    assert_includes reproductions, "issue-116-apparmor-stacking:"
    assert_includes reproductions, "run: test/reproductions/issue-116-apparmor-stacking.sh"
  end

  def test_full_images_configure_official_cdn_apt_mirrors
    content = File.read(PRE_SCRIPT)

    assert_includes content, "https://archive.ubuntu.com/ubuntu/"
    assert_includes content, "https://security.ubuntu.com/ubuntu/"
    assert_includes content, "https://ports.ubuntu.com/ubuntu-ports/"
  end

  def test_full_images_finalize_environment_for_runner_user
    [FULL_X64_TEMPLATE, FULL_ARM64_TEMPLATE].each do |path|
      template = File.read(path)
      configure_system = template.index("configure-system.sh")
      finalize_environment = template.index("finalize-runner-environment.sh")

      refute_nil configure_system, path
      refute_nil finalize_environment, path
      assert_operator finalize_environment, :>, configure_system, path
    end
  end

  def test_environment_finalizer_resolves_the_runner_account_home
    script = File.read(ENVIRONMENT_FINALIZER)

    assert_includes script, "getent passwd runner"
    assert_includes script, %(grep -qF '$HOME' /etc/environment)
  end

  def test_minimal_images_use_architecture_appropriate_cdn_apt_mirrors
    x64 = File.read(File.join(TEMPLATE_DIR, "ubuntu-minimal-x64.pkr.hcl"))
    arm64 = File.read(File.join(TEMPLATE_DIR, "ubuntu-minimal-arm64.pkr.hcl"))

    assert_includes x64, "TARGET_UBUNTU_MIRROR=https://archive.ubuntu.com/ubuntu/"
    assert_includes x64, "TARGET_UBUNTU_SECURITY_MIRROR=https://security.ubuntu.com/ubuntu/"
    refute_match(/\.ec2\.(archive|ports)\.ubuntu\.com/, x64)

    assert_includes arm64, "TARGET_UBUNTU_MIRROR=https://ports.ubuntu.com/ubuntu-ports/"
    assert_includes arm64, "TARGET_UBUNTU_SECURITY_MIRROR=https://ports.ubuntu.com/ubuntu-ports/"
    refute_match(/\.ec2\.(archive|ports)\.ubuntu\.com/, arm64)
  end

  def test_minimal_images_boot_a_uki_built_after_the_root_is_pinned
    x64 = File.read(File.join(TEMPLATE_DIR, "ubuntu-minimal-x64.pkr.hcl"))
    finalize = File.read(MINIMAL_FINALIZE_SCRIPT)

    assert_includes x64, 'boot_mode                                 = "uefi-preferred"'
    assert_operator finalize.index("\nbuild_uki\n"), :>, finalize.index("\npin_grub_root_partuuid\n")
    assert_operator finalize.index("\nfinalize_sparse_rootfs_image"), :>, finalize.index("\nbuild_uki\n")
    # bin/patch rewrites amd64 to arm64 in custom scripts for arm64 builds.
    refute_match(/amd64\)|arm64\)/, finalize[finalize.index("build_uki() {")..])
  end

  def test_full_and_minimal_images_tune_apt_once_it_is_configured
    %w[ubuntu-full-x64 ubuntu-full-arm64 ubuntu-minimal-x64 ubuntu-minimal-arm64].each do |name|
      template = File.read(File.join(TEMPLATE_DIR, "#{name}.pkr.hcl"))
      configure_apt = template.index("configure-apt.sh")

      %w[configure-dpkg-eatmydata.sh configure-apt-gzip-indexes.sh configure-apt-lock-timeout.sh].each do |script|
        position = template.index(script)
        refute_nil position, "#{name}: #{script}"
        assert_operator position, :>, configure_apt, "#{name}: #{script}"
      end
    end
    refute_includes File.read(MINIMAL_BASE_SCRIPT), "Pipeline-Depth"
  end

  def test_only_ubuntu26_full_images_use_400_mibps_gp3_throughput
    configured = CONFIG.fetch("images").filter_map do |image|
      id = image.fetch("id")
      [id, image["volume_throughput"]] if id.match?(/\Aubuntu(?:22|24|26)-full-(?:x64|arm64)\z/)
    end.to_h

    assert_equal(
      {
        "ubuntu22-full-x64" => nil,
        "ubuntu22-full-arm64" => nil,
        "ubuntu24-full-x64" => nil,
        "ubuntu24-full-arm64" => nil,
        "ubuntu26-full-x64" => 400,
        "ubuntu26-full-arm64" => 400
      },
      configured
    )

    [FULL_X64_TEMPLATE, FULL_ARM64_TEMPLATE].each do |path|
      template = File.read(path)
      assert_includes template, 'variable "volume_throughput"', path
      assert_includes template, "throughput            = var.volume_throughput", path
    end
  end

  def test_ubuntu26_descendants_are_defined_for_supported_architectures
    configured = CONFIG.fetch("images").filter_map do |image|
      id = image.fetch("id")
      [id, image] if id.start_with?("ubuntu26-") && !id.include?("-full-")
    end.to_h

    assert_equal(
      %w[ubuntu26-gpu-x64 ubuntu26-minimal-arm64 ubuntu26-minimal-x64 ubuntu26-stepsecurity-arm64 ubuntu26-stepsecurity-x64],
      configured.keys.sort
    )
    assert_equal "ubuntu-gpu-x64", configured.fetch("ubuntu26-gpu-x64").fetch("template")
    assert_equal "ubuntu-stepsecurity-x64", configured.fetch("ubuntu26-stepsecurity-x64").fetch("template")
    assert_equal "ubuntu-stepsecurity-arm64", configured.fetch("ubuntu26-stepsecurity-arm64").fetch("template")
    assert_equal "ubuntu-minimal-x64", configured.fetch("ubuntu26-minimal-x64").fetch("template")
    assert_equal "ubuntu-minimal-arm64", configured.fetch("ubuntu26-minimal-arm64").fetch("template")
    configured.each_value { |image| assert_equal 400, image.fetch("volume_throughput") }
  end

  def test_ubuntu26_stepsecurity_images_are_enabled_by_default
    workflow = File.read(STEPSECURITY_MATRIX_WORKFLOW)
    readme = File.read(README)

    %w[x64 arm64].each do |architecture|
      assert_match(
        /^      ubuntu26_stepsecurity_#{architecture}:\n(?:        [^\n]+\n)*        default: true$/,
        workflow
      )
      assert_includes workflow, %(images+=("ubuntu26-stepsecurity-#{architecture}"))
      assert_includes readme, "`ubuntu26-stepsecurity-#{architecture}`"
    end
  end

  def test_ubuntu26_images_are_selected_by_scheduled_and_chained_runs
    # A `default: true` checkbox only applies to workflow_dispatch; schedule and
    # workflow_run events must opt in through the selection env expression.
    {
      LINUX_MATRIX_WORKFLOW => "full",
      STEPSECURITY_MATRIX_WORKFLOW => "stepsecurity"
    }.each do |path, variant|
      workflow = File.read(path)

      %w[x64 arm64].each do |architecture|
        input = "ubuntu26_#{variant}_#{architecture}"
        assert_includes(
          workflow,
          "#{input.upcase}: ${{ github.event_name != 'workflow_dispatch' || inputs.#{input} }}",
          path
        )
      end
    end
  end

  def test_full_image_publication_can_be_disabled_without_changing_the_default
    build_script = File.read(BUILD_SCRIPT)

    [FULL_X64_TEMPLATE, FULL_ARM64_TEMPLATE, *DESCENDANT_TEMPLATES].each do |path|
      template = File.read(path)
      assert_includes template, 'variable "publish_publicly"', path
      assert_includes template, "default = true", path
      assert_match(/ami_groups\s*=\s*var\.publish_publicly \? \["all"\] : \[\]/, template, path)
      assert_match(/snapshot_groups\s*=\s*var\.publish_publicly \? \["all"\] : \[\]/, template, path)
    end
    assert_includes build_script, 'ENV.fetch("AMI_PUBLIC", "true")'
    assert_includes build_script, 'publish_publicly=#{publish_publicly}'
  end


  def test_ubuntu26_gpu_uses_available_cuda_and_kernel_matched_driver
    content = File.read(GPU_INSTALL_SCRIPT)

    assert_includes content, "if is_ubuntu26; then"
    assert_includes content, 'DIST_SLUG="ubuntu2604"'
    assert_includes content, 'linux-modules-nvidia-595-open-aws nvidia-driver-595-open'
    refute_includes content, 'linux-modules-nvidia-595-aws nvidia-driver-595'
    assert_includes content, 'CUDA_PACKAGES="cuda-toolkit-13-3"'
    assert_includes content, 'CUDA_MAJOR_VERSION="13"'
    assert_includes content, 'grep "release $CUDA_MAJOR_VERSION"'
    assert_includes content, '/usr/local/cuda-${CUDA_MAJOR_VERSION}/bin'
    assert_includes content, '/usr/local/cuda-${CUDA_MAJOR_VERSION}/lib64'
    assert_match(/if ! is_ubuntu26; then\s+cloud-init single --name cc_growpart\s+cloud-init single --name cc_resizefs/m, content)
    refute_includes content, "/usr/local/cuda-12/"
  end

  def test_ubuntu24_gpu_supports_x64_and_arm64_with_cuda_13
    configured = CONFIG.fetch("images").filter_map do |image|
      id = image.fetch("id")
      [id, image] if id.match?(/\Aubuntu24-gpu-(?:x64|arm64)\z/)
    end.to_h

    assert_equal %w[ubuntu24-gpu-arm64 ubuntu24-gpu-x64], configured.keys.sort
    assert_equal "g4dn.xlarge", configured.fetch("ubuntu24-gpu-x64").fetch("instance_type")
    assert_equal "g5g.xlarge", configured.fetch("ubuntu24-gpu-arm64").fetch("instance_type")
    assert_equal "runs-on-dev-ubuntu24-full-arm64-*", configured.fetch("ubuntu24-gpu-arm64").fetch("source_ami_name")

    content = File.read(GPU_INSTALL_SCRIPT)
    assert_includes content, 'NVIDIA_DRIVER_PACKAGES="linux-modules-nvidia-580-open-aws nvidia-driver-580-open"'
    assert_includes content, 'CUDA_PACKAGES="cuda-toolkit-13-0"'
    assert_match(/elif is_ubuntu24; then.*?CUDA_MAJOR_VERSION="13"/m, content)
    assert_match(/if is_arm64; then\s+CUDA_REPO_ARCH="sbsa"\s+else\s+CUDA_REPO_ARCH="x86_64"/m, content)
    assert_includes content, 'repos/$DIST_SLUG/$CUDA_REPO_ARCH/$DEBIAN_FILE'
  end

  def test_gpu_build_wiring_includes_ubuntu24_arm64
    patch_lib = File.read(PATCH_LIB)
    matrix = File.read(GPU_MATRIX_WORKFLOW)
    reproductions = File.read(REPRODUCTIONS_WORKFLOW)

    refute_match(/if \[ "\$ARCH" = "x64" \]; then\s+# add gpu install script/m, patch_lib)
    assert_includes matrix, "ubuntu24_gpu_arm64:"
    assert_includes matrix, 'images+=("ubuntu24-gpu-arm64")'
    assert_includes reproductions, "issue-41-ubuntu24-gpu-arm64:"
    assert_includes reproductions, "runner=4cpu-linux-arm64/image=ubuntu24-gpu-arm64/family=g5g"
    assert_includes reproductions, "issue-46-ubuntu24-cuda13-x64:"
    assert_includes reproductions, "runner=4cpu-linux-x64/image=ubuntu24-gpu-x64/family=g4dn"
    assert_includes reproductions, "issue-55-ubuntu24-blackwell-x64:"
    assert_includes reproductions, "runner=8cpu-linux-x64/image=ubuntu24-gpu-x64/family=g7e"
  end

  def test_gpu_release_gate_checks_the_complete_cuda_stack
    build_test_release = File.read(BUILD_TEST_RELEASE_WORKFLOW)
    test_workflow = File.read(TEST_WORKFLOW)

    assert_includes build_test_release, 'image_id: ${{ inputs.image_id }}'
    assert_equal 8, build_test_release.scan('image_id: ${{ inputs.image_id }}').size
    assert_match(/workflow_dispatch:.*?image_id:\s+required: true/m, test_workflow)
    assert_match(/workflow_call:.*?image_id:\s+required: true/m, test_workflow)
    assert_match(/test-gpu:.*?uses: .\/\.github\/workflows\/test\.yml.*?gpu: true/m, build_test_release)
    assert_includes test_workflow, "test-gpu-linux:"
    assert_includes test_workflow, "test-gpu-windows:"
    assert_includes test_workflow, "!inputs.gpu"
    assert_includes build_test_release, "test-gpu-blackwell:"
    assert_includes build_test_release, "inputs.image_id == 'ubuntu26-gpu-x64'"
    assert_includes build_test_release, "instance_family: g7e"
    assert_includes build_test_release, 'cpu: "8"'
    assert_match(/release:.*?needs:.*?- test-gpu-blackwell/m, build_test_release)
    assert_includes test_workflow, 'cpu=${{ inputs.cpu }}'
    assert_includes test_workflow, "ubuntu22-gpu-x64)"
    assert_includes test_workflow, "ubuntu24-gpu-x64|ubuntu24-gpu-arm64)"
    assert_includes test_workflow, "ubuntu26-gpu-x64)"
    assert_match(/ubuntu26-gpu-x64\).*?expect_open_driver=true/m, test_workflow)
    assert_includes test_workflow, "nvcc --version"
    assert_includes test_workflow, 'modinfo -F license nvidia | grep -Fx "Dual MIT/GPL"'
    assert_includes test_workflow, "cudaGetDeviceCount"
    assert_includes test_workflow, "set_value<<<1, 1>>>(value)"
    assert_includes test_workflow, "cudaDeviceSynchronize()"
    assert_includes test_workflow, 'nvcc -arch=native'
    assert_includes test_workflow, "release 13\\.5"
    assert_includes test_workflow, "VsDevCmd.bat"
    assert_includes test_workflow, "windows25-gpu-x64"
    assert_includes test_workflow, 'docker run --rm --gpus all "$cuda_container" nvidia-smi -L'
    assert_includes test_workflow, '"$cuda_container" /cuda-smoke'
  end

  def test_ubuntu26_descendants_clear_inherited_launch_state
    finalizer = File.read(DESCENDANT_ROLAUNCH_SCRIPT)

    assert_match(/if \[\[ "\$\{IMAGE_OS:-\}" != "ubuntu26" \]\]; then.*?exit 0/m, finalizer)
    assert_includes finalizer, "systemctl start rolaunch.service"
    assert_includes finalizer, "/var/lib/rolaunch/runs-on-user-data.done"
    assert_includes finalizer, "/var/lib/rolaunch/instance-identity.json"
    assert_includes finalizer, "truncate -s 0 /etc/machine-id"
    assert_includes finalizer, "rm -f /var/lib/dbus/machine-id"
    assert_includes finalizer, "rm -f /etc/netplan/*.yaml"
    assert_includes finalizer, "/etc/systemd/network/10-runs-on-ec2.network"

    DESCENDANT_TEMPLATES.each do |path|
      template = File.read(path)
      assert_includes template, "IMAGE_OS=${var.image_os}", path
      assert_operator template.index("finalize-rolaunch-descendant.sh"), :>, template.index("after-reboot.sh"), path
      assert_includes template, 'variable "volume_throughput"', path
      assert_match(/throughput\s*=\s*var\.volume_throughput/, template, path)
    end
  end

  # A missing runs-on-bootstrap-<tag> makes the user data download it from
  # GitHub without a checksum, and a stub left in its place strands the
  # instance when rolaunch's agent prefetch fails. Every image installs the
  # same verified binaries.
  def test_full_and_minimal_images_install_the_verified_bootstrap_binaries
    installer = "/tmp/install-runs-on-bootstrap.sh"
    [FULL_X64_TEMPLATE, FULL_ARM64_TEMPLATE].each do |path|
      template = File.read(path)
      assert_includes template, "destination = \"#{installer}\"", path
      assert_operator template.index(installer), :<, template.index("files/pre.sh\"]"), path
    end
    assert_includes File.read(PRE_SCRIPT), "bash #{installer}\n"
    assert_includes File.read(MINIMAL_BASE_SCRIPT), "bash #{installer} \"$TARGET_ROOT_MOUNT\""
    %w[x64 arm64].each do |arch|
      assert_includes File.read(File.join(TEMPLATE_DIR, "ubuntu-minimal-#{arch}.pkr.hcl")), "destination = \"#{installer}\""
    end
  end

  def test_full_rolaunch_is_staged_for_both_ubuntu26_architectures
    patch_lib = File.read(PATCH_LIB)

    assert_includes patch_lib, "ubuntu26-full-x64|ubuntu26-full-arm64)"
    assert_includes patch_lib, 'build_rolaunch "$build_dir/rolaunch"'
    [FULL_X64_TEMPLATE, FULL_ARM64_TEMPLATE].each do |path|
      template = File.read(path)
      assert_operator template.index("configure-full-rolaunch.sh"), :>, template.index("after-reboot.sh"), path
      assert_includes template, "ROLAUNCH_SOURCE=${var.installer_script_folder}/rolaunch", path
      refute_includes template, "${var.installer_script_folder}/build/rolaunch", path
    end
  end

  def test_reroll_loads_before_rolaunch_and_is_flushed_not_deleted
    script = File.read(SYN_REROLL_SCRIPT)

    [FULL_X64_TEMPLATE, FULL_ARM64_TEMPLATE].each do |path|
      template = File.read(path)
      assert_operator template.index("configure-syn-reroll.sh"), :<, template.index("configure-full-rolaunch.sh"), path
    end
    # Every full image gets it, Ubuntu 22 and 24 with cloud-init too: the
    # script never looks at the release. Minimal images pass the root they
    # build into.
    refute_includes script, "IMAGE_OS"
    assert_includes script, "Before=network-pre.target rolaunch.service"
    # rolaunch is ordered after the unit but doesn't require it, and must not
    # wait on a hung nft.
    refute_match(/^(Requires|Requisite|BindsTo)=.*rolaunch/, script)
    assert_includes script, "TimeoutStartSec=10s"
    # Deleting the last nat chain unregisters the hook that NATs open connections.
    assert_includes script, "nft flush chain ip ro_syn post"
    refute_match(/nft (delete|destroy) table/, script)
    # runner-user.sh and runner-finalize-units.sh disable timers.target, so the
    # stop timer hangs off multi-user.target.
    assert_includes File.read(RUNNER_USER_SCRIPT), "systemctl disable timers.target"
    assert_includes File.read(File.expand_path("../patches/ubuntu/files/runner-finalize-units.sh", __dir__)),
      "disable_target_units timers.target"
    assert_match(/OnBootSec=120\nAccuracySec=1s\n\n(?:#.*\n)+\[Install\]\nWantedBy=multi-user\.target/, script)
  end

  def test_minimal_installs_the_reroll_into_its_target_before_the_unit_allowlist
    script = File.read(SYN_REROLL_SCRIPT)

    %w[ubuntu-minimal-x64 ubuntu-minimal-arm64].each do |name|
      template = File.read(File.join(TEMPLATE_DIR, "#{name}.pkr.hcl"))
      step = template[/provisioner "shell" \{(?:(?!provisioner).)*configure-syn-reroll\.sh"\s*\}/m]
      refute_nil step, name
      assert_includes step, '"TARGET_ROOT_MOUNT=/mnt/minimal-root"', name
      assert_includes step, '"IMAGE_OS=${var.image_os}"', name
      assert_operator template.index("minimal-install-target-docker.sh"), :<, template.index("configure-syn-reroll.sh"), name
      assert_operator template.index("configure-syn-reroll.sh"), :<, template.index("runner-finalize-units.sh"), name
    end
    # The minimal target has no python3 or procps: the set is generated on the
    # build host and the sysctls are written to /proc/sys.
    assert_includes script, 'in_root nft -c -f /etc/runs-on/syn-reroll.nft'
    refute_includes script, "sysctl -w"
    assert_includes script, 'systemctl --root="${root}" enable runs-on-syn-reroll.service runs-on-syn-reroll-stop.timer'
  end

  def test_full_rolaunch_activation_is_limited_to_ubuntu26
    patch_lib = File.read(PATCH_LIB)
    script = File.read(FULL_ROLAUNCH_SCRIPT)

    assert_match(/ubuntu26-full-x64\|ubuntu26-full-arm64\)\s+build_rolaunch/, patch_lib)
    refute_match(/ubuntu(?:22|24)-full-(?:x64|arm64)\)/, patch_lib)
    assert_match(/if \[\[ "\$\{IMAGE_OS\}" != "ubuntu26" \]\]; then.*?exit 0/m, script)
    assert_includes script, '"${VERSION_CODENAME:-}" != "resolute"'
  end

  def test_full_rolaunch_keeps_the_full_service_contract
    content = File.read(FULL_ROLAUNCH_SCRIPT)

    refute_includes content, "RUNNER_FINALIZE_VARIANT=minimal"
    refute_includes content, "enforce_allowlist"
    assert_includes content, "amazon-ssm-agent.service"
    assert_includes content, "chrony.service"
    assert_includes content, "irqbalance.service"
    assert_includes content, "https://archive.ubuntu.com/ubuntu/"
    assert_includes content, "https://security.ubuntu.com/ubuntu/"
    assert_includes content, "https://ports.ubuntu.com/ubuntu-ports/"
    assert_includes content, "Suites: resolute resolute-updates resolute-backports"
    assert_includes content, "Suites: resolute-security"
    refute_includes content, "noauto"
  end

  def test_full_rolaunch_uses_direct_networkd_and_disables_cloud_init
    content = File.read(FULL_ROLAUNCH_SCRIPT)

    assert_includes content, "/etc/systemd/network/10-runs-on-ec2.network"
    assert_includes content, "Driver=ena"
    assert_includes content, "DHCP=yes"
    assert_includes content, "IPv6AcceptRA=yes"
    assert_includes content, "UseDNS=yes"
    assert_includes content, "UseDomains=yes"
    assert_includes content, "UseHostname=no"
    assert_includes content, "/etc/cloud/cloud-init.disabled"
    assert_includes content, "cloud-init-local.service"
    assert_includes content, "cloud-init-main.service"
    assert_includes content, "cloud-init-network.service"
    assert_includes content, "cloud-init-hotplugd.socket"
    assert_includes content, "netplan-configure.service"
    assert_match(/systemctl mask .*cloud-init-main\.service/m, content)
    refute_match(/Wants=.*cloud-init/, content)
    assert_includes content, "ExecStart=/usr/bin/rolaunch --mode=full --timeout=60s"
    refute_includes content, "Before=network-online.target"
    assert_includes content, "systemd-networkd-wait-online.service"
    assert_match(/systemctl mask .*systemd-networkd-wait-online\.service/m, content)
    assert_includes content, "systemd-resolved.service"
    assert_includes content, "../run/systemd/resolve/stub-resolv.conf"
    assert_includes content, "rm -f /etc/netplan/*.yaml"
    refute_includes content, "nameserver 169.254.169.253"
    refute_includes content, "apply_full_imds_network_config"
    assert_includes content, "truncate -s 0 /etc/machine-id"
    assert_includes content, "rm -f /var/lib/dbus/machine-id"
  end

  def test_ubuntu26_full_and_descendants_disable_new_boot_daemons
    [FULL_ROLAUNCH_SCRIPT, DESCENDANT_ROLAUNCH_SCRIPT].each do |path|
      content = File.read(path)

      assert_includes content, "systemctl disable netavark-dhcp-proxy.service udisks2.service", path
      assert_includes content, "systemctl enable netavark-dhcp-proxy.socket", path
      assert_includes content, "/usr/lib/systemd/system/sysinit.target.wants/systemd-binfmt.service", path
    end
  end

  def test_full_rolaunch_build_and_test_workflows_are_launcher_aware
    build_workflow = File.read(BUILD_WORKFLOW)
    test_workflow = File.read(TEST_WORKFLOW)

    assert_includes build_workflow, "inputs.image_id == 'ubuntu26-full-x64'"
    assert_includes build_workflow, "inputs.image_id == 'ubuntu26-full-arm64'"
    refute_includes build_workflow, "inputs.image_id == 'ubuntu24-full-x64'"
    assert_includes test_workflow, "journalctl --unit rolaunch.service"
    assert_includes test_workflow, "/var/lib/rolaunch/timings.json"
    assert_includes test_workflow, "/var/log/cloud-init-output.log"
  end

  def test_minimal_grub_does_not_wait_after_a_boot_it_never_marked_good
    script = File.read(MINIMAL_BASE_SCRIPT)
    grub_defaults = script[/cat > "\$TARGET_ROOT_MOUNT\/etc\/default\/grub" <<'EOF'\n(.*?)\nEOF\n/m, 1]

    # grub-common.service clears recordfail after a good boot; minimal images
    # disable it, so GRUB must not wait for the recordfail timeout instead.
    assert_includes grub_defaults, "GRUB_RECORDFAIL_TIMEOUT=0"
    assert_includes File.read(RUNNER_FINALIZE_UNITS_SCRIPT), "grub-common.service"
  end

  def test_minimal_grub_skips_the_ps2_probe_like_the_direct_boot
    direct_arguments = File.read(File.expand_path("../patches/ubuntu/files/prepare-direct-uefi.sh", __dir__))[/^readonly skip_ps2_arguments=\((.*)\)$/, 1].split
    grub_cmdline = File.read(MINIMAL_BASE_SCRIPT)[/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"$/, 1].split

    refute_empty direct_arguments
    assert_empty direct_arguments - grub_cmdline, "minimal GRUB command line lacks PS/2 arguments the direct boot uses"
  end

  def test_minimal_boot_does_not_wait_on_the_serial_console_or_udev
    script = File.read(MINIMAL_BASE_SCRIPT)
    grub_cmdline = script[/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"$/, 1].split

    # systemd 259 waits 333 ms for each console reply it never gets unless the
    # terminal type and size are preset.
    %w[systemd.tty.term.console=linux systemd.tty.rows.console=24 systemd.tty.columns.console=80 quiet net.ifnames=0].each do |argument|
      assert_includes grub_cmdline, argument
    end
    assert_includes script, "modules-load.d/ena.conf"
    assert_includes script, "systemd-networkd.service.d/10-early.conf"
    assert_includes script, "rolaunch.service.d/10-early.conf"
    # The minimal UKI carries no early-microcode initrd; a VM cannot load one.
    refute_includes File.read(File.expand_path("../patches/ubuntu/files/finalize-minimal-rootfs.sh", __dir__)), "--initrd"
  end

  def test_ubuntu26_full_presets_the_serial_console_like_minimal
    direct = File.read(File.expand_path("../patches/ubuntu/files/prepare-direct-uefi.sh", __dir__))
    console_arguments = direct[/^readonly console_arguments=\((.*)\)$/, 1].split + direct[/^readonly network_arguments=\((.*)\)$/, 1].split
    grub_dropin = File.read(FULL_ROLAUNCH_SCRIPT)[/95-runs-on-console\.cfg <<'EOF'\n(.*?)\nEOF\n/m, 1]
    minimal_cmdline = File.read(MINIMAL_BASE_SCRIPT)[/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"$/, 1].split

    refute_empty console_arguments
    assert_includes direct, 'for argument in "${skip_ps2_arguments[@]}" "${console_arguments[@]}" "${network_arguments[@]}"; do'
    console_arguments.each do |argument|
      assert_includes grub_dropin, argument
      assert_includes minimal_cmdline, argument
    end
    assert_includes File.read(FULL_ROLAUNCH_SCRIPT), "modules-load.d/ena.conf"
  end

  def test_minimal_images_ship_libicu_and_a_writable_dotnet_root
    script = File.read(File.expand_path("../patches/ubuntu/files/minimal-install-target-tooling.sh", __dir__))
    releases = CONFIG.fetch("images").map { |image| image.fetch("id") }.grep(/-minimal-/).map { |id| id[/\Aubuntu\d+/] }.uniq

    refute_empty releases
    releases.each do |release|
      assert_match(/^  #{release}\) libicu_package=libicu\d+ ;;$/, script, release)
    end
    assert_includes script, 'apt-get install -y --no-install-recommends "${libicu_package}"'
    # actions/setup-dotnet installs there by default, without sudo.
    assert_includes script, "install -d -m 0777 /usr/share/dotnet"
  end

  def test_only_full_rolaunch_removes_the_systemd_start_deadline
    assert_includes File.read(FULL_ROLAUNCH_SCRIPT), "TimeoutStartSec=infinity"
    refute_includes File.read(MINIMAL_BASE_SCRIPT), "TimeoutStartSec=infinity"
  end

  def test_minimal_images_ship_mdadm
    script = File.read(MINIMAL_BASE_SCRIPT)
    runtime_packages = script[/run_logged_timeout "installing minimal runtime packages".*?\n\n/m]

    refute_nil runtime_packages
    assert_match(/^\s+mdadm(?:\s+\\)?$/, runtime_packages)
  end

  def test_full_rolaunch_powers_off_when_it_fails
    unit = File.read(FULL_ROLAUNCH_SCRIPT)[/cat > \/etc\/systemd\/system\/rolaunch\.service <<'EOF'\n(.*?)\nEOF\n/m, 1]

    assert_match(/\[Unit\]\n(?:[^\[\n].*\n)*FailureAction=poweroff\n/, "#{unit}\n")
    assert_includes File.read(README), "powers the instance off"
  end

  def test_ubuntu26_full_skips_upx_for_rolaunch
    require "open3"
    require "shellwords"
    require "tmpdir"

    Dir.mktmpdir("rolaunch-upx") do |dir|
      fake_bin = File.join(dir, "bin")
      Dir.mkdir(fake_bin)
      upx_log = File.join(dir, "upx.log")
      File.write(File.join(fake_bin, "mise"), <<~SH)
        #!/usr/bin/env bash
        set -euo pipefail
        while [[ $# -gt 0 && "$1" != "-o" ]]; do shift; done
        printf 'binary' > "$2"
      SH
      File.write(File.join(fake_bin, "upx"), <<~SH)
        #!/usr/bin/env bash
        echo "$@" >> #{Shellwords.escape(upx_log)}
      SH
      File.chmod(0o755, File.join(fake_bin, "mise"), File.join(fake_bin, "upx"))

      run_build = lambda do |image_id|
        dest = File.join(dir, "#{image_id}-rolaunch")
        script = <<~SH
          set -euo pipefail
          source #{Shellwords.escape(PATCH_LIB)}
          dist_dir=#{Shellwords.escape(File.join(dir, "dist"))}
          rolaunch_bin="${dist_dir}/rolaunch"
          goarch=amd64
          IMAGE_ID=#{Shellwords.escape(image_id)}
          build_rolaunch #{Shellwords.escape(dest)}
        SH
        stdout, stderr, status = Open3.capture3(
          { "PATH" => "#{fake_bin}:#{ENV.fetch("PATH")}" },
          "bash", "-c", script,
          chdir: File.expand_path("..", __dir__)
        )
        assert status.success?, "build_rolaunch(#{image_id}) failed: #{stdout} #{stderr}"
        assert_equal "binary", File.read(dest)
      end

      run_build.call("ubuntu26-full-x64")
      run_build.call("ubuntu26-full-arm64")
      refute_path_exists upx_log, "ubuntu26-full-* must not run upx on rolaunch"

      run_build.call("ubuntu26-minimal-x64")
      assert_path_exists upx_log, "non-full images should still compress rolaunch with upx"
    end
  end

  def test_ubuntu26_full_strips_ext4_orphan_file_during_build_reboot
    require "open3"

    runner_user = File.read(RUNNER_USER_SCRIPT)
    after_reboot = File.read(AFTER_REBOOT_SCRIPT)

    hook_block = runner_user[/^if \[ -d \/usr\/lib\/dracut\/modules\.d \].*^fi(?:\n|\z)/m]
    refute_nil hook_block

    module_setup = hook_block[/cat > "\$\{moddir\}\/module-setup\.sh" <<'EOF'\n(.*?)\nEOF\n/m, 1]
    strip_script = hook_block[/cat > "\$\{moddir\}\/strip-orphan\.sh" <<'EOF'\n(.*?)\nEOF\n/m, 1]
    refute_nil module_setup
    refute_nil strip_script

    _, stderr, status = Open3.capture3("bash", "-n", stdin_data: module_setup)
    assert status.success?, "module-setup.sh syntax error: #{stderr}"
    _, stderr, status = Open3.capture3("sh", "-n", stdin_data: strip_script)
    assert status.success?, "strip-orphan.sh syntax error: #{stderr}"

    assert_includes module_setup, "inst_multiple tune2fs e2fsck blkid"
    assert_includes module_setup, 'inst_hook pre-mount 99 "$moddir/strip-orphan.sh"'
    assert_includes strip_script, 'e2fsck -fp "$dev"'
    assert_includes strip_script, 'tune2fs -O ^orphan_file "$dev"'
    assert_operator strip_script.index('e2fsck -fp "$dev"'), :<, strip_script.index('tune2fs -O ^orphan_file "$dev"')

    assert_includes hook_block, 'add_dracutmodules+=" runs-on-strip-orphan "'
    assert_includes hook_block, "update-initramfs -u -k all"
    assert_includes hook_block, "grub-editenv /boot/grub/grubenv set initrdfail=1"
    assert_operator hook_block.index('add_dracutmodules+=" runs-on-strip-orphan "'), :<, hook_block.index("update-initramfs -u -k all")
    assert_operator hook_block.index("update-initramfs -u -k all"), :<, hook_block.index("grub-editenv /boot/grub/grubenv set initrdfail=1")

    cleanup_block = after_reboot[/^if \[ -d \/usr\/lib\/dracut\/modules\.d\/99runs-on-strip-orphan \].*?^fi\n/m]
    refute_nil cleanup_block
    assert_includes cleanup_block, "rm -rf /usr/lib/dracut/modules.d/99runs-on-strip-orphan /etc/dracut.conf.d/99-runs-on-strip-orphan.conf"
    assert_includes cleanup_block, "update-initramfs -u -k all"
    assert_includes cleanup_block, "ext4 orphan_file was not stripped during build reboot"
    assert_operator cleanup_block.index("rm -rf /usr/lib/dracut/modules.d/99runs-on-strip-orphan"), :<, cleanup_block.index("update-initramfs -u -k all")
  end

  def test_ubuntu26_full_fast_boot_systemd_and_rw_root
    full = File.read(FULL_ROLAUNCH_SCRIPT)
    descendant = File.read(DESCENDANT_ROLAUNCH_SCRIPT)
    direct = File.read(File.expand_path("../patches/ubuntu/files/prepare-direct-uefi.sh", __dir__))

    assert_includes full, "systemctl set-default multi-user.target"
    assert_includes full, "After=local-fs.target systemd-tmpfiles-setup.service systemd-resolved.service"
    assert_includes full, "After=network-pre.target systemd-modules-load.service systemd-sysctl.service systemd-sysusers.service"
    assert_includes full, "systemd-udev-trigger.service.d/10-prioritize-net.conf"
    assert_includes full, "--subsystem-match=net --action=add --settle"
    assert_includes full, "runs-on-ec2-blacklist.conf"
    refute_includes full, "remote-fs.target"
    refute_includes full, "systemd-coredump.socket"
    refute_includes full, "systemd-remount-fs.service.d"
    %w[
      podman-system-generator
      sshd-socket-generator
      systemd-cryptsetup-generator
      systemd-rc-local-generator
      systemd-ssh-generator
    ].each do |generator|
      refute_includes full, generator, "descendant-usable generator #{generator} must remain unmasked"
    end
    assert_includes full, "systemd-analyze verify --man=no rolaunch.service systemd-networkd.service systemd-udev-trigger.service"
    refute_includes descendant, "set-default"
    assert_includes direct, "errors=remount-ro"
    assert_includes direct, 'panic=-1'
  end

  def test_build_avoids_double_patch_and_unneeded_integration_clones
    build_script = File.read(File.expand_path("../bin/build", __dir__))
    sync_script = File.read(File.expand_path("../bin/sync", __dir__))

    assert_includes sync_script, "--no-patch"
    assert_includes sync_script, "unless options[:no_patch]"
    assert_includes build_script, 'system(sync_script, "--image-id", options[:image_id], "--no-patch")'
    assert_includes build_script, "next unless packer_template_content.include?(path)"
  end
end
