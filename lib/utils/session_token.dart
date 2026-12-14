import 'dart:convert';

/// Reads the `userId` claim from a session token issued by the server.
///
/// The signature is not checked here: the server verifies it on every request.
/// The claim only tells the client which account the token belongs to, so
/// local data and queued changes are attributed to the right user.
String? userIdFromToken(String token) {
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    final payload = utf8.decode(base64Url.decode(base64Url.normalize(parts[1])));
    final claims = jsonDecode(payload);
    if (claims is Map && claims['userId'] is String) {
      return claims['userId'] as String;
    }
  } catch (_) {
    // Malformed token: treated as no session.
  }
  return null;
}
