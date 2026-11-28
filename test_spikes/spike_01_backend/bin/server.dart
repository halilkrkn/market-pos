import 'dart:io';

import '../lib/security/certificate_manager.dart';
import '../lib/server/spike_server.dart';

export '../lib/server/spike_server.dart';

void main(List<String> args) async {
  final SpikeServer server;
  try {
    server = await startHubFromArgs(args);
  } on HubStartupArgException catch (e) {
    stderr.writeln(e.message);
    exit(e.exitCode);
  } on TlsConfigurationException catch (e) {
    stderr.writeln('[ERR_TLS_CONFIG] ${e.message}');
    exit(78);
  } catch (e) {
    stderr.writeln('[ERR_HUB_STARTUP] ${SpikeServer.redactLogText(e.toString())}');
    exit(1);
  }

  await server.lifecycle.onShutdown;
  await server.stop();
  stdout.writeln('MARKET MMS SPIKE-01 Backend güvenle kapatıldı.');
  exit(server.lifecycle.exitCode);
}
