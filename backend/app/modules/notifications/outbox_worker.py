from __future__ import annotations

import logging
import os
import signal
import time
from collections.abc import Callable
from datetime import datetime, timedelta
from uuid import uuid4

from sqlalchemy import select
from sqlalchemy.orm import Session, sessionmaker

from app.core.config import settings
from app.core.database import SessionLocal
from app.models.tables import NotificationOutboxTable, UserDeviceTable, UserSessionTable
from app.modules.auth.security import ensure_utc, utc_now
from app.modules.notifications.fcm_service import FcmPushService

logger = logging.getLogger(__name__)


def _is_device_session_expired(
    db: Session,
    device: UserDeviceTable,
    current_time: datetime,
) -> bool:
    """Returns True when a device's bound session is missing, revoked, or expired."""
    if device.session_id is None:
        return False
    session_row = db.get(UserSessionTable, device.session_id)
    return (
        session_row is None
        or session_row.user_id != device.user_id
        or session_row.revoked_at is not None
        or ensure_utc(session_row.expires_at) <= current_time
    )


def enqueue_followup_notifications(
    db: Session,
    *,
    event_id: str,
    recipient_user_id: str,
    server_report_id: str,
    server_followup_id: str,
    road_condition: str,
    now: datetime,
    max_attempts: int | None = None,
) -> int:
    """Enqueues per-device outbox items inside the caller's active transaction."""
    if not settings.fcm_enabled:
        return 0

    current_time = ensure_utc(now)
    attempts = max_attempts or settings.fcm_outbox_max_attempts
    active_devices = db.scalars(
        select(UserDeviceTable).where(
            UserDeviceTable.user_id == recipient_user_id,
            UserDeviceTable.is_active.is_(True),
        )
    ).all()
    if not active_devices:
        return 0

    existing_device_ids = set(
        db.scalars(
            select(NotificationOutboxTable.device_id).where(
                NotificationOutboxTable.event_id == event_id
            )
        ).all()
    )

    inserted = 0
    for device in active_devices:
        if _is_device_session_expired(db, device, current_time):
            device.is_active = False
            device.session_id = None
            device.updated_at = current_time
            continue
        if device.device_id in existing_device_ids:
            continue
        db.add(
            NotificationOutboxTable(
                outbox_id=str(uuid4()),
                event_id=event_id,
                recipient_user_id=recipient_user_id,
                device_id=device.device_id,
                firebase_installation_id=device.firebase_installation_id,
                server_report_id=server_report_id,
                server_followup_id=server_followup_id,
                road_condition=road_condition,
                status="PENDING",
                attempt_count=0,
                max_attempts=attempts,
                next_attempt_at=current_time,
                created_at=current_time,
                updated_at=current_time,
            )
        )
        inserted += 1
    return inserted


def _claim_due_rows(
    db: Session,
    *,
    worker_id: str,
    batch_size: int,
    lease_seconds: int,
    now: datetime,
) -> list[NotificationOutboxTable]:
    due_filter = (
        (
            (NotificationOutboxTable.status == "PENDING")
            & (NotificationOutboxTable.next_attempt_at <= now)
            & (
                NotificationOutboxTable.locked_until.is_(None)
                | (NotificationOutboxTable.locked_until <= now)
            )
        )
        | (
            (NotificationOutboxTable.status == "PROCESSING")
            & (NotificationOutboxTable.locked_until <= now)
        )
    )
    query = (
        select(NotificationOutboxTable)
        .where(
            due_filter,
            NotificationOutboxTable.attempt_count < NotificationOutboxTable.max_attempts,
        )
        .order_by(NotificationOutboxTable.created_at.asc(), NotificationOutboxTable.outbox_id.asc())
        .limit(batch_size)
    )
    if db.bind is not None and db.bind.dialect.name == "mysql":
        query = query.with_for_update(skip_locked=True)

    rows = list(db.scalars(query).all())
    if not rows:
        return []

    lease_until = now + timedelta(seconds=lease_seconds)
    for row in rows:
        row.status = "PROCESSING"
        row.locked_by = worker_id
        row.locked_until = lease_until
        row.updated_at = now
    db.commit()
    return rows


