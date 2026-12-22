// 前車起步偵測 / 綠燈起步偵測 / 車輛停等計時
//
// 移植自 openpilot-spmaster-dev（sunnypilot）：
//   sunnypilot/selfdrive/controls/lib/e2e_alerts_helper.py   （偵測邏輯：門檻、狀態機）
//   selfdrive/ui/sunnypilot/onroad/circular_alerts.py        （畫面：顯示 3 秒、停等計時）
//
// 與 sunnypilot 的刻意差異：
//   - sunnypilot 在 comma 的縱向規劃器裡計算，結果經 longitudinalPlanSP.e2eAlerts 給 UI；
//     dp / 其他分支沒有這個訊息，所以 opview 在手機端用同樣的輸入與門檻重算：
//       modelV2.position.x、radarState.leadOne、carState（standstill / vEgo / gasPressed）、
//       selfdriveState.enabled（取代 carControl.enabled）。
//   - sunnypilot 以 modelV2 幀數（DT_MDL = 0.05 s）累計時間；opview 改用手機單調時鐘的實際間隔
//     （每次最多算 0.2 s），手機合併 / 丟棄舊訊息時計時仍正確。超過 2 秒沒有資料（斷線）就整個重置。
//   - leadOne 是否存在：dragonpilot 的 cereal 欄位為 status，sunnypilot / 新版 openpilot 為 present，兩個都認（leadPresent）。
//   - 綠燈起步的前車條件（v37，刻意不同）：sunnypilot 只要有前車（任何距離）就不偵測綠燈。
//     台灣停紅燈時前方常有機車停在 8～10 m（實測影片：前車 8～10 m，轉綠也沒有任何提醒），
//     8 m 外的前車也不在前車起步的範圍內，結果兩種提醒都不會出現。
//     opview 改為：前車在 8 m 內（交給前車起步）才不偵測綠燈；8 m 外或沒有前車都偵測綠燈。
//     同一次停等前車起步已提醒過，就不再提醒綠燈（避免前車開走後又接著提醒一次）。
//   - 防誤觸（v2.1.3，刻意不同）：停等時左右來車切來切去，sunnypilot 的條件會一閃即過。
//       綠燈：路徑 > 30 m 要持續 0.7 s 才提醒（sunnypilot 0.3 s；前車起步仍為 0.3 s），
//             橫向來車之間的短空檔不會觸發。
//       綠燈：同一次停等只提醒一次，車子真的開動（vEgo > 0.1）才清除；
//             sunnypilot 在 8 m 內有車閃一下時狀態機重置，同一次停等會再提醒。
//       8 m 內前車要連續看到 0.5 s 才算數：橫穿的車一閃而過，不會被當成前車
//             （不會擋掉綠燈，也不會被當成前車起步的前車）。
//
// 只在 openpilot 未啟用、停車中時運作（與 sunnypilot 相同：allowed = 靜止 && 沒踩油門 && 未啟用 && 2 秒內沒移動）。
// 提醒僅供參考，起步前仍須駕駛自行確認路況。

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:opview/selfdrive/ui/ui_state.dart';

enum StopGoKind { greenLight, leadDepart }

class StopGoAlerts extends ChangeNotifier {
  StopGoAlerts({Stopwatch? clock}) : _clock = clock ?? (Stopwatch()..start());
  static final StopGoAlerts instance = StopGoAlerts();

  // e2e_alerts_helper.py
  static const greenLightXThreshold = 30.0;    // 模型路徑最遠點 > 30 m 視為前方淨空（燈號轉綠）
  static const leadDepartDistThreshold = 1.0;  // 前車距離比停等時最近距離多 1 m
  static const triggerTimerThreshold = 0.3;    // 條件持續 0.3 s 才提醒（前車起步）
  static const greenLightHoldTime = 0.7;       // 綠燈：路徑 > 30 m 持續 0.7 s 才提醒（v2.1.3，防橫向來車空檔）
  static const closeLeadConfirmTime = 0.5;     // 8 m 內前車連續 0.5 s 才算數（v2.1.3，防橫穿車一閃）
  static const closeLeadDist = 8.0;            // 前車在 8 m 內才算「停在前車後面」
  static const leadArmTime = 1.0;              // 停穩 1 s 後才開始偵測前車起步
  static const recentMovingTime = 2.0;         // 2 s 內移動過不算停等
  // circular_alerts.py
  static const displayFor = Duration(seconds: 3);
  static const _resetGap = 2.0;                // 超過 2 s 沒資料：重置

