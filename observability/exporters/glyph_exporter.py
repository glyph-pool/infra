#!/usr/bin/env python3
"""Optional internal Prometheus exporter for the Glyph Pool single host.

The Rust services already expose `/healthz`, `/readyz` and `/metrics`. This
exporter adds the facts that live only in their JSON status endpoints, the
backup/restore status files, and an opt-in authenticated lease-path probe.

Design rules:
  * read-only; it never calls a mutating endpoint unless LEASE_PROBE_* is set,
    and even then it sends `max_leases: 0` so no lease is issued;
  * standard library only, so it runs from python:3.12-alpine;
  * bounded work: one cached collection per CACHE_TTL_SECONDS with per-service
    timeouts and a small thread pool;
  * no secrets in metrics or the status page.

Nothing here is deployed until the optional `observability` Compose profile is
started. See docs/09-observability.md.
"""

from __future__ import annotations

import glob
import html
import json
import math
import os
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

VERSION = "1.0.0"
PORT = int(os.environ.get("PORT", "9118"))
CACHE_TTL = float(os.environ.get("CACHE_TTL_SECONDS", "15"))
TIMEOUT = float(os.environ.get("HTTP_TIMEOUT_SECONDS", "3"))

BACKUP_DIR = os.environ.get("BACKUP_DIR", "/backups")
STATE_DIR = os.environ.get("STATE_DIR", "/state")

HEALTH_PATHS = {
    "gateway": "/healthz",
    "scheduler": "/healthz",
    "verifier": "/healthz",
    "indexer": "/healthz",
    "submitter": "/healthz",
    "accounting": "/healthz",
    "payout": "/healthz",
    "governance": "/healthz",
    "auth": "/healthz",
}

STATUS_URLS = {
    "gateway_summary": "http://gateway:8080/v1/pool/summary",
    "scheduler": "http://scheduler:8080/v1/scheduler/status",
    "indexer": "http://indexer:8080/v1/indexer/status",
    "submitter": "http://submitter:8080/v1/submitter/status",
    "accounting": "http://accounting:8080/v1/accounting/summary",
    "payout": "http://payout:8080/v1/payout/summary",
    "governance": "http://governance:8080/v1/governance/status",
}

for _name in list(HEALTH_PATHS):
    _env = os.environ.get(f"PROBE_{_name.upper()}_URL")
    if _env:
        HEALTH_PATHS[_name] = _env

for _name in list(STATUS_URLS):
    _env = os.environ.get(f"STATUS_{_name.upper()}_URL")
    if _env:
        STATUS_URLS[_name] = _env

LEASE_PROBE_URL = os.environ.get("LEASE_PROBE_URL", "http://gateway:8080/v1/leases:pull")
LEASE_PROBE_WORKER_ID = os.environ.get("LEASE_PROBE_WORKER_ID", "").strip()
LEASE_PROBE_TOKEN = os.environ.get("LEASE_PROBE_TOKEN", "").strip()
LEASE_PROBE_ENABLED = bool(LEASE_PROBE_WORKER_ID and LEASE_PROBE_TOKEN)


# ---------------------------------------------------------------------------
# HTTP helpers


class HttpResult:
    __slots__ = ("status", "body", "seconds", "error")

    def __init__(self, status: int, body: bytes, seconds: float, error: str = ""):
        self.status = status
        self.body = body
        self.seconds = seconds
        self.error = error

    def json(self):
        if not self.body:
            return None
        try:
            return json.loads(self.body.decode("utf-8", "replace"))
        except (ValueError, UnicodeError):
            return None


def _http(method: str, url: str, headers=None, body: bytes | None = None) -> HttpResult:
    started = time.perf_counter()
    request = Request(url, data=body, method=method, headers=headers or {})
    try:
        with urlopen(request, timeout=TIMEOUT) as response:
            payload = response.read(2 * 1024 * 1024)
            return HttpResult(response.status, payload, time.perf_counter() - started)
    except HTTPError as error:
        try:
            payload = error.read(2 * 1024 * 1024)
        except Exception:  # noqa: BLE001 - diagnostics only
            payload = b""
        return HttpResult(
            error.code, payload, time.perf_counter() - started, f"http_{error.code}"
        )
    except (URLError, TimeoutError, OSError) as error:
        return HttpResult(0, b"", time.perf_counter() - started, type(error).__name__)


