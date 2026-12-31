/// "Otomatik kilit": ayar, izleme, arka planda bekleme ve bildirimler.
///
/// İki ayrı anahtar vardır, ikisi de varsayılan KAPALI:
///  * "Uzaklaşınca kilitle": her uzaklaşmada en çok bir kilitleme komutu.
///  * "Yaklaşınca aç": uzaklaşıldığı görüldükten sonra yaklaşınca en çok bir
///    kilit açma komutu.
/// Komut yinelenmez. Karar `walk_away_detector.dart` ve
/// `approach_detector.dart` içindedir. Arka planda bağlantının kimde olduğuna
/// yalnız buradaki [WalkAwayRuntime.keepsLink] karar verir
/// ([linkOwnerProvider]).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/approach_detector.dart';
import '../ble/ble.dart';
import '../ble/smart_access_providers.dart';
import '../ble/walk_away_detector.dart';
import '../charging/charging_providers.dart' show clockProvider;
import '../core/app_config.dart';
import '../diag/diag_log.dart';
import '../notifications/notification_content.dart';
import '../notifications/notification_providers.dart';
import 'appearance/appearance_providers.dart';
import 'auto_connect_host.dart';
import 'car_pose.dart';
import 'quick_command.dart';
import 'ui_providers.dart';
import 'vehicle_link.dart';

export '../ble/walk_away_detector.dart'
    show SignalThresholds, WalkAwaySensitivity;

@immutable
class WalkAwaySettings {
  const WalkAwaySettings({
    this.enabled = false,
    this.approach = false,
    this.approachWhenLocked = false,
    this.relock = true,
    this.sensitivity = WalkAwaySensitivity.medium,
    this.near,
    this.far,
  });

  /// "Uzaklaşınca kilitle".
  final bool enabled;

  /// "Yaklaşınca aç".
  final bool approach;

  /// "Telefon kilitliyken de aç".
  final bool approachWhenLocked;

  /// Açılan araçta kapı açılmazsa yeniden kilitle.
  final bool relock;
  final WalkAwaySensitivity sensitivity;

  /// "Mesafeyi ayarla" sonucu; ikisi birlikte doludur.
  final int? near;
  final int? far;

  /// Otomatik kilidin herhangi bir yanı açık mı?
  bool get any => enabled || approach;

  bool get calibrated => near != null && far != null;

  SignalThresholds get thresholds =>
      SignalThresholds.of(sensitivity, near: near, far: far);
}

final walkAwayProvider =
    StateNotifierProvider<WalkAwaySetting, WalkAwaySettings>(
      (ref) => WalkAwaySetting(ref.watch(sharedPreferencesProvider)),
    );

class WalkAwaySetting extends StateNotifier<WalkAwaySettings> {
  WalkAwaySetting(this._prefs) : super(_read(_prefs));

  static const enabledKey = 'ui.walkAway';
  static const sensitivityKey = 'ui.walkAwaySensitivity';
  static const approachKey = 'ui.approachUnlock';
  static const whenLockedKey = 'ui.approachWhenLocked';
  static const relockKey = 'ui.autoRelock';
  static const nearKey = 'ui.autoNearDbm';
  static const farKey = 'ui.autoFarDbm';

  final SharedPreferences? _prefs;

  static WalkAwaySettings _read(SharedPreferences? p) => WalkAwaySettings(
    enabled: p?.getBool(enabledKey) ?? false,
    approach: p?.getBool(approachKey) ?? false,
    approachWhenLocked: p?.getBool(whenLockedKey) ?? false,
    relock: p?.getBool(relockKey) ?? true,
    sensitivity: WalkAwaySensitivity.values.firstWhere(
      (s) => s.name == p?.getString(sensitivityKey),
      orElse: () => WalkAwaySensitivity.medium,
    ),
    near: p?.getInt(nearKey),
    far: p?.getInt(farKey),
  );

  void _set({
    bool? enabled,
    bool? approach,
    bool? approachWhenLocked,
    bool? relock,
    WalkAwaySensitivity? sensitivity,
    ({int near, int far})? measured,
    bool clearMeasured = false,
  }) {
    state = WalkAwaySettings(
      enabled: enabled ?? state.enabled,
      approach: approach ?? state.approach,
      approachWhenLocked: approachWhenLocked ?? state.approachWhenLocked,
      relock: relock ?? state.relock,
      sensitivity: sensitivity ?? state.sensitivity,
      near: clearMeasured ? null : measured?.near ?? state.near,
      far: clearMeasured ? null : measured?.far ?? state.far,
    );
  }

  void setEnabled(bool v) {
    _set(enabled: v);
    unawaited(_prefs?.setBool(enabledKey, v));
  }

