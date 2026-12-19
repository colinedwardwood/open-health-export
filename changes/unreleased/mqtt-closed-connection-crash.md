The app no longer quits when an MQTT broker without TLS closes the connection in
the middle of an export. The send now fails and the delivery is retried.
