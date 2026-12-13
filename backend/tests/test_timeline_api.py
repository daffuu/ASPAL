import importlib
import io
import json
import logging
import os
from datetime import UTC, datetime, timedelta
from uuid import uuid4

import pytest
from app.core.database import Base, get_db
from app.core.security import CurrentUser, get_current_user
from app.main import create_app
from app.models.tables import (
    FollowupEventTable,
    FollowupTable,
    MediaAssetTable,
    NotificationOutboxTable,
    ReportTable,
    UserTable,
)
from app.timeline.router import (
    cleanup_orphan_followup_media,
    get_timeline_media,
)
from fastapi import Header
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import create_engine, select
from sqlalchemy.orm import Session
from sqlalchemy.orm.exc import StaleDataError
from sqlalchemy.pool import StaticPool


class FixtureMedia:
    def __init__(self, root):
        self.root = root
        self.fail_on_second_put = False
        self._puts = 0

    def put(self, key: str, content: bytes) -> None:
        self._puts += 1
        if self.fail_on_second_put and self._puts >= 2:
            raise OSError("simulated media write failure")
        pending = self.root / f"{key}.tmp"
        pending.write_bytes(content)
        pending.replace(self.root / key)

    def discard(self, key: str) -> None:
        (self.root / key).unlink(missing_ok=True)

    def read(self, key: str) -> bytes:
        return (self.root / key).read_bytes()

    def objects(self):
        return [
            (p.name, datetime.fromtimestamp(p.stat().st_mtime, UTC))
            for p in self.root.iterdir()
            if not p.name.endswith(".tmp")
        ]


def _make_png(width: int = 640, height: int = 480, color=(30, 58, 138)) -> bytes:
    buf = io.BytesIO()
    Image.new("RGB", (width, height), color).save(buf, format="PNG")
    return buf.getvalue()


@pytest.fixture()
def env(tmp_path):
    mysql_url = os.environ.get("ASPAL_B5D_TEST_MYSQL_URL")
    if mysql_url:
        engine = create_engine(mysql_url, future=True)
        assert engine.url.database.startswith("aspal_test_")
    else:
        engine = create_engine(
            "sqlite+pysqlite:///:memory:",
            connect_args={"check_same_thread": False},
            poolclass=StaticPool,
            future=True,
        )
    Base.metadata.create_all(engine)

    user_a = "usr-a-" + uuid4().hex[:6]
    user_b = "usr-b-" + uuid4().hex[:6]
    with Session(engine) as db:
        db.add_all(
            [
                UserTable(
                    user_id=user_a,
                    display_name="Hasyfi",
                    email=f"{user_a}@aspal.test",
                    password_hash="hash-a",
                ),
                UserTable(
                    user_id=user_b,
                    display_name="Daffa",
                    email=f"{user_b}@aspal.test",
                    password_hash="hash-b",
                ),
            ]
        )
        db.commit()

    media = FixtureMedia(tmp_path)
    app = create_app()

    def override_db():
        with Session(engine) as db:
            yield db

    def override_user(x_test_user: str = Header(default=user_a)):
        return CurrentUser(user_id=x_test_user, email=f"{x_test_user}@aspal.test")

    app.dependency_overrides[get_db] = override_db
    app.dependency_overrides[get_current_user] = override_user
    app.dependency_overrides[get_timeline_media] = lambda: media

    try:
        yield {
            "client": TestClient(app),
            "engine": engine,
            "media": media,
            "user_a": user_a,
            "user_b": user_b,
            "tmp_path": tmp_path,
        }
    finally:
        Base.metadata.drop_all(engine)
        engine.dispose()


