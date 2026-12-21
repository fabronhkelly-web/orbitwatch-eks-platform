#!/usr/bin/env bash
# Regenerate ml/requirements-*.txt from ml/requirements-*.in: every transitive dependency pinned,
# with its hashes, for Linux x86_64 and Python 3.12 (what the images run), wherever this runs.
# The images and CI install them with --require-hashes, so a package that changes on PyPI
# after it was locked fails the build instead of getting in.
# Usage (repo root):  bash scripts/ml-lock.sh        (needs uv: pip install uv==0.14.0)
set -euo pipefail
UV=${UV:-uv}
cd ml
for f in ml anomaly dev; do
  $UV pip compile --quiet --generate-hashes --python-version 3.12 --python-platform x86_64-manylinux_2_28 \
    --custom-compile-command "bash scripts/ml-lock.sh" "requirements-$f.in" -o "requirements-$f.txt"
done
echo "Locked: $(grep -c '==' requirements-ml.txt) packages (ml), $(grep -c '==' requirements-anomaly.txt) (anomaly), $(grep -c '==' requirements-dev.txt) (dev)"
