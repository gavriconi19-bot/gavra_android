import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../globals.dart';
import '../../models/v3_dug.dart';
import '../../models/v3_finansije.dart';
import '../../utils/v3_belgrade_time.dart';
import '../../utils/v3_putnik_id_resolver.dart';
import '../../utils/v3_uuid_utils.dart';
import '../realtime/v3_master_realtime_manager.dart';
import 'repositories/v3_finansije_repository.dart';

/// Status naplate putnika za konkretnu vožnju/mesec.
enum V3NaplataStatus {
  nemaUplate,
  potpunoPlacen,
}

enum V3SaldoStatus {
  minus,
  nula,
  plus,
}

class V3SaldoInfo {
  final V3SaldoStatus status;
  final double dug;
  final double visak;

  const V3SaldoInfo({
    required this.status,
    required this.dug,
    required this.visak,
  });
}

class V3NaplataInfo {
  final V3NaplataStatus status;
  final double ukupanIznos;
  final double poslednjaDopuna;
  final double dug;
  final double visak;
  final DateTime? paidAt;
  final String? paidBy;
  final DateTime? updatedAt;
  final String? updatedBy;
  final DateTime? uplataAt;

  /// Da li postoji bilo kakva uplata.
  bool get imaUplatu => ukupanIznos > 0.009;

  /// Da li je dug u potpunosti izmiren.
  bool get isPaid => status == V3NaplataStatus.potpunoPlacen;

  const V3NaplataInfo({
    required this.status,
    required this.ukupanIznos,
    required this.poslednjaDopuna,
    this.dug = 0.0,
    this.visak = 0.0,
    this.paidAt,
    this.paidBy,
    this.updatedAt,
    this.updatedBy,
    this.uplataAt,
  });
}

class V3FinansijeService {
  V3FinansijeService._();
  static const Uuid _uuid = Uuid();
  static const String _nenaplaceneVoznjeKey = 'nenaplacene_voznje_json';
  static const String _realizovaneVoznjeKey = 'realizovane_voznje_json';
  static const String _otkazaneVoznjeKey = 'otkazane_voznje_json';
  static const String _uplateKey = 'uplate_json';

  // Parse memoizacija: iste *_json liste (identitet objekta) se parsiraju
  // po jednom — bez ovoga svaki putnik card/servis ponovo mapira cele nizove
  // pri svakom build-u (~2.4MB ugnježdenog JSON-a po ekranu). Expando drži
  // slab referencu — kad red dobije novi JSON objekat (cache replace),
  // stari zapis sam odlazi u GC.
  static final Expando<List<Map<String, dynamic>>> _nenaplaceneParseCache =
      Expando('v3_fin_nenaplacene');
  static final Expando<List<Map<String, dynamic>>> _realizovaneParseCache =
      Expando('v3_fin_realizovane');
  static final Expando<List<Map<String, dynamic>>> _otkazaneParseCache =
      Expando('v3_fin_otkazane');
  static final Expando<List<Map<String, dynamic>>> _uplateParseCache =
      Expando('v3_fin_uplate');

  // Isti princip, nivo iznad: izvedene vrednosti se vezuju za identitet
  // mapa/listi iz keša — parse datumskih stringova i gradnja model-lista
  // se ne ponavljaju pri svakom rebuild-u ekrana.
  static final Expando<DateTime> _uplataVremeCache =
      Expando('v3_fin_uplata_vreme');
  static final Expando<DateTime> _createdAtParseCache =
      Expando('v3_fin_created_at');
  static final Expando<List<V3Uplata>> _uplateModelCache =
      Expando('v3_fin_uplate_model');
  static final Expando<
          List<({DateTime datum, String? pokupljenBy, String? grad, String? vreme})>>
      _realizovaneModelCache = Expando('v3_fin_realizovane_model');
  static final V3FinansijeRepository _repo = V3FinansijeRepository();
  static final Set<String> _mesecnaNaplataLocks = <String>{};

  static bool _isPoDanuTip(String tip) {
    final normalized = tip.trim().toLowerCase();
    return normalized == 'radnik' || normalized == 'ucenik';
  }

  /// Pouzdan lookup putnika: putniciCache → case-insensitive → authCache (mapiran).
  static Map<String, dynamic> _lookupPutnikData(String putnikId) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return const <String, dynamic>{};

    final rm = V3MasterRealtimeManager.instance;
    final fromPutnici = rm.putniciCache[putnik] ??
        rm.putniciCache[putnik.toLowerCase()] ??
        rm.putniciCache.entries
            .where((e) => e.key.toLowerCase() == putnik.toLowerCase())
            .map((e) => e.value)
            .firstOrNull;
    if (fromPutnici != null && fromPutnici.isNotEmpty) {
      return fromPutnici;
    }

    final fromAuth = rm.authCache[putnik] ??
        rm.authCache[putnik.toLowerCase()] ??
        rm.authCache.entries.where((e) => e.key.toLowerCase() == putnik.toLowerCase()).map((e) => e.value).firstOrNull;
    if (fromAuth == null || fromAuth.isEmpty) return const <String, dynamic>{};