def _seed_report(
    engine,
    user_id: str,
    *,
    server_report_id: str | None = None,
    category: str = "Lubang",
    severity: str = "Parah",
    road_condition: str = "MASIH_RUSAK",
    created_at: datetime | None = None,
    media: FixtureMedia | None = None,
) -> str:
    rid = server_report_id or str(uuid4())
    ts = created_at or datetime.now(UTC)
    with Session(engine) as db:
        db.add(
            ReportTable(
                server_report_id=rid,
                client_report_id=str(uuid4()),
                user_id=user_id,
                category=category,
                severity=severity,
                description=f"Laporan {rid}",
                latitude=-0.9471,
                longitude=100.3543,
                gps_source="camera",
                road_condition=road_condition,
                created_at=ts,
            )
        )
        if media is not None:
            blob = _make_png(64, 64)
            mid = str(uuid4())
            media.put(mid, blob)
            db.add(
                MediaAssetTable(
                    media_id=mid,
                    owner_user_id=user_id,
                    entity_type="report",
                    entity_id=rid,
                    storage_key=mid,
                    size_bytes=len(blob),
                    created_at=ts,
                )
            )
        db.commit()
    return rid


def test_endpoints_require_authentication_by_default():
    app = create_app()
    client = TestClient(app)

    for method, url in [
        ("GET", "/api/v1/reports"),
        ("GET", "/api/v1/reports/srv-1"),
        ("GET", "/api/v1/reports/srv-1/followups"),
        ("POST", "/api/v1/reports/srv-1/followups"),
        ("GET", "/api/v1/me/history"),
        ("GET", "/api/v1/me/followup-updates"),
        ("GET", "/api/v1/timeline/media/m-1"),
    ]:
        resp = client.request(method, url)
        assert resp.status_code == 401


