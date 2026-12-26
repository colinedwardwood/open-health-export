Home Assistant sensors from the MQTT destination now have fixed entity ids,
such as `sensor.ohe_step_count_daily_sum`, so dashboards and automations keep
working whatever the device or sensor is called. This needs Home Assistant
2025.10 or later and applies to sensors Home Assistant creates from now on;
older releases keep naming them after the device.
