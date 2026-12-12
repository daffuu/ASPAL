"""Run with python -m app.core.cleanup_media against the API database and volume."""
from datetime import UTC, datetime

from app.core.database import SessionLocal
from app.core.media import get_private_media, cleanup_orphan_media


def main():
    with SessionLocal() as db:
        cleanup_orphan_media(db, get_private_media(), datetime.now(UTC))


if __name__ == "__main__":
    main()
