"""B5-D timeline (read) and followup/history/update (write) routes."""

from __future__ import annotations

import hashlib
import logging
import threading
from datetime import UTC, datetime
from typing import Annotated, Literal
from uuid import UUID, uuid4, uuid5

from app.core.media import cleanup_orphan_media as cleanup_orphan_followup_media
from app.core.media import FileMedia as PrivateMedia, get_private_media as get_timeline_media, MAX_MEDIA_BYTES as MAX_BYTES, thumbnail
from app.core.api_types import Deleted, Detail, Followup, FollowupReceipt, HistoryReport, HistoryFollowup, Page, ReportCard, Update
from app.core.database import get_db
from app.core.security import CurrentUser, get_current_user
from app.models.tables import (
    FollowupEventTable,
    FollowupTable,
    MediaAssetTable,
    NotificationOutboxTable,
    ReportTable,
    UserTable,
)
from app.modules.notifications.outbox_worker import enqueue_followup_notifications
from fastapi import APIRouter, Depends, File, Form, Query, UploadFile
from fastapi.responses import JSONResponse, Response
from PIL import Image, UnidentifiedImageError
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator
from sqlalchemy import delete, func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session
from sqlalchemy.orm.exc import StaleDataError

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/api/v1", tags=["timeline", "followups"])

VALID_CONDITIONS = {"MASIH_RUSAK", "SEDANG_DIPERBAIKI", "SUDAH_DIPERBAIKI"}

_event_lock = threading.Lock()
_last_event_us = 0
_last_synced_us = 0


class FollowupUploadData(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False)

    followup_id: UUID
    server_report_id: str | None = None
    road_condition: Literal["MASIH_RUSAK", "SEDANG_DIPERBAIKI", "SUDAH_DIPERBAIKI"]
    note: str | None = Field(default=None, max_length=10000)
    created_at: datetime | None = None

    @field_validator("created_at")
    @classmethod
    def validate_created_at_year(cls, value: datetime | None) -> datetime | None:
        if value is not None:
            try:
                dt_utc = value.astimezone(UTC) if value.tzinfo else value
            except OverflowError as exc:
                raise ValueError("created_at berada di luar rentang yang didukung.") from exc
            if not (1970 <= dt_utc.year <= 9999):
                raise ValueError("Tahun created_at harus antara 1970 dan 9999.")
        return value


def _error(status: int, code: str, message: str) -> JSONResponse:
    return JSONResponse(status_code=status, content={"code": code, "message": message})


def _iso_utc(dt: datetime) -> str:
    if dt.tzinfo is None:
        return dt.replace(tzinfo=UTC).isoformat()
    return dt.astimezone(UTC).isoformat()


def _next_synced_at() -> datetime:
    """Kembalikan waktu penerimaan server UTC monotonik (resolusi mikrodetik)."""
    global _last_synced_us
    now_us = int(datetime.now(UTC).timestamp() * 1_000_000)
    with _event_lock:
        if now_us <= _last_synced_us:
            now_us = _last_synced_us + 1
        _last_synced_us = now_us
    return datetime.fromtimestamp(now_us / 1_000_000, tz=UTC)


def _next_event_id(now: datetime) -> str:
    global _last_event_us
    now_us = int(now.astimezone(UTC).timestamp() * 1_000_000)
    with _event_lock:
        if now_us <= _last_event_us:
            now_us = _last_event_us + 1
        _last_event_us = now_us
    return f"{now_us:020d}-{uuid4().hex[:8]}"


def _public_media_url(asset: MediaAssetTable | None) -> str | None:
    return f"/api/v1/timeline/media/{asset.media_id}" if asset is not None else None


def _entity_media_map(
    db: Session,
    entity_ids: list[str],
    entity_types: tuple[str, str],
) -> dict[str, dict[str, MediaAssetTable]]:
    if not entity_ids:
        return {}
    rows = db.scalars(
        select(MediaAssetTable).where(
            MediaAssetTable.entity_id.in_(entity_ids),
            MediaAssetTable.entity_type.in_(entity_types),
        )
    ).all()
    grouped: dict[str, dict[str, MediaAssetTable]] = {}
    for asset in rows:
        grouped.setdefault(asset.entity_id, {})[asset.entity_type] = asset
    return grouped


