"""B5-C report routes. The integrator supplies the private media dependency."""

import hashlib
from datetime import UTC, datetime
from typing import Annotated, Literal
from uuid import UUID, uuid4, uuid5

from app.core.media import cleanup_orphan_media as cleanup_orphan_report_media
from app.core.media import FileMedia as PrivateMedia, get_private_media as get_report_media, MAX_MEDIA_BYTES as MAX_BYTES, thumbnail
from app.core.api_types import Page, ReportHistory, ReportReceipt
from app.core.database import get_db
from app.core.security import CurrentUser, get_current_user
from app.models.tables import MediaAssetTable, ReportTable
from fastapi import APIRouter, Depends, File, Form, Query, UploadFile
from fastapi.responses import JSONResponse, Response
from PIL import Image, UnidentifiedImageError
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

router = APIRouter(prefix="/api/v1", tags=["reports"])



class UploadData(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False)
    report_id: UUID
    category: Literal["Lubang", "Retak", "Amblas", "Genangan"]
    severity: Literal["Ringan", "Sedang", "Parah", "Sangat Parah"] | None = None
    description: str | None = Field(default=None, max_length=10000)
    latitude: float = Field(ge=-90, le=90, strict=True)
    longitude: float = Field(ge=-180, le=180, strict=True)
    gps_source: Literal["camera", "manual"]
    gps_accuracy: float | None = Field(default=None, ge=0, le=1e7)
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


def error(status, code, message):
    return JSONResponse(status_code=status, content={"code": code, "message": message})


def assets(db, report):
    return {
        m.entity_type: m
        for m in db.scalars(
            select(MediaAssetTable).where(
                MediaAssetTable.entity_id == report.server_report_id,
                MediaAssetTable.owner_user_id == report.user_id,
                MediaAssetTable.entity_type.in_(["report", "report_thumbnail"]),
            )
        )
    }


def receipt(report, media):
    photo_asset = media.get("report")
    thumb_asset = media.get("report_thumbnail")
    return {
        "report_id": report.client_report_id,
        "server_report_id": report.server_report_id,
        "synced_at": (report.synced_at or report.created_at).replace(tzinfo=UTC).isoformat(),
        "photo_remote_url": (
            "/api/v1/media/" + photo_asset.media_id if photo_asset else None
        ),
        "thumbnail_url": (
            "/api/v1/media/" + thumb_asset.media_id if thumb_asset else None
        ),
        "road_condition": "MASIH_RUSAK",  # Condition when the report was accepted.
    }


