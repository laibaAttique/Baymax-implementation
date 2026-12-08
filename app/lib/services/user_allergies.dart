import '../models/health_profile.dart';
import 'api_client.dart' show ApiException;
import 'profile_service.dart';
import 'user_session.dart';

enum AllergyLoadStatus { loaded, noProfile, error }

/// The signed-in user's saved food allergies, as recorded in the health profile (Module 2, profiling step 2).
class UserAllergies {
  final AllergyLoadStatus status;

  /// Exactly as stored, including the "None"/"Other" chips.
  final List<String> saved;

  /// User-facing reason when [status] is [AllergyLoadStatus.error].
  final String? error;

  const UserAllergies._(this.status, this.saved, [this.error]);
  const UserAllergies.loaded(List<String> saved) : this._(AllergyLoadStatus.loaded, saved);
  const UserAllergies.noProfile() : this._(AllergyLoadStatus.noProfile, const []);
  const UserAllergies.failed(String error) : this._(AllergyLoadStatus.error, const [], error);

  /// Named allergies the scanner can check.
  List<String> get named => saved.where((a) {
        final k = a.trim().toLowerCase();
        return k.isNotEmpty && k != 'none' && k != 'other';
      }).toList();

  /// "Other" was ticked without a name, so that allergy cannot be checked.
  bool get hasUnnamed => saved.any((a) => a.trim().toLowerCase() == 'other');
}

/// Reads (never writes) the user's saved allergies for the allergy scanner. Uses the profile already loaded in
/// [UserSession] and falls back to reading `users/{uid}/profile` when the session has not loaded it yet.
class UserAllergyService {
  UserAllergyService({Future<Map<String, dynamic>?> Function()? fetchProfile, HealthProfile? Function()? sessionProfile})
      : _fetchProfile = fetchProfile ?? ProfileService.instance.fetchMine,
        _sessionProfile = sessionProfile ?? (() => UserSession.instance.profile);

  static final UserAllergyService instance = UserAllergyService();

  final Future<Map<String, dynamic>?> Function() _fetchProfile;
  final HealthProfile? Function() _sessionProfile;

  /// [refresh] skips the session copy and reads the database (e.g. after the user edited the profile elsewhere).
  Future<UserAllergies> load({bool refresh = false}) async {
    final session = _sessionProfile();
    if (!refresh && session != null) return UserAllergies.loaded(List.unmodifiable(session.foodAllergies));
    try {
      final data = await _fetchProfile();
      if (data == null) return const UserAllergies.noProfile();
      return UserAllergies.loaded(List.unmodifiable(HealthProfile.fromJson(data).foodAllergies));
    } on ApiException catch (e) {
      if (session != null) return UserAllergies.loaded(List.unmodifiable(session.foodAllergies));
      return UserAllergies.failed(e.message);
    } catch (_) {
      if (session != null) return UserAllergies.loaded(List.unmodifiable(session.foodAllergies));
      return const UserAllergies.failed('Could not load your saved allergies. Check your connection and try again.');
    }
  }
}