def _display_names(db: Session, user_ids: set[str]) -> dict[str, str]:
    if not user_ids:
        return {}
    rows = db.execute(
        select(UserTable.user_id, UserTable.display_name).where(
            UserTable.user_id.in_(user_ids)
        )
    ).all()
    return {uid: name for uid, name in rows}


def _followup_counts(db: Session, report_ids: list[str]) -> dict[str, int]:
    if not report_ids:
        return {}
    rows = db.execute(
        select(FollowupTable.server_report_id, func.count(FollowupTable.server_followup_id))
        .where(FollowupTable.server_report_id.in_(report_ids))
        .group_by(FollowupTable.server_report_id)
    ).all()
    return {rid: int(cnt) for rid, cnt in rows}


def _serialize_report_card(
    report: ReportTable,
    *,
    display_name: str,
    followup_count: int,
    media: dict[str, MediaAssetTable],
) -> dict[str, object]:
    return {
        "server_report_id": report.server_report_id,
        "report_id": report.client_report_id,
        "user_id": report.user_id,
        "display_name": display_name,
        "category": report.category,
        "severity": report.severity,
        "description": report.description,
        # Schema P0 ReportTable belum memuat kolom region_name; kembalikan null hingga ditambah integrator.
        "region_name": None,
        "latitude": report.latitude,
        "longitude": report.longitude,
        "gps_source": report.gps_source,
        "gps_accuracy": report.gps_accuracy,
        "photo_url": _public_media_url(media.get("report")),
        "thumbnail_url": _public_media_url(media.get("report_thumbnail")),
        "road_condition": report.road_condition or "MASIH_RUSAK",
        "followup_count": followup_count,
        "created_at": _iso_utc(report.created_at),
    }


def _serialize_followup(
    item: FollowupTable,
    *,
    display_name: str,
    media: dict[str, MediaAssetTable],
) -> dict[str, object]:
    ts = _iso_utc(item.created_at)
    return {
        "followup_id": item.client_followup_id,
        "server_followup_id": item.server_followup_id,
        "server_report_id": item.server_report_id,
        "user_id": item.user_id,
        "display_name": display_name,
        "road_condition": item.road_condition,
        "note": item.note,
        "photo_remote_url": _public_media_url(media.get("followup")),
        "thumbnail_url": _public_media_url(media.get("followup_thumbnail")),
        "sync_status": "TERKIRIM",
        "created_at": ts,
        "updated_at": ts,
        "synced_at": _iso_utc(item.synced_at or item.created_at),
    }


def _followup_receipt(
    item: FollowupTable,
    media: dict[str, MediaAssetTable],
) -> dict[str, object]:
    return {
        "followup_id": item.client_followup_id,
        "server_followup_id": item.server_followup_id,
        "server_report_id": item.server_report_id,
        "synced_at": _iso_utc(item.synced_at or item.created_at),
        "road_condition": item.road_condition,
        "photo_remote_url": _public_media_url(media.get("followup")),
        "thumbnail_url": _public_media_url(media.get("followup_thumbnail")),
    }


def _recalculate_road_condition(db: Session, report: ReportTable) -> str:
    latest = db.scalar(
        select(FollowupTable)
        .where(FollowupTable.server_report_id == report.server_report_id)
        .order_by(
            func.coalesce(FollowupTable.synced_at, FollowupTable.created_at).desc(),
            FollowupTable.server_followup_id.desc(),
        )
        .limit(1)
    )
    condition = latest.road_condition if latest is not None else "MASIH_RUSAK"
    report.road_condition = condition
    return condition


def _payload_fingerprint(
    report_id: str,
    body: FollowupUploadData,
    content: bytes,
) -> str:
    canonical = (
        f"{report_id}\0{body.road_condition}\0"
        f"{'' if body.note is None else body.note}\0{1 if content else 0}"
    ).encode()
    return hashlib.sha256(canonical + b"\0" + content).hexdigest()


# ---------- B5-D-read (Checkpoint Baca) ----------


