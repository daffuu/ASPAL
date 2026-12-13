from __future__ import annotations

import json
import os
from datetime import UTC, datetime, timedelta
from pathlib import Path
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from firebase_admin import exceptions as firebase_exceptions, messaging
from sqlalchemy import create_engine, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session, sessionmaker
from sqlalchemy.pool import StaticPool

from app.core.config import settings
from app.core.database import Base, get_db
from app.main import create_app
from app.models.tables import (
    FollowupEventTable,
    NotificationOutboxTable,
    ReportTable,
    UserDeviceTable,
    UserSessionTable,
    UserTable,
)
from app.modules.auth.security import hash_password
from app.modules.notifications.device_service import register_device
from app.modules.notifications.fcm_service import FcmPushService, FcmSendResult
from app.modules.notifications.outbox_worker import process_outbox_batch
from app.modules.notifications.schemas import DeviceRegistrationRequest


class MutableClock:
    def __init__(self, initial: datetime | None = None) -> None:
        self.current = initial or datetime.now(UTC)

    def now(self) -> datetime:
        return self.current

    def advance(self, **kwargs: int) -> None:
        self.current = self.current + timedelta(**kwargs)


def _create_push_test_engine(db_url: str):
    if db_url.startswith("sqlite"):
        return create_engine(
            db_url,
            connect_args={"check_same_thread": False},
            poolclass=StaticPool,
            future=True,
        )
    engine = create_engine(db_url, pool_pre_ping=True, future=True)
    try:
        assert engine.url.database is not None and engine.url.database.startswith("aspal_test_")
    except AssertionError:
        engine.dispose()
        raise
    return engine


@pytest.fixture()
def push_env(monkeypatch):
    clock = MutableClock()
    monkeypatch.setattr(settings, "fcm_enabled", True)
    monkeypatch.setattr(settings, "fcm_outbox_max_attempts", 3)
    monkeypatch.setattr(settings, "fcm_outbox_base_backoff_seconds", 10)
    monkeypatch.setattr(settings, "fcm_outbox_lease_seconds", 60)

    db_url = os.getenv("ASPAL_NOTIF_TEST_DB_URL", "sqlite+pysqlite:///:memory:")
    engine = _create_push_test_engine(db_url)

    Base.metadata.drop_all(bind=engine)
    Base.metadata.create_all(bind=engine)
    SessionFactory = sessionmaker(bind=engine, autoflush=False, autocommit=False)

    app = create_app(now_fn=clock.now)

    def override_get_db():
        db = SessionFactory()
        try:
            yield db
        finally:
            db.close()

    app.dependency_overrides[get_db] = override_get_db

    with TestClient(app) as client:
        yield {
            "client": client,
            "engine": engine,
            "SessionFactory": SessionFactory,
            "clock": clock,
        }

    Base.metadata.drop_all(bind=engine)
    engine.dispose()


def _register_user(client: TestClient, name: str, email: str, password: str = "Password123!") -> dict:
    resp = client.post(
        "/api/v1/auth/register",
        json={"display_name": name, "email": email, "password": password},
    )
    assert resp.status_code == 201
    return resp.json()


def _login_user(client: TestClient, email: str, password: str = "Password123!") -> dict:
    resp = client.post(
        "/api/v1/auth/login",
        json={"email": email, "password": password},
    )
    assert resp.status_code == 200
    return resp.json()


def _seed_report(SessionFactory, owner_user_id: str) -> str:
    rid = str(uuid4())
    with SessionFactory() as db:
        db.add(
            ReportTable(
                server_report_id=rid,
                client_report_id=str(uuid4()),
                user_id=owner_user_id,
                category="Lubang",
                severity="Parah",
                description="Lubang di jalan utama",
                latitude=-0.9471,
                longitude=100.3543,
                gps_source="camera",
                road_condition="MASIH_RUSAK",
                created_at=datetime(2026, 12, 13, 7, 0, tzinfo=UTC),
            )
        )
        db.commit()
    return rid


