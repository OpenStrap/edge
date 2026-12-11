/// Clips the app plays; a pack missing any of them is rejected at install.
const kRequiredCues = ['rest', 'rest_over', 'done'];

/// Primary language subtag, lower case: `en-US` and `zh_Hans` give `en`, `zh`.
String voiceLangOf(String tag) => tag.toLowerCase().split(RegExp(r'[-_]')).first;

/// One downloadable voice pack from the catalog (voices.openstrap.org).
class VoicePack {
  final String id, lang, gender, sha256;
  final int version, clips, bytes, demoBytes;
  final Uri packUrl, demoUrl;

  const VoicePack({
    required this.id,
    required this.lang,
    required this.gender,
    required this.sha256,
    required this.version,
    required this.clips,
    required this.bytes,
    required this.demoBytes,
    required this.packUrl,
    required this.demoUrl,
  });

  static final _idRe = RegExp(r'^[a-z0-9_-]{1,40}$');
  static final _hexRe = RegExp(r'^[0-9a-fA-F]{64}$');

  /// Throws [FormatException] on anything malformed; the catalog skips such
  /// entries. [base] resolves the relative pack/demo paths and pins the host:
  /// a path that resolves elsewhere is rejected.
  factory VoicePack.fromJson(Map json, Uri base) {
    String s(String k) {
      final v = json[k];
      if (v is! String || v.isEmpty) throw FormatException('voice pack: bad $k');
      return v;
    }

    int n(String k) {
      final v = json[k];
      if (v is! int || v < 0) throw FormatException('voice pack: bad $k');
      return v;
    }

    Uri url(String k) {
      final u = base.resolve(s(k));
      if (u.scheme != 'https' || u.host != base.host) {
        throw FormatException('voice pack: $k leaves the voice host');
      }
      return u;
    }

    final id = s('id');
    if (!_idRe.hasMatch(id)) throw const FormatException('voice pack: bad id');
    final sha = s('sha256');
    if (!_hexRe.hasMatch(sha)) throw const FormatException('voice pack: bad sha256');
    return VoicePack(
      id: id,
      lang: s('lang'),
      gender: s('gender'),
      sha256: sha.toLowerCase(),
      version: n('version'),
      clips: n('clips'),
      bytes: n('bytes'),
      demoBytes: n('demoBytes'),
      packUrl: url('pack'),
      demoUrl: url('demo'),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'lang': lang,
        'gender': gender,
        'version': version,
        'clips': clips,
        'bytes': bytes,
        'sha256': sha256,
        'demoBytes': demoBytes,
        'pack': packUrl.toString(),
        'demo': demoUrl.toString(),
      };
}
