"""Security audit checks (see docs/SECURITY.md): each test is the evidence for one row of that table."""

from __future__ import annotations

from conftest import ADMIN


# ---------------------------------------------------------------- CWE-532: no coordinates in the audit log


def test_system_location_change_is_audited_without_coordinates(client, tmp_path):
    lat, lon = 30.508517, 47.783511
    response = client.put("/api/settings/location", json={"latitude": lat, "longitude": lon, "name": "x"}, headers=ADMIN)
    assert response.status_code == 200, response.text
    log_text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert '"action": "set_location"' in log_text
    assert "30.5085" not in log_text and "47.7835" not in log_text
