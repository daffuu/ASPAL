from __future__ import annotations

import hashlib
import os
import secrets
import uuid
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

import jwt
from argon2 import PasswordHasher, Type
from argon2.exceptions import InvalidHashError, VerificationError, VerifyMismatchError
from fastapi import Depends, HTTPException, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy.orm import Session

from app.core.config import settings
from app.core.database import get_db
from app.core.security import CurrentUser
from app.models.tables import UserSessionTable, UserTable

ACCESS_TOKEN_EXPIRE_MINUTES = 15
REFRESH_TOKEN_EXPIRE_DAYS = 30
JWT_ALGORITHM = "HS256"
_DEV_FALLBACK_JWT_SECRET = "aspal-dev-only-jwt-secret-change-in-production-32bytes!"

_password_hasher = PasswordHasher(type=Type.ID)
_bearer_scheme = HTTPBearer(auto_error=False)


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def ensure_utc(dt: datetime) -> datetime:
    if dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def get_jwt_secret() -> str:
    env_secret = os.getenv("ASPAL_JWT_SECRET")
    if env_secret and len(env_secret) >= 32:
        return env_secret
    if settings.app_env.lower() == "production":
        raise RuntimeError(
            "ASPAL_JWT_SECRET wajib disetel (minimal 32 karakter) pada environment production."
        )
    return env_secret or _DEV_FALLBACK_JWT_SECRET


def hash_password(plain_password: str) -> str:
    """Hash password menggunakan Argon2id (NFR-08 & Keputusan Teknis ASPAL)."""
    return _password_hasher.hash(plain_password)


def verify_password(plain_password: str, password_hash: str) -> bool:
    """Verifikasi password terhadap hash Argon2id."""
    try:
        return _password_hasher.verify(password_hash, plain_password)
    except (VerifyMismatchError, InvalidHashError, VerificationError):
        return False


def generate_refresh_token() -> str:
    """Menghasilkan refresh token acak kriptografis."""
    return secrets.token_urlsafe(48)


def hash_refresh_token(raw_refresh_token: str) -> str:
    """Simpan refresh token di database sebagai hash SHA-256 (bukan plaintext)."""
    return hashlib.sha256(raw_refresh_token.encode("utf-8")).hexdigest()


def create_access_token(
    *,
    user_id: str,
    email: str,
    session_id: str,
    now: datetime | None = None,
    expires_delta: timedelta | None = None,
) -> tuple[str, datetime]:
    """Membuat JWT access token dengan masa berlaku default 15 menit."""
    issued_at = ensure_utc(now or utc_now())
    expires_at = issued_at + (expires_delta or timedelta(minutes=ACCESS_TOKEN_EXPIRE_MINUTES))
    payload = {
        "sub": user_id,
        "sid": session_id,
        "email": email,
        "type": "access",
        "jti": str(uuid.uuid4()),
        "iat": int(issued_at.timestamp()),
        "exp": int(expires_at.timestamp()),
    }
    token = jwt.encode(payload, get_jwt_secret(), algorithm=JWT_ALGORITHM)
    return token, expires_at


def decode_access_token(
    token: str,
    *,
    now: datetime | None = None,
) -> dict[str, object]:
    """Decode dan verifikasi signature serta expiry JWT access token."""
    try:
        payload = jwt.decode(
            token,
            get_jwt_secret(),
            algorithms=[JWT_ALGORITHM],
            options={"verify_exp": False, "verify_iat": False},
        )
    except jwt.PyJWTError as exc:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail={"code": "INVALID_TOKEN", "message": "Token autentikasi tidak valid."},
        ) from exc

    if payload.get("type") != "access" or not payload.get("sub") or not payload.get("sid"):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail={"code": "INVALID_TOKEN", "message": "Format token autentikasi tidak valid."},
        )

    exp = payload.get("exp")
    iat = payload.get("iat")
    current_ts = int(ensure_utc(now or utc_now()).timestamp())
    if not isinstance(iat, int) or iat > current_ts + 60:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail={"code": "INVALID_TOKEN", "message": "Token autentikasi belum berlaku."},
        )
    if not isinstance(exp, int) or current_ts >= exp:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail={"code": "TOKEN_EXPIRED", "message": "Access token telah kedaluwarsa."},
        )
    return payload


@dataclass(frozen=True)
class AuthenticatedUser(CurrentUser):
    session_id: str


def build_current_user_dependency(
    *,
    now_fn: Callable[[], datetime] = utc_now,
):
    """Factory dependency autentikasi JWT nyata dengan pengecekan sesi aktif di DB."""

    def _get_current_user(
        credentials: HTTPAuthorizationCredentials | None = Depends(_bearer_scheme),
        db: Session = Depends(get_db),
    ) -> AuthenticatedUser:
        if credentials is None or credentials.scheme.lower() != "bearer" or not credentials.credentials:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={"code": "AUTH_REQUIRED", "message": "Autentikasi diperlukan."},
            )

        current_time = ensure_utc(now_fn())
        payload = decode_access_token(credentials.credentials, now=current_time)
        user_id = str(payload["sub"])
        session_id = str(payload["sid"])

        session = (
            db.query(UserSessionTable)
            .filter(
                UserSessionTable.session_id == session_id,
                UserSessionTable.user_id == user_id,
            )
            .first()
        )
        if (
            session is None
            or session.revoked_at is not None
            or ensure_utc(session.expires_at) <= current_time
        ):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={"code": "SESSION_REVOKED", "message": "Sesi tidak aktif atau telah dicabut."},
            )

        user = db.query(UserTable).filter(UserTable.user_id == user_id).first()
        if user is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={"code": "INVALID_TOKEN", "message": "Akun pengguna tidak ditemukan."},
            )

        return AuthenticatedUser(
            user_id=user.user_id,
            email=user.email,
            session_id=session.session_id,
        )

    return _get_current_user


get_current_user_jwt = build_current_user_dependency()
