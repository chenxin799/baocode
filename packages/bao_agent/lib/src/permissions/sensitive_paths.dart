import 'package:path/path.dart' as p;

/// A single source of truth for files that may hold secrets, so that reading
/// them cannot be silently auto-allowed just because they sit in a working
/// folder. This is defence in depth: the working folder and permission rules
/// remain the primary boundary. Matches are case-insensitive and work with
/// both POSIX and Windows separators.

/// Whole file names that are sensitive wherever they appear.
const sensitiveFileNames = {
  '.env',
  '.netrc',
  '_netrc',
  'credentials',
  'id_rsa',
  'id_dsa',
  'id_ecdsa',
  'id_ed25519',
  '.npmrc',
  // Keep .pub (public keys) out: only private keys are secrets.
};

/// Prefixes for file names such as `.env.local` and `secrets.json`.
const sensitiveNamePrefixes = ['.env.', 'secrets.'];

/// Suffixes for file names such as `db.secret`.
const sensitiveNameSuffixes = ['.secret'];

/// Extensions whose contents are normally key material or certificates.
const sensitiveExtensions = {'.pem', '.key', '.p12', '.pfx'};

/// Directories that hold secrets; any path beneath them is sensitive.
const sensitiveDirectories = {
  '.ssh',
  '.aws',
  '.gnupg',
  '.kube',
  '.config',
};

/// Whether [path] names a file (or lives under a directory) that may hold
/// secrets. Only [.config/gcloud] inside [.config] is treated as sensitive;
/// other `.config` folders are ordinary configuration.
bool isSensitivePath(String path) {
  final lower = p
      .normalize(path.replaceAll('\\', '/'))
      .replaceAll(RegExp(r'/+$'), '')
      .toLowerCase();
  final parts = lower.split('/').where((part) => part.isNotEmpty).toList();
  if (parts.isEmpty) return false;
  final name = parts.last;

  if (sensitiveFileNames.contains(name)) return true;
  for (final prefix in sensitiveNamePrefixes) {
    if (name.startsWith(prefix)) return true;
  }
  for (final suffix in sensitiveNameSuffixes) {
    if (name.endsWith(suffix)) return true;
  }
  for (final extension in sensitiveExtensions) {
    if (name.endsWith(extension) && name.length > extension.length) return true;
  }

  for (var i = 0; i < parts.length - 1; i++) {
    final part = parts[i];
    if (sensitiveDirectories.contains(part)) {
      if (part == '.config') {
        if (i + 1 < parts.length && parts[i + 1] == 'gcloud') return true;
        continue;
      }
      return true;
    }
  }
  return false;
}