  void setApproach(bool v, {bool? whenLocked}) {
    _set(approach: v, approachWhenLocked: whenLocked);
    unawaited(_prefs?.setBool(approachKey, v));
    if (whenLocked != null) {
      unawaited(_prefs?.setBool(whenLockedKey, whenLocked));
    }
  }

  void setApproachWhenLocked(bool v) {
    _set(approachWhenLocked: v);
    unawaited(_prefs?.setBool(whenLockedKey, v));
  }

  void setRelock(bool v) {
    _set(relock: v);
    unawaited(_prefs?.setBool(relockKey, v));
  }

  void setSensitivity(WalkAwaySensitivity v) {
    _set(sensitivity: v);
    unawaited(_prefs?.setString(sensitivityKey, v.name));
  }

  void setCalibration(({int near, int far}) v) {
    _set(measured: v);
    unawaited(_prefs?.setInt(nearKey, v.near));
    unawaited(_prefs?.setInt(farKey, v.far));
  }

  void clearCalibration() {
    _set(clearMeasured: true);
    unawaited(_prefs?.remove(nearKey));
    unawaited(_prefs?.remove(farKey));
  }
}

/// Android'de arka planda bağlantıyı tutan ön plan servisi ve telefon kilidi
/// sorgusu. Servis başlatılamazsa uygulama çalışmaya devam eder.
class WalkAwayServiceBridge {
  static const _channel = MethodChannel('dev.opento66/walk_away');

  bool get _android =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Telefonun kilidi açıldı (servis çalışırken bildirilir).
  VoidCallback? onUserPresent;

  /// [onStop]: bildirimdeki "Durdur" düğmesi.
  Future<bool> start(VoidCallback onStop) async {
    if (!_android) return true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopped') onStop();
      if (call.method == 'userPresent') onUserPresent?.call();
    });
    try {
      return await _channel.invokeMethod<bool>('start') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Bildirim metnini duruma uydurur.
  Future<void> update(String text) async {
    if (!_android) return;
    try {
      await _channel.invokeMethod<void>('update', text);
    } catch (_) {
      // Metin güncellenemese de servis çalışır.
    }
  }

  Future<void> stop() async {
    if (!_android) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {
      // Etkinlik kapanmışsa servis de durmuştur.
    }
  }

  /// Telefon kilitli mi? Öğrenilemezse kilitli sayılır.
  Future<bool> deviceLocked() async {
    try {
      final locked = _android
          ? await _channel.invokeMethod<bool>('isDeviceLocked')
          : await iosBluetoothChannel.invokeMethod<bool>('deviceLocked');
      return locked ?? true;
    } catch (_) {
      return true;
    }
  }
}

final walkAwayServiceProvider = Provider<WalkAwayServiceBridge>(
  (ref) => WalkAwayServiceBridge(),
);

final walkAwayRuntimeProvider = Provider<WalkAwayRuntime>((ref) {
  final runtime = WalkAwayRuntime(
    ref,
    ref.watch(smartAccessControllerProvider),
  );
  ref.onDispose(runtime.dispose);
  return runtime;
});

/// Arka planda bağlantı otomatik kilidin mi? Bağlantıyı bırakacak her yer
/// (ana ekran, Siri) yalnız bunu sorar.
final linkOwnerProvider = Provider<bool Function()>(
  (ref) =>
      () =>
          ref.exists(walkAwayRuntimeProvider) &&
          ref.read(walkAwayRuntimeProvider).keepsLink,
);

/// Ekranda gösterilen canlı durum ve son otomatik olaylar.
@immutable
class AutoLockStatus {
  const AutoLockStatus({
    this.line = 'Durum: kapalı',
    this.events = const <String>[],
  });

  final String line;

  /// En yenisi başta, en çok [WalkAwayRuntime.eventCount] tane.
  final List<String> events;

  @override
  bool operator ==(Object other) =>
      other is AutoLockStatus &&
      other.line == line &&
      listEquals(other.events, events);

  @override
  int get hashCode => Object.hash(line, Object.hashAll(events));
}

/// Bağlantıyı ve araç durumunu izler, örnek alır, komutu gönderir.
///
/// Ekran çizimine bağlı değildir: uygulama arka plandayken de akışlarla yürür.
/// Araçtan gelen durum iletileri de örnek aldırır, çünkü iOS arka planda
/// zamanlayıcıları durdurur.
class WalkAwayRuntime {
  WalkAwayRuntime(this._ref, this._controller) {
    final clock = _ref.read(clockProvider);
    final prefs = _ref.read(sharedPreferencesProvider);
    final unlockedAt = prefs?.getInt(unlockAtKey);
    _detector = WalkAwayDetector(clock: clock);
    _approach = ApproachDetector(
      clock: clock,
      lastUnlockAt: unlockedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(unlockedAt),
    );
    _events = [...?prefs?.getStringList(eventsKey)];
    status = ValueNotifier(AutoLockStatus(events: List.unmodifiable(_events)));
    _stateSub = _controller.stateStream.listen(_onState);
    _statusSub = _controller.statusStream.listen(_onStatus);
    _ref.listen<WalkAwaySettings>(walkAwayProvider, (_, _) => _onSettings());
    _ref.listen<String?>(
      selectedVehicleProvider.select((v) => v?.vin),
      (_, _) => _onVehicleChanged(),
    );
    _ref.read(walkAwayServiceProvider).onUserPresent = _onUserPresent;
    _onSettings();
  }