def _fetch(url: str) -> HttpResult:
    return _http("GET", url)


# ---------------------------------------------------------------------------
# Value helpers


def _num(value, default=0.0) -> float:
    if value is None or isinstance(value, bool):
        return float(int(bool(value))) if isinstance(value, bool) else default
    if isinstance(value, (int, float)):
        result = float(value)
    else:
        try:
            result = float(str(value).strip())
        except (TypeError, ValueError):
            return default
    return result if math.isfinite(result) else default


def _parse_ts(value, default=0.0) -> float:
    if value is None:
        return default
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if not text:
        return default
    try:
        return float(text)
    except ValueError:
        pass
    normalized = text.replace("Z", "+00:00")
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError:
        return default
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.timestamp()


def _read_json(path: str):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


# ---------------------------------------------------------------------------
# Metric rendering


class Family:
    def __init__(self, name: str, kind: str, help_text: str):
        self.name = name
        self.kind = kind
        self.help = help_text
        self.samples: list[tuple[dict, float]] = []

    def add(self, value, labels=None):
        self.samples.append((labels or {}, _num(value)))


def _escape(value) -> str:
    return (
        str(value)
        .replace("\\", "\\\\")
        .replace("\n", "\\n")
        .replace('"', '\\"')
    )


def _render(families: list[Family]) -> str:
    out: list[str] = []
    seen: set[str] = set()
    for family in families:
        if family.name in seen:
            continue
        seen.add(family.name)
        out.append(f"# HELP {family.name} {family.help}")
        out.append(f"# TYPE {family.name} {family.kind}")
        for labels, value in family.samples:
            if not math.isfinite(value):
                value = 0.0
            if labels:
                rendered = ",".join(
                    f'{key}="{_escape(val)}"' for key, val in sorted(labels.items())
                )
                out.append(f"{family.name}{{{rendered}}} {value}")
            else:
                out.append(f"{family.name} {value}")
    out.append("")
    return "\n".join(out)


# ---------------------------------------------------------------------------
# Collection


