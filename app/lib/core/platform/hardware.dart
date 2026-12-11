import 'dart:io';

/// What the setup wizard checks before anything is installed (M7b): the kind of computer, its system version,
/// memory and free disk, read by the app itself (the engine may not be installed yet).
class HardwareFacts {
  const HardwareFacts({
    required this.kind,
    required this.osName,
    required this.osVersion,
    this.chip,
    this.ramGb,
    this.freeDiskGb,
  });

  final ComputerKind kind;
  final String osName; // "macOS", "Windows"
  final String osVersion; // "15.6.1", "10.0.22631"
  final String? chip; // "Apple M1", "Intel Core i7"
  final double? ramGb;
  final double? freeDiskGb;
}

enum ComputerKind { appleSilicon, intelMac, windows, other }

/// The minimums, in one place (PRODUCT_SPEC §5.1; the About text and the README say the same).
abstract final class Minimum {
  static const appleSiliconMacOS = [13, 5]; // mlx (speech-to-text on the Apple GPU)
  static const intelMacOS = [12, 0]; // the app's deployment target (CTranslate2 needs 11)
  static const windowsBuild = 17763; // Windows 10 1809 (the oldest Flutter supports)
  static const ramGb = 8.0;
  static const diskGb = 10.0; // Kodama's tools (~2.5 GB with the speech model) + a few dubs
}

/// `info`: a limitation that is fine (e.g. no local GPU: the voices are made on a cloud GPU).
enum CheckLevel { ok, info, warning, blocker }

class HardwareCheck {
  const HardwareCheck(this.label, this.text, this.level);

  final String label;
  final String text;
  final CheckLevel level;
}

bool _atLeast(String version, List<int> min) {
  final v = version.split('.').map((s) => int.tryParse(s) ?? 0).toList();
  for (var i = 0; i < min.length; i++) {
    final x = i < v.length ? v[i] : 0;
    if (x != min[i]) return x > min[i];
  }
  return true;
}

String _gb(double v) => v >= 10 ? v.round().toString() : v.toStringAsFixed(1).replaceAll('.0', '');

/// The checks in plain words. A blocker means Kodama cannot run here; a warning means it runs with a caveat.
List<HardwareCheck> assess(HardwareFacts f) {
  final out = <HardwareCheck>[];
  switch (f.kind) {
    case ComputerKind.appleSilicon:
      final ok = _atLeast(f.osVersion, Minimum.appleSiliconMacOS);
      out.add(HardwareCheck('Mac', 'Apple silicon (${f.chip ?? 'M-series'}), macOS ${f.osVersion}', CheckLevel.ok));
      if (!ok) {
        out.add(const HardwareCheck('System',
            'Kodama needs macOS 13.5 (Ventura) or later on Apple silicon. Update macOS in System Settings → General → Software Update.',
            CheckLevel.blocker));
      }
    case ComputerKind.intelMac:
      final ok = _atLeast(f.osVersion, Minimum.intelMacOS);
      out.add(HardwareCheck('Mac', 'Intel (${f.chip ?? 'Intel'}), macOS ${f.osVersion}', CheckLevel.ok));
      out.add(HardwareCheck(
          'System',
          ok
              ? 'Works. Videos without subtitles are listened to on the processor, so that step is slower than on Apple silicon.'
              : 'Kodama needs macOS 12 (Monterey) or later on an Intel Mac. Update macOS in System Preferences → Software Update.',
          ok ? CheckLevel.warning : CheckLevel.blocker));
    case ComputerKind.windows:
      final build = int.tryParse(f.osVersion.split('.').last) ?? 0;
      final ok = build >= Minimum.windowsBuild;
      out.add(HardwareCheck('PC', 'Windows ${build >= 22000 ? '11' : '10'} (build $build)${f.chip == null ? '' : ', ${f.chip}'}',
          ok ? CheckLevel.ok : CheckLevel.blocker));
      out.add(HardwareCheck(
          'System',
          ok
              ? 'Windows support is new (experimental). Videos without subtitles are listened to on the processor, which is slower.'
              : 'Kodama needs 64-bit Windows 10 (version 1809) or later. Update Windows in Settings → Windows Update.',
          ok ? CheckLevel.warning : CheckLevel.blocker));
    case ComputerKind.other:
      out.add(HardwareCheck('Computer', '${f.osName} ${f.osVersion}: Kodama runs on macOS and Windows only.', CheckLevel.blocker));
  }
  final ram = f.ramGb;
  out.add(ram == null
      ? const HardwareCheck('Memory', 'Could not be read.', CheckLevel.warning)
      : ram + 0.5 >= Minimum.ramGb
          ? HardwareCheck('Memory', '${_gb(ram)} GB', CheckLevel.ok)
          : HardwareCheck('Memory', '${_gb(ram)} GB. Kodama needs 8 GB; with less, long videos may fail.', CheckLevel.warning));
  final disk = f.freeDiskGb;
  if (disk != null) {
    out.add(disk >= Minimum.diskGb
        ? HardwareCheck('Free disk space', '${_gb(disk)} GB', CheckLevel.ok)
        : HardwareCheck('Free disk space',
            '${_gb(disk)} GB. Kodama needs about 10 GB (its tools take 2.5 GB, a full episode about 5 GB). Free some space first.',
            CheckLevel.blocker));
  }
  return out;
}

