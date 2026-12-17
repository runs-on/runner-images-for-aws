#!/bin/bash
set -euo pipefail

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y protobuf-compiler
sudo -u runner -H protoc --version
