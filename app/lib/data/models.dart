// Mirrors core/model.go. JSON is stored verbatim in the local cache so new
// Go-side fields don't require a DB migration.

import 'dart:math';

DateTime _ts(Object? v) =>
    v is String ? DateTime.parse(v).toLocal() : DateTime.fromMillisecondsSinceEpoch(0);

class Participant {
  Participant(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String? ?? '';
  String get name => json['name'] as String? ?? '';
  String get fullName => json['fullName'] as String? ?? name;
  String get number => json['number'] as String? ?? '';
  bool get isMe => json['isMe'] as bool? ?? false;
  bool get isVisible => json['isVisible'] as bool? ?? true;
}

class Conversation {
  Conversation(this.json)
      : participants = [
          for (final p in (json['participants'] as List? ?? const []))
            Participant(p as Map<String, dynamic>)
        ];
  final Map<String, dynamic> json;
  final List<Participant> participants;

  String get id => json['id'] as String;
  String get name => json['name'] as String? ?? '';
  bool get isGroup => json['isGroup'] as bool? ?? false;
  bool get isRcs => json['isRcs'] as bool? ?? false;
  bool get unread => json['unread'] as bool? ?? false;
  bool get pinned => json['pinned'] as bool? ?? false;
  bool get archived => json['archived'] as bool? ?? false;
  bool get deleted => json['deleted'] as bool? ?? false;
  bool get blocked => json['blocked'] as bool? ?? false;
  bool get readOnly => json['readOnly'] as bool? ?? false;
  String get groupAvatarUrl => json['groupAvatarUrl'] as String? ?? '';
  String get avatarColor => json['avatarColor'] as String? ?? '';

  /// Key for the photo shown for this chat: the group picture, or the other
  /// person's contact photo in a 1:1 chat (empty = initials only).
  String get photoKey {
    if (isGroup) return groupAvatarUrl.isNotEmpty ? 'g:$id' : '';
    for (final p in participants) {
      if (!p.isMe && p.isVisible && p.id.isNotEmpty) return p.id;
    }
    return '';
  }
  late final DateTime lastMessageAt = _ts(json['lastMessageAt']);
  String get lastMessageId => json['lastMessageId'] as String? ?? '';
  String get preview => json['preview'] as String? ?? '';
  bool get previewFromMe => json['previewFromMe'] as bool? ?? false;

  String participantName(String participantId) {
    for (final p in participants) {
      if (p.id == participantId) return p.fullName.isNotEmpty ? p.fullName : p.number;
    }
    return '';
  }
}

class Media {
  Media(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String? ?? '';
  String get name => json['name'] as String? ?? '';
  String get mimeType => json['mimeType'] as String? ?? '';
  int get size => json['size'] as int? ?? 0;
  int get width => json['width'] as int? ?? 0;
  int get height => json['height'] as int? ?? 0;
  bool get isImage => mimeType.startsWith('image/');
  bool get isVideo => mimeType.startsWith('video/');
  bool get isAudio => mimeType.startsWith('audio/');
  String get actionMessageId => json['actionMessageId'] as String? ?? '';

  /// The phone often sends only a thumbnail (or nothing) for older pictures;
  /// the full file needs a `requestFullMedia` round trip.
  bool get hasFull => localPath.isNotEmpty || (id.isNotEmpty && (json['key'] as String? ?? '').isNotEmpty);

  /// A file on this device: an attachment still being sent.
  String get localPath => json['localPath'] as String? ?? '';

  /// An attachment being sent from [path], shown until the phone echoes it.
  factory Media.local(String id, String path) {
    final name = path.split(RegExp(r'[/\\]')).last;
    return Media({'id': id, 'localPath': path, 'name': name, 'mimeType': mimeForName(name)});
  }

  /// The preview thumbnail as its own downloadable media, if the phone sent one.
  Media? get thumbnail {
    final tid = json['thumbnailId'] as String? ?? '';
    final tkey = json['thumbnailKey'] as String? ?? '';
    if (tid.isEmpty || tkey.isEmpty) return null;
    return Media({'id': tid, 'key': tkey, 'mimeType': 'image/jpeg'});
  }
}

class Reaction {
  Reaction(this.emoji, this.participantIds);
  final String emoji;
  final List<String> participantIds;
}

/// A random UUID (v4), the format Google Messages uses for the temporary ID
/// that ties a sent message to the phone's echo of it.
String newTmpId() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

class Message {
  Message(this.json);
  final Map<String, dynamic> json;