def test_b5d_read_timeline_pagination_25_reports_filters_detail_and_public_media(env):
    client = env["client"]
    engine = env["engine"]
    media = env["media"]
    user_a, user_b = env["user_a"], env["user_b"]
    base = datetime(2026, 12, 11, 8, 0, tzinfo=UTC)

    seeded_ids = []
    for i in range(25):
        # Sengaja buat beberapa timestamp sama untuk menguji stabilitas cursor (created_at, id).
        ts = base + timedelta(minutes=i // 2)
        rid = _seed_report(
            engine,
            user_a if i % 2 == 0 else user_b,
            server_report_id=f"srv-{i:02d}",
            category="Retak" if i % 3 == 0 else "Lubang",
            severity="Ringan" if i % 5 == 0 else "Parah",
            road_condition="SEDANG_DIPERBAIKI" if i % 4 == 0 else "MASIH_RUSAK",
            created_at=ts,
            media=media if i == 24 else None,
        )
        seeded_ids.append(rid)

    # Pagination 10 per halaman sampai habis (10 + 10 + 5 = 25 unik).
    collected = []
    cursor = None
    pages = 0
    while True:
        params = {"limit": 10}
        if cursor:
            params["cursor"] = cursor
        resp = client.get("/api/v1/reports", params=params, headers={"x-test-user": user_b})
        assert resp.status_code == 200
        body = resp.json()
        assert len(body["items"]) <= 10
        collected.extend(item["server_report_id"] for item in body["items"])
        cursor = body["next_cursor"]
        pages += 1
        if cursor is None:
            break

    assert pages == 3
    assert len(collected) == 25
    assert set(collected) == set(seeded_ids)
    assert collected[0] == "srv-24"

    # Filter kategori + severity + road_condition.
    filtered = client.get(
        "/api/v1/reports",
        params={
            "category": "Retak",
            "severity": "Parah",
            "road_condition": "SEDANG_DIPERBAIKI",
        },
        headers={"x-test-user": user_b},
    )
    assert filtered.status_code == 200
    assert all(
        item["category"] == "Retak"
        and item["severity"] == "Parah"
        and item["road_condition"] == "SEDANG_DIPERBAIKI"
        for item in filtered.json()["items"]
    )
    assert len(filtered.json()["items"]) > 0

    # Invalid cursor dan invalid filter road_condition -> 422.
    assert client.get("/api/v1/reports", params={"cursor": "does-not-exist"}).status_code == 422
    assert client.get("/api/v1/reports", params={"road_condition": "BAD"}).status_code == 422
    assert client.get("/api/v1/reports", params={"limit": 50}).status_code == 422

    # Detail laporan publik + media publik dapat diakses pengguna lain yang terautentikasi.
    detail = client.get("/api/v1/reports/srv-24", headers={"x-test-user": user_b})
    assert detail.status_code == 200
    djson = detail.json()
    assert djson["display_name"] == "Hasyfi"
    assert djson["photo_url"].startswith("/api/v1/timeline/media/")
    media_resp = client.get(djson["photo_url"], headers={"x-test-user": user_b})
    assert media_resp.status_code == 200
    assert media_resp.headers["content-type"] == "image/png"

    assert client.get("/api/v1/reports/missing-id").status_code == 404


def test_b5d_write_followup_upload_idempotency_conflict_media_and_road_condition(env):
    client = env["client"]
    engine = env["engine"]
    media = env["media"]
    user_a, user_b = env["user_a"], env["user_b"]
    report_id = _seed_report(engine, user_a, server_report_id="srv-rpt-fu")

    # 1. Upload tanpa foto (opsional) -> 201 & hitung ulang road_condition induk.
    fu1_uuid = str(uuid4())
    payload1 = {
        "followup_id": fu1_uuid,
        "server_report_id": report_id,
        "road_condition": "SEDANG_DIPERBAIKI",
        "note": "Alat berat datang",
    }
    resp1 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={"data": json.dumps(payload1)},
        headers={"x-test-user": user_b},
    )
    assert resp1.status_code == 201
    r1 = resp1.json()
    assert r1["followup_id"] == fu1_uuid
    assert r1["road_condition"] == "SEDANG_DIPERBAIKI"
    assert r1["photo_remote_url"] is None

    # Idempotent retry payload identik -> receipt sama persis, tidak duplikat di DB.
    retry1 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={"data": json.dumps(payload1)},
        headers={"x-test-user": user_b},
    )
    assert retry1.status_code == 201
    assert retry1.json()["server_followup_id"] == r1["server_followup_id"]

    # Konflik payload dengan UUID sama -> 409.
    conflict_payload = {**payload1, "road_condition": "SUDAH_DIPERBAIKI"}
    conflict = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={"data": json.dumps(conflict_payload)},
        headers={"x-test-user": user_b},
    )
    assert conflict.status_code == 409
    assert conflict.json()["code"] == "PAYLOAD_CONFLICT"

    # 2. Upload kedua dengan foto PNG -> 201, thumbnail <=320px, road_condition induk jadi SUDAH_DIPERBAIKI.
    fu2_uuid = str(uuid4())
    png = _make_png(640, 480)
    payload2 = {
        "followup_id": fu2_uuid,
        "road_condition": "SUDAH_DIPERBAIKI",
        "note": "Sudah mulus",
    }
    resp2 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={"data": json.dumps(payload2)},
        files={"photo": ("after.png", png, "image/png")},
        headers={"x-test-user": user_b},
    )
    assert resp2.status_code == 201
    r2 = resp2.json()
    assert r2["photo_remote_url"].startswith("/api/v1/timeline/media/")
    assert r2["thumbnail_url"].startswith("/api/v1/timeline/media/")

    # Verifikasi dimensi thumbnail <= 320 px.
    thumb_bytes = client.get(r2["thumbnail_url"], headers={"x-test-user": user_a}).content
    with Image.open(io.BytesIO(thumb_bytes)) as img:
        assert max(img.size) <= 320

    # Kondisi jalan laporan induk diperbarui otomatis di server.
    detail = client.get(f"/api/v1/reports/{report_id}", headers={"x-test-user": user_a}).json()
    assert detail["road_condition"] == "SUDAH_DIPERBAIKI"
    assert detail["followup_count"] == 2
    assert [f["followup_id"] for f in detail["followups"]] == [fu1_uuid, fu2_uuid]

    # GET /reports/{id}/followups kronologis.
    fu_list = client.get(
        f"/api/v1/reports/{report_id}/followups",
        headers={"x-test-user": user_a},
    )
    assert fu_list.status_code == 200
    assert [f["followup_id"] for f in fu_list.json()["items"]] == [fu1_uuid, fu2_uuid]

    # Validasi error: missing road_condition (422), spoofed user_id (422), oversized photo (413), bad image (415), missing report (404).
    assert (
        client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={"data": json.dumps({"followup_id": str(uuid4())})},
            headers={"x-test-user": user_b},
        ).status_code
        == 422
    )
    assert (
        client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {
                        "followup_id": str(uuid4()),
                        "road_condition": "MASIH_RUSAK",
                        "user_id": user_a,
                    }
                )
            },
            headers={"x-test-user": user_b},
        ).status_code
        == 422
    )
    assert (
        client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {"followup_id": str(uuid4()), "road_condition": "MASIH_RUSAK"}
                )
            },
            files={"photo": ("big.png", b"x" * 2_000_001, "image/png")},
            headers={"x-test-user": user_b},
        ).status_code
        == 413
    )
    assert (
        client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {"followup_id": str(uuid4()), "road_condition": "MASIH_RUSAK"}
                )
            },
            files={"photo": ("bad.png", b"not-an-image", "image/png")},
            headers={"x-test-user": user_b},
        ).status_code
        == 415
    )
    assert (
        client.post(
            "/api/v1/reports/missing/followups",
            data={
                "data": json.dumps(
                    {"followup_id": str(uuid4()), "road_condition": "MASIH_RUSAK"}
                )
            },
            headers={"x-test-user": user_b},
        ).status_code
        == 404
    )

    # Ownership 403 saat Akun A mencoba menghapus followup milik Akun B.
    del_forbidden = client.delete(
        f"/api/v1/reports/{report_id}/followups/{r2['server_followup_id']}",
        headers={"x-test-user": user_a},
    )
    assert del_forbidden.status_code == 403

    # Akun B menghapus followup miliknya -> road_condition induk kembali ke SEDANG_DIPERBAIKI.
    del_ok = client.delete(
        f"/api/v1/reports/{report_id}/followups/{r2['server_followup_id']}",
        headers={"x-test-user": user_b},
    )
    assert del_ok.status_code == 200
    after_del = client.get(f"/api/v1/reports/{report_id}", headers={"x-test-user": user_a}).json()
    assert after_del["road_condition"] == "SEDANG_DIPERBAIKI"

    # Cleanup media yatim > 24 jam.
    orphan = env["tmp_path"] / "orphan-file"
    orphan.write_bytes(b"stale")
    old_ts = (datetime.now(UTC) - timedelta(hours=25)).timestamp()
    os.utime(orphan, (old_ts, old_ts))
    with Session(engine) as db:
        cleanup_orphan_followup_media(db, media, datetime.now(UTC))
    assert not orphan.exists()