@router.get("/reports", response_model=Page[ReportCard])
def list_timeline(
    _user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    limit: int = Query(10, ge=1, le=10),
    cursor: str | None = None,
    category: str | None = None,
    severity: str | None = None,
    road_condition: str | None = None,
):
    if road_condition is not None and road_condition not in VALID_CONDITIONS:
        return _error(422, "INVALID_FILTER", "Filter road_condition tidak valid.")

    q = select(ReportTable)
    if category is not None:
        q = q.where(ReportTable.category == category)
    if severity is not None:
        q = q.where(ReportTable.severity == severity)
    if road_condition is not None:
        q = q.where(ReportTable.road_condition == road_condition)

    if cursor:
        anchor = db.get(ReportTable, cursor)
        if anchor is None:
            return _error(422, "INVALID_CURSOR", "Cursor timeline tidak valid.")
        q = q.where(
            (ReportTable.created_at < anchor.created_at)
            | (
                (ReportTable.created_at == anchor.created_at)
                & (ReportTable.server_report_id < anchor.server_report_id)
            )
        )

    rows = db.scalars(
        q.order_by(ReportTable.created_at.desc(), ReportTable.server_report_id.desc()).limit(
            limit + 1
        )
    ).all()
    page = rows[:limit]
    report_ids = [r.server_report_id for r in page]
    names = _display_names(db, {r.user_id for r in page})
    counts = _followup_counts(db, report_ids)
    media_map = _entity_media_map(db, report_ids, ("report", "report_thumbnail"))

    return {
        "items": [
            _serialize_report_card(
                r,
                display_name=names.get(r.user_id, ""),
                followup_count=counts.get(r.server_report_id, 0),
                media=media_map.get(r.server_report_id, {}),
            )
            for r in page
        ],
        "next_cursor": page[-1].server_report_id if len(rows) > limit else None,
    }


@router.get("/reports/{report_id}", response_model=Detail)
def get_report_detail(
    report_id: str,
    _user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
):
    report = db.get(ReportTable, report_id)
    if report is None:
        return _error(404, "REPORT_NOT_FOUND", "Laporan tidak ditemukan.")

    followups = db.scalars(
        select(FollowupTable)
        .where(FollowupTable.server_report_id == report_id)
        .order_by(FollowupTable.created_at.asc(), FollowupTable.server_followup_id.asc())
    ).all()

    user_ids = {report.user_id, *(f.user_id for f in followups)}
    names = _display_names(db, user_ids)
    report_media = _entity_media_map(db, [report_id], ("report", "report_thumbnail"))
    fu_media = _entity_media_map(
        db,
        [f.server_followup_id for f in followups],
        ("followup", "followup_thumbnail"),
    )

    card = _serialize_report_card(
        report,
        display_name=names.get(report.user_id, ""),
        followup_count=len(followups),
        media=report_media.get(report_id, {}),
    )
    card["followups"] = [
        _serialize_followup(
            f,
            display_name=names.get(f.user_id, ""),
            media=fu_media.get(f.server_followup_id, {}),
        )
        for f in followups
    ]
    return card


@router.get("/reports/{report_id}/followups", response_model=Page[Followup])
def list_report_followups(
    report_id: str,
    _user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    limit: int = Query(10, ge=1, le=10),
    cursor: str | None = None,
):
    if db.get(ReportTable, report_id) is None:
        return _error(404, "REPORT_NOT_FOUND", "Laporan tidak ditemukan.")

    q = select(FollowupTable).where(FollowupTable.server_report_id == report_id)
    if cursor:
        anchor = db.get(FollowupTable, cursor)
        if anchor is None or anchor.server_report_id != report_id:
            return _error(422, "INVALID_CURSOR", "Cursor tindak lanjut tidak valid.")
        q = q.where(
            (FollowupTable.created_at > anchor.created_at)
            | (
                (FollowupTable.created_at == anchor.created_at)
                & (FollowupTable.server_followup_id > anchor.server_followup_id)
            )
        )

    rows = db.scalars(
        q.order_by(FollowupTable.created_at.asc(), FollowupTable.server_followup_id.asc()).limit(
            limit + 1
        )
    ).all()
    page = rows[:limit]
    names = _display_names(db, {f.user_id for f in page})
    fu_media = _entity_media_map(
        db,
        [f.server_followup_id for f in page],
        ("followup", "followup_thumbnail"),
    )
    return {
        "items": [
            _serialize_followup(
                f,
                display_name=names.get(f.user_id, ""),
                media=fu_media.get(f.server_followup_id, {}),
            )
            for f in page
        ],
        "next_cursor": page[-1].server_followup_id if len(rows) > limit else None,
    }


