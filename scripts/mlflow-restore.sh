#!/usr/bin/env bash
# Rebuild MLflow's model registry from the signed manifests in S3.
#
# MLflow keeps its database in SQLite on an emptyDir (no PersistentVolume: see the README). A
# restarted or rescheduled MLflow pod starts empty, while every model, reference, card and
# manifest is still in s3://orbitwatch-mlflow-<account>/mlflow/. This runs the chart's
# orbitwatch-ml-restore Job, which registers each version again from its manifest (params,
# metrics, gate decision, files) and sets the champion alias to the version Git pins, so the next
# training run is compared with the model that actually serves.
#
# Usage (repo root):  bash scripts/mlflow-restore.sh
# Safe to run twice: versions already registered are left alone.
exec bash "$(dirname "$0")/p6.sh" mlflow-restore
