import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'agent_control.dart';
import 'screen_frames.dart';
import 'screen_scanner.dart';
import 'vable_no_op.dart';
import 'models/agent_models.dart';
import 'models/ui_element.dart';
import 'models/context_models.dart';
import 'vable_logger.dart';

// What the agent is told after an action, matching the web widget. The agent
// treats "Clicked" and "Filled in" as unproven until the change report backs them.
const String _elementGoneResult = 'Failed: that element is no longer on the screen';
const String _fieldGoneResult = 'Failed: that field is no longer on the screen';
const String _disabledResult = "Failed: that's turned off right now, so it can't be used";
const String _notTypableResult = "Failed: that field can't be typed in";
const String _noBackResult = "Failed: there's nothing to go back to";
const String _noScrollResult = "Failed: there's nothing more to scroll to that way";
const String _blockedResult =
    'Not done: this app keeps that for the user. Ask them to check it and do it themselves.';
const String _notAdjustableResult = "Failed: that can't be moved up or down";

/// What the agent is told when it tries a control kept with [VableRequiresUser].
String _waitingForUserResult(String reason, {required bool canPoint}) =>
    'Waiting for the user: $reason. This is for them to do, so '
    '${canPoint ? 'show it to them with pointAt and ' : ''}ask them to do it themselves.';

const Duration _settleInterval = Duration(milliseconds: 400);
const Duration _minSettleTime = Duration(milliseconds: 800);
const Duration _maxSettleTime = Duration(seconds: 3);
const Duration _focusTime = Duration(milliseconds: 300);
const int _maxAdjustSteps = 50;

const int _maxNewTexts = 5;
const int _maxTextLength = 200;

/// The screen at one moment, for telling what an action changed.
class VableScreenSnapshot {
  VableScreenSnapshot._(this.texts, this.signature);

  final Set<String> texts;
  final String signature;
}

/// Manages periodic screen scanning and communication with native Android
class ScreenScannerManager with WidgetsBindingObserver{
  static final ScreenScannerManager _instance =
      ScreenScannerManager._internal();

  factory ScreenScannerManager() => _instance;

  ScreenScannerManager._internal() {
    _control.labelAt = labelAt;
    _control.isAssistantUiAt = _isAssistantUiAt;
  }

  VableAgentControl get _control => VableAgentControl.instance;

  final FlutterScreenScanner _scanner = FlutterScreenScanner();
  final MethodChannel _channel = const MethodChannel('vable_flutter');

  /// Records what the user saw during a call, when the project turns it on.
  late final VableScreenFrames frames = VableScreenFrames(
    context: () => _context,
    route: () => _routeName,
    scanner: _scanner,
    channel: _channel,
  );

  Timer? _scanTimer;
  BuildContext? _context;
  bool _isScanning = false;
  Duration _scanInterval = const Duration(seconds: 3);

  List<ClickableElement> _lastClickableElements = [];
  List<InputElement> _lastInputElements = [];
  List<ClickableElement> _lastAdjustableElements = [];

  /// Screens already warned about for unlabelled controls, so it's said once.
  final Set<String?> _warnedUnlabelled = {};

  /// What was last sent, so a screen that hasn't changed isn't sent again.
  String? _lastSentScreen;

  /// The page on screen, from [VableNavigatorObserver].
  String? _routeName;

  /// Routes registered by Vable — kept in sync via [updateRoutes].
  List<VableRoute> _routes = [];

  /// What the app sent through [Vable.updateIntents]. Each context update
  /// replaces the last one on the server, so scans have to send it again.
  VableContextUpdate _hostContext = const VableContextUpdate();

  /// The clickable elements found during the most recent scan.
  List<ClickableElement> get lastClickableElements =>
      List.unmodifiable(_lastClickableElements);

  /// The input elements found during the most recent scan.
  List<InputElement> get lastInputElements =>
      List.unmodifiable(_lastInputElements);

  /// The sliders and steppers found during the most recent scan.
  List<ClickableElement> get lastAdjustableElements =>
      List.unmodifiable(_lastAdjustableElements);

  /// Called by [Vable] whenever its route list changes so that
  /// [_sendIntentContextToNative] can include up-to-date route context.
  void updateRoutes(List<VableRoute> routes) {
    _routes = List.of(routes);
  }

  /// Called by [Vable.updateIntents] so scans keep the app's own context.
  void updateHostContext(VableContextUpdate contextUpdate) {
    _hostContext = contextUpdate;
  }

  /// What the app has sent so far.
  VableContextUpdate get hostContext => _hostContext;

