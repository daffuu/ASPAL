from __future__ import annotations

import os
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.core.database import Base, get_db
from app.main import create_app
from app.models import tables  # noqa: F401
from app.models.tables import UserSessionTable, UserTable
from app.modules.auth import (
    ACCESS_TOKEN_EXPIRE_MINUTES,
    REFRESH_TOKEN_EXPIRE_DAYS,
    hash_refresh_token,
)
from app.modules.auth.security import decode_access_token, ensure_utc


class MutableClock:
    def __init__(self, initial: datetime | None = None) -> None:
        self.current = initial or datetime(2026, 12, 12, 0, 0, 0, tzinfo=timezone.utc)

    def now(self) -> datetime:
        return self.current

    def advance(self, **kwargs: int) -> None:
        self.current = self.current + timedelta(**kwargs)


def _create_test_engine(db_url: str):
    if db_url.startswith("sqlite"):
        if ":memory:" in db_url:
            return create_engine(
                db_url,
                connect_args={"check_same_thread": False},
                poolclass=StaticPool,
                future=True,
            )
        return create_engine(
            db_url,
            connect_args={"check_same_thread": False},
            future=True,
        )
    from sqlalchemy.engine import make_url
    assert make_url(db_url).database.startswith("aspal_test_")
    return create_engine(db_url, pool_pre_ping=True, future=True)


@pytest.fixture()
def auth_env():
    clock = MutableClock()
    db_url = os.getenv("ASPAL_TEST_DATABASE_URL", "sqlite+pysqlite:///:memory:")
    engine = _create_test_engine(db_url)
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
        yield client, SessionFactory, clock

    Base.metadata.drop_all(bind=engine)
    engine.dispose()


def _auth_header(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


def test_register_argon2id_hash_and_token_storage(auth_env):
    client, SessionFactory, _clock = auth_env

    resp = client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Zaki Alfurqani",
            "email": "Zaki@Aspal.ID",
            "password": "PasswordKuat123!",
        },
    )
    assert resp.status_code == 201
    body = resp.json()
    assert body["user"]["email"] == "zaki@aspal.id"
    assert body["user"]["display_name"] == "Zaki Alfurqani"
    assert body["user"]["user_id"].startswith("usr-")
    assert body["access_token"]
    assert body["refresh_token"]

    with SessionFactory() as db:
        user = db.query(UserTable).filter(UserTable.email == "zaki@aspal.id").one()
        assert user.password_hash.startswith("$argon2id$")
        assert "PasswordKuat123!" not in user.password_hash

        session = db.query(UserSessionTable).filter(UserSessionTable.user_id == user.user_id).one()
        assert session.refresh_token_hash != body["refresh_token"]
        assert session.refresh_token_hash == hash_refresh_token(body["refresh_token"])
        assert len(session.refresh_token_hash) == 64


def test_register_duplicate_email_returns_409_error_schema(auth_env):
    client, _SessionFactory, _clock = auth_env
    payload = {
        "display_name": "Zaki",
        "email": "zaki@aspal.id",
        "password": "Password123!",
    }
    first = client.post("/api/v1/auth/register", json=payload)
    assert first.status_code == 201

    duplicate = client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Duplikat",
            "email": "  ZAKI@ASPAL.ID  ",
            "password": "PasswordLain123!",
        },
    )
    assert duplicate.status_code == 409
    assert duplicate.json()["code"] == "DUPLICATE_EMAIL"
    assert "message" in duplicate.json()


def test_register_duplicate_email_concurrent(tmp_path: Path):
    db_url = os.getenv("ASPAL_TEST_DATABASE_URL", f"sqlite+pysqlite:///{tmp_path / 'concurrent.db'}")
    engine = _create_test_engine(db_url)
    Base.metadata.drop_all(bind=engine)
    Base.metadata.create_all(bind=engine)
    SessionFactory = sessionmaker(bind=engine, autoflush=False, autocommit=False)
    clock = MutableClock()

    app = create_app(now_fn=clock.now)

    def override_get_db():
        db = SessionFactory()
        try:
            yield db
        finally:
            db.close()

    app.dependency_overrides[get_db] = override_get_db

    def attempt(idx: int) -> int:
        with TestClient(app) as local_client:
            res = local_client.post(
                "/api/v1/auth/register",
                json={
                    "display_name": f"User {idx}",
                    "email": "race@aspal.id",
                    "password": "Password123!",
                },
            )
            return res.status_code

    with ThreadPoolExecutor(max_workers=4) as pool:
        statuses = list(pool.map(attempt, range(4)))

    assert statuses.count(201) == 1
    assert statuses.count(409) == 3

    with SessionFactory() as db:
        assert db.query(UserTable).filter(UserTable.email == "race@aspal.id").count() == 1

    Base.metadata.drop_all(bind=engine)
    engine.dispose()


