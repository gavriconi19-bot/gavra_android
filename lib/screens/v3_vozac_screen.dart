import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../globals.dart';
import '../l10n/app_translations.dart';
import '../models/v3_putnik.dart';
import '../models/v3_vozilo.dart';
import '../services/realtime/v3_master_realtime_manager.dart';
import '../services/v3/v3_address_coordinate_service.dart';
import '../services/v3/v3_closed_auth_service.dart';
import '../services/v3/v3_device_identity_service.dart';
import '../services/v3/v3_navigation_app_launcher_service.dart';
import '../services/v3/v3_operativna_nedelja_service.dart';
import '../services/v3/v3_push_token_edge_service.dart';
import '../services/v3/v3_role_permission_service.dart';
import '../services/v3/v3_route_models.dart';
import '../services/v3/v3_route_waypoint_resolver_service.dart';
import '../services/v3/v3_tracking_config.dart';
import '../services/v3/v3_trenutna_dodela_service.dart';
import '../services/v3/v3_trenutna_dodela_slot_service.dart';
import '../services/v3/v3_vozac_location_tracking_service.dart';
import '../services/v3/v3_vozac_service.dart';
import '../services/v3/v3_vozilo_service.dart';
import '../services/v3_locale_manager.dart';
import '../services/v3_theme_manager.dart';
import '../theme.dart';
import '../utils/v3_app_snack_bar.dart';
import '../utils/v3_belgrade_time.dart';
import '../utils/v3_button_utils.dart';
import '../utils/v3_card_color_policy.dart';
import '../utils/v3_container_utils.dart';
import '../utils/v3_dialog_helper.dart';
import '../utils/v3_geo_utils.dart';
import '../utils/v3_input_utils.dart';
import '../utils/v3_navigation_utils.dart';
import '../utils/v3_putnik_id_resolver.dart';
import '../utils/v3_state_utils.dart';
import '../utils/v3_status_policy.dart';
import '../widgets/v3_bottom_nav_bar_slotovi.dart';
import '../widgets/v3_fade_slide_in.dart';
import '../widgets/v3_info_banner.dart';
import '../widgets/v3_neradni_dani_banner.dart';
import '../widgets/v3_pazar_listener.dart';
import '../widgets/v3_putnik_card.dart';
import '../widgets/v3_update_banner.dart';
import 'v3_welcome_screen.dart';

/// V3 Vozač Screen - prikazuje dodeljene termine i putnike
/// iz cache-a građenog iz v3_operativna_nedelja.
class V3VozacScreen extends StatefulWidget {
  final String? vozacId;

  const V3VozacScreen({
    super.key,
    this.vozacId,
  });

  @override
  State<V3VozacScreen> createState() => _V3VozacScreenState();
}

class _V3VozacScreenState extends State<V3VozacScreen> with WidgetsBindingObserver {
  // Prevodi za vozački ekran (SR/EN/RU/DE).
  static final Map<String, Map<String, String>> _t = AppTranslations.ns('vozacScreen');

  String _tr(String key) {
    final code = V3LocaleManager().currentLocale.languageCode;
    return _t[key]?[code] ?? _t[key]?['sr'] ?? key;
  }

  DateTime _selectedDate = V3DanHelper.dateOnly(V3BelgradeTime.now());
  String _selectedGrad = 'BC';
  String _selectedVreme = '';
  bool _isLoading = true;
  bool _loadingDodela = false;
  StreamSubscription<int>? _trenutnaDodelaRevisionSub;
  StreamSubscription<int>? _tablesRevisionSub;
  StreamSubscription<({Map<String, int> etaMap, List<String> order, String? reason})>? _etaTickSub;
  StreamSubscription<bool>? _runningSub;
  final V3RouteWaypointResolverService _routeWaypointResolverService = V3RouteWaypointResolverService();
  int? _lastRealtimeTick;
  String _lastPutniciSignature = '';

  /// Efektivni vozač
  dynamic get _efektivniVozac => V3VozacService.currentVozac;

  // Moji termini (izvor: v3_operativna_nedelja)
  List<Map<String, dynamic>> _mojiTermini = [];

  // Moji putnici (izvor: v3_operativna_nedelja)
  List<_PutnikEntry> _mojiPutnici = [];

  /// AnimatedList stanje — [_animPutnici] je lista koju AnimatedList
  /// renderuje; diff u [_syncAnimatedPutnici] je drzi u koraku sa
  /// [_mojiPutnici]. [_cascadeDelays] = staggered entrance delay po
  /// kljucu kartice posle reseta (otvaranje ekrana / promena slota).
  final GlobalKey<SliverAnimatedListState> _putnikListKey = GlobalKey<SliverAnimatedListState>();
  final List<_PutnikEntry> _animPutnici = [];
  final Map<String, int> _cascadeDelays = {};
  String _animSlotKey = '';
  static const Duration _animItemDuration = Duration(milliseconds: 280);
  Set<String> _assignedOperativnaIds = <String>{};
  List<Map<String, String>> _assignedSlotRows = <Map<String, String>>[];
  bool _isNavigating = false;
  String _lastSyncedPassengersSignature = '';
  bool _hasSentRouteToMap = false;
  bool _mapResyncInFlight = false;
  String _lastSentRouteSignature = '';
  bool _etaReoptimizeInFlight = false;

  /// Tajmer za automatsko pokretanje trackinga tačno na T-15min pre polaska.
  Timer? _autoStartTimer;
  bool _autoStartInProgress = false;

  /// UI selekcija ≠ tracking sesija. Live ETA/mapa/sort samo kad se poklapaju.
  bool get _isViewingTrackedTermin {
    final t = V3VozacLocationTrackingService.instance;
    if (!t.isRunning) return false;
    final selectedV = V3BelgradeTime.normalizeToHHmm(_selectedVreme);
    return _selectedDatumIso == t.activeDatumIso && _selectedGrad == t.activeGrad && selectedV == t.activeVreme;
  }

  /// Opciono skok na aktivan tracking termin — UI se ne zaključava.
  void _jumpToTrackingTermin() {
    final t = V3VozacLocationTrackingService.instance;
    if (!t.isRunning) return;
    final parsed = V3BelgradeTime.parseDatum(t.activeDatumIso);
    if (!mounted) return;
    setState(() {
      if (parsed != null) _selectedDate = V3DanHelper.dateOnly(parsed);
      _selectedGrad = t.activeGrad;
      _selectedVreme = t.activeVreme;
      _resetMapSyncState();
    });
    _rebuild();
  }

  void _resetMapSyncState() {
    _hasSentRouteToMap = false;
    _mapResyncInFlight = false;
    _lastSentRouteSignature = '';
    _lastPutniciSignature = '';
  }

  int _timeToMinutes(String hhmm) {
    final parts = hhmm.split(':');
    if (parts.length < 2) return -1;
    final hour = int.tryParse(parts[0]) ?? -1;
    final minute = int.tryParse(parts[1]) ?? -1;
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return -1;
    return hour * 60 + minute;
  }

  bool _isRowEligible(Map<String, dynamic> row) {
    return V3StatusPolicy.canAssign(
      status: row['status']?.toString(),
      otkazanoAt: row['otkazano_at'],
      pokupljenAt: row['pokupljen_at'],
    );
  }

  void _reloadTrenutnaDodelaForVozac() {
    final vozac = _efektivniVozac;
    if (vozac == null) {
      _assignedOperativnaIds = <String>{};
      _assignedSlotRows = <Map<String, String>>[];
      return;
    }

    final vozacAuthId = (vozac.id.toString()).trim();
    if (vozacAuthId.isEmpty) {
      _assignedOperativnaIds = <String>{};
      _assignedSlotRows = <Map<String, String>>[];
      return;
    }

    _loadingDodela = true;
    try {
      final rm = V3MasterRealtimeManager.instance;
      _assignedOperativnaIds = V3TrenutnaDodelaService.activeTerminIdsFromCache(
        rm.trenutnaDodelaCache,
        vozacId: vozacAuthId,
      );
      _assignedSlotRows = V3TrenutnaDodelaSlotService.slotRowsForVozacFromCache(
        rm.trenutnaDodelaSlotCache,
        vozacId: vozacAuthId,
      );
    } catch (e) {
      debugPrint('[V3VozacScreen] _reloadTrenutnaDodelaForVozac error: $e');
      // Ne briši prethodnu dodelu — prazan spisak bi ugasio tracking (AKTIVNO→ČEKAM).
    } finally {
      _loadingDodela = false;
    }
  }

  void _startTrenutnaDodelaRealtime() {
    final vozac = _efektivniVozac;
    final vozacAuthId = (vozac?.id?.toString() ?? '').trim();
    if (vozacAuthId.isEmpty) return;

    _trenutnaDodelaRevisionSub?.cancel();
    _trenutnaDodelaRevisionSub = V3MasterRealtimeManager.instance.tablesRevisionStream(const [
      V3TrenutnaDodelaService.tableName,
      V3TrenutnaDodelaSlotService.tableName,
    ]).listen((_) {
      _refreshDodelaFromRealtime();
    });
  }

  void _startTablesRevisionRealtime() {
    _tablesRevisionSub?.cancel();
    _tablesRevisionSub = V3MasterRealtimeManager.instance.tablesRevisionStream(const [
      'v3_operativna_nedelja',
      'v3_auth',
      'v3_adrese',
      'v3_kapacitet_slots',
      'v3_app_settings',
      'v3_finansije',
    ]).listen((tick) {
      if (!mounted || tick == _lastRealtimeTick) return;
      _lastRealtimeTick = tick;
      _rebuild();
    });
  }

  void _refreshDodelaFromRealtime() {
    if (!mounted) return;
    _reloadTrenutnaDodelaForVozac();
    _rebuild();
  }

  List<Map<String, dynamic>> _assignedOperativnaRows({
    String? datumIso,
    String? grad,
    String? vreme,
    bool onlyEligible = false,
  }) {
    final rm = V3MasterRealtimeManager.instance;
    final trazeniDatum = datumIso?.trim() ?? '';
    final trazeniGrad = grad?.trim().toUpperCase() ?? '';
    final trazenoVreme = V3BelgradeTime.normalizeToHHmm(vreme);

    final rows = <Map<String, dynamic>>[];
    for (final operativnaId in _assignedOperativnaIds) {
      final raw = rm.operativnaNedeljaCache[operativnaId] ?? rm.operativnaAssignedCache[operativnaId];
      if (raw == null) continue;

      final row = Map<String, dynamic>.from(raw);
      row['vreme'] = row['vreme'] ?? row['polazak_at'];

      if (trazeniDatum.isNotEmpty) {
        final rowDatum = V3BelgradeTime.parseIsoDatePart(row['datum'] as String? ?? '');
        if (rowDatum != trazeniDatum) continue;
      }

      if (trazeniGrad.isNotEmpty) {
        final rowGrad = row['grad']?.toString().toUpperCase() ?? '';
        if (rowGrad != trazeniGrad) continue;
      }

      if (trazenoVreme.isNotEmpty) {
        final rowVreme = V3BelgradeTime.normalizeToHHmm(row['vreme']?.toString());
        if (rowVreme != trazenoVreme) continue;
      }

      if (onlyEligible && !_isRowEligible(row)) continue;
      rows.add(row);
    }

    return rows;
  }

  List<Map<String, dynamic>> _assignedSlotTermRows({
    String? datumIso,
    String? grad,
    String? vreme,
  }) {
    final trazeniDatum = (datumIso ?? '').trim();
    final trazeniGrad = (grad ?? '').trim().toUpperCase();
    final trazenoVreme = V3BelgradeTime.normalizeToHHmm(vreme);

    final rows = <Map<String, dynamic>>[];
    for (final slot in _assignedSlotRows) {
      final slotDatum = (slot[V3TrenutnaDodelaSlotService.colDatum] ?? '').trim();
      final slotGrad = (slot[V3TrenutnaDodelaSlotService.colGrad] ?? '').trim().toUpperCase();
      final slotVreme = V3BelgradeTime.normalizeToHHmm(slot[V3TrenutnaDodelaSlotService.colVreme]);

      if (slotDatum.isEmpty || slotGrad.isEmpty || slotVreme.isEmpty) continue;
      if (trazeniDatum.isNotEmpty && slotDatum != trazeniDatum) continue;
      if (trazeniGrad.isNotEmpty && slotGrad != trazeniGrad) continue;
      if (trazenoVreme.isNotEmpty && slotVreme != trazenoVreme) continue;

      rows.add(<String, dynamic>{
        'id': 'slot|$slotDatum|$slotGrad|$slotVreme',
        'datum': slotDatum,
        'grad': slotGrad,
        'vreme': slotVreme,
        'polazak_at': slotVreme,
      });
    }

    return rows;
  }

