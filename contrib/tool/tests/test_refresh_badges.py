"""Placeholder E2E recipe success must keep the existing unknown badge."""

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


def test_successful_placeholder_e2e_lane_is_unknown(tmp_path):
    doc = tmp_path / "testing.md"
    doc.write_text(badge_doc())
    refresh_badges.update_badge("e2e", 0, doc)
    assert "e2e%20tests-unknown-lightgrey" in doc.read_text()


def test_failed_placeholder_e2e_lane_is_red(tmp_path):
    doc = tmp_path / "testing.md"
    doc.write_text(badge_doc())
    refresh_badges.update_badge("e2e", 1, doc)
    assert "e2e%20tests-failing-red" in doc.read_text()
