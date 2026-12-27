/// Persistent IndexedDB + Cache API snapshot storage for the Flutter shell.
///
/// The Rust engine exposes `engine_web_storage_json` / `engine_load_web_storage`
/// which serialize and restore the page realm's IndexedDB stores and Cache API
/// entries. This helper persists that JSON snapshot atomically under the
/// browser cache directory (`web_storage.json`) with debounced auto-saves.
library;

import 'dart:async';
import 'dart:io';

import '../engine/engine.dart';

class _SaveState {
  Timer? timer;
  DateTime? lastSave;
}

class WebStoragePersistence {
  /// Overrides the cache directory used for `web_storage.json` (tests/tools).
  ///
  /// When unset, `BROWSER_CACHE_DIR` is honored, falling back to
  /// `${Directory.current.path}/.rust_browser_cache`.
  static String? cacheDirOverride;

  /// Window used by [scheduleSave] to coalesce rapid mutations.
  static Duration saveThrottle = const Duration(milliseconds: 250);

  static const String fileName = 'web_storage.json';

  static final Expando<_SaveState> _states =
      Expando<_SaveState>('webStorageSaveState');
  static Future<void> _writeChain = Future<void>.value();
  static int _tmpSeq = 0;

  static String _cacheDirPath({String? dir}) {
    if (dir != null && dir.isNotEmpty) return dir;
    final override = cacheDirOverride;
    if (override != null && override.isNotEmpty) return override;
    final envDir = Platform.environment['BROWSER_CACHE_DIR'];
    if (envDir != null && envDir.isNotEmpty) return envDir;
    return '${Directory.current.path}/.rust_browser_cache';
  }

  /// Resolved cache directory used for the snapshot.
  static String directoryPath({String? dir}) => _cacheDirPath(dir: dir);

  /// Alias for [directoryPath].
  static String cacheDirPath({String? dir}) => _cacheDirPath(dir: dir);

  /// Absolute path of the persisted JSON snapshot.
  static String storagePath({String? dir}) =>
      '${_cacheDirPath(dir: dir)}/$fileName';

  static File storageFile({String? dir}) => File(storagePath(dir: dir));

  static _SaveState _stateFor(BrowserEngine engine) {
    var state = _states[engine];
    if (state == null) {
      state = _SaveState();
      _states[engine] = state;
    }
    return state;
  }

  static Future<T> _enqueueWrite<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeChain = _writeChain.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    }).catchError((_) {});
    return completer.future;
  }

  /// Loads the persisted snapshot from disk into [engine].
  ///
  /// Returns false when the engine lacks web-storage FFI symbols, no snapshot
  /// exists, or the file could not be read/applied. Never throws.
  static Future<bool> restore(BrowserEngine engine, {String? dir}) async {
    if (!engine.isOpen || !engine.supportsWebStorage) return false;
    try {
      final file = storageFile(dir: dir);
      if (!await file.exists()) return false;
      final text = await file.readAsString();
      if (text.trim().isEmpty) return false;
      return engine.loadWebStorage(text);
    } catch (_) {
      return false;
    }
  }

  /// Captures the engine's web-storage snapshot and atomically writes it.
  ///
  /// Returns true when a snapshot was written successfully. Never throws.
  static Future<bool> save(BrowserEngine engine, {String? dir}) {
    if (!engine.isOpen || !engine.supportsWebStorage) {
      return Future<bool>.value(false);
    }
    final String json;
    try {
      json = engine.webStorageJson();
    } catch (_) {
      return Future<bool>.value(false);
    }
    if (json.trim().isEmpty) return Future<bool>.value(false);
    return _enqueueWrite(() async {
      File? tmp;
      try {
        final file = storageFile(dir: dir);
        final parent = file.parent;
        if (!await parent.exists()) {
          await parent.create(recursive: true);
        }
        tmp = File('${file.path}.tmp.$pid.${_tmpSeq++}');
        await tmp.writeAsString(json, flush: true);
        try {
          await tmp.rename(file.path);
        } catch (_) {
          // Windows/older filesystems cannot rename over an existing file.
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
          await tmp.rename(file.path);
        }
        return true;
      } catch (_) {
        try {
          if (tmp != null && await tmp.exists()) await tmp.delete();
        } catch (_) {}
        return false;
      }
    });
  }

  /// Throttled/debounced auto-save: the first call in a throttle window saves
  /// immediately and returns its future; subsequent calls coalesce into a
  /// trailing timer save. Never throws.
  static Future<void> scheduleSave(
    BrowserEngine engine, {
    String? dir,
    Duration? throttle,
  }) {
    if (!engine.isOpen || !engine.supportsWebStorage) {
      return Future<void>.value();
    }
    final window = throttle ?? saveThrottle;
    final state = _stateFor(engine);
    final active = state.timer;
    if (active != null && active.isActive) {
      active.cancel();
      state.timer = Timer(window, () {
        state.timer = null;
        state.lastSave = DateTime.now();
        unawaited(save(engine, dir: dir));
      });
      return Future<void>.value();
    }
    final now = DateTime.now();
    final last = state.lastSave;
    if (last == null || now.difference(last) >= window) {
      state.lastSave = now;
      return save(engine, dir: dir).then<void>((_) {});
    }
    state.timer = Timer(window, () {
      state.timer = null;
      state.lastSave = DateTime.now();
      unawaited(save(engine, dir: dir));
    });
    return Future<void>.value();
  }

  /// Cancels any pending debounced save and writes the current snapshot now.
  static Future<bool> flush(BrowserEngine engine, {String? dir}) {
    final state = _states[engine];
    if (state != null) {
      state.timer?.cancel();
      state.timer = null;
      state.lastSave = DateTime.now();
    }
    return save(engine, dir: dir);
  }

  /// Cancels a pending timer without writing (used before engine disposal).
  static void cancelPending(BrowserEngine engine) {
    final state = _states[engine];
    if (state != null) {
      state.timer?.cancel();
      state.timer = null;
    }
  }

  /// Removes `web_storage.json` (and any leftover temp files). Never throws.
  static Future<void> clear({String? dir}) {
    try {
      final file = storageFile(dir: dir);
      if (file.existsSync()) file.deleteSync();
      final parent = file.parent;
      if (parent.existsSync()) {
        for (final entity in parent.listSync()) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.isEmpty
              ? entity.path
              : entity.uri.pathSegments.last;
          if (name.startsWith('$fileName.tmp')) {
            try {
              entity.deleteSync();
            } catch (_) {}
          }
        }
      }
    } catch (_) {
      // Best-effort cleanup; ignore filesystem errors.
    }
    return Future<void>.value();
  }
}
