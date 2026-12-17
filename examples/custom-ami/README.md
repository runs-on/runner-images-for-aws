# Build a custom runner AMI

This example installs the Protocol Buffers compiler (`protoc`) on `ubuntu24-full-x64` and saves a private AMI in your AWS account. Replace the install step with the tools your jobs need.

## Set up the build

[Install Packer](https://developer.hashicorp.com/packer/install) and choose a public subnet in the region where your runners launch. Packer needs [EC2 permissions](https://developer.hashicorp.com/packer/integrations/hashicorp/amazon#iam-task-or-instance-role) and `ssm:GetParameter` to read the base AMI ID from a RunsOn v3.5.0 or later stack.

From `examples/custom-ami`, make your local copies once.

```bash
cp -n install.example.sh install.sh
cp -n build.pkr.hcl.example build.pkr.hcl
```

1. Set `region`, `stack_name` and `subnet_id` in `build.pkr.hcl`. For arm64, use `ubuntu24-full-arm64` and `t4g.medium`.
2. Edit `install.sh` or try the example as written. Packer runs it as root. The last line checks the tool as `runner`, the account your jobs use.

If you build your own Linux binary, put it in `ami-files/`. Packer uploads everything in this directory to `/tmp/ami-files/` on the build instance. Keep credentials out of the directory and the script. For a binary named `acme-cli`, replace the package commands and version check in `install.sh` with these lines.

```bash
install -m 0755 /tmp/ami-files/acme-cli /usr/local/bin/acme-cli
sudo -u runner -H acme-cli --version
```

## Build and test

```bash
packer init .
packer validate .
packer build .
```

Packer launches a temporary EC2 instance and allows SSH from your public IP. [The template](runner.pkr.hcl) runs `install.sh`, then [finalize.sh](finalize.sh) removes the uploaded files, clears the build instance's boot state and disables SSH. AWS charges apply for the build instance and AMI storage.

Copy the new AMI ID from Packer's output and [test it in a Flex or Fleet job](https://runs-on.com/docs/runners/custom/building-ami/).

## Update the example

Run `git pull --ff-only`, review the changes and repeat the build commands. Git ignores `install.sh`, `build.pkr.hcl` and the files you add to `ami-files/`. Keep a private copy of your customizations so you can reproduce the build from a fresh checkout.
