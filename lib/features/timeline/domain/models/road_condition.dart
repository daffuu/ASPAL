enum RoadCondition {
  masihRusak('MASIH_RUSAK', 'Masih Rusak'),
  sedangDiperbaiki('SEDANG_DIPERBAIKI', 'Sedang Diperbaiki'),
  sudahDiperbaiki('SUDAH_DIPERBAIKI', 'Sudah Diperbaiki');

  const RoadCondition(this.databaseValue, this.label);

  final String databaseValue;
  final String label;

  static RoadCondition fromDatabase(String value) {
    for (final condition in values) {
      if (condition.databaseValue == value) return condition;
    }
    throw FormatException('Kondisi jalan tidak valid: $value');
  }

  // PRD: laporan tanpa tindak lanjut berstatus awal MASIH_RUSAK.
  static RoadCondition fromDatabaseOrDefault(String? value) =>
      value == null ? RoadCondition.masihRusak : fromDatabase(value);
}