def _auth(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


def test_device_endpoints_require_auth():
    app = create_app()
    client = TestClient(app)
    assert (
        client.put(
            "/api/v1/me/devices",
            json={"device_id": "dev-1", "firebase_installation_id": "fid-1", "platform": "android"},
        ).status_code
        == 401
    )
    assert client.delete("/api/v1/me/devices/dev-1").status_code == 401


def test_register_device_update_fid_and_multi_device(push_env):
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]

    user_a = _register_user(client, "Hasyfi", "hasyfi@aspal.id")
    token_a = user_a["access_token"]
    user_a_id = user_a["user"]["user_id"]

    # Rejects arbitrary user_id field in body (identity strictly from token).
    rejected = client.put(
        "/api/v1/me/devices",
        headers=_auth(token_a),
        json={
            "device_id": "dev-a1",
            "firebase_installation_id": "fid-a1",
            "platform": "android",
            "user_id": "usr-hacker",
        },
    )
    assert rejected.status_code == 422

    # Register first device.
    r1 = client.put(
        "/api/v1/me/devices",
        headers=_auth(token_a),
        json={"device_id": "dev-a1", "firebase_installation_id": "fid-a1-old", "platform": "android"},
    )
    assert r1.status_code == 200
    assert r1.json()["user_id"] == user_a_id
    assert r1.json()["is_active"] is True

    # Update FID on the same device_id.
    r1_upd = client.put(
        "/api/v1/me/devices",
        headers=_auth(token_a),
        json={"device_id": "dev-a1", "firebase_installation_id": "fid-a1-new", "platform": "android"},
    )
    assert r1_upd.status_code == 200
    assert r1_upd.json()["firebase_installation_id"] == "fid-a1-new"

    # Register second device on the same account.
    r2 = client.put(
        "/api/v1/me/devices",
        headers=_auth(token_a),
        json={"device_id": "dev-a2", "firebase_installation_id": "fid-a2", "platform": "android"},
    )
    assert r2.status_code == 200

    with SessionFactory() as db:
        devices = db.scalars(
            select(UserDeviceTable).where(UserDeviceTable.user_id == user_a_id)
        ).all()
        assert len(devices) == 2
        assert all(d.is_active for d in devices)


def test_account_switch_logout_and_password_revocation(push_env):
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]

    user_a = _register_user(client, "User A", "a@aspal.id")
    user_a_login2 = _login_user(client, "a@aspal.id")
    user_b = _register_user(client, "User B", "b@aspal.id")

    # User A registers dev-1 (session 1) and dev-2 (session 2).
    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_a["access_token"]),
            json={"device_id": "dev-1", "firebase_installation_id": "fid-shared", "platform": "android"},
        ).status_code
        == 200
    )
    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_a_login2["access_token"]),
            json={"device_id": "dev-2", "firebase_installation_id": "fid-a2", "platform": "android"},
        ).status_code
        == 200
    )

    # User B cannot delete User A's device.
    assert (
        client.delete("/api/v1/me/devices/dev-1", headers=_auth(user_b["access_token"])).status_code
        == 403
    )

    # User B logs in on the same device (dev-1 / fid-shared) -> single active owner becomes User B.
    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_b["access_token"]),
            json={"device_id": "dev-1", "firebase_installation_id": "fid-shared", "platform": "android"},
        ).status_code
        == 200
    )
    with SessionFactory() as db:
        d1 = db.get(UserDeviceTable, "dev-1")
        assert d1 is not None
        assert d1.user_id == user_b["user"]["user_id"]
        assert d1.is_active is True

    # Even if reinstall creates new device_id dev-1b with same FID, old device row is replaced.
    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_b["access_token"]),
            json={"device_id": "dev-1b", "firebase_installation_id": "fid-shared", "platform": "android"},
        ).status_code
        == 200
    )
    with SessionFactory() as db:
        assert db.get(UserDeviceTable, "dev-1") is None
        d1b = db.get(UserDeviceTable, "dev-1b")
        assert d1b is not None and d1b.user_id == user_b["user"]["user_id"]

    # Logout User B revokes session & deactivates dev-1b automatically.
    assert client.post("/api/v1/auth/logout", headers=_auth(user_b["access_token"])).status_code == 200
    with SessionFactory() as db:
        d1b = db.get(UserDeviceTable, "dev-1b")
        assert d1b is not None and d1b.is_active is False

    # User A changes password from session 1 -> session 2 (dev-2) is revoked & deactivated,
    # while a device on session 1 stays active.
    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_a["access_token"]),
            json={"device_id": "dev-a-main", "firebase_installation_id": "fid-a-main", "platform": "android"},
        ).status_code
        == 200
    )
    assert (
        client.patch(
            "/api/v1/auth/password",
            headers=_auth(user_a["access_token"]),
            json={"current_password": "Password123!", "new_password": "Password456!"},
        ).status_code
        == 200
    )
    with SessionFactory() as db:
        assert db.get(UserDeviceTable, "dev-a-main").is_active is True
        assert db.get(UserDeviceTable, "dev-2").is_active is False

    # Explicit DELETE /me/devices/{id} deactivates owner's device and returns 404 for missing id.
    del_resp = client.delete("/api/v1/me/devices/dev-a-main", headers=_auth(user_a["access_token"]))
    assert del_resp.status_code == 200
    assert del_resp.json()["is_active"] is False
    assert (
        client.delete("/api/v1/me/devices/unknown-dev", headers=_auth(user_a["access_token"])).status_code
        == 404
    )