  static const Duration sampleEvery = Duration(seconds: 1);

  /// Zamanlayıcı sapması örneği bir tur geciktirmesin.
  static const Duration _minGap = Duration(milliseconds: 900);
  static const Duration _logEvery = Duration(seconds: 20);

  /// Kilitli araca bağlı kalınan en uzun süre; aracı uyanık tutmamak için
  /// sonra bağlantı bırakılır.
  static const Duration idleLink = Duration(seconds: 90);

  /// Bırakılan bağlantının yeniden beklenmesinden önceki aralar.
  static const List<Duration> backoff = [
    Duration(minutes: 2),
    Duration(minutes: 5),
  ];

  /// Başarısız bekleme ne kadar sonra yeniden kurulur.
  static const Duration waitRetry = Duration(seconds: 10);

  /// Bu kadar süren bekleyiş aracın gerçekten uzakta olduğunu gösterir.
  static const Duration realAbsence = Duration(seconds: 60);

  /// Boşta beklerken sinyal bu kadar (dB) güçlenirse yaklaşılıyordur.
  static const int approaching = 8;

  static const int eventCount = 5;
  static const unlockAtKey = 'ui.autoUnlockAt';
  static const eventsKey = 'ui.autoEvents';

  final Ref _ref;
  final SmartAccessController _controller;
  late final WalkAwayDetector _detector;
  late final ApproachDetector _approach;
  late final ValueNotifier<AutoLockStatus> status;
  late List<String> _events;
  StreamSubscription<SmartAccessState>? _stateSub;
  StreamSubscription<VerifiedCarStatus>? _statusSub;
  Timer? _timer;

  bool _linkUp = false;
  int? _lock;
  bool _background = false;

  /// Bildirimden durduruldu; yeni bağlantıya ya da açılışa kadar.
  bool _stopped = false;

  /// Bağlantı arka planda bu özellik için açık tutuluyor.
  bool _held = false;
  bool _serviceOn = false;
  String? _serviceText;
  bool _sampling = false;
  bool _disposed = false;
  bool _wasArmed = false;
  bool _calibrating = false;

  /// Yürüyen komut bizim; değilse kullanıcınındır.
  bool _own = false;

  /// Bağlantıyı biz bırakıyoruz.
  bool _releasing = false;

  /// Bu telefonun daha önce bağlandığı bir araç var mı?
  bool _hasCar = false;

  /// Bu bağlantıda uzaklaşınca kilitleme yapıldı.
  bool _ownLock = false;

  DateTime? _sampledAt;
  DateTime? _loggedAt;
  DateTime? _blockedAt;
  DateTime? _reconnectAt;
  DateTime? _idleSince;

  /// Boşta beklerken görülen en zayıf sinyal.
  int? _idleSignal;
  DateTime? _waitAt;
  DateTime? _waitSince;
  DateTime? _lockedAt;
  int _releases = 0;

  WalkAwaySettings get _settings => _ref.read(walkAwayProvider);
  bool get _lockOn => _settings.enabled;
  bool get _unlockOn => _settings.approach;
  bool get _active => _settings.any && !_stopped && !_calibrating;

  DateTime get _now => _ref.read(clockProvider)();

  VehicleLinkController get _link => _ref.read(vehicleLinkProvider.notifier);

  static bool _isUp(SmartAccessState s) =>
      s == SmartAccessState.ready || s == SmartAccessState.commandInFlight;

  /// Uygulama arka plana geçerken bağlantı bırakılmamalı mı?
  bool get keepsLink {
    if (!_settings.any || _stopped) return false;
    // Ölçüm yarıda kalmasın (ekran kapanabilir).
    if (_calibrating && _linkUp) return true;
    if (_unlockOn && _linkUp) return true;
    return _lockOn &&
        ((_linkUp && (_lock != 1 || _detector.confirming)) ||
            _detector.awaitingReconnect);
  }

  void setBackground(bool background) {
    _background = background;
    if (!background) {
      // Yeniden açılış: başlatılamamış servis bir daha denenir.
      _serviceOn = false;
      _idleSince = null;
      _approach.allowAgain();
      _resetBackoff();
      if (_stopped) {
        _stopped = false;
        _onSettings();
        return;
      }
    }
    _wait();
    _sync();
  }

