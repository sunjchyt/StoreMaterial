"""Apply independent overlay to pinned ProxyPin checkout; fail if anchors changed."""
from pathlib import Path
import sys, shutil
here = Path(__file__).resolve().parent
root = Path(sys.argv[1]).resolve()
p = root / 'lib/ui/mobile/mobile.dart'
s = p.read_text(encoding='utf-8')
marker = "import 'package:proxypin/store_media/store_media.dart';"
if marker in s:
    raise SystemExit('Patch already applied; use a clean checkout.')
changes = [
    ("import 'dart:async';", "// Modified: add independent authorized store-media module.\nimport 'dart:async';\n" + marker),
    ('void onResponse(ChannelContext channelContext, HttpResponse response) {', 'void onResponse(ChannelContext channelContext, HttpResponse response) {\n    unawaited(StoreMedia.instance.accept(response));'),
    ('Positioned(right: 16, bottom: 12, child: _launchActionButton()),', "Positioned(right: 16, bottom: 12, child: _launchActionButton()),\n      Positioned(left: 16, bottom: 12, child: FloatingActionButton.extended(heroTag: 'store_media', icon: const Icon(Icons.perm_media), label: const Text('门店素材'), onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const StoreMediaPage())))),"),
]
for old, new in changes:
    if s.count(old) != 1:
        raise SystemExit(f'Expected exactly one anchor: {old}')
    s = s.replace(old, new, 1)
shutil.copytree(here/'overlay/lib/store_media', root/'lib/store_media', dirs_exist_ok=True)
p.write_text(s, encoding='utf-8')
print('Applied store media overlay')

# Build a signed test APK without requiring a private production keystore.
gradle = root / 'android/app/build.gradle'
g = gradle.read_text(encoding='utf-8')
for old, new in [
    ('compileSdk flutter.compileSdkVersion', 'compileSdk 36'),
    ('debug {\n            signingConfig signingConfigs.release', 'debug {\n            signingConfig signingConfigs.debug'),
]:
    if g.count(old) != 1:
        raise SystemExit(f'Expected exactly one Gradle anchor: {old}')
    g = g.replace(old, new, 1)
gradle.write_text(g, encoding='utf-8')
manifest = root / 'android/app/src/main/AndroidManifest.xml'
m = manifest.read_text(encoding='utf-8')
if m.count('android:label="ProxyPin"') != 1:
    raise SystemExit('Unexpected Android app label')
manifest.write_text(m.replace('android:label="ProxyPin"', 'android:label="门店素材"'), encoding='utf-8')
print('Applied Android SDK 36, debug signing and app label')

# Pin the last SDK-35-compatible permission plugin family to avoid API 37.
pubspec = root / 'pubspec.yaml'
ptext = pubspec.read_text(encoding='utf-8')
old = '  permission_handler: ^13.0.2'
if ptext.count(old) != 1:
    raise SystemExit('Unexpected permission_handler dependency')
ptext = ptext.replace(old, '  permission_handler: 12.0.3', 1)
if '\ndependency_overrides:' in ptext:
    raise SystemExit('Existing dependency_overrides requires review')
ptext += '\n# Android SDK compatibility for StoreMaterial test build.\ndependency_overrides:\n  permission_handler_android: 13.0.1\n'
pubspec.write_text(ptext, encoding='utf-8')
print('Pinned permission_handler 12.0.3 / Android 13.0.1')
