# GitHub Actions runner images for AWS

GitHub Actions Runner images for AWS, to be used with [RunsOn](https://runs-on.com/?ref=runner-images-for-aws), or for your own usage.

Official images are replicated and published every 15 days.

To preinstall your own software on an Ubuntu runner, [build a custom AMI with Packer](examples/custom-ami/).

## Supported images

### Linux

Those images are very close to 1-1 compatible with official GitHub Actions runner images. Some legacy or easily available through actions software has been removed to ensure faster boot times and lower disk usage.

* `ubuntu22-full-x64`
* `ubuntu22-full-arm64`
* `ubuntu24-full-x64`
* `ubuntu24-full-arm64`
* `ubuntu26-full-x64`
* `ubuntu26-full-arm64`

See the notes below for Ubuntu 26 specifics.

Minimal images only ship the GitHub Actions runner and Docker, for the fastest boot times. They boot quietly, name the network interface `eth0`, and do not load CPU microcode, which a virtual machine cannot apply. On UEFI instances they boot straight into a unified kernel image (UKI), without GRUB; x64 instance types without UEFI still boot through GRUB:

* `ubuntu24-minimal-x64`
* `ubuntu24-minimal-arm64`
* `ubuntu26-minimal-x64`
* `ubuntu26-minimal-arm64`

### Windows

These images are being aligned with upstream "full" Windows tooling (including Visual Studio/C++ and Hyper-V-related components where supported). Some legacy or easily available through actions software may still be removed to ensure faster boot times and lower disk usage. Availability of virtualization-dependent components can vary based on EC2 instance capabilities and build tooling support.

* `windows22-full-x64`
* `windows25-full-x64`: follows the recipe of GitHub's `windows-2025` and `windows-latest` labels (Visual Studio 2026 today). `upstream_windows` in `config.yml` records it, and the daily upstream lock job fails when GitHub moves the label or adds a Windows recipe.
* `windows25-gpu-x64`

### GPU

Those use the corresponding base images.
Linux GPU images include NVIDIA GPU drivers, CUDA toolkit, and container toolkit.
Windows GPU images include the AWS GRID driver plus the CUDA toolkit.

* `ubuntu22-gpu-x64`
* `ubuntu24-gpu-x64`
* `ubuntu24-gpu-arm64`
* `windows25-gpu-x64`

### StepSecurity

Those are the full Ubuntu images with the [StepSecurity](https://www.stepsecurity.io/) integration preinstalled:

* `ubuntu22-stepsecurity-x64`
* `ubuntu22-stepsecurity-arm64`
* `ubuntu24-stepsecurity-x64`
* `ubuntu24-stepsecurity-arm64`
* `ubuntu26-stepsecurity-x64`
* `ubuntu26-stepsecurity-arm64`

## Supported regions

- North Virginia (`us-east-1`)
- Ohio (`us-east-2`)
- Oregon (`us-west-2`)
- Ireland (`eu-west-1`)
- London (`eu-west-2`)
- Paris (`eu-west-3`)
- Frankfurt (`eu-central-1`)
- Mumbai (`ap-south-1`)
- Tokyo (`ap-northeast-1`)
- Singapore (`ap-southeast-1`)
- Sydney (`ap-southeast-2`)

## Find the AMI

For any image, search for:

*  name: `runs-on-v2.2-<IMAGE_ID>-*`
*  owner: `135269210855`

For instance, for the `ubuntu22-full-x64` image, search for:

*  name: `runs-on-v2.2-ubuntu22-full-x64-*`
*  owner: `135269210855`

## Notes

* SSH daemon is disabled by default, so be sure to enable it in a user-data script if needed.
* Full Ubuntu and Windows images, and their GPU and StepSecurity descendants, include [otel-cli](https://github.com/equinix-labs/otel-cli) (v0.4.5, on the `PATH`), to wrap workflow commands in spans for the runner's local OpenTelemetry collector. Minimal images do not.
* For full images, the new rolaunch boot path applies only to Ubuntu 26, including its GPU and StepSecurity descendants. Ubuntu 22 and 24 full images keep their existing cloud-init user-data path.
* Fresh Ubuntu 26 x64 UEFI launches use a one-shot direct kernel boot. Its command line skips the PS/2 keyboard and mouse probe (`i8042.nokbd i8042.noaux i8042.nopnp`), which EC2 has no use for and which takes about 0.5 s. GRUB stays first for reboots and legacy fallback. Ubuntu 26 arm64 stays on GRUB. Secure Boot is outside this fast-path contract and falls back through shim and GRUB.
* Ubuntu 26 full images and the minimal images boot `quiet` and preset the serial console's terminal type and size (`systemd.tty.term.console=linux`, 24 rows, 80 columns). systemd 259 otherwise queries the console three times and waits 333 ms for each reply, which nothing on `ttyS0` sends. Kernel messages stay in `dmesg` and the journal; rolaunch still logs to the console.
* On those Ubuntu 26 images, user data must be a raw, uncompressed shebang shell script. Rolaunch does not process cloud-config, multipart MIME, or compressed payloads and requires a reachable EC2 instance metadata endpoint.
* Every Ubuntu image, minimal included, ships the RunsOn bootstrap binaries (v0.1.17, v0.1.12 and v0.1.9), each checked against a pinned SHA-256 at build time (`patches/ubuntu/files/install-runs-on-bootstrap.sh`), so a RunsOn user data never downloads one at boot. On the rolaunch images, rolaunch runs the agent (RunsOn v3) or sandboxd (RunsOn v4) it prefetched from S3 instead; when that prefetch fails, the user data runs the bootstrap binary, which downloads it itself.
* On the rolaunch images, rolaunch reads the runner's `bin/` and its newest Node (`externals/node24`) once at boot, 32 reads at a time, alongside its other work. A fresh EBS volume otherwise fetches each block from its snapshot when the runner first reads it: the runner's first start and its first JavaScript action then take up to 1.4 s longer. It waits for the read, at most 30 s, before it exits; no unit is ordered after it.
* On the rolaunch images, rolaunch grows the root partition with `sfdisk` and `partx` (about 40 ms) before it runs the user data, and falls back to `growpart`, which takes 1 to 2 s at boot.
* On those Ubuntu 26 images, a failed rolaunch run, including a user-data script that exits non-zero, powers the instance off. Launch with `InstanceInitiatedShutdownBehavior=terminate` to have EC2 terminate it.
* On those Ubuntu 26 images, rolaunch gives up if it cannot reach the instance metadata endpoint within 60 seconds. While it waits, it logs the state of each network interface every 10 seconds and, if the endpoint is still unreachable after 15 seconds, asks `systemd-networkd` to configure them again.
* Ubuntu 26 uses `systemd-networkd` directly and disables cloud-init. This fast path supports a single primary ENA with IPv4 or dual-stack DHCP, including custom DHCP DNS and search domains.
* Ubuntu 26 does not support multi-ENI policy routing, secondary IP discovery, IPv6-only subnets, old Xen network drivers, or persistent netplan configuration. Use Ubuntu 22 or 24 when those network layouts are required.
* Every Ubuntu image (full on 22, 24 and 26, their GPU and StepSecurity descendants, and minimal) retries stalled connections to GitHub and AWS on a new source port during their first two minutes. In us-east-1, an instance launched during a few minutes that recur about every hour loses the SYNs of some of its new outbound connections for its first minute, and such a connection otherwise stays stalled for up to a minute. Until two minutes after boot, TCP to GitHub's and AWS's published addresses on port 443 leaves with a random source port, and each SYN retransmission, one second apart, gets a new one. `sudo nft list table ip ro_syn` shows the rule and its counter; its chain is empty after two minutes.
* On every Ubuntu image, `apt-get` waits up to 120 seconds for the dpkg lock instead of failing at once (`DPkg::Lock::Timeout`). An AWS account that has Amazon Inspector, Patch Manager or a Distributor association installs packages on each new instance a few seconds after the SSM agent registers, and a job that runs `apt-get install` in those seconds otherwise fails with `Could not get lock /var/lib/dpkg/lock-frontend`. `dpkg` run directly still fails at once.
* On every Ubuntu image, `apt-get update` skips the English package descriptions (`Acquire::Languages "none"`) and the command-not-found index (`Acquire::IndexTargets::deb::CNF`); upstream already skips the AppStream metadata, and Docker's Ubuntu images skip translations too. A first update downloads 11 to 15 MB less, and no longer runs the hook that loads that index into command-not-found's database, which takes 2 s on a 2-CPU x64 runner with Ubuntu 22 or 24. `apt-cache show` prints only the short description of a package, and the "can be installed with" hint of interactive shells keeps the database built with the image. Delete `/etc/apt/apt.conf.d/90-skip-unused-indexes` to get both back.
* For local validation, set `AMI_PUBLIC=false` to keep a full Ubuntu AMI private.

## Build and direct test network

Update [the GitHub Actions CloudFormation stack](cloudformation/github-actions-role.yml) in the AMI build account in `us-east-1` before merging the workflow change. Keep the existing IAM parameters and review the change set. The stack creates a dedicated VPC, three public subnets, internet routing, and an outbound-only security group for `bin/utils/launch-ami` sessions through Systems Manager.

The build and direct-test commands discover the stack's tagged subnets in their selected region. They choose an available subnet with a public IPv4 route that offers the requested instance type. To use a different subnet, pass `--subnet-id` explicitly. `launch-ami` also requires the stack-managed test security group in that VPC. AMI copies do not need a build VPC in each destination region.

Packer uses temporary security groups in the build VPC for SSH or WinRM from the builder's public IP. The boot measurement utilities also use caller-IP-scoped temporary groups. No standing inbound rules are added to the test group. The release workflow's functional tests still run on the separate RunsOn `env=bootstrap` stack, as does the associated runner provisioning. Inspector retains its own VPC.

Verify a build and an SSM test launch on the new network, and verify Windows WinRM with a Windows build, before removing the old subnets. Keep the GitHub `SUBNET_ID` secret until the workflow has switched over and any builds using the old workflow have finished. The updated workflow uses stack discovery, so the secret can then be removed.

## Abandoned Packer builders

The [daily cleanup](.github/workflows/cleanup-packers.yml) runs at 03:27 UTC in `us-east-1`. A manual dispatch only previews candidates.
It terminates running or stopped CI builders at least 24 hours old in the managed build subnets.
The build step times out after five hours. A cancelled job can leave its builder behind.

Only the build workflow sets `packer_owner=runner-images-for-aws-ci` on Packer instances.
Local builds default to `local`. Older instances without this tag require manual review.
Remove the `packer_owner` tag before keeping a CI builder for investigation.
Termination deletes volumes marked for deletion on termination. The cleanup leaves AMIs and security groups alone.

## Build provenance

`releases/` is generated build input and is not committed. `upstream.lock.yml`
pins the exact `actions/runner-images` revision used by every build. Run
`bin/update-upstream-lock` and commit the lock when intentionally updating
upstream. A nightly workflow runs the same update, validates every Ubuntu and
Windows sync/patch path, and commits the lock to `main` only when validation
succeeds.

Each build uploads a JSON provenance manifest. It records the repository and
upstream revisions, source AMI, patch and configuration digests, Packer and
plugin versions, and output AMI and snapshots. Releases emit a second manifest
that links each copied AMI and snapshot to the source build digest. Every output
carries its matching manifest digest and workflow URL in
`runs-on:provenance-digest` and `runs-on:provenance-uri` tags.

## Inspector AMI scanning

Deploy the AWS-native Inspector scanner stack from this repo:

```sh
AWS_PROFILE=<profile> make inspector-stack-deploy
```

The target defaults to `us-east-1`, stack name `runs-on-inspector-ami-scanner`, and notification email `security@runs-on.com`. Optional overrides:

```sh
AWS_REGION=us-east-1 \
INSPECTOR_STACK_NAME=runs-on-inspector-ami-scanner \
INSPECTOR_NOTIFICATION_EMAIL=security@runs-on.com \
make inspector-stack-deploy
```

The scanner runs every night on the latest dev and prod AMI of each opted-in image, and again whenever an AMI becomes available in the account: that run scans only the AMIs no run has taken yet (tag `inspector_scan_claimed_for`), so a new release or dev build is scanned within minutes and not twice.

The stack creates the scanner VPC, outbound-only temporary scan instances, IAM roles, encrypted S3 report bucket, SNS topic, EventBridge schedule, Lambda orchestration, and Step Functions workflow. Confirm the SNS email subscription before expecting notifications. A scan instance that finds no capacity is tried again in each of the three scanner subnets for 7.5 minutes; an execution ends as failed when one of its AMIs has no report, and the failure email names the image.

Amazon Inspector EC2 scanning must be enabled in `us-east-1` for the account. Reports are exported under `s3://<stack-report-bucket>/inspector/<image-id>/<channel>/<ami-id>/<UTC time>/`, each beside a record of its scan, `<UTC time>.json`, written before the report: the AMI's name (a report names its AMI only through the tags of its findings, so a report without findings does not), Inspector's coverage status and the findings counted when the report was asked for. A report without findings shows a clean image only if its record agrees.

AMI scanning is opt-in from `config.yml`. Add `inspect: true` to an image entry to scan the latest dev and prod AMIs matching `runs-on-dev-<image_id>-*` and `runs-on-v2.2-<image_id>-*`. Missing `inspect` defaults to `false`. On `windows25-full-x64`, Inspector checks the operating system only: each finding is a Microsoft update (KB) the AMI lacks, with the CVEs it fixes, and the tools installed on top of Windows are not checked. A Windows AMI built after the month's updates can have no finding at all. The `inspector_scan` AMI tag is scanner-owned state; do not manage it from Packer templates or `bin/copy-ami`.

The reports are explored at https://security.runs-on.com, a static site built by [runs-on/security](https://github.com/runs-on/security) twice a day. Its workflow reads this bucket through the stack's `ReportReaderRoleArn` role (GitHub OIDC, main branch of the `ReportReaderRepository` parameter, written as in the token's `sub` claim: `runs-on@<owner id>/security@<repository id>`, since that repository has immutable subjects; `INSPECTOR_REPORT_READER_REPOSITORY` overrides it) and needs two repository variables there: `AWS_ROLE_ARN` (that output) and `REPORTS_BUCKET` (the `ReportBucketName` output).

The stack template lives in [cloudformation/inspector-ami-scanner.yml](cloudformation/inspector-ami-scanner.yml).

## AMI cleanup

The daily cleanup checks every publication region in `config.yml` for both image
prefixes. `--region REGION` limits a manual run to one region, including regions
outside that list. Only AMIs owned by the authenticated account are considered.

- Production: keep the latest available public image in each family. Retire each
  predecessor ten days after its immediate available public successor was
  published in that region. Several releases within ten days can remain together.
- Development: delete every development image created more than seven days ago,
  including the newest or only version. This also covers copies outside us-east-1
  in the configured regions. Build preparation uses the same seven-day policy.

Publication writes the `runs-on:published-at` AMI tag after verifying that the
regional image is available and public. Reruns preserve it. Existing untagged
public images start their clock when cleanup first observes them; their creation
date cannot establish when publication completed. The initial apply therefore
records timestamps and grants existing predecessors a full ten-day window.

Preview both plans before applying:

```sh
bundle exec bin/utils/cleanup-amis --prod --dry-run --json /tmp/prod-cleanup.json
bundle exec bin/utils/cleanup-amis --dry-run --json /tmp/dev-cleanup.json
```

Dry-run never changes AWS resources, even with `--force`. It lists candidates,
retention reasons, timestamp initialization, and missing recovery protection.
Without `--dry-run`, the command prompts before applying; `--force` skips the
prompt. It verifies the entire plan before any deletion. `AMI_PREFIX` can narrow
the configured production or development prefix, as build preparation does.
The former `--all` bypass is removed.

### Seven-day recovery

Before enabling deletions, deploy the two Recycle Bin rules in each configured
region using the intended AWS account:

```sh
make ami-recycle-bin-deploy
```

The CloudFormation template `cloudformation/ami-recycle-bin.yml` protects AMIs
and snapshots tagged `creator=RunsOn`. Wait until the rules are `available`.
Cleanup refuses deletion when either the AMI or any backing snapshot lacks an
available seven-day rule. A dry-run reports missing protection without applying
anything. It never creates rules automatically.

The deployment identity needs CloudFormation deployment permissions and Recycle
Bin rule management permissions (`rbin:CreateRule`, `rbin:GetRule`,
`rbin:UpdateRule`, `rbin:DeleteRule`, and tagging permissions). The cleanup identity
needs `rbin:ListRules`, `rbin:GetRule`, `ec2:DescribeImages`,
`ec2:DescribeSnapshots`, `ec2:CreateTags`, `ec2:DeregisterImage`, and
`ec2:DeleteSnapshot`. The AWS CLI must be installed alongside the Ruby bundle.

Snapshots continue to incur storage charges during recovery retention. Restore
snapshots first, then the AMI, before the seven days expire. An AMI in Recycle Bin
cannot launch new instances. A restored old image still meets the cleanup age
policy, so pause automated cleanup before recovering it for extended use.

Old production prefixes and standalone orphan snapshots are outside this policy.
