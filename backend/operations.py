"""Operations log: what the system and the user did, read back for one screen and its CSV export.

Read only. It merges three records that already exist, and writes nothing:
- `decisions` (the AI / rules decision of each zone),
- `alerts` (raised and resolved),
- pump and mode commands from the audit log file (a fixed list of actions).

What leaves this module is deliberately small: time, zone, kind, action, result, who (user / system / ai /
device, never an IP address, a key or a token) and an Arabic message. No coordinates exist in these records
(the audit log stores counts only for map actions, and map actions are not part of this list anyway).
"""

from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone, tzinfo
from pathlib import Path

KINDS = ("pump", "mode", "decision", "alert")
MAX_LIMIT = 1000
MAX_AUDIT_BYTES = 16_000_000  # the rotating audit log keeps at most 6 x 2 MB

# Audit actions shown in the log, and their kind. Everything else in the audit file is ignored.
_AUDIT_KINDS = {
    "pump_start": "pump",
    "pump_stop": "pump",
    "pump_auto_stop": "pump",
    "pump_stop_all": "pump",
    "set_mode": "mode",
}

_STOP_REASONS_AR = {
    "manual_stop": "إيقاف يدوي",
    "max_runtime": "بلوغ الحد الأقصى للتشغيل المتواصل",
    "daily_cap": "بلوغ الحد اليومي",
    "device_offline": "انقطاع الجهاز",
    "emergency_stop": "إيقاف طوارئ",
    "pipe_leak": "اشتباه تسرب",
    "pump_failure": "اشتباه عطل المضخة",
    "reboot": "إعادة تشغيل الجهاز",
    "zone_deleted": "حذف المجموعة",
}

KIND_AR = {"pump": "مضخة", "mode": "وضع الري", "decision": "قرار", "alert": "تنبيه"}
ACTOR_AR = {"user": "المستخدم", "system": "النظام", "ai": "الذكاء الاصطناعي", "device": "الجهاز"}


@dataclass(frozen=True)
class Filters:
    zone_id: int | None = None
    kind: str | None = None
    since: date | None = None  # local day, inclusive
    until: date | None = None  # local day, inclusive
    limit: int = 200


def _parse(ts: str | None) -> datetime | None:
    if not ts:
        return None
    try:
        value = datetime.fromisoformat(str(ts).replace("Z", "+00:00"))
    except ValueError:
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def _actor(raw: str | None) -> str:
    raw = (raw or "").lower()
    if raw == "system":
        return "system"
    if raw == "ai":
        return "ai"
    if raw.startswith("device"):
        return "device"
    return "user"


def _audit_message(action: str, params: dict, result: str, message: str | None) -> str:
    reason = _STOP_REASONS_AR.get(str(params.get("reason") or ""), str(params.get("reason") or ""))
    if action == "pump_start":
        return "تشغيل مضخة" if result == "ok" else f"رُفض تشغيل مضخة{': ' + message if message else ''}"
    if action == "pump_stop":
        return f"إيقاف مضخة ({reason})" if reason else "إيقاف مضخة"
    if action == "pump_auto_stop":
        return f"إيقاف تلقائي لمضخة ({reason})" if reason else "إيقاف تلقائي لمضخة"
    if action == "pump_stop_all":
        return "إيقاف طوارئ لمضخات المجموعة" if params.get("zone_id") is not None else "إيقاف طوارئ لجميع المضخات"
    if action == "set_mode":
        text = "تفعيل الري التلقائي" if params.get("auto") else "تعطيل الري التلقائي"
        return f"{text} ({reason})" if reason else text
    return action


def _audit_files(log_file: Path) -> list[Path]:
    """Oldest first: control.log.5 ... control.log.1, control.log."""
    files = [Path(f"{log_file}.{i}") for i in range(5, 0, -1)] + [log_file]
    return [f for f in files if f.is_file()]


def read_audit(log_file: Path) -> list[dict]:
    """The whitelisted audit entries, newest last. A broken line is skipped, never an error."""
    entries: list[dict] = []
    budget = MAX_AUDIT_BYTES
    for path in _audit_files(log_file):
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        budget -= len(text)
        if budget < 0:
            break
        for line in text.splitlines():
            if '"action"' not in line:
                continue
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if isinstance(entry, dict) and entry.get("action") in _AUDIT_KINDS:
                entries.append(entry)
    return entries