  static const _inactive = 0, _armed = 1, _consumed = 2;

  final Stopwatch _clock;
  double get _now => _clock.elapsedMicroseconds / 1e6;

  bool greenLightEnabled = false;
  bool leadDepartEnabled = false;
  bool standstillTimerEnabled = false;

  /// 設定變更（顯示設定）
  void configure({required bool greenLight, required bool leadDepart, required bool standstillTimer}) {
    final changed = greenLight != greenLightEnabled || leadDepart != leadDepartEnabled ||
        standstillTimer != standstillTimerEnabled;
    greenLightEnabled = greenLight;
    leadDepartEnabled = leadDepart;
    standstillTimerEnabled = standstillTimer;
    if (changed) notifyListeners();
  }

  /// 每次提醒觸發一次（聲音用；直向、橫向都會收到）
  final StreamController<StopGoKind> _events = StreamController<StopGoKind>.broadcast();
  Stream<StopGoKind> get events => _events.stream;

  // 畫面狀態
  StopGoKind? _shownKind;
  double _shownUntil = -1;
  double? _standstillSince;
  bool _standstill = false;

  /// 目前要顯示的起步提醒（3 秒內），沒有則 null
  StopGoKind? get activeAlert => _now < _shownUntil ? _shownKind : null;
  /// 停等計時（秒）；不在停等或功能關閉時 null
  double? get standstillSeconds =>
      standstillTimerEnabled && _standstill && _standstillSince != null ? _now - _standstillSince! : null;

  /// 停等計時（秒），不看「車輛停等計時」開關；懸浮窗用（2026-12-10）。不在停等時 null
  double? get standstillSecondsAny =>
      _standstill && _standstillSince != null ? _now - _standstillSince! : null;

  // 偵測狀態
  double? _lastUpdate;
  double? _lastMovingAt;
  int _glState = _inactive, _ldState = _inactive;
  double _glTimer = 0, _ldTimer = 0, _ldArmTimer = 0;
  double _closeTimer = 0; // 8 m 內前車已連續出現的時間
  double _lastLeadDistance = -1;
  bool _allowed = false, _lastAllowed = false;
  bool _ldConfirmedLead = false, _ldArmed = false;
  bool _ldFiredThisStop = false; // 這次停等已提醒過前車起步（離開停等才清除）
  bool _glFiredThisStop = false; // 這次停等已提醒過綠燈（車子開動才清除）

  @visibleForTesting
  bool get allowed => _allowed;

  void reset() {
    _lastUpdate = null;
    _lastMovingAt = null;
    _glState = _ldState = _inactive;
    _glTimer = _ldTimer = _ldArmTimer = 0;
    _closeTimer = 0;
    _lastLeadDistance = -1;
    _allowed = _lastAllowed = false;
    _ldConfirmedLead = _ldArmed = false;
    _ldFiredThisStop = false;
    _glFiredThisStop = false;
    _standstillSince = null;
    _standstill = false;
    _shownUntil = -1;
  }

