// Independent extension for ProxyPin; Apache-2.0.
// 修复版：放宽准入过滤、按魔数识别、暴露跳过原因、兼容更多 HAR 导出格式。
// 只被动处理已收到的响应体，不重放请求、不导出请求头/URL/登录凭据。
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
  MediaItem(this.bytes, this.type, this.group,
      {this.width = 0, this.height = 0, this.frames = 0});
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
  static const int limit = 256 * 1024 * 1024;

  final List<MediaItem> items = [];
  final Map<String, _Video> _videos = {};
  final Set<String> _badVideos = {};
  final Set<String> _seen = {};
  final Map<String, int> skipReasons = {};

  bool active = false;
  int dropped = 0, _generation = 0, _reserved = 0;

  int get incomplete => _videos.length;
  int get size =>
      items.fold<int>(0, (n, i) => n + i.bytes.length) +
      _videos.values.fold<int>(
          0, (n, v) => n + v.parts.values.fold<int>(0, (s, p) => s + p.length));

  // 域名后缀白名单。设为 null 即完全关闭域名限制（仍只按魔数接收图片/视频）。
  // 诊断时保持非空：被挡掉的域名会出现在「跳过原因」里，便于补充。
  static const Set<String>? hostSuffixes = {
    'meituan.net',
    'meituancdn.com',
    'dpfile.com',
    'dianping.com',
    'alicdn.com',
    'ele.me',
    'tbcdn.cn',
    'taobao.com',
    'tmall.com',
    'jd.com',
    '360buyimg.com',
    'suning.com',
    'pinduoduo.com',
    'yangkeduo.com',
  };

  static bool hostAllowed(String host) {
    final s = hostSuffixes;
    if (s == null) return true;
    return s.any((e) => host == e || host.endsWith('.$e'));
  }

  void _skip(String why) {
    skipReasons[why] = (skipReasons[why] ?? 0) + 1;
    dropped++;
  }

  void start() {
    active = true;
    skipReasons.clear();
    notifyListeners();
  }

  void stop() {
    active = false;
    _generation++;
    notifyListeners();
  }

  void clear() {
    _generation++;
    items.clear();
    _videos.clear();
    _badVideos.clear();
    _seen.clear();
    skipReasons.clear();
    dropped = 0;
    notifyListeners();
  }

  Future accept(HttpResponse response) async {
    if (!active) return;
    final generation = _generation;
    final url = Uri.tryParse(response.requestUrl ?? '');
    final host = url?.host ?? '';
    final status = response.status.code;
    final body = response.body;

    // 304 = App 缓存命中，服务端不返回 body。清 App 缓存或换账号后重新加载。
    if (status == 304) {
      _skip('304 缓存命中(无响应体)');
      return;
    }
    if (body == null || body.isEmpty) {
      _skip(response.streamingBody
          ? '上游流式转发(大 body 未落盘)'
          : '响应体为空(未解密/4MB 超限)');
      return;
    }
    if (status < 200 || status >= 300) {
      _skip('状态码 $status');
      return;
    }

    final raw = Uint8List.fromList(body);
    if (raw.length > limit) {
      _skip('单文件超过上限');
      return;
    }
    if (size + _reserved + raw.length > limit) {
      _skip('总容量已满');
      return;
    }

    final reserve = raw.length;
    _reserved += reserve;
    try {
      Uint8List bytes;
      try {
        final d = await response.decodeBodyBytes();
        bytes = d == null || d.isEmpty ? raw : Uint8List.fromList(d);
      } catch (_) {
        bytes = raw; // 解码失败时退回原始字节
      }
      if (!active || generation != _generation) return;
      if (bytes.isEmpty) {
        _skip('解码后为空');
        return;
      }

      // 不再依赖 Content-Type：直接按魔数判断是不是图片/视频
      final type = _sniff(bytes);
      if (type == null) return; // 非图片，静默忽略（流量里绝大多数是接口）
      if (url == null || !hostAllowed(host)) {
        _skip('域名不在白名单: $host');
        return;
      }
      if (size + bytes.length > limit) {
        _skip('总容量已满');
        return;
      }
      await ingest(
          url, type, status, response.headers.get('Content-Range'), bytes, generation);
    } catch (_) {
      if (generation == _generation) _skip('处理异常');
    } finally {
      _reserved -= reserve;
      notifyListeners();
    }
  }

  void _add(MediaItem item) {
    final key = '${item.bytes.length}:${_fingerprint(item.bytes)}';
    if (_seen.add(key)) items.add(item);
  }

  static String _fingerprint(Uint8List b) {
    if (b.length < 32) return base64Encode(b);
    return base64Encode(b.sublist(0, 16)) +
        base64Encode(b.sublist(b.length - 16));
  }

  String _group(Uri u) {
    final p = u.path.toLowerCase();
    if (p.contains('/decorationvideo/')) return '店招视频候选';
    if (p.contains('/wmproduct/')) return '商品图候选';
    if (p.contains('/waimaipoi/') || p.contains('/decoratepic/')) {
      return '装修图片候选';
    }
    if (p.contains('/poster/') ||
        p.contains('/banner/') ||
        p.contains('/shophead/') ||
        p.contains('/shopheader/') ||
        p.contains('/poihead/') ||
        p.contains('/shopcover/')) {
      return '海报店招候选';
    }
    if (p.contains('/travelcube/') || p.contains('/ugccontentpic/')) {
      return '界面素材候选';
    }
    return '其他图片';
  }

  Future ingest(Uri url, String type, int status, String? range,
      Uint8List bytes, int generation) async {
    if (generation != _generation || bytes.isEmpty) return;
    final group = _group(url);

    if (type == 'mp4') {
      if (status == 200) {
        if (_mp4(bytes)) {
          _add(MediaItem(bytes, 'mp4', group));
        } else {
          _skip('mp4 头无效');
        }
        return;
      }
      if (status != 206) return;
      final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)\s*$',
              caseSensitive: false)
          .firstMatch(range ?? '');
      if (m == null) {
        _skip('Content-Range 缺失或格式不符');
        return;
      }
      final a = int.parse(m[1]!);
      final bEnd = int.parse(m[2]!);
      final total = int.parse(m[3]!);
      if (a < 0 ||
          bEnd < a ||
          bEnd >= total ||
          total > limit ||
          bEnd - a + 1 != bytes.length) {
        _skip('206 分片校验失败');
        return;
      }
      final key = url.toString();
      if (_badVideos.contains(key)) return;
      final v = _videos.putIfAbsent(key, () => _Video(total));
      if (v.total != total ||
          v.parts.entries.any((e) =>
              a < e.key + e.value.length &&
              e.key < bEnd + 1 &&
              !(a == e.key && _same(e.value, bytes)))) {
        _videos.remove(key);
        _badVideos.add(key);
        _skip('206 分片冲突');
        return;
      }
      v.parts[a] = bytes;
      final all = v.assemble();
      if (all != null) {
        _videos.remove(key);
        if (_mp4(all)) {
          _add(MediaItem(all, 'mp4', group));
        } else {
          _skip('合并后 mp4 头无效');
        }
      }
      return;
    }

    // 图片：解码只用于取尺寸，失败也保留原始字节（不丢素材）
    int width = 0, height = 0, frames = type == 'gif' ? 1 : 0;
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(bytes);
      frames = codec.frameCount;
      final frame = await codec.getNextFrame();
      width = frame.image.width;
      height = frame.image.height;
      frame.image.dispose();
    } catch (_) {
      // AVIF / HEIC / 渐进式 / CMYK 等可能解不出，仍按「不可预览」入库
    } finally {
      codec?.dispose();
    }
    if (generation != _generation) return;
    _add(MediaItem(bytes, type, group,
        width: width, height: height, frames: frames));
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _mp4(Uint8List b) =>
      b.length > 12 && _ascii(b, 4, 4) == 'ftyp';

  static String _ascii(Uint8List b, int start, int len) {
    if (start < 0 || start + len > b.length) return '';
    return String.fromCharCodes(b.sublist(start, start + len));
  }

  /// 只按魔数识别，不看响应头。新增 avif/heic/bmp/jp2/svg。
  static String? _sniff(Uint8List b) {
    if (b.length < 12) return null;
    if (_ascii(b, 0, 4) == 'RIFF' && _ascii(b, 8, 4) == 'WEBP') return 'webp';
    if (_ascii(b, 0, 3) == 'GIF') return 'gif';
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return 'jpg';
    if (b[0] == 0x89 && _ascii(b, 1, 3) == 'PNG') return 'png';
    if (b[0] == 0x42 && b[1] == 0x4D) return 'bmp';
    if (_ascii(b, 4, 4) == 'ftyp') {
      final brand = _ascii(b, 8, 4);
      if (brand == 'avif' || brand == 'avis') return 'avif';
      if (brand == 'heic' ||
          brand == 'heix' ||
          brand == 'hevc' ||
          brand == 'hevx' ||
          brand == 'mif1' ||
          brand == 'msf1') return 'heic';
      return 'mp4';
    }
    if (b.length >= 12 &&
        b[0] == 0 &&
        b[1] == 0 &&
        b[2] == 0 &&
        b[3] == 0x0C &&
        _ascii(b, 4, 4) == 'jP  ') return 'jp2';
    final head = _ascii(b, 0, b.length < 256 ? b.length : 256).toLowerCase();
    if (head.trimLeft().startsWith('<svg') ||
        (head.startsWith('<?xml') && head.contains('<svg'))) return 'svg';
    return null;
  }

  Future importHar(Uint8List data) async {
    stop();
    final generation = _generation;
    if (data.length > limit * 4) throw FormatException('HAR too large');
    final entries =
        (jsonDecode(utf8.decode(data, allowMalformed: true)) as Map)['log']
            ['entries'] as List;
    for (final e in entries) {
      if (generation != _generation) break;
      try {
        final em = e as Map;
        final url = Uri.tryParse(
            ((em['request'] as Map?)?['url'] ?? '').toString());
        if (url == null) continue;
        final res = em['response'] as Map?;
        if (res == null) continue;
        final content = res['content'] as Map? ?? const {};
        final text = content['text'];
        if (text is! String || text.isEmpty) {
          _skip('HAR 无响应体');
          continue;
        }

        Uint8List bytes;
        try {
          bytes = Uint8List.fromList(
              base64Decode(text.replaceAll(RegExp(r'\s+'), '')));
        } catch (_) {
          try {
            // ProxyPin 对未被判为 binary 的响应用 String.fromCharCodes 导出，
            // 单字节部分可用 latin1 还原。
            bytes = Uint8List.fromList(latin1.encode(text));
          } catch (_) {
            _skip('HAR 响应体无法解码');
            continue;
          }
        }
        if (bytes.isEmpty) {
          _skip('HAR 响应体为空');
          continue;
        }
        final type = _sniff(bytes);
        if (type == null) continue; // 非图片，静默跳过
        if (!hostAllowed(url.host)) {
          _skip('域名不在白名单: ${url.host}');
          continue;
        }
        final status = res['status'] is int ? res['status'] as int : 200;
        String? range;
        for (final h in (res['headers'] as List? ?? [])) {
          final hm = h is Map ? h : const {};
          if (hm['name'].toString().toLowerCase() == 'content-range') {
            range = hm['value'].toString();
          }
        }
        await ingest(url, type, status, range, bytes, generation);
      } catch (_) {
        _skip('HAR 条目异常');
      }
    }
    notifyListeners();
  }

  Future export(List selected) async {
    final archive = Archive();
    for (var i = 0; i < selected.length; i++) {
      final m = selected[i] as MediaItem;
      final cat = m.type == 'mp4'
          ? 'video'
          : m.frames > 1
              ? 'animated'
              : 'static';
      final name = '$cat/${(i + 1).toString().padLeft(4, '0')}.${m.type}';
      archive.addFile(ArchiveFile(name, m.bytes.length, m.bytes));
    }
    final zip = ZipEncoder().encode(archive);
    return FilePicker.saveFile(
        fileName: '门店素材.zip', bytes: Uint8List.fromList(zip));
  }
}