def test_b5d_write_combined_history_and_delta_followup_updates_two_accounts(env):
    client = env["client"]
    engine = env["engine"]
    user_a, user_b = env["user_a"], env["user_b"]

    r_a1 = _seed_report(
        engine,
        user_a,
        server_report_id="srv-a1",
        created_at=datetime(2026, 12, 11, 8, 0, tzinfo=UTC),
    )
    r_b1 = _seed_report(
        engine,
        user_b,
        server_report_id="srv-b1",
        created_at=datetime(2026, 12, 11, 8, 30, tzinfo=UTC),
    )

    # Akun A membuat followup pada laporannya sendiri -> TIDAK boleh bikin event notifikasi untuk A.
    self_fu = client.post(
        f"/api/v1/reports/{r_a1}/followups",
        data={
            "data": json.dumps(
                {"followup_id": str(uuid4()), "road_condition": "MASIH_RUSAK"}
            )
        },
        headers={"x-test-user": user_a},
    )
    assert self_fu.status_code == 201

    # Akun B membuat 2 followup pada laporan Akun A -> harus bikin 2 event untuk Akun A.
    for cond in ["SEDANG_DIPERBAIKI", "SUDAH_DIPERBAIKI"]:
        res = client.post(
            f"/api/v1/reports/{r_a1}/followups",
            data={
                "data": json.dumps(
                    {"followup_id": str(uuid4()), "road_condition": cond, "note": cond}
                )
            },
            headers={"x-test-user": user_b},
        )
        assert res.status_code == 201

    # /me/history gabungan untuk Akun A hanya memuat laporan A (srv-a1) + followup A (1), bukan milik B.
    hist_a = client.get("/api/v1/me/history", headers={"x-test-user": user_a})
    assert hist_a.status_code == 200
    items_a = hist_a.json()["items"]
    assert {i["kind"] for i in items_a} == {"report", "followup"}
    assert len(items_a) == 2
    assert all(i["user_id"] == user_a for i in items_a)

    # /me/history Akun B memuat laporan B (srv-b1) + 2 followup B -> total 3, uji pagination limit=2.
    page1_b = client.get(
        "/api/v1/me/history", params={"limit": 2}, headers={"x-test-user": user_b}
    ).json()
    assert len(page1_b["items"]) == 2
    assert page1_b["next_cursor"] is not None
    page2_b = client.get(
        "/api/v1/me/history",
        params={"limit": 2, "cursor": page1_b["next_cursor"]},
        headers={"x-test-user": user_b},
    ).json()
    assert len(page2_b["items"]) == 1
    assert page2_b["next_cursor"] is None

    # /me/followup-updates untuk Akun A: hanya 2 event dari Akun B (bukan self_fu milik A).
    upd1 = client.get(
        "/api/v1/me/followup-updates", headers={"x-test-user": user_a}
    ).json()
    assert len(upd1["items"]) == 2
    assert all(e["actor_user_id"] == user_b for e in upd1["items"])
    cursor1 = upd1["next_cursor"]
    assert cursor1 is not None

    # Akun B menambah 1 followup lagi -> delta cursor1 hanya mengembalikan 1 event baru.
    client.post(
        f"/api/v1/reports/{r_a1}/followups",
        data={
            "data": json.dumps(
                {"followup_id": str(uuid4()), "road_condition": "MASIH_RUSAK"}
            )
        },
        headers={"x-test-user": user_b},
    )
    upd2 = client.get(
        "/api/v1/me/followup-updates",
        params={"cursor": cursor1},
        headers={"x-test-user": user_a},
    ).json()
    assert len(upd2["items"]) == 1
    assert upd2["items"][0]["road_condition"] == "MASIH_RUSAK"

    # Akun B tidak melihat event laporan milik Akun A.
    upd_b = client.get(
        "/api/v1/me/followup-updates", headers={"x-test-user": user_b}
    ).json()
    assert upd_b["items"] == []
    with Session(engine) as db:
        assert db.scalar(select(FollowupEventTable).limit(1)) is not None
        assert db.scalar(select(FollowupTable).limit(1)) is not None