  List<String> _idListFrom(dynamic raw) {
    if (raw is String) {
      final s = raw.trim();
      if (s.isEmpty) return const [];
      final inner = (s.startsWith('{') && s.endsWith('}')) || (s.startsWith('[') && s.endsWith(']'))
          ? s.substring(1, s.length - 1)
          : s;
      return inner
          .split(',')
          .map((e) => e.trim().replaceAll('"', '').replaceAll("'", ''))
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }
    if (raw is! List) return const [];
    final out = <String>[];
    for (final item in raw) {
      final id = item?.toString().trim() ?? '';
      if (id.isNotEmpty) out.add(id);
    }
    return out;
  }

  String _rowPutnikId(Map<String, dynamic> row) {
    final putnikId = V3PutnikIdResolver.fromRow(row);
    return putnikId;
  }

  /// OSRM/slot order može biti putnik_id ili (stariji) termin_id.
  /// Kartice i HERE uvek rade sa putnik.id.
  List<String> _toPutnikIds(List<String> rawOrder, List<_PutnikEntry> putnici) {
    if (rawOrder.isEmpty) return const [];
    final aliasToPutnik = <String, String>{};
    for (final item in putnici) {
      final putnikId = item.putnik.id.trim();
      if (putnikId.isEmpty) continue;
      aliasToPutnik[putnikId] = putnikId;
      final terminId = (item.entry?.id ?? '').trim();
      if (terminId.isNotEmpty) aliasToPutnik[terminId] = putnikId;
    }

    final out = <String>[];
    final seen = <String>{};
    for (final id in rawOrder) {
      final putnikId = aliasToPutnik[id] ?? id;
      if (putnikId.isEmpty || !seen.add(putnikId)) continue;
      out.add(putnikId);
    }
    return out;
  }

  int _osrmIndexOf(_PutnikEntry item, List<String> osrmOrder) {
    if (osrmOrder.isEmpty) return 999;
    final putnikId = item.putnik.id.trim();
    if (putnikId.isNotEmpty) {
      final index = osrmOrder.indexOf(putnikId);
      if (index != -1) return index;
    }
    final terminId = (item.entry?.id ?? '').trim();
    if (terminId.isNotEmpty) {
      final index = osrmOrder.indexOf(terminId);
      if (index != -1) return index;
    }
    return 999;
  }

  List<_PutnikEntry> _sortPutniciForDisplay(
    List<_PutnikEntry> putnici,
  ) {
    final sorted = List<_PutnikEntry>.from(putnici);
    final osrmOrder = _resolveOptimizedOrder(sorted);

    // Prethodne pozicije — tiebreaker da kartice ne skaču dok server ne odgovori.
    final prevPos = <String, int>{};
    for (var i = 0; i < _mojiPutnici.length; i++) {
      prevPos[_mojiPutnici[i].putnik.id] = i;
    }

    sorted.sort((a, b) {
      // Redosled grupa: aktivni (0) < pokupljeni (1) < otkazani (2, dno).
      final rankA = _statusRank(a);
      final rankB = _statusRank(b);
      if (rankA != rankB) {
        return rankA.compareTo(rankB);
      }
      final posA = prevPos[a.putnik.id];
      final posB = prevPos[b.putnik.id];

      // Aktivni putnici prate optimizovani redosled striktno.
      if (rankA == 0) {
        if (osrmOrder.isNotEmpty) {
          final indexA = _osrmIndexOf(a, osrmOrder);
          final indexB = _osrmIndexOf(b, osrmOrder);
          if (indexA != indexB) return indexA.compareTo(indexB);
        }
        return (posA ?? 9999).compareTo(posB ?? 9999);
      }

      // Stabilizacija za završene kartice (pokupljeni/otkazani):
      // kartice koje su već na ekranu ostaju gde jesu.
      if (posA != null && posB != null && posA != posB) {
        return posA.compareTo(posB);
      }

      if (osrmOrder.isNotEmpty) {
        final indexA = _osrmIndexOf(a, osrmOrder);
        final indexB = _osrmIndexOf(b, osrmOrder);
        if (indexA != indexB) return indexA.compareTo(indexB);
      }

      return (posA ?? 9999).compareTo(posB ?? 9999);
    });

    // Log sortirani redosled
    final buf = StringBuffer('[SORT] order:');
    for (final p in sorted) {
      buf.write(' ${p.putnik.imePrezime}(OsrmIdx=${_osrmIndexOf(p, osrmOrder)})');
    }
    debugPrint(buf.toString());

    return sorted;
  }

  /// Lanac istine za redosled.
  ///
  /// Jedan aktivan tracking termin po vozaču = jedina live OSRM istina.
  /// Vozač sme da gleda bilo koji slot; tuđi/neaktivni slot ne sme da
  /// nasledi rutu aktivnog termina.
  /// 1) live tick — samo dok gleda aktivni termin (T-15..hard-stop)
  /// 2) `v3_eta_results` — fallback za isti aktivni termin
  /// 3) slot `optimized_order` — pregled / pre prvog tick-a
  List<String> _resolveOptimizedOrder(List<_PutnikEntry> putnici) {
    List<String> raw = const [];
    if (_isViewingTrackedTermin) {
      final live = _toPutnikIds(
        V3VozacLocationTrackingService.instance.optimizedPutnikIds,
        putnici,
      );
      if (live.isNotEmpty) {
        raw = live;
      } else {
        raw = _getOsrmOrderFromEtaResults(putnici);
      }
    }
    if (raw.isEmpty) {
      raw = _getOsrmOrderFromSlot(putnici);
    }
    return raw;
  }

  void _refreshPutniciOrderFromEtaCache() {
    if (_mojiPutnici.isEmpty) return;
    final osrmOrder = _resolveOptimizedOrder(_mojiPutnici);
    if (osrmOrder.isEmpty) return;
    final sorted = _sortPutniciForDisplay(List<_PutnikEntry>.from(_mojiPutnici));
    final sameOrder = sorted.length == _mojiPutnici.length &&
        List.generate(sorted.length, (i) => sorted[i].putnik.id).join('|') ==
            _mojiPutnici.map((p) => p.putnik.id).join('|');
    if (sameOrder) return;
    if (mounted) {
      setState(() {
        _mojiPutnici = sorted;
        _lastPutniciSignature = _putniciSignature(sorted);
      });
      _syncAnimatedPutnici(sorted);
    }
  }

  String _putniciSignature(List<_PutnikEntry> list) {
    return list.map((p) {
      final e = p.entry;
      return [
        p.putnik.id,
        e?.id ?? '',
        e?.pokupljenAt ?? '',
        e?.otkazanoAt ?? '',
        e?.statusFinal ?? '',
        e?.koristiSekundarnu ?? false,
        e?.adresaIdOverride ?? '',
        p.putnik.imePrezime,
      ].join('|');
    }).join('||');
  }

  /// Poslednji redosled iz v3_eta_results za ovog vozača + prikazane putnike.
  /// Koristi se samo za aktivni tracking termin.
  /// Prozor: samo redovi iz T-15..hard-stop aktivne sesije — stari termin ne curi.
  List<String> _getOsrmOrderFromEtaResults(List<_PutnikEntry> putnici) {
    final vozacId = (_efektivniVozac?.id?.toString() ?? '').trim();
    if (vozacId.isEmpty) return const [];

    final shownIds = putnici.map((p) => p.putnik.id).toSet();
    final shownTerminIds = putnici.map((p) => p.entry?.id).whereType<String>().where((id) => id.isNotEmpty).toSet();
    if (shownIds.isEmpty && shownTerminIds.isEmpty) return const [];

    // Sakupi SVE slot ID-jeve koji fizički odgovaraju ovom terminu
    // (datum+grad+vreme). Server ponekad ima format-duplikate istog termina
    // (npr. vreme "15:25" vs "15:25:00" — vidi komentar u v3-compute-eta:
    // "Više redova (format time vs text)"). Zato ne smemo da tražimo TAČNO
    // JEDAN selectedSlotId — moramo prihvatiti eta_results red čiji je
    // slot_id BILO KOJI od ovih fizičkih duplikata, inače bismo mogli
    // pogrešno odbaciti sveže live rezultate ovog vozača.
    final matchingSlotIds = <String>{};
    for (final slot in V3MasterRealtimeManager.instance.trenutnaDodelaSlotCache.values) {
      final rowDatum = V3BelgradeTime.parseIsoDatePart(slot['datum']?.toString() ?? '');
      final rowGrad = (slot['grad']?.toString() ?? '').trim().toUpperCase();
      final rowVreme = V3BelgradeTime.normalizeToHHmm(slot['vreme']?.toString());
      if (rowDatum != _selectedDatumIso || rowGrad != _selectedGrad || rowVreme != _selectedVreme) {
        continue;
      }
      final id = (slot['id']?.toString() ?? '').trim();
      if (id.isNotEmpty) matchingSlotIds.add(id);
    }

    // Ako ne možemo pouzdano da odredimo nijedan slot ID za trenutni termin
    // (npr. cache još nije stigao / race pri promeni slota), NE prihvatamo
    // eta rezultate bez slot-filtera — to bi moglo procuriti redosled iz
    // nekog drugog (starog) slota koji deli putnike sa trenutnim (isti
    // test-putnici na više termina). Bezbednije je pasti na
    // _getOsrmOrderFromSlot fallback.
    if (matchingSlotIds.isEmpty) return const [];

    // Donja granica svežine: početak prozora aktivnog termina (polazak - 15min).
    final t = V3VozacLocationTrackingService.instance;
    final polazak = v3PolazakDateTime(datumIso: t.activeDatumIso, vreme: t.activeVreme);
    final windowStart = polazak?.subtract(v3AutoStartLeadTime);

    List<String>? bestOrder;
    DateTime? bestAt;

    for (final row in V3MasterRealtimeManager.instance.etaResultsCache.values) {
      if ((row['vozac_id']?.toString() ?? '') != vozacId) continue;
      final rowSlotId = (row['slot_id']?.toString() ?? '').trim();
      // matchingSlotIds je uvek nepraznо (ranije vraćeno const [] ako nije).
      // Red bez slot_id-a (legacy/null), ili čiji slot_id ne pripada nijednom
      // fizičkom duplikatu trenutnog termina, ne može se pouzdano vezati za
      // trenutni slot — preskoči ga da izbegnemo cross-slot curenje.
      if (rowSlotId.isEmpty || !matchingSlotIds.contains(rowSlotId)) continue;
      final terminId = row['termin_id']?.toString() ?? '';
      final rowPutnikId = row['putnik_id']?.toString() ?? '';
      final belongsToShown = shownTerminIds.contains(terminId) || shownIds.contains(rowPutnikId);
      if (!belongsToShown) continue;
      final asStrings = _toPutnikIds(_idListFrom(row['optimized_order']), putnici);
      if (asStrings.isEmpty) continue;
      if (!asStrings.any(shownIds.contains)) continue;

      final raw = row['computed_at'];
      DateTime? at;
      if (raw is DateTime) {
        at = raw;
      } else if (raw is String) {
        at = V3BelgradeTime.parseTs(raw);
      }
      // Red od starog termina (pre T-15 aktivnog) — preskoči.
      if (windowStart != null && at != null && at.isBefore(windowStart)) continue;
      if (bestOrder == null || (at != null && (bestAt == null || at.isAfter(bestAt)))) {
        bestOrder = asStrings;
        bestAt = at;
      }
    }
    return bestOrder ?? const [];
  }

