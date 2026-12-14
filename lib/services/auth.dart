import 'package:shared_preferences/shared_preferences.dart';
import '../database/database.dart' hide User;
import '../models/user.dart';
import '../utils/session_token.dart';
import 'api_service.dart';

class AuthService {
  final AppDatabase db;
  final ApiService api;
  static const String _sessionKey = 'user_session_token';

  AuthService(this.db, this.api);

  /// Registers a new user via the server
  Future<AuthResponse> registerUser(String username, String email, String password) async {
    final response = await api.post('auth/signup', {
      'name': username,
      'email': email,
      'password': password,
    });
    
    if (response.statusCode == 200 || response.statusCode == 201) {
      final authResponse = AuthResponse.fromJson(response.data);
      await api.saveToken(authResponse.token);
      await _saveSession(authResponse.token);
      
      // Save user locally
      await db.into(db.users).insertOnConflictUpdate(
        UsersCompanion.insert(
          id: authResponse.user.id,
          username: authResponse.user.name ?? username,
          email: authResponse.user.email,
        ),
      );
      
      return authResponse;
    } else {
      throw Exception(response.data['error'] ?? 'Signup failed');
    }
  }

  /// Login a user via the server and save their session
  Future<AuthResponse> login(String email, String password) async {
    final response = await api.post('auth/login', {
      'email': email,
      'password': password,
    });

    if (response.statusCode == 200) {
      final authResponse = AuthResponse.fromJson(response.data);
      await api.saveToken(authResponse.token);
      await _saveSession(authResponse.token);
      
      // Save user locally — use email prefix as fallback if name is null/empty
      final displayName = (authResponse.user.name != null && authResponse.user.name!.isNotEmpty)
          ? authResponse.user.name!
          : authResponse.user.email.split('@').first;
      await db.into(db.users).insertOnConflictUpdate(
        UsersCompanion.insert(
          id: authResponse.user.id,
          username: displayName,
          email: authResponse.user.email,
        ),
      );

      return authResponse;
    } else {
      throw Exception(response.data['error'] ?? 'Login failed');
    }
  }

  /// Saves the user session locally
  Future<void> _saveSession(String token) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_sessionKey, token);
  }

  /// Checks if a user is logged in
  Future<String?> getSessionToken() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_sessionKey);
  }

  /// The account the stored session belongs to.
  ///
  /// The users table keeps every account that has signed in on this device, so
  /// "first row" is not the active account. The session token names it.
  Future<User?> getCurrentUser() async {
    final token = await getSessionToken();
    if (token == null) return null;
    final userId = userIdFromToken(token);
    if (userId == null) return null;
    final row = await (db.select(db.users)..where((t) => t.id.equals(userId)))
        .getSingleOrNull();
    if (row == null) return null;
    return User(
      id: row.id,
      email: row.email,
      name: row.username,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
  }

  /// Logs out the user
  Future<void> logout() async {
    await api.clearToken();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_sessionKey);
  }
}
