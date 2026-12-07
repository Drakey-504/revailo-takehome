"""Regression tests for the "numbers feel off / slow some mornings" escalation.

Every test in this file fails against the code as received (git tag
``original``) and passes after the fixes. See REPORT.md for the write-up.
"""

import threading
import time
from datetime import datetime, timezone
from unittest.mock import patch

import pytest

from takeoff.api import app
from takeoff.api.schemas import build_job
from takeoff.cache import memo
from takeoff.config import flags, loader
from takeoff.core import retry
from takeoff.core.errors import ProgressPublishError
from takeoff.core.models import Measurement
from takeoff.reporting import totals
from takeoff.scheduler import dispatcher
from takeoff.scheduler.orchestrator import run_job
from takeoff.services import limiter, vision
from takeoff.storage import repo_jobs
from takeoff.storage.db import Database
from takeoff.workers import render


@pytest.fixture
def db():
    # Not closed after the test, so a still-running page thread can't crash Python.
    return Database()


# 1. A retried page is counted twice


def test_retried_page_is_counted_once(db):
    job = build_job("dup-1", 1)
    repo_jobs.create(db, job)

    # The result is stored, then the progress event fails; the scheduler retries the page.
    with patch(
        "takeoff.workers.page_worker.progress.publish",
        side_effect=[ProgressPublishError("topic down"), None],
    ):
        ok = dispatcher.run_page(db, job, 1, limiter.local(1), retry.policy_from_settings())
    assert ok is True
    assert totals.measured_pages(db, "dup-1") == 1
    assert repo_jobs.get(db, "dup-1")["pages_done"] == 1


# 2. Jobs with a corrupt page never finish


def test_job_with_a_corrupt_page_completes(db):
    with patch(
        "takeoff.workers.page_worker.vision_client.analyze", return_value=Measurement(10.0)
    ), patch("takeoff.workers.page_worker.progress.publish"):
        started = time.monotonic()
        row = run_job(db, "cor-1", 100)  # page 97 is unrenderable
        elapsed = time.monotonic() - started
    assert row["pages_failed"] == 1
    assert row["pages_done"] == 99
    assert row["status"] == "complete"
    assert elapsed < 2.0


# 3. In large sets, two different sheets get the same label


def test_sheet_labels_are_unique():
    labels = [render.sheet_label(p) for p in range(1, 501)]
    assert len(set(labels)) == 500


def test_sheet_labels_match_documented_examples():
    assert render.sheet_label(1) == "A-01"
    assert render.sheet_label(150) == "B-51"


# 4. Same plans at a different scale get the earlier upload's numbers


def test_memo_key_includes_scale():
    a = build_job("m-1", 20, scale=48, sheet_size="ARCH_D")
    b = build_job("m-2", 20, scale=96, sheet_size="ARCH_D")
    page = render.render_page(a, 3)
    assert memo.key_for(a, page) != memo.key_for(b, render.render_page(b, 3))


def test_memo_does_not_mix_up_scales(db):
    with patch("takeoff.workers.page_worker.progress.publish"):
        memo.clear()
        run_job(db, "fresh-96", 10, scale=96)
        fresh = totals.page_breakdown(db, "fresh-96")

        memo.clear()
        run_job(db, "first-48", 10, scale=48)  # warms the memo
        run_job(db, "then-96", 10, scale=96)
        after = totals.page_breakdown(db, "then-96")
    assert after == fresh


# 5. The account-wide limit of 10 vision calls is not enforced


def test_shared_gate_is_on_in_settings():
    shipped = loader.load(path=loader.default_settings_path(), environ={})
    assert shipped.section("flags").get("shared_gate") is True
    assert flags.SHARED_GATE is True


def test_concurrent_jobs_are_not_throttled(db):
    limiter.reset_registry()
    vision.SERVICE.reset_counters()
    results = {}
    sizes = ("ARCH_A", "ARCH_B", "ARCH_C", "ARCH_D", "ARCH_E")

    def go(i):
        results[i] = run_job(db, "conc-%d" % i, 60, sheet_size=sizes[i])

    with patch("takeoff.workers.page_worker.progress.publish"):
        threads = [threading.Thread(target=go, args=(i,)) for i in range(5)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
    assert vision.SERVICE.throttled_count == 0
    assert vision.SERVICE.peak_in_flight <= vision.MAX_CONCURRENT
    for row in results.values():
        assert row["status"] == "complete"


# 6. API timestamps say UTC but are Central time


def test_api_timestamps_are_utc(db):
    with patch(
        "takeoff.workers.page_worker.vision_client.analyze", return_value=Measurement(1.0)
    ), patch("takeoff.workers.page_worker.progress.publish"):
        body = app.submit_job(db, {"job_id": "ts-1", "total_pages": 2})
        app.wait(db, "ts-1")
    created = datetime.strptime(body["created_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    assert abs((datetime.now(timezone.utc) - created).total_seconds()) < 120
