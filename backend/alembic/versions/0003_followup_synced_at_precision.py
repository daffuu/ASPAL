"""Increase synced_at precision to microseconds and index followups.synced_at."""
from alembic import op
from sqlalchemy import inspect
from sqlalchemy.dialects import mysql

revision = "0003_synced_at_precision"
down_revision = "0002_capture_metadata"
branch_labels = None
depends_on = None


def upgrade():
    for table in ("reports", "followups"):
        op.alter_column(
            table,
            "synced_at",
            type_=mysql.DATETIME(fsp=6),
            existing_nullable=True,
        )
    existing = {idx["name"] for idx in inspect(op.get_bind()).get_indexes("followups")}
    if "ix_followups_synced_at" not in existing:
        op.create_index("ix_followups_synced_at", "followups", ["synced_at"])


def downgrade():
    existing = {idx["name"] for idx in inspect(op.get_bind()).get_indexes("followups")}
    if "ix_followups_synced_at" in existing:
        op.drop_index("ix_followups_synced_at", table_name="followups")
    for table in ("reports", "followups"):
        op.alter_column(
            table,
            "synced_at",
            type_=mysql.DATETIME(),
            existing_nullable=True,
        )
