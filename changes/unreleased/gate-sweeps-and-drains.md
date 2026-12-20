A backfill, reconcile or retry of an earlier batch now waits for any export of
the same type that is already running, so the two cannot send the same samples twice.
