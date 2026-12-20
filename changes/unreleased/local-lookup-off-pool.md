Looking up a local destination's address no longer holds up the rest of the app
while DNS answers: for MQTT, companion and HTTP destinations alike, the lookup runs
on its own thread.
