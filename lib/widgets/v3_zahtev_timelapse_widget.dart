import 'package:flutter/material.dart';

import '../models/v3_zahtev.dart';
import '../services/realtime/v3_master_realtime_manager.dart';
import '../utils/v3_belgrade_time.dart';
import '../utils/v3_dan_helper.dart';
import '../utils/v3_status_policy.dart';

/// Zajednički widget za prikaz timelapse info reda na zahtev karticama.
/// Koristi se u: posiljke, radnici, ucenici, zahtevi_dnevni screenima.
class V3ZahtevTimelapseWidget extends StatelessWidget {
  static const String _sistemAkterId = '4feffa3a-8b4d-4e28-9b8b-c0af3c48ea4e';

  final V3Zahtev zahtev;

  /// Tekst koji se prikazuje dok zahtev čeka odgovor.
  /// Npr. 'čeka odgovor...' ili 'čeka kron...'
  final String cekaTekst;

  const V3ZahtevTimelapseWidget({
    super.key,
    required this.zahtev,
    this.cekaTekst = 'čeka kron...',
  });

  @override
  Widget build(BuildContext context) {
    final created = zahtev.createdAt;
    final updated = zahtev.updatedAt;
    if (created == null) return const SizedBox.shrink();

    String fmt(DateTime dt) => V3DanHelper.formatVreme(dt.hour, dt.minute);

    String odgovorInfo;
    if (updated != null && updated.isAfter(created.add(const Duration(seconds: 5)))) {
      final diff = updated.difference(created);
      final mins = diff.inMinutes;
      final secs = diff.inSeconds % 60;
      final diffStr = mins > 0 ? '${mins}m ${secs}s' : '${secs}s';

      String odgovorLabel;
      if (V3StatusPolicy.isOfferLike(zahtev.status) && (zahtev.altVremePre != null || zahtev.altVremePosle != null)) {
        final alts = [
          if (zahtev.altVremePre != null) V3BelgradeTime.normalizeToHHmm(zahtev.altVremePre?.toString()),
          if (zahtev.altVremePosle != null) V3BelgradeTime.normalizeToHHmm(zahtev.altVremePosle?.toString()),
        ].join(' / ');
        odgovorLabel = '⚠️ alt: $alts';
      } else {
        odgovorLabel = switch (V3StatusPolicy.normalizeStatus(zahtev.status)) {
          'odobreno' => '✅',
          'alternativa' => '⚠️',
          'odbijeno' => '❌',
          'otkazano' => '⛔',
          _ => '🕒',
        };
        final origin = _originSuffix();
        if (origin.isNotEmpty) odgovorLabel = '$odgovorLabel $origin';
      }

      odgovorInfo = '${fmt(created)} → ${fmt(updated)} ($diffStr) $odgovorLabel';
    } else {
      final sched = zahtev.scheduledAt;
      final schedTxt = (sched != null && sched.isAfter(V3BelgradeTime.now()))
          ? ' · kron ≈${fmt(sched)}'
          : '';
      odgovorInfo = '${fmt(created)} · $cekaTekst$schedTxt';
    }

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        '⏱ $odgovorInfo',
        style: const TextStyle(color: Colors.white24, fontSize: 11),
      ),
    );
  }

  /// Sufiks koji pokazuje ko/šta je doneo odluku nad zahtevom:
  /// 'kron' (sistem), ime admina/vozača, 'putnik' (sam), 'alt→HH:MM'
  /// (prihvaćena alternativa), 'ponuda istekla' (neodgovorena alternativa,
  /// marker = zadrzani alternativa_offered_at) i '🎟' (aktivna ponuda
  /// oslobođenog mesta).
  String _originSuffix() {
    final rm = V3MasterRealtimeManager.instance;
    final ub = (zahtev.updatedBy ?? '').trim();
    final selfId = zahtev.putnikId.trim();
    final isSistem = ub == _sistemAkterId ||
        (rm.authCache[ub]?['tip']?.toString().trim().toLowerCase() == 'sistem');

    String actorLabel() {
      if (isSistem) return 'kron';
      if (ub == selfId) return 'putnik';
      final ime = rm.authCache[ub]?['ime']?.toString().trim() ?? '';
      return ime.isNotEmpty ? ime : '';
    }

    final ponuda = zahtev.mestoPonuda ? ' 🎟' : '';
    if (ub.isEmpty) return ponuda.trim();
    switch (V3StatusPolicy.normalizeStatus(zahtev.status)) {
      case 'odobreno':
        final pol = V3BelgradeTime.normalizeToHHmm(zahtev.polazakAt);
        if (pol.isNotEmpty && pol != V3BelgradeTime.normalizeToHHmm(zahtev.trazeniPolazakAt)) {
          return 'alt→$pol$ponuda';
        }
        final actor = actorLabel();
        return actor.isEmpty ? ponuda.trim() : '$actor$ponuda';
      case 'odbijeno':
        // Cron-odbijeno i istekla alternativa imaju updated_by=sistem —
        // razlikuje ih alternativa_offered_at (marker da je ponuda
        // postojala). updated_by=created_by = putnik odbio ponudu.
        if (isSistem && zahtev.alternativaOfferedAt != null) {
          return 'ponuda istekla$ponuda';
        }
        final actor = actorLabel();
        return actor.isEmpty ? ponuda.trim() : '$actor$ponuda';
      case 'otkazano':
        final actor = actorLabel();
        return actor.isEmpty ? ponuda.trim() : '$actor$ponuda';
      default:
        return ponuda.trim();
    }
  }
}
