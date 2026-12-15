// What the widgets ask of the engine's types, beyond their fields.
import '../core_bridge/engine.dart';

extension ChatX on Chat {
  /// The display name of a participant ('' if unknown).
  String participantName(String id) {
    for (final p in participants) {
      if (p.id == id) return p.fullName.isNotEmpty ? p.fullName : p.name;
    }
    return '';
  }

  /// The people shown as members: not me, not hidden.
  List<Participant> get members => [for (final p in participants) if (!p.isMe && !p.hidden) p];
}

extension MessageX on Message {
  bool get isFailed => status == MessageStatus.failed;
  bool get isDeleted => status == MessageStatus.deleted;
  bool get isTombstone => status == MessageStatus.tombstone;

  /// Still on its way: waiting here, or the phone says "sending".
  bool get isPending => status == MessageStatus.sending || status == MessageStatus.queued;
  bool get isScheduled => status == MessageStatus.scheduled || status == MessageStatus.held;
  bool get isSms => transport == Transport.sms || transport == Transport.mms;

  /// How a message with no text is summarised (chat list, reply quotes).
  String get mediaLabel {
    final m = attachments;
    if (m.isEmpty) return '';
    if (m.every((x) => x.isImage)) return m.length == 1 ? 'Photo' : '${m.length} Photos';
    if (m.every((x) => x.isVideo)) return m.length == 1 ? 'Video' : '${m.length} Videos';
    if (m.every((x) => x.isAudio)) return m.length == 1 ? 'Audio message' : '${m.length} Audio messages';
    return 'Attachment';
  }
}

extension ContactX on Contact {
  /// What two spellings of a number share: its digits, the last ten if
  /// there are more, so +1 (555) 123-4567 and 5551234567 are one person.
  String get key {
    final digits = number.replaceAll(RegExp(r'[^0-9]'), '');
    return digits.length > 10 ? digits.substring(digits.length - 10) : digits;
  }
}

/// A file being attached, as a message with one attachment, so the tiles
/// that show attachments can show it before it is sent.
Message draftAttachment(String path) {
  final name = path.split(RegExp(r'[/\\]')).last;
  return Message(
    id: 'draft-${path.hashCode}',
    key: 'draft-${path.hashCode}',
    fromMe: true,
    local: true,
    attachments: [Attachment(name: name, mimeType: mimeForName(name), localPath: path, hasFull: true)],
  );
}

extension AttachmentX on Attachment {
  bool get isImage => mimeType.startsWith('image/');
  bool get isVideo => mimeType.startsWith('video/');
  bool get isAudio => mimeType.startsWith('audio/');
}

/// The file extension for the types kMessage names itself; 'bin' otherwise.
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

/// The type a file name suggests.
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
