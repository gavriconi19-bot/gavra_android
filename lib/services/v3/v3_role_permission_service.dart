import 'dart:async';
import 'dart:io';

import 'package:android_intent_plus/android_intent.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../config/app_platform.dart';
import '../../l10n/app_translations.dart';
import '../../utils/v3_button_utils.dart';
import '../../utils/v3_dialog_helper.dart';
import '../v3_locale_manager.dart';

class V3RolePermissionService {
  V3RolePermissionService._();

  static const MethodChannel _wakelockChannel = MethodChannel(AppPlatform.wakelockChannel);

  /// true samo ako je OS dozvola Always granted.
  static Future<bool> isDriverAlwaysLocationGranted() async {
    try {
      // Geolocator je ista provera koju koristi tracking prereq gate
      // (v3CheckLocationPrerequisites) — primarni source of truth.
      if (await Geolocator.checkPermission() == LocationPermission.always) {
        return true;
      }
      // permission_handler fallback — na delu OEM build-ova jedan od
      // plugin-ova vrati zastareli status posle povratka iz Settings-a.
      return (await Permission.locationAlways.status).isGranted;
    } catch (e) {
      debugPrint('[Permissions] isDriverAlwaysLocationGranted greška: $e');
      return false;
    }
  }

  /// Vozač: push + **obavezna** Always lokacija.
  /// Vraća true samo ako je Always odobren — inače vozač NE sme u app.
  static Future<bool> ensureDriverPermissionsOnLogin(BuildContext context) async {
    await enforcePushPermission(context);
    if (!context.mounted) return false;
    final ok = await enforceDriverAlwaysLocation(context);
    if (ok && context.mounted) {
      await promptBatteryOptimizationExemption(context);
    }
    return ok;
  }

  static Future<void> ensurePassengerPermissionsOnLogin(BuildContext context) async {
    await enforcePushPermission(context);
  }

  /// Android: budi ekran na dolazni push.
  static Future<void> wakeScreenOnPush({int durationMs = 8000}) async {
    if (!Platform.isAndroid) return;
    try {
      await _wakelockChannel.invokeMethod<bool>(
        AppPlatform.methodWakeScreen,
        {'duration': durationMs},
      );
    } catch (e) {
      debugPrint('[Permissions] wakeScreenOnPush greška: $e');
    }
  }

  static bool _pushGateShowing = false;

  /// Firebase mora biti inicijalizovan pre FirebaseMessaging poziva —
  /// `FirebaseMessaging.instance` baca `[core/no-app]` kad Firebase.apps
  /// nije popunjen (npr. init u main() timeout-ovao na sporom prvom
  /// pokretanju). Bez ovoga bi se ispod catch-ova propagiralo kao
  /// "permission odobren" i zahtev bi se tiho preskočio.
  static Future<void> _ensureFirebaseInitialized() async {
    if (!Platform.isIOS || Firebase.apps.isNotEmpty) return;
    try {
      await Firebase.initializeApp();
    } catch (e) {
      debugPrint('[Permissions] Firebase init greška: $e');
    }
  }

  /// true samo ako je push permission odobren (iOS provisional/ephemeral = isključeno).
  /// Izuzetak se NE tretira kao "odobreno" — nepoznato stanje ide dalje na
  /// requestPermission, koji će sam prijaviti grešku ako Firebase ne radi.
  static Future<bool> isPushPermissionGranted() async {
    try {
      if (Platform.isIOS) {
        await _ensureFirebaseInitialized();
        final s = await FirebaseMessaging.instance.getNotificationSettings();
        return s.authorizationStatus == AuthorizationStatus.authorized;
      }
      return (await Permission.notification.status).isGranted;
    } catch (e) {
      debugPrint('[Permissions] isPushPermissionGranted greška: $e');
      return false;
    }
  }

  /// Push gate sa izlazom: blokirajući dijalog → Settings → re-check, uz
  /// "Nastavi bez obaveštenja" kao jedini izlaz (App Store 4.5.4 zahteva da
  /// push ne bude uslov za rad app-a, pa escape mora postojati).
  /// Vraća true ako je permission odobren na kraju toka.
  static Future<bool> enforcePushPermission(BuildContext context) async {
    if (!context.mounted) return false;
    try {
      if (await isPushPermissionGranted()) return true;

      // Sistemski request samo dok status nije "denied" — na iOS denied više
      // nikad ne prikazuje dijalog, jedini put je Settings.
      if (Platform.isIOS) {
        await _ensureFirebaseInitialized();
        final s = await FirebaseMessaging.instance.getNotificationSettings();
        if (s.authorizationStatus == AuthorizationStatus.notDetermined) {
          await FirebaseMessaging.instance.requestPermission(
            alert: true,
            badge: true,
            sound: true,
          );
        }
      } else {
        final status = await Permission.notification.status;
        if (status.isDenied) {
          await Permission.notification.request();
        }
      }
      var granted = await isPushPermissionGranted();

      while (context.mounted && !granted) {
        final openSettings = await _showPushGateDialog(context);
        if (!context.mounted) return false;
        if (!openSettings) return false; // "Nastavi bez obaveštenja"
        await _openAppSettingsAndWaitForResume();
        granted = await isPushPermissionGranted();
      }
      return granted;
    } catch (e) {
      debugPrint('[Permissions] enforcePushPermission greška: $e');
      return true; // fail-open
    }
  }

