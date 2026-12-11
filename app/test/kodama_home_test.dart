import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kodama/core/prefs/file_prefs.dart';
import 'package:kodama/features/settings/data/keys_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// `$KODAMA_HOME` isolates everything: settings in `<KODAMA_HOME>/app_settings.json`, keys in their own Keychain items.
void main() {
  late Directory home;
  setUp(() => home = Directory.systemTemp.createTempSync('kodama_home'));
  tearDown(() => home.deleteSync(recursive: true));

  test('without KODAMA_HOME nothing changes', () async {
    final before = SharedPreferencesStorePlatform.instance;
    expect(await useHomePrefs({}), isNull);
    expect(SharedPreferencesStorePlatform.instance, same(before));
    expect(KeysStore.homeAccount({}), isNull);
  });

  test('a fresh KODAMA_HOME: no settings (the wizard shows), and every setting is written under it', () async {
    final file = await useHomePrefs({'KODAMA_HOME': home.path});
    expect(file, '${home.path}/app_settings.json');
    // a new SharedPreferences instance reads the new store
    SharedPreferences.resetStatic();
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('setup_done'), isNull); // → the setup wizard
    await sp.setBool('setup_done', true);
    await sp.setStringList('gpu_order', ['kaggle', 'colab']);
    await sp.setString('output_dir', '/tmp/out');
    final saved = jsonDecode(File(file!).readAsStringSync()) as Map;
    expect(saved['flutter.setup_done'], isTrue);
    expect(saved['flutter.gpu_order'], ['kaggle', 'colab']);
    // the next start reads them back
    await useHomePrefs({'KODAMA_HOME': home.path});
    SharedPreferences.resetStatic();
    final again = await SharedPreferences.getInstance();
    expect(again.getBool('setup_done'), isTrue);
    expect(again.getStringList('gpu_order'), ['kaggle', 'colab']);
    await again.remove('output_dir');
    expect((jsonDecode(File(file).readAsStringSync()) as Map).containsKey('flutter.output_dir'), isFalse);
  });

  test('keys under KODAMA_HOME use their own Keychain items', () {
    final a = KeysStore.homeAccount({'KODAMA_HOME': '/tmp/a'});
    expect(a, startsWith('Kodama (home '));
    expect(a, isNot(KeysStore.homeAccount({'KODAMA_HOME': '/tmp/b'})));
    expect(KeysStore.optionsFor({'KODAMA_HOME': '/tmp/a'}).accountName, a);
    expect(KeysStore.optionsFor({}).accountName, 'Kodama');
  });
}