def test_login_and_jwt_15_minute_expiry(auth_env):
    client, _SessionFactory, clock = auth_env
    client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Zaki",
            "email": "zaki@aspal.id",
            "password": "Password123!",
        },
    )

    bad = client.post(
        "/api/v1/auth/login",
        json={"email": "zaki@aspal.id", "password": "SalahPassword"},
    )
    assert bad.status_code == 401
    assert bad.json()["code"] == "INVALID_CREDENTIALS"

    ok = client.post(
        "/api/v1/auth/login",
        json={"email": "zaki@aspal.id", "password": "Password123!"},
    )
    assert ok.status_code == 200
    token = ok.json()["access_token"]

    # 14 menit 59 detik masih valid
    clock.advance(minutes=ACCESS_TOKEN_EXPIRE_MINUTES - 1, seconds=59)
    me_valid = client.get("/api/v1/auth/me", headers=_auth_header(token))
    assert me_valid.status_code == 200

    # Tepat 15 menit -> kedaluwarsa (401)
    clock.advance(seconds=1)
    me_expired = client.get("/api/v1/auth/me", headers=_auth_header(token))
    assert me_expired.status_code == 401
    assert me_expired.json()["code"] == "TOKEN_EXPIRED"


def test_refresh_rotation_and_30_day_absolute_limit(auth_env):
    client, _SessionFactory, clock = auth_env
    reg = client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Zaki",
            "email": "zaki@aspal.id",
            "password": "Password123!",
        },
    )
    initial = reg.json()
    first_refresh = initial["refresh_token"]
    initial_offline_exp = initial["offline_session_expires_at"]

    # Lewat 15 menit, refresh berhasil dan merotasi token
    clock.advance(minutes=20)
    refreshed = client.post(
        "/api/v1/auth/refresh",
        json={"refresh_token": first_refresh},
    )
    assert refreshed.status_code == 200
    r_body = refreshed.json()
    assert r_body["refresh_token"] != first_refresh
    assert r_body["access_token"] != initial["access_token"]
    # Masa sesi 30 hari sejak login awal tidak ikut diperpanjang
    assert r_body["offline_session_expires_at"] == initial_offline_exp

    # Refresh token lama tidak boleh bisa dipakai lagi
    reuse_old = client.post(
        "/api/v1/auth/refresh",
        json={"refresh_token": first_refresh},
    )
    assert reuse_old.status_code == 401
    assert reuse_old.json()["code"] == "INVALID_TOKEN"

    # Access token baru dapat mengakses endpoint privat
    me = client.get("/api/v1/auth/me", headers=_auth_header(r_body["access_token"]))
    assert me.status_code == 200

    # Melewati 30 hari dari login awal -> sesi habis
    clock.advance(days=REFRESH_TOKEN_EXPIRE_DAYS)
    expired_refresh = client.post(
        "/api/v1/auth/refresh",
        json={"refresh_token": r_body["refresh_token"]},
    )
    assert expired_refresh.status_code == 401
    assert expired_refresh.json()["code"] == "SESSION_EXPIRED"


def test_logout_revokes_access_and_refresh_immediately(auth_env):
    client, _SessionFactory, _clock = auth_env
    reg = client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Zaki",
            "email": "zaki@aspal.id",
            "password": "Password123!",
        },
    ).json()

    logout_resp = client.post("/api/v1/auth/logout", headers=_auth_header(reg["access_token"]))
    assert logout_resp.status_code == 200

    # Access token yang belum 15 menit tetap ditolak karena sesi sudah dicabut
    me_after = client.get("/api/v1/auth/me", headers=_auth_header(reg["access_token"]))
    assert me_after.status_code == 401
    assert me_after.json()["code"] == "SESSION_REVOKED"

    # Refresh token dari sesi yang dicabut juga ditolak
    refresh_after = client.post(
        "/api/v1/auth/refresh",
        json={"refresh_token": reg["refresh_token"]},
    )
    assert refresh_after.status_code == 401
    assert refresh_after.json()["code"] == "SESSION_EXPIRED"


