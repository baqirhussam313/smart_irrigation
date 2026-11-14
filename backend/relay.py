"""Commands for relay_esp32 devices: an ESP32 with one relay that switches one pump.

How it fits with the pump safety rules (rules.py), which stay the only place where limits live:

* An `on` command is written ONLY after the controller has started the pump, i.e. after the maximum run time,
  the cooldown and the daily cap were all checked (manual and automatic starts alike). Its length is the time
  left until the pump's own deadline, rounded DOWN to whole seconds, so it can never outlast that deadline.
* Every way a pump stops (user stop, emergency stop, mode change, AI, alarms, deadline, restart) ends in an
  `off` command through `ensure_off`. The board therefore follows the same state as the app.
* `current` is what the board asks for. An `on` that has run out (or whose pump is no longer running) is
  replaced by an `off` right there, so a board never sees an expired grant as still valid.
* The board decides nothing: it cannot start a pump, extend a run or change a limit. Its confirmation (ack)
  is recorded; a `failed` confirmation can only make the controller STOP the pump (see controller.relay_ack).

This module only writes pump_commands rows; it never starts or stops a pump itself.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timedelta
from math import floor

from security import AuditLogger
from store import Store, parse_dt

RELAY_DEVICE_TYPE = "relay_esp32"
GENERIC_DEVICE_TYPE = "generic"

# An `on` with less than this left is treated as over: the board gets whole seconds only, and a run it
# cannot be told to keep for a full second is not worth switching a relay for.
MIN_VALID_SECONDS = 1.0


def device_type_of(device: dict | None) -> str:
    """A device row's type; devices created before the column existed are 'generic'."""
    return (device or {}).get("device_type") or GENERIC_DEVICE_TYPE


class RelayCommands:
    def __init__(self, store: Store, audit: AuditLogger) -> None:
        self.store = store
        self.audit = audit

    def is_relay_pump(self, pump_id: int) -> bool:
        return self.store.pump_device_type(pump_id) == RELAY_DEVICE_TYPE

    # ------------------------------------------------------------ writing commands

    def _insert(self, pump_id: int, now: datetime, action: str, duration_sec: int, reason: str | None) -> dict:
        command_id = uuid.uuid4().hex
        self.store.add_pump_command(
            {
                "command_id": command_id, "pump_id": pump_id, "action": action, "duration_sec": duration_sec,
                "reason": reason, "created_at": now, "expires_at": now + timedelta(seconds=duration_sec),
            }
        )
        self.audit.log(
            "system", "pump_command", "ok",
            params={"pump_id": pump_id, "command_id": command_id, "action": action, "duration_sec": duration_sec, "reason": reason},
        )
        return self.store.get_pump_command(command_id)  # type: ignore[return-value]

    def issue_on(self, pump_id: int, now: datetime, deadline: datetime, actor: str) -> dict | None:
        """Tell the board to run until `deadline` (the pump's own, already safety-checked deadline)."""
        if not self.is_relay_pump(pump_id):
            return None
        duration = int(floor((deadline - now).total_seconds()))
        if duration < 1:
            return None  # nothing worth a relay click; the board stays off
        return self._insert(pump_id, now, "on", duration, actor)

    def ensure_off(self, pump_id: int, now: datetime, reason: str) -> dict | None:
        """Make the pump's newest command an `off`. A no-op for other device types and when it already is one."""
        if not self.is_relay_pump(pump_id):
            return None
        latest = self.store.latest_pump_command(pump_id)
        if latest is not None and latest["action"] == "off":
            return latest
        return self._insert(pump_id, now, "off", 0, reason)

    def current(self, pump_id: int, now: datetime, running: bool, stop_reason: str | None) -> dict:
        """The command the board should follow now, written first if the newest one is out of date."""
        latest = self.store.latest_pump_command(pump_id)
        if latest is None:
            return self._insert(pump_id, now, "off", 0, "initial")
        if latest["action"] == "on":
            left = (parse_dt(latest["expires_at"]) - now).total_seconds()  # type: ignore[operator]
            if not running or left < MIN_VALID_SECONDS:
                return self._insert(pump_id, now, "off", 0, stop_reason or "expired")
        return latest

    # ------------------------------------------------------------ what the board is shown

    @staticmethod
    def view(row: dict, now: datetime) -> dict:
        is_on = row["action"] == "on"
        remaining = 0
        if is_on:
            remaining = max(0, int(floor((parse_dt(row["expires_at"]) - now).total_seconds())))  # type: ignore[operator]
        return {
            "command_id": row["command_id"],
            "action": row["action"],
            "duration_sec": row["duration_sec"] if is_on else 0,
            "remaining_sec": remaining,
            "pump_id": row["pump_id"],
            "acked": row["acked_at"] is not None,
            "reason": None if is_on else row["reason"],
            "server_time": now,
        }

    @staticmethod
    def no_pump_view(now: datetime) -> dict:
        """A relay device that has no pump registered yet: always off, nothing to confirm."""
        return {
            "command_id": None, "action": "off", "duration_sec": 0, "remaining_sec": 0, "pump_id": None,
            "acked": False, "reason": "no_pump", "server_time": now,
        }
