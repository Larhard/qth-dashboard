/// Browser file open / download for GPX — how plans move between the planner
/// and the phone. Parsing and writing use the phone's own GPX code
/// (`utils/gpx_utils.dart`) via [PlannerController].
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

const _gpxTypes = [
  XTypeGroup(
    label: 'GPX',
    extensions: ['gpx'],
    mimeTypes: ['application/gpx+xml', 'application/xml', 'text/xml'],
    uniformTypeIdentifiers: ['com.topografix.gpx'],
  ),
];

/// Lets the user pick a .gpx file; its text, or null if cancelled.
Future<({String name, String text})?> pickGpxFile() async {
  final f = await openFile(acceptedTypeGroups: _gpxTypes);
  if (f == null) return null;
  return (name: f.name, text: utf8.decode(await f.readAsBytes(), allowMalformed: true));
}

/// Default file name for a saved plan: `qth_plan_YYYYMMDD.gpx`.
String gpxFileName(DateTime now) =>
    'qth_plan_${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}.gpx';

/// Saves [gpx]: a browser download on web, a save dialog on desktop.
/// Returns false if the user cancelled the desktop dialog.
Future<bool> saveGpxFile(String gpx, String name) =>
    saveTextFile(gpx, name, mimeType: 'application/gpx+xml', typeGroups: _gpxTypes);

/// Saves UTF-8 [text] as [name]: a browser download on web, a save dialog on
/// desktop. Returns false if the user cancelled the desktop dialog.
Future<bool> saveTextFile(String text, String name,
    {required String mimeType, required List<XTypeGroup> typeGroups}) async {
  final file = XFile.fromData(Uint8List.fromList(utf8.encode(text)), mimeType: mimeType, name: name);
  if (kIsWeb) {
    await file.saveTo(name); // anchor download with this file name
    return true;
  }
  final loc = await getSaveLocation(suggestedName: name, acceptedTypeGroups: typeGroups);
  if (loc == null) return false;
  await file.saveTo(loc.path);
  return true;
}