  /// The handler the app gave for the intent called [name], if any.
  VableIntentHandler? intentHandler(String name) {
    for (final intent in _hostContext.intents) {
      if (intent.name == name) return intent.onIntent;
    }
    return null;
  }

  /// The app's context together with what the agent needs from the SDK. Each
  /// update replaces the last one, so sending the app's alone would take away
  /// the agent's tools.
  VableContextUpdate fullContext() => _withScreenTools(
    _lastClickableElements,
    _lastInputElements,
  );

  /// Start periodic screen scanning
  void startScanning({
    required BuildContext context,
    Duration? scanInterval,
  }) {
    if (_isScanning) {
      VableLogger.debug('[VableFlutter] Screen scanning already active');
      return;
    }

    // Find the nearest Navigator's context (never unmounts)
    final navigatorContext = Navigator.maybeOf(context)?.context;
    _context = navigatorContext ?? context;

    _scanInterval = scanInterval ?? _scanInterval;
    _isScanning = true;
    // So a touch can be told to the agent by what was touched
    _control.labelAt = labelAt;
    _control.isAssistantUiAt = _isAssistantUiAt;

    VableLogger.debug('[VableFlutter] Starting screen scanning with interval: ${_scanInterval.inSeconds}s');

    // Perform initial scan immediately
    _performScan();

    // Schedule periodic scans
    _scanTimer = Timer.periodic(_scanInterval, (_) {
      _performScan();
    });
  }

  /// Stop periodic screen scanning
  void stopScanning() {
    _scanner.release();
    _lastSentScreen = null;
    if (!_isScanning) return;

    VableLogger.debug('[VableFlutter] Stopping screen scanning');
    _scanTimer?.cancel();
    _scanTimer = null;
    _isScanning = false;
    _context = null;
  }

  /// Update the current context (typically called by NavigatorObserver)
  void updateContext(BuildContext context) {
    _context = context;
  }

  /// Update the page on screen (called by NavigatorObserver)
  void updateRouteName(String? name) {
    _routeName = name;
  }

  /// Perform a single screen scan and send to native Android
  Future<void> _performScan() async {
    if (_context == null) {
      VableLogger.error('[VableFlutter] Context is null - cannot scan. Ensure NavigatorObserver is configured.');
      return;
    }

    if (!_context!.mounted) {
      VableLogger.debug('[VableFlutter] Context is unmounted - waiting for navigation update');
      return;
    }

    try {
      final screenState = await _scanner.scanScreen(
        _context!,
        routeName: _routeName,
        isPrivateAt: _isKeptFromAgentAt,
        requiresUserAt: _requiresUserAt,
      );

      if (screenState != null) {
        // Grab clickables and inputs while the scanner's state is fresh.
        _lastClickableElements = List.of(_scanner.lastClickableElements);
        _lastInputElements = List.of(_scanner.lastInputElements);
        _lastAdjustableElements = List.of(_scanner.lastAdjustableElements);
        _logClickableElements(_lastClickableElements);
        _warnAboutUnlabelled(_scanner.lastUnlabelled);

        final screen = _snapshotOf(screenState).signature;
        if (screen == _lastSentScreen) return;
        _lastSentScreen = screen;

        // The frame shows what the user saw when the agent got this snapshot
        frames.onPage();
        await Future.wait([
          _sendScreenContextToNative(screenState),
          _sendIntentContextToNative(_lastClickableElements, _lastInputElements),
        ]);
      }
    } catch (e, stackTrace) {
      VableLogger.error('[VableFlutter] Error during scan: $e');
      VableLogger.error('[VableFlutter] Stack trace: $stackTrace');
    }
  }

  /// Log every clickable element that has text content.
  void _logClickableElements(List<ClickableElement> elements) {
    if (elements.isEmpty) {
      VableLogger.debug('[VableFlutter] No clickable elements with text found.');
      return;
    }
    VableLogger.debug('[VableFlutter] Clickable elements (${elements.length}):');
    for (int i = 0; i < elements.length; i++) {
      VableLogger.debug('[VableFlutter]   [$i] ${elements[i]}');
    }
  }

