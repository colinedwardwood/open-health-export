When the CSV beside a Files export can't be written, History now says so instead
of skipping it silently. The JSON Lines file still counts as delivered. Files setup
now names the CSV and says it doesn't reflect later corrections or deletions.
History also stops calling a batch resent without the trace header "Not delivered".
