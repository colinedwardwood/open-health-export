`receiver serve` keeps running when a client disconnects before its response is
written. It used to exit on SIGPIPE, which could cut soak and CI receiver runs short.