def test_followup_triggers_outbox_for_owner_not_self_and_is_idempotent(push_env, monkeypatch):
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]
    clock = push_env["clock"]

    owner = _register_user(client, "Pemilik Rahasia", "owner@aspal.id")
    actor = _register_user(client, "Pelapor Lain", "actor@aspal.id")
    owner_id = owner["user"]["user_id"]

    # Owner has 2 active devices; actor has 1 active device.
    client.put(
        "/api/v1/me/devices",
        headers=_auth(owner["access_token"]),
        json={"device_id": "owner-dev-1", "firebase_installation_id": "fid-owner-1", "platform": "android"},
    )
    client.put(
        "/api/v1/me/devices",
        headers=_auth(owner["access_token"]),
        json={"device_id": "owner-dev-2", "firebase_installation_id": "fid-owner-2", "platform": "android"},
    )
    client.put(
        "/api/v1/me/devices",
        headers=_auth(actor["access_token"]),
        json={"device_id": "actor-dev-1", "firebase_installation_id": "fid-actor-1", "platform": "android"},
    )

    report_id = _seed_report(SessionFactory, owner_id)

    # 1. Self-followup by owner must NOT create FollowupEvent or NotificationOutbox.
    self_payload = {
        "followup_id": str(uuid4()),
        "road_condition": "MASIH_RUSAK",
        "note": "Cek ulang sendiri",
    }
    r_self = client.post(
        f"/api/v1/reports/{report_id}/followups",
        headers=_auth(owner["access_token"]),
        data={"data": json.dumps(self_payload)},
    )
    assert r_self.status_code == 201
    with SessionFactory() as db:
        assert db.scalars(select(FollowupEventTable)).all() == []
        assert db.scalars(select(NotificationOutboxTable)).all() == []

    # 2. Followup by another user creates 1 event + 2 outbox entries (for owner's 2 devices).
    fu_uuid = str(uuid4())
    actor_payload = {
        "followup_id": fu_uuid,
        "road_condition": "SEDANG_DIPERBAIKI",
        "note": "Sudah ada petugas di Jl. Mawar",
    }
    r1 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        headers=_auth(actor["access_token"]),
        data={"data": json.dumps(actor_payload)},
    )
    assert r1.status_code == 201
    server_followup_id = r1.json()["server_followup_id"]

    # 3. Idempotent retry with exact same followup_id and payload must NOT create duplicate event/outbox.
    r_retry = client.post(
        f"/api/v1/reports/{report_id}/followups",
        headers=_auth(actor["access_token"]),
        data={"data": json.dumps(actor_payload)},
    )
    assert r_retry.status_code == 201
    assert r_retry.json() == r1.json()

    with SessionFactory() as db:
        events = db.scalars(select(FollowupEventTable)).all()
        outbox = db.scalars(select(NotificationOutboxTable)).all()
        assert len(events) == 1
        assert len(outbox) == 2
        assert {o.device_id for o in outbox} == {"owner-dev-1", "owner-dev-2"}
        assert all(o.recipient_user_id == owner_id for o in outbox)
        assert all(o.event_id == events[0].event_id for o in outbox)

    # 4. Dispatch with mocked firebase_admin.messaging.send.
    sent_messages: list[messaging.Message] = []

    def fake_send(msg: messaging.Message, app=None):
        sent_messages.append(msg)
        return f"projects/notifikasi-2411522037/messages/{len(sent_messages)}"

    service = FcmPushService(enabled=True, project_id="notifikasi-2411522037")
    monkeypatch.setattr(service, "_ensure_app", lambda: object())
    monkeypatch.setattr(messaging, "send", fake_send)

    clock.current = datetime.now(UTC)
    processed = process_outbox_batch(SessionFactory, service, worker_id="w-1", now_fn=clock.now)
    assert processed == 2
    assert len(sent_messages) == 2
    assert {m.fid for m in sent_messages} == {"fid-owner-1", "fid-owner-2"}
    for msg in sent_messages:
        assert msg.notification is None  # Data-only message for deterministic deduplication.
        assert msg.data["type"] == "report_update"
        assert msg.data["server_report_id"] == report_id
        assert msg.data["server_followup_id"] == server_followup_id
        assert msg.data["event_id"]
        assert msg.data["title"] == "Tindak Lanjut Baru"
        # Lock-screen privacy: actor display name and note/address are NOT leaked in body.
        assert "Pelapor Lain" not in msg.data["body"]
        assert "Jl. Mawar" not in msg.data["body"]
        assert "Sedang Diperbaiki" in msg.data["body"]


