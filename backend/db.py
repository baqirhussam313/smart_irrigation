"""SQLite connection, schema and a small thread-safe query helper.

One connection is shared by all request threads. Every statement runs under an
RLock, and `transaction()` groups many statements into a single commit (nested
calls join the outer transaction).
"""

from __future__ import annotations

import sqlite3
import threading
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator, Sequence

SCHEMA_VERSION = 11

SCHEMA_V1 = """
CREATE TABLE meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE devices (
    id             TEXT PRIMARY KEY,
    name           TEXT NOT NULL,
    token_hash     TEXT NOT NULL UNIQUE,
    simulated      INTEGER NOT NULL DEFAULT 0,
    is_legacy      INTEGER NOT NULL DEFAULT 0,
    created_at     TEXT NOT NULL,
    last_seen      TEXT,
    wifi_rssi      INTEGER,
    reboot_until   TEXT,
    pending_reboot INTEGER NOT NULL DEFAULT 0,
    pending_sync   INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE plants (
    id               TEXT PRIMARY KEY,
    name_ar          TEXT NOT NULL,
    name_en          TEXT NOT NULL DEFAULT '',
    scientific_name  TEXT NOT NULL DEFAULT '',
    kc               REAL CHECK (kc IS NULL OR (kc > 0 AND kc <= 1.5)),
    kc_source_note   TEXT,
    moisture_min     REAL NOT NULL,
    moisture_target  REAL NOT NULL,
    nitrogen         REAL NOT NULL,
    phosphorus       REAL NOT NULL,
    potassium        REAL NOT NULL,
    description_ar   TEXT NOT NULL DEFAULT '',
    template_id      TEXT,
    created_at       TEXT NOT NULL
);

CREATE TABLE zones (
    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
    name                  TEXT NOT NULL UNIQUE,
    plant_id              TEXT REFERENCES plants(id),
    area_m2               REAL NOT NULL DEFAULT 0 CHECK (area_m2 >= 0),
    irrigation_type       TEXT NOT NULL DEFAULT 'drip',
    irrigation_efficiency REAL NOT NULL DEFAULT 0.9 CHECK (irrigation_efficiency > 0 AND irrigation_efficiency <= 1),
    baseline_daily_liters REAL NOT NULL DEFAULT 240 CHECK (baseline_daily_liters >= 0),
    auto_mode             INTEGER NOT NULL DEFAULT 0,
    created_at            TEXT NOT NULL
);

CREATE TABLE sensors (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id       TEXT NOT NULL REFERENCES devices(id),
    zone_id         INTEGER REFERENCES zones(id),
    name            TEXT NOT NULL,
    last_reading_id INTEGER,
    last_seen       TEXT,
    created_at      TEXT NOT NULL
);

CREATE TABLE pumps (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id          TEXT NOT NULL REFERENCES devices(id),
    zone_id            INTEGER REFERENCES zones(id),
    kind               TEXT NOT NULL CHECK (kind IN ('water', 'fertilizer')),
    name               TEXT NOT NULL,
    flow_lpm           REAL CHECK (flow_lpm IS NULL OR flow_lpm > 0),
    running            INTEGER NOT NULL DEFAULT 0,
    started_at         TEXT,
    deadline           TEXT,
    deadline_reason    TEXT NOT NULL DEFAULT 'max_runtime',
    accounted_until    TEXT,
    last_stopped_at    TEXT,
    last_stop_reason   TEXT,
    daily_used_liters  REAL NOT NULL DEFAULT 0,
    day                TEXT,
    started_by         TEXT,
    created_at         TEXT NOT NULL
);

CREATE TABLE readings (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    sensor_id        INTEGER NOT NULL REFERENCES sensors(id),
    device_id        TEXT NOT NULL,
    zone_id          INTEGER,
    ts               TEXT NOT NULL,
    moisture         REAL NOT NULL,
    nitrogen         REAL NOT NULL,
    phosphorus       REAL NOT NULL,
    potassium        REAL NOT NULL,
    soil_temperature REAL,
    reservoir_level  REAL,
    battery          REAL,
    wifi_rssi        INTEGER
);
CREATE INDEX idx_readings_sensor ON readings(sensor_id, id);
CREATE INDEX idx_readings_ts ON readings(ts);

CREATE TABLE alerts (
    id           TEXT PRIMARY KEY,
    zone_id      INTEGER,
    type         TEXT NOT NULL,
    severity     TEXT NOT NULL,
    message_ar   TEXT NOT NULL,
    created_at   TEXT NOT NULL,
    updated_at   TEXT NOT NULL,
    active       INTEGER NOT NULL DEFAULT 1,
    acknowledged INTEGER NOT NULL DEFAULT 0,
    resolved_at  TEXT
);
CREATE INDEX idx_alerts_lookup ON alerts(zone_id, type, active);

CREATE TABLE decisions (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    zone_id           INTEGER NOT NULL REFERENCES zones(id),
    ts                TEXT NOT NULL,
    code              TEXT NOT NULL,
    text_ar           TEXT NOT NULL,
    water_action      INTEGER,
    fertilizer_action INTEGER
);
CREATE INDEX idx_decisions_zone ON decisions(zone_id, id);

CREATE TABLE daily_stats (
    zone_id           INTEGER NOT NULL REFERENCES zones(id),
    day               TEXT NOT NULL,
    water_liters      REAL NOT NULL DEFAULT 0,
    fertilizer_liters REAL NOT NULL DEFAULT 0,
    volume_estimated  INTEGER NOT NULL DEFAULT 0,
    moisture_sum      REAL NOT NULL DEFAULT 0,
    nitrogen_sum      REAL NOT NULL DEFAULT 0,
    phosphorus_sum    REAL NOT NULL DEFAULT 0,
    potassium_sum     REAL NOT NULL DEFAULT 0,
    samples           INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (zone_id, day)
);
"""


