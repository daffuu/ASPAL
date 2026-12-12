from app.core.security import CurrentUser
from app.models.tables import ReportTable, UserTable


def test_health_endpoint(client):
    resp = client.get("/api/v1/health")
    assert resp.status_code == 200
    assert resp.json()["status"] == "ok"


def test_get_current_user_rejects_by_default(client):
    resp = client.get("/api/v1/auth/me")
    assert resp.status_code == 401
    assert resp.json()["code"] == "AUTH_REQUIRED"


def test_seed_user_and_report_schema(db_session):
    user = UserTable(
        user_id="usr-001",
        display_name="Hasyfi",
        email="hasyfi@aspal.id",
        password_hash="not-a-real-hash",
    )
    db_session.add(user)
    db_session.flush()

    report = ReportTable(
        server_report_id="srv-001",
        client_report_id="11111111-1111-4111-8111-111111111111",
        user_id=user.user_id,
        category="Lubang",
        severity="Parah",
        latitude=-0.9471,
        longitude=100.3543,
        gps_source="camera",
    )
    db_session.add(report)
    db_session.commit()

    assert db_session.query(ReportTable).count() == 1
    assert CurrentUser(user_id=user.user_id, email=user.email).user_id == "usr-001"
