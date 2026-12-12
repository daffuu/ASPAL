from pathlib import Path
import uuid

MAX_MEDIA_BYTES = 2 * 1024 * 1024
ALLOWED_EXTENSIONS = {".jpg", ".jpeg", ".png", ".webp"}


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
        raise MediaStorageError("Format foto harus JPG, PNG, atau WEBP.")

    safe_user_dir = base_dir / owner_user_id
    safe_user_dir.mkdir(parents=True, exist_ok=True)
    storage_key = f"{owner_user_id}/{uuid.uuid4().hex}{ext}"
    target = base_dir / storage_key
    target.write_bytes(raw_bytes)
    return storage_key, len(raw_bytes)


def delete_private_media(base_dir: Path, storage_key: str) -> None:
    target = (base_dir / storage_key).resolve()
    root = base_dir.resolve()
    if root in target.parents and target.is_file():
        target.unlink()