def test_b5d_write_media_rollback_same_uuid_different_users_and_followup_pagination(env):
    client = env["client"]
    engine = env["engine"]
    media = env["media"]
    user_a, user_b = env["user_a"], env["user_b"]
    report_id = _seed_report(engine, user_a, server_report_id="srv-edge")

    # 1. UUID sama dipakai dua akun berbeda -> keduanya sukses (unique key per user_id+UUID).
    shared_uuid = str(uuid4())
    png1 = _make_png(32, 32, (10, 20, 30))
    png2 = _make_png(32, 32, (90, 80, 70))
    for uid, blob in [(user_a, png1), (user_b, png2)]:
        res = client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {"followup_id": shared_uuid, "road_condition": "SEDANG_DIPERBAIKI"}
                )
            },
            files={"photo": ("p.png", blob, "image/png")},
            headers={"x-test-user": uid},
        )
        assert res.status_code == 201

    # Retry Akun B dengan foto berbeda untuk UUID sama -> 409 conflict.
    diff_photo = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {"followup_id": shared_uuid, "road_condition": "SEDANG_DIPERBAIKI"}
            )
        },
        files={"photo": ("p2.png", png1, "image/png")},
        headers={"x-test-user": user_b},
    )
    assert diff_photo.status_code == 409

    # 2. Pagination kronologis pada GET /reports/{id}/followups (limit=1).
    p1 = client.get(
        f"/api/v1/reports/{report_id}/followups",
        params={"limit": 1},
        headers={"x-test-user": user_a},
    ).json()
    assert len(p1["items"]) == 1
    assert p1["next_cursor"] is not None
    p2 = client.get(
        f"/api/v1/reports/{report_id}/followups",
        params={"limit": 1, "cursor": p1["next_cursor"]},
        headers={"x-test-user": user_a},
    ).json()
    assert len(p2["items"]) == 1
    assert p2["next_cursor"] is None
    assert p1["items"][0]["server_followup_id"] != p2["items"][0]["server_followup_id"]

    # 3. Kegagalan tulis media thumbnail -> DB rollback dan file pertama dibersihkan.
    files_before = set(env["tmp_path"].iterdir())
    media.fail_on_second_put = True
    media._puts = 0
    bad_uuid = str(uuid4())
    with pytest.raises(OSError):
        client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {"followup_id": bad_uuid, "road_condition": "SUDAH_DIPERBAIKI"}
                )
            },
            files={"photo": ("fail.png", png1, "image/png")},
            headers={"x-test-user": user_b},
        )
    media.fail_on_second_put = False
    assert set(env["tmp_path"].iterdir()) == files_before
    with Session(engine) as db:
        assert (
            db.scalar(
                select(FollowupTable).where(FollowupTable.client_followup_id == bad_uuid)
            )
            is None
        )


