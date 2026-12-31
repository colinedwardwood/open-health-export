# Tapping a notification no longer crashes the app

Opening the app from a failure notification could crash it. The notification
handler now finishes on the main thread, as iOS requires.