@router.post("/reports", status_code=201, response_model=ReportReceipt)
def upload(
    data: Annotated[str, Form(json_schema_extra={"contentMediaType": "application/json", "contentSchema": UploadData.model_json_schema()})],
    photo: Annotated[UploadFile, File()],
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    storage: Annotated[PrivateMedia, Depends(get_report_media)],
):
    try:
        body = UploadData.model_validate_json(data)
    except ValidationError:
        return error(422, "INVALID_REPORT", "Data laporan tidak valid.")
    content = photo.file.read(MAX_BYTES + 1)
    if len(content) > MAX_BYTES:
        return error(413, "PHOTO_TOO_LARGE", "Foto melebihi 2 MB.")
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
        return error(415, "INVALID_PHOTO", "Foto harus JPEG atau PNG yang valid.")
    fingerprint = hashlib.sha256(
        body.model_dump_json().encode() + b"\0" + content
    ).hexdigest()
    report = ReportTable(
        server_report_id=str(uuid4()),
        client_report_id=str(body.report_id),
        user_id=user.user_id,
        category=body.category,
        severity=body.severity or "",
        latitude=body.latitude,
        longitude=body.longitude,
        gps_source=body.gps_source,
        gps_accuracy=body.gps_accuracy,
        created_at=(body.created_at.astimezone(UTC) if body.created_at and body.created_at.tzinfo else body.created_at) or datetime.now(UTC),
        synced_at=datetime.now(UTC),
        description=body.description,
        road_condition="MASIH_RUSAK",
    )
    db.add(report)
    try:
        db.flush()  # Unique index serializes concurrent retries before any media write.
    except IntegrityError:
        db.rollback()
        prior = db.scalar(
            select(ReportTable).where(
                ReportTable.user_id == user.user_id,
                ReportTable.client_report_id == str(body.report_id),
            )
        )
        if prior is None:
            raise
        media = assets(db, prior)
        report_media = media.get("report")
        if report_media is None or report_media.media_id != str(
            uuid5(UUID(prior.server_report_id), fingerprint)
        ):
            return error(
                409, "PAYLOAD_CONFLICT", "UUID telah digunakan untuk laporan berbeda."
            )
        return receipt(prior, media)
    keys = []
    try:
        for kind, blob, ident in [
            ("report", content, uuid5(UUID(report.server_report_id), fingerprint)),
            ("report_thumbnail", preview, uuid4()),
        ]:
            key = str(ident)
            keys.append(key)
            storage.put(key, blob)
            db.add(
                MediaAssetTable(
                    media_id=key,
                    entity_id=report.server_report_id,
                    entity_type=kind,
                    owner_user_id=user.user_id,
                    storage_key=key,
                    size_bytes=len(blob),
                )
            )
        db.flush()
        db.refresh(report)  # MySQL timestamp precision is defined by the P0 schema.
        result = receipt(report, assets(db, report))
        db.commit()
    except Exception:
        db.rollback()
        # A lost commit acknowledgement can still mean COMMIT succeeded.
        # Keep objects if the database cannot confirm that they are unreferenced.
        for key in keys:
            if db.get(MediaAssetTable, key) is None:
                storage.discard(key)
        raise
    return result


@router.get("/reports/mine", response_model=Page[ReportHistory])
def mine(
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    limit: int = Query(10, ge=1, le=10),
    cursor: str | None = None,
):
    q = select(ReportTable).where(ReportTable.user_id == user.user_id)
    if cursor:
        anchor = db.get(ReportTable, cursor)
        if anchor is None or anchor.user_id != user.user_id:
            return error(422, "INVALID_CURSOR", "Cursor riwayat tidak valid.")
        q = q.where(
            (ReportTable.created_at < anchor.created_at)
            | (
                (ReportTable.created_at == anchor.created_at)
                & (ReportTable.server_report_id < cursor)
            )
        )
    rows = db.scalars(
        q.order_by(
            ReportTable.created_at.desc(), ReportTable.server_report_id.desc()
        ).limit(limit + 1)
    ).all()
    items = [
        {
            **receipt(r, assets(db, r)),
            "road_condition": r.road_condition,
            "category": r.category,
            "severity": r.severity or None,
            "description": r.description,
            "latitude": r.latitude,
            "longitude": r.longitude,
            "gps_source": r.gps_source,
            "gps_accuracy": r.gps_accuracy,
            "created_at": r.created_at.replace(tzinfo=UTC).isoformat(),
            "sync_status": "TERKIRIM",
        }
        for r in rows[:limit]
    ]
    return {
        "items": items,
        "next_cursor": rows[limit - 1].server_report_id if len(rows) > limit else None,
    }


@router.get("/media/{media_id}", response_class=Response, responses={200: {"content": {"image/jpeg": {}, "image/png": {}}}})
def report_media(
    media_id: str,
    user: Annotated[CurrentUser, Depends(get_current_user)],
    db: Annotated[Session, Depends(get_db)],
    storage: Annotated[PrivateMedia, Depends(get_report_media)],
):
    asset = db.get(MediaAssetTable, media_id)
    if asset is None or asset.entity_type not in ("report", "report_thumbnail"):
        return error(404, "MEDIA_NOT_FOUND", "Media tidak ditemukan.")
    if asset.owner_user_id != user.user_id:
        return error(403, "FORBIDDEN", "Akses media ditolak.")
    data = storage.read(asset.storage_key)
    return Response(
        data, media_type="image/png" if data.startswith(b"\x89PNG") else "image/jpeg"
    )
