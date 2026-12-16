// Independent extension for ProxyPin; Apache-2.0.
// Processes only authorized media already received; no request replay.
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:proxypin/network/http/http.dart';

class MediaItem {
  final Uint8List bytes;
  final String type, group;
  final int width, height, frames;
  final String sourceKey;
  MediaItem(this.bytes, this.type, this.group, {this.width = 0, this.height = 0, this.frames = 0, this.sourceKey = ''});
}
class _Video {
  final int total;
  final Map<int, Uint8List> parts = {};
  _Video(this.total);
  Uint8List? assemble() {
    final starts = parts.keys.toList()..sort();
    final out = BytesBuilder(copy: false);
    var pos = 0;
    for (final start in starts) {
      if (start != pos) return null;
      final part = parts[start]!;
      out.add(part);
      pos += part.length;
    }
    return pos == total ? out.takeBytes() : null;
  }
}
class StoreMedia extends ChangeNotifier {
  static final instance = StoreMedia();
  static const int limit = 128 * 1024 * 1024;
  final List<MediaItem> items = [];
  final Map<String, _Video> _videos = {};
  final Set<String> _badVideos = {};
  bool active = false;
  int dropped = 0, _generation = 0, _reserved = 0;
  int get incomplete => _videos.length;
  int get size => items.fold<int>(0, (n, i) => n + i.bytes.length) + _videos.values.fold<int>(0, (n, v) => n + v.parts.values.fold<int>(0, (s, p) => s + p.length));
  static const hosts = {'p0.meituan.net', 'p1.meituan.net', 's3plus.meituan.net', 'waimaihosting.img-cn.meituan.net'};
  void start() { active = true; notifyListeners(); }
  void stop() { active = false; _generation++; notifyListeners(); }
  void clear() { _generation++; items.clear(); _videos.clear(); _badVideos.clear(); dropped = 0; notifyListeners(); }
  Future<void> accept(HttpResponse response) async {
    if (!active) return;
    final generation = _generation;
    final url = Uri.tryParse(response.requestUrl ?? '');
    final mime = response.headers.contentType.toLowerCase();
    final body = response.body;
    if (url == null || !hosts.contains(url.host) || body == null || body.isEmpty ||
        !(mime.startsWith('image/') || mime.startsWith('video/mp4')) ||
        !(response.status.code == 200 || response.status.code == 206)) return;
    if (body.length > limit || size + _reserved + body.length > limit) { dropped++; notifyListeners(); return; }
    final reserve = body.length;
    _reserved += reserve;
    try {
      final decoded = await response.decodeBodyBytes();
      if (!active || generation != _generation) return;
      if (decoded == null || decoded.isEmpty) { dropped++; return; }
      if (size + decoded.length > limit) { dropped++; return; }
      await ingest(url, mime, response.status.code, response.headers.get('Content-Range'), Uint8List.fromList(decoded), generation);
    } catch (_) { if (generation == _generation) dropped++; }
    finally { _reserved -= reserve; notifyListeners(); }
  }
  bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) { if (a[i] != b[i]) return false; }
    return true;
  }
  void _add(MediaItem item) {
    if (!items.any((i) => i.group == item.group && i.sourceKey == item.sourceKey && _same(i.bytes, item.bytes))) items.add(item);
  }
  String _group(Uri u, {int width = 0, int height = 0, bool video = false}) {
    final p = u.path.toLowerCase();
    if (p.contains('/decorationvideo/')) return video ? '店招视频' : '视频封面候选';
    if (p.contains('/wmproduct/')) return '商品图候选';
    if (p.contains('/waimaipoi/') && width == 192 && height == 192) return 'LOGO候选';
    if (p.contains('/business/') || p.contains('/decoratepic/')) {
      if (width == 750 && height == 250) return '海报候选';
      if (width == 750 && height == 500) return '店招候选';
      if (width == 240 && height == 330) return '图片墙候选';
      return '其他装修候选';
    }
    if (p.contains('/waimaipoi/')) return '其他装修候选';
    if (p.contains('/travelcube/') || p.contains('/ugccontentpic/') || p.contains('/cell/')) return '界面素材候选';
    return '其他图片';
  }
  Future<void> ingest(Uri url, String mime, int status, String? range, Uint8List bytes, int generation) async {
    if (generation != _generation || !hosts.contains(url.host) || bytes.isEmpty) return;
    if (mime.startsWith('video/mp4')) {
      if (status == 200) { if (_mp4(bytes)) _add(MediaItem(bytes, 'mp4', _group(url, video: true), sourceKey: url.host + url.path)); else dropped++; return; }
      if (status != 206) return;
      final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$', caseSensitive: false).firstMatch(range ?? '');
      if (m == null) { dropped++; return; }
      final a = int.parse(m[1]!), b = int.parse(m[2]!), total = int.parse(m[3]!);
      if (a < 0 || b < a || b >= total || total > limit || b - a + 1 != bytes.length) { dropped++; return; }
      final key = url.toString();
      if (_badVideos.contains(key)) return;
      final v = _videos.putIfAbsent(key, () => _Video(total));
      if (v.total != total || v.parts.entries.any((e) => a < e.key + e.value.length && e.key < b + 1 && !(a == e.key && _same(e.value, bytes)))) {
        _videos.remove(key); _badVideos.add(key); dropped++; return;
      }
      v.parts[a] = bytes;
      final all = v.assemble();
      if (all != null) { _videos.remove(key); if (_mp4(all)) _add(MediaItem(all, 'mp4', _group(url, video: true), sourceKey: url.host + url.path)); else dropped++; }
      return;
    }
    if (status != 200 || !mime.startsWith('image/')) return;
    final type = _imageType(bytes);
    if (type == null) { dropped++; return; }
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(bytes);
      final frames = codec.frameCount;
      final frame = await codec.getNextFrame();
      final width = frame.image.width, height = frame.image.height;
      frame.image.dispose();
      if (generation != _generation) return;
      if (size + bytes.length > limit) { dropped++; return; }
      _add(MediaItem(bytes, type, _group(url, width: width, height: height), width: width, height: height, frames: frames, sourceKey: url.host + url.path));
    } catch (_) { if (generation == _generation) dropped++; }
    finally { codec?.dispose(); }
  }
  static bool _mp4(Uint8List b) => b.length > 12 && String.fromCharCodes(b.sublist(4, 8)) == 'ftyp';
  static String? _imageType(Uint8List b) {
    if (b.length < 12) return null;
    if (String.fromCharCodes(b.sublist(0, 4)) == 'RIFF' && String.fromCharCodes(b.sublist(8, 12)) == 'WEBP') return 'webp';
    if (String.fromCharCodes(b.sublist(0, 3)) == 'GIF') return 'gif';
    if (b[0] == 255 && b[1] == 216 && b[2] == 255) return 'jpg';
    if (b[0] == 137 && String.fromCharCodes(b.sublist(1, 4)) == 'PNG') return 'png';
    return null;
  }
  Future<void> importHar(Uint8List data) async {
    stop();
    final generation = _generation;
    if (data.length > limit) throw FormatException('HAR too large');
    final entries = (jsonDecode(utf8.decode(data)) as Map)['log']['entries'] as List;
    for (final e in entries) {
      if (generation != _generation) break;
      try {
        final url = Uri.tryParse(e['request']['url'] as String);
        if (url == null || !hosts.contains(url.host)) continue;
        final res = e['response'] as Map, content = res['content'] as Map;
        final mime = (content['mimeType'] ?? '').toString().toLowerCase();
        if (!(mime.startsWith('image/') || mime.startsWith('video/mp4'))) continue;
        final raw = content['text'];
        if (raw is! String || raw.isEmpty || raw.length > limit * 4 ~/ 3) continue;
        final b = base64Decode(raw);
        if (size + b.length > limit) { dropped++; continue; }
        String? range;
        for (final h in (res['headers'] as List? ?? [])) { if (h['name'].toString().toLowerCase() == 'content-range') range = h['value'].toString(); }
        await ingest(url, mime, res['status'] as int, range, b, generation);
      } catch (_) { dropped++; }
    }
    notifyListeners();
  }
  // Offline PCAP import: classic IPv4/TCP HTTP/1.x Content-Length.
  // Never replay requests, decrypt TLS, or export capture credentials.
  Future<void> importPcap(Uint8List data) async {
    if (data.length < 24 || data.length > limit) throw const FormatException('PCAP 大小异常');
    final bd = ByteData.sublistView(data);
    final magic = bd.getUint32(0);
    final little = magic == 0xd4c3b2a1 || magic == 0x4d3cb2a1;
    if (!little && magic != 0xa1b2c3d4 && magic != 0xa1b23c4d) {
      throw const FormatException('仅支持经典 PCAP，不支持 PCAPNG');
    }
    final endian = little ? Endian.little : Endian.big;
    final link = bd.getUint32(20, endian);
    if (link != 1 && link != 101) throw const FormatException('不支持该链路类型');
    stop();
    clear();
    final generation = _generation;
    final flows = <String, Map<int, Uint8List>>{};
    final reverse = <String, String>{};
    int pos = 24;
    while (pos + 16 <= data.length) {
      final len = bd.getUint32(pos + 8, endian);
      pos += 16;
      if (len > 4000000 || pos + len > data.length) throw const FormatException('截断或异常数据包');
      final endPacket = pos + len;
      final ip = pos + (link == 1 ? 14 : 0);
      pos = endPacket;
      if (ip + 20 > endPacket || data[ip] >> 4 != 4 || data[ip + 9] != 6 ||
          (bd.getUint16(ip + 6) & 0x3fff) != 0) continue;
      final ihl = (data[ip] & 15) * 4;
      final tcp = ip + ihl;
      if (ihl < 20 || tcp + 20 > endPacket) continue;
      final payload = tcp + (data[tcp + 12] >> 4) * 4;
      final ipEnd = ip + bd.getUint16(ip + 2);
      final end = ipEnd < endPacket ? ipEnd : endPacket;
      if (payload < tcp + 20 || payload >= end) continue;
      final a = bd.getUint32(ip + 12).toString() + ':' + bd.getUint16(tcp).toString();
      final b = bd.getUint32(ip + 16).toString() + ':' + bd.getUint16(tcp + 2).toString();
      final key = a + '>' + b;
      reverse[key] = b + '>' + a;
      final seq = bd.getUint32(tcp + 4);
      final segments = flows.putIfAbsent(key, () => <int, Uint8List>{});
      final old = segments[seq];
      if (old == null || old.length < end - payload) {
        segments[seq] = Uint8List.sublistView(data, payload, end);
      }
    }
    if (pos != data.length) throw const FormatException('截断的 PCAP 包头');
    List<Uint8List> streams(Map<int, Uint8List> parts) {
      final out = <Uint8List>[];
      var builder = BytesBuilder(copy: false);
      int? end;
      for (final k in (parts.keys.toList()..sort())) {
        final bytes = parts[k]!;
        if (end != null && k > end) {
          out.add(builder.takeBytes());
          builder = BytesBuilder(copy: false);
          end = null;
        }
        final skip = end == null || k >= end ? 0 : end - k;
        if (skip < bytes.length) builder.add(Uint8List.sublistView(bytes, skip));
        if (end == null || k + bytes.length > end) end = k + bytes.length;
      }
      if (builder.length > 0) out.add(builder.takeBytes());
      return out;
    }
    String header(String block, String name) {
      for (final line in block.split('\r\n')) {
        final i = line.indexOf(':');
        if (i > 0 && line.substring(0, i).toLowerCase() == name) {
          return line.substring(i + 1).trim();
        }
      }
      return '';
    }
    final requestPattern = RegExp(r'^(GET|HEAD|POST|PUT|DELETE|OPTIONS|PATCH) (\S+) HTTP/1\.[01]\r?$', multiLine: true);
    final responsePattern = RegExp(r'^HTTP/1\.[01] (\d{3}) [^\r\n]*\r?$', multiLine: true);
    for (final entry in flows.entries) {
      if (generation != _generation) break;
      final other = flows[reverse[entry.key]];
      if (other == null) continue;
      final requests = <Uri?>[];
      for (final raw in streams(other)) {
        final str = latin1.decode(raw);
        for (final m in requestPattern.allMatches(str)) {
          final he = str.indexOf('\r\n\r\n', m.end - 1);
          if (he < 0) continue;
          final target = m.group(2)!;
          final host = header(str.substring(m.start, he), 'host');
          requests.add(Uri.tryParse(target.startsWith('http') ? target : 'http://' + host + target));
        }
      }
      if (requests.isEmpty) continue;
      int ri = 0;
      for (final raw in streams(entry.value)) {
        final str = latin1.decode(raw);
        int start = 0;
        while (start < str.length && ri < requests.length && generation == _generation) {
          final matches = responsePattern.allMatches(str, start).iterator;
          if (!matches.moveNext()) break;
          final m = matches.current;
          final he = str.indexOf('\r\n\r\n', m.end - 1);
          if (he < 0) break;
          final head = str.substring(m.start, he);
          final code = int.parse(m.group(1)!);
          final size = int.tryParse(header(head, 'content-length'));
          final body = he + 4;
          start = size != null && size >= 0 ? body + size : body;
          if (code < 200) continue;
          final url = requests[ri++];
          if (url == null || !hosts.contains(url.host) || size == null || size < 1 ||
              start > raw.length || !(code == 200 || code == 206)) continue;
          final p = url.path.toLowerCase();
          if (!(p.contains('/business/') || p.contains('/waimaipoi/') ||
              p.contains('/decoratepic/') || p.contains('/decorationvideo/'))) continue;
          final mime = header(head, 'content-type').toLowerCase();
          if (!(mime.startsWith('image/') || mime.startsWith('video/mp4'))) continue;
          if (size + this.size > limit) { dropped++; continue; }
          await ingest(url, mime, code, header(head, 'content-range'),
              Uint8List.fromList(Uint8List.sublistView(raw, body, start)), generation);
        }
      }
    }
    notifyListeners();
  }
  Future<Uri?> export(List<MediaItem> selected) async {
    final archive = Archive();
    for (var i = 0; i < selected.length; i++) {
      final m = selected[i];
      final category = m.group;
      final name = category + '/' + (i + 1).toString().padLeft(4, '0') + '.' + m.type;
      archive.addFile(ArchiveFile(name, m.bytes.length, m.bytes));
    }
    final zip = ZipEncoder().encode(archive);
    return FilePicker.saveFile(fileName: '门店素材.zip', bytes: Uint8List.fromList(zip));
  }
}
class StoreMediaPage extends StatefulWidget {
  const StoreMediaPage({super.key});
  @override State<StoreMediaPage> createState() => _StoreMediaPageState();
}
class _StoreMediaPageState extends State<StoreMediaPage> {
  final s = StoreMedia.instance;
  String filter = '全部';
  bool busy = false;
  List<MediaItem> get visible => s.items.where((m) => filter == '全部' || (filter == '视频' && m.type == 'mp4') || (filter == '动图' && m.frames > 1) || (filter == '静态' && m.type != 'mp4' && m.frames <= 1) || m.group == filter).toList();
  Future<void> run(Future<void> Function() task) async {
    setState(() => busy = true);
    try { await task(); } catch (_) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('处理失败，请检查文件或权限'))); }
    finally { if (mounted) setState(() => busy = false); }
  }
  @override Widget build(BuildContext context) => ListenableBuilder(listenable: s, builder: (context, _) => Scaffold(
    appBar: AppBar(title: const Text('门店素材')),
    body: Column(children: [
      const Padding(padding: EdgeInsets.all(12), child: Text('仅处理本人或授权素材。支持 ProxyPin 正常采集，或导入 PCAPdroid 导出的经典 PCAP。MITM 与证书需在 PCAPdroid 官方应用内设置；本工具不自动安装证书、不解密 PCAP 中的 TLS。尺寸分类仅为候选，每次导入 PCAP 会清空当前素材。')),
      Wrap(spacing: 8, runSpacing: 4, children: [
        FilledButton(onPressed: busy ? null : () => s.active ? s.stop() : s.start(), child: Text(s.active ? '停止采集' : '开始采集')),
        OutlinedButton(onPressed: busy ? null : () => run(() async { final file = await FilePicker.pickFile(type: FileType.any); if (file != null) { final length = await file.length(); if (length == null || length > StoreMedia.limit) throw FormatException('HAR size unavailable or too large'); final data = await file.readAsBytes(); if (data.length > StoreMedia.limit) throw const FormatException('文件超限'); final name = file.name.toLowerCase(); if (name.endsWith('.pcap') || name.endsWith('.pcapng')) { await s.importPcap(data); } else { await s.importHar(data); } } }), child: const Text('导入 PCAP/HAR')),
        OutlinedButton(onPressed: busy || visible.isEmpty ? null : () => run(() async { final p = await s.export(List.of(visible)); if (mounted && p != null) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已导出 ZIP'))); }), child: const Text('导出当前分类')),
        TextButton(onPressed: busy ? null : s.clear, child: const Text('清空')),
      ]),
      Text('素材 ' + s.items.length.toString() + ' | 未合并视频 ' + s.incomplete.toString() + ' | 跳过 ' + s.dropped.toString()),
      Wrap(spacing: 6, children: ['全部', '图片墙候选', '海报候选', '店招候选', 'LOGO候选', '视频封面候选', '店招视频', '视频', '动图', '静态'].map((f) => ChoiceChip(label: Text(f), selected: filter == f, onSelected: (_) => setState(() => filter = f))).toList()),
      Expanded(child: GridView.builder(padding: const EdgeInsets.all(8), gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2, childAspectRatio: 0.9), itemCount: visible.length, itemBuilder: (_, i) {
        final m = visible[i];
        return Card(clipBehavior: Clip.antiAlias, child: Column(children: [Expanded(child: m.type == 'mp4' ? const Center(child: Icon(Icons.movie, size: 48)) : Image.memory(m.bytes, fit: BoxFit.contain, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image))), Text(m.group + ' · ' + m.type.toUpperCase()), Text(m.type == 'mp4' ? m.bytes.length.toString() + ' bytes' : m.width.toString() + '×' + m.height.toString() + ' · ' + m.frames.toString() + ' 帧')]));
      })),
    ]),
  ));
}