  /// modelV2 到達時呼叫（UIState.applyModelV2）。[nowSec] 只給測試用。
  void update(UIState s, {double? nowSec}) {
    final now = nowSec ?? _now;
    final last = _lastUpdate;
    if (last != null && now - last > _resetGap) reset();
    final dt = _lastUpdate == null ? 0.05 : (now - _lastUpdate!).clamp(0.0, 0.2);
    _lastUpdate = now;

    final standstill = s.standstill;
    final moving = !standstill && s.vEgo > 0.1;
    if (moving) {
      _lastMovingAt = now;
      _glFiredThisStop = false;
    }
    // python: last_moving_frame == -1（開機後從沒移動過）也算 recent_moving → 不允許
    final recentMoving = _lastMovingAt == null || now - _lastMovingAt! < recentMovingTime;
    _allowed = !moving && !s.gasPressed && !s.enabled && !recentMoving;

    // 停等計時（circular_alerts.py：car_state.standstill）
    _standstill = standstill;
    if (standstill) {
      _standstillSince ??= now;
    } else {
      _standstillSince = null;
    }

    final lead = s.leadOne;
    final hasLead = leadPresent(lead);
    final dRel = (lead?['dRel'] as num?)?.toDouble() ?? double.infinity;
    final modelX = s.pathX;
    final farX = modelX.isEmpty ? 0.0 : modelX.last;
    // 停在前車後方（8 m 內），要連續 0.5 s 才算；離開 8 m 立即不算（不加遲滯）
    final rawClose = hasLead && dRel < closeLeadDist;
    _closeTimer = rawClose ? _closeTimer + dt : 0;
    final closeLead = _closeTimer >= closeLeadConfirmTime - 1e-9;

    // 綠燈起步
    var glTrigger = false;
    if (_glState == _armed) {
      _glTimer = farX > greenLightXThreshold ? _glTimer + dt : 0;
      if (_glTimer > greenLightHoldTime) glTrigger = true;
    } else {
      _glTimer = 0;
    }

    // 前車起步
    if (_allowed && !_lastAllowed && closeLead) {
      _ldConfirmedLead = true;
    } else if (!_allowed) {
      _ldConfirmedLead = false;
    }
    if (_allowed && _ldConfirmedLead && closeLead) {
      _ldArmTimer += dt;
      if (_ldArmTimer >= leadArmTime) _ldArmed = true;
    } else {
      _ldArmTimer = 0;
      _ldArmed = false;
    }

    var ldTrigger = false;
    if (_ldState == _armed) {
      if (_lastLeadDistance == -1 || dRel < _lastLeadDistance) _lastLeadDistance = dRel;
      if (_lastLeadDistance != -1 && dRel - _lastLeadDistance > leadDepartDistThreshold) {
        _ldTimer += dt;
      } else {
        _ldTimer = 0;
      }
      if (_ldTimer > triggerTimerThreshold) ldTrigger = true;
    } else {
      _lastLeadDistance = -1;
      _ldTimer = 0;
    }
    _lastAllowed = _allowed;
    if (!_allowed) _ldFiredThisStop = false;

    // 綠燈：8 m 內沒有前車（sunnypilot 為「沒有任何前車」，見檔案開頭），且這次停等前車起步還沒提醒過
    // 綠燈這次停等已提醒過就不再提醒（v2.1.3）
    final gl = _stateMachine(_glState, greenLightEnabled,
        _allowed && !closeLead && !_ldFiredThisStop && !_glFiredThisStop, glTrigger);
    _glState = gl.$1;
    if (gl.$2) _glFiredThisStop = true;
    final ld = _stateMachine(_ldState, leadDepartEnabled, _allowed && _ldArmed, ldTrigger);
    _ldState = ld.$1;
    if (ld.$2) _ldFiredThisStop = true;

    // circular_alerts.py：綠燈優先
    final fired = gl.$2 ? StopGoKind.greenLight : ld.$2 ? StopGoKind.leadDepart : null;
    if (fired != null) {
      _shownKind = fired;
      _shownUntil = now + displayFor.inMicroseconds / 1e6;
      debugPrint('[opview] ${fired == StopGoKind.greenLight ? '綠燈起步' : '前車起步'}提醒');
      _events.add(fired);
      notifyListeners();
    }
  }

  static (int, bool) _stateMachine(int state, bool enabled, bool allowed, bool triggered) {
    if (state != _inactive) {
      if (!allowed || !enabled) {
        state = _inactive;
      } else if (state == _armed && triggered) {
        state = _consumed;
      }
    } else if (allowed && enabled) {
      state = _armed;
    }
    return (state, triggered);
  }
}

/// m:ss（circular_alerts.py：f"{minute:01d}:{second:02d}"）
String formatStandstill(double seconds) {
  final s = seconds.floor();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}