  /// Tells a developer, in debug builds, about controls the agent can't use
  /// because nothing says what they are, such as an icon button with no tooltip.
  void _warnAboutUnlabelled(List<Rect> unlabelled) {
    if (!kDebugMode || unlabelled.isEmpty || !_warnedUnlabelled.add(_routeName)) return;

    final where = unlabelled
        .map((rect) => '(${rect.left.round()}, ${rect.top.round()}) '
            '${rect.width.round()}x${rect.height.round()}')
        .join(', ');
    VableLogger.info(
      '[VableFlutter] ${unlabelled.length} control(s) on ${_routeName ?? 'this screen'} '
      "have no label, so the agent and screen readers can't use them. Give each a "
      'tooltip or wrap it in Semantics(label: ...). At: $where',
    );
  }

  /// What the agent is told when no element on screen has [id].
  String _missingResult(String id, String goneResult) {
    if (!FlutterScreenScanner.isScanId(id)) {
      return 'Failed: no element has the id "$id". Use an id from the options.';
    }
    return _scanner.isDisabled(id) ? _disabledResult : goneResult;
  }

  /// Taps [id] for the agent and returns what happened, for its tool result.
  ///
  /// Scans first so it acts on what's on screen now, not what the agent last saw.
  Future<String> clickForAgent(String id, {String? actionId}) async {
    final known = _clickable(id);
    await _performScan();
    final element = _clickable(id) ?? _sameElement(_lastClickableElements, known?.label, (e) => e.label);
    if (element == null) return _missingResult(id, _elementGoneResult);

    final center = await _bringOnScreen(element.id, element.isOffScreen, element.center);
    if (_refusalAt(center) case final refused?) return refused;

    final waited = await _waitToAct(
      VableAction(
        id: actionId ?? _control.localId(),
        kind: VableActionKind.click,
        tool: 'clickElement',
        args: {'id': id},
      ),
      element.id,
      element.label,
    );
    if (waited != null) return waited;

    final before = await captureScreen();
    _scanner.tap(element.id);
    return 'Clicked. ${await describeChangeSince(before)}';
  }

  /// Types [text] into [id] for the agent and returns what happened, for its
  /// tool result.
  Future<String> inputForAgent(String id, String text, {String? actionId}) async {
    final known = _input(id);
    final before = await captureScreen();
    final problem = await _fillField(
      id,
      text,
      knownLabel: known?.label,
      actionId: actionId ?? _control.localId(),
      tool: 'inputText',
    );
    if (problem != null) return problem;
    return 'Filled in. ${await describeChangeSince(before)}';
  }

  /// Types into several fields for the agent in one action, in the order
  /// given, and returns what happened to each, for its tool result. A whole
  /// form then takes the agent one step instead of one per field, each with
  /// its own wait for the model.
  ///
  /// Each field is its own [VableAction], so the app's gate and events see
  /// them one at a time, as the user does. A field that can't be filled
  /// doesn't stop the rest; the user stopping the agent does.
  Future<String> fillFieldsForAgent(
    List<({String id, String text})> fields, {
    String? actionId,
  }) async {
    if (fields.isEmpty) return 'Failed: no fields were given';
    final baseId = actionId ?? _control.localId();
    // Each field as the agent saw it, before typing into one changes the rest
    final known = [for (final field in fields) _input(field.id)];
    String nameOf(int i) {
      final label = known[i]?.label.trim() ?? '';
      return label.isEmpty ? fields[i].id : '"$label"';
    }

    final before = await captureScreen();
    final filled = <String>[];
    final problems = <({String name, String reason})>[];
    String? stopped;
    var next = 0;
    for (; next < fields.length; next++) {
      // One field keeps the tool call's own id, so its action reads as before
      final partId = fields.length == 1 ? baseId : '$baseId:${next + 1}';
      final problem = await _fillField(
        fields[next].id,
        fields[next].text,
        knownLabel: known[next]?.label,
        actionId: partId,
        tool: 'fillFields',
      );
      if (partId != baseId) _control.finishPart(partId, problem ?? 'Filled in.');
      if (problem == stoppedResult || problem == movedOnResult) {
        stopped = problem;
        break;
      }
      if (problem == null) {
        filled.add(nameOf(next));
      } else {
        problems.add((name: nameOf(next), reason: problem));
      }
    }

    final left = [for (var i = next; i < fields.length; i++) nameOf(i)];
    if (filled.isEmpty && stopped != null) return stopped;
    if (filled.isEmpty) {
      // One reason for all of them reads as it would for a single field
      final reasons = problems.map((p) => p.reason).toSet();
      if (reasons.length == 1) return reasons.single;
      return 'Failed: no field was filled in. ${_fieldProblems(problems)}';
    }
    return [
      'Filled in ${filled.join(', ')}.',
      if (problems.isNotEmpty) 'Not filled in: ${_fieldProblems(problems)}',
      if (stopped != null) '$stopped Left as they were: ${left.join(', ')}.',
      await describeChangeSince(before),
    ].where((part) => part.isNotEmpty).join(' ');
  }