  void _resetBackoff() {
    _releases = 0;
    _waitAt = null;
  }

  void _onUserPresent() {
    if (_disposed || !_unlockOn) return;
    _resetBackoff();
    _poll();
  }

  void _onSettings() {
    final s = _settings;
    _detector.sensitivity = s.sensitivity;
    _detector.calibration = s.calibrated ? s.thresholds : null;
    _approach.thresholds = s.thresholds;
    _approach.relockEnabled = s.relock;
    if (!s.enabled) {
      _detector.reset();
      _wasArmed = false;
    }
    if (!s.approach) _approach.reset();
    if (!s.any) {
      _resetBackoff();
      _cancelWait();
    } else if (!_calibrating && _isUp(_controller.state)) {
      _linkUp = true;
      _hasCar = true;
      final last = _controller.lastStatus;
      if (last != null) _lock = last.status.vehLockState;
      if (s.enabled) {
        _detector.onConnected();
        if (last != null && _active) _act(_detector.onStatus(last.status));
      }
      // Yaklaşma kararı yalnız yeni gelen durum iletisiyle verilir.
      if (s.approach) _approach.onConnected();
    }
    if (s.approach && !_hasCar) unawaited(_findCar());
    _wait();
    _sync();
  }

  Future<void> _findCar() async {
    try {
      final found = await _link.hasKnownCar();
      if (_disposed || !found) return;
      _hasCar = true;
      _wait();
      _sync();
    } catch (_) {
      // Kayıt okunamazsa ilk bağlantıda öğrenilir.
    }
  }

  void _onVehicleChanged() {
    _detector.reset();
    _approach.reset();
    _hasCar = false;
    _linkUp = false;
    _lock = null;
    _lockedAt = null;
    _waitSince = null;
    _resetBackoff();
    // Araç sağlayıcısı yeniden kurulurken eski bekleme kendiliğinden biter.
    scheduleMicrotask(() {
      if (!_disposed) _onSettings();
    });
  }

  void _onState(SmartAccessState state) {
    if (state == SmartAccessState.commandInFlight && !_own) {
      // Kullanıcının komutu: yeni bir uzaklaşma görülmeden açılmaz.
      _approach.onUserAction();
    }
    final up = _isUp(state);
    if (up == _linkUp) return;
    // Bağlanma aşamaları kopma sayılmaz.
    _linkUp = up;
    _lock = null;
    _idleSince = null;
    if (up) {
      _onLinkUp();
    } else if (_controller.linkWasLost) {
      _releasing = false;
      _resetBackoff();
      if (_settings.any) _log('bağlantı koptu');
      _act(_detector.onLinkLost());
      _actApproach(_approach.onLinkLost(afterOwnLock: _ownLock));
    } else {
      // Bağlantıyı kullanıcı ya da uygulama kapattı.
      if (_detector.confirming) _act(WalkAwayAction.unconfirmed);
      _detector.reset();
      if (!_releasing) _approach.onUserAction();
      _approach.onReleased();
      _releasing = false;
    }
    _wait();
    _sync();
  }

  void _onLinkUp() {
    _stopped = false;
    _hasCar = true;
    _ownLock = false;
    if (_lockOn) _detector.onConnected();
    if (_unlockOn) _approach.onConnected();
    if (!_settings.any) return;
    final now = _now;
    final since = _waitSince;
    final locked = _lockedAt;
    _log(
      'araca bağlanıldı'
      '${since == null ? '' : ', ${now.difference(since).inSeconds} sn beklendi'}'
      '${locked == null ? '' : ', kilitlenmeden ${now.difference(locked).inSeconds} sn sonra'}',
    );
    if (since != null) {
      final waited = now.difference(since);
      if (waited >= realAbsence) _resetBackoff();
      if (_unlockOn) _approach.onWaited(waited);
    }
    _waitSince = null;
    _lockedAt = null;
  }

  void _onStatus(VerifiedCarStatus status) {
    if (_isUp(_controller.state)) _linkUp = true;
    _applyStatus(status);
    _sync();
    _poll();
  }

  void _applyStatus(VerifiedCarStatus status) {
    final before = _lock;
    final lock = _lock = status.status.vehLockState;
    if (lock == 1 && before == 2) _lockedAt = _now;
    if (!_active) return;
    if (_lockOn) _act(_detector.onStatus(status.status));
    if (_unlockOn) _actApproach(_approach.onStatus(status.status));
  }

  /// Süresi dolanları sonuçlandırır ve gerekiyorsa sinyal örneği alır.
  void _poll() {
    if (_disposed || !_active) return;
    if (_lockOn) _act(_detector.tick());
    if (_unlockOn) _actApproach(_approach.tick());
    unawaited(_reconnect());
    _releaseIdle();
    _wait();
    unawaited(_sample());
    _sync();
  }

