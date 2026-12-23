When the CSV beside a Files export can't be written, History now says so instead
of skipping it silently, and says when only the other copies are missing. The JSON
Lines file still counts as delivered. Files setup now says the CSV holds measurements
such as steps and heart rate, leaves out records like sleep, and doesn't reflect later
corrections or deletions. History also stops calling a batch resent without the trace
header "Not delivered".
