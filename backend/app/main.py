from contextlib import asynccontextmanager

from fastapi import Depends, FastAPI
from sqlalchemy import text
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session
from app.core.database import get_db
from app.modules.auth.schemas import ApiErrorResponse
from app.core.errors import ApiAppException
from app.modules.auth.router import build_auth_router
from app.modules.auth.security import get_jwt_secret, utc_now
from app.modules.notifications.router import build_notifications_router
from app.reports.router import router as reports_router
from app.timeline.router import router as timeline_router

from app.core.config import settings
from app.core.errors import register_exception_handlers


@asynccontextmanager
async def lifespan(_app: FastAPI):
    get_jwt_secret()
    yield


def create_app(*, now_fn=utc_now) -> FastAPI:
    app = FastAPI(
        title=settings.app_name, version="1.0.0", lifespan=lifespan,
        description="API ASPAL v1. Send a Bearer access token to private endpoints. "
                    "Upload data as a JSON string in multipart field data. Photos are verified "
                    "JPEG/PNG up to 2,000,000 bytes. Resolve media URLs against the server origin. "
                    "Pagination cursors are opaque and scoped to the same account and filter. "
                    "The updates cursor is a durable watermark, including on an empty page.",
        responses={422: {"model": ApiErrorResponse}, "default": {"model": ApiErrorResponse}},
    )
    register_exception_handlers(app)

    app.include_router(build_auth_router(now_fn=now_fn), prefix="/api/v1")
    app.include_router(build_notifications_router(now_fn=now_fn))
    app.include_router(reports_router)
    app.include_router(timeline_router)

    @app.get("/health", tags=["health"])
    @app.get("/api/v1/health", tags=["health"])
    def health(db: Session = Depends(get_db)) -> dict[str, str]:
        try:
            db.execute(text("SELECT 1"))
        except SQLAlchemyError as exc:
            raise ApiAppException(503, "DATABASE_UNAVAILABLE", "Database tidak tersedia.") from exc
        return {"status": "ok", "env": settings.app_env}

    return app


app = create_app()
