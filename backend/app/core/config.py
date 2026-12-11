from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    app_name: str = "ASPAL API"
    app_env: str = "development"
    database_url: str = "mysql+pymysql://aspal:aspal@localhost:3306/aspal"
    test_database_url: str = "sqlite+pysqlite:///:memory:"

    model_config = SettingsConfigDict(env_prefix="ASPAL_", extra="ignore")


settings = Settings()
