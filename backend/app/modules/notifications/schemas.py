from __future__ import annotations

from datetime import datetime
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, field_validator


def _validate_non_empty_token(value: str, *, field_name: str) -> str:
    cleaned = value.strip()
    if not cleaned:
        raise ValueError(f"{field_name} tidak boleh kosong.")
    if any(ch.isspace() for ch in cleaned):
        raise ValueError(f"{field_name} tidak boleh mengandung spasi.")
    return cleaned


class DeviceRegistrationRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    device_id: str = Field(min_length=1, max_length=64)
    firebase_installation_id: str = Field(min_length=1, max_length=128)
    platform: Literal["android", "ios"] = "android"

    @field_validator("device_id")
    @classmethod
    def validate_device_id(cls, value: str) -> str:
        return _validate_non_empty_token(value, field_name="device_id")

    @field_validator("firebase_installation_id")
    @classmethod
    def validate_fid(cls, value: str) -> str:
        return _validate_non_empty_token(value, field_name="firebase_installation_id")


class DeviceRegistrationResponse(BaseModel):
    device_id: str
    user_id: str
    firebase_installation_id: str
    platform: str
    is_active: bool
    last_seen_at: datetime
    updated_at: datetime


class DeviceDeactivationResponse(BaseModel):
    device_id: str
    is_active: bool