# What a sensor measures: moisture, npk, temperature or water_level (validated by the API models).
MIGRATION_V2 = """
ALTER TABLE sensors ADD COLUMN kind TEXT NOT NULL DEFAULT 'moisture';
"""


# Device pairing: a device waits (paired = 0) until it presents a single-use code. Only code hashes are stored.
MIGRATION_V3 = """
ALTER TABLE devices ADD COLUMN paired INTEGER NOT NULL DEFAULT 1;
ALTER TABLE devices ADD COLUMN hardware_id TEXT;
CREATE TABLE pairing_codes (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    code_hash  TEXT NOT NULL,
    device_id  TEXT NOT NULL REFERENCES devices(id),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    used_at    TEXT
);
CREATE INDEX idx_pairing_hash ON pairing_codes(code_hash);
"""


# Irrigation timing: an optional per-zone location, a per-zone notifications switch and the timing reason of each decision.
MIGRATION_V4 = """
ALTER TABLE zones ADD COLUMN latitude REAL;
ALTER TABLE zones ADD COLUMN longitude REAL;
ALTER TABLE zones ADD COLUMN location_name TEXT;
ALTER TABLE zones ADD COLUMN notifications_enabled INTEGER NOT NULL DEFAULT 1;
ALTER TABLE decisions ADD COLUMN timing_code TEXT;
"""


# Gemini advisor: pending suggestions, approved overrides with an audit trail, and a log of every call (no secrets).
MIGRATION_V5 = """
CREATE TABLE plant_advice (
    id                 TEXT PRIMARY KEY,
    plant_id           TEXT NOT NULL REFERENCES plants(id),
    created_at         TEXT NOT NULL,
    status             TEXT NOT NULL CHECK (status IN ('pending', 'approved', 'rejected', 'superseded')),
    summary_ar         TEXT NOT NULL,
    watering_notes_ar  TEXT NOT NULL,
    fertilizer_notes_ar TEXT NOT NULL,
    warning_signs_ar   TEXT NOT NULL,
    suggested_json     TEXT,
    confidence         TEXT,
    model              TEXT NOT NULL,
    decided_at         TEXT
);
CREATE INDEX idx_plant_advice_plant ON plant_advice(plant_id, created_at);
CREATE TABLE plant_overrides (
    plant_id   TEXT NOT NULL REFERENCES plants(id),
    field      TEXT NOT NULL,
    value      REAL NOT NULL,
    advice_id  TEXT NOT NULL,
    actor      TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY (plant_id, field)
);
CREATE TABLE plant_audit (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    plant_id  TEXT NOT NULL,
    field     TEXT NOT NULL,
    old_value REAL,
    new_value REAL NOT NULL,
    actor     TEXT NOT NULL,
    advice_id TEXT NOT NULL,
    ts        TEXT NOT NULL
);
CREATE TABLE ai_calls (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    ts            TEXT NOT NULL,
    feature       TEXT NOT NULL,
    subject       TEXT NOT NULL,
    input_summary TEXT NOT NULL,
    status        TEXT NOT NULL
);
CREATE INDEX idx_ai_calls_quota ON ai_calls(feature, subject, status, ts);
"""

