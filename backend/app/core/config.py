from pathlib import Path

from pydantic import model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

_DEV_DEFAULT_DB_URL = "mysql+pymysql://aspal:aspal@localhost:3306/aspal"


class Settings(BaseSettings):
    media_dir: Path = Path("private-media")
    app_name: str = "ASPAL API"
    app_env: str = "development"
    database_url: str = _DEV_DEFAULT_DB_URL
    test_database_url: str = "sqlite+pysqlite:///:memory:"

    model_config = SettingsConfigDict(env_prefix="ASPAL_", extra="ignore")

    @model_validator(mode="after")
    def validate_production_credentials(self) -> "Settings":
        if self.app_env.lower() == "production" and self.database_url == _DEV_DEFAULT_DB_URL:
            raise ValueError(
                "ASPAL_DATABASE_URL wajib diisi dengan kredensial production, "
                "tidak boleh menggunakan kredensial default development."
            )
        return self


settings = Settings()
