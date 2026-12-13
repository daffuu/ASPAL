# ASPAL (Aplikasi Survei Pelaporan Akses Lalu-lintas)

ASPAL adalah aplikasi Flutter Android berbasis *offline-first* untuk mencatat kerusakan infrastruktur jalan. Tab **Lapor** menyimpan draf per akun di SQLite. Tab **Riwayat** membaca laporan tersebut, termasuk saat perangkat offline.

## Enam modul ASPAL

| Modul | Kegunaan |
|---|---|
| Akun dan autentikasi | Registrasi, login, profil, dan sesi per pengguna. |
| Pelaporan offline | Simpan foto, GPS, EXIF, dan titik lokasi yang dikonfirmasi melalui peta OpenStreetMap. |
| Sinkronisasi latar belakang | Kirim antrean dengan WorkManager, percobaan ulang, dan sinkronisasi manual. |
| Riwayat dan status | Lihat draf, antrean, laporan terkirim, serta penyebab kegagalan. |
| Timeline | Jelajahi laporan publik dan baca data dalam cache saat offline. |
| Tindak lanjut | Perbarui kondisi jalan dan beri tahu pelapor melalui FCM otomatis dengan polling cadangan dan deduplikasi. |

Flutter menyimpan pekerjaan lapangan di SQLite agar pelapor tetap bisa bekerja ketika koneksi terputus. Saat online, aplikasi mengakses FastAPI melalui REST. Backend menyimpan data di MySQL dan media di volume Docker. Worker mengirim notifikasi dari outbox.

## Backend demonstrasi dan deployment

Alamat API produksi adalah https://aspal-unand.eastasia.cloudapp.azure.com/api/v1. Server demonstrasi Azure bersifat sementara dan ketersediaannya bergantung pada status VPS.

Pada VPS dengan Docker Compose, arahkan DNS ke VM dan buka TCP 80/443 untuk Caddy. Dari folder `backend`, siapkan `.env` dan kredensial FCM sesuai panduan di bawah. Tetapkan `ASPAL_DOMAIN=aspal-unand.eastasia.cloudapp.azure.com`, lalu jalankan:

```sh
docker compose -f docker-compose.yml -f docker-compose.production.yml --profile https config --quiet
docker compose -f docker-compose.yml -f docker-compose.production.yml --profile https up -d --build
```

Bangun APK dari root proyek:

```sh
flutter build apk --debug --dart-define=API_BASE_URL=https://aspal-unand.eastasia.cloudapp.azure.com/api/v1
```

## Anggota dan pembagian tugas

| Nama | NIM | Tugas |
|---|---|---|
| Zaki Alfurqani | 2411522015 | Akun dan autentikasi klien serta backend. |
| Hasyfi Zharfan Caniago | 2411522037 | Pelaporan offline, riwayat lokal, dan API laporan. |
| M. Ikhsan Pratama | 2411522038 | API client, sinkronisasi, fondasi backend dan infrastruktur HTTPS. |
| Daffa Valiant Hansen | 2411523004 | Timeline, tindak lanjut, dan API terkait. |

## Struktur proyek

- lib/ memuat UI, fitur, database lokal, sinkronisasi, dan notifikasi.
- android/ memuat konfigurasi Android dan Firebase.
- backend/ memuat API Python, worker, migrasi, konfigurasi Docker Compose, dan tes backend.
- test/ memuat tes Flutter. Kontrak HTTP tersedia di [OpenAPI](docs/openapi_v1.yaml).

## Setup Flutter & Android

1. Siapkan Flutter stable `3.47.4` (Dart `3.13.3`), JDK 17, Android SDK Platform 37, serta emulator atau perangkat Android API 26 ke atas.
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
4. Jalankan backend lokal sesuai bagian berikut, lalu buka aplikasi pada emulator:
   ```sh
   flutter devices
   flutter run -d <ID_EMULATOR> --dart-define=API_BASE_URL=http://10.0.2.2:8000/api/v1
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

### Pengujian backend

Untuk suite pengujian, arahkan `ASPAL_DATABASE_URL` ke MySQL 8.4 dengan database uji terisolasi bernama `aspal_test_*`, lalu jalankan `python -m alembic upgrade head`. Gunakan tiga database uji terpisah untuk `ASPAL_TEST_DATABASE_URL`, `ASPAL_B5C_TEST_MYSQL_URL`, dan `ASPAL_B5D_TEST_MYSQL_URL`. Fixture modul dapat membuat ulang tabel. Setel `ASPAL_MEDIA_DIR` ke direktori sementara dan jalankan `python -m pytest -q -rfs` dari `backend`.
