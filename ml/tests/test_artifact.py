"""The signed manifest: a tampered artifact is refused, and so is anything Git didn't pin."""

import json

import pytest

from orbitwatch_ml import artifact


@pytest.fixture
def release(tmp_path, signer):
    """A released artifact: files, manifest, signature, and what Git pins."""
    (tmp_path / "model.skops").write_bytes(b"model bytes")
    (tmp_path / "reference.json").write_text("{}")
    manifest = artifact.write_manifest(tmp_path, [tmp_path / "model.skops", tmp_path / "reference.json"],
                                       {"model_version": "3", "run_id": "r1"})
    data = manifest.read_bytes()
    return tmp_path, data, signer.sign(data), artifact.sha256_bytes(data)


def test_a_released_artifact_verifies(release, signer):
    directory, manifest, bundle, pin = release
    doc = artifact.verify_manifest(manifest, bundle, pin, "3", signer)
    artifact.verify_files(directory, doc)
    assert set(doc["files"]) == {"model.skops", "reference.json"}


def test_manifest_is_canonical(release, tmp_path):
    directory, manifest, _, _ = release
    again = artifact.render_manifest([directory / "model.skops", directory / "reference.json"],
                                     {"run_id": "r1", "model_version": "3"})
    assert again == manifest


def test_a_changed_model_file_is_refused(release, signer):
    directory, manifest, bundle, pin = release
    (directory / "model.skops").write_bytes(b"model bytes with a payload")
    doc = artifact.verify_manifest(manifest, bundle, pin, "3", signer)  # the manifest itself is fine
    with pytest.raises(artifact.Refused) as err:
        artifact.verify_files(directory, doc)
    assert [code for code, _ in err.value.reasons] == ["digest"]


def test_a_changed_manifest_that_matches_the_changed_file_is_refused(release, signer):
    """The attacker who rewrites both: the digests agree, but the signature and the pin don't."""
    directory, manifest, bundle, pin = release
    (directory / "model.skops").write_bytes(b"model bytes with a payload")
    doc = json.loads(manifest)
    doc["files"]["model.skops"]["sha256"] = artifact.sha256_file(directory / "model.skops")
    forged = (json.dumps(doc, indent=1, sort_keys=True) + "\n").encode()
    with pytest.raises(artifact.Refused) as err:
        artifact.verify_manifest(forged, bundle, pin, "3", signer)
    assert [code for code, _ in err.value.reasons] == ["pin", "signature"]


def test_a_forged_manifest_with_its_own_pin_still_fails_the_signature(release, signer):
    """Even if Git were changed to pin the forged manifest, nobody but CI can sign it."""
    _, manifest, bundle, _ = release
    forged = manifest.replace(b'"run_id": "r1"', b'"run_id": "r2"')
    with pytest.raises(artifact.Refused) as err:
        artifact.verify_manifest(forged, bundle, artifact.sha256_bytes(forged), "3", signer)
    assert [code for code, _ in err.value.reasons] == ["signature"]


def test_no_signature_is_refused(release, signer):
    _, manifest, _, pin = release
    with pytest.raises(artifact.Refused, match="signature: ValueError: no signature bundle"):
        artifact.verify_manifest(manifest, None, pin, "3", signer)


def test_another_version_than_git_pins_is_refused(release, signer):
    _, manifest, bundle, pin = release
    with pytest.raises(artifact.Refused) as err:
        artifact.verify_manifest(manifest, bundle, pin, "4", signer)
    assert [code for code, _ in err.value.reasons] == ["version"]


def test_a_file_name_with_a_path_is_refused(signer):
    doc = {"schema": 1, "model": "orbit-anomaly", "model_version": "1",
           "files": {"../../etc/passwd": {"sha256": "0" * 64, "bytes": 1}}}
    data = json.dumps(doc).encode()
    with pytest.raises(artifact.Refused, match="unsafe file names"):
        artifact.verify_manifest(data, signer.sign(data), artifact.sha256_bytes(data), "1", signer)


def test_a_missing_file_is_refused(release, signer):
    directory, manifest, bundle, pin = release
    (directory / "reference.json").unlink()
    with pytest.raises(artifact.Refused, match="reference.json is missing"):
        artifact.verify_files(directory, artifact.verify_manifest(manifest, bundle, pin, "3", signer))