    // Mapiraj auth shape → putnik shape (tip / cene).
    return <String, dynamic>{
      'id': fromAuth['id'],
      'ime_prezime': fromAuth['ime'],
      'tip_putnika': fromAuth['tip'],
      'tip': fromAuth['tip'],
      'cena_po_danu': fromAuth['cena_po_danu'],
      'cena_po_pokupljenju': fromAuth['cena_po_pokupljenju'],
    };
  }

  /// Rešava tip putnika + da li je model po danu (radnik/učenik).
  /// [tipOverride] ima prioritet (npr. sa kartice putnika gde je tip već poznat).
  /// Fallback: ako tip fali u kešu a postoji samo cena_po_danu > 0 → po-danu model.
  static ({String tip, bool isPoDanu}) _resolveTipIModel(
    String putnikId, {
    String? tipOverride,
  }) {
    final override = (tipOverride ?? '').trim().toLowerCase();
    if (override.isNotEmpty) {
      return (tip: override, isPoDanu: _isPoDanuTip(override));
    }

    final putnikData = _lookupPutnikData(putnikId);
    final tip = (putnikData['tip_putnika']?.toString() ?? putnikData['tip']?.toString() ?? '').trim().toLowerCase();
    if (_isPoDanuTip(tip)) {
      return (tip: tip, isPoDanu: true);
    }
    if (tip.isNotEmpty) {
      return (tip: tip, isPoDanu: false);
    }

    // Tip nije u kešu — heuristika po cenama (radnik ima samo cenu po danu).
    final cenaPoDanu = (putnikData['cena_po_danu'] as num?)?.toDouble() ?? 0.0;
    final cenaPoPokupljenju = (putnikData['cena_po_pokupljenju'] as num?)?.toDouble() ?? 0.0;
    if (cenaPoDanu > 0.009 && cenaPoPokupljenju <= 0.009) {
      return (tip: 'radnik', isPoDanu: true);
    }
    return (tip: tip, isPoDanu: false);
  }

  static double _cenaZaTip({
    required String tip,
    required double cenaPoDanu,
    required double cenaPoPokupljenju,
  }) {
    return _isPoDanuTip(tip) ? cenaPoDanu : cenaPoPokupljenju;
  }

  static int? _parseInternalInt(dynamic val) {
    if (val == null) return null;
    if (val is num) return val.toInt();
    if (val is String) return int.tryParse(val);
    return null;
  }

  static String _masterKategorija() => 'operativna_naplata';

  static String _getLockKey(String putnikId, int mesec, int godina) =>
      'finansije_master:${putnikId.trim().toLowerCase()}:$mesec:$godina';

  static bool _isMesecnaEvidencija(Map<String, dynamic> row) {
    final tip = (row['tip']?.toString() ?? '').toLowerCase();
    if (tip != 'prihod') return false;
    final kategorija = (row['kategorija']?.toString() ?? '').toLowerCase();
    return kategorija == _masterKategorija() || kategorija == 'operativna_realizacija';
  }

  static DateTime _createdAtOrEpoch(Map<String, dynamic> row) {
    final cached = _createdAtParseCache[row];
    if (cached != null) return cached;
    final dt = V3BelgradeTime.parseTs(row['created_at']?.toString()) ?? DateTime.fromMillisecondsSinceEpoch(0);
    _createdAtParseCache[row] = dt;
    return dt;
  }

  /// Stvarno vreme naplate iz uplate_json stavke.
  /// `datum` je kalendarski dan (često date-only → 00:00), `naplatio_at` je timestamptz.
  static DateTime? _uplataVreme(Map<String, dynamic> uplata) {
    final cached = _uplataVremeCache[uplata];
    if (cached != null) return cached;
    final dt = V3BelgradeTime.parseTs(uplata['naplatio_at']?.toString()) ??
        V3BelgradeTime.parseTs(uplata['datum']?.toString()) ??
        V3BelgradeTime.parseDatum(uplata['datum']);
    if (dt != null) _uplataVremeCache[uplata] = dt;
    return dt;
  }

  static DateTime? _naplacenoAt(Map<String, dynamic> row) {
    return _readLastUplata(row) ?? V3BelgradeTime.parseTs(row['updated_at']?.toString());
  }

  static DateTime? _readLastUplata(Map<String, dynamic> row) {
    final uplate = _readUplate(row);
    if (uplate.isEmpty) return null;
    DateTime? latest;
    for (final uplata in uplate) {
      final dt = _uplataVreme(uplata);
      if (dt == null) continue;
      if (latest == null || dt.isAfter(latest)) latest = dt;
    }
    return latest;
  }

  /// Iznos poslednje pojedinačne uplate, izveden isključivo iz uplate_json.
  static double _readPosledjaDopuna(Map<String, dynamic> row) {
    final uplate = _readUplate(row);
    if (uplate.isEmpty) return 0.0;
    Map<String, dynamic>? last;
    DateTime? latest;
    for (final uplata in uplate) {
      final dt = _uplataVreme(uplata);
      if (last == null || (dt != null && (latest == null || dt.isAfter(latest)))) {
        last = uplata;
        latest = dt;
      }
    }
    return (last?['iznos'] as num?)?.toDouble() ?? 0.0;
  }

  /// Ukupan iznos svih uplata iz uplate_json (jedini izvor istine).
  static double _getUkupanIznosUplata(Map<String, dynamic> row) {
    final uplate = _readUplate(row);
    if (uplate.isEmpty) return 0.0;
    return uplate.fold<double>(0.0, (sum, u) => sum + ((u['iznos'] as num?)?.toDouble() ?? 0.0));
  }

  /// Ko je poslednji uplatio, izvedeno isključivo iz uplate_json.
  static String? _getNaplatioBy(Map<String, dynamic> row) {
    final uplate = _readUplate(row);
    if (uplate.isEmpty) return null;
    Map<String, dynamic>? last;
    DateTime? latest;
    for (final uplata in uplate) {
      final dt = _uplataVreme(uplata);
      if (last == null || (dt != null && (latest == null || dt.isAfter(latest)))) {
        last = uplata;
        latest = dt;
      }
    }
    final naplatioBy = last?['naplatio_by']?.toString().trim();
    return naplatioBy?.isEmpty ?? true ? null : naplatioBy;
  }

  static void _sortByCreatedAtDesc(List<Map<String, dynamic>> rows) {
    rows.sort((a, b) => _createdAtOrEpoch(b).compareTo(_createdAtOrEpoch(a)));
  }

  static double _resolveCenaZaPutnik(String putnikId, {String? fallbackTip}) {
    final putnik = _lookupPutnikData(putnikId);
    final tip =
        (putnik['tip_putnika']?.toString() ?? putnik['tip']?.toString() ?? fallbackTip ?? '').trim().toLowerCase();
    final cenaPoDanu = (putnik['cena_po_danu'] as num?)?.toDouble() ?? 0.0;
    final cenaPoPokupljenju = (putnik['cena_po_pokupljenju'] as num?)?.toDouble() ?? 0.0;
    return _cenaZaTip(
      tip: tip,
      cenaPoDanu: cenaPoDanu,
      cenaPoPokupljenju: cenaPoPokupljenju,
    );
  }

  static Future<void> freezeLegacyNenaplaceneWithOldCena({
    required String putnikId,
    required double oldCena,
    required double newCena,
  }) async {
    final safePutnikId = putnikId.trim().toLowerCase();
    if (safePutnikId.isEmpty) return;
    if (oldCena <= 0.009) return;
    if ((oldCena - newCena).abs() <= 0.009) return;

    final nowIso = V3BelgradeTime.nowIsoUtc();
    final targets = _naplataRows().where((row) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != safePutnikId) return false;
      return (row['tip']?.toString().trim().toLowerCase() ?? '') == 'prihod';
    }).toList(growable: false);

    for (final row in targets) {
      final rowId = (row['id']?.toString() ?? '').trim();
      if (rowId.isEmpty) continue;

      final currentNenaplacene = _readNenaplaceneVoznje(row);
      if (currentNenaplacene.isEmpty) continue;

      var changed = false;
      final updatedNenaplacene = currentNenaplacene.map((stavka) {
        final cena = (stavka['cena'] as num?)?.toDouble() ?? 0.0;
        if (cena > 0.009) return stavka;

        changed = true;
        return {
          ...stavka,
          'cena': oldCena,
        };
      }).toList(growable: false);

      if (!changed) continue;

      final updated = await _repo.updateByIdReturning(rowId, {
        _nenaplaceneVoznjeKey: updatedNenaplacene,
        'updated_at': nowIso,
      });
      V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', updated);
    }
  }

  static String _resolveOperativnaStavkaId({
    required String putnikId,
    required DateTime datum,
    required String operativnaId,
    required bool isPoDanu,
  }) {
    final safeOperativnaId = operativnaId.trim();
    if (safeOperativnaId.isNotEmpty) return safeOperativnaId;
    if (isPoDanu) {
      final danIso = V3BelgradeTime.toIsoDate(datum);
      return 'auto:${putnikId.trim().toLowerCase()}:$danIso';
    }
    return 'auto:${_uuid.v4()}';
  }

  static List<Map<String, dynamic>> _readNenaplaceneVoznje(Map<String, dynamic> row) {
    final raw = row[_nenaplaceneVoznjeKey];
    if (raw is List) {
      final cached = _nenaplaceneParseCache[raw];
      if (cached != null) return cached;
    }
    final result = <Map<String, dynamic>>[];

    try {
      Iterable<dynamic> src;
      if (raw is List) {
        src = raw;
      } else if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return result;
        src = decoded;
      } else {
        return result;
      }

      for (final item in src) {
        if (item is! Map) continue;
        final operativnaId = (item['operativna_id']?.toString() ?? '').trim();
        final datum = item['datum']?.toString();
        final cena = (item['cena'] as num?)?.toDouble() ?? 0.0;
        if (operativnaId.isEmpty || datum == null || datum.isEmpty) continue;
        result.add({
          'operativna_id': operativnaId,
          'datum': datum,
          'cena': cena,
        });
      }
    } catch (_) {
      return result;
    }

    result.sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));
    if (raw is List) _nenaplaceneParseCache[raw] = result;
    return result;
  }

  static List<Map<String, dynamic>> _appendNenaplacenaVoznja({
    required List<Map<String, dynamic>> stavke,
    required String operativnaId,
    required DateTime datum,
    required double cena,
  }) {
    final safeOperativnaId = operativnaId.trim();
    if (safeOperativnaId.isEmpty) return stavke;
    if (stavke.any((s) => (s['operativna_id']?.toString() ?? '').trim() == safeOperativnaId)) {
      return stavke;
    }

    final updated = List<Map<String, dynamic>>.from(stavke);
    updated.add({
      'operativna_id': safeOperativnaId,
      'datum': V3BelgradeTime.toIsoDate(datum),
      'cena': cena,
    });
    updated.sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));
    return updated;
  }

  static bool _containsNenaplacenaForDay({
    required List<Map<String, dynamic>> stavke,
    required DateTime datum,
  }) {
    final targetDay = V3BelgradeTime.toIsoDate(datum);
    if (targetDay.isEmpty) return false;
    return stavke.any((stavka) {
      final stavkaDay = V3BelgradeTime.parseIsoDatePart(stavka['datum']?.toString() ?? '');
      return stavkaDay == targetDay;
    });
  }

  static ({double dug, double visak}) _rawDugIVIsakZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    var dug = 0.0;
    var visak = 0.0;

    for (final row in _naplataRowsForPutnikMesec(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    )) {
      for (final stavka in _readNenaplaceneVoznje(row)) {
        dug += (stavka['cena'] as num?)?.toDouble() ?? 0.0;
      }
      visak += _readVisak(row);
    }

    return (dug: dug, visak: visak);
  }

  static double _pendingPrenetiVisakZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final hasRowForTarget = _naplataRowsForPutnikMesec(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    ).isNotEmpty;
    if (!hasRowForTarget) return 0.0;

    final prethodniRed = _findPrethodniRedSaVisakom(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    );
    if (prethodniRed == null) return 0.0;

    final prenetiVisak = _readVisak(prethodniRed);
    if (prenetiVisak <= 0.009) return 0.0;

    return prenetiVisak;
  }

  static ({double dug, double visak}) _resolveDugIVIsakSaPrenosom({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final raw = _rawDugIVIsakZaMesec(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    );
    final pendingPrenos = _pendingPrenetiVisakZaMesec(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    );
    if (pendingPrenos <= 0.009) {
      return raw;
    }

    final pokriceDuga = pendingPrenos >= raw.dug ? raw.dug : pendingPrenos;
    final dug = (raw.dug - pokriceDuga).clamp(0.0, double.infinity).toDouble();
    final visak = raw.visak + (pendingPrenos - pokriceDuga);
    return (dug: dug, visak: visak);
  }

  /// Iznos trenutnog "viška" (kredita/preplate) na master redu, koji se troši
  /// pre nego što se generiše nova stavka duga za narednu vožnju.
  static double _readVisak(Map<String, dynamic> row) => (row['visak_iznos'] as num?)?.toDouble() ?? 0.0;

  static double _readPrenetiUlaz(Map<String, dynamic> row) => (row['preneti_visak_ulaz'] as num?)?.toDouble() ?? 0.0;

  static double _readPrenetiIzlaz(Map<String, dynamic> row) => (row['preneti_visak_izlaz'] as num?)?.toDouble() ?? 0.0;

  static double _rawPrenetiUlazZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    var ulaz = 0.0;
    for (final row in _naplataRowsForPutnikMesec(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    )) {
      ulaz += _readPrenetiUlaz(row);
    }
    return ulaz;
  }

  static double _rawPrenetiIzlazZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    var izlaz = 0.0;
    for (final row in _naplataRowsForPutnikMesec(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    )) {
      izlaz += _readPrenetiIzlaz(row);
    }
    return izlaz;
  }

  /// Višak prenet U mesec: sačuvani ulaz + pending prenos sa prethodnog reda.
  static double getPrenetiVisakUlazZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0.0;
    return _rawPrenetiUlazZaMesec(putnikId: putnik, godina: godina, mesec: mesec) +
        _pendingPrenetiVisakZaMesec(putnikId: putnik, godina: godina, mesec: mesec);
  }

  /// Višak već prenet IZ meseca u kasniji mesec.
  static double getPrenetiVisakIzlazZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0.0;
    return _rawPrenetiIzlazZaMesec(putnikId: putnik, godina: godina, mesec: mesec);
  }

  /// Stvarna vrednost vožnji za mesec (stabilna pre i posle permanentnog prenosa).
  ///
  /// `obaveza = uplaceno - visak + dug + prenetiUlaz - prenetiIzlaz`
  static double getMesecnaObaveza({
    required String putnikId,
    required int godina,
    required int mesec,
    required double uplaceno,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0.0;

    final resolved = _resolveDugIVIsakSaPrenosom(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );
    final ulaz = getPrenetiVisakUlazZaMesec(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );
    final izlaz = getPrenetiVisakIzlazZaMesec(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );

    return (uplaceno - resolved.visak + resolved.dug + ulaz - izlaz).clamp(0.0, double.infinity).toDouble();
  }

  /// Hronološki prethodni mesec sa master redom (isti izvor kao prenos pri upisu).
  static ({int godina, int mesec})? getPrethodniMesecSaPodacima({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return null;
    final prethodni = _findPrethodniRed(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );
    if (prethodni == null) return null;
    final g = _parseInternalInt(prethodni['godina']);
    final m = _parseInternalInt(prethodni['mesec']);
    if (g == null || m == null) return null;
    return (godina: g, mesec: m);
  }

  /// Neto prenos u mesec: ulazni višak minus dug na prethodnom mesecu sa podacima.
  static double getPrenosIznosZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0.0;

    final ulaz = getPrenetiVisakUlazZaMesec(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );

    final prev = getPrethodniMesecSaPodacima(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );
    final prethodniDug = prev == null
        ? 0.0
        : getNenaplacenIznosForPutnik(
            putnikId: putnik,
            godina: prev.godina,
            mesec: prev.mesec,
          );

    return ulaz - prethodniDug;
  }

  /// Rezultat trošenja nenaplaćenih stavki nakon uplate: preostale nenaplaćene
  /// stavke i eventualan "preostatak" uplate koji nije mogao da se iskoristi
  /// (jer je iznos veći od svih nenaplaćenih vožnji) — taj preostatak postaje
  /// višak/kredit, umesto da se izgubi.
  ///
  /// Delimična uplata (manja od cene prve stavke) umanjuje cenu te stavke;
  /// ne odbacuje se novac dok dug postoji.
  static ({List<Map<String, dynamic>> stavke, double preostalo}) _consumeNenaplaceneVoznje({
    required List<Map<String, dynamic>> stavke,
    required double uplacenIznos,
    required double defaultCena,
  }) {
    var preostalo = uplacenIznos;
    final queue = List<Map<String, dynamic>>.from(stavke)
      ..sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));

    while (queue.isNotEmpty && preostalo > 0.009) {
      final first = Map<String, dynamic>.from(queue.first);
      final rawCena = (first['cena'] as num?)?.toDouble() ?? 0.0;
      final cenaStavke = rawCena > 0.009 ? rawCena : defaultCena;
      if (cenaStavke <= 0.009) break;

      if (preostalo + 0.009 >= cenaStavke) {
        // Puna otplata stavke
        preostalo -= cenaStavke;
        queue.removeAt(0);
        continue;
      }

      // Delimična uplata: smanji preostalu cenu stavke, ne gubi novac.
      first['cena'] = cenaStavke - preostalo;
      queue[0] = first;
      preostalo = 0;
      break;
    }

    // preostalo > 0 samo kada su sve stavke pokrivene → postaje visak_iznos.
    return (stavke: queue, preostalo: preostalo);
  }

  static Iterable<Map<String, dynamic>> _naplataRows() {
    final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
    return cache.where(_isMesecnaEvidencija);
  }

  static Iterable<Map<String, dynamic>> _naplataRowsForPutnikMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    return _naplataRows().where((row) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnikId.trim().toLowerCase()) return false;
      final rowGodina = _parseInternalInt(row['godina']);
      final rowMesec = _parseInternalInt(row['mesec']);
      return rowGodina == godina && rowMesec == mesec;
    });
  }

  /// Vraca sve troškove za trenutni mesec iz cache-a (v3_finansije)
  static List<V3Trosak> getTroskoviMesec({int? mesec, int? godina}) {
    final now = V3BelgradeTime.now();
    final m = mesec ?? now.month;
    final g = godina ?? now.year;
    final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije');
    return cache.values
        .where((r) => r['tip'] == 'rashod' && r['mesec'] == m && r['godina'] == g)
        .map((r) => V3Trosak.fromJson(r))
        .toList()
      ..sort((a, b) => (b.createdAt ?? V3BelgradeTime.now()).compareTo(a.createdAt ?? V3BelgradeTime.now()));
  }

  /// Dodaje novi trošak u bazu (Fire and Forget)
  static Future<void> addTrosak(V3Trosak trosak) async {
    try {
      final row = await _repo.insertReturning(trosak.toJson());
      V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', row);
    } catch (e) {
      debugPrint('[V3FinansijeService] addTrosak error: $e');
    }
  }

  static V3NaplataInfo? resolveNaplataInfo({
    required String putnikId,
    required DateTime datumRef,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return null;

    final mesec = datumRef.month;
    final godina = datumRef.year;

    final candidates = _naplataRowsForPutnikMesec(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    ).toList();
    if (candidates.isEmpty) return null;

    _sortByCreatedAtDesc(candidates);
    final latest = candidates.first;
    final saldo = resolveSaldoInfoForPeriod(
      putnikId: putnik,
      godina: godina,
      mesec: mesec,
    );

    // Ukupan iznos se izvodi isključivo iz uplate_json (jedini izvor istine).
    final ukupanIznos = _getUkupanIznosUplata(latest);
    final poslednjaDopuna = _readPosledjaDopuna(latest);

    return V3NaplataInfo(
      status: _resolveNaplataStatus(latest),
      ukupanIznos: ukupanIznos,
      poslednjaDopuna: poslednjaDopuna,
      dug: saldo.dug,
      visak: saldo.visak,
      paidAt: _naplacenoAt(latest),
      paidBy: _getNaplatioBy(latest),
      updatedAt: V3BelgradeTime.parseTs(latest['updated_at']?.toString()),
      updatedBy: latest['updated_by']?.toString(),
      uplataAt: _readLastUplata(latest),
    );
  }

  static V3NaplataInfo? getLatestNaplataForPutnik(String putnikId) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return null;

    DateTime? latestUplataDatum;
    Map<String, dynamic>? latestUplata;
    Map<String, dynamic>? latestRow;

    for (final row in _naplataRows()) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnik.toLowerCase()) continue;

      final uplate = _readUplate(row);
      if (uplate.isEmpty) continue;

      for (final uplata in uplate) {
        final datum = _uplataVreme(uplata);
        if (datum == null) continue;
        if (latestUplataDatum == null || datum.isAfter(latestUplataDatum)) {
          latestUplataDatum = datum;
          latestUplata = uplata;
          latestRow = row;
        }
      }
    }

    if (latestUplata == null || latestRow == null) return null;

    final godina = _parseInternalInt(latestRow['godina']);
    final mesec = _parseInternalInt(latestRow['mesec']);
    final saldo = (godina != null && mesec != null)
        ? resolveSaldoInfoForPeriod(
            putnikId: putnik,
            godina: godina,
            mesec: mesec,
          )
        : const V3SaldoInfo(status: V3SaldoStatus.nula, dug: 0.0, visak: 0.0);

    final ukupanIznos = _getUkupanIznosUplata(latestRow);
    final poslednjaDopuna = (latestUplata['iznos'] as num?)?.toDouble() ?? 0.0;

    return V3NaplataInfo(
      status: _resolveNaplataStatus(latestRow),
      ukupanIznos: ukupanIznos,
      poslednjaDopuna: poslednjaDopuna,
      dug: saldo.dug,
      visak: saldo.visak,
      paidAt: latestUplataDatum,
      paidBy: latestUplata['naplatio_by']?.toString(),
      updatedAt: V3BelgradeTime.parseTs(latestRow['updated_at']?.toString()),
      updatedBy: latestRow['updated_by']?.toString(),
      uplataAt: latestUplataDatum,
    );
  }

  static ({int brojVoznji, double ukupanIznos}) getNaplataSummaryForPutnik({
    required String putnikId,
    int? godina,
    int? mesec,
    String? tipPutnika,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return (brojVoznji: 0, ukupanIznos: 0.0);

    final naplataRows = _naplataRows().where((row) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnik.toLowerCase()) return false;
      if (godina != null) {
        final rowGodina = _parseInternalInt(row['godina']);
        if (rowGodina != godina) return false;
      }
      if (mesec != null) {
        final rowMesec = _parseInternalInt(row['mesec']);
        if (rowMesec != mesec) return false;
      }
      return true;
    });

    // Tip mora biti pouzdan: radnik/učenik se naplaćuju PO DANU (jedna
    // naplativa jedinica po kalendarskom danu), ne po svakom pokupljanju.
    // Bez ispravnog tipa, 2 vožnje istog dana (BC+VS) bi se brojale kao 2.
    final resolved = _resolveTipIModel(putnik, tipOverride: tipPutnika);
    return _naplataSummaryIzRedova(naplataRows, isPoDanu: resolved.isPoDanu);
  }

  /// Zbirka naplate nad već filtriranim redovima meseca — koriste i
  /// [getNaplataSummaryForPutnik] i [getDugovi] (indeksirana varijanta).
  static ({int brojVoznji, double ukupanIznos}) _naplataSummaryIzRedova(
    Iterable<Map<String, dynamic>> naplataRows, {
    required bool isPoDanu,
  }) {
    var ukupanIznos = 0.0;

    // Brojanje preko SVIH redova meseca (ne po redu pa zbir): race trigger/app
    // često pravi 2 reda.
    // Faza 1 JSON-only: skalar broj_voznji se više ne čita (legacy deprecated).
    final uniqueDani = <String>{};
    final uniqueOperativna = <String>{};
    var brojBezId = 0;
    var brojNenaplacenihStavki = 0;

    void _addDan(String? rawDatum) {
      final dan = V3BelgradeTime.parseIsoDatePart(rawDatum ?? '');
      if (dan.isNotEmpty) uniqueDani.add(dan);
    }

    for (final row in naplataRows) {
      ukupanIznos += _getUkupanIznosUplata(row);
      final nena = _readNenaplaceneVoznje(row);
      brojNenaplacenihStavki += nena.length;

      // Za po-danu model i nena ulazi u union dana (arhiva može biti nepotpuna).
      if (isPoDanu) {
        for (final s in nena) {
          _addDan(s['datum']?.toString());
        }
      }

      final voznje = _readRealizovaneVoznje(row);
      for (final v in voznje) {
        if (isPoDanu) {
          _addDan(v['datum']?.toString());
        } else {
          final id = (v['operativna_id']?.toString() ?? '').trim();
          if (id.isNotEmpty) {
            uniqueOperativna.add(id);
          } else {
            brojBezId++;
          }
        }
      }
    }

    // Po danu: unique kalendarski dani (BC+VS isti dan = 1 naplativa jedinica).
    // Po vožnji: unique operativna_id, max sa brojem nena stavki.
    final int brojVoznji;
    if (isPoDanu) {
      brojVoznji = uniqueDani.length;
    } else {
      final brojVoznjiRealizacija = uniqueOperativna.length + brojBezId;
      brojVoznji = brojVoznjiRealizacija > brojNenaplacenihStavki ? brojVoznjiRealizacija : brojNenaplacenihStavki;
    }

    return (brojVoznji: brojVoznji, ukupanIznos: ukupanIznos);
  }

  /// Vraća stvarni nenaplaćeni iznos (dug) za putnika u zadatom periodu,
  /// izveden iz istorijskih cena po vožnji sačuvanih u nenaplacene_voznje_json.
  ///
  /// Ovo je precizniji izvor za dug od "brojVoznji * trenutnaCena", јер свакa
  /// ставка чува цену која је била важећа у тренутку пokuplјања те воžње.
  /// Ако се цена путника промени током месеца, овај обрачун остаје исправан.
  static double getNenaplacenIznosForPutnik({
    required String putnikId,
    int? godina,
    int? mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0.0;

    if (godina != null && mesec != null) {
      final resolved = _resolveDugIVIsakSaPrenosom(
        putnikId: putnik,
        godina: godina,
        mesec: mesec,
      );
      return resolved.dug;
    }

    final naplataRows = _naplataRows().where((row) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnik.toLowerCase()) return false;
      if (godina != null) {
        final rowGodina = _parseInternalInt(row['godina']);
        if (rowGodina != godina) return false;
      }
      if (mesec != null) {
        final rowMesec = _parseInternalInt(row['mesec']);
        if (rowMesec != mesec) return false;
      }
      return true;
    });

    var ukupno = 0.0;
    for (final row in naplataRows) {
      for (final stavka in _readNenaplaceneVoznje(row)) {
        ukupno += (stavka['cena'] as num?)?.toDouble() ?? 0.0;
      }
    }
    return ukupno;
  }

  /// Vraća број преосталих ненаплаћених воžњи (ставки) за путника у периоду.
  /// Свакa ставка у ненaplacене_voznje_json одговара једној воžњи (или једном
  /// дану за тип радник/ученик, поšto се за тај модел додаје само једна
  /// ставка по дану). Ово је прецизнији броjaч од "бројВожњи - уплаћено/цена",
  /// јер се не ослања на просечну/тренутну цену.
  static int getNenaplacenBrojVoznjiForPutnik({
    required String putnikId,
    int? godina,
    int? mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0;

    final naplataRows = _naplataRows().where((row) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnik.toLowerCase()) return false;
      if (godina != null) {
        final rowGodina = _parseInternalInt(row['godina']);
        if (rowGodina != godina) return false;
      }
      if (mesec != null) {
        final rowMesec = _parseInternalInt(row['mesec']);
        if (rowMesec != mesec) return false;
      }
      return true;
    });

    var ukupno = 0;
    for (final row in naplataRows) {
      ukupno += _readNenaplaceneVoznje(row).length;
    }
    return ukupno;
  }

  /// Vraća укпан "вишак" (кредит/преплату) за путника у задатом периоду —
  /// новац који је уплаћен унапред, а још није искоришћен на ниједну воžњу.
  static double getVisakIznosForPutnik({
    required String putnikId,
    int? godina,
    int? mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return 0.0;

    if (godina != null && mesec != null) {
      final resolved = _resolveDugIVIsakSaPrenosom(
        putnikId: putnik,
        godina: godina,
        mesec: mesec,
      );
      return resolved.visak;
    }

    final naplataRows = _naplataRows().where((row) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnik.toLowerCase()) return false;
      if (godina != null) {
        final rowGodina = _parseInternalInt(row['godina']);
        if (rowGodina != godina) return false;
      }
      if (mesec != null) {
        final rowMesec = _parseInternalInt(row['mesec']);
        if (rowMesec != mesec) return false;
      }
      return true;
    });

    var ukupno = 0.0;
    for (final row in naplataRows) {
      ukupno += _readVisak(row);
    }
    return ukupno;
  }

  static V3SaldoInfo resolveSaldoInfoForPeriod({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final dug = getNenaplacenIznosForPutnik(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    );
    final visak = getVisakIznosForPutnik(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    );

    if (dug > 0.009) {
      return V3SaldoInfo(status: V3SaldoStatus.minus, dug: dug, visak: visak);
    }
    if (visak > 0.009) {
      return V3SaldoInfo(status: V3SaldoStatus.plus, dug: dug, visak: visak);
    }
    return V3SaldoInfo(status: V3SaldoStatus.nula, dug: dug, visak: visak);
  }

  static V3SaldoInfo resolveSaldoInfo({
    required String putnikId,
    required DateTime datumRef,
  }) {
    return resolveSaldoInfoForPeriod(
      putnikId: putnikId,
      godina: datumRef.year,
      mesec: datumRef.month,
    );
  }

  /// Ukupan (neto) saldo putnika kroz sve mesece evidencije:
  /// Σ visak_iznos minus Σ nenaplaćenih stavki. Pozitivan rezultat znači
  /// kredit/preplatu, negativan dug — nezavisno od meseca vožnje.
  static V3SaldoInfo resolveSaldoInfoUkupno({required String putnikId}) {
    final neto =
        getVisakIznosForPutnik(putnikId: putnikId) - getNenaplacenIznosForPutnik(putnikId: putnikId);
    if (neto < -0.009) {
      return V3SaldoInfo(status: V3SaldoStatus.minus, dug: -neto, visak: 0.0);
    }
    if (neto > 0.009) {
      return V3SaldoInfo(status: V3SaldoStatus.plus, dug: 0.0, visak: neto);
    }
    return const V3SaldoInfo(status: V3SaldoStatus.nula, dug: 0.0, visak: 0.0);
  }

  /// Da li za putnika postoji mesečna evidencija za (godina, mesec).
  static bool imaEvidencijuZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return false;
    return _naplataRowsForPutnikMesec(putnikId: putnik, godina: godina, mesec: mesec).isNotEmpty;
  }

  /// Pronalazi hronološki poslednji master red za putnika STROGO pre
  /// zadatog (godina, mesec) — koristi se za prenos viška u novi mesec.
  static Map<String, dynamic>? _findPrethodniRed({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final target = godina * 12 + mesec;
    Map<String, dynamic>? best;
    var bestKey = -1;
    for (final row in _naplataRows()) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnikId.trim().toLowerCase()) continue;
      final rG = _parseInternalInt(row['godina']);
      final rM = _parseInternalInt(row['mesec']);
      if (rG == null || rM == null) continue;
      final key = rG * 12 + rM;
      if (key >= target) continue;
      if (key > bestKey) {
        bestKey = key;
        best = row;
        continue;
      }

      if (key == bestKey && best != null) {
        final currentVisak = _readVisak(row);
        final bestVisak = _readVisak(best);
        if (currentVisak > bestVisak + 0.009) {
          best = row;
          continue;
        }

        if ((currentVisak - bestVisak).abs() <= 0.009) {
          final currentCreatedAt = _createdAtOrEpoch(row);
          final bestCreatedAt = _createdAtOrEpoch(best);
          if (currentCreatedAt.isAfter(bestCreatedAt)) {
            best = row;
          }
        }
      }
    }
    return best;
  }

  /// Hronološki poslednji prethodni master red koji JOŠ UVEK nosi višak —
  /// višak "preskače" mesece bez kredita (npr. uplata za jul uneta tek u
  /// avgustu ostane zaglavljena na julskom redu ako bi se gledao samo
  /// neposredno prethodni mesec) i prenosi se u prvi mesec sa aktivnošću.
  static Map<String, dynamic>? _findPrethodniRedSaVisakom({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final lower = putnikId.trim().toLowerCase();
    final rows = _naplataRows().where(
      (row) => (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase() == lower,
    );
    return _prethodniRedSaVisakomIzRedova(rows, godina * 12 + mesec);
  }

  /// Isti kriterijum izbora kao [_findPrethodniRedSaVisakom], ali nad već
  /// filtriranim redovima jednog putnika (indeksirana varijanta za getDugovi).
  /// [target] je monthKey oblika `godina * 12 + mesec`.
  static Map<String, dynamic>? _prethodniRedSaVisakomIzRedova(
    Iterable<Map<String, dynamic>> rows,
    int target,
  ) {
    Map<String, dynamic>? best;
    var bestKey = -1;
    for (final row in rows) {
      final rG = _parseInternalInt(row['godina']);
      final rM = _parseInternalInt(row['mesec']);
      if (rG == null || rM == null) continue;
      final key = rG * 12 + rM;
      if (key >= target) continue;
      if (_readVisak(row) <= 0.009) continue;
      if (key > bestKey) {
        bestKey = key;
        best = row;
        continue;
      }
      if (key == bestKey && best != null) {
        final currentVisak = _readVisak(row);
        final bestVisak = _readVisak(best);
        if (currentVisak > bestVisak + 0.009) {
          best = row;
          continue;
        }
        if ((currentVisak - bestVisak).abs() <= 0.009) {
          final currentCreatedAt = _createdAtOrEpoch(row);
          final bestCreatedAt = _createdAtOrEpoch(best);
          if (currentCreatedAt.isAfter(bestCreatedAt)) {
            best = row;
          }
        }
      }
    }
    return best;
  }

  static Future<Map<String, dynamic>> _primeniPrenetiVisakNaPostojeciRed({
    required String putnikId,
    required int godina,
    required int mesec,
    required Map<String, dynamic> tekuciRed,
    required double defaultCena,
  }) async {
    final prethodniRed = _findPrethodniRedSaVisakom(
      putnikId: putnikId,
      godina: godina,
      mesec: mesec,
    );
    if (prethodniRed == null) return tekuciRed;

    final prenetiVisak = _readVisak(prethodniRed);
    if (prenetiVisak <= 0.009) return tekuciRed;

    final tekuciId = (tekuciRed['id']?.toString() ?? '').trim();
    final prethodniId = (prethodniRed['id']?.toString() ?? '').trim();
    if (tekuciId.isEmpty || prethodniId.isEmpty) return tekuciRed;

    final trenutneNenaplacene = _readNenaplaceneVoznje(tekuciRed);
    final potrosenoNaDug = _consumeNenaplaceneVoznje(
      stavke: trenutneNenaplacene,
      uplacenIznos: prenetiVisak,
      defaultCena: defaultCena,
    );

    final noviVisakTekuci = _readVisak(tekuciRed) + potrosenoNaDug.preostalo;
    final noviUlazTekuci = _readPrenetiUlaz(tekuciRed) + prenetiVisak;
    final noviIzlazPrethodni = _readPrenetiIzlaz(prethodniRed) + prenetiVisak;
    final nowIso = V3BelgradeTime.nowIsoUtc();

    final azuriranTekuci = await _repo.updateByIdReturning(tekuciId, {
      _nenaplaceneVoznjeKey: potrosenoNaDug.stavke,
      'visak_iznos': noviVisakTekuci,
      'preneti_visak_ulaz': noviUlazTekuci,
      'updated_at': nowIso,
    });

    final azuriranPrethodni = await _repo.updateByIdReturning(prethodniId, {
      'visak_iznos': 0,
      'preneti_visak_izlaz': noviIzlazPrethodni,
      'updated_at': nowIso,
    });

    V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', azuriranTekuci);
    V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', azuriranPrethodni);

    return azuriranTekuci;
  }

  static Future<void> evidentirajRealizacijuPriPokupljanju({
    required String putnikId,
    required String tipPutnika,
    required DateTime datum,
    String? operativnaId,
    String? evidentiraoBy,
    String? pokupljenAt,
    String? dodaoBy,
    String? azuriraoBy,
    String? grad,
    String? vreme,
  }) async {
    final safePutnikId = putnikId.trim();
    if (safePutnikId.isEmpty) return;

    final tip = tipPutnika.trim().toLowerCase();
    if (tip == 'vozac') return;

    final isPoDanu = _isPoDanuTip(tip);
    final safeOperativnaId = (operativnaId ?? '').trim();

    final lockKey = '${_getLockKey(safePutnikId, datum.month, datum.year)}:pokupljanje';
    if (_mesecnaNaplataLocks.contains(lockKey)) {
      debugPrint('[V3FinansijeService] evidentirajRealizacijuPriPokupljanju skipped (lock): $lockKey');
      throw StateError('Evidencija pokupljanja je već u toku, sačekajte trenutak.');
    }
    _mesecnaNaplataLocks.add(lockKey);

    final cenaVoznje = _resolveCenaZaPutnik(safePutnikId, fallbackTip: tip);

    try {
      // Do 2 pokusaja: ako master red nastane u trci sa DB triggerom
      // (unique index na putnik+mesec+godina), osvezi kes iz baze i upisi
      // na postojeci red umesto da nastane duplikat.
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          await _evidentirajRealizacijuPriPokupljanjuOnce(
            safePutnikId: safePutnikId,
            isPoDanu: isPoDanu,
            safeOperativnaId: safeOperativnaId,
            datum: datum,
            cenaVoznje: cenaVoznje,
          );
          return;
        } on PostgrestException catch (e) {
          if (e.code != '23505' || attempt == 1) rethrow;
          await _refreshMesecnaEvidencijaIzBaze(
            putnikId: safePutnikId,
            mesec: datum.month,
            godina: datum.year,
          );
        }
      }
    } finally {
      _mesecnaNaplataLocks.remove(lockKey);
    }
  }

  static Future<void> _refreshMesecnaEvidencijaIzBaze({
    required String putnikId,
    required int mesec,
    required int godina,
  }) async {
    try {
      final rows = await _repo.fetchMesecnaEvidencija(
        putnikId: putnikId,
        mesec: mesec,
        godina: godina,
      );
      for (final row in rows) {
        V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', row);
      }
    } catch (e) {
      debugPrint('[V3FinansijeService] refreshMesecnaEvidencija error: $e');
    }
  }

  static Future<void> _evidentirajRealizacijuPriPokupljanjuOnce({
    required String safePutnikId,
    required bool isPoDanu,
    required String safeOperativnaId,
    required DateTime datum,
    required double cenaVoznje,
  }) async {
    final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
    {
      // 1. Pronađi postojeći master red za ovaj mesec
      final existingMesecna = cache.where((row) {
        final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
        if (rPutnikId != safePutnikId.toLowerCase()) return false;
        final rG = _parseInternalInt(row['godina']);
        final rM = _parseInternalInt(row['mesec']);
        if (rG != datum.year || rM != datum.month) return false;
        // Smatramo ga master redom ako se podudaraju putnik i mesec/godina
        return (row['tip']?.toString().toLowerCase() ?? '') == 'prihod';
      }).toList();

      if (existingMesecna.isNotEmpty) {
        _sortByCreatedAtDesc(existingMesecna);
        var latest = existingMesecna.first;
        final latestId = (latest['id'] ?? '').toString();

        latest = await _primeniPrenetiVisakNaPostojeciRed(
          putnikId: safePutnikId,
          godina: datum.year,
          mesec: datum.month,
          tekuciRed: latest,
          defaultCena: cenaVoznje,
        );

        if (isPoDanu) {
          final danIso = V3BelgradeTime.toIsoDate(datum);
          final opCache = V3MasterRealtimeManager.instance.getCache('v3_operativna_nedelja');
          final vecVozioDanas = opCache.values.any((r) {
            final rPutnikId = V3PutnikIdResolver.fromRow(r).trim().toLowerCase();
            if (rPutnikId != safePutnikId.toLowerCase()) return false;

            final rDanIso = V3BelgradeTime.parseIsoDatePart(r['datum']?.toString() ?? '');
            if (rDanIso != danIso) return false;

            if (r['pokupljen_at'] == null) return false;

            // Trenutna operativna stavka ne tretira se kao "već vozio danas",
            // inače bi prvo pokupljanje dana bilo preskočeno.
            if (safeOperativnaId.isNotEmpty) {
              final rOperativnaId = (r['id']?.toString() ?? '').trim();
              if (rOperativnaId == safeOperativnaId) return false;
            }

            return true;
          });
          if (vecVozioDanas) return;
        }

        if (latestId.isNotEmpty) {
          final operativnaId = _resolveOperativnaStavkaId(
            putnikId: safePutnikId,
            datum: datum,
            operativnaId: safeOperativnaId,
            isPoDanu: isPoDanu,
          );
          final currentNenaplacene = _readNenaplaceneVoznje(latest);
          if (isPoDanu && _containsNenaplacenaForDay(stavke: currentNenaplacene, datum: datum)) {
            return;
          }
          // Prvo pokušaj da pokriješ cenu ove vožnje iz postojećeg viška
          // (kredita/preplate) pre nego što se doda nova stavka duga. Ako je
          // putnik već platio unapred, nova vožnja se ne tretira kao dug dok
          // god ima pokrića u višku.
          final trenutniVisak = _readVisak(latest);
          final preostalaCena = (cenaVoznje - trenutniVisak) > 0.009 ? cenaVoznje - trenutniVisak : 0.0;
          final noviVisak = (trenutniVisak - cenaVoznje) > 0.009 ? trenutniVisak - cenaVoznje : 0.0;

          final updatedNenaplacene = preostalaCena > 0.009
              ? _appendNenaplacenaVoznja(
                  stavke: currentNenaplacene,
                  operativnaId: operativnaId,
                  datum: datum,
                  cena: preostalaCena,
                )
              : currentNenaplacene;
          // NAPOMENA: Ovde se NE dodaje lažna "uplata" u uplate_json — vožnja se
          // evidentira kao NENAPLAĆENA (currentNenaplacene/updatedNenaplacene) i
          // stvarni zapis o uplati se pravi tek kada putnik zaista plati
          // (vidi sacuvajMesecnuNaplatu). Ranije se ovde dodavao lažni uplata
          // zapis sa vremenom pokupljanja, zbog čega je "vreme naplate" u UI-u
          // pogrešno prikazivalo isto vreme kao pokupljanje.
          //
          // realizovane_voznje_json se više ne popunjava ovde — održava je
          // database trigger v3_sync_realizovane_voznje_to_finansije.
          final updatePayload = <String, dynamic>{
            _nenaplaceneVoznjeKey: updatedNenaplacene,
            'visak_iznos': noviVisak,
            'updated_at': V3BelgradeTime.nowIsoUtc(),
          };
          final updated = await _repo.updateByIdReturning(latestId, updatePayload);
          V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', updated);
          return;
        }
      }

      // 2. Ako ne postoji red, kreiraj novi master red
      final operativnaId = _resolveOperativnaStavkaId(
        putnikId: safePutnikId,
        datum: datum,
        operativnaId: safeOperativnaId,
        isPoDanu: isPoDanu,
      );

      // Novi red se prvo upisuje sa punom cenom vožnje i bez prenosa, pa se
      // tek onda primenjuje preneti višak iz prethodnog meseca kroz
      // _primeniPrenetiVisakNaPostojeciRed (kreditira cilj pa prazni donora).
      // Obrnutim redosledom bi unique_violation na insertu (trka sa DB
      // triggerom koji pravi mesečni red) ostavila ispražnjenog donora bez
      // kreditiranog cilja — preneti višak bi se tiho izgubio.
      final row = await _repo.insertReturning({
        'naziv': 'Evidencija prevoza ${datum.month}/${datum.year}',
        'kategorija': _masterKategorija(),
        'tip': 'prihod',
        'iznos': 0,
        'putnik_v3_auth_id': safePutnikId,
        _nenaplaceneVoznjeKey: [
          {
            'operativna_id': operativnaId,
            'datum': V3BelgradeTime.toIsoDate(datum),
            'cena': cenaVoznje,
          }
        ],
        'visak_iznos': 0.0,
        'preneti_visak_ulaz': 0.0,
        'mesec': datum.month,
        'godina': datum.year,
      });
      V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', row);

      await _primeniPrenetiVisakNaPostojeciRed(
        putnikId: safePutnikId,
        godina: datum.year,
        mesec: datum.month,
        tekuciRed: row,
        defaultCena: cenaVoznje,
      );
    }
  }

  /// ISO datum (yyyy-MM-dd) naplate u Beogradskoj zoni. `naplatio_at` i
  /// `datum` se upisuju kao UTC timestamp — bez konverzije u Beograd naplate
  /// u prvom času posle ponoći upadaju na pogrešan dan.
  static String _danNaplateIso(Map<String, dynamic> uplata) {
    for (final key in const ['naplatio_at', 'datum']) {
      final raw = (uplata[key]?.toString() ?? '').trim();
      if (raw.isEmpty) continue;
      final dt = V3BelgradeTime.parseTs(raw);
      if (dt != null) return V3BelgradeTime.toIsoDate(dt);
      final iso = V3BelgradeTime.parseIsoDatePart(raw);
      if (iso.isNotEmpty) return iso;
    }
    return '';
  }

  /// Vraća ukupan pazar (naplaćeno) po vozaču za zadati dan, na osnovu
  /// uplate_json stavki čiji dan naplate (naplatio_at, ili datum ako
  /// naplatio_at nedostaje) odgovara zadatom danu. Ključ mape je vozacId
  /// (naplatio_by), vrednost je ukupan naplaćen iznos tog dana.
  static Map<String, double> getPazarPoVozacuZaDan(DateTime dan) {
    final result = <String, double>{};
    final datumIso = V3BelgradeTime.toIsoDate(dan);

    for (final row in _naplataRows()) {
      for (final uplata in _readUplate(row)) {
        final dayIso = _danNaplateIso(uplata);
        if (dayIso != datumIso) continue;

        final naplatioBy = (uplata['naplatio_by']?.toString() ?? '').trim();
        if (naplatioBy.isEmpty) continue;

        final iznos = (uplata['iznos'] as num?)?.toDouble() ?? 0.0;
        result[naplatioBy] = (result[naplatioBy] ?? 0.0) + iznos;
      }
    }

    return result;
  }

  /// Vraća pazar po danima za jednog vozača — ključ je ISO datum (yyyy-MM-dd)
  /// dana naplate (naplatio_at, ili datum ako naplatio_at nedostaje), vrednost
  /// je ukupan naplaćen iznos tog dana. Jedan prolaz kroz sve naplata redove.
  static Map<String, double> getPazarPoVozacuPoDanima(String vozacId) {
    final result = <String, double>{};
    final id = vozacId.trim();
    if (id.isEmpty) return result;

    for (final row in _naplataRows()) {
      for (final uplata in _readUplate(row)) {
        final naplatioBy = (uplata['naplatio_by']?.toString() ?? '').trim();
        if (naplatioBy != id) continue;

        final dayIso = _danNaplateIso(uplata);
        if (dayIso.isEmpty) continue;

        final iznos = (uplata['iznos'] as num?)?.toDouble() ?? 0.0;
        result[dayIso] = (result[dayIso] ?? 0.0) + iznos;
      }
    }

    return result;
  }

  /// Vraća ukupan dug za zadati dan — zbir nenaplaćenih vožnji (cena) čiji
  /// je datum jednak zadatom danu, samo za putnike tipa "dnevni" i
  /// "posiljka" (naplata po pokupljenju, pa dug postoji odmah istog dana).
  static double getDugZaDan(DateTime dan) {
    final rm = V3MasterRealtimeManager.instance;
    final datumIso = V3BelgradeTime.toIsoDate(dan);
    var ukupno = 0.0;

    for (final row in _naplataRows()) {
      final putnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim();
      if (putnikId.isEmpty) continue;

      final putnikData = rm.putniciCache[putnikId] ??
          rm.putniciCache.entries
              .where((e) => e.key.toLowerCase() == putnikId.toLowerCase())
              .map((e) => e.value)
              .firstOrNull;
      final tip = (putnikData?['tip_putnika'] as String? ?? '').toLowerCase();
      if (tip != 'dnevni' && tip != 'posiljka') continue;

      for (final stavka in _readNenaplaceneVoznje(row)) {
        final stavkaDan = V3BelgradeTime.parseIsoDatePart(stavka['datum']?.toString() ?? '');
        if (stavkaDan != datumIso) continue;
        ukupno += (stavka['cena'] as num?)?.toDouble() ?? 0.0;
      }
    }

    return ukupno;
  }

  /// Vraća sve naplate (uplate) koje je vozač naplatio na zadati dan, iz
  /// arhive v3_finansije (uplate_json). Svaka stavka sadrži: iznos,
  /// naplatio_at, putnik_v3_auth_id, naziv (fallback ime iz master reda).
  static List<Map<String, dynamic>> getNaplataRowsZaVozacaDan({
    required String vozacId,
    required DateTime dan,
  }) {
    final id = vozacId.trim();
    if (id.isEmpty) return <Map<String, dynamic>>[];
    final idLower = id.toLowerCase();
    final datumIso = V3BelgradeTime.toIsoDate(dan);

    final result = <Map<String, dynamic>>[];
    for (final row in _naplataRows()) {
      for (final uplata in _readUplate(row)) {
        final naplatioBy = (uplata['naplatio_by']?.toString() ?? '').trim().toLowerCase();
        if (naplatioBy != idLower) continue;

        final dayIso = _danNaplateIso(uplata);
        if (dayIso != datumIso) continue;

        result.add({
          ...uplata,
          'putnik_v3_auth_id': row['putnik_v3_auth_id']?.toString(),
          'naziv': row['naziv']?.toString(),
          'uplata_datum': uplata['datum']?.toString(),
          'updated_at': row['updated_at']?.toString(),
          'finansije_id': row['id']?.toString(),
        });
      }
    }

    result.sort((a, b) {
      final aDt = V3BelgradeTime.parseTs(a['naplatio_at']?.toString()) ?? V3BelgradeTime.now();
      final bDt = V3BelgradeTime.parseTs(b['naplatio_at']?.toString()) ?? V3BelgradeTime.now();
      return aDt.compareTo(bDt);
    });

    return result;
  }

  /// Vraća sve vožnje koje je vozač pokupio na zadati dan iz arhive v3_finansije.
  static List<Map<String, dynamic>> getPokupljeniPutniciZaVozacaDan({
    required String vozacId,
    required DateTime dan,
  }) {
    final id = vozacId.trim();
    if (id.isEmpty) return <Map<String, dynamic>>[];
    final idLower = id.toLowerCase();

    final datumIso = V3BelgradeTime.toIsoDate(dan);
    final result = <Map<String, dynamic>>[];
    final seenOperativnaIds = <String>{};

    for (final row in _naplataRows()) {
      final realizovane = _readRealizovaneVoznje(row);
      for (final voznja in realizovane) {
        final voznjaDatumIso = V3BelgradeTime.parseIsoDatePart(voznja['datum']?.toString() ?? '');
        final pokupljenAtIso = V3BelgradeTime.parseIsoDatePart(voznja['pokupljen_at']?.toString() ?? '');
        if (pokupljenAtIso != datumIso && voznjaDatumIso != datumIso) continue;
        final pokupljenBy = (voznja['pokupljen_by']?.toString() ?? '').trim().toLowerCase();
        if (pokupljenBy != idLower) continue;

        final operativnaId = (voznja['operativna_id']?.toString() ?? '').trim();
        if (operativnaId.isNotEmpty && !seenOperativnaIds.add(operativnaId)) continue;

        result.add({
          ...voznja,
          'putnik_v3_auth_id': row['putnik_v3_auth_id']?.toString(),
          'finansije_id': row['id']?.toString(),
        });
      }
    }

    // Fallback: ako arhiva realizovanih vožnji kasni/ne sadrži stavke,
    // preuzmi pokupljene vožnje direktno iz operativne cache za isti dan.
    final operCache = V3MasterRealtimeManager.instance.operativnaNedeljaCache.values;
    for (final operRow in operCache) {
      final pokupljenBy = (operRow['pokupljen_by']?.toString() ?? '').trim().toLowerCase();
      if (pokupljenBy != idLower) continue;

      final pokupljenAtIso = V3BelgradeTime.parseIsoDatePart(operRow['pokupljen_at']?.toString() ?? '');
      final operDatumIso = V3BelgradeTime.parseIsoDatePart(operRow['datum']?.toString() ?? '');
      if (pokupljenAtIso != datumIso && operDatumIso != datumIso) continue;

      final operativnaId = (operRow['id']?.toString() ?? '').trim();
      if (operativnaId.isNotEmpty && !seenOperativnaIds.add(operativnaId)) continue;

      result.add({
        'operativna_id': operativnaId,
        'datum': operRow['datum']?.toString(),
        'pokupljen_by': operRow['pokupljen_by']?.toString(),
        'pokupljen_at': operRow['pokupljen_at']?.toString(),
        'dodao_by': operRow['dodao_by']?.toString(),
        'azurirao_by': operRow['azurirao_by']?.toString(),
        'grad': operRow['grad']?.toString(),
        'vreme': operRow['vreme']?.toString(),
        'putnik_v3_auth_id': V3PutnikIdResolver.fromRow(operRow),
        'finansije_id': null,
      });
    }

    result.sort((a, b) {
      final aDt = V3BelgradeTime.parseTs(a['pokupljen_at']?.toString()) ?? _parseNenaplacenaDatumOrEpoch(a);
      final bDt = V3BelgradeTime.parseTs(b['pokupljen_at']?.toString()) ?? _parseNenaplacenaDatumOrEpoch(b);
      return aDt.compareTo(bDt);
    });

    return result;
  }

  /// Vraća све vožnje које је возаč uneо/azurirao на задати дан из arhive v3_finансие.
  static List<Map<String, dynamic>> getDodatiPutniciZaVozacaDan({
    required String vozacId,
    required DateTime dan,
  }) {
    final id = vozacId.trim();
    if (id.isEmpty) return <Map<String, dynamic>>[];

    final datumIso = V3BelgradeTime.toIsoDate(dan);
    final result = <Map<String, dynamic>>[];

    for (final row in _naplataRows()) {
      final realizovane = _readRealizovaneVoznje(row);
      for (final voznja in realizovane) {
        final voznjaDatumIso = V3BelgradeTime.parseIsoDatePart(voznja['datum']?.toString() ?? '');
        if (voznjaDatumIso != datumIso) continue;
        final dodaoBy = (voznja['dodao_by']?.toString() ?? '').trim();
        final azuriraoBy = (voznja['azurirao_by']?.toString() ?? '').trim();
        if (dodaoBy != id && azuriraoBy != id) continue;
        result.add({
          ...voznja,
          'putnik_v3_auth_id': row['putnik_v3_auth_id']?.toString(),
          'finansije_id': row['id']?.toString(),
        });
      }
    }

    return result;
  }

  /// Vraća све воžње које је возаč otkazao на задати дан из архиве v3_finансија.
  static List<Map<String, dynamic>> getOtkazaneVoznjeZaVozacaDan({
    required String vozacId,
    required DateTime dan,
  }) {
    final id = vozacId.trim();
    if (id.isEmpty) return <Map<String, dynamic>>[];

    final datumIso = V3BelgradeTime.toIsoDate(dan);
    final result = <Map<String, dynamic>>[];

    for (final row in _naplataRows()) {
      final otkazane = _readOtkazaneVoznje(row);
      for (final voznja in otkazane) {
        final voznjaDatumIso = V3BelgradeTime.parseIsoDatePart(voznja['datum']?.toString() ?? '');
        if (voznjaDatumIso != datumIso) continue;
        if ((voznja['otkazao_by']?.toString() ?? '').trim() != id) continue;
        result.add({
          ...voznja,
          'putnik_v3_auth_id': row['putnik_v3_auth_id']?.toString(),
          'finansije_id': row['id']?.toString(),
        });
      }
    }

    return result;
  }

  static Set<(int, int)> getNaplataMeseciForPutnik(String putnikId) {
    final putnik = putnikId.trim();
    if (putnik.isEmpty) return <(int, int)>{};
    final putnikLower = putnik.toLowerCase();

    final meseci = <(int, int)>{};
    final rows = _naplataRows();

    for (final row in rows) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != putnikLower) continue;
      final godina = _parseInternalInt(row['godina']);
      final mesec = _parseInternalInt(row['mesec']);
      if (godina == null || mesec == null) continue;
      if (mesec < 1 || mesec > 12) continue;
      meseci.add((godina, mesec));
    }

    return meseci;
  }

  /// Indeks "ko je pokupio putnika" po mesecu — lazy, samo ako neki period nema
  /// pokupljen_by u realizovanim vožnjama. lowerPid -> monthKey -> (vozacId, ime).
  /// Prvi red u iteraciji keša pobeđuje (isto kao raniji linearni scan po periodu).
  static Map<String, Map<int, (String, String)>> _buildPokupioIndex(
    V3MasterRealtimeManager rm,
  ) {
    final index = <String, Map<int, (String, String)>>{};
    for (final operRow in rm.operativnaNedeljaCache.values) {
      final pid = V3PutnikIdResolver.fromRow(operRow).trim().toLowerCase();
      if (pid.isEmpty) continue;
      final pokupljenBy = operRow['pokupljen_by']?.toString().trim();
      if (pokupljenBy == null || pokupljenBy.isEmpty) continue;
      final datum = V3BelgradeTime.parseDatum(operRow['datum']);
      if (datum == null) continue;
      final monthKey = datum.year * 12 + datum.month;
      final perPutnik = index.putIfAbsent(pid, () => <int, (String, String)>{});
      if (perPutnik.containsKey(monthKey)) continue;
      final vozacData = rm.vozaciCache[pokupljenBy];
      perPutnik[monthKey] = (pokupljenBy, vozacData?['ime_prezime']?.toString() ?? '');
    }
    return index;
  }

  static List<V3Dug> getDugovi() {
    final rm = V3MasterRealtimeManager.instance;
    final dugovi = <V3Dug>[];

    // Jedan prolaz: grupiši mesečne evidencije po (putnik, mesec). Ranija
    // varijanta je za SVAKI period ~10x skenirala celu v3_finansije keš
    // (nenaplacene/summary/preneti/obaveza) plus operativnu nedelju po periodu —
    // O(periodi x redovi) po rebuild-u, a rebuild se okida na svaki realtime
    // dogadjaj na v3_finansije/v3_auth. Ovde je O(redovi + periodi).
    final rowsByPutnik = <String, List<Map<String, dynamic>>>{}; // lowerPid -> svi redovi
    final rowsByPeriod = <String, Map<int, List<Map<String, dynamic>>>>{}; // lowerPid -> monthKey -> redovi
    final canonicalId = <String, String>{}; // lowerPid -> putnikId iz reda

    for (final row in _naplataRows()) {
      final pid = row['putnik_v3_auth_id']?.toString().trim() ?? '';
      final godina = _parseInternalInt(row['godina']);
      final mesec = _parseInternalInt(row['mesec']);
      if (pid.isEmpty || godina == null || mesec == null || mesec < 1 || mesec > 12) continue;
      final lower = pid.toLowerCase();
      final monthKey = godina * 12 + mesec;
      canonicalId.putIfAbsent(lower, () => pid);
      rowsByPutnik.putIfAbsent(lower, () => <Map<String, dynamic>>[]).add(row);
      rowsByPeriod
          .putIfAbsent(lower, () => <int, List<Map<String, dynamic>>>{})
          .putIfAbsent(monthKey, () => <Map<String, dynamic>>[])
          .add(row);
    }

    // Periode ne treba dodavati za putnike bez evidencije: bez ijednog reda u
    // mesecu dug je uvek 0 (rawDug=0, pending prenos zahteva postojeci red).

    // Indeks keševa po lower-id — _lookupPutnikData u linearnom fallback-u bi
    // skenirao ceo keš po periodu (obrisani putnici sa starim dugovima).
    final putniciByLower = <String, Map<String, dynamic>>{};
    for (final e in rm.putniciCache.entries) {
      putniciByLower.putIfAbsent(e.key.toLowerCase(), () => e.value);
    }
    final authByLower = <String, Map<String, dynamic>>{};
    for (final e in rm.authCache.entries) {
      authByLower.putIfAbsent(e.key.toLowerCase(), () => e.value);
    }

    Map<String, dynamic> lookupPutnik(String putnikId) {
      final p = putnikId.trim();
      if (p.isEmpty) return const <String, dynamic>{};
      final lower = p.toLowerCase();
      final fromPutnici = rm.putniciCache[p] ?? rm.putniciCache[lower] ?? putniciByLower[lower];
      if (fromPutnici != null && fromPutnici.isNotEmpty) return fromPutnici;
      final fromAuth = rm.authCache[p] ?? rm.authCache[lower] ?? authByLower[lower];
      if (fromAuth == null || fromAuth.isEmpty) return const <String, dynamic>{};
      return <String, dynamic>{
        'id': fromAuth['id'],
        'ime_prezime': fromAuth['ime'],
        'tip_putnika': fromAuth['tip'],
        'tip': fromAuth['tip'],
        'cena_po_danu': fromAuth['cena_po_danu'],
        'cena_po_pokupljenju': fromAuth['cena_po_pokupljenju'],
      };
    }

    Map<String, Map<int, (String, String)>>? pokupioIndex;

    for (final putnikEntry in rowsByPeriod.entries) {
      final putnikLower = putnikEntry.key;
      final putnikRows = rowsByPutnik[putnikLower] ?? const <Map<String, dynamic>>[];

      for (final periodEntry in putnikEntry.value.entries) {
        final monthKey = periodEntry.key;
        final godina = (monthKey - 1) ~/ 12;
        final mesec = monthKey - godina * 12;
        final monthRows = periodEntry.value;

        var putnikId = canonicalId[putnikLower] ?? putnikLower;
        final putnikData = lookupPutnik(putnikId);
        if (putnikData.isNotEmpty) {
          final cachedId = putnikData['id']?.toString().trim();
          if (cachedId != null && cachedId.isNotEmpty) putnikId = cachedId;
        }

        // Tip/model — isto kao _resolveTipIModel nad istim podacima.
        var tip = (putnikData['tip_putnika']?.toString() ?? putnikData['tip']?.toString() ?? '')
            .trim()
            .toLowerCase();
        var isPoDanu = _isPoDanuTip(tip);
        final cenaPoDanu = (putnikData['cena_po_danu'] as num?)?.toDouble() ?? 0.0;
        final cenaPoPokupljenju = (putnikData['cena_po_pokupljenju'] as num?)?.toDouble() ?? 0.0;
        if (tip.isEmpty) {
          if (cenaPoDanu > 0.009 && cenaPoPokupljenju <= 0.009) {
            tip = 'radnik';
            isPoDanu = true;
          }
        }
        if (tip.isEmpty) tip = 'dnevni';
        final cena = _cenaZaTip(
          tip: tip,
          cenaPoDanu: cenaPoDanu,
          cenaPoPokupljenju: cenaPoPokupljenju,
        );

        // Dug/visak/prenos — ekvivalent _resolveDugIVIsakSaPrenosom +
        // getPrenetiVisakUlaz/Izlaz, ali nad grupisanim redovima (bez rescan-a).
        var rawDug = 0.0;
        var rawVisak = 0.0;
        var ulaz = 0.0;
        var izlaz = 0.0;
        for (final row in monthRows) {
          for (final stavka in _readNenaplaceneVoznje(row)) {
            rawDug += (stavka['cena'] as num?)?.toDouble() ?? 0.0;
          }
          rawVisak += _readVisak(row);
          ulaz += _readPrenetiUlaz(row);
          izlaz += _readPrenetiIzlaz(row);
        }

        var pendingPrenos = 0.0;
        final prethodniRed = _prethodniRedSaVisakomIzRedova(putnikRows, monthKey);
        if (prethodniRed != null) {
          final prenetiVisak = _readVisak(prethodniRed);
          if (prenetiVisak > 0.009) pendingPrenos = prenetiVisak;
        }

        final pokriceDuga = pendingPrenos >= rawDug ? rawDug : pendingPrenos;
        final dugIznos = rawDug - pokriceDuga;
        if (dugIznos <= 0) continue;
        final visak = rawVisak + (pendingPrenos - pokriceDuga);

        final summary = _naplataSummaryIzRedova(monthRows, isPoDanu: isPoDanu);
        // Ne filtriramo po brojVoznji iz realizovanih — dug može postojati i kada
        // je arhiva realizovanih prazna/nepotpuna; tada koristimo broj nenaplaćenih.
        var brojVoznji = summary.brojVoznji;
        if (brojVoznji <= 0) {
          for (final row in monthRows) {
            brojVoznji += _readNenaplaceneVoznje(row).length;
          }
        }

        final naplateRows = List<Map<String, dynamic>>.from(monthRows)
          ..sort((a, b) => _createdAtOrEpoch(b).compareTo(_createdAtOrEpoch(a)));
        final latestNaplata = naplateRows.isNotEmpty ? naplateRows.first : null;
        final naplatioById = _getNaplatioBy(latestNaplata ?? <String, dynamic>{});
        final updatedById = latestNaplata?['updated_by']?.toString().trim();

        final vozacData = naplatioById != null ? rm.vozaciCache[naplatioById] : null;
        final vozacIme = vozacData?['ime_prezime']?.toString() ?? '';

        String pokupioVozacId = '';
        String pokupioVozacIme = '';
        if (latestNaplata != null) {
          final realizovane = _readRealizovaneVoznje(latestNaplata);
          for (final voznja in realizovane.reversed) {
            final pokupljenBy = voznja['pokupljen_by']?.toString().trim();
            if (pokupljenBy != null && pokupljenBy.isNotEmpty) {
              pokupioVozacId = pokupljenBy;
              final pokupioVozacData = rm.vozaciCache[pokupioVozacId];
              pokupioVozacIme = pokupioVozacData?['ime_prezime']?.toString() ?? '';
              break;
            }
          }
        }
        if (pokupioVozacId.isEmpty) {
          pokupioIndex ??= _buildPokupioIndex(rm);
          final hit = pokupioIndex[putnikLower]?[monthKey];
          if (hit != null) {
            pokupioVozacId = hit.$1;
            pokupioVozacIme = hit.$2;
          }
        }

        final uplaceno = summary.ukupanIznos;
        // Ista formula kao getMesecnaObaveza:
        // obaveza = uplaceno - visak + dug + prenetiUlaz - prenetiIzlaz.
        final ukupnaObaveza =
            (uplaceno - visak + dugIznos + (ulaz + pendingPrenos) - izlaz).clamp(0.0, double.infinity).toDouble();

        dugovi.add(
          V3Dug(
            id: '$putnikId:$godina:$mesec',
            putnikId: putnikId,
            imePrezime: putnikData['ime_prezime'] as String? ?? putnikData['ime'] as String? ?? 'Nepoznato',
            tipPutnika: tip,
            godina: godina,
            mesec: mesec,
            brojVoznji: brojVoznji,
            cena: cena,
            ukupnaObaveza: ukupnaObaveza,
            uplaceno: uplaceno,
            vozacId: naplatioById ?? '',
            vozacIme: vozacIme,
            pokupioVozacId: pokupioVozacId,
            pokupioVozacIme: pokupioVozacIme,
            datum: DateTime(godina, mesec, 1),
            pokupljenAt: null,
            iznos: dugIznos,
            placeno: dugIznos <= 0,
            createdAt: V3BelgradeTime.parseTs(latestNaplata?['created_at']?.toString()),
            naplacenoAt: _naplacenoAt(latestNaplata ?? <String, dynamic>{}),
            naplacenoBy: (naplatioById != null && naplatioById.isNotEmpty) ? naplatioById : null,
            updatedAt: V3BelgradeTime.parseTs(latestNaplata?['updated_at']?.toString()),
            updatedBy: (updatedById != null && updatedById.isNotEmpty) ? updatedById : null,
            finansijeNaziv: latestNaplata?['naziv']?.toString(),
            finansijeKategorija: latestNaplata?['kategorija']?.toString(),
          ),
        );
      }
    }

    dugovi.sort((a, b) {
      final byDate = b.datum.compareTo(a.datum);
      if (byDate != 0) return byDate;
      return b.iznos.compareTo(a.iznos);
    });
    return dugovi;
  }

  static Stream<List<V3Dug>> streamDugovi() => V3MasterRealtimeManager.instance.v3StreamFromRevisions(
        tables: ['v3_auth', 'v3_finansije'],
        build: () => getDugovi(),
      );

  static Future<void> sacuvajMesecnuNaplatu({
    required String putnikId,
    required String naplacenoBy,
    required double iznos,
    required int mesec,
    required int godina,
  }) async {
    final safePutnikId = putnikId.trim();
    if (safePutnikId.isEmpty) {
      throw ArgumentError('putnikId je obavezan.');
    }
    if (iznos <= 0) {
      throw ArgumentError('Iznos naplate mora biti veći od nule.');
    }

    final lockKey = '${_getLockKey(safePutnikId, mesec, godina)}:naplata';
    if (_mesecnaNaplataLocks.contains(lockKey)) {
      debugPrint('[V3FinansijeService] sacuvajMesecnuNaplatu skipped (lock): $lockKey');
      throw StateError('Naplata za ovog putnika je već u toku, sačekajte trenutak i pokušajte ponovo.');
    }
    _mesecnaNaplataLocks.add(lockKey);

    final now = V3BelgradeTime.now();
    final cenaVoznje = _resolveCenaZaPutnik(safePutnikId);
    final uplataStavka = <String, dynamic>{
      'uplata_id': 'upl:${_uuid.v4()}',
      'datum': V3BelgradeTime.toIsoUtc(now),
      'iznos': iznos,
      'naplatio_by': naplacenoBy,
      'naplatio_at': V3BelgradeTime.toIsoUtc(now),
    };

    try {
      // Brza putanja: fn_v3_mesecna_naplata radi ceo tok u 1 pozivu
      // (preneti visak -> consume nenaplacenih -> append uplata -> skalari
      // iz uplate_json), uz advisory lock po putnik+mesec koji zamenjuje
      // _mesecnaNaplataLocks + unique-race retry ispod. Legacy REST
      // putanja ostaje kao fallback.
      try {
        final data = await supabase.rpc('fn_v3_mesecna_naplata', params: {
          'p_putnik_id': safePutnikId,
          'p_naplatio_by': V3UuidUtils.normalizeUuid(naplacenoBy),
          'p_iznos': iznos,
          'p_mesec': mesec,
          'p_godina': godina,
        }).timeout(const Duration(seconds: 15));
        if (data is Map && data['ok'] == true) {
          final fin = data['finansije'];
          if (fin is Map) {
            V3MasterRealtimeManager.instance.v3UpsertToCache(
              'v3_finansije',
              Map<String, dynamic>.from(fin),
            );
          }
          return;
        }
        debugPrint('[V3FinansijeService] mesecna_naplata RPC razlog: ${data is Map ? data['reason'] : data} — REST fallback');
      } catch (e) {
        debugPrint('[V3FinansijeService] mesecna_naplata RPC fallback: $e');
      }

      // Do 2 pokusaja: ako master red nastane u trci sa DB triggerom
      // (unique index na putnik+mesec+godina), osvezi kes iz baze i primeni
      // uplatu na postojeci red umesto da nastane duplikat.
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          await _sacuvajMesecnuNaplatuOnce(
            safePutnikId: safePutnikId,
            iznos: iznos,
            mesec: mesec,
            godina: godina,
            now: now,
            cenaVoznje: cenaVoznje,
            uplataStavka: uplataStavka,
          );
          return;
        } on PostgrestException catch (e) {
          if (e.code != '23505' || attempt == 1) rethrow;
          await _refreshMesecnaEvidencijaIzBaze(
            putnikId: safePutnikId,
            mesec: mesec,
            godina: godina,
          );
        }
      }
    } catch (e) {
      debugPrint('[V3FinansijeService] sacuvajMesecnuNaplatu error: $e');
      rethrow;
    } finally {
      _mesecnaNaplataLocks.remove(lockKey);
    }
  }

  static Future<void> _sacuvajMesecnuNaplatuOnce({
    required String safePutnikId,
    required double iznos,
    required int mesec,
    required int godina,
    required DateTime now,
    required double cenaVoznje,
    required Map<String, dynamic> uplataStavka,
  }) async {
    {
      final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
      final existing = cache.where((row) {
        final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
        if (rPutnikId != safePutnikId.toLowerCase()) return false;
        final rG = _parseInternalInt(row['godina']);
        final rM = _parseInternalInt(row['mesec']);
        if (rG != godina || rM != mesec) return false;
        // Širimo pretragu na bilo koji prihodni red za ovog putnika/mesec
        return (row['tip']?.toString().toLowerCase() ?? '') == 'prihod';
      }).toList();

      Map<String, dynamic> row;
      if (existing.isNotEmpty) {
        _sortByCreatedAtDesc(existing);
        var latest = existing.first;
        final existingId = (latest['id']?.toString() ?? '').trim();
        if (existingId.isEmpty) {
          throw StateError('Master red za finansije nema validan ID');
        }

        latest = await _primeniPrenetiVisakNaPostojeciRed(
          putnikId: safePutnikId,
          godina: godina,
          mesec: mesec,
          tekuciRed: latest,
          defaultCena: cenaVoznje,
        );

        final currentNenaplacene = _readNenaplaceneVoznje(latest);
        final consumeResult = _consumeNenaplaceneVoznje(
          stavke: currentNenaplacene,
          uplacenIznos: iznos,
          defaultCena: cenaVoznje,
        );
        final updatedNenaplacene = consumeResult.stavke;
        final hasNenaplaceneBezCene = currentNenaplacene.any((stavka) {
          final cena = (stavka['cena'] as num?)?.toDouble() ?? 0.0;
          return cena <= 0.009;
        });
        final shouldPretvoriPreostaloUVisak = !(cenaVoznje <= 0.009 && hasNenaplaceneBezCene);
        final updatedVisak = _readVisak(latest) + (shouldPretvoriPreostaloUVisak ? consumeResult.preostalo : 0.0);
        if (!shouldPretvoriPreostaloUVisak && consumeResult.preostalo > 0.009) {
          debugPrint(
            '[V3FinansijeService] Preostala uplata ne ide u visak: putnik ima nenaplacene stavke bez cene.',
          );
        }
        // Broj vožnji se izvodi isključivo iz realizovane_voznje_json, ne iz
        // skalarne kolone. Pri plaćanju se broj vožnji ne menja.
        final currentUplate = _readUplate(latest);
        final updatedUplate = _appendUplata(currentUplate, uplataStavka);
        // Skalarne kolone su izvedene iz uplate_json (jedini izvor istine).
        final updatedIznos = _getUkupanIznosUplata(<String, dynamic>{_uplateKey: updatedUplate});
        final updatedNaplatioBy = _getNaplatioBy(<String, dynamic>{_uplateKey: updatedUplate});

        row = await _repo.updateByIdReturning(existingId, {
          'iznos': updatedIznos,
          'naplaceno_by': updatedNaplatioBy,
          _nenaplaceneVoznjeKey: updatedNenaplacene,
          _uplateKey: updatedUplate,
          'visak_iznos': updatedVisak,
          'updated_at': V3BelgradeTime.toIsoUtc(now),
        });
      } else {
        // Skalarne kolone su izvedene iz uplate_json (jedini izvor istine).
        final initialUplate = [uplataStavka];
        final initialIznos = _getUkupanIznosUplata(<String, dynamic>{_uplateKey: initialUplate});
        final initialNaplatioBy = _getNaplatioBy(<String, dynamic>{_uplateKey: initialUplate});

        // Novi red se prvo upisuje sa uplatom (kao višak), pa se tek onda
        // primenjuje preneti višak iz prethodnog meseca kroz
        // _primeniPrenetiVisakNaPostojeciRed. Isti razlog kao kod pokupljanja:
        // praznjenje donora pre inserta bi pri unique_violation trci sa
        // triggerom izgubilo preneti višak.
        row = await _repo.insertReturning({
          'naziv': 'Evidencija prevoza $mesec/$godina',
          'kategorija': _masterKategorija(),
          'tip': 'prihod',
          'iznos': initialIznos,
          'putnik_v3_auth_id': safePutnikId,
          'naplaceno_by': initialNaplatioBy,
          _nenaplaceneVoznjeKey: <Map<String, dynamic>>[],
          _uplateKey: initialUplate,
          'visak_iznos': cenaVoznje > 0.009 ? iznos : 0.0,
          'preneti_visak_ulaz': 0.0,
          'mesec': mesec,
          'godina': godina,
        });

        row = await _primeniPrenetiVisakNaPostojeciRed(
          putnikId: safePutnikId,
          godina: godina,
          mesec: mesec,
          tekuciRed: row,
          defaultCena: cenaVoznje,
        );
        if (cenaVoznje <= 0.009) {
          debugPrint(
            '[V3FinansijeService] Nova uplata nije pretvorena u visak jer putnik nema postavljenu cenu.',
          );
        }
      }

      V3MasterRealtimeManager.instance.v3UpsertToCache('v3_finansije', row);
    }
  }

  static Future<void> sacuvajNaplatuZaMesec({
    required String putnikId,
    required String naplacenoBy,
    required double iznos,
    required DateTime datum,
  }) async {
    return sacuvajMesecnuNaplatu(
      putnikId: putnikId,
      naplacenoBy: naplacenoBy,
      iznos: iznos,
      mesec: datum.month,
      godina: datum.year,
    );
  }

  static List<Map<String, dynamic>> _readRealizovaneVoznje(Map<String, dynamic> row) {
    final raw = row[_realizovaneVoznjeKey];
    if (raw is List) {
      final cached = _realizovaneParseCache[raw];
      if (cached != null) return cached;
    }
    final result = <Map<String, dynamic>>[];

    try {
      Iterable<dynamic> src;
      if (raw is List) {
        src = raw;
      } else if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return result;
        src = decoded;
      } else {
        return result;
      }

      for (final item in src) {
        if (item is! Map) continue;
        final operativnaId = (item['operativna_id']?.toString() ?? '').trim();
        final datum = item['datum']?.toString();
        // Ghost stavke (bez stvarnog pokupljanja) ne ulaze u arhivsku

        // evidenciju za brojanje/prikaz — operativna se briše nedeljno, pa
        // pokupljen_at u JSON-u mora biti jedini dokaz da je vožnja realizovana.
        final pokupljenAt = (item['pokupljen_at']?.toString() ?? '').trim();
        if (operativnaId.isEmpty || datum == null || datum.isEmpty) continue;
        if (pokupljenAt.isEmpty || pokupljenAt.toLowerCase() == 'null') continue;
        result.add({
          'operativna_id': operativnaId,
          'datum': datum,
          'pokupljen_by': item['pokupljen_by']?.toString(),
          'pokupljen_at': pokupljenAt,
          'dodao_by': item['dodao_by']?.toString(),
          'azurirao_by': item['azurirao_by']?.toString(),
          'grad': item['grad']?.toString(),
          'vreme': item['vreme']?.toString(),
        });
      }
    } catch (_) {
      return result;
    }

    result.sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));
    if (raw is List) _realizovaneParseCache[raw] = result;
    return result;
  }

  static DateTime _parseNenaplacenaDatumOrEpoch(Map<String, dynamic> stavka) {
    final dt = V3BelgradeTime.parseDatum(stavka['datum']);
    return dt ?? DateTime.fromMillisecondsSinceEpoch(0);
  }

  static List<Map<String, dynamic>> _readOtkazaneVoznje(Map<String, dynamic> row) {
    final raw = row[_otkazaneVoznjeKey];
    if (raw is List) {
      final cached = _otkazaneParseCache[raw];
      if (cached != null) return cached;
    }
    final result = <Map<String, dynamic>>[];

    try {
      Iterable<dynamic> src;
      if (raw is List) {
        src = raw;
      } else if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return result;
        src = decoded;
      } else {
        return result;
      }

      for (final item in src) {
        if (item is! Map) continue;
        final operativnaId = (item['operativna_id']?.toString() ?? '').trim();
        final datum = item['datum']?.toString();
        if (operativnaId.isEmpty || datum == null || datum.isEmpty) continue;
        result.add({
          'operativna_id': operativnaId,
          'datum': datum,
          'otkazao_by': item['otkazao_by']?.toString(),
          'otkazano_at': item['otkazano_at']?.toString(),
          'tip_otkazivanja': item['tip_otkazivanja']?.toString(),
          'grad': item['grad']?.toString(),
          'vreme': item['vreme']?.toString(),
        });
      }
    } catch (_) {
      return result;
    }

    result.sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));
    if (raw is List) _otkazaneParseCache[raw] = result;
    return result;
  }

  static List<Map<String, dynamic>> _readUplate(Map<String, dynamic> row) {
    final raw = row[_uplateKey];
    if (raw is List) {
      final cached = _uplateParseCache[raw];
      if (cached != null) return cached;
    }
    final result = <Map<String, dynamic>>[];

    try {
      Iterable<dynamic> src;
      if (raw is List) {
        src = raw;
      } else if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return result;
        src = decoded;
      } else {
        return result;
      }

      for (final item in src) {
        if (item is! Map) continue;
        final uplataId = (item['uplata_id']?.toString() ?? '').trim();
        final datum = item['datum']?.toString();
        final iznos = (item['iznos'] as num?)?.toDouble();
        if (uplataId.isEmpty || datum == null || datum.isEmpty || iznos == null) continue;
        result.add({
          'uplata_id': uplataId,
          'datum': datum,
          'iznos': iznos,
          'naplatio_by': item['naplatio_by']?.toString(),
          'naplatio_at': item['naplatio_at']?.toString(),
        });
      }
    } catch (_) {
      return result;
    }

    result.sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));
    if (raw is List) _uplateParseCache[raw] = result;
    return result;
  }

  static List<Map<String, dynamic>> _appendUplata(
    List<Map<String, dynamic>> stavke,
    Map<String, dynamic> novaStavka,
  ) {
    final uplataId = (novaStavka['uplata_id']?.toString() ?? '').trim();
    if (uplataId.isEmpty) return stavke;

    final updated = List<Map<String, dynamic>>.from(stavke);
    updated.add(novaStavka);
    updated.sort((a, b) => _parseNenaplacenaDatumOrEpoch(a).compareTo(_parseNenaplacenaDatumOrEpoch(b)));
    return updated;
  }

  static List<V3Uplata> getUplateZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final safePutnikId = putnikId.trim();
    if (safePutnikId.isEmpty) return const <V3Uplata>[];

    final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
    final result = <V3Uplata>[];

    for (final row in cache) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != safePutnikId.toLowerCase()) continue;
      final rG = _parseInternalInt(row['godina']);
      final rM = _parseInternalInt(row['mesec']);
      if (rG != godina || rM != mesec) continue;

      final uplate = _readUplate(row);
      for (final uplataMap in uplate) {
        final datum = V3BelgradeTime.parseDatum(uplataMap['datum']);
        if (datum == null) continue;
        result.add(V3Uplata(
          uplataId: uplataMap['uplata_id']?.toString() ?? '',
          datum: datum,
          iznos: (uplataMap['iznos'] as num?)?.toDouble() ?? 0,
          naplatioBy: uplataMap['naplatio_by']?.toString(),
          naplatioAt: V3BelgradeTime.parseTs(uplataMap['naplatio_at']?.toString()),
        ));
      }
    }

    result.sort((a, b) => a.datum.compareTo(b.datum));
    return result;
  }

  static List<Map<String, dynamic>> getRealizovaneVoznjeZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final safePutnikId = putnikId.trim();
    if (safePutnikId.isEmpty) return const <Map<String, dynamic>>[];

    final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
    final result = <Map<String, dynamic>>[];

    for (final row in cache) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != safePutnikId.toLowerCase()) continue;
      final rG = _parseInternalInt(row['godina']);
      final rM = _parseInternalInt(row['mesec']);
      // Samo preskoči drugi mesec — NE prekidaj celu petlju (inače prazan UI).
      if (rG != godina || rM != mesec) continue;

      final voznje = _readRealizovaneVoznje(row);
      for (final v in voznje) {
        final datum = V3BelgradeTime.parseDatum(v['datum']);
        if (datum == null) continue;
        result.add({
          ...v,
          '_datum_parsed': datum,
        });
      }
    }

    result.sort((a, b) {
      final aDt = a['_datum_parsed'] as DateTime;
      final bDt = b['_datum_parsed'] as DateTime;
      return aDt.compareTo(bDt);
    });
    return result;
  }

  /// Nenaplaćene stavke za putnika/mesec (sa parsiranim datumom).
  static List<Map<String, dynamic>> getNenaplaceneVoznjeZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final safePutnikId = putnikId.trim();
    if (safePutnikId.isEmpty) return const <Map<String, dynamic>>[];

    final result = <Map<String, dynamic>>[];
    for (final row in _naplataRowsForPutnikMesec(
      putnikId: safePutnikId,
      godina: godina,
      mesec: mesec,
    )) {
      for (final stavka in _readNenaplaceneVoznje(row)) {
        final datum =
            V3BelgradeTime.parseDatum(stavka['datum']) ?? V3BelgradeTime.parseDatum(stavka['datum']?.toString());
        if (datum == null) continue;
        if (datum.year != godina || datum.month != mesec) continue;
        result.add({
          ...stavka,
          '_datum_parsed': datum,
        });
      }
    }

    result.sort((a, b) {
      final aDt = a['_datum_parsed'] as DateTime;
      final bDt = b['_datum_parsed'] as DateTime;
      return aDt.compareTo(bDt);
    });
    return result;
  }

  /// Vraća све отказане воžње за путника у задатом месецу, са парсираним датумом.
  static List<Map<String, dynamic>> getOtkazaneVoznjeZaMesec({
    required String putnikId,
    required int godina,
    required int mesec,
  }) {
    final safePutnikId = putnikId.trim();
    if (safePutnikId.isEmpty) return const <Map<String, dynamic>>[];

    final cache = V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
    final result = <Map<String, dynamic>>[];

    for (final row in cache) {
      final rPutnikId = (row['putnik_v3_auth_id']?.toString() ?? '').trim().toLowerCase();
      if (rPutnikId != safePutnikId.toLowerCase()) continue;
      final rG = _parseInternalInt(row['godina']);
      final rM = _parseInternalInt(row['mesec']);
      if (rG != godina || rM != mesec) continue;

      final otkazane = _readOtkazaneVoznje(row);
      for (final o in otkazane) {
        final datum = V3BelgradeTime.parseDatum(o['datum']);
        if (datum == null) continue;
        if (datum.year != godina || datum.month != mesec) continue;
        result.add({
          ...o,
          '_datum_parsed': datum,
        });
      }
    }

    result.sort((a, b) {
      final aDt = a['_datum_parsed'] as DateTime;
      final bDt = b['_datum_parsed'] as DateTime;
      return aDt.compareTo(bDt);
    });
    return result;
  }

  /// Vraća све појединачне уплате из једног финансијског реда као V3Uplata објекте.
  static List<V3Uplata> getUplateFromRow(Map<String, dynamic> row) {
    final raw = row[_uplateKey];
    if (raw is List) {
      final cached = _uplateModelCache[raw];
      if (cached != null) return cached;
    }
    final uplate = _readUplate(row);
    final result = <V3Uplata>[];
    for (final uplataMap in uplate) {
      final datum = V3BelgradeTime.parseDatum(uplataMap['datum']);
      if (datum == null) continue;
      result.add(V3Uplata(
        uplataId: uplataMap['uplata_id']?.toString() ?? '',
        datum: datum,
        iznos: (uplataMap['iznos'] as num?)?.toDouble() ?? 0,
        naplatioBy: uplataMap['naplatio_by']?.toString(),
        naplatioAt: V3BelgradeTime.parseTs(uplataMap['naplatio_at']?.toString()),
      ));
    }
    if (raw is List) _uplateModelCache[raw] = result;
    return result;
  }

  /// Arhiva svih realizovanih i otkazanih vožnji iz `v3_finansije` JSON
  /// kolona (svi putnici, svi meseci) — trajna evidencija koja preživljava
  /// nedeljno brisanje `v3_operativna_nedelja`. Parse ide kroz iste
  /// memoizovane Expando keševe kao per-putnik helperi.
  static ({List<Map<String, dynamic>> realizovane, List<Map<String, dynamic>> otkazane})
      getVoznjeArhivu() {
    final realizovane = <Map<String, dynamic>>[];
    final otkazane = <Map<String, dynamic>>[];
    for (final row in V3MasterRealtimeManager.instance.getCache('v3_finansije').values) {
      realizovane.addAll(_readRealizovaneVoznje(row));
      otkazane.addAll(_readOtkazaneVoznje(row));
    }
    return (realizovane: realizovane, otkazane: otkazane);
  }

  /// Vraća све реализоване воžње из једног финансијског реда са парсираним датумом.

  static List<({DateTime datum, String? pokupljenBy, String? grad, String? vreme})> getRealizovaneVoznjeFromRow(
      Map<String, dynamic> row) {
    final raw = row[_realizovaneVoznjeKey];
    if (raw is List) {
      final cached = _realizovaneModelCache[raw];
      if (cached != null) return cached;
    }
    final voznje = _readRealizovaneVoznje(row);
    final result = <({DateTime datum, String? pokupljenBy, String? grad, String? vreme})>[];
    for (final v in voznje) {
      final datum = V3BelgradeTime.parseDatum(v['datum']);
      if (datum == null) continue;
      result.add((
        datum: datum,
        pokupljenBy: v['pokupljen_by']?.toString(),
        grad: v['grad']?.toString(),
        vreme: v['vreme']?.toString(),
      ));
    }
    if (raw is List) _realizovaneModelCache[raw] = result;
    return result;
  }

  static V3NaplataStatus _resolveNaplataStatus(Map<String, dynamic> row) {
    final uplate = _readUplate(row);
    final ukupnoUplaceno = uplate.fold<double>(0.0, (sum, u) => sum + ((u['iznos'] as num?)?.toDouble() ?? 0.0));
    if (ukupnoUplaceno <= 0.009) return V3NaplataStatus.nemaUplate;

    // Dug se računa iz preostalih nenaplaćenih stavki sa istorijskim cenama.
    final dug = _readNenaplaceneVoznje(row).fold<double>(
      0.0,
      (sum, stavka) => sum + ((stavka['cena'] as num?)?.toDouble() ?? 0.0),
    );

    if (dug <= 0.009) return V3NaplataStatus.potpunoPlacen;
    return V3NaplataStatus.nemaUplate;
  }
}
