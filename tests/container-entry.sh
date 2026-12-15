#!/usr/bin/env bash
# Entry point of the test image (tests/Dockerfile). The checkout is mounted
# read-only at /repo; copy what git would see (tracked plus untracked files
# that are not ignored, so local secrets/, audit/ and docker/ stay out) and
# .git, link the image's pinned tools where the Makefile expects them, run.
set -euo pipefail
cd /repo
git ls-files -z -co --exclude-standard | tar --null -T - -cf - | tar -C /work -xf -
cp -a /repo/.git /work/.git
cd /work
rm -rf iac/ansible/.venv iac/ansible/collections
ln -s /opt/venv iac/ansible/.venv
ln -s /opt/collections iac/ansible/collections
exec "$@"
