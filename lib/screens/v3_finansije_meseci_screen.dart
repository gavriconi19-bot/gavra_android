import 'package:flutter/material.dart';

import '../l10n/app_translations.dart';
import '../services/realtime/v3_master_realtime_manager.dart';
import '../services/v3/v3_finansije_service.dart';
import '../services/v3_locale_manager.dart';
import '../theme.dart';
import '../utils/v3_belgrade_time.dart';
import '../utils/v3_container_utils.dart';
import '../utils/v3_format_utils.dart';
import '../utils/v3_state_utils.dart';

class _MeseciTr {
  static final Map<String, Map<String, String>> _t =
      AppTranslations.ns('finansijeScreen');

  static String tr(String key) {
    final code = V3LocaleManager().currentLocale.languageCode;
    return _t[key]?[code] ?? _t[key]?['sr'] ?? key;
  }
}

/// FINANSIJE — bilans po mesecima (V3)
/// Isti izvor podataka kao V3FinansijeScreen: v3_finansije cache.
/// Prihod = uplate_json po datumu uplate; rashod = mesec/godina kolone.
class V3FinansijeMeseciScreen extends StatefulWidget {
  const V3FinansijeMeseciScreen({super.key});

  @override
  State<V3FinansijeMeseciScreen> createState() =>
      _V3FinansijeMeseciScreenState();
}

class _MesecData {
  _MesecData({required this.godina, required this.mesec});

  final int godina;
  final int mesec;
  double prihod = 0;
  double rashod = 0;
  int brojUplata = 0;
  int brojVoznji = 0;
  final Map<String, double> troskoviPoKategoriji = {};

  double get neto => prihod - rashod;
  bool get imaPodataka =>
      prihod > 0 || rashod > 0 || brojUplata > 0 || brojVoznji > 0;
}

int? _intOrNull(dynamic val) {
  if (val is num) return val.toInt();
  if (val is String) return int.tryParse(val);
  return null;
}

String _katLabel(String? kat) {
  final map = {
    'gorivo': _MeseciTr.tr('katGorivo'),
    'odrzavanje': _MeseciTr.tr('katOdrzavanje'),
    'plate': _MeseciTr.tr('katPlate'),
    'plata': _MeseciTr.tr('katPlate'),
    'kredit': _MeseciTr.tr('katKredit'),
    'registracija': _MeseciTr.tr('katRegistracija'),
    'yu_auto': _MeseciTr.tr('katYuAuto'),
    'majstori': _MeseciTr.tr('katMajstori'),
    'porez': _MeseciTr.tr('katPorez'),
    'alimentacija': _MeseciTr.tr('katAlimentacija'),
    'racuni': _MeseciTr.tr('katRacuni'),
    'ostalo': _MeseciTr.tr('katOstalo'),
  };
  return map[kat] ?? (kat ?? _MeseciTr.tr('katOstalo'));
}

String _fmtIznos(double iznos) =>
    '${V3FormatUtils.formatBroj(iznos.round())} din';

List<_MesecData> _buildMeseci() {
  final finansijeCache =
      V3MasterRealtimeManager.instance.getCache('v3_finansije').values;
  final Map<(int, int), _MesecData> poMesecu = {};

  _MesecData forMonth(int godina, int mesec) => poMesecu.putIfAbsent(
      (godina, mesec), () => _MesecData(godina: godina, mesec: mesec));

  for (final row in finansijeCache) {
    final tip = row['tip']?.toString() ?? '';

    if (tip == 'prihod') {
      final kategorija = (row['kategorija']?.toString() ?? '').toLowerCase();
      if (kategorija == 'dnevna_predaja') continue;
      for (final uplata in V3FinansijeService.getUplateFromRow(row)) {
        if (uplata.iznos <= 0) continue;
        final m = forMonth(uplata.datum.year, uplata.datum.month);
        m.prihod += uplata.iznos;
        m.brojUplata++;
      }
      for (final voznja
          in V3FinansijeService.getRealizovaneVoznjeFromRow(row)) {
        forMonth(voznja.datum.year, voznja.datum.month).brojVoznji++;
      }
    } else if (tip == 'rashod') {
      final iznos = (row['iznos'] as num?)?.toDouble() ?? 0.0;
      var godina = _intOrNull(row['godina']);
      var mesec = _intOrNull(row['mesec']);
      if (godina == null || mesec == null || mesec < 1 || mesec > 12) {
        final dt = V3BelgradeTime.parseTs(row['created_at']?.toString());
        if (dt == null) continue;
        godina = dt.year;
        mesec = dt.month;
      }
      final m = forMonth(godina, mesec);
      m.rashod += iznos;
      final kat = _katLabel(row['kategorija']?.toString());
      m.troskoviPoKategoriji[kat] = (m.troskoviPoKategoriji[kat] ?? 0) + iznos;
    }
  }

  final meseci = poMesecu.values.where((m) => m.imaPodataka).toList()
    ..sort((a, b) =>
        (b.godina * 100 + b.mesec).compareTo(a.godina * 100 + a.mesec));
  return meseci;
}