  /// Optimistic local message shown until the phone echoes the real one.
  factory Message.pending({
    required String tmpId,
    required String convId,
    required String text,
    List<Media> media = const [],
    String replyToId = '',
  }) => Message({
    if (media.isNotEmpty) 'media': [for (final m in media) m.json],
    if (replyToId.isNotEmpty) 'replyToId': replyToId,
    'id': tmpId,
    'tmpId': tmpId,
    'conversationId': convId,
    'fromMe': true,
    'timestamp': DateTime.now().toUtc().toIso8601String(),
    'text': text,
    'status': 'sending',
    'transport': 'pending',
  });

  String get id => json['id'] as String;
  String get conversationId => json['conversationId'] as String? ?? '';
  String get senderId => json['senderId'] as String? ?? '';
  String get senderName => json['senderName'] as String? ?? '';
  bool get fromMe => json['fromMe'] as bool? ?? false;
  late final DateTime timestamp = _ts(json['timestamp']); // parsed once (sorting 70k messages)
  String get text => json['text'] as String? ?? '';
  String get tmpId => json['tmpId'] as String? ?? '';
  String get replyToId => json['replyToId'] as String? ?? '';
  String get status => json['status'] as String? ?? 'other';
  String get transport => json['transport'] as String? ?? 'unknown';
  bool get isPending => status == 'sending';

  /// A bubble made here that the phone hasn't echoed yet (still sending, or
  /// failed). A real message can also be `sending`; this can't be one.
  bool get isLocal => transport == 'pending';
  bool get isTombstone => status == 'tombstone';
  bool get isDeleted => status == 'deleted';
  bool get isSms => transport == 'sms' || transport == 'mms';
  /// The phone's echo of a message sent from here, pointing at the files it
  /// was sent from: while the message is still going out the echo has no
  /// downloadable file yet, and the one on this device plays and shows at once.
  static Message keepLocalFiles(Message echo, Message local) {
    final parts = echo.json['media'] as List?;
    final sent = local.media;
    if (parts == null || parts.length != sent.length) return echo;
    if (!sent.any((x) => x.localPath.isNotEmpty)) return echo;
    return Message({
      ...echo.json,
      'media': [
        for (final (i, part) in parts.cast<Map<String, dynamic>>().indexed)
          sent[i].localPath.isEmpty ? part : {...part, 'localPath': sent[i].localPath}
      ],
    });
  }

  /// [newer] with any media part that lost its full ID (a later update or a
  /// re-fetched history page) filled back in from [older].
  static Message keepMedia(Message newer, Message? older) {
    if (older == null) return newer;
    final parts = newer.json['media'] as List?;
    final oldParts = older.json['media'] as List?;
    if (parts == null || oldParts == null) return newer;
    final known = <String, Map<String, dynamic>>{
      for (final o in oldParts.cast<Map<String, dynamic>>())
        if (Media(o).hasFull && Media(o).actionMessageId.isNotEmpty) Media(o).actionMessageId: o
    };
    if (known.isEmpty) return newer;
    var changed = false;
    final merged = [
      for (final n in parts.cast<Map<String, dynamic>>())
        if (!Media(n).hasFull && known.containsKey(Media(n).actionMessageId))
          (() {
            changed = true;
            return known[Media(n).actionMessageId]!;
          })()
        else
          n
    ];
    return changed ? Message({...newer.json, 'media': merged}) : newer;
  }

  List<Media> get media => [
        for (final m in (json['media'] as List? ?? const [])) Media(m as Map<String, dynamic>)
      ];

  /// How a message with no text is summarized (chat list, notifications).
  String get mediaLabel {
    final m = media;
    if (m.isEmpty) return '';
    if (m.every((x) => x.isImage)) return m.length == 1 ? 'Photo' : '${m.length} Photos';
    if (m.every((x) => x.isVideo)) return m.length == 1 ? 'Video' : '${m.length} Videos';
    if (m.every((x) => x.isAudio)) return m.length == 1 ? 'Audio message' : '${m.length} Audio messages';
    return 'Attachment';
  }

