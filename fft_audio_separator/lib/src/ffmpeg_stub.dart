// Minimal stub for `FFmpegKit.execute` used during local development
// This does NOT perform any real conversion. Restore the real plugin
// (`ffmpeg_kit_flutter_audio`) for production conversions.

class _StubSession {
  Future<int> getReturnCode() async {
    // 0 indicates success in the real plugin; return success by default.
    return 0;
  }
}

class FFmpegKit {
  static Future<_StubSession> execute(String command) async {
    // No-op: real conversion is skipped in the stub.
    return _StubSession();
  }
}
