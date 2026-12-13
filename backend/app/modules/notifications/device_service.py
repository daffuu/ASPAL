from __future__ import annotations

from datetime import datetime

from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.core.errors import ApiAppException
from app.models.tables import NotificationOutboxTable, UserDeviceTable
from app.modules.auth.security import ensure_utc, utc_now
from app.modules.notifications.schemas import DeviceRegistrationRequest


def fail_pending_outbox_for_device(
    db: Session,
    *,
    device_id: str,
    reason: str,
    now: datetime,
    recipient_user_id: str | None = None,
) -> int:
    """Marks pending outbox entries for a deactivated or reassigned device as FAILED."""
    q = select(NotificationOutboxTable).where(
        NotificationOutboxTable.device_id == device_id,
        NotificationOutboxTable.status == "PENDING",
    )
    if recipient_user_id is not None:
        q = q.where(NotificationOutboxTable.recipient_user_id == recipient_user_id)
    rows = db.scalars(q).all()
    for row in rows:
        row.status = "FAILED"
        row.last_error = reason
        row.locked_by = None
        row.locked_until = None
        row.updated_at = now
    return len(rows)


def _deactivate_device_rows(
    db: Session,
    devices: list[UserDeviceTable],
    *,
    reason: str,
    now: datetime,
) -> int:
    count = 0
    for device in devices:
        if device.is_active:
            device.is_active = False
            count += 1
        device.session_id = None
        device.updated_at = now
        fail_pending_outbox_for_device(
            db,
            device_id=device.device_id,
            recipient_user_id=device.user_id,
            reason=reason,
            now=now,
        )
    return count


def register_device(
    db: Session,
    *,
    user_id: str,
    session_id: str | None,
    payload: DeviceRegistrationRequest,
    now: datetime | None = None,
) -> UserDeviceTable:
    """Registers or updates an active device binding for the authenticated user."""
    current_time = ensure_utc(now or utc_now())
    max_retries = 2

    for attempt in range(max_retries + 1):
        try:
            device = db.get(UserDeviceTable, payload.device_id)
            if (
                device is not None
                and device.user_id != user_id
                and device.is_active
                and device.firebase_installation_id != payload.firebase_installation_id
            ):
                raise ApiAppException(
                    403,
                    "FORBIDDEN",
                    "Tidak diizinkan mengambil alih perangkat aktif milik pengguna lain.",
                )

            # Enforce 1 active installation -> 1 account even if a previous device_id row held this FID.
            conflicting = db.scalars(
                select(UserDeviceTable).where(
                    UserDeviceTable.firebase_installation_id == payload.firebase_installation_id,
                    UserDeviceTable.device_id != payload.device_id,
                )
            ).all()
            for other in conflicting:
                fail_pending_outbox_for_device(
                    db,
                    device_id=other.device_id,
                    recipient_user_id=other.user_id,
                    reason="INSTALLATION_REBOUND",
                    now=current_time,
                )
                db.delete(other)
            if conflicting:
                db.flush()

            if device is not None:
                if device.user_id != user_id:
                    fail_pending_outbox_for_device(
                        db,
                        device_id=device.device_id,
                        recipient_user_id=device.user_id,
                        reason="DEVICE_ACCOUNT_SWITCHED",
                        now=current_time,
                    )
                device.user_id = user_id
                device.session_id = session_id
                device.firebase_installation_id = payload.firebase_installation_id
                device.platform = payload.platform
                device.is_active = True
                device.last_seen_at = current_time
                device.updated_at = current_time
            else:
                device = UserDeviceTable(
                    device_id=payload.device_id,
                    user_id=user_id,
                    session_id=session_id,
                    firebase_installation_id=payload.firebase_installation_id,
                    platform=payload.platform,
                    is_active=True,
                    created_at=current_time,
                    updated_at=current_time,
                    last_seen_at=current_time,
                )
                db.add(device)

            db.commit()
            db.refresh(device)
            return device
        except IntegrityError:
            db.rollback()
            if attempt >= max_retries:
                raise
    raise AssertionError("Unreachable")


def deactivate_device(
    db: Session,
    *,
    user_id: str,
    device_id: str,
    now: datetime | None = None,
) -> UserDeviceTable:
    """Deactivates a registered device owned by the authenticated user."""
    current_time = ensure_utc(now or utc_now())
    device = db.get(UserDeviceTable, device_id)
    if device is None:
        raise ApiAppException(404, "DEVICE_NOT_FOUND", "Perangkat tidak ditemukan.")
    if device.user_id != user_id:
        raise ApiAppException(
            403,
            "FORBIDDEN",
            "Tidak diizinkan menonaktifkan perangkat milik pengguna lain.",
        )

    _deactivate_device_rows(db, [device], reason="DEVICE_DEACTIVATED", now=current_time)
    db.commit()
    db.refresh(device)
    return device


def deactivate_devices_for_session(
    db: Session,
    *,
    user_id: str,
    session_id: str,
    now: datetime | None = None,
) -> int:
    """Deactivates devices bound to a logged-out session (caller commits)."""
    current_time = ensure_utc(now or utc_now())
    devices = db.scalars(
        select(UserDeviceTable).where(
            UserDeviceTable.user_id == user_id,
            UserDeviceTable.session_id == session_id,
            UserDeviceTable.is_active.is_(True),
        )
    ).all()
    return _deactivate_device_rows(db, list(devices), reason="SESSION_LOGGED_OUT", now=current_time)


def deactivate_other_session_devices(
    db: Session,
    *,
    user_id: str,
    keep_session_id: str,
    now: datetime | None = None,
) -> int:
    """Deactivates devices tied to revoked sessions after password change (caller commits)."""
    current_time = ensure_utc(now or utc_now())
    devices = db.scalars(
        select(UserDeviceTable).where(
            UserDeviceTable.user_id == user_id,
            UserDeviceTable.is_active.is_(True),
            (UserDeviceTable.session_id.is_(None))
            | (UserDeviceTable.session_id != keep_session_id),
        )
    ).all()
    return _deactivate_device_rows(db, list(devices), reason="SESSION_REVOKED", now=current_time)
