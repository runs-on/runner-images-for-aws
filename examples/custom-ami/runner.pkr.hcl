packer {
  required_plugins {
    amazon = {
      source  = "github.com/hashicorp/amazon"
      version = "~> 1.8"
    }
  }
}

source "amazon-ebs" "runner" {
  region        = local.region
  subnet_id     = local.subnet_id
  instance_type = local.instance_type
  source_ami    = local.source_ami
  ami_name      = "ci-tools-${local.base_image}-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  # Allow SSH from the machine running Packer for this build only.
  ssh_username                              = "ubuntu"
  associate_public_ip_address               = true
  temporary_security_group_source_public_ip = true

  user_data = <<-SCRIPT
    #!/bin/bash
    set -e
    systemctl unmask ssh.service
    systemctl start ssh.service
  SCRIPT
}

build {
  sources = ["source.amazon-ebs.runner"]

  # Upload local packages and binaries to /tmp/ami-files on the builder.
  provisioner "file" {
    source      = "${path.root}/ami-files"
    destination = "/tmp/"
  }

  provisioner "shell" {
    execute_command = "sudo -n bash '{{ .Path }}'"
    scripts = [
      "${path.root}/install.sh",
      "${path.root}/finalize.sh",
    ]
  }
}
