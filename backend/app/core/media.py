from datetime import UTC, datetime, timedelta
import io
import os
import tempfile
import warnings

from PIL import Image
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.models.tables import MediaAssetTable
from app.core.config import settings
from app.core.errors import ApiAppException
from pathlib import Path
import uuid

MAX_MEDIA_BYTES = 2_000_000
ALLOWED_EXTENSIONS = {".jpg", ".jpeg", ".png"}


class MediaStorageError(ValueError):
    pass


def save_private_media(
    base_dir: Path,
    owner_user_id: str,
    raw_bytes: bytes,
    original_filename: str,
) -> tuple[str, int]:
    """Simpan media ke direktori privat terisolasi per user_id (maks 2 MB)."""
    if not raw_bytes or len(raw_bytes) > MAX_MEDIA_BYTES:
        raise MediaStorageError("Ukuran foto harus antara 1 byte dan 2 MB.")

    ext = Path(original_filename).suffix.lower()
    if ext not in ALLOWED_EXTENSIONS:
        raise MediaStorageError("Format foto harus JPG atau PNG.")

    if not owner_user_id or Path(owner_user_id).name != owner_user_id or owner_user_id in (".", ".."):
        raise MediaStorageError("ID pemilik tidak valid.")
    try:
        thumbnail(raw_bytes)
    except (OSError, SyntaxError, ValueError, Image.DecompressionBombError, Image.DecompressionBombWarning) as exc:
        raise MediaStorageError("Data foto tidak valid.") from exc
    name = uuid.uuid4().hex + ext
    FileMedia(base_dir / owner_user_id).put(name, raw_bytes)
    storage_key = f"{owner_user_id}/{name}"
    return storage_key, len(raw_bytes)


def delete_private_media(base_dir: Path, storage_key: str) -> None:
    target = (base_dir / storage_key).resolve()
    root = base_dir.resolve()
    if root in target.parents and target.is_file():
        target.unlink()


def thumbnail(content: bytes):
    with warnings.catch_warnings():
        warnings.simplefilter("error", Image.DecompressionBombWarning)
        with Image.open(io.BytesIO(content), formats=["JPEG", "PNG"]) as image:
            image.verify()
        with Image.open(io.BytesIO(content), formats=["JPEG", "PNG"]) as image:
            image.thumbnail((320, 320))
            out = io.BytesIO()
            image.convert("RGB").save(out, format="JPEG")
            return out.getvalue()


class FileMedia:
    def __init__(self, root: Path):
        self.root = root

    def _path(self, key: str) -> Path:
        if not key or Path(key).name != key or key in (".", ".."):
            raise ValueError("Invalid media key")
        return self.root / key

    def put(self, key: str, content: bytes) -> None:
        target = self._path(key)
        self.root.mkdir(parents=True, exist_ok=True)
        pending = tempfile.NamedTemporaryFile(dir=self.root, delete=False, suffix=".tmp")
        try:
            with pending:
                pending.write(content)
                pending.flush()
                os.fsync(pending.fileno())
            os.replace(pending.name, target)
        finally:
            Path(pending.name).unlink(missing_ok=True)

    def discard(self, key: str) -> None:
        self._path(key).unlink(missing_ok=True)

    def read(self, key: str) -> bytes:
        try:
            return self._path(key).read_bytes()
        except FileNotFoundError as exc:
            raise ApiAppException(404, "MEDIA_NOT_FOUND", "Media tidak ditemukan.") from exc

    def objects(self):
        if self.root.is_dir():
            for entry in self.root.iterdir():
                if entry.is_file():
                    yield entry.name, datetime.fromtimestamp(entry.stat().st_mtime, UTC)



def get_private_media() -> FileMedia:
    return FileMedia(settings.media_dir)

def cleanup_orphan_media(db: Session, storage: FileMedia, now: datetime) -> None:
    cutoff = now - timedelta(hours=24)
    for key, modified_at in storage.objects():
        if modified_at <= cutoff and db.scalar(
            select(MediaAssetTable.media_id).where(MediaAssetTable.storage_key == key).limit(1)
        ) is None:
            storage.discard(key)
