#!/bin/bash -e
################################################################################
##  File:  configure-apt-skip-indexes.sh
##  Desc:  Make apt-get update skip indexes that runner jobs never read
################################################################################

# Minimal images run this through `bash <script>`, which ignores the shebang's -e.
set -e

# Besides the package lists, apt-get update downloads the English package
# descriptions (Translation-en) and the command-not-found index (Commands),
# 11 to 15 MB in all, then a hook loads that index into command-not-found's
# SQLite database: 2 s of CPU on a 2-CPU x64 runner with Ubuntu 22 or 24.
# Jobs read neither. apt-cache show falls back to the short description, and
# the "can be installed with" hint, shown only in interactive shells, keeps
# the database built with the image: the hook leaves it alone when it finds
# no index. Upstream already skips the AppStream metadata (90-index-targets),
# and Docker's Ubuntu images skip translations too (docker-no-languages).
# Delete this file to get them back.
cat > /etc/apt/apt.conf.d/90-skip-unused-indexes <<'CONF'
Acquire::Languages "none";
Acquire::IndexTargets::deb::CNF::DefaultEnabled "false";
CONF
