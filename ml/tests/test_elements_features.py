"""Parsing and features: the same numbers in training and in the scorer."""

import math

import pytest

from orbitwatch_ml import elements
from orbitwatch_ml import features as F

ISS = (
    "ISS (ZARYA)\n"
    "1 25544U 98067A   26354.51782528  .00016717  00000-0  30270-3 0  9995\n"
    "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.49815245123456\n"
)


def test_csv_parses_every_row_with_its_launch(catalog):
    assert len(catalog) == 157
    assert all(es.launch and len(es.launch) == 8 for es in catalog)
    assert all(0 < es.mean_motion < 20 and 0 <= es.inclination <= 180 for es in catalog)


def test_csv_with_another_header_is_refused():
    with pytest.raises(ValueError, match="not an OMM CSV"):
        elements.parse_csv("NAME,LINE1\nx,y\n")


def test_tle_fields_and_assumed_decimal_point():
    (es,) = elements.parse_tle(ISS)
    assert es.norad_id == 25544 and es.launch == "1998-067"
    assert es.inclination == pytest.approx(51.6416) and es.eccentricity == pytest.approx(0.0006703)
    assert es.bstar == pytest.approx(0.30270e-3)
    assert es.mean_motion == pytest.approx(15.49815245)
    assert elements._tle_exp("-11606-4") == pytest.approx(-0.11606e-4)
    assert elements._tle_exp(" 00000+0") == 0.0


def test_iss_altitude_is_about_400_km():
    apogee, perigee = F.altitudes_km(15.498, 0.00067)
    assert 400 < perigee < apogee < 430


def test_launch_relative_features():
    a = elements.ElementSet(1, "A", 0, 15.0, 0.001, 53.0, 1e-4, "2024-001")
    b = a.shifted(norad_id=2, inclination=53.2)
    c = a.shifted(norad_id=3, inclination=58.0, mean_motion=15.6)
    lone = a.shifted(norad_id=4, launch="2024-999", inclination=97.0)
    launches = F.Launches([a, b, c, lone])
    raw = F.raw_values(c, 0, launches)
    assert raw["d_inclination_launch"] == pytest.approx(58.0 - 53.2)
    assert raw["d_mean_motion_launch"] == pytest.approx(0.6 / 15.0)
    # Alone on its launch: no reference, so no deviation (and no invented one)
    assert F.raw_values(lone, 0, launches)["d_inclination_launch"] == 0.0


def test_scaling_keeps_the_sign_and_compresses_tails():
    assert F.scale("inclination", 51.6) == 51.6  # as is
    assert F.scale("bstar", -1e-5) == pytest.approx(math.asinh(-1))
    assert F.scale("apogee_km", 400_000) < 10


def test_previous_set_must_be_an_hour_older():
    now = elements.ElementSet(7, "X", 10_000, 15.0, 0.0, 51.0, 0.0, "2000-001")
    close = now.shifted(epoch=10_000 - 60)
    old = now.shifted(epoch=10_000 - 7200, mean_motion=14.9)
    older = now.shifted(epoch=10_000 - 90_000)
    assert F.previous_sets([now], [close, older, old]) == {7: old}
    raw = F.raw_values(now, 10_000, F.Launches([now]), old)
    assert raw["d_mean_motion"] == pytest.approx(0.1)


def test_change_features_only_with_enough_history():
    assert F.choose_model_features(100, 10) == F.MODEL
    assert F.choose_model_features(100, 60) == F.MODEL + F.DELTA
    assert set(F.monitored(F.MODEL)) == set(F.INPUTS + F.MODEL)
