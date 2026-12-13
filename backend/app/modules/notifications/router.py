from __future__ import annotations

from collections.abc import Callable
from datetime import datetime

from fastapi import APIRouter, Depends, status
from sqlalchemy.orm import Session

from app.core.database import get_db
from app.core.security import CurrentUser, get_current_user
from app.modules.auth.security import build_current_user_dependency, ensure_utc, utc_now
from app.modules.notifications.device_service import deactivate_device, register_device
from app.modules.notifications.schemas import (
    DeviceDeactivationResponse,
    DeviceRegistrationRequest,
    DeviceRegistrationResponse,
)


def build_notifications_router(
    *,
    now_fn: Callable[[], datetime] = utc_now,
) -> APIRouter:
    router = APIRouter(prefix="/api/v1", tags=["notifications", "devices"])
    current_user_dep = (
        get_current_user
        if now_fn is utc_now
        else build_current_user_dependency(now_fn=now_fn)
    )

    @router.put(
        "/me/devices",
        response_model=DeviceRegistrationResponse,
        status_code=status.HTTP_200_OK,
    )
    def upsert_my_device(
        payload: DeviceRegistrationRequest,
        user: CurrentUser = Depends(current_user_dep),
        db: Session = Depends(get_db),
    ) -> DeviceRegistrationResponse:
        device = register_device(
            db,
            user_id=user.user_id,
            session_id=getattr(user, "session_id", None),
            payload=payload,
            now=now_fn(),
        )
        return DeviceRegistrationResponse(
            device_id=device.device_id,
            user_id=device.user_id,
            firebase_installation_id=device.firebase_installation_id,
            platform=device.platform,
            is_active=device.is_active,
            last_seen_at=ensure_utc(device.last_seen_at),
            updated_at=ensure_utc(device.updated_at),
        )

    @router.delete(
        "/me/devices/{device_id}",
        response_model=DeviceDeactivationResponse,
        status_code=status.HTTP_200_OK,
    )
    def delete_my_device(
        device_id: str,
        user: CurrentUser = Depends(current_user_dep),
        db: Session = Depends(get_db),
    ) -> DeviceDeactivationResponse:
        device = deactivate_device(
            db,
            user_id=user.user_id,
            device_id=device_id,
            now=now_fn(),
        )
        return DeviceDeactivationResponse(
            device_id=device.device_id,
            is_active=device.is_active,
        )

    return router


router = build_notifications_router()
