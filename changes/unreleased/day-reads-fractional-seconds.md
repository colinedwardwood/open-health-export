Exports of metrics with a daily total no longer fail with "Something failed that
this app has no specific explanation for". Every per-day Health read rejected its
own day bounds, because they carry fractional seconds. A destination's date range
now also gates daily totals at the day's real start, not at UTC midnight.
