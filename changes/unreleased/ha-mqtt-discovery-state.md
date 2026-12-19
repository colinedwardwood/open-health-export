An MQTT destination now appears in Home Assistant by itself: after each export the
app publishes a retained device-based discovery config (Home Assistant 2024.12 or
later), a retained `online` status, and today's value for each sensor, not retained.
Non-cumulative types are daily means named as such ("Heart rate (daily mean)"); they
were declared as hourly means that never received a value. A backfill of older days
never overwrites today's value, and a new day with no samples yet shows 0 for a
daily total and unknown for a daily mean, instead of yesterday's. Delete everything clears the device from the
broker, and gives up after 5 seconds if the broker does not answer.
