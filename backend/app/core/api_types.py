"""Wire representations returned by report and timeline serializers."""
from typing import Annotated, Generic, Literal, TypeVar

from pydantic import Field
from typing_extensions import TypedDict

Timestamp = Annotated[str, Field(json_schema_extra={"format": "date-time"})]
RoadCondition = Literal["MASIH_RUSAK", "SEDANG_DIPERBAIKI", "SUDAH_DIPERBAIKI"]
T = TypeVar("T")


class Page(TypedDict, Generic[T]):
    items: list[T]
    next_cursor: str | None


class ReportReceipt(TypedDict):
    report_id: str
    server_report_id: str
    synced_at: Timestamp
    road_condition: RoadCondition
    photo_remote_url: str | None
    thumbnail_url: str | None


class ReportHistory(ReportReceipt):
    category: str
    severity: str | None
    description: str | None
    latitude: float
    longitude: float
    gps_source: str
    gps_accuracy: float | None
    created_at: Timestamp
    sync_status: Literal["TERKIRIM"]


class ReportCard(TypedDict):
    server_report_id: str
    report_id: str
    user_id: str
    display_name: str
    category: str
    severity: str
    description: str | None
    region_name: str | None
    latitude: float
    longitude: float
    gps_source: str
    gps_accuracy: float | None
    photo_url: str | None
    thumbnail_url: str | None
    road_condition: RoadCondition
    followup_count: int
    created_at: Timestamp


class FollowupReceipt(TypedDict):
    server_followup_id: str
    server_report_id: str
    followup_id: str
    synced_at: Timestamp
    road_condition: RoadCondition
    photo_remote_url: str | None
    thumbnail_url: str | None


class Followup(FollowupReceipt):
    user_id: str
    display_name: str
    note: str | None
    sync_status: Literal["TERKIRIM"]
    created_at: Timestamp
    updated_at: Timestamp


class Detail(ReportCard):
    followups: list[Followup]


class HistoryReport(ReportCard):
    kind: Literal["report"]
    sync_status: Literal["TERKIRIM"]
    synced_at: Timestamp


class HistoryFollowup(Followup):
    kind: Literal["followup"]


class Update(TypedDict):
    event_id: str
    report_owner_user_id: str
    actor_user_id: str
    display_name: str
    followup_id: str
    server_followup_id: str
    server_report_id: str
    road_condition: RoadCondition | None
    note: str | None
    followup_count: int
    created_at: Timestamp


class Deleted(TypedDict):
    deleted: bool
    road_condition: RoadCondition
