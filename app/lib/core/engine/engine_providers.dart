import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../api/engine_api.dart';
import '../api/engine_events.dart';
import '../prefs/app_prefs.dart';
import 'engine_launch.dart';
import 'engine_supervisor.dart';
import 'runtime.dart';

part 'engine_providers.g.dart';

/// The one engine process of this app. main() starts it; the quit handler stops it.
@Riverpod(keepAlive: true)
EngineSupervisor engineSupervisor(Ref ref) {
  final prefs = ref.read(prefsProvider.notifier);
  final s = EngineSupervisor(
    launch: () {
      final p = ref.read(prefsProvider);
      return EngineLaunch(engineDir: p.engineDir, uv: p.uvPath, runtime: RuntimePaths.bundled());
    },
    previousPid: prefs.lastEnginePid,
    rememberPid: prefs.rememberEnginePid,
  );
  ref.onDispose(s.dispose);
  return s;
}

@Riverpod(keepAlive: true)
Stream<EngineStatus> engineStatus(Ref ref) async* {
  final s = ref.watch(engineSupervisorProvider);
  yield s.current;
  yield* s.status;
}

/// Port + token of the running engine, or null while it is (re)starting.
@Riverpod(keepAlive: true)
EngineConnection? engineConnection(Ref ref) {
  final s = ref.watch(engineStatusProvider).value;
  return s != null && s.isRunning ? s.connection : null; // == on port + token: no rebuild for the same engine
}

/// The HTTP API, or null while there is no engine. Tests override this with a fake.
@Riverpod(keepAlive: true)
EngineApi? engineApi(Ref ref) {
  final c = ref.watch(engineConnectionProvider);
  return c == null ? null : HttpEngineApi(c);
}

/// The event stream (reconnects by itself). Tests override this with a fake.
@Riverpod(keepAlive: true)
EngineEvents? engineEvents(Ref ref) {
  final c = ref.watch(engineConnectionProvider);
  if (c == null) return null;
  final ev = WsEngineEvents(c);
  ref.onDispose(ev.close);
  return ev;
}
