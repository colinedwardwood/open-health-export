The site has a recipes page with three downloadable integrations: a Home
Assistant dashboard for the MQTT sensors, a Node-RED flow that stores HTTPS or
MQTT exports in Postgres, and a pandas notebook for a Files export. The flow and
the notebook apply repeats, aggregate revisions and deletions the way the wire
format requires. The landing and support pages link to it.

The flow and notebook were run against synthetic data only. The clean-install
pass by someone other than the maintainer is still outstanding.