class StoreMediaPage extends StatefulWidget {
  const StoreMediaPage({super.key});
  @override
  State createState() => _StoreMediaPageState();
}

class _StoreMediaPageState extends State {
  final s = StoreMedia.instance;
  String filter = '全部';
  bool busy = false;

  List get visible => s.items
      .where((m) =>
          filter == '全部' ||
          (filter == '视频' && m.type == 'mp4') ||
          (filter == '动图' && m.frames > 1) ||
          (filter == '静态' && m.type != 'mp4' && m.frames <= 1))
      .toList();

  String get skipSummary {
    final list = s.skipReasons.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return list.take(4).map((e) => '${e.key} ×${e.value}').join('   ');
  }

  Future run(Future Function() task) async {
    setState(() => busy = true);
    try {
      await task();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('处理失败，请检查文件或权限')));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: s, builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('门店素材')),
        body: Column(children: [
          const Padding(
              padding: EdgeInsets.all(12),
              child: Text('仅采集本人或已授权的素材。先在本 App 开启 HTTPS 代理 + 安装根证书 + 启动 VPN，'
                  '再点开始采集并去目标 App 刷新页面。店招/海报采不到时请看下方跳过原因（常见为 304 缓存、CDN 域名、非 image/ 响应头）。')),
          Wrap(spacing: 8, runSpacing: 4, children: [
            FilledButton(
                onPressed: busy ? null : () => s.active ? s.stop() : s.start(),
                child: Text(s.active ? '停止采集' : '开始采集')),
            OutlinedButton(
                onPressed: busy
                    ? null
                    : () => run(() async {
                          final file = await FilePicker.pickFile(type: FileType.any);
                          if (file != null) {
                            final length = await file.length();
                            if (length == null || length > StoreMedia.limit * 4) {
                              throw FormatException('HAR size unavailable or too large');
                            }
                            final data = await file.readAsBytes();
                            if (data.length > StoreMedia.limit * 4) {
                              throw FormatException('HAR too large');
                            }
                            await s.importHar(data);
                          }
                        }),
                child: const Text('导入 HAR')),
            OutlinedButton(
                onPressed: busy || visible.isEmpty
                    ? null
                    : () => run(() async {
                          final p = await s.export(List.of(visible));
                          if (mounted && p != null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已导出 ZIP')));
                          }
                        }),
                child: const Text('导出当前分类')),
            TextButton(onPressed: busy ? null : s.clear, child: const Text('清空')),
          ]),
          Text('素材 ${s.items.length} | 未合并视频 ${s.incomplete} | 跳过 ${s.dropped}'),
          if (s.skipReasons.isNotEmpty)
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                child: Text('跳过原因：$skipSummary',
                    style: const TextStyle(fontSize: 11, color: Colors.orange))),
          Wrap(spacing: 6, children: ['全部', '视频', '动图', '静态']
              .map((f) => ChoiceChip(
                  label: Text(f),
                  selected: filter == f,
                  onSelected: (_) => setState(() => filter = f)))
              .toList()),
          Expanded(child: GridView.builder(
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2, childAspectRatio: 0.9),
              itemCount: visible.length,
              itemBuilder: (_, i) {
                final m = visible[i] as MediaItem;
                return Card(
                    clipBehavior: Clip.antiAlias,
                    child: Column(children: [
                      Expanded(child: m.type == 'mp4'
                          ? const Center(child: Icon(Icons.movie, size: 48))
                          : Image.memory(m.bytes,
                              fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) =>
                                  const Icon(Icons.broken_image))),
                      Text('${m.group} · ${m.type.toUpperCase()}'),
                      Text(m.type == 'mp4'
                          ? '${m.bytes.length} bytes'
                          : m.width == 0
                              ? '不可预览 · ${m.type.toUpperCase()}'
                              : '${m.width}×${m.height} · ${m.frames} 帧'),
                    ]));
              })),
        ]),
      ));
}
