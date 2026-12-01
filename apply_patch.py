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