def test_fcm_disabled_or_missing_credentials_does_not_fail_transaction(push_env, monkeypatch, tmp_path):
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]

    owner = _register_user(client, "Owner", "own@aspal.id")
    actor = _register_user(client, "Actor", "act@aspal.id")
    client.put(
        "/api/v1/me/devices",
        headers=_auth(owner["access_token"]),
        json={"device_id": "dev-o", "firebase_installation_id": "fid-o", "platform": "android"},
    )
    report_id = _seed_report(SessionFactory, owner["user"]["user_id"])

    # Missing credentials file does not crash or fail followup transaction.
    missing_cred_service = FcmPushService(
        enabled=True,
        credentials_path=tmp_path / "does-not-exist.json",
    )
    res_missing = missing_cred_service.send_report_update(
        fid="fid-o",
        server_report_id=report_id,
        server_followup_id="fu-1",
        event_id="ev-1",
        road_condition="SUDAH_DIPERBAIKI",
        recipient_user_id=owner["user"]["user_id"],
    )
    assert res_missing.ok is False
    assert res_missing.error_code == "FCM_CREDENTIALS_UNAVAILABLE"

    # Disabled FCM still persists followup and followup_event for polling fallback.
    monkeypatch.setattr(settings, "fcm_enabled", False)
    r = client.post(
        f"/api/v1/reports/{report_id}/followups",
        headers=_auth(actor["access_token"]),
        data={"data": json.dumps({"followup_id": str(uuid4()), "road_condition": "SUDAH_DIPERBAIKI"})},
    )
    assert r.status_code == 201
    with SessionFactory() as db:
        assert len(db.scalars(select(FollowupEventTable)).all()) == 1
        assert len(db.scalars(select(NotificationOutboxTable)).all()) == 0


