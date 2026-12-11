# ASPAL (Aplikasi Survei Pelaporan Akses Lalu-lintas)

Aplikasi mobile **Flutter** berbasis *offline-first* untuk merekam laporan kerusakan infrastruktur jalan beserta foto dan koordinat GPS, menyimpannya secara lokal di perangkat, serta menyinkronkannya ke server saat koneksi tersedia.

## Prasyarat

- **Flutter SDK:** `^3.47.4` (Dart SDK `^3.13.3`)
- **Android Toolchain:** Android SDK (target minimal Android 8.0 / API 26+, JDK 17)
- **Perangkat / Emulator:** Perangkat Android fisik atau emulator Android untuk pengujian kamera, GPS, dan notifikasi lokal

## Struktur Utama Proyek

- `lib/main.dart`, `lib/app_modules.dart` — Entry point dan inisialisasi modul aplikasi (`AuthModule`, `ReportsModule`, `LocalNotificationService`).
- `lib/routes/app_routes.dart` — Konfigurasi rute aplikasi beserta *auth guard*.
- `lib/core/database/` — Konfigurasi SQLite (`AppDatabase`) dan migrasi skema (`migration_v1.dart`).
- `lib/core/notifications/` — Layanan notifikasi lokal Android (`flutter_local_notifications`).
- `lib/features/auth/` — Modul autentikasi & manajemen sesi (`domain`, `data`, `presentation`; saat ini menggunakan `MockAuthRemoteDataSource` untuk pengembangan lokal).
- `lib/features/reports/` — Modul pelaporan offline, kamera/galeri, GPS, kompresi foto (≤ 2 MB), SQLite per akun, dan peta lokasi (`flutter_map`).
- `lib/screens/` — Layar UI aktif (`HomeShell`, `DashboardTab`, `OfflineGeotaggingCamera`, `MyReportHistory`, `MyReportDetail`, `SettingsTab`, dll.) serta layar prototipe/legacy yang masih dipertahankan untuk dashboard.
- `test/` — Unit dan widget test untuk modul `auth`, `reports`, dan `core/notifications`.

## Setup & Menjalankan Aplikasi

1. Pastikan berada di direktori root proyek Flutter (`ASPAL/`):
   ```bash
   cd ASPAL
   ```
2. Periksa lingkungan Flutter dan selesaikan lisensi Android jika diminta:
   ```bash
   flutter doctor -v
   ```
3. Unduh seluruh dependensi:
   ```bash
   flutter pub get
   ```
4. Jalankan analisis statis dan seluruh pengujian:
   ```bash
   flutter analyze --no-pub
   flutter test --no-pub
   ```
5. Jalankan aplikasi pada perangkat atau emulator Android yang terhubung:
   ```bash
   flutter run
   ```

## Catatan Keamanan & Konfigurasi

- Jangan menyimpan *secret*, token produksi, atau kredensial database di dalam repository maupun `README.md`.
- Untuk pengujian lokal dengan `MockAuthRemoteDataSource`, akun *seed* pengembangan tersedia di `lib/features/auth/data/datasources/mock_auth_remote_data_source.dart` (khusus mode pengembangan/pengujian sebelum integrasi backend nyata).
