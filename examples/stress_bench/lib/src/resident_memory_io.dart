import 'dart:io';

/// The process's resident memory.
int? residentMemoryMegabytes() => ProcessInfo.currentRss ~/ (1 << 20);
