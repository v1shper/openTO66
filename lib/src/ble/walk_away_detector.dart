/// "Uzaklaşınca kilitle" kararı: sinyal gücü, araç durumu ve bağlantıdan
/// kilit komutunun ne zaman (ve en çok bir kez) gönderileceğine karar verir.
///
/// Saf Dart: ekran, eklenti ve araç erişimi yoktur.
library;

import 'car_status.dart';
import 'signal_thresholds.dart';

export 'signal_thresholds.dart' show SignalThresholds, WalkAwaySensitivity;

/// Eşikler TAHMİNDİR; araçta henüz ölçülmedi.
abstract final class WalkAwayLimits {
  /// Kilit için yakındaki en güçlü değere göre gereken en az düşüş (dB).
  static const int drop = 12;

  /// Bu kadar düşüp hâlâ düşen sinyalde iki ölçüm yeter. Telefonla araç
  /// arasına vücudun girmesi (10–12 dB) buraya ulaşmaz.
  static const int steepDrop = 15;

  /// Bağlantı koptuğunda "zaten zayıflıyordu" saymak için gereken düşüş (dB).
  static const int weakeningDrop = 8;

  static const int window = 3;
  static const int minSamples = 3;
  static const int nearSamples = 3;
  static const int farSamples = 2;
  static const int steepSamples = 2;

  /// Komuttan sonra aracın kilitli görünmesi için beklenen süre.
  static const Duration confirm = Duration(seconds: 5);

  /// Güçlü sinyalde kopan bağlantı bu sürede dönerse kurulu kalınır.
  static const Duration reconnect = Duration(seconds: 30);

  /// Zayıflarken kopan bağlantı bu süre boyunca yeniden aranır; bulunursa
  /// kilit o zaman gönderilir.
  static const Duration lostLock = Duration(minutes: 3);

  /// Açık kapı bu sürede kapanırsa kilit yine gönderilir.
  static const Duration doorWait = Duration(minutes: 2);
}

/// Dedektörün istediği iş. [lock] dışındakiler yalnız bildirimdir.
enum WalkAwayAction { lock, locked, doorOpen, notSent, unconfirmed, linkLost }

class WalkAwayDetector {
  WalkAwayDetector({
    required this.clock,
    this.sensitivity = WalkAwaySensitivity.medium,
  });

  static const int _locked = 1;
  static const int _unlocked = 2;

  final DateTime Function() clock;
  WalkAwaySensitivity sensitivity;

  /// Kullanıcının ölçtüğü eşikler; yoksa hassasiyet geçerlidir.
  SignalThresholds? calibration;

  SignalThresholds get thresholds =>
      calibration ?? SignalThresholds.of(sensitivity);

  final SignalWindow _window = SignalWindow(
    size: WalkAwayLimits.window,
    minSamples: WalkAwayLimits.minSamples,
  );
  bool _connected = false;
  int? _lock;
  bool _open = false;
  bool _armed = false;
  int? _baseline;
  int? _median;
  int _nearCount = 0;
  int _farCount = 0;
  bool _confirming = false;
  DateTime? _confirmUntil;
  DateTime? _lostAt;
  bool _lostWeak = false;

  /// Kopmadan sonra dönüldü: araç hâlâ açık ve telefon yakın değilse kilitle.
  bool _resumeLock = false;

  /// Kapı açık olduğu için bekletilen kilidin son süresi.
  DateTime? _doorUntil;

  bool get armed => _armed;

  /// Kurulduktan beri görülen en güçlü ortanca.
  int? get baseline => _baseline;
  int? get median => _median;

  /// Kilit komutunun sonucu bekleniyor.
  bool get confirming => _confirming;

  /// Kurulu haldeyken bağlantı koptu; yeniden bağlanma bekleniyor.
  bool get awaitingReconnect => _lostAt != null;

  /// Zayıflarken koptu: bağlantı ısrarla aranmalı.
  bool get seekingCar => _lostAt != null && _lostWeak;

  /// Araç açık görünüyor: sinyal örneği yalnız bu durumda gerekir.
  bool get wantsSamples => _connected && _lock == _unlocked && !_confirming;

  void reset() {
    _disarm();
    _connected = false;
    _lock = null;
    _open = false;
    _confirming = false;
    _confirmUntil = null;
  }

  void onConnected() {
    if (_connected) return;
    final lost = _lostAt;
    final weak = lost != null && _lostWeak;
    final resume =
        lost != null &&
        clock().difference(lost) <
            (weak ? WalkAwayLimits.lostLock : WalkAwayLimits.reconnect);
    if (!resume) _disarm();
    _resumeLock = resume && weak;
    // Zayıflarken kopmada süre, karar verilene kadar saklanır.
    if (!_resumeLock) _lostAt = null;
    _doorUntil = null;
    _connected = true;
    _lock = null;
    _clearSamples();
  }

