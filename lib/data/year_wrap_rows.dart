/// What the year wrap reads: metric days by key, and the rows of what was
/// logged. Seconds since the epoch, kilograms and metres.
typedef YearWrapRows = ({
  bool hasEarlier,
  Map<String, Map<String, double>> series,
  List<Map<String, Object?>> sessions,
  List<Map<String, Object?>> sets,
  List<Map<String, Object?>> naps,
  List<Map<String, Object?>> foods,
  List<Map<String, Object?>> breathing,
});