class Collector:
    def __init__(self):
        self._lock = threading.Lock()
        self._at = 0.0
        self._text = ""
        self._snapshot = {"generated_at": 0.0, "services": {}, "notes": []}

    def get(self):
        with self._lock:
            now = time.monotonic()
            if self._text and now - self._at < CACHE_TTL:
                return self._text, self._snapshot
            started = time.perf_counter()
            text, snapshot = self._collect()
            elapsed = time.perf_counter() - started
            snapshot["collect_seconds"] = elapsed
            snapshot["generated_at"] = time.time()
            self._at = now
            self._text = text
            self._snapshot = snapshot
            return text, snapshot

    # -- one collection -----------------------------------------------------

    def _collect(self):
        families: list[Family] = []
        snapshot = {"services": {}, "notes": []}

        info = Family("glyph_pool_exporter_build_info", "gauge", "Exporter build information.")
        info.add(1, {"version": VERSION})
        families.append(info)

        with ThreadPoolExecutor(max_workers=8) as pool:
            health_futures = {
                name: pool.submit(_fetch, url) for name, url in HEALTH_PATHS.items()
            }
            status_futures = {
                name: pool.submit(_fetch, url) for name, url in STATUS_URLS.items()
            }
            health = {name: future.result() for name, future in health_futures.items()}
            statuses = {name: future.result() for name, future in status_futures.items()}

        # Service reachability probes.
        probe_up = Family(
            "glyph_pool_probe_up", "gauge", "1 when the internal health endpoint answered."
        )
        probe_ok = Family(
            "glyph_pool_probe_ok", "gauge", "1 when the health endpoint returned HTTP 200."
        )
        probe_code = Family(
            "glyph_pool_probe_http_status", "gauge", "HTTP status of the health endpoint."
        )
        probe_secs = Family(
            "glyph_pool_probe_seconds", "gauge", "Health endpoint latency in seconds."
        )
        for name, result in sorted(health.items()):
            reachable = 1.0 if result.status else 0.0
            ok = 1.0 if result.status == 200 else 0.0
            probe_up.add(reachable, {"service": name})
            probe_ok.add(ok, {"service": name})
            probe_code.add(result.status, {"service": name})
            probe_secs.add(result.seconds, {"service": name})
            snapshot["services"][name] = {
                "status": result.status,
                "ok": bool(ok),
                "seconds": round(result.seconds, 3),
                "error": result.error,
            }
        families.extend([probe_up, probe_ok, probe_code, probe_secs])

        gateway = statuses.get("gateway_summary")
        if gateway.status == 200 and isinstance(gateway.json(), dict):
            self._gateway(gateway.json(), families)

        indexer = statuses.get("indexer")
        if indexer.status == 200 and isinstance(indexer.json(), dict):
            self._indexer(indexer.json(), families)

        scheduler = statuses.get("scheduler")
        if scheduler.status == 200 and isinstance(scheduler.json(), dict):
            self._scheduler(scheduler.json(), families)

        submitter = statuses.get("submitter")
        if submitter.status in (200, 503) and isinstance(submitter.json(), dict):
            self._submitter(submitter.json(), families, snapshot)

        accounting = statuses.get("accounting")
        if accounting.status == 200 and isinstance(accounting.json(), dict):
            self._accounting(accounting.json(), families, snapshot)

        payout = statuses.get("payout")
        if payout.status == 200 and isinstance(payout.json(), dict):
            self._payout(payout.json(), families, snapshot)

        governance = statuses.get("governance")
        if governance.status == 200 and isinstance(governance.json(), dict):
            self._governance(governance.json(), families, snapshot)

        self._backup(families, snapshot)
        self._restore_verify(families, snapshot)
        self._accounting_close(families, snapshot)
        self._lease_probe(families, snapshot)

        return _render(families), snapshot

    # -- per-service mappings ----------------------------------------------

    @staticmethod
    def _gateway(data, families):
        mode = str(data.get("mode", "unknown"))
        fam = Family("glyph_pool_gateway_mode", "gauge", "Current gateway pool mode.")
        fam.add(1, {"mode": mode})
        families.append(fam)

        stale = Family("glyph_pool_gateway_stale", "gauge", "1 when the gateway snapshot is stale.")
        stale.add(bool(data.get("stale")), {})
        families.append(stale)

        values = Family("glyph_pool_gateway_value", "gauge", "Gateway pool summary values.")
        for key in ("epoch", "tick", "workers_online", "leases_active", "candidates_verified"):
            values.add(data.get(key), {"field": key})
        values.add(data.get("age_secs", -1), {"field": "snapshot_age_seconds"})
        seats = data.get("seats") or {}
        values.add(seats.get("target", 0), {"field": "seats_target"})
        values.add(seats.get("active", 0), {"field": "seats_active"})
        values.add(bool(seats.get("known")), {"field": "seats_known"})
        families.append(values)

        fees = Family("glyph_pool_gateway_fee_percent", "gauge", "Configured fee percentages.")
        fee_data = data.get("fees") or {}
        fees.add(fee_data.get("pool_percent", 0), {"fee": "pool"})
        fees.add(fee_data.get("provider_percent", 0), {"fee": "provider"})
        families.append(fees)

    @staticmethod
    def _indexer(data, families):
        values = Family("glyph_pool_indexer_value", "gauge", "Indexer status values.")
        for key in (
            "epoch",
            "tick",
            "assignments",
            "live",
            "should_mine_for",
            "qualified",
        ):
            values.add(data.get(key), {"field": key})
        values.add(bool(data.get("stale")), {"field": "stale"})
        values.add(bool(data.get("ready")), {"field": "ready"})
        values.add(bool(data.get("qualified_indexed")), {"field": "qualified_indexed"})
        values.add(bool(data.get("seats_known")), {"field": "seats_known"})
        values.add(data.get("tenant_float", 0), {"field": "tenant_float"})
        families.append(values)

        timestamps = Family(
            "glyph_pool_indexer_timestamp_seconds", "gauge", "Indexer event timestamps."
        )
        timestamps.add(_parse_ts(data.get("last_success_at")), {"event": "last_success"})
        timestamps.add(_parse_ts(data.get("last_attempt_at")), {"event": "last_attempt"})
        families.append(timestamps)

        error = Family(
            "glyph_pool_indexer_last_error", "gauge", "1 when the indexer reports a last error."
        )
        error.add(bool(data.get("last_error")), {})
        families.append(error)

    @staticmethod
    def _scheduler(data, families):
        fam = Family("glyph_pool_scheduler_draining", "gauge", "1 when the scheduler is draining.")
        fam.add(bool(data.get("draining")), {})
        families.append(fam)

    @staticmethod
    def _submitter(data, families, snapshot):
        breaker = Family(
            "glyph_pool_submitter_breaker_open", "gauge", "1 when the circuit breaker is open."
        )
        breaker.add(bool(data.get("open")), {})
        families.append(breaker)

        mode = Family("glyph_pool_submitter_mode", "gauge", "Configured submitter mode.")
        mode.add(1, {"mode": str(data.get("mode", "unknown"))})
        families.append(mode)

        settings = Family("glyph_pool_submitter_setting", "gauge", "Submitter settings.")
        settings.add(data.get("canary_identities", 0), {"setting": "canary_identities"})
        settings.add(data.get("canary_max", 0), {"setting": "canary_max"})
        settings.add(bool(data.get("database")), {"setting": "database_configured"})
        families.append(settings)

        counts = data.get("submissions") or {}
        counts_fam = Family(
            "glyph_pool_submitter_submissions", "gauge", "Submission rows by state."
        )
        for key in ("total", "pending", "accepted", "rejected", "expired", "retracted", "retryable"):
            counts_fam.add(counts.get(key, 0), {"status": key})
        families.append(counts_fam)

        if data.get("reason"):
            snapshot["notes"].append(f"submitter_breaker_reason: {data['reason']}")

    @staticmethod
    def _accounting(data, families, snapshot):
        values = Family("glyph_pool_accounting_value", "gauge", "Accounting summary values.")
        values.add(bool(data.get("database")), {"field": "database_configured"})
        values.add(data.get("epoch", 0), {"field": "epoch"})
        counts = data.get("counts") or {}
        values.add(counts.get("candidates_total", 0), {"field": "candidates_total"})
        values.add(counts.get("candidates_eligible", 0), {"field": "candidates_eligible"})
        weights = data.get("weights") or {}
        values.add(weights.get("rows", 0), {"field": "weight_rows"})
        values.add(weights.get("total_weight", 0), {"field": "total_weight"})
        families.append(values)

        cycle = data.get("cycle") or {}
        status = Family("glyph_pool_accounting_cycle_status", "gauge", "Current epoch cycle status.")
        if cycle:
            status.add(1, {"status": str(cycle.get("status", "unknown"))})
        families.append(status)

        amounts = Family(
            "glyph_pool_accounting_cycle_amount_qu", "gauge", "Accounting cycle amounts in QU."
        )
        for key in (
            "gross_qu",
            "provider_fee_qu",
            "pool_fee_qu",
            "distributable_qu",
            "reserve_qu",
        ):
            amounts.add(cycle.get(key, 0), {"field": key})
        families.append(amounts)

        closed = Family(
            "glyph_pool_accounting_cycle_closed_timestamp_seconds",
            "gauge",
            "Timestamp of the current cycle close.",
        )
        closed.add(_parse_ts(cycle.get("closed_at")), {})
        families.append(closed)

        payouts = data.get("payouts") or {}
        promised = Family(
            "glyph_pool_accounting_payouts_promised", "gauge", "1 when payouts are promised."
        )
        promised.add(bool(payouts.get("promised")), {})
        families.append(promised)

        if cycle and cycle.get("status") and cycle.get("status") != "closed":
            snapshot["notes"].append(f"accounting_cycle_status: {cycle['status']}")

    @staticmethod
    def _payout(data, families, snapshot):
        values = Family("glyph_pool_payout_value", "gauge", "Payout summary values.")
        values.add(bool(data.get("database")), {"field": "database_configured"})
        values.add(data.get("closed_epoch_count", 0), {"field": "closed_epochs"})
        values.add(
            data.get("unmatched_revenue_total_qu", 0), {"field": "unmatched_revenue_qu"}
        )
        families.append(values)

        closed = Family(
            "glyph_pool_payout_closed_epochs",
            "gauge",
            "Number of closed accounting epochs visible to payout.",
        )
        closed.add(data.get("closed_epoch_count", 0), {})
        families.append(closed)

        intents = data.get("intents") or {}
        families.append(
            _labelled(
                "glyph_pool_payout_intents",
                "Payout intents by state.",
                "status",
                intents.get("by_state") or {},
                "count",
            )
        )
        families.append(
            _labelled(
                "glyph_pool_payout_intent_amount_qu",
                "Payout intent amounts in QU by state.",
                "status",
                intents.get("by_state") or {},
                "amount_qu",
            )
        )

        recent = data.get("recent_closed_epochs") or []
        latest = Family(
            "glyph_pool_payout_last_closed_timestamp_seconds",
            "gauge",
            "Timestamp of the most recently closed epoch.",
        )
        latest.add(_parse_ts(recent[0].get("closed_at")) if recent else 0, {})
        families.append(latest)

        report = data.get("last_reconciliation")
        present = Family(
            "glyph_pool_payout_reconciliation_present",
            "gauge",
            "1 when a reconciliation report exists.",
        )
        present.add(bool(report), {})
        families.append(present)

        if isinstance(report, dict):
            status = Family(
                "glyph_pool_payout_reconciliation_status",
                "gauge",
                "Latest reconciliation report status.",
            )
            status.add(1, {"status": str(report.get("status", "unknown"))})
            families.append(status)

            ts = _parse_ts(report.get("created_at"))
            ts_fam = Family(
                "glyph_pool_payout_reconciliation_timestamp_seconds",
                "gauge",
                "Timestamp of the latest reconciliation report.",
            )
            ts_fam.add(ts, {})
            families.append(ts_fam)

            age = Family(
                "glyph_pool_payout_reconciliation_age_seconds",
                "gauge",
                "Age of the latest reconciliation report.",
            )
            age.add(max(0.0, time.time() - ts) if ts else -1, {})
            families.append(age)

            body = report.get("report") or {}
            dupes = Family(
                "glyph_pool_payout_duplicate_suspicions",
                "gauge",
                "Duplicate suspicions in the latest report.",
            )
            dupes.add(len(body.get("duplicate_suspicions") or []), {})
            families.append(dupes)

            unmatched = Family(
                "glyph_pool_payout_unmatched",
                "gauge",
                "Unmatched receipts and payouts in the latest report.",
            )
            unmatched.add(len(body.get("unmatched_receipts") or []), {"kind": "receipts"})
            unmatched.add(len(body.get("unmatched_payouts") or []), {"kind": "payouts"})
            families.append(unmatched)

            totals = Family(
                "glyph_pool_payout_reconciliation_variance_qu",
                "gauge",
                "Variance reported by the latest reconciliation.",
            )
            totals.add((body.get("totals") or {}).get("variance_qu", 0), {})
            families.append(totals)
            snapshot["payout_reconciliation"] = str(report.get("status", "unknown"))
        else:
            snapshot["payout_reconciliation"] = "missing"

    @staticmethod
    def _governance(data, families, snapshot):
        values = Family("glyph_pool_governance_value", "gauge", "Governance ingest values.")
        values.add(bool(data.get("database_configured")), {"field": "database_configured"})
        values.add(bool(data.get("refresh_enabled")), {"field": "refresh_enabled"})
        counts = data.get("counts") or {}
        for key in ("proposals", "contract_6", "contract_8", "results"):
            values.add(counts.get(key, 0), {"field": key})
        families.append(values)

        timestamps = Family(
            "glyph_pool_governance_timestamp_seconds", "gauge", "Governance refresh timestamps."
        )
        timestamps.add(_parse_ts(data.get("last_refresh_at")), {"event": "last_refresh"})
        timestamps.add(_parse_ts(data.get("last_success_at")), {"event": "last_success"})
        families.append(timestamps)

        error = Family(
            "glyph_pool_governance_last_error",
            "gauge",
            "1 when governance ingest reports a last error.",
        )
        error.add(bool(data.get("last_error")), {})
        families.append(error)
        if data.get("last_error"):
            snapshot["notes"].append("governance_last_error")

    # -- host files --------------------------------------------------------

    @staticmethod
    def _backup(families, snapshot):
        status = _read_json(os.path.join(STATE_DIR, "backup-status.json"))
        files = sorted(
            glob.glob(os.path.join(BACKUP_DIR, "glyph-pool-*.sql.gz")),
            key=os.path.getmtime,
            reverse=True,
        )
        newest = files[0] if files else None

        present = bool(status) or bool(files)
        ts = _parse_ts(status.get("ts")) if status else 0.0
        size = _num(status.get("bytes")) if status else 0.0
        if not ts and newest:
            try:
                ts = os.path.getmtime(newest)
                size = float(os.path.getsize(newest))
            except OSError:
                ts, size = 0.0, 0.0

        fam = Family("glyph_pool_backup_present", "gauge", "1 when a backup or status file exists.")
        fam.add(present, {})
        families.append(fam)

        ok = Family(
            "glyph_pool_backup_ok", "gauge", "1 when the last backup attempt succeeded."
        )
        ok.add(bool(status and status.get("ok")), {})
        families.append(ok)

        attempt = Family(
            "glyph_pool_backup_attempt_timestamp_seconds",
            "gauge",
            "Timestamp of the last backup attempt.",
        )
        attempt.add(_parse_ts(status.get("attempt_ts")) if status else 0, {})
        families.append(attempt)

        last = Family(
            "glyph_pool_backup_last_success_timestamp_seconds",
            "gauge",
            "Timestamp of the last successful backup.",
        )
        last.add(ts, {})
        families.append(last)

        size_fam = Family("glyph_pool_backup_size_bytes", "gauge", "Size of the last backup.")
        size_fam.add(size, {})
        families.append(size_fam)

        count = Family("glyph_pool_backup_files", "gauge", "Number of retained backup files.")
        count.add(len(files), {})
        families.append(count)

        configured = bool(status and status.get("offsite_configured"))
        offsite = Family(
            "glyph_pool_backup_offsite_enabled", "gauge", "1 when an off-host hook is configured."
        )
        offsite.add(configured, {})
        families.append(offsite)

        offsite_ts = Family(
            "glyph_pool_backup_offsite_timestamp_seconds",
            "gauge",
            "Timestamp of the last successful off-host copy.",
        )
        offsite_ts.add(
            _parse_ts(status.get("offsite_ts")) if status and status.get("offsite") else 0,
            {},
        )
        families.append(offsite_ts)

        if status and status.get("error"):
            snapshot["notes"].append(f"backup_error: {status['error']}")
        snapshot["backup_age_seconds"] = (
            round(time.time() - ts, 1) if ts else None
        )

    @staticmethod
    def _restore_verify(families, snapshot):
        status = _read_json(os.path.join(STATE_DIR, "restore-verify-status.json"))
        present = bool(status)
        fam = Family(
            "glyph_pool_restore_verify_present",
            "gauge",
            "1 when a restore verification result exists.",
        )
        fam.add(present, {})
        families.append(fam)

        ok = Family(
            "glyph_pool_restore_verify_success", "gauge", "1 when the last restore verified."
        )
        ok.add(bool(status and status.get("ok")), {})
        families.append(ok)

        ts = _parse_ts(status.get("ts")) if status else 0.0
        ts_fam = Family(
            "glyph_pool_restore_verify_timestamp_seconds",
            "gauge",
            "Timestamp of the last restore verification.",
        )
        ts_fam.add(ts, {})
        families.append(ts_fam)

        duration = Family(
            "glyph_pool_restore_verify_duration_seconds",
            "gauge",
            "Duration of the last restore verification.",
        )
        duration.add(_num(status.get("duration_seconds")) if status else 0, {})
        families.append(duration)

        tables = Family(
            "glyph_pool_restore_verify_tables",
            "gauge",
            "Tables checked during the last restore verification.",
        )
        tables.add(len((status or {}).get("tables") or {}), {})
        families.append(tables)

        if status and not status.get("ok"):
            snapshot["notes"].append("restore_verify_failed")
        snapshot["restore_verified"] = bool(status and status.get("ok"))

    @staticmethod
    def _accounting_close(families, snapshot):
        status = _read_json(os.path.join(STATE_DIR, "accounting-close.json"))
        present = bool(status)
        fam = Family(
            "glyph_pool_accounting_close_present",
            "gauge",
            "1 when an epoch-close result exists.",
        )
        fam.add(present, {})
        families.append(fam)

        state = str(status.get("status", "unknown")) if status else "missing"
        status_fam = Family(
            "glyph_pool_accounting_close_status", "gauge", "Latest epoch-close status."
        )
        status_fam.add(1, {"status": state})
        families.append(status_fam)

        mismatch = Family(
            "glyph_pool_accounting_close_mismatch",
            "gauge",
            "1 when the last close failed or found a snapshot mismatch.",
        )
        mismatch.add(state in ("mismatch", "error"), {})
        families.append(mismatch)

        reconcile = (status.get("reconcile_status") or "skipped") if status else "missing"
        reconcile_fam = Family(
            "glyph_pool_accounting_reconcile_status",
            "gauge",
            "Latest payout reconciliation status recorded by epoch-close.sh.",
        )
        reconcile_fam.add(1, {"status": reconcile})
        families.append(reconcile_fam)

        reconcile_bad = Family(
            "glyph_pool_accounting_reconcile_mismatch",
            "gauge",
            "1 when the last reconciliation was not zero_variance.",
        )
        reconcile_bad.add(reconcile in ("variance", "unmatched_receipts", "duplicate_suspected", "error"), {})
        families.append(reconcile_bad)

        ts_fam = Family(
            "glyph_pool_accounting_close_timestamp_seconds",
            "gauge",
            "Timestamp of the last epoch-close attempt.",
        )
        ts_fam.add(_parse_ts(status.get("ts")) if status else 0, {})
        families.append(ts_fam)

        epoch_fam = Family(
            "glyph_pool_accounting_close_epoch", "gauge", "Epoch of the last close attempt."
        )
        epoch_fam.add(status.get("epoch", 0) if status else 0, {})
        families.append(epoch_fam)

        variance = Family(
            "glyph_pool_accounting_close_variance_qu",
            "gauge",
            "Variance recorded by the last close workflow.",
        )
        variance.add(status.get("variance_qu", 0) if status else 0, {})
        families.append(variance)

        if status and state != "ok":
            snapshot["notes"].append(f"accounting_close_status: {state}")
        snapshot["accounting_close"] = state

    @staticmethod
    def _lease_probe(families, snapshot):
        enabled = Family(
            "glyph_pool_lease_probe_enabled",
            "gauge",
            "1 when the authenticated lease-path probe is configured.",
        )
        enabled.add(LEASE_PROBE_ENABLED, {})
        families.append(enabled)
        if not LEASE_PROBE_ENABLED:
            return

        body = json.dumps(
            {"worker_id": LEASE_PROBE_WORKER_ID, "max_leases": 0}
        ).encode("utf-8")
        result = _http(
            "POST",
            LEASE_PROBE_URL,
            headers={
                "Authorization": f"Bearer {LEASE_PROBE_TOKEN}",
                "Content-Type": "application/json",
            },
            body=body,
        )
        # A 400 max_leases_must_be_positive proves auth + validation ran and
        # that no lease was issued. 401/403/5xx are probe failures.
        success = result.status == 400
        ok = Family(
            "glyph_pool_lease_probe_success",
            "gauge",
            "1 when the lease-path probe returned the expected 400.",
        )
        ok.add(success, {})
        families.append(ok)

        seconds = Family(
            "glyph_pool_lease_probe_seconds",
            "gauge",
            "Authenticated lease-path probe latency in seconds.",
        )
        seconds.add(result.seconds, {})
        families.append(seconds)

        code = Family(
            "glyph_pool_lease_probe_http_status",
            "gauge",
            "HTTP status from the lease-path probe.",
        )
        code.add(result.status, {})
        families.append(code)
        snapshot["lease_probe"] = {"status": result.status, "ok": success}