  String _fieldProblems(List<({String name, String reason})> problems) => problems
      .map((p) => '${p.name}: ${p.reason}${p.reason.endsWith('.') ? '' : '.'}')
      .join(' ');

  /// Types [text] into the field [id] once the app lets the agent. Returns
  /// null when it's typed, or what to tell the agent instead.
  Future<String?> _fillField(
    String id,
    String text, {
    required String? knownLabel,
    required String actionId,
    required String tool,
  }) async {
    await _performScan();
    final element = _input(id) ?? _sameElement(_lastInputElements, knownLabel, (e) => e.label);
    if (element == null) return _missingResult(id, _fieldGoneResult);

    final center = await _bringOnScreen(element.id, element.isOffScreen, element.center);
    if (_refusalAt(center) case final refused?) return refused;

    final waited = await _waitToAct(
      VableAction(
        id: actionId,
        kind: VableActionKind.inputText,
        tool: tool,
        args: {'id': id, 'text': text},
      ),
      element.id,
      element.label,
    );
    if (waited != null) return waited;

    if (!await _typeInto(element.id, text)) return _notTypableResult;
    return null;
  }

  /// Moves a slider for the agent, by [steps] or until it reaches [target], and
  /// returns where it ended up, for its tool result.
  Future<String> adjustForAgent(
    String id, {
    required bool up,
    int steps = 1,
    num? target,
    String? actionId,
  }) async {
    final known = _adjustable(id);
    await _performScan();
    final element = _adjustable(id) ??
        _sameElement(_lastAdjustableElements, known?.label, (e) => e.label);
    if (element == null) {
      if (_clickable(id) != null || _input(id) != null) return _notAdjustableResult;
      return _missingResult(id, _elementGoneResult);
    }

    final center = await _bringOnScreen(element.id, element.isOffScreen, element.center);
    if (_refusalAt(center) case final refused?) return refused;

    final waited = await _waitToAct(
      VableAction(
        id: actionId ?? _control.localId(),
        kind: VableActionKind.adjust,
        tool: 'adjustSlider',
        args: {'id': id, 'direction': up ? 'up' : 'down', 'steps': steps, if (target != null) 'target': target},
      ),
      element.id,
      element.label,
    );
    if (waited != null) return waited;

    final before = await captureScreen();
    final limit = target == null ? steps.clamp(1, _maxAdjustSteps) : _maxAdjustSteps;
    var label = element.label;
    // A target says which way to go, whatever direction was given
    final current = _numberIn(label);
    if (target != null && current != null && current != target) up = current < target;
    for (var step = 0; step < limit; step++) {
      if (target != null && _hasReached(label, target, up: up)) break;
      _scanner.adjust(element.id, up: up);
      await WidgetsBinding.instance.endOfFrame;
      await _performScan();
      final moved = _adjustable(element.id)?.label;
      // It's at the end of its range
      if (moved == null || moved == label) break;
      label = moved;
    }
    final change = await describeChangeSince(before);
    return 'Moved. It now reads "$label". $change'.trim();
  }

  /// Whether a slider's label shows it has reached [target], going [up] or down.
  bool _hasReached(String label, num target, {required bool up}) {
    final value = _numberIn(label);
    if (value == null) return false;
    return up ? value >= target : value <= target;
  }

  /// The last number in a slider's label, which is its value.
  num? _numberIn(String label) {
    final match = RegExp(r'-?\d+(\.\d+)?').allMatches(label).lastOrNull;
    return match == null ? null : num.tryParse(match.group(0)!);
  }

  /// Scrolls the main list for the agent and returns what came into view, for
  /// its tool result.
  Future<String> scrollForAgent({required bool down, String? actionId}) async {
    final waited = await _control.beforeAct(VableAction(
      id: actionId ?? _control.localId(),
      kind: VableActionKind.scroll,
      tool: 'scrollScreen',
      args: {'direction': down ? 'down' : 'up'},
    ));
    if (waited != null) return waited;
    await _performScan();
    final before = await captureScreen();
    if (!_scanner.scroll(down: down)) return _noScrollResult;
    return 'Scrolled. ${await describeChangeSince(before)}';
  }

