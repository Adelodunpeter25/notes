/// Formats a timestamp for the sync API.
///
/// Always UTC with a trailing `Z`. `DateTime.toIso8601String()` on a local
/// value has no offset, and the server would read it as UTC, which shifts the
/// time by the device's offset and breaks last-write-wins between devices.
String syncTimestamp(DateTime value) => value.toUtc().toIso8601String();
