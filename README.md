# ASPAL

ASPAL (Aplikasi Survei Pelaporan Akses Lalu-lintas) adalah aplikasi Flutter Android untuk mencatat kerusakan jalan. Tab **Lapor** menyimpan draf per akun di SQLite. Tab **Riwayat** membaca laporan tersebut, termasuk saat perangkat offline.

## Mode pengembangan G0 — MOCK lokal

Saat aplikasi dijalankan, `AuthModule` memakai `MockAuthRemoteDataSource` di memori. Gunakan formulir **Daftar** untuk membuat akun uji dengan data fiktif. Registri akun mock hanya hidup selama proses aplikasi berjalan. Sesi perangkat memakai secure storage dan draf memakai SQLite. Setup ini dapat dijalankan tanpa konfigurasi server atau kunci API.

**Dasbor** menampilkan laporan contoh. Indikator online di header dapat diubah manual. **Kirim** pada laporan yang lengkap mengubah status lokal menjadi **Menunggu Sinyal**. Upload, timeline server, dan mock pada lapisan HTTP masih menunggu fase integrasi.

## Setup Android

1. Gunakan Flutter stable 3.47.4 dengan Dart 3.13.3 untuk mereproduksi baseline. Tambahkan direktori `bin` Flutter ke `PATH`.
2. Siapkan JDK 17 dan Android SDK dengan SDK Platform 36, Build-Tools 36.0.0, Platform-Tools, dan Command-line Tools. Dari direktori yang berisi `pubspec.yaml`, periksa SDK dan ambil dependensi sesuai `pubspec.lock`.

   ```sh
   flutter --version
   flutter doctor -v
   flutter pub get
   ```

3. Jika doctor melaporkan lisensi Android tertunda, jalankan `flutter doctor --android-licenses`, tinjau lisensinya, lalu periksa kembali dengan `flutter doctor -v`.
4. Hubungkan perangkat Android dengan USB debugging dan izinkan koneksi dari komputer, atau nyalakan emulator melalui Device Manager. Cari ID Android, lalu ganti `ID_ANDROID` pada perintah berikut dengan ID tersebut.

   ```sh
   flutter devices
   flutter run -d ID_ANDROID
   ```

## Menjalankan pengujian

Dari root proyek, jalankan analisis statis, test laporan, lalu seluruh suite (auth dan laporan). Unit test dan widget test berjalan di komputer pengembang. Test penyimpanan memakai SQLite melalui `sqflite_common_ffi`.

```sh
flutter analyze
flutter test test/features/reports
flutter test
```

Untuk cek manual di Android, daftar dengan akun uji, lalu buka sebuah kartu **Dasbor** dan kembali. Di tab **Lapor**, simpan draf yang belum lengkap. Buka **Riwayat**, pilih filter **Draft**, lalu buka kembali draf setelah aplikasi ditutup dan dijalankan ulang dengan sesi yang sama. Lengkapi foto, kategori, dan koordinat, lalu tekan **Kirim**. Laporan seharusnya berpindah ke **Menunggu Sinyal** dan terkunci untuk pengeditan.

## Baseline G0 — 11 Desember 2026

`flutter doctor -v` mendeteksi Flutter stable 3.47.4 dan Dart 3.13.3 pada Windows. Pemeriksaan toolchain Android mencapai batas waktu 4 menit 30 detik, sehingga status lisensi SDK belum terverifikasi. Doctor juga melaporkan Visual Studio untuk build desktop Windows belum terpasang. `adb devices -l` tidak menampilkan target Android. Skenario manual di atas belum dijalankan pada perangkat.

Pada branch `hasyfi`, commit `736f733`, `flutter pub get` berhasil dengan `pubspec.lock` yang sama. Analyzer bersih. Seluruh 28 test target laporan lulus, termasuk membuka kembali SQLite dan memeriksa isolasi akun. Seluruh 89 test klien lulus. Widget test peta mencatat HTTP 400 untuk tile OSM. Tampilan tile pada perangkat masih perlu diuji.

Saat menelusuri Dasbor, mulai dari `HomeShell` → `DashboardTab`. Kartu membaca data contoh dari `lib/data/report_repository.dart` dan membuka `/detail`, yang memakai `DetailScreen` di `lib/screens/merged_riwayat_screen.dart`. Untuk menelusuri draf pengguna, buka tab **Riwayat** yang memakai `MyReportHistory` dan repository SQLite di `features/reports`.