  /// Goes back for the agent and returns what it found, for its tool result.
  /// Back arrows are often icons with no label, which would leave it stuck.
  Future<String> goBackForAgent({String? actionId}) async {
    if (_navigatorWithHistory() == null) return _noBackResult;
    final waited = await _control.beforeAct(VableAction(
      id: actionId ?? _control.localId(),
      kind: VableActionKind.goBack,
      tool: 'goBack',
    ));
    if (waited != null) return waited;
    final navigator = _navigatorWithHistory();
    if (navigator == null) return _noBackResult;

    final before = await captureScreen();
    if (!await navigator.maybePop()) return _noBackResult;
    return 'Went back. ${await describeChangeSince(before)}';
  }

  /// Leaves a page that came up empty, and returns whether it did. Routes that
  /// need an item passed to them show nothing when opened by path alone.
  Future<bool> leaveEmptyScreen() async {
    final screen = await captureScreen();
    if (screen == null || screen.texts.isNotEmpty) return false;

    final navigator = _navigatorWithHistory();
    if (navigator == null) return false;
    await navigator.maybePop();
    return true;
  }

  /// The nearest navigator with something to go back to, which can be the root
  /// one when the page on top is outside the app's tabs.
  NavigatorState? _navigatorWithHistory() {
    if (_context == null || !_context!.mounted) return null;

    final navigators = [
      Navigator.maybeOf(_context!),
      Navigator.maybeOf(_context!, rootNavigator: true),
    ];
    for (final navigator in navigators) {
      if (navigator != null && navigator.canPop()) return navigator;
    }
    return null;
  }

  ClickableElement? _clickable(String id) =>
      _lastClickableElements.cast<ClickableElement?>().firstWhere((e) => e?.id == id, orElse: () => null);

  InputElement? _input(String id) =>
      _lastInputElements.cast<InputElement?>().firstWhere((e) => e?.id == id, orElse: () => null);

  ClickableElement? _adjustable(String id) =>
      _lastAdjustableElements.cast<ClickableElement?>().firstWhere((e) => e?.id == id, orElse: () => null);

  /// A rebuild can replace an element between the agent seeing it and acting on
  /// it. Only a label that can't mean anything else counts as the same element.
  T? _sameElement<T>(List<T> elements, String? label, String Function(T) labelOf) {
    if (label == null) return null;
    final matches = elements.where((e) => labelOf(e) == label);
    return matches.length == 1 ? matches.first : null;
  }

  /// Scrolls to an element if it needs it, and returns where it ended up.
  Future<Offset> _bringOnScreen(String id, bool isOffScreen, Offset center) async {
    if (!isOffScreen) return center;

    _scanner.showOnScreen(id);
    await _waitForScreenToSettle();
    await _performScan();
    return _clickable(id)?.center ?? _input(id)?.center ?? center;
  }

