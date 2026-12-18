Exports of metrics with a daily total no longer fail with "Something failed that
this app has no specific explanation for". Every per-day Health read rejected its
own day bounds, because they carry fractional seconds.