  List<String> _getOsrmOrderFromSlot(List<_PutnikEntry> putnici) {
    final myIds = putnici.map((p) => p.putnik.id).where((id) => id.isNotEmpty).toSet();
    if (myIds.isEmpty) return const [];

    // Isti format-duplikat rizik kao u _getOsrmOrderFromEtaResults: mogu
    // postojati dva fizička reda za isti termin (vreme kao tekst npr. "15:25"
    // vs "15:25:00"). Ne zaustavljaj se na prvom poklapajućem redu ako on
    // ne sadrži nijednog od mojih putnika — probaj i ostale duplikate pre
    // nego što odustaneš.
    for (final row in V3MasterRealtimeManager.instance.trenutnaDodelaSlotCache.values) {
      final rowDatum = V3BelgradeTime.parseIsoDatePart(row['datum']?.toString() ?? '');
      final rowGrad = (row['grad']?.toString() ?? '').trim().toUpperCase();
      final rowVreme = V3BelgradeTime.normalizeToHHmm(row['vreme']?.toString());
      if (rowDatum != _selectedDatumIso || rowGrad != _selectedGrad || rowVreme != _selectedVreme) {
        continue;
      }
      final all = _toPutnikIds(_idListFrom(row['optimized_order']), putnici);
      if (all.isEmpty) continue;
      // Jedan vozač po slotu — optimized_order je ceo slot; vraća se samo
      // presek sa prikazanim putnicima.
      final mine = all.where(myIds.contains).toList();
      if (mine.isNotEmpty) return mine;
      // Ovaj duplikat ne sadrži moje putnike — probaj sledeći poklapajući red.
    }
    return const [];
  }

  /// Jedan GPS+ETA tick (init sa aktivnim trackingom). UI ide preko onEtaTick.
  Future<void> _recomputeEtaFromCurrentPosition() async {
    // Servis koristi svoju sesiju (ne UI selekciju) — uvek OK.
    if (!V3VozacLocationTrackingService.instance.isRunning) return;
    final vid = (_efektivniVozac?.id?.toString() ?? '').trim();
    if (vid.isEmpty) return;

    try {
      final etaResult = await V3VozacLocationTrackingService.instance.fetchPositionAndComputeEta();
      debugPrint('[RESUME_ETA] ETA map: ${etaResult.etaMap}');
      debugPrint('[RESUME_ETA] optimized order: ${etaResult.order}');
    } catch (e) {
      debugPrint('[RESUME_ETA] ETA recompute error: $e');
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _selectedDate = V3DanHelper.defaultWorkdayDate();
    // Ako je tracking već aktivan (npr. vozač se vratio back), obnovi state
    _isNavigating = V3VozacLocationTrackingService.instance.isRunning;
    _startTrenutnaDodelaRealtime();
    _startTablesRevisionRealtime();
    _etaTickSub = V3VozacLocationTrackingService.instance.onEtaTick.listen((result) {
      if (!mounted) return;
      if (!_isViewingTrackedTermin) return;
      if (result.order.isEmpty && result.etaMap.isEmpty) return;
      debugPrint('[ETA_TICK] order=${result.order} etaKeys=${result.etaMap.length}');
      _refreshPutniciOrderFromEtaCache();
      unawaited(_syncMapRouteIfNeeded(reason: 'eta_tick'));
    });
    _runningSub = V3VozacLocationTrackingService.instance.onRunningChanged.listen((running) {
      if (!mounted) return;
      V3StateUtils.safeSetState(this, () => _isNavigating = running);
      // Posle stop-a (timeout / svi gotovi) odmah zakazi sledeci termin.
      if (!running) unawaited(_scheduleAutoStart());
    });
    unawaited(_initData());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_trenutnaDodelaRevisionSub?.cancel());
    _trenutnaDodelaRevisionSub = null;
    unawaited(_tablesRevisionSub?.cancel());
    _tablesRevisionSub = null;
    unawaited(_etaTickSub?.cancel());
    _etaTickSub = null;
    unawaited(_runningSub?.cancel());
    _runningSub = null;
    _autoStartTimer?.cancel();
    _autoStartTimer = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Stop na detached radi V3VozacLocationTrackingService (jedan izvor).
    // Timer se može pauzirati u backgroundu — na resume ponovo zakazati.
    if (state == AppLifecycleState.resumed) {
      _scheduleAutoStart();
    }
  }

  Future<void> _initData() async {
    if (V3VozacService.currentVozac == null) {
      if (mounted) {
        V3NavigationUtils.pushAndRemoveUntil(context, const V3WelcomeScreen());
      }
      return;
    }

    final rm = V3MasterRealtimeManager.instance;
    if (rm.operativnaAssignedCache.isEmpty || rm.putniciCache.isEmpty) {
      try {
        await rm.initV3();
      } catch (_) {
        // Realtime manager već loguje detalje; ekran će prikazati šta je dostupno
      }
    }

    if (!mounted) return;
    _reloadTrenutnaDodelaForVozac();
    _rebuild();
    V3StateUtils.safeSetState(this, () => _isLoading = false);

    // Ako je navigacija aktivna (app ubijena pa ponovo otvorena),
    // ponovo izračunaj ETA-e sa TRENUTNOM (live) GPS pozicijom.
    if (_isNavigating) {
      unawaited(_recomputeEtaFromCurrentPosition());
    }
  }

  /// Jedan ulaz za auto-start: zakazuje timer na T-15min ili startuje odmah.
  /// Radi samo dok je V3VozacScreen mounted (foreground).
  Future<void> _scheduleAutoStart() async {
    _autoStartTimer?.cancel();
    _autoStartTimer = null;
    if (!mounted || _autoStartInProgress) return;
    if (V3VozacLocationTrackingService.instance.isRunning) {
      if (_allTrackedPassengersCompleted()) {
        debugPrint('[V3VozacScreen] stop reason=all_passengers_completed');
        unawaited(V3VozacLocationTrackingService.instance.stop());
        return;
      }
      // Zaštita od zaglavljivanja: ako je sledeći termin već ušao u svoj
      // T-15 prozor (npr. zaboravljen "pokupljen"/"otkazan" na prethodnom),
      // prisilno prebaci tracking na taj sledeći termin da ne ostane
      // večno zaglavljen na starom.
      final t = V3VozacLocationTrackingService.instance;
      final activePolazak = v3PolazakDateTime(datumIso: t.activeDatumIso, vreme: t.activeVreme);
      final nextTermin = _findForceSwitchTermin(activePolazak: activePolazak, activeGrad: t.activeGrad);
      if (nextTermin != null) {
        debugPrint(
          '[V3VozacScreen] force-switch reason=next_window_open '
          'stari=${t.activeGrad} ${t.activeVreme} novi=${nextTermin.grad} ${nextTermin.vreme}',
        );
        await V3VozacLocationTrackingService.instance.stop();
        unawaited(_scheduleAutoStart());
        return;
      }
      if (!_isNavigating) {
        V3StateUtils.safeSetState(this, () => _isNavigating = true);
      }
      return;
    }

    final termin = _findAutoStartTermin();
    if (termin == null) return;

    // Cooldown: isti termin se ne restartuje odmah posle stop-a. Bez ovoga bi
    // stop (allDone / no_active_slot) → onRunningChanged → auto-start pravio
    // petlju dok se server-side stanje ne promeni.
    final t = V3VozacLocationTrackingService.instance;
    final stoppedAt = t.lastStoppedAt;
    if (stoppedAt != null &&
        t.lastStoppedSessionKey == '${termin.datumIso}|${termin.grad}|${termin.vreme}') {
      const cooldown = Duration(seconds: 45);
      final since = DateTime.now().difference(stoppedAt);
      if (since < cooldown) {
        debugPrint('[V3VozacScreen] auto-start cooldown ${(cooldown - since).inSeconds}s (${termin.grad} ${termin.vreme})');
        _autoStartTimer = Timer(cooldown - since, () => unawaited(_scheduleAutoStart()));
        return;
      }
    }

    final delay = termin.polazak.subtract(v3AutoStartLeadTime).difference(V3BelgradeTime.now());
    if (delay > Duration.zero) {
      debugPrint('[V3VozacScreen] auto-start za ${delay.inSeconds}s (${termin.grad} ${termin.vreme})');
      _autoStartTimer = Timer(delay, () => unawaited(_scheduleAutoStart()));
      return;
    }

    final vozacId = (_efektivniVozac?.id?.toString() ?? '').trim();
    if (vozacId.isEmpty) {
      if (mounted) V3AppSnackBar.error(context, _tr('nemogucIdentifikovatiVozaca'));
      return;
    }

    _autoStartInProgress = true;
    try {
      debugPrint('[V3VozacScreen] auto-start → ${termin.grad} ${termin.vreme}');
      var result = await V3VozacLocationTrackingService.instance.start(
        vozacId: vozacId,
        datumIso: termin.datumIso,
        grad: termin.grad,
        vreme: termin.vreme,
      );

      // Always / Settings (Huawei/Android/iOS) — vodi u podešavanja pa retry.
      final needsLocationSettings = result == V3TrackingStartResult.permissionAlwaysRequired ||
          result == V3TrackingStartResult.permissionDenied ||
          result == V3TrackingStartResult.permissionDeniedForever;
      if (!result.isSuccess && needsLocationSettings && mounted) {
        final granted = await V3RolePermissionService.promptAlwaysLocationIfNeeded(context);
        if (granted && mounted) {
          result = await V3VozacLocationTrackingService.instance.start(
            vozacId: vozacId,
            datumIso: termin.datumIso,
            grad: termin.grad,
            vreme: termin.vreme,
          );
        }
      }

      if (!mounted) return;
      final running = result.isSuccess;
      V3StateUtils.safeSetState(this, () => _isNavigating = running);
      if (running) {
        final label = '${termin.grad} ${termin.vreme}';
        V3AppSnackBar.success(
          context,
          _tr('trackingAktivanZaTermin').replaceAll('%GRAD%', termin.grad).replaceAll('%VREME%', termin.vreme),
        );
        debugPrint('[V3VozacScreen] auto-start OK $label (UI ostaje na $_selectedGrad $_selectedVreme)');
      } else {
        V3AppSnackBar.error(context, _tr(result.errorL10nKey ?? 'nemogucIdentifikovatiVozaca'));
      }
    } finally {
      _autoStartInProgress = false;
    }
  }

  bool _isPutnikEntryCompleted(_PutnikEntry item) {
    final entry = item.entry;
    if (entry == null) return false;
    final pokupljen = V3StatusPolicy.isTimestampSet(entry.pokupljenAt);
    final otkazan = V3StatusPolicy.isTimestampSet(entry.otkazanoAt);
    return pokupljen || otkazan;
  }

  /// True kad aktivni tracking slot nema više putnika za pokupiti
  /// (svi pokupljeni ili otkazani).
  bool _allTrackedPassengersCompleted() {
    final t = V3VozacLocationTrackingService.instance;
    if (!t.isRunning) return false;

    if (_isViewingTrackedTermin) {
      if (_mojiPutnici.isEmpty) return false;
      return _mojiPutnici.every(_isPutnikEntryCompleted);
    }

    return !_terminHasActivePassengers(t.activeDatumIso, t.activeGrad, t.activeVreme);
  }

  /// Redosled grupa za sort kartica: aktivan(0) < pokupljen(1) < otkazan(2).
  /// Otkazan uvek na samom dnu, pokupljen odmah iznad njega, aktivni na vrhu.
  int _statusRank(_PutnikEntry item) {
    final entry = item.entry;
    if (entry == null) return 0;
    final otkazan = V3StatusPolicy.isTimestampSet(entry.otkazanoAt);
    if (otkazan) return 2;
    final pokupljen = V3StatusPolicy.isTimestampSet(entry.pokupljenAt);
    if (pokupljen) return 1;
    return 0;
  }