  List<Reaction> get reactions => [
        for (final r in (json['reactions'] as List? ?? const []))
          Reaction(
            (r as Map<String, dynamic>)['emoji'] as String? ?? '',
            [for (final id in (r['participantIds'] as List? ?? const [])) id as String],
          )
      ];
}

/// Someone you can start a conversation with: a phone contact, or a
/// participant from an existing chat (the phone only lists ~50 contacts).
class Contact {
  Contact({required this.name, required this.number, this.participantId = '', this.color = ''});
  Contact.fromJson(Map<String, dynamic> j)
      : name = j['name'] as String? ?? '',
        number = j['number'] as String? ?? '',
        participantId = j['participantId'] as String? ?? '',
        color = j['color'] as String? ?? '';
  final String name;
  final String number;
  final String participantId;
  final String color;

  Map<String, dynamic> toJson() => {'name': name, 'number': number, 'participantId': participantId, 'color': color};

  /// Digits only (keeps a leading +), for matching and de-duplication.
  static String normalize(String number) {
    final digits = number.replaceAll(RegExp(r'[^0-9]'), '');
    // Compare on the last 10 digits so +1 (555) 123-4567 == 5551234567.
    return digits.length > 10 ? digits.substring(digits.length - 10) : digits;
  }

  String get key => normalize(number);
}

/// A message kMessage will send later (only while it is running).
class ScheduledMessage {
  ScheduledMessage({required this.id, required this.convId, required this.text, required this.sendAt});
  final int id;
  final String convId;
  final String text;
  final DateTime sendAt;
}

/// A MIME type from a file name's extension (what the attachment tray and a
/// sending bubble need; the core works out the real one when it uploads).
/// A file extension for content that came without a name (pasted, dropped
/// from a browser, inserted by the keyboard).
String extensionForMime(String mime) => switch (mime.split(';').first.trim().toLowerCase()) {
      'image/jpeg' || 'image/jpg' => 'jpg',
      'image/png' => 'png',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      'image/heic' => 'heic',
      'image/bmp' => 'bmp',
      'video/mp4' => 'mp4',
      'video/quicktime' => 'mov',
      'video/webm' => 'webm',
      'video/3gpp' => '3gp',
      'application/pdf' => 'pdf',
      'audio/mpeg' || 'audio/mp3' || 'audio/mpg' => 'mp3',
      'audio/mp4' || 'audio/m4a' || 'audio/x-m4a' || 'audio/mp4-latm' => 'm4a',
      'audio/aac' => 'aac',
      'audio/ogg' || 'audio/opus' => 'ogg',
      'audio/amr' => 'amr',
      'audio/3gpp' => '3ga',
      'audio/wav' || 'audio/x-wav' => 'wav',
      'audio/flac' => 'flac',
      _ => 'bin',
    };

/// PNG, JPEG, GIF, WebP or BMP, from the first bytes ('' if none of them).
String sniffImageMime(List<int> b) {
  bool at(int i, List<int> sig) => b.length >= i + sig.length && [for (var k = 0; k < sig.length; k++) b[i + k]].join(',') == sig.join(',');
  if (at(0, [0x89, 0x50, 0x4E, 0x47])) return 'image/png';
  if (at(0, [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (at(0, [0x47, 0x49, 0x46, 0x38])) return 'image/gif';
  if (at(0, [0x52, 0x49, 0x46, 0x46]) && at(8, [0x57, 0x45, 0x42, 0x50])) return 'image/webp';
  if (at(0, [0x42, 0x4D])) return 'image/bmp';
  return '';
}

String mimeForName(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'heic' => 'image/heic',
    'bmp' => 'image/bmp',
    'mp4' || 'm4v' => 'video/mp4',
    'mov' => 'video/quicktime',
    '3gp' => 'video/3gpp',
    'webm' => 'video/webm',
    'mkv' => 'video/x-matroska',
    'pdf' => 'application/pdf',
    'mp3' => 'audio/mpeg',
    'm4a' => 'audio/mp4',
    'aac' => 'audio/aac',
    'ogg' || 'oga' || 'opus' => 'audio/ogg',
    'amr' => 'audio/amr',
    '3ga' => 'audio/3gpp',
    'wav' => 'audio/wav',
    'flac' => 'audio/flac',
    'vcf' => 'text/vcard',
    'txt' => 'text/plain',
    _ => 'application/octet-stream',
  };
}
