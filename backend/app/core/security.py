from dataclasses import dataclass

from fastapi import HTTPException, status


@dataclass(frozen=True)
class CurrentUser:
    user_id: str
    email: str


def get_current_user() -> CurrentUser:
    """Dependency autentikasi default P0.

    Menolak request secara default hingga implementasi JWT nyata (B5-B) terpasang.
    Test menggunakan `app.dependency_overrides[get_current_user]`.
    """
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail={"code": "AUTH_REQUIRED", "message": "Autentikasi diperlukan."},
    )