class OperationsLog:
    def __init__(self, db, log_file: Path, tz: tzinfo) -> None:
        self._db = db
        self._log_file = Path(log_file)
        self._tz = tz

    def _window(self, f: Filters) -> tuple[datetime | None, datetime | None]:
        start = datetime.combine(f.since, datetime.min.time(), self._tz) if f.since else None
        end = datetime.combine(f.until + timedelta(days=1), datetime.min.time(), self._tz) if f.until else None
        return start, end

    def list(self, f: Filters) -> list[dict]:
        limit = max(1, min(int(f.limit), MAX_LIMIT))
        start, end = self._window(f)
        zones = {z["id"]: z["name"] for z in self._db.query("SELECT id, name FROM zones")}
        pump_zone = {p["id"]: p["zone_id"] for p in self._db.query("SELECT id, zone_id FROM pumps")}
        events: list[dict] = []

        def keep(ts: datetime | None, zone_id: int | None, kind: str) -> bool:
            if ts is None or (f.kind and f.kind != kind):
                return False
            if f.zone_id is not None and zone_id != f.zone_id:
                return False
            if start and ts < start:
                return False
            return not (end and ts >= end)

        def add(ts: datetime, zone_id: int | None, kind: str, action: str, result: str, actor: str, message: str):
            events.append(
                {
                    "ts": ts.astimezone(timezone.utc),
                    "zone_id": zone_id,
                    "zone_name": zones.get(zone_id) if zone_id is not None else None,
                    "kind": kind,
                    "action": action,
                    "result": result,
                    "actor": actor,
                    "message_ar": message,
                }
            )

        if f.kind in (None, "decision"):
            sql = "SELECT zone_id, ts, code, text_ar FROM decisions"
            params: list = []
            if f.zone_id is not None:
                sql += " WHERE zone_id = ?"
                params.append(f.zone_id)
            sql += " ORDER BY id DESC LIMIT ?"
            params.append(MAX_LIMIT * 5)
            for row in self._db.query(sql, params):
                ts = _parse(row["ts"])
                if keep(ts, row["zone_id"], "decision"):
                    add(ts, row["zone_id"], "decision", str(row["code"]), "ok", "ai", str(row["text_ar"]))

        if f.kind in (None, "alert"):
            for row in self._db.query(
                "SELECT zone_id, type, severity, message_ar, created_at, resolved_at FROM alerts ORDER BY created_at DESC LIMIT ?",
                (MAX_LIMIT * 5,),
            ):
                raised = _parse(row["created_at"])
                if keep(raised, row["zone_id"], "alert"):
                    add(raised, row["zone_id"], "alert", f"alert_{row['type']}", row["severity"], "system",
                        f"تنبيه: {row['message_ar']}")
                resolved = _parse(row["resolved_at"])
                if keep(resolved, row["zone_id"], "alert"):
                    add(resolved, row["zone_id"], "alert", f"alert_{row['type']}_resolved", "ok", "system",
                        f"انتهى التنبيه: {row['message_ar']}")

        if f.kind in (None, "pump", "mode"):
            for entry in read_audit(self._log_file):
                action = entry["action"]
                kind = _AUDIT_KINDS[action]
                params = entry.get("params") if isinstance(entry.get("params"), dict) else {}
                zone_id = params.get("zone_id")
                if zone_id is None and params.get("pump_id") is not None:
                    zone_id = pump_zone.get(params.get("pump_id"))
                zone_id = zone_id if isinstance(zone_id, int) else None
                ts = _parse(entry.get("ts"))
                if not keep(ts, zone_id, kind):
                    continue
                result = "ok" if entry.get("result") == "ok" else "refused"
                add(ts, zone_id, kind, action, result, _actor(entry.get("actor")),
                    _audit_message(action, params, result, entry.get("message")))

        events.sort(key=lambda e: e["ts"], reverse=True)
        return events[:limit]
