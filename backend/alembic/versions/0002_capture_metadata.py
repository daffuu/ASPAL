"""Preserve offline capture time separately from receipt time and retain GPS precision."""
from alembic import op
import sqlalchemy as sa
from sqlalchemy.dialects import mysql

revision = "0002_capture_metadata"
down_revision = "0001_initial_schema"
branch_labels = None
depends_on = None

INDEXES = {
    "reports": ("category", "severity", "road_condition", "created_at"),
    "followups": ("created_at",),
    "media_assets": ("entity_id",),
    "followup_events": ("created_at",),
}


def upgrade():
    for table in ("reports", "followups"):
        op.add_column(table, sa.Column("synced_at", sa.DateTime(), nullable=True))
        op.execute(f"UPDATE {table} SET synced_at = created_at")
        op.alter_column(table, "created_at", type_=mysql.DATETIME(fsp=6), existing_nullable=False)
    op.add_column("followups", sa.Column("request_hash", sa.String(64), nullable=True))
    op.add_column("reports", sa.Column("gps_accuracy", sa.Float(), nullable=True))
    for col in ("latitude", "longitude"):
        op.alter_column("reports", col, type_=mysql.DOUBLE(), existing_nullable=False)
    for table, cols in INDEXES.items():
        for col in cols:
            op.create_index(f"ix_{table}_{col}", table, [col])


def downgrade():
    raise RuntimeError("Restoring the previous schema would discard capture metadata.")
