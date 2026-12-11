// What is selected and open. Nothing here knows how it is laid out: one
// pane or three, which way things slide, what a back gesture looks like.
// A UI variant turns this into its own navigation.
import 'package:flutter/foundation.dart';

import '../core_bridge/engine.dart';

/// Text and files handed over by another app (or a forwarded message),
/// waiting for the user to pick a chat.
class ShareDraft {
  const ShareDraft({this.paths = const [], this.text = '', this.title = 'Send to…', this.forwardMessageId = ''});
  final List<String> paths;
  final String text;
  final String title;

  /// Set when this is a message being forwarded (the engine copies its
  /// text and files into the chosen chat's draft).
  final String forwardMessageId;
  bool get isEmpty => paths.isEmpty && text.trim().isEmpty && forwardMessageId.isEmpty;
}

class NavStore extends ChangeNotifier {
  /// The open chat, if any.
  String? selectedId;

  /// Which list of chats is showing.
  Folder folder = Folder.inbox;
  bool get showArchived => folder == Folder.archive;

  /// The "new message" composer is open.
  bool composing = false;

  /// The open chat's details page (people, settings, photos, files, links)
  /// is showing.
  bool get detailsOpen => selectedId != null && _detailsId == selectedId && !composing;
  String? _detailsId;

  /// The window (or the app, on a phone) has the user's attention.
  bool focused = true;

  /// The message to scroll to and flash in the open chat (a search hit).
  String? highlightMessageId;

  ShareDraft? pendingShare;

  /// True when there is nothing to go back to (a back gesture leaves the app).
  bool get atRoot => !composing && selectedId == null && folder == Folder.inbox;

  void select(String convId, {String? highlight}) {
    selectedId = convId;
    composing = false;
    _detailsId = null;
    highlightMessageId = highlight;
    notifyListeners();
  }

  /// Bumped when a chat is opened from outside the window (a notification
  /// was clicked). A UI variant watches it to bring the chat to the front
  /// of whatever page it has open.
  int outsideOpens = 0;

  /// Opens a chat because of something outside the window.
  void openFromOutside(String convId) {
    outsideOpens++;
    select(convId);
  }

  void clearHighlight() {
    if (highlightMessageId == null) return;
    highlightMessageId = null;
    notifyListeners();
  }

  /// Closes the chat that is open (it was archived, deleted or blocked).
  void deselect(String convId) {
    if (selectedId != convId) return;
    selectedId = null;
    _detailsId = null;
    notifyListeners();
  }

  void setComposing(bool v) {
    if (composing == v) return;
    composing = v;
    if (v) _detailsId = null;
    notifyListeners();
  }

  void openDetails(String convId) {
    if (selectedId != convId) return;
    _detailsId = convId;
    notifyListeners();
  }

  void closeDetails() {
    if (_detailsId == null) return;
    _detailsId = null;
    notifyListeners();
  }

  void setFolder(Folder f) {
    if (folder == f) return;
    folder = f;
    notifyListeners();
  }

  void setShowArchived(bool v) => setFolder(v ? Folder.archive : Folder.inbox);

  void setPendingShare(ShareDraft? share) {
    pendingShare = (share == null || share.isEmpty) ? null : share;
    notifyListeners();
  }

  void setFocused(bool v) {
    if (focused == v) return;
    focused = v;
    notifyListeners();
  }

  /// One step back: the new-message composer, then details, then the
  /// open chat, then the folder. Returns false at the root.
  bool goBack() {
    if (composing) {
      composing = false;
    } else if (detailsOpen) {
      _detailsId = null;
    } else if (selectedId != null) {
      selectedId = null;
    } else if (folder != Folder.inbox) {
      folder = folder == Folder.spam ? Folder.archive : Folder.inbox;
    } else {
      return false;
    }
    notifyListeners();
    return true;
  }
}