  /// Focuses a field by tapping it, and types into whichever field took focus.
  /// A field can move once the keyboard opens, so its position can't find it.
  Future<bool> _typeInto(String id, String text) async {
    _scanner.tap(id);
    await Future.delayed(_focusTime);

    final field = FocusManager.instance.primaryFocus?.context
        ?.findAncestorStateOfType<EditableTextState>();
    if (field == null) return false;

    final delay = _control.typing.perCharacter;
    if (delay == null || text.isEmpty) {
      field.updateEditingValue(TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ));
    } else {
      // Character by character, so the user sees it typed. Like typing all at
      // once, it replaces what was there.
      final characters = text.characters.toList();
      var typed = '';
      for (var i = 0; i < characters.length; i++) {
        if (!field.mounted) return false;
        typed += characters[i];
        field.updateEditingValue(TextEditingValue(
          text: typed,
          selection: TextSelection.collapsed(offset: typed.length),
        ));
        if (i < characters.length - 1) await Future.delayed(delay);
      }
    }
    // The agent is typing, so the keyboard would only cover the screen
    field.widget.focusNode.unfocus();
    return true;
  }

  /// Why the agent can't act at [position], or null when it can. Hit tests
  /// like a real tap, because a tap lands by position: a clickable parent's
  /// centre can sit on a [VableNoOp] that it doesn't otherwise know of.
  String? _refusalAt(Offset position) {
    if (_isKeptFromAgentAt(position)) return _blockedResult;
    final reason = _requiresUserAt(position);
    if (reason != null) return _waitingForUserResult(reason, canPoint: _control.headless);
    return null;
  }

  /// Whether [position] is inside a [VableAssistantUi].
  bool _isAssistantUiAt(Offset position) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      position,
      WidgetsBinding.instance.platformDispatcher.implicitView!.viewId,
    );
    return result.path.any((entry) {
      final target = entry.target;
      return target is RenderMetaData && target.metaData == vableAssistantUiMarker;
    });
  }

  /// The reason a [VableRequiresUser] gives, if one covers [position].
  String? _requiresUserAt(Offset position) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      position,
      WidgetsBinding.instance.platformDispatcher.implicitView!.viewId,
    );
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderMetaData && target.metaData is VableRequiresUserMarker) {
        return (target.metaData as VableRequiresUserMarker).reason;
      }
    }
    return null;
  }

  /// Waits for the app to let the agent act on [elementId], through any
  /// pause and its gate. Then finds the element again, since the screen may
  /// have changed meanwhile. Returns the result to give the agent instead, or
  /// null to go ahead.
  Future<String?> _waitToAct(VableAction action, String elementId, String label) async {
    final waited = await _control.beforeAct(
      action.withElement(elementId: elementId, label: label, bounds: _boundsOf(elementId)),
    );
    if (waited != null) return waited;

    await _performScan();
    if (_boundsOf(elementId) != null) return null;
    // It went while the app or the user held the agent back
    final result = _missingResult(elementId, _elementGoneResult);
    return result;
  }

  /// Where an element was in the latest scan.
  Rect? _boundsOf(String id) =>
      _clickable(id)?.bounds ?? _input(id)?.bounds ?? _adjustable(id)?.bounds;

  /// The label of the smallest control at [position], from the latest scan.
  String? labelAt(Offset position) {
    String? label;
    double? smallest;
    void consider(Rect bounds, String name) {
      if (!bounds.contains(position)) return;
      final area = bounds.width * bounds.height;
      if (smallest == null || area < smallest!) {
        smallest = area;
        label = name;
      }
    }

    for (final e in _lastClickableElements) {
      consider(e.bounds, e.label);
    }
    for (final e in _lastInputElements) {
      consider(e.bounds, e.label);
    }
    for (final e in _lastAdjustableElements) {
      consider(e.bounds, e.label);
    }
    return label;
  }

  /// Shows the user a control without touching it, by telling the app to
  /// highlight it, and returns the result for the agent.
  Future<String> pointAtForAgent(String id, {String? actionId}) async {
    await _performScan();
    final bounds = _boundsOf(id);
    if (bounds == null) return _missingResult(id, _elementGoneResult);

    final clickable = _clickable(id);
    final input = _input(id);
    final adjustable = _adjustable(id);
    final label = clickable?.label ?? input?.label ?? adjustable?.label;
    final offScreen = clickable?.isOffScreen ?? input?.isOffScreen ?? adjustable?.isOffScreen ?? false;
    await _bringOnScreen(id, offScreen, bounds.center);

    _control.start(VableAction(
      id: actionId ?? _control.localId(),
      kind: VableActionKind.pointAt,
      tool: 'pointAt',
      elementId: id,
      label: label,
      bounds: _boundsOf(id) ?? bounds,
      args: {'id': id},
    ));
    return 'Shown to the user. Tell them what to do with it.';
  }

  /// Whether a [VableNoOp] covers [position]. Fields inside one are private too.
  bool _isKeptFromAgentAt(Offset position) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      position,
      WidgetsBinding.instance.platformDispatcher.implicitView!.viewId,
    );
    return result.path.any((entry) {
      final target = entry.target;
      return target is RenderMetaData && target.metaData == vableNoOpMarker;
    });
  }

  /// Records the screen, to pass to [describeChangeSince] after an action.
  Future<VableScreenSnapshot?> captureScreen() async {
    if (_context == null || !_context!.mounted) return null;

    final screenState = await _scanner.scanScreen(
      _context!,
      routeName: _routeName,
      isPrivateAt: _isKeptFromAgentAt,
        requiresUserAt: _requiresUserAt,
    );
    if (screenState == null) return null;

    return _snapshotOf(screenState);
  }

  VableScreenSnapshot _snapshotOf(FlutterScreenState screenState) {
    return VableScreenSnapshot._(
      {
        ...screenState.elements.map((element) => element.text?.trim() ?? ''),
        // These carry a toggle's state, which is all that changes when it's tapped
        ..._scanner.lastClickableElements.map((element) => element.label),
      }..remove(''),
      [
        screenState.routeName,
        ...screenState.elements.map(
          (element) => '${element.id}|${element.text}|${element.isChecked}|${element.isEnabled}|${element.bounds}',
        ),
      ].join(','),
    );
  }

  /// Waits for the screen to settle, sends it to the agent, and describes what
  /// changed. "Clicked" only means the tap happened, so this is how the agent
  /// tells whether it worked.
  Future<String> describeChangeSince(VableScreenSnapshot? before) async {
    if (before == null) return '';

    final after = await _waitForScreenToSettle();
    await _performScan();
    if (after == null) return '';

    final newTexts = after.texts
        .difference(before.texts)
        .take(_maxNewTexts)
        .map((text) => text.length > _maxTextLength ? text.substring(0, _maxTextLength) : text)
        .map((text) => '"$text"');

    if (newTexts.isNotEmpty) return 'New on the screen: ${newTexts.join(', ')}.';
    if (after.signature != before.signature) {
      return 'The screen updated but shows no new text, so this is not confirmed.';
    }
    // An action can change app state that never reaches the screen, so no change
    // isn't proof that it failed.
    return 'Nothing changed on the screen, so this is not confirmed.';
  }

  Future<VableScreenSnapshot?> _waitForScreenToSettle() async {
    var waited = Duration.zero;
    var latest = await captureScreen();

    while (waited < _maxSettleTime) {
      await Future.delayed(_settleInterval);
      waited += _settleInterval;
      final next = await captureScreen();
      final isSettled = next?.signature == latest?.signature;
      latest = next;
      if (isSettled && waited >= _minSettleTime) break;
    }
    return latest;
  }

  /// Type [text] into the input element identified by [id].
  ///
  /// Throws [ArgumentError] if no input element with [id] exists in the last scan.
  Future<void> inputTextElement(String id, String text) async {
    final element = _input(id);
    if (element == null) {
      throw ArgumentError('[VableFlutter] No input element with id "$id" in the last scan.');
    }
    VableLogger.debug('[VableFlutter] Inputting text into: $element');
    await _typeInto(element.id, text);
  }

  /// Tap the element with the given [id].
  ///
  /// Throws [ArgumentError] if no element with [id] exists in the last scan.
  void triggerElement(String id) {
    final element = _clickable(id);
    if (element == null) {
      throw ArgumentError('[VableFlutter] No clickable element with id "$id" in the last scan.');
    }
    VableLogger.debug('[VableFlutter] Triggering: $element');
    _scanner.tap(element.id);
  }

  /// Send Flutter screen context to native Android
  Future<void> _sendScreenContextToNative(FlutterScreenState screenState) async {
    try {
      final jsonData = screenState.toJson();

      await _channel.invokeMethod('updateFlutterScreenContext', {
        'screenContext': jsonData,
      });

      VableLogger.debug('[VableFlutter] Sent ${screenState.elements.length} elements to native');
    } catch (e) {
      VableLogger.error('[VableFlutter] Error sending screen context to native: $e');
    }
  }

  /// Sends clickable and input elements to the native side as a [VableContextUpdate]
  /// containing a `clickElement` intent and (when inputs are present) a `fillFields` intent.
  Future<void> _sendIntentContextToNative(
    List<ClickableElement> clickables,
    List<InputElement> inputs,
  ) async {
    VableLogger.debug('[VableFlutter] _sendIntentContextToNative. ${clickables.length} clickables. ${inputs.length} inputs');
    try {
      await _channel.invokeMethod('updateIntents', {
        'contextUpdate': _withScreenTools(clickables, inputs).toJson(),
      });

      VableLogger.debug(
        '[VableFlutter] Sent intent context: ${clickables.length} clickable(s), '
        '${inputs.length} input(s), ${_routes.length} route(s) to native',
      );
    } catch (e) {
      VableLogger.error('[VableFlutter] Error sending intent context to native: $e');
    }
  }

  VableContextUpdate _withScreenTools(
    List<ClickableElement> clickables,
    List<InputElement> inputs,
  ) {
    return VableContextUpdate(
      intents: [
        ..._hostContext.intents,
        VableIntent(
          name: 'clickElement',
          description:
              'Tap a visible interactive element on the current screen. '
              'Provide the element\'s "id" to trigger the corresponding tap. '
              'Use the available options to identify the correct element by its '
              'on-screen label before supplying its id. Visible Elements takes precedent to available routes since they can be used to follow the flow of the page more easily',
          parameters: {
            'id': IntentParameter(
              description:
                  'The scan ID of the element to tap. Each option lists the '
                  'human-readable label of an interactive element currently '
                  'visible on screen alongside its id value.',
              type: 'string',
              required: true,
              options: clickables
                  .map((e) => ToolParameterOption(label: e.label, value: e.id))
                  .toList(),
            ),
          },
        ),
        // The web widget's tool, by the same name. One field per call made a
        // form take a step, and a wait for the model, for every field.
        if (inputs.isNotEmpty)
          VableIntent(
            name: 'fillFields',
            description:
                'Type into visible input fields on the current screen. Include '
                'every field you can fill in one call, so a whole form takes one step.',
            parameters: {
              'fields': IntentParameter(
                description:
                    'The fields to fill, as a list of { "id": the field\'s scan ID, '
                    '"text": the text to type }. Each option lists the label or '
                    'placeholder of a field alongside its id value.',
                type: 'array',
                required: true,
                options: inputs
                    .map((e) => ToolParameterOption(label: e.label, value: e.id))
                    .toList(),
              ),
            },
          ),
        if (_navigatorWithHistory() != null)
          VableIntent(
            name: 'goBack',
            description:
                'Go back to the previous screen, or close the dialog or sheet '
                'that is open. Use this when there is no back button to tap.',
          ),
        if (_lastAdjustableElements.isNotEmpty)
          VableIntent(
            name: 'adjustSlider',
            description:
                'Move a slider or stepper on the current screen up or down. Give '
                'a "target" to move it until it reads that number, or "steps" '
                'to move it that many notches.',
            parameters: {
              'id': IntentParameter(
                description:
                    'The scan ID of the slider. Each option lists its label and '
                    'current value alongside its id value.',
                type: 'string',
                required: true,
                options: _lastAdjustableElements
                    .map((e) => ToolParameterOption(label: e.label, value: e.id))
                    .toList(),
              ),
              'direction': IntentParameter(
                description: 'Which way to move it.',
                type: 'string',
                required: true,
                options: [
                  ToolParameterOption(label: 'Up', value: 'up'),
                  ToolParameterOption(label: 'Down', value: 'down'),
                ],
              ),
              'target': IntentParameter(
                description:
                    'The number it should read when done, in the units its value '
                    'shows: for "40%", a percentage. It moves whichever way it needs to.',
                type: 'number',
                required: false,
                options: [],
              ),
              'steps': IntentParameter(
                description: 'How many notches to move it when there is no target. Defaults to 1.',
                type: 'number',
                required: false,
                options: [],
              ),
            },
          ),
        if (_control.headless &&
            (clickables.isNotEmpty || inputs.isNotEmpty || _lastAdjustableElements.isNotEmpty))
          VableIntent(
            name: 'pointAt',
            description:
                'Show the user a control on the current screen by highlighting '
                'it, without touching it. Use it for things the user must do '
                'themselves, then tell them what to do.',
            parameters: {
              'id': IntentParameter(
                description: 'The scan ID of the control to show.',
                type: 'string',
                required: true,
                options: [...clickables, ..._lastAdjustableElements]
                    .map((e) => ToolParameterOption(label: e.label, value: e.id))
                    .followedBy(inputs.map((e) => ToolParameterOption(label: e.label, value: e.id)))
                    .toList(),
              ),
            },
          ),
        if (_scanner.canScroll)
          VableIntent(
            name: 'scrollScreen',
            description:
                'Scroll the main list on the current screen to see more of it. '
                'Long lists only show part of what they hold, so scroll before '
                'saying that something is not there.',
            parameters: {
              'direction': IntentParameter(
                description: 'Which way to scroll.',
                type: 'string',
                required: true,
                options: [
                  ToolParameterOption(label: 'Down', value: 'down'),
                  ToolParameterOption(label: 'Up', value: 'up'),
                ],
              ),
            },
          ),
      ],
      intentStates: _hostContext.intentStates,
      intentPrompts: _hostContext.intentPrompts,
      routes: _routes.isEmpty ? _hostContext.routes : _routes,
    );
  }

  /// Manually trigger a screen scan
  Future<FlutterScreenState?> scanNow(BuildContext context) async {
    return await _scanner.scanScreen(
      context,
      routeName: _routeName,
      isPrivateAt: _isKeptFromAgentAt,
        requiresUserAt: _requiresUserAt,
    );
  }

  /// Check if scanning is active
  bool get isScanning => _isScanning;

  /// Get current scan interval
  Duration get scanInterval => _scanInterval;

  /// Update scan interval (will take effect on next scan)
  void updateScanInterval(Duration interval) {
    _scanInterval = interval;

    if (_isScanning && _context != null) {
      // Restart scanning with new interval
      final context = _context!;
      stopScanning();
      startScanning(context: context, scanInterval: interval);
    }
  }
}
