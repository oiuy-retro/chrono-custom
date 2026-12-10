import 'dart:async';
import 'dart:core';
import 'dart:ui';

import 'package:android_alarm_manager_plus/android_alarm_manager_plus.dart';
import 'package:clock_app/alarm/logic/update_alarms.dart';
import 'package:clock_app/app.dart';
import 'package:clock_app/audio/logic/audio_session.dart';
import 'package:clock_app/audio/types/ringtone_player.dart';
import 'package:clock_app/common/data/paths.dart';
import 'package:clock_app/developer/logic/logger.dart';
import 'package:clock_app/navigation/types/app_visibility.dart';
import 'package:clock_app/notifications/logic/foreground_task.dart';
import 'package:clock_app/notifications/logic/notifications.dart';
import 'package:clock_app/settings/logic/initialize_settings.dart';
import 'package:clock_app/system/data/app_info.dart';
import 'package:clock_app/system/data/device_info.dart';
import 'package:clock_app/system/logic/background_service.dart';
import 'package:clock_app/system/logic/handle_boot.dart';
import 'package:clock_app/system/logic/initialize_isolate_ports.dart';
import 'package:clock_app/timer/logic/update_timers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_boot_receiver/flutter_boot_receiver.dart';
import 'package:flutter_show_when_locked/flutter_show_when_locked.dart';
import 'package:timezone/data/latest_all.dart';

/// Runs one start-up step. A failure (or a step that never finishes) is
/// logged and start-up carries on, so the app always reaches the first screen
/// instead of staying on the launch screen with only the icon showing.
Future<void> _step(String name, FutureOr<void> Function() step,
    {Duration? timeout}) async {
  try {
    Future<void> future = Future<void>.sync(step);
    if (timeout != null) future = future.timeout(timeout);
    await future;
  } catch (e, stack) {
    logger.e("Start-up step '$name' failed, continuing: $e\n$stack");
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Errors that are not caught anywhere are logged instead of ending up as
  // an unhandled exception.
  FlutterError.onError = (FlutterErrorDetails details) {
    logger.e("Flutter error: ${details.exception}", stackTrace: details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    logger.e("Uncaught error: $error", stackTrace: stack);
    return true;
  };

  await _step('time zones', initializeTimeZones);

  const pluginTimeout = Duration(seconds: 15);
  await Future.wait([
    _step('package info', initializePackageInfo, timeout: pluginTimeout),
    _step('android info', initializeAndroidInfo, timeout: pluginTimeout),
    _step('data directory', initializeAppDataDirectory, timeout: pluginTimeout),
    _step('notifications', initializeNotifications, timeout: pluginTimeout),
    _step('alarm manager', AndroidAlarmManager.initialize,
        timeout: pluginTimeout),
    _step('boot receiver', () => BootReceiver.initialize(handleBoot),
        timeout: pluginTimeout),
    _step('ringtone player', RingtonePlayer.initialize, timeout: pluginTimeout),
    _step('audio session', initializeAudioSession, timeout: pluginTimeout),
    _step('show when locked', () => FlutterShowWhenLocked().hide(),
        timeout: pluginTimeout),
  ]);

  // These rely on initializeAppDataDirectory
  await _step('storage', initializeStorage);
  await _step('settings', initializeSettings);

  await _step('update alarms', () => updateAlarms("Update Alarms on Start"));
  await _step('update timers', () => updateTimers("Update Timers on Start"));
  await _step('app visibility', AppVisibility.initialize);
  await _step('foreground task', initForegroundTask);
  await _step('background service', initBackgroundService);
  await _step('isolate ports', initializeIsolatePorts);

  runApp(const App());

  await _step('headless background service', registerHeadlessBackgroundService);
}