def test_outbox_retry_backoff_invalid_fid_and_concurrent_lock(push_env, monkeypatch):
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]
    clock = push_env["clock"]

    owner = _register_user(client, "Owner", "o2@aspal.id")
    actor = _register_user(client, "Actor", "a2@aspal.id")
    owner_id = owner["user"]["user_id"]

    client.put(
        "/api/v1/me/devices",
        headers=_auth(owner["access_token"]),
        json={"device_id": "dev-retry", "firebase_installation_id": "fid-retry", "platform": "android"},
    )
    client.put(
        "/api/v1/me/devices",
        headers=_auth(owner["access_token"]),
        json={"device_id": "dev-bad", "firebase_installation_id": "fid-bad", "platform": "android"},
    )
    report_id = _seed_report(SessionFactory, owner_id)

    resp = client.post(
        f"/api/v1/reports/{report_id}/followups",
        headers=_auth(actor["access_token"]),
        data={"data": json.dumps({"followup_id": str(uuid4()), "road_condition": "MASIH_RUSAK"})},
    )
    assert resp.status_code == 201

    attempt_events: list[tuple[str, str]] = []

    def fake_send(msg: messaging.Message, app=None):
        attempt_events.append((msg.fid, msg.data["event_id"]))
        if msg.fid == "fid-bad":
            raise messaging.UnregisteredError("FID unregistered")
        if len([x for x in attempt_events if x[0] == "fid-retry"]) == 1:
            raise firebase_exceptions.UnavailableError("FCM 503 temporary")
        return "msg-ok-retry"

    service = FcmPushService(enabled=True, project_id="notifikasi-2411522037")
    monkeypatch.setattr(service, "_ensure_app", lambda: object())
    monkeypatch.setattr(messaging, "send", fake_send)

    # First batch: dev-bad fails permanently & deactivates device; dev-retry fails transiently & schedules backoff.
    clock.current = datetime.now(UTC)
    assert process_outbox_batch(SessionFactory, service, worker_id="w-1", now_fn=clock.now) == 2

    with SessionFactory() as db:
        bad_dev = db.get(UserDeviceTable, "dev-bad")
        assert bad_dev is not None and bad_dev.is_active is False

        bad_row = db.scalar(select(NotificationOutboxTable).where(NotificationOutboxTable.device_id == "dev-bad"))
        retry_row = db.scalar(select(NotificationOutboxTable).where(NotificationOutboxTable.device_id == "dev-retry"))
        assert bad_row.status == "FAILED"
        assert retry_row.status == "PENDING"
        assert retry_row.attempt_count == 1
        assert retry_row.next_attempt_at.replace(tzinfo=UTC) == clock.now() + timedelta(seconds=10)
        original_event_id = retry_row.event_id

    # Before backoff expires, worker processes nothing.
    clock.advance(seconds=5)
    assert process_outbox_batch(SessionFactory, service, worker_id="w-2", now_fn=clock.now) == 0

    # Simulate another worker holding an active lease -> worker w-2 skips it.
    with SessionFactory() as db:
        row = db.scalar(select(NotificationOutboxTable).where(NotificationOutboxTable.device_id == "dev-retry"))
        row.status = "PROCESSING"
        row.locked_by = "other-worker"
        row.locked_until = clock.now() + timedelta(seconds=30)
        db.commit()

    clock.advance(seconds=10)
    assert process_outbox_batch(SessionFactory, service, worker_id="w-2", now_fn=clock.now) == 0

    # Once lease expires, worker w-2 recovers it and sends with the exact same event_id.
    clock.advance(seconds=40)
    assert process_outbox_batch(SessionFactory, service, worker_id="w-2", now_fn=clock.now) == 1

    with SessionFactory() as db:
        retry_row = db.scalar(select(NotificationOutboxTable).where(NotificationOutboxTable.device_id == "dev-retry"))
        assert retry_row.status == "SENT"
        assert retry_row.fcm_message_id == "msg-ok-retry"
        assert retry_row.event_id == original_event_id

    retry_events = [ev for fid, ev in attempt_events if fid == "fid-retry"]
    assert len(retry_events) == 2
    assert retry_events[0] == retry_events[1] == original_event_id


