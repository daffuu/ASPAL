from __future__ import annotations

import uuid
from collections.abc import Callable
from datetime import datetime, timedelta

from fastapi import HTTPException, status
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.models.tables import UserSessionTable, UserTable
from app.modules.notifications.device_service import (
    deactivate_devices_for_session,
    deactivate_other_session_devices,
)
from app.modules.auth.schemas import (
    AuthTokensResponse,
    LoginRequest,
    RefreshTokenRequest,
    RegisterRequest,
    UpdatePasswordRequest,
    UpdateProfileRequest,
    UserProfileResponse,
)
from app.modules.auth.security import (
    REFRESH_TOKEN_EXPIRE_DAYS,
    create_access_token,
    ensure_utc,
    generate_refresh_token,
    hash_password,
    hash_refresh_token,
    utc_now,
    verify_password,
)


class AuthService:
    """Service bisnis autentikasi dan manajemen akun ASPAL (B5-B)."""

    def __init__(self, *, now_fn: Callable[[], datetime] = utc_now) -> None:
        self._now_fn = now_fn

    def _now(self) -> datetime:
        return ensure_utc(self._now_fn()).replace(microsecond=0)

    @staticmethod
    def _to_user_profile(user: UserTable) -> UserProfileResponse:
        return UserProfileResponse(
            user_id=user.user_id,
            display_name=user.display_name,
            email=user.email,
            created_at=ensure_utc(user.created_at),
            updated_at=ensure_utc(user.updated_at),
        )

    def _create_session_tokens(
        self,
        db: Session,
        user: UserTable,
        now: datetime,
    ) -> AuthTokensResponse:
        session_id = f"ses-{uuid.uuid4()}"
        raw_refresh_token = generate_refresh_token()
        offline_expires_at = now + timedelta(days=REFRESH_TOKEN_EXPIRE_DAYS)

        session_row = UserSessionTable(
            session_id=session_id,
            user_id=user.user_id,
            refresh_token_hash=hash_refresh_token(raw_refresh_token),
            expires_at=offline_expires_at,
            revoked_at=None,
            created_at=now,
        )
        db.add(session_row)
        db.commit()

        access_token, token_expires_at = create_access_token(
            user_id=user.user_id,
            email=user.email,
            session_id=session_id,
            now=now,
        )

        return AuthTokensResponse(
            user=self._to_user_profile(user),
            access_token=access_token,
            refresh_token=raw_refresh_token,
            token_expires_at=token_expires_at,
            offline_session_expires_at=offline_expires_at,
        )

    def register(self, db: Session, payload: RegisterRequest) -> AuthTokensResponse:
        now = self._now()
        existing = db.query(UserTable).filter(UserTable.email == payload.email).first()
        if existing is not None:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail={"code": "DUPLICATE_EMAIL", "message": "Email sudah terdaftar."},
            )

        user = UserTable(
            user_id=f"usr-{uuid.uuid4()}",
            display_name=payload.display_name,
            email=payload.email,
            password_hash=hash_password(payload.password),
            created_at=now,
            updated_at=now,
        )
        db.add(user)
        try:
            db.flush()
        except IntegrityError as exc:
            db.rollback()
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail={"code": "DUPLICATE_EMAIL", "message": "Email sudah terdaftar."},
            ) from exc

        return self._create_session_tokens(db, user, now)

    def login(self, db: Session, payload: LoginRequest) -> AuthTokensResponse:
        now = self._now()
        user = db.query(UserTable).filter(UserTable.email == payload.email).first()
        if user is None or not verify_password(payload.password, user.password_hash):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={
                    "code": "INVALID_CREDENTIALS",
                    "message": "Email atau kata sandi tidak sesuai.",
                },
            )

        return self._create_session_tokens(db, user, now)

    def refresh(self, db: Session, payload: RefreshTokenRequest) -> AuthTokensResponse:
        now = self._now()
        token_hash = hash_refresh_token(payload.refresh_token)
        session_row = (
            db.query(UserSessionTable)
            .filter(UserSessionTable.refresh_token_hash == token_hash)
            .first()
        )
        if session_row is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={
                    "code": "INVALID_TOKEN",
                    "message": "Refresh token tidak valid atau sudah digunakan.",
                },
            )

        session_expires_at = ensure_utc(session_row.expires_at)
        if session_row.revoked_at is not None or session_expires_at <= now:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={
                    "code": "SESSION_EXPIRED",
                    "message": "Sesi telah berakhir atau dicabut. Silakan masuk kembali.",
                },
            )

        user = db.query(UserTable).filter(UserTable.user_id == session_row.user_id).first()
        if user is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={"code": "INVALID_TOKEN", "message": "Akun pengguna tidak ditemukan."},
            )

        # Rotasi refresh token; batas absolut 30 hari sejak login awal tidak diperpanjang.
        new_raw_refresh = generate_refresh_token()
        new_refresh_hash = hash_refresh_token(new_raw_refresh)
        updated = (
            db.query(UserSessionTable)
            .filter(
                UserSessionTable.session_id == session_row.session_id,
                UserSessionTable.refresh_token_hash == token_hash,
                UserSessionTable.revoked_at.is_(None),
            )
            .update(
                {UserSessionTable.refresh_token_hash: new_refresh_hash},
                synchronize_session=False,
            )
        )
        if updated != 1:
            db.rollback()
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail={
                    "code": "INVALID_TOKEN",
                    "message": "Refresh token sudah digunakan oleh permintaan lain.",
                },
            )
        db.commit()

        access_token, token_expires_at = create_access_token(
            user_id=user.user_id,
            email=user.email,
            session_id=session_row.session_id,
            now=now,
        )

        return AuthTokensResponse(
            user=self._to_user_profile(user),
            access_token=access_token,
            refresh_token=new_raw_refresh,
            token_expires_at=token_expires_at,
            offline_session_expires_at=session_expires_at,
        )

    def logout(self, db: Session, *, user_id: str, session_id: str) -> None:
        now = self._now()
        session_row = (
            db.query(UserSessionTable)
            .filter(
                UserSessionTable.session_id == session_id,
                UserSessionTable.user_id == user_id,
            )
            .first()
        )
        changed = False
        if session_row is not None and session_row.revoked_at is None:
            session_row.revoked_at = now
            changed = True
        if deactivate_devices_for_session(db, user_id=user_id, session_id=session_id, now=now) > 0:
            changed = True
        if changed:
            db.commit()

    def get_profile(self, db: Session, *, user_id: str) -> UserProfileResponse:
        user = db.query(UserTable).filter(UserTable.user_id == user_id).first()
        if user is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail={"code": "USER_NOT_FOUND", "message": "Pengguna tidak ditemukan."},
            )
        return self._to_user_profile(user)

    def update_profile(
        self,
        db: Session,
        *,
        user_id: str,
        payload: UpdateProfileRequest,
    ) -> UserProfileResponse:
        now = self._now()
        user = db.query(UserTable).filter(UserTable.user_id == user_id).first()
        if user is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail={"code": "USER_NOT_FOUND", "message": "Pengguna tidak ditemukan."},
            )
        user.display_name = payload.display_name
        user.updated_at = now
        db.commit()
        db.refresh(user)
        return self._to_user_profile(user)

    def update_password(
        self,
        db: Session,
        *,
        user_id: str,
        current_session_id: str,
        payload: UpdatePasswordRequest,
    ) -> None:
        now = self._now()
        user = db.query(UserTable).filter(UserTable.user_id == user_id).first()
        if user is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail={"code": "USER_NOT_FOUND", "message": "Pengguna tidak ditemukan."},
            )

        if not verify_password(payload.current_password, user.password_hash):
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail={
                    "code": "INVALID_CURRENT_PASSWORD",
                    "message": "Kata sandi lama tidak sesuai.",
                },
            )

        user.password_hash = hash_password(payload.new_password)
        user.updated_at = now

        # Cabut sesi perangkat lain milik akun ini demi keamanan setelah ubah kata sandi.
        (
            db.query(UserSessionTable)
            .filter(
                UserSessionTable.user_id == user_id,
                UserSessionTable.session_id != current_session_id,
                UserSessionTable.revoked_at.is_(None),
            )
            .update({UserSessionTable.revoked_at: now}, synchronize_session=False)
        )
        deactivate_other_session_devices(
            db,
            user_id=user_id,
            keep_session_id=current_session_id,
            now=now,
        )
        db.commit()