def _labelled(name, help_text, label, mapping, field):
    family = Family(name, "gauge", help_text)
    for key, value in sorted(mapping.items()):
        payload = value if isinstance(value, dict) else {}
        family.add(payload.get(field, 0) if payload else value, {label: key})
    return family


# ---------------------------------------------------------------------------
# HTTP server

COLLECTOR = Collector()


class Handler(BaseHTTPRequestHandler):
    server_version = "glyph-exporter"
    sys_version = ""

    def log_message(self, fmt, *args):  # noqa: A003 - BaseHTTPRequestHandler API
        return

    def _send(self, status, content_type, body: bytes):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_HEAD(self):  # noqa: N802 - BaseHTTPRequestHandler API
        self.do_GET()

    def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler API
        path = self.path.split("?", 1)[0]
        if path == "/metrics":
            text, _ = COLLECTOR.get()
            self._send(200, "text/plain; version=0.0.4; charset=utf-8", text.encode())
            return
        if path in ("/healthz", "/readyz"):
            self._send(200, "text/plain; charset=utf-8", b"ok\n")
            return
        if path == "/status":
            _, snapshot = COLLECTOR.get()
            self._send(200, "text/html; charset=utf-8", _status_page(snapshot).encode())
            return
        self._send(404, "text/plain; charset=utf-8", b"not found\n")