class _V3FinansijeMeseciScreenState extends State<V3FinansijeMeseciScreen> {
  final Set<(int, int)> _expanded = {};

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<int>(
      stream: V3MasterRealtimeManager.instance
          .tablesRevisionStream(const ['v3_finansije']),
      builder: (context, _) {
        final meseci = _buildMeseci();
        final ukPrihod = meseci.fold(0.0, (s, m) => s + m.prihod);
        final ukRashod = meseci.fold(0.0, (s, m) => s + m.rashod);
        final ukVoznji = meseci.fold(0, (s, m) => s + m.brojVoznji);

        return Scaffold(
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            automaticallyImplyLeading: false,
            centerTitle: true,
            title: Text(_MeseciTr.tr('bilansPoMesecima'),
                style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
          body: V3ContainerUtils.backgroundContainer(
            gradient: Theme.of(context).backgroundGradient,
            child: SafeArea(
              child: meseci.isEmpty
                  ? Center(
                      child: Text(_MeseciTr.tr('nemaPodataka'),
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 16)))
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
                      itemCount: meseci.length + 1,
                      separatorBuilder: (_, __) => const SizedBox(height: 14),
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return _buildUkupnoCard(
                              meseci.length, ukPrihod, ukRashod, ukVoznji);
                        }
                        return _buildMesecCard(meseci[index - 1]);
                      },
                    ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildUkupnoCard(
      int brojMeseci, double prihod, double rashod, int voznji) {
    final neto = prihod - rashod;
    final netoColor =
        neto >= 0 ? const Color(0xFF4ADE80) : const Color(0xFFF87171);
    return V3ContainerUtils.gradientContainer(
      gradient: LinearGradient(
        colors: [Colors.teal.shade800, Colors.teal.shade600],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      ),
      borderRadius: BorderRadius.circular(18),
      boxShadow: [
        BoxShadow(
            color: Colors.teal.withValues(alpha: 0.35),
            blurRadius: 14,
            offset: const Offset(0, 5))
      ],
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                    '${_MeseciTr.tr('sviMeseci')} ($brojMeseci ${_MeseciTr.tr('meseci')})',
                    style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: Colors.white)),
              ),
              Text('$voznji ${_MeseciTr.tr('voznji')}',
                  style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.8))),
            ],
          ),
          const SizedBox(height: 10),
          _MesecRow(_MeseciTr.tr('prihod'), prihod, const Color(0xFF4ADE80),
              prefix: '+', labelColor: Colors.white70),
          _MesecRow(_MeseciTr.tr('troskovi'), rashod, const Color(0xFFF87171),
              prefix: '-', labelColor: Colors.white70),
          const SizedBox(height: 6),
          Divider(color: Colors.white.withValues(alpha: 0.2), height: 1),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(_MeseciTr.tr('neto'),
                  style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                      color: Colors.white)),
              Text(_fmtIznos(neto.abs()),
                  style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: netoColor)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMesecCard(_MesecData m) {
    final now = V3BelgradeTime.now();
    final isTekuci = m.godina == now.year && m.mesec == now.month;
    final color = isTekuci ? Colors.green : Colors.blueGrey;
    final key = (m.godina, m.mesec);
    final expanded = _expanded.contains(key);
    final neto = m.neto;
    final isPositive = neto >= 0;
    final netoColor =
        isPositive ? const Color(0xFF4ADE80) : const Color(0xFFF87171);

    return GestureDetector(
      onTap: () => V3StateUtils.safeSetState(this, () {
        if (expanded) {
          _expanded.remove(key);
        } else {
          _expanded.add(key);
        }
      }),
      child: V3ContainerUtils.iconContainer(
        backgroundColor: const Color(0xFF1E2235),
        borderRadiusGeometry: BorderRadius.circular(18),
        border: Border.all(color: color.withValues(alpha: 0.4), width: 1.5),
        boxShadow: [
          BoxShadow(
              color: color.withValues(alpha: 0.12),
              blurRadius: 12,
              offset: const Offset(0, 4))
        ],
        child: Column(
          children: [
            V3ContainerUtils.gradientContainer(
              gradient: LinearGradient(
                colors: [
                  color.withValues(alpha: 0.3),
                  color.withValues(alpha: 0.1)
                ],
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
              ),
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(17)),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Text(isTekuci ? '🗓️' : '📅',
                      style: const TextStyle(fontSize: 22)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                            '${V3BelgradeTime.mesecNaziv(m.mesec, fallback: '')} ${m.godina}',
                            style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: Colors.white)),
                        Text('${m.brojVoznji} ${_MeseciTr.tr('voznji')}',
                            style: TextStyle(
                                fontSize: 11,
                                color: Colors.white.withValues(alpha: 0.6))),
                      ],
                    ),
                  ),
                  V3ContainerUtils.iconContainer(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    backgroundColor: color.withValues(alpha: 0.25),
                    borderRadiusGeometry: BorderRadius.circular(20),
                    border: Border.all(color: color.withValues(alpha: 0.5)),
                    child: Text('${m.brojUplata} ${_MeseciTr.tr('uplata')}',
                        style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.9),
                            fontWeight: FontWeight.bold,
                            fontSize: 11)),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                      expanded
                          ? Icons.keyboard_arrow_up
                          : Icons.keyboard_arrow_down,
                      color: Colors.white54,
                      size: 22),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: Column(
                children: [
                  _MesecRow(
                      _MeseciTr.tr('prihod'), m.prihod, const Color(0xFF4ADE80),
                      prefix: '+'),
                  const SizedBox(height: 8),
                  _MesecRow(_MeseciTr.tr('troskovi'), m.rashod,
                      const Color(0xFFF87171),
                      prefix: '-'),
                  const SizedBox(height: 10),
                  Divider(color: Colors.white.withValues(alpha: 0.1)),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(_MeseciTr.tr('neto'),
                          style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: Colors.white.withValues(alpha: 0.9))),
                      Row(
                        children: [
                          Icon(
                              isPositive
                                  ? Icons.trending_up
                                  : Icons.trending_down,
                              color: netoColor,
                              size: 20),
                          const SizedBox(width: 6),
                          Text(_fmtIznos(neto.abs()),
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.bold,
                                  color: netoColor)),
                        ],
                      ),
                    ],
                  ),
                  if (expanded) ...[
                    const SizedBox(height: 10),
                    Divider(color: Colors.white.withValues(alpha: 0.1)),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(_MeseciTr.tr('troskoviPoKategoriji'),
                          style: TextStyle(
                              fontSize: 12,
                              color: Colors.white.withValues(alpha: 0.6))),
                    ),
                    const SizedBox(height: 4),
                    if (m.troskoviPoKategoriji.isEmpty)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(_MeseciTr.tr('nemaTroskovaZaOvajMesec'),
                            style: const TextStyle(
                                color: Colors.white38, fontSize: 13)),
                      )
                    else
                      ...m.troskoviPoKategoriji.entries.map(
                        (e) => _MesecRow(
                            e.key,
                            e.value,
                            e.value > 0
                                ? const Color(0xFFF87171)
                                : Colors.white38,
                            fontSize: 14,
                            labelColor: Colors.white70),
                      ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MesecRow extends StatelessWidget {
  const _MesecRow(
    this.label,
    this.iznos,
    this.color, {
    this.prefix,
    this.fontSize = 15,
    this.labelColor = Colors.white60,
  });

  final String label;
  final double iznos;
  final Color color;
  final String? prefix;
  final double fontSize;
  final Color labelColor;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label,
              style: TextStyle(
                  fontSize: fontSize,
                  color: labelColor,
                  fontWeight: FontWeight.normal)),
          Text(
            '${prefix ?? ''}${_fmtIznos(iznos.abs())}',
            style: TextStyle(
                fontSize: fontSize, fontWeight: FontWeight.w700, color: color),
          ),
        ],
      ),
    );
  }
}
