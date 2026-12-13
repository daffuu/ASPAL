from __future__ import annotations

import logging
from dataclasses import dataclass
from pathlib import Path

import firebase_admin
from firebase_admin import credentials, exceptions as firebase_exceptions, messaging

from app.core.config import settings

logger = logging.getLogger(__name__)

_CONDITION_LABELS = {
    "MASIH_RUSAK": "Masih Rusak",
    "SEDANG_DIPERBAIKI": "Sedang Diperbaiki",
    "SUDAH_DIPERBAIKI": "Sudah Diperbaiki",
}


@dataclass(frozen=True)
class FcmSendResult:
    ok: bool
    message_id: str | None = None
    permanent_error: bool = False
    invalid_fid: bool = False
    error_code: str | None = None
    error_message: str | None = None


def build_followup_notification_body(road_condition: str | None) -> str:
    """Builds a lock-screen safe notification body without PII or location details."""
    label = _CONDITION_LABELS.get(road_condition or "")
    if label:
        return f"Ada pembaruan kondisi jalan ({label}) pada laporan Anda."
    return "Ada pembaruan tindak lanjut pada laporan Anda."


class FcmPushService:
    """Wrapper over Firebase Admin SDK for FID-targeted FCM push notifications."""

    def __init__(
        self,
        *,
        enabled: bool | None = None,
        project_id: str | None = None,
        credentials_path: Path | None = None,
        app_name: str = "aspal-fcm",
    ) -> None:
        self.enabled = settings.fcm_enabled if enabled is None else enabled
        self.project_id = project_id or settings.firebase_project_id
        self.credentials_path = (
            settings.firebase_credentials_path if credentials_path is None else credentials_path
        )
        self.app_name = app_name
        self._app: firebase_admin.App | None = None

    def _ensure_app(self) -> firebase_admin.App | None:
        if not self.enabled:
            return None
        if self._app is not None:
            return self._app

        cred_path = self.credentials_path
        if cred_path is None or not Path(cred_path).is_file():
            logger.warning(
                "FCM diaktifkan tetapi file kredensial service account tidak ditemukan."
            )
            return None

        try:
            self._app = firebase_admin.get_app(self.app_name)
            return self._app
        except ValueError:
            pass

        try:
            cred = credentials.Certificate(str(cred_path))
            self._app = firebase_admin.initialize_app(
                cred,
                options={"projectId": self.project_id},
                name=self.app_name,
            )
            return self._app
        except Exception as exc:
            logger.warning("Gagal menginisialisasi Firebase Admin SDK: %s", type(exc).__name__)
            return None

    def send_report_update(
        self,
        *,
        fid: str,
        server_report_id: str,
        server_followup_id: str,
        event_id: str,
        road_condition: str,
        recipient_user_id: str,
    ) -> FcmSendResult:
        if not self.enabled:
            return FcmSendResult(
                ok=False,
                permanent_error=False,
                error_code="FCM_DISABLED",
                error_message="Pengiriman FCM dinonaktifkan.",
            )

        app = self._ensure_app()
        if app is None:
            return FcmSendResult(
                ok=False,
                permanent_error=False,
                error_code="FCM_CREDENTIALS_UNAVAILABLE",
                error_message="Kredensial Firebase Admin SDK belum tersedia.",
            )

        body = build_followup_notification_body(road_condition)
        message = messaging.Message(
            data={
                "type": "report_update",
                "server_report_id": server_report_id,
                "server_followup_id": server_followup_id,
                "event_id": event_id,
                "road_condition": road_condition,
                "title": "Tindak Lanjut Baru",
                "body": body,
                "target_user_id": recipient_user_id,
            },
            android=messaging.AndroidConfig(priority="high"),
            fid=fid,
        )

        try:
            message_id = messaging.send(message, app=app)
            return FcmSendResult(ok=True, message_id=message_id)
        except (messaging.UnregisteredError, firebase_exceptions.NotFoundError) as exc:
            return FcmSendResult(
                ok=False,
                permanent_error=True,
                invalid_fid=True,
                error_code="UNREGISTERED_FID",
                error_message=str(exc),
            )
        except firebase_exceptions.InvalidArgumentError as exc:
            return FcmSendResult(
                ok=False,
                permanent_error=True,
                invalid_fid=True,
                error_code="INVALID_FID",
                error_message=str(exc),
            )
        except (
            messaging.SenderIdMismatchError,
            firebase_exceptions.PermissionDeniedError,
            firebase_exceptions.UnauthenticatedError,
        ) as exc:
            return FcmSendResult(
                ok=False,
                permanent_error=True,
                invalid_fid=False,
                error_code="FCM_AUTH_OR_PROJECT_ERROR",
                error_message=str(exc),
            )
        except (
            messaging.QuotaExceededError,
            firebase_exceptions.UnavailableError,
            firebase_exceptions.DeadlineExceededError,
            firebase_exceptions.InternalError,
            firebase_exceptions.FirebaseError,
            OSError,
        ) as exc:
            return FcmSendResult(
                ok=False,
                permanent_error=False,
                invalid_fid=False,
                error_code="FCM_TRANSIENT_ERROR",
                error_message=str(exc),
            )
        except Exception as exc:
            return FcmSendResult(
                ok=False,
                permanent_error=False,
                invalid_fid=False,
                error_code="FCM_UNEXPECTED_ERROR",
                error_message=type(exc).__name__,
            )