# 2D field map. Layout is display-only: a zone's rectangle (fractions of the map, 0..1) and a sensor's or pump's
# position INSIDE its zone's rectangle (fractions of that rectangle). NULL means "not placed yet, place it automatically".
# pos_zone remembers which zone the position was drawn for, so moving a sensor or pump to another zone drops it.
# Nothing here is read by the pump controller or the irrigation rules.
MIGRATION_V6 = """
ALTER TABLE zones ADD COLUMN layout_x REAL CHECK (layout_x IS NULL OR (layout_x >= 0 AND layout_x <= 1));
ALTER TABLE zones ADD COLUMN layout_y REAL CHECK (layout_y IS NULL OR (layout_y >= 0 AND layout_y <= 1));
ALTER TABLE zones ADD COLUMN layout_w REAL CHECK (layout_w IS NULL OR (layout_w > 0 AND layout_w <= 1));
ALTER TABLE zones ADD COLUMN layout_h REAL CHECK (layout_h IS NULL OR (layout_h > 0 AND layout_h <= 1));
ALTER TABLE sensors ADD COLUMN pos_x REAL CHECK (pos_x IS NULL OR (pos_x >= 0 AND pos_x <= 1));
ALTER TABLE sensors ADD COLUMN pos_y REAL CHECK (pos_y IS NULL OR (pos_y >= 0 AND pos_y <= 1));
ALTER TABLE sensors ADD COLUMN pos_zone INTEGER;
ALTER TABLE pumps ADD COLUMN pos_x REAL CHECK (pos_x IS NULL OR (pos_x >= 0 AND pos_x <= 1));
ALTER TABLE pumps ADD COLUMN pos_y REAL CHECK (pos_y IS NULL OR (pos_y >= 0 AND pos_y <= 1));
ALTER TABLE pumps ADD COLUMN pos_zone INTEGER;
"""


# Phase C2: the land boundary drawn on a real map. Every column is nullable, so zones that never drew one keep working
# exactly as before. The boundary is display and estimation only: no pump, rule or decision reads it.
MIGRATION_V7 = """
ALTER TABLE zones ADD COLUMN boundary_json TEXT;
ALTER TABLE zones ADD COLUMN land_type TEXT CHECK (land_type IS NULL OR land_type IN ('farmland', 'garden', 'other'));
ALTER TABLE zones ADD COLUMN boundary_area_m2 REAL CHECK (boundary_area_m2 IS NULL OR boundary_area_m2 > 0);
ALTER TABLE zones ADD COLUMN center_lat REAL CHECK (center_lat IS NULL OR (center_lat >= -90 AND center_lat <= 90));
ALTER TABLE zones ADD COLUMN center_lon REAL CHECK (center_lon IS NULL OR (center_lon >= -180 AND center_lon <= 180));
"""


# Phase C2 stage 2: real coordinates of sensors and pumps on the land. Nullable like the 2D position: an item without
# them is simply not placed on the real map. Display only: no pump, rule or decision reads them.
MIGRATION_V8 = """
ALTER TABLE sensors ADD COLUMN geo_lat REAL CHECK (geo_lat IS NULL OR (geo_lat >= -90 AND geo_lat <= 90));
ALTER TABLE sensors ADD COLUMN geo_lon REAL CHECK (geo_lon IS NULL OR (geo_lon >= -180 AND geo_lon <= 180));
ALTER TABLE pumps ADD COLUMN geo_lat REAL CHECK (geo_lat IS NULL OR (geo_lat >= -90 AND geo_lat <= 90));
ALTER TABLE pumps ADD COLUMN geo_lon REAL CHECK (geo_lon IS NULL OR (geo_lon >= -180 AND geo_lon <= 180));
"""