  void _rebuild() {
    final vozac = _efektivniVozac;
    if (vozac == null) return;
    final rm = V3MasterRealtimeManager.instance;

    final selectedVNorm = V3BelgradeTime.normalizeToHHmm(_selectedVreme);

    // 1. Moji termini za ovaj datum (izvor dodele: v3_trenutna_dodela)
    final assignedRows = _assignedOperativnaRows(
      datumIso: _selectedDatumIso,
      onlyEligible: false,
    );

    final assignedSlotRows = _assignedSlotTermRows(
      datumIso: _selectedDatumIso,
    );

    final termsById = <String, Map<String, dynamic>>{};
    for (final row in assignedRows) {
      final entryId = row['id']?.toString() ?? '';
      if (entryId.isEmpty) continue;
      termsById[entryId] = row;
    }
    for (final row in assignedSlotRows) {
      final entryId = row['id']?.toString() ?? '';
      if (entryId.isEmpty) continue;
      termsById.putIfAbsent(entryId, () => row);
    }

    _mojiTermini = termsById.values.toList();

    // Ako selektovani grad/vreme ne odgovara nijednom terminu, izaberi prvi dostupni i ponovi rebuild
    final terminPostoji = _mojiTermini.any((t) =>
        t['grad']?.toString().toUpperCase() == _selectedGrad &&
        V3BelgradeTime.normalizeToHHmm(t['vreme']?.toString()) == selectedVNorm);

    if (!terminPostoji) {
      final stariGrad = _selectedGrad;
      final staroVreme = _selectedVreme;
      _selectFirstTermin();
      final terminPromenjen = _selectedGrad != stariGrad || _selectedVreme != staroVreme;
      if (terminPromenjen && _selectedVreme.isNotEmpty) {
        // Izabran prvi dostupan termin — odmah ponovi rebuild sa novim vrednostima
        _rebuild();
        return;
      }
      // Nema termina za ovaj dan — prikaži prazno
      V3StateUtils.safeSetState(this, () => _mojiPutnici = []);
      _syncAnimatedPutnici(const []);
      if (!V3VozacLocationTrackingService.instance.isRunning) {
        _scheduleAutoStart();
      }
      return;
    }

    // 2. Putnici za ovaj dan/grad/vreme — svi putnici slota pripadaju
    //    vozaču slota (jedan vozač po slotu).

    // Najpre putnici sa dodelom (link ka slotu + GPS koordinate)
    final terminPutnici = _assignedOperativnaRows(
      datumIso: _selectedDatumIso,
      grad: _selectedGrad,
      vreme: selectedVNorm,
      onlyEligible: false,
    ).where((r) => _rowPutnikId(r).isNotEmpty);

    // Redovi bez duplikata po operativna ID
    final allSelectedRowsById = <String, Map<String, dynamic>>{};
    for (final row in terminPutnici) {
      final entryId = row['id']?.toString();
      if (entryId == null || entryId.isEmpty) continue;
      allSelectedRowsById.putIfAbsent(entryId, () => row);
    }

    // Uključi i ostale putnike iz tog termina (svi pripadaju vozaču slota)
    for (final raw in rm.operativnaNedeljaCache.values) {
      final rowDatum = V3BelgradeTime.parseIsoDatePart(raw['datum'] as String? ?? '');
      final rowGrad = raw['grad']?.toString().toUpperCase() ?? '';
      final rowVreme = V3BelgradeTime.normalizeToHHmm(raw['polazak_at']?.toString());
      if (rowDatum != _selectedDatumIso || rowGrad != _selectedGrad || rowVreme != _selectedVreme) continue;
      if (_rowPutnikId(raw).isEmpty) continue;

      final entryId = raw['id']?.toString() ?? '';
      if (entryId.isEmpty) continue;

      // Već dodat gore kroz dodelu
      if (_assignedOperativnaIds.contains(entryId)) continue;

      final row = Map<String, dynamic>.from(raw);
      row['vreme'] = row['vreme'] ?? row['polazak_at'];
      allSelectedRowsById.putIfAbsent(entryId, () => row);
    }

    // 3. Za svaki red izgradimo _PutnikEntry iz operativna_nedelja
    final putnici = <_PutnikEntry>[];
    for (final row in allSelectedRowsById.values) {
      final putnikId = _rowPutnikId(row);
      final putnikData = putnikId.isNotEmpty ? rm.putniciCache[putnikId] : null;
      if (putnikData == null) continue;

      final entryId = row['id']?.toString() ?? '';
      final V3Putnik putnik = V3Putnik.fromJson(putnikData);

      // Pronađi entry iz operativna_nedelja za ovaj red
      V3OperativnaNedeljaEntry? entry;
      Map<String, dynamic>? matchedEntryData;
      if (entryId.isNotEmpty) {
        matchedEntryData = rm.operativnaNedeljaCache[entryId];
      }

      if (matchedEntryData != null) {
        entry = V3OperativnaNedeljaEntry.fromJson(matchedEntryData);
      }

      putnici.add(
        _PutnikEntry(
          putnik: putnik,
          entry: entry,
          rowId: entryId,
        ),
      );
    }

    final putniciZaPrikaz = _sortPutniciForDisplay(putnici);
    final nextSig = _putniciSignature(putniciZaPrikaz);
    final listChanged = nextSig != _lastPutniciSignature;
    if (listChanged) {
      V3StateUtils.safeSetState(this, () {
        _mojiPutnici = putniciZaPrikaz;
        _lastPutniciSignature = nextSig;
      });
      _syncAnimatedPutnici(putniciZaPrikaz);
    } else {
      _mojiPutnici = putniciZaPrikaz;
      _replaceAnimPutniciData(putniciZaPrikaz);
    }

    // Sigurnosna mreža: ETA redosled samo na tracking terminu.
    // Drugi termini ostaju slobodni za pregled/akcije.
    if (_isViewingTrackedTermin) {
      _refreshPutniciOrderFromEtaCache();
      unawaited(_syncPassengersToSlotIfNeeded());
      unawaited(_syncMapRouteIfNeeded(reason: 'realtime_refresh'));
    }

    if (!V3VozacLocationTrackingService.instance.isRunning) {
      _scheduleAutoStart();
    }
  }

  void _selectFirstTermin() {
    if (_mojiTermini.isEmpty) return;

    final first = _mojiTermini.first;
    final grad = first['grad']?.toString().toUpperCase() ?? '';
    final vreme = first['vreme']?.toString() ?? '';
    if (grad.isEmpty || vreme.isEmpty) return;

    final normalized = V3BelgradeTime.normalizeToHHmm(vreme);
    if (normalized.isEmpty) return;

    _selectedGrad = grad;
    _selectedVreme = normalized;
  }

  String get _selectedDay => V3DanHelper.fullName(_selectedDate);

  String get _selectedDatumIso {
    return V3DanHelper.toIsoDate(_selectedDate);
  }

  String? get _neradanRazlog => getNeradanDanRazlog(datumIso: _selectedDatumIso, grad: _selectedGrad);

  void _onPolazakChanged(String grad, String vreme) {
    final normalizedGrad = grad.toUpperCase();
    final normalizedVreme = V3BelgradeTime.normalizeToHHmm(vreme);
    setState(() {
      _selectedGrad = normalizedGrad;
      _selectedVreme = normalizedVreme;
      _resetMapSyncState();
    });
    _rebuild();
  }

  void _onDaySelected(String day) {
    final vozac = _efektivniVozac;
    if (vozac == null) return;
    final previousDate = V3DanHelper.dateOnly(_selectedDate);
    final previousGrad = _selectedGrad;
    final previousVreme = V3BelgradeTime.normalizeToHHmm(_selectedVreme);

    final dayAbbr = V3DanHelper.workdayAbbrFromFullName(day);
    final dayIso = V3DanHelper.datumIsoZaDanAbbrUTekucojSedmici(
      dayAbbr,
      anchor: V3DanHelper.schedulingWeekAnchor(),
    );
    final parsedDayDate = V3BelgradeTime.parseDatum(dayIso);
    if (parsedDayDate == null) return;
    final selectedDayDate = V3DanHelper.dateOnly(parsedDayDate);
    final dayTerms = [
      ..._assignedOperativnaRows(
        datumIso: dayIso,
        onlyEligible: true,
      ),
      ..._assignedSlotTermRows(
        datumIso: dayIso,
      ),
    ];

    final currentVremeNorm = V3BelgradeTime.normalizeToHHmm(_selectedVreme);
    final hasCurrentSelection = dayTerms.any(
      (row) =>
          (row['grad']?.toString().toUpperCase() ?? '') == _selectedGrad &&
          V3BelgradeTime.normalizeToHHmm(row['vreme']?.toString()) == currentVremeNorm,
    );

    Map<String, dynamic>? bestTerm;
    if (dayTerms.isNotEmpty && !hasCurrentSelection) {
      final now = V3BelgradeTime.now();
      final nowMinutes = now.hour * 60 + now.minute;
      dayTerms.sort((a, b) {
        final aTime = V3BelgradeTime.normalizeToHHmm(a['vreme']?.toString());
        final bTime = V3BelgradeTime.normalizeToHHmm(b['vreme']?.toString());
        final aDiff = _timeToMinutes(aTime) < 0 ? 99999 : (_timeToMinutes(aTime) - nowMinutes).abs();
        final bDiff = _timeToMinutes(bTime) < 0 ? 99999 : (_timeToMinutes(bTime) - nowMinutes).abs();
        if (aDiff != bDiff) return aDiff.compareTo(bDiff);
        final ga = a['grad']?.toString().toUpperCase() ?? '';
        final gb = b['grad']?.toString().toUpperCase() ?? '';
        final byGrad = ga.compareTo(gb);
        if (byGrad != 0) return byGrad;
        return aTime.compareTo(bTime);
      });
      bestTerm = dayTerms.first;
    }

    if (!mounted) return;
    setState(() {
      _selectedDate = selectedDayDate;

      if (bestTerm != null) {
        _selectedGrad = bestTerm['grad']?.toString().toUpperCase() ?? _selectedGrad;
        _selectedVreme = V3BelgradeTime.normalizeToHHmm(bestTerm['vreme']?.toString());
      } else if (dayTerms.isEmpty) {
        _selectedVreme = '';
      }

      if (dayTerms.isNotEmpty && _selectedVreme.isEmpty) {
        final firstTerm = dayTerms.first;
        _selectedGrad = firstTerm['grad'].toString().toUpperCase();
        _selectedVreme = V3BelgradeTime.normalizeToHHmm(firstTerm['vreme'].toString());
      }
      _resetMapSyncState();
    });

    _rebuild();
  }