/// Reads [HardwareFacts] on this computer (a few quick system commands; nothing is installed).
Future<HardwareFacts> readHardware() async {
  Future<String> sh(String exe, List<String> args) async {
    try {
      final r = await Process.run(exe, args);
      return r.exitCode == 0 ? '${r.stdout}'.trim() : '';
    } catch (_) {
      return '';
    }
  }

  if (Platform.isMacOS) {
    // hw.optional.arm64 is 1 on Apple silicon even when the app runs under Rosetta.
    final arm = await sh('/usr/sbin/sysctl', ['-n', 'hw.optional.arm64']) == '1';
    final chip = await sh('/usr/sbin/sysctl', ['-n', 'machdep.cpu.brand_string']);
    final mem = double.tryParse(await sh('/usr/sbin/sysctl', ['-n', 'hw.memsize']));
    final os = await sh('/usr/bin/sw_vers', ['-productVersion']);
    final df = await sh('/bin/df', ['-k', Platform.environment['HOME'] ?? '/']);
    final cols = df.split('\n').last.split(RegExp(r'\s+'));
    final freeKb = cols.length > 3 ? double.tryParse(cols[3]) : null;
    return HardwareFacts(
      kind: arm ? ComputerKind.appleSilicon : ComputerKind.intelMac,
      osName: 'macOS',
      osVersion: os,
      chip: chip.isEmpty ? null : chip,
      ramGb: mem == null ? null : mem / (1 << 30),
      freeDiskGb: freeKb == null ? null : freeKb / (1 << 20),
    );
  }
  if (Platform.isWindows) {
    final ps = await sh('powershell', [
      '-NoProfile',
      '-Command',
      r'$c=Get-CimInstance Win32_ComputerSystem; $o=Get-CimInstance Win32_OperatingSystem; '
          r'$p=(Get-CimInstance Win32_Processor | Select-Object -First 1).Name; '
          r'$d=(Get-PSDrive -Name ($env:APPDATA.Substring(0,1))).Free; '
          r'"$($c.TotalPhysicalMemory)|$($o.Version)|$p|$d"',
    ]);
    final f = ps.split('|');
    double? num(int i) => i < f.length ? double.tryParse(f[i]) : null;
    return HardwareFacts(
      kind: ComputerKind.windows,
      osName: 'Windows',
      osVersion: f.length > 1 && f[1].isNotEmpty ? f[1] : Platform.operatingSystemVersion,
      chip: f.length > 2 && f[2].trim().isNotEmpty ? f[2].trim() : null,
      ramGb: num(0) == null ? null : num(0)! / (1 << 30),
      freeDiskGb: num(3) == null ? null : num(3)! / (1 << 30),
    );
  }
  return HardwareFacts(kind: ComputerKind.other, osName: Platform.operatingSystem, osVersion: Platform.operatingSystemVersion);
}
