Testing or adding an MQTT destination that fails part-way, or stops to ask about
its certificate, now closes the connection to the broker straight away instead of
leaving it open until the broker times it out.