  /// Bağlantı kendiliğinden koptu.
  WalkAwayAction? onLinkLost() {
    if (!_connected) return null;
    final median = _median;
    final baseline = _baseline;
    final wasArmed = _armed && _lock != _locked;
    final wasConfirming = _confirming;
    final resuming = _resumeLock;
    _connected = false;
    _lock = null;
    _doorUntil = null;
    if (wasConfirming) {
      reset();
      return WalkAwayAction.unconfirmed;
    }
    if (resuming) {
      // Karar verilemeden yine koptu: ilk kopmanın süresi işlemeye devam eder.
      _resumeLock = false;
      return null;
    }
    if (!wasArmed) {
      _disarm();
      return null;
    }
    _lostAt = clock();
    _lostWeak =
        median != null &&
        baseline != null &&
        median < thresholds.armNear &&
        median <= baseline - WalkAwayLimits.weakeningDrop;
    return null;
  }

  WalkAwayAction? onStatus(CarStatus status) {
    if (!_connected) return null;
    final before = _lock;
    _lock = status.vehLockState;
    _open = status.openDoors.isNotEmpty;
    if (_lock == _locked) {
      final confirmed = _confirming;
      _confirming = false;
      _confirmUntil = null;
      // Kullanıcının ya da aracın kendi kilitlemesi de döngüyü bitirir.
      _disarm();
      return confirmed ? WalkAwayAction.locked : null;
    }
    // Yeni açılan kilit: yakınlık baştan görülmeli.
    if (_lock == _unlocked && before == _locked) _disarm();
    return null;
  }

  /// [busy]: kullanıcının kendi komutu yürüyor.
  WalkAwayAction? onSample(int rssi, {bool busy = false}) {
    // 0, 127 ve pozitif değerler geçersizdir.
    if (rssi >= 0 || !wantsSamples) return null;
    final previous = _median;
    final median = _window.add(rssi);
    if (median == null) return null;
    _median = median;
    final limits = thresholds;
    final near = median >= limits.armNear;

    if (_resumeLock) {
      if (busy) return null;
      _resumeLock = false;
      _lostAt = null;
      // Telefon yine yakında: olağan izlemeye dönülür.
      if (near) return null;
      return _decide();
    }

    if (_doorUntil != null) {
      if (near) {
        _doorUntil = null;
      } else {
        if (_open || busy || median >= limits.far) return null;
        _doorUntil = null;
        _confirming = true;
        _confirmUntil = null;
        return WalkAwayAction.lock;
      }
    }

    if (!_armed) {
      _nearCount = near ? _nearCount + 1 : 0;
      if (_nearCount >= WalkAwayLimits.nearSamples) {
        _armed = true;
        _baseline = median;
      }
      return null;
    }
    if (median > _baseline!) _baseline = median;
    final far =
        median < limits.far && median <= _baseline! - WalkAwayLimits.drop;
    _farCount = far ? _farCount + 1 : 0;
    final steep =
        far &&
        median <= _baseline! - WalkAwayLimits.steepDrop &&
        previous != null &&
        median <= previous &&
        rssi <= median;
    final needed = steep
        ? WalkAwayLimits.steepSamples
        : WalkAwayLimits.farSamples;
    if (_farCount < needed || busy) return null;
    return _decide();
  }

  /// Bu uzaklaşma için tek karar: yeniden kurulmak için yakınlık gerekir.
  WalkAwayAction _decide() {
    _armed = false;
    _nearCount = 0;
    _farCount = 0;
    if (_open) {
      _doorUntil = clock().add(WalkAwayLimits.doorWait);
      return WalkAwayAction.doorOpen;
    }
    _confirming = true;
    _confirmUntil = null;
    return WalkAwayAction.lock;
  }

  /// Komut çağrısı döndü. [sent] yanlışsa araca hiçbir şey gitmemiştir.
  WalkAwayAction? onCommandDone({required bool sent}) {
    if (!_confirming) return null;
    if (!sent) {
      _confirming = false;
      return WalkAwayAction.notSent;
    }
    _confirmUntil = clock().add(WalkAwayLimits.confirm);
    return null;
  }

  /// Süresi dolan beklemeleri sonuçlandırır.
  WalkAwayAction? tick() {
    final now = clock();
    final until = _confirmUntil;
    if (_confirming && until != null && !now.isBefore(until)) {
      _confirming = false;
      _confirmUntil = null;
      return WalkAwayAction.unconfirmed;
    }
    final door = _doorUntil;
    if (door != null && !now.isBefore(door)) _doorUntil = null;
    final lost = _lostAt;
    if (lost != null && !_connected) {
      final weak = _lostWeak;
      final limit = weak ? WalkAwayLimits.lostLock : WalkAwayLimits.reconnect;
      if (now.difference(lost) >= limit) {
        _lostAt = null;
        _disarm();
        return weak ? WalkAwayAction.linkLost : null;
      }
    }
    return null;
  }

  void _disarm() {
    _armed = false;
    _lostAt = null;
    _baseline = null;
    _resumeLock = false;
    _doorUntil = null;
    _clearSamples();
  }

  void _clearSamples() {
    _window.clear();
    _median = null;
    _nearCount = 0;
    _farCount = 0;
  }
}