  /// Re-check na resume: gate samo kad je korisnik aktivno odbio/ugasio
  /// dozvolu u Settings (iOS denied / Android permanentlyDenied).
  /// iOS notDetermined = sistemski dijalog jos nije ni prikazan (npr. login
  /// request se tiho preskocio zbog fail-open putanje) — pokusaj ponovo;
  /// iOS prikazuje alert dok god nikad nije odgovoreno.
  static Future<void> promptPushGateIfNeeded(BuildContext context) async {
    if (!context.mounted) return;
    try {
      if (Platform.isIOS) {
        await _ensureFirebaseInitialized();
        final s = await FirebaseMessaging.instance.getNotificationSettings();
        if (s.authorizationStatus == AuthorizationStatus.notDetermined) {
          await FirebaseMessaging.instance.requestPermission(
            alert: true,
            badge: true,
            sound: true,
          );
          return;
        }
        if (s.authorizationStatus != AuthorizationStatus.denied) return;
      } else {
        final status = await Permission.notification.status;
        if (!status.isPermanentlyDenied) return;
      }
      if (!context.mounted) return;
      await enforcePushPermission(context);
    } catch (e) {
      debugPrint('[Permissions] promptPushGateIfNeeded greška: $e');
    }
  }

  /// Hard gate (firma): Always lokacija ili nema posla u app-u.
  ///
  /// Nema "kasnije" / skip. Samo Settings ili odustajanje (return false).
  /// WhenInUse → Always (redosled obavezan na Android + iOS).
  static Future<bool> enforceDriverAlwaysLocation(BuildContext context) async {
    if (!context.mounted) return false;

    try {
      if (await isDriverAlwaysLocationGranted()) {
        final gpsOn = await Geolocator.isLocationServiceEnabled();
        if (gpsOn) return true;
      }

      // Disclosure — prihvat uslova rada ili izlaz.
      if (!await isDriverAlwaysLocationGranted()) {
        if (!context.mounted) return false;
        final accepted = await _showLocationDisclosureMandatory(context);
        if (!accepted || !context.mounted) {
          debugPrint('[Permissions] Vozač odbio uslov Always — blokada app-a');
          return false;
        }
      }

      // GPS servis mora biti uključen.
      while (context.mounted && !await Geolocator.isLocationServiceEnabled()) {
        final open = await _showMandatoryDialog(
          context,
          titleKey: 'gpsOffTitle',
          messageKey: 'gpsOffMessage',
        );
        if (!open) return false;
        await Geolocator.openLocationSettings();
        await _waitForResume();
      }
      if (!context.mounted) return false;

      // 1) WhenInUse
      var whenInUse = await Permission.locationWhenInUse.status;
      if (!whenInUse.isGranted) {
        whenInUse = await Permission.locationWhenInUse.request();
      }
      while (context.mounted && !whenInUse.isGranted) {
        final open = await _showMandatoryDialog(
          context,
          titleKey: 'whenInUseTitle',
          messageKey: 'whenInUseMessage',
        );
        if (!open) return false;
        await _openAppSettingsAndWaitForResume();
        whenInUse = await Permission.locationWhenInUse.status;
      }
      if (!context.mounted) return false;

      // 2) Always — OS request pa Settings petlja dok ne prođe.
      var alwaysGranted = await isDriverAlwaysLocationGranted();
      if (!alwaysGranted) {
        await Permission.locationAlways.request();
        alwaysGranted = await isDriverAlwaysLocationGranted();
        debugPrint('[Permissions] Always posle request: $alwaysGranted');
      }

      while (context.mounted && !alwaysGranted) {
        final open = await _showMandatoryDialog(
          context,
          titleKey: 'alwaysTitle',
          messageKey: 'alwaysMessage',
        );
        if (!open) return false;
        // Ne zovi ponovo locationAlways.request() — OEM često nudi samo While in use.
        await _openAppSettingsAndWaitForResume();
        alwaysGranted = await _waitForAlwaysGrant();
        debugPrint('[Permissions] Always posle Settings: $alwaysGranted');
      }

      final ok = context.mounted && alwaysGranted;
      if (!ok) {
        debugPrint('[Permissions] Always NIJE odobren — app blokiran za vozača');
      }
      return ok;
    } catch (e) {
      debugPrint('[Permissions] enforceDriverAlwaysLocation greška: $e');
      return false;
    }
  }

