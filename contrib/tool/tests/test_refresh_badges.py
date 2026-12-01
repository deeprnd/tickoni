"""Badge status must not claim tests ran when an E2E lane is unwired."""

import importlib.util
from pathlib import Path


script = Path(__file__).resolve().parents[1] / "readme" / "refresh-badges.py"
spec = importlib.util.spec_from_file_location("refresh_badges", script)
refresh_badges = importlib.util.module_from_spec(spec)
spec.loader.exec_module(refresh_badges)


def badge_doc() -> str:
    return (
        "<!-- badge:e2e:start -->\n"
        '  <img alt="E2E Tests" src="old" />\n'
        "<!-- badge:e2e:end -->\n"
    )


def test_successful_unwired_e2e_lane_is_neutral(tmp_path):
    doc = tmp_path / "testing.md"
    doc.write_text(badge_doc())
    refresh_badges.update_badge("e2e", 0, doc)
    assert "e2e%20tests-not%20wired-lightgrey" in doc.read_text()


def test_failed_unwired_e2e_lane_is_red(tmp_path):
    doc = tmp_path / "testing.md"
    doc.write_text(badge_doc())
    refresh_badges.update_badge("e2e", 1, doc)
    assert "e2e%20tests-failing-red" in doc.read_text()
