/// A notification link to a session on an already configured daemon.
/// Credentials and device-local daemon IDs never appear in the URL.
class SessionLink {
  const SessionLink({
    required this.sessionId,
    required this.projectId,
    this.openBrowser = false,
  });

  final String sessionId;
  final String projectId;
  final bool openBrowser;

  /// Mobile links use SpeedDial's URL scheme. A hosted web app can instead
  /// supply its base URL; existing query parameters and fragments survive.
  Uri toUri({Uri? appUrl}) =>
      (appUrl ?? Uri(scheme: 'speeddial', host: 'session')).replace(
        queryParameters: <String, String>{
          ...?appUrl?.queryParameters,
          'sessionId': sessionId,
          'projectId': projectId,
          if (openBrowser) 'openBrowser': '1',
        },
      );

  static SessionLink? fromUri(Uri uri) {
    final bool mobile =
        uri.scheme == 'speeddial' &&
        uri.host == 'session' &&
        (uri.path.isEmpty || uri.path == '/');
    final bool web = uri.scheme == 'http' || uri.scheme == 'https';
    final bool route = !uri.hasScheme && !uri.hasAuthority;
    if (!mobile && !web && !route) return null;
    final String? sessionId = uri.queryParameters['sessionId'];
    final String? projectId = uri.queryParameters['projectId'];
    if (sessionId == null ||
        projectId == null ||
        _id.stringMatch(sessionId) != sessionId ||
        _id.stringMatch(projectId) != projectId) {
      return null;
    }
    return SessionLink(
      sessionId: sessionId,
      projectId: projectId,
      openBrowser: uri.queryParameters['openBrowser'] == '1',
    );
  }

  static final RegExp _id = RegExp(r'^[A-Za-z0-9_-]+$');
}

/// A notification link to a Buddy on an already configured daemon.
/// Credentials and device-local daemon IDs never appear in the URL.
class BuddyLink {
  const BuddyLink({required this.buddyId, this.openBrowser = false});

  final String buddyId;
  final bool openBrowser;

  Uri toUri({Uri? appUrl}) =>
      (appUrl ?? Uri(scheme: 'speeddial', host: 'buddy')).replace(
        queryParameters: <String, String>{
          ...?appUrl?.queryParameters,
          'buddyId': buddyId,
          if (openBrowser) 'openBrowser': '1',
        },
      );

  static BuddyLink? fromUri(Uri uri) {
    final bool mobile =
        uri.scheme == 'speeddial' &&
        uri.host == 'buddy' &&
        (uri.path.isEmpty || uri.path == '/');
    final bool web = uri.scheme == 'http' || uri.scheme == 'https';
    final bool route = !uri.hasScheme && !uri.hasAuthority;
    if (!mobile && !web && !route) return null;
    final String? buddyId = uri.queryParameters['buddyId'];
    if (buddyId == null || SessionLink._id.stringMatch(buddyId) != buddyId) {
      return null;
    }
    return BuddyLink(
      buddyId: buddyId,
      openBrowser: uri.queryParameters['openBrowser'] == '1',
    );
  }
}
