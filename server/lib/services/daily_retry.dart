/// Daily work has one outstanding slot. Delay a failed attempt progressively,
/// but never let recovery displace the next regular run. Occupied workers
/// only need a brief recheck, not another parallel execution.
int retryAt(int now, int nextSlot, int failures) {
  var delay = Duration.millisecondsPerMinute;
  if (failures == 0) delay = 10 * Duration.millisecondsPerSecond;
  for (var n = 1; n < failures && now + delay < nextSlot; n++) {
    delay *= 2;
  }
  return now + delay < nextSlot ? now + delay : nextSlot;
}
