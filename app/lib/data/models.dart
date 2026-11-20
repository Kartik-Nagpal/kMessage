// Mirrors core/model.go. JSON is stored verbatim in the local cache so new
// Go-side fields don't require a DB migration.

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
  bool get readOnly => json['readOnly'] as bool? ?? false;
  DateTime get lastMessageAt => _ts(json['lastMessageAt']);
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
}

class Reaction {
  Reaction(this.emoji, this.participantIds);
  final String emoji;
  final List<String> participantIds;
}

class Message {
  Message(this.json);
  final Map<String, dynamic> json;

  /// Optimistic local message shown until the phone echoes the real one.
  factory Message.pending({required String tmpId, required String convId, required String text}) =>
      Message({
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
  DateTime get timestamp => _ts(json['timestamp']);
  String get text => json['text'] as String? ?? '';
  String get tmpId => json['tmpId'] as String? ?? '';
  String get replyToId => json['replyToId'] as String? ?? '';
  String get status => json['status'] as String? ?? 'other';
  String get transport => json['transport'] as String? ?? 'unknown';
  bool get isPending => status == 'sending';
  bool get isTombstone => status == 'tombstone';
  bool get isDeleted => status == 'deleted';
  bool get isSms => transport == 'sms' || transport == 'mms';
  List<Media> get media => [
        for (final m in (json['media'] as List? ?? const [])) Media(m as Map<String, dynamic>)
      ];
  List<Reaction> get reactions => [
        for (final r in (json['reactions'] as List? ?? const []))
          Reaction(
            (r as Map<String, dynamic>)['emoji'] as String? ?? '',
            [for (final id in (r['participantIds'] as List? ?? const [])) id as String],
          )
      ];
}