  static String _trLocation(String key) {
    final code = V3LocaleManager().currentLocale.languageCode;
    final t = AppTranslations.ns('locationDisclosure');
    return t[key]?[code] ?? t[key]?['sr'] ?? key;
  }

  static String _trNotification(String key) {
    final code = V3LocaleManager().currentLocale.languageCode;
    final t = AppTranslations.ns('notificationPermission');
    return t[key]?[code] ?? t[key]?['sr'] ?? key;
  }

  static String _trBattery(String key) {
    final code = V3LocaleManager().currentLocale.languageCode;
    final t = AppTranslations.ns('batteryOptimization');
    return t[key]?[code] ?? t[key]?['sr'] ?? key;
  }

  /// SharedPreferences ključ — timestamp poslednjeg prikaza prompta.
  /// Re-prompt jednom dnevno dok je app i dalje optimizovan (za vozača je
  /// exemption praktično uslov rada; OEM optimizacija ubija FGS/tickove).
  static const _batteryOptPromptShownKey = 'v3_battery_opt_prompt_shown';

  /// `isIgnoringBatteryOptimizations` je query API — ne zahteva manifest
  /// dozvolu, pa koristimo mali native poziv umesto `Permission.` koji bi
  /// bez deklarisane dozvole uvek vratio `denied`.
  static Future<bool> _isIgnoringBatteryOptimizations() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _wakelockChannel.invokeMethod<bool>(
            AppPlatform.methodIsIgnoringBatteryOptimizations,
          ) ??
          false;
    } catch (e) {
      debugPrint('[Permissions] isIgnoringBatteryOptimizations greška: $e');
      return false;
    }
  }

  /// Soft prompt za isključenje battery optimizacije (samo Android, samo vozači).
  ///
  /// Nije hard gate — tracking radi i bez toga na većini uređaja; exemption
  /// štiti location FGS od Doze/OEM battery killera (Xiaomi/Huawei/Samsung).
  ///
  /// Namerno NE koristimo REQUEST_IGNORE_BATTERY_OPTIMIZATIONS — Play je
  /// restriktuje (nije navedena kategorija za driver tracking), pa otvara-
  /// mo battery optimization listu gde vozač ručno isključi app. Taj intent
  /// ne zahteva nikakvu dozvolu. Prikazuje se jednom po instalaciji.
  static Future<void> promptBatteryOptimizationExemption(BuildContext context) async {
    if (!Platform.isAndroid || !context.mounted) return;
    try {
      if (await _isIgnoringBatteryOptimizations()) return;

      final prefs = await SharedPreferences.getInstance();
      final rawShown = prefs.get(_batteryOptPromptShownKey);
      // Legacy: bool true (jednom po instalaciji) tretiraj kao "davno" →
      // dozvoli ponovni prompt; int = timestamp poslednjeg prikaza.
      final lastShownMs = rawShown is int ? rawShown : 0;
      if (DateTime.now().millisecondsSinceEpoch - lastShownMs <
          const Duration(hours: 24).inMilliseconds) {
        return;
      }
      await prefs.setInt(_batteryOptPromptShownKey, DateTime.now().millisecondsSinceEpoch);

      if (!context.mounted) return;
      final accepted = await V3DialogHelper.showBasicDialog<bool>(
        context: context,
        barrierDismissible: true,
        title: _trBattery('title'),
        content: _trBattery('message'),
        titleIcon: Icons.battery_saver,
        titleIconColor: Colors.amber,
        actions: [
          V3ButtonUtils.textButton(
            onPressed: () => Navigator.pop(context, false),
            text: _trBattery('notNow'),
            foregroundColor: Colors.grey,
          ),
          V3ButtonUtils.textButton(
            onPressed: () => Navigator.pop(context, true),
            text: _trBattery('allow'),
            foregroundColor: Colors.amber,
          ),
        ],
      );
      if (accepted != true || !context.mounted) return;
      try {
        await const AndroidIntent(
          action: 'android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS',
        ).launch();
        await _waitForResume();
      } catch (e) {
        // Stari Samsung i sl. nemaju taj screen — fallback na app details.
        debugPrint('[Permissions] batteryOpt intent greška: $e');
        await _openAppSettingsAndWaitForResume();
      }
    } catch (e) {
      debugPrint('[Permissions] batteryOpt prompt greška: $e');
    }
  }

  /// Uslov rada: Dozvoli ili Odustajem (nema skip u app).
  static Future<bool> _showLocationDisclosureMandatory(BuildContext context) async {
    final result = await V3DialogHelper.showBasicDialog<bool>(
      context: context,
      barrierDismissible: false,
      title: _trLocation('title'),
      content: _trLocation('message'),
      titleIcon: Icons.location_on,
      titleIconColor: Colors.amber,
      actions: [
        V3ButtonUtils.textButton(
          onPressed: () => Navigator.pop(context, false),
          text: _trLocation('refuseWork'),
          foregroundColor: Colors.grey,
        ),
        V3ButtonUtils.textButton(
          onPressed: () => Navigator.pop(context, true),
          text: _trLocation('allow'),
          foregroundColor: Colors.amber,
        ),
      ],
    );
    return result ?? false;
  }

  /// true = otvori settings, false = odustajem od posla.
  static Future<bool> _showMandatoryDialog(
    BuildContext context, {
    required String titleKey,
    required String messageKey,
  }) async {
    final result = await V3DialogHelper.showBasicDialog<bool>(
      context: context,
      barrierDismissible: false,
      title: _trLocation(titleKey),
      content: _trLocation(messageKey),
      titleIcon: Icons.location_off,
      titleIconColor: Colors.amber,
      actions: [
        V3ButtonUtils.textButton(
          onPressed: () => Navigator.pop(context, false),
          text: _trLocation('refuseWork'),
          foregroundColor: Colors.grey,
        ),
        V3ButtonUtils.textButton(
          onPressed: () => Navigator.pop(context, true),
          text: _trLocation('openSettings'),
          foregroundColor: Colors.amber,
        ),
      ],
    );
    return result ?? false;
  }

  /// true = otvori settings, false = nastavi bez notifikacija.
  static Future<bool> _showPushGateDialog(BuildContext context) async {
    if (!context.mounted) return false;
    if (_pushGateShowing) return false;
    _pushGateShowing = true;
    try {
      final result = await V3DialogHelper.showBasicDialog<bool>(
        context: context,
        barrierDismissible: false,
        title: _trNotification('title'),
        content: _trNotification('message'),
        titleIcon: Icons.notifications_off,
        titleIconColor: Colors.amber,
        actions: [
          V3ButtonUtils.textButton(
            onPressed: () => Navigator.pop(context, false),
            text: _trNotification('continueAnyway'),
            foregroundColor: Colors.grey,
          ),
          V3ButtonUtils.textButton(
            onPressed: () => Navigator.pop(context, true),
            text: _trLocation('openSettings'),
            foregroundColor: Colors.amber,
          ),
        ],
      );
      return result ?? false;
    } finally {
      _pushGateShowing = false;
    }
  }

  /// Posle povratka iz App Settings-a čeka da se Always grant zaista vidi.
  /// Poll dok je app u pozadini (korisnik možda još bira opciju u Settings;
  /// resumed ume da stigne prerano na EMUI/HarmonyOS), a u foreground-u
  /// još ~2s dok se status ne sprovede — pa tek onda vrati denied.
  static Future<bool> _waitForAlwaysGrant() async {
    var resumedPolls = 0;
    // ~3min gornja granica — isto kao _waitForResume timeout.
    for (var i = 0; i < 360; i++) {
      if (await isDriverAlwaysLocationGranted()) return true;
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        if (++resumedPolls > 4) break;
      } else {
        resumedPolls = 0;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return isDriverAlwaysLocationGranted();
  }

  static Future<void> _waitForResume() async {
    final completer = Completer<void>();
    late final AppLifecycleListener listener;
    // App već može biti pozadinski kad se listener attach-uje (settings je
    // već otvoren) — bez ovoga bi se čekalo do timeout-a.
    var sawPaused =
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;

    listener = AppLifecycleListener(
      onStateChange: (state) {
        debugPrint('[Permissions] lifecycle: $state');
        if (state == AppLifecycleState.paused ||
            state == AppLifecycleState.inactive ||
            state == AppLifecycleState.hidden) {
          sawPaused = true;
        }
        if (sawPaused && state == AppLifecycleState.resumed && !completer.isCompleted) {
          completer.complete();
        }
      },
    );

    try {
      await completer.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () {
          debugPrint('[Permissions] resume wait timeout');
        },
      );
    } finally {
      listener.dispose();
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Otvori App Settings i sačekaj povratak u app (ili timeout).
  static Future<void> _openAppSettingsAndWaitForResume() async {
    try {
      final ok = await openAppSettings();
      debugPrint('[Permissions] openAppSettings=$ok');
      if (!ok) return;
      await _waitForResume();
    } catch (e) {
      debugPrint('[Permissions] openAppSettings greška: $e');
    }
  }

  /// Javni helper: kad auto-start padne jer nema Always — vodi u Settings petlju.
  static Future<bool> promptAlwaysLocationIfNeeded(BuildContext context) async {
    if (!context.mounted) return false;
    if (await isDriverAlwaysLocationGranted()) return true;
    return enforceDriverAlwaysLocation(context);
  }
}