  /// Güçlü sinyalde kopan bağlantı bekleme süresince sessizce yeniden aranır.
  Future<void> _reconnect() async {
    if (!_background || !_lockOn || _linkUp) return;
    if (!_detector.awaitingReconnect || _detector.seekingCar) return;
    if (_unlockOn || !_ref.read(autoConnectProvider)) return;
    final now = _now;
    final last = _reconnectAt;
    if (last != null && now.difference(last) < AutoConnectHost.interval) return;
    _reconnectAt = now;
    await _link.connectQuietly();
  }

  /// Araç menzile girene kadar bekleyen bağlantı isteğini kurar ya da keser.
  /// Ana ekran açıkken "Yakınken bağlan" bu işi zaten yapar.
  void _wait() {
    if (_disposed) return;
    final seeking = _lockOn && _detector.seekingCar;
    final want =
        _active &&
        !_linkUp &&
        (seeking || (_unlockOn && _hasCar)) &&
        (_background || !_ref.read(autoConnectProvider));
    if (!want) {
      _cancelWait();
      return;
    }
    final link = _link;
    if (link.waiting) return;
    final now = _now;
    final at = _waitAt;
    if (!seeking && at != null && now.isBefore(at)) return;
    _waitAt = now.add(waitRetry);
    final first = _waitSince == null;
    unawaited(link.waitForCar());
    if (link.waiting && first) {
      _waitSince = now;
      _log('araç bekleniyor');
    }
  }

  void _cancelWait() {
    if (!_ref.exists(vehicleLinkProvider) || !_link.waiting) return;
    _waitSince = null;
    _waitAt = null;
    unawaited(_link.cancelWait());
  }

  /// Kilitli araca boşuna bağlı kalınmaz: evde duran telefon aracı uyanık
  /// tutmasın.
  void _releaseIdle() {
    // iOS askıdaki uygulamanın zamanlayıcılarını durdurur: bağlantı
    // bırakılırsa yeniden bekleme başlamayabilir. iPhone'da bırakılmaz.
    final idle =
        defaultTargetPlatform != TargetPlatform.iOS &&
        _unlockOn &&
        _linkUp &&
        _lock == 1 &&
        _background &&
        !_approach.busyWithCar &&
        !_detector.confirming &&
        !_busy;
    if (!idle) {
      _idleSince = null;
      return;
    }
    final now = _now;
    if (_idleSince == null) _idleSignal = null;
    final median = _approach.median;
    final low = _idleSignal;
    if (median != null) {
      // En zayıf noktadan belirgin güçlenme yaklaşmadır: süre baştan başlar.
      if (low != null && median >= low + approaching) {
        _idleSince = now;
        _idleSignal = median;
      } else {
        _idleSignal = low == null ? median : math.min(low, median);
      }
    }
    final since = _idleSince ??= now;
    if (now.difference(since) < idleLink) return;
    if (_controller.state != SmartAccessState.ready) return;
    final pause = backoff[math.min(_releases, backoff.length - 1)];
    _releases++;
    _idleSince = null;
    _waitAt = now.add(pause);
    _releasing = true;
    _log(
      'kilitli araca ${idleLink.inSeconds} sn bağlı kalındı, bağlantı '
      'bırakıldı; ${pause.inMinutes} dk sonra beklenecek',
    );
    unawaited(_link.release());
  }

  Future<void> _sample() async {
    if (_sampling || !_linkUp || !_active) return;
    final walk = _lockOn && _detector.wantsSamples;
    final approach = _unlockOn && _approach.wantsSamples;
    if ((!walk && !approach) || _busy) return;
    final now = _now;
    final last = _sampledAt;
    if (last != null && now.difference(last) < _minGap) return;
    _sampledAt = now;
    _sampling = true;
    try {
      final rssi = await _controller.readSignal();
      if (_disposed || !_active) return;
      if (walk && _lockOn) {
        final action = _detector.onSample(rssi, busy: _busy);
        _logSample(action);
        _act(action);
      } else if (approach && _unlockOn) {
        final action = _approach.onSample(rssi, busy: _busy);
        _logApproach();
        if (action == ApproachAction.unlock) await _tryUnlock();
      }
      _sync();
    } catch (_) {
      // Kopma ayrıca bildirilir; okunamayan örnek atlanır.
    } finally {
      _sampling = false;
    }
  }

  /// Kullanıcının kendi komutu yürüyor.
  bool get _busy =>
      _own ||
      _controller.state == SmartAccessState.commandInFlight ||
      (_ref.exists(quickCommandProvider) &&
          _ref.read(quickCommandProvider).busy);

