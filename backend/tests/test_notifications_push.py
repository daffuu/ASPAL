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
from app.modules.notifications.fcm_service import FcmPushService, FcmSendResult
from app.modules.notifications.outbox_worker import process_outbox_batch


class MutableClock:
    def __init__(self, initial: datetime | None = None) -> None:
        self.current = initial or datetime.now(UTC)

    def now(self) -> datetime:
        return self.current

    def advance(self, **kwargs: int) -> None:
        self.current = self.current + timedelta(**kwargs)


@pytest.fixture()
def push_env(monkeypatch):
    clock = MutableClock()
    monkeypatch.setattr(settings, "fcm_enabled", True)
    monkeypatch.setattr(settings, "fcm_outbox_max_attempts", 3)
    monkeypatch.setattr(settings, "fcm_outbox_base_backoff_seconds", 10)
    monkeypatch.setattr(settings, "fcm_outbox_lease_seconds", 60)

    db_url = os.getenv("ASPAL_NOTIF_TEST_DB_URL", "sqlite+pysqlite:///:memory:")
    if db_url.startswith("sqlite"):
        engine = create_engine(
            db_url,
            connect_args={"check_same_thread": False},
            poolclass=StaticPool,
            future=True,
        )
    else:
        engine = create_engine(db_url, pool_pre_ping=True, future=True)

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
