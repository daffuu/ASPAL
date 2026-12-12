import io

from PIL import Image
import pytest

from app.core.errors import ApiAppException
from app.core.media import MAX_MEDIA_BYTES, MediaStorageError, delete_private_media, save_private_media


def test_save_and_delete_private_media(tmp_path):
    image = io.BytesIO()
    Image.new("RGB", (1, 1)).save(image, format="JPEG")
    key, size = save_private_media(tmp_path, "usr-001", image.getvalue(), "foto.jpg")
    assert key.startswith("usr-001/")
    assert size == len(image.getvalue())
    assert (tmp_path / key).is_file()

    delete_private_media(tmp_path, key)
    assert not (tmp_path / key).exists()


def test_save_private_media_rejects_oversize_and_invalid_ext(tmp_path):
    with pytest.raises(MediaStorageError):
        save_private_media(tmp_path, "usr-001", b"x" * (MAX_MEDIA_BYTES + 1), "foto.jpg")

    with pytest.raises(MediaStorageError):
        save_private_media(tmp_path, "usr-001", b"123", "script.exe")


def test_api_app_exception_attributes():
    exc = ApiAppException(409, "DUPLICATE_CONFLICT", "Konflik UUID")
    assert exc.status_code == 409
    assert exc.code == "DUPLICATE_CONFLICT"
