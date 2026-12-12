from __future__ import annotations

from collections.abc import Callable
from datetime import datetime

from fastapi import APIRouter, Depends, status
from sqlalchemy.orm import Session

from app.core.database import get_db
from app.core.errors import register_exception_handlers as register_auth_exception_handlers
from app.modules.auth.schemas import (
    AuthTokensResponse,
    LoginRequest,
    RefreshTokenRequest,
    RegisterRequest,
    StatusMessageResponse,
    UpdatePasswordRequest,
    UpdateProfileRequest,
    UserProfileResponse,
)
from app.modules.auth.security import (
    AuthenticatedUser,
    build_current_user_dependency,
    utc_now,
    get_current_user_jwt,
)
from app.modules.auth.service import AuthService


def build_auth_router(
    *,
    now_fn: Callable[[], datetime] = utc_now,
) -> APIRouter:
    """Membuat router autentikasi ASPAL sesuai kontrak OpenAPI v1 (P0)."""
    router = APIRouter(prefix="/auth", tags=["auth"])
    service = AuthService(now_fn=now_fn)
    current_user_dep = get_current_user_jwt if now_fn is utc_now else build_current_user_dependency(now_fn=now_fn)

    @router.post(
        "/register",
        response_model=AuthTokensResponse,
        status_code=status.HTTP_201_CREATED,
    )
    def register(
        payload: RegisterRequest,
        db: Session = Depends(get_db),
    ) -> AuthTokensResponse:
        return service.register(db, payload)

    @router.post(
        "/login",
        response_model=AuthTokensResponse,
        status_code=status.HTTP_200_OK,
    )
    def login(
        payload: LoginRequest,
        db: Session = Depends(get_db),
    ) -> AuthTokensResponse:
        return service.login(db, payload)

    @router.post(
        "/refresh",
        response_model=AuthTokensResponse,
        status_code=status.HTTP_200_OK,
    )
    def refresh(
        payload: RefreshTokenRequest,
        db: Session = Depends(get_db),
    ) -> AuthTokensResponse:
        return service.refresh(db, payload)

    @router.post(
        "/logout",
        response_model=StatusMessageResponse,
        status_code=status.HTTP_200_OK,
    )
    def logout(
        current_user: AuthenticatedUser = Depends(current_user_dep),
        db: Session = Depends(get_db),
    ) -> StatusMessageResponse:
        service.logout(
            db,
            user_id=current_user.user_id,
            session_id=current_user.session_id,
        )
        return StatusMessageResponse(message="Logout berhasil.")

    @router.get(
        "/me",
        response_model=UserProfileResponse,
        status_code=status.HTTP_200_OK,
    )
    def get_me(
        current_user: AuthenticatedUser = Depends(current_user_dep),
        db: Session = Depends(get_db),
    ) -> UserProfileResponse:
        return service.get_profile(db, user_id=current_user.user_id)

    @router.patch(
        "/me",
        response_model=UserProfileResponse,
        status_code=status.HTTP_200_OK,
    )
    def patch_me(
        payload: UpdateProfileRequest,
        current_user: AuthenticatedUser = Depends(current_user_dep),
        db: Session = Depends(get_db),
    ) -> UserProfileResponse:
        return service.update_profile(
            db,
            user_id=current_user.user_id,
            payload=payload,
        )

    @router.patch(
        "/password",
        response_model=StatusMessageResponse,
        status_code=status.HTTP_200_OK,
    )
    def patch_password(
        payload: UpdatePasswordRequest,
        current_user: AuthenticatedUser = Depends(current_user_dep),
        db: Session = Depends(get_db),
    ) -> StatusMessageResponse:
        service.update_password(
            db,
            user_id=current_user.user_id,
            current_session_id=current_user.session_id,
            payload=payload,
        )
        return StatusMessageResponse(message="Kata sandi berhasil diperbarui.")

    return router


router = build_auth_router()
