
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const TopApp());

class TopApp extends StatelessWidget {
  const TopApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'TOP',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF6750E8),
          ),
          useMaterial3: true,
        ),
        darkTheme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF9B8CFF),
            brightness: Brightness.dark,
          ),
          useMaterial3: true,
        ),
        home: const HomePage(),
      );
}

class Peer {
  final String name, ip, id;
  final int port;

  Peer(this.name, this.ip, this.port, this.id);
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final List<Peer> peers = [];
  final List<String> logs = [];

  HttpServer? server;
  RawDatagramSocket? discovery;
  Timer? announceTimer;

  String deviceName = 'TOP Android';
  String status = 'جاهز للمشاركة';
  bool busy = false;

  final int port = 53317;
  String deviceId = '';

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();

    deviceName = prefs.getString('deviceName') ?? 'TOP Android';
    deviceId = prefs.getString('deviceId') ??
        Random().nextInt(1 << 32).toRadixString(16);

    await prefs.setString('deviceId', deviceId);

    await _startReceiver();
    await _startDiscovery();

    if (mounted) setState(() {});
  }

  Future<void> _startReceiver() async {
    try {
      await Permission.storage.request();

      server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        port,
        shared: true,
      );

      server!.listen((request) async {
        if (request.method == 'GET' &&
            request.uri.path == '/top-info') {
          request.response.headers.contentType = ContentType.json;

          request.response.write(jsonEncode({
            'name': deviceName,
            'id': deviceId,
            'port': port,
          }));

          await request.response.close();
          return;
        }

        if (request.method == 'POST' &&
            request.uri.path == '/upload') {
          try {
            final name = Uri.decodeComponent(
              request.headers.value('x-file-name') ?? 'received_file',
            );

            final dir = await getApplicationDocumentsDirectory();
            final safe = name.replaceAll(RegExp(r'[/\\]'), '_');
            final file = File('${dir.path}/$safe');

            final sink = file.openWrite();

            await request.listen(
              (data) => sink.add(data),
            ).asFuture<void>();

            await sink.flush();
            await sink.close();

            if (mounted) {
              setState(() => logs.insert(0, 'تم استقبال: $safe'));
            }

            request.response.statusCode = HttpStatus.ok;
            request.response.write('OK');
            await request.response.close();
          } catch (e) {
            request.response.statusCode = HttpStatus.internalServerError;
            await request.response.close();
          }

          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
    } catch (e) {
      if (mounted) {
        setState(() => status = 'تعذر تشغيل الاستقبال: $e');
      }
    }
  }

  Future<void> _startDiscovery() async {
    try {
      discovery = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        53318,
        reuseAddress: true,
        reusePort: true,
      );

      discovery!.broadcastEnabled = true;

      discovery!.listen((event) {
        if (event != RawSocketEvent.read) return;

        final dg = discovery?.receive();
        if (dg == null) return;

        try {
          final data = jsonDecode(utf8.decode(dg.data));

          if (data['type'] != 'TOP_DISCOVERY' ||
              data['id'] == deviceId) {
            return;
          }

          final peer = Peer(
            data['name'] ?? 'TOP device',
            dg.address.address,
            data['port'] ?? port,
            data['id'] ?? '',
          );

          if (mounted && !peers.any((p) => p.id == peer.id)) {
            setState(() => peers.add(peer));
          }
        } catch (_) {}
      });

      announceTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) async {
          final info = await NetworkInfo().getWifiIP();
          if (info == null) return;

          final message = utf8.encode(jsonEncode({
            'type': 'TOP_DISCOVERY',
            'name': deviceName,
            'id': deviceId,
            'port': port,
          }));

          discovery?.send(
            message,
            InternetAddress('255.255.255.255'),
            53318,
          );
        },
      );
    } catch (e) {
      if (mounted) {
        setState(() => status = 'اكتشاف الأجهزة غير متاح: $e');
      }
    }
  }

  Future<void> _sendFiles(Peer peer) async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: false,
    );

    if (result == null) return;

    setState(() {
      busy = true;
      status = 'جارٍ الإرسال إلى ${peer.name}';
    });

    for (final item in result.files) {
      final path = item.path;
      if (path == null) continue;

      HttpClient? client;

      try {
        client = HttpClient();

        final request = await client.postUrl(
          Uri.parse('http://${peer.ip}:${peer.port}/upload'),
        );

        request.headers.set(
          'x-file-name',
          Uri.encodeComponent(item.name),
        );

        await request.addStream(File(path).openRead());

        final response = await request.close();

        if (response.statusCode == 200) {
          logs.insert(0, 'تم الإرسال: ${item.name} إلى ${peer.name}');
        } else {
          logs.insert(0, 'فشل إرسال: ${item.name}');
        }

        await response.drain<void>();
      } catch (e) {
        logs.insert(0, 'تعذر إرسال ${item.name}: $e');
      } finally {
        client?.close(force: true);
      }
    }

    if (mounted) {
      setState(() {
        busy = false;
        status = 'انتهى الإرسال';
      });
    }
  }

  Future<void> _rename() async {
    final controller = TextEditingController(text: deviceName);

    final name = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('اسم هذا الجهاز'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'اكتب اسم الجهاز',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              context,
              controller.text.trim(),
            ),
            child: const Text('حفظ'),
          ),
        ],
      ),
    );

    if (name != null && name.isNotEmpty) {
      deviceName = name;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('deviceName', name);

      if (mounted) setState(() {});
    }

    controller.dispose();
  }

  @override
  void dispose() {
    announceTimer?.cancel();
    discovery?.close();
    server?.close(force: true);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text(
            'TOP',
            style: TextStyle(
              fontWeight: FontWeight.w900,
              letterSpacing: 2,
            ),
          ),
          actions: [
            IconButton(
              onPressed: _rename,
              icon: const Icon(Icons.edit),
              tooltip: 'اسم الجهاز',
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                gradient: const LinearGradient(
                  colors: [
                    Color(0xFF6750E8),
                    Color(0xFF9C72E8),
                  ],
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.wifi_tethering,
                    color: Colors.white,
                    size: 38,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'مشاركة قريبة. ببساطة.',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    deviceName,
                    style: const TextStyle(color: Colors.white70),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    status,
                    style: const TextStyle(color: Colors.white),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'الأجهزة القريبة',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => setState(() => peers.clear()),
                  icon: const Icon(Icons.refresh),
                  label: const Text('تحديث'),
                ),
              ],
            ),
            if (peers.isEmpty)
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(20),
                  child: Center(
                    child: Text(
                      'لا توجد أجهزة ظاهرة حاليًا. تأكد أن الأجهزة على شبكة Wi-Fi نفسها.',
                    ),
                  ),
                ),
              ),
            ...peers.map(
              (p) => Card(
                child: ListTile(
                  leading: const CircleAvatar(
                    child: Icon(Icons.devices),
                  ),
                  title: Text(p.name),
                  subtitle: Text(p.ip),
                  trailing: FilledButton(
                    onPressed: busy ? null : () => _sendFiles(p),
                    child: const Text('إرسال'),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 20),
            const Text(
              'النشاط الأخير',
              style: TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.bold,
              ),
            ),
            if (logs.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('لا توجد عمليات بعد'),
              ),
            ...logs.take(20).map(
              (s) => ListTile(
                dense: true,
                leading: const Icon(Icons.history),
                title: Text(s),
              ),
            ),
            const SizedBox(height: 20),
            const Text(
              'ملاحظة: هذه نسخة أولية من TOP. الاستقبال يحفظ الملفات داخل مجلد بيانات التطبيق. التوافق الكامل مع LocalSend والتشفير وشريط تقدم النقل ستضاف لاحقًا.',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
      );
}
