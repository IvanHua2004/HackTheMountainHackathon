// Minimal no-op replacements for `dart:html` APIs used in the app.
// These exist only on non-web platforms so importing this file keeps
// code that references `html.*` compilable on Android/iOS/desktop.

import 'dart:async';

class Blob {
  final List _data;
  final String _type;
  Blob(this._data, this._type);
}

class Url {
  static String createObjectUrlFromBlob(Blob blob) => '';
  static void revokeObjectUrl(String? url) {}
}

class AnchorElement {
  final String? href;
  final Map<String, String> _attributes = {};
  AnchorElement({this.href});
  void setAttribute(String name, String value) {
    _attributes[name] = value;
  }
  void click() {}
}

class AudioElement {
  String? src;
  final StreamController<void> _onEnded = StreamController<void>.broadcast();
  AudioElement();
  Future<void> play() async {}
  void pause() {}
  Stream<void> get onEnded => _onEnded.stream;
}
