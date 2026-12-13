import os
import secrets

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from app.core.database import Base, get_db
from app.main import create_app
from app.models import tables  # noqa: F401


@pytest.fixture(autouse=True)
def test_jwt_secret(monkeypatch):
    if not os.environ.get("ASPAL_JWT_SECRET"):
        monkeypatch.setenv("ASPAL_JWT_SECRET", secrets.token_hex(32))


@pytest.fixture()
def db_session():
    url = os.getenv("ASPAL_TEST_DATABASE_URL", "sqlite+pysqlite:///:memory:")
    kwargs = {"connect_args": {"check_same_thread": False}} if url.startswith("sqlite") else {}
    engine = create_engine(url, future=True, **kwargs)
    assert engine.dialect.name == "sqlite" or engine.url.database.startswith("aspal_test_")
    Base.metadata.create_all(bind=engine)
    connection = engine.connect()
    transaction = connection.begin()
    session = sessionmaker(bind=connection, join_transaction_mode="create_savepoint")()
    try:
        yield session
    finally:
        session.close()
        transaction.rollback()
        connection.close()
        engine.dispose()


@pytest.fixture()
def client(db_session):
    app = create_app()

    def _override_db():
        yield db_session

    app.dependency_overrides[get_db] = _override_db
    try:
        yield TestClient(app)
    finally:
        app.dependency_overrides.clear()
