import 'dart:async';
import 'dart:convert';
import 'dart:io'; // Process, Platform, File সব কাজ করবে
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:workmanager/workmanager.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:permission_handler/permission_handler.dart';
import 'credential_storage.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:file_picker/file_picker.dart'; // ✅ File Browser-এর জন্য

// VNC Viewer - flutter_rfb (শুধুমাত্র Web-এ না হলে এবং ব্যাকআপ হিসেবে)
import 'package:flutter_rfb/flutter_rfb.dart';

// ============================================================
// GLOBAL NOTIFICATION PLUGIN
// ============================================================
final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
FlutterLocalNotificationsPlugin();

Future<void> _showSystemNotification(String message) async {
  const AndroidNotificationDetails androidDetails =
  AndroidNotificationDetails(
    'network_channel',
    'Network Alerts',
    channelDescription: 'Notifications when network devices go offline',
    importance: Importance.max,
    priority: Priority.high,
    sound: RawResourceAndroidNotificationSound('alert'),
    icon: 'ic_notification',
  );
  const DarwinNotificationDetails iosDetails = DarwinNotificationDetails();
  const NotificationDetails details = NotificationDetails(
    android: androidDetails,
    iOS: iosDetails,
  );
  await flutterLocalNotificationsPlugin.show(
    0,
    'Network Alert',
    message,
    details,
  );
}

// ============================================================
// SHARED NOTIFICATION LOGIC
// ============================================================
const String STATUS_KEY = 'network_statuses';

Future<void> _processDeviceStatuses(
    List<Map<String, dynamic>> newDevices,
    Map<String, String> oldStatuses,
    SharedPreferences prefs,
    ) async {
  Map<String, String> newStatuses = {};
  for (var d in newDevices) {
    newStatuses[d['host_name']] = d['status'];
  }

  final now = DateTime.now();

  for (var hostName in newStatuses.keys) {
    String newStatus = newStatuses[hostName]!;
    String oldStatus = oldStatuses[hostName] ?? '';
    String alias =
        newDevices.firstWhere((d) => d['host_name'] == hostName)['alias'] ??
            hostName;

    if (oldStatus.isNotEmpty) {
      if (oldStatus != newStatus) {
        if (oldStatus == 'Online' && newStatus == 'Offline') {
          _showSystemNotification('⚠️ $alias is OFFLINE!');
          await prefs.setString('last_notif_time_$hostName', now.toIso8601String());
          await prefs.setString('last_notif_start_$hostName', now.toIso8601String());
        } else if (oldStatus == 'Offline' && newStatus == 'Online') {
          await prefs.remove('last_notif_time_$hostName');
          await prefs.remove('last_notif_start_$hostName');
        }
      } else if (oldStatus == 'Offline' && newStatus == 'Offline') {
        final lastNotifStr = prefs.getString('last_notif_time_$hostName');
        if (lastNotifStr != null) {
          try {
            final lastNotif = DateTime.parse(lastNotifStr);
            if (now.difference(lastNotif).inMinutes >= 30) {
              final startStr = prefs.getString('last_notif_start_$hostName');
              String durationStr = '';
              if (startStr != null) {
                final start = DateTime.parse(startStr);
                final duration = now.difference(start);
                durationStr = ' (Down for ${_formatDuration(duration)})';
              }
              _showSystemNotification('⚠️ $alias is STILL OFFLINE!$durationStr');
              await prefs.setString('last_notif_time_$hostName', now.toIso8601String());
            }
          } catch (e) {
            await prefs.remove('last_notif_time_$hostName');
          }
        }
      }
    }
  }
  await prefs.setString(STATUS_KEY, json.encode(newStatuses));
}

String _formatDuration(Duration d) {
  if (d.inDays > 0) return '${d.inDays}d ${d.inHours % 24}h';
  if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
  if (d.inMinutes > 0) return '${d.inMinutes}m ${d.inSeconds % 60}s';
  return '${d.inSeconds}s';
}

// ============================================================
// BACKGROUND TASK
// ============================================================
@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    if (task == "networkCheckTask") {
      await _checkNetworkDevicesAndNotify();
    }
    return Future.value(true);
  });
}

Future<void> _checkNetworkDevicesAndNotify() async {
  const String baseUrl = 'http://172.16.100.157:8000';
  try {
    final prefs = await SharedPreferences.getInstance();
    final response = await http.get(
      Uri.parse('$baseUrl/api/network_devices'),
      headers: {"bypass-tunnel-reminder": "true"},
    ).timeout(const Duration(seconds: 15));
    if (response.statusCode == 200) {
      List<dynamic> data = json.decode(response.body);
      List<Map<String, dynamic>> newDevices =
      data.map((e) => Map<String, dynamic>.from(e)).toList();

      String? savedStatuses = prefs.getString(STATUS_KEY);
      Map<String, String> oldStatuses = {};
      if (savedStatuses != null) {
        oldStatuses = Map<String, String>.from(json.decode(savedStatuses));
      }
      await _processDeviceStatuses(newDevices, oldStatuses, prefs);
    }
  } catch (e) {
    print('Background check error: $e');
  }
}

// ============================================================
// VNC VIEWER PAGE (cross-platform)
// ============================================================
class VncViewerPage extends StatefulWidget {
  final String host;
  final int port;
  final String defaultPassword;

  const VncViewerPage({
    super.key,
    required this.host,
    this.port = 5900,
    this.defaultPassword = '',
  });

  @override
  State<VncViewerPage> createState() => _VncViewerPageState();
}