@router.get("/timeline/media/{media_id}", response_class=Response, responses={200: {"content": {"image/jpeg": {}, "image/png": {}}}})
def get_public_media(
    media_id: str,
    _user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    storage: Annotated[PrivateMedia, Depends(get_timeline_media)],
):
    asset = db.get(MediaAssetTable, media_id)
    if asset is None or asset.entity_type not in (
        "report",
        "report_thumbnail",
        "followup",
        "followup_thumbnail",
    ):
        return _error(404, "MEDIA_NOT_FOUND", "Media tidak ditemukan.")
    data = storage.read(asset.storage_key)
    return Response(
        data,
        media_type="image/png" if data.startswith(b"\x89PNG") else "image/jpeg",
    )


# ---------- B5-D-write (Checkpoint Tulis) ----------


@router.post("/reports/{report_id}/followups", status_code=201, response_model=FollowupReceipt)
def create_followup(
    report_id: str,
    data: Annotated[str, Form(json_schema_extra={"contentMediaType": "application/json", "contentSchema": FollowupUploadData.model_json_schema()})],
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    storage: Annotated[PrivateMedia, Depends(get_timeline_media)],
    photo: Annotated[UploadFile | None, File()] = None,
):
    try:
        body = FollowupUploadData.model_validate_json(data)
    except ValidationError:
        return _error(422, "INVALID_FOLLOWUP", "Data tindak lanjut tidak valid.")

    if body.server_report_id is not None and body.server_report_id != report_id:
        return _error(422, "INVALID_FOLLOWUP", "ID laporan induk tidak cocok.")

    parent = db.get(ReportTable, report_id, with_for_update=True)
    if parent is None:
        return _error(404, "REPORT_NOT_FOUND", "Laporan induk tidak ditemukan.")

    content = b""
    preview: bytes | None = None
    if photo is not None:
        content = photo.file.read(MAX_BYTES + 1)
        if len(content) > MAX_BYTES:
            return _error(413, "PHOTO_TOO_LARGE", "Foto melebihi 2 MB.")
        if content or photo.filename:
            try:
                preview = thumbnail(content)
            except (
                UnidentifiedImageError,
                OSError,
                ValueError,
                SyntaxError,
                Image.DecompressionBombError,
                Image.DecompressionBombWarning,
            ):
                return _error(415, "INVALID_PHOTO", "Foto harus JPEG atau PNG yang valid.")

    fingerprint = _payload_fingerprint(report_id, body, content)
    request_hash = hashlib.sha256(body.model_dump_json(exclude={"server_report_id"}).encode() + fingerprint.encode()).hexdigest()
    now = _next_synced_at()
    followup = FollowupTable(
        server_followup_id=str(uuid4()),
        client_followup_id=str(body.followup_id),
        server_report_id=report_id,
        user_id=user.user_id,
        road_condition=body.road_condition,
        note=body.note,
        request_hash=request_hash,
        created_at=(body.created_at.astimezone(UTC) if body.created_at and body.created_at.tzinfo else body.created_at) or now,
        synced_at=now,
    )
    db.add(followup)
    try:
        db.flush()
    except IntegrityError:
        db.rollback()
        prior = db.scalar(
            select(FollowupTable).where(
                FollowupTable.user_id == user.user_id,
                FollowupTable.client_followup_id == str(body.followup_id),
            )
        )
        if prior is None:
            raise
        prior_media = _entity_media_map(
            db, [prior.server_followup_id], ("followup", "followup_thumbnail")
        ).get(prior.server_followup_id, {})
        prior_photo = prior_media.get("followup")
        same_fields = (
            prior.server_report_id == report_id
            and prior.road_condition == body.road_condition
            and prior.note == body.note
            and (body.created_at is None or _iso_utc(prior.created_at) == _iso_utc(body.created_at))
        )
        if content:
            same_photo = prior_photo is not None and prior_photo.media_id == str(
                uuid5(UUID(prior.server_followup_id), fingerprint)
            )
        else:
            same_photo = prior_photo is None
        if not (same_fields and same_photo) or (prior.request_hash is not None and prior.request_hash != request_hash):
            return _error(
                409,
                "PAYLOAD_CONFLICT",
                "UUID telah digunakan untuk tindak lanjut berbeda.",
            )
        return _followup_receipt(prior, prior_media)

    keys: list[str] = []
    try:
        if content and preview is not None:
            for kind, blob, ident in [
                ("followup", content, uuid5(UUID(followup.server_followup_id), fingerprint)),
                ("followup_thumbnail", preview, uuid4()),
            ]:
                key = str(ident)
                keys.append(key)
                storage.put(key, blob)
                db.add(
                    MediaAssetTable(
                        media_id=key,
                        owner_user_id=user.user_id,
                        entity_type=kind,
                        entity_id=followup.server_followup_id,
                        storage_key=key,
                        size_bytes=len(blob),
                        created_at=now,
                    )
                )
        db.flush()
        _recalculate_road_condition(db, parent)
        # Catat event notifikasi hanya bila tindak lanjut berasal dari pengguna lain.
        if parent.user_id != user.user_id:
            event_id = _next_event_id(now)
            db.add(
                FollowupEventTable(
                    event_id=event_id,
                    report_owner_user_id=parent.user_id,
                    actor_user_id=user.user_id,
                    server_report_id=parent.server_report_id,
                    server_followup_id=followup.server_followup_id,
                    created_at=now,
                )
            )
            db.flush()
            try:
                with db.begin_nested():
                    enqueue_followup_notifications(
                        db,
                        event_id=event_id,
                        recipient_user_id=parent.user_id,
                        server_report_id=parent.server_report_id,
                        server_followup_id=followup.server_followup_id,
                        road_condition=followup.road_condition,
                        now=now,
                    )
                    db.flush()
            except Exception as exc:
                logger.warning(
                    "Gagal memasukkan notifikasi tindak lanjut ke outbox: %s",
                    type(exc).__name__,
                )
        db.flush()
        db.refresh(followup)
        media = _entity_media_map(
            db, [followup.server_followup_id], ("followup", "followup_thumbnail")
        ).get(followup.server_followup_id, {})
        result = _followup_receipt(followup, media)
        db.commit()
    except Exception:
        db.rollback()
        for key in keys:
            if db.get(MediaAssetTable, key) is None:
                storage.discard(key)
        raise
    return result