def process_outbox_batch(
    session_factory: sessionmaker[Session],
    fcm_service: FcmPushService,
    *,
    worker_id: str | None = None,
    batch_size: int = 20,
    lease_seconds: int | None = None,
    base_backoff_seconds: int | None = None,
    now_fn: Callable[[], datetime] = utc_now,
) -> int:
    """Claims due outbox items and dispatches them via FcmPushService."""
    if not fcm_service.enabled:
        return 0

    effective_worker = worker_id or f"worker-{os.getpid()}"
    effective_lease = settings.fcm_outbox_lease_seconds if lease_seconds is None else lease_seconds
    effective_backoff = (
        settings.fcm_outbox_base_backoff_seconds
        if base_backoff_seconds is None
        else base_backoff_seconds
    )

    claim_time = ensure_utc(now_fn())
    with session_factory() as db:
        claimed_rows = _claim_due_rows(
            db,
            worker_id=effective_worker,
            batch_size=batch_size,
            lease_seconds=effective_lease,
            now=claim_time,
        )
        claimed_ids = [r.outbox_id for r in claimed_rows]

    processed = 0
    for outbox_id in claimed_ids:
        with session_factory() as db:
            item = db.get(NotificationOutboxTable, outbox_id)
            if item is None or item.locked_by != effective_worker:
                continue

            device = db.get(UserDeviceTable, item.device_id)
            check_now = ensure_utc(now_fn())
            if (
                device is None
                or not device.is_active
                or device.user_id != item.recipient_user_id
                or device.firebase_installation_id != item.firebase_installation_id
            ):
                item.status = "FAILED"
                item.last_error = "DEVICE_INACTIVE_OR_CHANGED"
                item.locked_by = None
                item.locked_until = None
                item.updated_at = check_now
                db.commit()
                processed += 1
                continue

            if _is_device_session_expired(db, device, check_now):
                device.is_active = False
                device.session_id = None
                device.updated_at = check_now
                item.status = "FAILED"
                item.last_error = "SESSION_EXPIRED"
                item.locked_by = None
                item.locked_until = None
                item.updated_at = check_now
                db.commit()
                processed += 1
                continue

            fid = item.firebase_installation_id
            report_id = item.server_report_id
            followup_id = item.server_followup_id
            event_id = item.event_id
            condition = item.road_condition
            recipient_id = item.recipient_user_id

        result = fcm_service.send_report_update(
            fid=fid,
            server_report_id=report_id,
            server_followup_id=followup_id,
            event_id=event_id,
            road_condition=condition,
            recipient_user_id=recipient_id,
        )

        finish_time = ensure_utc(now_fn())
        with session_factory() as db:
            item = db.get(NotificationOutboxTable, outbox_id)
            if item is None or item.locked_by != effective_worker:
                continue

            item.locked_by = None
            item.locked_until = None
            item.updated_at = finish_time

            if result.ok:
                item.status = "SENT"
                item.fcm_message_id = result.message_id
                item.sent_at = finish_time
                item.last_error = None
            else:
                item.attempt_count += 1
                error_detail = f"{result.error_code or 'FCM_ERROR'}: {result.error_message or ''}"
                item.last_error = error_detail[:500]

                if result.invalid_fid:
                    item.status = "FAILED"
                    device = db.get(UserDeviceTable, item.device_id)
                    if device is not None and device.firebase_installation_id == fid:
                        device.is_active = False
                        device.session_id = None
                        device.updated_at = finish_time
                elif result.permanent_error or item.attempt_count >= item.max_attempts:
                    item.status = "FAILED"
                else:
                    delay_seconds = effective_backoff * (2 ** (item.attempt_count - 1))
                    item.status = "PENDING"
                    item.next_attempt_at = finish_time + timedelta(seconds=delay_seconds)

            db.commit()
            processed += 1

    return processed


def run_worker_loop() -> None:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s [%(name)s] %(message)s",
    )
    stop_requested = False

    def _stop(_signum, _frame):
        nonlocal stop_requested
        stop_requested = True

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    fcm_service = FcmPushService()
    worker_id = f"worker-{os.getpid()}-{uuid4().hex[:6]}"
    poll_interval = max(0.5, settings.fcm_worker_poll_interval_seconds)

    if not fcm_service.enabled:
        logger.info("Notification worker idle (ASPAL_FCM_ENABLED=false).")

    while not stop_requested:
        try:
            if fcm_service.enabled:
                process_outbox_batch(
                    SessionLocal,
                    fcm_service,
                    worker_id=worker_id,
                )
        except Exception as exc:
            logger.warning("Kesalahan siklus notification worker: %s", type(exc).__name__)
        time.sleep(poll_interval)


if __name__ == "__main__":
    run_worker_loop()
