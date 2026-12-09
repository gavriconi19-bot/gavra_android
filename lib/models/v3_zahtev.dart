import '../utils/v3_belgrade_time.dart';

class V3Zahtev {
  final String id;
  final String putnikId;
  final DateTime datum;
  final String grad;
  final String trazeniPolazakAt;
  final String status; // 'obrada', 'odobreno', 'alternativa', 'otkazano', 'odbijeno'
  final String? polazakAt;
  final bool koristiSekundarnu;
  final String? adresaIdOverride;
  final String? altVremePre;
  final String? altVremePosle;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final String? createdBy;
  final String? updatedBy;
  final DateTime? scheduledAt;
  final DateTime? alternativaOfferedAt;
  final bool mestoPonuda;

  V3Zahtev({
    required this.id,
    required this.putnikId,
    required this.datum,
    required this.grad,
    required this.trazeniPolazakAt,
    this.status = 'obrada',
    this.polazakAt,
    this.koristiSekundarnu = false,
    this.adresaIdOverride,
    this.altVremePre,
    this.altVremePosle,
    this.createdAt,
    this.updatedAt,
    this.createdBy,
    this.updatedBy,
    this.scheduledAt,
    this.alternativaOfferedAt,
    this.mestoPonuda = false,
  });

  factory V3Zahtev.fromJson(Map<String, dynamic> json) {
    final putnikId = (json['created_by'] as String?) ?? '';

    return V3Zahtev(
      id: json['id'] as String? ?? '',
      putnikId: putnikId,
      datum: V3BelgradeTime.parseDatum(json['datum']) ?? V3BelgradeTime.today(),
      grad: json['grad'] as String? ?? '',
      trazeniPolazakAt: json['trazeni_polazak_at'] as String? ?? '',
      status: json['status'] as String? ?? 'obrada',
      polazakAt: json['polazak_at'] as String?,
      koristiSekundarnu: json['koristi_sekundarnu'] as bool? ?? false,
      adresaIdOverride: json['adresa_override_id'] as String?,
      altVremePre: json['alternativa_pre_at'] as String?,
      altVremePosle: json['alternativa_posle_at'] as String?,
      createdAt: V3BelgradeTime.parseTs(json['created_at'] as String?),
      updatedAt: V3BelgradeTime.parseTs(json['updated_at'] as String?),
      createdBy: json['created_by'] as String?,
      updatedBy: json['updated_by'] as String?,
      scheduledAt: V3BelgradeTime.parseTs(json['scheduled_at'] as String?),
      alternativaOfferedAt: V3BelgradeTime.parseTs(json['alternativa_offered_at'] as String?),
      mestoPonuda: json['mesto_ponuda'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() {
    final effectiveCreatedBy =
        (createdBy != null && createdBy!.isNotEmpty) ? createdBy : (putnikId.isNotEmpty ? putnikId : null);

    return {
      if (id.isNotEmpty) 'id': id,
      'datum': V3BelgradeTime.parseIsoDatePart(datum.toIso8601String()),
      'grad': grad,
      'trazeni_polazak_at': trazeniPolazakAt.isEmpty ? null : trazeniPolazakAt,
      'status': status,
      'polazak_at': polazakAt,
      'koristi_sekundarnu': koristiSekundarnu,
      'adresa_override_id': adresaIdOverride,
      'alternativa_pre_at': altVremePre,
      'alternativa_posle_at': altVremePosle,
      if (effectiveCreatedBy != null) 'created_by': effectiveCreatedBy,
    };
  }
}