# Phase C2 stage 3: irrigation elements (sprinklers and drip lines) drawn on a zone's land. Advisory estimates only:
# no pump, rule, decision or Gemini prompt reads this table. Deleting a zone deletes its elements.
MIGRATION_V9 = """
CREATE TABLE irrigation_elements (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    zone_id       INTEGER NOT NULL REFERENCES zones(id) ON DELETE CASCADE,
    kind          TEXT NOT NULL CHECK (kind IN ('sprinkler', 'drip_line')),
    geometry_json TEXT NOT NULL,
    radius_m      REAL CHECK (radius_m IS NULL OR (radius_m >= 0.5 AND radius_m <= 50)),
    flow_lpm      REAL CHECK (flow_lpm IS NULL OR (flow_lpm >= 0.1 AND flow_lpm <= 200)),
    spacing_cm    REAL CHECK (spacing_cm IS NULL OR (spacing_cm >= 5 AND spacing_cm <= 200)),
    emitter_lph   REAL CHECK (emitter_lph IS NULL OR (emitter_lph >= 0.1 AND emitter_lph <= 20)),
    wet_width_m   REAL CHECK (wet_width_m IS NULL OR (wet_width_m >= 0.1 AND wet_width_m <= 3)),
    created_at    TEXT NOT NULL,
    CHECK (kind <> 'sprinkler' OR (radius_m IS NOT NULL AND flow_lpm IS NOT NULL)),
    CHECK (kind <> 'drip_line' OR (spacing_cm IS NOT NULL AND emitter_lph IS NOT NULL AND wet_width_m IS NOT NULL))
);
CREATE INDEX idx_irrigation_elements_zone ON irrigation_elements(zone_id);
"""


# Device alerts: the battery voltage a device may report with a reading (volts). Nullable, so every older reading and
# every device that does not send it keeps working. It only raises an alert; no pump or rule reads it.
MIGRATION_V10 = """
ALTER TABLE readings ADD COLUMN battery_v REAL CHECK (battery_v IS NULL OR (battery_v >= 0 AND battery_v <= 30));
"""


# Relay devices (an ESP32 that switches one pump through a relay). devices.device_type is NULL ('generic') for every device
# that existed before, so nothing changes for them. pump_commands records what a relay was told (on or off, for how many
# seconds) and whether the board confirmed it. A command is written only AFTER the pump safety checks (maximum run,
# cooldown, daily cap) have passed, and its length never exceeds the pump's own deadline; the board decides nothing.
MIGRATION_V11 = """
ALTER TABLE devices ADD COLUMN device_type TEXT CHECK (device_type IS NULL OR device_type IN ('generic', 'relay_esp32'));
CREATE TABLE pump_commands (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    command_id   TEXT NOT NULL UNIQUE,
    pump_id      INTEGER NOT NULL REFERENCES pumps(id) ON DELETE CASCADE,
    action       TEXT NOT NULL CHECK (action IN ('on', 'off')),
    duration_sec INTEGER NOT NULL CHECK (duration_sec >= 0 AND duration_sec <= 86400),
    reason       TEXT,
    created_at   TEXT NOT NULL,
    expires_at   TEXT NOT NULL,
    acked_at     TEXT,
    ack_state    TEXT CHECK (ack_state IS NULL OR ack_state IN ('applied', 'failed')),
    ack_detail   TEXT
);
CREATE INDEX idx_pump_commands_pump ON pump_commands(pump_id, id);
"""


def backup_before_upgrade(conn: sqlite3.Connection, path: str, from_version: int) -> Path:
    """A full copy (SQLite backup API, so the WAL is included) next to the database, before any migration runs."""
    source = Path(path)
    target = source.with_name(f"{source.stem}_backup_v{from_version}_before_v{SCHEMA_VERSION}{source.suffix}")
    n = 1
    while target.exists():
        target = source.with_name(f"{source.stem}_backup_v{from_version}_before_v{SCHEMA_VERSION}_{n}{source.suffix}")
        n += 1
    copy = sqlite3.connect(str(target))
    try:
        conn.backup(copy)
    finally:
        copy.close()
    return target