def test_b5d_road_condition_follows_server_reception_time_not_client_clock(env):
    client = env["client"]
    engine = env["engine"]
    user_a, user_b = env["user_a"], env["user_b"]
    report_id = _seed_report(engine, user_a, server_report_id="srv-rpt-sync-order")

    # Followup 1 dikirim duluan dengan jam klien jauh di masa depan (clock skew).
    r1 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {
                    "followup_id": str(uuid4()),
                    "road_condition": "SEDANG_DIPERBAIKI",
                    "created_at": "2099-01-01T00:00:00Z",
                }
            )
        },
        headers={"x-test-user": user_b},
    )
    assert r1.status_code == 201

    # Followup 2 dibuat offline dengan created_at lebih lama, tapi diterima server belakangan.
    r2 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {
                    "followup_id": str(uuid4()),
                    "road_condition": "SUDAH_DIPERBAIKI",
                    "created_at": "2026-12-01T00:00:00Z",
                }
            )
        },
        headers={"x-test-user": user_b},
    )
    assert r2.status_code == 201

    detail = client.get(f"/api/v1/reports/{report_id}", headers={"x-test-user": user_a}).json()
    assert detail["road_condition"] == "SUDAH_DIPERBAIKI"


def test_followup_persists_when_outbox_enqueue_fails_or_db_flushes_error(env, monkeypatch, caplog):
    # P2-03: Outbox enqueue failure must never roll back followup, event, or uploaded media.
    client = env["client"]
    engine = env["engine"]
    user_a, user_b = env["user_a"], env["user_b"]
    report_id = _seed_report(engine, user_a, server_report_id="srv-p203")
    png = _make_png(64, 64)

    timeline_router_mod = importlib.import_module("app.timeline.router")

    # Case 1: Python exception inside enqueue_followup_notifications.
    def boom_enqueue(*_args, **_kwargs):
        raise RuntimeError("secret-token-should-not-appear-in-logs")

    monkeypatch.setattr(timeline_router_mod, "enqueue_followup_notifications", boom_enqueue)
    with caplog.at_level(logging.WARNING, logger="app.timeline.router"):
        resp1 = client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {
                        "followup_id": str(uuid4()),
                        "road_condition": "SEDANG_DIPERBAIKI",
                        "note": "Private note text",
                    }
                )
            },
            files={"photo": ("p1.png", png, "image/png")},
            headers={"x-test-user": user_b},
        )
    assert resp1.status_code == 201
    fu1_id = resp1.json()["server_followup_id"]
    assert any("RuntimeError" in rec.message for rec in caplog.records)
    assert all("secret-token-should-not-appear-in-logs" not in rec.message for rec in caplog.records)
    assert all("Private note text" not in rec.message for rec in caplog.records)

    with Session(engine) as db:
        assert db.get(FollowupTable, fu1_id) is not None
        assert (
            db.scalar(
                select(FollowupEventTable).where(FollowupEventTable.server_followup_id == fu1_id)
            )
            is not None
        )
        media_rows = db.scalars(
            select(MediaAssetTable).where(MediaAssetTable.entity_id == fu1_id)
        ).all()
        assert len(media_rows) == 2
        assert db.get(ReportTable, report_id).road_condition == "SEDANG_DIPERBAIKI"

    # Case 2: Real DB IntegrityError triggered during flush inside begin_nested().
    def db_error_enqueue(db, **kwargs):
        # Violates NOT NULL constraint on firebase_installation_id during inner flush.
        db.add(
            NotificationOutboxTable(
                outbox_id=str(uuid4()),
                event_id=kwargs["event_id"],
                recipient_user_id=kwargs["recipient_user_id"],
                device_id="dev-missing",
                firebase_installation_id=None,
                server_report_id=kwargs["server_report_id"],
                server_followup_id=kwargs["server_followup_id"],
                road_condition=kwargs["road_condition"],
            )
        )
        return 1

    monkeypatch.setattr(timeline_router_mod, "enqueue_followup_notifications", db_error_enqueue)
    resp2 = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {
                    "followup_id": str(uuid4()),
                    "road_condition": "SUDAH_DIPERBAIKI",
                    "note": "Selesai diperbaiki",
                }
            )
        },
        files={"photo": ("p2.png", png, "image/png")},
        headers={"x-test-user": user_b},
    )
    assert resp2.status_code == 201
    fu2_id = resp2.json()["server_followup_id"]

    with Session(engine) as db:
        assert db.get(FollowupTable, fu2_id) is not None
        assert (
            db.scalar(
                select(FollowupEventTable).where(FollowupEventTable.server_followup_id == fu2_id)
            )
            is not None
        )
        media_rows = db.scalars(
            select(MediaAssetTable).where(MediaAssetTable.entity_id == fu2_id)
        ).all()
        assert len(media_rows) == 2
        assert db.scalars(select(NotificationOutboxTable)).all() == []
        assert db.get(ReportTable, report_id).road_condition == "SUDAH_DIPERBAIKI"


