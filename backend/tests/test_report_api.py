import io
import json
import os
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from threading import Barrier
from uuid import uuid4

import pytest
from app.core.database import Base, get_db
from app.core.security import CurrentUser, get_current_user
from app.main import create_app
from app.models.tables import MediaAssetTable, ReportTable, UserTable
from app.reports.router import cleanup_orphan_report_media, get_report_media
from fastapi import Header
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import create_engine, func, select
from sqlalchemy.orm import Session
from sqlalchemy.pool import StaticPool


class FixtureMedia:
    def __init__(self, root):
        self.root = root
        self.fail_thumbnail = False

    def put(self, key, content):
        if self.fail_thumbnail and any(self.root.iterdir()):
            raise OSError("simulated media failure")
        pending = self.root / (key + ".tmp")
        pending.write_bytes(content)
        pending.replace(self.root / key)

    def discard(self, key):
        (self.root / key).unlink(missing_ok=True)

    def read(self, key):
        return (self.root / key).read_bytes()

    def objects(self):
        return [
            (p.name, datetime.fromtimestamp(p.stat().st_mtime, UTC))
            for p in self.root.iterdir()
        ]


@pytest.fixture
def api(tmp_path):
    url = os.environ.get("ASPAL_B5C_TEST_MYSQL_URL")
    if not url:
        pytest.skip("Requires isolated MySQL via ASPAL_B5C_TEST_MYSQL_URL")
    engine = create_engine(url)
    assert engine.dialect.name == "mysql" and engine.url.database.startswith(
        "aspal_test_"
    )
    Base.metadata.create_all(engine)
    users = [str(uuid4()), str(uuid4())]
    with Session(engine) as db:
        for uid in users:
            db.add(
                UserTable(
                    user_id=uid,
                    display_name="Fixture",
                    email=uid + "@example.test",
                    password_hash="fixture",
                )
            )
        db.commit()
    app = create_app()
    media = FixtureMedia(tmp_path)

    def session():
        with Session(engine) as db:
            yield db

    def current_user(x_test_user: str = Header(default=users[0])):
        return CurrentUser(x_test_user, "fixture@example.test")

    app.dependency_overrides.update(
        {
            get_current_user: current_user,
            get_db: session,
            get_report_media: lambda: media,
        }
    )
    with TestClient(app, raise_server_exceptions=False) as client:
        yield client, engine, media, users
    engine.dispose()


def sample():
    buf = io.BytesIO()
    Image.new("RGB", (500, 400)).save(buf, format="PNG")
    return {
        "report_id": str(uuid4()),
        "latitude": -6.2,
        "longitude": 106.8,
        "category": "Lubang",
        "gps_source": "manual",
    }, buf.getvalue()


def post(client, body, photo, **kwargs):
    return client.post(
        "/api/v1/reports",
        data={"data": json.dumps(body)},
        files={"photo": ("road.png", photo, "image/png")},
        **kwargs,
    )


def test_concurrent_upload_and_history(api):
    client, _engine, _media, users = api
    body, photo = sample()
    start = Barrier(2)

    def upload():
        start.wait(timeout=10)
        return post(client, body, photo)

    with ThreadPoolExecutor(2) as pool:
        replies = [f.result() for f in [pool.submit(upload), pool.submit(upload)]]
    assert [r.status_code for r in replies] == [201, 201]
    receipt = replies[0].json()
    assert receipt == replies[1].json()
    assert receipt["road_condition"] == "MASIH_RUSAK"
    assert post(client, {**body, "description": "changed"}, photo).status_code == 409
    other = {"x-test-user": users[1]}
    assert client.get(receipt["photo_remote_url"]).content == photo
    assert client.get(receipt["thumbnail_url"], headers=other).status_code == 403
    assert client.get("/api/v1/reports/mine", headers=other).json()["items"] == []
    assert post(client, body, photo, headers=other).status_code == 201
    assert post(client, {**body, "report_id": str(uuid4())}, photo).status_code == 201
    first = client.get("/api/v1/reports/mine?limit=1").json()
    second = client.get(
        "/api/v1/reports/mine", params={"cursor": first["next_cursor"]}
    ).json()
    assert len(second["items"]) == 1 and second["next_cursor"] is None
    assert second["items"][0]["report_id"] != first["items"][0]["report_id"]