class Database:
    def __init__(self, path: Path | str) -> None:
        self.path = str(path)
        self.in_memory = self.path == ":memory:"
        if not self.in_memory:
            Path(self.path).parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self._depth = 0
        self.backup_path: Path | None = None  # set when an older file was copied before a migration
        self._conn = sqlite3.connect(self.path, check_same_thread=False, isolation_level=None, timeout=15)
        self._conn.row_factory = sqlite3.Row
        self._conn.execute("PRAGMA foreign_keys = ON")
        if not self.in_memory:
            self._conn.execute("PRAGMA journal_mode = WAL")
            self._conn.execute("PRAGMA synchronous = NORMAL")
        self._migrate()

    def _migrate(self) -> None:
        with self._lock:
            version = self._conn.execute("PRAGMA user_version").fetchone()[0]
            if version > SCHEMA_VERSION:
                raise RuntimeError("database was created by a newer version of the backend")
            if 0 < version < SCHEMA_VERSION and not self.in_memory:
                self.backup_path = backup_before_upgrade(self._conn, self.path, version)
            if version == 0:
                self._conn.executescript("BEGIN;" + SCHEMA_V1 + "PRAGMA user_version = 1; COMMIT;")
                version = 1
            if version == 1:
                self._conn.executescript("BEGIN;" + MIGRATION_V2 + "PRAGMA user_version = 2; COMMIT;")
                version = 2
            if version == 2:
                self._conn.executescript("BEGIN;" + MIGRATION_V3 + "PRAGMA user_version = 3; COMMIT;")
                version = 3
            if version == 3:
                self._conn.executescript("BEGIN;" + MIGRATION_V4 + "PRAGMA user_version = 4; COMMIT;")
                version = 4
            if version == 4:
                self._conn.executescript("BEGIN;" + MIGRATION_V5 + "PRAGMA user_version = 5; COMMIT;")
                version = 5
            if version == 5:
                self._conn.executescript("BEGIN;" + MIGRATION_V6 + "PRAGMA user_version = 6; COMMIT;")
                version = 6
            if version == 6:
                self._conn.executescript("BEGIN;" + MIGRATION_V7 + "PRAGMA user_version = 7; COMMIT;")
                version = 7
            if version == 7:
                self._conn.executescript("BEGIN;" + MIGRATION_V8 + "PRAGMA user_version = 8; COMMIT;")
                version = 8
            if version == 8:
                self._conn.executescript("BEGIN;" + MIGRATION_V9 + "PRAGMA user_version = 9; COMMIT;")
                version = 9
            if version == 9:
                self._conn.executescript("BEGIN;" + MIGRATION_V10 + "PRAGMA user_version = 10; COMMIT;")
                version = 10
            if version == 10:
                self._conn.executescript("BEGIN;" + MIGRATION_V11 + "PRAGMA user_version = 11; COMMIT;")

    @contextmanager
    def transaction(self) -> Iterator[None]:
        with self._lock:
            outer = self._depth == 0
            if outer:
                self._conn.execute("BEGIN IMMEDIATE")
            self._depth += 1
            try:
                yield
            except BaseException:
                self._depth -= 1
                if outer:
                    self._conn.execute("ROLLBACK")
                raise
            else:
                self._depth -= 1
                if outer:
                    self._conn.execute("COMMIT")

    def execute(self, sql: str, params: Sequence[Any] = ()) -> int:
        """Run a write statement and return the number of affected rows."""
        with self._lock:
            return self._conn.execute(sql, params).rowcount

    def insert(self, sql: str, params: Sequence[Any] = ()) -> int:
        """Run an INSERT and return the new row id."""
        with self._lock:
            return int(self._conn.execute(sql, params).lastrowid or 0)

    def query(self, sql: str, params: Sequence[Any] = ()) -> list[dict]:
        with self._lock:
            return [dict(row) for row in self._conn.execute(sql, params).fetchall()]

    def query_one(self, sql: str, params: Sequence[Any] = ()) -> dict | None:
        with self._lock:
            row = self._conn.execute(sql, params).fetchone()
            return dict(row) if row else None

    def table_names(self) -> set[str]:
        rows = self.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        return {row["name"] for row in rows}

    def close(self) -> None:
        with self._lock:
            try:
                self._conn.close()
            except sqlite3.Error:
                pass