  String get _limits {
    final t = _settings.thresholds;
    return 'eşik yakın ${_unlockOn ? t.approachNear : t.armNear}, '
        'uzak ${t.far} (${t.calibrated ? 'ayarlı' : 'hazır'})';
  }

  bool _due(DateTime? last) =>
      last == null || _now.difference(last) >= _logEvery;

  void _logSample(WalkAwayAction? action) {
    final values =
        'ortanca ${_detector.median}, yakın değer ${_detector.baseline}, $_limits';
    if (action == WalkAwayAction.lock || action == WalkAwayAction.doorOpen) {
      _log('uzaklaşma algılandı: $values');
    } else if (_detector.armed && !_wasArmed) {
      _log('kuruldu: $values');
    } else if (_due(_loggedAt)) {
      _loggedAt = _now;
      _log('izleniyor: $values');
    }
    _wasArmed = _detector.armed;
  }

  String get _away {
    final at = _approach.awayAt;
    return at == null
        ? 'uzaklaşma kanıtı yok'
        : 'uzaklaşma ${_now.difference(at).inSeconds} sn önce';
  }

  void _logApproach() {
    if (!_due(_loggedAt)) return;
    _loggedAt = _now;
    _log(
      'kilitli, bekleniyor (${_approach.waitingFor}): ortanca '
      '${_approach.median}, en düşük ${_approach.lowest}, $_away, $_limits',
    );
  }

  /// Telefon kilidi kuralı ve son denetimlerden sonra tek kilit açma komutu.
  Future<void> _tryUnlock() async {
    if (!_settings.approachWhenLocked) {
      final locked = await _ref.read(walkAwayServiceProvider).deviceLocked();
      if (locked) {
        if (_due(_blockedAt)) {
          _blockedAt = _now;
          _log('koşullar sağlandı ama telefon kilitli, açılmadı');
        }
        return;
      }
    }
    if (_disposed || !_active || !_unlockOn || !_linkUp) return;
    if (!_approach.wantsSamples || _approach.awayAt == null || _busy) return;
    _log(
      'yaklaşma algılandı, kilit açılıyor: ortanca ${_approach.median}, '
      'en düşük ${_approach.lowest}, $_away, $_limits',
    );
    _approach.beginUnlock();
    unawaited(
      _ref
          .read(sharedPreferencesProvider)
          ?.setInt(unlockAtKey, _now.millisecondsSinceEpoch),
    );
    // Beklemeden: örnekleme kilidi komut süresince tutulmaz.
    unawaited(_send(unlock: true, forApproach: true));
  }

  void _log(String message) => DiagLog.instance.add('OTOMATİK', message);

  void _event(String text) {
    final now = _now;
    String two(int v) => v.toString().padLeft(2, '0');
    _events = [
      '${two(now.hour)}:${two(now.minute)} $text',
      ..._events,
    ].take(eventCount).toList();
    unawaited(
      _ref.read(sharedPreferencesProvider)?.setStringList(eventsKey, _events),
    );
  }

  void _act(WalkAwayAction? action) {
    switch (action) {
      case null:
        return;
      case WalkAwayAction.lock:
        unawaited(_send(unlock: false, forApproach: false));
      case WalkAwayAction.locked:
        _ownLock = true;
        _lockedAt = _now;
        _log('araç kilitlendi');
        _event('Kilitlendi: uzaklaştınız');
        _notify(
          'Araç kilitlendi',
          'Uzaklaştığınız için kilit komutu gönderildi.',
          quiet: true,
        );
      case WalkAwayAction.doorOpen:
        _log('kapı ya da bagaj açık görünüyor, komut gönderilmedi');
        _event('Kilitlenmedi: kapı ya da bagaj açık');
        _notify(
          'Araç kilitlenmedi',
          'Bagaj veya kapı açık olabilir. Aracı kontrol edin.',
        );
      case WalkAwayAction.notSent:
        _log('komut gönderilemedi');
        _event('Kilitlenmedi: komut gönderilemedi');
        _notify(
          'Araç kilitlenmedi',
          'Kilit komutu gönderilemedi. Aracı kontrol edin.',
        );
      case WalkAwayAction.unconfirmed:
        _log('kilitlenme doğrulanamadı');
        _event('Kilitlenme doğrulanamadı');
        _notify(
          'Kilitlenme doğrulanamadı',
          'Aracın kilitlendiği görülemedi. Aracı kontrol edin.',
        );
      case WalkAwayAction.linkLost:
        _log('kilitlenmeden bağlantı koptu');
        _event('Kilitlenmeden bağlantı koptu');
        _notify(
          'Kilitlenmeden bağlantı koptu',
          'Araç açık kalmış olabilir. Aracı kontrol edin.',
        );
    }
  }

