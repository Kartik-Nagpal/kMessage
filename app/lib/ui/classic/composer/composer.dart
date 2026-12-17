// The message box: text, drafts, typing indicators, paste and drop, voice recording, Send and Send Later.
part of '../conversation_view.dart';

/// Things dropped on a chat: file paths, or the URL of a picture dragged
/// out of a web page (fetched, then attached).
void dropAttachments(Scope s, String convId, List<String> dropped) {
  final files = <String>[];
  for (final d in dropped) {
    final uri = Uri.tryParse(d);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      s.addAttachmentUrl(convId, uri);
    } else if (d.isNotEmpty) {
      files.add(d);
    }
  }
  if (files.isNotEmpty) s.addAttachmentFiles(convId, files);
}

class _Composer extends StatefulWidget {
  const _Composer({required this.convId, required this.rcs, required this.readOnly});
  final String convId;
  final bool rcs;
  final bool readOnly;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _ctrl = TextEditingController();
  final _capitalizer = SentenceCapitalizer();
  final _focus = FocusNode();
  Timer? _typingTimer;
  Timer? _draftTimer;
  bool _typingSent = false;
  Scope? _state; // kept for dispose, where the tree can't be searched
  ComposerStore? _store;

  void _onStore() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_state != null) return;
    final s = _state = Scope.read(context);
    // Attachments and the reply target live in the chat's composer store.
    _store = s.composer(widget.convId)..addListener(_onStore);
    // The chat's unsent text comes back. Set before listening, so restoring
    // it doesn't tell the other side we are typing.
    final draft = s.draftText(widget.convId);
    if (draft.isNotEmpty) {
      _ctrl.text = draft;
      _ctrl.selection = TextSelection.collapsed(offset: draft.length);
    }
    _ctrl.addListener(_onChanged);
  }

  // --- Voice message -------------------------------------------------------
  // The microphone button (RCS chats, empty composer) records in two ways:
  // a tap starts a recording that Stop puts in the attachment tray; holding
  // it records while held and sends on release (slide away to cancel).
  // Recording starts on the press either way, so nothing said is lost; how
  // long the press lasts decides which it was.
  static const _holdAfter = Duration(milliseconds: 500);
  static const _cancelDistance = 80.0;

  _Rec _rec = _Rec.idle;
  String? _recPath;
  DateTime? _recStart;
  Duration _recElapsed = Duration.zero;
  double _recLevel = 0;
  Timer? _recTimer;
  StreamSubscription<double>? _recLevelSub;
  bool _micDown = false;
  bool _pressStartedRec = false;
  Offset _micOrigin = Offset.zero;
  DateTime _micDownAt = DateTime(0);
  bool _cancelArmed = false;

  bool get _recording => _rec != _Rec.idle;

  /// The press has lasted long enough to be a hold.
  bool get _holding => _micDown && _pressStartedRec && clock.now().difference(_micDownAt) >= _holdAfter;

  void _micPointerDown(PointerDownEvent e) {
    if (e.kind == PointerDeviceKind.mouse && e.buttons != kPrimaryButton) return;
    _micDown = true;
    _micOrigin = e.position;
    _micDownAt = clock.now();
    _cancelArmed = false;
    _pressStartedRec = _rec == _Rec.idle;
    if (_pressStartedRec) _beginRecording();
  }

  bool _awayFromMic(Offset at) => (at - _micOrigin).distance > _cancelDistance;

  void _micPointerMove(PointerMoveEvent e) {
    // Followed from the start of the press, so a finger that slid away
    // before the press became a hold is already away when it does.
    if (!_micDown || !_pressStartedRec) return;
    final armed = _awayFromMic(e.position);
    if (armed == _cancelArmed) return;
    if (_holding && _rec == _Rec.recording) armed ? Haptics.arm() : Haptics.tick();
    setState(() => _cancelArmed = armed);
  }

  void _micPointerUp(PointerUpEvent e) {
    if (!_micDown) return;
    final held = _holding;
    _micDown = false;
    if (_rec != _Rec.recording) return; // still starting: it carries on as a tap
    if (!_pressStartedRec) {
      _finishRecording(send: false); // Stop: into the tray
    } else if (held) {
      // Where the finger is lifted decides, not the last move seen.
      _awayFromMic(e.position) ? _cancelRecording() : _finishRecording(send: true);
    } else {
      setState(() => _cancelArmed = false); // a tap: keeps recording, now with Cancel and Stop
    }
  }

  /// The system took the gesture (a call, the notification shade): never a
  /// send. A hold is dropped; a tap recording carries on with Cancel and Stop.
  void _micPointerCancel(PointerCancelEvent e) {
    if (!_micDown) return;
    final held = _holding;
    _micDown = false;
    if (_rec == _Rec.recording && held) {
      _cancelRecording();
    } else {
      setState(() => _cancelArmed = false);
    }
  }

  Future<void> _beginRecording() async {
    final s = _state!;
    setState(() => _rec = _Rec.starting);
    String? path;
    try {
      final why = await s.recorder.unavailable();
      if (!mounted) return;
      if (why != null) {
        s.showError(why);
        setState(() => _rec = _Rec.idle);
        return;
      }
      path = await s.newVoicePath(widget.convId);
      if (path == null) {
        if (mounted) setState(() => _rec = _Rec.idle);
        return;
      }
      await s.recorder.start(path);
    } on Object catch (e) {
      debugPrint('recording failed to start: $e');
      if (path != null) s.discardVoice(widget.convId, path);
      if (!mounted) return;
      s.showError('Couldn’t start recording.');
      setState(() => _rec = _Rec.idle);
      return;
    }
    if (!mounted) {
      await s.recorder.cancel();
      s.discardVoice(widget.convId, path);
      return;
    }
    Haptics.arm();
    _recPath = path;
    _recStart = clock.now();
    _recLevelSub = s.recorder.level.listen((v) {
      if (mounted) setState(() => _recLevel = v);
    }, onError: (Object _) {});
    _recTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      final elapsed = clock.now().difference(_recStart!);
      if (elapsed >= App.maxVoiceMessage) {
        // As long as a voice message gets: it waits in the tray.
        _micDown = false;
        _finishRecording(send: false);
      } else {
        setState(() => _recElapsed = elapsed);
      }
    });
    setState(() {
      _rec = _Rec.recording;
      _recElapsed = Duration.zero;
      _recLevel = 0;
    });
  }

  String? _endRecording() {
    _recTimer?.cancel();
    _recLevelSub?.cancel();
    final path = _recPath;
    _recPath = null;
    _micDown = false;
    _cancelArmed = false;
    if (mounted) setState(() => _rec = _Rec.idle);
    return path;
  }

  Future<void> _finishRecording({required bool send}) async {
    if (_rec != _Rec.recording) return;
    final s = _state!;
    final path = _endRecording();
    if (path == null) return;
    var ok = false;
    try {
      ok = await s.recorder.stop();
    } on Object catch (e) {
      debugPrint('recording failed to stop: $e');
    }
    if (!ok) {
      s.discardVoice(widget.convId, path);
      s.showError('Nothing was recorded.');
    } else if (send) {
      unawaited(s.sendFile(widget.convId, path));
    } else {
      s.addAttachmentFiles(widget.convId, [path]);
    }
    if (mounted) _focus.requestFocus();
  }

  Future<void> _cancelRecording() async {
    if (_rec != _Rec.recording) return;
    final s = _state!;
    final path = _endRecording();
    try {
      await s.recorder.cancel();
    } on Object catch (e) {
      debugPrint('recording failed to cancel: $e');
    }
    if (path != null) s.discardVoice(widget.convId, path);
    if (mounted) _focus.requestFocus();
  }

  void _saveDraft() {
    _draftTimer?.cancel();
    _state?.setDraftText(widget.convId, _ctrl.text);
  }

  void _onChanged() {
    setState(() {}); // toggles send button
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 500), _saveDraft);
    if (!widget.rcs) return; // typing indicators are RCS-only
    if (_ctrl.text.isEmpty) {
      _stopTyping();
      return;
    }
    if (!_typingSent) {
      _typingSent = true;
      Scope.read(context).setTyping(widget.convId, true);
    }
    _typingTimer?.cancel();
    _typingTimer = Timer(const Duration(seconds: 4), _stopTyping);
  }

  void _stopTyping() {
    _typingTimer?.cancel();
    if (_typingSent) {
      _typingSent = false;
      Scope.read(context).setTyping(widget.convId, false);
    }
  }

  void _send() {
    final s = Scope.read(context);
    final text = _ctrl.text;
    if (text.trim().isEmpty && s.attachments(widget.convId).isEmpty) return;
    _ctrl.clear();
    _capitalizer.reset();
    _stopTyping();
    s.sendDraft(widget.convId, text);
  }

  void _sendLaterMenu(Offset at) {
    showContextMenu(context, position: at, items: [
      MenuItem('Send Later…', CupertinoIcons.clock, _sendLater),
    ]);
  }

  Future<void> _sendLater() async {
    final s = Scope.read(context);
    final at = await pickSendTime(context);
    if (at == null || !mounted) return;
    // The attachments in the tray go with it.
    s.scheduleDraft(widget.convId, _ctrl.text, at);
    _ctrl.clear();
    _capitalizer.reset();
    _stopTyping();
  }

  /// Paste: copied files or a copied picture join the attachment tray;
  /// anything else pastes as text. Files come first (a file manager also
  /// puts their paths on the clipboard as text), then text (apps that copy
  /// text often add a picture of it), then a picture.
  Future<void> _paste() async {
    final s = Scope.read(context);
    final files = [
      for (final f in await ClipboardContent.files())
        if (File(f).existsSync()) f
    ];
    if (files.isNotEmpty) {
      s.addAttachmentFiles(widget.convId, files);
      return;
    }
    final text = await ClipboardContent.text();
    if (text.isNotEmpty) {
      final v = _ctrl.value;
      final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
      _ctrl.value = TextEditingValue(
        text: sel.textBefore(v.text) + text + sel.textAfter(v.text),
        selection: TextSelection.collapsed(offset: sel.start + text.length),
      );
      return;
    }
    final image = await ClipboardContent.image();
    if (image != null && image.isNotEmpty) await s.addAttachmentBytes(widget.convId, image);
  }

  Future<void> _attach() async {
    final s = Scope.read(context);
    // Picked files wait in the tray above the text box until Send.
    final files = await openFiles(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Images & video', extensions: ['jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'mp4', 'mov']),
        XTypeGroup(label: 'All files'),
      ],
    );
    if (files.isEmpty) return;
    s.addAttachmentFiles(widget.convId, files.map((f) => f.path));
    _focus.requestFocus();
  }

  @override
  void dispose() {
    _typingTimer?.cancel();
    _saveDraft();
    _store?.removeListener(_onStore);
    if (_recPath case final path?) {
      // Left the chat mid-recording: it is dropped.
      _recTimer?.cancel();
      _recLevelSub?.cancel();
      final s = _state!;
      s.recorder.cancel().whenComplete(() => s.discardVoice(widget.convId, path)).ignore();
    }
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    final prefill = s.takeComposerPrefill(widget.convId);
    if (prefill != null) {
      // The whole draft as it is now: whoever put text into this chat (a
      // share, a forward, Edit on a scheduled message) added it after what
      // was already typed, which was saved first. So it replaces the box's
      // text; adding it to the box would show the old text twice.
      _ctrl.text = prefill;
      _ctrl.selection = TextSelection.collapsed(offset: prefill.length);
    }
    final reply = s.replyTo(widget.convId);
    final accent = widget.rcs ? KColors.rcsBlue : KColors.smsGreen;
    final attached = s.attachments(widget.convId);
    final canSend = (_ctrl.text.trim().isNotEmpty || attached.isNotEmpty) && !widget.readOnly;
    // Send Later takes what Send would: the text and the attachments.
    final canSchedule = canSend;
    // Nothing to send yet: the button records a voice message instead.
    final showMic = _recording ||
        (widget.rcs && !widget.readOnly && _ctrl.text.trim().isEmpty && attached.isEmpty);
    final holding = _holding && _rec == _Rec.recording;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (reply != null)
            Container(
              margin: const EdgeInsets.only(bottom: 6, left: 40),
              padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
              decoration: BoxDecoration(
                color: KColors.incomingBubble.resolveFrom(context),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(CupertinoIcons.reply, size: 14, color: KColors.secondaryText.resolveFrom(context)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(reply.text.isNotEmpty ? reply.text : 'Attachment',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: KText.secondary(context)),
                  ),
                  GestureDetector(
                    onTap: () => s.setReplyTo(widget.convId, null),
                    child: Icon(CupertinoIcons.xmark_circle_fill,
                        size: 18, color: KColors.secondaryText.resolveFrom(context)),
                  ),
                ],
              ),
            ),
          if (attached.isNotEmpty)
            _AttachmentTray(paths: attached, onRemove: (path) => s.removeAttachment(widget.convId, path)),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              GestureDetector(
                key: ValueKey(_recording ? 'record-cancel' : 'attach-button'),
                onTap: _recording ? _cancelRecording : (widget.readOnly ? null : _attach),
                child: Container(
                  width: 32,
                  height: 32,
                  margin: const EdgeInsets.only(right: 8),
                  decoration: BoxDecoration(color: KColors.incomingBubble.resolveFrom(context), shape: BoxShape.circle),
                  child: Icon(_recording ? CupertinoIcons.xmark : CupertinoIcons.plus,
                      size: 18, color: KColors.secondaryText.resolveFrom(context)),
                ),
              ),
              if (_recording)
                Expanded(
                  child: _RecordingBar(
                    elapsed: _recElapsed,
                    level: _recLevel,
                    hint: _rec == _Rec.starting
                        ? 'Starting…'
                        : !holding
                            ? ''
                            : (_cancelArmed ? 'Release to cancel' : 'Release to send · slide away to cancel'),
                  ),
                )
              else
              Expanded(
                child: Focus(
                  onKeyEvent: (node, event) {
                    if (event is! KeyDownEvent) return KeyEventResult.ignored;
                    // Enter sends (Shift+Enter newline), or Ctrl+Enter sends when
                    // "Enter sends" is off. Esc cancels a reply.
                    final isEnter = event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter;
                    final kb = HardwareKeyboard.instance;
                    if (isEnter &&
                        (s.settings.enterToSend ? !kb.isShiftPressed : kb.isControlPressed)) {
                      _send();
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.keyV &&
                        (kb.isControlPressed || kb.isMetaPressed) &&
                        !kb.isAltPressed &&
                        !widget.readOnly) {
                      _paste();
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.escape && reply != null) {
                      s.setReplyTo(widget.convId, null);
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: CupertinoTextField(
                    controller: _ctrl,
                    focusNode: _focus,
                    textCapitalization: composerCapitalization(s.settings.autoCapitalize),
                    inputFormatters: composerFormatters(s.settings.autoCapitalize, _capitalizer),
                    enabled: !widget.readOnly,
                    // Pictures, GIFs and stickers from the Android keyboard.
                    contentInsertionConfiguration: ContentInsertionConfiguration(
                      allowedMimeTypes: const ['image/png', 'image/gif', 'image/jpeg', 'image/webp'],
                      onContentInserted: (c) {
                        final data = c.data;
                        if (data == null || data.isEmpty) return;
                        final last = Uri.tryParse(c.uri)?.pathSegments.lastOrNull ?? '';
                        s.addAttachmentBytes(widget.convId, data,
                            mime: c.mimeType, name: last.contains('.') ? last : '');
                      },
                    ),
                    // The toolbar's Paste also takes pictures. Android only
                    // offers Paste when the clipboard has text, so add it.
                    contextMenuBuilder: (context, editable) {
                      final items = editable.contextMenuButtonItems.toList();
                      void paste() {
                        editable.hideToolbar();
                        _paste();
                      }

                      final i = items.indexWhere((b) => b.type == ContextMenuButtonType.paste);
                      if (i >= 0) {
                        items[i] = items[i].copyWith(onPressed: paste);
                      } else if (Platform.isAndroid && !widget.readOnly) {
                        items.insert(0, ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: paste));
                      }
                      return CupertinoAdaptiveTextSelectionToolbar.buttonItems(
                          anchors: editable.contextMenuAnchors, buttonItems: items);
                    },
                    minLines: 1,
                    maxLines: 6,
                    placeholder: widget.readOnly
                        ? 'Can’t reply to this conversation'
                        : (widget.rcs ? 'RCS Message' : 'Text Message'),
                    // Text starts where the 18px corner radius ends (14px sat a
                    // hair too far left).
                    padding: const EdgeInsets.fromLTRB(16, 8, 14, 8),
                    style: KText.body(context),
                    decoration: BoxDecoration(
                      color: KColors.composerFill.resolveFrom(context),
                      border: Border.all(color: KColors.separator.resolveFrom(context)),
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (showMic)
                // A Listener, not a tap recognizer: the press, its length and
                // where it is let go all matter. It stays in place while
                // recording, so the press that started it is followed through.
                Listener(
                  key: const ValueKey('mic-button'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: _micPointerDown,
                  onPointerMove: _micPointerMove,
                  onPointerUp: _micPointerUp,
                  onPointerCancel: _micPointerCancel,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    width: 32,
                    height: 32,
                    transform: Matrix4.diagonal3Values(holding ? 1.25 : 1, holding ? 1.25 : 1, 1),
                    transformAlignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: !_recording
                          ? KColors.incomingBubble.resolveFrom(context)
                          : (_cancelArmed ? KColors.secondaryText.resolveFrom(context) : const Color(0xFFFF453A)),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      // Recording from a tap: this is Stop.
                      _rec == _Rec.recording && !_micDown ? CupertinoIcons.stop_fill : CupertinoIcons.mic_fill,
                      size: _rec == _Rec.recording && !_micDown ? 14 : 18,
                      color: _recording ? const Color(0xFFFFFFFF) : KColors.secondaryText.resolveFrom(context),
                    ),
                  ),
                )
              else
              GestureDetector(
                key: const ValueKey('send-button'),
                onTap: canSend ? _send : null,
                // Right-click / long-press: Send Later…
                onSecondaryTapUp: canSchedule ? (d) => _sendLaterMenu(d.globalPosition) : null,
                onLongPressStart: canSchedule ? (d) => _sendLaterMenu(d.globalPosition) : null,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 120),
                  opacity: canSend ? 1 : 0.35,
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                    child: const Icon(CupertinoIcons.arrow_up, color: Color(0xFFFFFFFF), size: 20),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
