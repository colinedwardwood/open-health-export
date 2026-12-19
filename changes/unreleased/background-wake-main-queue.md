Background refresh, processing and continued-backfill wakes no longer crash the
app. iOS ran their handlers off the main thread, which the Swift 6 runtime
isolation check stopped with a trap on every wake.