def _status_page(snapshot) -> str:
    rows = []
    for name, result in sorted(snapshot.get("services", {}).items()):
        ok = result.get("ok")
        rows.append(
            "<tr><td>{}</td><td class=\"{}\">{}</td><td>{}</td><td>{:.0f} ms</td></tr>".format(
                html.escape(name),
                "ok" if ok else "bad",
                "UP" if ok else "DOWN",
                result.get("status", 0),
                float(result.get("seconds", 0)) * 1000,
            )
        )

    def value(key, suffix=""):
        value = snapshot.get(key)
        if value is None:
            return "unknown"
        return f"{value}{suffix}"

    notes = snapshot.get("notes") or []
    notes_html = (
        "<ul>" + "".join(f"<li>{html.escape(str(note))}</li>" for note in notes) + "</ul>"
        if notes
        else "<p>None.</p>"
    )
    generated = snapshot.get("generated_at") or 0
    generated_text = (
        datetime.fromtimestamp(generated, timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")
        if generated
        else "never"
    )
    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Glyph Pool status</title>
<style>
body{{font-family:system-ui,sans-serif;margin:2rem;max-width:60rem;color:#111}}
table{{border-collapse:collapse;width:100%;margin:1rem 0}}
th,td{{text-align:left;padding:.4rem .6rem;border-bottom:1px solid #ddd}}
.ok{{color:#0a7a33;font-weight:600}}.bad{{color:#b00020;font-weight:600}}
code{{background:#f4f4f4;padding:.1rem .3rem}}
</style></head><body>
<h1>Glyph Pool status</h1>
<p>Generated {html.escape(generated_text)}. This page is served by the optional
observability profile and is not a public SLA surface.</p>
<table><thead><tr><th>Service</th><th>Health</th><th>HTTP</th><th>Latency</th></tr></thead>
<tbody>{''.join(rows)}</tbody></table>
<h2>Signals</h2>
<ul>
<li>Backup age: <code>{html.escape(value("backup_age_seconds", " s"))}</code></li>
<li>Restore verified: <code>{html.escape(str(snapshot.get("restore_verified")))}</code></li>
<li>Accounting close: <code>{html.escape(str(snapshot.get("accounting_close")))}</code></li>
<li>Payout reconciliation: <code>{html.escape(str(snapshot.get("payout_reconciliation")))}</code></li>
<li>Collection time: <code>{float(snapshot.get("collect_seconds", 0)):.3f} s</code></li>
</ul>
<h2>Notes</h2>{notes_html}
<p>Prometheus metrics: <code>/metrics</code>. Runbooks: <code>docs/10-runbooks.md</code>.</p>
</body></html>"""


def main():
    address = ("0.0.0.0", PORT)
    server = ThreadingHTTPServer(address, Handler)
    server.daemon_threads = True
    print(f"glyph-exporter {VERSION} listening on {address[0]}:{PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