def test_push_env_db_guard_rejects_non_test_database():
    # P2-05: Refuse non-sqlite databases unless name starts with "aspal_test_".
    with pytest.raises(AssertionError):
        _create_push_test_engine("mysql+pymysql://user:pass@127.0.0.1:3306/aspal")

    with pytest.raises(AssertionError):
        _create_push_test_engine("mysql+pymysql://user:pass@127.0.0.1:3306/prod_db")

    safe_engine = _create_push_test_engine("mysql+pymysql://user:pass@127.0.0.1:3306/aspal_test_notif")
    safe_engine.dispose()


def test_register_device_blocks_hijack_and_preserves_legitimate_switches(push_env):
    # P2-01: Active device owned by another user with different FID cannot be hijacked.
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]

    user_a = _register_user(client, "User A", "hijack-a@aspal.id")
    user_b = _register_user(client, "User B", "hijack-b@aspal.id")
    user_a_id = user_a["user"]["user_id"]
    user_b_id = user_b["user"]["user_id"]

    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_a["access_token"]),
            json={"device_id": "dev-a", "firebase_installation_id": "fid-a", "platform": "android"},
        ).status_code
        == 200
    )
    assert (
        client.put(
            "/api/v1/me/devices",
            headers=_auth(user_b["access_token"]),
            json={"device_id": "dev-b", "firebase_installation_id": "fid-b", "platform": "android"},
        ).status_code
        == 200
    )

    # Hijack attempt using User B's existing FID or an attacker FID must fail with 403.
    for attacker_fid in ("fid-b", "fid-attacker-new"):
        hijack = client.put(
            "/api/v1/me/devices",
            headers=_auth(user_b["access_token"]),
            json={"device_id": "dev-a", "firebase_installation_id": attacker_fid, "platform": "android"},
        )
        assert hijack.status_code == 403
        assert hijack.json()["code"] == "FORBIDDEN"
        assert (
            hijack.json()["message"]
            == "Tidak diizinkan mengambil alih perangkat aktif milik pengguna lain."
        )

    # Neither User A's device nor User B's device was altered or deleted.
    with SessionFactory() as db:
        dev_a = db.get(UserDeviceTable, "dev-a")
        dev_b = db.get(UserDeviceTable, "dev-b")
        assert dev_a is not None and dev_a.user_id == user_a_id and dev_a.firebase_installation_id == "fid-a" and dev_a.is_active is True
        assert dev_b is not None and dev_b.user_id == user_b_id and dev_b.firebase_installation_id == "fid-b" and dev_b.is_active is True

    # Legitimate shared-phone account switch (same FID) still works.
    shared_switch = client.put(
        "/api/v1/me/devices",
        headers=_auth(user_b["access_token"]),
        json={"device_id": "dev-a", "firebase_installation_id": "fid-a", "platform": "android"},
    )
    assert shared_switch.status_code == 200
    assert shared_switch.json()["user_id"] == user_b_id

    # Deactivating dev-a allows another account to claim dev-a with a new FID.
    assert client.delete("/api/v1/me/devices/dev-a", headers=_auth(user_b["access_token"])).status_code == 200
    reclaim = client.put(
        "/api/v1/me/devices",
        headers=_auth(user_a["access_token"]),
        json={"device_id": "dev-a", "firebase_installation_id": "fid-a-reclaimed", "platform": "android"},
    )
    assert reclaim.status_code == 200
    assert reclaim.json()["user_id"] == user_a_id
    assert reclaim.json()["firebase_installation_id"] == "fid-a-reclaimed"
    assert reclaim.json()["is_active"] is True