@router.delete("/reports/{report_id}/followups/{server_followup_id}", response_model=Deleted)
def delete_followup(
    report_id: str,
    server_followup_id: str,
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    storage: Annotated[PrivateMedia, Depends(get_timeline_media)],
):
    parent = db.get(ReportTable, report_id, with_for_update=True)
    followup = db.get(FollowupTable, server_followup_id, with_for_update=True)
    if followup is None or followup.server_report_id != report_id:
        return _error(404, "FOLLOWUP_NOT_FOUND", "Tindak lanjut tidak ditemukan.")
    if followup.user_id != user.user_id:
        return _error(403, "FORBIDDEN", "Tidak diizinkan menghapus tindak lanjut milik pengguna lain.")

    media_rows = db.scalars(
        select(MediaAssetTable).where(
            MediaAssetTable.entity_id == server_followup_id,
            MediaAssetTable.entity_type.in_(("followup", "followup_thumbnail")),
        )
    ).all()
    keys_to_discard = [m.storage_key for m in media_rows]
    try:
        for m in media_rows:
            db.delete(m)
        db.execute(delete(NotificationOutboxTable).where(NotificationOutboxTable.server_followup_id == server_followup_id))
        db.execute(delete(FollowupEventTable).where(FollowupEventTable.server_followup_id == server_followup_id))
        db.delete(followup)
        db.flush()
        new_condition = _recalculate_road_condition(db, parent) if parent is not None else "MASIH_RUSAK"
        db.commit()
    except StaleDataError:
        db.rollback()
        return _error(404, "FOLLOWUP_NOT_FOUND", "Tindak lanjut tidak ditemukan.")

    for key in keys_to_discard:
        storage.discard(key)
    return {"deleted": True, "road_condition": new_condition}


