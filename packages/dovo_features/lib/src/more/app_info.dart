import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Kept in sync with `version:` in the root pubspec.yaml (a test checks it).
const String dovoAppVersion = '1.0.0';
const int dovoBuildNumber = 1;

/// Contact address shown in the legal pages and About; they hide the contact line while it is null.
// ignore: unnecessary_nullable_for_final_variable_declarations
const String? dovoSupportEmail = 'support@vecvel.com';

/// [dovoSupportEmail], read through a provider so tests can show the contact rows.
final supportEmailProvider = Provider<String?>((ref) => dovoSupportEmail);
