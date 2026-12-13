# ASPAL (Aplikasi Survei Pelaporan Akses Lalu-lintas)

ASPAL adalah aplikasi Flutter Android berbasis *offline-first* untuk mencatat kerusakan infrastruktur jalan. Tab **Lapor** menyimpan draf per akun di SQLite. Tab **Riwayat** membaca laporan tersebut, termasuk saat perangkat offline.

## Mode Pengembangan Lokal (Mock Auth & SQLite)

Saat aplikasi dijalankan, `AuthModule` memakai `MockAuthRemoteDataSource` di memori. Gunakan formulir **Daftar** untuk membuat akun uji dengan data fiktif. Sesi perangkat memakai `flutter_secure_storage` dan draf memakai SQLite.

**Dasbor** saat ini masih menampilkan laporan contoh dari `lib/data/report_repository.dart` (membuka `/detail` melalui `DetailScreen` di `lib/screens/merged_riwayat_screen.dart`). Tab **Riwayat** memakai `MyReportHistory` dan repository SQLite di `lib/features/reports/`.

## Struktur Utama Proyek

- `lib/main.dart`, `lib/app_modules.dart` — Entry point dan inisialisasi modul (`AuthModule`, `ReportsModule`, `LocalNotificationService`).
- `lib/routes/app_routes.dart` — Rute aplikasi beserta *auth guard*.
- `lib/core/contracts/` — Kontrak lintas modul P0 (`SessionPort`, `ApiClient`, `ConnectivityPort`, `QueueAdapter`, `SyncPort`, `StorageQuotaPort`, `AccountDataPort`, `HistoryPort`, `NotificationPort`, `UpdateCheckPort`) dan DTO bersama.
- `lib/core/database/` — Konfigurasi SQLite (`AppDatabase`) dengan alokasi `v1` (baseline), `v2` (Hasyfi), `v3` (Daffa), `v4` (lokasi I3-D: `photo_source`, `location_confirmed`), dan `v5` (notifikasi I3-F.5: `notification_dedup`, `device_registration_state` + rekonsiliasi I3-D).
- `lib/core/notifications/` — Layanan notifikasi lokal Android (`flutter_local_notifications`), FCM client (`firebase_messaging` berbasis FID), sinkronisasi registrasi perangkat, dan deduplikasi persisten.
- `lib/features/auth/` — Modul autentikasi & manajemen sesi.
- `lib/features/reports/` — Modul pelaporan offline, kamera/galeri, EXIF GPS, pemilih titik lokasi interaktif (`flutter_map` + OpenStreetMap) & fallback manual, kompresi foto (≤ 2 MB), dan SQLite per akun.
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

## Backend FastAPI dan MySQL 8.4 lokal

Dari root proyek, jalankan PowerShell dengan Docker Desktop dalam mode Linux containers.

```powershell
Set-Location backend
if (!(Test-Path .env)) {
    $config = Get-Content .env.example -Raw
    foreach ($key in 'MYSQL_PASSWORD', 'MYSQL_ROOT_PASSWORD', 'ASPAL_JWT_SECRET') {
        $bytes = New-Object byte[] 32
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($bytes)
        $rng.Dispose()
        $value = [BitConverter]::ToString($bytes).Replace('-', '')
        $config = $config.Replace("$key=", "$key=$value")
    }
    Set-Content -LiteralPath .env -Value $config -Encoding ascii
}
docker compose up -d --build
docker compose ps
Invoke-RestMethod http://localhost:8000/health
```

Untuk instalasi yang sudah memiliki `.env`, cocokkan nama variabel dengan `.env.example` dan gunakan password volume MySQL yang sudah ada. API menunggu MySQL, menerapkan Alembic (`0004_device_notifications`), lalu mendengarkan pada loopback port 8000. MySQL hanya tersedia di jaringan Compose. Volume MySQL dan media bertahan setelah `docker compose down`. Service `media_cleanup` memeriksa file berusia minimal 24 jam terhadap database setiap hari, dan service `notification_worker` memproses antrean `notification_outbox` untuk mengirim FCM otomatis.

### Konfigurasi Environment & Firebase Admin SDK (FCM Otomatis)

Backend tetap dapat berjalan normal dengan `ASPAL_FCM_ENABLED=false` (default pada `.env.example`) tanpa kredensial Firebase. Untuk mengaktifkan pengiriman push notification otomatis:

1. Buka Firebase Console untuk project `notifikasi-2411522037` → **Project Settings** → **Service accounts** → **Generate new private key**.
2. Simpan file JSON yang diunduh sebagai `backend/secrets/firebase-service-account.json` (folder `backend/secrets/` sudah diabaikan oleh `.gitignore` dan `.dockerignore` agar kunci privat tidak masuk repository maupun Docker image).
3. Atur variabel berikut pada `backend/.env`:
   ```env
   ASPAL_FCM_ENABLED=true
   ASPAL_FIREBASE_PROJECT_ID=notifikasi-2411522037
   ASPAL_FIREBASE_CREDENTIALS_PATH=/run/secrets/firebase-service-account.json
   ASPAL_FCM_WORKER_POLL_INTERVAL_SECONDS=2.0
   ```