class _VncViewerPageState extends State<VncViewerPage> {
  late String _password;
  final TextEditingController _passwordController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _password = widget.defaultPassword;
    // If default password is empty, show dialog (only on non-web)
    if (_password.isEmpty && !kIsWeb) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _showPasswordDialog());
    }
  }

  void _showPasswordDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('VNC Password'),
        content: TextField(
          controller: _passwordController,
          obscureText: true,
          decoration: const InputDecoration(
            hintText: 'Enter VNC password',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              setState(() {
                _password = _passwordController.text;
              });
              Navigator.pop(context);
            },
            child: const Text('Connect'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('VNC: ${widget.host}:${widget.port}'),
        backgroundColor: Colors.indigo,
      ),
      body: kIsWeb
          ? _buildWebVnc()
          : RemoteFrameBufferWidget(
        hostName: widget.host,
        port: widget.port,
        password: _password,
        onError: (error) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('VNC Error: $error'),
              backgroundColor: Colors.red,
            ),
          );
          Future.delayed(const Duration(seconds: 3), () {
            if (mounted) Navigator.pop(context);
          });
        },
      ),
    );
  }

  // ============================================================
  // Web-এর জন্য noVNC (শুধু WebSocket-সক্ষম VNC সার্ভারের জন্য)
  // ============================================================
  Widget _buildWebVnc() {
    // WebSocket URL (ডিফল্ট 5900, তবে অনেক সময় 6080 বা অন্য পোর্ট)
    final String wsUrl = 'ws://${widget.host}:${widget.port}';

    // HTML কন্টেন্ট – noVNC দিয়ে কানেক্ট করার চেষ্টা, এরর দেখাবে
    final String htmlContent = '''
    <!DOCTYPE html>
    <html>
      <head>
        <meta charset="utf-8">
        <title>VNC Viewer</title>
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          body, html { margin:0; padding:0; height:100%; overflow:hidden; background:#1a1a1a; font-family: Arial, sans-serif; color:#fff; }
          #container { width:100%; height:100%; display:flex; flex-direction:column; align-items:center; justify-content:center; }
          #status { position:absolute; top:10px; left:50%; transform:translateX(-50%); background:rgba(0,0,0,0.8); padding:10px 20px; border-radius:6px; z-index:10; font-size:14px; text-align:center; max-width:90%; }
          #canvas-container { width:100%; height:100%; display:flex; align-items:center; justify-content:center; }
          canvas { max-width:100%; max-height:100%; }
          .error-box { background:rgba(255,0,0,0.15); border:1px solid #ff4444; padding:20px; border-radius:8px; max-width:500px; margin:20px; }
          .error-box h3 { color:#ff6666; margin-top:0; }
          .error-box p { font-size:14px; line-height:1.5; color:#ccc; }
          .btn { background:#4CAF50; border:none; color:white; padding:10px 20px; border-radius:4px; cursor:pointer; font-size:14px; margin-top:10px; }
          .btn:hover { background:#45a049; }
        </style>
      </head>
      <body>
        <div id="status">⏳ Connecting to $wsUrl ...</div>
        <div id="container">
          <div id="canvas-container"></div>
          <div id="error-message" style="display:none;" class="error-box">
            <h3>⚠️ VNC WebSocket Error</h3>
            <p>Your VNC server does not support WebSocket connections directly.</p>
            <p>To use VNC on the web, you need to set up a WebSocket proxy like <strong>websockify</strong>.</p>
            <p>Example command: <code>websockify --web /path/to/noVNC 6080 ${widget.host}:${widget.port}</code></p>
            <p>Then use port <strong>6080</strong> (or your chosen port) in the app.</p>
            <button class="btn" onclick="window.history.back()">Go Back</button>
          </div>
        </div>

        <!-- noVNC RFB লাইব্রেরি লোড করুন -->
        <script src="https://cdn.jsdelivr.net/npm/@novnc/noVNC@1.4.0/core/rfb.js"></script>
        <script>
          var statusDiv = document.getElementById('status');
          var container = document.getElementById('canvas-container');
          var errorDiv = document.getElementById('error-message');

          function updateStatus(msg, isError = false) {
            statusDiv.textContent = msg;
            statusDiv.style.background = isError ? 'rgba(255,0,0,0.8)' : 'rgba(0,0,0,0.8)';
          }

          function showError() {
            statusDiv.style.display = 'none';
            errorDiv.style.display = 'block';
          }

          var url = '$wsUrl';
          var password = '${_password}';

          try {
            var rfb = new RFB(container, url, {
              credentials: { password: password }
            });
            rfb.scaleViewport = true;
            rfb.background = '#000000';

            rfb.addEventListener('connect', function(e) {
              updateStatus('✅ Connected to ${widget.host}:${widget.port}');
            });

            rfb.addEventListener('disconnect', function(e) {
              var reason = e.detail.reason || 'Unknown';
              updateStatus('❌ Disconnected: ' + reason, true);
              showError();
            });

            rfb.addEventListener('error', function(e) {
              var detail = e.detail || 'Connection error';
              updateStatus('⚠️ Error: ' + detail, true);
              showError();
            });

            rfb.addEventListener('websocket-error', function(e) {
              updateStatus('⚠️ WebSocket error - VNC server may not support WebSocket.', true);
              showError();
            });

          } catch (err) {
            updateStatus('❌ Failed to initialize: ' + err.message, true);
            showError();
          }
        </script>
      </body>
    </html>
    ''';

    return InAppWebView(
      initialData: InAppWebViewInitialData(data: htmlContent),
      initialOptions: InAppWebViewGroupOptions(
        crossPlatform: InAppWebViewOptions(
          javaScriptEnabled: true,
          useOnLoadResource: true,
        ),
      ),
      onLoadError: (controller, url, code, message) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('WebView error: $message (code $code)'),
            backgroundColor: Colors.red,
          ),
        );
      },
    );
  }
}

// ============================================================
// MAIN
// ============================================================
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const AndroidInitializationSettings androidSettings =
  AndroidInitializationSettings('@mipmap/ic_launcher');
  const DarwinInitializationSettings iosSettings =
  DarwinInitializationSettings();
  const InitializationSettings initSettings = InitializationSettings(
    android: androidSettings,
    iOS: iosSettings,
  );
  await flutterLocalNotificationsPlugin.initialize(initSettings);

  const AndroidNotificationChannel channel = AndroidNotificationChannel(
    'network_channel',
    'Network Alerts',
    description: 'Notifications when network devices go offline',
    importance: Importance.max,
    sound: RawResourceAndroidNotificationSound('alert'),
  );
  await flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<
      AndroidFlutterLocalNotificationsPlugin>()?.createNotificationChannel(channel);

  if (!kIsWeb && Platform.isAndroid) {
    final status = await Permission.notification.status;
    if (!status.isGranted) {
      await Permission.notification.request();
    }
  }
  await CredentialStorage.initializeDefaultCredentials();

  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
    await Workmanager().initialize(
      callbackDispatcher,
      isInDebugMode: true,
    );
    await Workmanager().registerPeriodicTask(
      "networkCheck",
      "networkCheckTask",
      frequency: const Duration(minutes: 30),
    );
  }

  runApp(const NetworkMonitorApp());
}

// ============================================================
// APP ROOT
// ============================================================
class NetworkMonitorApp extends StatelessWidget {
  const NetworkMonitorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Network Monitor',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
        scaffoldBackgroundColor: Colors.grey.shade50,
      ),
      home: const MainDashboard(),
    );
  }
}

// ============================================================
// DASHBOARD WITH TABS
// ============================================================
class MainDashboard extends StatefulWidget {
  const MainDashboard({super.key});

  @override
  State<MainDashboard> createState() => _MainDashboardState();
}

class _MainDashboardState extends State<MainDashboard>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const Icon(Icons.network_wifi, color: Colors.white, size: 28),
            const SizedBox(width: 10),
            const Text(
              'LIVE NETWORK MONITOR',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 18,
                letterSpacing: 1.2,
                shadows: [Shadow(blurRadius: 6, color: Colors.black26)],
              ),
            ),
          ],
        ),
        backgroundColor: Colors.transparent,
        flexibleSpace: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF1A237E), Color(0xFF0D47A1)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
        ),
        elevation: 6,
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: Colors.yellow.shade300,
          indicatorWeight: 4,
          labelColor: Colors.white,
          unselectedLabelColor: Colors.white70,
          labelStyle: const TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 16,
            letterSpacing: 0.5,
          ),
          unselectedLabelStyle: const TextStyle(
            fontWeight: FontWeight.w600,
            fontSize: 14,
          ),
          tabs: const [
            Tab(icon: Icon(Icons.person, size: 24), text: 'User PCs'),
            Tab(icon: Icon(Icons.devices, size: 24), text: 'Network Devices'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: const [
          UserPcTab(),
          NetworkDevicesTab(),
        ],
      ),
    );
  }
}

// ============================================================
// TAB 1: USER PCs (with VNC integrated)
// ============================================================
class UserPcTab extends StatefulWidget {
  const UserPcTab({super.key});

  @override
  State<UserPcTab> createState() => _UserPcTabState();
}

class _UserPcTabState extends State<UserPcTab> {
  List<Map<String, dynamic>> _allDevices = [];
  List<Map<String, dynamic>> _filteredDevices = [];
  List<String> _units = [];
  String? _selectedUnit;
  bool _isLoading = false;
  String _message = '';
  bool _isUsingCache = false;
  DateTime? _lastUpdateTime;

  final TextEditingController _searchController = TextEditingController();
  String _selectedFilter = 'All';