def test_register_device_retries_integrity_error_and_bounds_retries(push_env, monkeypatch):
    # P2-02: Concurrent IntegrityError on device_id or FID rolls back and retries cleanly to 200.
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]

    user_a = _register_user(client, "Race User", "race-dev@aspal.id")
    user_a_id = user_a["user"]["user_id"]

    real_commit = Session.commit
    state = {"calls": 0}

    def commit_with_race_on_device_id(self):
        state["calls"] += 1
        if state["calls"] == 1:
            with SessionFactory() as racing_db:
                now = datetime.now(UTC)
                racing_db.add(
                    UserDeviceTable(
                        device_id="dev-race-1",
                        user_id=user_a_id,
                        session_id=None,
                        firebase_installation_id="fid-race-1",
                        platform="android",
                        is_active=True,
                        created_at=now,
                        updated_at=now,
                        last_seen_at=now,
                    )
                )
                real_commit(racing_db)
            raise IntegrityError("INSERT", {}, Exception("duplicate device_id"))
        return real_commit(self)

    monkeypatch.setattr(Session, "commit", commit_with_race_on_device_id)
    resp1 = client.put(
        "/api/v1/me/devices",
        headers=_auth(user_a["access_token"]),
        json={"device_id": "dev-race-1", "firebase_installation_id": "fid-race-1", "platform": "android"},
    )
    assert resp1.status_code == 200
    assert resp1.json()["device_id"] == "dev-race-1"
    assert state["calls"] == 2

    # Concurrent race on same FID with different device_id.
    state["calls"] = 0

    def commit_with_race_on_fid(self):
        state["calls"] += 1
        if state["calls"] == 1:
            with SessionFactory() as racing_db:
                now = datetime.now(UTC)
                racing_db.add(
                    UserDeviceTable(
                        device_id="dev-race-old",
                        user_id=user_a_id,
                        session_id=None,
                        firebase_installation_id="fid-race-shared",
                        platform="android",
                        is_active=True,
                        created_at=now,
                        updated_at=now,
                        last_seen_at=now,
                    )
                )
                real_commit(racing_db)
            raise IntegrityError("INSERT", {}, Exception("duplicate fid"))
        return real_commit(self)

    monkeypatch.setattr(Session, "commit", commit_with_race_on_fid)
    resp2 = client.put(
        "/api/v1/me/devices",
        headers=_auth(user_a["access_token"]),
        json={"device_id": "dev-race-new", "firebase_installation_id": "fid-race-shared", "platform": "android"},
    )
    assert resp2.status_code == 200
    assert resp2.json()["device_id"] == "dev-race-new"
    assert state["calls"] == 2
    with SessionFactory() as db:
        assert db.get(UserDeviceTable, "dev-race-old") is None
        assert db.get(UserDeviceTable, "dev-race-new") is not None

    # Bounded retry: persistent IntegrityError stops after 1 initial + 2 retries = 3 attempts.
    attempts = {"count": 0}

    def always_fail_commit(self):
        attempts["count"] += 1
        raise IntegrityError("INSERT", {}, Exception("persistent fk error"))

    monkeypatch.setattr(Session, "commit", always_fail_commit)
    with SessionFactory() as db:
        with pytest.raises(IntegrityError):
            register_device(
                db,
                user_id=user_a_id,
                session_id=None,
                payload=DeviceRegistrationRequest(
                    device_id="dev-always-fail",
                    firebase_installation_id="fid-always-fail",
                    platform="android",
                ),
            )
    assert attempts["count"] == 3