def test_invalid_and_rollback(api):
    client, engine, media, users = api
    body, photo = sample()
    assert post(client, {**body, "latitude": 91}, photo).status_code == 422
    assert post(client, {**body, "user_id": users[1]}, photo).status_code == 422
    assert post(client, body, b"bad").status_code == 415
    assert post(client, body, b"x" * 2_000_001).status_code == 413
    media.fail_thumbnail = True
    assert post(client, body, photo).status_code == 500
    media.fail_thumbnail = False
    from sqlalchemy import event

    def fail_asset_insert(mapper, connection, asset):
        # Inject an invalid owner so MySQL itself rejects the FK after put().
        asset.owner_user_id = "missing-test-owner"

    event.listen(MediaAssetTable, "before_insert", fail_asset_insert)
    try:
        assert post(client, body, photo).status_code == 500
    finally:
        event.remove(MediaAssetTable, "before_insert", fail_asset_insert)
    assert list(media.root.iterdir()) == []
    with Session(engine) as db:
        assert (
            db.scalar(
                select(func.count())
                .select_from(ReportTable)
                .where(ReportTable.user_id == users[0])
            )
            == 0
        )
    assert post(client, body, photo).status_code == 201


def test_cleanup_preserves_recent_and_referenced_media(api):
    client, engine, media, _users = api
    body, photo = sample()
    assert post(client, body, photo).status_code == 201
    referenced = list(media.root.iterdir())
    media.put("old-orphan", b"test")
    now = datetime.now(UTC)
    old = (now - timedelta(hours=25)).timestamp()
    for path in media.root.iterdir():
        os.utime(path, (old, old))
    media.put("recent-orphan", b"test")
    with Session(engine) as db:
        cleanup_orphan_report_media(db, media, now)
    assert all(path.exists() for path in referenced)
    assert (media.root / "recent-orphan").exists()
    assert not (media.root / "old-orphan").exists()


@pytest.fixture
def sqlite_api(tmp_path):
    engine = create_engine(
        "sqlite+pysqlite:///:memory:",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
        future=True,
    )
    Base.metadata.create_all(engine)
    uid = str(uuid4())
    with Session(engine) as db:
        db.add(
            UserTable(
                user_id=uid,
                display_name="SQLite Fixture",
                email=uid + "@example.test",
                password_hash="fixture",
            )
        )
        db.commit()

    app = create_app()
    media = FixtureMedia(tmp_path)

    def session():
        with Session(engine) as db:
            yield db

    def current_user():
        return CurrentUser(uid, "fixture@example.test")

    app.dependency_overrides.update(
        {
            get_current_user: current_user,
            get_db: session,
            get_report_media: lambda: media,
        }
    )
    try:
        with TestClient(app) as client:
            yield client
    finally:
        Base.metadata.drop_all(engine)
        engine.dispose()


def test_upload_rejects_unbounded_inputs_and_invalid_created_at_year(sqlite_api):
    # P2-04: Bound description, gps_accuracy, and created_at year to prevent DB DataError 500.
    client = sqlite_api
    body, photo = sample()

    # description > 10000 chars -> 422.
    over_desc = post(client, {**body, "description": "a" * 10001}, photo)
    assert over_desc.status_code == 422
    assert over_desc.json()["code"] == "INVALID_REPORT"

    # gps_accuracy > 1e7 -> 422.
    for bad_acc in (1e7 + 1, 1e300, -0.1):
        resp = post(client, {**body, "report_id": str(uuid4()), "gps_accuracy": bad_acc}, photo)
        assert resp.status_code == 422, bad_acc
        assert resp.json()["code"] == "INVALID_REPORT"

    # created_at outside [1970, 9999] UTC or UTC overflow -> 422.
    for bad_ts in (
        "1969-12-31T23:59:59Z",
        "0001-01-01T00:00:00Z",
        "1970-01-01T00:00:00+07:00",
        "9999-12-31T23:59:59-05:00",
    ):
        resp = post(client, {**body, "report_id": str(uuid4()), "created_at": bad_ts}, photo)
        assert resp.status_code == 422, bad_ts
        assert resp.json()["code"] == "INVALID_REPORT"

    # Boundary valid values -> 201.
    valid_resp = post(
        client,
        {
            **body,
            "report_id": str(uuid4()),
            "description": "b" * 10000,
            "gps_accuracy": 1e7,
            "created_at": "1970-01-01T00:00:00Z",
        },
        photo,
    )
    assert valid_resp.status_code == 201
