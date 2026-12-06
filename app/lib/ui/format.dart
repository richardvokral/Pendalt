/// Small display helpers (no intl dependency: the app shows English UI and
/// the server's text as it is).
library;

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// `2026-12-05` → `Sat 5 Dec` (with the year when it isn't this year).
String formatDay(String day, {DateTime? now}) {
  final d = DateTime.tryParse(day);
  if (d == null) return day;
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final diff = today.difference(DateTime(d.year, d.month, d.day)).inDays;
  final base = '${_weekdays[d.weekday - 1]} ${d.day} ${_months[d.month - 1]}${d.year == n.year ? '' : ' ${d.year}'}';
  if (diff == 0) return 'Today · $base';
  if (diff == 1) return 'Yesterday · $base';
  return base;
}

/// 4 520 000 ms → `1 h 15 min`; under a minute → `45 s`.
String formatDuration(int ms) {
  final s = ms ~/ 1000;
  if (s < 60) return '$s s';
  final m = s ~/ 60;
  if (m < 60) return '$m min';
  return '${m ~/ 60} h ${m % 60} min';
}

/// Epoch ms → `09:05` (phone time).
String clock(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

/// Epoch ms → `Sat 5 Dec 09:41` (phone time; `Today · …` for today).
String dateTimeLabel(int ms, {DateTime? now}) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final day = '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
  return '${formatDay(day, now: now)} ${clock(ms)}';
}