@router.get("/me/history", response_model=Page[HistoryReport | HistoryFollowup])
def list_my_combined_history(
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    limit: int = Query(10, ge=1, le=10),
    cursor: str | None = None,
):
    cursor_key: tuple[str, str] | None = None
    if cursor:
        parts = cursor.split("|", 1)
        if len(parts) != 2:
            return _error(422, "INVALID_CURSOR", "Cursor riwayat tidak valid.")
        try:
            datetime.fromisoformat(parts[0])
        except ValueError:
            return _error(422, "INVALID_CURSOR", "Cursor riwayat tidak valid.")
        if not (parts[1].startswith("r:") or parts[1].startswith("f:")) or len(parts[1]) <= 2:
            return _error(422, "INVALID_CURSOR", "Cursor riwayat tidak valid.")
        cursor_key = (parts[0], parts[1])

    reports = db.scalars(
        select(ReportTable).where(ReportTable.user_id == user.user_id)
    ).all()
    followups = db.scalars(
        select(FollowupTable).where(FollowupTable.user_id == user.user_id)
    ).all()

    names = _display_names(db, {user.user_id})
    my_name = names.get(user.user_id, "")
    report_media = _entity_media_map(
        db, [r.server_report_id for r in reports], ("report", "report_thumbnail")
    )
    fu_media = _entity_media_map(
        db, [f.server_followup_id for f in followups], ("followup", "followup_thumbnail")
    )
    counts = _followup_counts(db, [r.server_report_id for r in reports])

    entries: list[tuple[tuple[str, str], dict[str, object]]] = []
    for r in reports:
        sort_key = (_iso_utc(r.created_at), f"r:{r.server_report_id}")
        payload = {
            "kind": "report",
            **_serialize_report_card(
                r,
                display_name=my_name,
                followup_count=counts.get(r.server_report_id, 0),
                media=report_media.get(r.server_report_id, {}),
            ),
            "sync_status": "TERKIRIM",
            "synced_at": _iso_utc(r.synced_at or r.created_at),
        }
        entries.append((sort_key, payload))

    for f in followups:
        sort_key = (_iso_utc(f.created_at), f"f:{f.server_followup_id}")
        payload = {
            "kind": "followup",
            **_serialize_followup(
                f,
                display_name=my_name,
                media=fu_media.get(f.server_followup_id, {}),
            ),
        }
        entries.append((sort_key, payload))

    entries.sort(key=lambda pair: pair[0], reverse=True)

    if cursor_key is not None:
        entries = [pair for pair in entries if pair[0] < cursor_key]

    page = entries[:limit]
    next_cursor = (
        f"{page[-1][0][0]}|{page[-1][0][1]}" if len(entries) > limit and page else None
    )
    return {
        "items": [item for _, item in page],
        "next_cursor": next_cursor,
    }


@router.get("/me/followup-updates", response_model=Page[Update])
def list_my_followup_updates(
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    limit: int = Query(10, ge=1, le=10),
    cursor: str | None = None,
):
    q = select(FollowupEventTable).where(
        FollowupEventTable.report_owner_user_id == user.user_id,
        FollowupEventTable.actor_user_id != user.user_id,
    )
    if cursor:
        q = q.where(FollowupEventTable.event_id > cursor)

    events = db.scalars(
        q.order_by(FollowupEventTable.event_id.asc()).limit(limit)
    ).all()
    if not events:
        return {"items": [], "next_cursor": cursor}

    fu_ids = [e.server_followup_id for e in events]
    report_ids = list({e.server_report_id for e in events})
    actor_ids = {e.actor_user_id for e in events}

    followups = {
        f.server_followup_id: f
        for f in db.scalars(
            select(FollowupTable).where(FollowupTable.server_followup_id.in_(fu_ids))
        ).all()
    }
    names = _display_names(db, actor_ids)
    counts = _followup_counts(db, report_ids)

    items = []
    for ev in events:
        fu = followups.get(ev.server_followup_id)
        items.append(
            {
                "event_id": ev.event_id,
                "report_owner_user_id": ev.report_owner_user_id,
                "actor_user_id": ev.actor_user_id,
                "display_name": names.get(ev.actor_user_id, ""),
                "followup_id": fu.client_followup_id if fu else ev.server_followup_id,
                "server_followup_id": ev.server_followup_id,
                "server_report_id": ev.server_report_id,
                "road_condition": fu.road_condition if fu else None,
                "note": fu.note if fu else None,
                "followup_count": counts.get(ev.server_report_id, 0),
                "created_at": _iso_utc(ev.created_at),
            }
        )

    return {
        "items": items,
        "next_cursor": events[-1].event_id,
    }