def test_profile_update_password_change_and_two_account_isolation(auth_env):
    client, _SessionFactory, _clock = auth_env
    acc_a = client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Akun A",
            "email": "a@aspal.id",
            "password": "PasswordA123!",
        },
    ).json()
    acc_b = client.post(
        "/api/v1/auth/register",
        json={
            "display_name": "Akun B",
            "email": "b@aspal.id",
            "password": "PasswordB123!",
        },
    ).json()

    # Login kedua Akun A (perangkat lain) untuk verifikasi revokasi sesi lain saat ubah password
    acc_a_device2 = client.post(
        "/api/v1/auth/login",
        json={"email": "a@aspal.id", "password": "PasswordA123!"},
    ).json()

    # Ubah profil Akun A (body tidak boleh menyuntikkan user_id)
    inject_attempt = client.patch(
        "/api/v1/auth/me",
        headers=_auth_header(acc_a["access_token"]),
        json={"display_name": "Hack", "user_id": acc_b["user"]["user_id"]},
    )
    assert inject_attempt.status_code == 422
    assert inject_attempt.json()["code"] == "VALIDATION_ERROR"

    patch_a = client.patch(
        "/api/v1/auth/me",
        headers=_auth_header(acc_a["access_token"]),
        json={"display_name": "Akun A Baru"},
    )
    assert patch_a.status_code == 200
    assert patch_a.json()["user_id"] == acc_a["user"]["user_id"]
    assert patch_a.json()["display_name"] == "Akun A Baru"

    # Profil Akun B tidak berubah sama sekali
    me_b = client.get("/api/v1/auth/me", headers=_auth_header(acc_b["access_token"]))
    assert me_b.status_code == 200
    assert me_b.json()["user_id"] == acc_b["user"]["user_id"]
    assert me_b.json()["display_name"] == "Akun B"

    # Ubah password dengan kata sandi lama salah -> 400
    wrong_pw = client.patch(
        "/api/v1/auth/password",
        headers=_auth_header(acc_a["access_token"]),
        json={"current_password": "SalahPassword", "new_password": "PasswordBaru999!"},
    )
    assert wrong_pw.status_code == 400
    assert wrong_pw.json()["code"] == "INVALID_CURRENT_PASSWORD"

    # Ubah password valid
    ok_pw = client.patch(
        "/api/v1/auth/password",
        headers=_auth_header(acc_a["access_token"]),
        json={"current_password": "PasswordA123!", "new_password": "PasswordBaru999!"},
    )
    assert ok_pw.status_code == 200

    # Sesi perangkat lain Akun A dicabut, sesi aktif Akun A & Akun B tetap jalan
    assert (
        client.get("/api/v1/auth/me", headers=_auth_header(acc_a_device2["access_token"])).status_code
        == 401
    )
    assert client.get("/api/v1/auth/me", headers=_auth_header(acc_a["access_token"])).status_code == 200
    assert client.get("/api/v1/auth/me", headers=_auth_header(acc_b["access_token"])).status_code == 200

    # Login ulang pakai password lama gagal, pakai password baru sukses
    old_login = client.post(
        "/api/v1/auth/login",
        json={"email": "a@aspal.id", "password": "PasswordA123!"},
    )
    assert old_login.status_code == 401

    new_login = client.post(
        "/api/v1/auth/login",
        json={"email": "a@aspal.id", "password": "PasswordBaru999!"},
    )
    assert new_login.status_code == 200


def test_auth_timestamps_truncate_microseconds_for_datetime0_consistency():
    # P2-06: AuthService._now() truncates microseconds so MySQL DATETIME(0) round-trips without drift.
    clock = MutableClock(datetime(2026, 12, 12, 10, 20, 30, 987654, tzinfo=timezone.utc))
    engine = _create_test_engine("sqlite+pysqlite:///:memory:")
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

    try:
        with TestClient(app) as client:
            reg = client.post(
                "/api/v1/auth/register",
                json={
                    "display_name": "Micro User",
                    "email": "micro@aspal.id",
                    "password": "Password123!",
                },
            )
            assert reg.status_code == 201
            reg_body = reg.json()

            created_dt = datetime.fromisoformat(reg_body["user"]["created_at"])
            updated_dt = datetime.fromisoformat(reg_body["user"]["updated_at"])
            token_exp_dt = datetime.fromisoformat(reg_body["token_expires_at"])
            offline_exp_dt = datetime.fromisoformat(reg_body["offline_session_expires_at"])
            assert created_dt.microsecond == 0
            assert updated_dt.microsecond == 0
            assert token_exp_dt.microsecond == 0
            assert offline_exp_dt.microsecond == 0

            # JWT exp matches token_expires_at to the exact second.
            claims = decode_access_token(reg_body["access_token"], now=clock.now())
            assert datetime.fromtimestamp(claims["exp"], tz=timezone.utc) == token_exp_dt

            # DB columns also store microsecond=0 (no DATETIME(0) rounding drift).
            with SessionFactory() as db:
                user_row = db.query(UserTable).filter(UserTable.email == "micro@aspal.id").one()
                ses_row = (
                    db.query(UserSessionTable)
                    .filter(UserSessionTable.user_id == user_row.user_id)
                    .one()
                )
                assert ensure_utc(user_row.created_at).microsecond == 0
                assert ensure_utc(user_row.updated_at).microsecond == 0
                assert ensure_utc(ses_row.created_at).microsecond == 0
                assert ensure_utc(ses_row.expires_at).microsecond == 0
                assert ensure_utc(ses_row.expires_at) == offline_exp_dt

            # Advance clock with non-zero microseconds and verify refresh & profile update.
            clock.current = clock.current + timedelta(minutes=5, microseconds=765432)
            refreshed = client.post(
                "/api/v1/auth/refresh",
                json={"refresh_token": reg_body["refresh_token"]},
            )
            assert refreshed.status_code == 200
            ref_body = refreshed.json()
            assert ref_body["offline_session_expires_at"] == reg_body["offline_session_expires_at"]
            assert datetime.fromisoformat(ref_body["token_expires_at"]).microsecond == 0

            patched = client.patch(
                "/api/v1/auth/me",
                headers=_auth_header(ref_body["access_token"]),
                json={"display_name": "Micro Updated"},
            )
            assert patched.status_code == 200
            assert datetime.fromisoformat(patched.json()["updated_at"]).microsecond == 0
    finally:
        Base.metadata.drop_all(bind=engine)
        engine.dispose()