def test_followup_rejects_unbounded_note_and_invalid_created_at_year(env):
    # P2-04: Bound followup note length and created_at year to prevent DB DataError 500.
    client = env["client"]
    engine = env["engine"]
    user_a, user_b = env["user_a"], env["user_b"]
    report_id = _seed_report(engine, user_a, server_report_id="srv-p204")

    # Note > 10000 chars -> 422.
    over_note = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {
                    "followup_id": str(uuid4()),
                    "road_condition": "MASIH_RUSAK",
                    "note": "a" * 10001,
                }
            )
        },
        headers={"x-test-user": user_b},
    )
    assert over_note.status_code == 422
    assert over_note.json()["code"] == "INVALID_FOLLOWUP"

    # Invalid created_at years (<1970 or UTC overflow) -> 422.
    for bad_ts in (
        "1969-12-31T23:59:59Z",
        "0001-01-01T00:00:00Z",
        "1970-01-01T00:00:00+07:00",
        "9999-12-31T23:59:59-05:00",
    ):
        resp = client.post(
            f"/api/v1/reports/{report_id}/followups",
            data={
                "data": json.dumps(
                    {
                        "followup_id": str(uuid4()),
                        "road_condition": "MASIH_RUSAK",
                        "created_at": bad_ts,
                    }
                )
            },
            headers={"x-test-user": user_b},
        )
        assert resp.status_code == 422, bad_ts
        assert resp.json()["code"] == "INVALID_FOLLOWUP"

    # Boundary valid values (note == 10000 chars, created_at year == 1970) -> 201.
    ok_resp = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {
                    "followup_id": str(uuid4()),
                    "road_condition": "SEDANG_DIPERBAIKI",
                    "note": "b" * 10000,
                    "created_at": "1970-01-01T00:00:00Z",
                }
            )
        },
        headers={"x-test-user": user_b},
    )
    assert ok_resp.status_code == 201


