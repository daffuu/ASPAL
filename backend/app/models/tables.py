from datetime import datetime, timezone

from sqlalchemy.dialects.mysql import DATETIME, DOUBLE
from sqlalchemy import BigInteger, DateTime, Float, ForeignKey, String, Text, UniqueConstraint
from sqlalchemy.orm import Mapped, mapped_column

from app.core.database import Base


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


class UserTable(Base):
    __tablename__ = "users"

    user_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    display_name: Mapped[str] = mapped_column(String(120), nullable=False)
    email: Mapped[str] = mapped_column(String(255), nullable=False, unique=True)
    password_hash: Mapped[str] = mapped_column(String(255), nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now)


class UserSessionTable(Base):
    __tablename__ = "user_sessions"

    session_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.user_id", ondelete="CASCADE"))
    refresh_token_hash: Mapped[str] = mapped_column(String(255), nullable=False, unique=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=False)
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now)


class ReportTable(Base):
    __tablename__ = "reports"
    __table_args__ = (UniqueConstraint("user_id", "client_report_id", name="uq_reports_user_client"),)

    server_report_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    client_report_id: Mapped[str] = mapped_column(String(64), nullable=False)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.user_id", ondelete="CASCADE"))
    category: Mapped[str] = mapped_column(String(40), nullable=False, index=True)
    severity: Mapped[str] = mapped_column(String(40), nullable=False, index=True)
    description: Mapped[str | None] = mapped_column(Text, nullable=True)
    latitude: Mapped[float] = mapped_column(Float().with_variant(DOUBLE(), "mysql"), nullable=False)
    longitude: Mapped[float] = mapped_column(Float().with_variant(DOUBLE(), "mysql"), nullable=False)
    gps_accuracy: Mapped[float | None] = mapped_column(Float)
    gps_source: Mapped[str] = mapped_column(String(20), nullable=False)
    road_condition: Mapped[str] = mapped_column(String(32), default="MASIH_RUSAK", index=True)
    synced_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True).with_variant(DATETIME(fsp=6), "mysql"))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True).with_variant(DATETIME(fsp=6), "mysql"), default=utc_now, index=True)


class FollowupTable(Base):
    __tablename__ = "followups"
    __table_args__ = (UniqueConstraint("user_id", "client_followup_id", name="uq_followups_user_client"),)

    server_followup_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    client_followup_id: Mapped[str] = mapped_column(String(64), nullable=False)
    server_report_id: Mapped[str] = mapped_column(
        ForeignKey("reports.server_report_id", ondelete="CASCADE")
    )
    user_id: Mapped[str] = mapped_column(ForeignKey("users.user_id", ondelete="CASCADE"))
    road_condition: Mapped[str] = mapped_column(String(32), nullable=False)
    request_hash: Mapped[str | None] = mapped_column(String(64))
    note: Mapped[str | None] = mapped_column(Text, nullable=True)
    synced_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True).with_variant(DATETIME(fsp=6), "mysql"), index=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True).with_variant(DATETIME(fsp=6), "mysql"), default=utc_now, index=True)


class MediaAssetTable(Base):
    __tablename__ = "media_assets"

    media_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    owner_user_id: Mapped[str] = mapped_column(ForeignKey("users.user_id", ondelete="CASCADE"))
    entity_type: Mapped[str] = mapped_column(String(20), nullable=False)
    entity_id: Mapped[str] = mapped_column(String(64), nullable=False, index=True)
    storage_key: Mapped[str] = mapped_column(String(255), nullable=False)
    size_bytes: Mapped[int] = mapped_column(BigInteger, nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now)


class FollowupEventTable(Base):
    __tablename__ = "followup_events"

    event_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    report_owner_user_id: Mapped[str] = mapped_column(ForeignKey("users.user_id", ondelete="CASCADE"))
    actor_user_id: Mapped[str] = mapped_column(ForeignKey("users.user_id", ondelete="CASCADE"))
    server_report_id: Mapped[str] = mapped_column(
        ForeignKey("reports.server_report_id", ondelete="CASCADE")
    )
    server_followup_id: Mapped[str] = mapped_column(
        ForeignKey("followups.server_followup_id", ondelete="CASCADE")
    )
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utc_now, index=True)
