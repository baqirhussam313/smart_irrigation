"""Device alerts: a device that stopped talking, a sensor that sends nothing while its device is fine, and a low
battery voltage. Pure functions; the controller raises and resolves the alerts.

Alerts only: nothing here starts, stops or limits a pump, and no rule, decision or Gemini prompt reads it. The
freshness limit is the system's own `sensor_offline_seconds` (the one that already decides "online").
"""

from __future__ import annotations

from datetime import datetime

from rules import AlertSignal

DEVICE_OFFLINE = "device_offline"
SENSOR_SILENT = "sensor_silent"
LOW_BATTERY_VOLTAGE = "low_battery_voltage"


def _minutes(seconds: float) -> int:
    return max(1, int(seconds // 60))


def offline_devices(devices: list[dict], now: datetime, limit: int, parse) -> list[tuple[str, int]]:
    """(name, minutes silent) of every paired device that was heard before and not within `limit` seconds. A device
    that never connected, or one that is rebooting, is not reported."""
    out = []
    for d in devices:
        seen = parse(d.get("last_seen"))
        until = parse(d.get("reboot_until"))
        if seen is None or not d.get("paired", 1) or (until is not None and now < until):
            continue
        silent = (now - seen).total_seconds()
        if silent > limit:
            out.append((d["name"], _minutes(silent)))
    return out


def silent_sensors(sensors: list[dict], device_online: dict[str, bool], now: datetime, limit: int, parse) -> list[str]:
    """Names of the sensors whose device is online but that sent no reading within `limit` seconds (or never, once
    they are older than the limit). An offline device is reported by its own alert instead."""
    out = []
    for s in sensors:
        if not device_online.get(s["device_id"], False):
            continue
        seen = parse(s.get("last_seen")) or parse(s.get("created_at"))
        if seen is not None and (now - seen).total_seconds() > limit:
            out.append(s["name"])
    return out


def device_offline_signal(items: list[tuple[str, int]]) -> AlertSignal | None:
    if not items:
        return None
    text = "، ".join(f"«{name}» منذ {minutes} دقيقة" for name, minutes in items)
    return AlertSignal(DEVICE_OFFLINE, "warning", f"جهاز غير متصل: {text}. تحقق من الكهرباء والشبكة.")


def sensor_silent_signal(names: list[str]) -> AlertSignal | None:
    if not names:
        return None
    text = "، ".join(f"«{n}»" for n in names)
    return AlertSignal(SENSOR_SILENT, "warning", f"حساس لا يرسل قراءات رغم اتصال جهازه: {text}. تحقق من توصيله.")


def battery_voltage_signal(volts: float | None, threshold: float) -> AlertSignal | None:
    if volts is None or volts >= threshold:
        return None
    return AlertSignal(
        LOW_BATTERY_VOLTAGE, "warning",
        f"جهد بطارية الجهاز منخفض ({volts:.2f} فولت، الحد {threshold:.2f} فولت). اشحن البطارية أو استبدلها.",
    )