  void _actApproach(ApproachAction? action) {
    switch (action) {
      case null || ApproachAction.unlock:
        return;
      case ApproachAction.unlocked:
        _log('kilit açıldı');
        _event('Açıldı: yaklaştınız');
        _notify(
          'Kilit açıldı',
          _settings.relock
              ? 'Yaklaştığınız için açıldı. 60 saniye içinde kapı açılmazsa '
                    'yeniden kilitlenir.'
              : 'Yaklaştığınız için kilit açma komutu gönderildi.',
        );
      case ApproachAction.relock:
        _log('kapı açılmadı, yeniden kilitleniyor');
        unawaited(_send(unlock: false, forApproach: true));
      case ApproachAction.relocked:
        _log('yeniden kilitlendi');
        _lockedAt = _now;
        _event('Yeniden kilitlendi: kapı açılmadı');
        if (_approach.paused) {
          _log('üst üste boşa açıldı, yaklaşınca açma duraklatıldı');
          _event('Yaklaşınca açma duraklatıldı');
        }
        _notify(
          'Araç yeniden kilitlendi',
          _approach.paused
              ? 'Üst üste iki kez kapı açılmadı. Uygulamayı açana kadar '
                    'yaklaşınca açma duraklatıldı.'
              : 'Kapı açılmadığı için araç yeniden kilitlendi.',
        );
      case ApproachAction.notSent:
        _log('kilit açma komutu gönderilemedi');
        _event('Açılmadı: komut gönderilemedi');
        _notify('Kilit açılamadı', 'Kilit açma komutu gönderilemedi.');
      case ApproachAction.unconfirmed:
        _log('kilit açma doğrulanamadı');
        _event('Kilit açma doğrulanamadı');
        _notify(
          'Kilit açma doğrulanamadı',
          'Araç açık kalmış olabilir. Aracı kontrol edin.',
        );
      case ApproachAction.relockFailed:
        _log('yeniden kilitlenemedi');
        _event('Yeniden kilitlenemedi');
        _notify(
          'Araç açık kalmış olabilir',
          'Yeniden kilitlenemedi. Aracı kontrol edin.',
        );
      case ApproachAction.linkLost:
        _log('açık araçla bağlantı koptu');
        _event('Açık araçla bağlantı koptu');
        _notify(
          'Araç açık kalmış olabilir',
          'Bağlantı koptu. Aracı kontrol edin.',
        );
      case ApproachAction.doorOpened:
        _log('kapı açıldı, yeniden kilitlenmeyecek');
    }
  }

  /// Hızlı düğmeyle aynı yol: özellik bayrağı ve tazelik denetimi geçerlidir.
  /// Onay, kullanıcının bu özelliği açmasıdır. Tekrar denenmez. [unlock]
  /// yalnızca [_tryUnlock] tarafından `true` verilir.
  Future<void> _send({required bool unlock, required bool forApproach}) async {
    final command = unlock ? CarCommand.doorOpen : CarCommand.doorClose;
    var sent = true;
    _own = true;
    try {
      await _controller.sendCommand(
        command,
        approval: const CommandApproval(
          userConfirmed: true,
          safeConditionConfirmed: true,
        ),
      );
      _log('komut araca iletildi');
      if (!_disposed) {
        _ref.read(carPoseProvider.notifier).applyConfirmed(command);
      }
    } on CommandRejectedException catch (e) {
      sent = false;
      _log('komut reddedildi: ${e.reason.name}');
    } catch (_) {
      // Sonuç belirsiz: araç durumu yine de beklenir.
      _log('komutun sonucu belirsiz');
    } finally {
      _own = false;
    }
    if (_disposed) return;
    if (forApproach) {
      _actApproach(_approach.onCommandDone(sent: sent));
    } else {
      _act(_detector.onCommandDone(sent: sent));
    }
    _sync();
  }

  void _notify(String title, String body, {bool quiet = false}) {
    unawaited(_show(title, body, quiet));
  }

  Future<void> _show(String title, String body, bool quiet) async {
    try {
      final notifier = _ref.read(notifierProvider);
      await notifier.initialize(
        onTap: _ref.read(notificationNavigatorProvider).handlePayload,
      );
      await notifier.show(
        NotificationContent(
          id: kWalkAwayNotificationId,
          title: title,
          body: body,
          channel: NotifyChannel.alerts,
          target: NotifyTarget.vehicle,
          silent: quiet,
        ),
      );
    } catch (_) {
      _log('bildirim gösterilemedi');
    }
  }

  /// Bildirimdeki "Durdur".
  void stopByUser() {
    _stopped = true;
    _detector.reset();
    _approach.reset();
    _cancelWait();
    _log('bildirimden durduruldu');
    _sync();
  }

  /// "Mesafeyi ayarla" sürerken hiçbir otomatik komut gitmez.
  void beginCalibration() {
    _calibrating = true;
    _detector.reset();
    _approach.reset();
    _cancelWait();
    _sync();
  }

