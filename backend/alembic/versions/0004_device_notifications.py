"""Add user_devices and notification_outbox tables for automatic FCM push."""

from alembic import op
import sqlalchemy as sa
from sqlalchemy import inspect
from sqlalchemy.dialects import mysql

revision = "0004_device_notifications"
down_revision = "0003_synced_at_precision"
branch_labels = None
depends_on = None


def _datetime_col():
    return sa.DateTime(timezone=True).with_variant(mysql.DATETIME(fsp=6), "mysql")


def upgrade() -> None:
    existing_tables = set(inspect(op.get_bind()).get_table_names())

    if "user_devices" not in existing_tables:
        op.create_table(
            "user_devices",
            sa.Column("device_id", sa.String(64), primary_key=True),
            sa.Column(
                "user_id",
                sa.String(64),
                sa.ForeignKey("users.user_id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column(
                "session_id",
                sa.String(64),
                sa.ForeignKey("user_sessions.session_id", ondelete="SET NULL"),
                nullable=True,
            ),
            sa.Column("firebase_installation_id", sa.String(128), nullable=False, unique=True),
            sa.Column("platform", sa.String(20), nullable=False),
            sa.Column("is_active", sa.Boolean(), nullable=False, server_default=sa.true()),
            sa.Column("created_at", _datetime_col(), nullable=False),
            sa.Column("updated_at", _datetime_col(), nullable=False),
            sa.Column("last_seen_at", _datetime_col(), nullable=False),
        )
        op.create_index("ix_user_devices_user_id", "user_devices", ["user_id"])
        op.create_index("ix_user_devices_session_id", "user_devices", ["session_id"])
        op.create_index("ix_user_devices_user_active", "user_devices", ["user_id", "is_active"])

    if "notification_outbox" not in existing_tables:
        op.create_table(
            "notification_outbox",
            sa.Column("outbox_id", sa.String(64), primary_key=True),
            sa.Column(
                "event_id",
                sa.String(64),
                sa.ForeignKey("followup_events.event_id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column(
                "recipient_user_id",
                sa.String(64),
                sa.ForeignKey("users.user_id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column(
                "device_id",
                sa.String(64),
                sa.ForeignKey("user_devices.device_id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("firebase_installation_id", sa.String(128), nullable=False),
            sa.Column(
                "server_report_id",
                sa.String(64),
                sa.ForeignKey("reports.server_report_id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column(
                "server_followup_id",
                sa.String(64),
                sa.ForeignKey("followups.server_followup_id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("road_condition", sa.String(32), nullable=False),
            sa.Column("status", sa.String(20), nullable=False, server_default="PENDING"),
            sa.Column("attempt_count", sa.Integer(), nullable=False, server_default="0"),
            sa.Column("max_attempts", sa.Integer(), nullable=False, server_default="5"),
            sa.Column("next_attempt_at", _datetime_col(), nullable=False),
            sa.Column("locked_by", sa.String(64), nullable=True),
            sa.Column("locked_until", _datetime_col(), nullable=True),
            sa.Column("last_error", sa.Text(), nullable=True),
            sa.Column("fcm_message_id", sa.String(255), nullable=True),
            sa.Column("sent_at", _datetime_col(), nullable=True),
            sa.Column("created_at", _datetime_col(), nullable=False),
            sa.Column("updated_at", _datetime_col(), nullable=False),
            sa.UniqueConstraint(
                "event_id",
                "device_id",
                name="uq_notification_outbox_event_device",
            ),
        )
        op.create_index("ix_notification_outbox_event_id", "notification_outbox", ["event_id"])
        op.create_index(
            "ix_notification_outbox_recipient_user_id",
            "notification_outbox",
            ["recipient_user_id"],
        )
        op.create_index("ix_notification_outbox_device_id", "notification_outbox", ["device_id"])
        op.create_index(
            "ix_notification_outbox_server_followup_id",
            "notification_outbox",
            ["server_followup_id"],
        )
        op.create_index(
            "ix_notification_outbox_due",
            "notification_outbox",
            ["status", "next_attempt_at", "locked_until"],
        )


def downgrade() -> None:
    existing_tables = set(inspect(op.get_bind()).get_table_names())
    if "notification_outbox" in existing_tables:
        op.drop_table("notification_outbox")
    if "user_devices" in existing_tables:
        op.drop_table("user_devices")
