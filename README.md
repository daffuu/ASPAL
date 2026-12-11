# ASPAL (Aplikasi Survei Pelaporan Akses Lalu-lintas)

ASPAL adalah aplikasi Flutter Android berbasis *offline-first* untuk mencatat kerusakan infrastruktur jalan. Tab **Lapor** menyimpan draf per akun di SQLite. Tab **Riwayat** membaca laporan tersebut, termasuk saat perangkat offline.

## Mode Pengembangan Lokal (Mock Auth & SQLite)

Saat aplikasi dijalankan, `AuthModule` memakai `MockAuthRemoteDataSource` di memori. Gunakan formulir **Daftar** untuk membuat akun uji dengan data fiktif. Sesi perangkat memakai `flutter_secure_storage` dan draf memakai SQLite.

**Dasbor** saat ini masih menampilkan laporan contoh dari `lib/data/report_repository.dart` (membuka `/detail` melalui `DetailScreen` di `lib/screens/merged_riwayat_screen.dart`). Tab **Riwayat** memakai `MyReportHistory` dan repository SQLite di `lib/features/reports/`.

## Struktur Utama Proyek

- `lib/main.dart`, `lib/app_modules.dart` — Entry point dan inisialisasi modul (`AuthModule`, `ReportsModule`, `LocalNotificationService`).
- `lib/routes/app_routes.dart` — Rute aplikasi beserta *auth guard*.
- `lib/core/contracts/` — Kontrak lintas modul P0 (`SessionPort`, `ApiClient`, `ConnectivityPort`, `QueueAdapter`, `SyncPort`, `StorageQuotaPort`, `AccountDataPort`, `HistoryPort`, `NotificationPort`, `UpdateCheckPort`) dan DTO bersama.
- `lib/core/database/` — Konfigurasi SQLite (`AppDatabase`) dengan alokasi `v1` (baseline), `v2` (Hasyfi), `v3` (Daffa).
- `lib/core/notifications/` — Layanan notifikasi lokal Android (`flutter_local_notifications`).
- `lib/features/auth/` — Modul autentikasi & manajemen sesi.
- `lib/features/reports/` — Modul pelaporan offline, kamera/galeri, GPS, kompresi foto (≤ 2 MB), SQLite per akun, dan peta (`flutter_map`).
- `docs/openapi_v1.yaml` — Kontrak OpenAPI v1 untuk integrasi mobile dan backend.
- `backend/` — Fondasi minimum FastAPI, SQLAlchemy, Alembic, dan konfigurasi Docker Compose MySQL 8.4.
- `test/support/` — Fake ports dan fixture pengujian bersama.

## Setup Flutter & Android

1. Gunakan Flutter stable `3.47.4` (Dart `3.13.3`), JDK 17, dan Android SDK (minimal API 26+).
2. Periksa lingkungan dan unduh dependensi:
   ```sh
   flutter doctor -v
   flutter pub get
   ```
3. Jalankan analisis statis dan pengujian:
   ```sh
   flutter analyze --no-pub
   flutter test --no-pub
   ```
4. Jalankan di perangkat/emulator Android:
   ```sh
   flutter devices
   flutter run -d <ID_ANDROID>
   ```

## Menjalankan Backend FastAPI & MySQL Lokal

1. Salin `backend/.env.example` menjadi `backend/.env` dan sesuaikan nilainya (jangan pernah commit `.env` atau secret ke repository).
2. Jalankan MySQL 8.4 lokal menggunakan Docker Compose:
   ```sh
   cd backend
   docker compose up -d mysql
   ```
3. Pasang dependensi Python dan jalankan migrasi Alembic:
   ```sh
   pip install -r requirements.txt
   alembic upgrade head
   ```
4. Jalankan server FastAPI lokal dan pengujian backend:
   ```sh
   uvicorn app.main:app --reload --port 8000
   python -m pytest -q
   ```
5. Endpoint health check tersedia di `GET http://localhost:8000/api/v1/health`.