def test_delete_followup_locks_parent_first_and_handles_stale_data_error_as_404(env, monkeypatch):
    # P2-07: Consistent lock order (parent -> followup) and StaleDataError -> 404.
    client = env["client"]
    engine = env["engine"]
    user_a, user_b = env["user_a"], env["user_b"]
    report_id = _seed_report(engine, user_a, server_report_id="srv-p207")

    created = client.post(
        f"/api/v1/reports/{report_id}/followups",
        data={
            "data": json.dumps(
                {"followup_id": str(uuid4()), "road_condition": "SEDANG_DIPERBAIKI"}
            )
        },
        files={"photo": ("p.png", _make_png(32, 32), "image/png")},
        headers={"x-test-user": user_b},
    )
    assert created.status_code == 201
    fu_id = created.json()["server_followup_id"]
    files_before = set(env["tmp_path"].iterdir())

    # Spy on Session.get to verify lock ordering and simulate StaleDataError on flush.
    get_calls: list[tuple[type, object, object]] = []
    real_get = Session.get
    real_flush = Session.flush

    def spy_get(self, entity, ident, *args, **kwargs):
        get_calls.append((entity, ident, kwargs.get("with_for_update")))
        return real_get(self, entity, ident, *args, **kwargs)

    def stale_flush(self, *args, **kwargs):
        if self.deleted:
            raise StaleDataError("DELETE statement expected 1 row, 0 matched")
        return real_flush(self, *args, **kwargs)

    monkeypatch.setattr(Session, "get", spy_get)
    monkeypatch.setattr(Session, "flush", stale_flush)

    stale_resp = client.delete(
        f"/api/v1/reports/{report_id}/followups/{fu_id}",
        headers={"x-test-user": user_b},
    )
    assert stale_resp.status_code == 404
    assert stale_resp.json()["code"] == "FOLLOWUP_NOT_FOUND"
    assert get_calls[:2] == [
        (ReportTable, report_id, True),
        (FollowupTable, fu_id, True),
    ]
    # Rolled-back stale delete must not discard media files.
    assert set(env["tmp_path"].iterdir()) == files_before

    # Restore normal flush: first delete returns 200, second delete returns 404.
    monkeypatch.setattr(Session, "flush", real_flush)
    first_del = client.delete(
        f"/api/v1/reports/{report_id}/followups/{fu_id}",
        headers={"x-test-user": user_b},
    )
    assert first_del.status_code == 200
    assert first_del.json()["deleted"] is True

    second_del = client.delete(
        f"/api/v1/reports/{report_id}/followups/{fu_id}",
        headers={"x-test-user": user_b},
    )
    assert second_del.status_code == 404
    assert second_del.json()["code"] == "FOLLOWUP_NOT_FOUND"


def test_me_history_rejects_malformed_cursors(env):
    # P3-07: Cursor prefix must be valid ISO-8601 datetime and suffix must start with r: or f:.
    client = env["client"]
    user_a = env["user_a"]

    for bad_cursor in (
        "garbage",
        "not-a-timestamp|r:srv-1",
        "2026-12-11T08:00:00+00:00|x:srv-1",
        "2026-12-11T08:00:00+00:00|r:",
        "2026-12-11T08:00:00+00:00|f:",
        "|r:srv-1",
    ):
        resp = client.get(
            "/api/v1/me/history",
            params={"cursor": bad_cursor},
            headers={"x-test-user": user_a},
        )
        assert resp.status_code == 422, bad_cursor
        assert resp.json()["code"] == "INVALID_CURSOR"

    for ok_cursor in (
        "2026-12-11T08:00:00+00:00|r:srv-1",
        "2026-12-11T08:00:00+00:00|f:fu-1",
    ):
        resp = client.get(
            "/api/v1/me/history",
            params={"cursor": ok_cursor},
            headers={"x-test-user": user_a},
        )
        assert resp.status_code == 200, ok_cursor


