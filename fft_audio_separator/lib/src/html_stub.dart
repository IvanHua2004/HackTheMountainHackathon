// Export real `dart:html` when available (web); otherwise export local stubs.
export 'html_nonweb.dart' if (dart.library.html) 'dart:html';