  Future<void> _logout() async {
    final ok = await V3DialogHelper.showConfirmDialog(
      context,
      title: _tr('logout'),
      message: _tr('logoutPitanje'),
      confirmText: _tr('logout'),
      cancelText: _tr('otkazi'),
      isDangerous: true,
    );
    if (ok == true && mounted) {
      debugPrint('[V3VozacScreen] stop reason=logout');
      V3VozacLocationTrackingService.instance.stop();

      // Oslobodi uređaj slot u bazi pre brisanja lokalne sesije
      final vozacId = V3VozacService.currentVozac?.id ?? '';
      if (vozacId.isNotEmpty) {
        final deviceId = await V3DeviceIdentityService.getStableDeviceId();
        await V3PushTokenEdgeService.releaseDeviceSlot(
          v3AuthId: vozacId,
          installationId: deviceId,
        );
      }

      V3VozacService.currentVozac = null;
      await V3ClosedAuthService.clearManualSmsVozacPhone();
      await V3ClosedAuthService.clearManualSmsPutnikPhone();
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        V3SmoothPageRoute<void>(screen: const V3WelcomeScreen()),
        (r) => false,
      );
    }
  }

  int _getPutnikCount(String grad, String vreme) {
    final rm = V3MasterRealtimeManager.instance;
    final vozac = V3VozacService.currentVozac;
    if (vozac == null) return 0;

    final vremeNorm = V3BelgradeTime.normalizeToHHmm(vreme);
    final gradUp = grad.toUpperCase();

    bool hasActivePutnik(Map<String, dynamic> row) {
      final putnikId = _rowPutnikId(row);
      if (putnikId.isEmpty) return false;
      final putnik = rm.putniciCache[putnikId];
      return putnik != null;
    }

    // Merge: putnik-level dodela + slot putnici (naknadno dodani)
    final rowsById = <String, Map<String, dynamic>>{};

    for (final row in _assignedOperativnaRows(
      datumIso: _selectedDatumIso,
      grad: gradUp,
      vreme: vremeNorm,
    ).where(hasActivePutnik)) {
      final id = row['id']?.toString();
      if (id != null && id.isNotEmpty) rowsById.putIfAbsent(id, () => row);
    }

    for (final raw in rm.operativnaNedeljaCache.values) {
      final rowDatum = V3BelgradeTime.parseIsoDatePart(raw['datum'] as String? ?? '');
      final rowGrad = raw['grad']?.toString().toUpperCase() ?? '';
      final rowVreme = V3BelgradeTime.normalizeToHHmm(raw['polazak_at']?.toString());
      if (rowDatum != _selectedDatumIso || rowGrad != gradUp || rowVreme != vremeNorm) continue;
      if (_rowPutnikId(raw).isEmpty) continue;

      final entryId = raw['id']?.toString() ?? '';
      if (entryId.isEmpty) continue;
      if (rowsById.containsKey(entryId)) continue;

      final row = Map<String, dynamic>.from(raw);
      row['vreme'] = row['vreme'] ?? row['polazak_at'];
      if (!hasActivePutnik(row)) continue;
      rowsById[entryId] = row;
    }

    return V3StatusPolicy.countOccupiedSeatsForSlot<Map<String, dynamic>>(
      items: rowsById.values,
      grad: gradUp,
      vreme: vremeNorm,
      includeItem: (row) {
        final putnikId = _rowPutnikId(row);
        final tip = (rm.putniciCache[putnikId]?['tip_putnika'] as String?)?.toLowerCase().trim();
        return tip != 'posiljka';
      },
      gradOf: (row) => row['grad']?.toString(),
      vremeOf: (row) => row['vreme']?.toString() ?? row['polazak_at']?.toString(),
      statusOf: (row) => row['status']?.toString(),
      otkazanoAtOf: (row) => row['otkazano_at'],
    );
  }

  String _oppositeGrad(String grad) {
    switch (grad.trim().toUpperCase()) {
      case 'BC':
        return 'VS';
      case 'VS':
        return 'BC';
      default:
        return '';
    }
  }

  Future<V3RouteWaypoint?> _resolveFixedOppositeDestination() async {
    final opposite = _oppositeGrad(_selectedGrad);
    if (opposite.isEmpty) return null;

    // Hardcoded koordinate centara gradova — pouzdanije od Nominatim geocodinga
    final center = V3GeoUtils.gradCenterCoord(opposite);
    if (center != null) {
      return V3RouteWaypoint(
        id: '__fixed_destination_$opposite',
        label: _tr('ciljGrad').replaceAll('%GRAD%', opposite),
        coordinate: V3RouteCoordinate(latitude: center.lat, longitude: center.lng),
      );
    }

    // Fallback na Nominatim ako grad nije hardcoded
    final cityLabel = V3GeoUtils.gradLabelForGeocoding(opposite);
    final coordinate = await V3AddressCoordinateService.instance.resolveCoordinate(
      adresaId: null,
      fallbackQuery: '$cityLabel, Srbija',
    );
    if (coordinate == null) return null;

    return V3RouteWaypoint(
      id: '__fixed_destination_$opposite',
      label: _tr('ciljGrad').replaceAll('%GRAD%', opposite),
      coordinate: coordinate,
    );
  }

  // _resolveAdresaIdForEntry() je uklonjena jer se koristi samo u ručnom START-u koji je onemogućen

  String _passengersSignature() {
    final preostali = _mojiPutnici.where((p) => !_isPutnikEntryCompleted(p));
    return preostali
        .map((p) =>
            '${p.putnik.id}|${p.entry?.id ?? ""}|${p.entry?.koristiSekundarnu ?? false}|${p.entry?.adresaIdOverride ?? ""}')
        .join(',');
  }

  Future<void> _syncPassengersToSlotIfNeeded() async {
    // Sync koordinata samo za aktivni tracking termin — ne diraj drugi slot.
    if (!_isViewingTrackedTermin) return;
    final sig = _passengersSignature();
    if (sig == _lastSyncedPassengersSignature) return;
    _lastSyncedPassengersSignature = sig;
    unawaited(_syncPassengersToSlot());
  }

  Future<void> _syncPassengersToSlot() async {
    final vozacId = (_efektivniVozac?.id?.toString() ?? '').trim();
    if (vozacId.isEmpty || _selectedGrad.isEmpty || _selectedVreme.isEmpty) return;

    // NAPOMENA: šaljemo SVE putnike (uključujući pokupljene/otkazane), ne samo
    // preostale. Koordinate se upisuju u v3_trenutna_dodela po termin_id —
    // jedini izvor istine za "da li je putnik završen" je
    // v3_operativna_nedelja.pokupljen_at/otkazano_at.
    final passengerData = <Map<String, dynamic>>[];
    for (final item in _mojiPutnici) {
      final terminId = (item.entry?.id ?? '').trim();
      if (terminId.isEmpty) continue;

      final grad = (item.entry?.grad ?? _selectedGrad).trim().toUpperCase();
      final waypoint = await _routeWaypointResolverService.resolveWaypointForPutnikModel(
        putnik: item.putnik,
        grad: grad,
        koristiSekundarnu: item.entry?.koristiSekundarnu ?? false,
        adresaIdOverride: (item.entry?.adresaIdOverride ?? '').trim(),
        waypointId: item.putnik.id,
        waypointLabel: item.putnik.imePrezime,
      );
      if (waypoint == null) {
        debugPrint(
            '[SYNC] waypoint nije razrešen za putnika ${item.putnik.imePrezime} (${item.putnik.id}), preskačem iz ETA');
        continue;
      }

      passengerData.add(<String, dynamic>{
        'putnik_id': item.putnik.id,
        'termin_id': terminId,
        'lat': waypoint.coordinate.latitude,
        'lng': waypoint.coordinate.longitude,
      });
    }

    try {
      await V3TrenutnaDodelaSlotService.syncPassengerCoordinates(passengerData);
      debugPrint('[SYNC] passengers synced to slot: ${passengerData.length}');
    } catch (e) {
      debugPrint('[SYNC] syncPassengerCoordinates error: $e');
      return;
    }

    // Odmah GPS+ETA tick — UI (sort/mapa) ide preko onEtaTick stream-a.
    if (_etaReoptimizeInFlight || !_isNavigating) return;
    _etaReoptimizeInFlight = true;
    try {
      final etaResult = await V3VozacLocationTrackingService.instance.fetchPositionAndComputeEta();
      debugPrint('[SYNC] immediate re-optimize order: ${etaResult.order}');
    } catch (e) {
      debugPrint('[SYNC] immediate re-optimize error: $e');
    } finally {
      _etaReoptimizeInFlight = false;
    }
  }

  Future<({List<V3RouteWaypoint> waypoints, int unresolvedCount})> _resolveWaypointsForCurrentOrder() async {
    final sortedAll = _sortPutniciForDisplay(List<_PutnikEntry>.from(_mojiPutnici));
    if (!mounted) {
      return (waypoints: const <V3RouteWaypoint>[], unresolvedCount: 0);
    }
    final sameOrder = sortedAll.length == _mojiPutnici.length &&
        List.generate(sortedAll.length, (i) => sortedAll[i].putnik.id).join('|') ==
            _mojiPutnici.map((p) => p.putnik.id).join('|');
    if (!sameOrder) {
      setState(() => _mojiPutnici = sortedAll);
      _syncAnimatedPutnici(sortedAll);
    } else {
      _mojiPutnici = sortedAll;
      _replaceAnimPutniciData(sortedAll);
    }

    final preostali = sortedAll.where((item) => !_isPutnikEntryCompleted(item)).toList(growable: false);
    debugPrint('[WAYPOINTS] resolving ${preostali.length} preostalih (od ${sortedAll.length} ukupno)...');
    final waypointTasks = preostali.map((item) async {
      final grad = (item.entry?.grad ?? _selectedGrad).trim().toUpperCase();
      final waypoint = await _routeWaypointResolverService.resolveWaypointForPutnikModel(
        putnik: item.putnik,
        grad: grad,
        koristiSekundarnu: item.entry?.koristiSekundarnu ?? false,
        adresaIdOverride: (item.entry?.adresaIdOverride ?? '').trim(),
        waypointId: item.putnik.id,
        waypointLabel: item.putnik.imePrezime,
      );
      debugPrint('[WAYPOINTS] ${item.putnik.imePrezime}: waypoint=${waypoint != null}');

      return waypoint;
    }).toList(growable: false);

    final resolvedOrNull = await Future.wait(waypointTasks);
    final resolved = <V3RouteWaypoint>[];
    final skipped = <String>[];
    for (var i = 0; i < preostali.length; i++) {
      final waypoint = resolvedOrNull[i];
      if (waypoint == null) {
        skipped.add(preostali[i].putnik.imePrezime);
        continue;
      }
      resolved.add(waypoint);
    }
    debugPrint(
      '[WAYPOINTS] cards=${preostali.map((p) => p.putnik.imePrezime).join(' > ')} '
      'here=${resolved.map((w) => w.label).join(' > ')} '
      'skipped=${skipped.isEmpty ? '-' : skipped.join(', ')}',
    );
    return (waypoints: resolved, unresolvedCount: skipped.length);
  }

  Future<
      ({
        List<V3RouteWaypoint> waypointsToOpen,
        int unresolvedCount,
      })?> _buildHereRouteWaypoints() async {
    final resolveResult = await _resolveWaypointsForCurrentOrder();
    var resolved = resolveResult.waypoints;
    final unresolvedCount = resolveResult.unresolvedCount;

    if (resolved.isEmpty) {
      if (mounted) {
        V3AppSnackBar.error(context, _tr('rutaNemaKoordinate'));
      }
      return null;
    }

    final fixedDestination = await _resolveFixedOppositeDestination();
    final waypointsToOpen = <V3RouteWaypoint>[
      ...resolved,
      if (fixedDestination != null) fixedDestination,
    ];

    return (
      waypointsToOpen: waypointsToOpen,
      unresolvedCount: unresolvedCount,
    );
  }

  String _routeSignatureFromWaypoints(List<V3RouteWaypoint> waypoints) {
    return waypoints
        .map((w) => '${w.id}|${w.coordinate.latitude.toStringAsFixed(6)}|${w.coordinate.longitude.toStringAsFixed(6)}')
        .join('>');
  }

  Future<void> _syncMapRouteIfNeeded({required String reason}) async {
    // HERE resync samo dok gledaš isti termin kao tracking sesija.
    if (!_isViewingTrackedTermin || !_hasSentRouteToMap || _mapResyncInFlight) return;

    final preparedRoute = await _buildHereRouteWaypoints();
    if (preparedRoute == null) return;

    final signature = _routeSignatureFromWaypoints(preparedRoute.waypointsToOpen);
    if (signature == _lastSentRouteSignature) return;

    _mapResyncInFlight = true;
    try {
      final result = await V3NavigationAppLauncherService.launchHereWeGo(
        waypoints: preparedRoute.waypointsToOpen,
      );
      if (result == V3HereWeGoLaunchResult.opened) {
        _lastSentRouteSignature = signature;
        debugPrint('[V3VozacScreen] map route synced ($reason)');
      } else {
        debugPrint('[V3VozacScreen] map route sync skipped ($reason): $result');
      }
    } catch (e) {
      debugPrint('[V3VozacScreen] map route sync error ($reason): $e');
    } finally {
      _mapResyncInFlight = false;
    }
  }

  Future<void> _handleOpenMap() async {
    if (!_isNavigating) {
      if (mounted) V3AppSnackBar.warning(context, _tr('zapocniVoznjuPrviPuta'));
      return;
    }

    // Mapa prati tracking sesiju, ne UI pregled drugog termina.
    if (!_isViewingTrackedTermin) {
      final t = V3VozacLocationTrackingService.instance;
      if (mounted) {
        V3AppSnackBar.warning(
          context,
          _tr('mapaSamoZaAktivniTermin').replaceAll('%GRAD%', t.activeGrad).replaceAll('%VREME%', t.activeVreme),
        );
      }
      return;
    }

    if (_mojiPutnici.isEmpty) {
      if (mounted) V3AppSnackBar.warning(context, _tr('nemaPutnikaZaTermin'));
      return;
    }

    final preparedRoute = await _buildHereRouteWaypoints();
    if (preparedRoute == null) return;
    final waypointsToOpen = preparedRoute.waypointsToOpen;

    final result = await V3NavigationAppLauncherService.launchHereWeGo(
      waypoints: waypointsToOpen,
    );
    if (!mounted) return;

    switch (result) {
      case V3HereWeGoLaunchResult.opened:
        _hasSentRouteToMap = true;
        _lastSentRouteSignature = _routeSignatureFromWaypoints(waypointsToOpen);
        V3AppSnackBar.success(context, _tr('hereWeGoOtvoren'));
      case V3HereWeGoLaunchResult.notInstalled:
        V3NavigationAppLauncherService.showInstallPrompt(
          context,
          message: _tr('hereWeGoInstallTitle'),
          actionLabel: _tr('hereWeGoInstallAction'),
        );
      case V3HereWeGoLaunchResult.noWaypoints:
        V3AppSnackBar.error(context, _tr('rutaNemaKoordinate'));
      case V3HereWeGoLaunchResult.failed:
        V3AppSnackBar.error(context, _tr('mapaNijeOtvorena'));
    }
  }

  /// Vraća true ako termin (datum/grad/vreme) ima barem jednog putnika
  /// koji nije pokupljen, otkazan ili odbijen.
  bool _terminHasActivePassengers(String datumIso, String grad, String vreme) {
    final rm = V3MasterRealtimeManager.instance;
    final vozac = _efektivniVozac;
    if (vozac == null) return false;
    final gradUp = grad.toUpperCase();
    final vremeNorm = V3BelgradeTime.normalizeToHHmm(vreme);

    bool isActive(Map<String, dynamic> row) {
      return V3StatusPolicy.canAssign(
        status: row['status']?.toString(),
        otkazanoAt: row['otkazano_at'],
        pokupljenAt: row['pokupljen_at'],
      );
    }

    // 1. Putnici sa dodelom (link ka slotu)
    for (final row in _assignedOperativnaRows(
      datumIso: datumIso,
      grad: gradUp,
      vreme: vremeNorm,
      onlyEligible: false,
    )) {
      if (_rowPutnikId(row).isEmpty) continue;
      if (isActive(row)) return true;
    }

    // 2. Ostali putnici iz istog termina (svi pripadaju vozaču slota)
    for (final raw in rm.operativnaNedeljaCache.values) {
      final rowDatum = V3BelgradeTime.parseIsoDatePart(raw['datum'] as String? ?? '');
      final rowGrad = raw['grad']?.toString().toUpperCase() ?? '';
      final rowVreme = V3BelgradeTime.normalizeToHHmm(raw['polazak_at']?.toString());
      if (rowDatum != datumIso || rowGrad != gradUp || rowVreme != vremeNorm) continue;
      if (_rowPutnikId(raw).isEmpty) continue;

      final entryId = raw['id']?.toString() ?? '';
      if (entryId.isEmpty) continue;
      if (_assignedOperativnaIds.contains(entryId)) continue;

      if (isActive(raw)) return true;
    }

    return false;
  }

  /// Svi termini danas koji imaju bar jednog aktivnog putnika, sortirani po polasku.
  List<({String datumIso, String grad, String vreme, DateTime polazak})> _activeTerminCandidates() {
    final now = V3BelgradeTime.now();
    final todayIso = V3DanHelper.toIsoDate(now);

    final seen = <String>{};
    final candidates = <({String datumIso, String grad, String vreme, DateTime polazak})>[];

    for (final row in [
      ..._assignedOperativnaRows(datumIso: todayIso),
      ..._assignedSlotTermRows(datumIso: todayIso),
    ]) {
      final datum = V3BelgradeTime.parseIsoDatePart(row['datum']?.toString() ?? '');
      final grad = row['grad']?.toString().toUpperCase() ?? '';
      final vreme = V3BelgradeTime.normalizeToHHmm(row['vreme']?.toString() ?? row['polazak_at']?.toString());
      final key = '$datum|$grad|$vreme';
      if (datum.isEmpty || grad.isEmpty || vreme.isEmpty || !seen.add(key)) continue;

      final polazak = v3PolazakDateTime(datumIso: datum, vreme: vreme);
      if (polazak == null) continue;
      // Kandidati = termini sa aktivnim putnicima; hard-stop granicu
      // primenjuje pozivalac (v3TrackingHardStop / v3IsTrackingWindowOpen).
      if (!_terminHasActivePassengers(datum, grad, vreme)) continue;

      candidates.add((datumIso: datum, grad: grad, vreme: vreme, polazak: polazak));
    }

    candidates.sort((a, b) => a.polazak.compareTo(b.polazak));
    return candidates;
  }

  /// Najbliži termin danas u T-15 prozoru (nezavisno od UI selektora).
  ({String datumIso, String grad, String vreme, DateTime polazak})? _findAutoStartTermin() {
    final now = V3BelgradeTime.now();
    // Termini preko hard-stopa nisu kandidati — inače bi zaglavljeni termin
    // (nefinalizovan putnik) večno re-startovao tracking.
    final candidates =
        _activeTerminCandidates().where((c) => now.isBefore(c.polazak.add(v3TrackingHardStop))).toList();
    if (candidates.isEmpty) return null;

    // Prvo aktivan prozor (T-15..hard-stop), inače najraniji budući.
    for (final c in candidates) {
      if (v3IsTrackingWindowOpen(polazakAt: c.polazak, now: now)) return c;
    }
    return candidates.first;
  }

  /// Sledeći termin (kasniji polazak od trenutno aktivnog) čiji je T-15
  /// prozor već otvoren — koristi se za prisilan prelaz kad prethodni
  /// termin ostane zaglavljen (npr. zaboravljen pokupljen/otkazan).
  ({String datumIso, String grad, String vreme, DateTime polazak})? _findForceSwitchTermin({
    required DateTime? activePolazak,
    required String activeGrad,
  }) {
    final now = V3BelgradeTime.now();
    for (final c in _activeTerminCandidates()) {
      final isLater = activePolazak == null || c.polazak.isAfter(activePolazak);
      if (!isLater) continue;
      if (v3IsTrackingWindowOpen(polazakAt: c.polazak, now: now)) return c;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final vozac = V3VozacService.currentVozac;

    if (_isLoading) {
      return V3PazarListener(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: V3ContainerUtils.backgroundContainer(
            gradient: V3ThemeManager().currentGradient,
            child: const Center(child: CircularProgressIndicator(color: Colors.white)),
          ),
        ),
      );
    }

    // Termini za BottomNavBar — iz assigned ID-jeva + slot rezervacija
    final rm = V3MasterRealtimeManager.instance;
    String normV(String? v) {
      if (v == null || v.isEmpty) return '';
      final p = v.split(':');
      if (p.length >= 2) {
        final hour = int.tryParse(p[0]) ?? 0;
        final minute = int.tryParse(p[1]) ?? 0;
        return V3DanHelper.formatVreme(hour, minute);
      }
      return v;
    }

    final bcVremenaSet = <String>{};
    final vsVremenaSet = <String>{};
    for (final t in _mojiTermini) {
      final g = t['grad']?.toString().toUpperCase() ?? '';
      final v = normV(t['vreme']?.toString());
      if (v.isEmpty) continue;
      if (g == 'BC') bcVremenaSet.add(v);
      if (g == 'VS') vsVremenaSet.add(v);
    }
    for (final r in _assignedOperativnaRows(datumIso: _selectedDatumIso, onlyEligible: true)) {
      final g = r['grad']?.toString().toUpperCase() ?? '';
      final v = normV(r['vreme']?.toString());
      if (v.isEmpty) continue;
      if (g == 'BC') bcVremenaSet.add(v);
      if (g == 'VS') vsVremenaSet.add(v);
    }
    final bcVremenaToShow = bcVremenaSet.toList()..sort();
    final vsVremenaToShow = vsVremenaSet.toList()..sort();
    final textScaleFactor = MediaQuery.textScalerOf(context).scale(1.0);
    final headerScaleExtra = (textScaleFactor - 1.0).clamp(0.0, 0.7).toDouble();
    final appBarHeight = 122 + (headerScaleExtra * 20);
    final appBarButtonHeight = 30 + (headerScaleExtra * 6);

    return V3PazarListener(
      child: StreamBuilder<int>(
        stream: rm.tablesRevisionStream(
          const [
            'v3_operativna_nedelja',
            'v3_auth',
            'v3_adrese',
            'v3_kapacitet_slots',
            'v3_app_settings',
            'v3_finansije',
          ],
        ),
        builder: (context, snapshot) {
          final tick = snapshot.data;
          if (tick != null && tick != _lastRealtimeTick) {
            _lastRealtimeTick = tick;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _rebuild();
            });
          }

          return V3ContainerUtils.backgroundContainer(
            gradient: V3ThemeManager().currentGradient,
            child: Scaffold(
              backgroundColor: Colors.transparent,
              appBar: AppBar(
                automaticallyImplyLeading: false,
                backgroundColor: Colors.transparent,
                elevation: 0,
                toolbarHeight: appBarHeight,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.only(
                    bottomLeft: Radius.circular(25),
                    bottomRight: Radius.circular(25),
                  ),
                ),
                flexibleSpace: V3ContainerUtils.styledContainer(
                  backgroundColor: Theme.of(context).glassContainer,
                  border: Border.all(color: Theme.of(context).glassBorder, width: 1.5),
                  borderRadius: const BorderRadius.only(
                    bottomLeft: Radius.circular(25),
                    bottomRight: Radius.circular(25),
                  ),
                  padding: EdgeInsets.zero,
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          // ── Red 1: Registracija kombija za selektovani slot ──
                          _buildKombiRegistracijaDisplay(context),
                          const SizedBox(height: 1),
                          // ── Red 1b: Datum | Dan ──
                          _buildDigitalDateDisplay(context, vozac),
                          const SizedBox(height: 4),
                          // ── Red 2: Kompaktni gumbi ──
                          Row(
                            children: [
                              // STATUS: Tracking (samo auto-start, nema ručnog dugmeta)
                              Expanded(
                                flex: 2,
                                child: _isViewingTrackedTermin
                                    ? GestureDetector(
                                        onTap: _isViewingTrackedTermin ? null : _jumpToTrackingTermin,
                                        child: _buildAppBarBtn(
                                          context: context,
                                          label: _tr('statusAktivno'),
                                          color: Colors.greenAccent,
                                          height: appBarButtonHeight,
                                          onTap: null,
                                        ),
                                      )
                                    : _buildAppBarBtn(
                                        context: context,
                                        label: _tr('statusCeka'),
                                        color: Colors.grey,
                                        height: appBarButtonHeight,
                                        onTap: null,
                                      ),
                              ),
                              const SizedBox(width: 4),
                              // MAPA — dostupna kada je tracking aktivan
                              Expanded(
                                flex: 2,
                                child: _buildAppBarBtn(
                                  context: context,
                                  label: _tr('mapaDugme'),
                                  color: (!_isNavigating)
                                      ? Colors.grey // Inaktivno dok tracking nije aktivan
                                      : Colors.blue,
                                  height: appBarButtonHeight,
                                  onTap: () {
                                    if (!_isNavigating) {
                                      V3AppSnackBar.warning(context, _tr('rutaBiceDostupna'));
                                      return;
                                    }
                                    _handleOpenMap();
                                  },
                                ),
                              ),
                              const SizedBox(width: 4),
                              // Dan picker
                              Expanded(
                                flex: 2,
                                child: _buildDanPickerBtn(context, height: appBarButtonHeight),
                              ),
                              const SizedBox(width: 4),
                              // ⚙️ Popup meni — tema + logout
                              PopupMenuButton<String>(
                                onSelected: (val) async {
                                  if (val == 'tema') {
                                    await V3ThemeManager().nextTheme();
                                    V3StateUtils.safeSetState(this, () {});
                                    if (!mounted) return;
                                    V3AppSnackBar.info(context, _tr('temaPromenjena'));
                                  } else if (val == 'jezik') {
                                    const codes = ['sr', 'en', 'ru', 'de', 'zh'];
                                    final current = V3LocaleManager().currentLocale.languageCode;
                                    final idx = codes.indexOf(current);
                                    final next = codes[(idx + 1) % codes.length];
                                    await V3LocaleManager().changeLocale(Locale(next));
                                    V3StateUtils.safeSetState(this, () {});
                                    if (!mounted) return;
                                    V3AppSnackBar.info(context, _tr('jezikPromenjen'));
                                  } else if (val == 'promeni_pin') {
                                    final vozac = _efektivniVozac;
                                    final vozacAuthId = (vozac?.id?.toString() ?? '').trim();
                                    if (vozacAuthId.isEmpty) {
                                      V3AppSnackBar.error(context, _tr('nemogucIdentifikovatiVozaca'));
                                      return;
                                    }
                                    await V3DialogHelper.showDialogBuilder<void>(
                                      context: context,
                                      builder: (ctx) => _ChangePinDialog(v3AuthId: vozacAuthId),
                                    );
                                  } else if (val == 'logout') {
                                    _logout();
                                  }
                                },
                                itemBuilder: (_) => [
                                  PopupMenuItem(
                                    value: 'tema',
                                    child: Row(children: [
                                      const Icon(Icons.palette, color: Colors.purpleAccent),
                                      const SizedBox(width: 8),
                                      Text(_tr('promeniTemu')),
                                    ]),
                                  ),
                                  PopupMenuItem(
                                    value: 'jezik',
                                    child: Row(children: [
                                      const Icon(Icons.language, color: Colors.lightBlueAccent),
                                      const SizedBox(width: 8),
                                      Text(_tr('promeniJezik')),
                                    ]),
                                  ),
                                  PopupMenuItem(
                                    value: 'promeni_pin',
                                    child: Row(children: [
                                      const Icon(Icons.lock_reset_outlined, color: Colors.orangeAccent),
                                      const SizedBox(width: 8),
                                      Text(_tr('promeniPin')),
                                    ]),
                                  ),
                                  const PopupMenuDivider(),
                                  PopupMenuItem(
                                    value: 'logout',
                                    child: Row(children: [
                                      const Icon(Icons.logout, color: Colors.red),
                                      const SizedBox(width: 8),
                                      Text(_tr('logout')),
                                    ]),
                                  ),
                                ],
                                padding: EdgeInsets.zero,
                                child: V3ContainerUtils.iconContainer(
                                  width: V3ContainerUtils.responsiveHeight(context, 30),
                                  height: V3ContainerUtils.responsiveHeight(context, 30),
                                  backgroundColor: Colors.white.withValues(alpha: 0.1),
                                  borderRadiusGeometry: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.white.withValues(alpha: 0.35)),
                                  alignment: Alignment.center,
                                  child: const Icon(Icons.more_vert, color: Colors.white, size: 16),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              bottomNavigationBar: ValueListenableBuilder<String>(
                valueListenable: navBarTypeNotifier,
                builder: (context, navType, _) {
                  final neradanRazlog = _neradanRazlog;
                  if (neradanRazlog != null) {
                    return SafeArea(
                      child: Container(
                        margin: const EdgeInsets.fromLTRB(10, 4, 10, 8),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: Colors.red.withValues(alpha: 0.20),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.redAccent.withValues(alpha: 0.7)),
                        ),
                        child: Text(
                          _tr('slotoviZakljucaniZaRazlog')
                              .replaceAll('%DAN%', V3DanHelper.trFullName(_selectedDay))
                              .replaceAll('%RAZLOG%', neradanRazlog),
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    );
                  }

                  int? getKapacitet(String grad, String vreme) {
                    final datum = V3BelgradeTime.parseDatumOrToday(_selectedDatumIso);
                    return V3OperativnaNedeljaService.getKapacitetVozila(grad, vreme, datum);
                  }

                  return V3BottomNavBarSlotovi(
                    selectedGrad: _selectedGrad,
                    selectedVreme: _selectedVreme,
                    onPolazakChanged: _onPolazakChanged,
                    getPutnikCount: _getPutnikCount,
                    getKapacitet: getKapacitet,
                    bcVremena: bcVremenaToShow,
                    vsVremena: vsVremenaToShow,
                    activeGrad: _isNavigating ? V3VozacLocationTrackingService.instance.activeGrad : null,
                    activeVreme:
                        _isNavigating && _selectedDatumIso == V3VozacLocationTrackingService.instance.activeDatumIso
                            ? V3VozacLocationTrackingService.instance.activeVreme
                            : null,
                  );
                },
              ),
              body: _buildBody(),
            ),
          );
        },
      ),
    );
  }

  // ── SliverAnimatedList sync ──────────────────────────────────────────

  /// Kljuc kartice — operativna id kad postoji, inace putnik id.
  /// MORA biti jedinstven po redu: isti putnik.id sme da se pojavi u vise
  /// redova (duplikate smo videli u produkciji — isti ValueKey na vise
  /// elemenata korumpira SliverAnimatedList i paint puca na svakom frejmu).
  String _animItemKey(_PutnikEntry item) {
    final entryId = item.entry?.id ?? '';
    if (entryId.isNotEmpty) return 'e:$entryId';
    if (item.rowId.isNotEmpty) return 'e:${item.rowId}';
    return 'p:${item.putnik.id}';
  }

  int _animIndexOf(String key, int start) {
    for (var i = start; i < _animPutnici.length; i++) {
      if (_animItemKey(_animPutnici[i]) == key) return i;
    }
    return -1;
  }

  /// Drzi [_animPutnici] (listu koju SliverAnimatedList renderuje) u koraku
  /// sa novom listom: insert/remove/move se animiraju, a na promenu slota se
  /// lista resetuje trenutno (entrance cascade rade kartice kroz
  /// V3FadeSlideIn). Zvati odmah posle setState-a koji menja [_mojiPutnici].
  void _syncAnimatedPutnici(List<_PutnikEntry> target) {
    final slotKey =
        '$_selectedDatumIso|$_selectedGrad|${V3BelgradeTime.normalizeToHHmm(_selectedVreme)}';
    final state = _putnikListKey.currentState;

    if (state == null || slotKey != _animSlotKey) {
      // Reset — AnimatedList nema reset API: instant remove + insert.
      _animSlotKey = slotKey;
      _cascadeDelays
        ..clear()
        ..addEntries(
          target.asMap().entries.map(
                (e) => MapEntry(_animItemKey(e.value), e.key.clamp(0, 8) * 55),
              ),
        );
      if (state == null) {
        _animPutnici
          ..clear()
          ..addAll(target);
        return;
      }
      for (var i = _animPutnici.length - 1; i >= 0; i--) {
        final removed = _animPutnici.removeAt(i);
        state.removeItem(
          i,
          (context, animation) => _buildRemovedPutnikCard(removed, animation),
          duration: Duration.zero,
        );
      }
      for (var i = 0; i < target.length; i++) {
        _animPutnici.insert(i, target[i]);
        state.insertItem(i, duration: Duration.zero);
      }
      return;
    }

    // Diff — isti slot: prvo izbaci sve sto vise ne postoji.
    final targetKeys = target.map(_animItemKey).toSet();
    for (var i = _animPutnici.length - 1; i >= 0; i--) {
      if (!targetKeys.contains(_animItemKey(_animPutnici[i]))) {
        final removed = _animPutnici.removeAt(i);
        state.removeItem(
          i,
          (context, animation) => _buildRemovedPutnikCard(removed, animation),
          duration: _animItemDuration,
        );
      }
    }
    // Zatim sleva nadesno uvedi ciljani redosled (insert ili move).
    for (var i = 0; i < target.length; i++) {
      final key = _animItemKey(target[i]);
      if (i < _animPutnici.length && _animItemKey(_animPutnici[i]) == key) {
        _animPutnici[i] = target[i]; // osvezi podatke bez animacije
        continue;
      }
      final existing = _animIndexOf(key, i + 1);
      if (existing == -1) {
        _animPutnici.insert(i, target[i]);
        state.insertItem(i, duration: _animItemDuration);
      } else {
        // AnimatedList ne zna move — remove na staroj + insert na novoj poziciji.
        final moved = _animPutnici.removeAt(existing);
        state.removeItem(
          existing,
          (context, animation) => _buildRemovedPutnikCard(moved, animation),
          duration: const Duration(milliseconds: 200),
        );
        _animPutnici.insert(i, moved);
        state.insertItem(i, duration: _animItemDuration);
      }
    }
    // Posle walk-a duzine i kljucevi se poklapaju — osvezi objekte.
    for (var i = 0; i < target.length && i < _animPutnici.length; i++) {
      _animPutnici[i] = target[i];
    }
  }

  /// Tihi refresh objekata u [_animPutnici] kad se kljucevi/redosled nisu
  /// promenili (kartice dobijaju svez entry pri sledecem rebuild-u).
  void _replaceAnimPutniciData(List<_PutnikEntry> target) {
    if (_animPutnici.length != target.length) {
      _syncAnimatedPutnici(target);
      return;
    }
    for (var i = 0; i < target.length; i++) {
      if (_animItemKey(_animPutnici[i]) != _animItemKey(target[i])) {
        _syncAnimatedPutnici(target);
        return;
      }
    }
    for (var i = 0; i < target.length; i++) {
      _animPutnici[i] = target[i];
    }
  }

  /// Kartica u listi — wrapuje V3PutnikCard u fade+slide koji pokrece
  /// AnimatedList-ova [animation] (insert) + V3FadeSlideIn za staggered
  /// entrance posle reseta.
  Widget _buildAnimatedPutnikCard(
    _PutnikEntry pz,
    int index,
    Animation<double> animation,
  ) {
    final delayMs = _cascadeDelays[_animItemKey(pz)] ?? 0;
    final itemKey = _animItemKey(pz);
    return SizeTransition(
      // Key na najspoljnijem widgetu — findChildIndexCallback ga koristi
      // da odrzi element (i state kartice) prilikom promene pozicije.
      // Jedinstven po operativnom redu (e:entryId), NE po putnik.id — isti
      // putnik moze imati vise redova na slotu; dupli ValueKey je zaglavljivao
      // ekran (elementi se pregaze -> paint NPE na svakom frejmu).
      key: ValueKey(itemKey),
      sizeFactor: CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
      child: FadeTransition(
        opacity: animation.drive(CurveTween(curve: Curves.easeOut)),
        child: SlideTransition(
          position: animation.drive(
            Tween<Offset>(begin: const Offset(0, 0.08), end: Offset.zero)
                .chain(CurveTween(curve: Curves.easeOutCubic)),
          ),
          child: V3FadeSlideIn(
            delay: Duration(milliseconds: delayMs),
            child: V3PutnikCard(
              key: ValueKey(itemKey),
              putnik: pz.putnik,
              entry: pz.entry,
              redniBroj: _redniBrojForIndex(index),
              vozacBoja: _getVozacBojaRaw(_efektivniVozac),
              onChanged: _rebuild,
            ),
          ),
        ),
      ),
    );
  }

  /// Kartica prikazana dok AnimatedList animira njen izlazak
  /// (collapse + fade + blagi slide levo).
  Widget _buildRemovedPutnikCard(_PutnikEntry item, Animation<double> animation) {
    final curved = CurvedAnimation(parent: animation, curve: Curves.easeInCubic);
    return SizeTransition(
      sizeFactor: curved,
      child: FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position: Tween<Offset>(begin: const Offset(-0.08, 0), end: Offset.zero).animate(curved),
          child: V3PutnikCard(
            putnik: item.putnik,
            entry: item.entry,
            vozacBoja: _getVozacBojaRaw(_efektivniVozac),
          ),
        ),
      ),
    );
  }

  /// Redni broj kartice — posiljke ne dobijaju broj (isti kriterijum kao
  /// raniji pre-compute po [_mojiPutnici]).
  int? _redniBrojForIndex(int index) {
    if (index < 0 || index >= _animPutnici.length) return null;
    bool isPosiljka(_PutnikEntry p) => p.putnik.tipPutnika.toLowerCase().trim() == 'posiljka';
    if (isPosiljka(_animPutnici[index])) return null;
    var n = 0;
    for (var i = 0; i <= index; i++) {
      if (!isPosiljka(_animPutnici[i])) n++;
    }
    return n;
  }

  Widget _buildBody() {
    return Column(
      children: [
        const V3UpdateBanner(),
        Expanded(
          child: ValueListenableBuilder<List<Map<String, String>>>(
            valueListenable: neradniDaniNotifier,
            builder: (context, rules, _) {
              final weekRange = V3DanHelper.schedulingWeekRange();
              final today = V3DanHelper.dateOnly(V3BelgradeTime.now());
              final hasNeradan = rules.any((rule) {
                final dateIso = V3BelgradeTime.parseIsoDatePart(rule['date'] ?? '');
                final date = V3BelgradeTime.parseDatum(dateIso);
                if (date == null) return false;
                final onlyDate = V3DanHelper.dateOnly(date);
                if (onlyDate.isBefore(today)) return false;
                return !onlyDate.isBefore(weekRange.start) && !onlyDate.isAfter(weekRange.end);
              });

              return Column(
                children: [
                  if (hasNeradan)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(12, 6, 12, 0),
                      child: V3NeradniDaniBanner(),
                    ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(12, 6, 12, 0),
                    child: V3InfoBanner(),
                  ),
                  Expanded(
                    child: _mojiPutnici.isEmpty
                        ? Center(
                            child: V3ContainerUtils.styledContainer(
                              margin: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                              padding: const EdgeInsets.all(20),
                              backgroundColor: Theme.of(context).glassContainer,
                              border: Border.all(color: Theme.of(context).glassBorder, width: 1.5),
                              borderRadius: BorderRadius.circular(16),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.inbox, color: Colors.white54, size: 48),
                                  const SizedBox(height: 12),
                                  Text(
                                    'Nema putnika za $_selectedGrad $_selectedVreme',
                                    style: const TextStyle(color: Colors.white70, fontSize: 16),
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                              ),
                            ),
                          )
                        : CustomScrollView(
                            slivers: [
                              SliverPadding(
                                padding: const EdgeInsets.only(top: 4, bottom: 16),
                                sliver: SliverAnimatedList(
                                  key: _putnikListKey,
                                  initialItemCount: _animPutnici.length,
                                  // Bez ovoga bi insert/move reindexovao elemente
                                  // poziciono pa bi kartice ispod izgubile state.
                                  findChildIndexCallback: (key) {
                                    if (key is! ValueKey<String>) return null;
                                    final idx = _animPutnici.indexWhere(
                                      (pz) => _animItemKey(pz) == key.value,
                                    );
                                    return idx == -1 ? null : idx;
                                  },
                                  itemBuilder: (context, index, animation) {
                                    if (index >= _animPutnici.length) {
                                      return const SizedBox.shrink();
                                    }
                                    return _buildAnimatedPutnikCard(
                                        _animPutnici[index], index, animation);
                                  },
                                ),
                              ),
                            ],
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  // ── Digitalni datum prikaz ──
  Widget _buildDigitalDateDisplay(BuildContext context, dynamic vozac) {
    final selectedDate = _selectedDate;
    final dayName = V3DanHelper.trFullName(_selectedDay).toUpperCase();
    final dateStr = DateFormat('dd.MM.yy').format(selectedDate);
    final vozacBoja = _getVozacBojaRaw(vozac);

    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                dateStr,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.fade,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                  shadows: const [Shadow(offset: Offset(1, 1), blurRadius: 3, color: Colors.black54)],
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: Align(
            alignment: Alignment.center,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.center,
              child: Text(
                dayName,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.fade,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: vozacBoja,
                  shadows: const [Shadow(offset: Offset(1, 1), blurRadius: 3, color: Colors.black54)],
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: StreamBuilder<int>(
              stream: Stream<int>.periodic(const Duration(seconds: 1), (tick) => tick),
              initialData: 0,
              builder: (context, snapshot) {
                final timeStr = DateFormat('HH:mm:ss').format(V3BelgradeTime.now());
                return FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    timeStr,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.fade,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      shadows: const [Shadow(offset: Offset(1, 1), blurRadius: 3, color: Colors.black54)],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  // ── Registracija kombija za trenutno selektovan slot (BC/VS + vreme) ──
  Widget _buildKombiRegistracijaDisplay(BuildContext context) {
    final vozilo = _getVoziloZaSlot(_selectedGrad, _selectedVreme);
    final reg = vozilo?.registracija.trim();
    final registracija = (reg != null && reg.isNotEmpty) ? reg.toUpperCase() : null;

    final vozacBoja = _getVozacBojaRaw(_efektivniVozac);
    final kombiBoja = V3CardColorPolicy.tryParseHexColor(vozilo?.boja) ?? vozacBoja;
    final prikaznaBoja = registracija != null ? kombiBoja : Colors.white38;

    return Align(
      alignment: Alignment.center,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.airport_shuttle, size: 16, color: prikaznaBoja),
            const SizedBox(width: 4),
            Text(
              registracija ?? _tr('kombiNijeDodeljen'),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: prikaznaBoja,
                letterSpacing: 0.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Kompaktni AppBar dugme (label, h=30) ──
  Widget _buildAppBarBtn({
    required BuildContext context,
    required String label,
    required Color color,
    required double height,
    VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: V3ContainerUtils.styledContainer(
        height: height,
        backgroundColor: color.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.6)),
        padding: EdgeInsets.zero,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: color,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── Dan picker dugme (AppBar stil) ──
  Widget _buildDanPickerBtn(BuildContext context, {required double height}) {
    return InkWell(
      onTap: _showDanDialog,
      borderRadius: BorderRadius.circular(8),
      child: V3ContainerUtils.styledContainer(
        height: height,
        backgroundColor: Colors.white.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white.withValues(alpha: 0.35)),
        padding: EdgeInsets.zero,
        child: Center(
          child: Text(
            V3DanHelper.trAbbr(_selectedDay).toUpperCase(),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }

  void _showDanDialog() {
    V3DialogHelper.showDialogBuilder<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        backgroundColor: const Color(0xFF1A1A1A),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.15)),
        ),
        title: Text(_tr('izaberiDan'), style: const TextStyle(color: Colors.white)),
        children: V3DanHelper.workdayNames.map((dan) {
          final isSelected = dan == _selectedDay;
          return SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, dan),
            child: Text(
              V3DanHelper.trFullName(dan),
              style: TextStyle(
                color: isSelected ? Colors.amberAccent : Colors.white,
                fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
              ),
            ),
          );
        }).toList(),
      ),
    ).then((dan) {
      if (dan != null && mounted) {
        _onDaySelected(dan);
      }
    });
  }

  // Puna boja vozača (bez alpha skaliranja) — za tekst/border
  Color _getVozacBojaRaw(dynamic v3Vozac) {
    final hex = v3Vozac?.boja?.toString();
    return V3CardColorPolicy.parseHexColor(hex, fallback: Colors.white);
  }

  /// Kombi (vozilo) dodeljen datom slotu (grad+vreme, tekući dan).
  /// Isključivo eksplicitna dodela po slotu (v3_trenutna_dodela_slot.vozilo_id)
  /// — trajna dodela kombija vozaču ne postoji.
  V3Vozilo? _getVoziloZaSlot(String grad, String vreme) {
    final vozac = _efektivniVozac;
    if (vozac == null) return null;

    final trazeniGrad = grad.trim().toUpperCase();
    final trazenoVreme = V3BelgradeTime.normalizeToHHmm(vreme);
    String? voziloId;

    for (final slot in _assignedSlotRows) {
      final slotDatum = (slot[V3TrenutnaDodelaSlotService.colDatum] ?? '').trim();
      final slotGrad = (slot[V3TrenutnaDodelaSlotService.colGrad] ?? '').trim().toUpperCase();
      final slotVreme = V3BelgradeTime.normalizeToHHmm(slot[V3TrenutnaDodelaSlotService.colVreme]);
      if (slotDatum != _selectedDatumIso || slotGrad != trazeniGrad || slotVreme != trazenoVreme) continue;
      final rowVoziloId = slot[V3TrenutnaDodelaSlotService.colVoziloId];
      if (rowVoziloId != null && rowVoziloId.trim().isNotEmpty) {
        voziloId = rowVoziloId.trim();
      }
      break;
    }

    return (voziloId != null && voziloId.isNotEmpty) ? V3VoziloService.getVoziloById(voziloId) : null;
  }
}

/// Helper klasa — putnik + njegov operativni entry
class _PutnikEntry {
  final V3Putnik putnik;
  final V3OperativnaNedeljaEntry? entry;

  /// Operativna row id cuva se i kad [entry] nije resolve-ovan (cache miss) —
  /// potreban za jedinstven kljuc kartice: isti putnik moze imati vise redova
  /// na istom slotu pa [putnik.id] nije dovoljno jedinstven za AnimatedList.
  final String rowId;
  const _PutnikEntry({required this.putnik, this.entry, this.rowId = ''});
}

// ─── CHANGE PIN DIALOG ──────────────────────────────────────────────────────
class _ChangePinDialog extends StatefulWidget {
  final String v3AuthId;

  const _ChangePinDialog({required this.v3AuthId});

  @override
  State<_ChangePinDialog> createState() => _ChangePinDialogState();
}

class _ChangePinDialogState extends State<_ChangePinDialog> {
  final _oldPinController = TextEditingController();
  final _newPinController = TextEditingController();
  final _newPinConfirmController = TextEditingController();

  bool _saving = false;
  String? _error;

  // Prevodi za dijalog promene PIN-a (SR/EN/RU/DE).
  static final Map<String, Map<String, String>> _t = AppTranslations.ns('vozacScreen2');

  String _tr(String key) {
    final code = V3LocaleManager().currentLocale.languageCode;
    return _t[key]?[code] ?? _t[key]?['sr'] ?? key;
  }

  @override
  dispose() {
    _oldPinController.dispose();
    _newPinController.dispose();
    _newPinConfirmController.dispose();
    super.dispose();
  }

  Future<void> _sacuvaj() async {
    final oldPin = _oldPinController.text.trim();
    final newPin = _newPinController.text.trim();
    final newPinConfirm = _newPinConfirmController.text.trim();

    if (!V3ClosedAuthService.isValidPin(oldPin)) {
      setState(() => _error = _tr('trenutniPinMora6Cifara'));
      return;
    }
    if (!V3ClosedAuthService.isValidPin(newPin)) {
      setState(() => _error = _tr('noviPinMora6Cifara'));
      return;
    }

    if (newPin != newPinConfirm) {
      setState(() => _error = _tr('noviPinoviSeNePoklapaju'));
      return;
    }
    if (newPin == oldPin) {
      setState(() => _error = _tr('noviPinMoraBitiRazlicit'));
      return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });

    final result = await V3ClosedAuthService.changePin(
      v3AuthId: widget.v3AuthId,
      oldPin: oldPin,
      newPin: newPin,
    );

    if (!mounted) return;

    if (!result.ok) {
      final message = switch (result.reason) {
        'old_pin_mismatch' => _tr('trenutniPinNijeIspravan'),
        'pin_not_set' => _tr('nalogNemaPin'),
        _ => _tr('greskaPromenaPin'),
      };
      setState(() {
        _saving = false;
        _error = message;
      });
      return;
    }

    V3AppSnackBar.success(context, _tr('pinPromenjen'));
    Navigator.of(context, rootNavigator: true).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final gradient = theme.backgroundGradient;

    return Dialog(
      backgroundColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: Container(
          decoration: BoxDecoration(gradient: gradient),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.18),
                  border: Border(bottom: BorderSide(color: Colors.white.withValues(alpha: 0.12))),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.lock_reset_outlined, color: Colors.white, size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _tr('promeniPin'),
                            style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700),
                          ),
                          Text(
                            _tr('unesiPinSubtitle'),
                            style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w500),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      V3InputUtils.textField(
                        controller: _oldPinController,
                        label: _tr('trenutniPin'),
                        icon: Icons.lock_outline,
                        keyboardType: TextInputType.number,
                        obscureText: true,
                      ),
                      const SizedBox(height: 12),
                      V3InputUtils.textField(
                        controller: _newPinController,
                        label: _tr('noviPin'),
                        icon: Icons.lock_open_outlined,
                        keyboardType: TextInputType.number,
                        obscureText: true,
                      ),
                      const SizedBox(height: 12),
                      V3InputUtils.textField(
                        controller: _newPinConfirmController,
                        label: _tr('ponoviNoviPin'),
                        icon: Icons.lock_open_outlined,
                        keyboardType: TextInputType.number,
                        obscureText: true,
                      ),
                      if (_error != null) ...[
                        const SizedBox(height: 12),
                        Text(_error!, style: const TextStyle(color: Colors.redAccent), textAlign: TextAlign.center),
                      ],
                      const SizedBox(height: 20),
                      Row(
                        children: [
                          Expanded(
                            child: V3ButtonUtils.outlinedButton(
                              onPressed: _saving ? null : () => Navigator.of(context, rootNavigator: true).pop(),
                              text: _tr('otkazi'),
                              borderColor: Colors.white54,
                              foregroundColor: Colors.white70,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: V3ButtonUtils.primaryButton(
                              onPressed: _saving ? null : _sacuvaj,
                              text: _tr('sacuvaj'),
                              icon: Icons.check,
                              isLoading: _saving,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