def test_expired_and_revoked_sessions_stop_fcm_enqueue_and_dispatch(push_env, monkeypatch):
    # P2-08: Expired (>30d), revoked, or missing sessions stop enqueue & dispatch; sessionless works.
    client = push_env["client"]
    SessionFactory = push_env["SessionFactory"]
    clock = push_env["clock"]
    engine = push_env["engine"]

    owner_s1 = _register_user(client, "Owner", "exp-owner@aspal.id")
    owner_s2 = _login_user(client, "exp-owner@aspal.id")
    owner_s3 = _login_user(client, "exp-owner@aspal.id")
    actor = _register_user(client, "Actor", "exp-actor@aspal.id")
    owner_id = owner_s1["user"]["user_id"]

    # Register devices across sessions.
    for tok, dev_id, fid in [
        (owner_s1["access_token"], "dev-expired", "fid-expired"),
        (owner_s2["access_token"], "dev-revoked", "fid-revoked"),
        (owner_s3["access_token"], "dev-valid", "fid-valid"),
        (owner_s3["access_token"], "dev-sessionless", "fid-sessionless"),
    ]:
        assert (
            client.put(
                "/api/v1/me/devices",
                headers=_auth(tok),
                json={"device_id": dev_id, "firebase_installation_id": fid, "platform": "android"},
            ).status_code
            == 200
        )

    with SessionFactory() as db:
        dev_exp = db.get(UserDeviceTable, "dev-expired")
        dev_rev = db.get(UserDeviceTable, "dev-revoked")
        dev_sl = db.get(UserDeviceTable, "dev-sessionless")
        assert dev_exp and dev_exp.session_id
        assert dev_rev and dev_rev.session_id
        assert dev_sl

        s_exp = db.get(UserSessionTable, dev_exp.session_id)
        s_rev = db.get(UserSessionTable, dev_rev.session_id)
        s_exp.expires_at = datetime.now(UTC) - timedelta(days=1)
        s_rev.revoked_at = datetime.now(UTC) - timedelta(minutes=5)
        dev_sl.session_id = None

        if engine.dialect.name == "sqlite":
            now = datetime.now(UTC)
            db.add(
                UserDeviceTable(
                    device_id="dev-missing-ses",
                    user_id=owner_id,
                    session_id="ses-does-not-exist",
                    firebase_installation_id="fid-missing-ses",
                    platform="android",
                    is_active=True,
                    created_at=now,
                    updated_at=now,
                    last_seen_at=now,
                )
            )
        db.commit()

    report_id = _seed_report(SessionFactory, owner_id)
    r = client.post(
        f"/api/v1/reports/{report_id}/followups",
        headers=_auth(actor["access_token"]),
        data={"data": json.dumps({"followup_id": str(uuid4()), "road_condition": "SEDANG_DIPERBAIKI"})},
    )
    assert r.status_code == 201

    # Enqueue skipped expired/revoked/missing sessions and deactivated those devices.
    with SessionFactory() as db:
        outbox_rows = db.scalars(select(NotificationOutboxTable)).all()
        assert {o.device_id for o in outbox_rows} == {"dev-valid", "dev-sessionless"}

        for dead_id in ("dev-expired", "dev-revoked"):
            d = db.get(UserDeviceTable, dead_id)
            assert d is not None and d.is_active is False and d.session_id is None
        if engine.dialect.name == "sqlite":
            d_miss = db.get(UserDeviceTable, "dev-missing-ses")
            assert d_miss is not None and d_miss.is_active is False and d_miss.session_id is None

    # Now expire dev-valid's session BEFORE the worker dispatches the already-enqueued outbox row.
    clock.current = datetime.now(UTC) + timedelta(days=31)
    sent_fids: list[str] = []

    def fake_send(msg: messaging.Message, app=None):
        sent_fids.append(msg.fid)
        return f"msg-{len(sent_fids)}"

    service = FcmPushService(enabled=True, project_id="notifikasi-2411522037")
    monkeypatch.setattr(service, "_ensure_app", lambda: object())
    monkeypatch.setattr(messaging, "send", fake_send)

    processed = process_outbox_batch(SessionFactory, service, worker_id="w-exp", now_fn=clock.now)
    assert processed == 2
    assert sent_fids == ["fid-sessionless"]

    with SessionFactory() as db:
        row_valid = db.scalar(
            select(NotificationOutboxTable).where(NotificationOutboxTable.device_id == "dev-valid")
        )
        row_sl = db.scalar(
            select(NotificationOutboxTable).where(NotificationOutboxTable.device_id == "dev-sessionless")
        )
        assert row_valid is not None
        assert row_valid.status == "FAILED"
        assert row_valid.last_error == "SESSION_EXPIRED"

        d_valid = db.get(UserDeviceTable, "dev-valid")
        assert d_valid is not None and d_valid.is_active is False and d_valid.session_id is None

        assert row_sl is not None and row_sl.status == "SENT"
        d_sl = db.get(UserDeviceTable, "dev-sessionless")
        assert d_sl is not None and d_sl.is_active is True and d_sl.session_id is None