4. Mulai ulang Compose agar container `api` dan `notification_worker` membaca konfigurasi baru:
   ```powershell
   Set-Location backend
   docker compose up -d --build
   docker compose logs -f notification_worker
   ```

### Panduan Pengujian End-to-End Dua Akun & Dua HP Android

Untuk menguji perpindahan proyek Firebase, perbarui APK dengan `install -r` dan pertahankan data aplikasi. Buka aplikasi saat online agar SDK mendaftarkan instalasi ke proyek aktif. Backend memperbarui FID untuk perangkat dan akun tersebut saat menerima `PUT /me/devices`.

1. Jalankan backend Docker (`mysql`, `api`, `media_cleanup`, `notification_worker`) dan pastikan `Invoke-RestMethod http://localhost:8000/health` mengembalikan `status: ok`.
2. Hubungkan HP A dan HP B via USB dan jalankan `adb -s <SERIAL> reverse tcp:8000 tcp:8000` untuk masing-masing perangkat.
3. Build dan pasang aplikasi debug yang mengarah ke API lokal:
   ```powershell
   flutter build apk --debug --dart-define=API_BASE_URL=http://127.0.0.1:8000/api/v1
   adb -s <SERIAL_HP_A> install -r build\app\outputs\flutter-apk\app-debug.apk
   adb -s <SERIAL_HP_B> install -r build\app\outputs\flutter-apk\app-debug.apk
   ```
4. Login di **HP A** dengan Akun A dan di **HP B** dengan Akun B (pastikan izin notifikasi Android 13+ diizinkan).
5. Di **HP A**, buat dan kirim satu laporan kerusakan jalan hingga berstatus `TERKIRIM`.
6. Di **HP B**, buka Timeline, pilih laporan dari Akun A, lalu kirim tindak lanjut baru (mis. kondisi `SEDANG_DIPERBAIKI`).
7. Verifikasi **HP A** menerima notifikasi otomatis berjudul **Tindak Lanjut Baru** pada kondisi *foreground*, *background*, maupun *terminated* tanpa mengirim manual dari Firebase Console, dan mengetuk notifikasi langsung membuka detail laporan terkait.
8. Uji kondisi *offline* (buat tindak lanjut saat offline pada HP B → notifikasi baru terkirim setelah HP B kembali online dan sinkronisasi selesai), pastikan notifikasi lokal sinkronisasi FR-16 tetap muncul, dan periksa tidak ada notifikasi ganda ketika polling FR-28 berjalan.

### Kontrak untuk Flutter

Skema request, response dan parameter tersedia di [OpenAPI v1](docs/openapi_v1.yaml) dan `/openapi.json` pada server. Base URL emulator Android adalah `http://10.0.2.2:8000/api/v1`. Untuk perangkat USB gunakan `adb reverse tcp:8000 tcp:8000` dan base URL `http://127.0.0.1:8000/api/v1`.

- Gunakan `/auth/me` (GET/PATCH) dan `/auth/password` (PATCH). Kirim Bearer access token ke endpoint privat dan saat mengunduh gambar, termasuk media timeline. Respons error berisi `code` dan `message`.
- Unggah multipart dengan field teks `data` berisi JSON dan file `photo` (wajib pada laporan, opsional pada tindak lanjut). Gunakan UUID klien yang sama saat retry. Payload sama mengembalikan receipt 201 dengan server ID yang sama. Payload berbeda untuk UUID yang sama pada akun tersebut menghasilkan 409.
- Kirim `created_at` saat pencatatan dalam ISO 8601 UTC atau dengan offset. `synced_at` pada receipt adalah waktu server. `gps_accuracy` opsional dalam meter. Foto JPEG/PNG maksimal 2.000.000 byte. URL media sudah diawali `/api/v1/` dan di-resolve terhadap origin.
- Halaman memakai `items` dan `next_cursor`, dengan `limit` 1 sampai 10. Pertahankan filter dan akun untuk cursor berikutnya. Untuk delta `/me/followup-updates`, simpan cursor setelah seluruh event berhasil diproses. Halaman kosong dapat mengembalikan cursor sebelumnya.
- Untuk suite pengujian, arahkan `ASPAL_DATABASE_URL` ke MySQL 8.4 dengan database uji terisolasi bernama `aspal_test_*`, lalu jalankan `python -m alembic upgrade head`. Gunakan tiga database uji terpisah untuk `ASPAL_TEST_DATABASE_URL`, `ASPAL_B5C_TEST_MYSQL_URL`, dan `ASPAL_B5D_TEST_MYSQL_URL`. Fixture modul dapat membuat ulang tabel. Setel `ASPAL_MEDIA_DIR` ke direktori sementara dan jalankan `python -m pytest -q -rfs` dari `backend`.
