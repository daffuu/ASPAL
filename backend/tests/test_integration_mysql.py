"""Run against an isolated database already migrated by Alembic."""
import io
import json
from datetime import datetime
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import text

from app.core.database import engine
from app.main import create_app


def test_two_accounts_on_migrated_mysql():
    if engine.dialect.name != "mysql" or not engine.url.database.startswith("aspal_test_"):
        pytest.skip("Requires ASPAL_DATABASE_URL pointing to migrated aspal_test_* on MySQL 8.4")
    with engine.connect() as db:
        assert db.scalar(text("SELECT VERSION()")).startswith("8.4.")
        assert db.scalar(text("SELECT version_num FROM alembic_version")) == "0004_device_notifications"

    app = create_app()
    assert not app.dependency_overrides
    with TestClient(app) as client:
        def call(method, path, status=200, token=None, **kwargs):
            headers = {"Authorization": f"Bearer {token}"} if token else {}
            response = client.request(method, "/api/v1" + path, headers=headers, **kwargs)
            assert response.status_code == status, (method, path, response.status_code)
            return response

        assert client.get("/health").json()["status"] == "ok"
        assert call("GET", "/health").json()["status"] == "ok"
        accounts = []
        for name in ("Ana", "Budi"):
            credentials = {"email": f"{uuid4().hex}@aspal.id", "password": "Password123!"}
            call("POST", "/auth/register", 201, json={**credentials, "display_name": name})
            login = call("POST", "/auth/login", json=credentials).json()
            refreshed = call("POST", "/auth/refresh", json={"refresh_token": login["refresh_token"]}).json()
            accounts.append(refreshed["access_token"])
        a, b = accounts
        assert call("GET", "/auth/me", token=a).json()["display_name"] == "Ana"
        assert call("PATCH", "/auth/me", token=a, json={"display_name": "Ana A"}).json()["display_name"] == "Ana A"
        call("PATCH", "/auth/password", token=a, json={"current_password": "Password123!", "new_password": "Password234!"})
        image = io.BytesIO()
        Image.new("RGB", (480, 120)).save(image, format="PNG")
        photo = image.getvalue()

        def upload(path, token, data, status=201):
            return call("POST", path, status, token, files={
                "data": (None, json.dumps(data)), "photo": ("road.png", photo, "image/png")
            }).json()

        captured = "2025-04-02T03:04:05.123456+00:00"
        report = {"report_id": str(uuid4()), "category": "Lubang", "latitude": -0.947123456,
                  "longitude": 100.354301234, "gps_accuracy": 2.5, "gps_source": "camera",
                  "created_at": captured}
        receipt = upload("/reports", a, report)
        assert upload("/reports", a, report) == receipt
        assert upload("/reports", a, {**report, "category": "Retak"}, 409)["code"] == "PAYLOAD_CONFLICT"
        rid = receipt["server_report_id"]
        path = "/reports/" + rid
        detail = call("GET", path, token=b).json()
        assert detail["created_at"] == captured
        assert datetime.fromisoformat(receipt["synced_at"]) > datetime.fromisoformat(captured)
        assert detail["latitude"] == report["latitude"] and detail["gps_accuracy"] == 2.5
        assert any(r["server_report_id"] == rid for r in call("GET", "/reports", token=b).json()["items"])
        assert call("GET", "/reports/mine", token=b).json()["items"] == []
        assert call("GET", "/reports/mine", token=a).json()["items"][0]["report_id"] == report["report_id"]
        def media(url, token, status=200):
            return call("GET", url.removeprefix("/api/v1"), status, token)
        assert media(receipt["photo_remote_url"], a).content == photo
        assert media(receipt["photo_remote_url"], b, 403).json()["code"] == "FORBIDDEN"
        media(detail["thumbnail_url"], None, 401)
        with Image.open(io.BytesIO(media(detail["thumbnail_url"], b).content)) as thumb:
            assert thumb.size == (320, 80)
        follow = {"followup_id": str(uuid4()), "road_condition": "SEDANG_DIPERBAIKI", "note": "Perbaikan"}
        assert upload("/reports", a, report) == receipt
        fp = path + "/followups"
        fu = upload(fp, b, follow)
        assert upload("/reports", a, report) == receipt
        assert upload(fp, b, follow) == fu
        assert upload(fp, b, {**follow, "note": "Berbeda"}, 409)["code"] == "PAYLOAD_CONFLICT"
        assert media(fu["photo_remote_url"], a).content == photo
        assert call("GET", fp, token=a).json()["items"][0]["followup_id"] == follow["followup_id"]
        assert call("GET", path, token=a).json()["road_condition"] == follow["road_condition"]
        for token, kind in ((a, "report"), (b, "followup")):
            assert [r["kind"] for r in call("GET", "/me/history", token=token).json()["items"]] == [kind]
        events = call("GET", "/me/followup-updates", token=a).json()
        assert [e["server_followup_id"] for e in events["items"]] == [fu["server_followup_id"]]
        assert call("GET", "/me/followup-updates", token=a, params={"cursor": events["next_cursor"]}).json()["items"] == []
        assert call("GET", "/me/followup-updates", token=b).json()["items"] == []
        dp = fp + "/" + fu["server_followup_id"]
        call("DELETE", dp, 403, a)
        call("DELETE", dp, token=b)
        for token in accounts:
            call("POST", "/auth/logout", token=token)
            call("GET", "/reports", 401, token)