  void endCalibration() {
    if (_disposed || !_calibrating) return;
    _calibrating = false;
    _onSettings();
  }

  String get _serviceLine {
    if (!_linkUp) {
      return _unlockOn
          ? 'Araç bekleniyor. Yaklaşınca açılacak.'
          : 'Araç bekleniyor. Bağlanınca kilitlenecek.';
    }
    if (_unlockOn && _lock == 1) return 'Araca bağlı. Yaklaşınca açılacak.';
    return _lockOn ? 'Araca bağlı. Uzaklaşınca kilitlenecek.' : 'Araca bağlı.';
  }

  String get _line {
    if (!_settings.any) return 'Durum: kapalı';
    if (_calibrating) return 'Durum: mesafe ayarlanıyor';
    if (_stopped) return 'Durum: durduruldu, uygulamayı açınca sürer';
    if (!_linkUp) return 'Durum: araç bekleniyor';
    final locked = _lock == 1;
    final median = locked
        ? (_unlockOn ? _approach.median : null)
        : (_lockOn ? _detector.median : null);
    final car = locked ? ', araç kilitli' : '';
    if (median == null) return 'Durum: bağlı$car';
    final t = _settings.thresholds;
    final where = median >= (locked ? t.approachNear : t.armNear)
        ? 'yakında'
        : median < t.far
        ? 'uzakta'
        : locked
        ? 'arada'
        : 'uzaklaşıyor';
    return 'Durum: $where (−${-median})$car';
  }

  /// Ekran çizilirken çağrılabildiği için durum bir sonraki adımda yayınlanır.
  void _publish() {
    final next = AutoLockStatus(
      line: _line,
      events: List.unmodifiable(_events),
    );
    scheduleMicrotask(() {
      if (!_disposed) status.value = next;
    });
  }

  /// Zamanlayıcıyı, servisi ve arka plandaki bağlantıyı duruma uydurur.
  void _sync() {
    if (_disposed) return;
    final keeps = keepsLink;
    final waits = _unlockOn && _hasCar;
    final running =
        _active &&
        (keeps || waits || (_linkUp && _lockOn && _detector.confirming));
    if (running) {
      _timer ??= Timer.periodic(sampleEvery, (_) => _poll());
    } else {
      _timer?.cancel();
      _timer = null;
    }

    final serve = !_stopped && _settings.any && (keeps || waits);
    final text = _serviceLine;
    if (serve != _serviceOn) {
      _serviceOn = serve;
      final service = _ref.read(walkAwayServiceProvider);
      if (serve) {
        _serviceText = text;
        _log('arka plan servisi başlıyor');
        unawaited(
          service.start(stopByUser).then((ok) async {
            if (ok) return service.update(_serviceText ?? text);
            _log('arka plan servisi başlatılamadı');
          }),
        );
      } else {
        _log('arka plan servisi duruyor');
        unawaited(service.stop());
      }
    } else if (serve && text != _serviceText) {
      _serviceText = text;
      unawaited(_ref.read(walkAwayServiceProvider).update(text));
    }

    if (keeps) {
      _held = true;
    } else if (!_linkUp) {
      _held = false;
    } else if (_held && _background && _ref.read(autoConnectProvider)) {
      // Kilitlendi ya da kapatıldı: bağlantı her zamanki gibi bırakılır.
      scheduleMicrotask(_release);
    }
    _publish();
  }

  void _release() {
    if (_disposed || !_held || !_background || keepsLink || _busy) return;
    if (_controller.state != SmartAccessState.ready) return;
    _held = false;
    _releasing = true;
    unawaited(_link.release());
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _stateSub?.cancel();
    _statusSub?.cancel();
    status.dispose();
  }
}

/// Uygulamanın kökünde durur; özellik kapalıyken hiçbir şey kurmaz.
class WalkAwayHost extends ConsumerStatefulWidget {
  const WalkAwayHost({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<WalkAwayHost> createState() => _WalkAwayHostState();
}

class _WalkAwayHostState extends ConsumerState<WalkAwayHost> {
  late final AppLifecycleListener _lifecycle;
  bool _background = false;

  @override
  void initState() {
    super.initState();
    _background =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused;
    _lifecycle = AppLifecycleListener(onStateChange: _onState);
    ref.listenManual(
      walkAwayProvider.select((s) => s.any),
      (_, on) => _ensure(on),
      fireImmediately: true,
    );
  }

  void _ensure(bool enabled) {
    if (enabled) ref.read(walkAwayRuntimeProvider).setBackground(_background);
  }

  void _onState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _background = true;
    } else if (state == AppLifecycleState.resumed) {
      _background = false;
    } else {
      return;
    }
    _ensure(ref.read(walkAwayProvider).any);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