  final String baseUrl = 'http://172.16.100.157:8000';
  static const String UNIT_LIST_KEY = 'units_list';
  static const String SELECTED_UNIT_KEY = 'selected_unit';
  static const String DEVICES_PREFIX = 'devices_data_';
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    _loadLocalData();
    _searchController.addListener(_applySearchAndFilter);
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (timer) {
      if (_selectedUnit != null) _silentRefresh();
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadLocalData() async {
    setState(() {
      _isLoading = true;
      _message = '';
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedUnits = prefs.getStringList(UNIT_LIST_KEY);
      final savedSelected = prefs.getString(SELECTED_UNIT_KEY);

      if (savedUnits != null && savedUnits.isNotEmpty) {
        setState(() {
          _units = savedUnits;
          _selectedUnit = savedSelected ?? _units[0];
        });
        await _loadCachedDevices(_selectedUnit!);
        setState(() => _isLoading = false);
        _silentRefresh();
      } else {
        await _fetchUnits();
      }
    } catch (e) {
      setState(() {
        _isLoading = false;
        _message = 'Error loading data';
      });
      await _fetchUnits();
    }
  }

  Future<void> _loadCachedDevices(String unit) async {
    final prefs = await SharedPreferences.getInstance();
    final key = DEVICES_PREFIX + unit;
    final String? cached = prefs.getString(key);
    if (cached != null) {
      List<dynamic> decoded = json.decode(cached);
      setState(() {
        _allDevices = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
        _applySearchAndFilter();
        _isUsingCache = true;
        String? timeStr = prefs.getString('${key}_time');
        if (timeStr != null) {
          _lastUpdateTime = DateTime.parse(timeStr);
        } else {
          _lastUpdateTime = DateTime.now();
        }
        _message = '';
      });
    } else {
      setState(() {
        _allDevices = [];
        _filteredDevices = [];
        _isUsingCache = false;
        _lastUpdateTime = null;
        _message = 'No cached data for this unit';
      });
    }
  }

  Future<void> _saveCachedDevices(String unit, List<Map<String, dynamic>> devices) async {
    final prefs = await SharedPreferences.getInstance();
    final key = DEVICES_PREFIX + unit;
    await prefs.setString(key, json.encode(devices));
    await prefs.setString('${key}_time', DateTime.now().toIso8601String());
    setState(() {
      _isUsingCache = false;
      _lastUpdateTime = DateTime.now();
    });
  }

  Future<void> _clearCache() async {
    if (_selectedUnit == null) return;
    final prefs = await SharedPreferences.getInstance();
    final key = DEVICES_PREFIX + _selectedUnit!;
    await prefs.remove(key);
    await prefs.remove('${key}_time');
    setState(() {
      _allDevices = [];
      _filteredDevices = [];
      _isUsingCache = false;
      _lastUpdateTime = null;
      _message = 'Cache cleared. Tap refresh to reload.';
    });
  }

  Future<void> _fetchUnits() async {
    setState(() {
      _isLoading = true;
      _message = '';
    });
    try {
      final response = await http.get(Uri.parse('$baseUrl/api/units'),
          headers: {"bypass-tunnel-reminder": "true", "User-Agent": "Flutter-App"});
      if (response.statusCode == 200) {
        List<dynamic> data = json.decode(response.body);
        setState(() {
          _units = data.map((e) => e.toString()).toList();
          if (_units.isNotEmpty) {
            _selectedUnit = _units[0];
          }
        });
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(UNIT_LIST_KEY, _units);
        if (_selectedUnit != null) {
          await prefs.setString(SELECTED_UNIT_KEY, _selectedUnit!);
          await _loadCachedDevices(_selectedUnit!);
          _fetchDeviceStatus(_selectedUnit!);
        } else {
          setState(() => _isLoading = false);
        }
      } else {
        setState(() {
          _isLoading = false;
          _message = 'Server error: ${response.statusCode}';
        });
      }
    } catch (e) {
      setState(() {
        _isLoading = false;
        _message = 'Connection error';
      });
    }
  }

  Future<void> _fetchDeviceStatus(String unitName) async {
    setState(() {
      _isLoading = true;
      _message = '';
    });
    await _performFetch(unitName, showError: false);
    setState(() => _isLoading = false);
  }

  Future<void> _silentRefresh() async {
    if (_selectedUnit == null) return;
    await _performFetch(_selectedUnit!, showError: false);
  }

  Future<void> _performFetch(String unitName, {required bool showError}) async {
    try {
      final response = await http.get(Uri.parse('$baseUrl/api/devices?unit=$unitName'),
          headers: {"bypass-tunnel-reminder": "true", "User-Agent": "Flutter-App"}).timeout(const Duration(seconds: 15));
      if (response.statusCode == 200) {
        List<dynamic> data = json.decode(response.body);
        List<Map<String, dynamic>> devices = data.map((e) => Map<String, dynamic>.from(e)).toList();
        setState(() {
          _allDevices = devices;
          _applySearchAndFilter();
          _isUsingCache = false;
          _lastUpdateTime = DateTime.now();
          _message = '';
        });
        await _saveCachedDevices(unitName, devices);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(UNIT_LIST_KEY, _units);
        if (_selectedUnit != null) await prefs.setString(SELECTED_UNIT_KEY, _selectedUnit!);
      } else {
        if (showError) {
          setState(() => _message = 'Failed to refresh');
        }
        if (_allDevices.isEmpty) {
          setState(() => _message = 'No data available from server');
        }
      }
    } catch (e) {
      if (showError) {
        setState(() => _message = 'Network issue');
      }
      if (_allDevices.isEmpty) {
        setState(() => _message = 'No data available');
      }
    }
  }

  void _applySearchAndFilter() {
    String query = _searchController.text.toLowerCase().trim();
    setState(() {
      _filteredDevices = _allDevices.where((device) {
        bool matchesSearch = query.isEmpty ||
            (device['name'] ?? '').toString().toLowerCase().contains(query) ||
            (device['login'] ?? '').toString().toLowerCase().contains(query) ||
            (device['pc'] ?? '').toString().toLowerCase().contains(query) ||
            (device['ip'] ?? '').toString().toLowerCase().contains(query) ||
            (device['phone'] ?? '').toString().toLowerCase().contains(query);
        bool matchesFilter = true;
        String status = (device['status'] ?? 'No IP').toString();
        if (_selectedFilter == 'Online') matchesFilter = status == 'Online';
        else if (_selectedFilter == 'Offline') matchesFilter = status == 'Offline';
        else if (_selectedFilter == 'No IP') matchesFilter = status == 'No IP';
        return matchesSearch && matchesFilter;
      }).toList();
    });
  }

  int _getDeviceCount(String type) {
    if (_allDevices.isEmpty) return 0;
    if (type == 'Total') return _allDevices.length;
    if (type == 'Online') return _allDevices.where((d) => d['status'] == 'Online').length;
    if (type == 'Offline') return _allDevices.where((d) => d['status'] == 'Offline').length;
    if (type == 'No IP') return _allDevices.where((d) => d['status'] == 'No IP').length;
    return 0;
  }

  // ============================================================
  // VNC Launch – সবার আগে External Viewer চেষ্টা করবে
  // ============================================================
  void _showVncPasswordDialog(String ip, String name) {
    // ✅ Windows: সরাসরি .exe ফাইল খুঁজে চালান
    if (Platform.isWindows) {
      _launchWindowsVnc(ip);
      return;
    }

    // ✅ Android / iOS: vnc:// URI স্কিম ব্যবহার করুন
    if (Platform.isAndroid || Platform.isIOS) {
      _launchMobileVnc(ip);
      return;
    }

    // ❗ macOS, Linux, Web ইত্যাদির জন্য Embedded Viewer (বিকল্প)
    final TextEditingController passwordController = TextEditingController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text('VNC Password for $name'),
        content: TextField(
          controller: passwordController,
          obscureText: true,
          decoration: const InputDecoration(
            hintText: 'Enter VNC password',
            border: OutlineInputBorder(),
          ),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => VncViewerPage(
                    host: ip,
                    port: 5900,
                    defaultPassword: passwordController.text,
                  ),
                ),
              );
            },
            child: const Text('Connect'),
          ),
        ],
      ),
    );
  }

  /// 🔥 Windows-এ VNC Viewer খোঁজা ও চালানো (reg query + where)
  Future<void> _launchWindowsVnc(String ip) async {
    String? foundPath;

    // ১. অ্যাপের নিজের ফোল্ডারে vncviewer.exe খুঁজুন (বান্ডেল)
    try {
      String appDir = Platform.resolvedExecutable;
      appDir = appDir.substring(0, appDir.lastIndexOf(Platform.pathSeparator));
      String bundledPath = '$appDir\\vncviewer.exe';
      if (await File(bundledPath).exists()) {
        foundPath = bundledPath;
        print('✅ বান্ডেল ফাইল পেয়েছি: $foundPath');
      }
    } catch (e) {}

    // ২. কমন পাথে খুঁজুন
    if (foundPath == null) {
      final List<String> commonPaths = [
        r'C:\Program Files\RealVNC\VNC Viewer\vncviewer.exe',
        r'C:\Program Files (x86)\RealVNC\VNC Viewer\vncviewer.exe',
        r'C:\Program Files\uvnc bvba\UltraVNC\vncviewer.exe',
        r'C:\Program Files (x86)\uvnc bvba\UltraVNC\vncviewer.exe',
        r'C:\Program Files\TightVNC\tvnviewer.exe',
        r'C:\Program Files\RealVNC\vncviewer.exe',
        r'C:\Program Files (x86)\RealVNC\vncviewer.exe',
      ];
      for (var path in commonPaths) {
        if (await File(path).exists()) {
          foundPath = path;
          print('✅ কমন পাথে পেয়েছি: $foundPath');
          break;
        }
      }
    }

    // ৩. Windows Registry থেকে RealVNC-এর পাথ বের করুন (reg query ব্যবহার করে)
    if (foundPath == null) {
      try {
        // RealVNC সাধারণত HKEY_LOCAL_MACHINE\SOFTWARE\RealVNC\vncviewer এ থাকে
        final result = await Process.run(
          'reg',
          ['query', r'HKEY_LOCAL_MACHINE\SOFTWARE\RealVNC\vncviewer', '/v', 'InstallDir'],
          runInShell: true,
        );
        if (result.exitCode == 0) {
          final output = result.stdout.toString();
          // আউটপুট থেকে পাথ বের করা
          final lines = output.split('\n');
          for (var line in lines) {
            if (line.trim().startsWith('InstallDir')) {
              // লাইনটি এরকম: "    InstallDir    REG_SZ    C:\Program Files\RealVNC\VNC Viewer"
              final parts = line.split('REG_SZ');
              if (parts.length > 1) {
                String path = parts[1].trim();
                // path শেষে কোনো স্পেস বা carriage return থাকলে মুছে ফেলি
                path = path.replaceAll('\r', '').trim();
                final exePath = '$path\\vncviewer.exe';
                if (await File(exePath).exists()) {
                  foundPath = exePath;
                  print('✅ রেজিস্ট্রি থেকে পেয়েছি: $foundPath');
                }
              }
            }
          }
        }
      } catch (e) {
        print('⚠️ রেজিস্ট্রি পড়তে সমস্যা: $e');
      }
    }

    // ৪. 'where' কমান্ড দিয়ে সিস্টেমে সার্চ
    if (foundPath == null) {
      try {
        final result = await Process.run('where', ['vncviewer'], runInShell: true);
        if (result.exitCode == 0 && result.stdout.toString().isNotEmpty) {
          foundPath = result.stdout.toString().split('\n').first.trim();
          print('✅ where কমান্ড থেকে পেয়েছি: $foundPath');
        }
      } catch (e) {
        print('⚠️ where কমান্ড ব্যর্থ: $e');
      }
    }

    // ৫. পাওয়া গেলে চালান
    if (foundPath != null) {
      try {
        print('🚀 চালানো হচ্ছে: $foundPath $ip');
        ProcessResult result = await Process.run(foundPath, [ip], runInShell: true);
        if (result.exitCode == 0) {
          print('✅ সফলভাবে চালু হয়েছে');
          return;
        } else {
          // UltraVNC-এর জন্য -connect
          result = await Process.run(foundPath, ['-connect', ip], runInShell: true);
          if (result.exitCode == 0) {
            print('✅ -connect দিয়ে সফল');
            return;
          }
        }
      } catch (e) {
        print('⚠️ চালাতে সমস্যা: $e');
      }
    }

    // ৬. না পেলে Install Dialog
    if (mounted) {
      _showInstallDialog(ip);
    }
  }

  /// Android / iOS-এ vnc:// URI স্কিম ব্যবহার করে RealVNC অ্যাপ খোলা
  Future<void> _launchMobileVnc(String ip) async {
    try {
      final Uri vncUri = Uri.parse('vnc://$ip:5900');
      bool launched = await launchUrl(vncUri, mode: LaunchMode.externalApplication);
      if (launched) {
        print('✅ Mobile VNC launched for $ip');
        return;
      }
    } catch (e) {
      print('⚠️ URI launch failed: $e');
    }

    // অ্যাপ না থাকলে Install Dialog
    if (mounted) {
      _showInstallDialog(ip);
    }
  }

  /// Install Dialog (Browse সহ) – সঠিক FilePicker ব্যবহার
  void _showInstallDialog(String ip) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('VNC Viewer Required'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'VNC Viewer not found on this device.\n\n'
                  'If you have it installed, click "Browse" to locate vncviewer.exe.\n'
                  'Otherwise, download and install it.',
            ),
            const SizedBox(height: 12),
            ElevatedButton.icon(
              onPressed: () async {
                // ✅ FilePicker-এর সঠিক মেথড
                FilePickerResult? result = await FilePicker.platform.pickFiles(
                  dialogTitle: 'Select vncviewer.exe',
                  type: FileType.custom,
                  allowedExtensions: ['exe'],
                  allowMultiple: false,
                );
                if (result != null && result.files.single.path != null) {
                  String selectedPath = result.files.single.path!;
                  if (selectedPath.toLowerCase().contains('vncviewer')) {
                    try {
                      ProcessResult processResult = await Process.run(selectedPath, [ip], runInShell: true);
                      if (processResult.exitCode == 0) {
                        Navigator.pop(context);
                        return;
                      } else {
                        processResult = await Process.run(selectedPath, ['-connect', ip], runInShell: true);
                        if (processResult.exitCode == 0) {
                          Navigator.pop(context);
                          return;
                        }
                      }
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Failed to launch selected file'), backgroundColor: Colors.red),
                      );
                    } catch (e) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
                      );
                    }
                  } else {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Please select a valid vncviewer.exe'), backgroundColor: Colors.orange),
                    );
                  }
                }
              },
              icon: const Icon(Icons.folder_open),
              label: const Text('Browse Manually...'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          if (Platform.isWindows)
            TextButton(
              onPressed: () async {
                await launchUrl(
                  Uri.parse('https://www.realvnc.com/en/connect/download/viewer/'),
                  mode: LaunchMode.externalApplication,
                );
              },
              child: const Text('Download RealVNC'),
            ),
          if (Platform.isAndroid)
            TextButton(
              onPressed: () async {
                await launchUrl(
                  Uri.parse('market://details?id=com.realvnc.viewer.android'),
                  mode: LaunchMode.externalApplication,
                );
              },
              child: const Text('Install from Play Store'),
            ),
          if (Platform.isIOS)
            TextButton(
              onPressed: () async {
                await launchUrl(
                  Uri.parse('https://apps.apple.com/app/realvnc-viewer/id1144238007'),
                  mode: LaunchMode.externalApplication,
                );
              },
              child: const Text('Install from App Store'),
            ),
        ],
      ),
    );
  }

  // ============================================================
  // EDIT/DELETE FUNCTIONS
  // ============================================================
  void _showEditDialog(Map<String, dynamic> device) {
    final TextEditingController nameCtrl = TextEditingController(text: device['name']);
    final TextEditingController loginCtrl = TextEditingController(text: device['login']);
    final TextEditingController pcCtrl = TextEditingController(text: device['pc']);
    final TextEditingController ipCtrl = TextEditingController(text: device['ip']);
    final TextEditingController phoneCtrl = TextEditingController(text: device['phone']);

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit Device'),
        content: SingleChildScrollView(
          child: Column(
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: 'User Name')),
              TextField(controller: loginCtrl, decoration: const InputDecoration(labelText: 'Login Name')),
              TextField(controller: pcCtrl, decoration: const InputDecoration(labelText: 'Computer Name')),
              TextField(controller: ipCtrl, decoration: const InputDecoration(labelText: 'IP Address')),
              TextField(controller: phoneCtrl, decoration: const InputDecoration(labelText: 'IP Phone')),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () async {
              final updated = {
                'id': device['id'],
                'unit': _selectedUnit,
                'name': nameCtrl.text,
                'login': loginCtrl.text,
                'pc': pcCtrl.text,
                'ip': ipCtrl.text,
                'phone': phoneCtrl.text,
              };
              try {
                final response = await http.post(
                  Uri.parse('$baseUrl/api/update'),
                  headers: {'Content-Type': 'application/json'},
                  body: json.encode(updated),
                );
                if (response.statusCode == 200) {
                  Navigator.pop(context);
                  _showMessage('✅ Update successful', isError: false);
                  await _silentRefresh();
                } else {
                  _showMessage('Update failed');
                }
              } catch (e) {
                _showMessage('Update failed');
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  void _confirmDelete(Map<String, dynamic> device) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Device'),
        content: Text('Are you sure you want to delete "${device['name']}"?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () async {
              try {
                final response = await http.post(
                  Uri.parse('$baseUrl/api/delete'),
                  headers: {'Content-Type': 'application/json'},
                  body: json.encode({'id': device['id'], 'unit': _selectedUnit}),
                );
                if (response.statusCode == 200) {
                  Navigator.pop(context);
                  _showMessage('🗑️ Deleted successfully', isError: false);
                  await _silentRefresh();
                } else {
                  _showMessage('Delete failed');
                }
              } catch (e) {
                _showMessage('Delete failed');
              }
            },
            child: const Text('Delete', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _showMessage(String message, {bool isError = true}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.redAccent : Colors.green,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // Unit selector
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.indigo.shade50,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.indigo.shade200),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Row(children: [Icon(Icons.insert_drive_file_outlined, color: Colors.indigo), SizedBox(width: 8), Text('Select File:', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.indigo))]),
                DropdownButton<String>(
                  value: _selectedUnit,
                  icon: const Icon(Icons.arrow_drop_down, color: Colors.indigo),
                  underline: Container(),
                  style: const TextStyle(color: Colors.indigo, fontWeight: FontWeight.bold),
                  onChanged: (String? newValue) {
                    if (newValue != null) {
                      setState(() {
                        _selectedUnit = newValue;
                        _selectedFilter = 'All';
                        _message = '';
                        _loadCachedDevices(newValue);
                        _fetchDeviceStatus(newValue);
                      });
                    }
                  },
                  items: [
                    ..._units.map<DropdownMenuItem<String>>((String value) => DropdownMenuItem<String>(value: value, child: Text(value))).toList(),
                    const DropdownMenuItem<String>(
                      value: '__separator__',
                      enabled: false,
                      child: Divider(),
                    ),
                    DropdownMenuItem<String>(
                      value: '__clear_cache__',
                      child: Row(
                        children: const [
                          Icon(Icons.delete_outline, size: 18, color: Colors.red),
                          SizedBox(width: 8),
                          Text('Clear Cache for this unit', style: TextStyle(color: Colors.red)),
                        ],
                      ),
                      onTap: () => _clearCache(),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        // Stats
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(children: [
            _buildStatCard('TOTAL', _getDeviceCount('Total'), Colors.indigo, 'All'),
            _buildStatCard('ONLINE', _getDeviceCount('Online'), Colors.green, 'Online'),
            _buildStatCard('OFFLINE', _getDeviceCount('Offline'), Colors.red, 'Offline'),
            _buildStatCard('NO IP', _getDeviceCount('No IP'), Colors.orange, 'No IP'),
          ]),
        ),
        // Search
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Container(
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(30),
                boxShadow: [BoxShadow(color: Colors.grey.withOpacity(0.1), blurRadius: 4, offset: const Offset(0, 2))]),
            child: TextField(
              controller: _searchController,
              decoration: InputDecoration(
                hintText: 'Search User, Login, PC, IP, Phone...',
                prefixIcon: const Icon(Icons.search, color: Colors.indigo),
                suffixIcon: _searchController.text.isNotEmpty ? IconButton(icon: const Icon(Icons.clear), onPressed: () => _searchController.clear()) : null,
                filled: true, fillColor: Colors.transparent, contentPadding: const EdgeInsets.symmetric(vertical: 10),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(30), borderSide: BorderSide.none),
              ),
            ),
          ),
        ),
        // Cache warning
        if (_isUsingCache && _filteredDevices.isNotEmpty)
          Container(
            padding: const EdgeInsets.all(8),
            margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.amber.shade100,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(Icons.warning_amber, color: Colors.amber.shade800),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Using cached data – may be outdated. Last updated: ${_lastUpdateTime != null ? _formatTime(_lastUpdateTime!) : 'unknown'}',
                    style: TextStyle(color: Colors.amber.shade800, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        // Device list
        Expanded(
          child: _isLoading
              ? const Center(child: CircularProgressIndicator())
              : _filteredDevices.isEmpty
              ? Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.info_outline, size: 48, color: Colors.grey),
                const SizedBox(height: 8),
                Text(
                  _message.isNotEmpty ? _message : 'No devices found',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 16),
                  textAlign: TextAlign.center,
                ),
                if (_message.contains('Cache cleared') || _message.contains('No cached data'))
                  ElevatedButton(
                    onPressed: () {
                      if (_selectedUnit != null) _fetchDeviceStatus(_selectedUnit!);
                    },
                    child: const Text('Refresh Now'),
                  ),
              ],
            ),
          )
              : ListView.builder(
            padding: const EdgeInsets.all(8),
            itemCount: _filteredDevices.length,
            itemBuilder: (context, index) {
              final device = _filteredDevices[index];
              final String name = (device['name'] ?? 'Unknown').toString();
              final String ip = (device['ip'] ?? '').toString();
              final String status = (device['status'] ?? 'No IP').toString();
              final String login = (device['login'] ?? '-').toString();
              final String pc = (device['pc'] ?? '-').toString();
              final String phone = (device['phone'] ?? '-').toString();
              Color statusColor = status == "Online" ? Colors.green.shade600 : (status == "No IP" ? Colors.orange : Colors.red.shade600);
              return Card(
                margin: const EdgeInsets.symmetric(vertical: 4),
                elevation: 2,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                child: ExpansionTile(
                  leading: CircleAvatar(
                    backgroundColor: Colors.indigo.shade50,
                    child: Text('${index + 1}', style: const TextStyle(color: Colors.indigo, fontSize: 12, fontWeight: FontWeight.bold)),
                  ),
                  title: Text(name, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                  subtitle: Text('IP: ${ip.isNotEmpty ? ip : "No IP"}', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  trailing: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(color: statusColor.withOpacity(0.1), borderRadius: BorderRadius.circular(6)),
                    child: Text(status, style: TextStyle(color: statusColor, fontWeight: FontWeight.bold, fontSize: 11)),
                  ),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Column(
                        children: [
                          const Divider(),
                          Row(children: [
                            _buildDetailRow(Icons.person_outline, 'Login:', login),
                            _buildDetailRow(Icons.computer, 'PC:', pc),
                          ]),
                          const SizedBox(height: 8),
                          Row(children: [
                            _buildDetailRow(Icons.phone_in_talk, 'IP Phone:', phone),
                            Expanded(child: Container()),
                          ]),
                          const SizedBox(height: 12),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              // VNC BUTTON
                              ElevatedButton.icon(
                                onPressed: () => _showVncPasswordDialog(ip, name),
                                icon: const Icon(Icons.visibility, size: 16),
                                label: const Text('VNC'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.indigo.shade100,
                                  foregroundColor: Colors.indigo.shade800,
                                  minimumSize: const Size(70, 32),
                                ),
                              ),
                              ElevatedButton.icon(
                                onPressed: () => _showEditDialog(device),
                                icon: const Icon(Icons.edit, size: 16),
                                label: const Text('Edit'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.amber.shade100,
                                  foregroundColor: Colors.amber.shade800,
                                  minimumSize: const Size(70, 32),
                                ),
                              ),
                              ElevatedButton.icon(
                                onPressed: () => _confirmDelete(device),
                                icon: const Icon(Icons.delete, size: 16),
                                label: const Text('Delete'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.red.shade100,
                                  foregroundColor: Colors.red.shade800,
                                  minimumSize: const Size(70, 32),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  String _formatTime(DateTime dt) {
    return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  Widget _buildStatCard(String title, int count, Color color, String filterType) {
    bool isCurrentFilter = _selectedFilter == filterType;
    return Expanded(
      child: GestureDetector(
        onTap: () { setState(() { _selectedFilter = filterType; _applySearchAndFilter(); }); },
        child: Card(
          elevation: isCurrentFilter ? 4 : 1,
          color: isCurrentFilter ? color.withOpacity(0.05) : Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: BorderSide(color: isCurrentFilter ? color : Colors.transparent, width: 1.5)),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              children: [
                Text(title, style: TextStyle(fontSize: 9, color: isCurrentFilter ? color : Colors.grey.shade600, fontWeight: FontWeight.bold)),
                Text('$count', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: color)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDetailRow(IconData icon, String label, String value) {
    return Expanded(
      child: Row(
        children: [
          Icon(icon, size: 14, color: Colors.grey.shade600),
          const SizedBox(width: 4),
          Column(crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(fontSize: 10, color: Colors.grey.shade600)),
                Text(value, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
              ]),
        ],
      ),
    );
  }
}

// ============================================================
// TAB 2: NETWORK DEVICES (unchanged)
// ============================================================
class NetworkDevicesTab extends StatefulWidget {
  const NetworkDevicesTab({super.key});

  @override
  State<NetworkDevicesTab> createState() => _NetworkDevicesTabState();
}

class _NetworkDevicesTabState extends State<NetworkDevicesTab> {
  List<Map<String, dynamic>> _devices = [];
  List<Map<String, dynamic>> _filteredDevices = [];
  bool _isLoading = false;
  final String baseUrl = 'http://172.16.100.157:8000';
  Timer? _refreshTimer;

  Map<String, String> _previousStatuses = {};
  List<Map<String, dynamic>> _downtimeHistory = [];
  String _selectedGroup = 'All';
  String _selectedStatus = 'All';

  final TextEditingController _searchController = TextEditingController();

  static const String CACHE_DEVICES_KEY = 'network_devices_cache';
  static const String DOWNTIME_HISTORY_KEY = 'downtime_history';

  // ============================================================
  // DOWNTIME HISTORY
  // ============================================================
  Future<void> _loadDowntimeHistory() async {
    final prefs = await SharedPreferences.getInstance();
    String? historyJson = prefs.getString(DOWNTIME_HISTORY_KEY);
    if (historyJson != null) {
      List<dynamic> decoded = json.decode(historyJson);
      setState(() {
        _downtimeHistory = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
      });
    }
  }

  Future<void> _saveDowntimeHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DOWNTIME_HISTORY_KEY, json.encode(_downtimeHistory));
  }

  void _addDowntimeEvent(String hostName, String alias, String oldStatus, String newStatus) {
    final now = DateTime.now().toIso8601String();
    if (oldStatus == 'Online' && newStatus == 'Offline') {
      _downtimeHistory.add({
        'hostName': hostName,
        'alias': alias,
        'startTime': now,
        'endTime': null,
        'duration': null,
      });
      _saveDowntimeHistory();
    } else if (oldStatus == 'Offline' && newStatus == 'Online') {
      int idx = _downtimeHistory.lastIndexWhere((e) =>
      e['hostName'] == hostName && e['endTime'] == null);
      if (idx != -1) {
        _downtimeHistory[idx]['endTime'] = now;
        final start = DateTime.parse(_downtimeHistory[idx]['startTime']);
        final end = DateTime.parse(now);
        final duration = end.difference(start);
        _downtimeHistory[idx]['duration'] = duration.inSeconds;
        _saveDowntimeHistory();
      }
    }
  }

  List<Map<String, dynamic>> _getDeviceHistory(String hostName) {
    return _downtimeHistory.where((e) => e['hostName'] == hostName).toList();
  }

  void _showDeviceHistoryDialog(String hostName, String alias) {
    final history = _getDeviceHistory(hostName);
    if (history.isEmpty) {
      _showErrorSnackBar('No downtime history for this device.');
      return;
    }
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Downtime History – $alias'),
        content: Container(
          width: double.maxFinite,
          height: 350,
          child: ListView.builder(
            itemCount: history.length,
            itemBuilder: (context, index) {
              final entry = history[index];
              final start = DateTime.parse(entry['startTime']);
              final end = entry['endTime'] != null
                  ? DateTime.parse(entry['endTime'])
                  : null;
              final duration = entry['duration'] != null
                  ? Duration(seconds: entry['duration'])
                  : null;

              String statusText;
              if (end == null) {
                statusText = '🔴 Ongoing (since ${_formatTime(start)})';
              } else {
                statusText =
                '⬆️ Up at ${_formatTime(end)} (Down: ${_formatDuration(duration!)})';
              }
              return ListTile(
                dense: true,
                leading: Icon(
                  end == null ? Icons.power_off : Icons.power_settings_new,
                  color: end == null ? Colors.red : Colors.green,
                ),
                title: Text(_formatTime(start)),
                subtitle: Text(statusText),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  String _formatTime(DateTime dt) {
    return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  // ============================================================
  // CACHE METHODS
  // ============================================================
  Future<void> _loadCachedData() async {
    final prefs = await SharedPreferences.getInstance();
    String? cachedDevices = prefs.getString(CACHE_DEVICES_KEY);
    if (cachedDevices != null) {
      List<dynamic> decoded = json.decode(cachedDevices);
      setState(() {
        _devices = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
        _applyFilters();
      });
    }
    String? savedStatuses = prefs.getString(STATUS_KEY);
    if (savedStatuses != null) {
      _previousStatuses = Map<String, String>.from(json.decode(savedStatuses));
    }
  }

  Future<void> _saveCachedData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(CACHE_DEVICES_KEY, json.encode(_devices));
    await prefs.setString(STATUS_KEY, json.encode(_previousStatuses));
  }

  // ============================================================
  // FETCH METHODS
  // ============================================================
  @override
  void initState() {
    super.initState();
    _loadCachedData();
    _loadDowntimeHistory();
    _fetchNetworkDevices();
    _searchController.addListener(_applyFilters);
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (timer) {
      _silentRefresh();
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _fetchNetworkDevices() async {
    setState(() => _isLoading = true);
    await _performFetch(showError: true);
    setState(() => _isLoading = false);
  }

  Future<void> _silentRefresh() async {
    await _performFetch(showError: false);
  }

  Future<void> _performFetch({required bool showError}) async {
    try {
      final response = await http.get(
        Uri.parse('$baseUrl/api/network_devices'),
        headers: {"bypass-tunnel-reminder": "true", "User-Agent": "Flutter-App"},
      ).timeout(const Duration(seconds: 15));
      if (response.statusCode == 200) {
        List<dynamic> data = json.decode(response.body);
        List<Map<String, dynamic>> newDevices = data.map((e) => Map<String, dynamic>.from(e)).toList();

        final prefs = await SharedPreferences.getInstance();
        String? savedStatuses = prefs.getString(STATUS_KEY);
        Map<String, String> oldStatuses = {};
        if (savedStatuses != null) {
          oldStatuses = Map<String, String>.from(json.decode(savedStatuses));
        }

        await _processDeviceStatuses(newDevices, oldStatuses, prefs);

        _previousStatuses = {};
        for (var d in newDevices) {
          _previousStatuses[d['host_name']] = d['status'];
        }

        setState(() {
          _devices = newDevices;
          _applyFilters();
        });
        await _saveCachedData();
      } else {
        if (showError) _showErrorSnackBar('Failed to fetch network devices');
      }
    } catch (e) {
      print('Network fetch error: $e');
      if (showError) _showErrorSnackBar('Connection error');
    }
  }

  // ============================================================
  // PING SINGLE DEVICE
  // ============================================================
  Future<void> _pingDevice(String ip, String alias) async {
    if (ip.isEmpty) {
      _showErrorSnackBar('No IP address to ping');
      return;
    }
    try {
      final response = await http.get(
        Uri.parse('$baseUrl/api/ping?ip=$ip'),
        headers: {"bypass-tunnel-reminder": "true"},
      ).timeout(const Duration(seconds: 5));
      if (response.statusCode == 200) {
        final result = json.decode(response.body);
        String status = result['status'] ?? 'Unknown';
        _showErrorSnackBar('$alias: $status', isError: status != 'Online');
      } else {
        _showErrorSnackBar('Failed to ping $alias');
      }
    } catch (e) {
      _showErrorSnackBar('Error pinging $alias');
    }
  }

  // ============================================================
  // GROUP & FILTER (uses ping_status)
  // ============================================================
  String _getDeviceGroup(Map<String, dynamic> device) {
    String name = device['host_name']?.toString() ?? '';
    if (name.startsWith('SW-') || name.startsWith('SW_')) return 'Switches';
    if (name.startsWith('AP-') || name.startsWith('AP_')) return 'AP';
    if (name.startsWith('CAM-') || name.startsWith('CAM_')) return 'Cameras';
    if (name.startsWith('TA-') || name.startsWith('TA_')) return 'TA';
    return 'Other';
  }

  List<String> get _uniqueGroups {
    Set<String> groups = {};
    for (var d in _devices) {
      groups.add(_getDeviceGroup(d));
    }
    return groups.toList()..sort();
  }

  int _countDevices(String group, {String? status}) {
    return _devices.where((d) {
      String dGroup = _getDeviceGroup(d);
      if (group != 'All' && dGroup != group) return false;
      String displayStatus = d['ping_status'] ?? d['status'] ?? 'No IP';
      if (status != null && displayStatus != status) return false;
      return true;
    }).length;
  }

  void _applyFilters() {
    String query = _searchController.text.toLowerCase().trim();
    setState(() {
      _filteredDevices = _devices.where((device) {
        if (_selectedGroup != 'All' && _getDeviceGroup(device) != _selectedGroup) return false;
        String displayStatus = device['ping_status'] ?? device['status'] ?? 'No IP';
        if (_selectedStatus != 'All' && displayStatus != _selectedStatus) return false;
        if (query.isNotEmpty) {
          String searchable = '${device['host_name']} ${device['alias']} ${device['address']} ${device['parents']} ${device['hostgroups']}'.toLowerCase();
          if (!searchable.contains(query)) return false;
        }
        return true;
      }).toList();
    });
  }

  // ============================================================
  // BROWSER
  // ============================================================
  Future<void> _openBrowser(String address, String hostName) async {
    if (address.isEmpty) {
      _showErrorSnackBar('No IP address');
      return;
    }

    String deviceType = 'other';
    if (hostName.startsWith('AP-') || hostName.startsWith('AP_')) {
      deviceType = 'ap';
    } else if (hostName.startsWith('CAM-') || hostName.startsWith('CAM_')) {
      deviceType = 'cam';
    } else if (hostName.startsWith('SW-') || hostName.startsWith('SW_')) {
      deviceType = 'switch';
    }

    final creds = await CredentialStorage.getCredentials(deviceType);

    String url = address;
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }
    if (url.startsWith('https://')) {
      url = url.replaceFirst('https://', 'http://');
    }

    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      if (creds != null) {
        try {
          final encodedUser = Uri.encodeComponent(creds['username']!);
          final encodedPass = Uri.encodeComponent(creds['password']!);
          final uri = Uri.parse(url);
          final basicAuthUrl = uri.replace(
            userInfo: '$encodedUser:$encodedPass',
          ).toString();
          final launched = await launchUrl(
            Uri.parse(basicAuthUrl),
            mode: LaunchMode.externalApplication,
          );
          if (launched) return;
        } catch (_) {}
      }

      if (creds != null) {
        _openWebViewWithAutoLogin(url, creds['username']!, creds['password']!);
      } else {
        await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      }
      return;
    }

    try {
      if (creds != null) {
        try {
          final encodedUser = Uri.encodeComponent(creds['username']!);
          final encodedPass = Uri.encodeComponent(creds['password']!);
          final uri = Uri.parse(url);
          final basicAuthUrl = uri.replace(
            userInfo: '$encodedUser:$encodedPass',
          ).toString();
          final launched = await launchUrl(
            Uri.parse(basicAuthUrl),
            mode: LaunchMode.externalApplication,
          );
          if (launched) return;
        } catch (_) {}
      }
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (e) {
      _showErrorSnackBar('Cannot open browser');
    }
  }

  void _openWebViewWithAutoLogin(String url, String username, String password) {
    if (url.startsWith('https://')) {
      url = url.replaceFirst('https://', 'http://');
    }

    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (context) => Dialog(
        child: SizedBox(
          width: MediaQuery.of(context).size.width * 0.9,
          height: MediaQuery.of(context).size.height * 0.8,
          child: Column(
            children: [
              Align(
                alignment: Alignment.topRight,
                child: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ),
              Expanded(
                child: InAppWebView(
                  initialUrlRequest: URLRequest(url: WebUri(url)),
                  initialOptions: InAppWebViewGroupOptions(
                    crossPlatform: InAppWebViewOptions(
                      javaScriptEnabled: true,
                    ),
                    android: AndroidInAppWebViewOptions(
                      useHybridComposition: true,
                      mixedContentMode: AndroidMixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
                    ),
                  ),
                  onReceivedServerTrustAuthRequest: (controller, challenge) async {
                    return ServerTrustAuthResponse(
                      action: ServerTrustAuthResponseAction.PROCEED,
                    );
                  },
                  onLoadStop: (controller, url) async {
                    await Future.delayed(const Duration(milliseconds: 500));
                    final js = """
                    (function() {
                      var userField = document.querySelector('input[name="username"], input[name="user"], input[id="username"], input[id="user"], input[type="text"]');
                      if (userField) userField.value = '$username';
                      var passField = document.querySelector('input[name="password"], input[id="password"], input[type="password"]');
                      if (passField) passField.value = '$password';
                      var submitBtn = document.querySelector('input[type="submit"], button[type="submit"]');
                      if (submitBtn) {
                        submitBtn.click();
                      } else {
                        var form = userField ? userField.closest('form') : null;
                        if (form) form.submit();
                      }
                    })();
                  """;
                    controller.evaluateJavascript(source: js);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showErrorSnackBar(String message, {bool isError = true}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.redAccent : Colors.green,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  // ============================================================
  // HISTORY DIALOG
  // ============================================================
  void _showHistoryDialog() {
    if (_downtimeHistory.isEmpty) {
      _showErrorSnackBar('No downtime history recorded.');
      return;
    }
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('All Downtime History'),
        content: Container(
          width: double.maxFinite,
          height: 400,
          child: ListView.builder(
            reverse: true,
            itemCount: _downtimeHistory.length,
            itemBuilder: (context, index) {
              final entry = _downtimeHistory[_downtimeHistory.length - 1 - index];
              final start = DateTime.parse(entry['startTime']);
              final end = entry['endTime'] != null
                  ? DateTime.parse(entry['endTime'])
                  : null;
              final duration = entry['duration'] != null
                  ? Duration(seconds: entry['duration'])
                  : null;
              String statusText = end == null ? '🔴 Ongoing' : '✅ Up';
              return ListTile(
                dense: true,
                leading: Icon(end == null ? Icons.power_off : Icons.power_settings_new,
                    color: end == null ? Colors.red : Colors.green),
                title: Text(entry['alias'] ?? entry['hostName']),
                subtitle: Text('Down: ${_formatTime(start)}'),
                trailing: Text(
                  end == null ? 'Ongoing' : _formatDuration(duration!),
                  style: TextStyle(color: end == null ? Colors.red : Colors.grey.shade600),
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              setState(() {
                _downtimeHistory.clear();
                _saveDowntimeHistory();
              });
              Navigator.pop(context);
            },
            child: const Text('Clear All History'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  // ============================================================
  // BUILD UI
  // ============================================================
  @override
  Widget build(BuildContext context) {
    final List<String> groups = ['All'] + _uniqueGroups;

    return Scaffold(
      floatingActionButton: FloatingActionButton(
        onPressed: _showHistoryDialog,
        backgroundColor: Colors.indigo.shade100,
        child: const Icon(Icons.history, color: Colors.indigo),
        tooltip: 'View All Downtime History',
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _devices.isEmpty
          ? const Center(child: Text('No network devices found', style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold)))
          : Column(
        children: [
          // Summary Cards
          Container(
            height: 165,
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: groups.length,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              itemBuilder: (context, index) {
                String group = groups[index];
                int total = _countDevices(group);
                int online = _countDevices(group, status: 'Online');
                int offline = _countDevices(group, status: 'Offline');

                Color color1, color2;
                IconData icon;
                switch (group) {
                  case 'Switches':
                    color1 = Colors.blue.shade400;
                    color2 = Colors.blue.shade800;
                    icon = Icons.settings_ethernet;
                    break;
                  case 'AP':
                    color1 = Colors.orange.shade400;
                    color2 = Colors.deepOrange.shade800;
                    icon = Icons.wifi;
                    break;
                  case 'Cameras':
                    color1 = Colors.purple.shade400;
                    color2 = Colors.purple.shade800;
                    icon = Icons.videocam;
                    break;
                  case 'TA':
                    color1 = Colors.teal.shade400;
                    color2 = Colors.teal.shade800;
                    icon = Icons.access_time;
                    break;
                  case 'Other':
                    color1 = Colors.grey.shade400;
                    color2 = Colors.grey.shade700;
                    icon = Icons.device_unknown;
                    break;
                  default:
                    color1 = Colors.indigo.shade400;
                    color2 = Colors.indigo.shade800;
                    icon = Icons.device_hub;
                }

                bool isActive = (_selectedGroup == group && _selectedStatus == 'All');

                return GestureDetector(
                  onTap: () {
                    setState(() {
                      _selectedGroup = group;
                      _selectedStatus = 'All';
                      _applyFilters();
                    });
                  },
                  child: Card(
                    margin: const EdgeInsets.symmetric(horizontal: 6),
                    elevation: isActive ? 8 : 4,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(
                        color: isActive ? Colors.white : Colors.transparent,
                        width: 3,
                      ),
                    ),
                    child: Container(
                      width: 210,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [color1, color2],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Row(
                            children: [
                              Icon(icon, size: 26, color: Colors.white),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  group,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                    color: Colors.white,
                                    shadows: [Shadow(blurRadius: 4, color: Colors.black26)],
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              _buildColoredStat('Total', total, Colors.white70, group, 'All'),
                              _buildColoredStat('Online', online, Colors.green.shade200, group, 'Online'),
                              _buildColoredStat('Offline', offline, Colors.red.shade200, group, 'Offline'),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          // Search Bar
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(30),
                boxShadow: [BoxShadow(color: Colors.grey.withOpacity(0.15), blurRadius: 6, offset: const Offset(0, 2))],
              ),
              child: TextField(
                controller: _searchController,
                decoration: InputDecoration(
                  hintText: '🔍 Search hostname, IP, alias, parents...',
                  prefixIcon: const Icon(Icons.search, color: Colors.indigo),
                  suffixIcon: _searchController.text.isNotEmpty
                      ? IconButton(icon: const Icon(Icons.clear), onPressed: () {
                    _searchController.clear();
                    _applyFilters();
                  })
                      : null,
                  filled: true,
                  fillColor: Colors.transparent,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(30),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
          ),
          // Device List
          Expanded(
            child: _filteredDevices.isEmpty
                ? const Center(child: Text('No devices match the filters', style: TextStyle(color: Colors.grey)))
                : ListView.builder(
              padding: const EdgeInsets.all(8),
              itemCount: _filteredDevices.length,
              itemBuilder: (context, index) {
                final device = _filteredDevices[index];
                final String hostName = (device['host_name'] ?? 'Unknown').toString();
                final String alias = (device['alias'] ?? '').toString();
                final String address = (device['address'] ?? '').toString();
                final String parents = (device['parents'] ?? '').toString();
                final String hostgroups = (device['hostgroups'] ?? '').toString();
                final String displayStatus = device['ping_status'] ?? device['status'] ?? 'No IP';

                Color statusColor = displayStatus == "Online" ? Colors.green.shade600 : (displayStatus == "No IP" ? Colors.orange : Colors.red.shade600);

                return Card(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  elevation: 2,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  child: ExpansionTile(
                    leading: CircleAvatar(
                      backgroundColor: Colors.indigo.shade50,
                      child: Text('${index + 1}', style: const TextStyle(color: Colors.indigo, fontSize: 12, fontWeight: FontWeight.bold)),
                    ),
                    title: Text(hostName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                    subtitle: Text('Alias: $alias', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                    trailing: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(color: statusColor.withOpacity(0.1), borderRadius: BorderRadius.circular(6)),
                      child: Text(displayStatus, style: TextStyle(color: statusColor, fontWeight: FontWeight.bold, fontSize: 11)),
                    ),
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        child: Column(
                          children: [
                            const Divider(),
                            _buildDetailRow(Icons.network_check, 'Address:', address),
                            _buildDetailRow(Icons.settings_ethernet, 'Parents:', parents),
                            _buildDetailRow(Icons.group, 'Hostgroup:', hostgroups),
                            const SizedBox(height: 8),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: [
                                ElevatedButton.icon(
                                  onPressed: () => _openBrowser(address, hostName),
                                  icon: const Icon(Icons.open_in_browser, size: 16),
                                  label: const Text('Browser'),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.blue.shade100,
                                    foregroundColor: Colors.blue.shade800,
                                    minimumSize: const Size(80, 32),
                                  ),
                                ),
                                ElevatedButton.icon(
                                  onPressed: () => _showDeviceHistoryDialog(hostName, alias),
                                  icon: const Icon(Icons.history, size: 16),
                                  label: const Text('History'),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.purple.shade100,
                                    foregroundColor: Colors.purple.shade800,
                                    minimumSize: const Size(80, 32),
                                  ),
                                ),
                                ElevatedButton.icon(
                                  onPressed: () => _pingDevice(address, alias),
                                  icon: const Icon(Icons.network_ping, size: 16),
                                  label: const Text('Ping'),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.green.shade100,
                                    foregroundColor: Colors.green.shade800,
                                    minimumSize: const Size(80, 32),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  // ============================================================
  // WIDGET HELPERS
  // ============================================================
  Widget _buildColoredStat(String label, int count, Color color, String group, String statusFilter) {
    bool isActive = (_selectedGroup == group && _selectedStatus == statusFilter);
    return GestureDetector(
      onTap: () {
        setState(() {
          _selectedGroup = group;
          _selectedStatus = statusFilter;
          _applyFilters();
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
          color: isActive ? Colors.white.withOpacity(0.3) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          children: [
            Text(
              count.toString(),
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 18,
                color: Colors.white,
                shadows: [Shadow(blurRadius: 4, color: Colors.black26)],
              ),
            ),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: isActive ? Colors.white : color,
                fontWeight: isActive ? FontWeight.bold : FontWeight.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetailRow(IconData icon, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(icon, size: 14, color: Colors.grey.shade600),
          const SizedBox(width: 8),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(label, style: TextStyle(fontSize: 12, color: Colors.grey.shade600)),
                Text(value, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}