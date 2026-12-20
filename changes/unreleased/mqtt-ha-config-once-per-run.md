With Home Assistant discovery on, an MQTT export now sends the device's discovery config
once per run instead of after every batch, so Home Assistant no longer rediscovers the
device dozens of times per export.
